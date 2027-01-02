//! J kernel Intel GPU/KMS bring-up model (Slice 8, docs/j-kernel.md).
//!
//! Host-testable mechanism for the box (i5-6500T, Skylake HD 530) and the
//! laptop (i5-1235U, Alder Lake-P Iris Xe): classify the PCI display device,
//! probe its MMIO and aperture windows, choose a mode from the modes the
//! display reports, commit it, page-flip and place the cursor. No allocation,
//! no dependencies, `no_std` outside tests; the kernel plugs real PCI config
//! reads and the `j-display` EDID mode list into these pure steps.
#![cfg_attr(not(test), no_std)]

/// EDID base-block model (Slice 8 on-hardware groundwork, job 00001375).
pub mod edid;
/// HD 530 / Iris Xe mode-set register model (Slice 8 on-hardware groundwork).
pub mod modeset;
/// User-space GPU stack model: the command ring over the KMS state.
pub mod gpu_stack;

/// Intel PCI vendor id.
pub const INTEL_VENDOR: u16 = 0x8086;
/// PCI class code for a display controller (0x03) and VGA subclass (0x00).
pub const PCI_CLASS_DISPLAY: u32 = 0x0300_0000;
/// Skylake GT2 HD 530 (i5-6500T box).
pub const SKYLAKE_HD530: u16 = 0x1912;
/// Alder Lake-P Iris Xe GT2 (i5-1235U laptop).
pub const ALDERLAKE_IRIS_XE: u16 = 0x46A6;
/// Smallest MMIO (GTTMMADR) window the model accepts (16 MiB, as Skylake).
pub const MIN_MMIO_BYTES: u64 = 16 * 1024 * 1024;
/// Smallest aperture (GTT/stolen) window the model accepts (64 MiB).
pub const MIN_APERTURE_BYTES: u64 = 64 * 1024 * 1024;
/// KMS limits the model enforces.
pub const MAX_WIDTH: u32 = 4096;
pub const MAX_HEIGHT: u32 = 2304;
/// Stride must be a multiple of 64 bytes and at most this wide.
pub const MAX_STRIDE: u32 = 16384;
pub const STRIDE_ALIGN: u32 = 64;
/// Maximum cursor edge.
pub const MAX_CURSOR: u32 = 256;

/// Which Intel generation the display device is, or why it is unsupported.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GpuKind {
	/// Skylake GT2 (HD 530): the box target.
	SkylakeGt2,
	/// Alder Lake-P Iris Xe (GT2): the laptop target.
	AlderLakeIrisXe,
	/// Another Intel display device (generic Intel path).
	IntelOther,
}

/// A bounded bring-up error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GpuError {
	/// The device is not an Intel display controller.
	UnsupportedDevice,
	/// A BAR or aperture window is zero, unaligned or too small.
	BadWindow,
	/// No mode is supported by the display and the limits.
	NoMode,
	/// A stride is zero, unaligned or too wide.
	BadStride,
	/// The framebuffer base is zero or not page aligned.
	BadFramebuffer,
	/// A cursor position is outside the mode.
	BadCursor,
	/// No mode is set yet.
	NoModeSet,
	/// A GPU command was malformed or referenced an unknown buffer.
	BadCommand,
	/// The GPU command ring is full.
	QueueFull,
	/// The GPU command ring is empty.
	RingEmpty,
	/// The display aperture has no room for another buffer.
	ApertureFull,
}

/// Classify a PCI function: vendor, device and the 32-bit class/rev word
/// (class in bits 31..24, subclass in 23..16).
pub fn classify(vendor: u16, device: u16, class_code: u32) -> Result<GpuKind, GpuError> {
	if vendor != INTEL_VENDOR || (class_code & 0xFFFF_0000) != PCI_CLASS_DISPLAY {
		return Err(GpuError::UnsupportedDevice);
	}
	Ok(match device {
		SKYLAKE_HD530 => GpuKind::SkylakeGt2,
		ALDERLAKE_IRIS_XE => GpuKind::AlderLakeIrisXe,
		_ => GpuKind::IntelOther,
	})
}

