//! jawnql-page: the fixed-block page boundary (8 KiB pages, headers, offsets).
//!
//! Implements the clear page frame, the 32-byte payload header, the cell
//! pointer array and the overflow pointer from `docs/jawnql-format.md` §3.2,
//! §3.3 and §4.1. It stays independent of crypto, codec, WAL and query crates:
//! callers seal the payload with the AAD built here and hand the ciphertext to
//! [`encode_frame`]; readers pass the clear frame to [`decode_frame`] and
//! decrypt what comes back before calling [`decode_payload`].
//!
//! Stable error codes match §10.3: `FORMAT`, `PAGE_CORRUPT`, `PAGE_SWAP`.

use std::fmt;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-page";
/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Format version carried in the page AAD.
pub const FORMAT_VERSION: u16 = 1;
/// Default page size (decision 15).
pub const DEFAULT_PAGE_SIZE: usize = 8192;
/// Smallest and largest page sizes the format accepts (power of two).
pub const MIN_PAGE_SIZE: usize = 4096;
pub const MAX_PAGE_SIZE: usize = 65536;

/// Clear frame header length.
pub const FRAME_HEADER_LEN: usize = 16;
/// AEAD nonce length (AES-256-GCM / ChaCha20-Poly1305).
pub const NONCE_LEN: usize = 12;
/// AEAD tag length.
pub const TAG_LEN: usize = 16;
/// Decrypted payload header length.
pub const PAYLOAD_HEADER_LEN: usize = 32;
/// Overflow pointer length (`type_tag 0x10` + 23 bytes, §4.1).
pub const OVERFLOW_POINTER_LEN: usize = 24;

/// Frame flag bit 0: hot page hint for the codec policy (§3.2).
pub const FRAME_FLAG_HOT: u8 = 0x01;
/// Payload flag bit 0: leaf page.
pub const PAYLOAD_FLAG_LEAF: u8 = 0x01;
/// Payload flag bit 1: page carries overflow links.
pub const PAYLOAD_FLAG_HAS_OVERFLOW: u8 = 0x02;

const AAD_DOMAIN: &[u8] = b"jawnql-page-v1";

/// A stable integrity/format error carrying the §10.3 code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PageError {
    pub code: &'static str,
    pub message: String,
}

impl PageError {
    pub fn format(msg: impl Into<String>) -> Self {
        Self { code: "FORMAT", message: msg.into() }
    }

    pub fn corrupt(msg: impl Into<String>) -> Self {
        Self { code: "PAGE_CORRUPT", message: msg.into() }
    }

    pub fn swap(msg: impl Into<String>) -> Self {
        Self { code: "PAGE_SWAP", message: msg.into() }
    }
}

impl fmt::Display for PageError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for PageError {}

/// Page type registry (§3.3).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum PageType {
    BtreeInternal = 1,
    BtreeLeaf = 2,
    Catalog = 3,
    Overflow = 4,
    FreelistTrunk = 5,
    FreelistLeaf = 6,
    DocStore = 7,
    FtsPostings = 8,
    VectorSegment = 9,
    ColdSegment = 10,
    ChangeFeed = 11,
    Meta = 12,
}

impl PageType {
    /// Parse a registry id; an unknown id is `PAGE_CORRUPT` per §3.3.
    pub fn from_id(id: u8) -> Result<Self, PageError> {
        Ok(match id {
            1 => PageType::BtreeInternal,
            2 => PageType::BtreeLeaf,
            3 => PageType::Catalog,
            4 => PageType::Overflow,
            5 => PageType::FreelistTrunk,
            6 => PageType::FreelistLeaf,
            7 => PageType::DocStore,
            8 => PageType::FtsPostings,
            9 => PageType::VectorSegment,
            10 => PageType::ColdSegment,
            11 => PageType::ChangeFeed,
            12 => PageType::Meta,
            other => {
                return Err(PageError::corrupt(format!(
                    "unknown page type id {other}"
                )))
            }
        })
    }

    pub fn id(self) -> u8 {
        self as u8
    }

