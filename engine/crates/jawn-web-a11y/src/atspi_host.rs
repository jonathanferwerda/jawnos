//! Host-side AT-SPI accessibility service for a running jawn-web host window
//! (A9 remaining, job 00000313).
//!
//! The bridge in `atspi_bridge.rs` answers AT-SPI calls for one `AtspiWalker`
//! snapshot, and the example runner (`examples/jawn_web_atspi.rs`) proved the
//! live session-bus path. A real host owns the page on its own thread, so this
//! module holds the shared state between the host loop and a bus thread:
//!
//! - the host loop calls `AtspiHost::refresh` with the page's current
//!   `AtspiWalker` snapshot whenever the page or layout changed;
//! - the bus thread serves the session accessibility bus with `serve_host`,
//!   rebuilding the `AtspiBridge` from the latest snapshot for every call;
//! - a screen reader's `Action.DoAction`/`Component.GrabFocus` is recorded as a
//!   `HostA11yRequest`; the host loop drains it with `take_request` and applies
//!   it to the live DOM (`focus_accessibility_node`/`activate_accessibility_node`).
//!
//! The state machine is pure and tested here; `serve_host` is `#[cfg(unix)]`
//! like the bus code it drives.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use crate::accessibility::AtspiWalker;

/// What a screen reader asked the host to do on a snapshot handle.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostA11yRequest {
    /// `Component.GrabFocus` on the accessible handle.
    Focus(usize),
    /// `Action.DoAction` on the accessible handle.
    Activate(usize),
}

#[derive(Debug, Default)]
struct AtspiHostState {
    walker: AtspiWalker,
    pending: VecDeque<HostA11yRequest>,
    refreshes: u64,
    requests: u64,
}

/// Shared state between the host loop and the AT-SPI bus thread.
#[derive(Clone, Debug, Default)]
pub struct AtspiHost {
    state: Arc<Mutex<AtspiHostState>>,
}

impl AtspiHost {
    /// A service holding the first snapshot (usually the page's initial tree).
    pub fn new(walker: AtspiWalker) -> AtspiHost {
        let host = AtspiHost::default();
        host.refresh(walker);
        host
    }

    /// Publish the page's current accessibility tree. The host loop calls this
    /// after a pump or layout change; the next AT-SPI call answers from it.
    pub fn refresh(&self, walker: AtspiWalker) {
        if let Ok(mut state) = self.state.lock() {
            state.walker = walker;
            state.refreshes += 1;
        }
    }

    /// The latest snapshot the bus thread serves.
    pub fn snapshot(&self) -> AtspiWalker {
        self.state
            .lock()
            .map(|state| state.walker.clone())
            .unwrap_or_default()
    }

    /// How many snapshots the host loop has published.
    pub fn refreshes(&self) -> u64 {
        self.state.lock().map(|state| state.refreshes).unwrap_or(0)
    }

    /// A screen reader asked to activate `handle`: recorded for the host loop
    /// and answered true when the handle exists in the current snapshot.
    pub fn request_activate(&self, handle: usize) -> bool {
        self.record(HostA11yRequest::Activate(handle))
    }

    /// A screen reader asked to focus `handle`: recorded for the host loop and
    /// answered true when the handle exists in the current snapshot.
    pub fn request_focus(&self, handle: usize) -> bool {
        self.record(HostA11yRequest::Focus(handle))
    }

    fn record(&self, request: HostA11yRequest) -> bool {
        let Ok(mut state) = self.state.lock() else {
            return false;
        };
        let handle = match request {
            HostA11yRequest::Focus(handle) | HostA11yRequest::Activate(handle) => handle,
        };
        if state.walker.entry(handle).is_none() {
            return false;
        }
        state.pending.push_back(request);
        state.requests += 1;
        true
    }

    /// Drain the next request for the host loop to apply to the live DOM.
    pub fn take_request(&self) -> Option<HostA11yRequest> {
        self.state.lock().ok().and_then(|mut state| state.pending.pop_front())
    }

    /// How many requests the bus has recorded.
    pub fn requests(&self) -> u64 {
        self.state.lock().map(|state| state.requests).unwrap_or(0)
    }
}

#[cfg(unix)]
mod unix_serve {
    use super::*;
    use crate::atspi_bridge::{serve_with_actions, AtspiBridge, BusConnection};

    /// Serve the session accessibility bus for a host window: answer one AT-SPI
    /// call at a time, each against the host's latest snapshot, until
    /// `max_messages` (0 serves until the connection closes). Activation and
    /// focus requests are recorded on `host` for the host loop to apply; the
    /// boolean answer is the AT-SPI reply.
    pub fn serve_host(
        connection: &mut BusConnection,
        host: &AtspiHost,
        bus_name: &str,
        max_messages: usize,
    ) -> Result<usize, String> {
        let mut served = 0usize;
        while max_messages == 0 || served < max_messages {
            let bridge = AtspiBridge::new(host.snapshot()).with_bus_name(bus_name.to_string());
            let mut on_activate = |handle: usize| host.request_activate(handle);
            let mut on_focus = |handle: usize| host.request_focus(handle);
            served += serve_with_actions(connection, &bridge, &mut on_activate, &mut on_focus, 1)?;
        }
        Ok(served)
    }
}

#[cfg(unix)]
pub use unix_serve::serve_host;

#[cfg(test)]
mod tests {
    use super::*;

    fn page() -> &'static str {
        r#"<html><head><title>Host</title></head><body>
            <h1>Host a11y</h1><label for="n">Name</label><input id="n"><button>Go</button>
        </body></html>"#
    }

    fn walker() -> AtspiWalker {
        let dom = jawn_web_dom::dom::Dom::parse(page());
        crate::accessibility::build_accessibility_tree(&dom).atspi_walker()
    }

    #[test]
    fn refresh_publishes_the_latest_snapshot() {
        let host = AtspiHost::new(walker());
        assert_eq!(host.refreshes(), 1);
        let entries = host.snapshot().entries().len();
        assert!(entries > 3, "entries={entries}");
        let smaller = jawn_web_dom::dom::Dom::parse("<html><body><p>one</p></body></html>");
        let tree = crate::accessibility::build_accessibility_tree(&smaller);
        host.refresh(tree.atspi_walker());
        assert_eq!(host.refreshes(), 2);
        assert!(host.snapshot().entries().len() < entries);
    }

    #[test]
    fn focus_and_activate_queue_requests_for_the_host_loop() {
        let host = AtspiHost::new(walker());
        let entries = host.snapshot().entries().to_vec();
        let button = entries
            .iter()
            .find(|entry| entry.role == crate::accessibility::Role::Button)
            .expect("button entry");
        let input = entries
            .iter()
            .find(|entry| entry.role == crate::accessibility::Role::TextBox)
            .expect("text field entry");
        assert!(host.request_activate(button.handle));
        assert!(host.request_focus(input.handle));
        assert_eq!(host.requests(), 2);
        assert_eq!(
            host.take_request(),
            Some(HostA11yRequest::Activate(button.handle))
        );
        assert_eq!(
            host.take_request(),
            Some(HostA11yRequest::Focus(input.handle))
        );
        assert_eq!(host.take_request(), None);
    }

    #[test]
    fn unknown_handles_are_refused_and_not_queued() {
        let host = AtspiHost::new(walker());
        assert!(!host.request_activate(0));
        assert!(!host.request_focus(9999));
        assert_eq!(host.requests(), 0);
        assert_eq!(host.take_request(), None);
    }
}
