//! The existing Java JNI bridge contract for the `jawn-web` Android host (A8).
//!
//! The app already ships Java bridge classes for SMS, contacts, the camera,
//! location, audio, storage, networking and the other device capabilities
//! (`~/jawnos-app/termux-app` `Jawn*Bridge` classes). The engine does not
//! rewrite them: this module declares the class/method contract for the
//! subset the engine's pages call, validates each call's shape and forwards
//! it through a `BridgeTransport`. On Android the transport is a C callback
//! the app's JNI shim implements with `FindClass`/`CallStaticObjectMethod`;
//! on the desktop a recording transport proves the contract and the shim.
//!
//! Page script reaches it through `jawnos.android.call(capability, method,
//! ...args)`, installed only for first-party content.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use jawn_web::{HostFunction, JsError, JsRuntime, JsValue};

/// The JS host function behind `jawnos.android.call`.
pub const ANDROID_BRIDGE_HOST_FUNCTION: &str = "__jawn_android_bridge";

/// JavaScript exposing `jawnos.android.call(capability, method, ...args)` over
/// the host function; arguments are stringified and capped at four, matching
/// the existing Java bridges.
pub const ANDROID_BRIDGE_SHIM_JS: &str = r#"
(function () {
  function text(value) {
    if (value === null || value === undefined) return '';
    return String(value);
  }
  if (!globalThis.jawnos || typeof globalThis.jawnos !== 'object') {
    globalThis.jawnos = {};
  }
  globalThis.jawnos.android = {
    call: function (capability, method, a0, a1, a2, a3) {
      var count = 0;
      if (a0 !== undefined) {
        count = 1;
        if (a1 !== undefined) {
          count = 2;
          if (a2 !== undefined) {
            count = 3;
            if (a3 !== undefined) {
              count = 4;
            }
          }
        }
      }
      return __jawn_android_bridge(String(capability), String(method), count,
          text(a0), text(a1), text(a2), text(a3));
    }
  };
})();
"#;

/// The JNI return type the app shim must marshal from the Java method.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum JniReturn {
    String,
    Boolean,
    Double,
    Void,
}

/// One method on an existing Java bridge class.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct JniMethod {
    pub name: &'static str,
    /// Number of `String` parameters the Java method takes.
    pub args: usize,
    pub returns: JniReturn,
}

/// One existing Java bridge class (JNI slash form) and the methods pages use.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct JniClassContract {
    /// Capability name in `jawnos.android.call`.
    pub capability: &'static str,
    /// JNI class name as `FindClass` expects (`com/jawnos/app/...`).
    pub java_class: &'static str,
    pub methods: &'static [JniMethod],
}

const fn m(name: &'static str, args: usize, returns: JniReturn) -> JniMethod {
    JniMethod { name, args, returns }
}

