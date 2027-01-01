//! J display and input mechanisms (`docs/j-kernel.md` Slice 5).
//!
//! The kernel owns the display mechanism (the firmware GOP framebuffer, mode
//! selection over the surface, the back-buffer page flip and the software
//! cursor) and the input mechanism (a modern virtio-input PCI device decoded
//! through `j-input` into a capability-gated event queue). Compositing and
//! damage stay in user space: a ring-3 compositor process draws its windows
//! into the back buffer the kernel maps into its address space, flips their
//! damage rectangles through syscall 15, and reads input through syscall 16.
//!
//! Mechanism vs. service:
//!
//! - syscall 14 `j_display_info(out_va, caps)` writes `width, height, stride,
//!   format, fb_va` to the caller's data page (needs `CAP_DISPLAY`);
//! - syscall 15 `j_display_flip(rects_va, count, caps)` validates the user's
//!   damage rectangles, flips those rectangles from the back buffer to the
//!   scanout, composites the kernel-owned cursor and returns the pixels
//!   copied (needs `CAP_DISPLAY`);
//! - syscall 16 `j_input_read(out_va, caps)` pops one decoded input event
//!   into `out_va` as `kind, code, value` (needs `CAP_INPUT`, and the queue's
//!   attenuated `OP_READ` token: the compositor can read but never inject).
//!
//! `boot_if_present()` runs the QEMU proof when a virtio-input device is
//! attached: it brings the display up, spawns the ring-3 compositor (which
//! draws two windows and flips them), prints `J: display ready`, polls the
//! real virtio-input device for the event the test injects through QEMU,
//! and checks that the compositor redrew the damaged window
//! (`J: display done ok`). Any failure prints `J: display FAIL <why>` and
//! never panics.
use core::arch::global_asm;
use core::cell::UnsafeCell;
use core::fmt::Write;
use core::ptr;
use core::sync::atomic::{fence, Ordering};
use crate::frame;
use crate::paging::{PTE_USER, PTE_WRITE};
use crate::priority;
use crate::ring3;
use crate::sched;
use crate::serial;
use j_display::{choose_mode, present, Cursor, DamageRegion, DisplayError, Mode, ModeList, PixelFormat, Rect, Surface};
use j_input::{decode_virtio_event, InputCap, InputEvent, InputQueue, Keymap, VirtioInputEvent};
use j_hal::x86;
use j_pci::{Bar, Device, PortIo};
use j_virtio_pci::{CapList, VirtioCap, VIRTIO_CFG_COMMON, VIRTIO_CFG_ISR, VIRTIO_CFG_NOTIFY, VIRTIO_VENDOR};

/// Capability bit a ring-3 process must present for the display syscalls.
pub const CAP_DISPLAY: u32 = 0x0004_0000;
/// Capability bit a ring-3 process must present for the input syscall.
pub const CAP_INPUT: u32 = 0x0008_0000;
/// Display info syscall number.
pub const SYS_DISPLAY_INFO: u64 = 14;
/// Page flip syscall number.
pub const SYS_DISPLAY_FLIP: u64 = 15;
/// Input read syscall number.
pub const SYS_INPUT_READ: u64 = 16;

/// User VA where the display mechanism maps the compositor's back buffer.
pub const FB_VA: u64 = ring3::USER_BASE + 0x41_0000;

const E_RIGHTS_DENIED: i64 = -3;
const E_NO_CAPABILITY: i64 = -11;
const E_OUT_OF_RANGE: i64 = -12;
const E_NOT_FOUND: i64 = -13;

/// Modern virtio PCI device id for a virtio-input device (type 18 = 0x12).
const VIRTIO_INPUT_MODERN_DEVICE: u16 = 0x1040 + 18;
/// Event queue entries the driver publishes (bounded, power of two).
const QSIZE: u16 = 8;
/// One 8-byte virtio-input event record per queue slot.
const EVENT_RECORD: usize = 8;
/// Vring byte area: descriptors + available ring at 0.., used ring at 4096.
const VRING_BYTES: usize = 8192;
const USED_OFFSET: u64 = 4096;

// virtio_pci_common_cfg field offsets (virtio spec 4.1.4.3).
const CFG_DEVICE_FEATURE_SELECT: u64 = 0x00;
const CFG_DEVICE_FEATURE: u64 = 0x04;
const CFG_DRIVER_FEATURE_SELECT: u64 = 0x08;
const CFG_DRIVER_FEATURE: u64 = 0x0c;
const CFG_DEVICE_STATUS: u64 = 0x14;
const CFG_QUEUE_SELECT: u64 = 0x16;
const CFG_QUEUE_SIZE: u64 = 0x18;
const CFG_QUEUE_ENABLE: u64 = 0x1c;
const CFG_QUEUE_NOTIFY_OFF: u64 = 0x1e;
const CFG_QUEUE_DESC: u64 = 0x20;
const CFG_QUEUE_DRIVER: u64 = 0x28;
const CFG_QUEUE_DEVICE: u64 = 0x30;

const STATUS_ACK: u8 = 1;
const STATUS_DRIVER: u8 = 2;
const STATUS_DRIVER_OK: u8 = 4;
const STATUS_FEATURES_OK: u8 = 8;
/// `VIRTIO_F_VERSION_1` is feature bit 32 (high feature word bit 0).
const FEATURE_HIGH_VERSION_1: u32 = 1;

const DESC_F_WRITE: u16 = 2;

/// Framebuffer handed over by the UEFI loader (GOP mode at ExitBootServices).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BootFramebuffer {
	/// Physical base of the scanout.
	pub base: u64,
	/// Scanout size in bytes.
	pub size: u64,
	/// Active width in pixels.
	pub width: u32,
	/// Active height in pixels.
	pub height: u32,
	/// Pixels per scanline.
	pub stride: u32,
	/// `EFI_GRAPHICS_PIXEL_FORMAT` (0 RGBX, 1 BGRX).
	pub pixel_format: u32,
}

