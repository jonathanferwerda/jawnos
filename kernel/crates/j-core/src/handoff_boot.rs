//! Warm handoff to a staged kernel image (hot reload H2, kexec-lite).
//!
//! Kernel A validates a staged A/B slot image from QEMU fw_cfg (`opt/j/update`)
//! with `j-reload`, builds a `j-handoff` block (memory map, state-partition
//! descriptor, console, build id) and copies the staged image into reserved
//! frames. The image carries a small position-independent warm record
//! (`JWARM01\0` + fixed 32-byte header + entry code); A jumps the application
//! processor to that entry from its timer ISR while the BSP watches for the
//! ready stamp (watchdog). Kernel B's warm entry reattaches COM1, validates
//! the handoff block (magic, format version, length, header checksum, COM1
//! console, non-zero state blocks), prints `J: warm boot build <id>` and
//! `J: warm ready`, stamps the ready cell and parks the AP.
//!
//! Failure paths keep kernel A running: a bad (or missing-warm-record) slot
//! image is refused during validation; a staged image whose warm entry never
//! stamps ready is aborted by the watchdog. A short diagnostic stall flag in
//! the warm record (`WARM_FLAG_STALL`) makes the entry print `J: warm stalled`
//! without stamping ready so the watchdog path is testable.
use core::arch::global_asm;
use core::fmt::Write;
use core::ptr;

use crate::frame::{self, FRAME_SIZE};
use crate::serial::Console;
use crate::storage;
use crate::{arch, smp};

/// Warm record magic at the start of the embedded entry record.
pub const WARM_MAGIC: [u8; 8] = *b"JWARM01\0";
/// Fixed warm record header: magic, version, abi, flags, reserved.
pub const WARM_HEADER_SIZE: usize = 32;
/// Warm record format version.
pub const WARM_VERSION: u32 = 1;
/// Warm entry ABI version.
pub const WARM_ABI: u32 = 1;
/// Diagnostic flag: enter, print `J: warm stalled` and do not stamp ready.
pub const WARM_FLAG_STALL: u32 = 1;
/// State-layout ABI version carried in the handoff block.
pub const STATE_LAYOUT_ABI: u32 = 1;
/// fw_cfg name of the staged update slot image.
pub const UPDATE_FW_NAME: &str = "opt/j/update";
/// fw_cfg name of the state-partition image (only its size is used).
pub const STATE_FW_NAME: &str = "opt/j/state";
/// Largest slot image (descriptor + kernel image) the handoff loads.
pub const WARM_SLOT_MAX: usize = 8 * 1024 * 1024;
/// Ready cell value stamped by the warm entry (`"JWREADY!"` little-endian).
pub const READY_MAGIC: u64 = 0x2159_4441_4552_574A;
/// Watchdog cycles (TSC) the BSP waits for the ready stamp.
pub const WARM_WATCHDOG_CYCLES: u64 = 600_000_000;
/// Build tag compiled into this image (`J_BUILD_TAG` env, default `dev`).
pub const BUILD_TAG: &str = match option_env!("J_BUILD_TAG") {
	Some(tag) => tag,
	None => "dev",
};

/// Parameters passed to the warm entry in the first argument register (RCX).
#[repr(C)]
#[derive(Clone, Copy)]
pub struct WarmParams {
	/// Physical pointer to the encoded `j-handoff` block.
	pub handoff_ptr: u64,
	/// Length of the handoff buffer in bytes.
	pub handoff_len: u64,
	/// Physical pointer to the ready cell the warm entry stamps.
	pub ready_ptr: u64,
	/// Build id of the staged image (also encoded in the handoff block).
	pub build_id: u64,
	/// Reserved flags.
	pub flags: u64,
}

extern "C" {
	static j_warm_record_start: u8;
	static j_warm_record_end: u8;
}

