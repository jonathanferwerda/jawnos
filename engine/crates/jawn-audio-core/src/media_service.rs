//! The privileged audio service's pipeline descriptor (j-kernel slice 6 engine
//! port, job 00001369): the bounded stage chain, format tags and capture gate
//! that the user-space audio service registers on the kernel's media router
//! (`kernel/crates/j-core/src/media.rs`, mirrored there and pinned by
//! `t/2381-j-media-services.t`). Pure data: no device, no kernel dependency.
pub const FORMAT_PCM_S16_LE: u32 = 0x0101;
pub const FORMAT_PCM_F32_LE: u32 = 0x0102;
pub const MAX_STAGES: usize = 4;
pub const MAX_FRAME_BYTES: usize = 4096;
pub const CAPTURE_DEVICE: &str = "microphone";
pub const SERVICE_NAME: &str = "audio";

/// One stage of the audio pipeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StageKind {
	/// Decode/S16 to F32 sample conversion.
	Decode,
	/// Sample-rate conversion.
	Resample,
	/// Channel mix.
	Mix,
	/// Output sink to the DAC's S16 frames.
	Sink,
}

/// One pipeline stage with its format pair and bounded frame size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stage {
	pub kind: StageKind,
	pub input_format: u32,
	pub output_format: u32,
	pub max_frame_bytes: usize,
}

/// The audio service's pipeline: decode S16 to F32, resample, mix, then sink
/// back to S16 for the DAC. Recording uses the microphone capture gate.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AudioPipeline {
	pub name: &'static str,
	pub stages: [Option<Stage>; MAX_STAGES],
	pub count: usize,
	pub capture: &'static str,
	pub capture_required: bool,
}

/// The audio pipeline descriptor the service registers on the media router.
pub fn pipeline() -> AudioPipeline {
	let stage = |kind, input_format, output_format| {
		Some(Stage {
			kind,
			input_format,
			output_format,
			max_frame_bytes: MAX_FRAME_BYTES,
		})
	};
	AudioPipeline {
		name: SERVICE_NAME,
		stages: [
			stage(StageKind::Decode, FORMAT_PCM_S16_LE, FORMAT_PCM_F32_LE),
			stage(StageKind::Resample, FORMAT_PCM_F32_LE, FORMAT_PCM_F32_LE),
			stage(StageKind::Mix, FORMAT_PCM_F32_LE, FORMAT_PCM_F32_LE),
			stage(StageKind::Sink, FORMAT_PCM_F32_LE, FORMAT_PCM_S16_LE),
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
	fn audio_pipeline_stages_chain_formats_and_bounds() {
		let p = pipeline();
		assert_eq!(p.name, "audio");
		assert_eq!(p.count, MAX_STAGES);
		assert!(p.count <= MAX_STAGES);
		let mut prev_out: Option<u32> = None;
		let mut used = 0usize;
		for slot in p.stages.iter().flatten() {
			used += 1;
			assert!(matches!(
				slot.input_format,
				FORMAT_PCM_S16_LE | FORMAT_PCM_F32_LE
			));
			assert!(matches!(
				slot.output_format,
				FORMAT_PCM_S16_LE | FORMAT_PCM_F32_LE
			));
			assert!(slot.max_frame_bytes > 0 && slot.max_frame_bytes <= MAX_FRAME_BYTES);
			if let Some(out) = prev_out {
				assert_eq!(slot.input_format, out, "each stage consumes the previous output");
			}
			prev_out = Some(slot.output_format);
		}
		assert_eq!(used, p.count);
		assert_eq!(p.stages[0].unwrap().input_format, FORMAT_PCM_S16_LE);
		assert_eq!(
			p.stages[p.count - 1].unwrap().output_format,
			FORMAT_PCM_S16_LE
		);
		assert_eq!(p.capture, "microphone");
		assert!(!p.capture_required, "playback needs no capture grant");
	}
}
