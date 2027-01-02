//! J ACPI tables (`docs/j-kernel.md` parallel slice 8a).
//!
//! No_std, no-dependency and allocation-free parsers over caller buffers:
//!
//! - [`find_rsdp`] scans a 16-byte aligned region for the ACPI RSDP signature,
//!   validates the 20-byte checksum (revision 0 RSDT address) and, for
//!   revision 2, the 36-byte extended checksum and XSDT address.
//! - [`parse_sdt_table`] walks an RSDT (4-byte entries) or XSDT (8-byte
//!   entries) into a bounded [`SdtList`] of signature, length and physical
//!   address.
//! - [`parse_madt`] parses the MADT (APIC) table into a bounded [`Madt`]:
//!   local APIC entries (ACPI id, APIC id, enabled/online-capable flags),
//!   I/O APIC entries, interrupt source overrides, the local APIC address and
//!   the PCAT compatibility flag.
//!
//! Every length is validated before stepping and every list is bounded, so a
//! malformed table answers an [`AcpiError`] instead of panicking.
#![cfg_attr(not(test), no_std)]

pub mod hardware;

/// RSDP signature.
pub const RSDP_SIG: [u8; 8] = *b"RSDP    ";
/// RSDT signature.
pub const RSDT_SIG: [u8; 4] = *b"RSDT";
/// XSDT signature.
pub const XSDT_SIG: [u8; 4] = *b"XSDT";
/// MADT signature (the ACPI "APIC" table).
pub const MADT_SIG: [u8; 4] = *b"APIC";

/// RSDP revision 0 length in bytes (no extended fields).
pub const RSDP_V1_LEN: usize = 20;
/// RSDP revision 2 length in bytes (with XSDT address and extended checksum).
pub const RSDP_V2_LEN: usize = 36;
/// ACPI SDT header length in bytes.
pub const SDT_HEADER_LEN: usize = 36;
/// MADT header length in bytes (SDT header + local APIC address + flags).
pub const MADT_HEADER_LEN: usize = 44;

/// Maximum tables returned by an RSDT/XSDT walk.
pub const MAX_TABLES: usize = 32;
/// Maximum local APIC entries collected from a MADT.
pub const MAX_LOCAL_APICS: usize = 64;
/// Maximum I/O APIC entries collected from a MADT.
pub const MAX_IO_APICS: usize = 16;
/// Maximum interrupt source overrides collected from a MADT.
pub const MAX_ISOS: usize = 32;

/// Bounded ACPI parser error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AcpiError {
	/// A checksum byte did not make the byte sum zero.
	BadChecksum,
	/// A table signature is not the expected one.
	BadSignature,
	/// The buffer is shorter than the fixed structure it must hold.
	TooSmall,
	/// A declared table or entry length runs past the end of the buffer.
	Truncated,
	/// A declared length is zero or shorter than its own header.
	BadLength,
	/// A bounded list ran out of room.
	TooManyEntries,
	/// No RSDP signature was found in the scanned region.
	NotFound,
	/// The RSDP revision is not 0 or 2.
	UnsupportedRevision,
	/// A sleep state other than S3 was asked for as a suspend target.
	UnsupportedSleep,
}

/// A validated ACPI RSDP.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rsdp {
	/// RSDP revision: 0 (ACPI 1.0) or 2 (ACPI 2.0+ with XSDT).
	pub revision: u8,
	/// 32-bit RSDT physical address (revision 0, and revision 2 fallback).
	pub rsdt_address: u32,
	/// 64-bit XSDT physical address (revision 2 only; zero for revision 0).
	pub xsdt_address: u64,
	/// OEM identifier bytes.
	pub oem_id: [u8; 6],
}

impl Rsdp {
	/// Whether a revision 2 RSDP names an XSDT address.
	pub fn has_xsdt(&self) -> bool {
		self.revision >= 2 && self.xsdt_address != 0
	}

	/// The physical address of the root table and whether it is an XSDT.
	pub fn root_table(&self) -> (u64, bool) {
		if self.has_xsdt() {
			(self.xsdt_address, true)
		}
		else {
			(self.rsdt_address as u64, false)
		}
	}
}

