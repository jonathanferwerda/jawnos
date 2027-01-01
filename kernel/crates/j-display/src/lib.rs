//! J display helpers (`docs/j-kernel.md` parallel slice 5a).
//!
//! No_std, no-dependency and allocation-free:
//!
//! - [`parse_edid`] reads a 128-byte EDID base block: header, manufacturer and
//!   product, established timings, standard timing entries and detailed timing
//!   descriptors, producing a bounded [`ModeList`] whose first detailed timing
//!   descriptor is marked preferred. Bad header/checksum, truncation and
//!   zero/out-of-range timing are refused with a bounded [`DisplayError`].
//! - [`DamageRegion`] is a bounded rectangle list for page-flip/damage
//!   reporting: add with coalescing of overlapping or adjacent rectangles,
//!   clamp to a screen extent, count and clear.
#![cfg_attr(not(test), no_std)]

/// EDID base block length in bytes.
pub const EDID_BLOCK_LEN: usize = 128;
/// Maximum modes the parser returns (established + standard + detailed).
pub const MAX_MODES: usize = 32;
/// Maximum rectangles in a damage region.
pub const MAX_DAMAGE_RECTS: usize = 16;

/// Smallest timing the parser accepts as a real mode.
pub const MIN_MODE_DIMENSION: u16 = 16;

/// Bounded display-helper error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DisplayError {
	/// The EDID block is shorter than the 128-byte base block.
	Truncated,
	/// The EDID header bytes or block checksum are wrong.
	BadHeader,
	/// A detailed timing descriptor has a zero active dimension or blanking.
	ZeroTiming,
	/// A timing is outside the accepted range (too small a mode or zero refresh).
	OutOfRange,
	/// The bounded mode or rectangle list is full.
	Full,
	/// No mode in the list matches the requested active width and height.
	ModeUnavailable,
	/// A scanout or back buffer is smaller than the surface needs.
	BufferTooSmall,
	/// A cursor image has zero, oversize or mismatched pixels.
	BadCursor,
}

/// One display mode: active pixels, refresh rate in millihertz and whether it
/// is the preferred (first detailed timing) mode.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Mode {
	/// Active width in pixels.
	pub width: u16,
	/// Active height in lines.
	pub height: u16,
	/// Refresh rate in millihertz (60 Hz = 60_000 mHz).
	pub refresh_mhz: u32,
	/// True for the EDID's preferred (first detailed timing) mode.
	pub preferred: bool,
}

impl Mode {
	/// A mode with no timing yet.
	pub const fn empty() -> Mode {
		Mode { width: 0, height: 0, refresh_mhz: 0, preferred: false }
	}
}

/// A bounded list of display modes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ModeList {
	modes: [Mode; MAX_MODES],
	len: usize,
}

impl ModeList {
	/// An empty mode list.
	pub const fn new() -> ModeList {
		ModeList { modes: [Mode::empty(); MAX_MODES], len: 0 }
	}

	/// Number of modes.
	pub fn len(&self) -> usize {
		self.len
	}

	/// True when no mode was parsed.
	pub fn is_empty(&self) -> bool {
		self.len == 0
	}

	/// The modes in parse order (established, standard, detailed).
	pub fn as_slice(&self) -> &[Mode] {
		&self.modes[..self.len]
	}

	/// One mode by index.
	pub fn get(&self, index: usize) -> Option<&Mode> {
		if index < self.len {
			Some(&self.modes[index])
		}
		else {
			None
		}
	}

	/// The preferred mode, when one was marked.
	pub fn preferred(&self) -> Option<&Mode> {
		let mut i = 0;
		while i < self.len {
			if self.modes[i].preferred {
				return Some(&self.modes[i]);
			}
			i += 1;
		}
		None
	}

	fn push(&mut self, mode: Mode) -> Result<(), DisplayError> {
		if mode.width < MIN_MODE_DIMENSION || mode.height < MIN_MODE_DIMENSION || mode.refresh_mhz == 0 {
			return Err(DisplayError::OutOfRange);
		}
		if self.len >= MAX_MODES {
			return Err(DisplayError::Full);
		}
		self.modes[self.len] = mode;
		self.len += 1;
		Ok(())
	}
}

/// The parsed EDID base block.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EdidInfo {
	/// Manufacturer ID as the raw two bytes (5-bit letters packed).
	pub manufacturer: u16,
	/// Product code (little-endian in the block).
	pub product_code: u16,
	/// Serial number (little-endian in the block).
	pub serial: u32,
	/// EDID version.
	pub version: u8,
	/// EDID revision.
	pub revision: u8,
	/// Every parsed mode, bounded by [`MAX_MODES`].
	pub modes: ModeList,
}

impl EdidInfo {
	/// The manufacturer ID as three ASCII letters, when each 5-bit field is a
	/// valid letter (1 = A .. 26 = Z).
	pub fn manufacturer_chars(&self) -> Option<[u8; 3]> {
		let m = self.manufacturer;
		let a = ((m >> 10) & 0x1F) as u8;
		let b = ((m >> 5) & 0x1F) as u8;
		let c = (m & 0x1F) as u8;
		if (1..=26).contains(&a) && (1..=26).contains(&b) && (1..=26).contains(&c) {
			Some([b'A' + a - 1, b'A' + b - 1, b'A' + c - 1])
		}
		else {
			None
		}
	}
}

fn le16(bytes: &[u8]) -> u16 {
	(bytes[0] as u16) | ((bytes[1] as u16) << 8)
}

fn le32(bytes: &[u8]) -> u32 {
	(bytes[0] as u32)
		| ((bytes[1] as u32) << 8)
		| ((bytes[2] as u32) << 16)
		| ((bytes[3] as u32) << 24)
}

fn be16(bytes: &[u8]) -> u16 {
	((bytes[0] as u16) << 8) | bytes[1] as u16
}

