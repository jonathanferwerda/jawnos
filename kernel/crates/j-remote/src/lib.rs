//! J remote endpoint capability and Crew job envelope (docs/j-kernel.md parallel slice X1).
//!
//! Outsourcing a service to another device in the house is a capability call: a
//! local process holds an attenuated peer endpoint capability (a token and an
//! operation mask) naming an endpoint on a peer, and the request carries the
//! Crew job kind, the job id, the deadline and a bounded payload. The Crew
//! (`perl/crew.pl`) stays the control plane: its fixed job-kind registry is the
//! kind list here, and the peer signatorial identity is checked through the
//! [`TransportAuth`] seam rather than a dependency.
//!
//! Fixed 96-byte header (magic/version/kind, capability token and operation
//! mask, payload length, deadline, 48-byte job id, origin peer, flags, FNV-1a
//! header checksum, reserved) followed by the bounded payload. No allocation,
//! no dependencies, `no_std` outside tests.
#![cfg_attr(not(test), no_std)]

pub const MAGIC: [u8; 8] = *b"JREMOTE1";
pub const FORMAT_VERSION: u16 = 1;
pub const FIXED_HEADER_SIZE: usize = 96;
pub const MAX_JOB_ID: usize = 48;
pub const MAX_PAYLOAD: usize = 1024;

pub const OP_INVOKE: u32 = 0x1;
pub const OP_STATUS: u32 = 0x2;
pub const OP_CANCEL: u32 = 0x4;
pub const OP_ALL: u32 = OP_INVOKE | OP_STATUS | OP_CANCEL;

pub const OFF_MAGIC: usize = 0;
pub const OFF_VERSION: usize = 8;
pub const OFF_KIND: usize = 10;
pub const OFF_CAP_TOKEN: usize = 12;
pub const OFF_CAP_OPS: usize = 16;
pub const OFF_PAYLOAD_LEN: usize = 20;
pub const OFF_DEADLINE: usize = 24;
pub const OFF_JOB_ID: usize = 32;
pub const OFF_ORIGIN_PEER: usize = 80;
pub const OFF_FLAGS: usize = 84;
pub const OFF_HEADER_CHECKSUM: usize = 88;
pub const OFF_RESERVED: usize = 92;

/// A bounded envelope failure so the kernel can print it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RemoteError {
	/// The output buffer cannot hold header plus payload.
	BufferTooSmall,
	/// The magic is not `JREMOTE1`.
	BadMagic,
	/// The format version is not 1.
	BadVersion,
	/// The FNV-1a header checksum does not match.
	BadChecksum,
	/// The kind id is not in the fixed job-kind registry.
	UnknownKind,
	/// The payload length in the header does not match the payload passed to encode.
	LengthMismatch,
	/// The payload exceeds `MAX_PAYLOAD`.
	PayloadTooLarge,
	/// The input is shorter than the header plus payload length.
	Truncated,
	/// The job id is empty, too long or has characters outside `[A-Za-z0-9_.-]`.
	BadJobId,
	/// The deadline has passed.
	Expired,
	/// The job id does not match the one expected.
	JobIdMismatch,
	/// The capability token does not match the granted one, or asks for no operation.
	CapabilityDenied,
	/// The capability asks for an operation the grant does not carry.
	CapExceedsGrant,
	/// A flag bit outside the v1 set (none) is set.
	BadFlags,
	/// The origin peer is not a trusted machine on the house roster.
	PeerUntrusted,
	/// The signed transport tag is not valid for that peer and frame.
	BadSignature,
}

/// The fixed job-kind registry — the Crew's kinds plus `ProcessHost`, the
/// bootstrap advert kind for a peer that can host an outsourced process.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u16)]
pub enum JobKind {
	Noop = 1,
	Echo = 2,
	AiEvaluate = 3,
	AiBalance = 4,
	WhisperTranscribe = 5,
	ModelPull = 6,
	ModelRm = 7,
	SayRender = 8,
	SayWarm = 9,
	DerpPublic = 10,
	ProcessHost = 11,
}

impl JobKind {
	pub const fn as_u16(self) -> u16 {
		self as u16
	}

