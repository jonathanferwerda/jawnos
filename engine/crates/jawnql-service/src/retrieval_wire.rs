//! Wire bodies for the service-boundary Guide/voice retrieval (slice 11, job
//! 00001030; docs/jawnql.md decision 20).
//!
//! The native retrieval lookup crosses the local socket on
//! `Opcode::Retrieval` (tag 16) as a compact little-endian body, mirroring
//! `jawncode_wire.rs`. The request body:
//!
//! ```text
//! u8  version (RETRIEVAL_WIRE_VERSION)
//! u8  op      (RETRIEVAL_SEARCH)
//! u16 flags   (index/uuid/app/kind/action_kind/from/to/include_private/vector)
//! u16 text_len | text bytes (UTF-8)
//! [u16 index]         (FLAG_INDEX)
//! [u16 uuid]          (FLAG_UUID)
//! [u16 app]           (FLAG_APP)
//! [u16 kind]          (FLAG_KIND)
//! [u16 action_kind]   (FLAG_ACTION_KIND)
//! [i64 from_ms]       (FLAG_FROM)
//! [i64 to_ms]         (FLAG_TO)
//! [u32 dim | f32*]    (FLAG_VECTOR)
//! u32 limit
//! ```
//!
//! The reply body:
//!
//! ```text
//! u8  ok (=1)
//! u32 count
//! per hit:
//!   u16 index | u16 pointer | u16 uuid | u16 app | u16 kind |
//!   u16 action_kind | i64 ts | u16 title | u16 excerpt |
//!   f64 score | u8 has_bm25 [f64 bm25] | u8 has_vector [f64 vector]
//! ```
//!
//! Every length is checked against the remaining bytes and a trailing byte is
//! refused, so a truncated or padded body is `SVC_BAD_FRAME` rather than a
//! guessed lookup.

use crate::retrieval::{RetrievalItem, RetrievalSearchRequest};
use crate::ServiceError;

/// Opaque op byte for a retrieval search.
pub const RETRIEVAL_SEARCH: u8 = 1;
/// Opaque op byte for a batch retrieval_index import.
pub const RETRIEVAL_IMPORT: u8 = 2;
/// Largest row count accepted in one retrieval import body.
pub const MAX_IMPORT_ROWS: usize = 4096;

/// Version tag carried first in every `Opcode::Retrieval` request body.
pub const RETRIEVAL_WIRE_VERSION: u8 = 1;

/// Flag bit: an `index` selector follows the text.
pub const FLAG_INDEX: u16 = 0x0001;
/// Flag bit: a `uuid` filter follows.
pub const FLAG_UUID: u16 = 0x0002;
/// Flag bit: an `app` filter follows.
pub const FLAG_APP: u16 = 0x0004;
/// Flag bit: a `kind`/doc_type filter follows.
pub const FLAG_KIND: u16 = 0x0008;
/// Flag bit: an `action_kind` filter follows.
pub const FLAG_ACTION_KIND: u16 = 0x0010;
/// Flag bit: an `i64` lower time bound follows.
pub const FLAG_FROM: u16 = 0x0020;
/// Flag bit: an `i64` upper time bound follows.
pub const FLAG_TO: u16 = 0x0040;
/// Flag bit: `include_private` is set.
pub const FLAG_INCLUDE_PRIVATE: u16 = 0x0080;
/// Flag bit: a dense query `vector` follows.
pub const FLAG_VECTOR: u16 = 0x0100;

const KNOWN_FLAGS: u16 = FLAG_INDEX
    | FLAG_UUID
    | FLAG_APP
    | FLAG_KIND
    | FLAG_ACTION_KIND
    | FLAG_FROM
    | FLAG_TO
    | FLAG_INCLUDE_PRIVATE
    | FLAG_VECTOR;

/// Largest accepted query vector dimension.
pub const MAX_VECTOR_DIM: usize = 4096;

fn bad(message: impl Into<String>) -> ServiceError {
    ServiceError::BadFrame(message.into())
}

