//! J house VPN protocol framing (`docs/home-vpn-engine.md`, job 00001316).
//!
//! No_std, no-dependency and allocation-free over caller buffers. This crate is
//! the *framing and policy* half of the house VPN; **it implements no
//! cryptography**. Encryption and key agreement sit behind the [`CryptoSuite`]
//! and [`HandshakeSuite`] traits so the house's crypto profile
//! (`docs/crypto-profile.md`: standard primitives only, one algorithm id on
//! every wire object, hybrid-by-default) is the only place a cipher exists.
//!
//! - [`DataHeader`] / [`build_data_packet`] / [`parse_data_packet`]: the fixed
//!   60-byte data header (magic, version, cipher algorithm id, key epoch, peer
//!   id, 64-bit counter, payload length, FNV-1a 32 header checksum) followed by
//!   a bounded payload. Every field is validated and a malformed packet answers
//!   a bounded [`VpnError`].
//! - [`HandshakeHeader`] / [`build_handshake_packet`] / [`parse_handshake_packet`]:
//!   the 1-RTT hybrid handshake frame, sized for a ~1.2 KiB ML-KEM-768 payload.
//! - [`ReplayWindow`]: a 64-packet sliding window over the counter, bound to a
//!   key epoch; a replayed counter, an old epoch and an implausible jump are
//!   refused.
//! - [`PeerGrant`]: a bounded per-peer grant of allowed IPv4 prefixes plus
//!   whether the peer may be an exit node, with longest-prefix lookup.
//! - [`PeerTable`]: a bounded table of peers, each holding its grant and its
//!   own replay window.
//!
//! **The header is the AAD.** [`CryptoSuite`] documents that the header bytes
//! (version, algorithm id, epoch, peer id, counter, length) are the associated
//! data of the AEAD, so an attacker cannot flip the algorithm id in the header
//! to force a downgrade: the authentication check fails. No KDF or transcript
//! hash is constructed here; [`HandshakeSuite`] owns that for the one named
//! profile row the handshake registers.
#![cfg_attr(not(test), no_std)]

/// Packet magic: 8 ASCII bytes naming the protocol and its framing version.
pub const MAGIC: [u8; 8] = *b"JVPN0001";

/// Framing version.
pub const VERSION: u8 = 1;

/// Length of a peer id in bytes (a 256-bit house peer identity).
pub const PEER_ID_LEN: usize = 32;

/// A peer identity: the house peer id, never a new key kind.
pub type PeerId = [u8; PEER_ID_LEN];

/// Length of the header checksum in bytes (FNV-1a 32).
pub const HEADER_CHECKSUM_LEN: usize = 4;

/// Length of the AEAD authentication tag in bytes (128 bits).
pub const TAG_LEN: usize = 16;

/// Cipher algorithm id: AES-256-GCM (crypto profile suite 1).
///
/// Algorithm id namespaces: every id here is scoped to its field and matches the
/// house crypto profile (`@crypto_profile` in `perl/subroutines.pl`). The cipher
/// ids are the jawnql-format cipher suite ids (1 AES-256-GCM, 2
/// ChaCha20-Poly1305); key-agreement id 1 is the hybrid X25519 + ML-KEM-768 row;
/// the signature ids are `peer_signature` rows (1 ed25519, 2 the hybrid ed25519
/// + ML-DSA-65 row) and are **not** the `house_key_wrap` ids (1 x25519, 2 p256,
/// 3 x25519 + ml-kem768). `t/2372-j-vpn-protocol.t` pins these constants to the
/// registry rows so the two cannot drift.
pub const ALG_AES256_GCM: u8 = 1;

/// Cipher algorithm id: ChaCha20-Poly1305 (crypto profile suite 2).
pub const ALG_CHACHA20_POLY1305: u8 = 2;

/// Key-agreement algorithm id: hybrid X25519 + ML-KEM-768.
pub const ALG_X25519_MLKEM768: u16 = 1;

/// Signature algorithm id: Ed25519 (current `peer_signature` row).
pub const ALG_ED25519: u16 = 1;

/// Signature algorithm id: hybrid Ed25519 + ML-DSA-65 (target row).
pub const ALG_ED25519_MLDSA65: u16 = 2;

/// Largest plaintext payload a data packet may carry (a 1500-byte MTU plus
/// room for a tunnel header; the transport enforces its own smaller MTU).
pub const MAX_PAYLOAD: usize = 1600;

/// Data header length: magic 8 + version 1 + cipher id 1 + epoch 4 + peer 32 +
/// counter 8 + payload length 2 + checksum 4.
pub const DATA_HEADER_LEN: usize = 8 + 1 + 1 + 4 + PEER_ID_LEN + 8 + 2 + HEADER_CHECKSUM_LEN;

/// Largest data packet this framing accepts: header plus the largest payload.
pub const MAX_DATA_PACKET_LEN: usize = DATA_HEADER_LEN + MAX_PAYLOAD;

/// Largest handshake payload: sized for the hybrid X25519 + ML-KEM-768
/// message (about 1.1 KiB) and its transcript.
pub const MAX_HANDSHAKE_PAYLOAD: usize = 1400;

/// Handshake header length: magic 8 + version 1 + type 1 + kem 2 + sig 2 +
/// cipher 1 + flags 1 + sender 32 + receiver 32 + nonce 16 + epoch 4 +
/// payload length 2 + checksum 4.
pub const HANDSHAKE_HEADER_LEN: usize =
	8 + 1 + 1 + 2 + 2 + 1 + 1 + PEER_ID_LEN + PEER_ID_LEN + 16 + 4 + 2 + HEADER_CHECKSUM_LEN;

/// Largest handshake packet this framing accepts.
pub const MAX_HANDSHAKE_PACKET_LEN: usize = HANDSHAKE_HEADER_LEN + MAX_HANDSHAKE_PAYLOAD;

/// Sliding replay window width in counters.
pub const REPLAY_WINDOW: u64 = 64;

/// Largest forward jump in the counter accepted in one step: a packet this far
/// ahead of the highest accepted counter is refused rather than silently
/// advancing the window (a forged jump would otherwise blind the window).
pub const MAX_COUNTER_JUMP: u64 = 1 << 20;

/// Maximum allowed IPv4 prefixes on one peer grant.
pub const MAX_PREFIXES: usize = 8;

/// Maximum peers in one [`PeerTable`].
pub const MAX_PEERS: usize = 16;

/// Length of the handshake nonce in bytes.
pub const HANDSHAKE_NONCE_LEN: usize = 16;

/// Bounded error for every parse, build and policy refusal.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VpnError {
	/// A buffer is shorter than the structure it must hold.
	TooSmall,
	/// The packet magic is not [`MAGIC`].
	BadMagic,
	/// The framing version is not supported.
	BadVersion,
	/// An algorithm id is unknown or not permitted by the crypto profile.
	BadAlg,
	/// A length field disagrees with the buffer (short or trailing bytes).
	Truncated,
	/// A payload or packet is larger than the framing allows.
	Oversize,
	/// The header checksum does not match the header bytes.
	BadChecksum,
	/// A reserved flag or unknown field carries a non-zero value.
	BadFlags,
	/// The handshake type is not initiation, response or cookie.
	BadHandshakeType,
	/// A length, prefix length or window value is out of range.
	BadLength,
	/// A counter was already accepted inside the replay window.
	Replay,
	/// A packet arrived under a key epoch older than the current one.
	StaleEpoch,
	/// A counter jumped further ahead than [`MAX_COUNTER_JUMP`].
	CounterTooFar,
	/// A key epoch arrived more than one step ahead of the installed epoch;
	/// only the handshake path advances the epoch.
	EpochJump,
	/// The peer id is zero or otherwise not a valid identity.
	BadPeer,
	/// The peer is not in the table.
	UnknownPeer,
	/// The destination is outside this peer's grant (or it is not an exit peer).
	CapabilityDenied,
	/// No key is installed for the header's epoch or algorithm.
	NoKey,
	/// The caller's output buffer is too small for the result.
	BufferTooSmall,
	/// A prefix length is over 32.
	BadPrefix,
	/// A bounded table is full.
	Full,
}

