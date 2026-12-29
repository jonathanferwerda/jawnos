//! CSS animations: `@keyframes` resolution, timing, sampling and the
//! per-page animation timeline for `jawn-web`.
//!
//! The Manager's window effects (`public/js/manager/windows/05_effects.js`
//! and `manager.css`) add a one-shot class whose `animation` rule plays a
//! `@keyframes` motion on `transform`/`opacity`, then remove the class on
//! `animationend`. This module samples the running animations for layout and
//! returns the `animationstart`/`animationiteration`/`animationend` events
//! the page must dispatch.

use crate::css::{Keyframe, StyleSheet};
use crate::dom::NodeId;
use jawn_web_text::html::{Document, Element, Node as HtmlNode};
use crate::style::{
    compute_style, parse_transform_list, resolve_custom_properties, AnimationDirection,
    AnimationFill, AnimationPlayState, AnimationSpec, ComputedStyle, Length, TimingFunction,
    TransformList, TransformOp, TransitionProperty, TransitionSpec, MAX_CSS_TRANSITIONS,
};

/// How long the host waits between animation samples while a CSS animation
/// is running (about 60 fps).
pub const ANIMATION_FRAME_MS: u64 = 16;

/// One resolved keyframe stop: the declarations the Manager's window effects
/// animate (`transform` and `opacity`), with custom properties substituted.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AnimationStop {
    /// Offset in basis points (0..=10000).
    pub offset: i32,
    pub transform: Option<TransformList>,
    pub opacity: Option<i32>,
}

/// Per-element animated style override from the running CSS animations and
/// transitions.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AnimationOverride {
    pub transform: Option<TransformList>,
    pub opacity: Option<i32>,
    pub top: Option<Length>,
    pub right: Option<Length>,
    pub bottom: Option<Length>,
    pub left: Option<Length>,
}

impl AnimationOverride {
    pub fn apply(&self, style: &mut ComputedStyle) {
        if let Some(transform) = self.transform {
            style.transform = transform;
        }
        if let Some(opacity) = self.opacity {
            style.opacity = opacity;
        }
        if let Some(top) = self.top {
            style.top = Some(top);
        }
        if let Some(right) = self.right {
            style.right = Some(right);
        }
        if let Some(bottom) = self.bottom {
            style.bottom = Some(bottom);
        }
        if let Some(left) = self.left {
            style.left = Some(left);
        }
    }
}

/// The sampled overrides for one frame, keyed by DOM node id.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AnimationOverrides {
    entries: Vec<(u64, AnimationOverride)>,
}

impl AnimationOverrides {
    pub fn get(&self, node: u64) -> Option<&AnimationOverride> {
        self.entries
            .iter()
            .find(|(id, _)| *id == node)
            .map(|(_, value)| value)
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    fn set(&mut self, node: u64, value: AnimationOverride) {
        if let Some(entry) = self.entries.iter_mut().find(|(id, _)| *id == node) {
            entry.1 = value;
        } else {
            self.entries.push((node, value));
        }
    }
}

#[derive(Clone, Debug)]
struct ActiveAnimation {
    node: u64,
    spec: AnimationSpec,
    stops: Vec<AnimationStop>,
    base_transform: TransformList,
    base_opacity: i32,
    started_ms: u64,
    fired_start: bool,
    fired_end: bool,
    last_iteration: i32,
    ended: bool,
}

impl ActiveAnimation {
    fn animates_transform(&self) -> bool {
        self.stops.iter().any(|stop| stop.transform.is_some())
    }

    fn animates_opacity(&self) -> bool {
        self.stops.iter().any(|stop| stop.opacity.is_some())
    }
}

/// A transitioned value: an inset length (possibly `auto`), a transform list
/// or opacity in hundredths.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TransitionValue {
    Length(Option<Length>),
    Transform(TransformList),
    Opacity(i32),
}

impl TransitionValue {
    fn apply_to(self, property: TransitionProperty, entry: &mut AnimationOverride) {
        match (self, property) {
            (TransitionValue::Length(value), TransitionProperty::Top) => {
                entry.top = Some(value.unwrap_or(Length::Px(0)));
            }
            (TransitionValue::Length(value), TransitionProperty::Right) => {
                entry.right = Some(value.unwrap_or(Length::Px(0)));
            }
            (TransitionValue::Length(value), TransitionProperty::Bottom) => {
                entry.bottom = Some(value.unwrap_or(Length::Px(0)));
            }
            (TransitionValue::Length(value), TransitionProperty::Left) => {
                entry.left = Some(value.unwrap_or(Length::Px(0)));
            }
            (TransitionValue::Transform(value), TransitionProperty::Transform) => {
                entry.transform = Some(value);
            }
            (TransitionValue::Opacity(value), TransitionProperty::Opacity) => {
                entry.opacity = Some(value);
            }
            _ => {}
        }
    }

