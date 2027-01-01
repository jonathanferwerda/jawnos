//! Capability-based IPC endpoints with no ambient authority.
//!
//! A process may only name an object through a capability handle in its own
//! table; the kernel checks the handle and the requested right on every send,
//! receive and grant. Handles are indices into one process's table, so a handle
//! from another process means nothing here. A message may carry a capability
//! (an endpoint handle plus the rights to delegate); the receiver gets a fresh
//! handle in its own table. This is the minimal mechanism Slice 1 tests; a
//! later slice adds blocking receive, process spawning and revocation chains.
use core::cmp::min;

/// Processes the table can describe.
pub const MAX_PROCESSES: usize = 8;
/// Capability slots per process.
pub const MAX_CAPS: usize = 8;
/// Endpoints in one Ipc instance.
pub const MAX_ENDPOINTS: usize = 8;
/// Messages an endpoint queues before `send` returns QueueFull.
pub const QUEUE_DEPTH: usize = 4;
/// Payload words per message.
pub const MSG_WORDS: usize = 3;

/// Right to send on an endpoint.
pub const RIGHT_SEND: u32 = 1 << 0;
/// Right to receive from an endpoint.
pub const RIGHT_RECV: u32 = 1 << 1;
/// Right to delegate a capability to another process.
pub const RIGHT_GRANT: u32 = 1 << 2;
/// Every right.
pub const RIGHT_ALL: u32 = RIGHT_SEND | RIGHT_RECV | RIGHT_GRANT;

/// Why an IPC operation was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IpcError {
	/// The process index is out of range.
	InvalidProcess,
	/// The handle is not a live capability in this process's table.
	InvalidCapability,
	/// The capability lacks the right the operation needs.
	RightsDenied,
	/// The endpoint no longer exists.
	EndpointGone,
	/// The endpoint queue is full.
	QueueFull,
	/// The endpoint queue is empty.
	QueueEmpty,
	/// The capability table has no free slot.
	TableFull,
	/// No free endpoint slot.
	NoEndpoint,
}

/// A capability entry: an endpoint plus the rights it carries.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct CapEntry {
	used: bool,
	endpoint: u8,
	rights: u32,
}

impl CapEntry {
	const EMPTY: CapEntry = CapEntry { used: false, endpoint: 0, rights: 0 };
}

/// A capability travelling inside a message.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CapTransfer {
	/// The endpoint the transferred capability names.
	pub endpoint: u8,
	/// The rights the sender delegates.
	pub rights: u32,
}

/// One queued message.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Message {
	/// Payload words, opaque to the kernel.
	pub words: [u64; MSG_WORDS],
	/// An optional capability delegated with the message.
	pub cap: Option<CapTransfer>,
}

impl Message {
	const EMPTY: Message = Message { words: [0; MSG_WORDS], cap: None };
}

/// One endpoint and its bounded queue.
#[derive(Clone, Copy)]
struct EndpointState {
	used: bool,
	head: usize,
	len: usize,
	queue: [Message; QUEUE_DEPTH],
}

impl EndpointState {
	const EMPTY: EndpointState = EndpointState {
		used: false,
		head: 0,
		len: 0,
		queue: [Message::EMPTY; QUEUE_DEPTH],
	};
}

/// A received message: the payload and the new handle for a delegated
/// capability, if the message carried one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Received {
	/// Payload words.
	pub words: [u64; MSG_WORDS],
	/// A fresh handle in the receiver's table for the delegated capability.
	pub cap_handle: Option<u32>,
}

/// The whole capability IPC mechanism; a value the kernel keeps in its state.
pub struct Ipc {
	caps: [[CapEntry; MAX_CAPS]; MAX_PROCESSES],
	endpoints: [EndpointState; MAX_ENDPOINTS],
}

impl Ipc {
	/// An empty IPC table.
	pub const fn new() -> Self {
		Ipc {
			caps: [[CapEntry::EMPTY; MAX_CAPS]; MAX_PROCESSES],
			endpoints: [EndpointState::EMPTY; MAX_ENDPOINTS],
		}
	}

