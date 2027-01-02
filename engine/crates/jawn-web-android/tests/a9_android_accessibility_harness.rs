//! A9.2 host-testable Android accessibility harness.
//!
//! The TalkBack-shaped walk over the Android bridge: build the provider's flat
//! tree, dump it the way `uiautomator dump` shows it, then drive the actions a
//! screen reader performs (Focus, SetText, Click, ScrollForward, ClearFocus)
//! and re-read the snapshot. It exercises the same functions the FFI
//! (`jawn_web_android_accessibility_json` / `_action`) and the Android
//! preload runner (`scripts/jawn_web_measure.pl --peer phone --a11y`) serve,
//! so the host row and the on-device row share one record.

use jawn_web_android::{dump_text, snapshot_json, AndroidPageHost};

const PAGE: &str = r#"<html><head><style>
#list { height: 20px; width: 160px; overflow-y: auto; }
#list div { height: 16px; }
</style></head><body>
<h1>Accessibility bridge</h1>
<button id="go" aria-expanded="false">Go</button>
<input id="q" type="text" placeholder="Find">
<input id="cb" type="checkbox" checked>
<div id="list"><div>One</div><div>Two</div><div>Three</div></div>
<button id="off" disabled>Off</button>
<script>
globalThis.__a11y = { clicks: 0, input: 0 };
var go = document.getElementById('go');
go.addEventListener('click', function () {
  __a11y.clicks += 1;
  go.setAttribute('aria-expanded', 'true');
});
var q = document.getElementById('q');
q.addEventListener('input', function () { __a11y.input += 1; });
</script>
</body></html>"#;

fn host() -> AndroidPageHost {
    AndroidPageHost::new(PAGE, "https://jawnos.test", 320, 200, true).expect("host")
}

#[test]
fn provider_dump_lists_classes_states_bounds_and_consistent_ids() {
    let host = host();
    let nodes = host.accessibility_snapshot();
    let json = snapshot_json(&nodes);
    let dump = dump_text(&nodes);
    assert!(nodes.len() > 6, "nodes={}", nodes.len());
    assert_eq!(nodes[0].id, 1, "document root is id 1");
    for node in &nodes {
        assert!(
            node.parent == 0 || nodes.iter().any(|parent| parent.id == node.parent),
            "parent {} missing for node {}",
            node.parent,
            node.id
        );
        for child in &node.children {
            assert!(
                nodes.iter().any(|entry| entry.id == *child),
                "child {child} missing for node {}",
                node.id
            );
        }
    }
    assert!(dump.contains("android.widget.Button"), "{dump}");
    assert!(dump.contains("text=\"Accessibility bridge\""), "{dump}");
    assert!(dump.contains("clickable"), "{dump}");
    assert!(dump.contains("bounds="), "{dump}");
    assert_eq!(dump.lines().count(), nodes.len(), "{dump}");
    assert!(json.starts_with('[') && json.ends_with(']'));
    assert_eq!(json.matches("\"id\":").count(), nodes.len());
    assert_eq!(json.matches("\"class\":").count(), nodes.len());
}

#[test]
fn talkback_walk_focuses_clicks_sets_text_scrolls_and_clears_focus() {
    let mut host = host();
    let nodes = host.accessibility_snapshot();
    let button = nodes
        .iter()
        .find(|node| node.name == "Go")
        .cloned()
        .expect("Go button");
    let input = nodes
        .iter()
        .find(|node| node.editable)
        .cloned()
        .expect("editable input");
    let list = nodes
        .iter()
        .find(|node| node.scrollable)
        .cloned()
        .expect("scrollable list");
    assert!(button.clickable, "the Go button is clickable");
    assert!(input.focusable, "the input is focusable");
    assert!(
        nodes.iter().any(|node| node.disabled && node.name == "Off"),
        "the disabled button reports disabled"
    );

    // Focus: the input reports focused in the next snapshot.
    let focus = host
        .accessibility_action(input.id, 1, None, None)
        .expect("focus");
    assert!(focus.handled);
    let after_focus = host.accessibility_snapshot();
    let focused_input = after_focus
        .iter()
        .find(|node| node.id == input.id)
        .expect("input after focus");
    assert!(focused_input.focused, "the input reports focused");

    // SetText: the value changes and the page's input listener runs.
    let set_text = host
        .accessibility_action(input.id, 32, Some("typed"), None)
        .expect("set text");
    assert!(set_text.handled);
    assert_eq!(set_text.value.as_deref(), Some("typed"));

    // Click: the JS listener runs and aria-expanded flips.
    let click = host
        .accessibility_action(button.id, 16, None, None)
        .expect("click");
    assert!(click.handled);
    let after_click = host.accessibility_snapshot();
    let button_after = after_click
        .iter()
        .find(|node| node.id == button.id)
        .expect("button after click");
    assert_eq!(button_after.expanded, Some(true), "aria-expanded flipped");

    // Scroll: the scrollable container moves.
    let scroll = host
        .accessibility_action(list.id, 4096, None, None)
        .expect("scroll");
    assert!(scroll.handled);
    assert!(
        scroll.scroll.map(|(_, top)| top > 0).unwrap_or(false),
        "scroll={:?}",
        scroll.scroll
    );

    // ClearFocus: nothing reports focused afterwards.
    let clear = host
        .accessibility_action(input.id, 2, None, None)
        .expect("clear focus");
    assert!(clear.handled);
    let after_clear = host.accessibility_snapshot();
    assert!(
        !after_clear.iter().any(|node| node.focused),
        "no node is focused after ClearFocus"
    );

    let js = host
        .runtime_mut()
        .eval("__a11y.clicks + ',' + __a11y.input")
        .unwrap();
    assert_eq!(js.as_str(), Some("1,1"), "js={js:?}");
    let dump = dump_text(&after_click);
    assert!(dump.contains("value=\"typed\""), "{dump}");
}