/// One RSDT/XSDT entry.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SdtEntry {
	/// Table signature (4 bytes).
	pub signature: [u8; 4],
	/// Table length in bytes from its SDT header.
	pub length: u32,
	/// Physical address of the table.
	pub address: u64,
	/// Entry came from a 64-bit XSDT entry.
	pub xsdt: bool,
}

impl SdtEntry {
	const EMPTY: SdtEntry = SdtEntry { signature: [0; 4], length: 0, address: 0, xsdt: false };

	/// Whether this entry names the given 4-byte table signature.
	pub fn is(&self, signature: &[u8; 4]) -> bool {
		&self.signature == signature
	}
}

/// Bounded list of RSDT/XSDT entries.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SdtList {
	entries: [SdtEntry; MAX_TABLES],
	count: usize,
}

impl SdtList {
	/// An empty list.
	pub fn new() -> SdtList {
		SdtList { entries: [SdtEntry::EMPTY; MAX_TABLES], count: 0 }
	}

	/// Number of entries collected.
	pub fn len(&self) -> usize {
		self.count
	}

	/// Whether the list is empty.
	pub fn is_empty(&self) -> bool {
		self.count == 0
	}

	/// Every collected entry in table order.
	pub fn iter(&self) -> SdtListIter<'_> {
		SdtListIter { list: self, index: 0 }
	}

	/// First entry with the given signature, if any.
	pub fn find(&self, signature: &[u8; 4]) -> Option<&SdtEntry> {
		let mut i = 0;
		while i < self.count {
			if &self.entries[i].signature == signature {
				return Some(&self.entries[i]);
			}
			i += 1;
		}
		None
	}

	fn push(&mut self, entry: SdtEntry) -> Result<(), AcpiError> {
		if self.count >= MAX_TABLES {
			return Err(AcpiError::TooManyEntries);
		}
		self.entries[self.count] = entry;
		self.count += 1;
		Ok(())
	}
}

/// Iterator over [`SdtList`] entries.
pub struct SdtListIter<'a> {
	list: &'a SdtList,
	index: usize,
}

impl<'a> Iterator for SdtListIter<'a> {
	type Item = &'a SdtEntry;

	fn next(&mut self) -> Option<Self::Item> {
		if self.index >= self.list.count {
			return None;
		}
		let item = &self.list.entries[self.index];
		self.index += 1;
		Some(item)
	}
}

/// One MADT local APIC entry (type 0).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LocalApic {
	/// ACPI processor id.
	pub acpi_id: u8,
	/// Local APIC id.
	pub apic_id: u8,
	/// Raw flags: bit 0 enabled, bit 1 online-capable.
	pub flags: u32,
}

impl LocalApic {
	/// Whether the processor is enabled (flags bit 0).
	pub fn enabled(&self) -> bool {
		self.flags & 0x1 != 0
	}

	/// Whether the processor is online-capable (flags bit 1).
	pub fn online_capable(&self) -> bool {
		self.flags & 0x2 != 0
	}
}

/// One MADT I/O APIC entry (type 1).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct IoApic {
	/// I/O APIC id.
	pub id: u8,
	/// Physical address of the I/O APIC registers.
	pub address: u32,
	/// Global system interrupt base.
	pub gsi_base: u32,
}

/// One MADT interrupt source override entry (type 2).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Iso {
	/// Bus the source interrupt is on.
	pub bus: u8,
	/// Bus-relative interrupt source.
	pub source: u8,
	/// Global system interrupt the source maps to.
	pub gsi: u32,
	/// Raw override flags (polarity/trigger).
	pub flags: u16,
}

/// Bounded parsed MADT.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Madt {
	/// Local APIC base address from the MADT header.
	pub local_apic_address: u32,
	/// PCAT compatibility flag (flags bit 0).
	pub pcat_compatible: bool,
	local_apics: [LocalApic; MAX_LOCAL_APICS],
	local_count: usize,
	io_apics: [IoApic; MAX_IO_APICS],
	io_count: usize,
	isos: [Iso; MAX_ISOS],
	iso_count: usize,
}

