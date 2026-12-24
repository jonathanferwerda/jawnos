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
}
