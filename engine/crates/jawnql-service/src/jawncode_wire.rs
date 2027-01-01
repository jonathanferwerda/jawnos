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

/// Opaque op byte for the leaf-scoped one-call lookup: the same lookup plus
/// the capability names the leaf keeps recent; the reply adds withheld and
/// hub_asked.
pub const JAWNCODE_LOOKUP_LEAF: u8 = 4;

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

/// The decoded leaf-scoped lookup request: a normal lookup plus the capability
/// names the leaf keeps in its recent set.
#[derive(Debug, Clone, PartialEq)]
pub struct JawncodeLeafRequest {
    /// The underlying one-call lookup.
    pub lookup: JawncodeLookupRequest,
    /// Capability names the leaf holds recent.
    pub recent: Vec<String>,
}

impl JawncodeLeafRequest {
    /// A leaf lookup for `query` with an empty recent set.
    pub fn new(query: impl Into<String>) -> Self {
        JawncodeLeafRequest {
            lookup: JawncodeLookupRequest::new(query),
            recent: Vec::new(),
        }
    }
}

/// The decoded leaf-scoped lookup reply: the recent hit (if any), how many
/// scored candidates were withheld from the leaf, and whether the leaf should
/// ask its hub for a deep lookup.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JawncodeLeafReply {
    /// The recent winning hit, when one answered.
    pub lookup: Option<JawncodeLookupReply>,
    /// Scored candidates outside the leaf's recent set.
    pub withheld: u32,
    /// Whether the leaf should ask its hub.
    pub hub_asked: bool,
}

/// Encode a leaf lookup request: the leaf's recent names, then the normal
/// lookup body.
pub fn encode_jawncode_leaf_request(request: &JawncodeLeafRequest) -> Vec<u8> {
    let mut out = Vec::new();
    out.push(JAWNCODE_WIRE_VERSION);
    out.push(JAWNCODE_LOOKUP_LEAF);
    let count = u32::try_from(request.recent.len()).unwrap_or(u32::MAX);
    out.extend_from_slice(&count.to_le_bytes());
    for name in request.recent.iter().take(count as usize) {
        put_str(&mut out, name);
    }
    out.extend_from_slice(&encode_jawncode_lookup(&request.lookup));
    out
}

/// Decode a leaf lookup request: the recent names are read first, then the
/// embedded lookup body (which rejects trailing garbage).
pub fn decode_jawncode_leaf_request(body: &[u8]) -> Result<JawncodeLeafRequest, ServiceError> {
    let version = body.first().copied().ok_or_else(|| bad("empty jawncode body"))?;
    if version != JAWNCODE_WIRE_VERSION {
        return Err(ServiceError::Unsupported(format!(
            "jawncode body version {version} is not supported"
        )));
    }
    if body.get(1).copied() != Some(JAWNCODE_LOOKUP_LEAF) {
        return Err(bad("not a jawncode leaf lookup"));
    }
    let mut at = 2usize;
    let count_bytes = body
        .get(at..at + 4)
        .ok_or_else(|| bad("short jawncode leaf recent count"))?;
    at += 4;
    let count = u32::from_le_bytes(count_bytes.try_into().expect("4 bytes")) as usize;
    if count > 4096 {
        return Err(bad("jawncode leaf recent set is too large"));
    }
    let mut recent = Vec::with_capacity(count);
    for _ in 0..count {
        recent.push(get_str(body, &mut at, "leaf recent name")?);
    }
    let lookup = decode_jawncode_lookup(&body[at..])?;
    Ok(JawncodeLeafRequest { lookup, recent })
}

/// Encode a leaf lookup reply: found/hub flags, withheld count, then the normal
/// reply fields when found.
pub fn encode_jawncode_leaf_reply(reply: &JawncodeLeafReply) -> Vec<u8> {
    let mut out = Vec::new();
    out.push(if reply.lookup.is_some() { 1 } else { 0 });
    out.push(if reply.hub_asked { 1 } else { 0 });
    out.extend_from_slice(&reply.withheld.to_le_bytes());
    if let Some(hit) = &reply.lookup {
        put_str(&mut out, &hit.name);
        out.extend_from_slice(&hit.score.to_le_bytes());
        put_str(&mut out, &hit.canonical);
        put_str(&mut out, &hit.ir);
    }
    out
}