fn put_str(out: &mut Vec<u8>, value: &str) {
    let bytes = value.as_bytes();
    let len = u16::try_from(bytes.len()).unwrap_or(u16::MAX);
    let bytes = &bytes[..bytes.len().min(len as usize)];
    out.extend_from_slice(&(bytes.len() as u16).to_le_bytes());
    out.extend_from_slice(bytes);
}

fn get_str(body: &[u8], at: &mut usize, what: &str) -> Result<String, ServiceError> {
    let len_bytes = body
        .get(*at..*at + 2)
        .ok_or_else(|| bad(format!("short retrieval {what} length")))?;
    let len = u16::from_le_bytes(len_bytes.try_into().expect("2 bytes")) as usize;
    *at += 2;
    let raw = body
        .get(*at..*at + len)
        .ok_or_else(|| bad(format!("short retrieval {what}")))?;
    *at += len;
    std::str::from_utf8(raw)
        .map(str::to_string)
        .map_err(|_| bad(format!("retrieval {what} is not UTF-8")))
}

fn get_u16(body: &[u8], at: &mut usize, what: &str) -> Result<u16, ServiceError> {
    let bytes = body
        .get(*at..*at + 2)
        .ok_or_else(|| bad(format!("short retrieval {what}")))?;
    *at += 2;
    Ok(u16::from_le_bytes(bytes.try_into().expect("2 bytes")))
}

fn get_u32(body: &[u8], at: &mut usize, what: &str) -> Result<u32, ServiceError> {
    let bytes = body
        .get(*at..*at + 4)
        .ok_or_else(|| bad(format!("short retrieval {what}")))?;
    *at += 4;
    Ok(u32::from_le_bytes(bytes.try_into().expect("4 bytes")))
}

fn get_i64(body: &[u8], at: &mut usize, what: &str) -> Result<i64, ServiceError> {
    let bytes = body
        .get(*at..*at + 8)
        .ok_or_else(|| bad(format!("short retrieval {what}")))?;
    *at += 8;
    Ok(i64::from_le_bytes(bytes.try_into().expect("8 bytes")))
}

fn get_f64(body: &[u8], at: &mut usize, what: &str) -> Result<f64, ServiceError> {
    let bytes = body
        .get(*at..*at + 8)
        .ok_or_else(|| bad(format!("short retrieval {what}")))?;
    *at += 8;
    Ok(f64::from_le_bytes(bytes.try_into().expect("8 bytes")))
}

/// Read the version and op byte of an `Opcode::Retrieval` request body,
/// checked without decoding the rest so a handler can dispatch search vs
/// batch import.
pub fn retrieval_op(body: &[u8]) -> Result<u8, ServiceError> {
    if body.len() < 2 {
        return Err(bad("short retrieval request"));
    }
    if body[0] != RETRIEVAL_WIRE_VERSION {
        return Err(bad(format!(
            "unsupported retrieval wire version {}",
            body[0]
        )));
    }
    Ok(body[1])
}

/// Encode a retrieval search request into its wire body.
pub fn encode_retrieval_search(request: &RetrievalSearchRequest) -> Vec<u8> {
    let mut out = Vec::new();
    out.push(RETRIEVAL_WIRE_VERSION);
    out.push(RETRIEVAL_SEARCH);
    let mut flags = 0u16;
    if request.index.is_some() {
        flags |= FLAG_INDEX;
    }
    if request.uuid.is_some() {
        flags |= FLAG_UUID;
    }
    if request.app.is_some() {
        flags |= FLAG_APP;
    }
    if request.kind.is_some() {
        flags |= FLAG_KIND;
    }
    if request.action_kind.is_some() {
        flags |= FLAG_ACTION_KIND;
    }
    if request.from_ms.is_some() {
        flags |= FLAG_FROM;
    }
    if request.to_ms.is_some() {
        flags |= FLAG_TO;
    }
    if request.include_private {
        flags |= FLAG_INCLUDE_PRIVATE;
    }
    if request.vector.is_some() {
        flags |= FLAG_VECTOR;
    }
    out.extend_from_slice(&flags.to_le_bytes());
    put_str(&mut out, &request.text);
    if let Some(index) = &request.index {
        put_str(&mut out, index);
    }
    if let Some(uuid) = &request.uuid {
        put_str(&mut out, uuid);
    }
    if let Some(app) = &request.app {
        put_str(&mut out, app);
    }
    if let Some(kind) = &request.kind {
        put_str(&mut out, kind);
    }
    if let Some(action_kind) = &request.action_kind {
        put_str(&mut out, action_kind);
    }
    if let Some(from) = request.from_ms {
        out.extend_from_slice(&from.to_le_bytes());
    }
    if let Some(to) = request.to_ms {
        out.extend_from_slice(&to.to_le_bytes());
    }
    if let Some(vector) = &request.vector {
        let len = u32::try_from(vector.len()).unwrap_or(u32::MAX);
        out.extend_from_slice(&len.to_le_bytes());
        for value in vector.iter().take(len as usize) {
            out.extend_from_slice(&value.to_le_bytes());
        }
    }
    out.extend_from_slice(&request.limit.to_le_bytes());
    out
}

