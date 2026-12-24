//! Android file chooser and download hand-off for the `jawn-web` host (A8
//! parity).
//!
//! `<input type="file">` has a host-picked selection in `jawn-web`'s forms API
//! (`Dom::set_files`). On Android the activity answers with
//! `onActivityResult(requestCode, Intent)` after the app's existing
//! `onShowFileChooser` intent (`ACTION_GET_CONTENT`/`OpenDocument`). This
//! module models that round trip: a file input opens one pending request with
//! its `multiple`/`accept` constraints and request code, the activity result
//! fills the control (capped to one file for a single-select input) and
//! dispatches `input`/`change` to JS, and a cancel clears the request.
//!
//! Downloads are the other half of the same host hand-off: a response with
//! `Content-Disposition: attachment` (or an explicit download navigation) is
//! recorded in the page's `DownloadManager` under a sanitized filename and
//! delivered to a `DownloadTransport` the Java shim implements with
//! `DownloadManager`/the app's storage. The filename never leaves the
//! download directory, and the size is capped before it crosses to Java.

use std::fmt;

use jawn_web::{
    is_attachment_response, sanitize_filename, suggested_filename, DownloadId, HttpResponse,
    JsRuntime, NodeId, Page,
};

/// The Android request code the shell uses for the file picker. Distinct from
/// the app's own codes (`REQ_FILE` 7002 in the WebView activity and the
/// permission bridge's 7301+).
pub const REQUEST_FILE_CHOOSER: i32 = 7310;

/// Largest download body this host hands to Java.
pub const MAX_DELIVERY_BYTES: usize = 64 * 1024 * 1024;

/// Why a file chooser or download hand-off was refused.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HostIoError {
    /// The node is not a `<input type="file">` or is disabled.
    NotFileInput,
    /// Another picker is already waiting for an activity result.
    AlreadyPending,
    /// No file picker is open.
    NoPendingChooser,
    /// The response is not a download (no `Content-Disposition: attachment`).
    NotDownload,
    /// The response body is over `MAX_DELIVERY_BYTES`.
    TooLarge(usize),
    /// No transport is attached to receive the file.
    NoTransport,
    Transport(String),
}

impl fmt::Display for HostIoError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            HostIoError::NotFileInput => write!(f, "the element is not an enabled file input"),
            HostIoError::AlreadyPending => write!(f, "a file chooser is already open"),
            HostIoError::NoPendingChooser => write!(f, "no file chooser is open"),
            HostIoError::NotDownload => write!(f, "the response is not an attachment download"),
            HostIoError::TooLarge(size) => {
                write!(f, "the download is {size} bytes, over the {MAX_DELIVERY_BYTES} cap")
            }
            HostIoError::NoTransport => write!(f, "no download transport is attached"),
            HostIoError::Transport(message) => write!(f, "download hand-off failed: {message}"),
        }
    }
}

impl std::error::Error for HostIoError {}

/// One open file chooser: the input, its selection rules and the activity
/// request code the result arrives under.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FileChooserRequest {
    pub node: NodeId,
    pub multiple: bool,
    /// `accept` attribute tokens, as the Android intent's MIME types.
    pub accept: Vec<String>,
    pub request_code: i32,
}

impl FileChooserRequest {
    /// Whether a pick of `count` names must be refused (single-select inputs
    /// keep only the first file).
    pub fn cap_names<'a>(&self, names: &'a [&'a str]) -> Vec<&'a str> {
        if self.multiple {
            names.to_vec()
        } else {
            names.iter().take(1).copied().collect()
        }
    }
}

/// Tracks the one open `<input type=file>` chooser for the host.
#[derive(Clone, Debug, Default)]
pub struct FileChooserBridge {
    pending: Option<FileChooserRequest>,
}

impl FileChooserBridge {
    pub fn new() -> FileChooserBridge {
        FileChooserBridge::default()
    }

    pub fn pending(&self) -> Option<&FileChooserRequest> {
        self.pending.as_ref()
    }

    pub fn is_open(&self) -> bool {
        self.pending.is_some()
    }

