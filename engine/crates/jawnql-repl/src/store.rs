//! Durable replication state in the encrypted page/WAL layer (slice 7 part 2,
//! job 707): the append-only change-feed log and the atomic compressed leaf
//! outbox, both placed through the `jawnql-storage` segment API.
//!
//! Each [`DurableFeed::append_batch`] encodes one compressed batch container
//! (`JQBAT1`) and places it as an opaque segment in the encrypted store: one
//! storage commit — one encrypted WAL append and one `fdatasync`
//! (group commit, decision 17) — per batch. Opening replays every committed
//! segment in page order; a segment that fails to decode is a torn tail and is
//! dropped by rewriting the store with the committed records only, so a crash
//! mid-append keeps every committed batch and loses only the torn one.
//!
//! The outbox file is the compressed batch container written into a fresh
//! encrypted store and swapped in atomically (temp store, checkpoint, rename,
//! parent directory sync), so a crash leaves either the previous queue or the
//! new one, never a partial file.

use std::collections::BTreeSet;
use std::fs::{self, File};
use std::path::{Path, PathBuf};

use jawnql_storage::{PageType, StorageError, Store, StoreOptions};

use crate::batch::{decode_batch, encode_batch, BatchCodec};
use crate::{should_retain, AppendOutcome, ChangeFeed, ChangeRecord, LeafWindow, Outbox, ReplError};

/// Legacy clear log header magic from the slice 7 pre-storage format; the
/// durable files are now encrypted `jawnql-storage` databases.
pub const FRAME_MAGIC: &[u8; 8] = b"JQREPL1\0";

/// Local default key for [`DurableFeed::open`]/[`DurableOutbox::open`] when a
/// caller has no session key yet; callers with a house key use `open_keyed`.
pub const LOCAL_DURABLE_KEY: [u8; 32] = *b"jawnql-repl-local-store-key-32bt";

fn io_error(action: &str, path: &Path, err: std::io::Error) -> ReplError {
    ReplError::Io(format!("{} {}: {}", action, path.display(), err))
}

fn store_error(action: &str, path: &Path, err: StorageError) -> ReplError {
    ReplError::Io(format!("{} {}: {}", action, path.display(), err))
}

fn ensure_parent(path: &Path) -> Result<(), ReplError> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|err| io_error("create directory for", path, err))?;
        }
    }
    Ok(())
}

fn temp_path(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(format!(".tmp.{}", std::process::id()));
    PathBuf::from(name)
}

fn wal_path(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(".jwal");
    PathBuf::from(name)
}

fn sync_parent(path: &Path) {
    if let Some(parent) = path.parent() {
        if let Ok(dir) = File::open(parent) {
            let _ = dir.sync_all();
        }
    }
}

/// Create a fresh encrypted store at `path` holding `payload` as one segment
/// in one group-commit batch, flush it to the database page file (checkpoint)
/// and reopen it. The caller swaps the temp store in atomically.
fn write_fresh_store(
    path: &Path,
    house_key: &[u8; 32],
    payload: &[u8],
) -> Result<Store, ReplError> {
    ensure_parent(path)?;
    let tmp = temp_path(path);
    let mut store = Store::create(&tmp, house_key, 0, StoreOptions::default())
        .map_err(|e| store_error("create", &tmp, e))?;
    store
        .put_segment(PageType::ChangeFeed, payload)
        .map_err(|e| store_error("stage segment in", &tmp, e))?;
    store
        .commit()
        .map_err(|e| store_error("commit", &tmp, e))?;
    store
        .checkpoint()
        .map_err(|e| store_error("checkpoint", &tmp, e))?;
    drop(store);
    let _ = fs::remove_file(wal_path(&tmp));
    let _ = fs::remove_file(wal_path(path));
    fs::rename(&tmp, path).map_err(|err| io_error("rename", &tmp, err))?;
    sync_parent(path);
    Store::open(path, house_key).map_err(|e| store_error("open", path, e))
}

/// A crash-safe, compressed, append-only change-feed log in an encrypted
/// `jawnql-storage` database. Every [`DurableFeed::append_batch`] is one
/// segment, one encrypted WAL append and one `fdatasync`.
pub struct DurableFeed {
    path: PathBuf,
    house_key: [u8; 32],
    store: Store,
    feed: ChangeFeed,
    codec: BatchCodec,
    /// First page of each committed segment, in order.
    segments: Vec<u64>,
    /// Payload bytes of the committed segments.
    bytes: u64,
    torn_tail: bool,
}

