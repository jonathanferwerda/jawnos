//! Slice 6b (native `DOCUMENT` type, decision 22) benchmark cell: canonical
//! JDoc encode/decode, `DOCUMENT` docstore writes/reads with off-page
//! overflow compression, the persisted storage path index and the B+tree index
//! over encoded keys.
//!
//! [`run_slice6b`] measures each step over generated documents in a throwaway
//! encrypted store and returns a [`Slice6bReport`]. The numbers are real
//! measurements (timings from `Instant`, bytes from the canonical encoder and
//! the committed store file, peak RSS from `/proc/self/status`); nothing is
//! hard-coded. `bin/slice6b.rs` prints the `jawnql-bench/1` JSON document the
//! scorecard cites.

use std::fs;
use std::path::PathBuf;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use jawnql_codec::jdoc::{decode_document, encode_document};
use jawnql_storage::btree::IndexEntry;
use jawnql_storage::row::encode_index_key;
use jawnql_storage::{Store, StoreOptions};
use jawnql_types::Value;

/// Fixed bench key; the bench database is a throwaway temp file.
const BENCH_HOUSE_KEY: [u8; 32] = [0x3C; 32];

/// The measured slice 6b numbers.
#[derive(Debug, Clone, PartialEq)]
pub struct Slice6bReport {
    pub documents: usize,
    pub payload_bytes: usize,
    pub jdoc_encode_ms: f64,
    pub jdoc_decode_ms: f64,
    pub jdoc_roundtrip_ok: bool,
    pub raw_jdoc_bytes: u64,
    pub store_file_bytes: u64,
    pub compression_ratio: f64,
    pub docstore_put_ms: f64,
    pub docstore_read_ms: f64,
    pub docstore_path_read_ms: f64,
    pub docstore_roundtrip_ok: bool,
    pub path_index_entries: usize,
    pub path_index_build_ms: f64,
    pub path_index_lookup_us: f64,
    pub path_index_lookup_hits: usize,
    pub path_index_scan_us: f64,
    pub path_index_range_us: f64,
    pub btree_entries: usize,
    pub btree_build_ms: f64,
    pub btree_lookup_us: f64,
    pub btree_lookup_ok: bool,
    pub peak_rss_bytes: u64,
}

/// Per-document time for an operation (ms).
fn ms_per(start: Instant, count: usize) -> f64 {
    let elapsed = start.elapsed().as_secs_f64() * 1000.0;
    if count == 0 {
        0.0
    } else {
        elapsed / count as f64
    }
}

fn us_total(start: Instant) -> f64 {
    start.elapsed().as_secs_f64() * 1_000_000.0
}

fn peak_rss_bytes() -> u64 {
    let Ok(status) = fs::read_to_string("/proc/self/status") else {
        return 0;
    };
    for line in status.lines() {
        if let Some(rest) = line.strip_prefix("VmHWM:") {
            if let Some(kb) = rest.split_whitespace().next().and_then(|v| v.parse::<u64>().ok()) {
                return kb * 1024;
            }
        }
    }
    0
}

