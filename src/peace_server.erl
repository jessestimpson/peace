%% @doc One member of a peace cluster. This module is the process that runs
%% `peace_core'.
%%
%% `peace_core' computes the effects. This module performs them. This
%% module:
%%
%% <ul>
%% <li>owns the timers and the mailbox, and starts the storage process
%%   `peace_writer', which owns the storage handle,</li>
%% <li>converts calls, casts and timeouts into `peace_core' events, and</li>
%% <li>performs the effects that `peace_core' returns.</li>
%% </ul>
%%
%% The important rule in this module is about ordering. This module
%% performs an effect only after every storage write that the effect
%% depends on has returned. Paxos does not tolerate the failure in which a
%% promise or an acceptance reaches a peer and is then lost in a restart.
%% `perform/2' states which effects depend on which writes.
%%
%% This module handles the events that are in the mailbox as a group and
%% sends one storage write for the group to `peace_writer'. See
%% `handle_event/2'. This module does not wait for the write, except for a
%% write that contains a promise.
%%
%% This module sends a snapshot to another server in chunks, and gives a
%% snapshot that arrived in chunks to `peace_core' as one `install'
%% message. See `peace_transfer'.
%%
%% If the storage backend fails to open or to write, the server stops and
%% is not restarted. See `start_writer/2' and "Failure" in `peace_writer'.
-module(peace_server).

-behaviour(gen_server).

-include("peace.hrl").
-include("peace_eta.hrl").
-include("peace_msg.hrl").
-eta_observe({state, [core, inflight, snapshots]}).

