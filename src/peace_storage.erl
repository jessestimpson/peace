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
%% peace includes three backends:
%%
%% <ul>
%% <li>`peace_storage_wal' is durable and is the default. It uses a
%%   write-ahead log with a checksum on every record.</li>
%% <li>`peace_storage_dets' is durable. It uses one dets file per
%%   server.</li>
%% <li>`peace_storage_mem' stores nothing. `write/2' discards the batch,
%%   and `open/2' recovers no data. The only copy of the data is the state
%%   of the server process. This backend is for tests, and for clusters in
%%   which losing a member is preferred to waiting for a disk.</li>
%% </ul>
%%
%% A backend can be defined outside peace. `peace_storage_check' checks that
%% a backend returns after an open exactly what was written.
-module(peace_storage).

-export([open/3, write/3, close/2, snapshot_begin/3, snapshot_continue/2]).
-export([snapshot_form/1, for_backend/2, snapshot_term/1]).

-export_type([storage/0, stored/0, batch/0, meta/0, snapshot_form/0]).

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
    snapshot => {peace:index(), peace_core:snapshot()}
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
%% that contains only `learned' entries. See `merge_batches/1' in
%% `peace_server'.
%%
%% `peace_writer' calls the backend. It may merge several batches into one
%% call.
%%
%% == Snapshots in steps ==
%%
%% A backend may export `snapshot_begin/2' and `snapshot_continue/1'.
%% `peace_writer' then stores a snapshot with one call to
%% `snapshot_begin/2' and calls to `snapshot_continue/1' until the result is
%% `done'. `peace_writer' calls `write/2' between these calls, with batches
%% that have no snapshot. The backend must:
%%
%% <ul>
%% <li>keep the stored snapshot and every stored entry until the call that
%%   returns `done', and</li>
%% <li>in that call, replace the snapshot and delete every entry at or below
%%   the index of the snapshot, and keep the promised epoch and the entries
%%   above that index that were written since `snapshot_begin/2'.</li>
%% </ul>
%%
%% A backend without these functions receives the snapshot in a batch, with
%% `write/2'.
%%
%% == The form of a snapshot ==
%%
%% The snapshot of a batch is either the snapshot term or an encoding of
%% the term from `peace_chunks' (`peace_chunks:encoded()'). A backend may
%% export `snapshot_form/0' to state the form that it receives:
%%
%% <ul>
%% <li>`term': the backend receives the term. This is the form when the
%%   backend does not export `snapshot_form/0'. This module decodes an
%%   encoded snapshot before it calls the backend.</li>
%% <li>`encoded': the backend receives an encoding. `peace_writer' encodes
%%   a snapshot term before it calls the backend, and sends the encoding to
%%   the server, which uses it for transfers (see `peace_transfer').</li>
%% <li>`any': the backend receives the form that the server sent. Neither
%%   module converts the snapshot.</li>
%% </ul>
%%
%% `peace_server' sends a snapshot that it received from another server as
%% the encoding that it received. A backend with the form `encoded' or
%% `any' then stores that snapshot without encoding it again.
%%
%% `open/2' always returns the snapshot term.
-type batch() :: #{
    promised => peace:epoch(),
    %% Replaces the stored `meta'.
    meta => meta(),
    entries => [{peace:index(), peace_core:entry()}],
    snapshot => {peace:index(), peace_core:snapshot() | peace_chunks:encoded()},
    sync => boolean()
}.

-type snapshot_form() :: term | encoded | any.

%% An `{error, Reason}' result, or an exception, means that the backend
%% cannot guarantee the data. `peace_server' then stops and is not
%% restarted.
-callback open(peace:server_id(), Args :: term()) ->
    {ok, State :: term(), stored()} | {error, term()}.
-callback write(batch(), State :: term()) ->
    {ok, State :: term()} | {error, term()}.
-callback close(State :: term()) ->
    ok.
-callback snapshot_begin(batch(), State :: term()) ->
    {more | done, State :: term()} | {error, term()}.
-callback snapshot_continue(State :: term()) ->
    {more | done, State :: term()} | {error, term()}.
-callback snapshot_form() -> snapshot_form().
-optional_callbacks([snapshot_begin/2, snapshot_continue/1, snapshot_form/0]).

-spec open(module(), peace:server_id(), term()) -> {ok, term(), stored()} | {error, term()}.
open(Mod, ServerId, Args) ->
    Mod:open(ServerId, Args).

-spec write(module(), batch(), term()) -> {ok, term()} | {error, term()}.
write(Mod, Batch, State) ->
    Mod:write(for_backend(Mod, Batch), State).

%% @doc Starts to store the snapshot of `Batch'. A backend that does not
%% store a snapshot in steps stores the snapshot in this call.
-spec snapshot_begin(module(), batch(), term()) -> {more | done, term()} | {error, term()}.
snapshot_begin(Mod, Batch0, State) ->
    Batch = for_backend(Mod, Batch0),
    case erlang:function_exported(Mod, snapshot_begin, 2) of
        true ->
            Mod:snapshot_begin(Batch, State);
        false ->
            snapshot_in_one_write(Mod, Batch, State)
    end.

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

%% @doc Returns `Batch' with the snapshot in the form that the backend `Mod'
%% receives. Converts only an encoded snapshot for a backend with the form
%% `term'.
-spec for_backend(module(), batch()) -> batch().
for_backend(Mod, Batch = #{snapshot := {Index, Encoded = {encoded, _, _, _}}}) ->
    case snapshot_form(Mod) of
        term ->
            Batch#{snapshot => {Index, snapshot_term(Encoded)}};
        _EncodedOrAny ->
            Batch
    end;
for_backend(_Mod, Batch) ->
    Batch.

%% @doc The snapshot term of a snapshot in either form.
-spec snapshot_term(peace_core:snapshot() | peace_chunks:encoded()) -> peace_core:snapshot().
snapshot_term({encoded, Chunks, _Size, _Crc}) ->
    peace_chunks:decode(Chunks);
snapshot_term(Snapshot) ->
    Snapshot.

snapshot_in_one_write(Mod, Batch, State) ->
    case Mod:write(Batch, State) of
        {ok, WrittenState} ->
            {done, WrittenState};
        {error, Reason} ->
            {error, Reason}
    end.

-spec snapshot_continue(module(), term()) -> {more | done, term()} | {error, term()}.
snapshot_continue(Mod, State) ->
    Mod:snapshot_continue(State).

-spec close(module(), term()) -> ok.
close(Mod, State) ->
    Mod:close(State).
