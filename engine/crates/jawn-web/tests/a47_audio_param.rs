//! tests-for: engine/crates/jawn-web-leaf/src/audio.rs engine/crates/jawn-web/tests/a47_audio_param.rs
//! covers:    plain `param.value = x` assignments on WebAudio nodes take
//!            effect on the host graph: a gain set through `gain.gain.value`
//!            scales the rendered oscillator, and the filter/delay/panner
//!            shims keep their hosted value shape (job 00000531).
#![cfg(feature = "jawnjs")]

use jawn_web::{host_page_policy, select_runtime, JsValue, Page};

const AUDIO_PAGE: &str = r#"<html><body><script>
  globalThis.__ctx = new AudioContext();
  var osc = __ctx.createOscillator();
  var gain = __ctx.createGain();
  gain.gain.value = 0.25;
  osc.frequency.value = 440;
  osc.connect(gain);
  gain.connect(__ctx.destination);
  osc.start();
  var loud = __ctx.createGain();
  loud.gain.value = 0.5;
  globalThis.__gain = gain.gain.value;
  globalThis.__loud = loud.gain.value;
</script></body></html>"#;

#[test]
fn audio_context_shim_renders_with_plain_value_assignments() {
    let mut page = Page::parse(AUDIO_PAGE);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = host_page_policy(true);
    let report = page
        .run_page(
            "https://box.jawnos.test/manager/music",
            &mut *runtime,
            &policy,
            100_000,
        )
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    assert_eq!(
        runtime.eval("globalThis.__gain").unwrap(),
        JsValue::Number(0.25)
    );
    assert_eq!(
        runtime.eval("globalThis.__loud").unwrap(),
        JsValue::Number(0.5)
    );
    runtime
        .eval(
            "var r = globalThis.__ctx.renderStereo(480);\n\
             var peak = 0;\n\
             for (var i = 0; i < r.length; i++) { if (Math.abs(r[i]) > peak) peak = Math.abs(r[i]); }\n\
             globalThis.__peak = peak;",
        )
        .unwrap();
    let JsValue::Number(peak) = runtime.eval("globalThis.__peak").unwrap() else {
        panic!("peak was not a number");
    };
    assert!(
        (peak - 0.25).abs() < 0.01,
        "gain.gain.value = 0.25 did not scale the oscillator: peak {peak}"
    );
}

#[test]
fn audio_node_param_values_round_trip_through_the_shim() {
    let page_html = r#"<html><body><script>
      var ctx = new AudioContext();
      var filter = ctx.createBiquadFilter();
      filter.frequency.value = 880;
      filter.Q.value = 2;
      var delay = ctx.createDelay(1);
      delay.delayTime.value = 0.125;
      var panner = ctx.createStereoPanner();
      panner.pan.value = 0.5;
      globalThis.__freq = filter.frequency.value;
      globalThis.__q = filter.Q.value;
      globalThis.__delay = delay.delayTime.value;
      globalThis.__pan = panner.pan.value;
    </script></body></html>"#;
    let mut page = Page::parse(page_html);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = host_page_policy(true);
    let report = page
        .run_page("https://box.jawnos.test/manager/music", &mut *runtime, &policy, 100_000)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    assert_eq!(runtime.eval("globalThis.__freq").unwrap(), JsValue::Number(880.0));
    assert_eq!(runtime.eval("globalThis.__q").unwrap(), JsValue::Number(2.0));
    assert_eq!(runtime.eval("globalThis.__delay").unwrap(), JsValue::Number(0.125));
    assert_eq!(runtime.eval("globalThis.__pan").unwrap(), JsValue::Number(0.5));
}
