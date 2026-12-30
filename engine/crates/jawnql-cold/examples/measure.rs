//! Operator measurement for jawnql slice 8b (job 00000714): cold columnar
//! segments on a read-only export of the real append-only collections.
//!
//! This example is not run by the normal `cargo test` gate (it reads an
//! export file produced from a throwaway DB copy under `/tmp`). It prints
//! aggregate bytes, chosen encodings and scan timings only — never row
//! values — so no live row data is recorded.
//!
//! Export container (little-endian), one or more tables per file:
//!   magic `JQCOLDEXP1`, u32 table_count, then per table:
//!     u32 name_len + name,
//!     u32 col_count, then per column: u32 name_len + name + u8 kind
//!       (0 Int, 1 Float, 2 Text, 3 Bool),
//!     u64 row_count, then per row / per column:
//!       u8 present (0 = NULL); if present: u8 value tag then payload
//!         tag 0 Int:   8 bytes LE i64
//!         tag 1 Float: 8 bytes LE f64
//!         tag 2 Text:  u32 byte len + UTF-8 bytes
//!         tag 3 Bool:  1 byte

use std::env;
use std::fs;
use std::time::Instant;

use jawnql_cold::{ColumnKind, ColumnSchema, ColumnValue, ColumnarSegment, Predicate};

const MAGIC: &[u8; 10] = b"JQCOLDEXP1";

struct Reader<'a> {
    b: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(b: &'a [u8]) -> Self {
        Reader { b, pos: 0 }
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        if self.pos + n > self.b.len() {
            return Err("truncated export".to_string());
        }
        let s = &self.b[self.pos..self.pos + n];
        self.pos += n;
        Ok(s)
    }

    fn u8(&mut self) -> Result<u8, String> {
        Ok(self.take(1)?[0])
    }

    fn u32(&mut self) -> Result<u32, String> {
        let a = self.take(4)?;
        Ok(u32::from_le_bytes([a[0], a[1], a[2], a[3]]))
    }

    fn u64(&mut self) -> Result<u64, String> {
        let a = self.take(8)?;
        Ok(u64::from_le_bytes(a.try_into().expect("8 bytes")))
    }

    fn i64(&mut self) -> Result<i64, String> {
        let a = self.take(8)?;
        Ok(i64::from_le_bytes(a.try_into().expect("8 bytes")))
    }

    fn f64(&mut self) -> Result<f64, String> {
        let a = self.take(8)?;
        Ok(f64::from_le_bytes(a.try_into().expect("8 bytes")))
    }

    fn text(&mut self) -> Result<String, String> {
        let n = self.u32()? as usize;
        let s = self.take(n)?;
        String::from_utf8(s.to_vec()).map_err(|_| "invalid utf-8 text".to_string())
    }
}

/// Run `f` after warmup, return (median wall ms over `iters`, last rows, last segments).
fn median_scan<F>(warmup: u32, iters: u32, mut f: F) -> (f64, usize, usize)
where
    F: FnMut() -> (usize, usize),
{
    for _ in 0..warmup {
        f();
    }
    let mut samples = Vec::with_capacity(iters as usize);
    let mut last = (0usize, 0usize);
    for _ in 0..iters {
        let start = Instant::now();
        last = f();
        samples.push(start.elapsed().as_secs_f64() * 1000.0);
    }
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    (samples[samples.len() / 2], last.0, last.1)
}

