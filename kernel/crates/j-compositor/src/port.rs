//! J compositor port model (`docs/j-kernel.md` Slice 5 follow-up, job 00001338).
//!
//! The host-testable port of the JawnOS desktop window-manager policy
//! (`desktop/compositor/wm.c`) over the J display/input mechanisms: bounded
//! native and page windows, desks, stack order, focus and cycling, the
//! floating/fullscreen/minimised states, the coordinator bar strip, resize
//! edges, occlusion and the page title-bar action queue. No_std and
//! allocation-free: every table is bounded and the caller owns its buffers.
//!
//! The wlroots glue in `desktop/compositor/main.c` and the ring-3 libc/Wayland
//! layer stay the later on-box port; this module is the policy it binds to.

/// Native windows the model holds.
pub const MAX_PORT_WINDOWS: usize = 32;
/// Page windows reported over IPC the model holds.
pub const MAX_PAGE_WINDOWS: usize = 16;
/// Queued page title-bar actions the model holds.
pub const MAX_PAGE_ACTIONS: usize = 16;
/// Bytes kept of an app id.
pub const APP_SIZE: usize = 32;
/// Bytes kept of a window title.
pub const TITLE_SIZE: usize = 48;
/// Bytes kept of a page window id.
pub const PAGE_ID_SIZE: usize = 16;
/// The native coordinator bar's app id.
pub const COORDINATOR_APP: &str = "jawnos-coordinator";
/// The coordinator bar's height in pixels.
pub const COORDINATOR_BAR_HEIGHT: i32 = 32;
/// The app-id prefix a page-reported window surface carries.
pub const PAGE_SURFACE_PREFIX: &str = "jawnos-window:";

/// No resize edge.
pub const EDGE_NONE: u8 = 0;
/// Top resize edge.
pub const EDGE_TOP: u8 = 1;
/// Bottom resize edge.
pub const EDGE_BOTTOM: u8 = 2;
/// Left resize edge.
pub const EDGE_LEFT: u8 = 4;
/// Right resize edge.
pub const EDGE_RIGHT: u8 = 8;

/// A signed screen rectangle (floating windows can leave the usable area).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct WmRect {
	/// Left edge in screen pixels.
	pub x: i32,
	/// Top edge in screen pixels.
	pub y: i32,
	/// Width in pixels.
	pub w: i32,
	/// Height in pixels.
	pub h: i32,
}

impl WmRect {
	/// Build a rectangle.
	pub const fn new(x: i32, y: i32, w: i32, h: i32) -> WmRect {
		WmRect { x, y, w, h }
	}

	/// True when the rectangle has no area.
	pub fn is_empty(&self) -> bool {
		self.w <= 0 || self.h <= 0
	}

	/// Exclusive right edge.
	pub fn right(&self) -> i32 {
		self.x.saturating_add(self.w)
	}

	/// Exclusive bottom edge.
	pub fn bottom(&self) -> i32 {
		self.y.saturating_add(self.h)
	}

	/// True when the point is inside the rectangle (right/bottom exclusive).
	pub fn contains(&self, x: i32, y: i32) -> bool {
		x >= self.x && y >= self.y && x < self.right() && y < self.bottom()
	}

	/// True when `other` lies completely inside this rectangle.
	pub fn contains_rect(&self, other: &WmRect) -> bool {
		!other.is_empty()
			&& other.x >= self.x
			&& other.y >= self.y
			&& other.right() <= self.right()
			&& other.bottom() <= self.bottom()
	}
}

/// Why a window-manager call was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WmError {
	/// The native window table is full.
	WindowTableFull,
	/// The page window table is full.
	PageTableFull,
	/// The page action queue is full.
	ActionTableFull,
	/// The window id is not in the table.
	WindowNotFound,
	/// A window with that id already exists.
	DuplicateWindowId,
	/// The rectangle has no area.
	BadRect,
	/// Desk ids start at 1.
	BadDesk,
}

/// One native window.
#[derive(Clone, Copy)]
pub struct WmWindow {
	/// Window id.
	pub id: u32,
	/// App id bytes.
	pub app_id: [u8; APP_SIZE],
	/// App id bytes in use.
	pub app_len: u8,
	/// Title bytes.
	pub title: [u8; TITLE_SIZE],
	/// Title bytes in use.
	pub title_len: u8,
	/// On-screen rectangle.
	pub geometry: WmRect,
	/// Geometry restored when leaving fullscreen/floating.
	pub restore_geometry: WmRect,
	/// Whether the surface is mapped.
	pub mapped: bool,
	/// Floating window (else tiled to the usable area).
	pub floating: bool,
	/// Minimised (hidden, not in the stack or hit test).
	pub minimized: bool,
	/// Fullscreen (tiled to the usable area, no resize edges).
	pub fullscreen: bool,
	/// Holds focus.
	pub focused: bool,
	/// Desk the window lives on (1-based).
	pub desk: u32,
	/// Higher is nearer the top.
	pub stack: u64,
}

impl WmWindow {
	/// The app id as a string slice.
	pub fn app_id(&self) -> &str {
		str_of(&self.app_id, self.app_len)
	}

	/// The title as a string slice.
	pub fn title(&self) -> &str {
		str_of(&self.title, self.title_len)
	}
}

const EMPTY_WINDOW: WmWindow = WmWindow {
	id: 0,
	app_id: [0u8; APP_SIZE],
	app_len: 0,
	title: [0u8; TITLE_SIZE],
	title_len: 0,
	geometry: WmRect::new(0, 0, 0, 0),
	restore_geometry: WmRect::new(0, 0, 0, 0),
	mapped: false,
	floating: false,
	minimized: false,
	fullscreen: false,
	focused: false,
	desk: 1,
	stack: 0,
};

/// One in-page window reported by the Manager page.
#[derive(Clone, Copy)]
pub struct PageWindow {
	/// Page window id bytes.
	pub id: [u8; PAGE_ID_SIZE],
	/// Page window id bytes in use.
	pub id_len: u8,
	/// App id bytes.
	pub app_id: [u8; APP_SIZE],
	/// App id bytes in use.
	pub app_len: u8,
	/// Title bytes.
	pub title: [u8; TITLE_SIZE],
	/// Title bytes in use.
	pub title_len: u8,
	/// Reported rectangle.
	pub geometry: WmRect,
	/// Desk the row lives on (1-based).
	pub desk: u32,
	/// The page's reported z/order.
	pub stack: u64,
	/// Whether the page reports the row visible.
	pub visible: bool,
	/// Holds focus.
	pub focused: bool,
	/// A compositor toplevel is bound to this row.
	pub surface: bool,
}

