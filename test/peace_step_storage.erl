%% A storage backend for tests of `peace_writer'. The backend has the snapshot
%% form `stream'. Each chunk waits for the message `go' from the test
%% process, so that the test decides what happens between two chunks.
%%
%% Args: `#{test := pid()}'. The backend sends `{began, Index}',
%% `{chunk, self(), Bytes}', `{ended, Size, Crc}' and `{wrote, Batch}' to
%% that process.
-module(peace_step_storage).

-behaviour(peace_storage).

-export([open/2, write/2, close/1, snapshot_form/0]).
-export([snapshot_stream_begin/2, snapshot_stream_chunk/2, snapshot_stream_end/3, snapshot_read/2]).

open(_Id, #{test := Test}) ->
    {ok, Test, #{}}.

write(Batch, Test) ->
    Test ! {wrote, Batch},
    {ok, Test}.

snapshot_form() ->
    stream.

snapshot_stream_begin(Index, Test) ->
    Test ! {began, Index},
    {ok, Test}.

snapshot_stream_chunk(Bytes, Test) ->
    Test ! {chunk, self(), Bytes},
    receive
        go -> {ok, Test}
    end.

snapshot_stream_end(Size, Crc, Test) ->
    Test ! {ended, Size, Crc},
    {ok, Test}.

snapshot_read(_Position, _Test) ->
    done.

close(_Test) ->
    ok.