/// The subset of the app's existing `@JavascriptInterface` bridge classes the
/// engine calls; names and arities mirror the Java classes.
pub const BRIDGE_CLASSES: &[JniClassContract] = &[
    JniClassContract {
        capability: "sms",
        java_class: "com/jawnos/app/JawnSms",
        methods: &[
            m("available", 0, JniReturn::String),
            m("isDefaultSms", 0, JniReturn::String),
            m("send", 2, JniReturn::String),
            m("mms", 4, JniReturn::String),
            m("share", 4, JniReturn::String),
            m("smsRole", 0, JniReturn::String),
        ],
    },
    JniClassContract {
        capability: "contacts",
        java_class: "com/jawnos/app/JawnContactsBridge",
        methods: &[
            m("available", 0, JniReturn::String),
            m("list", 1, JniReturn::String),
            m("callLog", 1, JniReturn::String),
            m("save", 2, JniReturn::String),
            m("incomingNumber", 0, JniReturn::String),
            m("screeningRole", 0, JniReturn::String),
        ],
    },
    JniClassContract {
        capability: "camera",
        java_class: "com/jawnos/app/JawnCamera",
        methods: &[
            m("available", 0, JniReturn::String),
            m("photo", 1, JniReturn::String),
            m("video", 0, JniReturn::String),
        ],
    },
    JniClassContract {
        capability: "location",
        java_class: "com/jawnos/app/JawnLocationBridge",
        methods: &[
            m("latest", 0, JniReturn::String),
            m("status", 0, JniReturn::String),
            m("start", 0, JniReturn::Void),
            m("startAt", 2, JniReturn::Void),
            m("stop", 0, JniReturn::Void),
            m("sample", 0, JniReturn::Void),
        ],
    },
    JniClassContract {
        capability: "audio",
        java_class: "com/jawnos/app/JawnAudioEngineBridge",
        methods: &[
            m("load", 0, JniReturn::String),
            m("start", 3, JniReturn::String),
            m("startPlan", 4, JniReturn::String),
            m("fixturePlan", 0, JniReturn::String),
            m("stop", 0, JniReturn::String),
            m("status", 0, JniReturn::String),
            m("devices", 0, JniReturn::String),
            m("backends", 0, JniReturn::String),
            m("outputs", 0, JniReturn::String),
            m("roundtrip", 2, JniReturn::String),
            m("roundtripStatus", 0, JniReturn::String),
            m("usbProbe", 0, JniReturn::String),
        ],
    },
    JniClassContract {
        capability: "phone",
        java_class: "com/jawnos/app/JawnPhoneBridge",
        methods: &[
            m("facts", 0, JniReturn::String),
            m("setFacts", 1, JniReturn::Void),
            m("silence", 0, JniReturn::Boolean),
            m("setSilence", 1, JniReturn::Void),
            m("dial", 1, JniReturn::Void),
            m("dialerRole", 0, JniReturn::String),
            m("requestDialer", 0, JniReturn::Void),
            m("takeBlockedCalls", 0, JniReturn::String),
            m("takeCalls", 0, JniReturn::String),
            m("appointment", 1, JniReturn::String),
        ],
    },
    JniClassContract {
        capability: "storage",
        java_class: "com/jawnos/app/JawnAppStorage",
        methods: &[
            m("get", 1, JniReturn::String),
            m("set", 2, JniReturn::Void),
        ],
    },
    JniClassContract {
        capability: "network",
        java_class: "com/jawnos/app/JawnNetwork",
        methods: &[
            m("status", 0, JniReturn::String),
            m("scan", 0, JniReturn::String),
            m("connect", 2, JniReturn::String),
            m("disconnect", 0, JniReturn::String),
            m("vpn", 0, JniReturn::String),
            m("openSettings", 1, JniReturn::Void),
        ],
    },
    JniClassContract {
        capability: "sensors",
        java_class: "com/jawnos/app/JawnSensors",
        methods: &[
            m("available", 0, JniReturn::Boolean),
            m("start", 0, JniReturn::Boolean),
            m("stop", 0, JniReturn::Void),
            m("heading", 0, JniReturn::Double),
            m("destroy", 0, JniReturn::Void),
        ],
    },
    JniClassContract {
        capability: "nfc",
        java_class: "com/jawnos/app/JawnNfcBridge",
        methods: &[
            m("available", 0, JniReturn::String),
            m("startScan", 0, JniReturn::String),
            m("stopScan", 0, JniReturn::String),
            m("write", 1, JniReturn::String),
            m("cancelWrite", 0, JniReturn::String),
        ],
    },
    JniClassContract {
        capability: "speech",
        java_class: "com/jawnos/app/JawnSpeech",
        methods: &[
            m("available", 0, JniReturn::Boolean),
            m("start", 1, JniReturn::Void),
            m("stop", 0, JniReturn::Void),
        ],
    },
    JniClassContract {
        capability: "scan",
        java_class: "com/jawnos/app/JawnScan",
        methods: &[
            m("available", 0, JniReturn::String),
            m("scan", 0, JniReturn::String),
            m("close", 0, JniReturn::String),
        ],
    },
    JniClassContract {
        capability: "vpn",
        java_class: "com/jawnos/app/JawnVpnBridge",
        methods: &[
            m("status", 0, JniReturn::String),
            m("setExitNode", 1, JniReturn::String),
        ],
    },
    JniClassContract {
        capability: "biometric",
        java_class: "com/jawnos/app/JawnBiometric",
        methods: &[m("confirm", 1, JniReturn::Void)],
    },
];

