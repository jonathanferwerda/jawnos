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

/// A second full-rebuild sample taken after the patch, so a load spike on the
/// baseline sample cannot flake a patch/rebuild timing ratio (job 00000981).
fn fair_rebuild_us(page: &mut Page, baseline_us: u64) -> u64 {
    let mut fresh = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let start = Instant::now();
    fresh.paint_frame(page, WIDTH, HEIGHT, &mut frame);
    baseline_us.max(start.elapsed().as_micros() as u64)
}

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
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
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
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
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
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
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
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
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

    let mut prepaint_us = u64::MAX;
    for i in 1..=3 {
        let _ = page.eval_with_dom(
            &mut *runtime,
            &format!("document.getElementById('amenu').innerHTML += '<div id=\"aitem-{i}\" style=\"height:20px\">aitem {i}</div>'; 'ok'"),
        );
        let start = Instant::now();
        let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
        let us = start.elapsed().as_micros() as u64;
        if us < prepaint_us {
            prepaint_us = us;
        }
        assert!(prepared.is_some(), "adding a row changed the frame (row {i})");
        assert_eq!(
            cache.rebuild_count(),
            1,
            "adding a row inside an open absolute layer must not relayout the page"
        );
    }
    let scene = cache.scene(&mut page, WIDTH, HEIGHT);
    let aitem_words = scene
        .nodes()
        .filter(|(_, node)| matches!(&node.paint, jawn_ui::Paint::Text { text, .. } if text == "aitem"))
        .count();
    assert!(aitem_words >= 4, "all absolute-layer rows painted (got {aitem_words})");
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
    eprintln!(
        "job 00001038 absolute in-layer row add: rebuild_us={rebuild_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );
    assert!(
        prepaint_us * 3 < rebuild_us,
        "the absolute in-layer relayout ({prepaint_us} us) is not a cheap patch against a {rebuild_us} us full rebuild"
    );
}

/// Job 00001038: showing a hidden `position: absolute` layer whose containing
/// block is a positioned ancestor (the relative `#host`, not the viewport)
/// lays out just that layer against the ancestor's content box.
#[test]
fn showing_a_hidden_absolute_layer_under_a_positioned_ancestor_skips_the_full_layout_walk() {
    let mut page = Page::parse(&absolute_menu_page());
    let amenu = page.dom.get_element_by_id("amenu").expect("amenu");
    let hidden_style = "position:absolute;left:10px;top:10px;width:300px;height:200px;z-index:9999;display:none";
    page.dom
        .set_attribute(amenu, "style", hidden_style)
        .expect("hide menu");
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
                jawn_ui::Paint::Text { text, .. } if text.contains("aitem")
            )),
            "the hidden absolute menu is not painted"
        );
    }

    let shown_style =
        "position:absolute;left:10px;top:10px;width:300px;height:200px;z-index:9999;display:block";
    let mut prepaint_us = u64::MAX;
    for cycle in 0..3 {
        if cycle > 0 {
            page.dom
                .set_attribute(amenu, "style", hidden_style)
                .expect("hide menu again");
            let hidden = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
            assert!(hidden.is_some(), "hiding the menu again changed the frame");
        }
        page.dom
            .set_attribute(amenu, "style", shown_style)
            .expect("show menu");
        let start = Instant::now();
        let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
        let us = start.elapsed().as_micros() as u64;
        if us < prepaint_us {
            prepaint_us = us;
        }
        assert!(
            prepared.is_some(),
            "showing the menu changed the frame (cycle {cycle})"
        );
        assert_eq!(
            cache.rebuild_count(),
            1,
            "showing an absolute layer under a positioned ancestor must not relayout the page"
        );
    }
    let scene = cache.scene(&mut page, WIDTH, HEIGHT);
    let item = scene
        .nodes()
        .find(|(_, node)| {
            matches!(&node.paint, jawn_ui::Paint::Text { text, .. } if text.contains("aitem"))
        })
        .map(|(_, node)| node.clone());
    let item = item.expect("the shown absolute layer's paints are in the retained scene");
    assert!(
        item.bounds.x >= 30 && item.bounds.x < 200,
        "the absolute layer is laid out against the relative host's content box (x=20 + left:10), got x={}",
        item.bounds.x
    );
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
    eprintln!(
        "job 00001038 shown absolute layer under positioned ancestor: rebuild_us={rebuild_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );
    assert!(
        prepaint_us * 3 < rebuild_us,
        "showing the absolute layer ({prepaint_us} us) is not a cheap patch against a {rebuild_us} us full rebuild"
    );
}

/// Job 00001038: a clean in-flow child that carries an out-of-flow positioned
/// descendant (an absolute menu inside a `position: relative` panel) is cached
/// and reused with the descendant's record shifted, instead of relaying out
/// that child.
fn positioned_child_page() -> String {
    String::from(
        "<html><head><style>body{margin:0}</style></head><body>\
         <div id=\"a\" style=\"display:block\">alpha</div>\
         <div id=\"panel\" style=\"display:block;position:relative;left:10px;top:0;width:300px;height:100px\">\
         <div id=\"menu\" style=\"display:block;position:absolute;left:5px;top:15px;width:100px;height:50px;z-index:9999\">menutext</div>\
         paneltext</div></body></html>",
    )
}

fn menu_text_bounds(cache: &mut SceneCache, page: &mut Page) -> Option<(i32, i32)> {
    let scene = cache.scene(page, WIDTH, HEIGHT);
    scene.nodes().find_map(|(_, node)| match &node.paint {
        jawn_ui::Paint::Text { text, .. } if text.contains("menutext") => {
            Some((node.bounds.x, node.bounds.y))
        }
        _ => None,
    })
}

