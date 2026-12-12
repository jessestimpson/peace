%% @doc The session table of a server.
%%
%% Sessions are not in the thesis.
%%
%% A client that receives no reply (for example after a timeout or after
%% the leader is lost) cannot know whether its value was decided. If the
%% client retries, the value can enter the log twice. A value submitted with
%% a session, `{ClientId, Seq}', is applied at most once, however many times
%% it is decided.
%%
%% The sequence numbers of a client start at 1 and increase by 1. A client
%% may have several values undecided at the same time. The values of one
%% client are applied in the order of their sequence numbers.
%%
%% Each server records, for each client, the highest sequence number that
%% the server has applied (`Last'), and the replies to the last
%% `session_window' values of the client. When a value with sequence number
%% `Seq' is decided, a server does one of four things. `status/2' returns
%% which one:
%%
%% <ul>
%% <li>`next': `Seq' is `Last + 1'. The server applies the value and records
%%   the reply.</li>
%% <li>`{applied, Reply}': `Seq' is at most `Last' and the server holds the
%%   reply to `Seq'. The value is a copy of a value that was applied. The
%%   server does not apply the value. The reply is the recorded reply.</li>
%% <li>`{superseded, Last}': `Seq' is at most `Last' and the server no
%%   longer holds the reply. The server does not apply the value. The reply
%%   is `{error, {session_superseded, Last}}'.</li>
%% <li>`{gap, Last}': `Seq' is above `Last + 1'. A value of the client with
%%   a lower sequence number is not yet applied. The server does not apply
%%   the value. The reply is `{error, {session_gap, Last}}'. The client
%%   submits the values from `Last + 1' again.</li>
%% </ul>
%%
%% The session table is a function of the decided log, as the machine state
%% is. Therefore every server has the same session table. `session_window'
%% affects only the replies. A value is applied if and only if `Seq' is
%% `Last + 1', for every `session_window'.
%%
%% A client that has used sequence number `Seq' must not need the reply to
%% a sequence number at or below `Seq - session_window'. `peace_session' is
%% a client that follows these rules.
%%
%% A server has no record of a client whose session was evicted (see
%% `max_sessions'). `Last' is then 0. A value of that client with a
%% sequence number above 1 is answered `{error, {session_gap, 0}}'.
-module(peace_core_sessions).

-export([from_stored/1, status/2, record/5, evict_oldest/2]).

-export_type([table/0, session/0, status/0]).

%% A session identifies one value of one client.
-type session() :: {ClientId :: term(), Seq :: pos_integer()}.

%% For each client the table holds:
%%   - the last sequence number applied;
%%   - the replies of the machine to the last `session_window' values, by
%%     sequence number;
%%   - the index of the last value applied. Eviction removes the session
%%     with the lowest index.
%% A snapshot holds the table, so the table is stored and sent to other
%% servers in this form.
-type table() :: #{term() => {window, pos_integer(), #{pos_integer() => term()}, peace:index()}}.

-type status() ::
    next
    | {applied, Reply :: term()}
    | {superseded, Last :: non_neg_integer()}
    | {gap, Last :: non_neg_integer()}.

%% @doc Converts a session table that was stored by a version of peace that
%% recorded one reply per client. That version stored `{Seq, Reply, Index}'
%% for each client.
-spec from_stored(map()) -> table().
from_stored(Stored) ->
    maps:map(fun window_of_stored/2, Stored).

window_of_stored(_ClientId, {Seq, Reply, Index}) ->
    {window, Seq, #{Seq => Reply}, Index};
window_of_stored(_ClientId, Window) ->
    Window.

%% @doc Returns what a server does with a decided value of the session.
-spec status(session(), table()) -> status().
status({ClientId, Seq}, Table) ->
    case Table of
        #{ClientId := {window, Last, Replies, _Index}} ->
            status_in_window(Seq, Last, Replies);
        _ ->
            status_in_window(Seq, 0, #{})
    end.

status_in_window(Seq, Last, _Replies) when Seq =:= Last + 1 ->
    next;
status_in_window(Seq, Last, _Replies) when Seq > Last ->
    {gap, Last};
status_in_window(Seq, Last, Replies) ->
    case Replies of
        #{Seq := Reply} ->
            {applied, Reply};
        _ ->
            {superseded, Last}
    end.

%% @doc Records that the value of the session was applied at `Index' and
%% that the machine returned `Reply'. The table keeps the replies to the
%% last `Window' values of the client.
-spec record(session(), term(), peace:index(), pos_integer(), table()) -> table().
record({ClientId, Seq}, Reply, Index, Window, Table) ->
    Replies = recorded_replies(ClientId, Table),
    Kept = maps:remove(Seq - Window, Replies#{Seq => Reply}),
    Table#{ClientId => {window, Seq, Kept, Index}}.

recorded_replies(ClientId, Table) ->
    case Table of
        #{ClientId := {window, _Last, Replies, _Index}} ->
            Replies;
        _ ->
            #{}
    end.

%% @doc Removes one session if the table holds more than `Max' sessions.
%%
%% Eviction is by index. Every server agrees on the index, so every server
%% evicts the same client. A client that is evicted while it still has a
%% value in flight loses the at-most-once protection for that value.
-spec evict_oldest(table(), pos_integer()) -> table().
evict_oldest(Table, Max) when map_size(Table) =< Max ->
    Table;
evict_oldest(Table, _Max) ->
    {_Index, Oldest} = lists:min([
        {Index, ClientId}
     || {ClientId, {window, _Last, _Replies, Index}} <- maps:to_list(Table)
    ]),
    maps:remove(Oldest, Table).
