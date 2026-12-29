//! Certificate pinning for `jawn-web` (A5).
//!
//! Hosts may pin a SHA-256 digest of a server's DER certificate or of its
//! Subject Public Key Info (SPKI) bytes. The set is plain Rust state the TLS
//! transports and the host check after the certificate chain is accepted: a
//! pinned host whose peer matches no pin is refused, while an unpinned host
//! keeps the normal platform CA validation. There is no dependency: SHA-256,
//! base64 and the pin file parser live here.

use std::collections::BTreeMap;
use std::fmt;

/// Which part of the peer certificate a pin hashes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PinKind {
    /// SHA-256 of the DER-encoded certificate.
    Certificate,
    /// SHA-256 of the DER-encoded Subject Public Key Info.
    Spki,
}

impl PinKind {
    fn prefix(self) -> &'static str {
        match self {
            PinKind::Certificate => "sha256/",
            PinKind::Spki => "spki-sha256/",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PinError {
    InvalidHost(String),
    InvalidPin(String),
    InvalidLine { line: usize, message: String },
    Mismatch { host: String },
}

impl fmt::Display for PinError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PinError::InvalidHost(host) => write!(f, "invalid pin host: {host:?}"),
            PinError::InvalidPin(message) => write!(f, "invalid certificate pin: {message}"),
            PinError::InvalidLine { line, message } => {
                write!(f, "pin file line {line}: {message}")
            }
            PinError::Mismatch { host } => {
                write!(f, "certificate for {host} matched no configured pin")
            }
        }
    }
}

impl std::error::Error for PinError {}

/// One SHA-256 certificate or SPKI pin.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CertificatePin {
    pub kind: PinKind,
    pub sha256: [u8; 32],
}

impl CertificatePin {
    /// A pin over the DER-encoded certificate bytes.
    pub fn certificate(der_certificate: &[u8]) -> CertificatePin {
        CertificatePin {
            kind: PinKind::Certificate,
            sha256: sha256(der_certificate),
        }
    }

    /// A pin over DER-encoded Subject Public Key Info bytes.
    pub fn spki(der_spki: &[u8]) -> CertificatePin {
        CertificatePin {
            kind: PinKind::Spki,
            sha256: sha256(der_spki),
        }
    }

    pub fn from_digest(kind: PinKind, digest: [u8; 32]) -> CertificatePin {
        CertificatePin {
            kind,
            sha256: digest,
        }
    }

    /// Parse a base64 or base64url 32-byte digest.
    pub fn from_base64(kind: PinKind, text: &str) -> Result<CertificatePin, PinError> {
        let bytes = decode_base64(text)
            .ok_or_else(|| PinError::InvalidPin("pin is not valid base64".to_string()))?;
        let digest: [u8; 32] = bytes
            .try_into()
            .map_err(|_| PinError::InvalidPin("pin digest must be 32 bytes".to_string()))?;
        Ok(CertificatePin {
            kind,
            sha256: digest,
        })
    }

    /// Parse a 64-character hex digest.
    pub fn from_hex(kind: PinKind, text: &str) -> Result<CertificatePin, PinError> {
        let text = text.trim();
        if text.len() != 64 {
            return Err(PinError::InvalidPin(
                "hex pin must be 64 characters".to_string(),
            ));
        }
        let mut digest = [0u8; 32];
        for (index, chunk) in text.as_bytes().chunks_exact(2).enumerate() {
            let pair = std::str::from_utf8(chunk)
                .map_err(|_| PinError::InvalidPin("hex pin is not ASCII".to_string()))?;
            digest[index] = u8::from_str_radix(pair, 16)
                .map_err(|_| PinError::InvalidPin("hex pin has a bad byte".to_string()))?;
        }
        Ok(CertificatePin {
            kind,
            sha256: digest,
        })
    }