	pub fn from_u16(v: u16) -> Result<JobKind, RemoteError> {
		match v {
			1 => Ok(JobKind::Noop),
			2 => Ok(JobKind::Echo),
			3 => Ok(JobKind::AiEvaluate),
			4 => Ok(JobKind::AiBalance),
			5 => Ok(JobKind::WhisperTranscribe),
			6 => Ok(JobKind::ModelPull),
			7 => Ok(JobKind::ModelRm),
			8 => Ok(JobKind::SayRender),
			9 => Ok(JobKind::SayWarm),
			10 => Ok(JobKind::DerpPublic),
			11 => Ok(JobKind::ProcessHost),
			_ => Err(RemoteError::UnknownKind),
		}
	}
}

/// An attenuated remote endpoint capability: the token naming the granted
/// endpoint and the operations it may use. A peer endpoint capability is
/// ordinary J capability discipline — no ambient authority, only the named
/// operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CapScope {
	pub token: u32,
	pub ops: u32,
}

impl CapScope {
	pub const fn new(token: u32, ops: u32) -> CapScope {
		CapScope { token, ops }
	}

	pub const fn has(&self, op: u32) -> bool {
		op != 0 && self.ops & op == op
	}
}

/// Attenuate a granted capability to `requested_ops`: same token, only
/// operations the grant holds, at least one. A request can never name more
/// than it was granted.
pub fn attenuate(granted: &CapScope, requested_ops: u32) -> Result<CapScope, RemoteError> {
	if requested_ops == 0 {
		return Err(RemoteError::CapabilityDenied);
	}
	if requested_ops & !OP_ALL != 0 || requested_ops & !granted.ops != 0 {
		return Err(RemoteError::CapExceedsGrant);
	}
	Ok(CapScope { token: granted.token, ops: requested_ops })
}

/// Check a requested capability scope against the granted one: same token,
/// non-empty operations, and no operation outside the grant.
pub fn check_capability(granted: &CapScope, requested: &CapScope) -> Result<(), RemoteError> {
	if granted.token != requested.token {
		return Err(RemoteError::CapabilityDenied);
	}
	if requested.ops == 0 {
		return Err(RemoteError::CapabilityDenied);
	}
	if requested.ops & !OP_ALL != 0 {
		return Err(RemoteError::CapExceedsGrant);
	}
	if requested.ops & !granted.ops != 0 {
		return Err(RemoteError::CapExceedsGrant);
	}
	Ok(())
}

/// A job id: 1..=48 bytes of `[A-Za-z0-9_.-]`, matching the Crew ids.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct JobId {
	bytes: [u8; MAX_JOB_ID],
	len: u8,
}

impl JobId {
	pub fn parse(input: &[u8]) -> Result<JobId, RemoteError> {
		if input.is_empty() || input.len() > MAX_JOB_ID {
			return Err(RemoteError::BadJobId);
		}
		let mut bytes = [0u8; MAX_JOB_ID];
		for (i, &b) in input.iter().enumerate() {
			if !job_char(b) {
				return Err(RemoteError::BadJobId);
			}
			bytes[i] = b;
		}
		Ok(JobId { bytes, len: input.len() as u8 })
	}

	pub fn as_bytes(&self) -> &[u8] {
		&self.bytes[..self.len as usize]
	}

	pub fn matches(&self, other: &JobId) -> bool {
		self.len == other.len && self.as_bytes() == other.as_bytes()
	}

	fn from_field(field: &[u8]) -> Result<JobId, RemoteError> {
		let mut len = 0usize;
		let mut seen_end = false;
		for &b in field {
			if b == 0 {
				seen_end = true;
				continue;
			}
			if seen_end || !job_char(b) {
				return Err(RemoteError::BadJobId);
			}
			len += 1;
		}
		if len == 0 {
			return Err(RemoteError::BadJobId);
		}
		JobId::parse(&field[..len])
	}
}

fn job_char(b: u8) -> bool {
	matches!(b, b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'_' | b'.' | b'-')
}

/// The decoded envelope header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Header {
	pub kind: JobKind,
	pub cap: CapScope,
	pub deadline_ms: u64,
	pub job_id: JobId,
	pub origin_peer: u32,
	pub payload_len: usize,
	pub flags: u32,
}

/// A decoded envelope: the header and a view of the payload.
#[derive(Debug, Clone, Copy)]
pub struct Decoded<'a> {
	pub header: Header,
	pub payload: &'a [u8],
}