#[test]
fn in_flow_change_reuses_a_clean_child_carrying_a_positioned_descendant() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&positioned_child_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        1_000_000_000_000,
    )
    .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    assert_eq!(cache.rebuild_count(), 1);
    let before = menu_text_bounds(&mut cache, &mut page).expect("menutext before");
    assert!(
        before.0 >= 15,
        "menu text laid out inside the relative panel (x=10 relative + left:5), got x={}",
        before.0
    );

    let _ = page.eval_with_dom(
        &mut *runtime,
        "document.getElementById('a').innerHTML += '<div style=\"height:30px\">more</div>'; 'ok'",
    );
    let start = Instant::now();
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let prepaint_us = start.elapsed().as_micros() as u64;
    assert!(prepared.is_some(), "the added row changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "an in-flow change must reuse a clean child carrying a positioned descendant"
    );
    let after = menu_text_bounds(&mut cache, &mut page).expect("menutext after");
    assert!(
        after.1 > before.1,
        "the positioned descendant moved down with its host (before y={}, after y={})",
        before.1,
        after.1
    );

    // The restored positioned record must let the SceneCache still hide the
    // menu layer incrementally after the reuse.
    let menu = page.dom.get_element_by_id("menu").expect("menu");
    page.dom
        .set_attribute(
            menu,
            "style",
            "position:absolute;left:5px;top:15px;width:100px;height:50px;z-index:9999;display:none",
        )
        .expect("hide menu");
    let hidden = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    assert!(hidden.is_some(), "hiding the menu changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "hiding the reused positioned descendant skips the full relayout"
    );
    assert!(
        menu_text_bounds(&mut cache, &mut page).is_none(),
        "the hidden menu layer is dropped from the retained scene"
    );
    eprintln!(
        "job 00001038 reused positioned-descendant child: rebuild_us={rebuild_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );

    // A full rebuild agrees with the reused child's scene.
    let mut fresh = SceneCache::new();
    let mut fresh_frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    fresh.paint_frame(&mut page, WIDTH, HEIGHT, &mut fresh_frame);
    let incremental: Vec<jawn_ui::Node> = cache
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    let full: Vec<jawn_ui::Node> = fresh
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    assert_eq!(
        incremental, full,
        "the reused child and a full rebuild paint the same scene"
    );
}

/// Job 00000981: the real `public/js/screensaver.js` on a Locked Manager page.
/// The screensaver's own input listener runs on every mousemove; this page and
/// the test drive the real show/hide path so the first-mousemove dispatch cost
/// is measured against the full page layout.
fn locked_screensaver_page() -> String {
    let saver = include_str!("../../../../public/js/screensaver.js");
    let mut html = String::from(
        "<html><head><style>body{margin:0} div{display:block;height:20px} canvas{display:block}</style></head><body>",
    );
    for i in 0..400 {
        html.push_str(&format!(
            "<div id=\"row-{i}\" class=\"card-{c}\">row {i} text here</div>",
            c = i % 50
        ));
    }
    html.push_str(
        "<div id=\"locked_screen\"><div id=\"padlock\" class=\"padlock_frame\">\
         <div id=\"layer\" class=\"padlock_screensaver\" data-style=\"cartoon\"\
         style=\"position:fixed;left:0;top:0;width:1366px;height:738px;z-index:9999;pointer-events:none\">\
         <canvas id=\"saver\" width=\"1366\" height=\"738\"></canvas>\
         </div></div></div>",
    );
    html.push_str(&format!("<script>{saver}</script>"));
    html.push_str("</body></html>");
    html
}

#[test]
fn first_mousemove_after_the_screensaver_is_up_is_cheap() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&locked_screensaver_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    let base = 1_000_000_000_000u64;
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        base,
    )
    .expect("page runs");
    // Start the screensaver layer; the locked context shows it 15 s later,
    // moving the layer to <body> and painting the canvas.
    let _ = page.eval_with_dom(
        &mut *runtime,
        "window.JawnoScreensaverInit && window.JawnoScreensaverInit(); 'ok'",
    );
    let (_document, boxes) = page.input_snapshot(WIDTH, HEIGHT);
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    assert_eq!(cache.rebuild_count(), 1, "the first paint lays the page out once");

    let mut dispatch_us = u64::MAX;
    let mut prepaint_us = 0u64;
    let mut t = base + 15_100;
    for cycle in 0..2 {
        page.pump_async_at(&mut *runtime, 1 << 20, t)
            .expect("show pump");
        let shown = page
            .eval_with_dom(
                &mut *runtime,
                "document.getElementById('layer').parentNode === document.body ? 'shown' : 'hidden'",
            )
            .map(|value| format!("{value:?}"))
            .unwrap_or_default();
        assert!(
            shown.contains("shown"),
            "the screensaver showed after the locked delay (cycle {cycle}, got {shown})"
        );
        // Bring the freshly painted canvas into the retained scene.
        let _ = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
        assert_eq!(
            cache.rebuild_count(),
            1,
            "showing the real screensaver is a canvas-only patch"
        );
        let revision_before = page.dom.revision();
        let start = Instant::now();
        let handled = page.handle_input_to_js(
            &mut *runtime,
            boxes.as_slice(),
            &jawn_ui::InputEvent::pointer_move(10, 10),
        );
        let us = start.elapsed().as_micros() as u64;
        if us < dispatch_us {
            dispatch_us = us;
        }
        assert!(handled, "the screensaver listener handled the mousemove");
        assert_eq!(
            page.dom.revision(),
            revision_before,
            "hiding the screensaver must not mutate the DOM (cycle {cycle})"
        );
        let start = Instant::now();
        let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
        let us = start.elapsed().as_micros() as u64;
        if us < prepaint_us || prepaint_us == 0 {
            prepaint_us = us;
        }
        assert!(
            prepared.is_some(),
            "the cleared canvas changed the frame (cycle {cycle})"
        );
        assert_eq!(
            cache.rebuild_count(),
            1,
            "hiding the real screensaver is a canvas-only patch"
        );
        // Fire the debounced idle re-arm, which arms the next show timer.
        t += 300;
        page.pump_async_at(&mut *runtime, 1 << 20, t)
            .expect("re-arm pump");
        t += 15_100;
    }
    // A burst of moves while the screensaver is hidden must not run the
    // per-move DOM queries: the idle re-arm is debounced.
    let _ = page.eval_with_dom(
        &mut *runtime,
        "window.__qsa = 0; (function(){ var orig = document.querySelectorAll; document.querySelectorAll = function(){ window.__qsa++; return orig.apply(document, arguments); }; })(); 'ok'",
    );
    let start = Instant::now();
    for i in 0..10 {
        let _ = page.handle_input_to_js(
            &mut *runtime,
            boxes.as_slice(),
            &jawn_ui::InputEvent::pointer_move(12 + i, 12),
        );
    }
    let burst_us = start.elapsed().as_micros() as u64;
    let per_move_us = burst_us / 10;
    let queries = page
        .eval_with_dom(
            &mut *runtime,
            "window.__qsa <= 1 ? 'ok' : ('many ' + window.__qsa)",
        )
        .map(|value| format!("{value:?}"))
        .unwrap_or_default();
    assert!(
        queries.contains("ok"),
        "a burst of hidden moves must not run querySelectorAll per move (got {queries})"
    );
    let js = page.eval_with_dom(
        &mut *runtime,
        "var c=document.getElementById('saver'); \
         var t0=performance.now(); var x=c.getContext('2d'); var t1=performance.now(); \
         x.clearRect(0,0,c.width,c.height); var t2=performance.now(); \
         var q=document.querySelectorAll('video').length; var t3=performance.now(); \
         var f=document.getElementById('padlock'); var w=f.offsetWidth; var t4=performance.now(); \
         'getContext '+(t1-t0).toFixed(1)+' clearRect '+(t2-t1).toFixed(1)+' videoQuery '+(t3-t2).toFixed(1)+' offsetWidth '+(t4-t3).toFixed(1)",
    );
    eprintln!("job 00000981 js breakdown us: {js:?}");
    eprintln!(
        "job 00000981 first mousemove after real screensaver: rebuild_us={rebuild_us} dispatch_us={dispatch_us} burst_us={burst_us} per_move_us={per_move_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
    assert!(
        dispatch_us * 3 < rebuild_us,
        "the first-move dispatch ({dispatch_us} us) is not cheap against a {rebuild_us} us full rebuild"
    );
    assert!(
        per_move_us * 20 < rebuild_us,
        "a hidden mousemove ({per_move_us} us) is not cheap against a {rebuild_us} us full rebuild"
    );
}

