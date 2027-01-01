//! J read-only seed filesystem (docs/j-kernel.md parallel slice 2a).
//!
//! `JSEEDIMG` v1: block 0 is a 32-byte superblock, blocks 1..1+dir_blocks hold
//! 64-byte directory entries (8 per 512-byte block), and file data follows at
//! `data_start`. Every file has an FNV-1a checksum and every read is bounds
//! checked. The library is no_std and allocates nothing: the image is a byte
//! slice and the parser borrows from it.
#![cfg_attr(not(test), no_std)]

use j_block::BLOCK_SIZE;

pub const MAGIC: [u8; 8] = *b"JSEEDIMG";
pub const VERSION: u32 = 1;
pub const ENTRY_SIZE: usize = 64;
pub const MAX_NAME: usize = 31;
pub const MAX_FILES: usize = 128;

/// A seed-filesystem failure; bounded so the kernel can print it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FsError {
	TooSmall,
	BadMagic,
	UnsupportedVersion,
	BadBlockSize,
	BadDirectory,
	BadName,
	Duplicate,
	OutOfRange,
	NoSpace,
	BadChecksum,
	Missing,
	TooManyFiles,
	BufferTooSmall,
}

/// The FNV-1a 32-bit checksum the seed image stores per file.
pub fn checksum(bytes: &[u8]) -> u32 {
	let mut hash: u32 = 0x811c_9dc5;
	for byte in bytes {
		hash ^= *byte as u32;
		hash = hash.wrapping_mul(0x0100_0193);
	}
	hash
}

fn read_u32(bytes: &[u8], offset: usize) -> u32 {
	u32::from_le_bytes([bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3]])
}

fn write_u32(bytes: &mut [u8], offset: usize, value: u32) {
	bytes[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
}

fn blocks_for(length: usize) -> usize {
	match length.checked_add(BLOCK_SIZE - 1) {
		Some(rounded) => rounded / BLOCK_SIZE,
		None => usize::MAX,
	}
}

/// Validate a seed file name: 1..=31 printable ASCII bytes, no slash or
/// backslash. The directory stores names NUL-padded to 32 bytes.
fn name_bytes(name: &str) -> Result<&[u8], FsError> {
	let bytes = name.as_bytes();
	if bytes.is_empty() || bytes.len() > MAX_NAME {
		return Err(FsError::BadName);
	}
	for byte in bytes {
		if *byte < 0x21 || *byte > 0x7e || *byte == b'/' || *byte == b'\\' {
			return Err(FsError::BadName);
		}
	}
	Ok(bytes)
}

fn entry_name(entry: &[u8]) -> Result<&str, FsError> {
	let end = entry.iter().position(|byte| *byte == 0).ok_or(FsError::BadName)?;
	if end == 0 || end > MAX_NAME {
		return Err(FsError::BadName);
	}
	let name = core::str::from_utf8(&entry[0..end]).map_err(|_| FsError::BadName)?;
	name_bytes(name)?;
	Ok(name)
}

/// One directory entry of a parsed seed image.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FileEntry<'a> {
	pub name: &'a str,
	pub first_block: usize,
	pub length: usize,
	pub checksum: u32,
}

/// A parsed read-only seed image borrowed from its bytes.
pub struct SeedFs<'a> {
	image: &'a [u8],
	file_count: usize,
	dir_blocks: usize,
	data_start: usize,
}