/// FNV-1a 32-bit checksum (the kernel crates' shared integrity primitive).
pub fn checksum32(bytes: &[u8]) -> u32 {
	let mut h: u32 = 0x811c_9dc5;
	for &b in bytes {
		h ^= b as u32;
		h = h.wrapping_mul(0x0100_0193);
	}
	h
}

/// Whether the envelope's deadline is still ahead of `now_ms` (epoch ms).
pub fn check_deadline(deadline_ms: u64, now_ms: u64) -> Result<(), RemoteError> {
	if now_ms >= deadline_ms {
		return Err(RemoteError::Expired);
	}
	Ok(())
}

/// The encoded size of an envelope with `payload_len` payload bytes.
pub fn encoded_len(payload_len: usize) -> usize {
	FIXED_HEADER_SIZE + payload_len
}

/// Encode a header and payload into `out`; returns the bytes written.
pub fn encode(header: &Header, payload: &[u8], out: &mut [u8]) -> Result<usize, RemoteError> {
	if header.flags != 0 {
		return Err(RemoteError::BadFlags);
	}
	if header.cap.ops == 0 {
		return Err(RemoteError::CapabilityDenied);
	}
	if header.cap.ops & !OP_ALL != 0 {
		return Err(RemoteError::CapExceedsGrant);
	}
	if payload.len() > MAX_PAYLOAD {
		return Err(RemoteError::PayloadTooLarge);
	}
	if payload.len() != header.payload_len {
		return Err(RemoteError::LengthMismatch);
	}
	let total = encoded_len(payload.len());
	if out.len() < total {
		return Err(RemoteError::BufferTooSmall);
	}
	let mut hdr = [0u8; FIXED_HEADER_SIZE];
	hdr[OFF_MAGIC..OFF_MAGIC + 8].copy_from_slice(&MAGIC);
	hdr[OFF_VERSION..OFF_VERSION + 2].copy_from_slice(&FORMAT_VERSION.to_le_bytes());
	hdr[OFF_KIND..OFF_KIND + 2].copy_from_slice(&header.kind.as_u16().to_le_bytes());
	hdr[OFF_CAP_TOKEN..OFF_CAP_TOKEN + 4].copy_from_slice(&header.cap.token.to_le_bytes());
	hdr[OFF_CAP_OPS..OFF_CAP_OPS + 4].copy_from_slice(&header.cap.ops.to_le_bytes());
	hdr[OFF_PAYLOAD_LEN..OFF_PAYLOAD_LEN + 4].copy_from_slice(&(payload.len() as u32).to_le_bytes());
	hdr[OFF_DEADLINE..OFF_DEADLINE + 8].copy_from_slice(&header.deadline_ms.to_le_bytes());
	hdr[OFF_JOB_ID..OFF_JOB_ID + MAX_JOB_ID].copy_from_slice(&header.job_id.bytes);
	hdr[OFF_ORIGIN_PEER..OFF_ORIGIN_PEER + 4].copy_from_slice(&header.origin_peer.to_le_bytes());
	hdr[OFF_FLAGS..OFF_FLAGS + 4].copy_from_slice(&header.flags.to_le_bytes());
	let sum = checksum32(&hdr[..OFF_HEADER_CHECKSUM]);
	hdr[OFF_HEADER_CHECKSUM..OFF_HEADER_CHECKSUM + 4].copy_from_slice(&sum.to_le_bytes());
	out[..FIXED_HEADER_SIZE].copy_from_slice(&hdr);
	out[FIXED_HEADER_SIZE..total].copy_from_slice(payload);
	Ok(total)
}