    fn interpolate(self, target: TransitionValue, t: f64) -> TransitionValue {
        match (self, target) {
            (TransitionValue::Length(a), TransitionValue::Length(b)) => {
                TransitionValue::Length(interpolate_optional_length(a, b, t))
            }
            (TransitionValue::Transform(a), TransitionValue::Transform(b)) => {
                TransitionValue::Transform(interpolate_transform(a, b, t))
            }
            (TransitionValue::Opacity(a), TransitionValue::Opacity(b)) => {
                TransitionValue::Opacity(lerp(a, b, t))
            }
            _ => {
                if t < 0.5 {
                    self
                } else {
                    target
                }
            }
        }
    }
}

fn interpolate_optional_length(a: Option<Length>, b: Option<Length>, t: f64) -> Option<Length> {
    let left = a.unwrap_or(Length::Px(0));
    let right = b.unwrap_or(Length::Px(0));
    match (left, right) {
        (Length::Px(x), Length::Px(y)) => Some(Length::Px(lerp(x, y, t))),
        (Length::Percent(x), Length::Percent(y)) => Some(Length::Percent(lerp(x, y, t))),
        _ => {
            if t < 0.5 {
                a
            } else {
                b
            }
        }
    }
}

/// The transitioned baseline properties of one element, compared between
/// sync turns to notice a change that starts a transition.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct TransitionBase {
    top: Option<Length>,
    right: Option<Length>,
    bottom: Option<Length>,
    left: Option<Length>,
    transform: TransformList,
    opacity: i32,
}

impl TransitionBase {
    fn of(style: &ComputedStyle) -> TransitionBase {
        TransitionBase {
            top: style.top,
            right: style.right,
            bottom: style.bottom,
            left: style.left,
            transform: style.transform,
            opacity: style.opacity,
        }
    }

    fn value(&self, property: TransitionProperty) -> TransitionValue {
        match property {
            TransitionProperty::Top => TransitionValue::Length(self.top),
            TransitionProperty::Right => TransitionValue::Length(self.right),
            TransitionProperty::Bottom => TransitionValue::Length(self.bottom),
            TransitionProperty::Left => TransitionValue::Length(self.left),
            TransitionProperty::Transform => TransitionValue::Transform(self.transform),
            _ => TransitionValue::Opacity(self.opacity),
        }
    }
}

/// One element's transition specs and base values sampled during a sync turn.
#[derive(Clone, Debug)]
struct TransitionSample {
    node: u64,
    base: TransitionBase,
    specs: [TransitionSpec; MAX_CSS_TRANSITIONS],
    count: u8,
}

#[derive(Clone, Debug)]
struct ActiveTransition {
    node: u64,
    property: TransitionProperty,
    from: TransitionValue,
    to: TransitionValue,
    started_ms: u64,
    delay_ms: i32,
    duration_ms: i32,
    timing: TimingFunction,
}

const TRANSITION_PROPERTIES: [TransitionProperty; 6] = [
    TransitionProperty::Top,
    TransitionProperty::Right,
    TransitionProperty::Bottom,
    TransitionProperty::Left,
    TransitionProperty::Transform,
    TransitionProperty::Opacity,
];

/// The page's CSS animation timeline: which animations are active, their
/// start times, and the sampled overrides for the current frame.
#[derive(Clone, Debug, Default)]
pub struct CssAnimations {
    active: Vec<ActiveAnimation>,
    transitions: Vec<ActiveTransition>,
    previous: Vec<(u64, TransitionBase)>,
    overrides: AnimationOverrides,
    next_frame_ms: Option<u64>,
    /// Last `(dom style revision, stylesheet generation, width, height)` the
    /// document was walked for animations/transitions.
    discovery_key: Option<(u64, u64, i32, i32)>,
    /// Full-document animation discovery passes run (diagnostics/tests).
    discoveries: usize,
    generation: u64,
}

impl CssAnimations {
    pub fn new() -> CssAnimations {
        CssAnimations::default()
    }

    pub fn overrides(&self) -> &AnimationOverrides {
        &self.overrides
    }

    /// Bumped whenever the sampled overrides change (the scene cache keys on
    /// this so a running animation repaints every turn).
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// The next monotonic time the host must wake to advance a running
    /// animation, or `None` when every animation has settled.
    pub fn next_frame_ms(&self) -> Option<u64> {
        self.next_frame_ms
    }

    pub fn active_count(&self) -> usize {
        self.active.len()
    }

    /// Full-document animation discovery passes run so far (diagnostics/tests).
    pub fn discovery_count(&self) -> usize {
        self.discoveries
    }

    /// Discover active animations from the document and stylesheet, advance
    /// them to `now_ms`, update the sampled overrides and return the DOM
    /// events (`animationstart`, `animationiteration`, `animationend`) to
    /// dispatch in order.
    pub fn sync(
        &mut self,
        document: &Document,
        sheet: &StyleSheet,
        now_ms: u64,
    ) -> Vec<(NodeId, &'static str)> {
        self.sync_at(document, sheet, now_ms, None)
    }

