//! Typed queue ops for Minion over the jawnqld service protocol (slice 6
//! part 5, job 706): `enqueue`, `dequeue`, `assistant` (worker heartbeat /
//! state record) and `finish` (ack or fail/retry), the slice-9 management
//! bodies `list_jobs`, `stats`, `retry_job` and `reset` (job 00000956),
//! plus the binary IR query envelope (`ir`).
//!
//! Minion's Perl side calls these shapes instead of raw SQL on its SQLite
//! files; the wire body after the opcode/auth prefix is:
//!
//! * Enqueue  `[1][u16 queue][u16 task][u32 args][u16 retries]` -> `u64 job_id`
//! * Dequeue  `[2][u16 queue]` -> `[u8 present]` (+ job record)
//! * Assistant `[3][u16 worker][u16 queue][u16 state]` -> `[u8 1]`
//! * Finish   `[4][u64 id][u8 ok][u32 result]` -> `[u8 1]`
//! * ListJobs `[5][u32 offset][u32 limit][u16 queue][u16 task][u16 state]
//!   [u64 before]` -> `[u64 total][u32 count]` (+ job records, each +
//!   `[u8 pending]`); empty queue/task/state and `before=0` match any,
//!   `limit=0` returns every match past `offset`, `state` is `inactive`
//!   (pending) or `active` (handed out)
//! * Stats    `[6]` -> `[u64 enqueued][u64 pending][u64 active][u64 total]
//!   [u64 assistants]`
//! * RetryJob `[7][u64 id][u16 retries][u8 has_attempts][u16 attempts]
//!   [u16 queue]` -> `[u8 ok]`; the job is requeued when its used-retries
//!   (`attempts - 1`, floored at 0) equal `retries`, optionally with a new
//!   retry budget and/or queue (empty queue = unchanged)
//! * Reset    `[8][u8 all]` -> `[u8 1]`; `all=1` drops every job, pending
//!   list, assistant record and the id sequence
//! * IR       `[u16 version][u32 plan_len][plan]` -> opaque IR result bytes
//!
//! A job record is `[u64 id][u16 queue][u16 task][u32 args][u16 retries]
//! [u16 attempts]`. The service core frames the bytes; `DurableHandler`
//! persists jobs in the encrypted store, so a queue survives a restart.

use crate::{ServiceError, ServiceHandler, MAX_PAYLOAD};

/// Queue body op tags.
pub const QUEUE_ENQUEUE: u8 = 1;
/// Queue body op tag for a dequeue/reserve.
pub const QUEUE_DEQUEUE: u8 = 2;
/// Queue body op tag for an assistant (worker heartbeat/state) record.
pub const QUEUE_ASSISTANT: u8 = 3;
/// Queue body op tag for finishing a job (ok or fail/retry).
pub const QUEUE_FINISH: u8 = 4;
/// Queue body op tag for listing jobs (list_jobs).
pub const QUEUE_LIST_JOBS: u8 = 5;
/// Queue body op tag for queue statistics (stats).
pub const QUEUE_STATS: u8 = 6;
/// Queue body op tag for retrying one job (retry_job).
pub const QUEUE_RETRY_JOB: u8 = 7;
/// Queue body op tag for resetting the queue (reset).
pub const QUEUE_RESET: u8 = 8;

/// Binary IR query body version.
pub const IR_BODY_VERSION: u16 = 1;

fn bad(msg: impl Into<String>) -> ServiceError {
    ServiceError::BadFrame(msg.into())
}

fn put_str(out: &mut Vec<u8>, text: &str) -> Result<(), ServiceError> {
    let len = u16::try_from(text.len()).map_err(|_| bad("string too long for body"))?;
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(text.as_bytes());
    Ok(())
}

fn put_bytes(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), ServiceError> {
    let len = u32::try_from(bytes.len()).map_err(|_| bad("bytes too long for body"))?;
    if out.len() + 4 + bytes.len() > MAX_PAYLOAD {
        return Err(bad("body exceeds payload cap"));
    }
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(bytes);
    Ok(())
}

struct Cur<'a> {
    buf: &'a [u8],
    at: usize,
}

