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

/// Job 00001038: a 400-row page with an open `position: fixed` menu layer
/// holding rows, so a row can be appended inside it.
fn fixed_menu_page() -> String {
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
        "<div id=\"menu\" style=\"position:fixed;left:10px;top:10px;width:300px;height:200px;z-index:9999\">\
         <div id=\"item-0\" style=\"height:20px\">item 0</div></div>",
    );
    html.push_str("</body></html>");
    html
}

#[test]
fn showing_a_hidden_out_of_flow_layer_skips_the_full_layout_walk() {
    let mut page = Page::parse(&fixed_layer_page());
    let layer = page.dom.get_element_by_id("layer").expect("layer");
    let hidden_style = "position:fixed;left:0;top:0;width:1366px;height:738px;z-index:9999;display:none";
    page.dom.set_attribute(layer, "style", hidden_style).expect("hide layer");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    assert_eq!(cache.rebuild_count(), 1, "the first paint lays the page out once");
    {
        let scene = cache.scene(&mut page, WIDTH, HEIGHT);
        assert!(
            !scene.nodes().any(|(_, node)| matches!(
                &node.paint,
                jawn_ui::Paint::Text { text, .. } if text.contains("screensaver")
            )),
            "the hidden layer is not painted"
        );
    }

    let shown_style = "position:fixed;left:0;top:0;width:1366px;height:738px;z-index:9999;display:block";
    page.dom.set_attribute(layer, "style", shown_style).expect("show layer");
    let start = Instant::now();
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let prepaint_us = start.elapsed().as_micros() as u64;
    assert!(prepared.is_some(), "showing the layer changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "showing a fixed out-of-flow layer must not relayout the page"
    );
    let scene = cache.scene(&mut page, WIDTH, HEIGHT);
    assert!(
        scene.nodes().any(|(_, node)| matches!(
            &node.paint,
            jawn_ui::Paint::Text { text, .. } if text.contains("screensaver")
        )),
        "the shown layer's paints are in the retained scene"
    );
    eprintln!(
        "job 00001038 shown fixed layer: rebuild_us={rebuild_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );
    assert!(
        prepaint_us * 3 < rebuild_us,
        "showing the fixed layer ({prepaint_us} us) is not a cheap patch against a {rebuild_us} us full rebuild"
    );
}

#[test]
fn adding_a_row_inside_an_open_fixed_layer_skips_the_full_layout_walk() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&fixed_menu_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page("https://box.jawnos.test/manager", &mut *runtime, &policy, 1_000_000_000_000)
        .expect("page runs");

    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    assert_eq!(cache.rebuild_count(), 1);

    let _ = page.eval_with_dom(
        &mut *runtime,
        "document.getElementById('menu').innerHTML += '<div id=\"item-1\" style=\"height:20px\">item 1</div>'; 'ok'",
    );
    let start = Instant::now();
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let prepaint_us = start.elapsed().as_micros() as u64;
    assert!(prepared.is_some(), "adding a row changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "adding a row inside an open fixed layer must not relayout the page"
    );
    let scene = cache.scene(&mut page, WIDTH, HEIGHT);
    let item_words = scene
        .nodes()
        .filter(|(_, node)| matches!(&node.paint, jawn_ui::Paint::Text { text, .. } if text == "item"))
        .count();
    assert!(
        item_words >= 2,
        "both menu rows are painted in the retained scene (got {item_words} 'item' word nodes)"
    );
    eprintln!(
        "job 00001038 in-layer row add: rebuild_us={rebuild_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );
    assert!(
        prepaint_us * 3 < rebuild_us,
        "the in-layer relayout ({prepaint_us} us) is not a cheap patch against a {rebuild_us} us full rebuild"
    );
}

/// Job 00001038: an `position: absolute` menu inside a `position: relative`
/// host (a real containing block, not the viewport).
fn absolute_menu_page() -> String {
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
        "<div id=\"host\" style=\"position:relative;margin-left:20px;width:500px;height:300px\">\
         <div id=\"amenu\" style=\"position:absolute;left:10px;top:10px;width:300px;height:200px;z-index:9999\">\
         <div id=\"aitem-0\" style=\"height:20px\">aitem 0</div></div></div>",
    );
    html.push_str("</body></html>");
    html
}

