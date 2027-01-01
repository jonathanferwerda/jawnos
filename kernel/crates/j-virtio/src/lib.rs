//! J virtio split virtqueue (docs/j-kernel.md parallel slice 3c).
//!
//! A no_std, allocation-free split virtqueue over a caller-provided byte
//! buffer: the descriptor table, available ring and used ring with the
//! standard layout and alignment, chain building, publishing a head to the
//! device, and reclaiming completed chains from the used ring. Descriptor
//! addresses are stored verbatim for the device; host tests use offsets.
#![cfg_attr(not(test), no_std)]

pub const DESC_SIZE: usize = 16;
/// Available ring header: flags (u16) + idx (u16).
pub const AVAIL_HEADER: usize = 4;
/// Available ring trailer: used_event (u16).
pub const AVAIL_EVENT: usize = 2;
/// Used ring header: flags (u16) + idx (u16).
pub const USED_HEADER: usize = 4;
/// Used ring trailer: avail_event (u16).
pub const USED_EVENT: usize = 2;
pub const USED_ELEM_SIZE: usize = 8;
pub const MAX_QUEUE_SIZE: u16 = 1024;

pub const DESC_F_NEXT: u16 = 1;
pub const DESC_F_WRITE: u16 = 2;
pub const DESC_F_INDIRECT: u16 = 4;

/// A virtqueue failure; bounded so the kernel can print it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VirtioError {
	/// Queue size must be a power of two between 2 and MAX_QUEUE_SIZE.
	BadQueueSize,
	/// The caller's buffer cannot hold the queue layout.
	BufferTooSmall,
	/// A chain with no entries was requested.
	EmptyChain,
	/// The chain has more descriptors than the queue holds.
	ChainTooLong,
	/// No free descriptor is available.
	Unavailable,
	/// The available ring is full (queue size outstanding).
	RingFull,
	/// A descriptor or ring index is out of range.
	BadIndex,
	/// A descriptor chain loops instead of terminating.
	Loop,
}

/// One split-queue descriptor.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Descriptor {
	pub addr: u64,
	pub len: u32,
	pub flags: u16,
	pub next: u16,
}

/// One entry the device wrote into the used ring.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UsedElem {
	pub id: u32,
	pub len: u32,
}

fn valid_size(size: u16) -> bool {
	size >= 2 && size.is_power_of_two() && size <= MAX_QUEUE_SIZE
}

fn align_up(value: usize, align: usize) -> usize {
	(value + (align - 1)) / align * align
}

fn avail_offset_for(size: usize) -> usize {
	align_up(DESC_SIZE * size, 2)
}

fn used_offset_for(size: usize) -> usize {
	align_up(avail_offset_for(size) + AVAIL_HEADER + 2 * size + AVAIL_EVENT, 4)
}

/// Bytes a queue of `size` descriptors needs in the caller's buffer.
pub fn required_bytes(size: u16) -> Result<usize, VirtioError> {
	if !valid_size(size) {
		return Err(VirtioError::BadQueueSize);
	}
	let size = size as usize;
	Ok(used_offset_for(size) + USED_HEADER + USED_ELEM_SIZE * size + USED_EVENT)
}

fn read_u16(memory: &[u8], offset: usize) -> u16 {
	u16::from_le_bytes([memory[offset], memory[offset + 1]])
}

fn read_u32(memory: &[u8], offset: usize) -> u32 {
	u32::from_le_bytes([memory[offset], memory[offset + 1], memory[offset + 2], memory[offset + 3]])
}

fn read_u64(memory: &[u8], offset: usize) -> u64 {
	u64::from_le_bytes([
		memory[offset],
		memory[offset + 1],
		memory[offset + 2],
		memory[offset + 3],
		memory[offset + 4],
		memory[offset + 5],
		memory[offset + 6],
		memory[offset + 7],
	])
}

fn write_u16(memory: &mut [u8], offset: usize, value: u16) {
	memory[offset..offset + 2].copy_from_slice(&value.to_le_bytes());
}

fn write_u32(memory: &mut [u8], offset: usize, value: u32) {
	memory[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
}

fn write_u64(memory: &mut [u8], offset: usize, value: u64) {
	memory[offset..offset + 8].copy_from_slice(&value.to_le_bytes());
}

/// A split virtqueue borrowing the caller's queue memory.
pub struct VirtQueue<'a> {
	memory: &'a mut [u8],
	size: u16,
	avail_offset: usize,
	used_offset: usize,
	free_head: Option<u16>,
	num_free: u16,
	last_used_idx: u16,
}