/// Decode an envelope from `buf`, bounds-checked.
pub fn decode(buf: &[u8]) -> Result<Decoded<'_>, RemoteError> {
	if buf.len() < FIXED_HEADER_SIZE {
		return Err(RemoteError::BufferTooSmall);
	}
	let hdr = &buf[..FIXED_HEADER_SIZE];
	if &hdr[OFF_MAGIC..OFF_MAGIC + 8] != &MAGIC[..] {
		return Err(RemoteError::BadMagic);
	}
	let version = u16::from_le_bytes([hdr[OFF_VERSION], hdr[OFF_VERSION + 1]]);
	if version != FORMAT_VERSION {
		return Err(RemoteError::BadVersion);
	}
	let sum = u32::from_le_bytes([
		hdr[OFF_HEADER_CHECKSUM],
		hdr[OFF_HEADER_CHECKSUM + 1],
		hdr[OFF_HEADER_CHECKSUM + 2],
		hdr[OFF_HEADER_CHECKSUM + 3],
	]);
	if sum != checksum32(&hdr[..OFF_HEADER_CHECKSUM]) {
		return Err(RemoteError::BadChecksum);
	}
	let kind = JobKind::from_u16(u16::from_le_bytes([hdr[OFF_KIND], hdr[OFF_KIND + 1]]))?;
	let token = u32::from_le_bytes([
		hdr[OFF_CAP_TOKEN],
		hdr[OFF_CAP_TOKEN + 1],
		hdr[OFF_CAP_TOKEN + 2],
		hdr[OFF_CAP_TOKEN + 3],
	]);
	let ops = u32::from_le_bytes([
		hdr[OFF_CAP_OPS],
		hdr[OFF_CAP_OPS + 1],
		hdr[OFF_CAP_OPS + 2],
		hdr[OFF_CAP_OPS + 3],
	]);
	if ops == 0 {
		return Err(RemoteError::CapabilityDenied);
	}
	if ops & !OP_ALL != 0 {
		return Err(RemoteError::CapExceedsGrant);
	}
	let payload_len = u32::from_le_bytes([
		hdr[OFF_PAYLOAD_LEN],
		hdr[OFF_PAYLOAD_LEN + 1],
		hdr[OFF_PAYLOAD_LEN + 2],
		hdr[OFF_PAYLOAD_LEN + 3],
	]) as usize;
	if payload_len > MAX_PAYLOAD {
		return Err(RemoteError::PayloadTooLarge);
	}
	let deadline_ms = u64::from_le_bytes([
		hdr[OFF_DEADLINE],
		hdr[OFF_DEADLINE + 1],
		hdr[OFF_DEADLINE + 2],
		hdr[OFF_DEADLINE + 3],
		hdr[OFF_DEADLINE + 4],
		hdr[OFF_DEADLINE + 5],
		hdr[OFF_DEADLINE + 6],
		hdr[OFF_DEADLINE + 7],
	]);
	let job_id = JobId::from_field(&hdr[OFF_JOB_ID..OFF_JOB_ID + MAX_JOB_ID])?;
	let origin_peer = u32::from_le_bytes([
		hdr[OFF_ORIGIN_PEER],
		hdr[OFF_ORIGIN_PEER + 1],
		hdr[OFF_ORIGIN_PEER + 2],
		hdr[OFF_ORIGIN_PEER + 3],
	]);
	let flags = u32::from_le_bytes([
		hdr[OFF_FLAGS],
		hdr[OFF_FLAGS + 1],
		hdr[OFF_FLAGS + 2],
		hdr[OFF_FLAGS + 3],
	]);
	if flags != 0 {
		return Err(RemoteError::BadFlags);
	}
	let total = encoded_len(payload_len);
	if buf.len() < total {
		return Err(RemoteError::Truncated);
	}
	Ok(Decoded {
		header: Header {
			kind,
			cap: CapScope::new(token, ops),
			deadline_ms,
			job_id,
			origin_peer,
			payload_len,
			flags,
		},
		payload: &buf[FIXED_HEADER_SIZE..total],
	})
}

/// The signed-transport seam: what the kernel's network service must answer
/// about a peer, without the kernel depending on the Crew or on a crypto
/// scheme. A host mock implements it for tests; the real service reuses the
/// Crew peer route's signatorial identity here.
pub trait TransportAuth {
	/// Whether the peer is a trusted machine on the house roster.
	fn peer_trusted(&self, origin_peer: u32) -> bool;

	/// Whether `tag` is a valid signature/authenticator for `frame` from that peer.
	fn signature_valid(&self, origin_peer: u32, frame: &[u8], tag: &[u8]) -> bool;
}

