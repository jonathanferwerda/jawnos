#!/bin/sh
# Build the JawnOS compositor. Needs wlroots 0.20 development headers and
# the Wayland/XKB development packages (on Arch: wlroots0.20 wayland
# libxkbcommon; on Debian: libwlroots-dev wayland-protocols libxkbcommon-dev).
#
#   sh desktop/compositor/build.sh [--if-stale] [OUT]
#
# --if-stale answers `fresh: OUT` (exit 0) when OUT is at least as new as the
# compositor's C sources, headers and XML; the pull's git watcher and the
# session wrapper use it so a landed source change never keeps the old binary.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT=
IF_STALE=0
for arg in "$@"; do
	case "$arg" in
		--if-stale) IF_STALE=1 ;;
		-h|--help)
			echo "usage: $0 [--if-stale] [OUT]"
			exit 0
			;;
		-*)
			echo "build.sh: unknown option: $arg" >&2
			exit 2
			;;
		*) OUT=$arg ;;
	esac
done
OUT=${OUT:-"$HERE/build/jawnos-compositor"}
CC=${CC:-cc}
PKG=${WLROOTS_PC:-wlroots-0.20}

if [ "$IF_STALE" = 1 ] && [ -x "$OUT" ]; then
	if [ -z "$(find "$HERE" -maxdepth 1 \( -name '*.c' -o -name '*.h' -o -name '*.xml' -o -name 'build.sh' \) -newer "$OUT" 2>/dev/null)" ]; then
		echo "fresh: $OUT"
		exit 0
	fi
fi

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
# Build beside the destination and rename it over the old binary: a running
# compositor keeps its own inode and never meets ETXTBSY.
TMP="$OUT.tmp.$$"
# shellcheck disable=SC2046
set -- $(pkg-config --cflags "$PKG" wayland-server xkbcommon libinput) \
	-std=c11 -O2 -g -Wall -Wextra -Wno-unused-parameter -Werror \
	-DWLR_USE_UNSTABLE \
	-I"$HERE" -I"$BUILD_DIR" "$HERE/main.c" "$HERE/wm.c" \
	"$HERE/ipc.c" "$HERE/config.c" "$HERE/background.c" "$HERE/titlebar.c" \
	"$HERE/input_config.c" -o "$TMP" \
	$(pkg-config --libs "$PKG" wayland-server xkbcommon libinput) -lm

echo "cc $*"
# shellcheck disable=SC2068
rc=0
"$CC" $@ || rc=$?
if [ "$rc" -ne 0 ]; then
	rm -f "$TMP"
	exit "$rc"
fi
chmod 0755 "$TMP"
mv -f "$TMP" "$OUT"
echo "built: $OUT"
