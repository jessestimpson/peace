%% This module runs the simulation workloads on a range of seeds.
%% `dst/sweep.sh' starts it. The nightly workflow of GitHub Actions runs
%% `dst/sweep.sh' with seeds that no earlier night used.
%%
%% The sweep differs from the suite `peace_dst_tests' in these points:
%%   - A failure does not stop the sweep. The sweep records the failure and
%%     continues with the next run.
%%   - The sweep checks each run. The suite also checks totals over all runs
%%     of a test, for example the number of snapshots.
%%   - The sweep does not run the planted bugs by default.
%%   - The sweep discards an unreliable run if a second run of the seed
%%     passes. See `judge/2'.
%%
%% `workloads/0' repeats the configurations of the suite. A new workload of
%% the suite is added to `workloads/0' by hand.
-module(peace_dst_sweep).

-export([main/0, workloads/0, planted/0]).

%% The limit for one run, in milliseconds. A run takes about one second.
-define(RUN_TIMEOUT, 300000).

%% The number of characters of a violation that a failure record holds.
-define(DETAIL_CHARS, 3000).

%% Each workload is `{Name, Options}', and `Options' is a fun from a seed to
%% the options of a run.
workloads() ->
    Four = #{servers => 5, quorum => {counting, 4, 2}},
    Five = #{servers => 5},
    Churn = #{servers => 5, churn => true},
    Lease = #{servers => 3, churn => true, read_lease_ms => 200, election_timeout_ms => 200},
    Quorum = Four#{propose_to => quorum},
    Member = Five#{reconfigure => true},
    Loss = Five#{storage_loss => true},
    Rows = #{servers => 4, quorum => {grid, [ids([1, 2]), ids([3, 4])]}},
    [
        calm(calm, #{}),
        faults(faults, #{}),
        faults(faults_flexible, Four),
        faults(faults_grid, Rows),
        faults(overloaded, #{max_pending => 2}),
        faults(churn, Churn),
        calm(membership_calm, Member),
        faults(membership, Member),
        faults(membership_churn, Member#{churn => true}),
        faults(membership_churn_leases, Member#{churn => true, read_lease_ms => 40}),
        calm(quorum_calm, Quorum),
        faults(quorum, Quorum),
        faults(quorum_grid, Rows#{propose_to => quorum}),
        faults(quorum_churn, Churn#{propose_to => quorum}),
        faults(quorum_membership_leases, Member#{propose_to => quorum, read_lease_ms => 40}),
        faults(leases, #{read_lease_ms => 40}),
        faults(leases_churn, Churn#{read_lease_ms => 40}),
        faults(leases_flexible_churn, Four#{churn => true, read_lease_ms => 40}),
        faults(leases_long, Lease),
        faults(leases_clock_drift, Lease#{clock_drift => 6}),
        faults(storage_loss, Loss),
        faults(storage_loss_grid, Loss#{quorum => {grid, [ids([1, 2]), ids([3, 4]), ids([5])]}}),
        faults(storage_loss_supplied, Loss#{supplied_incarnations => true}),
        faults(gates, #{gates => true}),
        faults(gates_churn, Churn#{gates => true}),
        faults(gates_leases, #{gates => true, read_lease_ms => 40}),
        calm(upgrade_calm, #{upgrade => true}),
        faults(upgrade, #{upgrade => true}),
        faults(upgrade_snapshots, #{upgrade => true, servers => 5, snapshot_interval => 5}),
        faults(passive, #{passive => true}),
        faults(passive_flexible, Four#{passive => true}),
        faults(passive_gates, #{passive => true, gates => true}),
        calm(formation_first_calm, #{seeded => first}),
        faults(formation_all, #{seeded => all}),
        faults(formation_first, #{seeded => first}),
        faults(formation_membership, Member#{seeded => first}),
        faults(formation_storage_loss, Loss#{seeded => all}),
        faults(dets, #{disk => dets}),
        faults(dets_flexible, Four#{disk => dets}),
        {wal, fun(Seed) -> peace_dst_tests:wal(Seed, #{}) end},
        {wal_flexible, fun(Seed) -> peace_dst_tests:wal(Seed, Four) end},
        {disk_errors, fun(Seed) -> peace_dst_tests:wal(Seed, #{disk_errors => 0.01}) end},
        {disk_errors_flexible, fun(Seed) -> peace_dst_tests:wal(Seed, Four#{disk_errors => 0.01}) end},
        faults(slow_snapshots, #{chunk_ms => 2}),
        faults(slow_snapshots_churn, Churn#{chunk_ms => 2}),
        faults(sessions, #{retry => pipeline}),
        faults(sessions_overloaded, #{retry => pipeline, max_pending => 2}),
        faults(sessions_churn, Churn#{retry => pipeline}),
        faults(mailbox_limit, #{max_mailbox => 2}),
        faults(mailbox_limit_sessions, #{max_mailbox => 2, retry => pipeline}),
        faults(mailbox_limit_one, #{max_mailbox => 1, retry => pipeline}),
        faults(mailbox_limit_churn, Churn#{max_mailbox => 2, retry => pipeline})
    ].

%% Workloads with a planted bug. A sweep runs one of them only when the
%% workload is named. They show that the sweep and the report can fail.
planted() ->
    [faults(planted_unsafe_quorums, #{mode => unsafe_quorums})].

faults(Name, Config) ->
    {Name, fun(Seed) -> peace_dst_tests:opts(Seed, Config) end}.

calm(Name, Config) ->
    {Name, fun(Seed) -> peace_dst_tests:calm(Seed, Config) end}.

ids(Is) ->
    [peace_dst:id(I) || I <- Is].

%% Runs `Count' seeds from `First' on. The arguments follow `-extra':
%%   Dir       the directory of the results
%%   Workload  the name of a workload, or `all'
%%   First     the first seed
%%   Count     the number of seeds
%%   Deadline  no run starts after this time, in seconds of Unix time
%%
%% Writes one JSON object for each failure to `Dir/failures-First.jsonl' and
%% the number of runs to `Dir/runs-First'. Prints one line that starts with
%% `DISCARDED' for each discarded run. The exit status is 0 if the results
%% are complete, whether or not a run failed.
main() ->
    [Dir, Name, First0, Count, Deadline0] = init:get_plain_arguments(),
    First = list_to_integer(First0),
    Deadline = list_to_integer(Deadline0),
    Workloads = select(Name),
    ok = peace_dst:reset_stats(),
    Failures = filename:join(Dir, "failures-" ++ First0 ++ ".jsonl"),
    RunsFile = filename:join(Dir, "runs-" ++ First0),
    Watchdog = spawn_link(fun() -> watchdog(Failures, RunsFile) end),
    Runs = [
        {Workload, Seed}
     || Seed <- lists:seq(First, First + list_to_integer(Count) - 1), Workload <- Workloads
    ],
    Done = run_all(Runs, Deadline, Watchdog, Failures, 0),
    Watchdog ! stop,
    ok = file:write_file(RunsFile, integer_to_list(Done)),
    halt(0).

select("all") ->
    workloads();
select(Name) ->
    case [W || W = {N, _} <- workloads() ++ planted(), atom_to_list(N) =:= Name] of
        [Workload] ->
            [Workload];
        [] ->
            io:format("There is no workload ~s. The workloads are:~n", [Name]),
            [io:format("  ~s~n", [N]) || {N, _} <- workloads() ++ planted()],
            halt(2)
    end.

run_all([], _Deadline, _Watchdog, _Failures, Done) ->
    Done;
run_all([{{Name, Options}, Seed} | Runs], Deadline, Watchdog, Failures, Done) ->
    case erlang:system_time(second) >= Deadline of
        true ->
            Done;
        false ->
            Watchdog ! {run, Name, Seed, Done},
            case run(Options(Seed)) of
                ok ->
                    run_all(Runs, Deadline, Watchdog, Failures, Done + 1);
                First = {failed, _, _, _} ->
                    %% The run is repeated in the same node. A seed
                    %% determines a run, so a second result that differs
                    %% shows a fault of the simulation.
                    Watchdog ! {run, Name, Seed, Done},
                    Second = run(Options(Seed)),
                    case judge(First, Second) of
                        {discard, Detail} ->
                            io:format("DISCARDED ~s seed ~b: ~0tp~n", [Name, Seed, Detail]);
                        {report, Kind, Check, Detail, Reproduced} ->
                            ok = record(Failures, Name, Seed, Kind, Check, Detail, Reproduced)
                    end,
                    case Second of
                        {exception, Detail2} ->
                            ok = record(Failures, Name, Seed, harness, exception, Detail2, false),
                            Done + 1;
                        _ ->
                            run_all(Runs, Deadline, Watchdog, Failures, Done + 1)
                    end;
                {exception, Detail} ->
                    %% An exception can leave processes behind, so this node
                    %% runs no further seed.
                    ok = record(Failures, Name, Seed, harness, exception, Detail, false),
                    Done + 1
            end
    end.

%% Decides what the sweep does with a failed run, from the results of the run
%% and of a second run of the same seed.
%%
%% The check `suspect_run' means that no invariant was violated, but that the
%% real clock decided a part of the schedule, for example because the machine
%% stopped the node for a time. Such a run is discarded if the second run
%% passes. If the second run has another failure, the sweep reports the
%% failure of the second run.
judge({failed, _, suspect_run, Detail}, ok) ->
    {discard, Detail};
judge({failed, _, suspect_run, _}, {failed, Kind, Check, Detail}) when Check =/= suspect_run ->
    {report, Kind, Check, Detail, false};
judge({failed, Kind, Check, Detail}, {failed, Kind, Check, _}) ->
    {report, Kind, Check, Detail, true};
judge({failed, Kind, Check, Detail}, _) ->
    {report, Kind, Check, Detail, false}.

%% The kind of a failure is one of:
%%   safety       an invariant was violated
%%   convergence  the servers did not reach the same state, or no client
%%                received an answer, within the step limit
%%   harness      the run ended without a result that can be used
run(Opts) ->
    try
        Result = eta_run:run(peace_dst, Opts),
        case {maps:get(outcome, Result), eta_run:audit(Result)} of
            {ok, ok} -> ok;
            {ok, Suspect} -> {failed, harness, suspect_run, Suspect};
            {{violation, V = #{property := P}}, _} -> {failed, kind(P), P, V};
            {{error, Reason}, _} -> {failed, harness, label(Reason), Reason}
        end
    catch
        Class:Reason1:Stack -> {exception, {Class, Reason1, Stack}}
    end.

kind(converged) -> convergence;
kind(nothing_acknowledged) -> convergence;
kind(_) -> safety.

label(Reason) when is_atom(Reason) -> Reason;
label(Reason) when is_tuple(Reason), is_atom(element(1, Reason)) -> element(1, Reason);
label(_) -> error.

record(File, Name, Seed, Kind, Check, Detail, Reproduced) ->
    Text = unicode:characters_to_binary(string:slice(io_lib:format("~tp", [Detail]), 0, ?DETAIL_CHARS)),
    io:format("FAILED ~s seed ~b: ~s ~s~n", [Name, Seed, Kind, Check]),
    Line = json:encode(#{
        workload => Name,
        seed => Seed,
        kind => Kind,
        check => Check,
        reproduced => Reproduced,
        detail => Text
    }),
    file:write_file(File, [Line, $\n], [append]).

%% Ends the node when a run takes longer than `?RUN_TIMEOUT', and records
%% the run as a failure.
watchdog(Failures, RunsFile) ->
    receive
        {run, Name, Seed, Done} -> watch(Failures, RunsFile, Name, Seed, Done);
        stop -> ok
    end.

watch(Failures, RunsFile, Name, Seed, Done) ->
    receive
        {run, Name1, Seed1, Done1} -> watch(Failures, RunsFile, Name1, Seed1, Done1);
        stop -> ok
    after ?RUN_TIMEOUT ->
        ok = record(Failures, Name, Seed, harness, run_timeout, {limit_ms, ?RUN_TIMEOUT}, false),
        ok = file:write_file(RunsFile, integer_to_list(Done + 1)),
        halt(0)
    end.