// ---------------------------------------------------------------------------
// FNV-1a 32 — the header checksum the other J crates use.
// ---------------------------------------------------------------------------

/// FNV-1a 32 over `bytes`, used for the header checksum.
pub fn checksum32(bytes: &[u8]) -> u32 {
	let mut hash: u32 = 0x811c_9dc5;
	for byte in bytes {
		hash ^= *byte as u32;
		hash = hash.wrapping_mul(0x0100_0193);
	}
	hash
}

fn read_u16(buf: &[u8], at: usize) -> u16 {
	((buf[at] as u16) << 8) | buf[at + 1] as u16
}

fn read_u32(buf: &[u8], at: usize) -> u32 {
	((buf[at] as u32) << 24)
		| ((buf[at + 1] as u32) << 16)
		| ((buf[at + 2] as u32) << 8)
		| buf[at + 3] as u32
}

fn read_u64(buf: &[u8], at: usize) -> u64 {
	let mut value = 0u64;
	let mut i = 0;
	while i < 8 {
		value = (value << 8) | buf[at + i] as u64;
		i += 1;
	}
	value
}

fn write_u16(out: &mut [u8], at: usize, value: u16) {
	out[at] = (value >> 8) as u8;
	out[at + 1] = value as u8;
}

fn write_u32(out: &mut [u8], at: usize, value: u32) {
	out[at] = (value >> 24) as u8;
	out[at + 1] = (value >> 16) as u8;
	out[at + 2] = (value >> 8) as u8;
	out[at + 3] = value as u8;
}

fn write_u64(out: &mut [u8], at: usize, value: u64) {
	let mut i = 0;
	while i < 8 {
		out[at + i] = (value >> (56 - 8 * i)) as u8;
		i += 1;
	}
}

/// Whether `alg` is one of the cipher ids this framing accepts.
pub fn cipher_alg_supported(alg: u8) -> bool {
	alg == ALG_AES256_GCM || alg == ALG_CHACHA20_POLY1305
}

/// Whether `alg` is a key-agreement id this framing accepts.
pub fn kem_alg_supported(alg: u16) -> bool {
	alg == ALG_X25519_MLKEM768
}

/// Whether `alg` is a signature id this framing accepts. Both the current
/// Ed25519 row and the hybrid row are known; the crypto profile decides which
/// one a handshake may use.
pub fn sig_alg_supported(alg: u16) -> bool {
	alg == ALG_ED25519 || alg == ALG_ED25519_MLDSA65
}

// ---------------------------------------------------------------------------
// Data header and packet
// ---------------------------------------------------------------------------

/// The fixed data-packet header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DataHeader {
	/// Framing version (must be [`VERSION`]).
	pub version: u8,
	/// Cipher algorithm id (see [`ALG_AES256_GCM`], [`ALG_CHACHA20_POLY1305`]).
	pub cipher_alg: u8,
	/// Key epoch the packet was sealed under.
	pub key_epoch: u32,
	/// The sending peer's identity.
	pub peer: PeerId,
	/// Per-epoch 64-bit packet counter (the nonce input).
	pub counter: u64,
	/// Length of the payload that follows the header.
	pub payload_len: u16,
}

impl DataHeader {
	/// A new header with `VERSION` and the given fields.
	pub fn new(cipher_alg: u8, key_epoch: u32, peer: PeerId, counter: u64, payload_len: u16) -> Self {
		DataHeader { version: VERSION, cipher_alg, key_epoch, peer, counter, payload_len }
	}

	/// Encode the header into `out`, writing the checksum over the preceding
	/// header bytes. `out` must hold [`DATA_HEADER_LEN`] bytes.
	pub fn encode(&self, out: &mut [u8]) -> Result<usize, VpnError> {
		if out.len() < DATA_HEADER_LEN {
			return Err(VpnError::BufferTooSmall);
		}
		if self.version != VERSION {
			return Err(VpnError::BadVersion);
		}
		if !cipher_alg_supported(self.cipher_alg) {
			return Err(VpnError::BadAlg);
		}
		if self.is_zero_peer() {
			return Err(VpnError::BadPeer);
		}
		if self.payload_len as usize > MAX_PAYLOAD {
			return Err(VpnError::Oversize);
		}
		let mut at = 0;
		out[at..at + 8].copy_from_slice(&MAGIC);
		at += 8;
		out[at] = self.version;
		at += 1;
		out[at] = self.cipher_alg;
		at += 1;
		write_u32(out, at, self.key_epoch);
		at += 4;
		out[at..at + PEER_ID_LEN].copy_from_slice(&self.peer);
		at += PEER_ID_LEN;
		write_u64(out, at, self.counter);
		at += 8;
		write_u16(out, at, self.payload_len);
		at += 2;
		let sum = checksum32(&out[..at]);
		write_u32(out, at, sum);
		at += HEADER_CHECKSUM_LEN;
		debug_assert_eq!(at, DATA_HEADER_LEN);
		Ok(at)
	}

	/// Decode a header from `buf`, validating magic, version, cipher id, peer
	/// id, length and the header checksum.
	pub fn decode(buf: &[u8]) -> Result<Self, VpnError> {
		if buf.len() < DATA_HEADER_LEN {
			return Err(VpnError::Truncated);
		}
		if buf[..8] != MAGIC {
			return Err(VpnError::BadMagic);
		}
		let version = buf[8];
		if version != VERSION {
			return Err(VpnError::BadVersion);
		}
		let cipher_alg = buf[9];
		if !cipher_alg_supported(cipher_alg) {
			return Err(VpnError::BadAlg);
		}
		let key_epoch = read_u32(buf, 10);
		let mut peer = [0u8; PEER_ID_LEN];
		peer.copy_from_slice(&buf[14..14 + PEER_ID_LEN]);
		if peer.iter().all(|b| *b == 0) {
			return Err(VpnError::BadPeer);
		}
		let counter = read_u64(buf, 14 + PEER_ID_LEN);
		let payload_len = read_u16(buf, 22 + PEER_ID_LEN);
		if payload_len as usize > MAX_PAYLOAD {
			return Err(VpnError::Oversize);
		}
		let expected = read_u32(buf, DATA_HEADER_LEN - HEADER_CHECKSUM_LEN);
		let actual = checksum32(&buf[..DATA_HEADER_LEN - HEADER_CHECKSUM_LEN]);
		if expected != actual {
			return Err(VpnError::BadChecksum);
		}
		Ok(DataHeader { version, cipher_alg, key_epoch, peer, counter, payload_len })
	}

	/// The authenticated header bytes (magic through payload length) — the AAD
	/// a [`CryptoSuite`] must bind into its AEAD.
	pub fn aad(&self, out: &mut [u8]) -> Result<usize, VpnError> {
		let mut scratch = [0u8; DATA_HEADER_LEN];
		self.encode(&mut scratch)?;
		let n = DATA_HEADER_LEN - HEADER_CHECKSUM_LEN;
		if out.len() < n {
			return Err(VpnError::BufferTooSmall);
		}
		out[..n].copy_from_slice(&scratch[..n]);
		Ok(n)
	}

	/// Whether the peer id is all zeroes.
	pub fn is_zero_peer(&self) -> bool {
		self.peer.iter().all(|b| *b == 0)
	}
}

/// Build a complete data packet: header then payload, with the header checksum
/// and the payload length filled in.
pub fn build_data_packet(header: &DataHeader, payload: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
	if payload.len() > MAX_PAYLOAD {
		return Err(VpnError::Oversize);
	}
	let total = DATA_HEADER_LEN + payload.len();
	if out.len() < total {
		return Err(VpnError::BufferTooSmall);
	}
	let mut filled = *header;
	filled.payload_len = payload.len() as u16;
	filled.encode(&mut out[..DATA_HEADER_LEN])?;
	out[DATA_HEADER_LEN..total].copy_from_slice(payload);
	Ok(total)
}

/// Parse a complete data packet, answering its header and payload slice.
/// A buffer longer than the header plus its declared payload is refused
/// (`Truncated` when short, `Oversize` when it carries trailing bytes).
pub fn parse_data_packet(buf: &[u8]) -> Result<(DataHeader, &[u8]), VpnError> {
	let header = DataHeader::decode(buf)?;
	let total = DATA_HEADER_LEN + header.payload_len as usize;
	if buf.len() < total {
		return Err(VpnError::Truncated);
	}
	if buf.len() > total {
		return Err(VpnError::Oversize);
	}
	Ok((header, &buf[DATA_HEADER_LEN..total]))
}