impl PageWindow {
	/// Build a page row from strings (each field bounded).
	pub fn new(
		id: &str,
		app_id: &str,
		title: &str,
		geometry: WmRect,
		desk: u32,
		stack: u64,
	) -> PageWindow {
		let mut row = PageWindow {
			id: [0u8; PAGE_ID_SIZE],
			id_len: 0,
			app_id: [0u8; APP_SIZE],
			app_len: 0,
			title: [0u8; TITLE_SIZE],
			title_len: 0,
			geometry,
			desk,
			stack,
			visible: true,
			focused: false,
			surface: false,
		};
		row.id_len = copy_str(&mut row.id, id);
		row.app_len = copy_str(&mut row.app_id, app_id);
		row.title_len = copy_str(&mut row.title, title);
		row
	}

	/// The page window id.
	pub fn id(&self) -> &str {
		str_of(&self.id, self.id_len)
	}

	/// The app id.
	pub fn app_id(&self) -> &str {
		str_of(&self.app_id, self.app_len)
	}

	/// The title.
	pub fn title(&self) -> &str {
		str_of(&self.title, self.title_len)
	}
}

const EMPTY_PAGE: PageWindow = PageWindow {
	id: [0u8; PAGE_ID_SIZE],
	id_len: 0,
	app_id: [0u8; APP_SIZE],
	app_len: 0,
	title: [0u8; TITLE_SIZE],
	title_len: 0,
	geometry: WmRect::new(0, 0, 0, 0),
	desk: 1,
	stack: 0,
	visible: false,
	focused: false,
	surface: false,
};

/// A title-bar action a page surface asked the page to run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PageActionKind {
	/// Close the page window.
	Close,
	/// Minimise it.
	Minimize,
	/// Toggle fullscreen.
	Fullscreen,
}

impl PageActionKind {
	/// Stable lowercase name.
	pub fn as_str(self) -> &'static str {
		match self {
			PageActionKind::Close => "close",
			PageActionKind::Minimize => "minimize",
			PageActionKind::Fullscreen => "fullscreen",
		}
	}

	/// Parse a page action name.
	pub fn parse(text: &str) -> Option<PageActionKind> {
		match text {
			"close" => Some(PageActionKind::Close),
			"minimize" => Some(PageActionKind::Minimize),
			"fullscreen" => Some(PageActionKind::Fullscreen),
			_ => None,
		}
	}
}

/// One queued page title-bar action.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PageAction {
	/// Page window id bytes.
	pub id: [u8; PAGE_ID_SIZE],
	/// Id bytes in use.
	pub id_len: u8,
	/// The action.
	pub action: PageActionKind,
}

impl PageAction {
	/// The target page window id.
	pub fn id(&self) -> &str {
		str_of(&self.id, self.id_len)
	}
}

const EMPTY_ACTION: PageAction = PageAction {
	id: [0u8; PAGE_ID_SIZE],
	id_len: 0,
	action: PageActionKind::Close,
};

/// One row of the combined native/page stack.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StackRow {
	/// True for a page window row, false for a native window.
	pub page: bool,
	/// Native window id (0 for a page row).
	pub window_id: u32,
	/// Index into the page table (for a page row).
	pub page_index: usize,
	/// Stack order.
	pub stack: u64,
	/// True when a higher visible row covers this row completely.
	pub occluded: bool,
	/// Row geometry.
	pub geometry: WmRect,
	/// Row visibility on the active desk.
	pub visible: bool,
}

/// The compositor port window manager.
pub struct Wm {
	windows: [WmWindow; MAX_PORT_WINDOWS],
	count: usize,
	page_windows: [PageWindow; MAX_PAGE_WINDOWS],
	page_count: usize,
	actions: [PageAction; MAX_PAGE_ACTIONS],
	action_count: usize,
	next_id: u32,
	next_stack: u64,
	active_desk: u32,
	output: WmRect,
	usable: WmRect,
}

fn copy_str(dst: &mut [u8], value: &str) -> u8 {
	let bytes = value.as_bytes();
	let len = bytes.len().min(dst.len());
	dst[..len].copy_from_slice(&bytes[..len]);
	len as u8
}

fn str_of(buf: &[u8], len: u8) -> &str {
	let len = (len as usize).min(buf.len());
	core::str::from_utf8(&buf[..len]).unwrap_or("")
}

/// True when `app_id` is a page-reported window surface.
pub fn is_page_app(app_id: &str) -> bool {
	app_id.starts_with(PAGE_SURFACE_PREFIX)
}

/// True when `app_id` is the native coordinator bar.
pub fn is_coordinator_app(app_id: &str) -> bool {
	app_id == COORDINATOR_APP
}

/// The page window id carried by a page-surface app id.
pub fn page_surface_id(app_id: &str) -> Option<&str> {
	app_id.strip_prefix(PAGE_SURFACE_PREFIX)
}

/// The coordinator bar strip across the bottom of the usable area.
pub fn coordinator_bar_rect(usable: WmRect) -> WmRect {
	let height = COORDINATOR_BAR_HEIGHT.min(usable.h.max(1));
	WmRect::new(usable.x, usable.y + usable.h - height, usable.w, height)
}

fn visible_on(win: &WmWindow, desk: u32) -> bool {
	win.mapped && !win.minimized && win.desk == desk
}

fn resize_eligible(win: &WmWindow, active_desk: u32) -> bool {
	visible_on(win, active_desk)
		&& win.floating
		&& !win.fullscreen
		&& !is_page_app(win.app_id())
}

fn resize_edges_at(r: &WmRect, x: i32, y: i32, border: i32) -> u8 {
	let mut left = x >= r.x - border && x < r.x + border;
	let mut right = x >= r.x + r.w - border && x < r.x + r.w + border;
	if left && right {
		left = (x - r.x) <= ((r.x + r.w) - x);
		right = !left;
	}
	let mut top = y >= r.y - border && y < r.y + border;
	let mut bottom = y >= r.y + r.h - border && y < r.y + r.h + border;
	if top && bottom {
		top = (y - r.y) <= ((r.y + r.h) - y);
		bottom = !top;
	}
	let mut edges = EDGE_NONE;
	if left {
		edges |= EDGE_LEFT;
	}
	if right {
		edges |= EDGE_RIGHT;
	}
	if top {
		edges |= EDGE_TOP;
	}
	if bottom {
		edges |= EDGE_BOTTOM;
	}
	edges
}

