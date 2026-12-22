%% The messages that the processes of peace send to each other.
%%
%% Each record has the name and the fields, in order, of the tuple that
%% earlier versions of peace sent. A record is a tuple whose first element is
%% the name of the record, so each message is the same term as before. The
%% version of the messages between servers (`peace_wire') does not change.
%%
%% `{learned, Entries}' and the calls and casts to `peace_server' stay
%% tuples:
%%
%% <ul>
%% <li>`{learned, Entries}' has the shape of a decided entry of the log,
%%   `{learned, Value}'. A record `learned' would also name every decided
%%   entry.</li>
%% <li>The calls and casts `value' and `form' have more than one size. A
%%   record has one size.</li>
%% </ul>

%% === The envelopes between servers. See `peace_wire'. ===

%% A message of the protocol. `body' is `msg()' of `peace_core', encoded in
%% `version'. `range' is the range of versions of the sender.
-record(peace_msg, {
    version :: peace_wire:version(),
    range :: peace_wire:range(),
    from :: peace:member(),
    to :: peace:member() | any,
    body :: term()
}).

%% A message of a snapshot transfer. `body' is `msg()' of `peace_transfer',
%% encoded in `version'.
-record(peace_chunk, {
    version :: peace_wire:version(),
    range :: peace_wire:range(),
    from :: peace:member(),
    to :: peace:member(),
    body :: term()
}).

%% The answer to an envelope of a version that the receiver does not handle.
%% `range' is the range of versions of the receiver.
-record(peace_versions, {
    range :: peace_wire:range(),
    from :: peace:member()
}).

%% === The messages of the protocol. See `peace_core'. ===

%% A candidate asks for a promise in `epoch'. The receiver reports the
%% entries from `first_index' on.
-record(prepare, {
    epoch :: peace:epoch(),
    first_index :: peace:index()
}).

%% A promise not to accept a proposal of an earlier epoch than `epoch'.
%% `entries' are the entries from the first index of the `prepare' on.
-record(promise, {
    epoch :: peace:epoch(),
    entries :: [peace_core:report()],
    snapshot_index :: non_neg_integer()
}).

%% A leader proposes `entries'. `commit_index' is the commit index of the
%% leader. `stamp' is the clock reading of the leader, which the follower
%% echoes in its `accept'.
-record(propose, {
    epoch :: peace:epoch(),
    entries :: [{peace:index(), peace_core:value()}],
    commit_index :: peace:index(),
    stamp :: integer()
}).

%% A follower stored the entries at `indexes'. `stamp' is the `stamp' of
%% the latest `propose' that the follower accepted.
-record(accept, {
    epoch :: peace:epoch(),
    indexes :: [peace:index()],
    stamp :: integer()
}).

%% A refusal of a `prepare', a `prevote' or a `propose'. `promised' is the
%% epoch that the sender promised.
-record(nack, {
    promised :: peace:epoch()
}).

%% A server asks whether the receiver would promise `epoch'. A prevote
%% changes no state.
-record(prevote, {
    epoch :: peace:epoch()
}).

%% The answer yes to a `prevote'.
-record(prevote_ok, {
    epoch :: peace:epoch()
}).

%% A server asks for the decided entries from `first_index' on.
-record(catchup, {
    first_index :: peace:index()
}).

%% A snapshot of the decided log up to `index'.
-record(install, {
    index :: peace:index(),
    snapshot :: peace_core:snapshot()
}).

%% The configuration that was applied at `index'.
-record(config, {
    index :: peace:index(),
    config :: peace_core:config()
}).

%% A leader asks a member to prove its identity. See "Member identity" in
%% `peace_core'.
-record(challenge, {
    nonce :: peace_core:nonce()
}).

%% The answer to a `challenge', with the same nonce.
-record(challenge_ok, {
    nonce :: peace_core:nonce()
}).

%% === The messages of a snapshot transfer. See `peace_transfer'. ===

%% A sender offers the snapshot `id'.
-record(offer, {
    id :: peace_transfer:id()
}).

%% A receiver asks for the bytes of the snapshot `id' from `offset' on.
-record(request, {
    id :: peace_transfer:id(),
    offset :: non_neg_integer()
}).

%% The bytes of the snapshot `id' from `offset' on.
-record(chunk, {
    id :: peace_transfer:id(),
    offset :: non_neg_integer(),
    bytes :: binary()
}).

%% === The messages between a server and its writer. See `peace_writer'. ===

%% A cast to the writer: write `batch'. `seq' numbers the writes.
-record(write, {
    seq :: non_neg_integer(),
    batch :: peace_storage:batch()
}).

%% A cast to the writer: write the snapshot of a batch. See `peace_storage'.
-record(snapshot, {
    batch :: peace_storage:batch()
}).

%% Casts to the writer: store the snapshot at `index', which arrives as a
%% stream of chunks. `size' and `crc' are those of the whole encoding. See
%% "Snapshots as a stream" in `peace_storage'.
-record(stream_begin, {
    index :: peace:index()
}).
-record(stream_chunk, {
    bytes :: iodata()
}).
-record(stream_end, {
    size :: non_neg_integer(),
    crc :: non_neg_integer()
}).

%% The writer stored a chunk and can take the next chunk.
-record(stream_chunk_written, {
    writer :: pid()
}).

%% The writer finished every write up to `seq'.
-record(written, {
    writer :: pid(),
    seq :: non_neg_integer()
}).

%% The writer finished the write of a snapshot.
-record(snapshot_written, {
    writer :: pid()
}).

%% === Other messages to a server. ===

%% A process encoded the snapshot at `index' as `chunks'. `size' is the
%% size of the encoding in bytes, and `crc' is the CRC of the encoding.
-record(peace_encoded, {
    index :: peace:index(),
    chunks :: [iodata()],
    size :: non_neg_integer(),
    crc :: non_neg_integer()
}).

%% The answer of a server to a value of a session. `label' identifies the
%% value in the session.
-record(peace_session_reply, {
    label :: term(),
    reply :: term()
}).
