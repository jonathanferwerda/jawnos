//! Placement of serialized FTS/vector segments in the jawnql page/WAL layer.
//!
//! Slice 5 (job 705) persistence bridge. The in-memory [`crate::FtsIndex`]
//! segment format is opaque to the storage crate: this module packs a
//! serialized segment into leaf pages and stages them through the public
//! [`jawnql_storage::Store`] transaction API. The storage crate owns
//! encryption, WAL, checkpoint and page framing; FTS owns only the cell
//! bytes and the segment magic/format.
//!
//! A segment that fits one page keeps the one-page fast path (a single leaf
//! page cell carries the bytes verbatim). A larger segment is split into
//! chained overflow chunks, each in its own page cell with a checksum and the
//! next-page pointer; [`SegmentDirectory`] keeps the persisted segment-id to
//! page-list map in the reserved directory page (page 2) so a reopened store
//! resolves every segment by id. Truncation, a bad checksum, a wrong segment
//! id/part/total or a broken page list is reported as
//! [`FtsError::CorruptSegment`] (or the storage `FTS_CORRUPT_SEGMENT` code).

use std::collections::BTreeMap;
use std::path::Path;

use jawnql_page::{
    decode_payload, encode_payload, PageType, PayloadHeader, DEFAULT_PAGE_SIZE,
    PAYLOAD_FLAG_HAS_OVERFLOW, PAYLOAD_FLAG_LEAF, PAYLOAD_HEADER_LEN,
};
use jawnql_storage::{max_payload_size, StorageError, Store, StoreOptions};

use crate::FtsError;

/// Chunk cell magic for a multi-page FTS segment page.
const CHUNK_MAGIC: &[u8; 8] = b"JQFSG1\0\0";
/// Chunk header: magic + segment id + part + total + total_len + next_page + crc.
const CHUNK_HEADER_LEN: usize = 8 + 8 + 4 + 4 + 8 + 8 + 4;
/// Directory cell magic for the segment-id to page-list map.
const DIR_MAGIC: &[u8; 8] = b"JQFSD1\0\0";
/// The first data page is reserved for the FTS segment directory.
const DIR_ROOT_PAGE: u64 = 2;
/// One cell pointer plus the payload header, the per-page cell overhead.
const CELL_OVERHEAD: usize = PAYLOAD_HEADER_LEN + 2;

/// The data page(s) allocated for a placed segment and the first page's
/// encoded payload size. `page` is the first page and `pages` the full list
/// (one entry for the fast path, several for a chained multi-page segment).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlacedSegment {
    pub page: u64,
    pub payload_len: usize,
    pub pages: Vec<u64>,
}

/// Create an embedded encrypted store for FTS segment pages.
pub fn create_segment_store(path: &Path, house_key: &[u8; 32]) -> Result<Store, StorageError> {
    Store::create(path, house_key, 0, StoreOptions::default())
}

/// Open an existing embedded encrypted store for FTS segment pages.
pub fn open_segment_store(path: &Path, house_key: &[u8; 32]) -> Result<Store, StorageError> {
    Store::open(path, house_key)
}

fn leaf_header() -> PayloadHeader {
    PayloadHeader {
        page_type: PageType::BtreeLeaf,
        flags: PAYLOAD_FLAG_LEAF,
        cell_count: 0,
        cell_content_start: 0,
        free_space_end: 0,
        fragmented_free_bytes: 0,
        reserved: 0,
        collection_id: 0,
        page_lsn: 0,
        page_generation: 0,
    }
}

fn overflow_header() -> PayloadHeader {
    PayloadHeader {
        page_type: PageType::Overflow,
        flags: PAYLOAD_FLAG_HAS_OVERFLOW,
        ..leaf_header()
    }
}

fn catalog_header() -> PayloadHeader {
    PayloadHeader {
        page_type: PageType::Catalog,
        flags: PAYLOAD_FLAG_LEAF,
        ..leaf_header()
    }
}

fn max_cell_bytes() -> usize {
    max_payload_size(DEFAULT_PAGE_SIZE).saturating_sub(CELL_OVERHEAD)
}

/// Build the encrypted-store page payload that carries one FTS segment cell.
pub fn segment_page_payload(segment: &[u8]) -> Result<Vec<u8>, StorageError> {
    let max_payload = max_payload_size(DEFAULT_PAGE_SIZE);
    let payload = encode_payload(max_payload, &leaf_header(), &[segment.to_vec()])?;
    Ok(payload)
}

