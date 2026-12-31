//! Wire bodies for the service-boundary jawncode lookup (slice 13, job
//! 00000723; docs/jawnql.md decision 24).
//!
//! The Guide/voice one-call "best capability plus compiled plan" lookup
//! crosses the local socket on the `Opcode::Jawncode` frame (tag 15) as a
//! compact little-endian body, so a client does not compile or search in
//! Perl. The request body:
//!
//! ```text
//! u8  version (JAWNCODE_WIRE_VERSION)
//! u8  op      (JAWNCODE_LOOKUP)
//! u16 query_len | query bytes (UTF-8)
//! u8  flags   (bit 0 surface, bit 1 app, bit 2 vector)
//! [u16 surface_len | surface]
//! [u16 app_len | app]
//! [u32 dim | dim f32 LE]
//! u32 limit
//! ```
//!
//! The reply body:
//!
//! ```text
//! u8 found (0 = no capability scored; nothing follows)
//! u16 name_len | name
//! i64 score
//! u16 canonical_len | canonical plan IR (CapabilityDef::to_canonical)
//! u16 ir_len | ir (the row's compiled IR)
//! ```
//!
//! Every length is checked against the remaining bytes and a trailing byte is
//! refused, so a truncated or padded body is `SVC_BAD_FRAME` rather than a
//! guessed lookup. The codec is additive: the service core, the transport
//! client and both embedded handlers share it, and no storage or query crate
//! is touched.

use jawnql_jawncode::RegistryHit;

use crate::{ServiceError, TOKEN_LEN};

/// Opaque op byte for the one-call Guide/voice capability lookup.
pub const JAWNCODE_LOOKUP: u8 = 1;

/// Version tag carried first in every `Opcode::Jawncode` request body.
pub const JAWNCODE_WIRE_VERSION: u8 = 1;

/// Flag bit: a `surface` filter follows the flags byte.
pub const FLAG_SURFACE: u8 = 0b0001;
/// Flag bit: an `app` filter follows the surface filter.
pub const FLAG_APP: u8 = 0b0010;
/// Flag bit: a dense query `vector` follows the filters.
pub const FLAG_VECTOR: u8 = 0b0100;

/// The decoded `Opcode::Jawncode` one-call lookup request.
#[derive(Debug, Clone, PartialEq)]
pub struct JawncodeLookupRequest {
    /// The natural-language query (folded to quoted OR terms by the index).
    pub query: String,
    /// Optional surface filter (`voice`, `guide`, ...).
    pub surface: Option<String>,
    /// Optional owning-app filter.
    pub app: Option<String>,
    /// Optional dense query vector for the hybrid ranking.
    pub vector: Option<Vec<f32>>,
    /// Ranked-hit limit (at least 1).
    pub limit: u32,
}

impl JawncodeLookupRequest {
    /// A lookup for `query` with no filters and limit 1.
    pub fn new(query: impl Into<String>) -> Self {
        JawncodeLookupRequest {
            query: query.into(),
            surface: None,
            app: None,
            vector: None,
            limit: 1,
        }
    }
}

/// The decoded lookup reply: the best capability, its score and its plan.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JawncodeLookupReply {
    /// The winning capability name (the `jawncode_index` primary key).
    pub name: String,
    /// Integer retrieval score (0 for an empty query).
    pub score: i64,
    /// The compiled plan's canonical IR (`CapabilityDef::to_canonical`).
    pub canonical: String,
    /// The row's stored compiled IR (`jawncode_index.ir`).
    pub ir: String,
}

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
        .ok_or_else(|| bad(format!("short jawncode {what} length")))?;
    let len = u16::from_le_bytes(len_bytes.try_into().expect("2 bytes")) as usize;
    *at += 2;
    let raw = body
        .get(*at..*at + len)
        .ok_or_else(|| bad(format!("short jawncode {what}")))?;
    *at += len;
    std::str::from_utf8(raw)
        .map(str::to_string)
        .map_err(|_| bad(format!("jawncode {what} is not UTF-8")))
}

/// Encode a one-call lookup request into its wire body.
pub fn encode_jawncode_lookup(request: &JawncodeLookupRequest) -> Vec<u8> {
    let mut out = Vec::new();
    out.push(JAWNCODE_WIRE_VERSION);
    out.push(JAWNCODE_LOOKUP);
    put_str(&mut out, &request.query);
    let mut flags = 0u8;
    if request.surface.is_some() {
        flags |= FLAG_SURFACE;
    }
    if request.app.is_some() {
        flags |= FLAG_APP;
    }
    if request.vector.is_some() {
        flags |= FLAG_VECTOR;
    }
    out.push(flags);
    if let Some(surface) = &request.surface {
        put_str(&mut out, surface);
    }
    if let Some(app) = &request.app {
        put_str(&mut out, app);
    }
    if let Some(vector) = &request.vector {
        out.extend_from_slice(&(vector.len() as u32).to_le_bytes());
        for value in vector {
            out.extend_from_slice(&value.to_le_bytes());
        }
    }
    out.extend_from_slice(&request.limit.to_le_bytes());
    out
}

