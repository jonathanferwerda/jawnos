use j_media::{FORMAT_PCM_F32_LE, FORMAT_PCM_S16_LE, FORMAT_VIDEO_RGBA8};
use j_media_router::{CaptureDevice, MediaRouter, PermissionGate, PipelineKind, RouterError};

#[test]
fn engine_pipelines_register_under_the_privacy_gate_and_revoke() {
	let mut router = MediaRouter::new();
	let mut gate = PermissionGate::new();
	gate.allow_service(1, CaptureDevice::Microphone).unwrap();
	// The audio service registers its record (mic) and playback pipelines.
	let a1 = router
		.register_pipeline(
			&gate,
			1,
			PipelineKind::AudioDecode,
			FORMAT_PCM_S16_LE,
			FORMAT_PCM_F32_LE,
			Some(CaptureDevice::Microphone),
		)
		.unwrap();
	assert_eq!(router.pipeline(a1).unwrap().kind, PipelineKind::AudioDecode);
	assert_eq!(
		router.pipeline(a1).unwrap().capture,
		Some(CaptureDevice::Microphone)
	);
	let a2 = router
		.register_pipeline(
			&gate,
			1,
			PipelineKind::AudioEncode,
			FORMAT_PCM_F32_LE,
			FORMAT_PCM_S16_LE,
			None,
		)
		.unwrap();
	assert_ne!(a1, a2);
	assert_eq!(router.pipelines_of(1), 2);
	// The video service: a camera capture pipeline is refused by the gate; a
	// plain render pipeline registers.
	assert_eq!(
		router.register_pipeline(
			&gate,
			2,
			PipelineKind::VideoDecode,
			FORMAT_VIDEO_RGBA8,
			FORMAT_VIDEO_RGBA8,
			Some(CaptureDevice::Camera),
		),
		Err(RouterError::CaptureDenied)
	);
	let v1 = router
		.register_pipeline(
			&gate,
			2,
			PipelineKind::VideoRender,
			FORMAT_VIDEO_RGBA8,
			FORMAT_VIDEO_RGBA8,
			None,
		)
		.unwrap();
	assert_eq!(router.pipelines_of(2), 1);
	// Format family mismatch and zero service are refused.
	assert_eq!(
		router.register_pipeline(
			&gate,
			1,
			PipelineKind::AudioDecode,
			FORMAT_VIDEO_RGBA8,
			FORMAT_PCM_S16_LE,
			None,
		),
		Err(RouterError::BadFormat)
	);
	assert_eq!(
		router.register_pipeline(
			&gate,
			0,
			PipelineKind::AudioDecode,
			FORMAT_PCM_S16_LE,
			FORMAT_PCM_S16_LE,
			None,
		),
		Err(RouterError::NoAuthority)
	);
	// Revoke paths: the audio service's pipelines go, the video's stay.
	assert_eq!(router.revoke_pipelines(1), 2);
	assert_eq!(router.pipelines_of(1), 0);
	assert!(router.pipeline(a1).is_none());
	assert_eq!(
		router.pipeline(v1).unwrap().kind,
		PipelineKind::VideoRender
	);
	assert_eq!(router.pipeline_count(), 1);
	assert_eq!(router.revoke_pipelines(2), 1);
	assert_eq!(router.pipeline_count(), 0);
	// Bounded table: MAX_PIPELINES (8) live pipelines, the 9th is refused.
	for _ in 0..8 {
		router
			.register_pipeline(
				&gate,
				1,
				PipelineKind::AudioDecode,
				FORMAT_PCM_S16_LE,
				FORMAT_PCM_S16_LE,
				None,
			)
			.unwrap();
	}
	assert_eq!(
		router.register_pipeline(
			&gate,
			1,
			PipelineKind::AudioDecode,
			FORMAT_PCM_S16_LE,
			FORMAT_PCM_S16_LE,
			None,
		),
		Err(RouterError::TableFull)
	);
}
