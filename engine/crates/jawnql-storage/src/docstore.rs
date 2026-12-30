//! Native `DOCUMENT` storage wiring (slice 6b, job 00000719): canonical JDoc
//! documents and their off-page strings/blobs live in the `doc_store` page
//! space (`PageType::DocStore`) on the segment layer.
//!
//! [`Store::put_document`] encodes a [`Value`] with
//! [`jawnql_codec::jdoc::encode_document_with`], offering every string/bytes
//! value to the overflow placer: values over [`OVERFLOW_THRESHOLD`] bytes are
//! placed as chained `DocStore` segment pages and referenced from the JDoc
//! overflow table by an `OverflowRef` whose page is the segment's first page
//! (offset 0). Placed bytes run through the store compression policy
//! (`choose_compression`, `Overflow` class): a compressible value is stored
//! as its self-describing `EncodedFrame` bytes with the frame's codec id in
//! the overflow entry (`stored_len` then covers the frame, `original_len`
//! the value); `none`/incompressible values stay raw with codec id 0, so
//! documents written before compression existed still resolve. The resolver
//! decodes purely from the entry + frame metadata, independent of the
//! reopening store's policy. The storage crate owns encryption, WAL,
//! checkpoint and page framing; the segment layer owns checksums.
//!
//! [`Store::read_document`] / [`Store::document_path`] reopen the root
//! segment and read through `Jdoc` offset navigation, resolving overflow
//! entries by following their segment chains; a path read only resolves the
//! off-page values that path actually touches.
//!
//! The first storage path index ([`Store::put_path_index`]) resolves one path
//! per `(document page, path)` pair, keys each hit with the order-preserving
//! [`crate::row::encode_index_key`], sorts entries by key bytes and stores
//! the sorted entry list as a `DocStore` segment. Callers needing compound
//! keys pass several paths per document and group adjacent entries by page;
//! planner-side index selection is the query layer's job, not this module's.

use jawnql_codec::jdoc::{
    encode_document_with, EncodeOptions, Jdoc, JdocError, OverflowKind, OverflowRef,
};
use jawnql_codec::{choose_compression, CodecId, CollectionClass, EncodedFrame};
use jawnql_page::PageType;
use jawnql_types::{PathSegment, Value};

use crate::row::encode_index_key;
use crate::{StorageError, Store};

/// Strings/blobs longer than this many bytes are placed off-page in
/// `doc_store` segments instead of inline in the JDoc root segment.
pub const OVERFLOW_THRESHOLD: usize = 512;

fn jdoc_storage_error(err: JdocError) -> StorageError {
    StorageError::new(err.code(), err.to_string())
}

/// One sorted entry of a storage path index: the order-preserving key bytes
/// for the resolved value, the document page it came from and the path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PathIndexEntry {
    pub key: Vec<u8>,
    pub page: u64,
    pub path: String,
}

impl Store {
    /// Encode `value` as a canonical JDoc document in `doc_store`: large
    /// strings/blobs go to their own chained `DocStore` segments (overflow
    /// table entries), then the root document bytes are placed as a
    /// `DocStore` segment. Returns the root segment's first page; stage the
    /// result in the current transaction so the caller commits as usual.
    pub fn put_document(&mut self, value: &Value) -> Result<u64, StorageError> {
        let root = encode_document_with(
            value,
            &EncodeOptions::default(),
            |kind: OverflowKind, data: &[u8]| {
                let _ = kind;
                if data.len() <= OVERFLOW_THRESHOLD {
                    return Ok(None);
                }
                // Compression policy for off-page values: the Overflow
                // class under the store policy (threshold + incompressible
                // detection included). None/incompressible stays raw.
                let frame = choose_compression(
                    &self.policy,
                    CollectionClass::Overflow,
                    data,
                    0,
                    &mut self.tracker,
                )
                .map_err(|e| {
                    JdocError::Malformed(format!("doc_store overflow compression: {e}"))
                })?;
                let (stored, codec_id) = if frame.codec == CodecId::None {
                    (data.to_vec(), 0u8)
                } else {
                    let codec_id = frame.codec.as_u8();
                    (frame.to_bytes(), codec_id)
                };
                let placed = self
                    .put_segment(PageType::DocStore, &stored)
                    .map_err(|e| JdocError::Malformed(e.message.clone()))?;
                Ok(Some(OverflowRef {
                    page: placed.page,
                    offset: 0,
                    stored_len: placed.len as u32,
                    original_len: data.len() as u32,
                    codec_id,
                }))
            },
        )
        .map_err(jdoc_storage_error)?;
        let placed = self.put_segment(PageType::DocStore, &root)?;
        Ok(placed.page)
    }

