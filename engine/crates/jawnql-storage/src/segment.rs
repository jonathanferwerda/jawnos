//! Generic opaque segments in the encrypted page/WAL layer (slice 7): a
//! caller-owned byte payload (a `JQREP1` replication feed frame, a compressed
//! outbox container, ...) placed across one or more chained pages through the
//! public [`Store`] API.
//!
//! Each chunk page carries exactly one encoded page cell:
//! `JQSEG1\0\0 | segment_len u64 | part u32 | total u32 | next_page u64 |
//! crc32 u32 | data`. The storage crate owns encryption, WAL, checkpoint and
//! page framing; the caller owns the segment bytes. Reading validates the
//! chain, the part numbering, the declared length and every chunk checksum;
//! any mismatch is `SEGMENT_CORRUPT`.

use jawnql_page::{
    decode_payload, encode_payload, PageType, PayloadHeader, PAYLOAD_FLAG_LEAF,
    PAYLOAD_HEADER_LEN,
};

use crate::{max_payload_size, StorageError, Store};

/// Chunk cell magic for a placed segment page.
pub const SEGMENT_CHUNK_MAGIC: &[u8; 8] = b"JQSEG1\0\0";
/// Chunk header: magic + segment_len + part + total + next_page + crc.
const CHUNK_HEADER_LEN: usize = 8 + 8 + 4 + 4 + 8 + 4;
/// One cell pointer plus the page payload header.
const CELL_OVERHEAD: usize = PAYLOAD_HEADER_LEN + 2;

/// The data pages allocated for a placed segment. `page` is the first page
/// and `pages` the full chain (one entry for the single-page fast path).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlacedSegment {
    pub page: u64,
    pub pages: Vec<u64>,
    pub len: usize,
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

