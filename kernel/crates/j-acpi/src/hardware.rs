//! ACPI hardware model for the real-hardware bring-up (Slice 8): the FADT,
//! the 3.579545 MHz PM timer and the PM1 power events (power button, sleep
//! button, lid open/close, wake status). Host-testable over caller buffers,
//! no allocation, no dependencies; the kernel plugs the real ACPI tables and
//! port I/O into these pure decoders.
//!
//! Board notes (docs/j-kernel.md Slice 8): the box is an i5-6500T (Skylake,
//! HD 530) and the laptop an i5-1235U (Iris Xe); both expose the FADT
//! `Pm1aEvtBlk`/`Pm1aCntBlk`/`PmTmrBlk`/`Gpe0Blk` fields. The S3 SLP_TYP value
//! is not a FADT field: it comes from the DSDT `_S3` object (the runbook's
//! `iasl -d` step) and is passed in as [`SleepTypes`].

use crate::AcpiError;

/// The ACPI PM timer frequency: 3.579545 MHz (3579545 Hz), 24-bit.
pub const PM_TIMER_HZ: u64 = 3_579_545;
/// Mask for the 24-bit PM timer counter.
pub const PM_TIMER_MASK: u32 = 0x00FF_FFFF;
/// FADT length covering the fixed fields the bring-up reads (through Flags).
pub const FADT_MIN_LEN: usize = 110;
/// PM1 status bits.
pub const PM1_TMR_STS: u16 = 0x0001;
pub const PM1_PWRBTN_STS: u16 = 0x0100;
pub const PM1_SLPBTN_STS: u16 = 0x0200;
pub const PM1_RTC_STS: u16 = 0x0400;
pub const PM1_WAK_STS: u16 = 0x8000;
/// PM1 control bits: SLP_TYP is bits 10..12, SLP_EN is bit 13.
pub const PM1_SLP_EN: u16 = 0x2000;
/// FADT Flags bit 4: the PM timer is 32 bits wide (TMR_VAL_EXT).
pub const FADT_FLAG_32BIT_TIMER: u32 = 0x10;

/// A power event decoded from the PM1 status or the EC lid switch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PowerEvent {
	/// The power button was pressed (PWRBTN_STS).
	PowerButton,
	/// The sleep button was pressed (SLPBTN_STS).
	SleepButton,
	/// The lid was closed.
	LidClose,
	/// The lid was opened.
	LidOpen,
	/// A suspend state was left through the lid (WAK_STS with a lid open).
	WakeFromLid,
	/// The real-time clock alarm woke the machine (RTC_STS).
	RtcAlarm,
	/// A status bit with no modelled event was set.
	Unknown,
}

/// The sleep state the power manager can request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SleepState {
	/// Suspend to RAM (S3): the box/laptop suspend target.
	S3,
	/// Hibernate (S4): refused in the bring-up model.
	S4,
	/// Soft off (S5): shutdown only, never a suspend target.
	S5,
}

/// The DSDT `_S3` sleep-type values for the two PM1 control blocks.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SleepTypes {
	pub s3_typa: u16,
	pub s3_typb: u16,
}

impl SleepTypes {
	/// The S3 SLP_TYP the box/laptop ACPI firmware publishes (Intel boards
	/// answer 1 for S3; the runbook has the `iasl -d` check).
	pub const fn intel_s3() -> SleepTypes {
		SleepTypes { s3_typa: 1, s3_typb: 1 }
	}
}

/// The fixed ACPI Description Table fields the bring-up uses (offsets per
/// the ACPI fixed FADT layout after the 36-byte table header).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Fadt {
	/// SCI interrupt vector (offset 46).
	pub sci_int: u16,
	/// SMI command port (offset 48; 0 when not present).
	pub smi_cmd: u32,
	/// Value written to `smi_cmd` to enable ACPI mode (offset 52).
	pub acpi_enable: u8,
	/// Value written to `smi_cmd` to disable ACPI mode (offset 53).
	pub acpi_disable: u8,
	/// PM1a event block I/O port (offset 56).
	pub pm1a_event_block: u32,
	/// PM1b event block I/O port (offset 60; 0 when none).
	pub pm1b_event_block: u32,
	/// PM1a control block I/O port (offset 64).
	pub pm1a_control_block: u32,
	/// PM1b control block I/O port (offset 68; 0 when none).
	pub pm1b_control_block: u32,
	/// PM timer block I/O port (offset 76).
	pub pm_timer_block: u32,
	/// General-purpose event block 0 I/O port (offset 80).
	pub gpe0_block: u32,
	/// General-purpose event block 1 I/O port (offset 84; 0 when none).
	pub gpe1_block: u32,
	/// FADT flags (offset 106; bit 4 = 32-bit PM timer).
	pub flags: u32,
}

