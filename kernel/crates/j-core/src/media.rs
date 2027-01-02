//! J media mechanisms and ring-3 media services (`docs/j-kernel.md` Slice 6).
//!
//! The kernel owns the media mechanisms — the user-space media router graph
//! (`j-media-router`), the zero-copy buffer table, audio DMA rings, the media
//! clock and device power states — and exposes them to privileged ring-3
//! services through capability-gated syscalls (17–24, `CAP_MEDIA`):
//!
//! - 17 `j_media_endpoint(kind, format, caps)`: register an endpoint owned by
//!   the calling service (the service id is the pid, no ambient authority);
//! - 18 `j_media_connect(from, to, caps)`: connect two endpoints the caller
//!   owns, both tokens checked, formats must match (no codec in the router);
//! - 19 `j_media_buffer(length, format, caps)`: create a buffer descriptor
//!   owned by the caller (metadata only, no payload bytes);
//! - 20 `j_media_route(edge, handle, caps)`: route the caller's buffer along
//!   its edge, delegating a read-only consumer grant in the buffer table;
//! - 21 `j_media_check(handle, caps)`: 0 when the caller holds the delegated
//!   read grant, `E_NOT_FOUND` otherwise;
//! - 22 `j_media_ring(capacity, frame_size, caps)`: the caller's audio DMA ring;
//! - 23 `j_media_ring_push(frames, caps)`: queue frames in the caller's ring;
//! - 24 `j_media_capture(device, caps)`: grant a capture device (microphone 0,
//!   camera 1, screen 2) only when the kernel's permission gate allows it
//!   (`E_CAPTURE_DENIED` otherwise).
//!
//! `boot_if_present()` runs the QEMU proof when fw_cfg `opt/j/media` is set:
//! it plants the privacy filter's consent (microphone to the audio service
//! only), spawns the audio service (pid 1, `PRIO_MEDIA_RT`, real-time class)
//! and the video service (pid 2), checks both registered their endpoints,
//! routed a zero-copy buffer and checked the consumer grant, checks the
//! audio service was granted the microphone and refused the camera and the
//! video service was refused capture, plays 64 frames from the audio DMA ring
//! while the service keeps pushing, and advances the media clock and device
//! power state. Every value is validated; a failure prints
//! `J: media FAIL <why>` and never panics.
use core::arch::global_asm;
use core::cell::UnsafeCell;
use core::fmt::Write;
use core::ptr;
use crate::priority;
use crate::ring3;
use crate::sched;
use crate::serial;
use j_media::{BufferSpec, DevicePower, DmaRing, MediaClock, MediaError, PowerState};
use j_media_router::{CaptureDevice, EndpointKind, MediaRouter, PermissionGate, RouterError};

/// Capability bit a ring-3 process must present for the media syscalls.
pub const CAP_MEDIA: u32 = 0x0010_0000;
/// Media syscall numbers (display uses 14–16, net 10–13).
pub const SYS_MEDIA_ENDPOINT: u64 = 17;
pub const SYS_MEDIA_CONNECT: u64 = 18;
pub const SYS_MEDIA_BUFFER: u64 = 19;
pub const SYS_MEDIA_ROUTE: u64 = 20;
pub const SYS_MEDIA_CHECK: u64 = 21;
pub const SYS_MEDIA_RING: u64 = 22;
pub const SYS_MEDIA_RING_PUSH: u64 = 23;
pub const SYS_MEDIA_CAPTURE: u64 = 24;

const E_MEDIA_DENIED: i64 = -3;
const E_NO_CAPABILITY: i64 = -11;
const E_OUT_OF_RANGE: i64 = -12;
const E_NOT_FOUND: i64 = -13;
const E_CAPTURE_DENIED: i64 = -14;

const MEDIA_SERVICE_AUDIO: u32 = 1;
const MEDIA_SERVICE_VIDEO: u32 = 2;
const AUDIO_BUFFER_BYTES: u64 = 48000;
const VIDEO_BUFFER_BYTES: u64 = 32768;
const PLAY_FRAMES: u64 = 64;
const POWER_IDLE_TICKS: u32 = 8;

const MAX_MEDIA_BUFFERS: usize = 8;
const MAX_RINGS: usize = 4;

#[derive(Clone, Copy)]
struct RingSlot {
	service: u16,
	ring: DmaRing,
}

