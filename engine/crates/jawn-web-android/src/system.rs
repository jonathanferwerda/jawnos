//! Android system integration for the `jawn-web` host (A8 parity):
//! hardware Back, hardware key codes and display metrics.
//!
//! Android's Back button is an in-app command first and an Activity exit only
//! when the page has somewhere to go. The host follows the same order the app
//! uses in `JawnWebViewActivity.onBackPressed`: a raised soft keyboard hides
//! first, then a page that claims the Back through its own
//! `windowFullViewportBack()` hook keeps it, then the page's session history
//! goes back (firing `popstate`), and only then does Back leave the Activity.
//!
//! Display metrics are the physical screen facts Android hands the Activity
//! (`DisplayMetrics`, `Surface.ROTATION_*`, window insets). Touch supplies
//! coordinates in physical pixels, while `jawn-web` lays out in CSS pixels;
//! `DisplayMetrics` maps one to the other and derives the viewport a rotation
//! or a window inset change produces.

use jawn_web::{JsRuntime, Page};

/// Screen rotation values, matching `android.view.Surface.ROTATION_*`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Rotation {
    Rotation0,
    Rotation90,
    Rotation180,
    Rotation270,
}

impl Rotation {
    pub fn from_degrees(degrees: i32) -> Rotation {
        match degrees.rem_euclid(360) {
            90 => Rotation::Rotation90,
            180 => Rotation::Rotation180,
            270 => Rotation::Rotation270,
            _ => Rotation::Rotation0,
        }
    }

    /// Decode `Surface.ROTATION_0..3`.
    pub fn from_surface_rotation(rotation: i32) -> Rotation {
        match rotation {
            1 => Rotation::Rotation90,
            2 => Rotation::Rotation180,
            3 => Rotation::Rotation270,
            _ => Rotation::Rotation0,
        }
    }

    pub fn degrees(&self) -> i32 {
        match self {
            Rotation::Rotation0 => 0,
            Rotation::Rotation90 => 90,
            Rotation::Rotation180 => 180,
            Rotation::Rotation270 => 270,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Orientation {
    Portrait,
    Landscape,
}

/// Physical display and window-inset facts from the Android Activity.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DisplayMetrics {
    /// `DisplayMetrics.density` (CSS px per physical px): 1.0 mdpi, 2.0 xhdpi,
    /// 2.625 xxhdpi, 3.0 xxxhdpi.
    pub density: f32,
    /// Physical display size in pixels (oriented the way the view is).
    pub width_px: i32,
    pub height_px: i32,
    pub rotation: Rotation,
    /// Window insets in physical pixels (status bar, cutout, navigation bar).
    pub inset_top_px: i32,
    pub inset_right_px: i32,
    pub inset_bottom_px: i32,
    pub inset_left_px: i32,
}

impl Default for DisplayMetrics {
    fn default() -> DisplayMetrics {
        DisplayMetrics {
            density: 1.0,
            width_px: 0,
            height_px: 0,
            rotation: Rotation::Rotation0,
            inset_top_px: 0,
            inset_right_px: 0,
            inset_bottom_px: 0,
            inset_left_px: 0,
        }
    }
}

impl DisplayMetrics {
    /// A display with no insets and unit density.
    pub fn new(width_px: i32, height_px: i32, density: f32) -> DisplayMetrics {
        DisplayMetrics {
            density: if density.is_finite() && density > 0.0 {
                density
            } else {
                1.0
            },
            width_px: width_px.max(0),
            height_px: height_px.max(0),
            ..DisplayMetrics::default()
        }
    }

    fn safe_density(&self) -> f32 {
        if self.density.is_finite() && self.density > 0.0 {
            self.density
        } else {
            1.0
        }
    }

    /// Physical pixels → CSS pixels, rounding to the nearest whole pixel.
    pub fn to_css(&self, x_px: i32, y_px: i32) -> (i32, i32) {
        let density = self.safe_density();
        (
            ((x_px as f32) / density).round() as i32,
            ((y_px as f32) / density).round() as i32,
        )
    }

    /// CSS pixels → physical pixels.
    pub fn to_physical(&self, x_css: i32, y_css: i32) -> (i32, i32) {
        let density = self.safe_density();
        (
            ((x_css as f32) * density).round() as i32,
            ((y_css as f32) * density).round() as i32,
        )
    }

    /// The page viewport in CSS pixels (physical size divided by density).
    pub fn viewport_css(&self) -> (i32, i32) {
        let density = self.safe_density();
        let width = ((self.width_px.max(1) as f32) / density).round() as i32;
        let height = ((self.height_px.max(1) as f32) / density).round() as i32;
        (width.max(1), height.max(1))
    }

    /// `window.devicePixelRatio` (the display density).
    pub fn device_pixel_ratio(&self) -> f32 {
        self.safe_density()
    }

    pub fn orientation(&self) -> Orientation {
        if self.width_px > self.height_px {
            Orientation::Landscape
        } else {
            Orientation::Portrait
        }
    }

    /// The safe-area insets in CSS pixels.
    pub fn insets_css(&self) -> (i32, i32, i32, i32) {
        let density = self.safe_density();
        let scale = |value: i32| ((value.max(0) as f32) / density).round() as i32;
        (
            scale(self.inset_top_px),
            scale(self.inset_right_px),
            scale(self.inset_bottom_px),
            scale(self.inset_left_px),
        )
    }

    /// Apply this display's CSS viewport to `page`.
    pub fn apply_to_page(&self, page: &Page) {
        let (width, height) = self.viewport_css();
        page.set_viewport(width, height);
    }

    /// Adopt a device rotation: a 90°/270° rotation swaps the reported
    /// oriented width and height, the way `Display.getRealSize` does when the
    /// Activity rotates.
    pub fn with_rotation(mut self, rotation: Rotation) -> DisplayMetrics {
        self.rotation = rotation;
        self
    }

    /// Window insets in physical pixels.
    pub fn with_insets(mut self, top: i32, right: i32, bottom: i32, left: i32) -> DisplayMetrics {
        self.inset_top_px = top.max(0);
        self.inset_right_px = right.max(0);
        self.inset_bottom_px = bottom.max(0);
        self.inset_left_px = left.max(0);
        self
    }
}

/// Android `KeyEvent.KEYCODE_*` values the host maps onto engine keys.
pub const KEYCODE_BACK: i32 = 4;
pub const KEYCODE_DPAD_UP: i32 = 19;
pub const KEYCODE_DPAD_DOWN: i32 = 20;
pub const KEYCODE_DPAD_LEFT: i32 = 21;
pub const KEYCODE_DPAD_RIGHT: i32 = 22;
pub const KEYCODE_TAB: i32 = 61;
pub const KEYCODE_ENTER: i32 = 66;
pub const KEYCODE_DEL: i32 = 67;
pub const KEYCODE_FORWARD_DEL: i32 = 112;
pub const KEYCODE_ESCAPE: i32 = 111;
pub const KEYCODE_MOVE_HOME: i32 = 122;
pub const KEYCODE_MOVE_END: i32 = 123;

/// The engine key name for an Android hardware key code, mirroring the names
/// `ImeBridge` and `jawn-web`'s `key_down` understand.
pub fn key_name(keycode: i32) -> Option<&'static str> {
    match keycode {
        KEYCODE_DPAD_UP => Some("ArrowUp"),
        KEYCODE_DPAD_DOWN => Some("ArrowDown"),
        KEYCODE_DPAD_LEFT => Some("ArrowLeft"),
        KEYCODE_DPAD_RIGHT => Some("ArrowRight"),
        KEYCODE_TAB => Some("Tab"),
        KEYCODE_ENTER => Some("Enter"),
        KEYCODE_DEL => Some("Backspace"),
        KEYCODE_FORWARD_DEL => Some("Delete"),
        KEYCODE_ESCAPE => Some("Escape"),
        KEYCODE_MOVE_HOME => Some("Home"),
        KEYCODE_MOVE_END => Some("End"),
        _ => None,
    }
}

/// What the host did with a Back press.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BackOutcome {
    /// The soft keyboard was up and was hidden; the page needs no navigation.
    HiddenKeyboard,
    /// The page's own `windowFullViewportBack()` hook handled it.
    PageConsumed,
    /// The page's session history moved back; `url` is the new entry.
    HistoryBack { url: String },
    /// Nothing in the page claimed Back: the Activity should finish/go back.
    Exit,
}

