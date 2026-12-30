// tests-for: engine/crates/jawn-web-leaf/src/indexeddb.rs engine/crates/jawn-web-host/src/page.rs engine/crates/jawn-web/tests/a4_12_async_indexeddb.rs
// covers:    A4.12 — the asynchronous IndexedDB shim (`indexedDB.open`,
//            `IDBFactory.deleteDatabase`, request/transaction/object-store
//            callbacks) over the house storage policy: open -> create object
//            store -> put/get/delete in a transaction -> abort rollback, and a
//            storage-refused origin keeps the policy refusal.

#![cfg(feature = "jawnjs")]

use std::time::{Duration, Instant};

use jawn_web::{
    IndexedDbError, JawnJsRuntime, JsRuntime, JsValue, Page, PagePolicy, StoragePolicy,
};

fn wait_for(runtime: &mut JawnJsRuntime, flag: &str) {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        runtime.drain_jobs().unwrap();
        if runtime.eval(flag).unwrap() == JsValue::Bool(true) {
            break;
        }
        assert!(Instant::now() < deadline, "{flag} never became true");
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[test]
fn async_indexeddb_shim_opens_stores_puts_gets_deletes_and_aborts() {
    let mut page = Page::parse("<div id=\"root\">idb</div>");
    let mut runtime = JawnJsRuntime::new().unwrap();
    page.run_page(
        "https://jawnos.test/manager",
        &mut runtime,
        &PagePolicy::first_party(),
        0,
    )
    .unwrap();
    runtime
        .eval(
            r#"
globalThis.flow = [];
globalThis.done = false;
globalThis.lastValue = null;
var open = indexedDB.open('app', 1);
open.onerror = function () { flow.push('open-error:' + open.error.name); done = true; };
open.onupgradeneeded = function (event) {
  event.target.result.createObjectStore('kv');
  flow.push('upgradeneeded');
};
open.onsuccess = function () {
  var db = open.result;
  flow.push('open');
  var tx = db.transaction(['kv'], 'readwrite');
  var store = tx.objectStore('kv');
  store.put({ n: 1 }, 'one');
  store.put({ n: 2 }, 'two');
  store.delete('two');
  var got = store.get('one');
  got.onsuccess = function () { flow.push('get:' + got.result.n); };
  tx.oncomplete = function () {
    flow.push('complete');
    var tx2 = db.transaction(['kv'], 'readwrite');
    var s2 = tx2.objectStore('kv');
    s2.delete('one');
    tx2.onabort = function () {
      flow.push('aborted');
      var tx3 = db.transaction(['kv'], 'readonly');
      var g3 = tx3.objectStore('kv').get('one');
      g3.onsuccess = function () {
        lastValue = g3.result && g3.result.n;
        flow.push('after-abort:' + lastValue);
        done = true;
      };
    };
    tx2.abort();
  };
};
"#,
        )
        .unwrap();
    wait_for(&mut runtime, "done");
    assert_eq!(
        runtime.eval("flow.join(',')").unwrap(),
        JsValue::String("upgradeneeded,open,get:1,complete,aborted,after-abort:1".into())
    );
    assert_eq!(runtime.eval("lastValue").unwrap(), JsValue::Number(1.0));
    let origin = "https://jawnos.test";
    assert_eq!(page.indexeddb.databases(origin), vec!["app"]);
    assert_eq!(
        page.indexeddb
            .get(origin, "app", "kv", "one")
            .unwrap()
            .as_deref(),
        Some("{\"n\":1}")
    );
    assert_eq!(page.indexeddb.get(origin, "app", "kv", "two").unwrap(), None);
    assert!(page.indexeddb.delete_database(origin, "app"));
}

#[test]
fn storage_refused_origin_keeps_the_async_indexeddb_policy_refusal() {
    let mut page = Page::parse("<div id=\"root\">refused</div>");
    let mut runtime = JawnJsRuntime::new().unwrap();
    let mut policy = PagePolicy::untrusted();
    policy.storage = StoragePolicy::house().allow_origin("https://allowed.test");
    page.run_page("https://refused.test/page", &mut runtime, &policy, 0)
        .unwrap();
    runtime
        .eval(
            r#"
globalThis.refusal = null;
globalThis.done = false;
var req = indexedDB.open('app', 1);
req.onupgradeneeded = function () {
  refusal = { name: 'upgraded', message: 'store was created' };
  done = true;
};
req.onsuccess = function () {
  refusal = { name: 'opened', message: 'opened' };
  done = true;
};
req.onerror = function () { refusal = req.error; done = true; };
"#,
        )
        .unwrap();
    wait_for(&mut runtime, "done");
    assert_eq!(
        runtime.eval("refusal.name").unwrap(),
        JsValue::String("SecurityError".into())
    );
    match runtime.eval("refusal.message").unwrap() {
        JsValue::String(message) => {
            assert!(message.contains("refused"), "{message}");
            assert!(message.contains("https://refused.test"), "{message}");
        }
        other => panic!("expected a refusal message, got {other:?}"),
    }
    assert!(page.indexeddb.databases("https://refused.test").is_empty());
    assert!(matches!(
        page.indexeddb.open("https://refused.test", "app", &[]),
        Err(IndexedDbError::NotAllowed(_))
    ));

    // The allowlisted origin is not refused by the same policy.
    let mut allowed = Page::parse("<div id=\"root\">allowed</div>");
    let mut allowed_runtime = JawnJsRuntime::new().unwrap();
    allowed
        .run_page("https://allowed.test/page", &mut allowed_runtime, &policy, 0)
        .unwrap();
    allowed_runtime
        .eval(
            r#"
globalThis.allowedDone = false;
globalThis.allowedError = null;
var ok = indexedDB.open('app', 1);
ok.onupgradeneeded = function (event) { event.target.result.createObjectStore('kv'); };
ok.onerror = function () { allowedError = ok.error && ok.error.message; allowedDone = true; };
ok.onsuccess = function () { allowedDone = true; };
"#,
        )
        .unwrap();
    wait_for(&mut allowed_runtime, "allowedDone");
    assert_eq!(allowed_runtime.eval("allowedError").unwrap(), JsValue::Null);
    assert_eq!(
        allowed.indexeddb.databases("https://allowed.test"),
        vec!["app"]
    );
}
