%% @doc A check of the contract between a storage backend and
%% `peace_server'. The check is for the tests of a backend, including a
%% backend that is not part of peace.
%%
%% The contract: after any sequence of writes, `open/2' returns exactly what
%% was written. This holds whether the process that opened the store closed
%% it or was killed while it held the store.
%%
%% The check applies to a backend whose data survives the end of the process
%% that opened the store. `peace_storage_mem' does not pass it.
%%
%% For a backend with the snapshot form `stream', the check writes a
%% snapshot as a stream, and the entries of the batch after the stream.
%%
%% See `peace_storage' for the meaning of each key of a batch.
-module(peace_storage_check).

-export([conforms/3, open_and_close/2]).

-define(SERVER_ID, {peace_storage_check, node()}).
-define(ROUNDS, 6).
%% The machine of the snapshots of the check. A snapshot is decoded with the
%% machine, and this machine has no part callbacks.
-define(CHECK_MACHINE, {module, ?MODULE, []}).
%% The size of a chunk of a snapshot that is written as a stream.
-define(CHUNK_BYTES, 16).

%% @doc Opens the store in a separate process, closes it, and returns the
%% data that the open recovered. A store that was never written to must
%% return `#{entries => #{}}'.
-spec open_and_close(module(), term()) -> peace_storage:stored().
open_and_close(Mod, Args) ->
    recovered_by_owner({Mod, Args}, [], close).

%% @doc Runs 6 rounds of random writes that are determined by `Seed'.
%% `Args' is the second argument of `open/2', and must name a store that
%% holds no data. The function raises an error if an open recovers data
%% other than the data that was written.
%%
%% A new owner performs each round. The owner ends the round either by
%% closing the store or by being killed. Every owner must recover everything
%% that all the earlier owners wrote.
-spec conforms(module(), term(), integer()) -> ok.
conforms(Mod, Args, Seed) ->
    Model = #{entries => #{}},
    check_rounds(?ROUNDS, {Mod, Args}, Seed, Model, rand:seed_s(exsss, Seed)).

