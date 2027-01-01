//! J capability-gated socket endpoint table (docs/j-kernel.md parallel slice 4b).
//!
//! Slice 4's capability-gated socket/IPC endpoint: services bind an endpoint
//! under an attenuated capability (a token and an operation mask), an incoming
//! datagram reaches only the endpoint whose protocol and port match, and a
//! capability for one endpoint can never read, write or close another's. Each
//! endpoint has a bounded receive ring; an overflow is counted and reported,
//! never a panic. No allocation, no dependencies, `no_std` outside tests.
#![cfg_attr(not(test), no_std)]

pub const MAX_ENDPOINTS: usize = 16;
pub const MAX_DATAGRAMS: usize = 4;
pub const MAX_PAYLOAD: usize = 256;
/// proto (1) + port (2 LE) + payload length (2 LE) in front of a sent datagram.
pub const FRAME_HEADER_SIZE: usize = 5;

pub const OP_SEND: u32 = 0x1;
pub const OP_RECV: u32 = 0x2;
pub const OP_CLOSE: u32 = 0x4;
pub const OP_ALL: u32 = OP_SEND | OP_RECV | OP_CLOSE;

/// The transport protocol an endpoint speaks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Proto {
	Udp = 1,
	Stream = 2,
}

impl Proto {
	pub const fn as_u8(self) -> u8 {
		self as u8
	}

	pub fn from_u8(v: u8) -> Option<Proto> {
		match v {
			1 => Some(Proto::Udp),
			2 => Some(Proto::Stream),
			_ => None,
		}
	}
}

/// A bounded endpoint-table failure so the kernel can print it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SocketError {
	/// Every endpoint slot is in use and none is closed.
	TableFull,
	/// Another open endpoint already holds that protocol and port.
	PortInUse,
	/// Another endpoint already holds that capability token.
	DuplicateToken,
	/// No endpoint matches that protocol and port.
	UnknownEndpoint,
	/// The capability token or operation mask does not cover this endpoint/op.
	CapabilityDenied,
	/// The payload exceeds `MAX_PAYLOAD`.
	PayloadTooLarge,
	/// The caller's output buffer cannot hold the datagram/frame.
	BufferTooSmall,
	/// The endpoint's receive ring is full; the datagram was dropped and counted.
	QueueFull,
	/// The endpoint's receive ring is empty.
	Empty,
	/// The endpoint was closed.
	Closed,
	/// The capability is unusable: token 0, no operations or unknown operation bits.
	BadCapability,
	/// Port 0 is not a valid endpoint.
	BadPort,
}

/// An attenuated endpoint capability: the token naming the endpoint and the
/// operations it may use.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Cap {
	pub token: u32,
	pub ops: u32,
}

impl Cap {
	pub const fn new(token: u32, ops: u32) -> Cap {
		Cap { token, ops }
	}

	pub const fn has(&self, op: u32) -> bool {
		op != 0 && self.ops & op == op
	}
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
	Free,
	Open,
	Closed,
}

#[derive(Clone, Copy)]
struct Datagram {
	len: usize,
	data: [u8; MAX_PAYLOAD],
}

const EMPTY_DATAGRAM: Datagram = Datagram { len: 0, data: [0u8; MAX_PAYLOAD] };

#[derive(Clone, Copy)]
struct Endpoint {
	state: State,
	proto: Proto,
	port: u16,
	token: u32,
	ops: u32,
	head: usize,
	count: usize,
	dropped: u32,
	queue: [Datagram; MAX_DATAGRAMS],
}

const FREE_ENDPOINT: Endpoint = Endpoint {
	state: State::Free,
	proto: Proto::Udp,
	port: 0,
	token: 0,
	ops: 0,
	head: 0,
	count: 0,
	dropped: 0,
	queue: [EMPTY_DATAGRAM; MAX_DATAGRAMS],
};

/// The bounded table of bound endpoints.
pub struct SocketTable {
	endpoints: [Endpoint; MAX_ENDPOINTS],
}

impl SocketTable {
	pub const fn new() -> SocketTable {
		SocketTable { endpoints: [FREE_ENDPOINT; MAX_ENDPOINTS] }
	}

