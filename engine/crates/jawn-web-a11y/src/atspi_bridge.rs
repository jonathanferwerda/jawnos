//! A9.1 live AT-SPI bridge over the session D-Bus for jawn-web pages.
//!
//! `accessibility.rs` builds the tree, roles, states and an `AtspiWalker`; this
//! module connects that model to the Linux accessibility bus with a
//! dependency-free D-Bus wire codec, the EXTERNAL auth handshake and the
//! AT-SPI object tree (org.a11y.atspi.Accessible, Action, Component and Text).
//!
//! The codec and bridge are pure (no I/O) and unit-testable; `BusConnection`
//! and `serve` are `#[cfg(unix)]` and can be exercised against a scripted
//! socket or a live session bus via `connect_atspi_bus`.

use crate::accessibility::{AtspiEntry, AtspiWalker};
use jawn_web_dom::dom::Dom;

/// The object-path prefix every accessible object lives under.
pub const ATSPI_PREFIX: &str = "/org/a11y/atspi/accessible/";

pub const MESSAGE_METHOD_CALL: u8 = 1;
pub const MESSAGE_METHOD_RETURN: u8 = 2;
pub const MESSAGE_ERROR: u8 = 3;
pub const MESSAGE_SIGNAL: u8 = 4;

const FIELD_PATH: u8 = 1;
const FIELD_INTERFACE: u8 = 2;
const FIELD_MEMBER: u8 = 3;
const FIELD_ERROR_NAME: u8 = 4;
const FIELD_REPLY_SERIAL: u8 = 5;
const FIELD_DESTINATION: u8 = 6;
const FIELD_SENDER: u8 = 7;
const FIELD_SIGNATURE: u8 = 8;

const INTROSPECT_XML: &str = "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\" \"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\">\n<node><interface name=\"org.a11y.atspi.Accessible\"/><interface name=\"org.a11y.atspi.Action\"/><interface name=\"org.a11y.atspi.Component\"/><interface name=\"org.a11y.atspi.Text\"/></node>";

// ---- D-Bus values and wire types -------------------------------------------

