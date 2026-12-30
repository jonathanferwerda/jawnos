//! Compressed, batched and coalesced replication deltas (slice 7 part 2,
//! job 707): the encoding shared by the durable feed, the leaf outbox and
//! peer envelopes.
//!
//! * A batch is `JQBAT1\0\0 | u32 record_count | EncodedFrame`, where the
//!   `EncodedFrame` (from `jawnql-codec`) wraps the concatenated canonical
//!   records. The codec registry and the >=12.5% savings threshold are the
//!   engine-wide policy (docs/jawnql.md decision 14): the default is the
//!   fast LZ4 codec, and a block that does not save 12.5% is stored raw.
//! * [`coalesce_records`] keeps only the winning `(revision, HLC)` record per
//!   uuid (tombstones included), so a long-offline leaf pushes one row per
//!   appointment instead of every intermediate edit.
//! * The durable compressed outbox segment uses the same batch container
//!   ([`Outbox::serialize_compressed`] / [`Outbox::deserialize_compressed`]).

use std::collections::BTreeMap;

use jawnql_codec::{compress_with, meets_threshold, CodecId, EncodedFrame};

use crate::{ChangeRecord, Outbox, ReplError};

/// Batch container magic: `JQBAT1` + NUL NUL.
pub const BATCH_MAGIC: &[u8; 8] = b"JQBAT1\0\0";

/// Default required saving for compressing a batch (125 = 12.5%).
pub const DEFAULT_BATCH_MIN_SAVINGS_PERMILLE: u16 = 125;

/// Codec choice for batches, outboxes and durable segments. The default is
/// the fast codec with the engine-wide savings threshold, never a
/// high-level zstd on the interactive write path (decisions 14 and 17).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BatchCodec {
    /// Codec tried when the block is allowed to compress.
    pub codec: CodecId,
    /// Level for zstd (ignored for none/lz4, which must be 0).
    pub level: i8,
    /// Required saving in permille; below this the batch stays raw.
    pub min_savings_permille: u16,
}

impl BatchCodec {
    /// No compression: every batch is stored raw.
    pub const fn none() -> Self {
        BatchCodec {
            codec: CodecId::None,
            level: 0,
            min_savings_permille: DEFAULT_BATCH_MIN_SAVINGS_PERMILLE,
        }
    }

    /// Fast LZ4 (level 0) with the 12.5% threshold.
    pub const fn fast() -> Self {
        BatchCodec {
            codec: CodecId::Lz4,
            level: 0,
            min_savings_permille: DEFAULT_BATCH_MIN_SAVINGS_PERMILLE,
        }
    }

    /// Zstd at `level` with the 12.5% threshold.
    pub const fn zstd(level: i8) -> Self {
        BatchCodec {
            codec: CodecId::Zstd,
            level,
            min_savings_permille: DEFAULT_BATCH_MIN_SAVINGS_PERMILLE,
        }
    }

    /// Override the required saving (permille of the original size).
    pub fn with_min_savings(mut self, permille: u16) -> Self {
        self.min_savings_permille = permille;
        self
    }
}

impl Default for BatchCodec {
    fn default() -> Self {
        BatchCodec::fast()
    }
}

/// Keep the winning `(revision, HLC, origin_time)` record per uuid, tombstone
/// or not, sorted by uuid for a deterministic batch.
pub fn coalesce_records(records: &[ChangeRecord]) -> Vec<ChangeRecord> {
    let mut winners: BTreeMap<&str, &ChangeRecord> = BTreeMap::new();
    for record in records {
        match winners.get(record.uuid.as_str()) {
            Some(current) if record.lww_key() <= current.lww_key() => {}
            _ => {
                winners.insert(record.uuid.as_str(), record);
            }
        }
    }
    winners.into_values().cloned().collect()
}

fn compress_payload(input: &[u8], codec: &BatchCodec) -> Result<Vec<u8>, ReplError> {
    let raw = EncodedFrame::raw(input, codec.min_savings_permille)
        .map_err(|err| ReplError::BadBatch(err.to_string()))?;
    if codec.codec == CodecId::None {
        return Ok(raw.to_bytes());
    }
    let stored = compress_with(codec.codec, codec.level, input)
        .map_err(|err| ReplError::BadBatch(err.to_string()))?;
    if !meets_threshold(input.len(), stored.len(), codec.min_savings_permille) {
        return Ok(raw.to_bytes());
    }
    let frame = EncodedFrame {
        codec: codec.codec,
        level: codec.level,
        threshold_permille: codec.min_savings_permille,
        original_len: raw.original_len,
        stored,
    };
    Ok(frame.to_bytes())
}

fn decompress_payload(bytes: &[u8]) -> Result<Vec<u8>, ReplError> {
    let frame = EncodedFrame::from_bytes(bytes).map_err(|err| ReplError::BadBatch(err.to_string()))?;
    frame.decode().map_err(|err| ReplError::BadBatch(err.to_string()))
}