// ---------------------------------------------------------------------------
// Handshake header and packet
// ---------------------------------------------------------------------------

/// Handshake message kind.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HandshakeType {
	/// Initiator's hybrid key-agreement message.
	Initiation,
	/// Responder's hybrid key-agreement answer.
	Response,
	/// Cheap pre-authentication cookie answer to an unauthenticated message.
	Cookie,
}

impl HandshakeType {
	/// The wire id for the kind.
	pub fn to_u8(self) -> u8 {
		match self {
			HandshakeType::Initiation => 0,
			HandshakeType::Response => 1,
			HandshakeType::Cookie => 2,
		}
	}

	/// Decode a wire id, refusing anything else.
	pub fn from_u8(id: u8) -> Result<Self, VpnError> {
		match id {
			0 => Ok(HandshakeType::Initiation),
			1 => Ok(HandshakeType::Response),
			2 => Ok(HandshakeType::Cookie),
			_ => Err(VpnError::BadHandshakeType),
		}
	}
}

/// The fixed handshake-packet header.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HandshakeHeader {
	/// Framing version (must be [`VERSION`]).
	pub version: u8,
	/// Message kind.
	pub kind: HandshakeType,
	/// Key-agreement algorithm id.
	pub kem_alg: u16,
	/// Signature algorithm id.
	pub sig_alg: u16,
	/// Cipher algorithm id the session will use.
	pub cipher_alg: u8,
	/// Reserved flags; must be zero.
	pub flags: u8,
	/// Sending peer.
	pub sender: PeerId,
	/// Receiving peer.
	pub receiver: PeerId,
	/// Handshake nonce (16 bytes, from the caller's CSPRNG).
	pub nonce: [u8; HANDSHAKE_NONCE_LEN],
	/// Key epoch this handshake is establishing.
	pub key_epoch: u32,
	/// Length of the payload that follows the header.
	pub payload_len: u16,
}

impl HandshakeHeader {
	/// A new header with `VERSION`, zero flags and a zero nonce placeholder.
	pub fn new(
		kind: HandshakeType,
		kem_alg: u16,
		sig_alg: u16,
		cipher_alg: u8,
		sender: PeerId,
		receiver: PeerId,
		nonce: [u8; HANDSHAKE_NONCE_LEN],
		key_epoch: u32,
		payload_len: u16,
	) -> Self {
		HandshakeHeader {
			version: VERSION,
			kind,
			kem_alg,
			sig_alg,
			cipher_alg,
			flags: 0,
			sender,
			receiver,
			nonce,
			key_epoch,
			payload_len,
		}
	}

	/// Encode the header into `out` ([`HANDSHAKE_HEADER_LEN`] bytes) with its
	/// checksum.
	pub fn encode(&self, out: &mut [u8]) -> Result<usize, VpnError> {
		if out.len() < HANDSHAKE_HEADER_LEN {
			return Err(VpnError::BufferTooSmall);
		}
		if self.version != VERSION {
			return Err(VpnError::BadVersion);
		}
		if !kem_alg_supported(self.kem_alg) {
			return Err(VpnError::BadAlg);
		}
		if !sig_alg_supported(self.sig_alg) {
			return Err(VpnError::BadAlg);
		}
		if !cipher_alg_supported(self.cipher_alg) {
			return Err(VpnError::BadAlg);
		}
		if self.flags != 0 {
			return Err(VpnError::BadFlags);
		}
		if self.sender.iter().all(|b| *b == 0) || self.receiver.iter().all(|b| *b == 0) {
			return Err(VpnError::BadPeer);
		}
		if self.payload_len as usize > MAX_HANDSHAKE_PAYLOAD {
			return Err(VpnError::Oversize);
		}
		let mut at = 0;
		out[at..at + 8].copy_from_slice(&MAGIC);
		at += 8;
		out[at] = self.version;
		at += 1;
		out[at] = self.kind.to_u8();
		at += 1;
		write_u16(out, at, self.kem_alg);
		at += 2;
		write_u16(out, at, self.sig_alg);
		at += 2;
		out[at] = self.cipher_alg;
		at += 1;
		out[at] = self.flags;
		at += 1;
		out[at..at + PEER_ID_LEN].copy_from_slice(&self.sender);
		at += PEER_ID_LEN;
		out[at..at + PEER_ID_LEN].copy_from_slice(&self.receiver);
		at += PEER_ID_LEN;
		out[at..at + HANDSHAKE_NONCE_LEN].copy_from_slice(&self.nonce);
		at += HANDSHAKE_NONCE_LEN;
		write_u32(out, at, self.key_epoch);
		at += 4;
		write_u16(out, at, self.payload_len);
		at += 2;
		let sum = checksum32(&out[..at]);
		write_u32(out, at, sum);
		at += HEADER_CHECKSUM_LEN;
		debug_assert_eq!(at, HANDSHAKE_HEADER_LEN);
		Ok(at)
	}

	/// Decode a handshake header from `buf`, validating every field.
	pub fn decode(buf: &[u8]) -> Result<Self, VpnError> {
		if buf.len() < HANDSHAKE_HEADER_LEN {
			return Err(VpnError::Truncated);
		}
		if buf[..8] != MAGIC {
			return Err(VpnError::BadMagic);
		}
		let version = buf[8];
		if version != VERSION {
			return Err(VpnError::BadVersion);
		}
		let kind = HandshakeType::from_u8(buf[9])?;
		let kem_alg = read_u16(buf, 10);
		let sig_alg = read_u16(buf, 12);
		let cipher_alg = buf[14];
		let flags = buf[15];
		if !kem_alg_supported(kem_alg) || !sig_alg_supported(sig_alg) || !cipher_alg_supported(cipher_alg) {
			return Err(VpnError::BadAlg);
		}
		if flags != 0 {
			return Err(VpnError::BadFlags);
		}
		let mut sender = [0u8; PEER_ID_LEN];
		sender.copy_from_slice(&buf[16..16 + PEER_ID_LEN]);
		let mut receiver = [0u8; PEER_ID_LEN];
		receiver.copy_from_slice(&buf[16 + PEER_ID_LEN..16 + 2 * PEER_ID_LEN]);
		if sender.iter().all(|b| *b == 0) || receiver.iter().all(|b| *b == 0) {
			return Err(VpnError::BadPeer);
		}
		let nonce_at = 16 + 2 * PEER_ID_LEN;
		let mut nonce = [0u8; HANDSHAKE_NONCE_LEN];
		nonce.copy_from_slice(&buf[nonce_at..nonce_at + HANDSHAKE_NONCE_LEN]);
		let epoch_at = nonce_at + HANDSHAKE_NONCE_LEN;
		let key_epoch = read_u32(buf, epoch_at);
		let payload_len = read_u16(buf, epoch_at + 4);
		if payload_len as usize > MAX_HANDSHAKE_PAYLOAD {
			return Err(VpnError::Oversize);
		}
		let expected = read_u32(buf, HANDSHAKE_HEADER_LEN - HEADER_CHECKSUM_LEN);
		let actual = checksum32(&buf[..HANDSHAKE_HEADER_LEN - HEADER_CHECKSUM_LEN]);
		if expected != actual {
			return Err(VpnError::BadChecksum);
		}
		Ok(HandshakeHeader {
			version,
			kind,
			kem_alg,
			sig_alg,
			cipher_alg,
			flags,
			sender,
			receiver,
			nonce,
			key_epoch,
			payload_len,
		})
	}

	/// The authenticated handshake header bytes (magic through payload length)
	/// — the transcript prefix a [`HandshakeSuite`] must bind, so the algorithm
	/// ids cannot be swapped.
	pub fn transcript_prefix(&self, out: &mut [u8]) -> Result<usize, VpnError> {
		let mut scratch = [0u8; HANDSHAKE_HEADER_LEN];
		self.encode(&mut scratch)?;
		let n = HANDSHAKE_HEADER_LEN - HEADER_CHECKSUM_LEN;
		if out.len() < n {
			return Err(VpnError::BufferTooSmall);
		}
		out[..n].copy_from_slice(&scratch[..n]);
		Ok(n)
	}
}