/// One D-Bus value on the wire.
#[derive(Clone, Debug, PartialEq)]
pub enum DbusValue {
    Byte(u8),
    Bool(bool),
    Int16(i16),
    Uint16(u16),
    Int32(i32),
    Uint32(u32),
    Int64(i64),
    Uint64(u64),
    Double(f64),
    Str(String),
    ObjPath(String),
    Signature(String),
    Array(Vec<DbusValue>),
    Struct(Vec<DbusValue>),
    Variant(String, Box<DbusValue>),
    UnixFd(u32),
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum DbusType {
    Byte,
    Bool,
    Int16,
    Uint16,
    Int32,
    Uint32,
    Int64,
    Uint64,
    Double,
    Str,
    ObjPath,
    Signature,
    Array(Box<DbusType>),
    Struct(Vec<DbusType>),
    Variant,
    UnixFd,
}

impl DbusType {
    fn alignment(&self) -> usize {
        match self {
            DbusType::Byte | DbusType::Signature | DbusType::Variant => 1,
            DbusType::Int16 | DbusType::Uint16 => 2,
            DbusType::Bool
            | DbusType::Int32
            | DbusType::Uint32
            | DbusType::Str
            | DbusType::ObjPath
            | DbusType::UnixFd
            | DbusType::Array(_) => 4,
            DbusType::Int64
            | DbusType::Uint64
            | DbusType::Double
            | DbusType::Struct(_) => 8,
        }
    }
}

fn align_up(value: usize, alignment: usize) -> usize {
    if alignment <= 1 {
        return value;
    }
    let remainder = value % alignment;
    if remainder == 0 {
        value
    } else {
        value + (alignment - remainder)
    }
}

fn align_out(out: &mut Vec<u8>, alignment: usize) {
    let next = align_up(out.len(), alignment);
    if next > out.len() {
        out.resize(next, 0);
    }
}

fn align_pos(pos: &mut usize, alignment: usize) {
    *pos = align_up(*pos, alignment);
}

fn parse_signature(signature: &str) -> Result<Vec<DbusType>, String> {
    let chars: Vec<char> = signature.chars().collect();
    let mut pos = 0usize;
    let mut types = Vec::new();
    while pos < chars.len() {
        types.push(parse_type(&chars, &mut pos)?);
    }
    Ok(types)
}

fn parse_type(chars: &[char], pos: &mut usize) -> Result<DbusType, String> {
    let ch = *chars.get(*pos).ok_or_else(|| "truncated D-Bus signature".to_string())?;
    *pos += 1;
    match ch {
        'y' => Ok(DbusType::Byte),
        'b' => Ok(DbusType::Bool),
        'n' => Ok(DbusType::Int16),
        'q' => Ok(DbusType::Uint16),
        'i' => Ok(DbusType::Int32),
        'u' => Ok(DbusType::Uint32),
        'x' => Ok(DbusType::Int64),
        't' => Ok(DbusType::Uint64),
        'd' => Ok(DbusType::Double),
        's' => Ok(DbusType::Str),
        'o' => Ok(DbusType::ObjPath),
        'g' => Ok(DbusType::Signature),
        'h' => Ok(DbusType::UnixFd),
        'v' => Ok(DbusType::Variant),
        'a' => Ok(DbusType::Array(Box::new(parse_type(chars, pos)?))),
        '(' | '{' => {
            let closing = if ch == '{' { '}' } else { ')' };
            let mut fields = Vec::new();
            loop {
                match chars.get(*pos) {
                    Some(found) if *found == closing => {
                        *pos += 1;
                        break;
                    }
                    Some(_) => fields.push(parse_type(chars, pos)?),
                    None => {
                        return Err("unterminated D-Bus struct signature".to_string())
                    }
                }
            }
            Ok(DbusType::Struct(fields))
        }
        other => Err(format!("unsupported D-Bus signature type {other:?}")),
    }
}

fn write_signature(out: &mut Vec<u8>, signature: &str) {
    out.push(signature.len() as u8);
    out.extend_from_slice(signature.as_bytes());
    out.push(0);
}

fn write_string_like(out: &mut Vec<u8>, value: &str) {
    out.extend_from_slice(&(value.len() as u32).to_le_bytes());
    out.extend_from_slice(value.as_bytes());
    out.push(0);
}

fn marshal_one(ty: &DbusType, value: &DbusValue, out: &mut Vec<u8>) -> Result<(), String> {
    align_out(out, ty.alignment());
    match (ty, value) {
        (DbusType::Byte, DbusValue::Byte(v)) => out.push(*v),
        (DbusType::Bool, DbusValue::Bool(v)) => {
            out.extend_from_slice(&(if *v { 1u32 } else { 0u32 }).to_le_bytes())
        }
        (DbusType::Int16, DbusValue::Int16(v)) => out.extend_from_slice(&v.to_le_bytes()),
        (DbusType::Uint16, DbusValue::Uint16(v)) => out.extend_from_slice(&v.to_le_bytes()),
        (DbusType::Int32, DbusValue::Int32(v)) => out.extend_from_slice(&v.to_le_bytes()),
        (DbusType::Uint32, DbusValue::Uint32(v)) => out.extend_from_slice(&v.to_le_bytes()),
        (DbusType::UnixFd, DbusValue::UnixFd(v)) => out.extend_from_slice(&v.to_le_bytes()),
        (DbusType::Int64, DbusValue::Int64(v)) => out.extend_from_slice(&v.to_le_bytes()),
        (DbusType::Uint64, DbusValue::Uint64(v)) => out.extend_from_slice(&v.to_le_bytes()),
        (DbusType::Double, DbusValue::Double(v)) => out.extend_from_slice(&v.to_le_bytes()),
        (DbusType::Str, DbusValue::Str(v)) => write_string_like(out, v),
        (DbusType::ObjPath, DbusValue::ObjPath(v)) => write_string_like(out, v),
        (DbusType::Signature, DbusValue::Signature(v)) => write_signature(out, v),
        (DbusType::Array(element), DbusValue::Array(items)) => {
            let length_pos = out.len();
            out.extend_from_slice(&0u32.to_le_bytes());
            align_out(out, element.alignment());
            let start = out.len();
            for item in items {
                marshal_one(element, item, out)?;
            }
            let length = (out.len() - start) as u32;
            out[length_pos..length_pos + 4].copy_from_slice(&length.to_le_bytes());
        }
        (DbusType::Struct(types), DbusValue::Struct(items)) => {
            if types.len() != items.len() {
                return Err(format!(
                    "struct has {} fields but {} values",
                    types.len(),
                    items.len()
                ));
            }
            for (field_type, item) in types.iter().zip(items.iter()) {
                marshal_one(field_type, item, out)?;
            }
        }
        (DbusType::Variant, DbusValue::Variant(signature, inner)) => {
            write_signature(out, signature);
            let types = parse_signature(signature)?;
            if types.len() != 1 {
                return Err("a variant signature must name exactly one type".to_string());
            }
            marshal_one(&types[0], inner, out)?;
        }
        (ty, value) => return Err(format!("value {value:?} does not match type {ty:?}")),
    }
    Ok(())
}

fn marshal_body(types: &[DbusType], values: &[DbusValue], out: &mut Vec<u8>) -> Result<(), String> {
    if types.len() != values.len() {
        return Err(format!(
            "signature has {} types but {} values",
            types.len(),
            values.len()
        ));
    }
    for (ty, value) in types.iter().zip(values.iter()) {
        marshal_one(ty, value, out)?;
    }
    Ok(())
}

fn read_u32(buf: &[u8], pos: &mut usize) -> Result<u32, String> {
    if *pos + 4 > buf.len() {
        return Err("truncated D-Bus message".to_string());
    }
    let value = u32::from_le_bytes([buf[*pos], buf[*pos + 1], buf[*pos + 2], buf[*pos + 3]]);
    *pos += 4;
    Ok(value)
}

fn read_string_like(buf: &[u8], pos: &mut usize) -> Result<String, String> {
    let length = read_u32(buf, pos)? as usize;
    if *pos + length + 1 > buf.len() {
        return Err("truncated D-Bus string".to_string());
    }
    let text = std::str::from_utf8(&buf[*pos..*pos + length])
        .map_err(|err| format!("D-Bus string is not utf-8: {err}"))?
        .to_string();
    *pos += length + 1;
    Ok(text)
}

fn read_signature(buf: &[u8], pos: &mut usize) -> Result<String, String> {
    let length = *buf.get(*pos).ok_or_else(|| "truncated D-Bus signature".to_string())? as usize;
    *pos += 1;
    if *pos + length + 1 > buf.len() {
        return Err("truncated D-Bus signature".to_string());
    }
    let text = std::str::from_utf8(&buf[*pos..*pos + length])
        .map_err(|err| format!("D-Bus signature is not utf-8: {err}"))?
        .to_string();
    *pos += length + 1;
    Ok(text)
}

fn unmarshal_one(ty: &DbusType, buf: &[u8], pos: &mut usize) -> Result<DbusValue, String> {
    align_pos(pos, ty.alignment());
    match ty {
        DbusType::Byte => {
            let value = *buf.get(*pos).ok_or_else(|| "truncated D-Bus byte".to_string())?;
            *pos += 1;
            Ok(DbusValue::Byte(value))
        }
        DbusType::Bool => Ok(DbusValue::Bool(read_u32(buf, pos)? != 0)),
        DbusType::Int16 | DbusType::Uint16 => {
            if *pos + 2 > buf.len() {
                return Err("truncated D-Bus 16-bit integer".to_string());
            }
            let raw = u16::from_le_bytes([buf[*pos], buf[*pos + 1]]);
            *pos += 2;
            if matches!(ty, DbusType::Int16) {
                Ok(DbusValue::Int16(raw as i16))
            } else {
                Ok(DbusValue::Uint16(raw))
            }
        }
        DbusType::Int32 | DbusType::Uint32 | DbusType::UnixFd => {
            let raw = read_u32(buf, pos)?;
            match ty {
                DbusType::Int32 => Ok(DbusValue::Int32(raw as i32)),
                DbusType::Uint32 => Ok(DbusValue::Uint32(raw)),
                _ => Ok(DbusValue::UnixFd(raw)),
            }
        }
        DbusType::Int64 | DbusType::Uint64 | DbusType::Double => {
            if *pos + 8 > buf.len() {
                return Err("truncated D-Bus 64-bit value".to_string());
            }
            let raw = u64::from_le_bytes([
                buf[*pos],
                buf[*pos + 1],
                buf[*pos + 2],
                buf[*pos + 3],
                buf[*pos + 4],
                buf[*pos + 5],
                buf[*pos + 6],
                buf[*pos + 7],
            ]);
            *pos += 8;
            match ty {
                DbusType::Int64 => Ok(DbusValue::Int64(raw as i64)),
                DbusType::Uint64 => Ok(DbusValue::Uint64(raw)),
                _ => Ok(DbusValue::Double(f64::from_bits(raw))),
            }
        }
        DbusType::Str => Ok(DbusValue::Str(read_string_like(buf, pos)?)),
        DbusType::ObjPath => Ok(DbusValue::ObjPath(read_string_like(buf, pos)?)),
        DbusType::Signature => Ok(DbusValue::Signature(read_signature(buf, pos)?)),
        DbusType::Array(element) => {
            let length = read_u32(buf, pos)? as usize;
            align_pos(pos, element.alignment());
            let end = *pos + length;
            if end > buf.len() {
                return Err("truncated D-Bus array".to_string());
            }
            let mut items = Vec::new();
            while *pos < end {
                // Each array element is aligned relative to the message start;
                // the next element starts at `*pos` after the previous one.
                items.push(unmarshal_one(element, buf, pos)?);
            }
            if *pos != end {
                return Err("D-Bus array length did not match its elements".to_string());
            }
            Ok(DbusValue::Array(items))
        }
        DbusType::Struct(fields) => {
            let mut items = Vec::with_capacity(fields.len());
            for field in fields {
                items.push(unmarshal_one(field, buf, pos)?);
            }
            Ok(DbusValue::Struct(items))
        }
        DbusType::Variant => {
            let signature = read_signature(buf, pos)?;
            let types = parse_signature(&signature)?;
            if types.len() != 1 {
                return Err("a variant signature must name exactly one type".to_string());
            }
            let inner = unmarshal_one(&types[0], buf, pos)?;
            Ok(DbusValue::Variant(signature, Box::new(inner)))
        }
    }
}

/// One D-Bus message (a method call, method return, error or signal).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct DbusMessage {
    pub mtype: u8,
    pub flags: u8,
    pub serial: u32,
    pub path: Option<String>,
    pub interface: Option<String>,
    pub member: Option<String>,
    pub error_name: Option<String>,
    pub reply_serial: Option<u32>,
    pub destination: Option<String>,
    pub sender: Option<String>,
    pub signature: String,
    pub body: Vec<DbusValue>,
}

