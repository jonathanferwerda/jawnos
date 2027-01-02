//! Bridge between the L3 VPN interface's [`PacketCrypto`](crate::PacketCrypto)
//! seam and the house VPN protocol crate's [`j_vpn::CryptoSuite`] (job
//! 00001351, `docs/j-kernel.md` "Parallel slice — L3 VPN interface (kernel)").
//!
//! `j-vpn` landed after the L3 interface was designed, so the interface carried
//! its own `PacketCrypto` seam `(algorithm, key, counter, aad, data, out)`.
//! The two seams are bridged both ways over the house protocol's reference
//! header (`j_vpn::DataHeader`, the 60-byte `JVPN0001` packet header with the
//! crypto-profile algorithm id, key epoch, peer id, counter and payload
//! length):
//!
//! * [`SeamSuite`] implements `j_vpn::CryptoSuite` over any [`crate::PacketCrypto`]
//!   seam: it takes a `j_vpn::DataHeader`, checks its version, algorithm id
//!   (against the crypto profile registry, [`j_vpn::cipher_alg_supported`]),
//!   key epoch and peer, builds the header AAD (`DataHeader::aad`) and seals
//!   or opens through the seam. This is the shape
//!   `j_vpn::PeerTable::accept_authenticated` expects, so the j-vpn reference
//!   flow (two-phase replay `peek`/`commit`, `MAX_COUNTER_JUMP`, grant check
//!   after the tag) can drive the kernel seam.
//! * [`SuiteCrypto`] implements the L3 [`crate::PacketCrypto`] seam over any
//!   `j_vpn::CryptoSuite`: it builds a `j_vpn::DataHeader` whose fields carry
//!   the L3 header (cipher algorithm, key epoch extracted from the L3 AAD,
//!   counter, and the 28-byte L3 AAD placed in the 32-byte peer slot) so a
//!   real suite authenticates the whole L3 header through its own header AAD.
//!
//! No cipher lives here: the seams only pass bytes and the algorithm id is
//! checked against the protocol crate's registry. Every buffer is bounds
//! checked and a refusal is a typed [`j_vpn::VpnError`], never a panic.
use crate::{PacketCrypto, AAD_LEN, MAX_COUNTER_JUMP};
use j_vpn::{DataHeader, PeerId, VpnError};

/// The L3 header prefix bound as associated data (bytes `0..28` of the
/// 36-byte VPN wire header: magic, version, flags, algorithm, peer, epoch,
/// counter).
pub const L3_AAD_LEN: usize = AAD_LEN;

/// A `j_vpn::CryptoSuite` over the kernel's [`PacketCrypto`] seam with one
/// installed key slot (`algorithm`, `epoch`, `key`).
pub struct SeamSuite<'a, C: PacketCrypto> {
	seam: &'a C,
	key: &'a [u8; 32],
	algorithm: u8,
	epoch: u32,
}

impl<'a, C: PacketCrypto> SeamSuite<'a, C> {
	/// Build the suite for `algorithm`/`epoch` over `seam` and `key`. An
	/// algorithm id the crypto profile registry does not list is refused here
	/// (`BadAlg`), so a downgrade id never reaches the seam.
	pub fn new(seam: &'a C, key: &'a [u8; 32], algorithm: u8, epoch: u32) -> Result<Self, VpnError> {
		if !j_vpn::cipher_alg_supported(algorithm) || algorithm != j_vpn::ALG_AES256_GCM && algorithm != j_vpn::ALG_CHACHA20_POLY1305 {
			return Err(VpnError::BadAlg);
		}
		Ok(SeamSuite { seam, key, algorithm, epoch })
	}

	/// The key epoch this suite holds a key for.
	pub fn epoch(&self) -> u32 {
		self.epoch
	}

	fn check(&self, header: &DataHeader) -> Result<(), VpnError> {
		if header.version != j_vpn::VERSION {
			return Err(VpnError::BadVersion);
		}
		if header.cipher_alg != self.algorithm || !j_vpn::cipher_alg_supported(header.cipher_alg) {
			return Err(VpnError::BadAlg);
		}
		if header.key_epoch != self.epoch {
			return Err(VpnError::NoKey);
		}
		if header.is_zero_peer() {
			return Err(VpnError::BadPeer);
		}
		Ok(())
	}
}

impl<'a, C: PacketCrypto> j_vpn::CryptoSuite for SeamSuite<'a, C> {
	fn alg_id(&self) -> u8 {
		self.algorithm
	}

