//! Android notifications for the `jawn-web` host (A8 parity).
//!
//! The house app already posts its own notices through `JawnNotifyReceiver`
//! (`JawnNotify`: one app channel, one group, one small icon per app). This
//! module is the host half of that contract: the page's `Notification` API
//! and `jawnosNotifications` helper post a validated, length-capped notice
//! for first-party content only and hand it to a `NotificationTransport` the
//! Android JNI shim implements with the app's existing notification code
//! (`DeviceService.notification.post`/`remove`, or the `JAWN_NOTIFY`
//! broadcast receiver). Untrusted content is refused, a notice never carries
//! a URL outside the house Manager, and the channel/group/icon naming mirrors
//! `JawnNotify` so a Mail notice still lands in the Mail channel.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use jawn_web::{HostFunction, JsError, JsRuntime, JsValue};

/// The JS host function behind a posted notice.
pub const NOTIFY_HOST_FUNCTION: &str = "__jawn_android_notify";
/// The JS host function that cancels a posted notice by tag.
pub const NOTIFY_CANCEL_HOST_FUNCTION: &str = "__jawn_android_notify_cancel";
/// The JS host function answering whether this page may post.
pub const NOTIFY_GRANTED_HOST_FUNCTION: &str = "__jawn_android_notify_granted";

/// Channel id prefix, matching `JawnNotify.DEFAULT_CHANNEL`/`SILENT_CHANNEL`.
pub const DEFAULT_CHANNEL: &str = "jawn_notifications";
pub const SILENT_CHANNEL: &str = "jawn_notifications_silent";
/// Group key prefix, matching `JawnNotify.GROUP_PREFIX`.
pub const GROUP_PREFIX: &str = "com.jawnos.app:";

pub const MAX_TITLE_CHARS: usize = 120;
pub const MAX_BODY_CHARS: usize = 1000;
pub const MAX_TAG_CHARS: usize = 80;

/// One notice as the app's notification code receives it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AndroidNotification {
    /// Stable tag; cancelling by this tag removes the notice.
    pub tag: String,
    /// The app name the notice belongs to (`Mail`, `Clock`, ...).
    pub app: String,
    pub title: String,
    pub body: String,
    /// The app's quiet channel (`JawnNotify.SILENT_CHANNEL`).
    pub silent: bool,
    pub ongoing: bool,
    /// The house destination a tap opens (`/manager/...`), else empty.
    pub url: String,
    pub channel: String,
    pub group: String,
    pub small_icon: String,
}

impl AndroidNotification {
    /// The argument list the JNI shim forwards (`DeviceService.notification.post`
    /// / `JAWN_NOTIFY` extras).
    pub fn extras(&self) -> Vec<(&'static str, String)> {
        vec![
            ("id", self.tag.clone()),
            ("app", self.app.clone()),
            ("title", self.title.clone()),
            ("text", self.body.clone()),
            ("url", self.url.clone()),
            ("channel", self.channel.clone()),
            ("group", self.group.clone()),
            ("small_icon", self.small_icon.clone()),
            ("silent", self.silent.to_string()),
            ("ongoing", self.ongoing.to_string()),
        ]
    }
}

/// Why a notice was refused or failed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NotifyError {
    Refused,
    NoTransport,
    Transport(String),
}

impl fmt::Display for NotifyError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            NotifyError::Refused => {
                write!(f, "notifications are refused for untrusted page content")
            }
            NotifyError::NoTransport => write!(f, "notification transport is not attached"),
            NotifyError::Transport(message) => write!(f, "notification post failed: {message}"),
        }
    }
}

impl std::error::Error for NotifyError {}

/// The app-side notification seam; the Android callback transport and the
/// desktop recording transport both implement it.
pub trait NotificationTransport: Send {
    fn post(&mut self, notification: &AndroidNotification) -> Result<(), String>;
    fn cancel(&mut self, tag: &str) -> Result<(), String>;
}

/// A desktop test transport that records every posted notice and cancelled tag.
#[derive(Clone, Default)]
pub struct RecordingNotificationTransport {
    posted: Arc<Mutex<Vec<AndroidNotification>>>,
    cancelled: Arc<Mutex<Vec<String>>>,
}