impl DurableFeed {
    /// Open (or create) the feed database at `path` with the default fast
    /// codec and the local default key.
    pub fn open(path: impl Into<PathBuf>) -> Result<Self, ReplError> {
        Self::open_keyed(path, LOCAL_DURABLE_KEY, BatchCodec::default())
    }

    /// Open (or create) the feed database with an explicit batch codec and
    /// the local default key.
    pub fn open_with(path: impl Into<PathBuf>, codec: BatchCodec) -> Result<Self, ReplError> {
        Self::open_keyed(path, LOCAL_DURABLE_KEY, codec)
    }

    /// Open (or create) the feed database with the session house key and an
    /// explicit batch codec.
    pub fn open_keyed(
        path: impl Into<PathBuf>,
        house_key: [u8; 32],
        codec: BatchCodec,
    ) -> Result<Self, ReplError> {
        let path = path.into();
        ensure_parent(&path)?;
        let store = if path.exists() {
            Store::open(&path, &house_key).map_err(|e| store_error("open", &path, e))?
        } else {
            Store::create(&path, &house_key, 0, StoreOptions::default())
                .map_err(|e| store_error("create", &path, e))?
        };
        let mut feed = ChangeFeed::new();
        let mut segments = Vec::new();
        let mut bytes = 0u64;
        let mut torn_tail = false;
        let page_count = store.data_page_count();
        let mut page = 2u64;
        while page < page_count {
            match store.read_segment_from(page) {
                Ok((segment_bytes, pages)) => {
                    match decode_batch(&segment_bytes) {
                        Ok(records) => {
                            feed.append_batch(&records);
                            segments.push(page);
                            bytes += segment_bytes.len() as u64;
                        }
                        Err(_) => {
                            torn_tail = true;
                            break;
                        }
                    }
                    let last = pages.iter().copied().max().unwrap_or(page);
                    if last < page {
                        torn_tail = true;
                        break;
                    }
                    page = last + 1;
                }
                Err(_) => {
                    torn_tail = true;
                    break;
                }
            }
        }
        let mut durable = DurableFeed {
            path,
            house_key,
            store,
            feed,
            codec,
            segments,
            bytes,
            torn_tail,
        };
        if torn_tail {
            // Truncate the torn/unreadable tail by rewriting a fresh store
            // with the committed records only; report the recovery.
            let records = durable.feed.records();
            durable.rewrite(&records)?;
            durable.torn_tail = true;
        }
        Ok(durable)
    }

    /// Log file path.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The replayed in-memory feed.
    pub fn feed(&self) -> &ChangeFeed {
        &self.feed
    }

    /// Batch codec used for new frames.
    pub fn codec(&self) -> &BatchCodec {
        &self.codec
    }

    /// True when opening found and dropped an incomplete/corrupt tail.
    pub fn had_torn_tail(&self) -> bool {
        self.torn_tail
    }

    /// Bytes of valid compressed history on disk.
    pub fn bytes_on_disk(&self) -> u64 {
        self.bytes
    }

    /// The first page of every committed segment, in order.
    pub fn segment_pages(&self) -> &[u64] {
        &self.segments
    }

    /// The underlying encrypted store.
    pub fn store(&self) -> &Store {
        &self.store
    }

    /// Append one record durably (one fsync).
    pub fn append(&mut self, record: ChangeRecord) -> Result<AppendOutcome, ReplError> {
        let mut outcomes = self.append_batch(&[record])?;
        Ok(outcomes.remove(0))
    }

    /// Append a batch of records in order as one compressed segment in one
    /// encrypted WAL append and one `fdatasync`. A batch that is entirely a
    /// replay (`Duplicate`) writes nothing.
    pub fn append_batch(&mut self, records: &[ChangeRecord]) -> Result<Vec<AppendOutcome>, ReplError> {
        if records.is_empty() {
            return Ok(Vec::new());
        }
        let mut preview = self.feed.clone();
        let outcomes = preview.append_batch(records);
        let writes = records
            .iter()
            .zip(&outcomes)
            .any(|(_, outcome)| *outcome != AppendOutcome::Duplicate);
        if writes {
            let payload = encode_batch(records, &self.codec)?;
            let placed = self
                .store
                .put_segment(PageType::ChangeFeed, &payload)
                .map_err(|e| store_error("stage segment in", &self.path, e))?;
            self.store
                .commit()
                .map_err(|e| store_error("commit", &self.path, e))?;
            self.segments.push(placed.page);
            self.bytes += payload.len() as u64;
        }
        self.feed = preview;
        Ok(outcomes)
    }