impl<'a> Cur<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], ServiceError> {
        if self.at + n > self.buf.len() {
            return Err(bad("truncated body"));
        }
        let slice = &self.buf[self.at..self.at + n];
        self.at += n;
        Ok(slice)
    }
    fn u8(&mut self) -> Result<u8, ServiceError> {
        Ok(self.take(1)?[0])
    }
    fn u16(&mut self) -> Result<u16, ServiceError> {
        let b = self.take(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }
    fn u32(&mut self) -> Result<u32, ServiceError> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }
    fn u64(&mut self) -> Result<u64, ServiceError> {
        let b = self.take(8)?;
        Ok(u64::from_le_bytes(b.try_into().expect("8 bytes")))
    }
    fn text(&mut self) -> Result<String, ServiceError> {
        let len = self.u16()? as usize;
        let bytes = self.take(len)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| bad("queue name is not utf-8"))
    }
    fn bytes(&mut self) -> Result<Vec<u8>, ServiceError> {
        let len = self.u32()? as usize;
        if len > MAX_PAYLOAD {
            return Err(bad("bytes length exceeds payload cap"));
        }
        Ok(self.take(len)?.to_vec())
    }
    fn end(&self) -> Result<(), ServiceError> {
        if self.at == self.buf.len() {
            Ok(())
        } else {
            Err(bad("trailing bytes after queue body"))
        }
    }
}

/// An enqueue request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EnqueueRequest {
    /// Logical queue name (one Minion queue per database).
    pub queue: String,
    /// Task name the worker registers.
    pub task: String,
    /// Opaque task arguments (usually serialized JSON/YAML).
    pub args: Vec<u8>,
    /// Retry budget.
    pub retries: u16,
}

/// One queued or running job.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Job {
    /// Monotonic job id assigned by the service.
    pub id: u64,
    /// Queue the job belongs to.
    pub queue: String,
    /// Task name.
    pub task: String,
    /// Opaque task arguments.
    pub args: Vec<u8>,
    /// Retry budget.
    pub retries: u16,
    /// Attempts made so far (1-based after the first dequeue).
    pub attempts: u16,
}

/// An assistant/worker heartbeat record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssistantRequest {
    /// Worker/assistant id.
    pub worker: String,
    /// Queue it serves.
    pub queue: String,
    /// Current state word (idle/busy).
    pub state: String,
}

/// Finish (ack or fail) for one job.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FinishRequest {
    /// Job id to finish.
    pub id: u64,
    /// True for success (remove the job), false to retry/fail.
    pub ok: bool,
    /// Opaque result or error bytes.
    pub result: Vec<u8>,
}

/// Encode an Enqueue body.
pub fn encode_enqueue(req: &EnqueueRequest) -> Vec<u8> {
    let mut out = vec![QUEUE_ENQUEUE];
    let _ = put_str(&mut out, &req.queue);
    let _ = put_str(&mut out, &req.task);
    let _ = put_bytes(&mut out, &req.args);
    out.extend_from_slice(&req.retries.to_le_bytes());
    out
}

/// Decode an Enqueue body.
pub fn decode_enqueue(body: &[u8]) -> Result<EnqueueRequest, ServiceError> {
    let mut cur = Cur { buf: body, at: 0 };
    if cur.u8()? != QUEUE_ENQUEUE {
        return Err(bad("not an enqueue body"));
    }
    let queue = cur.text()?;
    let task = cur.text()?;
    let args = cur.bytes()?;
    let retries = cur.u16()?;
    cur.end()?;
    Ok(EnqueueRequest { queue, task, args, retries })
}

/// Encode an Enqueue reply (the assigned job id).
pub fn encode_enqueue_reply(id: u64) -> Vec<u8> {
    id.to_le_bytes().to_vec()
}

/// Decode an Enqueue reply.
pub fn decode_enqueue_reply(reply: &[u8]) -> Result<u64, ServiceError> {
    if reply.len() != 8 {
        return Err(bad("enqueue reply has wrong length"));
    }
    Ok(u64::from_le_bytes(reply.try_into().expect("8 bytes")))
}

/// Encode a Dequeue body.
pub fn encode_dequeue(queue: &str) -> Vec<u8> {
    let mut out = vec![QUEUE_DEQUEUE];
    let _ = put_str(&mut out, queue);
    out
}

/// Decode a Dequeue body.
pub fn decode_dequeue(body: &[u8]) -> Result<String, ServiceError> {
    let mut cur = Cur { buf: body, at: 0 };
    if cur.u8()? != QUEUE_DEQUEUE {
        return Err(bad("not a dequeue body"));
    }
    let queue = cur.text()?;
    cur.end()?;
    Ok(queue)
}