/// Decode a leaf lookup reply; truncated or trailing-garbage bodies are refused.
pub fn decode_jawncode_leaf_reply(body: &[u8]) -> Result<JawncodeLeafReply, ServiceError> {
    let found = body.first().copied().ok_or_else(|| bad("empty jawncode leaf reply"))?;
    if found > 1 {
        return Err(bad(format!("unknown jawncode leaf reply flag {found}")));
    }
    let hub = body.get(1).copied().ok_or_else(|| bad("short jawncode leaf reply"))?;
    if hub > 1 {
        return Err(bad(format!("bad jawncode leaf hub flag {hub}")));
    }
    let withheld_bytes = body
        .get(2..6)
        .ok_or_else(|| bad("short jawncode leaf reply withheld"))?;
    let withheld = u32::from_le_bytes(withheld_bytes.try_into().expect("4 bytes"));
    let mut at = 6usize;
    let lookup = if found == 1 {
        let name = get_str(body, &mut at, "reply name")?;
        let score_bytes = body
            .get(at..at + 8)
            .ok_or_else(|| bad("short jawncode reply score"))?;
        at += 8;
        let score = i64::from_le_bytes(score_bytes.try_into().expect("8 bytes"));
        let canonical = get_str(body, &mut at, "reply canonical")?;
        let ir = get_str(body, &mut at, "reply ir")?;
        Some(JawncodeLookupReply {
            name,
            score,
            canonical,
            ir,
        })
    } else {
        None
    };
    if at != body.len() {
        return Err(bad("jawncode leaf reply has trailing bytes"));
    }
    Ok(JawncodeLeafReply {
        lookup,
        withheld,
        hub_asked: hub == 1,
    })
}

/// Opaque op byte: execute a lowered read-capability plan over the native
/// index rows and return its projected rows.
pub const JAWNCODE_READ: u8 = 2;

/// Opaque op byte: compile and run a `(program …)` source against the
/// native index (lowered reads with fallback/optional/retry).
pub const JAWNCODE_PROGRAM: u8 = 3;

/// The decoded `Opcode::Jawncode` read-plan execution request.
#[derive(Debug, Clone, PartialEq)]
pub struct JawncodeReadRequest {
    /// Natural-language query lowered to the read-capability FTS plan.
    pub query: String,
    /// Optional surface filter.
    pub surface: Option<String>,
    /// Optional owning-app filter.
    pub app: Option<String>,
    /// Optional dense query vector for hybrid BM25/vector ranking.
    pub vector: Option<Vec<f32>>,
    /// Row limit (at least 1).
    pub limit: u32,
}

impl JawncodeReadRequest {
    /// A read-plan request for `query` with no filters and limit 5.
    pub fn new(query: impl Into<String>) -> Self {
        JawncodeReadRequest {
            query: query.into(),
            surface: None,
            app: None,
            vector: None,
            limit: 5,
        }
    }
}

/// One row of the read-plan reply (name + compiled IR).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JawncodeReadRow {
    /// Capability name.
    pub name: String,
    /// Compiled canonical IR.
    pub ir: String,
}

/// The decoded program-run request: program source text and the minimal VM
/// context the service checks `when` against.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JawncodeProgramRequest {
    /// Whole `(program …)` source text (with any capabilities it calls).
    pub source: String,
    /// Current instant (epoch ms) for `when` conditions.
    pub now_ms: Option<i64>,
    /// Current place (`home`/`away`) for `when` conditions.
    pub place: Option<String>,
    /// Capability names the Perl policy layer allows beyond reads.
    pub allowed: Vec<String>,
    /// Capability names whose confirmation the Perl layer has recorded.
    pub confirmed: Vec<String>,
}