impl Madt {
	/// An empty MADT.
	pub fn new() -> Madt {
		let local = LocalApic { acpi_id: 0, apic_id: 0, flags: 0 };
		let io = IoApic { id: 0, address: 0, gsi_base: 0 };
		let iso = Iso { bus: 0, source: 0, gsi: 0, flags: 0 };
		Madt {
			local_apic_address: 0,
			pcat_compatible: false,
			local_apics: [local; MAX_LOCAL_APICS],
			local_count: 0,
			io_apics: [io; MAX_IO_APICS],
			io_count: 0,
			isos: [iso; MAX_ISOS],
			iso_count: 0,
		}
	}

	/// Local APIC entries in table order.
	pub fn local_apics(&self) -> &[LocalApic] {
		&self.local_apics[..self.local_count]
	}

	/// I/O APIC entries in table order.
	pub fn io_apics(&self) -> &[IoApic] {
		&self.io_apics[..self.io_count]
	}

	/// Interrupt source override entries in table order.
	pub fn isos(&self) -> &[Iso] {
		&self.isos[..self.iso_count]
	}

	/// Number of local APIC entries.
	pub fn local_count(&self) -> usize {
		self.local_count
	}

	/// Number of I/O APIC entries.
	pub fn io_count(&self) -> usize {
		self.io_count
	}

	/// Number of interrupt source override entries.
	pub fn iso_count(&self) -> usize {
		self.iso_count
	}
}

fn le32(bytes: &[u8], at: usize) -> u32 {
	u32::from_le_bytes([ bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3] ])
}

fn le64(bytes: &[u8], at: usize) -> u64 {
	u64::from_le_bytes([
		bytes[at],
		bytes[at + 1],
		bytes[at + 2],
		bytes[at + 3],
		bytes[at + 4],
		bytes[at + 5],
		bytes[at + 6],
		bytes[at + 7],
	])
}

fn le16(bytes: &[u8], at: usize) -> u16 {
	u16::from_le_bytes([ bytes[at], bytes[at + 1] ])
}

/// Whether the byte checksum of `bytes` is zero.
pub fn checksum_ok(bytes: &[u8]) -> bool {
	let mut sum: u8 = 0;
	let mut i = 0;
	while i < bytes.len() {
		sum = sum.wrapping_add(bytes[i]);
		i += 1;
	}
	sum == 0
}

fn copy4(bytes: &[u8], at: usize) -> [u8; 4] {
	[ bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3] ]
}

/// Find and validate the ACPI RSDP in a 16-byte aligned region.
///
/// Scans offsets 0, 16, 32, ... for the `RSDP` signature; the 20-byte sum must
/// be zero and a revision 2 RSDP must also pass the 36-byte extended checksum.
pub fn find_rsdp(region: &[u8]) -> Result<Rsdp, AcpiError> {
	if region.len() < RSDP_V1_LEN {
		return Err(AcpiError::TooSmall);
	}
	let mut offset = 0usize;
	while offset + RSDP_V1_LEN <= region.len() {
		let candidate = &region[offset..];
		if candidate[..8] == RSDP_SIG {
			if !checksum_ok(&candidate[..RSDP_V1_LEN]) {
				return Err(AcpiError::BadChecksum);
			}
			let revision = candidate[15];
			if revision == 0 {
				let mut oem_id = [0u8; 6];
				oem_id.copy_from_slice(&candidate[9..15]);
				return Ok(Rsdp {
					revision: 0,
					rsdt_address: le32(candidate, 16),
					xsdt_address: 0,
					oem_id,
				});
			}
			if revision == 2 {
				if candidate.len() < RSDP_V2_LEN {
					return Err(AcpiError::TooSmall);
				}
				if !checksum_ok(&candidate[..RSDP_V2_LEN]) {
					return Err(AcpiError::BadChecksum);
				}
				let mut oem_id = [0u8; 6];
				oem_id.copy_from_slice(&candidate[9..15]);
				return Ok(Rsdp {
					revision: 2,
					rsdt_address: le32(candidate, 16),
					xsdt_address: le64(candidate, 24),
					oem_id,
				});
			}
			return Err(AcpiError::UnsupportedRevision);
		}
		offset += 16;
	}
	Err(AcpiError::NotFound)
}

