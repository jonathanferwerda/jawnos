//! A4.8 native jQuery-compatible core tests.
//!
//! The default build checks that the DOM installer registers the native
//! `__jawn_jquery_*` functions and evaluates the collection shim; the
//! `#[cfg(feature = "jawnjs")]` block runs the core through the real own
//! runtime and a live `Dom`.

use jawn_web::{HostFunction, JQueryPolicy, JsError, JsRuntime, JsValue, Page, PagePolicy, JQUERY_VERSION};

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

#[test]
fn jquery_policy_gates_install_by_origin_and_reports_capability() {
    let html = "<div id=\"app\">hi</div>";
    let url = "https://allowed.test/page";

    let mut denied = PagePolicy::first_party();
    denied.jquery = JQueryPolicy::disabled();
    let mut page = Page::parse(html);
    let mut runtime = RecorderRuntime::default();
    page.run_page(url, &mut runtime, &denied, 0).unwrap();
    assert!(
        !runtime.hosts.iter().any(|name| name.starts_with("__jawn_jquery_")),
        "disabled policy must not register native jQuery hosts"
    );
    assert!(!page.jquery_enabled(url));
    let report = page.jquery_capability_report(url);
    assert!(report.contains("\"enabled\":false"), "{report}");
    assert!(report.contains(JQUERY_VERSION), "{report}");
    assert!(report.contains("\"ajax\"") && report.contains("\"effects\""), "{report}");

    let mut listed = PagePolicy::untrusted();
    listed.jquery = JQueryPolicy::house().allow_origin("https://allowed.test");
    let mut allowed_page = Page::parse(html);
    let mut allowed_runtime = RecorderRuntime::default();
    allowed_page
        .run_page(url, &mut allowed_runtime, &listed, 0)
        .unwrap();
    assert!(
        allowed_runtime
            .hosts
            .iter()
            .any(|name| name == "__jawn_jquery_select"),
        "allowed origin must register the native jQuery hosts"
    );
    assert!(allowed_runtime
        .hosts
        .iter()
        .any(|name| name == "__jawn_jquery_limits"));
    assert!(allowed_page.jquery_enabled(url));
    assert!(allowed_page
        .jquery_capability_report(url)
        .contains("\"enabled\":true"));

    let mut other_page = Page::parse(html);
    let mut other_runtime = RecorderRuntime::default();
    other_page
        .run_page("https://other.test/page", &mut other_runtime, &listed, 0)
        .unwrap();
    assert!(
        !other_runtime
            .hosts
            .iter()
            .any(|name| name == "__jawn_jquery_select"),
        "an origin outside the allowlist must not install jQuery"
    );
    assert!(!other_page.jquery_enabled("https://other.test/page"));
}

#[cfg(feature = "jawnjs")]
mod jawnjs_core {
    use super::*;
    use jawn_web::select_runtime;
    use jawn_web::{Network, RouteCall, RouteTransport, ScriptedTransport};

    struct ClockTransport {
        calls: std::cell::RefCell<Vec<String>>,
    }

    impl RouteTransport for ClockTransport {
        fn call(&mut self, call: &RouteCall) -> Result<String, JsError> {
            self.calls.borrow_mut().push(call.name().to_string());
            Ok(format!("{{\"route\":\"{}\"}}", call.name()))
        }
    }

