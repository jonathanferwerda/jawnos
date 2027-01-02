# jawnql on-disk format, crypto, MVCC, compression and JDoc

**Status:** **slice 0 spec — 2026-12-29, with the slice 6b JDoc codec implementation notes in §12.7.** Normative for `jawnql-core`, `jawnql-page`,
`jawnql-codec`, `jawnql-crypto`, `jawnql-wal`, `jawnql-txn`, `jawnql-fts`, `jawnql-cold`
and the `jawnql-types`/`jawnql-codec` document value. Implementation lands in slices 1–8b
of `docs/jawnql.md` (decisions 1–3, 13–15, 19, 22).
**Read with:** `docs/jawnql.md` (decisions and roadmap), `docs/jawnql-scorecard.md`
(budgets and the SQLite baseline), `docs/house-key-roles-and-shamir.md` (house key,
doors and threshold recovery), `docs/AGENTS-facts.md` (row/sync fields).

## 1. Scope and conventions

This document fixes the version 1 file format so the storage core, the WAL/MVCC layer,
backups and the native `DOCUMENT` value can be built and tested independently. The SQL
subset, planner and compatibility shims are specified by the corpus and differential
oracle from `scripts/jawnql_sql_corpus.pl`/`scripts/jawnql_differential.pl`
(see §12 and §13).

Conventions:

- **Byte order** is little-endian (LE) for fixed integers. Byte arrays (UUIDS, keys,
  strings) are raw bytes.
- **Varint** means canonical unsigned LEB128 (7 bits per byte, high bit continues):
  a value uses the fewest bytes and a zero byte is never a leading continuation.
  Zigzag varint maps signed 64-bit integers: `n >= 0 ? 2n : -2n - 1`.
- **Strings** are UTF-8 without Unicode normalization; validity (well-formed UTF-8) is
  required on write and decode.
- **Page numbers** are 64-bit unsigned physical offsets in units of `page_size`; page 0
  and page 1 are the two superblock slots, data pages start at 2.
- **LSN** is a 64-bit monotonically increasing log sequence number. **commit_seq** is a
  64-bit total commit order. **HLC** is `(wall_ms << 16) | logical` (48-bit wall clock
  milliseconds plus 16-bit logical counter, per decision 6).
- **AEAD** is AES-256-GCM by default (cipher suite 1; 96-bit nonce, 128-bit tag);
  cipher suite 2 is ChaCha20-Poly1305 with the same key/nonce sizes for platforms
  without AES-NI. Cipher suite ids are recorded in the boot envelope (§3.1).
- **Codec id** names a compression algorithm (§5). Codec ids are never inferred from
  data; every compressed payload records the id that was used.
- **Names** (`page_type`, record types, codec names) are numbers on disk and listed in
  registries in this document; unknown ids are rejected, not guessed.
- **All arithmetic** on lengths, counts and offsets is range-checked before use;
  malformed pages, records and documents are errors (`FORMAT`, `CORRUPT`, `JDOC_*`), never
  panics or out-of-bounds reads.

## 2. File set

A database is a directory-less file set with a shared file identifier (`file_uuid`):

| File | Contents |
|---|---|
| `jawnos.db` (name chosen by the owner) | superblocks and encrypted pages; the database store |
| `<db>.jwal` | encrypted redo WAL segments; bounded and recycled after checkpoints |
| `<db>.snap-<snapshot_uuid>` | optional online snapshot/backup file (§10.4), fully encrypted |
| `<db>.tmp-*` | temporary build files; encrypted and removed on completion or recovery |

Whole-file copies, backups and snapshots are AEAD ciphertext; a byte scan of any of them
must not reveal row text, JSON keys/values or `sqlite_master` SQL (`zero-plaintext` test).
Temporary plaintext buffers exist only in memory and are zeroized best-effort after use.

## 3. Database file layout

### 3.1 Boot envelope and superblocks

Pages 0 and 1 are **superblock slots**. Each slot begins with a clear boot envelope
(118 bytes), followed by the encrypted superblock body and zero padding to `page_size`.
Clear metadata is limited to what is needed to identify the file and unwrap its key; it
carries no schema, row, catalog or key plaintext.

| Offset | Size | Field |
|---|---|---|
| 0 | 8 | magic `JAWNQLDB` |
| 8 | 2 | format version (u16 LE) = 1 |
| 10 | 1 | cipher suite id (1 = AES-256-GCM, 2 = ChaCha20-Poly1305) |
| 11 | 1 | KDF id (1 = HKDF-SHA256) |
| 12 | 4 | `page_size` (u32 LE, default 8192; 4096..65536, power of two) |
| 16 | 16 | `file_uuid` |
| 32 | 4 | `key_epoch` (u32 LE) of the K_house that wrapped the DEK |
| 36 | 8 | `superblock_generation` (u64 LE), monotonic 1, 2, 3, ... |
| 44 | 12 | wrapped-DEK nonce |
| 56 | 48 | wrapped DEK: 32-byte ciphertext + 16-byte tag |
| 104 | 12 | superblock nonce |
| 116 | 2 | superblock ciphertext length (u16 LE, includes the 16-byte tag) |
| 118 | 2 | reserved, zero |
| 120 | `stored_len` | encrypted superblock body (ciphertext + tag), then zero padding |

`page_size` is repeated in the encrypted superblock body; the two values must agree or
the file is rejected. Data page 0 and 1 offsets use the boot envelope's `page_size`.

Superblock body (canonical TLV: `tag u8, length varint, value`; fields in ascending tag
order, unknown tags are rejected in v1):

| Tag | Field | Encoding |
|---|---|---|
| 1 | `page_size` | u32 LE |
| 2 | `catalog_root_page` | u64 LE |
| 3 | `catalog_root_level` | u16 LE |
| 4 | `page_count` | u64 LE |
| 5 | `freelist_head_page` | u64 LE |
| 6 | `freelist_page_count` | u64 LE |
| 7 | `checkpoint_lsn` | u64 LE |
| 8 | `last_commit_seq` | u64 LE |
| 9 | `schema_version` | u32 LE |
| 10 | `feature_flags` | u64 LE |
| 11 | `codec_registry` | list of codec entries (§5.1) |
| 12 | `collection_policies` | list of collection policy entries (§5.2) |
| 13 | `change_feed_cursor` | u64 LE |
| 14 | `oldest_snapshot_seq` | u64 LE |
| 15 | `created_wall_ms` | u64 LE |

Writers alternate slots 0 and 1: each checkpoint writes the new generation to the slot
not holding the current valid generation, fsyncs it, then treats it as current. On open,
both slots are validated (magic, version, `page_size`, `file_uuid`, DEK unwrap and AEAD
tag, body decode); the valid slot with the highest `superblock_generation` wins. A torn
or corrupt newest slot falls back to the previous one; if neither validates, open fails
with `SUPERBLOCK_CORRUPT` and the `check` tool explains which slot failed and why.

Superblock AEAD: key is the file DEK; AAD is
`"jawnql-sb-v1" || file_uuid || superblock_generation(u64 LE) || slot(u8)`.

### 3.2 Page frame and page types

Every data page occupies exactly `page_size` bytes. A 16-byte clear frame header is
followed by ciphertext + tag and zero padding:

| Offset | Size | Field |
|---|---|---|
| 0 | 12 | page nonce |
| 12 | 1 | `page_type` (u8, §3.3) |
| 13 | 1 | frame flags: bit 0 `hot` hint (codec policy), others reserved 0 |
| 14 | 2 | `stored_len` (u16 LE): ciphertext length including the 16-byte tag; `0..page_size-16` |
| 16 | `stored_len` | ciphertext || tag; the remaining bytes are zero |

Page AEAD: key is the file DEK; AAD is

```
"jawnql-page-v1" || file_uuid(16) || page_number(u64 LE)
  || page_type(u8) || format_version(u16 LE)
```

Binding `file_uuid`, `page_number` and `page_type` makes a page copied to another file,
slot or page number fail authentication (page-swap test). Replay of an older valid page
at the same number is detected by the copy-on-write/checkpoint generation recorded in
the encrypted page header and the superblock's `checkpoint_lsn`/`page_count` invariants.

