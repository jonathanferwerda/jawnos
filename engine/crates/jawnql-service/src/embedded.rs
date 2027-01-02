//! Embedded-mode service: the same [`ServiceHandler`] seam the socket daemon
//! uses, backed either by the durable MVCC store (the real embedded core for
//! tests and single-process tools) or by an in-memory map.
//!
//! Body format for the opaque `Query`/`Commit` payloads (little-endian):
//!
//! * `Get`    `[1][u16 name_len][table][u16 key_len][key]`
//! * `Put`    `[2][u16 name_len][table][u16 key_len][key][u32 value_len][value]`
//! * `Delete` `[3][u16 name_len][table][u16 key_len][key]`
//!
//! A `Get` reply is `[u8 present][u32 value_len][value]` (an absent row is
//! present=0 with a zero length). A `Put`/`Delete` reply is the assigned
//! commit id, which [`ServiceCore`](crate::ServiceCore) frames itself.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::path::Path;

use jawnql_txn::durable::{DurableError, DurableOptions, DurableTxnStore};
use jawnql_txn::{CommitId, Isolation};

use crate::retrieval::{RetrievalStore, RETRIEVAL_INDEX};
use crate::{HandlerStatus, ServiceError, ServiceHandler, MAX_PAYLOAD};

/// Body tag for a read.
pub const OP_GET: u8 = 1;
/// Body tag for an upsert.
pub const OP_PUT: u8 = 2;
/// Body tag for a tombstone delete.
pub const OP_DELETE: u8 = 3;

/// One decoded service body.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Request {
    /// Read one row.
    Get {
        /// Row table.
        table: String,
        /// Row key inside the table.
        key: String,
    },
    /// Insert or replace one row.
    Put {
        /// Row table.
        table: String,
        /// Row key inside the table.
        key: String,
        /// Row value bytes.
        value: Vec<u8>,
    },
    /// Delete one row.
    Delete {
        /// Row table.
        table: String,
        /// Row key inside the table.
        key: String,
    },
}

fn bad(msg: impl Into<String>) -> ServiceError {
    ServiceError::BadFrame(msg.into())
}

fn push_name(out: &mut Vec<u8>, name: &str) -> Result<(), ServiceError> {
    let len = u16::try_from(name.len()).map_err(|_| bad("name too long for body"))?;
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(name.as_bytes());
    Ok(())
}

fn push_value(out: &mut Vec<u8>, value: &[u8]) -> Result<(), ServiceError> {
    let len = u32::try_from(value.len()).map_err(|_| bad("value too long for body"))?;
    if out.len() + 4 + value.len() > MAX_PAYLOAD {
        return Err(bad("body exceeds payload cap"));
    }
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(value);
    Ok(())
}

/// Encode a `Get` body.
pub fn encode_get(table: &str, key: &str) -> Vec<u8> {
    let mut out = vec![OP_GET];
    let _ = push_name(&mut out, table);
    let _ = push_name(&mut out, key);
    out
}

/// Encode a `Put` body.
pub fn encode_put(table: &str, key: &str, value: &[u8]) -> Vec<u8> {
    let mut out = vec![OP_PUT];
    let _ = push_name(&mut out, table);
    let _ = push_name(&mut out, key);
    let _ = push_value(&mut out, value);
    out
}

/// Encode a `Delete` body.
pub fn encode_delete(table: &str, key: &str) -> Vec<u8> {
    let mut out = vec![OP_DELETE];
    let _ = push_name(&mut out, table);
    let _ = push_name(&mut out, key);
    out
}

struct Cursor<'a> {
    buf: &'a [u8],
    at: usize,
}

impl<'a> Cursor<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], ServiceError> {
        if self.at + n > self.buf.len() {
            return Err(bad("truncated body"));
        }
        let slice = &self.buf[self.at..self.at + n];
        self.at += n;
        Ok(slice)
    }

    fn u16(&mut self) -> Result<u16, ServiceError> {
        let b = self.take(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    fn u32(&mut self) -> Result<u32, ServiceError> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn name(&mut self) -> Result<String, ServiceError> {
        let len = self.u16()? as usize;
        let bytes = self.take(len)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| bad("row name is not utf-8"))
    }

    fn value(&mut self) -> Result<Vec<u8>, ServiceError> {
        let len = self.u32()? as usize;
        if len > MAX_PAYLOAD {
            return Err(bad("value length exceeds payload cap"));
        }
        Ok(self.take(len)?.to_vec())
    }

    fn finished(&self) -> bool {
        self.at == self.buf.len()
    }
}

/// Decode one service body. Trailing bytes are refused so a version skew is
/// an error rather than a silently ignored field.
pub fn decode_request(payload: &[u8]) -> Result<Request, ServiceError> {
    let mut cur = Cursor { buf: payload, at: 0 };
    let tag = cur.take(1)?[0];
    let request = match tag {
        OP_GET => {
            let table = cur.name()?;
            let key = cur.name()?;
            Request::Get { table, key }
        }
        OP_PUT => {
            let table = cur.name()?;
            let key = cur.name()?;
            let value = cur.value()?;
            Request::Put { table, key, value }
        }
        OP_DELETE => {
            let table = cur.name()?;
            let key = cur.name()?;
            Request::Delete { table, key }
        }
        other => return Err(bad(format!("unknown body opcode {other}"))),
    };
    if !cur.finished() {
        return Err(bad("trailing bytes after body"));
    }
    Ok(request)
}

/// Encode a `Get` reply: present flag, length and value bytes.
pub fn encode_value(value: Option<&[u8]>) -> Vec<u8> {
    let mut out = vec![if value.is_some() { 1 } else { 0 }];
    let bytes = value.unwrap_or(&[]);
    out.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(bytes);
    out
}

/// Decode a `Get` reply.
pub fn decode_value(payload: &[u8]) -> Result<Option<Vec<u8>>, ServiceError> {
    let mut cur = Cursor { buf: payload, at: 0 };
    let present = cur.take(1)?[0];
    let len = cur.u32()? as usize;
    if len > MAX_PAYLOAD {
        return Err(bad("reply length exceeds payload cap"));
    }
    let bytes = cur.take(len)?;
    if !cur.finished() {
        return Err(bad("trailing bytes after reply"));
    }
    match present {
        0 => Ok(None),
        1 => Ok(Some(bytes.to_vec())),
        other => Err(bad(format!("bad present flag {other}"))),
    }
}

/// Map a durable error into the handler error the service core frames.
pub fn map_durable(error: DurableError) -> ServiceError {
    ServiceError::Handler(format!("{}: {}", error.code(), error))
}

fn map_storage(error: jawnql_storage::StorageError) -> ServiceError {
    ServiceError::Handler(format!("{}: {}", error.code, error.message))
}

/// Encode a backup report: `[u64 pages][u64 bytes][u64 snapshot_seq]`.
pub fn encode_backup_report(pages: u64, bytes: u64, snapshot_seq: u64) -> Vec<u8> {
    let mut out = Vec::with_capacity(24);
    for value in [pages, bytes, snapshot_seq] {
        out.extend_from_slice(&value.to_le_bytes());
    }
    out
}

/// Decode a backup report.
pub fn decode_backup_report(bytes: &[u8]) -> Result<(u64, u64, u64), ServiceError> {
    if bytes.len() != 24 {
        return Err(bad("backup report has wrong length"));
    }
    let mut values = [0u64; 3];
    for (idx, chunk) in bytes.chunks_exact(8).enumerate() {
        values[idx] = u64::from_le_bytes(chunk.try_into().expect("8 bytes"));
    }
    Ok((values[0], values[1], values[2]))
}

/// Encode a restore report: `[u64 pages][u64 bytes][u8 verified]`.
pub fn encode_restore_report(pages: u64, bytes: u64, verified: bool) -> Vec<u8> {
    let mut out = Vec::with_capacity(17);
    out.extend_from_slice(&pages.to_le_bytes());
    out.extend_from_slice(&bytes.to_le_bytes());
    out.push(if verified { 1 } else { 0 });
    out
}

/// Decode a restore report.
pub fn decode_restore_report(bytes: &[u8]) -> Result<(u64, u64, bool), ServiceError> {
    if bytes.len() != 17 {
        return Err(bad("restore report has wrong length"));
    }
    let pages = u64::from_le_bytes(bytes[0..8].try_into().expect("8 bytes"));
    let size = u64::from_le_bytes(bytes[8..16].try_into().expect("8 bytes"));
    let verified = match bytes[16] {
        0 => false,
        1 => true,
        other => return Err(bad(format!("bad verified flag {other}"))),
    };
    Ok((pages, size, verified))
}

fn decode_seq(bytes: &[u8]) -> Option<u64> {
    if bytes.len() == 8 {
        Some(u64::from_le_bytes(bytes.try_into().ok()?))
    } else {
        None
    }
}

/// Encode worker names as `[u32 count]` + u16-length-prefixed UTF-8 each
/// (the reset path deletes each name's assistant row by key).
fn encode_name_list(names: &[String]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&(names.len() as u32).to_le_bytes());
    for name in names {
        out.extend_from_slice(&(name.len() as u16).to_le_bytes());
        out.extend_from_slice(name.as_bytes());
    }
    out
}

fn decode_name_list(bytes: &[u8]) -> Vec<String> {
    let mut names = Vec::new();
    let mut at = 0usize;
    let Some(count_bytes) = bytes.get(..4) else {
        return names;
    };
    let count = u32::from_le_bytes(count_bytes.try_into().expect("4 bytes"));
    at = 4;
    for _ in 0..count {
        let Some(len_bytes) = bytes.get(at..at + 2) else { break };
        let len = u16::from_le_bytes(len_bytes.try_into().expect("2 bytes")) as usize;
        at += 2;
        let Some(raw) = bytes.get(at..at + len) else { break };
        if let Ok(name) = std::str::from_utf8(raw) {
            names.push(name.to_string());
        }
        at += len;
    }
    names
}

const QUEUE_JOBS: &str = "minion_jobs";
const QUEUE_META: &str = "minion_meta";
const QUEUE_ASSISTANTS: &str = "minion_assistants";

/// The capability registry collection whose committed rows the handlers
/// mirror into their native jawncode index (the change-feed Put/Delete).
const JAWNCODE_INDEX: &str = "jawncode_index";
/// The durable manifest collection holding every registry row's JSONL.
const JAWNCODE_META: &str = "jawncode_index_meta";
const JAWNCODE_MANIFEST_KEY: &str = "rows";
/// The collection whose committed rows are compiled program definitions (one
/// canonical `(program-def …)` line per row, key = program name).
const JAWNCODE_PROGRAMS: &str = "jawncode_programs";
/// The durable manifest collection holding every program's canonical line.
const JAWNCODE_PROGRAMS_META: &str = "jawncode_programs_meta";

/// Every registry row as the emitter/change-feed JSONL spelling, in name
/// order — the durable manifest a reopen rebuilds the registry from.
fn jawncode_manifest_jsonl(index: &crate::jawncode::JawncodeIndex) -> String {
    let rows = index.registry().rows();
    rows.iter()
        .map(|row| row.to_json_line())
        .collect::<Vec<_>>()
        .join("\n")
}

/// The durable manifest collection holding every native retrieval row's JSONL.
const RETRIEVAL_META: &str = "retrieval_index_meta";
const RETRIEVAL_MANIFEST_KEY: &str = "rows";

/// Run one `Opcode::Retrieval` search body over a native retrieval store.
fn retrieval_search_body(
    store: &RetrievalStore,
    payload: &[u8],
) -> Result<Vec<u8>, ServiceError> {
    let request = crate::retrieval_wire::decode_retrieval_search(payload)?;
    let items = store.search(&request)?;
    Ok(crate::retrieval_wire::encode_retrieval_reply(&items))
}

/// Slack kept below the page payload limit when packing a retrieval import
/// page (cell header, cell length prefix and payload header).
const RETRIEVAL_IMPORT_PAGE_MARGIN: usize = 128;

/// Encoded cost of one retrieval row inside a commit cell (table, key and
/// value framing), used to pack as many rows per durable page as fit.
fn retrieval_import_row_cost(key: &str, line: &[u8]) -> usize {
    4 + RETRIEVAL_INDEX.len() + 4 + key.len() + 1 + 4 + line.len()
}

/// The durable page payload budget for a packed retrieval import page.
fn retrieval_import_page_budget(page_size: usize) -> usize {
    jawnql_storage::max_payload_size(page_size).saturating_sub(RETRIEVAL_IMPORT_PAGE_MARGIN)
}

/// Validate every line of an import batch before anything is written and
/// return `(key, doc, trimmed line bytes)` in input order.
fn parse_retrieval_import_lines(
    lines: &[String],
) -> Result<Vec<(String, crate::retrieval::RetrievalDoc, Vec<u8>)>, ServiceError> {
    let mut out = Vec::with_capacity(lines.len());
    for line in lines {
        let trimmed = line.trim();
        let doc = crate::retrieval::RetrievalDoc::from_json_line(trimmed)?;
        out.push((doc.key(), doc, trimmed.as_bytes().to_vec()));
    }
    Ok(out)
}

/// An in-memory embedded handler: same wire bodies, no disk, for tests and
/// the simulator.
#[derive(Debug, Default)]
pub struct MemoryHandler {
    rows: BTreeMap<(String, String), Vec<u8>>,
    next_commit: u64,
    jawncode: crate::jawncode::JawncodeIndex,
    jawncode_fts: jawnql_fts::jawncode_fts::JawncodeFtsIndex,
    retrieval: RetrievalStore,
    /// Open staged transactions by token (job 00001354).
    txs: BTreeMap<String, crate::ir_query::StagedTx>,
}