/// Job 00001150: the screensaver canvas alone (no 400-row Manager header) so
/// the frame-budget test stays light and does not disturb the layout-budget
/// tests in the same binary.
fn screensaver_canvas_page() -> String {
    let saver = include_str!("../../../../public/js/screensaver.js");
    let mut html = String::from(
        "<html><head><style>body{margin:0} canvas{display:block}</style></head><body>",
    );
    html.push_str(
        "<div id=\"locked_screen\"><div id=\"padlock\" class=\"padlock_frame\">\
         <div id=\"layer\" class=\"padlock_screensaver\" data-style=\"cartoon\"\
         style=\"position:fixed;left:0;top:0;width:1366px;height:738px;z-index:9999;pointer-events:none\">\
         <canvas id=\"saver\" width=\"1366\" height=\"738\"></canvas>\
         </div></div></div>",
    );
    html.push_str(&format!("<script>{saver}</script>"));
    html.push_str("</body></html>");
    html
}

/// Job 00001150: the real cartoon screensaver must run on the timed step
/// path (no continuous animation frame) and its settled frame must stay
/// within the frame budget.
#[test]
fn screensaver_runs_timed_steps_and_its_frame_stays_within_budget() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&screensaver_canvas_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    let base = 1_000_000_000_000u64;
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        base,
    )
    .expect("page runs");
    let saver = include_str!("../../../../public/js/screensaver.js");
    assert!(
        saver.contains("function settleDelay(t)"),
        "the animated looks expose a settle cadence"
    );
    assert!(
        saver.contains("nextDelay: nextDelay"),
        "the cartoon renderer opts into the timed step path"
    );
    let _ = page.eval_with_dom(
        &mut *runtime,
        "window.JawnoScreensaverInit && window.JawnoScreensaverInit(); 'ok'",
    );
    page.pump_async_at(&mut *runtime, 1 << 20, base + 15_100)
        .expect("show pump");
    let shown = page
        .eval_with_dom(
            &mut *runtime,
            "document.getElementById('layer').parentNode === document.body ? 'shown' : 'hidden'",
        )
        .map(|value| format!("{value:?}"))
        .unwrap_or_default();
    assert!(shown.contains("shown"), "screensaver shown: {shown}");
    let dims = page
        .eval_with_dom(
            &mut *runtime,
            "var c = document.getElementById('saver'); c.width + 'x' + c.height + ' inner ' + window.innerWidth + 'x' + window.innerHeight",
        )
        .map(|value| format!("{value:?}"))
        .unwrap_or_default();
    eprintln!("job 00001150 screensaver canvas dims: {dims}");

    // Timed path: a pump 1 ms later fires nothing, because no animation frame
    // is scheduled (the old rAF loop fired on every pump).
    let fired = page
        .pump_async_at(&mut *runtime, 1 << 20, base + 15_101)
        .expect("idle pump");
    assert_eq!(
        fired, 0,
        "the screensaver must not keep a continuous animation frame scheduled"
    );

    // Count the canvas ops one timed frame issues: a deterministic budget that
    // does not depend on machine load.
    let _ = page.eval_with_dom(
        &mut *runtime,
        r#"(function () {
          var ctx = document.getElementById('saver').getContext('2d');
          window.__ops = {};
          window.__opTotal = 0;
          var names = ['fillRect','drawImage','createLinearGradient','createRadialGradient',
            'beginPath','moveTo','lineTo','arc','ellipse','fill','stroke','save','restore','clearRect'];
          for (var i = 0; i < names.length; i++) {
            (function (name) {
              var orig = ctx[name];
              if (typeof orig !== 'function') { return; }
              window.__ops[name] = 0;
              ctx[name] = function () {
                window.__ops[name] += 1;
                window.__opTotal += 1;
                return orig.apply(this, arguments);
              };
            })(names[i]);
          }
        })(); 'ok'"#,
    );
    let start = Instant::now();
    let fired = page
        .pump_async_at(&mut *runtime, 1 << 20, base + 15_100 + 33)
        .expect("step pump");
    let frame_us = start.elapsed().as_micros() as u64;
    assert!(fired >= 1, "the timed step fired");
    use jawn_web::JsValue;
    let summary = page
        .eval_with_dom(
            &mut *runtime,
            "window.__opTotal + ',' + (window.__ops.save || 0) + ',' + (window.__ops.restore || 0) + ',' + (window.__ops.fillRect || 0) + ',' + (window.__ops.drawImage || 0)",
        )
        .unwrap();
    let text = match summary {
        JsValue::String(text) => text.to_string(),
        other => format!("{other:?}"),
    };
    let counts: Vec<u64> = text
        .split(',')
        .filter_map(|part| part.trim().parse::<u64>().ok())
        .collect();
    assert_eq!(counts.len(), 5, "op summary: {text}");
    let total = counts[0];
    let saves = counts[1];
    let restores = counts[2];
    let fill_rects = counts[3];
    let draw_images = counts[4];
    eprintln!(
        "job 00001150 screensaver timed frame: frame_us={frame_us} ops_total={total} save={saves} restore={restores} fillRect={fill_rects} drawImage={draw_images}"
    );
    if let Ok(JsValue::String(ops_json)) = page.eval_with_dom(&mut *runtime, "JSON.stringify(window.__ops || {})") {
        eprintln!("job 00001150 screensaver timed frame op mix: {ops_json}");
    }
    // A settled frame stays a small fixed set of canvas ops: the background
    // gradients, one vignette and the character/prop work - never a
    // save/restore pair or a stroke/path per sprite, ray or grass tuft.
    assert!(
        restores <= 14 && saves <= 14,
        "the timed frame must not save/restore per sprite (save={saves}, restore={restores})"
    );
    assert!(
        fill_rects <= 10,
        "the timed frame paints at most the background and vignette fills (fillRect={fill_rects})"
    );
    assert!(
        total <= 360,
        "the timed frame stays within a small canvas-op budget (total={total})"
    );
}