	fn insert_cap(&mut self, pid: usize, endpoint: u8, rights: u32) -> Result<u32, IpcError> {
		if pid >= MAX_PROCESSES {
			return Err(IpcError::InvalidProcess);
		}
		for slot in 0..MAX_CAPS {
			if !self.caps[pid][slot].used {
				self.caps[pid][slot] = CapEntry { used: true, endpoint, rights };
				return Ok(slot as u32);
			}
		}
		Err(IpcError::TableFull)
	}

	fn lookup(&self, pid: usize, handle: u32) -> Result<CapEntry, IpcError> {
		if pid >= MAX_PROCESSES {
			return Err(IpcError::InvalidProcess);
		}
		let slot = handle as usize;
		if slot >= MAX_CAPS {
			return Err(IpcError::InvalidCapability);
		}
		let entry = self.caps[pid][slot];
		if !entry.used {
			return Err(IpcError::InvalidCapability);
		}
		Ok(entry)
	}

	/// Create an endpoint owned by `owner`, giving it a handle with every
	/// right. Returns `(endpoint_id, owner_handle)`.
	pub fn create_endpoint(&mut self, owner: usize) -> Result<(u8, u32), IpcError> {
		if owner >= MAX_PROCESSES {
			return Err(IpcError::InvalidProcess);
		}
		for ep in 0..MAX_ENDPOINTS {
			if !self.endpoints[ep].used {
				self.endpoints[ep] = EndpointState { used: true, ..EndpointState::EMPTY };
				let handle = self.insert_cap(owner, ep as u8, RIGHT_ALL)?;
				return Ok((ep as u8, handle));
			}
		}
		Err(IpcError::NoEndpoint)
	}

	/// Delegate `handle`'s endpoint from `from` to `to` with `rights`,
	/// requiring RIGHT_GRANT on the source capability. Rights are clipped to
	/// the source, so a delegation can never widen authority.
	pub fn grant(&mut self, from: usize, handle: u32, to: usize, rights: u32) -> Result<u32, IpcError> {
		let source = self.lookup(from, handle)?;
		if source.rights & RIGHT_GRANT == 0 {
			return Err(IpcError::RightsDenied);
		}
		if to >= MAX_PROCESSES {
			return Err(IpcError::InvalidProcess);
		}
		if source.endpoint as usize >= MAX_ENDPOINTS || !self.endpoints[source.endpoint as usize].used {
			return Err(IpcError::EndpointGone);
		}
		let clipped = rights & source.rights;
		if clipped == 0 {
			return Err(IpcError::RightsDenied);
		}
		self.insert_cap(to, source.endpoint, clipped)
	}

	/// Send a payload on the endpoint named by `handle`.
	pub fn send(&mut self, pid: usize, handle: u32, words: [u64; MSG_WORDS]) -> Result<(), IpcError> {
		self.send_message(pid, handle, Message { words, cap: None })
	}

	/// Send a payload plus a delegated capability from `cap_handle` (clipped
	/// to `cap_rights`).
	pub fn send_cap(
		&mut self,
		pid: usize,
		handle: u32,
		words: [u64; MSG_WORDS],
		cap_handle: u32,
		cap_rights: u32,
	) -> Result<(), IpcError> {
		let source = self.lookup(pid, handle)?;
		if source.rights & RIGHT_SEND == 0 {
			return Err(IpcError::RightsDenied);
		}
		let delegated = self.lookup(pid, cap_handle)?;
		if delegated.rights & RIGHT_GRANT == 0 {
			return Err(IpcError::RightsDenied);
		}
		let rights = cap_rights & delegated.rights;
		if rights == 0 {
			return Err(IpcError::RightsDenied);
		}
		let message = Message {
			words,
			cap: Some(CapTransfer { endpoint: delegated.endpoint, rights }),
		};
		self.send_message(pid, handle, message)
	}