/// Encode one job record (without the Dequeue present flag).
pub fn encode_job(job: &Job) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&job.id.to_le_bytes());
    let _ = put_str(&mut out, &job.queue);
    let _ = put_str(&mut out, &job.task);
    let _ = put_bytes(&mut out, &job.args);
    out.extend_from_slice(&job.retries.to_le_bytes());
    out.extend_from_slice(&job.attempts.to_le_bytes());
    out
}

/// Decode one job record.
pub fn decode_job(bytes: &[u8]) -> Result<Job, ServiceError> {
    let mut cur = Cur { buf: bytes, at: 0 };
    let id = cur.u64()?;
    let queue = cur.text()?;
    let task = cur.text()?;
    let args = cur.bytes()?;
    let retries = cur.u16()?;
    let attempts = cur.u16()?;
    cur.end()?;
    Ok(Job { id, queue, task, args, retries, attempts })
}

/// Encode a Dequeue reply (present flag + job record).
pub fn encode_dequeue_reply(job: Option<&Job>) -> Vec<u8> {
    match job {
        Some(job) => {
            let mut out = vec![1];
            out.extend_from_slice(&encode_job(job));
            out
        }
        None => vec![0],
    }
}

/// Decode a Dequeue reply.
pub fn decode_dequeue_reply(reply: &[u8]) -> Result<Option<Job>, ServiceError> {
    if reply.is_empty() {
        return Err(bad("empty dequeue reply"));
    }
    match reply[0] {
        0 => {
            if reply.len() != 1 {
                return Err(bad("trailing bytes after empty dequeue reply"));
            }
            Ok(None)
        }
        1 => Ok(Some(decode_job(&reply[1..])?)),
        other => Err(bad(format!("bad dequeue present flag {other}"))),
    }
}

/// Encode an Assistant body.
pub fn encode_assistant(req: &AssistantRequest) -> Vec<u8> {
    let mut out = vec![QUEUE_ASSISTANT];
    let _ = put_str(&mut out, &req.worker);
    let _ = put_str(&mut out, &req.queue);
    let _ = put_str(&mut out, &req.state);
    out
}

/// Decode an Assistant body.
pub fn decode_assistant(body: &[u8]) -> Result<AssistantRequest, ServiceError> {
    let mut cur = Cur { buf: body, at: 0 };
    if cur.u8()? != QUEUE_ASSISTANT {
        return Err(bad("not an assistant body"));
    }
    let worker = cur.text()?;
    let queue = cur.text()?;
    let state = cur.text()?;
    cur.end()?;
    Ok(AssistantRequest { worker, queue, state })
}

/// Encode a Finish body.
pub fn encode_finish(req: &FinishRequest) -> Vec<u8> {
    let mut out = vec![QUEUE_FINISH];
    out.extend_from_slice(&req.id.to_le_bytes());
    out.push(if req.ok { 1 } else { 0 });
    let _ = put_bytes(&mut out, &req.result);
    out
}

/// Decode a Finish body.
pub fn decode_finish(body: &[u8]) -> Result<FinishRequest, ServiceError> {
    let mut cur = Cur { buf: body, at: 0 };
    if cur.u8()? != QUEUE_FINISH {
        return Err(bad("not a finish body"));
    }
    let id = cur.u64()?;
    let ok = match cur.u8()? {
        0 => false,
        1 => true,
        other => return Err(bad(format!("bad finish ok flag {other}"))),
    };
    let result = cur.bytes()?;
    cur.end()?;
    Ok(FinishRequest { id, ok, result })
}

/// The one-byte success reply for Assistant/Finish.
pub fn ok_reply() -> Vec<u8> {
    vec![1]
}

/// A ListJobs request: one page of the job list, newest id first.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListJobsRequest {
    /// Rows to skip.
    pub offset: u32,
    /// Page size; 0 returns every match past `offset`.
    pub limit: u32,
    /// Queue filter; empty matches every queue.
    pub queue: String,
    /// Task filter; empty matches every task.
    pub task: String,
    /// State filter: empty (any), `inactive` (pending) or `active`
    /// (handed out, not yet finished).
    pub state: String,
    /// Only jobs with id < before; 0 matches any.
    pub before: u64,
}

/// One job in a ListJobs reply, with its pending/active state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListedJob {
    /// The stored job record.
    pub job: Job,
    /// True while the job waits in its queue's pending list (`inactive`);
    /// false once handed out (`active`).
    pub pending: bool,
}