/// Find the contract for a capability name.
pub fn find_class(capability: &str) -> Option<&'static JniClassContract> {
    BRIDGE_CLASSES
        .iter()
        .find(|contract| contract.capability == capability)
}

/// Find a declared method on a class contract.
pub fn find_method(contract: &JniClassContract, method: &str) -> Option<&'static JniMethod> {
    contract.methods.iter().find(|entry| entry.name == method)
}

/// The host seam a bridge call crosses; the Android callback transport and the
/// desktop recording transport both implement it.
pub trait BridgeTransport: Send {
    fn call(
        &mut self,
        contract: &JniClassContract,
        method: &'static str,
        args: &[String],
    ) -> Result<String, String>;
}

/// One completed bridge call, kept for diagnostics and tests.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeCall {
    pub capability: String,
    pub method: String,
    pub args: Vec<String>,
    pub result: String,
}

/// Why a `jawnos.android.call` was refused or failed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BridgeError {
    Refused,
    UnknownCapability(String),
    UnknownMethod { capability: String, method: String },
    WrongArgCount { capability: String, method: String, expected: usize, got: usize },
    NoTransport,
    Transport(String),
}

impl fmt::Display for BridgeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            BridgeError::Refused => write!(
                f,
                "android bridge is refused for untrusted page content"
            ),
            BridgeError::UnknownCapability(capability) => {
                write!(f, "unknown android bridge capability {capability:?}")
            }
            BridgeError::UnknownMethod { capability, method } => {
                write!(f, "android bridge {capability} has no method {method:?}")
            }
            BridgeError::WrongArgCount {
                capability,
                method,
                expected,
                got,
            } => write!(
                f,
                "android bridge {capability}.{method} wants {expected} argument(s), got {got}"
            ),
            BridgeError::NoTransport => write!(f, "android bridge transport is not attached"),
            BridgeError::Transport(message) => write!(f, "android bridge call failed: {message}"),
        }
    }
}

impl std::error::Error for BridgeError {}

#[derive(Default)]
struct BridgeInner {
    first_party: bool,
    transport: Option<Box<dyn BridgeTransport>>,
    calls: Vec<BridgeCall>,
}

/// The `jawnos.android.call` bridge: a validated contract over a transport.
#[derive(Clone, Default)]
pub struct AndroidBridge {
    inner: Arc<Mutex<BridgeInner>>,
}

impl AndroidBridge {
    pub fn new(first_party: bool) -> AndroidBridge {
        let bridge = AndroidBridge::default();
        bridge.set_first_party(first_party);
        bridge
    }

    pub fn is_first_party(&self) -> bool {
        self.lock().first_party
    }

    /// Update the page trust when a new page is loaded; the transport (and
    /// the JS closures already installed) follow the same shared state.
    pub fn set_first_party(&self, first_party: bool) {
        self.lock().first_party = first_party;
    }