impl<'a> VirtQueue<'a> {
	/// Initialise a queue of `size` descriptors over `memory`, zeroing the
	/// queue region and building the free list.
	pub fn new(memory: &'a mut [u8], size: u16) -> Result<Self, VirtioError> {
		if !valid_size(size) {
			return Err(VirtioError::BadQueueSize);
		}
		let required = required_bytes(size)?;
		if memory.len() < required {
			return Err(VirtioError::BufferTooSmall);
		}
		let size_usize = size as usize;
		let avail_offset = avail_offset_for(size_usize);
		let used_offset = used_offset_for(size_usize);
		memory[..required].fill(0);
		let mut queue = Self {
			memory,
			size,
			avail_offset,
			used_offset,
			free_head: Some(0),
			num_free: size,
			last_used_idx: 0,
		};
		for index in 0..size_usize {
			let next = if index + 1 < size_usize { (index + 1) as u16 } else { 0 };
			queue.write_descriptor(index as u16, Descriptor { addr: 0, len: 0, flags: 0, next });
		}
		Ok(queue)
	}

	/// Queue size in descriptors.
	pub fn size(&self) -> u16 {
		self.size
	}

	/// Free descriptor count.
	pub fn num_free(&self) -> u16 {
		self.num_free
	}

	fn desc_offset(index: u16) -> usize {
		index as usize * DESC_SIZE
	}

	fn read_descriptor_raw(&self, index: u16) -> Descriptor {
		let base = Self::desc_offset(index);
		Descriptor {
			addr: read_u64(self.memory, base),
			len: read_u32(self.memory, base + 8),
			flags: read_u16(self.memory, base + 12),
			next: read_u16(self.memory, base + 14),
		}
	}

	fn write_descriptor(&mut self, index: u16, descriptor: Descriptor) {
		let base = Self::desc_offset(index);
		write_u64(self.memory, base, descriptor.addr);
		write_u32(self.memory, base + 8, descriptor.len);
		write_u16(self.memory, base + 12, descriptor.flags);
		write_u16(self.memory, base + 14, descriptor.next);
	}

	/// Read one descriptor.
	pub fn descriptor(&self, index: u16) -> Result<Descriptor, VirtioError> {
		if index >= self.size {
			return Err(VirtioError::BadIndex);
		}
		Ok(self.read_descriptor_raw(index))
	}

	/// Build a descriptor chain from `(addr, len, write)` entries and return
	/// its head. The queue links the entries with NEXT and marks write-only
	/// buffers with WRITE.
	pub fn add_chain(&mut self, entries: &[(u64, u32, bool)]) -> Result<u16, VirtioError> {
		let needed = entries.len();
		if needed == 0 {
			return Err(VirtioError::EmptyChain);
		}
		if needed > self.size as usize {
			return Err(VirtioError::ChainTooLong);
		}
		if (self.num_free as usize) < needed {
			return Err(VirtioError::Unavailable);
		}
		let head = self.free_head.ok_or(VirtioError::Unavailable)?;
		let mut current = head;
		let mut after = 0u16;
		for (index, &(addr, len, write)) in entries.iter().enumerate() {
			let next_free = self.read_descriptor_raw(current).next;
			let is_last = index + 1 == needed;
			let flags = (if write { DESC_F_WRITE } else { 0 })
				| (if is_last { 0 } else { DESC_F_NEXT });
			let next = if is_last { 0 } else { next_free };
			self.write_descriptor(current, Descriptor { addr, len, flags, next });
			after = next_free;
			if !is_last {
				current = next_free;
			}
		}
		self.num_free -= needed as u16;
		self.free_head = if self.num_free == 0 { None } else { Some(after) };
		Ok(head)
	}

	/// Add a single-buffer chain and return its head.
	pub fn add_buffer(&mut self, addr: u64, len: u32, write: bool) -> Result<u16, VirtioError> {
		self.add_chain(&[(addr, len, write)])
	}

	/// Publish a chain head to the available ring.
	pub fn publish(&mut self, head: u16) -> Result<(), VirtioError> {
		if head >= self.size {
			return Err(VirtioError::BadIndex);
		}
		let avail_idx = read_u16(self.memory, self.avail_offset + 2);
		let used_idx = read_u16(self.memory, self.used_offset + 2);
		if avail_idx.wrapping_sub(used_idx) >= self.size {
			return Err(VirtioError::RingFull);
		}
		let slot = (avail_idx % self.size) as usize;
		write_u16(self.memory, self.avail_offset + AVAIL_HEADER + slot * 2, head);
		write_u16(self.memory, self.avail_offset + 2, avail_idx.wrapping_add(1));
		Ok(())
	}

