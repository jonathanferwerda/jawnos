//! J house DNS wire codec (`docs/house-dns.md`, job 00001324).
//!
//! No_std, no-dependency and allocation-free over caller buffers: the 12-byte
//! message header, the question section, QNAME parsing and writing with
//! compression pointers, and the A/AAAA/PTR/SRV/TXT/OPT records the house
//! resolver answers with. The dedicated house zone is [`HOUSE_ZONE`].
//!
//! Safety and bounds, each covered by a host test:
//! - a compression pointer is **backward only** (its target is strictly before
//!   the pointer) and bounded by [`MAX_POINTER_JUMPS`], so neither a self
//!   pointer nor a chain can loop or reach into unparsed bytes;
//! - a label is at most [`MAX_LABEL_LEN`] bytes and a wire name at most
//!   [`MAX_NAME_LEN`] bytes;
//! - every offset, length, type and count is checked before slicing: a malformed
//!   message answers a bounded [`DnsError`], never a panic or an over-read.
//!
//! Names are the ASCII bytes DNS carries. Converting a person's label to its
//! punycode/IDN form belongs to the house helper (`perl/subroutines.pl`), not
//! this crate: a label here is already wire form.
#![cfg_attr(not(any(test, feature = "std")), no_std)]

/// The dedicated house zone decided in `docs/house-dns.md` section 8.
pub const HOUSE_ZONE: &str = "house.internal";

/// DNS message header length in bytes.
pub const HEADER_LEN: usize = 12;
/// Largest label in bytes.
pub const MAX_LABEL_LEN: usize = 63;
/// Largest wire name in bytes (including label length bytes and the root).
pub const MAX_NAME_LEN: usize = 255;
/// Largest number of compression jumps one name may take.
pub const MAX_POINTER_JUMPS: usize = 8;
/// Classic UDP DNS message size.
pub const MAX_UDP_MESSAGE: usize = 512;
/// EDNS0 UDP payload size the house resolver advertises.
pub const MAX_EDNS_UDP_SIZE: u16 = 1232;

/// Record type A (IPv4 address).
pub const TYPE_A: u16 = 1;
/// Record type PTR (reverse name).
pub const TYPE_PTR: u16 = 12;
/// Record type TXT (text strings).
pub const TYPE_TXT: u16 = 16;
/// Record type AAAA (IPv6 address).
pub const TYPE_AAAA: u16 = 28;
/// Record type SRV (service location).
pub const TYPE_SRV: u16 = 33;
/// Record type OPT (EDNS0 pseudo-record).
pub const TYPE_OPT: u16 = 41;

/// Class IN.
pub const CLASS_IN: u16 = 1;

/// RCODE NOERROR.
pub const RCODE_NOERROR: u8 = 0;
/// RCODE FORMERR.
pub const RCODE_FORMERR: u8 = 1;
/// RCODE NXDOMAIN.
pub const RCODE_NXDOMAIN: u8 = 3;
/// RCODE NOTIMP.
pub const RCODE_NOTIMP: u8 = 4;
/// RCODE REFUSED.
pub const RCODE_REFUSED: u8 = 5;

/// Header flag: the message is a response.
pub const FLAG_QR: u16 = 0x8000;
/// Header flag: authoritative answer.
pub const FLAG_AA: u16 = 0x0400;
/// Header flag: message was truncated.
pub const FLAG_TC: u16 = 0x0200;
/// Header flag: recursion desired.
pub const FLAG_RD: u16 = 0x0100;
/// Header flag: recursion available.
pub const FLAG_RA: u16 = 0x0080;
/// EDNS0 DNSSEC OK bit, in the OPT TTL's low word.
pub const FLAG_DO: u16 = 0x8000;
/// The only EDNS version this codec knows.
pub const EDNS_VERSION: u8 = 0;

/// Bounded error for every parse, build and validation refusal.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DnsError {
	/// A buffer is shorter than the header.
	TooSmall,
	/// A buffer ended in the middle of a name, header or record.
	Truncated,
	/// A compression pointer reached the current position or forward.
	BadPointer,
	/// A pointer chain exceeded [`MAX_POINTER_JUMPS`].
	PointerLoop,
	/// A label is empty on write, or carries a dot or a control byte.
	BadLabel,
	/// A wire name is longer than [`MAX_NAME_LEN`].
	NameTooLong,
	/// A length field disagrees with the record (short, odd or empty).
	BadLength,
	/// A starting offset is past the end of the buffer.
	BadOffset,
	/// A length exceeds the wire limit.
	Oversize,
	/// The caller's output buffer is too small.
	BufferTooSmall,
	/// A record type is not the one the call expects.
	BadType,
	/// A class is not one this codec accepts.
	BadClass,
	/// An EDNS0 version other than [`EDNS_VERSION`].
	BadEdnsVersion,
}

fn r16(buf: &[u8], at: usize) -> u16 {
	((buf[at] as u16) << 8) | buf[at + 1] as u16
}

fn r32(buf: &[u8], at: usize) -> u32 {
	((buf[at] as u32) << 24) | ((buf[at + 1] as u32) << 16) | ((buf[at + 2] as u32) << 8) | buf[at + 3] as u32
}

fn w16(out: &mut [u8], at: usize, value: u16) {
	out[at] = (value >> 8) as u8;
	out[at + 1] = value as u8;
}