/// Build a complete handshake packet: header then payload.
pub fn build_handshake_packet(header: &HandshakeHeader, payload: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
	if payload.len() > MAX_HANDSHAKE_PAYLOAD {
		return Err(VpnError::Oversize);
	}
	let total = HANDSHAKE_HEADER_LEN + payload.len();
	if out.len() < total {
		return Err(VpnError::BufferTooSmall);
	}
	let mut filled = *header;
	filled.payload_len = payload.len() as u16;
	filled.encode(&mut out[..HANDSHAKE_HEADER_LEN])?;
	out[HANDSHAKE_HEADER_LEN..total].copy_from_slice(payload);
	Ok(total)
}

/// Parse a complete handshake packet, answering its header and payload slice.
pub fn parse_handshake_packet(buf: &[u8]) -> Result<(HandshakeHeader, &[u8]), VpnError> {
	let header = HandshakeHeader::decode(buf)?;
	let total = HANDSHAKE_HEADER_LEN + header.payload_len as usize;
	if buf.len() < total {
		return Err(VpnError::Truncated);
	}
	if buf.len() > total {
		return Err(VpnError::Oversize);
	}
	Ok((header, &buf[HANDSHAKE_HEADER_LEN..total]))
}

// ---------------------------------------------------------------------------
// Crypto seams — the crate implements no cryptography.
// ---------------------------------------------------------------------------

/// The data-packet AEAD seam.
///
/// Implementations live with the crypto profile (`docs/crypto-profile.md`),
/// never here. [`CryptoSuite::seal`] and [`CryptoSuite::open`] **must** pass
/// the header bytes from [`DataHeader::aad`] as the AEAD associated data, so
/// that the version, cipher algorithm id, key epoch, peer id, counter and
/// payload length are authenticated: flipping the algorithm id in the header to
/// force a downgrade then fails the tag check instead of succeeding.
///
/// Nonce discipline: the implementation derives a fresh 96-bit nonce from
/// `(key_epoch, counter)` and a new key per epoch, and never seals two
/// plaintexts under the same key and counter.
pub trait CryptoSuite {
	/// The cipher algorithm id this suite implements (one of the `ALG_*` ids).
	fn alg_id(&self) -> u8;

	/// Seal `plaintext` under the header's epoch and counter, writing a
	/// ciphertext plus the [`TAG_LEN`] tag into `out`.
	fn seal(&self, header: &DataHeader, plaintext: &[u8], out: &mut [u8]) -> Result<usize, VpnError>;

	/// Open `sealed` under the header's epoch and counter, writing the
	/// plaintext into `out` and refusing a bad tag with the implementation's
	/// own error mapped to [`VpnError::NoKey`] or [`VpnError::BadChecksum`].
	fn open(&self, header: &DataHeader, sealed: &[u8], out: &mut [u8]) -> Result<usize, VpnError>;
}

/// The handshake seam: key agreement, transcript and signature checks.
///
/// The implementation owns the named hybrid profile row (X25519 + ML-KEM-768)
/// and its KDF (HKDF, not an ad-hoc hash of concatenated fields), and must bind
/// the full [`HandshakeHeader::transcript_prefix`] plus the payload into the
/// transcript, so the algorithm ids and both peer identities are authenticated
/// and a classical-only transcript is refused while the hybrid row is current.
pub trait HandshakeSuite {
	/// Key-agreement algorithm id this suite implements.
	fn kem_alg(&self) -> u16;

	/// Signature algorithm id this suite implements.
	fn sig_alg(&self) -> u16;

	/// Build the initiation payload for `header` (the hybrid key share plus its
	/// signature), writing it to `out`.
	fn initiate(&self, header: &HandshakeHeader, out: &mut [u8]) -> Result<usize, VpnError>;

	/// Answer an initiation with a response payload, deriving the session keys
	/// for `header`.
	fn respond(&self, header: &HandshakeHeader, initiation: &[u8], out: &mut [u8]) -> Result<usize, VpnError>;

	/// Verify a response against the pending initiation transcript.
	fn finish(&self, header: &HandshakeHeader, response: &[u8]) -> Result<(), VpnError>;
}

// ---------------------------------------------------------------------------
// Replay window
// ---------------------------------------------------------------------------

/// The inner replay state: the sliding counter window is one state arm; the
/// epoch-change reset is the other.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct WindowState {
	epoch: u32,
	highest: u64,
	bitmap: u64,
	seen: bool,
}

/// A 64-counter sliding replay window bound to a key epoch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ReplayWindow {
	state: WindowState,
}

impl ReplayWindow {
	/// A fresh window for `epoch` with nothing accepted yet.
	pub fn new(epoch: u32) -> Self {
		ReplayWindow { state: WindowState { epoch, highest: 0, bitmap: 0, seen: false } }
	}

	/// The epoch this window currently tracks.
	pub fn epoch(&self) -> u32 {
		self.state.epoch
	}

	/// The highest counter accepted so far, if any.
	pub fn highest(&self) -> Option<u64> {
		if self.state.seen {
			Some(self.state.highest)
		} else {
			None
		}
	}

	/// Check whether `(counter, epoch)` would be accepted, **without changing any
	/// state**. Call this before authenticating a frame, then [`ReplayWindow::commit`]
	/// only after the AEAD check succeeded: a forged packet can then never move
	/// the window or install an epoch.
	///
	/// - `epoch` older than the installed epoch answers [`VpnError::StaleEpoch`].
	/// - An epoch more than one step ahead answers [`VpnError::EpochJump`]; the
	///   handshake path installs epochs, not an arbitrary header on the wire.
	/// - A counter already inside the window answers [`VpnError::Replay`].
	/// - A counter more than [`MAX_COUNTER_JUMP`] ahead answers
	///   [`VpnError::CounterTooFar`].
	pub fn peek(&self, counter: u64, epoch: u32) -> Result<(), VpnError> {
		if epoch < self.state.epoch {
			return Err(VpnError::StaleEpoch);
		}
		if epoch > self.state.epoch {
			if epoch - self.state.epoch > 1 {
				return Err(VpnError::EpochJump);
			}
			if counter > MAX_COUNTER_JUMP {
				return Err(VpnError::CounterTooFar);
			}
			return Ok(());
		}
		if !self.state.seen {
			return Ok(());
		}
		if counter > self.state.highest {
			if counter - self.state.highest > MAX_COUNTER_JUMP {
				return Err(VpnError::CounterTooFar);
			}
			return Ok(());
		}
		let age = self.state.highest - counter;
		if age >= REPLAY_WINDOW {
			return Err(VpnError::Replay);
		}
		if self.state.bitmap & (1u64 << age) != 0 {
			return Err(VpnError::Replay);
		}
		Ok(())
	}

	/// Commit a counter that [`ReplayWindow::peek`] accepted. Must only be called
	/// after the frame authenticated; commit refuses a value peek would refuse.
	pub fn commit(&mut self, counter: u64, epoch: u32) -> Result<(), VpnError> {
		self.peek(counter, epoch)?;
		if epoch > self.state.epoch {
			self.state = WindowState { epoch, highest: counter, bitmap: 1, seen: true };
			return Ok(());
		}
		if !self.state.seen {
			self.state.highest = counter;
			self.state.bitmap = 1;
			self.state.seen = true;
			return Ok(());
		}
		if counter > self.state.highest {
			let jump = counter - self.state.highest;
			if jump >= REPLAY_WINDOW {
				self.state.bitmap = 1;
			} else {
				self.state.bitmap = (self.state.bitmap << jump) | 1;
			}
			self.state.highest = counter;
			return Ok(());
		}
		let age = self.state.highest - counter;
		self.state.bitmap |= 1u64 << age;
		Ok(())
	}

	/// Accept an **already authenticated** counter under `epoch` (peek then
	/// commit). A caller that still has to open the frame must call
	/// [`ReplayWindow::peek`], open, and then [`ReplayWindow::commit`], never this.
	pub fn check_and_advance(&mut self, counter: u64, epoch: u32) -> Result<(), VpnError> {
		self.peek(counter, epoch)?;
		self.commit(counter, epoch)
	}
}