fn chunk_page_payload(cell: &[u8]) -> Result<Vec<u8>, StorageError> {
    encode_payload(max_payload_size(DEFAULT_PAGE_SIZE), &overflow_header(), &[cell.to_vec()])
        .map_err(|e| StorageError::format(format!("FTS chunk page encode: {e}")))
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &byte in data {
        crc ^= byte as u32;
        for _ in 0..8 {
            let mask = crc & 1;
            crc >>= 1;
            if mask != 0 {
                crc ^= 0xEDB8_8320;
            }
        }
    }
    !crc
}

fn chunk_crc(segment_id: u64, part: u32, total: u32, total_len: u64, data: &[u8]) -> u32 {
    let mut buf = Vec::with_capacity(24 + data.len());
    buf.extend_from_slice(&segment_id.to_le_bytes());
    buf.extend_from_slice(&part.to_le_bytes());
    buf.extend_from_slice(&total.to_le_bytes());
    buf.extend_from_slice(&total_len.to_le_bytes());
    buf.extend_from_slice(data);
    crc32(&buf)
}

fn encode_chunk(
    segment_id: u64,
    part: u32,
    total: u32,
    total_len: u64,
    next_page: u64,
    data: &[u8],
) -> Vec<u8> {
    let mut out = Vec::with_capacity(CHUNK_HEADER_LEN + data.len());
    out.extend_from_slice(CHUNK_MAGIC);
    out.extend_from_slice(&segment_id.to_le_bytes());
    out.extend_from_slice(&part.to_le_bytes());
    out.extend_from_slice(&total.to_le_bytes());
    out.extend_from_slice(&total_len.to_le_bytes());
    out.extend_from_slice(&next_page.to_le_bytes());
    out.extend_from_slice(&chunk_crc(segment_id, part, total, total_len, data).to_le_bytes());
    out.extend_from_slice(data);
    out
}

struct ChunkInfo<'a> {
    segment_id: u64,
    part: u32,
    total: u32,
    total_len: u64,
    next_page: u64,
    data: &'a [u8],
}

fn decode_chunk(cell: &[u8]) -> Result<ChunkInfo<'_>, String> {
    if cell.len() < CHUNK_HEADER_LEN || !cell.starts_with(CHUNK_MAGIC) {
        return Err("not an FTS segment chunk (bad magic or truncated header)".to_string());
    }
    let u64_at = |at: usize| {
        u64::from_le_bytes([
            cell[at], cell[at + 1], cell[at + 2], cell[at + 3],
            cell[at + 4], cell[at + 5], cell[at + 6], cell[at + 7],
        ])
    };
    let u32_at = |at: usize| {
        u32::from_le_bytes([cell[at], cell[at + 1], cell[at + 2], cell[at + 3]])
    };
    let segment_id = u64_at(8);
    let part = u32_at(16);
    let total = u32_at(20);
    let total_len = u64_at(24);
    let next_page = u64_at(32);
    let stored_crc = u32_at(40);
    let data = &cell[CHUNK_HEADER_LEN..];
    let want_crc = chunk_crc(segment_id, part, total, total_len, data);
    if stored_crc != want_crc {
        return Err(format!(
            "FTS segment chunk {part}/{total} checksum mismatch: stored {stored_crc:#010x}, computed {want_crc:#010x}"
        ));
    }
    if total == 0 || part >= total {
        return Err(format!("FTS segment chunk part {part} outside total {total}"));
    }
    Ok(ChunkInfo {
        segment_id,
        part,
        total,
        total_len,
        next_page,
        data,
    })
}

