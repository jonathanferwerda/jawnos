//! A8 Android host slices: SurfaceView page host and damage-driven frames,
//! touch hit testing, IME composition and keys, Activity lifecycle with
//! background audio, and the existing Java JNI bridge contract.

use std::cell::Cell;
use std::rc::Rc;

use jawn_web::MediaKind;
use jawn_web_android::*;

fn host_with(html: &str, first_party: bool) -> AndroidPageHost {
    AndroidPageHost::new(html, "https://jawnos.test", 200, 120, first_party).expect("host")
}

#[test]
fn surface_host_presents_only_when_dirty_and_binds_the_site() {
    let html = "<style>body{margin:0}#box{display:block;width:40px;height:20px;background:#ff0000}</style><div id=\"box\"></div>";
    let target = RecordingFrameTarget::new();
    let mut host = host_with(html, false);
    host.attach(Box::new(target.clone()), 200, 120).unwrap();
    assert_eq!(host.frames_presented(), 0);
    assert!(host.present_if_needed().unwrap(), "the first frame posts on attach");
    assert_eq!(target.frames(), vec![(200, 120)]);
    assert!(!host.present_if_needed().unwrap(), "an idle page posts zero frames");

    host.resize(240, 160).unwrap();
    assert!(host.present_if_needed().unwrap(), "a resize posts a new frame");
    assert_eq!(target.frames()[1], (240, 160));

    let box_id = host.page().dom.get_element_by_id("box").unwrap();
    host.page_mut()
        .dom
        .set_attribute(
            box_id,
            "style",
            "display:block;width:40px;height:20px;background:#00ff00",
        )
        .unwrap();
    assert!(host.present_if_needed().unwrap(), "a DOM mutation posts a new frame");
    assert_eq!(target.count(), 3);

    assert_eq!(host.site_key().origin, "https://jawnos.test");
    assert_eq!(host.site_key().profile, "android");
    assert_eq!(host.process_id().0, 1);

    host.detach();
    assert!(host.present_if_needed().is_err(), "detach refuses to present");
}

#[test]
fn touch_hits_laid_out_elements_focuses_inputs_and_clicks() {
    let html = "<style>body{margin:0}#btn{display:block;width:100px;height:40px}#q{display:block;width:100px;height:20px}</style><button id=\"btn\">Go</button><input id=\"q\">";
    let mut host = host_with(html, false);
    let button = host.page().dom.get_element_by_id("btn").unwrap();
    let input = host.page().dom.get_element_by_id("q").unwrap();

    let clicks = Rc::new(Cell::new(0usize));
    let downs = Rc::new(Cell::new(0usize));
    let click_counter = clicks.clone();
    host.page_mut()
        .dom
        .add_event_listener(button, "click", false, move |_, _| {
            click_counter.set(click_counter.get() + 1)
        });
    let down_counter = downs.clone();
    host.page_mut()
        .dom
        .add_event_listener(button, "pointerdown", false, move |_, _| {
            down_counter.set(down_counter.get() + 1)
        });

    let down = host.touch(TouchEvent {
        pointer_id: 1,
        x: 10,
        y: 10,
        phase: AndroidTouchPhase::Down,
    });
    assert_eq!(down.target, Some(button), "touch hits the button box");
    assert_eq!(downs.get(), 1);
    let up = host.touch(TouchEvent {
        pointer_id: 1,
        x: 10,
        y: 10,
        phase: AndroidTouchPhase::Up,
    });
    assert!(up.clicked);
    assert_eq!(clicks.get(), 1);

    let down = host.touch(TouchEvent {
        pointer_id: 2,
        x: 10,
        y: 50,
        phase: AndroidTouchPhase::Down,
    });
    assert_eq!(down.target, Some(input), "hit test finds the input below the button");
    assert!(down.needs_keyboard, "focusing the input asks for the soft keyboard");
    assert_eq!(host.page().dom.active_element(), Some(input));
    host.touch(TouchEvent {
        pointer_id: 2,
        x: 10,
        y: 50,
        phase: AndroidTouchPhase::Up,
    });

    let before = clicks.get();
    host.touch(TouchEvent {
        pointer_id: 3,
        x: 10,
        y: 10,
        phase: AndroidTouchPhase::Down,
    });
    host.touch(TouchEvent {
        pointer_id: 3,
        x: 60,
        y: 60,
        phase: AndroidTouchPhase::Move,
    });
    let drag_up = host.touch(TouchEvent {
        pointer_id: 3,
        x: 60,
        y: 60,
        phase: AndroidTouchPhase::Up,
    });
    assert!(!drag_up.clicked, "a drag past the tap slop does not click");
    assert_eq!(clicks.get(), before);
    assert_eq!(AndroidTouchPhase::from_action_mask(5), Some(AndroidTouchPhase::Down));
    assert_eq!(AndroidTouchPhase::from_action_mask(6), Some(AndroidTouchPhase::Up));
    assert_eq!(AndroidTouchPhase::from_action_mask(99), None);
}