fn le16(d: &[u8], at: usize) -> u16 {
	u16::from_le_bytes([d[at], d[at + 1]])
}

fn le32(d: &[u8], at: usize) -> u32 {
	u32::from_le_bytes([d[at], d[at + 1], d[at + 2], d[at + 3]])
}

/// Sum-of-bytes checksum: a table whose bytes (including the checksum byte)
/// sum to 0 is valid.
pub fn table_checksum_ok(table: &[u8]) -> bool {
	let mut sum: u8 = 0;
	for byte in table {
		sum = sum.wrapping_add(*byte);
	}
	sum == 0
}

/// Parse an ACPI FADT ("FACP") table. The signature, length, checksum and the
/// PM1 control block are validated; a malformed table answers an [`AcpiError`]
/// rather than panicking.
pub fn parse_fadt(table: &[u8]) -> Result<Fadt, AcpiError> {
	if table.len() < FADT_MIN_LEN {
		return Err(AcpiError::TooSmall);
	}
	if &table[0..4] != b"FACP" {
		return Err(AcpiError::BadSignature);
	}
	let length = le32(table, 4) as usize;
	if length < FADT_MIN_LEN || length > table.len() {
		return Err(AcpiError::BadLength);
	}
	if !table_checksum_ok(&table[..length]) {
		return Err(AcpiError::BadChecksum);
	}
	let fadt = Fadt {
		sci_int: le16(table, 46),
		smi_cmd: le32(table, 48),
		acpi_enable: table[52],
		acpi_disable: table[53],
		pm1a_event_block: le32(table, 56),
		pm1b_event_block: le32(table, 60),
		pm1a_control_block: le32(table, 64),
		pm1b_control_block: le32(table, 68),
		pm_timer_block: le32(table, 76),
		gpe0_block: le32(table, 80),
		gpe1_block: le32(table, 84),
		flags: le32(table, 106),
	};
	if fadt.pm1a_control_block == 0 {
		return Err(AcpiError::BadLength);
	}
	Ok(fadt)
}

/// Convert PM timer ticks (3.579545 MHz) to microseconds without overflow.
pub fn pm_ticks_to_us(ticks: u64) -> u64 {
	let secs = ticks / PM_TIMER_HZ;
	let rem = ticks % PM_TIMER_HZ;
	secs.saturating_mul(1_000_000).saturating_add((rem * 1_000_000) / PM_TIMER_HZ)
}

/// Convert PM timer ticks to milliseconds.
pub fn pm_ticks_to_ms(ticks: u64) -> u64 {
	pm_ticks_to_us(ticks) / 1000
}

/// A 24-bit PM timer delta tracker that handles the counter wrap.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PmTimer {
	last: u32,
	started: bool,
	ticks: u64,
}

impl PmTimer {
	pub const fn new() -> PmTimer {
		PmTimer { last: 0, started: false, ticks: 0 }
	}

	/// Feed the raw 24-bit counter value and return the elapsed ticks since
	/// the previous sample (the first sample starts the clock and returns 0).
	pub fn sample(&mut self, raw: u32) -> u64 {
		let now = raw & PM_TIMER_MASK;
		if !self.started {
			self.started = true;
			self.last = now;
			return 0;
		}
		let delta = if now >= self.last {
			now - self.last
		}
		else {
			// 24-bit wrap.
			(PM_TIMER_MASK + 1 - self.last) + now
		};
		self.last = now;
		self.ticks = self.ticks.saturating_add(delta as u64);
		delta as u64
	}

	/// Total elapsed ticks since the first sample.
	pub fn ticks(&self) -> u64 {
		self.ticks
	}

	/// Total elapsed microseconds since the first sample.
	pub fn micros(&self) -> u64 {
		pm_ticks_to_us(self.ticks)
	}
}

