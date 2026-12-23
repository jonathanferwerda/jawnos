#!/bin/sh
# Build jawnos-lock-ui, the Wayland padlock lock screen client.
# Needs wayland-client, wayland-scanner and cairo development packages; the
# compositor's own ext-session-lock-v1 XML is vendored beside this script.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT=${1:-"$HERE/build/jawnos-lock-ui"}
CC=${CC:-cc}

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
# shellcheck disable=SC2046
set -- $(pkg-config --cflags wayland-client cairo) \
	-std=c11 -O2 -g -Wall -Wextra -Wno-unused-parameter -Werror \
	-I"$HERE" -I"$BUILD_DIR" "$HERE/lock_ui.c" "$PROTO_CODE" -o "$OUT" \
	$(pkg-config --libs wayland-client cairo) -lm

echo "cc $*"
# shellcheck disable=SC2068
exec "$CC" $@
