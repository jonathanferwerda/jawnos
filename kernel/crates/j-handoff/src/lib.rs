//! J kernel handoff block (docs/j-kernel.md#hot-reload-h2a, hot reload H2a).
//!
//! A fixed 128-byte header (magic, format version, build id, state-layout ABI
//! version, the state-partition block-device descriptor, console/build fields
//! and an FNV-1a header checksum) followed by `memmap_count` fixed 32-byte
//! memory-map entries (base, length, kind). The whole block is encoded over a
//! caller-owned buffer and decoded with bounds checks; the library is no_std,
//! has no dependencies and allocates nothing.
//!
//! `check_compatibility` compares the block against the expected build id and
//! state-layout ABI version so a warm/live handoff refuses a mismatched image
//! before it touches state.
#![cfg_attr(not(test), no_std)]

/// Handoff block magic.
pub const MAGIC: [u8; 8] = *b"JHANDOF1";
/// Handoff block format version.
pub const FORMAT_VERSION: u32 = 1;
/// Fixed header bytes at the start of every handoff block.
pub const FIXED_HEADER_SIZE: usize = 128;
/// Fixed memory-map entry bytes.
pub const ENTRY_SIZE: usize = 32;
/// Largest memory-map entry count a block carries.
pub const MAX_ENTRIES: usize = 64;
/// Longest build tag text in the header.
pub const MAX_BUILD_TAG: usize = 32;
/// Highest physical address an entry may touch (52-bit physical space).
pub const MAX_PHYS_ADDR: u64 = 1 << 52;
/// Offsets inside the fixed header.
pub const OFF_MAGIC: usize = 0;
/// Offset of the format version.
pub const OFF_FORMAT_VERSION: usize = 8;
/// Offset of the state-layout ABI version.
pub const OFF_STATE_LAYOUT_ABI: usize = 12;
/// Offset of the 64-bit build id.
pub const OFF_BUILD_ID: usize = 16;
/// Offset of the memory-map entry count.
pub const OFF_MEMMAP_COUNT: usize = 24;
/// Offset of the whole block length.
pub const OFF_BLOCK_LEN: usize = 28;
/// Offset of the state-partition slot byte (A=0, B=1).
pub const OFF_STATE_SLOT: usize = 32;
/// Offset of the console kind byte.
pub const OFF_CONSOLE_KIND: usize = 33;
/// Offset of the build tag length byte.
pub const OFF_BUILD_TAG_LEN: usize = 34;
/// Offset of the state-partition block count.
pub const OFF_STATE_BLOCK_COUNT: usize = 36;
/// Offset of the state-partition journal id.
pub const OFF_STATE_JOURNAL_ID: usize = 44;
/// Offset of the console baud rate.
pub const OFF_CONSOLE_BAUD: usize = 52;
/// Offset of the build flags.
pub const OFF_BUILD_FLAGS: usize = 56;
/// Offset of the build tag bytes.
pub const OFF_BUILD_TAG: usize = 64;
/// Offset of the FNV-1a header checksum (over bytes 0..124).
pub const OFF_HEADER_CHECKSUM: usize = 124;

/// Memory-map entry kind: available memory.
pub const KIND_USABLE: u8 = 0;
/// Memory-map entry kind: reserved.
pub const KIND_RESERVED: u8 = 1;
/// Memory-map entry kind: kernel image.
pub const KIND_KERNEL: u8 = 2;
/// Memory-map entry kind: state partition.
pub const KIND_STATE: u8 = 3;
/// Memory-map entry kind: ACPI tables.
pub const KIND_ACPI: u8 = 4;
/// Memory-map entry kind: device MMIO.
pub const KIND_MMIO: u8 = 5;
/// Memory-map entry kind: other.
pub const KIND_OTHER: u8 = 6;
/// Console kind: COM1 serial.
pub const CONSOLE_COM1: u8 = 0;
/// Console kind: framebuffer.
pub const CONSOLE_FRAMEBUFFER: u8 = 1;
/// Console kind: none.
pub const CONSOLE_NONE: u8 = 2;
/// State-partition slot A.
pub const SLOT_A: u8 = 0;
/// State-partition slot B.
pub const SLOT_B: u8 = 1;