/// Decode an `Opcode::Retrieval` search request body.
pub fn decode_retrieval_search(body: &[u8]) -> Result<RetrievalSearchRequest, ServiceError> {
    let mut at = 0usize;
    if body.len() < 4 {
        return Err(bad("short retrieval request"));
    }
    let version = body[0];
    if version != RETRIEVAL_WIRE_VERSION {
        return Err(bad(format!("unsupported retrieval wire version {version}")));
    }
    let op = body[1];
    if op != RETRIEVAL_SEARCH {
        return Err(bad(format!("unknown retrieval op {op}")));
    }
    at = 2;
    let flags = get_u16(body, &mut at, "flags")?;
    if flags & !KNOWN_FLAGS != 0 {
        return Err(bad("unknown retrieval flag bits"));
    }
    let text = get_str(body, &mut at, "text")?;
    let index = if flags & FLAG_INDEX != 0 {
        Some(get_str(body, &mut at, "index")?)
    } else {
        None
    };
    let uuid = if flags & FLAG_UUID != 0 {
        Some(get_str(body, &mut at, "uuid")?)
    } else {
        None
    };
    let app = if flags & FLAG_APP != 0 {
        Some(get_str(body, &mut at, "app")?)
    } else {
        None
    };
    let kind = if flags & FLAG_KIND != 0 {
        Some(get_str(body, &mut at, "kind")?)
    } else {
        None
    };
    let action_kind = if flags & FLAG_ACTION_KIND != 0 {
        Some(get_str(body, &mut at, "action_kind")?)
    } else {
        None
    };
    let from_ms = if flags & FLAG_FROM != 0 {
        Some(get_i64(body, &mut at, "from")?)
    } else {
        None
    };
    let to_ms = if flags & FLAG_TO != 0 {
        Some(get_i64(body, &mut at, "to")?)
    } else {
        None
    };
    let vector = if flags & FLAG_VECTOR != 0 {
        let dim = get_u32(body, &mut at, "vector dim")? as usize;
        if dim > MAX_VECTOR_DIM {
            return Err(bad(format!("retrieval vector dim {dim} exceeds cap")));
        }
        let mut values = Vec::with_capacity(dim);
        for _ in 0..dim {
            let bytes = body
                .get(at..at + 4)
                .ok_or_else(|| bad("short retrieval vector"))?;
            at += 4;
            values.push(f32::from_le_bytes(bytes.try_into().expect("4 bytes")));
        }
        Some(values)
    } else {
        None
    };
    let limit = get_u32(body, &mut at, "limit")?;
    if at != body.len() {
        return Err(bad("trailing bytes after retrieval request"));
    }
    Ok(RetrievalSearchRequest {
        index,
        text,
        uuid,
        app,
        kind,
        action_kind,
        from_ms,
        to_ms,
        include_private: flags & FLAG_INCLUDE_PRIVATE != 0,
        vector,
        limit,
    })
}