/// One recorded call of an executed program (resolved args + effect metadata).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JawncodeProgramCall {
    /// Target capability name.
    pub capability: String,
    /// Capability effect.
    pub effect: String,
    /// Capability group.
    pub group: String,
    /// Fingerprint unlock required.
    pub fingerprint: bool,
    /// Confirmation required (and given) for this call.
    pub requires_confirmation: bool,
    /// Top-level `let` binding, when present.
    pub bind: Option<String>,
    /// Resolved arguments as (slot, value text), sorted by slot.
    pub args: Vec<(String, String)>,
}

/// One executed program's outcome.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JawncodeProgramResult {
    /// Program name.
    pub name: String,
    /// Last value rendered as text.
    pub value: String,
    /// Program effect upper bound.
    pub effect: String,
    /// Whether any step needs the fingerprint unlock.
    pub fingerprint: bool,
    /// Executed call records.
    pub calls: Vec<JawncodeProgramCall>,
}

/// Render a `CapValue` in the canonical jawncode spelling for the wire.
pub fn cap_value_text(value: &jawnql_jawncode::CapValue) -> String {
    use jawnql_jawncode::CapValue;
    match value {
        CapValue::Keyword(keyword) => format!(":{}", keyword),
        CapValue::Text(text) => format!(
            "\"{}\"",
            text.replace('\\', "\\\\")
                .replace('"', "\\\"")
                .replace('\n', "\\n")
        ),
        CapValue::Int(int) => int.to_string(),
        CapValue::Real(real) => {
            if *real == 0.0 {
                "0".to_string()
            } else if real.fract() == 0.0 && real.abs() < 1e15 {
                format!("{}", *real as i64)
            } else {
                format!("{}", real)
            }
        }
        CapValue::Atom(atom) => atom.clone(),
        CapValue::List(items) => format!(
            "({})",
            items.iter().map(cap_value_text).collect::<Vec<_>>().join(" ")
        ),
    }
}

