%% @doc The Flexible Paxos protocol, written as a pure function.
%%
%% `handle/2' takes an event and a state. It returns the new state and a
%% list of effects. `handle/2' does not send messages, does not write to
%% storage and does not read a clock. `peace_server' performs those actions
%% when it executes the effects. This design has two results:
%%
%% <ul>
%% <li>The protocol can be tested without processes.</li>
%% <li>The code stays close to `formal/FlexiblePaxos.tla'. That model is the
%%   same protocol without the effects.</li>
%% </ul>
%%
%% Comments in this module name the TLA+ action that each clause corresponds
%% to.
%%
%% == The protocol ==
%%
%% The protocol is Multi-Paxos with co-located roles and a distinct quorum
%% system for each phase. It comes from Howard's thesis (UCAM-CL-TR-935, in
%% `docs/'), sections 3.6, 3.7 and 4.1. Section references in this module
%% refer to the thesis. This module uses the terms of the thesis: epoch,
%% prepare, promise, propose, accept, phase one, phase two, proposer,
%% acceptor, value, decided, learn, sequence, index and leader. Some
%% features of this module are not in the thesis, so the thesis has no term
%% for them. The text about each such feature says that the feature is not
%% in the thesis.
%%
%% These features are in the thesis:
%%
%% <ul>
%% <li>Multi-Paxos (section 3.6)</li>
%% <li>co-located roles (section 3.7)</li>
%% <li>NACKs (section 3.1)</li>
%% <li>learning (section 3.3)</li>
%% <li>the quorums of revision A (section 4.1)</li>
%% <li>proposing to a phase-two quorum (section 4.3.3)</li>
%% </ul>
%%
%% These features are not in the thesis:
%%
%% <ul>
%% <li>the pre-vote</li>
%% <li>a leader that steps down because it has no quorum</li>
%% <li>the commit index</li>
%% <li>sessions</li>
%% <li>snapshots</li>
%% <li>read leases</li>
%% <li>the method for changing membership</li>
%% </ul>
%%
%% The names of the features that are not in the thesis are the usual names
%% from Raft and Viewstamped Replication.
%%
%% Every server is a proposer, an acceptor and a learner at the same time.
%% An epoch is `{Round, ServerId}'. Therefore exactly one server can be the
%% leader of a given epoch. A server remains the leader for as long as no
%% server promises a higher epoch.
%%
%% Phase one runs once for each leadership:
%%
%% <ol>
%% <li>A follower receives nothing from a leader for one election
%%   timeout.</li>
%% <li>The follower picks an epoch higher than every epoch it has seen. It
%%   sends `#prepare{epoch, first_index}'. `first_index' is the first
%%   undecided index of the follower. The follower is now a candidate.</li>
%% <li>An acceptor promises the epoch only if the epoch is higher than the
%%   epoch that the acceptor has promised. The acceptor replies with every
%%   log entry that it holds at index `first_index' or above.</li>
%% <li>An acceptor that has promised a higher epoch replies with that epoch.
%%   This reply is a NACK (section 3.1). The candidate then abandons its
%%   campaign. The next campaign of that server uses an epoch higher than
%%   the epoch in the NACK.</li>
%% <li>An acceptor that has promised exactly this epoch ignores the prepare
%%   and sends no reply.</li>
%% <li>An acceptor that is bound by a read lease also ignores the prepare
%%   and sends no reply. See "Read leases".</li>
%% <li>When the candidate has promises from a phase-one quorum, the
%%   candidate becomes the leader. For every index that any server reported,
%%   the leader proposes again the value that was reported with the highest
%%   epoch. The leader fills gaps with no-ops.</li>
%% </ol>
%%
%% A pre-vote runs before phase one. The pre-vote is not in the thesis. A
%% follower whose election timeout fires does not raise its epoch
%% immediately. The pre-vote works as follows:
%%
%% <ol>
%% <li>The follower asks its peers whether they would promise.</li>
%% <li>A peer answers yes only if the peer has also lost its leader.</li>
%% <li>No server promises anything and no server writes anything during the
%%   pre-vote.</li>
%% <li>The follower starts a campaign only when it has a yes answer from a
%%   phase-one quorum.</li>
%% </ol>
%%
%% As a result, a server that was only disconnected from the other servers
%% reconnects without deposing a leader that all the other servers still
%% accept. The pre-vote affects liveness only. It does not affect safety,
%% because a campaign is always safe. `force_election' still starts a
%% campaign without a pre-vote.
%%
%% Phase two runs once for each value:
%%
%% <ol>
%% <li>The leader assigns the next index to the value and sends
%%   `#propose{epoch, entries, commit_index, stamp}'. `commit_index' is the
%%   commit index of the leader. `stamp' is the clock reading of the
%%   leader.</li>
%% <li>An acceptor that has not promised a higher epoch stores the entries
%%   and replies `#accept{epoch, indexes, stamp}'. `stamp' is the clock
%%   reading from the propose message.</li>
%% <li>The value at an index is decided when a phase-two quorum has accepted
%%   it.</li>
%% </ol>
%%
%% The phase-one quorum system and the phase-two quorum system only have to
%% intersect each other. See `peace_quorum'.
%%
%% The following feature is not in the thesis. A leader keeps its election
%% timer running. Each time the election timer fires, the leader checks
%% whether a phase-two quorum has answered a heartbeat since the timer last
%% fired. If no phase-two quorum has answered, the leader cannot decide any
%% value. The leader then steps down, so that clients stop waiting for it.
%% This feature also affects liveness only. It does not affect safety.
%%
%% Learning is the optional phase three of the thesis (section 3.3,
%% "Termination"). A server stores a decided entry with the marker `learned'
%% in place of an epoch. A promise reports a decided entry with the same
%% marker. In a promise, `learned' ranks above every epoch. An entry becomes
%% decided in one of three ways. The three ways are the three learning
%% actions of the TLA+ model:
%%
%% <ul>
%% <li>`LeaderLearn': the leader counts accepts from a phase-two
%%   quorum.</li>
%% <li>`FollowerCommit': a follower sees that the commit index of its leader
%%   has reached an index, and the entry of the follower at that index is
%%   from the epoch of that leader.</li>
%% <li>`CatchUp': a server is told directly that the entry is decided. The
%%   server is told by `{learned, Entries}' in reply to `#catchup{}',
%%   or by a promise.</li>
%% </ul>
%%
%% `FollowerCommit' is the commit index of Raft and Viewstamped Replication.
%% Section 3.3 gives the condition that `FollowerCommit' depends on: an
%% acceptor that is told "decided in epoch e" may conclude that its own
%% entry is decided if that entry is from e, where e is the epoch in which
%% the value was decided. Therefore `FollowerCommit' is sound only while the
%% commit index of a leader means "my proposals up to here were decided in
%% my epoch, or agree with what was".
%%
%% A leader can be deposed and not yet know that it was deposed. Such a
%% leader can learn the value that a later epoch decided at an index. That
%% value can differ from the value that the leader proposed at that index.
%% In that case the leader steps down immediately. The leader steps down
%% before it can send a commit index that covers that index. This rule is
%% `ConflictStepDown'. `FPaxosNoConflictStepDown.cfg' is the counterexample
%% without this rule.
%%
%% == Sessions ==
%%
%% Sessions are not in the thesis.
%%
%% A value that a client submits with a session, `{ClientId, Seq}', is
%% applied at most once, however many times it is decided. The values of
%% one client are applied in the order of their sequence numbers. Each
%% server holds a session table, which is a function of the decided log.
%% `peace_core_sessions' holds the session table and states the rules.
%%
%% == Snapshots ==
%%
%% Snapshots are not in the thesis.
%%
%% A server takes a snapshot once in every `snapshot_interval' indexes. The
%% server writes its machine state, its session table and the configuration
%% that it has applied to storage, and removes the log up to the last
%% applied index.
%%
%% The servers do not take their snapshots at the same indexes. Server `Id'
%% takes a snapshot when its commit index passes an index `I' with
%% `I rem snapshot_interval =:= erlang:phash2(Id, snapshot_interval)'. The
%% option `snapshot_offset' replaces the hash. A
%% snapshot of a large state keeps the storage of a server busy. If every
%% server took its snapshot at the same index, every member of a phase-two
%% quorum would be busy at the same time.
%%
%% When a server is asked to catch another server up from an index that it
%% no longer holds, it sends its state instead (`install'). `install' is
%% one message in this module. `peace_server' sends the message in chunks.
%% See `peace_transfer'.
%%
%% Removing log entries removes information that phase one relies on: the
%% report by an acceptor of the values that it accepted. Without a guard,
%% the following could happen:
%%
%% <ol>
%% <li>A candidate asks from an index that the acceptor has removed.</li>
%% <li>The promise contains nothing about that index.</li>
%% <li>The candidate treats the index as free.</li>
%% <li>The candidate gets a second value decided at that index.</li>
%% </ol>
%%
%% To prevent this, a promise carries the snapshot index of the acceptor. A
%% candidate that is behind that snapshot index abandons its campaign and
%% catches up. `FPaxosNoSnapshotGuard.cfg' is the protocol without this
%% guard.
%%
%% == Read leases ==
%%
%% Read leases are not in the thesis.
%%
%% Read leases are off unless `read_lease_ms' is set. With read leases, a
%% leader may answer a read from its own state, and an acceptor that
%% accepts from a leader does not promise any other epoch and does not
%% campaign for the lease duration after the accept. `peace_core_lease'
%% holds the lease of a server and states the argument and the assumption
%% about clocks.
%%
%% A leader reads from its own state only after every entry that its phase
%% one recovered has been decided again.
%%
%% == Proposing to a phase-two quorum ==
%%
%% This feature is off unless `propose_to' is `quorum'. The thesis says in
%% section 4.3.3: "it is necessary only for the proposer to send propose
%% messages to a phase two quorum of acceptors, provided the proposer can
%% retry with another phase two quorum if an acceptor does not respond." The
%% thesis then sketches two forms. This module implements the second form:
%% "a leader use a small fixed quorum of acceptors for the phase two. The
%% remaining acceptors would be standbys".
%%
%% The leader picks the smallest set of peers that forms a phase-two quorum
%% together with the leader. The leader prefers peers that have been
%% answering. The leader sends each new proposal only to the picked peers.
%% With this feature, a small phase-two quorum reduces the number of
%% messages as well as the waiting time. For example, `{counting, 4, 2}'
%% over five servers sends each proposal to one peer instead of four peers.
%%
%% The retry works as follows:
%%
%% <ul>
%% <li>A proposal that is still undecided at the second heartbeat after it
%%   was made is sent to every peer.</li>
%% <li>Each time the election timer fires, the leader picks the peers again
%%   from the peers that answered.</li>
%% </ul>
%%
%% This feature does not affect safety, because it only reduces the set of
%% servers that a message is sent to.
%%
%% This module departs from the thesis in one way. The standbys in the
%% thesis hold no copy of the value. That is how the thesis saves storage.
%% Every peace server applies the sequence to its own state machine.
%% Therefore the standbys in peace learn each decision one heartbeat later,
%% by asking for it. peace saves messages. peace does not save storage. If a
%% leader takes a snapshot while the standbys are behind, the leader sends
%% the snapshot to the standbys.
%%
%% == Membership ==
%%
%% This method for changing membership is not in the thesis. The joint
%% configuration comes from Raft. Revision B of the thesis (section 4.2)
%% allows quorums to differ between epochs. Revision B requires a phase-one
%% quorum of an epoch to intersect the phase-two quorums of every earlier
%% epoch. The thesis does not say how a proposer learns what the quorums of
%% the earlier epochs were. In peace, the proposer learns them from the log.
%%
%% The members and their quorums are decided in the log, as in
%% `formal/Reconfig.tla'. The servers move from one configuration to another
%% configuration through a joint configuration:
%%
%% <ol>
%% <li>A leader that is asked to change the configuration proposes
%%   `joint(Old, New)'. While the joint configuration is in force, a
%%   phase-two quorum is a phase-two quorum of `Old' together with a
%%   phase-two quorum of `New'.</li>
%% <li>When the joint entry is decided, the leader proposes `final(New)'.
%%   The leader at that time can be a different server from the leader that
%%   proposed the joint entry.</li>
%% </ol>
%%
%% Only one change is in progress at a time.
%%
%% `peace_core_config' holds the configurations that a server knows. It
%% defines the configuration in force, and the configurations that a
%% candidate needs a phase-one quorum of. A promise can add a configuration
%% that the candidate needs a phase-one quorum of. That configuration can
%% name servers that the candidate has not yet sent a prepare to.
%% `peace_core_membership' works out the configuration that a request asks
%% for.
%%
%% A server that is started outside the configuration does not start any
%% action itself. It only replies to the messages that it receives. It
%% becomes a member when a configuration that names it reaches its log. A
%% server that is outside a decided final configuration stops campaigning.
%% If that server was the leader, it steps down.
%%
%% == Member identity ==
%%
%% The thesis assumes a fixed set of participants, and assumes that the
%% persistent state of a participant is unchanged after a restart (section
%% 1.6). Section 3.12, "Fail-stop model", describes the alternative: a
%% participant that fails does not restart, and reconfiguration restores
%% the fault tolerance. peace uses the fail-stop model for a server that
%% has lost its stored state. This part is not in the thesis.
%%
%% A member is identified by `{Name, Node, Incarnation}'. `{Name, Node}' is
%% the address of the server. `peace_server' creates the incarnation when
%% a server starts and recovers no stored state. A server that has lost its
%% state is therefore another acceptor than it was. The acceptor that it
%% was never answers again, and the new acceptor has promised nothing. See
%% "Member identity" in `peace_server'. This module treats a member as an
%% opaque term, except in `address/1'. A reply to a client names the
%% address of a server.
%%
%% === A server without a configuration ===
%%
%% A server that starts without stored state has no configuration. Such a
%% server:
%%
%% <ul>
%% <li>does not campaign;</li>
%% <li>answers a `prepare' or a `prevote' of any server. Its answer counts
%%   only for a configuration that names its incarnation;</li>
%% <li>accepts proposals, and so learns a configuration that names it.</li>
%% </ul>
%%
%% A server campaigns only after it has applied a configuration, because a
%% candidate needs a phase-one quorum of the configuration that it has
%% applied. A server gets its first configuration in one of four ways:
%%
%% <ul>
%% <li>The event `{form, From, {Members, Quorum}}' stores the configuration
%%   that forms a cluster. The server stores it only if the server has no
%%   configuration and the configuration names the server. The same
%%   configuration can be stored again. See `peace:form_cluster/3'.</li>
%% <li>A leader adds the server with a membership change.</li>
%% <li>A leader replaces a member with the server.</li>
%% <li>A leader sends the configuration that formed the cluster. See "A
%%   founder without a configuration".</li>
%% </ul>
%%
%% === A founder without a configuration ===
%%
%% A founder is a member of the configuration that forms a cluster. A
%% founder can lack that configuration: the formation request did not
%% reach the founder, or the founder stopped before the write of the
%% configuration returned. The other founders elect a leader, and the
%% founder accepts the proposals of that leader. The founder then answers
%% `already_formed' to a formation request, because it holds decided
%% values. This part is not in the thesis.
%%
%% Such a founder obtains the configuration from the leader:
%%
%% <ol>
%% <li>A server that has no configuration, and that holds every index that
%%   its leader has decided, answers a proposal of the leader with
%%   `config_request' in addition to `accept'.</li>
%% <li>A leader that receives `config_request' from a member answers
%%   `#config{index, config}'. `index' is the commit index of the leader
%%   and `config' is the configuration as of that index.</li>
%% <li>The server stores `config' as the configuration that formed the
%%   cluster if the server still has no configuration, its commit index is
%%   at least `Index', `Config' is not a joint configuration and `Config'
%%   names the server.</li>
%% </ol>
%%
%% The argument that `Config' is the configuration that formed the
%% cluster: a server applies the decided values in order, and a server
%% that applies a configuration change holds a configuration from then
%% on. The server holds no configuration at a commit index of at least
%% `Index', so no configuration change is decided at or below `Index'.
%% The configuration as of `Index' is therefore the configuration that
%% formed the cluster.
%%
%% A cluster that was formed with a machine state does not need this
%% exchange. A founder without a configuration lacks index 1 in such a
%% cluster, and receives the configuration with `install'.
%%
%% The configuration that forms a cluster is not in the start arguments of
%% a server. A server that restarts with the same arguments and without
%% its stored state would otherwise answer as the member that it was.
%%
%% === Formation with a machine state ===
%%
%% The event `{form, From, {Members, Quorum}, {machine_state, MState}}'
%% forms a cluster whose machine state is `MState' and not the result of
%% `init/1' of the machine. This part is not in the thesis. Every server of
%% the cluster must be given the same state.
%%
%% The state is the state as of index 1. A server that is formed in this
%% way has commit index 1 and snapshot index 1, and the first index that a
%% leader proposes is 2. No value is ever proposed at index 1. A server
%% that joins later has commit index 0. Such a server cannot mark index 2
%% as decided, because it lacks index 1. It asks to catch up from index 1,
%% and it receives the machine state with `install'. A server therefore
%% never applies a value to the result of `init/1' in such a cluster.
%%
%% The state is stored in `meta', in the same write as the configuration.
%% A server that restarts reads it as the snapshot of index 1 until the
%% server has stored a later snapshot. The state stays in `meta' after
%% that.
%%
%% === A passive server ===
%%
%% A server that is started with `passive => true' is passive until the
%% event `{activate, From}'. This part is not in the thesis. A passive
%% server:
%%
%% <ul>
%% <li>does not answer a `prepare' or a `prevote', and ignores an answer to
%%   a pre-vote of its own;</li>
%% <li>does not accept a proposal and sends no `accept';</li>
%% <li>does not campaign;</li>
%% <li>receives decided values with `learned' and `install', and so learns
%%   a configuration that names it;</li>
%% <li>sends `replace_request' if it was started with `rejoin', and answers
%%   a challenge;</li>
%% <li>refuses the event `form'.</li>
%% </ul>
%%
%% A passive server is an acceptor that sends no message of the protocol.
%% The other servers cannot distinguish it from a member that is not
%% reachable. Every behaviour with a passive server is therefore a
%% behaviour of the protocol in which that acceptor takes no step, and the
%% properties of the protocol hold. A passive member does not count towards
%% a quorum, so a configuration needs its quorums among the other members.
%%
%% The activation is stored in `meta'. A server that restarts with its
%% stored state after the activation is not passive, whatever its start
%% arguments are.
%%
%% An application uses a passive server to do work between the decision
%% that admits a member and the first message of that member. An example
%% is a record of the members that is kept outside the cluster.
%%
%% A server can also have a gate. `peace_server' reports the gate with the
%% event `{gate, Open}'. While the gate is closed, the server behaves as a
%% passive server, with two differences: the server is not refused the
%% event `form', and the state of the gate is not stored. A leader or a
%% candidate whose gate closes steps down. An example of a gate is a lease
%% that the server holds from a system outside the cluster.
%%
%% === Replacement ===
%%
%% The event `{replace, From, [New]}' asks the leader to replace members.
%% Each server in the list replaces the member that has the same address
%% and another incarnation. The new server takes the position of the member
%% in the quorum system: its place in the rows of a grid, and whatever a
%% custom quorum module returns from the optional callback
%% `replace_member/3'. The change goes through the joint configuration.
%%
%% The replacement is safe by the rule for candidates above. A candidate
%% that has not applied the final entry needs a phase-one quorum of the old
%% configuration, and that quorum contains a server that holds each decided
%% value. A candidate that has applied the final entry holds those values.
%% `formal/Replace.tla' models the replacement.
%%
%% A server that has no configuration and that was started with `rejoin'
%% asks for its replacement itself:
%%
%% <ol>
%% <li>On each election timeout, the server sends `replace_request' to the
%%   addresses in `rejoin'.</li>
%% <li>A leader that receives the request from a server that has the
%%   address of a member, and that is not that member, sends
%%   `#challenge{nonce}' to the incarnation that asked. The nonce holds
%%   the epoch of the leader.</li>
%% <li>The server answers `#challenge_ok{nonce}'.</li>
%% <li>On its next heartbeat, the leader replaces the members whose
%%   replacements have answered. The servers that answer within one
%%   heartbeat interval are replaced by one change.</li>
%% </ol>
%%
%% The challenge is needed because incarnations are not ordered. A request
%% can arrive after the incarnation that sent it has lost its state again
%% and after a later incarnation has become the member. Without the
%% challenge, the leader would replace the member that runs with a server
%% that no longer exists. With the challenge, the incarnation that asked
%% must run after the leader started its epoch.
%%
%% Limitations:
%%
%% <ul>
%% <li>A server can answer a challenge and then lose its state before the
%%   leader replaces the member. The leader then adds an incarnation that
%%   no longer runs. The next incarnation at the address asks again.</li>
%% <li>A leader does not send a challenge for the event `replace'. The
%%   caller of `peace:replace_member/3' reads the incarnation from the
%%   server that runs.</li>
%% <li>A replacement needs a leader, and the old configuration needs its
%%   quorums without the member that is replaced.</li>
%% </ul>
%%
%% == The acceptance of the leader ==
%%
%% A leader is also an acceptor. A leader writes each of its proposals to
%% its own log, which is the acceptance of the leader. The leader does not
%% count that acceptance towards a phase-two quorum until the entry is
%% stored. `peace_server' reports this with the event
%% `{stored, Epoch, Indexes}', after the storage write that contains the
%% entries has returned. `stored_events/2' derives the events from a write.
%%
%% Every decision therefore counts only acceptances that are stored. As a
%% result, `peace_server' may send a proposal, and may perform the effects
%% of a decision, while the write of the leader is still in progress. In
%% the TLA+ model the leader accepts when it proposes. The implementation
%% decides later than the model allows, and never earlier.
%%
%% == What must be durable ==
%%
%% Three things must be durable: `promised', the log and the snapshot. Every
%% change to any of them is announced as a `persist' effect. The `persist'
%% effect is in the same effect list as the reply that depends on the
%% change. `peace_server' performs an effect only after every write that the
%% effect depends on has returned. See `perform/2' in `peace_server'. The
%% role, the commit index and the machine state are rebuilt on restart.
-module(peace_core).

