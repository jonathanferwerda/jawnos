//! J compositor core (`docs/j-kernel.md` Slice 5).
//!
//! The user-space compositor's window, focus and damage model, kept free of
//! hardware and syscalls so it is host-testable: a bounded window table, a
//! desktop colour, a software cursor and a [`DamageRegion`]. The compositor
//! paints only the damaged rectangles of its back buffer; the kernel display
//! mechanism (`j_core::display`) flips those rectangles to the scanout and
//! composites the hardware-owned cursor. No_std and allocation-free: every
//! buffer is the caller's.
#![cfg_attr(not(test), no_std)]

pub mod port;

use j_display::{DamageRegion, DisplayError, PixelFormat, Rect, Surface, MAX_DAMAGE_RECTS};
use j_input::InputEvent;

/// Windows the compositor can hold.
pub const MAX_WINDOWS: usize = 32;
/// Bytes kept of a window title.
pub const TITLE_SIZE: usize = 32;
/// Title-bar height in pixels (after the top border).
pub const TITLE_HEIGHT: u32 = 16;
/// Window border thickness in pixels.
pub const BORDER_WIDTH: u32 = 1;
/// Tab scancode (PC set 1) cycles the focused window.
pub const SC_TAB: u16 = 0x0F;
/// Software cursor size in pixels (a square the compositor paints on top).
pub const CURSOR_SIZE: u32 = 8;

/// Desktop background colour (`0x00RRGGBB`).
pub const COLOR_DESKTOP: u32 = 0x0020_2428;
/// Window border colour.
pub const COLOR_BORDER: u32 = 0x0010_1418;
/// Title bar of an unfocused window.
pub const COLOR_TITLE: u32 = 0x003A_6EA5;
/// Title bar of the focused window.
pub const COLOR_TITLE_FOCUS: u32 = 0x00E0_A030;
/// Window body.
pub const COLOR_WINDOW: u32 = 0x00D8_D2C4;
/// Window body after a key press (the damage-redraw proof colour).
pub const COLOR_WINDOW_KEYED: u32 = 0x00C8_4A3C;
/// Software cursor pixel.
pub const COLOR_CURSOR: u32 = 0x00E8_E8_E8;

/// Why a compositor call failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CompositorError {
	/// The surface could not be built or a buffer was too small.
	Display(DisplayError),
	/// The window table is full.
	WindowTableFull,
	/// The rectangle leaves no visible area on the screen.
	NoVisibleArea,
	/// There is no window to act on.
	NoWindow,
}

impl From<DisplayError> for CompositorError {
	fn from(error: DisplayError) -> CompositorError {
		CompositorError::Display(error)
	}
}

/// One window: identity, on-screen rectangle and title.
#[derive(Clone, Copy)]
pub struct Window {
	/// Page/window id.
	pub id: u32,
	/// Rectangle in screen pixels.
	pub rect: Rect,
	/// UTF-8 title bytes.
	pub title: [u8; TITLE_SIZE],
	/// Title bytes in use.
	pub title_len: u8,
	/// Current body colour.
	pub fill: u32,
}

impl Window {
	/// The window title as a string slice.
	pub fn title(&self) -> &str {
		core::str::from_utf8(&self.title[..self.title_len as usize]).unwrap_or("")
	}
}

const EMPTY_WINDOW: Window = Window {
	id: 0,
	rect: Rect::new(0, 0, 0, 0),
	title: [0u8; TITLE_SIZE],
	title_len: 0,
	fill: COLOR_WINDOW,
};

/// The compositor: windows, focus, cursor and pending damage over a surface.
pub struct Compositor {
	surface: Surface,
	windows: [Window; MAX_WINDOWS],
	count: usize,
	focus: usize,
	damage: DamageRegion,
	full: bool,
	cursor_x: u32,
	cursor_y: u32,
	cursor_visible: bool,
	window_paints: u32,
	render_calls: u32,
}

impl Compositor {
	/// Build a compositor over a surface of `width` x `height` (stride = width).
	pub fn new(width: u16, height: u16, format: PixelFormat) -> Result<Compositor, CompositorError> {
		let surface = Surface::new(width, height, width as u32, format)?;
		Ok(Compositor {
			surface,
			windows: [EMPTY_WINDOW; MAX_WINDOWS],
			count: 0,
			focus: 0,
			damage: DamageRegion::new(),
			full: true,
			cursor_x: 0,
			cursor_y: 0,
			cursor_visible: true,
			window_paints: 0,
			render_calls: 0,
		})
	}

	/// The surface pixels are packed for.
	pub fn surface(&self) -> &Surface {
		&self.surface
	}

