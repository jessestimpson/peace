%% @doc The read lease of a server.
%%
%% Read leases are not in the thesis.
%%
%% Read leases are off unless `read_lease_ms' is set. Without read leases, a
%% linearizable read is ordered by deciding a no-op in the log. With read
%% leases, a leader may answer a read from its own state. This is correct
%% because no other server can have become the leader yet. The argument is
%% as follows:
%%
%% <ul>
%% <li>An acceptor that accepts from a leader does not promise any other
%%   epoch and does not campaign for the lease duration after the
%%   accept.</li>
%% <li>A new leader needs promises from a phase-one quorum.</li>
%% <li>Some servers are still bound by a lease to this leader. While the
%%   servers that are not bound contain no phase-one quorum, there is no
%%   other leader, and no value has been decided that this leader does not
%%   know of.</li>
%% </ul>
%%
%% The set of bound servers does not have to be a majority. It does not have
%% to be a phase-two quorum either. For example, with `{counting, 4, 2}'
%% over five servers, the leader and one other server are enough.
%%
%% Every propose message carries the clock reading of the leader, and the
%% accept message returns that reading. The lease is measured as follows:
%%
%% <ul>
%% <li>The leader measures a lease from the time it sent the message.</li>
%% <li>The acceptor measures a lease from the time it received the
%%   message.</li>
%% <li>The leader trusts a lease for one tenth less time than the acceptor
%%   honours it.</li>
%% </ul>
%%
%% That one tenth is the assumption about clocks: the clocks of the servers
%% run within ten per cent of each other. The safety of reads depends on
%% this assumption. Nothing else in `peace_core' depends on it.
%%
%% A restarted acceptor no longer knows which lease it was bound by.
%% Therefore it honours a full lease from the moment it starts. A leader
%% reads from its own state only after every entry that its phase one
%% recovered has been decided again. `peace_core' checks that condition.
%% Read leases are not in the TLA+ model, because the model has no time.
%% The margin is tested in `peace_core_tests' with clocks a tenth apart and
%% with clocks a quarter apart.
%%
%% This module holds both sides of the lease of one server: the time until
%% which the server is bound as an acceptor, and the clock readings that
%% the peers have returned to the server as a leader. Every clock reading is
%% in milliseconds.
-module(peace_core_lease).

-export([new/3, is_bound/2, bind/2, echoed/3, forget_echoes/1, bound_peers/2]).

-export_type([lease/0]).

-record(lease, {
    %% The lease duration. `undefined' when read leases are off.
    duration_ms :: pos_integer() | undefined,
    %% Whether a bound acceptor refuses to promise and to campaign. This
    %% field is false only in a test build with the planted bug
    %% `unsafe_no_lease_fence'.
    fence :: boolean(),
    %% Acceptor: before this time, this server does not promise another
    %% epoch and does not campaign.
    bound_until :: integer(),
    %% Leader: for each peer, the latest clock reading of the leader that
    %% the peer has returned.
    echoes = #{} :: #{peace:member() => integer()}
}).

-opaque lease() :: #lease{}.

%% @doc Returns the lease of a server that starts at the clock reading
%% `Now'. The server no longer knows which lease it granted before it
%% stopped. The longest time that such a lease can have left is one full
%% lease duration.
-spec new(pos_integer() | undefined, boolean(), integer()) -> lease().
new(undefined, Fence, Now) ->
    #lease{duration_ms = undefined, fence = Fence, bound_until = Now};
new(DurationMs, Fence, Now) ->
    #lease{duration_ms = DurationMs, fence = Fence, bound_until = Now + DurationMs}.

%% @doc Returns whether this server is bound by a lease to the leader that
%% it last accepted from.
-spec is_bound(integer(), lease()) -> boolean().
is_bound(_Now, #lease{duration_ms = undefined}) ->
    false;
is_bound(_Now, #lease{fence = false}) ->
    false;
is_bound(Now, #lease{bound_until = BoundUntil}) ->
    Now < BoundUntil.

%% @doc This server accepted a proposal at the clock reading `Now'. The
%% lease runs from `Now', by the clock of this server. `Now' is later than
%% the time that the leader counts from, which is the time the leader sent
%% the message.
-spec bind(integer(), lease()) -> lease().
bind(_Now, Lease = #lease{duration_ms = undefined}) ->
    Lease;
bind(Now, Lease = #lease{duration_ms = DurationMs, bound_until = BoundUntil}) ->
    Lease#lease{bound_until = max(BoundUntil, Now + DurationMs)}.

%% @doc `Peer' returned `Stamp', a clock reading of this leader, in an
%% accept message.
-spec echoed(peace:member(), integer(), lease()) -> lease().
echoed(Peer, Stamp, Lease = #lease{echoes = Echoes}) ->
    Latest = max(Stamp, maps:get(Peer, Echoes, Stamp)),
    Lease#lease{echoes = Echoes#{Peer => Latest}}.

%% @doc Removes the clock readings that the peers returned. A server does
%% this when it becomes the leader and when it stops being the leader.
-spec forget_echoes(lease()) -> lease().
forget_echoes(Lease) ->
    Lease#lease{echoes = #{}}.

%% @doc Returns the peers that this leader trusts to be bound to it at the
%% clock reading `Now'. Returns `off' when read leases are off.
-spec bound_peers(integer(), lease()) -> {ok, [peace:member()]} | off.
bound_peers(_Now, #lease{duration_ms = undefined}) ->
    off;
bound_peers(Now, #lease{duration_ms = DurationMs, echoes = Echoes}) ->
    TrustMs = DurationMs - max(1, DurationMs div 10),
    {ok, [Peer || {Peer, Stamp} <- maps:to_list(Echoes), Now < Stamp + TrustMs]}.