/// Place `segment` (optionally under `segment_id`) as one leaf page when it
/// fits, otherwise as chained overflow chunk pages. Returns the first page and
/// the whole page list. The caller commits the store transaction.
fn place_segment_bytes(
    store: &mut Store,
    segment_id: u64,
    segment: &[u8],
) -> Result<PlacedSegment, StorageError> {
    if segment.len() <= max_cell_bytes() {
        let payload = segment_page_payload(segment)?;
        let page = store.put_page(PageType::BtreeLeaf, &payload)?;
        return Ok(PlacedSegment {
            page,
            payload_len: payload.len(),
            pages: vec![page],
        });
    }

    let chunk_cap = max_cell_bytes().saturating_sub(CHUNK_HEADER_LEN);
    if chunk_cap == 0 {
        return Err(StorageError::format("FTS chunk capacity is zero"));
    }
    let total = (segment.len() + chunk_cap - 1) / chunk_cap;
    if total > u32::MAX as usize {
        return Err(StorageError::format("FTS segment has too many chunks"));
    }
    let total_len = segment.len() as u64;

    // First pass: allocate each page with a provisional next pointer of 0 so
    // the sequential page allocator names them; second pass writes the chain
    // pointers now that every page number is known.
    let mut pages = Vec::with_capacity(total);
    for (idx, chunk) in segment.chunks(chunk_cap).enumerate() {
        let cell = encode_chunk(
            segment_id,
            idx as u32,
            total as u32,
            total_len,
            0,
            chunk,
        );
        let payload = chunk_page_payload(&cell)?;
        let page = store.put_page(PageType::Overflow, &payload)?;
        pages.push(page);
    }
    let mut first_payload_len = 0usize;
    for (idx, chunk) in segment.chunks(chunk_cap).enumerate() {
        if idx + 1 == pages.len() {
            // The last provisional payload already carries next_page 0.
            continue;
        }
        let next_page = pages[idx + 1];
        let cell = encode_chunk(
            segment_id,
            idx as u32,
            total as u32,
            total_len,
            next_page,
            chunk,
        );
        let payload = chunk_page_payload(&cell)?;
        if idx == 0 {
            first_payload_len = payload.len();
        }
        store.update_page(pages[idx], PageType::Overflow, &payload)?;
    }
    if first_payload_len == 0 {
        // Only reached for a one-chunk overflow segment; read the first page's
        // payload length from the staged page.
        let payload = store.read_page(pages[0])?;
        first_payload_len = payload.len();
    }
    Ok(PlacedSegment {
        page: pages[0],
        payload_len: first_payload_len,
        pages,
    })
}

/// Allocate and stage one data page (or chained pages for a large segment)
/// containing `segment`. The caller commits the store transaction; group
/// commit batching belongs to the storage slice.
pub fn place_segment(store: &mut Store, segment: &[u8]) -> Result<PlacedSegment, StorageError> {
    place_segment_bytes(store, 0, segment)
}

fn read_cell(store: &Store, page: u64) -> Result<Vec<u8>, String> {
    let payload = store
        .read_page(page)
        .map_err(|e| format!("FTS segment page {page}: {e}"))?;
    let decoded = decode_payload(&payload).map_err(|e| format!("FTS segment page {page}: {e}"))?;
    if decoded.cells.len() != 1 {
        return Err(format!(
            "FTS segment page {page} has {} cells, expected 1",
            decoded.cells.len()
        ));
    }
    Ok(decoded.cells.into_iter().next().unwrap_or_default())
}

/// Walk the chunk chain from `first_page`, validating every header and the
/// reassembled length. A single-page fast-path cell is returned verbatim.
fn read_segment_chain(store: &Store, first_page: u64) -> Result<Vec<u8>, String> {
    let first_cell = read_cell(store, first_page)?;
    if !first_cell.starts_with(CHUNK_MAGIC) {
        return Ok(first_cell);
    }
    let first = decode_chunk(&first_cell)?;
    let segment_id = first.segment_id;
    let total = first.total;
    let total_len = first.total_len;
    if first.part != 0 {
        return Err(format!("FTS segment chain starts at part {}, expected 0", first.part));
    }
    let mut out = Vec::with_capacity(total_len as usize);
    let mut cell = first_cell;
    let mut page = first_page;
    let mut expected_part = 0u32;
    loop {
        let info = decode_chunk(&cell)?;
        if info.segment_id != segment_id {
            return Err(format!(
                "FTS segment id {} does not match chain id {segment_id}",
                info.segment_id
            ));
        }
        if info.total != total || info.total_len != total_len {
            return Err(format!("FTS segment header mismatch on page {page}"));
        }
        if info.part != expected_part {
            return Err(format!(
                "FTS segment chunk on page {page} is part {}, expected {expected_part}",
                info.part
            ));
        }
        let next = info.next_page;
        out.extend_from_slice(info.data);
        expected_part += 1;
        if expected_part == total {
            if next != 0 {
                return Err(format!("FTS segment chain has an extra page after part {total}"));
            }
            break;
        }
        if next == 0 || next == page {
            return Err(format!(
                "FTS segment chain ends at part {} before declared total {total}",
                info.part
            ));
        }
        page = next;
        cell = read_cell(store, page)?;
        if !cell.starts_with(CHUNK_MAGIC) {
            return Err(format!("FTS segment chain page {page} is not a chunk"));
        }
    }
    if out.len() as u64 != total_len {
        return Err(format!(
            "FTS segment reassembled length {} != declared {total_len}",
            out.len()
        ));
    }
    Ok(out)
}