    #[test]
    fn jawnjs_runs_vendored_jquery_361_as_an_external_script() {
        let source = include_str!("../../../../public/js/jquery.js");
        let safe = source.replace("</script", "<\\/script");
        let html = [
            r#"<html><body><div id="list"><p class="item">one</p><p class="item">two</p><p class="item">three</p></div><script>"#,
            &safe,
            r#"</script><script>
  var out = [];
  var items = $('#list .item');
  out.push(items.length);
  items.first().attr('data-measured', 'yes').addClass('on');
  out.push(items.first().text());
  out.push(items.is('.item'));
  var clicked = 0;
  $('#list').on('click', '.item', function () { clicked++; });
  document.querySelector('.item').dispatchEvent(new Event('click', { bubbles: true }));
  out.push(clicked);
  globalThis.__jquery_measured = out.join(',');
</script></body></html>"#,
        ]
        .concat();
        let mut page = Page::parse(&html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let mut policy = PagePolicy::first_party();
        policy.jquery = JQueryPolicy::disabled();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 100_000)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jquery_measured").unwrap(),
            JsValue::String("3,one,true,1".to_string())
        );
        assert!(
            !page.jquery_enabled("https://jawnos.test/manager"),
            "external mode keeps the native surface gated off"
        );
    }

    #[test]
    fn jawnjs_vendored_jquery_prepend_and_append_sequences() {
        // (job 00000420) The exact Manager pump-error shapes:
        // jawnosShellHandleEnsure prepends a handle into a bar element it
        // just appended, and jawnosWorkspaceWidgetSync appends a glyph dot
        // into an emptied find() result. Real jQuery 3.6.1 domManip takes
        // the document from the target's ownerDocument and calls
        // createDocumentFragment on it.
        let source = include_str!("../../../../public/js/jquery.js");
        let safe = source.replace("</script", "<\\/script");
        let html = [
            r#"<html><body><div id="taskbar_workspaces"><span class="taskbar_workspaces_glyph"></span></div><div class="jawnos_bar" id="bar1"><span class="slot"></span></div><script>"#,
            &safe,
            r#"</script><script>
  var el = $('<div class="jawnos_bar jawnos_taskbar" data-bar-kind="taskbar"></div>');
  el.append('<span class="taskbar_windows"></span>');
  el.append('<span class="taskbar_widgets"></span>');
  el.append('<span class="taskbar_pins"></span>');
  el.append('<span class="taskbar_icons"></span>');
  el.append('<span class="taskbar_clock"></span>');
  el.attr('data-bar-id', 'bar1').addClass('jawnos_workspace_off');
  $('body').append(el);
  globalThis.__bar_node_type = el[0] && el[0].nodeType;
  globalThis.__bar_doc_type = el[0] && el[0].ownerDocument && el[0].ownerDocument.nodeType;
  if (!el.children('.jawnos_bar_handle').length) {
    var handle = $('<span class="jawnos_bar_handle" role="button" tabindex="0"></span>')
      .attr('hint', 'hint').attr('aria-label', 'hint').text('x');
    el.prepend(handle);
  }
  globalThis.__handle_count = el.find('.jawnos_bar_handle').length;
  globalThis.__bar_first_tag = el.children()[0] && el.children()[0].tagName;
  var glyph = $('#taskbar_workspaces').find('.taskbar_workspaces_glyph').empty();
  glyph.append($('<i></i>'));
  globalThis.__glyph_items = glyph.find('i').length;
  $('.jawnos_bar').each(function () {
    var el = $(this);
    globalThis.__each_this_type = this && this.nodeType;
    globalThis.__each_el_first_type = el[0] && el[0].nodeType;
    if (!el.children('.jawnos_bar_handle').length) {
      el.prepend($('<span class="jawnos_bar_handle"></span>'));
    }
  });
  globalThis.__server_handle_count = $('#bar1').children('.jawnos_bar_handle').length;
  globalThis.__qs_miss_is_null = document.querySelector('.nope-nope') === null;
  globalThis.__gid_miss_is_null = document.getElementById('nope-nope') === null;
</script></body></html>"#,
        ]
        .concat();
        let mut page = Page::parse(&html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let mut policy = PagePolicy::first_party();
        policy.jquery = JQueryPolicy::disabled();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 100_000)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(runtime.eval("globalThis.__bar_node_type").unwrap(), JsValue::Number(1.0));
        assert_eq!(runtime.eval("globalThis.__bar_doc_type").unwrap(), JsValue::Number(9.0));
        assert_eq!(runtime.eval("globalThis.__handle_count").unwrap(), JsValue::Number(1.0));
        assert_eq!(
            runtime.eval("globalThis.__bar_first_tag").unwrap(),
            JsValue::String("SPAN".to_string())
        );
        assert_eq!(runtime.eval("globalThis.__glyph_items").unwrap(), JsValue::Number(1.0));
        assert_eq!(runtime.eval("globalThis.__each_this_type").unwrap(), JsValue::Number(1.0));
        assert_eq!(runtime.eval("globalThis.__each_el_first_type").unwrap(), JsValue::Number(1.0));
        assert_eq!(runtime.eval("globalThis.__server_handle_count").unwrap(), JsValue::Number(1.0));
        assert_eq!(runtime.eval("globalThis.__qs_miss_is_null").unwrap(), JsValue::Bool(true));
        assert_eq!(runtime.eval("globalThis.__gid_miss_is_null").unwrap(), JsValue::Bool(true));
    }

    #[test]
    fn native_jquery_widget_stubs_and_appended_scripts_run() {
        // (job 00000662) windowMaker calls .resizable()/.draggable()/
        // .droppable() before showing a window: under the native shim those
        // must exist, record ui-* classes + widget data, and scripts in
        // appended markup must execute like real jQuery domManip.
        let html = r#"<html><body><div id="win" class="wind"></div><div id="host"></div><script>
  var win = $('#win');
  win.draggable({ handle: '.top_navbar' });
  globalThis.__drag_live = !!win.data('ui-draggable');
  globalThis.__drag_class = win.hasClass('ui-draggable');
  win.resizable({});
  win.droppable({ accept: '.wind' });
  globalThis.__widgets = [typeof $.fn.draggable, typeof $.fn.droppable, typeof $.fn.resizable].join(',');
  $('#host').append('<div class="inner"><script>globalThis.__appended_ran = 41 + 1;<\/script></div>');
  globalThis.__appended = globalThis.__appended_ran;
  globalThis.__script_nodes = $('#host').find('script').length;
  globalThis.__host_html = $('#host').html();
  globalThis.__inner_count = $('#host .inner').length;
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 100_000)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(runtime.eval("globalThis.__drag_live").unwrap(), JsValue::Bool(true));
        assert_eq!(runtime.eval("globalThis.__drag_class").unwrap(), JsValue::Bool(true));
        assert_eq!(
            runtime.eval("globalThis.__widgets").unwrap(),
            JsValue::String("function,function,function".to_string())
        );
        assert_eq!(runtime.eval("globalThis.__appended").unwrap(), JsValue::Number(42.0), "host html: {:?}", runtime.eval("globalThis.__host_html").unwrap());
        assert_eq!(runtime.eval("globalThis.__script_nodes").unwrap(), JsValue::Number(1.0));
        assert_eq!(runtime.eval("globalThis.__inner_count").unwrap(), JsValue::Number(1.0));
    }

    #[test]
    fn jawnjs_runs_native_jquery_plugin_hooks_and_support() {
        let html = r#"<html><body><div id="box" style="height: 20px"></div>
<script>
  var out = [];
  out.push(typeof $.support === 'object' && $.support.createHTMLDocument === true);
  out.push($.cssNumber.opacity === true && $.cssNumber.zIndex === true && $.cssNumber.lineHeight === true);
  $.cssHooks['boxSizing'] = {
    get: function (elem, computed) { return 'hooked:' + elem.tagName.toLowerCase(); },
    set: function (elem, value) { elem.setAttribute('data-hook', String(value)); }
  };
  $('#box').css('box-sizing', 'border-box');
  out.push($('#box').attr('data-hook'));
  out.push($('#box').css('box-sizing'));
  $.cssNumber.customUnits = true;
  $('#box').css('customUnits', 3);
  out.push($('#box').css('customUnits'));
  $.propHooks['custom'] = {
    get: function (elem) { return 'prop:' + elem.id; },
    set: function (elem, value) { elem.setAttribute('data-prop', String(value)); }
  };
  $('#box').prop('custom', 'v');
  out.push($('#box').attr('data-prop'));
  out.push($('#box').prop('custom'));
  $.fx.off = true;
  var done = false;
  $('#box').animate({ opacity: 0.5 }, 'slow', function () { done = true; });
  out.push(done);
  out.push($('#box').css('opacity'));
  $.fx.off = false;
  globalThis.__hooks_result = out.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__hooks_result").unwrap(),
            JsValue::String("true|true|border-box|hooked:div|3|v|prop:box|true|0.5".to_string())
        );
    }

    #[test]
    fn jawnjs_runs_native_jquery_push_stack_and_promise() {
        let html = r#"<html><body><div id="list"><p class="item">one</p><p class="item">two</p></div>
<script>
  var out = [];
  var items = $('#list .item');
  var pushed = items.eq(0).pushStack(items.toArray());
  out.push(pushed.length);
  out.push(pushed.prevObject.length);
  out.push(pushed.end().length);
  out.push($('#list').promise().state());
  var target = {};
  var attached = $('#list').promise('fx', target);
  out.push(attached === target);
  out.push(typeof target.done === 'function' && typeof target.promise === 'function');
  var resolved = false;
  $('#list').promise().done(function () { resolved = true; });
  out.push(resolved);
  globalThis.__stack_result = out.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__stack_result").unwrap(),
            JsValue::String("2|1|1|resolved|true|true|true".to_string())
        );
    }

    #[test]
    fn jawnjs_runs_native_jquery_hold_ready_and_ready_exception() {
        let html = r#"<html><body><div id="box"></div>
<script>
  var order = [];
  var caught = '';
  $.holdReady(true);
  $.readyException = function (error) { caught = String(error && error.message || error); };
  $(function () { throw new Error('boom'); });
  $(function () { order.push('second'); });
  document.dispatchEvent(new Event('DOMContentLoaded'));
  var beforeRelease = order.length;
  $.holdReady(false);
  globalThis.__ready_result = [beforeRelease, order.join(','), caught].join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__ready_result").unwrap(),
            JsValue::String("0|second|boom".to_string())
        );
    }

    #[test]
    fn jquery_pages_have_no_idle_timers_or_frames() {
        let page_script = r#"
<script>
  $('#list .item').on('click', function () {});
  $('#list .item').first().attr('data-x', '1').addClass('on');
  globalThis.__idle_ok = true;
</script></body></html>"#;
        let native_html = [
            r#"<html><body><div id="list"><p class="item">one</p></div>"#,
            page_script,
        ]
        .concat();
        let mut page = Page::parse(&native_html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "native script failures: {:?}", report.failures);
        assert!(page.next_wakeup_ms().is_none(), "native jQuery page has no idle timer");
        assert!(!page.has_animation_frames(), "native jQuery page has no animation frame");

        let source = include_str!("../../../../public/js/jquery.js");
        let safe = source.replace("</script", "<\\/script");
        let external_html = [
            r#"<html><body><div id="list"><p class="item">one</p></div><script>"#,
            &safe,
            "</script>",
            page_script,
        ]
        .concat();
        let mut page = Page::parse(&external_html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let mut policy = PagePolicy::first_party();
        policy.jquery = JQueryPolicy::disabled();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "external script failures: {:?}", report.failures);
        assert!(page.next_wakeup_ms().is_none(), "external jQuery page has no idle timer");
        assert!(!page.has_animation_frames(), "external jQuery page has no animation frame");
    }

    #[test]
    fn jquery_keeps_the_route_bridge_and_leaves_the_network_offline() {
        let html = r#"<html><body><div id="list"><p class="item">one</p></div>
<script>
  var out = [];
  out.push($('#list .item').length);
  out.push(jawnos.route('clock.timers').route);
  out.push(typeof jawnos_route === 'function');
  out.push(typeof $ === 'function' && typeof jQuery === 'function');
  globalThis.__route_jquery = out.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let transport = ClockTransport {
            calls: std::cell::RefCell::new(Vec::new()),
        };
        let scripted = ScriptedTransport::new(Vec::new());
        page.network = Network::with_transport(scripted.clone());
        page.run_scripts_with_dom("https://jawnos.test/manager", &mut *runtime, transport)
            .expect("page runs");
        assert_eq!(
            runtime.eval("globalThis.__route_jquery").unwrap(),
            JsValue::String("1|clock.timers|true|true".to_string())
        );
        assert!(
            scripted.requests().lock().unwrap().is_empty(),
            "a jQuery page with no fetch/XHR makes no network request"
        );
    }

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

    #[test]
    fn jawnjs_runs_native_jquery_deferred_and_ajax() {
        let html = r#"<html><body>
<div id="app"></div>
<script>
  var out = [];
  var d = $.Deferred();
  d.done(function (v) { out.push('done:' + v); });
  d.resolve(5);
  out.push(d.state());
  var d2 = $.Deferred();
  d2.then(function (v) { return v * 2; }).done(function (v) { out.push('then:' + v); });
  d2.resolve(21);
  var d3 = $.Deferred();
  d3.then(function () { throw new Error('boom'); })
    .fail(function (e) { out.push('err:' + (e && e.message ? e.message : String(e))); });
  d3.resolve(1);
  var prog = '';
  var dp = $.Deferred();
  dp.notify(1);
  dp.progress(function (v) { prog += v; });
  dp.notify(2);
  dp.resolve();
  out.push('prog:' + prog);
  var whenResult = '';
  $.when($.Deferred().resolve('a'), 'b').done(function (a, b) { whenResult = a + b; });
  out.push('when:' + whenResult);

  function FakeXHR() {
    this.status = 0;
    this.statusText = '';
    this.readyState = 0;
    this.responseText = '';
    this._headers = {};
  }
  FakeXHR.prototype.open = function (method, url, async) {
    this.method = method;
    this.url = url;
    this.async = async;
    this.readyState = 1;
  };
  FakeXHR.prototype.setRequestHeader = function (name, value) {
    this._headers[String(name).toLowerCase()] = String(value);
  };
  FakeXHR.prototype.getResponseHeader = function (name) {
    var value = this._headers[String(name).toLowerCase()];
    return value === undefined ? null : value;
  };
  FakeXHR.prototype.getAllResponseHeaders = function () { return ''; };
  FakeXHR.prototype.abort = function () { this.aborted = true; };
  FakeXHR.prototype.send = function (body) {
    globalThis.__fake_xhr = this;
    globalThis.__fake_body = body;
    this.readyState = 4;
    if (String(this.url).indexOf('/bad') >= 0) {
      this.status = 500;
      this.statusText = 'Server Error';
      this.responseText = 'no';
    } else {
      this.status = 200;
      this.statusText = 'OK';
      this.responseText = '{"ok":true,"n":2}';
    }
    if (typeof this.onload === 'function') this.onload.call(this, { type: 'load', target: this });
  };
  globalThis.XMLHttpRequest = FakeXHR;

  var ajaxStatus = '';
  var ajaxDone = '';
  $.ajax({
    url: 'https://jawnos.test/api',
    type: 'POST',
    data: { a: 1, b: 'two three' },
    dataType: 'json',
    headers: { 'X-Test': 'yes' },
    success: function (data, status, xhr) {
      ajaxStatus = data.ok + ':' + data.n + ':' + status + ':' + xhr.status;
    }
  }).done(function (data) { ajaxDone = String(data.n); });
  out.push('got:' + ajaxStatus);
  out.push('ajax-done:' + ajaxDone);
  out.push('method:' + globalThis.__fake_xhr.method);
  out.push('url:' + globalThis.__fake_xhr.url);
  out.push('body:' + globalThis.__fake_body);
  out.push('ct:' + globalThis.__fake_xhr._headers['content-type']);
  out.push('hdr:' + globalThis.__fake_xhr._headers['x-test']);

  var failText = '';
  $.ajax({ url: 'https://jawnos.test/bad' }).fail(function (xhr, status, err) {
    failText = status + ':' + err + ':' + xhr.status;
  });
  out.push('fail:' + failText);

  var jsonGot = '';
  $.getJSON('https://jawnos.test/data.json', { q: 'x y' }, function (data) { jsonGot = String(data.n); });
  out.push('json:' + jsonGot);
  out.push('geturl:' + globalThis.__fake_xhr.url);

  $.ajaxSetup({ headers: { 'X-Default': '1' } });
  $.post('https://jawnos.test/post', { k: 'v' }, function () {}, 'text');
  out.push('post:' + globalThis.__fake_body + ':' + globalThis.__fake_xhr._headers['x-default']);

  globalThis.__jq_ajax_result = out.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_ajax_result").unwrap(),
            JsValue::String(
                "done:5|resolved|then:42|err:boom|prog:2|when:ab|got:true:2:success:200|ajax-done:2|method:POST|url:https://jawnos.test/api|body:a=1&b=two%20three|ct:application/x-www-form-urlencoded; charset=UTF-8|hdr:yes|fail:error:Server Error:500|json:2|geturl:https://jawnos.test/data.json?q=x%20y|post:k=v:1"
                    .to_string()
            )
        );
    }

    #[test]
    fn jawnjs_runs_native_jquery_effects_wrapping_queue_and_load() {
        let html = r#"<html><body>
<div id="box">box</div>
<div id="wrapme">wrap me</div>
<div id="target"></div>
<script>
  var out = [];
  var box = document.getElementById('box');
  $('#box').animate({ width: '20px', opacity: 0.5 }, 0);
  out.push('anim:' + box.style.getPropertyValue('width') + '/' + box.style.getPropertyValue('opacity'));
  $('#box').fadeOut(0);
  out.push('fadeout:' + box.style.getPropertyValue('display'));
  $('#box').fadeIn(0);
  out.push('fadein:' + (box.style.getPropertyValue('display') || 'shown') + '/' + box.style.getPropertyValue('opacity'));
  $('#box').fadeTo(0, 0.25);
  out.push('fadeto:' + box.style.getPropertyValue('opacity'));
  $('#box').slideDown(0);
  $('#box').slideUp(0);
  out.push('slideup:' + box.style.getPropertyValue('display'));
  $('#box').slideToggle(0);
  out.push('slidetoggle:' + (box.style.getPropertyValue('display') === 'none' ? 'hidden' : 'shown'));
  var stopped = false;
  $('#box').animate({ width: '50px' }, 40, function () { stopped = true; });
  $('#box').stop(true, true);
  out.push('stop:' + box.style.getPropertyValue('width') + ':' + stopped);
  var finished = false;
  $('#box').animate({ width: '30px' }, 40, function () { finished = true; });
  $('#box').finish();
  out.push('finish:' + box.style.getPropertyValue('width') + ':' + finished);
  var q = [];
  $('#box').queue(function (next) { q.push('a'); next(); })
    .queue(function (next) { q.push('b'); next(); });
  out.push('queue:' + q.join('') + ':' + $('#box').queue().length);
  $('#wrapme').wrap('<div class="wrapper"></div>');
  out.push('wrap:' + $('#wrapme').parent().attr('class'));
  $('#wrapme').unwrap();
  out.push('unwrap:' + (document.querySelector('.wrapper') === null));

  function FakeXHR() {
    this.status = 0;
    this.statusText = '';
    this.readyState = 0;
    this.responseText = '';
  }
  FakeXHR.prototype.open = function (method, url) { this.url = url; };
  FakeXHR.prototype.setRequestHeader = function () {};
  FakeXHR.prototype.getResponseHeader = function () { return null; };
  FakeXHR.prototype.getAllResponseHeaders = function () { return ''; };
  FakeXHR.prototype.abort = function () {};
  FakeXHR.prototype.send = function () {
    this.readyState = 4;
    this.status = 200;
    this.statusText = 'OK';
    this.responseText = '<b id="loaded">hi</b>';
    if (typeof this.onload === 'function') this.onload.call(this, { type: 'load', target: this });
  };
  globalThis.XMLHttpRequest = FakeXHR;
  var loaded = '';
  $('#target').load('https://jawnos.test/frag.html', function (text, status) {
    loaded = status + ':' + this.innerHTML;
  });
  out.push('load:' + loaded);
  out.push('loaded-html:' + document.querySelector('#loaded').textContent);
  globalThis.__jq_fx_result = out.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_fx_result").unwrap(),
            JsValue::String(
                "anim:20px/0.5|fadeout:none|fadein:shown/1|fadeto:0.25|slideup:none|slidetoggle:shown|stop:50px:true|finish:30px:true|queue:ab:0|wrap:wrapper|unwrap:true|load:success:<b id=\"loaded\">hi</b>|loaded-html:hi"
                    .to_string()
            )
        );
    }

    #[test]
    fn jawnjs_honors_jquery_policy_caps() {
        let html = r#"<html><body>
<div id="a"></div><div id="b"></div>
<script>
  var doneA = false;
  var doneB = false;
  $('#a').animate({ width: '10px' }, 100, function () { doneA = true; });
  $('#b').animate({ width: '40px' }, 100, function () { doneB = true; });
  var anims = $('#b')[0].style.getPropertyValue('width') + '|' + doneA + '|' + doneB;
  $('#a').stop(true, true);
  var qlog = '';
  $('#a').queue(function (next) { qlog += '1'; });
  $('#a').queue(function (next) { qlog += '2'; next(); });
  $('#a').queue(function (next) { qlog += '3'; next(); });
  var queued = qlog + '|' + $('#a').queue().length;
  globalThis.__jq_caps_result = anims + ';' + queued;
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let mut policy = PagePolicy::first_party();
        policy.jquery = JQueryPolicy::house().with_caps(1, 1);
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_caps_result").unwrap(),
            JsValue::String("40px|false|true;1|1".to_string())
        );
    }

    #[test]
    fn jawnjs_runs_jquery_selector_extensions() {
        let html = r#"<html><body>
<div id="list">
<p class="item">one</p><p class="item">two</p><p class="item">three</p>
<span id="hide" style="display:none">hidden</span>
<h2>Head</h2>
<input type="checkbox" id="cb"><input type="text" id="tb" value="v">
<select id="sel"><option value="a">A</option><option value="b" selected>B</option></select>
<div id="empty"></div><div id="has"><b>x</b></div>
</div>
<script>
  var out = [];
  out.push($('#list .item').first().text());
  out.push($('#list .item').last().text());
  out.push($('#list .item').eq(1).text());
  out.push($('#list .item').eq(-1).text());
  out.push($('#list .item:even').length);
  out.push($('#list .item:odd').length);
  out.push($('#list .item:gt(0)').length);
  out.push($('#list .item:lt(1)').text());
  out.push($('#list p:contains("tw")').text());
  out.push($('#hide:visible').length + ':' + $('#hide:hidden').length);
  out.push($('p:visible').length);
  out.push($(':header').text());
  out.push($('input:checkbox').attr('id'));
  out.push($('input:text').attr('id'));
  out.push($('#sel option:selected').text());
  out.push($('div:parent').length);
  out.push($('div:empty').length);
  out.push($('#list .item:not(:visible)').length);
  out.push($('#list p').not(':first').length);
  out.push($('#list p').is(':contains("two")'));
  out.push($('#list p').filter(':odd').text());
  var $lst = $('#list');
  $lst.animate({ width: '10px' }, 100);
  out.push('anim:' + $lst.is(':animated'));
  $lst.stop(true, true);
  out.push($lst.is(':animated') ? 'y' : 'n');
  out.push($('#list').find('p:last').text());
  out.push($('#list p').closest('div:visible').attr('id'));
  globalThis.__jq_sel_result = out.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_sel_result").unwrap(),
            JsValue::String(
                "one|three|two|three|2|1|2|one|two|0:1|3|Head|cb|tb|B|2|1|0|2|true|two|anim:true|n|three|list"
                    .to_string()
            )
        );
    }

    #[test]
    fn jawnjs_runs_jquery_event_parity() {
        let html = r#"<html><body>
<div id="box"><button id="btn" class="btn">go</button></div>
<script>
  var log = [];
  $('#box').on('click.ns1', function () { log.push('a'); });
  $('#box').on('click.ns2', function () { log.push('b'); });
  $('#btn').trigger('click');
  $('#btn').trigger('click.ns1');
  $('#box').off('click.ns1');
  $('#btn').trigger('click');
  $('#box').off('click.ns2');
  log.push('/');
  var dataSeen = '';
  $('#box').on('click.d', '.btn', { k: 7 }, function (e) {
    dataSeen = (e.data && e.data.k) + ':' + (e.delegateTarget && e.delegateTarget.id)
      + ':' + this.id + ':' + (e.namespace || '');
  });
  $('#btn').trigger('click.d');
  log.push(dataSeen);
  var objOut = '';
  $('#box').on({ mouseenter: function () { objOut += 'e'; }, mouseleave: function () { objOut += 'l'; } });
  $('#box').trigger('mouseenter');
  $('#box').trigger('mouseleave');
  log.push(objOut);
  var oneCount = 0;
  $('#box').one('click.one', function () { oneCount++; });
  $('#btn').trigger('click.one');
  $('#btn').trigger('click.one');
  log.push('one:' + oneCount);
  var argsSeen = '';
  $('#box').on('custom', function (e, x, y) { argsSeen = x + ',' + y; });
  $('#box').trigger('custom', [1, 2]);
  var retVal = 0;
  $('#box').on('custom2', function () { return 42; });
  retVal = $('#box').triggerHandler('custom2');
  log.push(argsSeen + '|' + retVal);
  var falseLog = '';
  $('#box').on('click.false', function () { falseLog += 'x'; return false; });
  var fe = new Event('click', { bubbles: true, cancelable: true });
  $('#btn')[0].dispatchEvent(fe);
  log.push(falseLog + ':' + (fe.defaultPrevented === true ? 'p' : 'np'));
  var offCount = 0;
  $('#box').on('ping.off', function () { offCount++; });
  $('#box').off('.off');
  $('#box').trigger('ping');
  log.push('off:' + offCount);
  globalThis.__jq_ev_result = log.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_ev_result").unwrap(),
            JsValue::String(
                "a|b|a|b|/|7:box:btn:d|el|one:1|1,2|42|x:p|off:0".to_string()
            )
        );
    }

    #[test]
    fn jawnjs_runs_jquery_utilities_and_plugins() {
        let html = r#"<html><body>
<div id="a"></div><div id="b"></div>
<ul id="list"><li class="item">1</li><li class="item">2</li><li class="item">3</li></ul>
<script>
  var out = [];
  var deepSource = { a: { b: 1, d: [1, 2] } };
  var merged = $.extend(true, { a: { b: 9 } }, deepSource);
  out.push(merged.a.b + ',' + merged.a.d.length);
  merged.a.b = 5;
  out.push(deepSource.a.b);
  var base = { x: 1 };
  var ext = $.extend({}, base, { y: 2 });
  out.push(ext.x + ',' + ext.y + ',' + (base.y === undefined));
  var selfExt = $.extend({ zzTest: 1 });
  out.push((selfExt === $) + ':' + $.zzTest);
  $.fn.extend({ triple: function () { return this.length * 3; } });
  out.push($('#list .item').triple());
  out.push($.isNumeric('12') + ':' + $.isNumeric('x') + ':' + $.isNumeric([1]));
  out.push($.type([]) + ':' + $.type(null) + ':' + $.type('x'));
  out.push($.isEmptyObject({}) + ':' + $.isEmptyObject({ a: 1 }));
  out.push($.isWindow(window) + ':' + $.isPlainObject({}) + ':' + $.isPlainObject([]));
  out.push($.makeArray({ 0: 'a', 1: 'b', length: 2 }).join(''));
  out.push($.inArray(2, [1, 2, 3]) + ':' + $.inArray(4, [1, 2, 3]));
  out.push($.merge([1, 2], [3]).join(''));
  var da = document.getElementById('a');
  var db = document.getElementById('b');
  out.push($.unique([da, db, da]).length);
  out.push($.camelCase('data-foo-bar'));
  out.push($.nodeName($('#a')[0], 'div'));
  out.push($.escapeSelector('a.b#c'));
  out.push($.parseJSON('{"a":1}').a);
  out.push($.param({ a: [1, 2] }));
  out.push($.param({ a: [1, 2] }, true));
  out.push($.param({ a: { b: 1 } }));
  var ctx = { v: 5 };
  var pf = $.proxy(function (n) { return this.v + n; }, ctx);
  out.push(pf(3));
  var ev = new $.Event('thing', { extra: 9 });
  out.push(ev.type + ':' + ev.extra + ':' + ev.isDefaultPrevented());
  out.push($.noop() === undefined);
  globalThis.__jq_util_result = out.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_util_result").unwrap(),
            JsValue::String(
                r#"1,2|1|1,2,true|true:1|9|true:false:false|array:null:string|true:false|true:true:false|ab|1:-1|123|2|dataFooBar|true|a\.b\#c|1|a%5B%5D=1&a%5B%5D=2|a=1&a=2|a%5Bb%5D=1|8|thing:9:false|true"#
                    .to_string()
            )
        );
    }

    #[test]
    fn jawnjs_runs_jquery_traversal_and_manipulation() {
        let html = r#"<html><body>
<ul id="ul"><li id="l1">1</li><li id="l2">2</li><li id="l3" class="x">3</li><li id="l4">4</li></ul>
<div id="host"><span id="s1">a<span id="s2">b</span></span></div>
<select id="sel"><option value="a">A</option><option value="b">B</option><option value="c">C</option></select>
<script>
  var out = [];
  out.push($('#l2').nextAll().length);
  out.push($('#l3').prevAll().length);
  out.push($('#l2').nextAll('#l4').attr('id'));
  out.push($('#l2').prevAll('.x').length);
  out.push($('#l1').nextUntil('#l4').length);
  out.push($('#l4').prevUntil('#l1').length);
  out.push($('#s2').parentsUntil('#host').length);
  out.push($('#s1').parents('.nothing').length);
  out.push($('#ul').contents().length);
  out.push($('#ul li').slice(1, 3).length);
  out.push($('#ul li').slice(-2).length);
  out.push($('#ul').has('#l3').length);
  out.push($('#ul li').map(function (i, n) { return $(n).attr('id'); }).get().join(','));
  out.push($('#ul li').map(function (i, n) { return i < 2 ? [n.id, n.id] : null; }).length);
  var detached = $('#l1');
  detached.data('k', 'v');
  var dh = 0;
  detached.on('ping.ev', function () { dh++; });
  detached.detach();
  out.push($('#ul li').length + ':' + detached.data('k'));
  $('#ul').append(detached);
  detached.trigger('ping.ev');
  out.push('dh:' + dh + ':' + $('#ul li').length);
  var cloned = detached.clone(true);
  cloned.attr('id', 'lc');
  $('#ul').append(cloned);
  cloned.trigger('ping.ev');
  out.push('clone:' + cloned.data('k') + ':' + dh);
  $('#ul #lc').remove();
  out.push($('#ul #lc').length);
  $('<span class="r">R</span>').replaceAll('#l2');
  out.push($('#ul #l2').length + ':' + $('#ul .r').text());
  $('#l3, #l4').wrapAll('<div id="grp"></div>');
  out.push($('#ul #grp > li').length);
  $('#l1').wrapInner('<b></b>');
  out.push($('#l1 b').text());
  out.push($('#sel').val());
  $('#sel').val('b');
  out.push($('#sel').val());
  out.push($('<input type="checkbox" value="yes">').val());
  globalThis.__jq_trav_result = out.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_trav_result").unwrap(),
            JsValue::String(
                "2|2|l4|0|2|2|1|0|4|2|2|1|l1,l2,l3,l4|4|3:v|dh:1:4|clone:v:2|0|0:R|2|1|a|b|yes"
                    .to_string()
            )
        );
    }

    #[test]
    fn jawnjs_runs_jquery_data_and_dimensions() {
        let html = r#"<html><body>
<div id="a"></div><div id="b"></div>
<div id="d" data-foo="bar" data-count="3" data-json='{"a":1}' style="width:100px;padding-left:10px;padding-right:5px;border-left-width:2px;border-right-width:3px;margin-left:4px"></div>
<div id="dim" style="width:120px;height:40px;padding-left:10px;padding-right:10px;padding-top:10px;padding-bottom:10px;border-left-width:5px;border-right-width:5px;border-top-width:5px;border-bottom-width:5px;box-sizing:border-box"></div>
<script>
  var out = [];
  var $d = $('#d');
  out.push($d.data('foo'));
  out.push($d.data('count') + ':' + (typeof $d.data('count')));
  out.push($d.data('json').a);
  var all = $d.data();
  out.push(all.foo + ':' + all.count);
  $d.data('extra', 'v');
  out.push($d.data('extra') + ':' + $.hasData($d));
  out.push(typeof $d[0][$.expando]);
  $d.removeData('extra');
  out.push(String($d.data('extra')));
  $d.css('width', 50);
  out.push($d[0].style.getPropertyValue('width'));
  $d.css('opacity', 0.5);
  out.push($d[0].style.getPropertyValue('opacity'));
  $d.css('z-index', 5);
  out.push($d[0].style.getPropertyValue('z-index'));
  out.push($d.width());
  var $dim = $('#dim');
  out.push($dim.width() + ':' + $dim.height());
  out.push($dim.innerWidth());
  out.push($dim.outerWidth());
  out.push($dim.outerWidth(true));
  $d.offset({ top: 10, left: 20 });
  out.push($d[0].style.getPropertyValue('position'));
  $.data($d[0], 'static', 4);
  out.push($.data($d[0], 'static'));
  $.removeData($d[0], 'static');
  out.push(String($.data($d[0], 'static')));
  globalThis.__jq_data_result = out.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_data_result").unwrap(),
            JsValue::String(
                "bar|3:number|1|bar:3|v:true|object|undefined|50px|0.5|5|50|90:10|110|120|120|relative|4|undefined"
                    .to_string()
            )
        );
    }

    #[test]
    fn jawnjs_delegated_click_with_many_handlers_stays_within_budget() {
        // Job 00001138: the Manager registers ~2k delegated click handlers
        // (`$(document).on('click', selector, fn)`). Each one used to call
        // `target.closest(selector)`, which re-parsed the selector on every
        // ancestor (~20k parses per click, 1.5-1.8 s on the QA box). With a
        // compiled selector cache and a parse-once closest, a click over 2001
        // handlers is a single-digit-millisecond dispatch.
        let mut html = String::from(
            "<html><body><div id=\"wrap\"><section id=\"panel\"><button id=\"btn\" class=\"btn hit\">go</button></section></div><script>",
        );
        html.push_str("var fired = 0;\n");
        html.push_str("for (var i = 0; i < 2000; i++) {\n");
        html.push_str(
            "  $(document).on('click', '.miss-' + i, function () { fired += 1000; });\n",
        );
        html.push_str("}\n");
        html.push_str("$(document).on('click', '.hit', function () { fired += 1; });\n");
        html.push_str("globalThis.__clickOnce = function () {\n");
        html.push_str(
            "  document.getElementById('btn').dispatchEvent(new Event('click', { bubbles: true }));\n",
        );
        html.push_str("  return fired;\n");
        html.push_str("};\n");
        html.push_str("</script></body></html>");
        let mut page = Page::parse(&html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 1_000_000_000)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);

        let mut best_us = u64::MAX;
        for round in 0..3 {
            let start = std::time::Instant::now();
            let fired = page
                .eval_with_dom(&mut *runtime, "globalThis.__clickOnce()")
                .unwrap();
            let elapsed = start.elapsed().as_micros() as u64;
            best_us = best_us.min(elapsed);
            assert_eq!(
                fired,
                JsValue::Number((round + 1) as f64),
                "the matching delegated handler fired once per click"
            );
        }
        eprintln!("job 00001138 delegated click: 2001 handlers, best_us={best_us}");
        let budget_us = 250_000; // generous; before the fix the QA box saw 1.5-1.8 s per click
        assert!(
            best_us < budget_us,
            "delegated click over 2001 handlers took {best_us} us (budget {budget_us} us); selectors are being re-parsed"
        );
    }

    #[test]
    fn jawnjs_delegated_stop_immediate_propagation_stops_later_grouped_handlers() {
        // Grouping entries under one DOM listener must still let a handler stop
        // the remaining entries on the same node, both for a native Event
        // (sets _immediate) and for a jQuery.Event (sets
        // isImmediatePropagationStopped).
        let html = r#"<html><body>
<div id="box"><button id="btn" class="hit">go</button></div>
<script>
  var log = [];
  $('#box').on('click', '.hit', function (e) { log.push('a'); e.stopImmediatePropagation(); });
  $('#box').on('click', '.hit', function () { log.push('b'); });
  $('#btn')[0].dispatchEvent(new Event('click', { bubbles: true }));
  log.push('/');
  var qlog = [];
  $('#box').on('qclick', '.hit', function (e) { qlog.push('q1'); e.stopImmediatePropagation(); });
  $('#box').on('qclick', '.hit', function () { qlog.push('q2'); });
  $('#btn').trigger($.Event('qclick', { bubbles: true }));
  globalThis.__jq_stop_result = log.join(',') + '|' + qlog.join(',');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__jq_stop_result").unwrap(),
            JsValue::String("a,/|q1".to_string())
        );
    }

    #[test]
    fn jawnjs_start_menu_close_dispatch_with_manager_shaped_handlers_stays_within_budget() {
        // Job 00001165: the real Manager registers ~1893 delegated click
        // handlers (347 descendant, 72 comma lists, 64 attribute selectors) and
        // the start menu opens and closes through them. Measure the matching
        // cost for an open click, a close click and an Escape keydown over the
        // same selector mix so a regression in the batched delegate path or
        // the compiled-selector cache shows up here before the live box.
        let mut html = String::from(
            "<html><body><div id=\"desktop\" class=\"jonathan\"><div id=\"taskbar\">\
             <button id=\"start_menu_toggle\" class=\"start_menu_toggle\">menu</button>\
             <div id=\"start_menu\" style=\"display:none\"><div class=\"start_menu_main_display\">\
               <button class=\"start_menu_item_open start_menu_list\">app</button></div></div>\
             </div><div id=\"panel\"><section id=\"rows\"></section></div></div><script>",
        );
        html.push_str("var fired = 0; var menuOpen = false;\n");
        html.push_str("var rows = document.getElementById('rows');\n");
        html.push_str("for (var r = 0; r < 200; r++) { var d = document.createElement('div'); d.className = 'row row-' + r; d.innerHTML = '<span class=\"cell c-' + r + '\">row ' + r + '</span>'; rows.appendChild(d); }\n");
        html.push_str("for (var i = 0; i < 1500; i++) {\n");
        html.push_str("  $(document).on('click', '.miss-' + i, function () { fired += 1000; });\n");
        html.push_str("}\n");
        html.push_str("for (var i = 0; i < 250; i++) {\n");
        html.push_str("  $(document).on('click', '.row-' + i + ' .cell-' + i, function () { fired += 100; });\n");
        html.push_str("}\n");
        html.push_str("for (var i = 0; i < 70; i++) {\n");
        html.push_str("  $(document).on('click', '.miss-a-' + i + ', .miss-b-' + i, function () { fired += 10; });\n");
        html.push_str("}\n");
        html.push_str("for (var i = 0; i < 60; i++) {\n");
        html.push_str("  $(document).on('click', '[data-k=\"k' + i + '\"]', function () { fired += 10; });\n");
        html.push_str("}\n");
        html.push_str("$(document).on('click', '#start_menu_toggle', function () { fired += 1; menuOpen = !menuOpen; });\n");
        html.push_str("$(document).on('click', function (e) { if (!menuOpen) { return; } var t = $(e.target).closest('#start_menu, #start_menu_toggle, .start_menu_toggle_copy'); if (!t.length) { menuOpen = false; } });\n");
        html.push_str("$(document).on('keydown', function (e) { if (!menuOpen) { return; } if ((e.key || '') === 'Escape') { fired += 1; menuOpen = false; } });\n");
        html.push_str("globalThis.__toggleClick = function () { document.getElementById('start_menu_toggle').dispatchEvent(new Event('click', { bubbles: true })); return fired + ':' + menuOpen; };\n");
        html.push_str("globalThis.__escapeKey = function () { var ev = new Event('keydown', { bubbles: true, cancelable: true }); ev.key = 'Escape'; document.getElementById('start_menu_toggle').dispatchEvent(ev); return fired + ':' + menuOpen; };\n");
        html.push_str("</script></body></html>");
        let mut page = Page::parse(&html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 1_000_000_000)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);

        // Job 00001165: prove the batched delegate path is the one taken for
        // the ~1881 delegated handlers — one host call per click carrying
        // every selector, not one closest() per handler.
        runtime
            .eval(
                "globalThis.__dm_debug = { calls: 0, chars: 0 };\n                 var __dm_orig = globalThis.__jawn_jquery_delegate_matches;\n                 globalThis.__jawn_jquery_delegate_matches = function () {\n                   globalThis.__dm_debug.calls++;\n                   var sel = arguments[2];\n                   globalThis.__dm_debug.chars += typeof sel === 'string' ? sel.length : 0;\n                   return __dm_orig.apply(null, arguments);\n                 };",
            )
            .unwrap();

        let time = |page: &mut Page, runtime: &mut dyn JsRuntime, expr: &str| -> (u64, String) {
            let start = std::time::Instant::now();
            let out = page.eval_with_dom(runtime, expr).unwrap();
            let us = start.elapsed().as_micros() as u64;
            let text = match out {
                JsValue::String(text) => text,
                other => format!("{other:?}"),
            };
            (us, text)
        };
        let (open_us, open_state) = time(&mut page, &mut *runtime, "globalThis.__toggleClick()");
        assert!(open_state.ends_with(":true"), "the open click opens the menu: {open_state}");
        let (close_us, close_state) = time(&mut page, &mut *runtime, "globalThis.__toggleClick()");
        assert!(close_state.ends_with(":false"), "the close click closes the menu: {close_state}");
        let (open2_us, _) = time(&mut page, &mut *runtime, "globalThis.__toggleClick()");
        let (escape_us, escape_state) = time(&mut page, &mut *runtime, "globalThis.__escapeKey()");
        assert!(escape_state.ends_with(":false"), "Escape closes the menu: {escape_state}");
        // Job 00001165: the batched delegate path is the one the clicks take —
        // one host call per click carrying every delegated selector (the
        // three clicks; the direct keydown handler needs none).
        let dm = runtime
            .eval("globalThis.__dm_debug.calls + ':' + globalThis.__dm_debug.chars")
            .unwrap();
        let dm_text = match dm {
            JsValue::String(text) => text,
            other => format!("{other:?}"),
        };
        assert!(
            dm_text.starts_with("3:"),
            "one batched delegate call per click: {dm_text}"
        );
        let dm_chars: usize = dm_text
            .split(':')
            .nth(1)
            .and_then(|text| text.parse().ok())
            .unwrap_or(0);
        assert!(
            dm_chars >= 3 * 18_000,
            "every delegated selector rides in the batch: {dm_text}"
        );
        eprintln!(
            "job 00001165 start-menu shaped dispatch: open_us={open_us} close_us={close_us} open2_us={open2_us} escape_us={escape_us}"
        );
        let budget_us = 1_000_000; // vendored jQuery measured ~20-30 s on the same shape
        for (label, us) in [
            ("open", open_us),
            ("close", close_us),
            ("second open", open2_us),
            ("escape", escape_us),
        ] {
            assert!(
                us < budget_us,
                "{label} dispatch took {us} us (budget {budget_us} us) over 1893 delegated handlers"
            );
        }
    }

    fn script_response(body: &[u8]) -> jawn_web::HttpResponse {
        jawn_web::HttpResponse {
            status: 200,
            status_text: String::new(),
            headers: jawn_web::HeaderMap::new(),
            body: body.to_vec(),
            url: String::new(),
            from_cache: false,
        }
    }

    #[test]
    fn jawnjs_native_jquery_keeps_the_native_core_when_the_page_loads_vendored_jquery() {
        // Job 00001165: the real Manager layout loads <script src="/js/jquery.js">.
        // That script used to replace the native jQuery core, sending every
        // click through vendored jQuery's interpreted Sizzle delegated matching
        // (~1.75 s per click over ~1893 handlers). A page whose native jQuery
        // surface is enabled skips the vendored script; a disabled policy still
        // loads it (the external oracle mode).
        let fake = b"globalThis.__vendored_jquery_ran = true; window.$ = window.jQuery = function () { return { vendor: true }; };";
        let html = r#"<html><body><div id="list"><p class="item">one</p></div>
<script src="/js/jquery.js"></script>
<script>
  globalThis.__after = (typeof $ === 'function' && typeof __jawn_jquery_delegate_matches === 'function' && !window.__vendored_jquery_ran) ? 'native' : 'vendor';
</script></body></html>"#;
        let mut page = Page::parse(html);
        page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(
            script_response(fake),
        )]));
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 100_000)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__after").unwrap(),
            JsValue::String("native".to_string()),
            "the native core must survive the vendored jquery.js script tag"
        );
        assert_eq!(report.skipped, 1, "the vendored script is skipped: {report:?}");

        // With native jQuery disabled the same script tag still runs.
        let mut page = Page::parse(html);
        page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(
            script_response(fake),
        )]));
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let mut policy = PagePolicy::first_party();
        policy.jquery = JQueryPolicy::disabled();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 100_000)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__after").unwrap(),
            JsValue::String("vendor".to_string()),
            "a disabled native surface still lets the external jQuery load"
        );
    }

    /// The real Manager layout serves these scripts from `public/js/`; the
    /// vendored `/js/jquery.js` is the script the native core now skips.
    const REAL_MANAGER_SCRIPTS: &[&str] = &[
        "/js/jquery.js",
        "/js/translate.js?string=test",
        "/js/manager/clickfx.js?string=test",
        "/js/jquery-ui.js",
        "/js/jquery.ui.touch-punch.min.js",
        "/js/touch-threshold.js",
        "/js/numeral.min.js",
        "/js/moment.js",
        "/js/character_environments.js?string=test",
        "/js/screensaver.js?string=test",
        "/js/paperboy.js?string=test",
    ];

    fn manager_url_path(url: &str) -> &str {
        let after_scheme = match url.find("://") {
            Some(index) => &url[index + 3..],
            None => url,
        };
        match after_scheme.find('/') {
            Some(index) => &after_scheme[index..],
            None => "/",
        }
    }

    struct ManagerFilesTransport {
        root: std::path::PathBuf,
        requests: std::sync::Arc<std::sync::Mutex<Vec<String>>>,
    }

    impl jawn_web::net::Transport for ManagerFilesTransport {
        fn send(
            &mut self,
            request: &jawn_web::HttpRequest,
        ) -> Result<jawn_web::HttpResponse, jawn_web::NetError> {
            self.requests
                .lock()
                .unwrap_or_else(|poison| poison.into_inner())
                .push(request.url.clone());
            let path = manager_url_path(&request.url)
                .split(['?', '#'])
                .next()
                .unwrap_or("/");
            let body = match path.strip_prefix("/js/") {
                Some(rest) => {
                    let file = self.root.join("public").join("js").join(rest);
                    std::fs::read(&file).unwrap_or_default()
                }
                None => Vec::new(),
            };
            Ok(jawn_web::HttpResponse {
                status: 200,
                status_text: String::new(),
                headers: jawn_web::HeaderMap::new(),
                body,
                url: request.url.clone(),
                from_cache: false,
            })
        }
    }

    #[test]
    fn jawnjs_native_jquery_runs_the_real_manager_scripts_without_overflow() {
        // Job 00001206: the real Manager page loads jQuery UI and the Manager
        // plugins while keeping the native `$`/`jQuery` core. Before the fix,
        // jQuery UI's widget.extend deep-cloned window through the native
        // isPlainObject (a simplified predicate treated window and class
        // instances as plain objects) and recursed until the page thread's
        // stack overflowed; $.easing and $.speed were also missing. Run the
        // real scripts from public/js through jawnjs on the page thread's
        // stack and assert a completed run with no overflow and no failures.
        let mut html = String::from(
            "<html><body><div id=\"desktop\"><div id=\"taskbar\"></div>\
             <div id=\"start_menu\" style=\"display:none\"></div>\
             <div id=\"start_menu_toggle\" class=\"start_menu_toggle\"></div></div>",
        );
        for src in REAL_MANAGER_SCRIPTS {
            html.push_str(&format!("<script src=\"{src}\"></script>"));
        }
        html.push_str(
            "<script>globalThis.__manager_native = [typeof jQuery.ui, (typeof jQuery.ui === 'object' && jQuery.ui.version) ? String(jQuery.ui.version) : '', typeof $.easing.swing, typeof $.speed, $.isPlainObject({}), $.isPlainObject(window), $.isPlainObject($(document))].join('|');</script></body></html>",
        );
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let requests = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let thread_requests = std::sync::Arc::clone(&requests);
        // The page worker thread's stack budget (PAGE_THREAD_STACK_BYTES):
        // the real Manager bundle needs a few MB of Rust stack in a debug
        // build even though the JS call depth stays under 64 (job 00001165).
        let (executed, skipped, failures, probe) = std::thread::Builder::new()
            .name("manager-native-jquery".to_string())
            .stack_size(jawn_web::PAGE_THREAD_STACK_BYTES)
            .spawn(move || {
                let mut page = Page::parse(&html);
                page.network = Network::with_transport(ManagerFilesTransport {
                    root,
                    requests: thread_requests,
                });
                let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
                let policy = PagePolicy::first_party();
                let report = page
                    .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 100_000)
                    .expect("page runs");
                let failures: Vec<String> = report
                    .failures
                    .iter()
                    .map(|failure| {
                        format!("{} {} {}", failure.phase, failure.location(), failure.message)
                    })
                    .collect();
                let probe = runtime
                    .eval("globalThis.__manager_native")
                    .map(|value| match value {
                        JsValue::String(text) => text,
                        other => format!("{other:?}"),
                    });
                (report.executed, report.skipped, failures, probe)
            })
            .expect("spawn page thread")
            .join()
            .expect("page thread completes without a stack overflow");
        assert!(failures.is_empty(), "script failures: {failures:?}");
        assert!(executed >= REAL_MANAGER_SCRIPTS.len() - 1, "executed {executed}");
        assert_eq!(skipped, 1, "the vendored jquery.js is skipped");
        let requested = requests.lock().unwrap_or_else(|poison| poison.into_inner()).clone();
        assert!(
            !requested.iter().any(|url| url.ends_with("/js/jquery.js")),
            "the vendored jquery.js must not be fetched: {requested:?}"
        );
        let probe = probe.expect("probe eval");
        let parts: Vec<&str> = probe.split('|').collect();
        assert_eq!(parts.len(), 7, "probe shape: {probe}");
        assert_eq!(parts[0], "object", "jQuery UI loaded on the native core: {probe}");
        assert!(!parts[1].is_empty(), "jQuery UI version is visible: {probe}");
        assert_eq!(parts[2], "function", "$.easing.swing exists: {probe}");
        assert_eq!(parts[3], "function", "$.speed exists: {probe}");
        assert_eq!(parts[4], "true", "an object literal is plain: {probe}");
        assert_eq!(parts[5], "false", "window is not a plain object: {probe}");
        assert_eq!(parts[6], "false", "a jQuery collection is not a plain object: {probe}");
    }

    #[test]
    fn jawnjs_runs_native_jquery_global_ajax_events() {
        // Job 00001165: the real Manager bundle registers
        // $(document).ajaxSuccess(...) at load; the native core provides the
        // six jQuery global ajax event shortcuts and triggers them around an
        // $.ajax completion (the bundle failed with "ajaxSuccess is not a
        // function" on the native core before this).
        let html = r#"<html><body><div id="app"></div><script>
  var log = [];
  $(document).ajaxStart(function () { log.push('start'); });
  $(document).ajaxSend(function (event, xhr, settings) { log.push('send:' + settings.url); });
  $(document).ajaxSuccess(function (event, xhr, settings) { log.push('success:' + xhr.status + ':' + settings.url); });
  $(document).ajaxError(function (event, xhr, settings) { log.push('error:' + xhr.status + ':' + settings.url); });
  $(document).ajaxComplete(function (event, xhr, settings) { log.push('complete:' + xhr.status); });
  $(document).ajaxStop(function () { log.push('stop'); });
  function FakeXHR() { this.status = 0; this.statusText = ''; this.readyState = 0; this.responseText = ''; }
  FakeXHR.prototype.open = function (method, url) { this.url = url; };
  FakeXHR.prototype.setRequestHeader = function () {};
  FakeXHR.prototype.getResponseHeader = function () { return null; };
  FakeXHR.prototype.getAllResponseHeaders = function () { return ''; };
  FakeXHR.prototype.abort = function () {};
  FakeXHR.prototype.send = function () {
    this.readyState = 4;
    if (String(this.url).indexOf('/bad') >= 0) {
      this.status = 500;
      this.statusText = 'Server Error';
      this.responseText = 'no';
    } else {
      this.status = 200;
      this.statusText = 'OK';
      this.responseText = '{"ok":true}';
    }
    if (typeof this.onload === 'function') this.onload.call(this, { type: 'load', target: this });
  };
  globalThis.XMLHttpRequest = FakeXHR;
  $.ajax({ url: 'https://jawnos.test/a', dataType: 'json' });
  $.ajax({ url: 'https://jawnos.test/bad' });
  globalThis.__ajax_events = log.join('|');
</script></body></html>"#;
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = PagePolicy::first_party();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
            .expect("page runs");
        assert!(report.ok(), "script failures: {:?}", report.failures);
        assert_eq!(
            runtime.eval("globalThis.__ajax_events").unwrap(),
            JsValue::String(
                "start|send:https://jawnos.test/a|success:200:https://jawnos.test/a|complete:200|stop|start|send:https://jawnos.test/bad|error:500:https://jawnos.test/bad|complete:500|stop"
                    .to_string()
            )
        );
    }

    #[test]
    fn jawnjs_page_thread_stack_budget_holds_a_deep_js_recursion() {
        // Job 00001165: the real Manager bundle needs a few MB of Rust stack
        // for its load in a debug build even though the JS call depth stays
        // under 64; PageWorker runs the page on PAGE_THREAD_STACK_BYTES, so a
        // script that recurses near the runtime's 256-call budget completes
        // on the host thread instead of overflowing a 2 MiB default stack.
        let html = r#"<html><body><script>
  function dive(n) { return n <= 0 ? 0 : 1 + dive(n - 1); }
  globalThis.__deep = dive(240);
</script></body></html>"#;
        let (deep, failures) = std::thread::Builder::new()
            .name("page-thread-stack-budget".to_string())
            .stack_size(jawn_web::PAGE_THREAD_STACK_BYTES)
            .spawn(move || {
                let mut page = Page::parse(html);
                let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
                let policy = PagePolicy::first_party();
                let report = page
                    .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 0)
                    .expect("page runs");
                let deep = runtime.eval("globalThis.__deep").unwrap();
                (deep, report.failures.len())
            })
            .expect("spawn page thread")
            .join()
            .expect("page thread completes without a stack overflow");
        assert_eq!(failures, 0, "the 240-deep recursion is not a script failure");
        assert_eq!(deep, JsValue::Number(240.0));
    }
}