	fn send_message(&mut self, pid: usize, handle: u32, message: Message) -> Result<(), IpcError> {
		let cap = self.lookup(pid, handle)?;
		if cap.rights & RIGHT_SEND == 0 {
			return Err(IpcError::RightsDenied);
		}
		let ep = cap.endpoint as usize;
		if ep >= MAX_ENDPOINTS || !self.endpoints[ep].used {
			return Err(IpcError::EndpointGone);
		}
		let queue = &mut self.endpoints[ep];
		if queue.len >= QUEUE_DEPTH {
			return Err(IpcError::QueueFull);
		}
		let tail = (queue.head + queue.len) % QUEUE_DEPTH;
		queue.queue[tail] = message;
		queue.len += 1;
		Ok(())
	}

	/// Receive one message from the endpoint named by `handle`. A delegated
	/// capability is installed in the receiver's table as a fresh handle.
	pub fn recv(&mut self, pid: usize, handle: u32) -> Result<Received, IpcError> {
		let cap = self.lookup(pid, handle)?;
		if cap.rights & RIGHT_RECV == 0 {
			return Err(IpcError::RightsDenied);
		}
		let ep = cap.endpoint as usize;
		if ep >= MAX_ENDPOINTS || !self.endpoints[ep].used {
			return Err(IpcError::EndpointGone);
		}
		if self.endpoints[ep].len == 0 {
			return Err(IpcError::QueueEmpty);
		}
		let head = self.endpoints[ep].head;
		let message = self.endpoints[ep].queue[head];
		self.endpoints[ep].head = (head + 1) % QUEUE_DEPTH;
		self.endpoints[ep].len -= 1;
		let cap_handle = match message.cap {
			Some(cap) => Some(self.insert_cap(pid, cap.endpoint, cap.rights)?),
			None => None,
		};
		Ok(Received { words: message.words, cap_handle })
	}

	/// Drop one capability handle from a process's table (revocation).
	pub fn close(&mut self, pid: usize, handle: u32) -> Result<(), IpcError> {
		if pid >= MAX_PROCESSES {
			return Err(IpcError::InvalidProcess);
		}
		let slot = handle as usize;
		if slot >= MAX_CAPS || !self.caps[pid][slot].used {
			return Err(IpcError::InvalidCapability);
		}
		self.caps[pid][slot] = CapEntry::EMPTY;
		Ok(())
	}

	/// Destroy an endpoint: every outstanding handle returns InvalidCapability
	/// or EndpointGone, and queued messages are dropped.
	pub fn destroy_endpoint(&mut self, endpoint: u8) -> Result<(), IpcError> {
		let ep = endpoint as usize;
		if ep >= MAX_ENDPOINTS || !self.endpoints[ep].used {
			return Err(IpcError::EndpointGone);
		}
		self.endpoints[ep] = EndpointState::EMPTY;
		for pid in 0..MAX_PROCESSES {
			for slot in 0..MAX_CAPS {
				if self.caps[pid][slot].used && self.caps[pid][slot].endpoint == endpoint {
					self.caps[pid][slot] = CapEntry::EMPTY;
				}
			}
		}
		Ok(())
	}

	/// Number of live capabilities for `pid` (diagnostics and tests).
	pub fn capability_count(&self, pid: usize) -> usize {
		if pid >= MAX_PROCESSES {
			return 0;
		}
		self.caps[pid].iter().filter(|c| c.used).count()
	}

	/// Rights of a handle, or None when it is invalid.
	pub fn rights_of(&self, pid: usize, handle: u32) -> Option<u32> {
		self.lookup(pid, handle).ok().map(|c| c.rights)
	}

	/// Clamp helper used by tests of rounded arithmetic.
	pub fn clamp_depth(depth: usize) -> usize {
		min(depth, QUEUE_DEPTH)
	}
}

impl Default for Ipc {
	fn default() -> Self {
		Ipc::new()
	}
}