/// Run one `Opcode::Jawncode` body over a capability index and its native
/// FTS/vector index: the one-call lookup (op 1), the lowered read-capability
/// plan execution (op 2) and compiled program execution (op 3).
fn jawncode_body(
    index: &crate::jawncode::JawncodeIndex,
    fts: &jawnql_fts::jawncode_fts::JawncodeFtsIndex,
    payload: &[u8],
) -> Result<Vec<u8>, ServiceError> {
    use crate::jawncode_wire::JawncodeRequestBody;
    match crate::jawncode_wire::decode_jawncode_request(payload)? {
        JawncodeRequestBody::Lookup(request) => {
            let hit = index.lookup_best_native(
                fts,
                &request.query,
                request.surface.as_deref(),
                request.app.as_deref(),
                request.vector.as_deref(),
            );
            Ok(crate::jawncode_wire::encode_jawncode_reply(hit.as_ref()))
        }
        JawncodeRequestBody::LookupLeaf(request) => {
            let recent: BTreeSet<String> = request.recent.iter().cloned().collect();
            let outcome = index.lookup_best_leaf(
                fts,
                &request.lookup.query,
                request.lookup.surface.as_deref(),
                request.lookup.app.as_deref(),
                request.lookup.vector.as_deref(),
                &recent,
            );
            let lookup = outcome.hit.map(|hit| crate::jawncode_wire::JawncodeLookupReply {
                name: hit.row.name.clone(),
                score: hit.score,
                canonical: hit.plan.to_canonical(),
                ir: hit.row.ir.clone(),
            });
            let reply = crate::jawncode_wire::JawncodeLeafReply {
                lookup,
                withheld: outcome.withheld as u32,
                hub_asked: outcome.ask_hub,
            };
            Ok(crate::jawncode_wire::encode_jawncode_leaf_reply(&reply))
        }
        JawncodeRequestBody::Read(request) => {
            let rows = crate::jawncode_ir::read_capability_rows_native(
                index,
                fts,
                request.vector.as_deref(),
                &request.query,
                request.surface.as_deref(),
                request.app.as_deref(),
                request.limit as u64,
            )?;
            let rows: Vec<crate::jawncode_wire::JawncodeReadRow> = rows
                .into_iter()
                .map(|row| crate::jawncode_wire::JawncodeReadRow {
                    name: row.name,
                    ir: row.ir,
                })
                .collect();
            Ok(crate::jawncode_wire::encode_jawncode_read_reply(&rows))
        }
        JawncodeRequestBody::Program(request) => {
            let mut ctx = jawnql_jawncode::VmContext::default();
            ctx.now_ms = request.now_ms;
            ctx.place = request.place.clone();
            let mut policy = crate::jawncode_ir::CapabilityPolicy::read_only();
            for name in &request.allowed {
                policy.allow(name);
            }
            for name in &request.confirmed {
                policy.confirm(name);
            }
            let row_source = crate::jawncode_ir::NativeJawncodeSource::new(index, fts);
            let runs = crate::jawncode_ir::compile_and_run_programs_with_policy_and_source(
                &request.source,
                index,
                &ctx,
                &policy,
                &row_source,
            )?;
            let results: Vec<crate::jawncode_wire::JawncodeProgramResult> = runs
                .into_iter()
                .map(|(name, run)| crate::jawncode_wire::JawncodeProgramResult {
                    name,
                    value: crate::jawncode_wire::cap_value_text(&run.value),
                    effect: run.effect,
                    fingerprint: run.fingerprint,
                    calls: run
                        .calls
                        .into_iter()
                        .map(|call| crate::jawncode_wire::JawncodeProgramCall {
                            capability: call.capability,
                            effect: call.effect,
                            group: call.group,
                            fingerprint: call.fingerprint,
                            requires_confirmation: call.requires_confirmation,
                            bind: call.bind,
                            args: call
                                .args
                                .into_iter()
                                .map(|(slot, value)| {
                                    (slot, crate::jawncode_wire::cap_value_text(&value))
                                })
                                .collect(),
                        })
                        .collect(),
                })
                .collect();
            Ok(crate::jawncode_wire::encode_jawncode_program_reply(&results))
        }
    }
}

impl MemoryHandler {
    /// An empty handler.
    pub fn new() -> Self {
        MemoryHandler::default()
    }

    /// Rows currently stored.
    pub fn len(&self) -> usize {
        self.rows.len()
    }

    /// Whether no row is stored.
    pub fn is_empty(&self) -> bool {
        self.rows.is_empty()
    }

    /// Read one row directly (tests).
    pub fn row(&self, table: &str, key: &str) -> Option<&Vec<u8>> {
        self.rows.get(&(table.to_string(), key.to_string()))
    }

    /// Every live `(key, value bytes)` row of one collection, in key order
    /// (the IR query table scan).
    pub fn ir_rows(&self, table: &str) -> Vec<(String, Vec<u8>)> {
        self.rows
            .iter()
            .filter(|((name, _), _)| name == table)
            .map(|((_, key), value)| (key.clone(), value.clone()))
            .collect()
    }

    /// Seed the native jawncode index from registry source text (the
    /// `perl/gb` registry spelling); returns the compiled capability count.
    pub fn jawncode_add_source(&mut self, source: &str) -> Result<usize, ServiceError> {
        let count = self
            .jawncode
            .add_source(source)
            .map_err(|e| ServiceError::Handler(e.to_string()))?;
        self.jawncode.sync_native(&mut self.jawncode_fts);
        Ok(count)
    }

    /// Import a JSONL batch of capability rows (the change-feed/emitter
    /// spelling) into the registry and the native FTS/vector index.
    pub fn jawncode_apply_jsonl(&mut self, text: &str) -> Result<usize, ServiceError> {
        self.jawncode
            .apply_jsonl_native(text, &mut self.jawncode_fts)
            .map_err(|e| ServiceError::Handler(e.to_string()))
    }

    /// Remove a capability from the registry and the native index.
    pub fn jawncode_remove(&mut self, name: &str) -> bool {
        self.jawncode.remove_native(name, &mut self.jawncode_fts)
    }

    /// The service-boundary capability index (read-only).
    pub fn jawncode_index(&self) -> &crate::jawncode::JawncodeIndex {
        &self.jawncode
    }

    /// Upsert one native retrieval row (the change-feed JSONL spelling).
    pub fn retrieval_upsert_line(&mut self, line: &str) -> Result<(), ServiceError> {
        self.retrieval.upsert_json_line(line)
    }

    /// Remove one native retrieval row by its `index:pointer` key.
    pub fn retrieval_remove(&mut self, key: &str) -> bool {
        self.retrieval.remove(key)
    }

    /// Import a batch of native retrieval rows into the in-memory rows and
    /// store: every line is validated first so a malformed row refuses the
    /// whole batch with nothing inserted.
    pub fn retrieval_import_lines(
        &mut self,
        lines: &[String],
    ) -> Result<crate::retrieval_wire::RetrievalImportReply, ServiceError> {
        let parsed = parse_retrieval_import_lines(lines)?;
        let imported = parsed.len() as u32;
        for (key, doc, line) in parsed {
            self.retrieval.upsert(doc);
            self.rows.insert((RETRIEVAL_INDEX.to_string(), key), line);
        }
        if imported > 0 {
            self.next_commit += 1;
        }
        Ok(crate::retrieval_wire::RetrievalImportReply {
            imported,
            pages: u32::from(imported > 0),
            last_commit: self.next_commit,
        })
    }

    /// The native retrieval store (read-only).
    pub fn retrieval_index(&self) -> &RetrievalStore {
        &self.retrieval
    }
}

impl ServiceHandler for MemoryHandler {
    fn query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        match decode_request(payload)? {
            Request::Get { table, key } => {
                let value = self.rows.get(&(table, key)).map(|v| v.as_slice());
                Ok(encode_value(value))
            }
            _ => Err(bad("a query body must be a get")),
        }
    }

    fn commit(&mut self, payload: &[u8]) -> Result<u64, ServiceError> {
        match decode_request(payload)? {
            Request::Put { table, key, value } => {
                if table == JAWNCODE_INDEX {
                    let text = std::str::from_utf8(&value)
                        .map_err(|_| bad("jawncode_index row is not UTF-8 JSONL"))?;
                    self.jawncode
                        .apply_jsonl_native(text, &mut self.jawncode_fts)
                        .map_err(|e| ServiceError::Handler(e.to_string()))?;
                }
                if table == JAWNCODE_PROGRAMS {
                    let text = std::str::from_utf8(&value)
                        .map_err(|_| bad("jawncode program row is not UTF-8"))?;
                    self.jawncode
                        .put_program_line(text)
                        .map_err(|e| ServiceError::Handler(e.to_string()))?;
                }
                if table == RETRIEVAL_INDEX {
                    let text = std::str::from_utf8(&value)
                        .map_err(|_| bad("retrieval_index row is not UTF-8 JSONL"))?;
                    self.retrieval.upsert_json_line(text)?;
                }
                self.rows.insert((table, key), value);
            }
            Request::Delete { table, key } => {
                if table == JAWNCODE_INDEX {
                    self.jawncode.remove_native(&key, &mut self.jawncode_fts);
                }
                if table == JAWNCODE_PROGRAMS {
                    self.jawncode.remove_program(&key);
                }
                if table == RETRIEVAL_INDEX {
                    self.retrieval.remove(&key);
                }
                self.rows.remove(&(table, key));
            }
            _ => return Err(bad("a commit body must be a put or delete")),
        }
        self.next_commit += 1;
        Ok(self.next_commit)
    }

    fn handler_status(&self) -> HandlerStatus {
        let wal_bytes: u64 = self.rows.values().map(|v| v.len() as u64).sum();
        HandlerStatus {
            wal_bytes,
            cache_hits: 0,
            cache_misses: 0,
            fsyncs: 0,
            wakeups: 0,
        }
    }

    fn jawncode(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        jawncode_body(&self.jawncode, &self.jawncode_fts, payload)
    }

    fn retrieval(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        if crate::retrieval_wire::retrieval_op(payload)?
            == crate::retrieval_wire::RETRIEVAL_IMPORT
        {
            let lines = crate::retrieval_wire::decode_retrieval_import(payload)?;
            let reply = self.retrieval_import_lines(&lines)?;
            return Ok(crate::retrieval_wire::encode_retrieval_import_reply(&reply));
        }
        retrieval_search_body(&self.retrieval, payload)
    }

    fn ir_query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let plan_bytes = crate::ir_query::decode_ir_plan_bytes(payload)?;
        let json: serde_json::Value = serde_json::from_slice(&plan_bytes)
            .map_err(|e| ServiceError::BadFrame(format!("IR plan is not valid JSON: {e}")))?;
        // BEGIN tx hook (job 00001354, Curie) - transaction control plans.
        let tx_key = crate::ir_query::plan_tx(&json);
        if let Some(control) = crate::ir_query::tx_control_from_json(&json)? {
            return self.tx_control(control);
        }
        // END tx hook (job 00001354, Curie)
        if let Some(plan) = crate::ir_query::write_plan_from_json(&json)? {
            let table = crate::ir_query::write_plan_table(&plan).to_string();
            let current: Vec<(String, Vec<u8>)> = self
                .rows
                .iter()
                .filter(|((name, _), _)| *name == table)
                .map(|((_, key), value)| (key.clone(), value.clone()))
                .collect();
            // BEGIN tx hook (job 00001354, Curie): a write inside an open
            // transaction computes against the staged overlay and is staged.
            let current = match tx_key.as_ref().and_then(|k| self.txs.get(k)) {
                Some(tx) => tx.overlay(&table, current),
                None => current,
            };
            let changes = crate::ir_query::plan_write_changes(&plan, &current)?;
            let affected = changes.len() as u64;
            if let Some(tx) = tx_key.as_ref().and_then(|k| self.txs.get_mut(k)) {
                tx.changes.extend(changes);
                return Ok(crate::ir_query::write_reply_json(affected).into_bytes());
            }
            // END tx hook (job 00001354, Curie)
            for change in changes {
                match change {
                    crate::ir_query::WriteChange::Put { table, key, value } => {
                        self.rows.insert((table, key), value);
                    }
                    crate::ir_query::WriteChange::Delete { table, key } => {
                        self.rows.remove(&(table, key));
                    }
                }
            }
            if affected > 0 {
                self.next_commit += 1;
            }
            return Ok(crate::ir_query::write_reply_json(affected).into_bytes());
        }
        let rows = &self.rows;
        // BEGIN tx hook (job 00001354, Curie): a read sees the staged overlay.
        let tx = tx_key.as_ref().and_then(|k| self.txs.get(k));
        // END tx hook (job 00001354, Curie)
        crate::ir_query::execute_ir_body(payload, |table| {
            let raw: Vec<(String, Vec<u8>)> = rows
                .iter()
                .filter(|((name, _), _)| name == table)
                .map(|((_, key), value)| (key.clone(), value.clone()))
                .collect();
            // BEGIN tx hook (job 00001354, Curie)
            let raw = match tx {
                Some(tx) => tx.overlay(table, raw),
                None => raw,
            };
            // END tx hook (job 00001354, Curie)
            crate::ir_query::maybe_cold_rows(table, raw)
        })
    }

}

impl MemoryHandler {
    // BEGIN tx hook (job 00001354, Curie): begin/commit/rollback of the
    // staged transaction. One transaction is open per handler at a time.
    fn tx_control(&mut self, control: crate::ir_query::TxControl) -> Result<Vec<u8>, ServiceError> {
        match control {
            crate::ir_query::TxControl::Begin => {
                let Some(token) = crate::ir_query::mint_tx_token() else {
                    return Err(ServiceError::Handler(
                        "SVC_NO_TX_TOKEN: the OS random source is unavailable".to_string(),
                    ));
                };
                self.txs
                    .insert(token.clone(), crate::ir_query::StagedTx::new(token.clone()));
                Ok(crate::ir_query::write_tx_reply_json("begin", &token, 0).into_bytes())
            }
            crate::ir_query::TxControl::Commit { tx } => {
                let Some(staged) = self.txs.remove(&tx) else {
                    return Err(ServiceError::Handler(format!(
                        "SVC_NO_TX: no open transaction to commit (token {tx})"
                    )));
                };
                let affected = staged.changes.len() as u64;
                for change in staged.changes {
                    match change {
                        crate::ir_query::WriteChange::Put { table, key, value } => {
                            self.rows.insert((table, key), value);
                        }
                        crate::ir_query::WriteChange::Delete { table, key } => {
                            self.rows.remove(&(table, key));
                        }
                    }
                }
                if affected > 0 {
                    self.next_commit += 1;
                }
                Ok(crate::ir_query::write_tx_reply_json("commit", &tx, affected).into_bytes())
            }
            crate::ir_query::TxControl::Rollback { tx } => {
                let Some(_staged) = self.txs.remove(&tx) else {
                    return Err(ServiceError::Handler(format!(
                        "SVC_NO_TX: no open transaction to roll back (token {tx})"
                    )));
                };
                Ok(crate::ir_query::write_tx_reply_json("rollback", &tx, 0).into_bytes())
            }
        }
    }
    // END tx hook (job 00001354, Curie)
}

/// The storage-backed embedded handler: the durable MVCC store behind the
/// same service bodies. A daemon and an embedded tool construct the same
/// [`ServiceCore<DurableHandler>`](crate::ServiceCore).
pub struct DurableHandler {
    store: DurableTxnStore,
    /// The house key in a zeroizing `HouseKey`: the handler's one key
    /// copy (the storage layer derives and wraps the database DEK from
    /// it; the raw house key itself is never exposed or copied out).
    house_key: jawnql_crypto::HouseKey,
    queries: u64,
    commits: u64,
    jawncode: crate::jawncode::JawncodeIndex,
    jawncode_fts: jawnql_fts::jawncode_fts::JawncodeFtsIndex,
    retrieval: RetrievalStore,
    /// Whether the in-memory retrieval store was built from the durable
    /// collection since open (lazy: false until the first retrieval use).
    retrieval_loaded: bool,
    /// Open staged transactions by token (job 00001354).
    txs: BTreeMap<String, crate::ir_query::StagedTx>,
    /// Rows written since the last `take_row_changes`, for the peer change feed.
    row_changes: Vec<crate::RowChange>,
}

impl fmt::Debug for DurableHandler {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DurableHandler")
            .field("queries", &self.queries)
            .field("commits", &self.commits)
            .finish()
    }
}

