//! A small HTML tokenizer and tree builder for the first jawn-web slice.
//!
//! The parser covers the subset the house pages use first: elements and
//! attributes, comments and doctype, void and self-closing tags, raw `<style>`
//! and `<script>` text, basic character references, and tolerant nesting. It
//! does not implement the full HTML5 tree-construction algorithm or scripting;
//! those are later `jawn-web` slices.

/// A parsed HTML document: a list of top-level nodes.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Document {
    pub children: Vec<Node>,
}

/// One DOM node: an element or a text node.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Node {
    Element(Element),
    Text(String),
}

/// An HTML element with its attributes and children.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Element {
    pub tag: String,
    pub attrs: Vec<(String, String)>,
    pub children: Vec<Node>,
}

impl Element {
    pub fn new(tag: &str) -> Element {
        Element {
            tag: tag.to_ascii_lowercase(),
            attrs: Vec::new(),
            children: Vec::new(),
        }
    }

    /// The first attribute with this (lower-case) name.
    pub fn attr(&self, name: &str) -> Option<&str> {
        self.attrs
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.as_str())
    }

    pub fn id(&self) -> Option<&str> {
        self.attr("id")
    }

    pub fn classes(&self) -> Vec<&str> {
        self.attr("class")
            .map(|value| value.split_whitespace().collect())
            .unwrap_or_default()
    }

    pub fn has_class(&self, class: &str) -> bool {
        self.attr("class")
            .map_or(false, |value| value.split_whitespace().any(|name| name == class))
    }

    /// All descendant text, in document order.
    pub fn text_content(&self) -> String {
        let mut out = String::new();
        for child in &self.children {
            match child {
                Node::Text(text) => out.push_str(text),
                Node::Element(element) => out.push_str(&element.text_content()),
            }
        }
        out
    }
}

const VOID_TAGS: &[&str] = &[
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param",
    "source", "track", "wbr",
];

/// True for the HTML void elements that never take a closing tag.
pub fn is_void_tag(tag: &str) -> bool {
    VOID_TAGS.contains(&tag)
}

/// Parse one HTML fragment/document into a tolerant tree.
pub fn parse(html: &str) -> Document {
    let mut stack = vec![Element::new("#document")];
    let mut index = 0usize;
    while index < html.len() {
        let Some(relative) = html[index..].find('<') else {
            push_text(&mut stack, &html[index..]);
            break;
        };
        let lt = index + relative;
        if lt > index {
            push_text(&mut stack, &html[index..lt]);
        }
        let rest = &html[lt..];
        if rest.starts_with("<!--") {
            index = rest.find("-->").map(|p| lt + p + 3).unwrap_or(html.len());
            continue;
        }
        if rest.starts_with("<!") || rest.starts_with("<?") {
            index = rest.find('>').map(|p| lt + p + 1).unwrap_or(html.len());
            continue;
        }
        if rest.starts_with("</") {
            let Some(end_relative) = rest.find('>') else {
                break;
            };
            let raw = &rest[2..end_relative];
            let name = raw
                .trim()
                .split_whitespace()
                .next()
                .unwrap_or("")
                .to_ascii_lowercase();
            index = lt + end_relative + 1;
            if !name.is_empty() {
                close_element(&mut stack, &name);
            }
            continue;
        }
        let Some(end_relative) = find_tag_end(rest) else {
            push_text(&mut stack, &html[lt..]);
            break;
        };
        let raw = &rest[1..end_relative];
        let self_closing = raw.trim_end().ends_with('/');
        let (name, attrs) = parse_tag(raw, self_closing);
        index = lt + end_relative + 1;
        if name.is_empty() {
            continue;
        }
        if (name == "style" || name == "script") && !self_closing {
            let closing = format!("</{}", name);
            if let Some(relative_close) = find_case_insensitive(&html[index..], &closing) {
                let raw_text = &html[index..index + relative_close];
                let mut element = Element::new(&name);
                element.attrs = attrs;
                if !raw_text.is_empty() {
                    element.children.push(Node::Text(raw_text.to_string()));
                }
                stack.last_mut().unwrap().children.push(Node::Element(element));
                let after = index + relative_close;
                index = html[after..]
                    .find('>')
                    .map(|p| after + p + 1)
                    .unwrap_or(html.len());
            } else {
                let mut element = Element::new(&name);
                element.attrs = attrs;
                if index < html.len() {
                    element
                        .children
                        .push(Node::Text(html[index..].to_string()));
                }
                stack.last_mut().unwrap().children.push(Node::Element(element));
                index = html.len();
            }
            continue;
        }
        let is_void = VOID_TAGS.contains(&name.as_str());
        let mut element = Element::new(&name);
        element.attrs = attrs;
        if self_closing || is_void {
            stack.last_mut().unwrap().children.push(Node::Element(element));
        } else {
            stack.push(element);
        }
    }
    while stack.len() > 1 {
        let element = stack.pop().unwrap();
        stack.last_mut().unwrap().children.push(Node::Element(element));
    }
    let root = stack.pop().unwrap();
    Document {
        children: root.children,
    }
}