/// Decode a PM1 status register value into a power event. The status bits are
/// checked in priority order: power button, sleep button, RTC wake, wake
/// status, then the timer bit.
pub fn decode_pm1_status(status: u16) -> PowerEvent {
	if status & PM1_PWRBTN_STS != 0 {
		return PowerEvent::PowerButton;
	}
	if status & PM1_SLPBTN_STS != 0 {
		return PowerEvent::SleepButton;
	}
	if status & PM1_RTC_STS != 0 {
		return PowerEvent::RtcAlarm;
	}
	if status & PM1_WAK_STS != 0 {
		return PowerEvent::WakeFromLid;
	}
	if status & PM1_TMR_STS != 0 {
		return PowerEvent::Unknown;
	}
	PowerEvent::Unknown
}

/// The lid switch edge: only a change answers an event (`LidClose` on 1->0,
/// `LidOpen` on 0->1); an unchanged switch answers `None`.
pub fn lid_event(lid_was_open: bool, lid_is_open: bool) -> Option<PowerEvent> {
	if lid_was_open == lid_is_open {
		return None;
	}
	Some(if lid_is_open { PowerEvent::LidOpen } else { PowerEvent::LidClose })
}

/// Build the PM1 control value for a sleep state: the SLP_TYP field shifted
/// into bits 10..12 with SLP_EN (bit 13) set. Only S3 is a suspend target;
/// S4 (hibernate) and S5 (soft off) are refused as suspend targets.
pub fn sleep_control(types: &SleepTypes, state: SleepState) -> Result<u16, AcpiError> {
	match state {
		SleepState::S3 => {
			if types.s3_typa > 0x07 {
				return Err(AcpiError::BadLength);
			}
			Ok((types.s3_typa << 10) | PM1_SLP_EN)
		}
		SleepState::S4 | SleepState::S5 => Err(AcpiError::UnsupportedSleep),
	}
}

/// The FADT's PM timer width flag: bit 4 of `flags` means a 32-bit timer
/// (ACPI 2.0+); the 24-bit mask always applies to the value model here.
pub fn pm_timer_is_32bit(fadt: &Fadt) -> bool {
	fadt.flags & FADT_FLAG_32BIT_TIMER != 0
}

#[cfg(test)]
mod tests {
	use super::*;

	fn finish(mut t: Vec<u8>) -> Vec<u8> {
		let len = t.len();
		t[len - 1] = 0;
		let sum: u8 = t.iter().fold(0u8, |a, b| a.wrapping_add(*b));
		t[len - 1] = 0u8.wrapping_sub(sum);
		t
	}

	fn fadt_table() -> Vec<u8> {
		let mut t = vec![0u8; FADT_MIN_LEN];
		t[0..4].copy_from_slice(b"FACP");
		t[4..8].copy_from_slice(&(FADT_MIN_LEN as u32).to_le_bytes());
		t[46..48].copy_from_slice(&9u16.to_le_bytes()); // SCI_INT
		t[48..52].copy_from_slice(&0x0000_00B2u32.to_le_bytes()); // SMI_CMD
		t[52] = 0xA1; // ACPI_ENABLE
		t[53] = 0xA0; // ACPI_DISABLE
		t[56..60].copy_from_slice(&0x400u32.to_le_bytes()); // PM1a_EVT_BLK
		t[60..64].copy_from_slice(&0x440u32.to_le_bytes()); // PM1b_EVT_BLK
		t[64..68].copy_from_slice(&0x404u32.to_le_bytes()); // PM1a_CNT_BLK
		t[68..72].copy_from_slice(&0x444u32.to_le_bytes()); // PM1b_CNT_BLK
		t[76..80].copy_from_slice(&0x408u32.to_le_bytes()); // PM_TMR_BLK
		t[80..84].copy_from_slice(&0x420u32.to_le_bytes()); // GPE0_BLK
		t[84..88].copy_from_slice(&0x460u32.to_le_bytes()); // GPE1_BLK
		t[106..110].copy_from_slice(&0u32.to_le_bytes()); // flags
		finish(t)
	}

