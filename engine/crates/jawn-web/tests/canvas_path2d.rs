//! Path2D + retained-path context calls under the `jawnjs` feature.
//!
//! The Guide's in-page persona canvas (public/js/manager/persona_canvas.js)
//! compiles the rig into `Path2D` objects and calls `ctx.fill(path)` /
//! `ctx.stroke(path)` / `ctx.clip(path)`. The jawn-web canvas shim must offer
//! that standard surface for the companion to render while jawn-web hosts the
//! Manager page.
//!
//! Run with: `cargo test --features jawnjs -p jawn-web --test canvas_path2d`
#![cfg(feature = "jawnjs")]

use jawn_ui::{Color, InputEvent, PointerButton};
use jawn_web::{layout_element_boxes, select_runtime, CanvasHub, JsValue, Page, PagePolicy};

fn hub_with_runtime() -> (CanvasHub, Box<dyn jawn_web::JsRuntime>) {
    let hub = CanvasHub::new();
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    hub.install_host_functions(&mut *runtime).unwrap();
    (hub, runtime)
}

fn created_id(runtime: &mut dyn jawn_web::JsRuntime, script: &str) -> u32 {
    runtime
        .eval(&format!("(function(){{ {script}; return c._id; }})()"))
        .unwrap()
        .as_f64()
        .expect("canvas id number") as u32
}

#[test]
fn path2d_object_methods_fill_a_rect() {
    let (hub, mut runtime) = hub_with_runtime();
    let id = created_id(
        &mut *runtime,
        "var c = jawnosCanvas.create(16, 16); var ctx = c.getContext('2d'); \
         ctx.fillStyle = '#ff0000'; var p = new Path2D(); p.rect(2, 2, 4, 4); \
         ctx.fill(p)",
    );
    let context = hub.context(id).expect("canvas exists");
    assert_eq!(context.canvas().pixel(3, 3), Some(Color::rgba(255, 0, 0, 255)));
    assert_eq!(context.canvas().pixel(0, 0), Some(Color::TRANSPARENT));
    assert_eq!(context.canvas().pixel(6, 6), Some(Color::TRANSPARENT));
}

#[test]
fn path2d_path_data_string_fills_a_triangle() {
    let (hub, mut runtime) = hub_with_runtime();
    let id = created_id(
        &mut *runtime,
        "var c = jawnosCanvas.create(16, 16); var ctx = c.getContext('2d'); \
         ctx.fillStyle = '#00ff00'; ctx.fill(new Path2D('M 2 2 L 12 2 L 12 12 Z'))",
    );
    let context = hub.context(id).expect("canvas exists");
    assert_eq!(context.canvas().pixel(8, 5), Some(Color::rgba(0, 255, 0, 255)));
    assert_eq!(context.canvas().pixel(2, 10), Some(Color::TRANSPARENT));
}

#[test]
fn path2d_stroke_clip_and_curves_reach_the_canvas() {
    let (hub, mut runtime) = hub_with_runtime();
    let id = created_id(
        &mut *runtime,
        "var c = jawnosCanvas.create(16, 16); var ctx = c.getContext('2d'); \
         ctx.fillStyle = '#0000ff'; var clip = new Path2D(); clip.rect(4, 4, 4, 4); \
         ctx.clip(clip); ctx.fillRect(0, 0, 16, 16); \
         var open = new Path2D(); open.moveTo(0, 0); open.quadraticCurveTo(4, 8, 8, 0); \
         ctx.strokeStyle = '#ff0000'; ctx.stroke(open)",
    );
    let context = hub.context(id).expect("canvas exists");
    // Clipped blue fill lands only inside the clip.
    assert_eq!(context.canvas().pixel(5, 5), Some(Color::rgba(0, 0, 255, 255)));
    assert_eq!(context.canvas().pixel(1, 1), Some(Color::TRANSPARENT));
}