/// A bounded handoff failure.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HandoffError {
    /// The caller's buffer is shorter than the header or whole block.
    BufferTooSmall,
    /// The magic is not `JHANDOF1`.
    BadMagic,
    /// The format version is not `FORMAT_VERSION`.
    BadVersion,
    /// The header block length does not match the entry count.
    BadLength,
    /// The entry count is larger than `MAX_ENTRIES`.
    TooManyEntries,
    /// An entry's base + length overflows u64.
    Overflow,
    /// An entry is empty, outside `MAX_PHYS_ADDR`, or has a bad index.
    EntryOutOfBounds,
    /// The FNV-1a header checksum does not match.
    BadChecksum,
    /// The state slot is neither A (0) nor B (1).
    BadSlot,
    /// The console kind is not COM1, framebuffer or none.
    BadConsole,
    /// The build tag is too long or not printable ASCII.
    BadBuildTag,
    /// The memory-map entry kind is unknown.
    BadKind,
    /// The block build id is not the expected one.
    BuildIdMismatch,
    /// The block state-layout ABI is not the expected one.
    AbiMismatch,
}

impl HandoffError {
    /// Stable short code for kernel log lines and tests.
    pub fn code(self) -> &'static str {
        match self {
            HandoffError::BufferTooSmall => "JHANDOFF_BUFFER_TOO_SMALL",
            HandoffError::BadMagic => "JHANDOFF_BAD_MAGIC",
            HandoffError::BadVersion => "JHANDOFF_BAD_VERSION",
            HandoffError::BadLength => "JHANDOFF_BAD_LENGTH",
            HandoffError::TooManyEntries => "JHANDOFF_TOO_MANY_ENTRIES",
            HandoffError::Overflow => "JHANDOFF_OVERFLOW",
            HandoffError::EntryOutOfBounds => "JHANDOFF_ENTRY_OUT_OF_BOUNDS",
            HandoffError::BadChecksum => "JHANDOFF_BAD_CHECKSUM",
            HandoffError::BadSlot => "JHANDOFF_BAD_SLOT",
            HandoffError::BadConsole => "JHANDOFF_BAD_CONSOLE",
            HandoffError::BadBuildTag => "JHANDOFF_BAD_BUILD_TAG",
            HandoffError::BadKind => "JHANDOFF_BAD_KIND",
            HandoffError::BuildIdMismatch => "JHANDOFF_BUILD_ID_MISMATCH",
            HandoffError::AbiMismatch => "JHANDOFF_ABI_MISMATCH",
        }
    }
}

/// The state-partition block-device descriptor carried in the header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StateDescriptor {
    /// Target A/B slot (0 = A, 1 = B).
    pub slot: u8,
    /// Block count of the state partition.
    pub block_count: u64,
    /// State journal id (the log the new kernel continues).
    pub journal_id: u64,
}

/// One memory-map entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MemMapEntry {
    /// Physical base address.
    pub base: u64,
    /// Length in bytes (must be non-zero and fit below `MAX_PHYS_ADDR`).
    pub length: u64,
    /// Entry kind (`KIND_*`).
    pub kind: u8,
}

/// The decoded handoff block header (entries are read with [`entry`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HandoffBlock {
    /// Format version (`FORMAT_VERSION`).
    pub format_version: u32,
    /// State-layout ABI version the new kernel expects from state.
    pub state_layout_abi: u32,
    /// Build id of the kernel image being handed off.
    pub build_id: u64,
    /// Number of memory-map entries following the header.
    pub memmap_count: u32,
    /// State-partition block-device descriptor.
    pub state: StateDescriptor,
    /// Console kind (`CONSOLE_*`).
    pub console_kind: u8,
    /// Console baud rate (serial consoles; 0 otherwise).
    pub console_baud: u32,
    /// Build flags word.
    pub build_flags: u32,
    /// Build tag length in `build_tag`.
    pub build_tag_len: u8,
    /// Build tag text (printable ASCII, zero padded).
    pub build_tag: [u8; MAX_BUILD_TAG],
}

