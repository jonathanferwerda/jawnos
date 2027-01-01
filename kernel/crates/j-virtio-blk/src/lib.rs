//! J virtio-blk first block driver (`docs/j-kernel.md` Slice 2).
//!
//! The virtio-blk request format is fixed: a 16-byte header (`type`, reserved,
//! sector), the 512-byte-sector data, and a one-byte status. The split
//! virtqueue that carries the three-descriptor chain lives in `j-virtio`; this
//! crate owns the request header, status decoding and the [`BlockDevice`]
//! implementation over a [`BlkTransport`] seam, so the queue/MMIO/PIO plumbing
//! can be supplied by the kernel's HAL and the driver stays host-testable with
//! a mock disk.
#![cfg_attr(not(test), no_std)]

pub mod legacy;

use j_block::{BlockDevice, BlockError, BLOCK_SIZE};

/// virtio-blk request type: read from the device into the driver.
pub const REQ_IN: u32 = 0;
/// virtio-blk request type: write from the driver to the device.
pub const REQ_OUT: u32 = 1;
/// Device status: success.
pub const STATUS_OK: u8 = 0;
/// Device status: I/O error.
pub const STATUS_IOERR: u8 = 1;
/// Device status: unsupported request.
pub const STATUS_UNSUPP: u8 = 2;
/// Size of the virtio-blk request header in bytes.
pub const REQUEST_HEADER_SIZE: usize = 16;
/// Byte size of one virtio-blk sector (one J block).
pub const SECTOR_SIZE: usize = 512;

/// A driver-level failure before it maps onto [`BlockError`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BlkError {
	/// The device answered with an I/O error.
	Io,
	/// The device does not support the request.
	Unsupported,
	/// The sector is past the device's capacity.
	OutOfRange,
}

/// Encode a virtio-blk request header into `buf`.
pub fn encode_request(buf: &mut [u8; REQUEST_HEADER_SIZE], req_type: u32, sector: u64) {
	buf[0..4].copy_from_slice(&req_type.to_le_bytes());
	buf[4..8].copy_from_slice(&0u32.to_le_bytes());
	buf[8..16].copy_from_slice(&sector.to_le_bytes());
}

/// Decode a virtio-blk request header: `(type, sector)`.
pub fn decode_request(buf: &[u8; REQUEST_HEADER_SIZE]) -> (u32, u64) {
	let req_type = u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]);
	let sector = u64::from_le_bytes([
		buf[8], buf[9], buf[10], buf[11], buf[12], buf[13], buf[14], buf[15],
	]);
	(req_type, sector)
}

/// Map a device status byte onto the driver result.
pub fn status_result(status: u8) -> Result<(), BlkError> {
	match status {
		STATUS_OK => Ok(()),
		STATUS_IOERR => Err(BlkError::Io),
		STATUS_UNSUPP => Err(BlkError::Unsupported),
		_ => Err(BlkError::Io),
	}
}

/// The transport a virtio-blk device plugs in behind: a real MMIO/PIO virtio
/// transport in the kernel, a mock disk in host tests.
pub trait BlkTransport {
	/// Device capacity in 512-byte sectors (virtio-blk config offset 0).
	fn capacity_sectors(&self) -> u64;
	/// Submit one request: `REQ_IN` fills `data` from the device at `sector`
	/// (the driver's read), `REQ_OUT` writes `data` to the device. Returns the
	/// device status byte.
	fn request(&mut self, req_type: u32, sector: u64, data: &mut [u8]) -> Result<u8, BlkError>;
}

/// The virtio-blk block device over a transport.
pub struct VirtioBlk<T: BlkTransport> {
	transport: T,
}

impl<T: BlkTransport> VirtioBlk<T> {
	/// Wrap a transport.
	pub fn new(transport: T) -> Self {
		Self { transport }
	}

	/// Capacity in 512-byte sectors.
	pub fn capacity_sectors(&self) -> u64 {
		self.transport.capacity_sectors()
	}