-export([start_link/1, start/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-export_type([step/0]).

-ifdef(TEST).
-export([coalesce/1, merge_batches/1]).
-endif.

-ifdef(DST).
%% In a simulated run, this macro writes one line to the log of the run for
%% each event that this server handles.
-define(LOG_EVENT(Event, Core),
    ?ETA_LOG({peace, peace_core:id(Core), log_event(Event), peace_core:role(Core)})
).
%% A simulated run reads the state that a server published when the last
%% callback of the server returned. `await_writes/1' waits inside a callback
%% while the storage process writes. This macro publishes the state before
%% the wait, so that a check that runs during the wait compares the disk
%% with the state that the write belongs to.
-define(PUBLISH(State),
    put(eta_observe:key(), #{
        core => State#state.core,
        inflight => State#state.inflight,
        snapshots => State#state.snapshots
    })
).
%% Counts an occurrence for the statistics of the simulation.
%% The macro writes to the table of `peace_dst' if the table exists, and
%% does not call `peace_dst'. Another application can then run peace under
%% eta without the harness of peace.
-define(COUNT(Key),
    case ets:whereis(peace_dst_stats) of
        undefined ->
            ok;
        _ ->
            _ = ets:update_counter(peace_dst_stats, Key, 1, {Key, 0}),
            ok
    end
).
-else.
-define(COUNT(Key), ok).
-define(PUBLISH(State), ok).
-define(LOG_EVENT(Event, Core), ok).
-endif.

%% The binary virtual heap of a process while the process encodes a snapshot,
%% in words (8 MB). See `allow_binaries/1'.
-define(ENCODER_BIN_VHEAP_WORDS, 1048576).

%% The maximum number of events in one group. See `handle_event/2'.
-define(MAX_GROUP, 256).

%% A `propose' or an `accept' that `coalesce/1' builds from several
%% messages to one peer. `parts' holds the entries or the indexes of each
%% message that was added, newest first. A built message is never sent.
-record(built_propose, {
    epoch :: peace:epoch(),
    parts :: [[{peace:index(), peace_core:value()}]],
    commit_index :: peace:index(),
    stamp :: integer()
}).
-record(built_accept, {
    epoch :: peace:epoch(),
    parts :: [[peace:index()]],
    stamp :: integer()
}).

-record(state, {
    core :: peace_core:core(),
    %% The steps of the group of events that this server handles, newest
    %% first. See `handle_event/2'.
    steps = [] :: [core_step()],
    %% The rate of the clock of this server, as a fraction. See
    %% `clock_rate/1'.
    clock_rate = {1, 1} :: {pos_integer(), pos_integer()},
    %% The storage process. See `peace_writer'.
    writer :: pid(),
    %% `sent_seq' is the sequence number of the last write that was sent to
    %% the storage process. `returned_seq' is the sequence number of the
    %% last write that has returned. `inflight' holds the writes between the
    %% two, in order.
    sent_seq = 0 :: non_neg_integer(),
    returned_seq = 0 :: non_neg_integer(),
    inflight = [] :: [{pos_integer(), peace_storage:batch()}],
    %% The snapshot that the storage process stores, and the snapshot that
    %% waits for it, in order. A snapshot has no sequence number. See
    %% `send_write/2'.
    snapshots = [] :: [peace_storage:batch()],
    %% The rest of the snapshot that is stored as a stream: an encoder, or
    %% the chunks of a received snapshot. See `start_snapshot/2'.
    stream ::
        undefined
        | {encoder, peace_snapshot:encoder(), EarlierVheap :: non_neg_integer()}
        | {chunks, [binary()], peace_transfer:id()},
    %% The machine, and the form in which the backend receives a snapshot.
    machine :: peace_machine:machine(),
    snapshot_form :: peace_storage:snapshot_form(),
    %% The transfer id and the bytes of each snapshot in `snapshots' that
    %% this server received, by index. See `install_received/3'.
    received = #{} :: #{peace:index() => {peace_transfer:id(), binary()}},
    %% The configuration that this server has applied, and the write that
    %% made it durable. See "The write of a configuration".
    config_write :: config_write(),
    %% The `accept' messages that wait for a write. Each element holds the
    %% sequence number of the write and the effects, in order.
    held_accepts = [] :: [{pos_integer(), [peace_core:effect()]}],
    election_ms :: pos_integer(),
    heartbeat_ms :: pos_integer(),
    timers = #{} :: #{election | heartbeat => reference()},
    %% The nodes to which a connection attempt is in progress. See
    %% `send_noconnect/3'.
    connecting = #{} :: #{node() => reference()},
    %% The `stored' events of the writes that have returned and that
    %% `peace_core' has not yet handled. See `handle_event/2'.
    stored_events = [] :: [peace_core:event()],
    %% The snapshots that this server sends and receives in chunks. See
    %% `peace_transfer'.
    transfer :: peace_transfer:t(),
    %% The monitor of the process that encodes a snapshot, if one runs.
    encoder :: undefined | reference(),
    %% The number of client requests that this server holds unhandled. See
    %% "The mailbox limit".
    max_mailbox :: pos_integer() | infinity,
    %% The client requests that were taken from the mailbox and that
    %% `peace_core' has not yet handled, as events, oldest first.
    backlog = queue:new() :: queue:queue(peace_core:event()),
    backlog_len = 0 :: non_neg_integer(),
    %% Whether a `peace_backlog' message to this process is in the mailbox.
    backlog_note = false :: boolean(),
    %% `versions' is the range of message versions that this server
    %% handles. `peer_versions' holds the range of each server from which
    %% this server has received an envelope, by address. See `peace_wire'.
    versions :: peace_wire:range(),
    peer_versions = #{} :: #{term() => peace_wire:range()},
    %% Whether this server sends a message in a version that the receiver
    %% handles. This field is false only in a test build with the planted
    %% bug `unsafe_send_latest'. This server then sends every message in the
    %% latest version of this server.
    choose_version = true :: boolean(),
    %% The versions of messages that this server has refused, with the node
    %% that sent them. See "Versions".
    refused_versions = #{} :: #{{node(), term()} => true},
    %% The gate of this server, and whether the gate was open when this
    %% server last called it. See "The gate".
    gate :: undefined | {module(), atom(), [term()]},
    gate_open = true :: boolean(),
    %% A function that is called with every step of `peace_core'. It is set
    %% only in a test build. See `tracer/1'.
    tracer :: undefined | fun((step()) -> term())
}).

%% `Applied' is the configuration that this server has applied, with its
%% index. `Seq' is the sequence number of a write that was synced and that
%% covers the entry of the configuration. `InSnapshot' is whether that write
%% held a snapshot.
-type config_write() ::
    {
        Applied :: {non_neg_integer(), peace_core:config()},
        Seq :: non_neg_integer(),
        InSnapshot :: boolean()
    }.

%% One step of `peace_core', for trace validation against the TLA+ model.
%% A step contains:
%%   - the id of the server,
%%   - the event (`init' on start),
%%   - the core state before the event (`undefined' on start),
%%   - the core state after the event, and
%%   - the effects. The step is reported before the effects are performed.
-type step() ::
    {
        peace:server_id(),
        init | peace_core:event(),
        undefined | peace_core:core(),
        peace_core:core(),
        [peace_core:effect()]
    }
    | {performed, peace:server_id()}.

%% A step as `step_core/2' records it. The id of such a step is the member.
%% The type `step()' declares the id as `peace:server_id()', which is true
%% only for the `init' step.
-type core_step() ::
    {
        peace:member(),
        peace_core:event(),
        peace_core:core(),
        peace_core:core(),
        [peace_core:effect()]
    }.

-spec start_link(peace:server_config()) -> {ok, pid()} | {error, term()}.
start_link(Config = #{id := {Name, _Node}}) ->
    gen_server:start_link({local, Name}, ?MODULE, Config, []).

%% @doc Starts a server without a link to the caller. This function is for
%% callers that are not supervisors.
-spec start(peace:server_config()) -> {ok, pid()} | {error, term()}.
start(Config = #{id := {Name, _Node}}) ->
    gen_server:start({local, Name}, ?MODULE, Config, []).

init(Config = #{id := Id}) ->
    ?ETA_LABEL(Id),
    case check_lease(Config) of
        ok ->
            start_writer(Id, Config);
        {error, Reason} ->
            {stop, Reason}
    end.

%% The quorum system is checked when the cluster is formed and when the
%% members change. See `form/4' and `reconfigure/3' in `peace_core_membership'.
%%
%% The limit of the read lease is not needed for safety. With a longer
%% lease, a follower would still be bound by the lease when the election
%% timeout of the follower expired, and the follower would only wait again.
check_lease(Config = #{read_lease_ms := LeaseMs}) ->
    ElectionMs = maps:get(election_timeout_ms, Config, ?DEFAULT_ELECTION_TIMEOUT_MS),
    case is_integer(LeaseMs) andalso LeaseMs >= 1 andalso LeaseMs =< ElectionMs of
        true ->
            ok;
        false ->
            {error, {read_lease_must_not_exceed_election_timeout, LeaseMs, ElectionMs}}
    end;
check_lease(_Config) ->
    ok.

start_writer(Id, Config) ->
    {StorageMod, StorageArgs} = maps:get(storage, Config, default_storage()),
    case peace_writer:start_link(Id, StorageMod, StorageArgs) of
        {ok, Writer, Opened} ->
            identify(Config, Writer, Opened);
        {error, Reason} ->
            {stop, {storage_failed, Reason}}
    end.

%% The default backend is the write-ahead log, in the directory that the
%% application environment variable `data_dir' names.
default_storage() ->
    {peace_storage_wal, #{dir => application:get_env(peace, data_dir, "peace_data")}}.

%% == Member identity ==
%%
%% A member is identified by `{Name, Node, Incarnation}'. `{Name, Node}' is
%% the address of the server. A server creates its incarnation when it
%% starts and recovers no stored state, and stores the incarnation before it
%% handles any message. The incarnation therefore changes when the stored
%% state of the server is lost.
%%
%% The incarnation is 16 random bytes, unless the storage backend supplies
%% one. A backend supplies an incarnation with the key `incarnation' in the
%% result of `open/2'. See `peace_storage:stored()'. The backend then
%% guarantees what the random bytes otherwise give: the value is never used
%% a second time at the address after the stored state was lost.
%%
%% Every message between servers names the incarnation of the sender and of
%% the destination. A server drops a message that names another incarnation
%% as the destination. A server that has lost its stored state therefore
%% never answers as the member that it was. `replace_request' is the only
%% message that is sent to an address without an incarnation.
%%
%% A server does not start if its storage holds:
%%
%% <ul>
%% <li>the state of a server on another node,</li>
%% <li>a promise, an entry or a snapshot without an incarnation, or</li>
%% <li>data in a format that is later than the format of this version of
%%   peace. See "Versions".</li>
%% </ul>
%%
%% == Versions ==
%%
%% Three numbers are defined in `peace.hrl'. All are 1.
%%
%% `?MSG_VERSION_MIN' and `?MSG_VERSION' are the earliest and the latest
%% version of the messages between servers that this version of peace
%% handles. Every message names its version and the range of the server
%% that sent it, in an envelope that is the same in every version. A
%% server sends a message in the latest version that the server and the
%% receiver both handle. A server drops a message of a version outside its
%% range, tells the sender its range, and logs a warning once for each
%% node and version. To the sender, a dropped message is a lost message.
%% See `peace_wire'.
%%
%% `?STORED_FORMAT' is the format of the data that a server stores: the
%% promise, the entries, the snapshot and `meta'. A server stores the
%% number in `meta' when it creates its identity. All stored data of a
%% server has that one format. Stored `meta' without the number has
%% format 1.
%%
%% The rule for a later version of peace that changes the stored format: a
%% server that opens data of an earlier format converts all of it and
%% writes it back in one batch, with the new number in `meta', before it
%% handles a message. A batch is atomic (see `peace_storage:batch()'), so
%% the stored data never has two formats. The rules for a later version
%% that changes the messages are in `peace_wire'.
%%
%% == Upgrade of a running cluster ==
%%
%% Two versions of peace can run in one cluster when their ranges of
%% message versions have a common version. The procedure for an upgrade:
%%
%% <ol>
%% <li>Check that every member runs the same version of peace and that the
%%   cluster has a leader.</li>
%% <li>Stop one server, install the later version of peace and start the
%%   server.</li>
%% <li>Wait until `overview/1' of the leader shows that server with the
%%   range of the later version under `message_versions', and until the
%%   server has applied the values that the cluster decided.</li>
%% <li>Repeat steps 2 and 3 for every other member.</li>
%% </ol>
%%
%% No step switches the cluster to the later message version. Each pair
%% of servers uses the later version from the first message after both
%% servers handle it.
%%
%% A server that has not converted its stored data can be started again
%% with the earlier version of peace. A server does not start on data of a
%% later format, so a version of peace that changes the stored format
%% cannot be replaced by the earlier version on that data.
%%
%% The write-ahead log has a format version of its own, in the header of
%% each file. That version covers the layout of the file. See
%% `peace_storage_wal'.
%%
%% The requests of a client, which are `gen_server' calls and casts, have
%% no version.
identify(Config = #{id := {Name, Node}}, Writer, Opened) ->
    Stored = maps:remove(incarnation, Opened),
    case Stored of
        #{meta := #{node := StoredNode, format := Format}}
                when StoredNode =:= Node, Format > ?STORED_FORMAT ->
            {stop, {stored_format, Format, ?STORED_FORMAT}};
        #{meta := #{node := StoredNode, incarnation := Incarnation}} when StoredNode =:= Node ->
            init_state(Config#{member => {Name, Node, Incarnation}}, Writer, Stored);
        #{meta := #{node := StoredNode}} ->
            {stop, {stored_state_of_another_node, StoredNode}};
        #{} ->
            create_identity(Config, Writer, Opened)
    end.

%% Creates the identity of a server whose storage holds no identity.
create_identity(Config = #{id := Id = {Name, Node}}, Writer, Opened) ->
    Stored = maps:remove(incarnation, Opened),
    case is_blank(Stored) of
        false ->
            {stop, stored_state_without_incarnation};
        true ->
            Incarnation = supplied_or_new_incarnation(Opened, Config),
            Meta = #{node => Node, incarnation => Incarnation, format => ?STORED_FORMAT},
            ok = store_identity(Writer, Meta),
            ok = log_start_without_stored_state(Id, maps:get(rejoin, Config, [])),
            Member = {Name, Node, Incarnation},
            init_state(Config#{member => Member}, Writer, Stored#{meta => Meta})
    end.

%% Whether the storage holds no promise, no entry and no snapshot.
is_blank(Stored) ->
    Data = maps:remove(meta, Stored),
    Data =:= #{} orelse Data =:= #{entries => #{}}.

supplied_or_new_incarnation(#{incarnation := Supplied}, _Config) ->
    Supplied;
supplied_or_new_incarnation(_Opened, Config) ->
    new_incarnation(Config).

%% The call to `crypto' is module-qualified, so that a simulation can
%% substitute a seeded source.
%%
%% A test build may set `unsafe_fixed_incarnation'. A server then has the
%% same incarnation after it loses its stored state. This is a planted bug.
-ifdef(TEST).
new_incarnation(#{unsafe_fixed_incarnation := true}) ->
    <<0:128>>;
new_incarnation(_Config) ->
    crypto:strong_rand_bytes(16).
-else.
new_incarnation(_Config) ->
    crypto:strong_rand_bytes(16).
-endif.

%% The incarnation is stored before this server handles any message.
store_identity(Writer, Meta) ->
    ok = peace_writer:write(Writer, 0, #{meta => Meta}),
    receive
        #written{writer = Pid, seq = 0} when Pid =:= Writer ->
            ok
    end.

log_start_without_stored_state(Id, []) ->
    logger:notice(
        "peace server ~p started without stored state and has no configuration", [Id]
    );
log_start_without_stored_state(Id, Rejoin) ->
    logger:notice(
        "peace server ~p started without stored state and asks ~p to replace "
        "the member at its address",
        [Id, Rejoin]
    ).

init_state(Config = #{machine := Machine}, Writer, Opened) ->
    Read = fun(Position) -> peace_writer:read_snapshot(Writer, Position) end,
    case peace_storage:load_snapshot(Read, Machine, Opened) of
        {ok, Stored} ->
            init_core(Config, Writer, Stored);
        {error, Reason} ->
            {stop, {storage_failed, Reason}}
    end.

init_core(Config = #{id := Id, machine := Machine}, Writer, Stored) ->
    {StorageMod, _StorageArgs} = maps:get(storage, Config, default_storage()),
    ClockRate = clock_rate(Config),
    {Core, Effects} = peace_core:init(Config, Stored, now_ms(ClockRate)),
    ElectionMs = maps:get(election_timeout_ms, Config, ?DEFAULT_ELECTION_TIMEOUT_MS),
    ChunkBytes = maps:get(snapshot_chunk_bytes, Config, ?DEFAULT_SNAPSHOT_CHUNK_BYTES),
    State = #state{
        core = Core,
        tracer = tracer(Config),
        clock_rate = ClockRate,
        writer = Writer,
        machine = Machine,
        snapshot_form = peace_storage:snapshot_form(StorageMod),
        config_write = {peace_core:applied_config(Core), 0, false},
        transfer = peace_transfer:new(ChunkBytes, ElectionMs),
        election_ms = ElectionMs,
        heartbeat_ms = maps:get(heartbeat_ms, Config, max(1, ElectionMs div 5)),
        max_mailbox = maps:get(max_mailbox, Config, ?DEFAULT_MAX_MAILBOX),
        versions = peace_wire:range(Config),
        choose_version = not ?PLANTED(unsafe_send_latest, Config),
        gate = maps:get(gate, Config, undefined)
    },
    Started = perform(Effects, State),
    ok = report_step(Started, {Id, init, undefined, Core, Effects}),
    {ok, Started}.

-ifdef(TEST).
%% Read leases assume that the clocks of the servers run at nearly the same
%% rate. A test build can give a server a clock that runs at a different
%% rate, to test the margin of that assumption.
clock_rate(Config) ->
    maps:get(test_clock_rate, Config, {1, 1}).

%% A test build may supply a function that is called with each step. A test
%% uses the function to check a run against the model. See
%% `dst/peace_dst_trace' and `report_step/2'.
tracer(Config) ->
    maps:get(test_tracer, Config, undefined).
-else.
clock_rate(_Config) ->
    {1, 1}.

tracer(_Config) ->
    undefined.
-endif.

handle_call({value, Value}, From, State) ->
    {noreply, handle_request({value, From, Value}, State)};
handle_call({value, Value, Session}, From, State) ->
    {noreply, handle_request({value, From, Value, Session}, State)};
handle_call({reconfigure, NewConfig}, From, State) ->
    {noreply, handle_event({reconfigure, From, NewConfig}, State)};
handle_call({reconfigure, NewConfig, return_config}, From, State) ->
    {noreply, handle_event({reconfigure, {return_config, From}, NewConfig}, State)};
handle_call({form, NewConfig}, From, State) ->
    {noreply, handle_event({form, From, NewConfig}, State)};
handle_call({form, NewConfig, {machine_state, MachineState}}, From, State) ->
    {noreply, handle_event({form, From, NewConfig, {machine_state, MachineState}}, State)};
handle_call(activate, From, State) ->
    {noreply, handle_event({activate, From}, State)};
handle_call({replace, NewMembers}, From, State) ->
    {noreply, handle_event({replace, From, NewMembers}, State)};
handle_call({replace, NewMembers, return_config}, From, State) ->
    {noreply, handle_event({replace, {return_config, From}, NewMembers}, State)};
handle_call(stored_config, _From, State = #state{core = Core}) ->
    {reply, {ok, peace_core:id(Core), stored_config(State)}, State};
handle_call(identity, _From, State = #state{core = Core}) ->
    {reply, {ok, peace_core:id(Core), config_in_force(Core)}, State};
handle_call({consistent_query, Query}, From, State) ->
    {noreply, handle_request({query, From, Query}, State)};
handle_call({local_query, Query}, _From, State = #state{core = Core}) ->
    {reply, run_local_query(Query, Core), State};
handle_call(members, _From, State = #state{core = Core}) ->
    Addresses = lists:usort([peace_core:address(Member) || Member <- peace_core:members(Core)]),
    {reply, {ok, Addresses, peace_core:address(peace_core:leader(Core))}, State};
handle_call(overview, _From, State = #state{core = Core}) ->
    #state{versions = Versions, peer_versions = PeerVersions} = State,
    Overview = peace_core:overview(Core),
    {reply, Overview#{message_versions => #{own => Versions, peers => PeerVersions}}, State};
handle_call(_Other, _From, State) ->
    {reply, {error, unknown_call}, State}.

%% Returns the configuration that this server has applied if it is durable,
%% or `none'. See "The write of a configuration".
stored_config(#state{config_write = {{_Index, Config}, Seq, InSnapshot}} = State) ->
    #state{core = Core, returned_seq = Returned, snapshots = Snapshots} = State,
    {_AppliedIndex, Applied} = peace_core:applied_config(Core),
    IsStored = Seq =< Returned andalso (not InSnapshot orelse Snapshots =:= []),
    case IsStored andalso Config =:= Applied of
        true ->
            Config;
        false ->
            none
    end.

%% Returns the configuration in force at this server, or `none'.
config_in_force(Core) ->
    case peace_core:formed(Core) of
        true ->
            peace_core:config(Core);
        false ->
            none
    end.

run_local_query(Query, Core) ->
    try
        {ok, Query(peace_core:machine_state(Core)), peace_core:address(peace_core:leader(Core))}
    catch
        Class:Reason ->
            {error, {query_failed, Class, Reason}}
    end.

handle_cast({value, Value}, State) ->
    {noreply, handle_request({value, undefined, Value}, State)};
handle_cast({value, From = {peace_session, _Pid, _Label}, Value, Session}, State) ->
    {noreply, handle_request({value, From, Value, Session}, State)};
handle_cast(trigger_election, State) ->
    {noreply, handle_event(force_election, State)};
handle_cast(_Other, State) ->
    {noreply, State}.

handle_info(peace_backlog, State) ->
    {noreply, handle_backlog(State#state{backlog_note = false})};
handle_info({timeout, Ref, Timer}, State) ->
    {noreply, handle_timeout(Timer, Ref, State)};
handle_info(Envelope = #peace_msg{}, State) ->
    {noreply, handle_envelope(Envelope, State)};
handle_info(Envelope = #peace_chunk{}, State) ->
    {noreply, handle_envelope(Envelope, State)};
handle_info(#peace_versions{range = Range, from = Peer}, State) ->
    {noreply, learn_versions(Peer, Range, State)};
handle_info(#written{writer = Pid, seq = Seq}, State = #state{writer = Writer}) when Pid =:= Writer ->
    {noreply, handle_stored_events(writes_returned(Seq, State))};
handle_info(#snapshot_written{writer = Pid}, State = #state{writer = Writer, snapshots = [_ | _]})
        when Pid =:= Writer ->
    {noreply, drop_stored_snapshot(State)};
handle_info(#stream_chunk_written{writer = Pid}, State = #state{writer = Writer}) when Pid =:= Writer ->
    {noreply, store_next_chunk(State)};
handle_info(#peace_encoded{index = Index, chunks = Chunks, size = Size, crc = Crc}, State) ->
    {Transfer, Sends} = peace_transfer:encoded(Index, Chunks, Size, Crc, State#state.transfer),
    {noreply, send_transfer_msgs(Sends, State#state{transfer = Transfer})};
handle_info({'DOWN', Monitor, process, _Pid, _Reason}, State) ->
    {noreply, handle_down(Monitor, State)};
handle_info(_Other, State) ->
    {noreply, State}.

terminate(_Reason, #state{writer = Writer}) ->
    _ = (catch peace_writer:stop(Writer)),
    ok.

%% Handles the oldest request of the backlog. See "The mailbox limit".
handle_backlog(State = #state{backlog_len = 0}) ->
    State;
handle_backlog(State = #state{backlog = Backlog, backlog_len = Length}) ->
    {{value, Request}, Rest} = queue:out(Backlog),
    Popped = State#state{backlog = Rest, backlog_len = Length - 1},
    send_backlog_note(handle_event(Request, Popped)).

%% A timer that was cancelled or replaced after it fired is not in `timers'
%% with the reference of the message.
handle_timeout(Timer, Ref, State = #state{timers = Timers}) ->
    case maps:find(Timer, Timers) =:= {ok, Ref} of
        true ->
            handle_event(timeout_event(Timer), State#state{timers = maps:remove(Timer, Timers)});
        false ->
            State
    end.

timeout_event(election) ->
    election_timeout;
timeout_event(heartbeat) ->
    heartbeat_timeout.

%% Handles an envelope that holds a message of the protocol or of a
%% snapshot transfer. See `peace_wire'.
handle_envelope(Envelope = #peace_msg{version = Version, range = Range, from = Peer, body = Body}, State) ->
    open_envelope(Version, Range, Peer, Body, Envelope, State);
handle_envelope(Envelope = #peace_chunk{version = Version, range = Range, from = Peer, body = Body}, State) ->
    open_envelope(Version, Range, Peer, Body, Envelope, State).

open_envelope(Version, Range, Peer, Body, Envelope, State) ->
    Learned = learn_versions(Peer, Range, State),
    case peace_wire:handles(Version, Learned#state.versions) of
        true ->
            case peace_wire:decode(Version, Body) of
                {ok, Msg} ->
                    handle_decoded(Envelope, Msg, Learned);
                error ->
                    Learned
            end;
        false ->
            refuse_version(Version, Peer, Learned)
    end.

%% Drops a message of a version that this server does not handle, and
%% tells the sender the range of this server. The warning is logged once
%% for each node and version.
refuse_version(Version, Peer, State) ->
    Address = peace_core:address(Peer),
    Told = send_versions(Address, State),
    _ = ?COUNT(versions_refused),
    warn_of_refused_version(Version, node_of_address(Address), Told).

send_versions(Address = {_Name, _Node}, State = #state{core = Core, versions = Versions}) ->
    send_noconnect(Address, #peace_versions{range = Versions, from = peace_core:id(Core)}, State);
send_versions(_NoAddress, State) ->
    State.

node_of_address({_Name, Node}) ->
    Node;
node_of_address(_NoAddress) ->
    undefined.

warn_of_refused_version(Version, Node, State = #state{refused_versions = Refused}) ->
    case is_map_key({Node, Version}, Refused) of
        true ->
            State;
        false ->
            #state{core = Core, versions = Versions} = State,
            logger:warning(
                "peace server ~p drops messages of version ~p from ~p. It handles the versions ~p.",
                [peace_core:address(peace_core:id(Core)), Version, Node, Versions]
            ),
            State#state{refused_versions = Refused#{{Node, Version} => true}}
    end.

%% Handles a message that was decoded. A message of a snapshot transfer
%% with another destination is for another incarnation of this server.
handle_decoded(#peace_msg{from = Peer, to = Dest}, Msg, State) ->
    case is_for_this_member(Dest, Msg, State) of
        true ->
            handle_event({msg, Peer, Msg}, State);
        false ->
            State
    end;
handle_decoded(#peace_chunk{from = Peer, to = Dest}, TransferMsg, State = #state{core = Core}) ->
    case Dest =:= peace_core:id(Core) of
        true ->
            handle_transfer_msg(Peer, TransferMsg, State);
        false ->
            State
    end.

%% Whether a message is for this incarnation of this server.
is_for_this_member(any, replace_request, _State) ->
    true;
is_for_this_member(Dest, _Msg, #state{core = Core}) ->
    Dest =:= peace_core:id(Core).

%% Handles a message of a snapshot transfer. See `peace_transfer'.
handle_transfer_msg(Peer, #offer{id = Id}, State = #state{core = Core, clock_rate = ClockRate}) ->
    Now = now_ms(ClockRate),
    Commit = peace_core:commit_index(Core),
    {Transfer, Sends} = peace_transfer:offered(Peer, Id, Commit, Now, State#state.transfer),
    send_transfer_msgs(Sends, State#state{transfer = Transfer});
handle_transfer_msg(Peer, Chunk = #chunk{}, State) ->
    Now = now_ms(State#state.clock_rate),
    {Transfer, Sends, Install} = peace_transfer:chunk(Peer, Chunk, Now, State#state.transfer),
    install_received(Install, Peer, send_transfer_msgs(Sends, State#state{transfer = Transfer}));
handle_transfer_msg(Peer, #request{id = Id, offset = Offset}, State) ->
    {Transfer, Sends} = peace_transfer:request(Peer, Id, Offset, State#state.transfer),
    _ = ?COUNT(chunks_requested),
    send_transfer_msgs(Sends, State#state{transfer = Transfer}).

%% Decodes a snapshot after its last chunk arrived, and gives the snapshot to
%% `peace_core'. `peace_core' answers with a `persist' effect that holds the
%% same snapshot, and the write is sent while `handle_event/2' runs.
%% `start_snapshot/2' then stores the bytes that were received, and does not
%% encode the snapshot. The bytes are discarded if `peace_core' does not
%% install the snapshot.
install_received(none, _Peer, State) ->
    State;
install_received({received, Id = {Index, _Size, _Crc}, Bytes}, Peer, State) ->
    #state{machine = Machine, received = Received} = State,
    case peace_snapshot:decode(Machine, [Bytes]) of
        {ok, Snapshot} ->
            _ = ?COUNT(snapshots_received),
            Install = #install{index = Index, snapshot = Snapshot},
            Handled = handle_event({msg, Peer, Install}, State#state{received = Received#{Index => {Id, Bytes}}}),
            forget_received(Handled, Handled#state.snapshots);
        damaged ->
            State
    end.

%% A monitored process stopped. If the process encoded a snapshot and the
%% encoding succeeded, the result arrived before the `DOWN' message.
handle_down(Monitor, State = #state{encoder = Encoder, transfer = Transfer})
        when Monitor =:= Encoder ->
    State#state{encoder = undefined, transfer = peace_transfer:encode_failed(Transfer)};
handle_down(Monitor, State = #state{connecting = Connecting}) ->
    Others = maps:filter(fun(_Node, NodeMonitor) -> NodeMonitor =/= Monitor end, Connecting),
    State#state{connecting = Others}.

%% Records the range of message versions of the server that sent an
%% envelope.
learn_versions(Peer, Range = {Min, Max}, State = #state{peer_versions = PeerVersions})
        when is_integer(Min), is_integer(Max), 0 < Min, Min =< Max ->
    Address = peace_core:address(Peer),
    case PeerVersions of
        #{Address := Known} when Known =:= Range ->
            State;
        #{} ->
            State#state{peer_versions = PeerVersions#{Address => Range}}
    end;
learn_versions(_Peer, _Range, State) ->
    State.

%% == The mailbox limit ==
%%
%% A leader refuses a value when it holds `max_pending' undecided values.
%% `peace_core' makes that decision when it handles the value. A client
%% request that waits in the mailbox is not yet handled. `max_mailbox'
%% limits the client requests that wait. A client request is a value or a
%% consistent query.
%%
%% When the mailbox and the backlog together hold more than `max_mailbox'
%% messages, this module takes every client request out of the mailbox,
%% oldest first (`pull_requests/1'):
%%
%% <ul>
%% <li>While the backlog holds fewer than `max_mailbox' requests, the
%%   request is added to the backlog.</li>
%% <li>Every other request is refused. A leader answers
%%   `{error, overloaded}'. Another server answers
%%   `{error, {not_leader, Leader}}'. A value that was sent with
%%   `peace:propose_async/2' is dropped.</li>
%% </ul>
%%
%% The requests that are refused are therefore the newest. The values of
%% one session that are kept are a prefix of the values of that session, so
%% a refusal leaves no gap before a value that is kept.
%%
%% While the backlog holds a request:
%%
%% <ul>
%% <li>A client request that arrives is added to the backlog or refused. It
%%   is not handled before an older request.</li>
%% <li>`drain/2' handles the messages of peers and of the storage process
%%   before the requests of the backlog. A leader under load therefore
%%   continues to decide values and to send heartbeats.</li>
%% <li>`drain/2' adds each client request that it reads in the mailbox to
%%   the backlog, or refuses the request, also when the limit is not
%%   exceeded. The mailbox therefore holds no client request that
%%   `drain/2' has read. Without this step, the receive in `drain/2' tests
%%   every client request in the mailbox for each event of a group.</li>
%% <li>A `peace_backlog' message to this process is in the mailbox, so that
%%   the backlog is handled when no other message arrives.</li>
%% </ul>
%%
%% The limit is approximate. `message_queue_len' counts every message, and
%% the mailbox is read once for each group of events.

%% Handles a client request.
handle_request(Request, State = #state{backlog_len = 0}) ->
    case is_over_mailbox_limit(State) of
        false ->
            handle_group(Request, State);
        true ->
            _ = ?COUNT(shed_passes),
            send_backlog_note(pull_requests(keep_or_refuse(Request, State)))
    end;
handle_request(Request, State) ->
    send_backlog_note(limit_mailbox(keep_or_refuse(Request, State))).

limit_mailbox(State) ->
    case is_over_mailbox_limit(State) of
        true ->
            _ = ?COUNT(shed_passes),
            send_backlog_note(pull_requests(State));
        false ->
            State
    end.

is_over_mailbox_limit(#state{max_mailbox = infinity}) ->
    false;
is_over_mailbox_limit(#state{max_mailbox = Max, backlog_len = Length}) ->
    {message_queue_len, Queued} = erlang:process_info(self(), message_queue_len),
    Queued + Length > Max.

%% Takes every client request out of the mailbox. The patterns for calls and
%% casts are the message formats of `gen_server'.
pull_requests(State) ->
    receive
        {'$gen_call', From, {value, Value}} ->
            pull_requests(keep_or_refuse({value, From, Value}, State));
        {'$gen_call', From, {value, Value, Session}} ->
            pull_requests(keep_or_refuse({value, From, Value, Session}, State));
        {'$gen_call', From, {consistent_query, Query}} ->
            pull_requests(keep_or_refuse({query, From, Query}, State));
        {'$gen_cast', {value, Value}} ->
            pull_requests(keep_or_refuse({value, undefined, Value}, State));
        {'$gen_cast', {value, From = {peace_session, _Pid, _Label}, Value, Session}} ->
            pull_requests(keep_or_refuse({value, From, Value, Session}, State))
    after 0 ->
        State
    end.

%% Adds a client request to the backlog, or refuses the request.
keep_or_refuse(Request, State = #state{max_mailbox = Max, backlog_len = Length})
        when Length < Max ->
    State#state{backlog = queue:in(Request, State#state.backlog), backlog_len = Length + 1};
keep_or_refuse(Request, State = #state{core = Core}) ->
    _ = ?COUNT(shed_requests),
    ok = reply_to_client(request_client(Request), refusal_reply(Core)),
    State.

request_client({value, From, _Value}) ->
    From;
request_client({value, From, _Value, _Session}) ->
    From;
request_client({query, From, _Query}) ->
    From.

refusal_reply(Core) ->
    case peace_core:role(Core) of
        leader ->
            {error, overloaded};
        _ ->
            {error, {not_leader, peace_core:address(peace_core:leader(Core))}}
    end.

%% Makes sure that a `peace_backlog' message is in the mailbox while the
%% backlog holds a request.
send_backlog_note(State = #state{backlog_len = Length, backlog_note = false})
        when Length > 0 ->
    self() ! peace_backlog,
    State#state{backlog_note = true};
send_backlog_note(State) ->
    State.

%% Handles one event, and then every event that is already in the mailbox,
%% up to `?MAX_GROUP' events. The effects of all of these events are
%% performed together, with one storage write. See `perform/2'.
%%
%% `peace_core' handles a later event of the group before the effects of an
%% earlier event are performed. This is safe because `peace_core' is a pure
%% function.
handle_event(Event, State) ->
    handle_group(Event, limit_mailbox(State)).

handle_group(Event, State) ->
    Stepped = step(Event, State),
    Drained = drain(?MAX_GROUP - 1, Stepped),
    handle_stored_events(perform_steps(Drained)).

%% Each write that returned produced `stored' events. `peace_core' handles
%% them before any message that arrives later.
handle_stored_events(State = #state{stored_events = []}) ->
    State;
handle_stored_events(State = #state{stored_events = [Event | Rest]}) ->
    handle_event(Event, State#state{stored_events = Rest}).

%% Handles one event and adds the step to the group. If the gate opened or
%% closed since the last event, `peace_core' first handles a `gate' event.
%%
%% == The gate ==
%%
%% A server that is started with `gate => {Module, Function, Args}' calls
%% that function before it handles an event, and before it sends a message
%% that states a promise, an acceptance or a proposal. The function returns
%% whether the gate is open. While the gate is closed:
%%
%% <ul>
%% <li>`peace_core' behaves as a passive server. See "A passive server" in
%%   `peace_core'. A leader or a candidate steps down.</li>
%% <li>This module sends no `prepare', `promise', `propose', `accept',
%%   `prevote' or `prevote_ok' message. This covers an `accept' message that
%%   waited for a write while the gate closed.</li>
%% </ul>
%%
%% The function runs in the server process and must not block. An exception
%% of the function closes the gate.
step(Event, State = #state{gate = undefined}) ->
    step_core(Event, State);
step(Event, State = #state{gate_open = WasOpen}) ->
    IsOpen = gate_open(State),
    case IsOpen =:= WasOpen of
        true ->
            step_core(Event, State);
        false ->
            step_core(Event, step_core({gate, IsOpen}, State#state{gate_open = IsOpen}))
    end.

gate_open(#state{gate = undefined}) ->
    true;
gate_open(#state{gate = {Module, Function, Args}}) ->
    try apply(Module, Function, Args) of
        true ->
            true;
        _ ->
            false
    catch
        _:_ ->
            false
    end.

step_core(Event, State = #state{core = Core, clock_rate = ClockRate}) ->
    {NextCore, Effects} = peace_core:handle(Event, now_ms(ClockRate), Core),
    _ = ?LOG_EVENT(Event, NextCore),
    Step = {peace_core:id(NextCore), Event, Core, NextCore, Effects},
    Performed = perform_steps_before_snapshot(Effects, State),
    Performed#state{core = NextCore, steps = [Step | Performed#state.steps]}.

-ifdef(DST).
%% Returns the part of an event that the log of a simulated run holds.
log_event({msg, Peer, Msg}) when is_atom(Msg) ->
    {msg, Peer, Msg};
log_event({msg, Peer, Msg}) ->
    {msg, Peer, element(1, Msg)};
log_event({value, _From, _Value}) ->
    value;
log_event({value, _From, _Value, _Session}) ->
    value;
log_event({query, _From, _Query}) ->
    query;
log_event({reconfigure, _From, _NewConfig}) ->
    reconfigure;
log_event({form, _From, _NewConfig}) ->
    form;
log_event({form, _From, _NewConfig, _MachineState}) ->
    form;
log_event({activate, _From}) ->
    activate;
log_event({gate, Open}) ->
    {gate, Open};
log_event({replace, _From, _NewMembers}) ->
    replace;
log_event(Event) ->
    Event.
-endif.

%% A step that writes a snapshot starts a new group. The steps before it
%% are performed first. `peace_core' guarantees that every index under a
%% snapshot was written as decided by an earlier event. The separate group
%% keeps that guarantee for writes: no index is written as decided and
%% removed by a snapshot in the same write.
perform_steps_before_snapshot(_Effects, State = #state{steps = []}) ->
    State;
perform_steps_before_snapshot(Effects, State) ->
    case has_snapshot(Effects) of
        true ->
            perform_steps(State);
        false ->
            State
    end.

has_snapshot([]) ->
    false;
has_snapshot([{persist, #{snapshot := _Snapshot}} | _Rest]) ->
    true;
has_snapshot([_Effect | Rest]) ->
    has_snapshot(Rest).

%% Takes from the mailbox the messages that become `peace_core' events
%% without any other work in this module, and handles at most `Remaining'
%% of them. Every other message stays in the mailbox, and `gen_server'
%% delivers it after the group. The patterns for calls and casts are the
%% message formats of `gen_server'.
drain(0, State) ->
    State;
drain(Remaining, State = #state{core = Core, versions = {Min, Max}, writer = Writer}) ->
    Member = peace_core:id(Core),
    receive
        #peace_msg{version = Version, range = Range, from = Peer, to = Dest, body = Body}
                when Dest =:= Member, is_integer(Version), Version >= Min, Version =< Max ->
            drain(Remaining - 1, step_drained_msg(Version, Range, Peer, Body, State));
        #written{writer = Pid, seq = Seq} when Pid =:= Writer ->
            drain(Remaining, writes_returned(Seq, State));
        {'$gen_call', From, {value, Value}} ->
            drain_request({value, From, Value}, Remaining, State);
        {'$gen_call', From, {value, Value, Session}} ->
            drain_request({value, From, Value, Session}, Remaining, State);
        {'$gen_call', From, {consistent_query, Query}} ->
            drain_request({query, From, Query}, Remaining, State);
        {'$gen_cast', {value, Value}} ->
            drain_request({value, undefined, Value}, Remaining, State);
        {'$gen_cast', {value, From = {peace_session, _Pid, _Label}, Value, Session}} ->
            drain_request({value, From, Value, Session}, Remaining, State)
    after 0 ->
        drain_backlog(Remaining, State)
    end.

%% Handles a client request that `drain/2' took from the mailbox.
%%
%% While the backlog holds a request, that request is older than every
%% client request in the mailbox. A client request from the mailbox is then
%% added to the backlog or refused, and does not count as an event of the
%% group. See "The mailbox limit".
drain_request(Request, Remaining, State = #state{backlog_len = 0}) ->
    drain(Remaining - 1, step(Request, State));
drain_request(Request, Remaining, State) ->
    drain(Remaining, keep_or_refuse(Request, State)).

%% The mailbox holds no message for `drain/2'. The messages of peers and of
%% the storage process are therefore handled before the requests of the
%% backlog. This function handles the oldest request of the backlog.
drain_backlog(_Remaining, State = #state{backlog_len = 0}) ->
    State;
drain_backlog(Remaining, State = #state{backlog = Backlog, backlog_len = Length}) ->
    {{value, Request}, Rest} = queue:out(Backlog),
    Popped = State#state{backlog = Rest, backlog_len = Length - 1},
    drain(Remaining - 1, step(Request, Popped)).

%% Handles a message of the protocol that `drain/2' took from the mailbox.
step_drained_msg(Version, Range, Peer, Body, State) ->
    Learned = learn_versions(Peer, Range, State),
    case peace_wire:decode(Version, Body) of
        {ok, Msg} ->
            step({msg, Peer, Msg}, Learned);
        error ->
            Learned
    end.

%% Performs the effects of the steps of a group.
%%
%% A server with a tracer reports the steps before it performs their
%% effects. Such a server waits for the write of the group before any other
%% effect. See `perform/2'. If the server is killed during the wait, the
%% trace holds steps whose write may not have happened and whose other
%% effects were not performed. `peace_dst_trace' removes those steps. The
%% server reports `{performed, Id}' after the effects of a group, so that
%% only the steps of an unfinished group can be removed.
perform_steps(State = #state{steps = Steps}) ->
    lists:foreach(fun(Step) -> ok = report_step(State, Step) end, lists:reverse(Steps)),
    Performed = perform(effects_of_steps(Steps, []), State#state{steps = []}),
    ok = report_step(Performed, {performed, peace_core:id(Performed#state.core)}),
    Performed.

%% Returns the effects of the steps, oldest first. `Steps' holds the newest
%% step first.
effects_of_steps([], Effects) ->
    Effects;
effects_of_steps([{_Id, _Event, _CoreBefore, _CoreAfter, StepEffects} | Older], Effects) ->
    effects_of_steps(Older, StepEffects ++ Effects).

%% Calls the tracer with a step. See `tracer/1'.
-ifdef(TEST).
report_step(#state{tracer = undefined}, _Step) ->
    ok;
report_step(#state{tracer = Tracer}, Step) ->
    _ = Tracer(Step),
    ok.
-else.
report_step(_State, _Step) ->
    ok.
-endif.

%% Performs the effects of a group.
%%
%% The persist effects of the group are merged into one write, which is
%% sent to the storage process. Each other effect is performed as soon as
%% every write that the effect depends on has returned.
%%
%% == A write without a promise ==
%%
%% Most writes contain only entries: the proposals of this server as
%% leader, the proposals that this server accepts as a follower, and
%% `learned' entries. Some writes also contain a snapshot. This module does
%% not wait for such a write. While the write is in progress, this module
%% handles further events.
%%
%% A snapshot replaces decided entries with the state that they produce. No
%% effect depends on the write of a snapshot. If the server stops before
%% the write returns, the server restarts from the earlier snapshot and the
%% entries above it, which the storage still holds.
%%
%% The only effect that depends on such a write is the `accept' message,
%% which states that this server has stored a proposal. An `accept' message
%% is held until every write that was sent before it has returned. Every
%% other effect is performed at once:
%%
%% <ul>
%% <li>A `propose' message is the message of a proposer. A proposer does
%%   not have to store its proposal before it sends it. The leader therefore
%%   writes at the same time as the followers. This is the optimisation of
%%   section 10.2.1 of the Raft dissertation (Ongaro, 2014), "Writing to the
%%   leader's disk in parallel". It is not in the thesis. If the leader
%%   stops before its write returns, the leader restarts without its own
%%   acceptance, which is the same as a leader that never accepted its own
%%   proposal. The leader does not propose a second value in the same
%%   epoch, because the promise of the leader for its epoch was written
%%   before the leader sent its `prepare' messages.</li>
%% <li>A reply to a client, a machine effect and the commit index in a
%%   `propose' message depend on a decision. `peace_core' counts the
%%   acceptance of the leader only after the `stored' event, which this
%%   module sends after the write has returned. A decision therefore
%%   depends only on acceptances that are stored. See "The acceptance of
%%   the leader" in `peace_core'.</li>
%% <li>`learned' and `install' messages carry decided values.</li>
%% <li>`nack', `prevote', `prevote_ok' and `catchup' messages state nothing
%%   that the sender must store.</li>
%% </ul>
%%
%% == A write with a promise ==
%%
%% This module waits for a write that contains `promised', and then
%% performs the effects of the group. `prepare' and `promise'
%% messages occur only in such a group. The storage process performs writes
%% in order, so every earlier write has also returned. A `promise' message
%% reports the entries that this server has accepted, and every one of
%% those entries is then stored.
%%
%% == The write of a configuration ==
%%
%% A write that contains only decided entries is not synced. See
%% `merge_batches/1'. A write in which this server applies a configuration
%% is an exception, and is synced. The reason is the following. A server
%% that has applied `final(New)' needs quorums of `New' only. If the server
%% loses the record that the entry is decided, the server has the joint
%% configuration again. It then needs a phase-one quorum of the old
%% configuration too, and the old members may have been stopped. That is
%% safe, but the cluster can have no leader.
%%
%% `config_write' holds the configuration and the sequence number of the
%% write. `stored_config/1' returns the configuration after the write has
%% returned. `peace:change_members/4' and `peace:replace_member/3' wait
%% until a phase-two quorum returns the new configuration.
%%
%% == A server with a tracer ==
%%
%% A server that has a tracer waits for every write. Trace validation
%% compares each step with the TLA+ model, in which a server holds an entry
%% from the moment the server accepts it. A server that does not wait holds
%% an accepted entry in memory before the entry is stored, and loses the
%% entry if the server is killed before the write returns. That is safe,
%% because the `accept' message for the entry was not sent, but it is not a
%% behaviour of the model. With a tracer, the only steps that can be lost
%% are the steps of the group that the server was waiting for when it was
%% killed, and none of their effects was performed. Trace validation
%% therefore does not cover writes that are in progress. The simulation
%% and the Jepsen test cover them.
perform(Effects, State) ->
    {Batches, Others} = split_persists(Effects, [], []),
    Coalesced = coalesce(Others),
    {Merged, WithoutPromise} = merge_batches(Batches),
    {Write, Recorded} = sync_new_config(Merged, State),
    case WithoutPromise andalso State#state.tracer =:= undefined of
        true ->
            perform_without_wait(Write, Coalesced, Recorded);
        false ->
            perform_after_write(Write, Coalesced, Recorded)
    end.

%% See "The write of a configuration". If there is no write, the next write
%% is synced.
sync_new_config(Write, State) when map_size(Write) =:= 0 ->
    {Write, State};
sync_new_config(Write, State = #state{core = Core, config_write = {Recorded, _, _}}) ->
    case peace_core:applied_config(Core) of
        Applied when Applied =:= Recorded ->
            {Write, State};
        Applied ->
            ConfigWrite = {Applied, seq_of_write(Write, State), is_map_key(snapshot, Write)},
            {maps:remove(sync, Write), State#state{config_write = ConfigWrite}}
    end.

%% The sequence number that `send_write/2' gives to a write. A snapshot has
%% no sequence number.
seq_of_write(Write, #state{sent_seq = LastSeq}) ->
    case maps:size(maps:remove(snapshot, Write)) of
        0 ->
            LastSeq;
        _ ->
            LastSeq + 1
    end.

%% Returns the batches of the persist effects and the other effects, both in
%% order.
split_persists([], Batches, Others) ->
    {lists:reverse(Batches), lists:reverse(Others)};
split_persists([{persist, Batch} | Rest], Batches, Others) ->
    split_persists(Rest, [Batch | Batches], Others);
split_persists([Effect | Rest], Batches, Others) ->
    split_persists(Rest, Batches, [Effect | Others]).

%% See "A write without a promise".
perform_without_wait(Write, Effects, State) ->
    {Accepts, Others} = split_accepts(Effects, [], []),
    Sent = send_write(Write, State),
    hold_accepts(Accepts, perform_effects(Others, Sent)).

%% Returns the `accept' messages and the other effects, both in order.
split_accepts([], Accepts, Others) ->
    {lists:reverse(Accepts), lists:reverse(Others)};
split_accepts([Accept = {send, _Peer, #accept{}} | Rest], Accepts, Others) ->
    split_accepts(Rest, [Accept | Accepts], Others);
split_accepts([Effect | Rest], Accepts, Others) ->
    split_accepts(Rest, Accepts, [Effect | Others]).

%% See "A write with a promise" and "A server with a tracer".
perform_after_write(Write, Effects, State) ->
    perform_effects(Effects, await_writes(send_write(Write, State))).

%% Sends a write to the storage process.
%%
%% A snapshot is sent separately from the rest of the write, and without a
%% sequence number. The storage process performs later writes while it
%% stores the snapshot (see `peace_writer'), so the snapshot may be stored
%% after a write that was sent later. No effect waits for a snapshot:
%%
%% <ul>
%% <li>Until the snapshot is stored, storage holds the earlier snapshot and
%%   every entry that this server accepted. A server that restarts from that
%%   state is bound by every promise and every acceptance that it sent.</li>
%% <li>If the snapshot came from another server, storage may then hold
%%   entries above the index of the snapshot and no entries at some indexes
%%   below it. This server did not accept a value at those indexes. After a
%%   restart, this server asks for those indexes again.</li>
%% </ul>
%%
%% The storage process stores one snapshot at a time. A snapshot that
%% arrives while a snapshot is stored waits, and a later snapshot replaces
%% it. At most two snapshots are therefore held for storage, and the
%% mailbox of the storage process holds at most one. A snapshot that is
%% replaced is never stored. That is safe for the reasons above: storage
%% holds the earlier snapshot and every entry until a later snapshot is
%% stored, and the later snapshot has a higher index.
send_write(Write = #{snapshot := Snapshot}, State) ->
    SnapshotOnly = #{snapshot => Snapshot},
    send_write(maps:remove(snapshot, Write), queue_snapshot(SnapshotOnly, State));
send_write(Write, State) when map_size(Write) =:= 0 ->
    State;
send_write(Write, State = #state{writer = Writer, sent_seq = LastSeq, inflight = Inflight}) ->
    Seq = LastSeq + 1,
    ok = peace_writer:write(Writer, Seq, Write),
    State#state{sent_seq = Seq, inflight = Inflight ++ [{Seq, Write}]}.

%% Performs `accept' messages now if no write is in progress. Otherwise the
%% messages wait for the last write that was sent.
hold_accepts([], State) ->
    State;
hold_accepts(Accepts, State = #state{sent_seq = Sent, returned_seq = Returned})
        when Sent =:= Returned ->
    perform_effects(Accepts, State);
hold_accepts(Accepts, State = #state{sent_seq = Sent, held_accepts = Held}) ->
    State#state{held_accepts = Held ++ [{Sent, Accepts}]}.

%% Waits until every write that was sent has returned. A server with a
%% tracer also waits until every snapshot is stored. If the storage process
%% fails, it exits, and the link stops this process.
await_writes(State = #state{writer = Writer}) ->
    case is_write_awaited(State) of
        false ->
            State;
        true ->
            _ = ?PUBLISH(State),
            receive
                #written{writer = Pid, seq = Seq} when Pid =:= Writer ->
                    await_writes(writes_returned(Seq, State));
                #snapshot_written{writer = Pid} when Pid =:= Writer ->
                    await_writes(drop_stored_snapshot(State));
                #stream_chunk_written{writer = Pid} when Pid =:= Writer ->
                    await_writes(store_next_chunk(State))
            end
    end.

is_write_awaited(#state{sent_seq = Sent, returned_seq = Returned}) when Sent =/= Returned ->
    true;
is_write_awaited(#state{snapshots = []}) ->
    false;
is_write_awaited(#state{tracer = Tracer}) ->
    Tracer =/= undefined.

%% The storage process reports that every write up to `Seq' has returned.
%% This function performs the `accept' messages that waited for those
%% writes, and records the `stored' events of those writes.
writes_returned(Seq, State = #state{core = Core, inflight = Inflight, held_accepts = Held}) ->
    {Returned, StillInflight} =
        lists:splitwith(fun({WriteSeq, _Batch}) -> WriteSeq =< Seq end, Inflight),
    {Ready, StillHeld} =
        lists:splitwith(fun({WriteSeq, _Accepts}) -> WriteSeq =< Seq end, Held),
    StoredEvents = add_stored_events(Returned, peace_core:id(Core), State#state.stored_events),
    Recorded = State#state{
        returned_seq = Seq,
        inflight = StillInflight,
        held_accepts = StillHeld,
        stored_events = StoredEvents
    },
    perform_held_accepts(Ready, Recorded).

add_stored_events([], _Member, StoredEvents) ->
    StoredEvents;
add_stored_events([{_Seq, Batch} | Rest], Member, StoredEvents) ->
    add_stored_events(Rest, Member, StoredEvents ++ peace_core:stored_events(Member, Batch)).

perform_held_accepts([], State) ->
    State;
perform_held_accepts([{_Seq, Accepts} | Rest], State) ->
    perform_held_accepts(Rest, perform_effects(Accepts, State)).

%% The storage process reports that the snapshot that it stores is stored.
%% This function discards the encoding of that snapshot unless a transfer
%% reads it, and sends the snapshot that waits.
drop_stored_snapshot(State = #state{snapshots = [_Stored | Waiting], transfer = Transfer}) ->
    Released = forget_received(State#state{snapshots = [], transfer = peace_transfer:release(Transfer)}, Waiting),
    case Waiting of
        [] ->
            Released;
        [Next] ->
            start_snapshot(Next, Released)
    end.

%% See `send_write/2'.
queue_snapshot(SnapshotOnly, State = #state{snapshots = []}) ->
    start_snapshot(SnapshotOnly, State);
queue_snapshot(SnapshotOnly, State = #state{snapshots = [Storing]}) ->
    _ = ?COUNT(snapshots_waited),
    State#state{snapshots = [Storing, SnapshotOnly]};
queue_snapshot(SnapshotOnly, State = #state{snapshots = [Storing, _Replaced]}) ->
    _ = ?COUNT(snapshots_replaced),
    forget_received(State#state{snapshots = [Storing, SnapshotOnly]}, [Storing, SnapshotOnly]).

%% Keeps the received bytes of only the snapshots `Kept'.
forget_received(State = #state{received = Received}, Kept) ->
    Indexes = [Index || #{snapshot := {Index, _Snapshot}} <- Kept],
    State#state{received = maps:with(Indexes, Received)}.

%% Starts to store a snapshot.
%%
%% <ul>
%% <li>For a backend with the form `stream', this process sends one chunk at
%%   a time. It sends the next chunk when the storage process has stored the
%%   last one, and handles other messages between two chunks.
%%   <ul>
%%   <li>A snapshot that this server took is encoded one chunk at a time. The
%%     encoder refers to the state as of the snapshot. This process therefore
%%     holds the parts of that state that were replaced since, until the last
%%     chunk is encoded.</li>
%%   <li>For a snapshot that this server received, the chunks are the bytes
%%     that were received. The chunks are also given to the transfers. See
%%     "A received encoding" in `peace_transfer'.</li>
%%   </ul></li>
%% <li>For a backend with the form `term', the term is copied to the storage
%%   process.</li>
%% </ul>
start_snapshot(SnapshotOnly, State = #state{writer = Writer, snapshot_form = term}) ->
    ok = peace_writer:snapshot(Writer, SnapshotOnly),
    State#state{snapshots = [SnapshotOnly]};
start_snapshot(SnapshotOnly = #{snapshot := {Index, Snapshot}}, State = #state{snapshot_form = stream}) ->
    #state{writer = Writer, machine = Machine, transfer = Transfer, received = Received} = State,
    ChunkBytes = peace_transfer:chunk_bytes(Transfer),
    ok = peace_writer:stream_begin(Writer, Index),
    Started = State#state{snapshots = [SnapshotOnly]},
    case Received of
        #{Index := {Id, Bytes}} ->
            _ = ?COUNT(snapshots_stored_as_received),
            Chunks = peace_snapshot:divide(Bytes, ChunkBytes),
            store_next_chunk(adopt_encoding(Id, Chunks, Started#state{stream = {chunks, Chunks, Id}}));
        #{} ->
            _ = ?COUNT(snapshots_streamed),
            Encoder = peace_snapshot:encoder(Machine, Snapshot, ChunkBytes),
            Earlier = allow_binaries(ChunkBytes),
            store_next_chunk(Started#state{stream = {encoder, Encoder, Earlier}})
    end.

%% Sets the number of bytes of binaries that this process can create before
%% the runtime system collects its garbage, and returns the earlier setting.
%%
%% The encoding of a snapshot creates binaries of the size of the state in
%% total. With the default setting, they cause major garbage collections,
%% and each one copies the machine state. The number of these collections
%% and the time of each one grow with the state. For a map of small tuples
%% with an encoding of 200 MB, the encoding took 2,709 ms with 18 major
%% collections, and 329 ms with none with this setting (measured on
%% 2026-12-22, Erlang/OTP 28).
allow_binaries(ChunkBytes) ->
    %% The size is in words of 8 bytes, so the process can create at least 8
    %% chunks.
    process_flag(min_bin_vheap_size, max(?ENCODER_BIN_VHEAP_WORDS, ChunkBytes)).

store_next_chunk(State = #state{writer = Writer, stream = Stream}) ->
    case next_chunk(Stream) of
        {chunk, Chunk, Rest} ->
            _ = ?COUNT(stream_chunks),
            ok = peace_writer:stream_chunk(Writer, Chunk),
            State#state{stream = Rest};
        {done, Size, Crc} ->
            ok = peace_writer:stream_end(Writer, Size, Crc),
            State#state{stream = undefined}
    end.

next_chunk({chunks, [], {_Index, Size, Crc}}) ->
    {done, Size, Crc};
next_chunk({chunks, [Chunk | Rest], Id}) ->
    {chunk, Chunk, {chunks, Rest, Id}};
next_chunk({encoder, Encoder, Earlier}) ->
    case peace_snapshot:next(Encoder) of
        {chunk, Chunk, NextEncoder} ->
            {chunk, Chunk, {encoder, NextEncoder, Earlier}};
        Done ->
            _ = process_flag(min_bin_vheap_size, Earlier),
            Done
    end.

adopt_encoding(Id, Chunks, State = #state{core = Core, transfer = Transfer}) ->
    Floor = peace_core:snapshot_index(Core),
    {Adopted, Sends} = peace_transfer:adopt(Id, Chunks, Floor, Transfer),
    _ = Adopted =:= Transfer orelse ?COUNT(encodings_adopted),
    send_transfer_msgs(Sends, State#state{transfer = Adopted}).

%% Reduces the effects of a group to fewer effects with the same result.
%%
%% <ul>
%% <li>Consecutive `propose' messages of one epoch to one peer become one
%%   message. The message holds the entries of all of them, the highest
%%   commit index and the latest clock reading. The latest clock reading is
%%   correct for the lease, because the message is sent after that
%%   reading.</li>
%% <li>Consecutive `accept' messages of one epoch to one peer become one
%%   message, with the indexes of all of them and the latest clock reading
%%   that is echoed.</li>
%% <li>Only the last effect on each timer is kept.</li>
%% </ul>
%%
%% Two messages to one peer are consecutive if no other message to that peer
%% lies between them. The order of the messages to one peer is kept.
coalesce(Effects) ->
    coalesce(Effects, #{}, #{}, []).

%% `Building' maps a peer to the message that is being built for that peer.
%% `Timers' maps a timer to the last effect on that timer. `Coalesced' holds
%% the other effects of the result, in reverse order.
coalesce([], Building, Timers, Coalesced) ->
    Closed = close_built_msgs(lists:sort(maps:to_list(Building)), Coalesced),
    TimerEffects = [{timer, Timer, Action} || {Timer, Action} <- lists:sort(maps:to_list(Timers))],
    lists:reverse(Closed) ++ TimerEffects;
coalesce([{send, Peer, Msg} | Rest], Building, Timers, Coalesced) ->
    Built = maps:get(Peer, Building, none),
    case relation_to_built_msg(Msg, Built) of
        continues ->
            coalesce(Rest, Building#{Peer => extend_built_msg(Msg, Built)}, Timers, Coalesced);
        starts ->
            Closed = close_built_msg(Peer, Built, Coalesced),
            coalesce(Rest, Building#{Peer => start_built_msg(Msg)}, Timers, Closed);
        neither ->
            Closed = close_built_msg(Peer, Built, Coalesced),
            coalesce(Rest, maps:remove(Peer, Building), Timers, [{send, Peer, Msg} | Closed])
    end;
coalesce([{timer, Timer, Action} | Rest], Building, Timers, Coalesced) ->
    coalesce(Rest, Building, Timers#{Timer => Action}, Coalesced);
coalesce([Effect | Rest], Building, Timers, Coalesced) ->
    coalesce(Rest, Building, Timers, [Effect | Coalesced]).

%% Whether a message continues the message that is being built for the same
%% peer, starts a message that later messages can continue, or does neither.
%% `Built' is `none' if no message is being built for the peer.
relation_to_built_msg(#propose{epoch = Epoch}, #built_propose{epoch = BuiltEpoch})
        when Epoch =:= BuiltEpoch ->
    continues;
relation_to_built_msg(#accept{epoch = Epoch}, #built_accept{epoch = BuiltEpoch})
        when Epoch =:= BuiltEpoch ->
    continues;
relation_to_built_msg(#propose{}, _Built) ->
    starts;
relation_to_built_msg(#accept{}, _Built) ->
    starts;
relation_to_built_msg(_Msg, _Built) ->
    neither.

start_built_msg(#propose{epoch = Epoch, entries = Entries, commit_index = Commit, stamp = Stamp}) ->
    #built_propose{epoch = Epoch, parts = [Entries], commit_index = Commit, stamp = Stamp};
start_built_msg(#accept{epoch = Epoch, indexes = Indexes, stamp = Stamp}) ->
    #built_accept{epoch = Epoch, parts = [Indexes], stamp = Stamp}.

%% The `propose' keeps the clock reading of the newest message. The `accept'
%% keeps the latest clock reading that it echoes.
extend_built_msg(#propose{entries = Entries, commit_index = Commit, stamp = Stamp}, Built = #built_propose{}) ->
    #built_propose{parts = Parts, commit_index = BuiltCommit} = Built,
    Built#built_propose{parts = [Entries | Parts], commit_index = max(Commit, BuiltCommit), stamp = Stamp};
extend_built_msg(#accept{indexes = Indexes, stamp = Stamp}, Built = #built_accept{}) ->
    #built_accept{parts = Parts, stamp = BuiltStamp} = Built,
    Built#built_accept{parts = [Indexes | Parts], stamp = max(Stamp, BuiltStamp)}.

%% Adds the message that is being built for `Peer', if any, to `Coalesced'.
close_built_msg(_Peer, none, Coalesced) ->
    Coalesced;
close_built_msg(Peer, Built = #built_propose{parts = Parts}, Coalesced) ->
    #built_propose{epoch = Epoch, commit_index = Commit, stamp = Stamp} = Built,
    Entries = lists:append(lists:reverse(Parts)),
    Propose = #propose{epoch = Epoch, entries = Entries, commit_index = Commit, stamp = Stamp},
    [{send, Peer, Propose} | Coalesced];
close_built_msg(Peer, #built_accept{epoch = Epoch, parts = Parts, stamp = Stamp}, Coalesced) ->
    Indexes = lists:append(lists:reverse(Parts)),
    [{send, Peer, #accept{epoch = Epoch, indexes = Indexes, stamp = Stamp}} | Coalesced].

close_built_msgs([], Coalesced) ->
    Coalesced;
close_built_msgs([{Peer, Built} | Rest], Coalesced) ->
    close_built_msgs(Rest, close_built_msg(Peer, Built, Coalesced)).

%% Merges the batches of a group into one write.
%%   - A later batch overrides an earlier batch. For entries, the later
%%     batch overrides the earlier batch index by index.
%%   - A snapshot removes from the write every entry that the snapshot
%%     covers.
%%
%% The second element of the result is false if the write contains
%% `promised' or `meta'. See `perform/2'.
%%
%% A write that contains only `learned' entries has `sync => false'. A
%% `learned' entry records that an index is decided. The decision itself is
%% already durable, because a phase-two quorum has stored its acceptances.
%% If the `learned' entry is lost in a restart, the server holds the index
%% as accepted and learns again that it is decided. `perform/2' removes the
%% key if this server applies a configuration. See "The write of a
%% configuration".
-spec merge_batches([peace_storage:batch()]) -> {peace_storage:batch(), boolean()}.
merge_batches(Batches) ->
    {Fields, Entries} = merge_fields_and_entries(Batches, #{}, #{}),
    Floor = snapshot_index_of_write(Fields),
    Kept = lists:sort([Entry || Entry = {Index, _} <- maps:to_list(Entries), Index > Floor]),
    WithoutPromise = not (is_map_key(promised, Fields) orelse is_map_key(meta, Fields)),
    {merged_write(Fields, Kept), WithoutPromise}.

%% `Fields' holds the keys of the write other than `entries'. `Entries' maps
%% an index to the entry of the write at that index.
merge_fields_and_entries([], Fields, Entries) ->
    {Fields, Entries};
merge_fields_and_entries([Batch | Rest], Fields, Entries) ->
    BatchFields = maps:with([promised, meta, snapshot], Batch),
    BatchEntries = maps:get(entries, Batch, []),
    Merged = maps:merge(Fields, BatchFields),
    merge_fields_and_entries(Rest, Merged, put_entries(BatchEntries, Entries)).

put_entries([], Entries) ->
    Entries;
put_entries([{Index, Entry} | Rest], Entries) ->
    put_entries(Rest, Entries#{Index => Entry}).

snapshot_index_of_write(#{snapshot := {Index, _Snapshot}}) ->
    Index;
snapshot_index_of_write(_Fields) ->
    0.

merged_write(Fields, []) ->
    Fields;
merged_write(Fields, Kept) when map_size(Fields) =:= 0 ->
    case has_only_learned(Kept) of
        true ->
            #{entries => Kept, sync => false};
        false ->
            #{entries => Kept}
    end;
merged_write(Fields, Kept) ->
    Fields#{entries => Kept}.

has_only_learned([]) ->
    true;
has_only_learned([{_Index, {learned, _Value}} | Rest]) ->
    has_only_learned(Rest);
has_only_learned([_Entry | _Rest]) ->
    false.

perform_effects([], State) ->
    State;
perform_effects([Effect | Rest], State) ->
    perform_effects(Rest, perform_effect(Effect, State)).

perform_effect({send, Member, #install{index = Index, snapshot = Snapshot}}, State) ->
    offer_snapshot(Member, Index, Snapshot, State);
perform_effect({send, {any, Address}, Msg}, State) ->
    send_envelope(peace_msg, Address, any, Msg, State);
perform_effect({send, Member, Msg}, State) ->
    send_msg(Member, Msg, State);
perform_effect({reply, {return_config, From}, {ok, ok, Leader}}, State = #state{core = Core}) ->
    {_Index, Config} = peace_core:applied_config(Core),
    ok = reply_to_client(From, {ok, {config, Config}, Leader}),
    State;
perform_effect({reply, {return_config, From}, Reply}, State) ->
    ok = reply_to_client(From, Reply),
    State;
perform_effect({reply, From, Reply}, State) ->
    ok = reply_to_client(From, Reply),
    State;
perform_effect({timer, Timer, cancel}, State) ->
    cancel_timer(Timer, State);
perform_effect({timer, Timer, reset}, State) ->
    reset_timer(Timer, State);
perform_effect({machine, MachineEffects}, State) ->
    ok = perform_machine_effects(MachineEffects),
    State.

%% A snapshot is not sent as one message. See `peace_transfer'.
offer_snapshot(Member, Index, Snapshot, State = #state{core = Core}) ->
    SnapshotIndex = peace_core:snapshot_index(Core),
    {Transfer, Action} = peace_transfer:offer(Member, Index, SnapshotIndex, State#state.transfer),
    start_transfer(Action, Index, Snapshot, State#state{transfer = Transfer}).

start_transfer(none, _Index, _Snapshot, State) ->
    State;
start_transfer(encode, Index, Snapshot, State) ->
    start_encoder(Index, Snapshot, State);
start_transfer(Offer = {send, _Member, _Msg}, _Index, _Snapshot, State) ->
    send_transfer_msgs([Offer], State).

%% Starts a process that encodes a snapshot. The encoding of a large
%% snapshot takes long, and this process must not wait for it. The start of
%% the process copies the snapshot, except for the binaries of more than 64
%% bytes that the snapshot contains.
start_encoder(Index, Snapshot, State = #state{transfer = Transfer, machine = Machine}) ->
    Server = self(),
    ChunkBytes = peace_transfer:chunk_bytes(Transfer),
    {_Pid, Monitor} = erlang:spawn_monitor(fun() ->
        _ = allow_binaries(ChunkBytes),
        Encoder = peace_snapshot:encoder(Machine, Snapshot, ChunkBytes),
        {Chunks, Size, Crc} = encode_all(peace_snapshot:next(Encoder), []),
        Server ! #peace_encoded{index = Index, chunks = Chunks, size = Size, crc = Crc}
    end),
    State#state{encoder = Monitor}.

encode_all({chunk, Chunk, Encoder}, Chunks) ->
    encode_all(peace_snapshot:next(Encoder), [Chunk | Chunks]);
encode_all({done, Size, Crc}, Chunks) ->
    {lists:reverse(Chunks), Size, Crc}.

%% Sends a message of the protocol to a member. While the gate is closed,
%% this function does not send a message that `is_gated_msg/1' names. See
%% "The gate".
send_msg(Member, Msg, State) ->
    case is_gated_msg(Msg) andalso not gate_open(State) of
        true ->
            State;
        false ->
            send_envelope(peace_msg, peace_core:address(Member), Member, Msg, State)
    end.

%% Whether a message states a promise, an acceptance or a proposal, or asks
%% for one.
is_gated_msg(#prepare{}) ->
    true;
is_gated_msg(#promise{}) ->
    true;
is_gated_msg(#propose{}) ->
    true;
is_gated_msg(#accept{}) ->
    true;
is_gated_msg(#prevote{}) ->
    true;
is_gated_msg(#prevote_ok{}) ->
    true;
is_gated_msg(_Msg) ->
    false.

%% A value that was sent with `peace:propose_async/2' has no client to
%% reply to.
%%
%% A value of a `peace_session' process came in a cast. The reply is not
%% sent if the node of the process is not connected. The process submits
%% the value again when no reply arrives.
reply_to_client(undefined, _Reply) ->
    ok;
reply_to_client({peace_session, Pid, Label}, Reply) ->
    _ = (catch erlang:send(Pid, #peace_session_reply{label = Label, reply = Reply}, [noconnect])),
    ok;
reply_to_client(From, Reply) ->
    gen_server:reply(From, Reply),
    ok.

cancel_timer(Timer, State = #state{timers = Timers}) ->
    case maps:take(Timer, Timers) of
        {Ref, OtherTimers} ->
            _ = erlang:cancel_timer(Ref),
            State#state{timers = OtherTimers};
        error ->
            State
    end.

reset_timer(Timer, State) ->
    Cancelled = #state{timers = Timers} = cancel_timer(Timer, State),
    Ref = erlang:start_timer(timer_duration(Timer, Cancelled), self(), Timer),
    Cancelled#state{timers = Timers#{Timer => Ref}}.

%% Election timeouts are randomised over [T, 2T). The randomisation prevents
%% followers that lose their leader at the same time from splitting the vote
%% repeatedly.
timer_duration(election, #state{election_ms = ElectionMs}) ->
    ElectionMs + rand:uniform(ElectionMs) - 1;
timer_duration(heartbeat, #state{heartbeat_ms = HeartbeatMs}) ->
    HeartbeatMs.

perform_machine_effects([]) ->
    ok;
perform_machine_effects([{send_msg, Process, Msg} | Rest]) ->
    _ = (catch erlang:send(Process, Msg, [noconnect])),
    perform_machine_effects(Rest);
perform_machine_effects([{mod_call, Module, Function, Args} | Rest]) ->
    _ = (catch erlang:apply(Module, Function, Args)),
    perform_machine_effects(Rest);
perform_machine_effects([_Unknown | Rest]) ->
    perform_machine_effects(Rest).

send_transfer_msgs(Sends, State) ->
    lists:foldl(fun send_transfer_msg/2, State, Sends).

send_transfer_msg({send, Member, Msg}, State) ->
    send_envelope(peace_chunk, peace_core:address(Member), Member, Msg, State).

%% Sends a message of the protocol or of a snapshot transfer to the server
%% at `Address', in the version for that server. See `peace_wire'.
send_envelope(Kind, Address, Dest, Msg, State = #state{core = Core, versions = Versions}) ->
    Version = version_for(Address, State),
    Body = peace_wire:encode(Version, Msg),
    Envelope = envelope(Kind, Version, Versions, peace_core:id(Core), Dest, Body),
    send_noconnect(Address, Envelope, State).

envelope(peace_msg, Version, Range, From, To, Body) ->
    #peace_msg{version = Version, range = Range, from = From, to = To, body = Body};
envelope(peace_chunk, Version, Range, From, To, Body) ->
    #peace_chunk{version = Version, range = Range, from = From, to = To, body = Body}.

version_for(_Address, #state{choose_version = false, versions = {_Min, Max}}) ->
    Max;
version_for(Address, #state{versions = Versions, peer_versions = PeerVersions}) ->
    peace_wire:choose(Versions, maps:get(Address, PeerVersions, undefined)).

%% A server must not wait on the network. A plain send to a node that is not
%% connected blocks the sender while the connection is set up. If the node is
%% down, the sender is blocked for seconds. `gen_server:cast/2' avoids the
%% block by spawning a process per message. This function does the following
%% instead:
%%   - It drops the message. The protocol already tolerates a dropped
%%     message, because everything is retransmitted on the heartbeat.
%%   - It spawns one process per unreachable node. That process connects to
%%     the node.
send_noconnect(Address = {_Name, Node}, Msg, State = #state{connecting = Connecting}) ->
    case catch erlang:send(Address, Msg, [noconnect]) of
        noconnect when not is_map_key(Node, Connecting) ->
            {_Pid, Monitor} = erlang:spawn_monitor(fun() -> net_kernel:connect_node(Node) end),
            State#state{connecting = Connecting#{Node => Monitor}};
        _ ->
            State
    end.

%% The call to `erlang:monotonic_time/1' is module-qualified, so that a
%% simulation can substitute its own clock. The rate is 1, except in a test
%% build that configures a clock that drifts.
now_ms({Numerator, Denominator}) ->
    erlang:monotonic_time(millisecond) * Numerator div Denominator.