fn temp_store_path() -> Result<PathBuf, String> {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!(
        "jawnql-slice6b-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).map_err(|e| format!("cannot create bench dir: {e}"))?;
    Ok(dir.join("slice6b.jawnql"))
}

fn make_document(index: usize, payload_bytes: usize) -> Value {
    // A highly compressible payload exercises off-page overflow compression;
    // small docs keep every value inline.
    let payload = if payload_bytes == 0 {
        String::new()
    } else {
        let chunk = "the quick brown fox jumps over the lazy dog 0123456789 ";
        let mut text = String::with_capacity(payload_bytes);
        while text.len() < payload_bytes {
            text.push_str(chunk);
        }
        text.truncate(payload_bytes);
        text
    };
    Value::object_from(vec![
        ("id".to_string(), Value::Int(index as i64)),
        ("city".to_string(), Value::Text(format!("city-{index}"))),
        (
            "score".to_string(),
            Value::Int((index as i64 * 7) % 1000),
        ),
        ("payload".to_string(), Value::Text(payload)),
    ])
}

/// Run the slice 6b benchmark over `documents` generated documents.
pub fn run_slice6b(documents: usize, payload_bytes: usize) -> Result<Slice6bReport, String> {
    let docs: Vec<Value> = (0..documents)
        .map(|index| make_document(index, payload_bytes))
        .collect();

    // 1. Canonical JDoc encode/decode.
    let encode_start = Instant::now();
    let mut encoded = Vec::with_capacity(docs.len());
    let mut raw_jdoc_bytes: u64 = 0;
    for doc in &docs {
        let bytes = encode_document(doc).map_err(|e| format!("encode_document: {e}"))?;
        raw_jdoc_bytes += bytes.len() as u64;
        encoded.push(bytes);
    }
    let jdoc_encode_ms = ms_per(encode_start, docs.len());

    let decode_start = Instant::now();
    let mut jdoc_roundtrip_ok = true;
    for (doc, bytes) in docs.iter().zip(encoded.iter()) {
        let decoded = decode_document(bytes).map_err(|e| format!("decode_document: {e}"))?;
        if &decoded != doc {
            jdoc_roundtrip_ok = false;
        }
    }
    let jdoc_decode_ms = ms_per(decode_start, docs.len());

    // 2. DOCUMENT docstore writes/reads with off-page overflow + path index.
    let path = temp_store_path()?;
    let mut store = Store::create(&path, &BENCH_HOUSE_KEY, 0, StoreOptions::default())
        .map_err(|e| format!("store create: {e}"))?;
    let put_start = Instant::now();
    let mut pages = Vec::with_capacity(docs.len());
    for doc in &docs {
        let page = store
            .put_document(doc)
            .map_err(|e| format!("put_document: {e}"))?;
        pages.push(page);
    }
    let docstore_put_ms = ms_per(put_start, docs.len());

    let read_start = Instant::now();
    let mut docstore_roundtrip_ok = true;
    for (doc, page) in docs.iter().zip(pages.iter()) {
        let loaded = store
            .read_document(*page)
            .map_err(|e| format!("read_document: {e}"))?;
        if &loaded != doc {
            docstore_roundtrip_ok = false;
        }
    }
    let docstore_read_ms = ms_per(read_start, docs.len());

    let path_start = Instant::now();
    let mut path_read_ok = true;
    for (index, page) in pages.iter().enumerate() {
        let value = store
            .document_path(*page, "city")
            .map_err(|e| format!("document_path: {e}"))?;
        if value != Some(Value::Text(format!("city-{index}"))) {
            path_read_ok = false;
        }
    }
    let docstore_path_read_ms = ms_per(path_start, docs.len());
    docstore_roundtrip_ok &= path_read_ok;

    let pairs: Vec<(u64, &str)> = pages.iter().map(|page| (*page, "city")).collect();
    let index_start = Instant::now();
    let index_page = store
        .put_path_index(&pairs)
        .map_err(|e| format!("put_path_index: {e}"))?;
    let path_index_build_ms = ms_per(index_start, pages.len().max(1));
    store.commit().map_err(|e| format!("commit: {e}"))?;

    let path_index_entries = store
        .read_path_index(index_page)
        .map_err(|e| format!("read_path_index: {e}"))?
        .len();

    // Exact lookup / prefix scan / range on the persisted path index.
    let probe = documents / 2;
    let probe_key = encode_index_key(&[Some(Value::Text(format!("city-{probe}")))]);

    let lookup_start = Instant::now();
    let hits = store
        .path_index_lookup(index_page, &probe_key)
        .map_err(|e| format!("path_index_lookup: {e}"))?;
    let path_index_lookup_us = us_total(lookup_start);
    let path_index_lookup_hits = hits.len();

    let scan_start = Instant::now();
    store
        .path_index_scan(index_page, &probe_key)
        .map_err(|e| format!("path_index_scan: {e}"))?;
    let path_index_scan_us = us_total(scan_start);

    let range_start = Instant::now();
    store
        .path_index_range(index_page, &probe_key, &probe_key)
        .map_err(|e| format!("path_index_range: {e}"))?;
    let path_index_range_us = us_total(range_start);

    // 3. B+tree index over encoded scalar keys.
    let entries: Vec<IndexEntry> = (0..documents)
        .map(|index| IndexEntry {
            key: encode_index_key(&[Some(Value::Int(index as i64))]),
            row_page: index as u64,
        })
        .collect();
    let btree_build_start = Instant::now();
    let btree_root = store
        .build_btree_index(&entries)
        .map_err(|e| format!("build_btree_index: {e}"))?;
    let btree_build_ms = ms_per(btree_build_start, entries.len().max(1));

    let btree_key = encode_index_key(&[Some(Value::Int(probe as i64))]);
    let btree_lookup_start = Instant::now();
    let found = store
        .btree_lookup(btree_root, &btree_key)
        .map_err(|e| format!("btree_lookup: {e}"))?;
    let btree_lookup_us = us_total(btree_lookup_start);
    let btree_lookup_ok = found == Some(probe as u64);
    let btree_entries = entries.len();
    store.commit().map_err(|e| format!("commit: {e}"))?;

    let store_file_bytes = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
    drop(store);
    let _ = fs::remove_dir_all(path.parent().map(|p| p.to_path_buf()).unwrap_or_default());

    let compression_ratio = if store_file_bytes == 0 {
        0.0
    } else {
        raw_jdoc_bytes as f64 / store_file_bytes as f64
    };

    Ok(Slice6bReport {
        documents,
        payload_bytes,
        jdoc_encode_ms,
        jdoc_decode_ms,
        jdoc_roundtrip_ok,
        raw_jdoc_bytes,
        store_file_bytes,
        compression_ratio,
        docstore_put_ms,
        docstore_read_ms,
        docstore_path_read_ms,
        docstore_roundtrip_ok,
        path_index_entries,
        path_index_build_ms,
        path_index_lookup_us,
        path_index_lookup_hits,
        path_index_scan_us,
        path_index_range_us,
        btree_entries,
        btree_build_ms,
        btree_lookup_us,
        btree_lookup_ok,
        peak_rss_bytes: peak_rss_bytes(),
    })
}

/// The hard checks the slice 6b cell must pass (round-trip and lookups).
pub fn check_slice6b(report: &Slice6bReport) -> Vec<String> {
    let mut failures = Vec::new();
    if !report.jdoc_roundtrip_ok {
        failures.push("jdoc encode/decode round-trip mismatch".to_string());
    }
    if !report.docstore_roundtrip_ok {
        failures.push("docstore read/path round-trip mismatch".to_string());
    }
    if report.path_index_lookup_hits == 0 {
        failures.push("path-index lookup returned no document page".to_string());
    }
    if !report.btree_lookup_ok {
        failures.push("B+tree lookup did not return the indexed row page".to_string());
    }
    failures
}

impl Slice6bReport {
    /// Emit the `jawnql-bench/1` JSON document the scorecard cites.
    pub fn to_json(&self) -> String {
        let value = serde_json::json!({
            "schema": "jawnql-bench/1",
            "label": "slice6b",
            "profile": "slice6b",
            "slice": "6b",
            "slice6b": {
                "documents": self.documents,
                "payload_bytes": self.payload_bytes,
                "jdoc_encode_ms_per_doc": self.jdoc_encode_ms,
                "jdoc_decode_ms_per_doc": self.jdoc_decode_ms,
                "jdoc_roundtrip_ok": self.jdoc_roundtrip_ok,
                "raw_jdoc_bytes": self.raw_jdoc_bytes,
                "store_file_bytes": self.store_file_bytes,
                "compression_ratio": self.compression_ratio,
                "docstore_put_ms_per_doc": self.docstore_put_ms,
                "docstore_read_ms_per_doc": self.docstore_read_ms,
                "docstore_path_read_ms_per_doc": self.docstore_path_read_ms,
                "docstore_roundtrip_ok": self.docstore_roundtrip_ok,
                "path_index_entries": self.path_index_entries,
                "path_index_build_ms_per_doc": self.path_index_build_ms,
                "path_index_lookup_us": self.path_index_lookup_us,
                "path_index_lookup_hits": self.path_index_lookup_hits,
                "path_index_scan_us": self.path_index_scan_us,
                "path_index_range_us": self.path_index_range_us,
                "btree_entries": self.btree_entries,
                "btree_build_ms_per_entry": self.btree_build_ms,
                "btree_lookup_us": self.btree_lookup_us,
                "btree_lookup_ok": self.btree_lookup_ok,
            },
            "power": {"peak_rss_bytes": self.peak_rss_bytes},
        });
        value.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn measures_jdoc_docstore_path_index_and_btree() {
        let report = run_slice6b(24, 1024).expect("slice 6b bench runs");
        let failures = check_slice6b(&report);
        assert!(failures.is_empty(), "slice 6b checks failed: {failures:?}");
        assert_eq!(report.documents, 24);
        assert_eq!(report.raw_jdoc_bytes, report.raw_jdoc_bytes.max(1));
        assert!(
            report.store_file_bytes > 0,
            "the committed store file has bytes on disk"
        );
        assert!(
            report.compression_ratio > 1.0,
            "the compressible overflow payload stores smaller than raw JDoc ({} vs {})",
            report.raw_jdoc_bytes,
            report.store_file_bytes
        );
        assert_eq!(report.path_index_entries, 24);
        assert_eq!(report.path_index_lookup_hits, 1);
        assert_eq!(report.btree_entries, 24);
        let json = report.to_json();
        assert!(json.contains("\"schema\":\"jawnql-bench/1\""));
        assert!(json.contains("\"slice\":\"6b\""));
        assert!(json.contains("\"btree_lookup_ok\":true"));
    }
}
