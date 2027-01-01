//! The durable synced `xattrs` document for the pooled VFS (decision 25,
//! phase 3 remainder, job 00001193).
//!
//! One canonical JDoc/JSON document holds each node's synced
//! `user.jawnos.<key>` xattrs: an object keyed by node path-id hex, each
//! value an object of xattr name -> value bytes (names <= 255 bytes, total
//! document <= 64 KiB, matching the VFS seam limits in `vfs_client.rs`). It
//! is stored through the encrypted document store
//! ([`Store::put_xattrs_document`] / [`Store::read_xattrs_document`]) so the
//! document survives checkpoint and reopen like any other `doc_store`
//! segment.

use std::collections::BTreeMap;
use std::fmt;

use jawnql_types::Value;

use crate::{StorageError, Store};

/// Xattr prefix that maps to the synced document (mirrors the VFS seam).
pub const XATTR_PREFIX: &str = "user.jawnos.";
/// Longest permitted xattr name in bytes.
pub const XATTR_NAME_MAX: usize = 255;
/// Largest permitted total synced xattrs document in bytes.
pub const XATTR_DOCUMENT_MAX: usize = 64 * 1024;

/// Why an xattrs document operation was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum XattrError {
    /// The xattr name is outside `user.jawnos.` or too long.
    UnsupportedName(String),
    /// The document would exceed [`XATTR_DOCUMENT_MAX`].
    TooLarge(usize),
    /// Stored bytes do not decode as an xattrs document.
    Corrupt(String),
}

impl fmt::Display for XattrError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            XattrError::UnsupportedName(name) => {
                write!(f, "unsupported xattr name: {name}")
            }
            XattrError::TooLarge(size) => {
                write!(f, "xattrs document is {size} bytes (max {XATTR_DOCUMENT_MAX})")
            }
            XattrError::Corrupt(detail) => write!(f, "corrupt xattrs document: {detail}"),
        }
    }
}

impl std::error::Error for XattrError {}

fn validate_xattr_name(name: &str) -> Result<(), XattrError> {
    if name.len() > XATTR_NAME_MAX
        || !name.starts_with(XATTR_PREFIX)
        || name.len() == XATTR_PREFIX.len()
    {
        return Err(XattrError::UnsupportedName(name.to_string()));
    }
    Ok(())
}

/// The synced xattrs document: node path-id hex -> xattr name -> value bytes.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct XattrDocument {
    nodes: BTreeMap<String, BTreeMap<String, Vec<u8>>>,
}

impl XattrDocument {
    /// An empty xattrs document.
    pub fn new() -> Self {
        XattrDocument { nodes: BTreeMap::new() }
    }

    /// True when no node carries any synced xattr.
    pub fn is_empty(&self) -> bool {
        self.nodes.is_empty()
    }

    /// Node path-id hex keys that carry at least one xattr.
    pub fn node_ids(&self) -> Vec<&str> {
        self.nodes.keys().map(|key| key.as_str()).collect()
    }

    /// Total document payload bytes (xattr names + values).
    pub fn total_bytes(&self) -> usize {
        self.nodes
            .values()
            .flat_map(|attrs| attrs.iter())
            .map(|(name, value)| name.len() + value.len())
            .sum()
    }

    /// One synced xattr value, if set.
    pub fn get(&self, node_id: &str, name: &str) -> Option<&[u8]> {
        self.nodes.get(node_id).and_then(|attrs| attrs.get(name)).map(|value| value.as_slice())
    }

    /// Synced xattr names on one node (sorted).
    pub fn list(&self, node_id: &str) -> Vec<String> {
        self.nodes
            .get(node_id)
            .map(|attrs| attrs.keys().cloned().collect())
            .unwrap_or_default()
    }

    /// Set one synced xattr value, enforcing the namespace and size limits.
    pub fn set(&mut self, node_id: &str, name: &str, value: &[u8]) -> Result<(), XattrError> {
        validate_xattr_name(name)?;
        let old = self.nodes.get(node_id).and_then(|attrs| attrs.get(name)).map(|v| v.len());
        let after = match old {
            Some(old_len) => self.total_bytes() - old_len + value.len(),
            None => self.total_bytes() + name.len() + value.len(),
        };
        if after > XATTR_DOCUMENT_MAX {
            return Err(XattrError::TooLarge(after));
        }
        self.nodes
            .entry(node_id.to_string())
            .or_default()
            .insert(name.to_string(), value.to_vec());
        Ok(())
    }

    /// Remove one synced xattr; empty nodes drop out of the document.
    pub fn remove(&mut self, node_id: &str, name: &str) -> bool {
        let removed = match self.nodes.get_mut(node_id) {
            Some(attrs) => attrs.remove(name).is_some(),
            None => false,
        };
        if self.nodes.get(node_id).map(|attrs| attrs.is_empty()).unwrap_or(false) {
            self.nodes.remove(node_id);
        }
        removed
    }