-include("peace_core.hrl").
-include("peace_msg.hrl").

-export([init/2, init/3, handle/2, handle/3, stored_events/2, address/1]).
%% `peace_core_membership' calls these functions.
-export([propose/4, follow/2, broadcast/2]).
-export([
    id/1,
    formed/1,
    applied_config/1,
    role/1,
    leader/1,
    members/1,
    config/1,
    promised/1,
    commit_index/1,
    last_index/1,
    machine_state/1,
    log/1,
    snapshot_index/1,
    learned/1,
    overview/1
]).

-export_type([
    core/0, event/0, effect/0, entry/0, value/0, msg/0, session/0, snapshot/0, config/0, simple/0
]).
%% The record in `peace_core.hrl' uses these types.
-export_type([tag/0, report/0, from/0, kind/0, nonce/0]).

%% The maximum number of entries that one `propose' message from
%% `broadcast/2' carries, and the maximum number of entries that one
%% `learned' message carries.
-define(MAX_BATCH, 64).

%% A tag identifies one proposal. A tag is the epoch that first proposed the
%% value and the index of the value. A leader replies to a waiting client
%% only when the entry applied at the index carries the tag that the leader
%% proposed. The check is needed because the value of another leader may
%% have been decided at that index.
-type tag() :: {peace:epoch(), peace:index()}.

%% The members and the specification of their quorums.
-type simple() :: peace_core_config:simple().

-type config() :: peace_core_config:config().

-type value() ::
    {'$usr', tag(), peace_machine:value()}
    | {'$cfg', tag(), config()}
    | {'$ses', tag(), session(), peace_machine:value()}
    | {'$noop', tag()}.

%% A session identifies one value of one client. See "Sessions" above.
-type session() :: peace_core_sessions:session().

%% The contents of a snapshot. A snapshot holds everything that is a
%% function of the decided log.
-type snapshot() :: {peace_machine:state(), peace_core_sessions:table(), config()}.

-type entry() :: {peace:epoch() | learned, value()}.

%% An entry as a promise reports it.
-type report() :: {peace:index(), peace:epoch() | learned, value()}.

-type from() :: term().

-type query() :: fun((peace_machine:state()) -> term()).

-type kind() :: value | silent | {query, query()}.

%% What a leader proposes, before the leader gives the proposal a tag.
-type proposal() ::
    {usr, peace_machine:value()}
    | {ses, session(), peace_machine:value()}
    | {cfg, config()}
    | noop.

%% The records are in `peace_msg.hrl'.
-type msg() ::
    #prepare{}
    | #promise{}
    | #propose{}
    | #accept{}
    | #nack{}
    | #prevote{}
    | #prevote_ok{}
    | #catchup{}
    | {learned, [{peace:index(), value()}]}
    | #install{}
    | replace_request
    | config_request
    | #config{}
    | #challenge{}
    | #challenge_ok{}.