/// The BAR windows the bring-up reads before touching the device.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BarModel {
	/// MMIO (GTTMMADR) base and size.
	pub mmio_base: u64,
	pub mmio_bytes: u64,
	/// GTT/stolen aperture base and size.
	pub aperture_base: u64,
	pub aperture_bytes: u64,
}

/// What the probe accepted.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GpuInfo {
	pub kind: GpuKind,
	pub device: u16,
	pub mmio_base: u64,
	pub aperture_base: u64,
	pub aperture_bytes: u64,
}

/// Probe the GPU: the device must classify and both windows must be non-zero,
/// page aligned and large enough for the model's register and GTT needs.
pub fn probe(
	kind: GpuKind,
	device: u16,
	bars: &BarModel,
) -> Result<GpuInfo, GpuError> {
	if bars.mmio_base == 0 || bars.mmio_base & 0xFFF != 0 || bars.mmio_bytes < MIN_MMIO_BYTES {
		return Err(GpuError::BadWindow);
	}
	if bars.aperture_base == 0
		|| bars.aperture_base & 0xFFF != 0
		|| bars.aperture_bytes < MIN_APERTURE_BYTES
	{
		return Err(GpuError::BadWindow);
	}
	Ok(GpuInfo {
		kind,
		device,
		mmio_base: bars.mmio_base,
		aperture_base: bars.aperture_base,
		aperture_bytes: bars.aperture_bytes,
	})
}

/// One display mode, as the EDID parser reports it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Mode {
	pub width: u32,
	pub height: u32,
	/// Refresh in millihertz.
	pub refresh_mhz: u32,
	pub preferred: bool,
}

/// Pick the mode to set: the preferred mode the GPU supports, else the first
/// supported mode, else `NoMode`. Modes outside the model's limits are
/// skipped, so a bad EDID entry never reaches the hardware.
pub fn pick_mode(modes: &[Mode]) -> Result<Mode, GpuError> {
	let ok = |m: &Mode| {
		m.width >= 320 && m.width <= MAX_WIDTH && m.height >= 200 && m.height <= MAX_HEIGHT
	};
	for m in modes {
		if m.preferred && ok(m) {
			return Ok(*m);
		}
	}
	for m in modes {
		if ok(m) {
			return Ok(*m);
		}
	}
	Err(GpuError::NoMode)
}

/// The KMS plane state: the committed mode, framebuffer and cursor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Kms {
	mode: Mode,
	fb_base: u64,
	fb_stride: u32,
	cursor_visible: bool,
	cursor_x: u32,
	cursor_y: u32,
	flips: u32,
}

impl Kms {
	/// A fresh KMS state with no mode set.
	pub const fn new() -> Kms {
		Kms {
			mode: Mode { width: 0, height: 0, refresh_mhz: 0, preferred: false },
			fb_base: 0,
			fb_stride: 0,
			cursor_visible: false,
			cursor_x: 0,
			cursor_y: 0,
			flips: 0,
		}
	}

	/// Commit a framebuffer for `mode` (the mode-set step). The framebuffer
	/// must be page aligned and the stride 64-byte aligned and wide enough for
	/// the mode's 32-bit pixels.
	pub fn set_mode(&mut self, mode: Mode, fb_base: u64, fb_stride: u32) -> Result<(), GpuError> {
		if mode.width < 320 || mode.width > MAX_WIDTH || mode.height < 200 || mode.height > MAX_HEIGHT {
			return Err(GpuError::NoMode);
		}
		if fb_base == 0 || fb_base & 0xFFF != 0 {
			return Err(GpuError::BadFramebuffer);
		}
		if fb_stride == 0
			|| fb_stride % STRIDE_ALIGN != 0
			|| fb_stride > MAX_STRIDE
			|| fb_stride < mode.width.saturating_mul(4)
		{
			return Err(GpuError::BadStride);
		}
		self.mode = mode;
		self.fb_base = fb_base;
		self.fb_stride = fb_stride;
		self.cursor_x = 0;
		self.cursor_y = 0;
		self.cursor_visible = false;
		Ok(())
	}

	/// The committed mode, if any.
	pub fn mode(&self) -> Option<Mode> {
		if self.fb_base == 0 {
			None
		}
		else {
			Some(self.mode)
		}
	}