    pub fn name(self) -> &'static str {
        match self {
            PageType::BtreeInternal => "btree_internal",
            PageType::BtreeLeaf => "btree_leaf",
            PageType::Catalog => "catalog",
            PageType::Overflow => "overflow",
            PageType::FreelistTrunk => "freelist_trunk",
            PageType::FreelistLeaf => "freelist_leaf",
            PageType::DocStore => "doc_store",
            PageType::FtsPostings => "fts_postings",
            PageType::VectorSegment => "vector_segment",
            PageType::ColdSegment => "cold_segment",
            PageType::ChangeFeed => "change_feed",
            PageType::Meta => "meta",
        }
    }
}

/// Validate a page size: power of two in `MIN_PAGE_SIZE..=MAX_PAGE_SIZE`.
pub fn validate_page_size(page_size: usize) -> Result<(), PageError> {
    if page_size < MIN_PAGE_SIZE
        || page_size > MAX_PAGE_SIZE
        || !page_size.is_power_of_two()
    {
        return Err(PageError::format(format!(
            "page_size {page_size} is not a power of two in {MIN_PAGE_SIZE}..={MAX_PAGE_SIZE}"
        )));
    }
    Ok(())
}

/// Page AEAD AAD (§7):
/// `"jawnql-page-v1" || file_uuid(16) || page_number(u64 LE) || page_type(u8) || format_version(u16 LE)`.
pub fn page_aad(
    file_uuid: &[u8; 16],
    page_number: u64,
    page_type: PageType,
    format_version: u16,
) -> Vec<u8> {
    let mut aad = Vec::with_capacity(AAD_DOMAIN.len() + 16 + 8 + 1 + 2);
    aad.extend_from_slice(AAD_DOMAIN);
    aad.extend_from_slice(file_uuid);
    aad.extend_from_slice(&page_number.to_le_bytes());
    aad.push(page_type.id());
    aad.extend_from_slice(&format_version.to_le_bytes());
    aad
}

/// Check that a decrypted/decoded page type matches the frame's clear type.
/// A swapped page (copied from another page number or type) is `PAGE_SWAP`.
pub fn check_type_match(frame_type: PageType, payload_type: PageType) -> Result<(), PageError> {
    if frame_type != payload_type {
        return Err(PageError::swap(format!(
            "frame page_type {} does not match payload page_type {}",
            frame_type.name(),
            payload_type.name()
        )));
    }
    Ok(())
}

/// The clear 16-byte frame header (§3.2).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameHeader {
    pub nonce: [u8; NONCE_LEN],
    pub page_type: PageType,
    pub flags: u8,
    pub stored_len: u16,
}

