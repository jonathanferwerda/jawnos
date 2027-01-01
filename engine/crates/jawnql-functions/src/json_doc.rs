//! JSON1 SQL dispatch over native JDoc DOCUMENT values and legacy JSON text
//! (docs/jawnql-format.md sections 12.5/12.7, docs/jawnql.md decision 22;
//! slice 6b seam 2 in job 00000719).
//!
//! A native `DOCUMENT` value reaches the SQL layer as a SQLite `BLOB` carrying
//! canonical JDoc v1 bytes (row type tag `0x0A`); legacy JSON text is a `TEXT`
//! value. The helpers here recognise the native form ([`is_jdoc`]), convert
//! between the SQLite storage classes and `jawnql_types::Value`, and dispatch
//! JSON1 functions so `json_valid`, `json_type`, `json_extract`,
//! `json_array_length`, `json_object` and `json_array` behave the same over
//! native documents and legacy JSON text
//! (SQLite JSON1 semantics, verified against sqlite3 3.46.1 through
//! `t/fixtures/jawnql-jdoc-json1.json`). `json_each` is table-valued in SQLite;
//! [`json_each_sql`] returns its rows for both input forms for the executor to
//! stream.

use jawnql_codec::jdoc::{self, Jdoc, JdocError};
use jawnql_codec::jdoc_ops;
use jawnql_types::{parse_path, Decimal, PathSegment, Value as DocValue};

use crate::{FuncError, Value};

/// The JSON1 `json_each` row type from the codec helpers.
pub use jawnql_codec::jdoc_ops::JsonEachRow;

fn codec_error(err: JdocError) -> FuncError {
    FuncError::InvalidJson(err.to_string())
}

/// True when a SQL value carries a native JDoc `DOCUMENT`: a `BLOB` whose
/// bytes open as a valid canonical JDoc v1 document (magic `JD`, version 1,
/// header/key/overflow tables valid).
pub fn is_jdoc(value: &Value) -> bool {
    match value {
        Value::Blob(bytes) => {
            bytes.len() >= jdoc::HEADER_LEN
                && bytes[0..2] == jdoc::MAGIC
                && Jdoc::open_default(bytes).is_ok()
        }
        _ => false,
    }
}

/// Decode a native JDoc document `BLOB` to the canonical document value.
pub fn decode_document(value: &Value) -> Result<DocValue, FuncError> {
    match value {
        Value::Blob(bytes) => jdoc::decode_document(bytes).map_err(codec_error),
        _ => Err(FuncError::TypeMismatch(
            "expected a native JDoc DOCUMENT blob".to_string(),
        )),
    }
}

/// Convert a SQL value to a document value: a JDoc `BLOB` decodes, `TEXT` is
/// parsed as legacy JSON text, and NULL/INTEGER/REAL become scalar document
/// values. A `BLOB` that is not JDoc is an `InvalidJson` error (the legacy
/// text-in-a-blob case goes through `sql_to_document_text` in the legacy
/// `eval_scalar` path, which is unchanged).
pub fn sql_to_document(value: &Value) -> Result<DocValue, FuncError> {
    match value {
        Value::Null => Ok(DocValue::Null),
        Value::Int(number) => Ok(DocValue::Int(*number)),
        Value::Real(number) => {
            if number.is_finite() {
                Ok(DocValue::Float(*number))
            } else {
                Err(FuncError::InvalidJson(
                    "non-finite REAL is not a JSON document value".to_string(),
                ))
            }
        }
        Value::Text(text) => jdoc_ops::from_json_text(text).map_err(codec_error),
        Value::RawText(bytes) => {
            jdoc_ops::from_json_text(&String::from_utf8_lossy(bytes)).map_err(codec_error)
        }
        Value::Blob(bytes) => {
            if is_jdoc(value) {
                jdoc::decode_document(bytes).map_err(codec_error)
            } else {
                Err(FuncError::InvalidJson(
                    "BLOB is not a JDoc DOCUMENT".to_string(),
                ))
            }
        }
    }
}

/// Encode a document value as a native `DOCUMENT` SQL value (a JDoc `BLOB`).
pub fn document_to_blob(value: &DocValue) -> Result<Value, FuncError> {
    Ok(Value::Blob(
        jdoc::encode_document(value).map_err(codec_error)?,
    ))
}

/// Render a document value as legacy JSON text.
pub fn document_to_json_text(value: &DocValue) -> Result<Value, FuncError> {
    Ok(Value::Text(jdoc::to_json_text(value).map_err(codec_error)?))
}

