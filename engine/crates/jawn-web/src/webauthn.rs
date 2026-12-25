//! WebAuthn credential core for `jawn-web` (A5).
//!
//! The host seam enforces the security rules before a page can register or
//! assert a public-key credential: the page must be in a secure context
//! (`https`, or `http` on loopback), the relying-party id must be the origin's
//! host or a parent domain of it (never a single-label public suffix), and the
//! challenge must be a non-empty base64url string. Credentials are stored per
//! origin with a signature counter that increments on every assertion.
//! `JAWNOS_WEBAUTHN_SHIM_JS` installs a synchronous `jawnosWebAuthn` helper and
//! `NAVIGATOR_CREDENTIALS_SHIM_JS` adds the promise-based
//! `navigator.credentials.create/get` surface and `PublicKeyCredential` shape
//! over it; authenticator/attestation crypto remains behind the seam.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::runtime::{JsError, JsRuntime, JsValue};
use crate::storage::{origin_of, parse_origin, Origin};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WebAuthnError {
    InsecureContext(String),
    InvalidOrigin(String),
    InvalidRelyingParty { rp_id: String, origin: String },
    InvalidChallenge(String),
    InvalidUserHandle,
    CredentialNotFound(String),
    InvalidAttestation(String),
    UnsupportedAttestation(String),
    InvalidSignature,
    CounterRollback { stored: u32, presented: u32 },
}

impl fmt::Display for WebAuthnError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            WebAuthnError::InsecureContext(url) => {
                write!(f, "WebAuthn needs a secure context: {url}")
            }
            WebAuthnError::InvalidOrigin(url) => write!(f, "invalid WebAuthn origin: {url}"),
            WebAuthnError::InvalidRelyingParty { rp_id, origin } => {
                write!(f, "relying party {rp_id:?} does not match origin {origin}")
            }
            WebAuthnError::InvalidChallenge(challenge) => {
                write!(f, "invalid WebAuthn challenge: {challenge:?}")
            }
            WebAuthnError::InvalidUserHandle => {
                f.write_str("WebAuthn user handle must be non-empty and printable")
            }
            WebAuthnError::CredentialNotFound(id) => {
                write!(f, "WebAuthn credential not found: {id}")
            }
            WebAuthnError::InvalidAttestation(message) => {
                write!(f, "invalid WebAuthn attestation: {message}")
            }
            WebAuthnError::UnsupportedAttestation(message) => {
                write!(f, "unsupported WebAuthn attestation: {message}")
            }
            WebAuthnError::InvalidSignature => {
                f.write_str("WebAuthn attestation signature is invalid")
            }
            WebAuthnError::CounterRollback { stored, presented } => write!(
                f,
                "WebAuthn signature counter rolled back from {stored} to {presented}"
            ),
        }
    }
}

impl std::error::Error for WebAuthnError {}

/// One registered public-key credential.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Credential {
    pub id: String,
    pub origin: String,
    pub rp_id: String,
    pub user_handle: String,
    pub sign_count: u32,
}

/// The result of an authentication assertion.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Assertion {
    pub credential_id: String,
    pub rp_id: String,
    pub sign_count: u32,
}

#[derive(Debug)]
struct WebAuthnState {
    next_id: u64,
    credentials: BTreeMap<String, BTreeMap<String, Credential>>,
}

impl Default for WebAuthnState {
    fn default() -> WebAuthnState {
        WebAuthnState {
            next_id: 1,
            credentials: BTreeMap::new(),
        }
    }
}

/// Origin-scoped WebAuthn credentials; clones share the same state.
#[derive(Clone, Debug, Default)]
pub struct WebAuthn {
    inner: Arc<Mutex<WebAuthnState>>,
}

impl WebAuthn {
    pub fn new() -> WebAuthn {
        WebAuthn::default()
    }

    fn lock(&self) -> MutexGuard<'_, WebAuthnState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Register a credential for `page_url` under `rp_id`.
    pub fn register(
        &self,
        page_url: &str,
        rp_id: &str,
        challenge: &str,
        user_handle: &str,
    ) -> Result<Credential, WebAuthnError> {
        let origin = parse_origin(page_url)
            .ok_or_else(|| WebAuthnError::InvalidOrigin(page_url.to_string()))?;
        if !is_secure_context(&origin) {
            return Err(WebAuthnError::InsecureContext(page_url.to_string()));
        }
        if !rp_id_matches(&origin.host, rp_id) {
            return Err(WebAuthnError::InvalidRelyingParty {
                rp_id: rp_id.to_string(),
                origin: origin.as_string(),
            });
        }
        validate_challenge(challenge)?;
        if user_handle.trim().is_empty()
            || user_handle.len() > 256
            || user_handle.chars().any(|ch| ch.is_control())
        {
            return Err(WebAuthnError::InvalidUserHandle);
        }
        let origin_string = origin.as_string();
        let mut state = self.lock();
        let id = format!("cred_{:012x}", state.next_id);
        state.next_id += 1;
        let credential = Credential {
            id: id.clone(),
            origin: origin_string.clone(),
            rp_id: rp_id.to_ascii_lowercase(),
            user_handle: user_handle.to_string(),
            sign_count: 0,
        };
        state
            .credentials
            .entry(origin_string)
            .or_default()
            .insert(id, credential.clone());
        Ok(credential)
    }

    /// Produce an assertion for a stored credential, incrementing its counter.
    pub fn authenticate(
        &self,
        page_url: &str,
        credential_id: &str,
        challenge: &str,
    ) -> Result<Assertion, WebAuthnError> {
        let origin = parse_origin(page_url)
            .ok_or_else(|| WebAuthnError::InvalidOrigin(page_url.to_string()))?;
        if !is_secure_context(&origin) {
            return Err(WebAuthnError::InsecureContext(page_url.to_string()));
        }
        validate_challenge(challenge)?;
        let origin_string = origin.as_string();
        let mut state = self.lock();
        let credential = state
            .credentials
            .get_mut(&origin_string)
            .and_then(|credentials| credentials.get_mut(credential_id))
            .ok_or_else(|| WebAuthnError::CredentialNotFound(credential_id.to_string()))?;
        credential.sign_count = credential.sign_count.saturating_add(1);
        Ok(Assertion {
            credential_id: credential.id.clone(),
            rp_id: credential.rp_id.clone(),
            sign_count: credential.sign_count,
        })
    }

    /// Authenticate with the authenticator's presented signature counter,
    /// rejecting a rollback below the stored counter.
    pub fn authenticate_with_counter(
        &self,
        page_url: &str,
        credential_id: &str,
        challenge: &str,
        presented: u32,
    ) -> Result<Assertion, WebAuthnError> {
        let origin = parse_origin(page_url)
            .ok_or_else(|| WebAuthnError::InvalidOrigin(page_url.to_string()))?;
        if !is_secure_context(&origin) {
            return Err(WebAuthnError::InsecureContext(page_url.to_string()));
        }
        validate_challenge(challenge)?;
        let origin_string = origin.as_string();
        let mut state = self.lock();
        let credential = state
            .credentials
            .get_mut(&origin_string)
            .and_then(|credentials| credentials.get_mut(credential_id))
            .ok_or_else(|| WebAuthnError::CredentialNotFound(credential_id.to_string()))?;
        if presented != 0 || credential.sign_count != 0 {
            if presented <= credential.sign_count {
                return Err(WebAuthnError::CounterRollback {
                    stored: credential.sign_count,
                    presented,
                });
            }
            credential.sign_count = presented;
        }
        Ok(Assertion {
            credential_id: credential.id.clone(),
            rp_id: credential.rp_id.clone(),
            sign_count: credential.sign_count,
        })
    }

    pub fn credentials(&self, origin: &str) -> Vec<Credential> {
        self.lock()
            .credentials
            .get(origin)
            .map_or_else(Vec::new, |credentials| {
                credentials.values().cloned().collect()
            })
    }

    pub fn remove(&self, origin: &str, credential_id: &str) -> bool {
        let mut state = self.lock();
        let Some(credentials) = state.credentials.get_mut(origin) else {
            return false;
        };
        let removed = credentials.remove(credential_id).is_some();
        if credentials.is_empty() {
            state.credentials.remove(origin);
        }
        removed
    }

    /// Register the `__jawn_webauthn_*` host functions for `origin`/`page_url`
    /// and evaluate `JAWNOS_WEBAUTHN_SHIM_JS`.
    pub fn install_host_functions(
        &self,
        origin: &str,
        page_url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let page = page_url.to_string();
        let webauthn = self.clone();
        runtime.define_host_function(
            "__jawn_webauthn_register",
            crate::hardening::guard_host(Box::new(move |args| {
                let rp_id = string_arg(args.first(), "WebAuthn relying party")?;
                let challenge = string_arg(args.get(1), "WebAuthn challenge")?;
                let user_handle = string_arg(args.get(2), "WebAuthn user handle")?;
                let credential = webauthn
                    .register(&page, &rp_id, &challenge, &user_handle)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(credential.id))
            })),
        )?;
        let webauthn = self.clone();
        let scope_origin = origin.to_string();
        let page = page_url.to_string();
        runtime.define_host_function(
            "__jawn_webauthn_authenticate",
            crate::hardening::guard_host(Box::new(move |args| {
                let credential_id = string_arg(args.first(), "WebAuthn credential id")?;
                let challenge = string_arg(args.get(1), "WebAuthn challenge")?;
                let assertion = webauthn
                    .authenticate(&page, &credential_id, &challenge)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let _ = &scope_origin;
                Ok(JsValue::Number(assertion.sign_count as f64))
            })),
        )?;
        let webauthn = self.clone();
        let scope_origin = origin.to_string();
        runtime.define_host_function(
            "__jawn_webauthn_list",
            crate::hardening::guard_host(Box::new(move |_args| {
                let items: Vec<String> = webauthn
                    .credentials(&scope_origin)
                    .iter()
                    .map(|credential| json_quote(&credential.id))
                    .collect();
                Ok(JsValue::String(format!("[{}]", items.join(","))))
            })),
        )?;
        let webauthn = self.clone();
        let scope_origin = origin.to_string();
        runtime.define_host_function(
            "__jawn_webauthn_remove",
            crate::hardening::guard_host(Box::new(move |args| {
                let credential_id = string_arg(args.first(), "WebAuthn credential id")?;
                Ok(JsValue::Bool(
                    webauthn.remove(&scope_origin, &credential_id),
                ))
            })),
        )?;
        let shim = format!(
            "{}\n{}",
            JAWNOS_WEBAUTHN_SHIM_JS, NAVIGATOR_CREDENTIALS_SHIM_JS
        );
        runtime.eval(&shim)?;
        runtime.drain_jobs()?;
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Attestation object decoding and packed self-attestation (A5)
// ---------------------------------------------------------------------------

const MAX_ATTESTATION_BYTES: usize = 64 * 1024;

/// Parsed authenticator data from a WebAuthn attestation object.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AuthenticatorData {
    pub rp_id_hash: [u8; 32],
    pub flags: u8,
    pub sign_count: u32,
    pub aaguid: Option<[u8; 16]>,
    pub credential_id: Option<Vec<u8>>,
    pub credential_public_key: Option<Vec<u8>>,
    pub extensions: Vec<u8>,
}

