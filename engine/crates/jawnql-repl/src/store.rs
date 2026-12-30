//! Durable replication state on disk (slice 7 part 2, job 707): the
//! append-only change-feed log and the atomic compressed leaf outbox.
//!
//! The feed log is a tiny framing over the compressed batch container:
//! `JQREPL1\0` header, then frames `JQRF | u64 fnv1a(payload) | u32 len |
//! payload`. Each append batch is one frame written and `fdatasync`ed once
//! (group commit, decision 17). Opening the log replays every valid frame and
//! truncates an incomplete/corrupt tail to the last valid offset, so a crash
//! mid-append keeps every committed batch and loses only the torn one.
//!
//! The outbox file is the compressed batch container written atomically
//! (temp file, `sync_all`, rename, parent directory sync), so a crash leaves
//! either the previous queue or the new one, never a partial file.

use std::collections::BTreeSet;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use crate::batch::{decode_batch, encode_batch, BatchCodec};
use crate::{should_retain, AppendOutcome, ChangeFeed, ChangeRecord, LeafWindow, Outbox, ReplError};

/// Log file header magic: `JQREPL1` + NUL.
pub const FRAME_MAGIC: &[u8; 8] = b"JQREPL1\0";
/// Per-record frame magic.
pub const RECORD_FRAME_MAGIC: &[u8; 4] = b"JQRF";
const FRAME_HEADER_LEN: usize = 4 + 8 + 4;

fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in bytes {
        hash ^= *byte as u64;
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

fn io_error(action: &str, path: &Path, err: std::io::Error) -> ReplError {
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

fn sync_parent(path: &Path) {
    if let Some(parent) = path.parent() {
        if let Ok(dir) = File::open(parent) {
            let _ = dir.sync_all();
        }
    }
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), ReplError> {
    ensure_parent(path)?;
    let tmp = temp_path(path);
    {
        let mut file = File::create(&tmp).map_err(|err| io_error("create", &tmp, err))?;
        file.write_all(bytes)
            .map_err(|err| io_error("write", &tmp, err))?;
        file.sync_all().map_err(|err| io_error("sync", &tmp, err))?;
    }
    fs::rename(&tmp, path).map_err(|err| io_error("rename", &tmp, err))?;
    sync_parent(path);
    Ok(())
}

/// A crash-safe, compressed, append-only change-feed log. Every
/// [`DurableFeed::append_batch`] is one compressed frame and one `fdatasync`.
#[derive(Debug)]
pub struct DurableFeed {
    path: PathBuf,
    file: File,
    feed: ChangeFeed,
    codec: BatchCodec,
    valid_len: u64,
    torn_tail: bool,
}

impl DurableFeed {
    /// Open (or create) the feed log at `path` with the default fast codec.
    pub fn open(path: impl Into<PathBuf>) -> Result<Self, ReplError> {
        Self::open_with(path, BatchCodec::default())
    }

    /// Open (or create) the feed log with an explicit batch codec.
    pub fn open_with(path: impl Into<PathBuf>, codec: BatchCodec) -> Result<Self, ReplError> {
        let path = path.into();
        ensure_parent(&path)?;
        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .open(&path)
            .map_err(|err| io_error("open", &path, err))?;
        let mut data = Vec::new();
        file.read_to_end(&mut data)
            .map_err(|err| io_error("read", &path, err))?;
        if data.is_empty() {
            file.write_all(FRAME_MAGIC)
                .map_err(|err| io_error("write header to", &path, err))?;
            file.sync_all().map_err(|err| io_error("sync", &path, err))?;
            return Ok(DurableFeed {
                path,
                file,
                feed: ChangeFeed::new(),
                codec,
                valid_len: FRAME_MAGIC.len() as u64,
                torn_tail: false,
            });
        }
        if data.get(..FRAME_MAGIC.len()) != Some(FRAME_MAGIC.as_slice()) {
            return Err(ReplError::Io(format!("{}: bad log header", path.display())));
        }
        let mut feed = ChangeFeed::new();
        let mut pos = FRAME_MAGIC.len();
        let mut valid_len = FRAME_MAGIC.len() as u64;
        let mut torn_tail = false;
        while pos < data.len() {
            let rest = &data[pos..];
            if rest.len() < FRAME_HEADER_LEN || &rest[..4] != RECORD_FRAME_MAGIC.as_slice() {
                torn_tail = true;
                break;
            }
            let checksum = u64::from_le_bytes(rest[4..12].try_into().expect("8 bytes"));
            let len = u32::from_le_bytes(rest[12..16].try_into().expect("4 bytes")) as usize;
            let end = pos
                .saturating_add(FRAME_HEADER_LEN)
                .saturating_add(len);
            if end > data.len() {
                torn_tail = true;
                break;
            }
            let payload = &data[pos + FRAME_HEADER_LEN..end];
            if fnv1a64(payload) != checksum {
                torn_tail = true;
                break;
            }
            match decode_batch(payload) {
                Ok(records) => {
                    feed.append_batch(&records);
                }
                Err(_) => {
                    torn_tail = true;
                    break;
                }
            }
            pos = end;
            valid_len = pos as u64;
        }
        if torn_tail {
            file.set_len(valid_len)
                .map_err(|err| io_error("truncate torn tail of", &path, err))?;
            file.sync_all().map_err(|err| io_error("sync", &path, err))?;
        }
        Ok(DurableFeed {
            path,
            file,
            feed,
            codec,
            valid_len,
            torn_tail,
        })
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

    /// True when opening found and truncated an incomplete/corrupt tail.
    pub fn had_torn_tail(&self) -> bool {
        self.torn_tail
    }

    /// Bytes of valid framed history on disk.
    pub fn bytes_on_disk(&self) -> u64 {
        self.valid_len
    }

    /// Append one record durably (one fsync).
    pub fn append(&mut self, record: ChangeRecord) -> Result<AppendOutcome, ReplError> {
        let mut outcomes = self.append_batch(&[record])?;
        Ok(outcomes.remove(0))
    }

    /// Append a batch of records in order as one compressed, fsynced frame.
    /// A batch that is entirely a replay (`Duplicate`) writes nothing.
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
            self.write_frame(&payload)?;
        }
        self.feed = preview;
        Ok(outcomes)
    }

    fn write_frame(&mut self, payload: &[u8]) -> Result<(), ReplError> {
        let mut frame = Vec::with_capacity(FRAME_HEADER_LEN + payload.len());
        frame.extend_from_slice(RECORD_FRAME_MAGIC);
        frame.extend_from_slice(&fnv1a64(payload).to_le_bytes());
        frame.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        frame.extend_from_slice(payload);
        self.file
            .seek(SeekFrom::Start(self.valid_len))
            .map_err(|err| io_error("seek", &self.path, err))?;
        self.file
            .write_all(&frame)
            .map_err(|err| io_error("append", &self.path, err))?;
        self.file
            .sync_data()
            .map_err(|err| io_error("sync", &self.path, err))?;
        self.valid_len += frame.len() as u64;
        Ok(())
    }

    /// Atomically rewrite the log with exactly `records` (compaction / leaf
    /// pruning). The replacement is written to a temp file, synced and renamed.
    pub fn rewrite(&mut self, records: &[ChangeRecord]) -> Result<(), ReplError> {
        let payload = encode_batch(records, &self.codec)?;
        let mut bytes = Vec::with_capacity(FRAME_MAGIC.len() + FRAME_HEADER_LEN + payload.len());
        bytes.extend_from_slice(FRAME_MAGIC);
        bytes.extend_from_slice(RECORD_FRAME_MAGIC);
        bytes.extend_from_slice(&fnv1a64(&payload).to_le_bytes());
        bytes.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        bytes.extend_from_slice(&payload);
        write_atomic(&self.path, &bytes)?;
        self.file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(&self.path)
            .map_err(|err| io_error("open", &self.path, err))?;
        self.feed = ChangeFeed::from_records(records);
        self.valid_len = bytes.len() as u64;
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
/// compressed batch container and replaced atomically after every change.
#[derive(Debug)]
pub struct DurableOutbox {
    path: PathBuf,
    outbox: Outbox,
    codec: BatchCodec,
}

impl DurableOutbox {
    /// Open (or create) the outbox file with the default fast codec.
    pub fn open(path: impl Into<PathBuf>) -> Result<Self, ReplError> {
        Self::open_with(path, BatchCodec::default())
    }

    /// Open (or create) the outbox file with an explicit batch codec.
    pub fn open_with(path: impl Into<PathBuf>, codec: BatchCodec) -> Result<Self, ReplError> {
        let path = path.into();
        let outbox = if path.exists() {
            let bytes = fs::read(&path).map_err(|err| io_error("read", &path, err))?;
            if bytes.is_empty() {
                Outbox::new()
            } else {
                Outbox::deserialize_compressed(&bytes)?
            }
        } else {
            Outbox::new()
        };
        Ok(DurableOutbox {
            path,
            outbox,
            codec,
        })
    }

    /// Outbox file path.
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
        write_atomic(&self.path, &bytes)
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
        let (dir, path) = temp_path("feed-reopen", "feed.log");
        {
            let mut feed = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
            assert_eq!(feed.append(rec("u1", 1, 100, &"a ".repeat(80))).unwrap(), AppendOutcome::Applied);
            let outcomes = feed
                .append_batch(&[rec("u1", 2, 200, &"b ".repeat(80)), rec("u2", 1, 150, "x")])
                .unwrap();
            assert_eq!(outcomes, vec![AppendOutcome::Applied, AppendOutcome::Applied]);
            assert!(!feed.had_torn_tail());
            // A pure replay writes no frame.
            let before = feed.bytes_on_disk();
            assert_eq!(feed.append(rec("u2", 1, 150, "x")).unwrap(), AppendOutcome::Duplicate);
            assert_eq!(feed.bytes_on_disk(), before);
        }
        let reopened = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
        assert_eq!(reopened.feed().len(), 3);
        assert_eq!(reopened.feed().get("u1").unwrap().revision, 2);
        assert_eq!(reopened.feed().get("u1").unwrap().payload, "b ".repeat(80).as_bytes());
        assert_eq!(reopened.feed().get("u2").unwrap().payload, b"x");
        assert!(!reopened.had_torn_tail());

        // Append a torn frame tail: the committed prefix survives after reopen.
        let good_len = reopened.bytes_on_disk();
        drop(reopened);
        {
            let mut file = OpenOptions::new().append(true).open(&path).unwrap();
            file.write_all(b"JQRF\x00\x00\x00").unwrap();
        }
        let mut recovered = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
        assert!(recovered.had_torn_tail());
        assert_eq!(recovered.feed().len(), 3);
        assert_eq!(recovered.bytes_on_disk(), good_len, "torn tail truncated back");
        recovered.append(rec("u3", 1, 300, "after-recovery")).unwrap();
        drop(recovered);
        let again = DurableFeed::open_with(&path, BatchCodec::fast()).unwrap();
        assert!(!again.had_torn_tail(), "tail fixed once truncated");
        assert_eq!(again.feed().len(), 4);
        assert_eq!(again.feed().get("u3").unwrap().payload, b"after-recovery");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn durable_feed_prunes_to_leaf_window_with_pins_and_tombstones() {
        let (dir, path) = temp_path("feed-prune", "feed.log");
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
        let (dir, path) = temp_path("outbox", "outbox.seg");
        {
            let mut outbox = DurableOutbox::open_with(&path, BatchCodec::fast()).unwrap();
            assert!(outbox.stage(rec("u1", 1, 100, &"first ".repeat(60))).unwrap());
            assert!(outbox.stage(rec("u1", 2, 200, &"second ".repeat(60))).unwrap());
            assert!(outbox.stage(rec("u2", 1, 150, "x")).unwrap());
            assert_eq!(outbox.pending(), 2, "per-uuid coalescing");
            let bytes = fs::read(&path).unwrap();
            assert_eq!(&bytes[..8], crate::BATCH_MAGIC.as_slice());
            assert_eq!(bytes[12], jawnql_codec::CodecId::Lz4.as_u8(), "outbox is compressed");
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
