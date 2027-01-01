//! A9.3 accessibility exit checks for `jawn-web`.
//!
//! Pins the A9 exit as executable tests over the public API: the tree from a
//! live `Page`, the AT-SPI snapshot JSON (roles atspi names, interfaces,
//! states, stable handles), the handle-indexed walker (parent/children/path,
//! focus and activate against the live DOM, refusing disabled controls), the
//! Android snapshot shape, and keyboard focus navigation order.

use jawn_web::{
    activate_accessibility_node, build_accessibility_tree, focus_accessibility_node,
    AccessibilityNode, Role,
};

const FORM_PAGE: &str = "<html><head><title>Shop</title></head><body>\
     <header><h1>Welcome</h1></header>\
     <nav><a href=\"/home\">Home</a></nav>\
     <main><form>\
       <label for=\"q\">Search</label>\
       <input id=\"q\" type=\"search\" placeholder=\"Find\" required value=\"cats\">\
       <label><input id=\"agree\" type=\"checkbox\" checked> Agree</label>\
       <button id=\"off\" disabled>Off</button>\
       <button id=\"go\" onclick=\"this.dataset.clicked='1'\">Go</button>\
     </form></main>\
     <img src=\"x\" alt=\"A cat\">\
     </body></html>";

#[test]
fn tree_and_atspi_snapshot_carry_roles_names_states_and_handles() {
    let page = jawn_web::Page::parse(FORM_PAGE);
    let tree: AccessibilityNode = page.accessibility_tree();
    assert_eq!(tree.role, Role::Document);
    assert_eq!(tree.name, "Shop");
    assert_eq!(tree.find_role(Role::Heading).unwrap().name, "Welcome");
    assert_eq!(tree.find_role(Role::Link).unwrap().name, "Home");

    let snapshot = tree.atspi_snapshot_json();
    for needle in [
        "\"id\":1",
        "\"role\":\"document web\"",
        "\"role\":\"push button\"",
        "\"role\":\"entry\"",
        "\"role\":\"link\"",
        "\"name\":\"Search\"",
        "\"interfaces\":[\"component\",\"action\",\"text\"]",
        "\"editabletext\"",
        "\"hyperlink\"",
        "\"required\"",
        "\"showing\"",
        "\"checked\"",
    ] {
        assert!(snapshot.contains(needle), "snapshot misses {needle}: {snapshot}");
    }
    // The disabled button is present but carries no enabled state.
    let off = tree
        .flatten()
        .into_iter()
        .find(|node| node.name == "Off" && node.role == Role::Button)
        .expect("disabled button in tree");
    assert!(off.disabled);
}

#[test]
fn walker_resolves_handles_and_drives_the_live_dom() {
    let mut page = jawn_web::Page::parse(FORM_PAGE);
    let tree = page.accessibility_tree();
    let walker = tree.atspi_walker();
    assert!(walker.len() > 5);
    assert_eq!(walker.root_handle(), Some(1));

    let buttons = walker.find_by_role(Role::Button);
    assert_eq!(buttons.len(), 2);
    let go = walker.find_by_role_and_name(Role::Button, "Go");
    assert_eq!(go.len(), 1);
    let handle = go[0];
    assert!(walker.entry(handle).is_some());
    assert!(!walker.children(handle).is_empty() || walker.parent(handle).is_some());
    assert!(!walker.path(handle).is_empty());

    // Focus and activate work against the live document.
    assert!(walker.focus(&mut page.dom, handle));
    assert_eq!(page.dom.active_element(), walker.node_for_handle(handle));
    assert!(walker.activate(&mut page.dom, handle));

    // The disabled control refuses both.
    let off = walker.find_by_role_and_name(Role::Button, "Off")[0];
    assert!(!walker.focus(&mut page.dom, off));
    assert!(!walker.activate(&mut page.dom, off));

    // Unknown handles are refused, not panicked on.
    assert!(!walker.focus(&mut page.dom, 9_999));
    assert!(!walker.activate(&mut page.dom, 9_999));
}