/// Convert a document value to a SQLite storage-class value for a JSON1
/// result column: JSON true/false become INTEGER 1/0, objects/arrays become
/// their JSON text, decimal becomes REAL, uuid becomes its dashed TEXT, time
/// becomes its epoch-millisecond INTEGER and bytes become BLOB.
pub fn doc_to_sql(value: &DocValue) -> Value {
    match value {
        DocValue::Null => Value::Null,
        DocValue::Bool(flag) => Value::Int(if *flag { 1 } else { 0 }),
        DocValue::Int(number) => Value::Int(*number),
        DocValue::Float(number) => Value::Real(*number),
        DocValue::Decimal(decimal) => Value::Real(decimal_as_f64(*decimal)),
        DocValue::Text(text) => Value::Text(text.clone()),
        DocValue::Bytes(bytes) => Value::Blob(bytes.clone()),
        DocValue::Uuid(uuid) => Value::Text(uuid_string(*uuid)),
        DocValue::Time(time) => Value::Int(*time),
        DocValue::Array(_) | DocValue::Object(_) => {
            Value::Text(jdoc::to_json_text(value).unwrap_or_else(|_| "null".to_string()))
        }
    }
}

fn decimal_as_f64(decimal: Decimal) -> f64 {
    let canonical = Decimal::canonical(decimal.scale, decimal.negative, decimal.magnitude);
    let magnitude = canonical.magnitude as f64 / 10f64.powi(canonical.scale as i32);
    if canonical.negative && canonical.magnitude != 0 {
        -magnitude
    } else {
        magnitude
    }
}