fn page_header(page_type: PageType) -> PayloadHeader {
    PayloadHeader {
        page_type,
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

fn encode_chunk(segment_len: u64, part: u32, total: u32, next_page: u64, data: &[u8]) -> Vec<u8> {
    let mut cell = Vec::with_capacity(CHUNK_HEADER_LEN + data.len());
    cell.extend_from_slice(SEGMENT_CHUNK_MAGIC);
    cell.extend_from_slice(&segment_len.to_le_bytes());
    cell.extend_from_slice(&part.to_le_bytes());
    cell.extend_from_slice(&total.to_le_bytes());
    cell.extend_from_slice(&next_page.to_le_bytes());
    cell.extend_from_slice(&crc32(data).to_le_bytes());
    cell.extend_from_slice(data);
    cell
}

struct ChunkHeader {
    segment_len: u64,
    part: u32,
    total: u32,
    next_page: u64,
    crc: u32,
    data_start: usize,
}

fn parse_chunk(cell: &[u8]) -> Result<ChunkHeader, String> {
    if cell.len() < CHUNK_HEADER_LEN || !cell.starts_with(SEGMENT_CHUNK_MAGIC) {
        return Err("not a segment chunk (bad magic or truncated header)".to_string());
    }
    let u64_at = |at: usize| u64::from_le_bytes(cell[at..at + 8].try_into().expect("8 bytes"));
    let u32_at = |at: usize| u32::from_le_bytes(cell[at..at + 4].try_into().expect("4 bytes"));
    Ok(ChunkHeader {
        segment_len: u64_at(8),
        part: u32_at(16),
        total: u32_at(20),
        next_page: u64_at(24),
        crc: u32_at(32),
        data_start: CHUNK_HEADER_LEN,
    })
}

fn read_cell(store: &Store, page: u64) -> Result<Vec<u8>, String> {
    let payload = store
        .read_page(page)
        .map_err(|e| format!("segment page {page}: {e}"))?;
    let decoded = decode_payload(&payload).map_err(|e| format!("segment page {page}: {e}"))?;
    if decoded.cells.len() != 1 {
        return Err(format!(
            "segment page {page} has {} cells, expected 1",
            decoded.cells.len()
        ));
    }
    Ok(decoded.cells.into_iter().next().unwrap_or_default())
}

impl Store {
    /// Data pages in the store, including staged pages (data pages start at
    /// page 2; pages 0 and 1 are the boot envelope and superblock slots).
    pub fn data_page_count(&self) -> u64 {
        self.pending_page_count.max(self.superblock.page_count)
    }

    /// Stage `bytes` as an opaque segment across one or more chained pages in
    /// the current transaction; the caller commits. Every page uses `page_type`.
    /// Return superseded segment pages to the freelist pool for reuse by
    /// later segment allocations in this store. Callers release only pages
    /// no longer referenced by the newest root/directory and already
    /// committed; the pool is persisted through the superblock freelist
    /// pointer at checkpoint and reloaded at open.
    pub fn release_pages(&mut self, pages: &[u64]) {
        for &page in pages {
            if page >= 2 && !self.free_pages.contains(&page) {
                self.free_pages.push(page);
            }
        }
    }

    /// Number of released pages currently available for reuse.
    pub fn free_page_count(&self) -> usize {
        self.free_pages.len()
    }

    fn alloc_segment_page(
        &mut self,
        page_type: PageType,
        placeholder: &[u8],
    ) -> Result<u64, StorageError> {
        if let Some(page) = self.free_pages.pop() {
            // A reused page may still sit in the cache under its old
            // contents, and reads consult the cache before staged writes;
            // evict it so the staged replacement is what reads back.
            self.cache.remove(&page);
            self.remove_read_cache(page);
            self.update_page(page, page_type, placeholder)?;
            Ok(page)
        } else {
            self.put_page(page_type, placeholder)
        }
    }

    pub fn put_segment(
        &mut self,
        page_type: PageType,
        bytes: &[u8],
    ) -> Result<PlacedSegment, StorageError> {
        let max_payload = max_payload_size(self.options.page_size);
        let chunk_cap = max_payload
            .saturating_sub(CELL_OVERHEAD + CHUNK_HEADER_LEN)
            .max(1);
        let total = if bytes.is_empty() {
            1
        } else {
            (bytes.len() + chunk_cap - 1) / chunk_cap
        };
        let total_len = bytes.len() as u64;
        // Allocate every page first so each chunk can carry the next pointer.
        let placeholder = encode_payload(max_payload, &page_header(page_type), &[Vec::new()])
            .map_err(|e| StorageError::format(format!("segment page encode: {e}")))?;
        let mut pages = Vec::with_capacity(total);
        for _ in 0..total {
            pages.push(self.alloc_segment_page(page_type, &placeholder)?);
        }
        if bytes.is_empty() {
            let cell = encode_chunk(0, 0, 1, 0, &[]);
            let payload = encode_payload(max_payload, &page_header(page_type), &[cell])
                .map_err(|e| StorageError::format(format!("segment page encode: {e}")))?;
            self.update_page(pages[0], page_type, &payload)?;
        } else {
            for (idx, chunk) in bytes.chunks(chunk_cap).enumerate() {
                let next_page = if idx + 1 < total { pages[idx + 1] } else { 0 };
                let cell = encode_chunk(total_len, idx as u32, total as u32, next_page, chunk);
                let payload = encode_payload(max_payload, &page_header(page_type), &[cell])
                    .map_err(|e| StorageError::format(format!("segment page encode: {e}")))?;
                self.update_page(pages[idx], page_type, &payload)?;
            }
        }
        let page = pages[0];
        Ok(PlacedSegment { page, pages, len: bytes.len() })
    }

    /// Read a segment placed by [`Store::put_segment`] from its page list,
    /// validating the chain, part numbering, length and checksums.
    pub fn read_segment(&self, pages: &[u64]) -> Result<Vec<u8>, StorageError> {
        let corrupt = |msg: String| StorageError::new("SEGMENT_CORRUPT", msg);
        if pages.is_empty() {
            return Err(corrupt("segment has no pages".to_string()));
        }
        let total = pages.len();
        let mut declared_len: Option<u64> = None;
        let mut out = Vec::new();
        for (idx, &page) in pages.iter().enumerate() {
            let cell = read_cell(self, page).map_err(&corrupt)?;
            let header = parse_chunk(&cell).map_err(|msg| corrupt(format!("page {page}: {msg}")))?;
            if header.total as usize != total {
                return Err(corrupt(format!(
                    "segment page {page} declares {} pages, list has {total}",
                    header.total
                )));
            }
            if header.part as usize != idx {
                return Err(corrupt(format!(
                    "segment page {page} is part {}, expected {idx}",
                    header.part
                )));
            }
            let expected_next = if idx + 1 < total { pages[idx + 1] } else { 0 };
            if header.next_page != expected_next {
                return Err(corrupt(format!(
                    "segment page {page} next pointer {} != {expected_next}",
                    header.next_page
                )));
            }
            match declared_len {
                None => declared_len = Some(header.segment_len),
                Some(len) if len != header.segment_len => {
                    return Err(corrupt(format!("segment length mismatch on page {page}")));
                }
                _ => {}
            }
            let data = &cell[header.data_start..];
            if crc32(data) != header.crc {
                return Err(corrupt(format!("segment checksum mismatch on page {page}")));
            }
            out.extend_from_slice(data);
        }
        let declared_len = declared_len.unwrap_or(0);
        if out.len() as u64 != declared_len {
            return Err(corrupt(format!(
                "segment length {} != declared {declared_len}",
                out.len()
            )));
        }
        Ok(out)
    }

    /// Read the segment starting at `first_page`, following its chunk chain,
    /// and return `(bytes, pages)`.
    pub fn read_segment_from(&self, first_page: u64) -> Result<(Vec<u8>, Vec<u64>), StorageError> {
        let corrupt = |msg: String| StorageError::new("SEGMENT_CORRUPT", msg);
        let mut pages = Vec::new();
        let mut page = first_page;
        let mut declared: Option<(u64, u32)> = None;
        loop {
            if pages.len() >= 65_536 {
                return Err(corrupt("segment chain too long".to_string()));
            }
            pages.push(page);
            let cell = read_cell(self, page).map_err(&corrupt)?;
            let header = parse_chunk(&cell).map_err(|msg| corrupt(format!("page {page}: {msg}")))?;
            match declared {
                None => {
                    if header.part != 0 {
                        return Err(corrupt(format!(
                            "segment chain starts at part {}, expected 0",
                            header.part
                        )));
                    }
                    declared = Some((header.segment_len, header.total));
                }
                Some((len, total)) => {
                    if len != header.segment_len || total != header.total {
                        return Err(corrupt(format!("segment header mismatch on page {page}")));
                    }
                }
            }
            if header.next_page == 0 {
                break;
            }
            if header.next_page == page {
                return Err(corrupt(format!("segment chain loops at page {page}")));
            }
            page = header.next_page;
        }
        let (_, total) = declared.unwrap_or((0, 0));
        if pages.len() as u32 != total {
            return Err(corrupt(format!(
                "segment chain has {} pages, declared {total}",
                pages.len()
            )));
        }
        let bytes = self.read_segment(&pages)?;
        Ok((bytes, pages))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_DB: AtomicU64 = AtomicU64::new(1);

    fn temp_path(tag: &str) -> PathBuf {
        let n = NEXT_DB.fetch_add(1, Ordering::SeqCst);
        let mut dir = std::env::temp_dir();
        dir.push(format!("jawnql-storage-seg-{}-{}-{}", std::process::id(), tag, n));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir.join("seg.jawnql")
    }

    fn key() -> [u8; 32] {
        [0x5A; 32]
    }

    #[test]
    fn segment_round_trips_one_page_and_chained_pages() {
        let path = temp_path("roundtrip");
        let mut store = Store::create(&path, &key(), 0, crate::StoreOptions::default()).unwrap();
        let small = b"JQREP1 small payload".to_vec();
        let placed = store.put_segment(PageType::ChangeFeed, &small).unwrap();
        assert_eq!(placed.pages.len(), 1, "one-page fast path");
        assert_eq!(placed.len, small.len());
        let big: Vec<u8> = (0..40_000u32).map(|i| (i % 251) as u8).collect();
        let placed_big = store.put_segment(PageType::ChangeFeed, &big).unwrap();
        assert!(placed_big.pages.len() > 1, "large segment chains pages");
        store.commit().unwrap();
        assert_eq!(store.read_segment(&placed.pages).unwrap(), small);
        assert_eq!(store.read_segment(&placed_big.pages).unwrap(), big);
        let (bytes, pages) = store.read_segment_from(placed_big.page).unwrap();
        assert_eq!(bytes, big);
        assert_eq!(pages, placed_big.pages);
        drop(store);

        let reopened = Store::open(&path, &key()).unwrap();
        assert_eq!(reopened.data_page_count(), 2 + 1 + placed_big.pages.len() as u64);
        assert_eq!(reopened.read_segment(&placed_big.pages).unwrap(), big);
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn segment_corruption_is_reported() {
        let path = temp_path("corrupt");
        let mut store = Store::create(&path, &key(), 0, crate::StoreOptions::default()).unwrap();
        let big: Vec<u8> = (0..40_000u32).map(|i| (i % 253) as u8).collect();
        let placed = store.put_segment(PageType::ChangeFeed, &big).unwrap();
        assert!(placed.pages.len() > 1);
        store.commit().unwrap();
        // A truncated page list, a wrong page list and a bad checksum all fail.
        assert!(store.read_segment(&placed.pages[..placed.pages.len() - 1]).is_err());
        let mut swapped = placed.pages.clone();
        swapped.swap(0, 1);
        assert!(store.read_segment(&swapped).is_err());
        let mut bad = placed.pages.clone();
        bad[1] = 2;
        let err = store.read_segment(&bad).unwrap_err();
        assert_eq!(err.code, "SEGMENT_CORRUPT");
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }
}
