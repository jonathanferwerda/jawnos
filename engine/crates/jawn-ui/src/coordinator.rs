//! The native coordinator screen: the compositor's window list and desk as a
//! retained scene.
//!
//! The compositor `list` reply is one JSON line (see `docs/jawnos-compositor-handoff.md`).
//! `CoordinatorScreen` parses it with the in-tree JSON parser and builds a
//! `UiState` bar with the active desk, one button per visible window (page or
//! native), cycle buttons and a refresh button. Actions name the compositor
//! operation (`window.focus:page:<id>`, `window.focus:native:<id>`,
//! `coordinator.cycle:<1|-1>`, `coordinator.refresh`).

use crate::geometry::Rect;
use crate::json::{self, Json};
use crate::pixel::Color;
use crate::protocol::{UiItem, UiState};
use crate::screen_mode::ACTION_MODE_SWITCH;
use crate::text::text_size;

pub const COORDINATOR_APP: &str = "coordinator";
pub const COORDINATOR_TITLE: &str = "JawnOS Coordinator";
pub const ACTION_FOCUS_PAGE: &str = "window.focus:page:";
pub const ACTION_FOCUS_NATIVE: &str = "window.focus:native:";
pub const ACTION_CYCLE: &str = "coordinator.cycle:";
pub const ACTION_REFRESH: &str = "coordinator.refresh";

const PANEL: Color = Color::rgba(0x1b, 0x1d, 0x21, 255);
const BUTTON: Color = Color::rgba(0x24, 0x27, 0x2c, 255);
const ACCENT: Color = Color::rgba(0x3b, 0x7d, 0xdd, 255);
const INK: Color = Color::rgba(0xed, 0xed, 0xed, 255);
const MUTED: Color = Color::rgba(0x9a, 0x9a, 0x9a, 255);
const LINE: Color = Color::rgba(0x3a, 0x3f, 0x47, 255);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CoordinatorRow {
    pub kind: String,
    pub id: String,
    pub app: String,
    pub title: String,
    pub focused: bool,
    pub visible: bool,
    pub occluded: bool,
    pub mapped: bool,
    pub minimized: bool,
    pub desk: u32,
    pub stack: u64,
    pub rect: Rect,
}

impl CoordinatorRow {
    pub fn label(&self) -> String {
        if !self.title.trim().is_empty() {
            self.title.trim().to_string()
        } else if !self.app.trim().is_empty() {
            self.app.trim().to_string()
        } else {
            self.id.clone()
        }
    }