#[test]
fn arc_to_rounds_a_corner_on_the_context_and_path2d() {
    let (hub, mut runtime) = hub_with_runtime();
    // roundRectPath in clickfx.js/clothesline.js draws every rounded card and
    // pill as moveTo + four arcTo corners (job 00000483).
    let path = "ctx.beginPath(); ctx.moveTo(5, 2); \
         ctx.arcTo(10, 2, 10, 10, 3); ctx.arcTo(10, 10, 2, 10, 3); \
         ctx.arcTo(2, 10, 2, 2, 3); ctx.arcTo(2, 2, 10, 2, 3); \
         ctx.closePath();";
    let id = created_id(
        &mut *runtime,
        &format!(
            "var c = jawnosCanvas.create(12, 12); var ctx = c.getContext('2d'); \
             ctx.fillStyle = '#00ff00'; {path} ctx.fill();"
        ),
    );
    let context = hub.context(id).expect("canvas exists");
    assert_eq!(context.canvas().pixel(6, 6), Some(Color::rgba(0, 255, 0, 255)));
    assert_eq!(context.canvas().pixel(2, 2), Some(Color::TRANSPARENT));
    assert_ne!(context.canvas().pixel(5, 2), Some(Color::TRANSPARENT));

    let id2 = created_id(
        &mut *runtime,
        &format!(
            "var c = jawnosCanvas.create(12, 12); var ctx = c.getContext('2d'); \
             ctx.fillStyle = '#0000ff'; var p = new Path2D(); p.moveTo(5, 2); \
             p.arcTo(10, 2, 10, 10, 3); p.arcTo(10, 10, 2, 10, 3); \
             p.arcTo(2, 10, 2, 2, 3); p.arcTo(2, 2, 10, 2, 3); p.closePath(); \
             ctx.fill(p);"
        ),
    );
    let context2 = hub.context(id2).expect("canvas exists");
    assert_eq!(context2.canvas().pixel(6, 6), Some(Color::rgba(0, 0, 255, 255)));
    assert_eq!(context2.canvas().pixel(2, 2), Some(Color::TRANSPARENT));
}

#[test]
fn path2d_add_path_copies_ops_and_respects_a_transform() {
    let (hub, mut runtime) = hub_with_runtime();
    let id = created_id(
        &mut *runtime,
        "var c = jawnosCanvas.create(20, 20); var ctx = c.getContext('2d'); \
         ctx.fillStyle = '#ffff00'; var base = new Path2D(); base.rect(0, 0, 3, 3); \
         var copy = new Path2D(); copy.addPath(base, {a: 1, b: 0, c: 0, d: 1, e: 4, f: 4}); \
         ctx.fill(copy)",
    );
    let context = hub.context(id).expect("canvas exists");
    assert_eq!(context.canvas().pixel(5, 5), Some(Color::rgba(255, 255, 0, 255)));
    assert_eq!(context.canvas().pixel(1, 1), Some(Color::TRANSPARENT));
}

#[test]
fn dom_canvas_element_gets_a_context_and_paints_into_the_page_frame() {
    let html = r#"<html><head><style>
        html, body { margin: 0; padding: 0; }
        canvas { display: block; width: 20px; height: 20px; }
      </style></head><body><canvas id="c"></canvas><script>
      var c = document.getElementById('c');
      c.width = 20;
      c.height = 20;
      var ctx = c.getContext('2d');
      ctx.fillStyle = '#ff0000';
      ctx.fill(new Path2D('M 0 0 L 20 0 L 20 20 L 0 20 Z'));
      globalThis.__cw = c.width;
      globalThis.__attr = c.getAttribute('data-jawn-canvas');
    </script></body></html>"#;
    let mut page = Page::parse(html);
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let policy = PagePolicy::first_party();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &policy, 0)
        .expect("page runs");
    assert!(
        report.ok(),
        "script failures: {:?}",
        report.failures
    );
    assert_eq!(runtime.eval("globalThis.__cw").unwrap(), JsValue::Number(20.0));
    assert!(
        runtime
            .eval("globalThis.__attr !== null && globalThis.__attr !== undefined && String(globalThis.__attr).length > 0")
            .unwrap()
            .as_bool()
            .unwrap_or(false),
        "canvas publishes data-jawn-canvas so layout paints it"
    );
    let frame = page.frame(20, 20);
    let pixel = frame.pixel(5, 5);
    assert_eq!(
        (pixel.r, pixel.g, pixel.b, pixel.a),
        (255, 0, 0, 255),
        "the canvas element's red fill reaches the page frame"
    );
}

