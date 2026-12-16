# GIF Search

A bar widget and keyboard-driven GIF picker for the Omarchy shell. Search Tenor GIFs, browse trending GIFs, preview animations on hover, keep offline recents and favorites, and copy or save animated GIFs directly from the bar.

![GIF Search preview](preview.png)

## Features

- **Bar widget & keyboard panel:** Left-click the bar icon (or bind a global hotkey) to open a native `KeyboardPanel` that follows your active Omarchy theme, font, motion settings, and language live.
- **Trending, Recents & Favorites:** Opens straight into your recent GIFs or live Tenor trending GIFs, with one-click reaction chips (*Thumbs up*, *Laugh*, *Applause*, *Facepalm*, *Celebrate*) and persistent offline favorites (`$XDG_DATA_HOME/io.github.thismortalshade-crypto.gif-search/`).
- **Animated preview on hover / selection:** Keeps the grid lightweight with static PNG thumbnails and plays an `AnimatedImage` preview only for the currently hovered or keyboard-selected GIF.
- **Copy GIF or copy link:** Left-click or `Enter` copies the animated GIF to your Wayland clipboard; right-click, `Shift+Enter`, or the **Copy link** button copies the Tenor URL instead.
- **Save & pagination:** Save copied GIFs to `~/Pictures/GIFs` (respecting `XDG_PICTURES_DIR`), a custom configured folder, or any directory via the native folder picker, and load additional result pages with **Load more**.
- **Dimensions & file-size readout:** Shows the hovered or selected GIF's resolution and size (e.g. `480×270 · 1.2 MB`) in the status bar.
- **Keyboard friendly:**
  - `Up` / `Down` in the search box recalls recent search history (`Down` / `Tab` enters the grid)
  - Arrow keys or `h` / `j` / `k` / `l` move through the grid
  - `Enter` / `Space` copies the GIF (`Shift+Enter` copies the Tenor link)
  - `f` toggles favorite on the selected GIF
  - `/` returns focus to the search field
  - `Esc` closes the panel from anywhere
- **Shell-native & safe:** Uses qualified `qs.Commons`, `Text.PlainText` for all UI strings, fixed HTTPS endpoints (`tenor.com` and `media.tenor.com` with no redirects and bounded sizes/timeouts), SHA-256 content-addressed cache entries, 80 MB / 1-hour cache pruning in `$XDG_CACHE_HOME`, and `i18n/en.json` translations. No background processes or timers run when idle, and no elevated privileges or background services are required.

## Dependencies

All runtime dependencies are included in a stock Omarchy installation (`omarchy-base.packages`):

- `python3` (standard library only — no third-party Python packages required)
- `ffmpeg` — non-blank GIF thumbnail extraction
- `curl` — on-demand HTTPS requests to `tenor.com` and `media.tenor.com`
- `wl-copy` (`wl-clipboard`) — Wayland clipboard support out of the box

### Optional multi-MIME Wayland helper (`clipboard.c`)

Out of the box, copying uses `wl-copy`. If you want simultaneous `image/gif`, `text/uri-list`, and `text/plain` URL fallback offers in a single clipboard selection (useful across browsers, Electron apps, terminals, and chat clients), you can optionally compile the included C helper locally:

```bash
cd ~/.config/omarchy/plugins/io.github.thismortalshade-crypto.gif-search
./build.sh
```

Building the optional helper requires a C compiler (`cc`), `wayland-scanner`, `wayland-protocols`, and `libwayland-client`. If not built, the plugin automatically uses `wl-copy`.

## Install

```bash
omarchy plugin add https://github.com/thismortalshade-crypto/omarchy-gif-search --enable
```

To place it in a specific bar section:

```bash
omarchy bar put io.github.thismortalshade-crypto.gif-search --section right
```

To summon or toggle the panel with a global Hyprland keybinding, bind a shortcut to:

```bash
omarchy-shell shell toggle io.github.thismortalshade-crypto.gif-search
```

## Configuration

Optional per-plugin settings can be configured in `~/.config/omarchy/shell.json` under `io.github.thismortalshade-crypto.gif-search`:

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `autoClose` | boolean | `false` | Automatically close the panel after copying a GIF or link. |
| `animateOnHover` | boolean | `true` | Play an animated preview on the hovered or selected grid tile. |
| `showTrending` | boolean | `true` | Load trending Tenor GIFs on first open when recents are empty. |
| `maxResults` | integer (`6`–`36`) | `12` | Number of animated GIFs loaded per page. |
| `defaultSaveDir` | string | `""` | Custom default save directory (`~/...` or absolute path; defaults to `XDG_PICTURES_DIR/GIFs`). |

## Update

```bash
omarchy plugin update io.github.thismortalshade-crypto.gif-search
```

## Remove

```bash
omarchy plugin remove io.github.thismortalshade-crypto.gif-search
```

## License

MIT — see [LICENSE](LICENSE).
