%% @doc The configurations that a server knows.
%%
%% A configuration is the members and their quorums. This method for
%% changing membership is not in the thesis. The joint configuration comes
%% from Raft. Revision B of the thesis (section 4.2) allows quorums to
%% differ between epochs. Revision B requires a phase-one quorum of an epoch
%% to intersect the phase-two quorums of every earlier epoch. The thesis
%% does not say how a proposer learns what the quorums of the earlier epochs
%% were. In peace, the proposer learns them from the log.
%%
%% The members and their quorums are decided in the log, as in
%% `formal/Reconfig.tla'. The servers move from one configuration to another
%% configuration through a joint configuration. See "Membership" in
%% `peace_core'. While the joint configuration `joint(Old, New)' is in
%% force, a quorum is a quorum of `Old' together with a quorum of `New'.
%%
%% A server knows two kinds of configuration:
%%
%% <ul>
%% <li>the configuration that the server has applied. This is the
%%   configuration as of the commit index of the server;</li>
%% <li>the configuration entries in the log of the server above the commit
%%   index.</li>
%% </ul>
%%
%% The configuration in force at a server is the latest configuration entry
%% in the log of that server, whether that entry is decided or not. If the
%% log holds no configuration entry, the configuration in force is the
%% configuration that the server has applied. A leader counts
%% acknowledgements against the configuration in force and sends messages to
%% the members of the configuration in force.
%%
%% A candidate needs more than the configuration in force. A candidate needs
%% a phase-one quorum of every configuration that may have been in force for
%% the indexes that the candidate asks about. Those configurations are:
%%
%% <ul>
%% <li>the configuration that the candidate has applied;</li>
%% <li>every configuration in the log of the candidate;</li>
%% <li>every configuration in a configuration entry that a promise
%%   reports.</li>
%% </ul>
%%
%% `candidate_configs/2' returns those configurations. This function is
%% TLA+ `Bar'.
%%
%% A member is identified by `{Name, Node, Incarnation}'. `{Name, Node}' is
%% the address of the server. See "Member identity" in `peace_core'. This
%% module treats a member as an opaque term, except in `address/1'.
-module(peace_core_config).

-export([
    new/3,
    none/0,
    address/1,
    applied/1,
    applied_at/1,
    has_applied/1,
    has_logged/1,
    settled/1,
    in_force/1,
    members/1,
    is_phase_one_quorum/2,
    is_phase_two_quorum/2,
    has_phase_one_quorum_without/2,
    smallest_phase_two_set/3,
    candidate_configs/2,
    members_of_each/1,
    is_phase_one_quorum_of_each/2,
    entries_written/2,
    apply_entry/3,
    install/3,
    form/2
]).

-export_type([configs/0, config/0, simple/0]).

%% The members and the specification of their quorums.
-type simple() :: {[peace:member()], peace_quorum:spec()}.

-type config() :: {final, simple()} | {joint, Old :: simple(), New :: simple()}.

%% The configuration of a server that has no configuration. See "Member
%% identity" in `peace_core'.
-define(NO_CONFIG, {final, {[], majority}}).

%% With more peers than this number, `smallest_phase_two_set/3' does not try
%% every set of peers.
-define(MAX_PEERS_TO_ENUMERATE, 12).

-record(configs, {
    %% The configuration as of the commit index.
    applied :: config(),
    %% The index of the entry or of the snapshot from which the server has
    %% `applied'.
    applied_at :: non_neg_integer(),
    %% The configuration entries in the log above the commit index, keyed by
    %% index.
    logged = #{} :: #{peace:index() => config()}
}).

-opaque configs() :: #configs{}.

