//! Web encodings for `jawn-web` (A4/A5): base64 (`atob`/`btoa`) and UTF-8
//! `TextEncoder`/`TextDecoder`.
//!
//! The base64 codec and UTF-8/Latin-1 decoding are dependency-free; the
//! `__jawn_btoa`/`__jawn_atob`/`__jawn_text_encode`/`__jawn_text_decode` host
//! functions carry the work and `ENCODING_SHIM_JS` installs the globals.

use crate::runtime::{JsError, JsRuntime, JsValue};

const BASE64_ALPHABET: &[u8; 64] =
    b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// Errors from base64 and text decoding.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EncodingError {
    InvalidCharacter(char),
    InvalidBase64(String),
    InvalidUtf8,
    UnsupportedEncoding(String),
}

impl std::fmt::Display for EncodingError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            EncodingError::InvalidCharacter(ch) => {
                write!(f, "invalid character U+{:04X} for base64 input", *ch as u32)
            }
            EncodingError::InvalidBase64(reason) => write!(f, "invalid base64 input: {reason}"),
            EncodingError::InvalidUtf8 => f.write_str("input is not valid UTF-8"),
            EncodingError::UnsupportedEncoding(label) => {
                write!(f, "unsupported text encoding {label:?}")
            }
        }
    }
}

impl std::error::Error for EncodingError {}