impl DbusMessage {
    pub fn method_call(
        serial: u32,
        destination: &str,
        path: &str,
        interface: &str,
        member: &str,
        signature: &str,
        body: Vec<DbusValue>,
    ) -> DbusMessage {
        DbusMessage {
            mtype: MESSAGE_METHOD_CALL,
            serial,
            path: Some(path.to_string()),
            interface: Some(interface.to_string()),
            member: Some(member.to_string()),
            destination: Some(destination.to_string()),
            signature: signature.to_string(),
            body,
            ..DbusMessage::default()
        }
    }

    pub fn method_return(
        serial: u32,
        reply_serial: u32,
        destination: Option<&str>,
        signature: &str,
        body: Vec<DbusValue>,
    ) -> DbusMessage {
        DbusMessage {
            mtype: MESSAGE_METHOD_RETURN,
            serial,
            reply_serial: Some(reply_serial),
            destination: destination.map(str::to_string),
            signature: signature.to_string(),
            body,
            ..DbusMessage::default()
        }
    }

    pub fn error(
        serial: u32,
        reply_serial: u32,
        destination: Option<&str>,
        error_name: &str,
        text: &str,
    ) -> DbusMessage {
        DbusMessage {
            mtype: MESSAGE_ERROR,
            serial,
            error_name: Some(error_name.to_string()),
            reply_serial: Some(reply_serial),
            destination: destination.map(str::to_string),
            signature: "s".to_string(),
            body: vec![DbusValue::Str(text.to_string())],
            ..DbusMessage::default()
        }
    }