/// Job 00000981: the Locked page's own `.background` mousemove handler
/// (`printerBackgroundMouseMove` in public/js/chunks/printer_common.js) on a
/// full-screen `.background` canvas. The handler must not rewrite the inline
/// cursor style on every move when the hover state has not changed.
fn printer_common_page() -> String {
    let common = include_str!("../../../../public/js/chunks/printer_common.js");
    let mut html = String::from(
        "<html><head><style>body{margin:0} .background{position:absolute;left:0;top:0;width:1366px;height:738px;display:block}</style></head><body>",
    );
    for i in 0..200 {
        html.push_str(&format!("<div id=\"row-{i}\">row {i}</div>"));
    }
    html.push_str(
        "<canvas id=\"desk\" class=\"background\" width=\"1366\" height=\"738\"></canvas>",
    );
    html.push_str(&format!("<script>{common}</script>"));
    html.push_str(
        "<script>window.appPosition = [[100, 100, 200, 200, {name:'item'}]]; \
         if (typeof printerBackgroundBind === 'function') { printerBackgroundBind(); }</script>",
    );
    html.push_str("</body></html>");
    html
}

#[test]
fn printer_background_mousemove_does_not_rewrite_the_cursor_style_per_move() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&printer_common_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    let base = 1_000_000_000_000u64;
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        base,
    )
    .expect("page runs");
    let (_document, boxes) = page.input_snapshot(WIDTH, HEIGHT);
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    assert_eq!(cache.rebuild_count(), 1);

    // First move, off the item: the handler sets the default cursor once.
    let start = Instant::now();
    let _ = page.handle_input_to_js(
        &mut *runtime,
        boxes.as_slice(),
        &jawn_ui::InputEvent::pointer_move(10, 10),
    );
    let first_us = start.elapsed().as_micros() as u64;
    let cursor_off = page
        .eval_with_dom(&mut *runtime, "String(document.getElementById('desk').style.cursor || '')")
        .map(|value| format!("{value:?}"))
        .unwrap_or_default();
    let revision = page.dom.revision();
    // A second move in the same (off-item) region must not rewrite the style.
    let start = Instant::now();
    let _ = page.handle_input_to_js(
        &mut *runtime,
        boxes.as_slice(),
        &jawn_ui::InputEvent::pointer_move(14, 14),
    );
    let second_us = start.elapsed().as_micros() as u64;
    assert_eq!(
        page.dom.revision(),
        revision,
        "a mousemove that does not change the hover state must not write the cursor style"
    );
    // Moving onto the item flips the cursor to the pointer once.
    let _ = page.handle_input_to_js(
        &mut *runtime,
        boxes.as_slice(),
        &jawn_ui::InputEvent::pointer_move(150, 150),
    );
    let cursor_on = page
        .eval_with_dom(&mut *runtime, "String(document.getElementById('desk').style.cursor || '')")
        .map(|value| format!("{value:?}"))
        .unwrap_or_default();
    assert!(
        cursor_on.contains("pointer") && !cursor_off.contains("pointer"),
        "the cursor flips to the pointer over an item (off={cursor_off}, on={cursor_on})"
    );
    let revision = page.dom.revision();
    let _ = page.handle_input_to_js(
        &mut *runtime,
        boxes.as_slice(),
        &jawn_ui::InputEvent::pointer_move(160, 160),
    );
    assert_eq!(
        page.dom.revision(),
        revision,
        "a mousemove that stays over the item must not rewrite the cursor style"
    );
    // Is the dispatch cost warm-up or steady state? Print six consecutive moves.
    let mut move_us: Vec<u64> = Vec::new();
    for i in 0..6 {
        let start = Instant::now();
        let _ = page.handle_input_to_js(
            &mut *runtime,
            boxes.as_slice(),
            &jawn_ui::InputEvent::pointer_move(20 + i, 20),
        );
        move_us.push(start.elapsed().as_micros() as u64);
    }
    eprintln!("job 00001118 six consecutive pointer_moves us: {move_us:?}");
    // Count and time the JS dispatches a single PointerMove triggers: the JS
    // share against the whole handle_input_to_js cost names the split.
    let _ = page.eval_with_dom(
        &mut *runtime,
        "(function(){ var orig = globalThis.__jawn_dom_dispatch_js; window.__origDispatch = orig; window.__events = []; window.__jsMs = 0; \
         globalThis.__jawn_dom_dispatch_js = function(n, type){ var t0 = performance.now(); var r = orig.apply(this, arguments); window.__jsMs += performance.now() - t0; window.__events.push(type); return r; }; })(); 'ok'",
    );
    let start = Instant::now();
    let _ = page.handle_input_to_js(
        &mut *runtime,
        boxes.as_slice(),
        &jawn_ui::InputEvent::pointer_move(16, 16),
    );
    let wrapped_us = start.elapsed().as_micros() as u64;
    let wrapped = page
        .eval_with_dom(
            &mut *runtime,
            "window.__events.join(',') + ' jsMs=' + window.__jsMs.toFixed(2)",
        )
        .map(|value| format!("{value:?}"))
        .unwrap_or_default();
    eprintln!(
        "job 00001118 one pointer_move: wrapped_us={wrapped_us} events/js {wrapped}"
    );
    let _ = page.eval_with_dom(
        &mut *runtime,
        "globalThis.__jawn_dom_dispatch_js = window.__origDispatch; 'ok'",
    );
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
    // Name the split: the JS __jawn_dom_dispatch_js cost for one mousemove on
    // the .background canvas (offset/page rect reads, parent walk, listener
    // scans, inline-handler probe) against the whole handle_input_to_js cost.
    let js_move = page.eval_with_dom(
        &mut *runtime,
        "var deskId = document.getElementById('desk')._id; \
         var t0 = performance.now(); \
         for (var i = 0; i < 5; i++) { __jawn_dom_dispatch_js(deskId, 'mousemove', true, true, null, null, 0, null, null, 0, 0, 14 + i, 14, 0, 0, 0, 0, null, null, null, null, null, 0, true); } \
         var t1 = performance.now(); \
         'dispatchJs ' + ((t1 - t0) / 5).toFixed(2)",
    );
    eprintln!("job 00001118 js dispatch probe (handler bound): {js_move:?}");
    let _ = page.eval_with_dom(&mut *runtime, "$(document).off('mousemove'); 'ok'");
    let js_move_unbound = page.eval_with_dom(
        &mut *runtime,
        "var deskId = document.getElementById('desk')._id; \
         var t0 = performance.now(); \
         for (var i = 0; i < 5; i++) { __jawn_dom_dispatch_js(deskId, 'mousemove', true, true, null, null, 0, null, null, 0, 0, 14 + i, 14, 0, 0, 0, 0, null, null, null, null, null, 0, true); } \
         var t1 = performance.now(); \
         'dispatchJs ' + ((t1 - t0) / 5).toFixed(2)",
    );
    eprintln!("job 00001118 js dispatch probe (handler unbound): {js_move_unbound:?}");
    let js_parts = page.eval_with_dom(
        &mut *runtime,
        "var d = document.getElementById('desk'); \
         var t0 = performance.now(); var r = d.getBoundingClientRect(); var t1 = performance.now(); \
         var a = d.tagName; var b = d.width; var c = d.height; var t2 = performance.now(); \
         var p = d.parentNode; var p2 = p.parentNode; var p3 = p2.parentNode; var t3 = performance.now(); \
         var allowed = __jawn_dom_inline_handlers_allowed(); var h = __jawn_dom_inline_handler(d._id, 'mousemove'); var t4 = performance.now(); \
         'rect ' + (t1 - t0).toFixed(2) + ' attrs ' + (t2 - t1).toFixed(2) + ' parents ' + (t3 - t2).toFixed(2) + ' inline ' + (t4 - t3).toFixed(2)",
    );
    eprintln!("job 00001118 js dispatch parts ms: {js_parts:?}");
    let js = page.eval_with_dom(
        &mut *runtime,
        "var d=document.getElementById('desk'); \
         var t0=performance.now(); var s=$(document).scrollTop(); var t1=performance.now(); \
         var l=$(d).css('left'); var t2=performance.now(); \
         var n=$('.background').length; var t3=performance.now(); \
         var r=d.getBoundingClientRect().left; var t4=performance.now(); \
         d.style.cursor='var(--jawnos-cursor-default, default)'; var t5=performance.now(); \
         'scrollTop '+(t1-t0).toFixed(1)+' cssLeft '+(t2-t1).toFixed(1)+' select '+(t3-t2).toFixed(1)+' rectLeft '+(t4-t3).toFixed(1)+' styleWrite '+(t5-t4).toFixed(1)",
    );
    eprintln!("job 00000981 printer handler parts us: {js:?}");
    // Name the rest of the dispatch: the same move with the delegated
    // .background handler unbound shows the jQuery delegation share.
    let _ = page.eval_with_dom(&mut *runtime, "$(document).off('mousemove'); 'ok'");
    let start = Instant::now();
    let _ = page.handle_input_to_js(
        &mut *runtime,
        boxes.as_slice(),
        &jawn_ui::InputEvent::pointer_move(14, 14),
    );
    let unbound_us = start.elapsed().as_micros() as u64;
    eprintln!(
        "job 00000981 printer_common background mousemove: rebuild_us={rebuild_us} first_us={first_us} second_us={second_us} unbound_us={unbound_us}"
    );
    assert!(
        second_us * 2 < rebuild_us,
        "a background mousemove ({second_us} us) is not cheap against a {rebuild_us} us full rebuild"
    );
    assert!(
        unbound_us * 20 < rebuild_us,
        "a move with no JS listeners ({unbound_us} us) must skip the JS dispatch machinery against a {rebuild_us} us full rebuild"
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
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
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

/// Job 00001357: a small visible in-flow menu is opened by toggling a class on
/// `body` (the ancestor of the whole page). The class mutation must not dirty
/// every descendant and force the full SceneCache prepaint: the clean block
/// children stay reusable and only the menu's own shape is laid out again.
fn class_toggled_in_flow_menu_page() -> String {
    let mut html = String::from(
        "<html><head><style>body{margin:0} div{display:block;height:20px} #menu{display:none;height:30px} body.menu-open #menu{display:block}</style></head><body>",
    );
    for i in 0..400 {
        html.push_str(&format!(
            "<div id=\"row-{i}\" style=\"color:#{c:02x}{d:02x}{e:02x}\">row {i} text here</div>",
            c = i % 255,
            d = (i * 7) % 255,
            e = (i * 13) % 255
        ));
    }
    html.push_str("<div id=\"menu\">menutext</div>");
    html.push_str("</body></html>");
    html
}

#[test]
fn toggling_body_class_for_a_small_in_flow_menu_reuses_clean_children() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&class_toggled_in_flow_menu_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        1_000_000_000_000,
    )
    .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    let rebuild_start = Instant::now();
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let rebuild_us = rebuild_start.elapsed().as_micros() as u64;
    assert_eq!(cache.rebuild_count(), 1);
    let menu_word = |cache: &mut SceneCache, page: &mut Page| {
        cache
            .scene(page, WIDTH, HEIGHT)
            .nodes()
            .filter(|(_, node)| {
                matches!(&node.paint, jawn_ui::Paint::Text { text, .. } if text.contains("menutext"))
            })
            .count()
    };
    assert_eq!(menu_word(&mut cache, &mut page), 0, "the menu starts hidden");

    let _ = page.eval_with_dom(
        &mut *runtime,
        "document.body.classList.add('menu-open'); 'ok'",
    );
    let start = Instant::now();
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let prepaint_us = start.elapsed().as_micros() as u64;
    assert!(prepared.is_some(), "opening the menu changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "opening a small visible in-flow menu must reuse clean children instead of a full rebuild"
    );
    assert_eq!(
        menu_word(&mut cache, &mut page),
        1,
        "the shown menu is painted in the retained scene"
    );
    eprintln!(
        "job 00001357 class-toggled in-flow menu open: rebuild_us={rebuild_us} prepaint_us={prepaint_us} rebuilds={}",
        cache.rebuild_count()
    );
    let rebuild_us = fair_rebuild_us(&mut page, rebuild_us);
    assert!(
        prepaint_us * 3 < rebuild_us,
        "the class-toggled in-flow menu open ({prepaint_us} us) is not a cheap patch against a {rebuild_us} us full rebuild"
    );

    // The incremental scene must match a full rebuild node for node.
    let incremental_nodes: Vec<jawn_ui::Node> = cache
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    let mut fresh = SceneCache::new();
    let mut fresh_frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    fresh.paint_frame(&mut page, WIDTH, HEIGHT, &mut fresh_frame);
    let full_nodes: Vec<jawn_ui::Node> = fresh
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    assert_eq!(
        incremental_nodes, full_nodes,
        "the incremental scene matches a full rebuild node for node"
    );
}

