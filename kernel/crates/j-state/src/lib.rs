//! J writable state-partition journal (docs/j-kernel.md parallel slice 2b).
//!
//! The kernel exposes the state partition as a block device; this crate is the
//! append-only commit journal over that device: block 0 is the superblock (the
//! atomic commit point), blocks 1.. are fixed one-block commit records with a
//! sequence number, payload length and FNV-1a record and payload checksums.
//! Recovery replays the committed records in sequence order and ignores every
//! block past the superblock's committed region, so a torn or uncommitted tail
//! from a power cut is discarded.
//!
//! The library is no_std and allocates nothing: a payload is bounded by
//! `MAX_PAYLOAD` so one commit record always fits one block.
#![cfg_attr(not(test), no_std)]

use j_block::{BlockDevice, BLOCK_SIZE};

/// Superblock magic.
pub const MAGIC: [u8; 8] = *b"JSTATE1\0";
/// Journal format version.
pub const VERSION: u32 = 1;
/// Bytes at the start of block 0 used by the superblock.
pub const SUPERBLOCK_SIZE: usize = 44;
/// Commit-record magic.
pub const RECORD_MAGIC: [u8; 4] = *b"JREC";
/// Bytes at the start of a record block used by the record header.
pub const RECORD_HEADER_SIZE: usize = 32;
/// Largest payload one commit record can carry (one block minus its header).
pub const MAX_PAYLOAD: usize = BLOCK_SIZE - RECORD_HEADER_SIZE;

/// A bounded journal failure.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StateError {
    /// The superblock or record magic does not match.
    BadMagic,
    /// The superblock version is not `VERSION`.
    BadVersion,
    /// The superblock block size is not `BLOCK_SIZE`.
    BadBlockSize,
    /// A superblock, record header or payload checksum did not match.
    BadChecksum,
    /// A record sequence or the header's last sequence/count is inconsistent.
    BadSequence,
    /// The committed region runs past the device or a record is malformed.
    OutOfRange,
    /// The payload is larger than `MAX_PAYLOAD`.
    TooLarge,
    /// No free block remains after the committed region.
    NoSpace,
    /// The block device refused a read or write.
    Io,
}

impl StateError {
    /// Stable short code for kernel log lines.
    pub fn code(self) -> &'static str {
        match self {
            StateError::BadMagic => "JSTATE_BAD_MAGIC",
            StateError::BadVersion => "JSTATE_BAD_VERSION",
            StateError::BadBlockSize => "JSTATE_BAD_BLOCK_SIZE",
            StateError::BadChecksum => "JSTATE_BAD_CHECKSUM",
            StateError::BadSequence => "JSTATE_BAD_SEQUENCE",
            StateError::OutOfRange => "JSTATE_OUT_OF_RANGE",
            StateError::TooLarge => "JSTATE_TOO_LARGE",
            StateError::NoSpace => "JSTATE_NO_SPACE",
            StateError::Io => "JSTATE_IO",
        }
    }
}

/// The decoded superblock (the commit point of the journal).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Header {
    /// Committed record blocks after block 0.
    pub committed_blocks: u64,
    /// Sequence number of the last committed record (0 when empty).
    pub last_sequence: u64,
    /// Number of committed records.
    pub record_count: u64,
}

/// What recovery replayed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Recovery {
    /// The superblock at the start of recovery.
    pub header: Header,
    /// Number of replayed records.
    pub replayed: u64,
    /// Device blocks past the committed region that were ignored.
    pub discarded_blocks: u64,
}

/// FNV-1a 32-bit checksum (the seed filesystem uses the same function).
pub fn checksum(bytes: &[u8]) -> u32 {
    let mut hash: u32 = 2_166_136_261;
    let mut i = 0;
    while i < bytes.len() {
        hash ^= bytes[i] as u32;
        hash = hash.wrapping_mul(16_777_619);
        i += 1;
    }
    hash
}

fn le_u32(bytes: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]])
}

fn le_u64(bytes: &[u8], at: usize) -> u64 {
    u64::from_le_bytes([
        bytes[at],
        bytes[at + 1],
        bytes[at + 2],
        bytes[at + 3],
        bytes[at + 4],
        bytes[at + 5],
        bytes[at + 6],
        bytes[at + 7],
    ])
}

