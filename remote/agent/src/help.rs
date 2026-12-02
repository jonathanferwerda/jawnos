//! Customer-initiated remote help.
//!
//! A customer with no House of their own opens the installed app and asks the
//! public switch for a code: `POST /v1/remote/help` answers one eight-character
//! code, a waiting room, and a one-use pass for the agent. The code lives five
//! minutes and works once. The customer reads it to the person helping them;
//! that person redeems it in JawnOS, the House joins the room as the viewer,
//! and the customer sees **Allow remote control from <House name>?** before
//! anything is captured or injected.
//!
//! This module is the pure half: the mint URL and reply, the wording the
//! customer sees, and how the House's name is read from a room frame. The
//! windows are in `crate::ui` (Windows only); `crate::room` owns the ordering
//! that keeps capture and input off until Allow.

use std::time::{Duration, Instant};

use serde_json::Value;

/// The public switch's anonymous help mint.
pub const HELP_PATH: &str = "/v1/remote/help";
/// The production switch. `--switch` overrides it for a test.
pub const DEFAULT_SWITCH: &str = "https://thejunderground.com";

/// The warning under the code, in the customer's words.
pub const WARNING: &str =
    "Read this code to the person helping you. Only give it to someone you called.";
/// The code window's title.
pub const CODE_TITLE: &str = "JawnOS Remote Help";
/// The literal button that starts capture and input.
pub const ALLOW_BUTTON: &str = "Allow remote control";
/// The literal button that ends the request without sharing anything.
pub const DENY_BUTTON: &str = "Deny";
/// The Stop button on the indicator that remains after Allow.
pub const STOP_BUTTON: &str = "Stop";

/// The agent grant and the code are one-use: a socket that drops before the
/// data channel cannot be retried with the same code. The app says this and
/// exits; a new launch mints a new code.
pub const ONE_USE_MESSAGE: &str =
    "This code can only be used once. Open the app again for a new code.";
/// Deny/Stop: nothing was shared, and no retry happens on this code.
pub const DENIED_MESSAGE: &str = "Remote control was denied. Nothing was shared.";

/// The switch's answer to the mint. The pass is a credential: it is never
/// logged or shown.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HelpMint {
    pub code: String,
    /// `<handle>/<room>` as the switch names it (`help/help-<hex>`).
    pub room: String,
    /// The complete room socket URL, including its one-use `?grant=`.
    pub agent_ws: String,
    /// The same grant, separately, for `room::run`.
    pub agent_pass: String,
    pub expires: Option<i64>,
    pub handle: Option<String>,
}

impl HelpMint {
    /// The room part of `<handle>/<room>`, for a name in the window.
    pub fn room_name(&self) -> Option<&str> {
        self.room.rsplit_once('/').map(|(_, room)| room)
    }
}

/// `https://<switch>/v1/remote/help`. A bare host is taken as `https://`; an
/// explicit `http://` is kept for a loopback test, exactly like the session
/// fetch.
pub fn mint_url(switch: &str) -> Result<String, String> {
    let base = switch.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err("the switch address is empty".to_string());
    }
    let base = if base.starts_with("http://") || base.starts_with("https://") {
        base.to_string()
    } else {
        format!("https://{base}")
    };
    Ok(format!("{base}{HELP_PATH}"))
}

