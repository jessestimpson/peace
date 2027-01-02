%% A change of the members is complete when `peace:change_members/4' or
%% `peace:replace_member/3' returns `{ok, ok, Leader}'. The servers that the
%% change removed are then not needed again, also after a loss of power.
-module(peace_stored_config_tests).

-include_lib("eunit/include/eunit.hrl").

-define(TEST_MACHINE, {module, peace_test_machine, #{}}).

%% Each test removes servers with a change, turns off the power of every
%% server as soon as the change returns, and loses one member of the new
%% configuration. The other members are a majority of the new configuration.
%% They are not a majority of the old configuration.
power_loss_after_change_test_() ->
    {timeout, 120, [
        {lists:concat([Change, ", loss of member ", Lost]),
            {timeout, 30, fun() -> power_loss(Change, Lost) end}}
     || Change <- [replace, change], Lost <- [1, 2, 3]
    ]}.

power_loss(Change, LostPosition) ->
    {ok, _} = application:ensure_all_started(peace),
    Table = peace_power_loss_storage:new(),
    Tag = erlang:unique_integer([positive]),
    Ids = [{list_to_atom(lists:concat([peace_sc, Tag, "_", N])), node()} || N <- lists:seq(1, 5)],
    try
        Old = lists:sublist(Ids, 3),
        {ok, Old, []} = peace:start_cluster(Old, ?TEST_MACHINE, opts(Table)),
        {ok, ok, _} = propose(Old, {put, a, 1}),
        New = change(Change, Ids, Table),
        ok = peace_power_loss_storage:power(off, Table),
        [_ = peace:stop_server(Id) || Id <- Ids],
        ok = peace_power_loss_storage:power(on, Table),
        Left = New -- [lists:nth(LostPosition, New)],
        [ok = start(Id, Table) || Id <- Left],
        ?assertMatch({ok, 1, _}, propose(Left, {get, a}))
    after
        ok = application:stop(peace),
        ets:delete(Table)
    end.

%% The server C loses its stored state and is replaced.
change(replace, [A, B, C | _], Table) ->
    ok = peace:stop_server(C),
    true = ets:delete(Table, {data, C}),
    ok = start(C, Table),
    {ok, ok, _} = replace([A, B], C, 100),
    [A, B, C];
change(change, [A, B, C, D, E], Table) ->
    [ok = start(Id, Table) || Id <- [D, E]],
    {ok, ok, _} = peace:change_members([A, B, C], [C, D, E], majority),
    [C, D, E].

%% The server that was stopped can be the leader.
replace(Ids, New, Attempts) ->
    case peace:replace_member(Ids, New) of
        {error, no_leader} when Attempts > 1 ->
            timer:sleep(50),
            replace(Ids, New, Attempts - 1);
        Answer ->
            Answer
    end.

start(Id, Table) ->
    peace:start_server((opts(Table))#{id => Id, machine => ?TEST_MACHINE}).

opts(Table) ->
    #{election_timeout_ms => 100, storage => {peace_power_loss_storage, Table}}.

%% Proposes until a leader answers, for at most five seconds.
propose(Ids, Value) ->
    propose(Ids, Value, 100).

propose(Ids, Value, Attempts) ->
    case peace:propose(Ids, Value, 1000) of
        {error, no_leader} when Attempts > 1 ->
            timer:sleep(50),
            propose(Ids, Value, Attempts - 1);
        Answer ->
            Answer
    end.
