import concurrent.futures
import contextlib
import errno
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import signal
import struct
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote, unquote, urlsplit
import zlib

CACHE_TTL = 3600
TEMP_TTL = 300
MAX_CACHE_BYTES = 80 * 1024 * 1024
MAX_GIF_BYTES = 4_000_000
MAX_PAGE_BYTES = 2_000_000
MAX_FAVORITES = 24
MAX_RECENTS = 18
MAX_HISTORY = 20
EXIT_EXPIRED = 2

TOKEN_RE = re.compile(r'^[a-f0-9]{64}$')
MEDIA_RE = re.compile(r'https://media\.tenor\.com/([A-Za-z0-9_-]{8,48})/[A-Za-z0-9_-]{1,180}\.gif')

cache_root = Path(os.environ.get('XDG_CACHE_HOME') or (Path.home() / '.cache'))
cache = cache_root / 'io.github.thismortalshade-crypto.gif-search'
data_root = Path(os.environ.get('XDG_DATA_HOME') or (Path.home() / '.local/share'))
data_dir = data_root / 'io.github.thismortalshade-crypto.gif-search'
library = data_dir / 'library'
state_file = data_dir / 'state.json'
lock_file = data_dir / '.state.lock'

for _d in (cache, data_dir, library):
    _d.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        os.chmod(_d, 0o700)
    except OSError:
        pass


def default_save_dir():
    config_home = Path(os.environ.get('XDG_CONFIG_HOME') or (Path.home() / '.config'))
    user_dirs = config_home / 'user-dirs.dirs'
    pictures = Path.home() / 'Pictures'
    try:
        for line in user_dirs.read_text(encoding='utf-8', errors='replace').splitlines():
            line = line.strip()
            if not line or line.startswith('#'):
                continue
            m = re.match(r'^XDG_PICTURES_DIR=(?:"([^"]+)"|\'([^\']+)\'|(\S+))$', line)
            if m:
                raw = next(g for g in m.groups() if g is not None)
                if raw.startswith('$HOME/'):
                    pictures = Path.home() / raw[6:]
                elif raw == '$HOME':
                    pictures = Path.home()
                elif raw.startswith('/'):
                    pictures = Path(raw)
                break
    except OSError:
        pass
    return pictures / 'GIFs'


def _write_atomic(dest, writer):
    fd, tmp_name = tempfile.mkstemp(dir=dest.parent, prefix='.tmp-')
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, 'wb') as out:
            writer(out)
        os.replace(tmp_path, dest)
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise


def _sanitize_entry(entry):
    if not isinstance(entry, dict):
        return None
    token = entry.get('token')
    if not isinstance(token, str) or not TOKEN_RE.fullmatch(token):
        return None
    url = entry.get('url', '')
    if not isinstance(url, str) or (url and not MEDIA_RE.fullmatch(url)):
        url = ''
    try:
        width = max(0, min(10000, int(entry.get('width', 0))))
        height = max(0, min(10000, int(entry.get('height', 0))))
        size = max(0, min(MAX_GIF_BYTES, int(entry.get('size', 0))))
    except (TypeError, ValueError):
        width = height = size = 0
    return {'token': token, 'url': url, 'width': width, 'height': height, 'size': size}


