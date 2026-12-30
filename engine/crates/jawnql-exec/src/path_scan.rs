//! Storage-backed path-index scan for the planner's PathIndexLookup (slice 3,
//! job 00000898).
//!
//! The planner's logical `PathIndexLookup` names a path index, equality keys
//! and optional range bounds. The persisted storage path index
//! (`jawnql-storage::docstore`: `put_path_index` / `path_index_lookup` /
//! `path_index_scan` / `path_index_range` over `encode_index_key` keys) holds
//! one key per indexed document path. This module maps the logical lookup
//! onto those storage calls, reads the matched documents back, and evaluates
//! the residual predicate over each live document, so a predicate the index
//! does not fully cover still filters exactly.

use std::cmp::Ordering;
use std::collections::BTreeSet;

use jawnql_planner::path_index::{extract_path_predicate, ComparisonOp, PathIndexMatch};
use jawnql_planner::{BinOp, Expr as PlanExpr, UnOp};
use jawnql_storage::row::encode_index_key;
use jawnql_storage::Store;
use jawnql_types::Value as PlanValue;

use crate::ExecError;

/// One storage path-index lookup: the persisted index page and the
/// `PathIndexLookup`'s keys/range. The persisted index keys one value per
/// entry, so an equality lookup carries a single key and a range carries
/// bounds only; anything else is refused rather than silently scanned.
#[derive(Debug, Clone, PartialEq)]
pub struct StoragePathLookup {
    /// First page of the persisted path-index segment.
    pub index_page: u64,
    /// Equality prefix keys (single key for the single-value index).
    pub keys: Vec<PlanValue>,
    /// Lower bound on the next path (None = unbounded).
    pub lower: Option<PlanValue>,
    /// Whether `lower` is inclusive (`>=`) or exclusive (`>`).
    pub lower_inclusive: bool,
    /// Upper bound on the next path (None = unbounded).
    pub upper: Option<PlanValue>,
    /// Whether `upper` is inclusive (`<=`) or exclusive (`<`).
    pub upper_inclusive: bool,
    /// Multi-key index metadata (carried from the planner; duplicate pages
    /// are deduplicated by [`select_pages`]).
    pub multi_key: bool,
    /// Unique index metadata: at most one page is returned.
    pub unique: bool,
}

/// Sentinel upper bound for an unbounded range: every `encode_index_key`
/// key starts with a tag byte at or below `0x80`, so a key starting with
/// `0xFF` sorts after every real key.
const MAX_KEY_SENTINEL: [u8; 16] = [0xFF; 16];

impl StoragePathLookup {
    /// Build the storage lookup from a planner `PathIndexMatch` and the
    /// persisted path-index page.
    pub fn from_match(index_page: u64, matched: &PathIndexMatch) -> Self {
        StoragePathLookup {
            index_page,
            keys: matched.keys.clone(),
            lower: matched.lower.clone(),
            lower_inclusive: matched.lower_inclusive,
            upper: matched.upper.clone(),
            upper_inclusive: matched.upper_inclusive,
            multi_key: matched.multi_key,
            unique: matched.unique,
        }
    }
}

/// Select and read the documents for a planner `PathIndexMatch`, applying the
/// match's residual predicate over each live document. This is the executor
/// bridge from `match_path_index` / `lower_path_index` to the persisted
/// storage path index.
pub fn scan_match(
    store: &Store,
    index_page: u64,
    matched: &PathIndexMatch,
) -> Result<Vec<(u64, PlanValue)>, ExecError> {
    let lookup = StoragePathLookup::from_match(index_page, matched);
    scan_documents(store, &lookup, matched.residual.as_ref())
}

