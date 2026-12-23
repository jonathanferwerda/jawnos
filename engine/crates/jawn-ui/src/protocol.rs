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
    Input,
    List,
    Image,
}

impl Role {
    pub fn as_str(self) -> &'static str {
        match self {
            Role::Panel => "panel",
            Role::Text => "text",
            Role::Button => "button",
            Role::Input => "input",
            Role::List => "list",
            Role::Image => "image",
        }
    }

    pub fn parse(value: &str) -> Option<Role> {
        match value {
            "panel" => Some(Role::Panel),
            "text" => Some(Role::Text),
            "button" => Some(Role::Button),
            "input" => Some(Role::Input),
            "list" => Some(Role::List),
            "image" => Some(Role::Image),
            _ => None,
        }
    }

    /// Roles that take keyboard focus and tab navigation.
    pub fn focusable(self) -> bool {
        matches!(self, Role::Button | Role::Input | Role::List)
    }
}

/// Padding inside an input field, in pixels at scale 1.
pub const INPUT_PADDING: i32 = 6;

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
    pub placeholder: String,
    pub focused: bool,
    pub clip: Option<Rect>,
    pub scroll: i32,
    pub scroll_max: i32,
    pub image: Option<String>,
    pub image_width: i32,
    pub image_height: i32,
}

impl UiItem {
    pub fn panel(id: &str, rect: Rect, color: Color) -> UiItem {
        UiItem::base(Role::Panel, id, rect, color)
    }

    pub fn text(id: &str, rect: Rect, text: &str, color: Color, scale: i32) -> UiItem {
        UiItem {
            text: text.into(),
            scale: scale.max(1),
            ..UiItem::base(Role::Text, id, rect, color)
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
            text: text.into(),
            text_color,
            action: Some(action.into()),
            ..UiItem::base(Role::Button, id, rect, color)
        }
    }

    pub fn input(
        id: &str,
        rect: Rect,
        text: &str,
        color: Color,
        text_color: Color,
        scale: i32,
    ) -> UiItem {
        UiItem {
            text: text.into(),
            text_color,
            scale: scale.max(1),
            ..UiItem::base(Role::Input, id, rect, color)
        }
    }

    pub fn list(id: &str, rect: Rect, color: Color, scroll: i32, scroll_max: i32) -> UiItem {
        UiItem {
            scroll,
            scroll_max: scroll_max.max(0),
            ..UiItem::base(Role::List, id, rect, color)
        }
    }

    pub fn image(
        id: &str,
        rect: Rect,
        data_base64: &str,
        width: i32,
        height: i32,
    ) -> UiItem {
        UiItem {
            image: Some(data_base64.into()),
            image_width: width,
            image_height: height,
            ..UiItem::base(Role::Image, id, rect, Color::TRANSPARENT)
        }
    }

    fn base(role: Role, id: &str, rect: Rect, color: Color) -> UiItem {
        UiItem {
            id: id.into(),
            role,
            rect,
            text: String::new(),
            color,
            text_color: Color::BLACK,
            scale: 1,
            radius: 0,
            action: None,
            placeholder: String::new(),
            focused: false,
            clip: None,
            scroll: 0,
            scroll_max: 0,
            image: None,
            image_width: 0,
            image_height: 0,
        }
    }

    /// The text area inside an input field, with the field's internal padding.
    pub fn input_text_bounds(&self) -> Rect {
        let scale = self.scale.max(1);
        let line_h = crate::text::GLYPH_HEIGHT * scale;
        let x = self.rect.x + INPUT_PADDING;
        let y = self.rect.y + (self.rect.height - line_h).max(0) / 2;
        let width = (self.rect.width - INPUT_PADDING * 2).max(1);
        Rect::new(x, y, width, line_h.max(1))
    }

