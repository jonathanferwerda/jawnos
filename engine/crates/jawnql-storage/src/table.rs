//! Storage-backed table CRUD (slice 3, job 00000795): rows encoded with the
//! compact row codec ([`crate::row`]) into `BtreeLeaf` segment pages, and a
//! persisted row directory segment listing the table's row pages in
//! insertion order.
//!
//! Every mutation rewrites the directory segment and returns its new first
//! page (the caller keeps the current directory page, e.g. in its catalog
//! row); superseded row/directory segments are reclaimed by the freelist
//! layer later. Rows are validated against the catalog [`TableDef`]
//! (arity, and SQL NULL only in nullable columns) before they are written.
//! Index maintenance is the caller's job via
//! [`Store::build_btree_index`] over [`crate::row::encode_index_key`] keys.

use jawnql_page::PageType;
use jawnql_types::Row;

use crate::catalog::TableDef;
use crate::row::{decode_row, encode_row};
use crate::{StorageError, Store};

/// Validate a row against a table definition: exact arity, and `None`
/// (SQL NULL) only where the column is nullable.
pub fn validate_row(table: &TableDef, row: &Row) -> Result<(), StorageError> {
    if row.len() != table.columns.len() {
        return Err(StorageError::new(
            "ROW_INVALID",
            format!(
                "table {} expects {} columns, row has {}",
                table.name,
                table.columns.len(),
                row.len()
            ),
        ));
    }
    for (value, column) in row.iter().zip(&table.columns) {
        if value.is_none() && !column.nullable {
            return Err(StorageError::new(
                "ROW_INVALID",
                format!("column {} of table {} is not nullable", column.name, table.name),
            ));
        }
    }
    Ok(())
}

fn corrupt(message: String) -> StorageError {
    StorageError::new("ROW_DIRECTORY_CORRUPT", message)
}

fn encode_directory(pages: &[u64]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&(pages.len() as u32).to_le_bytes());
    for page in pages {
        out.extend_from_slice(&page.to_le_bytes());
    }
    out
}

fn decode_directory(bytes: &[u8]) -> Result<Vec<u64>, StorageError> {
    if bytes.len() < 4 || (bytes.len() - 4) % 8 != 0 {
        return Err(corrupt(format!(
            "directory length {} is not 4 + 8*n",
            bytes.len()
        )));
    }
    let count = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
    if bytes.len() != 4 + count * 8 {
        return Err(corrupt(format!(
            "directory declares {count} rows but holds {} bytes",
            bytes.len()
        )));
    }
    let mut pages = Vec::with_capacity(count);
    for i in 0..count {
        let at = 4 + i * 8;
        pages.push(u64::from_le_bytes([
            bytes[at],
            bytes[at + 1],
            bytes[at + 2],
            bytes[at + 3],
            bytes[at + 4],
            bytes[at + 5],
            bytes[at + 6],
            bytes[at + 7],
        ]));
    }
    Ok(pages)
}

impl Store {
    /// Validate and write one row as a `BtreeLeaf` segment; returns its
    /// first page. Stage in the caller's transaction and commit as usual.
    pub fn put_row(&mut self, table: &TableDef, row: &Row) -> Result<u64, StorageError> {
        validate_row(table, row)?;
        let placed = self.put_segment(PageType::BtreeLeaf, &encode_row(row))?;
        Ok(placed.page)
    }

    /// Read and decode the row stored at `page`.
    pub fn read_row(&self, page: u64) -> Result<Row, StorageError> {
        let (bytes, _pages) = self.read_segment_from(page)?;
        decode_row(&bytes)
    }

    /// Create an empty table store: returns the directory segment page.
    pub fn create_table_store(&mut self) -> Result<u64, StorageError> {
        let placed = self.put_segment(PageType::BtreeLeaf, &encode_directory(&[]))?;
        Ok(placed.page)
    }

    fn read_directory(&self, dir_page: u64) -> Result<Vec<u64>, StorageError> {
        let (bytes, _pages) = self.read_segment_from(dir_page)?;
        decode_directory(&bytes)
    }

