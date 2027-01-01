//! x86_64 four-level paging: per-process address spaces and the kernel's
//! identity map.
//!
//! Page-table pages are physical frames from `FrameAllocator`, accessed through
//! the kernel identity map (so a physical address is also a valid pointer).
//! An `AddressSpace` owns its PML4; `map_page` / `unmap_page` / `translate`
//! implement the x86_64 4-level walk, refusing huge leaves and overlapping
//! mappings. `build_kernel_identity` maps the low 4 GiB with 2 MiB pages so
//! the kernel (and the boot loader's identity mapping) survives a CR3 switch.
use crate::frame::{FrameAllocator, FRAME_SIZE};
use core::ptr;

/// Bytes per page.
pub const PAGE_SIZE: u64 = FRAME_SIZE;
/// Clear the low 12 offset bits of a virtual or physical address.
pub const PAGE_MASK: u64 = !(PAGE_SIZE - 1);

/// Present.
pub const PTE_PRESENT: u64 = 1 << 0;
/// Read/write.
pub const PTE_WRITE: u64 = 1 << 1;
/// User accessible.
pub const PTE_USER: u64 = 1 << 2;
/// Page-level write-through.
pub const PTE_PWT: u64 = 1 << 3;
/// Page-level cache disable.
pub const PTE_PCD: u64 = 1 << 4;
/// Accessed.
pub const PTE_ACCESSED: u64 = 1 << 5;
/// Dirty.
pub const PTE_DIRTY: u64 = 1 << 6;
/// Huge page (2 MiB in a PD, 1 GiB in a PDPT).
pub const PTE_HUGE: u64 = 1 << 7;
/// Global.
pub const PTE_GLOBAL: u64 = 1 << 8;
/// No-execute (bit 63).
pub const PTE_NX: u64 = 1 << 63;
/// Physical-address mask inside a page-table entry (bits 12..51).
pub const PTE_ADDR_MASK: u64 = 0x000F_FFFF_FFFF_F000;

/// Why a mapping operation failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MapError {
	/// A page-table or data frame could not be allocated.
	OutOfMemory,
	/// The virtual or physical address is not page aligned, or the space is empty.
	BadAddress,
	/// A mapping already exists at this virtual address.
	AlreadyMapped,
	/// No mapping exists at this virtual address.
	NotMapped,
}

#[inline]
unsafe fn read_entry(table: u64, index: usize) -> u64 {
	ptr::read_volatile((table + (index as u64) * 8) as *const u64)
}

#[inline]
unsafe fn write_entry(table: u64, index: usize, value: u64) {
	ptr::write_volatile((table + (index as u64) * 8) as *mut u64, value);
}

fn split_indices(virt: u64) -> [usize; 4] {
	[
		((virt >> 39) & 0x1FF) as usize,
		((virt >> 30) & 0x1FF) as usize,
		((virt >> 21) & 0x1FF) as usize,
		((virt >> 12) & 0x1FF) as usize,
	]
}

/// A process address space rooted at one physical PML4 frame.
#[derive(Clone, Copy)]
pub struct AddressSpace {
	root: u64,
}

impl AddressSpace {
	/// An empty (invalid) handle; `new` creates a usable space.
	pub const fn empty() -> Self {
		AddressSpace { root: 0 }
	}

	/// Allocate a zeroed PML4 frame and return a new address space.
	pub fn new(alloc: &mut FrameAllocator) -> Result<Self, MapError> {
		let root = alloc.alloc_zeroed().ok_or(MapError::OutOfMemory)?;
		Ok(AddressSpace { root })
	}

	/// Physical address of the PML4 (what CR3 would hold).
	pub fn root(&self) -> u64 {
		self.root
	}

	/// Wrap an existing PML4 physical address (e.g. the kernel identity root).
	pub fn from_root(root: u64) -> Self {
		AddressSpace { root }
	}

	/// True when this handle has a PML4.
	pub fn is_valid(&self) -> bool {
		self.root != 0
	}