/// Select the document pages matching `lookup` through the persisted path
/// index: exact equality uses `path_index_lookup`; a range uses
/// `path_index_range` with the encoded bounds and the requested inclusivity;
/// an unconstrained lookup scans the whole index with `path_index_scan`.
/// Pages are deduplicated in index order. A composite equality prefix
/// (more than one key) or an equality key combined with a range is not
/// representable in the single-value persisted index yet and is refused
/// explicitly rather than scanned.
pub fn select_pages(store: &Store, lookup: &StoragePathLookup) -> Result<Vec<u64>, ExecError> {
    let mut pages: Vec<u64> = Vec::new();
    if lookup.keys.len() > 1 {
        return Err(ExecError::UnsupportedPlan(format!(
            "composite path-index lookup with {} equality keys is not persisted yet",
            lookup.keys.len()
        )));
    }
    if let Some(key) = lookup.keys.first() {
        if lookup.lower.is_some() || lookup.upper.is_some() {
            return Err(ExecError::UnsupportedPlan(
                "path-index equality key with a range is not representable in the single-value index"
                    .to_string(),
            ));
        }
        let encoded = encode_index_key(&[Some(key.clone())]);
        let found = store
            .path_index_lookup(lookup.index_page, &encoded)
            .map_err(ExecError::Storage)?;
        pages.extend(found);
    } else if lookup.lower.is_some() || lookup.upper.is_some() {
        let lo = lookup
            .lower
            .as_ref()
            .map(|value| encode_index_key(&[Some(value.clone())]))
            .unwrap_or_default();
        let hi = lookup
            .upper
            .as_ref()
            .map(|value| encode_index_key(&[Some(value.clone())]))
            .unwrap_or_else(|| MAX_KEY_SENTINEL.to_vec());
        let entries = store
            .path_index_range(lookup.index_page, &lo, &hi)
            .map_err(ExecError::Storage)?;
        for entry in entries {
            if !lookup.lower_inclusive && lookup.lower.is_some() && entry.key == lo {
                continue;
            }
            if !lookup.upper_inclusive && lookup.upper.is_some() && entry.key == hi {
                continue;
            }
            pages.push(entry.page);
        }
    } else {
        let entries = store
            .path_index_scan(lookup.index_page, &[])
            .map_err(ExecError::Storage)?;
        for entry in entries {
            pages.push(entry.page);
        }
    }
    let mut seen = BTreeSet::new();
    pages.retain(|page| seen.insert(*page));
    if lookup.unique && pages.len() > 1 {
        pages.truncate(1);
    }
    Ok(pages)
}

/// Read the documents matching `lookup` and keep only those where `residual`
/// (a planner expression over the DOCUMENT column) evaluates TRUE. `None`
/// keeps every matched document. Each item is `(document page, document)`.
pub fn scan_documents(
    store: &Store,
    lookup: &StoragePathLookup,
    residual: Option<&PlanExpr>,
) -> Result<Vec<(u64, PlanValue)>, ExecError> {
    let mut out = Vec::new();
    for page in select_pages(store, lookup)? {
        let doc = store.read_document(page).map_err(ExecError::Storage)?;
        if let Some(expr) = residual {
            if !eval_residual(&doc, expr)? {
                continue;
            }
        }
        out.push((page, doc));
    }
    Ok(out)
}

/// Evaluate a residual planner predicate over one document value (three-valued
/// logic: only TRUE keeps the row). Supports AND/OR/NOT, path comparisons
/// (`doc->path <op> literal` and the mirrored literal form) and path
/// IS NULL / IS NOT NULL; any other expression is refused explicitly so a
/// caller never silently drops rows.
pub fn eval_residual(doc: &PlanValue, expr: &PlanExpr) -> Result<bool, ExecError> {
    if let Some(pred) = extract_path_predicate(expr) {
        let Some(value) = doc.doc_get(&pred.path) else {
            return Ok(false);
        };
        if matches!(value, PlanValue::Null) || matches!(pred.value, PlanValue::Null) {
            return Ok(false);
        }
        let ordering = compare_ordering(value, &pred.value);
        return Ok(match pred.op {
            ComparisonOp::Eq => ordering == Some(Ordering::Equal),
            ComparisonOp::Lt => matches!(ordering, Some(Ordering::Less)),
            ComparisonOp::Le => matches!(ordering, Some(Ordering::Less | Ordering::Equal)),
            ComparisonOp::Gt => matches!(ordering, Some(Ordering::Greater)),
            ComparisonOp::Ge => matches!(ordering, Some(Ordering::Greater | Ordering::Equal)),
        });
    }
    match expr {
        PlanExpr::Binary {
            op: BinOp::And,
            left,
            right,
        } => Ok(eval_residual(doc, left)? && eval_residual(doc, right)?),
        PlanExpr::Binary {
            op: BinOp::Or,
            left,
            right,
        } => Ok(eval_residual(doc, left)? || eval_residual(doc, right)?),
        PlanExpr::Unary {
            op: UnOp::Not,
            expr,
        } => Ok(!eval_residual(doc, expr)?),
        PlanExpr::Unary {
            op: UnOp::IsNull,
            expr,
        } => {
            let path = path_of(expr).ok_or_else(|| unsupported(expr))?;
            Ok(matches!(doc.doc_get(path), None | Some(PlanValue::Null)))
        }
        PlanExpr::Unary {
            op: UnOp::IsNotNull,
            expr,
        } => {
            let path = path_of(expr).ok_or_else(|| unsupported(expr))?;
            Ok(!matches!(doc.doc_get(path), None | Some(PlanValue::Null)))
        }
        other => Err(unsupported(other)),
    }
}