/// Encode a read-plan execution request body (op 2).
pub fn encode_jawncode_read(request: &JawncodeReadRequest) -> Vec<u8> {
    let mut out = Vec::new();
    out.push(JAWNCODE_WIRE_VERSION);
    out.push(JAWNCODE_READ);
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

/// Decode a read-plan execution request body (op 2).
pub fn decode_jawncode_read(body: &[u8]) -> Result<JawncodeReadRequest, ServiceError> {
    let version = body.first().copied().ok_or_else(|| bad("empty jawncode body"))?;
    if version != JAWNCODE_WIRE_VERSION {
        return Err(ServiceError::Unsupported(format!(
            "jawncode body version {version} is not supported"
        )));
    }
    let op = body.get(1).copied().ok_or_else(|| bad("short jawncode body"))?;
    if op != JAWNCODE_READ {
        return Err(bad(format!("unknown jawncode op {op}")));
    }
    let mut at = 2usize;
    let query = get_str(body, &mut at, "query")?;
    let flags = body.get(at).copied().ok_or_else(|| bad("short jawncode flags"))?;
    at += 1;
    if flags & !(FLAG_SURFACE | FLAG_APP | FLAG_VECTOR) != 0 {
        return Err(bad(format!("unknown jawncode read flags {flags}")));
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
    Ok(JawncodeReadRequest {
        query,
        surface,
        app,
        vector,
        limit: u32::from_le_bytes(limit_bytes.try_into().expect("4 bytes")),
    })
}

/// Encode the read-plan reply rows.
pub fn encode_jawncode_read_reply(rows: &[JawncodeReadRow]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&(rows.len() as u32).to_le_bytes());
    for row in rows {
        put_str(&mut out, &row.name);
        put_str(&mut out, &row.ir);
    }
    out
}

/// Decode the read-plan reply rows.
pub fn decode_jawncode_read_reply(body: &[u8]) -> Result<Vec<JawncodeReadRow>, ServiceError> {
    let count_bytes = body
        .get(0..4)
        .ok_or_else(|| bad("short jawncode read reply"))?;
    let count = u32::from_le_bytes(count_bytes.try_into().expect("4 bytes")) as usize;
    let mut at = 4usize;
    let mut rows = Vec::with_capacity(count.min(1024));
    for _ in 0..count {
        let name = get_str(body, &mut at, "read name")?;
        let ir = get_str(body, &mut at, "read ir")?;
        rows.push(JawncodeReadRow { name, ir });
    }
    if at != body.len() {
        return Err(bad("jawncode read reply has trailing bytes"));
    }
    Ok(rows)
}

fn put_string_list(out: &mut Vec<u8>, items: &[String]) {
    out.extend_from_slice(&(items.len() as u16).to_le_bytes());
    for item in items {
        put_str(out, item);
    }
}

fn get_string_list(body: &[u8], at: &mut usize, what: &str) -> Result<Vec<String>, ServiceError> {
    let len_bytes = body
        .get(*at..*at + 2)
        .ok_or_else(|| bad(format!("short jawncode {what} list")))?;
    let len = u16::from_le_bytes(len_bytes.try_into().expect("2 bytes")) as usize;
    *at += 2;
    let mut items = Vec::with_capacity(len.min(256));
    for _ in 0..len {
        items.push(get_str(body, at, what)?);
    }
    Ok(items)
}

/// Encode a program-run request body (op 3).
pub fn encode_jawncode_program(request: &JawncodeProgramRequest) -> Vec<u8> {
    let mut out = Vec::new();
    out.push(JAWNCODE_WIRE_VERSION);
    out.push(JAWNCODE_PROGRAM);
    put_str(&mut out, &request.source);
    let mut flags = 0u8;
    if request.now_ms.is_some() {
        flags |= 0b0001;
    }
    if request.place.is_some() {
        flags |= 0b0010;
    }
    if !request.allowed.is_empty() {
        flags |= 0b0100;
    }
    if !request.confirmed.is_empty() {
        flags |= 0b1000;
    }
    out.push(flags);
    if let Some(now) = request.now_ms {
        out.extend_from_slice(&now.to_le_bytes());
    }
    if let Some(place) = &request.place {
        put_str(&mut out, place);
    }
    if !request.allowed.is_empty() {
        put_string_list(&mut out, &request.allowed);
    }
    if !request.confirmed.is_empty() {
        put_string_list(&mut out, &request.confirmed);
    }
    out
}

/// Decode a program-run request body (op 3).
pub fn decode_jawncode_program(body: &[u8]) -> Result<JawncodeProgramRequest, ServiceError> {
    let version = body.first().copied().ok_or_else(|| bad("empty jawncode body"))?;
    if version != JAWNCODE_WIRE_VERSION {
        return Err(ServiceError::Unsupported(format!(
            "jawncode body version {version} is not supported"
        )));
    }
    let op = body.get(1).copied().ok_or_else(|| bad("short jawncode body"))?;
    if op != JAWNCODE_PROGRAM {
        return Err(bad(format!("unknown jawncode op {op}")));
    }
    let mut at = 2usize;
    let source = get_str(body, &mut at, "program source")?;
    let flags = body.get(at).copied().ok_or_else(|| bad("short jawncode flags"))?;
    at += 1;
    if flags & !0b1111 != 0 {
        return Err(bad(format!("unknown jawncode program flags {flags}")));
    }
    let now_ms = if flags & 0b0001 != 0 {
        let bytes = body
            .get(at..at + 8)
            .ok_or_else(|| bad("short jawncode program now"))?;
        at += 8;
        Some(i64::from_le_bytes(bytes.try_into().expect("8 bytes")))
    } else {
        None
    };
    let place = if flags & 0b0010 != 0 {
        Some(get_str(body, &mut at, "program place")?)
    } else {
        None
    };
    let allowed = if flags & 0b0100 != 0 {
        get_string_list(body, &mut at, "program allowed")?
    } else {
        Vec::new()
    };
    let confirmed = if flags & 0b1000 != 0 {
        get_string_list(body, &mut at, "program confirmed")?
    } else {
        Vec::new()
    };
    if at != body.len() {
        return Err(bad("jawncode body has trailing bytes"));
    }
    Ok(JawncodeProgramRequest {
        source,
        now_ms,
        place,
        allowed,
        confirmed,
    })
}

/// Encode the program-run reply.
pub fn encode_jawncode_program_reply(results: &[JawncodeProgramResult]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&(results.len() as u32).to_le_bytes());
    for result in results {
        put_str(&mut out, &result.name);
        put_str(&mut out, &result.value);
        put_str(&mut out, &result.effect);
        out.push(if result.fingerprint { 1 } else { 0 });
        out.extend_from_slice(&(result.calls.len() as u32).to_le_bytes());
        for call in &result.calls {
            put_str(&mut out, &call.capability);
            put_str(&mut out, &call.effect);
            put_str(&mut out, &call.group);
            out.push(if call.fingerprint { 1 } else { 0 });
            out.push(if call.requires_confirmation { 1 } else { 0 });
            match &call.bind {
                Some(bind) => {
                    out.push(1);
                    put_str(&mut out, bind);
                }
                None => out.push(0),
            }
            out.extend_from_slice(&(call.args.len() as u32).to_le_bytes());
            for (slot, value) in &call.args {
                put_str(&mut out, slot);
                put_str(&mut out, value);
            }
        }
    }
    out
}