fn main() {
    let path = env::args()
        .nth(1)
        .expect("usage: measure <export.cold>");
    let data = fs::read(&path).expect("read export file");
    let mut r = Reader::new(&data);

    let magic = r.take(MAGIC.len()).expect("magic bytes");
    if magic != MAGIC.as_slice() {
        panic!("bad export magic");
    }
    let table_count = r.u32().expect("table count") as usize;

    for _ in 0..table_count {
        let tname = r.text().expect("table name");
        let ncol = r.u32().expect("col count") as usize;

        let mut schema: Vec<ColumnSchema> = Vec::with_capacity(ncol);
        for _ in 0..ncol {
            let name = r.text().expect("col name");
            let kind_byte = r.u8().expect("col kind");
            let kind = match kind_byte {
                0 => ColumnKind::Int,
                1 => ColumnKind::Float,
                3 => ColumnKind::Bool,
                _ => ColumnKind::Text,
            };
            schema.push(ColumnSchema::new(&name, kind));
        }

        let nrows = r.u64().expect("row count") as usize;
        let mut rows: Vec<Vec<ColumnValue>> = Vec::with_capacity(nrows);
        let mut null_cells = 0usize;

        for _ in 0..nrows {
            let mut row = Vec::with_capacity(ncol);
            for _ in 0..ncol {
                let present = r.u8().expect("present byte");
                if present == 0 {
                    row.push(ColumnValue::Null);
                    null_cells += 1;
                    continue;
                }
                let tag = r.u8().expect("value tag");
                let val = match tag {
                    0 => ColumnValue::Int(r.i64().expect("int payload")),
                    1 => ColumnValue::Float(r.f64().expect("float payload")),
                    2 => ColumnValue::Text(r.text().expect("text payload")),
                    3 => ColumnValue::Bool(r.u8().expect("bool payload") != 0),
                    other => panic!("bad value tag {other}"),
                };
                row.push(val);
            }
            rows.push(row);
        }

        // Real plain payload bytes for non-null values (matches write_plain_value;
        // nulls live in the separate bitmap, common to both encodings).
        let mut plain_payload = 0usize;
        for row in &rows {
            for v in row {
                match v {
                    ColumnValue::Null => {}
                    ColumnValue::Int(_) | ColumnValue::Float(_) => plain_payload += 8,
                    ColumnValue::Bool(_) => plain_payload += 1,
                    ColumnValue::Text(s) => plain_payload += 4 + s.len(),
                }
            }
        }

        let seg = ColumnarSegment::seal(&schema, &rows).expect("seal segment");
        let cold_payload = seg.encoded_bytes();
        let serialized = seg.to_bytes().len();
        let lib_plain_est = seg.plain_bytes();
        let cols = seg.schema().len();

        let encs: Vec<String> = (0..cols)
            .map(|c| {
                let name = &seg.schema()[c].name;
                let enc = seg
                    .encoding(c)
                    .map(|e| format!("{e:?}"))
                    .unwrap_or_else(|| "?".to_string());
                format!("{name}:{enc}")
            })
            .collect();

        let all: Vec<usize> = (0..cols).collect();
        let (full_ms, full_rows, full_seg) = median_scan(5, 30, || {
            let mut sc = 0usize;
            let out = seg.scan(&all, None, Some(&mut sc)).expect("full scan");
            (out.len(), sc)
        });

        let proj: Vec<usize> = if cols >= 3 {
            vec![0usize, 1, 2]
        } else {
            all.clone()
        };
        let (proj_ms, proj_rows, proj_seg) = median_scan(5, 30, || {
            let mut sc = 0usize;
            let out = seg.scan(&proj, None, Some(&mut sc)).expect("projected scan");
            (out.len(), sc)
        });

        // Zone-map pruning: prefer an Int range bound above the zone (Gt(MAX)
        // excludes every segment); otherwise IsNull on a zero-null column.
        let mut pruned_ms = f64::NAN;
        let mut pruned_via = "none";
        let mut pruned_seg = 0usize;
        let mut pruned_rows = 0usize;

        if let Some(icol) = seg
            .schema()
            .iter()
            .position(|c| c.kind == ColumnKind::Int)
        {
            let pred = Predicate::Gt(ColumnValue::Int(i64::MAX));
            let (ms, rn, sc) = median_scan(5, 30, || {
                let mut n = 0usize;
                let out = seg
                    .scan(&[icol], Some((icol, &pred)), Some(&mut n))
                    .expect("pruned int scan");
                (out.len(), n)
            });
            pruned_ms = ms;
            pruned_via = "int-gt-max-zone";
            pruned_rows = rn;
            pruned_seg = sc;
        } else if let Some(zcol) = (0..cols).find(|&c| {
            seg.zone_map(c)
                .map(|z| z.null_count == 0)
                .unwrap_or(false)
        }) {
            let pred = Predicate::IsNull;
            let (ms, rn, sc) = median_scan(5, 30, || {
                let mut n = 0usize;
                let out = seg
                    .scan(&[zcol], Some((zcol, &pred)), Some(&mut n))
                    .expect("pruned null scan");
                (out.len(), n)
            });
            pruned_ms = ms;
            pruned_via = "is-null-zero-null-zone";
            pruned_rows = rn;
            pruned_seg = sc;
        }

        let ratio = cold_payload as f64 / plain_payload.max(1) as f64;
        let saved = (1.0 - ratio) * 100.0;

        println!("=== cold-measure: {tname} ===");
        println!("rows={nrows} cols={cols} null_cells={null_cells}");
        println!("plain_payload_bytes={plain_payload}");
        println!("cold_payload_bytes={cold_payload}");
        println!("payload_cold_over_plain={ratio:.4} saved_pct={saved:.1}");
        println!("segment_serialized_bytes={serialized} lib_plain_estimate_bytes={lib_plain_est}");
        println!("encodings={}", encs.join(","));
        println!(
            "scan_full_ms={full_ms:.4} scan_full_rows={full_rows} scan_full_segments={full_seg}"
        );
        println!(
            "scan_projected_ms={proj_ms:.4} proj_cols={} scan_projected_rows={proj_rows} scan_projected_segments={proj_seg}",
            proj.len()
        );
        println!(
            "scan_pruned_ms={pruned_ms:.4} pruned_via={pruned_via} pruned_rows={pruned_rows} pruned_segments={pruned_seg}"
        );
        println!();
    }
}
