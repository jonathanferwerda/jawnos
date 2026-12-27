//! A small HTML tokenizer and tree builder for the first jawn-web slice.
//!
//! The parser covers the subset the house pages use first: elements and
//! attributes, comments and doctype, void and self-closing tags, raw `<style>`
//! and `<script>` text (and `<noscript>` as raw text while scripting is on),
//! RCDATA `<textarea>`/`<title>` text (entities decoded,
//! tags kept literal), basic character references, and tolerant nesting. It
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
    /// Live scroll offset baked into layout snapshots by `Dom::to_document`.
    pub scroll_left: i32,
    pub scroll_top: i32,
    /// The live DOM node id this snapshot element came from (0 for parsed
    /// elements outside a `Dom`), so CSS animations and events can key to it.
    pub dom_node: u64,
}

impl Element {
    pub fn new(tag: &str) -> Element {
        Element {
            tag: tag.to_ascii_lowercase(),
            attrs: Vec::new(),
            children: Vec::new(),
            scroll_left: 0,
            scroll_top: 0,
            dom_node: 0,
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

/// Default cap on nodes in one page's live DOM (A4.4 resource policy).
pub const DEFAULT_MAX_NODES: usize = 100_000;

/// Parse one HTML fragment/document into a tolerant tree.
pub fn parse(html: &str) -> Document {
    parse_with_limit(html, DEFAULT_MAX_NODES)
}

/// Parse and keep at most `max_nodes` nodes (elements and text) in document
/// order. Nodes past the cap are dropped so an oversized document cannot grow
/// the live DOM without bound.
pub fn parse_with_limit(html: &str, max_nodes: usize) -> Document {
    let mut document = parse_unbounded(html);
    truncate_document(&mut document, max_nodes);
    document
}

/// Count the element and text nodes in a parsed forest.
pub fn count_nodes(nodes: &[Node]) -> usize {
    let mut total = 0usize;
    for node in nodes {
        total += 1;
        if let Node::Element(element) = node {
            total += count_nodes(&element.children);
        }
    }
    total
}

/// Keep the first `max_nodes` nodes of a document in pre-order, dropping the
/// rest. The document root itself is not counted.
pub fn truncate_document(document: &mut Document, max_nodes: usize) {
    let mut budget = max_nodes;
    keep_within_limit(&mut document.children, &mut budget);
}

fn keep_within_limit(nodes: &mut Vec<Node>, budget: &mut usize) {
    let mut index = 0usize;
    while index < nodes.len() {
        if *budget == 0 {
            nodes.truncate(index);
            return;
        }
        *budget -= 1;
        if let Node::Element(element) = &mut nodes[index] {
            keep_within_limit(&mut element.children, budget);
        }
        index += 1;
    }
}

fn parse_unbounded(html: &str) -> Document {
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
        let raw_text_tag = matches!(
            name.as_str(),
            "style" | "script" | "xmp" | "iframe" | "noembed" | "noframes" | "noscript"
        );
        let rcdata_tag = name == "textarea" || name == "title";
        if name == "plaintext" && !self_closing {
            let mut element = Element::new(&name);
            element.attrs = attrs;
            if index < html.len() {
                element
                    .children
                    .push(Node::Text(html[index..].to_string()));
            }
            stack.last_mut().unwrap().children.push(Node::Element(element));
            index = html.len();
            continue;
        }
        if (raw_text_tag || rcdata_tag) && !self_closing {
            let mut element = Element::new(&name);
            element.attrs = attrs;
            if let Some(relative_close) = find_closing_tag(&html[index..], &name) {
                let raw = &html[index..index + relative_close];
                if !raw.is_empty() {
                    let text = if rcdata_tag {
                        decode_entities(raw)
                    } else {
                        raw.to_string()
                    };
                    element.children.push(Node::Text(text));
                }
                stack.last_mut().unwrap().children.push(Node::Element(element));
                let after = index + relative_close;
                index = html[after..]
                    .find('>')
                    .map(|p| after + p + 1)
                    .unwrap_or(html.len());
            } else {
                if index < html.len() {
                    let raw = &html[index..];
                    let text = if rcdata_tag {
                        decode_entities(raw)
                    } else {
                        raw.to_string()
                    };
                    element.children.push(Node::Text(text));
                }
                stack.last_mut().unwrap().children.push(Node::Element(element));
                index = html.len();
            }
            continue;
        }
        auto_close_before(&mut stack, &name);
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
                    _ => named_entity(entity),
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

/// Common named HTML character references beyond the five basic ones.
fn named_entity(name: &str) -> Option<char> {
    let ch = match name {
        "copy" => '©',
        "reg" => '®',
        "trade" => '™',
        "mdash" => '—',
        "ndash" => '–',
        "hellip" => '…',
        "laquo" => '«',
        "raquo" => '»',
        "lsquo" => '‘',
        "rsquo" => '’',
        "ldquo" => '“',
        "rdquo" => '”',
        "sbquo" => '‚',
        "bdquo" => '„',
        "deg" => '°',
        "times" => '×',
        "divide" => '÷',
        "plusmn" => '±',
        "middot" => '·',
        "bull" => '•',
        "euro" => '€',
        "pound" => '£',
        "yen" => '¥',
        "cent" => '¢',
        "curren" => '¤',
        "sect" => '§',
        "para" => '¶',
        "micro" => 'µ',
        "larr" => '←',
        "rarr" => '→',
        "uarr" => '↑',
        "darr" => '↓',
        "harr" => '↔',
        "le" => '≤',
        "ge" => '≥',
        "ne" => '≠',
        "equiv" => '≡',
        "asymp" => '≈',
        "infin" => '∞',
        "sum" => '∑',
        "prod" => '∏',
        "radic" => '√',
        "minus" => '−',
        "lowast" => '∗',
        "sdot" => '⋅',
        "permil" => '‰',
        "prime" => '′',
        "Prime" => '″',
        "iexcl" => '¡',
        "iquest" => '¿',
        "ordf" => 'ª',
        "ordm" => 'º',
        "acute" => '´',
        "cedil" => '¸',
        "uml" => '¨',
        "macr" => '¯',
        "brvbar" => '¦',
        "not" => '¬',
        "sup1" => '¹',
        "sup2" => '²',
        "sup3" => '³',
        "frac14" => '¼',
        "frac12" => '½',
        "frac34" => '¾',
        "shy" => '\u{00AD}',
        "ensp" => '\u{2002}',
        "emsp" => '\u{2003}',
        "thinsp" => '\u{2009}',
        "zwnj" => '\u{200C}',
        "zwj" => '\u{200D}',
        "lrm" => '\u{200E}',
        "rlm" => '\u{200F}',
        "agrave" => 'à',
        "aacute" => 'á',
        "acirc" => 'â',
        "atilde" => 'ã',
        "auml" => 'ä',
        "aring" => 'å',
        "aelig" => 'æ',
        "ccedil" => 'ç',
        "egrave" => 'è',
        "eacute" => 'é',
        "ecirc" => 'ê',
        "euml" => 'ë',
        "igrave" => 'ì',
        "iacute" => 'í',
        "icirc" => 'î',
        "iuml" => 'ï',
        "ntilde" => 'ñ',
        "ograve" => 'ò',
        "oacute" => 'ó',
        "ocirc" => 'ô',
        "otilde" => 'õ',
        "ouml" => 'ö',
        "oslash" => 'ø',
        "ugrave" => 'ù',
        "uacute" => 'ú',
        "ucirc" => 'û',
        "uuml" => 'ü',
        "yacute" => 'ý',
        "yuml" => 'ÿ',
        "szlig" => 'ß',
        "Agrave" => 'À',
        "Aacute" => 'Á',
        "Acirc" => 'Â',
        "Auml" => 'Ä',
        "Aring" => 'Å',
        "AElig" => 'Æ',
        "Ccedil" => 'Ç',
        "Egrave" => 'È',
        "Eacute" => 'É',
        "Ecirc" => 'Ê',
        "Euml" => 'Ë',
        "Ntilde" => 'Ñ',
        "Ouml" => 'Ö',
        "Uuml" => 'Ü',
        "alpha" => 'α',
        "beta" => 'β',
        "gamma" => 'γ',
        "delta" => 'δ',
        "pi" => 'π',
        "sigma" => 'σ',
        "omega" => 'ω',
        "mu" => 'μ',
        _ => return None,
    };
    Some(ch)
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

/// Pop open elements whose end tag is optional when `incoming` starts.
fn auto_close_before(stack: &mut Vec<Element>, incoming: &str) {
    while stack.len() > 1 {
        let open = stack.last().unwrap().tag.as_str();
        if !optional_end_tag_closed_by(open, incoming) {
            break;
        }
        let element = stack.pop().unwrap();
        stack.last_mut().unwrap().children.push(Node::Element(element));
    }
}

fn optional_end_tag_closed_by(open: &str, incoming: &str) -> bool {
    if open == "p" && closes_paragraph(incoming) {
        return true;
    }
    match incoming {
        "li" => open == "li",
        "dt" | "dd" => matches!(open, "dt" | "dd"),
        "option" => open == "option",
        "optgroup" => matches!(open, "option" | "optgroup"),
        "tr" => matches!(open, "td" | "th" | "tr"),
        "td" | "th" => matches!(open, "td" | "th"),
        "thead" | "tbody" | "tfoot" => {
            matches!(open, "td" | "th" | "tr" | "thead" | "tbody" | "tfoot")
        }
        _ => false,
    }
}

fn closes_paragraph(incoming: &str) -> bool {
    matches!(
        incoming,
        "address"
            | "article"
            | "aside"
            | "blockquote"
            | "details"
            | "div"
            | "dl"
            | "fieldset"
            | "figcaption"
            | "figure"
            | "footer"
            | "form"
            | "h1"
            | "h2"
            | "h3"
            | "h4"
            | "h5"
            | "h6"
            | "header"
            | "hgroup"
            | "hr"
            | "main"
            | "menu"
            | "nav"
            | "ol"
            | "p"
            | "pre"
            | "section"
            | "table"
            | "ul"
    )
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

/// Find a closing `</name` tag at a tag boundary (followed by whitespace, `>`
/// or `/`), case-insensitively. A prefix such as `</stylex>` is not a close.
fn find_closing_tag(haystack: &str, name: &str) -> Option<usize> {
    let bytes = haystack.as_bytes();
    let needle = format!("</{}", name.to_ascii_lowercase());
    let needle = needle.as_bytes();
    if needle.is_empty() || bytes.len() < needle.len() {
        return None;
    }
    let mut index = 0;
    while index + needle.len() <= bytes.len() {
        if bytes[index..index + needle.len()].eq_ignore_ascii_case(needle) {
            let after = index + needle.len();
            let boundary = after == bytes.len()
                || bytes[after].is_ascii_whitespace()
                || bytes[after] == b'>'
                || bytes[after] == b'/';
            if boundary {
                return Some(index);
            }
        }
        index += 1;
    }
    None
}

#[allow(dead_code)]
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

    #[test]
    fn textarea_and_title_are_rcdata_and_decode_entities() {
        let document = parse(
            "<div><textarea name=\"t\"><b>x</b> &amp;</textarea>\
             <title>A &amp; B</title>\
             <script>if (a < b) x = \"&amp;\";</script></div>",
        );
        let div = element(&document.children[0]);
        let textarea = element(&div.children[0]);
        assert_eq!(textarea.tag, "textarea");
        assert_eq!(textarea.children.len(), 1);
        match &textarea.children[0] {
            Node::Text(text) => assert_eq!(text, "<b>x</b> &"),
            other => panic!("expected text, got {other:?}"),
        }
        assert_eq!(element(&div.children[1]).text_content(), "A & B");
        assert_eq!(
            element(&div.children[2]).text_content(),
            "if (a < b) x = \"&amp;\";"
        );
    }

    #[test]
    fn decodes_named_entities_breadth() {
        assert_eq!(
            decode_entities("&copy; &mdash; &hellip; &euro; &eacute; &larr; &times; &frac12;"),
            "© — … € é ← × ½"
        );
        assert_eq!(decode_entities("&Alpha;&bogus;&copy"), "&Alpha;&bogus;&copy");
        let document = parse("<a title=\"&copy; 2026&mdash;R&amp;D\">x</a>");
        let link = element(&document.children[0]);
        assert_eq!(link.attr("title"), Some("© 2026—R&D"));
    }

    #[test]
    fn raw_text_closes_only_on_a_tag_boundary() {
        let document = parse("<style>a</stylex>b</style><textarea>one</textareaX>two</textarea>");
        let style = element(&document.children[0]);
        assert_eq!(style.text_content(), "a</stylex>b");
        let textarea = element(&document.children[1]);
        assert_eq!(textarea.text_content(), "one</textareaX>two");
    }

    #[test]
    fn optional_end_tags_close_automatically() {
        let document = parse("<ul><li>one<li>two</ul>");
        let ul = element(&document.children[0]);
        assert_eq!(ul.children.len(), 2);
        assert_eq!(element(&ul.children[0]).tag, "li");
        assert_eq!(element(&ul.children[0]).text_content(), "one");
        assert_eq!(element(&ul.children[1]).text_content(), "two");

        let document = parse("<p>Hello<div>World</div>");
        assert_eq!(element(&document.children[0]).tag, "p");
        assert_eq!(element(&document.children[0]).text_content(), "Hello");
        assert_eq!(element(&document.children[1]).tag, "div");
        assert_eq!(element(&document.children[1]).text_content(), "World");

        let document = parse("<dl><dt>A<dd>B<dt>C</dl>");
        let dl = element(&document.children[0]);
        assert_eq!(dl.children.len(), 3);
        assert_eq!(element(&dl.children[0]).tag, "dt");
        assert_eq!(element(&dl.children[1]).tag, "dd");
        assert_eq!(element(&dl.children[2]).tag, "dt");

        let document = parse("<select><option>a<option>b</select>");
        let select = element(&document.children[0]);
        assert_eq!(select.children.len(), 2);
        assert_eq!(element(&select.children[1]).text_content(), "b");

        let document = parse("<table><tr><td>a<td>b<tr><td>c</table>");
        let table = element(&document.children[0]);
        assert_eq!(table.children.len(), 2);
        let row1 = element(&table.children[0]);
        assert_eq!(row1.children.len(), 2);
        assert_eq!(element(&row1.children[0]).text_content(), "a");
        assert_eq!(element(&row1.children[1]).text_content(), "b");
        let row2 = element(&table.children[1]);
        assert_eq!(element(&row2.children[0]).text_content(), "c");
    }

    #[test]
    fn rawtext_elements_keep_markup_as_text() {
        let document = parse(
            "<xmp><b>raw</b> &amp;</xmp>\
             <iframe><p>fallback</p> &amp;</iframe>\
             <noembed><img src=x> &amp;</noembed>\
             <noframes><p>x</p></noframes>",
        );
        assert_eq!(document.children.len(), 4);
        let xmp = element(&document.children[0]);
        assert_eq!(xmp.tag, "xmp");
        assert_eq!(xmp.children.len(), 1);
        assert_eq!(xmp.text_content(), "<b>raw</b> &amp;");
        let iframe = element(&document.children[1]);
        assert_eq!(iframe.tag, "iframe");
        assert_eq!(iframe.text_content(), "<p>fallback</p> &amp;");
        let noembed = element(&document.children[2]);
        assert_eq!(noembed.text_content(), "<img src=x> &amp;");
        let noframes = element(&document.children[3]);
        assert_eq!(noframes.text_content(), "<p>x</p>");
        // A closing tag inside the raw text ends it only on a real tag boundary.
        let document = parse("<xmp>a</xmpx>b</xmp><p>after</p>");
        assert_eq!(element(&document.children[0]).text_content(), "a</xmpx>b");
        assert_eq!(element(&document.children[1]).tag, "p");
    }

    #[test]
    fn noscript_is_raw_text_when_scripting_is_enabled() {
        let document = parse(
            "<body><noscript><img src=x onerror=go()><script>bad()</script></noscript><p>ok</p></body>",
        );
        let body = element(&document.children[0]);
        let noscript = element(&body.children[0]);
        assert_eq!(noscript.tag, "noscript");
        assert_eq!(noscript.children.len(), 1, "noscript content stays one text node");
        match &noscript.children[0] {
            Node::Text(text) => assert_eq!(
                text,
                "<img src=x onerror=go()><script>bad()</script>"
            ),
            other => panic!("expected text, got {other:?}"),
        }
        let p = element(&body.children[1]);
        assert_eq!(p.tag, "p");
        assert_eq!(p.text_content(), "ok");
        let empty = parse("<noscript><b>x</b></noscript>");
        assert_eq!(element(&empty.children[0]).text_content(), "<b>x</b>");
    }

    #[test]
    fn plaintext_consumes_the_rest_of_the_document() {
        let document = parse("<div>a</div><plaintext><b>raw</b> &amp;</plaintext> tail");
        assert_eq!(document.children.len(), 2);
        assert_eq!(element(&document.children[0]).tag, "div");
        let plaintext = element(&document.children[1]);
        assert_eq!(plaintext.tag, "plaintext");
        assert_eq!(plaintext.children.len(), 1);
        assert_eq!(
            plaintext.text_content(),
            "<b>raw</b> &amp;</plaintext> tail"
        );
        let empty = parse("<plaintext>");
        assert_eq!(element(&empty.children[0]).text_content(), "");
    }

    #[test]
    fn parse_with_limit_truncates_nodes_in_document_order() {
        let html_text = "<p id=\"a\">1</p><p id=\"b\">2</p><p id=\"c\">3</p>";
        let full = parse(html_text);
        assert_eq!(count_nodes(&full.children), 6);
        let limited = parse_with_limit(html_text, 3);
        assert_eq!(count_nodes(&limited.children), 3);
        assert_eq!(element(&limited.children[0]).attr("id"), Some("a"));
        assert_eq!(element(&limited.children[0]).text_content(), "1");
        assert_eq!(element(&limited.children[1]).attr("id"), Some("b"));
        let mut truncated = full.clone();
        truncate_document(&mut truncated, 2);
        assert_eq!(count_nodes(&truncated.children), 2);
        assert_eq!(element(&truncated.children[0]).attr("id"), Some("a"));
    }
}