	/// Bind an endpoint under `cap` for `proto` on `port`.
	pub fn bind(&mut self, cap: Cap, proto: Proto, port: u16) -> Result<(), SocketError> {
		if cap.token == 0 || cap.ops == 0 || cap.ops & !OP_ALL != 0 {
			return Err(SocketError::BadCapability);
		}
		if port == 0 {
			return Err(SocketError::BadPort);
		}
		for i in 0..MAX_ENDPOINTS {
			let e = &self.endpoints[i];
			if e.state == State::Open {
				if e.proto == proto && e.port == port {
					return Err(SocketError::PortInUse);
				}
				if e.token == cap.token {
					return Err(SocketError::DuplicateToken);
				}
			}
		}
		let mut slot = None;
		for i in 0..MAX_ENDPOINTS {
			if self.endpoints[i].state == State::Free {
				slot = Some(i);
				break;
			}
		}
		if slot.is_none() {
			for i in 0..MAX_ENDPOINTS {
				if self.endpoints[i].state == State::Closed {
					slot = Some(i);
					break;
				}
			}
		}
		let idx = slot.ok_or(SocketError::TableFull)?;
		self.endpoints[idx] = Endpoint {
			state: State::Open,
			proto,
			port,
			token: cap.token,
			ops: cap.ops,
			head: 0,
			count: 0,
			dropped: 0,
			queue: [EMPTY_DATAGRAM; MAX_DATAGRAMS],
		};
		Ok(())
	}

	/// Deliver an incoming datagram to the endpoint bound on `proto`/`port`.
	/// Only the endpoint whose protocol and port match receives it; the queue
	/// overflow is counted and reported as `QueueFull`.
	pub fn deliver(&mut self, proto: Proto, port: u16, payload: &[u8]) -> Result<(), SocketError> {
		let idx = match self.locate(proto, port) {
			Some(i) => i,
			None => return Err(SocketError::UnknownEndpoint),
		};
		if self.endpoints[idx].state == State::Closed {
			return Err(SocketError::Closed);
		}
		if payload.len() > MAX_PAYLOAD {
			return Err(SocketError::PayloadTooLarge);
		}
		if self.endpoints[idx].count >= MAX_DATAGRAMS {
			self.endpoints[idx].dropped = self.endpoints[idx].dropped.saturating_add(1);
			return Err(SocketError::QueueFull);
		}
		let e = &mut self.endpoints[idx];
		let slot = (e.head + e.count) % MAX_DATAGRAMS;
		e.queue[slot].len = payload.len();
		e.queue[slot].data[..payload.len()].copy_from_slice(payload);
		e.count += 1;
		Ok(())
	}

	/// Receive the oldest queued datagram into `out`; returns its length.
	pub fn recv(
		&mut self,
		cap: Cap,
		proto: Proto,
		port: u16,
		out: &mut [u8],
	) -> Result<usize, SocketError> {
		let idx = self.locate(proto, port).ok_or(SocketError::UnknownEndpoint)?;
		self.authorize(idx, cap, OP_RECV)?;
		let e = &mut self.endpoints[idx];
		if e.count == 0 {
			return Err(SocketError::Empty);
		}
		let dg = &e.queue[e.head];
		if out.len() < dg.len {
			return Err(SocketError::BufferTooSmall);
		}
		out[..dg.len].copy_from_slice(&dg.data[..dg.len]);
		let len = dg.len;
		e.head = (e.head + 1) % MAX_DATAGRAMS;
		e.count -= 1;
		Ok(len)
	}

	/// Build one datagram frame for this endpoint into `out`; returns the
	/// frame length. The frame is `proto(1) + port(2 LE) + len(2 LE) + payload`.
	pub fn send(
		&mut self,
		cap: Cap,
		proto: Proto,
		port: u16,
		payload: &[u8],
		out: &mut [u8],
	) -> Result<usize, SocketError> {
		let idx = self.locate(proto, port).ok_or(SocketError::UnknownEndpoint)?;
		self.authorize(idx, cap, OP_SEND)?;
		if payload.len() > MAX_PAYLOAD {
			return Err(SocketError::PayloadTooLarge);
		}
		let total = FRAME_HEADER_SIZE + payload.len();
		if out.len() < total {
			return Err(SocketError::BufferTooSmall);
		}
		out[0] = proto.as_u8();
		out[1..3].copy_from_slice(&port.to_le_bytes());
		out[3..5].copy_from_slice(&(payload.len() as u16).to_le_bytes());
		out[FRAME_HEADER_SIZE..total].copy_from_slice(payload);
		Ok(total)
	}