/// Encode `records` as one compressed batch: magic, u32 count, codec frame.
pub fn encode_batch(records: &[ChangeRecord], codec: &BatchCodec) -> Result<Vec<u8>, ReplError> {
    let mut raw = Vec::new();
    for record in records {
        crate::write_record(&mut raw, record);
    }
    let frame = compress_payload(&raw, codec)?;
    let mut out = Vec::with_capacity(BATCH_MAGIC.len() + 4 + frame.len());
    out.extend_from_slice(BATCH_MAGIC);
    out.extend_from_slice(&(records.len() as u32).to_le_bytes());
    out.extend_from_slice(&frame);
    Ok(out)
}

/// Decode a batch written by [`encode_batch`] (or the compressed outbox).
pub fn decode_batch(bytes: &[u8]) -> Result<Vec<ChangeRecord>, ReplError> {
    if bytes.get(..BATCH_MAGIC.len()) != Some(BATCH_MAGIC.as_slice()) {
        return Err(ReplError::BadBatch("bad batch magic".to_string()));
    }
    let count_raw = bytes
        .get(8..12)
        .ok_or_else(|| ReplError::BadBatch("truncated batch header".to_string()))?;
    let count = u32::from_le_bytes(count_raw.try_into().expect("4 bytes")) as usize;
    let body = decompress_payload(&bytes[12..])?;
    let mut pos = 0usize;
    let mut records = Vec::with_capacity(count.min(4096));
    for _ in 0..count {
        let record = crate::read_record(&body, &mut pos)
            .map_err(|err| ReplError::BadBatch(err.to_string()))?;
        records.push(record);
    }
    if pos != body.len() {
        return Err(ReplError::BadBatch("trailing bytes after batch".to_string()));
    }
    Ok(records)
}

/// Encode the coalesced latest state per uuid for `records`, tombstone included.
pub fn encode_coalesced_batch(
    records: &[ChangeRecord],
    codec: &BatchCodec,
) -> Result<Vec<u8>, ReplError> {
    encode_batch(&coalesce_records(records), codec)
}

/// Select the next outbox push records: up to `max_records` pending
/// (coalesced per uuid by the outbox) within an approximate raw byte budget.
pub fn select_outbox_batch(
    outbox: &Outbox,
    max_records: usize,
    max_bytes: usize,
) -> Vec<ChangeRecord> {
    let mut chosen = Vec::new();
    let mut raw_bytes = 0usize;
    for record in outbox.peek_batch(max_records.max(1)) {
        let size = record.uuid.len() + record.payload.len() + record.hlc.node.len() + 64;
        if !chosen.is_empty() && raw_bytes + size > max_bytes {
            break;
        }
        raw_bytes += size;
        chosen.push(record);
    }
    chosen
}

/// Encode the next outbox push batch (up to `max_records`, bounded by an
/// approximate raw byte budget) and return the bytes with the records it
/// covers, so the caller can ack exactly those after the push succeeds.
pub fn encode_outbox_batch(
    outbox: &Outbox,
    max_records: usize,
    max_bytes: usize,
    codec: &BatchCodec,
) -> Result<(Vec<u8>, Vec<ChangeRecord>), ReplError> {
    let chosen = select_outbox_batch(outbox, max_records, max_bytes);
    let encoded = encode_batch(&chosen, codec)?;
    Ok((encoded, chosen))
}

impl Outbox {
    /// Serialize the pending queue into the compressed batch container
    /// (the durable leaf outbox segment).
    pub fn serialize_compressed(&self, codec: &BatchCodec) -> Result<Vec<u8>, ReplError> {
        encode_batch(&self.records(), codec)
    }

    /// Parse a compressed outbox segment written by
    /// [`Outbox::serialize_compressed`].
    pub fn deserialize_compressed(bytes: &[u8]) -> Result<Self, ReplError> {
        let mut outbox = Outbox::new();
        for record in decode_batch(bytes)? {
            outbox.append(record);
        }
        Ok(outbox)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ChangeKind, Hlc};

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
    fn batch_round_trip_raw_and_compressed() {
        let mut records = vec![rec("u1", 1, 100, &"row data ".repeat(80))];
        for i in 2..12 {
            records.push(rec(&format!("u{}", i), 1, 100 + i, &"appointment payload ".repeat(64)));
        }
        for codec in [BatchCodec::none(), BatchCodec::fast(), BatchCodec::zstd(1)] {
            let bytes = encode_batch(&records, &codec).unwrap();
            let back = decode_batch(&bytes).unwrap();
            assert_eq!(back, records, "round trip with {:?}", codec);
        }
        let raw = encode_batch(&records, &BatchCodec::none()).unwrap();
        let compressed = encode_batch(&records, &BatchCodec::fast()).unwrap();
        assert!(
            compressed.len() < raw.len(),
            "compressible batch shrinks ({} < {})",
            compressed.len(),
            raw.len()
        );
        // Compressed frame header records the codec used.
        assert_eq!(compressed[12], CodecId::Lz4.as_u8());
        assert_eq!(raw[12], CodecId::None.as_u8());
    }