	fn seal(&self, header: &DataHeader, plaintext: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		self.check(header)?;
		let mut aad = [0u8; 64];
		let n = header.aad(&mut aad)?;
		self.seam
			.seal(header.cipher_alg, self.key, header.counter, &aad[..n], plaintext, out)
			.map_err(|_| VpnError::BadLength)
	}

	fn open(&self, header: &DataHeader, sealed: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		self.check(header)?;
		let mut aad = [0u8; 64];
		let n = header.aad(&mut aad)?;
		self.seam
			.open(header.cipher_alg, self.key, header.counter, &aad[..n], sealed, out)
			.map_err(|_| VpnError::BadChecksum)
	}
}

/// The L3 [`PacketCrypto`] seam over any `j_vpn::CryptoSuite`: the L3 header
/// (algorithm, epoch, counter and the 28-byte AAD) is carried in a
/// `j_vpn::DataHeader` so the suite authenticates it as its own header AAD.
pub struct SuiteCrypto<'a, S: j_vpn::CryptoSuite> {
	suite: &'a S,
}

impl<'a, S: j_vpn::CryptoSuite> SuiteCrypto<'a, S> {
	/// Wrap `suite` as the L3 seam.
	pub fn new(suite: &'a S) -> Self {
		SuiteCrypto { suite }
	}

	fn header_for(&self, algorithm: u8, counter: u64, aad: &[u8], payload_len: u16) -> Result<DataHeader, ()> {
		if aad.len() < L3_AAD_LEN {
			return Err(());
		}
		if !j_vpn::cipher_alg_supported(algorithm) || self.suite.alg_id() != algorithm {
			return Err(());
		}
		// The L3 header prefix (28 bytes) fills the 32-byte peer slot, so the
		// suite's own header AAD authenticates the whole L3 header.
		let mut peer: PeerId = [0u8; j_vpn::PEER_ID_LEN];
		peer[..L3_AAD_LEN].copy_from_slice(&aad[..L3_AAD_LEN]);
		// The epoch lives at bytes 16..20 of the L3 header (little-endian).
		let epoch = u32::from_le_bytes([aad[16], aad[17], aad[18], aad[19]]);
		Ok(DataHeader {
			version: j_vpn::VERSION,
			cipher_alg: algorithm,
			key_epoch: epoch,
			peer,
			counter,
			payload_len,
		})
	}
}

impl<'a, S: j_vpn::CryptoSuite> PacketCrypto for SuiteCrypto<'a, S> {
	fn seal(
		&self,
		algorithm: u8,
		_key: &[u8; 32],
		counter: u64,
		aad: &[u8],
		plaintext: &[u8],
		out: &mut [u8],
	) -> Result<usize, ()> {
		let sealed_len = plaintext.len().checked_add(j_vpn::TAG_LEN).ok_or(())?;
		let payload_len = u16::try_from(sealed_len).map_err(|_| ())?;
		let header = self.header_for(algorithm, counter, aad, payload_len)?;
		let n = self.suite.seal(&header, plaintext, out).map_err(|_| ())?;
		if n != sealed_len {
			return Err(());
		}
		Ok(n)
	}

	fn open(
		&self,
		algorithm: u8,
		_key: &[u8; 32],
		counter: u64,
		aad: &[u8],
		ciphertext: &[u8],
		out: &mut [u8],
	) -> Result<usize, ()> {
		let payload_len = u16::try_from(ciphertext.len()).map_err(|_| ())?;
		let header = self.header_for(algorithm, counter, aad, payload_len)?;
		self.suite.open(&header, ciphertext, out).map_err(|_| ())
	}
}

/// The reference counter-jump bound the bridge shares with `j-vpn`; a test
/// pins the two constants equal so a drift is caught at host-test time.
pub const BRIDGE_MAX_COUNTER_JUMP: u64 = MAX_COUNTER_JUMP;

#[cfg(test)]
mod tests {
	use super::*;
	use j_vpn::{CryptoSuite, PeerGrant, PeerTable, Prefix, ALG_CHACHA20_POLY1305, TAG_LEN};

