# jawnqld service and phone foreground-service contract

How the local `jawnqld` service owns the database, who talks to it, and what
the Android foreground-service wrapper reads. The engine roadmap, decisions and
slice status live in `docs/jawnql.md`; the on-disk format is in
`docs/jawnql-format.md`.

## Process shape

`jawnqld` is the foreground daemon in `engine/crates/jawnql-service` (binary
`jawnqld`, gated by the crate's `service` feature, enabled by default). One
process owns one encrypted database file, its writer, its page cache and its
house key:

```
jawnqld --db PATH --key-file PATH [--socket PATH]
        [--device-class server|member|leaf]
        [--power mains|charging|battery:<percent>]
        [--state-file PATH] [--shun-file PATH] [--auth-token-file PATH]
        [--node NAME --sync-key-file PATH] [--sync-peer NAME=SOCKET]... [--json]
jawnqld --version | --help
```

- `--db PATH` — the encrypted database the daemon owns.
- `--key-file PATH | --key-hex HEX` — the 32-byte house key (raw 32 bytes or
  64 hex characters). The daemon wraps it in a `KeyHolder` whose `Debug` is
  `KeyHolder(<redacted>)` over a zeroizing `jawnql_crypto::HouseKey` (wiped on
  drop; transient key-file/hex buffers are zeroized after load); the key never
  appears in a status, error or log payload. Clients hold a per-process
  session token, not the key. The daemon moves its `KeyHolder` into the
  durable handler (`KeyHolder::open_durable` consumes the holder;
  `DurableHandler::open_with_house_key` takes the `HouseKey` by value),
  so the handler's zeroizing `HouseKey` is the service's single key copy
  and the storage layer derives and wraps the database DEK from it — no
  second raw key copy is kept beside the handler for the daemon's
  lifetime, and the key is wiped when the handler drops.
- `--socket PATH` — local endpoint. Default: `$XDG_RUNTIME_DIR/jawnqld.sock`,
  else `~/.president/jawnqld.sock`.
- `--device-class` — `server`/`hub`, `member`/`laptop`/`desktop` or
  `leaf`/`phone`; sizes the adaptive page cache (512/128/32 MiB on mains,
  halved below 50% battery, quartered below 20%, floored at 1 MiB) and gates
  maintenance/interactive compression to mains or charging.
- `--power` — `mains`/`ac`, `charging`, `battery` or `battery:<percent>`.
- `--state-file PATH` — write the phone foreground-service state file below.
- `--shun-file PATH` — active shunned identity snapshot (see below); a
  `Peer` envelope naming a shunned `from`/`to` identity is refused with
  `SVC_SHUNNED` before the handler sees it.
- `--auth-token-file PATH` — local client-auth token (32 raw bytes or 64
  hex characters, the key-file spellings) clients must present at `Hello`
  before a session is issued; see Local client authentication below.
  Distinct from the house key: it gates session issue only and never
  opens the database.
- `--node NAME --sync-key-file PATH` — enable signed peer replication
  (rail A; must be given together). `--node` is this node's peer name; the
  key file holds 32 raw bytes, 64 hex characters, or a secret text hashed
  with SHA-256 as the `SyncKey`. Without `--node` the `Peer` opcode stays
  `SVC_UNSUPPORTED`.
- `--sync-peer NAME=SOCKET` — start the peer sync driver thread for that peer
  (repeatable for several peers). Every 120 ms the driver pulls this daemon's
  change feed through its own `Peer` opcode, pushes the changes to the peer's
  socket with the SyncKey-signed `JQPEER1` envelope and advances its per-peer
  cursor on the `PushAck`, so two daemons started with each other's
  `--sync-peer` replicate committed rows both ways (job 00001372).
- `--json` — readiness line as JSON on stderr.

At start the daemon takes the exclusive `<db>.lock`, opens the encrypted
store with the held key, binds the local endpoint, writes the ready line on
stderr and serves the foreground until it is stopped. A second daemon on the
same database is refused with `SVC_DB_LOCKED`; a lock file left by a killed
daemon is reclaimed when its owner pid is no longer alive.

## Local transport

Two platform transports share one byte-stream contract (`transport.rs`):

- **Unix (Linux, macOS, Android):** a Unix-domain socket created owner-only
  (`0600`). A stale socket file left by a dead daemon is removed; a socket a
  live daemon answers on is refused rather than stolen.
- **Windows:** a byte-mode named pipe. A configured path that is not already
  `\\.\pipe\...` maps to `\\.\pipe\jawnqld-<sanitized path>` (non-alphanumeric
  characters become `-`), so a supervisor keeps passing the same socket path.
  The pipe uses the default Windows pipe DACL (creator/owner, SYSTEM and
  Administrators) and the first-instance flag refuses a second daemon. The
  same `serve_connection` loop runs over the pipe.

Packaging note: `jawnqld` is declared with `required-features = ["service"]`,
a default feature of `jawnql-service`. `scripts/build_jawnql.pl` stages a
required-features bin when every feature it needs is a default feature of its
crate, so `jawnqld` is built with the component `service` feature and staged
beside `perl/jawnql/jawnql` as `perl/jawnql/jawnqld` with its `.update`
sidecar; a bin that needs a non-default optional feature is still left to its
own packaging slice (`t/jawnql-build-artifacts.t` pins both).
`t/jawnql-daemon-smoke.t` starts the staged `perl/jawnql/jawnqld` on a temp
database, key file and socket, runs `perl/jawnql/jawnql status --socket ...
--json` against it and checks a restart reclaims the socket and lock (skipped
when the staged binaries are absent).

## Framing and opcodes

A persistent stream carries length-prefixed binary frames:

```
u32 payload_len | u8 opcode | u8 flags | u16 reserved | u32 request_id | payload
```

All integers are little-endian. `payload_len` is capped at 16 MiB
(`MAX_PAYLOAD`); the incremental `FrameDecoder` tolerates arbitrary read
splits. Every reply echoes the request id.

| Opcode | Value | Direction | Meaning |
|---|---|---|---|
| `Hello` | 1 | request | Register a process session; reply `u64 session_id | 16-byte token`. Body: `u16 name_len | name | u16 protocol_version` (+ the 32-byte local auth token when the daemon requires one, see below); a missing or different version is refused with `SVC_BAD_FRAME` before a session or token is issued (currently 1). |
| `Auth` | 2 | request | Re-authenticate an existing session. |
| `Query` | 3 | request | Read body (see below). |
| `Commit` | 4 | request | Write body; reply `u64 commit id`. |
| `Status` | 5 | request | Reply 13 little-endian `u64` counters: sessions, queries, commits, conflicts, auth_failures, wal_bytes, cache_hits, cache_misses, fsyncs, wakeups, p50_ms, p95_ms, p99_ms. |
| `Result` | 6 | reply | Success payload. |
| `Error` | 7 | reply | Payload `code\0message`; codes include `SVC_FRAME_TOO_LARGE`, `SVC_BAD_FRAME`, `SVC_UNKNOWN_OPCODE`, `SVC_UNAUTHORIZED`, `SVC_HANDLER_ERROR`, `SVC_TRANSPORT`, `SVC_UNSUPPORTED`, `SVC_SHUNNED`, `SVC_DB_LOCKED`, `SVC_RESTORE_LIVE_DB`, `SVC_PLATFORM_UNSUPPORTED`. |
| `Bye` | 8 | request | Close the session. |
| `Backup` | 9 | request | Online backup to a destination path. |
| `Restore` | 10 | request | Restore a backup to a new database path. |
| `Queue` | 11 | request | Typed Minion queue operation. |
| `IrQuery` | 12 | request | Binary IR query plan envelope. |
| `Peer` | 13 | request | Opaque signed peer envelope (`JQPEER1` bytes) proxied from the signed peer edge. |
| `Power` | 14 | request | Report a runtime power change to the foreground controller; reply `[u64 cache_bytes][u8 maintenance_allowed][u8 interactive_compression]`. Body: `[u16 spec_len][utf8 power spec]` (`mains`/`ac`, `charging`, `battery`, `battery:<percent>`), using the `--power` spelling. Refused with `SVC_UNSUPPORTED` when the daemon has no foreground controller (started without `--state-file`). |
| `Jawncode` | 15 | request | Native jawncode one-call capability lookup (best capability plus compiled plan); body `[u8 version=1][u8 op=1][u16 query_len][query][u8 flags][optional surface][optional app][optional f32 vector][u32 limit]`; reply `[u8 found]` or `[u8 1][u16 name_len][name][i64 score][u16 canonical_len][canonical][u16 ir_len][ir]`. See `engine/crates/jawnql-service/src/jawncode_wire.rs`. |
| `Retrieval` | 16 | request | Native Guide/voice hybrid retrieval search (BM25 + quantized vector + structured filters); body `[u8 version=1][u8 op=1][u16 flags][u16 text_len][text][optional index/uuid/app/kind/action_kind/f32 vector/i64 from/to][u32 limit]`; reply `[u8 ok=1][u32 count]` then per hit index/pointer/uuid/app/kind/action_kind/ts/title/excerpt/score/bm25/vector. See `engine/crates/jawnql-service/src/retrieval_wire.rs`. |

Every request except `Hello` prefixes its body with `u64 session_id` and the
16-byte token. A missing or wrong token is `SVC_UNAUTHORIZED`; a handler
failure is delivered as an `Error` frame without dropping the connection.

Session tokens are 128-bit and drawn from the OS CSPRNG
(`jawnql_crypto::fill_random`) per `Hello` in the daemon
(`SessionRegistry::with_os_entropy`); only a hash is stored and the client
holds the token, never the key. `SessionRegistry::with_seed` keeps the seeded
splitmix64 stream for deterministic tests.

### Local client authentication (optional `--auth-token-file`)

The owner-only socket/pipe is the default gate; a daemon started with
`--auth-token-file PATH` additionally requires a local auth token at
`Hello`. The token rides appended after the protocol version
(`encode_hello_with_local_auth` / `Client::hello_with_local_auth`;
32-byte token from a file holding 32 raw bytes or 64 hex characters,
`ops::load_local_auth_token_file`). The core holds it in a zeroizing
`HouseKey` (`ServiceCore::with_local_auth_token`), compares it in
constant time and counts failures in `auth_failures`; a missing or
wrong token is refused with `SVC_UNAUTHORIZED` before any session or
session token is issued. Without `--auth-token-file` the `Hello` body
is unchanged and older clients keep working. The `jawnqld` ops
subcommands accept `--auth-token-file PATH` and present the same token
(the `jawnql` CLI/library clients use `hello_with_local_auth`).

### Bodies

These bodies are after the auth prefix.

- **Query / Commit (key-value bodies, `embedded.rs`):**
  - `Get` `[1][u16 table_len][table][u16 key_len][key]` → reply
    `[u8 present][u32 value_len][value]`.
  - `Put` `[2][u16 table_len][table][u16 key_len][key][u32 value_len][value]`
    → reply `u64 commit id`.
  - `Delete` `[3][u16 table_len][table][u16 key_len][key]` → reply
    `u64 commit id`.
- **Backup (`Backup` opcode):** `[u16 path_len][utf8 path]` → report
  `[u64 pages][u64 bytes][u64 snapshot_seq]`.
- **Restore (`Restore` opcode):** `[u16 src_len][src][u16 dst_len][dst]` →
  report `[u64 pages][u64 bytes][u8 verified]`. Restoring onto the live
  database path is refused with `SVC_RESTORE_LIVE_DB`; restore to a new path.
- **Queue (`Queue` opcode, `queue.rs`):** first byte is the op:
  - Enqueue `[1][u16 queue][u16 task][u32 args][u16 retries]` → reply
    `u64 job_id`.
  - Dequeue `[2][u16 queue]` → `[u8 present]`; when 1, job record
    `[u64 id][u16 queue][u16 task][u32 args][u16 retries][u16 attempts]`.
  - Assistant `[3][u16 worker][u16 queue][u16 state]` → `[u8 1]` (worker
    heartbeat/state record).
  - Finish `[4][u64 id][u8 ok][u32 result]` → `[u8 1]`; `ok=1` removes the
    job, `ok=0` requeues it while `attempts <= retries`, else removes it.
  - ListJobs `[5][u32 offset][u32 limit][u16 queue][u16 task][u16 state]
    [u64 before]` → `[u64 total][u32 count]` + job records each followed by
    `[u8 pending]`; empty queue/task/state and `before=0` match any,
    `limit=0` returns every match past `offset`, `state` is `inactive`
    (pending) or `active` (handed out), newest id first.
  - Stats `[6]` → `[u64 enqueued][u64 pending][u64 active][u64 total]
    [u64 assistants]` (distinct workers recorded through Assistant since
    the last reset).
  - RetryJob `[7][u64 id][u16 retries][u8 has_attempts][u16 attempts]
    [u16 queue]` → `[u8 ok]`; requeues the job at its queue tail when its
    used retries (`attempts - 1`, floored at 0) equal `retries`, optionally
    installing a new retry budget and/or queue (empty queue = unchanged).
  - Reset `[8][u8 all]` → `[u8 1]`; `all=1` drops every job, pending list
    and assistant record and restarts the id sequence at 1 (scoped resets
    are caller-local and refused).
  String fields are `u16` length-prefixed UTF-8; byte fields `u32`
  length-prefixed. Jobs persist in the encrypted store (`minion_jobs`,
  `minion_meta`, `minion_assistants`) so enqueued work survives a restart.
- **IrQuery (`IrQuery` opcode):** `[u16 version=1][u32 plan_len][plan bytes]`
  (`encode_ir_body`/`decode_ir_body`). `DurableHandler` decodes the envelope
  and currently returns `SVC_UNSUPPORTED`; the query-core executor and plan
  codec are the remaining integration.
- **Peer (`Peer` opcode):** the authenticated body is raw `JQPEER1` envelope
  bytes and the reply is the raw peer response envelope. The service core
  does not parse the envelope; it enforces the local session token on the
  owner-only local socket/named pipe and the shun snapshot first, then calls
  the handler. Built with the optional `peer` feature (enabled by default;
  `jawnql-service` depends on `jawnql-repl`, never the reverse), `jawnqld`
  wraps its `DurableHandler` in `jawnql_service::peer::PeerHandler`:
  query/commit/status/backup/restore/queue/ir_query delegate to the durable
  handler and `peer_envelope` calls `jawnql_repl::PeerSyncHandler::handle_request`
  (`PeerSyncHandler::new(node, key, BatchCodec::fast())`). A `ReplError` maps
  to `SVC_HANDLER_ERROR` with its stable `REPL_*` code in the message
  (`REPL_BAD_SIGNATURE`, `REPL_BAD_BATCH`, ...). A plain wrapper (no `--node`)
  keeps `SVC_UNSUPPORTED`. **Two-daemon row replication (job 00001372):** the
  durable handler keeps each row it writes (a `Commit` `Put`/`Delete`, an
  `ir_query` write plan, a transaction commit) in a `take_row_changes` buffer;
  `PeerHandler` drains it into the `PeerSyncHandler` change feed as a
  `ChangeRecord` with uuid `jq1:<hex table>:<hex key>`, next revision, HLC and
  the row value or a tombstone (internal `minion_*`, `jawncode_*`,
  `retrieval_*` and `_meta` tables are skipped), and an inbound `Push`
  materialises its rows into the local store beside the feed append
  (`PeerSyncHandler::open_request` verifies/decodes an envelope without
  applying it; the handler applies the push records). `PeerSyncDriver` keeps a
  per-peer cursor, pulls its own feed over the `Peer` opcode, sends the signed
  push to the peer's socket and advances on the ack; `jawnqld --sync-peer
  NAME=SOCKET` spawns its 120 ms thread. `DBD::JawnQL` gains `OP_PEER` (13) and
  `jawnql_peer_envelope($envelope)` for the Perl house seam. The existing house signed peer connection
  (signatorial / `remote_machine`, port 8022) is the cross-machine TLS edge;
  the Perl sync/peer process proxies frames to each peer's local `jawnqld`
  socket. No frame chunking in v1 (16 MiB payload cap; repl caps batches and
  oversized feed/outbox data stays in the durable segments).
- **Jawncode (`Jawncode` opcode):** the Guide/voice one-call lookup: the best
  capability for a natural-language query plus its compiled plan, served over
  the native capability FTS/vector index (`jawncode_wire.rs`). Request
  `[u8 version=1][u8 op=1][u16 query_len][query][u8 flags]` where bit 0/1/2
  mean a surface filter / app filter / dense `f32` query vector follows,
  then those optional fields and `[u32 limit]`. Reply `[u8 found]` (0 = no
  capability scored) or `[u8 1][u16 name_len][name][i64 score]
  [u16 canonical_len][canonical plan IR][u16 ir_len][row ir]`. Truncated,
  unknown-version, unknown-op and trailing-garbage bodies are refused
  (`SVC_BAD_FRAME` / `SVC_UNSUPPORTED`); `ServiceHandler::jawncode` has an
  `SVC_UNSUPPORTED` default and `PeerHandler` forwards it. The embedded
  handlers seed the registry from `perl/gb` source text or change-feed JSONL
  (`jawncode_add_source`/`jawncode_apply_jsonl`/`jawncode_remove`). A `Commit`
  `Put` to `jawncode_index` (key = capability name, value = the row's JSONL
  line) upserts the registry and native index and rewrites the durable
  `jawncode_index_meta` manifest (`rows`); a `Commit` `Delete` removes it from
  both; `DurableHandler` rebuilds from that manifest on open, so the lookup
  answers after a reopen. `jawnqld jawncode --socket PATH --query TEXT
  [--surface S] [--app A] [--limit N] [--json]` is the ops subcommand that sends
  the same `Jawncode` frame through the transport client (exit 2 on a bad
  `--limit`, exit 0 with a no-match line when nothing scores). The same opcode
  carries two additive wire ops beyond the lookup: `op = 2` (`JAWNCODE_READ`)
  sends `[u8 version=1][u8 op=2][u16 query][u8 flags][optional surface][optional
  app][u32 limit]` and runs the lowered read-capability plan
  (`lower_capability_read`) over the native index rows, replying
  `[u32 count][u16 name][u16 ir]…`; `op = 3` (`JAWNCODE_PROGRAM`) sends
  `[u8 version=1][u8 op=3][u16 source][u8 flags][optional i64 now_ms][optional
  u16 place]` and compiles plus runs the `(program …)` source against the index
  (fallback/optional/retry honoured, `when` checked against the supplied
  context), replying with each program's name, value text, effect/fingerprint
  and call records (capability, effect, group, fingerprint, optional bind and
  resolved slot values). Truncated, unknown-op and trailing-garbage bodies are
  refused with `SVC_BAD_FRAME`; the transport client exposes
  `jawncode_read`/`jawncode_run_programs` beside `jawncode_lookup`.
  The Perl `DBD::JawnQL` client speaks the same frame (`OP_JAWNCODE` with the
  `jawncode_wire.rs` codecs and `jawnql_jawncode_lookup`), and
  `AgentTools.pm` installs the one-call lookup bridge lazily when
  `misc/minion_jawnql_socket` or `JAWNQL_SOCKET` is set, falling back to the
  local snapshot when the daemon is absent, declines or errors. The op 3
  request also carries optional `allowed` and `confirmed` capability-name lists
  (flag bits 2/3) that build the service's `CapabilityPolicy` (reads always
  allowed; listed capabilities allowed; write/confirm capabilities require an
  allow entry and a confirmation), its reply reports `requires_confirmation` per
  call, and unlisted/unconfirmed calls fail with
  `capability_not_allowed:<name>` / `confirmation_required:<name>`. Compiled
  programs are persisted independently: a `Commit` `Put`/`Delete` to the
  `jawncode_programs` collection (key = program name, value = the canonical
  `(program-def …)` line) upserts/removes the program and rewrites the durable
  `jawncode_programs_meta` manifest (`rows`), rebuilt on open. `op = 2` also
  accepts an optional dense `f32` vector after the filters (`FLAG_VECTOR`), and
  both op 2 (`read_capability_rows_native`) and op 3 program capability lookups
  resolve `Plan::Search{Fts}` against the native `JawncodeFtsIndex`/`RetrievalIndex`
  (BM25 plus optional hybrid vector ranking, mapping hits back to registry rows
  so surface/app filters, projection and limit apply in order); an empty native
  index or a query error falls back to the registry row scan.
  The Perl `DBD::JawnQL` client also speaks the read/program ops
  (`jawnql_jawncode_read`/`jawnql_jawncode_program`), and `AgentTools.pm`
  exposes `jawncode_index_read`/`jawncode_index_program` plus the
  `guide_capability_read`/`guide_capability_program` entries with the local
  snapshot or compiled-program VM fallback.
- **Retrieval (`Retrieval` opcode):** the native Guide/voice retrieval
  body: a hybrid BM25 + quantized-vector search over the service
  `RetrievalStore` (`retrieval.rs`: `jawnql_fts::RetrievalIndex` plus the
  `index:pointer` document map, structured filters uuid/app/kind/
  action_kind/from/to epoch ms, `include_private` and the `index` selector
  memory/code/semantic). Request
  `[u8 version=1][u8 op=1][u16 flags][u16 text_len][text]` then the flagged
  optional `index`, `uuid`, `app`, `kind`, `action_kind`, `i64 from_ms`,
  `i64 to_ms`, `u32 dim | f32*` and trailing `[u32 limit]`. Reply
  `[u8 ok=1][u32 count]` then per hit six length-prefixed u16 strings
  (index, pointer, uuid, app, kind, action_kind), `i64 ts`, title and
  excerpt strings, `f64 score`, an optional `f64 bm25` and an optional
  `f64 vector` (each preceded by a 0/1 flag). Documents enter through the
  change-feed collection `retrieval_index` as one deterministic JSONL line
  per doc keyed `index:pointer` (keys action_kind, app, index, kind,
  pointer, text, title, ts, uuid, vector, visibility); the durable handler
  keeps each row as its own `retrieval_index` collection row and rebuilds the
  store on first retrieval use by scanning that collection (a legacy `retrieval_index_meta`
  manifest is still read when the collection is empty), so no `Commit`
  rewrites an ever-growing manifest. Private docs are excluded unless
  `include_private`, sealed and
  tombstoned never; the Perl seam still re-reads every pointer live.
  `ServiceHandler::retrieval` has an `SVC_UNSUPPORTED` default and
  `PeerHandler` forwards it; the transport client exposes
  `Client::retrieval_search`. The Perl client bridge
  (`SemanticIndex.pm` `jawnql_retrieval_socket_install`) speaks the opcode over
  the local socket and answers the seam's `{ ok, pointers }` bridge shape with
  the hit items, which the seam builder normalises and `memory_index_retrieve`
  re-reads live; pinned end to end against a fake jawnqld socket in
  `t/2295-jawnql-retrieval-seam.t`.
  The retrieval latency/memory measurement (job 00001096) uses the additive
  `engine/crates/jawnql-service/examples/retrieval_bench.rs` runner over the
  imported derived corpus; job 00001100 removed the per-Put
  `retrieval_index_meta` manifest rewrite that hit `TXN_BATCH_TOO_LARGE` at
  ~12 rows, so every row is its own durable `retrieval_index` row and a
  reopen scans the collection (the legacy manifest is still read when the
  collection is empty); the socket import of the full derived corpus is
  measured in docs/jawnql.md. A full-corpus search
  excerpts every candidate before the post-ranked `index` filter (follow-up
  00001101).
  The packed batch import (job 00001113) adds `Opcode::Retrieval` op 2
  (`RETRIEVAL_IMPORT`): `DurableHandler::retrieval_import_lines` validates a
  batch of JSONL lines and packs rows per durable page (one commit for many
  rows), `MemoryHandler` serves the same op, `DBD::JawnQL::jawnql_retrieval_import`
  and `scripts/jawnql_import_retrieval.pl --socket` batch the corpus (256 rows /
  256 KiB), and the `retrieval_import_bench` example reports
  import/pages/db size/reopen/first-use. The 65,505-row corpus (30.9 MB) imports
  in ~3.1–4.6 s into 4,640 pages and a 38.0 MB database (was 509 MB).
  `DurableHandler::open` no longer rebuilds the in-memory `RetrievalStore`: the
  first retrieval search/import/remove/index access loads it once
  (`ensure_retrieval_loaded`; `retrieval_loaded` exposes the state), which cuts
  reopen to ~149 ms (+ first-use 2.93 s) from ~2.3–2.65 s while status and
  non-retrieval work stay fast; the crate test
  `durable_reopen_defers_retrieval_load_until_first_use` and the bench fields
  `reopen_ms`/`loaded_after_open`/`first_use_ms` pin it.
- **IrQuery (`IrQuery` opcode):** `[u16 version=1][u32 plan_len][plan]`
  canonical-JSON logical IR plan (the `DBD::JawnQL::Backend::run_ir` shape).
  The service decodes scan/filter/project/order/limit/aggregate plans into
  `jawnql_planner::Plan`, materialises the referenced collections from the
  embedded handler's live rows (`MemoryHandler::ir_rows` / `DurableHandler::ir_rows`
  over `MvccStore::scan_table`; JSON object rows map by key, array/raw rows use
  `cN` or `{key, value}` columns), compiles and executes them with
  `jawnql-exec`, and replies with JSON
  `{columns, rows, rows_affected, last_insert_id}` (plain JSON row arrays,
  the bench/dual-read shape). Unsupported plan nodes/expressions are refused
  with `SVC_UNSUPPORTED` and malformed JSON with `SVC_BAD_FRAME`.
- **Power (`Power` opcode):** `[u16 spec_len][utf8 power spec]` using the
  `--power` spelling (`mains`/`ac`, `charging`, `battery`, `battery:<percent>`).
  The core calls the foreground controller: resizes the adaptive cache,
  rewrites the state file and sets the store cache limit, then replies
  `[u64 cache_bytes][u8 maintenance_allowed][u8 interactive_compression]`.
  With no foreground controller (no `--state-file`) the frame is refused with
  `SVC_UNSUPPORTED`.

### Shun enforcement (lost/stolen device)

The authority is `device_identity_shunned()` in `lib/JawnOS/Domain/Device.pm`
(active `device_shun` settings rows for `lost`/`stolen`, not cleared, not
expired). The manager/peer proxy exports the active strong identity keys
(`signatorial`, `paired_uuid`, `peer_uuid`, `machine_uuid`, `mac`, `uuid`)
to the snapshot file passed as `--shun-file`: one identity per line, optional
`key=value`, `#` comments, case-insensitive. The service re-reads the file on
each `Peer` frame (a missing file means no active shuns; a read error keeps
the last snapshot), extracts `from`/`to` from the `JQPEER1` header without
holding a `SyncKey`, and answers `SVC_SHUNNED` before `peer_envelope` is
called. The Perl signed-peer edge still calls `device_identity_shunned()`
before proxying, so the shun holds at both boundaries.

## Page cache

The store's page cache is bounded by `StoreOptions.cache_limit_bytes` (default
64 MiB) and resized at daemon start from the adaptive policy
(`--device-class`/`--power`, see `policy.rs`): `Store::set_cache_limit_bytes`
adjusts the capacity and evicts clean pages LRU. Dirty committed pages are
never evicted; a commit whose dirty pages exceed the limit checkpoints and
recycles the WAL (checkpoint-on-over-cap). `Store::cache_stats()` reports
capacity, used/dirty bytes, page counts, hits, misses, evictions and over-cap
checkpoints; `Status` `cache_hits`/`cache_misses` and `HandlerStatus` come from
those live counters.