#[test]
fn ime_composes_commits_edits_and_handles_keys() {
    let html = "<form id=\"f\"><input id=\"q\" value=\"\"><button type=\"submit\" id=\"go\">Go</button></form>";
    let mut host = host_with(html, false);
    let input = host.page().dom.get_element_by_id("q").unwrap();
    let form = host.page().dom.get_element_by_id("f").unwrap();
    assert!(host.page_mut().dom.focus(input));

    let submits = Rc::new(Cell::new(0usize));
    let submit_counter = submits.clone();
    host.page_mut()
        .dom
        .add_event_listener(form, "submit", false, move |event, _| {
            submit_counter.set(submit_counter.get() + 1);
            event.prevent_default();
        });

    let begin = host.ime(AndroidImeEvent::BeginComposing);
    assert!(begin.editable && begin.composing, "composition starts on the focused input");
    host.ime(AndroidImeEvent::UpdateComposing("ka".to_string()));
    assert_eq!(host.page().dom.composition_text(input).as_deref(), Some("ka"));
    let commit = host.ime(AndroidImeEvent::Commit("か".to_string()));
    assert!(commit.changed);
    assert_eq!(host.page().dom.value(input).as_deref(), Some("か"));
    assert!(!commit.composing);

    host.ime(AndroidImeEvent::Commit("x".to_string()));
    assert_eq!(host.page().dom.value(input).as_deref(), Some("かx"));
    host.ime(AndroidImeEvent::Key("Backspace".to_string()));
    assert_eq!(host.page().dom.value(input).as_deref(), Some("か"));
    host.ime(AndroidImeEvent::SetSelection { start: 0, end: 0 });
    host.ime(AndroidImeEvent::Key("y".to_string()));
    assert_eq!(host.page().dom.value(input).as_deref(), Some("yか"));
    host.ime(AndroidImeEvent::Key("Delete".to_string()));
    assert_eq!(host.page().dom.value(input).as_deref(), Some("y"));
    host.ime(AndroidImeEvent::Delete { before: 1, after: 0 });
    assert_eq!(host.page().dom.value(input).as_deref(), Some(""));

    host.ime(AndroidImeEvent::Key("Enter".to_string()));
    assert_eq!(submits.get(), 1, "Enter on a text input submits its form");
}

#[test]
fn ime_composition_and_input_events_reach_js_listeners() {
    let html = "<form id=\"f\"><input id=\"q\" value=\"\"></form><script>\
globalThis.__ime = { start: 0, update: 0, end: 0, input: 0, types: [] };\
var q = document.getElementById('q');\
q.addEventListener('compositionstart', function () { __ime.start += 1; });\
q.addEventListener('compositionupdate', function () { __ime.update += 1; });\
q.addEventListener('compositionend', function () { __ime.end += 1; });\
q.addEventListener('input', function (e) { __ime.input += 1; __ime.types.push((e && e.inputType) || ''); });\
</script>";
    let mut host = host_with(html, true);
    let input = host.page().dom.get_element_by_id("q").unwrap();
    assert!(host.page_mut().dom.focus(input));
    host.ime(AndroidImeEvent::BeginComposing);
    host.ime(AndroidImeEvent::UpdateComposing("ka".to_string()));
    host.ime(AndroidImeEvent::Commit("か".to_string()));
    let seen = host
        .runtime_mut()
        .eval("__ime.start + ',' + __ime.update + ',' + __ime.end + ',' + __ime.input + ',' + __ime.types.join('|')")
        .unwrap()
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(seen, "1,1,1,1,insertCompositionText");
    assert_eq!(host.page().dom.value(input).as_deref(), Some("か"));
}