impl HandoffBlock {
    /// The build tag as a string.
    pub fn build_tag_str(&self) -> Result<&str, HandoffError> {
        let len = self.build_tag_len as usize;
        if len > MAX_BUILD_TAG {
            return Err(HandoffError::BadBuildTag);
        }
        core::str::from_utf8(&self.build_tag[..len]).map_err(|_| HandoffError::BadBuildTag)
    }
}

/// FNV-1a 32-bit checksum (the handoff header uses the same function as the
/// seed filesystem, journal and reload descriptor).
pub fn checksum32(bytes: &[u8]) -> u32 {
    let mut hash: u32 = 2_166_136_261;
    let mut i = 0;
    while i < bytes.len() {
        hash ^= bytes[i] as u32;
        hash = hash.wrapping_mul(16_777_619);
        i += 1;
    }
    hash
}

fn read_u32(bytes: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]])
}

fn read_u64(bytes: &[u8], at: usize) -> u64 {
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

fn write_u32(bytes: &mut [u8], at: usize, value: u32) {
    bytes[at..at + 4].copy_from_slice(&value.to_le_bytes());
}

fn write_u64(bytes: &mut [u8], at: usize, value: u64) {
    bytes[at..at + 8].copy_from_slice(&value.to_le_bytes());
}

/// Whole-block length for `memmap_count` entries, or `None` when the count
/// exceeds `MAX_ENTRIES` or the length overflows.
pub fn encoded_len(memmap_count: usize) -> Option<usize> {
    if memmap_count > MAX_ENTRIES {
        return None;
    }
    ENTRY_SIZE
        .checked_mul(memmap_count)
        .and_then(|bytes| FIXED_HEADER_SIZE.checked_add(bytes))
}

fn validate_entry(entry: &MemMapEntry) -> Result<(), HandoffError> {
    if entry.kind > KIND_OTHER {
        return Err(HandoffError::BadKind);
    }
    if entry.length == 0 {
        return Err(HandoffError::EntryOutOfBounds);
    }
    let end = entry
        .base
        .checked_add(entry.length)
        .ok_or(HandoffError::Overflow)?;
    if entry.base >= MAX_PHYS_ADDR || end > MAX_PHYS_ADDR {
        return Err(HandoffError::EntryOutOfBounds);
    }
    Ok(())
}

fn validate_build_tag(block: &HandoffBlock) -> Result<(), HandoffError> {
    let len = block.build_tag_len as usize;
    if len > MAX_BUILD_TAG {
        return Err(HandoffError::BadBuildTag);
    }
    let mut i = 0;
    while i < len {
        let byte = block.build_tag[i];
        if byte < 0x20 || byte > 0x7e {
            return Err(HandoffError::BadBuildTag);
        }
        i += 1;
    }
    Ok(())
}

/// Encode a handoff block and its `entries` into `out`, returning the byte
/// length written. Refuses a bad version/slot/console/tag/kind, an entry that
/// is empty or out of bounds, an overflowing entry, too many entries and a
/// buffer shorter than the block.
pub fn encode(
    block: &HandoffBlock,
    entries: &[MemMapEntry],
    out: &mut [u8],
) -> Result<usize, HandoffError> {
    if block.format_version != FORMAT_VERSION {
        return Err(HandoffError::BadVersion);
    }
    if block.state.slot != SLOT_A && block.state.slot != SLOT_B {
        return Err(HandoffError::BadSlot);
    }
    if block.console_kind > CONSOLE_NONE {
        return Err(HandoffError::BadConsole);
    }
    validate_build_tag(block)?;
    if entries.len() > MAX_ENTRIES {
        return Err(HandoffError::TooManyEntries);
    }
    let mut i = 0;
    while i < entries.len() {
        validate_entry(&entries[i])?;
        i += 1;
    }
    let total = encoded_len(entries.len()).ok_or(HandoffError::TooManyEntries)?;
    let block_len = u32::try_from(total).map_err(|_| HandoffError::BadLength)?;
    if out.len() < total {
        return Err(HandoffError::BufferTooSmall);
    }
    out[..total].fill(0);
    out[OFF_MAGIC..OFF_MAGIC + 8].copy_from_slice(&MAGIC);
    write_u32(out, OFF_FORMAT_VERSION, FORMAT_VERSION);
    write_u32(out, OFF_STATE_LAYOUT_ABI, block.state_layout_abi);
    write_u64(out, OFF_BUILD_ID, block.build_id);
    write_u32(out, OFF_MEMMAP_COUNT, entries.len() as u32);
    write_u32(out, OFF_BLOCK_LEN, block_len);
    out[OFF_STATE_SLOT] = block.state.slot;
    out[OFF_CONSOLE_KIND] = block.console_kind;
    out[OFF_BUILD_TAG_LEN] = block.build_tag_len;
    write_u64(out, OFF_STATE_BLOCK_COUNT, block.state.block_count);
    write_u64(out, OFF_STATE_JOURNAL_ID, block.state.journal_id);
    write_u32(out, OFF_CONSOLE_BAUD, block.console_baud);
    write_u32(out, OFF_BUILD_FLAGS, block.build_flags);
    out[OFF_BUILD_TAG..OFF_BUILD_TAG + block.build_tag_len as usize]
        .copy_from_slice(&block.build_tag[..block.build_tag_len as usize]);
    let mut index = 0usize;
    while index < entries.len() {
        let at = FIXED_HEADER_SIZE + index * ENTRY_SIZE;
        write_u64(out, at, entries[index].base);
        write_u64(out, at + 8, entries[index].length);
        out[at + 16] = entries[index].kind;
        index += 1;
    }
    let checksum = checksum32(&out[..OFF_HEADER_CHECKSUM]);
    write_u32(out, OFF_HEADER_CHECKSUM, checksum);
    Ok(total)
}

/// Decode and validate a handoff block: magic, format version, header
/// checksum, block length, slot/console/tag fields and every memory-map entry
/// (kind, non-zero length, u64 overflow and `MAX_PHYS_ADDR` bounds).
pub fn decode(bytes: &[u8]) -> Result<HandoffBlock, HandoffError> {
    if bytes.len() < FIXED_HEADER_SIZE {
        return Err(HandoffError::BufferTooSmall);
    }
    if bytes[OFF_MAGIC..OFF_MAGIC + 8] != MAGIC {
        return Err(HandoffError::BadMagic);
    }
    if read_u32(bytes, OFF_FORMAT_VERSION) != FORMAT_VERSION {
        return Err(HandoffError::BadVersion);
    }
    let stored_checksum = read_u32(bytes, OFF_HEADER_CHECKSUM);
    if stored_checksum != checksum32(&bytes[..OFF_HEADER_CHECKSUM]) {
        return Err(HandoffError::BadChecksum);
    }
    let memmap_count = read_u32(bytes, OFF_MEMMAP_COUNT);
    if memmap_count as usize > MAX_ENTRIES {
        return Err(HandoffError::TooManyEntries);
    }
    let expected = encoded_len(memmap_count as usize).ok_or(HandoffError::BadLength)?;
    let block_len = read_u32(bytes, OFF_BLOCK_LEN) as usize;
    if block_len != expected {
        return Err(HandoffError::BadLength);
    }
    if bytes.len() < expected {
        return Err(HandoffError::BufferTooSmall);
    }
    let state = StateDescriptor {
        slot: bytes[OFF_STATE_SLOT],
        block_count: read_u64(bytes, OFF_STATE_BLOCK_COUNT),
        journal_id: read_u64(bytes, OFF_STATE_JOURNAL_ID),
    };
    if state.slot != SLOT_A && state.slot != SLOT_B {
        return Err(HandoffError::BadSlot);
    }
    let console_kind = bytes[OFF_CONSOLE_KIND];
    if console_kind > CONSOLE_NONE {
        return Err(HandoffError::BadConsole);
    }
    let build_tag_len = bytes[OFF_BUILD_TAG_LEN];
    if build_tag_len as usize > MAX_BUILD_TAG {
        return Err(HandoffError::BadBuildTag);
    }
    let mut build_tag = [0u8; MAX_BUILD_TAG];
    build_tag.copy_from_slice(&bytes[OFF_BUILD_TAG..OFF_BUILD_TAG + MAX_BUILD_TAG]);
    let mut i = 0usize;
    while i < build_tag_len as usize {
        if build_tag[i] < 0x20 || build_tag[i] > 0x7e {
            return Err(HandoffError::BadBuildTag);
        }
        i += 1;
    }
    let block = HandoffBlock {
        format_version: FORMAT_VERSION,
        state_layout_abi: read_u32(bytes, OFF_STATE_LAYOUT_ABI),
        build_id: read_u64(bytes, OFF_BUILD_ID),
        memmap_count,
        state,
        console_kind,
        console_baud: read_u32(bytes, OFF_CONSOLE_BAUD),
        build_flags: read_u32(bytes, OFF_BUILD_FLAGS),
        build_tag_len,
        build_tag,
    };
    let mut index = 0usize;
    while index < memmap_count as usize {
        let at = FIXED_HEADER_SIZE + index * ENTRY_SIZE;
        let entry = MemMapEntry {
            base: read_u64(bytes, at),
            length: read_u64(bytes, at + 8),
            kind: bytes[at + 16],
        };
        validate_entry(&entry)?;
        index += 1;
    }
    Ok(block)
}

/// Read one validated memory-map entry (the whole block is decoded first).
pub fn entry(bytes: &[u8], index: usize) -> Result<MemMapEntry, HandoffError> {
    let block = decode(bytes)?;
    if index >= block.memmap_count as usize {
        return Err(HandoffError::EntryOutOfBounds);
    }
    let at = FIXED_HEADER_SIZE + index * ENTRY_SIZE;
    let entry = MemMapEntry {
        base: read_u64(bytes, at),
        length: read_u64(bytes, at + 8),
        kind: bytes[at + 16],
    };
    validate_entry(&entry)?;
    Ok(entry)
}

/// Compare a decoded block with the kernel's expected state-layout ABI and
/// build id: the ABI is checked first, then the build id.
pub fn check_compatibility(
    block: &HandoffBlock,
    expected_build_id: u64,
    expected_abi: u32,
) -> Result<(), HandoffError> {
    if block.state_layout_abi != expected_abi {
        return Err(HandoffError::AbiMismatch);
    }
    if block.build_id != expected_build_id {
        return Err(HandoffError::BuildIdMismatch);
    }
    Ok(())
}

/// Whether the block matches the expected ABI and build id.
pub fn is_compatible(block: &HandoffBlock, expected_build_id: u64, expected_abi: u32) -> bool {
    check_compatibility(block, expected_build_id, expected_abi).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn block() -> HandoffBlock {
        let mut build_tag = [0u8; MAX_BUILD_TAG];
        let tag = b"j-boot-0.1";
        build_tag[..tag.len()].copy_from_slice(tag);
        HandoffBlock {
            format_version: FORMAT_VERSION,
            state_layout_abi: 7,
            build_id: 0x0123_4567_89ab_cdef,
            memmap_count: 0,
            state: StateDescriptor { slot: SLOT_B, block_count: 8192, journal_id: 0xfeed_beef_cafe },
            console_kind: CONSOLE_COM1,
            console_baud: 115_200,
            build_flags: 0x5,
            build_tag_len: tag.len() as u8,
            build_tag,
        }
    }

    fn entries() -> [MemMapEntry; 3] {
        [
            MemMapEntry { base: 0x100000, length: 0x80000, kind: KIND_KERNEL },
            MemMapEntry { base: 0x200000, length: 0x4000, kind: KIND_ACPI },
            MemMapEntry { base: 0x400000, length: 0x100000, kind: KIND_STATE },
        ]
    }

    #[test]
    fn round_trip_header_entries_and_compatibility() {
        let source = block();
        let map = entries();
        let total = encoded_len(map.len()).unwrap();
        assert_eq!(total, FIXED_HEADER_SIZE + 3 * ENTRY_SIZE);
        let mut out = vec![0u8; total];
        assert_eq!(encode(&source, &map, &mut out).unwrap(), total);
        let decoded = decode(&out).unwrap();
        let mut expected = source;
        expected.memmap_count = 3;
        assert_eq!(decoded, expected);
        assert_eq!(decoded.memmap_count, 3);
        assert_eq!(decoded.build_tag_str().unwrap(), "j-boot-0.1");
        assert_eq!(decoded.state, source.state);
        for (i, wanted) in map.iter().enumerate() {
            assert_eq!(entry(&out, i).unwrap(), *wanted);
        }
        assert_eq!(entry(&out, 3), Err(HandoffError::EntryOutOfBounds));
        check_compatibility(&decoded, source.build_id, 7).unwrap();
        assert!(is_compatible(&decoded, source.build_id, 7));
        assert_eq!(checksum32(b""), 0x811c_9dc5);
        assert_eq!(checksum32(b"a"), 0xe40c_292c);
    }

    #[test]
    fn buffer_too_small_is_refused() {
        let source = block();
        let map = entries();
        let total = encoded_len(map.len()).unwrap();
        let mut small = vec![0u8; total - 1];
        assert_eq!(encode(&source, &map, &mut small), Err(HandoffError::BufferTooSmall));
        let mut full = vec![0u8; total];
        encode(&source, &map, &mut full).unwrap();
        assert_eq!(decode(&full[..FIXED_HEADER_SIZE - 1]), Err(HandoffError::BufferTooSmall));
        assert_eq!(decode(&[0u8; 8]), Err(HandoffError::BufferTooSmall));
    }

    #[test]
    fn entry_bounds_and_overflow_are_refused() {
        let source = block();
        let mut map = entries();
        map[1] = MemMapEntry { base: u64::MAX, length: 2, kind: KIND_USABLE };
        let mut out = vec![0u8; encoded_len(map.len()).unwrap()];
        assert_eq!(encode(&source, &map, &mut out), Err(HandoffError::Overflow));
        assert_eq!(HandoffError::Overflow.code(), "JHANDOFF_OVERFLOW");

        map[1] = MemMapEntry { base: MAX_PHYS_ADDR - 8, length: 16, kind: KIND_USABLE };
        assert_eq!(encode(&source, &map, &mut out), Err(HandoffError::EntryOutOfBounds));

        map[1] = MemMapEntry { base: 0x1000, length: 0, kind: KIND_USABLE };
        assert_eq!(encode(&source, &map, &mut out), Err(HandoffError::EntryOutOfBounds));

        // A valid encoded block whose entry bytes were corrupted is caught on decode.
        let mut good = vec![0u8; encoded_len(map.len()).unwrap()];
        encode(&source, &entries(), &mut good).unwrap();
        let at = FIXED_HEADER_SIZE + ENTRY_SIZE;
        good[at..at + 8].copy_from_slice(&u64::MAX.to_le_bytes());
        good[at + 8..at + 16].copy_from_slice(&2u64.to_le_bytes());
        assert_eq!(decode(&good), Err(HandoffError::Overflow));
        let base = MAX_PHYS_ADDR - 4;
        good[at..at + 8].copy_from_slice(&base.to_le_bytes());
        good[at + 8..at + 16].copy_from_slice(&16u64.to_le_bytes());
        assert_eq!(decode(&good), Err(HandoffError::EntryOutOfBounds));

        let mut too_many = [MemMapEntry { base: 0x1000, length: 0x1000, kind: KIND_USABLE }; MAX_ENTRIES + 1];
        too_many[0].base = 0x1000;
        assert_eq!(encode(&source, &too_many, &mut out), Err(HandoffError::TooManyEntries));
        assert_eq!(encoded_len(MAX_ENTRIES + 1), None);
        assert_eq!(encoded_len(MAX_ENTRIES), Some(FIXED_HEADER_SIZE + MAX_ENTRIES * ENTRY_SIZE));
    }

    #[test]
    fn bad_magic_version_checksum_and_length_are_refused() {
        let source = block();
        let map = entries();
        let total = encoded_len(map.len()).unwrap();
        let mut encoded = vec![0u8; total];
        encode(&source, &map, &mut encoded).unwrap();

        let mut bad_magic = encoded.clone();
        bad_magic[OFF_MAGIC] = b'X';
        assert_eq!(decode(&bad_magic), Err(HandoffError::BadMagic));

        let mut bad_version = encoded.clone();
        write_u32(&mut bad_version, OFF_FORMAT_VERSION, 9);
        fix_checksum(&mut bad_version);
        assert_eq!(decode(&bad_version), Err(HandoffError::BadVersion));

        let mut bad_checksum = encoded.clone();
        bad_checksum[OFF_BUILD_ID] ^= 0xff;
        assert_eq!(decode(&bad_checksum), Err(HandoffError::BadChecksum));

        let mut bad_length = encoded.clone();
        write_u32(&mut bad_length, OFF_BLOCK_LEN, total as u32 + 32);
        fix_checksum(&mut bad_length);
        assert_eq!(decode(&bad_length), Err(HandoffError::BadLength));

        let mut too_many = encoded.clone();
        write_u32(&mut too_many, OFF_MEMMAP_COUNT, MAX_ENTRIES as u32 + 1);
        fix_checksum(&mut too_many);
        assert_eq!(decode(&too_many), Err(HandoffError::TooManyEntries));
    }

    #[test]
    fn build_id_and_abi_mismatch_are_detected() {
        let source = block();
        let mut encoded = vec![0u8; encoded_len(0).unwrap()];
        encode(&source, &[], &mut encoded).unwrap();
        let decoded = decode(&encoded).unwrap();
        assert_eq!(
            check_compatibility(&decoded, source.build_id ^ 1, 7),
            Err(HandoffError::BuildIdMismatch)
        );
        assert_eq!(
            check_compatibility(&decoded, source.build_id, 8),
            Err(HandoffError::AbiMismatch)
        );
        assert!(!is_compatible(&decoded, source.build_id, 8));
        assert_eq!(HandoffError::BuildIdMismatch.code(), "JHANDOFF_BUILD_ID_MISMATCH");
        assert_eq!(HandoffError::AbiMismatch.code(), "JHANDOFF_ABI_MISMATCH");
    }

    #[test]
    fn bad_slot_console_tag_and_kind_are_refused() {
        let source = block();
        let mut out = vec![0u8; encoded_len(1).unwrap()];
        let one = [MemMapEntry { base: 0x1000, length: 0x1000, kind: KIND_USABLE }];

        let mut bad = source;
        bad.state.slot = 2;
        assert_eq!(encode(&bad, &one, &mut out), Err(HandoffError::BadSlot));
        bad = source;
        bad.console_kind = 9;
        assert_eq!(encode(&bad, &one, &mut out), Err(HandoffError::BadConsole));
        bad = source;
        bad.build_tag_len = (MAX_BUILD_TAG + 1) as u8;
        assert_eq!(encode(&bad, &one, &mut out), Err(HandoffError::BadBuildTag));
        bad = source;
        bad.build_tag[0] = 0x01;
        assert_eq!(encode(&bad, &one, &mut out), Err(HandoffError::BadBuildTag));
        bad = source;
        bad.format_version = 2;
        assert_eq!(encode(&bad, &one, &mut out), Err(HandoffError::BadVersion));
        let bad_kind = [MemMapEntry { base: 0x1000, length: 0x1000, kind: 9 }];
        assert_eq!(encode(&source, &bad_kind, &mut out), Err(HandoffError::BadKind));

        // Corrupted slot/console/tag/kind bytes in a committed block are
        // caught on decode (the header checksum is recomputed to reach them).
        let mut encoded = vec![0u8; encoded_len(1).unwrap()];
        encode(&source, &one, &mut encoded).unwrap();
        let mut bad_slot = encoded.clone();
        bad_slot[OFF_STATE_SLOT] = 2;
        fix_checksum(&mut bad_slot);
        assert_eq!(decode(&bad_slot), Err(HandoffError::BadSlot));

        let mut bad_console = encoded.clone();
        bad_console[OFF_CONSOLE_KIND] = 9;
        fix_checksum(&mut bad_console);
        assert_eq!(decode(&bad_console), Err(HandoffError::BadConsole));

        let mut bad_tag = encoded.clone();
        bad_tag[OFF_BUILD_TAG] = 0x01;
        fix_checksum(&mut bad_tag);
        assert_eq!(decode(&bad_tag), Err(HandoffError::BadBuildTag));

        let mut bad_kind_bytes = encoded.clone();
        bad_kind_bytes[FIXED_HEADER_SIZE + 16] = 9;
        assert_eq!(decode(&bad_kind_bytes), Err(HandoffError::BadKind));
    }

    fn fix_checksum(bytes: &mut [u8]) {
        let crc = checksum32(&bytes[..OFF_HEADER_CHECKSUM]);
        write_u32(bytes, OFF_HEADER_CHECKSUM, crc);
    }
}
