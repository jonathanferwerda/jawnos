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