    /// Atomically replace the database with a fresh encrypted store holding
    /// exactly `records` (compaction / leaf pruning).
    pub fn rewrite(&mut self, records: &[ChangeRecord]) -> Result<(), ReplError> {
        let payload = encode_batch(records, &self.codec)?;
        let store = write_fresh_store(&self.path, &self.house_key, &payload)?;
        self.store = store;
        self.feed = ChangeFeed::from_records(records);
        self.segments = vec![2];
        self.bytes = payload.len() as u64;
        self.torn_tail = false;
        Ok(())
    }

    /// Leaf retention: keep records inside the +/- window, pinned/open-active
    /// rows and every tombstone (so a stale replay cannot resurrect a row);
    /// rewrite the log when anything was dropped. Returns the dropped count.
    pub fn prune_leaf(
        &mut self,
        now_ms: i64,
        window: &LeafWindow,
        pinned: &BTreeSet<String>,
        open_active: &BTreeSet<String>,
    ) -> Result<usize, ReplError> {
        let before = self.feed.len();
        let retained: Vec<ChangeRecord> = self
            .feed
            .records()
            .into_iter()
            .filter(|record| {
                record.is_delete()
                    || should_retain(
                        record.hlc.physical_ms,
                        now_ms,
                        window,
                        pinned.contains(&record.uuid),
                        open_active.contains(&record.uuid),
                    )
            })
            .collect();
        if retained.len() != before {
            self.rewrite(&retained)?;
        }
        Ok(before.saturating_sub(retained.len()))
    }
}

/// A durable compressed leaf outbox: the pending queue serialized into the
/// compressed batch container inside an encrypted `jawnql-storage` database
/// and replaced atomically after every change.
#[derive(Debug)]
pub struct DurableOutbox {
    path: PathBuf,
    house_key: [u8; 32],
    outbox: Outbox,
    codec: BatchCodec,
}

impl DurableOutbox {
    /// Open (or create) the outbox database with the default fast codec and
    /// the local default key.
    pub fn open(path: impl Into<PathBuf>) -> Result<Self, ReplError> {
        Self::open_keyed(path, LOCAL_DURABLE_KEY, BatchCodec::default())
    }

    /// Open (or create) the outbox database with an explicit batch codec and
    /// the local default key.
    pub fn open_with(path: impl Into<PathBuf>, codec: BatchCodec) -> Result<Self, ReplError> {
        Self::open_keyed(path, LOCAL_DURABLE_KEY, codec)
    }

    /// Open (or create) the outbox database with the session house key and an
    /// explicit batch codec.
    pub fn open_keyed(
        path: impl Into<PathBuf>,
        house_key: [u8; 32],
        codec: BatchCodec,
    ) -> Result<Self, ReplError> {
        let path = path.into();
        let outbox = if path.exists() {
            let store = Store::open(&path, &house_key).map_err(|e| store_error("open", &path, e))?;
            if store.data_page_count() > 2 {
                let (bytes, _pages) = store
                    .read_segment_from(2)
                    .map_err(|e| store_error("read segment from", &path, e))?;
                Outbox::deserialize_compressed(&bytes)?
            } else {
                Outbox::new()
            }
        } else {
            Outbox::new()
        };
        Ok(DurableOutbox {
            path,
            house_key,
            outbox,
            codec,
        })
    }

    /// Outbox database path.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The in-memory pending queue.
    pub fn outbox(&self) -> &Outbox {
        &self.outbox
    }

    /// Pending record count.
    pub fn pending(&self) -> usize {
        self.outbox.pending()
    }

    /// Whether nothing is pending.
    pub fn is_empty(&self) -> bool {
        self.outbox.is_empty()
    }

    /// Stage a record (coalescing per uuid) and persist the queue atomically
    /// when it changed.
    pub fn stage(&mut self, record: ChangeRecord) -> Result<bool, ReplError> {
        let mut next = self.outbox.clone();
        let staged = next.append(record);
        if staged {
            self.persist(&next)?;
            self.outbox = next;
        }
        Ok(staged)
    }

    /// Drop the first `count` pending records (push acknowledged) and persist.
    pub fn ack(&mut self, count: usize) -> Result<usize, ReplError> {
        let mut next = self.outbox.clone();
        let before = next.pending();
        next.ack(count);
        let dropped = before - next.pending();
        if dropped > 0 {
            self.persist(&next)?;
            self.outbox = next;
        }
        Ok(dropped)
    }

    /// Drop the pending records covered by a push acknowledgement and persist.
    pub fn ack_records(&mut self, acked: &[ChangeRecord]) -> Result<usize, ReplError> {
        let mut next = self.outbox.clone();
        let dropped = next.ack_records(acked);
        if dropped > 0 {
            self.persist(&next)?;
            self.outbox = next;
        }
        Ok(dropped)
    }