impl RecordingNotificationTransport {
    pub fn new() -> RecordingNotificationTransport {
        RecordingNotificationTransport::default()
    }

    pub fn posted(&self) -> Vec<AndroidNotification> {
        self.posted.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }

    pub fn cancelled(&self) -> Vec<String> {
        self.cancelled.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }
}

impl NotificationTransport for RecordingNotificationTransport {
    fn post(&mut self, notification: &AndroidNotification) -> Result<(), String> {
        self.posted
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .push(notification.clone());
        Ok(())
    }

    fn cancel(&mut self, tag: &str) -> Result<(), String> {
        self.cancelled
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .push(tag.to_string());
        Ok(())
    }
}

/// `JawnNotify.appKey`: a stable, channel-safe key for an app name.
pub fn app_key(app: &str) -> String {
    let lowered = app.trim().to_ascii_lowercase();
    let mut key = String::new();
    let mut last_sep = true;
    for ch in lowered.chars() {
        if ch.is_ascii_alphanumeric() {
            key.push(ch);
            last_sep = false;
        } else if !last_sep {
            key.push('_');
            last_sep = true;
        }
    }
    while key.ends_with('_') {
        key.pop();
    }
    key.chars().take(40).collect()
}

/// `JawnNotify.label`: the name a person sees for an app.
pub fn app_label(app: &str) -> String {
    let key = app_key(app);
    let named = match key.as_str() {
        "mailbox" | "mail" | "email" | "inbox" => Some("Mail"),
        "box_office" => Some("Box Office"),
        "market" | "store" => Some("Market"),
        "scan" => Some("Scan"),
        "security" => Some("Security"),
        "customs" => Some("Customs"),
        "clock" => Some("Clock"),
        "me" | "" => Some("JawnOS"),
        _ => None,
    };
    if let Some(label) = named {
        return label.to_string();
    }
    let cleaned = app.trim().replace(['_', '-'], " ");
    if cleaned.is_empty() {
        return "JawnOS".to_string();
    }
    let mut out = String::new();
    for word in cleaned.split_whitespace() {
        if !out.is_empty() {
            out.push(' ');
        }
        let mut chars = word.chars();
        if let Some(first) = chars.next() {
            out.extend(first.to_uppercase());
            out.extend(chars.flat_map(|c| c.to_lowercase()));
        }
    }
    if out.is_empty() {
        "JawnOS".to_string()
    } else {
        out
    }
}

/// `JawnNotify.channelId`: the channel this app's notices use.
pub fn channel_id(app_key: &str, silent: bool) -> String {
    let base = if silent { SILENT_CHANNEL } else { DEFAULT_CHANNEL };
    if app_key.is_empty() {
        base.to_string()
    } else {
        format!("{base}__{app_key}")
    }
}

/// `JawnNotify.groupFor`: the group key that bundles one app's notices.
pub fn group_for(app_key: &str) -> String {
    if app_key.is_empty() {
        String::new()
    } else {
        format!("{GROUP_PREFIX}{app_key}")
    }
}

/// `JawnNotify.smallIcon`: the drawable name for an app's notice.
pub fn small_icon(name: &str) -> String {
    let key = app_key(name);
    let contains = |needles: &[&str]| needles.iter().any(|needle| key.contains(needle));
    let chosen = if contains(&["mail"]) || key == "inbox" {
        "ic_notify_mail"
    } else if contains(&["message", "chat", "sms"]) || key == "text" {
        "ic_notify_chat"
    } else if contains(&["clock", "alarm", "timer"]) {
        "ic_notify_clock"
    } else if contains(&["security", "customs", "lock"]) {
        "ic_notify_lock"
    } else if contains(&["box_office", "ticket"]) || key == "pass" {
        "ic_notify_ticket"
    } else if contains(&["appoint", "calendar", "schedule"]) {
        "ic_notify_calendar"
    } else if contains(&[
        "market", "store", "shop", "cart", "receipt", "payment", "budget", "wallet",
    ]) {
        "ic_notify_market"
    } else if contains(&["scan", "document", "paper"]) {
        "ic_notify_scan"
    } else if contains(&["music", "media", "song", "audio"]) {
        "ic_notify_music"
    } else if contains(&["print"]) {
        "ic_notify_print"
    } else if contains(&["phone", "call"]) {
        "ic_notify_phone"
    } else if contains(&["warning", "alert", "error", "fail"]) {
        "ic_notify_warning"
    } else if contains(&["camera", "photo", "picture"]) {
        "ic_notify_camera"
    } else if contains(&["location", "gps"]) {
        "ic_notify_location"
    } else if contains(&["download"]) {
        "ic_notify_download"
    } else if contains(&["sync", "refresh"]) {
        "ic_notify_sync"
    } else if contains(&["battery", "charge"]) {
        "ic_notify_battery"
    } else if contains(&["check", "done", "complete"]) {
        "ic_notify_check"
    } else if contains(&["info", "notice"]) {
        "ic_notify_info"
    } else {
        "ic_new_session"
    };
    chosen.to_string()
}