/// Resolve a segment from the directory's recorded page list, validating that
/// every chunk/page pointer matches that list (a directory/page disagreement
/// is corruption, not a partial read).
fn read_segment_pages(store: &Store, pages: &[u64]) -> Result<Vec<u8>, String> {
    if pages.is_empty() {
        return Err("FTS segment directory lists no pages".to_string());
    }
    let first_cell = read_cell(store, pages[0])?;
    if !first_cell.starts_with(CHUNK_MAGIC) {
        if pages.len() != 1 {
            return Err(format!(
                "FTS segment directory lists {} pages for a single-page cell",
                pages.len()
            ));
        }
        return Ok(first_cell);
    }
    let first = decode_chunk(&first_cell)?;
    let segment_id = first.segment_id;
    let total = first.total;
    let total_len = first.total_len;
    if total as usize != pages.len() {
        return Err(format!(
            "FTS segment directory lists {} pages, chunk header declares {total}",
            pages.len()
        ));
    }
    let mut out = Vec::with_capacity(total_len as usize);
    for (idx, &page) in pages.iter().enumerate() {
        let cell = read_cell(store, page)?;
        if !cell.starts_with(CHUNK_MAGIC) {
            return Err(format!("FTS segment page {page} is not a chunk"));
        }
        let info = decode_chunk(&cell)?;
        if info.segment_id != segment_id || info.total != total || info.total_len != total_len {
            return Err(format!("FTS segment header mismatch on page {page}"));
        }
        if info.part as usize != idx {
            return Err(format!(
                "FTS segment page {page} is part {}, expected {idx}",
                info.part
            ));
        }
        let expected_next = if idx + 1 < pages.len() { pages[idx + 1] } else { 0 };
        if info.next_page != expected_next {
            return Err(format!(
                "FTS segment page {page} next pointer {} != directory {expected_next}",
                info.next_page
            ));
        }
        out.extend_from_slice(info.data);
    }
    if out.len() as u64 != total_len {
        return Err(format!(
            "FTS segment reassembled length {} != declared {total_len}",
            out.len()
        ));
    }
    Ok(out)
}

/// Read one placed segment starting at `page` and return its bytes. A
/// single-page fast-path cell is returned directly; a multi-page chain is
/// reassembled and validated.
pub fn read_segment(store: &Store, page: u64) -> Result<Vec<u8>, StorageError> {
    read_segment_chain(store, page)
        .map_err(|message| StorageError::new("FTS_CORRUPT_SEGMENT", message))
}

fn dir_payload(map: &BTreeMap<u64, Vec<u64>>) -> Result<Vec<u8>, StorageError> {
    let mut cell = Vec::new();
    cell.extend_from_slice(DIR_MAGIC);
    cell.extend_from_slice(&(map.len() as u32).to_le_bytes());
    for (id, pages) in map {
        cell.extend_from_slice(&id.to_le_bytes());
        cell.extend_from_slice(&(pages.len() as u32).to_le_bytes());
        for &page in pages {
            cell.extend_from_slice(&page.to_le_bytes());
        }
    }
    if cell.len() + 4 > max_cell_bytes() {
        return Err(StorageError::format(format!(
            "FTS segment directory is too large for one page ({} bytes, max {})",
            cell.len() + 4,
            max_cell_bytes()
        )));
    }
    let crc = crc32(&cell);
    cell.extend_from_slice(&crc.to_le_bytes());
    encode_payload(max_payload_size(DEFAULT_PAGE_SIZE), &catalog_header(), &[cell])
        .map_err(|e| StorageError::format(format!("FTS segment directory encode: {e}")))
}