#[repr(align(4096))]
struct VringMem([u8; VRING_BYTES]);

static mut VRING_MEM: VringMem = VringMem([0u8; VRING_BYTES]);

#[repr(align(16))]
struct EventBufs([[u32; 2]; QSIZE as usize]);

static mut EVENT_BUFS: EventBufs = EventBufs([[0u32; 2]; QSIZE as usize]);

struct VirtioInput {
	common: u64,
	notify: u64,
	notify_multiplier: u32,
	isr: u64,
	qsize: u16,
	last_used: u16,
	avail_phys: u64,
	used_phys: u64,
	notify_addr: u64,
	device_id: u16,
}

fn vring_phys() -> u64 {
	ptr::addr_of!(VRING_MEM) as u64
}

fn event_buf_phys(index: usize) -> u64 {
	unsafe { (ptr::addr_of!(EVENT_BUFS) as *const u8).add(index * EVENT_RECORD) as u64 }
}

fn read_event_record(index: usize) -> [u8; EVENT_RECORD] {
	let mut bytes = [0u8; EVENT_RECORD];
	unsafe {
		let src = ptr::addr_of!(EVENT_BUFS) as *const u8;
		for i in 0..EVENT_RECORD {
			bytes[i] = ptr::read_volatile(src.add(index * EVENT_RECORD + i));
		}
	}
	bytes
}

unsafe fn mmio_read8(addr: u64) -> u8 {
	ptr::read_volatile(addr as *const u8)
}
unsafe fn mmio_read16(addr: u64) -> u16 {
	ptr::read_volatile(addr as *const u16)
}
unsafe fn mmio_read32(addr: u64) -> u32 {
	ptr::read_volatile(addr as *const u32)
}
unsafe fn mmio_write8(addr: u64, value: u8) {
	ptr::write_volatile(addr as *mut u8, value);
}
unsafe fn mmio_write16(addr: u64, value: u16) {
	ptr::write_volatile(addr as *mut u16, value);
}
unsafe fn mmio_write32(addr: u64, value: u32) {
	ptr::write_volatile(addr as *mut u32, value);
}
unsafe fn mmio_write64(addr: u64, value: u64) {
	ptr::write_volatile(addr as *mut u64, value);
}

struct X86PortIo;

impl PortIo for X86PortIo {
	fn read_u32(&mut self, port: u16) -> u32 {
		unsafe { x86::inl(port) }
	}
	fn write_u32(&mut self, port: u16, value: u32) {
		unsafe { x86::outl(port, value) };
	}
}

fn read_pci_config(io: &mut X86PortIo, device: &Device) -> [u8; 256] {
	let mut config = [0u8; 256];
	let mut index = 0usize;
	while index < 64 {
		let offset = (index * 4) as u8;
		io.write_u32(
			j_pci::CONFIG_ADDRESS,
			j_pci::config_address(device.bus, device.device, device.function, offset),
		);
		let word = io.read_u32(j_pci::CONFIG_DATA);
		let at = index * 4;
		config[at..at + 4].copy_from_slice(&word.to_le_bytes());
		index += 1;
	}
	config
}

fn enable_pci_device(io: &mut X86PortIo, device: &Device) -> Result<(), &'static str> {
	let address = j_pci::config_address(device.bus, device.device, device.function, 0x04);
	io.write_u32(j_pci::CONFIG_ADDRESS, address);
	let value = io.read_u32(j_pci::CONFIG_DATA);
	let command = (value & 0xFFFF_0000) | ((value & 0xFFFF) | 0x0002 | 0x0004);
	io.write_u32(j_pci::CONFIG_ADDRESS, address);
	io.write_u32(j_pci::CONFIG_DATA, command);
	io.write_u32(j_pci::CONFIG_ADDRESS, address);
	let readback = io.read_u32(j_pci::CONFIG_DATA) & 0xFFFF;
	if readback & 0x0006 != 0x0006 {
		return Err("pci command not enabled");
	}
	Ok(())
}

fn bar_window(device: &Device, index: u8) -> Option<(u64, u64)> {
	match device.bars.get(index as usize)? {
		Bar::Memory32 { base, size } => Some((*base as u64, *size as u64)),
		Bar::Memory64 { base, size } => Some((*base, *size)),
		_ => None,
	}
}

/// Resolve (and, for a BAR above the identity-mapped 4 GiB, map) the
/// virtual base a capability's BAR is reachable at. Results are cached per
/// BAR in `cache` (bar, physical base, virtual base).
fn bar_va(device: &Device, bar: u8, cache: &mut [Option<(u8, u64, u64)>; 6]) -> Result<u64, &'static str> {
	for entry in cache.iter().flatten() {
		if entry.0 == bar {
			return Ok(entry.2);
		}
	}
	let (base, size) = bar_window(device, bar).ok_or("capability bar is not mmio")?;
	if size == 0 {
		return Err("empty capability bar");
	}
	let va = if base.saturating_add(size) <= 0x1_0000_0000 {
		base
	}
	else {
		let page_base = base & !0xFFF;
		let lead = base - page_base;
		let span = ((lead + size + 0xFFF) / 0x1000) * 0x1000;
		let mapped = crate::paging::map_kernel_mmio(page_base, span).map_err(|_| "cannot map mmio bar")?;
		mapped + lead
	};
	for slot in cache.iter_mut() {
		if slot.is_none() {
			*slot = Some((bar, base, va));
			return Ok(va);
		}
	}
	Err("bar map table full")
}