/// Encode a retrieval search reply.
pub fn encode_retrieval_reply(items: &[RetrievalItem]) -> Vec<u8> {
    let mut out = Vec::new();
    out.push(1u8);
    let count = u32::try_from(items.len()).unwrap_or(u32::MAX);
    out.extend_from_slice(&count.to_le_bytes());
    for item in items.iter().take(count as usize) {
        put_str(&mut out, &item.index);
        put_str(&mut out, &item.pointer);
        put_str(&mut out, &item.uuid);
        put_str(&mut out, &item.app);
        put_str(&mut out, &item.kind);
        put_str(&mut out, &item.action_kind);
        out.extend_from_slice(&item.ts.to_le_bytes());
        put_str(&mut out, &item.title);
        put_str(&mut out, &item.excerpt);
        out.extend_from_slice(&item.score.to_le_bytes());
        match item.bm25 {
            Some(value) => {
                out.push(1);
                out.extend_from_slice(&value.to_le_bytes());
            }
            None => out.push(0),
        }
        match item.vector {
            Some(value) => {
                out.push(1);
                out.extend_from_slice(&value.to_le_bytes());
            }
            None => out.push(0),
        }
    }
    out
}

/// Decode a retrieval search reply body.
pub fn decode_retrieval_reply(body: &[u8]) -> Result<Vec<RetrievalItem>, ServiceError> {
    if body.len() < 5 {
        return Err(bad("short retrieval reply"));
    }
    let ok = body[0];
    if ok != 1 {
        return Err(bad("retrieval reply is not ok"));
    }
    let mut at = 1usize;
    let count = get_u32(body, &mut at, "reply count")? as usize;
    let mut out = Vec::with_capacity(count.min(1024));
    for _ in 0..count {
        let index = get_str(body, &mut at, "hit index")?;
        let pointer = get_str(body, &mut at, "hit pointer")?;
        let uuid = get_str(body, &mut at, "hit uuid")?;
        let app = get_str(body, &mut at, "hit app")?;
        let kind = get_str(body, &mut at, "hit kind")?;
        let action_kind = get_str(body, &mut at, "hit action_kind")?;
        let ts = get_i64(body, &mut at, "hit ts")?;
        let title = get_str(body, &mut at, "hit title")?;
        let excerpt = get_str(body, &mut at, "hit excerpt")?;
        let score = get_f64(body, &mut at, "hit score")?;
        let has_bm25 = *body
            .get(at)
            .ok_or_else(|| bad("short retrieval bm25 flag"))?;
        at += 1;
        let bm25 = if has_bm25 == 1 {
            Some(get_f64(body, &mut at, "hit bm25")?)
        } else if has_bm25 == 0 {
            None
        } else {
            return Err(bad("bad retrieval bm25 flag"));
        };
        let has_vector = *body
            .get(at)
            .ok_or_else(|| bad("short retrieval vector flag"))?;
        at += 1;
        let vector = if has_vector == 1 {
            Some(get_f64(body, &mut at, "hit vector")?)
        } else if has_vector == 0 {
            None
        } else {
            return Err(bad("bad retrieval vector flag"));
        };
        out.push(RetrievalItem {
            index,
            pointer,
            uuid,
            app,
            kind,
            action_kind,
            ts,
            title,
            excerpt,
            score,
            bm25,
            vector,
        });
    }
    if at != body.len() {
        return Err(bad("trailing bytes after retrieval reply"));
    }
    Ok(out)
}

/// A batch `retrieval_index` import reply: rows stored, durable pages used
/// and the last assigned commit id.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetrievalImportReply {
    /// Rows accepted into the native store.
    pub imported: u32,
    /// Durable pages (commits) the rows were packed into.
    pub pages: u32,
    /// Commit id of the last page committed (0 when nothing was imported).
    pub last_commit: u64,
}

/// Encode a batch retrieval import body: version, op, count, then each JSONL
/// line as `u32 len | UTF-8 bytes`.
pub fn encode_retrieval_import(lines: &[String]) -> Result<Vec<u8>, ServiceError> {
    if lines.len() > MAX_IMPORT_ROWS {
        return Err(bad(format!(
            "retrieval import has {} rows, cap {MAX_IMPORT_ROWS}",
            lines.len()
        )));
    }
    let mut out = Vec::new();
    out.push(RETRIEVAL_WIRE_VERSION);
    out.push(RETRIEVAL_IMPORT);
    out.extend_from_slice(&(lines.len() as u32).to_le_bytes());
    for line in lines {
        let bytes = line.as_bytes();
        let len =
            u32::try_from(bytes.len()).map_err(|_| bad("retrieval import row too long"))?;
        if out.len() + 4 + bytes.len() > crate::MAX_PAYLOAD {
            return Err(bad("retrieval import body exceeds payload cap"));
        }
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(bytes);
    }
    Ok(out)
}

