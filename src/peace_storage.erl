%% @doc The storage for the data that a server must keep across a restart.
%%
%% Paxos is safe only if an acceptor that answered is still bound by its
%% answer after a restart. An acceptor must therefore store two things:
%%
%% <ul>
%% <li>the highest epoch that the acceptor has promised, and</li>
%% <li>every log entry that the acceptor has accepted, with the epoch in
%%   which the acceptor accepted the entry (or the marker `learned' once the
%%   acceptor knows that the entry was decided).</li>
%% </ul>
%%
%% A server also stores its identity, as `meta'. See `meta()'.
%%
%% A server stores a further thing, a snapshot. A snapshot is the machine
%% state, the session table and the applied configuration as of some index.
%% The snapshot replaces the log entries that have been deleted. The log is
%% no longer kept at or below the index of the snapshot.
%%
%% `peace_server' writes the promised epoch and the accepted entries before
%% it sends the reply that depends on them. The `write/2' callback must not
%% return until the data would survive every failure that the deployment is
%% meant to survive.
%%
%% `peace_server' handles the events that are waiting in its mailbox as a
%% group and makes one call to `write/2' for the group. A backend that syncs
%% once per call therefore performs group commit.
%%
%% peace includes two backends:
%%
%% <ul>
%% <li>`peace_storage_wal' is durable and is the default. It uses a
%%   write-ahead log with a checksum on every record.</li>
%% <li>`peace_storage_mem' stores nothing. `write/2' discards the batch,
%%   and `open/2' recovers no data. The only copy of the data is the state
%%   of the server process. This backend is for tests, and for clusters in
%%   which losing a member is preferred to waiting for a disk.</li>
%% </ul>
%%
%% A backend can be defined outside peace. `peace_storage_check' checks that
%% a backend returns after an open exactly what was written.
-module(peace_storage).

-export([open/3, write/3, close/2, snapshot_form/1]).
-export([snapshot_stream_begin/3, snapshot_stream_chunk/3, snapshot_stream_end/4]).
-export([snapshot_read/3, load_snapshot/3]).

-export_type([storage/0, stored/0, batch/0, meta/0, snapshot_form/0, snapshot_read/0]).

-type storage() :: {module(), Args :: term()}.

%% The identity of a server and the configuration that formed its cluster.
%% See "Member identity" in `peace_server'.
%%   - `node' and `incarnation' are written once, when a server starts and
%%     recovers no `meta'.
%%   - `initial' is written once, when the cluster is formed.
%%   - `machine_state' is written with `initial', when the cluster is formed
%%     with a machine state.
%%   - `active' is written when a passive server is activated.
%%   - `format' is the format of all stored data of the server. It is
%%     written with `node' and `incarnation'. Stored `meta' without the key
%%     has format 1. See "Versions" in `peace_server'.
-type meta() :: #{
    node := node(),
    incarnation := term(),
    format => pos_integer(),
    initial => peace_core:simple(),
    machine_state => peace_machine:state(),
    active => true
}.

%% The data that a server recovers when it starts.
%%
%% `incarnation' is not recovered data. A backend may return the key when it
%% returns no `meta'. The server then uses the value as its incarnation, and
%% does not create 16 random bytes. The backend must return a value that
%% was never used at the address of the server before the stored state was
%% lost. A backend that keeps its data in a table in memory can return a
%% value that identifies the table. The key is ignored when the backend
%% returns `meta'.
-type stored() :: #{
    incarnation => term(),
    promised => peace:epoch(),
    meta => meta(),
    entries => #{peace:index() => peace_core:entry()},
    snapshot => {peace:index(), peace_core:snapshot() | {stream, Position :: term()}}
}.

%% One atomic write. Any key may be absent.
%%
%% `snapshot' replaces the stored snapshot and deletes every entry at or
%% below the index of the snapshot. The entries of the same batch are all
%% above that index. A backend that cannot replace the snapshot and delete
%% the entries in one step writes the snapshot first. That order is safe
%% because `peace_core' ignores entries under the snapshot that it recovers.
%%
%% `sync => false' states that the batch does not have to be durable when
%% `write/2' returns. The batch must become durable no later than the next
%% batch that is written without `sync => false'. A backend may ignore the
%% key and make every batch durable. `peace_server' sets the key for a batch
%% that contains only `learned' entries, unless the server applies a
%% configuration with the batch. See `merge_batches/1' and "The write of a
%% configuration" in `peace_server'.
%%
%% `peace_writer' calls the backend. It may merge several batches into one
%% call.
%%
%% == The form of a snapshot ==
%%
%% A backend may export `snapshot_form/0' to state the form in which it
%% receives a snapshot:
%%
%% <ul>
%% <li>`term': the backend receives the snapshot term in a batch, with
%%   `write/2'. This is the form when the backend does not export
%%   `snapshot_form/0'. The term is copied to the storage process, and no
%%   other write is performed until `write/2' returns.</li>
%% <li>`stream': the backend receives the encoding of `peace_snapshot', one
%%   chunk at a time. No batch holds a snapshot.</li>
%% </ul>
%%
%% == Snapshots as a stream ==
%%
%% A backend with the form `stream' exports these functions:
%%
%% <ul>
%% <li>`snapshot_stream_begin/2' starts a snapshot at an index.</li>
%% <li>`snapshot_stream_chunk/2' stores the next chunk.</li>
%% <li>`snapshot_stream_end/3' receives the size and the CRC of the encoding.
%%   This call replaces the stored snapshot and deletes every entry at or
%%   below the index of the snapshot. It keeps the promised epoch and the
%%   entries above that index that were written since
%%   `snapshot_stream_begin/2'.</li>
%% <li>`snapshot_read/2' returns the bytes of the stored snapshot at a
%%   position, and the next position.</li>
%% </ul>
%%
%% `peace_writer' calls `write/2' between these calls. The backend keeps the
%% stored snapshot and every stored entry until `snapshot_stream_end/3' is
%% called.
%%
%% `open/2' of such a backend returns `{stream, Position}' in place of the
%% snapshot term. The server then reads the bytes with `snapshot_read/2' from
%% `Position' on, before its first write, and decodes them one chunk at a
%% time. See `load_snapshot/3'.
-type batch() :: #{
    promised => peace:epoch(),
    %% Replaces the stored `meta'.
    meta => meta(),
    entries => [{peace:index(), peace_core:entry()}],
    snapshot => {peace:index(), peace_core:snapshot()},
    sync => boolean()
}.