%% A nonce identifies one challenge of one leader. See "Member identity".
-type nonce() :: {peace:epoch(), pos_integer()}.

-type event() ::
    election_timeout
    | force_election
    | heartbeat_timeout
    | {value, from(), peace_machine:value()}
    | {value, from(), peace_machine:value(), session() | undefined}
    | {query, from(), query()}
    | {reconfigure, from(), simple()}
    | {form, from(), simple()}
    | {form, from(), simple(), {machine_state, peace_machine:state()}}
    | {activate, from()}
    | {gate, Open :: boolean()}
    | {replace, from(), [peace:member()]}
    | {stored, peace:epoch(), [peace:index()]}
    | {msg, peace:member(), msg()}.

%% A message to `{any, Address}' is sent to the server at that address,
%% whatever its incarnation is. Only `replace_request' is sent in that way.
-type effect() ::
    {persist, peace_storage:batch()}
    | {send, peace:member() | {any, peace:server_id()}, msg()}
    | {reply, from(), term()}
    | {timer, election | heartbeat, reset | cancel}
    | {machine, peace_machine:effects()}.

%% The type is not opaque, because `peace_core_membership' and
%% `peace_core_learner' use the record. Every other module treats the state
%% as opaque.
-type core() :: #core{}.

%% @doc Returns the state of a server on start. The state is built from the
%% configuration of the server and from the data that its storage recovered.
%% Decided entries are applied again to rebuild the machine state.
-spec init(peace:server_config(), peace_storage:stored()) -> {core(), [effect()]}.
init(Config, Stored) ->
    init(Config, Stored, 0).

