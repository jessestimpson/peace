%% This module is the eta harness for a peace cluster. The harness starts the
%% cluster, runs a workload of client operations and faults against the
%% cluster, and checks invariants on the cluster.
%%
%% == Simulated system ==
%%
%% The harness starts `servers' (default 3) peace servers on one VM.
%%
%% <ul>
%% <li>Each server is a `gen_server' that the scheduler steps.</li>
%% <li>Each server runs on a separate simulated node.</li>
%% <li>The election timers and the heartbeat timers run on the virtual
%%   clock.</li>
%% <li>Every message between servers goes through `eta_net'. The network
%%   policy of the run may drop or delay a message.</li>
%% <li>All clients share one additional node.</li>
%% <li>The storage of each server is `peace_dst_storage', an ETS table that
%%   the harness owns. A server that is killed and then restarted therefore
%%   reads back the promise and the log that the server wrote before the
%%   kill.</li>
%% </ul>
%%
%% This is the fault model that `formal/FlexiblePaxos.tla' assumes:
%%
%% <ul>
%% <li>Messages are lost.</li>
%% <li>Messages are in effect duplicated, because servers retransmit.</li>
%% <li>Messages are delayed.</li>
%% <li>Servers stop, and restart with their durable state.</li>
%% </ul>
%%
%% == Workload ==
%%
%% Clients submit values and linearizable reads. When `faults' is on, the
%% workload also contains these fault operations:
%%
%% <ul>
%% <li>cut one server off from the other servers;</li>
%% <li>heal every cut;</li>
%% <li>kill a server;</li>
%% <li>restart a server.</li>
%% </ul>
%%
%% The harness generates a fault in the same way as any other operation. The
%% seed therefore determines the position of each fault in the run. Each
%% fault is recorded in the trace, and a replay of the trace repeats the
%% fault.
%%
%% == Invariants ==
%%
%% The harness checks these invariants after every step:
%%
%% <ul>
%% <li>`storage_matches_memory' - the promise, the accepted entries and the
%%   snapshot index that a server holds in memory are equal to the promise,
%%   the entries and the snapshot index on the disk of that server, after
%%   the writes that the server has sent to its storage process and that
%%   have not returned are applied to the disk. This invariant checks, from
%%   outside the server, that the server has sent a write for every change
%%   to its durable state.</li>
%% <li>`promise_never_regresses' - the durable promise of a server never
%%   decreases.</li>
%% <li>`agreement' - no index is decided with two different values, by any
%%   server, at any time in the run. This is TLA+ `LearnedAgree'.</li>
%% <li>`applied_matches_decided' - the machine of a server has applied
%%   exactly the decided log up to the commit index of the server, in order,
%%   and has applied the value of each session once. The decided log is a
%%   record that the harness keeps. A server that received a snapshot is
%%   therefore checked against the same record as a server that applied
%%   every entry.</li>
%% <li>`acknowledged_is_decided' - when a client receives `{ok, Index}', the
%%   value of that client is decided at that index.</li>
%% <li>`applied_once' - no machine has applied a value twice, regardless of
%%   how many indexes hold the value because of client retries.</li>
%% <li>`session_order' - every machine has applied the values of each
%%   session process in the order in which the client submitted them, with
%%   no value left out. This invariant applies to the clients of
%%   `retry => pipeline'.</li>
%% <li>`linearizable_read' - a consistent query returns a prefix of the
%%   decided log, and the prefix contains every value that was acknowledged
%%   before the query was issued.</li>
%% </ul>
%%
%% At the end of a run with `converge' on, the harness also checks that:
%%
%% <ul>
%% <li>every server has applied the same indexes and has the same state;</li>
%% <li>at least one value was acknowledged.</li>
%% </ul>
%%
%% Servers take a snapshot every few indexes. Every run therefore includes
%% log truncation, recovery from a snapshot, and catch-up from a snapshot
%% that another server sends. A server sends a snapshot in chunks of 48
%% bytes, so the faults of a run also occur between the chunks of a
%% snapshot.
%%
%% Clients submit values under a session. A client retries a request when the
%% outcome of the request is unknown.
%%
%% `retry => pipeline' replaces the client of a value. The client starts a
%% session process (`peace_session') and submits three values, which are
%% undecided at the same time. See `peace_dst_client:pipeline/3'.
%%
%% == Membership ==
%%
%% With `reconfigure' on, the first three servers are the initial members of
%% the cluster. The remaining servers run outside the cluster and wait for
%% messages from the cluster.
%%
%% The workload has one additional operation. The operation asks the current
%% leader to change to another configuration from a fixed list. Compared
%% with the current configuration, a configuration in the list can have:
%%
%% <ul>
%% <li>different members;</li>
%% <li>more members;</li>
%% <li>fewer members;</li>
%% <li>no member in common;</li>
%% <li>a different quorum system.</li>
%% </ul>
%%
%% The harness checks every invariant above in the same way, across every
%% configuration that the run uses. The convergence check applies to the
%% members of the last configuration.
%%
%% == Disks and clocks ==
%%
%% `disk => dets' runs the shipped `peace_storage_dets' backend behind the
%% disk of the simulation. See `peace_dst_storage'.
%%
%% `disk => wal' runs the shipped `peace_storage_wal' backend in the same
%% way. A run with `disk => wal' must also set the eta run option
%% `disk => true'. That option starts the simulated disk of eta
%% (`eta_disk'). When the node of a server is killed, the simulated disk
%% loses the file data and the directory operations that the server did not
%% sync. The dets backend runs on `eta_dets', which loses nothing.
%%
%% `disk_errors => P', with `disk => wal', makes each write, sync and rename
%% of a file fail with the probability P. The failures are those of `error_p'
%% of `eta_disk'. A failed write stores a part of the data. A failed sync
%% drops the data that was not durable: a reader still sees the data, and a
%% later sync returns `ok' and does not make the data durable. This is the
%% value `drop' of `failed_sync' of `eta_disk'. A server whose
%% storage fails stops. Its node continues to run, so the files keep the data
%% that was not synced. The operation `{restart, I}' starts the first server
%% at or after `I' that does not run. A restart and a later crash of the node
%% therefore test that a server recovers only durable data.
%%
%% `clock_drift => P' makes the clocks of two servers in every three run P
%% per cent fast. Clock drift affects only read leases. A lease allows for a
%% drift of one tenth. When the drift is far enough beyond one tenth, a read
%% returns stale state.
%%
%% == Client history ==
%%
%% `history => Table' copies the client history of the run into the ETS
%% table `Table' when the run ends. The caller creates the table and owns
%% it. `peace_dst_history' describes the history. `make porcupine' checks
%% the histories with Porcupine.
%%
%% == Trace validation ==
%%
%% `trace => Table' records every step of every server's core in the ETS
%% table `Table'. The caller creates the table and owns it, so the table
%% still exists after the run. Each server is given a `test_tracer' function
%% that appends one row per step: the step number, the server id, the event,
%% the durable state before and after, and the messages sent.
%% `peace_dst_trace' converts the rows into actions of
%% `formal/FlexiblePaxos.tla', and `peace_dst_trace_tests' runs TLC on them.
%%
%% == Storage loss ==
%%
%% With `storage_loss' on, the disk of a server is empty after every
%% restart. A restarted server therefore has a new incarnation and no
%% configuration. Every server is started with `rejoin', so the restarted
%% server asks the cluster to replace the member that it was. See "Member
%% identity" in `peace_server'.
%%
%% With `supplied_incarnations' also on, the storage backend supplies the
%% incarnation of each server, and a server does not create random bytes.
%%
%% The `rumour' operation of such a run delivers a replace request of an
%% incarnation that no longer runs, when one exists. The message represents
%% a request that was delayed in the network.
%%
%% The invariant `replacement_is_live' applies to every run. A leader
%% holds a server as verified only if the server ran at some time after
%% the leader became leader.
%%
%% == Gates and passive servers ==
%%
%% With `gates' on, every server has a gate, and the workload has two more
%% operations:
%%
%% <ul>
%% <li>`{close_gate, I}' - the harness closes the gate of a server.</li>
%% <li>`open_gates' - the harness opens every gate.</li>
%% </ul>
%%
%% With `passive' on, a server that is started after the cluster was formed
%% is passive, and the workload has one more operation:
%%
%% <ul>
%% <li>`{activate, I}' - a client activates a server.</li>
%% </ul>
%%
%% A server that restarts recovers its stored state, so a passive server of
%% such a run is a member of the cluster that sends no message of the
%% protocol. A server that was activated is not passive after a later
%% restart, because the activation is stored.
%%
%% The invariant `silent_accepts_nothing' applies to every run. While the
%% gate of a server is closed, and while a server is passive, the promise of
%% the server does not change and the server accepts no entry. The server
%% may learn decided entries.
%%
%% == Formation with a machine state ==
%%
%% `seeded => all' forms the cluster with a machine state on every founder.
%% `seeded => first' forms the cluster with a machine state on the first
%% founder only. The other founders have no configuration, and receive the
%% configuration and the machine state from the leader. The machine state
%% holds one value at index 1. The record of decided values that the
%% harness keeps has that value at index 1, so `applied_matches_decided'
%% requires every server to hold it.
%%
%% == Upgrade ==
%%
%% With `upgrade' on, the harness upgrades the cluster while it runs. Each
%% server has a level, which stands for a version of peace. A server of
%% level `L' handles the message versions from `max(1, L)' to `L + 1'. See
%% `peace_wire'. Every server starts at level 0, which has the range of
%% this version of peace. The levels of two servers differ by at most 1,
%% as in an upgrade that is finished before the next upgrade starts. The
%% workload has two more operations:
%%
%% <ul>
%% <li>`{upgrade, I}' - the harness kills a server and starts it again one
%%   level higher, if no other server is then more than one level
%%   lower.</li>
%% <li>`{rollback, I}' - the harness kills a server and starts it again one
%%   level lower, if no other server is then more than one level
%%   higher.</li>
%% </ul>
%%
%% A server can be killed before the write of the configuration that forms
%% the cluster returns. See "A founder without a configuration" in
%% `peace_core'.
%%
%% The runs keep every invariant. A run with `converge' also shows that
%% servers of two levels exchange messages, because the servers of the
%% lower level hold every decided value at the end of the run.
%%
%% == Formation ==
%%
%% The first operation of a run starts every server. The second operation
%% forms the cluster of the founders. See `peace_dst_client:form/3'.
%%
%% == Planted bugs ==
%%
%% `mode' selects one planted bug. The suite uses the planted bugs to show
%% that each check can fail:
%%
%% <ul>
%% <li>`unsafe_quorums' - the quorum system is `{counting, 2, 1}' over three
%%   servers, and the quorum validation of the server is switched off. These
%%   are the same constants as `formal/FPaxosUnsafeQuorums.cfg'.</li>
%% <li>`amnesia' - the disk of a server is empty after a restart, and the
%%   server has the same incarnation as before. The server answers as the
%%   member that it was, without its promises.</li>
%% <li>`no_challenge' - with `storage_loss', a leader accepts a replace
%%   request without a challenge. A request of an incarnation that no
%%   longer runs then replaces a member. This mode shows that
%%   `replacement_is_live' can fail.</li>
%% <li>`lossy_disk' - with `disk => dets', the dets backend runs behind a
%%   layer that does not write promises. This mode shows that
%%   `disk_recovers' can fail.</li>
%% <li>`unsynced_wal' - with `disk => wal', the write-ahead log backend
%%   never syncs. See `peace_dst_nosync_io'. This mode shows that
%%   `disk_recovers' can fail when a kill loses unsynced data.</li>
%% <li>`ignored_sync_errors' - with `disk => wal' and `disk_errors', the
%%   write-ahead log backend continues after a failed sync. See
%%   `peace_dst_ignored_sync_io'. This mode shows that `disk_recovers' can
%%   fail when a sync fails.</li>
%% <li>`no_snapshot_guard' - a candidate becomes leader on a promise from an
%%   acceptor that has dropped indexes that the candidate never learned.
%%   This is the same change as `formal/FPaxosNoSnapshotGuard.cfg'.</li>
%% <li>`no_joint' - a membership change goes directly to the new
%%   configuration. This is the same change as
%%   `formal/ReconfigNoJoint.cfg'.</li>
%% <li>`no_lease_fence' - with read leases on, servers promise other epochs
%%   while a leader still relies on those servers for its lease, and a
%%   deposed leader answers a read from the stale state of that leader.</li>
%% <li>`bare_retries' - clients retry without a session, and a value is
%%   applied twice. This mode is not a bug in peace. This mode shows that
%%   `applied_once' can fail.</li>
%% <li>`unordered_sessions' - with `retry => pipeline', a server applies a
%%   value of a session although the value with the previous sequence number
%%   is not applied. This mode shows that `session_order' can fail.</li>
%% <li>`gate_ignored' - with `gates', the servers are started without a
%%   gate, and the harness closes gates as before. This mode shows that
%%   `silent_accepts_nothing' can fail.</li>
%% <li>`passive_ignored' - with `passive', a server that restarts is started
%%   without `passive', and the harness expects it to be passive. This mode
%%   shows that `silent_accepts_nothing' can fail.</li>
%% <li>`no_base_index' - with `seeded', a machine state that forms a cluster
%%   is the state as of index 0 and not as of index 1. A value is then
%%   decided at index 1, and a server that joins later applies that value
%%   to the result of `init/1' of the machine.</li>
%% <li>`send_latest' - with `upgrade', a server sends every message in the
%%   latest version that the server handles. A server of a lower level
%%   drops those messages. This mode shows that the convergence check of a
%%   run with `upgrade' can fail.</li>
%% <li>`no_config_request' - with `upgrade', a founder that has not stored
%%   the configuration that forms the cluster does not ask the leader for
%%   it. A founder that is killed before the write of the configuration
%%   returns then never holds a configuration. This mode shows that the
%%   convergence check can fail for that reason.</li>
%% <li>`no_conflict_step_down' - a leader learns that an index was decided
%%   with a value other than the value that the leader proposed, and the
%%   leader continues to lead. This is the same change as
%%   `formal/FPaxosNoConflictStepDown.cfg'.</li>
%% </ul>
%%
%% == Churn ==
%%
%% With `churn' on, the workload tests leadership changes instead of
%% durability. The workload generates neither `{crash, I}' nor
%% `{restart, I}'. It generates three additional operations in their place:
%%
%% <ul>
%% <li>`{elect, I}' - the harness tells a server that the election timeout
%%   of the server has fired, although the timeout has not fired. Any server
%%   may suspect its leader at any time.</li>
%% <li>`{split, I, J}' - the harness cuts two servers off together from the
%%   other servers. A leader can then keep one follower while another server
%%   becomes leader, and neither the first leader nor that follower receives
%%   a message about the new leader.</li>
%% <li>`{rumour, I}' - a server receives a `learned' message for the latest
%%   indexes that any server has decided. The message is delivered
%%   regardless of any cut. The message represents an answer to a catch-up
%%   request that was sent long before and arrives only now. The message
%%   corresponds to the TLA+ `CatchUp' action, which the model allows for
%%   any server at any time. The network policy alone almost never produces
%%   this message, because a server that becomes leader sends catch-up
%%   requests only while that server is still a follower.</li>
%% </ul>
%%
%% Together, the three operations reach the stale-leader hazard that
%% `ConflictStepDown' in the model guards against. Random loss and delay did
%% not reach this hazard in thousands of runs.
-module(peace_dst).

-behaviour(eta_harness).

-export([
    init/2,
    processes/1,
    generate/2,
    execute/2,
    check/1,
    check_final/2,
    settle_done/1,
    terminate/1,
    describe/1,
    describe_op/1
]).
-export([stats/0, reset_stats/0, id/1, bump/1, gate_open/2]).

-define(STATS, peace_dst_stats).

%% ---------------------------------------------------------------------------
%% eta_harness
%% ---------------------------------------------------------------------------

init(_Seed, Config) ->
    N = maps:get(servers, Config, 3),
    Mode = maps:get(mode, Config, correct),
    %% The modules in dst/ are not part of the peace application, so
    %% `preload => [peace]' does not load them. The harness loads them here.
    %% Loading a module during a run would make a call to the code server,
    %% and the scheduler does not control the code server.
    [{module, M} = code:ensure_loaded(M) || M <- [peace_dst_client, peace_dst_machine, peace_dst_storage, peace_dst_lossy_disk, peace_dst_nosync_io, peace_dst_ignored_sync_io, peace_dst_trace, peace_dst_history]],
    %% The table is an `ordered_set', so that reading the disk of one server
    %% is a range read and not a scan of the whole table.
    Tab = ets:new(peace_dst, [public, ordered_set]),
    Ids = [id(I) || I <- lists:seq(1, N)],
    Reconfigure = maps:get(reconfigure, Config, false),
    %% `Founders' are the initial members of the cluster. The other servers
    %% are configured with the same list of members, and wait.
    Founders =
        case Reconfigure of
            true -> lists:sublist(Ids, 3);
            false -> Ids
        end,
    Configs = maps:from_list([
        {I, server_config(I, lists:nth(I, Ids), Founders, Mode, Tab, Config)}
     || I <- lists:seq(1, N)
    ]),
    Seeded =
        case {Mode, maps:get(seeded, Config, false)} of
            {no_base_index, _} -> {first, [{1, seed}]};
            {_, false} -> false;
            {_, Which} -> {Which, [{1, seed}]}
        end,
    %% The value of the machine state that forms the cluster is decided at
    %% index 1, as far as the record of the harness is concerned.
    _ = [ets:insert(Tab, {{decided, 1}, {'$usr', none, seed}}) || Seeded =/= false],
    ok = clear_leftovers(N),
    ok = clear_disk(),
    %% No server is started here. The first operation of every run is
    %% `boot', which starts every server. See `generate/2'. A server starts its
    %% storage process from `init/1'. A start from this function would wait
    %% on that child process, which the scheduler does not release before
    %% the run begins.
    %%
    %% Each server has its own simulated node, as in a deployment. The
    %% restarter process of a server is placed on the node, and the server
    %% and its storage process inherit the node. Placement defines the
    %% effect of each fault:
    %%   - A cut is between nodes, so a cut stays in place when a server
    %%     restarts.
    %%   - A kill stops every process on the node.
    %% Placing no process on a node creates the node.
    [ok = eta_net:place(node_name(I), []) || I <- lists:seq(1, N)],
    %% All server nodes are connected to each other at the start, as the
    %% nodes of a cluster are immediately after boot.
    [
        true = eta_net:with_node(node_name(I), fun() -> eta_net:connect_node(node_name(J)) end)
     || I <- lists:seq(1, N), J <- lists:seq(1, N), I < J
    ],
    {ok, #{
        tab => Tab,
        n => N,
        ids => Ids,
        founders => Founders,
        quorum =>
            case Mode of
                unsafe_quorums -> {counting, 2, 1};
                _ -> maps:get(quorum, Config, majority)
            end,
        formed => false,
        seeded => Seeded,
        gates => Mode =:= gate_ignored orelse maps:get(gates, Config, false),
        passive => Mode =:= passive_ignored orelse maps:get(passive, Config, false),
        upgrade => Mode =:= send_latest orelse Mode =:= no_config_request orelse maps:get(upgrade, Config, false),
        mode => Mode,
        storage_loss => storage_loss(Mode, Config),
        disk_errors => maps:get(disk_errors, Config, 0.0),
        configs => Configs,
        faults => maps:get(faults, Config, true),
        churn => maps:get(churn, Config, false),
        reconfigure => Reconfigure,
        retry =>
            case Mode of
                bare_retries -> bare;
                unordered_sessions -> pipeline;
                _ -> maps:get(retry, Config, session)
            end,
        converge => maps:get(converge, Config, false),
        %% `lost_reply' runs one client whose first reply is lost. See
        %% `peace_dst_tests:lost_reply/2'. Other values select the random
        %% workload.
        workload => maps:get(workload, Config, random),
        %% A table that receives the client history when the run ends, or
        %% `undefined'. See `peace_dst_history'.
        history => maps:get(history, Config, undefined),
        %% `ops' lists every process that the run has started through
        %% `spawn_op/3', oldest first. These are the processes of the value,
        %% query, reconfigure, elect and rumour operations.
        ops => [],
        %% `sups' lists every restarter process, oldest first. A restarter
        %% stays alive for as long as the server that the restarter started.
        %% The restarter is linked to that server, as a supervisor is.
        sups => [],
        %% `pipes' lists every client of `retry => pipeline', oldest first,
        %% with the number of the client. Such a client stays alive after
        %% it has recorded its results. See `peace_dst_client:pipeline/3'.
        pipes => [],
        %% Whether the run has started the servers. See `generate/2'.
        booted => false,
        clients => 0
    }}.