impl AuthenticatorData {
    pub fn user_present(&self) -> bool {
        self.flags & 0x01 != 0
    }

    pub fn user_verified(&self) -> bool {
        self.flags & 0x04 != 0
    }

    pub fn has_attested_credential(&self) -> bool {
        self.flags & 0x40 != 0
    }

    pub fn has_extensions(&self) -> bool {
        self.flags & 0x80 != 0
    }
}

/// One parsed WebAuthn attestation object (`fmt`, `attStmt`, `authData`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AttestationObject {
    pub format: String,
    pub authenticator_data: AuthenticatorData,
    pub raw_auth_data: Vec<u8>,
    pub algorithm: Option<i64>,
    pub signature: Option<Vec<u8>>,
    pub certificates: Vec<Vec<u8>>,
    pub cert_info: Option<Vec<u8>>,
    pub pub_area: Option<Vec<u8>>,
    pub version: Option<String>,
}

impl AttestationObject {
    /// Verify a `none` attestation object: it carries no attestation statement.
    pub fn verify_none(&self) -> Result<(), WebAuthnError> {
        if self.format == "none" {
            Ok(())
        } else {
            Err(WebAuthnError::UnsupportedAttestation(format!(
                "{} is not a none attestation",
                self.format
            )))
        }
    }

    /// Verify a `packed` self-attestation (no `x5c` certificate chain): the
    /// authenticator data's rpIdHash matches, the attested credential key is a
    /// P-256 COSE key, and the ES256 signature covers `authData || clientDataHash`.
    pub fn verify_packed_self(
        &self,
        client_data_hash: &[u8],
        expected_rp_id_hash: &[u8; 32],
    ) -> Result<(), WebAuthnError> {
        if self.format != "packed" {
            return Err(WebAuthnError::UnsupportedAttestation(format!(
                "{} is not a packed attestation",
                self.format
            )));
        }
        if !self.certificates.is_empty() {
            return Err(WebAuthnError::UnsupportedAttestation(
                "packed x5c certificate chains are verified by the host pin store".to_string(),
            ));
        }
        if self.algorithm != Some(-7) {
            return Err(WebAuthnError::UnsupportedAttestation(format!(
                "packed algorithm {:?} is not ES256 (-7)",
                self.algorithm
            )));
        }
        if &self.authenticator_data.rp_id_hash != expected_rp_id_hash {
            return Err(WebAuthnError::InvalidAttestation(
                "authenticator rpIdHash does not match the relying party".to_string(),
            ));
        }
        let key = self
            .authenticator_data
            .credential_public_key
            .as_deref()
            .ok_or_else(|| {
                WebAuthnError::InvalidAttestation(
                    "attestation carries no attested credential key".to_string(),
                )
            })?;
        let (x, y) = parse_cose_ec2_key(key).ok_or_else(|| {
            WebAuthnError::InvalidAttestation(
                "attested credential key is not a P-256 EC2 COSE key".to_string(),
            )
        })?;
        let signature = self.signature.as_deref().ok_or_else(|| {
            WebAuthnError::InvalidAttestation("packed attestation has no signature".to_string())
        })?;
        let (r, s) = parse_der_signature(signature).ok_or_else(|| {
            WebAuthnError::InvalidAttestation(
                "packed attestation signature is not a DER ECDSA pair".to_string(),
            )
        })?;
        let mut message = self.raw_auth_data.clone();
        message.extend_from_slice(client_data_hash);
        if verify_es256(&x, &y, &message, &r, &s) {
            Ok(())
        } else {
            Err(WebAuthnError::InvalidSignature)
        }
    }

    fn require_rp_hash(&self, expected_rp_id_hash: &[u8; 32]) -> Result<(), WebAuthnError> {
        if &self.authenticator_data.rp_id_hash == expected_rp_id_hash {
            Ok(())
        } else {
            Err(WebAuthnError::InvalidAttestation(
                "authenticator rpIdHash does not match the relying party".to_string(),
            ))
        }
    }

    fn leaf_key(&self) -> Result<(U256, U256), WebAuthnError> {
        let leaf = self.certificates.first().ok_or_else(|| {
            WebAuthnError::InvalidAttestation(
                "attestation carries no x5c certificate".to_string(),
            )
        })?;
        der_ec_public_key(leaf).ok_or_else(|| {
            WebAuthnError::InvalidAttestation(
                "attestation certificate is not a P-256 certificate".to_string(),
            )
        })
    }

    fn signature_pair(&self) -> Result<(U256, U256), WebAuthnError> {
        let signature = self.signature.as_deref().ok_or_else(|| {
            WebAuthnError::InvalidAttestation("attestation has no signature".to_string())
        })?;
        parse_der_signature(signature).ok_or_else(|| {
            WebAuthnError::InvalidAttestation(
                "attestation signature is not a DER ECDSA pair".to_string(),
            )
        })
    }

    fn verify_message(
        &self,
        key: (U256, U256),
        message: &[u8],
    ) -> Result<(), WebAuthnError> {
        let (r, s) = self.signature_pair()?;
        if verify_es256(&key.0, &key.1, message, &r, &s) {
            Ok(())
        } else {
            Err(WebAuthnError::InvalidSignature)
        }
    }

    fn require_es256(&self, format: &str) -> Result<(), WebAuthnError> {
        if self.algorithm != Some(-7) {
            return Err(WebAuthnError::UnsupportedAttestation(format!(
                "{format} algorithm {:?} is not ES256 (-7)",
                self.algorithm
            )));
        }
        Ok(())
    }

    /// Verify a `packed` attestation with an `x5c` leaf certificate.
    pub fn verify_packed_x5c(
        &self,
        client_data_hash: &[u8],
        expected_rp_id_hash: &[u8; 32],
    ) -> Result<(), WebAuthnError> {
        if self.format != "packed" {
            return Err(WebAuthnError::UnsupportedAttestation(format!(
                "{} is not a packed attestation",
                self.format
            )));
        }
        self.require_es256("packed")?;
        self.require_rp_hash(expected_rp_id_hash)?;
        if self.certificates.is_empty() {
            return Err(WebAuthnError::InvalidAttestation(
                "packed x5c attestation has no certificate".to_string(),
            ));
        }
        let key = self.leaf_key()?;
        let mut message = self.raw_auth_data.clone();
        message.extend_from_slice(client_data_hash);
        self.verify_message(key, &message)
    }

    /// Verify an `android-key` attestation over `authData || clientDataHash`.
    pub fn verify_android_key(
        &self,
        client_data_hash: &[u8],
        expected_rp_id_hash: &[u8; 32],
    ) -> Result<(), WebAuthnError> {
        if self.format != "android-key" {
            return Err(WebAuthnError::UnsupportedAttestation(format!(
                "{} is not an android-key attestation",
                self.format
            )));
        }
        self.require_es256("android-key")?;
        self.require_rp_hash(expected_rp_id_hash)?;
        if self.certificates.is_empty() {
            return Err(WebAuthnError::InvalidAttestation(
                "android-key attestation has no certificate".to_string(),
            ));
        }
        let key = self.leaf_key()?;
        let mut message = self.raw_auth_data.clone();
        message.extend_from_slice(client_data_hash);
        self.verify_message(key, &message)
    }

    /// Verify a `fido-u2f` attestation signature over
    /// `0x00 || rpIdHash || clientDataHash || credentialId || publicKeyU2F`.
    pub fn verify_fido_u2f(
        &self,
        client_data_hash: &[u8],
        expected_rp_id_hash: &[u8; 32],
    ) -> Result<(), WebAuthnError> {
        if self.format != "fido-u2f" {
            return Err(WebAuthnError::UnsupportedAttestation(format!(
                "{} is not a fido-u2f attestation",
                self.format
            )));
        }
        self.require_es256("fido-u2f")?;
        self.require_rp_hash(expected_rp_id_hash)?;
        let key = self.leaf_key()?;
        let credential_key = self
            .authenticator_data
            .credential_public_key
            .as_deref()
            .ok_or_else(|| {
                WebAuthnError::InvalidAttestation(
                    "fido-u2f carries no attested credential key".to_string(),
                )
            })?;
        let (x, y) = parse_cose_ec2_key(credential_key).ok_or_else(|| {
            WebAuthnError::InvalidAttestation(
                "attested credential key is not a P-256 EC2 COSE key".to_string(),
            )
        })?;
        let credential_id = self
            .authenticator_data
            .credential_id
            .as_deref()
            .ok_or_else(|| {
                WebAuthnError::InvalidAttestation(
                    "fido-u2f carries no credential id".to_string(),
                )
            })?;
        let mut message = Vec::new();
        message.push(0x00);
        message.extend_from_slice(expected_rp_id_hash);
        message.extend_from_slice(client_data_hash);
        message.extend_from_slice(credential_id);
        message.push(0x04);
        message.extend_from_slice(&u256_to_be(x));
        message.extend_from_slice(&u256_to_be(y));
        self.verify_message(key, &message)
    }

