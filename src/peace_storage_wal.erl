%% @doc Durable storage in a write-ahead log.
%%
%% Args: `#{dir := file:name_all()}'. Each server has one directory below
%% `dir', named after the server. The optional key `checkpoint_sync_bytes'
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
%%   record for each chunk that it receives. The snapshot form of this
%%   backend is `stream' (see `peace_storage'). The backend syncs the file
%%   each time it has written `checkpoint_sync_bytes' bytes.</li>
%% <li>The backend writes one last record with the promised epoch and the
%%   entries above the snapshot, and syncs the file.</li>
%% <li>The backend renames the temporary file to `G+1.ckpt' and syncs the
%%   directory.</li>
%% <li>The backend creates `G+1.wal'. It writes and syncs a temporary file,
%%   renames it, and syncs the directory.</li>
%% <li>The backend deletes the files of generation `G'.</li>
%% </ol>
%%
%% A crash at any point leaves a complete checkpoint with the highest
%% generation number. `open/2' uses that generation and deletes every other
%% file.
%%
%% == Writes during a checkpoint ==
%%
%% `snapshot_stream_begin/2' and `snapshot_stream_chunk/2' perform step 1,
%% and `snapshot_stream_end/3' performs steps 2 to 5. `peace_writer' calls
%% `write/2' between these calls. Such a write appends to `G.wal', as before
%% the checkpoint. The last record of the checkpoint holds the promised epoch
%% and the entries as of step 2, so the checkpoint includes these writes. A
%% checkpoint of a large snapshot therefore delays another write by the time
%% to write and sync one chunk, except that the last call writes every entry
%% above the snapshot.
%%
%% A crash before step 3 leaves generation `G', with every write that was
%% made during the checkpoint.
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
%% == Recovered data is durable ==
%%
%% The log can hold data that is not durable when `open/2' reads it. If a
%% sync fails, the server stops, and the record that it wrote can be in the
%% log. If only the process of the server stops, the same is true of a
%% record that was not yet synced. A server that recovers such a record acts
%% on it, and does not write it again.
%%
%% A sync of the log is not sufficient. After a sync has failed, a file
%% system can report the next sync of the file as successful, although the
%% data was not written. `open/2' therefore writes the header and the valid
%% records of the log to a temporary file, syncs the temporary file, renames
%% it to the name of the log, and syncs the directory. A crash before the
%% rename leaves the earlier log. `open/2' deletes the files of other
%% generations after that.
%%
%% An open replaces the file of the log. A process that opened the log
%% earlier must not write after the open. `peace_writer' waits until the
%% earlier storage process has stopped.
%%
%% A checkpoint is not written again. A checkpoint gets its name only after
%% every sync of its data has succeeded.
%%
%% == Limitations ==
%%
%% <ul>
%% <li>Every checkpoint contains the whole snapshot, so every snapshot
%%   rewrites the whole machine state.</li>
%% <li>The checkpoint is read twice at a restart. `open/2' checks every
%%   record, and the server then reads the snapshot with
%%   `snapshot_read/2'.</li>
%% <li>`open/2' reads the whole log into memory, and writes it again.</li>
%% <li>The last call of a checkpoint writes every entry above the snapshot
%%   in one record.</li>
%% <li>The log is only shortened by a snapshot. With
%%   `snapshot_interval => infinity' the log grows without limit.</li>
%% <li>The backend holds in memory a map of the entries above the snapshot,
%%   to write them into the next checkpoint.</li>
%% </ul>
-module(peace_storage_wal).

-behaviour(peace_storage).

-export([open/2, write/2, close/1, snapshot_form/0]).
-export([snapshot_stream_begin/2, snapshot_stream_chunk/2, snapshot_stream_end/3, snapshot_read/2]).

-include("peace_eta.hrl").

-define(HEADER, <<"peacewal", 1:32>>).
-define(MARKER, 16#70656163).
-define(SYNC_BYTES, 1048576).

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
    %% The size and the CRC of the chunks that were written, and the number
    %% of bytes that were written since the last sync.
    size = 0 :: non_neg_integer(),
    crc = erlang:crc32(<<>>) :: non_neg_integer(),
    unsynced = 0 :: non_neg_integer()
}).

-record(wal, {
    dir :: file:filename_all(),
    %% `file', or a module that replaces `file' in a fault injection test.
    io_mod :: module(),
    generation :: non_neg_integer(),
    log_fd :: file:io_device(),
    contents :: #contents{},
    %% The number of bytes of a checkpoint that are written before a sync.
    sync_bytes :: pos_integer(),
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
        {ok, Contents, Snapshot, Records} ?= recover_generation(Dir, Generation),
        IoMod = maps:get(io, Args, file),
        {ok, LogFd} ?= create_log(IoMod, Dir, Generation, Records),
        ok = delete_files(OtherFiles),
        Wal = #wal{
            dir = Dir,
            io_mod = IoMod,
            generation = Generation,
            log_fd = LogFd,
            contents = Contents,
            sync_bytes = maps:get(checkpoint_sync_bytes, Args, ?SYNC_BYTES)
        },
        {ok, Wal, stored(Contents, Snapshot)}
    end.

