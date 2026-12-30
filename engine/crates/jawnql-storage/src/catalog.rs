//! Persistent catalog / DDL storage side (slice 3, job 00000795): table and
//! column definitions validated in memory and persisted as one `Catalog`
//! segment page through the segment layer.
//!
//! This is the storage half of DDL only: callers (the SQL parser/planner in
//! slice 3, or direct `JawnOS::DB` DDL) hand over already-parsed
//! [`TableDef`]s. `create_table` rejects duplicate tables/columns and empty
//! definitions, `drop_table` removes a table, and `alter_add_column`
//! appends a column (the storage-side subset of `ALTER TABLE ADD COLUMN`:
//! existing rows gain NULL for the new column at the row layer).
//! `root_page` records the table's B-tree root page once the index layer
//! allocates it; `0` means not yet allocated.
//!
//! Encoded layout (all little-endian, bounds-checked on decode):
//! `JQCAT1\0\0 | u32 table_count | per table: name, u64 root_page,
//! u32 column_count, per column: name, type_name, u8 nullable`, where each
//! string is `u32 len | bytes`. [`Store::put_catalog`] stages the encoded
//! catalog as a `Catalog` segment in the caller's transaction;
//! [`Store::read_catalog`] reads it back following the segment chain.

use jawnql_page::PageType;

use crate::{StorageError, Store};

/// Catalog segment magic.
pub const CATALOG_MAGIC: &[u8; 8] = b"JQCAT1\0\0";

/// One column definition (storage-side subset of a DDL column clause).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ColumnDef {
    pub name: String,
    /// Declared type name as written by the DDL caller (e.g. `"INTEGER"`).
    pub type_name: String,
    pub nullable: bool,
}

/// One table definition held in the persistent catalog.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TableDef {
    pub name: String,
    pub columns: Vec<ColumnDef>,
    /// B-tree root page once allocated by the index layer; 0 = unallocated.
    pub root_page: u64,
}

/// The persistent catalog: every table definition, in creation order.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Catalog {
    pub tables: Vec<TableDef>,
}

fn catalog_error(code: &'static str, message: String) -> StorageError {
    StorageError::new(code, message)
}

fn validate_column(table: &str, columns: &[ColumnDef], column: &ColumnDef) -> Result<(), StorageError> {
    if column.name.is_empty() || column.type_name.is_empty() {
        return Err(catalog_error(
            "CATALOG_INVALID",
            format!("table {table}: column name and type must be non-empty"),
        ));
    }
    if columns.iter().any(|c| c.name == column.name) {
        return Err(catalog_error(
            "CATALOG_DUPLICATE_COLUMN",
            format!("table {table} already has column {}", column.name),
        ));
    }
    Ok(())
}

impl Catalog {
    /// `CREATE TABLE` storage side: validate and append a new table.
    pub fn create_table(&mut self, table: TableDef) -> Result<(), StorageError> {
        if table.name.is_empty() || table.columns.is_empty() {
            return Err(catalog_error(
                "CATALOG_INVALID",
                "table name and at least one column are required".to_string(),
            ));
        }
        if self.tables.iter().any(|t| t.name == table.name) {
            return Err(catalog_error(
                "CATALOG_EXISTS",
                format!("table {} already exists", table.name),
            ));
        }
        let mut seen: Vec<ColumnDef> = Vec::new();
        for column in &table.columns {
            validate_column(&table.name, &seen, column)?;
            seen.push(column.clone());
        }
        self.tables.push(table);
        Ok(())
    }

    /// `DROP TABLE` storage side: remove a table by name.
    pub fn drop_table(&mut self, name: &str) -> Result<TableDef, StorageError> {
        let at = self
            .tables
            .iter()
            .position(|t| t.name == name)
            .ok_or_else(|| catalog_error("CATALOG_MISSING", format!("no such table {name}")))?;
        Ok(self.tables.remove(at))
    }

    /// `ALTER TABLE ... ADD COLUMN` storage side: append a column.
    pub fn alter_add_column(&mut self, table: &str, column: ColumnDef) -> Result<(), StorageError> {
        let def = self
            .tables
            .iter_mut()
            .find(|t| t.name == table)
            .ok_or_else(|| catalog_error("CATALOG_MISSING", format!("no such table {table}")))?;
        validate_column(table, &def.columns, &column)?;
        def.columns.push(column);
        Ok(())
    }