impl Wm {
	/// Build a window manager over an output of `width` x `height`.
	pub fn new(width: i32, height: i32) -> Wm {
		let w = width.max(1);
		let h = height.max(1);
		let output = WmRect::new(0, 0, w, h);
		Wm {
			windows: [EMPTY_WINDOW; MAX_PORT_WINDOWS],
			count: 0,
			page_windows: [EMPTY_PAGE; MAX_PAGE_WINDOWS],
			page_count: 0,
			actions: [EMPTY_ACTION; MAX_PAGE_ACTIONS],
			action_count: 0,
			next_id: 1,
			next_stack: 1,
			active_desk: 1,
			output,
			usable: output,
		}
	}

	/// The full output rectangle.
	pub fn output(&self) -> WmRect {
		self.output
	}

	/// The usable area (output minus the session bar).
	pub fn usable_area(&self) -> WmRect {
		self.usable
	}

	/// Change the usable area; floating windows clamp and every window lays out.
	pub fn set_usable(&mut self, mut usable: WmRect) {
		if usable.w < 1 {
			usable.w = 1;
		}
		if usable.h < 1 {
			usable.h = 1;
		}
		self.usable = usable;
		self.clamp_floating_windows();
		self.layout();
	}

	/// The active desk (1-based).
	pub fn active_desk(&self) -> u32 {
		self.active_desk
	}

	/// Native windows in the table.
	pub fn window_count(&self) -> usize {
		self.count
	}

	/// One native window by index.
	pub fn window(&self, index: usize) -> Option<&WmWindow> {
		if index < self.count {
			Some(&self.windows[index])
		}
		else {
			None
		}
	}

	/// Find a native window by id.
	pub fn find(&self, id: u32) -> Option<&WmWindow> {
		self.window_index(id).map(|i| &self.windows[i])
	}

	fn window_index(&self, id: u32) -> Option<usize> {
		for i in 0..self.count {
			if self.windows[i].id == id {
				return Some(i);
			}
		}
		None
	}

	/// The focused native window, if any.
	pub fn focused(&self) -> Option<&WmWindow> {
		for i in 0..self.count {
			if self.windows[i].focused {
				return Some(&self.windows[i]);
			}
		}
		None
	}

	/// Add a native window on the active desk (id 0 allocates the next id).
	/// A native window floats; a page surface or the coordinator bar does not.
	pub fn add(&mut self, mut id: u32, app_id: &str, title: &str) -> Result<usize, WmError> {
		if self.count >= MAX_PORT_WINDOWS {
			return Err(WmError::WindowTableFull);
		}
		if id == 0 {
			id = self.next_id;
		}
		else if self.window_index(id).is_some() {
			return Err(WmError::DuplicateWindowId);
		}
		if id >= self.next_id {
			self.next_id = id.saturating_add(1);
		}
		let mut win = EMPTY_WINDOW;
		win.id = id;
		win.app_len = copy_str(&mut win.app_id, app_id);
		win.title_len = copy_str(&mut win.title, title);
		win.desk = self.active_desk;
		win.floating = !is_page_app(app_id) && !is_coordinator_app(app_id);
		win.stack = self.next_stack;
		self.next_stack = self.next_stack.saturating_add(1);
		let index = self.count;
		self.windows[index] = win;
		self.count += 1;
		self.layout();
		Ok(index)
	}

	/// Update a window's app id and/or title.
	pub fn update(&mut self, id: u32, app_id: Option<&str>, title: Option<&str>) -> bool {
		let Some(index) = self.window_index(id) else { return false };
		let win = &mut self.windows[index];
		if let Some(app) = app_id {
			win.app_len = copy_str(&mut win.app_id, app);
			if is_page_app(win.app_id()) {
				win.floating = false;
				win.fullscreen = false;
			}
			if is_coordinator_app(win.app_id()) {
				win.floating = false;
				win.fullscreen = false;
				win.minimized = false;
			}
		}
		if let Some(text) = title {
			win.title_len = copy_str(&mut win.title, text);
		}
		self.layout();
		true
	}

	/// Remove a window; a focused removal refocuses the top visible window.
	pub fn remove(&mut self, id: u32) -> bool {
		let Some(index) = self.window_index(id) else { return false };
		let was_focused = self.windows[index].focused;
		for i in index..self.count - 1 {
			self.windows[i] = self.windows[i + 1];
		}
		self.count -= 1;
		if was_focused {
			self.refocus(self.active_desk, 0);
		}
		self.layout();
		true
	}

	/// Set a window's mapped state; unmapping the focused window refocuses.
	pub fn set_mapped(&mut self, id: u32, mapped: bool) -> bool {
		let Some(index) = self.window_index(id) else { return false };
		self.windows[index].mapped = mapped;
		if !mapped && self.windows[index].focused {
			self.windows[index].focused = false;
			self.refocus(self.active_desk, id);
		}
		self.layout();
		true
	}

	fn focus_index(&mut self, index: usize) {
		for i in 0..self.count {
			self.windows[i].focused = false;
		}
		for i in 0..self.page_count {
			self.page_windows[i].focused = false;
		}
		let stack = self.next_stack;
		self.next_stack = self.next_stack.saturating_add(1);
		self.windows[index].focused = true;
		self.windows[index].stack = stack;
	}

	/// Focus a native window, unminimise it, switch to its desk and raise it.
	pub fn focus(&mut self, id: u32) -> bool {
		let Some(index) = self.window_index(id) else { return false };
		self.windows[index].minimized = false;
		self.active_desk = self.windows[index].desk;
		self.focus_index(index);
		true
	}

