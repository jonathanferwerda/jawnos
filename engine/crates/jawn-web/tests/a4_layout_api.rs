//! A4.3 layout-visible API integration test.
//!
//! Drives `getBoundingClientRect`, `clientWidth`/`clientHeight`, `innerWidth`/
//! `innerHeight` and `getComputedStyle` through the installed DOM host
//! functions while a script turn is live, checking the boxes and styles
//! `jawn-web` actually laid out (including relative offsets, inline-block
//! placement and the house user stylesheet).

use std::collections::HashMap;

use jawn_web::{
    DOM_SHIM_JS, HostFunction, JsError, JsRuntime, JsValue, Page, PagePolicy,
};

struct ProbeRuntime {
    host: HashMap<String, HostFunction>,
    probes: HashMap<String, String>,
}

impl ProbeRuntime {
    fn new() -> ProbeRuntime {
        ProbeRuntime {
            host: HashMap::new(),
            probes: HashMap::new(),
        }
    }

    fn call_host(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        let func = self
            .host
            .get_mut(name)
            .ok_or_else(|| JsError::new(format!("missing host function {name}")))?;
        func(args)
    }

    fn probe(&mut self, name: &str, args: &[JsValue]) {
        let value = match self.call_host(name, args) {
            Ok(value) => value.as_str().unwrap_or("").to_string(),
            Err(error) => format!("ERR: {}", error.message),
        };
        self.probes.insert(name.to_string(), value);
    }
}

impl JsRuntime for ProbeRuntime {
    fn name(&self) -> &str {
        "layout-probe"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        if source.contains("probe_layout") {
            let document = self.call_host("__jawn_dom_document", &[])?;
            let node = self.call_host(
                "__jawn_dom_get_element_by_id",
                &[document.clone(), "box".into()],
            )?;
            if node.as_f64().unwrap_or(-1.0) >= 0.0 {
                self.probe("__jawn_dom_bounding_rect", &[node.clone()]);
                self.probe("__jawn_dom_client_metrics", &[node.clone()]);
                self.probe("__jawn_dom_computed_style", &[node.clone()]);
            }
            self.probe("__jawn_dom_viewport", &[]);
        }
        Ok(JsValue::Undefined)
    }

    fn define_host_function(
        &mut self,
        name: &str,
        func: HostFunction,
    ) -> Result<(), JsError> {
        self.host.insert(name.to_string(), func);
        Ok(())
    }

    fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        if self.host.contains_key(name) {
            self.call_host(name, args)
        } else {
            Ok(JsValue::Undefined)
        }
    }
}

fn run_probe(html: &str, width: i32, height: i32) -> (ProbeRuntime, Page) {
    let mut page = Page::parse(html);
    page.set_viewport(width, height);
    let mut runtime = ProbeRuntime::new();
    let policy = PagePolicy::first_party();
    page.run_page("https://jawnos.test/manager", &mut runtime, &policy, 0)
        .unwrap();
    (runtime, page)
}

#[test]
fn bounding_rect_client_metrics_and_computed_style_match_the_layout() {
    let (runtime, _page) = run_probe(
        "<style>\
           body { margin: 0; }\
           .box { display: block; width: 100px; height: 40px; margin: 10px; padding: 5px; border: 2px solid #000000; color: #112233; font-size: 21px; }\
         </style>\
         <body><div id=\"box\" class=\"box\"></div><script>probe_layout()</script></body>",
        300,
        200,
    );
    assert_eq!(
        runtime.probes.get("__jawn_dom_bounding_rect").map(String::as_str),
        Some("{\"x\":10,\"y\":10,\"width\":114,\"height\":54,\"top\":10,\"left\":10,\"right\":124,\"bottom\":64}"),
        "{:?}",
        runtime.probes
    );
    assert_eq!(
        runtime.probes.get("__jawn_dom_client_metrics").map(String::as_str),
        Some("{\"width\":110,\"height\":50}"),
        "{:?}",
        runtime.probes
    );
    assert_eq!(
        runtime.probes.get("__jawn_dom_viewport").map(String::as_str),
        Some("{\"width\":300,\"height\":200}")
    );
    let style = runtime
        .probes
        .get("__jawn_dom_computed_style")
        .expect("computed style probe ran");
    for needle in [
        "\"display\":\"block\"",
        "\"width\":\"100px\"",
        "\"height\":\"40px\"",
        "\"paddingTop\":\"5px\"",
        "\"borderTopWidth\":\"2px\"",
        "\"marginLeft\":\"10px\"",
        "\"color\":\"#112233ff\"",
        "\"fontSize\":\"21px\"",
        "\"boxSizing\":\"content-box\"",
    ] {
        assert!(style.contains(needle), "{needle} missing from {style}");
    }
}

