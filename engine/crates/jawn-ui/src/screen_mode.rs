//! Per-window screen modes: a solo protocol app screen or the coordinator.
//!
//! One engine window runs either the solo screen of one Manager app (bound to
//! its reported page-window row through the `jawnos-window:<id>` xdg app_id) or
//! the coordinator screen (the window/desk bar, `jawnos-coordinator`). A window
//! carries a `WindowProfile`; an action value `window.mode:solo`,
//! `window.mode:coordinator` or `window.mode:switch` switches that window's
//! profile. The pure decisions live here so the runner and tests share them.

use crate::protocol::{ActionKind, UiAction};

/// The xdg app_id prefix the compositor binds to a reported page-window row.
pub const PAGE_SURFACE_PREFIX: &str = "jawnos-window:";
/// The xdg app_id the desktop coordinator window advertises.
pub const COORDINATOR_APP_ID: &str = "jawnos-coordinator";
/// The window title the coordinator uses when no caller name is given.
pub const COORDINATOR_WINDOW_TITLE: &str = "JawnOS Coordinator";
/// The action a screen emits to change its window between solo and coordinator.
pub const ACTION_MODE_SWITCH: &str = "window.mode:switch";

/// Which screen a window is showing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScreenMode {
    /// One Manager app's protocol screen, bound to its page-window row.
    Solo,
    /// The desktop coordinator bar listing the compositor's windows.
    Coordinator,
}

impl ScreenMode {
    pub fn as_str(self) -> &'static str {
        match self {
            ScreenMode::Solo => "solo",
            ScreenMode::Coordinator => "coordinator",
        }
    }

    pub fn parse(value: &str) -> Option<ScreenMode> {
        match value.trim() {
            "solo" => Some(ScreenMode::Solo),
            "coordinator" => Some(ScreenMode::Coordinator),
            _ => None,
        }
    }

    pub fn other(self) -> ScreenMode {
        match self {
            ScreenMode::Solo => ScreenMode::Coordinator,
            ScreenMode::Coordinator => ScreenMode::Solo,
        }
    }
}

/// Normalise a page window id into the app_id of its content surface.
pub fn page_surface_app_id(window_id: &str) -> String {
    let token = window_id
        .split_whitespace()
        .collect::<Vec<_>>()
        .join("_");
    if token.is_empty() {
        return String::new();
    }
    format!("{}{}", PAGE_SURFACE_PREFIX, token)
}

/// One window's identity and current screen mode.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WindowProfile {
    pub mode: ScreenMode,
    /// The solo app name (also the app the coordinator returns to on switch).
    pub app: String,
    /// The compositor page-window id (`window_<timestamp>`) in solo mode.
    pub window_id: String,
    /// Optional title override for the solo window.
    pub title: String,
}

impl WindowProfile {
    pub fn new(mode: ScreenMode, app: &str, window_id: &str) -> WindowProfile {
        WindowProfile {
            mode,
            app: app.trim().to_string(),
            window_id: window_id.trim().to_string(),
            title: String::new(),
        }
    }

    /// The xdg app_id for the current mode.
    pub fn surface_app_id(&self) -> String {
        match self.mode {
            ScreenMode::Solo => page_surface_app_id(&self.window_id),
            ScreenMode::Coordinator => COORDINATOR_APP_ID.to_string(),
        }
    }

    /// The human window title for the current mode.
    pub fn window_title(&self) -> String {
        match self.mode {
            ScreenMode::Coordinator => COORDINATOR_WINDOW_TITLE.to_string(),
            ScreenMode::Solo => {
                if !self.title.trim().is_empty() {
                    self.title.trim().to_string()
                } else if !self.app.is_empty() {
                    format!("JawnOS {}", self.app)
                } else {
                    "JawnOS Protocol Screen".to_string()
                }
            }
        }
    }

    /// Switch to an explicit mode; false when the mode was already set.
    pub fn switch(&mut self, mode: ScreenMode) -> bool {
        if self.mode == mode {
            return false;
        }
        self.mode = mode;
        true
    }

    /// Apply one screen action value. Returns the new mode when it switched.
    pub fn apply_action(&mut self, action: &str) -> Option<ScreenMode> {
        let requested = match action.trim() {
            "window.mode:solo" => ScreenMode::Solo,
            "window.mode:coordinator" => ScreenMode::Coordinator,
            "window.mode:switch" | "window.mode:toggle" => self.mode.other(),
            _ => return None,
        };
        if self.switch(requested) {
            Some(requested)
        } else {
            None
        }
    }

    /// True when this action asks to switch the window mode.
    pub fn is_mode_action(&self, action: &str) -> bool {
        matches!(
            action.trim(),
            "window.mode:solo"
                | "window.mode:coordinator"
                | "window.mode:switch"
                | "window.mode:toggle"
        )
    }
}

/// True when a protocol action asks this window to switch screen mode.
pub fn action_switches_mode(action: &UiAction) -> bool {
    if let Some(value) = action.value.as_deref() {
        if matches!(
            value.trim(),
            "window.mode:solo"
                | "window.mode:coordinator"
                | "window.mode:switch"
                | "window.mode:toggle"
        ) {
            return true;
        }
    }
    if action.target.trim() == "window.mode" && action.kind == ActionKind::Press {
        return true;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    fn action(value: &str) -> UiAction {
        UiAction::press(1, "mode", value)
    }

    #[test]
    fn solo_surface_binds_to_the_page_window_id() {
        let mut profile = WindowProfile::new(ScreenMode::Solo, "widgets", "window_10");
        assert_eq!(profile.surface_app_id(), "jawnos-window:window_10");
        assert_eq!(profile.window_title(), "JawnOS widgets");
        profile.title = "Inbox".into();
        assert_eq!(profile.window_title(), "Inbox");
        profile.window_id.clear();
        assert_eq!(profile.surface_app_id(), "");
    }

    #[test]
    fn coordinator_has_its_own_app_id_and_title() {
        let profile = WindowProfile::new(ScreenMode::Coordinator, "widgets", "window_10");
        assert_eq!(profile.surface_app_id(), COORDINATOR_APP_ID);
        assert_eq!(profile.window_title(), COORDINATOR_WINDOW_TITLE);
        assert_eq!(ScreenMode::parse("solo"), Some(ScreenMode::Solo));
        assert_eq!(ScreenMode::parse(" coordinator "), Some(ScreenMode::Coordinator));
        assert_eq!(ScreenMode::parse("other"), None);
    }

    #[test]
    fn mode_actions_switch_a_window_and_toggle_changes_back() {
        let mut profile = WindowProfile::new(ScreenMode::Solo, "widgets", "window_10");
        assert_eq!(profile.apply_action("window.mode:coordinator"), Some(ScreenMode::Coordinator));
        assert_eq!(profile.surface_app_id(), COORDINATOR_APP_ID);
        assert_eq!(profile.apply_action("window.mode:coordinator"), None, "already there");
        assert_eq!(profile.apply_action("window.mode:switch"), Some(ScreenMode::Solo));
        assert_eq!(profile.surface_app_id(), "jawnos-window:window_10");
        assert_eq!(profile.apply_action("window.mode:solo"), None);
        assert_eq!(profile.apply_action("widgets.add"), None);
        assert!(profile.is_mode_action("window.mode:toggle"));
        assert!(!profile.is_mode_action("widgets.add"));
        assert!(action_switches_mode(&action("window.mode:switch")));
        assert!(action_switches_mode(&action("window.mode:solo")));
        assert!(!action_switches_mode(&action("coordinator.refresh")));
    }
}
