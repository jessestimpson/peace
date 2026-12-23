#!/bin/sh
# Runs the simulation workloads of dst/peace_dst_sweep.erl on a range of
# seeds.
#
# Usage: dst/sweep.sh -s FIRST [-n SEEDS] [-m MINUTES] [-w WORKLOAD]
#                     [-j JOBS] [-o DIR]
#
#   -s FIRST     The first seed.
#   -n SEEDS     The number of seeds. The default is 1. Each workload runs
#                each seed.
#   -m MINUTES   No run starts after this time. The default is 60.
#   -w WORKLOAD  The name of one workload. The default is every workload
#                without a planted bug. An unknown name prints the names.
#   -j JOBS      The number of nodes that run at the same time. The default
#                is the number of processors minus 2, and at least 1.
#   -o DIR       The directory of the results. The default is
#                _build/sweep. The script deletes earlier results in DIR.
#
# To repeat one run:
#
#   dst/sweep.sh -w WORKLOAD -s SEED
#
# An Erlang node runs at most 5 seeds of each workload. The simulation
# depends on the order of pids, and the pids of a node start again at the
# lowest value after about one million processes.
#
# A run is unreliable if the real clock decided a part of the schedule. The
# sweep discards an unreliable run without a violated invariant if a second
# run of the seed passes.
#
# DIR/failures.jsonl has one JSON object for each failure. DIR/summary.json
# has the numbers of runs, failures and discarded runs. The exit status is:
#
#   0  no run failed
#   1  at least one run failed
#   2  the sweep did not complete, for example because a node stopped
set -e
cd "$(dirname "$0")/.."
batch=5

# The script calls itself with `--worker' for each node that runs at the
# same time. A worker runs every JOBS-th batch of seeds.
if [ "$1" = "--worker" ]; then
    index=$2
    disk=$SWEEP_DIR/disk/$index
    mkdir -p "$disk"
    while :; do
        offset=$((index * batch))
        [ "$offset" -lt "$SWEEP_SEEDS" ] || break
        [ "$(date +%s)" -lt "$SWEEP_DEADLINE" ] || break
        count=$((SWEEP_SEEDS - offset))
        [ "$count" -le "$batch" ] || count=$batch
        first=$((SWEEP_FIRST + offset))
        # shellcheck disable=SC2086
        if ! PEACE_DST_DISK_DIR=$disk erl +S 1 -noshell $SWEEP_PATHS \
            -eval 'peace_dst_sweep:main().' \
            -extra "$SWEEP_DIR" "$SWEEP_WORKLOAD" "$first" "$count" "$SWEEP_DEADLINE" \
            >"$SWEEP_DIR/log-$first" 2>&1; then
            echo "The node for the seeds from $first on stopped:"
            head -c 4000 "$SWEEP_DIR/log-$first"
            echo "$first" >>"$SWEEP_DIR/broken"
            break
        fi
        grep -E '^(FAILED|DISCARDED) ' "$SWEEP_DIR/log-$first" || rm "$SWEEP_DIR/log-$first"
        index=$((index + SWEEP_JOBS))
    done
    exit 0
fi

first=
seeds=1
minutes=60
workload=all
dir=_build/sweep
jobs=$(($( (getconf _NPROCESSORS_ONLN || echo 3) 2>/dev/null) - 2))
[ "$jobs" -ge 1 ] || jobs=1
while getopts s:n:m:w:j:o: option; do
    case $option in
        s) first=$OPTARG ;;
        n) seeds=$OPTARG ;;
        m) minutes=$OPTARG ;;
        w) workload=$OPTARG ;;
        j) jobs=$OPTARG ;;
        o) dir=$OPTARG ;;
        *) exit 2 ;;
    esac
done
for number in "$first" "$seeds" "$minutes" "$jobs"; do
    case $number in
        '' | *[!0-9]*)
            echo "-s, -n, -m and -j need a number. -s is required." >&2
            exit 2
            ;;
    esac
done

rebar3 as dst,test compile >/dev/null || exit 2
build=_build/dst+test
paths="-pa $PWD/$build/lib/peace/ebin -pa $PWD/$build/lib/peace/dst"
if [ -d "$build/checkouts/eta" ]; then
    paths="$paths -pa $PWD/$build/checkouts/eta/ebin"
else
    paths="$paths -pa $PWD/$build/lib/eta/ebin"
fi

mkdir -p "$dir"
dir=$(cd "$dir" && pwd)
rm -f "$dir"/failures* "$dir"/runs-* "$dir"/log-* "$dir"/broken "$dir"/summary.json
SWEEP_DIR=$dir SWEEP_FIRST=$first SWEEP_SEEDS=$seeds SWEEP_WORKLOAD=$workload
SWEEP_JOBS=$jobs SWEEP_PATHS=$paths SWEEP_DEADLINE=$(($(date +%s) + minutes * 60))
export SWEEP_DIR SWEEP_FIRST SWEEP_SEEDS SWEEP_WORKLOAD SWEEP_JOBS SWEEP_PATHS SWEEP_DEADLINE

start=$(date +%s)
index=0
while [ "$index" -lt "$jobs" ]; do
    "$0" --worker "$index" &
    index=$((index + 1))
done
wait

find "$dir" -name 'failures-*.jsonl' -exec cat {} + >"$dir/failures.jsonl"
runs=$(find "$dir" -name 'runs-*' -exec awk '{ n += $1 } END { print n + 0 }' {} + | awk '{ n += $1 } END { print n + 0 }')
failures=$(wc -l <"$dir/failures.jsonl" | tr -d ' ')
# The logs of the nodes without a failure or a discarded run are deleted.
discarded=$(find "$dir" -maxdepth 1 -name 'log-*' -exec cat {} + | grep -c '^DISCARDED ' || true)
broken=false
[ ! -e "$dir/broken" ] || broken=true
[ "$runs" -gt 0 ] || broken=true
printf '{"first":%d,"runs":%d,"failures":%d,"discarded":%d,"broken":%s}\n' \
    "$first" "$runs" "$failures" "$discarded" "$broken" >"$dir/summary.json"
echo "$runs runs, $failures failures, $discarded discarded, $(($(date +%s) - start)) s. Results in $dir."
[ "$broken" = false ] || exit 2
[ "$failures" -eq 0 ] || exit 1
