#!/bin/sh
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
protocols=$(pkg-config --variable=pkgdatadir wayland-protocols 2>/dev/null || echo /usr/share/wayland-protocols)
xml="$protocols/staging/ext-data-control/ext-data-control-v1.xml"
wayland-scanner client-header "$xml" "$tmp/control.h"
wayland-scanner private-code "$xml" "$tmp/control.c"
cc -Wall -Wextra -O2 -I"$tmp" clipboard.c "$tmp/control.c" -lwayland-client -o "$tmp/gif-clipboard"
mv -f "$tmp/gif-clipboard" gif-clipboard