	/// Take the next completed entry from the used ring, reclaiming its
	/// descriptor chain back to the free list.
	pub fn pop_used(&mut self) -> Result<Option<UsedElem>, VirtioError> {
		let used_idx = self.used_index();
		if self.last_used_idx == used_idx {
			return Ok(None);
		}
		let slot = (self.last_used_idx % self.size) as usize;
		let base = self.used_offset + USED_HEADER + slot * USED_ELEM_SIZE;
		let id = read_u32(self.memory, base);
		let len = read_u32(self.memory, base + 4);
		if id >= self.size as u32 {
			return Err(VirtioError::BadIndex);
		}
		let head = id as u16;
		let mut chain = [0u16; MAX_QUEUE_SIZE as usize];
		let mut count = 0usize;
		let mut current = head;
		loop {
			if count >= self.size as usize {
				return Err(VirtioError::Loop);
			}
			let descriptor = self.read_descriptor_raw(current);
			chain[count] = current;
			count += 1;
			if descriptor.flags & DESC_F_NEXT == 0 {
				break;
			}
			if descriptor.next >= self.size {
				return Err(VirtioError::BadIndex);
			}
			current = descriptor.next;
		}
		for &index in &chain[..count] {
			let old_head = self.free_head.unwrap_or(0);
			self.write_descriptor(index, Descriptor { addr: 0, len: 0, flags: 0, next: old_head });
			self.free_head = Some(index);
			self.num_free += 1;
		}
		self.last_used_idx = self.last_used_idx.wrapping_add(1);
		Ok(Some(UsedElem { id, len }))
	}

	/// Current available-ring index (device view).
	pub fn avail_index(&self) -> u16 {
		read_u16(self.memory, self.avail_offset + 2)
	}

	/// Current used-ring index (device writer).
	pub fn used_index(&self) -> u16 {
		read_u16(self.memory, self.used_offset + 2)
	}

	/// Last used entry this queue popped.
	pub fn last_used_index(&self) -> u16 {
		self.last_used_idx
	}

	/// Read one available-ring slot.
	pub fn avail_entry(&self, slot: u16) -> Result<u16, VirtioError> {
		if slot >= self.size {
			return Err(VirtioError::BadIndex);
		}
		Ok(read_u16(self.memory, self.avail_offset + AVAIL_HEADER + slot as usize * 2))
	}

