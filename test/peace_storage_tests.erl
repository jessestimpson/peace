%% These tests check the contract between the durable storage backend,
%% `peace_storage_wal', and `peace_server'. After any sequence of writes, an open returns exactly
%% what was written. This holds whether the previous owner closed the store
%% or was killed while the owner held the store. `peace_storage_check'
%% performs the check.
%%
%% The tests use real files. The contract checked here is the contract that
%% the simulation assumes of a disk.
-module(peace_storage_tests).

-include_lib("eunit/include/eunit.hrl").

wal_test_() ->
    {timeout, 120, fun() ->
        lists:foreach(fun(Seed) -> conforms(peace_storage_wal, Seed) end, lists:seq(1, 20))
    end}.

%% The snapshot form of each backend. A backend that does not export
%% `snapshot_form/0' receives the term.
snapshot_form_test() ->
    ?assertEqual(stream, peace_storage:snapshot_form(peace_storage_wal)),
    ?assertEqual(term, peace_storage:snapshot_form(peace_storage_mem)).

%% An open of a store that was never written to recovers no data. The open
%% returns that empty result in the shape that `peace_core:init/2' reads.
wal_empty_test() ->
    with_dir(fun(Dir) ->
        ?assertEqual(#{entries => #{}}, peace_storage_check:open_and_close(peace_storage_wal, #{dir => Dir}))
    end).

%% ---------------------------------------------------------------------------

conforms(Mod, Seed) ->
    with_dir(fun(Dir) -> ?assertEqual(ok, peace_storage_check:conforms(Mod, #{dir => Dir}, Seed)) end).

%% `erlang:unique_integer/1' starts from the same values in every Erlang
%% node, so a later run of the tests gets the name of a directory of an
%% earlier run. A run that ends without its cleanup leaves the directory
%% with its data. Each test therefore deletes the directory before it uses
%% the directory, and again after the test.
with_dir(Fun) ->
    Dir = filename:join([
        filename:basedir(user_cache, "peace_tests"),
        "storage_" ++ integer_to_list(erlang:unique_integer([positive]))
    ]),
    _ = file:del_dir_r(Dir),
    try
        Fun(Dir)
    after
        file:del_dir_r(Dir)
    end.