    /// Open the chooser for `node` (usually from a tap on the file input).
    pub fn request(
        &mut self,
        page: &Page,
        node: NodeId,
    ) -> Result<FileChooserRequest, HostIoError> {
        if page.dom.tag(node) != Some("input") || page.dom.input_type(node) != "file" {
            return Err(HostIoError::NotFileInput);
        }
        if page.dom.is_disabled(node) {
            return Err(HostIoError::NotFileInput);
        }
        if self.pending.is_some() {
            return Err(HostIoError::AlreadyPending);
        }
        let accept = page
            .dom
            .attr(node, "accept")
            .map(|value| {
                value
                    .split(',')
                    .map(|token| token.trim().to_string())
                    .filter(|token| !token.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        let request = FileChooserRequest {
            node,
            multiple: page.dom.has_attr(node, "multiple"),
            accept,
            request_code: REQUEST_FILE_CHOOSER,
        };
        self.pending = Some(request.clone());
        Ok(request)
    }

    /// Apply the activity result: `names` are the picked display names (the
    /// app already copied the files somewhere the page can name). Dispatches
    /// bubbling `input`/`change` to both the Rust listeners and the JS shim.
    pub fn apply(
        &mut self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        names: &[&str],
    ) -> Result<bool, HostIoError> {
        let Some(request) = self.pending.take() else {
            return Err(HostIoError::NoPendingChooser);
        };
        let capped = request.cap_names(names);
        let changed = page.forward_dom_events_to_js(runtime, |dom| {
            dom.set_files(request.node, &capped)
        });
        Ok(changed)
    }

    /// The person dismissed the picker (or the activity was cancelled).
    pub fn cancel(&mut self) -> Result<(), HostIoError> {
        if self.pending.take().is_none() {
            return Err(HostIoError::NoPendingChooser);
        }
        Ok(())
    }

    /// Route an `onActivityResult` to the open chooser when the request code
    /// matches; `None` leaves the result for another handler.
    pub fn accepts_request_code(&self, request_code: i32) -> bool {
        self.pending
            .as_ref()
            .map(|request| request.request_code == request_code)
            .unwrap_or(false)
    }
}

/// The app-side download seam: the Android callback transport and the desktop
/// recording transport both implement it.
pub trait DownloadTransport: Send {
    /// Hand one finished download to the platform; returns where it landed
    /// (a `DownloadManager` id or a path) for the receipt.
    fn deliver(
        &mut self,
        filename: &str,
        content_type: &str,
        bytes: &[u8],
    ) -> Result<String, String>;
}

/// A desktop test transport that records every delivered download.
#[derive(Clone, Default)]
pub struct RecordingDownloadTransport {
    deliveries: std::sync::Arc<std::sync::Mutex<Vec<(String, String, usize)>>>,
}

impl RecordingDownloadTransport {
    pub fn new() -> RecordingDownloadTransport {
        RecordingDownloadTransport::default()
    }

    /// `(filename, content_type, byte length)` for every delivered download.
    pub fn deliveries(&self) -> Vec<(String, String, usize)> {
        self.deliveries
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .clone()
    }
}

impl DownloadTransport for RecordingDownloadTransport {
    fn deliver(
        &mut self,
        filename: &str,
        content_type: &str,
        bytes: &[u8],
    ) -> Result<String, String> {
        self.deliveries
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .push((filename.to_string(), content_type.to_string(), bytes.len()));
        Ok(format!("download:{filename}"))
    }
}

/// One delivered download.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DownloadReceipt {
    pub id: DownloadId,
    pub filename: String,
    pub content_type: String,
    pub bytes: usize,
    /// Where the platform put it (a `DownloadManager` id or a path).
    pub destination: String,
}

/// Records attachment responses in the page's download manager and hands them
/// to the app's download transport.
#[derive(Default)]
pub struct DownloadBridge {
    transport: Option<Box<dyn DownloadTransport>>,
    delivered: Vec<DownloadReceipt>,
}

impl DownloadBridge {
    pub fn new() -> DownloadBridge {
        DownloadBridge::default()
    }

    pub fn set_transport<T: DownloadTransport + 'static>(&mut self, transport: T) {
        self.transport = Some(Box::new(transport));
    }

    pub fn delivered(&self) -> &[DownloadReceipt] {
        &self.delivered
    }

    /// Handle one response for a navigation/fetch: an attachment is recorded,
    /// size-checked, sanitized and delivered; an inline response is refused.
    pub fn offer(
        &mut self,
        page: &Page,
        url: &str,
        response: &HttpResponse,
    ) -> Result<DownloadReceipt, HostIoError> {
        if !is_attachment_response(response) {
            return Err(HostIoError::NotDownload);
        }
        if response.body.len() > MAX_DELIVERY_BYTES {
            return Err(HostIoError::TooLarge(response.body.len()));
        }
        let id = page
            .downloads
            .record_if_attachment(url, response)
            .ok_or(HostIoError::NotDownload)?;
        let filename = sanitize_filename(&suggested_filename(url, response));
        let content_type = response
            .headers
            .get("content-type")
            .unwrap_or("application/octet-stream")
            .to_string();
        let Some(transport) = self.transport.as_mut() else {
            return Err(HostIoError::NoTransport);
        };
        let destination = transport
            .deliver(&filename, &content_type, &response.body)
            .map_err(HostIoError::Transport)?;
        let receipt = DownloadReceipt {
            id,
            filename,
            content_type,
            bytes: response.body.len(),
            destination,
        };
        self.delivered.push(receipt.clone());
        Ok(receipt)
    }
}
