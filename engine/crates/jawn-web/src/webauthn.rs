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
            Box::new(move |args| {
                let rp_id = string_arg(args.first(), "WebAuthn relying party")?;
                let challenge = string_arg(args.get(1), "WebAuthn challenge")?;
                let user_handle = string_arg(args.get(2), "WebAuthn user handle")?;
                let credential = webauthn
                    .register(&page, &rp_id, &challenge, &user_handle)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(credential.id))
            }),
        )?;
        let webauthn = self.clone();
        let scope_origin = origin.to_string();
        let page = page_url.to_string();
        runtime.define_host_function(
            "__jawn_webauthn_authenticate",
            Box::new(move |args| {
                let credential_id = string_arg(args.first(), "WebAuthn credential id")?;
                let challenge = string_arg(args.get(1), "WebAuthn challenge")?;
                let assertion = webauthn
                    .authenticate(&page, &credential_id, &challenge)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let _ = &scope_origin;
                Ok(JsValue::Number(assertion.sign_count as f64))
            }),
        )?;
        let webauthn = self.clone();
        let scope_origin = origin.to_string();
        runtime.define_host_function(
            "__jawn_webauthn_list",
            Box::new(move |_args| {
                let items: Vec<String> = webauthn
                    .credentials(&scope_origin)
                    .iter()
                    .map(|credential| json_quote(&credential.id))
                    .collect();
                Ok(JsValue::String(format!("[{}]", items.join(","))))
            }),
        )?;
        let webauthn = self.clone();
        let scope_origin = origin.to_string();
        runtime.define_host_function(
            "__jawn_webauthn_remove",
            Box::new(move |args| {
                let credential_id = string_arg(args.first(), "WebAuthn credential id")?;
                Ok(JsValue::Bool(
                    webauthn.remove(&scope_origin, &credential_id),
                ))
            }),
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
}
