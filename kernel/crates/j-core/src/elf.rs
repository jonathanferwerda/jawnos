//! A minimal ELF64 executable loader.
//!
//! Parses an ET_EXEC, little-endian, EM_X86_64 ELF image and maps each PT_LOAD
//! segment into an `AddressSpace`, zero-filling the tail of the last page,
//! refusing out-of-bounds or overflowing headers, and applying NX/WRITE from
//! the program-header flags. The loader owns only page-table work; running the
//! image is the caller's job (`docs/j-kernel.md` slice 1).
use crate::frame::{FrameAllocator, FRAME_SIZE};
use crate::paging::{AddressSpace, PTE_NX, PTE_PRESENT, PTE_USER, PTE_WRITE};

const ELF_MAGIC: [u8; 4] = [0x7F, b'E', b'L', b'F'];
const ELFCLASS64: u8 = 2;
const ELFDATA2LSB: u8 = 1;
const ET_EXEC: u16 = 2;
const EM_X86_64: u16 = 62;
const PT_LOAD: u32 = 1;
const PF_X: u32 = 1;
const PF_W: u32 = 2;
const PF_R: u32 = 4;
const ELF_HEADER_SIZE: usize = 64;
const PROGRAM_HEADER_SIZE: usize = 56;

/// Why an ELF image was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ElfError {
	/// The image is shorter than an ELF header.
	TooSmall,
	/// Bad magic, class, data encoding, type or machine.
	BadFormat,
	/// The program-header table is outside the image.
	BadHeader,
	/// A PT_LOAD segment points outside the image or overflows.
	BadSegment,
	/// A page could not be mapped or allocated.
	MapFailed,
}

/// What the loader mapped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LoadedElf {
	/// Entry-point virtual address.
	pub entry: u64,
	/// Pages mapped (one frame each).
	pub pages: usize,
	/// Lowest and highest virtual addresses touched (page aligned).
	pub start: u64,
	pub end: u64,
}

fn u16_at(image: &[u8], at: usize) -> Option<u16> {
	if at.checked_add(2)? > image.len() {
		return None;
	}
	Some(u16::from_le_bytes([image[at], image[at + 1]]))
}

fn u32_at(image: &[u8], at: usize) -> Option<u32> {
	if at.checked_add(4)? > image.len() {
		return None;
	}
	Some(u32::from_le_bytes([image[at], image[at + 1], image[at + 2], image[at + 3]]))
}

fn u64_at(image: &[u8], at: usize) -> Option<u64> {
	if at.checked_add(8)? > image.len() {
		return None;
	}
	let mut bytes = [0u8; 8];
	bytes.copy_from_slice(&image[at..at + 8]);
	Some(u64::from_le_bytes(bytes))
}

fn page_down(v: u64) -> u64 {
	v & !(FRAME_SIZE - 1)
}

fn page_up(v: u64) -> Option<u64> {
	v.checked_add(FRAME_SIZE - 1).map(page_down)
}

fn check_header(image: &[u8]) -> Result<(u64, u64, usize, usize), ElfError> {
	if image.len() < ELF_HEADER_SIZE {
		return Err(ElfError::TooSmall);
	}
	if image[0..4] != ELF_MAGIC
		|| image[4] != ELFCLASS64
		|| image[5] != ELFDATA2LSB
		|| image[6] != 1
	{
		return Err(ElfError::BadFormat);
	}
	let e_type = u16_at(image, 16).ok_or(ElfError::TooSmall)?;
	let e_machine = u16_at(image, 18).ok_or(ElfError::TooSmall)?;
	if e_type != ET_EXEC || e_machine != EM_X86_64 {
		return Err(ElfError::BadFormat);
	}
	let entry = u64_at(image, 24).ok_or(ElfError::TooSmall)?;
	let phoff = u64_at(image, 32).ok_or(ElfError::TooSmall)?;
	let phentsize = u16_at(image, 54).ok_or(ElfError::TooSmall)? as usize;
	let phnum = u16_at(image, 56).ok_or(ElfError::TooSmall)? as usize;
	if phentsize != PROGRAM_HEADER_SIZE || phnum == 0 {
		return Err(ElfError::BadHeader);
	}
	let table_size = phnum.checked_mul(phentsize).ok_or(ElfError::BadHeader)?;
	let table_end = (phoff as usize).checked_add(table_size).ok_or(ElfError::BadHeader)?;
	if (phoff as usize) > image.len() || table_end > image.len() {
		return Err(ElfError::BadHeader);
	}
	Ok((entry, phoff, phentsize, phnum))
}