fn w32(out: &mut [u8], at: usize, value: u32) {
	out[at] = (value >> 24) as u8;
	out[at + 1] = (value >> 16) as u8;
	out[at + 2] = (value >> 8) as u8;
	out[at + 3] = value as u8;
}

// ---------------------------------------------------------------------------
// Header
// ---------------------------------------------------------------------------

/// The fixed 12-byte DNS message header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Header {
	/// Message id, echoed in the reply.
	pub id: u16,
	/// Flag word (QR/opcode/AA/TC/RD/RA/Z/rcode).
	pub flags: u16,
	/// Question count.
	pub qdcount: u16,
	/// Answer record count.
	pub ancount: u16,
	/// Authority record count.
	pub nscount: u16,
	/// Additional record count.
	pub arcount: u16,
}

impl Header {
	/// A recursion-desired query header for `id` with one question.
	pub fn query(id: u16) -> Header {
		Header { id, flags: FLAG_RD, qdcount: 1, ancount: 0, nscount: 0, arcount: 0 }
	}

	/// The reply header for this query: same id, QR/AA/RA set, RD copied, the
	/// given rcode, the query's question count and no records yet.
	pub fn reply_to(&self, rcode: u8) -> Header {
		let mut reply = Header {
			id: self.id,
			flags: FLAG_QR | FLAG_AA | FLAG_RA | (self.flags & FLAG_RD),
			qdcount: self.qdcount,
			ancount: 0,
			nscount: 0,
			arcount: 0,
		};
		reply.set_rcode(rcode);
		reply
	}

	/// Whether the QR bit says this is a response.
	pub fn is_response(&self) -> bool {
		self.flags & FLAG_QR != 0
	}

	/// The 4-bit opcode.
	pub fn opcode(&self) -> u8 {
		((self.flags >> 11) & 0x0F) as u8
	}

	/// The 4-bit rcode.
	pub fn rcode(&self) -> u8 {
		(self.flags & 0x0F) as u8
	}

	/// Set the 4-bit rcode.
	pub fn set_rcode(&mut self, rcode: u8) {
		self.flags = (self.flags & 0xFFF0) | (rcode as u16 & 0x0F);
	}

	/// Whether the TC bit is set.
	pub fn truncated(&self) -> bool {
		self.flags & FLAG_TC != 0
	}

	/// Set or clear the TC bit.
	pub fn set_truncated(&mut self, on: bool) {
		if on {
			self.flags |= FLAG_TC;
		} else {
			self.flags &= !FLAG_TC;
		}
	}

	/// Encode the header into `out` ([`HEADER_LEN`] bytes).
	pub fn encode(&self, out: &mut [u8]) -> Result<usize, DnsError> {
		if out.len() < HEADER_LEN {
			return Err(DnsError::BufferTooSmall);
		}
		w16(out, 0, self.id);
		w16(out, 2, self.flags);
		w16(out, 4, self.qdcount);
		w16(out, 6, self.ancount);
		w16(out, 8, self.nscount);
		w16(out, 10, self.arcount);
		Ok(HEADER_LEN)
	}

	/// Decode a header from `buf`.
	pub fn decode(buf: &[u8]) -> Result<Header, DnsError> {
		if buf.len() < HEADER_LEN {
			return Err(DnsError::TooSmall);
		}
		Ok(Header {
			id: r16(buf, 0),
			flags: r16(buf, 2),
			qdcount: r16(buf, 4),
			ancount: r16(buf, 6),
			nscount: r16(buf, 8),
			arcount: r16(buf, 10),
		})
	}
}

// ---------------------------------------------------------------------------
// Names
// ---------------------------------------------------------------------------

/// Parse a name starting at `at`, following backward compression pointers, and
/// write the decoded dotted name (no trailing dot; empty for the root) into
/// `out`.
///
/// Answers `(next_offset, name_len)`: `next_offset` is the offset just past the
/// name in the original stream (past the first pointer when compressed), and
/// `name_len` is the decoded length in `out`.
pub fn parse_name(buf: &[u8], at: usize, out: &mut [u8]) -> Result<(usize, usize), DnsError> {
	if at >= buf.len() {
		return Err(DnsError::BadOffset);
	}
	let mut pos = at;
	let mut jumps = 0usize;
	let mut next_after: Option<usize> = None;
	let mut out_len = 0usize;
	let mut wire_len = 0usize;
	let mut labels = 0usize;
	loop {
		if pos >= buf.len() {
			return Err(DnsError::Truncated);
		}
		let len = buf[pos];
		if len & 0xC0 == 0xC0 {
			if pos + 1 >= buf.len() {
				return Err(DnsError::Truncated);
			}
			let ptr = (((len & 0x3F) as usize) << 8) | buf[pos + 1] as usize;
			if ptr >= pos {
				return Err(DnsError::BadPointer);
			}
			if next_after.is_none() {
				next_after = Some(pos + 2);
			}
			jumps += 1;
			if jumps > MAX_POINTER_JUMPS {
				return Err(DnsError::PointerLoop);
			}
			pos = ptr;
			continue;
		}
		if len & 0xC0 != 0 {
			return Err(DnsError::BadPointer);
		}
		if len == 0 {
			let end = next_after.unwrap_or(pos + 1);
			if wire_len + 1 > MAX_NAME_LEN {
				return Err(DnsError::NameTooLong);
			}
			return Ok((end, out_len));
		}
		let label_len = len as usize;
		if label_len > MAX_LABEL_LEN {
			return Err(DnsError::BadLabel);
		}
		if pos + 1 + label_len > buf.len() {
			return Err(DnsError::Truncated);
		}
		let label = &buf[pos + 1..pos + 1 + label_len];
		if label.iter().any(|b| *b == 0 || *b == b'.' || *b < 0x21 || *b > 0x7E) {
			return Err(DnsError::BadLabel);
		}
		wire_len += 1 + label_len;
		if wire_len + 1 > MAX_NAME_LEN {
			return Err(DnsError::NameTooLong);
		}
		if labels > 0 {
			if out_len + 1 > out.len() {
				return Err(DnsError::BufferTooSmall);
			}
			out[out_len] = b'.';
			out_len += 1;
		}
		if out_len + label_len > out.len() {
			return Err(DnsError::BufferTooSmall);
		}
		out[out_len..out_len + label_len].copy_from_slice(label);
		out_len += label_len;
		labels += 1;
		pos += 1 + label_len;
	}
}

