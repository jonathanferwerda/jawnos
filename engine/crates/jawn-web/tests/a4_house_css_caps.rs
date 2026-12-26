//! A4.4 house CSS/display policy caps integration test.
//!
//! Untrusted pages (the house user stylesheet) get a readable font floor, no
//! pinned `position: fixed` overlays, scrollable html/body and hidden 1 px
//! tracking pixels; first-party pages keep their author styles unchanged.

use std::collections::HashMap;

use jawn_web::{HostFunction, JsError, JsRuntime, JsValue, Page, PagePolicy};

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

    fn record(&mut self, key: &str, name: &str, args: &[JsValue]) {
        let value = match self.call_host(name, args) {
            Ok(value) => value.as_str().unwrap_or("").to_string(),
            Err(error) => format!("ERR: {}", error.message),
        };
        self.probes.insert(key.to_string(), value);
    }
}

impl JsRuntime for ProbeRuntime {
    fn name(&self) -> &str {
        "house-css-probe"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        if source.contains("probe_house") {
            let document = self.call_host("__jawn_dom_document", &[])?;
            for id in ["body", "fixed", "tiny", "pixel"] {
                let node = self.call_host(
                    "__jawn_dom_get_element_by_id",
                    &[document.clone(), id.into()],
                )?;
                if node.as_f64().unwrap_or(-1.0) >= 0.0 {
                    self.record(id, "__jawn_dom_computed_style", &[node.clone()]);
                }
            }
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

const PAGE: &str = "<style>\
  body { overflow: hidden; margin: 0; font-size: 7px; }\
  #fixed { position: fixed; top: 0; left: 0; width: 200px; height: 200px; }\
  #tiny { font-size: 7px; }\
</style>\
<body id=\"body\"><div id=\"fixed\">overlay</div><div id=\"tiny\">small</div>\
<img id=\"pixel\" style=\"width:1px;height:1px\">\
<script>probe_house()</script></body>";

fn run_probe(policy: PagePolicy, url: &str) -> HashMap<String, String> {
    let mut page = Page::parse(PAGE);
    page.set_viewport(300, 200);
    let mut runtime = ProbeRuntime::new();
    page.run_page(url, &mut runtime, &policy, 0).unwrap();
    runtime.probes
}

#[test]
fn untrusted_pages_get_the_house_display_caps() {
    let probes = run_probe(PagePolicy::untrusted(), "https://outsider.test/page");
    let body = probes.get("body").expect("body computed style");
    assert!(
        body.contains("\"overflow\":\"auto\""),
        "scroll-jacking is overridden: {body}"
    );
    let fixed = probes.get("fixed").expect("fixed computed style");
    assert!(
        fixed.contains("\"position\":\"static\""),
        "fixed overlays are not pinned: {fixed}"
    );
    let tiny = probes.get("tiny").expect("tiny computed style");
    assert!(
        tiny.contains("\"fontSize\":\"14px\""),
        "font-size floor applied: {tiny}"
    );
    let pixel = probes.get("pixel").expect("pixel computed style");
    assert!(
        pixel.contains("\"display\":\"none\""),
        "1px tracking pixel hidden: {pixel}"
    );
}

#[test]
fn first_party_pages_keep_author_styles() {
    let probes = run_probe(PagePolicy::first_party(), "https://jawnos.test/manager");
    let body = probes.get("body").expect("body computed style");
    assert!(
        body.contains("\"overflow\":\"hidden\""),
        "author overflow kept: {body}"
    );
    let fixed = probes.get("fixed").expect("fixed computed style");
    assert!(
        fixed.contains("\"position\":\"fixed\""),
        "author fixed position kept: {fixed}"
    );
    let tiny = probes.get("tiny").expect("tiny computed style");
    assert!(
        tiny.contains("\"fontSize\":\"7px\""),
        "author font-size kept: {tiny}"
    );
    let pixel = probes.get("pixel").expect("pixel computed style");
    assert!(
        !pixel.contains("\"display\":\"none\""),
        "author image kept: {pixel}"
    );
}