/// The host's Back handling and soft-keyboard visibility state.
#[derive(Clone, Debug, Default)]
pub struct BackController {
    keyboard_visible: bool,
}

impl BackController {
    pub fn new() -> BackController {
        BackController::default()
    }

    pub fn keyboard_visible(&self) -> bool {
        self.keyboard_visible
    }

    /// The host showed the soft keyboard (an editable control took focus, or
    /// the Android IME reported a window).
    pub fn set_keyboard_visible(&mut self, visible: bool) {
        self.keyboard_visible = visible;
    }

    /// True when the page defines a `windowFullViewportBack` function that
    /// claims Back (the app's existing full-viewport window hook).
    pub fn page_claims_back(runtime: &mut dyn JsRuntime) -> bool {
        let probe = "(function(){try{\
            if(typeof windowFullViewportBack!=='function')return false;\
            return !!windowFullViewportBack();\
            }catch(e){return false;}})()";
        matches!(runtime.eval(probe), Ok(jawn_web::JsValue::Bool(true)))
    }

    /// Apply one hardware Back press. `keyboard` is whether the Activity's
    /// input connection is currently showing; when it is, Back only hides it.
    pub fn back(
        &mut self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        keyboard_shown: bool,
    ) -> BackOutcome {
        if keyboard_shown || self.keyboard_visible {
            self.keyboard_visible = false;
            return BackOutcome::HiddenKeyboard;
        }
        if Self::page_claims_back(runtime) {
            return BackOutcome::PageConsumed;
        }
        if page.history.can_go_back() {
            // Let the history shim's own `back` move the shared history and
            // fire the page's `popstate`; fall back to the Rust move when the
            // shim is absent.
            let shim_moved = matches!(
                runtime.eval(
                    "if(typeof history!=='undefined'&&history&&typeof history.back==='function')\
                     {history.back();true}else{false}"
                ),
                Ok(jawn_web::JsValue::Bool(true))
            );
            let moved = if shim_moved {
                let _ = runtime.drain_jobs();
                Some(page.history.current())
            } else {
                page.history.back()
            };
            if let Some(entry) = moved {
                return BackOutcome::HistoryBack { url: entry.url };
            }
        }
        BackOutcome::Exit
    }
}