	fn refocus(&mut self, desk: u32, skip_id: u32) {
		let mut native: Option<(u64, usize)> = None;
		for i in 0..self.count {
			let w = &self.windows[i];
			if (skip_id != 0 && w.id == skip_id) || is_coordinator_app(w.app_id()) {
				continue;
			}
			if !visible_on(w, desk) {
				continue;
			}
			if native.map_or(true, |(s, _)| w.stack > s) {
				native = Some((w.stack, i));
			}
		}
		let mut page: Option<(u64, usize)> = None;
		for i in 0..self.page_count {
			let p = &self.page_windows[i];
			if !p.surface || !p.visible || p.desk != desk {
				continue;
			}
			if page.map_or(true, |(s, _)| p.stack > s) {
				page = Some((p.stack, i));
			}
		}
		for i in 0..self.count {
			self.windows[i].focused = false;
		}
		for i in 0..self.page_count {
			self.page_windows[i].focused = false;
		}
		let stack = self.next_stack;
		let next = match (native, page) {
			(Some((ns, ni)), Some((ps, pi))) => {
				if ps > ns {
					self.page_windows[pi].focused = true;
					self.page_windows[pi].stack = stack;
					self.next_stack = self.next_stack.saturating_add(1);
					return;
				}
				ni
			}
			(Some((_, ni)), None) => ni,
			(None, Some((_, pi))) => {
				self.page_windows[pi].focused = true;
				self.page_windows[pi].stack = stack;
				self.next_stack = self.next_stack.saturating_add(1);
				return;
			}
			(None, None) => return,
		};
		self.windows[next].focused = true;
		self.windows[next].stack = stack;
		self.next_stack = self.next_stack.saturating_add(1);
	}

	/// Set a floating window's geometry (page surfaces and the bar refuse).
	pub fn set_geometry(&mut self, id: u32, rect: WmRect) -> bool {
		let Some(index) = self.window_index(id) else { return false };
		if rect.w < 1 || rect.h < 1 {
			return false;
		}
		let w = &self.windows[index];
		if is_page_app(w.app_id()) || is_coordinator_app(w.app_id()) {
			return false;
		}
		self.windows[index].geometry = rect;
		self.windows[index].restore_geometry = rect;
		true
	}

	/// Toggle a native window between floating and tiled-to-usable.
	pub fn toggle_floating(&mut self, id: u32) -> bool {
		let Some(index) = self.window_index(id) else { return false };
		if is_page_app(self.windows[index].app_id())
			|| is_coordinator_app(self.windows[index].app_id())
		{
			return false;
		}
		if self.windows[index].floating {
			self.windows[index].restore_geometry = self.windows[index].geometry;
			self.windows[index].floating = false;
		}
		else {
			self.windows[index].floating = true;
			if !self.windows[index].restore_geometry.is_empty() {
				self.windows[index].geometry = self.windows[index].restore_geometry;
			}
		}
		self.layout();
		true
	}

	/// Toggle a native window's fullscreen state.
	pub fn toggle_fullscreen(&mut self, id: u32) -> bool {
		let Some(index) = self.window_index(id) else { return false };
		if is_page_app(self.windows[index].app_id())
			|| is_coordinator_app(self.windows[index].app_id())
		{
			return false;
		}
		if self.windows[index].fullscreen {
			self.windows[index].fullscreen = false;
			self.windows[index].geometry = self.windows[index].restore_geometry;
		}
		else {
			self.windows[index].restore_geometry = self.windows[index].geometry;
			self.windows[index].fullscreen = true;
		}
		self.layout();
		true
	}

	/// Minimise or restore a window (the coordinator bar cannot be minimised).
	pub fn set_minimized(&mut self, id: u32, minimized: bool) -> bool {
		let Some(index) = self.window_index(id) else { return false };
		if is_coordinator_app(self.windows[index].app_id()) {
			return false;
		}
		self.windows[index].minimized = minimized;
		if minimized && self.windows[index].focused {
			self.windows[index].focused = false;
			self.refocus(self.active_desk, id);
		}
		self.layout();
		true
	}

	/// Cycle focus through the visible rows on the active desk by stack.
	pub fn cycle(&mut self, direction: i32) -> bool {
		let mut rows = [(0u64, false, 0usize); MAX_PORT_WINDOWS + MAX_PAGE_WINDOWS];
		let mut n = 0usize;
		for i in 0..self.count {
			let w = &self.windows[i];
			if w.desk != self.active_desk
				|| !w.mapped
				|| w.minimized
				|| is_coordinator_app(w.app_id())
			{
				continue;
			}
			rows[n] = (w.stack, false, i);
			n += 1;
		}
		for i in 0..self.page_count {
			let p = &self.page_windows[i];
			if p.desk != self.active_desk || !p.visible || !p.surface {
				continue;
			}
			rows[n] = (p.stack, true, i);
			n += 1;
		}
		if n < 2 {
			return false;
		}
		for i in 1..n {
			let key = rows[i];
			let mut j = i;
			while j > 0 && rows[j - 1].0 > key.0 {
				rows[j] = rows[j - 1];
				j -= 1;
			}
			rows[j] = key;
		}
		let mut current = None;
		for i in 0..n {
			let (_, page, idx) = rows[i];
			let focused = if page {
				self.page_windows[idx].focused
			}
			else {
				self.windows[idx].focused
			};
			if focused {
				current = Some(i);
				break;
			}
		}
		let next = match current {
			Some(i) => {
				if direction >= 0 {
					(i + 1) % n
				}
				else {
					(i + n - 1) % n
				}
			}
			None => 0,
		};
		let (_, page, idx) = rows[next];
		if page {
			let mut id = [0u8; PAGE_ID_SIZE];
			let len = self.page_windows[idx].id_len as usize;
			id[..len].copy_from_slice(&self.page_windows[idx].id[..len]);
			let Ok(text) = core::str::from_utf8(&id[..len]) else { return false };
			self.page_focus(text)
		}
		else {
			let id = self.windows[idx].id;
			self.focus(id)
		}
	}

	/// Switch the active desk (desk ids start at 1) and refocus it.
	pub fn switch_desk(&mut self, desk: u32) -> bool {
		if desk == 0 || desk == self.active_desk {
			return false;
		}
		self.active_desk = desk;
		self.refocus(desk, 0);
		self.layout();
		true
	}

	/// Lay out the active desk: the coordinator bar strip, tiled/fullscreen
	/// windows to the usable area, floating windows to their 70% default.
	pub fn layout(&mut self) {
		let usable = self.usable;
		for i in 0..self.count {
			let w = &mut self.windows[i];
			if w.desk != self.active_desk {
				continue;
			}
			if is_page_app(w.app_id()) {
				w.floating = false;
			}
			if is_coordinator_app(w.app_id()) {
				w.floating = false;
				w.fullscreen = false;
				w.minimized = false;
				w.geometry = coordinator_bar_rect(usable);
				continue;
			}
			if w.minimized {
				continue;
			}
			if !w.floating || w.fullscreen || is_page_app(w.app_id()) {
				w.geometry = usable;
				continue;
			}
			if w.geometry.w <= 0 || w.geometry.h <= 0 {
				let mut width = usable.w * 7 / 10;
				let mut height = usable.h * 7 / 10;
				if width < 1 {
					width = 1;
				}
				if height < 1 {
					height = 1;
				}
				w.geometry = WmRect::new(
					usable.x + (usable.w - width) / 2,
					usable.y + (usable.h - height) / 2,
					width,
					height,
				);
			}
		}
	}