    /// Like [`sync`], but skip the full-document style walk when `key`
    /// `(dom style revision, stylesheet generation, width, height)` matches the
    /// last discovery: text-only DOM updates leave every animation/transition
    /// input unchanged, so only the running ones need advancing.
    pub fn sync_at(
        &mut self,
        document: &Document,
        sheet: &StyleSheet,
        now_ms: u64,
        key: Option<(u64, u64, i32, i32)>,
    ) -> Vec<(NodeId, &'static str)> {
        if key.is_some() && self.discovery_key == key {
            return self.finish(None, now_ms);
        }
        let mut found: Vec<(u64, AnimationSpec, Vec<AnimationStop>, TransformList, i32)> =
            Vec::new();
        let mut samples: Vec<TransitionSample> = Vec::new();
        let root = ComputedStyle::initial();
        let mut ancestors: Vec<&Element> = Vec::new();
        collect_animations(
            &document.children,
            &mut ancestors,
            &root,
            sheet,
            &mut found,
            &mut samples,
        );
        self.discoveries += 1;
        self.discovery_key = key;

        let mut next_active: Vec<ActiveAnimation> = Vec::new();
        for (node, spec, stops, base_transform, base_opacity) in found {
            let mut keep = None;
            for existing in &self.active {
                if existing.node != node || existing.spec.name != spec.name {
                    continue;
                }
                if existing.spec == spec && existing.stops == stops {
                    keep = Some(existing.ended);
                }
                break;
            }
            if let Some(ended) = keep {
                let mut carried = self
                    .active
                    .iter()
                    .find(|a| a.node == node && a.spec.name == spec.name)
                    .unwrap()
                    .clone();
                carried.ended = ended;
                next_active.push(carried);
                continue;
            }
            next_active.push(ActiveAnimation {
                node,
                spec,
                stops,
                base_transform,
                base_opacity,
                started_ms: now_ms,
                fired_start: false,
                fired_end: false,
                last_iteration: 0,
                ended: false,
            });
        }
        self.active = next_active;
        self.finish(Some(&samples), now_ms)
    }