/// Parse a 128-byte EDID base block into a bounded mode list.
///
/// Refuses a short block (`Truncated`), a bad header or checksum
/// (`BadHeader`), a detailed timing descriptor with a zero active dimension or
/// zero blanking (`ZeroTiming`), a timing below [`MIN_MODE_DIMENSION`] or a
/// zero refresh (`OutOfRange`) and a mode list above [`MAX_MODES`] (`Full`).
pub fn parse_edid(block: &[u8]) -> Result<EdidInfo, DisplayError> {
	if block.len() < EDID_BLOCK_LEN {
		return Err(DisplayError::Truncated);
	}
	let block = &block[..EDID_BLOCK_LEN];
	let header = [0x00u8, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00];
	if block[..8] != header {
		return Err(DisplayError::BadHeader);
	}
	// The 128-byte block's checksum byte makes the byte sum 0 mod 256.
	let mut sum: u8 = 0;
	let mut i = 0;
	while i < EDID_BLOCK_LEN {
		sum = sum.wrapping_add(block[i]);
		i += 1;
	}
	if sum != 0 {
		return Err(DisplayError::BadHeader);
	}

	let mut modes = ModeList::new();

	// Established timings: byte 35 (0x23), byte 36 (0x24), byte 37 (0x25).
	let established: [(u8, usize, u8, u16, u16, u32); 17] = [
		(35, 7, 0x23, 720, 400, 70_000),
		(35, 6, 0x23, 720, 400, 88_000),
		(35, 5, 0x23, 640, 480, 60_000),
		(35, 4, 0x23, 640, 480, 67_000),
		(35, 3, 0x23, 640, 480, 72_000),
		(35, 2, 0x23, 640, 480, 75_000),
		(35, 1, 0x23, 800, 600, 56_000),
		(35, 0, 0x23, 800, 600, 60_000),
		(36, 7, 0x24, 800, 600, 72_000),
		(36, 6, 0x24, 800, 600, 75_000),
		(36, 5, 0x24, 832, 624, 75_000),
		(36, 4, 0x24, 1024, 768, 87_000),
		(36, 3, 0x24, 1024, 768, 60_000),
		(36, 2, 0x24, 1024, 768, 70_000),
		(36, 1, 0x24, 1024, 768, 75_000),
		(36, 0, 0x24, 1280, 1024, 75_000),
		(37, 7, 0x25, 1152, 870, 75_000),
	];
	let mut e = 0;
	while e < established.len() {
		let (byte_index, bit, _marker, width, height, refresh_mhz) = established[e];
		if block[byte_index as usize] & (1 << bit) != 0 {
			modes.push(Mode { width, height, refresh_mhz, preferred: false })?;
		}
		e += 1;
	}

	// Standard timing entries: 8 entries of 2 bytes at 38..54 (0x26..0x36).
	let mut entry = 0;
	while entry < 8 {
		let at = 38 + entry * 2;
		let b0 = block[at];
		let b1 = block[at + 1];
		entry += 1;
		// 0x01 0x01 marks an unused entry; some blocks zero it instead.
		if (b0 == 0x01 && b1 == 0x01) || (b0 == 0x00 && b1 == 0x00) {
			continue;
		}
		let width = (b0 as u16 + 31) * 8;
		let aspect = b1 >> 6;
		let height = match aspect {
			0 => width * 10 / 16,
			1 => width * 3 / 4,
			2 => width * 4 / 5,
			_ => width * 9 / 16,
		};
		let refresh_hz = (b1 & 0x3F) as u32 + 60;
		modes.push(Mode { width, height, refresh_mhz: refresh_hz * 1000, preferred: false })?;
	}

	// Detailed timing descriptors: 4 descriptors of 18 bytes at 54..126.
	let mut slot = 0;
	let mut preferred_taken = false;
	while slot < 4 {
		let at = 54 + slot * 18;
		let descriptor = &block[at..at + 18];
		slot += 1;
		let pixel_clock = le16(&descriptor[0..2]);
		if pixel_clock == 0 {
			// A monitor descriptor (or an unused slot), not a timing.
			continue;
		}
		let h_active = descriptor[2] as u16 | (((descriptor[4] & 0xF0) as u16) << 4);
		let h_blank = descriptor[3] as u16 | (((descriptor[4] & 0x0F) as u16) << 8);
		let v_active = descriptor[5] as u16 | (((descriptor[7] & 0xF0) as u16) << 4);
		let v_blank = descriptor[6] as u16 | (((descriptor[7] & 0x0F) as u16) << 8);
		if h_active == 0 || v_active == 0 {
			return Err(DisplayError::ZeroTiming);
		}
		if h_blank == 0 || v_blank == 0 {
			return Err(DisplayError::ZeroTiming);
		}
		if h_active < MIN_MODE_DIMENSION || v_active < MIN_MODE_DIMENSION {
			return Err(DisplayError::OutOfRange);
		}
		let h_total = h_active as u64 + h_blank as u64;
		let v_total = v_active as u64 + v_blank as u64;
		// Pixel clock is in 10 kHz units: Hz = pixel_clock * 10_000.
		// Refresh mHz = Hz * 1000 / (h_total * v_total).
		let refresh_mhz_64 = (pixel_clock as u64) * 10_000_000 / (h_total * v_total);
		if refresh_mhz_64 == 0 || refresh_mhz_64 > u32::MAX as u64 {
			return Err(DisplayError::OutOfRange);
		}
		let preferred = !preferred_taken;
		if preferred {
			preferred_taken = true;
		}
		modes.push(Mode {
			width: h_active,
			height: v_active,
			refresh_mhz: refresh_mhz_64 as u32,
			preferred,
		})?;
	}

	Ok(EdidInfo {
		manufacturer: be16(&block[8..10]),
		product_code: le16(&block[10..12]),
		serial: le32(&block[12..16]),
		version: block[18],
		revision: block[19],
		modes,
	})
}

/// A damage rectangle: top-left origin and size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rect {
	/// Left edge.
	pub x: u32,
	/// Top edge.
	pub y: u32,
	/// Width.
	pub w: u32,
	/// Height.
	pub h: u32,
}

impl Rect {
	/// A rectangle at (`x`, `y`) with size `w` × `h`.
	pub const fn new(x: u32, y: u32, w: u32, h: u32) -> Rect {
		Rect { x, y, w, h }
	}

	/// True when the rectangle has no area.
	pub fn is_empty(&self) -> bool {
		self.w == 0 || self.h == 0
	}

	/// Right edge (exclusive).
	pub fn right(&self) -> u32 {
		self.x.saturating_add(self.w)
	}

	/// Bottom edge (exclusive).
	pub fn bottom(&self) -> u32 {
		self.y.saturating_add(self.h)
	}

	/// True when the two rectangles overlap with positive area.
	pub fn intersects(&self, other: &Rect) -> bool {
		if self.is_empty() || other.is_empty() {
			return false;
		}
		self.x < other.right() && other.x < self.right() && self.y < other.bottom() && other.y < self.bottom()
	}

	/// True when the two rectangles overlap or share an edge (so a coalesced
	/// rect is a clean bounding box).
	pub fn touches(&self, other: &Rect) -> bool {
		if self.is_empty() || other.is_empty() {
			return false;
		}
		self.x <= other.right() && other.x <= self.right() && self.y <= other.bottom() && other.y <= self.bottom()
	}