    pub fn to_bytes(&self) -> Result<Vec<u8>, String> {
        let mut out = Vec::new();
        out.extend_from_slice(&[b'l', self.mtype, self.flags, 1]);
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&self.serial.to_le_bytes());
        // Header fields array a(yv) at offset 12.
        let fields_len_pos = out.len();
        out.extend_from_slice(&0u32.to_le_bytes());
        let fields_start = align_up(out.len(), 8);
        align_out(&mut out, 8);
        let write_field = |out: &mut Vec<u8>, code: u8, sig: &str, value: &DbusValue| -> Result<(), String> {
            align_out(out, 8);
            out.push(code);
            write_signature(out, sig);
            let types = parse_signature(sig)?;
            marshal_one(&types[0], value, out)
        };
        if let Some(path) = &self.path {
            write_field(&mut out, FIELD_PATH, "o", &DbusValue::ObjPath(path.clone()))?;
        }
        if let Some(interface) = &self.interface {
            write_field(&mut out, FIELD_INTERFACE, "s", &DbusValue::Str(interface.clone()))?;
        }
        if let Some(member) = &self.member {
            write_field(&mut out, FIELD_MEMBER, "s", &DbusValue::Str(member.clone()))?;
        }
        if let Some(error_name) = &self.error_name {
            write_field(&mut out, FIELD_ERROR_NAME, "s", &DbusValue::Str(error_name.clone()))?;
        }
        if let Some(reply_serial) = self.reply_serial {
            write_field(&mut out, FIELD_REPLY_SERIAL, "u", &DbusValue::Uint32(reply_serial))?;
        }
        if let Some(destination) = &self.destination {
            write_field(
                &mut out,
                FIELD_DESTINATION,
                "s",
                &DbusValue::Str(destination.clone()),
            )?;
        }
        if let Some(sender) = &self.sender {
            write_field(&mut out, FIELD_SENDER, "s", &DbusValue::Str(sender.clone()))?;
        }
        if !self.signature.is_empty() {
            write_field(
                &mut out,
                FIELD_SIGNATURE,
                "g",
                &DbusValue::Signature(self.signature.clone()),
            )?;
        }
        let fields_len = (out.len() - fields_start) as u32;
        out[fields_len_pos..fields_len_pos + 4].copy_from_slice(&fields_len.to_le_bytes());
        align_out(&mut out, 8);
        let body_start = out.len();
        let types = parse_signature(&self.signature)?;
        marshal_body(&types, &self.body, &mut out)?;
        let body_len = (out.len() - body_start) as u32;
        out[4..8].copy_from_slice(&body_len.to_le_bytes());
        Ok(out)
    }

    pub fn from_bytes(buf: &[u8]) -> Result<DbusMessage, String> {
        if buf.len() < 16 {
            return Err("short D-Bus message".to_string());
        }
        if buf[0] != b'l' {
            return Err("only little-endian D-Bus messages are supported".to_string());
        }
        let mtype = buf[1];
        let flags = buf[2];
        if buf[3] != 1 {
            return Err(format!("unsupported D-Bus protocol version {}", buf[3]));
        }
        let body_len = u32::from_le_bytes([buf[4], buf[5], buf[6], buf[7]]) as usize;
        let serial = u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]);
        let mut pos = 12usize;
        let fields_type = DbusType::Array(Box::new(DbusType::Struct(vec![
            DbusType::Byte,
            DbusType::Variant,
        ])));
        let fields = match unmarshal_one(&fields_type, buf, &mut pos)? {
            DbusValue::Array(items) => items,
            _ => return Err("header fields were not an array".to_string()),
        };
        let mut message = DbusMessage {
            mtype,
            flags,
            serial,
            ..DbusMessage::default()
        };
        for field in fields {
            let DbusValue::Struct(parts) = field else {
                return Err("header field was not a struct".to_string());
            };
            if parts.len() != 2 {
                return Err("header field struct must have two parts".to_string());
            }
            let code = match parts[0] {
                DbusValue::Byte(code) => code,
                _ => return Err("header field code was not a byte".to_string()),
            };
            let DbusValue::Variant(_, value) = &parts[1] else {
                return Err("header field value was not a variant".to_string());
            };
            match code {
                FIELD_PATH => {
                    if let DbusValue::ObjPath(path) = value.as_ref() {
                        message.path = Some(path.clone());
                    }
                }
                FIELD_INTERFACE => {
                    if let DbusValue::Str(text) = value.as_ref() {
                        message.interface = Some(text.clone());
                    }
                }
                FIELD_MEMBER => {
                    if let DbusValue::Str(text) = value.as_ref() {
                        message.member = Some(text.clone());
                    }
                }
                FIELD_ERROR_NAME => {
                    if let DbusValue::Str(text) = value.as_ref() {
                        message.error_name = Some(text.clone());
                    }
                }
                FIELD_REPLY_SERIAL => {
                    if let DbusValue::Uint32(value) = value.as_ref() {
                        message.reply_serial = Some(*value);
                    }
                }
                FIELD_DESTINATION => {
                    if let DbusValue::Str(text) = value.as_ref() {
                        message.destination = Some(text.clone());
                    }
                }
                FIELD_SENDER => {
                    if let DbusValue::Str(text) = value.as_ref() {
                        message.sender = Some(text.clone());
                    }
                }
                FIELD_SIGNATURE => {
                    if let DbusValue::Signature(signature) = value.as_ref() {
                        message.signature = signature.clone();
                    }
                }
                _ => {}
            }
        }
        align_pos(&mut pos, 8);
        let body_end = pos + body_len;
        if body_end > buf.len() {
            return Err("truncated D-Bus body".to_string());
        }
        let types = parse_signature(&message.signature)?;
        let mut body = Vec::with_capacity(types.len());
        for ty in &types {
            body.push(unmarshal_one(ty, buf, &mut pos)?);
        }
        message.body = body;
        Ok(message)
    }
}

// ---- AT-SPI bridge model ----------------------------------------------------

/// One AT-SPI method reply: a body signature, its values, and an optional
/// accessible handle to activate in the live DOM (for Action.DoAction).
#[derive(Clone, Debug, PartialEq)]
pub struct AtspiReply {
    pub signature: String,
    pub body: Vec<DbusValue>,
    pub activate: Option<usize>,
    pub focus: Option<usize>,
}

impl AtspiReply {
    fn plain(signature: &str, body: Vec<DbusValue>) -> AtspiReply {
        AtspiReply {
            signature: signature.to_string(),
            body,
            activate: None,
            focus: None,
        }
    }
}

/// The AT-SPI object tree for one jawn-web page's accessibility walker.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AtspiBridge {
    walker: AtspiWalker,
    bus_name: String,
}

impl AtspiBridge {
    pub fn new(walker: AtspiWalker) -> AtspiBridge {
        AtspiBridge {
            walker,
            bus_name: String::new(),
        }
    }

    pub fn for_dom(dom: &Dom) -> AtspiBridge {
        let tree = crate::accessibility::build_accessibility_tree(dom);
        AtspiBridge::new(tree.atspi_walker())
    }

    pub fn with_bus_name(mut self, bus_name: impl Into<String>) -> AtspiBridge {
        self.bus_name = bus_name.into();
        self
    }

    pub fn walker(&self) -> &AtspiWalker {
        &self.walker
    }

    pub fn object_path(&self, handle: usize) -> String {
        if handle == 1 {
            format!("{ATSPI_PREFIX}root")
        } else {
            format!("{ATSPI_PREFIX}{handle}")
        }
    }

    pub fn handle_for_path(&self, path: &str) -> Option<usize> {
        let suffix = path.strip_prefix(ATSPI_PREFIX)?;
        let handle = if suffix == "root" {
            1
        } else {
            suffix.parse::<usize>().ok()?
        };
        self.walker.entry(handle).map(|_| handle)
    }

    fn child_refs(&self, handle: usize) -> Vec<DbusValue> {
        self.walker
            .children(handle)
            .iter()
            .map(|child| {
                DbusValue::Struct(vec![
                    DbusValue::Str(self.bus_name.clone()),
                    DbusValue::ObjPath(self.object_path(*child)),
                ])
            })
            .collect()
    }

    fn app_ref(&self) -> DbusValue {
        DbusValue::Struct(vec![
            DbusValue::Str(self.bus_name.clone()),
            DbusValue::ObjPath(format!("{ATSPI_PREFIX}root")),
        ])
    }

    fn node_ref(&self, handle: usize) -> DbusValue {
        DbusValue::Struct(vec![
            DbusValue::Str(self.bus_name.clone()),
            DbusValue::ObjPath(self.object_path(handle)),
        ])
    }

    fn null_ref(&self) -> DbusValue {
        DbusValue::Struct(vec![
            DbusValue::Str(self.bus_name.clone()),
            DbusValue::ObjPath(format!("{ATSPI_PREFIX}null")),
        ])
    }