/// Encode a ListJobs body.
pub fn encode_list_jobs(req: &ListJobsRequest) -> Vec<u8> {
    let mut out = vec![QUEUE_LIST_JOBS];
    out.extend_from_slice(&req.offset.to_le_bytes());
    out.extend_from_slice(&req.limit.to_le_bytes());
    let _ = put_str(&mut out, &req.queue);
    let _ = put_str(&mut out, &req.task);
    let _ = put_str(&mut out, &req.state);
    out.extend_from_slice(&req.before.to_le_bytes());
    out
}

/// Decode a ListJobs body.
pub fn decode_list_jobs(body: &[u8]) -> Result<ListJobsRequest, ServiceError> {
    let mut cur = Cur { buf: body, at: 0 };
    if cur.u8()? != QUEUE_LIST_JOBS {
        return Err(bad("not a list_jobs body"));
    }
    let offset = cur.u32()?;
    let limit = cur.u32()?;
    let queue = cur.text()?;
    let task = cur.text()?;
    let state = cur.text()?;
    let before = cur.u64()?;
    cur.end()?;
    Ok(ListJobsRequest { offset, limit, queue, task, state, before })
}

/// Encode a ListJobs reply: `[u64 total][u32 count]` + records.
pub fn encode_list_jobs_reply(total: u64, jobs: &[ListedJob]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&total.to_le_bytes());
    out.extend_from_slice(&(jobs.len() as u32).to_le_bytes());
    for listed in jobs {
        out.extend_from_slice(&encode_job(&listed.job));
        out.push(if listed.pending { 1 } else { 0 });
    }
    out
}

/// Decode a ListJobs reply into (total matching, page).
pub fn decode_list_jobs_reply(reply: &[u8]) -> Result<(u64, Vec<ListedJob>), ServiceError> {
    let mut cur = Cur { buf: reply, at: 0 };
    let total = cur.u64()?;
    let count = cur.u32()? as usize;
    let mut jobs = Vec::with_capacity(count.min(1024));
    for _ in 0..count {
        let id = cur.u64()?;
        let queue = cur.text()?;
        let task = cur.text()?;
        let args = cur.bytes()?;
        let retries = cur.u16()?;
        let attempts = cur.u16()?;
        let pending = match cur.u8()? {
            0 => false,
            1 => true,
            other => return Err(bad(format!("bad listed pending flag {other}"))),
        };
        jobs.push(ListedJob { job: Job { id, queue, task, args, retries, attempts }, pending });
    }
    cur.end()?;
    Ok((total, jobs))
}

/// Queue statistics (the service-side half of Minion `stats`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StatsReply {
    /// Jobs ever enqueued (the id sequence; reset returns it to 0).
    pub enqueued: u64,
    /// Jobs waiting in a pending list (`inactive`).
    pub pending: u64,
    /// Jobs handed out and not yet finished (`active`).
    pub active: u64,
    /// Jobs currently stored (pending + active).
    pub total: u64,
    /// Distinct assistant/worker records seen since the last reset.
    pub assistants: u64,
}

/// Encode a Stats reply.
pub fn encode_stats_reply(stats: &StatsReply) -> Vec<u8> {
    let mut out = Vec::with_capacity(40);
    for value in [stats.enqueued, stats.pending, stats.active, stats.total, stats.assistants] {
        out.extend_from_slice(&value.to_le_bytes());
    }
    out
}

/// Decode a Stats reply.
pub fn decode_stats_reply(reply: &[u8]) -> Result<StatsReply, ServiceError> {
    if reply.len() != 40 {
        return Err(bad("stats reply has wrong length"));
    }
    let mut num = |at: usize| u64::from_le_bytes(reply[at..at + 8].try_into().expect("8 bytes"));
    Ok(StatsReply {
        enqueued: num(0),
        pending: num(8),
        active: num(16),
        total: num(24),
        assistants: num(32),
    })
}

/// A RetryJob request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RetryJobRequest {
    /// Job id to retry.
    pub id: u64,
    /// Used retries the caller believes the job has (`attempts - 1`);
    /// the retry only applies when they agree.
    pub retries: u16,
    /// Replacement retry budget, when the caller supplies one.
    pub attempts: Option<u16>,
    /// Replacement queue; empty keeps the job's queue.
    pub queue: String,
}

/// Encode a RetryJob body.
pub fn encode_retry_job(req: &RetryJobRequest) -> Vec<u8> {
    let mut out = vec![QUEUE_RETRY_JOB];
    out.extend_from_slice(&req.id.to_le_bytes());
    out.extend_from_slice(&req.retries.to_le_bytes());
    match req.attempts {
        Some(attempts) => {
            out.push(1);
            out.extend_from_slice(&attempts.to_le_bytes());
        }
        None => {
            out.push(0);
            out.extend_from_slice(&0u16.to_le_bytes());
        }
    }
    let _ = put_str(&mut out, &req.queue);
    out
}