The decrypted page payload (after decompression, see §5) starts with an encrypted page
header (fixed 32 bytes):

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | page_type (must match the frame) |
| 1 | 1 | payload flags (bit 0: leaf; bit 1: has overflow links; others reserved) |
| 2 | 2 | cell count |
| 4 | 2 | cell content start (offset from payload start) |
| 6 | 2 | free-space end |
| 8 | 2 | fragmented free bytes |
| 10 | 2 | reserved |
| 12 | 4 | `collection_id` |
| 16 | 8 | `page_lsn` (u64 LE) |
| 24 | 8 | `page_generation` (u64 LE; the superblock generation that wrote it) |

Cell pointer array entries are u16 offsets from the payload start, sorted by key. Cell
layout depends on page type; index keys are prefix-compressed against the previous cell
(decision 15).

### 3.3 Page type registry

| Id | Type | Payload |
|---|---|---|
| 1 | `btree_internal` | separator keys and child page numbers |
| 2 | `btree_leaf` | row cells (rowid/uuid -> compact row) |
| 3 | `catalog` | catalog/DDL records (tables, columns, indexes, views, triggers, policies) |
| 4 | `overflow` | chunks of one off-page value (chain of pages) |
| 5 | `freelist_trunk` | runs of free page numbers |
| 6 | `freelist_leaf` | free page numbers |
| 7 | `doc_store` | JDoc overflow blobs referenced by `DB->'a.b'` documents (§12) |
| 8 | `fts_postings` | inverted-index postings / block-max |
| 9 | `vector_segment` | quantized vector segments and metadata |
| 10 | `cold_segment` | columnar cold segments (§8b, optional feature) |
| 11 | `change_feed` | durable per-change records and cursors |
| 12 | `meta` | small engine metadata and counters |

Unknown page types are `CORRUPT`. Page types 8–11 may be absent when their feature flag
is off; the page header still carries the registry id so a reader can diagnose a newer
file.

## 4. Record and row encoding

### 4.1 Compact row cells

Rows are stored in `btree_leaf` cells. A cell is:

1. `key_len` varint and key bytes: the primary key (`uuid` bytes when the table has a
   unique `uuid` column, otherwise an 8-byte rowid). `btree_leaf` and `btree_internal`
   store key bytes; index pages prefix-compress the key against the previous cell (the
   shared prefix length is a varint before the suffix).
2. `payload_len` varint and the row payload (or a 16-byte off-page pointer when the
   whole payload does not fit — large rows use overflow pages).

Row payload header:

- `column_count` varint;
- NULL bitmap of `ceil(column_count / 8)` bytes (bit 1 = NULL, no value follows);
- for each non-NULL column in schema order: `type_tag u8` + value (below), or an
  off-page pointer `type_tag 0x10` + `{page u64, offset u32, stored_len u32,
  original_len u32, codec u8, reserved}` (24 bytes).

Inline values of up to `overflow_threshold` bytes (default `page_size / 4`, 2048 bytes at
8 KiB) live in the cell; larger `TEXT`/`BLOB`/`DOCUMENT` values move to overflow pages
and are read lazily (decision 15). `inline_max` (default 64 bytes) is the builder's
target for small strings; values between `inline_max` and `overflow_threshold` may be
stored inline when the page has room, never split mid-value.

Value type tags for rows and index keys:

| Tag | Type | Encoding |
|---|---|---|
| 0x00 | NULL | no payload |
| 0x01 | false | no payload |
| 0x02 | true | no payload |
| 0x03 | integer | zigzag varint (64-bit) |
| 0x04 | real | IEEE-754 binary64 LE; NaN/Inf rejected, `-0.0` normalized to `+0.0` |
| 0x05 | decimal | scale u8, sign u8, ULEB128 magnitude (§12.4) |
| 0x06 | text | varint length + UTF-8 bytes |
| 0x07 | blob | varint length + bytes |
| 0x08 | uuid | 16 raw bytes |
| 0x09 | time | zigzag varint epoch milliseconds UTC |
| 0x0A | document | JDoc bytes (§12), inline or `0x10` pointer |
| 0x10 | off-page pointer | 24-byte pointer to an overflow chain |

Index keys use the same tags so a typed key compares without re-parsing text; SQLite
affinity and expression-index semantics are resolved by the query layer and recorded in
the differential corpus, not in the storage encoding.

### 4.2 Overflow chains

A value larger than `overflow_threshold` is compressed as a whole when the codec policy
says so (§5), then split into chunks of at most `page_size - 64` bytes. The first page
records `total_original_len`, `total_stored_len`, `codec_id`, `chunk_count` and the
`next_page` number; each subsequent page records the next page number and its chunk.
The chain is written during the same transaction and its pages are freed on delete or
rewrite. A reader follows the chain lazily and verifies each page's AEAD AAD and the
reassembled length; a broken or short chain is `CORRUPT`.

## 5. Compression and codec registry

Compression happens **before** encryption (decision 1/14). The encrypted page/value
header records `codec_id`, `original_len`, `stored_len` and a `threshold_permille`
policy id, so a collection can change policy without rewriting unchanged pages.

### 5.1 Codec registry

The superblock carries the registry; built-in ids are:

| Id | Name | Level | Notes |
|---|---|---|---|
| 0 | `none` | 0 | raw bytes |
| 1 | `lz4` | 0 | fast block codec for hot/warm pages and WAL batches |
| 2 | `zstd` | 1–22 | stored level; hot/warm level 1–2, cold/overflow/backup levels 3–19 |
| 3 | `reserved` | — | not valid in v1 |

A registry entry is `{id u8, name text, level i8, min_savings_permille u16,
min_bytes u32, scope bitmask}`. Unknown codec ids are `FORMAT_UNSUPPORTED`. Implementing a
new codec means a new id and a registry row, never reusing an id with different bytes.

### 5.2 Compression policy

The invariant from decision 14 is enforced at encode time:

- **Threshold.** Compress a page, value, WAL record or backup block only when
  `compressed_len <= original_len * (1000 - 125) / 1000`, i.e. it saves **at least 12.5%**,
  and the result plus its header is smaller than the original. Otherwise write raw with
  codec 0. The threshold is recorded in the registry (`min_savings_permille = 125`) and
  tested.
- **Incompressible detection.** For a payload type not yet classified, a fast
  `lz4` probe (or a sample of the first block) runs first; if the sample misses the
  threshold, the payload is stored raw and the collection/payload class remembers
  `incompressible` so later blocks skip the probe (bounded re-probing after a policy
  change). Already-compressed media (declared media types, image/audio/video/archive
  magic or a collection `never` policy) is never compressed.
- **Never blanket.** Every collection starts at `none`; enabling `lz4`/`zstd` for a
  collection requires the measured ratio and CPU/battery numbers from
  `scripts/jawnql_scorecard.pl` (decision 14/19). The scorecard is the gate; the codec
  policy table in the superblock is the switch.
- **Tiny/hot data.** Payloads smaller than `min_bytes` (default 256 bytes for pages, 64
  bytes for values) and pages flagged `hot` stay uncompressed or use `lz4` only when
  measured to pay. High zstd levels never run on the interactive write path.
- **No recompression churn.** A page whose bytes did not change is not recompressed or
  rewritten; policy changes apply on the next write/compaction or an explicit maintenance
  job when idle/on mains power (decision 17).

### 5.3 Per-collection policy record

`collection_policies` entries are
`{collection_id u32, codec_id u8, level i8, threshold_permille u16, hot_codec u8,
cold_codec u8, compress_media u8 (0 never, 1 measured), min_bytes u32}`. The default
entry for every collection is `{codec_id: 0, level: 0, threshold_permille: 125,
compress_media: 0, min_bytes: 64}` until a scorecard measurement licenses a change.

### 5.4 Working table (from `docs/jawnql.md`)