#[test]
fn relative_offsets_and_inline_block_placement_are_reported() {
    let (relative, _) = run_probe(
        "<style>body { margin: 0; } .rel { position: relative; top: 5px; left: 7px; width: 50px; height: 20px; }</style>\
         <body><div id=\"box\" class=\"rel\"></div><script>probe_layout()</script></body>",
        200,
        100,
    );
    assert_eq!(
        relative.probes.get("__jawn_dom_bounding_rect").map(String::as_str),
        Some("{\"x\":7,\"y\":5,\"width\":50,\"height\":20,\"top\":5,\"left\":7,\"right\":57,\"bottom\":25}"),
        "{:?}",
        relative.probes
    );

    let (inline, _) = run_probe(
        "<style>body { margin: 0; } .wrap { padding-left: 20px; } .ib { display: inline-block; width: 40px; height: 10px; }</style>\
         <body><div class=\"wrap\"><div id=\"box\" class=\"ib\"></div></div><script>probe_layout()</script></body>",
        200,
        100,
    );
    let rect = inline.probes.get("__jawn_dom_bounding_rect").unwrap();
    assert!(rect.contains("\"x\":20") && rect.contains("\"width\":40") && rect.contains("\"height\":10"), "{rect}");
}

#[test]
fn house_stylesheet_overrides_show_in_computed_style() {
    let mut page = Page::parse(
        "<style>body { color: #000000; }</style><body id=\"box\"><script>probe_layout()</script></body>",
    );
    page.set_viewport(200, 100);
    let mut runtime = ProbeRuntime::new();
    let policy = PagePolicy::untrusted();
    page.run_page("https://jawnos.test/manager", &mut runtime, &policy, 0)
        .unwrap();
    let style = runtime
        .probes
        .get("__jawn_dom_computed_style")
        .expect("computed style probe ran");
    assert!(style.contains("\"color\":\"#111111ff\""), "{style}");
}

#[cfg(feature = "jawnjs")]
#[test]
fn get_computed_style_offers_get_property_value_and_custom_properties() {
    let mut page = Page::parse(
        "<style>\
           body { --brand: #ff0000; }\
           .box { display: block; width: 100px; color: #112233; --accent: #00ff00; }\
         </style>\
         <body><div id=\"box\" class=\"box\"></div><script>\
           var box = document.getElementById('box');\
           var cs = getComputedStyle(box);\
           globalThis.__probe = [cs.getPropertyValue('display'), cs.getPropertyValue('width'), cs.getPropertyValue('color'), cs.getPropertyValue('--accent'), cs.getPropertyValue('--brand'), cs.getPropertyValue('--missing'), typeof cs.getPropertyValue].join('|');\
           globalThis.__probe_empty = getComputedStyle(null).getPropertyValue('display');\
         </script></body>",
    );
    page.set_viewport(200, 100);
    let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
    let policy = PagePolicy::first_party();
    let report = page
        .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
        .unwrap();
    assert!(report.ok(), "script failures: {:?}", report.failures);
    assert_eq!(
        runtime
            .eval("globalThis.__probe")
            .unwrap()
            .as_str()
            .map(str::to_string),
        Some("block|100px|#112233ff|#00ff00|#ff0000||function".to_string())
    );
    assert_eq!(
        runtime
            .eval("globalThis.__probe_empty")
            .unwrap()
            .as_str()
            .map(str::to_string),
        Some(String::new())
    );
}

