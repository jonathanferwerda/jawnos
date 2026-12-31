//! Persistent line protocol for `jawn-utility bridge`.
//!
//! One JSON request per line on stdin, one flushed JSON response per line on
//! stdout, until EOF. Each request is an object carrying `mode` (default
//! `plan`) and the mode's usual request fields; the response is the mode's
//! normal JSON result. An empty or whitespace-only line is skipped, and a
//! malformed line or an unknown mode answers `{"ok":false,"error":"..."}`
//! without ending the session.

use crate::{run_mode_state, State};
use serde_json::{json, Value};
use std::io::{BufRead, Write};

/// Serve one JSON request per line from `reader`, answering each on `writer`
/// with a flushed JSON line, until EOF. Returns the number of lines answered
/// (empty lines are skipped and not counted). Stateful modes (`schedule` /
/// `due`) keep their cached schedule in one `State` for the session.
pub fn serve<R: BufRead, W: Write>(reader: R, writer: W) -> std::io::Result<usize> {
    let mut out = writer;
    let mut served = 0usize;
    let mut state = State::default();
    for line in reader.lines() {
        let line = line?;
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let response = match serde_json::from_str::<Value>(trimmed) {
            Ok(value) => answer(&value, &mut state),
            Err(e) => json!({"ok": false, "error": format!("invalid JSON: {e}")}),
        };
        let text = serde_json::to_string(&response).unwrap_or_else(|_| "null".to_string());
        writeln!(out, "{text}")?;
        out.flush()?;
        served += 1;
    }
    Ok(served)
}