    /// Verify a `tpm` attestation: `certInfo` is signed by the leaf
    /// certificate key and `pubArea` is present.
    pub fn verify_tpm(
        &self,
        _client_data_hash: &[u8],
        expected_rp_id_hash: &[u8; 32],
    ) -> Result<(), WebAuthnError> {
        if self.format != "tpm" {
            return Err(WebAuthnError::UnsupportedAttestation(format!(
                "{} is not a tpm attestation",
                self.format
            )));
        }
        self.require_es256("tpm")?;
        self.require_rp_hash(expected_rp_id_hash)?;
        let cert_info = self.cert_info.as_deref().ok_or_else(|| {
            WebAuthnError::InvalidAttestation("tpm attStmt has no certInfo".to_string())
        })?;
        if self.pub_area.is_none() {
            return Err(WebAuthnError::InvalidAttestation(
                "tpm attStmt has no pubArea".to_string(),
            ));
        }
        if cert_info.is_empty() {
            return Err(WebAuthnError::InvalidAttestation(
                "tpm certInfo is empty".to_string(),
            ));
        }
        let key = self.leaf_key()?;
        self.verify_message(key, cert_info)
    }

    /// Require the leaf x5c certificate to be listed in the host root store.
    pub fn verify_x5c_roots(
        &self,
        roots: &crate::trust::RootStore,
    ) -> Result<(), WebAuthnError> {
        let leaf = self.certificates.first().ok_or_else(|| {
            WebAuthnError::InvalidAttestation(
                "attestation carries no x5c certificate".to_string(),
            )
        })?;
        if roots.certificates().iter().any(|root| root == leaf) {
            Ok(())
        } else {
            Err(WebAuthnError::InvalidAttestation(
                "attestation leaf certificate is not in the trust root store".to_string(),
            ))
        }
    }

    /// Verify any supported x5c/fido-u2f format and require the leaf to be in
    /// `roots`.
    pub fn verify_with_roots(
        &self,
        client_data_hash: &[u8],
        expected_rp_id_hash: &[u8; 32],
        roots: &crate::trust::RootStore,
    ) -> Result<(), WebAuthnError> {
        self.verify_x5c_roots(roots)?;
        match self.format.as_str() {
            "packed" => self.verify_packed_x5c(client_data_hash, expected_rp_id_hash),
            "android-key" => self.verify_android_key(client_data_hash, expected_rp_id_hash),
            "fido-u2f" => self.verify_fido_u2f(client_data_hash, expected_rp_id_hash),
            "tpm" => self.verify_tpm(client_data_hash, expected_rp_id_hash),
            other => Err(WebAuthnError::UnsupportedAttestation(format!(
                "attestation format {other} has no x5c verifier"
            ))),
        }
    }
}

/// Verify a WebAuthn assertion signature (`authData || clientDataHash`) against
/// the credential's COSE P-256 public key.
pub fn verify_assertion_signature(
    authenticator_data: &[u8],
    client_data_hash: &[u8],
    signature: &[u8],
    credential_public_key: &[u8],
) -> Result<(), WebAuthnError> {
    let auth = parse_authenticator_data(authenticator_data)?;
    if !auth.has_attested_credential() && auth.credential_public_key.is_none() {
        // Assertion authenticator data has no attested credential block; the
        // caller passes the stored credential key separately.
    }
    let (x, y) = parse_cose_ec2_key(credential_public_key).ok_or_else(|| {
        WebAuthnError::InvalidAttestation(
            "credential key is not a P-256 EC2 COSE key".to_string(),
        )
    })?;
    let (r, s) = parse_der_signature(signature).ok_or_else(|| {
        WebAuthnError::InvalidAttestation(
            "assertion signature is not a DER ECDSA pair".to_string(),
        )
    })?;
    let mut message = authenticator_data.to_vec();
    message.extend_from_slice(client_data_hash);
    if verify_es256(&x, &y, &message, &r, &s) {
        Ok(())
    } else {
        Err(WebAuthnError::InvalidSignature)
    }
}

/// Parse a WebAuthn `attestationObject` (CBOR) with a bounded decoder.
pub fn parse_attestation_object(bytes: &[u8]) -> Result<AttestationObject, WebAuthnError> {
    if bytes.len() > MAX_ATTESTATION_BYTES {
        return Err(WebAuthnError::InvalidAttestation(
            "attestation object is too large".to_string(),
        ));
    }
    let mut decoder = CborDecoder::new(bytes);
    let root = decoder.decode().ok_or_else(|| {
        WebAuthnError::InvalidAttestation("attestation object is not CBOR".to_string())
    })?;
    if decoder.pos != bytes.len() {
        return Err(WebAuthnError::InvalidAttestation(
            "attestation object has trailing bytes".to_string(),
        ));
    }
    let map = match &root {
        Cbor::Map(entries) => entries,
        _ => {
            return Err(WebAuthnError::InvalidAttestation(
                "attestation object is not a CBOR map".to_string(),
            ))
        }
    };
    let format = cbor_text(map_get_text(map, "fmt"))
        .ok_or_else(|| {
            WebAuthnError::InvalidAttestation("attestation object has no fmt".to_string())
        })?
        .to_string();
    let statement = match map_get_text(map, "attStmt") {
        Some(Cbor::Map(entries)) => entries,
        _ => {
            return Err(WebAuthnError::InvalidAttestation(
                "attestation object has no attStmt".to_string(),
            ))
        }
    };
    let raw_auth_data = cbor_bytes(map_get_text(map, "authData"))
        .ok_or_else(|| {
            WebAuthnError::InvalidAttestation("attestation object has no authData".to_string())
        })?
        .to_vec();
    let authenticator_data = parse_authenticator_data(&raw_auth_data)?;
    let mut algorithm = None;
    let mut signature = None;
    let mut certificates = Vec::new();
    let mut cert_info = None;
    let mut pub_area = None;
    let mut version = None;
    match format.as_str() {
        "none" => {
            if !statement.is_empty() {
                return Err(WebAuthnError::InvalidAttestation(
                    "none attestation statement must be empty".to_string(),
                ));
            }
        }
        "packed" => {
            algorithm = Some(cbor_int(map_get_text(statement, "alg")).ok_or_else(|| {
                WebAuthnError::InvalidAttestation("packed attStmt has no alg".to_string())
            })?);
            signature = Some(
                cbor_bytes(map_get_text(statement, "sig"))
                    .ok_or_else(|| {
                        WebAuthnError::InvalidAttestation("packed attStmt has no sig".to_string())
                    })?
                    .to_vec(),
            );
            certificates = parse_x5c(statement, "packed")?;
        }
        "fido-u2f" => {
            algorithm = Some(-7);
            signature = Some(
                cbor_bytes(map_get_text(statement, "sig"))
                    .ok_or_else(|| {
                        WebAuthnError::InvalidAttestation(
                            "fido-u2f attStmt has no sig".to_string(),
                        )
                    })?
                    .to_vec(),
            );
            certificates = parse_x5c(statement, "fido-u2f")?;
            if certificates.len() != 1 {
                return Err(WebAuthnError::InvalidAttestation(
                    "fido-u2f needs exactly one x5c certificate".to_string(),
                ));
            }
        }
        "android-key" => {
            algorithm = Some(cbor_int(map_get_text(statement, "alg")).ok_or_else(|| {
                WebAuthnError::InvalidAttestation(
                    "android-key attStmt has no alg".to_string(),
                )
            })?);
            signature = Some(
                cbor_bytes(map_get_text(statement, "sig"))
                    .ok_or_else(|| {
                        WebAuthnError::InvalidAttestation(
                            "android-key attStmt has no sig".to_string(),
                        )
                    })?
                    .to_vec(),
            );
            certificates = parse_x5c(statement, "android-key")?;
            if certificates.is_empty() {
                return Err(WebAuthnError::InvalidAttestation(
                    "android-key attStmt has no x5c".to_string(),
                ));
            }
        }
        "tpm" => {
            algorithm = Some(cbor_int(map_get_text(statement, "alg")).ok_or_else(|| {
                WebAuthnError::InvalidAttestation("tpm attStmt has no alg".to_string())
            })?);
            signature = Some(
                cbor_bytes(map_get_text(statement, "sig"))
                    .ok_or_else(|| {
                        WebAuthnError::InvalidAttestation("tpm attStmt has no sig".to_string())
                    })?
                    .to_vec(),
            );
            certificates = parse_x5c(statement, "tpm")?;
            cert_info = cbor_bytes(map_get_text(statement, "certInfo")).map(|bytes| bytes.to_vec());
            pub_area = cbor_bytes(map_get_text(statement, "pubArea")).map(|bytes| bytes.to_vec());
            version = cbor_text(map_get_text(statement, "ver")).map(str::to_string);
        }
        other => {
            return Err(WebAuthnError::UnsupportedAttestation(format!(
                "attestation format {other} is not supported"
            )))
        }
    }
    Ok(AttestationObject {
        format,
        authenticator_data,
        raw_auth_data,
        algorithm,
        signature,
        certificates,
        cert_info,
        pub_area,
        version,
    })
}

fn parse_x5c(statement: &[(Cbor, Cbor)], format: &str) -> Result<Vec<Vec<u8>>, WebAuthnError> {
    let mut certificates = Vec::new();
    let Some(certs) = map_get_text(statement, "x5c") else {
        return Ok(certificates);
    };
    let Cbor::Array(items) = certs else {
        return Err(WebAuthnError::InvalidAttestation(format!(
            "{format} x5c is not an array"
        )));
    };
    for item in items {
        let der = cbor_bytes(Some(item)).ok_or_else(|| {
            WebAuthnError::InvalidAttestation(format!(
                "{format} x5c entry is not a byte string"
            ))
        })?;
        certificates.push(der.to_vec());
    }
    Ok(certificates)
}