fn parse_dir(cell: &[u8]) -> Result<BTreeMap<u64, Vec<u64>>, StorageError> {
    let corrupt = |msg: &str| {
        StorageError::new(
            "FTS_CORRUPT_SEGMENT",
            format!("FTS segment directory: {msg}"),
        )
    };
    if cell.len() < 16 || !cell.starts_with(DIR_MAGIC) {
        return Err(corrupt("bad magic or truncated header"));
    }
    let body_len = cell.len() - 4;
    let stored_crc = u32::from_le_bytes([
        cell[body_len], cell[body_len + 1], cell[body_len + 2], cell[body_len + 3],
    ]);
    if crc32(&cell[..body_len]) != stored_crc {
        return Err(corrupt("checksum mismatch"));
    }
    let count = u32::from_le_bytes([cell[8], cell[9], cell[10], cell[11]]) as usize;
    let mut pos = 12usize;
    let mut map = BTreeMap::new();
    for _ in 0..count {
        if pos + 12 > cell.len() {
            return Err(corrupt("truncated entry"));
        }
        let id = u64::from_le_bytes([
            cell[pos], cell[pos + 1], cell[pos + 2], cell[pos + 3],
            cell[pos + 4], cell[pos + 5], cell[pos + 6], cell[pos + 7],
        ]);
        pos += 8;
        let page_count =
            u32::from_le_bytes([cell[pos], cell[pos + 1], cell[pos + 2], cell[pos + 3]]) as usize;
        pos += 4;
        let bytes = page_count
            .checked_mul(8)
            .ok_or_else(|| corrupt("page list length overflow"))?;
        if page_count == 0 || pos + bytes > cell.len() {
            return Err(corrupt("bad page list"));
        }
        let mut pages = Vec::with_capacity(page_count);
        for _ in 0..page_count {
            pages.push(u64::from_le_bytes([
                cell[pos], cell[pos + 1], cell[pos + 2], cell[pos + 3],
                cell[pos + 4], cell[pos + 5], cell[pos + 6], cell[pos + 7],
            ]));
            pos += 8;
        }
        if map.insert(id, pages).is_some() {
            return Err(corrupt("duplicate segment id"));
        }
    }
    if pos != body_len {
        return Err(corrupt("trailing bytes after the entry list"));
    }
    Ok(map)
}

/// Persisted segment-id to page-list map. Page 2 of the store is reserved for
/// the directory; [`SegmentDirectory::open`] loads it or reserves it on a
/// fresh store, and every [`SegmentDirectory::place`] updates it in the same
/// transaction as the segment pages.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SegmentDirectory {
    map: BTreeMap<u64, Vec<u64>>,
}

impl SegmentDirectory {
    /// Open the directory of `store`, reserving page 2 on a fresh store.
    pub fn open(store: &mut Store) -> Result<Self, StorageError> {
        match store.read_page(DIR_ROOT_PAGE) {
            Ok(payload) => {
                let decoded = decode_payload(&payload).map_err(|e| {
                    StorageError::new(
                        "FTS_CORRUPT_SEGMENT",
                        format!("FTS segment directory page {DIR_ROOT_PAGE}: {e}"),
                    )
                })?;
                if decoded.cells.len() != 1 || !decoded.cells[0].starts_with(DIR_MAGIC) {
                    return Err(StorageError::new(
                        "FTS_CORRUPT_SEGMENT",
                        format!(
                            "page {DIR_ROOT_PAGE} is not an FTS segment directory (a legacy segment page?)"
                        ),
                    ));
                }
                let map = parse_dir(&decoded.cells[0])?;
                Ok(Self { map })
            }
            Err(_) => {
                let payload = dir_payload(&BTreeMap::new())?;
                let page = store.put_page(PageType::Catalog, &payload)?;
                if page != DIR_ROOT_PAGE {
                    return Err(StorageError::format(format!(
                        "FTS segment directory allocated at page {page}, expected {DIR_ROOT_PAGE}"
                    )));
                }
                Ok(Self {
                    map: BTreeMap::new(),
                })
            }
        }
    }

    /// Alias for [`SegmentDirectory::open`] on a fresh segment store.
    pub fn create(store: &mut Store) -> Result<Self, StorageError> {
        Self::open(store)
    }

    /// Number of segments in the map.
    pub fn len(&self) -> usize {
        self.map.len()
    }

    /// Whether the directory holds no segments.
    pub fn is_empty(&self) -> bool {
        self.map.is_empty()
    }

    /// The page list recorded for `segment_id`, when present.
    pub fn pages(&self, segment_id: u64) -> Option<&[u64]> {
        self.map.get(&segment_id).map(|pages| pages.as_slice())
    }