#[derive(Clone, Copy)]
struct BufferRecord {
	service: u16,
	handle: u32,
	token: u64,
	format: u32,
}

struct Inner {
	router: MediaRouter,
	gate: PermissionGate,
	rings: [Option<RingSlot>; MAX_RINGS],
	buffers: [Option<BufferRecord>; MAX_MEDIA_BUFFERS],
	power: Option<DevicePower>,
	clock: Option<MediaClock>,
	running: bool,
}

impl Inner {
	const fn new() -> Inner {
		Inner {
			router: MediaRouter::new(),
			gate: PermissionGate::new(),
			rings: [None, None, None, None],
			buffers: [None, None, None, None, None, None, None, None],
			power: None,
			clock: None,
			running: false,
		}
	}
}

// Safety invariant for the `&'static mut Inner` returned by `state()`: the
// media mechanism is only ever touched by (a) the int 0x80 syscall gate on
// the single BSP hart, where the media syscalls (17-24) never yield and run
// with preemption masked for the duration, so no two media syscalls overlap a
// live `&mut Inner`, and (b) the boot-time `boot_if_present` proof, which
// runs before any user service or scheduler thread exists. Never call
// `state()` from an interrupt handler or another hart; if a second hart or a
// preemptible caller ever touches media state, replace this with a lock.
struct Global(UnsafeCell<Inner>);
unsafe impl Sync for Global {}

static STATE: Global = Global(UnsafeCell::new(Inner::new()));

fn state() -> &'static mut Inner {
	unsafe { &mut *STATE.0.get() }
}

fn media_errno(error: MediaError) -> i64 {
	match error {
		MediaError::TableFull | MediaError::NoDescriptor => E_NOT_FOUND,
		MediaError::RightsDenied | MediaError::WrongService | MediaError::BadToken => E_MEDIA_DENIED,
		_ => E_OUT_OF_RANGE,
	}
}

fn router_errno(error: RouterError) -> i64 {
	match error {
		RouterError::CaptureDenied => E_CAPTURE_DENIED,
		RouterError::NoAuthority
		| RouterError::DuplicateGrant
		| RouterError::DuplicateEdge
		| RouterError::FormatMismatch
		| RouterError::BadFormat => E_MEDIA_DENIED,
		RouterError::TableFull | RouterError::NoEndpoint | RouterError::NoEdge | RouterError::NoGrant => E_NOT_FOUND,
		RouterError::Buffer(e) => media_errno(e),
	}
}

fn endpoint_kind(raw: u64) -> Option<EndpointKind> {
	match raw {
		0 => Some(EndpointKind::AppStream),
		1 => Some(EndpointKind::AudioOut),
		2 => Some(EndpointKind::AudioIn),
		3 => Some(EndpointKind::VideoOut),
		4 => Some(EndpointKind::VideoIn),
		5 => Some(EndpointKind::Camera),
		6 => Some(EndpointKind::Screen),
		7 => Some(EndpointKind::Microphone),
		_ => None,
	}
}

fn capture_device(raw: u64) -> Option<CaptureDevice> {
	match raw {
		0 => Some(CaptureDevice::Microphone),
		1 => Some(CaptureDevice::Camera),
		2 => Some(CaptureDevice::Screen),
		_ => None,
	}
}

/// syscall 17: register an endpoint owned by the calling service.
pub fn sys_endpoint(pid: usize, kind: u64, format: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_MEDIA == 0 {
		return E_NO_CAPABILITY;
	}
	let kind = match endpoint_kind(kind) {
		Some(k) => k,
		None => return E_OUT_OF_RANGE,
	};
	if format > u32::MAX as u64 {
		return E_OUT_OF_RANGE;
	}
	match state().router.register(kind, format as u32, pid as u16) {
		Ok((id, _token)) => id as i64,
		Err(e) => router_errno(e),
	}
}

/// syscall 18: connect two endpoints the caller owns.
pub fn sys_connect(pid: usize, from: u64, to: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_MEDIA == 0 {
		return E_NO_CAPABILITY;
	}
	if from > u16::MAX as u64 || to > u16::MAX as u64 {
		return E_OUT_OF_RANGE;
	}
	let inner = state();
	let a = match inner.router.endpoint(from as u16) {
		Some(e) => *e,
		None => return E_NOT_FOUND,
	};
	let b = match inner.router.endpoint(to as u16) {
		Some(e) => *e,
		None => return E_NOT_FOUND,
	};
	if a.service != pid as u16 || b.service != pid as u16 {
		return E_MEDIA_DENIED;
	}
	match inner.router.connect(a.id, b.id, a.token(), b.token()) {
		Ok(edge) => edge as i64,
		Err(e) => router_errno(e),
	}
}