-type snapshot_form() :: term | stream.

%% The bytes at a position of a stored snapshot, and the next position.
-type snapshot_read() :: {chunk, binary(), Position :: term()} | done | {error, term()}.

%% An `{error, Reason}' result, or an exception, means that the backend
%% cannot guarantee the data. `peace_server' then stops and is not
%% restarted.
-callback open(peace:server_id(), Args :: term()) ->
    {ok, State :: term(), stored()} | {error, term()}.
-callback write(batch(), State :: term()) ->
    {ok, State :: term()} | {error, term()}.
-callback close(State :: term()) ->
    ok.
-callback snapshot_form() -> snapshot_form().
-callback snapshot_stream_begin(peace:index(), State :: term()) ->
    {ok, State :: term()} | {error, term()}.
-callback snapshot_stream_chunk(iodata(), State :: term()) ->
    {ok, State :: term()} | {error, term()}.
-callback snapshot_stream_end(Size :: non_neg_integer(), Crc :: non_neg_integer(), State :: term()) ->
    {ok, State :: term()} | {error, term()}.
-callback snapshot_read(Position :: term(), State :: term()) -> snapshot_read().
-optional_callbacks([
    snapshot_form/0,
    snapshot_stream_begin/2,
    snapshot_stream_chunk/2,
    snapshot_stream_end/3,
    snapshot_read/2
]).

-spec open(module(), peace:server_id(), term()) -> {ok, term(), stored()} | {error, term()}.
open(Mod, ServerId, Args) ->
    Mod:open(ServerId, Args).

-spec write(module(), batch(), term()) -> {ok, term()} | {error, term()}.
write(Mod, Batch, State) ->
    Mod:write(Batch, State).

%% @doc The form of a snapshot that the backend `Mod' receives. See "The
%% form of a snapshot".
-spec snapshot_form(module()) -> snapshot_form().
snapshot_form(Mod) ->
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, snapshot_form, 0) of
        true ->
            Mod:snapshot_form();
        false ->
            term
    end.

-spec snapshot_stream_begin(module(), peace:index(), term()) -> {ok, term()} | {error, term()}.
snapshot_stream_begin(Mod, Index, State) ->
    Mod:snapshot_stream_begin(Index, State).

-spec snapshot_stream_chunk(module(), iodata(), term()) -> {ok, term()} | {error, term()}.
snapshot_stream_chunk(Mod, Chunk, State) ->
    Mod:snapshot_stream_chunk(Chunk, State).

-spec snapshot_stream_end(module(), non_neg_integer(), non_neg_integer(), term()) ->
    {ok, term()} | {error, term()}.
snapshot_stream_end(Mod, Size, Crc, State) ->
    Mod:snapshot_stream_end(Size, Crc, State).

-spec snapshot_read(module(), term(), term()) -> snapshot_read().
snapshot_read(Mod, Position, State) ->
    Mod:snapshot_read(Position, State).

%% @doc Returns `Stored' with the snapshot term in place of
%% `{stream, Position}'. `Read' returns the bytes at a position. One chunk of
%% the encoding is in memory at a time.
-spec load_snapshot(fun((term()) -> snapshot_read()), peace_machine:machine(), stored()) ->
    {ok, stored()} | {error, term()}.
load_snapshot(Read, Machine, Stored = #{snapshot := {Index, {stream, Position}}}) ->
    case read_and_decode(Read, Position, peace_snapshot:decoder(Machine)) of
        {ok, Snapshot} ->
            {ok, Stored#{snapshot := {Index, Snapshot}}};
        damaged ->
            {error, {damaged_snapshot, Index}};
        {error, Reason} ->
            {error, Reason}
    end;
load_snapshot(_Read, _Machine, Stored) ->
    {ok, Stored}.

read_and_decode(Read, Position, Decoder) ->
    case Read(Position) of
        {chunk, Bytes, Next} ->
            case peace_snapshot:add(Bytes, Decoder) of
                {ok, Added} ->
                    read_and_decode(Read, Next, Added);
                damaged ->
                    damaged
            end;
        done ->
            peace_snapshot:finish(Decoder);
        {error, Reason} ->
            {error, Reason}
    end.

-spec close(module(), term()) -> ok.
close(Mod, State) ->
    Mod:close(State).
