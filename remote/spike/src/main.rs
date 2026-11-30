// Endpoint spike for the Windows remote-desktop agent.
//
// Three entry points:
//   (no args)    usage only: no capture, no input injection, no socket.
//   --probe      the size/link probe. Every path is referenced so the linker
//                keeps it; run `cargo build --release --target
//                x86_64-pc-windows-gnu`, then compare with/without the
//                `windows-capture` feature to price the capture pipeline.
//   --selftest   execute the contract's conformance half (docs section 9):
//                capture N frames from the primary monitor, JPEG-encode each,
//                and report timing. Windows only.
//
// The host build (`cargo check` / `cargo test` on Linux) compiles only the
// argument handling and the non-Windows selftest refusal; `windows` and
// `windows-capture` are target-gated in Cargo.toml.

use std::hint::black_box;
use std::process::ExitCode;

const USAGE: &str = "\
remote-spike — JawnOS remote desktop endpoint spike

usage:
  remote-spike                  show this help
  remote-spike --probe          size/link probe; no capture, no socket
  remote-spike --selftest [--frames N] [--json]
                                capture N frames (default 60) from the primary
                                monitor on Windows and report capture/encode
                                timing; --json prints one JSON object
";

#[derive(Debug, PartialEq, Eq)]
enum Mode {
	Help,
	Probe,
	Selftest { frames: usize, json: bool },
}

fn parse_args(args: &[String]) -> Result<Mode, String> {
	let Some(first) = args.first() else {
		return Ok(Mode::Help);
	};
	match first.as_str() {
		"-h" | "--help" | "help" => Ok(Mode::Help),
		"--probe" => {
			if let Some(extra) = args.get(1) {
				return Err(format!("unexpected argument after --probe: {extra}"));
			}
			Ok(Mode::Probe)
		}
		"--selftest" => {
			let mut frames = 60usize;
			let mut json = false;
			let mut i = 1;
			while i < args.len() {
				match args[i].as_str() {
					"--json" => {
						json = true;
						i += 1;
					}
					"--frames" => {
						let value = args
							.get(i + 1)
							.ok_or_else(|| "--frames needs a value".to_string())?;
						frames = value
							.parse::<usize>()
							.map_err(|_| format!("--frames: not a number: {value}"))?;
						if frames == 0 {
							return Err("--frames must be at least 1".to_string());
						}
						i += 2;
					}
					other => return Err(format!("unknown --selftest option: {other}")),
				}
			}
			Ok(Mode::Selftest { frames, json })
		}
		other => Err(format!("unknown argument: {other}")),
	}
}

fn main() -> ExitCode {
	let args: Vec<String> = std::env::args().skip(1).collect();
	let mode = match parse_args(&args) {
		Ok(mode) => mode,
		Err(error) => {
			eprintln!("remote-spike: {error}");
			eprint!("\n{USAGE}");
			return ExitCode::from(64);
		}
	};

	match mode {
		Mode::Help => {
			print!("{USAGE}");
			ExitCode::SUCCESS
		}
		Mode::Probe => {
			probe();
			ExitCode::SUCCESS
		}
		Mode::Selftest { frames, json } => run_selftest_mode(frames, json),
	}
}

fn run_selftest_mode(frames: usize, json: bool) -> ExitCode {
	#[cfg(all(windows, feature = "windows-capture"))]
	{
		match selftest::run(frames, json) {
			Ok(()) => ExitCode::SUCCESS,
			Err(error) => {
				eprintln!("selftest: {error}");
				ExitCode::from(1)
			}
		}
	}
	#[cfg(all(windows, not(feature = "windows-capture")))]
	{
		let _ = (frames, json);
		eprintln!("selftest needs the windows-capture feature (enabled by default)");
		ExitCode::from(2)
	}
	#[cfg(not(windows))]
	{
		let _ = (frames, json);
		eprintln!("selftest needs Windows (Windows Graphics Capture)");
		ExitCode::from(2)
	}
}