/// syscall 19: create a buffer descriptor owned by the calling service.
pub fn sys_buffer(pid: usize, length: u64, format: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_MEDIA == 0 {
		return E_NO_CAPABILITY;
	}
	if length == 0 || length > (1 << 20) || format > u32::MAX as u64 {
		return E_OUT_OF_RANGE;
	}
	let inner = state();
	let slot = match inner.buffers.iter().position(|b| b.is_none()) {
		Some(s) => s,
		None => return E_NOT_FOUND,
	};
	// The base is a descriptor tag in this metadata-only model, never
	// dereferenced: it must be mapped through an IOMMU (j_media::dac::IommuMap)
	// before it can become a real DMA address.
	let base = 0x1000_0000u64 + (pid as u64) * 0x10_0000 + (slot as u64) * 0x1000;
	let spec = BufferSpec {
		base,
		offset: 0,
		length,
		format_tag: format as u32,
		stride: 0,
		owner: pid as u16,
		valid_start: 0,
		valid_end: length,
	};
	match inner.router.buffers_mut().create(spec) {
		Ok((handle, token)) => {
			inner.buffers[slot] = Some(BufferRecord { service: pid as u16, handle, token, format: format as u32 });
			handle as i64
		}
		Err(e) => media_errno(e),
	}
}

/// syscall 20: route the caller's buffer along one of the caller's edges.
pub fn sys_route(pid: usize, edge: u64, handle: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_MEDIA == 0 {
		return E_NO_CAPABILITY;
	}
	let edge_index = match usize::try_from(edge) {
		Ok(index) => index,
		Err(_) => return E_OUT_OF_RANGE,
	};
	if handle > u32::MAX as u64 {
		return E_OUT_OF_RANGE;
	}
	let inner = state();
	let e = match inner.router.edge(edge_index) {
		Some(e) => *e,
		None => return E_NOT_FOUND,
	};
	let from = match inner.router.endpoint(e.from) {
		Some(x) => *x,
		None => return E_NOT_FOUND,
	};
	if from.service != pid as u16 {
		return E_MEDIA_DENIED;
	}
	let record = match inner
		.buffers
		.iter()
		.flatten()
		.find(|b| b.service == pid as u16 && b.handle == handle as u32)
	{
		Some(b) => *b,
		None => return E_NOT_FOUND,
	};
	let _ = record.format;
	match inner.router.route(edge_index, from.token(), record.token, handle as u32) {
		Ok(_delivery) => 0,
		Err(e) => router_errno(e),
	}
}

/// syscall 21: 0 when the caller holds the delegated read grant for `handle`.
pub fn sys_check(pid: usize, handle: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_MEDIA == 0 {
		return E_NO_CAPABILITY;
	}
	if handle > u32::MAX as u64 {
		return E_OUT_OF_RANGE;
	}
	match state().router.consumer_check(pid as u16, handle as u32) {
		Some(_desc) => 0,
		None => E_NOT_FOUND,
	}
}

/// syscall 22: create the calling service's audio DMA ring.
pub fn sys_ring(pid: usize, capacity: u64, frame_size: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_MEDIA == 0 {
		return E_NO_CAPABILITY;
	}
	if capacity == 0 || capacity > 4096 || frame_size == 0 || frame_size > 4096 {
		return E_OUT_OF_RANGE;
	}
	let inner = state();
	if inner.rings.iter().flatten().any(|r| r.service == pid as u16) {
		return E_MEDIA_DENIED;
	}
	let slot = match inner.rings.iter().position(|r| r.is_none()) {
		Some(s) => s,
		None => return E_NOT_FOUND,
	};
	match DmaRing::new(capacity as u32, frame_size as u32) {
		Ok(ring) => {
			inner.rings[slot] = Some(RingSlot { service: pid as u16, ring });
			0
		}
		Err(e) => media_errno(e),
	}
}

