#!/bin/sh
# Shows that the tests behind the methods `EXH' and `GEN' of VERIFIED.md can
# fail. Each mutation changes one place of a source file, in a copy of the
# repository. The named test must pass without the mutation and must fail
# with it.
#
# Usage: test/mutations.sh
#
# The copy is in _build/mutations. The exit status is 0 if the tests reject
# every mutation. It is 1 if a test does not reject a mutation, and 2 if a
# mutation does not apply or does not compile.
set -e
cd "$(dirname "$0")/.."
copy=$PWD/_build/mutations
mkdir -p "$copy"
rm -rf "$copy/src" "$copy/include" "$copy/test"
cp -R src include test rebar.config "$copy/"
cd "$copy"

# rebar3 compiles a file again only if the time of the file has changed, and
# two changes in one second have the same time. The build is therefore
# deleted before each run.
#
# run_test KIND TEST: KIND is `test' or `generator', the option of rebar3.
run_test() {
    rm -rf _build
    rebar3 eunit "--$1=$2" >output.log 2>&1
}

# mutate KIND TEST FILE OLD NEW: OLD must occur exactly once in FILE.
mutate() {
    if ! run_test "$1" "$2"; then
        cat output.log
        echo "BROKEN   $2 fails without a mutation"
        exit 2
    fi
    cp "$3" original
    if ! OLD=$4 NEW=$5 perl -0pi -e \
        '$n = s/\Q$ENV{OLD}\E/$ENV{NEW}/g; END { exit($n == 1 ? 0 : 1) }' "$3"; then
        echo "BROKEN   $2: the mutation does not match one place of $3"
        exit 2
    fi
    rm -rf _build
    if ! rebar3 as test compile >output.log 2>&1; then
        cat output.log
        echo "BROKEN   $2: the mutation of $3 does not compile"
        exit 2
    fi
    if run_test "$1" "$2"; then
        echo "SURVIVED $2: $4"
        survived=$((survived + 1))
    elif grep -q 'Failures:' output.log; then
        echo "rejected $2"
    else
        cat output.log
        echo "BROKEN   $2 did not run"
        exit 2
    fi
    count=$((count + 1))
    cp original "$3"
}

count=0
survived=0

# Q1. A phase-two quorum needs one member more than the specification says.
mutate test peace_quorum_tests:exhaustive_matches_arithmetic_test src/peace_quorum.erl \
    'count_members(Members, Set) >= PhaseTwoSize' \
    'count_members(Members, Set) > PhaseTwoSize'

# D4. A torn record stays in the log.
mutate test peace_storage_wal_tests:torn_write_test src/peace_storage_wal.erl \
    '{ok, Contents, Offset}
            end' \
    '{ok, Contents, Offset + byte_size(Records)}
            end'

# D6. A damaged record is removed although a valid record follows it.
mutate test peace_storage_wal_tests:damaged_record_test src/peace_storage_wal.erl \
    'next_record(Candidate) =/= damaged orelse' \
    'next_record(Candidate) =:= damaged orelse'

# D6. The CRC of a record of a checkpoint is not compared.
for test in damaged_checkpoint_test damaged_stream_checkpoint_test; do
    mutate test "peace_storage_wal_tests:$test" src/peace_storage_wal.erl \
        'true ?= erlang:crc32([<<Length:64>>, Payload]) =:= Crc,' \
        'true ?= is_integer(Crc),'
done

# N9. The CRC of a stream is not compared.
mutate test peace_storage_wal_tests:incomplete_stream_test src/peace_storage_wal.erl \
    'snapshot_stream_end(Size, Crc, Wal = #wal{checkpoint = #checkpoint{size = Size, crc = Crc}})' \
    'snapshot_stream_end(Size, _Crc, Wal = #wal{checkpoint = #checkpoint{size = Size}})'

# N10. An incomplete encoding is accepted.
mutate test peace_snapshot_tests:damaged_test src/peace_snapshot.erl \
    'finish(#decoder{}) ->
    damaged.' \
    'finish(#decoder{}) ->
    {ok, {none, #{}, none}}.'

# D5. An open does not recover the `meta' of the log.
mutate generator peace_storage_tests:wal_test_ src/peace_storage_wal.erl \
    'meta = maps:get(meta, Batch, Meta),' \
    'meta = Meta,'

# D5. The entry at the index of a snapshot is not removed.
mutate generator peace_storage_tests:dets_test_ src/peace_storage_dets.erl \
    "{'=<', '\$1', Index}" \
    "{'<', '\$1', Index}"

echo "$count mutations, $survived not rejected."
[ "$survived" -eq 0 ]