/// Resolve a virtio capability's MMIO window inside its BAR, refusing a
/// window that leaves the BAR.
fn cap_window(device: &Device, cap: &VirtioCap, cache: &mut [Option<(u8, u64, u64)>; 6]) -> Result<(u64, u32), &'static str> {
	let (_bar_base, bar_size) = bar_window(device, cap.bar).ok_or("capability bar is not mmio")?;
	let start = cap.offset as u64;
	let len = cap.length as u64;
	if len == 0 || start.checked_add(len).is_none() || start + len > bar_size {
		return Err("capability window leaves its bar");
	}
	let va = bar_va(device, cap.bar, cache)?;
	Ok((va + start, cap.length))
}

fn find_virtio_input(io: &mut X86PortIo) -> Option<Device> {
	let mut found: Option<Device> = None;
	j_pci::for_each(io, |device| {
		if found.is_none() && device.vendor_id == VIRTIO_VENDOR && device.device_id == VIRTIO_INPUT_MODERN_DEVICE {
			found = Some(device);
		}
	});
	found
}

fn init_virtio_input(io: &mut X86PortIo, device: Device) -> Result<VirtioInput, &'static str> {
	let config = read_pci_config(io, &device);
	let caps: CapList = j_virtio_pci::parse_capabilities(&config).map_err(|_| "bad virtio capabilities")?;
	let mut bars: [Option<(u8, u64, u64)>; 6] = [None; 6];
	let common_cap = caps.find(VIRTIO_CFG_COMMON).ok_or("no common capability")?;
	let notify_cap = caps.find(VIRTIO_CFG_NOTIFY).ok_or("no notify capability")?;
	let isr_cap = caps.find(VIRTIO_CFG_ISR);
	let (common, _) = cap_window(&device, &common_cap, &mut bars)?;
	let (notify, _) = cap_window(&device, &notify_cap, &mut bars)?;
	let isr = match isr_cap {
		Some(cap) => cap_window(&device, &cap, &mut bars)?.0,
		None => 0,
	};
	enable_pci_device(io, &device)?;
	unsafe {
		// Reset, acknowledge, accept VIRTIO_F_VERSION_1 only.
		mmio_write8(common + CFG_DEVICE_STATUS, 0);
		fence(Ordering::SeqCst);
		let mut status = STATUS_ACK | STATUS_DRIVER;
		mmio_write8(common + CFG_DEVICE_STATUS, status);
		mmio_write32(common + CFG_DEVICE_FEATURE_SELECT, 0);
		let _dev_low = mmio_read32(common + CFG_DEVICE_FEATURE);
		mmio_write32(common + CFG_DEVICE_FEATURE_SELECT, 1);
		let _dev_high = mmio_read32(common + CFG_DEVICE_FEATURE);
		mmio_write32(common + CFG_DRIVER_FEATURE_SELECT, 0);
		mmio_write32(common + CFG_DRIVER_FEATURE, 0);
		mmio_write32(common + CFG_DRIVER_FEATURE_SELECT, 1);
		mmio_write32(common + CFG_DRIVER_FEATURE, FEATURE_HIGH_VERSION_1);
		status |= STATUS_FEATURES_OK;
		mmio_write8(common + CFG_DEVICE_STATUS, status);
		if mmio_read8(common + CFG_DEVICE_STATUS) & STATUS_FEATURES_OK == 0 {
			return Err("device refused the features");
		}
		// Queue 0 is the event queue.
		mmio_write16(common + CFG_QUEUE_SELECT, 0);
		let device_qsize = mmio_read16(common + CFG_QUEUE_SIZE);
		if device_qsize == 0 {
			return Err("no event queue");
		}
		let qsize = QSIZE.min(device_qsize);
		mmio_write16(common + CFG_QUEUE_SIZE, qsize);
		let vring = vring_phys();
		let avail_off = 16 * qsize as u64;
		mmio_write64(common + CFG_QUEUE_DESC, vring);
		mmio_write64(common + CFG_QUEUE_DRIVER, vring + avail_off);
		mmio_write64(common + CFG_QUEUE_DEVICE, vring + USED_OFFSET);
		mmio_write16(common + CFG_QUEUE_ENABLE, 1);
		let notify_off = mmio_read16(common + CFG_QUEUE_NOTIFY_OFF);
		let notify_multiplier = notify_cap.notify_multiplier;
		let notify_addr = notify + notify_off as u64 * notify_multiplier as u64;
		// Publish the empty event buffers.
		let desc = vring as *mut u8;
		for i in 0..qsize as usize {
			let at = i * 16;
			ptr::write_volatile(desc.add(at) as *mut u64, event_buf_phys(i));
			ptr::write_volatile(desc.add(at + 8) as *mut u32, EVENT_RECORD as u32);
			ptr::write_volatile(desc.add(at + 12) as *mut u16, DESC_F_WRITE);
			ptr::write_volatile(desc.add(at + 14) as *mut u16, 0);
		}
		let avail_phys = vring + avail_off;
		let avail = avail_phys as *mut u8;
		ptr::write_volatile(avail as *mut u16, 0);
		for i in 0..qsize as usize {
			ptr::write_volatile(avail.add(4 + i * 2) as *mut u16, i as u16);
		}
		fence(Ordering::SeqCst);
		ptr::write_volatile(avail.add(2) as *mut u16, qsize);
		fence(Ordering::SeqCst);
		mmio_write16(notify_addr, 0);
		status |= STATUS_DRIVER_OK;
		mmio_write8(common + CFG_DEVICE_STATUS, status);
		Ok(VirtioInput {
			common,
			notify,
			notify_multiplier,
			isr,
			qsize,
			last_used: 0,
			avail_phys,
			used_phys: vring + USED_OFFSET,
			notify_addr,
			device_id: device.device_id,
		})
	}
}

