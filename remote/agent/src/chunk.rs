//! The `JRC1` chunk envelope from `docs/remote-desktop-protocol.md` §10.3.
//!
//! Every logical message — JSON (§2–§6) or one Motion JPEG frame (§3) — is
//! carried as one or more binary chunks of at most 16 384 payload bytes. The
//! 13-byte header is magic `JRC1`, a kind byte, the logical message id, the
//! 0-based part index and the total part count, all little-endian where they
//! are wider than one byte.
//!
//! The sender numbers logical messages in one sequence across both kinds so two
//! messages in flight never share an id. The receiver keys reassembly by
//! (`kind`, `msg`), drops a message whose chunks disagree about `parts`, and
//! abandons an incomplete older message when a newer id of the same kind
//! starts.

pub const MAGIC: [u8; 4] = *b"JRC1";
pub const HEADER_LEN: usize = 13;
/// The most payload bytes one chunk may carry.
pub const MAX_CHUNK_PAYLOAD: usize = 16_384;
/// The most chunks one logical message may use (§10.3 `parts` is `1..1024`).
pub const MAX_PARTS: usize = 1_024;

/// The logical message kind in the header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Kind {
    /// UTF-8 JSON, one §2–§6 message.
    Json = 0,
    /// Exactly one §3 Motion JPEG frame.
    Picture = 1,
    /// One webcam frame: a `JCAM` header followed by an independent JPEG.
    Camera = 2,
}

impl Kind {
    pub fn as_u8(self) -> u8 {
        self as u8
    }

    pub fn from_u8(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::Json),
            1 => Some(Self::Picture),
            2 => Some(Self::Camera),
            _ => None,
        }
    }

    fn index(self) -> usize {
        self as usize
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChunkError {
    /// A chunk shorter than the 13-byte header.
    TooShort,
    /// The first four bytes are not `JRC1`.
    BadMagic,
    /// The kind byte is neither 0 nor 1.
    UnknownKind(u8),
    /// A chunk carried no payload; §10.3 requires `1..=16384` bytes.
    EmptyPayload,
    /// A chunk carried more than 16 384 payload bytes.
    PayloadTooLarge(usize),
    /// An encoder was asked to send an empty logical message.
    EmptyMessage,
    /// A message needs more than 1024 chunks.
    TooManyParts(usize),
    /// `parts` was zero.
    ZeroParts,
    /// `part` was not smaller than `parts`.
    PartOutOfRange { part: u16, parts: u16 },
    /// A later chunk of the same message disagreed about `parts`.
    PartsMismatch { expected: u16, got: u16 },
}

impl std::fmt::Display for ChunkError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::TooShort => write!(f, "chunk is shorter than {HEADER_LEN} bytes"),
            Self::BadMagic => write!(f, "chunk magic is not JRC1"),
            Self::UnknownKind(kind) => write!(f, "unknown chunk kind {kind}"),
            Self::EmptyPayload => write!(f, "chunk payload is empty"),
            Self::PayloadTooLarge(len) => {
                write!(
                    f,
                    "chunk payload is {len} bytes; the cap is {MAX_CHUNK_PAYLOAD}"
                )
            }
            Self::EmptyMessage => write!(f, "a logical message cannot be empty"),
            Self::TooManyParts(parts) => {
                write!(f, "message needs {parts} parts; the cap is {MAX_PARTS}")
            }
            Self::ZeroParts => write!(f, "parts is zero"),
            Self::PartOutOfRange { part, parts } => {
                write!(f, "part {part} is not below parts {parts}")
            }
            Self::PartsMismatch { expected, got } => {
                write!(f, "parts changed from {expected} to {got}")
            }
        }
    }
}

impl std::error::Error for ChunkError {}

/// Encode one logical message as its ordered chunks.
///
/// `msg` is the sender's message id; callers that need the strictly increasing
/// sequence across both kinds can use [`Encoder`].
pub fn encode(kind: Kind, msg: u32, payload: &[u8]) -> Result<Vec<Vec<u8>>, ChunkError> {
    if payload.is_empty() {
        return Err(ChunkError::EmptyMessage);
    }

    let count = payload.len().div_ceil(MAX_CHUNK_PAYLOAD);
    if count > MAX_PARTS {
        return Err(ChunkError::TooManyParts(count));
    }
    let parts = count as u16;

    let mut chunks = Vec::with_capacity(count);
    for (index, slice) in payload.chunks(MAX_CHUNK_PAYLOAD).enumerate() {
        let mut chunk = Vec::with_capacity(HEADER_LEN + slice.len());
        chunk.extend_from_slice(&MAGIC);
        chunk.push(kind.as_u8());
        chunk.extend_from_slice(&msg.to_le_bytes());
        chunk.extend_from_slice(&(index as u16).to_le_bytes());
        chunk.extend_from_slice(&parts.to_le_bytes());
        chunk.extend_from_slice(slice);
        chunks.push(chunk);
    }
    Ok(chunks)
}