    fn persist(&self, outbox: &Outbox) -> Result<(), ReplError> {
        let bytes = outbox.serialize_compressed(&self.codec)?;
        let _store = write_fresh_store(&self.path, &self.house_key, &bytes)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ChangeKind, Hlc, MS_PER_DAY};

    fn temp_path(tag: &str, file: &str) -> (PathBuf, PathBuf) {
        let mut dir = std::env::temp_dir();
        dir.push(format!("jawnql-repl-{}-{}", std::process::id(), tag));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join(file);
        (dir, path)
    }

    fn rec(uuid: &str, revision: u64, ms: i64, payload: &str) -> ChangeRecord {
        ChangeRecord {
            uuid: uuid.to_string(),
            revision,
            hlc: Hlc::new(ms, 0, "leaf-a"),
            kind: ChangeKind::Upsert,
            payload: payload.as_bytes().to_vec(),
            origin_time_ms: ms,
        }
    }

    fn del(uuid: &str, revision: u64, ms: i64) -> ChangeRecord {
        ChangeRecord {
            kind: ChangeKind::Delete,
            payload: Vec::new(),
            ..rec(uuid, revision, ms, "")
        }
    }

    #[test]
    fn durable_feed_survives_reopen_and_torn_tail() {
        let (dir, path) = temp_path("feed-reopen", "feed.jq");
        {
            let mut feed = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
            assert_eq!(feed.append(rec("u1", 1, 100, &"a ".repeat(80))).unwrap(), AppendOutcome::Applied);
            let outcomes = feed
                .append_batch(&[rec("u1", 2, 200, &"b ".repeat(80)), rec("u2", 1, 150, "x")])
                .unwrap();
            assert_eq!(outcomes, vec![AppendOutcome::Applied, AppendOutcome::Applied]);
            assert!(!feed.had_torn_tail());
            assert_eq!(feed.segment_pages().len(), 2, "one segment per committed batch");
            // A pure replay writes no frame.
            let before = feed.bytes_on_disk();
            assert_eq!(feed.append(rec("u2", 1, 150, "x")).unwrap(), AppendOutcome::Duplicate);
            assert_eq!(feed.bytes_on_disk(), before);
        }
        // The durable file is an encrypted jawnql-storage database.
        let head = fs::read(&path).unwrap();
        assert!(!head.starts_with(b"JQBAT1"), "no clear batch bytes on disk");
        let reopened = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
        assert_eq!(reopened.feed().len(), 3);
        assert_eq!(reopened.feed().get("u1").unwrap().revision, 2);
        assert_eq!(reopened.feed().get("u1").unwrap().payload, "b ".repeat(80).as_bytes());
        assert_eq!(reopened.feed().get("u2").unwrap().payload, b"x");
        assert!(!reopened.had_torn_tail());

        // A torn/corrupt tail segment: the committed prefix survives after reopen.
        let good_len = reopened.bytes_on_disk();
        drop(reopened);
        {
            let mut store = Store::open(&path, &LOCAL_DURABLE_KEY).unwrap();
            store.put_segment(PageType::ChangeFeed, b"torn segment bytes").unwrap();
            store.commit().unwrap();
        }
        let mut recovered = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
        assert!(recovered.had_torn_tail());
        assert_eq!(recovered.feed().len(), 3);
        assert_eq!(
            recovered.segment_pages().len(),
            1,
            "torn tail dropped and committed records compacted into one segment"
        );
        assert!(recovered.bytes_on_disk() > 0);
        recovered.append(rec("u3", 1, 300, "after-recovery")).unwrap();
        drop(recovered);
        let again = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
        assert!(!again.had_torn_tail(), "tail fixed once truncated");
        assert_eq!(again.feed().len(), 4);
        assert_eq!(again.feed().get("u3").unwrap().payload, b"after-recovery");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn durable_feed_requires_the_house_key() {
        let (dir, path) = temp_path("feed-key", "feed.jq");
        let key = [0x33u8; 32];
        {
            let mut feed = DurableFeed::open_keyed(&path, key, BatchCodec::fast()).unwrap();
            feed.append(rec("u1", 1, 100, "secret-row")).unwrap();
        }
        assert!(DurableFeed::open_keyed(&path, [0x44u8; 32], BatchCodec::fast()).is_err());
        let reopened = DurableFeed::open_keyed(&path, key, BatchCodec::fast()).unwrap();
        assert_eq!(reopened.feed().get("u1").unwrap().payload, b"secret-row");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn durable_feed_prunes_to_leaf_window_with_pins_and_tombstones() {
        let (dir, path) = temp_path("feed-prune", "feed.jq");
        let now = 1_800_000_000_000i64;
        let mut feed = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
        feed.append(rec("old", 1, now - 45 * MS_PER_DAY, "old")).unwrap();
        feed.append(rec("old-pinned", 1, now - 45 * MS_PER_DAY, "pin")).unwrap();
        feed.append(rec("old-open", 1, now - 60 * MS_PER_DAY, "open")).unwrap();
        feed.append(rec("recent", 1, now - MS_PER_DAY, "recent")).unwrap();
        feed.append(rec("future", 1, now + 5 * MS_PER_DAY, "future")).unwrap();
        feed.append(rec("far-future", 1, now + 60 * MS_PER_DAY, "far")).unwrap();
        feed.append(rec("removed", 1, now - 20 * MS_PER_DAY, "gone")).unwrap();
        feed.append(del("removed", 2, now - 19 * MS_PER_DAY)).unwrap();

        let pinned = BTreeSet::from(["old-pinned".to_string()]);
        let open = BTreeSet::from(["old-open".to_string()]);
        let dropped = feed.prune_leaf(now, &LeafWindow::default(), &pinned, &open).unwrap();
        assert_eq!(dropped, 2, "old and far-future are outside the window");
        let live: Vec<String> = feed
            .feed()
            .records()
            .into_iter()
            .map(|record| record.uuid)
            .collect();
        assert!(live.iter().any(|uuid| uuid == "old-pinned"));
        assert!(live.iter().any(|uuid| uuid == "old-open"));
        assert!(live.iter().any(|uuid| uuid == "recent"));
        assert!(live.iter().any(|uuid| uuid == "future"));
        assert!(live.iter().any(|uuid| uuid == "removed"), "tombstone kept outside the window");
        assert!(!live.iter().any(|uuid| uuid == "old"));
        assert!(!live.iter().any(|uuid| uuid == "far-future"));
        assert!(feed.feed().get("removed").is_none());
        drop(feed);

        let reopened = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
        assert_eq!(reopened.feed().len(), 6);
        assert!(reopened.feed().get("recent").is_some());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn durable_outbox_round_trip_compressed_and_ack() {
        let (dir, path) = temp_path("outbox", "outbox.jq");
        {
            let mut outbox = DurableOutbox::open_with(&path, BatchCodec::fast()).unwrap();
            assert!(outbox.stage(rec("u1", 1, 100, &"first ".repeat(60))).unwrap());
            assert!(outbox.stage(rec("u1", 2, 200, &"second ".repeat(60))).unwrap());
            assert!(outbox.stage(rec("u2", 1, 150, "x")).unwrap());
            assert_eq!(outbox.pending(), 2, "per-uuid coalescing");
            // The persisted segment is the compressed batch container inside
            // the encrypted store; there are no clear batch bytes in the file.
            let store = Store::open(&path, &LOCAL_DURABLE_KEY).unwrap();
            let (bytes, _pages) = store.read_segment_from(2).unwrap();
            assert_eq!(&bytes[..8], crate::BATCH_MAGIC.as_slice());
            assert_eq!(bytes[12], jawnql_codec::CodecId::Lz4.as_u8(), "outbox is compressed");
            let raw = fs::read(&path).unwrap();
            assert!(!raw.windows(4).any(|w| w == crate::BATCH_MAGIC));
        }
        let mut reopened = DurableOutbox::open_with(&path, BatchCodec::fast()).unwrap();
        assert_eq!(reopened.pending(), 2);
        let pending = reopened.outbox().records();
        assert_eq!(pending[0].uuid, "u1");
        assert_eq!(pending[0].revision, 2);
        assert_eq!(pending[0].payload, "second ".repeat(60).as_bytes());
        assert_eq!(reopened.ack_records(&[pending[0].clone()]).unwrap(), 1);
        assert_eq!(reopened.pending(), 1);
        drop(reopened);
        let mut last = DurableOutbox::open_with(&path, BatchCodec::fast()).unwrap();
        assert_eq!(last.pending(), 1);
        assert_eq!(last.outbox().records()[0].uuid, "u2");
        assert_eq!(last.ack(1).unwrap(), 1);
        assert!(last.is_empty());
        drop(last);
        let empty = DurableOutbox::open_with(&path, BatchCodec::fast()).unwrap();
        assert!(empty.is_empty());
        let _ = fs::remove_dir_all(&dir);
    }
}
