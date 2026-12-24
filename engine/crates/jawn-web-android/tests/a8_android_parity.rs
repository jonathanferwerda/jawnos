//! A8 Android parity slices: notifications through the JawnNotify contract,
//! runtime permissions bridged to Android request codes, the file chooser and
//! download hand-off, the Android accessibility tree and actions, and hardware
//! Back/display metrics.

use std::cell::Cell;
use std::rc::Rc;

use jawn_web::{Permission, PermissionDecision, PermissionPolicy};
use jawn_web_android::*;

fn host_with(html: &str, first_party: bool) -> AndroidPageHost {
    AndroidPageHost::new(html, "https://jawnos.test", 320, 240, first_party).expect("host")
}

#[test]
fn notifications_follow_the_jawn_notify_contract_and_refuse_untrusted() {
    // The naming functions mirror JawnNotify.
    assert_eq!(app_key("Mail Box"), "mail_box");
    assert_eq!(app_label("mailbox"), "Mail");
    assert_eq!(app_label("box_office"), "Box Office");
    assert_eq!(app_label("hello_world"), "Hello World");
    assert_eq!(channel_id("mail", false), "jawn_notifications__mail");
    assert_eq!(channel_id("mail", true), "jawn_notifications_silent__mail");
    assert_eq!(group_for("mail"), "com.jawnos.app:mail");
    assert_eq!(group_for(""), "");
    assert_eq!(small_icon("mailbox"), "ic_notify_mail");
    assert_eq!(small_icon("clock"), "ic_notify_clock");
    assert_eq!(small_icon("something else"), "ic_new_session");
    assert_eq!(house_notice_url("/manager/mail").as_deref(), Some("/manager/mail"));
    assert_eq!(house_notice_url("https://evil.example/manager"), None);
    assert_eq!(house_notice_url("javascript:alert(1)"), None);

    let untrusted = NotificationBridge::new(false);
    untrusted.set_transport(RecordingNotificationTransport::new());
    assert_eq!(
        untrusted.post("t", "b", "mail", "tag1", false, false, ""),
        Err(NotifyError::Refused)
    );
    assert_eq!(untrusted.refused(), 1);

    let bridge = NotificationBridge::new(true);
    assert_eq!(
        bridge.post("t", "b", "mail", "tag1", false, false, ""),
        Err(NotifyError::NoTransport)
    );
    let recorder = RecordingNotificationTransport::new();
    bridge.set_transport(recorder.clone());
    let notice = bridge
        .post(
            "New mail",
            "from someone",
            "mailbox",
            "mail-1",
            false,
            false,
            "/manager/mail",
        )
        .unwrap();
    assert_eq!(notice.app, "Mail");
    assert_eq!(notice.channel, "jawn_notifications__mailbox");
    assert_eq!(notice.group, "com.jawnos.app:mailbox");
    assert_eq!(notice.small_icon, "ic_notify_mail");
    assert_eq!(notice.url, "/manager/mail");
    assert_eq!(recorder.posted().len(), 1);
    assert!(notice
        .extras()
        .iter()
        .any(|(key, value)| *key == "text" && value == "from someone"));
    // A notice from a hostile URL keeps no destination.
    let quiet = bridge
        .post("", "body", "clock", "t2", true, true, "https://evil.example/")
        .unwrap();
    assert_eq!(quiet.title, "JawnOS");
    assert_eq!(quiet.url, "");
    assert!(quiet.silent && quiet.ongoing);
    assert_eq!(quiet.channel, "jawn_notifications_silent__clock");
    assert!(bridge.cancel("mail-1").unwrap());
    assert_eq!(recorder.cancelled(), vec!["mail-1".to_string()]);
    assert_eq!(bridge.posted().len(), 1, "cancel removes the posted notice");

    // The JS shim posts through the host function for first-party pages only.
    let mut host = host_with("<p>notify</p>", true);
    let recorder = RecordingNotificationTransport::new();
    host.set_notification_transport(recorder.clone());
    assert_eq!(
        host.runtime_mut().eval("Notification.permission").unwrap().as_str(),
        Some("granted")
    );
    let tag = host
        .runtime_mut()
        .eval("jawnosNotifications.post('Ping', 'hello', { app: 'clock', silent: true })")
        .unwrap();
    assert_eq!(tag.as_str(), Some("jawn-1"));
    assert_eq!(recorder.posted().len(), 1);
    assert_eq!(recorder.posted()[0].app, "Clock");
    assert!(recorder.posted()[0].silent);
    host.runtime_mut()
        .eval("var n = new Notification('Alarm', { app: 'clock', tag: 'alarm-1' }); n.close();")
        .unwrap();
    assert!(recorder
        .cancelled()
        .contains(&"alarm-1".to_string()));

    let mut untrusted_host = host_with("<p>plain</p>", false);
    assert_eq!(
        untrusted_host
            .runtime_mut()
            .eval("Notification.permission")
            .unwrap()
            .as_str(),
        Some("denied")
    );
}

