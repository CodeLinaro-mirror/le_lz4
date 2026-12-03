#!/bin/sh
# bench_9700k_count.sh : compression speed, LZ4_count() variant (commit W16) vs dev (commit BASE), on another cpu
#
# usage : sh tests/bench_9700k_count.sh /path/to/silesia.tar [workdir]
#   CCS="gcc-13 clang-18" sh ...   compilers (default : gcc clang)
#   LEVELS="1"                     levels (default : 1 2 9)
#   ROUNDS=5                       alternated runs per build (default : 3)
#   CORE=3                         cpu to pin, if taskset exists (default : 2)
# Both commits are built from this clone, with the default Makefile flags (JCC erratum mitigation included).
set -e
SILESIA=${1:?usage : sh tests/bench_9700k_count.sh /path/to/silesia.tar [workdir]}
case $SILESIA in /*) ;; *) SILESIA=$PWD/$SILESIA ;; esac
WORK=${2:-$PWD/bench_count}
case $WORK in /*) ;; *) WORK=$PWD/$WORK ;; esac
REPO=$(cd "$(dirname "$0")/.." && pwd)
CCS=${CCS:-"gcc clang"}
LEVELS=${LEVELS:-"1 2 9"}
ROUNDS=${ROUNDS:-3}
CORE=${CORE:-2}

BASE=e5b2e895   # dev
W16=797a38c1    # LZ4_count() compares its first 2 words with a single branch

PIN=""
command -v taskset >/dev/null 2>&1 && PIN="taskset -c $CORE"
mkdir -p "$WORK/bin"

for cc in $CCS; do
    for c in $BASE $W16; do
        b=$WORK/bin/lz4_${cc}_$c
        [ -x "$b" ] && continue
        rm -rf "$WORK/src" && mkdir -p "$WORK/src"
        git -C "$REPO" archive "$c" | tar -x -C "$WORK/src"
        make -s -C "$WORK/src" -j"$(nproc)" lz4 CC="$cc" >/dev/null
        cp -L "$WORK/src/lz4" "$b"
    done
done

# speed binary level : compression speed in MB/s
speed() {
    $PIN "$1" -b"$2" -i3 -T1 "$SILESIA" 2>&1 | tr '\r' '\n' | grep "MB/s" | tail -1 |
        sed 's/.*), *\([0-9.]*\) MB\/s.*/\1/'
}

echo "== cpu : $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2)"
for cc in $CCS; do echo "== $cc : $($cc --version | head -1)"; done
echo "== data : $SILESIA ; rounds : $ROUNDS ; dev $BASE -> w16 $W16"

# same compressed output (sanity)
for cc in $CCS; do
    for l in $LEVELS; do
        a=$($WORK/bin/lz4_${cc}_$BASE -$l -T1 -c "$SILESIA" | cksum)
        n=$($WORK/bin/lz4_${cc}_$W16 -$l -T1 -c "$SILESIA" | cksum)
        [ "$a" = "$n" ] || echo "!! $cc -$l : compressed outputs differ"
    done
done

# compression speed, builds alternated
for l in $LEVELS; do
    for cc in $CCS; do
        lo=""; ln=""; r=0
        while [ $r -lt "$ROUNDS" ]; do
            lo="$lo $(speed "$WORK/bin/lz4_${cc}_$BASE" "$l")"
            ln="$ln $(speed "$WORK/bin/lz4_${cc}_$W16" "$l")"
            r=$((r+1))
        done
        echo "$l $cc |$lo |$ln" | awk -F'|' '{
            split($1, h, " "); no = split($2, o, " "); nn = split($3, w, " ");
            so = 0; for (i = 1; i <= no; i++) so += o[i];
            sn = 0; for (i = 1; i <= nn; i++) sn += w[i];
            so /= no; sn /= nn;
            printf "-%s %-10s dev %7.1f  w16 %7.1f MB/s  %+5.1f%%   (dev :%s ; w16 :%s)\n", h[1], h[2], so, sn, (sn/so-1)*100, $2, $3 }'
    done
done

# optional : hardware counters at level 1 (needs perf)
if command -v perf >/dev/null 2>&1 && perf stat -e branch-misses true >/dev/null 2>&1; then
    echo "== perf stat, lz4 -1 -T1 (instructions, cycles, branch-misses)"
    for cc in $CCS; do
        for c in $BASE $W16; do
            v=$($PIN perf stat -x, -e instructions,cycles,branch-misses "$WORK/bin/lz4_${cc}_$c" -1 -T1 -c "$SILESIA" 2>&1 >/dev/null |
                cut -d, -f1 | tr '\n' ' ')
            echo "$cc $c : $v"
        done
    done
fi
