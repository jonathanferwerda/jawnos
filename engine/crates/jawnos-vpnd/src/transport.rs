//! The transport seam under the VPN packets.
//!
//! Direct UDP is implemented here now (the hole-punch path and its sockets are
//! ordinary `std::net::UdpSocket`). The Tunnel signed-websocket relay channel
//! (job 00001315, `docs/home-vpn-engine.md` §7) plugs into the same trait once
//! its channel kind lands, so the daemon's packet path does not change shape.
//! Until then a relay-configured daemon reports itself **unavailable** and
//! refuses to pretend a relay packet was sent.

use std::io;
use std::net::{SocketAddr, UdpSocket};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TransportKind {
	DirectUdp,
	TunnelRelay,
}

impl TransportKind {
	pub fn as_str(&self) -> &'static str {
		match self {
			TransportKind::DirectUdp => "udp",
			TransportKind::TunnelRelay => "relay",
		}
	}
}

/// One datagram path to a peer. `send` takes the peer's address (direct UDP)
/// or ignores it (relay); `recv` answers the sender's address and payload.
pub trait PacketTransport {
	fn kind(&self) -> TransportKind;
	fn available(&self) -> bool;
	fn send(&mut self, peer: SocketAddr, packet: &[u8]) -> io::Result<usize>;
	fn recv(&mut self, buf: &mut [u8]) -> io::Result<(SocketAddr, usize)>;
}

/// A bound UDP socket for the direct path.
pub struct UdpTransport {
	socket: UdpSocket,
	local: SocketAddr,
}

impl UdpTransport {
	pub fn bind(addr: SocketAddr) -> io::Result<Self> {
		let socket = UdpSocket::bind(addr)?;
		let local = socket.local_addr()?;
		Ok(UdpTransport { socket, local })
	}

	pub fn local_addr(&self) -> SocketAddr {
		self.local
	}

	pub fn set_nonblocking(&self, on: bool) -> io::Result<()> {
		self.socket.set_nonblocking(on)
	}
}

impl PacketTransport for UdpTransport {
	fn kind(&self) -> TransportKind {
		TransportKind::DirectUdp
	}

	fn available(&self) -> bool {
		true
	}

	fn send(&mut self, peer: SocketAddr, packet: &[u8]) -> io::Result<usize> {
		self.socket.send_to(packet, peer)
	}

	fn recv(&mut self, buf: &mut [u8]) -> io::Result<(SocketAddr, usize)> {
		let (n, from) = self.socket.recv_from(buf)?;
		Ok((from, n))
	}
}

/// The Tunnel relay channel seam. The hub path (job 00001315) opens a datagram
/// channel kind on the existing signed websocket; when that lands this struct
/// owns the channel instead of answering unavailable.
pub struct RelayTransport {
	target: Option<String>,
}

impl RelayTransport {
	pub fn new(target: Option<String>) -> Self {
		RelayTransport { target }
	}

	pub fn target(&self) -> Option<&str> {
		self.target.as_deref()
	}
}

impl PacketTransport for RelayTransport {
	fn kind(&self) -> TransportKind {
		TransportKind::TunnelRelay
	}

	fn available(&self) -> bool {
		false
	}

	fn send(&mut self, _peer: SocketAddr, _packet: &[u8]) -> io::Result<usize> {
		Err(io::Error::new(
			io::ErrorKind::Unsupported,
			"the Tunnel relay VPN channel is not wired yet (job 00001315)",
		))
	}

	fn recv(&mut self, _buf: &mut [u8]) -> io::Result<(SocketAddr, usize)> {
		Err(io::Error::new(
			io::ErrorKind::Unsupported,
			"the Tunnel relay VPN channel is not wired yet (job 00001315)",
		))
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn udp_loopback_round_trip() {
		let mut a = UdpTransport::bind("127.0.0.1:0".parse().unwrap()).unwrap();
		let mut b = UdpTransport::bind("127.0.0.1:0".parse().unwrap()).unwrap();
		let a_addr = a.local_addr();
		let b_addr = b.local_addr();
		assert_eq!(a.kind(), TransportKind::DirectUdp);
		assert!(a.available());
		assert_eq!(a.send(b_addr, b"hello-vpn").unwrap(), 9);
		let mut buf = [0u8; 64];
		let (from, n) = b.recv(&mut buf).unwrap();
		assert_eq!(from, a_addr);
		assert_eq!(&buf[..n], b"hello-vpn");
	}

	#[test]
	fn relay_is_pending_not_faked() {
		let mut relay = RelayTransport::new(Some("hub.example:45545".into()));
		assert_eq!(relay.kind(), TransportKind::TunnelRelay);
		assert!(!relay.available());
		assert_eq!(relay.target(), Some("hub.example:45545"));
		let err = relay.send("127.0.0.1:1".parse().unwrap(), b"x").unwrap_err();
		assert_eq!(err.kind(), io::ErrorKind::Unsupported);
		assert!(err.to_string().contains("Tunnel relay"));
	}
}