/// Parse an RSDT or XSDT table into a bounded list of entries.
///
/// The whole table checksum is verified over the header's declared length and
/// every entry address is read from the 4-byte (RSDT) or 8-byte (XSDT) slot.
pub fn parse_sdt_table(bytes: &[u8]) -> Result<SdtList, AcpiError> {
	if bytes.len() < SDT_HEADER_LEN {
		return Err(AcpiError::TooSmall);
	}
	let signature = copy4(bytes, 0);
	let length = le32(bytes, 4) as usize;
	let is_xsdt = if signature == XSDT_SIG {
		true
	}
	else if signature == RSDT_SIG {
		false
	}
	else {
		return Err(AcpiError::BadSignature);
	};
	if length < SDT_HEADER_LEN {
		return Err(AcpiError::BadLength);
	}
	if length > bytes.len() {
		return Err(AcpiError::Truncated);
	}
	if !checksum_ok(&bytes[..length]) {
		return Err(AcpiError::BadChecksum);
	}
	let entry_size = if is_xsdt { 8 } else { 4 };
	let body = length - SDT_HEADER_LEN;
	let count = body / entry_size;
	if count * entry_size != body {
		return Err(AcpiError::BadLength);
	}
	if count > MAX_TABLES {
		return Err(AcpiError::TooManyEntries);
	}
	let mut list = SdtList::new();
	let mut i = 0;
	while i < count {
		let at = SDT_HEADER_LEN + i * entry_size;
		let address = if is_xsdt { le64(bytes, at) } else { le32(bytes, at) as u64 };
		// The pointed-to table is not in this buffer; keep the entry with an
		// empty signature and zero length when it cannot be read here.
		list.push(SdtEntry { signature: [0; 4], length: 0, address, xsdt: is_xsdt })?;
		i += 1;
	}
	Ok(list)
}

/// Resolve an SDT entry's header from a buffer holding the pointed-to table.
///
/// Fills the entry's signature and length (and validates its own checksum and
/// declared bracket against the buffer), so a walk can name the entries it
/// found without the parser ever following a physical address itself.
pub fn read_sdt_header(entry: &mut SdtEntry, table: &[u8]) -> Result<(), AcpiError> {
	if table.len() < SDT_HEADER_LEN {
		return Err(AcpiError::TooSmall);
	}
	let length = le32(table, 4) as usize;
	if length < SDT_HEADER_LEN {
		return Err(AcpiError::BadLength);
	}
	if length > table.len() {
		return Err(AcpiError::Truncated);
	}
	if !checksum_ok(&table[..length]) {
		return Err(AcpiError::BadChecksum);
	}
	entry.signature = copy4(table, 0);
	entry.length = length as u32;
	Ok(())
}

/// Parse the MADT (ACPI "APIC" table) into a bounded [`Madt`].
pub fn parse_madt(bytes: &[u8]) -> Result<Madt, AcpiError> {
	if bytes.len() < MADT_HEADER_LEN {
		return Err(AcpiError::TooSmall);
	}
	if &copy4(bytes, 0) != &MADT_SIG {
		return Err(AcpiError::BadSignature);
	}
	let length = le32(bytes, 4) as usize;
	if length < MADT_HEADER_LEN {
		return Err(AcpiError::BadLength);
	}
	if length > bytes.len() {
		return Err(AcpiError::Truncated);
	}
	if !checksum_ok(&bytes[..length]) {
		return Err(AcpiError::BadChecksum);
	}
	let mut madt = Madt::new();
	madt.local_apic_address = le32(bytes, 36);
	madt.pcat_compatible = le32(bytes, 40) & 0x1 != 0;
	let mut at = MADT_HEADER_LEN;
	while at < length {
		if at + 2 > length {
			return Err(AcpiError::Truncated);
		}
		let entry_type = bytes[at];
		let entry_len = bytes[at + 1] as usize;
		if entry_len < 2 {
			return Err(AcpiError::BadLength);
		}
		if at + entry_len > length {
			return Err(AcpiError::Truncated);
		}
		let entry = &bytes[at..at + entry_len];
		match entry_type {
			0 => {
				if entry_len < 8 {
					return Err(AcpiError::BadLength);
				}
				if madt.local_count >= MAX_LOCAL_APICS {
					return Err(AcpiError::TooManyEntries);
				}
				madt.local_apics[madt.local_count] = LocalApic {
					acpi_id: entry[2],
					apic_id: entry[3],
					flags: le32(entry, 4),
				};
				madt.local_count += 1;
			},
			1 => {
				if entry_len < 12 {
					return Err(AcpiError::BadLength);
				}
				if madt.io_count >= MAX_IO_APICS {
					return Err(AcpiError::TooManyEntries);
				}
				madt.io_apics[madt.io_count] = IoApic {
					id: entry[2],
					address: le32(entry, 4),
					gsi_base: le32(entry, 8),
				};
				madt.io_count += 1;
			},
			2 => {
				if entry_len < 10 {
					return Err(AcpiError::BadLength);
				}
				if madt.iso_count >= MAX_ISOS {
					return Err(AcpiError::TooManyEntries);
				}
				madt.isos[madt.iso_count] = Iso {
					bus: entry[2],
					source: entry[3],
					gsi: le32(entry, 4),
					flags: le16(entry, 8),
				};
				madt.iso_count += 1;
			},
			_ => {},
		}
		at += entry_len;
	}
	Ok(madt)
}