%% Describes the workload of a run for a page of `eta_explore'. The key
%% `workload' of the config names a workload that has its own description.
%% `peace_dst_tests:happy_path/1' sets it.
describe(Config = #{workload := happy_path}) ->
    #{
        title => <<"Happy path">>,
        text =>
            <<
                "3 servers form a cluster and elect a leader. 3 clients then run one at a time. Each "
                "client submits a value or reads the decided log. Operations do not overlap. No network "
                "faults, no server failures. Invariants are checked after every step. At the end, every "
                "server must have applied the same values."
            >>,
        facts => facts(Config)
    };
describe(Config = #{workload := lost_reply}) ->
    Retry =
        case maps:get(mode, Config, correct) of
            bare_retries ->
                <<
                    "The client retries without a session, so the leader applies the value a second time. "
                    "Planted bug: bare_retries. Expect applied_once to fail."
                >>;
            _ ->
                <<"The client retries under its session, so the leader answers the retry without applying the value again.">>
        end,
    #{
        title => <<"Lost reply">>,
        text => <<
            "3 servers form a cluster and elect a leader. One client submits one value to server 1. "
            "The network drops the first reply from server 1 to the client, so the call times out "
            "and the client retries. ",
            Retry/binary,
            " Invariants are checked after every step."
        >>,
        facts => facts(Config)
    };
describe(Config) ->
    Mode = maps:get(mode, Config, correct),
    #{
        title => title(Mode),
        text => iolist_to_binary(lists:join(" ", [S || S <- sentences(Config), S =/= <<>>])),
        facts => facts(Config)
    }.

title(correct) -> <<"peace simulation">>;
title(Mode) -> <<"Planted bug: ", (atom_to_binary(Mode))/binary>>.

sentences(Config) ->
    N = maps:get(servers, Config, 3),
    [
        iolist_to_binary(io_lib:format("~b servers form a cluster. Clients submit values and read the decided log.", [N])),
        flag(Config, faults, true, <<"Faults: partitions, heals, crashes and restarts.">>),
        flag(Config, churn, false, <<"Churn: forced elections, split clusters, stale learned messages.">>),
        flag(Config, reconfigure, false, <<"Clients request membership changes.">>),
        flag(Config, storage_loss, false, <<"A restarted server can lose its disk and replace its old member.">>),
        flag(Config, disk_errors, false, <<"Writes, syncs and renames of files can fail. A server whose storage fails stops.">>),
        flag(Config, gates, false, <<"Server gates open and close.">>),
        flag(Config, passive, false, <<"A restarted server stays passive until a client activates it.">>),
        flag(Config, upgrade, false, <<"Servers restart with newer or older message versions.">>),
        mode_sentence(maps:get(mode, Config, correct)),
        <<"Invariants are checked after every step.">>
    ].

flag(Config, Key, Default, Sentence) ->
    case maps:get(Key, Config, Default) of
        false -> <<>>;
        _ -> Sentence
    end.

mode_sentence(correct) ->
    <<>>;
mode_sentence(Mode) ->
    <<"Planted bug: ", (atom_to_binary(Mode))/binary, " (see peace_dst). Expect an invariant to fail.">>.

facts(Config) ->
    maps:merge(
        #{servers => maps:get(servers, Config, 3), quorum => maps:get(quorum, Config, majority)},
        maps:without([workload, history], Config)
    ).

%% Describes one operation for a page of `eta_explore'. A server is named by
%% its index, as in the operation.
describe_op(boot) ->
    <<"Start all servers (unconfigured)">>;