impl DurableHandler {
    /// Open or create the encrypted database at `path`, taking ownership
    /// of the held house key: the `HouseKey` moves into the handler (no
    /// second copy is made) and is the only key material the service
    /// keeps; it is wiped when the handler drops. The store derives and
    /// wraps the database DEK from it at open.
    pub fn open_with_house_key(
        path: &Path,
        house_key: jawnql_crypto::HouseKey,
        options: DurableOptions,
    ) -> Result<Self, DurableError> {
        let store = DurableTxnStore::open_or_create(path, house_key.as_bytes(), options)?;
        let mut handler = DurableHandler {
            store,
            house_key,
            queries: 0,
            commits: 0,
            jawncode: crate::jawncode::JawncodeIndex::new(),
            jawncode_fts: jawnql_fts::jawncode_fts::JawncodeFtsIndex::new(),
            retrieval: RetrievalStore::new(),
            retrieval_loaded: false,
            txs: BTreeMap::new(),
            row_changes: Vec::new(),
        };
        handler.load_jawncode_index();
        Ok(handler)
    }

    /// Open or create the encrypted database at `path` with the house key.
    pub fn open(
        path: &Path,
        house_key: &[u8; 32],
        options: DurableOptions,
    ) -> Result<Self, DurableError> {
        Self::open_with_house_key(path, jawnql_crypto::HouseKey::from_bytes(*house_key), options)
    }

    /// Open or create with [`DurableOptions::default`].
    pub fn open_default(path: &Path, house_key: &[u8; 32]) -> Result<Self, DurableError> {
        Self::open(path, house_key, DurableOptions::default())
    }

    /// The underlying durable store (read-only).
    pub fn store(&self) -> &DurableTxnStore {
        &self.store
    }

    /// Every live `(key, value bytes)` row of one collection, in key order
    /// (the IR query table scan).
    pub fn ir_rows(&self, table: &str) -> Vec<(String, Vec<u8>)> {
        self.store.scan_table(table)
    }

    /// Rebuild the capability registry and native index from the durable
    /// `jawncode_index_meta` manifest row (run on open).
    fn load_jawncode_index(&mut self) {
        let mut txn = self.store.begin(Isolation::Snapshot);
        if let Some(bytes) = self.store.get(&mut txn, JAWNCODE_META, JAWNCODE_MANIFEST_KEY) {
            if let Ok(text) = String::from_utf8(bytes) {
                if !text.trim().is_empty() {
                    let _ = self.jawncode.apply_jsonl_native(&text, &mut self.jawncode_fts);
                }
            }
        }
        if let Some(bytes) = self
            .store
            .get(&mut txn, JAWNCODE_PROGRAMS_META, JAWNCODE_MANIFEST_KEY)
        {
            if let Ok(text) = String::from_utf8(bytes) {
                if !text.trim().is_empty() {
                    let _ = self.jawncode.apply_programs_manifest(&text);
                }
            }
        }
    }

    /// Keep the compiled program store in step with a committed
    /// `jawncode_programs` row (the change-feed Put/Delete).
    fn apply_jawncode_program_commit(
        &mut self,
        key: &str,
        value: Option<&[u8]>,
    ) -> Result<(), ServiceError> {
        match value {
            Some(bytes) => {
                let text = std::str::from_utf8(bytes)
                    .map_err(|_| bad("jawncode program row is not UTF-8"))?;
                self.jawncode
                    .put_program_line(text)
                    .map_err(|e| ServiceError::Handler(e.to_string()))?;
            }
            None => {
                self.jawncode.remove_program(key);
            }
        }
        Ok(())
    }

    /// Whether the in-memory retrieval store has been built from the durable
    /// collection since open (lazy: false until the first retrieval use).
    pub fn retrieval_loaded(&self) -> bool {
        self.retrieval_loaded
    }

    /// Build the in-memory retrieval store on first use instead of at open,
    /// so opening a database with a large retrieval corpus and serving
    /// status or non-retrieval work does not pay the rebuild.
    fn ensure_retrieval_loaded(&mut self) {
        if !self.retrieval_loaded {
            self.load_retrieval_index();
            self.retrieval_loaded = true;
        }
    }

    /// Rebuild the native retrieval store from the durable
    /// `retrieval_index` collection rows (run on first retrieval use). Old
    /// databases that only carry the legacy `retrieval_index_meta` manifest
    /// row still load from that manifest when the collection is empty.
    fn load_retrieval_index(&mut self) {
        let rows = self.store.scan_table(RETRIEVAL_INDEX);
        if !rows.is_empty() {
            for (_key, bytes) in rows {
                if let Ok(text) = String::from_utf8(bytes) {
                    let _ = self.retrieval.upsert_json_line(text.trim());
                }
            }
            return;
        }
        let mut txn = self.store.begin(Isolation::Snapshot);
        if let Some(bytes) = self.store.get(&mut txn, RETRIEVAL_META, RETRIEVAL_MANIFEST_KEY) {
            if let Ok(text) = String::from_utf8(bytes) {
                for line in text.lines() {
                    if line.trim().is_empty() {
                        continue;
                    }
                    let _ = self.retrieval.upsert_json_line(line);
                }
            }
        }
    }

    /// Keep the native retrieval store in step with a committed
    /// `retrieval_index` row (the change-feed Put/Delete).
    fn apply_retrieval_commit(
        &mut self,
        key: &str,
        value: Option<&[u8]>,
    ) -> Result<(), ServiceError> {
        self.ensure_retrieval_loaded();
        match value {
            Some(bytes) => {
                let text = std::str::from_utf8(bytes)
                    .map_err(|_| bad("retrieval_index row is not UTF-8 JSONL"))?;
                self.retrieval.upsert_json_line(text)?;
            }
            None => {
                self.retrieval.remove(key);
            }
        }
        Ok(())
    }

    /// Keep the capability registry and native index in step with a committed
    /// `jawncode_index` row (the change-feed Put/Delete).
    fn apply_jawncode_commit(
        &mut self,
        key: &str,
        value: Option<&[u8]>,
    ) -> Result<(), ServiceError> {
        match value {
            Some(bytes) => {
                let text = std::str::from_utf8(bytes)
                    .map_err(|_| bad("jawncode_index row is not UTF-8 JSONL"))?;
                self.jawncode
                    .apply_jsonl_native(text, &mut self.jawncode_fts)
                    .map_err(|e| ServiceError::Handler(e.to_string()))?;
            }
            None => {
                self.jawncode.remove_native(key, &mut self.jawncode_fts);
            }
        }
        Ok(())
    }

    /// Seed the native jawncode index from registry source text (the
    /// `perl/gb` registry spelling); returns the compiled capability count.
    pub fn jawncode_add_source(&mut self, source: &str) -> Result<usize, ServiceError> {
        let count = self
            .jawncode
            .add_source(source)
            .map_err(|e| ServiceError::Handler(e.to_string()))?;
        self.jawncode.sync_native(&mut self.jawncode_fts);
        Ok(count)
    }

    /// Import a JSONL batch of capability rows (the change-feed/emitter
    /// spelling) into the registry and the native FTS/vector index.
    pub fn jawncode_apply_jsonl(&mut self, text: &str) -> Result<usize, ServiceError> {
        self.jawncode
            .apply_jsonl_native(text, &mut self.jawncode_fts)
            .map_err(|e| ServiceError::Handler(e.to_string()))
    }

    /// Remove a capability from the registry and the native index.
    pub fn jawncode_remove(&mut self, name: &str) -> bool {
        self.jawncode.remove_native(name, &mut self.jawncode_fts)
    }

    /// The service-boundary capability index (read-only).
    pub fn jawncode_index(&self) -> &crate::jawncode::JawncodeIndex {
        &self.jawncode
    }

    /// Upsert one native retrieval row as its own `retrieval_index` collection
    /// row (no manifest rewrite, so the transaction stays one page).
    pub fn retrieval_upsert_line(&mut self, line: &str) -> Result<(), ServiceError> {
        let doc = crate::retrieval::RetrievalDoc::from_json_line(line)?;
        self.ensure_retrieval_loaded();
        let key = doc.key();
        let mut txn = self.store.begin(Isolation::Snapshot);
        self.store
            .put(&mut txn, RETRIEVAL_INDEX, &key, line.as_bytes().to_vec());
        self.store.commit_txn(txn).map_err(map_durable)?;
        self.retrieval.upsert(doc);
        Ok(())
    }

    /// Remove one native retrieval row by its `index:pointer` key.
    pub fn retrieval_remove(&mut self, key: &str) -> bool {
        self.ensure_retrieval_loaded();
        let removed = self.retrieval.remove(key);
        if removed {
            let mut txn = self.store.begin(Isolation::Snapshot);
            self.store.delete(&mut txn, RETRIEVAL_INDEX, key);
            let _ = self.store.commit_txn(txn);
        }
        removed
    }

    /// Import a batch of native retrieval rows: every line is validated
    /// first (a malformed row refuses the whole batch with nothing written),
    /// then rows are packed together into as few durable pages as fit the
    /// page payload — one commit (one page) per packed group instead of one
    /// page per row. The in-memory store updates only after each page commit.
    pub fn retrieval_import_lines(
        &mut self,
        lines: &[String],
    ) -> Result<crate::retrieval_wire::RetrievalImportReply, ServiceError> {
        let parsed = parse_retrieval_import_lines(lines)?;
        if parsed.is_empty() {
            return Ok(crate::retrieval_wire::RetrievalImportReply {
                imported: 0,
                pages: 0,
                last_commit: self.store.last_commit(),
            });
        }
        self.ensure_retrieval_loaded();
        let budget = retrieval_import_page_budget(self.store.storage().options().page_size);
        let mut imported = 0u32;
        let mut pages = 0u32;
        let mut last_commit = self.store.last_commit();
        let mut at = 0usize;
        while at < parsed.len() {
            let start = at;
            let mut bytes = 0usize;
            let mut txn = self.store.begin(Isolation::Snapshot);
            while at < parsed.len() {
                let (key, _, line) = &parsed[at];
                let cost = retrieval_import_row_cost(key, line);
                if at > start && bytes + cost > budget {
                    break;
                }
                self.store.put(&mut txn, RETRIEVAL_INDEX, key, line.clone());
                bytes += cost;
                at += 1;
            }
            let id = self.store.commit_txn(txn).map_err(map_durable)?;
            imported += (at - start) as u32;
            pages += 1;
            last_commit = id;
            for (_, doc, _) in &parsed[start..at] {
                self.retrieval.upsert(doc.clone());
            }
        }
        Ok(crate::retrieval_wire::RetrievalImportReply {
            imported,
            pages,
            last_commit,
        })
    }

    /// The native retrieval store (lazily builds from the durable collection
    /// on first access).
    pub fn retrieval_index(&mut self) -> &RetrievalStore {
        self.ensure_retrieval_loaded();
        &self.retrieval
    }

    /// The underlying durable store (mutable).
    pub fn store_mut(&mut self) -> &mut DurableTxnStore {
        &mut self.store
    }

    /// Consume the handler and return the store.
    pub fn into_store(self) -> DurableTxnStore {
        self.store
    }

    /// Requests served on this handler.
    pub fn queries(&self) -> u64 {
        self.queries
    }

    /// Commits applied on this handler.
    pub fn commits(&self) -> u64 {
        self.commits
    }

    /// Flush dirty pages and recycle the WAL.
    pub fn checkpoint(&mut self) -> Result<(), DurableError> {
        self.store.checkpoint()
    }

    /// Resize the live page cache (the daemon passes the adaptive policy's
    /// `cache_bytes`; clean pages are evicted LRU, dirty pages checkpoint on
    /// over-cap).
    pub fn set_cache_limit_bytes(&self, limit_bytes: usize) {
        self.store.storage().set_cache_limit_bytes(limit_bytes);
    }

    /// The live page-cache counters (hits/misses/evictions/capacity).
    pub fn cache_stats(&self) -> jawnql_storage::CacheStats {
        self.store.storage().cache_stats()
    }

    /// Idle checkpoint trigger (decision 17): checkpoint only when the last
    /// commit is stale and dirty batches exist.
    pub fn maybe_checkpoint(&mut self, now_ms: u64) -> Result<bool, DurableError> {
        self.store.maybe_checkpoint(now_ms)
    }
}

impl DurableHandler {
    fn pending_key(queue: &str) -> String {
        format!("pending:{queue}")
    }

    /// Enqueue one Minion job in the durable encrypted store.
    pub fn enqueue_job(&mut self, req: &crate::queue::EnqueueRequest) -> Result<u64, ServiceError> {
        let mut attempts = 0u32;
        loop {
            let mut txn = self.store.begin(Isolation::Snapshot);
            let seq = self
                .store
                .get(&mut txn, QUEUE_META, "seq")
                .and_then(|b| decode_seq(&b))
                .unwrap_or(0);
            let id = seq + 1;
            self.store
                .put(&mut txn, QUEUE_META, "seq", id.to_le_bytes().to_vec());
            let job = crate::queue::Job {
                id,
                queue: req.queue.clone(),
                task: req.task.clone(),
                args: req.args.clone(),
                retries: req.retries,
                attempts: 0,
            };
            self.store.put(
                &mut txn,
                QUEUE_JOBS,
                &id.to_string(),
                crate::queue::encode_job(&job),
            );
            let key = Self::pending_key(&req.queue);
            let mut pending = self
                .store
                .get(&mut txn, QUEUE_META, &key)
                .map(|b| crate::queue::decode_id_list(&b))
                .unwrap_or_default();
            pending.push(id);
            self.store
                .put(&mut txn, QUEUE_META, &key, crate::queue::encode_id_list(&pending));
            match self.store.commit_txn(txn) {
                Ok(_) => return Ok(id),
                Err(e) if e.is_conflict() && attempts < 8 => {
                    attempts += 1;
                    continue;
                }
                Err(e) => return Err(map_durable(e)),
            }
        }
    }

    /// Reserve the oldest pending job from `queue`.
    pub fn dequeue_job(&mut self, queue: &str) -> Result<Option<crate::queue::Job>, ServiceError> {
        let key = Self::pending_key(queue);
        let mut attempts = 0u32;
        loop {
            let mut txn = self.store.begin(Isolation::Snapshot);
            let mut pending = self
                .store
                .get(&mut txn, QUEUE_META, &key)
                .map(|b| crate::queue::decode_id_list(&b))
                .unwrap_or_default();
            if pending.is_empty() {
                return Ok(None);
            }
            let id = pending.remove(0);
            let job_bytes = self.store.get(&mut txn, QUEUE_JOBS, &id.to_string());
            let Some(job_bytes) = job_bytes else {
                self.store
                    .put(&mut txn, QUEUE_META, &key, crate::queue::encode_id_list(&pending));
                match self.store.commit_txn(txn) {
                    Ok(_) => continue,
                    Err(e) if e.is_conflict() && attempts < 8 => {
                        attempts += 1;
                        continue;
                    }
                    Err(e) => return Err(map_durable(e)),
                }
            };
            let mut job = crate::queue::decode_job(&job_bytes)?;
            job.attempts = job.attempts.saturating_add(1);
            self.store.put(
                &mut txn,
                QUEUE_JOBS,
                &id.to_string(),
                crate::queue::encode_job(&job),
            );
            self.store
                .put(&mut txn, QUEUE_META, &key, crate::queue::encode_id_list(&pending));
            match self.store.commit_txn(txn) {
                Ok(_) => return Ok(Some(job)),
                Err(e) if e.is_conflict() && attempts < 8 => {
                    attempts += 1;
                    continue;
                }
                Err(e) => return Err(map_durable(e)),
            }
        }
    }