	/// The bounding box of the two rectangles.
	pub fn union(&self, other: &Rect) -> Rect {
		let x = self.x.min(other.x);
		let y = self.y.min(other.y);
		let right = self.right().max(other.right());
		let bottom = self.bottom().max(other.bottom());
		Rect { x, y, w: right.saturating_sub(x), h: bottom.saturating_sub(y) }
	}

	/// The overlap with `other`, if it has positive area.
	pub fn intersect(&self, other: &Rect) -> Option<Rect> {
		let x = self.x.max(other.x);
		let y = self.y.max(other.y);
		let right = self.right().min(other.right());
		let bottom = self.bottom().min(other.bottom());
		if right <= x || bottom <= y {
			None
		}
		else {
			Some(Rect { x, y, w: right - x, h: bottom - y })
		}
	}
}

/// A bounded list of damage rectangles, coalescing overlapping or adjacent
/// rects and clamping to a screen extent.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DamageRegion {
	rects: [Rect; MAX_DAMAGE_RECTS],
	len: usize,
}

impl DamageRegion {
	/// An empty damage region.
	pub const fn new() -> DamageRegion {
		DamageRegion { rects: [Rect { x: 0, y: 0, w: 0, h: 0 }; MAX_DAMAGE_RECTS], len: 0 }
	}

	/// Number of damage rectangles.
	pub fn len(&self) -> usize {
		self.len
	}

	/// True when nothing is damaged.
	pub fn is_empty(&self) -> bool {
		self.len == 0
	}

	/// The damage rectangles.
	pub fn rects(&self) -> &[Rect] {
		&self.rects[..self.len]
	}

	/// Forget every damage rectangle.
	pub fn clear(&mut self) {
		self.len = 0;
	}

	/// Add a damage rectangle, merging it with every rectangle it overlaps or
	/// touches (repeating until the merged rectangle touches nothing else).
	/// An empty rectangle is ignored; a full list refuses with `Full`.
	pub fn add(&mut self, rect: Rect) -> Result<(), DisplayError> {
		if rect.is_empty() {
			return Ok(());
		}
		let mut merged = rect;
		let mut i = 0;
		while i < self.len {
			if merged.touches(&self.rects[i]) {
				merged = merged.union(&self.rects[i]);
				// Remove by shifting the tail down and stay on the same index
				// so the enlarged rect can merge with further entries.
				let mut j = i;
				while j + 1 < self.len {
					self.rects[j] = self.rects[j + 1];
					j += 1;
				}
				self.len -= 1;
			}
			else {
				i += 1;
			}
		}
		if self.len >= MAX_DAMAGE_RECTS {
			return Err(DisplayError::Full);
		}
		self.rects[self.len] = merged;
		self.len += 1;
		Ok(())
	}

	/// Add a damage rectangle clamped to the screen `extent`. A rectangle that
	/// lies entirely outside the extent is ignored.
	pub fn add_clamped(&mut self, rect: Rect, extent: Rect) -> Result<(), DisplayError> {
		match rect.intersect(&extent) {
			Some(clamped) => self.add(clamped),
			None => Ok(()),
		}
	}

	/// Clamp every rectangle to the screen `extent`, dropping the ones that
	/// leave the screen, then coalesce the survivors.
	pub fn clamp_all(&mut self, extent: Rect) {
		let mut out = DamageRegion::new();
		let mut i = 0;
		while i < self.len {
			if let Some(clamped) = self.rects[i].intersect(&extent) {
				// Capacity cannot be exceeded: each input rect yields at most
				// one output rect and merging only lowers the count.
				let _ = out.add(clamped);
			}
			i += 1;
		}
		*self = out;
	}

	/// Coalesce overlapping or adjacent rectangles in place.
	pub fn coalesce(&mut self) {
		let mut out = DamageRegion::new();
		let mut i = 0;
		while i < self.len {
			let _ = out.add(self.rects[i]);
			i += 1;
		}
		*self = out;
	}
}

impl Default for DamageRegion {
	fn default() -> DamageRegion {
		DamageRegion::new()
	}
}

/// Encode a three-letter manufacturer code into the EDID 5-bit packing.
pub fn encode_manufacturer(code: [u8; 3]) -> u16 {
	let a = (code[0].saturating_sub(b'A') + 1) as u16;
	let b = (code[1].saturating_sub(b'A') + 1) as u16;
	let c = (code[2].saturating_sub(b'A') + 1) as u16;
	(a << 10) | (b << 5) | c
}

// ---------------------------------------------------------------------------
// Slice 5: framebuffer surface, mode setting, page flip and software cursor.
// ---------------------------------------------------------------------------

/// Largest framebuffer width or height the surface accepts.
pub const MAX_FB_DIMENSION: u16 = 4096;
/// Largest software cursor width or height in pixels.
pub const MAX_CURSOR_DIMENSION: u16 = 32;
/// Pixel slots in one cursor image (`MAX_CURSOR_DIMENSION` squared).
pub const MAX_CURSOR_PIXELS: usize = (MAX_CURSOR_DIMENSION as usize) * (MAX_CURSOR_DIMENSION as usize);
/// Cursor image pixel that leaves the pixel underneath untouched.
pub const CURSOR_TRANSPARENT: u32 = 0;

/// Scanout pixel byte order as the firmware (GOP) programmed it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PixelFormat {
	/// Bytes B, G, R, X: a `0x00RRGGBB` colour is stored directly.
	Bgrx8888,
	/// Bytes R, G, B, X: red and blue are swapped relative to `0x00RRGGBB`.
	Rgbx8888,
}

impl PixelFormat {
	/// Stable short name for kernel log lines and tests.
	pub fn name(self) -> &'static str {
		match self {
			PixelFormat::Bgrx8888 => "bgrx8888",
			PixelFormat::Rgbx8888 => "rgbx8888",
		}
	}

	/// Encode a `0x00RRGGBB` colour into one 32-bit scanout pixel.
	pub fn encode(self, rgb: u32) -> u32 {
		match self {
			PixelFormat::Bgrx8888 => rgb & 0x00FF_FFFF,
			PixelFormat::Rgbx8888 => ((rgb & 0xFF) << 16) | (rgb & 0xFF00) | ((rgb >> 16) & 0xFF),
		}
	}

	/// Decode a scanout pixel back into a `0x00RRGGBB` colour.
	pub fn decode(self, pixel: u32) -> u32 {
		self.encode(pixel)
	}

	/// Map the UEFI GOP `EFI_GRAPHICS_PIXEL_FORMAT` value (0 RGBX, 1 BGRX).
	pub fn from_gop(format: u32) -> Option<PixelFormat> {
		match format {
			0 => Some(PixelFormat::Rgbx8888),
			1 => Some(PixelFormat::Bgrx8888),
			_ => None,
		}
	}
}