%% Reads the checkpoint and the log of the generation. `Records' holds the
%% bytes of the valid records of the log.
recover_generation(Dir, Generation) ->
    maybe
        {ok, CheckpointContents, Snapshot} ?= read_checkpoint(Dir, Generation),
        {ok, Contents, Records} ?= replay(generation_file(Dir, Generation, ".wal"), CheckpointContents),
        {ok, Contents, Snapshot, Records}
    end.

read_checkpoint(_Dir, 0) ->
    {ok, #contents{entries = #{}}, undefined};
read_checkpoint(Dir, Generation) ->
    Path = generation_file(Dir, Generation, ".ckpt"),
    case file:open(Path, [read, raw, binary]) of
        {ok, Fd} ->
            try read_checkpoint_fd(Path, Fd) of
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

read_checkpoint_fd(Path, Fd) ->
    case file:read(Fd, byte_size(?HEADER)) of
        {ok, ?HEADER} ->
            check_checkpoint_records(Path, Fd, 0);
        {ok, _Damaged} ->
            damaged;
        eof ->
            damaged;
        {error, Reason} ->
            {error, Reason}
    end.

%% Checks every record of a checkpoint, one at a time, and returns the last
%% record and the position of the first chunk. `Size' is the number of bytes
%% of the chunks that were read. The chunks are not kept: the server reads
%% them again with `snapshot_read/2'. The last record must end at the end of
%% the file.
check_checkpoint_records(Path, Fd, Size) ->
    case read_record(Fd) of
        {ok, {chunk, Chunk}} ->
            check_checkpoint_records(Path, Fd, Size + byte_size(Chunk));
        {ok, {checkpoint, Promised, Index, Size, Entries, Meta}} ->
            Contents = #contents{promised = Promised, meta = Meta, entries = Entries},
            at_end(Fd, {ok, Contents, stored_snapshot(Path, Index)});
        {error, Reason} ->
            {error, Reason};
        _ ->
            damaged
    end.

%% The position of a chunk is the path of the checkpoint and the offset of
%% the record of the chunk.
stored_snapshot(Path, Index) ->
    {Index, {stream, {Path, byte_size(?HEADER)}}}.

%% @doc Returns the chunk at a position of the checkpoint. The server calls
%% this function after `open/2' and before its first write, so the
%% checkpoint still exists.
snapshot_read({Path, Offset}, _Wal) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, Fd} ->
            try
                {ok, Offset} = file:position(Fd, Offset),
                read_chunk(Path, Fd, read_record(Fd))
            after
                file:close(Fd)
            end;
        {error, Reason} ->
            {error, {read, Path, Reason}}
    end.

read_chunk(Path, Fd, {ok, {chunk, Chunk}}) ->
    {ok, Next} = file:position(Fd, cur),
    {chunk, Chunk, {Path, Next}};
read_chunk(_Path, _Fd, {ok, _LastRecord}) ->
    done;
read_chunk(Path, _Fd, Damaged) ->
    {error, {damaged_checkpoint, Path, Damaged}}.

%% The number of bytes after the position of `Fd'. A damaged length field
%% can hold any number, and `file:read/2' allocates the number of bytes
%% that it is asked for.
remaining_bytes(Fd) ->
    {ok, Position} = file:position(Fd, cur),
    {ok, End} = file:position(Fd, eof),
    {ok, Position} = file:position(Fd, Position),
    End - Position.

