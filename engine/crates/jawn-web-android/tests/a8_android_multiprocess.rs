//! A8.2 Android multiprocess content process: the page runs in a separate
//! content process launched from a `ProcessLaunch`, its RGB24 frames are bound
//! into the app's SurfaceView target, a crash relaunches the guest and a
//! first-party Manager origin gets the first-party sandbox while untrusted
//! pages get the house untrusted sandbox.

use jawn_web_android::*;

#[test]
fn android_content_launch_builds_a_sandboxed_content_process() {
    let first = android_content_launch("/system/bin/jawn-web", "https://jawnos.test", true);
    assert_eq!(first.program, "/system/bin/jawn-web");
    assert_eq!(
        first.site,
        jawn_web::SiteKey::new("https://jawnos.test", ANDROID_PROFILE)
    );
    assert_eq!(first.sandbox.name, "first-party");
    assert!(first.sandbox.allows_route_bridge());
    assert!(first
        .args
        .iter()
        .any(|arg| arg == jawn_web::CONTENT_PROCESS_FLAG));
    assert!(first.args.iter().any(|arg| arg == "--ipc-stdio"));
    assert!(first
        .args
        .windows(2)
        .any(|pair| pair == ["--site", "https://jawnos.test"]));
    assert!(first
        .args
        .windows(2)
        .any(|pair| pair == ["--profile", ANDROID_PROFILE]));
    assert!(first
        .args
        .windows(2)
        .any(|pair| pair == ["--runtime", ANDROID_CONTENT_RUNTIME]));
    assert!(first
        .args
        .windows(2)
        .any(|pair| pair == ["--sandbox", "first-party"]));
    assert!(first
        .env
        .iter()
        .any(|(key, value)| key == "JAWNOS_SITE" && value == "https://jawnos.test"));
    assert!(first
        .env
        .iter()
        .any(|(key, value)| key == "JAWNOS_PROFILE" && value == ANDROID_PROFILE));

    let untrusted = android_content_launch("jawn-web", "https://example.test", false);
    assert_eq!(untrusted.sandbox.name, "untrusted");
    assert!(!untrusted.sandbox.allows_route_bridge());
    assert!(untrusted.site != first.site);
    assert_eq!(untrusted.site.profile, ANDROID_PROFILE);
}

#[test]
fn content_launch_for_url_keys_the_site_on_the_url_origin() {
    let launch = android_content_launch_for_url(
        "libjawn_web_host.so",
        "https://jawnos.test/manager/",
        true,
    )
    .expect("url launch");
    assert_eq!(launch.site.origin, "https://jawnos.test");
    assert_eq!(launch.site.profile, ANDROID_PROFILE);
    assert_eq!(launch.sandbox.name, "first-party");
    assert!(launch
        .args
        .windows(2)
        .any(|pair| pair == ["--site", "https://jawnos.test"]));

    let untrusted =
        android_content_launch_for_url("libjawn_web_host.so", "https://example.test/page", false)
            .expect("untrusted url launch");
    assert_eq!(untrusted.sandbox.name, "untrusted");
    assert!(!untrusted.sandbox.allows_route_bridge());

    assert!(
        android_content_launch_for_url("libjawn_web_host.so", "about:blank", false).is_err(),
        "an opaque url has no origin to sandbox"
    );
}

#[test]
fn rgb24_frames_convert_to_opaque_rgba_pixels() {
    let frame = rgb24_frame(2, 1, &[255, 0, 0, 0, 255, 0]).expect("rgb24 frame");
    assert_eq!((frame.width(), frame.height()), (2, 1));
    assert_eq!(frame.pixel(0, 0), jawn_ui::Color::rgba(255, 0, 0, 255));
    assert_eq!(frame.pixel(1, 0), jawn_ui::Color::rgba(0, 255, 0, 255));
    assert!(rgb24_frame(2, 1, &[255, 0, 0]).is_err(), "short frame refused");
    assert!(rgb24_frame(0, 1, &[]).is_err(), "empty geometry refused");
}

