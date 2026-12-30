//! First storage B+tree index (slice 3, job 00000795): sorted leaves over
//! chained segment pages plus an internal root segment, keyed by the
//! order-preserving bytes from [`crate::row::encode_index_key`].
//!
//! Layout: a leaf segment holds up to [`MAX_LEAF_ENTRIES`] entries
//! `(key, row_page)` sorted by key bytes; the root (internal) segment holds
//! one `(min_key, leaf_page, entry_count)` record per leaf in key order.
//! Lookup binary-searches the root for the last leaf whose min key is at or
//! below the target, then binary-searches that leaf. Range scans walk
//! leaves in order. Duplicate keys are allowed (multi-key indexes): lookup
//! returns the first match, range returns all of them. Rebuilding an index
//! allocates fresh segments (the old ones are reclaimed by the freelist
//! layer later); incremental insert balancing is future planner work.

use jawnql_page::PageType;

use crate::{StorageError, Store};

/// Maximum entries per leaf segment before [`Store::build_btree_index`]
/// splits into another leaf.
pub const MAX_LEAF_ENTRIES: usize = 32;

/// One index entry: order-preserving key bytes and the row page they
/// point at.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndexEntry {
    pub key: Vec<u8>,
    pub row_page: u64,
}

fn corrupt(message: String) -> StorageError {
    StorageError::new("BTREE_CORRUPT", message)
}

struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], StorageError> {
        let end = self
            .at
            .checked_add(n)
            .ok_or_else(|| corrupt("length overflow in btree node".to_string()))?;
        if end > self.bytes.len() {
            return Err(corrupt(format!(
                "truncated btree node: need {n} bytes at {}, have {}",
                self.at,
                self.bytes.len() - self.at
            )));
        }
        let slice = &self.bytes[self.at..end];
        self.at = end;
        Ok(slice)
    }

    fn u32(&mut self) -> Result<u32, StorageError> {
        let raw = self.take(4)?;
        Ok(u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]))
    }

    fn u64(&mut self) -> Result<u64, StorageError> {
        let raw = self.take(8)?;
        Ok(u64::from_le_bytes([
            raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
        ]))
    }

    fn key(&mut self) -> Result<Vec<u8>, StorageError> {
        let len = self.u32()? as usize;
        Ok(self.take(len)?.to_vec())
    }

    fn finish(&self) -> Result<(), StorageError> {
        if self.at != self.bytes.len() {
            return Err(corrupt(format!(
                "btree node has {} trailing bytes",
                self.bytes.len() - self.at
            )));
        }
        Ok(())
    }
}

fn encode_leaf(entries: &[IndexEntry]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&(entries.len() as u32).to_le_bytes());
    for entry in entries {
        out.extend_from_slice(&(entry.key.len() as u32).to_le_bytes());
        out.extend_from_slice(&entry.key);
        out.extend_from_slice(&entry.row_page.to_le_bytes());
    }
    out
}

fn decode_leaf(bytes: &[u8]) -> Result<Vec<IndexEntry>, StorageError> {
    let mut reader = Reader { bytes, at: 0 };
    let count = reader.u32()? as usize;
    let mut entries = Vec::with_capacity(count.min(1024));
    for _ in 0..count {
        let key = reader.key()?;
        let row_page = reader.u64()?;
        entries.push(IndexEntry { key, row_page });
    }
    reader.finish()?;
    Ok(entries)
}

struct LeafRef {
    min_key: Vec<u8>,
    page: u64,
    entry_count: u32,
}

fn encode_root(leaves: &[LeafRef]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&(leaves.len() as u32).to_le_bytes());
    for leaf in leaves {
        out.extend_from_slice(&(leaf.min_key.len() as u32).to_le_bytes());
        out.extend_from_slice(&leaf.min_key);
        out.extend_from_slice(&leaf.page.to_le_bytes());
        out.extend_from_slice(&leaf.entry_count.to_le_bytes());
    }
    out
}

fn decode_root(bytes: &[u8]) -> Result<Vec<LeafRef>, StorageError> {
    let mut reader = Reader { bytes, at: 0 };
    let count = reader.u32()? as usize;
    let mut leaves = Vec::with_capacity(count.min(1024));
    for _ in 0..count {
        let min_key = reader.key()?;
        let page = reader.u64()?;
        let entry_count = reader.u32()?;
        leaves.push(LeafRef { min_key, page, entry_count });
    }
    reader.finish()?;
    Ok(leaves)
}