    /// Parse `sha256/<base64>`, `spki-sha256/<base64>`, `sha256:<hex>` or a
    /// bare base64/hex digest.
    pub fn parse(text: &str) -> Result<CertificatePin, PinError> {
        let trimmed = text.trim();
        let (kind, payload) = if let Some(rest) = trimmed.strip_prefix("spki-sha256/") {
            (PinKind::Spki, rest)
        } else if let Some(rest) = trimmed.strip_prefix("spki-sha256:") {
            (PinKind::Spki, rest)
        } else if let Some(rest) = trimmed.strip_prefix("sha256/") {
            (PinKind::Certificate, rest)
        } else if let Some(rest) = trimmed.strip_prefix("sha256:") {
            (PinKind::Certificate, rest)
        } else if let Some(rest) = trimmed.strip_prefix("sha256-") {
            (PinKind::Certificate, rest)
        } else {
            (PinKind::Certificate, trimmed)
        };
        let payload = payload.trim();
        if payload.len() == 64 && payload.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            CertificatePin::from_hex(kind, payload)
        } else {
            CertificatePin::from_base64(kind, payload)
        }
    }

    pub fn to_base64(&self) -> String {
        encode_base64(&self.sha256)
    }

    pub fn to_hex(&self) -> String {
        let mut out = String::with_capacity(64);
        for byte in self.sha256 {
            out.push_str(&format!("{byte:02x}"));
        }
        out
    }

    pub fn to_text(&self) -> String {
        format!("{}{}", self.kind.prefix(), self.to_base64())
    }

    fn matches(&self, certificate_hash: &[u8; 32], spki_hash: Option<&[u8; 32]>) -> bool {
        match self.kind {
            PinKind::Certificate => constant_time_eq(&self.sha256, certificate_hash),
            PinKind::Spki => spki_hash.map_or(false, |hash| constant_time_eq(&self.sha256, hash)),
        }
    }
}

/// A set of host certificate pins: exact hosts plus `*.example.com` wildcards.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CertificatePins {
    hosts: BTreeMap<String, Vec<CertificatePin>>,
}

impl CertificatePins {
    pub fn new() -> CertificatePins {
        CertificatePins::default()
    }

    pub fn is_empty(&self) -> bool {
        self.hosts.is_empty()
    }

    pub fn host_count(&self) -> usize {
        self.hosts.len()
    }

    pub fn pin_count(&self) -> usize {
        self.hosts.values().map(Vec::len).sum()
    }

    pub fn hosts(&self) -> Vec<String> {
        self.hosts.keys().cloned().collect()
    }

    /// Add a pin for `host`; with a `*.example.com` host it covers subdomains.
    pub fn add_pin(&mut self, host: &str, pin: CertificatePin) -> Result<(), PinError> {
        let host = normalize_host(host)?;
        let pins = self.hosts.entry(host).or_default();
        if !pins.contains(&pin) {
            pins.push(pin);
        }
        Ok(())
    }

    /// Replace the pins for `host` with one pin.
    pub fn set_pin(&mut self, host: &str, pin: CertificatePin) -> Result<(), PinError> {
        let host = normalize_host(host)?;
        self.hosts.insert(host, vec![pin]);
        Ok(())
    }

    pub fn clear_host(&mut self, host: &str) -> bool {
        let host = host.trim().trim_end_matches('.').to_ascii_lowercase();
        self.hosts.remove(&host).is_some()
    }

    pub fn clear(&mut self) {
        self.hosts.clear();
    }

    /// True when `host` has an exact or wildcard pin set.
    pub fn has_pins(&self, host: &str) -> bool {
        !self.pins_for(host).is_empty()
    }

    /// The pins that apply to `host`: the exact host's pins when present,
    /// otherwise any matching `*.suffix` wildcard pins.
    pub fn pins_for(&self, host: &str) -> Vec<CertificatePin> {
        let Ok(host) = normalize_host(host) else {
            return Vec::new();
        };
        if let Some(pins) = self.hosts.get(&host) {
            return pins.clone();
        }
        let mut out = Vec::new();
        for (pattern, pins) in &self.hosts {
            if let Some(suffix) = pattern.strip_prefix("*.") {
                if host.len() > suffix.len() + 1
                    && host.ends_with(suffix)
                    && host.as_bytes()[host.len() - suffix.len() - 1] == b'.'
                {
                    out.extend(pins.iter().copied());
                }
            }
        }
        out
    }

    /// Verify a peer certificate for `host`: an unpinned host always passes;
    /// a pinned host must match at least one certificate or SPKI digest.
    pub fn verify(
        &self,
        host: &str,
        der_certificate: &[u8],
        der_spki: Option<&[u8]>,
    ) -> Result<(), PinError> {
        let pins = self.pins_for(host);
        if pins.is_empty() {
            return Ok(());
        }
        let certificate_hash = sha256(der_certificate);
        let spki_hash = der_spki.map(sha256);
        if pins
            .iter()
            .any(|pin| pin.matches(&certificate_hash, spki_hash.as_ref()))
        {
            Ok(())
        } else {
            Err(PinError::Mismatch {
                host: host.trim().trim_end_matches('.').to_ascii_lowercase(),
            })
        }
    }