fn uuid_string(uuid: [u8; 16]) -> String {
    let hex: String = uuid.iter().map(|byte| format!("{byte:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    )
}

/// Map a SQL argument for `json_object`/`json_array`: a native JDoc `BLOB`
/// embeds as that document, any other value maps to the same scalar JSON
/// shape [`json_from_value`](crate::json_from_value) uses for legacy text (TEXT
/// stays a JSON string, not parsed).
fn sql_arg_to_doc(value: &Value) -> Result<DocValue, FuncError> {
    if is_jdoc(value) {
        return decode_document(value);
    }
    match value {
        Value::Null => Ok(DocValue::Null),
        Value::Int(number) => Ok(DocValue::Int(*number)),
        Value::Real(number) => {
            if number.is_finite() {
                Ok(DocValue::Float(*number))
            } else {
                Err(FuncError::InvalidJson(
                    "non-finite REAL is not a JSON value".to_string(),
                ))
            }
        }
        Value::Text(text) => Ok(DocValue::Text(text.clone())),
        Value::RawText(bytes) => Ok(DocValue::Text(String::from_utf8_lossy(bytes).into_owned())),
        Value::Blob(bytes) => Ok(DocValue::Text(String::from_utf8_lossy(bytes).into_owned())),
    }
}

/// SQLite `json_valid` over a native document or legacy JSON text. A native
/// JDoc `BLOB` is valid by construction; TEXT (or a non-JDoc BLOB) is valid
/// when it parses as strict JSON; NULL and numbers are 0 (matching the
/// existing legacy dispatch in `eval_scalar`).
pub fn json_valid_sql(value: &Value) -> bool {
    match value {
        Value::Null => false,
        Value::Blob(bytes) if is_jdoc(value) => {
            let _ = bytes;
            true
        }
        Value::Text(text) => jdoc_ops::json_valid_text(text),
        Value::Blob(bytes) => jdoc_ops::json_valid_text(&String::from_utf8_lossy(bytes)),
        _ => false,
    }
}

/// SQLite `json_type(value[, path])` over a native document or legacy JSON
/// text: the JSON type name at `path` as TEXT, or NULL for a missing path;
/// without a path, the type of the whole value.
pub fn json_type_sql(value: &Value, path: Option<&str>) -> Result<Value, FuncError> {
    let doc = sql_to_document(value)?;
    Ok(match path {
        Some(path) => match jdoc_ops::json_type(&doc, path) {
            Some(name) => Value::Text(name.to_string()),
            None => Value::Null,
        },
        None => Value::Text(jdoc_ops::json_type_name(&doc).to_string()),
    })
}

/// SQLite `json_extract(value, path...)` over a native document or legacy
/// JSON text: one path returns the value (SQL storage classes; containers as
/// JSON text, JSON true/false as 1/0); several paths return a JSON array text
/// with JSON null for missing paths, or NULL when every path is missing.
pub fn json_extract_sql(value: &Value, paths: &[&str]) -> Result<Value, FuncError> {
    let doc = sql_to_document(value)?;
    if paths.len() == 1 {
        return Ok(match jdoc_ops::json_extract(&doc, paths[0]) {
            Some(found) => doc_to_sql(&found),
            None => Value::Null,
        });
    }
    Ok(match jdoc_ops::json_extract_many(&doc, paths) {
        Some(found) => doc_to_sql(&found),
        None => Value::Null,
    })
}

/// SQLite `json_object(key, value, ...)` over document values: key/value
/// pairs become a canonical object (sorted keys, duplicate keys last-wins) and
/// the result is its JSON text. A native JDoc `BLOB` value embeds the document
/// rather than a quoted string.
pub fn json_object_sql(pairs: &[(String, Value)]) -> Result<Value, FuncError> {
    let mut entries = Vec::with_capacity(pairs.len());
    for (key, value) in pairs {
        entries.push((key.clone(), sql_arg_to_doc(value)?));
    }
    let object = jdoc_ops::json_object(entries);
    document_to_json_text(&object)
}

/// SQLite `json_array(value, ...)` over document values: the result is the
/// JSON array text; a native JDoc `BLOB` element embeds as that document.
pub fn json_array_sql(values: &[Value]) -> Result<Value, FuncError> {
    let mut items = Vec::with_capacity(values.len());
    for value in values {
        items.push(sql_arg_to_doc(value)?);
    }
    let array = jdoc_ops::json_array(items);
    document_to_json_text(&array)
}

/// SQLite `json_array_length(value[, path])` over a native document or legacy
/// JSON text. A missing path is SQL NULL; a present non-array value is 0;
/// an array returns its element count.
pub fn json_array_length_sql(
    value: &Value,
    path: Option<&str>,
) -> Result<Value, FuncError> {
    let doc = sql_to_document(value)?;
    let target = match path {
        Some(path) => match jdoc_ops::json_extract(&doc, path) {
            Some(found) => found,
            None => return Ok(Value::Null),
        },
        None => doc,
    };
    Ok(Value::Int(match target {
        DocValue::Array(items) => items.len() as i64,
        _ => 0,
    }))
}

/// SQLite JSON1 mutation modes shared by `json_insert`, `json_replace` and
/// `json_set`.
#[derive(Clone, Copy, PartialEq, Eq)]
enum MutateMode {
    Insert,
    Replace,
    Set,
}

/// Apply one SQLite JSON1 mutation path to a document in place.
///
/// Mirrors SQLite's `json_set`/`json_insert`/`json_replace`: a missing key (or
/// an array index equal to the length) creates the value and its missing
/// intermediate containers for `Insert`/`Set`, only replaces an existing value
/// for `Replace`, and never turns an existing scalar or JSON null into a
/// container. An out-of-range array index or a path stepping through a
/// non-container is a no-op, matching SQLite.
fn mutate_path(
    doc: &mut DocValue,
    path: &str,
    value: DocValue,
    mode: MutateMode,
) -> Result<(), FuncError> {
    let segments = parse_path(path)
        .map_err(|err| FuncError::InvalidJson(format!("bad JSON path '{path}': {err}")))?;
    mutate_at(doc, &segments, value, mode);
    Ok(())
}

fn mutate_at(target: &mut DocValue, path: &[PathSegment], value: DocValue, mode: MutateMode) {
    let Some((first, rest)) = path.split_first() else {
        // The document root always exists: insert is a no-op, replace/set write it.
        if matches!(mode, MutateMode::Replace | MutateMode::Set) {
            *target = value;
        }
        return;
    };
    match first {
        PathSegment::Key(key) => {
            let DocValue::Object(entries) = target else {
                return;
            };
            let existing = entries.binary_search_by(|(k, _)| k.as_str().cmp(key.as_str()));
            match existing {
                Ok(index) => {
                    if rest.is_empty() {
                        if matches!(mode, MutateMode::Replace | MutateMode::Set) {
                            entries[index].1 = value;
                        }
                    } else {
                        mutate_at(&mut entries[index].1, rest, value, mode);
                    }
                }
                Err(index) => {
                    if matches!(mode, MutateMode::Replace) {
                        return;
                    }
                    if rest.is_empty() {
                        entries.insert(index, (key.clone(), value));
                    } else {
                        let mut child = new_container(rest);
                        mutate_at(&mut child, rest, value, mode);
                        entries.insert(index, (key.clone(), child));
                    }
                }
            }
        }
        PathSegment::Index(index) => {
            let DocValue::Array(items) = target else {
                return;
            };
            let index = *index;
            if index < items.len() {
                if rest.is_empty() {
                    if matches!(mode, MutateMode::Replace | MutateMode::Set) {
                        items[index] = value;
                    }
                } else {
                    mutate_at(&mut items[index], rest, value, mode);
                }
            } else if index == items.len() {
                if matches!(mode, MutateMode::Replace) {
                    return;
                }
                if rest.is_empty() {
                    items.push(value);
                } else {
                    let mut child = new_container(rest);
                    mutate_at(&mut child, rest, value, mode);
                    items.push(child);
                }
            }
        }
    }
}

/// The container a missing path segment creates when descending into a new
/// value: an object for a key, an array for an index.
fn new_container(rest: &[PathSegment]) -> DocValue {
    match rest.first() {
        Some(PathSegment::Key(_)) => DocValue::Object(Vec::new()),
        Some(PathSegment::Index(_)) => DocValue::Array(Vec::new()),
        None => DocValue::Null,
    }
}

fn mutate_sql(
    value: &Value,
    pairs: &[(String, Value)],
    mode: MutateMode,
) -> Result<Value, FuncError> {
    let mut doc = sql_to_document(value)?;
    for (path, raw) in pairs {
        let new_value = sql_arg_to_doc(raw)?;
        mutate_path(&mut doc, path, new_value, mode)?;
    }
    document_to_json_text(&doc)
}

/// SQLite `json_insert(value, path, value, ...)` over a native document or
/// legacy JSON text: insert each value only where its path is missing, left to
/// right; an existing path is left unchanged. A path that steps through a
/// non-container or an out-of-range array index is a no-op.
pub fn json_insert_sql(value: &Value, pairs: &[(String, Value)]) -> Result<Value, FuncError> {
    mutate_sql(value, pairs, MutateMode::Insert)
}

/// SQLite `json_replace(value, path, value, ...)` over a native document or
/// legacy JSON text: replace a value only where its path already exists; a
/// missing path never creates containers.
pub fn json_replace_sql(value: &Value, pairs: &[(String, Value)]) -> Result<Value, FuncError> {
    mutate_sql(value, pairs, MutateMode::Replace)
}

/// SQLite `json_set(value, path, value, ...)` over a native document or legacy
/// JSON text: replace an existing path or create a missing one (and its
/// intermediate containers).
pub fn json_set_sql(value: &Value, pairs: &[(String, Value)]) -> Result<Value, FuncError> {
    mutate_sql(value, pairs, MutateMode::Set)
}

/// SQLite `json_remove(value, path, ...)` over a native document or legacy JSON
/// text: remove each path left to right (array elements shift down, missing
/// paths are no-ops). A NULL path or removing the root (`$`) yields SQL NULL,
/// matching SQLite.
pub fn json_remove_sql(value: &Value, paths: &[Option<String>]) -> Result<Value, FuncError> {
    if paths.iter().any(|path| path.is_none()) {
        return Ok(Value::Null);
    }
    let mut doc = sql_to_document(value)?;
    for path in paths.iter().flatten() {
        let segments = parse_path(path)
            .map_err(|err| FuncError::InvalidJson(format!("bad JSON path '{path}': {err}")))?;
        if segments.is_empty() {
            return Ok(Value::Null);
        }
        let _ = doc.doc_remove(path);
    }
    document_to_json_text(&doc)
}

/// SQLite `json_patch(target, patch)` over a native document or legacy JSON
/// text, implementing RFC 7396 JSON Merge Patch: objects merge recursively, a
/// null patch member deletes the key, and arrays or scalars replace the target.
pub fn json_patch_sql(target: &Value, patch: &Value) -> Result<Value, FuncError> {
    let base = sql_to_document(target)?;
    let change = sql_to_document(patch)?;
    document_to_json_text(&merge_patch(base, change))
}

fn merge_patch(target: DocValue, patch: DocValue) -> DocValue {
    let DocValue::Object(patch_entries) = patch else {
        return patch;
    };
    let mut entries = match target {
        DocValue::Object(entries) => entries,
        _ => Vec::new(),
    };
    for (key, patch_value) in patch_entries {
        let existing = entries.binary_search_by(|(k, _)| k.as_str().cmp(key.as_str()));
        match patch_value {
            DocValue::Null => {
                if let Ok(index) = existing {
                    entries.remove(index);
                }
            }
            value => {
                let merged = match existing {
                    Ok(index) => {
                        let current = std::mem::replace(&mut entries[index].1, DocValue::Null);
                        merge_patch(current, value)
                    }
                    Err(_) => merge_patch(DocValue::Null, value),
                };
                match entries.binary_search_by(|(k, _)| k.as_str().cmp(key.as_str())) {
                    Ok(index) => entries[index].1 = merged,
                    Err(index) => entries.insert(index, (key, merged)),
                }
            }
        }
    }
    DocValue::Object(entries)
}

/// SQLite `json_each(value[, path])` rows over a native document or legacy
/// JSON text: one row per array element or object member, or one row for a
/// scalar at the path; a missing path yields no rows. Each row carries SQLite's
/// key/value/type/atom/fullkey/path columns ([`JsonEachRow`]).
pub fn json_each_sql(value: &Value, path: &str) -> Result<Vec<JsonEachRow>, FuncError> {
    let doc = sql_to_document(value)?;
    Ok(jdoc_ops::json_each(&doc, path))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture_value<'a>(value: &'a DocValue, key: &str) -> &'a DocValue {
        value
            .get_key(key)
            .unwrap_or_else(|| panic!("fixture missing {key}"))
    }

    fn fixture_array<'a>(value: &'a DocValue, key: &str) -> &'a Vec<DocValue> {
        fixture_value(value, key)
            .as_array()
            .unwrap_or_else(|| panic!("fixture {key} is not an array"))
    }

    fn fixture_missing(case: &DocValue) -> bool {
        case.get_key("missing").and_then(|v| v.as_bool()) == Some(true)
    }

    fn fixture() -> DocValue {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../t/fixtures/jawnql-jdoc-json1.json");
        let text = std::fs::read_to_string(&path)
            .unwrap_or_else(|err| panic!("read {}: {err}", path.display()));
        jdoc_ops::from_json_text(&text).expect("fixture is valid JSON")
    }

    fn doc(json: &str) -> DocValue {
        jdoc_ops::from_json_text(json).expect("valid JSON")
    }

    fn native(json: &str) -> Value {
        document_to_blob(&doc(json)).expect("native document blob")
    }

    #[test]
    fn native_document_detection_and_value_bridge() {
        let blob = native("{\"a\":1}");
        assert!(is_jdoc(&blob));
        assert!(!is_jdoc(&Value::Text("{\"a\":1}".to_string())));
        assert!(!is_jdoc(&Value::Blob(vec![1, 2, 3])));
        assert!(!is_jdoc(&Value::Blob(b"JDnot-a-doc".to_vec())));
        assert!(!is_jdoc(&Value::Null));

        assert_eq!(decode_document(&blob).unwrap(), doc("{\"a\":1}"));
        assert!(matches!(
            decode_document(&Value::Text("{}".into())),
            Err(FuncError::TypeMismatch(_))
        ));
        // JSON text -> document -> blob -> document round trip.
        let parsed = sql_to_document(&Value::Text("{\"b\":2,\"a\":1}".into())).unwrap();
        let encoded = document_to_blob(&parsed).unwrap();
        assert_eq!(decode_document(&encoded).unwrap(), parsed);
        assert_eq!(sql_to_document(&encoded).unwrap(), parsed);
        // Scalar SQL inputs.
        assert_eq!(sql_to_document(&Value::Null).unwrap(), DocValue::Null);
        assert_eq!(sql_to_document(&Value::Int(3)).unwrap(), DocValue::Int(3));
        assert_eq!(
            sql_to_document(&Value::Real(1.5)).unwrap(),
            DocValue::Float(1.5)
        );
        assert!(matches!(
            sql_to_document(&Value::Real(f64::NAN)),
            Err(FuncError::InvalidJson(_))
        ));
        assert!(matches!(
            sql_to_document(&Value::Blob(vec![0, 1])),
            Err(FuncError::InvalidJson(_))
        ));

        // SQL projection of native typed values.
        assert_eq!(doc_to_sql(&DocValue::Null), Value::Null);
        assert_eq!(doc_to_sql(&DocValue::Bool(true)), Value::Int(1));
        assert_eq!(doc_to_sql(&DocValue::Bool(false)), Value::Int(0));
        assert_eq!(doc_to_sql(&DocValue::Int(-2)), Value::Int(-2));
        assert_eq!(doc_to_sql(&DocValue::Float(2.5)), Value::Real(2.5));
        assert_eq!(
            doc_to_sql(&DocValue::Decimal(Decimal::new(1, false, 5))),
            Value::Real(0.5)
        );
        assert_eq!(
            doc_to_sql(&DocValue::Text("x".into())),
            Value::Text("x".into())
        );
        assert_eq!(
            doc_to_sql(&DocValue::Bytes(vec![1, 2])),
            Value::Blob(vec![1, 2])
        );
        assert_eq!(doc_to_sql(&DocValue::Time(7)), Value::Int(7));
        assert_eq!(
            doc_to_sql(&DocValue::Uuid([0u8; 16])),
            Value::Text("00000000-0000-0000-0000-000000000000".into())
        );
        assert_eq!(doc_to_sql(&doc("[1,2]")), Value::Text("[1,2]".into()));
        assert_eq!(
            document_to_json_text(&doc("{\"a\":1}")).unwrap(),
            Value::Text("{\"a\":1}".into())
        );
    }

    #[test]
    fn json1_functions_match_the_sqlite_fixture_over_native_and_legacy() {
        let fixture = fixture();
        assert_eq!(
            fixture_value(&fixture, "schema").as_str(),
            Some("jawnql-jdoc-json1/1")
        );

        for case in fixture_array(&fixture, "extract") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let path = fixture_value(case, "path").as_str().unwrap();
            let legacy = Value::Text(json.to_string());
            let native_sql = native(json);
            let got_native = json_extract_sql(&native_sql, &[path]).unwrap();
            let got_legacy = json_extract_sql(&legacy, &[path]).unwrap();
            assert_eq!(
                got_native, got_legacy,
                "native/legacy json_extract {json} {path}"
            );
            if fixture_missing(case) {
                assert_eq!(
                    got_native,
                    Value::Null,
                    "json_extract {json} {path} missing"
                );
            } else {
                let expected = doc_to_sql(fixture_value(case, "expected"));
                assert_eq!(got_native, expected, "json_extract {json} {path}");
            }
        }

        for case in fixture_array(&fixture, "type") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let path = fixture_value(case, "path").as_str().unwrap();
            let native_sql = native(json);
            let legacy = Value::Text(json.to_string());
            let got_native = json_type_sql(&native_sql, Some(path)).unwrap();
            let got_legacy = json_type_sql(&legacy, Some(path)).unwrap();
            assert_eq!(
                got_native, got_legacy,
                "native/legacy json_type {json} {path}"
            );
            if fixture_missing(case) {
                assert_eq!(got_native, Value::Null, "json_type {json} {path} missing");
            } else {
                let expected = Value::Text(
                    fixture_value(case, "expected")
                        .as_str()
                        .unwrap()
                        .to_string(),
                );
                assert_eq!(got_native, expected, "json_type {json} {path}");
            }
        }

        for case in fixture_array(&fixture, "valid") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let expected = fixture_value(case, "expected").as_bool().unwrap();
            assert_eq!(
                json_valid_sql(&Value::Text(json.to_string())),
                expected,
                "json_valid legacy {json:?}"
            );
            if let Ok(parsed) = jdoc_ops::from_json_text(json) {
                let blob = document_to_blob(&parsed).unwrap();
                assert_eq!(json_valid_sql(&blob), true, "json_valid native {json:?}");
            }
        }

        for case in fixture_array(&fixture, "each") {
            let json = fixture_value(case, "json").as_str().unwrap();
            let path = fixture_value(case, "path").as_str().unwrap();
            let native_rows = json_each_sql(&native(json), path).unwrap();
            let legacy_rows = json_each_sql(&Value::Text(json.to_string()), path).unwrap();
            assert_eq!(
                native_rows, legacy_rows,
                "native/legacy json_each {json} {path}"
            );
            let expected_rows = fixture_array(case, "rows");
            assert_eq!(
                native_rows.len(),
                expected_rows.len(),
                "json_each row count {json} {path}"
            );
            for (row, expected) in native_rows.iter().zip(expected_rows.iter()) {
                assert_eq!(row.key, *fixture_value(expected, "key"), "json_each key");
                assert_eq!(
                    row.value,
                    *fixture_value(expected, "value"),
                    "json_each value"
                );
                assert_eq!(
                    row.type_name,
                    fixture_value(expected, "type").as_str().unwrap(),
                    "json_each type"
                );
                match fixture_value(expected, "atom") {
                    DocValue::Null => assert_eq!(row.atom, None, "json_each atom"),
                    other => assert_eq!(row.atom.as_ref(), Some(other), "json_each atom"),
                }
                assert_eq!(
                    row.fullkey,
                    fixture_value(expected, "fullkey").as_str().unwrap(),
                    "json_each fullkey"
                );
                assert_eq!(
                    row.path,
                    fixture_value(expected, "path").as_str().unwrap(),
                    "json_each path"
                );
            }
        }

        for case in fixture_array(&fixture, "object") {
            let mut pairs = Vec::new();
            for pair in fixture_array(case, "entries") {
                let pair = pair.as_array().unwrap();
                pairs.push((pair[0].as_str().unwrap().to_string(), doc_to_sql(&pair[1])));
            }
            let got = json_object_sql(&pairs).unwrap();
            let expected = doc_to_sql(fixture_value(case, "expected"));
            assert_eq!(got, expected, "json_object");
        }
    }

    #[test]
    fn json_object_and_array_embed_native_documents() {
        let inner = native("{\"b\":2,\"a\":1}");
        let value = json_object_sql(&[
            ("doc".to_string(), inner.clone()),
            ("n".to_string(), Value::Int(3)),
        ])
        .unwrap();
        assert_eq!(
            value,
            Value::Text("{\"doc\":{\"a\":1,\"b\":2},\"n\":3}".into())
        );

        let array = json_array_sql(&[Value::Int(1), inner, Value::Text("x".into())]).unwrap();
        assert_eq!(array, Value::Text("[1,{\"a\":1,\"b\":2},\"x\"]".into()));
    }

    #[test]
    fn eval_scalar_dispatches_native_documents() {
        let blob = native("{\"a\":{\"b\":[10,20]},\"flag\":true}");
        let t = |text: &str| Value::Text(text.to_string());

        assert_eq!(
            crate::eval_scalar("json_valid", &[blob.clone()]).unwrap(),
            Value::Int(1)
        );
        assert_eq!(
            crate::eval_scalar("json_type", &[blob.clone()]).unwrap(),
            t("object")
        );
        assert_eq!(
            crate::eval_scalar("json_type", &[blob.clone(), t("$.flag")]).unwrap(),
            t("true")
        );
        assert_eq!(
            crate::eval_scalar("json_extract", &[blob.clone(), t("$.a.b[1]")]).unwrap(),
            Value::Int(20)
        );
        assert_eq!(
            crate::eval_scalar("json_extract", &[blob.clone(), t("$.missing")]).unwrap(),
            Value::Null
        );
        // Multi-path json_extract returns a JSON array text; all-missing is NULL.
        assert_eq!(
            crate::eval_scalar(
                "json_extract",
                &[blob.clone(), t("$.a.b[0]"), t("$.a.b[1]")]
            )
            .unwrap(),
            t("[10,20]")
        );
        assert_eq!(
            crate::eval_scalar("json_extract", &[blob.clone(), t("$.z"), t("$.q")]).unwrap(),
            Value::Null
        );
        // A native document argument embeds as a document in json_object/json_array.
        assert_eq!(
            crate::eval_scalar("json_object", &[t("doc"), blob.clone()]).unwrap(),
            t("{\"doc\":{\"a\":{\"b\":[10,20]},\"flag\":true}}")
        );
        assert_eq!(
            crate::eval_scalar("json_array", &[Value::Int(1), blob.clone()]).unwrap(),
            t("[1,{\"a\":{\"b\":[10,20]},\"flag\":true}]")
        );
        // Errors are the stable InvalidJson code.
        assert_eq!(
            crate::eval_scalar("json_extract", &[t("{broken"), t("$")])
                .unwrap_err()
                .code(),
            "FUNC_INVALID_JSON"
        );
    }

    #[test]
    fn json_array_length_matches_sqlite_shapes_over_native_and_legacy() {
        let legacy = |json: &str| Value::Text(json.to_string());
        let cases: &[(&str, Option<&str>, i64)] = &[
            ("[1,2,3]", None, 3),
            ("{\"a\":[4,5]}", Some("$.a"), 2),
            ("{\"a\":1}", Some("$.a"), 0),
            ("{\"a\":{\"b\":[]}}", Some("$.a.b"), 0),
            ("[1,[2,3]]", Some("$[1]"), 2),
            ("{\"a\":1}", None, 0),
            ("\"x\"", None, 0),
            ("123", None, 0),
            ("null", None, 0),
        ];
        for (json, path, expected) in cases {
            let got_legacy = json_array_length_sql(&legacy(json), *path).unwrap();
            let got_native = json_array_length_sql(&native(json), *path).unwrap();
            assert_eq!(got_legacy, Value::Int(*expected), "legacy {json} {path:?}");
            assert_eq!(got_native, Value::Int(*expected), "native {json} {path:?}");
        }

        assert_eq!(
            json_array_length_sql(&legacy("{\"a\":1}"), Some("$.missing")).unwrap(),
            Value::Null
        );
        assert!(matches!(
            json_array_length_sql(&legacy("{broken"), None),
            Err(FuncError::InvalidJson(_))
        ));

        let text = |s: &str| Value::Text(s.to_string());
        assert_eq!(
            crate::eval_scalar("json_array_length", &[Value::Null]).unwrap(),
            Value::Null
        );
        assert_eq!(
            crate::eval_scalar("json_array_length", &[text("[]"), Value::Null]).unwrap(),
            Value::Null
        );
        assert_eq!(
            crate::eval_scalar(
                "json_array_length",
                &[text("{\"a\":[4,5]}"), text("$.a")]
            )
            .unwrap(),
            Value::Int(2)
        );
        assert_eq!(
            crate::eval_scalar(
                "json_array_length",
                &[text("[1,[2,3]]"), text("$[1]")]
            )
            .unwrap(),
            Value::Int(2)
        );
    }

    #[test]
    fn json_mutation_functions_match_sqlite_shapes_over_native_and_legacy() {
        let t = |s: &str| Value::Text(s.to_string());
        let run = |name: &str, args: &[Value]| crate::eval_scalar(name, args).unwrap();

        // json_insert: only a missing path is written; a present path is kept.
        assert_eq!(
            run("json_insert", &[t("{\"a\":1}"), t("$.a"), Value::Int(9)]),
            t("{\"a\":1}")
        );
        assert_eq!(
            run("json_insert", &[t("{\"a\":1}"), t("$.b"), Value::Int(2)]),
            t("{\"a\":1,\"b\":2}")
        );
        assert_eq!(
            run("json_insert", &[t("{}"), t("$.a.b"), Value::Int(2)]),
            t("{\"a\":{\"b\":2}}")
        );
        assert_eq!(
            run("json_insert", &[t("{\"a\":1}"), t("$.a.b"), Value::Int(2)]),
            t("{\"a\":1}")
        );
        assert_eq!(
            run("json_insert", &[t("[1,2]"), t("$[2]"), Value::Int(9)]),
            t("[1,2,9]")
        );
        assert_eq!(
            run("json_insert", &[t("[1,2]"), t("$[5]"), Value::Int(9)]),
            t("[1,2]")
        );
        assert_eq!(
            run(
                "json_insert",
                &[t("{}"), t("$.a"), Value::Int(1), t("$.a"), Value::Int(2)]
            ),
            t("{\"a\":1}")
        );

        // json_replace: only an existing path is written.
        assert_eq!(
            run("json_replace", &[t("{\"a\":1}"), t("$.a"), Value::Int(9)]),
            t("{\"a\":9}")
        );
        assert_eq!(
            run("json_replace", &[t("{\"a\":1}"), t("$.b"), Value::Int(9)]),
            t("{\"a\":1}")
        );
        assert_eq!(
            run("json_replace", &[t("{}"), t("$.a.b"), Value::Int(1)]),
            t("{}")
        );
        assert_eq!(
            run("json_replace", &[t("{\"a\":1}"), t("$"), Value::Int(5)]),
            t("5")
        );

        // json_set: replace or create, and chained paths apply left to right.
        assert_eq!(
            run(
                "json_set",
                &[t("{\"a\":1}"), t("$.a"), Value::Int(9), t("$.b"), Value::Int(2)]
            ),
            t("{\"a\":9,\"b\":2}")
        );
        assert_eq!(
            run("json_set", &[t("{}"), t("$.a[0].b"), Value::Int(1)]),
            t("{\"a\":[{\"b\":1}]}")
        );
        assert_eq!(
            run("json_set", &[t("{\"a\":1}"), t("$.a"), Value::Null]),
            t("{\"a\":null}")
        );
        assert_eq!(
            run("json_set", &[t("{\"a\":1}"), t("$"), Value::Int(5)]),
            t("5")
        );
        assert_eq!(
            run("json_set", &[Value::Null, t("$.a"), Value::Int(1)]),
            Value::Null
        );

        // json_remove: left to right, missing paths are no-ops, root/NULL -> NULL.
        assert_eq!(
            run("json_remove", &[t("{\"a\":1,\"b\":2}"), t("$.a")]),
            t("{\"b\":2}")
        );
        assert_eq!(
            run("json_remove", &[t("[1,2,3]"), t("$[1]")]),
            t("[1,3]")
        );
        assert_eq!(
            run(
                "json_remove",
                &[t("[1,2,3,4]"), t("$[1]"), t("$[1]")]
            ),
            t("[1,4]")
        );
        assert_eq!(
            run("json_remove", &[t("{\"a\":1}"), t("$.missing")]),
            t("{\"a\":1}")
        );
        assert_eq!(
            run("json_remove", &[t("{\"a\":1}"), t("$")]),
            Value::Null
        );
        assert_eq!(
            run("json_remove", &[t("{\"a\":1}"), Value::Null]),
            Value::Null
        );

        // json_patch: RFC 7396 merge patch.
        assert_eq!(
            run(
                "json_patch",
                &[t("{\"a\":1,\"b\":{\"c\":2}}"), t("{\"a\":2,\"b\":{\"d\":3}}")]
            ),
            t("{\"a\":2,\"b\":{\"c\":2,\"d\":3}}")
        );
        assert_eq!(
            run("json_patch", &[t("{\"a\":1,\"b\":2}"), t("{\"b\":null}")]),
            t("{\"a\":1}")
        );
        assert_eq!(
            run("json_patch", &[t("{\"a\":[1,2]}"), t("{\"a\":[3]}")]),
            t("{\"a\":[3]}")
        );
        assert_eq!(
            run("json_patch", &[t("1"), t("{\"a\":2}")]),
            t("{\"a\":2}")
        );
        assert_eq!(
            run("json_patch", &[Value::Null, t("{\"a\":1}")]),
            Value::Null
        );
        assert_eq!(
            run("json_patch", &[t("{\"a\":1}"), Value::Null]),
            Value::Null
        );

        // Native JDoc DOCUMENT inputs produce the same JSON text results.
        assert_eq!(
            run("json_set", &[native("{\"a\":1}"), t("$.b"), Value::Int(2)]),
            t("{\"a\":1,\"b\":2}")
        );
        assert_eq!(
            run("json_insert", &[native("[1,2]"), t("$[2]"), Value::Int(9)]),
            t("[1,2,9]")
        );
        assert_eq!(
            run("json_replace", &[native("{\"a\":1}"), t("$.a"), Value::Int(9)]),
            t("{\"a\":9}")
        );
        assert_eq!(
            run("json_remove", &[native("{\"a\":1,\"b\":2}"), t("$.a")]),
            t("{\"b\":2}")
        );
        assert_eq!(
            run(
                "json_patch",
                &[native("{\"a\":1}"), t("{\"b\":2}")]
            ),
            t("{\"a\":1,\"b\":2}")
        );

        // Arity and malformed JSON pin the stable error codes.
        assert_eq!(
            crate::eval_scalar("json_set", &[t("{}"), t("$.a")])
                .unwrap_err()
                .code(),
            "FUNC_WRONG_ARITY"
        );
        assert_eq!(
            run("json_set", &[t("{\"a\":1}")]),
            t("{\"a\":1}")
        );
        assert_eq!(
            crate::eval_scalar("json_set", &[t("{broken"), t("$.a"), Value::Int(1)])
                .unwrap_err()
                .code(),
            "FUNC_INVALID_JSON"
        );
    }
}