impl FrameHeader {
    pub fn encode(&self) -> [u8; FRAME_HEADER_LEN] {
        let mut out = [0u8; FRAME_HEADER_LEN];
        out[0..12].copy_from_slice(&self.nonce);
        out[12] = self.page_type.id();
        out[13] = self.flags;
        out[14..16].copy_from_slice(&self.stored_len.to_le_bytes());
        out
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, PageError> {
        if bytes.len() < FRAME_HEADER_LEN {
            return Err(PageError::corrupt(format!(
                "page frame shorter than {FRAME_HEADER_LEN} bytes"
            )));
        }
        let mut nonce = [0u8; NONCE_LEN];
        nonce.copy_from_slice(&bytes[0..12]);
        let page_type = PageType::from_id(bytes[12])?;
        let flags = bytes[13];
        if flags & !FRAME_FLAG_HOT != 0 {
            return Err(PageError::corrupt(format!(
                "reserved frame flags set: 0x{flags:02x}"
            )));
        }
        let stored_len = u16::from_le_bytes([bytes[14], bytes[15]]);
        Ok(Self { nonce, page_type, flags, stored_len })
    }
}

/// Encode a page frame: clear header, ciphertext+tag, then zero padding to
/// `page_size` bytes. `stored_len` is set from the ciphertext length (which
/// must include the 16-byte tag and fit `0..=page_size-FRAME_HEADER_LEN`).
pub fn encode_frame(
    page_size: usize,
    nonce: [u8; NONCE_LEN],
    page_type: PageType,
    flags: u8,
    ciphertext: &[u8],
) -> Result<Vec<u8>, PageError> {
    validate_page_size(page_size)?;
    if flags & !FRAME_FLAG_HOT != 0 {
        return Err(PageError::format(format!(
            "reserved frame flags set: 0x{flags:02x}"
        )));
    }
    let max_stored = page_size - FRAME_HEADER_LEN;
    if ciphertext.len() > max_stored {
        return Err(PageError::format(format!(
            "ciphertext {} bytes exceeds page frame capacity {max_stored}",
            ciphertext.len()
        )));
    }
    if ciphertext.len() < TAG_LEN {
        return Err(PageError::format(format!(
            "ciphertext {} bytes is shorter than the {TAG_LEN}-byte AEAD tag",
            ciphertext.len()
        )));
    }
    let header = FrameHeader {
        nonce,
        page_type,
        flags,
        stored_len: ciphertext.len() as u16,
    };
    let mut out = vec![0u8; page_size];
    out[..FRAME_HEADER_LEN].copy_from_slice(&header.encode());
    out[FRAME_HEADER_LEN..FRAME_HEADER_LEN + ciphertext.len()].copy_from_slice(ciphertext);
    Ok(out)
}

/// Decode a page frame from a full page buffer. Returns the clear header and
/// the ciphertext+tag slice; padding must be zero.
pub fn decode_frame(page: &[u8]) -> Result<(FrameHeader, &[u8]), PageError> {
    validate_page_size(page.len())?;
    let header = FrameHeader::decode(page)?;
    let stored = header.stored_len as usize;
    if stored < TAG_LEN || stored > page.len() - FRAME_HEADER_LEN {
        return Err(PageError::corrupt(format!(
            "frame stored_len {stored} outside {TAG_LEN}..={}",
            page.len() - FRAME_HEADER_LEN
        )));
    }
    let end = FRAME_HEADER_LEN + stored;
    if page[end..].iter().any(|&b| b != 0) {
        return Err(PageError::corrupt("non-zero bytes after the page frame"));
    }
    Ok((header, &page[FRAME_HEADER_LEN..end]))
}

/// The 32-byte decrypted payload header (§3.2).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PayloadHeader {
    pub page_type: PageType,
    pub flags: u8,
    pub cell_count: u16,
    /// First byte of the cell content area (offset from the payload start).
    pub cell_content_start: u16,
    /// End of the free region after the cell pointer array.
    pub free_space_end: u16,
    /// Fragmented free bytes inside the content area (0 for freshly built pages).
    pub fragmented_free_bytes: u16,
    pub reserved: u16,
    pub collection_id: u32,
    pub page_lsn: u64,
    pub page_generation: u64,
}

impl PayloadHeader {
    pub fn encode(&self) -> [u8; PAYLOAD_HEADER_LEN] {
        let mut out = [0u8; PAYLOAD_HEADER_LEN];
        out[0] = self.page_type.id();
        out[1] = self.flags;
        out[2..4].copy_from_slice(&self.cell_count.to_le_bytes());
        out[4..6].copy_from_slice(&self.cell_content_start.to_le_bytes());
        out[6..8].copy_from_slice(&self.free_space_end.to_le_bytes());
        out[8..10].copy_from_slice(&self.fragmented_free_bytes.to_le_bytes());
        out[10..12].copy_from_slice(&self.reserved.to_le_bytes());
        out[12..16].copy_from_slice(&self.collection_id.to_le_bytes());
        out[16..24].copy_from_slice(&self.page_lsn.to_le_bytes());
        out[24..32].copy_from_slice(&self.page_generation.to_le_bytes());
        out
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, PageError> {
        if bytes.len() < PAYLOAD_HEADER_LEN {
            return Err(PageError::corrupt(format!(
                "payload shorter than {PAYLOAD_HEADER_LEN} bytes"
            )));
        }
        let page_type = PageType::from_id(bytes[0])?;
        let flags = bytes[1];
        if flags & !(PAYLOAD_FLAG_LEAF | PAYLOAD_FLAG_HAS_OVERFLOW) != 0 {
            return Err(PageError::corrupt(format!(
                "reserved payload flags set: 0x{flags:02x}"
            )));
        }
        Ok(Self {
            page_type,
            flags,
            cell_count: u16::from_le_bytes([bytes[2], bytes[3]]),
            cell_content_start: u16::from_le_bytes([bytes[4], bytes[5]]),
            free_space_end: u16::from_le_bytes([bytes[6], bytes[7]]),
            fragmented_free_bytes: u16::from_le_bytes([bytes[8], bytes[9]]),
            reserved: u16::from_le_bytes([bytes[10], bytes[11]]),
            collection_id: u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]),
            page_lsn: u64::from_le_bytes([
                bytes[16], bytes[17], bytes[18], bytes[19], bytes[20], bytes[21], bytes[22],
                bytes[23],
            ]),
            page_generation: u64::from_le_bytes([
                bytes[24], bytes[25], bytes[26], bytes[27], bytes[28], bytes[29], bytes[30],
                bytes[31],
            ]),
        })
    }
}