	/// The committed framebuffer base.
	pub fn framebuffer(&self) -> u64 {
		self.fb_base
	}

	/// The committed stride.
	pub fn stride(&self) -> u32 {
		self.fb_stride
	}

	/// Page-flip to a new page-aligned framebuffer base; counts the flip.
	pub fn page_flip(&mut self, fb_base: u64) -> Result<u32, GpuError> {
		if self.fb_base == 0 {
			return Err(GpuError::NoModeSet);
		}
		if fb_base == 0 || fb_base & 0xFFF != 0 {
			return Err(GpuError::BadFramebuffer);
		}
		self.fb_base = fb_base;
		self.flips = self.flips.saturating_add(1);
		Ok(self.flips)
	}

	/// Place the cursor at `(x, y)`: the cursor must stay inside the mode.
	/// `visible` false only hides it (the position is kept, clamped).
	pub fn set_cursor(&mut self, visible: bool, x: u32, y: u32) -> Result<bool, GpuError> {
		if self.fb_base == 0 {
			return Err(GpuError::NoModeSet);
		}
		if x >= self.mode.width || y >= self.mode.height {
			return Err(GpuError::BadCursor);
		}
		let cx = if x + MAX_CURSOR > self.mode.width { self.mode.width - MAX_CURSOR.min(self.mode.width) } else { x };
		let cy = if y + MAX_CURSOR > self.mode.height { self.mode.height - MAX_CURSOR.min(self.mode.height) } else { y };
		self.cursor_x = cx;
		self.cursor_y = cy;
		self.cursor_visible = visible;
		Ok(visible)
	}

	/// The cursor state.
	pub fn cursor(&self) -> (bool, u32, u32) {
		(self.cursor_visible, self.cursor_x, self.cursor_y)
	}