%% Returns `Result' if no byte follows the last record.
at_end(Fd, Result) ->
    case file:read(Fd, 1) of
        eof ->
            Result;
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

%% Applies every record of the log to `Contents'. Returns the bytes of the
%% valid records, without a torn write at the end of the log.
%%
%% An earlier version of this backend created the log under its name before
%% the header was synced. A log that is shorter than the header holds no
%% record.
replay(Path, Contents) ->
    case file:read_file(Path) of
        {error, enoent} ->
            {ok, Contents, <<>>};
        {ok, Short} when byte_size(Short) < byte_size(?HEADER) ->
            {ok, Contents, <<>>};
        {ok, <<Header:12/binary, Records/binary>>} when Header =:= ?HEADER ->
            maybe
                {ok, Replayed, End} ?= replay_records(Path, Records, byte_size(Header), Contents),
                {ok, Replayed, binary:part(Records, 0, End - byte_size(Header))}
            end;
        {ok, _Damaged} ->
            {error, {damaged_header, Path}};
        {error, Reason} ->
            {error, {read, Path, Reason}}
    end.

%% `Offset' is the position of `Records' in the log. Returns the position of
%% the end of the last valid record.
replay_records(_Path, <<>>, Offset, Contents) ->
    {ok, Contents, Offset};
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
                    {ok, Contents, Offset}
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

