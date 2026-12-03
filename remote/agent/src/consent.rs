//! The customer's side of a session: consent and the local Stop.
//!
//! §7 of `docs/remote-desktop-protocol.md` says the agent MUST show a visible
//! local indicator while a session is live and MUST have a local stop that
//! works without the viewer. This module holds the parts that do not touch the
//! OS — the name shown to the customer, the consent decision, and the wording —
//! so they can be tested on the build host. `crate::ui` is the Windows half.
//!
//! The name is never the room pass. It comes from the room URL's
//! `/v1/rooms/<handle>/<room>/ws` (see `TRANSPORT.md`) and, once the switch's
//! `hello` arrives, the verified `subject`; the query string, which carries the
//! grant, is dropped before anything is parsed.

/// What the local person chose about a session.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ConsentMode {
    /// Ask on the Windows desktop before the room is dialled.
    Prompt,
    /// Join without asking. Tests and automation use this.
    None,
}

impl ConsentMode {
    pub fn parse(value: &str) -> Result<Self, String> {
        match value.trim().to_ascii_lowercase().as_str() {
            "prompt" | "ask" | "on" | "yes" => Ok(Self::Prompt),
            "none" | "off" | "headless" | "no" | "skip" => Ok(Self::None),
            other => Err(format!(
                "unknown --consent value {other:?} (use prompt or none)"
            )),
        }
    }

    /// The default for a target: a Windows build asks, anything else cannot.
    /// Split out from `from_arg` so both answers are testable on one host.
    pub fn default_for(is_windows: bool) -> Self {
        if is_windows { Self::Prompt } else { Self::None }
    }

    pub fn from_arg(value: Option<&str>) -> Result<Self, String> {
        match value {
            Some(value) => Self::parse(value),
            None => Ok(Self::default_for(cfg!(windows))),
        }
    }

    pub fn needs_prompt(self) -> bool {
        self == Self::Prompt
    }
}

/// An explicit `--consent=prompt` on a host with no desktop is refused rather
/// than silently joining without the question the person asked for.
pub fn consent_supported(mode: ConsentMode, is_windows: bool) -> Result<(), String> {
    if mode.needs_prompt() && !is_windows {
        return Err("the consent prompt needs a Windows desktop; pass --consent=none".to_string());
    }
    Ok(())
}

/// Who and where, in the words the customer sees. No query string, no pass.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct SessionName {
    pub house: String,
    pub room: String,
}

impl SessionName {
    pub fn new(house: impl Into<String>, room: impl Into<String>) -> Self {
        Self {
            house: display(house.into(), "the house"),
            room: display(room.into(), "a remote session"),
        }
    }
}

/// Resolve the name for a session.
///
/// `subject` is the room `hello`'s verified subject and wins over the URL's
/// handle when it is present; `handle`/`room` are the `--handle`/`--room-name`
/// arguments and win over the URL only when given. Everything is taken from the
/// URL's path, never its query, so the grant cannot reach the window.
pub fn session_name(
    url: &str,
    handle: Option<&str>,
    room: Option<&str>,
    subject: Option<&str>,
) -> SessionName {
    let (url_handle, url_room) = room_path(url).unwrap_or_default();
    let house = subject
        .and_then(non_empty)
        .or_else(|| handle.and_then(non_empty))
        .unwrap_or(url_handle.as_str());
    let name_room = room.and_then(non_empty).unwrap_or(url_room.as_str());
    SessionName::new(house, name_room)
}

/// `(handle, room)` from a `/v1/rooms/<handle>/<room>/ws` path. The query is
/// dropped first; a URL without that path yields `None`.
fn room_path(url: &str) -> Option<(String, String)> {
    let path = url.split(['?', '#']).next().unwrap_or("");
    let rest = &path[path.find("/v1/rooms/")? + "/v1/rooms/".len()..];
    let mut parts = rest.split('/');
    let handle = parts.next().filter(|part| !part.is_empty())?;
    let room = parts.next().filter(|part| !part.is_empty())?;
    Some((percent_decode(handle), percent_decode(room)))
}

fn non_empty(value: &str) -> Option<&str> {
    let trimmed = value.trim();
    (!trimmed.is_empty()).then_some(trimmed)
}