	fn seam_tag(key: &[u8; 32], counter: u64, aad: &[u8], body: &[u8]) -> [u8; TAG_LEN] {
		let mut h = 0x811c_9dc5u32;
		for b in key
			.iter()
			.chain(counter.to_le_bytes().iter())
			.chain(aad.iter())
			.chain(body.iter())
		{
			h ^= *b as u32;
			h = h.wrapping_mul(0x0100_0193);
		}
		let mut tag = [0u8; TAG_LEN];
		for (i, slot) in tag.iter_mut().enumerate() {
			*slot = (h.wrapping_shr((i as u32 * 3) % 24) & 0xff) as u8 ^ (i as u8).wrapping_mul(37);
		}
		tag
	}

	/// A deterministic test seam (never a real cipher): XOR mask plus a
	/// checksum tag over key, counter, AAD and body.
	struct XorSeam;

	impl PacketCrypto for XorSeam {
		fn seal(
			&self,
			algorithm: u8,
			key: &[u8; 32],
			counter: u64,
			aad: &[u8],
			plaintext: &[u8],
			out: &mut [u8],
		) -> Result<usize, ()> {
			if algorithm == 0 || out.len() < plaintext.len() + TAG_LEN {
				return Err(());
			}
			let mask = key[0] ^ (counter as u8);
			for (i, b) in plaintext.iter().enumerate() {
				out[i] = b ^ mask;
			}
			let tag = seam_tag(key, counter, aad, &out[..plaintext.len()]);
			out[plaintext.len()..plaintext.len() + TAG_LEN].copy_from_slice(&tag);
			Ok(plaintext.len() + TAG_LEN)
		}

		fn open(
			&self,
			algorithm: u8,
			key: &[u8; 32],
			counter: u64,
			aad: &[u8],
			ciphertext: &[u8],
			out: &mut [u8],
		) -> Result<usize, ()> {
			if algorithm == 0 || ciphertext.len() < TAG_LEN {
				return Err(());
			}
			let body = &ciphertext[..ciphertext.len() - TAG_LEN];
			let tag = &ciphertext[ciphertext.len() - TAG_LEN..];
			if out.len() < body.len() || tag != seam_tag(key, counter, aad, body) {
				return Err(());
			}
			let mask = key[0] ^ (counter as u8);
			for (i, b) in body.iter().enumerate() {
				out[i] = b ^ mask;
			}
			Ok(body.len())
		}
	}

	/// A deterministic test `j_vpn::CryptoSuite` (never a real cipher).
	struct XorSuite {
		key: [u8; 32],
		epoch: u32,
		alg: u8,
	}

	impl XorSuite {
		fn new(alg: u8, epoch: u32, key: [u8; 32]) -> Self {
			XorSuite { key, epoch, alg }
		}

		fn check(&self, header: &DataHeader) -> Result<[u8; 64], VpnError> {
			if header.cipher_alg != self.alg {
				return Err(VpnError::BadAlg);
			}
			if header.key_epoch != self.epoch {
				return Err(VpnError::NoKey);
			}
			let mut aad = [0u8; 64];
			header.aad(&mut aad)?;
			Ok(aad)
		}

		fn tag(&self, aad: &[u8; 64], body: &[u8]) -> [u8; TAG_LEN] {
			let mut h = 0xcbf2_9ce4_8422_2325u64;
			for b in aad.iter().chain(body.iter()).chain(self.key.iter()) {
				h ^= *b as u64;
				h = h.wrapping_mul(0x0000_0100_0000_01b3);
			}
			let mut tag = [0u8; TAG_LEN];
			for (i, slot) in tag.iter_mut().enumerate() {
				*slot = h.wrapping_shr((i * 7) as u32) as u8;
			}
			tag
		}
	}

	impl CryptoSuite for XorSuite {
		fn alg_id(&self) -> u8 {
			self.alg
		}

		fn seal(&self, header: &DataHeader, plaintext: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
			let aad = self.check(header)?;
			let total = plaintext.len() + TAG_LEN;
			if out.len() < total {
				return Err(VpnError::BufferTooSmall);
			}
			let mask = self.key[0] ^ (header.counter as u8);
			for (i, b) in plaintext.iter().enumerate() {
				out[i] = b ^ mask;
			}
			let tag = self.tag(&aad, &out[..plaintext.len()]);
			out[plaintext.len()..total].copy_from_slice(&tag);
			Ok(total)
		}

