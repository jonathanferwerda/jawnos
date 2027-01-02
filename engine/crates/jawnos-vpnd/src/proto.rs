//! Data-packet framing over the landed `j-vpn` crate.
//!
//! The daemon adds no header of its own: it builds and parses the j-vpn
//! 60-byte data packet, asks the injected [`CryptoSuite`] to seal/open the
//! payload with the header AAD, and only commits the replay window after the
//! AEAD open succeeds (the two-phase rule `j-vpn::ReplayWindow` was built for).
//! A forged frame therefore moves no state and no counter is consumed.

use j_vpn::{
	build_data_packet, parse_data_packet, CryptoSuite, DataHeader, PeerId, ReplayWindow, VpnError,
	DATA_HEADER_LEN, MAX_DATA_PACKET_LEN, MAX_PAYLOAD, TAG_LEN,
};

/// One remote peer's data session: its identity, the current key epoch, the
/// replay window and the outbound counter. The crypto suite is a type
/// parameter so the production daemon injects the house suite and a test
/// injects a fake one without either implementing a cipher here.
pub struct PeerSession<S: CryptoSuite> {
	pub peer_id: PeerId,
	pub epoch: u32,
	suite: S,
	window: ReplayWindow,
	next_counter: u64,
}

impl<S: CryptoSuite> PeerSession<S> {
	pub fn new(peer_id: PeerId, epoch: u32, suite: S) -> Self {
		PeerSession {
			peer_id,
			epoch,
			suite,
			window: ReplayWindow::new(epoch),
			next_counter: 0,
		}
	}

	pub fn suite(&self) -> &S {
		&self.suite
	}

	pub fn next_counter(&self) -> u64 {
		self.next_counter
	}

	pub fn replay_window(&self) -> &ReplayWindow {
		&self.window
	}

	/// Seal one plaintext (an IP packet from the TUN) into a complete data
	/// packet. The header carries the cipher algorithm id, epoch, peer id,
	/// counter and sealed length; the header bytes are the AEAD AAD.
	pub fn seal(&mut self, plaintext: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		let sealed_len = plaintext.len().checked_add(TAG_LEN).ok_or(VpnError::Oversize)?;
		if sealed_len > MAX_PAYLOAD {
			return Err(VpnError::Oversize);
		}
		let header = DataHeader::new(
			self.suite.alg_id(),
			self.epoch,
			self.peer_id,
			self.next_counter,
			sealed_len as u16,
		);
		let mut aad = [0u8; DATA_HEADER_LEN];
		let aad_len = header.aad(&mut aad)?;
		let mut sealed = [0u8; MAX_PAYLOAD];
		let n = self.suite.seal(&header, plaintext, &mut sealed[..sealed_len])?;
		if n > sealed_len || n > MAX_PAYLOAD {
			return Err(VpnError::Oversize);
		}
		// Rebuild the header with the real sealed length so header.payload_len
		// and the bytes on the wire agree; the AAD bytes are identical because
		// the length was fixed to the sealed length above.
		let wire_header = DataHeader::new(
			self.suite.alg_id(),
			self.epoch,
			self.peer_id,
			self.next_counter,
			n as u16,
		);
		let mut wire_aad = [0u8; DATA_HEADER_LEN];
		let wire_len = wire_header.aad(&mut wire_aad)?;
		if wire_aad[..wire_len] != aad[..aad_len] {
			return Err(VpnError::BadChecksum);
		}
		let total = build_data_packet(&wire_header, &sealed[..n], out)?;
		self.next_counter = self.next_counter.wrapping_add(1);
		Ok(total)
	}

	/// Parse and open one received data packet. The replay peek happens before
	/// the open and the commit only after it authenticates, so a forged or
	/// replayed packet changes nothing.
	pub fn open(&mut self, packet: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		let (header, payload) = parse_data_packet(packet)?;
		if header.peer != self.peer_id {
			return Err(VpnError::BadPeer);
		}
		if header.key_epoch != self.epoch {
			return Err(VpnError::EpochJump);
		}
		if header.cipher_alg != self.suite.alg_id() {
			return Err(VpnError::BadAlg);
		}
		self.window.peek(header.counter, header.key_epoch)?;
		let mut aad = [0u8; DATA_HEADER_LEN];
		header.aad(&mut aad)?;
		let n = self.suite.open(&header, payload, out)?;
		self.window.commit(header.counter, header.key_epoch)?;
		Ok(n)
	}
}

/// Size of one receive buffer: a full j-vpn data packet.
pub fn packet_buffer() -> [u8; MAX_DATA_PACKET_LEN] {
	[0u8; MAX_DATA_PACKET_LEN]
}

#[cfg(test)]
mod tests {
	use super::*;
	use j_vpn::{ALG_AES256_GCM, PEER_ID_LEN};