impl VirtioInput {
	/// Re-publish one descriptor after its event was consumed.
	fn republish(&self, id: usize, avail_next: &mut u16) {
		unsafe {
			let slot = (*avail_next as usize) % (self.qsize as usize);
			ptr::write_volatile((self.avail_phys as *mut u8).add(4 + slot * 2) as *mut u16, id as u16);
			*avail_next = avail_next.wrapping_add(1);
			fence(Ordering::SeqCst);
			ptr::write_volatile((self.avail_phys as *mut u8).add(2) as *mut u16, *avail_next);
			fence(Ordering::SeqCst);
			mmio_write16(self.notify_addr, 0);
		}
	}

	/// Poll the used ring for completed event buffers; returns the records.
	fn take_events(&mut self, out: &mut [VirtioInputEvent; QSIZE as usize], avail_next: &mut u16) -> usize {
		let mut count = 0usize;
		let used_idx = unsafe { mmio_read16(self.used_phys + 2) };
		while self.last_used != used_idx && count < out.len() {
			let slot = (self.last_used as usize) % (self.qsize as usize);
			let elem = self.used_phys + 4 + (slot as u64) * 8;
			let id = unsafe { mmio_read32(elem) } as usize;
			let _len = unsafe { mmio_read32(elem + 4) };
			if id < self.qsize as usize {
				out[count] = VirtioInputEvent::from_bytes(&read_event_record(id));
				count += 1;
				self.republish(id, avail_next);
			}
			self.last_used = self.last_used.wrapping_add(1);
		}
		if count > 0 {
			if self.isr != 0 {
				unsafe {
					let _ = mmio_read8(self.isr);
				}
			}
			fence(Ordering::SeqCst);
		}
		count
	}
}

struct Inner {
	boot: Option<BootFramebuffer>,
	surface: Option<Surface>,
	scanout: u64,
	back: u64,
	back_pages: usize,
	cursor: Cursor,
	input: InputQueue,
	owner_cap: Option<InputCap>,
	read_cap: Option<InputCap>,
	keymap: Keymap,
	device: Option<VirtioInput>,
	avail_next: u16,
	events_delivered: u32,
	running: bool,
}

impl Inner {
	const fn new() -> Inner {
		Inner {
			boot: None,
			surface: None,
			scanout: 0,
			back: 0,
			back_pages: 0,
			cursor: Cursor::new(),
			input: InputQueue::new(),
			owner_cap: None,
			read_cap: None,
			keymap: Keymap::new(),
			device: None,
			avail_next: 0,
			events_delivered: 0,
			running: false,
		}
	}
}

struct Global(UnsafeCell<Inner>);
unsafe impl Sync for Global {}

static STATE: Global = Global(UnsafeCell::new(Inner::new()));

fn state() -> &'static mut Inner {
	unsafe { &mut *STATE.0.get() }
}

/// Record the framebuffer the UEFI loader handed over (called by the boot
/// entry before any mechanism comes up).
pub fn set_boot_framebuffer(framebuffer: Option<BootFramebuffer>) {
	state().boot = framebuffer;
}

fn display_error(error: DisplayError) -> i64 {
	match error {
		DisplayError::OutOfRange => E_OUT_OF_RANGE,
		DisplayError::ModeUnavailable => E_NOT_FOUND,
		DisplayError::BufferTooSmall => E_OUT_OF_RANGE,
		DisplayError::BadCursor => E_OUT_OF_RANGE,
		_ => E_RIGHTS_DENIED,
	}
}

fn user_writable(pid: u32, va: u64) -> Option<u64> {
	match ring3::proc_flags(pid, va) {
		Some((_page, flags)) if flags & PTE_USER != 0 && flags & PTE_WRITE != 0 => {
			let page = ring3::proc_translate(pid, va)?;
			Some(page | (va & 0xFFF))
		}
		_ => None,
	}
}

fn user_readable(pid: u32, va: u64) -> Option<u64> {
	match ring3::proc_flags(pid, va) {
		Some((_page, flags)) if flags & PTE_USER != 0 => {
			let page = ring3::proc_translate(pid, va)?;
			Some(page | (va & 0xFFF))
		}
		_ => None,
	}
}

fn user_write_u64(pid: u32, va: u64, value: u64) -> bool {
	match user_writable(pid, va) {
		Some(phys) => {
			unsafe {
				ptr::write_volatile(phys as *mut u64, value);
			}
			true
		}
		None => false,
	}
}

fn user_read_u32(pid: u32, va: u64) -> Option<u32> {
	let phys = user_readable(pid, va)?;
	Some(unsafe { ptr::read_volatile(phys as *const u32) })
}

/// syscall 14: write the surface facts to the caller's data page.
pub fn sys_display_info(pid: usize, out_va: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_DISPLAY == 0 {
		return E_NO_CAPABILITY;
	}
	let inner = state();
	let surface = match inner.surface {
		Some(s) => s,
		None => return E_NOT_FOUND,
	};
	let format_code = match surface.format {
		PixelFormat::Bgrx8888 => 0u64,
		PixelFormat::Rgbx8888 => 1u64,
	};
	let facts = [
		surface.width as u64,
		surface.height as u64,
		surface.stride as u64,
		format_code,
		FB_VA,
	];
	for (i, value) in facts.iter().enumerate() {
		if !user_write_u64(pid as u32, out_va + (i as u64) * 8, *value) {
			return E_RIGHTS_DENIED;
		}
	}
	0
}