/// Job 00001357: the reuse guard must not reuse a clean child whose computed
/// style changed through an ancestor class. A descendant-selector rule and a
/// `::before` pseudo-element rule keyed on `body.menu-open` restyle the rows,
/// and the incremental scene has to match a full rebuild node for node.
fn class_toggled_restyle_page() -> String {
    let mut html = String::from(
        "<html><head><style>body{margin:0} div{display:block;height:20px} .note{color:#112233} body.menu-open .note{color:#00ff00} body.menu-open #row-3 .note::before{content:\"mark\"}</style></head><body>",
    );
    for i in 0..400 {
        html.push_str(&format!(
            "<div id=\"row-{i}\"><div class=\"note\">clue{i}</div></div>"
        ));
    }
    html.push_str("</body></html>");
    html
}

#[test]
fn ancestor_class_change_restyles_descendants_and_matches_a_full_rebuild() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&class_toggled_restyle_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        1_000_000_000_000,
    )
    .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    assert_eq!(cache.rebuild_count(), 1);
    let row_color = |cache: &mut SceneCache, page: &mut Page, row: &str| -> Option<jawn_ui::Color> {
        cache.scene(page, WIDTH, HEIGHT).nodes().find_map(|(_, node)| {
            match &node.paint {
                jawn_ui::Paint::Text { text, .. } if text == row => Some(node.color),
                _ => None,
            }
        })
    };
    let before = row_color(&mut cache, &mut page, "clue0").expect("the first row is painted before");

    let _ = page.eval_with_dom(
        &mut *runtime,
        "document.body.classList.add('menu-open'); 'ok'",
    );
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    assert!(prepared.is_some(), "the ancestor-class restyle changed the frame");
    let after = row_color(&mut cache, &mut page, "clue0").expect("the first row is painted after");
    assert_ne!(before, after, "the descendant-selector restyle is painted");
    assert!(
        cache.scene(&mut page, WIDTH, HEIGHT).nodes().any(|(_, node)| matches!(
            &node.paint,
            jawn_ui::Paint::Text { text, .. } if text.contains("mark")
        )),
        "the ::before pseudo-element content is painted after the class toggle"
    );

    let incremental_nodes: Vec<jawn_ui::Node> = cache
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    let mut fresh = SceneCache::new();
    let mut fresh_frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    fresh.paint_frame(&mut page, WIDTH, HEIGHT, &mut fresh_frame);
    let full_nodes: Vec<jawn_ui::Node> = fresh
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    assert_eq!(
        incremental_nodes, full_nodes,
        "the restyled incremental scene matches a full rebuild node for node"
    );
    eprintln!(
        "job 00001357 ancestor-class restyle: rebuilds={}",
        cache.rebuild_count()
    );
}