/// A sender-side message id counter shared by JSON and pictures.
#[derive(Debug, Clone)]
pub struct Encoder {
    next: u32,
}

impl Default for Encoder {
    fn default() -> Self {
        Self::new()
    }
}

impl Encoder {
    pub fn new() -> Self {
        Self { next: 0 }
    }

    /// A counter positioned at `msg` (useful for tests and resumed senders).
    pub fn starting_at(msg: u32) -> Self {
        Self { next: msg }
    }

    /// Encode `payload` with the next id and advance the counter.
    pub fn message(
        &mut self,
        kind: Kind,
        payload: &[u8],
    ) -> Result<(u32, Vec<Vec<u8>>), ChunkError> {
        let msg = self.next;
        let chunks = encode(kind, msg, payload)?;
        self.next = self.next.wrapping_add(1);
        Ok((msg, chunks))
    }
}

/// One completed logical message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Message {
    pub kind: Kind,
    pub msg: u32,
    pub payload: Vec<u8>,
}

#[derive(Debug)]
struct Pending {
    parts: u16,
    received: usize,
    payload: Vec<Option<Vec<u8>>>,
}

/// Receiver-side reassembly keyed by (`kind`, `msg`).
#[derive(Debug, Default)]
pub struct Reassembler {
    pending: [Option<Pending>; 3],
    newest: [Option<u32>; 3],
    /// A message id whose chunks are ignored after a framing rule failed.
    poisoned: [Option<u32>; 3],
}

impl Reassembler {
    pub fn new() -> Self {
        Self::default()
    }

    /// Feed one binary data-channel message.
    ///
    /// Returns `Ok(Some(message))` when that chunk completed a logical message,
    /// `Ok(None)` for a chunk that was accepted but did not complete one (or a
    /// duplicate or already-superseded chunk), and `Err` when the chunk broke a
    /// framing rule. A framing error poisons the affected message id; the rest
    /// of its chunks are ignored until a newer id arrives.
    pub fn push(&mut self, chunk: &[u8]) -> Result<Option<Message>, ChunkError> {
        if chunk.len() < HEADER_LEN {
            return Err(ChunkError::TooShort);
        }
        if chunk[0..4] != MAGIC {
            return Err(ChunkError::BadMagic);
        }

        let kind = Kind::from_u8(chunk[4]).ok_or(ChunkError::UnknownKind(chunk[4]))?;
        let msg = u32::from_le_bytes(chunk[5..9].try_into().expect("4 bytes"));
        let part = u16::from_le_bytes(chunk[9..11].try_into().expect("2 bytes"));
        let parts = u16::from_le_bytes(chunk[11..13].try_into().expect("2 bytes"));
        let payload = &chunk[HEADER_LEN..];
        let slot = kind.index();

        if payload.is_empty() {
            self.poison(slot, msg);
            return Err(ChunkError::EmptyPayload);
        }
        if payload.len() > MAX_CHUNK_PAYLOAD {
            self.poison(slot, msg);
            return Err(ChunkError::PayloadTooLarge(payload.len()));
        }
        if parts == 0 {
            self.poison(slot, msg);
            return Err(ChunkError::ZeroParts);
        }
        if usize::from(parts) > MAX_PARTS {
            self.poison(slot, msg);
            return Err(ChunkError::TooManyParts(usize::from(parts)));
        }
        if part >= parts {
            self.poison(slot, msg);
            return Err(ChunkError::PartOutOfRange { part, parts });
        }

        match self.newest[slot] {
            Some(current) if msg == current => {}
            Some(current) if is_newer(msg, current) => {
                // A newer message of this kind abandons an incomplete older one.
                self.pending[slot] = None;
                self.newest[slot] = Some(msg);
                if self.poisoned[slot] != Some(msg) {
                    self.poisoned[slot] = None;
                }
            }
            Some(_) => return Ok(None),
            None => self.newest[slot] = Some(msg),
        }

        if self.poisoned[slot] == Some(msg) {
            return Ok(None);
        }

        let expected = self.pending[slot].as_ref().map(|pending| pending.parts);
        if let Some(expected) = expected {
            if expected != parts {
                self.poison(slot, msg);
                return Err(ChunkError::PartsMismatch {
                    expected,
                    got: parts,
                });
            }
        }

        let pending = match &mut self.pending[slot] {
            Some(pending) => pending,
            None => {
                self.pending[slot] = Some(Pending {
                    parts,
                    received: 0,
                    payload: vec![None; usize::from(parts)],
                });
                self.pending[slot].as_mut().expect("just inserted")
            }
        };

        let index = usize::from(part);
        if pending.payload[index].is_some() {
            // A duplicate part costs nothing and must not double-count.
            return Ok(None);
        }
        pending.payload[index] = Some(payload.to_vec());
        pending.received += 1;

        if pending.received != usize::from(pending.parts) {
            return Ok(None);
        }

        let done = self.pending[slot].take().expect("pending message");
        let mut assembled = Vec::with_capacity(MAX_CHUNK_PAYLOAD * usize::from(done.parts));
        for slice in done.payload {
            // Every slot is filled: `received == parts` and parts are unique.
            match slice {
                Some(slice) => assembled.extend_from_slice(&slice),
                None => return Ok(None),
            }
        }

        Ok(Some(Message {
            kind,
            msg,
            payload: assembled,
        }))
    }