/// syscall 15: flip the caller's damage rectangles from the back buffer to
/// the scanout and composite the cursor. Returns the pixels copied.
pub fn sys_display_flip(pid: usize, rects_va: u64, count: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_DISPLAY == 0 {
		return E_NO_CAPABILITY;
	}
	if count == 0 || count > j_display::MAX_DAMAGE_RECTS as u64 {
		return E_OUT_OF_RANGE;
	}
	let inner = state();
	let surface = match inner.surface {
		Some(s) => s,
		None => return E_NOT_FOUND,
	};
	let mut damage = DamageRegion::new();
	let extent = surface.extent();
	for i in 0..count {
		let base = rects_va + i * 16;
		let x = match user_read_u32(pid as u32, base) {
			Some(v) => v,
			None => return E_RIGHTS_DENIED,
		};
		let y = match user_read_u32(pid as u32, base + 4) {
			Some(v) => v,
			None => return E_RIGHTS_DENIED,
		};
		let w = match user_read_u32(pid as u32, base + 8) {
			Some(v) => v,
			None => return E_RIGHTS_DENIED,
		};
		let h = match user_read_u32(pid as u32, base + 12) {
			Some(v) => v,
			None => return E_RIGHTS_DENIED,
		};
		if w == 0 || h == 0 {
			continue;
		}
		if damage.add_clamped(Rect::new(x, y, w, h), extent).is_err() {
			return E_OUT_OF_RANGE;
		}
	}
	let scanout = unsafe { core::slice::from_raw_parts_mut(inner.scanout as *mut u32, surface.pixels()) };
	let back = unsafe { core::slice::from_raw_parts(inner.back as *const u32, surface.pixels()) };
	match present(scanout, back, &surface, &damage, &mut inner.cursor) {
		Ok(copied) => copied as i64,
		Err(error) => display_error(error),
	}
}

fn encode_event(event: InputEvent) -> (u64, u64, u64) {
	match event {
		InputEvent::KeyPress(code) => (1, code as u64, 0),
		InputEvent::KeyRelease(code) => (2, code as u64, 0),
		InputEvent::PointerMotion { dx, dy } => (3, dx as u32 as u64, dy as u32 as u64),
		InputEvent::PointerButton { button, pressed } => (4, button as u64, pressed as u64),
		InputEvent::Wheel { axis, delta } => {
			let a = match axis {
				j_input::Axis::Vertical => 0u64,
				j_input::Axis::Horizontal => 1u64,
			};
			(5, a, delta as u32 as u64)
		}
		InputEvent::Sync => (6, 0, 0),
	}
}

/// syscall 16: pop one input event into `out_va` (kind, code, value) using
/// the queue's attenuated read token. Returns 1 when an event was written,
/// 0 when the queue is empty.
pub fn sys_input_read(pid: usize, out_va: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_INPUT == 0 {
		return E_NO_CAPABILITY;
	}
	let inner = state();
	let cap = match inner.read_cap {
		Some(cap) => cap,
		None => return E_NOT_FOUND,
	};
	match inner.input.read(cap) {
		Ok(event) => {
			let (kind, code, value) = encode_event(event);
			if !user_write_u64(pid as u32, out_va, kind)
				|| !user_write_u64(pid as u32, out_va + 8, code)
				|| !user_write_u64(pid as u32, out_va + 16, value)
			{
				return E_RIGHTS_DENIED;
			}
			1
		}
		Err(j_input::InputError::Empty) => 0,
		Err(_) => E_RIGHTS_DENIED,
	}
}

/// Poll the virtio-input device and push decoded events into the queue.
fn poll_input() -> u32 {
	let inner = state();
	let owner = match inner.owner_cap {
		Some(cap) => cap,
		None => return 0,
	};
	let mut records = [VirtioInputEvent { kind: 0, code: 0, value: 0 }; QSIZE as usize];
	let (count, avail) = match inner.device {
		Some(ref mut device) => {
			let mut avail_next = inner.avail_next;
			let c = device.take_events(&mut records, &mut avail_next);
			(c, avail_next)
		}
		None => return 0,
	};
	state().avail_next = avail;
	let mut decoded = 0u32;
	for rec in records.iter().take(count) {
		if let Some(event) = decode_virtio_event(*rec) {
			let _ = state().input.inject(owner, event);
			state().events_delivered = state().events_delivered.saturating_add(1);
			decoded += 1;
		}
	}
	decoded
}