| Data | Policy |
|---|---|
| Hot B-tree pages | `none` or `lz4` by measurement; >= 12.5% savings required |
| Warm/cold pages | `zstd` level 1–2 |
| Overflow `LONGTEXT`/`BLOB` | `zstd` 1–3; incompressible media raw |
| Redo WAL | `lz4`/`zstd` level 1 on batch records; bounded, idle checkpoint |
| Backups/snapshots | higher `zstd` level + content-defined chunk dedupe (slice 8) |
| Cold append-only tables | optional compressed columnar segments + zone maps (slice 8b) |
| Vector indexes | scalar/int8 quantization + SIMD rerank (slice 5) |
| FTS postings | delta-varint/block-max compressed postings (slice 5) |

### 5.5 Measured baseline (slice 0)

First measured policy baseline from copies of the real databases on 2026-12-29
(`scripts/jawnql_bench.pl --compress-profile`, zstd CLI 1.5.7 levels 1 and 3, up to 32
SQLite pages per collection via `dbstat`, up to 60 values of 256+ bytes per overflow
column; stored in `t/fixtures/jawnql-compression-policy.json`, full tables in
`docs/jawnql-scorecard.md`). Every collection still starts at codec `none` (decision 14);
this data is the evidence for enabling a codec per collection in slice 1+.

- **House DB (`database/jawnos.db`):** the 96-page database sample compresses to 0.374
  (zstd 1) / 0.369 (zstd 3), about 63% saved. 12/12 top collections measured meet the
  >= 12.5% threshold: hot/warm (`appointments` 0.349, `settings` 0.517, `cache` 0.363,
  `sqlite_autoindex_appointments_1` 0.688) recommend `zstd:1`; cold (`mcp_calls` 0.195,
  `where_calls` 0.150, `window_events` 0.144, `continent` 0.318, `warehouse` 0.339,
  `agent_step` 0.313, `sqlite_autoindex_continent_1` 0.553, `idx2_continent` 0.364)
  recommend `zstd:3`. 8/8 sampled overflow columns (`appointments.data` 0.265,
  `notes`/`start_notes`/`end_notes` about 0.75, `file` 0.246, `measures` 0.230,
  `options` 0.152, `cache.data` 0.470) meet the threshold and stay `zstd:1` (level 3 is
  not better on these blocks).
- **Code index (`run/code_index.db`):** database sample 0.651 (zstd 1) / 0.634 (zstd 3);
  `chunk` 0.761 -> `zstd:1`; index collections 0.150-0.385 -> `zstd:1`. FTS5 shadow
  collections (0.210-0.396) are excluded from page compression and handled by the
  postings codec in slice 5. **`chunk.vector` compresses only to 0.925 (7.5% savings),
  below the 12.5% threshold -> `none`**; vectors are quantized in slice 5 instead of
  compressed blindly.
- **Memory index (`run/memory_index.db`):** database sample 0.527 / 0.513; `chunk` 0.746
  -> `zstd:1`; `chunk.vector` 0.925 -> `none` as in the code index.
- **lz4 is not installed on the measuring host** and is unmeasured; hot/warm pages
  therefore recommend `zstd:1` until lz4 is built and measured. The probe records
  compression `ms` and `mb_per_s` in the scorecard JSON; enabling a codec for a
  collection still requires the speed/power/storage scorecard row (decision 14/19).

### 5.6 Encoded frame header and implementation (slice 1)

`jawnql-codec` stores a compressed or raw payload with a 12-byte self-describing
header followed by the stored bytes:

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | `codec_id` (0 none, 1 lz4, 2 zstd) |
| 1 | 1 | `level` (i8; zstd 0 means default 1 hot/warm / 3 cold, else 1–22; lz4/none 0) |
| 2 | 2 | `threshold_permille` (u16 LE; 125 for 12.5%) |
| 4 | 4 | `original_len` (u32 LE) |
| 8 | 4 | `stored_len` (u32 LE; must equal the payload bytes) |
| 12 | `stored_len` | stored payload bytes (compressed when `codec_id != 0`) |

The registry is `jawnql_codec::CodecRegistry::builtin()` (none, lz4, zstd level 1);
`meets_threshold` is exact integer arithmetic
(`compressed_len * 1000 <= original_len * (1000 - permille)`) and requires the
payload to shrink. `choose_compression` applies the policy, the minimum block
size, media/FTS rules and the incompressible tracker: an unknown
(collection, class) is probed with LZ4 level 0, a missed threshold marks the class
`Incompressible` (so later blocks skip compression until `reset`/policy change),
and a block that misses the threshold at the policy codec is stored raw and marks
the class incompressible. FTS postings and media without `compress_media` stay
raw here; `lz4_flex` and `zstd` (bundled libzstd) are the codec dependencies.

## 6. Keys, DEK and K_house

Key hierarchy (decision 1; key phases and threshold recovery are the separate decision in
`docs/house-key-roles-and-shamir.md`):

```
house key (house-key root, 32 bytes)
  -> K_house = HKDF-SHA256(IKM = house key, salt = "jawnql-kdf-salt-v1",
                            info = "jawnql K_house v1", L = 32)
       key_epoch 0, 1, 2, ... (monotonic, incremented on rotation)
       -> per-file random DEK (32 bytes) wrapped by K_house
            -> page, superblock, WAL record, overflow, backup AEAD
```

- **DEK.** Each database file and each WAL file has an independent random 256-bit DEK
  (CSPRNG) generated at creation. It is stored only as `wrapped_dek` in the boot envelope:
  `AEAD_encrypt(K_house, wrap_nonce, DEK, AAD_wrap)` where

  ```
  AAD_wrap = "jawnql-dek-v1" || file_uuid(16) || key_epoch(u32 LE)
  ```

  A wrapped DEK moved to another file or epoch fails authentication. Once unwrapped, the
  DEK lives in memory in the key holder and is never written in the clear.
- **K_house rotation (online, cheap).** Increment `key_epoch`, derive the new K_house,
  unwrap each file's DEK with the old epoch, rewrap under the new epoch with a fresh
  nonce and AAD, and write a new superblock generation. No page is rewritten.
- **DEK rotation (offline, re-encrypt).** Generate a new DEK (and a new `file_uuid` for
  the replacement file), read pages with the old DEK, re-encrypt and write a new file
  generation with a new `key_epoch`; verify page count/AEAD/integrity, fsync, swap
  atomically, then destroy the old file. Rotation is an offline/maintenance job, never
  blocking interactive writes (decision 17).
- **Device and member wrapping.** A leaf/phone may wrap its file DEK under a device key
  (`house_key_wrap`, `Domain/Tunnel.pm`, alg 3 X25519 + ML-KEM-768 hybrid for a device that
  registered both halves) with the house path as recovery; Shamir
  threshold shares (`Domain/House2.pm`) protect cold archives. Those envelopes are
  scoped to slices 6/8 and reuse `AAD_wrap` with a domain label for the wrapper type.
  Peer request pins in `remote_machines` (`database/schema.sql`) carry `pubkey_kind` and
  `pubkey_ml_dsa` beside `pubkey`, so the hybrid Ed25519 + ML-DSA-65 peer key is explicit
  and dated (`docs/crypto-profile.md`).

### 6.1 Implementation notes (crate `jawnql-crypto`, slice 1)

`jawnql-crypto` implements suites 1 and 2 with RustCrypto `aes-gcm` and
`chacha20poly1305` (`seal`/`open` return ciphertext || 16-byte tag; empty plaintext
is valid; short ciphertexts and any authentication/AAD failure return
`CryptoError::AadMismatch`/`ShortCiphertext`, never a cache miss). `KHouse::derive`
computes the HKDF-SHA256 expansion above with `hkdf` + `sha2`; `FileDek::generate`,
`FileUuid::random`, `random_nonce` and `seal_random` draw from `getrandom` (OS RNG).
`wrap_dek`/`unwrap_dek` use a fresh random 12-byte nonce with the wrapped-DEK AAD and
encode the 60-byte value as `nonce(12) || ciphertext(32) || tag(16)`
(`WrappedDek::to_bytes`/`from_bytes`); `rewrap_dek` performs the K_house rotation
with a new nonce and epoch without changing the DEK. `page_aad`, `superblock_aad`,
`dek_wrap_aad`, `wal_record_aad` and `backup_aad` build exactly the byte layouts in
§7 (verified byte-for-byte in the crate tests, including a known HKDF vector). Raw
keys zeroize on drop and their `Debug` output is redacted. The crate has no file I/O
or nonce table; callers own nonce uniqueness and storage.