/// The host of a `ws(s)://` URL, for the `--serve` path which has no room
/// path. IPv6 literals keep their brackets off; the port is dropped.
pub fn host_of(url: &str) -> String {
    let authority = url
        .split_once("://")
        .map(|(_, rest)| rest)
        .unwrap_or(url)
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("");
    let host = if let Some(rest) = authority.strip_prefix('[') {
        rest.split(']').next().unwrap_or("")
    } else {
        authority
            .rsplit_once(':')
            .map(|(host, _)| host)
            .unwrap_or(authority)
    };
    display(host.to_string(), "the viewer")
}

/// The name for `--serve`, which has no switch room: the viewer's host and a
/// generic session label.
pub fn serve_name(url: &str) -> SessionName {
    SessionName::new(host_of(url), "a direct session")
}

/// Keep a name printable in a title bar: strip control characters, collapse
/// whitespace and cap the length. It is the room's text, not ours.
fn display(value: String, fallback: &str) -> String {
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
    let trimmed = out.trim();
    if trimmed.is_empty() {
        return fallback.to_string();
    }
    trimmed.chars().take(80).collect()
}

fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            let hex = &value[index + 1..index + 3];
            if let Ok(byte) = u8::from_str_radix(hex, 16) {
                out.push(byte);
                index += 3;
                continue;
            }
        }
        out.push(bytes[index]);
        index += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// The consent question. It names the House and the room and never the pass.
pub fn prompt_text(name: &SessionName) -> String {
    format!(
        "Allow \"{}\" to view and control this screen?\n\n\
         Room: {}\n\n\
         Allow shares this screen with them until you press Stop.\n\
         Deny stays private: nothing is shared and the agent exits.",
        name.house, name.room
    )
}

pub fn prompt_title() -> &'static str {
    "JawnOS remote session"
}

pub fn indicator_title(name: &SessionName) -> String {
    format!("JawnOS remote session - {}", name.house)
}

/// The always-visible line under the Stop button.
pub fn indicator_line(name: &SessionName, connected: bool) -> String {
    let state = if connected {
        format!("Connected to {}.", name.house)
    } else {
        format!("Connecting to {}...", name.house)
    };
    format!(
        "{state}\nRoom: {}\n\nThey can see this screen until you press Stop.",
        name.room
    )
}

/// The loop's stop reason when the local person presses Stop. It says the
/// session was ended here, not by the viewer.
pub const LOCAL_STOP_REASON: &str = "stop from the local person";

/// The customer's local half of a running session: the Stop button's channel
/// and, on Windows, the indicator window. Consent is asked separately, before
/// dialing, so a Deny never opens a socket.
pub struct LocalSession {
    stop: Option<tokio::sync::mpsc::UnboundedReceiver<()>>,
    #[cfg(windows)]
    indicator: Option<crate::ui::Indicator>,
}

impl LocalSession {
    /// Ask the consent question (when the mode says so).
    ///
    /// `Ok(false)` is Deny: the caller must exit without dialing, answering an
    /// offer or capturing. `Err` means the question could not be asked on a
    /// host that was asked to ask it, and the session must not run.
    pub fn ask(mode: ConsentMode, name: &SessionName) -> Result<bool, String> {
        if !mode.needs_prompt() {
            eprintln!(
                "remote-agent: consent skipped (--consent=none); joining without asking the \
                 local person"
            );
            return Ok(true);
        }

        #[cfg(windows)]
        {
            Ok(crate::ui::ask_consent(&prompt_text(name), prompt_title()))
        }

        #[cfg(not(windows))]
        {
            let _ = name;
            Err("the consent prompt needs a Windows desktop; pass --consent=none".to_string())
        }
    }

    /// Put up the visible indicator and the Stop channel. Called once the room
    /// is joined, so its name can carry the switch's verified `subject`.
    pub fn indicator(
        mode: ConsentMode,
        name: &SessionName,
        brand: Option<crate::protocol::Brand>,
    ) -> Result<Self, String> {
        let _ = &brand;
        if !mode.needs_prompt() {
            return Ok(Self::headless());
        }

        #[cfg(windows)]
        {
            let (stop, stop_rx) = tokio::sync::mpsc::unbounded_channel();
            let indicator = crate::ui::Indicator::open(
                &indicator_title(name),
                &indicator_line(name, false),
                &indicator_line(name, true),
                stop,
                brand,
            )?;
            Ok(Self {
                stop: Some(stop_rx),
                indicator: Some(indicator),
            })
        }

        #[cfg(not(windows))]
        {
            let _ = brand;
            // `ask` already refused a prompt on this host; a headless session
            // is the only reachable case.
            let _ = name;
            Ok(Self::headless())
        }
    }

