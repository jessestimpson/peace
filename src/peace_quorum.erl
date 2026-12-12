%% @doc Quorum systems for Flexible Paxos.
%%
%% Paxos requires any two quorums to intersect. Howard's thesis
%% (UCAM-CL-TR-935, in `docs/', chapter 4, "Quorum intersection revised")
%% shows that the safety proof uses only one intersection. That intersection
%% is between:
%%
%% <ul>
%% <li>the quorum that promised to a new leader (phase one), and</li>
%% <li>the quorums from which earlier leaders received acceptances (phase
%%   two).</li>
%% </ul>
%%
%% Revision A of the thesis (section 4.1, equation 4.4) was published as
%% Flexible Paxos. Revision A keeps exactly that requirement: every phase-one
%% quorum intersects every phase-two quorum.
%%
%% Two phase-two quorums may be disjoint. Two phase-one quorums may also be
%% disjoint. A cluster can therefore make the quorums of one phase smaller by
%% making the quorums of the other phase larger. Multi-Paxos runs phase two
%% for every value and runs phase one only when the leader changes (section
%% 4.3.3). Small phase-two quorums therefore make normal operation faster and
%% more tolerant of slow members. The cost of small phase-two quorums falls
%% on elections.
%%
%% The built-in quorum systems are:
%%
%% <ul>
%% <li>`majority' - classic Paxos. Both phases need more than half of the
%%   members.</li>
%% <li>`{counting, Q1, Q2}' - phase one needs any `Q1' members and phase two
%%   needs any `Q2' members, with `Q1 + Q2 > N'. The thesis names some of
%%   these combinations (sections 4.3.2 and 4.3.3):
%%   <ul>
%%   <li>`{counting, N div 2 + 1, N div 2}' for even `N' - the even nodes
%%     optimisation. Each value needs one fewer acknowledgement than with a
%%     majority. Nothing else costs more.</li>
%%   <li>`{counting, N, 1}' - Singleton Paxos. The leader commits a value
%%     alone. Electing a leader needs every member.</li>
%%   <li>`{counting, 1, N}' - All aboard Paxos. Any member can become leader
%%     without a promise from another member. Committing a value needs every
%%     member.</li>
%%   </ul></li>
%% <li>`{grid, Rows}' - the members are arranged in rows. Phase two needs
%%   every member of one row. Phase one needs one member from every row.
%%   Replication continues after the loss of every row but one. The running
%%   example in the thesis (section 4.1.3) is a two-by-two grid of this
%%   kind.</li>
%% <li>`{module, Mod, Arg}' - a custom quorum system. `Mod' implements this
%%   behaviour.</li>
%% </ul>
%%
%% The quorum system is chosen when a cluster starts. A running cluster
%% changes its quorum system only through `peace:change_members/3,4'. That
%% function replaces the members and the quorum system by a configuration
%% change that is decided in the log. See "Membership" in `peace_core'. The
%% quorum system does not vary by epoch. The thesis describes two further
%% revisions:
%%
%% <ul>
%% <li>Revision B (section 4.2) lets the quorum system vary by epoch.</li>
%% <li>Revision C (chapter 5) lets a proposer stop collecting promises early,
%%   depending on the content of the promises.</li>
%% </ul>
%%
%% peace implements neither revision B nor revision C. Membership change
%% in peace is related to revision B but does not implement it. See
%% "Membership" in `peace_core'.
%%
%% {@link validate/2} rejects a quorum system that loses data. `peace_server'
%% refuses to start unless `validate/2' passes. For up to 16 members,
%% `validate/2' does not rely on arithmetic. It enumerates every subset of
%% the members and looks for a phase-one quorum whose complement is a
%% phase-two quorum. Such a pair is exactly a phase-one quorum and a
%% phase-two quorum that do not intersect. The enumeration covers custom
%% modules too.
-module(peace_quorum).

-export([
    is_phase_one_quorum/3,
    is_phase_two_quorum/3,
    validate/2
]).

-export_type([spec/0]).

%% A quorum system holds members. `validate/2' also accepts a quorum system
%% over addresses, which `peace:start_cluster/3' checks before the
%% incarnations are known.
-type id() :: peace:member() | peace:server_id().

%% In `{counting, PhaseOneSize, PhaseTwoSize}', `PhaseOneSize' is `Q1' and
%% `PhaseTwoSize' is `Q2' of the module documentation.
-type spec() ::
    majority
    | {counting, PhaseOneSize :: pos_integer(), PhaseTwoSize :: pos_integer()}
    | {grid, Rows :: [[id()]]}
    | {module, module(), Arg :: term()}.

%% The callbacks for a custom quorum system. Both callbacks must be monotone:
%% a superset of a quorum is a quorum. `Set' is always a duplicate-free
%% subset of `Members'.
-callback is_phase_one_quorum(
    Arg :: term(), Members :: [peace:member()], Set :: [peace:member()]
) ->
    boolean().
-callback is_phase_two_quorum(
    Arg :: term(), Members :: [peace:member()], Set :: [peace:member()]
) ->
    boolean().

%% Above this many members, exhaustive validation is too expensive. The
%% built-in quorum systems are then checked by arithmetic instead.
-define(EXHAUSTIVE_MAX, 16).

%% @doc Returns whether promises from the members of `Set' are enough to
%% become leader.
-spec is_phase_one_quorum(spec(), [peace:member()], [peace:member()]) -> boolean().
is_phase_one_quorum(majority, Members, Set) ->
    2 * count_members(Members, Set) > length(Members);
is_phase_one_quorum({counting, PhaseOneSize, _PhaseTwoSize}, Members, Set) ->
    count_members(Members, Set) >= PhaseOneSize;
is_phase_one_quorum({grid, Rows}, _Members, Set) ->
    has_member_of_every_row(Rows, Set);
is_phase_one_quorum({module, Mod, Arg}, Members, Set) ->
    Mod:is_phase_one_quorum(Arg, Members, members_in_set(Members, Set)).

has_member_of_every_row([], _Set) ->
    true;
has_member_of_every_row([Row | Rest], Set) ->
    has_member_of_row(Row, Set) andalso has_member_of_every_row(Rest, Set).

has_member_of_row([], _Set) ->
    false;
has_member_of_row([Member | Rest], Set) ->
    lists:member(Member, Set) orelse has_member_of_row(Rest, Set).

%% @doc Returns whether acceptances from the members of `Set' are enough for
%% a value to be decided.
-spec is_phase_two_quorum(spec(), [peace:member()], [peace:member()]) -> boolean().
is_phase_two_quorum(majority, Members, Set) ->
    2 * count_members(Members, Set) > length(Members);
is_phase_two_quorum({counting, _PhaseOneSize, PhaseTwoSize}, Members, Set) ->
    count_members(Members, Set) >= PhaseTwoSize;
is_phase_two_quorum({grid, Rows}, _Members, Set) ->
    has_every_member_of_one_row(Rows, Set);
is_phase_two_quorum({module, Mod, Arg}, Members, Set) ->
    Mod:is_phase_two_quorum(Arg, Members, members_in_set(Members, Set)).

has_every_member_of_one_row([], _Set) ->
    false;
has_every_member_of_one_row([Row | Rest], Set) ->
    has_every_member_of_row(Row, Set) orelse has_every_member_of_one_row(Rest, Set).

has_every_member_of_row([], _Set) ->
    true;
has_every_member_of_row([Member | Rest], Set) ->
    lists:member(Member, Set) andalso has_every_member_of_row(Rest, Set).

%% @doc Checks that a quorum system is well formed, is safe, and can make
%% progress when every member is up.
-spec validate(spec(), [id()]) -> ok | {error, term()}.
validate(Spec, Members) ->
    case Members =/= [] andalso length(lists:usort(Members)) =:= length(Members) of
        false ->
            {error, {invalid_members, Members}};
        true ->
            validate_spec(Spec, Members)
    end.

validate_spec(Spec, Members) ->
    case check_shape(Spec, Members) of
        ok ->
            check_intersection(Spec, Members);
        {error, Reason} ->
            {error, Reason}
    end.

check_shape(majority, _Members) ->
    ok;
check_shape({counting, PhaseOneSize, PhaseTwoSize}, Members) when
    is_integer(PhaseOneSize), is_integer(PhaseTwoSize)
->
    MemberCount = length(Members),
    case
        PhaseOneSize >= 1 andalso PhaseTwoSize >= 1 andalso
            PhaseOneSize =< MemberCount andalso PhaseTwoSize =< MemberCount
    of
        true ->
            ok;
        false ->
            Spec = {counting, PhaseOneSize, PhaseTwoSize},
            {error, {quorum_size_out_of_range, Spec, MemberCount}}
    end;
check_shape({grid, Rows}, Members) when is_list(Rows) ->
    case rows_partition_members(Rows, Members) of
        true ->
            ok;
        false ->
            {error, {grid_rows_must_partition_members, Rows}}
    end;
check_shape({module, Mod, _Arg}, _Members) when is_atom(Mod) ->
    case is_quorum_module(Mod) of
        true ->
            ok;
        false ->
            {error, {not_a_quorum_module, Mod}}
    end;
check_shape(Spec, _Members) ->
    {error, {unknown_quorum_spec, Spec}}.

rows_partition_members(Rows, Members) ->
    MembersOfRows = lists:append(Rows),
    Rows =/= [] andalso
        lists:all(fun(Row) -> Row =/= [] end, Rows) andalso
        lists:sort(MembersOfRows) =:= lists:sort(Members).

is_quorum_module(Mod) ->
    code:ensure_loaded(Mod) =:= {module, Mod} andalso
        erlang:function_exported(Mod, is_phase_one_quorum, 3) andalso
        erlang:function_exported(Mod, is_phase_two_quorum, 3).

check_intersection(Spec, Members) ->
    case
        is_phase_one_quorum(Spec, Members, Members) andalso
            is_phase_two_quorum(Spec, Members, Members)
    of
        false ->
            {error, {quorum_unreachable, Spec}};
        true ->
            check_no_disjoint_quorums(Spec, Members)
    end.

check_no_disjoint_quorums(Spec, Members) when length(Members) =< ?EXHAUSTIVE_MAX ->
    check_every_subset(Spec, Members);
check_no_disjoint_quorums(Spec, Members) ->
    check_by_arithmetic(Spec, Members).

%% For a monotone quorum system, these two statements are equivalent:
%%   - Some phase-one quorum does not intersect some phase-two quorum.
%%   - Some set is a phase-one quorum and the complement of that set is a
%%     phase-two quorum.
%% This function checks the second statement. The second statement needs
%% 2^N checks for N members. The first statement would need 4^N checks.
%%
%% A subset is a bit mask. Bit `K' of the mask is set when the subset holds
%% member `K' of `Members'.
check_every_subset(Spec, Members) ->
    SubsetCount = 1 bsl length(Members),
    check_subsets_from(0, SubsetCount, Spec, Members).

check_subsets_from(Mask, SubsetCount, _Spec, _Members) when Mask =:= SubsetCount ->
    ok;
check_subsets_from(Mask, SubsetCount, Spec, Members) ->
    {Subset, Complement} = split_by_mask(Members, Mask, [], []),
    case
        is_phase_one_quorum(Spec, Members, Subset) andalso
            is_phase_two_quorum(Spec, Members, Complement)
    of
        true ->
            Disjoint = #{phase_one => Subset, phase_two => Complement},
            {error, {quorums_do_not_intersect, Disjoint}};
        false ->
            check_subsets_from(Mask + 1, SubsetCount, Spec, Members)
    end.

split_by_mask([], _Mask, Subset, Complement) ->
    {lists:reverse(Subset), lists:reverse(Complement)};
split_by_mask([Member | Rest], Mask, Subset, Complement) when Mask band 1 =:= 1 ->
    split_by_mask(Rest, Mask bsr 1, [Member | Subset], Complement);
split_by_mask([Member | Rest], Mask, Subset, Complement) ->
    split_by_mask(Rest, Mask bsr 1, Subset, [Member | Complement]).

check_by_arithmetic(majority, _Members) ->
    ok;
check_by_arithmetic({counting, PhaseOneSize, PhaseTwoSize}, Members) ->
    case PhaseOneSize + PhaseTwoSize > length(Members) of
        true ->
            ok;
        false ->
            {error, {quorums_do_not_intersect, {counting, PhaseOneSize, PhaseTwoSize}}}
    end;
check_by_arithmetic({grid, _Rows}, _Members) ->
    %% A set with one member from every row always intersects any whole row.
    ok;
check_by_arithmetic({module, _Mod, _Arg}, _Members) ->
    %% The cluster is too large to enumerate. The custom module is assumed
    %% to be correct and is not checked.
    ok.

count_members(Members, Set) ->
    length(members_in_set(Members, Set)).

%% Returns the members of `Members' that `Set' holds, without duplicates.
members_in_set(Members, Set) ->
    [Member || Member <- lists:usort(Set), lists:member(Member, Members)].