#[test]
fn permission_prompts_bridge_to_android_request_codes_and_results() {
    assert_eq!(
        manifest_permissions(Permission::Camera),
        &["android.permission.CAMERA"]
    );
    assert_eq!(request_code(Permission::Camera), Some(REQUEST_CAMERA));
    assert_eq!(request_code(Permission::Notifications), Some(REQUEST_NOTIFICATIONS));
    assert_eq!(request_code(Permission::WebAuthn), None);
    assert_eq!(permission_label(Permission::Location), "Location");

    let host = host_with("<p>perm</p>", true);
    // First-party policy prompts for camera and needs no gesture.
    let (decision, ask) = host.request_permission(Permission::Camera, false);
    assert_eq!(decision, PermissionDecision::Prompt);
    let ask = ask.expect("a pending Android ask");
    assert_eq!(ask.request_code, Some(REQUEST_CAMERA));
    assert_eq!(ask.manifest_permissions, vec!["android.permission.CAMERA"]);
    assert!(ask.needs_platform_ask());
    assert_eq!(host.permission_prompts().len(), 1);

    // onRequestPermissionsResult grants it and answers the engine prompt.
    let result = host
        .on_permission_result(REQUEST_CAMERA, &[true])
        .unwrap()
        .expect("matching ask");
    assert!(result.granted && result.stored);
    assert_eq!(result.permission, Permission::Camera);
    assert_eq!(host.permission_prompts().len(), 0);
    let (again, no_ask) = host.request_permission(Permission::Camera, false);
    assert_eq!(again, PermissionDecision::Allow);
    assert!(no_ask.is_none(), "a stored decision needs no dialog");

    // A refusal stores Deny.
    let (decision, ask) = host.request_permission(Permission::Location, true);
    assert_eq!(decision, PermissionDecision::Prompt);
    let ask = ask.unwrap();
    assert_eq!(ask.request_code, Some(REQUEST_LOCATION));
    let denied = host
        .on_permission_result(REQUEST_LOCATION, &[true, false])
        .unwrap()
        .unwrap();
    assert!(!denied.granted);
    assert_eq!(
        host.page().permissions.decision("https://jawnos.test", Permission::Location),
        Some(PermissionDecision::Deny)
    );

    // A result for an unknown request code is ignored.
    assert!(host.on_permission_result(9999, &[true]).unwrap().is_none());

    // Untrusted content is denied outright, with no platform ask.
    let untrusted = host_with("<p>plain</p>", false);
    let (decision, ask) = untrusted.request_permission(Permission::Camera, true);
    assert_eq!(decision, PermissionDecision::Deny);
    assert!(ask.is_none());

    // The bridge answers a prompt the page decided itself (no platform
    // grant is needed for a clipboard capability: Android allows it in the
    // foreground).
    let broker = jawn_web::PermissionBroker::new();
    let prompt_policy = PermissionPolicy {
        default: PermissionDecision::Prompt,
        always_allow: Vec::new(),
        always_deny: Vec::new(),
        prompt_requires_gesture: false,
    };
    let bridge = AndroidPermissionBridge::new(
        "https://jawnos.test",
        prompt_policy,
        broker.clone(),
    );
    let (decision, ask) = bridge.request(Permission::ClipboardWrite, false, 1000);
    assert_eq!(decision, PermissionDecision::Prompt);
    let ask = ask.unwrap();
    assert_eq!(ask.request_code, Some(REQUEST_CLIPBOARD));
    assert!(ask.manifest_permissions.is_empty());
    assert!(!ask.needs_platform_ask(), "clipboard needs no platform grant");
    bridge
        .answer(ask.prompt_id, PermissionDecision::Allow, 1005)
        .unwrap();
    assert_eq!(
        broker.decision("https://jawnos.test", Permission::ClipboardWrite),
        Some(PermissionDecision::Allow)
    );
}

