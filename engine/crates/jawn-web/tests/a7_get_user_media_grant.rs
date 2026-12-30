//! Host-granted `getUserMedia` capture shim (A4.11, job 00000885).
//!
//! The permission broker is the host grant per origin: an untrusted origin
//! rejects with `NotAllowedError`, a first-party prompt answered `Allow` gets
//! a `MediaStream` backed by the RTC capture seam, and `getDisplayMedia` asks
//! for display-capture.
//!
//! Run with:
//!   cargo test -p jawn-web --features jawnjs --test a7_get_user_media_grant

#![cfg(feature = "jawnjs")]

use jawn_web::{
    select_runtime, JsRuntime, JsValue, Page, Permission, PermissionDecision, PermissionPolicy,
    TrackKind,
};

const PAGE_URL: &str = "https://house.test/a7";
const ORIGIN: &str = "https://house.test";

fn jawnjs() -> Box<dyn JsRuntime> {
    select_runtime(Some("jawnjs")).expect("jawnjs runtime")
}

fn eval_and_settle(runtime: &mut dyn JsRuntime, script: &str) -> String {
    runtime.eval(script).expect("script evaluates");
    runtime.drain_jobs().expect("promise jobs settle");
    match runtime
        .eval("String(globalThis.__probe === undefined ? 'undefined' : globalThis.__probe)")
        .expect("probe reads")
    {
        JsValue::String(value) => value,
        other => panic!("unexpected probe value {other:?}"),
    }
}

#[test]
fn untrusted_origin_get_user_media_rejects_not_allowed() {
    let page = Page::parse("<p>probe</p>");
    let mut runtime = jawnjs();
    page.install_rtc_host_functions_for("https://evil.test/page", &mut *runtime)
        .expect("RTC host functions install for an untrusted origin");
    let value = eval_and_settle(
        &mut *runtime,
        r#"
navigator.mediaDevices.getUserMedia({ audio: true, video: true }).then(function () {
  globalThis.__probe = 'granted';
}).catch(function (error) {
  globalThis.__probe = (error && error.name ? error.name : 'missing') + ':' + String(error && error.message || error);
});
"#,
    );
    assert!(value.starts_with("NotAllowedError:"), "{value}");
    let requests = page.permissions.requests();
    assert!(
        requests.iter().any(|request| {
            request.permission == Permission::Microphone
                && request.decision == PermissionDecision::Deny
        }),
        "{requests:?}"
    );
    assert!(
        requests.iter().any(|request| {
            request.permission == Permission::Camera
                && request.decision == PermissionDecision::Deny
        }),
        "{requests:?}"
    );
    assert!(page.rtc.tracks().is_empty());
}

#[test]
fn first_party_prompt_grant_returns_a_media_stream_backed_by_the_capture_seam() {
    let mut page = Page::parse("<p>probe</p>");
    page.set_permission_policy(PermissionPolicy::first_party());
    let mut runtime = jawnjs();
    page.install_rtc_host_functions_for(PAGE_URL, &mut *runtime)
        .expect("RTC host functions install for the page origin");

    let refused = eval_and_settle(
        &mut *runtime,
        r#"
navigator.mediaDevices.getUserMedia({ video: { width: 320, height: 180, frameRate: 24 } }).then(function () {
  globalThis.__probe = 'granted';
}).catch(function (error) {
  globalThis.__probe = 'refused:' + (error && error.name ? error.name : 'missing');
});
"#,
    );
    assert_eq!(refused, "refused:NotAllowedError");
    let prompts = page.permissions.prompts();
    assert_eq!(prompts.len(), 1, "{prompts:?}");
    assert_eq!(prompts[0].origin, ORIGIN);
    assert_eq!(prompts[0].permission, Permission::Camera);
    let (origin, permission) = page
        .answer_permission_prompt(prompts[0].id, PermissionDecision::Allow)
        .expect("the prompt answer stores the grant");
    assert_eq!(origin, ORIGIN);
    assert_eq!(permission, Permission::Camera);

    let granted = eval_and_settle(
        &mut *runtime,
        r#"
navigator.mediaDevices.getUserMedia({ video: { width: 320, height: 180, frameRate: 24 } }).then(function (stream) {
  var video = stream.getVideoTracks();
  var track = video[0];
  var settings = track ? track.getSettings() : {};
  globalThis.__probe = [
    typeof stream.getTracks,
    stream.getTracks().length,
    video.length,
    track ? track.kind : 'none',
    track ? track.label : 'none',
    track ? track.enabled : 'none',
    track ? track.readyState : 'none',
    settings.width + 'x' + settings.height + '@' + settings.frameRate
  ].join('|');
}).catch(function (error) {
  globalThis.__probe = 'refused:' + (error && error.name ? error.name : 'missing');
});
"#,
    );
    assert_eq!(
        granted,
        "function|1|1|video|fake-camera|true|live|320x180@24"
    );

    let tracks = page.rtc.tracks();
    assert_eq!(tracks.len(), 1);
    assert_eq!(tracks[0].kind, TrackKind::Video);
    assert_eq!(tracks[0].label, "fake-camera");
    assert_eq!(tracks[0].width, Some(320));
    assert_eq!(tracks[0].height, Some(180));
    assert_eq!(tracks[0].frame_rate, Some(24));
    let frame = page
        .rtc
        .capture_frame(tracks[0].id, 0)
        .expect("the capture seam renders a frame");
    assert_eq!(frame.width, 320);
    assert_eq!(frame.height, 180);
    assert_eq!(frame.pixels.len(), 320 * 180 * 4);
}

#[test]
fn display_capture_asks_for_display_capture_and_stored_grant_returns_a_stream() {
    let mut page = Page::parse("<p>probe</p>");
    page.set_permission_policy(PermissionPolicy::first_party());
    page.permissions
        .decide(ORIGIN, Permission::DisplayCapture, PermissionDecision::Allow)
        .expect("display-capture grant stores");
    let mut runtime = jawnjs();
    page.install_rtc_host_functions_for(PAGE_URL, &mut *runtime)
        .expect("RTC host functions install");
    let granted = eval_and_settle(
        &mut *runtime,
        r#"
navigator.mediaDevices.getDisplayMedia({ video: true }).then(function (stream) {
  var video = stream.getVideoTracks();
  globalThis.__probe = stream.getTracks().length + ':' + (video[0] ? video[0].label : 'none');
}).catch(function (error) {
  globalThis.__probe = 'refused:' + (error && error.name ? error.name : 'missing');
});
"#,
    );
    assert_eq!(granted, "1:fake-display", "{granted}");
}