/// One scanout surface: active pixels, row pitch in pixels and byte order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Surface {
	/// Active width in pixels.
	pub width: u16,
	/// Active height in pixels.
	pub height: u16,
	/// Pixels per scanline (>= width).
	pub stride: u32,
	/// Scanout byte order.
	pub format: PixelFormat,
}

impl Surface {
	/// Validate and build a surface.
	pub fn new(width: u16, height: u16, stride: u32, format: PixelFormat) -> Result<Surface, DisplayError> {
		if width < MIN_MODE_DIMENSION
			|| height < MIN_MODE_DIMENSION
			|| width > MAX_FB_DIMENSION
			|| height > MAX_FB_DIMENSION
		{
			return Err(DisplayError::OutOfRange);
		}
		if stride < width as u32 || stride > MAX_FB_DIMENSION as u32 {
			return Err(DisplayError::OutOfRange);
		}
		Ok(Surface { width, height, stride, format })
	}

	/// The screen extent rectangle.
	pub fn extent(&self) -> Rect {
		Rect::new(0, 0, self.width as u32, self.height as u32)
	}

	/// 32-bit pixels one full buffer of this surface needs.
	pub fn pixels(&self) -> usize {
		(self.stride as usize).saturating_mul(self.height as usize)
	}

	/// Bytes one full buffer of this surface needs.
	pub fn bytes(&self) -> usize {
		self.pixels().saturating_mul(4)
	}

	/// Encode a `0x00RRGGBB` colour in this surface's byte order.
	pub fn encode(&self, rgb: u32) -> u32 {
		self.format.encode(rgb)
	}
}

/// Pick the first mode in `available` whose active size is `width` x `height`.
pub fn choose_mode(available: &ModeList, width: u16, height: u16) -> Result<Mode, DisplayError> {
	for mode in available.as_slice() {
		if mode.width == width && mode.height == height {
			return Ok(*mode);
		}
	}
	Err(DisplayError::ModeUnavailable)
}

/// Whether `mode` fits inside `surface`.
pub fn mode_fits(surface: &Surface, mode: &Mode) -> bool {
	mode.width >= MIN_MODE_DIMENSION && mode.height >= MIN_MODE_DIMENSION
		&& mode.width <= surface.width && mode.height <= surface.height
}

/// Present the damaged rectangles of `src` (the back buffer) onto `dst` (the
/// scanout): only pixels inside the clipped damage are copied. Both buffers
/// must hold `surface.pixels()` 32-bit pixels. Returns the pixels copied.
pub fn flip(
	dst: &mut [u32],
	src: &[u32],
	surface: &Surface,
	damage: &DamageRegion,
) -> Result<u32, DisplayError> {
	if src.len() < surface.pixels() || dst.len() < surface.pixels() {
		return Err(DisplayError::BufferTooSmall);
	}
	let extent = surface.extent();
	let mut copied = 0u32;
	for rect in damage.rects() {
		let Some(r) = rect.intersect(&extent) else { continue };
		for y in r.y..r.bottom() {
			let start = (y as usize) * (surface.stride as usize) + r.x as usize;
			let len = r.w as usize;
			if start + len > dst.len() || start + len > src.len() {
				return Err(DisplayError::BufferTooSmall);
			}
				dst[start..start + len].copy_from_slice(&src[start..start + len]);
		}
		copied = copied.saturating_add(r.w.saturating_mul(r.h));
	}
	Ok(copied)
}

/// A software cursor the display mechanism composites after a page flip:
/// the kernel owns its position, image and the saved pixels underneath.
#[derive(Clone, Copy)]
pub struct Cursor {
	x: i32,
	y: i32,
	width: u16,
	height: u16,
	visible: bool,
	pixels: [u32; MAX_CURSOR_PIXELS],
	saved: [u32; MAX_CURSOR_PIXELS],
	saved_rect: Rect,
	saved_valid: bool,
}

impl Cursor {
	/// An empty, hidden cursor.
	pub const fn new() -> Cursor {
		Cursor {
			x: 0,
			y: 0,
			width: 0,
			height: 0,
			visible: false,
			pixels: [0; MAX_CURSOR_PIXELS],
			saved: [0; MAX_CURSOR_PIXELS],
			saved_rect: Rect::new(0, 0, 0, 0),
			saved_valid: false,
		}
	}

	/// Set the cursor image (`0x00RRGGBB` pixels, `CURSOR_TRANSPARENT` leaves
	/// the scanout untouched). A zero size hides the cursor.
	pub fn set_image(&mut self, width: u16, height: u16, pixels: &[u32]) -> Result<(), DisplayError> {
		if width == 0 || height == 0 {
			self.width = 0;
			self.height = 0;
			self.visible = false;
			self.saved_valid = false;
			return Ok(());
		}
		if width > MAX_CURSOR_DIMENSION || height > MAX_CURSOR_DIMENSION {
			return Err(DisplayError::BadCursor);
		}
		if pixels.len() != (width as usize) * (height as usize) {
			return Err(DisplayError::BadCursor);
		}
		self.width = width;
		self.height = height;
		self.pixels[..pixels.len()].copy_from_slice(pixels);
		self.visible = true;
		self.saved_valid = false;
		Ok(())
	}

	/// Move the cursor hotspot.
	pub fn set_position(&mut self, x: i32, y: i32) {
		self.x = x;
		self.y = y;
	}

	/// Current hotspot.
	pub fn position(&self) -> (i32, i32) {
		(self.x, self.y)
	}

	/// Show or hide the cursor.
	pub fn set_visible(&mut self, visible: bool) {
		self.visible = visible;
	}

	/// Whether the cursor would draw pixels.
	pub fn is_visible(&self) -> bool {
		self.visible && self.width > 0 && self.height > 0
	}

	/// Cursor image size in pixels (0, 0 when hidden).
	pub fn size(&self) -> (u16, u16) {
		(self.width, self.height)
	}