#[test]
fn file_chooser_and_downloads_cross_the_activity_boundary() {
    let html = "<form><input id=\"single\" type=\"file\" accept=\"image/*,.pdf\"><input id=\"multi\" type=\"file\" multiple><input id=\"off\" type=\"file\" disabled></form>";
    let mut host = host_with(html, false);
    let single = host.page().dom.get_element_by_id("single").unwrap();
    let multi = host.page().dom.get_element_by_id("multi").unwrap();
    let off = host.page().dom.get_element_by_id("off").unwrap();
    let plain = host.page().dom.document_element().unwrap();

    assert_eq!(host.open_file_chooser(plain), Err(HostIoError::NotFileInput));
    assert_eq!(host.open_file_chooser(off), Err(HostIoError::NotFileInput));

    let changes = Rc::new(Cell::new(0usize));
    let counter = changes.clone();
    host.page_mut()
        .dom
        .add_event_listener(single, "change", false, move |_, _| {
            counter.set(counter.get() + 1)
        });

    let request = host.open_file_chooser(single).unwrap();
    assert!(!request.multiple);
    assert_eq!(request.accept, vec!["image/*", ".pdf"]);
    assert_eq!(request.request_code, REQUEST_FILE_CHOOSER);
    assert!(host.file_chooser_open());
    assert_eq!(host.open_file_chooser(single), Err(HostIoError::AlreadyPending));
    // A single-select input keeps only the first picked name.
    assert!(host.file_chooser_result(&["a.png", "b.pdf"]).unwrap());
    assert_eq!(host.page().dom.files(single), vec!["a.png"]);
    assert_eq!(changes.get(), 1);
    assert!(!host.file_chooser_open());
    assert_eq!(
        host.file_chooser_result(&["late.png"]),
        Err(HostIoError::NoPendingChooser)
    );

    // A multiple input keeps every name.
    let request = host.open_file_chooser(multi).unwrap();
    assert!(request.multiple);
    assert!(host.file_chooser_result(&["x.txt", "y.txt"]).unwrap());
    assert_eq!(host.page().dom.files(multi), vec!["x.txt", "y.txt"]);

    // Cancelling a picker settles nothing on the control.
    host.open_file_chooser(single).unwrap();
    assert!(host.cancel_file_chooser().is_ok());
    assert!(!host.file_chooser_open());

    // Downloads: an attachment is recorded, sanitized and delivered.
    let transport = RecordingDownloadTransport::new();
    host.set_download_transport(transport.clone());
    let mut response = jawn_web::HttpResponse {
        status: 200,
        status_text: "OK".to_string(),
        headers: jawn_web::HeaderMap::new(),
        body: b"hello bytes".to_vec(),
        url: "https://jawnos.test/files/report.pdf".to_string(),
        from_cache: false,
    };
    response
        .headers
        .insert("content-type", "application/pdf");
    assert_eq!(
        host.offer_download("https://jawnos.test/files/report.pdf", &response),
        Err(HostIoError::NotDownload),
        "an inline response is not a download"
    );
    response
        .headers
        .insert("content-disposition", "attachment; filename=\"../../evil report.pdf\"");
    let receipt = host
        .offer_download("https://jawnos.test/files/report.pdf", &response)
        .unwrap();
    assert_eq!(receipt.filename, "evil report.pdf", "path parts are dropped");
    assert_eq!(receipt.content_type, "application/pdf");
    assert_eq!(receipt.bytes, 11);
    assert_eq!(receipt.destination, "download:evil report.pdf");
    assert_eq!(
        transport.deliveries(),
        vec![("evil report.pdf".to_string(), "application/pdf".to_string(), 11)]
    );
    assert_eq!(host.page().downloads.len(), 1);
}

