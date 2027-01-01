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

#[cfg(test)]
mod tests {
	use super::*;

	/// Build a fresh 128-byte EDID block: valid header, checksum, JWN
	/// manufacturer, product 0x1234, version 1.3.
	fn edid_base() -> [u8; EDID_BLOCK_LEN] {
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

	fn fix_checksum(block: &mut [u8; EDID_BLOCK_LEN]) {
		block[127] = 0;
		let mut sum: u8 = 0;
		for byte in block[..127].iter() {
			sum = sum.wrapping_add(*byte);
		}
		block[127] = 0u8.wrapping_sub(sum);
	}

	/// Write a 1920x1080@60 detailed timing descriptor at `slot` (0..4).
	fn put_1080p_dtd(block: &mut [u8; EDID_BLOCK_LEN], slot: usize) {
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
