# Window animations in jawn-web

How the Manager's window effects (`public/js/manager/windows/05_effects.js`,
`06_emerge.js`, `02_fit.js` and `public/css/manager.css`) run on the
`jawn-web` engine with the same timing and event contract as Qt WebEngine and
Chromium.

## CSS animations

- `engine/crates/jawn-web/src/css.rs` parses `@keyframes` (and
  `@-webkit-keyframes`) into `StyleSheet.keyframes` (`Keyframe` offsets in
  basis points, `from`/`to`/percentage stops, comma lists), kept through
  `for_viewport`.
- `engine/crates/jawn-web/src/style.rs` parses the `animation` shorthand
  (`name duration timing-function delay iteration-count direction fill-mode
  play-state`) and its longhands into `ComputedStyle.animations` /
  `animation_count` (two slots, fixed point so `ComputedStyle` stays `Copy + Eq`).
  Times accept `ms`/`s` and `calc()` over custom properties; timing functions
  cover `linear`/`ease*`/`cubic-bezier()`/`steps()`. `transform` parses the
  full function list (`translate`/`translateX`/`translateY`, `scale`/`scaleX`/
  `scaleY`, `rotate`) with `calc()` and resolved custom properties, and
  `transform-origin` parses keywords/lengths/percentages.
- `custom-property` capacity was raised to 48 slots: the Manager body defines
  more than 8 properties and the `--je-*` window-effect variables (`--je-time`,
  `--je-bounce`, ...) were being evicted, leaving every window effect at 0ms.

## Animation timeline and painting

- `engine/crates/jawn-web/src/anim.rs` owns `CssAnimations`: it discovers the
  animations from the DOM snapshot + stylesheet (resolving stops against each
  element's custom properties), starts/restarts them when a class changes,
  tracks delay/iterations/direction/fill/play-state, samples keyframe intervals
  with the timing function, and returns `animationstart`/
  `animationiteration`/`animationend` events.
- `Page` (`lib.rs`) syncs the timeline before layout (`frame`, `scene`,
  `scene_with_canvas_slots`), passes `AnimationOverrides` into layout by DOM
  node id, bumps the style generation when the sampled overrides change (so the
  scene cache repaints while an animation runs), wakes the host at
  `ANIMATION_FRAME_MS` (16ms) while running, and dispatches the animation events
  in `pump_async_at` to both DOM and JS listeners (`ev.target` checked by the
  window scripts, bubbling from the animated window).
- `layout.rs` applies an element's opacity and transform to its painted
  subtree: translation-only lists shift nodes in place; scale/rotation
  rasterize the subtree and resample it through the inverse affine matrix
  around `transform-origin` (capped in size, falling back to opacity).

## Web Animations API

`Element.animate` is provided by the DOM shim in `dom_bindings.rs`
(`waapiAnimate`): it normalises keyframes (`offset` included), interpolates
`transform` function lists and `opacity`, honours `duration`, `delay`,
`easing` (named + `cubic-bezier()`), `fill` (`none`/`forwards`/`backwards`/
`both`), `playbackRate`, `cancel()`/`finish()`, `onfinish`/`oncancel`,
`currentTime`, `playState`, `finished`, and
`effect.getTiming()`/`getKeyframes()`/`setKeyframes()`, writing the sampled
values to the element's inline style on `requestAnimationFrame`.

## Verification

- `cargo test -p jawn-web --lib --features jawnjs` (842 tests green before the
  custom-property capacity change) covers keyframe/animation/transform parsing,
  easing curves, transform interpolation, window bounce/crumble sampling,
  `animationend` dispatch and the `el.animate` shim.
- `engine/crates/jawn-web/tests/window_animations.rs` parses the real
  `public/css/manager.css` (all window-effect keyframes and classes, Window
  Effects levels scaling) and plays a real `.wind.jawnos_effect_in` bounce with
  `animationend` and class re-add restart.
- Re-run after the capacity change: `cargo test -p jawn-web --test
  window_animations` and the `a47_real_page` integration test.