## 7. AEAD and AAD map

| Object | Key | Nonce | AAD |
|---|---|---|---|
| Page frame | file DEK | random 96-bit, in frame | `"jawnql-page-v1" || file_uuid || page_number(u64 LE) || page_type(u8) || format_version(u16 LE)` |
| Superblock | file DEK | random 96-bit, in boot envelope | `"jawnql-sb-v1" || file_uuid || generation(u64 LE) || slot(u8)` |
| Wrapped DEK | K_house(epoch) | random 96-bit, in boot envelope | `"jawnql-dek-v1" || file_uuid || key_epoch(u32 LE)` |
| WAL record | WAL file DEK | derived `wal_lsn` or random stored in frame | `"jawnql-wal-v1" || wal_uuid || lsn(u64 LE) || record_type(u8)` |
| Backup/manifest | file DEK or backup key | random per block/record | domain-separated with `backup_uuid` and block index |

Nonces are never reused under the same key: page and superblock nonces come from the
CSPRNG and every write uses a fresh one; WAL nonces come from the monotonic LSN (or a
fresh random value stored in the frame) and a WAL segment always has a fresh WAL file
DEK/`wal_uuid`. Re-keying replaces the DEK, so pre- and post-rekey domains are separate.

## 8. Redo WAL

### 8.1 File and records

`<db>.jwal` has a boot envelope of its own (`magic JAWNQLWL`, version 1, cipher suite,
KDF, `wal_uuid`, `key_epoch`, wrapped DEK) followed by variable-length record frames:

| Offset | Size | Field |
|---|---|---|
| 0 | 12 | record nonce |
| 12 | 1 | `record_type` |
| 13 | 1 | flags (bit 0: compressed) |
| 14 | 2 | `stored_len` (u16 LE, includes tag) |
| 16 | 8 | `lsn` (u64 LE) |
| 24 | `stored_len` | ciphertext || tag |

Record AEAD AAD is `"jawnql-wal-v1" || wal_uuid || lsn(u64 LE) || record_type(u8)`.
The decrypted payload is canonical TLV: `txn_id u64`, `flags`, and a type-specific body.
Record types:

| Id | Type | Body |
|---|---|---|
| 1 | `begin` | `txn_id`, `snapshot_seq`, isolation flags |
| 2 | `page_image` | `page_number`, full new page payload (before-compression bytes or compressed per codec policy) |
| 3 | `page_delta` | `page_number`, cell inserts/updates/deletes (physiological redo) |
| 4 | `commit` | `txn_id`, `commit_seq`, `hlc`, commit markers |
| 5 | `abort` | `txn_id` |
| 6 | `checkpoint_marker` | `checkpoint_lsn`, `oldest_snapshot_seq` |
| 7 | `alloc` | page allocation/free runs |
| 8 | `ddl` | catalog change records |
| 9 | `change_feed` | `{collection, uuid, revision, hlc, op}` for replication |

`page_image` is used by the first commits/checkpoints or when a delta is larger than the
image; `page_delta` is the normal write path; both apply only when the target page's
`page_lsn` is older than the record LSN (idempotent replay).

### 8.2 Group commit and durability

- A transaction's changes are buffered privately until commit. Commit appends its
  records and a `commit` record with `commit_seq`; durability is reached when the batch
  containing that `commit` record is written and `fdatasync`ed once.
- The writer sequencer batches concurrent commits: all commits ready before the batch
  cut share **one** contiguous write and **one** `fdatasync` (adaptive batch size so a
  busy burst amortizes and an idle machine does not wait). Commit order is total for
  overlapping data (`commit_seq`); unrelated writes may share a batch (decisions 9/17).
- The WAL is bounded. A checkpoint (idle, size threshold, or explicit call) flushes dirty
  pages, writes the new superblock generation with `checkpoint_lsn`, fsyncs, and only then
  recycles WAL segments. Checkpointing runs off the interactive path.
- Power/durability budget: one `fdatasync` per commit batch; no busy poll loops; WAL
  fsync count and wakeups are exposed by `jawnql status` (slice 6).

### 8.3 Recovery

On open after a crash:

1. Validate the two superblocks, pick the newest valid generation; recover its
   `checkpoint_lsn`, `page_count` and catalog root.
2. Scan WAL frames from `checkpoint_lsn + 1` in LSN order. A frame whose AEAD tag or
   bounds fail ends the valid prefix (truncation); frames after it are ignored and the
   tail is truncated/recycled.
3. Apply frames of transactions with a `commit` record in the valid prefix, in
   `commit_seq` order: page images/deltas only where `record_lsn > target.page_lsn`.
   Transactions without `commit` are discarded (`abort`/torn).
4. Set the recovered `last_commit_seq`; leave a `checkpoint_marker` to trigger the next
   idle checkpoint. Never apply a record twice (idempotent LSN guard).

Crash-injection points (kill before/during/after WAL write, mid-fsync, mid-checkpoint,
mid-superblock write, torn slot) must all recover to the last durable commit with no
torn row or dangling page; the tests live in the storage-core slice.

## 9. MVCC, transactions and conflicts

- **Snapshots.** Every transaction gets `snapshot_seq` (the last committed sequence at
  start). A read returns the newest row version with `commit_seq <= snapshot_seq` that
  is not a tombstone at that snapshot. Snapshots are cheap integers; VACUUM/compaction
  keeps versions and tombstones until `oldest_snapshot_seq`.
- **Row identity and revision.** Each row carries `uuid` (logical key) or rowid plus
  `revision` (u64, bumped on every change), `hlc` (decision 6) and a tombstone flag.
  Existing `server_time`/`ost` columns stay readable for LWW compatibility with
  `docs/AGENTS-facts.md`; conflict records may be surfaced for review (slice 7).
- **Write conflicts.** At commit, a transaction validates its read set (row keys and
  index keys it read or constrained). If a concurrent transaction committed a change to
  the same row or index key after `snapshot_seq`, the commit is refused with
  `CONFLICT_RETRY`; the client retry API reruns the transaction body. Unique index
  violations are reported as `CONSTRAINT_UNIQUE` (not a retry).
- **Serializable option.** Critical operations pass `isolation = serializable`; the
  validator also guards predicate/index-range reads (gap/next-key markers) so a
  concurrent insert in a read range causes retry. Repeated retry exhaustion is reported,
  never silently dropped.
- **Total order.** Overlapping data commits in a total `commit_seq` order; unrelated
  transactions may share one group-commit `fdatasync` without losing order.
- **Rows/indexes.** Writes are copy-on-write page updates; a commit publishes the new
  page images/deltas in the WAL and the checkpointer installs new page versions. No
  process holds the database file directly once `jawnqld` owns it (slice 6); the
  embedded mode uses the same MVCC/WAL code for tests and single-process tools.

## 10. Recovery, integrity, backup and maintenance

### 10.1 Checkpoint and compaction

Checkpoints flush dirty pages (COW), fsync them, write the new superblock slot with a
higher generation and `checkpoint_lsn`, fsync, and recycle WAL pages/segments. Compaction
(the idle/maintenance job) rewrites fragmented pages, reclaims overflow/free pages and
applies current per-collection codec policies; it runs when idle, on mains power or
charging on leaves (decision 17), and never blocks interactive writes.

### 10.2 `check` / `verify` / `repair`

- `check` reads every live page (walking the catalog, b-trees, overflow and free list),
  verifies AEAD tags with the page AAD, page generation/LSN invariants, key ordering and
  cell bounds, codec lengths and overflow chain lengths, and reports counts and first
  failing page/collection with a stable error code. `--quick` checks superblocks/catalog
  and samples pages; `check --json` is the doctor input.
