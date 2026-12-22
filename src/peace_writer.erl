%% @doc The storage process of one server.
%%
%% `peace_server' does not call the storage backend. It sends each write to
%% this process, so that `peace_server' handles events while a write is in
%% progress. This process:
%%
%% <ul>
%% <li>opens the storage backend and owns the storage handle,</li>
%% <li>performs the writes in the order in which they were sent, and</li>
%% <li>tells the server which writes have returned.</li>
%% </ul>
%%
%% == Group commit ==
%%
%% A write is a cast `#write{seq, batch}'. `seq' is a sequence number that
%% the server assigns. When this process takes a write from its mailbox, it
%% also takes every other write that is already in the mailbox. It merges
%% the batches and calls the backend once. One sync therefore serves every
%% write that arrived during the previous sync, and the number of writes
%% that wait is bounded by the number that arrive during one sync. A limit
%% on the number of writes in one call would let the writes that wait grow
%% without bound when the disk is slow. After the call returns, this process
%% sends `#written{writer, seq}' to the server, where `seq' is the highest
%% sequence number in the merged write.
%%
%% == Snapshots ==
%%
%% A snapshot is a cast `#snapshot{batch}'. The batch holds only the
%% snapshot, and it has no sequence number. This process stores the
%% snapshot in steps, if the backend supports that (see `peace_storage').
%% Between two steps, this process performs the writes that are in the
%% mailbox. A large snapshot therefore does not delay the acceptances of
%% the server. After the snapshot is stored, this process sends
%% `#snapshot_written{writer}' to the server.
%%
%% A backend with the snapshot form `encoded' receives an encoding (see
%% "The form of a snapshot" in `peace_storage'). If the server sends the
%% snapshot term, this process encodes the term in chunks of the size of a
%% transfer chunk, and sends `#snapshot_encoded{}' to the server. The server
%% sends that encoding to a server that needs the snapshot (see
%% `peace_transfer'), so the snapshot is encoded once for storage and
%% transfers. The steps of the snapshot run in `handle_continue/2', after
%% `handle_cast/2' returns. `gen_server' keeps the message of a callback
%% until the callback returns, so this process holds the term only while it
%% encodes the term.
%%
%% The writes that are performed between two steps were sent after the
%% snapshot. `peace_core' guarantees that every index under a snapshot was
%% written as decided by a write that was sent before the snapshot. Those
%% writes are performed before the first step, because this process takes
%% casts from its mailbox in order.
%%
%% == Failure ==
%%
%% If the backend fails to write, this process exits with the reason
%% `{shutdown, {storage_failed, Reason}}'. The server is linked to this
%% process and exits with the same reason. `peace_sup' does not restart a
%% server that exits with a `shutdown' reason. After a failed write or a
%% failed sync the contents of the files are not known, and a restart could
%% recover data that is not durable.
%%
%% == Restart ==
%%
%% This process registers a name that is derived from the name of the
%% server. A server that restarts starts a new storage process. The new
%% process must not open the files while the old process may still write to
%% them. `start_link/3' therefore waits until the old process has stopped.
-module(peace_writer).

-behaviour(gen_server).

-include("peace_eta.hrl").
-include("peace_msg.hrl").

-export([start_link/3, write/3, snapshot/3, stop/1, name/1, merge/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_continue/2, handle_info/2, terminate/2]).

%% The time to wait for the storage process of an earlier server process
%% to stop.
-define(STOP_TIMEOUT_MS, 5000).

-record(state, {
    server :: pid(),
    mod :: module(),
    storage :: term()
}).

%% @doc Starts the storage process of the server `Id' and opens the
%% backend. The calling process is the server. Returns the data that the
%% backend recovered.
-spec start_link(peace:server_id(), module(), term()) ->
    {ok, pid(), peace_storage:stored()} | {error, term()}.
start_link(Id = {Name, _Node}, Mod, Args) ->
    case gen_server:start_link({local, name(Name)}, ?MODULE, {self(), Id, Mod, Args}, []) of
        {ok, Pid} ->
            ask_stored(Pid);
        {error, {already_started, OldPid}} ->
            start_link_after_stop(OldPid, Id, Mod, Args);
        {error, Reason} ->
            {error, Reason}
    end.

ask_stored(Pid) ->
    maybe
        {ok, Stored} ?= gen_server:call(Pid, stored, infinity),
        {ok, Pid, Stored}
    end.

start_link_after_stop(OldPid, Id, Mod, Args) ->
    Monitor = erlang:monitor(process, OldPid),
    receive
        {'DOWN', Monitor, process, OldPid, _Reason} ->
            start_link(Id, Mod, Args)
    after ?STOP_TIMEOUT_MS ->
        _ = erlang:demonitor(Monitor, [flush]),
        {error, {storage_process_still_running, OldPid}}
    end.

%% @doc Sends a write. The storage process answers with
%% `#written{}' after the write, and every write before it, has
%% returned.
-spec write(pid(), non_neg_integer(), peace_storage:batch()) -> ok.
write(Pid, Seq, Batch) ->
    gen_server:cast(Pid, #write{seq = Seq, batch = Batch}).

%% @doc Sends a snapshot. `Batch' holds only the key `snapshot'.
%% `ChunkBytes' is the size of a chunk if this process encodes the snapshot.
%% The storage process answers with `#snapshot_written{}' after the
%% snapshot is stored.
-spec snapshot(pid(), peace_storage:batch(), pos_integer()) -> ok.
snapshot(Pid, Batch, ChunkBytes) ->
    gen_server:cast(Pid, #snapshot{batch = Batch, chunk_bytes = ChunkBytes}).

%% @doc Closes the backend and stops the storage process.
-spec stop(pid()) -> ok.
stop(Pid) ->
    gen_server:stop(Pid).

%% @doc The registered name of the storage process of the server `Name'.
-spec name(atom()) -> atom().
name(Name) ->
    list_to_atom("peace_writer_" ++ atom_to_list(Name)).

%% `init/1' does not fail when the backend fails to open. The server asks
%% for the result with the `stored' call, and this process then stops. The
%% server therefore receives the reason as a value and not as an exit
%% signal.
init({Server, Id, Mod, Args}) ->
    ?ETA_LABEL({writer, Id}),
    case peace_storage:open(Mod, Id, Args) of
        {ok, Storage, Stored} ->
            {ok, {opened, #state{server = Server, mod = Mod, storage = Storage}, Stored}};
        {error, Reason} ->
            {ok, {failed, Reason}}
    end.

handle_call(stored, _From, {opened, State, Stored}) ->
    {reply, {ok, Stored}, State};
handle_call(stored, _From, {failed, Reason}) ->
    {stop, normal, {error, Reason}, failed};
handle_call(_Other, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(#write{seq = Seq, batch = Batch}, State) ->
    write_groups(take_writes([{Seq, [Batch]}]), State);
handle_cast(#snapshot{batch = Batch, chunk_bytes = ChunkBytes}, State) ->
    {noreply, State, {continue, {snapshot, encode_snapshot(Batch, ChunkBytes, State)}}};
handle_cast(_Other, State) ->
    {noreply, State}.

handle_continue({snapshot, Batch}, State = #state{mod = Mod, storage = Storage}) ->
    snapshot_step(catch peace_storage:snapshot_begin(Mod, Batch, Storage), State).

handle_info(_Other, State) ->
    {noreply, State}.

terminate(_Reason, #state{mod = Mod, storage = Storage}) ->
    _ = peace_storage:close(Mod, Storage),
    ok;
terminate(_Reason, _State) ->
    ok.

%% Encodes the snapshot term of `Batch' for a backend with the form
%% `encoded', and sends the encoding to the server. See "Snapshots".
encode_snapshot(Batch = #{snapshot := {_Index, {encoded, _Chunks, _Size, _Crc}}}, _ChunkBytes, _State) ->
    Batch;
encode_snapshot(Batch = #{snapshot := {Index, Snapshot}}, ChunkBytes, State) ->
    #state{server = Server, mod = Mod} = State,
    case peace_storage:snapshot_form(Mod) of
        encoded ->
            Encoded = peace_chunks:encoded(Snapshot, ChunkBytes),
            Server ! #snapshot_encoded{writer = self(), index = Index, encoded = Encoded},
            Batch#{snapshot => {Index, Encoded}};
        _TermOrAny ->
            Batch
    end;
encode_snapshot(Batch, _ChunkBytes, _State) ->
    Batch.

%% Handles the result of one step of a snapshot. Before the next step, this
%% function performs the writes that are in the mailbox.
snapshot_step({done, Storage}, State = #state{server = Server}) ->
    Server ! #snapshot_written{writer = self()},
    {noreply, State#state{storage = Storage}};
snapshot_step({more, Storage}, State = #state{mod = Mod}) ->
    case write_groups(take_writes([]), State#state{storage = Storage}) of
        {noreply, AfterWrites = #state{storage = StorageAfterWrites}} ->
            Step = (catch peace_storage:snapshot_continue(Mod, StorageAfterWrites)),
            snapshot_step(Step, AfterWrites);
        Stop ->
            Stop
    end;
snapshot_step({error, Reason}, State) ->
    {stop, {shutdown, {storage_failed, Reason}}, State};
snapshot_step({'EXIT', Reason}, State) ->
    {stop, {shutdown, {storage_failed, Reason}}, State}.

%% Calls the backend once for each group, in order, and reports each group
%% to the server.
write_groups([], State) ->
    {noreply, State};
write_groups([{LastSeq, Batches} | Groups], State) ->
    #state{server = Server, mod = Mod, storage = Storage} = State,
    try peace_storage:write(Mod, merge(Batches), Storage) of
        {ok, WrittenStorage} ->
            Server ! #written{writer = self(), seq = LastSeq},
            write_groups(Groups, State#state{storage = WrittenStorage});
        {error, Reason} ->
            {stop, {shutdown, {storage_failed, Reason}}, State}
    catch
        Class:Reason:Stack ->
            {stop, {shutdown, {storage_failed, {Class, Reason, Stack}}}, State}
    end.

%% Takes from the mailbox the writes that are already there, and divides
%% them into groups. The pattern is the message format of a `gen_server'
%% cast. Each group holds the highest sequence number of the group and the
%% batches of the group. The groups and the batches are returned in the
%% order in which they were sent.
%%
%% `ReversedGroups' holds the groups that were taken so far. The groups and
%% the batches of each group are in reverse order.
take_writes(ReversedGroups) ->
    receive
        {'$gen_cast', #write{seq = Seq, batch = Batch}} ->
            take_writes(add_write(Seq, Batch, ReversedGroups))
    after 0 ->
        groups_in_sent_order(ReversedGroups, [])
    end.

%% A batch with a snapshot is a group of its own. `peace_core' guarantees
%% that every index under a snapshot was written as decided by an earlier
%% write. A merge of the snapshot with the earlier write would remove those
%% entries from the write.
add_write(Seq, Batch = #{snapshot := _}, ReversedGroups) ->
    [{Seq, [Batch]} | ReversedGroups];
add_write(Seq, Batch, ReversedGroups = [{_LastSeq, [#{snapshot := _}]} | _Earlier]) ->
    [{Seq, [Batch]} | ReversedGroups];
add_write(Seq, Batch, [{_LastSeq, Batches} | Earlier]) ->
    [{Seq, [Batch | Batches]} | Earlier];
add_write(Seq, Batch, []) ->
    [{Seq, [Batch]}].

groups_in_sent_order([], Groups) ->
    Groups;
groups_in_sent_order([{LastSeq, ReversedBatches} | Earlier], Groups) ->
    groups_in_sent_order(Earlier, [{LastSeq, lists:reverse(ReversedBatches)} | Groups]).

%% @doc Merges batches into one batch, in order.
%%
%% <ul>
%% <li>A later batch overrides an earlier batch. For entries, the later
%%   batch overrides the earlier batch index by index.</li>
%% <li>A snapshot removes every entry that the snapshot covers.</li>
%% <li>The result has `sync => false' only if every batch has it.</li>
%% </ul>
-spec merge([peace_storage:batch()]) -> peace_storage:batch().
merge([Batch]) ->
    Batch;
merge(Batches) ->
    Fields = merged_fields(Batches, #{}),
    Entries = merged_entries(Batches, #{}),
    Kept = entries_above(snapshot_index(Fields), Entries),
    Merged = put_entries(Kept, Fields),
    case all_defer_sync(Batches) of
        true ->
            Merged#{sync => false};
        false ->
            Merged
    end.

merged_fields([], Fields) ->
    Fields;
merged_fields([Batch | Rest], Fields) ->
    merged_fields(Rest, maps:merge(Fields, maps:with([promised, meta, snapshot], Batch))).

merged_entries([], Entries) ->
    Entries;
merged_entries([Batch | Rest], Entries) ->
    BatchEntries = maps:from_list(maps:get(entries, Batch, [])),
    merged_entries(Rest, maps:merge(Entries, BatchEntries)).

snapshot_index(#{snapshot := {Index, _Snapshot}}) ->
    Index;
snapshot_index(_Fields) ->
    0.

%% Returns the entries above `SnapshotIndex', in the order of the indexes.
entries_above(SnapshotIndex, Entries) ->
    IsAbove = fun(Index, _Entry) -> Index > SnapshotIndex end,
    lists:sort(maps:to_list(maps:filter(IsAbove, Entries))).

put_entries([], Fields) ->
    Fields;
put_entries(Entries, Fields) ->
    Fields#{entries => Entries}.

all_defer_sync([]) ->
    true;
all_defer_sync([Batch | Rest]) ->
    maps:get(sync, Batch, true) =:= false andalso all_defer_sync(Rest).