	/// Windows on screen.
	pub fn window_count(&self) -> usize {
		self.count
	}

	/// One window by index.
	pub fn window(&self, index: usize) -> Option<&Window> {
		if index < self.count {
			Some(&self.windows[index])
		}
		else {
			None
		}
	}

	/// Focused window index.
	pub fn focus(&self) -> usize {
		self.focus
	}

	/// Pending damage rectangles.
	pub fn damage(&self) -> &DamageRegion {
		&self.damage
	}

	/// Whether a full-screen redraw is pending (damage list overflowed).
	pub fn full_redraw(&self) -> bool {
		self.full
	}

	/// Window paints carried out by the render calls so far.
	pub fn window_paints(&self) -> u32 {
		self.window_paints
	}

	/// Render calls so far.
	pub fn render_calls(&self) -> u32 {
		self.render_calls
	}

	/// Cursor hotspot.
	pub fn cursor(&self) -> (u32, u32) {
		(self.cursor_x, self.cursor_y)
	}

	/// Show or hide the software cursor (its old area is damaged).
	pub fn set_cursor_visible(&mut self, visible: bool) {
		if self.cursor_visible != visible {
			let old = self.cursor_rect();
			self.cursor_visible = visible;
			self.damage_rect(old);
		}
	}

	/// Add a window, clamped to the screen, and give it focus.
	pub fn add_window(&mut self, id: u32, rect: Rect, title: &str) -> Result<usize, CompositorError> {
		if self.count >= MAX_WINDOWS {
			return Err(CompositorError::WindowTableFull);
		}
		let Some(clamped) = rect.intersect(&self.surface.extent()) else {
			return Err(CompositorError::NoVisibleArea);
		};
		if clamped.is_empty() {
			return Err(CompositorError::NoVisibleArea);
		}
		let mut window = EMPTY_WINDOW;
		window.id = id;
		window.rect = clamped;
		window.fill = COLOR_WINDOW;
		let bytes = title.as_bytes();
		let len = bytes.len().min(TITLE_SIZE);
		window.title[..len].copy_from_slice(&bytes[..len]);
		window.title_len = len as u8;
		let index = self.count;
		self.windows[index] = window;
		self.count += 1;
		self.focus = index;
		self.damage_rect(clamped);
		Ok(index)
	}

	fn damage_rect(&mut self, rect: Rect) {
		if rect.is_empty() {
			return;
		}
		let extent = self.surface.extent();
		let Some(clamped) = rect.intersect(&extent) else { return };
		if self.full {
			return;
		}
		if self.damage.add(clamped).is_err() {
			self.full = true;
		}
	}

	/// The rectangle the software cursor covers, clamped to the screen.
	pub fn cursor_rect(&self) -> Rect {
		if !self.cursor_visible {
			return Rect::new(0, 0, 0, 0);
		}
		let x = self.cursor_x.min(self.surface.width.saturating_sub(1) as u32);
		let y = self.cursor_y.min(self.surface.height.saturating_sub(1) as u32);
		let w = CURSOR_SIZE.min(self.surface.width as u32 - x);
		let h = CURSOR_SIZE.min(self.surface.height as u32 - y);
		Rect::new(x, y, w, h)
	}

	/// Handle one input event. Returns true when it changed what is on screen
	/// (and queued damage for exactly the affected rectangles).
	pub fn handle_event(&mut self, event: InputEvent) -> bool {
		match event {
			InputEvent::KeyPress(SC_TAB) => {
				if self.count < 2 {
					return false;
				}
				let old = self.focus;
				self.focus = (self.focus + 1) % self.count;
				let rect_old = self.windows[old].rect;
				let rect_new = self.windows[self.focus].rect;
				self.damage_rect(rect_old);
				self.damage_rect(rect_new);
				true
			}
			InputEvent::KeyPress(_) => {
				if self.count == 0 {
					return false;
				}
				let index = self.focus.min(self.count - 1);
				let window = &mut self.windows[index];
				window.fill = if window.fill == COLOR_WINDOW { COLOR_WINDOW_KEYED } else { COLOR_WINDOW };
				let rect = window.rect;
				self.damage_rect(rect);
				true
			}
			InputEvent::PointerMotion { dx, dy } => {
				if !self.cursor_visible || (dx == 0 && dy == 0) {
					return false;
				}
				let old = self.cursor_rect();
				let max_x = self.surface.width as i32 - 1;
				let max_y = self.surface.height as i32 - 1;
				let nx = (self.cursor_x as i32 + dx).clamp(0, max_x.max(0));
				let ny = (self.cursor_y as i32 + dy).clamp(0, max_y.max(0));
				self.cursor_x = nx as u32;
				self.cursor_y = ny as u32;
				let new = self.cursor_rect();
				if new == old {
					return false;
				}
				self.damage_rect(old);
				self.damage_rect(new);
				true
			}
			_ => false,
		}
	}

