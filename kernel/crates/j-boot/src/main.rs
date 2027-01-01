//! J boot skeleton: the x86_64 UEFI entry.
//!
//! OVMF (or any UEFI firmware) loads this PE32+ application and calls
//! `efi_main`. Slice 0 only printed to COM1; slice 1 asks UEFI for the memory
//! map, takes the largest conventional-memory region below 4 GiB as the J
//! frame allocator's usable RAM, calls `ExitBootServices`, and hands control
//! to `j_core::boot_with_region`. No UEFI services are used after that.
#![no_std]
#![no_main]

use core::mem::size_of;
use core::ptr;

const EFI_SYSTEM_TABLE_BOOT_SERVICES: usize = 0x60;
const BOOT_SERVICES_GET_MEMORY_MAP: usize = 0x38;
const BOOT_SERVICES_EXIT_BOOT_SERVICES: usize = 0xE8;
const BOOT_SERVICES_LOCATE_PROTOCOL: usize = 0x140;
/// `EFI_GRAPHICS_OUTPUT_PROTOCOL_GUID` = 9042a9de-23dc-4a38-96fb-7aded080516a.
const GOP_GUID: [u8; 16] = [
	0xde, 0xa9, 0x42, 0x90, 0xdc, 0x23, 0x38, 0x4a, 0x96, 0xfb, 0x7a, 0xde, 0xd0, 0x80, 0x51, 0x6a,
];
const EFI_CONVENTIONAL_MEMORY: u32 = 7;
const MIN_REGION_BYTES: u64 = 4 * 1024 * 1024;
const MAX_REGION_BYTES: u64 = 256 * 1024 * 1024;
const FOUR_GIB: u64 = 0x1_0000_0000;
const MMAP_CAPACITY: usize = 32768;

#[repr(C)]
struct MemoryDescriptor {
	ty: u32,
	_pad: u32,
	physical_start: u64,
	virtual_start: u64,
	number_of_pages: u64,
	attribute: u64,
}

type GetMemoryMap =
	unsafe extern "efiapi" fn(*mut usize, *mut u8, *mut usize, *mut usize, *mut u32) -> usize;
type ExitBootServices = unsafe extern "efiapi" fn(usize, usize) -> usize;
type LocateProtocol = unsafe extern "efiapi" fn(*const u8, *mut u8, *mut *mut u8) -> usize;

static mut MMAP_BUFFER: [u8; MMAP_CAPACITY] = [0; MMAP_CAPACITY];

unsafe fn read_fn(table: *const u8, offset: usize) -> usize {
	ptr::read(table.add(offset) as *const usize)
}

/// Pick the largest conventional-memory region below 4 GiB (2 MiB aligned,
/// capped at 256 MiB for the bitmap allocator).
unsafe fn find_region(buf: *const u8, size: usize, desc_size: usize) -> Option<(u64, u64)> {
	if desc_size < size_of::<MemoryDescriptor>() {
		return None;
	}
	let mut best = (0u64, 0u64);
	let mut off = 0usize;
	while off + desc_size <= size {
		let desc = ptr::read(buf.add(off) as *const MemoryDescriptor);
		if desc.ty == EFI_CONVENTIONAL_MEMORY && desc.number_of_pages > 0 {
			let start = desc.physical_start;
			let len = desc.number_of_pages.saturating_mul(4096);
			if start < FOUR_GIB && len > best.1 {
				best = (start, len);
			}
		}
		off += desc_size;
	}
	if best.1 < MIN_REGION_BYTES {
		return None;
	}
	let end = best.0.saturating_add(best.1);
	let aligned = (best.0 + 0x1F_FFFF) & !0x1F_FFFF;
	if aligned >= end {
		return None;
	}
	let len = (end - aligned).min(MAX_REGION_BYTES);
	if len < MIN_REGION_BYTES {
		return None;
	}
	Some((aligned, len))
}

/// Read the active GOP mode (framebuffer base, size, geometry, pixel format)
/// before ExitBootServices. Returns None when the firmware has no graphics
/// output protocol or reports an unusable mode.
unsafe fn gop_framebuffer(boot_services: *const u8) -> Option<j_core::display::BootFramebuffer> {
	let locate: LocateProtocol =
		core::mem::transmute(read_fn(boot_services, BOOT_SERVICES_LOCATE_PROTOCOL));
	let mut gop: *mut u8 = ptr::null_mut();
	let status = locate(GOP_GUID.as_ptr(), ptr::null_mut(), &mut gop);
	if status != 0 || gop.is_null() {
		return None;
	}
	let mode = ptr::read(gop.add(0x18) as *const *const u8);
	if mode.is_null() {
		return None;
	}
	let info = ptr::read(mode.add(0x08) as *const *const u8);
	if info.is_null() {
		return None;
	}
	let base = ptr::read(mode.add(0x18) as *const u64);
	let size = ptr::read(mode.add(0x20) as *const u64);
	let width = ptr::read(info.add(0x04) as *const u32);
	let height = ptr::read(info.add(0x08) as *const u32);
	let pixel_format = ptr::read(info.add(0x0C) as *const u32);
	let stride = ptr::read(info.add(0x20) as *const u32);
	if base == 0 || width == 0 || height == 0 || stride == 0 || base >= FOUR_GIB {
		return None;
	}
	Some(j_core::display::BootFramebuffer { base, size, width, height, stride, pixel_format })
}

/// UEFI entry: read the memory map and the framebuffer, exit boot services
/// and boot J.
#[no_mangle]
pub extern "efiapi" fn efi_main(image: usize, system_table: usize) -> usize {
	let mut region: Option<(u64, u64)> = None;
	let mut framebuffer: Option<j_core::display::BootFramebuffer> = None;
	unsafe {
		let boot_services = ptr::read(
			(system_table as *const u8).add(EFI_SYSTEM_TABLE_BOOT_SERVICES) as *const *const u8,
		);
		let get_mmap: GetMemoryMap =
			core::mem::transmute(read_fn(boot_services, BOOT_SERVICES_GET_MEMORY_MAP));
		let exit_boot: ExitBootServices =
			core::mem::transmute(read_fn(boot_services, BOOT_SERVICES_EXIT_BOOT_SERVICES));
		let buffer = ptr::addr_of_mut!(MMAP_BUFFER) as *mut u8;
		let capacity = size_of::<[u8; MMAP_CAPACITY]>();
		let mut attempts = 0;
		while attempts < 4 {
			attempts += 1;
			let mut size = capacity;
			let mut map_key = 0usize;
			let mut desc_size = 0usize;
			let mut desc_version = 0u32;
			let status = get_mmap(&mut size, buffer, &mut map_key, &mut desc_size, &mut desc_version);
			if status != 0 || desc_size == 0 {
				continue;
			}
			let parsed = find_region(buffer, size, desc_size);
			let fb = gop_framebuffer(boot_services);
			if exit_boot(image, map_key) == 0 {
				region = parsed;
				framebuffer = fb;
				break;
			}
		}
	}
	j_core::boot_with_framebuffer(region, framebuffer)
}