%% @doc The same as `init/2', with the clock reading. The clock reading
%% matters only when read leases are on.
%%
%% A crash can happen after a snapshot is written and before the entries
%% that the snapshot covers are removed. No storage backend is required to
%% have removed those entries, so this function removes them.
%%
%% A follower has no waiting callers and performs no machine effects.
%% Therefore replaying the log produces no effects.
-spec init(peace:server_config(), peace_storage:stored(), integer()) -> {core(), [effect()]}.
init(Config = #{id := Address, machine := Machine}, Stored, Now) ->
    Meta = maps:get(meta, Stored, #{}),
    BaseIndex = not ?PLANTED(unsafe_no_base_index, Config),
    {SnapshotIndex, {MachineState, Sessions, Applied}} =
        maps:get(snapshot, Stored, peace_core_membership:first_snapshot(Machine, Meta, BaseIndex)),
    Entries = maps:get(entries, Stored, #{}),
    Log = maps:filter(fun(Index, _Entry) -> Index > SnapshotIndex end, Entries),
    Promised = maps:get(promised, Stored, ?NO_EPOCH),
    Interval = maps:get(snapshot_interval, Config, ?DEFAULT_SNAPSHOT_INTERVAL),
    LeaseMs = maps:get(read_lease_ms, Config, undefined),
    LeaseFence = not ?PLANTED(unsafe_no_lease_fence, Config),
    Core0 = #core{
        id = maps:get(member, Config, Address),
        meta = Meta,
        rejoin = maps:get(rejoin, Config, []),
        passive = maps:get(passive, Config, false) andalso not maps:get(active, Meta, false),
        use_challenge = not ?PLANTED(unsafe_no_challenge, Config),
        config_request = not ?PLANTED(unsafe_no_config_request, Config),
        quorum_check = not ?PLANTED(unsafe_no_quorum_check, Config),
        base_index = BaseIndex,
        configs = peace_core_config:new(SnapshotIndex, Applied, Log),
        use_joint = not ?PLANTED(unsafe_no_joint, Config),
        session_order = not ?PLANTED(unsafe_no_session_order, Config),
        propose_to_quorum = maps:get(propose_to, Config, all) =:= quorum,
        machine = Machine,
        machine_state = MachineState,
        sessions = peace_core_sessions:from_stored(Sessions),
        max_sessions = maps:get(max_sessions, Config, ?DEFAULT_MAX_SESSIONS),
        session_window = maps:get(session_window, Config, ?DEFAULT_SESSION_WINDOW),
        snapshot_index = SnapshotIndex,
        commit_index = SnapshotIndex,
        snapshot_interval = Interval,
        snapshot_offset = snapshot_offset(Interval, Config, Address),
        max_pending = maps:get(max_pending, Config, ?DEFAULT_MAX_PENDING),
        promised = Promised,
        seen = Promised,
        log = Log,
        last_index = lists:max([SnapshotIndex | maps:keys(Log)]),
        conflict_step_down = not ?PLANTED(unsafe_no_conflict_step_down, Config),
        snapshot_guard = not ?PLANTED(unsafe_no_snapshot_guard, Config),
        now = Now,
        lease = peace_core_lease:new(LeaseMs, LeaseFence, Now)
    },
    {Core, []} = peace_core_learner:advance(Core0),
    {Core, enter_effects(Core) ++ [{timer, election, reset}]}.

%% See "Snapshots".
snapshot_offset(infinity, _Config, _Address) ->
    0;
snapshot_offset(Interval, #{snapshot_offset := Offset}, _Address) ->
    Offset rem Interval;
snapshot_offset(Interval, _Config, Address) ->
    erlang:phash2(Address, Interval).

%% @doc The same as `handle/2', with the clock reading in milliseconds. Any
%% clock that does not go backwards can be used. The clock is compared only
%% with itself and, through the lease margin, with the rate of the clocks of
%% other servers.
-spec handle(event(), integer(), core()) -> {core(), [effect()]}.
handle(Event, Now, Core) ->
    handle(Event, Core#core{now = max(Now, Core#core.now)}).

%% @doc Handles one event. Returns the new state and the effects.
%%
%% The snapshot is taken of the state before the event is handled, not of
%% the state after the event is handled. Every index that the snapshot
%% covers was written as decided by an earlier event. Therefore no index is
%% decided and removed in the same write.
-spec handle(event(), core()) -> {core(), [effect()]}.
handle(Event, Core0) ->
    {Compacted, Snapshot} = take_due_snapshot(Core0),
    {Handled, Effects} = event(Event, Compacted),
    {Core, Membership} =
        peace_core_membership:finish_membership_change(applied_config(Core0), Handled),
    {Core, Snapshot ++ Effects ++ Membership}.

take_due_snapshot(Core = #core{commit_index = Commit, log = Log}) ->
    case is_snapshot_due(Core) of
        true ->
            Above = maps:filter(fun(Index, _Entry) -> Index > Commit end, Log),
            Persist = {persist, #{snapshot => {Commit, snapshot_contents(Core)}}},
            {Core#core{snapshot_index = Commit, log = Above}, [Persist]};
        false ->
            {Core, []}
    end.

%% A snapshot is due when the commit index has passed an index that is
%% `Offset' above a multiple of `Interval' since the last snapshot.
%% `Interval' is added so that the dividend is not negative.
is_snapshot_due(#core{snapshot_interval = infinity}) ->
    false;
is_snapshot_due(Core) ->
    #core{
        commit_index = Commit,
        snapshot_index = SnapshotIndex,
        snapshot_interval = Interval,
        snapshot_offset = Offset
    } = Core,
    (Commit + Interval - Offset) div Interval > (SnapshotIndex + Interval - Offset) div Interval.

event(election_timeout, Core) ->
    election_timeout(Core);
event(force_election, Core) ->
    force_election(Core);
event(heartbeat_timeout, Core) ->
    heartbeat_timeout(Core);
event({value, From, Value}, Core) ->
    propose(From, value, {usr, Value}, Core);
event({value, From, Value, Session}, Core) ->
    session_value(From, Value, Session, Core);
event({query, From, Query}, Core) ->
    query(From, Query, Core);
event({reconfigure, From, Asked}, Core) ->
    peace_core_membership:reconfigure(From, Asked, Core);
event({form, From, Asked}, Core) ->
    peace_core_membership:form(From, Asked, none, Core);
event({form, From, Asked, {machine_state, MachineState}}, Core) ->
    peace_core_membership:form(From, Asked, {ok, MachineState}, Core);
event({gate, Open}, Core) ->
    gate(Open, Core);
event({activate, From}, Core) ->
    activate(From, Core);
event({replace, From, News}, Core) ->
    peace_core_membership:replace(From, News, Core);
event({stored, Epoch, Indexes}, Core) ->
    stored(Epoch, Indexes, Core);
event({msg, Peer, Msg}, Core) ->
    received(Msg, Peer, Core).

election_timeout(Core = #core{role = leader}) ->
    check_quorum(Core);
election_timeout(Core) ->
    prevote(Core).

%% A leader cannot decide any value when no phase-two quorum answers it. In
%% that case the leader steps down, so that waiting clients receive an error
%% and do not wait until they time out. Otherwise the preferred peers are
%% picked again from the peers that answered.
check_quorum(Core0 = #core{id = Id, heard = Heard}) ->
    case is_phase_two_quorum([Id | Heard], Core0) of
        true ->
            Core = prefer(Core0),
            {Core#core{heard = []}, [{timer, election, reset}]};
        false ->
            follow(Core0, undefined)
    end.

%% The pre-vote is not in the TLA+ model. The model lets any server campaign
%% at any time.
%%
%% The second clause: this server has timed out, so it has no leader.
%% `leader' is cleared although this server does not campaign. Otherwise
%% this server would refuse the prevote of every other server. If the vote
%% of this server is needed for a quorum, the cluster would then never
%% elect a leader.
prevote(Core) ->
    case may_campaign(Core) of
        true ->
            start_prevote(Core);
        false ->
            Effects = [{timer, election, reset}] ++ peace_core_membership:rejoin(Core),
            {Core#core{leader = undefined}, Effects}
    end.

%% A server that alone is a phase-one quorum has no peer to ask.
start_prevote(Core = #core{id = Id}) ->
    case is_phase_one_quorum([Id], Core) of
        true ->
            campaign(Core);
        false ->
            ask_for_prevotes(Core)
    end.

%% This server has timed out, so it has no leader. `leader' is cleared, so
%% that this server answers accordingly when another server sends it a
%% prevote.
ask_for_prevotes(Core0) ->
    Epoch = next_epoch(Core0),
    {Core, Enter} = become(follower, Core0#core{
        leader = undefined, epoch = undefined, promises = #{}, prevote = {Epoch, []}
    }),
    Prevotes = [{send, Peer, #prevote{epoch = Epoch}} || Peer <- peers(Core)],
    {Core, Enter ++ [{timer, election, reset}] ++ Prevotes}.

force_election(Core = #core{role = leader}) ->
    {Core, []};
force_election(Core) ->
    case may_campaign(Core) of
        true ->
            campaign(Core);
        false ->
            {Core, []}
    end.

heartbeat_timeout(Core0 = #core{role = leader, acks = Acks}) ->
    Open = maps:keys(Acks),
    {Core, Targets} = targets(Core0),
    Quiet = quiet_peers(Open, Targets, Core),
    Heartbeat = [{timer, heartbeat, reset} | broadcast(Core, Quiet)],
    replace_verified_at_heartbeat(Heartbeat, Core#core{waiting = Open});
heartbeat_timeout(Core) ->
    {Core, []}.

%% Returns the peers that receive no entries with this heartbeat. If an
%% index has been undecided for a whole heartbeat interval, the undecided
%% entries are sent to every peer.
quiet_peers(Open, Targets, Core = #core{waiting = Waiting}) ->
    case has_waiting_index(Open, Waiting) of
        true ->
            [];
        false ->
            peers(Core) -- Targets
    end.

has_waiting_index([], _Waiting) ->
    false;
has_waiting_index([Index | Rest], Waiting) ->
    lists:member(Index, Waiting) orelse has_waiting_index(Rest, Waiting).

%% A leader replaces the members whose replacements have answered a
%% challenge. The leader does this on the heartbeat, so that the servers
%% that answer within one heartbeat interval are replaced by one change. The
%% write of the replacement is listed before every message.
replace_verified_at_heartbeat(Heartbeat, Core0) ->
    {Core, Replace} = peace_core_membership:replace_verified(Core0),
    {Persist, Rest} = lists:partition(fun is_persist/1, Replace),
    {Core, Persist ++ Heartbeat ++ Rest}.

is_persist({persist, _Batch}) ->
    true;
is_persist(_Effect) ->
    false.

session_value(From, Value, undefined, Core) ->
    propose(From, value, {usr, Value}, Core);
session_value(From, Value, Session = {_ClientId, Seq}, Core) when is_integer(Seq), Seq >= 1 ->
    propose(From, value, {ses, Session, Value}, Core).

query(From, Query, Core) ->
    case holds_lease(Core) of
        true ->
            {Core, [{reply, From, peace_core_learner:run_query(Query, Core)}]};
        false ->
            propose(From, {query, Query}, noop, Core)
    end.

%% Whether this leader may answer a read from its own state. See "Read
%% leases".
holds_lease(Core = #core{role = leader, commit_index = Commit, barrier = Barrier}) when
    Commit >= Barrier
->
    #core{id = Id, now = Now, lease = Lease, configs = Configs} = Core,
    case peace_core_lease:bound_peers(Now, Lease) of
        {ok, Bound} ->
            not peace_core_config:has_phase_one_quorum_without([Id | Bound], Configs);
        off ->
            false
    end;
holds_lease(_Core) ->
    false.

%% The gate closes. A leader or a candidate steps down. A pre-vote that is
%% in progress ends. Otherwise the answers to the pre-vote would start a
%% campaign while the gate is closed.
gate(true, Core) ->
    {Core#core{gated = false}, []};
gate(false, Core = #core{role = follower}) ->
    {Core#core{gated = true, prevote = undefined}, []};
gate(false, Core) ->
    follow(Core#core{gated = true, prevote = undefined}, undefined).

activate(From, Core = #core{passive = true, meta = Meta}) ->
    Active = Meta#{active => true},
    Effects = [{persist, #{meta => Active}}, {reply, From, ok}],
    {Core#core{passive = false, meta = Active}, Effects};
activate(From, Core) ->
    {Core, [{reply, From, ok}]}.

%% The acceptance of the leader of its own proposals. See "The acceptance of
%% the leader". The event is ignored if this server is no longer the leader
%% of `Epoch', because the proposals of that epoch are no longer open.
stored(Epoch, Indexes, Core = #core{role = leader, epoch = Mine, id = Id, acks = Acks}) when
    Epoch =:= Mine
->
    decide(Indexes, Core#core{acks = acknowledge(Indexes, Id, Acks)});
stored(_Epoch, _Indexes, Core) ->
    {Core, []}.

received(_Msg, Peer, Core = #core{id = Id}) when Peer =:= Id ->
    {Core, []};
received(Msg, Peer, Core) ->
    case is_silent(Core) of
        true ->
            received_while_silent(Msg, Peer, Core);
        false ->
            message(Msg, Peer, Core)
    end.

%% A passive server does not answer a `prepare' or a `prevote', as if the
%% message were lost. See "A passive server". A passive server does not
%% accept a proposal and sends no `accept'. It asks for the decided values
%% that it does not have.
received_while_silent(#prepare{}, _Peer, Core) ->
    {Core, []};
received_while_silent(#prevote{}, _Peer, Core) ->
    {Core, []};
received_while_silent(#prevote_ok{}, _Peer, Core) ->
    {Core, []};
received_while_silent(#propose{commit_index = LeaderCommit}, Peer, Core0) ->
    Core = Core0#core{leader = Peer},
    Effects =
        [{timer, election, reset}] ++
            catchup_request(Peer, LeaderCommit, Core) ++
            peace_core_membership:ask_for_config(Peer, LeaderCommit, Core),
    {Core, Effects};
received_while_silent(Msg, Peer, Core) ->
    message(Msg, Peer, Core).

message(Msg = #prepare{}, Peer, Core) ->
    election_request(Msg, Peer, Core);
message(Msg = #prevote{}, Peer, Core) ->
    election_request(Msg, Peer, Core);
message(#promise{epoch = Epoch, entries = Entries, snapshot_index = SnapshotIndex}, Peer, Core) ->
    promise(Epoch, Entries, SnapshotIndex, Peer, Core);
message(#nack{promised = Promised}, _Peer, Core) ->
    nack(Promised, Core);
message(#prevote_ok{epoch = Epoch}, Peer, Core) ->
    prevote_ok(Epoch, Peer, Core);
message(Proposal = #propose{}, Peer, Core) ->
    proposal(Proposal, Peer, Core);
message(#accept{epoch = Epoch, indexes = Indexes, stamp = Stamp}, Peer, Core) ->
    accept(Epoch, Indexes, Stamp, Peer, Core);
message(replace_request, Peer, Core) ->
    peace_core_membership:replace_request(Peer, Core);
message(#challenge{nonce = Nonce}, Peer, Core) ->
    challenged(Nonce, Peer, Core);
message(#challenge_ok{nonce = Nonce}, Peer, Core) ->
    peace_core_membership:challenge_ok(Nonce, Peer, Core);
message(config_request, Peer, Core) ->
    peace_core_membership:config_request(Peer, Core);
message(#config{index = Index, config = Config}, _Peer, Core) ->
    peace_core_membership:founding_config(Index, Config, Core);
message(#catchup{first_index = From}, Peer, Core) ->
    catchup(From, Peer, Core);
message(#install{index = Index, snapshot = Snapshot}, _Peer, Core) ->
    install(Index, Snapshot, Core);
message({learned, Entries}, Peer, Core) ->
    learn(Entries, Peer, Core).

%% A server outside the configuration must not be able to depose the leader.
%% A server that was removed and has not learned of its removal is the kind
%% of server that sends such a prepare or prevote.
%%
%% The sender can also be a member of a later configuration that this server
%% has not learned. This server therefore asks the sender for the decided
%% values that this server does not have. This server answers the next
%% request of the sender after it has learned the later configuration.
%% Without this step, no server becomes the leader if this server is needed
%% for a phase-one quorum of the later configuration and the members of the
%% earlier configuration have stopped.
%%
%% A server that has no configuration answers every server. Such a server
%% has promised nothing under its incarnation, and its answer counts only
%% for a configuration that names its incarnation. See "Member identity".
election_request(Msg, Peer, Core) ->
    Members = members(Core),
    case Members =:= [] orelse lists:member(Peer, Members) of
        true ->
            election_request_of_member(Msg, Peer, Core);
        false ->
            Catchup = #catchup{first_index = Core#core.commit_index + 1},
            {Core, [{send, Peer, Catchup}]}
    end.

election_request_of_member(#prepare{epoch = Epoch, first_index = From}, Peer, Core) ->
    prepare(Epoch, From, Peer, Core);
election_request_of_member(#prevote{epoch = Epoch}, Peer, Core) ->
    prevote_request(Epoch, Peer, Core).

%% TLA+ Promise.
%%
%% An acceptor that is bound by a lease sends no reply, as if the message
%% were lost. A refusal would give the candidate no information that it
%% could use before the lease expires.
prepare(Epoch, From, Peer, Core = #core{promised = Promised}) when Epoch > Promised ->
    case fenced(Core) of
        true ->
            {Core, []};
        false ->
            make_promise(Epoch, From, Peer, Core)
    end;
prepare(Epoch, _From, Peer, Core = #core{promised = Promised}) when Epoch < Promised ->
    {Core, [{send, Peer, #nack{promised = Promised}}]};
prepare(_Epoch, _From, _Peer, Core) ->
    {Core, []}.

make_promise(Epoch, From, Peer, Core0 = #core{seen = Seen}) ->
    {Core, Follow} = follow(Core0#core{promised = Epoch, seen = max(Epoch, Seen)}, undefined),
    Promise = #promise{
        epoch = Epoch,
        entries = entries_from(From, Core#core.log),
        snapshot_index = Core#core.snapshot_index
    },
    {Core, [{persist, #{promised => Epoch}}] ++ Follow ++ [{send, Peer, Promise}]}.

%% A prevote asks whether this server would promise `Epoch'. This server
%% answers yes only if it could promise `Epoch' and it has no leader.
prevote_request(Epoch, Peer, Core = #core{promised = Promised, leader = undefined}) when
    Epoch > Promised, Core#core.role =/= leader
->
    case fenced(Core) of
        true ->
            {Core, []};
        false ->
            {Core, [{send, Peer, #prevote_ok{epoch = Epoch}}]}
    end;
prevote_request(Epoch, Peer, Core = #core{promised = Promised}) when Epoch < Promised ->
    {Core, [{send, Peer, #nack{promised = Promised}}]};
prevote_request(_Epoch, _Peer, Core) ->
    {Core, []}.

%% The first clause: the acceptor has removed indexes that this candidate
%% asked about, so the promise contains nothing about those indexes. Those
%% indexes are decided. The candidate can learn their values only by
%% catching up. The candidate must not lead until it has caught up.
promise(Epoch, _Entries, SnapshotIndex, Peer, Core0 = #core{role = candidate, epoch = Mine}) when
    Epoch =:= Mine, SnapshotIndex >= Core0#core.first_asked, Core0#core.snapshot_guard
->
    {Core, Follow} = follow(Core0, undefined),
    {Core, Follow ++ [{send, Peer, #catchup{first_index = Core#core.commit_index + 1}}]};
promise(Epoch, Entries, _SnapshotIndex, Peer, Core = #core{role = candidate, epoch = Mine}) when
    Epoch =:= Mine
->
    Promises = Core#core.promises,
    lead_with_quorum(Core#core{promises = Promises#{Peer => Entries}}, []);
promise(_Epoch, _Entries, _SnapshotIndex, _Peer, Core) ->
    {Core, []}.

%% Another server has promised an epoch higher than the epoch that this
%% server is running, so the epoch of this server cannot win. This server
%% records the higher epoch, so that its next campaign uses an epoch above
%% it.
nack(Epoch, Core = #core{role = Role, epoch = Mine, seen = Seen}) when
    Role =/= follower, Epoch > Mine
->
    follow(Core#core{seen = max(Epoch, Seen)}, undefined);
nack(Epoch, Core = #core{seen = Seen}) ->
    {Core#core{seen = max(Epoch, Seen)}, []}.

prevote_ok(Epoch, Peer, Core = #core{prevote = {Asked, Granted0}, id = Id}) when Epoch =:= Asked ->
    Granted = lists:usort([Peer | Granted0]),
    case is_phase_one_quorum([Id | Granted], Core) of
        true ->
            campaign_after_prevote(Core);
        false ->
            {Core#core{prevote = {Epoch, Granted}}, []}
    end;
prevote_ok(_Epoch, _Peer, Core) ->
    {Core, []}.

campaign_after_prevote(Core) ->
    case fenced(Core) of
        true ->
            {Core#core{prevote = undefined}, []};
        false ->
            campaign(Core)
    end.

%% TLA+ Prepare, together with the Promise of the candidate itself. The
%% candidate promises its own epoch.
%%
%% The prepare is sent to every server in any configuration that this server
%% knows of. Promises may name more servers.
campaign(Core0 = #core{id = Id, commit_index = Commit}) ->
    Peers = peace_core_config:members_of_each(bar(Core0)) -- [Id],
    Epoch = next_epoch(Core0),
    {Core, Enter} = become(candidate, Core0#core{
        leader = undefined,
        promised = Epoch,
        seen = Epoch,
        epoch = Epoch,
        first_asked = Commit + 1,
        promises = #{},
        prevote = undefined,
        asked = Peers
    }),
    Prepares = [{send, Peer, #prepare{epoch = Epoch, first_index = Commit + 1}} || Peer <- Peers],
    Effects = [{persist, #{promised => Epoch}}] ++ Enter ++ [{timer, election, reset}] ++ Prepares,
    lead_with_quorum(Core, Effects).

%% TLA+ Elected. The candidate needs a phase-one quorum of every
%% configuration that `bar/1' returns.
lead_with_quorum(Core = #core{role = candidate, id = Id, promises = Promises}, Effects) ->
    Bar = bar(Core),
    case peace_core_config:is_phase_one_quorum_of_each([Id | maps:keys(Promises)], Bar) of
        true ->
            lead(Core, Effects);
        false ->
            prepare_named_servers(Bar, Core, Effects)
    end.

%% A promise may have named servers that have not been sent a prepare yet.
prepare_named_servers(Bar, Core, Effects) ->
    #core{id = Id, epoch = Epoch, first_asked = From, asked = Asked} = Core,
    New = (peace_core_config:members_of_each(Bar) -- [Id]) -- Asked,
    Prepares = [{send, Peer, #prepare{epoch = Epoch, first_index = From}} || Peer <- New],
    {Core#core{asked = Asked ++ New}, Effects ++ Prepares}.

%% TLA+ Bar. See `peace_core_config:candidate_configs/2'.
bar(Core = #core{configs = Configs}) ->
    peace_core_config:candidate_configs(reported_configs(Core), Configs).

%% The configurations in the configuration entries that the promises report
%% to a candidate.
reported_configs(#core{role = candidate, promises = Promises, first_asked = From}) ->
    Reports = lists:append(maps:values(Promises)),
    [Config || {Index, _Epoch, {'$cfg', _Tag, Config}} <- Reports, Index >= From];
reported_configs(_Core) ->
    [].

%% TLA+ Propose for every index that a promise mentioned, and CatchUp for
%% the indexes that were reported as decided.
%%
%% The leader applies the indexes that were reported as decided before it
%% calls `decide/1'. `decide/1' applies entries only if it decides an index,
%% and there may be no index left to decide.
lead(Core0 = #core{id = Id, epoch = Epoch, log = Log}, Effects) ->
    From = first_recovered_index(Core0),
    Best = keep_best(reports_from(From, Core0), From, #{}),
    Last = lists:max([From - 1, Core0#core.last_index | maps:keys(Best)]),
    {Recovered, Acks, Changed} = recover(lists:seq(From, Last), Best, Epoch, {Log, #{}, []}),
    {Elected, Enter} = become(leader, (entries_written(Changed, Core0))#core{
        leader = Id,
        log = Recovered,
        last_index = Last,
        next_index = Last + 1,
        acks = Acks,
        promises = #{},
        pending = #{},
        heard = [],
        preferred = [],
        waiting = [],
        lease = peace_core_lease:forget_echoes(Core0#core.lease),
        barrier = Last
    }),
    {Learned, Applied} = peace_core_learner:advance(Elected),
    {Core, Decided} = decide(Learned),
    Timers = [{timer, election, reset}, {timer, heartbeat, reset}],
    Lead = persist_entries(lists:reverse(Changed)) ++ Enter ++ Applied ++ Decided ++ Timers,
    {Core, Effects ++ Lead ++ broadcast(Core, [])}.

%% The entries of the candidate itself are read now, not at the time the
%% candidate sent the prepare. The candidate may have learned decided
%% indexes since that time. The candidate must not overwrite a decided index
%% with an older report. The indexes that the candidate has applied since it
%% sent the prepare need no proposal. Those indexes may already be covered
%% by a snapshot.
first_recovered_index(#core{first_asked = FirstAsked, commit_index = Commit}) ->
    max(FirstAsked, Commit + 1).

reports_from(From, #core{log = Log, promises = Promises}) ->
    lists:append([entries_from(From, Log) | maps:values(Promises)]).

%% Keeps, for each index from `From', the report with the highest epoch.
%% `learned' ranks above every epoch.
keep_best([], _From, Best) ->
    Best;
keep_best([{Index, Epoch, Value} | Rest], From, Best) when Index >= From ->
    case outranks(Epoch, maps:get(Index, Best, none)) of
        true ->
            keep_best(Rest, From, Best#{Index => {Epoch, Value}});
        false ->
            keep_best(Rest, From, Best)
    end;
keep_best([_Report | Rest], From, Best) ->
    keep_best(Rest, From, Best).

outranks(_Epoch, none) ->
    true;
outranks(Epoch, {Held, _Value}) ->
    rank(Epoch) > rank(Held).

rank(learned) ->
    {1, learned};
rank(Epoch) ->
    {0, Epoch}.

%% Writes to the log the entry of the new leader at each index. Returns the
%% log, the acknowledgements of the undecided indexes, and the entries that
%% changed, with the highest index first.
recover([], _Best, _Epoch, Recovered) ->
    Recovered;
recover([Index | Rest], Best, Epoch, Recovered) ->
    Report = maps:get(Index, Best, none),
    recover(Rest, Best, Epoch, recover_index(Index, Report, Epoch, Recovered)).

%% An index that was reported as decided keeps its value. The leader
%% proposes again the value that was reported at an undecided index. The
%% leader proposes a no-op at an index that no server reported.
recover_index(Index, {learned, Value}, _Epoch, {Log, Acks, Changed}) ->
    Entry = {learned, Value},
    case maps:get(Index, Log, none) =:= Entry of
        true ->
            {Log, Acks, Changed};
        false ->
            {Log#{Index => Entry}, Acks, [{Index, Entry} | Changed]}
    end;
recover_index(Index, {_Accepted, Value}, Epoch, Recovered) ->
    propose_again(Index, {Epoch, Value}, Recovered);
recover_index(Index, none, Epoch, Recovered) ->
    propose_again(Index, {Epoch, {'$noop', {Epoch, Index}}}, Recovered).

propose_again(Index, Entry, {Log, Acks, Changed}) ->
    {Log#{Index => Entry}, Acks#{Index => []}, [{Index, Entry} | Changed]}.

%% TLA+ Accept, followed by FollowerCommit for the indexes that the commit
%% index covers.
%%
%% The accept is sent even when there was nothing to accept. The leader uses
%% the accept to know that this server still receives its messages.
proposal(#propose{epoch = Epoch = {_Round, Owner}, entries = Entries, commit_index = LeaderCommit, stamp = Stamp}, Peer, Core0) when
    Epoch >= Core0#core.promised, Owner =:= Peer
->
    {Follower, Follow} = follow_leader(Peer, Core0),
    {Accepted, Written} = accept_entries(Epoch, Entries, LeaderCommit, Follower),
    {Core, Applied} = peace_core_learner:advance(Accepted),
    Accept = {send, Peer, #accept{epoch = Epoch, indexes = [Index || {Index, _Value} <- Entries], stamp = Stamp}},
    Effects =
        persist_accepted(Epoch, Core0#core.promised, Written) ++
            Follow ++
            Applied ++
            [Accept] ++
            catchup_request(Peer, LeaderCommit, Core) ++
            peace_core_membership:ask_for_config(Peer, LeaderCommit, Core),
    {Core, Effects};
proposal(_Proposal, Peer, Core = #core{promised = Promised}) ->
    {Core, [{send, Peer, #nack{promised = Promised}}]}.

follow_leader(Peer, Core = #core{role = follower, leader = Leader}) when Leader =:= Peer ->
    {Core, [{timer, election, reset}]};
follow_leader(Peer, Core) ->
    follow(Core, Peer).

%% Stores the entries of a proposal and marks as decided the entries that
%% the commit index of the leader covers. Returns the entries that changed
%% in the log.
accept_entries(Epoch, Entries, LeaderCommit, Core) ->
    #core{log = Log, commit_index = Commit, seen = Seen, now = Now, lease = Lease} = Core,
    Stored = acceptable_entries(Epoch, Entries, Core),
    WithStored = maps:merge(Log, maps:from_list(Stored)),
    {Marked, Decided} = mark(Commit + 1, LeaderCommit, Epoch, WithStored, []),
    Accepted = (entries_written(Stored, Core))#core{
        promised = Epoch,
        seen = max(Epoch, Seen),
        lease = peace_core_lease:bind(Now, Lease),
        log = Marked,
        last_index = lists:max([Core#core.last_index | [Index || {Index, _Entry} <- Stored]])
    },
    {Accepted, lists:sort(maps:to_list(maps:from_list(Stored ++ Decided)))}.

%% A decided entry is never replaced. It is still acknowledged, because a
%% leader that has not learned that the index is decided needs the
%% acknowledgement. No entry is stored at an index that the snapshot covers.
%% Such an index is also decided. It has no entry in the log only because
%% the snapshot removed the entry.
acceptable_entries(Epoch, Entries, #core{log = Log, snapshot_index = SnapshotIndex}) ->
    [
        {Index, {Epoch, Value}}
     || {Index, Value} <- Entries, Index > SnapshotIndex, not is_learned(Index, Log)
    ].

%% TLA+ FollowerCommit. Starting from the first uncommitted index, this
%% function marks as decided every entry that the commit index of the leader
%% covers and that is from the epoch of the leader. The function stops at
%% the first index whose entry is not decided and is not from the epoch of
%% the leader.
mark(Index, LeaderCommit, Epoch, Log, Marked) when Index =< LeaderCommit ->
    case maps:get(Index, Log, none) of
        {learned, _Value} ->
            mark(Index + 1, LeaderCommit, Epoch, Log, Marked);
        {Accepted, Value} when Accepted =:= Epoch ->
            Entry = {learned, Value},
            mark(Index + 1, LeaderCommit, Epoch, Log#{Index := Entry}, [{Index, Entry} | Marked]);
        _ ->
            {Log, lists:reverse(Marked)}
    end;
mark(_Index, _LeaderCommit, _Epoch, Log, Marked) ->
    {Log, lists:reverse(Marked)}.

%% The promised epoch is written only when it has changed.
persist_accepted(Epoch, Promised, []) when Epoch > Promised ->
    [{persist, #{promised => Epoch}}];
persist_accepted(Epoch, Promised, Written) when Epoch > Promised ->
    [{persist, #{promised => Epoch, entries => Written}}];
persist_accepted(_Epoch, _Promised, []) ->
    [];
persist_accepted(_Epoch, _Promised, Written) ->
    [{persist, #{entries => Written}}].

accept(Epoch, Indexes, Stamp, Peer, Core = #core{role = leader, epoch = Mine}) when
    Epoch =:= Mine
->
    #core{acks = Acks, heard = Heard, lease = Lease} = Core,
    decide(Indexes, Core#core{
        acks = acknowledge(Indexes, Peer, Acks),
        heard = lists:usort([Peer | Heard]),
        lease = peace_core_lease:echoed(Peer, Stamp, Lease)
    });
accept(_Epoch, _Indexes, _Stamp, _Peer, Core) ->
    {Core, []}.

%% `peace_server' gives this server a message only if the message names the
%% incarnation of this server. The answer therefore shows that this
%% incarnation runs now.
challenged(Nonce, Peer, Core) ->
    {Core, [{send, Peer, #challenge_ok{nonce = Nonce}}]}.

%% The first clause: the entries have been removed. The state that the
%% entries produced is still held. The state as of the commit index serves
%% as well as the state as of the snapshot.
catchup(From, Peer, Core = #core{commit_index = Commit, snapshot_index = SnapshotIndex}) when
    From >= 1, From =< SnapshotIndex
->
    {Core, [{send, Peer, #install{index = Commit, snapshot = snapshot_contents(Core)}}]};
catchup(From, Peer, Core = #core{commit_index = Commit, log = Log}) when
    From >= 1, From =< Commit
->
    To = min(Commit, From + ?MAX_BATCH - 1),
    Entries = [{Index, value(Index, Log)} || Index <- lists:seq(From, To)],
    {Core, [{send, Peer, {learned, Entries}}]};
catchup(_From, _Peer, Core) ->
    {Core, []}.

%% TLA+ CatchUp.
install(Index, _Snapshot, Core = #core{commit_index = Commit}) when Index =< Commit ->
    {Core, []};
install(Index, Snapshot = {MachineState, Sessions, Config}, Core0) ->
    {Follower, Follow} = step_down_for_install(Core0),
    #core{log = Log, last_index = Last, configs = Configs} = Follower,
    Installed = Follower#core{
        machine_state = MachineState,
        sessions = Sessions,
        configs = peace_core_config:install(Index, Config, Configs),
        commit_index = Index,
        snapshot_index = Index,
        log = maps:filter(fun(LogIndex, _Entry) -> LogIndex > Index end, Log),
        last_index = max(Last, Index)
    },
    {Core, Applied} = peace_core_learner:advance(Installed),
    {Core, [{persist, #{snapshot => {Index, Snapshot}}}] ++ Follow ++ Applied}.

%% A leader cannot tell whether its own proposals below the index of the
%% snapshot are the values that were decided at those indexes. By the
%% argument at `step_down_on_conflict/2', this leader has been deposed.
step_down_for_install(Core = #core{role = leader}) ->
    follow(Core, undefined);
step_down_for_install(Core) ->
    {Core, []}.

%% TLA+ CatchUp.
learn(Entries, Peer, Core0 = #core{log = Log, snapshot_index = SnapshotIndex}) ->
    New = [
        {Index, {learned, Value}}
     || {Index, Value} <- Entries, Index > SnapshotIndex, not is_learned(Index, Log)
    ],
    {Follower, Follow} = step_down_on_conflict(New, Core0),
    Indexes = [Index || {Index, _Entry} <- New],
    Learned = (entries_written(New, Follower))#core{
        log = maps:merge(Log, maps:from_list(New)),
        last_index = lists:max([Follower#core.last_index | Indexes]),
        acks = maps:without(Indexes, Follower#core.acks)
    },
    {Core, Applied} = peace_core_learner:advance(Learned),
    More = next_batch_request(Entries, New, Peer, Core),
    {Core, persist_entries(New) ++ Follow ++ Applied ++ More}.

%% TLA+ Conflict. A leader should learn no value from a `learned' message
%% that the leader did not propose itself, for two reasons:
%%   - Every undecided index that the leader knows of holds a proposal of
%%     the leader.
%%   - A lower epoch cannot have decided an index beyond those indexes
%%     without the phase-one quorum of the leader having reported it.
%% Therefore a later epoch decided the index in both of these cases:
%%   - The index is decided with a value that differs from the proposal of
%%     the leader.
%%   - The index is decided and the leader has not proposed at it.
%% The commit index of the leader must not come to cover such an index
%% while followers still read the commit index as "the proposal of the
%% leader was decided". The leader also must not go on to propose at such
%% an index. The leader steps down.
step_down_on_conflict(New, Core = #core{role = leader, conflict_step_down = true}) ->
    case has_conflict(New, Core) of
        true ->
            follow(Core, undefined);
        false ->
            {Core, []}
    end;
step_down_on_conflict(_New, Core) ->
    {Core, []}.

has_conflict([], _Core) ->
    false;
has_conflict([{Index, {learned, Value}} | Rest], Core = #core{log = Log, epoch = Epoch}) ->
    maps:get(Index, Log, none) =/= {Epoch, Value} orelse has_conflict(Rest, Core).

%% A full batch means that the peer probably holds more decided entries.
%% This server asks for the next batch now and does not wait for the next
%% heartbeat. The request is sent only if the batch contained an entry that
%% this server did not hold, so that a repeated batch does not produce a
%% repeated request.
next_batch_request(Entries, New, Peer, #core{commit_index = Commit}) when
    length(Entries) >= ?MAX_BATCH, New =/= []
->
    [{send, Peer, #catchup{first_index = Commit + 1}}];
next_batch_request(_Entries, _New, _Peer, _Core) ->
    [].

%% @doc Proposes at the next index. `peace_core_membership' also calls this
%% function, to propose a configuration entry.
%%
%% TLA+ Propose for a new index, together with the Accept of the leader
%% itself. The leader holds the entry in its log from this point. The
%% leader counts its own acceptance only after the `stored' event.
%%
%% A leader that holds `max_pending' undecided values does not propose a
%% value from a client. It answers `{error, overloaded}'. The limit bounds
%% the memory that undecided values use and the time that a value waits.
-spec propose(from(), kind(), proposal(), core()) -> {core(), [effect()]}.
propose(From, Kind, Proposal, Core = #core{role = leader}) ->
    case is_overloaded(Proposal, Core) of
        true ->
            {Core, [{reply, From, {error, overloaded}}]};
        false ->
            propose_at_next_index(From, Kind, Proposal, Core)
    end;
propose(From, _Kind, _Proposal, Core = #core{leader = Leader}) ->
    {Core, [{reply, From, {error, {not_leader, address(Leader)}}}]}.

%% Whether a leader refuses a proposal because it holds `max_pending'
%% undecided values. Only a value or a query from a client is refused. A
%% configuration entry is proposed by the leader itself during a membership
%% change and is never refused.
is_overloaded({cfg, _Config}, _Core) ->
    false;
is_overloaded(_Proposal, #core{max_pending = infinity}) ->
    false;
is_overloaded(_Proposal, #core{acks = Acks, max_pending = Max}) ->
    map_size(Acks) >= Max.

propose_at_next_index(From, Kind, Proposal, Core = #core{epoch = Epoch, next_index = Index}) ->
    #core{log = Log, acks = Acks, pending = Pending} = Core,
    Tag = {Epoch, Index},
    Value = tagged_value(Proposal, Tag),
    Entry = {Epoch, Value},
    Proposed = (entries_written([{Index, Entry}], Core))#core{
        log = Log#{Index => Entry},
        last_index = Index,
        next_index = Index + 1,
        acks = Acks#{Index => []},
        pending = Pending#{Index => {Tag, From, Kind}}
    },
    send_proposal(Index, Value, Proposal, [{persist, #{entries => [{Index, Entry}]}}], Proposed).

tagged_value({usr, Value}, Tag) ->
    {'$usr', Tag, Value};
tagged_value({ses, Session, Value}, Tag) ->
    {'$ses', Tag, Session, Value};
tagged_value({cfg, Config}, Tag) ->
    {'$cfg', Tag, Config};
tagged_value(noop, Tag) ->
    {'$noop', Tag}.

%% The targets are taken from the configuration that is in force with this
%% entry in the log. Therefore a joint entry is sent to the servers that it
%% adds.
send_proposal(Index, Value, Proposal, Persist, Core0) ->
    {Decided, DecideEffects} = decide_after_proposal(Proposal, Index, Core0),
    {Core, Targets} = targets(Decided),
    #core{epoch = Epoch, commit_index = Commit, now = Now} = Core,
    Propose = #propose{epoch = Epoch, entries = [{Index, Value}], commit_index = Commit, stamp = Now},
    Proposals = [{send, Peer, Propose} || Peer <- Targets],
    {Core, Persist ++ DecideEffects ++ Proposals}.

%% A configuration entry changes the configuration in force, and with it the
%% phase-two quorums of every open index. Any other entry can make only its
%% own index decided.
decide_after_proposal({cfg, _Config}, _Index, Core) ->
    decide(Core);
decide_after_proposal(_Proposal, Index, Core) ->
    decide([Index], Core).

%% Returns the peers that a new proposal is sent to. By default these are
%% all peers. With `propose_to => quorum' these are the preferred peers. The
%% preferred peers are picked again if the configuration has changed so that
%% they are no longer all peers, or no longer form a phase-two quorum with
%% this server.
targets(Core = #core{propose_to_quorum = false}) ->
    {Core, peers(Core)};
targets(Core0 = #core{id = Id, preferred = Preferred}) ->
    case Preferred -- peers(Core0) =:= [] andalso is_phase_two_quorum([Id | Preferred], Core0) of
        true ->
            {Core0, Preferred};
        false ->
            Core = prefer(Core0),
            {Core, Core#core.preferred}
    end.

%% Picks the preferred peers again. Peers that have answered recently are
%% tried first. See `peace_core_config:smallest_phase_two_set/3'.
prefer(Core = #core{propose_to_quorum = false}) ->
    Core;
prefer(Core = #core{id = Id, heard = Heard, configs = Configs}) ->
    {Answering, Others} = lists:partition(fun(Peer) -> lists:member(Peer, Heard) end, peers(Core)),
    Smallest = peace_core_config:smallest_phase_two_set(Id, Answering ++ Others, Configs),
    Core#core{preferred = lists:sort(Smallest)}.

%% @doc The heartbeat of the leader. The leader sends the commit index to each
%% peer. To each peer that is not in `Quiet', the leader also sends the
%% undecided entries that the peer has not acknowledged.
-spec broadcast(core(), [peace:member()]) -> [effect()].
broadcast(Core = #core{epoch = Epoch, commit_index = Commit, acks = Acks, now = Now}, Quiet) ->
    Open = lists:sort(maps:to_list(Acks)),
    [
        {send, Peer, #propose{
            epoch = Epoch,
            entries = unacknowledged(Peer, Open, Quiet, Core),
            commit_index = Commit,
            stamp = Now
        }}
     || Peer <- peers(Core)
    ].

unacknowledged(Peer, Open, Quiet, #core{log = Log}) ->
    case lists:member(Peer, Quiet) of
        true ->
            [];
        false ->
            Entries = [
                {Index, value(Index, Log)}
             || {Index, Accepted} <- Open, not lists:member(Peer, Accepted)
            ],
            lists:sublist(Entries, ?MAX_BATCH)
    end.

%% Records that `Member' has accepted the indexes that are still undecided.
acknowledge([], _Member, Acks) ->
    Acks;
acknowledge([Index | Rest], Member, Acks) ->
    case Acks of
        #{Index := Accepted} ->
            acknowledge(Rest, Member, Acks#{Index := lists:usort([Member | Accepted])});
        _ ->
            acknowledge(Rest, Member, Acks)
    end.

%% TLA+ LeaderLearn. Every index that a phase-two quorum has accepted is
%% decided.
decide(Core = #core{role = leader, acks = Acks}) ->
    decide(maps:keys(Acks), Core).

%% The same as `decide/1', for the given indexes only. The caller passes the
%% indexes whose acknowledgements have changed. The cost of an event then
%% does not grow with the number of open indexes.
%%
%% The quorum is checked against the configuration in force now. It does not
%% matter which configuration was in force when the index was proposed. See
%% formal/Reconfig.tla, `LeaderLearn'.
decide(Indexes, Core0 = #core{role = leader, acks = Acks, log = Log}) ->
    case [Index || Index <- lists:usort(Indexes), is_accepted_by_quorum(Index, Core0)] of
        [] ->
            {Core0, []};
        Decided ->
            Entries = [{Index, {learned, value(Index, Log)}} || Index <- Decided],
            {Core, Applied} = peace_core_learner:advance(Core0#core{
                log = maps:merge(Log, maps:from_list(Entries)),
                acks = maps:without(Decided, Acks)
            }),
            {Core, [{persist, #{entries => Entries}} | Applied]}
    end.

is_accepted_by_quorum(Index, Core = #core{acks = Acks}) ->
    is_map_key(Index, Acks) andalso is_phase_two_quorum(maps:get(Index, Acks), Core).

%% @doc Returns this server to the follower role. Every caller that was waiting
%% on this server as leader is told that the outcome is unknown. A later
%% leader may still decide the value of such a caller.
-spec follow(core(), peace:member() | undefined) -> {core(), [effect()]}.
follow(Core0 = #core{role = Role}, Leader) ->
    Failed = leadership_lost_replies(Core0),
    {Core, Enter} = become(follower, Core0#core{
        leader = Leader,
        epoch = undefined,
        promises = #{},
        prevote = undefined,
        asked = [],
        change_caller = undefined,
        acks = #{},
        pending = #{},
        heard = [],
        lease = peace_core_lease:forget_echoes(Core0#core.lease),
        challenges = #{},
        verified = #{}
    }),
    {Core, Failed ++ Enter ++ cancel_heartbeat(Role) ++ [{timer, election, reset}]}.

leadership_lost_replies(#core{pending = Pending, change_caller = Caller}) ->
    Waiting = [
        {reply, From, {error, leadership_lost}}
     || {_Index, {_Tag, From, Kind}} <- lists:sort(maps:to_list(Pending)), Kind =/= silent
    ],
    Waiting ++ [{reply, Caller, {error, leadership_lost}} || Caller =/= undefined].

cancel_heartbeat(leader) ->
    [{timer, heartbeat, cancel}];
cancel_heartbeat(_Role) ->
    [].

become(Role, Core = #core{role = Current}) when Role =:= Current ->
    {Core, []};
become(Role, Core0) ->
    Core = Core0#core{role = Role},
    {Core, enter_effects(Core)}.

enter_effects(#core{machine = Machine, role = Role, machine_state = MachineState}) ->
    peace_core_learner:machine_effects(peace_machine:state_enter(Machine, Role, MachineState)).

-spec id(core()) -> peace:member().
id(#core{id = Id}) ->
    Id.

%% @doc Returns the address of a member. The address is the name and the
%% node, without the incarnation.
-spec address(peace:member() | undefined) -> peace:server_id() | undefined.
address(Member) ->
    peace_core_config:address(Member).

%% @doc Returns whether this server has a configuration.
-spec formed(core()) -> boolean().
formed(Core) ->
    members(Core) =/= [].

-spec role(core()) -> peace:role().
role(#core{role = Role}) ->
    Role.

-spec leader(core()) -> peace:member() | undefined.
leader(#core{leader = Leader}) ->
    Leader.

%% @doc Returns every member of the configuration in force. During a
%% configuration change, this is every member of both configurations.
-spec members(core()) -> [peace:member()].
members(#core{configs = Configs}) ->
    peace_core_config:members(Configs).

%% @doc The configuration in force.
-spec config(core()) -> config().
config(#core{configs = Configs}) ->
    peace_core_config:in_force(Configs).

-spec promised(core()) -> peace:epoch().
promised(#core{promised = Promised}) ->
    Promised.

-spec commit_index(core()) -> non_neg_integer().
commit_index(#core{commit_index = Commit}) ->
    Commit.

-spec last_index(core()) -> non_neg_integer().
last_index(#core{last_index = Last}) ->
    Last.

-spec machine_state(core()) -> peace_machine:state().
machine_state(#core{machine_state = MachineState}) ->
    MachineState.

%% @doc Returns the log as it should be in storage. The log holds every
%% entry that this server holds. Each entry has the epoch that it was
%% accepted in, or `learned'.
-spec log(core()) -> #{peace:index() => entry()}.
log(#core{log = Log}) ->
    Log.

%% @doc Returns the index of the snapshot of this server. The server holds
%% no log entry at or below this index. Returns 0 if the server has no
%% snapshot.
-spec snapshot_index(core()) -> non_neg_integer().
snapshot_index(#core{snapshot_index = SnapshotIndex}) ->
    SnapshotIndex.

%% @doc Returns every entry that this server knows to be decided and still
%% holds, whether the entry is applied or not. Each entry is returned as
%% `{usr, Value}' for a user value, `{cfg, Config}' for a configuration
%% entry, or `noop'.
-spec learned(core()) ->
    #{peace:index() => {usr, peace_machine:value()} | {cfg, config()} | noop}.
learned(#core{log = Log}) ->
    maps:filtermap(fun decided_value/2, Log).

decided_value(_Index, {learned, {'$usr', _Tag, Value}}) ->
    {true, {usr, Value}};
decided_value(_Index, {learned, {'$ses', _Tag, _Session, Value}}) ->
    {true, {usr, Value}};
decided_value(_Index, {learned, {'$noop', _Tag}}) ->
    {true, noop};
decided_value(_Index, {learned, {'$cfg', _Tag, Config}}) ->
    {true, {cfg, Config}};
decided_value(_Index, _Undecided) ->
    false.

%% @doc Returns the configuration that this server has applied, with the
%% index of the entry or of the snapshot from which the server has it.
-spec applied_config(core()) -> {non_neg_integer(), config()}.
applied_config(#core{configs = Configs}) ->
    peace_core_config:applied_at(Configs).

-spec overview(core()) -> map().
overview(Core = #core{}) ->
    #{
        id => address(Core#core.id),
        member => Core#core.id,
        role => Core#core.role,
        passive => Core#core.passive,
        gated => Core#core.gated,
        leader => address(Core#core.leader),
        members => lists:usort([address(Member) || Member <- members(Core)]),
        config => config(Core),
        promised => Core#core.promised,
        epoch => Core#core.epoch,
        commit_index => Core#core.commit_index,
        snapshot_index => Core#core.snapshot_index,
        propose_to => propose_to(Core),
        preferred => Core#core.preferred,
        sessions => maps:size(Core#core.sessions),
        last_index => Core#core.last_index,
        undecided => maps:size(Core#core.acks),
        verified => lists:sort(maps:values(Core#core.verified)),
        pending => maps:size(Core#core.pending),
        machine_state => Core#core.machine_state
    }.

propose_to(#core{propose_to_quorum = true}) ->
    quorum;
propose_to(#core{propose_to_quorum = false}) ->
    all.

%% @doc Returns the `stored' events for a storage write that has returned.
%% The write of a server contains a proposal of that server exactly when the
%% epoch of the entry names the server.
-spec stored_events(peace:member(), peace_storage:batch()) -> [event()].
stored_events(Id, Batch) ->
    ByEpoch = own_proposals(maps:get(entries, Batch, []), Id, #{}),
    Sorted = lists:sort(maps:to_list(ByEpoch)),
    [{stored, Epoch, lists:reverse(Indexes)} || {Epoch, Indexes} <- Sorted].

own_proposals([], _Id, ByEpoch) ->
    ByEpoch;
own_proposals([{Index, {Epoch = {_Round, Owner}, _Value}} | Rest], Id, ByEpoch) when Owner =:= Id ->
    Indexes = maps:get(Epoch, ByEpoch, []),
    own_proposals(Rest, Id, ByEpoch#{Epoch => [Index | Indexes]});
own_proposals([_Entry | Rest], Id, ByEpoch) ->
    own_proposals(Rest, Id, ByEpoch).

%% Whether a server sends no message of the protocol: the server is passive
%% or its gate is closed. See "A passive server".
is_silent(#core{passive = Passive, gated = Gated}) ->
    Passive orelse Gated.

%% Whether this server may start a campaign: no lease binds it, and it is
%% electable.
may_campaign(Core) ->
    not fenced(Core) andalso is_electable(Core).

%% A server campaigns only if it is a member and it has applied a
%% configuration. A candidate needs a phase-one quorum of the configuration
%% that it has applied. A server that has applied no configuration does not
%% know which configuration was in force for the first index. A passive
%% server does not campaign.
is_electable(Core = #core{id = Id, configs = Configs}) ->
    not is_silent(Core) andalso lists:member(Id, members(Core)) andalso
        peace_core_config:has_applied(Configs).

%% Whether this server is bound by a lease to the leader that it last
%% accepted from.
fenced(#core{now = Now, lease = Lease}) ->
    peace_core_lease:is_bound(Now, Lease).

%% An epoch higher than every epoch that this server has promised or seen.
next_epoch(#core{id = Id, promised = Promised, seen = Seen}) ->
    {Round, _Owner} = max(Promised, Seen),
    {Round + 1, Id}.

peers(Core = #core{id = Id}) ->
    members(Core) -- [Id].

is_phase_one_quorum(Set, #core{configs = Configs}) ->
    peace_core_config:is_phase_one_quorum(Set, Configs).

is_phase_two_quorum(Set, #core{configs = Configs}) ->
    peace_core_config:is_phase_two_quorum(Set, Configs).

%% The catchup is sent when the leader has decided indexes that this server
%% cannot mark as decided from its own log. The entries at those indexes are
%% missing, or they are from an older epoch.
catchup_request(Peer, LeaderCommit, #core{commit_index = Commit}) when Commit < LeaderCommit ->
    [{send, Peer, #catchup{first_index = Commit + 1}}];
catchup_request(_Peer, _LeaderCommit, _Core) ->
    [].

%% Updates the configurations to match the entries that are written to the
%% log.
entries_written(Entries, Core = #core{configs = Configs}) ->
    Core#core{configs = peace_core_config:entries_written(Entries, Configs)}.

persist_entries([]) ->
    [];
persist_entries(Entries) ->
    [{persist, #{entries => Entries}}].

snapshot_contents(#core{machine_state = MachineState, sessions = Sessions, configs = Configs}) ->
    {MachineState, Sessions, peace_core_config:applied(Configs)}.

entries_from(From, Log) ->
    lists:sort([
        {Index, Epoch, Value}
     || {Index, {Epoch, Value}} <- maps:to_list(Log), Index >= From
    ]).

is_learned(Index, Log) ->
    case Log of
        #{Index := {learned, _Value}} ->
            true;
        _ ->
            false
    end.

value(Index, Log) ->
    {_Epoch, Value} = maps:get(Index, Log),
    Value.