	/// Close the endpoint: its queued datagrams are dropped and later calls
	/// with the same token are refused as `Closed` until the slot is reused.
	pub fn close(&mut self, cap: Cap, proto: Proto, port: u16) -> Result<(), SocketError> {
		let idx = self.locate(proto, port).ok_or(SocketError::UnknownEndpoint)?;
		self.authorize(idx, cap, OP_CLOSE)?;
		let e = &mut self.endpoints[idx];
		e.state = State::Closed;
		e.head = 0;
		e.count = 0;
		Ok(())
	}

	/// How many datagrams were dropped from this endpoint's full receive ring.
	pub fn dropped(&self, cap: Cap, proto: Proto, port: u16) -> Result<u32, SocketError> {
		let idx = self.locate(proto, port).ok_or(SocketError::UnknownEndpoint)?;
		self.authorize(idx, cap, OP_RECV)?;
		Ok(self.endpoints[idx].dropped)
	}

	/// How many datagrams are queued on this endpoint.
	pub fn queued(&self, cap: Cap, proto: Proto, port: u16) -> Result<usize, SocketError> {
		let idx = self.locate(proto, port).ok_or(SocketError::UnknownEndpoint)?;
		self.authorize(idx, cap, OP_RECV)?;
		Ok(self.endpoints[idx].count)
	}

	fn locate(&self, proto: Proto, port: u16) -> Option<usize> {
		let mut closed = None;
		for i in 0..MAX_ENDPOINTS {
			let e = &self.endpoints[i];
			if e.state == State::Free || e.proto != proto || e.port != port {
				continue;
			}
			if e.state == State::Open {
				return Some(i);
			}
			if closed.is_none() {
				closed = Some(i);
			}
		}
		closed
	}

