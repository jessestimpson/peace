%% @doc Encodes and decodes a snapshot one part at a time.
%%
%% A snapshot holds the machine state, the session table and the applied
%% configuration (see `peace_core:snapshot()'). This module divides
%% the snapshot into parts and encodes each part as a term of its own. The
%% caller holds one chunk of the encoding at a time.
%%
%% `peace_server' uses this encoding for the snapshots that it stores and
%% for the snapshots that it sends to another server.
%%
%% == Encoding ==
%%
%% `encoder/3' returns an encoder. Each call of `next/1' returns one chunk.
%% Every chunk except the last chunk holds the same number of bytes. The
%% result `done' holds the size and the CRC of the encoding.
%%
%% The encoder refers to the snapshot as of the call of `encoder/3'. The
%% caller can apply values to the machine state between two calls of
%% `next/1'.
%%
%% == Decoding ==
%%
%% `decoder/1' returns a decoder. `add/2' takes the next bytes of the
%% encoding, in pieces of any size, and decodes each part that is complete.
%% `finish/1' returns the snapshot.
%%
%% == Format ==
%%
%% The encoding is a sequence of frames. A frame is the 64-bit length of
%% the payload and the payload, in the external term format. The payloads
%% are, in order:
%%
%% <ul>
%% <li>`{peace_snapshot, Kind}', where `Kind' states how the machine state is divided:
%%   `map' for a map without callbacks, `term' for any other state without
%%   callbacks, and `callbacks' for the callbacks of the machine,</li>
%% <li>`{machine, Part}' for each part of the machine state,</li>
%% <li>`{sessions, Pairs}' for each part of the session table, and</li>
%% <li>`{config, Config}', which is the last frame.</li>
%% </ul>
%%
%% == Limitations ==
%%
%% <ul>
%% <li>A part is in memory together with its encoding, and the encoding of a
%%   part is one binary that includes a copy of every binary of the part. A
%%   machine state that is not a map and has no callbacks is one part.</li>
%% <li>A binary of more than 64 bytes in the decoded snapshot refers to the
%%   bytes that were added together with it. Such a binary keeps those
%%   bytes in memory.</li>
%% <li>The decoded snapshot is on the heap of the calling process. A major
%%   garbage collection of that process copies the snapshot.</li>
%% </ul>
-module(peace_snapshot).

-export([encoder/3, next/1]).
-export([decoder/1, add/2, finish/1, decode/2]).
-export([divide/2]).
-export_type([encoder/0, decoder/0]).

-define(LENGTH_BYTES, 8).

-type kind() :: map | term | callbacks.

%% The parts that are not yet encoded.
-type source() ::
    {machine, kind(), Cursor :: term()}
    | {sessions, peace_machine:map_cursor()}
    | config
    | none.

-record(encoder, {
    mod :: module(),
    chunk_bytes :: pos_integer(),
    source :: source(),
    sessions :: peace_core_sessions:table(),
    config :: peace_core:config(),
    %% The encoded bytes that are not yet returned, in order.
    pending :: [binary()],
    pending_bytes :: non_neg_integer(),
    %% The size and the CRC of the chunks that were returned.
    size = 0 :: non_neg_integer(),
    crc = erlang:crc32(<<>>) :: non_neg_integer()
}).

-record(decoder, {
    machine :: peace_machine:machine(),
    %% The bytes of the frame that is not complete, in reverse order.
    pending = [] :: [binary()],
    pending_bytes = 0 :: non_neg_integer(),
    %% The number of bytes that `pending' needs before a frame can be read.
    needed = ?LENGTH_BYTES :: pos_integer(),
    kind :: undefined | kind(),
    acc :: term(),
    sessions = #{} :: peace_core_sessions:table(),
    config :: undefined | {config, peace_core:config()}
}).

-opaque encoder() :: #encoder{}.
-opaque decoder() :: #decoder{}.

%% @doc Returns an encoder for `Snapshot' with chunks of `ChunkBytes' bytes.
-spec encoder(peace_machine:machine(), peace_core:snapshot(), pos_integer()) -> encoder().
encoder(Machine = {module, Mod, _Args}, {MachineState, Sessions, Config}, ChunkBytes) ->
    Kind = kind(Machine, MachineState),
    Header = frame({peace_snapshot, Kind}),
    #encoder{
        mod = Mod,
        chunk_bytes = ChunkBytes,
        source = {machine, Kind, machine_cursor(Kind, Mod, MachineState)},
        sessions = Sessions,
        config = Config,
        pending = Header,
        pending_bytes = iolist_size(Header)
    }.

kind(Machine, MachineState) ->
    case peace_machine:has_parts(Machine) of
        true ->
            callbacks;
        false when is_map(MachineState) ->
            map;
        false ->
            term
    end.

machine_cursor(callbacks, Mod, MachineState) ->
    Mod:parts_begin(MachineState);
machine_cursor(map, _Mod, MachineState) ->
    peace_machine:map_parts_begin(MachineState);
machine_cursor(term, _Mod, MachineState) ->
    {whole, MachineState}.

%% @doc Returns the next chunk, or the size and the CRC of the encoding.
-spec next(encoder()) -> {chunk, iodata(), encoder()} | {done, non_neg_integer(), non_neg_integer()}.
next(Encoder0) ->
    case fill(Encoder0, []) of
        #encoder{pending = [], size = Size, crc = Crc} ->
            {done, Size, Crc};
        Encoder ->
            take_chunk(Encoder)
    end.

%% Encodes parts until the encoder holds the bytes of one chunk or no part
%% is left. `ReversedFrames' holds the new frames in reverse order.
fill(Encoder = #encoder{source = Source, pending_bytes = Bytes, chunk_bytes = ChunkBytes}, ReversedFrames) when
    Source =:= none; Bytes >= ChunkBytes
->
    Pending = Encoder#encoder.pending ++ lists:append(lists:reverse(ReversedFrames)),
    Encoder#encoder{pending = Pending};
fill(Encoder = #encoder{pending_bytes = Bytes}, ReversedFrames) ->
    case next_part(Encoder) of
        {part, Payload, Source} ->
            Frame = frame(Payload),
            Filled = Encoder#encoder{source = Source, pending_bytes = Bytes + iolist_size(Frame)},
            fill(Filled, [Frame | ReversedFrames]);
        {no_part, Source} ->
            fill(Encoder#encoder{source = Source}, ReversedFrames)
    end.

next_part(#encoder{source = {machine, Kind, Cursor}, mod = Mod, sessions = Sessions}) ->
    case next_machine_part(Kind, Mod, Cursor) of
        {Part, NextCursor} ->
            {part, {machine, Part}, {machine, Kind, NextCursor}};
        done ->
            {no_part, {sessions, peace_machine:map_parts_begin(Sessions)}}
    end;
next_part(#encoder{source = {sessions, Cursor}}) ->
    case peace_machine:map_parts_next(Cursor) of
        {Pairs, NextCursor} ->
            {part, {sessions, Pairs}, {sessions, NextCursor}};
        done ->
            {no_part, config}
    end;
next_part(#encoder{source = config, config = Config}) ->
    {part, {config, Config}, none}.

next_machine_part(callbacks, Mod, Cursor) ->
    Mod:parts_next(Cursor);
next_machine_part(map, _Mod, Cursor) ->
    peace_machine:map_parts_next(Cursor);
next_machine_part(term, _Mod, {whole, MachineState}) ->
    {MachineState, returned};
next_machine_part(term, _Mod, returned) ->
    done.

%% The payload is one binary, and not the result of `erlang:term_to_iovec/1'.
%% The caller holds the machine state on its heap. In a measurement with a
%% heap of 117 MB, the iovecs of the pending frames caused about one major
%% garbage collection of that heap for each chunk of 1 MB. The encoding took
%% 2,600 ms with iovecs and 213 ms with binaries (measured on 2026-12-22,
%% Erlang/OTP 28).
frame(Payload) ->
    Bin = term_to_binary(Payload),
    [<<(byte_size(Bin)):(?LENGTH_BYTES * 8)>>, Bin].

take_chunk(Encoder) ->
    #encoder{
        chunk_bytes = ChunkBytes,
        pending = Pending,
        pending_bytes = PendingBytes,
        size = Size,
        crc = Crc
    } = Encoder,
    {Chunk, Rest} = split(Pending, ChunkBytes, []),
    Bytes = min(ChunkBytes, PendingBytes),
    {chunk, Chunk, Encoder#encoder{
        pending = Rest,
        pending_bytes = PendingBytes - Bytes,
        size = Size + Bytes,
        crc = erlang:crc32(Crc, Chunk)
    }}.