    /// Answer one AT-SPI method call on `path`.
    pub fn answer_call(
        &self,
        path: &str,
        interface: &str,
        member: &str,
        body: &[DbusValue],
    ) -> Result<AtspiReply, String> {
        let handle = self
            .handle_for_path(path)
            .ok_or_else(|| format!("unknown accessible object {path}"))?;
        let entry = self
            .walker
            .entry(handle)
            .ok_or_else(|| format!("unknown accessible handle {handle}"))?;
        let interfaces = entry.role.atspi_interfaces();
        match interface {
            "org.a11y.atspi.Accessible" => match member {
                "GetChildAtIndex" => {
                    let index = int_arg(body, 0)?;
                    let children = self.walker.children(handle);
                    let target = if index >= 0 {
                        children.get(index as usize).copied()
                    } else {
                        None
                    };
                    let reference = target
                        .map(|child| self.node_ref(child))
                        .unwrap_or_else(|| self.null_ref());
                    Ok(AtspiReply::plain("(so)", vec![reference]))
                }
                "GetChildren" => Ok(AtspiReply::plain(
                    "a(so)",
                    vec![DbusValue::Array(self.child_refs(handle))],
                )),
                "GetRole" => Ok(AtspiReply::plain(
                    "u",
                    vec![DbusValue::Uint32(atspi_role_number(
                        entry.role.atspi_role_name(),
                    ))],
                )),
                "GetRoleName" | "GetLocalizedRoleName" => Ok(AtspiReply::plain(
                    "s",
                    vec![DbusValue::Str(entry.role.atspi_role_name().to_string())],
                )),
                "GetName" => Ok(AtspiReply::plain(
                    "s",
                    vec![DbusValue::Str(entry.name.clone())],
                )),
                "GetDescription" => Ok(AtspiReply::plain(
                    "s",
                    vec![DbusValue::Str(entry.description.clone())],
                )),
                "GetState" => Ok(AtspiReply::plain(
                    "au",
                    vec![DbusValue::Array(state_masks(entry))],
                )),
                "GetIndexInParent" => {
                    let index = entry
                        .parent
                        .and_then(|parent| {
                            self.walker
                                .children(parent)
                                .iter()
                                .position(|child| *child == handle)
                        })
                        .map(|index| index as i32)
                        .unwrap_or(-1);
                    Ok(AtspiReply::plain("i", vec![DbusValue::Int32(index)]))
                }
                "GetParent" => {
                    let reference = entry
                        .parent
                        .map(|parent| self.node_ref(parent))
                        .unwrap_or_else(|| self.null_ref());
                    Ok(AtspiReply::plain("(so)", vec![reference]))
                }
                "GetApplication" => Ok(AtspiReply::plain("(so)", vec![self.app_ref()])),
                "GetInterfaces" => Ok(AtspiReply::plain(
                    "as",
                    vec![DbusValue::Array(
                        interfaces
                            .iter()
                            .map(|name| DbusValue::Str(name.to_string()))
                            .collect(),
                    )],
                )),
                "GetAttributes" => Ok(AtspiReply::plain(
                    "a{ss}",
                    vec![DbusValue::Array(Vec::new())],
                )),
                other => Err(format!("org.a11y.atspi.Accessible has no method {other}")),
            },
            "org.a11y.atspi.Action" => {
                let actionable = interfaces.contains(&"action");
                match member {
                    "GetNActions" => Ok(AtspiReply::plain(
                        "i",
                        vec![DbusValue::Int32(if actionable { 1 } else { 0 })],
                    )),
                    "GetActions" => {
                        let actions = if actionable {
                            vec![DbusValue::Struct(vec![
                                DbusValue::Str("click".to_string()),
                                DbusValue::Str(String::new()),
                                DbusValue::Str(String::new()),
                            ])]
                        } else {
                            Vec::new()
                        };
                        Ok(AtspiReply::plain(
                            "a(sss)",
                            vec![DbusValue::Array(actions)],
                        ))
                    }
                    "GetActionName" => {
                        if actionable {
                            Ok(AtspiReply::plain(
                                "s",
                                vec![DbusValue::Str("click".to_string())],
                            ))
                        } else {
                            Err("this node offers no action".to_string())
                        }
                    }
                    "DoAction" => {
                        let action = int_arg(body, 0).unwrap_or(0);
                        if action == 0 && actionable {
                            Ok(AtspiReply {
                                signature: "b".to_string(),
                                body: vec![DbusValue::Bool(true)],
                                activate: Some(handle),
                                focus: None,
                            })
                        } else {
                            Err(format!("action {action} is not offered by this node"))
                        }
                    }
                    other => Err(format!("org.a11y.atspi.Action has no method {other}")),
                }
            }
            "org.a11y.atspi.Component" => match member {
                "GrabFocus" => {
                    let focusable = entry.states.iter().any(|state| state == "focusable");
                    Ok(AtspiReply {
                        signature: "b".to_string(),
                        body: vec![DbusValue::Bool(focusable)],
                        activate: None,
                        focus: if focusable { Some(handle) } else { None },
                    })
                }
                "GetExtents" => Ok(AtspiReply::plain(
                    "(iiii)",
                    vec![DbusValue::Struct(vec![
                        DbusValue::Int32(0),
                        DbusValue::Int32(0),
                        DbusValue::Int32(0),
                        DbusValue::Int32(0),
                    ])],
                )),
                "Contains" => Ok(AtspiReply::plain("b", vec![DbusValue::Bool(false)])),
                "GetAccessibleAtPoint" => {
                    Ok(AtspiReply::plain("(so)", vec![self.null_ref()]))
                }
                "GetPosition" => Ok(AtspiReply::plain(
                    "(ii)",
                    vec![DbusValue::Struct(vec![
                        DbusValue::Int32(0),
                        DbusValue::Int32(0),
                    ])],
                )),
                "GetSize" => Ok(AtspiReply::plain(
                    "(ii)",
                    vec![DbusValue::Struct(vec![
                        DbusValue::Int32(0),
                        DbusValue::Int32(0),
                    ])],
                )),
                other => Err(format!("org.a11y.atspi.Component has no method {other}")),
            },
            "org.a11y.atspi.Text" => {
                let text = entry.value.clone().unwrap_or_else(|| entry.name.clone());
                match member {
                    "GetText" => Ok(AtspiReply::plain("s", vec![DbusValue::Str(text)])),
                    "GetCharacterCount" => Ok(AtspiReply::plain(
                        "i",
                        vec![DbusValue::Int32(text.chars().count() as i32)],
                    )),
                    other => Err(format!("org.a11y.atspi.Text has no method {other}")),
                }
            }
            "org.freedesktop.DBus.Properties" => match member {
                "Get" => {
                    let name = match body.get(1) {
                        Some(DbusValue::Str(name)) => name.as_str(),
                        _ => return Err("Properties.Get needs a property name".to_string()),
                    };
                    let (signature, value) = match name {
                        "Name" => ("s", DbusValue::Str(entry.name.clone())),
                        "Description" => ("s", DbusValue::Str(entry.description.clone())),
                        "Role" => (
                            "u",
                            DbusValue::Uint32(atspi_role_number(
                                entry.role.atspi_role_name(),
                            )),
                        ),
                        "ChildCount" => (
                            "i",
                            DbusValue::Int32(self.walker.children(handle).len() as i32),
                        ),
                        other => return Err(format!("unknown accessible property {other}")),
                    };
                    Ok(AtspiReply::plain(
                        "v",
                        vec![DbusValue::Variant(signature.to_string(), Box::new(value))],
                    ))
                }
                "GetAll" => Ok(AtspiReply::plain(
                    "a{sv}",
                    vec![DbusValue::Array(Vec::new())],
                )),
                other => Err(format!(
                    "org.freedesktop.DBus.Properties has no method {other}"
                )),
            },
            other => Err(format!("unsupported interface {other}")),
        }
    }
}