/// Answer one parsed request: take its `mode` (default `plan`), strip `mode`
/// from the payload (or read a nested `request` value, which `encode` needs),
/// and dispatch through the same `run_mode` the single-shot CLI uses so the
/// result stays byte-identical.
fn answer(value: &Value, state: &mut State) -> Value {
    let Some(obj) = value.as_object() else {
        return json!({"ok": false, "error": "request must be a JSON object"});
    };
    let mode = obj.get("mode").and_then(Value::as_str).unwrap_or("plan");
    let input = match obj.get("request") {
        Some(inner) => inner.clone(),
        None => {
            let mut copy = obj.clone();
            copy.remove("mode");
            Value::Object(copy)
        }
    };
    match run_mode_state(mode, &input, state) {
        Ok(out) => out,
        Err(e) => json!({"ok": false, "error": e}),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn session(input: &str) -> (usize, Vec<Value>) {
        let mut out: Vec<u8> = Vec::new();
        let served = serve(Cursor::new(input.to_string()), &mut out).expect("serve");
        let text = String::from_utf8(out).expect("utf8 output");
        let lines: Vec<Value> = text
            .lines()
            .map(|l| serde_json::from_str(l).expect("each response is one JSON line"))
            .collect();
        assert_eq!(served, lines.len(), "serve counts each answered line");
        (served, lines)
    }

    #[test]
    fn two_valid_requests_in_one_session() {
        let input = concat!(
            "{\"mode\":\"policy\",\"job\":\"git_sync\",\"base_interval\":3600,\"policy\":{\"sync_cadence_seconds\":120}}\n",
            "{\"mode\":\"fingerprint\",\"sig1\":{\"alpha\":{\"interval\":60,\"toggle\":\"on\"}}}\n",
        );
        let (served, out) = session(input);
        assert_eq!(served, 2);
        assert_eq!(out[0]["job"], "git_sync");
        assert_eq!(out[0]["interval"], 120);
        assert!(out[1].get("fingerprint").and_then(Value::as_str).is_some());
        assert!(out[1].get("stable").is_some());
    }

    #[test]
    fn default_mode_is_plan() {
        let input = "{\"controls\":{\"sig1\":{\"alpha\":{\"interval\":60,\"toggle\":\"on\"}}},\"machine\":\"sig1\",\"now\":60000}\n";
        let (_, out) = session(input);
        assert_eq!(out[0]["machine"], "sig1");
        assert_eq!(out[0]["selected"], json!(["alpha"]));
    }

    #[test]
    fn malformed_line_then_valid_still_answers() {
        let input = "not json\n{\"mode\":\"window\",\"samples\":[],\"new\":50}\n";
        let (_, out) = session(input);
        assert_eq!(out[0]["ok"], false);
        assert!(out[0]["error"].as_str().unwrap_or("").contains("invalid JSON"));
        assert_eq!(out[1]["average"], 50);
    }

    #[test]
    fn unknown_mode_answers_error_and_continues() {
        let input = "{\"mode\":\"nonsense\"}\n{\"mode\":\"encode\",\"request\":[1,2]}\n";
        let (_, out) = session(input);
        assert_eq!(out[0]["ok"], false);
        assert!(out[0]["error"].as_str().unwrap_or("").contains("unknown mode"));
        assert_eq!(out[1]["encoded"], "[1,2]");
    }

    #[test]
    fn empty_lines_are_skipped() {
        let input = "\n   \n{\"mode\":\"encode\",\"request\":7}\n\n";
        let (served, out) = session(input);
        assert_eq!(served, 1);
        assert_eq!(out.len(), 1);
        assert_eq!(out[0]["encoded"], "7");
    }

    #[test]
    fn nested_request_is_accepted() {
        let input = "{\"mode\":\"window\",\"request\":{\"samples\":[10,20],\"new\":30,\"limit\":3}}\n";
        let (_, out) = session(input);
        assert_eq!(out[0]["window"], json!([10, 20, 30]));
        assert_eq!(out[0]["average"], 20);
    }

    #[test]
    fn eof_ends_the_session() {
        let mut out: Vec<u8> = Vec::new();
        let served = serve(Cursor::new(String::new()), &mut out).expect("serve");
        assert_eq!(served, 0);
        assert!(out.is_empty());
    }

    #[test]
    fn schedule_then_due_uses_the_cached_row_and_anchor_deltas() {
        let input = concat!(
            "{\"mode\":\"schedule\",\"key\":\"k1\",\"row\":{\"alpha\":{\"interval\":60,\"toggle\":\"on\",\"last_run\":1000},\"__batch_groups\":[{\"id\":\"fast\",\"seconds\":900}]}}\n",
            "{\"mode\":\"due\",\"key\":\"k1\",\"now\":60000,\"pass_cap\":2,\"selection\":1}\n",
            // move alpha's anchor on: its next slot becomes 120000
            "{\"mode\":\"due\",\"key\":\"k1\",\"now\":60000,\"anchors\":[[\"alpha\",61000,0]]}\n",
            // no cached key and no inline row: an error that does not end the session
            "{\"mode\":\"due\",\"key\":\"missing\",\"now\":60000}\n",
            "{\"mode\":\"encode\",\"request\":1}\n",
        );
        let (served, out) = session(input);
        assert_eq!(served, 5);
        assert_eq!(out[0]["ok"], true);
        assert_eq!(out[0]["key"], "k1");
        assert_eq!(out[0]["jobs"], 1);
        assert_eq!(out[1]["ok"], true);
        assert_eq!(out[1]["eff"], json!([["alpha", 60000]]));
        assert_eq!(out[1]["due"], json!([["alpha", 60000]]));
        assert_eq!(out[1]["selected"], json!(["alpha"]));
        // after the anchor delta the pace is unchanged (no eff delta) and
        // alpha's slot moves to its next 60 s grid point
        assert_eq!(out[2]["eff"], json!([]));
        assert_eq!(out[2]["due"], json!([["alpha", 120000]]));
        assert_eq!(out[3]["ok"], false);
        assert!(out[3]["error"].as_str().unwrap_or("").contains("due needs"));
        assert_eq!(out[4]["encoded"], "1");
    }

    #[test]
    fn due_applies_the_caller_policy_and_accepts_an_inline_row() {
        let input = concat!(
            "{\"mode\":\"due\",\"now\":60000,\"row\":{\"alpha\":{\"interval\":60,\"toggle\":\"on\",\"last_run\":59000}},\"policy\":{\"phone_saver\":true}}\n",
            "{\"mode\":\"schedule\",\"key\":\"k2\",\"row\":{\"git_sync\":{\"interval\":1800,\"toggle\":\"on\",\"group\":\"slow\"},\"navigation\":{\"interval\":240,\"toggle\":\"on\"}}}
",
            "{\"mode\":\"due\",\"key\":\"k2\",\"now\":60000,\"policy\":{\"sync_cadence_seconds\":30,\"navigation_pace_seconds\":45}}\n",
        );
        let (_, out) = session(input);
        // 60 s stretched by the phone saver to the 300 s floor
        assert_eq!(out[0]["eff"], json!([["alpha", 300000]]));
        assert_eq!(out[0]["due"], json!([["alpha", 300000]]));
        // git_sync takes the 30 s cadence; navigation takes the 45 s pace
        let eff = out[2]["eff"].as_array().expect("eff");
        let by_name = |n: &str| eff.iter().find(|j| j[0] == n).cloned().expect("job");
        assert_eq!(by_name("git_sync")[1], 30000);
        assert_eq!(by_name("navigation")[1], 45000);
    }
}
