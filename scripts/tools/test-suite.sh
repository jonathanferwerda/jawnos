#!/bin/sh
# Run the tests a change selects, or the suite, from the repo root.
#
# Answers: "which tests does this change select, and do they pass?"
# Usage: test-suite.sh [--full | --nightly | --files PATH...]
#                      [--jobs N | --serial | --quiet] [--dry-run]
# Example: test-suite.sh --files lib/JawnOS.pm
# WRITES: the tests' own temporary sandboxes; this tool edits no source.

set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"

usage() {
	cat <<'USAGE'
usage: test-suite.sh [--full | --nightly | --files PATH...]
                     [--jobs N | --serial | --quiet] [--dry-run]

  (no mode)   the picker when the working tree differs from HEAD, else the suite
  --full      the full non-nightly suite (scripts/run_tests.pl)
  --nightly   the nightly suite too (scripts/run_tests.pl --nightly)
  --files P   the picker restricted to PATHs
  --jobs N    run N test files at once
  --serial    run one file at a time
  --quiet     the runner's quiet output
  --dry-run   print the command and exit
USAGE
}

print_cmd() {
	printf '%s' "$1"
	shift
	for arg in "$@"; do
		printf ' %s' "$arg"
	done
	printf '\n'
}

mode=
want_files=
jobs=
serial=0
quiet=0
dry=0

while [ $# -gt 0 ]; do
	case $1 in
		--full)
			if [ -n "$mode" ] && [ "$mode" != full ]; then
				echo "test-suite: pick one mode (--full, --nightly, --files)" >&2
				exit 2
			fi
			mode=full
			;;
		--nightly)
			if [ -n "$mode" ] && [ "$mode" != nightly ]; then
				echo "test-suite: pick one mode (--full, --nightly, --files)" >&2
				exit 2
			fi
			mode=nightly
			;;
		--files)
			if [ -n "$mode" ] && [ "$mode" != files ]; then
				echo "test-suite: pick one mode (--full, --nightly, --files)" >&2
				exit 2
			fi
			mode=files
			shift
			if [ $# -eq 0 ] || [ "${1#--}" != "$1" ]; then
				echo "test-suite: --files needs at least one path" >&2
				exit 2
			fi
			while [ $# -gt 0 ]; do
				case $1 in
					--*) break ;;
					*)
						if [ -n "$want_files" ]; then
							want_files="$want_files $1"
						else
							want_files=$1
						fi
						shift
						;;
				esac
			done
			continue
			;;
		--jobs)
			shift
			if [ $# -eq 0 ]; then
				echo "test-suite: --jobs needs a positive number" >&2
				exit 2
			fi
			jobs=$1
			;;
		--jobs=*) jobs=${1#--jobs=} ;;
		--serial) serial=1 ;;
		--quiet) quiet=1 ;;
		--dry-run) dry=1 ;;
		--help|-h) usage; exit 0 ;;
		*)
			echo "test-suite: unknown option: $1" >&2
			usage >&2
			exit 2
			;;
	esac
	shift
done

if [ -n "$jobs" ]; then
	case $jobs in
		*[!0-9]*|'')
			echo "test-suite: --jobs needs a positive number" >&2
			exit 2
			;;
	esac
	if [ "$jobs" -lt 1 ]; then
		echo "test-suite: --jobs needs a positive number" >&2
		exit 2
	fi
fi

# Runner switches, in one stable order, for the commands that call run_tests.pl
# themselves. The picker's own --run takes none: see the picker branch below.
runner=
if [ -n "$jobs" ]; then
	runner="--jobs $jobs"
fi
if [ "$serial" = 1 ]; then
	runner="${runner:+$runner }--serial"
fi
if [ "$quiet" = 1 ]; then
	runner="${runner:+$runner }--quiet"
fi

# Default: a tree that differs from HEAD (untracked files included) goes through
# the picker; a clean tree runs the whole non-nightly suite.
if [ -z "$mode" ]; then
	if [ -n "$(git --no-optional-locks status --porcelain 2>/dev/null)" ]; then
		mode=picker
		why='working tree vs HEAD'
	else
		mode=full
		why='working tree is clean'
	fi
else
	case $mode in
		full) why='--full' ;;
		nightly) why='--nightly' ;;
		files) why='--files' ;;
	esac
fi

case $mode in
	full)
		set -- perl scripts/run_tests.pl
		if [ -n "$runner" ]; then
			set -- "$@" $runner
		fi
		echo "test-suite: full suite ($why)"
		;;
	nightly)
		set -- perl scripts/run_tests.pl --nightly
		if [ -n "$runner" ]; then
			set -- "$@" $runner
		fi
		echo "test-suite: nightly suite ($why)"
		;;
	picker|files)
		set -- perl scripts/tests_for.pl
		if [ "$mode" = files ]; then
			set -- "$@" --files $want_files
		fi
		echo "test-suite: picker ($why)"
		if [ -z "$runner" ]; then
			set -- "$@" --run
			if [ "$dry" = 1 ]; then
				print_cmd "$@"
				exit 0
			fi
			exec "$@"
		fi

		# --jobs/--serial/--quiet ride the picker's --run forwarding, but this
		# path hand-builds the runner command, so ask the picker for the same
		# gate-tier selection its --run defaults to, as JSON, and hand that
		# selection to run_tests.pl with the switches.
		if [ "$dry" = 1 ]; then
			print_cmd "$@" --json --gate
			printf 'then: perl scripts/run_tests.pl %s <selected tests>\n' "$runner"
			exit 0
		fi
		json=$("$@" --json --gate) || exit $?
		TS_JSON=$json exec perl -MJSON::PP -e '
			my $j = decode_json($ENV{TS_JSON});
			unless (@{ $j->{tests} }) {
				print "no test needs to run for this change\n";
				exit 0;
			}
			exec $^X, "scripts/run_tests.pl", @ARGV,
				($j->{full} ? () : @{ $j->{tests} });
		' -- $runner
		;;
esac

if [ "$dry" = 1 ]; then
	print_cmd "$@"
	exit 0
fi

exec "$@"