    /// Load pins from text, one `host pin` per line; `#` starts a comment.
    /// A pin is `sha256/<base64>`, `spki-sha256/<base64>`, `sha256:<hex>` or a
    /// bare digest. Returns how many pins were added.
    pub fn load_from_text(&mut self, text: &str) -> Result<usize, PinError> {
        let mut added = 0usize;
        for (index, raw) in text.lines().enumerate() {
            let line = raw.split('#').next().unwrap_or("").trim();
            if line.is_empty() {
                continue;
            }
            let mut parts = line.split_whitespace();
            let host = parts.next().ok_or_else(|| PinError::InvalidLine {
                line: index + 1,
                message: "missing host".to_string(),
            })?;
            let pin_text = parts.next().ok_or_else(|| PinError::InvalidLine {
                line: index + 1,
                message: "missing pin".to_string(),
            })?;
            if parts.next().is_some() {
                return Err(PinError::InvalidLine {
                    line: index + 1,
                    message: "unexpected extra columns".to_string(),
                });
            }
            let pin = CertificatePin::parse(pin_text).map_err(|error| PinError::InvalidLine {
                line: index + 1,
                message: error.to_string(),
            })?;
            self.add_pin(host, pin)
                .map_err(|error| PinError::InvalidLine {
                    line: index + 1,
                    message: error.to_string(),
                })?;
            added += 1;
        }
        Ok(added)
    }

    /// Render every pin as `host pin`, one per line.
    pub fn to_text(&self) -> String {
        let mut out = String::new();
        for (host, pins) in &self.hosts {
            for pin in pins {
                out.push_str(host);
                out.push(' ');
                out.push_str(&pin.to_text());
                out.push('\n');
            }
        }
        out
    }
}

fn normalize_host(host: &str) -> Result<String, PinError> {
    let host = host.trim().trim_end_matches('.').to_ascii_lowercase();
    if host.is_empty() || host.contains('/') || host.contains(char::is_whitespace) {
        return Err(PinError::InvalidHost(host));
    }
    if let Some(suffix) = host.strip_prefix("*.") {
        if suffix.is_empty() || suffix.contains('*') || suffix.starts_with('.') {
            return Err(PinError::InvalidHost(host));
        }
        return Ok(format!("*.{suffix}"));
    }
    if host.contains('*') {
        return Err(PinError::InvalidHost(host));
    }
    Ok(host)
}

fn constant_time_eq(a: &[u8; 32], b: &[u8; 32]) -> bool {
    let mut diff = 0u8;
    for index in 0..32 {
        diff |= a[index] ^ b[index];
    }
    diff == 0
}