	fn clamp_floating_windows(&mut self) {
		let usable = self.usable;
		for i in 0..self.count {
			let w = &mut self.windows[i];
			if is_page_app(w.app_id()) || !w.floating || w.fullscreen {
				continue;
			}
			if w.geometry.w <= 0 || w.geometry.h <= 0 {
				continue;
			}
			let mut max_x = usable.x + usable.w - w.geometry.w;
			let mut max_y = usable.y + usable.h - w.geometry.h;
			if max_x < usable.x {
				max_x = usable.x;
			}
			if max_y < usable.y {
				max_y = usable.y;
			}
			if w.geometry.x > max_x {
				w.geometry.x = max_x;
			}
			if w.geometry.x < usable.x {
				w.geometry.x = usable.x;
			}
			if w.geometry.y > max_y {
				w.geometry.y = max_y;
			}
			if w.geometry.y < usable.y {
				w.geometry.y = usable.y;
			}
		}
	}

	/// The topmost visible window containing the point (the coordinator bar
	/// always wins where it covers).
	pub fn at(&self, x: i32, y: i32) -> Option<u32> {
		let mut best: Option<(u64, u32)> = None;
		for i in 0..self.count {
			let w = &self.windows[i];
			if !visible_on(w, self.active_desk) || !w.geometry.contains(x, y) {
				continue;
			}
			let stack = if is_coordinator_app(w.app_id()) {
				u64::MAX
			}
			else {
				w.stack
			};
			if best.map_or(true, |(s, _)| stack > s) {
				best = Some((stack, w.id));
			}
		}
		best.map(|(_, id)| id)
	}

	/// The topmost floating window whose edge lies within `border` pixels of
	/// `(x, y)` and the matching edges. A window covering the point in its
	/// interior occludes a lower window's edge there.
	pub fn resize_at(&self, x: i32, y: i32, border: i32) -> (Option<u32>, u8) {
		if border < 1 {
			return (None, EDGE_NONE);
		}
		let mut cover: Option<(u64, usize)> = None;
		for i in 0..self.count {
			let w = &self.windows[i];
			if !resize_eligible(w, self.active_desk) || w.geometry.is_empty() {
				continue;
			}
			if w.geometry.contains(x, y) && cover.map_or(true, |(s, _)| w.stack > s) {
				cover = Some((w.stack, i));
			}
		}
		if let Some((_, index)) = cover {
			let edges = resize_edges_at(&self.windows[index].geometry, x, y, border);
			if edges == EDGE_NONE {
				return (None, EDGE_NONE);
			}
			return (Some(self.windows[index].id), edges);
		}
		let mut best: Option<(u64, usize, u8)> = None;
		for i in 0..self.count {
			let w = &self.windows[i];
			if !resize_eligible(w, self.active_desk) || w.geometry.is_empty() {
				continue;
			}
			let edges = resize_edges_at(&w.geometry, x, y, border);
			if edges == EDGE_NONE {
				continue;
			}
			if best.map_or(true, |(s, _, _)| w.stack > s) {
				best = Some((w.stack, i, edges));
			}
		}
		match best {
			Some((_, index, edges)) => (Some(self.windows[index].id), edges),
			None => (None, EDGE_NONE),
		}
	}

	/// Visible native windows on the active desk, bottom to top (the
	/// coordinator bar is excluded). Returns the number written.
	pub fn stack_order(&self, out: &mut [u32]) -> usize {
		let mut rows = [(0u64, 0u32); MAX_PORT_WINDOWS];
		let mut n = 0usize;
		for i in 0..self.count {
			let w = &self.windows[i];
			if !visible_on(w, self.active_desk) || is_coordinator_app(w.app_id()) {
				continue;
			}
			rows[n] = (w.stack, w.id);
			n += 1;
		}
		for i in 1..n {
			let key = rows[i];
			let mut j = i;
			while j > 0 && rows[j - 1].0 > key.0 {
				rows[j] = rows[j - 1];
				j -= 1;
			}
			rows[j] = key;
		}
		let take = n.min(out.len());
		for i in 0..take {
			out[i] = rows[i].1;
		}
		take
	}

	/// Every native and page window on the active desk, bottom to top by
	/// stack, with a row occluded when a higher visible row covers it.
	pub fn stack_rows(&self, out: &mut [StackRow]) -> usize {
		let mut rows = [(0u64, false, 0usize); MAX_PORT_WINDOWS + MAX_PAGE_WINDOWS];
		let mut n = 0usize;
		for i in 0..self.count {
			let w = &self.windows[i];
			if w.desk != self.active_desk {
				continue;
			}
			rows[n] = (w.stack, false, i);
			n += 1;
		}
		for i in 0..self.page_count {
			let p = &self.page_windows[i];
			if p.desk != self.active_desk {
				continue;
			}
			rows[n] = (p.stack, true, i);
			n += 1;
		}
		for i in 1..n {
			let key = rows[i];
			let mut j = i;
			while j > 0 && rows[j - 1].0 > key.0 {
				rows[j] = rows[j - 1];
				j -= 1;
			}
			rows[j] = key;
		}
		let mut written = 0usize;
		for r in 0..n {
			if written >= out.len() {
				break;
			}
			let (stack, page, idx) = rows[r];
			let (geometry, visible) = if page {
				let p = &self.page_windows[idx];
				(p.geometry, p.visible)
			}
			else {
				let w = &self.windows[idx];
				(w.geometry, visible_on(w, self.active_desk))
			};
			let mut occluded = false;
			for k in (r + 1)..n {
				let (_, kpage, kidx) = rows[k];
				let (kg, kv) = if kpage {
					let p = &self.page_windows[kidx];
					(p.geometry, p.visible)
				}
				else {
					let w = &self.windows[kidx];
					(w.geometry, visible_on(w, self.active_desk))
				};
				if kv && kg.contains_rect(&geometry) {
					occluded = true;
					break;
				}
			}
			out[written] = StackRow {
				page,
				window_id: if page { 0 } else { self.windows[idx].id },
				page_index: if page { idx } else { 0 },
				stack,
				occluded,
				geometry,
				visible,
			};
			written += 1;
		}
		written
	}