	#[test]
	fn fadt_parses_the_fields_the_bring_up_needs() {
		let t = fadt_table();
		let f = parse_fadt(&t).unwrap();
		assert_eq!(f.sci_int, 9);
		assert_eq!(f.smi_cmd, 0xB2);
		assert_eq!(f.acpi_enable, 0xA1);
		assert_eq!(f.acpi_disable, 0xA0);
		assert_eq!(f.pm1a_event_block, 0x400);
		assert_eq!(f.pm1b_event_block, 0x440);
		assert_eq!(f.pm1a_control_block, 0x404);
		assert_eq!(f.pm1b_control_block, 0x444);
		assert_eq!(f.pm_timer_block, 0x408);
		assert_eq!(f.gpe0_block, 0x420);
		assert_eq!(f.gpe1_block, 0x460);
		assert!(!pm_timer_is_32bit(&f));
		let mut wide = f;
		wide.flags = FADT_FLAG_32BIT_TIMER;
		assert!(pm_timer_is_32bit(&wide));
	}

	#[test]
	fn malformed_fadt_tables_are_refused() {
		let mut t = fadt_table();
		t[0] = b'X';
		assert_eq!(parse_fadt(&t), Err(AcpiError::BadSignature));
		let mut t = fadt_table();
		let last = t.len() - 1;
		t[last] ^= 0xFF;
		assert_eq!(parse_fadt(&t), Err(AcpiError::BadChecksum));
		let mut t = fadt_table();
		t[4..8].copy_from_slice(&40u32.to_le_bytes());
		assert_eq!(parse_fadt(&t), Err(AcpiError::BadLength));
		assert_eq!(parse_fadt(&t[..10]), Err(AcpiError::TooSmall));
		let mut t = fadt_table();
		t[64..68].copy_from_slice(&0u32.to_le_bytes());
		let t = finish(t);
		assert_eq!(parse_fadt(&t), Err(AcpiError::BadLength));
	}

	#[test]
	fn pm_timer_converts_ticks_and_tracks_the_24bit_wrap() {
		assert_eq!(pm_ticks_to_us(0), 0);
		assert_eq!(pm_ticks_to_us(3_579_545), 1_000_000);
		assert_eq!(pm_ticks_to_ms(3_579_545), 1000);
		assert!(pm_ticks_to_ms(1_789_772) >= 499, "half a second is 499-500 ms");
		let mut t = PmTimer::new();
		assert_eq!(t.sample(0x00FF_FFF0), 0);
		assert_eq!(t.sample(0x0000_0010), 32);
		assert_eq!(t.ticks(), 32);
		assert_eq!(t.sample(0x0000_0010), 0);
		assert!(t.micros() < 10);
	}

	#[test]
	fn pm1_status_and_lid_edges_decode_power_events() {
		assert_eq!(decode_pm1_status(PM1_PWRBTN_STS), PowerEvent::PowerButton);
		assert_eq!(decode_pm1_status(PM1_SLPBTN_STS), PowerEvent::SleepButton);
		assert_eq!(decode_pm1_status(PM1_RTC_STS), PowerEvent::RtcAlarm);
		assert_eq!(decode_pm1_status(PM1_WAK_STS), PowerEvent::WakeFromLid);
		assert_eq!(decode_pm1_status(0), PowerEvent::Unknown);
		assert_eq!(decode_pm1_status(PM1_PWRBTN_STS | PM1_SLPBTN_STS), PowerEvent::PowerButton);
		assert_eq!(lid_event(true, false), Some(PowerEvent::LidClose));
		assert_eq!(lid_event(false, true), Some(PowerEvent::LidOpen));
		assert_eq!(lid_event(true, true), None);
		assert_eq!(lid_event(false, false), None);
	}

	#[test]
	fn sleep_control_encodes_s3_and_refuses_other_states() {
		let types = SleepTypes::intel_s3();
		assert_eq!(sleep_control(&types, SleepState::S3), Ok((1 << 10) | PM1_SLP_EN));
		assert_eq!(sleep_control(&types, SleepState::S4), Err(AcpiError::UnsupportedSleep));
		assert_eq!(sleep_control(&types, SleepState::S5), Err(AcpiError::UnsupportedSleep));
		let bad = SleepTypes { s3_typa: 9, s3_typb: 9 };
		assert_eq!(sleep_control(&bad, SleepState::S3), Err(AcpiError::BadLength));
	}
}