// The embedded warm record: a fixed 32-byte header followed by the position-
// independent warm entry code. A finds the record by scanning the staged image
// for WARM_MAGIC, copies the image into reserved frames, and jumps to
// record_start + WARM_HEADER_SIZE. The code uses only relative jumps and
// RIP-relative string references, so it stays valid wherever the copied image
// is placed. Windows x64 C ABI: RCX carries the WarmParams pointer.
global_asm!(
	r#"
.section .text
.p2align 4
.global j_warm_record_start
.global j_warm_record_end
j_warm_record_start:
    .ascii "JWARM01\0"
    .long 1
    .long 1
    .long 0
    .long 0
    .long 0
    .long 0
    cli
    mov r15, rcx
    mov dx, 0x3F9
    xor al, al
    out dx, al
    mov dx, 0x3FB
    mov al, 0x80
    out dx, al
    mov dx, 0x3F8
    mov al, 3
    out dx, al
    mov dx, 0x3F9
    xor al, al
    out dx, al
    mov dx, 0x3FB
    mov al, 3
    out dx, al
    mov dx, 0x3FA
    mov al, 0xC7
    out dx, al
    mov dx, 0x3FC
    mov al, 0x0B
    out dx, al
    lea rsi, [rip + j_warm_record_start]
    mov eax, dword ptr [rsi + 16]
    test eax, 1
    jnz .Lw_stall
    test r15, r15
    jz .Lw_refused
    mov rbx, qword ptr [r15 + 0]
    mov r12, qword ptr [r15 + 8]
    test rbx, rbx
    jz .Lw_refused
    cmp r12, 128
    jb .Lw_refused
    mov rax, qword ptr [rbx]
    mov rdx, 0x31464F444E41484A
    cmp rax, rdx
    jne .Lw_refused
    cmp dword ptr [rbx + 8], 1
    jne .Lw_refused
    mov eax, dword ptr [rbx + 28]
    cmp eax, 128
    jb .Lw_refused
    cmp rax, r12
    ja .Lw_refused
    cmp byte ptr [rbx + 33], 0
    jne .Lw_refused
    cmp qword ptr [rbx + 36], 0
    je .Lw_refused
    mov eax, 0x811C9DC5
    mov rdx, rbx
    mov rcx, 124
.Lw_fnv:
    movzx r8d, byte ptr [rdx]
    xor eax, r8d
    imul eax, eax, 0x01000193
    inc rdx
    dec rcx
    jnz .Lw_fnv
    cmp eax, dword ptr [rbx + 124]
    jne .Lw_refused
    lea rsi, [rip + .Lw_msg_boot]
    call .Lw_puts
    mov rdi, qword ptr [rbx + 16]
    call .Lw_puthex
    lea rsi, [rip + .Lw_msg_nl]
    call .Lw_puts
    lea rsi, [rip + .Lw_msg_ready]
    call .Lw_puts
    mov rdi, qword ptr [r15 + 16]
    test rdi, rdi
    jz .Lw_idle
    mov rax, 0x215944414552574A
    mov qword ptr [rdi], rax
.Lw_idle:
    cli
    hlt
    jmp .Lw_idle
.Lw_stall:
    lea rsi, [rip + .Lw_msg_stall]
    call .Lw_puts
    jmp .Lw_idle
.Lw_refused:
    lea rsi, [rip + .Lw_msg_refused]
    call .Lw_puts
    jmp .Lw_idle
.Lw_putc:
    mov r8b, al
.Lw_txwait:
    mov dx, 0x3FD
    in al, dx
    test al, 0x20
    jz .Lw_txwait
    mov dx, 0x3F8
    mov al, r8b
    out dx, al
    ret
.Lw_puts:
    mov r8b, byte ptr [rsi]
    test r8b, r8b
    jz .Lw_puts_done
    mov al, r8b
    call .Lw_putc
    inc rsi
    jmp .Lw_puts
.Lw_puts_done:
    ret
.Lw_puthex:
    mov r14, rdi
    mov r13, 16
.Lw_hexloop:
    rol r14, 4
    mov eax, r14d
    and eax, 0x0F
    cmp eax, 10
    jb .Lw_digit
    add eax, 0x57
    jmp .Lw_putdig
.Lw_digit:
    add eax, 0x30
.Lw_putdig:
    call .Lw_putc
    dec r13
    jnz .Lw_hexloop
    ret
.Lw_msg_boot:
    .asciz "J: warm boot build "
.Lw_msg_nl:
    .asciz "\n"
.Lw_msg_ready:
    .asciz "J: warm ready\n"
.Lw_msg_stall:
    .asciz "J: warm stalled\n"
.Lw_msg_refused:
    .asciz "J: warm refused\n"
j_warm_record_end:
"#
);

