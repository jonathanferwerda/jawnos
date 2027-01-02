//! EDID base-block model for the display bring-up (Slice 8 on-hardware
//! groundwork, job 00001375): parse a 128-byte EDID 1.x block, build a test
//! block with one preferred detailed timing, and report the timing as a
//! [`Mode`]. No allocation; malformed blocks are typed refusals.
use crate::{Mode, MAX_HEIGHT, MAX_WIDTH};

/// Size of an EDID base block.
pub const EDID_LEN: usize = 128;
/// Size of one 18-byte detailed timing descriptor.
pub const DETAILED_TIMING_LEN: usize = 18;
/// Offset of the first detailed timing descriptor.
pub const FIRST_DTD_OFFSET: usize = 54;
/// Detailed timings a base block may carry.
pub const MAX_DETAILED_TIMINGS: usize = 4;
/// The fixed EDID header.
pub const EDID_HEADER: [u8; 8] = [0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00];

/// A bounded EDID refusal.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EdidError {
	/// The block is shorter than 128 bytes.
	TooSmall,
	/// The 8-byte header is wrong.
	BadHeader,
	/// The 128-byte checksum is not zero.
	BadChecksum,
	/// No detailed timing was found.
	NoTiming,
}

/// A parsed EDID base block.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Edid {
	/// Three-letter manufacturer id.
	pub manufacturer: [u8; 3],
	/// Product code.
	pub product: u16,
	/// The preferred detailed timing (DTD slot 1), when valid.
	pub preferred: Option<Mode>,
	/// Every detailed timing decoded, in order.
	pub modes: [Option<Mode>; MAX_DETAILED_TIMINGS],
	/// How many detailed timings were decoded.
	pub mode_count: usize,
}

/// Sum-of-bytes checksum: a block whose bytes sum to 0 is valid.
pub fn checksum_ok(block: &[u8]) -> bool {
	if block.len() < EDID_LEN {
		return false;
	}
	let mut sum: u8 = 0;
	for byte in &block[..EDID_LEN] {
		sum = sum.wrapping_add(*byte);
	}
	sum == 0
}

fn decode_timing(dtd: &[u8]) -> Option<Mode> {
	if dtd.len() < DETAILED_TIMING_LEN {
		return None;
	}
	let clock_10khz = u16::from_le_bytes([dtd[0], dtd[1]]) as u32;
	// A zero pixel clock marks a display descriptor, not a timing.
	if clock_10khz == 0 {
		return None;
	}
	let hactive = dtd[2] as u32 | ((((dtd[4] >> 4) & 0x0f) as u32) << 8);
	let hblank = dtd[3] as u32 | (((dtd[4] & 0x0f) as u32) << 8);
	let vactive = dtd[5] as u32 | ((((dtd[7] >> 4) & 0x0f) as u32) << 8);
	let vblank = dtd[6] as u32 | (((dtd[7] & 0x0f) as u32) << 8);
	if hactive < 320 || hactive > MAX_WIDTH || vactive < 200 || vactive > MAX_HEIGHT {
		return None;
	}
	let total = (hactive + hblank).checked_mul(vactive + vblank)?;
	if total == 0 {
		return None;
	}
	// Pixel clock is in 10 kHz units: Hz = clock * 10_000 / pixels per frame.
	let refresh_hz = (clock_10khz as u64 * 10_000 / total as u64) as u32;
	Some(Mode {
		width: hactive,
		height: vactive,
		refresh_mhz: refresh_hz.saturating_mul(1000),
		preferred: false,
	})
}

/// Parse a 128-byte EDID base block into its timings.
pub fn parse_edid(block: &[u8]) -> Result<Edid, EdidError> {
	if block.len() < EDID_LEN {
		return Err(EdidError::TooSmall);
	}
	if block[0..8] != EDID_HEADER {
		return Err(EdidError::BadHeader);
	}
	if !checksum_ok(block) {
		return Err(EdidError::BadChecksum);
	}
	let mfg: u16 = u16::from_be_bytes([block[8], block[9]]);
	let letter = |code: u16| -> u8 {
		let n = (code & 0x1f) as u8;
		b'A' + n.saturating_sub(1)
	};
	let manufacturer = [letter(mfg >> 10), letter(mfg >> 5), letter(mfg)];
	let product = u16::from_le_bytes([block[10], block[11]]);
	let mut modes = [None; MAX_DETAILED_TIMINGS];
	let mut mode_count = 0usize;
	let mut preferred = None;
	for slot in 0..MAX_DETAILED_TIMINGS {
		let at = FIRST_DTD_OFFSET + slot * DETAILED_TIMING_LEN;
		if let Some(mut mode) = decode_timing(&block[at..at + DETAILED_TIMING_LEN]) {
			if slot == 0 {
				mode.preferred = true;
				preferred = Some(mode);
			}
			modes[mode_count] = Some(mode);
			mode_count += 1;
		}
	}
	Ok(Edid {
		manufacturer,
		product,
		preferred,
		modes,
		mode_count,
	})
}