describe_op(form) ->
    <<"Form the cluster: store the configuration on each founder, then start a campaign on the first founder">>;
describe_op({value, First}) ->
    io_lib:format("New client submits a value (contacts server ~b first)", [First]);
describe_op({lost_reply, First}) ->
    io_lib:format("New client submits a value to server ~b. The first reply from server ~b to the client is lost", [First, First]);
describe_op({query, First}) ->
    io_lib:format("New client reads the decided log with a consistent query (contacts server ~b first)", [First]);
describe_op({isolate, I}) ->
    io_lib:format("Isolate server ~b from all other servers", [I]);
describe_op(heal) ->
    <<"Heal all partitions">>;
describe_op({crash, I}) ->
    io_lib:format("Crash server ~b (unsynced writes are lost)", [I]);
describe_op({restart, I}) ->
    io_lib:format("Restart server ~b if it is down", [I]);
describe_op({upgrade, I}) ->
    io_lib:format("Restart server ~b with the next message version range", [I]);
describe_op({rollback, I}) ->
    io_lib:format("Restart server ~b with the previous message version range", [I]);
describe_op({close_gate, I}) ->
    io_lib:format("Close the gate of server ~b", [I]);
describe_op(open_gates) ->
    <<"Open all gates">>;
describe_op({activate, I}) ->
    io_lib:format("Activate server ~b if it is passive", [I]);
describe_op({elect, I}) ->
    io_lib:format("Start a campaign on server ~b now", [I]);
describe_op({reconfigure, K}) ->
    io_lib:format("New client requests configuration ~b", [K]);
describe_op({split, I, J}) ->
    io_lib:format("Partition servers ~b and ~b from the rest", [I, J]);
describe_op({rumour, I}) ->
    io_lib:format("Deliver a stale message to server ~b (old learned values or replace request)", [I]).

