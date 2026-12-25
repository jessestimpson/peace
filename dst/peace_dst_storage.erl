%% This module is the disk of the simulation. The disk is an ETS table that
%% the harness owns, so the data that a server wrote is still in the table
%% after the harness kills the server.
%%
%% Args: `#{tab := ets:table()}'. With `amnesia => true' the disk is empty
%% after a restart. This is the planted bug of the `amnesia' mode of
%% `peace_dst:init/2'. With `chunk_ms => N', each chunk of a snapshot
%% takes N ms of the clock of the simulation, so that a server takes further
%% snapshots while one is stored.
%%
%% With `disk => {Mod, Args}', every write also goes to that backend. A
%% server that opens its storage receives the state that the backend
%% recovered, and not the state in the ETS table. If the two states differ,
%% the difference is recorded for `disk_recovers' to report.
%%
%% A batch with `sync => false' does not have to be durable until the next
%% batch without that key. See `peace_storage'. For each index of such a
%% batch, this module records the entry that the index held before the
%% batch. When a server opens its storage, the backend may have recovered
%% that earlier entry instead of the entry of the batch. This module then
%% changes the ETS table to match, and the two states do not differ.
%%
%% A write or a snapshot of the backend can fail (see `disk_errors' in
%% `peace_dst'). The server then stops. The files can hold the batch that
%% failed, or not hold it, because the backend may have written the data
%% before the sync failed. This module keeps such a batch as a batch in
%% doubt. When the server opens its storage again, the backend must recover
%% the state without the batch, or the state with the whole batch. The ETS
%% table then holds the state that the backend recovered. A state that an
%% open returned is durable: a later open must recover it again.
%%
%% This module has the snapshot form `stream' (see `peace_storage'). It
%% keeps the chunks of a stream, and decodes them in the call that completes
%% the snapshot. The ETS table changes in that call. A backend that is given
%% with `disk' receives the stream if it has that form, and otherwise the
%% decoded term in one write. A server that opens its storage reads the
%% snapshot from such a backend one chunk at a time.
%%
%% The shipped `peace_storage_dets' runs under the simulation in this way.
%% The dets calls of `peace_storage_dets' go to `eta_dets'. `eta_dets' keeps
%% the file but is not dets. The simulation therefore tests how the backend
%% uses dets, and does not test dets.
-module(peace_dst_storage).

-behaviour(peace_storage).

-export([open/2, write/2, close/1, snapshot_form/0]).
-export([snapshot_stream_begin/2, snapshot_stream_chunk/2, snapshot_stream_end/3, snapshot_read/2]).
-define(DST_MACHINE, {module, peace_dst_machine, []}).

-export([promised/2, entries/2, snapshot_index/2, decided/3]).

open(Id, Args = #{tab := Tab}) ->
    case maps:get(amnesia, Args, false) of
        true -> true = ets:match_delete(Tab, {{Id, '_'}, '_'});
        false -> ok
    end,
    case Args of
        #{disk := {Mod, DiskArgs}, node := Node} ->
            %% The backend is opened on the node of the server, and the node
            %% is given by name. Table names are per node, and the first
            %% start of a server happens before the server is placed on a
            %% node.
            case eta_net:with_node(Node, fun() -> open_backend(Mod, Id, DiskArgs) end) of
                {ok, Disk, Opened} ->
                    State = {Tab, Id, {Mod, Disk, Node}},
                    Read = fun(Position) -> snapshot_read(Position, State) end,
                    {ok, Recovered} = peace_storage:load_snapshot(Read, ?DST_MACHINE, Opened),
                    ok = revert_unsynced(Tab, Id, maps:get(entries, Recovered, #{})),
                    ok = settle_in_doubt(Tab, Id, Recovered),
                    true = ets:match_delete(Tab, {{unsynced, Id, '_'}, '_'}),
                    Stored = stored(Tab, Id),
                    _ = Recovered =:= Stored orelse ets:insert(Tab, {{disk_differs, Id}, Recovered, Stored}),
                    {ok, State, Opened};
                {error, Reason} ->
                    peace_dst:bump(failed_opens),
                    {error, Reason}
            end;
        #{chunk_ms := ChunkMs} ->
            {ok, {Tab, Id, {chunk_ms, ChunkMs}}, stored(Tab, Id)};
        #{supply_incarnation := true} ->
            %% The backend supplies the incarnation of the server. See
            %% `peace_storage:stored()'. The value is the number of times
            %% that the storage of the server was opened, which is never
            %% used a second time at the address. The server ignores the
            %% value if it recovers a stored identity.
            N = ets:update_counter(Tab, {opened, Id}, 1, {{opened, Id}, 0}),
            {ok, {Tab, Id, none}, (stored(Tab, Id))#{incarnation => {supplied, N}}};
        _ ->
            {ok, {Tab, Id, none}, stored(Tab, Id)}
    end.

%% Opens the backend. A backend may raise an exception in place of an error
%% result. Only an exception that an injected error causes is an error of the
%% open: such an exception holds the reason that eta gives to the operation.
open_backend(Mod, Id, DiskArgs) ->
    try
        peace_storage:open(Mod, Id, DiskArgs)
    catch
        error:{badmatch, {error, Reason}} when Reason =:= eio; Reason =:= enospc ->
            {error, Reason}
    end.

%% Decides whether the backend recovered the batch in doubt of a server. If
%% the recovered state is not the state of the ETS table, the batch is
%% applied to the table. `open/2' then compares the two states.
settle_in_doubt(Tab, Id, Recovered) ->
    case ets:take(Tab, {in_doubt, Id}) of
        [] ->
            ok;
        [{_, Batch}] ->
            case Recovered =:= stored(Tab, Id) of
                true ->
                    peace_dst:bump(in_doubt_lost);
                false ->
                    {ok, _} = write(Batch, {Tab, Id, none}),
                    peace_dst:bump(in_doubt_kept)
            end
    end,
    ok.

%% Records a batch that the backend failed to write.
failed(Batch, Reason, Tab, Id) ->
    true = ets:insert(Tab, {{in_doubt, Id}, Batch}),
    peace_dst:bump(storage_failures),
    {error, Reason}.

%% The state that the ETS table holds for a server.
stored(Tab, Id) ->
    Stored0 = #{entries => entries(Tab, Id)},
    Stored1 =
        case promised(Tab, Id) of
            undefined -> Stored0;
            Epoch -> Stored0#{promised => Epoch}
        end,
    Stored2 =
        case ets:lookup(Tab, {Id, meta}) of
            [{_, Meta}] -> Stored1#{meta => Meta};
            [] -> Stored1
        end,
    case ets:lookup(Tab, {Id, snapshot}) of
        [{_, Snapshot}] -> Stored2#{snapshot => Snapshot};
        [] -> Stored2
    end.

write(Batch, {Tab, Id, Disk0, Snapshot}) ->
    %% A write between two chunks of a snapshot.
    case write(Batch, {Tab, Id, Disk0}) of
        {ok, {Tab, Id, Disk}} -> {ok, {Tab, Id, Disk, Snapshot}};
        {error, Reason} -> {error, Reason}
    end;
write(Batch, {Tab, Id, {Mod, Disk0, Node}}) ->
    %% No code between the two writes yields to the scheduler, so a kill
    %% cannot happen between the two writes.
    case eta_net:with_node(Node, fun() -> peace_storage:write(Mod, Batch, Disk0) end) of
        {ok, Disk} ->
            ok = note_unsynced(Batch, Tab, Id),
            {ok, _} = write(Batch, {Tab, Id, none}),
            {ok, {Tab, Id, {Mod, Disk, Node}}};
        {error, Reason} ->
            failed(Batch, Reason, Tab, Id)
    end;
write(Batch, {Tab, Id, Slow = {chunk_ms, _}}) ->
    {ok, _} = write(Batch, {Tab, Id, none}),
    {ok, {Tab, Id, Slow}};
write(Batch, State = {Tab, Id, none}) ->
    Promised = [{{Id, promised}, B} || {promised, B} <- maps:to_list(Batch)] ++ [{{Id, meta}, M} || {meta, M} <- maps:to_list(Batch)],
    Entries = [{{Id, I}, Entry} || {I, Entry} <- maps:get(entries, Batch, [])],
    true = ets:insert(Tab, Promised ++ Entries),
    %% The record that the harness keeps of decided values is updated here,
    %% at the write. The record is not read from the disks between steps,
    %% because a server may decide an index and drop that index under a
    %% snapshot within one step.
    ok = decided(Tab, Id, Batch),
    case Batch of
        #{snapshot := {Index, Snapshot}} ->
            true = ets:insert(Tab, {{Id, snapshot}, {Index, Snapshot}}),
            _ = ets:select_delete(Tab, [
                {{{Id, '$1'}, '_'}, [{is_integer, '$1'}, {'=<', '$1', Index}], [true]}
            ]),
            peace_dst:bump(snapshots);
        _ ->
            ok
    end,
    {ok, State}.

%% Records, for each index of a batch that is not synced, the entry that the
%% index held before the batch. A synced batch makes every earlier batch
%% durable, so it removes these records.
note_unsynced(#{sync := false, entries := Entries}, Tab, Id) ->
    lists:foreach(
        fun({I, _Entry}) ->
            Before =
                case ets:lookup(Tab, {Id, I}) of
                    [{_, Entry0}] -> {entry, Entry0};
                    [] -> none
                end,
            ets:insert_new(Tab, {{unsynced, Id, I}, Before})
        end,
        Entries
    );
note_unsynced(_Batch, Tab, Id) ->
    true = ets:match_delete(Tab, {{unsynced, Id, '_'}, '_'}),
    ok.

%% For each index that was written without a sync: if the backend recovered
%% the entry that the index held before, the table is changed to hold that
%% entry.
revert_unsynced(Tab, Id, Recovered) ->
    lists:foreach(
        fun([I, Before]) ->
            case {Before, maps:find(I, Recovered)} of
                {{entry, Entry}, {ok, Entry}} ->
                    true = ets:insert(Tab, {{Id, I}, Entry}),
                    true = ets:delete(Tab, {unsynced, Id, I}),
                    peace_dst:bump(unsynced_lost);
                {none, error} ->
                    true = ets:delete(Tab, {Id, I}),
                    true = ets:delete(Tab, {unsynced, Id, I}),
                    peace_dst:bump(unsynced_lost);
                _ ->
                    ok
            end
        end,
        ets:match(Tab, {{unsynced, Id, '$1'}, '$2'})
    ).

%% Adds the `learned' entries of a batch to the record that the harness
%% keeps of decided values. If the record already holds another value for
%% an index, the conflict is recorded for `agreement' to report.
decided(Tab, Id, Batch) ->
    lists:foreach(
        fun
            ({I, {learned, Value}}) ->
                case ets:insert_new(Tab, {{decided, I}, Value}) of
                    true ->
                        ok;
                    false ->
                        case ets:lookup_element(Tab, {decided, I}, 2) of
                            Value -> ok;
                            Earlier -> ets:insert(Tab, {{conflict, I, Id}, Value, Earlier})
                        end
                end;
            (_) ->
                ok
        end,
        maps:get(entries, Batch, [])
    ).

snapshot_form() ->
    stream.

%% The state during a stream is `{Tab, Id, Disk, {stream, Index, Chunks}}'.
%% `Chunks' holds the chunks in reverse order.
snapshot_stream_begin(Index, {Tab, Id, Disk0}) ->
    case on_stream_disk(fun(Mod, Backend) -> Mod:snapshot_stream_begin(Index, Backend) end, Disk0) of
        {ok, Disk} -> {ok, {Tab, Id, Disk, {stream, Index, []}}};
        {error, Reason} -> stream_failed(Reason)
    end.

snapshot_stream_chunk(Chunk, {Tab, Id, Disk0, {stream, Index, Chunks}}) ->
    _ = case Disk0 of
        {chunk_ms, ChunkMs} -> eta_time:sleep(ChunkMs);
        _ -> ok
    end,
    case on_stream_disk(fun(Mod, Backend) -> Mod:snapshot_stream_chunk(Chunk, Backend) end, Disk0) of
        {ok, Disk} -> {ok, {Tab, Id, Disk, {stream, Index, [Chunk | Chunks]}}};
        {error, Reason} -> stream_failed(Reason)
    end.

%% A stream that fails before its end changes nothing that is stored. No
%% batch is in doubt.
stream_failed(Reason) ->
    peace_dst:bump(storage_failures),
    peace_dst:bump(stream_failures),
    {error, Reason}.

%% No code between the write to the backend and the write to the ETS table
%% yields to the scheduler, so a kill cannot happen between the two.
snapshot_stream_end(Size, Crc, {Tab, Id, Disk0, {stream, Index, Reversed}}) ->
    Chunks = lists:reverse(Reversed),
    {Size, Crc} = {iolist_size(Chunks), erlang:crc32(Chunks)},
    {ok, Snapshot} = peace_snapshot:decode(?DST_MACHINE, Chunks),
    Batch = #{snapshot => {Index, Snapshot}},
    case streams(Disk0) of
        true ->
            case on_stream_disk(fun(Mod, Backend) -> Mod:snapshot_stream_end(Size, Crc, Backend) end, Disk0) of
                {ok, Disk} ->
                    %% The end of the stream synced every entry.
                    ok = note_unsynced(Batch, Tab, Id),
                    {ok, _} = write(Batch, {Tab, Id, none}),
                    {ok, {Tab, Id, Disk}};
                {error, Reason} ->
                    peace_dst:bump(checkpoint_failures),
                    failed(Batch, Reason, Tab, Id)
            end;
        false ->
            write(Batch, {Tab, Id, Disk0})
    end.

snapshot_read(Position, {_Tab, _Id, {Mod, Disk, Node}}) ->
    eta_net:with_node(Node, fun() -> peace_storage:snapshot_read(Mod, Position, Disk) end).

streams({Mod, _Backend, _Node}) ->
    peace_storage:snapshot_form(Mod) =:= stream;
streams(_NoBackend) ->
    false.

%% Calls `Fun' with the backend if the backend receives a stream.
on_stream_disk(Fun, Disk) ->
    case streams(Disk) of
        true ->
            {Mod, Backend0, Node} = Disk,
            case eta_net:with_node(Node, fun() -> Fun(Mod, Backend0) end) of
                {ok, Backend} -> {ok, {Mod, Backend, Node}};
                {error, Reason} -> {error, Reason}
            end;
        false ->
            {ok, Disk}
    end.

close({Tab, Id, Disk, _Snapshot}) ->
    close({Tab, Id, Disk});
close({_Tab, _Id, {Mod, Disk, Node}}) ->
    eta_net:with_node(Node, fun() -> peace_storage:close(Mod, Disk) end);
close(_State) ->
    ok.

promised(Tab, Id) ->
    case ets:lookup(Tab, {Id, promised}) of
        [{_, Epoch}] -> Epoch;
        [] -> undefined
    end.

entries(Tab, Id) ->
    maps:from_list([{I, Entry} || [I, Entry] <- ets:match(Tab, {{Id, '$1'}, '$2'}), is_integer(I)]).

snapshot_index(Tab, Id) ->
    case ets:lookup(Tab, {Id, snapshot}) of
        [{_, {Index, _}}] -> Index;
        [] -> 0
    end.