#[test]
fn accessibility_snapshot_maps_roles_states_bounds_and_actions() {
    let html = "<style>body{margin:0}#go{display:block;width:80px;height:30px;padding:0;border:0}#q{display:block;width:120px;height:20px;padding:0;border:0}#sc{display:block;width:20px;height:20px;overflow:scroll}#big{display:block;width:40px;height:120px}</style>\
        <h1>Title</h1><p>plain words</p><button id=\"go\">Go</button><input id=\"q\" value=\"start\"><div id=\"sc\"><div id=\"big\"></div></div>";
    let mut host = host_with(html, false);
    let snapshot = host.accessibility_snapshot();
    assert_eq!(snapshot[0].id, DOCUMENT_ACCESSIBILITY_ID);
    assert_eq!(snapshot[0].role, "Document");
    let heading = snapshot
        .iter()
        .find(|node| node.role == "Heading")
        .expect("heading node");
    assert_eq!(heading.name, "Title");
    assert_eq!(heading.level, Some(1));
    let button = snapshot
        .iter()
        .find(|node| node.role == "Button")
        .expect("button node");
    assert_eq!(button.name, "Go");
    assert!(button.clickable && button.focusable && !button.disabled);
    assert_eq!(button.bounds.width(), 80);
    assert_eq!(button.bounds.height(), 30);
    let textbox = snapshot
        .iter()
        .find(|node| node.role == "TextBox")
        .expect("textbox node");
    assert_eq!(textbox.value.as_deref(), Some("start"));
    assert!(textbox.editable);
    // Text nodes are visible without a laid-out element box.
    let text = snapshot
        .iter()
        .find(|node| node.role == "Text" && node.name == "plain words")
        .expect("text node");
    assert!(text.visible);

    // ACTION_CLICK activates the button and forwards the event to JS.
    let clicks = Rc::new(Cell::new(0usize));
    let go = host.page().dom.get_element_by_id("go").unwrap();
    let counter = clicks.clone();
    host.page_mut()
        .dom
        .add_event_listener(go, "click", false, move |_, _| {
            counter.set(counter.get() + 1)
        });
    let outcome = host
        .accessibility_action(button.id, 16, None, None)
        .unwrap();
    assert!(outcome.handled);
    assert_eq!(outcome.action, "ACTION_CLICK");
    assert_eq!(clicks.get(), 1);

    // ACTION_SET_TEXT edits the text box.
    let outcome = host
        .accessibility_action(textbox.id, 32, Some("typed"), None)
        .unwrap();
    assert!(outcome.handled);
    assert_eq!(outcome.value.as_deref(), Some("typed"));
    let q = host.page().dom.get_element_by_id("q").unwrap();
    assert_eq!(host.page().dom.value(q).as_deref(), Some("typed"));

    // ACTION_FOCUS moves DOM focus; ACTION_CLEAR_FOCUS clears it.
    let outcome = host.accessibility_action(textbox.id, 1, None, None).unwrap();
    assert!(outcome.handled);
    assert_eq!(host.page().dom.active_element(), Some(q));
    let outcome = host.accessibility_action(textbox.id, 2, None, None).unwrap();
    assert!(outcome.handled);
    assert_eq!(host.page().dom.active_element(), None);

    // Scrolling the overflow container moves its scroll offset.
    let sc = host.page().dom.get_element_by_id("sc").unwrap();
    let sc_node = host
        .accessibility_snapshot()
        .into_iter()
        .find(|node| node.node == Some(sc))
        .expect("scroll container");
    let outcome = host.accessibility_action(sc_node.id, 4096, None, None).unwrap();
    assert!(outcome.handled);
    assert_eq!(outcome.scroll, Some((0, 64)));
    assert_eq!(host.page().dom.scroll_offset(sc).1, 64);
    let outcome = host.accessibility_action(sc_node.id, 8192, None, None).unwrap();
    assert!(outcome.handled);
    assert_eq!(outcome.scroll, Some((0, 0)));

    // Unknown ids and actions are refused, and a text control is not scrollable.
    assert_eq!(
        host.accessibility_action(9999, 16, None, None),
        Err(AccessibilityActionError::UnknownNode(9999))
    );
    assert_eq!(
        host.accessibility_action(button.id, 12345, None, None),
        Err(AccessibilityActionError::UnknownAction(12345))
    );
    assert_eq!(
        host.accessibility_action(textbox.id, 4096, None, None),
        Err(AccessibilityActionError::NotScrollable)
    );
    assert_eq!(role_name(jawn_web::Role::CheckBox), "CheckBox");
}