/// Build a 128-byte EDID base block carrying one preferred detailed timing
/// (`width` x `height` at about `refresh_hz`) with a valid checksum, for host
/// tests and the QEMU bring-up proof.
pub fn build_test_edid(width: u32, height: u32, refresh_hz: u32) -> [u8; EDID_LEN] {
	let mut block = [0u8; EDID_LEN];
	block[0..8].copy_from_slice(&EDID_HEADER);
	// Manufacturer "JNW": J=10, N=14, W=23 in 5-bit big-endian letters.
	let mfg: u16 = (10u16 << 10) | (14u16 << 5) | 23u16;
	block[8..10].copy_from_slice(&mfg.to_be_bytes());
	block[10..12].copy_from_slice(&1u16.to_le_bytes());
	block[16] = 1; // EDID 1.4
	block[17] = 4;
	block[18] = 0x80; // digital input
	block[20] = width.min(255) as u8;
	block[21] = height.min(255) as u8;
	let hblank = 160u32;
	let vblank = 35u32;
	let total = (width + hblank).saturating_mul(height + vblank);
	let clock_10khz = ((refresh_hz as u64 * total as u64 + 9_999) / 10_000).max(1) as u16;
	let dtd = FIRST_DTD_OFFSET;
	block[dtd..dtd + 2].copy_from_slice(&clock_10khz.to_le_bytes());
	block[dtd + 2] = (width & 0xff) as u8;
	block[dtd + 3] = (hblank & 0xff) as u8;
	block[dtd + 4] = ((((width >> 8) & 0x0f) as u8) << 4) | ((hblank >> 8) & 0x0f) as u8;
	block[dtd + 5] = (height & 0xff) as u8;
	block[dtd + 6] = (vblank & 0xff) as u8;
	block[dtd + 7] = ((((height >> 8) & 0x0f) as u8) << 4) | ((vblank >> 8) & 0x0f) as u8;
	block[dtd + 8] = 0x1e; // 30 cm screen size
	block[dtd + 9] = 0x1e;
	let sum: u8 = block.iter().fold(0u8, |acc, b| acc.wrapping_add(*b));
	block[EDID_LEN - 1] = block[EDID_LEN - 1].wrapping_sub(sum);
	block
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn edid_round_trips_a_preferred_timing() {
		let block = build_test_edid(1920, 1080, 60);
		assert!(checksum_ok(&block));
		let edid = parse_edid(&block).unwrap();
		assert_eq!(edid.manufacturer, *b"JNW");
		assert_eq!(edid.product, 1);
		assert_eq!(edid.mode_count, 1);
		let mode = edid.preferred.expect("preferred timing");
		assert_eq!(mode.width, 1920);
		assert_eq!(mode.height, 1080);
		assert!(mode.preferred);
		assert!(
			mode.refresh_mhz >= 59_000 && mode.refresh_mhz <= 61_000,
			"refresh {}",
			mode.refresh_mhz
		);
		assert_eq!(edid.modes[0], Some(mode));
		// 1024x768 also survives the round trip (low bits in the nibble fields).
		let small = parse_edid(&build_test_edid(1024, 768, 60)).unwrap();
		let m = small.preferred.unwrap();
		assert_eq!((m.width, m.height), (1024, 768));
	}

	#[test]
	fn edid_refuses_malformed_blocks() {
		assert_eq!(parse_edid(&[0u8; 32]), Err(EdidError::TooSmall));
		let mut bad_header = build_test_edid(1920, 1080, 60);
		bad_header[1] = 0x00;
		assert_eq!(parse_edid(&bad_header), Err(EdidError::BadHeader));
		let mut bad_sum = build_test_edid(1920, 1080, 60);
		bad_sum[20] ^= 0x07;
		assert_eq!(parse_edid(&bad_sum), Err(EdidError::BadChecksum));
		// A block with no detailed timing (zero clock) has no preferred mode.
		let mut none = build_test_edid(1920, 1080, 60);
		none[54] = 0;
		none[55] = 0;
		let sum: u8 = none[..127].iter().fold(0u8, |a, b| a.wrapping_add(*b));
		none[127] = 0u8.wrapping_sub(sum);
		let edid = parse_edid(&none).unwrap();
		assert_eq!(edid.preferred, None);
		assert_eq!(edid.mode_count, 0);
	}
}