	/// Read one used-ring slot.
	pub fn used_entry(&self, slot: u16) -> Result<UsedElem, VirtioError> {
		if slot >= self.size {
			return Err(VirtioError::BadIndex);
		}
		let base = self.used_offset + USED_HEADER + slot as usize * USED_ELEM_SIZE;
		Ok(UsedElem { id: read_u32(self.memory, base), len: read_u32(self.memory, base + 4) })
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn buffer(size: u16) -> Vec<u8> {
		vec![0u8; required_bytes(size).unwrap()]
	}

	fn complete(queue: &mut VirtQueue, id: u16, len: u32) {
		let used_idx = read_u16(queue.memory, queue.used_offset + 2);
		let slot = (used_idx % queue.size) as usize;
		let base = queue.used_offset + USED_HEADER + slot * USED_ELEM_SIZE;
		write_u32(queue.memory, base, id as u32);
		write_u32(queue.memory, base + 4, len);
		write_u16(queue.memory, queue.used_offset + 2, used_idx.wrapping_add(1));
	}

	#[test]
	fn new_validates_size_and_buffer() {
		let mut memory = buffer(8);
		assert_eq!(required_bytes(0).err(), Some(VirtioError::BadQueueSize));
		assert_eq!(required_bytes(1).err(), Some(VirtioError::BadQueueSize));
		assert_eq!(required_bytes(3).err(), Some(VirtioError::BadQueueSize));
		assert_eq!(required_bytes(5).err(), Some(VirtioError::BadQueueSize));
		assert_eq!(required_bytes(2048).err(), Some(VirtioError::BadQueueSize));
		let short = required_bytes(8).unwrap() - 1;
		let mut small = vec![0u8; short];
		assert_eq!(VirtQueue::new(&mut small, 8).err(), Some(VirtioError::BufferTooSmall));
		let queue = VirtQueue::new(&mut memory, 8).unwrap();
		assert_eq!(queue.size(), 8);
		assert_eq!(queue.num_free(), 8);
	}

	#[test]
	fn required_bytes_layout_is_aligned() {
		for size in [2u16, 8, 16, 1024] {
			let size_usize = size as usize;
			let required = required_bytes(size).unwrap();
			let avail_offset = avail_offset_for(size_usize);
			let used_offset = used_offset_for(size_usize);
			assert_eq!(avail_offset % 2, 0);
			assert_eq!(used_offset % 4, 0);
			assert_eq!(required, used_offset + USED_HEADER + USED_ELEM_SIZE * size_usize + USED_EVENT);
			assert!(avail_offset >= DESC_SIZE * size_usize);
		}
	}

	#[test]
	fn add_and_publish_single() {
		let mut memory = buffer(4);
		let mut queue = VirtQueue::new(&mut memory, 4).unwrap();
		let head = queue.add_buffer(0x1000, 64, true).unwrap();
		assert_eq!(head, 0);
		let descriptor = queue.descriptor(head).unwrap();
		assert_eq!(descriptor.addr, 0x1000);
		assert_eq!(descriptor.len, 64);
		assert_eq!(descriptor.flags, DESC_F_WRITE);
		assert_eq!(descriptor.next, 0);
		assert_eq!(queue.num_free(), 3);
		queue.publish(head).unwrap();
		assert_eq!(queue.avail_index(), 1);
		assert_eq!(queue.avail_entry(0).unwrap(), 0);
		let second = queue.add_buffer(0x2000, 8, false).unwrap();
		assert_eq!(second, 1);
		queue.publish(second).unwrap();
		assert_eq!(queue.avail_index(), 2);
		assert_eq!(queue.avail_entry(1).unwrap(), 1);
	}

	#[test]
	fn chain_builds_next_links() {
		let mut memory = buffer(8);
		let mut queue = VirtQueue::new(&mut memory, 8).unwrap();
		let head = queue.add_chain(&[(0x1000, 16, false), (0x2000, 32, true), (0x3000, 8, false)]).unwrap();
		let first = queue.descriptor(head).unwrap();
		assert_eq!(first.flags, DESC_F_NEXT);
		assert_eq!(first.next, 1);
		let second = queue.descriptor(1).unwrap();
		assert_eq!(second.flags, DESC_F_NEXT | DESC_F_WRITE);
		assert_eq!(second.next, 2);
		let third = queue.descriptor(2).unwrap();
		assert_eq!(third.flags, 0);
		assert_eq!(third.next, 0);
		assert_eq!(queue.num_free(), 5);
		queue.publish(head).unwrap();
		assert_eq!(queue.avail_entry(0).unwrap(), head);
	}

	#[test]
	fn full_queue_and_ring_full_refused() {
		let mut memory = buffer(2);
		let mut queue = VirtQueue::new(&mut memory, 2).unwrap();
		let first = queue.add_buffer(0x1000, 8, false).unwrap();
		let second = queue.add_buffer(0x2000, 8, false).unwrap();
		assert_eq!(queue.num_free(), 0);
		assert_eq!(queue.add_buffer(0x3000, 8, false).err(), Some(VirtioError::Unavailable));
		queue.publish(first).unwrap();
		queue.publish(second).unwrap();
		assert_eq!(queue.publish(first).err(), Some(VirtioError::RingFull));
		assert_eq!(queue.publish(9).err(), Some(VirtioError::BadIndex));
	}

	#[test]
	fn pop_used_reclaims_chain() {
		let mut memory = buffer(8);
		let mut queue = VirtQueue::new(&mut memory, 8).unwrap();
		let head = queue.add_chain(&[(0x1000, 16, false), (0x2000, 32, true), (0x3000, 8, false)]).unwrap();
		queue.publish(head).unwrap();
		complete(&mut queue, head, 48);
		let used = queue.pop_used().unwrap().unwrap();
		assert_eq!(used, UsedElem { id: head as u32, len: 48 });
		assert_eq!(queue.num_free(), 8);
		assert_eq!(queue.last_used_index(), 1);
		assert_eq!(queue.pop_used().unwrap(), None);
		assert_eq!(queue.used_entry(0).unwrap().id, head as u32);
	}

	#[test]
	fn pop_used_detects_loop() {
		let mut memory = buffer(4);
		let mut queue = VirtQueue::new(&mut memory, 4).unwrap();
		let head = queue.add_chain(&[(0x1000, 16, false), (0x2000, 16, true)]).unwrap();
		queue.publish(head).unwrap();
		let before = queue.descriptor(head).unwrap();
		queue.write_descriptor(head, Descriptor { flags: DESC_F_NEXT, next: head, ..before });
		complete(&mut queue, head, 32);
		assert_eq!(queue.pop_used().err(), Some(VirtioError::Loop));
		assert_eq!(queue.last_used_index(), 0);
		assert_eq!(queue.num_free(), 2);
	}

	#[test]
	fn add_chain_refuses_too_long_and_zero() {
		let mut memory = buffer(4);
		let mut queue = VirtQueue::new(&mut memory, 4).unwrap();
		assert_eq!(queue.add_chain(&[]).err(), Some(VirtioError::EmptyChain));
		let five = [(0u64, 8u32, false); 5];
		assert_eq!(queue.add_chain(&five).err(), Some(VirtioError::ChainTooLong));
		let four = [(0u64, 8u32, false); 4];
		assert!(queue.add_chain(&four).is_ok());
		assert_eq!(queue.num_free(), 0);
		assert_eq!(queue.add_buffer(0x1000, 8, false).err(), Some(VirtioError::Unavailable));
	}
}