#[test]
fn pointer_input_reaches_js_listeners_for_the_floating_companion() {
    let html = r#"<html><head><style>
        html, body { margin: 0; padding: 0; }
        #pad { position: absolute; left: 0; top: 0; width: 40px; height: 40px; }
      </style></head><body><div id="pad"></div><script>
      globalThis.__events = [];
      var pad = document.getElementById('pad');
      pad.addEventListener('pointerdown', function (e) {
        globalThis.__events.push('down:' + e.clientX + ',' + e.clientY + ':' + e.target.id);
      });
      pad.addEventListener('pointermove', function (e) {
        globalThis.__events.push('move:' + e.clientX + ',' + e.clientY);
      });
      document.addEventListener('pointerup', function (e) {
        globalThis.__events.push('up:' + e.clientX + ',' + e.clientY);
      });
    </script></body></html>"#;
    let mut page = Page::parse(html);
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let policy = PagePolicy::first_party();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &policy, 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    let boxes = layout_element_boxes(&page.document(), &page.stylesheet, 40, 40);
    assert!(page.handle_input_to_js(
        &mut *runtime,
        &boxes,
        &InputEvent::PointerButton {
            x: 10,
            y: 10,
            button: PointerButton::Left,
            pressed: true,
        }
    ));
    assert!(page.handle_input_to_js(
        &mut *runtime,
        &boxes,
        &InputEvent::PointerMove { x: 20, y: 12 }
    ));
    assert!(page.handle_input_to_js(
        &mut *runtime,
        &boxes,
        &InputEvent::PointerButton {
            x: 20,
            y: 12,
            button: PointerButton::Left,
            pressed: false,
        }
    ));
    assert_eq!(
        runtime.eval("globalThis.__events.join('|')").unwrap(),
        JsValue::String("down:10,10:pad|move:20,12|up:20,12".to_string())
    );
}


#[test]
fn canvas_gets_mouse_events_scaled_offsets_and_release_click() {
    // (job 00000660) Mouse compatibility events, click on release, and
    // offsetX/Y scaled from CSS pixels to canvas backing pixels.
    let html = r#"<html><head><style>
        html, body { margin: 0; padding: 0; }
        #cv { position: absolute; left: 0; top: 0; width: 150px; height: 75px; }
      </style></head><body><canvas id="cv" width="300" height="150"></canvas><script>
      globalThis.__events = [];
      var cv = document.getElementById('cv');
      cv.addEventListener('mousedown', function (e) {
        globalThis.__events.push('mdown:' + e.offsetX + ',' + e.offsetY);
      });
      cv.addEventListener('mousemove', function (e) {
        globalThis.__events.push('mmove:' + e.offsetX + ',' + e.offsetY);
      });
      cv.addEventListener('mouseup', function (e) {
        globalThis.__events.push('mup:' + e.offsetX + ',' + e.offsetY);
      });
      cv.addEventListener('click', function (e) {
        globalThis.__events.push('click:' + e.offsetX + ',' + e.offsetY);
      });
      cv.addEventListener('dblclick', function () {
        globalThis.__events.push('dblclick');
      });
    </script></body></html>"#;
    let mut page = Page::parse(html);
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let policy = PagePolicy::first_party();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &policy, 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    let boxes = layout_element_boxes(&page.document(), &page.stylesheet, 200, 200);
    let press = |page: &mut Page, runtime: &mut dyn jawn_web::JsRuntime, x: i32, y: i32| {
        assert!(page.handle_input_to_js(
            runtime,
            &boxes,
            &InputEvent::PointerButton {
                x,
                y,
                button: PointerButton::Left,
                pressed: true,
            }
        ));
    };
    let release = |page: &mut Page, runtime: &mut dyn jawn_web::JsRuntime, x: i32, y: i32| {
        assert!(page.handle_input_to_js(
            runtime,
            &boxes,
            &InputEvent::PointerButton {
                x,
                y,
                button: PointerButton::Left,
                pressed: false,
            }
        ));
    };
    // Press inside, drag outside (still targets the canvas), release
    // outside: mouseup reaches the canvas, click does not.
    press(&mut page, &mut *runtime, 20, 10);
    assert!(page.handle_input_to_js(
        &mut *runtime,
        &boxes,
        &InputEvent::PointerMove { x: 500, y: 500 }
    ));
    release(&mut page, &mut *runtime, 500, 500);
    // Full press+release inside: click. Again within 500ms: dblclick.
    press(&mut page, &mut *runtime, 20, 10);
    release(&mut page, &mut *runtime, 20, 10);
    press(&mut page, &mut *runtime, 20, 10);
    release(&mut page, &mut *runtime, 20, 10);
    assert_eq!(
        runtime.eval("globalThis.__events.join('|')").unwrap(),
        JsValue::String(
            "mdown:40,20|mmove:1000,1000|mup:1000,1000|mdown:40,20|mup:40,20|click:40,20|mdown:40,20|mup:40,20|click:40,20|dblclick"
                .to_string()
        )
    );
}