	/// How many page flips were committed.
	pub fn flips(&self) -> u32 {
		self.flips
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	const BARS: BarModel = BarModel {
		mmio_base: 0xDF00_0000,
		mmio_bytes: MIN_MMIO_BYTES,
		aperture_base: 0xC000_0000,
		aperture_bytes: MIN_APERTURE_BYTES,
	};

	fn mode_1080p() -> Mode {
		Mode { width: 1920, height: 1080, refresh_mhz: 60_000, preferred: true }
	}

	#[test]
	fn classifies_the_box_and_laptop_displays_and_refuses_others() {
		assert_eq!(classify(INTEL_VENDOR, SKYLAKE_HD530, PCI_CLASS_DISPLAY), Ok(GpuKind::SkylakeGt2));
		assert_eq!(classify(INTEL_VENDOR, ALDERLAKE_IRIS_XE, PCI_CLASS_DISPLAY), Ok(GpuKind::AlderLakeIrisXe));
		assert_eq!(classify(INTEL_VENDOR, 0x9A49, PCI_CLASS_DISPLAY), Ok(GpuKind::IntelOther));
		// QEMU std VGA (vendor 0x1234) is refused.
		assert_eq!(classify(0x1234, 0x1111, PCI_CLASS_DISPLAY), Err(GpuError::UnsupportedDevice));
		// An Intel network device is not a display controller.
		assert_eq!(classify(INTEL_VENDOR, 0x15BC, 0x0200_0000), Err(GpuError::UnsupportedDevice));
	}

	#[test]
	fn probe_checks_the_mmio_and_aperture_windows() {
		let info = probe(GpuKind::SkylakeGt2, SKYLAKE_HD530, &BARS).unwrap();
		assert_eq!(info.mmio_base, 0xDF00_0000);
		assert_eq!(info.aperture_base, 0xC000_0000);
		assert_eq!(info.aperture_bytes, MIN_APERTURE_BYTES);
		let mut bad = BARS;
		bad.mmio_base = 0;
		assert_eq!(probe(GpuKind::SkylakeGt2, SKYLAKE_HD530, &bad), Err(GpuError::BadWindow));
		let mut bad = BARS;
		bad.mmio_bytes = MIN_MMIO_BYTES - 4096;
		assert_eq!(probe(GpuKind::SkylakeGt2, SKYLAKE_HD530, &bad), Err(GpuError::BadWindow));
		let mut bad = BARS;
		bad.aperture_base = 0xC000_0008;
		assert_eq!(probe(GpuKind::SkylakeGt2, SKYLAKE_HD530, &bad), Err(GpuError::BadWindow));
		let mut bad = BARS;
		bad.aperture_bytes = MIN_APERTURE_BYTES / 2;
		assert_eq!(probe(GpuKind::AlderLakeIrisXe, ALDERLAKE_IRIS_XE, &bad), Err(GpuError::BadWindow));
	}

	#[test]
	fn pick_mode_prefers_the_preferred_supported_mode() {
		let modes = [
			Mode { width: 800, height: 600, refresh_mhz: 60_000, preferred: false },
			mode_1080p(),
			Mode { width: 3840, height: 2160, refresh_mhz: 60_000, preferred: false },
		];
		assert_eq!(pick_mode(&modes), Ok(mode_1080p()));
		// A preferred mode over the limits is skipped for the next supported one.
		let modes = [
			Mode { width: 5120, height: 2880, refresh_mhz: 60_000, preferred: true },
			Mode { width: 1280, height: 800, refresh_mhz: 60_000, preferred: false },
		];
		assert_eq!(pick_mode(&modes).unwrap().width, 1280);
		assert_eq!(pick_mode(&[]), Err(GpuError::NoMode));
		let modes = [Mode { width: 100, height: 100, refresh_mhz: 60_000, preferred: true }];
		assert_eq!(pick_mode(&modes), Err(GpuError::NoMode));
	}

	#[test]
	fn set_mode_checks_the_mode_stride_and_framebuffer() {
		let mut kms = Kms::new();
		assert_eq!(kms.mode(), None);
		assert_eq!(kms.page_flip(0x2000_0000), Err(GpuError::NoModeSet));
		assert_eq!(kms.set_mode(mode_1080p(), 0x2000_0000, 7680), Ok(()));
		assert_eq!(kms.mode(), Some(mode_1080p()));
		assert_eq!(kms.framebuffer(), 0x2000_0000);
		assert_eq!(kms.stride(), 7680);
		let mut kms = Kms::new();
		assert_eq!(kms.set_mode(mode_1080p(), 0x2000_0000, 0), Err(GpuError::BadStride));
		assert_eq!(kms.set_mode(mode_1080p(), 0x2000_0000, 7681), Err(GpuError::BadStride));
		assert_eq!(kms.set_mode(mode_1080p(), 0x2000_0000, 4096), Err(GpuError::BadStride));
		assert_eq!(kms.set_mode(mode_1080p(), 0x2000_0001, 7680), Err(GpuError::BadFramebuffer));
		assert_eq!(
			kms.set_mode(Mode { width: 5000, height: 1000, refresh_mhz: 60_000, preferred: false }, 0x1000, 20000),
			Err(GpuError::NoMode)
		);
	}

	#[test]
	fn page_flip_and_cursor_are_bounded_by_the_mode() {
		let mut kms = Kms::new();
		kms.set_mode(mode_1080p(), 0x2000_0000, 7680).unwrap();
		assert_eq!(kms.page_flip(0x3000_0000), Ok(1));
		assert_eq!(kms.framebuffer(), 0x3000_0000);
		assert_eq!(kms.page_flip(0x3000_1000), Ok(2));
		assert_eq!(kms.flips(), 2);
		assert_eq!(kms.page_flip(0), Err(GpuError::BadFramebuffer));
		assert_eq!(kms.set_cursor(true, 100, 200), Ok(true));
		assert_eq!(kms.cursor(), (true, 100, 200));
		assert_eq!(kms.set_cursor(false, 500, 600), Ok(false));
		assert_eq!(kms.cursor(), (false, 500, 600));
		assert_eq!(kms.set_cursor(true, 1920, 100), Err(GpuError::BadCursor));
		assert_eq!(kms.set_cursor(true, 100, 1080), Err(GpuError::BadCursor));
		// Near the right/bottom edge the cursor is clamped inside the mode.
		assert_eq!(kms.set_cursor(true, 1900, 1060), Ok(true));
		assert_eq!(kms.cursor(), (true, 1920 - MAX_CURSOR, 1080 - MAX_CURSOR));
	}
}
