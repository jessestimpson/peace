%% @doc Durable storage. Each server has one dets file. The file is synced on
%% every write, except a write with `sync => false'.
%%
%% Args: `#{dir := file:name_all()}'. The file is named after the server.
%%
%% This backend is simple and is not fast.
%%
%% <ul>
%% <li>Every write that must be durable calls `dets:sync', so throughput is
%%   bounded by the fsync rate of the disk.</li>
%% <li>dets limits a file to 2 GB.</li>
%% <li>A snapshot is one object, so the machine state must also fit in the
%%   file.</li>
%% </ul>
-module(peace_storage_dets).

-behaviour(peace_storage).

-export([open/2, write/2, close/1]).

-include("peace_eta.hrl").

-define(PROMISED, '$promised').
-define(SNAPSHOT, '$snapshot').
-define(META, '$meta').

open({Name, Node}, #{dir := Dir}) ->
    File = filename:join(Dir, lists:concat([Name, "@", Node, ".peace"])),
    ok = filelib:ensure_dir(File),
    Tab = table_name(Name, Node),
    {ok, Tab} = dets:open_file(Tab, [{file, to_list(File)}, {type, set}, {auto_save, infinity}]),
    Stored = dets:foldl(fun add_stored_object/2, #{entries => #{}}, Tab),
    {ok, Tab, Stored}.

%% The table name is an atom, one per server. dets accepts any term as a
%% table name, but the simulation's replacement for dets requires an atom.
table_name(Name, Node) ->
    NameBin = atom_to_binary(Name),
    NodeBin = atom_to_binary(Node),
    binary_to_atom(<<"peace_storage_dets/", NameBin/binary, "@", NodeBin/binary>>).

to_list(File) when is_binary(File) ->
    binary_to_list(File);
to_list(File) ->
    File.

add_stored_object({?PROMISED, Epoch}, Stored) ->
    Stored#{promised => Epoch};
add_stored_object({?SNAPSHOT, Snapshot}, Stored) ->
    Stored#{snapshot => Snapshot};
add_stored_object({?META, Meta}, Stored) ->
    Stored#{meta => Meta};
add_stored_object({Index, Entry}, Stored = #{entries := Entries}) when is_integer(Index) ->
    Stored#{entries := Entries#{Index => Entry}}.

write(Batch, Tab) ->
    case batch_objects(Batch) of
        [] ->
            {ok, Tab};
        Objects ->
            ok = dets:insert(Tab, Objects),
            ok = delete_entries_under_snapshot(Batch, Tab),
            ok = sync_unless_deferred(Batch, Tab),
            {ok, Tab}
    end.

batch_objects(Batch) ->
    Fields = [{?PROMISED, promised}, {?META, meta}, {?SNAPSHOT, snapshot}],
    FieldObjects = [
        {Key, maps:get(Field, Batch)}
     || {Key, Field} <- Fields, is_map_key(Field, Batch)
    ],
    FieldObjects ++ maps:get(entries, Batch, []).

%% The entries are deleted after the snapshot is inserted, not before. A
%% crash between the insert and the delete leaves entries that the snapshot
%% covers. Those entries are ignored.
delete_entries_under_snapshot(#{snapshot := {Index, _Snapshot}}, Tab) ->
    IsUnderSnapshot = [{is_integer, '$1'}, {'=<', '$1', Index}],
    _ = dets:select_delete(Tab, [{{'$1', '_'}, IsUnderSnapshot, [true]}]),
    ok;
delete_entries_under_snapshot(_Batch, _Tab) ->
    ok.

%% A batch that is not synced is covered by the next sync.
sync_unless_deferred(#{sync := false}, _Tab) ->
    ok;
sync_unless_deferred(_Batch, Tab) ->
    ok = dets:sync(Tab).

close(Tab) ->
    _ = dets:close(Tab),
    ok.
