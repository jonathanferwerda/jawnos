#!/bin/sh
# Build the desktop's wake-word gate.
#
# The gate is the watch's own model + micro_features front-end compiled for the
# host, so nothing here is a second implementation: the tflite-micro sources and
# the model headers are the ones the firmware already ships. See README.md.
#
#   ./desktop/wakeword/build.sh                 # build for this machine
#   ./desktop/wakeword/build.sh --fw ~/jawnos-fw
#   ./desktop/wakeword/build.sh --out /tmp/wakeword
#
# Needs a C/C++ compiler and a jawnos-fw checkout (~/jawnos-fw by default). The
# installed desktop does not require either until the listener is turned on.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
# The installed desktop lives under ~/.local/share/jawnos/desktop, whose parent
# is not the jawn source tree. Prefer the tree the desktop's settings name, then
# the checkout this script sits in, then the house default.
JAWN_DIR=${JAWNOS_DIR:-}
if [ -z "$JAWN_DIR" ] || [ ! -f "$JAWN_DIR/jw/hey_jawn_model.h" ]; then
	for candidate in "$ROOT" "$HOME/jawnos" "$HOME/.local/share/jawnos"; do
		if [ -f "$candidate/jw/hey_jawn_model.h" ]; then
			JAWN_DIR=$candidate
			break
		fi
	done
fi
if [ -z "$JAWN_DIR" ]; then
	JAWN_DIR=$ROOT
fi
FW=${JAWNOS_FW:-}
if [ -z "$FW" ]; then
	for candidate in "$HOME/jawnos-fw" "$ROOT/../jawnos-fw"; do
		if [ -d "$candidate/watch-libs/micro_features" ]; then
			FW=$candidate
			break
		fi
	done
fi
FW=${FW:-$HOME/jawnos-fw}
STATE=${XDG_STATE_HOME:-$HOME/.local/state}
OUT="$STATE/jawnos/jawnos-wakeword"
CC=${CC:-cc}
CXX=${CXX:-c++}

while [ $# -gt 0 ]; do
	case "$1" in
		--fw) FW=$2; shift 2 ;;
		--out) OUT=$2; shift 2 ;;
		-h|--help)
			sed -n '2,12p' "$0"
			exit 0
			;;
		*) echo "build.sh: unknown option $1" >&2; exit 2 ;;
	esac
done

TFLM="$FW/tflm-src/esp-tflite-micro"
FEATURES="$FW/watch-libs/micro_features/src"
MODELS="$JAWN_DIR/jw"

for path in \
	"$TFLM/tensorflow/lite/micro/micro_interpreter.h" \
	"$FEATURES/jawn_micro_features.h" \
	"$MODELS/hey_jawn_model.h"
do
	if [ ! -f "$path" ]; then
		echo "build.sh: missing $path" >&2
		echo "  set JAWNOS_FW (or --fw) to the jawnos-fw checkout" >&2
		exit 1
	fi
done

TMP=$(mktemp -d "${TMPDIR:-/tmp}/jawnos-wakeword.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
FAIL="$TMP/failed"
OBJ="$TMP/obj"
mkdir -p "$OBJ"

INC="-I$TFLM -I$TFLM/third_party/flatbuffers/include \
	-I$TFLM/third_party/gemmlowp -I$TFLM/third_party/ruy \
	-I$TFLM/third_party/kissfft \
	-I$FEATURES -I$MODELS"
DEFS="-DTF_LITE_STATIC_MEMORY -DTF_LITE_DISABLE_X86_NEON"
WARN="-Wno-unused-parameter -Wno-sign-compare -Wno-missing-field-initializers \
	-Wno-double-promotion -Wno-type-limits"
CXXFLAGS="-std=c++17 -O2 -fno-exceptions -fno-rtti $DEFS $WARN $INC"
CFLAGS="-std=c11 -O2 $DEFS $WARN $INC"

# The interpreter and the kernels are all of tflite-micro except the tests and
# the Xtensa/CMSIS-NN acceleration, which do not exist on the host. The
# core/api and core/c files are the flatbuffer plumbing every kernel needs.
find "$TFLM/tensorflow/lite/micro" -name '*.cc' \
	! -path '*/testing/*' ! -path '*/kernels/esp_nn/*' ! -name '*_test.cc' > "$TMP/srcs"
find "$TFLM/tensorflow/lite/core/api" -name '*.cc' ! -name '*_test.cc' >> "$TMP/srcs"
find "$TFLM/tensorflow/lite/kernels/internal" -maxdepth 1 -name '*.cc' >> "$TMP/srcs"
find "$TFLM/tensorflow/lite/kernels/internal/reference" -maxdepth 1 -name '*.cc' >> "$TMP/srcs"
echo "$TFLM/tensorflow/lite/kernels/kernel_util.cc" >> "$TMP/srcs"
echo "$TFLM/tensorflow/lite/core/c/common.cc" >> "$TMP/srcs"
echo "$TFLM/tensorflow/compiler/mlir/lite/schema/schema_utils.cc" >> "$TMP/srcs"
echo "$TFLM/tensorflow/compiler/mlir/lite/core/api/error_reporter.cc" >> "$TMP/srcs"
find "$FEATURES/tensorflow/lite/experimental/microfrontend/lib" -maxdepth 1 \
	\( -name '*.c' -o -name '*.cc' \) >> "$TMP/srcs"
echo "$FEATURES/jawn_micro_features.cpp" >> "$TMP/srcs"

WORKERS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
[ "$WORKERS" -ge 2 ] || WORKERS=2
echo "Building jawnos-wakeword ($(wc -l < "$TMP/srcs" | tr -d ' ') sources, $WORKERS jobs)"

running=0
while IFS= read -r src; do
	case "$src" in
		*.c) compiler=$CC; flags=$CFLAGS ;;
		*) compiler=$CXX; flags=$CXXFLAGS ;;
	esac
	obj="$OBJ/$(printf '%s' "$src" | cksum | cut -d' ' -f1).o"
	(
		# shellcheck disable=SC2086
		$compiler $flags -c "$src" -o "$obj" 2> "$obj.log" || {
			echo "build.sh: failed: $src" >&2
			cat "$obj.log" >&2
			: > "$FAIL"
		}
		rm -f "$obj.log"
	) &
	running=$((running + 1))
	if [ "$running" -ge "$WORKERS" ]; then
		wait
		running=0
	fi
done < "$TMP/srcs"
wait

if [ -e "$FAIL" ]; then
	echo "build.sh: the wake-word gate did not compile" >&2
	exit 1
fi

# shellcheck disable=SC2086
$CXX $CXXFLAGS "$HERE/main.cpp" "$OBJ"/*.o -o "$TMP/jawnos-wakeword" -lm -pthread

mkdir -p "$(dirname "$OUT")"
install -m 0755 "$TMP/jawnos-wakeword" "$OUT"
echo "Installed $OUT"
echo "  models: hey_jawn, jawn_do, vad (from $MODELS)"