// Size/link probe. Never runs unless --probe was asked for: no capture, no
// input injection, no socket in the no-argument path.
fn probe() {
	// Capture -> JPEG, the checkpoint's frame path.
	let mut out: Vec<u8> = Vec::new();
	let enc = jpeg_encoder::Encoder::new(&mut out, 75);
	let frame = vec![0u8; 1280 * 720 * 3];
	let _ = enc.encode(&frame, 1280, 720, jpeg_encoder::ColorType::Rgb);
	black_box(out.len());

	// Control plane: the action JSON and the signalling frame.
	let line = serde_json::json!({ "type": "input", "x": 0.5, "y": 0.25 });
	black_box(serde_json::to_string(&line).unwrap_or_default());

	// Input injection: link SendInput and its struct without constructing one.
	#[cfg(windows)]
	unsafe {
		use windows::Win32::UI::Input::KeyboardAndMouse::{INPUT, SendInput};
		black_box(SendInput(&[], std::mem::size_of::<INPUT>() as i32));
	}

	// Force the async transport (tokio + tungstenite + TLS) into the binary.
	let rt = tokio::runtime::Builder::new_current_thread()
		.enable_all()
		.build()
		.expect("runtime");
	black_box(rt.block_on(async {
		let _ = tokio_tungstenite::connect_async("wss://127.0.0.1:1/").await;
	}));

	// WGC capture, the heaviest optional dependency.
	#[cfg(all(windows, feature = "windows-capture"))]
	wgc::force();

	// WebRTC, if it is ever worth the bytes over JPEG-over-WS.
	#[cfg(feature = "str0m")]
	{
		let mut rtc = str0m::RtcConfig::new().build(std::time::Instant::now());
		let addr = std::net::SocketAddr::from(([127, 0, 0, 1], 9));
		if let Ok(candidate) = str0m::Candidate::host(addr, "udp") {
			let _ = rtc.add_local_candidate(candidate);
		}
		black_box(rtc.poll_output());
	}
}

// Force the WGC pipeline into the probe binary when the feature is on.
#[cfg(all(windows, feature = "windows-capture"))]
mod wgc {
	use windows_capture::capture::{Context, GraphicsCaptureApiHandler};
	use windows_capture::frame::Frame;
	use windows_capture::graphics_capture_api::InternalCaptureControl;

	pub struct Dummy;

	impl GraphicsCaptureApiHandler for Dummy {
		type Flags = ();
		type Error = Box<dyn std::error::Error + Send + Sync>;

		fn new(_ctx: Context<Self::Flags>) -> Result<Self, Self::Error> {
			Ok(Dummy)
		}

		fn on_frame_arrived(
			&mut self,
			_frame: &mut Frame,
			_control: InternalCaptureControl,
		) -> Result<(), Self::Error> {
			Ok(())
		}
	}

	// Construct the settings and take the address of the real start path so
	// LTO cannot drop the D3D11/frame pipeline. The address is referenced, not
	// called: --probe measures the binary, it does not open a capture session.
	pub fn force() {
		use windows_capture::capture::GraphicsCaptureApiError;
		use windows_capture::monitor::Monitor;
		use windows_capture::settings::{
			ColorFormat, CursorCaptureSettings, DirtyRegionSettings, DrawBorderSettings,
			MinimumUpdateIntervalSettings, SecondaryWindowSettings, Settings,
		};

		type Error = Box<dyn std::error::Error + Send + Sync>;
		type Start = fn(Settings<(), Monitor>) -> Result<(), GraphicsCaptureApiError<Error>>;

		let monitor = match Monitor::primary() {
			Ok(monitor) => monitor,
			Err(_) => return,
		};
		let settings = Settings::new(
			monitor,
			CursorCaptureSettings::Default,
			DrawBorderSettings::Default,
			SecondaryWindowSettings::Default,
			MinimumUpdateIntervalSettings::Default,
			DirtyRegionSettings::Default,
			ColorFormat::Rgba8,
			(),
		);
		let start: Start = Dummy::start::<Monitor>;
		std::hint::black_box((settings, start));
	}
}

// --selftest: the executable half of the protocol's conformance section.
// Captures the primary monitor, JPEG-encodes every frame, and reports the
// inter-frame interval (capture), encode time, bytes per frame, and fps.
#[cfg(all(windows, feature = "windows-capture"))]
mod selftest {
	use std::sync::{Arc, Mutex};
	use std::time::Instant;

	use windows_capture::capture::{Context, GraphicsCaptureApiHandler};
	use windows_capture::frame::Frame;
	use windows_capture::graphics_capture_api::InternalCaptureControl;
	use windows_capture::monitor::Monitor;
	use windows_capture::settings::{
		ColorFormat, CursorCaptureSettings, DirtyRegionSettings, DrawBorderSettings,
		MinimumUpdateIntervalSettings, SecondaryWindowSettings, Settings,
	};

	const JPEG_QUALITY: u8 = 75;

	#[derive(Default)]
	struct Stats {
		target: usize,
		frames: usize,
		intervals_ms: Vec<f64>,
		encode_ms: Vec<f64>,
		bytes: Vec<usize>,
		width: u32,
		height: u32,
		first_at: Option<Instant>,
		last_at: Option<Instant>,
	}

	#[derive(Clone)]
	struct Flags {
		stats: Arc<Mutex<Stats>>,
	}

	struct Capture {
		stats: Arc<Mutex<Stats>>,
		scratch: Vec<u8>,
	}