fn read_header(device: &mut dyn BlockDevice) -> Result<Header, StateError> {
    let mut block = [0u8; BLOCK_SIZE];
    device.read_block(0, &mut block).map_err(|_| StateError::Io)?;
    if block[0..8] != MAGIC {
        return Err(StateError::BadMagic);
    }
    if le_u32(&block, 8) != VERSION {
        return Err(StateError::BadVersion);
    }
    if le_u32(&block, 12) as usize != BLOCK_SIZE {
        return Err(StateError::BadBlockSize);
    }
    if le_u32(&block, 40) != checksum(&block[0..40]) {
        return Err(StateError::BadChecksum);
    }
    let committed_blocks = le_u64(&block, 16);
    let last_sequence = le_u64(&block, 24);
    let record_count = le_u64(&block, 32);
    let available = device.block_count().saturating_sub(1) as u64;
    if committed_blocks > available {
        return Err(StateError::OutOfRange);
    }
    Ok(Header { committed_blocks, last_sequence, record_count })
}

fn write_header(device: &mut dyn BlockDevice, header: Header) -> Result<(), StateError> {
    let mut block = [0u8; BLOCK_SIZE];
    block[0..8].copy_from_slice(&MAGIC);
    block[8..12].copy_from_slice(&VERSION.to_le_bytes());
    block[12..16].copy_from_slice(&(BLOCK_SIZE as u32).to_le_bytes());
    block[16..24].copy_from_slice(&header.committed_blocks.to_le_bytes());
    block[24..32].copy_from_slice(&header.last_sequence.to_le_bytes());
    block[32..40].copy_from_slice(&header.record_count.to_le_bytes());
    let crc = checksum(&block[0..40]);
    block[40..44].copy_from_slice(&crc.to_le_bytes());
    device.write_block(0, &block).map_err(|_| StateError::Io)
}

/// Format the state partition: write an empty committed superblock to block 0.
pub fn format(device: &mut dyn BlockDevice) -> Result<Header, StateError> {
    if device.block_count() == 0 {
        return Err(StateError::NoSpace);
    }
    let header = Header { committed_blocks: 0, last_sequence: 0, record_count: 0 };
    write_header(device, header)?;
    Ok(header)
}

/// Read the committed superblock.
pub fn header(device: &mut dyn BlockDevice) -> Result<Header, StateError> {
    read_header(device)
}

fn build_record(sequence: u64, payload: &[u8]) -> Result<[u8; BLOCK_SIZE], StateError> {
    if payload.len() > MAX_PAYLOAD {
        return Err(StateError::TooLarge);
    }
    let mut block = [0u8; BLOCK_SIZE];
    block[0..4].copy_from_slice(&RECORD_MAGIC);
    block[4] = 1;
    block[8..16].copy_from_slice(&sequence.to_le_bytes());
    block[16..20].copy_from_slice(&1u32.to_le_bytes());
    block[20..24].copy_from_slice(&(payload.len() as u32).to_le_bytes());
    block[24..28].copy_from_slice(&checksum(payload).to_le_bytes());
    let header_crc = checksum(&block[0..28]);
    block[28..32].copy_from_slice(&header_crc.to_le_bytes());
    block[RECORD_HEADER_SIZE..RECORD_HEADER_SIZE + payload.len()].copy_from_slice(payload);
    Ok(block)
}

fn parse_record<'a>(
    block: &'a [u8; BLOCK_SIZE],
    expected_sequence: u64,
) -> Result<(&'a [u8], u64), StateError> {
    if block[0..4] != RECORD_MAGIC {
        return Err(StateError::BadMagic);
    }
    if le_u32(block, 28) != checksum(&block[0..28]) {
        return Err(StateError::BadChecksum);
    }
    let sequence = le_u64(block, 8);
    if le_u32(block, 16) != 1 {
        return Err(StateError::OutOfRange);
    }
    if sequence != expected_sequence {
        return Err(StateError::BadSequence);
    }
    let len = le_u32(block, 20) as usize;
    if len > MAX_PAYLOAD {
        return Err(StateError::OutOfRange);
    }
    let payload = &block[RECORD_HEADER_SIZE..RECORD_HEADER_SIZE + len];
    if le_u32(block, 24) != checksum(payload) {
        return Err(StateError::BadChecksum);
    }
    Ok((payload, sequence))
}