    /// Resolve one `doc_store` overflow entry by following its segment
    /// chain. Segment bytes are the stored value itself (codec 0), so the
    /// declared lengths must agree exactly.
    fn resolve_doc_overflow(
        &self,
        reference: &OverflowRef,
    ) -> Result<Vec<u8>, JdocError> {
        let malformed = |msg: String| JdocError::Malformed(msg);
        if reference.offset != 0 {
            return Err(malformed(format!(
                "doc_store overflow entry for page {} has offset {} (segment values start at 0)",
                reference.page, reference.offset
            )));
        }
        let (bytes, _pages) = self
            .read_segment_from(reference.page)
            .map_err(|e| malformed(format!("doc_store overflow page {}: {}", reference.page, e.message)))?;
        if bytes.len() as u64 != reference.stored_len as u64 {
            return Err(malformed(format!(
                "doc_store overflow page {} holds {} stored bytes, entry declares {}",
                reference.page,
                bytes.len(),
                reference.stored_len
            )));
        }
        if reference.codec_id == 0 {
            if bytes.len() as u64 != reference.original_len as u64 {
                return Err(malformed(format!(
                    "doc_store overflow page {} holds {} raw bytes, entry declares {} original",
                    reference.page,
                    bytes.len(),
                    reference.original_len
                )));
            }
            return Ok(bytes);
        }
        // Compressed placement: segment bytes are the self-describing
        // EncodedFrame; decode from frame metadata, not store policy.
        let frame = EncodedFrame::from_bytes(&bytes).map_err(|e| {
            malformed(format!("doc_store overflow frame on page {}: {e}", reference.page))
        })?;
        if frame.codec.as_u8() != reference.codec_id || frame.original_len != reference.original_len {
            return Err(malformed(format!(
                "doc_store overflow frame metadata disagrees with entry for page {}",
                reference.page
            )));
        }
        let decoded = frame.decode().map_err(|e| {
            malformed(format!("doc_store overflow decode on page {}: {e}", reference.page))
        })?;
        if decoded.len() as u64 != reference.original_len as u64 {
            return Err(malformed(format!(
                "doc_store overflow page {} decoded to {} bytes, entry declares {}",
                reference.page,
                decoded.len(),
                reference.original_len
            )));
        }
        Ok(decoded)
    }

    /// Open the JDoc document whose root segment starts at `page`, resolving
    /// overflow through `doc_store` segment chains.
    pub fn read_document(&self, page: u64) -> Result<Value, StorageError> {
        let (bytes, _pages) = self.read_segment_from(page)?;
        let doc = Jdoc::open_default(&bytes).map_err(jdoc_storage_error)?;
        let resolver = |reference: &OverflowRef| self.resolve_doc_overflow(reference);
        doc.to_value(Some(&resolver)).map_err(jdoc_storage_error)
    }

    /// Read one path (`"a.b"`, `"items[2].name"`, …) of the document at
    /// `page` through JDoc offset navigation without decoding the whole
    /// document; `Ok(None)` when the path is absent.
    pub fn document_path(&self, page: u64, path: &str) -> Result<Option<Value>, StorageError> {
        let (bytes, _pages) = self.read_segment_from(page)?;
        let doc = Jdoc::open_default(&bytes).map_err(jdoc_storage_error)?;
        let resolver = |reference: &OverflowRef| self.resolve_doc_overflow(reference);
        doc.get_path(path, Some(&resolver)).map_err(jdoc_storage_error)
    }