#[test]
fn android_snapshot_and_focus_navigation_follow_the_page() {
    let page = jawn_web::Page::parse(FORM_PAGE);
    let tree = page.accessibility_tree();
    let android = tree.android_snapshot_json();
    for needle in [
        "\"className\":\"android.widget.EditText\"",
        "\"className\":\"android.widget.Button\"",
        "\"clickable\":true",
        "\"editable\":true",
        "\"checkable\":true",
        "\"checked\":true",
        "\"enabled\":false",
    ] {
        assert!(android.contains(needle), "android snapshot misses {needle}: {android}");
    }

    let focusable: Vec<&AccessibilityNode> = tree.focusable_nodes();
    assert!(focusable.len() >= 3, "search, checkbox and the button are focusable");
    let first = tree.next_focusable(None, true).expect("first tab stop");
    let second = tree.next_focusable(first.node, true).expect("second tab stop");
    assert_ne!(first.node, second.node);
    // The disabled button never becomes a tab stop.
    assert_ne!(first.name, "Off");
    assert_ne!(second.name, "Off");
}

const MANAGER_ARIA_PAGE: &str = "<html><head><title>Manager</title></head><body>\
     <div role=\"tablist\" aria-label=\"Views\">\
       <div role=\"tab\" aria-selected=\"true\">Summary</div>\
       <div role=\"tab\" aria-selected=\"false\">Details</div>\
     </div>\
     <button aria-haspopup=\"menu\" aria-expanded=\"false\">File</button>\
     <div role=\"status\" aria-live=\"polite\" aria-busy=\"true\">Saving</div>\
     <a href=\"/\" aria-current=\"page\">Home</a>\
     <fieldset><legend>Shipping address</legend><input aria-label=\"Street\"></fieldset>\
     <svg width=\"10\" height=\"10\"><title>Status icon</title></svg>\
     </body></html>";

#[test]
fn manager_page_aria_states_selected_expanded_busy_and_names_reach_snapshots() {
    let page = jawn_web::Page::parse(MANAGER_ARIA_PAGE);
    let tree = page.accessibility_tree();
    assert_eq!(tree.find_role(Role::Tab).unwrap().selected, Some(true));
    let button = tree.find_role(Role::Button).unwrap();
    assert_eq!(button.expanded, Some(false));
    assert!(button.haspopup);
    let status = tree.find_role(Role::Status).unwrap();
    assert!(status.busy);
    assert_eq!(status.live.as_deref(), Some("polite"));
    assert_eq!(tree.find_role(Role::Link).unwrap().current.as_deref(), Some("page"));
    assert_eq!(tree.find_role(Role::Group).unwrap().name, "Shipping address");
    assert_eq!(tree.find_role(Role::Image).unwrap().name, "Status icon");
    let snapshot = tree.atspi_snapshot_json();
    for needle in [
        "\"expandable\",\"collapsed\"",
        "\"has-popup\"",
        "\"busy\"",
        "\"active\"",
        "\"live\"",
        "\"selectable\",\"selected\"",
    ] {
        assert!(snapshot.contains(needle), "atspi snapshot misses {needle}: {snapshot}");
    }
    let android = tree.android_snapshot_json();
    for needle in [
        "\"expandable\":true,\"expanded\":false",
        "\"busy\":true",
        "\"haspopup\":true",
        "\"live\":\"polite\"",
        "\"selected\":true",
    ] {
        assert!(android.contains(needle), "android snapshot misses {needle}: {android}");
    }
}

#[test]
fn module_helpers_focus_and_activate_a_parsed_tree() {
    let mut dom = jawn_web::Dom::parse(FORM_PAGE);
    let tree = build_accessibility_tree(&dom);
    let go = tree
        .flatten()
        .into_iter()
        .find(|node| node.role == Role::Button && node.name == "Go")
        .and_then(|node| node.node)
        .expect("Go button node");
    assert!(focus_accessibility_node(&mut dom, go));
    assert!(activate_accessibility_node(&mut dom, go));
}