#[test]
fn lifecycle_suspends_timers_and_background_audio_keeps_audio_running() {
    let mut controller = LifecycleController::new(false);
    let stopped = controller.effects();
    assert!(!stopped.visible && !stopped.render_frames && !stopped.audio_running);
    assert!(!stopped.allows_timers());

    let resumed = controller.handle(LifecycleEvent::Resume);
    assert_eq!(resumed.state, LifecycleState::Foreground);
    assert!(resumed.visible && resumed.render_frames && resumed.audio_running);

    let paused = controller.handle(LifecycleEvent::Pause);
    assert_eq!(paused.state, LifecycleState::Background);
    assert!(!paused.visible && !paused.render_frames && !paused.audio_running);

    controller.handle(LifecycleEvent::Resume);
    controller.handle(LifecycleEvent::SetBackgroundAudio(true));
    let background_audio = controller.handle(LifecycleEvent::Pause);
    assert_eq!(background_audio.state, LifecycleState::BackgroundAudio);
    assert!(!background_audio.visible && !background_audio.render_frames);
    assert!(background_audio.audio_running);
    assert_eq!(
        controller
            .handle(LifecycleEvent::SetBackgroundAudio(false))
            .state,
        LifecycleState::Background
    );
    assert_eq!(
        controller.handle(LifecycleEvent::Destroy).state,
        LifecycleState::Destroyed
    );
    assert_eq!(
        controller.handle(LifecycleEvent::Resume).state,
        LifecycleState::Destroyed,
        "a destroyed Activity does not resume"
    );

    let mut host = host_with("<p>audio</p>", false);
    let element = host.page().media.create(MediaKind::Audio);
    host.page()
        .media
        .load(element, "https://jawnos.test/a.mp3", 1000)
        .unwrap();
    host.page().media.play(element).unwrap();
    assert_eq!(host.page().media.playing_ids(), vec![element]);

    let paused = host.lifecycle(LifecycleEvent::Pause);
    assert!(!paused.audio_running);
    assert!(
        host.page().media.playing_ids().is_empty(),
        "background without audio preference pauses playing media"
    );

    host.lifecycle(LifecycleEvent::Resume);
    host.page().media.play(element).unwrap();
    host.lifecycle(LifecycleEvent::SetBackgroundAudio(true));
    let background = host.lifecycle(LifecycleEvent::Pause);
    assert!(background.audio_running);
    assert_eq!(
        host.page().media.playing_ids(),
        vec![element],
        "background audio keeps the element playing"
    );
    assert_eq!(host.lifecycle_state(), LifecycleState::BackgroundAudio);
    assert!(!host.present_if_needed().unwrap(), "a background page posts no frames");
    assert_eq!(host.next_wakeup_ms(), None, "a background page sets no timer wakeup");
    assert_eq!(
        host.lifecycle(LifecycleEvent::Resume).state,
        LifecycleState::Foreground
    );
}

#[test]
fn a83_background_activity_blocks_touch_and_ime_until_resume() {
    let html = "<style>body{margin:0}#q{display:block;width:120px;height:30px}</style><input id=\"q\" value=\"\">";
    let mut host = host_with(html, false);
    let input = host.page().dom.get_element_by_id("q").unwrap();

    let down = host.touch(TouchEvent {
        pointer_id: 1,
        x: 10,
        y: 10,
        phase: AndroidTouchPhase::Down,
    });
    assert_eq!(down.target, Some(input));
    assert!(down.needs_keyboard);
    host.touch(TouchEvent {
        pointer_id: 1,
        x: 10,
        y: 10,
        phase: AndroidTouchPhase::Up,
    });

    host.ime(AndroidImeEvent::BeginComposing);
    host.ime(AndroidImeEvent::UpdateComposing("ka".to_string()));
    let commit = host.ime(AndroidImeEvent::Commit("ka".to_string()));
    assert!(commit.changed);
    assert_eq!(host.page().dom.value(input).as_deref(), Some("ka"));

    let paused = host.lifecycle(LifecycleEvent::Pause);
    assert_eq!(paused.state, LifecycleState::Background);
    assert!(!paused.visible);
    assert!(!paused.render_frames);
    assert!(!paused.audio_running);

    let background_touch = host.touch(TouchEvent {
        pointer_id: 2,
        x: 10,
        y: 10,
        phase: AndroidTouchPhase::Down,
    });
    assert_eq!(background_touch, TouchOutcome::default());
    let background_ime = host.ime(AndroidImeEvent::Commit("x".to_string()));
    assert_eq!(background_ime, ImeOutcome::default());
    assert_eq!(
        host.page().dom.value(input).as_deref(),
        Some("ka"),
        "a paused Activity must not accept IME commits"
    );

    host.lifecycle(LifecycleEvent::SetBackgroundAudio(true));
    assert_eq!(host.lifecycle_state(), LifecycleState::BackgroundAudio);
    assert!(host.audio_running());
    assert_eq!(
        host.touch(TouchEvent {
            pointer_id: 3,
            x: 10,
            y: 10,
            phase: AndroidTouchPhase::Down,
        }),
        TouchOutcome::default()
    );
    assert_eq!(
        host.ime(AndroidImeEvent::Commit("y".to_string())),
        ImeOutcome::default()
    );
    assert_eq!(host.page().dom.value(input).as_deref(), Some("ka"));

    let resumed = host.lifecycle(LifecycleEvent::Resume);
    assert_eq!(resumed.state, LifecycleState::Foreground);
    assert!(resumed.visible && resumed.render_frames && resumed.audio_running);

    let resume_commit = host.ime(AndroidImeEvent::Commit("!".to_string()));
    assert!(resume_commit.changed);
    assert_eq!(host.page().dom.value(input).as_deref(), Some("ka!"));
    let resume_touch = host.touch(TouchEvent {
        pointer_id: 4,
        x: 10,
        y: 10,
        phase: AndroidTouchPhase::Down,
    });
    assert_eq!(resume_touch.target, Some(input));
}