    /// Encode as one canonical JDoc document value (sorted node/name keys,
    /// values stored as bytes so `doc_store` overflow applies).
    pub fn to_value(&self) -> Value {
        Value::object_from(
            self.nodes
                .iter()
                .map(|(node, attrs)| {
                    (
                        node.clone(),
                        Value::object_from(
                            attrs
                                .iter()
                                .map(|(name, value)| (name.clone(), Value::Bytes(value.clone())))
                                .collect(),
                        ),
                    )
                })
                .collect(),
        )
    }

    /// Decode a canonical JDoc document value produced by [`to_value`].
    ///
    /// [`to_value`]: XattrDocument::to_value
    pub fn from_value(value: &Value) -> Result<Self, XattrError> {
        let Value::Object(nodes) = value else {
            return Err(XattrError::Corrupt("document root is not an object".to_string()));
        };
        let mut document = XattrDocument::new();
        for (node, attrs) in nodes {
            let Value::Object(attrs) = attrs else {
                return Err(XattrError::Corrupt(format!("node {node} is not an object")));
            };
            for (name, value) in attrs {
                let bytes = match value {
                    Value::Bytes(bytes) => bytes.clone(),
                    Value::Text(text) => text.as_bytes().to_vec(),
                    _ => {
                        return Err(XattrError::Corrupt(format!(
                            "xattr {node}/{name} is not bytes"
                        )))
                    }
                };
                document.nodes.entry(node.clone()).or_default().insert(name.clone(), bytes);
            }
        }
        Ok(document)
    }
}

impl Store {
    /// Store the synced xattrs document as one durable JDoc document: stage
    /// it in the current transaction (`commit()` as usual) and return its
    /// root page.
    pub fn put_xattrs_document(&mut self, doc: &XattrDocument) -> Result<u64, StorageError> {
        self.put_document(&doc.to_value())
    }

    /// Read the synced xattrs document whose root segment starts at `page`.
    pub fn read_xattrs_document(&self, page: u64) -> Result<XattrDocument, StorageError> {
        let value = self.read_document(page)?;
        XattrDocument::from_value(&value).map_err(|error| StorageError::corrupt(error.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key() -> [u8; 32] {
        [11u8; 32]
    }

    fn temp_path(tag: &str) -> std::path::PathBuf {
        let unique = format!(
            "jawnql-xattrs-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        );
        std::env::temp_dir().join(unique).join("house.jawnql")
    }

    #[test]
    fn document_round_trips_and_enforces_namespace_and_size_limits() {
        let mut doc = XattrDocument::new();
        assert!(doc.is_empty());
        assert_eq!(
            doc.set("aa", "security.selinux", b"x"),
            Err(XattrError::UnsupportedName("security.selinux".to_string()))
        );
        assert_eq!(
            doc.set("aa", "user.jawnos.", b"x"),
            Err(XattrError::UnsupportedName("user.jawnos.".to_string()))
        );
        let long = format!("user.jawnos.{}", "n".repeat(XATTR_NAME_MAX));
        assert!(matches!(doc.set("aa", &long, b"x"), Err(XattrError::UnsupportedName(_))));

        doc.set("aa", "user.jawnos.camera", b"phone").unwrap();
        doc.set("bb", "user.jawnos.album", b"music").unwrap();
        assert_eq!(doc.get("aa", "user.jawnos.camera"), Some(&b"phone"[..]));
        assert_eq!(doc.get("aa", "user.jawnos.missing"), None);
        assert_eq!(doc.list("aa"), vec!["user.jawnos.camera".to_string()]);
        assert_eq!(doc.node_ids(), vec!["aa", "bb"]);

        let value = doc.to_value();
        assert_eq!(XattrDocument::from_value(&value).unwrap(), doc);
        assert!(matches!(
            XattrDocument::from_value(&Value::Int(1)),
            Err(XattrError::Corrupt(_))
        ));

        let huge = vec![0u8; XATTR_DOCUMENT_MAX + 1];
        assert!(matches!(doc.set("aa", "user.jawnos.big", &huge), Err(XattrError::TooLarge(_))));

        assert!(doc.remove("aa", "user.jawnos.camera"));
        assert!(!doc.remove("aa", "user.jawnos.camera"));
        assert_eq!(doc.node_ids(), vec!["bb"]);
    }

    #[test]
    fn xattrs_document_survives_checkpoint_and_reopen() {
        let path = temp_path("reopen");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut doc = XattrDocument::new();
        doc.set("0123456789abcdef", "user.jawnos.camera", b"phone").unwrap();
        doc.set("0123456789abcdef", "user.jawnos.tags", b"big-value").unwrap();
        let page = {
            let mut store =
                Store::create(&path, &key(), 0, crate::StoreOptions::default()).unwrap();
            let page = store.put_xattrs_document(&doc).unwrap();
            store.commit().unwrap();
            assert_eq!(store.read_xattrs_document(page).unwrap(), doc);
            store.checkpoint().unwrap();
            page
        };
        let reopened = Store::open(&path, &key()).unwrap();
        let loaded = reopened.read_xattrs_document(page).unwrap();
        assert_eq!(loaded, doc);
        assert_eq!(loaded.get("0123456789abcdef", "user.jawnos.camera"), Some(&b"phone"[..]));
        drop(reopened);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }
}