/// Parse the mint reply. A refusal carries the switch's error code so the app
/// can say what happened rather than "bad JSON".
pub fn parse_help_mint(body: &str) -> Result<HelpMint, String> {
    let value: Value = serde_json::from_str(body)
        .map_err(|_| "the switch did not answer with JSON".to_string())?;
    let obj = value
        .as_object()
        .ok_or_else(|| "the switch did not answer with a help code".to_string())?;
    if obj.get("ok").and_then(Value::as_bool) != Some(true) {
        let code = obj
            .get("error")
            .and_then(|error| error.get("code"))
            .and_then(Value::as_str)
            .or_else(|| obj.get("error").and_then(Value::as_str))
            .unwrap_or("the switch refused the help request");
        return Err(code.to_string());
    }
    let text = |key: &str| obj.get(key).and_then(Value::as_str).map(str::to_string);
    let code = text("code").ok_or_else(|| "the help reply names no code".to_string())?;
    let room = text("room").ok_or_else(|| "the help reply names no room".to_string())?;
    let agent_ws =
        text("agent_ws").ok_or_else(|| "the help reply names no room socket".to_string())?;
    let agent_pass =
        text("agent_pass").ok_or_else(|| "the help reply has no agent pass".to_string())?;
    if code.is_empty() || room.is_empty() || agent_ws.is_empty() || agent_pass.is_empty() {
        return Err("the help reply is incomplete".to_string());
    }
    if !code.chars().all(|c| c.is_ascii_alphanumeric()) {
        return Err("the help code is not alphanumeric".to_string());
    }
    Ok(HelpMint {
        code,
        room,
        agent_ws,
        agent_pass,
        expires: obj.get("expires").and_then(Value::as_i64),
        handle: text("handle"),
    })
}

/// Mint a code through the switch. The call is blocking (native-tls before the
/// tokio runtime), like the session fetch.
pub fn fetch_help_mint(url: &str, insecure: bool, timeout_secs: u64) -> Result<HelpMint, String> {
    let body = crate::session::post_json(url, "{}", insecure, timeout_secs)?;
    parse_help_mint(&body)
}

/// The House's display name from a room `join`/`hello` frame. The switch puts
/// the House's `name` on the frame; `subject` and `handle` are the fallbacks,
/// and a frame with none of them names "the person helping you".
pub fn house_name(frame: &Value) -> Option<String> {
    for key in ["name", "display_name", "display", "subject", "handle"] {
        if let Some(text) = frame.get(key).and_then(Value::as_str) {
            let cleaned = printable(text);
            if !cleaned.is_empty() {
                return Some(cleaned);
            }
        }
    }
    None
}

/// The consent question the Allow window asks. It names the House, or a plain
/// "the person helping you" when the switch carried no name.
pub fn allow_text(house: Option<&str>) -> String {
    let house = house
        .map(printable)
        .filter(|text| !text.is_empty())
        .unwrap_or_else(|| "the person helping you".to_string());
    format!("Allow remote control from {house}?")
}

/// Keep a switch-supplied name printable in a window: no control characters,
/// collapsed whitespace, at most 80 characters.
fn printable(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for ch in value.chars() {
        if ch.is_control() {
            if !out.ends_with(' ') {
                out.push(' ');
            }
        } else {
            out.push(ch);
        }
    }
    out.trim().chars().take(80).collect()
}

/// How long to wait between join attempts while the switch's room is not yet
/// ready. A mint can answer a moment before the room is visible, and the House
/// may not have redeemed the code yet; the code window stays up while this
/// retries, until the code's own expiry.
pub const RETRY_INTERVAL: Duration = Duration::from_secs(2);

/// The last moment to keep retrying the join. It is the mint's expiry, capped
/// at the code's five minutes and two seconds short so the grant is not spent
/// on a request that would arrive after it expires. A mint without an expiry
/// gets the full five minutes.
pub fn connect_deadline(expires: Option<i64>, now_epoch: i64, now: Instant) -> Instant {
    let remaining = match expires {
        Some(expires) => (expires - now_epoch).max(0) as u64,
        None => 300,
    };
    now + Duration::from_secs(remaining.min(300).saturating_sub(2))
}

/// A status that means "the room is not ready yet", not "this grant is bad".
/// The switch answers 404 while the waiting room is still being created; 410
/// means the code is gone and must not be retried.
pub fn retryable_status(status: u16) -> bool {
    matches!(status, 404 | 425 | 429 | 502 | 503 | 504)
}

pub fn expired_status(status: u16) -> bool {
    status == 410
}

