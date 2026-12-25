%% Fault injection tests for `peace_storage_wal'. Each test damages the
%% files, or makes a file operation fail, and checks what the next open
%% recovers.
%%
%% The contract is:
%%   - A write that returned `ok' is recovered.
%%   - A write that returned an error is recovered completely or not at
%%     all.
%%   - Damage that loses a write that returned `ok' makes the open fail,
%%     except for damage to the last record of the log.
-module(peace_storage_wal_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ID, {peace_storage_wal_tests, node()}).
-define(IO, peace_storage_faulty_io).
-define(CHECK_MACHINE, {module, peace_test_machine, []}).

%% Three batches and the data that an open recovers after each.
b1() -> #{promised => {1, ?ID}, entries => [{1, entry(1, a)}, {2, entry(1, b)}]}.
b2() -> #{entries => [{2, {learned, value(1, b)}}, {3, entry(1, c)}]}.
b3() -> #{promised => {2, ?ID}}.

s1() -> #{promised => {1, ?ID}, entries => #{1 => entry(1, a), 2 => entry(1, b)}}.
s2() -> (s1())#{entries := #{1 => entry(1, a), 2 => {learned, value(1, b)}, 3 => entry(1, c)}}.
s3() -> (s2())#{promised := {2, ?ID}}.

%% A snapshot at index 2, and the data that an open recovers after it.
snap() -> #{snapshot => {2, {state, #{}, cfg}}, entries => [{4, entry(2, d)}]}.
s4() -> #{promised => {2, ?ID}, snapshot => {2, {state, #{}, cfg}}, entries => #{3 => entry(1, c), 4 => entry(2, d)}}.

entry(Round, X) -> {{Round, ?ID}, value(Round, X)}.
value(Round, X) -> {'$usr', {{Round, ?ID}, 0}, {put, X}}.

failed_sync_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open(Dir),
        {ok, W1} = peace_storage_wal:write(b1(), W0),
        ok = ?IO:arm({sync, eio}),
        ?assertEqual({error, {sync, eio}}, peace_storage_wal:write(b2(), W1)),
        ok = ?IO:disarm(),
        %% The record was written and not synced. Either result is correct.
        {_, Recovered} = open(Dir),
        ?assert(lists:member(Recovered, [s1(), s2()]))
    end).

%% An open writes the data that it recovers to a new file. If that fails, the
%% open returns an error, and the next open recovers the data. A server must
%% not use recovered data that is not durable.
failed_open_test() ->
    with_dir(fun(Dir) ->
        lists:foreach(
            fun(Fault) ->
                Sub = filename:join(Dir, integer_to_list(erlang:phash2(Fault))),
                OpenFails = fun() ->
                    ok = ?IO:arm(Fault),
                    ?assertMatch(
                        {error, {create_log, _}},
                        peace_storage_wal:open(?ID, #{dir => Sub, io => ?IO}),
                        Fault
                    ),
                    ok = ?IO:disarm()
                end,
                %% The first open has no log to recover.
                OpenFails(),
                {W0, _} = open(Sub),
                {ok, _} = peace_storage_wal:write(b1(), W0),
                OpenFails(),
                {_, Recovered} = open(Sub),
                ?assertEqual(s1(), Recovered, Fault),
                ?assertEqual([], filelib:wildcard(filename:join([Sub, "*", "*.tmp"])))
            end,
            [{sync, eio}, {write, 0, enospc}, {write, 8, enospc}, {rename, eio}]
        )
    end).

%% An open replaces the file of the log. The records are written again, so a
%% sync of the new file makes them durable. See "Recovered data is durable"
%% in `peace_storage_wal'.
open_writes_the_log_again_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open(Dir),
        {ok, _} = peace_storage_wal:write(b1(), W0),
        Log = log(Dir),
        {ok, Before} = file:read_file(Log),
        ok = file:make_link(Log, Log ++ ".old"),
        {W1, Recovered} = open(Dir),
        ?assertEqual(s1(), Recovered),
        ?assertEqual({ok, Before}, file:read_file(Log)),
        %% A write goes to the new file and not to the earlier file.
        {ok, _} = peace_storage_wal:write(b2(), W1),
        ?assertEqual({ok, Before}, file:read_file(Log ++ ".old")),
        {_, Recovered2} = open(Dir),
        ?assertEqual(s2(), Recovered2)
    end).

