//! HD 530 / Iris Xe mode-set register model (Slice 8 on-hardware groundwork,
//! job 00001375): the bounded sequence of display-pipe register writes for one
//! mode (transcoder, pipe configuration, plane source/stride/surface and plane
//! control) as a host-testable encode/decode model. The offsets are this
//! model's named pipe/plane registers relative to the GPU MMIO base; the
//! on-hardware window pins them to the real Skylake display block and reads
//! each write back before enabling the pipe.
use crate::{GpuError, Mode, MAX_HEIGHT, MAX_STRIDE, MAX_WIDTH, STRIDE_ALIGN};

/// Largest write sequence the model emits.
pub const MAX_REG_WRITES: usize = 8;
/// Transcoder enable/disable register.
pub const REG_TRANS_CONF: u32 = 0x60000;
/// Pipe source size register.
pub const REG_PIPE_SRC: u32 = 0x6001C;
/// Pipe configuration register.
pub const REG_PIPE_CONF: u32 = 0x70008;
/// Plane control register.
pub const REG_PLANE_CTL: u32 = 0x70180;
/// Plane stride register.
pub const REG_PLANE_STRIDE: u32 = 0x70188;
/// Plane surface address register.
pub const REG_PLANE_SURF: u32 = 0x7019C;
/// Pipe enable bit in `REG_PIPE_CONF`.
pub const PIPE_ENABLE: u32 = 0x8000_0000;
/// Transcoder enable bit in `REG_TRANS_CONF`.
pub const TRANS_ENABLE: u32 = 0x4000_0000;
/// Plane enable bit in `REG_PLANE_CTL`.
pub const PLANE_ENABLE: u32 = 0x8000_0000;
/// 32-bit XRGB pixel format field for `REG_PLANE_CTL`.
pub const PLANE_FORMAT_XRGB8888: u32 = 0x0000_0006;
/// Width/height field mask in `REG_PIPE_CONF`.
pub const SIZE_MASK: u32 = 0x1fff;

/// One register write.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RegWrite {
	pub offset: u32,
	pub value: u32,
}

/// The mode-set write plan for one mode.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ModesetPlan {
	pub writes: [RegWrite; MAX_REG_WRITES],
	pub count: usize,
	pub width: u32,
	pub height: u32,
	pub fb_base: u64,
	pub stride: u32,
}

/// Encode the register writes that set `mode` on the Skylake-class display
/// pipe with a 32-bit framebuffer at `fb_base` and `stride`.
pub fn plan_modeset(mode: &Mode, fb_base: u64, stride: u32) -> Result<ModesetPlan, GpuError> {
	if mode.width < 320
		|| mode.width > MAX_WIDTH
		|| mode.height < 200
		|| mode.height > MAX_HEIGHT
	{
		return Err(GpuError::NoMode);
	}
	if fb_base == 0 || fb_base & 0xFFF != 0 {
		return Err(GpuError::BadFramebuffer);
	}
	let surf = u32::try_from(fb_base).map_err(|_| GpuError::BadFramebuffer)?;
	if stride == 0
		|| stride % STRIDE_ALIGN != 0
		|| stride > MAX_STRIDE
		|| stride < mode.width.saturating_mul(4)
	{
		return Err(GpuError::BadStride);
	}
	if mode.width > SIZE_MASK || mode.height > SIZE_MASK {
		return Err(GpuError::NoMode);
	}
	let sequence = [
		// Disable the transcoder, program the pipe, enable the plane, then
		// enable the transcoder: the order the bring-up reads back.
		RegWrite {
			offset: REG_TRANS_CONF,
			value: 0,
		},
		RegWrite {
			offset: REG_PIPE_CONF,
			value: PIPE_ENABLE | ((mode.height & SIZE_MASK) << 16) | (mode.width & SIZE_MASK),
		},
		RegWrite {
			offset: REG_PIPE_SRC,
			value: (mode.width << 16) | mode.height,
		},
		RegWrite {
			offset: REG_PLANE_STRIDE,
			value: stride,
		},
		RegWrite {
			offset: REG_PLANE_SURF,
			value: surf,
		},
		RegWrite {
			offset: REG_PLANE_CTL,
			value: PLANE_ENABLE | PLANE_FORMAT_XRGB8888,
		},
		RegWrite {
			offset: REG_TRANS_CONF,
			value: TRANS_ENABLE,
		},
	];
	let count = sequence.len();
	let mut writes = [RegWrite { offset: 0, value: 0 }; MAX_REG_WRITES];
	let mut i = 0;
	while i < count {
		writes[i] = sequence[i];
		i += 1;
	}
	Ok(ModesetPlan {
		writes,
		count,
		width: mode.width,
		height: mode.height,
		fb_base,
		stride,
	})
}