/// Accept a signed frame for execution: decode, check the peer and its
/// signature, the deadline, the attenuated capability against the granted one,
/// and the expected job id. Returns the header and payload slice.
pub fn accept_frame<'a, A: TransportAuth>(
	frame: &'a [u8],
	tag: &[u8],
	expected_job: Option<&JobId>,
	now_ms: u64,
	granted: &CapScope,
	auth: &A,
) -> Result<Decoded<'a>, RemoteError> {
	let decoded = decode(frame)?;
	if !auth.peer_trusted(decoded.header.origin_peer) {
		return Err(RemoteError::PeerUntrusted);
	}
	if !auth.signature_valid(decoded.header.origin_peer, frame, tag) {
		return Err(RemoteError::BadSignature);
	}
	check_deadline(decoded.header.deadline_ms, now_ms)?;
	check_capability(granted, &decoded.header.cap)?;
	if let Some(expected) = expected_job {
		if !expected.matches(&decoded.header.job_id) {
			return Err(RemoteError::JobIdMismatch);
		}
	}
	Ok(decoded)
}

#[cfg(test)]
mod tests {
	use super::*;

	const GRANT_TOKEN: u32 = 0x00c0_ffee;
	const PEER: u32 = 0x0a00_0005;
	const NOW_MS: u64 = 1_798_820_244_444;

	struct MockAuth {
		trusted_peer: u32,
		key: u32,
	}

	impl TransportAuth for MockAuth {
		fn peer_trusted(&self, origin_peer: u32) -> bool {
			origin_peer == self.trusted_peer
		}

		fn signature_valid(&self, origin_peer: u32, frame: &[u8], tag: &[u8]) -> bool {
			origin_peer == self.trusted_peer
				&& tag.len() == 4
				&& tag == (checksum32(frame) ^ self.key).to_le_bytes().as_slice()
		}
	}

	fn tag_for(auth: &MockAuth, frame: &[u8]) -> [u8; 4] {
		(checksum32(frame) ^ auth.key).to_le_bytes()
	}

	fn header(job: &str, payload_len: usize) -> Header {
		Header {
			kind: JobKind::ProcessHost,
			cap: CapScope::new(GRANT_TOKEN, OP_INVOKE),
			deadline_ms: NOW_MS + 60_000,
			job_id: JobId::parse(job.as_bytes()).expect("job id"),
			origin_peer: PEER,
			payload_len,
			flags: 0,
		}
	}

	fn reseal(buf: &mut [u8]) {
		let sum = checksum32(&buf[..OFF_HEADER_CHECKSUM]);
		buf[OFF_HEADER_CHECKSUM..OFF_HEADER_CHECKSUM + 4].copy_from_slice(&sum.to_le_bytes());
	}

	fn sample() -> ([u8; 128], usize) {
		let payload = b"encode-frame";
		let mut out = [0u8; 128];
		let n = encode(&header("ProcessHost-abc123", payload.len()), payload, &mut out)
			.expect("encode");
		(out, n)
	}

	#[test]
	fn round_trip_header_payload_and_job_kind() {
		let (buf, n) = sample();
		assert_eq!(n, encoded_len(12));
		let decoded = decode(&buf[..n]).expect("decode");
		assert_eq!(decoded.header.kind, JobKind::ProcessHost);
		assert_eq!(decoded.header.cap, CapScope::new(GRANT_TOKEN, OP_INVOKE));
		assert_eq!(decoded.header.deadline_ms, NOW_MS + 60_000);
		assert_eq!(decoded.header.origin_peer, PEER);
		assert_eq!(decoded.payload, b"encode-frame");
		assert_eq!(decoded.payload.len(), decoded.header.payload_len);
		assert_eq!(decoded.header.job_id.as_bytes(), b"ProcessHost-abc123");
		assert_eq!(JobKind::from_u16(1), Ok(JobKind::Noop));
		assert_eq!(JobKind::from_u16(11), Ok(JobKind::ProcessHost));
		assert_eq!(JobKind::from_u16(12), Err(RemoteError::UnknownKind));
		assert_eq!(JobKind::Echo.as_u16(), 2);
	}