	/// Map one 4 KiB page `virt -> phys` with the low permission bits in
	/// `flags` (PTE_WRITE, PTE_USER, PTE_NX, ...). Intermediate tables are
	/// allocated from `alloc` on demand and marked user/writable so a user
	/// mapping can be added at any level.
	pub fn map_page(
		&mut self,
		alloc: &mut FrameAllocator,
		virt: u64,
		phys: u64,
		flags: u64,
	) -> Result<(), MapError> {
		if self.root == 0 || virt & !PAGE_MASK != 0 || phys & !PAGE_MASK != 0 {
			return Err(MapError::BadAddress);
		}
		let idx = split_indices(virt);
		let mut table = self.root;
		for level in 0..3 {
			let entry = unsafe { read_entry(table, idx[level]) };
			if entry & PTE_PRESENT == 0 {
				let next = alloc.alloc_zeroed().ok_or(MapError::OutOfMemory)?;
				unsafe {
					write_entry(table, idx[level], next | PTE_PRESENT | PTE_WRITE | PTE_USER);
				}
				table = next;
			}
			else {
				if entry & PTE_HUGE != 0 {
					return Err(MapError::AlreadyMapped);
				}
				table = entry & PTE_ADDR_MASK;
			}
		}
		let leaf = unsafe { read_entry(table, idx[3]) };
		if leaf & PTE_PRESENT != 0 {
			return Err(MapError::AlreadyMapped);
		}
		let perms = flags & !PTE_ADDR_MASK & !PTE_PRESENT;
		unsafe {
			write_entry(table, idx[3], (phys & PTE_ADDR_MASK) | perms | PTE_PRESENT);
		}
		Ok(())
	}

	/// Unmap one 4 KiB page and return the physical frame it pointed at.
	pub fn unmap_page(&mut self, virt: u64) -> Result<u64, MapError> {
		if self.root == 0 || virt & !PAGE_MASK != 0 {
			return Err(MapError::BadAddress);
		}
		let idx = split_indices(virt);
		let mut table = self.root;
		for level in 0..3 {
			let entry = unsafe { read_entry(table, idx[level]) };
			if entry & PTE_PRESENT == 0 || entry & PTE_HUGE != 0 {
				return Err(MapError::NotMapped);
			}
			table = entry & PTE_ADDR_MASK;
		}
		let leaf = unsafe { read_entry(table, idx[3]) };
		if leaf & PTE_PRESENT == 0 {
			return Err(MapError::NotMapped);
		}
		unsafe {
			write_entry(table, idx[3], 0);
			j_hal::x86::invlpg(virt);
		}
		Ok(leaf & PTE_ADDR_MASK)
	}

	/// Translate `virt` to `(phys, permission bits)`, walking 4 KiB pages and
	/// 2 MiB / 1 GiB huge leaves.
	pub fn translate_flags(&self, virt: u64) -> Option<(u64, u64)> {
		if self.root == 0 {
			return None;
		}
		let idx = split_indices(virt);
		let e4 = unsafe { read_entry(self.root, idx[0]) };
		if e4 & PTE_PRESENT == 0 || e4 & PTE_HUGE != 0 {
			return None;
		}
		let e3 = unsafe { read_entry(e4 & PTE_ADDR_MASK, idx[1]) };
		if e3 & PTE_PRESENT == 0 {
			return None;
		}
		if e3 & PTE_HUGE != 0 {
			let base = e3 & PTE_ADDR_MASK & !0x3FFF_FFFF;
			return Some((base | (virt & 0x3FFF_FFFF), e3 & !PTE_ADDR_MASK & !PTE_PRESENT));
		}
		let e2 = unsafe { read_entry(e3 & PTE_ADDR_MASK, idx[2]) };
		if e2 & PTE_PRESENT == 0 {
			return None;
		}
		if e2 & PTE_HUGE != 0 {
			let base = e2 & PTE_ADDR_MASK & !0x1F_FFFF;
			return Some((base | (virt & 0x1F_FFFF), e2 & !PTE_ADDR_MASK & !PTE_PRESENT));
		}
		let e1 = unsafe { read_entry(e2 & PTE_ADDR_MASK, idx[3]) };
		if e1 & PTE_PRESENT == 0 {
			return None;
		}
		Some((e1 & PTE_ADDR_MASK, e1 & !PTE_ADDR_MASK & !PTE_PRESENT))
	}

	/// Translate `virt` to its physical page base.
	pub fn translate(&self, virt: u64) -> Option<u64> {
		self.translate_flags(virt).map(|(phys, _)| phys)
	}

	/// Share the kernel's low-half mappings (PML4 slot 0) with this space so
	/// the kernel stays mapped across a CR3 switch.
	pub fn share_kernel_half(&mut self, kernel_root: u64) {
		if self.root == 0 || kernel_root == 0 {
			return;
		}
		let entry = unsafe { read_entry(kernel_root, 0) };
		unsafe {
			write_entry(self.root, 0, entry);
		}
	}
}