/// Decode a written register list back into the geometry it programmed (the
/// read-back verification model): the pipe, surface, stride and enable writes
/// must all be present and match the plan.
pub fn verify_modeset(plan: &ModesetPlan) -> Result<(u32, u32, u64, u32), GpuError> {
	if plan.count == 0 || plan.count > MAX_REG_WRITES {
		return Err(GpuError::BadCommand);
	}
	let mut width = 0u32;
	let mut height = 0u32;
	let mut surf = 0u64;
	let mut stride = 0u32;
	let mut saw_pipe = false;
	let mut saw_surf = false;
	let mut saw_stride = false;
	let mut enabled = false;
	for w in plan.writes[..plan.count].iter() {
		match w.offset {
			REG_PIPE_CONF => {
				if w.value & PIPE_ENABLE == 0 {
					return Err(GpuError::BadCommand);
				}
				width = w.value & SIZE_MASK;
				height = (w.value >> 16) & SIZE_MASK;
				saw_pipe = true;
			}
			REG_PLANE_SURF => {
				surf = w.value as u64;
				saw_surf = true;
			}
			REG_PLANE_STRIDE => {
				stride = w.value;
				saw_stride = true;
			}
			REG_TRANS_CONF => {
				if w.value & TRANS_ENABLE != 0 {
					enabled = true;
				}
			}
			_ => {}
		}
	}
	if !saw_pipe || !saw_surf || !saw_stride || !enabled {
		return Err(GpuError::BadCommand);
	}
	if width != plan.width || height != plan.height || surf != plan.fb_base || stride != plan.stride {
		return Err(GpuError::BadCommand);
	}
	Ok((width, height, surf, stride))
}

#[cfg(test)]
mod tests {
	use super::*;

	fn mode_1080p() -> Mode {
		Mode {
			width: 1920,
			height: 1080,
			refresh_mhz: 60_000,
			preferred: true,
		}
	}

	#[test]
	fn modeset_plan_encodes_and_reads_back_the_geometry() {
		let plan = plan_modeset(&mode_1080p(), 0x2000_0000, 7680).unwrap();
		assert_eq!(plan.count, 7);
		assert_eq!(plan.writes[0], RegWrite { offset: REG_TRANS_CONF, value: 0 });
		assert_eq!(
			plan.writes[1],
			RegWrite {
				offset: REG_PIPE_CONF,
				value: PIPE_ENABLE | (1080 << 16) | 1920
			}
		);
		assert_eq!(plan.writes[4], RegWrite { offset: REG_PLANE_SURF, value: 0x2000_0000 });
		assert_eq!(plan.writes[6], RegWrite { offset: REG_TRANS_CONF, value: TRANS_ENABLE });
		assert_eq!(verify_modeset(&plan), Ok((1920, 1080, 0x2000_0000, 7680)));
		// A read-back that lost the transcoder enable is refused.
		let mut off = plan;
		off.writes[6].value = 0;
		assert_eq!(verify_modeset(&off), Err(GpuError::BadCommand));
		// A geometry mismatch between the plan and the writes is refused.
		let mut wrong = plan;
		wrong.width = 1280;
		assert_eq!(verify_modeset(&wrong), Err(GpuError::BadCommand));
		// An empty plan is refused.
		let mut empty = plan;
		empty.count = 0;
		assert_eq!(verify_modeset(&empty), Err(GpuError::BadCommand));
	}

	#[test]
	fn modeset_plan_refuses_bad_mode_framebuffer_and_stride() {
		let m = mode_1080p();
		assert_eq!(plan_modeset(&Mode { width: 5000, height: 1000, refresh_mhz: 60_000, preferred: false }, 0x2000_0000, 20000), Err(GpuError::NoMode));
		assert_eq!(plan_modeset(&m, 0, 7680), Err(GpuError::BadFramebuffer));
		assert_eq!(plan_modeset(&m, 0x2000_0040, 7680), Err(GpuError::BadFramebuffer));
		assert_eq!(plan_modeset(&m, 0x1_0000_0000, 7680), Err(GpuError::BadFramebuffer));
		assert_eq!(plan_modeset(&m, 0x2000_0000, 0), Err(GpuError::BadStride));
		assert_eq!(plan_modeset(&m, 0x2000_0000, 7681), Err(GpuError::BadStride));
		assert_eq!(plan_modeset(&m, 0x2000_0000, 4096), Err(GpuError::BadStride));
		assert_eq!(plan_modeset(&m, 0x2000_0000, MAX_STRIDE + 64), Err(GpuError::BadStride));
	}
}