/// Parse `authenticatorData` bytes (rpIdHash, flags, signCount, attested
/// credential data, extensions).
pub fn parse_authenticator_data(bytes: &[u8]) -> Result<AuthenticatorData, WebAuthnError> {
    if bytes.len() < 37 {
        return Err(WebAuthnError::InvalidAttestation(
            "authenticator data is shorter than 37 bytes".to_string(),
        ));
    }
    let mut rp_id_hash = [0u8; 32];
    rp_id_hash.copy_from_slice(&bytes[..32]);
    let flags = bytes[32];
    let sign_count = u32::from_be_bytes([bytes[33], bytes[34], bytes[35], bytes[36]]);
    let mut offset = 37usize;
    let mut aaguid = None;
    let mut credential_id = None;
    let mut credential_public_key = None;
    if flags & 0x40 != 0 {
        if bytes.len() < offset + 18 {
            return Err(WebAuthnError::InvalidAttestation(
                "attested credential data is truncated".to_string(),
            ));
        }
        let mut id = [0u8; 16];
        id.copy_from_slice(&bytes[offset..offset + 16]);
        aaguid = Some(id);
        offset += 16;
        let id_len = u16::from_be_bytes([bytes[offset], bytes[offset + 1]]) as usize;
        offset += 2;
        if bytes.len() < offset + id_len {
            return Err(WebAuthnError::InvalidAttestation(
                "credential id is truncated".to_string(),
            ));
        }
        credential_id = Some(bytes[offset..offset + id_len].to_vec());
        offset += id_len;
        let mut decoder = CborDecoder::new(&bytes[offset..]);
        decoder.decode().ok_or_else(|| {
            WebAuthnError::InvalidAttestation(
                "credential public key is not CBOR".to_string(),
            )
        })?;
        credential_public_key = Some(bytes[offset..offset + decoder.pos].to_vec());
        offset += decoder.pos;
    }
    let extensions = bytes[offset..].to_vec();
    if !extensions.is_empty() {
        let mut decoder = CborDecoder::new(&extensions);
        decoder.decode().ok_or_else(|| {
            WebAuthnError::InvalidAttestation("extensions are not CBOR".to_string())
        })?;
        if decoder.pos != extensions.len() {
            return Err(WebAuthnError::InvalidAttestation(
                "extensions have trailing bytes".to_string(),
            ));
        }
    }
    Ok(AuthenticatorData {
        rp_id_hash,
        flags,
        sign_count,
        aaguid,
        credential_id,
        credential_public_key,
        extensions,
    })
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Cbor {
    Unsigned(u64),
    Negative(i64),
    Bytes(Vec<u8>),
    Text(String),
    Array(Vec<Cbor>),
    Map(Vec<(Cbor, Cbor)>),
    Bool(bool),
    Null,
    Other,
}

struct CborDecoder<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> CborDecoder<'a> {
    fn new(bytes: &'a [u8]) -> CborDecoder<'a> {
        CborDecoder { bytes, pos: 0 }
    }

    fn decode(&mut self) -> Option<Cbor> {
        self.decode_depth(0)
    }

    fn decode_depth(&mut self, depth: usize) -> Option<Cbor> {
        if depth > 16 {
            return None;
        }
        let initial = *self.bytes.get(self.pos)?;
        self.pos += 1;
        let major = initial >> 5;
        let info = initial & 0x1f;
        match major {
            0 => Some(Cbor::Unsigned(self.argument(info)?)),
            1 => {
                let arg = self.argument(info)?;
                if arg > i64::MAX as u64 {
                    Some(Cbor::Other)
                } else {
                    Some(Cbor::Negative(-1 - arg as i64))
                }
            }
            2 => {
                let length = self.argument(info)? as usize;
                let data = self.take(length)?;
                Some(Cbor::Bytes(data.to_vec()))
            }
            3 => {
                let length = self.argument(info)? as usize;
                let data = self.take(length)?;
                String::from_utf8(data.to_vec()).ok().map(Cbor::Text)
            }
            4 => {
                let count = self.argument(info)? as usize;
                if count > 1024 {
                    return None;
                }
                let mut items = Vec::with_capacity(count.min(64));
                for _ in 0..count {
                    items.push(self.decode_depth(depth + 1)?);
                }
                Some(Cbor::Array(items))
            }
            5 => {
                let count = self.argument(info)? as usize;
                if count > 1024 {
                    return None;
                }
                let mut entries = Vec::with_capacity(count.min(64));
                for _ in 0..count {
                    let key = self.decode_depth(depth + 1)?;
                    let value = self.decode_depth(depth + 1)?;
                    entries.push((key, value));
                }
                Some(Cbor::Map(entries))
            }
            6 => {
                let _tag = self.argument(info)?;
                self.decode_depth(depth + 1)
            }
            7 => match info {
                20 => Some(Cbor::Bool(false)),
                21 => Some(Cbor::Bool(true)),
                22 => Some(Cbor::Null),
                _ => Some(Cbor::Other),
            },
            _ => None,
        }
    }

    fn argument(&mut self, info: u8) -> Option<u64> {
        match info {
            0..=23 => Some(info as u64),
            24 => Some(self.take(1)?[0] as u64),
            25 => {
                let bytes = self.take(2)?;
                Some(u16::from_be_bytes([bytes[0], bytes[1]]) as u64)
            }
            26 => {
                let bytes = self.take(4)?;
                Some(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as u64)
            }
            27 => {
                let bytes = self.take(8)?;
                Some(u64::from_be_bytes([
                    bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                ]))
            }
            _ => None,
        }
    }

    fn take(&mut self, length: usize) -> Option<&'a [u8]> {
        let end = self.pos.checked_add(length)?;
        if end > self.bytes.len() {
            return None;
        }
        let slice = &self.bytes[self.pos..end];
        self.pos = end;
        Some(slice)
    }
}

fn map_get_text<'a>(entries: &'a [(Cbor, Cbor)], key: &str) -> Option<&'a Cbor> {
    entries.iter().find_map(|(name, value)| match name {
        Cbor::Text(text) if text == key => Some(value),
        _ => None,
    })
}

fn map_get_int<'a>(entries: &'a [(Cbor, Cbor)], key: i64) -> Option<&'a Cbor> {
    entries.iter().find_map(|(name, value)| match name {
        Cbor::Unsigned(number) if key >= 0 && *number == key as u64 => Some(value),
        Cbor::Negative(number) if key < 0 && *number == key => Some(value),
        _ => None,
    })
}

fn cbor_text(value: Option<&Cbor>) -> Option<&str> {
    match value {
        Some(Cbor::Text(text)) => Some(text.as_str()),
        _ => None,
    }
}

fn cbor_bytes(value: Option<&Cbor>) -> Option<&[u8]> {
    match value {
        Some(Cbor::Bytes(bytes)) => Some(bytes.as_slice()),
        _ => None,
    }
}

fn cbor_int(value: Option<&Cbor>) -> Option<i64> {
    match value {
        Some(Cbor::Unsigned(value)) => i64::try_from(*value).ok(),
        Some(Cbor::Negative(value)) => Some(*value),
        _ => None,
    }
}

fn parse_cose_ec2_key(bytes: &[u8]) -> Option<(U256, U256)> {
    let mut decoder = CborDecoder::new(bytes);
    let root = decoder.decode()?;
    if decoder.pos != bytes.len() {
        return None;
    }
    let entries = match root {
        Cbor::Map(entries) => entries,
        _ => return None,
    };
    if cbor_int(map_get_int(&entries, 1)) != Some(2) {
        return None;
    }
    if cbor_int(map_get_int(&entries, 3)) != Some(-7) {
        return None;
    }
    if cbor_int(map_get_int(&entries, -1)) != Some(1) {
        return None;
    }
    let x = cbor_bytes(map_get_int(&entries, -2))?;
    let y = cbor_bytes(map_get_int(&entries, -3))?;
    if x.len() != 32 || y.len() != 32 {
        return None;
    }
    Some((u256_from_be(x), u256_from_be(y)))
}

fn parse_der_signature(der: &[u8]) -> Option<(U256, U256)> {
    if der.len() < 8 || der[0] != 0x30 {
        return None;
    }
    let (seq_len, mut pos) = der_length(der, 1)?;
    if pos + seq_len != der.len() {
        return None;
    }
    let (r_bytes, next) = der_integer(der, pos)?;
    pos = next;
    let (s_bytes, end) = der_integer(der, pos)?;
    if end != der.len() {
        return None;
    }
    let r = u256_from_der_int(r_bytes)?;
    let s = u256_from_der_int(s_bytes)?;
    Some((r, s))
}

fn der_length(der: &[u8], pos: usize) -> Option<(usize, usize)> {
    let first = *der.get(pos)?;
    if first < 0x80 {
        return Some((first as usize, pos + 1));
    }
    let count = (first & 0x7f) as usize;
    if count == 0 || count > 2 {
        return None;
    }
    let mut length = 0usize;
    for index in 0..count {
        let byte = *der.get(pos + 1 + index)?;
        length = (length << 8) | byte as usize;
    }
    Some((length, pos + 1 + count))
}

fn der_integer(der: &[u8], pos: usize) -> Option<(&[u8], usize)> {
    if *der.get(pos)? != 0x02 {
        return None;
    }
    let (len, start) = der_length(der, pos + 1)?;
    let end = start.checked_add(len)?;
    if end > der.len() || len == 0 {
        return None;
    }
    Some((&der[start..end], end))
}

fn u256_from_der_int(bytes: &[u8]) -> Option<U256> {
    if bytes.is_empty() || bytes[0] & 0x80 != 0 {
        return None;
    }
    let mut trimmed = bytes;
    while trimmed.len() > 1 && trimmed[0] == 0 {
        trimmed = &trimmed[1..];
    }
    if trimmed.len() > 32 {
        return None;
    }
    let mut padded = [0u8; 32];
    padded[32 - trimmed.len()..].copy_from_slice(trimmed);
    Some(u256_from_be(&padded))
}

// --- ES256 (ECDSA P-256 + SHA-256) verification -----------------------------

type U256 = [u64; 4];