    /// No UI: the `--serve` loop, `--consent=none` and the host tests. There is
    /// no local Stop, so the session ends only on the wire or on a signal.
    pub fn headless() -> Self {
        Self {
            stop: None,
            #[cfg(windows)]
            indicator: None,
        }
    }

    /// Tests drive Stop without a desktop.
    #[cfg(test)]
    pub fn with_stop() -> (Self, tokio::sync::mpsc::UnboundedSender<()>) {
        let (stop, stop_rx) = tokio::sync::mpsc::unbounded_channel();
        (
            Self {
                stop: Some(stop_rx),
                #[cfg(windows)]
                indicator: None,
            },
            stop,
        )
    }

    /// Resolve when the local person presses Stop. Headless never resolves, so
    /// the caller can `select!` on it without waiting.
    pub async fn wait_stop(&mut self) {
        match self.stop.as_mut() {
            Some(stop) => {
                let _ = stop.recv().await;
            }
            None => std::future::pending::<()>().await,
        }
    }

    /// Tell the indicator the session state changed.
    pub fn set_connected(&self, connected: bool) {
        #[cfg(windows)]
        if let Some(indicator) = self.indicator.as_ref() {
            indicator.set_connected(connected);
        }
        #[cfg(not(windows))]
        let _ = connected;
    }

    /// Show the House viewer's webcam in the customer's indicator, when the
    /// session lets them share one. RGBA, top-down, `w * h * 4`.
    pub fn set_camera_frame(&self, rgba: &[u8], w: u32, h: u32) {
        #[cfg(windows)]
        if let Some(indicator) = self.indicator.as_ref() {
            indicator.set_camera_frame(rgba, w, h);
        }
        #[cfg(not(windows))]
        {
            let _ = (rgba, w, h);
        }
    }

    /// Drop the viewer's webcam preview.
    pub fn clear_camera_frame(&self) {
        #[cfg(windows)]
        if let Some(indicator) = self.indicator.as_ref() {
            indicator.clear_camera_frame();
        }
    }

    /// Remove the indicator when the session ends.
    pub fn close(&self) {
        #[cfg(windows)]
        if let Some(indicator) = self.indicator.as_ref() {
            indicator.close();
        }
    }
}