	/// The underlying transport.
	pub fn into_transport(self) -> T {
		self.transport
	}

	fn submit(&mut self, req_type: u32, sector: u64, data: &mut [u8]) -> Result<(), BlockError> {
		if sector >= self.transport.capacity_sectors() {
			return Err(BlockError::OutOfRange);
		}
		let status = self.transport.request(req_type, sector, data).map_err(|error| match error {
			BlkError::Io => BlockError::Io,
			BlkError::Unsupported => BlockError::Io,
			BlkError::OutOfRange => BlockError::OutOfRange,
		})?;
		status_result(status).map_err(|error| match error {
			BlkError::Io => BlockError::Io,
			BlkError::Unsupported => BlockError::Io,
			BlkError::OutOfRange => BlockError::OutOfRange,
		})
	}
}

impl<T: BlkTransport> BlockDevice for VirtioBlk<T> {
	fn block_count(&self) -> usize {
		let sectors = self.transport.capacity_sectors();
		if sectors > usize::MAX as u64 {
			usize::MAX / BLOCK_SIZE
		}
		else {
			sectors as usize
		}
	}

	fn read_block(&mut self, index: usize, output: &mut [u8; BLOCK_SIZE]) -> Result<(), BlockError> {
		if SECTOR_SIZE != BLOCK_SIZE {
			return Err(BlockError::Device);
		}
		self.submit(REQ_IN, index as u64, output)
	}