/// Append one commit record: write its block after the committed region, then
/// write the superblock as the atomic commit point. A power cut before the
/// superblock write leaves the record block as an uncommitted tail that
/// recovery ignores. Returns the new sequence number.
pub fn append(device: &mut dyn BlockDevice, payload: &[u8]) -> Result<u64, StateError> {
    if payload.len() > MAX_PAYLOAD {
        return Err(StateError::TooLarge);
    }
    let current = read_header(device)?;
    let next_block = current
        .committed_blocks
        .checked_add(1)
        .ok_or(StateError::OutOfRange)?;
    let available = device.block_count().saturating_sub(1) as u64;
    if next_block > available {
        return Err(StateError::NoSpace);
    }
    let sequence = current
        .last_sequence
        .checked_add(1)
        .ok_or(StateError::TooLarge)?;
    let record = build_record(sequence, payload)?;
    device
        .write_block(next_block as usize, &record)
        .map_err(|_| StateError::Io)?;
    let header = Header {
        committed_blocks: next_block,
        last_sequence: sequence,
        record_count: current.record_count.saturating_add(1),
    };
    write_header(device, header)?;
    Ok(sequence)
}

/// Replay the committed records in sequence order through `visit(sequence,
/// payload)`. Blocks past the superblock's committed region are ignored and
/// counted in `Recovery::discarded_blocks`. A bad committed record (magic,
/// header/payload checksum, sequence or header/superblock inconsistency) is
/// refused with `StateError`.
pub fn recover<F>(device: &mut dyn BlockDevice, mut visit: F) -> Result<Recovery, StateError>
where
    F: FnMut(u64, &[u8]),
{
    let current = read_header(device)?;
    let total = device.block_count() as u64;
    let end = 1u64.saturating_add(current.committed_blocks);
    let mut sequence = 0u64;
    let mut replayed = 0u64;
    let mut block_index = 1u64;
    while block_index < end {
        let mut block = [0u8; BLOCK_SIZE];
        device
            .read_block(block_index as usize, &mut block)
            .map_err(|_| StateError::Io)?;
        let expected = sequence
            .checked_add(1)
            .ok_or(StateError::BadSequence)?;
        let (payload, seq) = parse_record(&block, expected)?;
        visit(seq, payload);
        sequence = seq;
        replayed += 1;
        block_index += 1;
    }
    if sequence != current.last_sequence || replayed != current.record_count {
        return Err(StateError::BadSequence);
    }
    let discarded_blocks = total.saturating_sub(end);
    Ok(Recovery { header: current, replayed, discarded_blocks })
}

#[cfg(test)]
mod tests {
    use super::*;
    use j_block::{BlockError, MemBlockDevice};

    fn image(blocks: usize) -> Vec<u8> {
        vec![0u8; blocks * BLOCK_SIZE]
    }

    fn format_into(image: &mut [u8]) {
        let mut device = MemBlockDevice::new(image).unwrap();
        format(&mut device).unwrap();
    }

    fn append_into(image: &mut [u8], payload: &[u8]) -> Result<u64, StateError> {
        let mut device = MemBlockDevice::new(image).unwrap();
        append(&mut device, payload)
    }

    fn replay(image: &mut [u8]) -> Result<(Recovery, Vec<(u64, Vec<u8>)>), StateError> {
        let mut device = MemBlockDevice::new(image).unwrap();
        let mut seen = Vec::new();
        let recovery = recover(&mut device, |seq, payload| {
            seen.push((seq, payload.to_vec()));
        })?;
        Ok((recovery, seen))
    }

    #[test]
    fn format_writes_an_empty_committed_header() {
        let mut buf = image(4);
        format_into(&mut buf);
        let mut device = MemBlockDevice::new(&mut buf).unwrap();
        let header = header(&mut device).unwrap();
        assert_eq!(
            header,
            Header { committed_blocks: 0, last_sequence: 0, record_count: 0 }
        );
        drop(device);
        let (recovery, seen) = replay(&mut buf).unwrap();
        assert_eq!(recovery.replayed, 0);
        assert!(seen.is_empty());
        assert_eq!(recovery.discarded_blocks, 3);
    }