const P: U256 = [
    0xFFFF_FFFF_FFFF_FFFF,
    0x0000_0000_FFFF_FFFF,
    0x0000_0000_0000_0000,
    0xFFFF_FFFF_0000_0001,
];
const N: U256 = [
    0xF3B9_CAC2_FC63_2551,
    0xBCE6_FAAD_A717_9E84,
    0xFFFF_FFFF_FFFF_FFFF,
    0xFFFF_FFFF_0000_0000,
];
const B_COEFF: U256 = [
    0x3BCE_3C3E_27D2_604B,
    0x651D_06B0_CC53_B0F6,
    0xB3EB_BD55_7698_86BC,
    0x5AC6_35D8_AA3A_93E7,
];
const GX: U256 = [
    0xF4A1_3945_D898_C296,
    0x7703_7D81_2DEB_33A0,
    0xF8BC_E6E5_63A4_40F2,
    0x6B17_D1F2_E12C_4247,
];
const GY: U256 = [
    0xCBB6_4068_37BF_51F5,
    0x2BCE_3357_6B31_5ECE,
    0x8EE7_EB4A_7C0F_9E16,
    0x4FE3_42E2_FE1A_7F9B,
];
const ONE: U256 = [1, 0, 0, 0];

fn u256_from_be(bytes: &[u8]) -> U256 {
    let mut padded = [0u8; 32];
    if bytes.len() >= 32 {
        padded.copy_from_slice(&bytes[bytes.len() - 32..]);
    } else {
        padded[32 - bytes.len()..].copy_from_slice(bytes);
    }
    [
        u64::from_be_bytes(padded[24..32].try_into().unwrap()),
        u64::from_be_bytes(padded[16..24].try_into().unwrap()),
        u64::from_be_bytes(padded[8..16].try_into().unwrap()),
        u64::from_be_bytes(padded[0..8].try_into().unwrap()),
    ]
}

fn u256_to_be(value: U256) -> [u8; 32] {
    let mut out = [0u8; 32];
    out[0..8].copy_from_slice(&value[3].to_be_bytes());
    out[8..16].copy_from_slice(&value[2].to_be_bytes());
    out[16..24].copy_from_slice(&value[1].to_be_bytes());
    out[24..32].copy_from_slice(&value[0].to_be_bytes());
    out
}

/// Extract a P-256 uncompressed public key from a DER certificate by finding
/// the prime256v1 OID and the following BIT STRING.
fn der_ec_public_key(cert: &[u8]) -> Option<(U256, U256)> {
    const OID: [u8; 10] = [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07];
    let pos = cert.windows(OID.len()).position(|window| window == OID)?;
    let mut index = pos + OID.len();
    while index < cert.len() && cert[index] != 0x03 {
        index += 1;
    }
    if cert.get(index) != Some(&0x03) {
        return None;
    }
    let (len, start) = der_length(cert, index + 1)?;
    let end = start.checked_add(len)?;
    if end > cert.len() || len < 2 {
        return None;
    }
    let content = &cert[start..end];
    let point = if content[0] == 0 { &content[1..] } else { content };
    if point.len() < 65 || point[0] != 0x04 {
        return None;
    }
    Some((
        u256_from_be(&point[1..33]),
        u256_from_be(&point[33..65]),
    ))
}

fn add_limbs(a: U256, b: U256) -> (U256, u64) {
    let mut out = [0u64; 4];
    let mut carry = 0u128;
    for index in 0..4 {
        let sum = a[index] as u128 + b[index] as u128 + carry;
        out[index] = sum as u64;
        carry = sum >> 64;
    }
    (out, carry as u64)
}

fn sub_limbs(a: U256, b: U256) -> (U256, u64) {
    let mut out = [0u64; 4];
    let mut borrow = 0u128;
    for index in 0..4 {
        let left = a[index] as u128;
        let right = b[index] as u128 + borrow;
        if left >= right {
            out[index] = (left - right) as u64;
            borrow = 0;
        } else {
            out[index] = ((1u128 << 64) + left - right) as u64;
            borrow = 1;
        }
    }
    (out, borrow as u64)
}

fn ge(a: U256, b: U256) -> bool {
    for index in (0..4).rev() {
        if a[index] != b[index] {
            return a[index] > b[index];
        }
    }
    true
}

fn is_zero(a: U256) -> bool {
    a == [0, 0, 0, 0]
}

fn p_add(a: U256, b: U256) -> U256 {
    let (sum, carry) = add_limbs(a, b);
    if carry != 0 || ge(sum, P) {
        sub_limbs(sum, P).0
    } else {
        sum
    }
}

fn p_sub(a: U256, b: U256) -> U256 {
    let (diff, borrow) = sub_limbs(a, b);
    if borrow != 0 {
        add_limbs(diff, P).0
    } else {
        diff
    }
}

fn n_add(a: U256, b: U256) -> U256 {
    let (sum, carry) = add_limbs(a, b);
    if carry != 0 || ge(sum, N) {
        sub_limbs(sum, N).0
    } else {
        sum
    }
}

fn compute_r2() -> U256 {
    let mut value = ONE;
    for _ in 0..512 {
        value = p_add(value, value);
    }
    value
}

fn r2() -> U256 {
    static CELL: std::sync::OnceLock<U256> = std::sync::OnceLock::new();
    *CELL.get_or_init(compute_r2)
}

fn mont_mul(a: U256, b: U256) -> U256 {
    let mut t = [0u64; 6];
    for index in 0..4 {
        let mut carry = 0u128;
        for j in 0..4 {
            let sum = a[index] as u128 * b[j] as u128 + t[j] as u128 + carry;
            t[j] = sum as u64;
            carry = sum >> 64;
        }
        let sum = t[4] as u128 + carry;
        t[4] = sum as u64;
        t[5] = t[5].wrapping_add((sum >> 64) as u64);
        let m = t[0];
        let mut carry = 0u128;
        for j in 0..4 {
            let sum = m as u128 * P[j] as u128 + t[j] as u128 + carry;
            t[j] = sum as u64;
            carry = sum >> 64;
        }
        let sum = t[4] as u128 + carry;
        t[4] = sum as u64;
        t[5] = t[5].wrapping_add((sum >> 64) as u64);
        t[0] = t[1];
        t[1] = t[2];
        t[2] = t[3];
        t[3] = t[4];
        t[4] = t[5];
        t[5] = 0;
    }
    let mut result = [t[0], t[1], t[2], t[3]];
    if t[4] != 0 || ge(result, P) {
        result = sub_limbs(result, P).0;
    }
    result
}

fn p_mul(a: U256, b: U256) -> U256 {
    mont_mul(mont_mul(a, r2()), b)
}

fn p_pow(base: U256, exponent: U256) -> U256 {
    let mut result = ONE;
    for index in (0..256).rev() {
        result = p_mul(result, result);
        if (exponent[index / 64] >> (index % 64)) & 1 == 1 {
            result = p_mul(result, base);
        }
    }
    result
}

fn p_inv(a: U256) -> U256 {
    let p_minus_2 = [
        0xFFFF_FFFF_FFFF_FFFD,
        0x0000_0000_FFFF_FFFF,
        0x0000_0000_0000_0000,
        0xFFFF_FFFF_0000_0001,
    ];
    p_pow(a, p_minus_2)
}

fn n_reduce(a: U256) -> U256 {
    if ge(a, N) {
        sub_limbs(a, N).0
    } else {
        a
    }
}

fn n_mul(a: U256, b: U256) -> U256 {
    let mut result = [0u64; 4];
    let mut addend = n_reduce(a);
    for index in 0..256 {
        if (b[index / 64] >> (index % 64)) & 1 == 1 {
            result = n_add(result, addend);
        }
        addend = n_add(addend, addend);
    }
    result
}

fn n_pow(base: U256, exponent: U256) -> U256 {
    let mut result = ONE;
    for index in (0..256).rev() {
        result = n_mul(result, result);
        if (exponent[index / 64] >> (index % 64)) & 1 == 1 {
            result = n_mul(result, base);
        }
    }
    result
}

fn n_inv(a: U256) -> U256 {
    let n_minus_2 = [
        0xF3B9_CAC2_FC63_254F,
        0xBCE6_FAAD_A717_9E84,
        0xFFFF_FFFF_FFFF_FFFF,
        0xFFFF_FFFF_0000_0000,
    ];
    n_pow(a, n_minus_2)
}

#[derive(Clone, Copy)]
struct JacPoint {
    x: U256,
    y: U256,
    z: U256,
    infinity: bool,
}

const INFINITY: JacPoint = JacPoint {
    x: [0, 0, 0, 0],
    y: [1, 0, 0, 0],
    z: [0, 0, 0, 0],
    infinity: true,
};

fn jac_double(point: JacPoint) -> JacPoint {
    if point.infinity || is_zero(point.y) {
        return INFINITY;
    }
    let y2 = p_mul(point.y, point.y);
    let s = p_mul([4, 0, 0, 0], p_mul(point.x, y2));
    let z2 = p_mul(point.z, point.z);
    let z4 = p_mul(z2, z2);
    let m = p_mul([3, 0, 0, 0], p_sub(p_mul(point.x, point.x), z4));
    let x3 = p_sub(p_mul(m, m), p_add(s, s));
    let y4 = p_mul(y2, y2);
    let eight_y4 = p_mul([8, 0, 0, 0], y4);
    let y3 = p_sub(p_mul(m, p_sub(s, x3)), eight_y4);
    let z3 = p_mul([2, 0, 0, 0], p_mul(point.y, point.z));
    JacPoint {
        x: x3,
        y: y3,
        z: z3,
        infinity: false,
    }
}

fn jac_add(a: JacPoint, b: JacPoint) -> JacPoint {
    if a.infinity {
        return b;
    }
    if b.infinity {
        return a;
    }
    let z1z1 = p_mul(a.z, a.z);
    let z2z2 = p_mul(b.z, b.z);
    let u1 = p_mul(a.x, z2z2);
    let u2 = p_mul(b.x, z1z1);
    let s1 = p_mul(a.y, p_mul(b.z, z2z2));
    let s2 = p_mul(b.y, p_mul(a.z, z1z1));
    if u1 == u2 {
        if s1 == s2 {
            return jac_double(a);
        }
        return INFINITY;
    }
    let h = p_sub(u2, u1);
    let r = p_sub(s2, s1);
    let h2 = p_mul(h, h);
    let h3 = p_mul(h, h2);
    let u1h2 = p_mul(u1, h2);
    let x3 = p_sub(p_sub(p_mul(r, r), h3), p_mul([2, 0, 0, 0], u1h2));
    let y3 = p_sub(p_mul(r, p_sub(u1h2, x3)), p_mul(s1, h3));
    let z3 = p_mul(p_mul(a.z, b.z), h);
    JacPoint {
        x: x3,
        y: y3,
        z: z3,
        infinity: false,
    }
}