// Ring-3 compositor service: rdi = data page VA, rsi = framebuffer VA, rdx =
// caps. It draws the desktop and two windows into the kernel-mapped back
// buffer, flips their damage, then loops reading input; a key press redraws
// the focused window (Tab, scancode 0x0F, redraws the second window) and
// flips only that window's damage rectangle.
global_asm!(
	r#"
.section .text

.p2align 4
.global j_compositor_program
.global j_compositor_program_end
j_compositor_program:
    jmp .Lj_comp_main

// Fill a rectangle in the back buffer: rdi = x, rsi = y, rdx = w, rcx = h,
// r8 = 0x00RRGGBB colour. r12 = data page, r13 = framebuffer, r14 = stride,
// r15 = pixel format (0 bgrx8888, 1 rgbx8888). Clobbers rax, r9, r10, r11, rbp.
.Lj_comp_fill:
    test rdx, rdx
    jz .Lj_comp_fill_done
    test rcx, rcx
    jz .Lj_comp_fill_done
    mov eax, r8d
    test r15, r15
    jz .Lj_comp_fill_encoded
    mov r9d, eax
    and r9d, 0xFF
    shl r9d, 16
    mov r10d, eax
    and r10d, 0xFF00
    or r9d, r10d
    mov r10d, eax
    shr r10d, 16
    and r10d, 0xFF
    or r9d, r10d
    mov eax, r9d
.Lj_comp_fill_encoded:
    mov r9, rsi
    imul r9, r14
    add r9, rdi
    shl r9, 2
    add r9, r13
    mov r11, r14
    shl r11, 2
.Lj_comp_fill_row:
    mov r10, r9
    mov rbp, rdx
.Lj_comp_fill_col:
    mov [r10], eax
    add r10, 4
    dec rbp
    jnz .Lj_comp_fill_col
    add r9, r11
    dec rcx
    jnz .Lj_comp_fill_row
.Lj_comp_fill_done:
    ret

// Draw one window: rdi = geometry offset in the data page (x,y,w,h as u64),
// rsi = title colour, rdx = body colour.
.Lj_comp_window:
    push rdi
    push rsi
    push rdx
    // border
    mov rax, [rsp + 16]
    mov r8, [r12 + 200]
    mov rdi, [r12 + rax]
    mov rsi, [r12 + rax + 8]
    mov rdx, [r12 + rax + 16]
    mov rcx, [r12 + rax + 24]
    call .Lj_comp_fill
    // title bar: x+1, y+1, w-2, 16
    mov rax, [rsp + 16]
    mov r8, [rsp + 8]
    mov rdi, [r12 + rax]
    add rdi, 1
    mov rsi, [r12 + rax + 8]
    add rsi, 1
    mov rdx, [r12 + rax + 16]
    sub rdx, 2
    mov rcx, 16
    call .Lj_comp_fill
    // body: x+1, y+17, w-2, h-18
    mov rax, [rsp + 16]
    mov r8, [rsp]
    mov rdi, [r12 + rax]
    add rdi, 1
    mov rsi, [r12 + rax + 8]
    add rsi, 17
    mov rdx, [r12 + rax + 16]
    sub rdx, 2
    mov rcx, [r12 + rax + 24]
    sub rcx, 18
    call .Lj_comp_fill
    add rsp, 24
    ret

// Copy a geometry (x,y,w,h as u64) into a damage rect (u32 x4).
// rdi = geometry offset in the data page, rsi = rect byte offset.
.Lj_comp_rect:
    mov eax, [r12 + rdi]
    mov [r12 + rsi], eax
    mov eax, [r12 + rdi + 8]
    mov [r12 + rsi + 4], eax
    mov eax, [r12 + rdi + 16]
    mov [r12 + rsi + 8], eax
    mov eax, [r12 + rdi + 24]
    mov [r12 + rsi + 12], eax
    ret

.p2align 4
.Lj_comp_main:
    mov r12, rdi        // data page VA
    mov r13, rsi        // framebuffer VA
    mov r14, [r12 + 80] // stride
    mov r15, [r12 + 88] // format flag
    // display info -> data page + 64 (width, height, stride, format, fb_va)
    mov eax, 14
    lea rdi, [r12 + 64]
    mov rsi, [r12 + 48]
    xor edx, edx
    xor r10d, r10d
    int 0x80
    mov r14, [r12 + 80]
    mov r15, [r12 + 88]
    mov r13, [r12 + 96]
    // desktop background
    xor edi, edi
    xor esi, esi
    mov rdx, [r12 + 64]
    mov rcx, [r12 + 72]
    mov r8, [r12 + 192]
    call .Lj_comp_fill
    // window A (focused)
    mov edi, 128
    mov rsi, [r12 + 216]
    mov rdx, [r12 + 224]
    call .Lj_comp_window
    // window B (unfocused)
    mov edi, 160
    mov rsi, [r12 + 208]
    mov rdx, [r12 + 224]
    call .Lj_comp_window
    // first present damages the whole screen so the scanout takes the
    // compositor's full first frame (desktop and both windows)
    mov dword ptr [r12 + 512], 0
    mov dword ptr [r12 + 516], 0
    mov eax, [r12 + 64]
    mov [r12 + 520], eax
    mov eax, [r12 + 72]
    mov [r12 + 524], eax
    mov eax, 15
    lea rdi, [r12 + 512]
    mov esi, 1
    mov rdx, [r12 + 48]
    xor r10d, r10d
    int 0x80
    mov qword ptr [r12 + 16], 1
    mov qword ptr [r12 + 0], 1
.Lj_comp_loop:
    mov eax, 16
    lea rdi, [r12 + 600]
    mov rsi, [r12 + 48]
    xor edx, edx
    xor r10d, r10d
    int 0x80
    cmp rax, 1
    je .Lj_comp_event
    mov eax, 0
    int 0x80
    jmp .Lj_comp_loop
.Lj_comp_event:
    mov rax, [r12 + 600]
    mov [r12 + 32], rax
    cmp rax, 1
    jne .Lj_comp_loop
    mov rax, [r12 + 608]
    mov [r12 + 8], rax
    cmp rax, 0x0F
    je .Lj_comp_second
    // redraw window A: focus title, keyed body, damage only A
    mov edi, 128
    mov rsi, [r12 + 216]
    mov rdx, [r12 + 232]
    call .Lj_comp_window
    mov edi, 128
    mov esi, 512
    call .Lj_comp_rect
    mov eax, 15
    lea rdi, [r12 + 512]
    mov esi, 1
    mov rdx, [r12 + 48]
    xor r10d, r10d
    int 0x80
    inc qword ptr [r12 + 16]
    inc qword ptr [r12 + 24]
    mov qword ptr [r12 + 0], 2
    jmp .Lj_comp_loop
.Lj_comp_second:
    // redraw window B: unfocused title, keyed body, damage only B
    mov edi, 160
    mov rsi, [r12 + 208]
    mov rdx, [r12 + 232]
    call .Lj_comp_window
    mov edi, 160
    mov esi, 528
    call .Lj_comp_rect
    mov eax, 15
    lea rdi, [r12 + 528]
    mov esi, 1
    mov rdx, [r12 + 48]
    xor r10d, r10d
    int 0x80
    inc qword ptr [r12 + 16]
    inc qword ptr [r12 + 24]
    jmp .Lj_comp_loop
j_compositor_program_end:
"#
);

extern "C" {
	static j_compositor_program: u8;
	static j_compositor_program_end: u8;
}