#[test]
fn jni_bridge_contract_validates_and_crosses_the_js_shim() {
    let sms = find_class("sms").unwrap();
    assert_eq!(sms.java_class, "com/jawnos/app/JawnSms");
    assert_eq!(find_method(sms, "send").unwrap().args, 2);
    assert!(find_class("nope").is_none());
    assert!(find_method(sms, "nope").is_none());
    assert!(BRIDGE_CLASSES.len() >= 12);

    let untrusted = AndroidBridge::new(false);
    untrusted.set_transport(RecordingBridgeTransport::new());
    assert_eq!(
        untrusted.invoke("sms", "available", &[]),
        Err(BridgeError::Refused)
    );

    let first_party = AndroidBridge::new(true);
    assert_eq!(
        first_party.invoke("sms", "available", &[]),
        Err(BridgeError::NoTransport)
    );
    let recorder = RecordingBridgeTransport::new();
    first_party.set_transport(recorder.clone());
    assert_eq!(
        first_party.invoke("sms", "available", &[]).unwrap(),
        "com/jawnos/app/JawnSms.available"
    );
    assert_eq!(
        first_party.invoke("sms", "send", &["number".to_string()]),
        Err(BridgeError::WrongArgCount {
            capability: "sms".to_string(),
            method: "send".to_string(),
            expected: 2,
            got: 1,
        })
    );
    assert!(matches!(
        first_party.invoke("sms", "nope", &[]),
        Err(BridgeError::UnknownMethod { .. })
    ));
    assert_eq!(first_party.calls().len(), 1);

    let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
    let bridge = AndroidBridge::new(true);
    let js_recorder = RecordingBridgeTransport::new();
    bridge.set_transport(js_recorder.clone());
    bridge.install(&mut *runtime).unwrap();
    let value = runtime
        .eval("jawnos.android.call('contacts', 'save', 'name', 'number')")
        .unwrap();
    assert_eq!(
        value.as_str(),
        Some("com/jawnos/app/JawnContactsBridge.save")
    );
    assert_eq!(js_recorder.calls().len(), 1);
    assert_eq!(js_recorder.calls()[0].args, vec!["name", "number"]);

    let mut untrusted_runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
    assert!(AndroidBridge::new(false)
        .install(&mut *untrusted_runtime)
        .is_err());

    let mut host = host_with("<p>bridge</p>", true);
    let host_recorder = RecordingBridgeTransport::new();
    host.set_bridge_transport(host_recorder.clone());
    let value = host
        .runtime_mut()
        .eval("jawnos.android.call('audio', 'status')")
        .unwrap();
    assert_eq!(
        value.as_str(),
        Some("com/jawnos/app/JawnAudioEngineBridge.status")
    );
    assert_eq!(host_recorder.calls().len(), 1);
}

#[test]
fn load_html_surfaces_script_failures_in_last_error() {
    let mut host = host_with(
        "<html><body><script>throw new Error('boom');</script></body></html>",
        true,
    );
    let summary = host.last_error().expect("failure summary recorded");
    assert!(summary.contains("1 script failure(s)"), "{summary}");
    assert!(summary.contains("boom"), "{summary}");

    host.load_html(
        "<html><body><script>globalThis.__ok = 1;</script></body></html>",
        "https://jawnos.test",
        true,
    )
    .expect("clean page loads");
    assert!(
        host.last_error().is_none(),
        "clean load clears the previous summary"
    );
}

#[test]
fn load_result_abi_reports_code_and_summary() {
    assert_eq!(
        load_result_abi(Ok(()), Some("1 script failure(s): boom")),
        (1, "1 script failure(s): boom".to_string())
    );
    assert_eq!(load_result_abi(Ok(()), None), (1, String::new()));
    assert_eq!(
        load_result_abi(Err("bind failed".to_string()), None),
        (0, "bind failed".to_string())
    );
}