	#[test]
	fn buffer_too_small_bad_magic_version_and_checksum_are_refused() {
		let payload = b"payload";
		let h = header("Echo-1", payload.len());
		let mut small = [0u8; 4];
		assert_eq!(encode(&h, payload, &mut small), Err(RemoteError::BufferTooSmall));
		let mut out = [0u8; 128];
		let bad = Header { payload_len: 0, ..h };
		assert_eq!(encode(&bad, payload, &mut out), Err(RemoteError::LengthMismatch));

		let (mut buf, n) = sample();
		buf[OFF_MAGIC] ^= 0x20;
		assert_eq!(decode(&buf[..n]).unwrap_err(), RemoteError::BadMagic);
		let (mut buf, n) = sample();
		buf[OFF_VERSION] = 2;
		assert_eq!(decode(&buf[..n]).unwrap_err(), RemoteError::BadVersion);
		let (mut buf, n) = sample();
		buf[OFF_PAYLOAD_LEN] ^= 0x01;
		assert_eq!(decode(&buf[..n]).unwrap_err(), RemoteError::BadChecksum);
		let (buf, n) = sample();
		assert_eq!(decode(&buf[..n - 1]).unwrap_err(), RemoteError::Truncated);
		assert_eq!(decode(&buf[..FIXED_HEADER_SIZE - 1]).unwrap_err(), RemoteError::BufferTooSmall);
	}

	#[test]
	fn unknown_kind_and_oversize_payload_are_refused() {
		let (mut buf, n) = sample();
		buf[OFF_KIND..OFF_KIND + 2].copy_from_slice(&99u16.to_le_bytes());
		reseal(&mut buf[..n]);
		assert_eq!(decode(&buf[..n]).unwrap_err(), RemoteError::UnknownKind);

		let (mut buf, n) = sample();
		buf[OFF_PAYLOAD_LEN..OFF_PAYLOAD_LEN + 4]
			.copy_from_slice(&((MAX_PAYLOAD + 1) as u32).to_le_bytes());
		reseal(&mut buf[..n]);
		assert_eq!(decode(&buf[..n]).unwrap_err(), RemoteError::PayloadTooLarge);

		let big = [0u8; MAX_PAYLOAD + 1];
		let h = Header { payload_len: big.len(), ..header("Echo-2", 0) };
		let mut out = [0u8; FIXED_HEADER_SIZE + MAX_PAYLOAD + 1];
		assert_eq!(encode(&h, &big, &mut out), Err(RemoteError::PayloadTooLarge));
	}

	#[test]
	fn bad_job_id_flags_and_capability_bits_are_refused() {
		assert_eq!(JobId::parse(b""), Err(RemoteError::BadJobId));
		assert_eq!(JobId::parse(b"has space"), Err(RemoteError::BadJobId));
		let long = [b'a'; MAX_JOB_ID + 1];
		assert_eq!(JobId::parse(&long), Err(RemoteError::BadJobId));
		assert!(JobId::parse(&[b'a'; MAX_JOB_ID]).is_ok());

		let payload = b"x";
		let mut out = [0u8; 128];
		let h = Header { flags: 1, ..header("Echo-3", payload.len()) };
		assert_eq!(encode(&h, payload, &mut out), Err(RemoteError::BadFlags));
		let h = Header { cap: CapScope::new(GRANT_TOKEN, 0), ..header("Echo-3", payload.len()) };
		assert_eq!(encode(&h, payload, &mut out), Err(RemoteError::CapabilityDenied));
		let h = Header { cap: CapScope::new(GRANT_TOKEN, 0x80), ..header("Echo-3", payload.len()) };
		assert_eq!(encode(&h, payload, &mut out), Err(RemoteError::CapExceedsGrant));

		let (mut buf, n) = sample();
		buf[OFF_JOB_ID + 5] = b' ';
		reseal(&mut buf[..n]);
		assert_eq!(decode(&buf[..n]).unwrap_err(), RemoteError::BadJobId);
		let (mut buf, n) = sample();
		buf[OFF_JOB_ID] = 0;
		reseal(&mut buf[..n]);
		assert_eq!(decode(&buf[..n]).unwrap_err(), RemoteError::BadJobId);
		let (mut buf, n) = sample();
		buf[OFF_FLAGS] = 1;
		reseal(&mut buf[..n]);
		assert_eq!(decode(&buf[..n]).unwrap_err(), RemoteError::BadFlags);
	}