    /// Record an assistant/worker heartbeat. The first record for a worker
    /// also joins the distinct-worker count and the reset name list, so
    /// `stats` can report assistants and `reset` can delete their rows.
    pub fn assistant_record(
        &mut self,
        req: &crate::queue::AssistantRequest,
    ) -> Result<(), ServiceError> {
        let mut attempts = 0u32;
        loop {
            let mut txn = self.store.begin(Isolation::Snapshot);
            let known = self.store.get(&mut txn, QUEUE_ASSISTANTS, &req.worker).is_some();
            self.store.put(
                &mut txn,
                QUEUE_ASSISTANTS,
                &req.worker,
                crate::queue::encode_assistant(req),
            );
            if !known {
                let count = self
                    .store
                    .get(&mut txn, QUEUE_META, "assistants_n")
                    .and_then(|b| decode_seq(&b))
                    .unwrap_or(0);
                self.store.put(
                    &mut txn,
                    QUEUE_META,
                    "assistants_n",
                    (count + 1).to_le_bytes().to_vec(),
                );
                let mut names = self
                    .store
                    .get(&mut txn, QUEUE_META, "assistants_list")
                    .map(|b| decode_name_list(&b))
                    .unwrap_or_default();
                names.push(req.worker.clone());
                self.store.put(
                    &mut txn,
                    QUEUE_META,
                    "assistants_list",
                    encode_name_list(&names),
                );
            }
            match self.store.commit_txn(txn) {
                Ok(_) => return Ok(()),
                Err(e) if e.is_conflict() && attempts < 8 => {
                    attempts += 1;
                    continue;
                }
                Err(e) => return Err(map_durable(e)),
            }
        }
    }

    /// Acknowledge or fail a job (failure requeues while the retry budget lasts).
    pub fn finish_job(&mut self, req: &crate::queue::FinishRequest) -> Result<(), ServiceError> {
        let mut attempts = 0u32;
        loop {
            let mut txn = self.store.begin(Isolation::Snapshot);
            let key = req.id.to_string();
            let job_bytes = self.store.get(&mut txn, QUEUE_JOBS, &key);
            let Some(job_bytes) = job_bytes else {
                return Ok(());
            };
            let job = crate::queue::decode_job(&job_bytes)?;
            if req.ok || job.attempts > job.retries {
                self.store.delete(&mut txn, QUEUE_JOBS, &key);
            } else {
                // Keep the job record for the retry; only the pending list moves.
                let pkey = Self::pending_key(&job.queue);
                let mut pending = self
                    .store
                    .get(&mut txn, QUEUE_META, &pkey)
                    .map(|b| crate::queue::decode_id_list(&b))
                    .unwrap_or_default();
                pending.push(job.id);
                self.store
                    .put(&mut txn, QUEUE_META, &pkey, crate::queue::encode_id_list(&pending));
            }
            match self.store.commit_txn(txn) {
                Ok(_) => return Ok(()),
                Err(e) if e.is_conflict() && attempts < 8 => {
                    attempts += 1;
                    continue;
                }
                Err(e) => return Err(map_durable(e)),
            }
        }
    }

    /// Every stored job newest-first with its pending flag, plus the id
    /// sequence. Jobs are addressed 1..=seq, so the snapshot walks that
    /// range and skips ids whose record is gone (finished jobs).
    fn collect_jobs(
        &self,
        txn: &mut jawnql_txn::Transaction<Vec<u8>>,
    ) -> Result<(u64, Vec<crate::queue::ListedJob>), ServiceError> {
        let seq = self
            .store
            .get(txn, QUEUE_META, "seq")
            .and_then(|b| decode_seq(&b))
            .unwrap_or(0);
        let mut pending_by_queue: BTreeMap<String, Vec<u64>> = BTreeMap::new();
        let mut jobs = Vec::new();
        for id in (1..=seq).rev() {
            let Some(job_bytes) = self.store.get(txn, QUEUE_JOBS, &id.to_string()) else {
                continue;
            };
            let job = crate::queue::decode_job(&job_bytes)?;
            let pending_ids = pending_by_queue
                .entry(job.queue.clone())
                .or_insert_with(|| {
                    self.store
                        .get(txn, QUEUE_META, &Self::pending_key(&job.queue))
                        .map(|b| crate::queue::decode_id_list(&b))
                        .unwrap_or_default()
                });
            let pending = pending_ids.contains(&id);
            jobs.push(crate::queue::ListedJob { job, pending });
        }
        Ok((seq, jobs))
    }

    fn listed_matches(
        listed: &crate::queue::ListedJob,
        req: &crate::queue::ListJobsRequest,
    ) -> bool {
        let job = &listed.job;
        (req.queue.is_empty() || job.queue == req.queue)
            && (req.task.is_empty() || job.task == req.task)
            && (req.before == 0 || job.id < req.before)
            && match req.state.as_str() {
                "" => true,
                "inactive" => listed.pending,
                "active" => !listed.pending,
                _ => false,
            }
    }

    /// One page of the job list, newest id first (see `ListJobsRequest`);
    /// returns the total number of matches before pagination.
    pub fn list_jobs(
        &mut self,
        req: &crate::queue::ListJobsRequest,
    ) -> Result<(u64, Vec<crate::queue::ListedJob>), ServiceError> {
        let mut txn = self.store.begin(Isolation::Snapshot);
        let (_seq, jobs) = self.collect_jobs(&mut txn)?;
        let mut matched: Vec<crate::queue::ListedJob> = jobs
            .into_iter()
            .filter(|listed| Self::listed_matches(listed, req))
            .collect();
        let total = matched.len() as u64;
        let offset = req.offset as usize;
        if offset >= matched.len() {
            matched.clear();
        } else if req.limit > 0 {
            matched.truncate(offset.saturating_add(req.limit as usize));
            matched.drain(..offset);
        } else {
            matched.drain(..offset);
        }
        Ok((total, matched))
    }

    /// Queue statistics over the stored jobs.
    pub fn queue_stats(&mut self) -> Result<crate::queue::StatsReply, ServiceError> {
        let mut txn = self.store.begin(Isolation::Snapshot);
        let (seq, jobs) = self.collect_jobs(&mut txn)?;
        let pending = jobs.iter().filter(|l| l.pending).count() as u64;
        let total = jobs.len() as u64;
        let assistants = self
            .store
            .get(&mut txn, QUEUE_META, "assistants_n")
            .and_then(|b| decode_seq(&b))
            .unwrap_or(0);
        Ok(crate::queue::StatsReply {
            enqueued: seq,
            pending,
            active: total - pending,
            total,
            assistants,
        })
    }

    /// Retry one job: requeue it (installing a new budget/queue when given)
    /// when its used retries (`attempts - 1`, floored at 0) agree with the
    /// request. Returns false for a missing job or a retries mismatch.
    pub fn retry_job(
        &mut self,
        req: &crate::queue::RetryJobRequest,
    ) -> Result<bool, ServiceError> {
        let mut attempts = 0u32;
        loop {
            let mut txn = self.store.begin(Isolation::Snapshot);
            let key = req.id.to_string();
            let job_bytes = self.store.get(&mut txn, QUEUE_JOBS, &key);
            let Some(job_bytes) = job_bytes else {
                return Ok(false);
            };
            let mut job = crate::queue::decode_job(&job_bytes)?;
            if job.attempts.saturating_sub(1) != req.retries {
                return Ok(false);
            }
            if let Some(budget) = req.attempts {
                job.retries = budget;
            }
            let old_queue = job.queue.clone();
            if !req.queue.is_empty() {
                job.queue = req.queue.clone();
            }
            // Leave every pending list, then wait at the tail of the
            // (possibly new) queue's list.
            for queue in [&old_queue, &job.queue] {
                let pkey = Self::pending_key(queue);
                let mut pending = self
                    .store
                    .get(&mut txn, QUEUE_META, &pkey)
                    .map(|b| crate::queue::decode_id_list(&b))
                    .unwrap_or_default();
                pending.retain(|&id| id != req.id);
                self.store.put(&mut txn, QUEUE_META, &pkey, crate::queue::encode_id_list(&pending));
            }
            let pkey = Self::pending_key(&job.queue);
            let mut pending = self
                .store
                .get(&mut txn, QUEUE_META, &pkey)
                .map(|b| crate::queue::decode_id_list(&b))
                .unwrap_or_default();
            pending.push(req.id);
            self.store.put(&mut txn, QUEUE_META, &pkey, crate::queue::encode_id_list(&pending));
            self.store.put(&mut txn, QUEUE_JOBS, &key, crate::queue::encode_job(&job));
            match self.store.commit_txn(txn) {
                Ok(_) => return Ok(true),
                Err(e) if e.is_conflict() && attempts < 8 => {
                    attempts += 1;
                    continue;
                }
                Err(e) => return Err(map_durable(e)),
            }
        }
    }

    /// Drop every job, pending list and assistant record; ids restart at 1.
    pub fn reset_queue(&mut self) -> Result<(), ServiceError> {
        let mut attempts = 0u32;
        loop {
            let mut txn = self.store.begin(Isolation::Snapshot);
            let (seq, jobs) = self.collect_jobs(&mut txn)?;
            for id in 1..=seq {
                self.store.delete(&mut txn, QUEUE_JOBS, &id.to_string());
            }
            let mut queues: Vec<String> = Vec::new();
            for listed in &jobs {
                if !queues.contains(&listed.job.queue) {
                    queues.push(listed.job.queue.clone());
                }
            }
            for queue in &queues {
                self.store.delete(&mut txn, QUEUE_META, &Self::pending_key(queue));
            }
            let names = self
                .store
                .get(&mut txn, QUEUE_META, "assistants_list")
                .map(|b| decode_name_list(&b))
                .unwrap_or_default();
            for name in &names {
                self.store.delete(&mut txn, QUEUE_ASSISTANTS, name);
            }
            for meta_key in ["seq", "assistants_n", "assistants_list"] {
                self.store.delete(&mut txn, QUEUE_META, meta_key);
            }
            match self.store.commit_txn(txn) {
                Ok(_) => return Ok(()),
                Err(e) if e.is_conflict() && attempts < 8 => {
                    attempts += 1;
                    continue;
                }
                Err(e) => return Err(map_durable(e)),
            }
        }
    }
}

