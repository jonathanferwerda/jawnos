//! `Image` loading and `ctx.drawImage(Image)` under the `jawnjs` feature.
//!
//! The painted Guide rigs (public/js/manager/persona_canvas.js) load raster
//! layers with `new Image()`, set `.src` to `/images/characters/...png`, wait
//! for `.onload` and paint with `ctx.drawImage(img, x, y, w, h)`. This test
//! covers a data URL and a same-origin path through the page network.
//!
//! Run with: `cargo test --features jawnjs -p jawn-web --test raster_image`

#![cfg(feature = "jawnjs")]

use jawn_web::{
    base64_encode, select_runtime, HeaderMap, HttpResponse, JsValue, Network, Page, PagePolicy,
    ScriptedTransport,
};

/// A 2x2 bottom-up 24-bit BMP: top row blue, white; bottom row red, green.
fn bmp_2x2() -> Vec<u8> {
    let mut bmp = vec![0u8; 54];
    bmp[0] = b'B';
    bmp[1] = b'M';
    bmp[10..14].copy_from_slice(&54u32.to_le_bytes());
    bmp[14..18].copy_from_slice(&40u32.to_le_bytes());
    bmp[18..22].copy_from_slice(&2i32.to_le_bytes());
    bmp[22..26].copy_from_slice(&2i32.to_le_bytes());
    bmp[26..28].copy_from_slice(&1u16.to_le_bytes());
    bmp[28..30].copy_from_slice(&24u16.to_le_bytes());
    // Bottom row first: BGR red, BGR green, 2 pad bytes.
    bmp.extend_from_slice(&[0, 0, 255, 0, 255, 0, 0, 0]);
    // Top row: BGR blue, BGR white, 2 pad bytes.
    bmp.extend_from_slice(&[255, 0, 0, 255, 255, 255, 0, 0]);
    bmp
}

fn page_html(src_expression: &str) -> String {
    format!(
        r#"<html><head><style>
        html, body {{ margin: 0; padding: 0; }}
        canvas {{ display: block; width: 4px; height: 4px; }}
      </style></head><body><canvas id="c"></canvas><script>
      var c = document.getElementById('c');
      c.width = 4;
      c.height = 4;
      var ctx = c.getContext('2d');
      globalThis.__loaded = '';
      globalThis.__drawn = 0;
      globalThis.__error = '';
      var img = new Image();
      img.onload = function () {{
        globalThis.__loaded = img.naturalWidth + 'x' + img.naturalHeight;
        ctx.drawImage(img, 0, 0, 4, 4);
        globalThis.__drawn = 1;
      }};
      img.onerror = function () {{ globalThis.__error = String(img.src); }};
      img.src = {src_expression};
    </script></body></html>"#
    )
}

#[test]
fn image_from_data_url_draws_into_the_canvas() {
    let bmp = bmp_2x2();
    let url = format!("data:image/bmp;base64,{}", base64_encode(&bmp));
    let url_json = serde_json_string(&url);
    let mut page = Page::parse(&page_html(&url_json));
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &PagePolicy::first_party(), 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    runtime.drain_jobs().unwrap();
    assert_eq!(
        runtime.eval("globalThis.__loaded").unwrap(),
        JsValue::String("2x2".to_string())
    );
    assert_eq!(runtime.eval("globalThis.__drawn").unwrap(), JsValue::Number(1.0));
    assert_eq!(
        runtime.eval("globalThis.__error").unwrap(),
        JsValue::String(String::new())
    );
    let frame = page.frame(4, 4);
    let blue = frame.pixel(0, 0);
    assert_eq!((blue.r, blue.g, blue.b), (0, 0, 255), "top-left is blue");
    let white = frame.pixel(3, 0);
    assert_eq!((white.r, white.g, white.b), (255, 255, 255), "top-right is white");
    let red = frame.pixel(0, 3);
    assert_eq!((red.r, red.g, red.b), (255, 0, 0), "bottom-left is red");
    let green = frame.pixel(3, 3);
    assert_eq!((green.r, green.g, green.b), (0, 255, 0), "bottom-right is green");
}