- `repair` never rewrites silently: it requires an explicit backup/snapshot and reports
  every action; unrecoverable pages are reported, not zeroed.

### 10.3 Integrity errors

Error codes are stable: `FORMAT`, `FORMAT_UNSUPPORTED`, `SUPERBLOCK_CORRUPT`,
`PAGE_CORRUPT`, `PAGE_AAD_MISMATCH`, `PAGE_SWAP`, `WAL_CORRUPT`, `OVERFLOW_BROKEN`,
`KEY_WRONG`, `KEY_EPOCH_STALE`, `CONSTRAINT_UNIQUE`, `CONFLICT_RETRY`,
`JDOC_MALFORMED`, `JDOC_LIMIT`, `LIMIT_*`. An AEAD failure is never treated as a cache
miss.

### 10.4 Backup, snapshot, restore

- **Online snapshot/backup.** Start from a consistent snapshot LSN (or a checkpoint):
  copy the superblock and live pages to a new encrypted backup file (`backup_uuid`,
  own DEK wrapped under K_house or the device key). Copying uses the MVCC snapshot so
  writers continue; a snapshot must contain exactly the catalog/page set of its
  `snapshot_seq`.
- **Compression/dedupe.** Backups use the higher `zstd` level allowed by the policy and,
  in slice 8, encrypted content-defined chunks with keyed IDs and dedupe; the manifest
  records per-table row counts and content hashes.
- **Restore.** Write the backup pages/superblock into a fresh file with a new superblock
  generation, run `check`, verify per-table counts/hashes against the manifest, then
  swap atomically. A backup is never restored across machines in place (identity repair
  follows `docs/AGENTS-records.md`); restore onto the same machine or import into a new
  file.
- **Rekey.** K_house rotation rewraps DEKs (§6); DEK rotation rebuilds the file offline
  and verifies before exchanging it.

## 11. Compatibility boundary (summary)

The storage format does not know SQL. The query layer maps SQLite-dialect behavior
(dynamic values/affinity, `CAST`, `LIKE`/`GLOB`/`REGEXP`, NULL ordering, `date`/`strftime`
with the house timezone, JSON1, partial/expression indexes, `sqlite_master`/`pragma_*`
shims) onto typed values, indexes and the shared query IR (decisions 4, 15, 18, 22, 23).
The differential corpus (`t/fixtures/jawnql-sql-corpus.json`,
`t/fixtures/jawnql-differential.json`, `t/fixtures/jawnql-dialect.sql`, owned by the
slice 0 corpus work) and `scripts/jawnql_differential.pl` are the source of truth for
dialect parity; `scripts/jawnql_scorecard.pl` consumes the corpus/differential summary
for the correctness row, and `--differential-cmd CMD` runs the oracle against a jawnql
adapter and folds its `{total, passed, failed}` report into a `differential_oracle`
gate.

## 12. JDoc document type encoding (decision 22)

`DOCUMENT` is a first-class value whose canonical on-disk bytes are **JDoc v1**. JSON is
the text edge format; a JSON text inserted into a `DOCUMENT` column or a Perl hash/array
is canonicalized to JDoc on write, and JSON text is produced on demand for legacy
callers. **Sereal is never the storage format** (Perl-specific semantics/versions,
whole-value decode, no partial path/index); CBOR/MessagePack are wire/import formats;
JSONB/BSON are reference points only.

### 12.1 Header (36 bytes)

| Offset | Size | Field |
|---|---|---|
| 0 | 2 | magic `JD` (`0x4A 0x44`) |
| 2 | 1 | version = 1 |
| 3 | 1 | flags: bit 0 `canonical` (1), bit 1 `has_overflow` (1 when overflow table is non-empty) |
| 4 | 4 | `total_len` (u32 LE): whole document bytes |
| 8 | 4 | `root_offset` (u32 LE): offset of the root value record; v1 writes 36 |
| 12 | 4 | `key_count` (u32 LE) |
| 16 | 4 | `keys_offset` (u32 LE), 0 when `key_count = 0` |
| 20 | 4 | `overflow_count` (u32 LE) |
| 24 | 4 | `overflow_offset` (u32 LE), 0 when `overflow_count = 0` |
| 28 | 8 | `key_dict_id` (u64 LE): per-page/collection key-dictionary id, 0 = document-local only |

Layout order: header (36) → root value record → key table (when `key_count > 0`) →
overflow table (when `overflow_count > 0`). `keys_offset` is
`36 + root_record_length`; `overflow_offset` is `keys_offset + key_table_length` (or
`36 + root_record_length` when there is no key table). The root record ends where the key
table (or overflow table / `total_len`) begins; `total_len` must match the file bytes.

**Key table** at `keys_offset`:

```
u32 count
u32 offsets[count]     ; relative to keys_offset, strictly ascending
entries: [u16 byte_len][utf8 key bytes]...
```

Keys are unique and sorted in ascending raw **UTF-8 byte order** (no Unicode
normalization is applied; callers normalize if their semantics require it). Entry
offsets point at `[u16 len][bytes]`; the first entry starts after `4 + 4*count`. Keys
longer than 65535 bytes are rejected (`JDOC_LIMIT`).

**Overflow table** at `overflow_offset`: `overflow_count` fixed 24-byte entries:

| Offset | Size | Field |
|---|---|---|
| 0 | 8 | `page` (u64 LE) in the `doc_store`/overflow page space |
| 8 | 4 | `offset` in the page |
| 12 | 4 | `stored_len` (compressed/encrypted payload bytes) |
| 16 | 4 | `original_len` |
| 20 | 1 | `codec_id` |
| 21 | 1 | reserved 0 |
| 22 | 2 | reserved 0 |

Large strings/blobs live in off-page `doc_store`/overflow pages and are referenced by
index into this table, so a document value stays small and a path read fetches overflow
only when that path is requested. The page-level codec threshold (§5) still applies to
the stored bytes.

### 12.2 Value records and tags

Every value is a record starting with a tag byte. Container offsets are relative to the
start of that record; a record's length is implied by its content/entry table and the
parent's offsets (or `total_len` at the root).

| Tag | Kind | Payload |
|---|---|---|
| `0x00` | null | none |
| `0x01` | false | none |
| `0x02` | true | none |
| `0x03` | int64 | zigzag varint |
| `0x04` | float64 | 8 bytes IEEE-754 LE; NaN/Inf rejected; `-0.0` -> `+0.0` |
| `0x05` | decimal | `scale u8`, `sign u8` (0 pos, 1 neg), ULEB128 magnitude; canonical: zero = `scale 0, sign 0, magnitude 0`; trailing decimal zeros stripped by lowering scale with the same magnitude |
| `0x06` | string (inline) | varint `byte_len` + UTF-8 bytes |
| `0x07` | bytes (inline) | varint `byte_len` + raw bytes |
| `0x08` | uuid | 16 raw bytes |
| `0x09` | time | zigzag varint epoch milliseconds UTC |
| `0x0A` | array | `u32 count`, `u32 entries_offset` (= 9), entry table `u32 offsets[count]` (each relative to array record start), then value records in order |
| `0x0B` | object | `u32 count`, `u32 entries_offset` (= 9), entry table of `count` × `{u32 key_index, u32 value_offset}` (8 bytes each; `key_index` into the key table, sorted ascending by key bytes), then value records |
| `0x86` | off-page string | `u32 overflow_index` into the overflow table |
| `0x87` | off-page bytes | `u32 overflow_index` |

Array order is preserved. Object keys are unique and emitted in ascending key-table order
(which is UTF-8 byte order), so the canonical byte encoding of a value is unique. An
object or array record starts with a 9-byte header (tag + count + entries_offset), then
the entry table, then the values; value offsets include the whole record prefix. Unknown
tags are `JDOC_MALFORMED` in v1.

### 12.3 Canonicalization rules

- Integers use canonical minimal zigzag varints and stay integers; a JSON `1.0` is a
  float64 (`0x04`) while `1` is an integer (`0x03`).
- Floats reject NaN/Infinity and normalize negative zero to positive zero.
- Strings/bytes are exact UTF-8/byte sequences; strings are validated UTF-8; no
  normalization, escaping or whitespace exists in binary JDoc.