#[test]
fn back_hides_keyboard_pops_history_and_measures_the_display() {
    let html = "<p>history</p>";
    let mut host = host_with(html, true);
    // History with two entries: Back pops to the first and fires popstate.
    host.runtime_mut()
        .eval("history.pushState({n: 1}, '', '/manager/second')")
        .unwrap();
    assert_eq!(host.page().history.length(), 2);
    host.runtime_mut()
        .eval("var pops = 0; window.onpopstate = function () { pops += 1; };")
        .unwrap();

    // A raised keyboard hides first and does not navigate.
    assert_eq!(host.back(true), BackOutcome::HiddenKeyboard);

    let outcome = host.back(false);
    assert_eq!(
        outcome,
        BackOutcome::HistoryBack {
            url: "https://jawnos.test".to_string()
        }
    );
    assert_eq!(host.page().history.length(), 2);
    assert_eq!(host.page().history.index(), 0);
    assert_eq!(
        host.runtime_mut().eval("pops").unwrap().as_f64(),
        Some(1.0),
        "popstate fired once on history back"
    );

    // Nothing left to pop: Back leaves the Activity.
    assert_eq!(host.back(false), BackOutcome::Exit);

    // A page that claims Back through windowFullViewportBack keeps it.
    let mut claimed = host_with("<p>claimed</p>", true);
    claimed
        .runtime_mut()
        .eval("var seen = 0; function windowFullViewportBack() { seen += 1; return true; }")
        .unwrap();
    assert_eq!(claimed.back(false), BackOutcome::PageConsumed);
    assert_eq!(claimed.runtime_mut().eval("seen").unwrap().as_f64(), Some(1.0));

    // Hardware key codes map to engine key names.
    assert_eq!(key_name(KEYCODE_BACK), None, "Back is handled by BackController");
    assert_eq!(key_name(KEYCODE_ENTER), Some("Enter"));
    assert_eq!(key_name(KEYCODE_DEL), Some("Backspace"));
    assert_eq!(key_name(KEYCODE_DPAD_LEFT), Some("ArrowLeft"));
    assert_eq!(key_name(KEYCODE_TAB), Some("Tab"));
    assert_eq!(key_name(999), None);

    // Display metrics: density maps physical pixels to CSS viewport pixels.
    let metrics = DisplayMetrics::new(1080, 2400, 2.625)
        .with_rotation(Rotation::Rotation0)
        .with_insets(84, 0, 48, 0);
    assert_eq!(metrics.viewport_css(), (411, 914));
    assert_eq!(metrics.to_css(525, 1050), (200, 400));
    assert_eq!(metrics.to_physical(200, 400), (525, 1050));
    assert_eq!(metrics.device_pixel_ratio(), 2.625);
    assert_eq!(metrics.orientation(), Orientation::Portrait);
    assert_eq!(metrics.insets_css(), (32, 0, 18, 0));
    assert_eq!(Rotation::from_surface_rotation(3), Rotation::Rotation270);
    assert_eq!(Rotation::from_degrees(90), Rotation::Rotation90);
    assert_eq!(Rotation::from_degrees(450), Rotation::Rotation90);
    assert_eq!(Rotation::Rotation90.degrees(), 90);

    let mut host = host_with("<p>display</p>", false);
    host.set_display_metrics(metrics);
    assert_eq!(host.display_metrics(), metrics);
    assert_eq!((host.width(), host.height()), (411, 914));
    assert_eq!(host.page().viewport(), (411, 914));
}
