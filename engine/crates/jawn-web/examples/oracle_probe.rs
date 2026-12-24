//! jawn-oracle probe for `jawn-web`.
//!
//! Renders one page (or reads one protocol `UiState` line) with jawn-web's own
//! layout and accessibility tree and prints the engine-neutral report the
//! shared judge in `qa/lib/Oracle.pm` reads. Unlike the Chromium and Qt
//! WebEngine probes, no browser or CDP is involved: the boxes come straight
//! from `layout::layout_element_boxes`, the roles/names from
//! `accessibility::build_accessibility_tree`, and the frame from
//! `Page::frame`.
//!
//!   cargo run --offline -p jawn-web --example oracle_probe -- page.html
//!   cargo run --offline -p jawn-web --example oracle_probe -- page.html --ppm out.ppm
//!   cargo run --offline -p jawn-web --example oracle_probe -- --state state.json
//!
//! Options:
//!   --html FILE     render an HTML page (the default positional argument)
//!   --state FILE    read a Manager protocol `UiState` JSON line instead
//!   --width N       viewport width (default 480)
//!   --height N      viewport height (default 320)
//!   --out FILE      write the report JSON here instead of stdout
//!   --ppm FILE      also write the rendered frame as a binary PPM (HTML mode)
//!   --url LABEL     url/title label for the report (defaults to the file path)
//!   --help          this text
//!
//! The report carries the same keys the Chromium and Qt probes emit (`title`,
//! `url`, `hasMenu`, `buttons`, `unlabeled`, `inputs`, `unlabeledInputs`,
//! `imgsNoAlt`, `smallTargets`, `overflow`, `nodes`) plus the boxes, the
//! accessibility role summary and, when asked, the PPM frame path.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::process;

use jawn_web::{
    build_accessibility_tree, layout_element_boxes, Document, Element, ElementBox, Node as HtmlNode,
    Page,
};

const USAGE: &str = "usage: oracle_probe <page.html> [--width N] [--height N] [--out FILE] [--ppm FILE] [--url LABEL]\n       oracle_probe --state <state.json> [--width N] [--height N] [--out FILE]";

struct Options {
    html: Option<String>,
    state: Option<String>,
    width: i32,
    height: i32,
    out: Option<String>,
    ppm: Option<String>,
    url: Option<String>,
    help: bool,
}

fn parse_args() -> Result<Options, String> {
    let mut o = Options {
        html: None,
        state: None,
        width: 480,
        height: 320,
        out: None,
        ppm: None,
        url: None,
        help: false,
    };
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--html" => o.html = Some(args.next().ok_or("--html needs a file")?),
            "--state" => o.state = Some(args.next().ok_or("--state needs a file")?),
            "--width" => {
                o.width = args
                    .next()
                    .ok_or("--width needs a number")?
                    .parse()
                    .map_err(|_| "--width needs a number")?;
            }
            "--height" => {
                o.height = args
                    .next()
                    .ok_or("--height needs a number")?
                    .parse()
                    .map_err(|_| "--height needs a number")?;
            }
            "--out" => o.out = Some(args.next().ok_or("--out needs a file")?),
            "--ppm" => o.ppm = Some(args.next().ok_or("--ppm needs a file")?),
            "--url" => o.url = Some(args.next().ok_or("--url needs a label")?),
            "--help" | "-h" => o.help = true,
            other if other.starts_with('-') => return Err(format!("unknown option {other}")),
            other => {
                if o.html.is_none() {
                    o.html = Some(other.to_string());
                } else {
                    return Err(format!("unexpected argument {other}"));
                }
            }
        }
    }
    o.width = o.width.max(1);
    o.height = o.height.max(1);
    Ok(o)
}

fn json_str(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn clean_text(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn bool_str(value: bool) -> &'static str {
    if value {
        "true"
    } else {
        "false"
    }
}

struct Found<'a> {
    path: Vec<usize>,
    el: &'a Element,
    in_label: bool,
}