	/// The `0x00RRGGBB` colour of one screen pixel: desktop, then windows from
	/// bottom to top, then the cursor.
	fn colour_at(&self, x: u32, y: u32) -> u32 {
		if self.cursor_visible {
			let c = self.cursor_rect();
			if x >= c.x && x < c.right() && y >= c.y && y < c.bottom() {
				return COLOR_CURSOR;
			}
		}
		for index in 0..self.count {
			let w = &self.windows[index];
			let r = w.rect;
			if x >= r.x && x < r.right() && y >= r.y && y < r.bottom() {
				let inner_x = x - r.x;
				let inner_y = y - r.y;
				let border = BORDER_WIDTH.min(r.w / 2).min(r.h / 2);
				if inner_x < border || inner_y < border || inner_x >= r.w - border || inner_y >= r.h - border {
					return COLOR_BORDER;
				}
				if inner_y < border + TITLE_HEIGHT && inner_y + border < r.h {
					return if index == self.focus { COLOR_TITLE_FOCUS } else { COLOR_TITLE };
				}
				return w.fill;
			}
		}
		COLOR_DESKTOP
	}

	fn paint_rect(&mut self, buffer: &mut [u32], rect: Rect) -> u32 {
		let stride = self.surface.stride as usize;
		let mut painted = 0u32;
		for y in rect.y..rect.bottom() {
			for x in rect.x..rect.right() {
				let off = (y as usize) * stride + (x as usize);
				if off >= buffer.len() {
					continue;
				}
				let colour = self.colour_at(x, y);
				buffer[off] = self.surface.format.encode(colour);
				painted = painted.saturating_add(1);
			}
		}
		for index in 0..self.count {
			let r = self.windows[index].rect;
			if r.intersects(&rect) {
				self.window_paints = self.window_paints.saturating_add(1);
			}
		}
		painted
	}