#[cfg(feature = "jawnjs")]
#[test]
fn elements_from_point_returns_the_hit_stack() {
    let mut page = Page::parse(
        "<body style=\"margin:0\">\
           <div id=\"a\" style=\"position:absolute;left:0;top:0;width:120px;height:80px\"></div>\
           <div id=\"b\" style=\"position:absolute;left:10px;top:10px;width:40px;height:30px\"></div>\
           <script>\
             var stack = document.elementsFromPoint(20, 20);\
             var names = [];\
             for (var i = 0; i < stack.length; i++) { names.push(String(stack[i].id || stack[i].tagName).toLowerCase()); }\
             var top = document.elementFromPoint(20, 20);\
             var outside = document.elementFromPoint(400, 300);\
             globalThis.__points = [top && top.id, names.join(','), outside === null].join('|');\
           </script></body>",
    );
    page.set_viewport(200, 100);
    let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
    let policy = PagePolicy::first_party();
    let report = page
        .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
        .unwrap();
    assert!(report.ok(), "script failures: {:?}", report.failures);
    assert_eq!(
        runtime
            .eval("globalThis.__points")
            .unwrap()
            .as_str()
            .map(str::to_string),
        Some("b|b,body|true".to_string())
    );
}

#[cfg(feature = "jawnjs")]
#[test]
fn percentage_and_fixed_heights_hold_the_companion_box() {
    let mut page = Page::parse(
        "<body style=\"margin:0\">\
           <div id=\"d\" style=\"position:fixed;left:10px;top:10px;width:72px;height:86px\">\
             <span id=\"s\" style=\"display:block;width:100%;height:100%\">\
               <svg id=\"v\" viewBox=\"0 0 200 240\" style=\"display:block;width:100%;height:100%\"></svg>\
             </span>\
           </div>\
           <script>\
             var out = [];\
             var ids = ['d', 's', 'v'];\
             for (var i = 0; i < ids.length; i++) {\
               var r = document.getElementById(ids[i]).getBoundingClientRect();\
               out.push(r.width + 'x' + r.height);\
             }\
             globalThis.__heights = out.join(',');\
           </script></body>",
    );
    page.set_viewport(200, 200);
    let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
    let policy = PagePolicy::first_party();
    let report = page
        .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
        .unwrap();
    assert!(report.ok(), "script failures: {:?}", report.failures);
    assert_eq!(
        runtime
            .eval("globalThis.__heights")
            .unwrap()
            .as_str()
            .map(str::to_string),
        Some("72x86,72x86,72x86".to_string())
    );
}

#[cfg(feature = "jawnjs")]
#[test]
fn document_element_client_height_is_the_viewport() {
    // jQuery's $(window).height() reads documentElement.clientHeight; it must be
    // the viewport, not the laid-out html box (the Manager's desk canvas was
    // sized to 72px — job 00000458).
    let mut page = Page::parse(
        "<body style=\"margin:0\"><div id=\"short\">x</div>\
           <script>\
             var d = document.documentElement;\
             globalThis.__client = d.clientWidth + 'x' + d.clientHeight;\
           </script></body>",
    );
    page.set_viewport(1280, 800);
    let mut runtime = jawn_web::select_runtime(Some("jawnjs")).unwrap();
    let policy = PagePolicy::first_party();
    let report = page
        .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
        .unwrap();
    assert!(report.ok(), "script failures: {:?}", report.failures);
    assert_eq!(
        runtime
            .eval("globalThis.__client")
            .unwrap()
            .as_str()
            .map(str::to_string),
        Some("1280x800".to_string())
    );
}

#[test]
fn viewport_tracks_scene_frame_and_height_and_shim_exposes_the_api() {
    let page = Page::parse("<body><div id=\"box\"></div></body>");
    assert_eq!(page.viewport(), (480, 320));
    let _ = page.frame(123, 45);
    assert_eq!(page.viewport(), (123, 45));
    let _ = page.scene(200, 80);
    assert_eq!(page.viewport(), (200, 80));
    let _ = page.height(640);
    assert_eq!(page.viewport(), (640, 80));
    for needle in [
        "getBoundingClientRect",
        "getClientRects",
        "clientWidth",
        "clientHeight",
        "getComputedStyle",
        "innerWidth",
        "innerHeight",
    ] {
        assert!(DOM_SHIM_JS.contains(needle), "shim missing {needle}");
    }
}