#[test]
fn image_from_same_origin_path_fetches_decodes_and_draws() {
    let bmp = bmp_2x2();
    let mut headers = HeaderMap::new();
    headers.insert("content-type", "image/bmp");
    let response = HttpResponse {
        status: 200,
        status_text: "OK".to_string(),
        headers,
        body: bmp,
        url: "http://127.0.0.1:9000/images/characters/test.bmp".to_string(),
        from_cache: false,
    };
    let mut page = Page::parse(&page_html("'/images/characters/test.bmp'"));
    page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(response)]));
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &PagePolicy::first_party(), 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    runtime.drain_jobs().unwrap();
    assert_eq!(
        runtime.eval("globalThis.__loaded").unwrap(),
        JsValue::String("2x2".to_string())
    );
    assert_eq!(runtime.eval("globalThis.__drawn").unwrap(), JsValue::Number(1.0));
    let frame = page.frame(4, 4);
    let blue = frame.pixel(0, 0);
    assert_eq!((blue.r, blue.g, blue.b), (0, 0, 255));
    let green = frame.pixel(3, 3);
    assert_eq!((green.r, green.g, green.b), (0, 255, 0));
}

#[test]
fn bad_image_fires_onerror_without_drawing() {
    let mut page = Page::parse(&page_html("'data:image/png;base64,!!!'"));
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &PagePolicy::first_party(), 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    runtime.drain_jobs().unwrap();
    assert_eq!(runtime.eval("globalThis.__drawn").unwrap(), JsValue::Number(0.0));
    assert_eq!(
        runtime.eval("globalThis.__loaded").unwrap(),
        JsValue::String(String::new())
    );
    assert_eq!(
        runtime.eval("globalThis.__error").unwrap(),
        JsValue::String("data:image/png;base64,!!!".to_string())
    );
}

#[test]
fn create_image_bitmap_from_data_url_draws_and_rejects_bad_input() {
    let url = bmp_data_url();
    let url_json = serde_json_string(&url);
    let html = format!(
        r#"<html><body><canvas id="c"></canvas><script>
      var c = document.getElementById('c');
      c.width = 4; c.height = 4;
      var ctx = c.getContext('2d');
      globalThis.__loaded = '';
      globalThis.__drawn = 0;
      globalThis.__rejected = 0;
      globalThis.__unexpected = 0;
      createImageBitmap({url_json}).then(function (b) {{
        globalThis.__loaded = b.width + 'x' + b.height;
        ctx.drawImage(b, 0, 0, 4, 4);
        globalThis.__drawn = 1;
        b.close();
        return createImageBitmap({{}});
      }}).then(function () {{
        globalThis.__unexpected = 1;
      }}, function () {{
        globalThis.__rejected = 1;
      }});
      </script></body></html>"#,
        url_json = url_json
    );
    let mut page = Page::parse(&html);
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &PagePolicy::first_party(), 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    runtime.drain_jobs().unwrap();
    assert_eq!(
        runtime.eval("globalThis.__loaded").unwrap(),
        JsValue::String("2x2".to_string())
    );
    assert_eq!(runtime.eval("globalThis.__drawn").unwrap(), JsValue::Number(1.0));
    assert_eq!(runtime.eval("globalThis.__rejected").unwrap(), JsValue::Number(1.0));
    assert_eq!(runtime.eval("globalThis.__unexpected").unwrap(), JsValue::Number(0.0));
    let frame = page.frame(4, 4);
    let blue = frame.pixel(0, 0);
    assert_eq!((blue.r, blue.g, blue.b), (0, 0, 255));
    let green = frame.pixel(3, 3);
    assert_eq!((green.r, green.g, green.b), (0, 255, 0));
}

#[test]
fn create_image_bitmap_from_an_image_draws_into_the_canvas() {
    let url = bmp_data_url();
    let url_json = serde_json_string(&url);
    let html = format!(
        r#"<html><body><canvas id="c"></canvas><script>
      var c = document.getElementById('c');
      c.width = 4; c.height = 4;
      var ctx = c.getContext('2d');
      globalThis.__loaded = '';
      globalThis.__drawn = 0;
      var img = new Image();
      img.onload = function () {{
        createImageBitmap(img).then(function (b) {{
          globalThis.__loaded = b.width + 'x' + b.height;
          ctx.drawImage(b, 0, 0, 4, 4);
          globalThis.__drawn = 1;
        }});
      }};
      img.src = {url_json};
      </script></body></html>"#,
        url_json = url_json
    );
    let mut page = Page::parse(&html);
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &PagePolicy::first_party(), 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    runtime.drain_jobs().unwrap();
    assert_eq!(
        runtime.eval("globalThis.__loaded").unwrap(),
        JsValue::String("2x2".to_string())
    );
    assert_eq!(runtime.eval("globalThis.__drawn").unwrap(), JsValue::Number(1.0));
    let frame = page.frame(4, 4);
    let red = frame.pixel(0, 3);
    assert_eq!((red.r, red.g, red.b), (255, 0, 0));
}