#[cfg(unix)]
#[test]
fn content_process_frames_bind_to_the_surface_and_a_crash_relaunches() {
    let script = r#"printf '%s\n' '{"type":"hello","version":1,"site":"https://example.test","profile":"android"}'
read ready
while read line; do
  case "$line" in
    *'"type":"surface"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":1}' ;;
    *'"type":"navigate"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":2}' ;;
    *'"type":"capture"'*) printf '%s\n' '{"type":"pixels","windowId":1,"sequence":2,"width":2,"height":1,"format":"rgb24","data":"////////"}'; exit 7 ;;
    *'"type":"input"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":3}' ;;
    *'"type":"shutdown"'*) exit 0 ;;
  esac
done"#;
    let mut launch = android_content_launch("/bin/sh", "https://example.test", false);
    launch.args = vec!["-c".to_string(), script.to_string()];
    let mut host = AndroidContentHost::open_with_launch(
        1,
        "https://example.test/page",
        "<p>hello</p>",
        launch,
        2,
        1,
        100,
    )
    .expect("content host");
    let target = RecordingFrameTarget::new();
    host.attach(Box::new(target.clone()), 2, 1).expect("attach");
    assert_eq!(host.process_id().map(|id| id.0), Some(1));
    assert!(host.present().expect("present"), "the guest frame posts to the target");
    assert_eq!(target.frames(), vec![(2, 1)]);
    assert_eq!(host.frames_presented(), 1);
    assert_eq!(host.last_frame(), Some((2, 1)));

    // The guest exits 7 right after replying; poll briefly for the crash.
    let mut crash = None;
    for _ in 0..100 {
        match host.step(200).expect("step") {
            jawn_web::ContentHostStep::Crashed {
                reason,
                next_restart_ms,
            } => {
                crash = Some((reason, next_restart_ms));
                break;
            }
            _ => std::thread::sleep(std::time::Duration::from_millis(10)),
        }
    }
    let (reason, next_restart_ms) = crash.expect("guest should crash after capture");
    assert!(reason.contains("status 7"), "{reason}");
    assert_eq!(next_restart_ms, Some(300));
    assert_eq!(host.last_crash(), Some(reason.as_str()));
    assert_eq!(host.step(250).expect("step"), jawn_web::ContentHostStep::Healthy);
    assert_eq!(host.step(320).expect("step"), jawn_web::ContentHostStep::Restarted);
    assert_eq!(host.restarts(), 1);

    assert!(host.present().expect("present after restart"), "the relaunched guest renders again");
    assert_eq!(host.frames_presented(), 2);
    assert_eq!(target.count(), 2);

    host.shutdown();
    host.detach();
    assert!(!host.is_attached());
    assert!(host.present().is_err(), "detach refuses to present");
}

#[cfg(unix)]
#[test]
fn resizing_reconfigures_the_guest_surface_and_input_forwards() {
    let script = r#"printf '%s\n' '{"type":"hello","version":1,"site":"https://example.test","profile":"android"}'
read ready
while read line; do
  case "$line" in
    *'"type":"surface"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":1}' ;;
    *'"type":"navigate"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":2}' ;;
    *'"type":"capture"'*) printf '%s\n' '{"type":"pixels","windowId":1,"sequence":2,"width":2,"height":1,"format":"rgb24","data":"////////"}' ;;
    *'"type":"input"'*) printf '%s\n' '{"type":"frame","windowId":1,"sequence":3}' ;;
    *'"type":"shutdown"'*) exit 0 ;;
  esac
done"#;
    let mut launch = android_content_launch("/bin/sh", "https://example.test", false);
    launch.args = vec!["-c".to_string(), script.to_string()];
    let mut host = AndroidContentHost::open_with_launch(
        1,
        "https://example.test/page",
        "<p>hello</p>",
        launch,
        2,
        1,
        100,
    )
    .expect("content host");
    let target = RecordingFrameTarget::new();
    host.attach(Box::new(target.clone()), 2, 1).expect("attach");
    host.resize(8, 4).expect("resize");
    assert_eq!((host.width(), host.height()), (8, 4));
    assert_eq!(host.window_id(), 1);
    host.input(&jawn_ui::InputEvent::PointerMove { x: 3, y: 2 })
        .expect("input forwards");
    assert!(host.present().expect("present"));
    assert_eq!(target.frames(), vec![(2, 1)]);
    host.shutdown();
}
