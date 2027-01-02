%% A storage backend that loses the data that was not synced.
%%
%% The backend keeps the data of a server in an ETS table of the test. A
%% batch with `sync => false' changes only the state of the backend. The next
%% batch without that key writes the whole state to the table. `open/2'
%% returns the data of the table. A stop of a server with this backend is
%% therefore a loss of power at the worst time that `peace_storage' permits.
%%
%% Args: the ETS table. The row `{power, off}' stops every write to the
%% table, so that a test can turn off the power of all servers at one time.
-module(peace_power_loss_storage).

-behaviour(peace_storage).

-export([new/0, power/2]).
-export([open/2, write/2, close/1]).

new() ->
    ets:new(?MODULE, [public]).

power(OnOrOff, Table) ->
    true = ets:insert(Table, {power, OnOrOff}),
    ok.

open(ServerId, Table) ->
    Stored =
        case ets:lookup(Table, {data, ServerId}) of
            [{_Key, Data}] -> Data;
            [] -> #{}
        end,
    {ok, {Table, ServerId, Stored}, Stored}.

write(Batch, {Table, ServerId, Stored}) ->
    Fields = maps:merge(Stored, maps:with([promised, meta, snapshot], Batch)),
    Entries = maps:get(entries, Stored, #{}),
    Written = maps:merge(Entries, maps:from_list(maps:get(entries, Batch, []))),
    {Floor, _Snapshot} = maps:get(snapshot, Fields, {0, none}),
    New = Fields#{entries => maps:filter(fun(Index, _Entry) -> Index > Floor end, Written)},
    IsSynced = maps:get(sync, Batch, true) andalso ets:lookup(Table, power) =/= [{power, off}],
    _ = IsSynced andalso ets:insert(Table, {{data, ServerId}, New}),
    {ok, {Table, ServerId, New}}.

close(_State) ->
    ok.
