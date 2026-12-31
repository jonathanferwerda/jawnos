//! Job 00000981: the first mousemove after idle dismisses the padlock
//! screensaver. `public/js/screensaver.js` `hide()` clears the canvas and leaves
//! the layer laid out (`pointer-events:none`, no background), so the hide is a
//! canvas-only change: the host patches the retained scene in place instead of
//! relaying out the whole page (previously `display:none` + `canvas.width`
//! reassignment bumped the DOM revision and cost ~42 ms of layout + 43 ms of
//! dispatch on the box).
//!
//! The page mirrors the live Manager Locked page: 400 styled rows plus the
//! full-screen padlock layer (a 2d canvas) with the document `mousemove`
//! listener that hides it on the first input.
#![cfg(feature = "jawnjs")]

use jawn_web::{select_runtime, Page, PagePolicy, SceneCache};
use std::time::Instant;

const WIDTH: i32 = 1366;
const HEIGHT: i32 = 738;

fn locked_manager_page() -> String {
    let mut css = String::from("<style>body{margin:0} div{display:block;height:20px}");
    for i in 0..400 {
        css.push_str(&format!(
            ".card-{i}{{color:#{0:02x}{1:02x}{2:02x};padding:{3}px}} #row-{i}{{margin-top:{4}px}}",
            i % 255,
            (i * 7) % 255,
            (i * 13) % 255,
            i % 5,
            i % 3
        ));
    }
    css.push_str("</style>");
    let mut html = String::from("<html><head>");
    html.push_str(&css);
    html.push_str("</head><body>");
    for i in 0..400 {
        html.push_str(&format!(
            "<div id=\"row-{i}\" class=\"card-{c}\">row {i} text here</div>",
            c = i % 50
        ));
    }
    html.push_str(
        "<div id=\"padlock\" class=\"padlock_frame\">\
         <div id=\"layer\" style=\"position:fixed;left:0;top:0;width:1366px;height:738px;z-index:9999;pointer-events:none\">\
         <canvas id=\"saver\" width=\"1366\" height=\"738\"></canvas>\
         </div></div>",
    );
    html.push_str(r#"<script>
  (function () {
    var canvas = document.getElementById('saver');
    var ctx = (canvas && canvas.getContext) ? canvas.getContext('2d') : null;
    var active = true;
    function show() {
      active = true;
      if (ctx) {
        ctx.fillStyle = '#08080d';
        ctx.fillRect(0, 0, canvas.width, canvas.height);
      }
    }
    function hide() {
      active = false;
      // public/js/screensaver.js hide(): clears the canvas and leaves the layer
      // laid out (pointer-events:none), so dismissing is a canvas-only change.
      if (ctx) { ctx.clearRect(0, 0, canvas.width, canvas.height); }
    }
    document.addEventListener('mousemove', function onInput() {
      if (active) { hide(); }
    }, { passive: true });
    show();
  })();
</script>"#);
    html.push_str("</body></html>");
    html
}

#[test]
fn screensaver_hide_does_not_relayout_the_page() {
    let mut page = Page::parse(&locked_manager_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        1_000_000_000_000,
    )
    .expect("page runs");

    let (_document, boxes) = page.input_snapshot(WIDTH, HEIGHT);
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    let rebuilds_shown = cache.rebuild_count();
    assert_eq!(rebuilds_shown, 1, "the first paint lays the page out once");

    // The first mousemove after idle: screensaver onInput -> hide().
    let revision_before = page.dom.revision();
    let start = Instant::now();
    let handled = page.handle_input_to_js(
        &mut *runtime,
        boxes.as_slice(),
        &jawn_ui::InputEvent::pointer_move(10, 10),
    );
    let dispatch_us = start.elapsed().as_micros() as u64;
    assert!(handled, "the screensaver listener handled the mousemove");
    assert_eq!(
        page.dom.revision(),
        revision_before,
        "the hide must not mutate the DOM (a mutation relayouts the page)"
    );

    // The hide is a canvas-only change: the retained scene is patched in place.
    let start = Instant::now();
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let prepaint_us = start.elapsed().as_micros() as u64;
    assert!(prepared.is_some(), "the cleared canvas changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        rebuilds_shown,
        "hiding the screensaver layer must not relayout the page"
    );

    // flushCanvas(): reassigning the current canvas size clears the backing
    // store without touching the DOM attribute, so it stays canvas-only too.
    let revision_before = page.dom.revision();
    let _ = page.eval_with_dom(
        &mut *runtime,
        "var c = document.getElementById('saver'); c.width = c.width; c.height = c.height; 'ok'",
    );
    assert_eq!(
        page.dom.revision(),
        revision_before,
        "a same-size canvas reassignment must not mutate the DOM"
    );
    let start = Instant::now();
    let _ = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let flush_us = start.elapsed().as_micros() as u64;
    assert_eq!(
        cache.rebuild_count(),
        rebuilds_shown,
        "reassigning the same canvas size must not relayout the page"
    );

    eprintln!(
        "job 00000981 screensaver hide: rebuild_us={rebuild_us} dispatch_us={dispatch_us} prepaint_us={prepaint_us} flush_us={flush_us} rebuilds={}",
        cache.rebuild_count()
    );
    assert!(
        prepaint_us * 3 < rebuild_us,
        "the hide prepaint ({prepaint_us} us) is not a canvas-only patch against a {rebuild_us} us full rebuild"
    );
}

/// Job 00001001: a 400-row page plus a full-screen out-of-flow (`position:
/// fixed`) layer — the shape of a Manager overlay/menu.
fn fixed_layer_page() -> String {
    let mut html = String::from(
        "<html><head><style>body{margin:0} div{display:block;height:20px}</style></head><body>",
    );
    for i in 0..400 {
        html.push_str(&format!(
            "<div id=\"row-{i}\" style=\"color:#{c:02x}{d:02x}{e:02x}\">row {i} text here</div>",
            c = i % 255,
            d = (i * 7) % 255,
            e = (i * 13) % 255
        ));
    }
    html.push_str(
        "<div id=\"layer\" style=\"position:fixed;left:0;top:0;width:1366px;height:738px;z-index:9999;display:block\">screensaver layer</div>",
    );
    html.push_str("</body></html>");
    html
}

/// Job 00001001: hiding an out-of-flow layer is an incremental SceneCache
/// patch — the retained scene drops the layer's paints and reuses the rest of
/// the laid-out page instead of paying a full layout walk.
#[test]
fn hiding_an_out_of_flow_layer_skips_the_full_layout_walk() {
    let mut page = Page::parse(&fixed_layer_page());
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    assert_eq!(cache.rebuild_count(), 1, "the first paint lays the page out once");
    {
        let scene = cache.scene(&mut page, WIDTH, HEIGHT);
        assert!(
            scene.nodes().any(|(_, node)| matches!(
                &node.paint,
                jawn_ui::Paint::Text { text, .. } if text.contains("screensaver")
            )),
            "the visible layer is painted before it is hidden"
        );
    }

    let layer = page.dom.get_element_by_id("layer").expect("layer");
    page.dom
        .set_attribute(
            layer,
            "style",
            "position:fixed;left:0;top:0;width:1366px;height:738px;z-index:9999;display:none",
        )
        .expect("hide layer");

    let start = Instant::now();
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let prepaint_us = start.elapsed().as_micros() as u64;
    assert!(prepared.is_some(), "hiding the layer changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "hiding an out-of-flow layer must not relayout the page"
    );
    let scene = cache.scene(&mut page, WIDTH, HEIGHT);
    assert!(
        !scene.nodes().any(|(_, node)| matches!(
            &node.paint,
            jawn_ui::Paint::Text { text, .. } if text.contains("screensaver")
        )),
        "the hidden layer's paints were dropped from the retained scene"
    );
    eprintln!(
        "job 00001001 hidden out-of-flow layer: rebuild_us={rebuild_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );
    assert!(
        prepaint_us * 3 < rebuild_us,
        "the hidden-layer patch ({prepaint_us} us) is not a cheap patch against a {rebuild_us} us full rebuild"
    );
}