impl Store {
    /// Build a B+tree index over `(key, row_page)` entries (keys already in
    /// [`crate::row::encode_index_key`] form): sort by key bytes, chunk
    /// into leaves of at most [`MAX_LEAF_ENTRIES`], persist leaves and the
    /// internal root as `BtreeLeaf`/`BtreeInternal` segments, and return
    /// the root segment's first page.
    pub fn build_btree_index(&mut self, entries: &[IndexEntry]) -> Result<u64, StorageError> {
        let mut sorted: Vec<IndexEntry> = entries.to_vec();
        sorted.sort_by(|a, b| a.key.cmp(&b.key).then_with(|| a.row_page.cmp(&b.row_page)));
        let mut leaves = Vec::new();
        for chunk in sorted.chunks(MAX_LEAF_ENTRIES) {
            let placed = self.put_segment(PageType::BtreeLeaf, &encode_leaf(chunk))?;
            leaves.push(LeafRef {
                min_key: chunk[0].key.clone(),
                page: placed.page,
                entry_count: chunk.len() as u32,
            });
        }
        let root = self.put_segment(PageType::BtreeInternal, &encode_root(&leaves))?;
        Ok(root.page)
    }

    fn read_leaves(&self, root_page: u64) -> Result<Vec<LeafRef>, StorageError> {
        let (bytes, _pages) = self.read_segment_from(root_page)?;
        decode_root(&bytes)
    }

    fn read_leaf(&self, page: u64) -> Result<Vec<IndexEntry>, StorageError> {
        let (bytes, _pages) = self.read_segment_from(page)?;
        decode_leaf(&bytes)
    }

    /// Incremental insert without a full rebuild: rewrite only the target
    /// leaf (splitting it in half when it exceeds [`MAX_LEAF_ENTRIES`])
    /// plus the root segment, release the superseded leaf/root pages to
    /// the freelist, and return the new root page.
    pub fn btree_insert(
        &mut self,
        root_page: u64,
        entry: IndexEntry,
    ) -> Result<u64, StorageError> {
        let mut leaves = self.read_leaves(root_page)?;
        let old_root_pages = self.read_segment_from(root_page)?.1;
        if leaves.is_empty() {
            // Release before allocating: nothing live points at the old
            // root any more, and its pages may be reused immediately.
            self.release_pages(&old_root_pages);
            let leaf = self.put_segment(PageType::BtreeLeaf, &encode_leaf(std::slice::from_ref(&entry)))?;
            leaves.push(LeafRef {
                min_key: entry.key.clone(),
                page: leaf.page,
                entry_count: 1,
            });
            let root = self.put_segment(PageType::BtreeInternal, &encode_root(&leaves))?;
            return Ok(root.page);
        }
        let idx = match leaves.partition_point(|leaf| leaf.min_key.as_slice() <= entry.key.as_slice()) {
            0 => 0,
            n => n - 1,
        };
        let old_leaf_page = leaves[idx].page;
        let old_leaf_pages = self.read_segment_from(old_leaf_page)?.1;
        let mut entries = self.read_leaf(old_leaf_page)?;
        let at = entries.partition_point(|e| e.key.as_slice() <= entry.key.as_slice());
        entries.insert(at, entry);
        // Contents are decoded in memory now; release the superseded leaf
        // and root pages before allocating their replacements so the
        // allocator can safely reuse them.
        self.release_pages(&old_leaf_pages);
        self.release_pages(&old_root_pages);
        if entries.len() <= MAX_LEAF_ENTRIES {
            let placed = self.put_segment(PageType::BtreeLeaf, &encode_leaf(&entries))?;
            leaves[idx] = LeafRef {
                min_key: entries[0].key.clone(),
                page: placed.page,
                entry_count: entries.len() as u32,
            };
        } else {
            let mid = entries.len() / 2;
            let right = entries.split_off(mid);
            let left_placed = self.put_segment(PageType::BtreeLeaf, &encode_leaf(&entries))?;
            let right_placed = self.put_segment(PageType::BtreeLeaf, &encode_leaf(&right))?;
            let right_ref = LeafRef {
                min_key: right[0].key.clone(),
                page: right_placed.page,
                entry_count: right.len() as u32,
            };
            leaves[idx] = LeafRef {
                min_key: entries[0].key.clone(),
                page: left_placed.page,
                entry_count: entries.len() as u32,
            };
            leaves.insert(idx + 1, right_ref);
        }
        let root = self.put_segment(PageType::BtreeInternal, &encode_root(&leaves))?;
        Ok(root.page)
    }