#[test]
fn delegated_dblclick_uses_the_queued_input_time_across_a_slow_pump_turn() {
    // (job 00001039) The Manager binds `$(document).on('dblclick', '.background',
    // printerBackgroundDblClick)` and nowResetter runs only if the delegated
    // dblclick reaches the page. The host worker stamps each queued input with
    // Instant::now(); click/dblclick synthesis must time the two clicks from
    // that enqueue stamp, not from when the worker got around to processing
    // them: a 0.3-5.2 s pump turn between release 1 and release 2 used to make
    // an 80 ms xdotool double-click look >500 ms old and drop the dblclick.
    let html = r#"<html><head><style>
        html, body { margin: 0; padding: 0; }
        #cv { position: absolute; left: 0; top: 0; width: 150px; height: 75px; }
      </style></head><body><canvas id="cv" class="background" width="300" height="150"></canvas><script>
      globalThis.__clicks = 0;
      globalThis.__dbl = [];
      $(document).on('click', '.background', function () { globalThis.__clicks++; });
      $(document).on('dblclick', '.background', function (e) {
        globalThis.__dbl.push(String(this && this.id) + ':' + String(e.target && e.target.id) + ':' + e.type);
      });
    </script></body></html>"#;
    let mut page = Page::parse(html);
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let policy = PagePolicy::first_party();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &policy, 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    let boxes = layout_element_boxes(&page.document(), &page.stylesheet, 200, 200);
    let click = |page: &mut Page,
                 runtime: &mut dyn jawn_web::JsRuntime,
                 at: std::time::Instant,
                 pressed: bool| {
        page.dom.set_input_time(Some(at));
        assert!(page.handle_input_to_js(
            runtime,
            &boxes,
            &InputEvent::PointerButton {
                x: 20,
                y: 10,
                button: PointerButton::Left,
                pressed,
            }
        ));
        page.dom.set_input_time(None);
    };
    let t0 = std::time::Instant::now();
    click(&mut page, &mut *runtime, t0, true);
    click(&mut page, &mut *runtime, t0 + std::time::Duration::from_millis(40), false);
    click(&mut page, &mut *runtime, t0 + std::time::Duration::from_millis(80), true);
    click(&mut page, &mut *runtime, t0 + std::time::Duration::from_millis(120), false);
    assert_eq!(runtime.eval("globalThis.__clicks").unwrap(), JsValue::Number(2.0));
    assert_eq!(
        runtime.eval("globalThis.__dbl.join('|')").unwrap(),
        JsValue::String("cv:cv:dblclick".to_string())
    );

    // A slow pump turn sits between release 1 and release 2: the queued
    // stamps are still 80 ms apart even though the wall clock is not.
    runtime.eval("globalThis.__clicks = 0; globalThis.__dbl = [];").unwrap();
    let t1 = t0 + std::time::Duration::from_millis(2000);
    click(&mut page, &mut *runtime, t1 + std::time::Duration::from_millis(80), true);
    click(&mut page, &mut *runtime, t1 + std::time::Duration::from_millis(120), false);
    std::thread::sleep(std::time::Duration::from_millis(620));
    click(&mut page, &mut *runtime, t1 + std::time::Duration::from_millis(160), true);
    click(&mut page, &mut *runtime, t1 + std::time::Duration::from_millis(200), false);
    assert_eq!(runtime.eval("globalThis.__clicks").unwrap(), JsValue::Number(2.0));
    assert_eq!(
        runtime.eval("globalThis.__dbl.join('|')").unwrap(),
        JsValue::String("cv:cv:dblclick".to_string())
    );
}