	impl GraphicsCaptureApiHandler for Capture {
		type Flags = Flags;
		type Error = Box<dyn std::error::Error + Send + Sync>;

		fn new(ctx: Context<Self::Flags>) -> Result<Self, Self::Error> {
			Ok(Self {
				stats: ctx.flags.stats,
				scratch: Vec::new(),
			})
		}

		fn on_frame_arrived(
			&mut self,
			frame: &mut Frame,
			control: InternalCaptureControl,
		) -> Result<(), Self::Error> {
			let arrived = Instant::now();

			let buffer = frame.buffer()?;
			let width = buffer.width();
			let height = buffer.height();
			let bgra = buffer.as_nopadding_buffer(&mut self.scratch);

			let mut jpeg = Vec::new();
			let encode_start = Instant::now();
			jpeg_encoder::Encoder::new(&mut jpeg, JPEG_QUALITY)
				.encode(bgra, width as u16, height as u16, jpeg_encoder::ColorType::Bgra)
				.map_err(|error| format!("jpeg encode: {error}"))?;
			let encode_ms = encode_start.elapsed().as_secs_f64() * 1000.0;

			let mut stats = self
				.stats
				.lock()
				.map_err(|_| "stats lock poisoned".to_string())?;
			match stats.last_at {
				Some(last) => stats
					.intervals_ms
					.push((arrived - last).as_secs_f64() * 1000.0),
				None => stats.first_at = Some(arrived),
			}
			stats.last_at = Some(arrived);
			stats.encode_ms.push(encode_ms);
			stats.bytes.push(jpeg.len());
			stats.width = width;
			stats.height = height;
			stats.frames += 1;
			let done = stats.frames >= stats.target;
			drop(stats);

			if done {
				control.stop();
			}
			Ok(())
		}
	}

	pub fn run(target: usize, json: bool) -> Result<(), String> {
		let stats = Arc::new(Mutex::new(Stats {
			target,
			..Stats::default()
		}));

		let monitor = Monitor::primary().map_err(|error| format!("primary monitor: {error}"))?;
		let settings = Settings::new(
			monitor,
			CursorCaptureSettings::Default,
			DrawBorderSettings::Default,
			SecondaryWindowSettings::Default,
			MinimumUpdateIntervalSettings::Default,
			DirtyRegionSettings::Default,
			ColorFormat::Bgra8,
			Flags {
				stats: Arc::clone(&stats),
			},
		);

		Capture::start(settings).map_err(|error| format!("capture: {error}"))?;

		let stats = stats.lock().map_err(|_| "stats lock poisoned".to_string())?;
		report(&stats, json);
		Ok(())
	}

	fn mean(values: &[f64]) -> f64 {
		if values.is_empty() {
			0.0
		} else {
			values.iter().sum::<f64>() / values.len() as f64
		}
	}

	fn p95(values: &[f64]) -> f64 {
		if values.is_empty() {
			return 0.0;
		}
		let mut sorted = values.to_vec();
		sorted.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
		let index = ((sorted.len() as f64 * 0.95).ceil() as usize)
			.saturating_sub(1)
			.min(sorted.len() - 1);
		sorted[index]
	}

	fn report(stats: &Stats, json: bool) {
		let capture_mean = mean(&stats.intervals_ms);
		let capture_p95 = p95(&stats.intervals_ms);
		let encode_mean = mean(&stats.encode_ms);
		let bytes_mean = if stats.bytes.is_empty() {
			0.0
		} else {
			stats.bytes.iter().sum::<usize>() as f64 / stats.bytes.len() as f64
		};
		let elapsed_ms = match (stats.first_at, stats.last_at) {
			(Some(first), Some(last)) => (last - first).as_secs_f64() * 1000.0,
			_ => 0.0,
		};
		let fps = if capture_mean > 0.0 {
			1000.0 / capture_mean
		} else {
			0.0
		};

		if json {
			let summary = serde_json::json!({
				"frames": stats.frames,
				"width": stats.width,
				"height": stats.height,
				"capture_ms": { "mean": capture_mean, "p95": capture_p95 },
				"encode_ms": { "mean": encode_mean },
				"bytes_per_frame": bytes_mean,
				"fps": fps,
				"elapsed_ms": elapsed_ms,
			});
			println!("{summary}");
		} else {
			println!("frames:      {}", stats.frames);
			println!("size:        {}x{}", stats.width, stats.height);
			println!("capture ms:  mean {capture_mean:.2}  p95 {capture_p95:.2}");
			println!("encode ms:   mean {encode_mean:.2}");
			println!("bytes/frame: {bytes_mean:.0}");
			println!("fps:         {fps:.1}");
		}
	}
}