	/// The rectangle the cursor covers on `surface`, clamped to the screen.
	pub fn rect(&self, surface: &Surface) -> Rect {
		if !self.is_visible() {
			return Rect::new(0, 0, 0, 0);
		}
		let x = self.x.max(0) as u32;
		let y = self.y.max(0) as u32;
		let x1 = (self.x + self.width as i32).clamp(0, surface.width as i32) as u32;
		let y1 = (self.y + self.height as i32).clamp(0, surface.height as i32) as u32;
		if x1 <= x || y1 <= y {
			return Rect::new(0, 0, 0, 0);
		}
		Rect::new(x, y, x1 - x, y1 - y)
	}

	/// Restore the pixels saved under the last composed cursor. Returns the
	/// restored rectangle, if any.
	pub fn restore(&mut self, scanout: &mut [u32], surface: &Surface) -> Option<Rect> {
		let rect = self.saved_rect;
		if !self.saved_valid || scanout.len() < surface.pixels() || rect.is_empty() {
			self.saved_valid = false;
			return None;
		}
		let rw = rect.w as usize;
		for ry in rect.y..rect.bottom() {
			let start = (ry as usize) * (surface.stride as usize) + rect.x as usize;
			for rx in rect.x..rect.right() {
				let idx = ((ry - rect.y) as usize) * rw + (rx - rect.x) as usize;
				let off = start + (rx - rect.x) as usize;
				if off < scanout.len() && idx < MAX_CURSOR_PIXELS {
					scanout[off] = self.saved[idx];
				}
			}
		}
		self.saved_valid = false;
		Some(rect)
	}

	/// Restore the previous cursor image and draw the cursor at its position.
	/// Returns the rectangle now covered, if any.
	pub fn compose(&mut self, scanout: &mut [u32], surface: &Surface) -> Result<Option<Rect>, DisplayError> {
		if scanout.len() < surface.pixels() {
			return Err(DisplayError::BufferTooSmall);
		}
		let _ = self.restore(scanout, surface);
		let rect = self.rect(surface);
		if rect.is_empty() {
			return Ok(None);
		}
		let w = self.width as usize;
		let rw = rect.w as usize;
		for sy in 0..self.height as usize {
			let py = self.y + sy as i32;
			if py < 0 || py >= surface.height as i32 {
				continue;
			}
			for sx in 0..w {
				let px = self.x + sx as i32;
				if px < 0 || px >= surface.width as i32 {
					continue;
				}
				let colour = self.pixels[sy * w + sx];
				let off = (py as usize) * (surface.stride as usize) + px as usize;
				let idx = ((py as u32 - rect.y) as usize) * rw + (px as u32 - rect.x) as usize;
				if off >= scanout.len() || idx >= MAX_CURSOR_PIXELS {
					continue;
				}
				self.saved[idx] = scanout[off];
				if colour != CURSOR_TRANSPARENT {
					scanout[off] = surface.format.encode(colour);
				}
			}
		}
		self.saved_rect = rect;
		self.saved_valid = true;
		Ok(Some(rect))
	}
}

impl Default for Cursor {
	fn default() -> Cursor {
		Cursor::new()
	}
}

/// Present a frame: restore the old cursor, flip the damaged rectangles of the
/// back buffer onto the scanout, then composite the cursor. Returns the
/// number of pixels copied by the flip.
pub fn present(
	dst: &mut [u32],
	src: &[u32],
	surface: &Surface,
	damage: &DamageRegion,
	cursor: &mut Cursor,
) -> Result<u32, DisplayError> {
	let _ = cursor.restore(dst, surface);
	let copied = flip(dst, src, surface, damage)?;
	let _ = cursor.compose(dst, surface)?;
	Ok(copied)
}

#[cfg(test)]
mod tests {
	use super::*;

	/// Build a fresh 128-byte EDID block: valid header, checksum, JWN
	/// manufacturer, product 0x1234, version 1.3.
	pub(super) fn edid_base() -> [u8; EDID_BLOCK_LEN] {
		let mut block = [0u8; EDID_BLOCK_LEN];
		block[0..8].copy_from_slice(&[0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]);
		let m = encode_manufacturer(*b"JWN");
		block[8] = (m >> 8) as u8;
		block[9] = m as u8;
		block[10] = 0x34;
		block[11] = 0x12;
		block[12] = 0x78;
		block[13] = 0x56;
		block[14] = 0x34;
		block[15] = 0x12;
		block[18] = 1;
		block[19] = 3;
		// Every standard timing slot unused.
		for slot in 0..8 {
			block[38 + slot * 2] = 0x01;
			block[38 + slot * 2 + 1] = 0x01;
		}
		block
	}

	pub(super) fn fix_checksum(block: &mut [u8; EDID_BLOCK_LEN]) {
		block[127] = 0;
		let mut sum: u8 = 0;
		for byte in block[..127].iter() {
			sum = sum.wrapping_add(*byte);
		}
		block[127] = 0u8.wrapping_sub(sum);
	}

	/// Write a 1920x1080@60 detailed timing descriptor at `slot` (0..4).
	pub(super) fn put_1080p_dtd(block: &mut [u8; EDID_BLOCK_LEN], slot: usize) {
		let at = 54 + slot * 18;
		let d = &mut block[at..at + 18];
		d[0] = 0x02;
		d[1] = 0x3A; // pixel clock 14850 * 10 kHz = 148.5 MHz
		d[2] = 0x80; // h active low 1920 = 0x780
		d[3] = 0x18; // h blank low 280 = 0x118
		d[4] = 0x71; // h active high 7, h blank high 1
		d[5] = 0x38; // v active low 1080 = 0x438
		d[6] = 0x2D; // v blank low 45 = 0x02D
		d[7] = 0x40; // v active high 4, v blank high 0
		d[8] = 0x58;
		d[9] = 0x2D;
		d[10] = 0x10;
		d[11] = 0x00;
		d[12] = 0x78;
		d[13] = 0x20;
		d[14] = 0x00;
		d[15] = 0x00;
		d[16] = 0x00;
		d[17] = 0x1E;
	}

	#[test]
	fn good_1080p_preferred_mode_parses() {
		let mut block = edid_base();
		put_1080p_dtd(&mut block, 0);
		fix_checksum(&mut block);
		let info = parse_edid(&block).unwrap();
		assert_eq!(info.manufacturer_chars(), Some(*b"JWN"));
		assert_eq!(info.product_code, 0x1234);
		assert_eq!(info.serial, 0x12345678);
		assert_eq!(info.version, 1);
		assert_eq!(info.revision, 3);
		assert_eq!(info.modes.len(), 1);
		let mode = info.modes.preferred().unwrap();
		assert_eq!(mode.width, 1920);
		assert_eq!(mode.height, 1080);
		assert_eq!(mode.refresh_mhz, 60_000);
		assert!(mode.preferred);
		assert_eq!(info.modes.get(0), Some(mode));
		assert_eq!(info.modes.get(1), None);
	}