		fn open(&self, header: &DataHeader, sealed: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
			let aad = self.check(header)?;
			if sealed.len() < TAG_LEN {
				return Err(VpnError::Truncated);
			}
			let body = &sealed[..sealed.len() - TAG_LEN];
			let tag = &sealed[sealed.len() - TAG_LEN..];
			if out.len() < body.len() {
				return Err(VpnError::BufferTooSmall);
			}
			if tag != self.tag(&aad, body).as_slice() {
				return Err(VpnError::BadChecksum);
			}
			let mask = self.key[0] ^ (header.counter as u8);
			for (i, b) in body.iter().enumerate() {
				out[i] = b ^ mask;
			}
			Ok(body.len())
		}
	}

	fn l3_aad(alg: u8, epoch: u32, counter: u64) -> [u8; L3_AAD_LEN] {
		let mut aad = [0u8; L3_AAD_LEN];
		aad[..8].copy_from_slice(b"JVPNL3\0\0");
		aad[8] = crate::VERSION;
		aad[10] = alg;
		aad[16..20].copy_from_slice(&epoch.to_le_bytes());
		aad[20..28].copy_from_slice(&counter.to_le_bytes());
		aad
	}

	#[test]
	fn seam_suite_implements_j_vpn_crypto_suite_round_trip_and_refusals() {
		let key = [0x5Au8; 32];
		let seam = XorSeam;
		let suite = SeamSuite::new(&seam, &key, ALG_CHACHA20_POLY1305, 5).unwrap();
		assert_eq!(suite.alg_id(), ALG_CHACHA20_POLY1305);
		assert_eq!(suite.epoch(), 5);
		let peer = [0x11u8; 32];
		let header = DataHeader::new(ALG_CHACHA20_POLY1305, 5, peer, 42, 0);
		let mut sealed = [0u8; 128];
		let n = suite.seal(&header, b"inner-ip-packet", &mut sealed).unwrap();
		assert_eq!(n, b"inner-ip-packet".len() + TAG_LEN);
		let mut out = [0u8; 128];
		let m = suite.open(&header, &sealed[..n], &mut out).unwrap();
		assert_eq!(&out[..m], b"inner-ip-packet");
		// A tampered byte fails the tag check.
		sealed[0] ^= 1;
		assert_eq!(suite.open(&header, &sealed[..n], &mut out), Err(VpnError::BadChecksum));
		// The algorithm id is checked against the profile registry and slot.
		let wrong_alg = DataHeader::new(j_vpn::ALG_AES256_GCM, 5, peer, 42, 0);
		assert_eq!(suite.seal(&wrong_alg, b"x", &mut sealed), Err(VpnError::BadAlg));
		// A stale key epoch has no key in this suite.
		let stale = DataHeader::new(ALG_CHACHA20_POLY1305, 4, peer, 42, 0);
		assert_eq!(suite.seal(&stale, b"x", &mut sealed), Err(VpnError::NoKey));
		// A zero peer id and a bad version are refused.
		let zero_peer = DataHeader::new(ALG_CHACHA20_POLY1305, 5, [0u8; 32], 42, 0);
		assert_eq!(suite.seal(&zero_peer, b"x", &mut sealed), Err(VpnError::BadPeer));
		assert!(matches!(SeamSuite::new(&seam, &key, 0, 5), Err(VpnError::BadAlg)));
		assert!(matches!(SeamSuite::new(&seam, &key, 9, 5), Err(VpnError::BadAlg)));
	}

	#[test]
	fn suite_crypto_implements_packet_crypto_over_a_j_vpn_suite() {
		let suite = XorSuite::new(ALG_CHACHA20_POLY1305, 5, [0x33u8; 32]);
		let crypto = SuiteCrypto::new(&suite);
		let aad = l3_aad(ALG_CHACHA20_POLY1305, 5, 42);
		let mut sealed = [0u8; 128];
		let n = crypto
			.seal(ALG_CHACHA20_POLY1305, &[0u8; 32], 42, &aad, b"l3-inner", &mut sealed)
			.unwrap();
		assert_eq!(n, b"l3-inner".len() + TAG_LEN);
		let mut out = [0u8; 128];
		let m = crypto
			.open(ALG_CHACHA20_POLY1305, &[0u8; 32], 42, &aad, &sealed[..n], &mut out)
			.unwrap();
		assert_eq!(&out[..m], b"l3-inner");
		// The suite's own algorithm id is enforced: a downgrade id is refused.
		assert!(crypto
			.seal(j_vpn::ALG_AES256_GCM, &[0u8; 32], 42, &aad, b"x", &mut sealed)
			.is_err());
		// The whole L3 header is authenticated through the suite's header AAD:
		// changing the peer field in the L3 AAD breaks the open.
		let mut changed = aad;
		changed[12] ^= 1;
		assert!(crypto
			.open(ALG_CHACHA20_POLY1305, &[0u8; 32], 42, &changed, &sealed[..n], &mut out)
			.is_err());
		// A short L3 AAD is refused.
		assert!(crypto
			.seal(ALG_CHACHA20_POLY1305, &[0u8; 32], 42, &aad[..10], b"x", &mut sealed)
			.is_err());
	}

