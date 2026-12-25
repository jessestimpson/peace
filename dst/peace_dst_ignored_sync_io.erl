%% This module is a planted bug. It replaces the file operations of
%% `peace_storage_wal' with operations that report every sync as successful.
%% With `disk_errors', the simulated disk of eta makes some syncs fail. The
%% planted bug shows that `disk_recovers' in `peace_dst' can fail when a
%% server continues after a failed sync.
-module(peace_dst_ignored_sync_io).

-include("peace_eta.hrl").

-export([open/2, write/2, datasync/1, rename/2]).

open(File, Modes) -> file:open(File, Modes).

write(Fd, Data) -> file:write(Fd, Data).

datasync(Fd) ->
    _ = file:datasync(Fd),
    ok.

rename(From, To) -> file:rename(From, To).