impl ServiceHandler for DurableHandler {
    fn query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        match decode_request(payload)? {
            Request::Get { table, key } => {
                let mut txn = self.store.begin(Isolation::Snapshot);
                let value = self.store.get(&mut txn, &table, &key);
                self.queries += 1;
                Ok(encode_value(value.as_deref()))
            }
            _ => Err(bad("a query body must be a get")),
        }
    }

    fn jawncode(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        jawncode_body(&self.jawncode, &self.jawncode_fts, payload)
    }

    fn retrieval(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        self.ensure_retrieval_loaded();
        if crate::retrieval_wire::retrieval_op(payload)?
            == crate::retrieval_wire::RETRIEVAL_IMPORT
        {
            let lines = crate::retrieval_wire::decode_retrieval_import(payload)?;
            let reply = self.retrieval_import_lines(&lines)?;
            return Ok(crate::retrieval_wire::encode_retrieval_import_reply(&reply));
        }
        retrieval_search_body(&self.retrieval, payload)
    }

    fn commit(&mut self, payload: &[u8]) -> Result<u64, ServiceError> {
        let (table, key, value) = match decode_request(payload)? {
            Request::Put { table, key, value } => (table, key, Some(value)),
            Request::Delete { table, key } => (table, key, None),
            _ => return Err(bad("a commit body must be a put or delete")),
        };
        if table == RETRIEVAL_INDEX {
            // Validate the retrieval row before it lands so a malformed row
            // never commits; the in-memory store updates only after the
            // durable commit succeeds.
            if let Some(bytes) = value.as_deref() {
                let text = std::str::from_utf8(bytes)
                    .map_err(|_| bad("retrieval_index row is not UTF-8 JSONL"))?;
                crate::retrieval::RetrievalDoc::from_json_line(text)?;
            }
        }
        let mut txn = self.store.begin(Isolation::Snapshot);
        match &value {
            Some(value) => self.store.put(&mut txn, &table, &key, value.clone()),
            None => self.store.delete(&mut txn, &table, &key),
        }
        if table == JAWNCODE_INDEX {
            self.apply_jawncode_commit(&key, value.as_deref())?;
            let manifest = jawncode_manifest_jsonl(&self.jawncode);
            self.store
                .put(&mut txn, JAWNCODE_META, JAWNCODE_MANIFEST_KEY, manifest.into_bytes());
        }
        if table == JAWNCODE_PROGRAMS {
            self.apply_jawncode_program_commit(&key, value.as_deref())?;
            let manifest = self.jawncode.programs_manifest();
            self.store.put(
                &mut txn,
                JAWNCODE_PROGRAMS_META,
                JAWNCODE_MANIFEST_KEY,
                manifest.into_bytes(),
            );
        }
        let id: CommitId = self.store.commit_txn(txn).map_err(map_durable)?;
        self.commits += 1;
        if table == RETRIEVAL_INDEX {
            // The row itself is the durable copy in the `retrieval_index`
            // collection; a reopen scans the collection instead of a manifest,
            // so the transaction stays one page however many rows exist.
            self.apply_retrieval_commit(&key, value.as_deref())?;
        }
        self.row_changes.push(crate::RowChange { table, key, value });
        Ok(id)
    }

    fn take_row_changes(&mut self) -> Vec<crate::RowChange> {
        std::mem::take(&mut self.row_changes)
    }

    fn handler_status(&self) -> HandlerStatus {
        let metrics = self.store.metrics();
        let cache = self.store.storage().cache_stats();
        HandlerStatus {
            wal_bytes: 0,
            cache_hits: cache.hits,
            cache_misses: cache.misses,
            fsyncs: metrics.fsyncs,
            wakeups: metrics.batches,
        }
    }

    fn set_cache_limit(&self, limit_bytes: usize) {
        self.set_cache_limit_bytes(limit_bytes);
    }

    fn backup(&mut self, dest: &str) -> Result<Vec<u8>, ServiceError> {
        let report = self
            .store
            .storage()
            .backup(Path::new(dest))
            .map_err(map_storage)?;
        Ok(encode_backup_report(
            report.pages,
            report.bytes,
            report.snapshot_seq,
        ))
    }

    fn restore(&mut self, src: &str, dest: &str) -> Result<Vec<u8>, ServiceError> {
        if Path::new(dest) == self.store.storage().path() {
            return Err(ServiceError::Handler(
                "SVC_RESTORE_LIVE_DB: restore to a new path; the live database is open"
                    .to_string(),
            ));
        }
        let report =
            jawnql_storage::Store::restore(Path::new(src), Path::new(dest), self.house_key.as_bytes())
                .map_err(map_storage)?;
        Ok(encode_restore_report(
            report.pages,
            report.bytes,
            report.verified,
        ))
    }

    fn queue(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let op = payload
            .first()
            .copied()
            .ok_or_else(|| bad("empty queue body"))?;
        match op {
            crate::queue::QUEUE_ENQUEUE => {
                let req = crate::queue::decode_enqueue(payload)?;
                let id = self.enqueue_job(&req)?;
                Ok(crate::queue::encode_enqueue_reply(id))
            }
            crate::queue::QUEUE_DEQUEUE => {
                let queue = crate::queue::decode_dequeue(payload)?;
                let job = self.dequeue_job(&queue)?;
                Ok(crate::queue::encode_dequeue_reply(job.as_ref()))
            }
            crate::queue::QUEUE_ASSISTANT => {
                let req = crate::queue::decode_assistant(payload)?;
                self.assistant_record(&req)?;
                Ok(crate::queue::ok_reply())
            }
            crate::queue::QUEUE_FINISH => {
                let req = crate::queue::decode_finish(payload)?;
                self.finish_job(&req)?;
                Ok(crate::queue::ok_reply())
            }
            crate::queue::QUEUE_LIST_JOBS => {
                let req = crate::queue::decode_list_jobs(payload)?;
                let (total, jobs) = self.list_jobs(&req)?;
                Ok(crate::queue::encode_list_jobs_reply(total, &jobs))
            }
            crate::queue::QUEUE_STATS => {
                let stats = self.queue_stats()?;
                Ok(crate::queue::encode_stats_reply(&stats))
            }
            crate::queue::QUEUE_RETRY_JOB => {
                let req = crate::queue::decode_retry_job(payload)?;
                let ok = self.retry_job(&req)?;
                Ok(vec![if ok { 1 } else { 0 }])
            }
            crate::queue::QUEUE_RESET => {
                if crate::queue::decode_reset(payload)? {
                    self.reset_queue()?;
                    Ok(crate::queue::ok_reply())
                } else {
                    Err(ServiceError::Unsupported(
                        "scoped queue reset (locks/workers) is caller-local".to_string(),
                    ))
                }
            }
            other => Err(bad(format!("unknown queue op {other}"))),
        }
    }

    fn ir_query(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
        let plan_bytes = crate::ir_query::decode_ir_plan_bytes(payload)?;
        let json: serde_json::Value = serde_json::from_slice(&plan_bytes)
            .map_err(|e| ServiceError::BadFrame(format!("IR plan is not valid JSON: {e}")))?;
        // BEGIN tx hook (job 00001354, Curie) - transaction control plans.
        let tx_key = crate::ir_query::plan_tx(&json);
        if let Some(control) = crate::ir_query::tx_control_from_json(&json)? {
            return self.tx_control(control);
        }
        // END tx hook (job 00001354, Curie)
        if let Some(plan) = crate::ir_query::write_plan_from_json(&json)? {
            let table = crate::ir_query::write_plan_table(&plan).to_string();
            let current = self.store.scan_table(&table);
            // BEGIN tx hook (job 00001354, Curie): a write inside an open
            // transaction computes against the staged overlay and is staged.
            let current = match tx_key.as_ref().and_then(|k| self.txs.get(k)) {
                Some(tx) => tx.overlay(&table, current),
                None => current,
            };
            let changes = crate::ir_query::plan_write_changes(&plan, &current)?;
            let affected = changes.len() as u64;
            if let Some(tx) = tx_key.as_ref().and_then(|k| self.txs.get_mut(k)) {
                tx.changes.extend(changes);
                return Ok(crate::ir_query::write_reply_json(affected).into_bytes());
            }
            // END tx hook (job 00001354, Curie)
            if affected > 0 {
                let mut txn = self.store.begin(Isolation::Snapshot);
                for change in changes {
                    match change {
                        crate::ir_query::WriteChange::Put { table, key, value } => {
                            self.store.put(&mut txn, &table, &key, value.clone());
                            self.row_changes.push(crate::RowChange {
                                table,
                                key,
                                value: Some(value),
                            });
                        }
                        crate::ir_query::WriteChange::Delete { table, key } => {
                            self.store.delete(&mut txn, &table, &key);
                            self.row_changes.push(crate::RowChange {
                                table,
                                key,
                                value: None,
                            });
                        }
                    }
                }
                self.store.commit_txn(txn).map_err(map_durable)?;
            }
            return Ok(crate::ir_query::write_reply_json(affected).into_bytes());
        }
        let store = &self.store;
        // BEGIN tx hook (job 00001354, Curie): a read sees the staged overlay.
        let tx = tx_key.as_ref().and_then(|k| self.txs.get(k));
        // END tx hook (job 00001354, Curie)
        crate::ir_query::execute_ir_body(payload, |table| {
            // BEGIN tx hook (job 00001354, Curie)
            let rows = store.scan_table(table);
            let rows = match tx {
                Some(tx) => tx.overlay(table, rows),
                None => rows,
            };
            // END tx hook (job 00001354, Curie)
            crate::ir_query::maybe_cold_rows(table, rows)
        })
    }

}