// ---------------------------------------------------------------------------
// Capability grants
// ---------------------------------------------------------------------------

/// An IPv4 prefix (`network`, `prefix_len`) a peer is allowed to route.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Prefix {
	/// The masked network address.
	pub network: u32,
	/// Prefix length 0..=32.
	pub prefix_len: u8,
}

impl Prefix {
	/// Build a prefix, masking `network` to `prefix_len` bits. A prefix length
	/// over 32 is refused.
	pub fn new(network: u32, prefix_len: u8) -> Result<Self, VpnError> {
		if prefix_len > 32 {
			return Err(VpnError::BadPrefix);
		}
		Ok(Prefix { network: network & Self::mask(prefix_len), prefix_len })
	}

	/// The bit mask for a prefix length (0 for 0, so `!0u32 << 32` is avoided).
	pub fn mask(prefix_len: u8) -> u32 {
		if prefix_len == 0 {
			0
		} else if prefix_len >= 32 {
			u32::MAX
		} else {
			!(0xFFFF_FFFFu32 >> prefix_len)
		}
	}

	/// Whether `addr` falls inside this prefix.
	pub fn contains(&self, addr: u32) -> bool {
		addr & Self::mask(self.prefix_len) == self.network
	}
}

/// A bounded per-peer capability grant.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PeerGrant {
	prefixes: [Prefix; MAX_PREFIXES],
	count: usize,
	allow_exit: bool,
}

impl PeerGrant {
	/// An empty grant: no prefixes, not an exit node.
	pub fn new() -> Self {
		PeerGrant { prefixes: [Prefix { network: 0, prefix_len: 0 }; MAX_PREFIXES], count: 0, allow_exit: false }
	}

	/// Allow this peer to be an exit node (the default route through it).
	pub fn set_exit(&mut self, allow: bool) {
		self.allow_exit = allow;
	}

	/// Whether this peer may be an exit node.
	pub fn allow_exit(&self) -> bool {
		self.allow_exit
	}

	/// Add a prefix to the grant. A full grant refuses with [`VpnError::Full`].
	pub fn add_prefix(&mut self, prefix: Prefix) -> Result<(), VpnError> {
		if self.count >= MAX_PREFIXES {
			return Err(VpnError::Full);
		}
		self.prefixes[self.count] = prefix;
		self.count += 1;
		Ok(())
	}

	/// Number of prefixes in the grant.
	pub fn len(&self) -> usize {
		self.count
	}

	/// Whether the grant is empty (no prefixes).
	pub fn is_empty(&self) -> bool {
		self.count == 0
	}

	/// The prefixes in insertion order.
	pub fn prefixes(&self) -> &[Prefix] {
		&self.prefixes[..self.count]
	}

	/// The longest prefix in the grant covering `dest`, if any.
	pub fn lookup(&self, dest: u32) -> Option<&Prefix> {
		let mut best: Option<&Prefix> = None;
		let mut i = 0;
		while i < self.count {
			let prefix = &self.prefixes[i];
			if prefix.contains(dest) {
				match best {
					None => best = Some(prefix),
					Some(current) if prefix.prefix_len > current.prefix_len => best = Some(prefix),
					Some(_) => {}
				}
			}
			i += 1;
		}
		best
	}

	/// Whether this peer may route `dest`. When `is_default_route` is true the
	/// grant must name the peer as an exit node; otherwise some prefix in the
	/// grant must cover `dest`.
	pub fn can_route(&self, dest: u32, is_default_route: bool) -> bool {
		if is_default_route {
			return self.allow_exit;
		}
		self.lookup(dest).is_some()
	}
}

impl Default for PeerGrant {
	fn default() -> Self {
		PeerGrant::new()
	}
}

// ---------------------------------------------------------------------------
// Peer table
// ---------------------------------------------------------------------------

/// One peer: its identity, its grant and its replay window.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PeerEntry {
	/// The peer id.
	pub peer: PeerId,
	/// The capability grant the roster gave this peer.
	pub grant: PeerGrant,
	/// The replay window for this peer's session.
	pub replay: ReplayWindow,
}

/// A bounded table of peers (at most [`MAX_PEERS`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PeerTable {
	entries: [PeerEntry; MAX_PEERS],
	count: usize,
}

impl PeerTable {
	/// An empty table.
	pub fn new() -> Self {
		let empty = PeerEntry {
			peer: [0u8; PEER_ID_LEN],
			grant: PeerGrant::new(),
			replay: ReplayWindow::new(0),
		};
		PeerTable { entries: [empty; MAX_PEERS], count: 0 }
	}

	/// Number of peers in the table.
	pub fn len(&self) -> usize {
		self.count
	}

	/// Whether the table has no peers.
	pub fn is_empty(&self) -> bool {
		self.count == 0
	}

	/// Add a peer with `grant` and its starting `epoch`. A zero peer id is
	/// refused ([`VpnError::BadPeer`]), a second row for the same peer is
	/// refused ([`VpnError::BadPeer`]), and a full table refuses with
	/// [`VpnError::Full`].
	pub fn insert(&mut self, peer: PeerId, grant: PeerGrant, epoch: u32) -> Result<(), VpnError> {
		if peer.iter().all(|b| *b == 0) {
			return Err(VpnError::BadPeer);
		}
		let mut i = 0;
		while i < self.count {
			if self.entries[i].peer == peer {
				return Err(VpnError::BadPeer);
			}
			i += 1;
		}
		if self.count >= MAX_PEERS {
			return Err(VpnError::Full);
		}
		self.entries[self.count] =
			PeerEntry { peer, grant, replay: ReplayWindow::new(epoch) };
		self.count += 1;
		Ok(())
	}

	/// Look a peer up by id.
	pub fn get(&self, peer: &PeerId) -> Option<&PeerEntry> {
		let mut i = 0;
		while i < self.count {
			if &self.entries[i].peer == peer {
				return Some(&self.entries[i]);
			}
			i += 1;
		}
		None
	}

	/// Look a peer up by id, mutably.
	pub fn get_mut(&mut self, peer: &PeerId) -> Option<&mut PeerEntry> {
		let mut i = 0;
		while i < self.count {
			if &self.entries[i].peer == peer {
				return Some(&mut self.entries[i]);
			}
			i += 1;
		}
		None
	}

	/// Accept a data packet header for `peer`: check the peer is known, run
	/// its replay window and then check the grant against `dest`.
	///
	/// The order matters: replay is checked before the route so a replayed
	/// packet cannot be used to probe a grant, and a refused route answers
	/// [`VpnError::CapabilityDenied`] after the counter was consumed (a replay
	/// of the refused packet is refused as a replay).
	/// Check a data packet header for `peer` **without changing any state**: the
	/// peer must be known, the replay window must accept `(counter, epoch)` and
	/// the grant must cover `dest`. Prefer [`PeerTable::accept_authenticated`],
	/// which does the AEAD open between the check and the commit.
	pub fn precheck(&self, peer: &PeerId, header: &DataHeader, dest: u32, is_default_route: bool) -> Result<(), VpnError> {
		let entry = self.get(peer).ok_or(VpnError::UnknownPeer)?;
		entry.replay.peek(header.counter, header.key_epoch)?;
		if !entry.grant.can_route(dest, is_default_route) {
			return Err(VpnError::CapabilityDenied);
		}
		Ok(())
	}

	/// Accept a frame for `peer`: pre-check **without changing state**, open the
	/// sealed payload through `suite` (the header is the AAD), then commit the
	/// replay window and check the grant. A forged frame that fails
	/// authentication changes nothing — no counter moves, no epoch is installed —
	/// and answers the suite's refusal.
	pub fn accept_authenticated(
		&mut self,
		peer: &PeerId,
		header: &DataHeader,
		sealed: &[u8],
		out: &mut [u8],
		dest: u32,
		is_default_route: bool,
		suite: &dyn CryptoSuite,
	) -> Result<usize, VpnError> {
		let entry = self.get_mut(peer).ok_or(VpnError::UnknownPeer)?;
		if suite.alg_id() != header.cipher_alg {
			return Err(VpnError::BadAlg);
		}
		entry.replay.peek(header.counter, header.key_epoch)?;
		let n = suite.open(header, sealed, out)?;
		entry.replay.commit(header.counter, header.key_epoch)?;
		if !entry.grant.can_route(dest, is_default_route) {
			return Err(VpnError::CapabilityDenied);
		}
		Ok(n)
	}