    /// Every segment id in the map, ascending.
    pub fn segment_ids(&self) -> impl Iterator<Item = u64> + '_ {
        self.map.keys().copied()
    }

    /// Place `segment` (one page when it fits, otherwise chained pages) under
    /// `segment_id` and update the persisted map in the same transaction.
    pub fn place(
        &mut self,
        store: &mut Store,
        segment_id: u64,
        segment: &[u8],
    ) -> Result<PlacedSegment, StorageError> {
        let placed = place_segment_bytes(store, segment_id, segment)?;
        self.map.insert(segment_id, placed.pages.clone());
        let payload = dir_payload(&self.map)?;
        store.update_page(DIR_ROOT_PAGE, PageType::Catalog, &payload)?;
        Ok(placed)
    }

    /// Read a segment by id through the recorded page list. `Ok(None)` is an
    /// unknown id; a corrupt chunk, broken page list or length mismatch is
    /// [`FtsError::CorruptSegment`].
    pub fn read(&self, store: &Store, segment_id: u64) -> Result<Option<Vec<u8>>, FtsError> {
        let pages = match self.map.get(&segment_id) {
            Some(pages) => pages,
            None => return Ok(None),
        };
        read_segment_pages(store, pages)
            .map(Some)
            .map_err(FtsError::CorruptSegment)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::FtsIndex;
    use jawnql_page::PAYLOAD_HEADER_LEN;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn house_key() -> [u8; 32] {
        [0x42u8; 32]
    }

    fn temp_path(name: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let pid = std::process::id();
        std::env::temp_dir().join(format!("jawnql-fts-{name}-{pid}-{nanos}.db"))
    }

    fn cleanup(path: &Path) {
        let _ = std::fs::remove_file(path);
        let mut wal = path.as_os_str().to_owned();
        wal.push("-wal");
        let _ = std::fs::remove_file(PathBuf::from(wal));
    }

    #[test]
    fn segment_page_place_commit_reopen_roundtrip() {
        let path = temp_path("segment-roundtrip");
        let key = house_key();
        let segment = b"JQFTS1\0\0 quick brown fox segment placement cell".to_vec();
        let page;

        {
            let mut store = create_segment_store(&path, &key).unwrap();
            let placed = place_segment(&mut store, &segment).unwrap();
            page = placed.page;
            assert_eq!(placed.pages, vec![page]);
            assert!(page >= 2, "data pages start after the two superblock slots");
            assert!(placed.payload_len > PAYLOAD_HEADER_LEN);

            let staged = read_segment(&store, page).unwrap();
            assert_eq!(staged, segment);

            store.commit().unwrap();
            let cp = store.checkpoint().unwrap();
            assert!(cp.wal_recycled);
        }

        {
            let mut store = open_segment_store(&path, &key).unwrap();
            let reopened = read_segment(&store, page).unwrap();
            assert_eq!(reopened, segment);

            let second = place_segment(&mut store, b"second-segment").unwrap();
            assert!(second.page > page, "reopen continues page allocation after the checkpoint");
            store.commit().unwrap();
            store.checkpoint().unwrap();
        }

        cleanup(&path);
    }

    #[test]
    fn multi_page_segment_and_directory_roundtrip() {
        let path = temp_path("segment-multipage");
        let key = house_key();

        let mut index = FtsIndex::new();
        for doc in 0..120u64 {
            index.add_text(
                doc,
                &format!(
                    "document {doc} alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu"
                ),
            );
        }
        let segment = index.serialize();
        assert!(
            segment.len() > max_cell_bytes(),
            "the fixture segment must exceed one page cell ({} <= {})",
            segment.len(),
            max_cell_bytes()
        );

        let pages;
        let first_page;
        {
            let mut store = create_segment_store(&path, &key).unwrap();
            let mut dir = SegmentDirectory::open(&mut store).unwrap();
            assert!(dir.is_empty(), "fresh directory is empty");
            assert_eq!(dir.len(), 0);

            let placed = dir.place(&mut store, 7, &segment).unwrap();
            assert!(placed.pages.len() > 1, "large segment spans several pages");
            assert_eq!(placed.page, placed.pages[0]);
            assert_eq!(dir.pages(7), Some(placed.pages.as_slice()));
            assert_eq!(dir.segment_ids().collect::<Vec<_>>(), vec![7u64]);
            pages = placed.pages.clone();
            first_page = placed.page;

            let by_id = dir.read(&store, 7).unwrap().unwrap();
            assert_eq!(by_id, segment);
            let by_page = read_segment(&store, first_page).unwrap();
            assert_eq!(by_page, segment);
            let restored = FtsIndex::deserialize(&by_id).unwrap();
            assert!(!restored.search("alpha", 5).unwrap().is_empty());

            let small = b"JQFS1\0\0 small fast-path segment".to_vec();
            let fast = dir.place(&mut store, 8, &small).unwrap();
            assert_eq!(fast.pages.len(), 1, "small segments keep the one-page fast path");
            assert_eq!(dir.read(&store, 8).unwrap().unwrap(), small);

            assert!(dir.read(&store, 999).unwrap().is_none());

            store.commit().unwrap();
            let cp = store.checkpoint().unwrap();
            assert!(cp.wal_recycled);
        }

        {
            let mut store = open_segment_store(&path, &key).unwrap();
            let dir = SegmentDirectory::open(&mut store).unwrap();
            assert_eq!(dir.len(), 2, "the directory persisted and reloaded both segments");
            assert_eq!(dir.pages(7), Some(pages.as_slice()));
            let reopened = dir.read(&store, 7).unwrap().unwrap();
            assert_eq!(reopened, segment);
            let restored = FtsIndex::deserialize(&reopened).unwrap();
            assert!(!restored.search("alpha", 5).unwrap().is_empty());
            assert_eq!(read_segment(&store, first_page).unwrap(), segment);
        }

        cleanup(&path);
    }

    #[test]
    fn corrupt_chunk_and_broken_directory_are_refused() {
        let path = temp_path("segment-corrupt");
        let key = house_key();
        let segment: Vec<u8> = (0..24_000u32).map(|i| (i % 251) as u8).collect();
        assert!(segment.len() > max_cell_bytes());

        let mut store = create_segment_store(&path, &key).unwrap();
        let mut dir = SegmentDirectory::open(&mut store).unwrap();
        let placed = dir.place(&mut store, 11, &segment).unwrap();
        assert!(placed.pages.len() > 1);

        // Tamper with a chunk's data: its checksum must refuse the read.
        let tampered_page = placed.pages[1];
        let payload = store.read_page(tampered_page).unwrap();
        let decoded = decode_payload(&payload).unwrap();
        let mut cell = decoded.cells[0].clone();
        let last = cell.len() - 1;
        cell[last] ^= 0xFF;
        let bad_payload = chunk_page_payload(&cell).unwrap();
        store
            .update_page(tampered_page, PageType::Overflow, &bad_payload)
            .unwrap();
        let err = dir.read(&store, 11).unwrap_err();
        assert_eq!(err.code(), "FTS_CORRUPT_SEGMENT", "tampered chunk is corrupt");
        let page_err = read_segment(&store, placed.page).unwrap_err();
        assert_eq!(page_err.code, "FTS_CORRUPT_SEGMENT", "page-chain read reports corrupt");

        // Truncate the first chunk's cell: refused too.
        let first_payload = store.read_page(placed.page).unwrap();
        let first_cell = decode_payload(&first_payload).unwrap().cells[0].clone();
        let truncated = first_cell[..10].to_vec();
        let trunc_payload = chunk_page_payload(&truncated).unwrap();
        store
            .update_page(placed.page, PageType::Overflow, &trunc_payload)
            .unwrap();
        let err2 = dir.read(&store, 11).unwrap_err();
        assert_eq!(err2.code(), "FTS_CORRUPT_SEGMENT", "truncated chunk is corrupt");
        assert!(read_segment(&store, placed.page).is_err());

        // A broken directory page is refused on open.
        let dir_payload = store.read_page(DIR_ROOT_PAGE).unwrap();
        let mut dir_cell = decode_payload(&dir_payload).unwrap().cells[0].clone();
        let last_dir = dir_cell.len() - 1;
        dir_cell[last_dir] ^= 0xFF;
        let bad_dir = encode_payload(
            max_payload_size(DEFAULT_PAGE_SIZE),
            &catalog_header(),
            &[dir_cell],
        )
        .unwrap();
        store.update_page(DIR_ROOT_PAGE, PageType::Catalog, &bad_dir).unwrap();
        assert!(SegmentDirectory::open(&mut store).is_err());

        cleanup(&path);
    }
}
