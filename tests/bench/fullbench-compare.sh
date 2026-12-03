#!/bin/bash
# fullbench-compare.sh : compares the compression of two revisions with fullbench, at fixed effort (-n),
# in 32 and 64-bit : instructions, cycles (perf stat) and speed, median of 3 alternated rounds.
# usage : run from an lz4 clone without uncommitted changes
#   tests/bench/fullbench-compare.sh FILE REV_A REV_B [core]
#   (e.g. FILE = silesia.tar, REV_A = 41a5acf2, REV_B = origin/hybrid_single_exact)
# env : BITS (default "32 64"), FUNCS (default "1 2 3 9 14"), PASSES (default 5), ROUNDS (default 3)
# 32-bit builds need gcc-multilib. The clone returns to its starting branch at the end.
set -e
# the script checks out other revisions : run a copy, outside of the clone
case "$0" in /tmp/fullbench-compare.*) ;; *) cp "$0" /tmp/fullbench-compare.$$; exec bash /tmp/fullbench-compare.$$ "$@" ;; esac
F=$1; A=$2; B=$3; CORE=${4:-2}
BITS=${BITS:-"32 64"}; FUNCS=${FUNCS:-"1 2 3 9 14"}; PASSES=${PASSES:-5}; ROUNDS=${ROUNDS:-3}
[ -n "$B" ] || { echo "usage : $0 FILE REV_A REV_B [core]"; exit 1; }
[ -f "$F" ] || { echo "input not found : $F"; exit 1; }
[ -f tests/bench/fullbench.c ] || { echo "run this from the lz4 clone"; exit 1; }
git diff --quiet && git diff --cached --quiet || { echo "uncommitted changes : commit or stash them first"; exit 1; }
START=$(git symbolic-ref -q --short HEAD || git rev-parse HEAD)
git fetch -q origin
trap 'git checkout -q "$START"; make -C tests clean >/dev/null 2>&1' EXIT
for rev in "$A" "$B"; do
  git rev-parse -q --verify "$rev^{commit}" >/dev/null || { echo "unknown revision : $rev"; exit 1; }
  git checkout -q "$rev"
  for b in $BITS; do
    make -C tests clean >/dev/null
    if [ $b = 32 ]; then make -C tests fullbench MCM_CFLAGS=-m32 -j8 >/dev/null; else make -C tests fullbench -j8 >/dev/null; fi
    cp tests/fullbench /tmp/fb-$b-${rev##*/}
  done
done
for b in $BITS; do for rev in "$A" "$B"; do   # sanity : each binary supports -n and compresses
  /tmp/fb-$b-${rev##*/} --no-prompt -i1 -n1 -c2 "$F" 2>&1 | tr '\r' '\n' | grep -q "MB/s" || { echo "fb-$b-${rev##*/} doesn't run"; exit 1; }
done; done
OUT=/tmp/fullbench-compare_$(date +%Y%m%d-%H%M%S).txt; : > $OUT
for round in $(seq $ROUNDS); do for b in $BITS; do for c in $FUNCS; do for rev in "$A" "$B"; do
  res=$(taskset -c $CORE perf stat -x, -e instructions:u,cycles:u /tmp/fb-$b-${rev##*/} --no-prompt -i1 -n$PASSES -c$c "$F" 2>&1 | tr '\r' '\n')
  ins=$(echo "$res" | grep ',instructions' | cut -d, -f1); cyc=$(echo "$res" | grep ',cycles' | cut -d, -f1)
  mbs=$(echo "$res" | grep 'MB/s' | tail -1 | sed -E 's/.* ([0-9.]+) MB\/s.*/\1/')
  echo "$b $c ${rev##*/} $ins $cyc $mbs" | tee -a $OUT
done; done; done; done
python3 - "$OUT" "${A##*/}" "${B##*/}" <<'PY'
import sys, statistics, collections
out, a, b = sys.argv[1:4]
d = collections.defaultdict(lambda: collections.defaultdict(list))
for l in open(out):
    bits, c, n, i, cy, s = l.split(); d[(int(bits), int(c))][n].append((int(i), int(cy), float(s)))
print(f"\nmedians of the rounds ; deltas : {b} vs {a}")
print(f"{'bits':>4} {'func':>4} {'instructions':>13} {'cycles':>9} {'speed':>9}")
for (bits, c), v in sorted(d.items()):
    p = [statistics.median(x[k] for x in v[a]) for k in range(3)]
    h = [statistics.median(x[k] for x in v[b]) for k in range(3)]
    print(f"{bits:>4} {'-c'+str(c):>4} {100*(h[0]/p[0]-1):+12.3f}% {100*(h[1]/p[1]-1):+8.2f}% {100*(h[2]/p[2]-1):+8.2f}%")
print(f"\nraw results : {out}")
PY
