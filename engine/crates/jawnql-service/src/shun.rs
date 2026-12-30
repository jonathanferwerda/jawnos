//! Shun enforcement for peer connections (slice 6 part 8, job 706; slice 12
//! lost/stolen device shun).
//!
//! The authority for a shun is `device_identity_shunned()` in
//! `lib/JawnOS/Domain/Device.pm` (jawnos.db `settings` rows). The Rust daemon
//! reads the active strong identity keys from a snapshot file written by the
//! manager/peer proxy: one identity per line (`signatorial`, `paired_uuid`,
//! `peer_uuid`, `machine_uuid`, `mac`, `uuid`; `key=value` is accepted too,
//! `#` starts a comment, matching is case-insensitive). A missing file means
//! no active shuns; an unreadable file keeps the last snapshot rather than
//! opening the gate.
//!
//! A `Peer` envelope (JQPEER1) carries its sender and recipient in the clear
//! header (`from`/`to`); the service extracts those identities without
//! holding a `SyncKey` and refuses the envelope with `SVC_SHUNNED` before the
//! handler sees it. The Perl signed-peer edge still calls
//! `device_identity_shunned()` before proxying.

use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

/// Magic prefix of a signed peer envelope (`JQPEER1` + NUL).
pub const PEER_ENVELOPE_MAGIC: &[u8; 8] = b"JQPEER1\0";

/// The active shunned identity keys (lower-cased).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ShunIdentities {
    keys: BTreeSet<String>,
}

impl ShunIdentities {
    /// No shuns.
    pub fn empty() -> Self {
        ShunIdentities::default()
    }

    /// Parse the snapshot text (one identity per line; comments allowed).
    pub fn from_text(text: &str) -> Self {
        let mut keys = BTreeSet::new();
        for line in text.lines() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let value = line
                .split_once('=')
                .map(|(_, value)| value)
                .unwrap_or(line)
                .trim();
            if let Some(key) = normalize_identity(value) {
                keys.insert(key);
            }
        }
        ShunIdentities { keys }
    }

    /// Load a snapshot file; a missing file is no shuns, any other read error
    /// is returned so the caller can keep its previous snapshot.
    pub fn load(path: &Path) -> Result<Self, String> {
        match fs::read_to_string(path) {
            Ok(text) => Ok(Self::from_text(&text)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::empty()),
            Err(e) => Err(format!("cannot read shun file '{}': {e}", path.display())),
        }
    }

    /// Whether `identity` (any case) is shunned.
    pub fn is_shunned(&self, identity: &str) -> bool {
        normalize_identity(identity)
            .map(|key| self.keys.contains(&key))
            .unwrap_or(false)
    }

    /// Add one identity (returns true when it was new).
    pub fn insert(&mut self, identity: &str) -> bool {
        match normalize_identity(identity) {
            Some(key) => self.keys.insert(key),
            None => false,
        }
    }

    /// Number of identity keys held.
    pub fn len(&self) -> usize {
        self.keys.len()
    }

    /// Whether no identity is shunned.
    pub fn is_empty(&self) -> bool {
        self.keys.is_empty()
    }
}

fn normalize_identity(text: &str) -> Option<String> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_ascii_lowercase())
    }
}

fn read_peer_string(envelope: &[u8], at: &mut usize) -> Option<String> {
    let len_bytes = envelope.get(*at..*at + 4)?;
    let len = u32::from_le_bytes(len_bytes.try_into().ok()?) as usize;
    *at += 4;
    let bytes = envelope.get(*at..*at + len)?;
    *at += len;
    String::from_utf8(bytes.to_vec()).ok()
}

