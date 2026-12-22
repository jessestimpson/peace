-module(peace_snapshot_tests).

-include_lib("eunit/include/eunit.hrl").

-define(PLAIN, {module, peace_test_machine, []}).
-define(PARTS, {module, peace_parts_machine, []}).

%% Every kind of machine state returns unchanged, for chunks smaller than a
%% length field, smaller than a part and larger than the encoding.
round_trip_test_() ->
    Large = maps:from_list([{K, binary:copy(<<K:32>>, 40)} || K <- lists:seq(1, 3000)]),
    States = [
        {?PLAIN, #{}},
        {?PLAIN, #{a => 1, <<"b">> => [2, 3]}},
        {?PLAIN, Large},
        {?PLAIN, [1, 2, 3]},
        {?PLAIN, none},
        {?PARTS, {state, 0, #{}}},
        {?PARTS, {state, 7, Large}}
    ],
    [
        ?_assertEqual({ok, snapshot(State)}, decode(Machine, encode(Machine, snapshot(State), ChunkBytes)))
     || {Machine, State} <- States, ChunkBytes <- [5, 100, 4096, 1 bsl 24]
    ].

%% The decoder takes pieces of any size.
pieces_of_one_byte_test() ->
    Snapshot = snapshot(#{a => 1, b => binary:copy(<<"x">>, 200)}),
    {Chunks, _Size, _Crc} = encode(?PLAIN, Snapshot, 64),
    Bytes = [<<Byte>> || <<Byte>> <= iolist_to_binary(Chunks)],
    ?assertEqual({ok, Snapshot}, decode(?PLAIN, {Bytes, 0, 0})).

%% A transfer needs chunks of one size, and the size and the CRC of the
%% encoding.
chunk_size_and_crc_test() ->
    {Chunks, Size, Crc} = encode(?PLAIN, snapshot(maps:from_keys(lists:seq(1, 5000), v)), 1000),
    {Full, [Last]} = lists:split(length(Chunks) - 1, Chunks),
    ?assert(length(Full) > 10),
    ?assertEqual([1000], lists:usort([iolist_size(Chunk) || Chunk <- Full])),
    ?assert(iolist_size(Last) =< 1000),
    ?assertEqual(Size, iolist_size(Chunks)),
    ?assertEqual(Crc, erlang:crc32(Chunks)).

%% A large map is encoded in many parts: the encoder does not hold the
%% encoding of the whole map after the first chunk.
encoder_holds_few_parts_test() ->
    Map = maps:from_list([{K, integer_to_binary(K)} || K <- lists:seq(1, 200000)]),
    Encoder = peace_snapshot:encoder(?PLAIN, snapshot(Map), 65536),
    {chunk, _Chunk, Next} = peace_snapshot:next(Encoder),
    {_Chunks, Size, _Crc} = encode(?PLAIN, snapshot(Map), 65536),
    ?assert(Size > 2000000),
    %% The cursor and the pending bytes, without the map that both share.
    Held = iolist_size([Bin || Bin <- binaries(Next)]),
    ?assert(Held < 300000, Held).

%% Damaged and incomplete encodings are refused.
damaged_test() ->
    {Chunks, _Size, _Crc} = encode(?PLAIN, snapshot(#{a => 1}), 1 bsl 20),
    Bytes = iolist_to_binary(Chunks),
    [
        ?assertEqual(damaged, decode(?PLAIN, {[binary:part(Bytes, 0, Length)], 0, 0}))
     || Length <- lists:seq(0, byte_size(Bytes) - 1)
    ],
    ?assertEqual(damaged, decode(?PLAIN, {[Bytes, <<0>>], 0, 0})),
    ?assertEqual(damaged, decode(?PLAIN, {[Bytes, Bytes], 0, 0})),
    ?assertEqual(damaged, decode(?PLAIN, {[<<3:64, "abc">>], 0, 0})),
    Unknown = term_to_binary({peace_snapshot, unknown}),
    ?assertEqual(damaged, decode(?PLAIN, {[<<(byte_size(Unknown)):64>>, Unknown], 0, 0})).

%% A machine without the callbacks cannot read parts that the callbacks
%% returned.
missing_callbacks_test() ->
    Encoding = encode(?PARTS, snapshot({state, 1, #{a => 1}}), 100),
    ?assertEqual(damaged, decode(?PLAIN, Encoding)).

%% `divide/2' returns chunks of one size that decode to the snapshot.
divide_test() ->
    Snapshot = snapshot(#{a => binary:copy(<<"x">>, 200)}),
    {Chunks, Size, _Crc} = encode(?PLAIN, Snapshot, 100),
    Bytes = iolist_to_binary(Chunks),
    lists:foreach(
        fun(ChunkBytes) ->
            Divided = peace_snapshot:divide(Bytes, ChunkBytes),
            ?assert(lists:all(fun(Chunk) -> byte_size(Chunk) =:= ChunkBytes end, lists:droplast(Divided))),
            ?assert(byte_size(lists:last(Divided)) > 0),
            ?assertEqual({ok, Snapshot}, peace_snapshot:decode(?PLAIN, Divided))
        end,
        [1, 64, Size - 1, Size, Size + 1]
    ).

snapshot(MachineState) ->
    Sessions = #{{client, N} => {window, N, #{N => {reply, N}}, N} || N <- lists:seq(1, 50)},
    {MachineState, Sessions, {config, [a, b, c]}}.

encode(Machine, Snapshot, ChunkBytes) ->
    collect(peace_snapshot:next(peace_snapshot:encoder(Machine, Snapshot, ChunkBytes)), []).

collect({chunk, Chunk, Encoder}, Chunks) ->
    collect(peace_snapshot:next(Encoder), [Chunk | Chunks]);
collect({done, Size, Crc}, Chunks) ->
    {lists:reverse(Chunks), Size, Crc}.

decode(Machine, {Chunks, _Size, _Crc}) ->
    peace_snapshot:decode(Machine, Chunks).

%% The binaries in the list of pending bytes of an encoder.
binaries(Encoder) ->
    [Pending] = [F || F = [Bin | _] <- tuple_to_list(Encoder), is_binary(Bin)],
    Pending.
