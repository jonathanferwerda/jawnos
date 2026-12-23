//! The Manager state/action protocol: one JSON object per line.
//!
//! The Manager sends a `state` snapshot describing a screen's items and the
//! host answers with `action` messages when the scene turns input into an
//! action. The transport is deliberately line-oriented so the same messages can
//! cross a pipe, a socket or a WebSocket without a schema registry.

use crate::geometry::Rect;
use crate::json::{self, Json};
use crate::pixel::Color;
use crate::scene::{Node, Scene};
use crate::text::text_size;

pub const PROTOCOL_VERSION: u32 = 1;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Panel,
    Text,
    Button,
}

impl Role {
    pub fn as_str(self) -> &'static str {
        match self {
            Role::Panel => "panel",
            Role::Text => "text",
            Role::Button => "button",
        }
    }

    pub fn parse(value: &str) -> Option<Role> {
        match value {
            "panel" => Some(Role::Panel),
            "text" => Some(Role::Text),
            "button" => Some(Role::Button),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UiItem {
    pub id: String,
    pub role: Role,
    pub rect: Rect,
    pub text: String,
    pub color: Color,
    pub text_color: Color,
    pub scale: i32,
    pub radius: i32,
    pub action: Option<String>,
}

impl UiItem {
    pub fn panel(id: &str, rect: Rect, color: Color) -> UiItem {
        UiItem {
            id: id.into(),
            role: Role::Panel,
            rect,
            text: String::new(),
            color,
            text_color: Color::BLACK,
            scale: 1,
            radius: 0,
            action: None,
        }
    }

    pub fn text(id: &str, rect: Rect, text: &str, color: Color, scale: i32) -> UiItem {
        UiItem {
            id: id.into(),
            role: Role::Text,
            rect,
            text: text.into(),
            color,
            text_color: Color::BLACK,
            scale: scale.max(1),
            radius: 0,
            action: None,
        }
    }

    pub fn button(
        id: &str,
        rect: Rect,
        text: &str,
        color: Color,
        text_color: Color,
        action: &str,
    ) -> UiItem {
        UiItem {
            id: id.into(),
            role: Role::Button,
            rect,
            text: text.into(),
            color,
            text_color,
            scale: 1,
            radius: 0,
            action: Some(action.into()),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct UiState {
    pub app: String,
    pub title: String,
    pub revision: u64,
    pub items: Vec<UiItem>,
}

impl UiState {
    /// Replace the scene with nodes for this state.
    pub fn apply_to(&self, scene: &mut Scene) {
        scene.clear();
        for item in &self.items {
            match item.role {
                Role::Panel => {
                    let mut node = Node::fill(item.rect, item.color).with_item_id(&item.id);
                    if item.radius > 0 {
                        node = Node::rounded(item.rect, item.radius, item.color)
                            .with_item_id(&item.id);
                    }
                    if let Some(action) = &item.action {
                        node = node.with_action(action);
                    }
                    scene.insert(node);
                }
                Role::Text => {
                    let mut node = Node::text(
                        item.rect,
                        &item.text,
                        item.color,
                        item.scale,
                    )
                    .with_item_id(&item.id);
                    if let Some(action) = &item.action {
                        node = node.with_action(action);
                    }
                    scene.insert(node);
                }
                Role::Button => {
                    let mut background = if item.radius > 0 {
                        Node::rounded(item.rect, item.radius, item.color)
                    } else {
                        Node::fill(item.rect, item.color)
                    }
                    .with_item_id(&item.id);
                    if let Some(action) = &item.action {
                        background = background.with_action(action);
                    }
                    scene.insert(background);

                    if !item.text.is_empty() {
                        let (width, height) = text_size(&item.text, item.scale);
                        let x = item.rect.x + (item.rect.width - width).max(0) / 2;
                        let y = item.rect.y + (item.rect.height - height).max(0) / 2;
                        let bounds = Rect::new(x, y, width.max(1), height.max(1))
                            .intersect(item.rect);
                        let mut label = Node::text(
                            bounds,
                            &item.text,
                            item.text_color,
                            item.scale,
                        )
                        .with_item_id(&item.id);
                        if let Some(action) = &item.action {
                            label = label.with_action(action);
                        }
                        scene.insert(label);
                    }
                }
            }
        }
    }

    pub fn to_json(&self) -> Json {
        Json::Obj(vec![
            ("type".into(), Json::Str("state".into())),
            ("app".into(), Json::Str(self.app.clone())),
            ("title".into(), Json::Str(self.title.clone())),
            ("revision".into(), Json::Int(self.revision as i64)),
            (
                "items".into(),
                Json::Arr(self.items.iter().map(item_to_json).collect()),
            ),
        ])
    }

    pub fn from_json(value: &Json) -> Result<UiState, String> {
        let app = required_str(value, "app")?;
        let title = required_str(value, "title")?;
        let revision = required_i64(value, "revision")? as u64;
        let items = value
            .get("items")
            .and_then(Json::as_arr)
            .ok_or_else(|| "state needs an items array".to_string())?
            .iter()
            .map(item_from_json)
            .collect::<Result<Vec<_>, _>>()?;
        Ok(UiState {
            app,
            title,
            revision,
            items,
        })
    }
}

fn item_to_json(item: &UiItem) -> Json {
    Json::Obj(vec![
        ("id".into(), Json::Str(item.id.clone())),
        ("role".into(), Json::Str(item.role.as_str().into())),
        (
            "rect".into(),
            Json::Arr(vec![
                Json::Int(item.rect.x as i64),
                Json::Int(item.rect.y as i64),
                Json::Int(item.rect.width as i64),
                Json::Int(item.rect.height as i64),
            ]),
        ),
        ("text".into(), Json::Str(item.text.clone())),
        ("color".into(), Json::Str(color_to_hex(item.color))),
        (
            "text_color".into(),
            Json::Str(color_to_hex(item.text_color)),
        ),
        ("scale".into(), Json::Int(item.scale as i64)),
        ("radius".into(), Json::Int(item.radius as i64)),
        (
            "action".into(),
            item.action
                .as_ref()
                .map(|value| Json::Str(value.clone()))
                .unwrap_or(Json::Null),
        ),
    ])
}

fn item_from_json(value: &Json) -> Result<UiItem, String> {
    let id = required_str(value, "id")?;
    let role_name = required_str(value, "role")?;
    let role = Role::parse(&role_name)
        .ok_or_else(|| format!("unknown item role '{role_name}'"))?;
    let rect_values = value
        .get("rect")
        .and_then(Json::as_arr)
        .ok_or_else(|| "item needs a rect array".to_string())?;
    if rect_values.len() != 4 {
        return Err("rect needs [x,y,width,height]".into());
    }
    let mut coords = [0i32; 4];
    for (index, entry) in rect_values.iter().enumerate() {
        coords[index] = entry
            .as_i64()
            .ok_or_else(|| "rect entries must be integers".to_string())?
            as i32;
    }
    let text = value
        .get("text")
        .and_then(Json::as_str)
        .unwrap_or("")
        .to_string();
    let color = value
        .get("color")
        .and_then(Json::as_str)
        .map(parse_hex_color)
        .transpose()?
        .unwrap_or(Color::WHITE);
    let text_color = value
        .get("text_color")
        .and_then(Json::as_str)
        .map(parse_hex_color)
        .transpose()?
        .unwrap_or(Color::BLACK);
    let scale = value
        .get("scale")
        .and_then(Json::as_i64)
        .unwrap_or(1) as i32;
    let radius = value
        .get("radius")
        .and_then(Json::as_i64)
        .unwrap_or(0) as i32;
    let action = match value.get("action") {
        Some(Json::Str(action)) => Some(action.clone()),
        Some(Json::Null) | None => None,
        Some(_) => return Err("action must be a string or null".into()),
    };
    Ok(UiItem {
        id,
        role,
        rect: Rect::new(coords[0], coords[1], coords[2], coords[3]),
        text,
        color,
        text_color,
        scale: scale.max(1),
        radius,
        action,
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ActionKind {
    Press,
    Release,
    Key,
    Text,
}

impl ActionKind {
    pub fn as_str(self) -> &'static str {
        match self {
            ActionKind::Press => "press",
            ActionKind::Release => "release",
            ActionKind::Key => "key",
            ActionKind::Text => "text",
        }
    }

    pub fn parse(value: &str) -> Option<ActionKind> {
        match value {
            "press" => Some(ActionKind::Press),
            "release" => Some(ActionKind::Release),
            "key" => Some(ActionKind::Key),
            "text" => Some(ActionKind::Text),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UiAction {
    pub revision: u64,
    pub kind: ActionKind,
    pub target: String,
    pub value: Option<String>,
}

impl UiAction {
    pub fn press(revision: u64, target: &str, action: &str) -> UiAction {
        UiAction {
            revision,
            kind: ActionKind::Press,
            target: target.into(),
            value: Some(action.into()),
        }
    }

    pub fn to_json(&self) -> Json {
        Json::Obj(vec![
            ("type".into(), Json::Str("action".into())),
            ("revision".into(), Json::Int(self.revision as i64)),
            ("kind".into(), Json::Str(self.kind.as_str().into())),
            ("target".into(), Json::Str(self.target.clone())),
            (
                "value".into(),
                self.value
                    .as_ref()
                    .map(|value| Json::Str(value.clone()))
                    .unwrap_or(Json::Null),
            ),
        ])
    }

    pub fn from_json(value: &Json) -> Result<UiAction, String> {
        let revision = required_i64(value, "revision")? as u64;
        let kind_name = required_str(value, "kind")?;
        let kind = ActionKind::parse(&kind_name)
            .ok_or_else(|| format!("unknown action kind '{kind_name}'"))?;
        let target = required_str(value, "target")?;
        let value = match value.get("value") {
            Some(Json::Str(text)) => Some(text.clone()),
            Some(Json::Null) | None => None,
            Some(_) => return Err("action value must be a string or null".into()),
        };
        Ok(UiAction {
            revision,
            kind,
            target,
            value,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Message {
    Hello { role: String, version: u32 },
    State(UiState),
    Action(UiAction),
    Ack { revision: u64 },
}

impl Message {
    pub fn to_line(&self) -> String {
        let json = match self {
            Message::Hello { role, version } => Json::Obj(vec![
                ("type".into(), Json::Str("hello".into())),
                ("role".into(), Json::Str(role.clone())),
                ("version".into(), Json::Int(*version as i64)),
            ]),
            Message::State(state) => state.to_json(),
            Message::Action(action) => action.to_json(),
            Message::Ack { revision } => Json::Obj(vec![
                ("type".into(), Json::Str("ack".into())),
                ("revision".into(), Json::Int(*revision as i64)),
            ]),
        };
        json.to_line()
    }

    pub fn parse_line(line: &str) -> Result<Message, String> {
        let json = json::parse(line.trim())?;
        let kind = required_str(&json, "type")?;
        match kind.as_str() {
            "hello" => Ok(Message::Hello {
                role: required_str(&json, "role")?,
                version: required_i64(&json, "version")? as u32,
            }),
            "state" => Ok(Message::State(UiState::from_json(&json)?)),
            "action" => Ok(Message::Action(UiAction::from_json(&json)?)),
            "ack" => Ok(Message::Ack {
                revision: required_i64(&json, "revision")? as u64,
            }),
            other => Err(format!("unknown message type '{other}'")),
        }
    }
}

fn required_str(value: &Json, key: &str) -> Result<String, String> {
    value
        .get(key)
        .and_then(Json::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| format!("missing string field '{key}'"))
}

fn required_i64(value: &Json, key: &str) -> Result<i64, String> {
    value
        .get(key)
        .and_then(Json::as_i64)
        .ok_or_else(|| format!("missing integer field '{key}'"))
}

pub fn color_to_hex(color: Color) -> String {
    if color.a == 255 {
        format!("#{:02x}{:02x}{:02x}", color.r, color.g, color.b)
    } else {
        format!(
            "#{:02x}{:02x}{:02x}{:02x}",
            color.r, color.g, color.b, color.a
        )
    }
}

pub fn parse_hex_color(value: &str) -> Result<Color, String> {
    let hex = value
        .strip_prefix('#')
        .ok_or_else(|| format!("colour '{value}' needs a leading #"))?;
    let digits: String = match hex.len() {
        3 => hex.chars().flat_map(|ch| [ch, ch]).collect(),
        6 | 8 => hex.to_string(),
        _ => return Err(format!("colour '{value}' needs 3, 6 or 8 hex digits")),
    };
    let parse = |start: usize| -> Result<u8, String> {
        u8::from_str_radix(&digits[start..start + 2], 16)
            .map_err(|_| format!("invalid colour '{value}'"))
    };
    let r = parse(0)?;
    let g = parse(2)?;
    let b = parse(4)?;
    let a = if digits.len() == 8 { parse(6)? } else { 255 };
    Ok(Color::rgba(r, g, b, a))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_state() -> UiState {
        let mut item = UiItem::button(
            "snooze",
            Rect::new(10, 50, 80, 24),
            "Snooze",
            Color::rgba(40, 120, 200, 255),
            Color::BLACK,
            "clock.snooze",
        );
        item.radius = 4;
        UiState {
            app: "clock".into(),
            title: "Clock".into(),
            revision: 7,
            items: vec![
                UiItem::panel("bg", Rect::new(0, 0, 200, 100), Color::BLACK),
                UiItem::text("time", Rect::new(10, 10, 100, 20), "12:00", Color::WHITE, 2),
                item,
            ],
        }
    }

    #[test]
    fn state_message_roundtrips_as_one_line() {
        let message = Message::State(sample_state());
        let line = message.to_line();
        assert!(!line.contains('\n'));
        assert_eq!(Message::parse_line(&line).unwrap(), message);
    }

    #[test]
    fn action_hello_and_ack_roundtrip() {
        for message in [
            Message::Action(UiAction::press(7, "snooze", "clock.snooze")),
            Message::Hello {
                role: "host".into(),
                version: PROTOCOL_VERSION,
            },
            Message::Ack { revision: 7 },
        ] {
            let line = message.to_line();
            assert_eq!(Message::parse_line(&line).unwrap(), message);
        }
    }

    #[test]
    fn malformed_messages_are_rejected() {
        assert!(Message::parse_line("{}").is_err());
        assert!(Message::parse_line("{\"type\":\"nope\"}").is_err());
        assert!(Message::parse_line("{\"type\":\"state\"}").is_err());
        assert!(Message::parse_line("{\"type\":\"action\",\"revision\":1,\"kind\":\"press\"}").is_err());
        assert!(parse_hex_color("white").is_err());
        assert_eq!(parse_hex_color("#fff").unwrap(), Color::WHITE);
    }

    #[test]
    fn state_applies_to_scene_with_text_and_button_action() {
        let state = sample_state();
        let mut scene = Scene::new();
        state.apply_to(&mut scene);
        let button = scene.hit_test(20, 60).expect("button is hittable");
        let node = scene.node(button).unwrap();
        assert_eq!(node.item_id.as_deref(), Some("snooze"));
        assert_eq!(node.action.as_deref(), Some("clock.snooze"));
        assert_eq!(scene.hit_test(150, 90).unwrap(), {
            // The panel is under everything.
            let mut panel = None;
            for (id, node) in scene.nodes() {
                if node.item_id.as_deref() == Some("bg") {
                    panel = Some(id);
                }
            }
            panel.unwrap()
        });
        let mut frame = crate::pixel::FrameBuffer::new(200, 100);
        scene.paint(&mut frame);
        assert_eq!(frame.pixel(0, 0), Color::BLACK);
        assert_eq!(frame.pixel(12, 12), Color::WHITE);
    }

    #[test]
    fn state_replacement_damages_old_and_new_items() {
        let state = sample_state();
        let mut scene = Scene::new();
        state.apply_to(&mut scene);
        scene.take_damage();
        let mut next = state.clone();
        next.revision = 8;
        next.items[1].text = "12:01".into();
        next.apply_to(&mut scene);
        assert!(scene.damage().is_some());
        let time = scene.hit_test(12, 12).unwrap();
        assert_eq!(
            scene.node(time).unwrap().paint,
            crate::scene::Paint::Text {
                text: "12:01".into(),
                scale: 2
            }
        );
    }
}