/// Decode the common character references (`&amp;`, numeric references, ...).
pub fn decode_entities(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(position) = rest.find('&') {
        out.push_str(&rest[..position]);
        let after = &rest[position + 1..];
        if let Some(semicolon) = after.find(';') {
            if semicolon <= 12 {
                let entity = &after[..semicolon];
                let decoded = match entity {
                    "amp" => Some('&'),
                    "lt" => Some('<'),
                    "gt" => Some('>'),
                    "quot" => Some('"'),
                    "apos" => Some('\''),
                    "nbsp" => Some(' '),
                    _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                        u32::from_str_radix(&entity[2..], 16)
                            .ok()
                            .and_then(char::from_u32)
                    }
                    _ if entity.starts_with('#') => {
                        entity[1..].parse::<u32>().ok().and_then(char::from_u32)
                    }
                    _ => None,
                };
                if let Some(ch) = decoded {
                    out.push(ch);
                    rest = &after[semicolon + 1..];
                    continue;
                }
            }
        }
        out.push('&');
        rest = after;
    }
    out.push_str(rest);
    out
}

fn push_text(stack: &mut Vec<Element>, text: &str) {
    if text.is_empty() {
        return;
    }
    let decoded = decode_entities(text);
    let current = stack.last_mut().unwrap();
    if let Some(Node::Text(existing)) = current.children.last_mut() {
        existing.push_str(&decoded);
    } else {
        current.children.push(Node::Text(decoded));
    }
}

fn close_element(stack: &mut Vec<Element>, name: &str) {
    let Some(position) = stack.iter().rposition(|element| element.tag == name) else {
        return;
    };
    if position == 0 {
        return;
    }
    while stack.len() > position {
        let element = stack.pop().unwrap();
        stack.last_mut().unwrap().children.push(Node::Element(element));
    }
}

fn find_tag_end(rest: &str) -> Option<usize> {
    let bytes = rest.as_bytes();
    let mut index = 1usize;
    let mut quote: Option<u8> = None;
    while index < bytes.len() {
        let byte = bytes[index];
        if let Some(q) = quote {
            if byte == q {
                quote = None;
            }
        } else if byte == b'"' || byte == b'\'' {
            quote = Some(byte);
        } else if byte == b'>' {
            return Some(index);
        }
        index += 1;
    }
    None
}