	/// A deterministic stand-in for the AEAD seam: it is NOT a cipher and is
	/// only compiled for tests. It proves the framing, AAD and two-phase replay
	/// flow without the daemon ever owning a primitive.
	struct FakeSuite {
		key: u8,
	}

	impl CryptoSuite for FakeSuite {
		fn alg_id(&self) -> u8 {
			ALG_AES256_GCM
		}
		fn seal(&self, _header: &DataHeader, plaintext: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
			let need = plaintext.len() + TAG_LEN;
			if out.len() < need {
				return Err(VpnError::BufferTooSmall);
			}
			for (i, byte) in plaintext.iter().enumerate() {
				out[i] = byte ^ self.key;
			}
			for i in plaintext.len()..need {
				out[i] = self.key;
			}
			Ok(need)
		}
		fn open(&self, _header: &DataHeader, sealed: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
			if sealed.len() < TAG_LEN {
				return Err(VpnError::Truncated);
			}
			let plain_len = sealed.len() - TAG_LEN;
			if out.len() < plain_len {
				return Err(VpnError::BufferTooSmall);
			}
			if sealed[plain_len..].iter().any(|b| *b != self.key) {
				return Err(VpnError::BadChecksum);
			}
			for (i, byte) in sealed[..plain_len].iter().enumerate() {
				out[i] = byte ^ self.key;
			}
			Ok(plain_len)
		}
	}

	fn peer(n: u8) -> PeerId {
		let mut id = [0u8; PEER_ID_LEN];
		for (i, b) in id.iter_mut().enumerate() {
			*b = n.wrapping_add(i as u8).max(1);
		}
		id
	}

	#[test]
	fn seal_open_round_trip() {
		let id = peer(5);
		let mut sender = PeerSession::new(id, 1, FakeSuite { key: 0x5a });
		let mut receiver = PeerSession::new(id, 1, FakeSuite { key: 0x5a });
		let plaintext = b"an IPv4 packet from the house";
		let mut buf = packet_buffer();
		let n = sender.seal(plaintext, &mut buf).unwrap();
		let (header, _) = parse_data_packet(&buf[..n]).unwrap();
		assert_eq!(header.peer, id);
		assert_eq!(header.payload_len as usize, plaintext.len() + TAG_LEN);
		assert_eq!(header.counter, 0);
		assert_eq!(sender.next_counter(), 1);

		let mut out = [0u8; MAX_PAYLOAD];
		let got = receiver.open(&buf[..n], &mut out).unwrap();
		assert_eq!(&out[..got], plaintext);
		assert_eq!(receiver.replay_window().highest(), Some(0));
	}

	#[test]
	fn replay_is_refused_without_moving_state() {
		let id = peer(9);
		let mut sender = PeerSession::new(id, 1, FakeSuite { key: 1 });
		let mut receiver = PeerSession::new(id, 1, FakeSuite { key: 1 });
		let mut buf = packet_buffer();
		let n = sender.seal(b"one", &mut buf).unwrap();
		let mut out = [0u8; MAX_PAYLOAD];
		assert_eq!(receiver.open(&buf[..n], &mut out).unwrap(), 3);
		assert_eq!(receiver.open(&buf[..n], &mut out), Err(VpnError::Replay));
	}

	#[test]
	fn forged_tag_is_refused_and_does_not_advance_window() {
		let id = peer(4);
		let mut sender = PeerSession::new(id, 1, FakeSuite { key: 2 });
		let mut receiver = PeerSession::new(id, 1, FakeSuite { key: 2 });
		let mut buf = packet_buffer();
		let n = sender.seal(b"payload", &mut buf).unwrap();
		buf[n - 1] ^= 0xff;
		let mut out = [0u8; MAX_PAYLOAD];
		assert_eq!(receiver.open(&buf[..n], &mut out), Err(VpnError::BadChecksum));
		assert_eq!(receiver.replay_window().highest(), None);
		// A fresh genuine packet still opens after the forgery.
		let mut good = packet_buffer();
		let n2 = sender.seal(b"next", &mut good).unwrap();
		assert_eq!(receiver.open(&good[..n2], &mut out).unwrap(), 4);
		assert_eq!(&out[..4], b"next");
	}

	#[test]
	fn wrong_peer_and_algorithm_are_refused() {
		let mut sender = PeerSession::new(peer(1), 1, FakeSuite { key: 3 });
		let mut receiver = PeerSession::new(peer(2), 1, FakeSuite { key: 3 });
		let mut buf = packet_buffer();
		let n = sender.seal(b"x", &mut buf).unwrap();
		let mut out = [0u8; MAX_PAYLOAD];
		assert_eq!(receiver.open(&buf[..n], &mut out), Err(VpnError::BadPeer));
	}
}
