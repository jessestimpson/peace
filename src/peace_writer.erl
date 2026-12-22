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
%% The server sends a snapshot in the form that the backend states (see
%% `peace_storage'). For the form `stream':
%%
%% <ol>
%% <li>The server casts `#stream_begin{}', and `#stream_chunk{}' with the
%%   first chunk.</li>
%% <li>This process stores the chunk and sends `#stream_chunk_written{}' to
%%   the server.</li>
%% <li>The server casts the next chunk. One chunk is therefore in memory at
%%   a time, and the snapshot term is not copied to this process.</li>
%% <li>The server casts `#stream_end{}' after the last chunk. This process
%%   completes the snapshot and sends `#snapshot_written{}'.</li>
%% </ol>
%%
%% This process performs the writes that arrive between two chunks. A large
%% snapshot therefore does not delay the acceptances of the server.
%%
%% For the form `term', the server casts `#snapshot{batch}'. The batch holds
%% only the snapshot, and it has no sequence number. This process writes the
%% batch in one call of the backend and sends `#snapshot_written{}'.
%%
%% The writes that are performed between two chunks were sent after the
%% snapshot. `peace_core' guarantees that every index under a snapshot was
%% written as decided by a write that was sent before the snapshot. Those
%% writes are performed before the stream begins, because this process takes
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

-export([start_link/3, write/3, snapshot/2, stop/1, name/1, merge/1]).
-export([stream_begin/2, stream_chunk/2, stream_end/3, read_snapshot/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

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
%% The storage process answers with `#snapshot_written{}' after the
%% snapshot is stored.
-spec snapshot(pid(), peace_storage:batch()) -> ok.
snapshot(Pid, Batch) ->
    gen_server:cast(Pid, #snapshot{batch = Batch}).

%% @doc Starts the snapshot at `Index', which arrives as a stream. See
%% "Snapshots".
-spec stream_begin(pid(), peace:index()) -> ok.
stream_begin(Pid, Index) ->
    gen_server:cast(Pid, #stream_begin{index = Index}).

%% @doc Sends the next chunk of a stream. The storage process answers with
%% `#stream_chunk_written{}'.
-spec stream_chunk(pid(), iodata()) -> ok.
stream_chunk(Pid, Bytes) ->
    gen_server:cast(Pid, #stream_chunk{bytes = Bytes}).

%% @doc Completes a stream. The storage process answers with
%% `#snapshot_written{}'.
-spec stream_end(pid(), non_neg_integer(), non_neg_integer()) -> ok.
stream_end(Pid, Size, Crc) ->
    gen_server:cast(Pid, #stream_end{size = Size, crc = Crc}).

%% @doc Reads the stored snapshot at `Position'. The server calls this
%% function before its first write. See `peace_storage:load_snapshot/3'.
-spec read_snapshot(pid(), term()) -> peace_storage:snapshot_read().
read_snapshot(Pid, Position) ->
    gen_server:call(Pid, {read_snapshot, Position}, infinity).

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
handle_call({read_snapshot, Position}, _From, State = #state{mod = Mod, storage = Storage}) ->
    {reply, peace_storage:snapshot_read(Mod, Position, Storage), State};
handle_call(_Other, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(#write{seq = Seq, batch = Batch}, State) ->
    write_groups(take_writes([{Seq, [Batch]}]), State);
handle_cast(#snapshot{batch = Batch}, State = #state{mod = Mod, storage = Storage}) ->
    Written = #snapshot_written{writer = self()},
    snapshot_result(catch peace_storage:write(Mod, Batch, Storage), Written, State);
handle_cast(#stream_begin{index = Index}, State = #state{mod = Mod, storage = Storage}) ->
    snapshot_result(catch peace_storage:snapshot_stream_begin(Mod, Index, Storage), none, State);
handle_cast(#stream_chunk{bytes = Bytes}, State = #state{mod = Mod, storage = Storage}) ->
    Written = #stream_chunk_written{writer = self()},
    snapshot_result(catch peace_storage:snapshot_stream_chunk(Mod, Bytes, Storage), Written, State);
handle_cast(#stream_end{size = Size, crc = Crc}, State = #state{mod = Mod, storage = Storage}) ->
    Written = #snapshot_written{writer = self()},
    snapshot_result(catch peace_storage:snapshot_stream_end(Mod, Size, Crc, Storage), Written, State);
handle_cast(_Other, State) ->
    {noreply, State}.

handle_info(_Other, State) ->
    {noreply, State}.

terminate(_Reason, #state{mod = Mod, storage = Storage}) ->
    _ = peace_storage:close(Mod, Storage),
    ok;
terminate(_Reason, _State) ->
    ok.

%% Handles the result of a call of the backend for a snapshot, and sends
%% `Report' to the server.
snapshot_result({ok, Storage}, Report, State = #state{server = Server}) ->
    _ = Report =:= none orelse (Server ! Report),
    {noreply, State#state{storage = Storage}};
snapshot_result({error, Reason}, _Report, State) ->
    {stop, {shutdown, {storage_failed, Reason}}, State};
snapshot_result({'EXIT', Reason}, _Report, State) ->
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
    [{Seq, [Batch | Batches]} | Earlier].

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