/// Decode a RetryJob body.
pub fn decode_retry_job(body: &[u8]) -> Result<RetryJobRequest, ServiceError> {
    let mut cur = Cur { buf: body, at: 0 };
    if cur.u8()? != QUEUE_RETRY_JOB {
        return Err(bad("not a retry_job body"));
    }
    let id = cur.u64()?;
    let retries = cur.u16()?;
    let has_attempts = match cur.u8()? {
        0 => false,
        1 => true,
        other => return Err(bad(format!("bad retry_job has_attempts flag {other}"))),
    };
    let attempts_raw = cur.u16()?;
    let queue = cur.text()?;
    cur.end()?;
    Ok(RetryJobRequest {
        id,
        retries,
        attempts: has_attempts.then_some(attempts_raw),
        queue,
    })
}

/// Encode a Reset body (`all` must be 1; scoped resets stay caller-local).
pub fn encode_reset(all: bool) -> Vec<u8> {
    vec![QUEUE_RESET, if all { 1 } else { 0 }]
}

/// Decode a Reset body.
pub fn decode_reset(body: &[u8]) -> Result<bool, ServiceError> {
    let mut cur = Cur { buf: body, at: 0 };
    if cur.u8()? != QUEUE_RESET {
        return Err(bad("not a reset body"));
    }
    let all = match cur.u8()? {
        0 => false,
        1 => true,
        other => return Err(bad(format!("bad reset all flag {other}"))),
    };
    cur.end()?;
    Ok(all)
}

/// Encode a pending-job id list (little-endian u64s).
pub fn encode_id_list(ids: &[u64]) -> Vec<u8> {
    let mut out = Vec::with_capacity(ids.len() * 8);
    for id in ids {
        out.extend_from_slice(&id.to_le_bytes());
    }
    out
}

/// Decode a pending-job id list (trailing partial bytes ignored).
pub fn decode_id_list(bytes: &[u8]) -> Vec<u64> {
    bytes
        .chunks_exact(8)
        .map(|c| u64::from_le_bytes(c.try_into().expect("8 bytes")))
        .collect()
}

/// Encode the binary IR query envelope: `[u16 version][u32 plan_len][plan]`.
pub fn encode_ir_body(plan: &[u8]) -> Result<Vec<u8>, ServiceError> {
    let len = u32::try_from(plan.len()).map_err(|_| bad("IR plan too long"))?;
    if 6 + plan.len() > MAX_PAYLOAD {
        return Err(bad("IR plan exceeds payload cap"));
    }
    let mut out = Vec::with_capacity(6 + plan.len());
    out.extend_from_slice(&IR_BODY_VERSION.to_le_bytes());
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(plan);
    Ok(out)
}

/// Decode the binary IR query envelope.
pub fn decode_ir_body(body: &[u8]) -> Result<(u16, Vec<u8>), ServiceError> {
    let mut cur = Cur { buf: body, at: 0 };
    let version = cur.u16()?;
    let plan = cur.bytes()?;
    cur.end()?;
    Ok((version, plan))
}

/// An in-memory queue implementation for tests and embedded leaf tools.
#[derive(Debug)]
pub struct MemoryQueue {
    next_id: u64,
    jobs: std::collections::BTreeMap<u64, Job>,
    pending: std::collections::BTreeMap<String, std::collections::VecDeque<u64>>,
    assistants: std::collections::BTreeMap<String, AssistantRequest>,
}

impl Default for MemoryQueue {
    fn default() -> Self {
        MemoryQueue {
            next_id: 0,
            jobs: std::collections::BTreeMap::new(),
            pending: std::collections::BTreeMap::new(),
            assistants: std::collections::BTreeMap::new(),
        }
    }
}

impl MemoryQueue {
    /// An empty queue.
    pub fn new() -> Self {
        MemoryQueue::default()
    }

    /// Enqueue a job and return its id.
    pub fn enqueue(&mut self, req: &EnqueueRequest) -> u64 {
        self.next_id += 1;
        let id = self.next_id;
        self.jobs.insert(
            id,
            Job {
                id,
                queue: req.queue.clone(),
                task: req.task.clone(),
                args: req.args.clone(),
                retries: req.retries,
                attempts: 0,
            },
        );
        self.pending
            .entry(req.queue.clone())
            .or_default()
            .push_back(id);
        id
    }