    /// Look up a table by name.
    pub fn table(&self, name: &str) -> Option<&TableDef> {
        self.tables.iter().find(|t| t.name == name)
    }

    /// Encode the catalog to its segment bytes.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(CATALOG_MAGIC);
        put_u32(&mut out, self.tables.len() as u32);
        for table in &self.tables {
            put_str(&mut out, &table.name);
            out.extend_from_slice(&table.root_page.to_le_bytes());
            put_u32(&mut out, table.columns.len() as u32);
            for column in &table.columns {
                put_str(&mut out, &column.name);
                put_str(&mut out, &column.type_name);
                out.push(column.nullable as u8);
            }
        }
        out
    }

    /// Decode catalog segment bytes; corrupt or truncated input returns a
    /// stable `CATALOG_CORRUPT` error rather than panicking.
    pub fn decode(bytes: &[u8]) -> Result<Self, StorageError> {
        let corrupt = |msg: String| catalog_error("CATALOG_CORRUPT", msg);
        let mut at = 0usize;
        if take(bytes, &mut at, 8)? != CATALOG_MAGIC.as_slice() {
            return Err(corrupt("bad catalog magic".to_string()));
        }
        let table_count = get_u32(bytes, &mut at)? as usize;
        let mut tables = Vec::with_capacity(table_count.min(1024));
        for _ in 0..table_count {
            let name = get_str(bytes, &mut at)?;
            let root_raw = take(bytes, &mut at, 8)?;
            let root_page = u64::from_le_bytes([
                root_raw[0], root_raw[1], root_raw[2], root_raw[3], root_raw[4], root_raw[5],
                root_raw[6], root_raw[7],
            ]);
            let column_count = get_u32(bytes, &mut at)? as usize;
            let mut columns = Vec::with_capacity(column_count.min(1024));
            for _ in 0..column_count {
                let col_name = get_str(bytes, &mut at)?;
                let type_name = get_str(bytes, &mut at)?;
                let nullable = take(bytes, &mut at, 1)?[0] != 0;
                columns.push(ColumnDef { name: col_name, type_name, nullable });
            }
            tables.push(TableDef { name, columns, root_page });
        }
        if at != bytes.len() {
            return Err(corrupt(format!("catalog has {} trailing bytes", bytes.len() - at)));
        }
        Ok(Catalog { tables })
    }
}

impl Store {
    /// Persist `catalog` as a `Catalog` segment in the current transaction
    /// and record its first page in the superblock `catalog_root_page`
    /// pointer (written out at the next checkpoint); returns the page.
    /// The caller commits as usual.
    pub fn put_catalog(&mut self, catalog: &Catalog) -> Result<u64, StorageError> {
        let placed = self.put_segment(PageType::Catalog, &catalog.encode())?;
        self.superblock.catalog_root_page = placed.page;
        Ok(placed.page)
    }

    /// Read back a catalog persisted by [`Store::put_catalog`].
    pub fn read_catalog(&self, page: u64) -> Result<Catalog, StorageError> {
        let (bytes, _pages) = self.read_segment_from(page)?;
        Catalog::decode(&bytes)
    }

    /// Read the catalog recorded in the superblock `catalog_root_page`
    /// pointer; `CATALOG_MISSING` when no catalog was ever persisted (or
    /// the pointer has not been checkpointed yet in a fresh store).
    pub fn read_catalog_root(&self) -> Result<Catalog, StorageError> {
        let page = self.superblock.catalog_root_page;
        if page == 0 {
            return Err(catalog_error(
                "CATALOG_MISSING",
                "no catalog persisted yet (catalog_root_page is 0)".to_string(),
            ));
        }
        self.read_catalog(page)
    }
}

fn put_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn put_str(out: &mut Vec<u8>, value: &str) {
    put_u32(out, value.len() as u32);
    out.extend_from_slice(value.as_bytes());
}

fn take<'a>(bytes: &'a [u8], at: &mut usize, n: usize) -> Result<&'a [u8], StorageError> {
    let corrupt = |msg: String| catalog_error("CATALOG_CORRUPT", msg);
    let end = at
        .checked_add(n)
        .ok_or_else(|| corrupt("length overflow in catalog".to_string()))?;
    if end > bytes.len() {
        return Err(corrupt(format!(
            "truncated catalog: need {n} bytes at {at}, have {}",
            bytes.len() - *at
        )));
    }
    let slice = &bytes[*at..end];
    *at = end;
    Ok(slice)
}