/// The warm record bytes embedded in this kernel image.
pub fn warm_record_fixture() -> &'static [u8] {
	unsafe {
		let start = ptr::addr_of!(j_warm_record_start) as u64;
		let end = ptr::addr_of!(j_warm_record_end) as u64;
		core::slice::from_raw_parts(start as *const u8, end.saturating_sub(start) as usize)
	}
}

/// Scan an image for a valid warm record header, returning `(offset, flags)`.
/// A record counts only when the magic matches and the version and ABI fields
/// are exactly the ones this kernel implements.
pub fn find_warm_record(image: &[u8]) -> Option<(usize, u32)> {
	if image.len() < WARM_HEADER_SIZE {
		return None;
	}
	let mut at = 0usize;
	while at + WARM_HEADER_SIZE <= image.len() {
		if image[at..at + 8] == WARM_MAGIC {
			let version = u32::from_le_bytes([
				image[at + 8],
				image[at + 9],
				image[at + 10],
				image[at + 11],
			]);
			let abi = u32::from_le_bytes([
				image[at + 12],
				image[at + 13],
				image[at + 14],
				image[at + 15],
			]);
			let flags = u32::from_le_bytes([
				image[at + 16],
				image[at + 17],
				image[at + 18],
				image[at + 19],
			]);
			if version == WARM_VERSION && abi == WARM_ABI {
				return Some((at, flags));
			}
		}
		at += 1;
	}
	None
}

/// Physical entry address of the warm record inside a copied image.
pub fn entry_address(image_base: u64, record_off: usize) -> Option<u64> {
	let code_off = (record_off as u64).checked_add(WARM_HEADER_SIZE as u64)?;
	image_base.checked_add(code_off)
}

struct Hex16(u64);

impl core::fmt::Display for Hex16 {
	fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
		let mut shift = 60i32;
		while shift >= 0 {
			let digit = ((self.0 >> shift) & 0xF) as u8;
			let ch = if digit < 10 {
				b'0' + digit
			}
			else {
				b'a' + digit - 10
			};
			f.write_char(ch as char)?;
			shift -= 4;
		}
		Ok(())
	}
}

fn refuse(code: &str) -> bool {
	let _ = writeln!(Console, "J: handoff refused {}", code);
	true
}