/// Write the dotted name `name` as wire labels into `out`, uncompressed, with
/// the terminating root byte. Answers the wire length.
pub fn write_name(name: &str, out: &mut [u8]) -> Result<usize, DnsError> {
	let trimmed = name.strip_suffix('.').unwrap_or(name);
	let mut n = 0usize;
	let mut wire_len = 0usize;
	if trimmed.is_empty() {
		if out.is_empty() {
			return Err(DnsError::BufferTooSmall);
		}
		out[0] = 0;
		return Ok(1);
	}
	for label in trimmed.split('.') {
		let bytes = label.as_bytes();
		if bytes.is_empty() || bytes.len() > MAX_LABEL_LEN {
			return Err(DnsError::BadLabel);
		}
		if bytes.iter().any(|b| *b == 0 || *b < 0x21 || *b > 0x7E) {
			return Err(DnsError::BadLabel);
		}
		wire_len += 1 + bytes.len();
		if wire_len + 1 > MAX_NAME_LEN {
			return Err(DnsError::NameTooLong);
		}
		if n + 1 + bytes.len() > out.len() {
			return Err(DnsError::BufferTooSmall);
		}
		out[n] = bytes.len() as u8;
		n += 1;
		out[n..n + bytes.len()].copy_from_slice(bytes);
		n += bytes.len();
	}
	if n + 1 > out.len() {
		return Err(DnsError::BufferTooSmall);
	}
	out[n] = 0;
	Ok(n + 1)
}

/// Whether two dotted names are equal ignoring ASCII case and a trailing dot.
pub fn name_eq_ignore_case(a: &str, b: &str) -> bool {
	let a = a.strip_suffix('.').unwrap_or(a);
	let b = b.strip_suffix('.').unwrap_or(b);
	if a.len() != b.len() {
		return false;
	}
	let ab = a.as_bytes();
	let bb = b.as_bytes();
	let mut i = 0;
	while i < ab.len() {
		let x = if ab[i].is_ascii_uppercase() { ab[i] + 32 } else { ab[i] };
		let y = if bb[i].is_ascii_uppercase() { bb[i] + 32 } else { bb[i] };
		if x != y {
			return false;
		}
		i += 1;
	}
	true
}

/// Whether an EDNS0 version is the one this codec knows.
pub fn opt_version_ok(version: u8) -> bool {
	version == EDNS_VERSION
}

// ---------------------------------------------------------------------------
// Questions
// ---------------------------------------------------------------------------

/// Write a question (QNAME, QTYPE, QCLASS) into `out`. Answers the bytes used.
pub fn write_question(name: &str, qtype: u16, qclass: u16, out: &mut [u8]) -> Result<usize, DnsError> {
	let n = write_name(name, out)?;
	if out.len() < n + 4 {
		return Err(DnsError::BufferTooSmall);
	}
	w16(out, n, qtype);
	w16(out, n + 2, qclass);
	Ok(n + 4)
}

/// Parse a question at `at`, writing the name into `name_out`. Answers
/// `(next_offset, qtype, qclass, name_len)`.
pub fn parse_question(buf: &[u8], at: usize, name_out: &mut [u8]) -> Result<(usize, u16, u16, usize), DnsError> {
	let (after, name_len) = parse_name(buf, at, name_out)?;
	if after + 4 > buf.len() {
		return Err(DnsError::Truncated);
	}
	let qtype = r16(buf, after);
	let qclass = r16(buf, after + 2);
	Ok((after + 4, qtype, qclass, name_len))
}

// ---------------------------------------------------------------------------
// Records
// ---------------------------------------------------------------------------

