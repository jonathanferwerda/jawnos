//! Placement of serialized FTS/vector segments in the jawnql page/WAL layer.
//!
//! Slice 5 (job 705) persistence bridge. The in-memory [`crate::FtsIndex`]
//! segment format is opaque to the storage crate: this module packs one
//! serialized segment into a leaf page cell and stages it through the public
//! [`jawnql_storage::Store`] transaction API. The storage crate owns
//! encryption, WAL, checkpoint and page framing; FTS owns only the cell
//! bytes and the segment magic/format.
//!
//! Current scope is one segment per data page. Larger segments still need
//! the page layer's overflow/multi-page placement plus an FTS segment-id to
//! page map; that remainder is tracked in `docs/jawnql.md`.

use std::path::Path;

use jawnql_page::{
    decode_payload, encode_payload, PageType, PayloadHeader, DEFAULT_PAGE_SIZE,
    PAYLOAD_FLAG_LEAF,
};
use jawnql_storage::{max_payload_size, StorageError, Store, StoreOptions};

/// The data page allocated for a placed segment and its encoded payload size.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PlacedSegment {
    pub page: u64,
    pub payload_len: usize,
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

/// Build the encrypted-store page payload that carries one FTS segment cell.
pub fn segment_page_payload(segment: &[u8]) -> Result<Vec<u8>, StorageError> {
    let max_payload = max_payload_size(DEFAULT_PAGE_SIZE);
    let payload = encode_payload(max_payload, &leaf_header(), &[segment.to_vec()])?;
    Ok(payload)
}

/// Allocate and stage one data page containing `segment`. The caller commits
/// the store transaction; group commit batching belongs to the storage slice.
pub fn place_segment(store: &mut Store, segment: &[u8]) -> Result<PlacedSegment, StorageError> {
    let payload = segment_page_payload(segment)?;
    let page = store.put_page(PageType::BtreeLeaf, &payload)?;
    Ok(PlacedSegment { page, payload_len: payload.len() })
}

/// Read one placed segment page and return its single cell bytes.
pub fn read_segment(store: &Store, page: u64) -> Result<Vec<u8>, StorageError> {
    let payload = store.read_page(page)?;
    let decoded = decode_payload(&payload)?;
    if decoded.cells.len() != 1 {
        return Err(StorageError::format(format!(
            "FTS segment page {page} has {} cells, expected 1",
            decoded.cells.len()
        )));
    }
    Ok(decoded.cells.into_iter().next().unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use super::*;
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
}