/// Build one UTF-16, NUL-terminated string: the Win32 wide-string form.
#[cfg(windows)]
pub(crate) fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain(std::iter::once(0)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const ROOM_URL: &str = "wss://switch.example/v1/rooms/alpha/lobby/ws";

    #[test]
    fn the_hello_subject_names_the_house_over_the_url_handle() {
        let name = session_name(ROOM_URL, None, None, Some("Alpha House"));
        assert_eq!(name.house, "Alpha House");
        assert_eq!(name.room, "lobby");
    }

    #[test]
    fn without_a_subject_the_url_handle_and_room_are_used() {
        assert_eq!(
            session_name(ROOM_URL, None, None, None),
            SessionName::new("alpha", "lobby")
        );
    }

    #[test]
    fn the_arguments_win_over_the_url() {
        let name = session_name(ROOM_URL, Some("the-house"), Some("the-room"), None);
        assert_eq!(name.house, "the-house");
        assert_eq!(name.room, "the-room");
    }

    #[test]
    fn percent_encoded_segments_are_decoded() {
        let name = session_name(
            "wss://switch.example/v1/rooms/the%20house/main%20room/ws",
            None,
            None,
            None,
        );
        assert_eq!(name.house, "the house");
        assert_eq!(name.room, "main room");
    }

    #[test]
    fn the_name_never_carries_the_grant_or_the_pass() {
        let url = "wss://switch.example/v1/rooms/alpha/lobby/ws?grant=JG1-SECRET-TICKET";
        let name = session_name(url, None, None, None);
        for text in [
            name.house.clone(),
            name.room.clone(),
            prompt_text(&name),
            indicator_title(&name),
            indicator_line(&name, false),
            indicator_line(&name, true),
        ] {
            assert!(!text.contains("SECRET"), "secret leaked in {text:?}");
            assert!(!text.contains("JG1"), "grant leaked in {text:?}");
            assert!(!text.contains("grant"), "grant field leaked in {text:?}");
        }
    }

    #[test]
    fn a_url_without_a_room_path_still_gets_a_printable_name() {
        let name = session_name("wss://switch.example/agent", None, None, None);
        assert_eq!(name, SessionName::new("the house", "a remote session"));
        assert_eq!(name.house, "the house");
        assert_eq!(name.room, "a remote session");
    }

    #[test]
    fn control_characters_cannot_reach_a_title_bar() {
        let name = session_name(ROOM_URL, None, None, Some("Alpha\nHouse\u{7}"));
        assert!(!name.house.contains('\n'));
        assert!(!name.house.contains('\u{7}'));
        assert_eq!(name.house, "Alpha House");
    }

    #[test]
    fn the_consent_question_names_the_house_and_room() {
        let name = SessionName::new("Alpha House", "lobby");
        let prompt = prompt_text(&name);
        assert!(prompt.contains("Allow \"Alpha House\""));
        assert!(prompt.contains("view and control this screen"));
        assert!(prompt.contains("Room: lobby"));
        assert!(!prompt.to_ascii_lowercase().contains("pass"));
    }

    #[test]
    fn the_indicator_says_whether_it_is_connected() {
        let name = SessionName::new("Alpha House", "lobby");
        assert!(indicator_line(&name, false).contains("Connecting to Alpha House"));
        assert!(indicator_line(&name, true).contains("Connected to Alpha House"));
        assert!(indicator_line(&name, true).contains("press Stop"));
    }

    #[test]
    fn consent_defaults_to_a_prompt_on_windows_and_off_elsewhere() {
        assert_eq!(ConsentMode::default_for(true), ConsentMode::Prompt);
        assert_eq!(ConsentMode::default_for(false), ConsentMode::None);
        assert!(ConsentMode::Prompt.needs_prompt());
        assert!(!ConsentMode::None.needs_prompt());
    }

    #[test]
    fn the_consent_flag_parses_headless_names() {
        assert_eq!(
            ConsentMode::from_arg(Some("none")).unwrap(),
            ConsentMode::None
        );
        assert_eq!(
            ConsentMode::from_arg(Some("headless")).unwrap(),
            ConsentMode::None
        );
        assert_eq!(
            ConsentMode::from_arg(Some("prompt")).unwrap(),
            ConsentMode::Prompt
        );
        assert!(ConsentMode::from_arg(Some("sometimes")).is_err());
    }

    #[test]
    fn asking_for_a_prompt_without_a_desktop_is_refused() {
        assert!(consent_supported(ConsentMode::Prompt, false).is_err());
        assert!(consent_supported(ConsentMode::Prompt, true).is_ok());
        assert!(consent_supported(ConsentMode::None, false).is_ok());
    }

    #[test]
    fn a_none_mode_allows_without_asking() {
        let name = SessionName::new("Alpha House", "lobby");
        // No UI is touched: the headless answer is immediate and positive.
        assert_eq!(LocalSession::ask(ConsentMode::None, &name), Ok(true));
    }

    #[test]
    fn a_local_stop_wakes_the_session() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("runtime");
        runtime.block_on(async {
            let (mut local, stop) = LocalSession::with_stop();
            stop.send(()).expect("stop channel");
            tokio::time::timeout(std::time::Duration::from_secs(1), local.wait_stop())
                .await
                .expect("Stop must wake the session loop");
        });
    }

    #[test]
    fn the_serve_name_uses_the_viewer_host() {
        assert_eq!(
            serve_name("wss://viewer.example:8443/agent"),
            SessionName::new("viewer.example", "a direct session")
        );
        assert_eq!(
            serve_name("ws://[::1]:3000/agent"),
            SessionName::new("::1", "a direct session")
        );
        assert_eq!(
            host_of("wss://viewer.example/agent?grant=SECRET"),
            "viewer.example"
        );
    }

    #[test]
    fn the_local_stop_reason_names_the_local_person() {
        assert_eq!(LOCAL_STOP_REASON, "stop from the local person");
        assert!(!LOCAL_STOP_REASON.contains("viewer"));
    }
}