fn int_arg(body: &[DbusValue], index: usize) -> Result<i64, String> {
    match body.get(index) {
        Some(DbusValue::Int32(value)) => Ok(*value as i64),
        Some(DbusValue::Uint32(value)) => Ok(*value as i64),
        Some(DbusValue::Int16(value)) => Ok(*value as i64),
        Some(DbusValue::Uint16(value)) => Ok(*value as i64),
        Some(DbusValue::Int64(value)) => Ok(*value),
        Some(DbusValue::Uint64(value)) => Ok(*value as i64),
        _ => Err("expected an integer argument".to_string()),
    }
}

fn state_masks(entry: &AtspiEntry) -> Vec<DbusValue> {
    let mut words = [0u32; 2];
    for state in &entry.states {
        if let Some(bit) = atspi_state_bit(state) {
            if bit < 32 {
                words[0] |= 1u32 << bit;
            } else if bit < 64 {
                words[1] |= 1u32 << (bit - 32);
            }
        }
    }
    vec![DbusValue::Uint32(words[0]), DbusValue::Uint32(words[1])]
}

fn atspi_state_bit(name: &str) -> Option<u32> {
    match name.to_ascii_lowercase().replace('_', "-").as_str() {
        "active" => Some(1),
        "armed" => Some(2),
        "busy" => Some(3),
        "checked" => Some(4),
        "collapsed" => Some(5),
        "defunct" => Some(6),
        "editable" => Some(7),
        "enabled" | "sensitive" => Some(8),
        "expandable" => Some(9),
        "expanded" => Some(10),
        "focusable" => Some(11),
        "focused" => Some(12),
        "has-tooltip" => Some(13),
        "horizontal" => Some(14),
        "iconified" => Some(15),
        "modal" => Some(16),
        "multi-line" => Some(17),
        "multiselectable" => Some(18),
        "opaque" => Some(19),
        "pressed" => Some(20),
        "resizable" => Some(21),
        "selectable" => Some(22),
        "selected" => Some(23),
        "showing" => Some(25),
        "single-line" => Some(26),
        "stale" => Some(27),
        "transient" => Some(28),
        "vertical" => Some(29),
        "visible" => Some(30),
        "indeterminate" => Some(32),
        "required" => Some(33),
        "truncated" => Some(34),
        "animated" => Some(35),
        "invalid-entry" => Some(36),
        "selectable-text" => Some(38),
        "is-default" => Some(39),
        "visited" => Some(40),
        "checkable" => Some(41),
        "has-popup" => Some(42),
        "read-only" => Some(43),
        _ => None,
    }
}

fn atspi_role_number(name: &str) -> u32 {
    match name {
        "document web" => 93,
        "landmark" => 108,
        "form" => 85,
        "heading" => 81,
        "link" => 86,
        "push button" => 42,
        "entry" => 77,
        "check box" => 7,
        "radio button" => 43,
        "combo box" => 11,
        "list box" => 96,
        "list" => 30,
        "list item" => 31,
        "image" => 26,
        "paragraph" => 72,
        "table" => 54,
        "table row" => 88,
        "table cell" => 55,
        "column header" => 56,
        "row header" => 57,
        "grouping" => 97,
        "separator" => 49,
        "dialog" => 15,
        "slider" => 50,
        "progress bar" => 41,
        "toggle button" => 61,
        "page tab" => 36,
        "panel" => 38,
        "tool bar" => 62,
        "menu item" => 34,
        "alert" => 1,
        "status bar" => 53,
        "comment" => 95,
        "article" => 107,
        "page tab list" => 37,
        "menu" => 32,
        "menu bar" => 33,
        "tool tip" => 63,
        "tree" => 64,
        "tree item" => 89,
        "filler" => 19,
        "text" => 60,
        _ => 66,
    }
}

// ---- Live D-Bus connection (unix) ------------------------------------------

/// Parse a D-Bus `unix:path=...` address into the socket path.
pub fn parse_unix_path(address: &str) -> Result<String, String> {
    for entry in address.split(';') {
        let Some(rest) = entry.strip_prefix("unix:") else {
            continue;
        };
        for pair in rest.split(',') {
            if let Some(path) = pair.strip_prefix("path=") {
                return percent_decode(path);
            }
            if pair.starts_with("abstract=") {
                return Err(
                    "abstract D-Bus sockets are not supported; use a path socket".to_string(),
                );
            }
        }
    }
    Err(format!("no unix:path= address in {address:?}"))
}

fn percent_decode(text: &str) -> Result<String, String> {
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    let mut index = 0usize;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            let hex = std::str::from_utf8(&bytes[index + 1..index + 3])
                .map_err(|_| "bad percent escape in D-Bus address".to_string())?;
            let value = u8::from_str_radix(hex, 16)
                .map_err(|_| "bad percent escape in D-Bus address".to_string())?;
            out.push(value);
            index += 3;
        } else {
            out.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8(out).map_err(|err| format!("bad D-Bus address encoding: {err}"))
}

#[cfg(unix)]
mod unix_bus {
    use super::*;
    use std::io::{Read, Write};
    use std::os::unix::net::UnixStream;