/// The record data to write (owned data, with borrowed names).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecordData<'a> {
	/// An IPv4 address.
	A([u8; 4]),
	/// An IPv6 address.
	Aaaa([u8; 16]),
	/// A PTR target name.
	Ptr(&'a str),
	/// An SRV record.
	Srv {
		/// Priority.
		priority: u16,
		/// Weight.
		weight: u16,
		/// Port.
		port: u16,
		/// Target host name.
		target: &'a str,
	},
	/// TXT character-strings (split into 255-byte chunks on write).
	Txt(&'a [u8]),
	/// An EDNS0 OPT pseudo-record (rclass is the UDP payload size, the TTL
	/// carries the extended rcode, version and the DO bit).
	Opt {
		/// Advertised UDP payload size (at least 512).
		udp_payload_size: u16,
		/// EDNS version (must be [`EDNS_VERSION`]).
		version: u8,
		/// The DNSSEC OK bit.
		do_bit: bool,
		/// Extended rcode.
		extended_rcode: u8,
	},
}

/// A parsed record's data. PTR and SRV target names are copied into the
/// caller's target buffer (`target_len` says how long).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecordView<'a> {
	/// An IPv4 address.
	A([u8; 4]),
	/// An IPv6 address.
	Aaaa([u8; 16]),
	/// A PTR record; the target is in the caller's target buffer.
	Ptr,
	/// An SRV record; the target is in the caller's target buffer.
	Srv {
		/// Priority.
		priority: u16,
		/// Weight.
		weight: u16,
		/// Port.
		port: u16,
	},
	/// TXT character-strings as raw rdata.
	Txt(&'a [u8]),
	/// An EDNS0 OPT pseudo-record.
	Opt {
		/// Advertised UDP payload size.
		udp_payload_size: u16,
		/// Extended rcode.
		extended_rcode: u8,
		/// EDNS version.
		version: u8,
		/// EDNS flags (the DO bit is the high bit).
		flags: u16,
	},
	/// Any other type, kept as its rdata length.
	Unknown {
		/// Rdata length.
		rdata_len: usize,
	},
}

/// A parsed record: its owner name length (in the owner buffer), type, class,
/// TTL and data.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ParsedRecord<'a> {
	/// Length of the owner name copied into the owner buffer.
	pub owner_len: usize,
	/// Record type.
	pub rtype: u16,
	/// Record class.
	pub rclass: u16,
	/// Record TTL.
	pub ttl: u32,
	/// The record data.
	pub data: RecordView<'a>,
	/// Length of the target name copied into the target buffer (PTR/SRV).
	pub target_len: usize,
}

/// Parse a record at `at`, writing the owner name into `owner_out` and a PTR or
/// SRV target into `target_out`. Answers `(next_offset, record)`.
pub fn parse_record<'a>(
	buf: &'a [u8],
	at: usize,
	owner_out: &mut [u8],
	target_out: &mut [u8],
) -> Result<(usize, ParsedRecord<'a>), DnsError> {
	let (after_owner, owner_len) = parse_name(buf, at, owner_out)?;
	if after_owner + 10 > buf.len() {
		return Err(DnsError::Truncated);
	}
	let rtype = r16(buf, after_owner);
	let rclass = r16(buf, after_owner + 2);
	let ttl = r32(buf, after_owner + 4);
	let rdlen = r16(buf, after_owner + 8) as usize;
	let rdata_at = after_owner + 10;
	if rdata_at + rdlen > buf.len() {
		return Err(DnsError::Truncated);
	}
	let next = rdata_at + rdlen;
	let mut target_len = 0usize;
	let data = match rtype {
		TYPE_A => {
			if rdlen != 4 {
				return Err(DnsError::BadLength);
			}
			let mut a = [0u8; 4];
			a.copy_from_slice(&buf[rdata_at..rdata_at + 4]);
			RecordView::A(a)
		}
		TYPE_AAAA => {
			if rdlen != 16 {
				return Err(DnsError::BadLength);
			}
			let mut a = [0u8; 16];
			a.copy_from_slice(&buf[rdata_at..rdata_at + 16]);
			RecordView::Aaaa(a)
		}
		TYPE_PTR => {
			let (end, n) = parse_name(buf, rdata_at, target_out)?;
			if end > next {
				return Err(DnsError::BadLength);
			}
			target_len = n;
			RecordView::Ptr
		}
		TYPE_SRV => {
			if rdlen < 7 {
				return Err(DnsError::BadLength);
			}
			let priority = r16(buf, rdata_at);
			let weight = r16(buf, rdata_at + 2);
			let port = r16(buf, rdata_at + 4);
			let (end, n) = parse_name(buf, rdata_at + 6, target_out)?;
			if end > next {
				return Err(DnsError::BadLength);
			}
			target_len = n;
			RecordView::Srv { priority, weight, port }
		}
		TYPE_TXT => {
			if rdlen == 0 {
				return Err(DnsError::BadLength);
			}
			let mut p = rdata_at;
			while p < next {
				let l = buf[p] as usize;
				p += 1 + l;
				if p > next {
					return Err(DnsError::BadLength);
				}
			}
			RecordView::Txt(&buf[rdata_at..next])
		}
		TYPE_OPT => {
			let version = ((ttl >> 16) & 0xFF) as u8;
			if !opt_version_ok(version) {
				return Err(DnsError::BadEdnsVersion);
			}
			RecordView::Opt {
				udp_payload_size: rclass,
				extended_rcode: ((ttl >> 24) & 0xFF) as u8,
				version,
				flags: (ttl & 0xFFFF) as u16,
			}
		}
		_ => RecordView::Unknown { rdata_len: rdlen },
	};
	Ok((next, ParsedRecord { owner_len, rtype, rclass, ttl, data, target_len }))
}