%% `Model' is the data that the earlier rounds wrote.
check_rounds(0, _Storage, _Seed, _Model, _Rand) ->
    ok;
check_rounds(Rounds, Storage, Seed, Model, Rand) ->
    {RandomBatches, RandAfterBatches} = random_batches(Rand),
    Batches = lawful_batches(RandomBatches, Model, []),
    {Roll, NextRand} = rand:uniform_s(RandAfterBatches),
    Recovered = recovered_by_owner(Storage, Batches, owner_end(Roll)),
    ok = check_recovered(Recovered, Model, Seed),
    check_rounds(Rounds - 1, Storage, Seed, apply_batches(Batches, Model), NextRand).

random_batches(Rand) ->
    {Count, NextRand} = rand:uniform_s(8, Rand),
    random_batches(Count, NextRand, []).

random_batches(0, Rand, Batches) ->
    {lists:reverse(Batches), Rand};
random_batches(Count, Rand, Batches) ->
    {Batch, NextRand} = random_batch(Rand),
    random_batches(Count - 1, NextRand, [Batch | Batches]).

%% Generates one random batch. The batch contains one of the following:
%%   - a promise
%%   - entries
%%   - a promise and entries
%%   - neither a promise nor entries
%%   - a snapshot, with only the entries above the snapshot
%%   - a `meta'
%% The batches use few indexes. Entries are therefore overwritten, as an
%% acceptor overwrites entries, and dropped.
random_batch(Rand) ->
    {Kind, RandAfterKind} = rand:uniform_s(6, Rand),
    {Round, RandAfterRound} = rand:uniform_s(50, RandAfterKind),
    {Count, RandAfterCount} = rand:uniform_s(5, RandAfterRound),
    {Entries, NextRand} = random_entries(Count, Round, RandAfterCount, #{}),
    {batch_of_kind(Kind, Round, Count, Entries), NextRand}.

%% `Entries' is a map, so the result has one write for each index. peace
%% never sends two writes for one index in a batch.
random_entries(0, _Round, Rand, Entries) ->
    {maps:to_list(Entries), Rand};
random_entries(Count, Round, Rand, Entries) ->
    {Index, RandAfterIndex} = rand:uniform_s(12, Rand),
    {Decided, NextRand} = rand:uniform_s(3, RandAfterIndex),
    Value = {'$usr', {{Round, ?SERVER_ID}, Index}, {put, Index, Round}},
    Entry = {entry_epoch(Decided, Round), Value},
    random_entries(Count - 1, Round, NextRand, Entries#{Index => Entry}).

entry_epoch(1, _Round) ->
    learned;
entry_epoch(_Decided, Round) ->
    {Round, ?SERVER_ID}.

batch_of_kind(1, Round, _Count, _Entries) ->
    #{promised => {Round, ?SERVER_ID}};
batch_of_kind(2, _Round, _Count, Entries) ->
    #{entries => Entries};
batch_of_kind(3, Round, _Count, Entries) ->
    #{promised => {Round, ?SERVER_ID}, entries => Entries};
batch_of_kind(4, _Round, _Count, _Entries) ->
    #{};
batch_of_kind(5, Round, Count, Entries) ->
    #{
        snapshot => {Count, {{state, Round}, #{}, config}},
        entries => [Entry || Entry = {Index, _} <- Entries, Index > Count]
    };
batch_of_kind(6, Round, _Count, _Entries) ->
    #{meta => #{node => node(), incarnation => <<Round:128>>}}.

%% Removes from the batches the writes that `peace_core' never makes:
%%   - an entry at or below the snapshot
%%   - a snapshot that is not newer than the snapshot that is already stored
lawful_batches([], _Model, Lawful) ->
    lists:reverse(Lawful);
lawful_batches([RandomBatch | Rest], Model, Lawful) ->
    StoredIndex = snapshot_index(Model, 0),
    Batch = remove_old_snapshot(RandomBatch, StoredIndex),
    LawfulBatch = remove_covered_entries(Batch, snapshot_index(Batch, StoredIndex)),
    lawful_batches(Rest, apply_batch(LawfulBatch, Model), [LawfulBatch | Lawful]).

remove_old_snapshot(Batch = #{snapshot := {Index, _Snapshot}}, StoredIndex)
  when Index =< StoredIndex ->
    maps:remove(snapshot, Batch);
remove_old_snapshot(Batch, _StoredIndex) ->
    Batch.

remove_covered_entries(Batch = #{entries := Entries}, SnapshotIndex) ->
    Batch#{entries := [Entry || Entry = {Index, _} <- Entries, Index > SnapshotIndex]};
remove_covered_entries(Batch, _SnapshotIndex) ->
    Batch.

owner_end(Roll) when Roll < 0.5 ->
    close;
owner_end(_Roll) ->
    kill.

%% Does the following:
%%   1. Opens the store in a separate process, as a server does.
%%   2. Writes `Batches' to the store.
%%   3. Ends that process in the way that `End' requests.
%% Returns the data that the open recovered.
recovered_by_owner(Storage, Batches, End) ->
    Checker = self(),
    {Owner, Monitor} = spawn_monitor(fun() -> own_store(Checker, Storage, Batches, End) end),
    Recovered = await_recovered(Owner, Monitor),
    ok = await_owner_end(Owner, Monitor),
    Recovered.

own_store(Checker, {Mod, Args}, Batches, End) ->
    {ok, Opened, OpenedData} = peace_storage:open(Mod, ?SERVER_ID, Args),
    Read = fun(Position) -> peace_storage:snapshot_read(Mod, Position, Opened) end,
    {ok, Stored} = peace_storage:load_snapshot(Read, ?CHECK_MACHINE, OpenedData),
    Checker ! {recovered, self(), Stored},
    Written = write_batches(Mod, Batches, Opened),
    end_owner(End, Checker, Mod, Written).

write_batches(_Mod, [], State) ->
    State;
write_batches(Mod, [Batch | Rest], State) ->
    {ok, Written} = write_batch(Mod, Batch, State),
    write_batches(Mod, Rest, Written).

write_batch(Mod, Batch = #{snapshot := {Index, Snapshot}}, State) ->
    case peace_storage:snapshot_form(Mod) of
        stream ->
            {ok, Begun} = peace_storage:snapshot_stream_begin(Mod, Index, State),
            Encoder = peace_snapshot:encoder(?CHECK_MACHINE, Snapshot, ?CHUNK_BYTES),
            {ok, Streamed} = write_stream(Mod, peace_snapshot:next(Encoder), Begun),
            peace_storage:write(Mod, maps:remove(snapshot, Batch), Streamed);
        term ->
            peace_storage:write(Mod, Batch, State)
    end;
write_batch(Mod, Batch, State) ->
    peace_storage:write(Mod, Batch, State).

write_stream(Mod, {chunk, Chunk, Encoder}, State) ->
    {ok, Written} = peace_storage:snapshot_stream_chunk(Mod, Chunk, State),
    write_stream(Mod, peace_snapshot:next(Encoder), Written);
write_stream(Mod, {done, Size, Crc}, State) ->
    peace_storage:snapshot_stream_end(Mod, Size, Crc, State).

%% An owner that must be killed tells the checker that the writes have
%% returned, and then waits for the kill.
end_owner(close, _Checker, Mod, State) ->
    ok = peace_storage:close(Mod, State);
end_owner(kill, Checker, _Mod, _State) ->
    Checker ! {written, self()},
    receive
        never ->
            ok
    end.

await_recovered(Owner, Monitor) ->
    receive
        {recovered, Owner, Stored} ->
            Stored;
        {'DOWN', Monitor, process, Owner, Reason} ->
            error({owner_died, Reason})
    end.

await_owner_end(Owner, Monitor) ->
    receive
        {written, Owner} ->
            exit(Owner, kill),
            receive
                {'DOWN', Monitor, process, Owner, killed} ->
                    ok
            end;
        {'DOWN', Monitor, process, Owner, normal} ->
            ok;
        {'DOWN', Monitor, process, Owner, Reason} ->
            error({owner_died, Reason})
    end.

check_recovered(Recovered, Model, Seed) ->
    case Recovered =:= Model of
        true ->
            ok;
        false ->
            error({recovered_differs, #{seed => Seed, expected => Model, recovered => Recovered}})
    end.

apply_batches([], Model) ->
    Model;
apply_batches([Batch | Rest], Model) ->
    apply_batches(Rest, apply_batch(Batch, Model)).

apply_batch(Batch, Model = #{entries := Entries}) ->
    Updated = maps:merge(Model, maps:with([promised, snapshot, meta], Batch)),
    SnapshotIndex = snapshot_index(Updated, 0),
    Written = maps:merge(Entries, maps:from_list(maps:get(entries, Batch, []))),
    Updated#{entries := maps:filter(fun(Index, _Entry) -> Index > SnapshotIndex end, Written)}.

%% Returns the index of the snapshot of a batch or of a model, and
%% `Default' when there is no snapshot.
snapshot_index(#{snapshot := {Index, _Snapshot}}, _Default) ->
    Index;
snapshot_index(_NoSnapshot, Default) ->
    Default.