fn get_u32(bytes: &[u8], at: &mut usize) -> Result<u32, StorageError> {
    let raw = take(bytes, at, 4)?;
    Ok(u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]))
}

fn get_str(bytes: &[u8], at: &mut usize) -> Result<String, StorageError> {
    let len = get_u32(bytes, at)? as usize;
    let raw = take(bytes, at, len)?;
    std::str::from_utf8(raw)
        .map(|s| s.to_string())
        .map_err(|_| catalog_error("CATALOG_CORRUPT", "catalog string is not UTF-8".to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("jawnql-catalog-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("cat.jawnql")
    }

    fn col(name: &str, ty: &str, nullable: bool) -> ColumnDef {
        ColumnDef { name: name.to_string(), type_name: ty.to_string(), nullable }
    }

    #[test]
    fn ddl_ops_validate_and_round_trip() {
        let mut catalog = Catalog::default();
        catalog
            .create_table(TableDef {
                name: "notes".to_string(),
                columns: vec![col("id", "INTEGER", false), col("body", "DOCUMENT", true)],
                root_page: 0,
            })
            .unwrap();
        // Duplicate table, duplicate column and empty definitions are refused.
        assert_eq!(
            catalog
                .create_table(TableDef { name: "notes".to_string(), columns: vec![col("x", "INTEGER", true)], root_page: 0 })
                .unwrap_err()
                .code,
            "CATALOG_EXISTS"
        );
        assert_eq!(
            catalog.alter_add_column("notes", col("id", "INTEGER", true)).unwrap_err().code,
            "CATALOG_DUPLICATE_COLUMN"
        );
        assert_eq!(
            catalog.alter_add_column("missing", col("x", "INTEGER", true)).unwrap_err().code,
            "CATALOG_MISSING"
        );
        catalog.alter_add_column("notes", col("tags", "DOCUMENT", true)).unwrap();
        assert_eq!(catalog.table("notes").unwrap().columns.len(), 3);
        let bytes = catalog.encode();
        assert_eq!(Catalog::decode(&bytes).unwrap(), catalog);
        assert!(Catalog::decode(&bytes[..bytes.len() - 3]).is_err());
        let dropped = catalog.drop_table("notes").unwrap();
        assert_eq!(dropped.name, "notes");
        assert!(catalog.table("notes").is_none());
        assert_eq!(catalog.drop_table("notes").unwrap_err().code, "CATALOG_MISSING");
    }

    #[test]
    fn catalog_root_pointer_persists_in_superblock() {
        let path = temp_path("root-pointer");
        let mut catalog = Catalog::default();
        catalog
            .create_table(TableDef {
                name: "t".to_string(),
                columns: vec![col("id", "INTEGER", false)],
                root_page: 0,
            })
            .unwrap();
        let page = {
            let mut store = Store::create(&path, &[0x5C; 32], 0, crate::StoreOptions::default()).unwrap();
            assert_eq!(store.read_catalog_root().unwrap_err().code, "CATALOG_MISSING");
            let page = store.put_catalog(&catalog).unwrap();
            assert_eq!(store.superblock().catalog_root_page, page);
            store.commit().unwrap();
            store.checkpoint().unwrap();
            page
        };
        let reopened = Store::open(&path, &[0x5C; 32]).unwrap();
        assert_eq!(reopened.superblock().catalog_root_page, page);
        assert_eq!(reopened.read_catalog_root().unwrap(), catalog);
        drop(reopened);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn catalog_persists_through_store_commit_and_reopen() {
        let path = temp_path("persist");
        let mut catalog = Catalog::default();
        catalog
            .create_table(TableDef {
                name: "steps".to_string(),
                columns: vec![col("id", "INTEGER", false)],
                root_page: 0,
            })
            .unwrap();
        let page = {
            let mut store = Store::create(&path, &[0x5C; 32], 0, crate::StoreOptions::default()).unwrap();
            let page = store.put_catalog(&catalog).unwrap();
            store.commit().unwrap();
            store.checkpoint().unwrap();
            page
        };
        let reopened = Store::open(&path, &[0x5C; 32]).unwrap();
        assert_eq!(reopened.read_catalog(page).unwrap(), catalog);
        drop(reopened);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }
}