#[test]
fn adding_a_row_inside_an_open_absolute_layer_skips_the_full_layout_walk() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&absolute_menu_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page("https://box.jawnos.test/manager", &mut *runtime, &policy, 1_000_000_000_000)
        .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    assert_eq!(cache.rebuild_count(), 1);

    let _ = page.eval_with_dom(
        &mut *runtime,
        "document.getElementById('amenu').innerHTML += '<div id=\"aitem-1\" style=\"height:20px\">aitem 1</div>'; 'ok'",
    );
    let start = Instant::now();
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let prepaint_us = start.elapsed().as_micros() as u64;
    assert!(prepared.is_some(), "adding a row changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "adding a row inside an open absolute layer must not relayout the page"
    );
    let scene = cache.scene(&mut page, WIDTH, HEIGHT);
    let aitem_words = scene
        .nodes()
        .filter(|(_, node)| matches!(&node.paint, jawn_ui::Paint::Text { text, .. } if text == "aitem"))
        .count();
    assert!(aitem_words >= 2, "both absolute-layer rows painted (got {aitem_words})");
    eprintln!(
        "job 00001038 absolute in-layer row add: rebuild_us={rebuild_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );
    assert!(
        prepaint_us * 3 < rebuild_us,
        "the absolute in-layer relayout ({prepaint_us} us) is not a cheap patch against a {rebuild_us} us full rebuild"
    );
}

fn hidden_in_flow_page() -> String {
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
    html.push_str("<div id=\"hid\" style=\"display:none\"><div id=\"hid-0\">hidden row</div></div>");
    html.push_str("</body></html>");
    html
}

#[test]
fn in_flow_changes_inside_a_hidden_subtree_skip_the_rebuild() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&hidden_in_flow_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page("https://box.jawnos.test/manager", &mut *runtime, &policy, 1_000_000_000_000)
        .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    assert_eq!(cache.rebuild_count(), 1);

    let _ = page.eval_with_dom(
        &mut *runtime,
        "document.getElementById('hid').innerHTML += '<div id=\"hid-1\">hidden two</div>'; 'ok'",
    );
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    assert!(
        prepared.is_none(),
        "editing a display:none in-flow subtree changes nothing painted"
    );
    assert_eq!(
        cache.rebuild_count(),
        1,
        "an in-flow change inside a hidden subtree must not relayout the page"
    );
    eprintln!(
        "job 00001038 hidden in-flow subtree edit: rebuilds={}",
        cache.rebuild_count()
    );
}

#[test]
fn adding_a_visible_in_flow_row_reuses_clean_children() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&hidden_in_flow_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page("https://box.jawnos.test/manager", &mut *runtime, &policy, 1_000_000_000_000)
        .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    assert_eq!(cache.rebuild_count(), 1);

    let _ = page.eval_with_dom(
        &mut *runtime,
        "var d = document.createElement('div'); d.id = 'extra'; d.textContent = 'extra row here'; document.body.appendChild(d); 'ok'",
    );
    let start = Instant::now();
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let prepaint_us = start.elapsed().as_micros() as u64;
    assert!(prepared.is_some(), "adding a visible row changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "adding a visible in-flow row must reuse clean children instead of a full rebuild"
    );
    let scene = cache.scene(&mut page, WIDTH, HEIGHT);
    let extra_words = scene
        .nodes()
        .filter(|(_, node)| matches!(&node.paint, jawn_ui::Paint::Text { text, .. } if text == "extra"))
        .count();
    assert!(extra_words >= 1, "the added row is painted in the scene");
    eprintln!(
        "job 00001038 visible in-flow row add: rebuild_us={rebuild_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );
    assert!(
        prepaint_us * 3 < rebuild_us,
        "the incremental in-flow relayout ({prepaint_us} us) is not a cheap patch against a {rebuild_us} us full rebuild"
    );
}

#[test]
fn incremental_in_flow_scene_and_boxes_match_a_full_rebuild() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&hidden_in_flow_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page("https://box.jawnos.test/manager", &mut *runtime, &policy, 1_000_000_000_000)
        .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);

    let _ = page.eval_with_dom(
        &mut *runtime,
        "var d = document.createElement('div'); d.id = 'extra'; d.textContent = 'extra row here'; document.body.appendChild(d); 'ok'",
    );
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    assert!(prepared.is_some());
    assert_eq!(cache.rebuild_count(), 1, "the incremental path ran");
    let incremental_nodes: Vec<jawn_ui::Node> = cache
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    let (_doc, incremental_boxes) = page.input_snapshot(WIDTH, HEIGHT);

    let mut fresh = SceneCache::new();
    let mut fresh_frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    fresh.paint_frame(&mut page, WIDTH, HEIGHT, &mut fresh_frame);
    let full_nodes: Vec<jawn_ui::Node> = fresh
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    let (_doc2, full_boxes) = page.input_snapshot(WIDTH, HEIGHT);

    assert_eq!(
        incremental_nodes, full_nodes,
        "the incremental scene matches a full rebuild node for node"
    );
    assert_eq!(
        incremental_boxes, full_boxes,
        "the incremental layout records the same element boxes as a full rebuild"
    );
}