    fn lock(&self) -> MutexGuard<'_, BridgeInner> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Install the transport the Android JNI shim (or a test) provides.
    pub fn set_transport<T: BridgeTransport + 'static>(&self, transport: T) {
        self.lock().transport = Some(Box::new(transport));
    }

    /// Install the host function and `jawnos.android` shim on `runtime`.
    pub fn install(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        if !self.is_first_party() {
            return Err(JsError::new(
                "android bridge is refused for untrusted page content",
            ));
        }
        let bridge = self.clone();
        let func: HostFunction = Box::new(move |args| bridge.call_from_js(args));
        runtime.define_host_function(ANDROID_BRIDGE_HOST_FUNCTION, func)?;
        runtime.eval(ANDROID_BRIDGE_SHIM_JS)?;
        Ok(())
    }

    /// Validate and forward one bridge call.
    pub fn invoke(
        &self,
        capability: &str,
        method: &str,
        args: &[String],
    ) -> Result<String, BridgeError> {
        if !self.is_first_party() {
            return Err(BridgeError::Refused);
        }
        let contract = find_class(capability)
            .ok_or_else(|| BridgeError::UnknownCapability(capability.to_string()))?;
        let declared = find_method(contract, method).ok_or_else(|| BridgeError::UnknownMethod {
            capability: capability.to_string(),
            method: method.to_string(),
        })?;
        if declared.args != args.len() {
            return Err(BridgeError::WrongArgCount {
                capability: capability.to_string(),
                method: method.to_string(),
                expected: declared.args,
                got: args.len(),
            });
        }
        let mut inner = self.lock();
        let result = match inner.transport.as_mut() {
            Some(transport) => transport
                .call(contract, declared.name, args)
                .map_err(BridgeError::Transport)?,
            None => return Err(BridgeError::NoTransport),
        };
        inner.calls.push(BridgeCall {
            capability: capability.to_string(),
            method: declared.name.to_string(),
            args: args.to_vec(),
            result: result.clone(),
        });
        Ok(result)
    }

    /// The calls this bridge has completed, in order.
    pub fn calls(&self) -> Vec<BridgeCall> {
        self.lock().calls.clone()
    }

    fn call_from_js(&self, args: &[JsValue]) -> Result<JsValue, JsError> {
        let capability = args
            .first()
            .and_then(JsValue::as_str)
            .ok_or_else(|| JsError::new("jawnos.android.call wants a capability name"))?;
        let method = args
            .get(1)
            .and_then(JsValue::as_str)
            .ok_or_else(|| JsError::new("jawnos.android.call wants a method name"))?;
        let count = args
            .get(2)
            .and_then(JsValue::as_f64)
            .ok_or_else(|| JsError::new("jawnos.android.call wants an argument count"))?;
        if !(0.0..=4.0).contains(&count) || count.fract() != 0.0 {
            return Err(JsError::new("jawnos.android.call accepts at most 4 arguments"));
        }
        let count = count as usize;
        if args.len() < 3 + count {
            return Err(JsError::new("jawnos.android.call argument list is short"));
        }
        let mut values = Vec::with_capacity(count);
        for value in &args[3..3 + count] {
            values.push(value.as_str().unwrap_or("").to_string());
        }
        self.invoke(capability, method, &values)
            .map(JsValue::String)
            .map_err(|error| JsError::new(error.to_string()))
    }
}

/// A recording transport for desktop tests and the host's smoke path.
#[derive(Clone, Default)]
pub struct RecordingBridgeTransport {
    calls: Arc<Mutex<Vec<BridgeCall>>>,
}

impl RecordingBridgeTransport {
    pub fn new() -> RecordingBridgeTransport {
        RecordingBridgeTransport::default()
    }

    pub fn calls(&self) -> Vec<BridgeCall> {
        self.calls
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .clone()
    }
}

impl BridgeTransport for RecordingBridgeTransport {
    fn call(
        &mut self,
        contract: &JniClassContract,
        method: &'static str,
        args: &[String],
    ) -> Result<String, String> {
        let result = format!("{}.{}", contract.java_class, method);
        self.calls
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .push(BridgeCall {
                capability: contract.capability.to_string(),
                method: method.to_string(),
                args: args.to_vec(),
                result: result.clone(),
            });
        Ok(result)
    }
}