/// Decode the program-run reply.
pub fn decode_jawncode_program_reply(
    body: &[u8],
) -> Result<Vec<JawncodeProgramResult>, ServiceError> {
    let count_bytes = body
        .get(0..4)
        .ok_or_else(|| bad("short jawncode program reply"))?;
    let count = u32::from_le_bytes(count_bytes.try_into().expect("4 bytes")) as usize;
    let mut at = 4usize;
    let mut results = Vec::with_capacity(count.min(64));
    for _ in 0..count {
        let name = get_str(body, &mut at, "program name")?;
        let value = get_str(body, &mut at, "program value")?;
        let effect = get_str(body, &mut at, "program effect")?;
        let fingerprint = body
            .get(at)
            .copied()
            .ok_or_else(|| bad("short jawncode program fingerprint"))?
            != 0;
        at += 1;
        let calls_bytes = body
            .get(at..at + 4)
            .ok_or_else(|| bad("short jawncode program calls"))?;
        at += 4;
        let calls_len = u32::from_le_bytes(calls_bytes.try_into().expect("4 bytes")) as usize;
        let mut calls = Vec::with_capacity(calls_len.min(256));
        for _ in 0..calls_len {
            let capability = get_str(body, &mut at, "call capability")?;
            let effect = get_str(body, &mut at, "call effect")?;
            let group = get_str(body, &mut at, "call group")?;
            let fingerprint = body
                .get(at)
                .copied()
                .ok_or_else(|| bad("short jawncode call fingerprint"))?
                != 0;
            at += 1;
            let requires_confirmation = body
                .get(at)
                .copied()
                .ok_or_else(|| bad("short jawncode call confirmation"))?
                != 0;
            at += 1;
            let has_bind = body
                .get(at)
                .copied()
                .ok_or_else(|| bad("short jawncode call bind flag"))?;
            at += 1;
            let bind = if has_bind == 0 {
                None
            } else if has_bind == 1 {
                Some(get_str(body, &mut at, "call bind")?)
            } else {
                return Err(bad(format!("bad jawncode call bind flag {has_bind}")));
            };
            let args_bytes = body
                .get(at..at + 4)
                .ok_or_else(|| bad("short jawncode call args"))?;
            at += 4;
            let args_len = u32::from_le_bytes(args_bytes.try_into().expect("4 bytes")) as usize;
            let mut args = Vec::with_capacity(args_len.min(256));
            for _ in 0..args_len {
                let slot = get_str(body, &mut at, "call arg slot")?;
                let value = get_str(body, &mut at, "call arg value")?;
                args.push((slot, value));
            }
            calls.push(JawncodeProgramCall {
                capability,
                effect,
                group,
                fingerprint,
                requires_confirmation,
                bind,
                args,
            });
        }
        results.push(JawncodeProgramResult {
            name,
            value,
            effect,
            fingerprint,
            calls,
        });
    }
    if at != body.len() {
        return Err(bad("jawncode program reply has trailing bytes"));
    }
    Ok(results)
}