	/// Accept a header that is **already authenticated** (a caller that opened
	/// the frame itself): commit the replay window and check the grant.
	pub fn accept(&mut self, peer: &PeerId, header: &DataHeader, dest: u32, is_default_route: bool) -> Result<(), VpnError> {
		let entry = self.get_mut(peer).ok_or(VpnError::UnknownPeer)?;
		entry.replay.peek(header.counter, header.key_epoch)?;
		entry.replay.commit(header.counter, header.key_epoch)?;
		if !entry.grant.can_route(dest, is_default_route) {
			return Err(VpnError::CapabilityDenied);
		}
		Ok(())
	}

	/// Iterate the peers in insertion order.
	pub fn iter(&self) -> core::slice::Iter<'_, PeerEntry> {
		self.entries[..self.count].iter()
	}
}

impl Default for PeerTable {
	fn default() -> Self {
		PeerTable::new()
	}
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
	use super::*;

	fn peer(byte: u8) -> PeerId {
		[byte; PEER_ID_LEN]
	}

	fn sample_header(counter: u64) -> DataHeader {
		DataHeader::new(ALG_AES256_GCM, 7, peer(1), counter, 4)
	}

	// A deterministic test double for the AEAD seam. This is not cryptography:
	// it XORs and tags with the header checksum so the framing round trip and
	// the refusal paths can be tested without a cipher.
	struct XorSuite;

	impl CryptoSuite for XorSuite {
		fn alg_id(&self) -> u8 {
			ALG_AES256_GCM
		}

		fn seal(&self, header: &DataHeader, plaintext: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
			let mut aad = [0u8; DATA_HEADER_LEN];
			let n = header.aad(&mut aad)?;
			let key = checksum32(&aad[..n]) as u8;
			let need = plaintext.len() + TAG_LEN;
			if out.len() < need {
				return Err(VpnError::BufferTooSmall);
			}
			for (i, byte) in plaintext.iter().enumerate() {
				out[i] = byte ^ key;
			}
			// The tag binds the AAD key as well as the ciphertext, so a header
			// field flip (a cipher-id downgrade) fails the tag check.
			let sum = checksum32(&out[..plaintext.len()]) ^ checksum32(&aad[..n]);
			let sum = sum.to_be_bytes();
			let mut tag = [0u8; TAG_LEN];
			for (i, slot) in tag.iter_mut().enumerate() {
				*slot = sum[i % 4];
			}
			out[plaintext.len()..need].copy_from_slice(&tag);
			Ok(need)
		}

		fn open(&self, header: &DataHeader, sealed: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
			if sealed.len() < TAG_LEN {
				return Err(VpnError::Truncated);
			}
			let body = sealed.len() - TAG_LEN;
			let mut aad = [0u8; DATA_HEADER_LEN];
			let n = header.aad(&mut aad)?;
			let key = checksum32(&aad[..n]) as u8;
			let sum = (checksum32(&sealed[..body]) ^ checksum32(&aad[..n])).to_be_bytes();
			let mut want = [0u8; TAG_LEN];
			for (i, slot) in want.iter_mut().enumerate() {
				*slot = sum[i % 4];
			}
			if sealed[body..] != want {
				return Err(VpnError::BadChecksum);
			}
			if out.len() < body {
				return Err(VpnError::BufferTooSmall);
			}
			for i in 0..body {
				out[i] = sealed[i] ^ key;
			}
			Ok(body)
		}
	}

	#[test]
	fn data_packet_round_trip() {
		let header = sample_header(42);
		let payload = b"hello house";
		let mut buf = [0u8; MAX_DATA_PACKET_LEN];
		let n = build_data_packet(&header, payload, &mut buf).expect("build");
		assert_eq!(n, DATA_HEADER_LEN + payload.len());
		let (parsed, body) = parse_data_packet(&buf[..n]).expect("parse");
		assert_eq!(parsed.counter, 42);
		assert_eq!(parsed.peer, peer(1));
		assert_eq!(parsed.cipher_alg, ALG_AES256_GCM);
		assert_eq!(parsed.key_epoch, 7);
		assert_eq!(parsed.payload_len as usize, payload.len());
		assert_eq!(body, payload);
	}

	#[test]
	fn data_packet_refuses_bad_magic() {
		let header = sample_header(1);
		let mut buf = [0u8; 128];
		let n = build_data_packet(&header, b"x", &mut buf).expect("build");
		buf[0] = b'X';
		assert_eq!(parse_data_packet(&buf[..n]).unwrap_err(), VpnError::BadMagic);
	}

	#[test]
	fn data_packet_refuses_bad_version() {
		let header = sample_header(1);
		let mut buf = [0u8; 128];
		let n = build_data_packet(&header, b"x", &mut buf).expect("build");
		buf[8] = 9;
		assert_eq!(parse_data_packet(&buf[..n]).unwrap_err(), VpnError::BadVersion);
	}

	#[test]
	fn data_packet_refuses_bad_alg_and_bad_alg_flip() {
		let header = sample_header(1);
		let mut buf = [0u8; 128];
		let n = build_data_packet(&header, b"x", &mut buf).expect("build");
		buf[9] = 99;
		assert_eq!(parse_data_packet(&buf[..n]).unwrap_err(), VpnError::BadAlg);
		// Flipping to a supported cipher is a checksum refusal: the header is
		// fully authenticated, so a downgrade cannot be silent.
		buf[9] = ALG_CHACHA20_POLY1305;
		assert_eq!(parse_data_packet(&buf[..n]).unwrap_err(), VpnError::BadChecksum);
	}

	#[test]
	fn data_packet_refuses_bad_checksum_and_truncation_and_trailing() {
		let header = sample_header(1);
		let mut buf = [0u8; 128];
		let n = build_data_packet(&header, b"abcd", &mut buf).expect("build");
		let mut corrupt = buf;
		corrupt[DATA_HEADER_LEN] ^= 0xFF;
		// A payload change is invisible to the header checksum; the header is.
		corrupt[20] ^= 0x01;
		assert_eq!(parse_data_packet(&corrupt[..n]).unwrap_err(), VpnError::BadChecksum);
		assert_eq!(parse_data_packet(&buf[..n - 1]).unwrap_err(), VpnError::Truncated);
		let mut extra = [0u8; 128];
		let m = build_data_packet(&header, b"abcd", &mut extra).expect("build");
		assert_eq!(parse_data_packet(&extra[..m + 1]).unwrap_err(), VpnError::Oversize);
	}

	#[test]
	fn data_packet_refuses_oversize_payload_and_small_buffer() {
		let header = sample_header(1);
		let big = [0u8; MAX_PAYLOAD + 1];
		let mut out = [0u8; MAX_DATA_PACKET_LEN + 8];
		assert_eq!(build_data_packet(&header, &big, &mut out).unwrap_err(), VpnError::Oversize);
		let mut small = [0u8; 4];
		assert_eq!(build_data_packet(&header, b"x", &mut small).unwrap_err(), VpnError::BufferTooSmall);
	}

	#[test]
	fn data_header_refuses_zero_peer_and_round_trips_aad() {
		let mut header = sample_header(1);
		header.peer = [0u8; PEER_ID_LEN];
		let mut out = [0u8; DATA_HEADER_LEN];
		assert_eq!(header.encode(&mut out).unwrap_err(), VpnError::BadPeer);

		let good = sample_header(9);
		let mut aad = [0u8; DATA_HEADER_LEN];
		let n = good.aad(&mut aad).expect("aad");
		assert_eq!(n, DATA_HEADER_LEN - HEADER_CHECKSUM_LEN);
		assert_eq!(&aad[..8], &MAGIC);
		assert_eq!(aad[9], ALG_AES256_GCM);
	}