/// syscall 23: queue `frames` frames in the caller's audio DMA ring.
pub fn sys_ring_push(pid: usize, frames: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_MEDIA == 0 {
		return E_NO_CAPABILITY;
	}
	if frames == 0 || frames > 4096 {
		return E_OUT_OF_RANGE;
	}
	let inner = state();
	let slot = match inner.rings.iter().position(|r| matches!(r, Some(x) if x.service == pid as u16)) {
		Some(s) => s,
		None => return E_NOT_FOUND,
	};
	let ring = match inner.rings[slot].as_mut() {
		Some(r) => &mut r.ring,
		None => return E_NOT_FOUND,
	};
	match ring.fill(frames as u32) {
		Ok(pos) => pos as i64,
		Err(e) => media_errno(e),
	}
}

/// syscall 24: grant a capture device to the caller through the permission gate.
pub fn sys_capture(pid: usize, device: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_MEDIA == 0 {
		return E_NO_CAPABILITY;
	}
	let device = match capture_device(device) {
		Some(d) => d,
		None => return E_OUT_OF_RANGE,
	};
	let inner = state();
	let gate = inner.gate;
	match inner.router.grant_device(device, pid as u16, &gate) {
		Ok(()) => 0,
		Err(RouterError::CaptureDenied) => E_CAPTURE_DENIED,
		Err(e) => router_errno(e),
	}
}

// Ring-3 media services. rdi = data page VA, rsi = unused, rdx = caps. The
// data page collects the syscall results as u64s:
// 0 app-stream endpoint, 1 sink endpoint, 2 edge, 3 buffer handle, 4 route
// result, 5 check result, 6 capture mic, 7 capture camera, 8 ring result,
// 9 phase (1 = setup done), 10 ring pushes.
global_asm!(
	r#"
.section .text

.p2align 4
.global j_media_audio_program
.global j_media_audio_program_end
j_media_audio_program:
    jmp .Lj_med_audio_main

.p2align 4
.Lj_med_audio_main:
    mov r12, rdi
    mov r13, rdx
    // endpoint 0: AppStream, PCM S16 LE (0x101)
    mov eax, 17
    xor edi, edi
    mov esi, 0x101
    mov rdx, r13
    int 0x80
    mov [r12 + 0], rax
    // endpoint 1: AudioOut, PCM S16 LE
    mov eax, 17
    mov edi, 1
    mov esi, 0x101
    mov rdx, r13
    int 0x80
    mov [r12 + 8], rax
    // connect(0, 1)
    mov eax, 18
    mov rdi, [r12 + 0]
    mov rsi, [r12 + 8]
    mov rdx, r13
    int 0x80
    mov [r12 + 16], rax
    // buffer(48000, 0x101)
    mov eax, 19
    mov edi, 48000
    mov esi, 0x101
    mov rdx, r13
    int 0x80
    mov [r12 + 24], rax
    // route(edge, handle)
    mov eax, 20
    mov rdi, [r12 + 16]
    mov rsi, [r12 + 24]
    mov rdx, r13
    int 0x80
    mov [r12 + 32], rax
    // check(handle)
    mov eax, 21
    mov rdi, [r12 + 24]
    mov rsi, r13
    int 0x80
    mov [r12 + 40], rax
    // capture(microphone) - the authorised service
    mov eax, 24
    xor edi, edi
    mov rsi, r13
    int 0x80
    mov [r12 + 48], rax
    // capture(camera) - not authorised
    mov eax, 24
    mov edi, 1
    mov rsi, r13
    int 0x80
    mov [r12 + 56], rax
    // ring(64 frames, 4 bytes)
    mov eax, 22
    mov edi, 64
    mov esi, 4
    mov rdx, r13
    int 0x80
    mov [r12 + 64], rax
    mov qword ptr [r12 + 72], 1
.Lj_med_audio_loop:
    mov eax, 23
    mov edi, 8
    mov rsi, r13
    int 0x80
    test rax, rax
    js .Lj_med_audio_yield
    inc qword ptr [r12 + 80]
.Lj_med_audio_yield:
    mov eax, 0
    int 0x80
    jmp .Lj_med_audio_loop
j_media_audio_program_end:

.p2align 4
.global j_media_video_program
.global j_media_video_program_end
j_media_video_program:
    jmp .Lj_med_video_main

.p2align 4
.Lj_med_video_main:
    mov r12, rdi
    mov r13, rdx
    // endpoint 0: AppStream, RGBA8 (0x201)
    mov eax, 17
    xor edi, edi
    mov esi, 0x201
    mov rdx, r13
    int 0x80
    mov [r12 + 0], rax
    // endpoint 1: VideoOut, RGBA8
    mov eax, 17
    mov edi, 3
    mov esi, 0x201
    mov rdx, r13
    int 0x80
    mov [r12 + 8], rax
    // connect(0, 1)
    mov eax, 18
    mov rdi, [r12 + 0]
    mov rsi, [r12 + 8]
    mov rdx, r13
    int 0x80
    mov [r12 + 16], rax
    // buffer(32768, 0x201)
    mov eax, 19
    mov edi, 32768
    mov esi, 0x201
    mov rdx, r13
    int 0x80
    mov [r12 + 24], rax
    // route(edge, handle)
    mov eax, 20
    mov rdi, [r12 + 16]
    mov rsi, [r12 + 24]
    mov rdx, r13
    int 0x80
    mov [r12 + 32], rax
    // check(handle)
    mov eax, 21
    mov rdi, [r12 + 24]
    mov rsi, r13
    int 0x80
    mov [r12 + 40], rax
    // capture(microphone) - not authorised for the video service
    mov eax, 24
    xor edi, edi
    mov rsi, r13
    int 0x80
    mov [r12 + 48], rax
    mov qword ptr [r12 + 72], 1
.Lj_med_video_loop:
    mov eax, 0
    int 0x80
    jmp .Lj_med_video_loop
j_media_video_program_end:
"#
);