    /// Reserve the oldest pending job from `queue`.
    pub fn dequeue(&mut self, queue: &str) -> Option<Job> {
        let id = self.pending.get_mut(queue).and_then(|q| q.pop_front())?;
        let job = self.jobs.get_mut(&id)?;
        job.attempts += 1;
        Some(job.clone())
    }

    /// Record an assistant heartbeat.
    pub fn assistant(&mut self, req: &AssistantRequest) {
        self.assistants.insert(req.worker.clone(), req.clone());
    }

    /// Finish a job (success removes it; failure retries while budget lasts).
    pub fn finish(&mut self, req: &FinishRequest) -> bool {
        let Some(job) = self.jobs.get(&req.id).cloned() else {
            return false;
        };
        if req.ok || job.attempts > job.retries {
            self.jobs.remove(&req.id);
        } else if let Some(q) = self.pending.get_mut(&job.queue) {
            q.push_back(job.id);
        }
        true
    }

    /// Whether `id` currently waits in some queue's pending list.
    fn is_pending(&self, id: u64) -> bool {
        self.pending.values().any(|q| q.contains(&id))
    }

    /// One page of the job list, newest id first (see [`ListJobsRequest`]).
    pub fn list_jobs(&self, req: &ListJobsRequest) -> (u64, Vec<ListedJob>) {
        let mut matched: Vec<ListedJob> = self
            .jobs
            .values()
            .rev()
            .filter(|job| {
                (req.queue.is_empty() || job.queue == req.queue)
                    && (req.task.is_empty() || job.task == req.task)
                    && (req.before == 0 || job.id < req.before)
                    && match req.state.as_str() {
                        "" => true,
                        "inactive" => self.is_pending(job.id),
                        "active" => !self.is_pending(job.id),
                        _ => false,
                    }
            })
            .map(|job| ListedJob { job: job.clone(), pending: self.is_pending(job.id) })
            .collect();
        let total = matched.len() as u64;
        let offset = req.offset as usize;
        if offset >= matched.len() {
            matched.clear();
        } else if req.limit > 0 {
            matched.truncate((offset as u64 + u64::from(req.limit)) as usize);
            matched.drain(..offset);
        } else {
            matched.drain(..offset);
        }
        (total, matched)
    }

    /// Current queue statistics.
    pub fn stats(&self) -> StatsReply {
        let pending: u64 = self.pending.values().map(|q| q.len() as u64).sum();
        let total = self.jobs.len() as u64;
        StatsReply {
            enqueued: self.next_id,
            pending,
            active: total.saturating_sub(pending),
            total,
            assistants: self.assistants.len() as u64,
        }
    }

    /// Retry one job: requeue it (applying a new budget/queue when given)
    /// when its used retries agree with `req.retries`.
    pub fn retry_job(&mut self, req: &RetryJobRequest) -> bool {
        let Some(job) = self.jobs.get_mut(&req.id) else {
            return false;
        };
        if job.attempts.saturating_sub(1) != req.retries {
            return false;
        }
        if let Some(attempts) = req.attempts {
            job.retries = attempts;
        }
        if !req.queue.is_empty() {
            job.queue = req.queue.clone();
        }
        let queue = job.queue.clone();
        for pending in self.pending.values_mut() {
            pending.retain(|&id| id != req.id);
        }
        self.pending.entry(queue).or_default().push_back(req.id);
        true
    }

    /// Drop every job, pending list and assistant; the id sequence restarts.
    pub fn reset(&mut self) {
        self.jobs.clear();
        self.pending.clear();
        self.assistants.clear();
        self.next_id = 0;
    }

    /// Assistants currently registered.
    pub fn assistant_record(&self, worker: &str) -> Option<&AssistantRequest> {
        self.assistants.get(worker)
    }

    /// Jobs still queued (pending or running).
    pub fn len(&self) -> usize {
        self.jobs.len()
    }

    /// Whether no job is stored.
    pub fn is_empty(&self) -> bool {
        self.jobs.is_empty()
    }
}