%% @doc Returns the configurations of a server that has the configuration
%% `Applied' as of `Index' and whose log above `Index' is `Log'.
-spec new(non_neg_integer(), config(), #{peace:index() => peace_core:entry()}) -> configs().
new(Index, Applied, Log) ->
    Logged = maps:filtermap(fun config_of_entry/2, Log),
    #configs{applied = Applied, applied_at = Index, logged = Logged}.

config_of_entry(_Index, {_Epoch, {'$cfg', _Tag, Config}}) ->
    {true, Config};
config_of_entry(_Index, _Entry) ->
    false.

%% @doc The configuration of a server that has no configuration.
-spec none() -> config().
none() ->
    ?NO_CONFIG.

%% @doc Returns the address of a member. The address is the name and the
%% node, without the incarnation.
-spec address(peace:member() | undefined) -> peace:server_id() | undefined.
address({Name, Node, _Incarnation}) ->
    {Name, Node};
address(Other) ->
    Other.

%% @doc The configuration as of the commit index.
-spec applied(configs()) -> config().
applied(#configs{applied = Applied}) ->
    Applied.

%% @doc The configuration as of the commit index, with the index of the
%% entry or of the snapshot from which the server has it.
-spec applied_at(configs()) -> {non_neg_integer(), config()}.
applied_at(#configs{applied = Applied, applied_at = Index}) ->
    {Index, Applied}.

%% @doc Returns whether the server has applied a configuration.
-spec has_applied(configs()) -> boolean().
has_applied(#configs{applied = Applied}) ->
    Applied =/= ?NO_CONFIG.

%% @doc Returns whether the log holds a configuration entry above the commit
%% index.
-spec has_logged(configs()) -> boolean().
has_logged(#configs{logged = Logged}) ->
    map_size(Logged) > 0.

%% @doc Returns the applied configuration if the log holds no configuration
%% entry above the commit index. Returns `changing' otherwise.
-spec settled(configs()) -> {settled, config()} | changing.
settled(#configs{applied = Applied, logged = Logged}) when map_size(Logged) =:= 0 ->
    {settled, Applied};
settled(_Configs) ->
    changing.

%% @doc Returns the configuration in force. This is the latest configuration
%% entry above the commit index. If there is no such entry, it is the
%% configuration that has been applied.
-spec in_force(configs()) -> config().
in_force(#configs{applied = Applied, logged = Logged}) when map_size(Logged) =:= 0 ->
    Applied;
in_force(#configs{logged = Logged}) ->
    maps:get(lists:max(maps:keys(Logged)), Logged).

%% @doc Returns every member of the configuration in force. During a
%% configuration change, this is every member of both configurations.
-spec members(configs()) -> [peace:member()].
members(Configs) ->
    members_of_each(parts(in_force(Configs))).

%% @doc Returns whether `Set' is a phase-one quorum of the configuration in
%% force. During a configuration change, the set must contain a quorum of
%% each configuration.
-spec is_phase_one_quorum([peace:member()], configs()) -> boolean().
is_phase_one_quorum(Set, Configs) ->
    is_phase_one_quorum_of_each(Set, parts(in_force(Configs))).

%% @doc Returns whether `Set' is a phase-two quorum of the configuration in
%% force. During a configuration change, the set must contain a quorum of
%% each configuration.
-spec is_phase_two_quorum([peace:member()], configs()) -> boolean().
is_phase_two_quorum(Set, Configs) ->
    is_phase_two_quorum_of_each(Set, parts(in_force(Configs))).

is_phase_two_quorum_of_each(_Set, []) ->
    true;
is_phase_two_quorum_of_each(Set, [{Members, Spec} | Rest]) ->
    peace_quorum:is_phase_two_quorum(Spec, Members, Set) andalso
        is_phase_two_quorum_of_each(Set, Rest).

%% @doc Returns whether the members that are not in `Excluded' contain a
%% phase-one quorum of the configuration in force. During a configuration
%% change, the check is made for each configuration, because a candidate may
%% know of only one of the two configurations.
-spec has_phase_one_quorum_without([peace:member()], configs()) -> boolean().
has_phase_one_quorum_without(Excluded, Configs) ->
    has_phase_one_quorum_without_in(Excluded, parts(in_force(Configs))).

has_phase_one_quorum_without_in(_Excluded, []) ->
    false;
has_phase_one_quorum_without_in(Excluded, [{Members, Spec} | Rest]) ->
    peace_quorum:is_phase_one_quorum(Spec, Members, Members -- Excluded) orelse
        has_phase_one_quorum_without_in(Excluded, Rest).

%% @doc Picks the smallest set of peers that forms a phase-two quorum
%% together with the server `Id'. The peers are tried in the order of
%% `Peers'. The function tries every set of each size in turn. A greedy
%% choice is not enough, because a quorum system that is not a count, such
%% as a grid, has quorums that a greedy choice does not find. With more than
%% twelve peers there are too many sets to try. In that case any quorum is
%% accepted: the function starts with all peers and removes peers one at a
%% time for as long as the remaining peers still form a quorum.
-spec smallest_phase_two_set(peace:member(), [peace:member()], configs()) -> [peace:member()].
smallest_phase_two_set(Id, Peers, Configs) when length(Peers) =< ?MAX_PEERS_TO_ENUMERATE ->
    smallest_set_of_size(0, Peers, Id, Configs);
smallest_phase_two_set(Id, Peers, Configs) ->
    remove_spare_peers(lists:reverse(Peers), Peers, Id, Configs).

%% If no set of peers forms a quorum, the result is all peers. The index
%% stays undecided whichever peers are picked.
smallest_set_of_size(Size, Peers, _Id, _Configs) when Size > length(Peers) ->
    Peers;
smallest_set_of_size(Size, Peers, Id, Configs) ->
    case choose_set(Size, Peers, [], Id, Configs) of
        {ok, Set} ->
            Set;
        none ->
            smallest_set_of_size(Size + 1, Peers, Id, Configs)
    end.

choose_set(0, _Peers, Chosen, Id, Configs) ->
    case is_phase_two_quorum([Id | Chosen], Configs) of
        true ->
            {ok, Chosen};
        false ->
            none
    end;
choose_set(_Size, [], _Chosen, _Id, _Configs) ->
    none;
choose_set(Size, [Peer | Rest], Chosen, Id, Configs) ->
    case choose_set(Size - 1, Rest, [Peer | Chosen], Id, Configs) of
        {ok, Set} ->
            {ok, Set};
        none ->
            choose_set(Size, Rest, Chosen, Id, Configs)
    end.

remove_spare_peers([], Kept, _Id, _Configs) ->
    Kept;
remove_spare_peers([Peer | Rest], Kept, Id, Configs) ->
    case is_phase_two_quorum([Id | Kept -- [Peer]], Configs) of
        true ->
            remove_spare_peers(Rest, Kept -- [Peer], Id, Configs);
        false ->
            remove_spare_peers(Rest, Kept, Id, Configs)
    end.

%% @doc TLA+ `Bar'. Returns every configuration that may have been in force
%% for the indexes that a candidate asks about:
%%
%% <ul>
%% <li>the configuration that the server has applied;</li>
%% <li>every configuration in the log of the server;</li>
%% <li>every configuration in `Reported'. These are the configurations that
%%   the promises report.</li>
%% </ul>
%%
%% A joint configuration is returned as its two parts.
-spec candidate_configs([config()], configs()) -> [simple()].
candidate_configs(Reported, #configs{applied = Applied, logged = Logged}) ->
    lists:usort(parts_of_each([Applied | maps:values(Logged)] ++ Reported, [])).

parts_of_each([], Parts) ->
    Parts;
parts_of_each([Config | Rest], Parts) ->
    parts_of_each(Rest, parts(Config) ++ Parts).

parts({final, Simple}) ->
    [Simple];
parts({joint, Old, New}) ->
    [Old, New].

%% @doc Returns every member of the given configurations, without
%% duplicates.
-spec members_of_each([simple()]) -> [peace:member()].
members_of_each(Simples) ->
    lists:usort(lists:append([Members || {Members, _Spec} <- Simples])).

%% @doc Returns whether `Set' contains a phase-one quorum of each of the
%% given configurations.
-spec is_phase_one_quorum_of_each([peace:member()], [simple()]) -> boolean().
is_phase_one_quorum_of_each(_Set, []) ->
    true;
is_phase_one_quorum_of_each(Set, [{Members, Spec} | Rest]) ->
    peace_quorum:is_phase_one_quorum(Spec, Members, Set) andalso
        is_phase_one_quorum_of_each(Set, Rest).

%% @doc The entries were written to the log of the server. A configuration
%% entry becomes a configuration in the log. Any other entry replaces the
%% configuration entry that the log held at the same index.
-spec entries_written([{peace:index(), peace_core:entry()}], configs()) -> configs().
entries_written(Entries, Configs = #configs{logged = Logged}) ->
    Configs#configs{logged = logged_after_entries(Entries, Logged)}.

logged_after_entries([], Logged) ->
    Logged;
logged_after_entries([{Index, {_Epoch, {'$cfg', _Tag, Config}}} | Rest], Logged) ->
    logged_after_entries(Rest, Logged#{Index => Config});
logged_after_entries([{Index, _Entry} | Rest], Logged) ->
    logged_after_entries(Rest, maps:remove(Index, Logged)).

%% @doc The server applied the configuration entry at `Index'. The entry is
%% no longer a configuration entry above the commit index.
-spec apply_entry(peace:index(), config(), configs()) -> configs().
apply_entry(Index, Config, Configs = #configs{logged = Logged}) ->
    Configs#configs{applied = Config, applied_at = Index, logged = maps:remove(Index, Logged)}.

%% @doc The server installed a snapshot as of `Index' that holds the
%% configuration `Config'.
-spec install(peace:index(), config(), configs()) -> configs().
install(Index, Config, Configs = #configs{logged = Logged}) ->
    Above = maps:filter(fun(LoggedIndex, _Config) -> LoggedIndex > Index end, Logged),
    Configs#configs{applied = Config, applied_at = Index, logged = Above}.

%% @doc The server stored `Simple' as the configuration that formed the
%% cluster.
-spec form(simple(), configs()) -> configs().
form(Simple, Configs) ->
    Configs#configs{applied = {final, Simple}}.