/// A decoded page payload: its header plus the cell byte slices (in pointer
/// array order, which callers keep sorted by key).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PagePayload {
    pub header: PayloadHeader,
    pub cells: Vec<Vec<u8>>,
}

/// Build a page payload of `payload_size` bytes (normally the page size):
/// 32-byte header, `2 * n` pointer array, cells packed downward from the end,
/// zero free space between the pointer array and the content area.
/// Cells are stored in the given order; callers sort cells by key first.
pub fn encode_payload(
    payload_size: usize,
    header: &PayloadHeader,
    cells: &[Vec<u8>],
) -> Result<Vec<u8>, PageError> {
    if payload_size < PAYLOAD_HEADER_LEN || payload_size > u16::MAX as usize + 1 {
        return Err(PageError::format(format!(
            "payload size {payload_size} outside {PAYLOAD_HEADER_LEN}..=65536"
        )));
    }
    let cell_count = cells.len();
    if cell_count > u16::MAX as usize {
        return Err(PageError::format("too many cells for a page"));
    }
    let pointer_end = PAYLOAD_HEADER_LEN + 2 * cell_count;
    if pointer_end > payload_size {
        return Err(PageError::format(format!(
            "{cell_count} cell pointers do not fit in a {payload_size}-byte payload"
        )));
    }
    let total_cell_bytes: usize = cells.iter().map(|c| c.len()).sum();
    if pointer_end + total_cell_bytes > payload_size {
        return Err(PageError::format(format!(
            "cell content {total_cell_bytes} bytes does not fit in a {payload_size}-byte payload"
        )));
    }
    let mut out = vec![0u8; payload_size];
    let mut next_offset = payload_size;
    let mut offsets = Vec::with_capacity(cell_count);
    for cell in cells {
        next_offset -= cell.len();
        out[next_offset..next_offset + cell.len()].copy_from_slice(cell);
        offsets.push(next_offset as u16);
    }
    let cell_content_start = if cell_count == 0 { payload_size } else { next_offset };
    for (i, off) in offsets.iter().enumerate() {
        let at = PAYLOAD_HEADER_LEN + 2 * i;
        out[at..at + 2].copy_from_slice(&off.to_le_bytes());
    }
    let mut h = *header;
    h.page_type = header.page_type;
    h.cell_count = cell_count as u16;
    h.cell_content_start = cell_content_start as u16;
    h.free_space_end = pointer_end as u16;
    h.fragmented_free_bytes = 0;
    h.reserved = 0;
    out[..PAYLOAD_HEADER_LEN].copy_from_slice(&h.encode());
    Ok(out)
}