	#[test]
	fn established_and_standard_timings_parse() {
		let mut block = edid_base();
		// 640x480@60 (byte 35 bit 5) and 1280x1024@75 (byte 36 bit 0).
		block[35] = 1 << 5;
		block[36] = 1 << 0;
		// Standard timing slot 0: 1280x800@60 (16:10).
		block[38] = (1280u16 / 8 - 31) as u8;
		block[39] = 0x00;
		// Standard timing slot 1: 1024x768@60 (4:3).
		block[40] = (1024u16 / 8 - 31) as u8;
		block[41] = 0x40;
		// Standard timing slot 2: 800x600@60 (4:3, b1 0x40).
		block[42] = (800u16 / 8 - 31) as u8;
		block[43] = 0x40;
		put_1080p_dtd(&mut block, 0);
		fix_checksum(&mut block);
		let info = parse_edid(&block).unwrap();
		let modes = info.modes.as_slice();
		assert_eq!(modes.len(), 6);
		assert_eq!((modes[0].width, modes[0].height, modes[0].refresh_mhz), (640, 480, 60_000));
		assert_eq!((modes[1].width, modes[1].height, modes[1].refresh_mhz), (1280, 1024, 75_000));
		assert_eq!((modes[2].width, modes[2].height, modes[2].refresh_mhz), (1280, 800, 60_000));
		assert_eq!((modes[3].width, modes[3].height, modes[3].refresh_mhz), (1024, 768, 60_000));
		assert_eq!((modes[4].width, modes[4].height, modes[4].refresh_mhz), (800, 600, 60_000));
		assert_eq!((modes[5].width, modes[5].height), (1920, 1080));
		assert!(modes[5].preferred);
		assert!(!modes[0].preferred);
	}

	#[test]
	fn bad_header_and_truncated_block_are_refused() {
		let mut block = edid_base();
		put_1080p_dtd(&mut block, 0);
		fix_checksum(&mut block);
		// Wrong magic byte.
		let mut bad = block;
		bad[1] = 0xFE;
		assert_eq!(parse_edid(&bad), Err(DisplayError::BadHeader));
		// Bad checksum (flip a payload bit without fixing the checksum).
		let mut bad = block;
		bad[35] = 0x20;
		assert_eq!(parse_edid(&bad), Err(DisplayError::BadHeader));
		// Truncated block.
		assert_eq!(parse_edid(&block[..127]), Err(DisplayError::Truncated));
		assert_eq!(parse_edid(&[]), Err(DisplayError::Truncated));
	}

	#[test]
	fn zero_timing_descriptor_is_refused() {
		let mut block = edid_base();
		put_1080p_dtd(&mut block, 0);
		// Zero active width in the detailed timing descriptor.
		block[54 + 2] = 0;
		block[54 + 4] &= 0x0F;
		fix_checksum(&mut block);
		assert_eq!(parse_edid(&block), Err(DisplayError::ZeroTiming));

		let mut block = edid_base();
		put_1080p_dtd(&mut block, 0);
		// Zero vertical blanking.
		block[54 + 6] = 0;
		block[54 + 7] &= 0xF0;
		fix_checksum(&mut block);
		assert_eq!(parse_edid(&block), Err(DisplayError::ZeroTiming));

		let mut block = edid_base();
		put_1080p_dtd(&mut block, 0);
		// Zero active height.
		block[54 + 5] = 0;
		block[54 + 7] &= 0x0F;
		fix_checksum(&mut block);
		assert_eq!(parse_edid(&block), Err(DisplayError::ZeroTiming));
	}

	#[test]
	fn out_of_range_timing_is_refused() {
		let mut block = edid_base();
		put_1080p_dtd(&mut block, 0);
		// Active width below the minimum (8 px).
		block[54 + 2] = 8;
		block[54 + 4] &= 0x0F;
		fix_checksum(&mut block);
		assert_eq!(parse_edid(&block), Err(DisplayError::OutOfRange));

		// A non-timing monitor descriptor (pixel clock 0) is skipped, not refused.
		let mut block = edid_base();
		put_1080p_dtd(&mut block, 1);
		block[54..72].fill(0);
		block[54 + 2] = 0xFC; // monitor name tag
		fix_checksum(&mut block);
		let info = parse_edid(&block).unwrap();
		assert_eq!(info.modes.len(), 1);
		assert_eq!(info.modes.preferred().unwrap().width, 1920);
	}

	#[test]
	fn second_detailed_timing_is_not_preferred() {
		let mut block = edid_base();
		put_1080p_dtd(&mut block, 0);
		// Put a second descriptor at slot 1: 1280x720@60.
		let at = 54 + 18;
		let d = &mut block[at..at + 18];
		d[0] = 0x02;
		d[1] = 0x3A; // 74.25 MHz would be 7425; use 148.5 MHz with larger totals
		// 1280x720: h active 1280 (0x500), h blank 370 (0x172), v active 720 (0x2D0), v blank 30 (0x1E)
		d[2] = 0x00;
		d[3] = 0x72;
		d[4] = 0x51;
		d[5] = 0xD0;
		d[6] = 0x1E;
		d[7] = 0x20;
		fix_checksum(&mut block);
		let info = parse_edid(&block).unwrap();
		assert_eq!(info.modes.len(), 2);
		assert!(info.modes.get(0).unwrap().preferred);
		assert!(!info.modes.get(1).unwrap().preferred);
		assert_eq!((info.modes.get(1).unwrap().width, info.modes.get(1).unwrap().height), (1280, 720));
	}

	#[test]
	fn damage_add_clamp_coalesce_count_clear() {
		let mut region = DamageRegion::new();
		assert!(region.is_empty());
		assert_eq!(region.len(), 0);
		region.add(Rect::new(0, 0, 100, 100)).unwrap();
		region.add(Rect::new(200, 200, 50, 50)).unwrap();
		assert_eq!(region.len(), 2);
		assert_eq!(region.rects()[0], Rect::new(0, 0, 100, 100));
		// Empty rectangles are ignored.
		region.add(Rect::new(5, 5, 0, 10)).unwrap();
		region.add(Rect::new(5, 5, 10, 0)).unwrap();
		assert_eq!(region.len(), 2);
		region.clear();
		assert!(region.is_empty());
		assert_eq!(region.len(), 0);
		assert_eq!(region.rects(), &[] as &[Rect]);
	}