    #[test]
    fn incompressible_batch_stays_raw() {
        // Pseudo-random bytes cannot meet the 12.5% threshold, so the batch
        // stays a raw frame (the codec decision is threshold-gated).
        let mut payload = Vec::with_capacity(4096);
        let mut x: u64 = 0x9e37_79b9_7f4a_7c15;
        for _ in 0..4096 {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            payload.push((x & 0xff) as u8);
        }
        let records = vec![ChangeRecord {
            payload,
            ..rec("u1", 1, 100, "")
        }];
        let bytes = encode_batch(&records, &BatchCodec::fast()).unwrap();
        assert_eq!(bytes[12], CodecId::None.as_u8());
        assert_eq!(decode_batch(&bytes).unwrap(), records);
    }

    #[test]
    fn corrupt_batches_are_rejected() {
        let records = vec![rec("u1", 1, 100, "v1")];
        let bytes = encode_batch(&records, &BatchCodec::fast()).unwrap();
        assert_eq!(decode_batch(b"nope").unwrap_err().code(), "REPL_BAD_BATCH");
        assert_eq!(
            decode_batch(&bytes[..10]).unwrap_err().code(),
            "REPL_BAD_BATCH"
        );
        let mut truncated = bytes.clone();
        truncated.pop();
        assert_eq!(
            decode_batch(&truncated).unwrap_err().code(),
            "REPL_BAD_BATCH"
        );
    }

    #[test]
    fn coalesce_keeps_latest_and_tombstone_per_uuid() {
        let records = vec![
            rec("u1", 1, 100, "v1"),
            rec("u1", 2, 200, "v2"),
            rec("u2", 1, 150, "x"),
            rec("u3", 1, 160, "gone"),
            del("u3", 2, 260),
        ];
        let kept = coalesce_records(&records);
        assert_eq!(kept.len(), 3);
        let u1 = kept.iter().find(|r| r.uuid == "u1").unwrap();
        assert_eq!(u1.payload, b"v2");
        assert_eq!(u1.revision, 2);
        let u3 = kept.iter().find(|r| r.uuid == "u3").unwrap();
        assert!(u3.is_delete());
        assert_eq!(u3.revision, 2);
    }

    #[test]
    fn compressed_outbox_round_trip_and_coalesce() {
        let mut outbox = Outbox::new();
        assert!(outbox.append(rec("u1", 1, 100, &"first ".repeat(60))));
        assert!(outbox.append(rec("u1", 2, 200, &"second ".repeat(60))));
        assert!(outbox.append(rec("u2", 1, 150, "x")));
        let bytes = outbox.serialize_compressed(&BatchCodec::fast()).unwrap();
        let restored = Outbox::deserialize_compressed(&bytes).unwrap();
        assert_eq!(restored.pending(), 2);
        let records = restored.records();
        assert_eq!(records[0].uuid, "u1");
        assert_eq!(records[0].revision, 2);
        assert_eq!(records[0].payload, "second ".repeat(60).as_bytes());
        assert_eq!(records[1].uuid, "u2");
    }

    #[test]
    fn outbox_batch_respects_bounds() {
        let mut outbox = Outbox::new();
        for i in 1..=6 {
            outbox.append(rec(&format!("u{}", i), 1, 100 + i, &"payload ".repeat(20)));
        }
        let (bytes, chosen) = encode_outbox_batch(&outbox, 3, 1024 * 1024, &BatchCodec::fast()).unwrap();
        assert_eq!(chosen.len(), 3);
        assert_eq!(decode_batch(&bytes).unwrap(), chosen);
        let (_, tiny) = encode_outbox_batch(&outbox, 6, 1, &BatchCodec::none()).unwrap();
        assert_eq!(tiny.len(), 1, "always at least one record");
    }

    #[test]
    fn outbox_ack_records_keeps_newer_edit() {
        let mut outbox = Outbox::new();
        outbox.append(rec("u1", 1, 100, "v1"));
        outbox.append(rec("u2", 1, 100, "x"));
        // Push carried u1@1; meanwhile u1 was edited to revision 2.
        outbox.append(rec("u1", 2, 200, "v2"));
        let acked = outbox.ack_records(&[rec("u1", 1, 100, "v1"), rec("u2", 1, 100, "x")]);
        assert_eq!(acked, 1, "u2 acked; u1 keeps the newer pending edit");
        assert_eq!(outbox.pending(), 1);
        assert_eq!(outbox.records()[0].revision, 2);
        let rest = outbox.ack_records(&[rec("u1", 2, 200, "v2")]);
        assert_eq!(rest, 1);
        assert!(outbox.is_empty());
    }
}