	#[test]
	fn handshake_packet_round_trip() {
		let header = HandshakeHeader::new(
			HandshakeType::Initiation,
			ALG_X25519_MLKEM768,
			ALG_ED25519_MLDSA65,
			ALG_CHACHA20_POLY1305,
			peer(1),
			peer(2),
			[0x5A; HANDSHAKE_NONCE_LEN],
			3,
			0,
		);
		let payload = [0xABu8; 1100];
		let mut buf = [0u8; MAX_HANDSHAKE_PACKET_LEN];
		let n = build_handshake_packet(&header, &payload, &mut buf).expect("build");
		assert_eq!(n, HANDSHAKE_HEADER_LEN + payload.len());
		assert!(n > HANDSHAKE_HEADER_LEN + 1024, "sized for a hybrid payload");
		let (parsed, body) = parse_handshake_packet(&buf[..n]).expect("parse");
		assert_eq!(parsed.kind, HandshakeType::Initiation);
		assert_eq!(parsed.kem_alg, ALG_X25519_MLKEM768);
		assert_eq!(parsed.sig_alg, ALG_ED25519_MLDSA65);
		assert_eq!(parsed.sender, peer(1));
		assert_eq!(parsed.receiver, peer(2));
		assert_eq!(parsed.nonce, [0x5A; HANDSHAKE_NONCE_LEN]);
		assert_eq!(parsed.key_epoch, 3);
		assert_eq!(body.len(), payload.len());
	}

	#[test]
	fn handshake_refuses_bad_type_flags_alg_and_checksum() {
		let header = HandshakeHeader::new(
			HandshakeType::Response,
			ALG_X25519_MLKEM768,
			ALG_ED25519,
			ALG_AES256_GCM,
			peer(1),
			peer(2),
			[1; HANDSHAKE_NONCE_LEN],
			1,
			0,
		);
		let mut buf = [0u8; MAX_HANDSHAKE_PACKET_LEN];
		let n = build_handshake_packet(&header, b"abc", &mut buf).expect("build");

		let mut bad_type = buf;
		bad_type[9] = 9;
		assert_eq!(parse_handshake_packet(&bad_type[..n]).unwrap_err(), VpnError::BadHandshakeType);

		let mut bad_flags = buf;
		bad_flags[15] = 1;
		assert_eq!(parse_handshake_packet(&bad_flags[..n]).unwrap_err(), VpnError::BadFlags);

		let mut bad_kem = buf;
		bad_kem[10] = 0;
		bad_kem[11] = 42;
		assert_eq!(parse_handshake_packet(&bad_kem[..n]).unwrap_err(), VpnError::BadAlg);

		let mut bad_sig = buf;
		bad_sig[12] = 0;
		bad_sig[13] = 77;
		assert_eq!(parse_handshake_packet(&bad_sig[..n]).unwrap_err(), VpnError::BadAlg);

		let mut bad_sum = buf;
		bad_sum[20] ^= 0x80;
		assert_eq!(parse_handshake_packet(&bad_sum[..n]).unwrap_err(), VpnError::BadChecksum);
	}

	#[test]
	fn handshake_refuses_oversize_payload_and_zero_peer() {
		let header = HandshakeHeader::new(
			HandshakeType::Cookie,
			ALG_X25519_MLKEM768,
			ALG_ED25519,
			ALG_AES256_GCM,
			peer(1),
			peer(2),
			[2; HANDSHAKE_NONCE_LEN],
			1,
			0,
		);
		let big = [0u8; MAX_HANDSHAKE_PAYLOAD + 1];
		let mut out = [0u8; MAX_HANDSHAKE_PACKET_LEN + 8];
		assert_eq!(build_handshake_packet(&header, &big, &mut out).unwrap_err(), VpnError::Oversize);

		let mut zero = header;
		zero.receiver = [0u8; PEER_ID_LEN];
		let mut small = [0u8; HANDSHAKE_HEADER_LEN];
		assert_eq!(zero.encode(&mut small).unwrap_err(), VpnError::BadPeer);

		let mut aad = [0u8; HANDSHAKE_HEADER_LEN];
		let n = header.transcript_prefix(&mut aad).expect("prefix");
		assert_eq!(n, HANDSHAKE_HEADER_LEN - HEADER_CHECKSUM_LEN);
	}

	#[test]
	fn aead_seam_round_trip_and_downgrade_refusal() {
		let suite = XorSuite;
		assert_eq!(suite.alg_id(), ALG_AES256_GCM);
		let header = sample_header(5);
		let plaintext = b"house packet";
		let mut sealed = [0u8; 128];
		let n = suite.seal(&header, plaintext, &mut sealed).expect("seal");
		let mut opened = [0u8; 128];
		let m = suite.open(&header, &sealed[..n], &mut opened).expect("open");
		assert_eq!(&opened[..m], plaintext);

		// The header is the AAD: flipping the cipher id changes the key and the
		// tag no longer verifies, so a downgrade fails instead of succeeding.
		let mut downgraded = header;
		downgraded.cipher_alg = ALG_CHACHA20_POLY1305;
		assert_eq!(suite.open(&downgraded, &sealed[..n], &mut opened).unwrap_err(), VpnError::BadChecksum);
	}

	#[test]
	fn replay_window_accepts_once_and_refuses_replay() {
		let mut window = ReplayWindow::new(4);
		assert!(window.check_and_advance(0, 4).is_ok());
		assert!(window.check_and_advance(1, 4).is_ok());
		assert!(window.check_and_advance(2, 4).is_ok());
		assert_eq!(window.check_and_advance(1, 4).unwrap_err(), VpnError::Replay);
		assert_eq!(window.check_and_advance(0, 4).unwrap_err(), VpnError::Replay);
		assert_eq!(window.highest(), Some(2));
	}

	#[test]
	fn replay_window_accepts_out_of_order_and_drops_old() {
		let mut window = ReplayWindow::new(1);
		assert!(window.check_and_advance(100, 1).is_ok());
		assert!(window.check_and_advance(90, 1).is_ok());
		assert!(window.check_and_advance(63, 1).is_ok());
		// 36 is 64 behind 100: outside the window.
		assert_eq!(window.check_and_advance(36, 1).unwrap_err(), VpnError::Replay);
		// 37 is 63 behind: inside and unseen.
		assert!(window.check_and_advance(37, 1).is_ok());
		assert_eq!(window.check_and_advance(37, 1).unwrap_err(), VpnError::Replay);
	}

	#[test]
	fn replay_window_refuses_stale_epoch_and_impossible_jump() {
		let mut window = ReplayWindow::new(2);
		assert!(window.check_and_advance(0, 2).is_ok());
		assert_eq!(window.check_and_advance(0, 1).unwrap_err(), VpnError::StaleEpoch);
		// A newer epoch resets the window.
		assert!(window.check_and_advance(5, 3).is_ok());
		assert_eq!(window.epoch(), 3);
		assert_eq!(window.highest(), Some(5));
		// A jump past MAX_COUNTER_JUMP is refused and does not move the window.
		assert_eq!(window.check_and_advance(5 + MAX_COUNTER_JUMP + 1, 3).unwrap_err(), VpnError::CounterTooFar);
		assert_eq!(window.highest(), Some(5));
		// A large jump inside the bound resets the bitmap but is accepted.
		assert!(window.check_and_advance(5 + MAX_COUNTER_JUMP, 3).is_ok());
		assert_eq!(window.highest(), Some(5 + MAX_COUNTER_JUMP));
		assert!(window.check_and_advance(5 + MAX_COUNTER_JUMP - 1, 3).is_ok());
	}

	#[test]
	fn grant_longest_prefix_and_exit() {
		let mut grant = PeerGrant::new();
		assert!(grant.is_empty());
		assert!(!grant.can_route(0x0A00_0001, false));
		grant.add_prefix(Prefix::new(0x0A00_0000, 8).expect("prefix")).expect("add");
		grant.add_prefix(Prefix::new(0x0A01_0000, 16).expect("prefix")).expect("add");
		assert_eq!(grant.len(), 2);
		assert_eq!(grant.lookup(0x0A01_0203).map(|p| p.prefix_len), Some(16));
		assert_eq!(grant.lookup(0x0A02_0203).map(|p| p.prefix_len), Some(8));
		assert!(grant.can_route(0x0A01_0203, false));
		assert!(!grant.can_route(0x0B00_0001, false));
		// Not an exit node until the grant says so.
		assert!(!grant.can_route(0, true));
		grant.set_exit(true);
		assert!(grant.can_route(0, true));
		assert!(grant.allow_exit());
	}