#[cfg(test)]
mod tests {
	use super::*;

	const MADT_HDR: usize = MADT_HEADER_LEN;

	fn finish_checksum(table: &mut [u8], length: usize) {
		let mut sum: u8 = 0;
		let mut i = 0;
		while i < length {
			if i != 9 {
				sum = sum.wrapping_add(table[i]);
			}
			i += 1;
		}
		table[9] = 0u8.wrapping_sub(sum);
	}

	fn make_rsdp_v0(rsdt_addr: u32) -> [u8; RSDP_V1_LEN] {
		let mut b = [0u8; RSDP_V1_LEN];
		b[..8].copy_from_slice(&RSDP_SIG);
		b[8] = 0; // checksum filled below
		b[9..15].copy_from_slice(b"JAWNOS");
		b[15] = 0; // revision 0
		b[16..20].copy_from_slice(&rsdt_addr.to_le_bytes());
		let mut sum: u8 = 0;
		for i in 0..RSDP_V1_LEN {
			if i != 8 {
				sum = sum.wrapping_add(b[i]);
			}
		}
		b[8] = 0u8.wrapping_sub(sum);
		b
	}

	fn make_rsdp_v2(rsdt_addr: u32, xsdt_addr: u64) -> [u8; RSDP_V2_LEN] {
		let mut b = [0u8; RSDP_V2_LEN];
		b[..8].copy_from_slice(&RSDP_SIG);
		b[9..15].copy_from_slice(b"JAWNOS");
		b[15] = 2;
		b[16..20].copy_from_slice(&rsdt_addr.to_le_bytes());
		b[20..24].copy_from_slice(&36u32.to_le_bytes());
		b[24..32].copy_from_slice(&xsdt_addr.to_le_bytes());
		let mut sum: u8 = 0;
		for i in 0..RSDP_V1_LEN {
			if i != 8 {
				sum = sum.wrapping_add(b[i]);
			}
		}
		b[8] = 0u8.wrapping_sub(sum);
		// Extended checksum over the 36 bytes (byte 32 zero during the sum).
		let mut sum2: u8 = 0;
		for i in 0..RSDP_V2_LEN {
			if i != 32 {
				sum2 = sum2.wrapping_add(b[i]);
			}
		}
		b[32] = 0u8.wrapping_sub(sum2);
		b
	}

	fn make_sdt(signature: &[u8; 4], entries: &[u64], xsdt: bool) -> Vec<u8> {
		let entry_size = if xsdt { 8 } else { 4 };
		let length = SDT_HEADER_LEN + entries.len() * entry_size;
		let mut b = vec![0u8; length];
		b[..4].copy_from_slice(signature);
		b[4..8].copy_from_slice(&(length as u32).to_le_bytes());
		b[8] = 1; // revision
		b[10..16].copy_from_slice(b"JAWNOS");
		let mut i = 0;
		while i < entries.len() {
			let at = SDT_HEADER_LEN + i * entry_size;
			if xsdt {
				b[at..at + 8].copy_from_slice(&entries[i].to_le_bytes());
			}
			else {
				b[at..at + 4].copy_from_slice(&(entries[i] as u32).to_le_bytes());
			}
			i += 1;
		}
		finish_checksum(&mut b, length);
		b
	}

