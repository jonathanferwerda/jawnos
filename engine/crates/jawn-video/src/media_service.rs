//! The privileged video service's pipeline descriptor (j-kernel slice 6 engine
//! port, job 00001369): the bounded stage chain, RGBA8 format tag and camera
//! capture gate that the user-space video service registers on the kernel's
//! media router (`kernel/crates/j-core/src/media.rs`, mirrored there and
//! pinned by `t/2381-j-media-services.t`). Pure data: no device, no kernel
//! dependency.
pub const FORMAT_VIDEO_RGBA8: u32 = 0x0201;
pub const MAX_STAGES: usize = 3;
pub const MAX_FRAME_BYTES: usize = 32768;
pub const CAPTURE_DEVICE: &str = "camera";
pub const SERVICE_NAME: &str = "video";

/// One stage of the video pipeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StageKind {
	/// Frame decode to RGBA8.
	Decode,
	/// Scale to the render size.
	Scale,
	/// Render to the display endpoint.
	Render,
}

/// One pipeline stage with its format pair and bounded frame size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stage {
	pub kind: StageKind,
	pub input_format: u32,
	pub output_format: u32,
	pub max_frame_bytes: usize,
}

/// The video service's pipeline: decode, scale, render over RGBA8 frames. A
/// camera capture pipeline needs the camera capture gate; a plain render
/// pipeline registers without one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VideoPipeline {
	pub name: &'static str,
	pub stages: [Option<Stage>; MAX_STAGES],
	pub count: usize,
	pub capture: &'static str,
	pub capture_required: bool,
}

/// The video pipeline descriptor the service registers on the media router.
pub fn pipeline() -> VideoPipeline {
	let stage = |kind| {
		Some(Stage {
			kind,
			input_format: FORMAT_VIDEO_RGBA8,
			output_format: FORMAT_VIDEO_RGBA8,
			max_frame_bytes: MAX_FRAME_BYTES,
		})
	};
	VideoPipeline {
		name: SERVICE_NAME,
		stages: [
			stage(StageKind::Decode),
			stage(StageKind::Scale),
			stage(StageKind::Render),
		],
		count: MAX_STAGES,
		capture: CAPTURE_DEVICE,
		capture_required: false,
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn video_pipeline_stages_chain_formats_and_bounds() {
		let p = pipeline();
		assert_eq!(p.name, "video");
		assert_eq!(p.count, MAX_STAGES);
		assert!(p.count <= MAX_STAGES);
		let mut used = 0usize;
		for slot in p.stages.iter().flatten() {
			used += 1;
			assert_eq!(slot.input_format, FORMAT_VIDEO_RGBA8);
			assert_eq!(slot.output_format, FORMAT_VIDEO_RGBA8);
			assert!(slot.max_frame_bytes > 0 && slot.max_frame_bytes <= MAX_FRAME_BYTES);
		}
		assert_eq!(used, p.count);
		assert_eq!(p.stages[0].unwrap().kind, StageKind::Decode);
		assert_eq!(
			p.stages[p.count - 1].unwrap().kind,
			StageKind::Render
		);
		assert_eq!(p.capture, "camera");
		assert!(
			!p.capture_required,
			"a plain render pipeline registers without the capture gate"
		);
	}
}