	/// Page windows in the table.
	pub fn page_count(&self) -> usize {
		self.page_count
	}

	/// One page window by index.
	pub fn page_at(&self, index: usize) -> Option<&PageWindow> {
		if index < self.page_count {
			Some(&self.page_windows[index])
		}
		else {
			None
		}
	}

	fn page_index(&self, id: &str) -> Option<usize> {
		for i in 0..self.page_count {
			if self.page_windows[i].id() == id {
				return Some(i);
			}
		}
		None
	}

	/// Find a page window by id.
	pub fn page_find(&self, id: &str) -> Option<&PageWindow> {
		self.page_index(id).map(|i| &self.page_windows[i])
	}

	/// Add or update a page window row, keeping its focus across re-reports.
	pub fn page_set(&mut self, row: PageWindow) -> Result<usize, WmError> {
		let mut id_buf = [0u8; PAGE_ID_SIZE];
		let len = (row.id_len as usize).min(PAGE_ID_SIZE);
		id_buf[..len].copy_from_slice(&row.id[..len]);
		let id = core::str::from_utf8(&id_buf[..len]).unwrap_or("");
		if let Some(index) = self.page_index(id) {
			let focused = self.page_windows[index].focused;
			self.page_windows[index] = row;
			self.page_windows[index].focused = focused;
			return Ok(index);
		}
		if self.page_count >= MAX_PAGE_WINDOWS {
			return Err(WmError::PageTableFull);
		}
		let index = self.page_count;
		self.page_windows[index] = row;
		self.page_count += 1;
		Ok(index)
	}

	/// Drop every page window row (before the page re-reports).
	pub fn page_clear(&mut self) {
		self.page_count = 0;
	}

	/// Bind or unbind a compositor toplevel to a page row.
	pub fn page_set_surface(&mut self, id: &str, bound: bool) -> bool {
		let Some(index) = self.page_index(id) else { return false };
		self.page_windows[index].surface = bound;
		true
	}

	/// Focus a page row, clearing native focus and raising its stack.
	pub fn page_focus(&mut self, id: &str) -> bool {
		let Some(index) = self.page_index(id) else { return false };
		for i in 0..self.count {
			self.windows[i].focused = false;
		}
		for i in 0..self.page_count {
			self.page_windows[i].focused = false;
		}
		let stack = self.next_stack;
		self.next_stack = self.next_stack.saturating_add(1);
		self.page_windows[index].focused = true;
		self.page_windows[index].stack = stack;
		true
	}

	/// Refocus the top visible row when the focused row vanished or stayed
	/// hidden across a clear and re-report.
	pub fn page_settle_focus(&mut self) {
		let mut focused = false;
		for i in 0..self.page_count {
			let p = &self.page_windows[i];
			if p.focused && p.visible {
				focused = true;
			}
		}
		for i in 0..self.count {
			let w = &self.windows[i];
			if w.focused && visible_on(w, self.active_desk) {
				focused = true;
			}
		}
		if !focused {
			self.refocus(self.active_desk, 0);
		}
	}

	/// Queue a close/minimize/fullscreen action from a page title bar.
	pub fn page_action_add(&mut self, id: &str, action: PageActionKind) -> Result<usize, WmError> {
		if self.action_count >= MAX_PAGE_ACTIONS {
			return Err(WmError::ActionTableFull);
		}
		let mut entry = EMPTY_ACTION;
		entry.id_len = copy_str(&mut entry.id, id);
		entry.action = action;
		let index = self.action_count;
		self.actions[index] = entry;
		self.action_count += 1;
		Ok(index)
	}

	/// Take queued page actions FIFO (up to `out.len()`), removing them.
	pub fn page_action_take(&mut self, out: &mut [PageAction]) -> usize {
		let take = self.action_count.min(out.len());
		out[..take].copy_from_slice(&self.actions[..take]);
		for i in take..self.action_count {
			self.actions[i - take] = self.actions[i];
		}
		self.action_count -= take;
		take
	}