    /// Point lookup by key bytes: first matching row page, if any.
    pub fn btree_lookup(&self, root_page: u64, key: &[u8]) -> Result<Option<u64>, StorageError> {
        let leaves = self.read_leaves(root_page)?;
        // Last leaf whose min key is at or below the target.
        let idx = match leaves.partition_point(|leaf| leaf.min_key.as_slice() <= key) {
            0 => return Ok(None),
            n => n - 1,
        };
        let entries = self.read_leaf(leaves[idx].page)?;
        let at = entries.partition_point(|e| e.key.as_slice() < key);
        match entries.get(at) {
            Some(entry) if entry.key == key => Ok(Some(entry.row_page)),
            _ => Ok(None),
        }
    }

    /// Inclusive key-range scan (`lo <= key <= hi`) in key order.
    pub fn btree_range(
        &self,
        root_page: u64,
        lo: &[u8],
        hi: &[u8],
    ) -> Result<Vec<IndexEntry>, StorageError> {
        let leaves = self.read_leaves(root_page)?;
        let mut out = Vec::new();
        for leaf in &leaves {
            if leaf.min_key.as_slice() > hi {
                break;
            }
            for entry in self.read_leaf(leaf.page)? {
                if entry.key.as_slice() >= lo && entry.key.as_slice() <= hi {
                    out.push(entry);
                }
            }
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::row::encode_index_key;
    use jawnql_types::Value;
    use std::path::PathBuf;

    fn temp_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("jawnql-btree-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("btree.jawnql")
    }

    fn int_key(v: i64) -> Vec<u8> {
        encode_index_key(&[Some(Value::Int(v))])
    }

    #[test]
    fn incremental_insert_splits_and_survives_reopen() {
        let path = temp_path("incremental");
        let mut store = Store::create(&path, &[0x6B; 32], 0, crate::StoreOptions::default()).unwrap();
        let mut root = store.build_btree_index(&[]).unwrap();
        for v in 0..40i64 {
            root = store.btree_insert(root, IndexEntry { key: int_key(v), row_page: 200 + v as u64 }).unwrap();
        }
        // Insert below every existing min key and a duplicate key.
        root = store.btree_insert(root, IndexEntry { key: int_key(-5), row_page: 195 }).unwrap();
        root = store.btree_insert(root, IndexEntry { key: int_key(7), row_page: 207 }).unwrap();
        store.commit().unwrap();
        for v in [0i64, 7, 20, 39] {
            assert_eq!(store.btree_lookup(root, &int_key(v)).unwrap(), Some(200 + v as u64));
        }
        assert_eq!(store.btree_lookup(root, &int_key(-5)).unwrap(), Some(195));
        let dup = store.btree_range(root, &int_key(7), &int_key(7)).unwrap();
        assert_eq!(dup.len(), 2, "duplicate keys both survive insert");
        store.checkpoint().unwrap();
        drop(store);
        let reopened = Store::open(&path, &[0x6B; 32]).unwrap();
        assert_eq!(reopened.btree_lookup(root, &int_key(33)).unwrap(), Some(233));
        drop(reopened);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn build_lookup_and_range_over_multiple_leaves() {
        let path = temp_path("multi-leaf");
        let mut store = Store::create(&path, &[0x6B; 32], 0, crate::StoreOptions::default()).unwrap();
        // 40 entries (inserted in reverse) force a second leaf at 32.
        let entries: Vec<IndexEntry> = (0..40i64)
            .rev()
            .map(|v| IndexEntry { key: int_key(v), row_page: 100 + v as u64 })
            .collect();
        let root = store.build_btree_index(&entries).unwrap();
        store.commit().unwrap();
        for v in [0i64, 1, 31, 32, 39] {
            assert_eq!(store.btree_lookup(root, &int_key(v)).unwrap(), Some(100 + v as u64));
        }
        assert_eq!(store.btree_lookup(root, &int_key(99)).unwrap(), None);
        assert_eq!(store.btree_lookup(root, &int_key(-1)).unwrap(), None);
        let range = store.btree_range(root, &int_key(5), &int_key(9)).unwrap();
        assert_eq!(
            range.iter().map(|e| e.row_page).collect::<Vec<_>>(),
            vec![105, 106, 107, 108, 109]
        );
        assert_eq!(
            store.btree_range(root, &int_key(100), &int_key(200)).unwrap().len(),
            0
        );
        drop(store);
        let reopened = Store::open(&path, &[0x6B; 32]).unwrap();
        assert_eq!(reopened.btree_lookup(root, &int_key(17)).unwrap(), Some(117));
        drop(reopened);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }
}