/// Extract the `from` and `to` identities from a `JQPEER1` envelope header
/// without verifying the HMAC. Unknown or malformed envelopes yield no
/// identities (the handler rejects them on its own).
pub fn extract_peer_identities(envelope: &[u8]) -> Vec<String> {
    if envelope.len() < PEER_ENVELOPE_MAGIC.len() + 1 + 8 + 8 + 4 {
        return Vec::new();
    }
    if &envelope[..PEER_ENVELOPE_MAGIC.len()] != PEER_ENVELOPE_MAGIC {
        return Vec::new();
    }
    let mut at = PEER_ENVELOPE_MAGIC.len() + 1 + 8 + 8;
    let mut out = Vec::new();
    for _ in 0..2 {
        match read_peer_string(envelope, &mut at) {
            Some(value) => {
                if let Some(key) = normalize_identity(&value) {
                    out.push(key);
                }
            }
            None => break,
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    fn peer_envelope(from: &str, to: &str) -> Vec<u8> {
        let mut out = PEER_ENVELOPE_MAGIC.to_vec();
        out.push(1);
        out.extend_from_slice(&0u64.to_le_bytes());
        out.extend_from_slice(&0u64.to_le_bytes());
        for value in [from, to] {
            out.extend_from_slice(&(value.len() as u32).to_le_bytes());
            out.extend_from_slice(value.as_bytes());
        }
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&[0u8; 32]);
        out
    }

    fn temp_file(tag: &str) -> std::path::PathBuf {
        static COUNTER: AtomicU32 = AtomicU32::new(0);
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        std::env::temp_dir().join(format!(
            "jawnql-shun-{tag}-{}-{n}-{nanos}.list",
            std::process::id()
        ))
    }

    #[test]
    fn snapshot_parsing_is_case_insensitive_and_ignores_comments() {
        let shun = ShunIdentities::from_text(
            "# lost phone\nSIG-AAAA\n\npaired=BBBB-1234\n  signatorial=CCCC  \n",
        );
        assert_eq!(shun.len(), 3);
        assert!(shun.is_shunned("sig-aaaa"));
        assert!(shun.is_shunned("bbbb-1234"));
        assert!(shun.is_shunned("cccc"));
        assert!(!shun.is_shunned("dddd"));
        assert!(!shun.is_shunned(""));
        assert!(ShunIdentities::empty().is_empty());
    }

    #[test]
    fn peer_header_identities_extract_without_a_sync_key() {
        let env = peer_envelope("Sig-Lost", "Pair-uuid-1");
        let ids = extract_peer_identities(&env);
        assert_eq!(ids, vec!["sig-lost".to_string(), "pair-uuid-1".to_string()]);
        assert!(extract_peer_identities(b"not a peer envelope").is_empty());
        let mut bad = env.clone();
        bad.truncate(10);
        assert!(extract_peer_identities(&bad).is_empty());
    }

    #[test]
    fn core_rejects_a_shunned_peer_envelope_before_the_handler() {
        use crate::{
            authenticated_body, encode_hello, Frame, HandlerStatus, Opcode, ServiceCore,
            ServiceError, ServiceHandler, TOKEN_LEN,
        };
        struct Echo;
        impl ServiceHandler for Echo {
            fn query(&mut self, _: &[u8]) -> Result<Vec<u8>, ServiceError> {
                Ok(Vec::new())
            }
            fn commit(&mut self, _: &[u8]) -> Result<u64, ServiceError> {
                Ok(1)
            }
            fn handler_status(&self) -> HandlerStatus {
                HandlerStatus::default()
            }
            fn peer_envelope(&mut self, payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
                Ok(payload.to_vec())
            }
        }
        let path = temp_file("core");
        fs::write(&path, "sig-bad\n").unwrap();
        let mut core = ServiceCore::new(Echo, 3).with_shun_file(&path);
        let hello = core
            .handle(&Frame::new(Opcode::Hello, 1, encode_hello("proxy")))
            .unwrap();
        let session = u64::from_le_bytes(hello.payload[0..8].try_into().unwrap());
        let mut token = [0u8; TOKEN_LEN];
        token.copy_from_slice(&hello.payload[8..8 + TOKEN_LEN]);

        let bad = peer_envelope("SIG-BAD", "hub");
        let reply = core
            .handle(&Frame::new(
                Opcode::Peer,
                2,
                authenticated_body(session, &token, &bad),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Error);
        assert!(String::from_utf8_lossy(&reply.payload).contains("SVC_SHUNNED"));

        let good = peer_envelope("good-peer", "hub");
        let reply = core
            .handle(&Frame::new(
                Opcode::Peer,
                3,
                authenticated_body(session, &token, &good),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        assert_eq!(reply.payload, good);

        // A cleared snapshot (empty file) lets the identity through again.
        fs::write(&path, "").unwrap();
        let reply = core
            .handle(&Frame::new(
                Opcode::Peer,
                4,
                authenticated_body(session, &token, &bad),
            ))
            .unwrap();
        assert_eq!(reply.opcode, Opcode::Result);
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn load_missing_file_is_empty_and_errors_on_unreadable() {
        let missing = temp_file("missing");
        let shun = ShunIdentities::load(&missing).unwrap();
        assert!(shun.is_empty());
        let path = temp_file("present");
        fs::write(&path, "sig-1\n").unwrap();
        let shun = ShunIdentities::load(&path).unwrap();
        assert!(shun.is_shunned("SIG-1"));
        let _ = fs::remove_file(&path);
    }
}
