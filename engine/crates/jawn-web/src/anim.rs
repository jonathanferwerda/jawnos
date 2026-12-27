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
use crate::html::{Document, Element, Node as HtmlNode};
use crate::style::{
    compute_style, parse_transform_list, resolve_custom_properties, AnimationDirection,
    AnimationFill, AnimationPlayState, AnimationSpec, ComputedStyle, TimingFunction,
    TransformList, TransformOp,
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

/// Per-element animated style override from the running CSS animations.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AnimationOverride {
    pub transform: Option<TransformList>,
    pub opacity: Option<i32>,
}

impl AnimationOverride {
    pub fn apply(&self, style: &mut ComputedStyle) {
        if let Some(transform) = self.transform {
            style.transform = transform;
        }
        if let Some(opacity) = self.opacity {
            style.opacity = opacity;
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

/// The page's CSS animation timeline: which animations are active, their
/// start times, and the sampled overrides for the current frame.
#[derive(Clone, Debug, Default)]
pub struct CssAnimations {
    active: Vec<ActiveAnimation>,
    overrides: AnimationOverrides,
    next_frame_ms: Option<u64>,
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
        let mut found: Vec<(u64, AnimationSpec, Vec<AnimationStop>, TransformList, i32)> =
            Vec::new();
        let root = ComputedStyle::initial();
        let mut ancestors: Vec<&Element> = Vec::new();
        collect_animations(
            &document.children,
            &mut ancestors,
            &root,
            sheet,
            &mut found,
        );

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

        let mut events: Vec<(NodeId, &'static str)> = Vec::new();
        let mut overrides = AnimationOverrides::default();
        let mut running = false;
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
) {
    for node in nodes {
        let HtmlNode::Element(element) = node else {
            continue;
        };
        let style = compute_style(element, ancestors, parent, sheet);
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
        collect_animations(&element.children, ancestors, &style, sheet, out);
        ancestors.pop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::css::StyleSheet;
    use crate::html::{Element, Node as HtmlNode};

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