/// Whether the switch says the code/grant is gone, rather than not ready.
pub fn expired_connect_error(error: &tokio_tungstenite::tungstenite::Error) -> bool {
    matches!(
        error,
        tokio_tungstenite::tungstenite::Error::Http(response)
            if expired_status(response.status().as_u16())
    )
}

/// Whether a failed room dial is worth another attempt while the code lives.
pub fn retryable_connect_error(error: &tokio_tungstenite::tungstenite::Error) -> bool {
    match error {
        tokio_tungstenite::tungstenite::Error::Http(response) => {
            retryable_status(response.status().as_u16())
        }
        // A refused or reset connection is a transient network state; the
        // deadline still bounds the wait.
        tokio_tungstenite::tungstenite::Error::Io(_) => true,
        _ => false,
    }
}

/// The two windows a help session opens. On a non-Windows host there is no
/// desktop to ask on, so the handle cannot be opened; `room::run` is still
/// compiled there for the host tests.
pub struct CodeWindowHandle {
    #[cfg(windows)]
    window: crate::ui::CodeWindow,
}

impl CodeWindowHandle {
    /// Open the code window; the receiver resolves when the customer presses
    /// Cancel or closes it.
    pub fn open(code: &str) -> Result<(Self, tokio::sync::mpsc::UnboundedReceiver<()>), String> {
        #[cfg(windows)]
        {
            let (window, cancel) = crate::ui::CodeWindow::open(code, WARNING, CODE_TITLE)?;
            Ok((Self { window }, cancel))
        }
        #[cfg(not(windows))]
        {
            let _ = code;
            Err("the help window needs a Windows desktop".to_string())
        }
    }

    pub fn close(&self) {
        #[cfg(windows)]
        self.window.close();
    }
}

/// The Allow/Deny window once a House is in the room.
pub struct AllowWindowHandle {
    #[cfg(windows)]
    window: crate::ui::AllowWindow,
}

impl AllowWindowHandle {
    /// Open the Allow window; the receiver answers `true` for Allow and `false`
    /// for Deny or a close.
    pub fn open(
        house: Option<&str>,
    ) -> Result<(Self, tokio::sync::mpsc::UnboundedReceiver<bool>), String> {
        #[cfg(windows)]
        {
            let (window, decision) = crate::ui::AllowWindow::open(&allow_text(house))?;
            Ok((Self { window }, decision))
        }
        #[cfg(not(windows))]
        {
            let _ = house;
            Err("the help window needs a Windows desktop".to_string())
        }
    }

    pub fn close(&self) {
        #[cfg(windows)]
        self.window.close();
    }
}