/// Write a record into `out`: owner name, type, class, TTL, rdlen and rdata.
/// For [`RecordData::Opt`] the class and TTL come from the data (the call's
/// `rclass`/`ttl` are ignored) and the owner must be the root (`""`).
pub fn write_record(owner: &str, rtype: u16, rclass: u16, ttl: u32, data: &RecordData<'_>, out: &mut [u8]) -> Result<usize, DnsError> {
	let at = write_name(owner, out)?;
	if out.len() < at + 10 {
		return Err(DnsError::BufferTooSmall);
	}
	let rdata_at = at + 10;
	let mut rdlen = 0usize;
	let mut eff_type = rtype;
	let mut eff_class = rclass;
	let mut eff_ttl = ttl;
	match data {
		RecordData::A(a) => {
			if out.len() < rdata_at + 4 {
				return Err(DnsError::BufferTooSmall);
			}
			out[rdata_at..rdata_at + 4].copy_from_slice(a);
			rdlen = 4;
		}
		RecordData::Aaaa(a) => {
			if out.len() < rdata_at + 16 {
				return Err(DnsError::BufferTooSmall);
			}
			out[rdata_at..rdata_at + 16].copy_from_slice(a);
			rdlen = 16;
		}
		RecordData::Ptr(name) => {
			rdlen = write_name(name, &mut out[rdata_at..])?;
		}
		RecordData::Srv { priority, weight, port, target } => {
			if out.len() < rdata_at + 6 {
				return Err(DnsError::BufferTooSmall);
			}
			w16(out, rdata_at, *priority);
			w16(out, rdata_at + 2, *weight);
			w16(out, rdata_at + 4, *port);
			let n = write_name(target, &mut out[rdata_at + 6..])?;
			rdlen = 6 + n;
		}
		RecordData::Txt(bytes) => {
			if bytes.is_empty() {
				return Err(DnsError::BadLength);
			}
			let mut p = rdata_at;
			let mut i = 0usize;
			while i < bytes.len() {
				let left = bytes.len() - i;
				let chunk = if left < 255 { left } else { 255 };
				if out.len() < p + 1 + chunk {
					return Err(DnsError::BufferTooSmall);
				}
				out[p] = chunk as u8;
				out[p + 1..p + 1 + chunk].copy_from_slice(&bytes[i..i + chunk]);
				p += 1 + chunk;
				i += chunk;
				rdlen += 1 + chunk;
			}
		}
		RecordData::Opt { udp_payload_size, version, do_bit, extended_rcode } => {
			if eff_type != TYPE_OPT {
				return Err(DnsError::BadType);
			}
			if !owner.is_empty() {
				return Err(DnsError::BadLabel);
			}
			if *udp_payload_size < MAX_UDP_MESSAGE as u16 {
				return Err(DnsError::BadLength);
			}
			if !opt_version_ok(*version) {
				return Err(DnsError::BadEdnsVersion);
			}
			eff_class = *udp_payload_size;
			eff_ttl = ((*extended_rcode as u32) << 24)
				| ((*version as u32) << 16)
				| (if *do_bit { FLAG_DO as u32 } else { 0 });
			rdlen = 0;
		}
	}
	if rdlen > 65535 {
		return Err(DnsError::Oversize);
	}
	w16(out, at, eff_type);
	w16(out, at + 2, eff_class);
	w32(out, at + 4, eff_ttl);
	w16(out, at + 8, rdlen as u16);
	Ok(rdata_at + rdlen)
}