	fn authorize(&self, idx: usize, cap: Cap, op: u32) -> Result<(), SocketError> {
		let e = &self.endpoints[idx];
		if e.state == State::Closed {
			return if e.token == cap.token {
				Err(SocketError::Closed)
			} else {
				Err(SocketError::CapabilityDenied)
			};
		}
		if cap.token == 0 || e.token != cap.token {
			return Err(SocketError::CapabilityDenied);
		}
		if !cap.has(op) || e.ops & op == 0 {
			return Err(SocketError::CapabilityDenied);
		}
		Ok(())
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	const ALL: u32 = OP_ALL;

	fn table() -> SocketTable {
		SocketTable::new()
	}

	fn cap(token: u32) -> Cap {
		Cap::new(token, ALL)
	}

	#[test]
	fn bind_deliver_recv_send_round_trip() {
		let mut t = table();
		assert_eq!(t.bind(cap(7), Proto::Udp, 4000), Ok(()));
		assert_eq!(t.queued(cap(7), Proto::Udp, 4000), Ok(0));
		assert_eq!(t.deliver(Proto::Udp, 4000, b"hello"), Ok(()));
		assert_eq!(t.deliver(Proto::Udp, 4000, b"world"), Ok(()));
		assert_eq!(t.queued(cap(7), Proto::Udp, 4000), Ok(2));
		let mut buf = [0u8; 32];
		let n = t.recv(cap(7), Proto::Udp, 4000, &mut buf).expect("recv");
		assert_eq!(&buf[..n], b"hello");
		let n = t.recv(cap(7), Proto::Udp, 4000, &mut buf).expect("recv");
		assert_eq!(&buf[..n], b"world");
		assert_eq!(t.recv(cap(7), Proto::Udp, 4000, &mut buf).unwrap_err(), SocketError::Empty);

		let mut frame = [0u8; 32];
		let n = t.send(cap(7), Proto::Udp, 4000, b"reply", &mut frame).expect("send");
		assert_eq!(n, FRAME_HEADER_SIZE + 5);
		assert_eq!(frame[0], Proto::Udp.as_u8());
		assert_eq!(&frame[1..3], &4000u16.to_le_bytes());
		assert_eq!(&frame[3..5], &5u16.to_le_bytes());
		assert_eq!(&frame[FRAME_HEADER_SIZE..n], b"reply");
	}

	#[test]
	fn cross_endpoint_capability_isolation_is_enforced() {
		let mut t = table();
		assert_eq!(t.bind(cap(1), Proto::Udp, 4000), Ok(()));
		assert_eq!(t.bind(cap(2), Proto::Udp, 4001), Ok(()));
		assert_eq!(t.deliver(Proto::Udp, 4000, b"for-one"), Ok(()));
		assert_eq!(t.deliver(Proto::Udp, 4001, b"for-two"), Ok(()));

		let mut buf = [0u8; 16];
		assert_eq!(t.recv(cap(2), Proto::Udp, 4000, &mut buf).unwrap_err(), SocketError::CapabilityDenied);
		assert_eq!(t.recv(cap(1), Proto::Udp, 4001, &mut buf).unwrap_err(), SocketError::CapabilityDenied);
		assert_eq!(t.send(cap(2), Proto::Udp, 4000, b"x", &mut buf).unwrap_err(), SocketError::CapabilityDenied);
		assert_eq!(t.close(cap(2), Proto::Udp, 4000).unwrap_err(), SocketError::CapabilityDenied);
		assert_eq!(t.queued(cap(2), Proto::Udp, 4000).unwrap_err(), SocketError::CapabilityDenied);

		let n = t.recv(cap(1), Proto::Udp, 4000, &mut buf).expect("recv");
		assert_eq!(&buf[..n], b"for-one");
		let n = t.recv(cap(2), Proto::Udp, 4001, &mut buf).expect("recv");
		assert_eq!(&buf[..n], b"for-two");
		assert_eq!(t.recv(cap(1), Proto::Stream, 4000, &mut buf).unwrap_err(), SocketError::UnknownEndpoint);
	}

	#[test]
	fn capability_operation_mask_is_enforced() {
		let mut t = table();
		assert_eq!(t.bind(Cap::new(5, OP_RECV), Proto::Udp, 5000), Ok(()));
		assert_eq!(t.deliver(Proto::Udp, 5000, b"in"), Ok(()));
		let mut buf = [0u8; 16];
		let n = t.recv(Cap::new(5, OP_RECV), Proto::Udp, 5000, &mut buf).expect("recv");
		assert_eq!(&buf[..n], b"in");
		assert_eq!(t.send(Cap::new(5, OP_RECV), Proto::Udp, 5000, b"x", &mut buf).unwrap_err(), SocketError::CapabilityDenied);
		assert_eq!(t.close(Cap::new(5, OP_RECV), Proto::Udp, 5000).unwrap_err(), SocketError::CapabilityDenied);

		assert_eq!(t.bind(Cap::new(6, 0), Proto::Udp, 5001), Err(SocketError::BadCapability));
		assert_eq!(t.bind(Cap::new(6, 0x80), Proto::Udp, 5001), Err(SocketError::BadCapability));
		assert_eq!(t.bind(Cap::new(0, OP_RECV), Proto::Udp, 5001), Err(SocketError::BadCapability));
		assert_eq!(t.bind(cap(6), Proto::Udp, 0), Err(SocketError::BadPort));

		assert_eq!(t.bind(Cap::new(9, OP_SEND), Proto::Udp, 5002), Ok(()));
		assert_eq!(t.send(Cap::new(9, OP_SEND), Proto::Udp, 5002, b"y", &mut buf).is_ok(), true);
		assert_eq!(t.deliver(Proto::Udp, 5002, b"z"), Ok(()));
		assert_eq!(t.recv(Cap::new(9, OP_SEND), Proto::Udp, 5002, &mut buf).unwrap_err(), SocketError::CapabilityDenied);
	}

	#[test]
	fn overflow_is_counted_and_reported() {
		let mut t = table();
		assert_eq!(t.bind(cap(3), Proto::Udp, 6000), Ok(()));
		for i in 0..MAX_DATAGRAMS {
			assert_eq!(t.deliver(Proto::Udp, 6000, &[i as u8]), Ok(()));
		}
		assert_eq!(t.queued(cap(3), Proto::Udp, 6000), Ok(MAX_DATAGRAMS));
		assert_eq!(t.deliver(Proto::Udp, 6000, b"drop1"), Err(SocketError::QueueFull));
		assert_eq!(t.deliver(Proto::Udp, 6000, b"drop2"), Err(SocketError::QueueFull));
		assert_eq!(t.dropped(cap(3), Proto::Udp, 6000), Ok(2));
		let mut out = [0u8; 8];
		for i in 0..MAX_DATAGRAMS {
			let n = t.recv(cap(3), Proto::Udp, 6000, &mut out).expect("recv");
			assert_eq!(n, 1);
			assert_eq!(out[0], i as u8, "queued datagrams stay in order");
		}
		assert_eq!(t.recv(cap(3), Proto::Udp, 6000, &mut out).unwrap_err(), SocketError::Empty);
	}

	#[test]
	fn close_revokes_endpoint_and_refuses_later_calls() {
		let mut t = table();
		assert_eq!(t.bind(cap(4), Proto::Udp, 7000), Ok(()));
		assert_eq!(t.deliver(Proto::Udp, 7000, b"queued"), Ok(()));
		assert_eq!(t.close(cap(4), Proto::Udp, 7000), Ok(()));
		let mut out = [0u8; 16];
		assert_eq!(t.recv(cap(4), Proto::Udp, 7000, &mut out).unwrap_err(), SocketError::Closed);
		assert_eq!(t.send(cap(4), Proto::Udp, 7000, b"x", &mut out).unwrap_err(), SocketError::Closed);
		assert_eq!(t.close(cap(4), Proto::Udp, 7000).unwrap_err(), SocketError::Closed);
		assert_eq!(t.deliver(Proto::Udp, 7000, b"late").unwrap_err(), SocketError::Closed);
		assert_eq!(t.recv(cap(99), Proto::Udp, 7000, &mut out).unwrap_err(), SocketError::CapabilityDenied);

		assert_eq!(t.bind(cap(4), Proto::Udp, 7000), Ok(()), "the closed slot is reused");
		assert_eq!(t.queued(cap(4), Proto::Udp, 7000), Ok(0));
		assert_eq!(t.deliver(Proto::Udp, 7000, b"again"), Ok(()));
		let n = t.recv(cap(4), Proto::Udp, 7000, &mut out).expect("recv");
		assert_eq!(&out[..n], b"again");
	}

	#[test]
	fn table_full_port_in_use_and_duplicate_token_are_refused() {
		let mut t = table();
		for i in 0..MAX_ENDPOINTS {
			assert_eq!(t.bind(cap(100 + i as u32), Proto::Udp, (8000 + i) as u16), Ok(()));
		}
		assert_eq!(t.bind(cap(999), Proto::Udp, 9000), Err(SocketError::TableFull));

		let mut t2 = table();
		assert_eq!(t2.bind(cap(1), Proto::Udp, 4000), Ok(()));
		assert_eq!(t2.bind(cap(2), Proto::Udp, 4000), Err(SocketError::PortInUse));
		assert_eq!(t2.bind(cap(1), Proto::Udp, 4001), Err(SocketError::DuplicateToken));
		assert_eq!(t2.bind(cap(3), Proto::Stream, 4000), Ok(()), "same port on another protocol is a different endpoint");
	}

	#[test]
	fn buffer_too_small_and_payload_too_large_are_refused() {
		let mut t = table();
		assert_eq!(t.bind(cap(8), Proto::Udp, 4100), Ok(()));
		let big = [0u8; MAX_PAYLOAD + 1];
		assert_eq!(t.deliver(Proto::Udp, 4100, &big).unwrap_err(), SocketError::PayloadTooLarge);
		let mut small = [0u8; 4];
		assert_eq!(t.send(cap(8), Proto::Udp, 4100, b"payload", &mut small).unwrap_err(), SocketError::BufferTooSmall);
		assert_eq!(t.send(cap(8), Proto::Udp, 4100, &big, &mut small).unwrap_err(), SocketError::PayloadTooLarge);

		assert_eq!(t.deliver(Proto::Udp, 4100, b"longer-datagram"), Ok(()));
		let mut tiny = [0u8; 4];
		assert_eq!(t.recv(cap(8), Proto::Udp, 4100, &mut tiny).unwrap_err(), SocketError::BufferTooSmall);
		let mut big_out = [0u8; 64];
		let n = t.recv(cap(8), Proto::Udp, 4100, &mut big_out).expect("recv");
		assert_eq!(&big_out[..n], b"longer-datagram");

		let mut frame_big = [0u8; FRAME_HEADER_SIZE + MAX_PAYLOAD];
		assert_eq!(t.send(cap(8), Proto::Udp, 4100, &[7u8; MAX_PAYLOAD], &mut frame_big), Ok(FRAME_HEADER_SIZE + MAX_PAYLOAD));
	}
}
