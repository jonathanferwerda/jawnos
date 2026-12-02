//! The pure half of `remote-agent --selftest`: contract §9 and §10.4.
//!
//! Every check here runs on any host and opens no socket, captures no screen
//! and injects no input. `main` adds the Windows capture timing half on top.
//! The vectors are the ones written in `docs/remote-desktop-protocol.md`.

use crate::{chunk, protocol};

/// The §9 input batch. `--check` and `--selftest` share this one sample so the
/// two modes can never disagree about what a valid batch is.
pub const CHECK_BATCH: &str = r#"{"type":"input","events":[
  {"t":"move","x":0.5,"y":0.25},
  {"t":"button","b":"left","d":1},
  {"t":"button","b":"left","d":0},
  {"t":"type","s":"hello"},
  {"t":"key","k":"ctrl+v"}
]}"#;

/// `--frames` when the caller does not say.
pub const DEFAULT_FRAMES: u32 = 60;

/// §9: the 16-byte header for `media = 12.5`, `seq = 2`.
pub const FRAME_HEADER_VECTOR: &str = "44 49 56 4D 00 00 00 00 00 00 29 40 02 00 00 00";

/// §9: the one input batch carries exactly these events.
pub const INPUT_BATCH_EVENTS: usize = 5;

/// §10.4: a single-chunk JSON message (`msg` 7) whose payload starts
/// `{"type":"welcome"`.
pub const CHUNK_JSON_HEADER: &str = "4A 52 43 31 00 07 00 00 00 00 00 01 00";
pub const CHUNK_JSON_PAYLOAD: &[u8] = br#"{"type":"welcome""#;

/// §10.4: a picture frame split in two (`msg` 8, `part` 0).
pub const CHUNK_PICTURE_HEADER: &str = "4A 52 43 31 01 08 00 00 00 00 00 02 00";

/// One conformance check's outcome.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CheckResult {
    pub name: &'static str,
    pub ok: bool,
    /// The vector this check compared, when it has one.
    pub vector: Option<String>,
    /// Why the check failed; empty when it passed.
    pub detail: Option<String>,
}

impl CheckResult {
    fn pass(name: &'static str, vector: Option<String>) -> Self {
        Self {
            name,
            ok: true,
            vector,
            detail: None,
        }
    }

    fn fail(name: &'static str, vector: Option<String>, detail: String) -> Self {
        Self {
            name,
            ok: false,
            vector,
            detail: Some(detail),
        }
    }
}

/// §9: `build_frame`/`frame_header_hex` produce the contract header.
pub fn check_frame_header() -> CheckResult {
    let actual = protocol::frame_header_hex(12.5, 2);
    if actual == FRAME_HEADER_VECTOR {
        CheckResult::pass("frame-header", Some(actual))
    } else {
        CheckResult::fail(
            "frame-header",
            Some(actual.clone()),
            format!("expected {FRAME_HEADER_VECTOR}, got {actual}"),
        )
    }
}

/// §9: the sample batch parses into exactly the five contract events.
pub fn check_input_batch() -> CheckResult {
    let vector = Some(format!("{INPUT_BATCH_EVENTS} events"));
    match protocol::parse_batch(CHECK_BATCH) {
        Ok(events) if events.len() == INPUT_BATCH_EVENTS => {
            CheckResult::pass("input-batch", vector)
        }
        Ok(events) => CheckResult::fail(
            "input-batch",
            Some(format!("{} events", events.len())),
            format!(
                "parsed {} events, expected {INPUT_BATCH_EVENTS}",
                events.len()
            ),
        ),
        Err(error) => CheckResult::fail("input-batch", vector, format!("parse: {error}")),
    }
}