fn walk<'a>(
    nodes: &'a [HtmlNode],
    path: &mut Vec<usize>,
    in_label: bool,
    out: &mut Vec<Found<'a>>,
) {
    let mut index = 0usize;
    for node in nodes {
        if let HtmlNode::Element(element) = node {
            path.push(index);
            let is_label = element.tag == "label";
            out.push(Found {
                path: path.clone(),
                el: element,
                in_label: in_label || is_label,
            });
            walk(&element.children, path, in_label || is_label, out);
            path.pop();
            index += 1;
        }
    }
}

fn element_name(el: &Element) -> String {
    let text = clean_text(&el.text_content());
    if !text.is_empty() {
        return text;
    }
    for key in ["aria-label", "title", "hint", "alt"] {
        if let Some(value) = el.attr(key) {
            let cleaned = clean_text(value);
            if !cleaned.is_empty() {
                return cleaned;
            }
        }
    }
    String::new()
}

fn input_is_labeled(el: &Element, in_label: bool, label_for: &HashSet<String>) -> bool {
    for key in ["aria-label", "title", "placeholder"] {
        if el.attr(key).map(|v| !v.trim().is_empty()).unwrap_or(false) {
            return true;
        }
    }
    if in_label {
        return true;
    }
    if let Some(id) = el.attr("id") {
        if !id.is_empty() && label_for.contains(id) {
            return true;
        }
    }
    false
}

struct BoxJson {
    tag: String,
    id: String,
    role: String,
    label: String,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
}

fn boxes_json(boxes: &[BoxJson]) -> String {
    let mut out = String::from("[");
    for (i, b) in boxes.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&format!(
            "{{\"tag\":{},\"id\":{},\"role\":{},\"label\":{},\"x\":{},\"y\":{},\"width\":{},\"height\":{}}}",
            json_str(&b.tag),
            json_str(&b.id),
            json_str(&b.role),
            json_str(&b.label),
            b.x,
            b.y,
            b.width,
            b.height
        ));
    }
    out.push(']');
    out
}

fn roles_json(roles: &BTreeMap<String, usize>) -> String {
    let mut out = String::from("{");
    for (i, (role, count)) in roles.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&format!("{}:{}", json_str(role), count));
    }
    out.push('}');
    out
}

fn write_ppm(path: &str, frame: &jawn_ui::FrameBuffer) -> Result<(), String> {
    let mut out = Vec::new();
    out.extend_from_slice(format!("P6\n{} {}\n255\n", frame.width(), frame.height()).as_bytes());
    for y in 0..frame.height() as i32 {
        for x in 0..frame.width() as i32 {
            let c = frame.pixel(x, y);
            out.push(c.r);
            out.push(c.g);
            out.push(c.b);
        }
    }
    fs::write(path, &out).map_err(|error| format!("cannot write {path}: {error}"))
}