	/// Composite the pending damage into `buffer` (the compositor's back
	/// buffer, `surface.pixels()` long) and clear it. Returns the pixels
	/// painted; a full redraw paints the whole screen.
	pub fn render(&mut self, buffer: &mut [u32]) -> Result<u32, CompositorError> {
		if buffer.len() < self.surface.pixels() {
			return Err(CompositorError::Display(DisplayError::BufferTooSmall));
		}
		self.render_calls = self.render_calls.saturating_add(1);
		if self.full {
			let extent = self.surface.extent();
			self.full = false;
			self.damage.clear();
			return Ok(self.paint_rect(buffer, extent));
		}
		if self.damage.is_empty() {
			return Ok(0);
		}
		let mut rects = [Rect::new(0, 0, 0, 0); MAX_DAMAGE_RECTS];
		let len = self.damage.len();
		rects[..len].copy_from_slice(&self.damage.rects()[..len]);
		self.damage.clear();
		let mut painted = 0u32;
		for i in 0..len {
			painted = painted.saturating_add(self.paint_rect(buffer, rects[i]));
		}
		Ok(painted)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use j_display::PixelFormat;

	const W: u16 = 320;
	const H: u16 = 200;

	fn compositor() -> Compositor {
		let mut c = Compositor::new(W, H, PixelFormat::Bgrx8888).expect("compositor");
		c.add_window(1, Rect::new(20, 30, 100, 70), "Editor").expect("window A");
		c.add_window(2, Rect::new(150, 50, 120, 90), "Files").expect("window B");
		c
	}

	fn pixel(buffer: &[u32], x: u32, y: u32) -> u32 {
		let s = Surface::new(W, H, W as u32, PixelFormat::Bgrx8888).unwrap();
		s.format.decode(buffer[(y * W as u32 + x) as usize])
	}

	fn buf() -> Vec<u32> {
		vec![0u32; (W as usize) * (H as usize)]
	}

	fn full_render(c: &mut Compositor, buffer: &mut [u32]) -> u32 {
		// Queue the whole screen through the window damage path by re-adding
		// every window rectangle: the compositor's own first render covers them.
		c.full = true;
		c.render(buffer).expect("render")
	}

	#[test]
	fn draws_desktop_cursor_and_two_windows() {
		let mut c = compositor();
		let mut buffer = buf();
		let painted = c.render(&mut buffer).expect("render");
		// The first render is a full-screen redraw (desktop, both windows, cursor).
		assert_eq!(painted, W as u32 * H as u32);
		assert_eq!(c.damage().len(), 0);
		// Desktop away from everything.
		assert_eq!(pixel(&buffer, 310, 190), COLOR_DESKTOP);
		// Window A: border, unfocused title bar, body.
		assert_eq!(pixel(&buffer, 20, 30), COLOR_BORDER);
		assert_eq!(pixel(&buffer, 60, 34), COLOR_TITLE);
		assert_eq!(pixel(&buffer, 60, 90), COLOR_WINDOW);
		// Window B (the last added window has focus): border, focused title, body.
		assert_eq!(pixel(&buffer, 150, 50), COLOR_BORDER);
		assert_eq!(pixel(&buffer, 200, 54), COLOR_TITLE_FOCUS);
		assert_eq!(pixel(&buffer, 200, 120), COLOR_WINDOW);
		// The cursor sits at the top-left by default.
		assert_eq!(pixel(&buffer, 2, 2), COLOR_CURSOR);
		assert_eq!(c.window_count(), 2);
		assert_eq!(c.window(0).unwrap().title(), "Editor");
		assert_eq!(c.window(1).unwrap().title(), "Files");
		assert_eq!(c.focus(), 1);
		// A second render with nothing damaged paints nothing.
		assert_eq!(c.render(&mut buffer).expect("render"), 0);
		assert_eq!(c.window_paints(), 2);
	}

	#[test]
	fn key_press_damages_only_the_focused_window() {
		let mut c = compositor();
		let mut buffer = buf();
		full_render(&mut c, &mut buffer);
		let before = buffer.clone();
		let paints_before = c.window_paints();
		assert!(c.handle_event(InputEvent::KeyPress(0x1E)));
		assert_eq!(c.damage().len(), 1);
		let rect = c.damage().rects()[0];
		assert_eq!(rect, Rect::new(150, 50, 120, 90));
		let painted = c.render(&mut buffer).expect("render");
		assert_eq!(painted, 120 * 90);
		// Only window B was painted, and only window B's pixels changed.
		assert_eq!(c.window_paints(), paints_before + 1);
		assert_eq!(pixel(&buffer, 200, 120), COLOR_WINDOW_KEYED);
		assert_eq!(pixel(&buffer, 60, 90), COLOR_WINDOW);
		let a_rect = c.window(0).unwrap().rect;
		for y in 0..H as u32 {
			for x in 0..W as u32 {
				let inside_a = x >= a_rect.x && x < a_rect.right() && y >= a_rect.y && y < a_rect.bottom();
				if inside_a {
					assert_eq!(pixel(&buffer, x, y), pixel(&before, x, y), "A changed at {},{}", x, y);
				}
				let inside_b = x >= rect.x && x < rect.right() && y >= rect.y && y < rect.bottom();
				if !inside_b && !inside_a && (x != 0 || y != 0) {
					// Outside both windows nothing changed (the cursor is at 0..7).
					let cursor = x < CURSOR_SIZE && y < CURSOR_SIZE;
					if !cursor {
						assert_eq!(pixel(&buffer, x, y), pixel(&before, x, y), "outside changed at {},{}", x, y);
					}
				}
			}
		}
		// A key release changes nothing.
		assert!(!c.handle_event(InputEvent::KeyRelease(0x1E)));
		assert_eq!(c.damage().len(), 0);
		// A second press toggles the body back.
		assert!(c.handle_event(InputEvent::KeyPress(0x1E)));
		c.render(&mut buffer).expect("render");
		assert_eq!(pixel(&buffer, 200, 120), COLOR_WINDOW);
	}

	#[test]
	fn tab_cycles_focus_and_damages_both_windows() {
		let mut c = compositor();
		let mut buffer = buf();
		full_render(&mut c, &mut buffer);
		assert!(c.handle_event(InputEvent::KeyPress(SC_TAB)));
		assert_eq!(c.focus(), 0);
		let paints_before = c.window_paints();
		c.render(&mut buffer).expect("render");
		// Both windows were painted (the damage around them).
		assert_eq!(c.window_paints(), paints_before + 2);
		// Focus colours swapped: A focused, B unfocused.
		assert_eq!(pixel(&buffer, 60, 34), COLOR_TITLE_FOCUS);
		assert_eq!(pixel(&buffer, 200, 54), COLOR_TITLE);
		// Cycling again returns focus to B.
		assert!(c.handle_event(InputEvent::KeyPress(SC_TAB)));
		assert_eq!(c.focus(), 1);
		// A release or an unrelated event does nothing.
		assert!(!c.handle_event(InputEvent::KeyRelease(SC_TAB)));
		assert!(!c.handle_event(InputEvent::Sync));
	}

	#[test]
	fn pointer_moves_cursor_clamped_and_damages_old_and_new() {
		let mut c = compositor();
		let mut buffer = buf();
		full_render(&mut c, &mut buffer);
		assert_eq!(c.cursor(), (0, 0));
		assert!(c.handle_event(InputEvent::PointerMotion { dx: 50, dy: 40 }));
		assert_eq!(c.cursor(), (50, 40));
		// Old and new cursor rects are damaged.
		assert_eq!(c.damage().len(), 2);
		c.render(&mut buffer).expect("render");
		assert_eq!(pixel(&buffer, 2, 2), COLOR_DESKTOP);
		assert_eq!(pixel(&buffer, 52, 42), COLOR_CURSOR);
		// Clamped to the screen edge.
		assert!(c.handle_event(InputEvent::PointerMotion { dx: 10000, dy: 10000 }));
		assert_eq!(c.cursor(), (W as u32 - 1, H as u32 - 1));
		c.render(&mut buffer).expect("render");
		assert_eq!(pixel(&buffer, W as u32 - 1, H as u32 - 1), COLOR_CURSOR);
		// Zero motion is ignored.
		assert!(!c.handle_event(InputEvent::PointerMotion { dx: 0, dy: 0 }));
		// Hiding the cursor damages its area and the desktop shows through.
		c.set_cursor_visible(false);
		c.render(&mut buffer).expect("render");
		assert_eq!(pixel(&buffer, W as u32 - 1, H as u32 - 1), COLOR_DESKTOP);
		assert!(!c.handle_event(InputEvent::PointerMotion { dx: 3, dy: 3 }));
	}

	#[test]
	fn windows_clamp_and_bad_buffers_are_refused() {
		let mut c = Compositor::new(W, H, PixelFormat::Bgrx8888).expect("compositor");
		assert_eq!(c.add_window(1, Rect::new(500, 500, 10, 10), "gone"), Err(CompositorError::NoVisibleArea));
		assert_eq!(c.add_window(1, Rect::new(0, 0, 0, 10), "flat"), Err(CompositorError::NoVisibleArea));
		let index = c.add_window(7, Rect::new(300, 180, 100, 100), "edge").expect("window");
		assert_eq!(index, 0);
		assert_eq!(c.window(0).unwrap().rect, Rect::new(300, 180, 20, 20));
		let mut buffer = buf();
		c.render(&mut buffer).expect("render");
		assert_eq!(pixel(&buffer, 319, 199), COLOR_BORDER);
		assert_eq!(pixel(&buffer, 299, 179), COLOR_DESKTOP);
		// A short buffer is refused.
		let mut short = vec![0u32; 16];
		c.handle_event(InputEvent::KeyPress(0x1E));
		assert_eq!(c.render(&mut short), Err(CompositorError::Display(DisplayError::BufferTooSmall)));
		// The damage survived the refused render and paints on the next one.
		assert_eq!(c.render(&mut buffer).expect("render"), 400);
		assert_eq!(pixel(&buffer, 310, 198), COLOR_WINDOW_KEYED);
		// The window table is bounded.
		let mut many = Compositor::new(W, H, PixelFormat::Bgrx8888).expect("compositor");
		for i in 0..MAX_WINDOWS {
			many.add_window(i as u32, Rect::new(i as u32, 0, 8, 8), "w").expect("window");
		}
		assert_eq!(many.add_window(99, Rect::new(100, 100, 8, 8), "w"), Err(CompositorError::WindowTableFull));
		assert_eq!(many.handle_event(InputEvent::KeyPress(0x1E)), true);
	}

	#[test]
	fn damage_overflow_falls_back_to_a_full_redraw() {
		let mut c = Compositor::new(W, H, PixelFormat::Bgrx8888).expect("compositor");
		let mut buffer = buf();
		// Clear the initial full-screen redraw.
		c.render(&mut buffer).expect("render");
		// Sixteen disjoint windows each own one damage rectangle.
		for i in 0..16u32 {
			c.add_window(i, Rect::new(i * 20, 0, 10, 10), "w").expect("window");
		}
		assert_eq!(c.damage().len(), 16);
		assert!(!c.full_redraw());
		// Moving the cursor to a seventeenth, disjoint area overflows the
		// bounded damage list, which switches to a full-screen redraw.
		assert!(c.handle_event(InputEvent::PointerMotion { dx: 100, dy: 100 }));
		assert!(c.full_redraw());
		let painted = c.render(&mut buffer).expect("render");
		assert_eq!(painted, W as u32 * H as u32);
		assert_eq!(c.damage().len(), 0);
		assert!(!c.full_redraw());
	}
}