/// Decode a one-call lookup request body; truncated, unknown-version,
/// unknown-op or trailing-garbage bodies are refused (`SVC_BAD_FRAME`).
pub fn decode_jawncode_lookup(body: &[u8]) -> Result<JawncodeLookupRequest, ServiceError> {
    let version = body.first().copied().ok_or_else(|| bad("empty jawncode body"))?;
    if version != JAWNCODE_WIRE_VERSION {
        return Err(ServiceError::Unsupported(format!(
            "jawncode body version {version} is not supported"
        )));
    }
    let op = body.get(1).copied().ok_or_else(|| bad("short jawncode body"))?;
    if op != JAWNCODE_LOOKUP {
        return Err(bad(format!("unknown jawncode op {op}")));
    }
    let mut at = 2usize;
    let query = get_str(body, &mut at, "query")?;
    let flags = body.get(at).copied().ok_or_else(|| bad("short jawncode flags"))?;
    at += 1;
    if flags & !(FLAG_SURFACE | FLAG_APP | FLAG_VECTOR) != 0 {
        return Err(bad(format!("unknown jawncode flags {flags}")));
    }
    let surface = if flags & FLAG_SURFACE != 0 {
        Some(get_str(body, &mut at, "surface")?)
    } else {
        None
    };
    let app = if flags & FLAG_APP != 0 {
        Some(get_str(body, &mut at, "app")?)
    } else {
        None
    };
    let vector = if flags & FLAG_VECTOR != 0 {
        let dim_bytes = body
            .get(at..at + 4)
            .ok_or_else(|| bad("short jawncode vector dimension"))?;
        at += 4;
        let dim = u32::from_le_bytes(dim_bytes.try_into().expect("4 bytes")) as usize;
        let bytes = dim
            .checked_mul(4)
            .and_then(|n| body.get(at..at + n))
            .ok_or_else(|| bad("short jawncode vector"))?;
        at += dim * 4;
        let mut values = Vec::with_capacity(dim);
        for chunk in bytes.chunks_exact(4) {
            values.push(f32::from_le_bytes(chunk.try_into().expect("4 bytes")));
        }
        Some(values)
    } else {
        None
    };
    let limit_bytes = body
        .get(at..at + 4)
        .ok_or_else(|| bad("short jawncode limit"))?;
    at += 4;
    if at != body.len() {
        return Err(bad("jawncode body has trailing bytes"));
    }
    Ok(JawncodeLookupRequest {
        query,
        surface,
        app,
        vector,
        limit: u32::from_le_bytes(limit_bytes.try_into().expect("4 bytes")),
    })
}

/// Encode the lookup reply for an optional winning hit.
pub fn encode_jawncode_reply(hit: Option<&RegistryHit>) -> Vec<u8> {
    let Some(hit) = hit else {
        return vec![0];
    };
    let mut out = Vec::new();
    out.push(1);
    put_str(&mut out, &hit.row.name);
    out.extend_from_slice(&hit.score.to_le_bytes());
    put_str(&mut out, &hit.plan.to_canonical());
    put_str(&mut out, &hit.row.ir);
    out
}

/// Decode a lookup reply body; a truncated or trailing-garbage body is
/// refused (`SVC_BAD_FRAME`).
pub fn decode_jawncode_reply(body: &[u8]) -> Result<Option<JawncodeLookupReply>, ServiceError> {
    let found = body.first().copied().ok_or_else(|| bad("empty jawncode reply"))?;
    match found {
        0 => {
            if body.len() != 1 {
                return Err(bad("jawncode empty reply has trailing bytes"));
            }
            Ok(None)
        }
        1 => {
            let mut at = 1usize;
            let name = get_str(body, &mut at, "reply name")?;
            let score_bytes = body
                .get(at..at + 8)
                .ok_or_else(|| bad("short jawncode reply score"))?;
            at += 8;
            let score = i64::from_le_bytes(score_bytes.try_into().expect("8 bytes"));
            let canonical = get_str(body, &mut at, "reply canonical")?;
            let ir = get_str(body, &mut at, "reply ir")?;
            if at != body.len() {
                return Err(bad("jawncode reply has trailing bytes"));
            }
            Ok(Some(JawncodeLookupReply {
                name,
                score,
                canonical,
                ir,
            }))
        }
        other => Err(bad(format!("unknown jawncode reply flag {other}"))),
    }
}