    /// One authenticated connection to a D-Bus daemon.
    pub struct BusConnection {
        stream: UnixStream,
        next_serial: u32,
        unique_name: String,
    }

    impl BusConnection {
        /// Connect to a D-Bus address (`unix:path=...`), run the EXTERNAL
        /// handshake and register a unique name with `Hello`.
        pub fn connect_address(address: &str) -> Result<BusConnection, String> {
            let path = parse_unix_path(address)?;
            let stream = UnixStream::connect(&path)
                .map_err(|err| format!("connect D-Bus socket {path}: {err}"))?;
            Self::from_stream(stream)
        }

        pub fn from_stream(mut stream: UnixStream) -> Result<BusConnection, String> {
            dbus_auth(&mut stream)?;
            let mut connection = BusConnection {
                stream,
                next_serial: 1,
                unique_name: String::new(),
            };
            let reply = connection.call(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "Hello",
                "",
                &[],
            )?;
            let name = reply
                .body
                .first()
                .and_then(|value| match value {
                    DbusValue::Str(name) => Some(name.clone()),
                    _ => None,
                })
                .ok_or_else(|| "Hello reply carried no unique name".to_string())?;
            connection.unique_name = name;
            Ok(connection)
        }

        /// The unique bus name the daemon assigned (for example `:1.42`).
        pub fn unique_name(&self) -> &str {
            &self.unique_name
        }

        /// Send one method call and wait for its correlated reply.
        pub fn call(
            &mut self,
            destination: &str,
            path: &str,
            interface: &str,
            member: &str,
            signature: &str,
            body: &[DbusValue],
        ) -> Result<DbusMessage, String> {
            let serial = self.take_serial();
            let message = DbusMessage::method_call(
                serial,
                destination,
                path,
                interface,
                member,
                signature,
                body.to_vec(),
            );
            self.send(&message)?;
            loop {
                let reply = self.recv()?;
                if reply.reply_serial != Some(serial) {
                    continue;
                }
                return match reply.mtype {
                    MESSAGE_METHOD_RETURN => Ok(reply),
                    MESSAGE_ERROR => Err(format!(
                        "D-Bus error {}: {}",
                        reply.error_name.clone().unwrap_or_default(),
                        reply
                            .body
                            .iter()
                            .find_map(|value| match value {
                                DbusValue::Str(text) => Some(text.as_str()),
                                _ => None,
                            })
                            .unwrap_or("")
                    )),
                    _ => Err("unexpected D-Bus reply type".to_string()),
                };
            }
        }

        /// Ask the daemon to own `name` on this connection.
        pub fn request_name(&mut self, name: &str) -> Result<u32, String> {
            let reply = self.call(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "RequestName",
                "su",
                &[DbusValue::Str(name.to_string()), DbusValue::Uint32(0)],
            )?;
            match reply.body.first() {
                Some(DbusValue::Uint32(code)) => Ok(*code),
                _ => Err("RequestName reply carried no result code".to_string()),
            }
        }

        fn take_serial(&mut self) -> u32 {
            let serial = self.next_serial;
            self.next_serial += 1;
            serial
        }

        pub fn send(&mut self, message: &DbusMessage) -> Result<(), String> {
            let bytes = message.to_bytes()?;
            self.stream
                .write_all(&bytes)
                .map_err(|err| format!("D-Bus write: {err}"))?;
            self.stream
                .flush()
                .map_err(|err| format!("D-Bus flush: {err}"))?;
            Ok(())
        }

        pub fn recv(&mut self) -> Result<DbusMessage, String> {
            read_message(&mut self.stream)
        }
    }

    fn current_uid() -> String {
        if let Ok(status) = std::fs::read_to_string("/proc/self/status") {
            for line in status.lines() {
                if let Some(rest) = line.strip_prefix("Uid:") {
                    if let Some(uid) = rest.split_whitespace().next() {
                        return uid.to_string();
                    }
                }
            }
        }
        "0".to_string()
    }

    fn read_line(stream: &mut UnixStream) -> Result<String, String> {
        let mut line = Vec::new();
        let mut byte = [0u8; 1];
        loop {
            stream
                .read_exact(&mut byte)
                .map_err(|err| format!("D-Bus auth read: {err}"))?;
            if byte[0] == b'\n' {
                break;
            }
            line.push(byte[0]);
            if line.len() > 4096 {
                return Err("D-Bus auth reply is too long".to_string());
            }
        }
        String::from_utf8(line).map_err(|err| format!("D-Bus auth reply is not utf-8: {err}"))
    }

    fn dbus_auth(stream: &mut UnixStream) -> Result<String, String> {
        stream
            .write_all(&[0u8])
            .map_err(|err| format!("D-Bus auth write: {err}"))?;
        let uid = current_uid();
        let hex: String = uid
            .as_bytes()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let request = format!("AUTH EXTERNAL {hex}\r\n");
        stream
            .write_all(request.as_bytes())
            .map_err(|err| format!("D-Bus auth write: {err}"))?;
        let line = read_line(stream)?;
        if let Some(rest) = line.strip_prefix("OK ") {
            stream
                .write_all(b"BEGIN\r\n")
                .map_err(|err| format!("D-Bus auth write: {err}"))?;
            Ok(rest.trim().to_string())
        } else {
            Err(format!("D-Bus auth refused: {}", line.trim()))
        }
    }

    fn read_message<R: Read>(reader: &mut R) -> Result<DbusMessage, String> {
        let mut head = [0u8; 16];
        reader
            .read_exact(&mut head)
            .map_err(|err| format!("D-Bus read header: {err}"))?;
        if head[0] != b'l' {
            return Err("only little-endian D-Bus messages are supported".to_string());
        }
        let body_len = u32::from_le_bytes([head[4], head[5], head[6], head[7]]) as usize;
        let fields_len = u32::from_le_bytes([head[12], head[13], head[14], head[15]]) as usize;
        let body_start = align_up(16 + fields_len, 8);
        let total = body_start.saturating_add(body_len);
        if total > 64 * 1024 * 1024 {
            return Err("D-Bus message is too large".to_string());
        }
        let mut buf = vec![0u8; total.max(16)];
        buf[..16].copy_from_slice(&head);
        if total > 16 {
            reader
                .read_exact(&mut buf[16..total])
                .map_err(|err| format!("D-Bus read body: {err}"))?;
        }
        DbusMessage::from_bytes(&buf[..total])
    }

