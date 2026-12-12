%% @doc The learner role of a server: applies decided values.
%%
%% Every server applies the decided values to its state machine in the order
%% of their indexes. This module is a part of `peace_core': it reads and
%% updates the state of the server. `advance/1' applies every decided entry
%% that is contiguous with the commit index, and returns the replies to the
%% callers that wait at the leader and the effects of the machine.
%%
%% A value with a session is applied at most once. See
%% `peace_core_sessions'.
-module(peace_core_learner).

-include("peace_core.hrl").

-export([advance/1, run_query/2, machine_effects/1]).

%% @doc Applies every decided entry contiguous with the commit index.
-spec advance(peace_core:core()) -> {peace_core:core(), [peace_core:effect()]}.
advance(Core) ->
    advance(Core, []).

advance(Core0 = #core{commit_index = Commit, log = Log}, Applied) ->
    Index = Commit + 1,
    case Log of
        #{Index := {learned, Value}} ->
            {Core, Effects} = apply_value(Index, Value, Core0#core{commit_index = Index}),
            advance(Core, [Effects | Applied]);
        _ ->
            {Core0, lists:append(lists:reverse(Applied))}
    end.

apply_value(Index, {'$usr', Tag, Value}, Core0) ->
    {Core, Reply, Effects} = apply_to_machine(Index, Value, Core0),
    reply_applied(Index, Tag, Reply, Effects, Core);
apply_value(Index, {'$ses', Tag, Session, Value}, Core) ->
    apply_session_value(Index, Tag, Session, Value, Core);
apply_value(Index, {'$cfg', Tag, Config}, Core = #core{configs = Configs}) ->
    Applied = Core#core{configs = peace_core_config:apply_entry(Index, Config, Configs)},
    reply_to_caller(Index, Tag, ok, Applied);
apply_value(Index, {'$noop', Tag}, Core) ->
    reply_to_caller(Index, Tag, noop, Core).

apply_to_machine(Index, Value, Core = #core{machine = Machine, machine_state = MachineState0}) ->
    {MachineState, Reply, Effects} =
        peace_machine:apply(Machine, #{index => Index}, Value, MachineState0),
    {Core#core{machine_state = MachineState}, Reply, Effects}.

%% Only the leader performs the effects of the machine.
reply_applied(Index, Tag, Reply, Effects, Core0 = #core{role = Role}) ->
    {Core, Replies} = reply_to_caller(Index, Tag, Reply, Core0),
    {Core, Replies ++ effects_of_leader(Role, Effects)}.

effects_of_leader(leader, Effects) ->
    machine_effects(Effects);
effects_of_leader(_Role, _Effects) ->
    [].

%% See "Sessions".
apply_session_value(Index, Tag, Session, Value, Core) ->
    case session_status(Session, Core) of
        next ->
            apply_next_session_value(Index, Tag, Session, Value, Core);
        {applied, Reply} ->
            reply_to_caller(Index, Tag, Reply, Core);
        {gap, Last} ->
            reply_to_caller(Index, Tag, {'$error', {session_gap, Last}}, Core);
        {superseded, Last} ->
            reply_to_caller(Index, Tag, {'$error', {session_superseded, Last}}, Core)
    end.

%% With the planted bug `unsafe_no_session_order', a value is applied when a
%% value of the client with a lower sequence number is not yet applied.
session_status(Session, #core{sessions = Sessions, session_order = InOrder}) ->
    case peace_core_sessions:status(Session, Sessions) of
        {gap, _Last} when not InOrder ->
            next;
        Status ->
            Status
    end.

apply_next_session_value(Index, Tag, Session, Value, Core0) ->
    {Core, Reply, Effects} = apply_to_machine(Index, Value, Core0),
    #core{sessions = Sessions, session_window = Window, max_sessions = Max} = Core,
    Recorded = peace_core_sessions:record(Session, Reply, Index, Window, Sessions),
    Kept = peace_core_sessions:evict_oldest(Recorded, Max),
    reply_applied(Index, Tag, Reply, Effects, Core#core{sessions = Kept}).

%% Replies to the caller that is waiting on `Index', if there is one.
%%
%% The third clause of the `case': the value of another leader was decided
%% at this index. The proposal of this leader was tied to this index, so the
%% proposal will never be decided.
reply_to_caller(Index, Tag, Reply, Core = #core{pending = Pending}) ->
    case maps:take(Index, Pending) of
        {{_Proposed, _From, silent}, Rest} ->
            {Core#core{pending = Rest}, []};
        {{Proposed, From, Kind}, Rest} when Proposed =:= Tag ->
            {Core#core{pending = Rest}, [{reply, From, answer(Kind, Reply, Core)}]};
        {{_Other, From, _Kind}, Rest} ->
            {Core#core{pending = Rest}, [{reply, From, {error, leadership_lost}}]};
        error ->
            {Core, []}
    end.

answer(value, {'$error', Reason}, _Core) ->
    {error, Reason};
answer(value, Reply, #core{id = Id}) ->
    {ok, Reply, peace_core_config:address(Id)};
answer({query, Query}, _Reply, Core) ->
    run_query(Query, Core).

%% @doc Runs a query on the machine state. Returns the reply to the caller.
-spec run_query(fun((peace_machine:state()) -> term()), peace_core:core()) -> term().
run_query(Query, #core{id = Id, machine_state = MachineState}) ->
    try
        {ok, Query(MachineState), peace_core_config:address(Id)}
    catch
        Class:Reason ->
            {error, {query_failed, Class, Reason}}
    end.

%% @doc Returns the effects of the machine as an effect of `peace_core'.
-spec machine_effects(peace_machine:effects()) -> [peace_core:effect()].
machine_effects([]) ->
    [];
machine_effects(Effects) ->
    [{machine, Effects}].