	#[test]
	fn grant_refuses_bad_prefix_and_full() {
		assert_eq!(Prefix::new(0x0A00_0000, 33).unwrap_err(), VpnError::BadPrefix);
		// The network address is masked to the prefix length.
		let masked = Prefix::new(0x0A01_0203, 16).expect("prefix");
		assert_eq!(masked.network, 0x0A01_0000);
		assert!(Prefix::new(0, 0).expect("default").contains(0xFFFF_FFFF));

		let mut grant = PeerGrant::new();
		for i in 0..MAX_PREFIXES {
			grant.add_prefix(Prefix::new(0x0A00_0000 + ((i as u32) << 8), 24).expect("prefix")).expect("add");
		}
		assert_eq!(grant.add_prefix(Prefix::new(1, 32).expect("prefix")).unwrap_err(), VpnError::Full);
	}

	#[test]
	fn peer_table_insert_lookup_and_refusals() {
		let mut table = PeerTable::new();
		assert!(table.is_empty());
		let mut grant = PeerGrant::new();
		grant.add_prefix(Prefix::new(0x0A00_0000, 24).expect("prefix")).expect("add");
		table.insert(peer(1), grant, 1).expect("insert");
		assert_eq!(table.len(), 1);
		assert!(table.get(&peer(1)).is_some());
		assert!(table.get(&peer(2)).is_none());
		// A zero peer and a duplicate peer are both refused.
		assert_eq!(table.insert([0u8; PEER_ID_LEN], grant, 1).unwrap_err(), VpnError::BadPeer);
		assert_eq!(table.insert(peer(1), grant, 1).unwrap_err(), VpnError::BadPeer);
		for i in 2..=MAX_PEERS {
			table.insert(peer(i as u8), grant, 1).expect("insert");
		}
		assert_eq!(table.len(), MAX_PEERS);
		assert_eq!(table.insert(peer(99), grant, 1).unwrap_err(), VpnError::Full);
		assert_eq!(table.iter().count(), MAX_PEERS);
	}

	#[test]
	fn peer_table_accept_checks_replay_then_grant() {
		let mut table = PeerTable::new();
		let mut grant = PeerGrant::new();
		grant.add_prefix(Prefix::new(0x0A00_0000, 24).expect("prefix")).expect("add");
		table.insert(peer(1), grant, 1).expect("insert");

		let inside = DataHeader::new(ALG_AES256_GCM, 1, peer(1), 10, 0);
		assert!(table.accept(&peer(1), &inside, 0x0A00_0002, false).is_ok());
		// The same counter is a replay now.
		assert_eq!(table.accept(&peer(1), &inside, 0x0A00_0002, false).unwrap_err(), VpnError::Replay);

		// An unknown peer is refused before anything else.
		let unknown = DataHeader::new(ALG_AES256_GCM, 1, peer(2), 1, 0);
		assert_eq!(table.accept(&peer(2), &unknown, 0x0A00_0002, false).unwrap_err(), VpnError::UnknownPeer);

		// Outside the grant: refused, and the counter was consumed so a retry
		// of the same packet is a replay.
		let outside = DataHeader::new(ALG_AES256_GCM, 1, peer(1), 11, 0);
		assert_eq!(table.accept(&peer(1), &outside, 0x0B00_0001, false).unwrap_err(), VpnError::CapabilityDenied);
		assert_eq!(table.accept(&peer(1), &outside, 0x0B00_0001, false).unwrap_err(), VpnError::Replay);

		// A default route needs the exit grant.
		let exit_packet = DataHeader::new(ALG_AES256_GCM, 1, peer(1), 12, 0);
		assert_eq!(table.accept(&peer(1), &exit_packet, 0, true).unwrap_err(), VpnError::CapabilityDenied);
		table.get_mut(&peer(1)).expect("peer").grant.set_exit(true);
		let exit_packet2 = DataHeader::new(ALG_AES256_GCM, 1, peer(1), 13, 0);
		assert!(table.accept(&peer(1), &exit_packet2, 0, true).is_ok());
	}

	#[test]
	fn checksum_is_fnv1a_32() {
		// The FNV-1a 32 test vector for the empty input and for "a".
		assert_eq!(checksum32(b""), 0x811c_9dc5);
		assert_eq!(checksum32(b"a"), 0xe40c_292c);
	}

	#[test]
	fn peak_moves_nothing_and_commit_after_authentication() {
		let mut window = ReplayWindow::new(2);
		assert!(window.peek(5, 2).is_ok());
		assert_eq!(window.highest(), None, "peek does not mutate the window");
		assert!(window.commit(5, 2).is_ok());
		assert_eq!(window.highest(), Some(5));
		// A peek of a replayed counter is refused and so is its commit.
		assert_eq!(window.peek(5, 2).unwrap_err(), VpnError::Replay);
		assert_eq!(window.commit(5, 2).unwrap_err(), VpnError::Replay);
	}

	#[test]
	fn epoch_step_is_bounded() {
		let mut window = ReplayWindow::new(3);
		assert!(window.check_and_advance(0, 3).is_ok());
		// The next epoch is accepted...
		assert!(window.peek(0, 4).is_ok());
		assert!(window.commit(1, 4).is_ok());
		assert_eq!(window.epoch(), 4);
		// ...but a two-step jump is refused and leaves the epoch alone.
		assert_eq!(window.peek(0, 6).unwrap_err(), VpnError::EpochJump);
		assert_eq!(window.epoch(), 4);
		// A counter jump past the bound is refused under a new epoch too.
		assert_eq!(window.peek(MAX_COUNTER_JUMP + 1, 5).unwrap_err(), VpnError::CounterTooFar);
		assert_eq!(window.epoch(), 4);
	}

	#[test]
	fn forged_frame_changes_nothing() {
		let suite = XorSuite;
		let mut table = PeerTable::new();
		let mut grant = PeerGrant::new();
		grant.add_prefix(Prefix::new(0x0A00_0000, 24).expect("prefix")).expect("add");
		table.insert(peer(1), grant, 1).expect("insert");
		let before = *table.get(&peer(1)).expect("peer");

		// A forged frame claiming an epoch two steps ahead: refused before any
		// state moves.
		let forged = DataHeader::new(ALG_AES256_GCM, 9, peer(1), 50, 4);
		let mut sealed = [0u8; 128];
		let n = suite.seal(&forged, b"abcd", &mut sealed).expect("seal");
		let mut out = [0u8; 128];
		assert_eq!(
			table.accept_authenticated(&peer(1), &forged, &sealed[..n], &mut out, 0x0A00_0002, false, &suite).unwrap_err(),
			VpnError::EpochJump
		);
		assert_eq!(*table.get(&peer(1)).expect("peer"), before, "a refused epoch jump changes nothing");

		// A tampered frame at the installed epoch: the AEAD open fails and the
		// replay window is untouched, so the genuine packet still wins.
		let genuine = DataHeader::new(ALG_AES256_GCM, 1, peer(1), 50, 4);
		let n = suite.seal(&genuine, b"abcd", &mut sealed).expect("seal");
		let mut tampered = sealed;
		tampered[0] ^= 0xFF;
		assert_eq!(
			table.accept_authenticated(&peer(1), &genuine, &tampered[..n], &mut out, 0x0A00_0002, false, &suite).unwrap_err(),
			VpnError::BadChecksum
		);
		assert_eq!(*table.get(&peer(1)).expect("peer"), before, "a forged frame changes nothing");

		let n = suite.seal(&genuine, b"abcd", &mut sealed).expect("seal");
		let m = table
			.accept_authenticated(&peer(1), &genuine, &sealed[..n], &mut out, 0x0A00_0002, false, &suite)
			.expect("accept");
		assert_eq!(&out[..m], b"abcd");
		// The same frame again is a replay.
		assert_eq!(
			table.accept_authenticated(&peer(1), &genuine, &sealed[..n], &mut out, 0x0A00_0002, false, &suite).unwrap_err(),
			VpnError::Replay
		);
	}
}