impl<'a> SeedFs<'a> {
	/// Parse and validate the superblock and every directory entry.
	pub fn parse(image: &'a [u8]) -> Result<Self, FsError> {
		if image.len() < BLOCK_SIZE {
			return Err(FsError::TooSmall);
		}
		if image[0..8] != MAGIC {
			return Err(FsError::BadMagic);
		}
		if read_u32(image, 8) != VERSION {
			return Err(FsError::UnsupportedVersion);
		}
		if read_u32(image, 12) as usize != BLOCK_SIZE {
			return Err(FsError::BadBlockSize);
		}
		let file_count = read_u32(image, 16) as usize;
		let dir_blocks = read_u32(image, 20) as usize;
		let data_start = read_u32(image, 24) as usize;
		if file_count > MAX_FILES {
			return Err(FsError::TooManyFiles);
		}
		if dir_blocks > 0 && file_count > dir_blocks * (BLOCK_SIZE / ENTRY_SIZE) {
			return Err(FsError::BadDirectory);
		}
		let dir_end = 1usize.checked_add(dir_blocks).ok_or(FsError::BadDirectory)?;
		if data_start < dir_end {
			return Err(FsError::BadDirectory);
		}
		if dir_end.saturating_mul(BLOCK_SIZE) > image.len()
			|| data_start.saturating_mul(BLOCK_SIZE) > image.len()
		{
			return Err(FsError::OutOfRange);
		}
		let fs = SeedFs { image, file_count, dir_blocks, data_start };
		for index in 0..file_count {
			let entry = fs.entry(index)?;
			let blocks = blocks_for(entry.length);
			let end = entry.first_block.checked_add(blocks).ok_or(FsError::OutOfRange)?;
			if entry.first_block < data_start || end.saturating_mul(BLOCK_SIZE) > image.len() {
				return Err(FsError::OutOfRange);
			}
		}
		for i in 0..file_count {
			let a = fs.entry(i)?;
			let a_blocks = blocks_for(a.length);
			let a_end = a.first_block.saturating_add(a_blocks);
			for j in 0..i {
				let b = fs.entry(j)?;
				if a.name == b.name {
					return Err(FsError::Duplicate);
				}
				let b_blocks = blocks_for(b.length);
				let b_end = b.first_block.saturating_add(b_blocks);
				if a_blocks > 0 && b_blocks > 0 && a.first_block < b_end && b.first_block < a_end {
					return Err(FsError::BadDirectory);
				}
			}
		}
		Ok(fs)
	}

	/// Number of files in the image.
	pub fn file_count(&self) -> usize {
		self.file_count
	}

	/// Number of directory blocks.
	pub fn dir_blocks(&self) -> usize {
		self.dir_blocks
	}

	/// First block holding file data.
	pub fn data_start(&self) -> usize {
		self.data_start
	}

	/// Read directory entry `index`.
	pub fn entry(&self, index: usize) -> Result<FileEntry<'a>, FsError> {
		if index >= self.file_count {
			return Err(FsError::OutOfRange);
		}
		let per_block = BLOCK_SIZE / ENTRY_SIZE;
		let block = 1 + index / per_block;
		let within = (index % per_block) * ENTRY_SIZE;
		let start = block * BLOCK_SIZE + within;
		let end = start + ENTRY_SIZE;
		if end > self.image.len() {
			return Err(FsError::OutOfRange);
		}
		let raw = &self.image[start..end];
		let name = entry_name(raw)?;
		let first_block = read_u32(raw, 32) as usize;
		let length = read_u32(raw, 36) as usize;
		let checksum = read_u32(raw, 40);
		Ok(FileEntry { name, first_block, length, checksum })
	}

	/// Find a file by name.
	pub fn find(&self, name: &str) -> Result<FileEntry<'a>, FsError> {
		let wanted = name_bytes(name)?;
		for index in 0..self.file_count {
			let entry = self.entry(index)?;
			if entry.name.as_bytes() == wanted {
				return Ok(entry);
			}
		}
		Err(FsError::Missing)
	}

	/// Read a file's bytes after verifying its checksum.
	pub fn read(&self, name: &str) -> Result<&'a [u8], FsError> {
		let entry = self.find(name)?;
		let blocks = blocks_for(entry.length);
		let start = entry.first_block.checked_mul(BLOCK_SIZE).ok_or(FsError::OutOfRange)?;
		let end = start.checked_add(entry.length).ok_or(FsError::OutOfRange)?;
		let block_end = entry.first_block.checked_add(blocks).ok_or(FsError::OutOfRange)?;
		if entry.first_block < self.data_start
			|| block_end > self.image.len() / BLOCK_SIZE
			|| end > self.image.len()
		{
			return Err(FsError::OutOfRange);
		}
		let bytes = &self.image[start..end];
		if checksum(bytes) != entry.checksum {
			return Err(FsError::BadChecksum);
		}
		Ok(bytes)
	}

	/// Copy a file into `output`, returning its length.
	pub fn read_into(&self, name: &str, output: &mut [u8]) -> Result<usize, FsError> {
		let bytes = self.read(name)?;
		if output.len() < bytes.len() {
			return Err(FsError::BufferTooSmall);
		}
		output[..bytes.len()].copy_from_slice(bytes);
		Ok(bytes.len())
	}
}