fn html_report(
    html: &str,
    label: &str,
    width: i32,
    height: i32,
    ppm_path: Option<&str>,
) -> Result<String, String> {
    let page = Page::parse(html);
    let document: Document = page.dom.to_document();
    let boxes = layout_element_boxes(&document, &page.stylesheet, width, height);
    let by_path: HashMap<Vec<usize>, &ElementBox> =
        boxes.iter().map(|b| (b.path.clone(), b)).collect();

    let mut found = Vec::new();
    let mut path = Vec::new();
    walk(&document.children, &mut path, false, &mut found);

    let mut label_for: HashSet<String> = HashSet::new();
    for entry in &found {
        if entry.el.tag == "label" {
            if let Some(id) = entry.el.attr("for") {
                if !id.is_empty() {
                    label_for.insert(id.to_string());
                }
            }
        }
    }

    let mut title = String::new();
    let mut has_menu = false;
    let mut buttons = 0usize;
    let mut unlabeled = 0usize;
    let mut inputs = 0usize;
    let mut unlabeled_inputs = 0usize;
    let mut imgs_no_alt = 0usize;
    let mut small_targets = 0usize;
    let mut max_right = width;
    let mut out_boxes: Vec<BoxJson> = Vec::new();

    for entry in &found {
        let el = entry.el;
        let tag = el.tag.as_str();
        if tag == "title" && title.is_empty() {
            title = clean_text(&el.text_content());
        }
        if el.attr("id") == Some("start_menu_toggle") {
            has_menu = true;
        }
        let placed = by_path.get(&entry.path).copied();
        let (x, y, w, h) = placed
            .map(|b| (b.x, b.y, b.width, b.height))
            .unwrap_or((0, 0, 0, 0));
        if let Some(b) = placed {
            if b.width > 0 || b.height > 0 {
                let right = b.x + b.width;
                if right > max_right {
                    max_right = right;
                }
            }
        }
        let visible = w > 0 || h > 0;
        let role_attr = el.attr("role").unwrap_or("");
        let is_button = tag == "button" || role_attr == "button";
        let is_input = (tag == "input"
            && !el
                .attr("type")
                .map(|t| t.eq_ignore_ascii_case("hidden"))
                .unwrap_or(false))
            || tag == "select"
            || tag == "textarea";
        let is_link = tag == "a" || is_button;
        let name = element_name(el);

        if is_button && visible {
            buttons += 1;
            if name.is_empty() {
                unlabeled += 1;
            }
        }
        if is_input && visible {
            inputs += 1;
            if !input_is_labeled(el, entry.in_label, &label_for) {
                unlabeled_inputs += 1;
            }
        }
        if tag == "img" && visible {
            let missing_alt = match el.attr("alt") {
                None => true,
                Some(value) => value.is_empty(),
            };
            if missing_alt {
                imgs_no_alt += 1;
            }
        }
        if is_link && visible && w > 0 && (w < 24 || h < 24) {
            small_targets += 1;
        }
        if visible && out_boxes.len() < 500 {
            let role = if role_attr.is_empty() { tag } else { role_attr };
            out_boxes.push(BoxJson {
                tag: tag.to_string(),
                id: el.attr("id").unwrap_or("").to_string(),
                role: role.to_string(),
                label: name,
                x,
                y,
                width: w,
                height: h,
            });
        }
    }

    let tree = build_accessibility_tree(&page.dom);
    let flat = tree.flatten();
    let mut roles: BTreeMap<String, usize> = BTreeMap::new();
    let mut named_controls = 0usize;
    let mut unnamed_controls = 0usize;
    for node in &flat {
        let role = format!("{:?}", node.role).to_lowercase();
        *roles.entry(role.clone()).or_insert(0) += 1;
        let interactive = matches!(
            role.as_str(),
            "button"
                | "link"
                | "textbox"
                | "searchbox"
                | "checkbox"
                | "radiobutton"
                | "combobox"
                | "listbox"
                | "slider"
                | "switch"
                | "tab"
                | "menuitem"
        );
        if interactive {
            if node.name.trim().is_empty() {
                unnamed_controls += 1;
            } else {
                named_controls += 1;
            }
        }
    }

    let mut screenshot = String::from("null");
    if let Some(path) = ppm_path {
        let frame = page.frame(width, height);
        write_ppm(path, &frame)?;
        screenshot = json_str(path);
    }

    let nodes = found.len();
    let overflow = max_right > width + 2;
    Ok(format!(
        "{{\"engine\":\"jawnweb\",\"mode\":\"html\",\"url\":{},\"title\":{},\"width\":{},\"height\":{},\"hasMenu\":{},\"buttons\":{},\"unlabeled\":{},\"inputs\":{},\"unlabeledInputs\":{},\"imgsNoAlt\":{},\"smallTargets\":{},\"overflow\":{},\"nodes\":{},\"boxes\":{},\"accessibility\":{{\"nodes\":{},\"namedControls\":{},\"unnamedControls\":{},\"roles\":{}}},\"screenshot\":{}}}",
        json_str(label),
        json_str(&title),
        width,
        height,
        bool_str(has_menu),
        buttons,
        unlabeled,
        inputs,
        unlabeled_inputs,
        imgs_no_alt,
        small_targets,
        bool_str(overflow),
        nodes,
        boxes_json(&out_boxes),
        flat.len(),
        named_controls,
        unnamed_controls,
        roles_json(&roles),
        screenshot
    ))
}