/// Build a query message for `name`/`qtype` class IN into `out`.
pub fn build_query(id: u16, name: &str, qtype: u16, out: &mut [u8]) -> Result<usize, DnsError> {
	let header = Header::query(id);
	if out.len() < HEADER_LEN {
		return Err(DnsError::BufferTooSmall);
	}
	header.encode(out)?;
	let q = write_question(name, qtype, CLASS_IN, &mut out[HEADER_LEN..])?;
	Ok(HEADER_LEN + q)
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
	use super::*;

	fn name_of(buf: &[u8], len: usize) -> &str {
		core::str::from_utf8(&buf[..len]).expect("utf8")
	}

	#[test]
	fn header_round_trip_and_flags() {
		let header = Header::query(0x1234);
		let mut out = [0u8; HEADER_LEN];
		assert_eq!(header.encode(&mut out).expect("encode"), HEADER_LEN);
		let parsed = Header::decode(&out).expect("decode");
		assert_eq!(parsed, header);
		assert_eq!(parsed.id, 0x1234);
		assert!(!parsed.is_response());
		assert_eq!(parsed.opcode(), 0);
		assert_eq!(parsed.rcode(), 0);
		assert_eq!(parsed.qdcount, 1);
	}

	#[test]
	fn header_truncated_and_rcode() {
		assert_eq!(Header::decode(&[0u8; 11]).unwrap_err(), DnsError::TooSmall);
		let query = Header::query(7);
		let mut reply = query.reply_to(RCODE_NXDOMAIN);
		assert!(reply.is_response());
		assert_eq!(reply.rcode(), RCODE_NXDOMAIN);
		assert_eq!(reply.id, query.id);
		assert!(reply.flags & FLAG_RD != 0);
		reply.set_rcode(RCODE_REFUSED);
		assert_eq!(reply.rcode(), RCODE_REFUSED);
		assert!(!reply.truncated());
		reply.set_truncated(true);
		assert!(reply.truncated());
		reply.set_truncated(false);
		assert!(!reply.truncated());
	}

	#[test]
	fn name_round_trip_and_small_buffer() {
		let mut wire = [0u8; 64];
		let n = write_name("host.house.internal", &mut wire).expect("write");
		assert_eq!(n, 21);
		let mut out = [0u8; 64];
		let (next, len) = parse_name(&wire[..n], 0, &mut out).expect("parse");
		assert_eq!(next, n);
		assert_eq!(name_of(&out, len), "host.house.internal");
		let mut tiny = [0u8; 4];
		assert_eq!(parse_name(&wire[..n], 0, &mut tiny).unwrap_err(), DnsError::BufferTooSmall);
		// The root name is empty and one byte.
		let root = write_name("", &mut wire).expect("root");
		assert_eq!(root, 1);
		let (next, len) = parse_name(&wire[..root], 0, &mut out).expect("parse root");
		assert_eq!(next, 1);
		assert_eq!(len, 0);
	}

	#[test]
	fn name_compressed_in_message() {
		let mut msg = [0u8; 64];
		let header = Header::query(1);
		header.encode(&mut msg).expect("header");
		write_question("host.house.internal", TYPE_A, CLASS_IN, &mut msg[HEADER_LEN..]).expect("question");
		// The question ends at 37; a pointer there aims back at the name at 12.
		msg[37] = 0xC0;
		msg[38] = 0x0C;
		let mut out = [0u8; 64];
		let (next, len) = parse_name(&msg[..39], 37, &mut out).expect("parse");
		assert_eq!(next, 39);
		assert_eq!(name_of(&out, len), "host.house.internal");
	}

	#[test]
	fn name_refuses_forward_pointer() {
		let mut buf = [0u8; 16];
		buf[0] = 0xC0;
		buf[1] = 0x0C;
		buf[12] = 0;
		let mut out = [0u8; 64];
		assert_eq!(parse_name(&buf, 0, &mut out).unwrap_err(), DnsError::BadPointer);
	}

	#[test]
	fn name_refuses_self_pointer() {
		let buf = [0xC0u8, 0x00];
		let mut out = [0u8; 64];
		assert_eq!(parse_name(&buf, 0, &mut out).unwrap_err(), DnsError::BadPointer);
	}

	#[test]
	fn name_refuses_long_pointer_chain() {
		let mut buf = [0u8; 64];
		buf[0] = 1;
		buf[1] = b'a';
		buf[2] = 0;
		let mut prev = 0usize;
		let mut pos = 3usize;
		let mut i = 0;
		while i < 10 {
			buf[pos] = 0xC0 | ((prev >> 8) as u8);
			buf[pos + 1] = (prev & 0xFF) as u8;
			prev = pos;
			pos += 2;
			i += 1;
		}
		let mut out = [0u8; 64];
		assert_eq!(parse_name(&buf[..pos], prev, &mut out).unwrap_err(), DnsError::PointerLoop);
	}

	#[test]
	fn name_refuses_bad_label_and_escape() {
		// A dot inside a label would be ambiguous in dotted output.
		let buf = [3u8, b'a', b'.', b'b', 0];
		let mut out = [0u8; 64];
		assert_eq!(parse_name(&buf, 0, &mut out).unwrap_err(), DnsError::BadLabel);
		// A reserved top-bit pattern is not a label and not a pointer.
		let reserved = [0x40u8, 0x00];
		assert_eq!(parse_name(&reserved, 0, &mut out).unwrap_err(), DnsError::BadPointer);
		// A control byte in a label is refused.
		let ctrl = [1u8, 0x01, 0];
		assert_eq!(parse_name(&ctrl, 0, &mut out).unwrap_err(), DnsError::BadLabel);
	}

	#[test]
	fn name_refuses_overlong_label() {
		// A length byte of 64 sets the 0x40 reserved bit: on the wire a label is
		// at most 63 bytes, so that byte is a bad pointer form, not a label.
		let mut buf = [0u8; 80];
		buf[0] = 64;
		for i in 0..64 {
			buf[1 + i] = b'a';
		}
		buf[65] = 0;
		let mut out = [0u8; 64];
		assert_eq!(parse_name(&buf[..66], 0, &mut out).unwrap_err(), DnsError::BadPointer);
		// write_name refuses the same overlong label outright.
		let mut wire = [0u8; 80];
		assert_eq!(write_name(&"a".repeat(64), &mut wire).unwrap_err(), DnsError::BadLabel);
	}

	#[test]
	fn name_refuses_name_too_long() {
		// Four 63-byte labels: 4 * 64 + 1 = 257 wire bytes, past MAX_NAME_LEN.
		let mut buf = [0u8; 300];
		let mut pos = 0usize;
		let mut l = 0;
		while l < 4 {
			buf[pos] = 63;
			let mut i = 0;
			while i < 63 {
				buf[pos + 1 + i] = b'a';
				i += 1;
			}
			pos += 64;
			l += 1;
		}
		buf[pos] = 0;
		pos += 1;
		let mut out = [0u8; 300];
		assert_eq!(parse_name(&buf[..pos], 0, &mut out).unwrap_err(), DnsError::NameTooLong);
	}

	#[test]
	fn write_name_refuses_bad_and_overlong() {
		let mut out = [0u8; 300];
		assert_eq!(write_name("bad..name", &mut out).unwrap_err(), DnsError::BadLabel);
		assert_eq!(write_name("sp ace", &mut out).unwrap_err(), DnsError::BadLabel);
		let long_label = "a".repeat(64);
		assert_eq!(write_name(&long_label, &mut out).unwrap_err(), DnsError::BadLabel);
		let four = "a".repeat(63) + "." + &"b".repeat(63) + "." + &"c".repeat(63) + "." + &"d".repeat(63);
		assert_eq!(write_name(&four, &mut out).unwrap_err(), DnsError::NameTooLong);
		let mut tiny = [0u8; 2];
		assert_eq!(write_name("host.house", &mut tiny).unwrap_err(), DnsError::BufferTooSmall);
	}

	#[test]
	fn name_eq_ignore_case_cases() {
		assert!(name_eq_ignore_case("Host.House.Internal", "host.house.internal"));
		assert!(name_eq_ignore_case("host.house.internal.", "HOST.house.internal"));
		assert!(!name_eq_ignore_case("host.house.internal", "host.house.internal2"));
		assert!(!name_eq_ignore_case("host.house.internal", "other.house.internal"));
		assert!(name_eq_ignore_case("", ""));
	}

	#[test]
	fn question_round_trip() {
		let mut out = [0u8; 64];
		let n = write_question("hub.house.internal", TYPE_A, CLASS_IN, &mut out).expect("write");
		let mut name = [0u8; 64];
		let (next, qtype, qclass, len) = parse_question(&out[..n], 0, &mut name).expect("parse");
		assert_eq!(next, n);
		assert_eq!(qtype, TYPE_A);
		assert_eq!(qclass, CLASS_IN);
		assert_eq!(name_of(&name, len), "hub.house.internal");
		assert_eq!(parse_question(&out[..n - 1], 0, &mut name).unwrap_err(), DnsError::Truncated);
	}

	#[test]
	fn record_a_round_trip() {
		let mut out = [0u8; 128];
		let n = write_record("hub.house.internal", TYPE_A, CLASS_IN, 60, &RecordData::A([10, 0, 0, 5]), &mut out)
			.expect("write");
		let mut owner = [0u8; 128];
		let mut target = [0u8; 128];
		let (next, record) = parse_record(&out[..n], 0, &mut owner, &mut target).expect("parse");
		assert_eq!(next, n);
		assert_eq!(record.rtype, TYPE_A);
		assert_eq!(record.rclass, CLASS_IN);
		assert_eq!(record.ttl, 60);
		assert_eq!(record.data, RecordView::A([10, 0, 0, 5]));
		assert_eq!(name_of(&owner, record.owner_len), "hub.house.internal");
	}

	#[test]
	fn record_aaaa_round_trip() {
		let mut out = [0u8; 128];
		let addr = [0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9];
		let n = write_record("v6.house.internal", TYPE_AAAA, CLASS_IN, 120, &RecordData::Aaaa(addr), &mut out)
			.expect("write");
		let mut owner = [0u8; 128];
		let mut target = [0u8; 128];
		let (_, record) = parse_record(&out[..n], 0, &mut owner, &mut target).expect("parse");
		assert_eq!(record.data, RecordView::Aaaa(addr));
		assert_eq!(record.ttl, 120);
	}

	#[test]
	fn record_ptr_compressed_target() {
		let mut msg = [0u8; 128];
		let base = write_name("target.house.internal", &mut msg).expect("base");
		// Owner is a pointer to offset 0; rdata is a pointer to offset 0 too.
		msg[base] = 0xC0;
		msg[base + 1] = 0x00;
		let at = base + 2;
		w16(&mut msg, at, TYPE_PTR);
		w16(&mut msg, at + 2, CLASS_IN);
		w32(&mut msg, at + 4, 30);
		w16(&mut msg, at + 8, 2);
		msg[at + 10] = 0xC0;
		msg[at + 11] = 0x00;
		let end = at + 12;
		let mut owner = [0u8; 64];
		let mut target = [0u8; 64];
		let (next, record) = parse_record(&msg[..end], base, &mut owner, &mut target).expect("parse");
		assert_eq!(next, end);
		assert_eq!(record.data, RecordView::Ptr);
		assert_eq!(name_of(&owner, record.owner_len), "target.house.internal");
		assert_eq!(name_of(&target, record.target_len), "target.house.internal");
	}

	#[test]
	fn record_srv_round_trip() {
		let mut out = [0u8; 128];
		let data = RecordData::Srv { priority: 1, weight: 2, port: 45545, target: "hub.house.internal" };
		let n = write_record("_jawnos._tcp.house.internal", TYPE_SRV, CLASS_IN, 60, &data, &mut out).expect("write");
		let mut owner = [0u8; 128];
		let mut target = [0u8; 128];
		let (_, record) = parse_record(&out[..n], 0, &mut owner, &mut target).expect("parse");
		assert_eq!(record.rtype, TYPE_SRV);
		assert_eq!(record.data, RecordView::Srv { priority: 1, weight: 2, port: 45545 });
		assert_eq!(name_of(&target, record.target_len), "hub.house.internal");
		assert_eq!(name_of(&owner, record.owner_len), "_jawnos._tcp.house.internal");
	}

	#[test]
	fn record_txt_round_trip_and_bounds() {
		let mut out = [0u8; 128];
		let n = write_record("note.house.internal", TYPE_TXT, CLASS_IN, 60, &RecordData::Txt(b"hello"), &mut out)
			.expect("write");
		let mut owner = [0u8; 128];
		let mut target = [0u8; 128];
		let (_, record) = parse_record(&out[..n], 0, &mut owner, &mut target).expect("parse");
		assert_eq!(record.data, RecordView::Txt(&[5u8, b'h', b'e', b'l', b'l', b'o']));
		// An empty TXT is refused.
		assert_eq!(
			write_record("x.house.internal", TYPE_TXT, CLASS_IN, 0, &RecordData::Txt(b""), &mut out).unwrap_err(),
			DnsError::BadLength
		);
		// A TXT whose length prefix overruns its rdata is refused on parse.
		let mut bad = [0u8; 32];
		bad[0] = 0;
		let at = 1;
		w16(&mut bad, at, TYPE_TXT);
		w16(&mut bad, at + 2, CLASS_IN);
		w32(&mut bad, at + 4, 0);
		w16(&mut bad, at + 8, 2);
		bad[at + 10] = 10;
		bad[at + 11] = b'a';
		assert_eq!(parse_record(&bad[..at + 12], 0, &mut owner, &mut target).unwrap_err(), DnsError::BadLength);
	}

	#[test]
	fn record_opt_edns0_and_refusals() {
		let mut out = [0u8; 64];
		let data = RecordData::Opt { udp_payload_size: MAX_EDNS_UDP_SIZE, version: EDNS_VERSION, do_bit: true, extended_rcode: 0 };
		let n = write_record("", TYPE_OPT, 0, 0, &data, &mut out).expect("write");
		let mut owner = [0u8; 8];
		let mut target = [0u8; 8];
		let (_, record) = parse_record(&out[..n], 0, &mut owner, &mut target).expect("parse");
		assert_eq!(
			record.data,
			RecordView::Opt { udp_payload_size: MAX_EDNS_UDP_SIZE, extended_rcode: 0, version: 0, flags: FLAG_DO }
		);
		assert_eq!(record.rclass, MAX_EDNS_UDP_SIZE);
		// A payload size below 512 is refused.
		let small = RecordData::Opt { udp_payload_size: 500, version: 0, do_bit: false, extended_rcode: 0 };
		assert_eq!(write_record("", TYPE_OPT, 0, 0, &small, &mut out).unwrap_err(), DnsError::BadLength);
		// A non-root owner is refused.
		let good = RecordData::Opt { udp_payload_size: 1232, version: 0, do_bit: false, extended_rcode: 0 };
		assert_eq!(write_record("x.house.internal", TYPE_OPT, 0, 0, &good, &mut out).unwrap_err(), DnsError::BadLabel);
		// A version this codec does not know is refused on write and on parse.
		let wrong = RecordData::Opt { udp_payload_size: 1232, version: 1, do_bit: false, extended_rcode: 0 };
		assert_eq!(write_record("", TYPE_OPT, 0, 0, &wrong, &mut out).unwrap_err(), DnsError::BadEdnsVersion);
		let n = write_record("", TYPE_OPT, 0, 0, &good, &mut out).expect("write");
		let ttl_at = n - 0;
		let _ = ttl_at;
		let at_opt = n - 10;
		w32(&mut out, at_opt + 4, 0x0001_0000);
		assert_eq!(parse_record(&out[..n], 0, &mut owner, &mut target).unwrap_err(), DnsError::BadEdnsVersion);
		assert!(!opt_version_ok(1));
		assert!(opt_version_ok(0));
	}

	#[test]
	fn record_refuses_truncated_rdata() {
		let mut out = [0u8; 128];
		let n = write_record("hub.house.internal", TYPE_A, CLASS_IN, 60, &RecordData::A([10, 0, 0, 5]), &mut out)
			.expect("write");
		let mut owner = [0u8; 128];
		let mut target = [0u8; 128];
		assert_eq!(parse_record(&out[..n - 1], 0, &mut owner, &mut target).unwrap_err(), DnsError::Truncated);
		// A wrong A rdlen is a BadLength, not a slice panic.
		let mut odd = [0u8; 128];
		odd[0] = 0;
		w16(&mut odd, 1, TYPE_A);
		w16(&mut odd, 3, CLASS_IN);
		w32(&mut odd, 5, 0);
		w16(&mut odd, 9, 5);
		assert_eq!(parse_record(&odd[..16], 0, &mut owner, &mut target).unwrap_err(), DnsError::BadLength);
	}

	#[test]
	fn build_query_and_reply_header() {
		let mut out = [0u8; 128];
		let n = build_query(0xBEEF, "hub.house.internal", TYPE_A, &mut out).expect("query");
		assert!(n > HEADER_LEN);
		let header = Header::decode(&out[..n]).expect("header");
		assert_eq!(header.id, 0xBEEF);
		assert_eq!(header.qdcount, 1);
		assert!(!header.is_response());
		assert!(header.flags & FLAG_RD != 0);
		let mut name = [0u8; 64];
		let (_, qtype, qclass, len) = parse_question(&out[HEADER_LEN..n], 0, &mut name).expect("question");
		assert_eq!(qtype, TYPE_A);
		assert_eq!(qclass, CLASS_IN);
		assert_eq!(name_of(&name, len), "hub.house.internal");
		let reply = header.reply_to(RCODE_NOERROR);
		assert!(reply.is_response());
		assert!(reply.flags & FLAG_AA != 0);
		assert!(reply.flags & FLAG_RA != 0);
		assert_eq!(reply.rcode(), RCODE_NOERROR);
	}

	#[test]
	fn house_zone_constant() {
		assert_eq!(HOUSE_ZONE, "house.internal");
		let full = "hub.house.internal";
		assert!(full.ends_with(HOUSE_ZONE));
		let mut out = [0u8; 64];
		let n = write_name(full, &mut out).expect("zone writes");
		let mut back = [0u8; 64];
		let (_, len) = parse_name(&out[..n], 0, &mut back).expect("zone parses");
		assert_eq!(name_of(&back, len), full);
	}
}

/// RCODE SERVFAIL.
pub const RCODE_SERVFAIL: u8 = 2;

#[cfg(feature = "std")]
pub mod host;