fn jac_mul(scalar: U256, base: JacPoint) -> JacPoint {
    let mut result = INFINITY;
    let mut addend = base;
    for index in 0..256 {
        if (scalar[index / 64] >> (index % 64)) & 1 == 1 {
            result = jac_add(result, addend);
        }
        addend = jac_double(addend);
    }
    result
}

fn jac_to_affine(point: JacPoint) -> Option<(U256, U256)> {
    if point.infinity {
        return None;
    }
    let z_inv = p_inv(point.z);
    let z_inv2 = p_mul(z_inv, z_inv);
    let x = p_mul(point.x, z_inv2);
    let y = p_mul(point.y, p_mul(z_inv2, z_inv));
    Some((x, y))
}

fn verify_es256(public_x: &U256, public_y: &U256, message: &[u8], r: &U256, s: &U256) -> bool {
    if is_zero(*r) || ge(*r, N) || is_zero(*s) || ge(*s, N) {
        return false;
    }
    if ge(*public_x, P) || ge(*public_y, P) {
        return false;
    }
    let x3 = p_mul(p_mul(*public_x, *public_x), *public_x);
    let rhs = p_add(p_sub(x3, p_mul([3, 0, 0, 0], *public_x)), B_COEFF);
    if p_mul(*public_y, *public_y) != rhs {
        return false;
    }
    let digest = crate::pins::sha256(message);
    let z = n_reduce(u256_from_be(&digest));
    let w = n_inv(*s);
    let u1 = n_mul(z, w);
    let u2 = n_mul(*r, w);
    let generator = JacPoint {
        x: GX,
        y: GY,
        z: ONE,
        infinity: false,
    };
    let public = JacPoint {
        x: *public_x,
        y: *public_y,
        z: ONE,
        infinity: false,
    };
    let sum = jac_add(jac_mul(u1, generator), jac_mul(u2, public));
    let Some((point_x, _)) = jac_to_affine(sum) else {
        return false;
    };
    n_reduce(point_x) == *r
}

/// Promise-based `navigator.credentials` shim over the synchronous
/// `jawnosWebAuthn` helper and the `PublicKeyCredential` response shape.
pub const NAVIGATOR_CREDENTIALS_SHIM_JS: &str = r#"
(function () {
  function base64url(bytes) {
    var alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    var out = '';
    var i = 0;
    while (i < bytes.length) {
      var a = bytes[i++];
      var b = i < bytes.length ? bytes[i++] : null;
      var c = i < bytes.length ? bytes[i++] : null;
      out += alphabet[a >> 2];
      out += alphabet[((a & 3) << 4) | (b === null ? 0 : b >> 4)];
      if (b !== null) out += alphabet[((b & 15) << 2) | (c === null ? 0 : c >> 6)];
      if (c !== null) out += alphabet[c & 63];
    }
    return out;
  }
  function encode(value) {
    if (typeof value === 'string') return value;
    if (value && typeof value === 'object' && typeof value.length === 'number') {
      var bytes = [];
      for (var i = 0; i < value.length; i++) bytes.push(value[i] & 255);
      return base64url(bytes);
    }
    if (value && typeof ArrayBuffer !== 'undefined' && value instanceof ArrayBuffer) {
      return base64url(new Uint8Array(value));
    }
    return String(value === undefined || value === null ? '' : value);
  }
  function encodeText(text) {
    var bytes = [];
    for (var i = 0; i < text.length; i++) bytes.push(text.charCodeAt(i) & 255);
    return base64url(bytes);
  }
  function clientData(challenge, kind) {
    return JSON.stringify({
      type: 'webauthn.' + kind,
      challenge: String(challenge),
      origin: (typeof location !== 'undefined' && location && location.origin)
        ? String(location.origin) : 'jawnos:origin'
    });
  }
  function credential(id, challenge, kind) {
    var data = clientData(challenge, kind);
    return {
      id: String(id),
      rawId: String(id),
      type: 'public-key',
      authenticatorAttachment: 'platform',
      response: kind === 'create' ? {
        clientDataJSON: data,
        attestationObject: encodeText(data),
        getTransports: function () { return ['internal']; },
        getPublicKeyAlgorithm: function () { return -7; }
      } : {
        clientDataJSON: data,
        authenticatorData: '',
        signature: '',
        userHandle: null
      },
      getClientExtensionResults: function () { return {}; }
    };
  }
  globalThis.PublicKeyCredential = globalThis.PublicKeyCredential || function PublicKeyCredential() {};
  if (typeof PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable !== 'function') {
    PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable = function () {
      return Promise.resolve(true);
    };
  }
  globalThis.navigator = globalThis.navigator || {};
  globalThis.navigator.credentials = {
    create: function (options) {
      if (!options || !options.publicKey) {
        return Promise.reject(new TypeError('publicKey credential creation options are required'));
      }
      var pk = options.publicKey;
      var rpId = pk.rp && pk.rp.id ? String(pk.rp.id) : '';
      var challenge = encode(pk.challenge);
      var user = pk.user || {};
      var userHandle = encode(user.id);
      return Promise.resolve().then(function () {
        var id = jawnosWebAuthn.register(rpId, challenge, userHandle);
        return credential(id, challenge, 'create');
      });
    },
    get: function (options) {
      if (!options || !options.publicKey) {
        return Promise.reject(new TypeError('publicKey credential request options are required'));
      }
      var pk = options.publicKey;
      var challenge = encode(pk.challenge);
      var allowed = pk.allowCredentials || [];
      return Promise.resolve().then(function () {
        var id = '';
        if (allowed.length > 0 && allowed[0] && allowed[0].id !== undefined) {
          id = encode(allowed[0].id);
        }
        if (!id) {
          var listed = jawnosWebAuthn.list();
          if (listed.length) id = String(listed[0]);
        }
        if (!id) throw new Error('no WebAuthn credential is registered for this origin');
        jawnosWebAuthn.authenticate(id, challenge);
        return credential(id, challenge, 'get');
      });
    },
    isUserVerifyingPlatformAuthenticatorAvailable: function () {
      return Promise.resolve(true);
    }
  };
})();
"#;

/// JavaScript that exposes the host functions as a small synchronous helper.
pub const JAWNOS_WEBAUTHN_SHIM_JS: &str = r#"
(function () {
  globalThis.jawnosWebAuthn = {
    register: function (rpId, challenge, userHandle) {
      return String(__jawn_webauthn_register(
        String(rpId), String(challenge), String(userHandle)
      ));
    },
    authenticate: function (credentialId, challenge) {
      return __jawn_webauthn_authenticate(
        String(credentialId), String(challenge)
      );
    },
    list: function () { return JSON.parse(String(__jawn_webauthn_list())); },
    remove: function (credentialId) {
      return __jawn_webauthn_remove(String(credentialId));
    }
  };
})();
"#;

fn is_secure_context(origin: &Origin) -> bool {
    if origin.scheme == "https" {
        return true;
    }
    if origin.scheme != "http" {
        return false;
    }
    matches!(
        origin.host.as_str(),
        "localhost" | "127.0.0.1" | "::1" | "[::1]"
    )
}

fn rp_id_matches(host: &str, rp_id: &str) -> bool {
    let rp = rp_id.trim().to_ascii_lowercase();
    if rp.is_empty()
        || rp.contains('/')
        || rp.contains(':')
        || rp.starts_with('.')
        || rp.ends_with('.')
    {
        return false;
    }
    if host == rp {
        return true;
    }
    if !host.ends_with(&format!(".{rp}")) {
        return false;
    }
    // A suffix that is a single label (e.g. "com") is not an effective domain.
    rp.contains('.')
}