/// Parse a decrypted payload: header, pointer array bounds and every cell
/// slice. A pointer outside the content area, an overlap or a mismatched
/// `cell_count`/`free_space_end` is `PAGE_CORRUPT`.
pub fn decode_payload(payload: &[u8]) -> Result<PagePayload, PageError> {
    let header = PayloadHeader::decode(payload)?;
    let n = header.cell_count as usize;
    let pointer_end = PAYLOAD_HEADER_LEN + 2 * n;
    if pointer_end > payload.len() {
        return Err(PageError::corrupt(format!(
            "cell pointer array ({n} cells) overruns the payload"
        )));
    }
    let mut offsets = Vec::with_capacity(n);
    for i in 0..n {
        let at = PAYLOAD_HEADER_LEN + 2 * i;
        let off = u16::from_le_bytes([payload[at], payload[at + 1]]) as usize;
        if off < pointer_end || off >= payload.len() {
            return Err(PageError::corrupt(format!(
                "cell pointer {off} outside content area {pointer_end}..{}",
                payload.len()
            )));
        }
        offsets.push(off);
    }
    // Every cell ends at the next higher offset (or the payload end). Offsets
    // must be distinct and inside the content area; the lowest offset is the
    // cell content start.
    let mut sorted = offsets.clone();
    sorted.sort_unstable();
    for w in sorted.windows(2) {
        if w[0] == w[1] {
            return Err(PageError::corrupt("duplicate cell pointer offset"));
        }
    }
    if let Some(&first) = sorted.first() {
        if first as u16 != header.cell_content_start {
            return Err(PageError::corrupt(format!(
                "cell_content_start {} does not match first cell offset {first}",
                header.cell_content_start
            )));
        }
    } else if header.cell_content_start as usize != payload.len() {
        return Err(PageError::corrupt(
            "empty payload must have cell_content_start at the payload end",
        ));
    }
    if header.free_space_end as usize != pointer_end {
        return Err(PageError::corrupt(format!(
            "free_space_end {} does not match pointer array end {pointer_end}",
            header.free_space_end
        )));
    }
    let mut cells = Vec::with_capacity(n);
    for off in offsets {
        let end = sorted
            .iter()
            .copied()
            .find(|&o| o > off)
            .unwrap_or(payload.len());
        cells.push(payload[off..end].to_vec());
    }
    Ok(PagePayload { header, cells })
}

/// A 16-byte logical page number / page reference helper. Page 0 and 1 are the
/// superblock slots; data pages start at 2.
pub const FIRST_DATA_PAGE: u64 = 2;

/// Stable error code for a page whose frame or payload failed validation but
/// whose AEAD tag verified: kept as a helper for upper layers.
pub fn corrupt_code() -> &'static str {
    "PAGE_CORRUPT"
}

/// A 24-byte off-page overflow pointer (§4.1): `type_tag 0x10` + fields.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OverflowPointer {
    pub page: u64,
    pub offset: u32,
    pub stored_len: u32,
    pub original_len: u32,
    pub codec: u8,
}