    pub fn focus_action(&self) -> String {
        let prefix = if self.kind == "page" {
            ACTION_FOCUS_PAGE
        } else {
            ACTION_FOCUS_NATIVE
        };
        format!("{prefix}{}", self.id)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CoordinatorScreen {
    pub active_desk: u32,
    pub usable: Rect,
    pub rows: Vec<CoordinatorRow>,
    pub offline: bool,
}

impl CoordinatorScreen {
    pub fn offline() -> CoordinatorScreen {
        CoordinatorScreen {
            active_desk: 1,
            usable: Rect::EMPTY,
            rows: Vec::new(),
            offline: true,
        }
    }

    pub fn from_list_line(line: &str) -> Result<CoordinatorScreen, String> {
        let value = json::parse(line.trim())?;
        CoordinatorScreen::from_list_json(&value)
    }

    pub fn from_list_json(value: &Json) -> Result<CoordinatorScreen, String> {
        if let Some(ok) = value.get("ok").and_then(Json::as_bool) {
            if !ok {
                return Err("compositor list was not ok".to_string());
            }
        }
        let active_desk = value
            .get("active_desk")
            .and_then(Json::as_i64)
            .unwrap_or(1)
            .max(1) as u32;
        let usable = parse_rect_parts(value.get("usable")).unwrap_or(Rect::EMPTY);
        let mut rows = Vec::new();
        if let Some(windows) = value.get("windows").and_then(Json::as_arr) {
            for window in windows {
                if let Some(row) = parse_row(window, active_desk) {
                    rows.push(row);
                }
            }
        }
        Ok(CoordinatorScreen {
            active_desk,
            usable,
            rows,
            offline: false,
        })
    }

    pub fn visible_rows(&self) -> Vec<&CoordinatorRow> {
        self.rows
            .iter()
            .filter(|row| {
                row.desk == self.active_desk
                    && row.visible
                    && !row.occluded
                    && !row.minimized
                    && !row.rect.is_empty()
            })
            .collect()
    }

    pub fn to_state(&self, width: i32, height: i32) -> UiState {
        let width = width.max(1);
        let height = height.max(1);
        let mut items = Vec::new();
        items.push(UiItem::panel(
            "coordinator.panel",
            Rect::new(0, 0, width, height),
            PANEL,
        ));
        if self.offline {
            items.push(UiItem::text(
                "coordinator.offline",
                Rect::new(8, 4, (width - 16).max(1), height.max(8)),
                "JawnOS coordinator (offline)",
                MUTED,
                1,
            ));
            self.push_refresh(&mut items, width, height);
            return state(items);
        }
        let bar_h = height.min(40).max(16);
        let btn_h = (bar_h - 8).clamp(12, 30);
        let btn_y = (height - btn_h) / 2;
        let desk_text = format!("JawnOS · desk {}", self.active_desk);
        let desk_w = text_size(&desk_text, 1).0.min((width / 3).max(0));
        items.push(UiItem::text(
            "coordinator.desk",
            Rect::new(8, (height - 7).max(0) / 2, desk_w.max(1), 7),
            &desk_text,
            INK,
            1,
        ));
        let mut x = 8 + desk_w + 8;
        let right_limit = width - 8;
        let refresh_w = 22.min(right_limit.saturating_sub(x));
        let refresh_x = (right_limit - refresh_w).max(x);
        let mode_w = 24.min(refresh_x.saturating_sub(x).saturating_sub(4));
        let mode_x = refresh_x.saturating_sub(4 + mode_w).max(x);
        let controls_right = if mode_w >= 12 {
            mode_x.saturating_sub(4).max(x)
        } else {
            refresh_x
        };
        let prev_w = 22.min(controls_right.saturating_sub(x));
        if prev_w >= 12 {
            items.push(UiItem::button(
                "coordinator.prev",
                Rect::new(x, btn_y, prev_w, btn_h),
                "<",
                BUTTON,
                INK,
                &format!("{ACTION_CYCLE}-1"),
            ));
            x += prev_w + 4;
        }
        let next_w = 22.min(controls_right.saturating_sub(x));
        if next_w >= 12 {
            items.push(UiItem::button(
                "coordinator.next",
                Rect::new(x, btn_y, next_w, btn_h),
                ">",
                BUTTON,
                INK,
                &format!("{ACTION_CYCLE}1"),
            ));
            x += next_w + 8;
        }
        let visible = self.visible_rows();
        let space = controls_right.saturating_sub(x + 4).max(0);
        let count = visible.len().max(1) as i32;
        let gap = 4;
        let mut room = space;
        if !visible.is_empty() {
            let per = ((space - gap * (count - 1)) / count).max(1);
            for row in visible {
                let w = per.min(240).min(room);
                if w < 18 || room < 18 {
                    break;
                }
                let label = truncate_label(&row.label(), w.saturating_sub(8));
                let colour = if row.focused { ACCENT } else { BUTTON };
                items.push(UiItem::button(
                    &format!("window.{}.{}", row.kind, row.id),
                    Rect::new(x, btn_y, w, btn_h),
                    &label,
                    colour,
                    INK,
                    &row.focus_action(),
                ));
                x += w + gap;
                room -= w + gap;
            }
        } else if room >= 60 {
            items.push(UiItem::text(
                "coordinator.empty",
                Rect::new(x + 2, (height - 7).max(0) / 2, (room - 4).max(1), 7),
                "No windows",
                MUTED,
                1,
            ));
        }
        if mode_w >= 12 {
            items.push(UiItem::button(
                "coordinator.mode",
                Rect::new(mode_x, btn_y, mode_w, btn_h),
                "App",
                BUTTON,
                INK,
                ACTION_MODE_SWITCH,
            ));
        }
        if refresh_w >= 12 {
            items.push(UiItem::button(
                "coordinator.refresh",
                Rect::new(refresh_x, btn_y, refresh_w, btn_h),
                "R",
                BUTTON,
                INK,
                ACTION_REFRESH,
            ));
        }
        items.push(UiItem::panel(
            "coordinator.rule",
            Rect::new(0, height.saturating_sub(1), width, 1),
            LINE,
        ));
        state(items)
    }

    fn push_refresh(&self, items: &mut Vec<UiItem>, width: i32, height: i32) {
        let btn_h = 20.min(height.max(12));
        let y = ((height - btn_h) / 2).max(0);
        let w = 22.min(width.saturating_sub(16));
        let mut right = width.saturating_sub(8);
        if w >= 12 {
            let x = right.saturating_sub(w);
            items.push(UiItem::button(
                "coordinator.refresh",
                Rect::new(x, y, w, btn_h),
                "R",
                BUTTON,
                INK,
                ACTION_REFRESH,
            ));
            right = x.saturating_sub(4);
        }
        let mode_w = 24.min(right.saturating_sub(8));
        if mode_w >= 12 {
            let x = right.saturating_sub(mode_w);
            items.push(UiItem::button(
                "coordinator.mode",
                Rect::new(x, y, mode_w, btn_h),
                "App",
                BUTTON,
                INK,
                ACTION_MODE_SWITCH,
            ));
        }
    }
}

fn state(items: Vec<UiItem>) -> UiState {
    UiState {
        app: COORDINATOR_APP.to_string(),
        title: COORDINATOR_TITLE.to_string(),
        revision: 1,
        items,
    }
}

fn parse_row(value: &Json, active_desk: u32) -> Option<CoordinatorRow> {
    let kind = value
        .get("kind")
        .and_then(Json::as_str)
        .unwrap_or("native")
        .to_string();
    let id = match value.get("id") {
        Some(Json::Str(text)) => text.clone(),
        Some(Json::Int(number)) => number.to_string(),
        _ => return None,
    };
    if id.is_empty() {
        return None;
    }
    let app = value
        .get("app")
        .and_then(Json::as_str)
        .unwrap_or("")
        .to_string();
    let title = value
        .get("title")
        .and_then(Json::as_str)
        .or_else(|| value.get("name").and_then(Json::as_str))
        .unwrap_or(&app)
        .to_string();
    let flag = |name: &str, default: bool| {
        value
            .get(name)
            .and_then(Json::as_bool)
            .unwrap_or(default)
    };
    let x = value.get("x").and_then(Json::as_i64).unwrap_or(0) as i32;
    let y = value.get("y").and_then(Json::as_i64).unwrap_or(0) as i32;
    let w = value.get("w").and_then(Json::as_i64).unwrap_or(0) as i32;
    let h = value.get("h").and_then(Json::as_i64).unwrap_or(0) as i32;
    let desk = value
        .get("desk")
        .and_then(Json::as_i64)
        .unwrap_or(active_desk as i64)
        .max(0) as u32;
    let stack = value.get("stack").and_then(Json::as_i64).unwrap_or(0).max(0) as u64;
    Some(CoordinatorRow {
        kind,
        id,
        app,
        title,
        focused: flag("focused", false),
        visible: flag("visible", true),
        occluded: flag("occluded", false),
        mapped: flag("mapped", true),
        minimized: flag("minimized", false),
        desk,
        stack,
        rect: Rect::new(x, y, w, h),
    })
}

fn parse_rect_parts(value: Option<&Json>) -> Option<Rect> {
    let parts = value?.as_arr()?;
    if parts.len() != 4 {
        return None;
    }
    let mut coords = [0i32; 4];
    for (index, part) in parts.iter().enumerate() {
        coords[index] = part.as_i64()? as i32;
    }
    Some(Rect::new(coords[0], coords[1], coords[2], coords[3]))
}

fn truncate_label(text: &str, max_width: i32) -> String {
    if max_width <= 0 {
        return String::new();
    }
    if text_size(text, 1).0 <= max_width {
        return text.to_string();
    }
    let ellipsis = "...";
    let budget = max_width - text_size(ellipsis, 1).0;
    if budget <= 0 {
        return ellipsis.chars().take(max_width as usize / 6).collect();
    }
    let mut out = String::new();
    for ch in text.chars() {
        let mut next = out.clone();
        next.push(ch);
        if text_size(&next, 1).0 > budget {
            break;
        }
        out = next;
    }
    out.push_str(ellipsis);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_line() -> &'static str {
        r#"{"ok":true,"backend":"jawnos-compositor","page_surfaces":true,"active_desk":1,"usable":[0,0,1280,690],"windows":[{"kind":"native","id":7,"app":"foot","name":"Terminal","title":"Terminal","x":20,"y":30,"w":600,"h":400,"focused":true,"mapped":true,"visible":true,"occluded":false,"minimized":false,"desk":1,"stack":3},{"kind":"page","id":"window_10","app":"mail","name":"Inbox","title":"Inbox","x":40,"y":70,"w":500,"h":400,"focused":false,"mapped":true,"visible":true,"occluded":false,"minimized":false,"desk":1,"stack":5},{"kind":"page","id":"window_11","app":"notes","title":"Notes","x":0,"y":0,"w":500,"h":400,"focused":false,"mapped":true,"visible":true,"occluded":true,"minimized":false,"desk":1,"stack":6},{"kind":"page","id":"window_12","app":"clock","title":"Clock","x":0,"y":0,"w":500,"h":400,"focused":false,"mapped":true,"visible":true,"occluded":false,"minimized":false,"desk":2,"stack":7}]}"#
    }

    #[test]
    fn parses_native_and_page_rows_and_filters_visible() {
        let screen = CoordinatorScreen::from_list_line(sample_line()).expect("parses");
        assert_eq!(screen.active_desk, 1);
        assert_eq!(screen.usable, Rect::new(0, 0, 1280, 690));
        assert_eq!(screen.rows.len(), 4);
        assert_eq!(screen.rows[0].kind, "native");
        assert_eq!(screen.rows[0].id, "7");
        assert!(screen.rows[0].focused);
        assert_eq!(screen.rows[1].kind, "page");
        assert_eq!(screen.rows[1].id, "window_10");
        assert!(screen.rows[2].occluded);
        let visible = screen.visible_rows();
        assert_eq!(visible.len(), 2);
        assert_eq!(visible[0].focus_action(), "window.focus:native:7");
        assert_eq!(visible[1].focus_action(), "window.focus:page:window_10");
    }

    #[test]
    fn state_has_window_desk_cycle_and_refresh_actions() {
        let screen = CoordinatorScreen::from_list_line(sample_line()).expect("parses");
        let state = screen.to_state(720, 32);
        assert_eq!(state.app, COORDINATOR_APP);
        let actions: Vec<&str> = state
            .items
            .iter()
            .filter_map(|item| item.action.as_deref())
            .collect();
        assert!(actions.contains(&"window.focus:native:7"));
        assert!(actions.contains(&"window.focus:page:window_10"));
        assert!(actions.contains(&"coordinator.cycle:-1"));
        assert!(actions.contains(&"coordinator.cycle:1"));
        assert!(actions.contains(&ACTION_REFRESH));
        assert!(actions.contains(&ACTION_MODE_SWITCH));
        let focused = state
            .items
            .iter()
            .find(|item| item.action.as_deref() == Some("window.focus:native:7"))
            .expect("focused button");
        let other = state
            .items
            .iter()
            .find(|item| item.action.as_deref() == Some("window.focus:page:window_10"))
            .expect("other button");
        assert_ne!(focused.color, other.color);
        assert!(state.items.iter().any(|item| item.text.contains("desk 1")));
    }

    #[test]
    fn malformed_and_offline_are_handled() {
        assert!(CoordinatorScreen::from_list_line("not json").is_err());
        assert!(CoordinatorScreen::from_list_line(r#"{"ok":false}"#).is_err());
        let screen = CoordinatorScreen::from_list_line(r#"{"ok":true}"#).expect("tolerates missing");
        assert_eq!(screen.active_desk, 1);
        assert!(screen.rows.is_empty());
        let offline = CoordinatorScreen::offline();
        let state = offline.to_state(200, 30);
        assert!(state.items.iter().any(|item| item.text.contains("offline")));
        assert!(state.items.iter().any(|item| item.action.as_deref() == Some(ACTION_MODE_SWITCH)));
    }

    #[test]
    fn narrow_layout_never_panics_or_goes_negative() {
        let screen = CoordinatorScreen::from_list_line(sample_line()).expect("parses");
        for (width, height) in [(1, 1), (20, 10), (80, 18), (160, 24), (720, 32)] {
            let state = screen.to_state(width, height);
            for item in &state.items {
                assert!(item.rect.x >= 0);
                assert!(item.rect.y >= 0);
            }
        }
    }
}