/// The decoded `Opcode::Jawncode` request body: lookup (1), read-plan
/// execution (2) or program run (3).
#[derive(Debug, Clone, PartialEq)]
pub enum JawncodeRequestBody {
    /// The one-call best-capability lookup.
    Lookup(JawncodeLookupRequest),
    /// The leaf-scoped one-call lookup (recent set, withheld, hub).
    LookupLeaf(JawncodeLeafRequest),
    /// Execute the lowered read-capability plan.
    Read(JawncodeReadRequest),
    /// Compile and run program source.
    Program(JawncodeProgramRequest),
}

/// Decode any `Opcode::Jawncode` request body by its op byte.
pub fn decode_jawncode_request(body: &[u8]) -> Result<JawncodeRequestBody, ServiceError> {
    match body.get(1).copied() {
        Some(JAWNCODE_LOOKUP) => decode_jawncode_lookup(body).map(JawncodeRequestBody::Lookup),
        Some(JAWNCODE_LOOKUP_LEAF) => {
            decode_jawncode_leaf_request(body).map(JawncodeRequestBody::LookupLeaf)
        }
        Some(JAWNCODE_READ) => decode_jawncode_read(body).map(JawncodeRequestBody::Read),
        Some(JAWNCODE_PROGRAM) => decode_jawncode_program(body).map(JawncodeRequestBody::Program),
        Some(other) => Err(bad(format!("unknown jawncode op {other}"))),
        None => Err(bad("short jawncode body")),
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

    #[test]
    fn read_and_program_bodies_round_trip_and_refuse_garbage() {
        let mut read = JawncodeReadRequest::new("count threads");
        read.surface = Some("voice".into());
        read.app = Some("mailbox".into());
        read.vector = Some(vec![0.5, -0.5]);
        read.limit = 3;
        let body = encode_jawncode_read(&read);
        assert_eq!(decode_jawncode_read(&body).unwrap(), read);
        assert_eq!(
            decode_jawncode_request(&body).unwrap(),
            JawncodeRequestBody::Read(read.clone())
        );
        for cut in 0..body.len() {
            assert_eq!(decode_jawncode_read(&body[..cut]).unwrap_err().code(), "SVC_BAD_FRAME");
        }
        let rows = vec![JawncodeReadRow {
            name: "mailbox_count_threads".into(),
            ir: "(define-capability (mailbox_count_threads))".into(),
        }];
        let reply = encode_jawncode_read_reply(&rows);
        assert_eq!(decode_jawncode_read_reply(&reply).unwrap(), rows);
        for cut in 0..reply.len() {
            assert_eq!(
                decode_jawncode_read_reply(&reply[..cut]).unwrap_err().code(),
                "SVC_BAD_FRAME"
            );
        }

        let program = JawncodeProgramRequest {
            source: "(program p (call \"a\"))".into(),
            now_ms: Some(1_700_000_000_000),
            place: Some("home".into()),
            allowed: vec!["nudge".into()],
            confirmed: vec!["nudge".into()],
        };
        let body = encode_jawncode_program(&program);
        assert_eq!(decode_jawncode_program(&body).unwrap(), program);
        let results = vec![JawncodeProgramResult {
            name: "p".into(),
            value: "(define-capability (a))".into(),
            effect: "read".into(),
            fingerprint: false,
            calls: vec![JawncodeProgramCall {
                capability: "a".into(),
                effect: "read".into(),
                group: "records".into(),
                fingerprint: false,
                requires_confirmation: true,
                bind: Some("x".into()),
                args: vec![("folder".into(), "\"inbox\"".into())],
            }],
        }];
        let reply = encode_jawncode_program_reply(&results);
        assert_eq!(decode_jawncode_program_reply(&reply).unwrap(), results);
        let mut padded = reply.clone();
        padded.push(0);
        assert_eq!(
            decode_jawncode_program_reply(&padded).unwrap_err().code(),
            "SVC_BAD_FRAME"
        );

        // Unknown ops and an empty body are refused by the dispatcher.
        assert_eq!(decode_jawncode_request(&[]).unwrap_err().code(), "SVC_BAD_FRAME");
        assert_eq!(
            decode_jawncode_request(&[JAWNCODE_WIRE_VERSION, 9]).unwrap_err().code(),
            "SVC_BAD_FRAME"
        );
    }
}
