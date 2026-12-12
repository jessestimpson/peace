%% The state of a server. `peace_core' and the modules that hold parts of
%% the protocol share this record: `peace_core_membership' and
%% `peace_core_learner'. No other module includes this file. The section
%% names in the comments refer to the documentation of `peace_core'.
-include("peace.hrl").

-record(core, {
    id :: peace:member(),
    %% Durable. The stored identity of this server and the configuration
    %% that formed its cluster. See `peace_storage:meta()'.
    meta = #{} :: map(),
    %% The addresses that this server sends a replace request to while it
    %% has no configuration. See "Member identity".
    rejoin = [] :: [peace:server_id()],
    %% Whether this server is passive. See "A passive server".
    passive = false :: boolean(),
    %% Whether the gate of this server is closed. A server whose gate is
    %% closed behaves as a passive server. See "A passive server".
    gated = false :: boolean(),
    %% Leader: `challenges' holds the challenge that was sent to each server
    %% that asked to replace a member. `verified' holds, for each address,
    %% the last server that answered its challenge. `challenge_count' counts
    %% the challenges of this leader.
    challenges = #{} :: #{peace:member() => peace_core:nonce()},
    verified = #{} :: #{peace:server_id() => peace:member()},
    challenge_count = 0 :: non_neg_integer(),
    %% Whether a leader sends a challenge before it replaces a member. This
    %% field is false only in tests that show why the challenge is needed.
    use_challenge = true :: boolean(),
    %% False only in a test build with the planted bug
    %% `unsafe_no_config_request'. See "A founder without a configuration".
    config_request = true :: boolean(),
    %% Whether a machine state that forms a cluster is the state as of
    %% index 1. This field is false only in tests that show why the index
    %% is needed. The state is then the state as of index 0.
    base_index = true :: boolean(),
    %% Whether `peace_core_membership:form/4' validates the quorum system. This field is false
    %% only in tests that form a cluster with an unsafe quorum system.
    quorum_check = true :: boolean(),
    %% The configuration that this server has applied and the configuration
    %% entries in the log. See "Membership".
    configs :: peace_core_config:configs(),
    %% Leader: the caller that asked for the configuration change that is
    %% in progress.
    change_caller :: peace_core:from() | undefined,
    %% Whether a configuration change goes through a joint configuration.
    %% This field is false only in tests that show why the joint
    %% configuration is needed.
    use_joint = true :: boolean(),
    %% Whether the values of one client are applied in the order of their
    %% sequence numbers. This field is false only in tests that show why the
    %% order is needed.
    session_order = true :: boolean(),
    %% Candidate: the servers that it has sent a prepare to.
    asked = [] :: [peace:member()],
    machine :: peace_machine:machine(),
    machine_state :: peace_machine:state(),
    role = follower :: peace:role(),
    leader :: peace:member() | undefined,
    %% Durable. The highest epoch promised. This field is TLA+ `promised'.
    promised = ?NO_EPOCH :: peace:epoch(),
    %% The highest epoch that this server has seen from any source. The
    %% next campaign uses an epoch higher than this epoch.
    seen = ?NO_EPOCH :: peace:epoch(),
    %% Durable. This field is TLA+ `accepted'.
    log = #{} :: #{peace:index() => peace_core:entry()},
    last_index = 0 :: non_neg_integer(),
    %% Every index up to and including this index is decided and applied.
    commit_index = 0 :: non_neg_integer(),
    %% Durable. The log holds no entry at or below this index.
    snapshot_index = 0 :: non_neg_integer(),
    snapshot_interval :: pos_integer() | infinity,
    %% The offset of the snapshots of this server. See "Snapshots".
    snapshot_offset = 0 :: non_neg_integer(),
    %% The number of undecided values that a leader holds before it refuses
    %% a value from a client. See `propose/4'.
    max_pending :: pos_integer() | infinity,
    sessions = #{} :: peace_core_sessions:table(),
    max_sessions :: pos_integer(),
    session_window :: pos_integer(),
    %% Candidate and leader: the epoch that this server is running.
    epoch :: peace:epoch() | undefined,
    %% Candidate: `first_asked' is the first index that it asked about.
    %% `promises' holds the promises received so far.
    first_asked = 1 :: peace:index(),
    promises = #{} :: #{peace:member() => [peace_core:report()]},
    %% Follower during a pre-vote: the epoch that it would use, and the
    %% servers that have answered that they would promise that epoch.
    prevote :: {peace:epoch(), [peace:member()]} | undefined,
    %% Leader: the servers that have answered since the election timer last
    %% fired.
    heard = [] :: [peace:member()],
    %% Leader, when proposing to a quorum: `preferred' holds the peers that
    %% new proposals are sent to. `waiting' holds the indexes that were
    %% already undecided at the last heartbeat.
    propose_to_quorum = false :: boolean(),
    preferred = [] :: [peace:member()],
    waiting = [] :: [peace:index()],
    %% Leader: `next_index' is the next free index. `acks' holds, for each
    %% undecided index, the servers that have accepted it. `pending' holds,
    %% for each index, the caller that is waiting for it.
    next_index = 1 :: peace:index(),
    acks = #{} :: #{peace:index() => [peace:member()]},
    pending = #{} :: #{peace:index() => {peace_core:tag(), peace_core:from(), peace_core:kind()}},
    %% Whether a leader steps down when it learns a decided value that
    %% differs from its own proposal. This field is false only in tests
    %% that show why the step-down is needed.
    conflict_step_down = true :: boolean(),
    %% Whether a candidate that is behind the snapshot of an acceptor
    %% abandons its campaign. This field is false only in tests that show
    %% why the guard is needed.
    snapshot_guard = true :: boolean(),
    %% The clock reading, in milliseconds, at the event being handled.
    now = 0 :: integer(),
    %% See "Read leases".
    lease :: peace_core_lease:lease(),
    %% Leader: the last index that the phase one of this leader recovered.
    barrier = 0 :: non_neg_integer()
}).