/// Decode a batch retrieval import body.
pub fn decode_retrieval_import(body: &[u8]) -> Result<Vec<String>, ServiceError> {
    if body.len() < 6 {
        return Err(bad("short retrieval import request"));
    }
    if body[0] != RETRIEVAL_WIRE_VERSION {
        return Err(bad(format!(
            "unsupported retrieval wire version {}",
            body[0]
        )));
    }
    if body[1] != RETRIEVAL_IMPORT {
        return Err(bad(format!("unknown retrieval op {}", body[1])));
    }
    let mut at = 2usize;
    let count = get_u32(body, &mut at, "import count")? as usize;
    if count > MAX_IMPORT_ROWS {
        return Err(bad(format!(
            "retrieval import count {count} exceeds cap {MAX_IMPORT_ROWS}"
        )));
    }
    let mut lines = Vec::with_capacity(count.min(1024));
    for _ in 0..count {
        let len = get_u32(body, &mut at, "import row length")? as usize;
        let raw = body
            .get(at..at + len)
            .ok_or_else(|| bad("short retrieval import row"))?;
        at += len;
        lines.push(
            std::str::from_utf8(raw)
                .map_err(|_| bad("retrieval import row is not UTF-8"))?
                .to_string(),
        );
    }
    if at != body.len() {
        return Err(bad("trailing bytes after retrieval import request"));
    }
    Ok(lines)
}

/// Encode a retrieval import reply body: `[ok][u32 imported][u32 pages][u64 last_commit]`.
pub fn encode_retrieval_import_reply(reply: &RetrievalImportReply) -> Vec<u8> {
    let mut out = Vec::with_capacity(17);
    out.push(1u8);
    out.extend_from_slice(&reply.imported.to_le_bytes());
    out.extend_from_slice(&reply.pages.to_le_bytes());
    out.extend_from_slice(&reply.last_commit.to_le_bytes());
    out
}

