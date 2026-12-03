#!/bin/sh
# bench_9700k_count.sh : LZ4_count() variants vs dev, on another cpu
#   part 1 : compression speed (lz4 -b), levels 1 2 9
#   part 2 : misprediction rate of each branch of LZ4_count(), level 1 (needs perf with PEBS, python3, binutils)
#
# usage : sh tests/bench_9700k_count.sh /path/to/silesia.tar [workdir]
#   CCS="gcc-13 clang-18" sh ...   compilers (default : gcc clang)
#   LEVELS="1"                     levels of part 1 (default : 1 2 9)
#   ROUNDS=5                       alternated runs per build in part 1 (default : 3)
#   PARTS=2                        parts to run (default : 1 2)
#   CORE=3                         cpu to pin, if taskset exists (default : 2)
#   RUNS2=20                       runs per measurement in part 2 (default : 10)
# All commits are built from this clone, with the default Makefile flags (JCC erratum mitigation included), plus -g.
set -e
SILESIA=${1:?usage : sh tests/bench_9700k_count.sh /path/to/silesia.tar [workdir]}
case $SILESIA in /*) ;; *) SILESIA=$PWD/$SILESIA ;; esac
WORK=${2:-$PWD/bench_count}
case $WORK in /*) ;; *) WORK=$PWD/$WORK ;; esac
REPO=$(cd "$(dirname "$0")/.." && pwd)
CCS=${CCS:-"gcc clang"}
LEVELS=${LEVELS:-"1 2 9"}
ROUNDS=${ROUNDS:-3}
PARTS=${PARTS:-"1 2"}
CORE=${CORE:-2}
PEBS_MOD=${PEBS_MOD-":pp"}
RUNS2=${RUNS2:-10}

BASE=e5b2e895     # dev : first word peeled, then the loop (2 branch sites)
NOPEEL=0ff63cc1   # no peeled word, the loop does everything (1 site)
PEEL2=3375573a    # words 1 and 2 peeled, then the loop (3 sites)
W16=797a38c1      # words 1 and 2 compared together, a single branch, then the loop
VARIANTS="$NOPEEL $PEEL2 $W16"
name() { case $1 in $BASE) echo dev ;; $NOPEEL) echo nopeel ;; $PEEL2) echo peel2 ;; $W16) echo w16 ;; esac; }

PIN=""
command -v taskset >/dev/null 2>&1 && PIN="taskset -c $CORE"
mkdir -p "$WORK/bin"

for c in $BASE $VARIANTS; do
    if [ ! -d "$WORK/src_$c" ]; then
        mkdir -p "$WORK/src_$c"
        git -C "$REPO" archive "$c" | tar -x -C "$WORK/src_$c"
    fi
    for cc in $CCS; do
        b=$WORK/bin/lz4_${cc}_$c
        [ -x "$b" ] && continue
        make -s -C "$WORK/src_$c" clean >/dev/null
        CFLAGS=-g make -s -C "$WORK/src_$c" -j"$(nproc)" lz4 CC="$cc" >/dev/null
        cp -L "$WORK/src_$c/lz4" "$b"
    done
done

echo "== cpu : $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2)"
for cc in $CCS; do echo "== $cc : $($cc --version | head -1)"; done
echo "== data : $SILESIA"

# same compressed output (sanity)
for cc in $CCS; do
    for l in $LEVELS; do
        a=$($WORK/bin/lz4_${cc}_$BASE -$l -T1 -c "$SILESIA" | cksum)
        for c in $VARIANTS; do
            n=$($WORK/bin/lz4_${cc}_$c -$l -T1 -c "$SILESIA" | cksum)
            [ "$a" = "$n" ] || echo "!! $cc -$l $(name $c) : compressed output differs from dev"
        done
    done
done

# speed binary level : compression speed in MB/s
speed() {
    $PIN "$1" -b"$2" -i3 -T1 "$SILESIA" 2>&1 | tr '\r' '\n' | grep "MB/s" | tail -1 |
        sed 's/.*), *\([0-9.]*\) MB\/s.*/\1/'
}

case " $PARTS " in *" 1 "*)
echo "== part 1 : compression speed, lz4 -b -T1, mean of $ROUNDS alternated rounds"
for l in $LEVELS; do
    for cc in $CCS; do
        for c in $VARIANTS; do
            lo=""; ln=""; r=0
            while [ $r -lt "$ROUNDS" ]; do
                lo="$lo $(speed "$WORK/bin/lz4_${cc}_$BASE" "$l")"
                ln="$ln $(speed "$WORK/bin/lz4_${cc}_$c" "$l")"
                r=$((r+1))
            done
            echo "$l $cc $(name $c) |$lo |$ln" | awk -F'|' '{
                split($1, h, " "); no = split($2, o, " "); nn = split($3, w, " ");
                so = 0; for (i = 1; i <= no; i++) so += o[i];
                sn = 0; for (i = 1; i <= nn; i++) sn += w[i];
                so /= no; sn /= nn;
                printf "-%s %-10s %-7s dev %7.1f -> %7.1f MB/s  %+5.1f%%   (dev :%s ; %s :%s)\n",
                       h[1], h[2], h[3], so, sn, (sn/so-1)*100, $2, h[3], $3 }'
        done
    done