    /// The clip a field's text and decorations use inside this item.
    pub fn input_clip(&self) -> Rect {
        match self.clip {
            Some(clip) => clip.intersect(self.rect),
            None => self.rect,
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
                    let node = if item.radius > 0 {
                        Node::rounded(item.rect, item.radius, item.color)
                    } else {
                        Node::fill(item.rect, item.color)
                    };
                    scene.insert(decorate_with_action(node, item));
                }
                Role::Text => {
                    let node = Node::text(item.rect, &item.text, item.color, item.scale);
                    scene.insert(decorate_with_action(node, item));
                }
                Role::Button => {
                    let background = if item.radius > 0 {
                        Node::rounded(item.rect, item.radius, item.color)
                    } else {
                        Node::fill(item.rect, item.color)
                    };
                    scene.insert(decorate_with_action(background, item));

                    if !item.text.is_empty() {
                        let (width, height) = text_size(&item.text, item.scale);
                        let x = item.rect.x + (item.rect.width - width).max(0) / 2;
                        let y = item.rect.y + (item.rect.height - height).max(0) / 2;
                        let bounds = Rect::new(x, y, width.max(1), height.max(1))
                            .intersect(item.rect);
                        let label =
                            Node::text(bounds, &item.text, item.text_color, item.scale);
                        scene.insert(decorate_with_action(label, item));
                    }
                }
                Role::Input => {
                    let background = if item.radius > 0 {
                        Node::rounded(item.rect, item.radius, item.color)
                    } else {
                        Node::fill(item.rect, item.color)
                    };
                    // An input focuses on press; its action field is not a press
                    // action, so the click does not submit the field.
                    scene.insert(decorate(background, item));
                    let text_bounds = item.input_text_bounds();
                    let clip = item.input_clip();
                    if !item.text.is_empty() {
                        let mut node = Node::text(
                            text_bounds,
                            &item.text,
                            item.text_color,
                            item.scale,
                        )
                        .with_item_id(&item.id);
                        node.clip = Some(clip);
                        scene.insert(node);
                    } else if !item.placeholder.is_empty() {
                        let muted = Color::rgba(
                            item.text_color.r,
                            item.text_color.g,
                            item.text_color.b,
                            128,
                        );
                        let mut node = Node::text(
                            text_bounds,
                            &item.placeholder,
                            muted,
                            item.scale,
                        )
                        .with_item_id(&item.id);
                        node.clip = Some(clip);
                        scene.insert(node);
                    }
                }
                Role::List => {
                    let background = if item.radius > 0 {
                        Node::rounded(item.rect, item.radius, item.color)
                    } else {
                        Node::fill(item.rect, item.color)
                    };
                    scene.insert(decorate(background, item));
                }
                Role::Image => {
                    let node = match &item.image {
                        Some(data) => match crate::image::decode_rgba_base64(
                            data,
                            item.image_width,
                            item.image_height,
                        ) {
                            Ok(image) => Node::image(item.rect, image),
                            Err(_) => Node::fill(item.rect, item.color),
                        },
                        None => Node::fill(item.rect, item.color),
                    };
                    scene.insert(decorate_with_action(node, item));
                }
            }
        }
        // List scrollbars paint above the rows that follow the list in the
        // item order.
        for item in &self.items {
            if item.role == Role::List {
                insert_list_scrollbar(scene, item);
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

fn decorate(mut node: Node, item: &UiItem) -> Node {
    node = node.with_item_id(&item.id);
    if let Some(clip) = item.clip {
        node.clip = Some(clip);
    }
    node
}

fn decorate_with_action(mut node: Node, item: &UiItem) -> Node {
    node = decorate(node, item);
    if let Some(action) = &item.action {
        node = node.with_action(action);
    }
    node
}

fn insert_list_scrollbar(scene: &mut Scene, item: &UiItem) {
    if item.scroll_max <= 0 || item.rect.height <= 8 || item.rect.width <= 8 {
        return;
    }
    let track = Rect::new(
        item.rect.right() - 6,
        item.rect.y + 2,
        4,
        item.rect.height - 4,
    );
    if track.is_empty() {
        return;
    }
    let mut track_node = Node::fill(
        track,
        Color::rgba(
            item.text_color.r,
            item.text_color.g,
            item.text_color.b,
            60,
        ),
    )
    .with_item_id(&item.id);
    track_node.clip = Some(item.rect);
    scene.insert(track_node);

    let content = item.rect.height as i64 + item.scroll_max as i64;
    let thumb_h = ((track.height as i64 * item.rect.height as i64) / content.max(1))
        .clamp(6, track.height as i64) as i32;
    let scroll = item.scroll.clamp(0, item.scroll_max);
    let travel = (track.height - thumb_h).max(0);
    let thumb_y = track.y
        + ((travel as i64 * scroll as i64) / item.scroll_max.max(1) as i64) as i32;
    let mut thumb_node = Node::fill(
        Rect::new(track.x, thumb_y, track.width, thumb_h),
        Color::rgba(
            item.text_color.r,
            item.text_color.g,
            item.text_color.b,
            170,
        ),
    )
    .with_item_id(&item.id);
    thumb_node.clip = Some(item.rect);
    scene.insert(thumb_node);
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
        ("placeholder".into(), Json::Str(item.placeholder.clone())),
        ("focused".into(), Json::Bool(item.focused)),
        (
            "clip".into(),
            item.clip
                .map(|rect| {
                    Json::Arr(vec![
                        Json::Int(rect.x as i64),
                        Json::Int(rect.y as i64),
                        Json::Int(rect.width as i64),
                        Json::Int(rect.height as i64),
                    ])
                })
                .unwrap_or(Json::Null),
        ),
        ("scroll".into(), Json::Int(item.scroll as i64)),
        ("scroll_max".into(), Json::Int(item.scroll_max as i64)),
        (
            "image".into(),
            item.image
                .as_ref()
                .map(|value| Json::Str(value.clone()))
                .unwrap_or(Json::Null),
        ),
        ("image_width".into(), Json::Int(item.image_width as i64)),
        ("image_height".into(), Json::Int(item.image_height as i64)),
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
    let placeholder = value
        .get("placeholder")
        .and_then(Json::as_str)
        .unwrap_or("")
        .to_string();
    let focused = json_bool(value.get("focused")).unwrap_or(false);
    let clip = match value.get("clip") {
        Some(Json::Null) | None => None,
        Some(item_value) => Some(rect_from_json(item_value, "clip")?),
    };
    let scroll = value.get("scroll").and_then(Json::as_i64).unwrap_or(0) as i32;
    let scroll_max = value
        .get("scroll_max")
        .and_then(Json::as_i64)
        .unwrap_or(0) as i32;
    let image = match value.get("image") {
        Some(Json::Str(image)) => Some(image.clone()),
        Some(Json::Null) | None => None,
        Some(_) => return Err("image must be a base64 string or null".into()),
    };
    let image_width = value
        .get("image_width")
        .and_then(Json::as_i64)
        .unwrap_or(0) as i32;
    let image_height = value
        .get("image_height")
        .and_then(Json::as_i64)
        .unwrap_or(0) as i32;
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
        placeholder,
        focused,
        clip,
        scroll,
        scroll_max: scroll_max.max(0),
        image,
        image_width,
        image_height,
    })
}