/// Build a seed image into `image`, returning the bytes used. The buffer must
/// hold the whole image; a too-small buffer is refused with `NoSpace`.
pub fn build_seed_image(image: &mut [u8], files: &[(&str, &[u8])]) -> Result<usize, FsError> {
	if files.len() > MAX_FILES {
		return Err(FsError::TooManyFiles);
	}
	let per_block = BLOCK_SIZE / ENTRY_SIZE;
	let dir_blocks = (files.len() + per_block - 1) / per_block;
	let data_start = 1 + dir_blocks;
	for (index, (name, _)) in files.iter().enumerate() {
		name_bytes(name)?;
		for earlier in 0..index {
			if files[earlier].0 == *name {
				return Err(FsError::Duplicate);
			}
		}
	}
	let mut cursor = data_start;
	for (_, data) in files {
		cursor = cursor.checked_add(blocks_for(data.len())).ok_or(FsError::NoSpace)?;
	}
	let total_bytes = cursor.checked_mul(BLOCK_SIZE).ok_or(FsError::NoSpace)?;
	if image.len() < total_bytes {
		return Err(FsError::NoSpace);
	}
	image[..total_bytes].fill(0);
	image[0..8].copy_from_slice(&MAGIC);
	write_u32(image, 8, VERSION);
	write_u32(image, 12, BLOCK_SIZE as u32);
	write_u32(image, 16, files.len() as u32);
	write_u32(image, 20, dir_blocks as u32);
	write_u32(image, 24, data_start as u32);
	let mut cursor = data_start;
	for (index, (name, data)) in files.iter().enumerate() {
		let name = name_bytes(name)?;
		let entry = BLOCK_SIZE + index * ENTRY_SIZE;
		image[entry..entry + name.len()].copy_from_slice(name);
		write_u32(image, entry + 32, cursor as u32);
		write_u32(image, entry + 36, data.len() as u32);
		write_u32(image, entry + 40, checksum(data));
		let start = cursor * BLOCK_SIZE;
		image[start..start + data.len()].copy_from_slice(data);
		cursor += blocks_for(data.len());
	}
	Ok(total_bytes)
}

#[cfg(test)]
mod tests {
	use super::*;

	fn image_with(files: &[(&str, &[u8])]) -> Vec<u8> {
		let mut image = vec![0u8; 64 * BLOCK_SIZE];
		let used = build_seed_image(&mut image, files).unwrap();
		image.truncate(used);
		image
	}

	#[test]
	fn checksum_matches_fnv1a_known_vectors() {
		assert_eq!(checksum(b""), 0x811c_9dc5);
		assert_eq!(checksum(b"a"), 0xe40c_292c);
	}

	#[test]
	fn round_trip_reads_files() {
		let big = vec![0x5Au8; 600];
		let image = image_with(&[
			("kernel.efi", &big),
			("boot.cfg", b"console=ttyS0\n"),
			("empty", b""),
		]);
		let fs = SeedFs::parse(&image).unwrap();
		assert_eq!(fs.file_count(), 3);
		assert_eq!(fs.dir_blocks(), 1);
		assert_eq!(fs.data_start(), 2);
		assert_eq!(fs.read("boot.cfg").unwrap(), b"console=ttyS0\n");
		assert_eq!(fs.read("kernel.efi").unwrap(), &big[..]);
		assert_eq!(fs.read("empty").unwrap(), b"");
		assert_eq!(fs.find("kernel.efi").unwrap().first_block, 2);
		assert_eq!(fs.find("kernel.efi").unwrap().length, 600);
		let mut out = [0u8; 16];
		assert_eq!(fs.read_into("boot.cfg", &mut out).unwrap(), 14);
		assert_eq!(&out[..14], b"console=ttyS0\n");
		assert_eq!(fs.read_into("kernel.efi", &mut out).err(), Some(FsError::BufferTooSmall));
	}