    fn finish(
        &mut self,
        samples: Option<&[TransitionSample]>,
        now_ms: u64,
    ) -> Vec<(NodeId, &'static str)> {
        let mut events: Vec<(NodeId, &'static str)> = Vec::new();
        let mut overrides = AnimationOverrides::default();
        let mut running = false;
        // Compare each transition-carrying element's base style with the last
        // sync and start, retarget or drop a transition for every changed
        // supported property. A cached sync (no style change) skips this and
        // keeps the existing transitions.
        if let Some(samples) = samples {
            let mut next_previous: Vec<(u64, TransitionBase)> = Vec::with_capacity(samples.len());
            for sample in samples {
                let previous = self
                    .previous
                    .iter()
                    .find(|(node, _)| *node == sample.node)
                    .map(|(_, base)| *base);
                next_previous.push((sample.node, sample.base));
                let Some(previous) = previous else {
                    continue;
                };
                for property in TRANSITION_PROPERTIES {
                    let old = previous.value(property);
                    let new = sample.base.value(property);
                    if old == new {
                        continue;
                    }
                    let mut from = old;
                    if let Some(index) = self
                        .transitions
                        .iter()
                        .position(|t| t.node == sample.node && t.property == property)
                    {
                        from = transition_value_at(&self.transitions[index], now_ms);
                        self.transitions.remove(index);
                    }
                    let specs = &sample.specs[..sample.count as usize];
                    if let Some(spec) = find_transition_spec(specs, property) {
                        if spec.duration_ms > 0 {
                            self.transitions.push(ActiveTransition {
                                node: sample.node,
                                property,
                                from,
                                to: new,
                                started_ms: now_ms,
                                delay_ms: spec.delay_ms,
                                duration_ms: spec.duration_ms,
                                timing: spec.timing,
                            });
                        }
                    }
                }
            }
            self.transitions
                .retain(|t| samples.iter().any(|sample| sample.node == t.node));
            self.previous = next_previous;
        }
        let active_transitions = std::mem::take(&mut self.transitions);
        let mut kept_transitions = Vec::with_capacity(active_transitions.len());
        for active in active_transitions {
            let (value, done) = sample_transition(&active, now_ms);
            if done {
                continue;
            }
            let mut entry = overrides.get(active.node).copied().unwrap_or_default();
            value.apply_to(active.property, &mut entry);
            overrides.set(active.node, entry);
            running = true;
            kept_transitions.push(active);
        }
        self.transitions = kept_transitions;
        for animation in &mut self.active {
            let spec = animation.spec;
            if spec.name.is_none() || spec.iterations_milli == 0 {
                animation.ended = true;
                continue;
            }
            let active_time =
                now_ms as i64 - animation.started_ms as i64 - spec.delay_ms as i64;
            if active_time < 0 {
                running = true;
                if matches!(spec.fill, AnimationFill::Backwards | AnimationFill::Both) {
                    sample_animation(animation, 0.0, &mut overrides);
                }
                continue;
            }
            if !animation.fired_start {
                animation.fired_start = true;
                events.push((animation.node as NodeId, "animationstart"));
            }
            if spec.play_state == AnimationPlayState::Paused {
                sample_animation(animation, animation_progress(animation, 0).1, &mut overrides);
                continue;
            }
            let (iteration_index, progress, after) = animation_progress(animation, active_time);
            if after {
                if !animation.fired_end {
                    animation.fired_end = true;
                    animation.ended = true;
                    events.push((animation.node as NodeId, "animationend"));
                }
                if matches!(spec.fill, AnimationFill::Forwards | AnimationFill::Both) {
                    sample_animation(animation, progress, &mut overrides);
                }
                continue;
            }
            running = true;
            if iteration_index > animation.last_iteration {
                animation.last_iteration = iteration_index;
                events.push((animation.node as NodeId, "animationiteration"));
            }
            sample_animation(animation, progress, &mut overrides);
        }
        if overrides != self.overrides {
            self.overrides = overrides;
            self.generation = self.generation.wrapping_add(1);
        }
        self.next_frame_ms = if running {
            Some(now_ms.saturating_add(ANIMATION_FRAME_MS))
        } else {
            None
        };
        events
    }
}

/// Resolve authored keyframes against an element's custom properties into the
/// transform/opacity stops this engine animates.
pub fn resolve_stops(authored: &[Keyframe], base: &ComputedStyle) -> Vec<AnimationStop> {
    let mut stops: Vec<AnimationStop> = authored
        .iter()
        .map(|frame| {
            let mut transform = None;
            let mut opacity = None;
            for declaration in &frame.declarations {
                let value = resolve_custom_properties(&declaration.value, &base.custom);
                match declaration.property.as_str() {
                    "transform" => transform = Some(parse_transform_list(value.trim())),
                    "opacity" => opacity = parse_opacity_hundredths(value.trim()),
                    _ => {}
                }
            }
            AnimationStop {
                offset: frame.offset.clamp(0, 10000),
                transform,
                opacity,
            }
        })
        .collect();
    stops.sort_by_key(|stop| stop.offset);
    stops
}

fn parse_opacity_hundredths(value: &str) -> Option<i32> {
    let trimmed = value.trim();
    if let Some(percent) = trimmed.strip_suffix('%') {
        return percent
            .trim()
            .parse::<f64>()
            .ok()
            .map(|value| value.clamp(0.0, 100.0).round() as i32);
    }
    trimmed
        .parse::<f64>()
        .ok()
        .map(|value| (value.clamp(0.0, 1.0) * 100.0).round() as i32)
}

/// Sample a set of resolved stops at iteration progress `progress` (0..1);
/// the animation's timing function eases each keyframe interval.
pub fn sample_stops(
    stops: &[AnimationStop],
    base_transform: TransformList,
    base_opacity: i32,
    timing: TimingFunction,
    progress: f64,
) -> (TransformList, i32) {
    if stops.is_empty() {
        return (base_transform, base_opacity);
    }
    let mut resolved: Vec<(f64, TransformList, i32)> = Vec::with_capacity(stops.len() + 2);
    if stops[0].offset > 0 {
        resolved.push((0.0, base_transform, base_opacity));
    }
    for stop in stops {
        resolved.push((
            stop.offset as f64,
            stop.transform.unwrap_or(base_transform),
            stop.opacity.unwrap_or(base_opacity),
        ));
    }
    if stops[stops.len() - 1].offset < 10000 {
        resolved.push((10000.0, base_transform, base_opacity));
    }
    let position = progress.clamp(0.0, 1.0) * 10000.0;
    if position <= resolved[0].0 {
        return (resolved[0].1, resolved[0].2);
    }
    let last = resolved[resolved.len() - 1];
    if position >= last.0 {
        return (last.1, last.2);
    }
    for pair in resolved.windows(2) {
        let (a_offset, a_transform, a_opacity) = pair[0];
        let (b_offset, b_transform, b_opacity) = pair[1];
        if position >= a_offset && position <= b_offset {
            let span = b_offset - a_offset;
            let local = if span <= 0.0 {
                1.0
            } else {
                (position - a_offset) / span
            };
            let eased = apply_timing(timing, local);
            return (
                interpolate_transform(a_transform, b_transform, eased),
                (a_opacity as f64 + (b_opacity - a_opacity) as f64 * eased).round() as i32,
            );
        }
    }
    (last.1, last.2)
}

/// Ease `t` (0..1) with a CSS timing function.
pub fn apply_timing(timing: TimingFunction, t: f64) -> f64 {
    let t = t.clamp(0.0, 1.0);
    match timing {
        TimingFunction::Linear => t,
        TimingFunction::Ease => cubic_bezier(0.25, 0.1, 0.25, 1.0, t),
        TimingFunction::EaseIn => cubic_bezier(0.42, 0.0, 1.0, 1.0, t),
        TimingFunction::EaseOut => cubic_bezier(0.0, 0.0, 0.58, 1.0, t),
        TimingFunction::EaseInOut => cubic_bezier(0.42, 0.0, 0.58, 1.0, t),
        TimingFunction::CubicBezier(x1, y1, x2, y2) => cubic_bezier(
            x1 as f64 / 1000.0,
            y1 as f64 / 1000.0,
            x2 as f64 / 1000.0,
            y2 as f64 / 1000.0,
            t,
        ),
        TimingFunction::Steps(steps, end) => {
            let count = steps.max(1) as f64;
            let step = (t * count).floor();
            let value = if end { step } else { step + 1.0 };
            (value / count).clamp(0.0, 1.0)
        }
    }
}

fn cubic_bezier(x1: f64, y1: f64, x2: f64, y2: f64, x: f64) -> f64 {
    if x <= 0.0 {
        return 0.0;
    }
    if x >= 1.0 {
        return 1.0;
    }
    let sample = |a: f64, b: f64, u: f64| -> f64 {
        let inv = 1.0 - u;
        3.0 * inv * inv * u * a + 3.0 * inv * u * u * b + u * u * u
    };
    let mut low = 0.0;
    let mut high = 1.0;
    let mut u = x;
    for _ in 0..40 {
        let guess = sample(x1, x2, u);
        if (guess - x).abs() < 1e-6 {
            break;
        }
        if guess < x {
            low = u;
        } else {
            high = u;
        }
        u = (low + high) * 0.5;
    }
    sample(y1, y2, u)
}

/// Interpolate two transform lists function by function. A shorter list (or
/// `none`) is padded with identities matching the other list's functions; if
/// the functions do not line up the change is discrete (start, then end).
pub fn interpolate_transform(a: TransformList, b: TransformList, t: f64) -> TransformList {
    let aops = a.ops();
    let bops = b.ops();
    let len = aops.len().max(bops.len());
    if len == 0 {
        return TransformList::IDENTITY;
    }
    let mut ops = Vec::with_capacity(len);
    for index in 0..len {
        let left = match aops.get(index) {
            Some(op) => *op,
            None => match bops.get(index) {
                Some(op) => identity_like(*op),
                None => continue,
            },
        };
        let right = match bops.get(index) {
            Some(op) => *op,
            None => identity_like(left),
        };
        match (left, right) {
            (TransformOp::Translate { x: ax, y: ay }, TransformOp::Translate { x: bx, y: by }) => {
                ops.push(TransformOp::Translate {
                    x: lerp(ax, bx, t),
                    y: lerp(ay, by, t),
                });
            }
            (TransformOp::Scale { x: ax, y: ay }, TransformOp::Scale { x: bx, y: by }) => {
                ops.push(TransformOp::Scale {
                    x: lerp(ax, bx, t),
                    y: lerp(ay, by, t),
                });
            }
            (TransformOp::Rotate(a), TransformOp::Rotate(b)) => {
                ops.push(TransformOp::Rotate(lerp(a, b, t)));
            }
            _ => {
                return if t < 0.5 { a } else { b };
            }
        }
    }
    TransformList::from_ops(&ops)
}

fn identity_like(op: TransformOp) -> TransformOp {
    match op {
        TransformOp::Translate { .. } => TransformOp::Translate { x: 0, y: 0 },
        TransformOp::Scale { .. } => TransformOp::Scale { x: 1000, y: 1000 },
        TransformOp::Rotate(_) => TransformOp::Rotate(0),
    }
}

fn lerp(a: i32, b: i32, t: f64) -> i32 {
    (a as f64 + (b - a) as f64 * t).round() as i32
}

/// Iteration progress after direction, and whether the animation has passed
/// its final iteration (fill phase).
fn animation_progress(animation: &ActiveAnimation, active_time: i64) -> (i32, f64, bool) {
    let spec = animation.spec;
    let duration = spec.duration_ms.max(0);
    let iterations = spec.iterations_milli;
    if duration == 0 {
        return (0, end_progress(spec.direction, iterations), true);
    }
    if iterations >= 0 {
        let total_ms = ((duration as i64 * iterations as i64 + 500) / 1000).max(0);
        if active_time >= total_ms {
            return (
                0,
                end_progress(spec.direction, iterations),
                true,
            );
        }
    }
    let it_time = active_time.max(0) as f64 / duration as f64;
    let mut index = it_time.floor() as i32;
    let frac = it_time - it_time.floor();
    if frac.abs() < 1e-9 && index > 0 {
        index -= 1;
        return (index, direction_at(spec.direction, index, 1.0), false);
    }
    (
        index,
        direction_at(spec.direction, index, frac),
        false,
    )
}

fn end_progress(direction: AnimationDirection, iterations_milli: i32) -> f64 {
    if iterations_milli < 0 {
        return 1.0;
    }
    let total = iterations_milli as f64 / 1000.0;
    let mut index = total.floor() as i32;
    let mut frac = total - index as f64;
    if frac.abs() < 1e-9 && index > 0 {
        index -= 1;
        frac = 1.0;
    }
    direction_at(direction, index, frac.clamp(0.0, 1.0))
}

fn direction_at(direction: AnimationDirection, iteration: i32, frac: f64) -> f64 {
    match direction {
        AnimationDirection::Normal => frac,
        AnimationDirection::Reverse => 1.0 - frac,
        AnimationDirection::Alternate => {
            if iteration % 2 == 0 {
                frac
            } else {
                1.0 - frac
            }
        }
        AnimationDirection::AlternateReverse => {
            if iteration % 2 == 0 {
                1.0 - frac
            } else {
                frac
            }
        }
    }
}

fn find_transition_spec(
    specs: &[TransitionSpec],
    property: TransitionProperty,
) -> Option<TransitionSpec> {
    specs
        .iter()
        .find(|spec| spec.property == property || spec.property == TransitionProperty::All)
        .copied()
}

fn transition_value_at(active: &ActiveTransition, now_ms: u64) -> TransitionValue {
    let elapsed = now_ms as i64 - active.started_ms as i64 - active.delay_ms as i64;
    if elapsed < 0 {
        return active.from;
    }
    if active.duration_ms <= 0 || elapsed >= active.duration_ms as i64 {
        return active.to;
    }
    let t = elapsed as f64 / active.duration_ms as f64;
    active
        .from
        .interpolate(active.to, apply_timing(active.timing, t))
}

fn sample_transition(active: &ActiveTransition, now_ms: u64) -> (TransitionValue, bool) {
    let elapsed = now_ms as i64 - active.started_ms as i64 - active.delay_ms as i64;
    if elapsed < 0 {
        return (active.from, false);
    }
    if active.duration_ms <= 0 || elapsed >= active.duration_ms as i64 {
        return (active.to, true);
    }
    let t = elapsed as f64 / active.duration_ms as f64;
    (
        active
            .from
            .interpolate(active.to, apply_timing(active.timing, t)),
        false,
    )
}

fn sample_animation(
    animation: &ActiveAnimation,
    progress: f64,
    overrides: &mut AnimationOverrides,
) {
    let (transform, opacity) = sample_stops(
        &animation.stops,
        animation.base_transform,
        animation.base_opacity,
        animation.spec.timing,
        progress,
    );
    let mut entry = overrides.get(animation.node).copied().unwrap_or_default();
    if animation.animates_transform() {
        entry.transform = Some(transform);
    }
    if animation.animates_opacity() {
        entry.opacity = Some(opacity);
    }
    overrides.set(animation.node, entry);
}

fn collect_animations<'a>(
    nodes: &'a [HtmlNode],
    ancestors: &mut Vec<&'a Element>,
    parent: &ComputedStyle,
    sheet: &StyleSheet,
    out: &mut Vec<(u64, AnimationSpec, Vec<AnimationStop>, TransformList, i32)>,
    transitions: &mut Vec<TransitionSample>,
) {
    for node in nodes {
        let HtmlNode::Element(element) = node else {
            continue;
        };
        let style = compute_style(element, ancestors, parent, sheet);
        if style.transition_count > 0 {
            transitions.push(TransitionSample {
                node: element.dom_node,
                base: TransitionBase::of(&style),
                specs: style.transitions,
                count: style.transition_count,
            });
        }
        if style.animation_count > 0 {
            for index in 0..style.animation_count as usize {
                let spec = style.animations[index];
                if spec.name.is_none() {
                    continue;
                }
                let Some(authored) = sheet
                    .keyframes
                    .iter()
                    .rev()
                    .find(|rule| rule.name == spec.name.as_str())
                else {
                    continue;
                };
                let stops = resolve_stops(&authored.frames, &style);
                if stops.is_empty() {
                    continue;
                }
                out.push((
                    element.dom_node,
                    spec,
                    stops,
                    style.transform,
                    style.opacity,
                ));
            }
        }
        ancestors.push(element);
        collect_animations(&element.children, ancestors, &style, sheet, out, transitions);
        ancestors.pop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::css::StyleSheet;
    use jawn_web_text::html::{Element, Node as HtmlNode};

    fn document_with_style(css: &str, element: Element) -> (Document, StyleSheet) {
        let sheet = StyleSheet::parse(css);
        let document = Document {
            children: vec![HtmlNode::Element(element)],
        };
        (document, sheet)
    }

    fn wind_element(classes: &str) -> Element {
        let mut element = Element::new("div");
        element.attrs = vec![("class".to_string(), classes.to_string())];
        element.dom_node = 7;
        element
    }

    #[test]
    fn easing_matches_chromium_curves() {
        assert_eq!(apply_timing(TimingFunction::Linear, 0.25), 0.25);
        assert!((apply_timing(TimingFunction::Ease, 0.0)).abs() < 1e-9);
        assert!((apply_timing(TimingFunction::Ease, 1.0) - 1.0).abs() < 1e-9);
        // ease-in starts slower than linear, ease-out faster.
        assert!(apply_timing(TimingFunction::EaseIn, 0.5) < 0.5);
        assert!(apply_timing(TimingFunction::EaseOut, 0.5) > 0.5);
        assert!((apply_timing(TimingFunction::EaseIn, 0.5) - 0.31535).abs() < 0.002);
        assert!((apply_timing(TimingFunction::EaseOut, 0.5) - 0.68465).abs() < 0.002);
        let cubic = TimingFunction::CubicBezier(200, 900, 250, 1200);
        assert!(apply_timing(cubic, 0.5) > 0.5, "overshoot curve passes half early");
        assert_eq!(apply_timing(TimingFunction::Steps(4, true), 0.5), 0.5);
        assert_eq!(apply_timing(TimingFunction::Steps(4, false), 0.0), 0.25);
    }

    #[test]
    fn interpolates_transform_lists_and_identity_padding() {
        let a = parse_transform_list("translate(10px, 0px) scale(0.5, 0.5)");
        let b = parse_transform_list("translate(0px, 0px) scale(1, 1)");
        let mid = interpolate_transform(a, b, 0.5);
        assert_eq!(
            mid.ops(),
            &[
                TransformOp::Translate { x: 5000, y: 0 },
                TransformOp::Scale { x: 750, y: 750 }
            ]
        );
        let identity = interpolate_transform(TransformList::IDENTITY, a, 0.5);
        assert_eq!(
            identity.ops(),
            &[
                TransformOp::Translate { x: 5000, y: 0 },
                TransformOp::Scale { x: 750, y: 750 }
            ],
            "none matching the other list's functions"
        );
        let rotated = interpolate_transform(
            parse_transform_list("rotate(0deg)"),
            parse_transform_list("rotate(10deg)"),
            0.25,
        );
        assert_eq!(rotated.ops(), &[TransformOp::Rotate(2500)]);
    }

    #[test]
    #[test]
    fn css_transition_animates_changed_bottom_transform_and_opacity() {
        let css = "#dock { position: fixed; bottom: 0px; transition: bottom 100ms linear; } \
                   #dock.tucked { bottom: -40px; } \
                   .face { transform: translateY(0px); opacity: 1; \
                           transition: transform 100ms linear, opacity 100ms linear; } \
                   .face.hidden { transform: translateY(20px); opacity: 0; }";
        let mut dock = Element::new("div");
        dock.attrs = vec![
            ("id".to_string(), "dock".to_string()),
            ("class".to_string(), "dock".to_string()),
        ];
        dock.dom_node = 7;
        let mut face = Element::new("div");
        face.attrs = vec![("class".to_string(), "face".to_string())];
        face.dom_node = 9;
        let mut wrapper = Element::new("div");
        wrapper.dom_node = 5;
        wrapper.children = vec![HtmlNode::Element(dock), HtmlNode::Element(face)];
        let sheet = StyleSheet::parse(css);
        let mut document = Document {
            children: vec![HtmlNode::Element(wrapper)],
        };
        let mut animations = CssAnimations::new();
        let _ = animations.sync(&document, &sheet, 1000);
        assert!(
            animations.overrides().get(7).is_none(),
            "the first style pass sets the baseline without animating"
        );
        let HtmlNode::Element(wrapper) = &mut document.children[0] else {
            panic!("wrapper element");
        };
        let HtmlNode::Element(dock) = &mut wrapper.children[0] else {
            panic!("dock element");
        };
        dock.attrs[1].1 = "dock tucked".to_string();
        let HtmlNode::Element(face) = &mut wrapper.children[1] else {
            panic!("face element");
        };
        face.attrs[0].1 = "face hidden".to_string();

        let _ = animations.sync(&document, &sheet, 1000);
        assert_eq!(
            animations.overrides().get(7).and_then(|entry| entry.bottom),
            Some(Length::Px(0)),
            "the transition starts from the old bottom"
        );
        let _ = animations.sync(&document, &sheet, 1050);
        assert_eq!(
            animations.overrides().get(7).and_then(|entry| entry.bottom),
            Some(Length::Px(-20)),
            "halfway through the bottom transition"
        );
        let face_mid = animations.overrides().get(9).copied().expect("face transition");
        assert_eq!(face_mid.opacity, Some(50));
        assert_eq!(
            face_mid.transform.map(|list| list.ops().to_vec()),
            Some(vec![TransformOp::Translate { x: 0, y: 10000 }])
        );
        assert_eq!(animations.next_frame_ms(), Some(1066));

        let _ = animations.sync(&document, &sheet, 1200);
        assert!(
            animations.overrides().get(7).is_none(),
            "the finished transition hands back to the base style"
        );
        assert_eq!(animations.next_frame_ms(), None);
    }

    #[test]
    fn sync_samples_window_bounce_and_fires_start_end() {
        let css = "@keyframes jawnos_window_bounce_in { \
            0% { transform: scale(0.9, 0.92); } \
            58% { transform: scale(1.028, 1.02); } \
            100% { transform: scale(1, 1); } } \
            .wind.jawnos_effect_in { animation: jawnos_window_bounce_in 320ms cubic-bezier(.2,.9,.25,1.2); }";
        let (document, sheet) = document_with_style(css, wind_element("wind jawnos_effect_in"));
        let mut animations = CssAnimations::new();
        let events = animations.sync(&document, &sheet, 1000);
        assert_eq!(events, vec![(7, "animationstart")]);
        let start = animations.overrides().get(7).unwrap().transform.unwrap();
        assert_eq!(start.ops(), &[TransformOp::Scale { x: 900, y: 920 }]);
        assert_eq!(animations.next_frame_ms(), Some(1016));
        assert_eq!(animations.active_count(), 1);

        let mut animations_window = CssAnimations::new();
        animations_window.sync(&document, &sheet, 1000);
        let events = animations_window.sync(&document, &sheet, 1320);
        assert_eq!(events, vec![(7, "animationend")]);
        assert_eq!(
            animations_window.overrides().get(7),
            None,
            "fill none drops the override after the end"
        );
        assert_eq!(animations_window.next_frame_ms(), None);
        assert_eq!(
            animations_window.sync(&document, &sheet, 1400),
            Vec::new(),
            "animationend fires once"
        );
    }

    #[test]
    fn window_crumble_fades_opacity_and_transform() {
        let css = "@keyframes jawnos_window_close_crumble { \
            0% { opacity: 1; transform: scale(1, 1); } \
            38% { opacity: .85; transform: scale(.98, .97); } \
            100% { opacity: 0; transform: scale(.92, .88) translateY(8px); } } \
            .wind.jawnos_effect_close_crumble { animation: jawnos_window_close_crumble 170ms cubic-bezier(.3,.1,.7,1) forwards; }";
        let (document, sheet) = document_with_style(css, wind_element("wind jawnos_effect_close_crumble"));
        let mut animations = CssAnimations::new();
        animations.sync(&document, &sheet, 0);
        animations.sync(&document, &sheet, 170);
        let end = animations.overrides().get(7).copied().unwrap();
        assert_eq!(end.opacity, Some(0));
        let transform = end.transform.unwrap();
        assert_eq!(
            transform.ops()[0],
            TransformOp::Scale { x: 920, y: 880 }
        );
        assert_eq!(
            transform.ops()[1],
            TransformOp::Translate { x: 0, y: 8000 }
        );
    }

    #[test]
    fn css_longhand_override_and_custom_property_duration_apply() {
        let css = "body { --je-time: 0.5; } \
            @keyframes jawnos_window_shard { 0% { opacity: .5; } 100% { opacity: 0; } } \
            @keyframes jawnos_window_shard_burst { 0% { opacity: .6; } 100% { opacity: 0; } } \
            .jawnos_close_shard { animation: jawnos_window_shard calc(160ms * var(--je-time)) ease-in forwards; } \
            .jawnos_close_shard_burst { animation-name: jawnos_window_shard_burst; animation-duration: calc(150ms * var(--je-time)); }";
        let mut html = Element::new("html");
        let mut body = Element::new("body");
        let mut shard = Element::new("div");
        shard.attrs = vec![("class".to_string(), "jawnos_close_shard jawnos_close_shard_burst".to_string())];
        shard.dom_node = 9;
        body.children.push(HtmlNode::Element(shard));
        html.children.push(HtmlNode::Element(body));
        let sheet = StyleSheet::parse(css);
        let document = Document { children: vec![HtmlNode::Element(html)] };
        let mut animations = CssAnimations::new();
        animations.sync(&document, &sheet, 0);
        assert_eq!(animations.active_count(), 1);
        let active = &animations.active[0];
        assert_eq!(active.spec.name.as_str(), "jawnos_window_shard_burst");
        assert_eq!(active.spec.duration_ms, 75, "150ms * 0.5 from the custom property");
        assert_eq!(active.spec.fill, AnimationFill::Forwards);
        assert_eq!(animations.active_count(), 1);
        // forward fill keeps the final opacity after the end.
        animations.sync(&document, &sheet, 75);
        assert_eq!(animations.overrides().get(9).copied().unwrap().opacity, Some(0));
    }
}