- Object keys are sorted by raw UTF-8 bytes, duplicate keys are rejected at encode/decode
  time, empty strings are allowed as keys.
- Decimals are normalized as in §12.2; integers used as decimals should stay integers
  unless the schema/caller chose decimal.
- The canonical document hash is SHA-256 over the full canonical JDoc bytes (an optional
  keyed variant may use HMAC-SHA256 with a collection key for index privacy; the format
  is unchanged). Canonical bytes make equality, dedupe and hashing byte-stable across
  peers.

### 12.4 Limits and safety

Decode enforces configurable bounds with stable errors (`JDOC_LIMIT`): maximum document
bytes (default 64 MiB), nesting depth (64), keys per object (100000), inline string/bytes
length (65535 bytes; larger must be off-page), array count and total entries, overflow
index bounds and page/offset/length bounds against the document's referenced store.
Decoders never trust offsets/counts before checking they lie inside the document and
never allocate based on an unchecked length. Malformed/oversized documents are fuzzed;
a path read decodes only the nodes along the path and never materializes unrelated
values.

### 12.5 Simple document interface and path indexes

- `DOCUMENT` columns accept Perl hashes/arrays or JSON text transparently; existing JSON
  columns can be converted or read as before. Callers read `doc->'field'`,
  `doc->'items'[0]`, `doc_get(doc,'a.b')`, test existence, list keys, iterate arrays
  (`array_each`/`json_each`), and update a path; no MariaDB-style
  `COLUMN_CREATE`/`COLUMN_GET`/`COLUMN_JSON` or manual column-ID registry is required.
- Path indexes (`doc->'field'`, `doc_get(doc,'a.b')`) are ordinary typed B-tree entries:
  single, compound, unique, partial and array multi-key (one entry per element for
  `json_each`-style queries), stored as typed keys (§4.1). The planner rewrites
  `json_extract`/path filters, ordering and grouping onto matching path indexes; a path
  update rewrites the document (COW) and maintains its path indexes in the same
  transaction.
- JSON1 functions (`json_valid`, `json_extract`, `json_type`, `json_array_length`,
  `json_each`, `json_tree`, `json_object`, `json_array`, `json_quote`,
  `json_group_array`, `json_group_object`, `json_set`/`json_insert`/`json_replace`/
  `json_remove`/`json_patch`, `->`, `->>`) operate over both legacy JSON text and native
  `DOCUMENT` values. `json_each` streams elements through the decoded document cache.
  The adapter returns JSON text to legacy callers until a caller requests the native
  value/hash; views over `measures`/`appointments` continue to work.
- Existing JSON columns (`appointments.data`, `options`, `measures`, `duties`,
  `formulas`, `taxes`, `steps_*` views) migrate in the document-type slice (6b); typed
  schema normalization happens first (decision 15).

### 12.6 Test vectors (JDoc v1)

Hex is lowercase big-endian byte order as written to disk (fixed integers are LE as
marked in §12.1). These vectors are asserted by `t/jawnql-format.t` and shared with the
Rust `jawnql-types` tests later.

| Value (JSON text) | Len | Canonical JDoc v1 hex |
|---|---|---|
| `null` | 37 | `4a440101250000002400000000000000000000000000000000000000000000000000000000` |
| `{"a":1}` | 66 | `4a44010142000000240000000100000037000000000000000000000000000000000000000b0100000009000000000000001100000003020100000008000000010061` |
| `[1,true,"x"]` | 63 | `4a4401013f000000240000000000000000000000000000000000000000000000000000000a0300000009000000150000001700000018000000030202060178` |
| `{"a":[1,2],"b":null}` | 101 | `4a44010165000000240000000200000053000000000000000000000000000000000000000b02000000090000000000000019000000010000002e0000000a020000000900000011000000130000000302030400020000000c0000000f000000010061010062` |

Worked first vector: header magic `4a44`, version `01`, flags `01`; `total_len = 0x25 =
37`, `root_offset = 0x24 = 36`, all counts 0; root `00` (null). In `{"a":1}` the root is an
object (`0b`) with one key (key table entry `61` = `a`), entry `(key_index 0, value
offset 0x11)` and value `03 02` (int zigzag 1 = 2).

## 12.7 JDoc codec implementation (slice 6b)

The canonical JDoc v1 value and codec are implemented in `engine/crates/jawnql-types`
(the value vocabulary and simple path interface) and `engine/crates/jawnql-codec::jdoc`
(the binary encoding, partial path reads, limits and canonical hash). Both are
std-only apart from the codec's `sha2` dependency for the canonical hash; no storage,
crypto, page or query crate is linked.

- **Value model (`jawnql_types::Value`).** The in-memory value covers every JDoc tag:
  `Null`, `Bool`, `Int(i64)`, `Float(f64)`, `Text(String)`, `Bytes(Vec<u8>)`,
  `Array(Vec<Value>)`, `Object(Vec<(String, Value)>)` (sorted by raw UTF-8 key bytes),
  `Decimal(Decimal)`, `Uuid([u8; 16])` and `Time(i64)`. `Decimal::canonical`/`new` apply
  the §12.2 canonical rule (zero is scale 0/positive/magnitude 0; trailing decimal
  zeros lower the scale).
- **Simple path interface (`jawnql-types`).** `parse_path` accepts `$`, `$.a.b`, `a.b`,
  `$.items[0]`, `$["a.b"]` and `$.'a.b'` (quoted keys with JSON-style escapes) and
  returns `PathSegment::Key`/`PathSegment::Index` steps. On any `Value`,
  `doc_get(path)`/`resolve_path` extract a value, `doc_exists(path)` tests presence (a
  present null exists), `doc_keys()`/`doc_keys_at(path)` list an object's keys in
  canonical order, `doc_array_each()`/`doc_array_each_at(path)` iterate an array, and
  `doc_set(path, value)` updates or inserts a path (creating missing intermediate
  objects/arrays, promoting a null intermediate, appending only at `len` and returning
  `PathError::NotContainer`/`IndexOutOfRange` otherwise). This is the API `JawnOS::DB`
  maps `doc_get(doc,'a.b')`/`doc->'a.b'` and path updates to; no MariaDB
  `COLUMN_CREATE`/`COLUMN_GET`/`COLUMN_JSON` or column-ID registry is involved.