impl DurableHandler {
    // BEGIN tx hook (job 00001354, Curie): begin/commit/rollback of the staged
    // transaction. One transaction is open per handler at a time; a commit
    // applies every staged change in one durable transaction and a rollback
    // drops the buffer (nothing was written before the commit).
    fn tx_control(&mut self, control: crate::ir_query::TxControl) -> Result<Vec<u8>, ServiceError> {
        match control {
            crate::ir_query::TxControl::Begin => {
                let Some(token) = crate::ir_query::mint_tx_token() else {
                    return Err(ServiceError::Handler(
                        "SVC_NO_TX_TOKEN: the OS random source is unavailable".to_string(),
                    ));
                };
                self.txs
                    .insert(token.clone(), crate::ir_query::StagedTx::new(token.clone()));
                Ok(crate::ir_query::write_tx_reply_json("begin", &token, 0).into_bytes())
            }
            crate::ir_query::TxControl::Commit { tx } => {
                let Some(staged) = self.txs.remove(&tx) else {
                    return Err(ServiceError::Handler(format!(
                        "SVC_NO_TX: no open transaction to commit (token {tx})"
                    )));
                };
                let affected = staged.changes.len() as u64;
                if affected > 0 {
                    let mut txn = self.store.begin(Isolation::Snapshot);
                    for change in &staged.changes {
                        match change {
                            crate::ir_query::WriteChange::Put { table, key, value } => {
                                self.store.put(&mut txn, table, key, value.clone());
                                self.row_changes.push(crate::RowChange {
                                    table: table.clone(),
                                    key: key.clone(),
                                    value: Some(value.clone()),
                                });
                            }
                            crate::ir_query::WriteChange::Delete { table, key } => {
                                self.store.delete(&mut txn, table, key);
                                self.row_changes.push(crate::RowChange {
                                    table: table.clone(),
                                    key: key.clone(),
                                    value: None,
                                });
                            }
                        }
                    }
                    self.store.commit_txn(txn).map_err(map_durable)?;
                    self.commits += 1;
                }
                Ok(crate::ir_query::write_tx_reply_json("commit", &tx, affected).into_bytes())
            }
            crate::ir_query::TxControl::Rollback { tx } => {
                let Some(_staged) = self.txs.remove(&tx) else {
                    return Err(ServiceError::Handler(format!(
                        "SVC_NO_TX: no open transaction to roll back (token {tx})"
                    )));
                };
                Ok(crate::ir_query::write_tx_reply_json("rollback", &tx, 0).into_bytes())
            }
        }
    }
    // END tx hook (job 00001354, Curie)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        authenticated_body, encode_hello, Frame, Opcode, ServiceCore, TOKEN_LEN,
    };
    use std::fs;
    use std::sync::atomic::{AtomicU32, Ordering};

    fn temp_path(tag: &str) -> std::path::PathBuf {
        static COUNTER: AtomicU32 = AtomicU32::new(0);
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        std::env::temp_dir().join(format!(
            "jawnql-service-{tag}-{}-{n}.jql",
            std::process::id()
        ))
    }

    fn hello<H: ServiceHandler>(core: &mut ServiceCore<H>) -> (u64, [u8; TOKEN_LEN]) {
        let reply = core
            .handle(&Frame::new(Opcode::Hello, 1, encode_hello("test")))
            .unwrap();
        let session = u64::from_le_bytes(reply.payload[0..8].try_into().unwrap());
        let mut token = [0u8; TOKEN_LEN];
        token.copy_from_slice(&reply.payload[8..8 + TOKEN_LEN]);
        (session, token)
    }

    #[test]
    fn bodies_round_trip_and_reject_malformed() {
        let get = encode_get("people", "p1");
        assert_eq!(
            decode_request(&get).unwrap(),
            Request::Get { table: "people".into(), key: "p1".into() }
        );
        let put = encode_put("people", "p1", b"name");
        assert_eq!(
            decode_request(&put).unwrap(),
            Request::Put { table: "people".into(), key: "p1".into(), value: b"name".to_vec() }
        );
        let del = encode_delete("people", "p1");
        assert_eq!(
            decode_request(&del).unwrap(),
            Request::Delete { table: "people".into(), key: "p1".into() }
        );
        assert_eq!(decode_request(&[9]).unwrap_err().code(), "SVC_BAD_FRAME");
        assert_eq!(decode_request(&get[..get.len() - 1]).unwrap_err().code(), "SVC_BAD_FRAME");
        let mut trailing = get.clone();
        trailing.push(0);
        assert!(decode_request(&trailing).is_err());

        let reply = encode_value(Some(b"v"));
        assert_eq!(decode_value(&reply).unwrap(), Some(b"v".to_vec()));
        assert_eq!(decode_value(&encode_value(None)).unwrap(), None);
        assert!(decode_value(&reply[..reply.len() - 1]).is_err());
    }

    #[test]
    fn memory_handler_serves_put_get_delete_through_the_core() {
        let mut core = ServiceCore::new(MemoryHandler::new(), 11);
        let (session, token) = hello(&mut core);

        let put = Frame::new(
            Opcode::Commit,
            2,
            authenticated_body(session, &token, &encode_put("people", "p1", b"ada")),
        );
        let reply = core.handle(&put).unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        assert_eq!(u64::from_le_bytes(reply.payload[..8].try_into().unwrap()), 1);

        let get = Frame::new(
            Opcode::Query,
            3,
            authenticated_body(session, &token, &encode_get("people", "p1")),
        );
        let reply = core.handle(&get).unwrap();
        assert_eq!(decode_value(&reply.payload).unwrap(), Some(b"ada".to_vec()));

        let del = Frame::new(
            Opcode::Commit,
            4,
            authenticated_body(session, &token, &encode_delete("people", "p1")),
        );
        assert_eq!(core.handle(&del).unwrap().opcode, Opcode::Result);

        let reply = core.handle(&get).unwrap();
        assert_eq!(decode_value(&reply.payload).unwrap(), None);
        assert_eq!(core.status().queries, 2);
        assert_eq!(core.status().commits, 2);
    }

    #[test]
    fn jawncode_opcode_serves_the_one_call_lookup_through_the_core() {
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
        let mut core = ServiceCore::new(MemoryHandler::new(), 13);
        assert_eq!(core.handler_mut().jawncode_add_source(SOURCE).unwrap(), 1);
        let (session, token) = hello(&mut core);

        let mut request = crate::jawncode_wire::JawncodeLookupRequest::new("how many threads in my inbox");
        request.surface = Some("voice".into());
        let reply = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                2,
                authenticated_body(
                    session,
                    &token,
                    &crate::jawncode_wire::encode_jawncode_lookup(&request),
                ),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        let hit = crate::jawncode_wire::decode_jawncode_reply(&reply.payload)
            .unwrap()
            .expect("a capability hit");
        assert_eq!(hit.name, "mailbox_count_threads");
        assert!(hit.canonical.contains("mailbox_count_threads"));
        assert!(!hit.ir.is_empty());

        // A filter that matches nothing answers found=0, not an error.
        let mut none = crate::jawncode_wire::JawncodeLookupRequest::new("threads");
        none.app = Some("notes".into());
        let reply = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                3,
                authenticated_body(
                    session,
                    &token,
                    &crate::jawncode_wire::encode_jawncode_lookup(&none),
                ),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        assert!(crate::jawncode_wire::decode_jawncode_reply(&reply.payload)
            .unwrap()
            .is_none());

        // The change-feed delete reaches the native index.
        assert!(core.handler_mut().jawncode_remove("mailbox_count_threads"));
        let reply = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                4,
                authenticated_body(
                    session,
                    &token,
                    &crate::jawncode_wire::encode_jawncode_lookup(&request),
                ),
            ))
            .unwrap();
        assert!(crate::jawncode_wire::decode_jawncode_reply(&reply.payload)
            .unwrap()
            .is_none());

        // An unauthenticated frame is refused before the handler runs.
        let denied = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                5,
                crate::jawncode_wire::encode_jawncode_lookup(&request),
            ))
            .unwrap();
        assert_eq!(denied.opcode, Opcode::Error);
    }

    #[test]
    fn jawncode_leaf_lookup_withholds_outside_recent_set_and_asks_hub() {
        const LEAF_SOURCE: &str = r#"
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
        let mut core = ServiceCore::new(MemoryHandler::new(), 17);
        assert_eq!(
            core.handler_mut().jawncode_add_source(LEAF_SOURCE).unwrap(),
            1
        );
        let (session, token) = hello(&mut core);
        let mut empty =
            crate::jawncode_wire::JawncodeLeafRequest::new("how many threads in my inbox");
        empty.lookup.surface = Some("voice".into());
        let reply = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                2,
                authenticated_body(
                    session,
                    &token,
                    &crate::jawncode_wire::encode_jawncode_leaf_request(&empty),
                ),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        let reply = crate::jawncode_wire::decode_jawncode_leaf_reply(&reply.payload).unwrap();
        assert!(reply.hub_asked);
        assert!(reply.withheld >= 1);
        assert!(reply.lookup.is_none());
        let mut held =
            crate::jawncode_wire::JawncodeLeafRequest::new("how many threads in my inbox");
        held.lookup.surface = Some("voice".into());
        held.recent = vec!["mailbox_count_threads".to_string()];
        let reply = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                3,
                authenticated_body(
                    session,
                    &token,
                    &crate::jawncode_wire::encode_jawncode_leaf_request(&held),
                ),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        let reply = crate::jawncode_wire::decode_jawncode_leaf_reply(&reply.payload).unwrap();
        assert!(!reply.hub_asked);
        assert_eq!(reply.withheld, 0);
        assert_eq!(
            reply.lookup.expect("a recent hit").name,
            "mailbox_count_threads"
        );
    }

    #[test]
    fn jawncode_commit_puts_and_deletes_drive_the_memory_handler_index() {
        const SOURCE: &str = r#"
(define-capability (notes_search)
  (words "search notes by text")
  (desc "search notes by text")
  (effect :read)
  (group :records)
  (route "/manager/notes/search")
  (method "get")
  (surfaces :voice :guide)
  (returns "matching notes")
  (does (app "notes" "search" (query $query)))
  (slots (query string "the words" required "what to search for"))
)
"#;
        let line = jawnql_jawncode::CapabilityRegistry::from_sources(&[SOURCE])
            .unwrap()
            .get("notes_search")
            .unwrap()
            .to_json_line();
        let mut core = ServiceCore::new(MemoryHandler::new(), 29);
        let (session, token) = hello(&mut core);
        let mut request = crate::jawncode_wire::JawncodeLookupRequest::new("search notes");
        request.app = Some("notes".into());

        let put = Frame::new(
            Opcode::Commit,
            2,
            authenticated_body(
                session,
                &token,
                &encode_put(JAWNCODE_INDEX, "notes_search", line.as_bytes()),
            ),
        );
        assert_eq!(core.handle(&put).unwrap().opcode, Opcode::Result);
        let reply = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                3,
                authenticated_body(
                    session,
                    &token,
                    &crate::jawncode_wire::encode_jawncode_lookup(&request),
                ),
            ))
            .unwrap();
        let hit = crate::jawncode_wire::decode_jawncode_reply(&reply.payload)
            .unwrap()
            .expect("a hit after the change-feed put");
        assert_eq!(hit.name, "notes_search");

        let del = Frame::new(
            Opcode::Commit,
            4,
            authenticated_body(session, &token, &encode_delete(JAWNCODE_INDEX, "notes_search")),
        );
        assert_eq!(core.handle(&del).unwrap().opcode, Opcode::Result);
        let reply = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                5,
                authenticated_body(
                    session,
                    &token,
                    &crate::jawncode_wire::encode_jawncode_lookup(&request),
                ),
            ))
            .unwrap();
        assert!(crate::jawncode_wire::decode_jawncode_reply(&reply.payload)
            .unwrap()
            .is_none());
    }

    #[test]
    fn jawncode_read_and_program_ops_run_through_the_core() {
        const CAP_SOURCE: &str = r#"
(define-capability (inbox_count)
  (words "count threads in a folder")
  (desc "count threads in a folder")
  (effect :read)
  (group :comms)
  (surfaces :voice :guide)
  (does (app "email" "count" (folder $folder)))
  (slots (folder string "which folder" required "which folder"))
)
"#;
        const SOURCE: &str = r#"
(define-capability (inbox_count)
  (words "count threads in a folder")
  (desc "count threads in a folder")
  (effect :read)
  (group :comms)
  (surfaces :voice :guide)
  (does (app "email" "count" (folder $folder)))
  (slots (folder string "which folder" required "which folder"))
)
(define-capability (nope)
  (words "nope")
  (desc "an unindexed capability")
  (effect :read)
  (does (app "email" "nope"))
)
(program evening
  (let projects (call "inbox_count" (folder "inbox")))
  (optional (call "nope"))
  (fallback (call "nope") (call "inbox_count" (folder $projects)))
)
"#;
        let mut core = ServiceCore::new(MemoryHandler::new(), 31);
        let (session, token) = hello(&mut core);
        core.handler_mut().jawncode_add_source(CAP_SOURCE).unwrap();

        // Read-capability plan execution over the native index rows.
        let mut read = crate::jawncode_wire::JawncodeReadRequest::new("count threads");
        read.surface = Some("voice".into());
        let reply = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                2,
                authenticated_body(
                    session,
                    &token,
                    &crate::jawncode_wire::encode_jawncode_read(&read),
                ),
            ))
            .unwrap();
        let rows = crate::jawncode_wire::decode_jawncode_read_reply(&reply.payload).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].name, "inbox_count");
        assert!(rows[0].ir.contains("inbox_count"));

        // Program execution: let binds, optional swallows nope, fallback
        // retries after nope fails and returns inbox_count's IR.
        let program = crate::jawncode_wire::JawncodeProgramRequest {
            source: SOURCE.to_string(),
            now_ms: None,
            place: None,
            allowed: Vec::new(),
            confirmed: Vec::new(),
        };
        let reply = core
            .handle(&Frame::new(
                Opcode::Jawncode,
                3,
                authenticated_body(
                    session,
                    &token,
                    &crate::jawncode_wire::encode_jawncode_program(&program),
                ),
            ))
            .unwrap();
        let results =
            crate::jawncode_wire::decode_jawncode_program_reply(&reply.payload).unwrap();
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].name, "evening");
        assert_eq!(results[0].effect, "read");
        assert!(results[0].value.contains("inbox_count"));
        let caps: Vec<&str> = results[0]
            .calls
            .iter()
            .map(|call| call.capability.as_str())
            .collect();
        assert_eq!(caps, vec!["inbox_count", "nope", "nope", "inbox_count"]);
    }

    #[test]
    fn durable_jawncode_index_persists_change_feed_rows_and_serves_lookup_after_reopen() {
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
        let path = temp_path("jawncode-registry");
        let key = [13u8; 32];
        let line = jawnql_jawncode::CapabilityRegistry::from_sources(&[SOURCE])
            .unwrap()
            .get("mailbox_count_threads")
            .unwrap()
            .to_json_line();
        let mut request =
            crate::jawncode_wire::JawncodeLookupRequest::new("how many threads in my inbox");
        request.surface = Some("voice".into());

        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 17);
            let (session, token) = hello(&mut core);
            let put = Frame::new(
                Opcode::Commit,
                2,
                authenticated_body(
                    session,
                    &token,
                    &encode_put(JAWNCODE_INDEX, "mailbox_count_threads", line.as_bytes()),
                ),
            );
            assert_eq!(core.handle(&put).unwrap().opcode, Opcode::Result);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Jawncode,
                    3,
                    authenticated_body(
                        session,
                        &token,
                        &crate::jawncode_wire::encode_jawncode_lookup(&request),
                    ),
                ))
                .unwrap();
            let hit = crate::jawncode_wire::decode_jawncode_reply(&reply.payload)
                .unwrap()
                .expect("a hit before reopen");
            assert_eq!(hit.name, "mailbox_count_threads");
        }

        // Reopening rebuilds the registry and the native index from the
        // durable jawncode_index_meta manifest row.
        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 19);
            let (session, token) = hello(&mut core);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Jawncode,
                    2,
                    authenticated_body(
                        session,
                        &token,
                        &crate::jawncode_wire::encode_jawncode_lookup(&request),
                    ),
                ))
                .unwrap();
            let hit = crate::jawncode_wire::decode_jawncode_reply(&reply.payload)
                .unwrap()
                .expect("a hit after reopen");
            assert_eq!(hit.name, "mailbox_count_threads");

            let del = Frame::new(
                Opcode::Commit,
                3,
                authenticated_body(
                    session,
                    &token,
                    &encode_delete(JAWNCODE_INDEX, "mailbox_count_threads"),
                ),
            );
            assert_eq!(core.handle(&del).unwrap().opcode, Opcode::Result);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Jawncode,
                    4,
                    authenticated_body(
                        session,
                        &token,
                        &crate::jawncode_wire::encode_jawncode_lookup(&request),
                    ),
                ))
                .unwrap();
            assert!(crate::jawncode_wire::decode_jawncode_reply(&reply.payload)
                .unwrap()
                .is_none());
        }

        // The delete is durable: a third open has no capability.
        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 23);
            let (session, token) = hello(&mut core);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Jawncode,
                    2,
                    authenticated_body(
                        session,
                        &token,
                        &crate::jawncode_wire::encode_jawncode_lookup(&request),
                    ),
                ))
                .unwrap();
            assert!(crate::jawncode_wire::decode_jawncode_reply(&reply.payload)
                .unwrap()
                .is_none());
        }
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn jawncode_program_wire_enforces_allow_list_and_confirmation() {
        const CAP: &str = r#"
(define-capability (nudge)
  (words "nudge")
  (desc "nudge")
  (effect :write)
  (group :records)
  (does (app "clock" "nudge"))
)
"#;
        const PROG: &str = r#"
(define-capability (nudge)
  (words "nudge")
  (desc "nudge")
  (effect :write)
  (group :records)
  (does (app "clock" "nudge"))
)
(program quiet (call "nudge"))
"#;
        let mut core = ServiceCore::new(MemoryHandler::new(), 53);
        let (session, token) = hello(&mut core);
        core.handler_mut().jawncode_add_source(CAP).unwrap();
        let mut request = crate::jawncode_wire::JawncodeProgramRequest {
            source: PROG.into(),
            now_ms: None,
            place: None,
            allowed: Vec::new(),
            confirmed: Vec::new(),
        };
        let frame = |req: &crate::jawncode_wire::JawncodeProgramRequest, id: u32| {
            Frame::new(
                Opcode::Jawncode,
                id,
                authenticated_body(session, &token, &crate::jawncode_wire::encode_jawncode_program(req)),
            )
        };
        let denied = core.handle(&frame(&request, 2)).unwrap();
        assert_eq!(denied.opcode, Opcode::Error);
        assert!(String::from_utf8_lossy(&denied.payload).contains("capability_not_allowed:nudge"));
        request.allowed = vec!["nudge".into()];
        let unconfirmed = core.handle(&frame(&request, 3)).unwrap();
        assert_eq!(unconfirmed.opcode, Opcode::Error);
        assert!(String::from_utf8_lossy(&unconfirmed.payload).contains("confirmation_required:nudge"));
        request.confirmed = vec!["nudge".into()];
        let ok = core.handle(&frame(&request, 4)).unwrap();
        assert_eq!(ok.opcode, Opcode::Result);
        let results = crate::jawncode_wire::decode_jawncode_program_reply(&ok.payload).unwrap();
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].calls[0].effect, "write");
        assert!(results[0].calls[0].requires_confirmation);
    }

    #[test]
    fn durable_jawncode_programs_persist_across_reopen() {
        let path = temp_path("jawncode-programs");
        let key = [13u8; 32];
        const SRC: &str = r#"
(define-capability (inbox_count)
  (words "count threads")
  (desc "count threads")
  (effect :read)
  (group :comms)
  (slots (folder string "which folder" required "which folder"))
  (does (app "email" "count" (folder $folder)))
)
(program evening
  (every (day "20:30"))
  (let projects (call "inbox_count" (folder "inbox")))
  (call "inbox_count" (folder $projects))
)
"#;
        let compiled = jawnql_jawncode::compile_source(SRC).unwrap();
        let program_line = crate::jawncode::program_to_line(&compiled.programs[0]);
        let cap_line = jawnql_jawncode::CapabilityRegistry::from_sources(&[SRC])
            .unwrap()
            .get("inbox_count")
            .unwrap()
            .to_json_line();
        {
            let mut core = ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 41);
            let (session, token) = hello(&mut core);
            let put_cap = Frame::new(
                Opcode::Commit,
                2,
                authenticated_body(session, &token, &encode_put(JAWNCODE_INDEX, "inbox_count", cap_line.as_bytes())),
            );
            assert_eq!(core.handle(&put_cap).unwrap().opcode, Opcode::Result);
            let put_prog = Frame::new(
                Opcode::Commit,
                3,
                authenticated_body(
                    session,
                    &token,
                    &encode_put(JAWNCODE_PROGRAMS, "evening", program_line.as_bytes()),
                ),
            );
            assert_eq!(core.handle(&put_prog).unwrap().opcode, Opcode::Result);
            assert_eq!(core.handler_mut().jawncode_index().program_count(), 1);
        }
        // Reopening restores the compiled program from the durable manifest
        // and the restored program runs against the restored capability.
        {
            let mut core = ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 43);
            {
                let index = core.handler_mut().jawncode_index();
                assert_eq!(index.program_count(), 1);
                let program = index.program("evening").expect("restored program").clone();
                let run = crate::jawncode_ir::run_program(
                    &program,
                    index,
                    &jawnql_jawncode::VmContext::default(),
                )
                .unwrap();
                assert_eq!(run.calls.len(), 2);
                assert_eq!(run.calls[0].capability, "inbox_count");
                assert_eq!(run.calls[1].capability, "inbox_count");
            }
            let (session, token) = hello(&mut core);
            let del = Frame::new(
                Opcode::Commit,
                4,
                authenticated_body(session, &token, &encode_delete(JAWNCODE_PROGRAMS, "evening")),
            );
            assert_eq!(core.handle(&del).unwrap().opcode, Opcode::Result);
        }
        {
            let mut core = ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 47);
            assert_eq!(core.handler_mut().jawncode_index().program_count(), 0);
        }
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn ir_query_executes_plans_over_memory_and_durable_rows() {
        let plan = serde_json::json!({
            "plan": "limit",
            "limit": 10,
            "offset": 0,
            "input": {
                "plan": "order",
                "keys": [ { "expr": { "type": "column", "name": "id" }, "desc": 0 } ],
                "input": {
                    "plan": "project",
                    "columns": [
                        { "type": "column", "name": "id" },
                        { "type": "column", "name": "name" }
                    ],
                    "input": {
                        "plan": "filter",
                        "predicate": {
                            "type": "binary", "op": "Ge",
                            "left": { "type": "column", "name": "id" },
                            "right": { "type": "literal", "value": 2 }
                        },
                        "input": { "plan": "scan", "table": "people", "columns": [] }
                    }
                }
            }
        });
        let body = crate::queue::encode_ir_body(&serde_json::to_vec(&plan).unwrap()).unwrap();
        let rows = [
            ("p1", r#"{"id":1,"name":"ada"}"#),
            ("p2", r#"{"id":2,"name":"grace"}"#),
            ("p3", r#"{"id":3,"name":"ada"}"#),
        ];
        let check = |reply: &[u8]| {
            let json: serde_json::Value = serde_json::from_slice(reply).unwrap();
            assert_eq!(json["columns"], serde_json::json!(["id", "name"]));
            assert_eq!(json["rows"], serde_json::json!([[2, "grace"], [3, "ada"]]));
            assert_eq!(json["rows_affected"], 0);
            assert_eq!(json["last_insert_id"], 0);
        };

        let mut core = ServiceCore::new(MemoryHandler::new(), 61);
        let (session, token) = hello(&mut core);
        for (key, value) in rows {
            let put = Frame::new(
                Opcode::Commit,
                2,
                authenticated_body(session, &token, &encode_put("people", key, value.as_bytes())),
            );
            assert_eq!(core.handle(&put).unwrap().opcode, Opcode::Result);
        }
        let reply = core
            .handle(&Frame::new(
                Opcode::IrQuery,
                3,
                authenticated_body(session, &token, &body),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        check(&reply.payload);

        // The durable handler scans its committed MVCC collections too, and
        // the rows/executor survive a reopen.
        let path = temp_path("ir-query");
        let key = [21u8; 32];
        {
            let mut core = ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 63);
            let (session, token) = hello(&mut core);
            for (key, value) in rows {
                let put = Frame::new(
                    Opcode::Commit,
                    2,
                    authenticated_body(session, &token, &encode_put("people", key, value.as_bytes())),
                );
                assert_eq!(core.handle(&put).unwrap().opcode, Opcode::Result);
            }
            let reply = core
                .handle(&Frame::new(
                    Opcode::IrQuery,
                    3,
                    authenticated_body(session, &token, &body),
                ))
                .unwrap();
            assert_eq!(reply.opcode, Opcode::Result);
            check(&reply.payload);
        }
        {
            let mut core = ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 67);
            let (session, token) = hello(&mut core);
            let reply = core
                .handle(&Frame::new(
                    Opcode::IrQuery,
                    2,
                    authenticated_body(session, &token, &body),
                ))
                .unwrap();
            assert_eq!(reply.opcode, Opcode::Result);
            check(&reply.payload);
            // A bogus plan node is refused with SVC_UNSUPPORTED.
            let bad = crate::queue::encode_ir_body(br#"{"plan":"bogus","table":"people"}"#).unwrap();
            let reply = core
                .handle(&Frame::new(
                    Opcode::IrQuery,
                    3,
                    authenticated_body(session, &token, &bad),
                ))
                .unwrap();
            assert_eq!(reply.opcode, Opcode::Error);
            assert!(String::from_utf8_lossy(&reply.payload).contains("SVC_UNSUPPORTED"));
        }
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn ir_query_write_plans_round_trip_and_cold_power_bucket() {
        let encode = |plan: serde_json::Value| {
            crate::queue::encode_ir_body(&serde_json::to_vec(&plan).unwrap()).unwrap()
        };
        let read = encode(serde_json::json!({
            "plan": "project",
            "columns": [
                { "type": "column", "name": "uuid" },
                { "type": "column", "name": "samples" },
                { "type": "column", "name": "battery_avg" }
            ],
            "input": { "plan": "scan", "table": "power_bucket", "columns": [] }
        }));
        let insert = encode(serde_json::json!({
            "plan": "insert",
            "table": "power_bucket",
            "columns": ["uuid", "device", "bucket_start", "samples", "battery_avg", "plan_seconds"],
            "rows": [["pl_test", "SIG_TEST", 1_799_971_200_000i64, 3, 49.5, "{\"balanced\":900}"]]
        }));
        let update = encode(serde_json::json!({
            "plan": "update",
            "table": "power_bucket",
            "assignments": [["samples", 5]],
            "predicate": {
                "type": "binary", "op": "Eq",
                "left": { "type": "column", "name": "uuid" },
                "right": { "type": "literal", "value": "pl_test" }
            }
        }));
        let delete = encode(serde_json::json!({
            "plan": "delete",
            "table": "power_bucket",
            "predicate": {
                "type": "binary", "op": "Eq",
                "left": { "type": "column", "name": "uuid" },
                "right": { "type": "literal", "value": "pl_test" }
            }
        }));

        let mut core = ServiceCore::new(MemoryHandler::new(), 71);
        let (session, token) = hello(&mut core);
        let reply = core
            .handle(&Frame::new(Opcode::IrQuery, 3, authenticated_body(session, &token, &insert)))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        let json: serde_json::Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(json["rows_affected"], 1);

        let reply = core
            .handle(&Frame::new(Opcode::IrQuery, 3, authenticated_body(session, &token, &read)))
            .unwrap();
        let json: serde_json::Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(json["rows"], serde_json::json!([["pl_test", 3, 49.5]]));

        let reply = core
            .handle(&Frame::new(Opcode::IrQuery, 3, authenticated_body(session, &token, &update)))
            .unwrap();
        let json: serde_json::Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(json["rows_affected"], 1);
        let reply = core
            .handle(&Frame::new(Opcode::IrQuery, 3, authenticated_body(session, &token, &read)))
            .unwrap();
        let json: serde_json::Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(json["rows"], serde_json::json!([["pl_test", 5, 49.5]]));

        let reply = core
            .handle(&Frame::new(Opcode::IrQuery, 3, authenticated_body(session, &token, &delete)))
            .unwrap();
        let json: serde_json::Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(json["rows_affected"], 1);
        let reply = core
            .handle(&Frame::new(Opcode::IrQuery, 3, authenticated_body(session, &token, &read)))
            .unwrap();
        let json: serde_json::Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(json["rows"], serde_json::json!([]));

        // The durable handler persists the same write plans across reopen.
        let path = temp_path("ir-write");
        let key = [22u8; 32];
        {
            let mut core = ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 73);
            let (session, token) = hello(&mut core);
            let reply = core
                .handle(&Frame::new(Opcode::IrQuery, 3, authenticated_body(session, &token, &insert)))
                .unwrap();
            assert_eq!(reply.opcode, Opcode::Result);
            let json: serde_json::Value = serde_json::from_slice(&reply.payload).unwrap();
            assert_eq!(json["rows_affected"], 1);
        }
        {
            let mut core = ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 75);
            let (session, token) = hello(&mut core);
            let reply = core
                .handle(&Frame::new(Opcode::IrQuery, 3, authenticated_body(session, &token, &read)))
                .unwrap();
            assert_eq!(reply.opcode, Opcode::Result);
            let json: serde_json::Value = serde_json::from_slice(&reply.payload).unwrap();
            assert_eq!(json["rows"], serde_json::json!([["pl_test", 3, 49.5]]));
        }
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn ir_query_transactions_stage_commit_rollback_and_are_token_scoped() {
        // job 00001354: tx_begin mints a random token; staged writes and reads
        // in the transaction carry it in `_tx`; a plan without the token sees
        // nothing and cannot commit or roll back the transaction.
        let encode = |plan: serde_json::Value| {
            crate::queue::encode_ir_body(&serde_json::to_vec(&plan).unwrap()).unwrap()
        };
        let read = encode(serde_json::json!({ "plan": "scan", "table": "people", "columns": [] }));
        let begin = encode(serde_json::json!({ "plan": "tx_begin" }));
        fn call(
            core: &mut ServiceCore<MemoryHandler>,
            session: u64,
            token: &[u8; TOKEN_LEN],
            body: &[u8],
        ) -> (Opcode, Vec<u8>) {
            let reply = core
                .handle(&Frame::new(Opcode::IrQuery, 9, authenticated_body(session, token, body)))
                .unwrap();
            (reply.opcode, reply.payload)
        }
        let mut core = ServiceCore::new(MemoryHandler::new(), 91);
        let (session, token) = hello(&mut core);

        let (op, payload) = call(&mut core, session, &token, &begin);
        assert_eq!(op, Opcode::Result);
        let begun: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(begun["tx_state"], "begin");
        let tx = begun["tx"].as_str().expect("transaction token").to_string();
        assert!(tx.len() >= 16, "random token: {tx}");

        let staged_insert = encode(serde_json::json!({
            "plan": "insert", "table": "people", "columns": ["id", "name"],
            "rows": [[8, "yan"]], "_tx": tx
        }));
        let (op, payload) = call(&mut core, session, &token, &staged_insert);
        assert_eq!(op, Opcode::Result);
        let written: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(written["rows_affected"], 1);

        // A read carrying the token sees the staged row; a read without it
        // (another connection) does not.
        let staged_read = encode(serde_json::json!({
            "plan": "scan", "table": "people", "columns": [], "_tx": tx
        }));
        let (_, payload) = call(&mut core, session, &token, &staged_read);
        let rows: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(rows["rows"].as_array().unwrap().len(), 1, "staged row visible in the tx");
        let (_, payload) = call(&mut core, session, &token, &read);
        let rows: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(rows["rows"], serde_json::json!([]), "staged row hidden outside the tx");

        // A forged token cannot commit the transaction.
        let forged = encode(serde_json::json!({ "plan": "tx_commit", "tx": "not-the-token" }));
        let (op, payload) = call(&mut core, session, &token, &forged);
        assert_eq!(op, Opcode::Error);
        assert!(String::from_utf8_lossy(&payload).contains("SVC_NO_TX"));

        // The token holder rolls back: nothing was written.
        let rollback = encode(serde_json::json!({ "plan": "tx_rollback", "tx": tx }));
        let (op, payload) = call(&mut core, session, &token, &rollback);
        assert_eq!(op, Opcode::Result);
        let rolled: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(rolled["tx_state"], "rollback");
        let (_, payload) = call(&mut core, session, &token, &read);
        let rows: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(rows["rows"], serde_json::json!([]), "rollback left no row");

        // Begin again, stage, commit: the row becomes visible without a token.
        let (_, payload) = call(&mut core, session, &token, &begin);
        let begun: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        let tx = begun["tx"].as_str().unwrap().to_string();
        let staged_insert = encode(serde_json::json!({
            "plan": "insert", "table": "people", "columns": ["id", "name"],
            "rows": [[8, "yan"]], "_tx": tx
        }));
        let (op, _) = call(&mut core, session, &token, &staged_insert);
        assert_eq!(op, Opcode::Result);
        let commit = encode(serde_json::json!({ "plan": "tx_commit", "tx": tx }));
        let (op, payload) = call(&mut core, session, &token, &commit);
        assert_eq!(op, Opcode::Result);
        let committed: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(committed["tx_state"], "commit");
        assert_eq!(committed["rows_affected"], 1);
        let (_, payload) = call(&mut core, session, &token, &read);
        let rows: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(rows["rows"].as_array().unwrap().len(), 1, "committed row visible");
    }

    #[test]
    fn durable_queue_survives_reopen_and_retries() {
        let path = temp_path("queue");
        let key = [9u8; 32];
        let req = crate::queue::EnqueueRequest {
            queue: "minion".into(),
            task: "folders_copy".into(),
            args: b"[]".to_vec(),
            retries: 1,
        };
        {
            let mut handler = DurableHandler::open_default(&path, &key).unwrap();
            assert_eq!(handler.enqueue_job(&req).unwrap(), 1);
            let job = handler.dequeue_job("minion").unwrap().unwrap();
            assert_eq!(job.id, 1);
            assert_eq!(job.attempts, 1);
            handler
                .finish_job(&crate::queue::FinishRequest {
                    id: 1,
                    ok: false,
                    result: vec![],
                })
                .unwrap();
        }
        let mut handler = DurableHandler::open_default(&path, &key).unwrap();
        let job = handler.dequeue_job("minion").unwrap().unwrap();
        assert_eq!(job.id, 1);
        assert_eq!(job.attempts, 2);
        assert!(handler.dequeue_job("minion").unwrap().is_none());
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn durable_queue_list_stats_retry_and_reset() {
        let path = temp_path("queue-mgmt");
        let key = [11u8; 32];
        let req = crate::queue::EnqueueRequest {
            queue: "minion".into(),
            task: "folders_copy".into(),
            args: b"[]".to_vec(),
            retries: 3,
        };
        let mut handler = DurableHandler::open_default(&path, &key).unwrap();
        assert_eq!(handler.enqueue_job(&req).unwrap(), 1);
        assert_eq!(handler.enqueue_job(&req).unwrap(), 2);
        // Hand out job 1 (active); job 2 stays pending.
        assert_eq!(handler.dequeue_job("minion").unwrap().unwrap().id, 1);
        handler
            .assistant_record(&crate::queue::AssistantRequest {
                worker: "w1".into(),
                queue: "minion".into(),
                state: "active".into(),
            })
            .unwrap();
        handler
            .assistant_record(&crate::queue::AssistantRequest {
                worker: "w1".into(),
                queue: "minion".into(),
                state: "idle".into(),
            })
            .unwrap();

        let all = crate::queue::ListJobsRequest {
            offset: 0,
            limit: 0,
            queue: String::new(),
            task: String::new(),
            state: String::new(),
            before: 0,
        };
        let (total, listed) = handler.list_jobs(&all).unwrap();
        assert_eq!(total, 2);
        assert_eq!(listed.iter().map(|l| l.job.id).collect::<Vec<_>>(), vec![2, 1]);
        assert!(listed[0].pending && !listed[1].pending);
        let active = handler
            .list_jobs(&crate::queue::ListJobsRequest { state: "active".into(), ..all.clone() })
            .unwrap();
        assert_eq!(active.1[0].job.id, 1);
        let stats = handler.queue_stats().unwrap();
        assert_eq!(
            stats,
            crate::queue::StatsReply { enqueued: 2, pending: 1, active: 1, total: 2, assistants: 1 }
        );

        // Wrong used-retries refuses; agreeing retries requeues job 1 with
        // a new budget, and the next dequeue reports it.
        assert!(!handler
            .retry_job(&crate::queue::RetryJobRequest {
                id: 1,
                retries: 1,
                attempts: None,
                queue: String::new(),
            })
            .unwrap());
        assert!(handler
            .retry_job(&crate::queue::RetryJobRequest {
                id: 1,
                retries: 0,
                attempts: Some(5),
                queue: String::new(),
            })
            .unwrap());
        assert_eq!(handler.queue_stats().unwrap().pending, 2);
        let job = handler.dequeue_job("minion").unwrap().unwrap();
        assert_eq!(job.id, 2, "job 2 was ahead of the retried job 1");
        let job = handler.dequeue_job("minion").unwrap().unwrap();
        assert_eq!((job.id, job.retries, job.attempts), (1, 5, 2));

        // Reset drops jobs, pending lists, assistants and the sequence.
        handler.reset_queue().unwrap();
        assert_eq!(
            handler.queue_stats().unwrap(),
            crate::queue::StatsReply { enqueued: 0, pending: 0, active: 0, total: 0, assistants: 0 }
        );
        assert_eq!(handler.enqueue_job(&req).unwrap(), 1, "ids restart after reset");
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn durable_handler_persists_commits_across_reopen() {
        let path = temp_path("durable");
        let key = [7u8; 32];
        {
            let mut core = ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 21);
            let (session, token) = hello(&mut core);
            let put = Frame::new(
                Opcode::Commit,
                2,
                authenticated_body(session, &token, &encode_put("people", "p1", b"ada")),
            );
            let reply = core.handle(&put).unwrap();
            assert_eq!(reply.opcode, Opcode::Result);
            assert_eq!(u64::from_le_bytes(reply.payload[..8].try_into().unwrap()), 1);
            let put2 = Frame::new(
                Opcode::Commit,
                3,
                authenticated_body(session, &token, &encode_put("people", "p2", b"grace")),
            );
            assert_eq!(core.handle(&put2).unwrap().opcode, Opcode::Result);
        }
        let mut core = ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 22);
        let (session, token) = hello(&mut core);
        let get = Frame::new(
            Opcode::Query,
            4,
            authenticated_body(session, &token, &encode_get("people", "p1")),
        );
        let reply = core.handle(&get).unwrap();
        assert_eq!(decode_value(&reply.payload).unwrap(), Some(b"ada".to_vec()));
        let get2 = Frame::new(
            Opcode::Query,
            5,
            authenticated_body(session, &token, &encode_get("people", "p2")),
        );
        let reply = core.handle(&get2).unwrap();
        assert_eq!(decode_value(&reply.payload).unwrap(), Some(b"grace".to_vec()));

        let status = core.status();
        assert_eq!(status.handler.fsyncs, 0, "fresh open replays without a new fsync");
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn handler_status_reports_live_cache_hits_and_resize() {
        let path = temp_path("cache-status");
        let key = [9u8; 32];
        let mut handler = DurableHandler::open_default(&path, &key).unwrap();
        handler.set_cache_limit_bytes(1024 * 1024);
        assert_eq!(handler.cache_stats().limit_bytes, 1024 * 1024);
        handler.commit(&encode_put("people", "p1", b"ada")).unwrap();
        let base = handler.handler_status();
        handler.store().storage().read_page(2).unwrap();
        assert_eq!(
            handler.handler_status().cache_hits,
            base.cache_hits + 1,
            "a committed page is a cache hit"
        );
        handler.checkpoint().unwrap();
        handler.store().storage().read_page(2).unwrap();
        let missed = handler.handler_status();
        assert_eq!(missed.cache_misses, base.cache_misses + 1, "a disk read is a miss");
        handler.store().storage().read_page(2).unwrap();
        assert_eq!(handler.handler_status().cache_hits, missed.cache_hits + 1);
        handler.set_cache_limit_bytes(16);
        assert_eq!(handler.cache_stats().limit_bytes, 16);
        assert_eq!(handler.cache_stats().used_bytes, 0, "resize evicted clean pages");
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn durable_handler_keeps_the_house_key_zeroized_and_unprinted() {
        let path = temp_path("key-isolation");
        let key = [9u8; 32];
        let handler =
            DurableHandler::open_with_house_key(
                &path,
                jawnql_crypto::HouseKey::from_bytes(key),
                DurableOptions::default(),
            )
            .unwrap();
        let debug = format!("{handler:?}");
        assert!(
            !debug.contains("09090909") && !debug.to_lowercase().contains("house_key"),
            "handler Debug must not carry key material: {debug}"
        );
        drop(handler);
        let _ = fs::remove_file(&path);
    }

    fn retrieval_doc(
        index: &str,
        pointer: &str,
        uuid: &str,
        app: &str,
        kind: &str,
        ts: i64,
        title: &str,
        text: &str,
    ) -> crate::retrieval::RetrievalDoc {
        crate::retrieval::RetrievalDoc {
            index: index.to_string(),
            pointer: pointer.to_string(),
            uuid: uuid.to_string(),
            app: app.to_string(),
            kind: kind.to_string(),
            action_kind: String::new(),
            ts,
            title: title.to_string(),
            text: text.to_string(),
            visibility: "house".to_string(),
            vector: None,
        }
    }

    #[test]
    fn retrieval_opcode_serves_search_and_change_feed_commits_through_the_core() {
        let mut core = ServiceCore::new(MemoryHandler::new(), 29);
        let (session, token) = hello(&mut core);
        let note = retrieval_doc(
            "memory",
            "note:u-1",
            "u-1",
            "notes",
            "note",
            1_700_000_000_000,
            "Garden gate",
            "the garden gate code is 4411",
        );
        let semantic = retrieval_doc(
            "semantic",
            "topic:garden",
            "t-1",
            "guide",
            "doc",
            0,
            "Garden help",
            "how to open the garden gate",
        );
        let mut private = retrieval_doc(
            "memory",
            "note:u-2",
            "u-2",
            "notes",
            "note",
            1_700_050_000_000,
            "Private garden",
            "hidden garden gate note",
        );
        private.visibility = "private".to_string();
        for (i, doc) in [&note, &semantic, &private].into_iter().enumerate() {
            let line = doc.to_json_line();
            let frame = Frame::new(
                Opcode::Commit,
                2 + i as u32,
                authenticated_body(
                    session,
                    &token,
                    &encode_put(RETRIEVAL_INDEX, &doc.key(), line.as_bytes()),
                ),
            );
            let reply = core.handle(&frame).unwrap();
            assert_eq!(reply.opcode, Opcode::Result);
        }

        let mut request = crate::retrieval::RetrievalSearchRequest::new("garden gate");
        request.index = Some("memory".to_string());
        let reply = core
            .handle(&Frame::new(
                Opcode::Retrieval,
                10,
                authenticated_body(
                    session,
                    &token,
                    &crate::retrieval_wire::encode_retrieval_search(&request),
                ),
            ))
            .unwrap();
        let hits = crate::retrieval_wire::decode_retrieval_reply(&reply.payload).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].pointer, "note:u-1");
        assert_eq!(hits[0].index, "memory");

        // include_private returns the private note too.
        request.include_private = true;
        let reply = core
            .handle(&Frame::new(
                Opcode::Retrieval,
                11,
                authenticated_body(
                    session,
                    &token,
                    &crate::retrieval_wire::encode_retrieval_search(&request),
                ),
            ))
            .unwrap();
        let hits = crate::retrieval_wire::decode_retrieval_reply(&reply.payload).unwrap();
        assert_eq!(hits.len(), 2);

        // A delete commit removes the row from the native store.
        let del = Frame::new(
            Opcode::Commit,
            12,
            authenticated_body(
                session,
                &token,
                &encode_delete(RETRIEVAL_INDEX, &note.key()),
            ),
        );
        assert_eq!(core.handle(&del).unwrap().opcode, Opcode::Result);
        let reply = core
            .handle(&Frame::new(
                Opcode::Retrieval,
                13,
                authenticated_body(
                    session,
                    &token,
                    &crate::retrieval_wire::encode_retrieval_search(&request),
                ),
            ))
            .unwrap();
        let hits = crate::retrieval_wire::decode_retrieval_reply(&reply.payload).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].pointer, "note:u-2");
    }

    #[test]
    fn durable_retrieval_index_persists_change_feed_rows_and_serves_search_after_reopen() {
        let path = temp_path("retrieval");
        let key = [7u8; 32];
        let doc = retrieval_doc(
            "memory",
            "note:u-9",
            "u-9",
            "notes",
            "note",
            1_700_100_000_000,
            "Lantern shed",
            "the lantern shed key is in the drawer",
        );
        let request = crate::retrieval::RetrievalSearchRequest::new("lantern shed");
        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 31);
            let (session, token) = hello(&mut core);
            let line = doc.to_json_line();
            let put = Frame::new(
                Opcode::Commit,
                2,
                authenticated_body(
                    session,
                    &token,
                    &encode_put(RETRIEVAL_INDEX, &doc.key(), line.as_bytes()),
                ),
            );
            assert_eq!(core.handle(&put).unwrap().opcode, Opcode::Result);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    3,
                    authenticated_body(
                        session,
                        &token,
                        &crate::retrieval_wire::encode_retrieval_search(&request),
                    ),
                ))
                .unwrap();
            let hits = crate::retrieval_wire::decode_retrieval_reply(&reply.payload).unwrap();
            assert_eq!(hits.len(), 1);
            assert_eq!(hits[0].pointer, "note:u-9");
        }

        // Reopening rebuilds the store from the durable retrieval_index
        // collection rows.
        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 37);
            let (session, token) = hello(&mut core);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    2,
                    authenticated_body(
                        session,
                        &token,
                        &crate::retrieval_wire::encode_retrieval_search(&request),
                    ),
                ))
                .unwrap();
            let hits = crate::retrieval_wire::decode_retrieval_reply(&reply.payload).unwrap();
            assert_eq!(hits.len(), 1);
            assert_eq!(hits[0].pointer, "note:u-9");

            let del = Frame::new(
                Opcode::Commit,
                3,
                authenticated_body(
                    session,
                    &token,
                    &encode_delete(RETRIEVAL_INDEX, &doc.key()),
                ),
            );
            assert_eq!(core.handle(&del).unwrap().opcode, Opcode::Result);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    4,
                    authenticated_body(
                        session,
                        &token,
                        &crate::retrieval_wire::encode_retrieval_search(&request),
                    ),
                ))
                .unwrap();
            assert!(crate::retrieval_wire::decode_retrieval_reply(&reply.payload)
                .unwrap()
                .is_empty());
        }

        // The delete is durable: a third open has no row.
        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 41);
            let (session, token) = hello(&mut core);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    2,
                    authenticated_body(
                        session,
                        &token,
                        &crate::retrieval_wire::encode_retrieval_search(&request),
                    ),
                ))
                .unwrap();
            assert!(crate::retrieval_wire::decode_retrieval_reply(&reply.payload)
                .unwrap()
                .is_empty());
        }
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn durable_retrieval_index_imports_many_rows_beyond_one_page_and_reopens() {
        let path = temp_path("retrieval-many");
        let key = [7u8; 32];
        let n = 40u32;
        let mut request = crate::retrieval::RetrievalSearchRequest::new("garden gate");
        request.limit = 64;
        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 43);
            let (session, token) = hello(&mut core);
            for i in 0..n {
                let doc = retrieval_doc(
                    "memory",
                    &format!("note:u-{i}"),
                    &format!("u-{i}"),
                    "notes",
                    "note",
                    1_700_000_000_000 + i as i64,
                    &format!("Garden note {i}"),
                    &format!("the garden gate code for note {i} is {}", "x".repeat(400)),
                );
                let line = doc.to_json_line();
                let put = Frame::new(
                    Opcode::Commit,
                    2 + i,
                    authenticated_body(
                        session,
                        &token,
                        &encode_put(RETRIEVAL_INDEX, &doc.key(), line.as_bytes()),
                    ),
                );
                let reply = core.handle(&put).unwrap();
                assert_eq!(
                    reply.opcode,
                    Opcode::Result,
                    "row {i} commits even though all rows together exceed one durable page"
                );
            }
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    100,
                    authenticated_body(
                        session,
                        &token,
                        &crate::retrieval_wire::encode_retrieval_search(&request),
                    ),
                ))
                .unwrap();
            let hits = crate::retrieval_wire::decode_retrieval_reply(&reply.payload).unwrap();
            assert_eq!(hits.len(), n as usize);
        }

        // Reopening rebuilds the store by scanning the durable retrieval_index
        // collection, not a manifest, so every imported row is searchable.
        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 47);
            let (session, token) = hello(&mut core);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    2,
                    authenticated_body(
                        session,
                        &token,
                        &crate::retrieval_wire::encode_retrieval_search(&request),
                    ),
                ))
                .unwrap();
            let hits = crate::retrieval_wire::decode_retrieval_reply(&reply.payload).unwrap();
            assert_eq!(hits.len(), n as usize);
            for i in 0..n {
                let pointer = format!("note:u-{i}");
                assert!(
                    hits.iter().any(|hit| hit.pointer == pointer),
                    "row {pointer} must survive reopen"
                );
            }
        }
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn durable_retrieval_import_packs_rows_into_few_pages_and_reopens() {
        let path = temp_path("retrieval-packed");
        let key = [7u8; 32];
        let n = 80usize;
        let mut lines = Vec::new();
        for i in 0..n {
            let doc = retrieval_doc(
                "memory",
                &format!("note:u-{i}"),
                &format!("u-{i}"),
                "notes",
                "note",
                1_700_000_000_000 + i as i64,
                &format!("Garden note {i}"),
                &format!("the garden gate code for note {i} is {}", "x".repeat(600)),
            );
            lines.push(doc.to_json_line());
        }
        let body = crate::retrieval_wire::encode_retrieval_import(&lines).unwrap();
        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 53);
            let (session, token) = hello(&mut core);
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    2,
                    authenticated_body(session, &token, &body),
                ))
                .unwrap();
            assert_eq!(reply.opcode, Opcode::Result);
            let report =
                crate::retrieval_wire::decode_retrieval_import_reply(&reply.payload).unwrap();
            assert_eq!(report.imported, n as u32);
            assert!(report.pages >= 1);
            assert!(
                report.pages * 4 <= n as u32,
                "{n} rows must pack into fewer pages than one per row ({} pages)",
                report.pages
            );
            assert!(report.last_commit > 0);
            let mut request = crate::retrieval::RetrievalSearchRequest::new("garden gate");
            request.limit = 128;
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    3,
                    authenticated_body(
                        session,
                        &token,
                        &crate::retrieval_wire::encode_retrieval_search(&request),
                    ),
                ))
                .unwrap();
            let hits = crate::retrieval_wire::decode_retrieval_reply(&reply.payload).unwrap();
            assert_eq!(hits.len(), n);

            // A malformed row refuses the whole batch before any page commits.
            let bad_lines = vec![lines[0].clone(), "not json".to_string()];
            let bad_body = crate::retrieval_wire::encode_retrieval_import(&bad_lines).unwrap();
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    4,
                    authenticated_body(session, &token, &bad_body),
                ))
                .unwrap();
            assert_eq!(reply.opcode, Opcode::Error);
            assert_eq!(core.handler_mut().retrieval_index().len(), n);
        }
        {
            let mut handler = DurableHandler::open_default(&path, &key).unwrap();
            assert_eq!(handler.retrieval_index().len(), n);
            let mut request = crate::retrieval::RetrievalSearchRequest::new("garden gate");
            request.limit = 128;
            let hits = handler.retrieval_index().search(&request).unwrap();
            assert_eq!(hits.len(), n);
        }
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn memory_retrieval_import_serves_search_and_refuses_bad_rows() {
        let mut core = ServiceCore::new(MemoryHandler::default(), 59);
        let (session, token) = hello(&mut core);
        let doc = retrieval_doc(
            "memory",
            "note:u-1",
            "u-1",
            "notes",
            "note",
            1_700_000_000_000,
            "Garden gate",
            "the garden gate code",
        );
        let lines = vec![doc.to_json_line()];
        let body = crate::retrieval_wire::encode_retrieval_import(&lines).unwrap();
        let reply = core
            .handle(&Frame::new(
                Opcode::Retrieval,
                2,
                authenticated_body(session, &token, &body),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        let report = crate::retrieval_wire::decode_retrieval_import_reply(&reply.payload).unwrap();
        assert_eq!(report.imported, 1);
        let mut request = crate::retrieval::RetrievalSearchRequest::new("garden gate");
        let reply = core
            .handle(&Frame::new(
                Opcode::Retrieval,
                3,
                authenticated_body(
                    session,
                    &token,
                    &crate::retrieval_wire::encode_retrieval_search(&request),
                ),
            ))
            .unwrap();
        let hits = crate::retrieval_wire::decode_retrieval_reply(&reply.payload).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].pointer, "note:u-1");

        let bad_lines = vec!["not json".to_string()];
        let bad_body = crate::retrieval_wire::encode_retrieval_import(&bad_lines).unwrap();
        let reply = core
            .handle(&Frame::new(
                Opcode::Retrieval,
                4,
                authenticated_body(session, &token, &bad_body),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Error);
        assert_eq!(core.handler_mut().retrieval_index().len(), 1);
    }

    #[test]
    fn durable_reopen_defers_retrieval_load_until_first_use() {
        let path = temp_path("retrieval-lazy");
        let key = [7u8; 32];
        let doc = retrieval_doc(
            "memory",
            "note:u-1",
            "u-1",
            "notes",
            "note",
            1_700_000_000_000,
            "Garden gate",
            "the garden gate code",
        );
        let lines = vec![doc.to_json_line()];
        {
            let mut core =
                ServiceCore::new(DurableHandler::open_default(&path, &key).unwrap(), 61);
            let (session, token) = hello(&mut core);
            let body = crate::retrieval_wire::encode_retrieval_import(&lines).unwrap();
            let reply = core
                .handle(&Frame::new(
                    Opcode::Retrieval,
                    2,
                    authenticated_body(session, &token, &body),
                ))
                .unwrap();
            assert_eq!(reply.opcode, Opcode::Result);
        }
        let mut handler = DurableHandler::open_default(&path, &key).unwrap();
        assert!(
            !handler.retrieval_loaded(),
            "reopen must not rebuild the retrieval index at open"
        );
        assert_eq!(handler.retrieval_index().len(), 1);
        assert!(handler.retrieval_loaded(), "first use builds the index once");
        let _ = fs::remove_file(&path);
    }
}
