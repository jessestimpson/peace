%% @doc Durable storage in a write-ahead log.
%%
%% Args: `#{dir := file:name_all()}'. Each server has one directory below
%% `dir', named after the server. The optional key `checkpoint_chunk_bytes'
%% is the size of a chunk of a checkpoint. The default is 1048576.
%%
%% == Files ==
%%
%% The directory of a server contains the files of one generation `G':
%%
%% <ul>
%% <li>`G.ckpt' is the checkpoint. It contains the snapshot, the promised
%%   epoch, and the entries above the snapshot, as of the start of the
%%   generation. Generation 0 has no checkpoint. Generation 0 starts with
%%   no data.</li>
%% <li>`G.wal' is the log. It contains one record for each write since the
%%   start of the generation.</li>
%% </ul>
%%
%% A write without a snapshot appends one record to the log and syncs the
%% log. A write with `sync => false' appends the record and does not sync.
%% The sync of the next record covers it. A snapshot starts generation
%% `G + 1':
%%
%% <ol>
%% <li>The backend writes the encoded snapshot to a temporary file, as one
%%   record for each chunk of `checkpoint_chunk_bytes' bytes. The backend
%%   syncs the file after each chunk. The snapshot form of this backend is
%%   `encoded' (see `peace_storage'), so the snapshot arrives encoded and
%%   the backend divides the encoding into chunks. A snapshot term, from a
%%   caller other than `peace_writer', is encoded here.</li>
%% <li>The backend writes one last record with the promised epoch and the
%%   entries above the snapshot, and syncs the file.</li>
%% <li>The backend renames the temporary file to `G+1.ckpt' and syncs the
%%   directory.</li>
%% <li>The backend creates `G+1.wal' and syncs it.</li>
%% <li>The backend deletes the files of generation `G'.</li>
%% </ol>
%%
%% A crash at any point leaves a complete checkpoint with the highest
%% generation number. `open/2' uses that generation and deletes every other
%% file.
%%
%% == Writes during a checkpoint ==
%%
%% `snapshot_begin/2' performs the first part of step 1.
%% `snapshot_continue/1' writes one chunk for each call, and performs steps
%% 2 to 5 in the last call. `peace_writer' calls `write/2' between these
%% calls. Such a write appends to `G.wal', as before the checkpoint. The
%% last record of the checkpoint holds the promised epoch and the entries as
%% of step 2, so the checkpoint includes these writes. A checkpoint of a
%% large snapshot therefore delays another write by the time to write and
%% sync one chunk. There are two exceptions: `snapshot_begin/2' encodes the
%% whole snapshot if it is given a term (see `peace_chunks'), and the last
%% call writes every entry above the snapshot.
%%
%% A crash before step 3 leaves generation `G', with every write that was
%% made during the checkpoint.
%%
%% `write/2' with a snapshot performs the whole checkpoint in one call.
%%
%% == Records ==
%%
%% Each file starts with a 12-byte header: the bytes `peacewal' and a
%% 32-bit format version. A record is:
%%
%% <ul>
%% <li>a 32-bit marker,</li>
%% <li>the 64-bit length of the payload,</li>
%% <li>a 32-bit CRC of the length and the payload, and</li>
%% <li>the payload, in the external term format.</li>
%% </ul>
%%
%% == Damaged records ==
%%
%% `open/2' checks every record. A record is damaged if it is incomplete or
%% its CRC does not match.
%%
%% <ul>
%% <li>If no valid record follows the damaged record, the damaged record is
%%   a torn write: the server stopped while it wrote the record. The server
%%   sent nothing that depended on that write. `open/2' removes the record
%%   and every byte after it.</li>
%% <li>If a valid record follows the damaged record, data that was synced
%%   has been lost. `open/2' returns an error, and the server does not
%%   start.</li>
%% <li>A damaged checkpoint or a damaged header is also an error.</li>
%% </ul>
%%
%% A synced record that is damaged and is the last record of the log cannot
%% be told apart from a torn write. `open/2' removes it.
%%
%% == Limitations ==
%%
%% <ul>
%% <li>Every checkpoint contains the whole snapshot, so every snapshot
%%   rewrites the whole machine state.</li>
%% <li>The backend holds the encoded snapshot in memory while it writes the
%%   checkpoint (see `peace_chunks').</li>
%% <li>`open/2' reads the checkpoint one record at a time and appends each
%%   chunk of the snapshot to one binary. It then decodes that binary, so
%%   the encoding and the decoded snapshot are in memory together.</li>
%% <li>`open/2' reads the whole log into memory.</li>
%% <li>The last call of a checkpoint writes every entry above the snapshot
%%   in one record.</li>
%% <li>The log is only shortened by a snapshot. With
%%   `snapshot_interval => infinity' the log grows without limit.</li>
%% <li>The backend holds in memory a map of the entries above the snapshot,
%%   to write them into the next checkpoint.</li>
%% </ul>
-module(peace_storage_wal).

-behaviour(peace_storage).

-export([open/2, write/2, close/1, snapshot_begin/2, snapshot_continue/1, snapshot_form/0]).

-include("peace_eta.hrl").

-define(HEADER, <<"peacewal", 1:32>>).
-define(MARKER, 16#70656163).
-define(CHUNK_BYTES, 1048576).

%% The promised epoch, the `meta' and the entries above the snapshot that
%% the files of the generation hold.
-record(contents, {
    promised :: undefined | peace:epoch(),
    meta :: undefined | peace_storage:meta(),
    entries :: #{peace:index() => peace_core:entry()}
}).

%% A checkpoint that is being written.
-record(checkpoint, {
    generation :: pos_integer(),
    tmp_path :: file:filename_all(),
    tmp_fd :: file:io_device(),
    index :: peace:index(),
    %% The chunks of the encoded snapshot that are not yet written, and the
    %% size of the encoded snapshot in bytes. See `peace_chunks'.
    chunks :: [iodata()],
    size :: non_neg_integer()
}).

-record(wal, {
    dir :: file:filename_all(),
    %% `file', or a module that replaces `file' in a fault injection test.
    io_mod :: module(),
    generation :: non_neg_integer(),
    log_fd :: file:io_device(),
    contents :: #contents{},
    chunk_bytes :: pos_integer(),
    checkpoint :: undefined | #checkpoint{}
}).

open({Name, Node}, Args = #{dir := BaseDir}) ->
    Dir = filename:join(BaseDir, lists:concat([Name, "@", Node])),
    ok = filelib:ensure_dir(filename:join(Dir, "file")),
    {ok, FileNames} = file:list_dir(Dir),
    ok = delete_files(temporary_files(Dir, FileNames)),
    Checkpoints = generations(FileNames, ".ckpt"),
    Logs = generations(FileNames, ".wal"),
    case is_checkpoint_missing(Checkpoints, Logs) of
        true ->
            {error, {missing_checkpoint, Dir}};
        false ->
            Generation = highest_generation(Checkpoints, 0),
            OtherFiles = other_generation_files(Dir, Generation, Checkpoints, Logs),
            open_generation(Dir, Generation, OtherFiles, Args)
    end.

temporary_files(Dir, FileNames) ->
    [
        filename:join(Dir, FileName)
     || FileName <- FileNames, filename:extension(FileName) =:= ".tmp"
    ].

%% Returns the generations of the files that have the extension `Extension'
%% and a hexadecimal number as the rest of the name.
generations(FileNames, Extension) ->
    [
        list_to_integer(filename:rootname(FileName), 16)
     || FileName <- FileNames, is_generation_file(FileName, Extension)
    ].

is_generation_file(FileName, Extension) ->
    filename:extension(FileName) =:= Extension andalso
        is_hexadecimal(filename:rootname(FileName)).

is_hexadecimal(Text) ->
    try list_to_integer(Text, 16) of
        _Number ->
            true
    catch
        error:badarg ->
            false
    end.

%% Only generation 0 has no checkpoint.
is_checkpoint_missing([], Logs) ->
    highest_generation(Logs, 0) > 0;
is_checkpoint_missing([_Checkpoint | _Rest], _Logs) ->
    false.

highest_generation([], Highest) ->
    Highest;
highest_generation([Generation | Rest], Highest) ->
    highest_generation(Rest, max(Generation, Highest)).

other_generation_files(Dir, Generation, Checkpoints, Logs) ->
    [generation_file(Dir, Other, ".ckpt") || Other <- Checkpoints, Other =/= Generation] ++
        [generation_file(Dir, Other, ".wal") || Other <- Logs, Other =/= Generation].

open_generation(Dir, Generation, OtherFiles, Args) ->
    maybe
        {ok, Contents, Snapshot} ?= recover_generation(Dir, Generation, OtherFiles),
        IoMod = maps:get(io, Args, file),
        {ok, LogFd} = open_log(IoMod, Dir, Generation),
        Wal = #wal{
            dir = Dir,
            io_mod = IoMod,
            generation = Generation,
            log_fd = LogFd,
            contents = Contents,
            chunk_bytes = maps:get(checkpoint_chunk_bytes, Args, ?CHUNK_BYTES)
        },
        {ok, Wal, stored(Contents, Snapshot)}
    end.

%% Reads the checkpoint and the log of the generation. Deletes the files of
%% every other generation after the checkpoint is read without an error.
recover_generation(Dir, Generation, OtherFiles) ->
    maybe
        {ok, CheckpointContents, Snapshot} ?= read_checkpoint(Dir, Generation),
        ok = delete_files(OtherFiles),
        {ok, Contents} ?= replay(generation_file(Dir, Generation, ".wal"), CheckpointContents),
        {ok, Contents, Snapshot}
    end.

read_checkpoint(_Dir, 0) ->
    {ok, #contents{entries = #{}}, undefined};
read_checkpoint(Dir, Generation) ->
    Path = generation_file(Dir, Generation, ".ckpt"),
    case file:open(Path, [read, raw, binary]) of
        {ok, Fd} ->
            try read_checkpoint_fd(Fd) of
                {ok, Contents, Snapshot} ->
                    {ok, Contents, Snapshot};
                damaged ->
                    {error, {damaged_checkpoint, Path}};
                {error, Reason} ->
                    {error, {damaged_checkpoint, Path, Reason}}
            after
                file:close(Fd)
            end;
        {error, Reason} ->
            {error, {damaged_checkpoint, Path, Reason}}
    end.

read_checkpoint_fd(Fd) ->
    case file:read(Fd, byte_size(?HEADER)) of
        {ok, ?HEADER} ->
            read_checkpoint_records(Fd, <<>>);
        {ok, _Damaged} ->
            damaged;
        eof ->
            damaged;
        {error, Reason} ->
            {error, Reason}
    end.

%% Reads the records of a checkpoint one at a time. `Encoding' holds the
%% chunks of the snapshot that were read, joined. The runtime system extends
%% a binary that is appended to in a loop without copying it, so the chunks
%% are not held twice before the decode. The last record must end at the
%% end of the file.
%%
%% A checkpoint whose last record has no `meta' was written by a version of
%% this module without `meta'. A checkpoint that holds the snapshot in one
%% record, and no chunk, was written by an earlier version of this module.
read_checkpoint_records(Fd, Encoding) ->
    case read_record(Fd) of
        {ok, {chunk, Chunk}} ->
            read_checkpoint_records(Fd, <<Encoding/binary, Chunk/binary>>);
        {ok, {checkpoint, Promised, Index, Size, Entries, Meta}} ->
            Contents = #contents{promised = Promised, meta = Meta, entries = Entries},
            at_end(Fd, fun() -> read_snapshot(Encoding, Index, Size, Contents) end);
        {ok, {checkpoint, Promised, Index, Size, Entries}} ->
            Contents = #contents{promised = Promised, meta = undefined, entries = Entries},
            at_end(Fd, fun() -> read_snapshot(Encoding, Index, Size, Contents) end);
        {ok, {Promised, Snapshot, Entries}} when Encoding =:= <<>> ->
            Contents = #contents{promised = Promised, meta = undefined, entries = Entries},
            at_end(Fd, fun() -> {ok, Contents, Snapshot} end);
        {error, Reason} ->
            {error, Reason};
        _ ->
            damaged
    end.

%% The number of bytes after the position of `Fd'. A damaged length field
%% can hold any number, and `file:read/2' allocates the number of bytes
%% that it is asked for.
remaining_bytes(Fd) ->
    {ok, Position} = file:position(Fd, cur),
    {ok, End} = file:position(Fd, eof),
    {ok, Position} = file:position(Fd, Position),
    End - Position.

%% Calls `Fun' if no byte follows the last record.
at_end(Fd, Fun) ->
    case file:read(Fd, 1) of
        eof ->
            Fun();
        {ok, _Byte} ->
            damaged;
        {error, Reason} ->
            {error, Reason}
    end.

%% Reads one record at the position of `Fd'. The checkpoint is read one
%% record at a time, so that the file is never in memory as a whole.
read_record(Fd) ->
    maybe
        {ok, <<?MARKER:32, Length:64, Crc:32>>} ?= file:read(Fd, 16),
        true ?= Length =< remaining_bytes(Fd),
        {ok, Payload} ?= file:read(Fd, Length),
        true ?= byte_size(Payload) =:= Length,
        true ?= erlang:crc32([<<Length:64>>, Payload]) =:= Crc,
        {ok, binary_to_term(Payload)}
    else
        {error, Reason} ->
            {error, Reason};
        _ ->
            damaged
    end.

read_snapshot(Encoding, Index, Size, Contents) ->
    try
        case byte_size(Encoding) =:= Size of
            true ->
                {ok, Contents, {Index, binary_to_term(Encoding)}};
            false ->
                damaged
        end
    catch
        error:badarg ->
            damaged
    end.

%% Applies every record of the log to `Contents'. Removes a torn write from
%% the end of the log.
%%
%% A log that is shorter than the header means that the server stopped while
%% it created the log. `open_log/3' creates the log again.
replay(Path, Contents) ->
    case file:read_file(Path) of
        {error, enoent} ->
            {ok, Contents};
        {ok, Short} when byte_size(Short) < byte_size(?HEADER) ->
            ok = file:delete(Path),
            {ok, Contents};
        {ok, <<Header:12/binary, Records/binary>>} when Header =:= ?HEADER ->
            replay_records(Path, Records, byte_size(Header), Contents);
        {ok, _Damaged} ->
            {error, {damaged_header, Path}};
        {error, Reason} ->
            {error, {read, Path, Reason}}
    end.

%% `Offset' is the position of `Records' in the log.
replay_records(_Path, <<>>, _Offset, Contents) ->
    {ok, Contents};
replay_records(Path, Records, Offset, Contents) ->
    case next_record(Records) of
        {ok, Batch, Rest} ->
            RestOffset = Offset + byte_size(Records) - byte_size(Rest),
            replay_records(Path, Rest, RestOffset, apply_batch(Batch, Contents));
        damaged ->
            case valid_record_follows(Records) of
                true ->
                    {error, {damaged_record, Path, Offset}};
                false ->
                    ok = truncate(Path, Offset),
                    {ok, Contents}
            end
    end.

%% `Records' starts with a damaged record. Returns whether a valid record
%% starts at any later position.
valid_record_follows(<<_, Rest/binary>>) ->
    valid_record_at_any(binary:matches(Rest, <<?MARKER:32>>), Rest).

valid_record_at_any([], _Bytes) ->
    false;
valid_record_at_any([{Position, _Length} | Markers], Bytes) ->
    <<_:Position/binary, Candidate/binary>> = Bytes,
    next_record(Candidate) =/= damaged orelse valid_record_at_any(Markers, Bytes).

truncate(Path, Offset) ->
    {ok, LogFd} = file:open(Path, [read, write, raw, binary]),
    {ok, Offset} = file:position(LogFd, Offset),
    ok = file:truncate(LogFd),
    ok = file:sync(LogFd),
    file:close(LogFd).

%% Returns the recovered data without the keys that have no value.
stored(#contents{promised = Promised, meta = Meta, entries = Entries}, Snapshot) ->
    Stored = #{entries => Entries, promised => Promised, meta => Meta, snapshot => Snapshot},
    maps:filter(fun(_Key, Value) -> Value =/= undefined end, Stored).

write(#{snapshot := _}, #wal{checkpoint = #checkpoint{}}) ->
    {error, checkpoint_in_progress};
write(Batch = #{snapshot := _}, Wal = #wal{contents = Contents}) ->
    Begun = snapshot_begin(Batch, Wal#wal{contents = apply_batch(Batch, Contents)}),
    finish_checkpoint(Begun);
write(Batch, Wal) when map_size(Batch) =:= 0 ->
    {ok, Wal};
write(Batch, Wal = #wal{io_mod = IoMod, log_fd = LogFd, contents = Contents}) ->
    Record = encode_record(maps:with([promised, meta, entries], Batch)),
    case io_write(IoMod, LogFd, Record) of
        ok ->
            case sync_unless_deferred(Batch, IoMod, LogFd) of
                ok ->
                    {ok, Wal#wal{contents = apply_batch(Batch, Contents)}};
                {error, Reason} ->
                    {error, {sync, Reason}}
            end;
        {error, Reason} ->
            {error, {write, Reason}}
    end.

%% Performs the rest of a checkpoint in one call.
finish_checkpoint({more, Wal}) ->
    finish_checkpoint(snapshot_continue(Wal));
finish_checkpoint({done, Wal}) ->
    {ok, Wal};
finish_checkpoint({error, Reason}) ->
    {error, Reason}.

%% A record that is written without a sync is covered by the sync of the
%% next record, because the sync covers the file.
sync_unless_deferred(#{sync := false}, _IoMod, _LogFd) ->
    ok;
sync_unless_deferred(_Batch, IoMod, LogFd) ->
    io_sync(IoMod, LogFd).

close(#wal{log_fd = LogFd}) ->
    _ = file:close(LogFd),
    ok.

%% @doc Starts a checkpoint. See "Files" and "Writes during a checkpoint"
%% in the module documentation. The result `more' means that
%% `snapshot_continue/1' must be called.
snapshot_begin(#{snapshot := _}, #wal{checkpoint = #checkpoint{}}) ->
    {error, checkpoint_in_progress};
snapshot_begin(#{snapshot := {Index, Snapshot}}, Wal) ->
    #wal{dir = Dir, io_mod = IoMod, generation = Generation, chunk_bytes = ChunkBytes} = Wal,
    TmpPath = generation_file(Dir, Generation + 1, ".ckpt.tmp"),
    try
        {ok, TmpFd} = io_open(IoMod, TmpPath, [write, raw, binary]),
        ok = io_write(IoMod, TmpFd, ?HEADER),
        {Chunks, Size} = checkpoint_chunks(Snapshot, ChunkBytes),
        Checkpoint = #checkpoint{
            generation = Generation + 1,
            tmp_path = TmpPath,
            tmp_fd = TmpFd,
            index = Index,
            chunks = Chunks,
            size = Size
        },
        {more, Wal#wal{checkpoint = Checkpoint}}
    catch
        error:{badmatch, Error} ->
            {error, {checkpoint, Error}}
    end.

%% @doc Writes the next chunk of the checkpoint. The call after the last
%% chunk completes the checkpoint and returns `done'.
%%
%% Each chunk is synced in the call that writes it, so that the sync of the
%% last call does not cover the whole snapshot.
snapshot_continue(Wal = #wal{checkpoint = #checkpoint{chunks = [Chunk | Chunks]}}) ->
    #wal{io_mod = IoMod, checkpoint = Checkpoint = #checkpoint{tmp_fd = TmpFd}} = Wal,
    Written = io_write(IoMod, TmpFd, encode_record({chunk, iolist_to_binary(Chunk)})),
    Synced = io_sync(IoMod, TmpFd),
    Remaining = Checkpoint#checkpoint{chunks = Chunks},
    chunk_write_result(Written, Synced, Wal#wal{checkpoint = Remaining});
snapshot_continue(Wal = #wal{dir = Dir, io_mod = IoMod, checkpoint = Checkpoint}) ->
    #wal{generation = OldGeneration, log_fd = OldLogFd, contents = OldContents} = Wal,
    #checkpoint{generation = Generation, tmp_path = TmpPath, tmp_fd = TmpFd, chunks = []} =
        Checkpoint,
    Contents = contents_above_checkpoint(OldContents, Checkpoint),
    try
        ok = io_write(IoMod, TmpFd, encode_checkpoint_end(Contents, Checkpoint)),
        ok = io_sync(IoMod, TmpFd),
        ok = file:close(TmpFd),
        ok = io_rename(IoMod, TmpPath, generation_file(Dir, Generation, ".ckpt")),
        ok = sync_dir(IoMod, Dir),
        {ok, LogFd} = open_log(IoMod, Dir, Generation),
        _ = file:close(OldLogFd),
        _ = file:delete(generation_file(Dir, OldGeneration, ".wal")),
        _ = file:delete(generation_file(Dir, OldGeneration, ".ckpt")),
        {done, Wal#wal{
            generation = Generation,
            log_fd = LogFd,
            contents = Contents,
            checkpoint = undefined
        }}
    catch
        error:{badmatch, Error} ->
            {error, {checkpoint, Error}}
    end.

%% The chunks of the checkpoint of a snapshot. An encoded snapshot is
%% divided into chunks of the size of a checkpoint chunk, and is not
%% encoded again. See "The form of a snapshot" in `peace_storage'.
checkpoint_chunks({encoded, Chunks, Size, _Crc}, ChunkBytes) ->
    {peace_chunks:rechunk(Chunks, ChunkBytes), Size};
checkpoint_chunks(Snapshot, ChunkBytes) ->
    peace_chunks:encode(Snapshot, ChunkBytes).

%% @doc A snapshot is stored in the encoded form. See "The form of a
%% snapshot" in `peace_storage'.
snapshot_form() ->
    encoded.

chunk_write_result(ok, ok, Wal) ->
    {more, Wal};
chunk_write_result(Written, Synced, _Wal) ->
    {error, {checkpoint, {Written, Synced}}}.

contents_above_checkpoint(Contents = #contents{entries = Entries}, #checkpoint{index = Index}) ->
    IsAbove = fun(EntryIndex, _Entry) -> EntryIndex > Index end,
    Contents#contents{entries = maps:filter(IsAbove, Entries)}.

%% The last record of a checkpoint.
encode_checkpoint_end(Contents, #checkpoint{index = Index, size = Size}) ->
    #contents{promised = Promised, meta = Meta, entries = Entries} = Contents,
    encode_record({checkpoint, Promised, Index, Size, Entries, Meta}).

%% Opens the log of a generation for appending. Creates the log if it does
%% not exist.
open_log(IoMod, Dir, Generation) ->
    Path = generation_file(Dir, Generation, ".wal"),
    case filelib:is_regular(Path) of
        true ->
            io_open(IoMod, Path, [append, raw, binary]);
        false ->
            create_log(IoMod, Dir, Path)
    end.

create_log(IoMod, Dir, Path) ->
    maybe
        {ok, LogFd} ?= io_open(IoMod, Path, [append, raw, binary]),
        Written = io_write(IoMod, LogFd, ?HEADER),
        Synced = io_sync(IoMod, LogFd),
        DirSynced = sync_dir(IoMod, Dir),
        create_log_result(Written, Synced, DirSynced, LogFd)
    end.

create_log_result(ok, ok, ok, LogFd) ->
    {ok, LogFd};
create_log_result(Written, Synced, DirSynced, _LogFd) ->
    {error, {create_log, {Written, Synced, DirSynced}}}.

sync_dir(IoMod, Dir) ->
    maybe
        {ok, DirFd} ?= file:open(Dir, [read, raw, directory]),
        Result = io_sync(IoMod, DirFd),
        _ = file:close(DirFd),
        Result
    end.

encode_record(Term) ->
    Payload = term_to_binary(Term),
    Length = byte_size(Payload),
    Crc = erlang:crc32([<<Length:64>>, Payload]),
    [<<?MARKER:32, Length:64, Crc:32>>, Payload].

generation_file(Dir, Generation, Extension) ->
    filename:join(Dir, lists:flatten(io_lib:format("~16.16.0b~s", [Generation, Extension]))).

%% The operations that a fault injection test replaces. The calls to `file'
%% are written out, so that the simulation can redirect them.
io_open(file, Path, Modes) ->
    file:open(Path, Modes);
io_open(IoMod, Path, Modes) ->
    IoMod:open(Path, Modes).

io_write(file, IoFd, Data) ->
    file:write(IoFd, Data);
io_write(IoMod, IoFd, Data) ->
    IoMod:write(IoFd, Data).

io_sync(file, IoFd) ->
    file:datasync(IoFd);
io_sync(IoMod, IoFd) ->
    IoMod:datasync(IoFd).

io_rename(file, FromPath, ToPath) ->
    file:rename(FromPath, ToPath);
io_rename(IoMod, FromPath, ToPath) ->
    IoMod:rename(FromPath, ToPath).

next_record(<<?MARKER:32, Length:64, Crc:32, Payload:Length/binary, Rest/binary>>) ->
    case erlang:crc32([<<Length:64>>, Payload]) =:= Crc of
        true ->
            {ok, binary_to_term(Payload), Rest};
        false ->
            damaged
    end;
next_record(_Bytes) ->
    damaged.

apply_batch(Batch, #contents{promised = Promised, meta = Meta, entries = Entries}) ->
    #contents{
        promised = maps:get(promised, Batch, Promised),
        meta = maps:get(meta, Batch, Meta),
        entries = maps:merge(Entries, maps:from_list(maps:get(entries, Batch, [])))
    }.

delete_files([]) ->
    ok;
delete_files([Path | Rest]) ->
    _ = file:delete(Path),
    delete_files(Rest).
