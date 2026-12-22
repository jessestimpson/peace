#!/usr/bin/env bash
# Check one run of the code against the model.
#   usage: check_trace.sh <dir>
# <dir> contains TraceData.tla, TraceData.len and events.txt, as written by
# dst/peace_dst_trace.erl. The script exits 0 if the run is a behaviour of
# FlexiblePaxos.tla. Otherwise the script prints the first action that the
# model did not permit and exits 1. The TLC output is kept in <dir>/tlc.log.
set -euo pipefail
DIR="$(cd "${1:?usage: check_trace.sh <dir>}" && pwd)"
cd "$(dirname "$0")"
if [ -n "${TLA2TOOLS_JAR:-}" ]; then
  JAR="$TLA2TOOLS_JAR"
elif [ -f tla2tools.jar ]; then
  JAR="tla2tools.jar"
else
  JAR="vendor/tla2tools-v1.8.0.jar"
fi
LEN="$(cat "$DIR/TraceData.len")"
META="$(mktemp -d)"
trap 'rm -rf "$META"' EXIT

set +e
# The spec has one behaviour, so TLC uses one worker. -deadlock disables
# deadlock checking, because the behaviour ends after the last action.
#
# A check takes less than one second, and most of that time is the start of
# the JVM. The serial collector and the first compiler tier use less
# processor time than the defaults: 0.5 s instead of 1.9 s for a trace of
# 399 actions. Several checks run at the same time.
java -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -DTLA-Library="$DIR" -cp "$JAR" tlc2.TLC \
  -workers 1 -deadlock -noGenerateSpecTE -metadir "$META" \
  -config TraceFlexiblePaxos.cfg TraceFlexiblePaxos.tla >"$DIR/tlc.log" 2>&1
STATUS=$?
set -e

DEPTH="$(sed -n 's/^The depth of the complete state graph search is \([0-9]*\)\.$/\1/p' "$DIR/tlc.log")"
if [ "$STATUS" -eq 0 ] && [ "$DEPTH" = "$((LEN + 1))" ]; then
  echo "accepted: $LEN actions"
  exit 0
fi
if [ "$STATUS" -eq 0 ] && [ -n "$DEPTH" ]; then
  echo "REJECTED at action $DEPTH of $LEN:"
  sed -n "${DEPTH}p" "$DIR/events.txt"
  exit 1
fi
echo "ERROR: TLC exited $STATUS; see $DIR/tlc.log"
tail -20 "$DIR/tlc.log"
exit 2