    fn write_directory(&mut self, pages: &[u64]) -> Result<u64, StorageError> {
        let placed = self.put_segment(PageType::BtreeLeaf, &encode_directory(pages))?;
        Ok(placed.page)
    }

    /// Insert a row: writes the row segment, appends its page to the
    /// directory and returns `(row_page, new_dir_page)`. The superseded
    /// directory pages go to the freelist.
    pub fn table_insert(
        &mut self,
        table: &TableDef,
        dir_page: u64,
        row: &Row,
    ) -> Result<(u64, u64), StorageError> {
        // Directory contents are decoded; release its pages before writing
        // the row/directory so allocations may safely reuse them.
        let mut pages = self.read_directory(dir_page)?;
        let old_dir_pages = self.read_segment_from(dir_page)?.1;
        self.release_pages(&old_dir_pages);
        let row_page = self.put_row(table, row)?;
        pages.push(row_page);
        let new_dir = self.write_directory(&pages)?;
        Ok((row_page, new_dir))
    }

    /// Read one row by page, requiring it to be a member of the table.
    pub fn table_get(&self, dir_page: u64, row_page: u64) -> Result<Row, StorageError> {
        if !self.read_directory(dir_page)?.contains(&row_page) {
            return Err(StorageError::new(
                "ROW_MISSING",
                format!("row page {row_page} is not in table directory {dir_page}"),
            ));
        }
        self.read_row(row_page)
    }

    /// Scan every row of the table in insertion order.
    pub fn table_scan(&self, dir_page: u64) -> Result<Vec<Row>, StorageError> {
        let mut rows = Vec::new();
        for page in self.read_directory(dir_page)? {
            rows.push(self.read_row(page)?);
        }
        Ok(rows)
    }

    /// Replace a row's contents; returns the new directory page (the row
    /// gets a fresh segment page).
    pub fn table_update(
        &mut self,
        table: &TableDef,
        dir_page: u64,
        row_page: u64,
        row: &Row,
    ) -> Result<u64, StorageError> {
        let mut pages = self.read_directory(dir_page)?;
        let at = pages
            .iter()
            .position(|&p| p == row_page)
            .ok_or_else(|| {
                StorageError::new(
                    "ROW_MISSING",
                    format!("row page {row_page} is not in table directory {dir_page}"),
                )
            })?;
        // Release superseded row/directory pages before allocating the
        // replacements (contents already decoded above).
        let old_dir_pages = self.read_segment_from(dir_page)?.1;
        self.release_pages(&[row_page]);
        self.release_pages(&old_dir_pages);
        let new_page = self.put_row(table, row)?;
        pages[at] = new_page;
        self.write_directory(&pages)
    }

