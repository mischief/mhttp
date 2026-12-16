#!/bin/sh
# Fuzz targets with AFL++, ASan and UBSan, in parallel, at nice 19.
# usage: fuzz/run.sh [seconds [target ...]]
#        fuzz/run.sh replay target file ...
# Crashes land in build-fuzz/out/<target>/default/crashes.
set -eu

src=$(cd "$(dirname "$0")/.." && pwd)
b=$src/build-fuzz

if [ ! -d "$b" ]; then
	CC=afl-clang-fast meson setup "$b" "$src" -Dbuildtype=debugoptimized \
	    -Db_sanitize=address,undefined -Db_lundef=false
fi
ninja -C "$b" >/dev/null

export LUA_PATH="$src/?.lua;;" LUA_CPATH="$b/?.so;;"
export AFL_SKIP_CPUFREQ=1 AFL_NO_UI=1 AFL_I_DONT_CARE_ABOUT_MISSING_CRASHES=1
# Room above the C edges for Lua line coverage.
export AFL_MAP_SIZE=262144
export ASAN_OPTIONS=abort_on_error=1:symbolize=0:detect_leaks=0
export UBSAN_OPTIONS=halt_on_error=1:abort_on_error=1

if [ "${1:-}" = replay ]; then
	t=$2
	shift 2
	AFL_IGNORE_PROBLEMS=1 exec "$b/lfuzz" "$src/fuzz/$t.lua" "$@"
fi

secs=${1:-600}
[ $# -gt 0 ] && shift
targets=${*:-$(cd "$src/fuzz/corpus" && ls)}

mkdir -p "$b/out"
for t in $targets; do
	rm -rf "$b/out/$t.prev"
	[ ! -d "$b/out/$t" ] || mv "$b/out/$t" "$b/out/$t.prev"
	dict=$src/fuzz/dict/$t.dict
	[ -f "$dict" ] || dict=$src/fuzz/dict/http.dict
	nice -n 19 afl-fuzz -i "$src/fuzz/corpus/$t" -o "$b/out/$t" -x "$dict" \
	    -V "$secs" -- "$b/lfuzz" "$src/fuzz/$t.lua" >"$b/out/$t.log" 2>&1 &
done
wait
for t in $targets; do
	n=$(ls "$b/out/$t/default/crashes" 2>/dev/null | grep -vc README || true)
	h=$(ls "$b/out/$t/default/hangs" 2>/dev/null | wc -l)
	e=$(awk -F': *' '/^execs_done/ {print $2}' "$b/out/$t/default/fuzzer_stats" 2>/dev/null)
	echo "$t: execs ${e:-0}, crashes $n, hangs $h"
done