%% Returns the recovered data without the keys that have no value.
stored(#contents{promised = Promised, meta = Meta, entries = Entries}, Snapshot) ->
    Stored = #{entries => Entries, promised => Promised, meta => Meta, snapshot => Snapshot},
    maps:filter(fun(_Key, Value) -> Value =/= undefined end, Stored).

write(#{snapshot := _}, _Wal) ->
    {error, snapshot_in_batch};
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

%% A record that is written without a sync is covered by the sync of the
%% next record, because the sync covers the file.
sync_unless_deferred(#{sync := false}, _IoMod, _LogFd) ->
    ok;
sync_unless_deferred(_Batch, IoMod, LogFd) ->
    io_sync(IoMod, LogFd).

close(#wal{log_fd = LogFd}) ->
    _ = file:close(LogFd),
    ok.

%% Creates the temporary file of the next generation.
start_checkpoint(Index, #wal{dir = Dir, io_mod = IoMod, generation = Generation}) ->
    TmpPath = generation_file(Dir, Generation + 1, ".ckpt.tmp"),
    try
        {ok, TmpFd} = io_open(IoMod, TmpPath, [write, raw, binary]),
        ok = io_write(IoMod, TmpFd, ?HEADER),
        {ok, #checkpoint{
            generation = Generation + 1,
            tmp_path = TmpPath,
            tmp_fd = TmpFd,
            index = Index
        }}
    catch
        error:{badmatch, Error} ->
            {error, {checkpoint, Error}}
    end.

%% @doc Starts a checkpoint whose snapshot arrives as a stream.
snapshot_stream_begin(_Index, #wal{checkpoint = #checkpoint{}}) ->
    {error, checkpoint_in_progress};
snapshot_stream_begin(Index, Wal) ->
    case start_checkpoint(Index, Wal) of
        {ok, Checkpoint} ->
            {ok, Wal#wal{checkpoint = Checkpoint}};
        {error, Reason} ->
            {error, Reason}
    end.

%% @doc Writes the next chunk of the snapshot as one record. The file is
%% synced when `checkpoint_sync_bytes' bytes are not synced, so that no
%% sync covers many more bytes than that.
snapshot_stream_chunk(Chunk, Wal = #wal{io_mod = IoMod, checkpoint = Checkpoint}) ->
    #checkpoint{tmp_fd = TmpFd, size = Size, crc = Crc, unsynced = Unsynced} = Checkpoint,
    Bytes = iolist_to_binary(Chunk),
    Written = io_write(IoMod, TmpFd, encode_record({chunk, Bytes})),
    {Synced, StillUnsynced} = sync_stream(Unsynced + byte_size(Bytes), Wal),
    case {Written, Synced} of
        {ok, ok} ->
            {ok, Wal#wal{
                checkpoint = Checkpoint#checkpoint{
                    size = Size + byte_size(Bytes),
                    crc = erlang:crc32(Crc, Bytes),
                    unsynced = StillUnsynced
                }
            }};
        Failed ->
            {error, {checkpoint, Failed}}
    end.

sync_stream(Unsynced, #wal{sync_bytes = SyncBytes}) when Unsynced < SyncBytes ->
    {ok, Unsynced};
sync_stream(_Unsynced, #wal{io_mod = IoMod, checkpoint = #checkpoint{tmp_fd = TmpFd}}) ->
    {io_sync(IoMod, TmpFd), 0}.

%% @doc Completes the checkpoint of a stream. `Size' and `Crc' are those of
%% the whole encoding.
snapshot_stream_end(Size, Crc, Wal = #wal{checkpoint = #checkpoint{size = Size, crc = Crc}}) ->
    complete_checkpoint(Wal);
snapshot_stream_end(_Size, _Crc, _Wal) ->
    {error, {checkpoint, incomplete_stream}}.

%% Performs steps 2 to 5 of "Files" in the module documentation.
complete_checkpoint(Wal = #wal{dir = Dir, io_mod = IoMod, checkpoint = Checkpoint}) ->
    #wal{generation = OldGeneration, log_fd = OldLogFd, contents = OldContents} = Wal,
    #checkpoint{generation = Generation, tmp_path = TmpPath, tmp_fd = TmpFd} =
        Checkpoint,
    Contents = contents_above_checkpoint(OldContents, Checkpoint),
    try
        ok = io_write(IoMod, TmpFd, encode_checkpoint_end(Contents, Checkpoint)),
        ok = io_sync(IoMod, TmpFd),
        ok = file:close(TmpFd),
        ok = io_rename(IoMod, TmpPath, generation_file(Dir, Generation, ".ckpt")),
        ok = sync_dir(IoMod, Dir),
        {ok, LogFd} = create_log(IoMod, Dir, Generation, <<>>),
        _ = file:close(OldLogFd),
        _ = file:delete(generation_file(Dir, OldGeneration, ".wal")),
        _ = file:delete(generation_file(Dir, OldGeneration, ".ckpt")),
        {ok, Wal#wal{
            generation = Generation,
            log_fd = LogFd,
            contents = Contents,
            checkpoint = undefined
        }}
    catch
        error:{badmatch, Error} ->
            {error, {checkpoint, Error}}
    end.

%% @doc See "The form of a snapshot" in `peace_storage'.
snapshot_form() ->
    stream.

contents_above_checkpoint(Contents = #contents{entries = Entries}, #checkpoint{index = Index}) ->
    IsAbove = fun(EntryIndex, _Entry) -> EntryIndex > Index end,
    Contents#contents{entries = maps:filter(IsAbove, Entries)}.

%% The last record of a checkpoint.
encode_checkpoint_end(Contents, #checkpoint{index = Index, size = Size}) ->
    #contents{promised = Promised, meta = Meta, entries = Entries} = Contents,
    encode_record({checkpoint, Promised, Index, Size, Entries, Meta}).

%% Creates the log of a generation with the bytes `Records', and opens the
%% log for appending. A log that exists is replaced. The log is durable after
%% this function has returned. See "Recovered data is durable".
create_log(IoMod, Dir, Generation, Records) ->
    Path = generation_file(Dir, Generation, ".wal"),
    TmpPath = generation_file(Dir, Generation, ".wal.tmp"),
    maybe
        {ok, LogFd} ?= io_open(IoMod, TmpPath, [write, raw, binary]),
        case write_log(IoMod, Dir, LogFd, TmpPath, Path, Records) of
            ok ->
                {ok, LogFd};
            {error, Reason} ->
                _ = file:close(LogFd),
                {error, {create_log, Reason}}
        end
    end.

%% The handle stays open after the rename. Its position is the end of the
%% log, so later writes append.
write_log(IoMod, Dir, LogFd, TmpPath, Path, Records) ->
    maybe
        ok ?= io_write(IoMod, LogFd, [?HEADER, Records]),
        ok ?= io_sync(IoMod, LogFd),
        ok ?= io_rename(IoMod, TmpPath, Path),
        sync_dir(IoMod, Dir)
    end.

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