/// If a staged update slot image is present in fw_cfg (`opt/j/update`),
/// validate it and hand off to it; returns true when an update was present
/// (whether it succeeded, was refused or was aborted). With no update this
/// prints nothing and returns false so the cold boot continues normally.
pub fn boot_if_present() -> bool {
	let Some((_, file_size)) = storage::fw_file(UPDATE_FW_NAME) else {
		return false;
	};
	unsafe {
		j_hal::x86::cli();
	}
	let size = file_size as usize;
	if size <= j_reload::DESCRIPTOR_SIZE || size > WARM_SLOT_MAX {
		return refuse("JWARM_BAD_SIZE");
	}
	let pages = (size + FRAME_SIZE as usize - 1) / FRAME_SIZE as usize;
	let slot_base = match frame::global().alloc_contiguous(pages) {
		Some(base) => base,
		None => return refuse("JWARM_NO_MEMORY"),
	};
	let slot_len = pages * FRAME_SIZE as usize;
	unsafe {
		ptr::write_bytes(slot_base as *mut u8, 0, slot_len);
	}
	let slot = unsafe { core::slice::from_raw_parts_mut(slot_base as *mut u8, slot_len) };
	let Some(read) = storage::fw_file_read(UPDATE_FW_NAME, slot) else {
		return refuse("JWARM_READ");
	};
	let slot = &slot[..read];
	let desc = match j_reload::verify_slot_image(slot) {
		Ok(desc) => desc,
		Err(err) => return refuse(err.code()),
	};
	let image = &slot[j_reload::DESCRIPTOR_SIZE..];
	let image_base = slot_base + j_reload::DESCRIPTOR_SIZE as u64;
	let Some((record_off, warm_flags)) = find_warm_record(image) else {
		return refuse("JWARM_MISSING");
	};
	if warm_flags & !WARM_FLAG_STALL != 0 {
		return refuse("JWARM_BAD_FLAGS");
	}
	let Some(entry) = entry_address(image_base, record_off) else {
		return refuse("JWARM_MISSING");
	};
	if record_off + WARM_HEADER_SIZE >= image.len() {
		return refuse("JWARM_MISSING");
	}

	// Build the handoff block for the new kernel.
	let state_blocks = storage::fw_file(STATE_FW_NAME)
		.map(|(_, bytes)| bytes as u64 / 512)
		.filter(|blocks| *blocks > 0)
		.unwrap_or(64);
	let mut tag = [0u8; j_handoff::MAX_BUILD_TAG];
	let tag_text = b"warm-handoff";
	tag[..tag_text.len()].copy_from_slice(tag_text);
	let block = j_handoff::HandoffBlock {
		format_version: j_handoff::FORMAT_VERSION,
		state_layout_abi: STATE_LAYOUT_ABI,
		build_id: desc.build_id,
		memmap_count: 0,
		state: j_handoff::StateDescriptor {
			slot: j_handoff::SLOT_A,
			block_count: state_blocks,
			journal_id: 1,
		},
		console_kind: j_handoff::CONSOLE_COM1,
		console_baud: 38400,
		build_flags: 0,
		build_tag_len: tag_text.len() as u8,
		build_tag: tag,
	};
	if let Err(err) = j_handoff::check_compatibility(&block, desc.build_id, STATE_LAYOUT_ABI) {
		return refuse(err.code());
	}
	let (ram_base, ram_len) = frame::global().region();
	let entries = [
		j_handoff::MemMapEntry {
			base: ram_base,
			length: ram_len,
			kind: j_handoff::KIND_USABLE,
		},
		j_handoff::MemMapEntry {
			base: slot_base,
			length: slot_len as u64,
			kind: j_handoff::KIND_KERNEL,
		},
	];
	let block_frame = match frame::global().alloc_zeroed() {
		Some(frame) => frame,
		None => return refuse("JWARM_NO_MEMORY"),
	};
	let block_slice =
		unsafe { core::slice::from_raw_parts_mut(block_frame as *mut u8, FRAME_SIZE as usize) };
	let block_len = match j_handoff::encode(&block, &entries, block_slice) {
		Ok(len) => len,
		Err(err) => return refuse(err.code()),
	};
	let params_frame = match frame::global().alloc_zeroed() {
		Some(frame) => frame,
		None => return refuse("JWARM_NO_MEMORY"),
	};
	let ready_frame = match frame::global().alloc_zeroed() {
		Some(frame) => frame,
		None => return refuse("JWARM_NO_MEMORY"),
	};
	let stack_frame = match frame::global().alloc_zeroed() {
		Some(frame) => frame,
		None => return refuse("JWARM_NO_MEMORY"),
	};
	let params = WarmParams {
		handoff_ptr: block_frame,
		handoff_len: block_len as u64,
		ready_ptr: ready_frame,
		build_id: desc.build_id,
		flags: 0,
	};
	unsafe {
		ptr::write_volatile(params_frame as *mut WarmParams, params);
	}
	let stack_top = (stack_frame + FRAME_SIZE) & !0xF;

	// Quiesce the scheduler and bring the AP online to run the new entry while
	// this CPU keeps the watchdog.
	arch::prepare_idt();
	let _ = smp::start_aps();
	if smp::online_count() < 2 {
		return refuse("JWARM_NO_AP");
	}
	let _ = writeln!(Console, "J: handoff slot ok build {}", Hex16(desc.build_id));
	let _ = writeln!(Console, "J: handoff image {} bytes entry {:#x}", image.len(), entry);
	let _ = writeln!(Console, "J: handoff go");
	smp::arm_ap_jump(entry, params_frame, stack_top);

	let start = j_hal::x86::rdtsc();
	let mut ok = false;
	loop {
		let ready = unsafe { ptr::read_volatile(ready_frame as *const u64) };
		if ready == READY_MAGIC {
			ok = true;
			break;
		}
		if j_hal::x86::rdtsc().wrapping_sub(start) > WARM_WATCHDOG_CYCLES {
			break;
		}
		j_hal::x86::pause();
	}
	if ok {
		let _ = writeln!(Console, "J: handoff ok");
	}
	else {
		let _ = writeln!(Console, "J: handoff aborted no ready marker");
	}
	true
}