fn serde_json_string(text: &str) -> String {
    let mut out = String::from("\"");
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch => out.push(ch),
        }
    }
    out.push('"');
    out
}

#[test]
fn dom_nodes_expose_owner_document_names_and_base_uri() {
    let html = r#"<html><body><svg id="s"><image href="/img.png"></image></svg><script>
      var svg = document.getElementById('s');
      var image = document.querySelector('image');
      globalThis.__dom_check = [
        String(svg.ownerDocument === document),
        typeof svg.ownerDocument.createElement,
        svg.localName,
        image.localName,
        String(svg.isConnected),
        String(image.getAttributeNS('http://www.w3.org/1999/xlink', 'href')),
        String(document.baseURI.indexOf('http://127.0.0.1:9000') === 0)
      ].join('|');
    </script></body></html>"#;
    let mut page = Page::parse(html);
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &PagePolicy::first_party(), 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    assert_eq!(
        runtime.eval("globalThis.__dom_check").unwrap(),
        JsValue::String("true|function|svg|image|true|/img.png|true".to_string())
    );
}

fn bmp_data_url() -> String {
    format!("data:image/bmp;base64,{}", base64_encode(&bmp_2x2()))
}

#[test]
fn persona_canvas_paints_a_raster_rig_in_jawn_web() {
    let src = bmp_data_url();
    let persona_canvas = include_str!("../../../../public/js/manager/persona_canvas.js");
    let html = format!(
        r#"<html><head><style>
        html, body {{ margin: 0; padding: 0; }}
        #c {{ display: block; width: 200px; height: 240px; }}
      </style></head><body>
      <svg id="thejawn-face" viewBox="0 0 200 240" data-style="raster"
           style="--thejawn-body:#7cbf3f;--thejawn-skin:#7cbf3f;--thejawn-ink:#141414;--thejawn-white:#ffffff;--thejawn-yellow:#7cbf3f">
        <g id="thejawn-rig">
          <image x="0" y="0" width="200" height="240" href="{src}"></image>
        </g>
      </svg>
      <canvas id="c"></canvas>
      <script>{persona_canvas}</script>
      <script>
        var svg = document.getElementById('thejawn-face');
        var c = document.getElementById('c');
        c.width = 200;
        c.height = 240;
        var ctx = c.getContext('2d');
        globalThis.__canvasId = Number(c.getAttribute('data-jawn-canvas'));
        globalThis.__model = thejawnCanvasBuild(svg);
        globalThis.__paintCalls = 0;
        globalThis.__paint = function () {{
          globalThis.__paintCalls++;
          thejawnCanvasPaint(ctx, globalThis.__model, {{
            mouthAperture: 0, mouthCurve: 0, mouthClose: 0,
            tilt: 0, bob: 0, sway: 0, breath: 0
          }}, {{ outfit: 'plain' }});
        }};
        setTimeout(function () {{ globalThis.__paint(); }}, 0);
      </script></body></html>"#
    );
    let mut page = Page::parse(&html);
    let mut runtime = select_runtime(Some("jawnjs")).unwrap();
    let report = page
        .run_page("http://127.0.0.1:9000/manager", &mut *runtime, &PagePolicy::first_party(), 0)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    runtime.drain_jobs().unwrap();
    page.pump_async_at(&mut *runtime, 1024, 100).unwrap();
    assert!(
        runtime
            .eval("!!globalThis.__model")
            .unwrap()
            .as_bool()
            .unwrap_or(false),
        "the raster rig compiles a canvas model"
    );
    let id = runtime
        .eval("globalThis.__canvasId")
        .unwrap()
        .as_f64()
        .expect("canvas id") as u32;
    let canvas = page.canvases.context(id).expect("canvas exists");
    let center = canvas.canvas().pixel(100, 120).expect("center pixel");
    assert!(
        center.a > 0 && center.g > 100,
        "the raster image layer paints through ctx.drawImage (got {center:?})"
    );
}
