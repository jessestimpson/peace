%% A machine whose state is a record-like tuple that holds a map, and that
%% exports the callbacks of "State in parts" in `peace_machine'.
-module(peace_parts_machine).

-behaviour(peace_machine).

-export([init/1, apply/3]).
-export([parts_begin/1, parts_next/1, restore_begin/0, restore_part/2, restore_end/1]).

init(_Args) ->
    {state, 0, #{}}.

apply(_Meta, {put, Key, Value}, {state, Count, Map}) ->
    {{state, Count + 1, Map#{Key => Value}}, ok}.

parts_begin({state, Count, Map}) ->
    {count, Count, maps:iterator(Map)}.

parts_next({count, Count, Iterator}) ->
    {{count, Count}, Iterator};
parts_next(Iterator) ->
    case maps:next(Iterator) of
        {Key, Value, Next} ->
            {{Key, Value}, Next};
        none ->
            done
    end.

restore_begin() ->
    {undefined, []}.

restore_part({count, Count}, {undefined, []}) ->
    {Count, []};
restore_part(Pair, {Count, Pairs}) ->
    {Count, [Pair | Pairs]}.

restore_end({Count, Pairs}) ->
    {state, Count, maps:from_list(Pairs)}.