fn validate_challenge(challenge: &str) -> Result<(), WebAuthnError> {
    let valid = challenge.len() >= 16
        && challenge
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_');
    if valid {
        Ok(())
    } else {
        Err(WebAuthnError::InvalidChallenge(challenge.to_string()))
    }
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

fn json_quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::Page;

    const PAGE: &str = "https://shop.example.com/checkout";
    const ORIGIN: &str = "https://shop.example.com";
    const CHALLENGE: &str = "Y2hhbGxlbmdlLTEyMzQ1Njc4OTAxMjM0NTY3ODkw";

    #[test]
    fn webauthn_registers_credentials_under_the_effective_domain() {
        let webauthn = WebAuthn::new();
        let credential = webauthn
            .register(PAGE, "example.com", CHALLENGE, "dXNlcg")
            .unwrap();
        assert!(credential.id.starts_with("cred_"), "{}", credential.id);
        assert_eq!(credential.origin, ORIGIN);
        assert_eq!(credential.rp_id, "example.com");
        assert_eq!(credential.sign_count, 0);
        let second = webauthn
            .register(PAGE, "shop.example.com", CHALLENGE, "dXNlcjI")
            .unwrap();
        assert_ne!(credential.id, second.id);
        assert_eq!(webauthn.credentials(ORIGIN).len(), 2);

        assert!(matches!(
            webauthn.register(PAGE, "other.com", CHALLENGE, "dXNlcg"),
            Err(WebAuthnError::InvalidRelyingParty { .. })
        ));
        assert!(matches!(
            webauthn.register(PAGE, "com", CHALLENGE, "dXNlcg"),
            Err(WebAuthnError::InvalidRelyingParty { .. })
        ));
        assert!(matches!(
            webauthn.register("http://shop.example.com/", "example.com", CHALLENGE, "dXNlcg"),
            Err(WebAuthnError::InsecureContext(_))
        ));
        assert!(webauthn
            .register("http://localhost:8000/", "localhost", CHALLENGE, "dXNlcg")
            .is_ok());
        assert!(matches!(
            webauthn.register(PAGE, "example.com", "short", "dXNlcg"),
            Err(WebAuthnError::InvalidChallenge(_))
        ));
        assert!(matches!(
            webauthn.register(PAGE, "example.com", "bad challenge!", "dXNlcg"),
            Err(WebAuthnError::InvalidChallenge(_))
        ));
        assert!(matches!(
            webauthn.register(PAGE, "example.com", CHALLENGE, "  "),
            Err(WebAuthnError::InvalidUserHandle)
        ));
    }

    #[test]
    fn webauthn_authenticate_increments_the_signature_counter() {
        let webauthn = WebAuthn::new();
        let credential = webauthn
            .register(PAGE, "example.com", CHALLENGE, "dXNlcg")
            .unwrap();
        let first = webauthn
            .authenticate(PAGE, &credential.id, CHALLENGE)
            .unwrap();
        assert_eq!(first.sign_count, 1);
        assert_eq!(first.rp_id, "example.com");
        let second = webauthn
            .authenticate(PAGE, &credential.id, CHALLENGE)
            .unwrap();
        assert_eq!(second.sign_count, 2);
        assert_eq!(webauthn.credentials(ORIGIN)[0].sign_count, 2);

        assert!(matches!(
            webauthn.authenticate(PAGE, "cred_missing", CHALLENGE),
            Err(WebAuthnError::CredentialNotFound(_))
        ));
        assert!(matches!(
            webauthn.authenticate(
                "https://other.example.com/",
                &credential.id,
                CHALLENGE
            ),
            Err(WebAuthnError::CredentialNotFound(_))
        ));
        assert!(matches!(
            webauthn.authenticate(PAGE, &credential.id, ""),
            Err(WebAuthnError::InvalidChallenge(_))
        ));
        assert!(webauthn.remove(ORIGIN, &credential.id));
        assert!(!webauthn.remove(ORIGIN, &credential.id));
        assert!(webauthn.credentials(ORIGIN).is_empty());
    }

    #[test]
    fn webauthn_host_functions_cross_the_runtime_seam() {
        let webauthn = WebAuthn::new();
        let mut runtime = RecordingRuntime::new();
        webauthn
            .install_host_functions(ORIGIN, PAGE, &mut runtime)
            .unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("jawnosWebAuthn")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("navigator.credentials")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("PublicKeyCredential")));
        let id = runtime
            .call_global(
                "__jawn_webauthn_register",
                &["example.com".into(), CHALLENGE.into(), "dXNlcg".into()],
            )
            .unwrap();
        let id = id.as_str().unwrap().to_string();
        assert!(id.starts_with("cred_"));
        assert_eq!(
            runtime
                .call_global("__jawn_webauthn_authenticate", &[id.clone().into(), CHALLENGE.into()])
                .unwrap(),
            JsValue::Number(1.0)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_webauthn_list", &[])
                .unwrap(),
            JsValue::String(format!("[\"{id}\"]"))
        );
        assert_eq!(
            runtime
                .call_global("__jawn_webauthn_remove", &[id.clone().into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(runtime
            .call_global(
                "__jawn_webauthn_register",
                &["other.com".into(), CHALLENGE.into(), "dXNlcg".into()]
            )
            .is_err());
    }

    #[test]
    fn page_webauthn_wiring_uses_the_page_url() {
        let page = Page::parse("<p>hi</p>");
        let credential = page
            .webauthn
            .register(PAGE, "example.com", CHALLENGE, "dXNlcg")
            .unwrap();
        let mut runtime = RecordingRuntime::new();
        page.install_webauthn_host_functions(PAGE, &mut runtime)
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_webauthn_list", &[])
                .unwrap(),
            JsValue::String(format!("[\"{}\"]", credential.id))
        );
        assert!(page
            .install_webauthn_host_functions("not a url", &mut runtime)
            .is_err());
    }

    #[test]
    fn navigator_credentials_shim_maps_create_get_and_platform_availability() {
        let shim = NAVIGATOR_CREDENTIALS_SHIM_JS;
        assert!(shim.contains("navigator.credentials"));
        assert!(shim.contains("create: function"));
        assert!(shim.contains("get: function"));
        assert!(shim.contains("jawnosWebAuthn.register"));
        assert!(shim.contains("jawnosWebAuthn.authenticate"));
        assert!(shim.contains("isUserVerifyingPlatformAuthenticatorAvailable"));
        assert!(shim.contains("PublicKeyCredential"));
    }

    fn hex_bytes(hex: &str) -> Vec<u8> {
        let bytes = hex.as_bytes();
        let mut out = Vec::new();
        let mut index = 0;
        while index + 1 < bytes.len() {
            let pair = std::str::from_utf8(&bytes[index..index + 2]).unwrap();
            out.push(u8::from_str_radix(pair, 16).unwrap());
            index += 2;
        }
        out
    }

    enum T {
        U(u64),
        I(i64),
        B(Vec<u8>),
        S(&'static str),
        Map(Vec<(T, T)>),
    }

    fn cbor_len(prefix: u8, len: usize, out: &mut Vec<u8>) {
        if len < 24 {
            out.push(prefix | len as u8);
        } else if len <= 0xff {
            out.push(prefix | 24);
            out.push(len as u8);
        } else if len <= 0xffff {
            out.push(prefix | 25);
            out.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            out.push(prefix | 26);
            out.extend_from_slice(&(len as u32).to_be_bytes());
        }
    }

    fn enc(value: &T, out: &mut Vec<u8>) {
        match value {
            T::U(number) => {
                if *number < 24 {
                    out.push(*number as u8);
                } else {
                    cbor_len(0x00, *number as usize, out);
                }
            }
            T::I(number) => cbor_len(0x20, (-1 - *number) as usize, out),
            T::B(bytes) => {
                cbor_len(0x40, bytes.len(), out);
                out.extend_from_slice(bytes);
            }
            T::S(text) => {
                cbor_len(0x60, text.len(), out);
                out.extend_from_slice(text.as_bytes());
            }
            T::Map(items) => {
                cbor_len(0xa0, items.len(), out);
                for (key, item) in items {
                    enc(key, out);
                    enc(item, out);
                }
            }
        }
    }

    fn der_int(bytes: &[u8]) -> Vec<u8> {
        let mut body = bytes.to_vec();
        if body[0] & 0x80 != 0 {
            body.insert(0, 0);
        }
        let mut out = vec![0x02, body.len() as u8];
        out.extend_from_slice(&body);
        out
    }

    fn der_sig(r: &[u8], s: &[u8]) -> Vec<u8> {
        let mut body = der_int(r);
        body.extend_from_slice(&der_int(s));
        let mut out = vec![0x30, body.len() as u8];
        out.extend_from_slice(&body);
        out
    }

    #[test]
    fn es256_verifies_the_rfc6979_vector_and_rejects_tampering() {
        let px = u256_from_be(&hex_bytes(
            "60FED4BA255A9D31C961EB74C6356D68C049B8923B61FA6CE669622E60F29FB6",
        ));
        let py = u256_from_be(&hex_bytes(
            "7903FE1008B8BC99A41AE9E95628BC64F2F1B20C2D7E9F5177A3C294D4462299",
        ));
        let r = u256_from_be(&hex_bytes(
            "EFD48B2AACB6A8FD1140DD9CD45E81D69D2C877B56AAF991C34D0EA84EAF3716",
        ));
        let s = u256_from_be(&hex_bytes(
            "F7CB1C942D657C41D436C7A1B6E29F65F3E900DBB9AFF4064DC4AB2F843ACDA8",
        ));
        assert!(verify_es256(&px, &py, b"sample", &r, &s));
        let bad_s = add_limbs(s, [1, 0, 0, 0]).0;
        assert!(!verify_es256(&px, &py, b"sample", &r, &bad_s));
        assert!(!verify_es256(&px, &py, b"tampered", &r, &s));
        let off_curve = add_limbs(py, [1, 0, 0, 0]).0;
        assert!(!verify_es256(&px, &off_curve, b"sample", &r, &s));
    }

    #[test]
    fn attestation_object_parses_auth_data_and_packed_statement() {
        let px = hex_bytes("60FED4BA255A9D31C961EB74C6356D68C049B8923B61FA6CE669622E60F29FB6");
        let py = hex_bytes("7903FE1008B8BC99A41AE9E95628BC64F2F1B20C2D7E9F5177A3C294D4462299");
        let r = hex_bytes("EFD48B2AACB6A8FD1140DD9CD45E81D69D2C877B56AAF991C34D0EA84EAF3716");
        let s = hex_bytes("F7CB1C942D657C41D436C7A1B6E29F65F3E900DBB9AFF4064DC4AB2F843ACDA8");
        let mut cose_bytes = Vec::new();
        enc(
            &T::Map(vec![
                (T::U(1), T::U(2)),
                (T::U(3), T::I(-7)),
                (T::I(-1), T::U(1)),
                (T::I(-2), T::B(px.clone())),
                (T::I(-3), T::B(py.clone())),
            ]),
            &mut cose_bytes,
        );
        let (key_x, key_y) = parse_cose_ec2_key(&cose_bytes).unwrap();
        assert_eq!(key_x, u256_from_be(&px));
        assert_eq!(key_y, u256_from_be(&py));

        let rp_hash = [0x22u8; 32];
        let mut auth = Vec::new();
        auth.extend_from_slice(&rp_hash);
        auth.push(0x41);
        auth.extend_from_slice(&1u32.to_be_bytes());
        auth.extend_from_slice(&[0u8; 16]);
        auth.extend_from_slice(&4u16.to_be_bytes());
        auth.extend_from_slice(&[1, 2, 3, 4]);
        auth.extend_from_slice(&cose_bytes);

        let sig = der_sig(&r, &s);
        let packed = T::Map(vec![
            (T::S("fmt"), T::S("packed")),
            (
                T::S("attStmt"),
                T::Map(vec![
                    (T::S("alg"), T::I(-7)),
                    (T::S("sig"), T::B(sig.clone())),
                ]),
            ),
            (T::S("authData"), T::B(auth.clone())),
        ]);
        let mut bytes = Vec::new();
        enc(&packed, &mut bytes);
        let parsed = parse_attestation_object(&bytes).unwrap();
        assert_eq!(parsed.format, "packed");
        assert_eq!(parsed.algorithm, Some(-7));
        assert_eq!(parsed.signature.as_deref(), Some(sig.as_slice()));
        assert!(parsed.certificates.is_empty());
        assert_eq!(parsed.authenticator_data.rp_id_hash, rp_hash);
        assert_eq!(parsed.authenticator_data.sign_count, 1);
        assert!(parsed.authenticator_data.user_present());
        assert!(parsed.authenticator_data.has_attested_credential());
        assert_eq!(
            parsed.authenticator_data.credential_id.as_deref(),
            Some(&[1u8, 2, 3, 4][..])
        );
        assert_eq!(
            parsed.authenticator_data.credential_public_key.as_deref(),
            Some(cose_bytes.as_slice())
        );
        assert!(matches!(
            parsed.verify_none(),
            Err(WebAuthnError::UnsupportedAttestation(_))
        ));

        let none = T::Map(vec![
            (T::S("fmt"), T::S("none")),
            (T::S("attStmt"), T::Map(vec![])),
            (T::S("authData"), T::B(auth)),
        ]);
        let mut none_bytes = Vec::new();
        enc(&none, &mut none_bytes);
        let parsed_none = parse_attestation_object(&none_bytes).unwrap();
        assert_eq!(parsed_none.format, "none");
        assert!(parsed_none.verify_none().is_ok());
        assert!(parse_attestation_object(&[0xff]).is_err());
        assert!(parse_attestation_object(&none_bytes[..none_bytes.len() - 1]).is_err());
    }

    #[test]
    fn packed_self_attestation_verifies_the_signature_over_auth_data() {
        let px = hex_bytes("60FED4BA255A9D31C961EB74C6356D68C049B8923B61FA6CE669622E60F29FB6");
        let py = hex_bytes("7903FE1008B8BC99A41AE9E95628BC64F2F1B20C2D7E9F5177A3C294D4462299");
        let r = hex_bytes("EFD48B2AACB6A8FD1140DD9CD45E81D69D2C877B56AAF991C34D0EA84EAF3716");
        let s = hex_bytes("F7CB1C942D657C41D436C7A1B6E29F65F3E900DBB9AFF4064DC4AB2F843ACDA8");
        let mut cose_bytes = Vec::new();
        enc(
            &T::Map(vec![
                (T::U(1), T::U(2)),
                (T::U(3), T::I(-7)),
                (T::I(-1), T::U(1)),
                (T::I(-2), T::B(px)),
                (T::I(-3), T::B(py)),
            ]),
            &mut cose_bytes,
        );
        let object = AttestationObject {
            format: "packed".to_string(),
            authenticator_data: AuthenticatorData {
                rp_id_hash: [0u8; 32],
                flags: 0x41,
                sign_count: 0,
                aaguid: None,
                credential_id: None,
                credential_public_key: Some(cose_bytes),
                extensions: Vec::new(),
            },
            raw_auth_data: b"sample".to_vec(),
            algorithm: Some(-7),
            signature: Some(der_sig(&r, &s)),
            certificates: Vec::new(),
            cert_info: None,
            pub_area: None,
            version: None,
        };
        assert!(object.verify_packed_self(&[], &[0u8; 32]).is_ok());
        assert!(matches!(
            object.verify_packed_self(&[1], &[0u8; 32]),
            Err(WebAuthnError::InvalidSignature)
        ));
        let mut wrong_rp = object.clone();
        wrong_rp.authenticator_data.rp_id_hash = [1u8; 32];
        assert!(matches!(
            wrong_rp.verify_packed_self(&[], &[0u8; 32]),
            Err(WebAuthnError::InvalidAttestation(_))
        ));
        let mut chained = object.clone();
        chained.certificates.push(vec![1, 2, 3]);
        assert!(matches!(
            chained.verify_packed_self(&[], &[0u8; 32]),
            Err(WebAuthnError::UnsupportedAttestation(_))
        ));
        let mut wrong_alg = object.clone();
        wrong_alg.algorithm = Some(-257);
        assert!(matches!(
            wrong_alg.verify_packed_self(&[], &[0u8; 32]),
            Err(WebAuthnError::UnsupportedAttestation(_))
        ));
    }

    fn cose_key(x: &[u8], y: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        enc(
            &T::Map(vec![
                (T::U(1), T::U(2)),
                (T::U(3), T::I(-7)),
                (T::I(-1), T::U(1)),
                (T::I(-2), T::B(x.to_vec())),
                (T::I(-3), T::B(y.to_vec())),
            ]),
            &mut out,
        );
        out
    }

    fn cert_with_key(x: &[u8], y: &[u8]) -> Vec<u8> {
        const OID: [u8; 10] = [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07];
        let mut cert = vec![0x30, 0x59];
        cert.extend_from_slice(&OID);
        cert.push(0x03);
        cert.push(66);
        cert.push(0x00);
        cert.push(0x04);
        cert.extend_from_slice(x);
        cert.extend_from_slice(y);
        cert
    }

    fn sign_with_one(message: &[u8]) -> Vec<u8> {
        let digest = crate::pins::sha256(message);
        let z = n_reduce(u256_from_be(&digest));
        let r = GX;
        let s = n_add(z, n_mul(r, ONE));
        der_sig(&u256_to_be(r), &u256_to_be(s))
    }

    fn base_object(format: &str, algorithm: Option<i64>, sig: Vec<u8>, cert: Vec<u8>) -> AttestationObject {
        AttestationObject {
            format: format.to_string(),
            authenticator_data: AuthenticatorData {
                rp_id_hash: [0u8; 32],
                flags: 0x41,
                sign_count: 1,
                aaguid: Some([0u8; 16]),
                credential_id: Some(vec![1, 2, 3, 4]),
                credential_public_key: Some(cose_key(&u256_to_be(GX), &u256_to_be(GY))),
                extensions: Vec::new(),
            },
            raw_auth_data: b"sam".to_vec(),
            algorithm,
            signature: Some(sig),
            certificates: vec![cert],
            cert_info: None,
            pub_area: None,
            version: None,
        }
    }

    #[test]
    fn x5c_formats_verify_signatures_and_trust_roots() {
        let gx = u256_to_be(GX);
        let gy = u256_to_be(GY);
        let cert = cert_with_key(&gx, &gy);
        let sig = sign_with_one(b"sample");
        let packed = base_object("packed", Some(-7), sig.clone(), cert.clone());
        assert!(packed.verify_packed_x5c(b"ple", &[0u8; 32]).is_ok());
        let mut tampered = packed.clone();
        tampered.signature = Some(vec![0x30, 0x00]);
        assert!(matches!(
            tampered.verify_packed_x5c(b"ple", &[0u8; 32]),
            Err(WebAuthnError::InvalidAttestation(_)) | Err(WebAuthnError::InvalidSignature)
        ));
        let android = base_object("android-key", Some(-7), sig.clone(), cert.clone());
        assert!(android.verify_android_key(b"ple", &[0u8; 32]).is_ok());
        let mut tpm = base_object("tpm", Some(-7), sig.clone(), cert.clone());
        tpm.cert_info = Some(b"sample".to_vec());
        tpm.pub_area = Some(vec![1, 2, 3]);
        tpm.version = Some("2.0".to_string());
        assert!(tpm.verify_tpm(b"unused", &[0u8; 32]).is_ok());
        let mut roots = crate::trust::RootStore::new();
        roots.add_der(&cert).unwrap();
        assert!(packed.verify_with_roots(b"ple", &[0u8; 32], &roots).is_ok());
        let empty_roots = crate::trust::RootStore::new();
        assert!(matches!(
            packed.verify_with_roots(b"ple", &[0u8; 32], &empty_roots),
            Err(WebAuthnError::InvalidAttestation(_))
        ));
    }

    #[test]
    fn fido_u2f_assertion_signature_and_counter_rollback_verify() {
        let gx = u256_to_be(GX);
        let gy = u256_to_be(GY);
        let cert = cert_with_key(&gx, &gy);
        let rp_hash = [0u8; 32];
        let client_data_hash = b"cdh";
        let credential_id = vec![1u8, 2, 3, 4];
        let mut u2f_message = vec![0x00];
        u2f_message.extend_from_slice(&rp_hash);
        u2f_message.extend_from_slice(client_data_hash);
        u2f_message.extend_from_slice(&credential_id);
        u2f_message.push(0x04);
        u2f_message.extend_from_slice(&gx);
        u2f_message.extend_from_slice(&gy);
        let mut u2f = base_object(
            "fido-u2f",
            Some(-7),
            sign_with_one(&u2f_message),
            cert.clone(),
        );
        u2f.authenticator_data.credential_id = Some(credential_id.clone());
        assert!(u2f.verify_fido_u2f(client_data_hash, &rp_hash).is_ok());
        assert!(matches!(
            u2f.verify_fido_u2f(b"other", &rp_hash),
            Err(WebAuthnError::InvalidSignature)
        ));

        let mut auth_data = vec![0u8; 37];
        auth_data[32] = 0x01;
        let mut assertion_message = auth_data.clone();
        assertion_message.extend_from_slice(client_data_hash);
        let assertion_sig = sign_with_one(&assertion_message);
        let key = cose_key(&gx, &gy);
        assert!(verify_assertion_signature(
            &auth_data,
            client_data_hash,
            &assertion_sig,
            &key
        )
        .is_ok());
        assert!(matches!(
            verify_assertion_signature(&auth_data, b"bad", &assertion_sig, &key),
            Err(WebAuthnError::InvalidSignature)
        ));

        let store = WebAuthn::new();
        let challenge = "Y2hhbGxlbmdlMTIzNDU2";
        let created = store
            .register("https://app.test/", "app.test", challenge, "user")
            .unwrap();
        assert_eq!(
            store
                .authenticate_with_counter(
                    "https://app.test/",
                    &created.id,
                    challenge,
                    5
                )
                .unwrap()
                .sign_count,
            5
        );
        assert!(matches!(
            store.authenticate_with_counter(
                "https://app.test/",
                &created.id,
                challenge,
                4
            ),
            Err(WebAuthnError::CounterRollback { .. })
        ));
    }
}