/// Show a fatal help error and return. No credential or code is passed here.
pub fn show_error(message: &str) {
    #[cfg(windows)]
    crate::ui::show_error(CODE_TITLE, message);
    #[cfg(not(windows))]
    let _ = message;
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const REPLY: &str = r#"{"ok":true,"code":"ABCD1234","room":"help/help-9f2c","agent_ws":"wss://thejunderground.com/v1/rooms/help/help-9f2c/ws?grant=pass","agent_pass":"JG1.pass","expires":1900000000,"handle":"help"}"#;

    #[test]
    fn the_mint_url_names_the_help_path() {
        assert_eq!(
            mint_url("thejunderground.com").unwrap(),
            "https://thejunderground.com/v1/remote/help"
        );
        assert_eq!(
            mint_url("https://thejunderground.com/").unwrap(),
            "https://thejunderground.com/v1/remote/help"
        );
        assert_eq!(
            mint_url("http://127.0.0.1:4100").unwrap(),
            "http://127.0.0.1:4100/v1/remote/help"
        );
        assert!(mint_url("  ").is_err());
    }

    #[test]
    fn a_mint_names_the_code_room_and_pass() {
        let mint = parse_help_mint(REPLY).unwrap();
        assert_eq!(mint.code, "ABCD1234");
        assert_eq!(mint.room, "help/help-9f2c");
        assert_eq!(mint.room_name(), Some("help-9f2c"));
        assert_eq!(mint.agent_pass, "JG1.pass");
        assert_eq!(mint.handle.as_deref(), Some("help"));
        assert_eq!(mint.expires, Some(1_900_000_000));
        assert!(mint.agent_ws.contains("grant="));
    }

    #[test]
    fn a_refused_mint_carries_the_switch_code() {
        assert_eq!(
            parse_help_mint(r#"{"ok":false,"error":{"code":"rate_limited"}}"#),
            Err("rate_limited".to_string())
        );
        assert_eq!(
            parse_help_mint(r#"{"ok":false,"error":"closed"}"#),
            Err("closed".to_string())
        );
    }

    #[test]
    fn an_incomplete_or_odd_mint_is_refused() {
        assert!(parse_help_mint(r#"{"ok":true,"code":"ABCD1234"}"#).is_err());
        assert!(parse_help_mint(r#"{"ok":true,"code":"AB CD","room":"help/x","agent_ws":"wss://x","agent_pass":"p"}"#).is_err());
        assert!(parse_help_mint("not json").is_err());
    }

    #[test]
    fn the_code_window_carries_the_warning() {
        assert!(WARNING.contains("Read this code to the person helping you"));
        assert!(WARNING.contains("Only give it to someone you called"));
        assert_eq!(CODE_TITLE, "JawnOS Remote Help");
    }

    #[test]
    fn allow_names_the_house_and_uses_the_literal_button() {
        assert_eq!(
            allow_text(Some("Dorinda's House")),
            "Allow remote control from Dorinda's House?"
        );
        assert_eq!(
            allow_text(None),
            "Allow remote control from the person helping you?"
        );
        assert_eq!(ALLOW_BUTTON, "Allow remote control");
        assert_eq!(DENY_BUTTON, "Deny");
        assert_eq!(STOP_BUTTON, "Stop");
    }

    #[test]
    fn the_house_name_prefers_the_switch_name() {
        assert_eq!(
            house_name(&json!({"type":"join","name":"Acme House","subject":"acme"})).as_deref(),
            Some("Acme House")
        );
        assert_eq!(
            house_name(&json!({"type":"join","subject":"acme"})).as_deref(),
            Some("acme")
        );
        assert_eq!(
            house_name(&json!({"type":"join","handle":"acme"})).as_deref(),
            Some("acme")
        );
        assert_eq!(house_name(&json!({"type":"join"})), None);
    }

    #[test]
    fn a_name_cannot_carry_control_characters() {
        let name = house_name(&json!({"name":"Acme\nHouse\u{7}"})).unwrap();
        assert_eq!(name, "Acme House");
    }

    #[test]
    fn the_one_use_failure_sends_the_customer_back_to_the_app() {
        assert!(
            ONE_USE_MESSAGE
                .to_lowercase()
                .contains("open the app again")
        );
        assert!(ONE_USE_MESSAGE.contains("used once"));
        assert!(DENIED_MESSAGE.contains("Nothing was shared"));
    }

    #[test]
    fn a_not_ready_room_is_retried_and_a_gone_code_is_not() {
        assert!(retryable_status(404));
        assert!(retryable_status(503));
        assert!(!retryable_status(410));
        assert!(!retryable_status(401));
        assert!(expired_status(410));
        assert!(!expired_status(404));
    }

    #[test]
    fn the_retry_deadline_follows_the_mint_expiry() {
        let now = Instant::now();
        assert_eq!(
            connect_deadline(None, 0, now),
            now + Duration::from_secs(298)
        );
        assert_eq!(
            connect_deadline(Some(100), 70, now),
            now + Duration::from_secs(28)
        );
        assert_eq!(connect_deadline(Some(100), 200, now), now);
        assert_eq!(
            connect_deadline(Some(10_000), 0, now),
            now + Duration::from_secs(298)
        );
    }
}