	#[test]
	fn many_files_span_directory_blocks() {
		let names: Vec<String> = (0..10).map(|i| format!("f{i}")).collect();
		let empty: &[u8] = b"";
		let files: Vec<(&str, &[u8])> = names.iter().map(|n| (n.as_str(), empty)).collect();
		let image = image_with(&files);
		let fs = SeedFs::parse(&image).unwrap();
		assert_eq!(fs.dir_blocks(), 2);
		assert_eq!(fs.data_start(), 3);
		assert_eq!(fs.file_count(), 10);
		assert_eq!(fs.read("f9").unwrap(), b"");
		assert_eq!(fs.entry(10).err(), Some(FsError::OutOfRange));
		assert_eq!(fs.find("nope").err(), Some(FsError::Missing));
	}

	#[test]
	fn refuses_bad_magic_version_and_block_size() {
		let image = image_with(&[("a", b"x")]);
		let mut bad = image.clone();
		bad[0] = b'X';
		assert_eq!(SeedFs::parse(&bad).err(), Some(FsError::BadMagic));
		let mut bad = image.clone();
		write_u32(&mut bad, 8, 2);
		assert_eq!(SeedFs::parse(&bad).err(), Some(FsError::UnsupportedVersion));
		let mut bad = image.clone();
		write_u32(&mut bad, 12, 1024);
		assert_eq!(SeedFs::parse(&bad).err(), Some(FsError::BadBlockSize));
	}

	#[test]
	fn refuses_truncated_and_out_of_range() {
		let image = image_with(&[("a", &[0u8; 700])]);
		assert_eq!(SeedFs::parse(&image[..BLOCK_SIZE - 1]).err(), Some(FsError::TooSmall));
		assert_eq!(SeedFs::parse(&image[..BLOCK_SIZE]).err(), Some(FsError::OutOfRange));
		let mut bad = image.clone();
		write_u32(&mut bad, 24, 1);
		assert_eq!(SeedFs::parse(&bad).err(), Some(FsError::BadDirectory));
	}

	#[test]
	fn refuses_bad_checksum() {
		let image = image_with(&[("a", b"payload")]);
		let mut bad = image;
		bad[BLOCK_SIZE * 2] ^= 0xFF;
		let fs = SeedFs::parse(&bad).unwrap();
		assert_eq!(fs.read("a").err(), Some(FsError::BadChecksum));
	}

	#[test]
	fn refuses_bad_name_duplicate_and_no_space() {
		let mut image = vec![0u8; 8 * BLOCK_SIZE];
		assert_eq!(build_seed_image(&mut image, &[("bad/name", b"x")]).err(), Some(FsError::BadName));
		assert_eq!(build_seed_image(&mut image, &[("", b"x")]).err(), Some(FsError::BadName));
		assert_eq!(
			build_seed_image(&mut image, &[("a", b"x"), ("a", b"y")]).err(),
			Some(FsError::Duplicate)
		);
		let mut tiny = vec![0u8; BLOCK_SIZE * 2];
		assert_eq!(
			build_seed_image(&mut tiny, &[("big", &[0u8; 2000])]).err(),
			Some(FsError::NoSpace)
		);
	}

	#[test]
	fn overlapping_entries_are_refused() {
		let image = image_with(&[("a", &[1u8; 512]), ("b", &[2u8; 512])]);
		let mut bad = image;
		// Point the second entry at the first entry's block.
		let entry1 = BLOCK_SIZE + ENTRY_SIZE;
		let first = read_u32(&bad, BLOCK_SIZE + 32);
		write_u32(&mut bad, entry1 + 32, first);
		assert_eq!(SeedFs::parse(&bad).err(), Some(FsError::BadDirectory));
	}
}