	fn write_block(&mut self, index: usize, input: &[u8; BLOCK_SIZE]) -> Result<(), BlockError> {
		if SECTOR_SIZE != BLOCK_SIZE {
			return Err(BlockError::Device);
		}
		let mut scratch = [0u8; BLOCK_SIZE];
		scratch.copy_from_slice(input);
		self.submit(REQ_OUT, index as u64, &mut scratch)
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use j_state;
	use std::vec::Vec;

	/// A host mock virtio-blk disk over a byte buffer.
	struct MockDisk {
		data: Vec<u8>,
		status: u8,
		requests: usize,
		last_type: u32,
		last_sector: u64,
	}

	impl MockDisk {
		fn new(sectors: usize) -> MockDisk {
			MockDisk {
				data: vec![0u8; sectors * SECTOR_SIZE],
				status: STATUS_OK,
				requests: 0,
				last_type: 0,
				last_sector: 0,
			}
		}
	}

	impl BlkTransport for MockDisk {
		fn capacity_sectors(&self) -> u64 {
			(self.data.len() / SECTOR_SIZE) as u64
		}

		fn request(&mut self, req_type: u32, sector: u64, data: &mut [u8]) -> Result<u8, BlkError> {
			self.requests += 1;
			self.last_type = req_type;
			self.last_sector = sector;
			if self.status != STATUS_OK {
				return Ok(self.status);
			}
			if data.len() != SECTOR_SIZE {
				return Err(BlkError::Io);
			}
			let start = sector as usize * SECTOR_SIZE;
			if start + SECTOR_SIZE > self.data.len() {
				return Err(BlkError::OutOfRange);
			}
			match req_type {
				REQ_IN => data.copy_from_slice(&self.data[start..start + SECTOR_SIZE]),
				REQ_OUT => self.data[start..start + SECTOR_SIZE].copy_from_slice(data),
				_ => return Ok(STATUS_UNSUPP),
			}
			Ok(STATUS_OK)
		}
	}

	#[test]
	fn request_header_round_trip() {
		let mut header = [0u8; REQUEST_HEADER_SIZE];
		encode_request(&mut header, REQ_OUT, 0x0102_0304_0506_0708);
		assert_eq!(&header[0..4], &REQ_OUT.to_le_bytes());
		assert_eq!(&header[4..8], &[0, 0, 0, 0]);
		assert_eq!(&header[8..16], &0x0102_0304_0506_0708u64.to_le_bytes());
		assert_eq!(decode_request(&header), (REQ_OUT, 0x0102_0304_0506_0708));
		encode_request(&mut header, REQ_IN, 7);
		assert_eq!(decode_request(&header), (REQ_IN, 7));
	}

	#[test]
	fn status_mapping() {
		assert_eq!(status_result(STATUS_OK), Ok(()));
		assert_eq!(status_result(STATUS_IOERR), Err(BlkError::Io));
		assert_eq!(status_result(STATUS_UNSUPP), Err(BlkError::Unsupported));
		assert_eq!(status_result(9), Err(BlkError::Io));
	}

	#[test]
	fn block_device_reads_and_writes_through_the_transport() {
		let mut disk = VirtioBlk::new(MockDisk::new(4));
		assert_eq!(disk.block_count(), 4);
		assert_eq!(disk.capacity_sectors(), 4);
		let mut block = [0u8; BLOCK_SIZE];
		disk.read_block(0, &mut block).unwrap();
		assert_eq!(block, [0u8; BLOCK_SIZE]);
		let mut data = [0u8; BLOCK_SIZE];
		for (i, byte) in data.iter_mut().enumerate() {
			*byte = (i % 251) as u8;
		}
		disk.write_block(2, &data).unwrap();
		assert_eq!(disk.transport().last_type, REQ_OUT);
		assert_eq!(disk.transport().last_sector, 2);
		let mut readback = [0u8; BLOCK_SIZE];
		disk.read_block(2, &mut readback).unwrap();
		assert_eq!(readback, data);
		assert_eq!(disk.transport().last_type, REQ_IN);
		// Blocks are independent.
		disk.read_block(1, &mut readback).unwrap();
		assert_eq!(readback, [0u8; BLOCK_SIZE]);
		// Out-of-range block refused before hitting the device.
		assert_eq!(disk.read_block(4, &mut readback), Err(BlockError::OutOfRange));
		let before = disk.transport().requests;
		assert_eq!(disk.write_block(4, &data), Err(BlockError::OutOfRange));
		assert_eq!(disk.transport().requests, before, "out-of-range does not submit");
	}

	#[test]
	fn device_status_errors_map_to_block_errors() {
		let mut transport = MockDisk::new(2);
		transport.status = STATUS_IOERR;
		let mut disk = VirtioBlk::new(transport);
		assert_eq!(disk.read_block(0, &mut [0u8; BLOCK_SIZE]), Err(BlockError::Io));
		let mut transport = MockDisk::new(2);
		transport.status = STATUS_UNSUPP;
		let mut disk = VirtioBlk::new(transport);
		assert_eq!(disk.write_block(0, &[0u8; BLOCK_SIZE]), Err(BlockError::Io));
	}

	#[test]
	fn state_journal_runs_over_the_virtio_block_device() {
		let mut disk = VirtioBlk::new(MockDisk::new(8));
		j_state::format(&mut disk).unwrap();
		let seq1 = j_state::append(&mut disk, b"first committed record").unwrap();
		let seq2 = j_state::append(&mut disk, b"second committed record").unwrap();
		assert_eq!((seq1, seq2), (1, 2));
		let header = j_state::header(&mut disk).unwrap();
		assert_eq!(header.record_count, 2);
		assert_eq!(header.committed_blocks, 2);
		let mut seen = Vec::new();
		let recovery = j_state::recover(&mut disk, |seq, payload| seen.push((seq, payload.to_vec()))).unwrap();
		assert_eq!(recovery.replayed, 2);
		assert_eq!(recovery.discarded_blocks, 5);
		assert_eq!(seen[0].0, 1);
		assert_eq!(seen[0].1, b"first committed record");
		assert_eq!(seen[1].1, b"second committed record");
		// The mock disk kept the bytes where a virtio-blk transport would.
		let transport = disk.into_transport();
		assert_eq!(&transport.data[0..8], b"JSTATE1\0");
	}

	impl<T: BlkTransport> VirtioBlk<T> {
		fn transport(&self) -> &T {
			&self.transport
		}
	}
}