// ---- protocol `UiState` JSON reader (dependency-free subset) --------------

#[derive(Debug, Clone)]
#[allow(dead_code)]
enum Json {
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    Arr(Vec<Json>),
    Obj(Vec<(String, Json)>),
}

impl Json {
    fn get(&self, key: &str) -> Option<&Json> {
        if let Json::Obj(pairs) = self {
            for (k, v) in pairs {
                if k == key {
                    return Some(v);
                }
            }
        }
        None
    }

    fn as_str(&self) -> Option<&str> {
        if let Json::Str(value) = self {
            Some(value.as_str())
        } else {
            None
        }
    }

    fn as_f64(&self) -> Option<f64> {
        if let Json::Num(value) = self {
            Some(*value)
        } else {
            None
        }
    }

    fn as_arr(&self) -> Option<&[Json]> {
        if let Json::Arr(values) = self {
            Some(values.as_slice())
        } else {
            None
        }
    }
}

struct JsonParser {
    chars: Vec<char>,
    pos: usize,
}

impl JsonParser {
    fn new(text: &str) -> JsonParser {
        JsonParser {
            chars: text.chars().collect(),
            pos: 0,
        }
    }

    fn peek(&self) -> Option<char> {
        self.chars.get(self.pos).copied()
    }

    fn skip_ws(&mut self) {
        while matches!(self.peek(), Some(' ' | '\t' | '\n' | '\r')) {
            self.pos += 1;
        }
    }

    fn expect(&mut self, literal: &str) -> Result<(), String> {
        for expected in literal.chars() {
            if self.peek() != Some(expected) {
                return Err(format!("expected {literal} at {}", self.pos));
            }
            self.pos += 1;
        }
        Ok(())
    }

    fn parse(&mut self) -> Result<Json, String> {
        self.skip_ws();
        match self.peek() {
            Some('{') => self.parse_object(),
            Some('[') => self.parse_array(),
            Some('"') => self.parse_string().map(Json::Str),
            Some('t') => {
                self.expect("true")?;
                Ok(Json::Bool(true))
            }
            Some('f') => {
                self.expect("false")?;
                Ok(Json::Bool(false))
            }
            Some('n') => {
                self.expect("null")?;
                Ok(Json::Null)
            }
            Some(c) if c == '-' || c.is_ascii_digit() => self.parse_number(),
            other => Err(format!("unexpected character {other:?} at {}", self.pos)),
        }
    }

    fn parse_object(&mut self) -> Result<Json, String> {
        if self.peek() != Some('{') {
            return Err("expected {".into());
        }
        self.pos += 1;
        let mut pairs = Vec::new();
        loop {
            self.skip_ws();
            if self.peek() == Some('}') {
                self.pos += 1;
                return Ok(Json::Obj(pairs));
            }
            let key = self.parse_string()?;
            self.skip_ws();
            if self.peek() != Some(':') {
                return Err(format!("expected : at {}", self.pos));
            }
            self.pos += 1;
            let value = self.parse()?;
            pairs.push((key, value));
            self.skip_ws();
            match self.peek() {
                Some(',') => self.pos += 1,
                Some('}') => {
                    self.pos += 1;
                    return Ok(Json::Obj(pairs));
                }
                other => return Err(format!("expected , or }} at {} ({other:?})", self.pos)),
            }
        }
    }