/// A notice destination is kept only when it stays inside the house Manager
/// (the app gate `JawnWebGuard.allowed` refuses anything else).
pub fn house_notice_url(url: &str) -> Option<String> {
    let cleaned: String = url
        .trim()
        .chars()
        .filter(|ch| !ch.is_control() && !ch.is_whitespace())
        .collect();
    if cleaned.is_empty() {
        return None;
    }
    if cleaned == "/manager" || cleaned.starts_with("/manager/") || cleaned.starts_with("/manager?")
    {
        return Some(cleaned);
    }
    None
}

fn clean_text(text: &str, cap: usize) -> String {
    text.chars()
        .map(|ch| if ch.is_control() { ' ' } else { ch })
        .take(cap)
        .collect()
}

#[derive(Default)]
struct NotifyInner {
    first_party: bool,
    transport: Option<Box<dyn NotificationTransport>>,
    posted: Vec<AndroidNotification>,
    refused: usize,
    next_id: u64,
}

/// The page notification bridge: first-party notices over a transport.
#[derive(Clone, Default)]
pub struct NotificationBridge {
    inner: Arc<Mutex<NotifyInner>>,
}

impl NotificationBridge {
    pub fn new(first_party: bool) -> NotificationBridge {
        let bridge = NotificationBridge::default();
        bridge.set_first_party(first_party);
        bridge
    }

    pub fn is_first_party(&self) -> bool {
        self.lock().first_party
    }

    pub fn set_first_party(&self, first_party: bool) {
        self.lock().first_party = first_party;
    }

    fn lock(&self) -> MutexGuard<'_, NotifyInner> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    pub fn set_transport<T: NotificationTransport + 'static>(&self, transport: T) {
        self.lock().transport = Some(Box::new(transport));
    }

    /// Post (or refresh, by tag) one notice.
    pub fn post(
        &self,
        title: &str,
        body: &str,
        app: &str,
        tag: &str,
        silent: bool,
        ongoing: bool,
        url: &str,
    ) -> Result<AndroidNotification, NotifyError> {
        let mut inner = self.lock();
        if !inner.first_party {
            inner.refused += 1;
            return Err(NotifyError::Refused);
        }
        let title = {
            let cleaned = clean_text(title, MAX_TITLE_CHARS);
            if cleaned.trim().is_empty() {
                "JawnOS".to_string()
            } else {
                cleaned.trim().to_string()
            }
        };
        let app = app.trim().to_string();
        let app_key = app_key(&app);
        let body = clean_text(body, MAX_BODY_CHARS);
        let tag = {
            let given = clean_text(tag, MAX_TAG_CHARS).trim().to_string();
            if given.is_empty() {
                inner.next_id += 1;
                format!("jawn-{}", inner.next_id)
            } else {
                given
            }
        };
        let notification = AndroidNotification {
            tag,
            app: app_label(&app),
            title,
            body,
            silent,
            ongoing,
            url: house_notice_url(url).unwrap_or_default(),
            channel: channel_id(&app_key, silent),
            group: group_for(&app_key),
            small_icon: small_icon(&app),
        };
        let Some(transport) = inner.transport.as_mut() else {
            return Err(NotifyError::NoTransport);
        };
        transport
            .post(&notification)
            .map_err(NotifyError::Transport)?;
        inner.posted.retain(|existing| existing.tag != notification.tag);
        inner.posted.push(notification.clone());
        Ok(notification)
    }

