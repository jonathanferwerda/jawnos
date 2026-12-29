//! A4 next five-slice integration checks: JsError name/stack, automatic
//! unhandled-rejection tracking, WebSocket frame/message caps, the timer host
//! boundary and jawnjs Promise constructor/chaining/combinators.

use jawn_web::{
    decode_frame, install_timer_host_functions, Frame, HostFunction, HouseClock, JsError,
    JsRuntime, JsValue, MessageAssembler, OpCode, ReentrancyGuard, TimerQueue, WebSocketError,
    MAX_HOST_REENTRANCY_DEPTH,
};

#[derive(Default)]
struct HostRuntime {
    hosts: Vec<(String, HostFunction)>,
}

impl JsRuntime for HostRuntime {
    fn name(&self) -> &str {
        "host"
    }

    fn eval(&mut self, _source: &str) -> Result<JsValue, JsError> {
        Ok(JsValue::Undefined)
    }

    fn define_host_function(&mut self, name: &str, func: HostFunction) -> Result<(), JsError> {
        self.hosts.push((name.to_string(), func));
        Ok(())
    }

    fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        let index = self
            .hosts
            .iter()
            .position(|(key, _)| key == name)
            .ok_or_else(|| JsError::new(format!("unknown host function: {name}")))?;
        (self.hosts[index].1)(args)
    }
}

#[test]
fn js_error_carries_name_message_and_stack() {
    let error = JsError::type_error("bad").with_stack("at line 2");
    assert_eq!(error.name, "TypeError");
    assert_eq!(error.message, "bad");
    assert_eq!(error.stack.as_deref(), Some("at line 2"));
    assert!(error.is_named("TypeError"));
    assert_eq!(format!("{error}"), "TypeError: bad");
}

#[test]
fn websocket_caps_refuse_oversized_frames_and_messages() {
    let mut huge = vec![0x82, 127];
    huge.extend_from_slice(&(64u64 * 1024 * 1024).to_be_bytes());
    let error = decode_frame(&huge).unwrap_err();
    assert!(matches!(error, WebSocketError::Protocol(_)), "{error}");

    let mut assembler = MessageAssembler::with_limit(8);
    let first = Frame {
        fin: false,
        rsv1: false,
        opcode: OpCode::Text,
        payload: b"12345".to_vec(),
    };
    assert!(assembler.push(first).unwrap().is_none());
    let second = Frame {
        fin: true,
        rsv1: false,
        opcode: OpCode::Continuation,
        payload: b"67890".to_vec(),
    };
    assert!(assembler.push(second).is_err());
}

#[test]
fn timer_host_functions_enforce_the_boundary() {
    let queue = TimerQueue::new();
    let mut runtime = HostRuntime::default();
    install_timer_host_functions(&queue, &HouseClock::fixed(10), &mut runtime).unwrap();
    let error = runtime
        .call_global(
            "__jawn_timer_set",
            &[1.0.into(), f64::NAN.into(), 0.0.into()],
        )
        .unwrap_err();
    assert!(
        error.message.contains("finite number"),
        "{}",
        error.message
    );
    let error = runtime
        .call_global("__jawn_clock_now", &[1.0.into()])
        .unwrap_err();
    assert!(error.message.contains("arguments"), "{}", error.message);
    let mut held = Vec::new();
    for _ in 0..MAX_HOST_REENTRANCY_DEPTH {
        held.push(ReentrancyGuard::enter().unwrap());
    }
    let error = runtime
        .call_global("__jawn_timer_clear", &[1.0.into()])
        .unwrap_err();
    assert!(
        error.message.contains("re-entrancy"),
        "{}",
        error.message
    );
    drop(held);
    assert_eq!(
        runtime.call_global("__jawn_clock_now", &[]).unwrap(),
        JsValue::Number(10.0)
    );
}

#[cfg(feature = "jawnjs")]
mod jawnjs_slices {
    use super::*;
    use jawn_web::{install_rejection_host_functions, select_runtime, RejectionLog};

    #[test]
    fn jawnjs_reports_unhandled_rejections_and_maps_errors() {
        let log = RejectionLog::new();
        let mut runtime = select_runtime(Some("jawnjs")).unwrap();
        install_rejection_host_functions(&log, &mut *runtime).unwrap();
        runtime.eval("Promise.reject('boom');").unwrap();
        runtime.drain_jobs().unwrap();
        assert_eq!(log.pending_count(), 1);
        assert_eq!(log.pending()[0].reason, "boom");
        runtime
            .eval("Promise.reject('handled').catch(function () {});")
            .unwrap();
        runtime.drain_jobs().unwrap();
        assert_eq!(log.pending_count(), 1, "handled rejections are not logged");
        let error = runtime
            .eval("var e = new Error('bad'); e.name = 'RangeError'; e.stack = 'at 1'; throw e;")
            .unwrap_err();
        assert_eq!(error.name, "RangeError");
        assert_eq!(error.message, "bad");
        assert_eq!(error.stack.as_deref(), Some("at 1"));
    }

    #[test]
    fn jawnjs_promise_constructor_and_combinators_cross_the_seam() {
        let mut runtime = select_runtime(Some("jawnjs")).unwrap();
        runtime
            .eval("var out = ''; new Promise(function (r) { r(20); }).then(function (v) { return v + 22; }).then(function (v) { out += v; });")
            .unwrap();
        runtime.drain_jobs().unwrap();
        assert_eq!(
            runtime.eval("out").unwrap(),
            JsValue::String("42".to_string())
        );
        runtime
            .eval("var all = ''; Promise.all([Promise.resolve(1), 2]).then(function (v) { all += v.join('-'); });")
            .unwrap();
        runtime.drain_jobs().unwrap();
        assert_eq!(
            runtime.eval("all").unwrap(),
            JsValue::String("1-2".to_string())
        );
    }
}
