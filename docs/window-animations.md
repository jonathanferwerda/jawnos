# Window animations in jawn-web

How the Manager's window effects (`public/js/manager/windows/05_effects.js`,
`06_emerge.js`, `02_fit.js` and `public/css/manager.css`) run on the
`jawn-web` engine with the same timing and event contract as Qt WebEngine and
Chromium.

## CSS animations

- `engine/crates/jawn-web-dom/src/css.rs` parses `@keyframes` (and
  `@-webkit-keyframes`) into `StyleSheet.keyframes` (`Keyframe` offsets in
  basis points, `from`/`to`/percentage stops, comma lists), kept through
  `for_viewport`.
- `engine/crates/jawn-web-dom/src/style.rs` parses the `animation` shorthand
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

- `engine/crates/jawn-web-dom/src/anim.rs` owns `CssAnimations`: it discovers the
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
  window scripts, bubbling from the animated window). Events sampled during a
  `frame`/`scene` turn are queued on the page and delivered on the next
  `pump_async_at`, so a host that paints between pumps never drops
  `animationstart`/`animationiteration`/`animationend`.
- `layout.rs` applies an element's opacity and transform without rasterising:
  translation-only lists shift nodes in place; scale/rotation attach the
  affine transform to the real scene nodes (`jawn_ui::Node.transform`, a
  fixed-point `Affine2D` around `transform-origin`). `jawn-ui` paints a
  transformed node through a transform target (axis-aligned fills stay one
  fill; rotated shapes scan-convert per row), damages its visual bounds, and
  hit-tests by the inverse transform, so actions and clips survive. The same
  matrix is recorded per element and accumulated down the DOM so
  `layout_element_boxes`/`getBoundingClientRect`/`elementsFromPoint` follow
  the transform (including a running animation's overrides via
  `LayoutBindings`).

## Web Animations API

`Element.animate` is provided by the DOM shim in `dom_bindings.rs`
(`waapiAnimate`): it normalises keyframes (`offset` included), interpolates
`transform` function lists and `opacity`, honours `duration`, `delay`,
`easing` (named + `cubic-bezier()`), `fill` (`none`/`forwards`/`backwards`/
`both`), `playbackRate`, `cancel()`/`finish()`, `onfinish`/`oncancel`,
`currentTime`, `playState`, `finished`, and
`effect.getTiming()`/`getKeyframes()`/`setKeyframes()`, writing the sampled
values to the element's inline style on `requestAnimationFrame`.

## Reduced motion and matchMedia

- `css.rs` supports `prefers-reduced-motion: reduce|no-preference`,
  `hover`, `pointer`/`any-pointer`, `min-height`/`max-height`/`height` media
  features. `StyleSheet.reduced_motion` (default off) is read by
  `for_viewport`; `Page::set_prefers_reduced_motion(bool)` updates the page
  stylesheet, the DOM style snapshot and the style generation, so the
  Manager's `@media (prefers-reduced-motion: reduce)` rules shorten its
  window effects to 1ms and CSS animation sync reads the filtered sheet.
- `window.matchMedia(query)` is implemented in the DOM shim over the host
  function `__jawn_match_media` (`layout_api::match_media_json`): it evaluates
  the same media-query list against the current viewport and the reduced-motion
  flag (desktop hover/fine-pointer defaults) and returns
  `{ media, matches, onchange, add|removeEventListener, add|removeListener }`.
  The Manager's window effects, health canvas and companion motion checks read
  it.

## CSS transitions and the Manager dock

- `engine/crates/jawn-web-dom/src/style.rs` parses the `transition` shorthand
  (`property duration timing-function delay`, comma lists, `cubic-bezier()`,
  `calc()` over custom properties, `none`) and the four longhands into
  `ComputedStyle.transitions` / `transition_count` (eight slots, `Copy + Eq`,
  default property `all`). `TransitionProperty` covers `top`, `right`,
  `bottom`, `left`, `transform` and `opacity`; other names keep their slot and
  snap, as a zero-duration transition would.
- `CssAnimations::sync_at` takes an optional `(dom style revision, base
  stylesheet generation, width, height)` key; when it matches the last
  discovery (a text-only DOM update), it skips the full-document
  `collect_animations` style walk and only advances running
  animations/transitions. The layout style cache (`layout::StyleCache`) reuses
  resolved styles for the same key.
- `engine/crates/jawn-web-dom/src/anim.rs` `CssAnimations::sync` compares each
  transition-carrying element's base style with the previous sync and starts,
  retargets or drops a transition for a changed supported property. Overrides
  paint `bottom`/`top`/`left`/`right`, `transform` and `opacity` through
  `AnimationOverride`, bump the style generation and wake the host every
  `ANIMATION_FRAME_MS` while a transition runs. CSS animations still win where
  both touch the same property. This is what runs the dock's `bottom` tuck and
  each face's `transform`/`opacity` feather (the real `manager.css` rules at
  the `body.jawnos_shell_ready` level).
- Signed inset offsets are required end to end: `style::parse_length_unit`
  clamps box sizes to zero, so `style::parse_offset_length` keeps a negative
  `top`/`right`/`bottom`/`left` and `layout::resolve_offset_length` resolves it
  signed instead of clamping at layout. The dock's `bottom: -77px` tuck had
  been clamped to 0, leaving the backing fixed on screen.
- `dom_bindings.rs` adds `nextSibling`/`previousSibling`/
  `firstElementChild`/`lastElementChild`/`childElementCount`/
  `nextElementSibling`/`previousElementSibling`/`hasChildNodes` to the DOM
  wrapper; real jQuery 3.6.1's `.children()` walks `firstChild` + `nextSibling`,
  so its absence left `.children()` empty and `jawnosDockAppsRender` could not
  remove the previous faces (ten dock icons instead of five). `LIFECYCLE_JS`
  now sets `document.readyState` to `interactive` then `complete` around the
  lifecycle events.

## Verification

- `cargo test -p jawn-web --lib --features jawnjs` (856 tests) covers
  keyframe/animation/transform parsing, media/reduced-motion queries, easing
  curves, transform interpolation, window bounce/crumble sampling, scene
  transform paint/hit-test, `animationend`/`animationstart` delivery (including
  events sampled on a frame turn and delivered by the next pump), bounding-box
  and elementFromPoint following a transform animation, and the `el.animate`
  and `matchMedia` shims.
- `cargo test -p jawn-ui --lib` (106 tests) covers the fixed-point `Affine2D`
  and transformed scene paint/damage/hit-test.
- `engine/crates/jawn-web/tests/window_animations.rs` parses the real
  `public/css/manager.css` (all window-effect keyframes and classes, Window
  Effects levels scaling, the reduced-motion 1ms rule, and the dock's
  `bottom`/`transform`/`opacity` transitions), plays a real
  `.wind.jawnos_effect_in` bounce with `animationend` and class re-add restart,
  and renders a real `#pseudonym_home[position=bottom]` halfway through its
  `bottom` transition.
- `a47_real_page` (6) and `a49_real_manager_js` (5) pass on the real Manager
  page with the new shim and render paths.