## Phone foreground-service state file

A phone keeps `jawnqld` in an Android foreground service so the process
survives Doze and the same local protocol serves every app there. The Android
Java wrapper is outside this repository; this is the contract it uses.

The daemon writes the state file atomically (temp file and rename) at start
and on every power observation, and removes it on a clean stop:

```
running=1
pid=<daemon pid>
db=<database path>
socket=<socket or pipe path>
device_class=leaf
power=battery:<percent>
cache_bytes=<resolved page-cache bytes>
maintenance_allowed=0|1
updated_ms=<unix epoch milliseconds>
```

Fields are line-oriented `key=value`; extra lines are ignored, missing
required fields are an error. `ForegroundState::notification_text()` renders
one line for the notification, for example
`JawnOS database (leaf, battery:10, cache 4 MiB, maintenance deferred)`.

Wrapper contract:

1. Start `jawnqld --db PATH --key-file PATH --socket PATH
   --device-class leaf --power battery:<percent> --state-file PATH`.
2. Watch the state file for the notification text (class, power, cache size,
   maintenance). The daemon is the only writer; a missing file means the
   daemon is not running.
3. Pass the current power state on start. For runtime power changes send the
   `Power` opcode (`jawnql` client `Client::power`) to the running daemon; the
   core resizes the adaptive cache, sets the store cache limit and rewrites the
   state file without a restart. The `jawnqld power --socket PATH --power SPEC`
   ops subcommand sends the same frame for a shell wrapper. A wrapper that
   cannot send frames yet can still restart the daemon with a new `--power`
   while the state file shows `running=1`.
4. Stop the daemon with the normal child-process stop; the state file is
   removed on a clean exit (a killed daemon leaves it, so prefer the pid in
   the file or the database lock to decide liveness).

## Admin commands

`jawnql` (`engine/crates/jawnql-cli`) is the client/admin tool:

- `jawnql status --socket PATH [--json]` — connects, opens a session, prints
  the metrics above. Socket ops on `jawnqld` itself (`status`, `health`,
  `power`, `backup`, `restore`) take `--auth-token-file PATH` when the
  daemon was started with one.
- `jawnql backup --socket PATH --dest PATH [--json]` and
  `jawnql restore --socket PATH --src PATH --dest PATH [--json]` — online
  backup/restore through the running daemon.
- `jawnql doctor --db PATH --key-file|--key-hex ... [--quick] [--json]` and
  `jawnql verify --db PATH ...` — integrity check and lock-file presence.
- `jawnql store check|compact|backup|restore|rekey` — offline storage
  maintenance.
