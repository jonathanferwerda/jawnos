#!/bin/sh
# Build the JawnOS compositor. Needs wlroots 0.20 development headers and
# the Wayland/XKB development packages (on Arch: wlroots0.20 wayland
# libxkbcommon; on Debian: libwlroots-dev wayland-protocols libxkbcommon-dev).
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT=${1:-"$HERE/build/jawnos-compositor"}
CC=${CC:-cc}
PKG=${WLROOTS_PC:-wlroots-0.20}

if ! command -v "$CC" >/dev/null 2>&1; then
	echo "build.sh: no C compiler ($CC)" >&2
	exit 1
fi
if ! pkg-config --exists "$PKG"; then
	echo "build.sh: pkg-config has no $PKG (wlroots 0.20 dev headers are required)" >&2
	exit 1
fi

BUILD_DIR=$(dirname -- "$OUT")
mkdir -p "$BUILD_DIR"
PROTO_HEADER="$BUILD_DIR/wlr-layer-shell-unstable-v1-protocol.h"
if [ ! -f "$PROTO_HEADER" ] \
		|| [ "$HERE/wlr-layer-shell-unstable-v1.xml" -nt "$PROTO_HEADER" ]; then
	if ! command -v wayland-scanner >/dev/null 2>&1; then
		echo "build.sh: wayland-scanner is required for the layer-shell protocol header" >&2
		exit 1
	fi
	wayland-scanner server-header \
		"$HERE/wlr-layer-shell-unstable-v1.xml" "$PROTO_HEADER"
fi
# shellcheck disable=SC2046
set -- $(pkg-config --cflags "$PKG" wayland-server xkbcommon libinput) \
	-std=c11 -O2 -g -Wall -Wextra -Wno-unused-parameter -Werror \
	-DWLR_USE_UNSTABLE \
	-I"$HERE" -I"$BUILD_DIR" "$HERE/main.c" "$HERE/wm.c" \
	"$HERE/ipc.c" "$HERE/config.c" "$HERE/background.c" "$HERE/titlebar.c" \
	"$HERE/input_config.c" -o "$OUT" \
	$(pkg-config --libs "$PKG" wayland-server xkbcommon libinput) -lm

echo "cc $*"
# shellcheck disable=SC2068
exec "$CC" $@