fn parse_tag(raw: &str, self_closing: bool) -> (String, Vec<(String, String)>) {
    let mut content = raw.trim();
    if self_closing {
        content = content.trim_end_matches('/').trim_end();
    }
    let bytes = content.as_bytes();
    let mut index = 0usize;
    while index < bytes.len() && bytes[index].is_ascii_whitespace() {
        index += 1;
    }
    let start = index;
    while index < bytes.len() && !bytes[index].is_ascii_whitespace() {
        index += 1;
    }
    let name = content[start..index].to_ascii_lowercase();
    let mut attrs = Vec::new();
    while index < bytes.len() {
        while index < bytes.len() && bytes[index].is_ascii_whitespace() {
            index += 1;
        }
        if index >= bytes.len() {
            break;
        }
        let attr_start = index;
        while index < bytes.len()
            && !bytes[index].is_ascii_whitespace()
            && bytes[index] != b'='
        {
            index += 1;
        }
        let attr_name = content[attr_start..index].to_ascii_lowercase();
        while index < bytes.len() && bytes[index].is_ascii_whitespace() {
            index += 1;
        }
        let mut value = String::new();
        if index < bytes.len() && bytes[index] == b'=' {
            index += 1;
            while index < bytes.len() && bytes[index].is_ascii_whitespace() {
                index += 1;
            }
            if index < bytes.len() && (bytes[index] == b'"' || bytes[index] == b'\'') {
                let quote = bytes[index];
                index += 1;
                let value_start = index;
                while index < bytes.len() && bytes[index] != quote {
                    index += 1;
                }
                value = decode_entities(&content[value_start..index]);
                if index < bytes.len() {
                    index += 1;
                }
            } else {
                let value_start = index;
                while index < bytes.len() && !bytes[index].is_ascii_whitespace() {
                    index += 1;
                }
                value = decode_entities(&content[value_start..index]);
            }
        }
        if !attr_name.is_empty() {
            attrs.push((attr_name, value));
        }
    }
    (name, attrs)
}

fn find_case_insensitive(haystack: &str, needle: &str) -> Option<usize> {
    let hay = haystack.as_bytes();
    let pin = needle.as_bytes();
    if pin.is_empty() || hay.len() < pin.len() {
        return None;
    }
    for start in 0..=hay.len() - pin.len() {
        if hay[start..start + pin.len()].eq_ignore_ascii_case(pin) {
            return Some(start);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn element(node: &Node) -> &Element {
        match node {
            Node::Element(element) => element,
            Node::Text(text) => panic!("expected element, got text {text:?}"),
        }
    }

    #[test]
    fn parses_nested_elements_and_attributes() {
        let document = parse(
            "<div id=\"main\" class=\"a b\"><p data-x='1'>Hello <b>world</b></p></div>",
        );
        assert_eq!(document.children.len(), 1);
        let div = element(&document.children[0]);
        assert_eq!(div.tag, "div");
        assert_eq!(div.id(), Some("main"));
        assert!(div.has_class("a") && div.has_class("b"));
        let p = element(&div.children[0]);
        assert_eq!(p.attr("data-x"), Some("1"));
        assert_eq!(p.children.len(), 2);
        assert_eq!(element(&p.children[1]).tag, "b");
        assert_eq!(div.text_content(), "Hello world");
    }

    #[test]
    fn decodes_entities_and_comments() {
        let document = parse("A &amp; B &#65; &#x42; <!-- hidden --><p>&lt;x&gt;</p>");
        assert_eq!(document.children.len(), 2);
        match &document.children[0] {
            Node::Text(text) => assert_eq!(text, "A & B A B "),
            other => panic!("expected text, got {other:?}"),
        }
        assert_eq!(element(&document.children[1]).text_content(), "<x>");
    }

    #[test]
    fn handles_void_self_closing_and_raw_style() {
        let document = parse(
            "<head><style>div { color: red; }</style></head><body><br><img src=x/><span>ok</span></body>",
        );
        let head = element(&document.children[0]);
        let style = element(&head.children[0]);
        assert_eq!(style.tag, "style");
        assert_eq!(style.text_content(), "div { color: red; }");
        let body = element(&document.children[1]);
        assert_eq!(element(&body.children[0]).tag, "br");
        assert_eq!(element(&body.children[1]).tag, "img");
        assert_eq!(element(&body.children[2]).tag, "span");
    }

    #[test]
    fn tolerates_unclosed_and_mismatched_tags() {
        let document = parse("<div><p>one<i>two</div>three");
        let div = element(&document.children[0]);
        let p = element(&div.children[0]);
        assert_eq!(p.tag, "p");
        assert_eq!(p.text_content(), "onetwo");
        match document.children.last().unwrap() {
            Node::Text(text) => assert_eq!(text, "three"),
            other => panic!("expected trailing text, got {other:?}"),
        }
    }

    #[test]
    fn decodes_numeric_entities_and_unknown_ones() {
        assert_eq!(decode_entities("&#65;&#x41;&bogus;"), "AA&bogus;");
    }
}