	#[test]
	fn damage_coalesces_overlapping_and_adjacent_rects() {
		let mut region = DamageRegion::new();
		// Overlapping pair coalesces to the union.
		region.add(Rect::new(10, 10, 100, 50)).unwrap();
		region.add(Rect::new(60, 20, 100, 100)).unwrap();
		assert_eq!(region.len(), 1);
		assert_eq!(region.rects()[0], Rect::new(10, 10, 150, 110));

		// Edge-adjacent pair coalesces.
		let mut region = DamageRegion::new();
		region.add(Rect::new(0, 0, 50, 50)).unwrap();
		region.add(Rect::new(50, 0, 50, 50)).unwrap();
		assert_eq!(region.len(), 1);
		assert_eq!(region.rects()[0], Rect::new(0, 0, 100, 50));

		// A gap of one pixel does not coalesce.
		let mut region = DamageRegion::new();
		region.add(Rect::new(0, 0, 50, 50)).unwrap();
		region.add(Rect::new(51, 0, 50, 50)).unwrap();
		assert_eq!(region.len(), 2);

		// A rect bridging two separate rects merges all three.
		let mut region = DamageRegion::new();
		region.add(Rect::new(0, 0, 10, 10)).unwrap();
		region.add(Rect::new(20, 0, 10, 10)).unwrap();
		region.add(Rect::new(10, 0, 10, 10)).unwrap();
		assert_eq!(region.len(), 1);
		assert_eq!(region.rects()[0], Rect::new(0, 0, 30, 10));

		// Diagonally touching corners coalesce via the bounding box rule.
		let mut region = DamageRegion::new();
		region.add(Rect::new(0, 0, 10, 10)).unwrap();
		region.add(Rect::new(10, 10, 10, 10)).unwrap();
		assert_eq!(region.len(), 1);
		assert_eq!(region.rects()[0], Rect::new(0, 0, 20, 20));
	}

	#[test]
	fn damage_clamps_to_the_screen_extent() {
		let mut region = DamageRegion::new();
		let screen = Rect::new(0, 0, 640, 480);
		region.add_clamped(Rect::new(600, 400, 100, 200), screen).unwrap();
		assert_eq!(region.len(), 1);
		assert_eq!(region.rects()[0], Rect::new(600, 400, 40, 80));
		// Entirely outside the screen is ignored.
		region.add_clamped(Rect::new(700, 10, 50, 50), screen).unwrap();
		region.add_clamped(Rect::new(10, 500, 50, 50), screen).unwrap();
		assert_eq!(region.len(), 1);
		// Clamp all existing rects and drop those outside, coalescing survivors.
		region.add(Rect::new(630, 470, 100, 100)).unwrap();
		region.clamp_all(screen);
		for rect in region.rects() {
			assert!(rect.x + rect.w <= 640 && rect.y + rect.h <= 480);
		}
		// A damage region full of disjoint rects refuses a new one.
		let mut full = DamageRegion::new();
		for i in 0..MAX_DAMAGE_RECTS {
			full.add(Rect::new((i as u32) * 100, 0, 50, 50)).unwrap();
		}
		assert_eq!(full.len(), MAX_DAMAGE_RECTS);
		assert_eq!(full.add(Rect::new(5000, 0, 50, 50)), Err(DisplayError::Full));
	}
}

#[cfg(test)]
mod slice5_tests {
	use super::*;

	const W: u16 = 320;
	const H: u16 = 200;

	fn surface_bgrx() -> Surface {
		Surface::new(W, H, W as u32, PixelFormat::Bgrx8888).unwrap()
	}

	fn screen() -> Rect {
		Rect::new(0, 0, W as u32, H as u32)
	}

	#[test]
	fn surface_validation_and_pixel_formats() {
		let s = surface_bgrx();
		assert_eq!(s.extent(), screen());
		assert_eq!(s.pixels(), (W as usize) * (H as usize));
		assert_eq!(s.bytes(), s.pixels() * 4);
		// BGRX stores 0x00RRGGBB directly; RGBX swaps red and blue.
		assert_eq!(PixelFormat::Bgrx8888.encode(0x0012_3456), 0x0012_3456);
		assert_eq!(PixelFormat::Rgbx8888.encode(0x0012_3456), 0x0056_3412);
		assert_eq!(PixelFormat::Rgbx8888.decode(0x0056_3412), 0x0012_3456);
		assert_eq!(PixelFormat::Bgrx8888.name(), "bgrx8888");
		assert_eq!(PixelFormat::Rgbx8888.name(), "rgbx8888");
		assert_eq!(PixelFormat::from_gop(0), Some(PixelFormat::Rgbx8888));
		assert_eq!(PixelFormat::from_gop(1), Some(PixelFormat::Bgrx8888));
		assert_eq!(PixelFormat::from_gop(2), None);
		// Refusals: too small, too large, stride narrower than the line.
		assert_eq!(Surface::new(8, H, 8, PixelFormat::Bgrx8888), Err(DisplayError::OutOfRange));
		assert_eq!(Surface::new(W, 8, W as u32, PixelFormat::Bgrx8888), Err(DisplayError::OutOfRange));
		assert_eq!(Surface::new(5000, H, 5000, PixelFormat::Bgrx8888), Err(DisplayError::OutOfRange));
		assert_eq!(Surface::new(W, H, 100, PixelFormat::Bgrx8888), Err(DisplayError::OutOfRange));
		assert_eq!(Surface::new(W, H, 5000, PixelFormat::Bgrx8888), Err(DisplayError::OutOfRange));
		// A wider stride is valid.
		assert!(Surface::new(W, H, 400, PixelFormat::Bgrx8888).is_ok());
	}

	#[test]
	fn mode_setting_picks_a_listed_mode_that_fits() {
		let mut block = super::tests::edid_base();
		super::tests::put_1080p_dtd(&mut block, 0);
		super::tests::fix_checksum(&mut block);
		let info = parse_edid(&block).expect("edid");
		let preferred = *info.modes.preferred().expect("preferred");
		assert_eq!((preferred.width, preferred.height), (1920, 1080));
		let chosen = choose_mode(&info.modes, 1920, 1080).expect("mode");
		assert_eq!((chosen.width, chosen.height), (1920, 1080));
		assert_eq!(choose_mode(&info.modes, 999, 999), Err(DisplayError::ModeUnavailable));
		let hd = Surface::new(1920, 1080, 1920, PixelFormat::Bgrx8888).unwrap();
		assert!(mode_fits(&hd, &chosen));
		let small = surface_bgrx();
		assert!(!mode_fits(&small, &chosen));
		let tiny = Mode { width: 8, height: 16, refresh_mhz: 60000, preferred: false };
		assert!(!mode_fits(&small, &tiny));
	}