%% Returns the servers in index order, then the operation processes in order
%% of age. A restarted server is a child of the operation process that
%% restarted the server, and the scheduler adopts the server together with
%% that process. Listing the server here as well is harmless, and makes the
%% order of the list a function of the run.
processes(#{n := N, ops := Ops, sups := Sups, pipes := Pipes}) ->
    [Pid || I <- lists:seq(1, N), Pid <- [server_pid(I)], is_pid(Pid)] ++
        [Pid || Pid <- Ops ++ Sups ++ [Pipe || {_C, Pipe} <- Pipes], is_process_alive(Pid)].

%% The first operation of a run starts every server at the same time. The
%% operation makes no random draw.
generate(#{booted := false}, Rand) ->
    {boot, Rand};
generate(#{formed := false}, Rand) ->
    {form, Rand};
generate(#{workload := lost_reply}, Rand) ->
    {{lost_reply, 1}, Rand};
generate(S = #{upgrade := true, n := N}, Rand0) ->
    %% A run with `upgrade' makes two more random draws per operation, in
    %% this clause only.
    {Roll, Rand1} = rand:uniform_s(Rand0),
    {I, Rand2} = rand:uniform_s(N, Rand1),
    if
        Roll < 0.06 -> {{upgrade, I}, Rand2};
        Roll < 0.075 -> {{rollback, I}, Rand2};
        true -> generate(S#{upgrade := false}, Rand2)
    end;
generate(S = #{reconfigure := true}, Rand0) ->
    %% A run with `reconfigure' on makes one more random draw per operation
    %% than a run with `reconfigure' off. The extra draw is made only in
    %% this clause, so that the run that a seed produces with `reconfigure'
    %% off is unchanged.
    {Roll, Rand1} = rand:uniform_s(Rand0),
    case Roll < 0.07 of
        true ->
            {K, Rand2} = rand:uniform_s(length(targets(S)), Rand1),
            {{reconfigure, K}, Rand2};
        false ->
            generate1(S, Rand1)
    end;
generate(S = #{gates := Gates, passive := Passive, n := N}, Rand0) when Gates; Passive ->
    %% A run with gates or with passive servers makes two more random draws
    %% per operation, in this clause only.
    {Roll, Rand1} = rand:uniform_s(Rand0),
    {I, Rand2} = rand:uniform_s(N, Rand1),
    if
        Gates, Roll < 0.06 -> {{close_gate, I}, Rand2};
        Gates, Roll < 0.12 -> {open_gates, Rand2};
        Passive, Roll < 0.20 -> {{activate, I}, Rand2};
        true -> generate1(S, Rand2)
    end;
generate(S, Rand) ->
    generate1(S, Rand).

generate1(#{n := N, faults := Faults, churn := Churn, storage_loss := Loss}, Rand0) ->
    {Roll, Rand1} = rand:uniform_s(Rand0),
    {I, Rand2} = rand:uniform_s(N, Rand1),
    Op =
        if
            %% A run with `storage_loss' kills and restarts servers, and
            %% delivers replace requests of servers that no longer run.
            %% A crash is rare, because every crash is the permanent loss of
            %% one member. A cluster that loses a phase-one quorum of its
            %% members and its leader decides nothing more.
            Loss, Roll < 0.60 -> {value, I};
            Loss, Roll < 0.72 -> {query, I};
            Loss, Roll < 0.75 -> {isolate, I};
            Loss, Roll < 0.82 -> heal;
            Loss, Roll < 0.84 -> {crash, I};
            Loss, Roll < 0.93 -> {restart, I};
            Loss -> {rumour, I};
            Churn, Roll < 0.45 -> {value, I};
            Churn, Roll < 0.53 -> {query, I};
            Churn, Roll < 0.68 -> {elect, I};
            Churn, Roll < 0.76 -> {split, I, I rem N + 1};
            Churn, Roll < 0.90 -> {rumour, I};
            Churn, Roll < 0.94 -> {isolate, I};
            Churn -> heal;
            not Faults, Roll < 0.80 -> {value, I};
            not Faults -> {query, I};
            %% Faults are rare. With too many faults no value ever completes,
            %% and only a completed value can violate an invariant.
            Roll < 0.62 -> {value, I};
            Roll < 0.80 -> {query, I};
            Roll < 0.84 -> {isolate, I};
            Roll < 0.91 -> heal;
            Roll < 0.94 -> {crash, I};
            true -> {restart, I}
        end,
    {Op, Rand2}.

%% A client operation names the server that the client tries first by index.
%% The identity of an operation is the position of the operation in the run.
%% An operation contains no pid, no ref and no generated name, so a trace can
%% be replayed.
execute({value, First}, S = #{tab := Tab, ids := Ids, clients := C0}) ->
    C = C0 + 1,
    Servers = rotate(First, Ids),
    case maps:get(retry, S) of
        pipeline ->
            Pid = eta_run:spawn_op(fun() -> peace_dst_client:pipeline(Tab, C, Servers) end),
            ok = eta_net:place(clients, [Pid]),
            S#{clients := C, pipes := maps:get(pipes, S) ++ [{C, Pid}]};
        Retry ->
            spawn_op(clients, fun() -> peace_dst_client:value(Tab, C, Servers, C, Retry) end, S#{clients := C})
    end;
execute({lost_reply, First}, S = #{tab := Tab, ids := Ids, clients := C0, retry := Retry}) ->
    C = C0 + 1,
    Servers = rotate(First, Ids),
    spawn_op(clients, fun() -> peace_dst_client:lost_reply(Tab, C, Servers, C, Retry) end, S#{clients := C});
execute({query, First}, S = #{tab := Tab, ids := Ids, clients := C0}) ->
    C = C0 + 1,
    Servers = rotate(First, Ids),
    spawn_op(clients, fun() -> peace_dst_client:query(Tab, C, Servers) end, S#{clients := C});
%% An isolation is a message fault and not a node failure. Both ends of the
%% link continue to treat the link as up. peace cannot observe more than
%% that, because peace detects failure by the absence of messages and not by
%% `nodedown'.
execute({isolate, I}, S = #{n := N}) ->
    lists:foreach(
        fun(J) ->
            ok = eta_net:cut(node_name(I), node_name(J)),
            ok = eta_net:cut(node_name(J), node_name(I))
        end,
        lists:seq(1, N) -- [I]
    ),
    bump(isolations),
    S;
execute(heal, S) ->
    ok = eta_net:heal_all(),
    S;
execute({crash, I}, S) ->
    case server_pid(I) of
        undefined ->
            S;
        _Pid ->
            %% Every process on the node dies at once, between steps, and the
            %% kill waits until the processes are dead. The disk of the
            %% server belongs to the harness and keeps its contents. With
            %% `disk => wal', the simulated disk of eta decides which
            %% unsynced data in the files of the server remains.
            ok = eta_net:kill_node(node_name(I)),
            bump(crashes),
            S
    end;
execute({upgrade, I}, S) ->
    relevel(I, 1, S);
execute({rollback, I}, S) ->
    relevel(I, -1, S);
%% The gate of a server is a row of the table of the run. The server reads
%% the row when it calls its gate. See `gate_open/2'.
execute({close_gate, I}, S = #{tab := Tab}) ->
    true = ets:insert(Tab, {{gate, I}, closed}),
    bump(gates_closed),
    S;
execute(open_gates, S = #{tab := Tab}) ->
    true = ets:match_delete(Tab, {{gate, '_'}, closed}),
    S;
execute({activate, I}, S = #{tab := Tab, ids := Ids}) ->
    case ets:member(Tab, {expect_passive, I}) of
        true ->
            %% The harness stops expecting a passive server before the
            %% client sends the request, because the server may accept an
            %% entry as soon as it has handled the request.
            true = ets:delete(Tab, {expect_passive, I}),
            true = ets:insert(Tab, {{activated, I}, true}),
            bump(activations),
            Id = lists:nth(I, Ids),
            spawn_op(node_name(I), fun() -> peace_dst_client:activate(Id) end, S);
        false ->
            S
    end;
execute({elect, I}, S = #{ids := Ids}) ->
    bump(forced_elections),
    Id = lists:nth(I, Ids),
    spawn_op(node_name(I), fun() -> peace:trigger_election(Id) end, S);
execute({reconfigure, K}, S = #{tab := Tab, ids := Ids, clients := C0}) ->
    C = C0 + 1,
    {Members, Quorum} = lists:nth(K, targets(S)),
    Servers = rotate((K rem length(Ids)) + 1, Ids),
    spawn_op(
        clients,
        fun() -> peace_dst_client:reconfigure(Tab, C, Servers, Members, Quorum) end,
        S#{clients := C}
    );
execute({split, I, J}, S = #{n := N}) ->
    Others = lists:seq(1, N) -- [I, J],
    lists:foreach(
        fun({A, B}) ->
            ok = eta_net:cut(node_name(A), node_name(B)),
            ok = eta_net:cut(node_name(B), node_name(A))
        end,
        [{A, B} || A <- [I, J], B <- Others]
    ),
    bump(splits),
    S;
execute(form, S = #{founders := Founders, quorum := Quorum, seeded := Seeded}) ->
    spawn_op(clients, fun() -> peace_dst_client:form(Founders, Quorum, 40, Seeded) end, S#{formed := true});
execute({rumour, I}, S = #{tab := Tab, ids := Ids, n := N, storage_loss := Loss}) ->
    Decided = lists:sort([{Index, Value} || [Index, Value] <- ets:match(Tab, {{decided, '$1'}, '$2'})]),
    To = lists:nth(I, Ids),
    From = lists:nth(I rem N + 1, Ids),
    %% The message is sent from the node of the receiver. The message
    %% represents a message that was already in flight before the cuts that
    %% exist now were made.
    case {Loss, retired(Tab, From), lists:nthtail(max(0, length(Decided) - 4), Decided), view(To), view(From)} of
        {true, [Retired | _], _, _, _} ->
            bump(stale_requests),
            Range = range(Tab, I),
            spawn_op(
                node_name(I), fun() -> peace_dst_client:deliver(To, Retired, any, replace_request, Range, Range) end, S
            );
        {_, _, Latest = [_ | _], {live, ToCore}, {live, FromCore}} ->
            bump(rumours),
            {Sender, Receiver} = {peace_core:id(FromCore), peace_core:id(ToCore)},
            {FromRange, ToRange} = {range(Tab, I rem N + 1), range(Tab, I)},
            spawn_op(
                node_name(I),
                fun() -> peace_dst_client:deliver(To, Sender, Receiver, {learned, Latest}, FromRange, ToRange) end,
                S
            );
        _ ->
            S
    end;
execute(boot, S = #{n := N, disk_errors := ErrorP}) ->
    _ = ErrorP > 0.0 andalso eta_disk:set_policy((eta_disk:policy())#{error_p => ErrorP, failed_sync => drop}),
    lists:foldl(fun(I, Acc) -> execute({restart, I}, Acc) end, S#{booted := true}, lists:seq(1, N));
execute({restart, I}, S = #{booted := true, storage_loss := Loss, disk_errors := ErrorP, n := N}) when
    Loss; ErrorP > 0.0
->
    %% A run with `storage_loss' or `disk_errors' restarts the first server
    %% at or after `I' that does not run. Most servers that lose their disk
    %% then ask to be replaced before the run ends, and most servers whose
    %% storage failed run again.
    Down = [J || K <- lists:seq(0, N - 1), J <- [(I - 1 + K) rem N + 1], server_pid(J) =:= undefined],
    case Down of
        [J | _] -> restart(J, S);
        [] -> S
    end;
execute({restart, I}, S) ->
    restart(I, S).

%% Changes the level of a server by one, if the levels of two servers then
%% differ by at most 1. The server is killed and started again. See
%% "Upgrade".
relevel(I, Step, S = #{tab := Tab, n := N}) ->
    Level0 = level(Tab, I),
    Others = [level(Tab, J) || J <- lists:seq(1, N), J =/= I],
    Level =
        case Step of
            1 -> min(Level0 + 1, lists:min(Others) + 1);
            -1 -> max(0, max(Level0 - 1, lists:max(Others) - 1))
        end,
    case Level of
        Level0 ->
            S;
        _ ->
            %% The kill also stops a restarter process that has not yet
            %% started its server.
            ok = eta_net:kill_node(node_name(I)),
            true = ets:insert(Tab, {{level, I}, Level}),
            bump(
                case Step of
                    1 -> upgrades;
                    -1 -> rollbacks
                end
            ),
            %% A server of level 2 does not handle version 1, which is the
            %% version of this version of peace.
            _ = Level =:= 2 andalso Step =:= 1 andalso bump(first_version_removed),
            restart(I, S)
    end.

level(Tab, I) ->
    case ets:lookup(Tab, {level, I}) of
        [{_Key, Level}] -> Level;
        [] -> 0
    end.

%% The range of message versions of a server. See "Upgrade".
range(Tab, I) ->
    Level = level(Tab, I),
    {max(1, Level), Level + 1}.

restart(I, S = #{configs := Configs, tab := Tab}) ->
    %% A server registers its name some steps after its restarter process is
    %% created. Two starts of a server can therefore be in progress, and
    %% either start can succeed. In a run with `passive', the two starts can
    %% differ in `passive', and the harness then does not know whether the
    %% server is passive. Such a run therefore has one start in progress.
    IsStarting = maps:get(passive, S) andalso is_starting(Tab, I),
    case server_pid(I) of
        undefined when not IsStarting ->
            %% A server that is started after the cluster was formed, and
            %% that was not activated, is passive.
            Passive = maps:get(passive, S) andalso maps:get(formed, S) andalso not ets:member(Tab, {activated, I}),
            Config0 =
                case {Passive, maps:get(mode, S)} of
                    {true, passive_ignored} ->
                        true = ets:insert(Tab, {{expect_passive, I}, true}),
                        maps:get(I, Configs);
                    {true, _} ->
                        true = ets:insert(Tab, {{expect_passive, I}, true}),
                        bump(passive_starts),
                        (maps:get(I, Configs))#{passive => true};
                    {false, _} ->
                        maps:get(I, Configs)
                end,
            Config =
                case maps:get(upgrade, S) of
                    true -> Config0#{test_msg_versions => range(Tab, I)};
                    false -> Config0
                end,
            bump(restarts),
            %% The server is a child of the restarter process and inherits
            %% the node of the restarter process.
            Pid = eta_run:spawn_op(fun() -> peace_dst_client:restart(Config) end),
            ok = eta_net:place(node_name(I), [Pid]),
            true = ets:insert(Tab, {{restarter, I}, Pid}),
            S#{sups := maps:get(sups, S) ++ [Pid]};
        _RunningOrStarting ->
            S
    end.

%% Whether the last restarter process of a server that has no registered
%% name still runs. The process then starts the server. A kill of the node
%% also kills the process.
is_starting(Tab, I) ->
    case ets:lookup(Tab, {restarter, I}) of
        [{_Key, Pid}] -> is_process_alive(Pid);
        [] -> false
    end.

check(#{tab := Tab, ids := Ids}) ->
    %% The state of each server is read once for each check. A read copies
    %% the whole state of the server, and produces two trace messages for
    %% the scheduler of eta. An earlier version read each server four times
    %% for each check.
    Observed = [{Id, observe(Id)} || Id <- Ids],
    Views = [{Id, view_of(State)} || {Id, State} <- Observed],
    Disks = [{Id, stored_promised(Tab, Id), peace_dst_storage:entries(Tab, Id)} || Id <- Ids],
    %% A server acts on a decision before the write of the `learned' entry
    %% has returned. The entries of the writes that are in progress are
    %% added to the record of decided values here.
    _ = [ok = peace_dst_storage:decided(Tab, Id, Batch) || {Id, State} <- Observed, Batch <- inflight_of(State)],
    Record = decided_record(Tab),
    ok = note_leaders(Views),
    ok = note_alive(Tab, Views),
    first_violation([
        fun() -> silent_accepts_nothing(Tab, Views) end,
        fun() -> replacement_is_live(Tab, Views) end,
        fun() -> disk_recovers(Tab) end,
        fun() -> storage_matches_memory(Tab, Observed, Disks) end,
        fun() -> promise_never_regresses(Tab, Disks) end,
        fun() -> agreement(Tab, Disks) end,
        fun() -> session_order(Views) end,
        fun() -> applied_matches_decided(Views, Record) end,
        fun() -> acknowledged_is_decided(Tab) end,
        fun() -> applied_once(Views) end,
        fun() -> linearizable_read(Tab, Record) end
    ]).

check_final(_Settled, #{converge := false}) ->
    ok;
check_final(Settled, #{tab := Tab, ids := Ids, converge := true}) ->
    Logs = [{Id, applied(Core)} || {Id, Core} <- current_members(Ids)],
    Acked = [Op || [Op] <- ets:match(Tab, {{op, '$1'}, {ok, '_'}})],
    case lists:usort([Log || {_Id, Log} <- Logs]) of
        [_One] when Acked =/= [] ->
            ok;
        [_One] ->
            violation(nothing_acknowledged, #{settled => Settled});
        _Several ->
            violation(converged, #{settled => Settled, decided => Logs})
    end.

%% The workload is finished when every client has received its answer. A
%% cluster with a heartbeat never becomes idle, so without this callback
%% every run would use its whole settle budget on heartbeat steps. When
%% `converge' is on, this callback also waits until the servers have
%% converged.
settle_done(#{tab := Tab, ops := Ops, pipes := Pipes, converge := Converge, ids := Ids}) ->
    not lists:any(fun is_process_alive/1, Ops) andalso
        lists:all(fun({C, _Pid}) -> ets:member(Tab, {pipeline_done, C}) end, Pipes) andalso
        (not Converge orelse
            case lists:usort([applied(Core) || {_Id, Core} <- current_members(Ids)]) of
                [_One] -> true;
                _ -> false
            end).

terminate(S = #{tab := Tab, n := N}) ->
    ok = record_stats(Tab),
    ok = peace_dst_history:copy(Tab, maps:get(history, S)),
    %% The restarters are killed first. A server that a restarter has started
    %% but that has not yet registered its name can only be reached through
    %% the link to the restarter.
    ok = kill(maps:get(sups, S)),
    Sessions = [Pid || [Pid] <- ets:match(Tab, {{session, '_'}, '$1'})],
    ok = kill([Pid || {_C, Pid} <- maps:get(pipes, S)] ++ Sessions),
    ok = kill(maps:get(ops, S) ++ [Pid || I <- lists:seq(1, N), Pid <- [server_pid(I)], is_pid(Pid)]),
    ok = await_unregistered(N, 1000),
    catch ets:delete(Tab),
    ok = clear_disk(),
    ok.

%% Returns the directory in which `disk => dets' and `disk => wal' keep
%% their files. Every run
%% uses this one directory, so that the name of the directory is the same in
%% every run. The harness empties the directory before and after each run.
%%
%% The environment variable `PEACE_DST_DISK_DIR' sets the directory.
%% `dst/run.sh' runs several Erlang nodes at the same time and gives each
%% node a directory of its own.
disk_dir() ->
    case os:getenv("PEACE_DST_DISK_DIR") of
        false -> filename:join(filename:basedir(user_cache, "peace_dst"), "disk");
        Dir -> Dir
    end.

%% This function uses `prim_file' because the file server is a process that
%% no schedule controls. The dets backend keeps files in the directory. The
%% write-ahead log backend keeps one directory per server.
clear_disk() ->
    clear_dir(disk_dir()).

clear_dir(Dir) ->
    case prim_file:list_dir(Dir) of
        {ok, Names} ->
            lists:foreach(
                fun(Name) ->
                    Path = filename:join(Dir, Name),
                    case prim_file:delete(Path) of
                        ok ->
                            ok;
                        {error, _} ->
                            ok = clear_dir(Path),
                            ok = prim_file:del_dir(Path)
                    end
                end,
                Names
            );
        {error, enoent} ->
            ok
    end.

%% Kills the processes and waits until each process is dead, so that no
%% process from this run is still terminating when the next run starts.
kill(Pids) ->
    Refs = [{Pid, erlang:monitor(process, Pid)} || Pid <- Pids],
    lists:foreach(fun({Pid, _Ref}) -> exit(Pid, kill) end, Refs),
    lists:foreach(
        fun({Pid, Ref}) ->
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
        end,
        Refs
    ).

%% ---------------------------------------------------------------------------
%% Invariants
%% ---------------------------------------------------------------------------

%% This invariant applies with `disk => dets' and `disk => wal'. A server
%% that opened its files recovered the state that the server had written. The state that the
%% server had written is the state that the disk of the simulation holds.
disk_recovers(Tab) ->
    case ets:match(Tab, {{disk_differs, '$1'}, '$2', '$3'}) of
        [] -> ok;
        Differ -> violation(disk_recovers, #{servers => [{Id, #{recovered => D, wrote => W}} || [Id, D, W] <- Differ]})
    end.

%% A server sends its writes to its storage process and does not wait for
%% them. The disk is therefore compared with the memory of the server after
%% the writes that are in progress have been applied to the contents of the
%% disk. A write that has returned and that the server has not yet been told
%% of is applied twice, which changes nothing.
storage_matches_memory(Tab, Observed, Disks) ->
    Wrong = [
        {Id, #{
            promised => {peace_core:promised(Core), Promised},
            snapshot => {peace_core:snapshot_index(Core), Snap},
            only_in_memory => maps:without(maps:keys(Stored), Log),
            only_on_disk => maps:without(maps:keys(Log), Stored),
            differ => [I || {I, E} <- maps:to_list(Log), maps:get(I, Stored, E) =/= E]
        }}
     || {{Id, State}, {Id, Promised0, Stored0}} <- lists:zip(Observed, Disks),
        {live, Core} <- [view_of(State)],
        Log <- [peace_core:log(Core)],
        {Promised, Stored, Snap} <- [
            lists:foldl(
                fun apply_batch/2,
                {Promised0, Stored0, max(peace_dst_storage:snapshot_index(Tab, Id), base_index(Tab, Id))},
                %% A snapshot may be stored after a write that was sent
                %% later. The snapshots are applied first. `apply_batch/2'
                %% then removes the entries under them from each write.
                snapshots_of(State) ++ inflight_of(State)
            )
        ],
        peace_core:promised(Core) =/= Promised orelse Log =/= Stored orelse
            peace_core:snapshot_index(Core) =/= Snap
    ],
    case Wrong of
        [] -> ok;
        _ -> violation(storage_matches_memory, #{servers => Wrong})
    end.

%% Returns 1 if the disk of a server holds a machine state that formed the
%% cluster. A server reads that state as the snapshot of index 1. See
%% "Formation with a machine state" in `peace_core'.
base_index(Tab, Id) ->
    case ets:lookup(Tab, {Id, meta}) of
        [{_, #{machine_state := _}}] -> 1;
        _ -> 0
    end.

%% Applies a write to the contents of a disk.
apply_batch(Batch, {Promised0, Entries0, Snap0}) ->
    Promised = maps:get(promised, Batch, Promised0),
    Snap =
        case Batch of
            #{snapshot := {Index, _}} -> Index;
            %% The machine state that forms a cluster is stored in `meta'.
            %% It is the snapshot of index 1.
            #{meta := #{machine_state := _}} -> max(Snap0, 1);
            _ -> Snap0
        end,
    Entries = maps:merge(Entries0, maps:from_list(maps:get(entries, Batch, []))),
    {Promised, maps:filter(fun(I, _) -> I > Snap end, Entries), Snap}.

%% Returns the writes that a server has sent to its storage process and
%% that have not returned, in order. The argument is the result of
%% `observe/1'.
inflight_of(#{inflight := Inflight}) -> [Batch || {_Seq, Batch} <- Inflight];
inflight_of(_State) -> [].

%% Returns the snapshots that a server has sent to its storage process and
%% that are not yet stored, in order. The argument is the result of
%% `observe/1'.
snapshots_of(#{snapshots := Snapshots}) -> Snapshots;
snapshots_of(_State) -> [].

%% The promise is that of one incarnation. A server that has lost its
%% storage has a new incarnation, and that incarnation has promised
%% nothing.
promise_never_regresses(Tab, Disks) ->
    Regressed = [
        {Id, #{was => Was, now => Now}}
     || {Id, Now, _Stored} <- Disks,
        Key <- [{high_promise, Id, incarnation(Tab, Id)}],
        Was <- [ets:lookup_element(Tab, Key, 2, Now)],
        true = ets:insert(Tab, {Key, max(Was, Now)}),
        Now < Was
    ],
    case Regressed of
        [] -> ok;
        _ -> violation(promise_never_regresses, #{servers => Regressed})
    end.

incarnation(Tab, Id) ->
    case ets:lookup(Tab, {Id, meta}) of
        [{_, #{incarnation := Incarnation}}] -> Incarnation;
        [] -> none
    end.

%% Records, at each check:
%%   - the last check at which each member ran,
%%   - the first check at which each epoch had a leader, and
%%   - for each address, the members that ran and no longer run.
note_alive(Tab, Views) ->
    Now = ets:update_counter(Tab, checks, 1, {checks, 0}),
    lists:foreach(
        fun
            ({Id, {live, Core}}) ->
                Member = peace_core:id(Core),
                Earlier = [M || [M] <- ets:match(Tab, {{alive, '$1'}, '_'}), peace_core:address(M) =:= Id, M =/= Member],
                true = ets:insert(Tab, [{{alive, Member}, Now}, {{retired, Id}, lists:sort(Earlier)}]),
                case peace_core:overview(Core) of
                    #{role := leader, epoch := Epoch} -> _ = ets:insert_new(Tab, {{led, Epoch}, Now});
                    _ -> ok
                end;
            (_) ->
                ok
        end,
        Views
    ).

%% Returns the members that ran at the address `Id' and no longer run.
retired(Tab, Id) ->
    ets:lookup_element(Tab, {retired, Id}, 2, []).

%% A leader holds a server as verified only after the server has answered a
%% challenge of that leader. The server therefore ran at some time after
%% the leader became leader. A server that stopped earlier must not replace
%% a member.
replacement_is_live(Tab, Views) ->
    Wrong = [
        #{leader => Id, epoch => Epoch, verified => Member}
     || {Id, {live, Core}} <- Views,
        #{role := leader, epoch := Epoch, verified := Verified} <- [peace_core:overview(Core)],
        Member <- Verified,
        ets:lookup_element(Tab, {alive, Member}, 2, 0) < ets:lookup_element(Tab, {led, Epoch}, 2, 0)
    ],
    case Wrong of
        [] -> ok;
        _ -> violation(replacement_is_live, #{servers => Wrong})
    end.

%% While the gate of a server is closed, and while a server is passive, the
%% server sends no promise and no acceptance. The check compares the state
%% of the server with the state that the server had when the check first
%% found the server silent:
%%
%% <ul>
%% <li>The promise is the same.</li>
%% <li>Every entry that the server holds as accepted, under an epoch, was
%%   held under the same epoch at that time. An entry may have become
%%   `learned', and a snapshot may have removed an entry.</li>
%% </ul>
%%
%% The harness closes a gate between two steps. A server can be handling a
%% group of events at that time. An event of the group that the server
%% began before the gate closed has passed the gate, and the server has not
%% yet published the state after that event. The check therefore does not
%% compare with the state that it sees first. It waits until the server
%% publishes another state, and compares with that state. A server that
%% publishes no other state has accepted nothing.
%%
%% An entry that the server held as accepted in either of the two states is
%% not a new entry.
silent_accepts_nothing(Tab, Views) ->
    Wrong = lists:filtermap(
        fun({I, {_Id, View}}) ->
            Silent = ets:member(Tab, {gate, I}) orelse ets:member(Tab, {expect_passive, I}),
            case {Silent, View} of
                {false, _} ->
                    true = ets:delete(Tab, {silent, I}),
                    false;
                {true, {live, Core}} ->
                    Now = {peace_core:id(Core), peace_core:promised(Core), accepted(Core)},
                    case ets:lookup(Tab, {silent, I}) of
                        [{_, {pending, Now}}] ->
                            bump(silent_checks),
                            false;
                        [{_, {pending, {Member, _, Earlier}}}] when Member =:= element(1, Now) ->
                            %% The entries of both states are kept. A server
                            %% that is killed loses the record that an entry
                            %% is decided, if the write of that record had
                            %% not returned. After the restart the server
                            %% holds the entry as accepted again.
                            Base = setelement(3, Now, maps:merge(Earlier, element(3, Now))),
                            true = ets:insert(Tab, {{silent, I}, {base, Base}}),
                            false;
                        [{_, {base, {Member, Promised, Accepted}}}] when Member =:= element(1, Now) ->
                            New = maps:filter(fun(Index, Epoch) -> maps:get(Index, Accepted, none) =/= Epoch end, element(3, Now)),
                            case Promised =:= element(2, Now) andalso map_size(New) =:= 0 of
                                true ->
                                    bump(silent_checks),
                                    false;
                                false ->
                                    {true, #{server => I, promised => {Promised, element(2, Now)}, accepted => New}}
                            end;
                        _ ->
                            true = ets:insert(Tab, {{silent, I}, {pending, Now}}),
                            false
                    end;
                {true, _} ->
                    false
            end
        end,
        lists:zip(lists:seq(1, length(Views)), Views)
    ),
    case Wrong of
        [] -> ok;
        _ -> violation(silent_accepts_nothing, #{servers => Wrong})
    end.

%% The entries that a server holds as accepted and not as decided, as a map
%% from the index to the epoch.
accepted(Core) ->
    maps:filtermap(
        fun
            (_Index, {learned, _Value}) -> false;
            (_Index, {Epoch, _Value}) -> {true, Epoch}
        end,
        peace_core:log(Core)
    ).

%% The check reads the disks and not the servers, so that the check includes
%% a server that decided a value and was then killed. The first time any
%% server decides an index, the check stores the value of that index. The
%% check compares every later decision of that index with the stored value.
agreement(Tab, Disks) ->
    Conflicts =
        [
            #{index => I, server => Id, decided => Value, earlier => Earlier}
         || {Id, _Promised, Stored} <- Disks,
            {I, {learned, Value}} <- lists:sort(maps:to_list(Stored)),
            Earlier <- [remembered(Tab, {decided, I}, Value)],
            Earlier =/= Value
        ] ++
            %% The disk recorded these conflicts at the time of the write.
            %% See `peace_dst_storage'.
            [
                #{index => I, server => Id, decided => Value, earlier => Earlier}
             || [I, Id, Value, Earlier] <- ets:match(Tab, {{conflict, '$1', '$2'}, '$3', '$4'})
            ],
    case Conflicts of
        [] -> ok;
        _ -> violation(agreement, #{conflicts => Conflicts})
    end.

applied_matches_decided(Views, Record) ->
    Wrong = [
        {Id, #{commit => Commit, applied => Applied, decided => Expected}}
     || {Id, {live, Core}} <- Views,
        Commit <- [peace_core:commit_index(Core)],
        Applied <- [lists:reverse(peace_core:machine_state(Core))],
        Expected <- [expected(Commit, Record)],
        Applied =/= Expected
    ],
    case Wrong of
        [] -> ok;
        _ -> violation(applied_matches_decided, #{servers => Wrong})
    end.

%% Returns the state that a machine holds after the first `Commit' indexes
%% of the decided log. The state contains:
%%   - every value that has no session;
%%   - each value of a session whose sequence number is one above the
%%     sequence number of the last value of that session in the state.
%% Returns `{missing, I}' if the record has no value at an index `I' that is
%% at or below `Commit'. The commit index of a server must never be beyond
%% the end of the record.
expected(Commit, Record) ->
    expected(1, Commit, Record, #{}, []).

expected(I, Commit, _Record, _Sessions, Acc) when I > Commit ->
    lists:reverse(Acc);
expected(I, Commit, Record, Sessions, Acc) ->
    case Record of
        #{I := {'$usr', _Tag, Value}} ->
            expected(I + 1, Commit, Record, Sessions, [{I, Value} | Acc]);
        #{I := {'$ses', _Tag, {Client, Seq}, Value}} ->
            case maps:get(Client, Sessions, 0) + 1 of
                Seq -> expected(I + 1, Commit, Record, Sessions#{Client => Seq}, [{I, Value} | Acc]);
                _ -> expected(I + 1, Commit, Record, Sessions, Acc)
            end;
        #{I := {'$noop', _Tag}} ->
            expected(I + 1, Commit, Record, Sessions, Acc);
        #{I := {'$cfg', _Tag, _Cfg}} ->
            expected(I + 1, Commit, Record, Sessions, Acc);
        _ ->
            {missing, I}
    end.

decided_record(Tab) ->
    maps:from_list([{I, Value} || [I, Value] <- ets:match(Tab, {{decided, '$1'}, '$2'})]).

%% Returns the live members of the latest configuration that any server
%% holds. The latest configuration is the configuration in force at the
%% live server that has the highest commit index. A server that was removed
%% from the configuration no longer receives messages and is not expected to
%% stay up to date.
current_members(Ids) ->
    Live = [{Id, Core} || Id <- Ids, {live, Core} <- [view(Id)]],
    case lists:sort([{peace_core:commit_index(Core), Id} || {Id, Core} <- Live]) of
        [] ->
            [];
        Sorted ->
            {_Commit, Furthest} = lists:last(Sorted),
            Members = peace_core:members(proplists:get_value(Furthest, Live)),
            [{Id, Core} || {Id, Core} <- Live, lists:member(peace_core:id(Core), Members)]
    end.

%% Returns the configurations that a run changes between. Over five servers,
%% the configurations are:
%%   - the founders;
%%   - a set that shares one server with the founders;
%%   - all five servers, with two servers needed to commit;
%%   - a pair with no server in common with the founders;
%%   - four servers.
targets(#{ids := Ids}) ->
    Pick = fun(Is) -> [lists:nth(I, Ids) || I <- Is, I =< length(Ids)] end,
    [
        {Pick([1, 2, 3]), majority},
        {Pick([3, 4, 5]), majority},
        {Pick([1, 2, 3, 4, 5]), {counting, 4, 2}},
        {Pick([4, 5]), majority},
        {Pick([1, 2, 4, 5]), {counting, 3, 2}}
    ].

%% Returns the value that is compared between servers at the end of a run:
%% the index up to which the server has applied, and the resulting machine
%% state.
applied(Core) ->
    {peace_core:commit_index(Core), peace_core:machine_state(Core)}.

acknowledged_is_decided(Tab) ->
    Wrong = [
        #{op => Op, told => Index, decided => At}
     || [Op, Index] <- ets:match(Tab, {{op, '$1'}, {ok, '$2'}}),
        At <- [decided_at(Tab, Index)],
        At =/= {put, Op}
    ],
    case Wrong of
        [] -> ok;
        _ -> violation(acknowledged_is_decided, #{values => Wrong})
    end.

applied_once(Views) ->
    Twice = [
        {Id, lists:usort(Ops -- lists:usort(Ops))}
     || {Id, {live, Core}} <- Views,
        Ops <- [[Op || {_I, {put, Op}} <- peace_core:machine_state(Core)]],
        length(Ops) =/= length(lists:usort(Ops))
    ],
    case Twice of
        [] -> ok;
        _ -> violation(applied_once, #{servers => Twice})
    end.

%% The operation of a client of `retry => pipeline' is `{N, K}': value `K'
%% of client `N'. The values of client `N' that a machine has applied must
%% be the values 1 to some `K', in that order.
session_order(Views) ->
    Wrong = [
        {Id, N, Ks}
     || {Id, {live, Core}} <- Views,
        {N, Ks} <- maps:to_list(
            lists:foldl(
                fun({N, K}, Acc) -> Acc#{N => maps:get(N, Acc, []) ++ [K]} end,
                #{},
                [Op || {_I, {put, Op = {_N, _K}}} <- lists:reverse(peace_core:machine_state(Core))]
            )
        ),
        Ks =/= lists:seq(1, length(Ks))
    ],
    case Wrong of
        [] -> ok;
        _ -> violation(session_order, #{servers => Wrong})
    end.

linearizable_read(Tab, Record) ->
    Applied = applied_puts(Record),
    Wrong = [
        #{query => N, missing => Before -- Saw, saw => Saw}
     || [N, Before, Saw] <- ets:match(Tab, {{query, '$1'}, '$2', {ok, '$3'}}),
        Before -- Saw =/= [] orelse not lists:prefix(lists:reverse(Saw), Applied)
    ],
    case Wrong of
        [] -> ok;
        _ -> violation(linearizable_read, #{queries => Wrong})
    end.

%% Returns the puts, oldest first, of the state that a machine holds after
%% the longest prefix of the decided log that the record contains.
%%
%% The state after a shorter prefix of the log is a prefix of this list,
%% because one more index adds at most one put to the end of the state. Each
%% prefix of this list is also the state after some prefix of the log. A
%% list of puts is therefore the state after some prefix of the decided log
%% exactly when the list is a prefix of this list.
%%
%% `linearizable_read/2' calls this function once for each check. An earlier
%% version computed the state after every prefix of the log for every
%% query, and took about 70% of the time of a run.
applied_puts(Record) ->
    Last = lists:max([0 | maps:keys(Record)]),
    Applied =
        case expected(Last, Record) of
            {missing, I} -> expected(I - 1, Record);
            All -> All
        end,
    [Op || {_I, {put, Op}} <- Applied].

decided_at(Tab, Index) ->
    case ets:lookup(Tab, {decided, Index}) of
        [{_, {'$usr', _Tag, Value}}] -> Value;
        [{_, {'$ses', _Tag, _Session, Value}}] -> Value;
        [{_, {'$noop', _Tag}}] -> noop;
        [{_, {'$cfg', _Tag, _Cfg}}] -> cfg;
        [] -> undecided
    end.

first_violation([]) ->
    ok;
first_violation([Check | Rest]) ->
    case Check() of
        ok -> first_violation(Rest);
        Violation -> Violation
    end.

%% `eta_shrink' uses the `property' key to distinguish one failure from
%% another.
violation(Property, Detail) ->
    {violation, Detail#{property => Property}}.

%% Returns the value that was first stored under `Key'. Stores `Value' if no
%% value is stored under `Key' yet.
remembered(Tab, Key, Value) ->
    case ets:insert_new(Tab, {Key, Value}) of
        true -> Value;
        false -> ets:lookup_element(Tab, Key, 2)
    end.

stored_promised(Tab, Id) ->
    case peace_dst_storage:promised(Tab, Id) of
        undefined -> {0, none};
        Epoch -> Epoch
    end.

%% ---------------------------------------------------------------------------
%% The cluster
%% ---------------------------------------------------------------------------

storage_loss(Mode, Config) ->
    Mode =:= no_challenge orelse maps:get(storage_loss, Config, false).

server_config(I, Id, Founders, Mode, Tab, Config) ->
    Server0 = server_config1(I, Id, Founders, Mode, Tab, Config),
    Server1 =
        case storage_loss(Mode, Config) of
            true ->
                Server0#{
                    %% With `supplied_incarnations', the storage backend
                    %% supplies the incarnation of each server.
                    storage =>
                        {peace_dst_storage, #{
                            tab => Tab,
                            amnesia => true,
                            supply_incarnation => maps:get(supplied_incarnations, Config, false)
                        }},
                    rejoin => [id(J) || J <- lists:seq(1, maps:get(servers, Config, 3))]
                };
            false ->
                Server0
        end,
    Server =
        case maps:get(gates, Config, false) of
            true -> Server1#{gate => {?MODULE, gate_open, [Tab, I]}};
            false -> Server1
        end,
    case Config of
        %% The tracer records every step of every server, in the order in
        %% which the steps were taken. `peace_dst_trace' checks the steps
        %% against the model. The caller owns the table, so the table still
        %% exists after the run.
        #{trace := Trace} ->
            Server#{
                test_tracer => fun
                    ({performed, _}) ->
                        N = ets:update_counter(Trace, seq, 1, {seq, 0}),
                        ets:insert(Trace, {N, Id, performed});
                    ({_, Event, Before, After, Effects}) ->
                        N = ets:update_counter(Trace, seq, 1, {seq, 0}),
                        ets:insert(
                            Trace,
                            {N, Id, peace_dst_trace:event(Event), peace_dst_trace:view(Before),
                                peace_dst_trace:view(After), peace_dst_trace:sends(Effects)}
                        )
                end
            };
        _ ->
            Server
    end.

server_config1(I, Id, _Founders, Mode, Tab, Config) ->
    Storage =
        case {maps:get(disk, Config, model), Mode} of
            {model, _} -> maps:merge(#{tab => Tab}, maps:with([chunk_ms], Config));
            {dets, lossy_disk} ->
                #{tab => Tab, node => node_name(I), disk => {peace_dst_lossy_disk, #{dir => disk_dir()}}};
            {dets, _} ->
                #{tab => Tab, node => node_name(I), disk => {peace_storage_dets, #{dir => disk_dir()}}};
            {wal, unsynced_wal} ->
                Args = #{dir => disk_dir(), io => peace_dst_nosync_io, checkpoint_sync_bytes => 48},
                #{tab => Tab, node => node_name(I), disk => {peace_storage_wal, Args}};
            {wal, ignored_sync_errors} ->
                Args = #{dir => disk_dir(), io => peace_dst_ignored_sync_io, checkpoint_sync_bytes => 48},
                #{tab => Tab, node => node_name(I), disk => {peace_storage_wal, Args}};
            {wal, _} ->
                #{tab => Tab, node => node_name(I), disk => {peace_storage_wal, #{dir => disk_dir(), checkpoint_sync_bytes => 48}}}
        end,
    Base = #{
        id => Id,
        machine => {module, peace_dst_machine, []},
        storage => {peace_dst_storage, Storage},
        %% The election timeout is short relative to the rate of the
        %% workload. A run injects its operations within a few virtual
        %% seconds. An election that took one of those seconds would leave
        %% most clients without a leader to contact.
        election_timeout_ms => maps:get(election_timeout_ms, Config, 50),
        heartbeat_ms => 10,
        %% The snapshot interval is small enough that every run truncates the
        %% log, restarts a server from a snapshot and sends a snapshot.
        snapshot_interval => maps:get(snapshot_interval, Config, 5),
        %% A snapshot of the machine of the simulation is a few hundred
        %% bytes. The chunk size is small enough that a server sends every
        %% snapshot in several chunks.
        snapshot_chunk_bytes => maps:get(snapshot_chunk_bytes, Config, 256)
    },
    Leased0 = maps:merge(Base, maps:with([read_lease_ms, propose_to, max_pending, max_mailbox], Config)),
    %% The clocks of the servers run at different rates. The clock of every
    %% third server runs at the true rate. The clocks of the other servers
    %% run fast by `clock_drift' per cent, so those servers measure the end
    %% of a lease earlier than a leader with a true clock does. (A server
    %% with a slow clock is not a hazard: the slow server stays bound by the
    %% lease for longer, and so stays out of elections for longer.) The
    %% clock of the simulation is the true clock, and timers run on the
    %% clock of the simulation.
    Leased =
        case {maps:get(clock_drift, Config, 0), I rem 3} of
            {0, _} -> Leased0;
            {_, 0} -> Leased0;
            {Drift, _} -> Leased0#{test_clock_rate => {100 + Drift, 100}}
        end,
    case Mode of
        correct ->
            Leased;
        no_lease_fence ->
            Leased#{unsafe_no_lease_fence => true};
        no_joint ->
            Leased#{unsafe_no_joint => true};
        unsafe_quorums ->
            Base#{unsafe_no_quorum_check => true};
        no_challenge ->
            Leased#{unsafe_no_challenge => true};
        no_conflict_step_down ->
            Base#{unsafe_no_conflict_step_down => true};
        no_snapshot_guard ->
            Base#{unsafe_no_snapshot_guard => true};
        bare_retries ->
            Base;
        unordered_sessions ->
            Leased#{unsafe_no_session_order => true};
        gate_ignored ->
            Leased;
        no_base_index ->
            Leased#{unsafe_no_base_index => true};
        send_latest ->
            Leased#{unsafe_send_latest => true};
        no_config_request ->
            Leased#{unsafe_no_config_request => true};
        passive_ignored ->
            Leased;
        lossy_disk ->
            Base;
        unsynced_wal ->
            Base;
        ignored_sync_errors ->
            Base;
        amnesia ->
            Base#{storage => {peace_dst_storage, #{tab => Tab, amnesia => true}}, unsafe_fixed_incarnation => true}
    end.

%% A server that was starting when the previous run was torn down dies with
%% its restarter. The server may have registered its name before the server
%% died.
clear_leftovers(N) ->
    ok = kill([Pid || I <- lists:seq(1, N), Pid <- [whereis(name(I))], is_pid(Pid)]),
    await_unregistered(N, 1000).

await_unregistered(_N, 0) ->
    error(servers_not_stopped);
await_unregistered(N, Attempts) ->
    case [I || I <- lists:seq(1, N), server_pid(I) =/= undefined] of
        [] ->
            ok;
        _ ->
            timer:sleep(1),
            await_unregistered(N, Attempts - 1)
    end.

%% The new process is blocked until the scheduler adopts the process. The
%% process is therefore placed on its node before the process executes any
%% code.
spawn_op(Node, Fun, S = #{ops := Ops}) ->
    Pid = eta_run:spawn_op(Fun),
    ok = eta_net:place(Node, [Pid]),
    S#{ops := Ops ++ [Pid]}.

%% Returns the protocol state of a server. The read does not send a message
%% to the server.
view(Id) ->
    view_of(observe(Id)).

%% Reads the state that a server publishes. Returns `down' if the server
%% does not run.
observe({Name, Node}) ->
    case server_pid(Name, Node) of
        undefined -> down;
        Pid -> eta_observe:read(Pid)
    end.

view_of(down) -> down;
view_of(#{core := Core}) -> {live, Core};
view_of(_State) -> starting.

%% The gate of server `I'. The gate is open unless the harness has closed
%% it. See `{close_gate, I}' in `execute/2'.
gate_open(Tab, I) ->
    not ets:member(Tab, {gate, I}).

id(I) -> {name(I), node_name(I)}.

name(I) -> list_to_atom("peace_dst_" ++ integer_to_list(I)).

node_name(I) -> list_to_atom("peace_n" ++ integer_to_list(I)).

server_pid(I) ->
    server_pid(name(I), node_name(I)).

%% A server started in `init/2' registered its name before the harness
%% placed the server on a node, so the name is in the namespace of the VM. A
%% server restarted during the run started on its node, and registered its
%% name in the namespace of that node.
server_pid(Name, Node) ->
    case whereis(Name) of
        undefined ->
            case whereis(eta_ns:name(Node, Name)) of
                undefined -> undefined;
                Pid -> Pid
            end;
        Pid ->
            Pid
    end.

rotate(First, Ids) ->
    {Front, Back} = lists:split(First - 1, Ids),
    Back ++ Front.

%% ---------------------------------------------------------------------------
%% Statistics
%%
%% The statistics show whether the runs exercised the behaviour that the
%% runs were meant to exercise. A sweep has checked nothing if the sweep
%% passes because no client ever received an answer, or because the leader
%% never changed. The suite owns a table. The harness adds the counts of
%% each run to the table. The suite asserts on the totals.
%% ---------------------------------------------------------------------------

reset_stats() ->
    catch ets:delete(?STATS),
    ?STATS = ets:new(?STATS, [named_table, public, set]),
    ok.

stats() ->
    maps:from_list(ets:tab2list(?STATS)).

bump(Key) ->
    bump(Key, 1).

bump(Key, By) ->
    case ets:whereis(?STATS) of
        undefined -> ok;
        _ -> _ = ets:update_counter(?STATS, Key, By, {Key, 0})
    end,
    ok.

%% Records each epoch in which a server was leader. More than one such epoch
%% in a run means that leadership changed.
note_leaders(Views) ->
    lists:foreach(
        fun
            ({Id, {live, Core}}) ->
                case peace_core:role(Core) of
                    leader -> noted({led, peace_core:promised(Core), Id});
                    _ -> ok
                end;
            (_) ->
                ok
        end,
        Views
    ).

noted(Key) ->
    case ets:whereis(?STATS) of
        undefined ->
            ok;
        _ ->
            case ets:insert_new(?STATS, {Key, true}) of
                true -> bump(leaderships);
                false -> ok
            end
    end.

record_stats(Tab) ->
    Results = [Result || [Result] <- ets:match(Tab, {{op, '_'}, '$1'})],
    bump(runs),
    bump(acknowledged, length([ok || {ok, _} <- Results])),
    bump(rejected, length([ok || {rejected, _} <- Results])),
    bump(unknown, length([ok || {unknown, _} <- Results])),
    bump(queries_answered, length(ets:match(Tab, {{query, '_'}, '_', {ok, '_'}}))),
    bump(indexes_decided, length(ets:match(Tab, {{decided, '_'}, '_'}))),
    bump(reconfigured, length(ets:match(Tab, {{reconfigure, '_'}, {ok, '_'}}))),
    bump(
        configurations,
        length([ok || [{'$cfg', _Tag, {final, _}}] <- ets:match(Tab, {{decided, '_'}, '$1'})])
    ),
    %% A member that a decided configuration names and that is not the first
    %% incarnation at its address replaced a member.
    Named = lists:usort([
        M
     || [{'$cfg', _Tag, {final, {Members, _Spec}}}] <- ets:match(Tab, {{decided, '_'}, '$1'}), M <- Members
    ]),
    Seen = lists:sort([{peace_core:address(M), At, M} || [M, At] <- ets:match(Tab, {{alive, '$1'}, '$2'})]),
    First = maps:values(
        lists:foldl(fun({Address, _At, M}, Acc) -> maps:put(Address, maps:get(Address, Acc, M), Acc) end, #{}, Seen)
    ),
    bump(replaced, length([M || {_Address, _At, M} <- Seen, lists:member(M, Named), not lists:member(M, First)])),
    %% The number of epochs that had a leader in this run, less the first.
    %% A suite that does not use the statistics has no table.
    Led =
        case ets:whereis(?STATS) of
            undefined -> 0;
            _ -> length(ets:match(?STATS, {{led, '_', '_'}, '_'}))
        end,
    bump(leader_changes, max(0, Led - 1)),
    catch ets:match_delete(?STATS, {{led, '_', '_'}, '_'}),
    ok.