	fn make_madt(local: &[(u8, u8, u32)], ios: &[(u8, u32, u32)], isos: &[(u8, u8, u32, u16)], pcat: bool) -> Vec<u8> {
		let mut body: Vec<u8> = Vec::new();
		for &(acpi_id, apic_id, flags) in local {
			body.push(0); // type 0 local APIC
			body.push(8); // length 8
			body.push(acpi_id);
			body.push(apic_id);
			body.extend_from_slice(&flags.to_le_bytes());
		}
		for &(id, address, gsi) in ios {
			body.push(1); // type 1 IO APIC
			body.push(12);
			body.push(id);
			body.push(0);
			body.extend_from_slice(&address.to_le_bytes());
			body.extend_from_slice(&gsi.to_le_bytes());
		}
		for &(bus, source, gsi, flags) in isos {
			body.push(2); // type 2 ISO
			body.push(10);
			body.push(bus);
			body.push(source);
			body.extend_from_slice(&gsi.to_le_bytes());
			body.extend_from_slice(&flags.to_le_bytes());
		}
		let length = MADT_HDR + body.len();
		let mut b = vec![0u8; length];
		b[..4].copy_from_slice(&MADT_SIG);
		b[4..8].copy_from_slice(&(length as u32).to_le_bytes());
		b[8] = 3;
		b[10..16].copy_from_slice(b"JAWNOS");
		b[36..40].copy_from_slice(&0xfee0_0000u32.to_le_bytes());
		b[40..44].copy_from_slice(&(if pcat { 1u32 } else { 0u32 }).to_le_bytes());
		b[MADT_HDR..].copy_from_slice(&body);
		finish_checksum(&mut b, length);
		b
	}

	#[test]
	fn find_rsdp_v0_and_v2_by_signature_and_checksum() {
		let v0 = make_rsdp_v0(0x7fe0_0000);
		let mut region = vec![0u8; 64];
		region[16..16 + RSDP_V1_LEN].copy_from_slice(&v0);
		let rsdp = find_rsdp(&region).expect("v0 RSDP found");
		assert_eq!(rsdp.revision, 0);
		assert_eq!(rsdp.rsdt_address, 0x7fe0_0000);
		assert!(!rsdp.has_xsdt());
		assert_eq!(rsdp.root_table(), (0x7fe0_0000u64, false));

		let v2 = make_rsdp_v2(0x7fe0_0000, 0x1234_5678_9abc_def0);
		let mut region2 = vec![0u8; 96];
		region2[32..32 + RSDP_V2_LEN].copy_from_slice(&v2);
		let rsdp2 = find_rsdp(&region2).expect("v2 RSDP found");
		assert_eq!(rsdp2.revision, 2);
		assert!(rsdp2.has_xsdt());
		assert_eq!(rsdp2.xsdt_address, 0x1234_5678_9abc_def0);
		assert_eq!(rsdp2.root_table(), (0x1234_5678_9abc_def0u64, true));
	}

	#[test]
	fn bad_rsdp_checksum_signature_and_size_are_refused() {
		let mut region = vec![0u8; 64];
		let v0 = make_rsdp_v0(0x7fe0_0000);
		region[16..16 + RSDP_V1_LEN].copy_from_slice(&v0);
		region[16 + 8] ^= 0xff; // break the 20-byte sum
		assert_eq!(find_rsdp(&region), Err(AcpiError::BadChecksum));

		let mut region2 = vec![0u8; 64];
		region2[0..8].copy_from_slice(b"RSDX    ");
		assert_eq!(find_rsdp(&region2), Err(AcpiError::NotFound));
		assert_eq!(find_rsdp(&[0u8; 8]), Err(AcpiError::TooSmall));

		let mut region3 = vec![0u8; 64];
		let mut v2 = make_rsdp_v2(0x7fe0_0000, 0x1234_0000);
		v2[32] ^= 0xff; // break only the extended checksum
		region3[0..RSDP_V2_LEN].copy_from_slice(&v2);
		assert_eq!(find_rsdp(&region3), Err(AcpiError::BadChecksum));
	}