/// Job 00001393: a pure text change (non-empty to non-empty character data)
/// does not bump the style revision, so the computed-style cache stays warm and
/// the incremental in-flow path reuses every clean child.
#[test]
fn text_only_change_keeps_the_computed_style_cache_and_reuses_clean_children() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&hidden_in_flow_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        1_000_000_000_000,
    )
    .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    assert_eq!(cache.rebuild_count(), 1);
    let (_, misses_before) = page.style_cache_stats();
    assert!(misses_before > 0, "the first frame resolves styles");

    let row = page.dom.get_element_by_id("row-5").expect("row-5");
    let text = page.dom.children(row)[0];
    page.dom
        .set_text_content(text, "fresh row text here")
        .expect("text update");
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    assert!(prepared.is_some(), "the text change changed the frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "a text-only change reuses every clean child"
    );
    let (_, misses_after) = page.style_cache_stats();
    assert_eq!(
        misses_after, misses_before,
        "a text-only change adds no CSS cascade misses: the style cache stays warm"
    );
    let fresh_words = cache
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .filter(|(_, node)| {
            matches!(&node.paint, jawn_ui::Paint::Text { text, .. } if text == "fresh")
        })
        .count();
    assert_eq!(fresh_words, 1, "the new text is painted in the retained scene");
    eprintln!(
        "job 00001393 text-only change: rebuilds={} misses_before={} misses_after={}",
        cache.rebuild_count(),
        misses_before,
        misses_after
    );
}

