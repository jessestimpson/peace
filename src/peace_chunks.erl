%% @doc Encodes a term into chunks of a fixed size.
%%
%% `peace_transfer' sends a snapshot in chunks, and `peace_storage_wal'
%% writes a snapshot in chunks. Both use this module to encode the snapshot.
%%
%% `term_to_binary/1' returns the encoding as one binary. The emulator
%% allocates that binary in one piece. On the computer of the benchmark, the
%% allocation of a binary of 1000 MB stops every process of the node for 30
%% to 70 ms (measured on 2026-11-13, Erlang/OTP 28, Apple M4). This module
%% uses `erlang:term_to_iovec/1' instead. The result is a list of binaries.
%% A binary of more than 64 bytes inside the term is not copied: the list
%% holds a reference to it.
%%
%% == Limitations ==
%%
%% <ul>
%% <li>The parts of the term that are not binaries of more than 64 bytes are
%%   encoded into new binaries, and this module does not control the size
%%   of those binaries.</li>
%% <li>`decode/1' joins the chunks into one binary. The decoded term refers
%%   to that binary.</li>
%% </ul>
-module(peace_chunks).

-export([encode/2, crc/1, decode/1]).

%% @doc Encodes `Term'. Returns the chunks in order and the number of bytes
%% of the encoding. Every chunk except the last chunk holds `ChunkBytes'
%% bytes.
-spec encode(term(), pos_integer()) -> {[iodata()], non_neg_integer()}.
encode(Term, ChunkBytes) ->
    Iovec = erlang:term_to_iovec(Term),
    {split_into_chunks(Iovec, ChunkBytes, ChunkBytes, [], []), iolist_size(Iovec)}.

%% `Room' is the number of bytes that the chunk that is being built can
%% still take. `Parts' holds the binaries of that chunk in reverse order.
%% `Chunks' holds the complete chunks in reverse order.
split_into_chunks([], _ChunkBytes, _Room, [], Chunks) ->
    lists:reverse(Chunks);
split_into_chunks([], _ChunkBytes, _Room, Parts, Chunks) ->
    lists:reverse([lists:reverse(Parts) | Chunks]);
split_into_chunks([Bin | Rest], ChunkBytes, Room, Parts, Chunks) ->
    case byte_size(Bin) of
        0 ->
            split_into_chunks(Rest, ChunkBytes, Room, Parts, Chunks);
        Size when Size < Room ->
            split_into_chunks(Rest, ChunkBytes, Room - Size, [Bin | Parts], Chunks);
        Size when Size =:= Room ->
            Chunk = lists:reverse([Bin | Parts]),
            split_into_chunks(Rest, ChunkBytes, ChunkBytes, [], [Chunk | Chunks]);
        _Larger ->
            <<Fitting:Room/binary, Remainder/binary>> = Bin,
            Chunk = lists:reverse([Fitting | Parts]),
            split_into_chunks([Remainder | Rest], ChunkBytes, ChunkBytes, [], [Chunk | Chunks])
    end.

%% @doc The CRC of an encoding.
-spec crc([iodata()]) -> non_neg_integer().
crc(Chunks) ->
    erlang:crc32(Chunks).

%% @doc Decodes the chunks of an encoding, in order. Fails with `badarg' if
%% the chunks are not an encoding.
-spec decode([iodata()]) -> term().
decode(Chunks) ->
    binary_to_term(iolist_to_binary(Chunks)).