/// One page-aligned 4 KiB page-table page.
#[repr(align(4096))]
#[derive(Clone, Copy)]
struct PageTable(#[allow(dead_code)] [u64; 512]);

static mut KERNEL_PML4: PageTable = PageTable([0; 512]);
static mut KERNEL_PDPT: PageTable = PageTable([0; 512]);
static mut KERNEL_PDS: [PageTable; 4] = [PageTable([0; 512]); 4];

/// Build the kernel identity map for the low 4 GiB using 2 MiB huge pages and
/// return the physical PML4 address. Also copies it into the PML4 slot 0 of
/// nothing else; callers can `share_kernel_half` from it.
pub fn build_kernel_identity() -> u64 {
	unsafe {
		let pml4 = ptr::addr_of_mut!(KERNEL_PML4) as u64;
		let pdpt = ptr::addr_of_mut!(KERNEL_PDPT) as u64;
		let pds = ptr::addr_of_mut!(KERNEL_PDS) as u64;
		for i in 0..512 {
			write_entry(pml4, i, 0);
			write_entry(pdpt, i, 0);
		}
		write_entry(pml4, 0, pdpt | PTE_PRESENT | PTE_WRITE);
		let stride = core::mem::size_of::<PageTable>() as u64;
		for g in 0..4usize {
			let pd = pds + (g as u64) * stride;
			write_entry(pdpt, g, pd | PTE_PRESENT | PTE_WRITE);
			for j in 0..512usize {
				let phys = ((g * 512 + j) as u64) * 0x20_0000;
				let mut flags = PTE_PRESENT | PTE_WRITE | PTE_HUGE;
				// The local APIC is MMIO: map its 2 MiB page uncached (PCD|PWT).
				if phys == 0xFEE0_0000 {
					flags |= PTE_PCD | PTE_PWT;
				}
				write_entry(pd, j, phys | flags);
			}
		}
		pml4
	}
}

/// Kernel virtual window for MMIO placed above the identity-mapped 4 GiB:
/// PDPT slot 256 (VA 0x0000_0040_0000_0000) inside PML4 slot 0, which every
/// address space shares, so syscall context sees the mapping too.
pub const KERNEL_MMIO_VA: u64 = 0x0000_0040_0000_0000;
const KERNEL_MMIO_PDPT_INDEX: usize = 256;
const KERNEL_MMIO_MAX_PAGES: usize = 512 * 16;
static mut KERNEL_MMIO_PD: PageTable = PageTable([0; 512]);
static mut KERNEL_MMIO_PTS: [PageTable; 16] = [PageTable([0; 512]); 16];
static mut KERNEL_MMIO_CURSOR: u64 = 0;

/// Map a page-aligned physical MMIO window (`phys`, `len` bytes, rounded up
/// to 4 KiB pages) at the next free kernel virtual window and return its
/// virtual base. The pages are mapped uncached (PCD|PWT) in the shared slot-0
/// PDPT table so the mapping is visible from every user address space too.
pub fn map_kernel_mmio(phys: u64, len: u64) -> Result<u64, MapError> {
	if len == 0 || phys & !PAGE_MASK != 0 || phys < 0x1_0000_0000 {
		return Err(MapError::BadAddress);
	}
	let pages = ((len + PAGE_SIZE - 1) / PAGE_SIZE) as usize;
	if pages == 0 || pages > KERNEL_MMIO_MAX_PAGES {
		return Err(MapError::BadAddress);
	}
	unsafe {
		let pd = ptr::addr_of_mut!(KERNEL_MMIO_PD) as u64;
		let pts = ptr::addr_of_mut!(KERNEL_MMIO_PTS) as u64;
		let pdpt = ptr::addr_of_mut!(KERNEL_PDPT) as u64;
		if KERNEL_MMIO_CURSOR == 0 {
			KERNEL_MMIO_CURSOR = KERNEL_MMIO_VA;
		}
		// The VA cursor starts at the window base; page index is derived from
		// the cursor offset. Install the PD once.
		let base_offset = KERNEL_MMIO_CURSOR - KERNEL_MMIO_VA;
		let first_page = (base_offset / PAGE_SIZE) as usize;
		if first_page + pages > KERNEL_MMIO_MAX_PAGES {
			return Err(MapError::OutOfMemory);
		}
		write_entry(pdpt, KERNEL_MMIO_PDPT_INDEX, pd | PTE_PRESENT | PTE_WRITE);
		let pd_stride = core::mem::size_of::<PageTable>() as u64;
		for i in 0..pages {
			let index = first_page + i;
			let pt_index = index / 512;
			let pt = pts + (pt_index as u64) * pd_stride;
			if index % 512 == 0 {
				write_entry(pd, pt_index, pt | PTE_PRESENT | PTE_WRITE);
			}
			write_entry(
				pt,
				index % 512,
				(phys + (i as u64) * PAGE_SIZE) | PTE_PRESENT | PTE_WRITE | PTE_PCD | PTE_PWT,
			);
		}
		let va = KERNEL_MMIO_CURSOR;
		KERNEL_MMIO_CURSOR += (pages as u64) * PAGE_SIZE;
		Ok(va)
	}
}

/// Build the identity map and load it into CR3.
pub fn install_kernel_identity() -> u64 {
	let root = build_kernel_identity();
	unsafe {
		j_hal::x86::write_cr3(root);
	}
	root
}