extern "C" {
	static j_media_audio_program: u8;
	static j_media_audio_program_end: u8;
	static j_media_video_program: u8;
	static j_media_video_program_end: u8;
}

fn slice_between(start: &u8, end: &u8) -> &'static [u8] {
	unsafe {
		let s = ptr::addr_of!(start) as u64;
		let e = ptr::addr_of!(end) as u64;
		core::slice::from_raw_parts(s as *const u8, e.saturating_sub(s) as usize)
	}
}

fn audio_program() -> &'static [u8] {
	let start = ptr::addr_of!(j_media_audio_program) as u64;
	let end = ptr::addr_of!(j_media_audio_program_end) as u64;
	unsafe { core::slice::from_raw_parts(start as *const u8, end.saturating_sub(start) as usize) }
}

fn video_program() -> &'static [u8] {
	let start = ptr::addr_of!(j_media_video_program) as u64;
	let end = ptr::addr_of!(j_media_video_program_end) as u64;
	unsafe { core::slice::from_raw_parts(start as *const u8, end.saturating_sub(start) as usize) }
}

fn facts_bytes(facts: &[u64; 16]) -> &[u8] {
	unsafe { core::slice::from_raw_parts(facts.as_ptr() as *const u8, facts.len() * 8) }
}

fn data_u64(pid: u32, index: usize) -> u64 {
	match ring3::data_frame(pid) {
		Some(phys) => unsafe { ptr::read_volatile((phys as *const u64).add(index)) },
		None => 0,
	}
}

/// Run the media service proof when fw_cfg `opt/j/media` is set (the
/// `scripts/j_kernel.pl --media` boot). Silent otherwise.
pub fn boot_if_present() {
	if state().running {
		return;
	}
	if crate::storage::fw_file("opt/j/media").is_none() {
		return;
	}
	state().running = true;
	if let Err(why) = run() {
		let _ = writeln!(serial::Console, "J: media FAIL {}", why);
	}
}

