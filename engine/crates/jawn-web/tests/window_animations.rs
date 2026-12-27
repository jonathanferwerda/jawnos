//! Window effect animations from the real Manager stylesheet: every
//! `@keyframes` motion the Manager declares parses, the `.wind.jawnos_effect_*`
//! classes compute their animation, the transform/opacity renders around
//! `transform-origin`, and `animationend` fires once the motion lands —
//! matching Qt WebEngine and Chromium for `public/js/manager/windows/`.

use std::sync::{Arc, Mutex};

use jawn_web::{compute_style, ComputedStyle, Element, NullRuntime, Page, StyleSheet};

fn manager_css() -> String {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../public/css/manager.css");
    std::fs::read_to_string(&path).expect("read public/css/manager.css")
}

fn element_with_class(class: &str) -> Element {
    let mut element = Element::new("div");
    element.attrs = vec![("class".to_string(), class.to_string())];
    element
}

/// The computed style of `class` under a body at the given Window Effects
/// level (the body rule sets `--je-time` and the motion amplitudes).
fn style_at_level(sheet: &StyleSheet, class: &str, level: &str) -> ComputedStyle {
    let html = Element::new("html");
    let mut body = Element::new("body");
    body.attrs = vec![("data-window-effects".to_string(), level.to_string())];
    let body_style = compute_style(&body, &[&html], &ComputedStyle::initial(), sheet);
    compute_style(
        &element_with_class(class),
        &[&html, &body],
        &body_style,
        sheet,
    )
}

#[test]
fn manager_css_declares_every_window_effect_keyframe_and_animation() {
    let css = manager_css();
    let sheet = StyleSheet::parse(&css);
    let names: Vec<&str> = sheet.keyframes.iter().map(|rule| rule.name.as_str()).collect();
    for expected in [
        "jawnos_window_stretch",
        "jawnos_window_bounce_in",
        "jawnos_window_bounce_out",
        "jawnos_window_lock",
        "jawnos_window_snap",
        "jawnos_window_jiggle",
        "jawnos_window_travel",
        "jawnos_window_into_control",
        "jawnos_window_from_control",
        "jawnos_window_close_fade",
        "jawnos_window_close_crumble",
        "jawnos_window_close_burst",
        "jawnos_window_shard",
        "jawnos_window_shard_burst",
        "jawnos_window_flash",
    ] {
        assert!(
            names.contains(&expected),
            "{expected} missing from manager.css keyframes"
        );
    }
    let cases = [
        ("jawnos_effect_stretch", "jawnos_window_stretch", 300),
        ("jawnos_effect_in", "jawnos_window_bounce_in", 320),
        ("jawnos_effect_out", "jawnos_window_bounce_out", 190),
        ("jawnos_effect_lock", "jawnos_window_lock", 260),
        ("jawnos_effect_snap", "jawnos_window_snap", 280),
        ("jawnos_effect_jiggle", "jawnos_window_jiggle", 240),
        ("jawnos_effect_travel", "jawnos_window_travel", 320),
        ("jawnos_effect_close_fade", "jawnos_window_close_fade", 110),
        (
            "jawnos_effect_close_crumble",
            "jawnos_window_close_crumble",
            170,
        ),
        (
            "jawnos_effect_close_burst",
            "jawnos_window_close_burst",
            170,
        ),
    ];
    for (class, keyframe, ms) in cases {
        let style = style_at_level(&sheet, &format!("wind {class}"), "medium");
        assert_eq!(style.animation_count, 1, "{class} has one animation");
        let animation = style.animations[0];
        assert_eq!(animation.name.as_str(), keyframe, "{class} names {keyframe}");
        assert_eq!(animation.duration_ms, ms, "{class} duration in ms");
        assert!(names.contains(&keyframe));
    }
    // The level scales the motion timing and amplitude: maximum is 1.2x time.
    let maximum = style_at_level(&sheet, "wind jawnos_effect_in", "maximum");
    assert_eq!(maximum.animations[0].duration_ms, 384);
    let light = style_at_level(&sheet, "wind jawnos_effect_in", "light");
    assert_eq!(light.animations[0].duration_ms, 272, "320ms * 0.85");
}

