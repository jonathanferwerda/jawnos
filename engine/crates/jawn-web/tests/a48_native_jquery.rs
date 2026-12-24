//! A4.8 native jQuery-compatible core tests.
//!
//! The default build checks that the DOM installer registers the native
//! `__jawn_jquery_*` functions and evaluates the collection shim; the
//! `#[cfg(feature = "jawnjs")]` block runs the core through the real own
//! runtime and a live `Dom`.

use jawn_web::{HostFunction, JsError, JsRuntime, JsValue, Page, PagePolicy};

#[derive(Default)]
struct RecorderRuntime {
    hosts: Vec<String>,
    evals: Vec<String>,
}

impl JsRuntime for RecorderRuntime {
    fn name(&self) -> &str {
        "recorder"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        self.evals.push(source.to_string());
        Ok(JsValue::Undefined)
    }

    fn define_host_function(&mut self, name: &str, _func: HostFunction) -> Result<(), JsError> {
        self.hosts.push(name.to_string());
        Ok(())
    }

    fn call_global(&mut self, _name: &str, _args: &[JsValue]) -> Result<JsValue, JsError> {
        Ok(JsValue::Undefined)
    }
}

#[test]
fn page_dom_install_registers_the_native_jquery_core() {
    let mut page = Page::parse("<div id=\"app\"><p>hi</p></div>");
    let policy = PagePolicy::first_party();
    let mut runtime = RecorderRuntime::default();
    page.run_page("https://jawnos.test/manager", &mut runtime, &policy, 0)
        .expect("page binding installs");
    for name in [
        "__jawn_jquery_select",
        "__jawn_jquery_filter",
        "__jawn_jquery_matches_any",
        "__jawn_jquery_closest",
        "__jawn_jquery_children",
        "__jawn_jquery_parents",
        "__jawn_jquery_contains",
    ] {
        assert!(
            runtime.hosts.iter().any(|have| have == name),
            "missing native jQuery host: {name}"
        );
    }
    assert!(
        runtime
            .evals
            .iter()
            .any(|source| source.contains("g.$ = jQuery") && source.contains("jawnos-native-1")),
        "the jQuery collection shim was not evaluated"
    );
}

#[cfg(feature = "jawnjs")]
mod jawnjs_core {
    use super::*;
    use jawn_web::select_runtime;

    #[test]
    fn jawnjs_runs_the_native_jquery_core() {
        let html = r#"<html><body>
<div id="list"><p class="item" data-id="7">one</p><p class="item">two</p><span>three</span></div>
<script>
  var result = [];
  var items = $('#list .item');
  result.push(items.length);
  items.first().attr('data-seen', 'yes').addClass('on');
  result.push(items.first().attr('data-seen'));
  result.push($('#list p').text());
  result.push($('#list .item').eq(1).text());
  result.push($('#list').find('.item').length);
  result.push($('#list .item').closest('#list').attr('id'));
  result.push($('.item').filter('.on').length);
  result.push($('.item').is('.item'));
  result.push($('#list .item').data('id'));
  var clicked = 0;
  $('#list').on('click', '.item', function () {
    clicked++;
    $(this).toggleClass('clicked');
  });
  document.querySelector('.item').dispatchEvent(new Event('click', { bubbles: true }));
  result.push(clicked);
  result.push($('#list .item').first().hasClass('clicked'));
  $('#list').append('<p class="item">four</p>');
  result.push($('#list .item').length);
  result.push($.trim('  hi  '));
  result.push($.isArray([1, 2]));
  result.push($.grep([1, 2, 3], function (v) { return v > 1; }).length);
  var ext = $.extend({}, { a: 1 }, { b: 2 });
  result.push(ext.a + ext.b);
  $('#list .item').first().css('color', 'red');
  result.push($('#list .item').first().css('color'));
  $('#list span').remove();
  result.push($('#list').children().length);
  $(function () { globalThis.__jq_ready = true; });
  globalThis.__jq_result = result.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_result").unwrap(),
            JsValue::String("2|yes|onetwo|two|2|list|1|true|7|1|true|3|hi|true|2|3|red|3".to_string())
        );
        assert_eq!(runtime.eval("globalThis.__jq_ready").unwrap(), JsValue::Bool(true));
    }
}