    /// Cancel a notice by tag.
    pub fn cancel(&self, tag: &str) -> Result<bool, NotifyError> {
        let mut inner = self.lock();
        if !inner.first_party {
            inner.refused += 1;
            return Err(NotifyError::Refused);
        }
        let before = inner.posted.len();
        inner.posted.retain(|notice| notice.tag != tag);
        let removed = inner.posted.len() != before;
        if let Some(transport) = inner.transport.as_mut() {
            transport.cancel(tag).map_err(NotifyError::Transport)?;
        }
        Ok(removed)
    }

    pub fn posted(&self) -> Vec<AndroidNotification> {
        self.lock().posted.clone()
    }

    pub fn refused(&self) -> usize {
        self.lock().refused
    }

    /// Install the host functions and the `Notification`/`jawnosNotifications`
    /// shim on `runtime`.
    pub fn install(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let bridge = self.clone();
        runtime.define_host_function(
            NOTIFY_HOST_FUNCTION,
            Box::new(move |args: &[JsValue]| bridge.post_from_js(args)) as HostFunction,
        )?;
        let bridge = self.clone();
        runtime.define_host_function(
            NOTIFY_CANCEL_HOST_FUNCTION,
            Box::new(move |args: &[JsValue]| {
                let tag = args.first().and_then(JsValue::as_str).unwrap_or("");
                bridge
                    .cancel(tag)
                    .map(JsValue::Bool)
                    .map_err(|error| JsError::new(error.to_string()))
            }) as HostFunction,
        )?;
        let bridge = self.clone();
        runtime.define_host_function(
            NOTIFY_GRANTED_HOST_FUNCTION,
            Box::new(move |_args: &[JsValue]| Ok(JsValue::Bool(bridge.is_first_party())))
                as HostFunction,
        )?;
        runtime.eval(NOTIFICATION_SHIM_JS)?;
        Ok(())
    }

    fn post_from_js(&self, args: &[JsValue]) -> Result<JsValue, JsError> {
        let text = |index: usize| -> String {
            args.get(index)
                .and_then(JsValue::as_str)
                .unwrap_or("")
                .to_string()
        };
        let flags = args.get(4).and_then(JsValue::as_f64).unwrap_or(0.0) as i32;
        let silent = flags & 1 != 0;
        let ongoing = flags & 2 != 0;
        let url = if flags & 4 != 0 { text(5) } else { String::new() };
        self.post(
            &text(0),
            &text(1),
            &text(3),
            &text(2),
            silent,
            ongoing,
            &url,
        )
        .map(|notice| JsValue::String(notice.tag))
        .map_err(|error| JsError::new(error.to_string()))
    }
}

/// JavaScript shim exposing `Notification` and `jawnosNotifications` over the
/// notification host functions.
pub const NOTIFICATION_SHIM_JS: &str = r#"
(function () {
  function text(value) {
    if (value === null || value === undefined) return '';
    return String(value);
  }
  function send(title, options) {
    options = options || {};
    var flags = 0;
    if (options.silent) flags = flags + 1;
    if (options.ongoing || options.requireInteraction) flags = flags + 2;
    var url = typeof options.url === 'string' ? options.url : '';
    if (url) flags = flags + 4;
    return String(__jawn_android_notify(
      text(title), text(options.body), text(options.tag), text(options.app), flags, url));
  }
  function Notification(title, options) {
    options = options || {};
    this.title = text(title);
    this.body = text(options.body);
    this.silent = !!options.silent;
    this.ongoing = !!(options.ongoing || options.requireInteraction);
    this.tag = send(title, options);
  }
  Notification.prototype.close = function () {
    try { __jawn_android_notify_cancel(text(this.tag)); } catch (error) {}
  };
  Notification.permission = __jawn_android_notify_granted() ? 'granted' : 'denied';
  Notification.requestPermission = function () {
    return Promise.resolve(Notification.permission);
  };
  globalThis.Notification = Notification;
  globalThis.jawnosNotifications = {
    get granted() { return !!__jawn_android_notify_granted(); },
    post: function (title, body, options) {
      var merged = {};
      if (options && typeof options === 'object') {
        for (var key in options) merged[key] = options[key];
      }
      merged.body = body;
      return send(title, merged);
    },
    cancel: function (tag) {
      return !!__jawn_android_notify_cancel(text(tag));
    }
  };
})();
"#;