/// SHA-256 of `data` (FIPS 180-4), dependency-free.
pub fn sha256(data: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut state: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut message = data.to_vec();
    message.push(0x80);
    while message.len() % 64 != 56 {
        message.push(0);
    }
    message.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in message.chunks_exact(64) {
        let mut words = [0u32; 64];
        for (index, word) in words.iter_mut().take(16).enumerate() {
            let start = index * 4;
            *word = u32::from_be_bytes([
                chunk[start],
                chunk[start + 1],
                chunk[start + 2],
                chunk[start + 3],
            ]);
        }
        for index in 16..64 {
            let s0 = words[index - 15].rotate_right(7)
                ^ words[index - 15].rotate_right(18)
                ^ (words[index - 15] >> 3);
            let s1 = words[index - 2].rotate_right(17)
                ^ words[index - 2].rotate_right(19)
                ^ (words[index - 2] >> 10);
            words[index] = words[index - 16]
                .wrapping_add(s0)
                .wrapping_add(words[index - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = state;
        for index in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[index])
                .wrapping_add(words[index]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);
            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
        state[4] = state[4].wrapping_add(e);
        state[5] = state[5].wrapping_add(f);
        state[6] = state[6].wrapping_add(g);
        state[7] = state[7].wrapping_add(h);
    }
    let mut out = [0u8; 32];
    for (index, word) in state.iter().enumerate() {
        out[index * 4..index * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

/// Standard base64 with padding (used by CSP script hashes too).
pub fn base64_encode(bytes: &[u8]) -> String {
    encode_base64(bytes)
}

fn encode_base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
        let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
        let value = (b0 << 16) | (b1 << 8) | b2;
        out.push(ALPHABET[((value >> 18) & 63) as usize] as char);
        out.push(ALPHABET[((value >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(ALPHABET[((value >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(ALPHABET[(value & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

pub fn decode_base64(text: &str) -> Option<Vec<u8>> {
    let mut values = Vec::new();
    for ch in text.chars() {
        let value = match ch {
            'A'..='Z' => ch as u8 - b'A',
            'a'..='z' => ch as u8 - b'a' + 26,
            '0'..='9' => ch as u8 - b'0' + 52,
            '+' | '-' => 62,
            '/' | '_' => 63,
            '=' => continue,
            other if other.is_whitespace() => continue,
            _ => return None,
        };
        values.push(value as u32);
    }
    if values.len() % 4 == 1 {
        return None;
    }
    let mut out = Vec::new();
    let mut buffer = 0u32;
    let mut bits = 0u32;
    for value in values {
        buffer = (buffer << 6) | value;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((buffer >> bits) as u8);
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_matches_known_vectors() {
        assert_eq!(
            CertificatePin::certificate(b"abc").to_hex(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            CertificatePin::certificate(b"").to_hex(),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        let long = vec![b'a'; 1000];
        assert_eq!(
            CertificatePin::certificate(&long).to_hex(),
            "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3"
        );
    }

    #[test]
    fn pins_parse_roundtrip_and_verify_certificate_and_spki() {
        let cert = b"leaf-certificate-der";
        let spki = b"subject-public-key-info-der";
        let cert_pin = CertificatePin::certificate(cert);
        let spki_pin = CertificatePin::spki(spki);
        assert_eq!(
            CertificatePin::from_base64(PinKind::Certificate, &cert_pin.to_base64()).unwrap(),
            cert_pin
        );
        assert_eq!(
            CertificatePin::parse(&cert_pin.to_text()).unwrap(),
            cert_pin
        );
        assert_eq!(
            CertificatePin::parse(&spki_pin.to_text()).unwrap(),
            spki_pin
        );
        assert!(CertificatePin::from_hex(PinKind::Certificate, "zz").is_err());
        assert!(CertificatePin::parse("not a pin!").is_err());

        let mut pins = CertificatePins::new();
        pins.add_pin("example.com", cert_pin).unwrap();
        assert!(pins.has_pins("EXAMPLE.COM."));
        assert!(pins
            .verify("example.com", cert, Some(spki))
            .is_ok());
        assert!(!pins.has_pins("other.test"));
        assert!(pins.verify("other.test", cert, None).is_ok());

        let mut wrong = CertificatePins::new();
        wrong.add_pin("example.com", spki_pin).unwrap();
        assert!(wrong.verify("example.com", b"other", None).is_err());
        assert!(wrong.verify("example.com", b"other", Some(spki)).is_ok());
        assert!(matches!(
            wrong.verify("example.com", b"other", Some(b"wrong")),
            Err(PinError::Mismatch { .. })
        ));
    }

    #[test]
    fn wildcard_pins_cover_subdomains_and_an_exact_host_wins() {
        let mut pins = CertificatePins::new();
        let wildcard = CertificatePin::certificate(b"wild");
        pins.add_pin("*.example.com", wildcard).unwrap();
        assert!(pins.verify("api.example.com", b"wild", None).is_ok());
        assert!(!pins.has_pins("example.com"));
        assert!(pins.has_pins("deep.api.example.com"));
        assert!(!pins.has_pins("example.org"));

        let exact = CertificatePin::certificate(b"exact");
        pins.add_pin("api.example.com", exact).unwrap();
        assert!(pins.verify("api.example.com", b"exact", None).is_ok());
        assert!(pins.verify("api.example.com", b"wild", None).is_err());
        assert!(pins.verify("other.example.com", b"wild", None).is_ok());

        assert!(pins.add_pin("bad*host", exact).is_err());
        assert!(pins.add_pin("*", exact).is_err());
        assert!(pins.clear_host("api.example.com"));
        assert!(!pins.clear_host("api.example.com"));
    }

    #[test]
    fn pin_file_loads_comments_hex_base64_and_reports_bad_lines() {
        let cert_pin = CertificatePin::certificate(b"cert");
        let spki_pin = CertificatePin::spki(b"spki");
        let text = format!(
            "# house pins\nexample.com {}\n*.example.com spki-sha256/{}\napi.test sha256:{}\n",
            cert_pin.to_text(),
            spki_pin.to_base64(),
            cert_pin.to_hex()
        );
        let mut pins = CertificatePins::new();
        assert_eq!(pins.load_from_text(&text).unwrap(), 3);
        assert_eq!(pins.host_count(), 3);
        assert_eq!(pins.pin_count(), 3);
        assert!(pins.verify("example.com", b"cert", None).is_ok());
        assert!(pins.verify("api.test", b"cert", None).is_ok());
        assert!(pins.verify("x.example.com", b"cert", Some(b"spki")).is_ok());
        assert!(!pins.to_text().is_empty());

        let mut bad = CertificatePins::new();
        assert!(matches!(
            bad.load_from_text("example.com onlyonecolumn"),
            Err(PinError::InvalidLine { line: 1, .. })
        ));
        assert!(matches!(
            bad.load_from_text("example.com sha256/abc extra"),
            Err(PinError::InvalidLine { line: 1, .. })
        ));
        assert!(matches!(
            bad.load_from_text("example.com not-a-digest!"),
            Err(PinError::InvalidLine { line: 1, .. })
        ));
    }
}