fn path_of(expr: &PlanExpr) -> Option<&str> {
    match expr {
        PlanExpr::PathExtract { doc, path } => match doc.as_ref() {
            PlanExpr::Column(_) => Some(path.as_str()),
            _ => None,
        },
        _ => None,
    }
}

fn unsupported(expr: &PlanExpr) -> ExecError {
    ExecError::UnsupportedPlan(format!(
        "path-index residual expression {expr:?} is not supported"
    ))
}

fn compare_ordering(a: &PlanValue, b: &PlanValue) -> Option<Ordering> {
    match (a, b) {
        (PlanValue::Int(x), PlanValue::Int(y)) => Some(x.cmp(y)),
        (PlanValue::Float(x), PlanValue::Float(y)) => x.partial_cmp(y),
        (PlanValue::Int(x), PlanValue::Float(y)) => (*x as f64).partial_cmp(y),
        (PlanValue::Float(x), PlanValue::Int(y)) => x.partial_cmp(&(*y as f64)),
        (PlanValue::Text(x), PlanValue::Text(y)) => Some(x.cmp(y)),
        (PlanValue::Bool(x), PlanValue::Bool(y)) => Some(x.cmp(y)),
        (PlanValue::Bytes(x), PlanValue::Bytes(y)) => Some(x.cmp(y)),
        (PlanValue::Time(x), PlanValue::Time(y)) => Some(x.cmp(y)),
        _ => {
            if a == b {
                Some(Ordering::Equal)
            } else {
                None
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawnql_storage::StoreOptions;
    use std::path::PathBuf;

    const KEY: [u8; 32] = [0x6C; 32];

    fn temp_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "jawnql-exec-path-scan-{tag}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("path.jawnql")
    }

    fn doc(city: &str, age: i64, note: &str) -> PlanValue {
        PlanValue::object_from(vec![
            ("city".to_string(), PlanValue::Text(city.to_string())),
            ("age".to_string(), PlanValue::Int(age)),
            ("note".to_string(), PlanValue::Text(note.to_string())),
        ])
    }

    /// Three documents with a persisted path index over `city`:
    /// pages[0] = Paris 30, pages[1] = Paris 50, pages[2] = Berlin 40.
    fn setup(tag: &str) -> (PathBuf, Store, u64, Vec<u64>) {
        let path = temp_path(tag);
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let p0 = store.put_document(&doc("Paris", 30, "alpha")).unwrap();
        let p1 = store.put_document(&doc("Paris", 50, "beta")).unwrap();
        let p2 = store.put_document(&doc("Berlin", 40, "gamma")).unwrap();
        let index_page = store
            .put_path_index(&[(p0, "city"), (p1, "city"), (p2, "city")])
            .unwrap();
        store.commit().unwrap();
        (path, store, index_page, vec![p0, p1, p2])
    }

    fn lookup(index_page: u64, keys: Vec<PlanValue>) -> StoragePathLookup {
        StoragePathLookup {
            index_page,
            keys,
            lower: None,
            lower_inclusive: false,
            upper: None,
            upper_inclusive: false,
            multi_key: false,
            unique: false,
        }
    }

    fn path_expr(path: &str) -> PlanExpr {
        PlanExpr::PathExtract {
            doc: Box::new(PlanExpr::Column("doc".to_string())),
            path: path.to_string(),
        }
    }

    #[test]
    fn select_pages_uses_exact_lookup_and_dedupes() {
        let (path, store, index_page, pages) = setup("lookup");
        let paris = lookup(index_page, vec![PlanValue::Text("Paris".to_string())]);
        assert_eq!(select_pages(&store, &paris).unwrap(), vec![pages[0], pages[1]]);
        let rome = lookup(index_page, vec![PlanValue::Text("Rome".to_string())]);
        assert!(select_pages(&store, &rome).unwrap().is_empty());
        // An unconstrained lookup scans the whole index in key order.
        let all = lookup(index_page, vec![]);
        let scanned = select_pages(&store, &all).unwrap();
        assert_eq!(scanned.len(), 3);
        assert_eq!(scanned[0], pages[2]);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn select_pages_uses_range_bounds_with_inclusivity() {
        let (path, store, index_page, pages) = setup("range");
        let between = StoragePathLookup {
            lower: Some(PlanValue::Text("B".to_string())),
            lower_inclusive: true,
            upper: Some(PlanValue::Text("C".to_string())),
            upper_inclusive: true,
            ..lookup(index_page, vec![])
        };
        assert_eq!(select_pages(&store, &between).unwrap(), vec![pages[2]]);
        let above_berlin = StoragePathLookup {
            lower: Some(PlanValue::Text("Berlin".to_string())),
            lower_inclusive: false,
            ..lookup(index_page, vec![])
        };
        assert_eq!(
            select_pages(&store, &above_berlin).unwrap(),
            vec![pages[0], pages[1]]
        );
        let at_paris = StoragePathLookup {
            lower: Some(PlanValue::Text("Paris".to_string())),
            lower_inclusive: true,
            upper: Some(PlanValue::Text("Paris".to_string())),
            upper_inclusive: true,
            ..lookup(index_page, vec![])
        };
        assert_eq!(select_pages(&store, &at_paris).unwrap(), vec![pages[0], pages[1]]);
        let below_paris = StoragePathLookup {
            upper: Some(PlanValue::Text("Paris".to_string())),
            upper_inclusive: false,
            ..lookup(index_page, vec![])
        };
        assert_eq!(select_pages(&store, &below_paris).unwrap(), vec![pages[2]]);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn scan_documents_applies_residual_filter() {
        let (path, store, index_page, pages) = setup("residual");
        let paris = lookup(index_page, vec![PlanValue::Text("Paris".to_string())]);
        let residual = PlanExpr::Binary {
            op: BinOp::Ge,
            left: Box::new(path_expr("age")),
            right: Box::new(PlanExpr::Literal(PlanValue::Int(40))),
        };
        let docs = scan_documents(&store, &paris, Some(&residual)).unwrap();
        assert_eq!(docs.len(), 1);
        assert_eq!(docs[0].0, pages[1]);
        assert_eq!(docs[0].1.doc_get("age"), Some(&PlanValue::Int(50)));
        // Without the residual both Paris documents come back.
        let all = scan_documents(&store, &paris, None).unwrap();
        assert_eq!(all.len(), 2);
        // The mirrored literal form and IS NOT NULL work too.
        let mirrored = PlanExpr::Binary {
            op: BinOp::Gt,
            left: Box::new(PlanExpr::Literal(PlanValue::Int(40))),
            right: Box::new(path_expr("age")),
        };
        assert_eq!(
            scan_documents(&store, &paris, Some(&mirrored)).unwrap().len(),
            1
        );
        let has_note = PlanExpr::Unary {
            op: UnOp::IsNotNull,
            expr: Box::new(path_expr("note")),
        };
        assert_eq!(
            scan_documents(&store, &paris, Some(&has_note)).unwrap().len(),
            2
        );
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn select_pages_refuses_composite_and_pins_unique_coverage() {
        let (path, store, index_page, pages) = setup("coverage");
        let composite = lookup(
            index_page,
            vec![PlanValue::Text("Paris".to_string()), PlanValue::Int(30)],
        );
        assert!(matches!(
            select_pages(&store, &composite),
            Err(ExecError::UnsupportedPlan(_))
        ));
        let mut unique = lookup(index_page, vec![PlanValue::Text("Paris".to_string())]);
        unique.unique = true;
        assert_eq!(select_pages(&store, &unique).unwrap(), vec![pages[0]]);
        // An unsupported residual is refused, never silently dropped.
        let unsupported = PlanExpr::Function {
            name: "lower".to_string(),
            args: vec![path_expr("city")],
            distinct: false,
        };
        let paris = lookup(index_page, vec![PlanValue::Text("Paris".to_string())]);
        assert!(matches!(
            scan_documents(&store, &paris, Some(&unsupported)),
            Err(ExecError::UnsupportedPlan(_))
        ));
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn scan_match_selects_from_planner_match_with_residual() {
        let (path, store, index_page, pages) = setup("match");
        let spec = jawnql_planner::path_index::PathIndexSpec::new(
            "idx_city",
            "people",
            "doc",
            "city",
        );
        // predicate: doc->city = 'Paris' AND doc->age >= 40
        let predicate = PlanExpr::Binary {
            op: BinOp::And,
            left: Box::new(PlanExpr::Binary {
                op: BinOp::Eq,
                left: Box::new(path_expr("city")),
                right: Box::new(PlanExpr::Literal(PlanValue::Text("Paris".to_string()))),
            }),
            right: Box::new(PlanExpr::Binary {
                op: BinOp::Ge,
                left: Box::new(path_expr("age")),
                right: Box::new(PlanExpr::Literal(PlanValue::Int(40))),
            }),
        };
        let matched = jawnql_planner::path_index::match_path_index(
            &predicate,
            "people",
            "doc",
            &[spec],
        )
        .expect("index matches");
        assert_eq!(matched.keys, vec![PlanValue::Text("Paris".to_string())]);
        assert!(matched.residual.is_some());
        let docs = scan_match(&store, index_page, &matched).unwrap();
        assert_eq!(docs.len(), 1);
        assert_eq!(docs[0].0, pages[1]);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }
}