/// Job 00001393: an inert `data-*` attribute write the stylesheet never names
/// cannot change any computed style, so the style cache keeps every entry; a
/// class write (named by the sheet) still clears the cache and re-cascades.
#[test]
fn inert_data_attribute_write_keeps_the_style_cache_until_a_style_write() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&class_toggled_in_flow_menu_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        1_000_000_000_000,
    )
    .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    assert_eq!(cache.rebuild_count(), 1);
    let (_, misses_before) = page.style_cache_stats();

    let row = page.dom.get_element_by_id("row-2").expect("row-2");
    page.dom
        .set_attribute(row, "data-state", "ready")
        .expect("inert attribute write");
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    assert!(prepared.is_some(), "the attribute write still makes a frame");
    assert_eq!(
        cache.rebuild_count(),
        1,
        "an inert data-* write reuses clean children"
    );
    let (_, misses_inert) = page.style_cache_stats();
    assert_eq!(
        misses_inert, misses_before,
        "an inert data-* attribute write keeps every cached computed style (job 00001393)"
    );

    let body = page.dom.elements_by_tag_name("body")[0];
    page.dom
        .set_attribute(body, "class", "menu-open")
        .expect("class write");
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    assert!(prepared.is_some(), "the class write changed the frame");
    let (_, misses_class) = page.style_cache_stats();
    assert!(
        misses_class > misses_inert,
        "a class write clears the style cache and re-cascades ({misses_inert} -> {misses_class})"
    );
    assert_eq!(
        cache.rebuild_count(),
        1,
        "the class write still reuses rows whose style did not change"
    );
    eprintln!(
        "job 00001393 inert data write: misses_inert={} misses_class={} rebuilds={}",
        misses_inert,
        misses_class,
        cache.rebuild_count()
    );
}

/// Job 00001393: a class toggle that starts a CSS transition must keep
/// repainting through the animation tick: the style-cache digest includes the
/// sampled transition override, and the tick bumps the style generation, so the
/// retained scene follows the eased value and matches a full rebuild.
#[test]
fn class_toggle_starting_a_transition_repaints_midway_and_matches_a_full_rebuild() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(
        "<html><head><style>body{margin:0} div{display:block;height:20px} \
         #box{position:relative;top:0px;transition:top 100ms linear} \
         #box.moved{top:20px}</style></head><body><div id=\"box\">boxtxt</div></body></html>",
    );
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    let base = 1_000_000_000_000u64;
    page.set_clock_fixed_ms(Some(base));
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        base,
    )
    .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    assert_eq!(cache.rebuild_count(), 1);
    let box_y = |cache: &mut SceneCache, page: &mut Page| -> i32 {
        cache
            .scene(page, WIDTH, HEIGHT)
            .nodes()
            .find_map(|(_, node)| match &node.paint {
                jawn_ui::Paint::Text { text, .. } if text.contains("boxtxt") => Some(node.bounds.y),
                _ => None,
            })
            .expect("the box text is painted")
    };
    let start_y = box_y(&mut cache, &mut page);

    let _ = page.eval_with_dom(
        &mut *runtime,
        "document.getElementById('box').classList.add('moved'); 'ok'",
    );
    page.set_clock_fixed_ms(Some(base));
    let _ = page.pump_async_at(&mut *runtime, 1024, base);
    assert!(
        cache.prepare_frame(&mut page, WIDTH, HEIGHT).is_some(),
        "the class-triggered transition start changed the frame"
    );
    page.set_clock_fixed_ms(Some(base + 50));
    let _ = page.pump_async_at(&mut *runtime, 1024, base + 50);
    assert!(
        cache.prepare_frame(&mut page, WIDTH, HEIGHT).is_some(),
        "the midway transition tick changed the frame"
    );
    let mid_y = box_y(&mut cache, &mut page);
    assert!(
        mid_y == start_y + 10,
        "halfway through a 100ms top transition the box moved halfway (start={start_y}, mid={mid_y})"
    );
    page.set_clock_fixed_ms(Some(base + 200));
    let _ = page.pump_async_at(&mut *runtime, 1024, base + 200);
    assert!(
        cache.prepare_frame(&mut page, WIDTH, HEIGHT).is_some(),
        "the finished transition changed the frame"
    );
    let end_y = box_y(&mut cache, &mut page);
    assert_eq!(
        end_y,
        start_y + 20,
        "the transition finishes at top:20px"
    );

    let incremental_nodes: Vec<jawn_ui::Node> = cache
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    let mut fresh = SceneCache::new();
    let mut fresh_frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    fresh.paint_frame(&mut page, WIDTH, HEIGHT, &mut fresh_frame);
    let full_nodes: Vec<jawn_ui::Node> = fresh
        .scene(&mut page, WIDTH, HEIGHT)
        .nodes()
        .map(|(_, node)| node.clone())
        .collect();
    assert_eq!(
        incremental_nodes, full_nodes,
        "the transitioned incremental scene matches a full rebuild node for node"
    );
    eprintln!(
        "job 00001393 class-triggered transition: start_y={start_y} mid_y={mid_y} end_y={end_y} rebuilds={}",
        cache.rebuild_count()
    );
}