full_disk_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open(Dir),
        {ok, W1} = peace_storage_wal:write(b1(), W0),
        ok = ?IO:arm({write, 0, enospc}),
        ?assertEqual({error, {write, enospc}}, peace_storage_wal:write(b2(), W1)),
        ok = ?IO:disarm(),
        {W2, Recovered} = open(Dir),
        ?assertEqual(s1(), Recovered),
        %% The store is usable when the disk has space again.
        {ok, _} = peace_storage_wal:write(b2(), W2),
        {_, Recovered2} = open(Dir),
        ?assertEqual(s2(), Recovered2)
    end).

short_write_test() ->
    with_dir(fun(Dir) ->
        lists:foreach(
            fun(N) ->
                Sub = filename:join(Dir, integer_to_list(N)),
                {W0, _} = open(Sub),
                {ok, W1} = peace_storage_wal:write(b1(), W0),
                ok = ?IO:arm({write, N, enospc}),
                ?assertEqual({error, {write, enospc}}, peace_storage_wal:write(b2(), W1)),
                ok = ?IO:disarm(),
                {W2, Recovered} = open(Sub),
                ?assertEqual(s1(), Recovered, {short, N}),
                %% The open removed the partial record. A later write is
                %% recovered.
                {ok, _} = peace_storage_wal:write(b3(), W2),
                {_, Recovered2} = open(Sub),
                ?assertEqual((s1())#{promised := {2, ?ID}}, Recovered2, {short, N})
            end,
            [1, 4, 12, 15, 16, 17, 40]
        )
    end).

%% The log is cut at every length between the end of the first record and
%% the end of the second record. This is every torn write of the second
%% record.
torn_write_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open(Dir),
        {ok, W1} = peace_storage_wal:write(b1(), W0),
        Log = log(Dir),
        {ok, Before} = file:read_file(Log),
        {ok, _} = peace_storage_wal:write(b2(), W1),
        {ok, After} = file:read_file(Log),
        lists:foreach(
            fun(Size) ->
                ok = file:write_file(Log, binary:part(After, 0, Size)),
                {_, Recovered} = open(Dir),
                ?assertEqual(s1(), Recovered, {cut, Size}),
                ?assertEqual({ok, Before}, file:read_file(Log), {cut, Size})
            end,
            lists:seq(byte_size(Before), byte_size(After) - 1)
        ),
        %% A torn write that left zeros in place of the record.
        ok = file:write_file(Log, [Before, binary:copy(<<0>>, byte_size(After) - byte_size(Before))]),
        ?assertMatch({_, _}, open(Dir)),
        ?assertEqual({ok, Before}, file:read_file(Log))
    end).