fn program() -> &'static [u8] {
	unsafe {
		let start = ptr::addr_of!(j_compositor_program) as u64;
		let end = ptr::addr_of!(j_compositor_program_end) as u64;
		core::slice::from_raw_parts(start as *const u8, end.saturating_sub(start) as usize)
	}
}

const DATA_PHASE: usize = 0;
const DATA_SCANCODE: usize = 8;
const DATA_FLIPS: usize = 16;
const DATA_REDRAWS: usize = 24;

fn read_data_u64(pid: u32, index: usize) -> u64 {
	match ring3::data_frame(pid) {
		Some(phys) => unsafe { ptr::read_volatile((phys as *const u64).add(index)) },
		None => 0,
	}
}

const COLOR_DESKTOP: u64 = 0x0020_2428;
const COLOR_BORDER: u64 = 0x0010_1418;
const COLOR_TITLE: u64 = 0x003A_6EA5;
const COLOR_TITLE_FOCUS: u64 = 0x00E0_A030;
const COLOR_WINDOW: u64 = 0x00D8_D2C4;
const COLOR_WINDOW_KEYED: u64 = 0x00C8_4A3C;

fn facts_for(surface: &Surface, caps: u64) -> [u64; 96] {
	let mut facts = [0u64; 96];
	let w = surface.width as u32;
	let h = surface.height as u32;
	let win_a = Rect::new(w / 16, h / 12, (w * 3) / 8, h / 3);
	let win_b = Rect::new((w * 9) / 16, (h * 5) / 12, (w * 5) / 16, h / 3);
	let format_code = match surface.format {
		PixelFormat::Bgrx8888 => 0u64,
		PixelFormat::Rgbx8888 => 1u64,
	};
	facts[6] = caps; // byte offset 48: caps
	facts[8] = surface.width as u64;
	facts[9] = surface.height as u64;
	facts[10] = surface.stride as u64;
	facts[11] = format_code;
	facts[12] = FB_VA;
	// window A geometry at byte 128 (index 16)
	facts[16] = win_a.x as u64;
	facts[17] = win_a.y as u64;
	facts[18] = win_a.w as u64;
	facts[19] = win_a.h as u64;
	// window B geometry at byte 160 (index 20)
	facts[20] = win_b.x as u64;
	facts[21] = win_b.y as u64;
	facts[22] = win_b.w as u64;
	facts[23] = win_b.h as u64;
	// colours at byte 192 (index 24)
	facts[24] = COLOR_DESKTOP;
	facts[25] = COLOR_BORDER;
	facts[26] = COLOR_TITLE;
	facts[27] = COLOR_TITLE_FOCUS;
	facts[28] = COLOR_WINDOW;
	facts[29] = COLOR_WINDOW_KEYED;
	facts
}

fn facts_bytes(facts: &[u64; 96]) -> &[u8] {
	unsafe { core::slice::from_raw_parts(facts.as_ptr() as *const u8, facts.len() * 8) }
}

/// Bring the display mechanism up when a virtio-input device is attached and
/// run the ring-3 compositor proof. Silent on a boot with no virtio-input.
pub fn boot_if_present() {
	if state().running {
		return;
	}
	let mut io = X86PortIo;
	let device = match find_virtio_input(&mut io) {
		Some(device) => device,
		None => return,
	};
	state().running = true;
	if let Err(why) = run(&mut io, device) {
		let _ = writeln!(serial::Console, "J: display FAIL {}", why);
	}
}