fn run() -> Result<(), &'static str> {
	*state() = Inner::new();
	state().running = true;
	// The privacy filter's consent: the audio service may open the microphone
	// and nothing else; the video service gets no capture device.
	state()
		.gate
		.allow_service(MEDIA_SERVICE_AUDIO as u16, CaptureDevice::Microphone)
		.map_err(|_| "permission gate")?;
	state().power = Some(DevicePower::new(8).map_err(|_| "device power")?);
	state().clock = Some(MediaClock::new(48000).map_err(|_| "media clock")?);

	crate::ring3::init();
	if !j_hal::x86::interrupts_enabled() {
		crate::arch::init_interrupts();
	}
	if !j_hal::x86::interrupts_enabled() {
		return Err("interrupts are not running");
	}
	sched::sched().init_main(priority::PRIO_HOUSE);
	ring3::reset_processes();
	// The kernel's boot proof thread runs in the mechanism band so it is not
	// starved by the RT-class audio service's yield loop.
	{
		let cpu = crate::smp::this_cpu();
		let s = sched::sched();
		let current = s.current_on(cpu);
		s.threads[current].base_priority = priority::PRIO_KERNEL;
		s.threads[current].effective_priority = priority::PRIO_KERNEL;
		s.threads[current].weight = priority::weight(priority::PRIO_KERNEL);
	}

	let caps = CAP_MEDIA as u64;
	let facts = [0u64; 16];
	// The video service sets up first so its one-shot setup is never starved
	// by the RT-class audio service's yield loop; its thread parks in a yield
	// loop afterwards.
	let video_thread = ring3::spawn_user(
		MEDIA_SERVICE_VIDEO,
		priority::PRIO_HOUSE,
		video_program(),
		facts_bytes(&facts),
		ring3::DATA_VA,
		0,
		caps,
	)?;
	let mut waited: u64 = 0;
	while data_u64(MEDIA_SERVICE_VIDEO, 9) < 1 {
		if waited >= 3000 {
			return Err("video service did not finish its setup");
		}
		sched::sleep_until(sched::now_tick() + 2);
		waited += 2;
	}
	let audio_thread = ring3::spawn_user(
		MEDIA_SERVICE_AUDIO,
		priority::PRIO_MEDIA_RT,
		audio_program(),
		facts_bytes(&facts),
		ring3::DATA_VA,
		0,
		caps,
	)?;
	// The audio service runs in the mechanism/RT band ahead of weighted work.
	if sched::sched().threads[audio_thread].base_priority != priority::PRIO_MEDIA_RT {
		return Err("audio service is not real-time class");
	}

	// Wait for the audio service to finish its setup sequence.
	let mut waited_audio: u64 = 0;
	while data_u64(MEDIA_SERVICE_AUDIO, 9) < 1 {
		if waited_audio >= 3000 {
			return Err("audio service did not finish its setup");
		}
		sched::sleep_until(sched::now_tick() + 2);
		waited_audio += 2;
	}

	let signed = |pid: u32, index: usize| data_u64(pid, index) as i64;
	// Audio service: endpoints, edge, buffer, route, read grant, capture.
	let audio = MEDIA_SERVICE_AUDIO;
	if signed(audio, 0) < 0 || signed(audio, 1) < 0 {
		return Err("audio endpoints refused");
	}
	if signed(audio, 2) < 0 {
		return Err("audio edge refused");
	}
	if signed(audio, 3) < 0 {
		return Err("audio buffer refused");
	}
	if signed(audio, 4) != 0 {
		return Err("audio route refused");
	}
	if signed(audio, 5) != 0 {
		return Err("audio consumer grant missing");
	}
	if signed(audio, 6) != 0 {
		return Err("audio microphone grant refused");
	}
	if signed(audio, 7) != E_CAPTURE_DENIED {
		return Err("audio camera capture was not denied");
	}
	if signed(audio, 8) != 0 {
		return Err("audio ring refused");
	}
	// Video service: its own endpoints, edge, buffer, route, read grant, and a
	// refused capture.
	let video = MEDIA_SERVICE_VIDEO;
	if signed(video, 2) < 0 || signed(video, 4) != 0 || signed(video, 5) != 0 {
		return Err("video route or grant refused");
	}
	if signed(video, 6) != E_CAPTURE_DENIED {
		return Err("video microphone capture was not denied");
	}

	// Play 64 frames from the audio DMA ring while the RT service keeps it
	// queued; the kernel stands in for the DAC interrupt consumer.
	let mut consumed: u64 = 0;
	let mut underruns: u32 = 0;
	let mut pushes_seen: u64 = 0;
	let mut waits: u64 = 0;
	while consumed < PLAY_FRAMES && waits < 3000 {
		let inner = state();
		let slot = inner
			.rings
			.iter()
			.position(|r| matches!(r, Some(x) if x.service == MEDIA_SERVICE_AUDIO as u16));
		if let Some(slot) = slot {
			if let Some(ring_slot) = inner.rings[slot].as_mut() {
				match ring_slot.ring.consume(2) {
					Ok(_) => consumed += 2,
					Err(MediaError::RingEmpty) => underruns += 1,
					Err(_) => return Err("audio ring consume failed"),
				}
			}
		}
		pushes_seen = data_u64(audio, 10);
		sched::sleep_until(sched::now_tick() + 2);
		waits += 2;
	}
	if consumed < PLAY_FRAMES {
		return Err("audio ring did not play 64 frames");
	}
	if pushes_seen == 0 {
		return Err("audio service never queued a frame");
	}

	// Advance the media clock by the played frames and exercise the device
	// power policy: idle ticks reach Suspended, resume returns to Active.
	let position = {
		let clock = state().clock.as_mut().ok_or("no media clock")?;
		clock.advance(consumed as u32)
	};
	let suspended_state = {
		let power = state().power.as_mut().ok_or("no device power")?;
		let _ = power.activity();
		for _ in 0..POWER_IDLE_TICKS {
			let _ = power.tick();
		}
		power.state()
	};
	if suspended_state != PowerState::Suspended {
		return Err("device power did not suspend");
	}
	let resumed_state = {
		let power = state().power.as_mut().ok_or("no device power")?;
		power.resume()
	};
	if resumed_state != PowerState::Active {
		return Err("device power did not resume");
	}

	// Engine port (job 00001369): interrupt-driven DAC playback with period
	// interrupts and underrun handling, the gated capture ring, the DMA-BUF
	// IOMMU mapping and the engine pipelines registered on the router.
	{
		use j_media::dac::{pcm_buffer_spec, AudioCapture, AudioDac, IommuMap, IrqOutcome};
		use j_media::{FORMAT_PCM_F32_LE, FORMAT_PCM_S16_LE, FORMAT_VIDEO_RGBA8, OP_READ, OP_WRITE};
		use j_media_router::PipelineKind;
		let mut dac = AudioDac::new(48_000, 64, 4, 16, FORMAT_PCM_S16_LE).map_err(|_| "dac new")?;
		dac.start().map_err(|_| "dac start")?;
		dac.queue(32).map_err(|_| "dac queue")?;
		if dac.tick_irq().map_err(|_| "dac irq")? != (IrqOutcome::Played { frames: 16 }) {
			return Err("dac period 1");
		}
		if dac.tick_irq().map_err(|_| "dac irq")? != (IrqOutcome::Played { frames: 16 }) {
			return Err("dac period 2");
		}
		if dac.tick_irq().map_err(|_| "dac irq")? != (IrqOutcome::Underrun { frames: 0, silence: 16 }) {
			return Err("dac underrun 1");
		}
		dac.queue(8).map_err(|_| "dac queue")?;
		if dac.tick_irq().map_err(|_| "dac irq")? != (IrqOutcome::Underrun { frames: 8, silence: 8 }) {
			return Err("dac underrun 2");
		}
		let dac_st = dac.status();
		if dac_st.periods != 2
			|| dac_st.played_frames != 40
			|| dac_st.silence_frames != 24
			|| dac_st.underruns != 2
			|| dac_st.irqs != 4
		{
			return Err("dac counters");
		}
		let mut cap = AudioCapture::new(48_000, 32, 4, FORMAT_PCM_S16_LE).map_err(|_| "capture new")?;
		if cap.start(false) != Err(MediaError::RightsDenied) {
			return Err("ungranted capture started");
		}
		cap.start(true).map_err(|_| "capture start")?;
		cap.push(16).map_err(|_| "capture push")?;
		let cap_in = cap.status().frames;
		let drained = cap.drain(16);
		if cap_in != 16 || drained != 16 {
			return Err("capture counters");
		}
		cap.stop();

		// DMA-BUF zero-copy: a granted PCM buffer mapped into the audio
		// service's IOMMU space, translated, then revoked with its grant.
		let (handle, owner_token) = state()
			.router
			.buffers_mut()
			.create(pcm_buffer_spec(1, 4096, FORMAT_PCM_S16_LE))
			.map_err(|_| "iommu buffer")?;
		let token = state()
			.router
			.buffers_mut()
			.grant(owner_token, handle, 1, OP_READ | OP_WRITE)
			.map_err(|_| "iommu grant")?;
		let mut iommu = IommuMap::new();
		let iova = 0x1_0000_0000u64;
		iommu
			.map(state().router.buffers(), 1, token, handle, iova, 4096, OP_READ)
			.map_err(|_| "iommu map")?;
		let (translated_handle, dma_addr) = iommu.translate(iova + 64, 64).map_err(|_| "iommu translate")?;
		if translated_handle != handle || dma_addr != 0x4000_0000 + 64 {
			return Err("iommu address");
		}
		let iommu_revoked = iommu.revoke_service(1);
		if iommu_revoked != 1 || iommu.translate(iova, 16) != Err(MediaError::NoDescriptor) {
			return Err("iommu revoke");
		}

		// Engine pipelines on the router: the audio service's decode pipeline
		// records from the gate-granted microphone; the video service's camera
		// capture is refused and its plain render pipeline registers; revoking
		// a service removes its pipelines.
		let inner = state();
		let _audio_pipe = inner
			.router
			.register_pipeline(
				&inner.gate,
				1,
				PipelineKind::AudioDecode,
				FORMAT_PCM_S16_LE,
				FORMAT_PCM_F32_LE,
				Some(CaptureDevice::Microphone),
			)
			.map_err(|_| "audio pipeline")?;
		if inner.router.register_pipeline(
			&inner.gate,
			2,
			PipelineKind::VideoDecode,
			FORMAT_VIDEO_RGBA8,
			FORMAT_VIDEO_RGBA8,
			Some(CaptureDevice::Camera),
		) != Err(RouterError::CaptureDenied)
		{
			return Err("video camera capture registered");
		}
		let _video_pipe = inner
			.router
			.register_pipeline(
				&inner.gate,
				2,
				PipelineKind::VideoRender,
				FORMAT_VIDEO_RGBA8,
				FORMAT_VIDEO_RGBA8,
				None,
			)
			.map_err(|_| "video pipeline")?;
		let engine_count = inner.router.pipeline_count();
		let audio_revoked = inner.router.revoke_pipelines(1);
		let video_revoked = inner.router.revoke_pipelines(2);
		if engine_count != 2
			|| audio_revoked != 1
			|| video_revoked != 1
			|| inner.router.pipeline_count() != 0
		{
			return Err("engine revoke");
		}
		let _ = writeln!(
			serial::Console,
			"J: media dac rate=48000 period=16 ring=64 played={} silence={} underruns={} irqs={}",
			dac_st.played_frames,
			dac_st.silence_frames,
			dac_st.underruns,
			dac_st.irqs
		);
		let _ = writeln!(
			serial::Console,
			"J: media capture rate=48000 ring=32 frames={} drained={} granted=1",
			cap_in,
			drained
		);
		let _ = writeln!(
			serial::Console,
			"J: media iommu mapped=1 translate=ok bytes=4096 revoked={}",
			iommu_revoked
		);
		let _ = writeln!(
			serial::Console,
			"J: media engine pipelines={} capture=allowed video_capture=denied revoked={}",
			engine_count,
			audio_revoked + video_revoked
		);
	}

	let _ = writeln!(
		serial::Console,
		"J: media endpoints={} edges={} routed={}",
		state().router.endpoint_count(),
		state().router.edge_count(),
		state().router.routed_count()
	);
	let _ = writeln!(
		serial::Console,
		"J: media audio buffer={} route={} check={} bytes={}",
		signed(audio, 3),
		signed(audio, 4),
		signed(audio, 5),
		AUDIO_BUFFER_BYTES
	);
	let _ = writeln!(
		serial::Console,
		"J: media video buffer={} route={} check={} bytes={}",
		signed(video, 3),
		signed(video, 4),
		signed(video, 5),
		VIDEO_BUFFER_BYTES
	);
	let _ = writeln!(serial::Console, "J: media capture device=mic service=1 granted=1");
	let _ = writeln!(serial::Console, "J: media capture device=camera service=1 granted=0");
	let _ = writeln!(serial::Console, "J: media capture device=mic service=2 granted=0");
	let _ = writeln!(
		serial::Console,
		"J: media audio class=rt priority={} ring_consumed={} underruns={} pushes={} clock_frames={}",
		priority::PRIO_MEDIA_RT,
		consumed,
		underruns,
		pushes_seen,
		position
	);
	let _ = writeln!(
		serial::Console,
		"J: media power idle={} suspended={} resumed={}",
		POWER_IDLE_TICKS,
		POWER_IDLE_TICKS,
		POWER_IDLE_TICKS
	);
	let _ = writeln!(serial::Console, "J: media done ok");
	// Park both services; the proof is complete.
	unsafe {
		j_hal::x86::cli();
	}
	{
		let s = sched::sched();
		s.threads[audio_thread].state = sched::ThreadState::Done;
		s.threads[video_thread].state = sched::ThreadState::Done;
	}
	unsafe {
		j_hal::x86::sti();
	}
	Ok(())
}