	#[test]
	fn page_flip_copies_only_the_clipped_damage() {
		let s = surface_bgrx();
		let mut scanout = vec![0u32; s.pixels()];
		let mut back = vec![0u32; s.pixels()];
		for (i, px) in back.iter_mut().enumerate() {
			*px = s.encode((i as u32) & 0x00FF_FFFF);
		}
		let mut damage = DamageRegion::new();
		damage.add(Rect::new(10, 10, 40, 20)).unwrap();
		damage.add(Rect::new(300, 190, 50, 50)).unwrap(); // clipped to 20x10
		let copied = flip(&mut scanout, &back, &s, &damage).expect("flip");
		assert_eq!(copied, 40 * 20 + 20 * 10);
		// Damaged pixels arrived from the back buffer.
		assert_eq!(scanout[(10 * W as usize) + 10], back[(10 * W as usize) + 10]);
		assert_eq!(scanout[(199 * W as usize) + 319], back[(199 * W as usize) + 319]);
		// Undamaged pixels are untouched.
		assert_eq!(scanout[0], 0);
		assert_eq!(scanout[(100 * W as usize) + 100], 0);
		// A buffer smaller than the surface is refused.
		let mut small = vec![0u32; 16];
		assert_eq!(flip(&mut small, &back, &s, &damage), Err(DisplayError::BufferTooSmall));
		assert_eq!(flip(&mut scanout, &small, &s, &damage), Err(DisplayError::BufferTooSmall));
	}

	#[test]
	fn cursor_composes_restores_moves_and_clamps() {
		let s = surface_bgrx();
		let mut scanout = vec![s.encode(0x0011_2233); s.pixels()];
		let mut cursor = Cursor::new();
		assert!(!cursor.is_visible());
		assert_eq!(cursor.compose(&mut scanout, &s), Ok(None));
		// A 2x2 image: three opaque pixels and one transparent.
		let image = [0x00FF_0000, CURSOR_TRANSPARENT, 0x0000_FF00, 0x0000_00FF];
		assert_eq!(cursor.set_image(3, 2, &image), Err(DisplayError::BadCursor));
		assert_eq!(cursor.set_image(0, 0, &[]), Ok(()));
		cursor.set_image(2, 2, &image).expect("image");
		assert_eq!(cursor.size(), (2, 2));
		assert!(cursor.is_visible());
		cursor.set_position(100, 50);
		assert_eq!(cursor.position(), (100, 50));
		let rect = cursor.compose(&mut scanout, &s).expect("compose").expect("rect");
		assert_eq!(rect, Rect::new(100, 50, 2, 2));
		assert_eq!(scanout[(50 * W as usize) + 100], s.encode(0x00FF_0000));
		// The transparent pixel left the scanout colour alone.
		assert_eq!(scanout[(50 * W as usize) + 101], s.encode(0x0011_2233));
		assert_eq!(scanout[(51 * W as usize) + 100], s.encode(0x0000_FF00));
		assert_eq!(scanout[(51 * W as usize) + 101], s.encode(0x0000_00FF));
		// Moving the cursor restores what was under it and draws at the new spot.
		cursor.set_position(10, 10);
		let moved = cursor.compose(&mut scanout, &s).expect("compose").expect("rect");
		assert_eq!(moved, Rect::new(10, 10, 2, 2));
		assert_eq!(scanout[(50 * W as usize) + 100], s.encode(0x0011_2233));
		assert_eq!(scanout[(50 * W as usize) + 101], s.encode(0x0011_2233));
		assert_eq!(scanout[(51 * W as usize) + 101], s.encode(0x0011_2233));
		assert_eq!(scanout[(10 * W as usize) + 10], s.encode(0x00FF_0000));
		// Clamped at the right/bottom edge: only the visible part is drawn.
		cursor.set_position(W as i32 - 1, H as i32 - 1);
		let edge = cursor.compose(&mut scanout, &s).expect("compose").expect("rect");
		assert_eq!(edge, Rect::new(W as u32 - 1, H as u32 - 1, 1, 1));
		assert_eq!(scanout[s.pixels() - 1], s.encode(0x00FF_0000));
		// Fully off-screen draws nothing and the old spot was restored.
		cursor.set_position(-50, -50);
		assert_eq!(cursor.compose(&mut scanout, &s), Ok(None));
		assert_eq!(scanout[s.pixels() - 1], s.encode(0x0011_2233));
		// Hiding restores the last drawn pixels on the next compose.
		cursor.set_visible(false);
		assert_eq!(cursor.compose(&mut scanout, &s), Ok(None));
		// Oversize image is refused.
		let big = vec![0u32; (MAX_CURSOR_DIMENSION as usize + 1) * 2];
		assert_eq!(cursor.set_image(MAX_CURSOR_DIMENSION + 1, 2, &big), Err(DisplayError::BadCursor));
	}

	#[test]
	fn present_flips_damage_then_composites_the_cursor() {
		let s = surface_bgrx();
		let mut scanout = vec![s.encode(0x0000_0000); s.pixels()];
		let mut back = vec![s.encode(0x00AA_BBCC); s.pixels()];
		let mut damage = DamageRegion::new();
		damage.add(Rect::new(0, 0, 20, 20)).unwrap();
		let mut cursor = Cursor::new();
		cursor.set_image(2, 2, &[0x00FF_FFFF; 4]).expect("cursor");
		cursor.set_position(5, 5);
		let copied = present(&mut scanout, &back, &s, &damage, &mut cursor).expect("present");
		assert_eq!(copied, 400);
		// The flipped area carries the back buffer except where the cursor sits.
		assert_eq!(scanout[0], s.encode(0x00AA_BBCC));
		assert_eq!(scanout[(5 * W as usize) + 5], s.encode(0x00FF_FFFF));
		// Outside damage the scanout is unchanged.
		assert_eq!(scanout[(100 * W as usize) + 100], s.encode(0x0000_0000));
		// A new frame without damage restores the cursor and redraws it there.
		let empty = DamageRegion::new();
		cursor.set_position(8, 8);
		present(&mut scanout, &back, &s, &empty, &mut cursor).expect("present");
		assert_eq!(scanout[(5 * W as usize) + 5], s.encode(0x00AA_BBCC));
		assert_eq!(scanout[(8 * W as usize) + 8], s.encode(0x00FF_FFFF));
	}
}