    fn parse_array(&mut self) -> Result<Json, String> {
        if self.peek() != Some('[') {
            return Err("expected [".into());
        }
        self.pos += 1;
        let mut values = Vec::new();
        loop {
            self.skip_ws();
            if self.peek() == Some(']') {
                self.pos += 1;
                return Ok(Json::Arr(values));
            }
            values.push(self.parse()?);
            self.skip_ws();
            match self.peek() {
                Some(',') => self.pos += 1,
                Some(']') => {
                    self.pos += 1;
                    return Ok(Json::Arr(values));
                }
                other => return Err(format!("expected , or ] at {} ({other:?})", self.pos)),
            }
        }
    }

    fn parse_string(&mut self) -> Result<String, String> {
        if self.peek() != Some('"') {
            return Err(format!("expected string at {}", self.pos));
        }
        self.pos += 1;
        let mut out = String::new();
        while let Some(ch) = self.peek() {
            self.pos += 1;
            match ch {
                '"' => return Ok(out),
                '\\' => {
                    let escape = self.peek().ok_or("unterminated escape")?;
                    self.pos += 1;
                    match escape {
                        '"' => out.push('"'),
                        '\\' => out.push('\\'),
                        '/' => out.push('/'),
                        'b' => out.push('\u{0008}'),
                        'f' => out.push('\u{000c}'),
                        'n' => out.push('\n'),
                        'r' => out.push('\r'),
                        't' => out.push('\t'),
                        'u' => {
                            let mut code = 0u32;
                            for _ in 0..4 {
                                let h = self.peek().ok_or("short unicode escape")?;
                                self.pos += 1;
                                let digit = h
                                    .to_digit(16)
                                    .ok_or_else(|| format!("bad unicode digit {h:?}"))?;
                                code = code * 16 + digit;
                            }
                            if let Some(decoded) = char::from_u32(code) {
                                out.push(decoded);
                            }
                        }
                        other => return Err(format!("bad escape \\{other}")),
                    }
                }
                other => out.push(other),
            }
        }
        Err("unterminated string".into())
    }

    fn parse_number(&mut self) -> Result<Json, String> {
        let start = self.pos;
        while let Some(ch) = self.peek() {
            if ch.is_ascii_digit() || matches!(ch, '-' | '+' | '.' | 'e' | 'E') {
                self.pos += 1;
            } else {
                break;
            }
        }
        let text: String = self.chars[start..self.pos].iter().collect();
        let value = text
            .parse::<f64>()
            .map_err(|_| format!("bad number {text:?}"))?;
        Ok(Json::Num(value))
    }
}