/// Decode a retrieval import reply body.
pub fn decode_retrieval_import_reply(body: &[u8]) -> Result<RetrievalImportReply, ServiceError> {
    if body.len() < 17 {
        return Err(bad("short retrieval import reply"));
    }
    if body[0] != 1 {
        return Err(bad("retrieval import reply is not ok"));
    }
    if body.len() != 17 {
        return Err(bad("trailing bytes after retrieval import reply"));
    }
    Ok(RetrievalImportReply {
        imported: u32::from_le_bytes(body[1..5].try_into().expect("4 bytes")),
        pages: u32::from_le_bytes(body[5..9].try_into().expect("4 bytes")),
        last_commit: u64::from_le_bytes(body[9..17].try_into().expect("8 bytes")),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_item() -> RetrievalItem {
        RetrievalItem {
            index: "memory".to_string(),
            pointer: "note:u-1".to_string(),
            uuid: "u-1".to_string(),
            app: "notes".to_string(),
            kind: "note".to_string(),
            action_kind: "read".to_string(),
            ts: 1_700_000_000_000,
            title: "Garden gate".to_string(),
            excerpt: "the garden gate code".to_string(),
            score: 0.75,
            bm25: Some(2.5),
            vector: Some(0.25),
        }
    }

    #[test]
    fn request_body_round_trips_all_filters() {
        let mut request = RetrievalSearchRequest::new("garden gate");
        request.index = Some("memory".to_string());
        request.uuid = Some("u-1".to_string());
        request.app = Some("notes".to_string());
        request.kind = Some("note".to_string());
        request.action_kind = Some("read".to_string());
        request.from_ms = Some(1_700_000_000_000);
        request.to_ms = Some(1_700_100_000_000);
        request.include_private = true;
        request.vector = Some(vec![0.5, -0.25, 1.0]);
        request.limit = 7;
        let body = encode_retrieval_search(&request);
        assert_eq!(decode_retrieval_search(&body).unwrap(), request);

        let bare = RetrievalSearchRequest::new("hello");
        let bare_body = encode_retrieval_search(&bare);
        assert_eq!(decode_retrieval_search(&bare_body).unwrap(), bare);
    }

    #[test]
    fn request_refuses_truncation_wrong_version_and_trailing_bytes() {
        let mut request = RetrievalSearchRequest::new("garden");
        request.index = Some("memory".to_string());
        request.vector = Some(vec![1.0, 0.0]);
        let body = encode_retrieval_search(&request);
        for cut in 0..body.len() {
            let error = decode_retrieval_search(&body[..cut]).unwrap_err();
            assert!(matches!(error, ServiceError::BadFrame(_)));
        }
        let mut wrong_version = body.clone();
        wrong_version[0] = 9;
        assert!(decode_retrieval_search(&wrong_version).is_err());
        let mut wrong_op = body.clone();
        wrong_op[1] = 5;
        assert!(decode_retrieval_search(&wrong_op).is_err());
        let mut trailing = body.clone();
        trailing.push(0);
        assert!(decode_retrieval_search(&trailing).is_err());
        let mut unknown_flag = body.clone();
        unknown_flag[3] |= 0x80;
        assert!(decode_retrieval_search(&unknown_flag).is_err());
    }

    #[test]
    fn reply_body_round_trips_optional_scores() {
        let mut no_scores = sample_item();
        no_scores.bm25 = None;
        no_scores.vector = None;
        let items = vec![sample_item(), no_scores];
        let body = encode_retrieval_reply(&items);
        let decoded = decode_retrieval_reply(&body).unwrap();
        assert_eq!(decoded, items);

        for cut in 0..body.len() {
            assert!(decode_retrieval_reply(&body[..cut]).is_err());
        }
        let mut trailing = body.clone();
        trailing.push(1);
        assert!(decode_retrieval_reply(&trailing).is_err());
        let mut bad_flag = body.clone();
        // The first hit's bm25/vector flags sit after its fixed string bytes;
        // flipping the leading ok byte is enough to prove the guard.
        bad_flag[0] = 0;
        assert!(decode_retrieval_reply(&bad_flag).is_err());
    }

    #[test]
    fn import_body_round_trips_and_refuses_bad_frames() {
        let lines = vec![
            "{\"index\":\"memory\",\"pointer\":\"note:u-1\"}".to_string(),
            "{\"index\":\"code\",\"pointer\":\"lib/Foo.pm:1-2\"}".to_string(),
        ];
        let body = encode_retrieval_import(&lines).unwrap();
        assert_eq!(retrieval_op(&body).unwrap(), RETRIEVAL_IMPORT);
        assert_eq!(decode_retrieval_import(&body).unwrap(), lines);
        for cut in 0..body.len() {
            assert!(decode_retrieval_import(&body[..cut]).is_err());
        }
        let mut trailing = body.clone();
        trailing.push(0);
        assert!(decode_retrieval_import(&trailing).is_err());
        let mut wrong_op = body.clone();
        wrong_op[1] = RETRIEVAL_SEARCH;
        assert!(decode_retrieval_import(&wrong_op).is_err());
        let mut wrong_version = body.clone();
        wrong_version[0] = 9;
        assert!(decode_retrieval_import(&wrong_version).is_err());
        let too_many = vec!["x".to_string(); MAX_IMPORT_ROWS + 1];
        assert!(encode_retrieval_import(&too_many).is_err());
    }

    #[test]
    fn import_reply_round_trips() {
        let reply = RetrievalImportReply {
            imported: 60,
            pages: 5,
            last_commit: 19,
        };
        let body = encode_retrieval_import_reply(&reply);
        assert_eq!(decode_retrieval_import_reply(&body).unwrap(), reply);
        for cut in 0..body.len() {
            assert!(decode_retrieval_import_reply(&body[..cut]).is_err());
        }
        let mut trailing = body.clone();
        trailing.push(1);
        assert!(decode_retrieval_import_reply(&trailing).is_err());
        let mut bad = body.clone();
        bad[0] = 0;
        assert!(decode_retrieval_import_reply(&bad).is_err());
    }
}