	#[test]
	fn rsdt_and_xsdt_walk_into_bounded_entries() {
		let rsdt = make_sdt(&RSDT_SIG, &[0x1000, 0x2000], false);
		let list = parse_sdt_table(&rsdt).expect("RSDT walks");
		assert_eq!(list.len(), 2);
		let addresses: Vec<u64> = list.iter().map(|e| e.address).collect();
		assert_eq!(addresses, vec![0x1000, 0x2000]);
		assert!(!list.iter().next().unwrap().xsdt);

		let xsdt = make_sdt(&XSDT_SIG, &[0x1_0000_0000, 0x2_0000_0000], true);
		let list2 = parse_sdt_table(&xsdt).expect("XSDT walks");
		assert_eq!(list2.len(), 2);
		let addresses2: Vec<u64> = list2.iter().map(|e| e.address).collect();
		assert_eq!(addresses2, vec![0x1_0000_0000, 0x2_0000_0000]);
		assert!(list2.iter().next().unwrap().xsdt);
	}

	#[test]
	fn sdt_walk_refuses_malformed_tables() {
		let mut rsdt = make_sdt(&RSDT_SIG, &[0x1000], false);
		rsdt[9] ^= 0x01; // checksum
		assert_eq!(parse_sdt_table(&rsdt), Err(AcpiError::BadChecksum));

		let mut bad_sig = make_sdt(&RSDT_SIG, &[0x1000], false);
		bad_sig[0..4].copy_from_slice(b"XXXX");
		assert_eq!(parse_sdt_table(&bad_sig), Err(AcpiError::BadSignature));

		let good = make_sdt(&RSDT_SIG, &[0x1000, 0x2000], false);
		assert_eq!(parse_sdt_table(&good[..20]), Err(AcpiError::TooSmall));
		// Declared length past the buffer.
		let mut long = good.clone();
		long[4..8].copy_from_slice(&999u32.to_le_bytes());
		let n = long.len();
		finish_checksum(&mut long, n);
		assert_eq!(parse_sdt_table(&long), Err(AcpiError::Truncated));
		// Declared length under the SDT header.
		let mut zero = good.clone();
		zero[4..8].copy_from_slice(&8u32.to_le_bytes());
		let n = zero.len();
		finish_checksum(&mut zero, n);
		assert_eq!(parse_sdt_table(&zero), Err(AcpiError::BadLength));

		let many: Vec<u64> = (0..(MAX_TABLES as u64 + 1)).collect();
		let too_many = make_sdt(&RSDT_SIG, &many, false);
		assert_eq!(parse_sdt_table(&too_many), Err(AcpiError::TooManyEntries));

		let fas = make_sdt(b"FACP", &[0x1000], false);
		assert_eq!(parse_sdt_table(&fas), Err(AcpiError::BadSignature));
	}

	#[test]
	fn sdt_entry_header_reads_signature_length_and_checksum() {
		let mut entry = SdtEntry { signature: [0; 4], length: 0, address: 0x1234, xsdt: false };
		let madt = make_madt(&[(0, 0, 1)], &[], &[], true);
		read_sdt_header(&mut entry, &madt).expect("entry header reads");
		assert_eq!(&entry.signature, &MADT_SIG);
		assert_eq!(entry.length as usize, madt.len());
		assert!(entry.is(&MADT_SIG));
		let mut bad = madt.clone();
		bad[9] ^= 0x01;
		assert_eq!(read_sdt_header(&mut entry, &bad), Err(AcpiError::BadChecksum));
		assert_eq!(read_sdt_header(&mut entry, &bad[..20]), Err(AcpiError::TooSmall));
	}