#[test]
fn manager_css_declares_dock_tuck_transitions() {
    use jawn_web::{TransitionProperty, TransitionSpec};

    let css = manager_css();
    let sheet = StyleSheet::parse(&css);
    let html = Element::new("html");
    let html_style = compute_style(&html, &[], &ComputedStyle::initial(), &sheet);
    let mut body = Element::new("body");
    body.attrs = vec![
        ("class".to_string(), "jawnos_shell_ready".to_string()),
        ("data-window-effects".to_string(), "maximum".to_string()),
    ];
    let body_style = compute_style(&body, &[&html], &html_style, &sheet);
    let mut home = Element::new("div");
    home.attrs = vec![
        ("id".to_string(), "pseudonym_home".to_string()),
        ("class".to_string(), "theme_surface jawnos_bar jawnos_dock".to_string()),
        ("position".to_string(), "bottom".to_string()),
    ];
    let home_style = compute_style(&home, &[&html, &body], &body_style, &sheet);
    let specs: Vec<TransitionSpec> = home_style.transitions[..home_style.transition_count as usize]
        .to_vec();
    assert!(
        specs.iter().any(|spec| spec.property == TransitionProperty::Bottom
            && spec.duration_ms == 240),
        "position:bottom dock transitions its bottom edge at the maximum level: {specs:?}"
    );
    let mut bar = Element::new("span");
    bar.attrs = vec![("id".to_string(), "pseudonym_bar".to_string())];
    let bar_style = compute_style(&bar, &[&html, &body, &home], &home_style, &sheet);
    let mut face = Element::new("img");
    face.attrs = vec![(
        "class".to_string(),
        "ps bar pseudonym keyboard hover theme_surface".to_string(),
    )];
    let face_style = compute_style(
        &face,
        &[&html, &body, &home, &bar],
        &bar_style,
        &sheet,
    );
    let face_specs: Vec<TransitionSpec> =
        face_style.transitions[..face_style.transition_count as usize].to_vec();
    assert!(
        face_specs
            .iter()
            .any(|spec| spec.property == TransitionProperty::Transform && spec.duration_ms == 240),
        "a dock face transitions its transform: {face_specs:?}"
    );
    assert!(
        face_specs
            .iter()
            .any(|spec| spec.property == TransitionProperty::Opacity && spec.duration_ms == 240),
        "a dock face transitions its opacity: {face_specs:?}"
    );
}

#[test]
fn real_dock_bottom_transition_renders_midway() {
    let css = manager_css();
    let html = format!(
        "<html><head><style>{css}</style></head>\
         <body class=\"jawnos_shell_ready\" data-window-effects=\"maximum\" \
           style=\"margin:0;width:200px;height:200px\">\
         <div id=\"pseudonym_home\" class=\"theme_surface jawnos_bar jawnos_dock\" \
           position=\"bottom\" \
           style=\"position:fixed;left:0px;bottom:0px;width:100px;height:40px !important;padding:0px !important;border:0px !important;transition:bottom 240ms linear !important;background:#ff0000\">\
         </div></body></html>"
    );
    let mut page = Page::parse(&html);
    page.set_clock_fixed_ms(Some(5000));
    let red = jawn_ui::Color::rgba(255, 0, 0, 255);
    let span = |frame: &jawn_ui::FrameBuffer| -> (i32, i32) {
        let mut lo = 9999;
        let mut hi = -1;
        for y in 0..200 {
            if frame.pixel(10, y) == red {
                lo = lo.min(y);
                hi = hi.max(y);
            }
        }
        (lo, hi)
    };
    let baseline = page.frame(200, 200);
    assert_eq!(span(&baseline), (160, 199), "baseline dock sits at bottom 0");
    let home = page.dom.get_element_by_id("pseudonym_home").unwrap();
    page.dom
        .set_attribute(
            home,
            "style",
            "position:fixed;left:0px;bottom:-40px;width:100px;height:40px !important;padding:0px !important;border:0px !important;transition:bottom 240ms linear !important;background:#ff0000",
        )
        .unwrap();
    let _ = page.frame(200, 200);
    page.set_clock_fixed_ms(Some(5120));
    let midway = page.frame(200, 200);
    assert_eq!(
        span(&midway),
        (180, 199),
        "halfway through a 240ms bottom transition the dock is at -20px"
    );
    page.set_clock_fixed_ms(Some(6000));
    let done = page.frame(200, 200);
    assert_eq!(span(&done), (9999, -1), "the tuck finishes below the viewport");
}