	#[test]
	fn attenuated_capability_cannot_exceed_grant() {
		let granted = CapScope::new(GRANT_TOKEN, OP_INVOKE | OP_STATUS);
		assert_eq!(check_capability(&granted, &CapScope::new(GRANT_TOKEN, OP_INVOKE)), Ok(()));
		assert_eq!(
			check_capability(&granted, &CapScope::new(GRANT_TOKEN, OP_INVOKE | OP_STATUS)),
			Ok(())
		);
		assert_eq!(
			check_capability(&granted, &CapScope::new(GRANT_TOKEN, OP_INVOKE | OP_CANCEL)),
			Err(RemoteError::CapExceedsGrant)
		);
		assert_eq!(
			check_capability(&granted, &CapScope::new(7, OP_INVOKE)),
			Err(RemoteError::CapabilityDenied)
		);
		assert_eq!(
			check_capability(&granted, &CapScope::new(GRANT_TOKEN, 0)),
			Err(RemoteError::CapabilityDenied)
		);
		assert_eq!(
			check_capability(&granted, &CapScope::new(GRANT_TOKEN, 0x100)),
			Err(RemoteError::CapExceedsGrant)
		);
		assert_eq!(attenuate(&granted, OP_STATUS), Ok(CapScope::new(GRANT_TOKEN, OP_STATUS)));
		assert_eq!(attenuate(&granted, OP_CANCEL), Err(RemoteError::CapExceedsGrant));
		assert_eq!(attenuate(&granted, 0), Err(RemoteError::CapabilityDenied));
		assert!(granted.has(OP_INVOKE));
		assert!(!granted.has(OP_CANCEL));
	}

	#[test]
	fn expired_deadline_and_job_mismatch_are_refused() {
		assert_eq!(check_deadline(NOW_MS + 1, NOW_MS), Ok(()));
		assert_eq!(check_deadline(NOW_MS, NOW_MS), Err(RemoteError::Expired));
		assert_eq!(check_deadline(NOW_MS, NOW_MS + 1), Err(RemoteError::Expired));

		let (buf, n) = sample();
		let auth = MockAuth { trusted_peer: PEER, key: 0x1234_5678 };
		let tag = tag_for(&auth, &buf[..n]);
		let grant = CapScope::new(GRANT_TOKEN, OP_INVOKE | OP_STATUS);
		let expected = JobId::parse(b"ProcessHost-abc123").unwrap();
		let ok = accept_frame(&buf[..n], &tag, Some(&expected), NOW_MS, &grant, &auth)
			.expect("accepted");
		assert_eq!(ok.payload, b"encode-frame");
		assert_eq!(
			accept_frame(&buf[..n], &tag, Some(&expected), NOW_MS + 60_000, &grant, &auth)
				.unwrap_err(),
			RemoteError::Expired
		);
		let other = JobId::parse(b"ProcessHost-other").unwrap();
		assert_eq!(
			accept_frame(&buf[..n], &tag, Some(&other), NOW_MS, &grant, &auth).unwrap_err(),
			RemoteError::JobIdMismatch
		);
		let narrow = CapScope::new(GRANT_TOKEN, OP_STATUS);
		assert_eq!(
			accept_frame(&buf[..n], &tag, Some(&expected), NOW_MS, &narrow, &auth).unwrap_err(),
			RemoteError::CapExceedsGrant
		);
	}

	#[test]
	fn transport_auth_seam_accepts_and_refuses() {
		let (buf, n) = sample();
		let auth = MockAuth { trusted_peer: PEER, key: 0x0bad_f00d };
		let tag = tag_for(&auth, &buf[..n]);
		let grant = CapScope::new(GRANT_TOKEN, OP_INVOKE);
		let mut bad_tag = tag;
		bad_tag[0] ^= 0xff;
		assert_eq!(
			accept_frame(&buf[..n], &bad_tag, None, NOW_MS, &grant, &auth).unwrap_err(),
			RemoteError::BadSignature
		);
		let stranger = MockAuth { trusted_peer: 0x0a00_0006, key: 0x0bad_f00d };
		assert_eq!(
			accept_frame(&buf[..n], &tag, None, NOW_MS, &grant, &stranger).unwrap_err(),
			RemoteError::PeerUntrusted
		);
		let ok = accept_frame(&buf[..n], &tag, None, NOW_MS, &grant, &auth).expect("accepted");
		assert_eq!(ok.header.job_id.as_bytes(), b"ProcessHost-abc123");
	}
}