/// Dispatch one Queue body against `handler`'s `queue` method via the codec.
pub fn dispatch_queue_body<H: ServiceHandler>(
    handler: &mut H,
    body: &[u8],
) -> Result<Vec<u8>, ServiceError> {
    handler.queue(body)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ServiceCore;

    #[test]
    fn queue_bodies_round_trip() {
        let enq = EnqueueRequest {
            queue: "minion".into(),
            task: "folders_copy".into(),
            args: b"[]".to_vec(),
            retries: 2,
        };
        assert_eq!(decode_enqueue(&encode_enqueue(&enq)).unwrap(), enq);
        assert_eq!(decode_enqueue_reply(&encode_enqueue_reply(7)).unwrap(), 7);
        assert!(decode_enqueue_reply(&[1, 2]).is_err());

        assert_eq!(decode_dequeue(&encode_dequeue("minion")).unwrap(), "minion");
        let job = Job {
            id: 9,
            queue: "minion".into(),
            task: "cloud_sync".into(),
            args: b"{}".to_vec(),
            retries: 3,
            attempts: 1,
        };
        assert_eq!(decode_job(&encode_job(&job)).unwrap(), job);
        assert_eq!(decode_dequeue_reply(&encode_dequeue_reply(Some(&job))).unwrap(), Some(job.clone()));
        assert_eq!(decode_dequeue_reply(&encode_dequeue_reply(None)).unwrap(), None);
        assert!(decode_dequeue_reply(&[1]).is_err());

        let assistant = AssistantRequest {
            worker: "worker-1".into(),
            queue: "minion".into(),
            state: "idle".into(),
        };
        assert_eq!(decode_assistant(&encode_assistant(&assistant)).unwrap(), assistant);

        let finish = FinishRequest { id: 9, ok: false, result: b"retry".to_vec() };
        assert_eq!(decode_finish(&encode_finish(&finish)).unwrap(), finish);

        let body = encode_ir_body(b"plan-bytes").unwrap();
        let (version, plan) = decode_ir_body(&body).unwrap();
        assert_eq!(version, IR_BODY_VERSION);
        assert_eq!(plan, b"plan-bytes");
        assert!(decode_ir_body(&[1]).is_err());
        assert!(decode_enqueue(b"x").is_err());
    }

    #[test]
    fn memory_queue_enqueue_dequeue_finish_and_retry() {
        let mut queue = MemoryQueue::new();
        let req = EnqueueRequest {
            queue: "minion".into(),
            task: "t".into(),
            args: vec![1],
            retries: 1,
        };
        let a = queue.enqueue(&req);
        let b = queue.enqueue(&req);
        assert_eq!((a, b), (1, 2));
        let first = queue.dequeue("minion").unwrap();
        assert_eq!(first.id, 1);
        assert_eq!(first.attempts, 1);
        // Fail once: retries budget (1) not exceeded yet, so it returns to the queue.
        assert!(queue.finish(&FinishRequest { id: 1, ok: false, result: vec![] }));
        assert_eq!(queue.len(), 2);
        let second = queue.dequeue("minion").unwrap();
        assert_eq!(second.id, 2);
        let retried = queue.dequeue("minion").unwrap();
        assert_eq!(retried.id, 1);
        assert_eq!(retried.attempts, 2);
        // Exhausted retries: failure drops it.
        assert!(queue.finish(&FinishRequest { id: 1, ok: false, result: vec![] }));
        assert_eq!(queue.len(), 1);
        assert!(queue.finish(&FinishRequest { id: 2, ok: true, result: vec![] }));
        assert!(queue.is_empty());
        assert!(queue.dequeue("minion").is_none());
        let assistant = AssistantRequest {
            worker: "w".into(),
            queue: "minion".into(),
            state: "busy".into(),
        };
        queue.assistant(&assistant);
        assert_eq!(queue.assistant_record("w"), Some(&assistant));
    }

    #[test]
    fn management_bodies_round_trip() {
        let list = ListJobsRequest {
            offset: 2,
            limit: 10,
            queue: "minion".into(),
            task: String::new(),
            state: "inactive".into(),
            before: 99,
        };
        assert_eq!(decode_list_jobs(&encode_list_jobs(&list)).unwrap(), list);
        assert!(decode_list_jobs(&encode_enqueue(&EnqueueRequest {
            queue: String::new(),
            task: String::new(),
            args: vec![],
            retries: 0,
        }))
        .is_err());

        let job = Job {
            id: 9,
            queue: "minion".into(),
            task: "cloud_sync".into(),
            args: b"{}".to_vec(),
            retries: 3,
            attempts: 1,
        };
        let listed = vec![ListedJob { job: job.clone(), pending: false }];
        let reply = encode_list_jobs_reply(12, &listed);
        assert_eq!(decode_list_jobs_reply(&reply).unwrap(), (12, listed));
        assert!(decode_list_jobs_reply(&reply[..reply.len() - 1]).is_err());

        let stats = StatsReply { enqueued: 7, pending: 2, active: 1, total: 3, assistants: 4 };
        assert_eq!(decode_stats_reply(&encode_stats_reply(&stats)).unwrap(), stats);
        assert!(decode_stats_reply(&reply).is_err());

        let retry = RetryJobRequest { id: 9, retries: 1, attempts: Some(5), queue: "other".into() };
        assert_eq!(decode_retry_job(&encode_retry_job(&retry)).unwrap(), retry);
        let retry_plain = RetryJobRequest { id: 9, retries: 0, attempts: None, queue: String::new() };
        assert_eq!(decode_retry_job(&encode_retry_job(&retry_plain)).unwrap(), retry_plain);
        assert!(decode_retry_job(&encode_reset(true)).is_err());

        assert_eq!(decode_reset(&encode_reset(true)).unwrap(), true);
        assert_eq!(decode_reset(&encode_reset(false)).unwrap(), false);
        assert!(decode_reset(&[QUEUE_RESET, 2]).is_err());
        assert!(decode_reset(&[QUEUE_RESET]).is_err());
    }

    #[test]
    fn memory_queue_list_stats_retry_and_reset() {
        let mut queue = MemoryQueue::new();
        let req = EnqueueRequest {
            queue: "minion".into(),
            task: "t".into(),
            args: vec![1],
            retries: 3,
        };
        let a = queue.enqueue(&req);
        let b = queue.enqueue(&req);
        // Hand out a: it leaves pending (active), b stays pending.
        assert_eq!(queue.dequeue("minion").unwrap().id, a);
        let all = ListJobsRequest {
            offset: 0,
            limit: 0,
            queue: String::new(),
            task: String::new(),
            state: String::new(),
            before: 0,
        };
        let (total, listed) = queue.list_jobs(&all);
        assert_eq!(total, 2);
        assert_eq!(listed.iter().map(|l| l.job.id).collect::<Vec<_>>(), vec![b, a]);
        assert!(listed[0].pending && !listed[1].pending);
        let active = queue.list_jobs(&ListJobsRequest { state: "active".into(), ..all.clone() });
        assert_eq!(active.0, 1);
        assert_eq!(active.1[0].job.id, a);
        let page = queue.list_jobs(&ListJobsRequest { offset: 1, limit: 1, ..all.clone() });
        assert_eq!(page.0, 2);
        assert_eq!(page.1[0].job.id, a);
        let before_a = queue.list_jobs(&ListJobsRequest { before: a, ..all.clone() });
        assert_eq!(before_a.0, 0, "no ids below the first job");
        let stats = queue.stats();
        assert_eq!(stats, StatsReply { enqueued: 2, pending: 1, active: 1, total: 2, assistants: 0 });

        // Retry agrees on used retries (a has attempts=1, so retries 0),
        // installs a new budget and queue move target, and requeues a.
        assert!(!queue.retry_job(&RetryJobRequest {
            id: a,
            retries: 1,
            attempts: None,
            queue: String::new(),
        }));
        assert!(queue.retry_job(&RetryJobRequest {
            id: a,
            retries: 0,
            attempts: Some(5),
            queue: "moved".into(),
        }));
        let stats = queue.stats();
        assert_eq!((stats.pending, stats.active), (2, 0));
        assert_eq!(queue.dequeue("moved").unwrap().retries, 5);

        queue.reset();
        assert!(queue.is_empty());
        assert_eq!(queue.stats().enqueued, 0);
        assert_eq!(queue.enqueue(&req), 1, "ids restart after reset");
    }

    #[test]
    fn default_handler_refuses_queue_and_ir() {
        struct H;
        impl ServiceHandler for H {
            fn query(&mut self, _: &[u8]) -> Result<Vec<u8>, ServiceError> {
                Ok(Vec::new())
            }
            fn commit(&mut self, _: &[u8]) -> Result<u64, ServiceError> {
                Ok(1)
            }
            fn handler_status(&self) -> crate::HandlerStatus {
                crate::HandlerStatus::default()
            }
        }
        let mut core = ServiceCore::new(H, 1);
        assert_eq!(core.handler_mut().queue(&[]).unwrap_err().code(), "SVC_UNSUPPORTED");
        assert_eq!(core.handler_mut().ir_query(&[]).unwrap_err().code(), "SVC_UNSUPPORTED");
        assert_eq!(core.handler_mut().peer_envelope(&[]).unwrap_err().code(), "SVC_UNSUPPORTED");
    }
}