fn run(io: &mut X86PortIo, device: Device) -> Result<(), &'static str> {
	let boot = state().boot.ok_or("no firmware framebuffer")?;
	let format = PixelFormat::from_gop(boot.pixel_format).ok_or("unsupported pixel format")?;
	if boot.width == 0 || boot.height == 0 || boot.stride < boot.width || boot.width > u16::MAX as u32 || boot.height > u16::MAX as u32 {
		return Err("implausible framebuffer geometry");
	}
	let width = boot.width as u16;
	let height = boot.height as u16;
	let surface = Surface::new(width, height, boot.stride, format).map_err(|_| "framebuffer surface refused")?;
	if boot.size < surface.bytes() as u64 {
		return Err("framebuffer too small for its mode");
	}
	let _ = writeln!(
		serial::Console,
		"J: display framebuffer base={:#x} width={} height={} stride={} format={}",
		boot.base, boot.width, boot.height, boot.stride, format.name()
	);
	// Mode selection over the surface: the firmware mode must fit.
	let current_mode = Mode { width, height, refresh_mhz: 60000, preferred: true };
	{
		// A single-entry mode list proves the mode-set helper path on the
		// firmware's own mode: choose_mode finds it and mode_fits accepts it.
		let listed = choose_mode(&single_mode_list(width, height), width, height).map_err(|_| "mode not listed")?;
		if !j_display::mode_fits(&surface, &listed) || !j_display::mode_fits(&surface, &current_mode) {
			return Err("mode does not fit the surface");
		}
	}

	// Contiguous back buffer from the frame allocator.
	let pages = (surface.bytes() + 4095) / 4096;
	let back = frame::global().alloc_contiguous(pages).ok_or("no memory for the back buffer")?;
	unsafe {
		ptr::write_bytes(back as *mut u8, 0, pages * 4096);
	}
	state().scanout = boot.base;
	state().back = back;
	state().back_pages = pages;
	state().surface = Some(surface);

	// Input device and capability-carrying event queue.
	let virtio = init_virtio_input(io, device)?;
	let device_id = virtio.device_id;
	let owner = state().input.open_owner(0x4A5D).map_err(|_| "input queue owner token")?;
	let read = state()
		.input
		.attenuate(owner, 0x4A5E, j_input::OP_READ)
		.map_err(|_| "input read token")?;
	state().owner_cap = Some(owner);
	state().read_cap = Some(read);
	state().keymap = Keymap::pc_set1();
	state().avail_next = virtio.qsize;
	state().device = Some(virtio);
	let _ = writeln!(serial::Console, "J: display input virtio-input device={:#06x} queue={}", device_id, QSIZE);

	// Software cursor over the scanout, owned by the kernel.
	let mut cursor_image = [0x00E8_E8E8u32; 64];
	cursor_image[0] = j_display::CURSOR_TRANSPARENT;
	state().cursor.set_image(8, 8, &cursor_image).map_err(|_| "cursor image")?;
	state()
		.cursor
		.set_position((width as i32) - 24, (height as i32) - 24);

	// Bring ring 3 and the scheduler up (the compositor is a user service).
	crate::ring3::init();
	if !j_hal::x86::interrupts_enabled() {
		crate::arch::init_interrupts();
	}
	if !j_hal::x86::interrupts_enabled() {
		return Err("interrupts are not running");
	}
	sched::sched().init_main(priority::PRIO_HOUSE);
	ring3::reset_processes();

	let caps = (CAP_DISPLAY | CAP_INPUT) as u64;
	let facts = facts_for(&state().surface.unwrap(), caps);
	let thread = ring3::spawn_user(
		1,
		priority::PRIO_HOUSE,
		program(),
		facts_bytes(&facts),
		ring3::DATA_VA,
		FB_VA,
		caps,
	)?;
	let _ = thread;
	ring3::map_user_pages(1, FB_VA, back, pages)?;

	// Wait for the compositor's first presented frame.
	let mut waited: u64 = 0;
	loop {
		let _ = poll_input();
		if read_data_u64(1, DATA_PHASE / 8) >= 1 {
			break;
		}
		if waited >= 3000 {
			return Err("compositor did not present a frame");
		}
		sched::sleep_until(sched::now_tick() + 2);
		waited += 2;
	}
	let flips_first = read_data_u64(1, DATA_FLIPS / 8);
	if flips_first < 1 {
		return Err("compositor presented no flip");
	}
	let _ = writeln!(serial::Console, "J: display ready flips={}", flips_first);

	// Wait for the injected input event to redraw the damaged window.
	let mut waited_in: u64 = 0;
	loop {
		let _ = poll_input();
		if read_data_u64(1, DATA_PHASE / 8) >= 2 {
			break;
		}
		if waited_in >= 9000 {
			return Err("no injected input reached the compositor");
		}
		sched::sleep_until(sched::now_tick() + 2);
		waited_in += 2;
	}
	let scancode = read_data_u64(1, DATA_SCANCODE / 8) as u16;
	let flips = read_data_u64(1, DATA_FLIPS / 8);
	let redraws = read_data_u64(1, DATA_REDRAWS / 8);
	if state().events_delivered == 0 {
		return Err("no input event came from the device");
	}
	if flips < 2 || redraws < 1 {
		return Err("the compositor did not redraw on damage");
	}
	let char_text = match state().keymap.apply_event(InputEvent::KeyPress(scancode)) {
		Ok(Some(out)) => match out.ch {
			Some(c) if (c as u32) >= 0x20 && (c as u32) < 0x7F => c,
			_ => '?',
		},
		_ => '?',
	};
	let _ = writeln!(serial::Console, "J: display key scancode={:#04x} char={}", scancode, char_text);
	let _ = writeln!(
		serial::Console,
		"J: display redraw flips={} redraws={}",
		flips, redraws
	);
	let _ = writeln!(serial::Console, "J: display done ok");
	// Park the compositor thread; the boot is done.
	unsafe {
		x86::cli();
	}
	{
		let s = sched::sched();
		s.threads[crate::ring3::thread_for(1).unwrap_or(0)].state = sched::ThreadState::Done;
	}
	unsafe {
		x86::sti();
	}
	Ok(())
}

/// A one-entry mode list holding `width` x `height` at 60 Hz, built through
/// the EDID parser so the mode-set helper is exercised on real bytes.
fn single_mode_list(width: u16, height: u16) -> ModeList {
	// Build a minimal 128-byte EDID base block with one detailed timing
	// descriptor for the firmware's active mode.
	let mut block = [0u8; j_display::EDID_BLOCK_LEN];
	block[0..8].copy_from_slice(&[0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]);
	block[18] = 1;
	block[19] = 3;
	for slot in 0..8 {
		block[38 + slot * 2] = 0x01;
		block[38 + slot * 2 + 1] = 0x01;
	}
	let h_active = width as u32;
	let v_active = height as u32;
	let h_blank = 160u32.max(h_active / 10);
	let v_blank = 30u32.max(v_active / 20);
	let d = &mut block[54..72];
	d[0] = 0x02;
	d[1] = 0x3A;
	d[2] = (h_active & 0xFF) as u8;
	d[3] = (h_blank & 0xFF) as u8;
	d[4] = ((((h_active >> 8) & 0xF) << 4) | ((h_blank >> 8) & 0xF)) as u8;
	d[5] = (v_active & 0xFF) as u8;
	d[6] = (v_blank & 0xFF) as u8;
	d[7] = ((((v_active >> 8) & 0xF) << 4) | ((v_blank >> 8) & 0xF)) as u8;
	d[8] = 0x58;
	d[9] = 0x2D;
	d[10] = 0x10;
	d[11] = 0x00;
	d[12] = 0x78;
	d[13] = 0x20;
	d[17] = 0x1E;
	block[127] = 0;
	let mut sum: u8 = 0;
	for byte in block[..127].iter() {
		sum = sum.wrapping_add(*byte);
	}
	block[127] = 0u8.wrapping_sub(sum);
	match j_display::parse_edid(&block) {
		Ok(info) => info.modes,
		Err(_) => ModeList::new(),
	}
}