%% Divides a list of binaries after `Room' bytes, or at the end of the list.
split([], _Room, Reversed) ->
    {lists:reverse(Reversed), []};
split([Bin | Rest], Room, Reversed) when byte_size(Bin) < Room ->
    split(Rest, Room - byte_size(Bin), [Bin | Reversed]);
split([Bin | Rest], Room, Reversed) when byte_size(Bin) =:= Room ->
    {lists:reverse(Reversed, [Bin]), Rest};
split([Bin | Rest], Room, Reversed) ->
    <<Fitting:Room/binary, Remainder/binary>> = Bin,
    {lists:reverse(Reversed, [Fitting]), [Remainder | Rest]}.

%% @doc Returns a decoder for a snapshot of `Machine'.
-spec decoder(peace_machine:machine()) -> decoder().
decoder(Machine) ->
    #decoder{machine = Machine}.

%% @doc Adds the next bytes of the encoding. The result `damaged' means that
%% the bytes are not an encoding of a snapshot of this machine.
-spec add(binary(), decoder()) -> {ok, decoder()} | damaged.
add(Bytes, Decoder = #decoder{pending = Pending, pending_bytes = PendingBytes, needed = Needed}) ->
    Added = Decoder#decoder{pending = [Bytes | Pending], pending_bytes = PendingBytes + byte_size(Bytes)},
    case Added#decoder.pending_bytes >= Needed of
        true ->
            read_frames(join(Added#decoder.pending), Added);
        false ->
            {ok, Added}
    end.

%% One binary is not copied.
join([Bytes]) ->
    Bytes;
join(Reversed) ->
    iolist_to_binary(lists:reverse(Reversed)).

read_frames(<<Length:(?LENGTH_BYTES * 8), Payload:Length/binary, Rest/binary>>, Decoder) ->
    case decode_payload(Payload) of
        {ok, Term} ->
            case restore(Term, Decoder) of
                damaged ->
                    damaged;
                Restored ->
                    read_frames(Rest, Restored)
            end;
        damaged ->
            damaged
    end;
read_frames(<<Length:(?LENGTH_BYTES * 8), _Incomplete/binary>> = Bytes, Decoder) ->
    {ok, wait_for(Length + ?LENGTH_BYTES, Bytes, Decoder)};
read_frames(Bytes, Decoder) ->
    {ok, wait_for(?LENGTH_BYTES, Bytes, Decoder)}.

%% The copy releases the bytes that were already decoded.
wait_for(Needed, <<>>, Decoder) ->
    Decoder#decoder{pending = [], pending_bytes = 0, needed = Needed};
wait_for(Needed, Bytes, Decoder) ->
    Decoder#decoder{pending = [binary:copy(Bytes)], pending_bytes = byte_size(Bytes), needed = Needed}.

decode_payload(Payload) ->
    try
        {ok, binary_to_term(Payload)}
    catch
        error:badarg ->
            damaged
    end.

%% An exception of a callback of the machine is not caught, because it is a
%% fault of the machine and not of the bytes.
restore({peace_snapshot, Kind}, Decoder = #decoder{kind = undefined, machine = Machine}) ->
    restore_begin(Kind, Machine, Decoder);
restore({machine, Part}, Decoder = #decoder{kind = Kind, config = undefined}) when Kind =/= undefined ->
    #decoder{machine = {module, Mod, _Args}, acc = Acc} = Decoder,
    Decoder#decoder{acc = restore_part(Kind, Mod, Part, Acc)};
restore({sessions, Pairs}, Decoder = #decoder{kind = Kind, config = undefined, sessions = Sessions}) when
    Kind =/= undefined
->
    Decoder#decoder{sessions = peace_machine:map_restore_part(Pairs, Sessions)};
restore({config, Config}, Decoder = #decoder{kind = Kind, config = undefined}) when Kind =/= undefined ->
    Decoder#decoder{config = {config, Config}};
restore(_Unknown, _Decoder) ->
    damaged.

%% The kind `callbacks' needs the callbacks. A machine without the callbacks
%% cannot read the parts of a machine that had them.
restore_begin(callbacks, Machine = {module, Mod, _Args}, Decoder) ->
    case peace_machine:has_parts(Machine) of
        true ->
            Decoder#decoder{kind = callbacks, acc = Mod:restore_begin()};
        false ->
            damaged
    end;