%% Every byte of the first record is changed in turn. A valid record
%% follows the first record, so every change must make the open fail.
damaged_record_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open(Dir),
        {ok, W1} = peace_storage_wal:write(b1(), W0),
        Log = log(Dir),
        {ok, One} = file:read_file(Log),
        {ok, _} = peace_storage_wal:write(b2(), W1),
        {ok, Two} = file:read_file(Log),
        lists:foreach(
            fun(Pos) ->
                ok = file:write_file(Log, flip(Two, Pos)),
                ?assertMatch({error, {damaged_record, _, 12}}, peace_storage_wal:open(?ID, #{dir => Dir}), {flip, Pos})
            end,
            lists:seq(12, byte_size(One) - 1)
        ),
        %% Damage to the last record cannot be told apart from a torn write.
        %% The open removes the record.
        ok = file:write_file(Log, flip(Two, byte_size(Two) - 1)),
        {_, Recovered} = open(Dir),
        ?assertEqual(s1(), Recovered)
    end).

damaged_header_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open(Dir),
        {ok, _} = peace_storage_wal:write(b1(), W0),
        Log = log(Dir),
        {ok, Bin} = file:read_file(Log),
        ok = file:write_file(Log, flip(Bin, 3)),
        ?assertMatch({error, {damaged_header, _}}, peace_storage_wal:open(?ID, #{dir => Dir}))
    end).

damaged_checkpoint_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open(Dir),
        {ok, W1} = write_all([b1(), b2(), b3(), snap()], W0),
        ok = peace_storage_wal:close(W1),
        {_, Recovered} = open(Dir),
        ?assertEqual(s4(), Recovered),
        [Ckpt] = filelib:wildcard(filename:join([Dir, "*", "*.ckpt"])),
        {ok, Bin} = file:read_file(Ckpt),
        lists:foreach(
            fun(Pos) ->
                ok = file:write_file(Ckpt, flip(Bin, Pos)),
                ?assertMatch({error, {damaged_checkpoint, _}}, peace_storage_wal:open(?ID, #{dir => Dir}), {flip, Pos})
            end,
            lists:seq(0, byte_size(Bin) - 1)
        ),
        ok = file:write_file(Ckpt, binary:part(Bin, 0, byte_size(Bin) - 1)),
        ?assertMatch({error, {damaged_checkpoint, _}}, peace_storage_wal:open(?ID, #{dir => Dir}))
    end).

%% A checkpoint that fails leaves the previous generation complete.
failed_checkpoint_test() ->
    with_dir(fun(Dir) ->
        lists:foreach(
            fun(Fault) ->
                Sub = filename:join(Dir, integer_to_list(erlang:phash2(Fault))),
                {W0, _} = open(Sub),
                {ok, W1} = write_all([b1(), b2(), b3()], W0),
                ok = ?IO:arm(Fault),
                ?assertMatch({error, {checkpoint, _}}, write(snap(), W1), Fault),
                ok = ?IO:disarm(),
                {W2, Recovered} = open(Sub),
                ?assertEqual(s3(), Recovered, Fault),
                %% The open removed the temporary file.
                ?assertEqual([], filelib:wildcard(filename:join([Sub, "*", "*.tmp"]))),
                {ok, _} = write(snap(), W2),
                {_, Recovered2} = open(Sub),
                ?assertEqual(s4(), Recovered2, Fault)
            end,
            [{sync, eio}, {write, 0, enospc}, {write, 20, enospc}, {rename, eio}]
        )
    end).

%% A server that stopped between the rename of a checkpoint and the removal
%% of the previous generation leaves files of two generations. The open
%% uses the later generation and removes the files of the earlier one.
two_generations_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open(Dir),
        #{entries := Above} = snap(),
        {ok, W1} = write_all([b1(), b2(), b3(), #{entries => Above}], W0),
        Old = log(Dir),
        {ok, OldBin} = file:read_file(Old),
        {ok, _} = write(maps:with([snapshot], snap()), W1),
        ?assertNot(filelib:is_regular(Old)),
        ok = file:write_file(Old, OldBin),
        [New] = filelib:wildcard(filename:join([Dir, "*", "*.wal"])) -- [Old],
        %% The server stopped before it created the log of the new
        %% generation.
        ok = file:delete(New),
        {_, Recovered} = open(Dir),
        ?assertEqual(s4(), Recovered),
        ?assertNot(filelib:is_regular(Old)),
        ?assert(filelib:is_regular(New))
    end).

%% ---------------------------------------------------------------------------

open_chunked(Dir) ->
    {ok, W, Opened} = peace_storage_wal:open(?ID, #{dir => Dir, io => ?IO, checkpoint_sync_bytes => 64}),
    {W, load(W, Opened)}.

%% A snapshot that arrives as a stream. Writes between the chunks are part
%% of the checkpoint.
stream_checkpoint_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open_chunked(Dir),
        {ok, W1} = write_all([b1(), b2()], W0),
        {[First | Rest], Size, Crc} = encoded_parts(streamed()),
        ?assert(length(Rest) > 3),
        {ok, W2} = peace_storage_wal:snapshot_stream_begin(2, W1),
        ?assertEqual({error, checkpoint_in_progress}, peace_storage_wal:snapshot_stream_begin(3, W2)),
        ?assertEqual({error, snapshot_in_batch}, peace_storage_wal:write(snap(), W2)),
        {ok, W3} = peace_storage_wal:snapshot_stream_chunk(First, W2),
        {ok, W4} = peace_storage_wal:write(b3(), W3),
        W5 = stream(Rest, W4),
        {ok, _} = peace_storage_wal:snapshot_stream_end(Size, Crc, W5),
        Expected = #{promised => {2, ?ID}, snapshot => {2, streamed()}, entries => #{3 => entry(1, c)}},
        [Ckpt] = filelib:wildcard(filename:join([Dir, "*", "*.ckpt"])),
        %% The checkpoint holds the snapshot in more than one record.
        {ok, Bin} = file:read_file(Ckpt),
        ?assert(length(binary:matches(Bin, <<16#70656163:32>>)) > 3),
        {W6, Recovered} = open_chunked(Dir),
        ?assertEqual(Expected, Recovered),
        {ok, _} = peace_storage_wal:write(#{entries => [{4, entry(2, d)}]}, W6),
        {_, #{entries := Entries}} = open_chunked(Dir),
        ?assertEqual([3, 4], lists:sort(maps:keys(Entries)))
    end).

%% A stream that stops after any chunk leaves the previous generation. A
%% stream that is completed with another size or CRC is refused.
incomplete_stream_test() ->
    with_dir(fun(Dir) ->
        {Chunks, Size, Crc} = encoded_parts(streamed()),
        lists:foreach(
            fun(Count) ->
                Sub = filename:join(Dir, integer_to_list(Count)),
                {W0, _} = open_chunked(Sub),
                {ok, W1} = write_all([b1(), b2(), b3()], W0),
                {ok, W2} = peace_storage_wal:snapshot_stream_begin(2, W1),
                W3 = stream(lists:sublist(Chunks, Count), W2),
                ?assertMatch({error, _}, peace_storage_wal:snapshot_stream_end(Size, Crc bxor 1, W3)),
                _ = Count < length(Chunks) andalso
                    ?assertMatch({error, _}, peace_storage_wal:snapshot_stream_end(Size, Crc, W3)),
                ?assertEqual(s3(), element(2, open_chunked(Sub)), {chunks, Count}),
                ?assertEqual([], filelib:wildcard(filename:join([Sub, "*", "*.tmp"])))
            end,
            lists:seq(0, length(Chunks))
        )
    end).

%% A fault in any operation of a stream returns an error and leaves the
%% previous generation.
failed_stream_test() ->
    with_dir(fun(Dir) ->
        {Chunks, Size, Crc} = encoded_parts(streamed()),
        lists:foreach(
            fun(Fault) ->
                Sub = filename:join(Dir, integer_to_list(erlang:phash2(Fault))),
                {W0, _} = open_chunked(Sub),
                {ok, W1} = write_all([b1(), b2(), b3()], W0),
                {ok, W2} = peace_storage_wal:snapshot_stream_begin(2, W1),
                ok = ?IO:arm(Fault),
                ?assertMatch({error, {checkpoint, _}}, stream_to_end(Chunks, Size, Crc, W2), Fault),
                ok = ?IO:disarm(),
                ?assertEqual(s3(), element(2, open_chunked(Sub)), Fault)
            end,
            [{sync, eio}, {write, 0, enospc}, {write, 20, enospc}, {rename, eio}]
        )
    end).

%% Every byte of the checkpoint of a stream is changed in turn. `open/2'
%% reports every change.
damaged_stream_checkpoint_test() ->
    with_dir(fun(Dir) ->
        {Chunks, Size, Crc} = encoded_parts(streamed()),
        {W0, _} = open_chunked(Dir),
        {ok, W1} = write_all([b1(), b2()], W0),
        {ok, W2} = peace_storage_wal:snapshot_stream_begin(2, W1),
        {ok, _} = stream_to_end(Chunks, Size, Crc, W2),
        [Ckpt] = filelib:wildcard(filename:join([Dir, "*", "*.ckpt"])),
        {ok, Bin} = file:read_file(Ckpt),
        lists:foreach(
            fun(Pos) ->
                ok = file:write_file(Ckpt, flip(Bin, Pos)),
                ?assertMatch({error, {damaged_checkpoint, _}}, peace_storage_wal:open(?ID, #{dir => Dir}), {flip, Pos})
            end,
            lists:seq(0, byte_size(Bin) - 1)
        )
    end).

streamed() -> {maps:from_list([{K, integer_to_binary(K)} || K <- lists:seq(1, 40)]), #{}, cfg}.

encoded_parts(Snapshot) ->
    encode_parts(peace_snapshot:next(peace_snapshot:encoder(?CHECK_MACHINE, Snapshot, 50)), []).

encode_parts({chunk, Chunk, Encoder}, Chunks) ->
    encode_parts(peace_snapshot:next(Encoder), [Chunk | Chunks]);
encode_parts({done, Size, Crc}, Chunks) ->
    {lists:reverse(Chunks), Size, Crc}.

stream(Chunks, W0) ->
    lists:foldl(
        fun(Chunk, W) ->
            {ok, W1} = peace_storage_wal:snapshot_stream_chunk(Chunk, W),
            W1
        end,
        W0,
        Chunks
    ).

stream_to_end([], Size, Crc, W) ->
    peace_storage_wal:snapshot_stream_end(Size, Crc, W);
stream_to_end([Chunk | Rest], Size, Crc, W) ->
    case peace_storage_wal:snapshot_stream_chunk(Chunk, W) of
        {ok, Written} -> stream_to_end(Rest, Size, Crc, Written);
        {error, Reason} -> {error, Reason}
    end.

%% A record whose length field is larger than the rest of the checkpoint is
%% damaged. `open/2' does not try to read that many bytes.
oversized_record_length_test() ->
    with_dir(fun(Dir) ->
        {W0, _} = open(Dir),
        {ok, _} = write_all([b1(), b2(), b3(), snap()], W0),
        [Ckpt] = filelib:wildcard(filename:join([Dir, "*", "*.ckpt"])),
        {ok, <<Header:12/binary, Marker:32, _Length:64, Rest/binary>>} = file:read_file(Ckpt),
        ok = file:write_file(Ckpt, <<Header/binary, Marker:32, (1 bsl 62):64, Rest/binary>>),
        ?assertMatch({error, {damaged_checkpoint, _}}, peace_storage_wal:open(?ID, #{dir => Dir}))
    end).

open(Dir) ->
    {ok, W, Opened} = peace_storage_wal:open(?ID, #{dir => Dir, io => ?IO}),
    {W, load(W, Opened)}.

%% Reads the snapshot in the way that a server reads it.
load(W, Opened) ->
    Read = fun(Position) -> peace_storage_wal:snapshot_read(Position, W) end,
    {ok, Stored} = peace_storage:load_snapshot(Read, ?CHECK_MACHINE, Opened),
    Stored.

write_all(Batches, W0) ->
    {ok, lists:foldl(
        fun(Batch, W) ->
            {ok, W1} = write(Batch, W),
            W1
        end,
        W0,
        Batches
    )}.

%% Writes a batch. A snapshot in the batch is written as a stream, before
%% the rest of the batch.
write(Batch = #{snapshot := {Index, Snapshot}}, W0) ->
    {Chunks, Size, Crc} = encoded_parts(Snapshot),
    maybe
        {ok, W1} ?= peace_storage_wal:snapshot_stream_begin(Index, W0),
        {ok, W2} ?= stream_to_end(Chunks, Size, Crc, W1),
        peace_storage_wal:write(maps:remove(snapshot, Batch), W2)
    end;
write(Batch, W) ->
    peace_storage_wal:write(Batch, W).

log(Dir) ->
    [Log] = filelib:wildcard(filename:join([Dir, "*", "*.wal"])),
    Log.

flip(Bin, Pos) ->
    <<Before:Pos/binary, Byte, After/binary>> = Bin,
    <<Before/binary, (Byte bxor 16#55), After/binary>>.

%% `erlang:unique_integer/1' starts from the same values in every Erlang
%% node, so a later run of the tests gets the name of a directory of an
%% earlier run. A run that ends without its cleanup leaves the directory
%% with its data. Each test therefore deletes the directory before it uses
%% the directory, and again after the test.
with_dir(Fun) ->
    Dir = filename:join([
        filename:basedir(user_cache, "peace_tests"),
        "wal_" ++ integer_to_list(erlang:unique_integer([positive]))
    ]),
    _ = file:del_dir_r(Dir),
    try
        Fun(Dir)
    after
        peace_storage_faulty_io:disarm(),
        file:del_dir_r(Dir)
    end.