/// §10.4: a JSON message (`msg` 7) has the contract header and reassembles.
pub fn check_chunk_json() -> CheckResult {
    let chunks = match chunk::encode(chunk::Kind::Json, 7, CHUNK_JSON_PAYLOAD) {
        Ok(chunks) => chunks,
        Err(error) => {
            return CheckResult::fail("chunk-json", None, format!("encode: {error}"));
        }
    };
    if chunks.len() != 1 {
        return CheckResult::fail(
            "chunk-json",
            None,
            format!("expected 1 chunk, got {}", chunks.len()),
        );
    }
    let header = protocol::hex(&chunks[0][..chunk::HEADER_LEN]);
    if header != CHUNK_JSON_HEADER {
        return CheckResult::fail(
            "chunk-json",
            Some(header.clone()),
            format!("expected {CHUNK_JSON_HEADER}, got {header}"),
        );
    }

    let mut reassembler = chunk::Reassembler::new();
    match reassembler.push(&chunks[0]) {
        Ok(Some(message))
            if message.kind == chunk::Kind::Json
                && message.msg == 7
                && message.payload == CHUNK_JSON_PAYLOAD =>
        {
            CheckResult::pass("chunk-json", Some(header))
        }
        Ok(Some(message)) => CheckResult::fail(
            "chunk-json",
            Some(header),
            format!(
                "reassembled kind {:?} msg {} with {} bytes",
                message.kind,
                message.msg,
                message.payload.len()
            ),
        ),
        Ok(None) => CheckResult::fail(
            "chunk-json",
            Some(header),
            "a single chunk did not complete the message".to_string(),
        ),
        Err(error) => CheckResult::fail("chunk-json", Some(header), format!("reassemble: {error}")),
    }
}

/// §10.4: a §3 frame split across two chunks reassembles with `DIVM` first.
pub fn check_chunk_picture() -> CheckResult {
    // A frame is its 16-byte header plus the JPEG; one full chunk of JPEG makes
    // the whole frame two chunks.
    let jpeg = vec![0u8; chunk::MAX_CHUNK_PAYLOAD];
    let frame = protocol::build_frame(12.5, 2, &jpeg);
    let chunks = match chunk::encode(chunk::Kind::Picture, 8, &frame) {
        Ok(chunks) => chunks,
        Err(error) => {
            return CheckResult::fail("chunk-picture", None, format!("encode: {error}"));
        }
    };
    if chunks.len() != 2 {
        return CheckResult::fail(
            "chunk-picture",
            None,
            format!("expected 2 chunks, got {}", chunks.len()),
        );
    }
    let header = protocol::hex(&chunks[0][..chunk::HEADER_LEN]);
    if header != CHUNK_PICTURE_HEADER {
        return CheckResult::fail(
            "chunk-picture",
            Some(header.clone()),
            format!("expected {CHUNK_PICTURE_HEADER}, got {header}"),
        );
    }

    let mut reassembler = chunk::Reassembler::new();
    let mut message = None;
    for chunk in &chunks {
        match reassembler.push(chunk) {
            Ok(completed) => {
                if completed.is_some() {
                    message = completed;
                }
            }
            Err(error) => {
                return CheckResult::fail(
                    "chunk-picture",
                    Some(header),
                    format!("reassemble: {error}"),
                );
            }
        }
    }

    match message {
        Some(message)
            if message.kind == chunk::Kind::Picture
                && message.msg == 8
                && message.payload.starts_with(&[0x44, 0x49, 0x56, 0x4D])
                && message.payload == frame =>
        {
            CheckResult::pass("chunk-picture", Some(header))
        }
        Some(message) => CheckResult::fail(
            "chunk-picture",
            Some(header),
            format!(
                "reassembled {} bytes that do not start with DIVM",
                message.payload.len()
            ),
        ),
        None => CheckResult::fail(
            "chunk-picture",
            Some(header),
            "the two parts did not complete the message".to_string(),
        ),
    }
}

/// Every pure conformance check, in the order `--selftest` prints them.
pub fn pure_checks() -> Vec<CheckResult> {
    vec![
        check_frame_header(),
        check_input_batch(),
        check_chunk_json(),
        check_chunk_picture(),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_pass(check: CheckResult) {
        assert!(check.ok, "{}: {:?}", check.name, check.detail);
    }

    #[test]
    fn the_frame_header_vector_matches_the_contract() {
        let check = check_frame_header();
        assert_pass(check.clone());
        assert_eq!(check.vector.as_deref(), Some(FRAME_HEADER_VECTOR));
    }

    #[test]
    fn the_input_batch_has_exactly_five_events() {
        assert_pass(check_input_batch());
    }

    #[test]
    fn the_json_chunk_vector_matches_and_reassembles() {
        let check = check_chunk_json();
        assert_pass(check.clone());
        assert_eq!(check.vector.as_deref(), Some(CHUNK_JSON_HEADER));
    }

    #[test]
    fn the_picture_chunk_vector_splits_in_two_and_reassembles() {
        let check = check_chunk_picture();
        assert_pass(check.clone());
        assert_eq!(check.vector.as_deref(), Some(CHUNK_PICTURE_HEADER));
    }

    #[test]
    fn every_pure_check_passes() {
        let checks = pure_checks();
        assert_eq!(checks.len(), 4);
        for check in checks {
            assert_pass(check);
        }
    }
}