/// Pure handoff checks run by `selftest::run_all`: the embedded warm record is
/// discoverable, `j-reload` slot pack/verify refuses corruption, and the
/// handoff block round-trips with the checksum bytes the warm stub recomputes.
pub fn selftest() -> Result<(), &'static str> {
	let record = warm_record_fixture();
	if record.len() <= WARM_HEADER_SIZE || find_warm_record(record) != Some((0, 0)) {
		return Err("warm record scan");
	}
	let mut tiny = [0u8; 16];
	tiny[0] = b'M';
	tiny[1] = b'Z';
	if find_warm_record(&tiny).is_some() || find_warm_record(&[]).is_some() {
		return Err("warm record false positive");
	}
	let mut image = [0u8; 512];
	image[0] = b'M';
	image[1] = b'Z';
	for (i, byte) in image.iter_mut().enumerate().skip(2) {
		*byte = (i as u8).wrapping_mul(7).wrapping_add(3);
	}
	let mut slot = [0u8; 640];
	let desc = j_reload::pack_slot_image(&mut slot, j_reload::Slot::B, "selftest", &image)
		.map_err(|_| "slot pack")?;
	let verified = j_reload::verify_slot_image(&slot).map_err(|_| "slot verify")?;
	if verified.build_id != desc.build_id || verified.slot != j_reload::Slot::B {
		return Err("slot descriptor mismatch");
	}
	slot[200] ^= 0xFF;
	if j_reload::verify_slot_image(&slot).is_ok() {
		return Err("corrupt slot accepted");
	}
	let mut block_tag = [0u8; j_handoff::MAX_BUILD_TAG];
	block_tag[..5].copy_from_slice(b"test!");
	let block = j_handoff::HandoffBlock {
		format_version: j_handoff::FORMAT_VERSION,
		state_layout_abi: STATE_LAYOUT_ABI,
		build_id: desc.build_id,
		memmap_count: 0,
		state: j_handoff::StateDescriptor {
			slot: j_handoff::SLOT_A,
			block_count: 64,
			journal_id: 1,
		},
		console_kind: j_handoff::CONSOLE_COM1,
		console_baud: 38400,
		build_flags: 0,
		build_tag_len: 5,
		build_tag: block_tag,
	};
	let entries = [j_handoff::MemMapEntry {
		base: 0x1000_0000,
		length: 0x1000_0000,
		kind: j_handoff::KIND_USABLE,
	}];
	let mut raw = [0u8; 256];
	let len = j_handoff::encode(&block, &entries, &mut raw).map_err(|_| "block encode")?;
	let decoded = j_handoff::decode(&raw[..len]).map_err(|_| "block decode")?;
	if j_handoff::check_compatibility(&decoded, desc.build_id, STATE_LAYOUT_ABI).is_err() {
		return Err("block compatibility");
	}
	if j_handoff::check_compatibility(&decoded, desc.build_id ^ 1, STATE_LAYOUT_ABI).is_ok() {
		return Err("block compatibility accepted mismatch");
	}
	if raw[0..8] != j_handoff::MAGIC {
		return Err("handoff magic");
	}
	let stored = u32::from_le_bytes([raw[124], raw[125], raw[126], raw[127]]);
	if stored != j_handoff::checksum32(&raw[..124]) {
		return Err("handoff checksum");
	}
	if READY_MAGIC.to_le_bytes() != *b"JWREADY!" {
		return Err("ready magic");
	}
	Ok(())
}