done ;;
esac

case " $PARTS " in *" 2 "*)
echo "== part 2 : misprediction rate of each branch of LZ4_count(), lz4 -1 -T1, $RUNS2 runs"
if ! command -v python3 >/dev/null 2>&1 || ! command -v addr2line >/dev/null 2>&1; then
    echo "skipped : needs python3 and addr2line"
elif ! perf record -q -e "branch-misses$PEBS_MOD" -o "$WORK/test.data" true >/dev/null 2>&1; then
    echo "skipped : perf can't sample branch-misses$PEBS_MOD (try : sudo sysctl kernel.perf_event_paranoid=1)"
else
    for cc in $CCS; do
        for c in $BASE $VARIANTS; do
            b=$WORK/bin/lz4_${cc}_$c
            # periods keep the sample rate low enough to avoid throttling (checked by the coverage line)
            for ev in branches:100003 branch-misses:10007; do
                $PIN perf record -q -e "${ev%%:*}$PEBS_MOD" -c "${ev#*:}" -o "$WORK/p.data" -- sh -c \
                    "i=0; while [ \$i -lt $RUNS2 ]; do $b -1 -T1 -c '$SILESIA' >/dev/null; i=\$((i+1)); done" >/dev/null 2>&1
                perf script -i "$WORK/p.data" -F ip,sym,symoff,dso 2>/dev/null > "$WORK/p_${ev%%:*}.txt"
            done
            cnt=$($PIN perf stat -x, -e branches,branch-misses "$b" -1 -T1 -c "$SILESIA" 2>&1 >/dev/null | cut -d, -f1 | tr '\n' ' ')
            echo "-- $cc $(name $c)"
            python3 - "$b" "$WORK/src_$c/lib/lz4.c" "$WORK/p_branches.txt" 100003 "$WORK/p_branch-misses.txt" 10007 "$RUNS2" $cnt <<'PY'
import sys, re, subprocess, collections
bin_, src, br_txt, pbr, mi_txt, pmi = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5], int(sys.argv[6])
runs = float(sys.argv[7]); cbr, cmi = float(sys.argv[8]), float(sys.argv[9])
nm = {}
for l in subprocess.run(['nm', bin_], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3 and p[1] in 'tTwW':
        nm.setdefault(p[2], int(p[0], 16))
pat = re.compile(r'^\s*[0-9a-f]+\s+(\S+)\+0x([0-9a-f]+)\s+\((.*)\)\s*$')
def load(path):
    c = collections.Counter(); total = 0
    for l in open(path):
        m = pat.match(l)
        total += 1
        if m and m.group(3) == bin_ and m.group(1) in nm:
            c[nm[m.group(1)] + int(m.group(2), 16)] += 1
    return c, total
br, brtot = load(br_txt)
mi, mitot = load(mi_txt)
addrs = sorted(set(br) | set(mi))
out = subprocess.run(['addr2line', '-i', '-f', '-a', '-e', bin_] + ['0x%x' % a for a in addrs],
                     capture_output=True, text=True).stdout.splitlines()
line_of = {}; cur = None; i = 0
while i < len(out):
    if out[i].startswith('0x'):
        cur = int(out[i], 16); i += 1
    else:
        if out[i] == 'LZ4_count' and cur not in line_of and i + 1 < len(out):
            line_of[cur] = out[i + 1].split(':')[-1].split()[0]
        i += 2
lb = collections.Counter(); lm = collections.Counter()
for a, n in br.items():
    if a in line_of: lb[line_of[a]] += n
for a, n in mi.items():
    if a in line_of: lm[line_of[a]] += n
text = open(src).read().splitlines()
for ln in sorted(set(lb) | set(lm), key=lambda x: int(x) if x.isdigit() else 0):
    eb = lb[ln] * pbr / runs / 1e6; em = lm[ln] * pmi / runs / 1e6
    rate = '%5.1f %%' % (100.0 * em / eb) if lb[ln] >= 20 else '   n/a'
    code = text[int(ln) - 1].strip()[:60] if ln.isdigit() and int(ln) <= len(text) else ''
    print('  line %4s : %7.2f M branches, %6.2f M mispredicted, rate %s   %s' % (ln, eb, em, rate, code))
sb = sum(lb.values()) * pbr / runs / 1e6; sm = sum(lm.values()) * pmi / runs / 1e6
print('  LZ4_count total : %.1f M branches, %.2f M mispredicted, per run' % (sb, sm))
print('  coverage (sampled / counted, whole program, ~100 %% expected) : branches %.0f %%, mispredicted %.0f %%' %
      (100.0 * brtot * pbr / runs / cbr, 100.0 * mitot * pmi / runs / cmi))
PY
        done
    done
fi ;;
esac