    #[test]
    fn append_commits_sequential_records_and_replay_reads_them() {
        let mut buf = image(5);
        format_into(&mut buf);
        assert_eq!(append_into(&mut buf, b"first").unwrap(), 1);
        assert_eq!(append_into(&mut buf, b"typed {\"samples\":3}").unwrap(), 2);
        assert_eq!(append_into(&mut buf, b"third").unwrap(), 3);
        let mut device = MemBlockDevice::new(&mut buf).unwrap();
        assert_eq!(
            header(&mut device).unwrap(),
            Header { committed_blocks: 3, last_sequence: 3, record_count: 3 }
        );
        drop(device);
        let (recovery, seen) = replay(&mut buf).unwrap();
        assert_eq!(recovery.replayed, 3);
        assert_eq!(recovery.discarded_blocks, 1);
        assert_eq!(seen[0], (1, b"first".to_vec()));
        assert_eq!(seen[1], (2, b"typed {\"samples\":3}".to_vec()));
        assert_eq!(seen[2], (3, b"third".to_vec()));
    }

    #[test]
    fn append_refuses_oversize_payload_and_full_device() {
        let mut buf = image(3);
        format_into(&mut buf);
        let oversize = vec![0u8; MAX_PAYLOAD + 1];
        assert_eq!(append_into(&mut buf, &oversize), Err(StateError::TooLarge));
        assert_eq!(StateError::TooLarge.code(), "JSTATE_TOO_LARGE");
        assert_eq!(append_into(&mut buf, b"one").unwrap(), 1);
        assert_eq!(append_into(&mut buf, b"two").unwrap(), 2);
        assert_eq!(append_into(&mut buf, b"three"), Err(StateError::NoSpace));
        let (recovery, seen) = replay(&mut buf).unwrap();
        assert_eq!(recovery.replayed, 2);
        assert_eq!(seen.len(), 2);
    }

    #[test]
    fn recovery_discards_an_uncommitted_tail() {
        let mut buf = image(4);
        format_into(&mut buf);
        append_into(&mut buf, b"committed").unwrap();
        let header_before = {
            let mut device = MemBlockDevice::new(&mut buf).unwrap();
            header(&mut device).unwrap()
        };
        // A valid next record lands in block 2, but the superblock still names
        // one committed block: a cut between the record write and the commit.
        {
            let mut device = MemBlockDevice::new(&mut buf).unwrap();
            let record = build_record(2, b"uncommitted").unwrap();
            device.write_block(2, &record).unwrap();
        }
        let mut device = MemBlockDevice::new(&mut buf).unwrap();
        assert_eq!(header(&mut device).unwrap(), header_before);
        drop(device);
        let (recovery, seen) = replay(&mut buf).unwrap();
        assert_eq!(recovery.replayed, 1);
        assert_eq!(seen, vec![(1, b"committed".to_vec())]);
        assert_eq!(recovery.discarded_blocks, 2);
    }