/// Load `image` into `space` using frames from `alloc` and refusing any
/// PT_LOAD segment or entry point outside the virtual window `lo..hi` before
/// anything is mapped. Used by ring-3 `spawn_elf` so an image can never touch
/// the shared kernel half or a reserved page.
pub fn load_elf_in(
	alloc: &mut FrameAllocator,
	space: &mut AddressSpace,
	image: &[u8],
	user: bool,
	lo: u64,
	hi: u64,
) -> Result<LoadedElf, ElfError> {
	let (entry, phoff, phentsize, phnum) = check_header(image)?;
	if entry < lo || entry >= hi {
		return Err(ElfError::BadSegment);
	}
	let mut saw_load = false;
	for index in 0..phnum {
		let base = phoff as usize + index * phentsize;
		let p_type = u32_at(image, base).ok_or(ElfError::BadHeader)?;
		if p_type != PT_LOAD {
			continue;
		}
		saw_load = true;
		let p_vaddr = u64_at(image, base + 16).ok_or(ElfError::BadHeader)?;
		let p_filesz = u64_at(image, base + 32).ok_or(ElfError::BadHeader)?;
		let p_memsz = u64_at(image, base + 40).ok_or(ElfError::BadHeader)?;
		if p_memsz < p_filesz || p_memsz == 0 {
			return Err(ElfError::BadSegment);
		}
		let mem_end = p_vaddr.checked_add(p_memsz).ok_or(ElfError::BadSegment)?;
		let seg_start = page_down(p_vaddr);
		let seg_end = page_up(mem_end).ok_or(ElfError::BadSegment)?;
		if seg_start < lo || seg_end > hi {
			return Err(ElfError::BadSegment);
		}
	}
	if !saw_load {
		return Err(ElfError::BadSegment);
	}
	load_elf(alloc, space, image, user)
}

/// Load `image` into `space` using frames from `alloc`. When `user` is true
/// the mapped pages carry PTE_USER; otherwise they are supervisor-only.
pub fn load_elf(
	alloc: &mut FrameAllocator,
	space: &mut AddressSpace,
	image: &[u8],
	user: bool,
) -> Result<LoadedElf, ElfError> {
	let (entry, phoff, phentsize, phnum) = check_header(image)?;
	let mut pages = 0usize;
	let mut start = u64::MAX;
	let mut end = 0u64;
	let mut saw_load = false;

	for index in 0..phnum {
		let base = phoff as usize + index * phentsize;
		let p_type = u32_at(image, base).ok_or(ElfError::BadHeader)?;
		if p_type != PT_LOAD {
			continue;
		}
		saw_load = true;
		let p_flags = u32_at(image, base + 4).ok_or(ElfError::BadHeader)?;
		let p_offset = u64_at(image, base + 8).ok_or(ElfError::BadHeader)?;
		let p_vaddr = u64_at(image, base + 16).ok_or(ElfError::BadHeader)?;
		let p_filesz = u64_at(image, base + 32).ok_or(ElfError::BadHeader)?;
		let p_memsz = u64_at(image, base + 40).ok_or(ElfError::BadHeader)?;
		if p_memsz < p_filesz || p_memsz == 0 {
			return Err(ElfError::BadSegment);
		}
		let file_end = p_offset.checked_add(p_filesz).ok_or(ElfError::BadSegment)?;
		if (p_offset as usize) > image.len() || file_end > image.len() as u64 {
			return Err(ElfError::BadSegment);
		}
		let mem_end = p_vaddr.checked_add(p_memsz).ok_or(ElfError::BadSegment)?;
		let seg_start = page_down(p_vaddr);
		let seg_end = page_up(mem_end).ok_or(ElfError::BadSegment)?;
		start = start.min(seg_start);
		end = end.max(seg_end);

		let mut page = seg_start;
		while page < seg_end {
			let frame = alloc.alloc_zeroed().ok_or(ElfError::MapFailed)?;
			// Copy the part of this page covered by the file-backed segment.
			let page_end = page + FRAME_SIZE;
			let copy_start = page.max(p_vaddr);
			let copy_end = page_end.min(p_vaddr + p_filesz);
			if copy_start < copy_end {
				let src = (p_offset + (copy_start - p_vaddr)) as usize;
				let len = (copy_end - copy_start) as usize;
				let dst = (frame + (copy_start - page)) as *mut u8;
				unsafe {
					core::ptr::copy_nonoverlapping(image.as_ptr().add(src), dst, len);
				}
			}
			let mut flags = PTE_PRESENT;
			if p_flags & PF_W != 0 {
				flags |= PTE_WRITE;
			}
			if p_flags & PF_X == 0 {
				flags |= PTE_NX;
			}
			if user {
				flags |= PTE_USER;
			}
			let _ = PF_R;
			space.map_page(alloc, page, frame, flags).map_err(|_| ElfError::MapFailed)?;
			pages += 1;
			page = page_end;
		}
	}
	if !saw_load {
		return Err(ElfError::BadSegment);
	}
	Ok(LoadedElf { entry, pages, start, end })
}