    /// Connect to the session bus, resolve the accessibility bus address and
    /// connect to it. Returns the a11y connection and its unique bus name.
    pub fn connect_atspi_bus() -> Result<(BusConnection, String), String> {
        let address = std::env::var("DBUS_SESSION_BUS_ADDRESS")
            .map_err(|_| "DBUS_SESSION_BUS_ADDRESS is not set".to_string())?;
        let mut session = BusConnection::connect_address(&address)?;
        let reply = session.call(
            "org.a11y.Bus",
            "/org/a11y/bus",
            "org.a11y.Bus",
            "GetAddress",
            "",
            &[],
        )?;
        let a11y_address = reply
            .body
            .first()
            .and_then(|value| match value {
                DbusValue::Str(text) => Some(text.clone()),
                _ => None,
            })
            .ok_or_else(|| "org.a11y.Bus.GetAddress returned no address".to_string())?;
        let a11y = BusConnection::connect_address(a11y_address.trim())?;
        let name = a11y.unique_name().to_string();
        Ok((a11y, name))
    }

    fn build_reply<F, G>(
        bridge: &AtspiBridge,
        incoming: &DbusMessage,
        reply_serial: u32,
        on_activate: &mut F,
        on_focus: &mut G,
    ) -> DbusMessage
    where
        F: FnMut(usize) -> bool,
        G: FnMut(usize) -> bool,
    {
        let destination = incoming.sender.as_deref();
        let error = |name: &str, text: &str| {
            DbusMessage::error(reply_serial, incoming.serial, destination, name, text)
        };
        let Some(path) = incoming.path.clone() else {
            return error(
                "org.freedesktop.DBus.Error.InvalidArgs",
                "method call has no object path",
            );
        };
        let interface = incoming.interface.clone().unwrap_or_default();
        let member = incoming.member.clone().unwrap_or_default();
        if interface == "org.freedesktop.DBus.Peer" {
            return match member.as_str() {
                "Ping" => {
                    DbusMessage::method_return(reply_serial, incoming.serial, destination, "", Vec::new())
                }
                "GetMachineId" => DbusMessage::method_return(
                    reply_serial,
                    incoming.serial,
                    destination,
                    "s",
                    vec![DbusValue::Str("jawnos-web".to_string())],
                ),
                _ => error(
                    "org.freedesktop.DBus.Error.UnknownMethod",
                    &format!("{interface} has no method {member}"),
                ),
            };
        }
        if interface == "org.freedesktop.DBus.Introspectable" && member == "Introspect" {
            return DbusMessage::method_return(
                reply_serial,
                incoming.serial,
                destination,
                "s",
                vec![DbusValue::Str(INTROSPECT_XML.to_string())],
            );
        }
        match bridge.answer_call(&path, &interface, &member, &incoming.body) {
            Ok(mut reply) => {
                if let Some(handle) = reply.activate {
                    let ok = on_activate(handle);
                    reply.body = vec![DbusValue::Bool(ok)];
                }
                if let Some(handle) = reply.focus {
                    let ok = on_focus(handle);
                    reply.body = vec![DbusValue::Bool(ok)];
                }
                DbusMessage::method_return(
                    reply_serial,
                    incoming.serial,
                    destination,
                    &reply.signature,
                    reply.body,
                )
            }
            Err(message) => error("org.freedesktop.DBus.Error.UnknownMethod", &message),
        }
    }

    /// Serve AT-SPI method calls on `connection` until `max_messages` (0 serves
    /// until the connection closes). Activation and focus requests are handled
    /// by `on_activate`/`on_focus`; their boolean return is the AT-SPI reply.
    pub fn serve_with_actions<F, G>(
        connection: &mut BusConnection,
        bridge: &AtspiBridge,
        on_activate: &mut F,
        on_focus: &mut G,
        max_messages: usize,
    ) -> Result<usize, String>
    where
        F: FnMut(usize) -> bool,
        G: FnMut(usize) -> bool,
    {
        let mut served = 0usize;
        while max_messages == 0 || served < max_messages {
            let incoming = connection.recv()?;
            served += 1;
            if incoming.mtype != MESSAGE_METHOD_CALL {
                continue;
            }
            let reply_serial = connection.take_serial();
            let reply = build_reply(bridge, &incoming, reply_serial, on_activate, on_focus);
            connection.send(&reply)?;
        }
        Ok(served)
    }

    /// Serve AT-SPI method calls with an activation callback only.
    pub fn serve<F>(
        connection: &mut BusConnection,
        bridge: &AtspiBridge,
        on_activate: &mut F,
        max_messages: usize,
    ) -> Result<usize, String>
    where
        F: FnMut(usize) -> bool,
    {
        serve_with_actions(connection, bridge, on_activate, &mut |_| false, max_messages)
    }
}

#[cfg(unix)]
pub use unix_bus::{connect_atspi_bus, serve, serve_with_actions, BusConnection};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signature_parses_arrays_structs_and_variants() {
        let types = parse_signature("a(so)sa{sv}v").unwrap();
        assert_eq!(types.len(), 4);
        assert!(matches!(types[0], DbusType::Array(_)));
        assert!(matches!(types[1], DbusType::Str));
        assert!(matches!(types[2], DbusType::Array(_)));
        assert!(matches!(types[3], DbusType::Variant));
    }

    #[test]
    fn method_call_bytes_round_trip() {
        let message = DbusMessage::method_call(
            7,
            "org.a11y.atspi.Registry",
            "/org/a11y/atspi/accessible/root",
            "org.a11y.atspi.Accessible",
            "GetChildAtIndex",
            "i",
            vec![DbusValue::Int32(2)],
        );
        let bytes = message.to_bytes().unwrap();
        let decoded = DbusMessage::from_bytes(&bytes).unwrap();
        assert_eq!(decoded, message);
    }

    #[test]
    fn method_return_with_children_refs_round_trips() {
        let message = DbusMessage::method_return(
            9,
            3,
            Some(":1.7"),
            "a(so)",
            vec![DbusValue::Array(vec![DbusValue::Struct(vec![
                DbusValue::Str(":1.42".to_string()),
                DbusValue::ObjPath("/org/a11y/atspi/accessible/2".to_string()),
            ])])],
        );
        let bytes = message.to_bytes().unwrap();
        let decoded = DbusMessage::from_bytes(&bytes).unwrap();
        assert_eq!(decoded, message);
    }
}