#[test]
fn real_window_bounce_in_renders_and_fires_animationend() {
    let css = manager_css();
    let html = format!(
        "<html><head><style>{css}</style></head>\
         <body data-window-effects=\"medium\" style=\"margin:0;width:220px;height:160px\">\
         <div id=\"w\" class=\"wind\" \
           style=\"position:fixed;left:10px;top:10px;width:100px;height:60px;background:#ff0000\">\
         </div></body></html>"
    );
    let mut page = Page::parse(&html);
    page.set_clock_fixed_ms(Some(5000));
    let window = page.dom.get_element_by_id("w").unwrap();
    let ends = Arc::new(Mutex::new(0usize));
    let ends_clone = Arc::clone(&ends);
    page.dom
        .add_event_listener(window, "animationend", false, move |_, _| {
            *ends_clone.lock().unwrap() += 1;
        });
    let red = jawn_ui::Color::rgba(255, 0, 0, 255);

    // Rest: the full 100x60 box paints at 10,10.
    let frame = page.frame(220, 160);
    assert_eq!(frame.pixel(12, 30), red);
    assert_eq!(frame.pixel(60, 46), red);

    // Add the bounce-in class: frame 0 scales to .9 x .92 around 50% 60%
    // (the origin at 60,46), so the left edge moves from x=10 to x=15.
    page.dom
        .set_attribute(window, "class", "wind jawnos_effect_in")
        .unwrap();
    let frame = page.frame(220, 160);
    assert_ne!(
        frame.pixel(12, 30),
        red,
        "the opening frame is scaled away from the old corner"
    );
    assert_eq!(
        frame.pixel(60, 46),
        red,
        "the transform origin stays painted"
    );

    // 320ms later the motion has landed: animationend fires once and the
    // unfilled animation releases the override so the full box is back.
    page.advance_clock_ms(320);
    let mut runtime = NullRuntime;
    page.pump_async_at(&mut runtime, 4096, 5320).unwrap();
    assert_eq!(*ends.lock().unwrap(), 1, "animationend fired once");
    page.pump_async_at(&mut runtime, 4096, 5340).unwrap();
    assert_eq!(*ends.lock().unwrap(), 1, "animationend is not repeated");
    let frame = page.frame(220, 160);
    assert_eq!(frame.pixel(12, 30), red, "the landed window fills its box");

    // A fresh class add plays the motion again from the first frame.
    page.dom
        .set_attribute(window, "class", "wind")
        .unwrap();
    let _ = page.frame(220, 160);
    page.dom
        .set_attribute(window, "class", "wind jawnos_effect_in")
        .unwrap();
    let frame = page.frame(220, 160);
    assert_ne!(
        frame.pixel(12, 30),
        red,
        "a re-added class restarts the opening motion"
    );
}

#[test]
fn reduced_motion_shortens_window_effects_to_one_millisecond() {
    let css = manager_css();
    let mut sheet = StyleSheet::parse(&css);
    sheet.set_reduced_motion(true);
    let filtered = sheet.for_viewport(1280, 800);
    let html = Element::new("html");
    let mut body = Element::new("body");
    body.attrs = vec![("data-window-effects".to_string(), "medium".to_string())];
    let body_style = compute_style(&body, &[&html], &ComputedStyle::initial(), &filtered);
    let style = compute_style(
        &element_with_class("wind jawnos_effect_in"),
        &[&html, &body],
        &body_style,
        &filtered,
    );
    assert_eq!(style.animation_count, 1);
    assert_eq!(
        style.animations[0].duration_ms, 1,
        "manager.css @media (prefers-reduced-motion: reduce) sets 1ms"
    );

    let html = format!(
        "<html><head><style>{css}</style></head>\
         <body data-window-effects=\"medium\" style=\"margin:0;width:220px;height:160px\">\
         <div id=\"w\" class=\"wind\" \
           style=\"position:fixed;left:10px;top:10px;width:100px;height:60px;background:#ff0000\">\
         </div></body></html>"
    );
    let mut page = Page::parse(&html);
    page.set_prefers_reduced_motion(true);
    assert!(page.prefers_reduced_motion());
    page.set_clock_fixed_ms(Some(5000));
    let window = page.dom.get_element_by_id("w").unwrap();
    let red = jawn_ui::Color::rgba(255, 0, 0, 255);
    page.dom
        .set_attribute(window, "class", "wind jawnos_effect_in")
        .unwrap();
    let frame = page.frame(220, 160);
    assert_ne!(
        frame.pixel(12, 30),
        red,
        "frame 0 still shows the start keyframe"
    );
    page.advance_clock_ms(2);
    let frame = page.frame(220, 160);
    assert_eq!(
        frame.pixel(12, 30),
        red,
        "the 1ms reduced-motion motion has finished by 2ms"
    );
}