	/// Take the queued actions for one page window, leaving the others.
	pub fn page_action_take_for(&mut self, id: &str, out: &mut [PageAction]) -> usize {
		let mut taken = 0usize;
		let mut kept = 0usize;
		for i in 0..self.action_count {
			let entry = self.actions[i];
			if entry.id() == id && taken < out.len() {
				out[taken] = entry;
				taken += 1;
			}
			else {
				self.actions[kept] = entry;
				kept += 1;
			}
		}
		self.action_count = kept;
		taken
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn adds_windows_focuses_stacks_and_lays_out_the_coordinator_bar() {
		let mut wm = Wm::new(1920, 1080);
		assert_eq!(wm.active_desk(), 1);
		assert_eq!(wm.add(1, "editor", "Editor"), Ok(0));
		assert!(wm.find(1).unwrap().floating);
		assert!(!wm.find(1).unwrap().mapped);
		assert!(wm.set_mapped(1, true));
		// A page-reported surface and the coordinator bar do not float.
		assert_eq!(wm.add(0, "jawnos-window:42", "Page"), Ok(1));
		assert!(!wm.find(2).unwrap().floating);
		assert!(wm.set_mapped(2, true));
		assert_eq!(wm.add(0, COORDINATOR_APP, "Bar"), Ok(2));
		assert!(wm.set_mapped(3, true));
		assert_eq!(wm.find(3).unwrap().geometry, WmRect::new(0, 1048, 1920, 32));
		// The floating window got the 70% centred default.
		assert_eq!(wm.find(1).unwrap().geometry, WmRect::new(288, 162, 1344, 756));
		// The page surface tiles to the usable area.
		assert_eq!(wm.find(2).unwrap().geometry, WmRect::new(0, 0, 1920, 1080));
		// Focus raises a window and clears every other focus.
		assert!(wm.focus(1));
		assert_eq!(wm.focused().unwrap().id, 1);
		let mut order = [0u32; MAX_PORT_WINDOWS];
		let n = wm.stack_order(&mut order);
		assert_eq!(&order[..n], &[2, 1]);
		// The coordinator bar is the top hit everywhere it covers, and the
		// other windows are hit inside their geometry.
		assert_eq!(wm.at(10, 1060), Some(3));
		assert_eq!(wm.at(300, 170), Some(1));
		assert_eq!(wm.at(10, 10), Some(2));
	}

	#[test]
	fn floating_fullscreen_minimized_and_usable_area() {
		let mut wm = Wm::new(1920, 1080);
		wm.set_usable(WmRect::new(0, 0, 1920, 1048));
		assert_eq!(wm.usable_area(), WmRect::new(0, 0, 1920, 1048));
		assert_eq!(wm.add(1, "app", "Float"), Ok(0));
		assert!(wm.set_mapped(1, true));
		assert_eq!(wm.find(1).unwrap().geometry, WmRect::new(288, 157, 1344, 733));
		assert!(wm.set_geometry(1, WmRect::new(100, 120, 400, 300)));
		assert!(!wm.set_geometry(1, WmRect::new(100, 120, 0, 300)));
		// Fullscreen tiles to the usable area and restores the geometry.
		assert!(wm.toggle_fullscreen(1));
		assert!(wm.find(1).unwrap().fullscreen);
		assert_eq!(wm.find(1).unwrap().geometry, WmRect::new(0, 0, 1920, 1048));
		assert!(wm.toggle_fullscreen(1));
		assert!(!wm.find(1).unwrap().fullscreen);
		assert_eq!(wm.find(1).unwrap().geometry, WmRect::new(100, 120, 400, 300));
		// Toggling floating tiles to usable and restores on the way back.
		assert!(wm.toggle_floating(1));
		assert!(!wm.find(1).unwrap().floating);
		assert_eq!(wm.find(1).unwrap().geometry, WmRect::new(0, 0, 1920, 1048));
		assert!(wm.toggle_floating(1));
		assert_eq!(wm.find(1).unwrap().geometry, WmRect::new(100, 120, 400, 300));
		// Minimising the focused window refocuses the other one.
		assert_eq!(wm.add(2, "other", "Other"), Ok(1));
		assert!(wm.set_mapped(2, true));
		assert!(wm.focus(2));
		assert!(wm.set_minimized(2, true));
		assert_eq!(wm.focused().unwrap().id, 1);
		assert_eq!(wm.at(150, 150), Some(1));
		// The coordinator bar cannot be minimised.
		assert_eq!(wm.add(3, COORDINATOR_APP, "Bar"), Ok(2));
		assert!(!wm.set_minimized(3, true));
		assert!(wm.set_minimized(2, false));
		// Clamping keeps floating windows inside the usable area.
		wm.set_geometry(1, WmRect::new(1800, 1000, 400, 300));
		wm.set_usable(WmRect::new(0, 0, 1920, 1048));
		let g = wm.find(1).unwrap().geometry;
		assert!(g.x + g.w <= 1920 && g.y + g.h <= 1048);
	}

	#[test]
	fn desks_cycle_and_switch() {
		let mut wm = Wm::new(320, 200);
		assert_eq!(wm.add(1, "a", "A"), Ok(0));
		assert!(wm.set_mapped(1, true));
		assert_eq!(wm.add(2, "b", "B"), Ok(1));
		assert!(wm.set_mapped(2, true));
		assert!(wm.focus(1));
		assert!(wm.cycle(1));
		assert_eq!(wm.focused().unwrap().id, 2);
		assert!(wm.cycle(-1));
		assert_eq!(wm.focused().unwrap().id, 1);
		// Desk 2 takes the next window; switching back refocuses desk 1.
		assert!(wm.switch_desk(2));
		assert_eq!(wm.active_desk(), 2);
		assert_eq!(wm.add(3, "c", "C"), Ok(2));
		assert!(wm.set_mapped(3, true));
		assert!(wm.focus(3));
		assert_eq!(wm.find(3).unwrap().desk, 2);
		assert_eq!(wm.at(50, 40), Some(3));
		assert!(!wm.switch_desk(0));
		assert!(!wm.switch_desk(2));
		assert!(wm.switch_desk(1));
		assert_eq!(wm.at(50, 40), Some(1));
		assert_eq!(wm.focus(3), true);
		assert_eq!(wm.active_desk(), 2);
		// A desk with no mapped window leaves nothing focused.
		assert!(wm.switch_desk(3));
		assert!(wm.focused().is_none());
	}

	#[test]
	fn resize_edges_and_at_follow_the_stack() {
		let mut wm = Wm::new(640, 480);
		assert_eq!(wm.add(1, "app", "One"), Ok(0));
		assert!(wm.set_mapped(1, true));
		assert!(wm.set_geometry(1, WmRect::new(100, 100, 200, 150)));
		assert_eq!(wm.add(2, "app", "Two"), Ok(1));
		assert!(wm.set_mapped(2, true));
		assert!(wm.set_geometry(2, WmRect::new(500, 300, 100, 100)));
		assert_eq!(wm.at(150, 150), Some(1));
		assert_eq!(wm.at(450, 250), None);
		assert_eq!(wm.resize_at(101, 101, 4), (Some(1), EDGE_LEFT | EDGE_TOP));
		assert_eq!(wm.resize_at(150, 150, 4), (None, EDGE_NONE));
		assert_eq!(wm.resize_at(99, 150, 4), (Some(1), EDGE_LEFT));
		assert_eq!(wm.resize_at(300, 249, 4), (Some(1), EDGE_RIGHT | EDGE_BOTTOM));
		assert_eq!(wm.resize_at(150, 150, 0), (None, EDGE_NONE));
		// A higher window covering the point hides the lower window's edge.
		assert_eq!(wm.add(3, "app", "Three"), Ok(2));
		assert!(wm.set_mapped(3, true));
		assert!(wm.set_geometry(3, WmRect::new(90, 90, 300, 300)));
		assert_eq!(wm.at(150, 150), Some(3));
		assert_eq!(wm.resize_at(99, 150, 4), (None, EDGE_NONE));
		// Fullscreen windows have no resize edges.
		assert!(wm.toggle_fullscreen(3));
		assert_eq!(wm.resize_at(90, 150, 4), (None, EDGE_NONE));
	}

	#[test]
	fn page_windows_actions_and_occlusion() {
		let mut wm = Wm::new(800, 600);
		assert_eq!(wm.add(1, "native", "Native"), Ok(0));
		assert!(wm.set_mapped(1, true));
		let row = PageWindow::new("pg-1", "jawnos-window:pg-1", "Page One", WmRect::new(0, 0, 800, 600), 1, 10);
		assert_eq!(wm.page_set(row), Ok(0));
		let mut row2 = PageWindow::new("pg-1", "jawnos-window:pg-1", "Page One v2", WmRect::new(0, 0, 800, 600), 1, 10);
		row2.visible = true;
		assert_eq!(wm.page_set(row2), Ok(0));
		assert_eq!(wm.page_count(), 1);
		assert_eq!(wm.page_find("pg-1").unwrap().title(), "Page One v2");
		assert!(wm.page_set_surface("pg-1", true));
		assert!(wm.page_focus("pg-1"));
		assert!(wm.focused().is_none());
		assert!(wm.page_at(0).unwrap().focused);
		// The combined stack is bottom to top; the page covers the native window.
		let mut rows = [StackRow {
			page: false,
			window_id: 0,
			page_index: 0,
			stack: 0,
			occluded: false,
			geometry: WmRect::new(0, 0, 0, 0),
			visible: false,
		}; 8];
		let n = wm.stack_rows(&mut rows);
		assert_eq!(n, 2);
		assert_eq!(rows[0].window_id, 1);
		assert!(rows[0].occluded);
		assert!(rows[1].page);
		assert_eq!(rows[1].page_index, 0);
		assert!(!rows[1].occluded);
		// Hiding the focused page row and settling refocuses the native row.
		let hidden = PageWindow::new("pg-1", "jawnos-window:pg-1", "Page One v2", WmRect::new(0, 0, 800, 600), 1, 10);
		let mut hidden = hidden;
		hidden.surface = true;
		hidden.visible = false;
		assert_eq!(wm.page_set(hidden), Ok(0));
		wm.page_settle_focus();
		assert_eq!(wm.focused().unwrap().id, 1);
		// Actions queue FIFO and can be drained per page id.
		assert_eq!(wm.page_action_add("pg-1", PageActionKind::Close), Ok(0));
		assert_eq!(wm.page_action_add("pg-1", PageActionKind::Minimize), Ok(1));
		assert_eq!(wm.page_action_add("pg-2", PageActionKind::Fullscreen), Ok(2));
		let mut out = [EMPTY_ACTION; 4];
		assert_eq!(wm.page_action_take_for("pg-1", &mut out), 2);
		assert_eq!(out[0].action, PageActionKind::Close);
		assert_eq!(out[0].id(), "pg-1");
		assert_eq!(out[1].action, PageActionKind::Minimize);
		assert_eq!(wm.page_action_take(&mut out), 1);
		assert_eq!(out[0].id(), "pg-2");
		assert_eq!(out[0].action, PageActionKind::Fullscreen);
		assert_eq!(wm.page_action_take(&mut out), 0);
		assert_eq!(PageActionKind::Close.as_str(), "close");
		assert_eq!(PageActionKind::parse("minimize"), Some(PageActionKind::Minimize));
		assert_eq!(PageActionKind::parse("bogus"), None);
		// Page app ids and the surface prefix.
		assert_eq!(page_surface_id("jawnos-window:42"), Some("42"));
		assert_eq!(page_surface_id("firefox"), None);
		assert!(is_page_app("jawnos-window:x"));
		assert!(is_coordinator_app(COORDINATOR_APP));
		wm.page_clear();
		assert_eq!(wm.page_count(), 0);
		assert!(wm.page_find("pg-1").is_none());
	}

	#[test]
	fn bounds_and_refusals() {
		let mut wm = Wm::new(320, 200);
		for i in 0..MAX_PORT_WINDOWS {
			assert_eq!(wm.add(i as u32 + 1, "app", "W"), Ok(i));
		}
		assert_eq!(wm.add(100, "app", "W"), Err(WmError::WindowTableFull));
		let mut dup = Wm::new(320, 200);
		assert_eq!(dup.add(5, "app", "W"), Ok(0));
		assert_eq!(dup.add(5, "app", "W"), Err(WmError::DuplicateWindowId));
		assert_eq!(dup.add(0, "app", "Auto"), Ok(1));
		assert_eq!(dup.find(6).unwrap().id, 6);
		assert!(!dup.set_geometry(1, WmRect::new(0, 0, 0, 10)));
		assert!(!dup.set_geometry(99, WmRect::new(0, 0, 10, 10)));
		let page = PageWindow::new("p", "jawnos-window:p", "P", WmRect::new(0, 0, 10, 10), 1, 1);
		assert_eq!(dup.page_set(page), Ok(0));
		assert_eq!(dup.add(7, "jawnos-window:7", "Page"), Ok(2));
		assert!(!dup.set_geometry(7, WmRect::new(0, 0, 10, 10)));
		assert!(!dup.toggle_fullscreen(7));
		assert_eq!(dup.add(8, COORDINATOR_APP, "Bar"), Ok(3));
		assert!(!dup.toggle_floating(8));
		assert!(!dup.set_geometry(8, WmRect::new(0, 0, 10, 10)));
		assert_eq!(dup.add(9, "jawnos-window:9", "Page2"), Ok(4));
		assert!(!dup.toggle_floating(9));
		// Removing or unmapping the focused window refocuses another.
		let mut one = Wm::new(320, 200);
		assert_eq!(one.add(1, "a", "A"), Ok(0));
		assert!(one.set_mapped(1, true));
		assert_eq!(one.add(2, "b", "B"), Ok(1));
		assert!(one.set_mapped(2, true));
		assert!(one.focus(2));
		assert!(one.remove(2));
		assert_eq!(one.window_count(), 1);
		assert_eq!(one.focused().unwrap().id, 1);
		assert!(one.set_mapped(1, false));
		assert!(one.focused().is_none());
		// Bounded page and action tables.
		let mut full = Wm::new(320, 200);
		for i in 0..MAX_PAGE_WINDOWS {
			let id = format!("page-{}", i);
			let row = PageWindow::new(&id, "jawnos-window:x", "P", WmRect::new(0, 0, 10, 10), 1, i as u64);
			assert!(full.page_set(row).is_ok());
		}
		let over = PageWindow::new("page-over", "jawnos-window:x", "P", WmRect::new(0, 0, 10, 10), 1, 99);
		assert_eq!(full.page_set(over), Err(WmError::PageTableFull));
		let mut actions = Wm::new(320, 200);
		for _ in 0..MAX_PAGE_ACTIONS {
			assert!(actions.page_action_add("pg", PageActionKind::Close).is_ok());
		}
		assert_eq!(actions.page_action_add("pg", PageActionKind::Close), Err(WmError::ActionTableFull));
	}
}