/// The transport client's session token length is `TOKEN_LEN`; re-exported
/// here so a caller encoding a request does not import the core.
pub const WIRE_TOKEN_LEN: usize = TOKEN_LEN;

#[cfg(test)]
mod tests {
    use super::*;
    use jawnql_jawncode::CapabilityRegistry;

    const SOURCE: &str = r#"
(define-capability (mailbox_count_threads)
  (words "count threads in a folder")
  (desc "count threads in a folder")
  (effect :read)
  (group :comms)
  (route "/manager/mailbox/count")
  (method "get")
  (surfaces :voice :guide)
  (returns "the count, spoken")
  (does (app "mailbox" "count_threads" (folder $folder)))
  (slots (folder string "which folder" required "which folder"))
)
"#;

    #[test]
    fn lookup_request_round_trips_with_every_optional_field() {
        let mut request = JawncodeLookupRequest::new("count threads in a folder");
        request.surface = Some("voice".into());
        request.app = Some("mailbox".into());
        request.vector = Some(vec![0.5, -0.25, 1.0]);
        request.limit = 7;
        let body = encode_jawncode_lookup(&request);
        assert_eq!(decode_jawncode_lookup(&body).unwrap(), request);

        let bare = JawncodeLookupRequest::new("notes");
        let bare_body = encode_jawncode_lookup(&bare);
        assert_eq!(decode_jawncode_lookup(&bare_body).unwrap(), bare);
    }

    #[test]
    fn malformed_lookup_bodies_are_refused() {
        let mut request = JawncodeLookupRequest::new("count threads");
        request.app = Some("mailbox".into());
        request.vector = Some(vec![1.0, 0.0]);
        let body = encode_jawncode_lookup(&request);
        for cut in 0..body.len() {
            let err = decode_jawncode_lookup(&body[..cut]).unwrap_err();
            assert_eq!(err.code(), "SVC_BAD_FRAME", "cut at {cut}");
        }
        let mut padded = body.clone();
        padded.push(0);
        assert_eq!(decode_jawncode_lookup(&padded).unwrap_err().code(), "SVC_BAD_FRAME");
        let mut wrong_version = body.clone();
        wrong_version[0] = 9;
        assert_eq!(decode_jawncode_lookup(&wrong_version).unwrap_err().code(), "SVC_UNSUPPORTED");
        let mut wrong_op = body.clone();
        wrong_op[1] = 9;
        assert_eq!(decode_jawncode_lookup(&wrong_op).unwrap_err().code(), "SVC_BAD_FRAME");
        let mut wrong_flags = encode_jawncode_lookup(&JawncodeLookupRequest::new("q"));
        wrong_flags[2 + 2 + 1] = 0b1000_0000;
        assert_eq!(decode_jawncode_lookup(&wrong_flags).unwrap_err().code(), "SVC_BAD_FRAME");
    }

    #[test]
    fn reply_round_trips_a_hit_and_an_empty_answer() {
        let registry = CapabilityRegistry::from_sources(&[SOURCE]).unwrap();
        let hit = registry
            .lookup_best("count threads in a folder", Some("voice"))
            .expect("a hit");
        let body = encode_jawncode_reply(Some(&hit));
        let reply = decode_jawncode_reply(&body).unwrap().expect("a reply");
        assert_eq!(reply.name, "mailbox_count_threads");
        assert_eq!(reply.score, hit.score);
        assert_eq!(reply.canonical, hit.plan.to_canonical());
        assert_eq!(reply.ir, hit.row.ir);

        let none = encode_jawncode_reply(None);
        assert_eq!(none, vec![0]);
        assert_eq!(decode_jawncode_reply(&none).unwrap(), None);

        // A truncated or padded reply is refused, never half-read.
        for cut in 0..body.len() {
            assert_eq!(decode_jawncode_reply(&body[..cut]).unwrap_err().code(), "SVC_BAD_FRAME");
        }
        let mut padded = body.clone();
        padded.push(0);
        assert_eq!(decode_jawncode_reply(&padded).unwrap_err().code(), "SVC_BAD_FRAME");
        assert_eq!(decode_jawncode_reply(&[0, 0]).unwrap_err().code(), "SVC_BAD_FRAME");
        assert_eq!(decode_jawncode_reply(&[7]).unwrap_err().code(), "SVC_BAD_FRAME");
    }
}