- **Codec (`jawnql_codec::jdoc`).** `encode_document(value)` produces the canonical
  bytes of §12.1–§12.6 (exactly the four §12.6 vectors, asserted in the crate tests and
  `t/jawnql-jdoc.t`); `encode_document_with(value, &EncodeOptions, place_overflow)
  offers every string/bytes value to a callback that may return an `OverflowRef` logic
  entry (24-byte overflow table entry: page, offset, stored_len, original_len,
  codec_id), writing an `0x86`/`0x87` tag and an overflow-table entry instead of the
  bytes, and `EncodeOptions::key_dict_id` sets the header `key_dict_id` field. The
  document-local key table is the interned, sorted dictionary for the document; a
  shared per-page/collection key dictionary is referenced by a nonzero `key_dict_id`
  and remains a storage-layer optimization that does not change the document-local
  encoding.
- **Decode and partial path reads.** `Jdoc::open(bytes, &limits)` validates the header,
  key table (strictly ascending UTF-8 keys, contiguous entries, exact end) and overflow
  table, and rejects unknown magic/version/flags, a missing canonical bit, a
  `has_overflow` flag disagreeing with `overflow_count`, and `total_len`/`root_offset`
  mismatches. `Jdoc::to_value(resolver)` decodes the whole document (canonical layout
  checks: contiguous child records, canonical varints, canonical decimals, `-0.0` and
  NaN/Inf floats rejected, strict key order, unknown tags `JDOC_MALFORMED`) and
  `Jdoc::get_path(path, resolver)`/`get(segments, resolver)` walk only the offset/entry
  tables along the path, decoding only the requested subtree and never resolving
  unrelated off-page values. `OverflowResolver` (or a closure) resolves an off-page
  entry only when a read needs it.
- **Limits and errors.** `JdocLimits` defaults follow §12.4: 64 MiB document, depth 64,
  100000 keys per object, 1000000 key-table entries, 65535 inline string/bytes bytes
  (a configured `max_inline_len` is capped at 65535), 1000000 array elements, 1000000
  total entries and 1000000 overflow entries. Exceeding a limit returns `JDOC_LIMIT`;
  malformed bytes return `JDOC_MALFORMED`; decoders check every offset/count against the
  document length before use and never allocate from an unchecked length.
- **Canonical hash and JSON edge.** `Jdoc::canonical_hash()` and `canonical_hash(value)`
  are SHA-256 over the full canonical JDoc bytes. `to_json_text(value)` renders the
  legacy JSON text edge (decimals as JSON numbers, UUIDs as dashed hex strings, times
  as epoch-millisecond integers, bytes as lowercase hex strings).
- **JSON text edge (`from_json_text`).** `from_json_text`/`from_json_text_with`
  parse legacy JSON text into the canonical `Value` model: integers that fit `i64`
  stay `Int`, fractions/exponents (and integers beyond `i64`) become `Float`, JSON
  escapes including surrogate pairs decode, object keys canonicalize (sorted, duplicate
  keys last-wins), and NaN/Infinity literals, leading zeros, trailing data and
  unescaped control characters are `JDOC_MALFORMED`; `JdocLimits` depth/array/object/
  entry limits return `JDOC_LIMIT`.
- **Path-index keys (`jawnql_types` + `jawnql_codec::jdoc_ops`).**
  `Value::doc_index_value(path)` is the single key value (`Null` for a missing path),
  `doc_compound_key(paths)` builds a compound key in path order, `doc_multikey_values(path)`
  is `json_each` array extraction (elements for an array, the value itself for another
  present value, none for a missing path) and `doc_index_entries(paths, multi_key)`
  produces the index entries (single, compound, unique/partial metadata, and cartesian
  array multi-key expansion). `encode_index_key(values)` writes canonical typed key
  bytes with the §4.1 tags (`0x00` null, `0x01` false, `0x02` true, `0x03` int zigzag,
  `0x04` real LE, `0x05` decimal, `0x06` text, `0x07` blob, `0x08` uuid, `0x09` time,
  `0x0A` embedded JDoc for an array/object key), normalizing `-0.0` and decimals;
  `compare_values`/`compare_index_keys`/`index_keys_equal` give the canonical typed key
  order (null < bool < numeric < text < bytes < uuid < time < array < object; int/float
  compared exactly, `-0.0` equals `+0.0`) and equality.
- **JSON1 over documents (`jawnql_codec::jdoc_ops`).** `json_extract`/`json_extract_many`,
  `json_type`, `json_array_length`, `json_each` (`JsonEachRow`: `key`, `value`,
  `type_name`, `atom`, `fullkey`, `path`), `json_object`/`json_array`,
  `json_valid_text` and `json_type_name` reproduce SQLite JSON1 value semantics over a
  native `Value` (and legacy JSON text via `from_json_text`): JSON true/false are
  integers 1/0 in `value`/`atom` with `type` `true`/`false`, containers are their JSON
  text, JSON null is SQL NULL, missing paths are SQL NULL/`None` for
  `json_extract`/`json_type`/`json_array_length` and no `json_each` rows, and `fullkey`
  uses `.key` for simple identifier keys and `."quoted"` otherwise. `json_object`
  returns a canonical object (sorted keys, duplicate keys last-wins; SQLite's text
  function keeps duplicate keys, handled by the functions slice/differential).
  `t/fixtures/jawnql-jdoc-json1.json` holds the sqlite3 3.46.1-verified expectations
  asserted by the crate tests.
- **Path updates and removal (`Value::doc_set`/`Value::doc_remove`).** `doc_remove`
  drops an object key (canonical sorted order kept), removes an array element and
  shifts later elements down, returns the removed value or `None` for a missing path,
  and refuses to remove the root; the `jdoc_ops` test
  `doc_set_and_remove_roundtrip_preserves_canonical_hash_and_order` pins path set,
  nested key removal (the key drops out of the key table), array shift and restore
  back to identical bytes, canonical hash and key order, and the `jawnql-types` tests
  cover the same operations in memory.
- **Planner path indexes (`jawnql-planner::path_index`).** `PathIndexSpec` is the
  catalog metadata of a path-expression index over a DOCUMENT column: the ordered
  `paths` (single or compound), `multi_key` (array multi-key, `json_each` semantics),
  `unique`, and `partial: Option<PartialCondition>` (`Exists { column, path }` or
  `Eq { column, path, value }`), with `validate()`, `index_kind()` (`Unique`/`Partial`/
  `Expression`) and `to_index_def()` rendering it over the existing `IndexDef`;
  `entries(document)` extracts the typed key entries through
  `Value::doc_index_entries`. `extract_path_predicate` pulls `doc -> path <op> literal`
  comparisons (both operand orders, Eq/Lt/Le/Gt/Ge) out of a predicate and
  `conjuncts` splits AND; `match_path_index` chooses the best index whose partial
  condition is implied by the query predicates by longest equality prefix with an
  optional range bound on the next path, reporting the residual conjuncts;
  `lower_path_index` builds `Plan::PathIndexLookup` (`keys`, `lower`/`upper` bounds,
  inclusive flags, `multi_key`, `unique`) wrapped in a residual `Filter` (or `None`
  for a full scan fallback). `match_order_index` matches an all-ascending or
  all-descending ORDER BY path prefix (reverse scan) and `match_group_index` matches
  a GROUP BY path prefix onto non-multi-key, non-partial indexes. Crate tests cover
  metadata/validation, predicate extraction, single/compound/unique/partial/multi-key
  matching, residual filters, key entries and ORDER/GROUP matching; `t/jawnql-planner-path-index.t`
  pins the module. `slice3_index_coverage_acceptance` pins the 703 index-coverage
  list (composite/unique/partial/expression metadata, leading-prefix matching,
  equality/range/order/covering). The executor bridge is
  `jawnql-exec::path_scan`: `StoragePathLookup::from_match` maps a
  `PathIndexMatch` onto the persisted storage path index (`path_index_lookup`
  exact, `path_index_range` inclusive/exclusive bounds, `path_index_scan` whole
  index, pages deduped and `unique` capped), `scan_documents` reads the matched
  documents back and applies the residual predicate (`eval_residual`: three-
  valued path comparisons in both operand orders, AND/OR/NOT, IS NULL / IS NOT
  NULL; other expressions refused), and `scan_match` is the one-call
  `match_path_index` -> documents path; composite multi-key persisted lookups
  are refused explicitly rather than scanned.
- **JSON1 SQL dispatch (`jawnql-functions::json_doc`).** A native DOCUMENT reaches the
  SQL layer as a `BLOB` carrying canonical JDoc v1 bytes (row type tag `0x0A`);
  legacy JSON text is `TEXT`. `is_jdoc` recognises a native document (`JD` magic,
  version 1, valid header/tables) and `sql_to_document`/`document_to_blob`/
  `document_to_json_text`/`doc_to_sql` bridge SQLite storage classes to/from the
  canonical `Value`. `json_valid_sql`, `json_type_sql`, `json_extract_sql`
  (single path returns the SQL value, containers as JSON text, JSON true/false as
  1/0; several paths return a JSON array text; all-missing is NULL),
  `json_object_sql`/`json_array_sql` (a native JDoc argument embeds as a document;
  canonical sorted object keys) and `json_each_sql` (`JsonEachRow` key/value/
  type/atom/fullkey/path rows) behave the same over native documents and legacy
  JSON text. `eval_scalar` branches to the native helpers only when a JDoc `BLOB`
  argument is present and keeps the existing legacy JSON1 path otherwise. The
  sqlite3 3.46.1 expectations in `t/fixtures/jawnql-jdoc-json1.json` are asserted
  over both input forms in the crate tests; `t/jawnql-functions-json1.t` pins the
  module.
- **DataQuery JSON1/path helpers (`JawnOS::Domain::DataQuery`).** The live-SQLite
  JSON1-over-text surface (the counterpart of `jawnql-functions::json_doc` for
  legacy JSON text): `data_query_json_path($path)` normalizes `a.b`, `$.a.b[0]`,
  `$."a.b"`, `$["a.b"]` and `$.'a.b'` to the SQLite JSON path spelling
  (`$.a.b[0]`, `$."a.b"`), refusing malformed paths; `data_query_json_extract_sql`
  (`text => 1` uses `->>`, `json => 1` uses `->`, default `json_extract`),
  `data_query_json_type_sql`, `data_query_json_valid_sql`,
  `data_query_json_each_sql(..., alias => 'e')` and `data_query_json_object_sql` /
  `data_query_json_array_sql` (bound scalar values) build the JSON1 SQL fragments.
  Identifiers are validated and quoted, the path is a validated SQL string literal
  and every helper returns `{ ok, sql, bind }` or `{ ok => 0, error }`; they are
  registered in `Domain/Loader.pm` and tested in `t/667-data-query.t` (generated
  SQL plus execution on a live SQLite JSON fixture row).
- **Tests.** Crate tests in `jawnql-types` (value tags, decimal canonicalization, path
  parsing, `doc_get`/`doc_exists`/`doc_keys`/`doc_array_each`/`doc_set`/`doc_remove`,
  index-key extraction) and `jawnql-codec` (the four §12.6 vectors, every tag
  round-trip, canonical key order and duplicate rejection, partial path reads with
  resolver call counting, off-page string/bytes and `key_dict_id`, encode/decode
  limits, prefix/single-byte fuzz of malformed input, hash and JSON text, JSON text
  parsing, canonical index-key encoding/order and the SQLite JSON1 fixture) plus
  `t/jawnql-format.t` and `t/jawnql-jdoc.t`.
- **Remaining for slice 6b (job 00000719).** The storage `DOCUMENT`/`doc_store`
  page wiring landed in `jawnql-storage` (`docstore.rs`): `put_document`
  encodes canonical JDoc with strings/blobs over 512 bytes placed off-page as
  chained `DocStore` segment pages, `read_document`/`document_path` resolve
  overflow through segment chains with offset path reads, and
  `put_path_index`/`read_path_index` build the first storage path index
  (order-preserving `encode_index_key` keys, sorted entry segment), and
  off-page values run the store compression policy (`Overflow` class:
  compressible values stored as self-describing frames with the codec id
  in the overflow entry, others raw codec 0). Persisted path indexes are
  queryable storage-side (`path_index_lookup` exact key, `path_index_scan`
  key prefix, `path_index_range` inclusive range, all in index order),
  and dynamic fields read directly off stored documents
  (`document_keys`/`document_field`/`document_has_field`, exact field
  names with overflow resolution). The JSON column and `steps_*` view migration
  landed: `database/schema.sql` declares the appointment JSON columns `DOCUMENT`,
  `DataCatalog` classifies and normalizes them as `document`, and `DataQuery`
  adds `data_query_is_jdoc`/`data_query_document_value`/
  `data_query_document_json` JDoc coercion (job 00000867). Still
  remaining: planner-side index selection over that index, the `JawnOS::DB`
  adapter (Fran's seam) and the jawnql bench side of the scorecard
  row (the 6b SQLite baseline row is recorded in `docs/jawnql-scorecard.md`).
  The JSON1 document differential cases landed 2026-12-29 in `t/fixtures/jawnql-dialect.sql` /
  `t/fixtures/jawnql-differential.json` (53 cases, 5 error-parity cases): `json_set`/
  `json_insert`/`json_replace`/`json_remove`/`json_patch`, `json_valid`, nested and
  quoted-key `->`/`->>`, `json_type`/`json_array_length`,
  `json_group_array`/`json_group_object`, and legacy JSON TEXT vs SQLite JSONB
  binary-document parity, extending the shared SQLite-verified fixture
  `t/fixtures/jawnql-jdoc-json1.json`; asserted by `t/jawnql-differential.t`. Landed: the
  JDoc value/codec and
  `jawnql_types` path API, `jawnql_codec::jdoc_ops`, `jawnql_functions::json_doc`
  JSON1 dispatch, `jawnql_planner::path_index` and the DataQuery JSON1/path helper
  surface (`data_query_json_*`).

## 13. JSON/JSON1 differential fixture baseline

The JSON/JSON1 differential baseline is owned by the slice 0 corpus/differential work
and consumed by the scorecard:

- `t/fixtures/jawnql-sql-corpus.json` — extracted SQL statements/features including the
  JSON/JSON1 cases, each with `name`, `kind`, `sql`, `features`, and a `runnable` flag
  with its `non_runnable` reason (`dynamic` helper shape, `multi-statement`,
  `unbalanced-parens`, `dangling-operator`, `dangling-keyword`, `prose-words`,
  `prose-starter` — a truncated fragment of a concatenated query or a prose string
  is kept for the record but is not SQL an engine prepares; shape agreed with
  `scripts/jawnql_sql_corpus.pl`; the scorecard records the entry count when present and
  marks the row pending until published).
- `t/fixtures/jawnql-differential.json` and `t/fixtures/jawnql-dialect.sql` — the
  differential oracle cases/inputs run against SQLite and jawnql by
  `scripts/jawnql_differential.pl`.

Baseline case families that must appear in the differential corpus (values, types,
ordering and error behavior compared against SQLite):

1. **Validity/type** — `json_valid` on valid/invalid text (empty, malformed, trailing
   garbage, BOM/whitespace), `json_type` on null/true/false/int/real/text/array/object
   and absent paths.
2. **Extraction** — `json_extract`, `->`, `->>` on object keys, nested paths,
   quoted/escaped keys, array indexes (positive, negative, out of range), missing
   paths, `$` root, multiple paths, and values that are `null`/booleans/numbers/strings.
3. **Arrays/trees** — `json_array_length`, `json_each` and `json_tree` row counts,
   keys, types, atom/ full key/path values, `root`/`id`/`parent` fields, empty arrays
   and objects.
4. **Construction** — `json_object`, `json_array`, `json_quote`, `json_group_array`,
   `json_group_object` including order, null handling and duplicate keys.
5. **Mutation** — `json_set`, `json_insert`, `json_replace`, `json_remove`,
   `json_patch` on existing/missing paths, arrays and malformed inputs.
6. **Numbers/types** — integer/real distinction and formatting, large 64-bit integers,
   `-0`, exponent forms, boolean vs integer truth values in extraction, `CAST`/`typeof`
   parity, and JSON text round-trips through a `DOCUMENT`/`JSON` column.
7. **Errors/limits** — malformed JSON error type/behavior in each function, missing
   paths (SQL NULL), path syntax errors, oversized/deep documents (`JDOC_LIMIT`),
   and `json_valid` remaining total (never raising).
8. **Index parity** — path/expression index plans produce the same rows/order as a
   scan under the SQLite-compatible semantics; legacy JSON text and native `DOCUMENT`
   values return identical values to the same query.

The exact expected rows/hashes are recorded by the differential harness from SQLite on
copies of the real schema; `scripts/jawnql_scorecard.pl --differential-json FILE` folds
its summary into the scorecard correctness row (or `--differential-cmd CMD` runs the
oracle live and folds the `{total, passed, failed}` report), and slice 6b/4 add the
DOCUMENT/JSON1 cases to the same corpus rather than a separate harness.

## 14. Versioning and change control

- `format_version` is 1 in the boot envelope, page AAD and JDoc header. Adding a page
  type, codec, record type or TLV tag is a compatible extension when readers can reject
  unknown ids clearly; changing an existing layout, AAD, KDF or canonical rule requires
  `format_version = 2` and a migration/rewrite, never a silent reinterpretation.
- The format spec is owned outside engine internals (no generated headers), so the
  service/FFI/CLI can change without changing this document.
- Any format change updates this document and the `t/jawnql-format.t` checks in the same
  commit, plus the JDoc vectors when canonical encoding changes.