restore_begin(map, _Machine, Decoder) ->
    Decoder#decoder{kind = map, acc = #{}};
restore_begin(term, _Machine, Decoder) ->
    Decoder#decoder{kind = term, acc = none};
restore_begin(_Unknown, _Machine, _Decoder) ->
    damaged.

restore_part(callbacks, Mod, Part, Acc) ->
    Mod:restore_part(Part, Acc);
restore_part(map, _Mod, Pairs, Map) ->
    peace_machine:map_restore_part(Pairs, Map);
restore_part(term, _Mod, MachineState, _None) ->
    {whole, MachineState}.

%% @doc Returns the snapshot after the last byte was added. The result
%% `damaged' means that the encoding is not complete.
-spec finish(decoder()) -> {ok, peace_core:snapshot()} | damaged.
finish(#decoder{config = {config, Config}, pending = [], kind = Kind, acc = Acc} = Decoder) ->
    #decoder{machine = {module, Mod, _Args}, sessions = Sessions} = Decoder,
    case restore_end(Kind, Mod, Acc) of
        {ok, MachineState} ->
            {ok, {MachineState, Sessions, Config}};
        damaged ->
            damaged
    end;
finish(#decoder{}) ->
    damaged.

restore_end(callbacks, Mod, Acc) ->
    {ok, Mod:restore_end(Acc)};
restore_end(map, _Mod, Map) ->
    {ok, Map};
restore_end(term, _Mod, {whole, MachineState}) ->
    {ok, MachineState};
restore_end(term, _Mod, none) ->
    damaged.

%% @doc Decodes the chunks of an encoding, in order.
-spec decode(peace_machine:machine(), [iodata()]) -> {ok, peace_core:snapshot()} | damaged.
decode(Machine, Chunks) ->
    decode_chunks(Chunks, decoder(Machine)).

decode_chunks([], Decoder) ->
    finish(Decoder);
decode_chunks([Chunk | Rest], Decoder) ->
    case add(iolist_to_binary(Chunk), Decoder) of
        {ok, Added} ->
            decode_chunks(Rest, Added);
        damaged ->
            damaged
    end.

%% @doc Divides an encoding that is one binary into chunks of `ChunkBytes'
%% bytes. The chunks refer to the binary.
-spec divide(binary(), pos_integer()) -> [binary()].
divide(Encoding, ChunkBytes) ->
    divide(Encoding, 0, ChunkBytes).

divide(Encoding, Offset, ChunkBytes) when Offset + ChunkBytes >= byte_size(Encoding) ->
    [binary:part(Encoding, Offset, byte_size(Encoding) - Offset)];
divide(Encoding, Offset, ChunkBytes) ->
    [binary:part(Encoding, Offset, ChunkBytes) | divide(Encoding, Offset + ChunkBytes, ChunkBytes)].