def _load_state_unlocked():
    state = {'favorites': [], 'recents': [], 'history': []}
    try:
        raw = json.loads(state_file.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return state
    if not isinstance(raw, dict):
        return state
    for key, limit in (('favorites', MAX_FAVORITES), ('recents', MAX_RECENTS)):
        seen = set()
        cleaned = []
        for item in raw.get(key, []):
            entry = _sanitize_entry(item)
            if entry and entry['token'] not in seen:
                seen.add(entry['token'])
                cleaned.append(entry)
                if len(cleaned) >= limit:
                    break
        state[key] = cleaned
    seen_q = set()
    hist = []
    for q in raw.get('history', []):
        if isinstance(q, str):
            q = q.strip()[:100]
            low = q.lower()
            if q and low not in seen_q:
                seen_q.add(low)
                hist.append(q)
                if len(hist) >= MAX_HISTORY:
                    break
    state['history'] = hist
    return state


def _save_state_unlocked(state):
    payload = json.dumps(state, separators=(',', ':')).encode('utf-8')
    _write_atomic(state_file, lambda out: out.write(payload))
    _gc_library(state)


def _gc_library(state):
    keep = {e['token'] for e in state['favorites']} | {e['token'] for e in state['recents']}
    for entry in library.iterdir():
        if entry.name.startswith('.tmp-'):
            try:
                if time.time() - entry.stat().st_mtime > TEMP_TTL:
                    entry.unlink(missing_ok=True)
            except OSError:
                pass
            continue
        stem = entry.stem
        if stem not in keep:
            entry.unlink(missing_ok=True)


@contextlib.contextmanager
def _state_lock():
    with lock_file.open('a+b') as fh:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)


def _favorite_tokens(state=None):
    if state is None:
        with _state_lock():
            state = _load_state_unlocked()
    return {e['token'] for e in state['favorites']}


def _find_gif_path(key):
    for candidate in (library / f'{key}.gif', cache / f'{key}.gif', cache / key):
        if candidate.is_file():
            return candidate
    return None


def _find_thumb_path(key):
    for candidate in (library / f'{key}.png', cache / f'{key}.png'):
        if candidate.is_file():
            return candidate
    return None


def _read_meta(key):
    meta_path = cache / f'{key}.meta'
    if meta_path.is_file():
        try:
            raw = json.loads(meta_path.read_text(encoding='utf-8'))
            if isinstance(raw, dict):
                return _sanitize_entry({'token': key, **raw})
        except (OSError, ValueError):
            pass
    url = ''
    url_path = cache / f'{key}.url'
    if url_path.is_file():
        try:
            candidate = url_path.read_text(encoding='utf-8').strip()
            if MEDIA_RE.fullmatch(candidate):
                url = candidate
        except OSError:
            pass
    return {'token': key, 'url': url, 'width': 0, 'height': 0, 'size': 0}


def _gif_info(data):
    if len(data) < 13 or data[:6] not in (b'GIF87a', b'GIF89a'):
        return None
    width, height, packed = struct.unpack('<HHB', data[6:11])
    if width <= 0 or height <= 0 or width * height > 1_000_000:
        return None
    pos = 13
    if packed & 0x80:
        pos += 3 * (1 << ((packed & 0x07) + 1))
    frames = 0
    total = len(data)
    while pos < total:
        block = data[pos]
        pos += 1
        if block == 0x3B:
            break
        if block == 0x2C:
            if pos + 9 > total:
                return None
            frames += 1
            ipacked = data[pos + 8]
            pos += 9
            if ipacked & 0x80:
                pos += 3 * (1 << ((ipacked & 0x07) + 1))
            if pos >= total:
                return None
            pos += 1  # LZW minimum code size
            while pos < total:
                sub = data[pos]
                pos += 1
                if sub == 0:
                    break
                pos += sub
        elif block == 0x21:
            if pos >= total:
                return None
            pos += 1  # Extension label
            while pos < total:
                sub = data[pos]
                pos += 1
                if sub == 0:
                    break
                pos += sub
        elif block == 0x00:
            continue
        else:
            break
    if frames <= 0:
        return None
    return width, height, frames