/// Standard base64 with `=` padding.
pub fn base64_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity((bytes.len() + 2) / 3 * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
        let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
        let group = (b0 << 16) | (b1 << 8) | b2;
        out.push(BASE64_ALPHABET[((group >> 18) & 0x3F) as usize] as char);
        out.push(BASE64_ALPHABET[((group >> 12) & 0x3F) as usize] as char);
        if chunk.len() > 1 {
            out.push(BASE64_ALPHABET[((group >> 6) & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(BASE64_ALPHABET[(group & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

fn base64_value(byte: u8) -> Option<u8> {
    match byte {
        b'A'..=b'Z' => Some(byte - b'A'),
        b'a'..=b'z' => Some(byte - b'a' + 26),
        b'0'..=b'9' => Some(byte - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    }
}

/// Decode base64 (ASCII whitespace ignored, optional padding).
pub fn base64_decode(input: &str) -> Result<Vec<u8>, EncodingError> {
    let cleaned: Vec<u8> = input
        .bytes()
        .filter(|byte| !byte.is_ascii_whitespace())
        .collect();
    if cleaned.is_empty() {
        return Ok(Vec::new());
    }
    let mut values = Vec::with_capacity(cleaned.len());
    let mut padding = 0usize;
    let mut seen_padding = false;
    for byte in cleaned {
        if byte == b'=' {
            seen_padding = true;
            padding += 1;
            if padding > 2 {
                return Err(EncodingError::InvalidBase64(
                    "more than two padding characters".to_string(),
                ));
            }
            continue;
        }
        if seen_padding {
            return Err(EncodingError::InvalidBase64(
                "data after padding".to_string(),
            ));
        }
        let value = base64_value(byte).ok_or_else(|| {
            EncodingError::InvalidBase64(format!("invalid byte 0x{byte:02x}"))
        })?;
        values.push(value);
    }
    if padding > 0 && (values.len() + padding) % 4 != 0 {
        return Err(EncodingError::InvalidBase64(
            "bad padding length".to_string(),
        ));
    }
    if values.len() % 4 == 1 {
        return Err(EncodingError::InvalidBase64(
            "truncated four-character group".to_string(),
        ));
    }
    let mut out = Vec::with_capacity(values.len() * 3 / 4);
    let mut acc: u32 = 0;
    let mut bits = 0u32;
    for value in values {
        acc = (acc << 6) | value as u32;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= if bits == 0 { 0 } else { (1 << bits) - 1 };
        }
    }
    Ok(out)
}

/// `btoa`: encode a binary string (each character must be U+0000..U+00FF).
pub fn btoa(input: &str) -> Result<String, EncodingError> {
    let mut bytes = Vec::with_capacity(input.len());
    for ch in input.chars() {
        let code = ch as u32;
        if code > 0xFF {
            return Err(EncodingError::InvalidCharacter(ch));
        }
        bytes.push(code as u8);
    }
    Ok(base64_encode(&bytes))
}

/// `atob`: decode base64 into a binary string (characters 0..255).
pub fn atob(input: &str) -> Result<String, EncodingError> {
    let bytes = base64_decode(input)?;
    Ok(bytes.into_iter().map(|byte| byte as char).collect())
}

/// `TextEncoder.encode`: comma-joined UTF-8 byte values for the JS shim.
pub fn text_encode(input: &str) -> String {
    input
        .as_bytes()
        .iter()
        .map(|byte| byte.to_string())
        .collect::<Vec<_>>()
        .join(",")
}

/// `TextDecoder.decode`: decode comma-joined byte values under a label.
pub fn text_decode(label: &str, codes: &str) -> Result<String, EncodingError> {
    let label = label.trim().to_ascii_lowercase();
    let mut bytes = Vec::new();
    if !codes.trim().is_empty() {
        for part in codes.split(',') {
            let value: i32 = part
                .trim()
                .parse()
                .map_err(|_| EncodingError::InvalidBase64(format!("bad byte {part:?}")))?;
            if !(0..=255).contains(&value) {
                return Err(EncodingError::InvalidBase64(format!(
                    "byte out of range {value}"
                )));
            }
            bytes.push(value as u8);
        }
    }
    match label.as_str() {
        "" | "utf-8" | "utf8" | "unicode-1-1-utf-8" => String::from_utf8(bytes)
            .map_err(|_| EncodingError::InvalidUtf8),
        "latin1" | "iso-8859-1" | "iso8859-1" | "windows-1252" | "ascii" | "us-ascii" => {
            Ok(bytes.into_iter().map(|byte| byte as char).collect())
        }
        other => Err(EncodingError::UnsupportedEncoding(other.to_string())),
    }
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

/// Register the encoding host functions and evaluate `ENCODING_SHIM_JS`.
pub fn install_host_functions(runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
    runtime.define_host_function(
        "__jawn_btoa",
        Box::new(|args| {
            let input = string_arg(args.first(), "btoa input")?;
            btoa(&input)
                .map(|encoded| JsValue::String(encoded))
                .map_err(|error| JsError::new(error.to_string()))
        }),
    )?;
    runtime.define_host_function(
        "__jawn_atob",
        Box::new(|args| {
            let input = string_arg(args.first(), "atob input")?;
            atob(&input)
                .map(|decoded| JsValue::String(decoded))
                .map_err(|error| JsError::new(error.to_string()))
        }),
    )?;
    runtime.define_host_function(
        "__jawn_text_encode",
        Box::new(|args| {
            let input = string_arg(args.first(), "TextEncoder input")?;
            Ok(JsValue::String(text_encode(&input)))
        }),
    )?;
    runtime.define_host_function(
        "__jawn_text_decode",
        Box::new(|args| {
            let codes = string_arg(args.first(), "TextDecoder bytes")?;
            let label = args
                .get(1)
                .and_then(JsValue::as_str)
                .unwrap_or("utf-8")
                .to_string();
            text_decode(&label, &codes)
                .map(JsValue::String)
                .map_err(|error| JsError::new(error.to_string()))
        }),
    )?;
    runtime.eval(ENCODING_SHIM_JS)?;
    Ok(())
}

/// JavaScript shim installing `atob`, `btoa`, `TextEncoder` and `TextDecoder`.
pub const ENCODING_SHIM_JS: &str = r##"
(function () {
  globalThis.btoa = function (value) { return String(__jawn_btoa(String(value))); };
  globalThis.atob = function (value) { return String(__jawn_atob(String(value))); };
  function TextEncoder() { this.encoding = "utf-8"; }
  TextEncoder.prototype.encode = function (text) {
    var raw = String(__jawn_text_encode(String(text)));
    var out = [];
    if (raw.length) {
      var parts = raw.split(",");
      for (var i = 0; i < parts.length; i++) { out.push(Number(parts[i])); }
    }
    return out;
  };
  globalThis.TextEncoder = TextEncoder;
  function TextDecoder(label) {
    this.encoding = (label === undefined || label === null)
      ? "utf-8"
      : String(label).toLowerCase();
  }
  TextDecoder.prototype.decode = function (bytes) {
    var codes = "";
    if (bytes && typeof bytes.length === "number") {
      var parts = [];
      for (var i = 0; i < bytes.length; i++) { parts.push(Number(bytes[i])); }
      codes = parts.join(",");
    }
    return String(__jawn_text_decode(codes, this.encoding));
  };
  globalThis.TextDecoder = TextDecoder;
})();
"##;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_roundtrips_padding_and_whitespace() {
        assert_eq!(base64_encode(b"hi"), "aGk=");
        assert_eq!(base64_encode(b"hello"), "aGVsbG8=");
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_decode("aGk=").unwrap(), b"hi");
        assert_eq!(base64_decode("a G\nk=").unwrap(), b"hi");
        assert_eq!(base64_decode("aGVsbG8").unwrap(), b"hello");
        assert_eq!(base64_decode("").unwrap(), Vec::<u8>::new());
        assert!(base64_decode("a$b=").is_err());
        assert!(base64_decode("aG=k").is_err());
        assert!(base64_decode("a").is_err());
    }

    #[test]
    fn btoa_and_atob_carry_binary_strings() {
        assert_eq!(btoa("hi").unwrap(), "aGk=");
        assert_eq!(atob("aGk=").unwrap(), "hi");
        assert_eq!(btoa("\u{00E9}").unwrap(), "6Q==");
        assert_eq!(atob("6Q==").unwrap(), "\u{00E9}");
        assert!(btoa("\u{0100}").is_err());
        assert!(atob("!!!").is_err());
    }

    #[test]
    fn text_encoder_and_decoder_cover_utf8_and_latin1() {
        assert_eq!(text_encode("hi"), "104,105");
        assert_eq!(text_encode("h\u{00E9}"), "104,195,169");
        assert_eq!(text_decode("utf-8", "104,195,169").unwrap(), "h\u{00E9}");
        assert_eq!(text_decode("", "104,105").unwrap(), "hi");
        assert_eq!(text_decode("iso-8859-1", "104,233").unwrap(), "h\u{00E9}");
        assert!(text_decode("utf-8", "195").is_err());
        assert!(text_decode("utf-8", "300").is_err());
        assert!(text_decode("ebcdic", "104").is_err());
    }

    #[test]
    fn encoding_host_functions_and_shim_cross_the_seam() {
        use crate::runtime::test_support::RecordingRuntime;
        let mut runtime = RecordingRuntime::new();
        install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("TextEncoder"))
            .unwrap();
        for needle in ["TextEncoder", "TextDecoder", "globalThis.btoa", "globalThis.atob"] {
            assert!(shim.contains(needle), "{needle} missing from the encoding shim");
        }
        assert_eq!(
            runtime.call_global("__jawn_btoa", &["hi".into()]).unwrap(),
            JsValue::String("aGk=".into())
        );
        assert_eq!(
            runtime.call_global("__jawn_atob", &["aGk=".into()]).unwrap(),
            JsValue::String("hi".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_text_encode", &["h\u{00E9}".into()])
                .unwrap(),
            JsValue::String("104,195,169".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_text_decode",
                    &["104,195,169".into(), "utf-8".into()]
                )
                .unwrap(),
            JsValue::String("h\u{00E9}".into())
        );
    }
}