/// Job 00001405: an attribute named by a CSS-escaped attribute selector must
/// not be treated as inert. The parsed selector names (escapes decoded) decide,
/// so the write clears the style cache and the restyle paints.
fn escaped_attribute_selector_page() -> String {
    String::from(
        "<html><head><style>body{margin:0} .note{color:#112233} [data\\-mode=\"on\"]{color:#00ff00}</style></head><body><div id=\"note\" class=\"note\">clue</div></body></html>",
    )
}

#[test]
fn escaped_attribute_selector_write_is_not_inert_and_restyles() {
    use jawn_web::{select_runtime, PagePolicy};
    let mut page = Page::parse(&escaped_attribute_selector_page());
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        1_000_000_000_000,
    )
    .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    assert_eq!(cache.rebuild_count(), 1);
    let note_color = |cache: &mut SceneCache, page: &mut Page| -> Option<jawn_ui::Color> {
        cache.scene(page, WIDTH, HEIGHT).nodes().find_map(|(_, node)| {
            match &node.paint {
                jawn_ui::Paint::Text { text, .. } if text == "clue" => Some(node.color),
                _ => None,
            }
        })
    };
    let before = note_color(&mut cache, &mut page).expect("the note is painted before");
    let (_, misses_before) = page.style_cache_stats();

    let note = page.dom.get_element_by_id("note").expect("note");
    page.dom
        .set_attribute(note, "data-mode", "on")
        .expect("attribute write");
    let prepared = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    assert!(prepared.is_some(), "the escaped-selector restyle changed the frame");
    let after = note_color(&mut cache, &mut page).expect("the note is painted after");
    assert_ne!(
        before, after,
        "the CSS-escaped [data\\-mode=\"on\"] rule restyles the element"
    );
    let (_, misses_after) = page.style_cache_stats();
    assert!(
        misses_after > misses_before,
        "a write to an attribute named by a CSS-escaped selector must not be inert ({misses_before} -> {misses_after} misses)"
    );
    eprintln!(
        "job 00001405 escaped attribute selector: misses {misses_before} -> {misses_after} rebuilds={}",
        cache.rebuild_count()
    );
}

/// Job 00001410: a class write whose added/removed tokens the author sheet
/// never names as `.token` cannot change any computed style, so the style
/// cache keeps every entry (the JS-only state-class case).
#[test]
fn class_write_the_sheet_never_names_keeps_the_style_cache() {
    let mut page = Page::parse(
        "<html><head><style>body{margin:0} div{display:block;height:20px} .warn{color:#c00}</style></head>\
         <body><div id=\"a\">row a</div><div id=\"b\">row b</div><div id=\"c\">row c</div></body></html>",
    );
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        1_000_000_000_000,
    )
    .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let (_, misses_before) = page.style_cache_stats();
    assert!(misses_before > 0, "the first frame cascaded the page");

    let b = page.dom.get_element_by_id("b").expect("b");
    page.dom
        .set_attribute(b, "class", "is-selected")
        .expect("class write");
    let _ = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let (_, misses_after) = page.style_cache_stats();
    assert_eq!(
        misses_after, misses_before,
        "a class token the sheet never names keeps every cached computed style (job 00001410)"
    );

    // A token the sheet does name (`.warn`) still invalidates its subtree.
    page.dom
        .set_attribute(b, "class", "warn")
        .expect("class write");
    let _ = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let (_, misses_warn) = page.style_cache_stats();
    assert!(
        misses_warn > misses_after,
        "a sheet class re-cascades the toggled element ({misses_after} -> {misses_warn})"
    );
}

/// Job 00001410: a class toggle on a row drops only the toggled element's
/// subtree and its following siblings' subtrees from the style cache; the rows
/// before it keep their cached computed styles instead of the whole page
/// re-cascading.
#[test]
fn class_toggle_on_a_row_scopes_style_invalidation_to_its_subtree_and_following_siblings() {
    let mut html = String::from(
        "<html><head><style>body{margin:0} div{display:block;height:20px} .open{color:#06c}</style></head><body>",
    );
    for i in 0..400 {
        html.push_str(&format!("<div id=\"row-{i}\">row {i} text here</div>"));
    }
    html.push_str("</body></html>");
    let mut page = Page::parse(&html);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.run_page(
        "https://box.jawnos.test/manager",
        &mut *runtime,
        &policy,
        1_000_000_000_000,
    )
    .expect("page runs");
    let mut cache = SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(WIDTH as u32, HEIGHT as u32);
    cache.paint_frame(&mut page, WIDTH, HEIGHT, &mut frame);
    let (_, misses_before) = page.style_cache_stats();

    let row = page.dom.get_element_by_id("row-397").expect("row-397");
    page.dom
        .set_attribute(row, "class", "open")
        .expect("class write");
    let _ = cache.prepare_frame(&mut page, WIDTH, HEIGHT);
    let (_, misses_after) = page.style_cache_stats();
    let delta = misses_after - misses_before;
    assert!(delta > 0, "row-397 re-cascades under its new class");
    assert!(
        delta < 20,
        "only the toggled row and the rows after it re-cascade, not the whole page ({misses_before} entries, delta {delta})"
    );
    eprintln!(
        "job 00001410 scoped class toggle: misses_before={misses_before} misses_after={misses_after} delta={delta}"
    );
}