def _score_rgba(raw, width, height):
    total = width * height
    if total <= 0 or len(raw) != total * 4:
        return 0.0, 0.0
    step = max(1, total // 2000)
    sampled = 0
    opaque = 0
    sr = sg = sb = 0.0
    sr2 = sg2 = sb2 = 0.0
    for idx in range(0, total, step):
        off = idx * 4
        sampled += 1
        if raw[off + 3] > 16:
            opaque += 1
            r, g, b = raw[off], raw[off + 1], raw[off + 2]
            sr += r
            sg += g
            sb += b
            sr2 += r * r
            sg2 += g * g
            sb2 += b * b
    opaque_ratio = opaque / sampled if sampled else 0.0
    if opaque_ratio < 0.02 or opaque == 0:
        return opaque_ratio, 0.0
    vr = max(0.0, sr2 / opaque - (sr / opaque) ** 2)
    vg = max(0.0, sg2 / opaque - (sg / opaque) ** 2)
    vb = max(0.0, sb2 / opaque - (sb / opaque) ** 2)
    std_mean = (math.sqrt(vr) + math.sqrt(vg) + math.sqrt(vb)) / 3.0
    return opaque_ratio, std_mean


def _is_blank_frame(opaque_ratio, std_mean):
    if opaque_ratio < 0.02:
        return True
    if opaque_ratio > 0.95 and std_mean < 4.0:
        return True
    return False


def _encode_rgba_png(raw, width, height):
    def _chunk(tag, body):
        crc = zlib.crc32(tag + body) & 0xFFFFFFFF
        return struct.pack('>I', len(body)) + tag + body + struct.pack('>I', crc)

    stride = width * 4
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        rows.extend(raw[y * stride : (y + 1) * stride])
    ihdr = struct.pack('>IIBBBBB', width, height, 8, 6, 0, 0, 0)
    return (
        b'\x89PNG\r\n\x1a\n'
        + _chunk(b'IHDR', ihdr)
        + _chunk(b'IDAT', zlib.compress(bytes(rows), 6))
        + _chunk(b'IEND', b'')
    )


def _render_thumbnail_png(data, require_animated=True, reject_blank=True):
    info = _gif_info(data)
    if not info:
        return None
    width, height, frames = info
    if require_animated and frames < 2:
        return None
    scale = min(1.0, 240.0 / width, 180.0 / height)
    tw = max(1, int(round(width * scale)))
    th = max(1, int(round(height * scale)))
    if frames >= 2:
        vf = f'thumbnail=n={min(frames, 30)},scale={tw}:{th}:flags=lanczos'
    else:
        vf = f'scale={tw}:{th}:flags=lanczos'
    raw = subprocess.check_output(
        [
            'ffmpeg', '-v', 'error', '-nostdin', '-threads', '1',
            '-f', 'gif', '-i', 'pipe:0',
            '-an', '-sn', '-dn',
            '-vf', vf,
            '-frames:v', '1', '-pix_fmt', 'rgba', '-f', 'rawvideo', 'pipe:1',
        ],
        input=data,
        stderr=subprocess.DEVNULL,
        timeout=8,
    )
    if len(raw) != tw * th * 4:
        return None
    if reject_blank:
        opaque, std = _score_rgba(raw, tw, th)
        if _is_blank_frame(opaque, std):
            return None
    return width, height, _encode_rgba_png(raw, tw, th)


def _ensure_in_library(key, data):
    gif_dest = library / f'{key}.gif'
    if not gif_dest.is_file():
        _write_atomic(gif_dest, lambda out: out.write(data))
    thumb_dest = library / f'{key}.png'
    if not thumb_dest.is_file():
        cached_thumb = cache / f'{key}.png'
        if cached_thumb.is_file():
            thumb_bytes = cached_thumb.read_bytes()
            _write_atomic(thumb_dest, lambda out: out.write(thumb_bytes))
        else:
            rendered = _render_thumbnail_png(data, require_animated=False, reject_blank=False)
            if rendered is not None:
                _, _, thumb_bytes = rendered
                _write_atomic(thumb_dest, lambda out: out.write(thumb_bytes))
    return gif_dest, thumb_dest


def _hydrate_entry(key, data, state):
    for bucket in ('favorites', 'recents'):
        for item in state[bucket]:
            if item['token'] == key:
                entry = dict(item)
                if not entry['size']:
                    entry['size'] = len(data)
                return entry
    entry = _read_meta(key)
    entry['size'] = len(data)
    if not entry['width'] or not entry['height']:
        info = _gif_info(data)
        if info:
            entry['width'], entry['height'] = info[0], info[1]
    return entry


def fetch(url, size):
    return subprocess.check_output(
        [
            'curl', '-q', '-fsS', '--proto', '=https',
            '--max-time', '12', '--max-filesize', str(size),
            '--', url,
        ],
        timeout=14,
    )


def prune_cache():
    now = time.time()
    entries = []
    total = 0
    for entry in cache.iterdir():
        try:
            st = entry.stat()
        except OSError:
            continue
        if not entry.is_file():
            continue
        age = now - st.st_mtime
        if (entry.name.startswith('.tmp-') and age > TEMP_TTL) or age > CACHE_TTL:
            entry.unlink(missing_ok=True)
            continue
        entries.append((st.st_mtime, st.st_size, entry))
        total += st.st_size
    if total > MAX_CACHE_BYTES:
        entries.sort(key=lambda item: item[0])
        for _, fsize, entry in entries:
            if total <= MAX_CACHE_BYTES:
                break
            entry.unlink(missing_ok=True)
            total -= fsize


def preview(url, favs):
    try:
        data = fetch(url, MAX_GIF_BYTES)
        if len(data) > MAX_GIF_BYTES:
            return None
        rendered = _render_thumbnail_png(data, require_animated=True, reject_blank=True)
        if rendered is None:
            return None
        width, height, thumb_bytes = rendered
        key = hashlib.sha256(data).hexdigest()
        gif_path = cache / f'{key}.gif'
        thumb_path = cache / f'{key}.png'
        meta_path = cache / f'{key}.meta'
        meta_bytes = json.dumps(
            {'url': url, 'width': width, 'height': height, 'size': len(data)},
            separators=(',', ':'),
        ).encode('utf-8')
        _write_atomic(gif_path, lambda out: out.write(data))
        _write_atomic(thumb_path, lambda out: out.write(thumb_bytes))
        _write_atomic(meta_path, lambda out: out.write(meta_bytes))
        return {
            'type': 'item',
            'token': key,
            'source': thumb_path.as_uri(),
            'gifSource': gif_path.as_uri(),
            'width': width,
            'height': height,
            'size': len(data),
            'favorite': key in favs,
        }
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def _setup_search_signals():
    try:
        if os.getpgrp() != os.getpid():
            os.setpgrp()
    except OSError:
        pass

    def _handle_term(signum, _frame):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        try:
            os.killpg(os.getpid(), signal.SIGTERM)
        except OSError:
            pass
        os._exit(128 + signum)

    signal.signal(signal.SIGTERM, _handle_term)


def _dedupe_tenor_urls(text):
    seen = {}
    for m in MEDIA_RE.finditer(text):
        url_id = m.group(1)
        url = m.group(0)
        base_id = re.sub(r'AAAA[A-Za-z0-9_-]$', '', url_id)
        # Prefer full-size AAAAC variant over smaller previews if both appear.
        if base_id not in seen or (url_id.endswith('AAAAC') and not seen[base_id][0].endswith('AAAAC')):
            seen[base_id] = (url_id, url)
    return [url for _, url in seen.values()]


def _clamp_int(raw, default, lo, hi):
    try:
        return max(lo, min(hi, int(raw)))
    except (TypeError, ValueError):
        return default


def _emit_meta(state, has_more=False, next_offset=None):
    payload = {
        'type': 'meta',
        'hasMore': bool(has_more),
        'history': state['history'],
        'favoritesCount': len(state['favorites']),
        'recentsCount': len(state['recents']),
    }
    if next_offset is not None:
        payload['nextOffset'] = next_offset
    print(json.dumps(payload), flush=True)


def _fetch_tenor_batch(page_url, offset, limit, record_query=''):
    _setup_search_signals()
    with _state_lock():
        state = _load_state_unlocked()
        if record_query and offset == 0:
            q = record_query.strip()[:100]
            if q:
                low = q.lower()
                state['history'] = [q] + [h for h in state['history'] if h.lower() != low]
                state['history'] = state['history'][:MAX_HISTORY]
                _save_state_unlocked(state)
        favs = _favorite_tokens(state)

    page = fetch(page_url, MAX_PAGE_BYTES)
    all_urls = _dedupe_tenor_urls(page.decode('utf8', 'replace'))
    prune_cache()

    count = 0
    cursor = offset
    attempted = 0
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        while count < limit and cursor < len(all_urls):
            need = limit - count
            chunk = all_urls[cursor : cursor + max(4, need)]
            cursor += len(chunk)
            attempted += len(chunk)
            jobs = [pool.submit(preview, url, favs) for url in chunk]
            for job in concurrent.futures.as_completed(jobs):
                item = job.result()
                if item and count < limit:
                    count += 1
                    print(json.dumps(item), flush=True)
    if attempted and not count and offset == 0:
        raise RuntimeError('Preview downloads failed')
    _emit_meta(state, has_more=(cursor < len(all_urls)), next_offset=cursor)


def search(term, offset='0', limit='12'):
    slug = '-'.join(re.findall(r'\w+', term[:100].lower()))
    if not slug:
        with _state_lock():
            state = _load_state_unlocked()
        _emit_meta(state, has_more=False)
        return
    off = _clamp_int(offset, 0, 0, 200)
    lim = _clamp_int(limit, 12, 1, 36)
    _fetch_tenor_batch('https://tenor.com/search/' + quote(slug) + '-gifs', off, lim, record_query=term)


def trending(offset='0', limit='12'):
    off = _clamp_int(offset, 0, 0, 200)
    lim = _clamp_int(limit, 12, 1, 36)
    _fetch_tenor_batch('https://tenor.com/search/trending-gifs', off, lim)


def cmd_state():
    with _state_lock():
        state = _load_state_unlocked()
    print(
        json.dumps({
            'type': 'state',
            'history': state['history'],
            'favoritesCount': len(state['favorites']),
            'recentsCount': len(state['recents']),
        }),
        flush=True,
    )


def cmd_list(kind):
    if kind not in ('recents', 'favorites'):
        raise ValueError('Unknown list kind')
    with _state_lock():
        state = _load_state_unlocked()
        favs = _favorite_tokens(state)
        items = list(state[kind])
    for entry in items:
        key = entry['token']
        gif_path = _find_gif_path(key)
        thumb_path = _find_thumb_path(key)
        if not gif_path or not thumb_path:
            continue
        print(
            json.dumps({
                'type': 'item',
                'token': key,
                'source': thumb_path.as_uri(),
                'gifSource': gif_path.as_uri(),
                'width': entry['width'],
                'height': entry['height'],
                'size': entry['size'] or gif_path.stat().st_size,
                'favorite': key in favs,
            }),
            flush=True,
        )
    _emit_meta(state, has_more=False)


def _read_cached(key):
    if not TOKEN_RE.fullmatch(key):
        raise ValueError('Invalid token')
    path = _find_gif_path(key)
    if path is None:
        sys.exit(EXIT_EXPIRED)
    try:
        data = path.read_bytes()
    except FileNotFoundError:
        sys.exit(EXIT_EXPIRED)
    if hashlib.sha256(data).hexdigest() != key:
        raise ValueError('Cache integrity check failed')
    return data, path


def copy(key, mode='gif'):
    if mode not in ('gif', 'url'):
        raise ValueError('Invalid copy mode')
    data, _ = _read_cached(key)
    with _state_lock():
        state = _load_state_unlocked()
        entry = _hydrate_entry(key, data, state)
        gif_lib, _ = _ensure_in_library(key, data)
        state['recents'] = [entry] + [r for r in state['recents'] if r['token'] != key]
        state['recents'] = state['recents'][:MAX_RECENTS]
        _save_state_unlocked(state)

    url = entry['url'] if MEDIA_RE.fullmatch(entry['url']) else ''
    helper = Path(__file__).with_name('gif-clipboard')
    helper_ok = helper.is_file() and os.access(helper, os.X_OK)

    if mode == 'url':
        if not url:
            raise ValueError('No URL available for GIF')
        if helper_ok:
            try:
                result = subprocess.run(
                    [str(helper), '--url', url],
                    start_new_session=True,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=6,
                )
                if result.returncode == 0:
                    _emit_meta(state)
                    return
            except (OSError, subprocess.SubprocessError):
                pass
        subprocess.run(
            ['/usr/bin/wl-copy', '--type', 'text/plain;charset=utf-8'],
            input=url.encode('utf-8'),
            check=True,
            start_new_session=True,
            timeout=10,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        _emit_meta(state)
        return

    if helper_ok:
        try:
            result = subprocess.run(
                [str(helper), url, gif_lib.as_uri()],
                input=data,
                start_new_session=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=6,
            )
            if result.returncode == 0:
                _emit_meta(state)
                return
        except (OSError, subprocess.SubprocessError):
            pass

    subprocess.run(
        ['/usr/bin/wl-copy', '--type', 'image/gif'],
        input=data,
        check=True,
        start_new_session=True,
        timeout=10,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    _emit_meta(state)


def favorite(key):
    if not TOKEN_RE.fullmatch(key):
        raise ValueError('Invalid token')
    with _state_lock():
        state = _load_state_unlocked()
        exists = any(f['token'] == key for f in state['favorites'])
        if exists:
            state['favorites'] = [f for f in state['favorites'] if f['token'] != key]
            is_fav = False
        else:
            data, _ = _read_cached(key)
            entry = _hydrate_entry(key, data, state)
            _ensure_in_library(key, data)
            state['favorites'] = [entry] + [f for f in state['favorites'] if f['token'] != key]
            state['favorites'] = state['favorites'][:MAX_FAVORITES]
            is_fav = True
        _save_state_unlocked(state)
    print(
        json.dumps({
            'type': 'favorite',
            'token': key,
            'favorite': is_fav,
            'favoritesCount': len(state['favorites']),
            'recentsCount': len(state['recents']),
        }),
        flush=True,
    )


def _resolve_target_folder(folder):
    if not folder:
        target = default_save_dir()
        target.mkdir(parents=True, exist_ok=True)
        return target
    if folder.startswith('file:///'):
        return Path(unquote(urlsplit(folder).path))
    if folder.startswith('~/') or folder == '~':
        target = Path(folder).expanduser()
        target.mkdir(parents=True, exist_ok=True)
        return target
    if folder.startswith('/'):
        target = Path(folder)
        target.mkdir(parents=True, exist_ok=True)
        return target
    raise ValueError('Invalid folder path')


def save(key, folder=''):
    data, _ = _read_cached(key)
    target = _resolve_target_folder(folder)
    path = target / ('gif-' + key[:12] + '.gif')
    if path.is_file() and path.stat().st_size == len(data) and path.read_bytes() == data:
        return
    if path.exists() or path.is_symlink():
        raise FileExistsError(str(path))
    fd, tmp_name = tempfile.mkstemp(dir=target, prefix='.tmp-gif-')
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(data)
        try:
            os.link(tmp_path, path)
        except OSError as exc:
            if exc.errno == errno.EEXIST:
                raise FileExistsError(str(path)) from exc
            # Fallback for filesystems without hardlink support (e.g. FAT32/exFAT).
            try:
                with path.open('xb') as out:
                    out.write(data)
            except BaseException:
                path.unlink(missing_ok=True)
                raise
    finally:
        tmp_path.unlink(missing_ok=True)


if __name__ == '__main__':
    commands = {
        'state': cmd_state,
        'list': cmd_list,
        'search': search,
        'trending': trending,
        'copy': copy,
        'favorite': favorite,
        'save': save,
    }
    if len(sys.argv) < 2 or sys.argv[1] not in commands:
        sys.exit(1)
    commands[sys.argv[1]](*sys.argv[2:])