fn state_report(
    text: &str,
    label: &str,
    width: i32,
    height: i32,
) -> Result<String, String> {
    let root = JsonParser::new(text).parse()?;
    let title = root.get("title").and_then(|v| v.as_str()).unwrap_or("");
    let items = root.get("items").and_then(|v| v.as_arr()).unwrap_or(&[]);

    let mut buttons = 0usize;
    let mut unlabeled = 0usize;
    let mut inputs = 0usize;
    let mut unlabeled_inputs = 0usize;
    let mut small_targets = 0usize;
    let mut overflow = false;
    let mut named_controls = 0usize;
    let mut unnamed_controls = 0usize;
    let mut roles: BTreeMap<String, usize> = BTreeMap::new();
    let mut out_boxes: Vec<BoxJson> = Vec::new();

    for item in items {
        let role = item.get("role").and_then(|v| v.as_str()).unwrap_or("");
        let text_value = clean_text(item.get("text").and_then(|v| v.as_str()).unwrap_or(""));
        let placeholder = clean_text(
            item.get("placeholder")
                .and_then(|v| v.as_str())
                .unwrap_or(""),
        );
        let id = item.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let action = item.get("action").and_then(|v| v.as_str()).unwrap_or("");
        let rect = item.get("rect").and_then(|v| v.as_arr());
        let coord = |i: usize| -> i32 {
            rect.and_then(|r| r.get(i))
                .and_then(|v| v.as_f64())
                .unwrap_or(0.0) as i32
        };
        let (x, y, w, h) = (coord(0), coord(1), coord(2), coord(3));
        let visible = w > 0 || h > 0;
        let label_text = if !text_value.is_empty() {
            text_value.clone()
        } else {
            placeholder.clone()
        };

        *roles.entry(role.to_string()).or_insert(0) += 1;

        if role == "button" && visible {
            buttons += 1;
            if text_value.is_empty() {
                unlabeled += 1;
            }
        }
        if role == "input" && visible {
            inputs += 1;
            if placeholder.is_empty() {
                unlabeled_inputs += 1;
            }
        }
        let clickable = role == "button" || !action.is_empty();
        if clickable && visible && w > 0 && (w < 24 || h < 24) {
            small_targets += 1;
        }
        if w > 0 && x + w > width + 2 {
            overflow = true;
        }
        if role == "button" || role == "input" {
            if label_text.is_empty() {
                unnamed_controls += 1;
            } else {
                named_controls += 1;
            }
        }
        if visible && out_boxes.len() < 500 {
            out_boxes.push(BoxJson {
                tag: String::new(),
                id: id.to_string(),
                role: role.to_string(),
                label: label_text,
                x,
                y,
                width: w,
                height: h,
            });
        }
    }

    let nodes = items.len();
    Ok(format!(
        "{{\"engine\":\"jawnweb\",\"mode\":\"state\",\"url\":{},\"title\":{},\"width\":{},\"height\":{},\"hasMenu\":false,\"buttons\":{},\"unlabeled\":{},\"inputs\":{},\"unlabeledInputs\":{},\"imgsNoAlt\":0,\"smallTargets\":{},\"overflow\":{},\"nodes\":{},\"boxes\":{},\"accessibility\":{{\"nodes\":{},\"namedControls\":{},\"unnamedControls\":{},\"roles\":{}}},\"screenshot\":null}}",
        json_str(label),
        json_str(title),
        width,
        height,
        buttons,
        unlabeled,
        inputs,
        unlabeled_inputs,
        small_targets,
        bool_str(overflow),
        nodes,
        boxes_json(&out_boxes),
        nodes,
        named_controls,
        unnamed_controls,
        roles_json(&roles)
    ))
}

fn run() -> Result<(String, Option<String>), String> {
    let opts = parse_args()?;
    if opts.help {
        println!("{USAGE}");
        process::exit(0);
    }
    let label = opts.url.clone();
    let report = match (opts.html.as_deref(), opts.state.as_deref()) {
        (Some(path), None) => {
            let html = fs::read_to_string(path).map_err(|error| format!("{path}: {error}"))?;
            let label = label.unwrap_or_else(|| path.to_string());
            html_report(&html, &label, opts.width, opts.height, opts.ppm.as_deref())?
        }
        (None, Some(path)) => {
            let text = fs::read_to_string(path).map_err(|error| format!("{path}: {error}"))?;
            let label = label.unwrap_or_else(|| path.to_string());
            state_report(&text, &label, opts.width, opts.height)?
        }
        (Some(_), Some(_)) => return Err("--html and --state are mutually exclusive".into()),
        (None, None) => return Err(USAGE.into()),
    };
    Ok((report, opts.out))
}

fn main() {
    match run() {
        Ok((report, out)) => {
            if let Some(path) = out {
                if let Err(error) = fs::write(&path, format!("{report}\n")) {
                    eprintln!("oracle_probe: cannot write {path}: {error}");
                    process::exit(1);
                }
            } else {
                println!("{report}");
            }
        }
        Err(error) => {
            eprintln!("oracle_probe: {error}");
            process::exit(2);
        }
    }
}