    fn poison(&mut self, slot: usize, msg: u32) {
        self.pending[slot] = None;
        self.poisoned[slot] = Some(msg);
    }
}

/// Serial-number comparison for the wrapping `u32` message id.
fn is_newer(candidate: u32, current: u32) -> bool {
    candidate != current && candidate.wrapping_sub(current) < (1u32 << 31)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_single_chunk_matches_the_conformance_vector() {
        let payload = br#"{"type":"welcome""#;
        let chunks = encode(Kind::Json, 7, payload).expect("encode");
        assert_eq!(chunks.len(), 1);
        let chunk = &chunks[0];
        assert_eq!(
            &chunk[..HEADER_LEN],
            &[
                0x4A, 0x52, 0x43, 0x31, // magic JRC1
                0x00, // kind JSON
                0x07, 0x00, 0x00, 0x00, // msg 7
                0x00, 0x00, // part 0
                0x01, 0x00, // parts 1
            ],
            "the §10.4 JSON header"
        );
        assert_eq!(
            &chunk[HEADER_LEN..],
            payload,
            "payload begins {{\"type\":\"welcome\""
        );
    }

    #[test]
    fn picture_two_parts_matches_the_conformance_vector() {
        let mut payload = vec![0x44, 0x49, 0x56, 0x4D]; // DIVM §3 magic
        payload.resize(MAX_CHUNK_PAYLOAD + 4, 0x00);
        let chunks = encode(Kind::Picture, 8, &payload).expect("encode");
        assert_eq!(chunks.len(), 2);
        assert_eq!(
            &chunks[0][..HEADER_LEN],
            &[
                0x4A, 0x52, 0x43, 0x31, // magic JRC1
                0x01, // kind picture
                0x08, 0x00, 0x00, 0x00, // msg 8
                0x00, 0x00, // part 0
                0x02, 0x00, // parts 2
            ],
            "the §10.4 picture header"
        );
        assert_eq!(
            &chunks[0][HEADER_LEN..HEADER_LEN + 4],
            &[0x44, 0x49, 0x56, 0x4D],
            "the frame's DIVM magic is the first payload byte"
        );
        assert_eq!(&chunks[1][9..11], &[0x01, 0x00], "part 1");
        assert_eq!(
            chunks[1].len(),
            HEADER_LEN + (payload.len() - MAX_CHUNK_PAYLOAD)
        );
    }

    #[test]
    fn a_message_over_one_chunk_round_trips() {
        let payload: Vec<u8> = (0..(MAX_CHUNK_PAYLOAD * 3 + 17))
            .map(|index| (index % 251) as u8)
            .collect();
        let chunks = encode(Kind::Picture, 41, &payload).expect("encode");
        assert_eq!(chunks.len(), 4);

        let mut reassembler = Reassembler::new();
        let mut done = None;
        for chunk in &chunks {
            if let Some(message) = reassembler.push(chunk).expect("chunk") {
                done = Some(message);
            }
        }
        let message = done.expect("a completed message");
        assert_eq!(message.kind, Kind::Picture);
        assert_eq!(message.msg, 41);
        assert_eq!(message.payload, payload);
    }

    #[test]
    fn out_of_order_parts_reassemble_and_duplicates_are_ignored() {
        let payload: Vec<u8> = (0..(MAX_CHUNK_PAYLOAD + 1))
            .map(|index| index as u8)
            .collect();
        let chunks = encode(Kind::Json, 3, &payload).expect("encode");
        let mut reassembler = Reassembler::new();
        assert!(reassembler.push(&chunks[1]).expect("part 1").is_none());
        assert!(reassembler.push(&chunks[1]).expect("duplicate").is_none());
        let message = reassembler
            .push(&chunks[0])
            .expect("part 0")
            .expect("completed");
        assert_eq!(message.payload, payload);
    }

    #[test]
    fn a_newer_message_abandons_an_incomplete_older_one() {
        let big = vec![0xAB; MAX_CHUNK_PAYLOAD + 1];
        let first = encode(Kind::Json, 10, &big).expect("first");
        let second = encode(Kind::Json, 11, b"{\"type\":\"ack\"}").expect("second");

        let mut reassembler = Reassembler::new();
        assert!(reassembler.push(&first[0]).expect("first part").is_none());
        let message = reassembler
            .push(&second[0])
            .expect("newer")
            .expect("completed");
        assert_eq!(message.msg, 11);

        // A late chunk from the abandoned id is ignored, not resurrected.
        assert!(reassembler.push(&first[1]).expect("late").is_none());
    }

    #[test]
    fn a_message_is_poisoned_until_a_newer_id_arrives() {
        let payload = vec![0x22; MAX_CHUNK_PAYLOAD + 1];
        let chunks = encode(Kind::Json, 20, &payload).expect("encode");
        let mut reassembler = Reassembler::new();
        assert!(reassembler.push(&chunks[0]).expect("part 0").is_none());

        // Re-declare the same id with a different part count.
        let mut bad = chunks[1].clone();
        bad[11..13].copy_from_slice(&3u16.to_le_bytes());
        assert_eq!(
            reassembler.push(&bad),
            Err(ChunkError::PartsMismatch {
                expected: 2,
                got: 3
            })
        );
        // The remaining original chunk cannot complete the poisoned message.
        assert!(reassembler.push(&chunks[1]).expect("ignored").is_none());

        let next = encode(Kind::Json, 21, b"{\"type\":\"stop\"}").expect("next");
        let message = reassembler
            .push(&next[0])
            .expect("next")
            .expect("completed");
        assert_eq!(message.msg, 21);
    }

    #[test]
    fn framing_rules_are_rejected() {
        let chunk = encode(Kind::Json, 1, b"{}").expect("encode").remove(0);

        let mut short = chunk.clone();
        short.truncate(HEADER_LEN - 1);
        assert_eq!(Reassembler::new().push(&short), Err(ChunkError::TooShort));

        let mut bad_magic = chunk.clone();
        bad_magic[0] = b'X';
        assert_eq!(
            Reassembler::new().push(&bad_magic),
            Err(ChunkError::BadMagic)
        );

        let mut unknown = chunk.clone();
        unknown[4] = 3;
        assert_eq!(
            Reassembler::new().push(&unknown),
            Err(ChunkError::UnknownKind(3))
        );

        let mut empty = chunk.clone();
        empty.truncate(HEADER_LEN);
        assert_eq!(
            Reassembler::new().push(&empty),
            Err(ChunkError::EmptyPayload)
        );

        let mut oversized = chunk.clone();
        oversized.truncate(HEADER_LEN);
        oversized.extend_from_slice(&vec![0u8; MAX_CHUNK_PAYLOAD + 1]);
        assert_eq!(
            Reassembler::new().push(&oversized),
            Err(ChunkError::PayloadTooLarge(MAX_CHUNK_PAYLOAD + 1))
        );

        let mut zero_parts = chunk.clone();
        zero_parts[11..13].copy_from_slice(&0u16.to_le_bytes());
        assert_eq!(
            Reassembler::new().push(&zero_parts),
            Err(ChunkError::ZeroParts)
        );

        let mut too_many = chunk.clone();
        too_many[11..13].copy_from_slice(&(MAX_PARTS as u16 + 1).to_le_bytes());
        assert_eq!(
            Reassembler::new().push(&too_many),
            Err(ChunkError::TooManyParts(MAX_PARTS + 1))
        );

        let mut out_of_range = chunk.clone();
        out_of_range[9..11].copy_from_slice(&1u16.to_le_bytes());
        assert_eq!(
            Reassembler::new().push(&out_of_range),
            Err(ChunkError::PartOutOfRange { part: 1, parts: 1 })
        );

        assert_eq!(encode(Kind::Json, 1, &[]), Err(ChunkError::EmptyMessage));
    }

    #[test]
    fn the_encoder_numbers_both_kinds_from_one_sequence() {
        let mut encoder = Encoder::starting_at(7);
        let (json_msg, _) = encoder.message(Kind::Json, b"{}").expect("json");
        let (picture_msg, _) = encoder.message(Kind::Picture, b"x").expect("picture");
        let (next_json, _) = encoder.message(Kind::Json, b"[]").expect("json");
        assert_eq!((json_msg, picture_msg, next_json), (7, 8, 9));
    }
}