fn rect_from_json(value: &Json, name: &str) -> Result<Rect, String> {
    let values = value
        .as_arr()
        .ok_or_else(|| format!("{name} needs [x,y,width,height]"))?;
    if values.len() != 4 {
        return Err(format!("{name} needs [x,y,width,height]"));
    }
    let mut coords = [0i32; 4];
    for (index, entry) in values.iter().enumerate() {
        coords[index] = entry
            .as_i64()
            .ok_or_else(|| format!("{name} entries must be integers"))?
            as i32;
    }
    Ok(Rect::new(coords[0], coords[1], coords[2], coords[3]))
}

fn json_bool(value: Option<&Json>) -> Option<bool> {
    match value {
        Some(Json::Bool(flag)) => Some(*flag),
        Some(Json::Int(number)) => Some(*number != 0),
        Some(Json::Str(text)) => {
            Some(!matches!(text.as_str(), "" | "0" | "off" | "false"))
        }
        _ => None,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ActionKind {
    Press,
    Release,
    Key,
    Text,
    Scroll,
}

impl ActionKind {
    pub fn as_str(self) -> &'static str {
        match self {
            ActionKind::Press => "press",
            ActionKind::Release => "release",
            ActionKind::Key => "key",
            ActionKind::Text => "text",
            ActionKind::Scroll => "scroll",
        }
    }

    pub fn parse(value: &str) -> Option<ActionKind> {
        match value {
            "press" => Some(ActionKind::Press),
            "release" => Some(ActionKind::Release),
            "key" => Some(ActionKind::Key),
            "text" => Some(ActionKind::Text),
            "scroll" => Some(ActionKind::Scroll),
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
    fn widget_items_roundtrip_all_fields() {
        let mut input = UiItem::input(
            "name",
            Rect::new(10, 10, 80, 20),
            "Ada",
            Color::rgba(0x16, 0x1e, 0x2b, 255),
            Color::WHITE,
            1,
        );
        input.placeholder = "Type a name".into();
        input.focused = true;
        input.clip = Some(Rect::new(10, 10, 60, 20));
        let mut list = UiItem::list(
            "rows",
            Rect::new(10, 40, 80, 40),
            Color::BLACK,
            24,
            200,
        );
        list.text_color = Color::WHITE;
        let image = UiItem::image(
            "dot",
            Rect::new(10, 90, 16, 16),
            "/////w==",
            1,
            1,
        );
        let state = UiState {
            app: "widgets".into(),
            title: "Widgets".into(),
            revision: 3,
            items: vec![input.clone(), list.clone(), image.clone()],
        };
        let line = Message::State(state.clone()).to_line();
        let parsed = Message::parse_line(&line).unwrap();
        assert_eq!(parsed, Message::State(state));
        assert_eq!(Role::parse("input"), Some(Role::Input));
        assert_eq!(Role::parse("list"), Some(Role::List));
        assert_eq!(Role::parse("image"), Some(Role::Image));
        assert_eq!(ActionKind::parse("scroll"), Some(ActionKind::Scroll));
        assert!(Role::Input.focusable());
        assert!(!Role::Panel.focusable());
    }

    #[test]
    fn input_list_and_image_paint_and_clip_in_the_scene() {
        let mut input = UiItem::input(
            "name",
            Rect::new(0, 0, 60, 20),
            "ab",
            Color::BLACK,
            Color::WHITE,
            1,
        );
        input.placeholder = "name".into();
        let mut list = UiItem::list(
            "rows",
            Rect::new(0, 24, 60, 40),
            Color::BLACK,
            10,
            100,
        );
        list.text_color = Color::WHITE;
        let mut row = UiItem::text(
            "row_0",
            Rect::new(0, 26, 60, 10),
            "row",
            Color::RED,
            1,
        );
        row.clip = Some(Rect::new(0, 24, 30, 40));
        let image = UiItem::image("dot", Rect::new(40, 0, 8, 8), "/////w==", 1, 1);
        let state = UiState {
            app: "widgets".into(),
            title: "Widgets".into(),
            revision: 1,
            items: vec![input, list, row, image],
        };
        let mut scene = Scene::new();
        state.apply_to(&mut scene);
        let mut frame = crate::pixel::FrameBuffer::new(60, 64);
        scene.paint(&mut frame);
        assert_eq!(frame.pixel(44, 4), Color::WHITE, "the image painted");
        assert_eq!(frame.pixel(0, 30), Color::RED, "the list row painted");
        assert_eq!(frame.pixel(45, 30), Color::BLACK, "and was clipped at the list edge");
        let row_hit = scene.hit_test(5, 30).unwrap();
        assert_eq!(scene.node(row_hit).unwrap().item_id.as_deref(), Some("row_0"));
        let list_hit = scene.hit_test(45, 30).unwrap();
        assert_eq!(scene.node(list_hit).unwrap().item_id.as_deref(), Some("rows"));
        let input_hit = scene.hit_test(5, 5).unwrap();
        assert_eq!(scene.node(input_hit).unwrap().item_id.as_deref(), Some("name"));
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