impl OverflowPointer {
    pub fn encode(&self) -> [u8; OVERFLOW_POINTER_LEN] {
        let mut out = [0u8; OVERFLOW_POINTER_LEN];
        out[0] = 0x10;
        out[1..9].copy_from_slice(&self.page.to_le_bytes());
        out[9..13].copy_from_slice(&self.offset.to_le_bytes());
        out[13..17].copy_from_slice(&self.stored_len.to_le_bytes());
        out[17..21].copy_from_slice(&self.original_len.to_le_bytes());
        out[21] = self.codec;
        out
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, PageError> {
        if bytes.len() < OVERFLOW_POINTER_LEN || bytes[0] != 0x10 {
            return Err(PageError::corrupt("not an overflow pointer (tag 0x10)"));
        }
        if bytes[22] != 0 || bytes[23] != 0 {
            return Err(PageError::corrupt("reserved overflow pointer bytes set"));
        }
        Ok(Self {
            page: u64::from_le_bytes([
                bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8],
            ]),
            offset: u32::from_le_bytes([bytes[9], bytes[10], bytes[11], bytes[12]]),
            stored_len: u32::from_le_bytes([bytes[13], bytes[14], bytes[15], bytes[16]]),
            original_len: u32::from_le_bytes([bytes[17], bytes[18], bytes[19], bytes[20]]),
            codec: bytes[21],
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_header(page_type: PageType) -> PayloadHeader {
        PayloadHeader {
            page_type,
            flags: PAYLOAD_FLAG_LEAF,
            cell_count: 0,
            cell_content_start: 0,
            free_space_end: 0,
            fragmented_free_bytes: 0,
            reserved: 0,
            collection_id: 7,
            page_lsn: 42,
            page_generation: 3,
        }
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-page");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn page_type_ids_roundtrip_and_unknown_is_corrupt() {
        for id in 1u8..=12 {
            let ty = PageType::from_id(id).unwrap();
            assert_eq!(ty.id(), id);
            assert!(!ty.name().is_empty());
        }
        let err = PageType::from_id(0).unwrap_err();
        assert_eq!(err.code, "PAGE_CORRUPT");
        let err = PageType::from_id(13).unwrap_err();
        assert_eq!(err.code, "PAGE_CORRUPT");
    }

    #[test]
    fn page_size_validation() {
        assert!(validate_page_size(8192).is_ok());
        assert!(validate_page_size(4096).is_ok());
        assert!(validate_page_size(65536).is_ok());
        assert_eq!(validate_page_size(9999).unwrap_err().code, "FORMAT");
        assert_eq!(validate_page_size(2048).unwrap_err().code, "FORMAT");
        assert_eq!(validate_page_size(131072).unwrap_err().code, "FORMAT");
    }

    #[test]
    fn page_aad_matches_the_spec() {
        let uuid = [0xABu8; 16];
        let aad = page_aad(&uuid, 0x0102030405060708, PageType::BtreeLeaf, 1);
        assert_eq!(&aad[0..14], b"jawnql-page-v1");
        assert_eq!(&aad[14..30], &uuid);
        assert_eq!(&aad[30..38], &0x0102030405060708u64.to_le_bytes());
        assert_eq!(aad[38], 2);
        assert_eq!(&aad[39..41], &1u16.to_le_bytes());
        assert_eq!(aad.len(), 41);
        assert_eq!(page_aad(&uuid, 2, PageType::Catalog, 1)[38], 3);
    }

    #[test]
    fn frame_roundtrip_and_padding() {
        let nonce = [9u8; NONCE_LEN];
        let ciphertext = vec![0x5Au8; 64 + TAG_LEN];
        let page = encode_frame(
            DEFAULT_PAGE_SIZE,
            nonce,
            PageType::BtreeLeaf,
            FRAME_FLAG_HOT,
            &ciphertext,
        )
        .unwrap();
        assert_eq!(page.len(), DEFAULT_PAGE_SIZE);
        let (header, body) = decode_frame(&page).unwrap();
        assert_eq!(header.nonce, nonce);
        assert_eq!(header.page_type, PageType::BtreeLeaf);
        assert_eq!(header.flags, FRAME_FLAG_HOT);
        assert_eq!(header.stored_len as usize, ciphertext.len());
        assert_eq!(body, &ciphertext[..]);
        assert!(page[FRAME_HEADER_LEN + ciphertext.len()..].iter().all(|&b| b == 0));
    }

    #[test]
    fn frame_rejects_bad_sizes_flags_and_padding() {
        let nonce = [1u8; NONCE_LEN];
        let short = vec![0u8; TAG_LEN - 1];
        assert_eq!(
            encode_frame(DEFAULT_PAGE_SIZE, nonce, PageType::Meta, 0, &short)
                .unwrap_err()
                .code,
            "FORMAT"
        );
        let too_big = vec![0u8; DEFAULT_PAGE_SIZE];
        assert_eq!(
            encode_frame(DEFAULT_PAGE_SIZE, nonce, PageType::Meta, 0, &too_big)
                .unwrap_err()
                .code,
            "FORMAT"
        );
        let ok = vec![0u8; 32];
        assert_eq!(
            encode_frame(DEFAULT_PAGE_SIZE, nonce, PageType::Meta, 0x80, &ok)
                .unwrap_err()
                .code,
            "FORMAT"
        );
        let mut page = encode_frame(DEFAULT_PAGE_SIZE, nonce, PageType::Meta, 0, &ok).unwrap();
        page[100] = 1;
        assert_eq!(decode_frame(&page).unwrap_err().code, "PAGE_CORRUPT");
        let mut bad_type = page.clone();
        bad_type[100] = 0;
        bad_type[12] = 200;
        assert_eq!(decode_frame(&bad_type).unwrap_err().code, "PAGE_CORRUPT");
    }

    #[test]
    fn payload_header_roundtrip() {
        let h = PayloadHeader {
            page_type: PageType::Overflow,
            flags: PAYLOAD_FLAG_HAS_OVERFLOW,
            cell_count: 3,
            cell_content_start: 100,
            free_space_end: 38,
            fragmented_free_bytes: 4,
            reserved: 0,
            collection_id: 0xDEADBEEF,
            page_lsn: 0x1122334455667788,
            page_generation: 9,
        };
        let bytes = h.encode();
        assert_eq!(bytes.len(), PAYLOAD_HEADER_LEN);
        assert_eq!(PayloadHeader::decode(&bytes).unwrap(), h);
        assert_eq!(
            PayloadHeader::decode(&bytes[..31]).unwrap_err().code,
            "PAGE_CORRUPT"
        );
        let mut bad = bytes;
        bad[1] = 0x40;
        assert_eq!(
            PayloadHeader::decode(&bad).unwrap_err().code,
            "PAGE_CORRUPT"
        );
    }

    #[test]
    fn payload_roundtrip_many_cells() {
        let cells = vec![
            b"cell-one".to_vec(),
            b"another-cell".to_vec(),
            b"third".to_vec(),
        ];
        let h = sample_header(PageType::BtreeLeaf);
        let payload = encode_payload(DEFAULT_PAGE_SIZE, &h, &cells).unwrap();
        let parsed = decode_payload(&payload).unwrap();
        assert_eq!(parsed.header.cell_count, 3);
        assert_eq!(parsed.header.free_space_end as usize, PAYLOAD_HEADER_LEN + 6);
        assert!(parsed.header.cell_content_start as usize
            >= parsed.header.free_space_end as usize);
        // Cells are packed from the end downwards in input order; the cell
        // slices are returned in pointer order.
        for (got, want) in parsed.cells.iter().zip(cells.iter()) {
            assert_eq!(got, want);
        }
    }

    #[test]
    fn empty_payload_is_valid() {
        let h = sample_header(PageType::Catalog);
        let payload = encode_payload(DEFAULT_PAGE_SIZE, &h, &[]).unwrap();
        let parsed = decode_payload(&payload).unwrap();
        assert_eq!(parsed.cells.len(), 0);
        assert_eq!(parsed.header.cell_content_start as usize, DEFAULT_PAGE_SIZE);
        assert_eq!(parsed.header.free_space_end as usize, PAYLOAD_HEADER_LEN);
    }

    #[test]
    fn payload_rejects_corruption() {
        let h = sample_header(PageType::BtreeLeaf);
        let cells = vec![b"a".to_vec(), b"bb".to_vec()];
        let payload = encode_payload(64, &h, &cells).unwrap();
        // Pointer outside the content area.
        let mut bad = payload.clone();
        let at = PAYLOAD_HEADER_LEN;
        bad[at..at + 2].copy_from_slice(&(PAYLOAD_HEADER_LEN as u16 - 1).to_le_bytes());
        assert_eq!(decode_payload(&bad).unwrap_err().code, "PAGE_CORRUPT");
        // Wrong free_space_end.
        let mut bad2 = payload.clone();
        bad2[6..8].copy_from_slice(&0u16.to_le_bytes());
        assert_eq!(decode_payload(&bad2).unwrap_err().code, "PAGE_CORRUPT");
        // Cell too large for the payload.
        let big = vec![vec![0u8; 1000]];
        assert_eq!(
            encode_payload(64, &h, &big).unwrap_err().code,
            "FORMAT"
        );
    }

    #[test]
    fn type_mismatch_is_a_swap() {
        assert!(check_type_match(PageType::BtreeLeaf, PageType::BtreeLeaf).is_ok());
        let err = check_type_match(PageType::BtreeLeaf, PageType::Catalog).unwrap_err();
        assert_eq!(err.code, "PAGE_SWAP");
    }

    #[test]
    fn overflow_pointer_roundtrip() {
        let p = OverflowPointer {
            page: 77,
            offset: 123,
            stored_len: 4096,
            original_len: 9000,
            codec: 2,
        };
        let bytes = p.encode();
        assert_eq!(bytes.len(), OVERFLOW_POINTER_LEN);
        assert_eq!(bytes[0], 0x10);
        assert_eq!(OverflowPointer::decode(&bytes).unwrap(), p);
        let mut bad = bytes;
        bad[0] = 0x0A;
        assert_eq!(
            OverflowPointer::decode(&bad).unwrap_err().code,
            "PAGE_CORRUPT"
        );
    }
}