	#[test]
	fn madt_bsp_and_one_ap_returns_both_apic_ids_and_flags() {
		let madt_bytes = make_madt(&[(0, 0, 0x1), (1, 1, 0x3)], &[(2, 0xfec0_0000, 0)], &[(0, 0, 2, 0x5)], true);
		let madt = parse_madt(&madt_bytes).expect("MADT parses");
		assert_eq!(madt.local_apic_address, 0xfee0_0000);
		assert!(madt.pcat_compatible);
		assert_eq!(madt.local_count(), 2);
		let local: Vec<LocalApic> = madt.local_apics().to_vec();
		assert_eq!(local[0].acpi_id, 0);
		assert_eq!(local[0].apic_id, 0);
		assert!(local[0].enabled());
		assert!(!local[0].online_capable());
		assert_eq!(local[1].acpi_id, 1);
		assert_eq!(local[1].apic_id, 1);
		assert!(local[1].enabled());
		assert!(local[1].online_capable());
		assert_eq!(madt.io_count(), 1);
		assert_eq!(madt.io_apics()[0].id, 2);
		assert_eq!(madt.io_apics()[0].address, 0xfec0_0000);
		assert_eq!(madt.io_apics()[0].gsi_base, 0);
		assert_eq!(madt.iso_count(), 1);
		assert_eq!(madt.isos()[0].bus, 0);
		assert_eq!(madt.isos()[0].source, 0);
		assert_eq!(madt.isos()[0].gsi, 2);
		assert_eq!(madt.isos()[0].flags, 0x5);
	}

	#[test]
	fn madt_unknown_entry_types_are_skipped_by_length() {
		let mut madt_bytes = make_madt(&[(0, 0, 1)], &[], &[], false);
		// Append an unknown entry (type 0x0a, length 8) before recomputing the checksum.
		let length = madt_bytes.len();
		madt_bytes.extend_from_slice(&[0x0a, 8, 0, 0, 0, 0, 0, 0]);
		let new_len = madt_bytes.len();
		madt_bytes[4..8].copy_from_slice(&(new_len as u32).to_le_bytes());
		finish_checksum(&mut madt_bytes, new_len);
		assert_eq!(length + 8, new_len);
		let madt = parse_madt(&madt_bytes).expect("unknown entry skipped");
		assert_eq!(madt.local_count(), 1);
		assert!(!madt.pcat_compatible);
	}

	#[test]
	fn malformed_madt_tables_are_refused_without_panic() {
		let good = make_madt(&[(0, 0, 1)], &[], &[], false);

		let mut bad_sum = good.clone();
		bad_sum[9] ^= 0x01;
		assert_eq!(parse_madt(&bad_sum), Err(AcpiError::BadChecksum));

		let mut bad_sig = good.clone();
		bad_sig[0..4].copy_from_slice(b"FACP");
		assert_eq!(parse_madt(&bad_sig), Err(AcpiError::BadSignature));

		assert_eq!(parse_madt(&good[..20]), Err(AcpiError::TooSmall));

		// Declared length past the buffer.
		let mut long = good.clone();
		long[4..8].copy_from_slice(&999u32.to_le_bytes());
		let n = long.len();
		finish_checksum(&mut long, n);
		assert_eq!(parse_madt(&long), Err(AcpiError::Truncated));

		// Declared length under the MADT header.
		let mut short = good.clone();
		short[4..8].copy_from_slice(&8u32.to_le_bytes());
		let n = short.len();
		finish_checksum(&mut short, n);
		assert_eq!(parse_madt(&short), Err(AcpiError::BadLength));

		// Zero-length entry.
		let mut zero_entry = good.clone();
		let at = MADT_HDR;
		zero_entry[at + 1] = 0;
		let n = zero_entry.len();
		finish_checksum(&mut zero_entry, n);
		assert_eq!(parse_madt(&zero_entry), Err(AcpiError::BadLength));

		// Entry length runs past the table.
		let mut overlong = good.clone();
		overlong[at + 1] = 200;
		let n = overlong.len();
		finish_checksum(&mut overlong, n);
		assert_eq!(parse_madt(&overlong), Err(AcpiError::Truncated));

		// An entry shorter than its own type requires.
		let mut short_local = good.clone();
		short_local[at + 1] = 4;
		let n = short_local.len();
		finish_checksum(&mut short_local, n);
		assert_eq!(parse_madt(&short_local), Err(AcpiError::BadLength));
	}

	#[test]
	fn madt_local_apic_list_is_bounded() {
		let locals: Vec<(u8, u8, u32)> = (0..(MAX_LOCAL_APICS as u8 + 1)).map(|i| (i, i, 1u32)).collect();
		let bytes = make_madt(&locals, &[], &[], false);
		assert_eq!(parse_madt(&bytes), Err(AcpiError::TooManyEntries));
	}
}
