%% @doc The membership of a server: the formation of a cluster and the
%% changes of the configuration.
%%
%% `peace_core' gives this module the events and the messages that change
%% the configuration of a server. This module is a part of `peace_core': it
%% reads and updates the state of the server, and it proposes configuration
%% entries with `peace_core:propose/4'. See "Membership" and "Member
%% identity" in `peace_core' for the protocol. `peace_core_config' holds the
%% configurations that a server knows.
%%
%% This module handles:
%%
%% <ul>
%% <li>the formation of a cluster: the event `form', and the messages
%%   `config_request' and `config' of a founder without a
%%   configuration;</li>
%% <li>a request for a new configuration: the event `reconfigure'. The
%%   request names the members and their quorum system;</li>
%% <li>a request to replace members: the event `replace', and the messages
%%   `replace_request' and `challenge_ok'. Each new server replaces the
%%   member that has the same address and another incarnation. The new
%%   server takes the position of the member in the quorum system: its
%%   place in the rows of a grid, and whatever a custom quorum module
%%   returns from the optional callback `replace_member/3';</li>
%% <li>the steps that a leader takes after each event to finish a change
%%   that is in progress.</li>
%% </ul>
-module(peace_core_membership).

-include("peace_core.hrl").
-include("peace_msg.hrl").

-export([
    first_snapshot/3,
    form/4,
    rejoin/1,
    founding_config/3,
    ask_for_config/3,
    config_request/2,
    reconfigure/3,
    finish_membership_change/2,
    replace/3,
    replace_request/2,
    challenge_ok/3,
    replace_verified/1
]).

-type simple() :: peace_core_config:simple().
-type core() :: peace_core:core().
-type effects() :: [peace_core:effect()].

%% @doc The snapshot of a server that has stored no snapshot. A cluster that
%% was formed with a machine state has that state as of index 1. See
%% "Formation with a machine state".
-spec first_snapshot(peace_machine:machine(), map(), boolean()) ->
    {peace:index(), peace_core:snapshot()}.
first_snapshot(Machine, Meta, BaseIndex) ->
    case Meta of
        #{machine_state := Formed} ->
            {base_index(BaseIndex), {Formed, #{}, initial_config(Meta)}};
        _ ->
            {0, {peace_machine:init(Machine), #{}, initial_config(Meta)}}
    end.

initial_config(#{initial := Simple}) ->
    {final, Simple};
initial_config(_Meta) ->
    peace_core_config:none().

%% @doc The event `form'. Stores the configuration that forms the cluster.
%% See "Member identity". `Base' is `{ok, MachineState}' when the cluster is formed with a machine
%% state. See "Formation with a machine state".
-spec form(term(), simple(), none | {ok, peace_machine:state()}, core()) -> {core(), effects()}.
form(From, _Asked, _Base, Core = #core{passive = true}) ->
    {Core, [{reply, From, {error, passive}}]};
form(From, Asked = {Members, Spec}, Base, Core) ->
    case formation({lists:usort(Members), Spec}, Base, Core) of
        same ->
            {Core, [{reply, From, ok}]};
        other ->
            {Core, [{reply, From, {error, already_formed}}]};
        none ->
            form_cluster(From, Asked, Base, Core)
    end.

%% Returns whether this server holds the same formation, another formation,
%% or no formation. A server that learned a configuration from the log of a
%% cluster holds another formation.
formation(New, Base, #core{meta = Meta = #{initial := Initial}}) ->
    case Initial =:= New andalso is_same_machine_state(Base, Meta) of
        true ->
            same;
        false ->
            other
    end;
formation(_New, _Base, Core = #core{commit_index = Commit}) ->
    case lacks_config(Core) andalso Commit =:= 0 of
        true ->
            none;
        false ->
            other
    end.

is_same_machine_state(none, Meta) ->
    not is_map_key(machine_state, Meta);
is_same_machine_state({ok, MachineState}, Meta) ->
    maps:find(machine_state, Meta) =:= {ok, MachineState}.

form_cluster(From, Asked = {Members, Spec}, Base, Core = #core{id = Id}) ->
    Valid = validate_formation(Spec, Members, Core),
    case lists:member(Id, Members) of
        true ->
            form_valid_cluster(Valid, From, Asked, Base, Core);
        false ->
            {Core, [{reply, From, {error, {not_named, Id}}}]}
    end.

validate_formation(Spec, Members, #core{quorum_check = true}) ->
    peace_quorum:validate(Spec, Members);
validate_formation(_Spec, _Members, _Core) ->
    ok.

form_valid_cluster({error, Reason}, From, _Asked, _Base, Core) ->
    {Core, [{reply, From, {error, {invalid_quorum, Reason}}}]};
form_valid_cluster(ok, From, {Members, Spec}, Base, Core) ->
    Founder = founder({lists:usort(Members), Spec}, Base, Core),
    Persist = {persist, #{meta => Founder#core.meta}},
    {Founder, [Persist, {reply, From, ok}, {timer, election, reset}]}.

%% The machine state is stored in `meta', in the same write as the
%% configuration. `init/3' reads it as the state as of index 1.
founder(New, none, Core = #core{meta = Meta, configs = Configs}) ->
    Core#core{meta = Meta#{initial => New}, configs = peace_core_config:form(New, Configs)};
founder(New, {ok, MachineState}, Core = #core{meta = Meta, configs = Configs}) ->
    Index = base_index(Core#core.base_index),
    Core#core{
        meta = Meta#{initial => New, machine_state => MachineState},
        configs = peace_core_config:form(New, Configs),
        machine_state = MachineState,
        commit_index = Index,
        snapshot_index = Index,
        last_index = Index
    }.

%% The index of a machine state that forms a cluster. See "Formation with a
%% machine state". The index is 0 only with the planted bug
%% `unsafe_no_base_index'.
base_index(true) ->
    1;
base_index(false) ->
    0.

%% @doc Returns the requests that a server sends on an election timeout to
%% be made a member. A server that has no configuration and that was started
%% with `rejoin' asks to replace the member that has its address. See "Member identity".
-spec rejoin(core()) -> effects().
rejoin(Core = #core{rejoin = Rejoin, commit_index = 0}) when Rejoin =/= [] ->
    case peace_core:members(Core) of
        [] ->
            [{send, {any, Address}, replace_request} || Address <- Rejoin];
        _ ->
            []
    end;
rejoin(_Core) ->
    [].

%% @doc The message `config'. See "A founder without a configuration".
-spec founding_config(peace:index(), peace_core:config(), core()) -> {core(), effects()}.
founding_config(Index, {final, New = {Members, _Spec}}, Core) when
    Core#core.commit_index >= Index
->
    #core{id = Id, meta = Meta, configs = Configs} = Core,
    case lacks_config(Core) andalso lists:member(Id, Members) of
        true ->
            Formed = Meta#{initial => New},
            Founder = Core#core{meta = Formed, configs = peace_core_config:form(New, Configs)},
            {Founder, [{persist, #{meta => Formed}}, {timer, election, reset}]};
        false ->
            {Core, []}
    end;
founding_config(_Index, _Config, Core) ->
    {Core, []}.

%% @doc Returns the request for the configuration that formed the cluster.
%% See "A founder without a configuration".
-spec ask_for_config(peace:member(), peace:index(), core()) -> effects().
ask_for_config(Leader, LeaderCommit, Core = #core{config_request = true}) when
    Core#core.commit_index >= LeaderCommit
->
    case lacks_config(Core) of
        true ->
            [{send, Leader, config_request}];
        false ->
            []
    end;
ask_for_config(_Leader, _LeaderCommit, _Core) ->
    [].

%% @doc The message `config_request'. See "A founder without a
%% configuration".
-spec config_request(peace:member(), core()) -> {core(), effects()}.
config_request(Peer, Core = #core{role = leader, commit_index = Commit, configs = Configs}) ->
    case lists:member(Peer, peace_core:members(Core)) of
        true ->
            Config = #config{index = Commit, config = peace_core_config:applied(Configs)},
            {Core, [{send, Peer, Config}]};
        false ->
            {Core, []}
    end;
config_request(_Peer, Core) ->
    {Core, []}.

%% Whether this server holds no configuration: it has applied none, it has
%% stored none, and its log has no configuration change.
lacks_config(#core{configs = Configs, meta = Meta}) ->
    not peace_core_config:has_applied(Configs) andalso
        not peace_core_config:has_logged(Configs) andalso
        not is_map_key(initial, Meta).

%% @doc The event `reconfigure'. A leader proposes the configuration that
%% the request asks for.
-spec reconfigure(term(), simple(), core()) -> {core(), effects()}.
reconfigure(From, _Asked, Core = #core{role = Role, leader = Leader}) when Role =/= leader ->
    {Core, [{reply, From, {error, {not_leader, peace_core_config:address(Leader)}}}]};
reconfigure(From, Asked, Core = #core{configs = Configs}) ->
    {New, Valid} = requested(Asked, peace_core:members(Core)),
    reconfigure_to(New, Valid, peace_core_config:settled(Configs), From, Core).

%% Returns the configuration that a request for a new configuration
%% asks for, and whether the request is valid. `Members' holds the members
%% of the configuration in force.
%%
%% A member is given as a member, or as the address of a member of the
%% configuration in force. The address stands for that member. An address
%% that is left names no member, and the request is not valid. A server that
%% is added is given with its incarnation.
-spec requested(simple(), [peace:member()]) -> {simple(), ok | {error, term()}}.
requested({Given, GivenSpec}, Members) ->
    Resolved = lists:map(fun(Server) -> member_at(Server, Members) end, Given),
    Spec = spec_with_members(GivenSpec, Members),
    {{lists:usort(Resolved), Spec}, validate(Spec, Resolved)}.

spec_with_members({grid, Rows}, Members) when is_list(Rows) ->
    {grid, [members_at(Row, Members) || Row <- Rows, is_list(Row)]};
spec_with_members(Spec, _Members) ->
    Spec.

members_at(Servers, Members) ->
    lists:map(fun(Server) -> member_at(Server, Members) end, Servers).

member_at(Server, Members) ->
    case [Member || Member <- Members, is_address_of(Server, Member)] of
        [Member] ->
            Member;
        _ ->
            Server
    end.

is_address_of(Server, Member) ->
    Member =/= Server andalso peace_core_config:address(Member) =:= Server.

validate(Spec, Resolved) ->
    case [Server || Server = {Name, Node} <- Resolved, is_atom(Name), is_atom(Node)] of
        [] ->
            peace_quorum:validate(Spec, Resolved);
        [Unknown | _] ->
            {error, {unknown_member, Unknown}}
    end.

%% The second clause is TLA+ MayIntroduce, `joint'. The caller that asked
%% for the change is answered when the final entry is applied.
reconfigure_to(New, _Valid, {settled, {final, Applied}}, From, Core) when New =:= Applied ->
    {Core, [{reply, From, {ok, ok, peace_core_config:address(Core#core.id)}}]};
reconfigure_to(New, ok, {settled, {final, Old}}, From, Core0 = #core{use_joint = true}) ->
    {Core, Effects} = peace_core:propose(undefined, silent, {cfg, {joint, Old, New}}, Core0),
    {Core#core{change_caller = From}, Effects};
reconfigure_to(New, ok, {settled, {final, _Old}}, From, Core) ->
    peace_core:propose(From, value, {cfg, {final, New}}, Core);
reconfigure_to(_New, {error, Reason = {unknown_member, _}}, {settled, {final, _Old}}, From, Core) ->
    {Core, [{reply, From, {error, Reason}}]};
reconfigure_to(_New, {error, Reason}, _Settled, From, Core) ->
    {Core, [{reply, From, {error, {invalid_quorum, Reason}}}]};
reconfigure_to(_New, ok, _Settled, From, Core) ->
    {Core, [{reply, From, {error, reconfiguration_in_progress}}]}.

%% @doc The actions that a leader must take for the configuration.
%% `peace_core' calls this function after every event. `Before' is the
%% configuration that the leader had applied before the event, with its
%% index.
-spec finish_membership_change({non_neg_integer(), peace_core:config()}, core()) ->
    {core(), effects()}.
finish_membership_change(Before, Core = #core{role = leader, configs = Configs}) ->
    case peace_core_config:settled(Configs) of
        {settled, {joint, _Old, New}} ->
            propose_final(New, Core);
        {settled, {final, {Members, _Spec}}} ->
            IsNew = peace_core_config:applied_at(Configs) =/= Before,
            announce_or_step_down(IsNew, lists:member(Core#core.id, Members), Core);
        changing ->
            {Core, []}
    end;
finish_membership_change(_Before, Core) ->
    {Core, []}.

%% TLA+ MayIntroduce, `final'. The joint entry is decided and no
%% configuration entry has followed it. Whichever server is the leader when
%% this is the case proposes the final entry.
propose_final(New, Core0 = #core{change_caller = Caller}) ->
    {Core, Effects} = peace_core:propose(Caller, kind_of_final(Caller), {cfg, {final, New}}, Core0),
    {Core#core{change_caller = undefined}, Effects}.

kind_of_final(undefined) ->
    silent;
kind_of_final(_Caller) ->
    value.

%% The leader sends its commit index to every peer when it applies a final
%% configuration. The peers then apply the final entry without waiting for
%% the next heartbeat. Until one of the members knows that the change is
%% decided, the members cannot elect a leader without the servers that they
%% replaced. `peace:change_members/4' also waits until a quorum has stored
%% the configuration. The message has no entries. A peer that lacks the
%% final entry asks for it.
%%
%% A leader that is not a member has completed its own removal. A server
%% that is still a member becomes the leader after this. The members are
%% first told that the change is decided.
announce_or_step_down(_IsNew, false, Core0) ->
    {Core, Follow} = peace_core:follow(Core0, undefined),
    {Core, peace_core:broadcast(Core0, []) ++ Follow};
announce_or_step_down(true, true, Core) ->
    {Core, peace_core:broadcast(Core, peace_core:members(Core))};
announce_or_step_down(false, true, Core) ->
    {Core, []}.

%% @doc The event `replace'. Replaces members. Each server in `News' takes the place of the member
%% that has the same address and another incarnation. See "Member identity".
-spec replace(term(), [peace:member()], core()) -> {core(), effects()}.
replace(From, _News, Core = #core{role = Role, leader = Leader}) when Role =/= leader ->
    {Core, [{reply, From, {error, {not_leader, peace_core_config:address(Leader)}}}]};
replace(From, News, Core = #core{configs = Configs}) ->
    case peace_core_config:settled(Configs) of
        {settled, {final, Old}} ->
            replace_in(Old, From, News, Core);
        _ ->
            {Core, [{reply, From, {error, reconfiguration_in_progress}}]}
    end.

replace_in(Old, From, News, Core = #core{id = Id}) ->
    case replacement(News, Old) of
        {ok, New} ->
            reconfigure(From, New, Core);
        unchanged ->
            {Core, [{reply, From, {ok, ok, peace_core_config:address(Id)}}]};
        {error, {not_a_member, Unknown}} ->
            {Core, [{reply, From, {error, {not_a_member, peace_core_config:address(Unknown)}}}]}
    end.

%% Returns the configuration in which each server of `News' has
%% replaced the member of `Old' that has the same address. Returns
%% `unchanged' if no server of `News' replaces a member. Returns an error if
%% a server of `News' is not a member and replaces no member.
-spec replacement([peace:member()], simple()) ->
    {ok, simple()} | unchanged | {error, {not_a_member, peace:member()}}.
replacement(News, Old = {Members, _Spec}) ->
    case [New || New <- News, not lists:member(New, Members), not is_replacement(New, Members)] of
        [Unknown | _] ->
            {error, {not_a_member, Unknown}};
        [] ->
            replace_pairs(pairs(lists:usort(News), Members, []), Old)
    end.

%% Returns `{Old, New}' for each new server and each member that the new
%% server replaces, in the order of the new servers.
pairs([], _Members, Pairs) ->
    lists:reverse(Pairs);
pairs([New | Rest], Members, Pairs) ->
    case lists:member(New, Members) of
        true ->
            pairs(Rest, Members, Pairs);
        false ->
            Replaced = [{Old, New} || Old <- Members, replaces(New, Old)],
            pairs(Rest, Members, lists:reverse(Replaced) ++ Pairs)
    end.

replace_pairs([], _Old) ->
    unchanged;
replace_pairs(Pairs, {Members, Spec}) ->
    {ok, {successors(Members, Pairs), spec_with_successors(Spec, Pairs)}}.

%% Gives each new server the position of the member that it replaces.
spec_with_successors({grid, Rows}, Pairs) ->
    {grid, [successors(Row, Pairs) || Row <- Rows]};
spec_with_successors({module, Mod, Arg}, Pairs) ->
    case erlang:function_exported(Mod, replace_member, 3) of
        true ->
            {module, Mod, module_arg_with_successors(Pairs, Mod, Arg)};
        false ->
            {module, Mod, Arg}
    end;
spec_with_successors(Spec, _Pairs) ->
    Spec.

module_arg_with_successors([], _Mod, Arg) ->
    Arg;
module_arg_with_successors([{Old, New} | Rest], Mod, Arg) ->
    module_arg_with_successors(Rest, Mod, Mod:replace_member(Arg, Old, New)).

successors(Members, Pairs) ->
    [successor(Member, Pairs) || Member <- Members].

successor(Member, []) ->
    Member;
successor(Member, [{Old, New} | _Rest]) when Old =:= Member ->
    New;
successor(Member, [_Pair | Rest]) ->
    successor(Member, Rest).

%% @doc The message `replace_request'. A server asks to replace the member that has its
%% address. The leader sends a challenge to the incarnation that asked. See "Member identity".
-spec replace_request(peace:member(), core()) -> {core(), effects()}.
replace_request(Peer, Core = #core{role = leader}) ->
    case is_replacement(Peer, peace_core:members(Core)) of
        true ->
            challenge(Peer, Core);
        false ->
            {Core, []}
    end;
replace_request(_Peer, Core) ->
    {Core, []}.

%% The second clause: the server asked again, so the challenge or its answer
%% was probably lost.
challenge(Peer, Core = #core{use_challenge = false, verified = Verified}) ->
    {Core#core{verified = Verified#{peace_core_config:address(Peer) => Peer}}, []};
challenge(Peer, Core = #core{challenges = Challenges}) when is_map_key(Peer, Challenges) ->
    {Core, [{send, Peer, #challenge{nonce = maps:get(Peer, Challenges)}}]};
challenge(Peer, Core = #core{epoch = Epoch, challenge_count = Count, challenges = Challenges}) ->
    Nonce = {Epoch, Count + 1},
    Challenged = Core#core{challenge_count = Count + 1, challenges = Challenges#{Peer => Nonce}},
    {Challenged, [{send, Peer, #challenge{nonce = Nonce}}]}.

%% @doc The message `challenge_ok'. The server that asked to replace a
%% member answered the challenge of this leader.
-spec challenge_ok(peace_core:nonce(), peace:member(), core()) ->
    {core(), effects()}.
challenge_ok(Nonce, Peer, Core = #core{role = leader}) ->
    #core{challenges = Challenges, verified = Verified} = Core,
    case maps:find(Peer, Challenges) of
        {ok, Sent} when Sent =:= Nonce ->
            Answered = Core#core{
                challenges = maps:remove(Peer, Challenges),
                verified = Verified#{peace_core_config:address(Peer) => Peer}
            },
            {Answered, []};
        _ ->
            {Core, []}
    end;
challenge_ok(_Nonce, _Peer, Core) ->
    {Core, []}.

%% @doc Replaces the members whose replacements have answered a challenge.
%% A server whose address no longer names a member is left out, so that it
%% does not stop the replacement of the other servers.
-spec replace_verified(core()) -> {core(), effects()}.
replace_verified(Core = #core{role = leader, verified = Verified, configs = Configs}) when
    map_size(Verified) > 0
->
    case peace_core_config:settled(Configs) of
        {settled, {final, _Simple}} ->
            Members = peace_core:members(Core),
            News = [New || New <- maps:values(Verified), is_replacement(New, Members)],
            replace(undefined, News, Core#core{verified = #{}});
        _ ->
            {Core, []}
    end;
replace_verified(Core) ->
    {Core, []}.

%% Returns whether `New' has the address of a member and is not that
%% member.
-spec is_replacement(peace:member(), [peace:member()]) -> boolean().
is_replacement(New, Members) ->
    replaces_any(New, Members) andalso not lists:member(New, Members).

replaces_any(_New, []) ->
    false;
replaces_any(New, [Old | Rest]) ->
    replaces(New, Old) orelse replaces_any(New, Rest).

replaces(New, Old) ->
    Address = peace_core_config:address(New),
    New =/= Old andalso Address =:= peace_core_config:address(Old) andalso Address =/= New.
