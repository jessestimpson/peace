%% @doc Volatile storage. This backend stores nothing: `write/2' discards
%% the batch and `open/2' recovers no data. No data survives the end of the
%% server process.
%%
%% A server that uses this backend and restarts has lost every promise that
%% it made. Paxos does not tolerate an acceptor that loses its promises. A
%% restarted server therefore has a new incarnation and no configuration,
%% and is not the member that it was. The cluster replaces the member with
%% `peace:replace_member/3', or the server asks for the replacement if it
%% is started with `rejoin'. See "Member identity" in `peace_server'.
%%
%% Every restart of a server is the permanent loss of one member. Use this
%% backend for tests. Use `peace_storage_wal' for everything else.
-module(peace_storage_mem).

-behaviour(peace_storage).

-export([open/2, write/2, close/1, snapshot_form/0]).

open(_ServerId, _Args) ->
    {ok, nostate, #{}}.

write(_Batch, State) ->
    {ok, State}.

close(_State) ->
    ok.

%% The batch is discarded, so a snapshot is neither encoded nor decoded.
%% See "The form of a snapshot" in `peace_storage'.
snapshot_form() ->
    any.