    /// Delete a row from the table; returns the new directory page. The
    /// row's old segment pages are left for the freelist layer to reclaim.
    pub fn table_delete(
        &mut self,
        dir_page: u64,
        row_page: u64,
    ) -> Result<u64, StorageError> {
        let mut pages = self.read_directory(dir_page)?;
        let at = pages
            .iter()
            .position(|&p| p == row_page)
            .ok_or_else(|| {
                StorageError::new(
                    "ROW_MISSING",
                    format!("row page {row_page} is not in table directory {dir_page}"),
                )
            })?;
        pages.remove(at);
        self.release_pages(&self.read_segment_from(dir_page)?.1);
        self.write_directory(&pages)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::ColumnDef;
    use jawnql_types::Value;
    use std::path::PathBuf;

    fn temp_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("jawnql-table-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("table.jawnql")
    }

    fn table_def() -> TableDef {
        TableDef {
            name: "notes".to_string(),
            columns: vec![
                ColumnDef { name: "id".to_string(), type_name: "INTEGER".to_string(), nullable: false },
                ColumnDef { name: "body".to_string(), type_name: "TEXT".to_string(), nullable: true },
            ],
            root_page: 0,
        }
    }

    fn row(id: i64, body: Option<&str>) -> Row {
        vec![
            Some(Value::Int(id)),
            body.map(|b| Value::Text(b.to_string())),
        ]
    }

    #[test]
    fn updates_reuse_freed_pages_without_growing_the_store() {
        let path = temp_path("freelist");
        let def = table_def();
        let mut store = Store::create(&path, &[0x7A; 32], 0, crate::StoreOptions::default()).unwrap();
        let dir = store.create_table_store().unwrap();
        let (mut row_page, mut dir) = store.table_insert(&def, dir, &row(1, Some("v0"))).unwrap();
        store.commit().unwrap();
        let after_first = store.data_page_count();
        for i in 1..20i64 {
            dir = store.table_update(&def, dir, row_page, &row(1, Some(&format!("v{i}")))).unwrap();
            row_page = store.table_scan(dir).unwrap().len().max(1) as u64 * 0 + store.read_directory(dir).unwrap()[0];
            store.commit().unwrap();
        }
        assert_eq!(store.table_scan(dir).unwrap(), vec![row(1, Some("v19"))]);
        assert!(
            store.data_page_count() <= after_first + 4,
            "updates reused freed pages instead of growing: {} vs {after_first}",
            store.data_page_count()
        );
        store.checkpoint().unwrap();
        // Durable freelist: a released page with no later allocation is
        // persisted through the superblock pointer and reloads at open.
        let placed = store.put_segment(jawnql_page::PageType::BtreeLeaf, b"junk").unwrap();
        store.commit().unwrap();
        store.release_pages(&placed.pages);
        store.checkpoint().unwrap();
        drop(store);
        let reopened = Store::open(&path, &[0x7A; 32]).unwrap();
        assert!(reopened.superblock().freelist_head_page != 0);
        assert!(
            reopened.free_page_count() >= placed.pages.len(),
            "freelist pool reloads from the superblock pointer: {} freed, {} pooled",
            placed.pages.len(),
            reopened.free_page_count()
        );
        assert_eq!(reopened.table_scan(dir).unwrap(), vec![row(1, Some("v19"))]);
        drop(reopened);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn crud_lifecycle_and_validation() {
        let path = temp_path("crud");
        let def = table_def();
        let mut store = Store::create(&path, &[0x7A; 32], 0, crate::StoreOptions::default()).unwrap();
        // Validation: wrong arity and NULL into a non-nullable column.
        assert_eq!(
            store.put_row(&def, &vec![Some(Value::Int(1))]).unwrap_err().code,
            "ROW_INVALID"
        );
        assert_eq!(
            store.put_row(&def, &vec![None, None]).unwrap_err().code,
            "ROW_INVALID"
        );

        let dir = store.create_table_store().unwrap();
        let (r1, dir) = store.table_insert(&def, dir, &row(1, Some("one"))).unwrap();
        let (r2, dir) = store.table_insert(&def, dir, &row(2, None)).unwrap();
        let (_r3, dir) = store.table_insert(&def, dir, &row(3, Some("three"))).unwrap();
        store.commit().unwrap();
        assert_eq!(
            store.table_scan(dir).unwrap(),
            vec![row(1, Some("one")), row(2, None), row(3, Some("three"))]
        );
        assert_eq!(store.table_get(dir, r2).unwrap(), row(2, None));

        let dir = store.table_update(&def, dir, r1, &row(1, Some("uno"))).unwrap();
        assert_eq!(store.table_get(dir, r1).unwrap_err().code, "ROW_MISSING");
        let dir = store.table_delete(dir, r2).unwrap();
        store.commit().unwrap();
        assert_eq!(
            store.table_scan(dir).unwrap(),
            vec![row(1, Some("uno")), row(3, Some("three"))]
        );
        assert_eq!(store.table_delete(dir, r2).unwrap_err().code, "ROW_MISSING");

        store.checkpoint().unwrap();
        drop(store);
        let reopened = Store::open(&path, &[0x7A; 32]).unwrap();
        assert_eq!(
            reopened.table_scan(dir).unwrap(),
            vec![row(1, Some("uno")), row(3, Some("three"))]
        );
        drop(reopened);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }
}
