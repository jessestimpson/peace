%% This module is the machine that the simulation replicates. The machine
%% stores every value together with the index at which the value was
%% applied. The machine replies to each value with that index. This is
%% enough for the harness to compare the reply that a client received with
%% the values that were decided.
%%
%% The machine exports the callbacks of "State in parts" in
%% `peace_machine'. Each value is one part, so a snapshot has several parts
%% and the server encodes it in several chunks.
-module(peace_dst_machine).

-behaviour(peace_machine).

-export([init/1, apply/3]).
-export([parts_begin/1, parts_next/1, restore_begin/0, restore_part/2, restore_end/1]).

init(_Args) ->
    [].

apply(#{index := I}, Value, History) ->
    {[{I, Value} | History], I}.

parts_begin(History) ->
    History.

parts_next([]) ->
    done;
parts_next([Part | Rest]) ->
    {Part, Rest}.

restore_begin() ->
    [].

restore_part(Part, Reversed) ->
    [Part | Reversed].

restore_end(Reversed) ->
    lists:reverse(Reversed).
