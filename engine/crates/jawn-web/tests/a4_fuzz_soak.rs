//! A4.5 fuzz/soak corpus: a deterministic mutation corpus of malformed
//! HTML/script never panics the engine, hostile host-boundary arguments are
//! refused, and a long-running page with a one-shot timer settles to idle at
//! rest (no pending wakeup, no free-running animation frames).

use jawn_web::{
    validate_host_name, validate_host_string, NullRuntime, Page, ReentrancyGuard,
    MAX_HOST_REENTRANCY_DEPTH, MAX_HOST_STRING_BYTES,
};

const SEED_PAGE: &str = "<!doctype html><html><head>\
<style>body{color:#111} .a{position:fixed;width:100%} img[width=\"1\"]{display:none}</style>\
</head><body><div id=\"a\" class=\"a\"><p>hello <b>world</b></p>\
<table><tr><td>x</td></tr></table>\
<img src=\"data:image/gif;base64,R0lGODlhAQABAAAAACw=\">\
<textarea><script>literal()</script></textarea></div>\
<script>var x = [1,2,3].map(function (v) { return v * 2; }); console.log(x);</script>\
</body></html>";

const TOKENS: &[char] = &[
    '<', '>', '&', '"', '\'', '{', '}', '/', ';', '=', ' ', '\n', '\t', '0', 'x', '\0', '[', ']',
    '(', ')', ':', '\\',
];

fn next(seed: &mut u64) -> u64 {
    *seed = seed
        .wrapping_mul(6364136223846793005)
        .wrapping_add(1442695040888963407);
    *seed >> 33
}

fn mutate(base: &str, seed: &mut u64) -> String {
    let mut chars: Vec<char> = base.chars().collect();
    let edits = 1 + (next(seed) as usize % 6);
    for _ in 0..edits {
        let at = (next(seed) as usize) % (chars.len() + 1);
        match next(seed) % 3 {
            0 => chars.insert(at, TOKENS[(next(seed) as usize) % TOKENS.len()]),
            1 if !chars.is_empty() => {
                let index = at.min(chars.len() - 1);
                chars.remove(index);
            }
            _ if !chars.is_empty() => {
                let index = at.min(chars.len() - 1);
                chars[index] = TOKENS[(next(seed) as usize) % TOKENS.len()];
            }
            _ => chars.insert(at, '<'),
        }
    }
    chars.into_iter().collect()
}

#[test]
fn deterministic_mutation_corpus_never_panics() {
    let mut seed = 0x5eed_a4f0_u64;
    let mut runtime = NullRuntime;
    for _ in 0..256 {
        let input = mutate(SEED_PAGE, &mut seed);
        let page = Page::parse(&input);
        let _scene = page.scene(320, 240);
        let _frame = page.frame(64, 64);
        let _scripts = page.scripts();
        let _ = page.run_scripts(&mut runtime);
    }
}

#[test]
fn hostile_host_boundary_arguments_are_refused() {
    assert!(validate_host_name("").is_err(), "an empty name is refused");
    assert!(
        validate_host_name("bad\0name").is_err(),
        "a NUL in a name is refused"
    );
    assert!(validate_host_name("valid_name").is_ok());

    let oversize = "x".repeat(MAX_HOST_STRING_BYTES + 1);
    assert!(
        validate_host_string(&oversize, 0).is_err(),
        "an oversized string is refused"
    );
    assert!(
        validate_host_string("bad\0value", 0).is_err(),
        "a NUL in a string is refused"
    );
    assert!(validate_host_string("ok", 0).is_ok());

    let mut guards = Vec::new();
    for _ in 0..MAX_HOST_REENTRANCY_DEPTH {
        guards.push(ReentrancyGuard::enter().unwrap());
    }
    assert!(
        ReentrancyGuard::enter().is_err(),
        "re-entrancy past the cap is refused"
    );
    guards.pop();
    assert!(
        ReentrancyGuard::enter().is_ok(),
        "dropping a guard recovers the depth"
    );
}

#[test]
fn long_running_page_settles_to_idle() {
    let mut page = Page::parse("<body><div>soak</div></body>");
    page.timers.set_now(0);
    page.timers.set_timer(1, 250, false).unwrap();
    assert_eq!(
        page.next_wakeup_ms(),
        Some(250),
        "one pending one-shot timer wakes once"
    );

    let mut runtime = NullRuntime;
    let _ = page.pump_async_at(&mut runtime, 0, 250);
    assert_eq!(
        page.next_wakeup_ms(),
        None,
        "after the only timer fires the page is idle"
    );
    assert!(
        !page.has_animation_frames(),
        "no free-running animation frame loop"
    );

    // A long soak with nothing due performs no work and schedules no wakeup.
    for now in 251..1251u64 {
        let _ = page.pump_async_at(&mut runtime, 0, now);
    }
    assert_eq!(page.next_wakeup_ms(), None, "the soak stays idle at rest");

    // A hidden view schedules no wakeup even with a pending timer.
    page.set_visible(false);
    page.timers.set_timer(2, 100, false).unwrap();
    assert_eq!(
        page.next_wakeup_ms(),
        None,
        "a hidden view sleeps with zero wakeups"
    );
    page.set_visible(true);
    assert!(
        page.next_wakeup_ms().is_some(),
        "visible again resumes the deadline"
    );
}
