#!/bin/sh
# Build jawnos-lock-ui, the Wayland padlock lock screen client.
# Needs wayland-client, wayland-scanner and cairo development packages; the
# compositor's own ext-session-lock-v1 XML is vendored beside this script.
#
#   sh desktop/compositor/build-lock.sh [--if-stale] [OUT]
#
# --if-stale answers `fresh: OUT` (exit 0) when OUT is at least as new as
# lock_ui.c and the vendored protocol XML.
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
			echo "build-lock.sh: unknown option: $arg" >&2
			exit 2
			;;
		*) OUT=$arg ;;
	esac
done
OUT=${OUT:-"$HERE/build/jawnos-lock-ui"}
CC=${CC:-cc}

if [ "$IF_STALE" = 1 ] && [ -x "$OUT" ]; then
	if [ -z "$(find "$HERE" -maxdepth 1 \( -name 'lock_ui.c' -o -name 'ext-session-lock-v1.xml' -o -name 'build-lock.sh' \) -newer "$OUT" 2>/dev/null)" ]; then
		echo "fresh: $OUT"
		exit 0
	fi
fi

if ! command -v "$CC" >/dev/null 2>&1; then
	echo "build-lock.sh: no C compiler ($CC)" >&2
	exit 1
fi
for pkg in wayland-client cairo; do
	if ! pkg-config --exists "$pkg"; then
		echo "build-lock.sh: pkg-config has no $pkg (wayland-client and cairo development packages are required)" >&2
		exit 1
	fi
done
if ! command -v wayland-scanner >/dev/null 2>&1; then
	echo "build-lock.sh: wayland-scanner is required for the session-lock protocol" >&2
	exit 1
fi

BUILD_DIR=$(dirname -- "$OUT")
mkdir -p "$BUILD_DIR"
CLIENT_HEADER="$BUILD_DIR/ext-session-lock-v1-client-protocol.h"
PROTO_CODE="$BUILD_DIR/ext-session-lock-v1-protocol.c"
XML="$HERE/ext-session-lock-v1.xml"
if [ ! -f "$CLIENT_HEADER" ] || [ "$XML" -nt "$CLIENT_HEADER" ]; then
	wayland-scanner client-header "$XML" "$CLIENT_HEADER"
fi
if [ ! -f "$PROTO_CODE" ] || [ "$XML" -nt "$PROTO_CODE" ]; then
	wayland-scanner private-code "$XML" "$PROTO_CODE"
fi
TMP="$OUT.tmp.$$"
# shellcheck disable=SC2046
set -- $(pkg-config --cflags wayland-client cairo) \
	-std=c11 -O2 -g -Wall -Wextra -Wno-unused-parameter -Werror \
	-I"$HERE" -I"$BUILD_DIR" "$HERE/lock_ui.c" "$PROTO_CODE" -o "$TMP" \
	$(pkg-config --libs wayland-client cairo) -lm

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
