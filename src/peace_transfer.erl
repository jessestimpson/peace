%% @doc The transfer of a snapshot from one server to another server, in
%% chunks.
%%
%% `peace_core' sends a snapshot as one message, `#install{index,
%% snapshot}'. `peace_server' does not put that message on the network. A
%% process that sends a large message through Erlang distribution is
%% suspended until the distribution buffer has room, and the messages that
%% the process sends afterwards wait behind the large message. A leader
%% that sent a large snapshot as one message would therefore delay its
%% heartbeats. `peace_server' sends the snapshot in the following way
%% instead.
%%
%% <ol>
%% <li>The sender encodes the snapshot into chunks, in a separate process
%%   (see `peace_server' and `peace_chunks'). A chunk holds at most
%%   `snapshot_chunk_bytes' bytes.</li>
%% <li>The sender sends an `offer' message. The message holds the identity
%%   of the transfer and no data.</li>
%% <li>The receiver asks for the chunk at offset 0 with a `request'
%%   message.</li>
%% <li>The sender answers each request with one `chunk' message. At most
%%   one chunk per receiver is on the network.</li>
%% <li>The receiver stores the chunk and asks for the chunk at the next
%%   offset.</li>
%% <li>The receiver decodes the chunks after the last chunk and gives the
%%   `install' message to `peace_core'.</li>
%% </ol>
%%
%% This module is the state of the transfers of one server, as a pure
%% function. `peace_server' sends the messages and starts the encoding.
%%
%% == Identity ==
%%
%% A transfer is identified by the index of the snapshot, the size of the
%% encoding and the CRC of the encoding. A sender that encodes the same
%% index twice may produce two different encodings. The identity prevents a
%% receiver from joining chunks of two encodings.
%%
%% == The sender ==
%%
%% The sender keeps one encoded snapshot. A receiver that is behind asks
%% `peace_core' for the missing entries each time it receives a proposal,
%% and `peace_core' answers with an `install' message every time. `offer/4'
%% handles each of these messages.
%%
%% <ul>
%% <li>If the sender holds no encoded snapshot, the sender encodes the
%%   snapshot of the message.</li>
%% <li>If the sender holds an encoded snapshot, and the log of the sender
%%   still holds every entry above the index of that snapshot, the sender
%%   offers that snapshot again. A transfer is therefore not started again
%%   for each `install' message.</li>
%% <li>Otherwise the receiver could not continue from the encoded snapshot,
%%   and the sender encodes the snapshot of the message.</li>
%% </ul>
%%
%% The sender discards the encoded snapshot when every receiver has asked
%% for the last chunk.
%%
%% == An encoding of the storage process ==
%%
%% The storage process encodes a snapshot that it stores (see
%% `peace_writer'), and a receiver stores the chunks that it received.
%% `adopt/5' gives such an encoding to the sender. The sender keeps the
%% encoding while the snapshot is being stored, without a receiver, and
%% offers it by the rules above. `release/1' discards the encoding when the
%% snapshot is stored and no receiver reads it. A snapshot is therefore
%% encoded once when a transfer starts while the snapshot is being stored.
%%
%% == The receiver ==
%%
%% The receiver receives one transfer at a time. `offered/5' handles an
%% `offer' message.
%%
%% <ul>
%% <li>The receiver ignores an offer of a snapshot that is not above its
%%   commit index.</li>
%% <li>If the receiver receives no transfer, it starts the transfer that is
%%   offered.</li>
%% <li>If the offer is for another transfer than the transfer that the
%%   receiver receives, the receiver starts the offered transfer in two
%%   cases: the offered snapshot has a higher index, or no chunk arrived
%%   for the retry time.</li>
%% </ul>
%%
%% == Lost messages ==
%%
%% A message is lost when the connection between two nodes closes. If the
%% receiver receives an offer for the transfer that it receives, and no
%% chunk arrived for the retry time, the receiver asks again for the chunk
%% that it needs. `peace_server' sets the retry time to the election
%% timeout. If the sender no longer holds the encoded snapshot, the sender
%% does not answer. The sender then offers another transfer, and the
%% receiver starts that transfer by the rules above.
%%
%% == Limitations ==
%%
%% <ul>
%% <li>The sender holds the whole encoded snapshot in memory. The encoding
%%   refers to the binaries of more than 64 bytes in the snapshot and does
%%   not copy them (see `peace_chunks').</li>
%% <li>The receiver holds the received bytes in memory, in one binary that
%%   grows with each chunk. The receiver decodes that binary in the server
%%   process. The encoding and the decoded snapshot are then in memory
%%   together, and the server stores the encoding (see `peace_server').</li>
%% <li>If a receiver stops during a transfer, the sender keeps the encoded
%%   snapshot until the sender needs a newer one.</li>
%% <li>One chunk is sent per request. The rate of a transfer is at most one
%%   chunk per network round trip.</li>
%% </ul>
-module(peace_transfer).

-include("peace_msg.hrl").

-export([
    new/2,
    chunk_bytes/1,
    offer/4,
    encoded/5,
    encode_failed/1,
    request/4,
    offered/5,
    chunk/4,
    adopt/5,
    release/1,
    source/1
]).
-export_type([t/0, msg/0, id/0]).

%% The other server of a transfer. A transfer is between two members, so a
%% message of the transfer is for one incarnation of the server.
-type peer() :: peace:member().

%% The index of the snapshot, the size of the encoding in bytes, and the
%% CRC of the encoding.
-type id() :: {peace:index(), non_neg_integer(), non_neg_integer()}.

%% The records are in `peace_msg.hrl'.
-type msg() :: #offer{} | #request{} | #chunk{}.

%% Where the encoding that the sender keeps comes from: a process that
%% encoded the snapshot for the transfer, the storage process, or an
%% earlier transfer to this server.
-type source() :: encoder | storage | received.

%% The encoded snapshot that the sender keeps.
-record(outgoing, {
    id :: id(),
    %% The chunks of the encoding. Every chunk except the last chunk holds
    %% `chunk_bytes' bytes.
    chunks :: tuple(),
    %% The receivers that have not asked for the last chunk.
    readers :: [peer()],
    source :: source()
}).

%% The transfer that the receiver receives.
-record(incoming, {
    peer :: peer(),
    id :: id(),
    %% The bytes that were received. Each chunk is appended to this binary.
    %% The runtime system extends a binary that is appended to without
    %% copying it, so the receiver does not join the chunks at the end.
    received = <<>> :: binary(),
    %% The number of bytes that were received.
    offset = 0 :: non_neg_integer(),
    %% The CRC of the bytes that were received.
    crc = erlang:crc32(<<>>) :: non_neg_integer(),
    %% The clock reading when the last request was sent.
    asked :: integer()
}).

-record(transfer, {
    chunk_bytes :: pos_integer(),
    retry_ms :: pos_integer(),
    %% `{encoding, Index, Peers}' means that the caller encodes the snapshot
    %% as of `Index', and that the receivers `Peers' wait for the offer.
    outgoing :: undefined | {encoding, peace:index(), [peer()]} | #outgoing{},
    incoming :: undefined | #incoming{}
}).

-opaque t() :: #transfer{}.

%% @doc `ChunkBytes' is the size of a chunk. `RetryMs' is the retry time.
%% See "Lost messages" in the module documentation.
-spec new(pos_integer(), pos_integer()) -> t().
new(ChunkBytes, RetryMs) ->
    #transfer{chunk_bytes = ChunkBytes, retry_ms = RetryMs}.

%% @doc The size of a chunk in bytes.
-spec chunk_bytes(t()) -> pos_integer().
chunk_bytes(#transfer{chunk_bytes = ChunkBytes}) ->
    ChunkBytes.

%% @doc `peace_core' sent a snapshot as of `Index' to `Peer'. `Floor' is
%% the snapshot index of this server: the log holds the entries above
%% `Floor'.
%%
%% The result `encode' means that the caller must encode the snapshot and
%% call `encoded/5'.
-spec offer(peer(), peace:index(), peace:index(), t()) ->
    {t(), encode | none | {send, peer(), msg()}}.
offer(Peer, Index, Floor, Transfer = #transfer{outgoing = Outgoing}) ->
    case Outgoing of
        #outgoing{id = {EncodedIndex, _Size, _Crc}} when EncodedIndex >= Floor ->
            offer_encoded_snapshot(Peer, Outgoing, Transfer);
        {encoding, EncodingIndex, Peers} ->
            Waiting = {encoding, EncodingIndex, lists:usort([Peer | Peers])},
            {Transfer#transfer{outgoing = Waiting}, none};
        _ ->
            {Transfer#transfer{outgoing = {encoding, Index, [Peer]}}, encode}
    end.

offer_encoded_snapshot(Peer, Outgoing = #outgoing{id = Id, readers = Readers}, Transfer) ->
    Offered = Outgoing#outgoing{readers = lists:usort([Peer | Readers])},
    {Transfer#transfer{outgoing = Offered}, {send, Peer, #offer{id = Id}}}.

%% @doc The snapshot as of `Index' was encoded with
%% `peace_chunks:encode/2'. Returns the offer for each receiver that waits.
-spec encoded(peace:index(), [iodata()], non_neg_integer(), non_neg_integer(), t()) ->
    {t(), [{send, peer(), msg()}]}.
encoded(Index, Chunks, Size, Crc, Transfer = #transfer{outgoing = {encoding, Encoding, Peers}}) when
    Encoding =:= Index
->
    Id = {Index, Size, Crc},
    Outgoing = #outgoing{id = Id, chunks = list_to_tuple(Chunks), readers = Peers, source = encoder},
    Offers = [{send, Peer, #offer{id = Id}} || Peer <- Peers],
    {Transfer#transfer{outgoing = Outgoing}, Offers};
encoded(_Index, _Chunks, _Size, _Crc, Transfer) ->
    {Transfer, []}.

%% @doc The encoding failed. A later `offer/4' starts the encoding again.
-spec encode_failed(t()) -> t().
encode_failed(Transfer = #transfer{outgoing = {encoding, _Index, _Peers}}) ->
    Transfer#transfer{outgoing = undefined};
encode_failed(Transfer) ->
    Transfer.

%% @doc The storage process encoded the snapshot as of `Index', or this
%% server received it. `Floor' is the snapshot index of this server. Returns
%% the offers for the receivers that wait for an encoding. See "An encoding
%% of the storage process".
%%
%% The sender adopts the encoding only if the sender holds no encoding that
%% a receiver reads. The sender divides the encoding into chunks of its own
%% chunk size, without copying the binaries (see `peace_chunks:rechunk/2').
-spec adopt(storage | received, peace:index(), peace_chunks:encoded(), peace:index(), t()) ->
    {t(), [{send, peer(), msg()}]}.
adopt(Source, Index, {encoded, Chunks, Size, Crc}, Floor, Transfer = #transfer{chunk_bytes = ChunkBytes}) when
    Index >= Floor
->
    adopt_chunks(Source, {Index, Size, Crc}, rechunk(Chunks, ChunkBytes), Transfer);
adopt(_Source, _Index, _Encoded, _Floor, Transfer) ->
    {Transfer, []}.

%% Chunks that already have the chunk size are kept as they are.
rechunk(Chunks, ChunkBytes) ->
    case has_chunk_size(Chunks, ChunkBytes) of
        true ->
            Chunks;
        false ->
            peace_chunks:rechunk(Chunks, ChunkBytes)
    end.

adopt_chunks(Source, Id, Chunks, Transfer = #transfer{outgoing = Outgoing}) ->
    case Outgoing of
        undefined ->
            {Transfer#transfer{outgoing = outgoing(Source, Id, Chunks, [])}, []};
        #outgoing{readers = []} ->
            {Transfer#transfer{outgoing = outgoing(Source, Id, Chunks, [])}, []};
        {encoding, _EncodingIndex, Peers} ->
            %% The receivers that wait for the encoding in progress take the
            %% adopted encoding. The result of the encoding in progress does
            %% not match the state, and `encoded/5' ignores it.
            Offers = [{send, Peer, #offer{id = Id}} || Peer <- Peers],
            {Transfer#transfer{outgoing = outgoing(Source, Id, Chunks, Peers)}, Offers};
        #outgoing{} ->
            {Transfer, []}
    end.

outgoing(Source, Id, Chunks, Readers) ->
    #outgoing{id = Id, chunks = list_to_tuple(Chunks), readers = Readers, source = Source}.

%% Every chunk except the last chunk holds `ChunkBytes' bytes.
has_chunk_size([], _ChunkBytes) ->
    true;
has_chunk_size([_Last], _ChunkBytes) ->
    true;
has_chunk_size([Chunk | Rest], ChunkBytes) ->
    iolist_size(Chunk) =:= ChunkBytes andalso has_chunk_size(Rest, ChunkBytes).

%% @doc The snapshot that the storage process stored is stored. Discards an
%% adopted encoding that no receiver reads.
-spec release(t()) -> t().
release(Transfer = #transfer{outgoing = #outgoing{readers = []}}) ->
    Transfer#transfer{outgoing = undefined};
release(Transfer) ->
    Transfer.

%% @doc The source of the encoding that the sender keeps. The simulation
%% counts the transfers from each source.
-spec source(t()) -> none | source().
source(#transfer{outgoing = #outgoing{source = Source}}) ->
    Source;
source(_Transfer) ->
    none.

%% @doc `Peer' asked for the chunk at `Offset' of the transfer `Id'.
-spec request(peer(), id(), non_neg_integer(), t()) -> {t(), [{send, peer(), msg()}]}.
request(
    Peer,
    Id = {_Index, Size, _Crc},
    Offset,
    Transfer = #transfer{outgoing = #outgoing{id = EncodedId}, chunk_bytes = ChunkBytes}
) when
    EncodedId =:= Id, Offset < Size, Offset rem ChunkBytes =:= 0
->
    send_chunk(Peer, Id, Offset, Transfer);
request(_Peer, _Id, _Offset, Transfer) ->
    {Transfer, []}.

send_chunk(Peer, Id = {_Index, Size, _Crc}, Offset, Transfer) ->
    #transfer{outgoing = #outgoing{chunks = Chunks}, chunk_bytes = ChunkBytes} = Transfer,
    Chunk = iolist_to_binary(element(Offset div ChunkBytes + 1, Chunks)),
    Send = {send, Peer, #chunk{id = Id, offset = Offset, bytes = Chunk}},
    case Offset + ChunkBytes >= Size of
        true ->
            {remove_reader(Peer, Transfer), [Send]};
        false ->
            {Transfer, [Send]}
    end.

%% `Peer' asked for the last chunk. The sender discards the encoded snapshot
%% when no reader is left.
remove_reader(Peer, Transfer = #transfer{outgoing = Outgoing}) ->
    case lists:delete(Peer, Outgoing#outgoing.readers) of
        [] ->
            Transfer#transfer{outgoing = undefined};
        Readers ->
            Transfer#transfer{outgoing = Outgoing#outgoing{readers = Readers}}
    end.

%% @doc `Peer' offered the transfer `Id'. `Commit' is the commit index of
%% this server, and `Now' is the clock reading in milliseconds.
-spec offered(peer(), id(), peace:index(), integer(), t()) -> {t(), [{send, peer(), msg()}]}.
offered(_Peer, {Index, _Size, _Crc}, Commit, _Now, Transfer) when Index =< Commit ->
    {Transfer, []};
offered(Peer, Id, _Commit, Now, Transfer = #transfer{incoming = undefined}) ->
    start_receiving(Peer, Id, Now, Transfer);
offered(Peer, Id, _Commit, Now, Transfer = #transfer{incoming = Incoming}) ->
    case Incoming of
        #incoming{peer = Peer, id = Id} ->
            offered_same_transfer(Now, Transfer);
        #incoming{} ->
            offered_other_transfer(Peer, Id, Now, Transfer)
    end.

offered_same_transfer(Now, Transfer = #transfer{incoming = Incoming, retry_ms = RetryMs}) ->
    #incoming{peer = Peer, id = Id, offset = Offset, asked = Asked} = Incoming,
    case Now - Asked >= RetryMs of
        true ->
            Asking = Incoming#incoming{asked = Now},
            {Transfer#transfer{incoming = Asking}, [{send, Peer, #request{id = Id, offset = Offset}}]};
        false ->
            {Transfer, []}
    end.

offered_other_transfer(Peer, Id = {OfferedIndex, _Size, _Crc}, Now, Transfer) ->
    #transfer{incoming = Incoming, retry_ms = RetryMs} = Transfer,
    #incoming{id = {ReceivingIndex, _, _}, asked = Asked} = Incoming,
    case OfferedIndex > ReceivingIndex orelse Now - Asked >= RetryMs of
        true ->
            start_receiving(Peer, Id, Now, Transfer);
        false ->
            {Transfer, []}
    end.

start_receiving(Peer, Id, Now, Transfer) ->
    Incoming = #incoming{peer = Peer, id = Id, asked = Now},
    {Transfer#transfer{incoming = Incoming}, [{send, Peer, #request{id = Id, offset = 0}}]}.

%% @doc The message `chunk' arrived from `Peer'. The third element of the
%% result is the `install' message for `peace_core' and the chunks that
%% were received, after the last chunk. The server stores the snapshot from
%% those chunks. See "The form of a snapshot" in `peace_storage'.
-spec chunk(peer(), #chunk{}, integer(), t()) ->
    {t(), [{send, peer(), msg()}], none | {#install{}, peace_chunks:encoded()}}.
chunk(Peer, #chunk{id = Id, offset = Offset, bytes = Chunk}, Now, Transfer = #transfer{incoming = Incoming}) ->
    case Incoming of
        #incoming{peer = Peer, id = Id, offset = Offset} when byte_size(Chunk) > 0 ->
            chunk_stored(store_chunk(Chunk, Now, Incoming), Transfer);
        _ ->
            %% The chunk belongs to another transfer, or the chunk arrived twice.
            {Transfer, [], none}
    end.

store_chunk(Chunk, Now, Incoming = #incoming{received = Received, offset = Offset, crc = Crc}) ->
    Incoming#incoming{
        received = <<Received/binary, Chunk/binary>>,
        offset = Offset + byte_size(Chunk),
        crc = erlang:crc32(Crc, Chunk),
        asked = Now
    }.

chunk_stored(Incoming = #incoming{id = {_Index, Size, _Crc}, offset = Offset}, Transfer) when
    Offset < Size
->
    #incoming{peer = Peer, id = Id} = Incoming,
    {Transfer#transfer{incoming = Incoming}, [{send, Peer, #request{id = Id, offset = Offset}}], none};
chunk_stored(Incoming = #incoming{id = {Index, Size, Crc}}, Transfer) ->
    #incoming{offset = Offset, crc = ReceivedCrc, received = Received} = Incoming,
    case Offset =:= Size andalso ReceivedCrc =:= Crc of
        true ->
            {Transfer#transfer{incoming = undefined}, [], install_message(Index, Size, Crc, Received)};
        false ->
            %% The bytes are not the bytes that the sender announced.
            {Transfer#transfer{incoming = undefined}, [], none}
    end.

%% The decoded snapshot refers to `Received' for its binaries of more than
%% 64 bytes, and the encoding for storage is `Received' as one chunk.
install_message(Index, Size, Crc, Received) ->
    try binary_to_term(Received) of
        Snapshot ->
            {#install{index = Index, snapshot = Snapshot}, {encoded, [Received], Size, Crc}}
    catch
        error:badarg ->
            none
    end.