    /// Build the first storage path index over `(document page, path)`
    /// pairs: resolve each path, key it with [`encode_index_key`], sort by
    /// key bytes (then page, then path) and store the entry list as a
    /// `DocStore` segment. Pairs whose path is absent are skipped. Returns
    /// the index segment's first page.
    pub fn put_path_index(&mut self, docs: &[(u64, &str)]) -> Result<u64, StorageError> {
        let mut entries: Vec<PathIndexEntry> = Vec::new();
        for &(page, path) in docs {
            if let Some(value) = self.document_path(page, path)? {
                entries.push(PathIndexEntry {
                    key: encode_index_key(&[Some(value)]),
                    page,
                    path: path.to_string(),
                });
            }
        }
        entries.sort_by(|a, b| {
            a.key
                .cmp(&b.key)
                .then_with(|| a.page.cmp(&b.page))
                .then_with(|| a.path.cmp(&b.path))
        });
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&(entries.len() as u32).to_le_bytes());
        for entry in &entries {
            bytes.extend_from_slice(&(entry.key.len() as u32).to_le_bytes());
            bytes.extend_from_slice(&entry.key);
            bytes.extend_from_slice(&entry.page.to_le_bytes());
            bytes.extend_from_slice(&(entry.path.len() as u32).to_le_bytes());
            bytes.extend_from_slice(entry.path.as_bytes());
        }
        let placed = self.put_segment(PageType::DocStore, &bytes)?;
        Ok(placed.page)
    }

    /// Read back a path index built by [`Store::put_path_index`], verifying
    /// the entries are still in sorted key order.
    pub fn read_path_index(&self, page: u64) -> Result<Vec<PathIndexEntry>, StorageError> {
        let corrupt = |msg: String| StorageError::new("PATH_INDEX_CORRUPT", msg);
        let (bytes, _pages) = self.read_segment_from(page)?;
        let mut at = 0usize;
        let take = |at: &mut usize, n: usize| -> Result<&[u8], StorageError> {
            let end = at
                .checked_add(n)
                .ok_or_else(|| corrupt("length overflow in path index".to_string()))?;
            if end > bytes.len() {
                return Err(corrupt(format!(
                    "truncated path index: need {n} bytes at {at}, have {}",
                    bytes.len() - *at
                )));
            }
            let slice = &bytes[*at..end];
            *at = end;
            Ok(slice)
        };
        let count = {
            let raw = take(&mut at, 4)?;
            u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]) as usize
        };
        let mut entries = Vec::with_capacity(count.min(1024));
        for _ in 0..count {
            let key_len = {
                let raw = take(&mut at, 4)?;
                u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]) as usize
            };
            let key = take(&mut at, key_len)?.to_vec();
            let page_raw = take(&mut at, 8)?;
            let doc_page = u64::from_le_bytes([
                page_raw[0], page_raw[1], page_raw[2], page_raw[3], page_raw[4], page_raw[5],
                page_raw[6], page_raw[7],
            ]);
            let path_len = {
                let raw = take(&mut at, 4)?;
                u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]) as usize
            };
            let path_bytes = take(&mut at, path_len)?;
            let path = std::str::from_utf8(path_bytes)
                .map_err(|_| corrupt("path index path is not UTF-8".to_string()))?
                .to_string();
            entries.push(PathIndexEntry { key, page: doc_page, path });
        }
        if at != bytes.len() {
            return Err(corrupt(format!(
                "path index has {} trailing bytes",
                bytes.len() - at
            )));
        }
        for pair in entries.windows(2) {
            let ordered = pair[0].key < pair[1].key
                || (pair[0].key == pair[1].key && pair[0].page <= pair[1].page);
            if !ordered {
                return Err(corrupt("path index entries are not in sorted key order".to_string()));
            }
        }
        Ok(entries)
    }

    /// Exact-key lookup over a persisted path index: document pages whose
    /// indexed key equals `key` (in `encode_index_key` form), in index
    /// (key) order. Planner-ready: the query layer passes its encoded
    /// probe key and reads pages back through `read_document`.
    pub fn path_index_lookup(
        &self,
        index_page: u64,
        key: &[u8],
    ) -> Result<Vec<u64>, StorageError> {
        Ok(self
            .read_path_index(index_page)?
            .iter()
            .filter(|e| e.key == key)
            .map(|e| e.page)
            .collect())
    }

    /// Prefix scan over a persisted path index: entries whose key bytes
    /// start with `prefix` (e.g. a truncated `encode_index_key` probe for
    /// prefix-compressed matching), in index order.
    pub fn path_index_scan(
        &self,
        index_page: u64,
        prefix: &[u8],
    ) -> Result<Vec<PathIndexEntry>, StorageError> {
        Ok(self
            .read_path_index(index_page)?
            .into_iter()
            .filter(|e| e.key.starts_with(prefix))
            .collect())
    }

    /// Inclusive key-range scan (`lo <= key <= hi`) over a persisted path
    /// index, in index order.
    pub fn path_index_range(
        &self,
        index_page: u64,
        lo: &[u8],
        hi: &[u8],
    ) -> Result<Vec<PathIndexEntry>, StorageError> {
        Ok(self
            .read_path_index(index_page)?
            .into_iter()
            .filter(|e| e.key.as_slice() >= lo && e.key.as_slice() <= hi)
            .collect())
    }

    /// The document's dynamic field names (the JDoc key table, sorted).
    pub fn document_keys(&self, page: u64) -> Result<Vec<String>, StorageError> {
        let (bytes, _pages) = self.read_segment_from(page)?;
        let doc = Jdoc::open_default(&bytes).map_err(jdoc_storage_error)?;
        Ok(doc.keys().iter().map(|k| k.to_string()).collect())
    }

    /// One dynamic field by exact field name (no path parsing: dots in
    /// field names are literal), resolved through overflow if needed.
    pub fn document_field(
        &self,
        page: u64,
        field: &str,
    ) -> Result<Option<Value>, StorageError> {
        let (bytes, _pages) = self.read_segment_from(page)?;
        let doc = Jdoc::open_default(&bytes).map_err(jdoc_storage_error)?;
        let resolver = |reference: &OverflowRef| self.resolve_doc_overflow(reference);
        doc.get(
            &[PathSegment::Key(field.to_string())],
            Some(&resolver),
        )
        .map_err(jdoc_storage_error)
    }

    /// Whether the document has a dynamic field with this exact name.
    pub fn document_has_field(&self, page: u64, field: &str) -> Result<bool, StorageError> {
        Ok(self.document_field(page, field)?.is_some())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "jawnql-docstore-{tag}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("doc.jawnql")
    }

    fn key() -> [u8; 32] {
        [0x5B; 32]
    }

    fn sample_doc(big: &str) -> Value {
        Value::object_from(vec![
            (
                "name".to_string(),
                Value::Text("widget".to_string()),
            ),
            ("n".to_string(), Value::Int(42)),
            (
                "items".to_string(),
                Value::Array(vec![Value::object_from(vec![(
                    "sku".to_string(),
                    Value::Text("a-1".to_string()),
                )])]),
            ),
            ("blob".to_string(), Value::Text(big.to_string())),
        ])
    }

    #[test]
    fn document_round_trip_with_offpage_string_survives_reopen() {
        let path = temp_path("roundtrip");
        let big = "x".repeat(5_000);
        let doc = sample_doc(&big);
        let page = {
            let mut store = Store::create(&path, &key(), 0, crate::StoreOptions::default()).unwrap();
            let page = store.put_document(&doc).unwrap();
            store.commit().unwrap();
            // A path read sees inline values without touching the blob, and
            // the off-page value resolves when its own path is read.
            assert_eq!(
                store.document_path(page, "name").unwrap(),
                Some(Value::Text("widget".to_string()))
            );
            assert_eq!(
                store.document_path(page, "items[0].sku").unwrap(),
                Some(Value::Text("a-1".to_string()))
            );
            assert_eq!(store.document_path(page, "missing").unwrap(), None);
            assert_eq!(
                store.document_path(page, "blob").unwrap(),
                Some(Value::Text(big.clone()))
            );
            assert_eq!(store.read_document(page).unwrap(), doc);
            store.checkpoint().unwrap();
            page
        };
        // WAL/checkpoint recovery: the document still reads after reopening.
        let reopened = Store::open(&path, &key()).unwrap();
        assert_eq!(reopened.read_document(page).unwrap(), doc);
        assert_eq!(
            reopened.document_path(page, "blob").unwrap(),
            Some(Value::Text(big))
        );
        drop(reopened);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn overflow_compression_shrinks_and_round_trips() {
        let path = temp_path("compress");
        let big = "abc123 ".repeat(2000);
        let doc = sample_doc(&big);
        // codec_id 2 = zstd policy for this store.
        let options = crate::StoreOptions { codec_id: 2, ..crate::StoreOptions::default() };
        let page = {
            let mut store = Store::create(&path, &key(), 0, options).unwrap();
            let page = store.put_document(&doc).unwrap();
            let (root_bytes, _pages) = store.read_segment_from(page).unwrap();
            let open = Jdoc::open_default(&root_bytes).unwrap();
            let overflow = open.overflow();
            assert_eq!(overflow.len(), 1, "the big string went off-page");
            assert_ne!(overflow[0].codec_id, 0, "compressible overflow is stored compressed");
            assert!(
                (overflow[0].stored_len as usize) < overflow[0].original_len as usize,
                "stored {} < original {}",
                overflow[0].stored_len,
                overflow[0].original_len
            );
            assert_eq!(store.read_document(page).unwrap(), doc);
            store.commit().unwrap();
            store.checkpoint().unwrap();
            page
        };
        // Reopen derives a no-compression policy; decoding follows the
        // stored frame metadata, so the document still resolves.
        let reopened = Store::open(&path, &key()).unwrap();
        assert_eq!(reopened.read_document(page).unwrap(), doc);
        assert_eq!(
            reopened.document_path(page, "blob").unwrap(),
            Some(Value::Text(big))
        );
        drop(reopened);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn path_index_lookup_scan_range_and_dynamic_fields() {
        let path = temp_path("index-api");
        let mut store = Store::create(&path, &key(), 0, crate::StoreOptions::default()).unwrap();
        let mut docs = Vec::new();
        for (name, n) in [("gamma", 3i64), ("alpha", 1), ("beta", 2)] {
            let doc = Value::object_from(vec![
                ("name".to_string(), Value::Text(name.to_string())),
                ("n".to_string(), Value::Int(n)),
            ]);
            docs.push(store.put_document(&doc).unwrap());
        }
        store.commit().unwrap();
        let pairs: Vec<(u64, &str)> = docs.iter().map(|&p| (p, "name")).collect();
        let index_page = store.put_path_index(&pairs).unwrap();
        store.commit().unwrap();

        let key = |s: &str| encode_index_key(&[Some(Value::Text(s.to_string()))]);
        assert_eq!(store.path_index_lookup(index_page, &key("beta")).unwrap(), vec![docs[2]]);
        assert!(store.path_index_lookup(index_page, &key("delta")).unwrap().is_empty());
        let prefix_hit = store.path_index_scan(index_page, &key("beta")[..3]).unwrap();
        assert_eq!(prefix_hit.len(), 1);
        assert_eq!(prefix_hit[0].page, docs[2]);
        let ranged = store.path_index_range(index_page, &key("alpha"), &key("beta")).unwrap();
        assert_eq!(
            ranged.iter().map(|e| e.page).collect::<Vec<_>>(),
            vec![docs[1], docs[2]]
        );
        // Verification increment (719d): every lookup/range hit resolves
        // back to the document whose field probes to that key.
        for entry in &ranged {
            let probed = store.document_field(entry.page, "name").unwrap();
            assert_eq!(encode_index_key(&[probed]), entry.key);
        }
        for page in store.path_index_lookup(index_page, &key("gamma")).unwrap() {
            assert_eq!(
                store.document_field(page, "name").unwrap(),
                Some(Value::Text("gamma".to_string()))
            );
        }

        // Dynamic fields over the stored documents themselves.
        assert_eq!(
            store.document_keys(docs[0]).unwrap(),
            vec!["n".to_string(), "name".to_string()]
        );
        assert_eq!(
            store.document_field(docs[0], "name").unwrap(),
            Some(Value::Text("gamma".to_string()))
        );
        assert!(store.document_has_field(docs[0], "n").unwrap());
        assert!(!store.document_has_field(docs[0], "missing").unwrap());
        drop(store);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn path_index_is_sorted_by_key_and_points_at_documents() {
        let path = temp_path("index");
        let mut store = Store::create(&path, &key(), 0, crate::StoreOptions::default()).unwrap();
        let mut docs = Vec::new();
        for (name, n) in [("gamma", 3i64), ("alpha", 1), ("beta", 2)] {
            let doc = Value::object_from(vec![
                ("name".to_string(), Value::Text(name.to_string())),
                ("n".to_string(), Value::Int(n)),
            ]);
            docs.push(store.put_document(&doc).unwrap());
        }
        store.commit().unwrap();
        let pairs: Vec<(u64, &str)> = docs.iter().map(|&p| (p, "name")).collect();
        let index_page = store.put_path_index(&pairs).unwrap();
        store.commit().unwrap();
        let entries = store.read_path_index(index_page).unwrap();
        assert_eq!(entries.len(), 3);
        // Sorted by encoded key: alpha < beta < gamma, pages follow along.
        assert_eq!(
            entries.iter().map(|e| e.page).collect::<Vec<_>>(),
            vec![docs[1], docs[2], docs[0]]
        );
        assert!(entries.windows(2).all(|w| w[0].key < w[1].key));
        assert!(entries.iter().all(|e| e.path == "name"));
        drop(store);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }
}