	#[test]
	fn j_vpn_reference_flow_accepts_a_frame_sealed_through_the_l3_seam() {
		let key = [0x5Au8; 32];
		let seam = XorSeam;
		let suite = SeamSuite::new(&seam, &key, ALG_CHACHA20_POLY1305, 5).unwrap();
		let peer: PeerId = [0x22u8; 32];
		let mut grant = PeerGrant::new();
		grant
			.add_prefix(Prefix::new(u32::from_be_bytes([100, 64, 0, 0]), 24).unwrap())
			.unwrap();
		let mut table = PeerTable::new();
		table.insert(peer, grant, 5).unwrap();
		let dest = u32::from_be_bytes([100, 64, 0, 9]);
		let plaintext = b"inner-packet";
		let header = DataHeader::new(ALG_CHACHA20_POLY1305, 5, peer, 7, 0);
		let mut sealed = [0u8; 64];
		let n = suite.seal(&header, plaintext, &mut sealed).unwrap();
		let mut out = [0u8; 64];
		// The j-vpn reference flow: peek, open (header is AAD), commit, grant.
		let m = table
			.accept_authenticated(&peer, &header, &sealed[..n], &mut out, dest, false, &suite)
			.unwrap();
		assert_eq!(&out[..m], plaintext);
		// Replay is refused.
		assert_eq!(
			table.accept_authenticated(&peer, &header, &sealed[..n], &mut out, dest, false, &suite),
			Err(VpnError::Replay)
		);
		// A forged frame moves no window state: the next valid counter works.
		let next = DataHeader::new(ALG_CHACHA20_POLY1305, 5, peer, 8, 0);
		let mut forged = [0u8; 64];
		let nf = suite.seal(&next, plaintext, &mut forged).unwrap();
		forged[0] ^= 1;
		assert_eq!(
			table.accept_authenticated(&peer, &next, &forged[..nf], &mut out, dest, false, &suite),
			Err(VpnError::BadChecksum)
		);
		let mut good = [0u8; 64];
		let ng = suite.seal(&next, plaintext, &mut good).unwrap();
		assert!(table
			.accept_authenticated(&peer, &next, &good[..ng], &mut out, dest, false, &suite)
			.is_ok());
		// A counter jump beyond MAX_COUNTER_JUMP is refused by the reference.
		let far = DataHeader::new(ALG_CHACHA20_POLY1305, 5, peer, 9 + j_vpn::MAX_COUNTER_JUMP, 0);
		let mut sealed_far = [0u8; 64];
		let nfar = suite.seal(&far, plaintext, &mut sealed_far).unwrap();
		assert_eq!(
			table.accept_authenticated(&peer, &far, &sealed_far[..nfar], &mut out, dest, false, &suite),
			Err(VpnError::CounterTooFar)
		);
		// A destination outside the peer's grant is refused after the tag.
		let outside = u32::from_be_bytes([100, 65, 0, 1]);
		let far2 = DataHeader::new(ALG_CHACHA20_POLY1305, 5, peer, 9, 0);
		let mut sealed2 = [0u8; 64];
		let n2 = suite.seal(&far2, plaintext, &mut sealed2).unwrap();
		assert_eq!(
			table.accept_authenticated(&peer, &far2, &sealed2[..n2], &mut out, outside, false, &suite),
			Err(VpnError::CapabilityDenied)
		);
	}

	#[test]
	fn bridge_tracks_the_j_vpn_reference_constants() {
		assert_eq!(BRIDGE_MAX_COUNTER_JUMP, j_vpn::MAX_COUNTER_JUMP);
		assert!(j_vpn::cipher_alg_supported(j_vpn::ALG_AES256_GCM));
		assert!(j_vpn::cipher_alg_supported(ALG_CHACHA20_POLY1305));
		assert!(j_vpn::PEER_ID_LEN >= L3_AAD_LEN);
		assert_eq!(L3_AAD_LEN, crate::AAD_LEN);
	}
}