    /// A block device whose writes stop landing after `allowed` successful
    /// writes, like a power cut that silently loses every later write.
    struct PowerCutDevice<'a> {
        inner: MemBlockDevice<'a>,
        allowed: usize,
        writes: usize,
    }

    impl BlockDevice for PowerCutDevice<'_> {
        fn block_count(&self) -> usize {
            self.inner.block_count()
        }
        fn read_block(
            &mut self,
            index: usize,
            output: &mut [u8; BLOCK_SIZE],
        ) -> Result<(), BlockError> {
            self.inner.read_block(index, output)
        }
        fn write_block(
            &mut self,
            index: usize,
            input: &[u8; BLOCK_SIZE],
        ) -> Result<(), BlockError> {
            if self.writes >= self.allowed {
                return Ok(());
            }
            self.writes += 1;
            self.inner.write_block(index, input)
        }
    }

    #[test]
    fn power_cut_at_every_block_boundary_replays_committed_prefix() {
        let payloads: [&[u8]; 3] = [b"one", b"two", b"three"];
        let mut base = image(6);
        format_into(&mut base);
        // Each append writes the record block then the commit superblock.
        for allowed in 0..=(payloads.len() * 2) {
            let mut buf = base.clone();
            {
                let inner = MemBlockDevice::new(&mut buf).unwrap();
                let mut cut = PowerCutDevice { inner, allowed, writes: 0 };
                for payload in payloads {
                    let _ = append(&mut cut, payload);
                }
                let _ = &mut cut.inner;
            }
            let expected = allowed / 2;
            let (recovery, seen) = replay(&mut buf).unwrap();
            assert_eq!(recovery.replayed, expected as u64, "cut at write {allowed}");
            assert_eq!(
                recovery.header.committed_blocks,
                expected as u64,
                "cut at write {allowed}"
            );
            for (index, (seq, payload)) in seen.iter().enumerate() {
                assert_eq!(*seq, index as u64 + 1);
                assert_eq!(payload.as_slice(), payloads[index]);
            }
            let expected_discarded = (buf.len() / BLOCK_SIZE) as u64 - 1 - expected as u64;
            assert_eq!(recovery.discarded_blocks, expected_discarded);
        }
    }

    #[test]
    fn corrupt_record_checksum_and_sequence_are_refused() {
        let mut buf = image(4);
        format_into(&mut buf);
        append_into(&mut buf, b"one").unwrap();
        append_into(&mut buf, b"two").unwrap();
        let snapshot = buf.clone();
        // Flip a payload byte in record 1: its payload checksum refuses.
        buf[BLOCK_SIZE + RECORD_HEADER_SIZE] ^= 0xff;
        assert_eq!(replay(&mut buf), Err(StateError::BadChecksum));
        // Flip a record header byte: its header checksum refuses.
        buf = snapshot.clone();
        buf[BLOCK_SIZE + 8] ^= 0xff;
        assert_eq!(replay(&mut buf), Err(StateError::BadChecksum));
        // Rewrite record 2's sequence to 7 with a valid header checksum.
        buf = snapshot.clone();
        let at = 2 * BLOCK_SIZE;
        buf[at + 8..at + 16].copy_from_slice(&7u64.to_le_bytes());
        let crc = checksum(&buf[at..at + 28]);
        buf[at + 28..at + 32].copy_from_slice(&crc.to_le_bytes());
        assert_eq!(replay(&mut buf), Err(StateError::BadSequence));
        // A bad record magic refuses.
        buf = snapshot;
        buf[BLOCK_SIZE] = b'X';
        assert_eq!(replay(&mut buf), Err(StateError::BadMagic));
    }

    #[test]
    fn bad_superblock_magic_version_size_and_checksum_are_refused() {
        let mut buf = image(4);
        format_into(&mut buf);
        let snapshot = buf.clone();
        buf = snapshot.clone();
        buf[0] = b'X';
        assert_eq!(replay(&mut buf), Err(StateError::BadMagic));
        buf = snapshot.clone();
        buf[8] = 9;
        assert_eq!(replay(&mut buf), Err(StateError::BadVersion));
        buf = snapshot.clone();
        buf[12] = 1;
        assert_eq!(replay(&mut buf), Err(StateError::BadBlockSize));
        buf = snapshot.clone();
        buf[40] ^= 0xff;
        assert_eq!(replay(&mut buf), Err(StateError::BadChecksum));
        // An unformatted zero image is refused as bad magic.
        let mut zero = image(2);
        assert_eq!(replay(&mut zero), Err(StateError::BadMagic));
    }

    #[test]
    fn header_counts_must_match_the_replayed_records() {
        let mut buf = image(4);
        format_into(&mut buf);
        append_into(&mut buf, b"one").unwrap();
        // Claim two records in the superblock with only one present: the
        // second block is zero, so its record magic refuses.
        {
            let mut device = MemBlockDevice::new(&mut buf).unwrap();
            let mut block = [0u8; BLOCK_SIZE];
            device.read_block(0, &mut block).unwrap();
            block[16..24].copy_from_slice(&2u64.to_le_bytes());
            block[24..32].copy_from_slice(&2u64.to_le_bytes());
            block[32..40].copy_from_slice(&2u64.to_le_bytes());
            let crc = checksum(&block[0..40]);
            block[40..44].copy_from_slice(&crc.to_le_bytes());
            device.write_block(0, &block).unwrap();
        }
        assert_eq!(replay(&mut buf), Err(StateError::BadMagic));
    }
}
