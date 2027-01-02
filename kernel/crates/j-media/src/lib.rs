//! J media buffer descriptors and audio DMA ring helpers (`docs/j-kernel.md`
//! parallel slice 6a).
//!
//! No_std, no-dependency and allocation-free. Metadata only: the kernel never
//! inspects payload bytes.
//!
//! - [`MediaBuffers`] is a bounded table of zero-copy buffer descriptors
//!   (handle, base/offset/length, format tag/stride, owner service token and
//!   valid byte range). A descriptor is created with an owner token carrying
//!   `OP_READ | OP_WRITE | OP_GRANT`; `grant` delegates an attenuated
//!   capability token with a subset of `OP_READ`/`OP_WRITE` to another
//!   service, `check` validates service, token, handle and op, and `revoke` /
//!   `revoke_token` / `revoke_service` / `destroy` withdraw authority.
//! - [`DmaRing`] describes an audio DMA ring: capacity in frames, frame size,
//!   read/write positions with wrap, queued/free frames, and `fill`/`consume`
//!   with bounded [`MediaError`] refusals (overflow, underflow, zero transfer).
#![cfg_attr(not(test), no_std)]

/// Descriptors the bounded table holds.
/// Interrupt-driven DAC playback, the capture ring and the DMA-BUF IOMMU
/// mapping table (j-kernel slice 6 engine port, job 00001369).
pub mod dac;

pub const MAX_DESCRIPTORS: usize = 16;
/// Grants the bounded table holds across every service.
pub const MAX_GRANTS: usize = 32;
/// Operation right: read the buffer.
pub const OP_READ: u32 = 1 << 0;
/// Operation right: write the buffer.
pub const OP_WRITE: u32 = 1 << 1;
/// Operation right: delegate an attenuated grant (owner only).
pub const OP_GRANT: u32 = 1 << 2;
/// Every data right (read and write).
pub const OP_ALL: u32 = OP_READ | OP_WRITE;
/// Every right including delegation.
pub const OP_OWNER: u32 = OP_ALL | OP_GRANT;

/// Format tag: packed signed 16-bit little-endian PCM.
pub const FORMAT_PCM_S16_LE: u32 = 0x0101;
/// Format tag: packed 32-bit float little-endian PCM.
pub const FORMAT_PCM_F32_LE: u32 = 0x0102;
/// Format tag: RGBA8 video frames.
pub const FORMAT_VIDEO_RGBA8: u32 = 0x0201;

/// Bounded media-buffer error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MediaError {
	/// No free descriptor or grant slot.
	TableFull,
	/// No descriptor has this handle.
	NoDescriptor,
	/// Descriptor geometry or valid range is invalid.
	BadRange,
	/// The token is not live for this descriptor.
	BadToken,
	/// The token belongs to another service.
	WrongService,
	/// The token lacks the right the operation needs.
	RightsDenied,
	/// A grant for this descriptor and service already exists.
	GrantExists,
	/// No such grant to revoke.
	NoGrant,
	/// The operation mask is empty or has unknown bits.
	BadOp,
	/// Ring capacity or frame size is zero.
	ZeroRing,
	/// The fill would pass the ring capacity.
	RingFull,
	/// The consume would pass the queued frames.
	RingEmpty,
	/// fill/consume asked for zero frames.
	ZeroTransfer,
}

impl MediaError {
	/// Stable short code for kernel log lines and tests.
	pub fn code(self) -> &'static str {
		match self {
			MediaError::TableFull => "JMEDIA_TABLE_FULL",
			MediaError::NoDescriptor => "JMEDIA_NO_DESCRIPTOR",
			MediaError::BadRange => "JMEDIA_BAD_RANGE",
			MediaError::BadToken => "JMEDIA_BAD_TOKEN",
			MediaError::WrongService => "JMEDIA_WRONG_SERVICE",
			MediaError::RightsDenied => "JMEDIA_RIGHTS_DENIED",
			MediaError::GrantExists => "JMEDIA_GRANT_EXISTS",
			MediaError::NoGrant => "JMEDIA_NO_GRANT",
			MediaError::BadOp => "JMEDIA_BAD_OP",
			MediaError::ZeroRing => "JMEDIA_ZERO_RING",
			MediaError::RingFull => "JMEDIA_RING_FULL",
			MediaError::RingEmpty => "JMEDIA_RING_EMPTY",
			MediaError::ZeroTransfer => "JMEDIA_ZERO_TRANSFER",
		}
	}
}

/// What a caller supplies to describe a buffer (the table assigns the handle).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BufferSpec {
	/// DMA/device base address of the buffer.
	pub base: u64,
	/// Offset from `base` to the start of the buffer.
	pub offset: u64,
	/// Buffer length in bytes (must be non-zero).
	pub length: u64,
	/// Opaque format tag (see `FORMAT_*`).
	pub format_tag: u32,
	/// Frame/line stride in bytes (0 = packed).
	pub stride: u32,
	/// Owning service id.
	pub owner: u16,
	/// First valid byte within the buffer.
	pub valid_start: u64,
	/// One past the last valid byte within the buffer.
	pub valid_end: u64,
}

/// A live buffer descriptor: metadata only, never payload bytes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BufferDesc {
	/// Kernel-assigned handle.
	pub handle: u32,
	/// DMA/device base address.
	pub base: u64,
	/// Offset from `base` to the start of the buffer.
	pub offset: u64,
	/// Buffer length in bytes.
	pub length: u64,
	/// Opaque format tag.
	pub format_tag: u32,
	/// Frame/line stride in bytes (0 = packed).
	pub stride: u32,
	/// Owning service id.
	pub owner: u16,
	/// First valid byte within the buffer.
	pub valid_start: u64,
	/// One past the last valid byte within the buffer.
	pub valid_end: u64,
}

impl BufferDesc {
	/// Bytes in the valid range.
	pub fn valid_bytes(&self) -> u64 {
		self.valid_end.saturating_sub(self.valid_start)
	}

	/// DMA address at the start of the valid range.
	pub fn valid_address(&self) -> u64 {
		self.base
			.saturating_add(self.offset)
			.saturating_add(self.valid_start)
	}
}

#[derive(Clone, Copy)]
struct DescSlot {
	used: bool,
	desc: BufferDesc,
	owner_token: u64,
}

impl DescSlot {
	const EMPTY: DescSlot = DescSlot {
		used: false,
		owner_token: 0,
		desc: BufferDesc {
			handle: 0,
			base: 0,
			offset: 0,
			length: 0,
			format_tag: 0,
			stride: 0,
			owner: 0,
			valid_start: 0,
			valid_end: 0,
		},
	};
}

#[derive(Clone, Copy)]
struct GrantSlot {
	used: bool,
	handle: u32,
	service: u16,
	token: u64,
	ops: u32,
}

impl GrantSlot {
	const EMPTY: GrantSlot = GrantSlot {
		used: false,
		handle: 0,
		service: 0,
		token: 0,
		ops: 0,
	};
}

/// The bounded buffer-descriptor and grant table.
pub struct MediaBuffers {
	descriptors: [DescSlot; MAX_DESCRIPTORS],
	grants: [GrantSlot; MAX_GRANTS],
	next_token: u64,
	next_handle: u32,
}

impl MediaBuffers {
	/// An empty table.
	pub const fn new() -> MediaBuffers {
		MediaBuffers {
			descriptors: [DescSlot::EMPTY; MAX_DESCRIPTORS],
			grants: [GrantSlot::EMPTY; MAX_GRANTS],
			next_token: 1,
			next_handle: 1,
		}
	}

	fn fresh_token(&mut self) -> u64 {
		let token = self.next_token;
		self.next_token = self.next_token.saturating_add(1);
		if self.next_token == 0 {
			self.next_token = 1;
		}
		token
	}

	fn check_spec(spec: &BufferSpec) -> Result<(), MediaError> {
		if spec.length == 0 {
			return Err(MediaError::BadRange);
		}
		if spec.valid_start > spec.valid_end || spec.valid_end > spec.length {
			return Err(MediaError::BadRange);
		}
		if spec.stride != 0 && spec.stride as u64 > spec.length {
			return Err(MediaError::BadRange);
		}
		spec.base
			.checked_add(spec.offset)
			.and_then(|at| at.checked_add(spec.length))
			.ok_or(MediaError::BadRange)?;
		Ok(())
	}

	fn find_desc(&self, handle: u32) -> Option<usize> {
		self.descriptors
			.iter()
			.position(|d| d.used && d.desc.handle == handle)
	}

	fn grant_slot_for(&self, handle: u32, service: u16) -> Option<usize> {
		self.grants
			.iter()
			.position(|g| g.used && g.handle == handle && g.service == service)
	}

	fn grant_slot_for_token(&self, token: u64) -> Option<usize> {
		self.grants.iter().position(|g| g.used && g.token == token)
	}

	/// Create a descriptor owned by `spec.owner` and return `(handle, owner_token)`.
	/// The owner token carries `OP_READ | OP_WRITE | OP_GRANT`.
	pub fn create(&mut self, spec: BufferSpec) -> Result<(u32, u64), MediaError> {
		Self::check_spec(&spec)?;
		let slot = self
			.descriptors
			.iter()
			.position(|d| !d.used)
			.ok_or(MediaError::TableFull)?;
		let handle = self.next_handle;
		self.next_handle = self.next_handle.saturating_add(1);
		let token = self.fresh_token();
		self.descriptors[slot] = DescSlot {
			used: true,
			owner_token: token,
			desc: BufferDesc {
				handle,
				base: spec.base,
				offset: spec.offset,
				length: spec.length,
				format_tag: spec.format_tag,
				stride: spec.stride,
				owner: spec.owner,
				valid_start: spec.valid_start,
				valid_end: spec.valid_end,
			},
		};
		Ok((handle, token))
	}

	/// Delegate an attenuated grant (`ops` must be a non-empty subset of
	/// `OP_READ | OP_WRITE`) to `to_service`, returning its fresh token. The
	/// caller token must be the owner token or a grant carrying `OP_GRANT`;
	/// delegated grants never carry `OP_GRANT` themselves.
	pub fn grant(
		&mut self,
		caller_token: u64,
		handle: u32,
		to_service: u16,
		ops: u32,
	) -> Result<u64, MediaError> {
		if ops == 0 || ops & !OP_ALL != 0 {
			return Err(MediaError::BadOp);
		}
		let slot = self.find_desc(handle).ok_or(MediaError::NoDescriptor)?;
		let owner_token = self.descriptors[slot].owner_token;
		let caller_ops = if caller_token != 0 && caller_token == owner_token {
			OP_OWNER
		}
		else if let Some(gi) = self.grant_slot_for_token(caller_token) {
			if self.grants[gi].handle != handle {
				return Err(MediaError::BadToken);
			}
			self.grants[gi].ops
		}
		else {
			return Err(MediaError::BadToken);
		};
		if caller_ops & OP_GRANT == 0 {
			return Err(MediaError::RightsDenied);
		}
		let clipped = ops & caller_ops & OP_ALL;
		if clipped == 0 {
			return Err(MediaError::RightsDenied);
		}
		if self.grant_slot_for(handle, to_service).is_some() {
			return Err(MediaError::GrantExists);
		}
		let gslot = self
			.grants
			.iter()
			.position(|g| !g.used)
			.ok_or(MediaError::TableFull)?;
		let token = self.fresh_token();
		self.grants[gslot] = GrantSlot {
			used: true,
			handle,
			service: to_service,
			token,
			ops: clipped,
		};
		Ok(token)
	}

	fn lookup_slot(
		&self,
		service: u16,
		token: u64,
		handle: u32,
		op: u32,
	) -> Result<usize, MediaError> {
		if op == 0 || op & !OP_ALL != 0 {
			return Err(MediaError::BadOp);
		}
		let slot = self.find_desc(handle).ok_or(MediaError::NoDescriptor)?;
		let desc = &self.descriptors[slot];
		if token != 0 && token == desc.owner_token {
			if service != desc.desc.owner {
				return Err(MediaError::WrongService);
			}
			return Ok(slot);
		}
		let grant = match self
			.grants
			.iter()
			.find(|g| g.used && g.token == token && g.handle == handle)
		{
			Some(g) => g,
			None => return Err(MediaError::BadToken),
		};
		if grant.service != service {
			return Err(MediaError::WrongService);
		}
		if grant.ops & op != op {
			return Err(MediaError::RightsDenied);
		}
		Ok(slot)
	}

	/// Check that `service` holds `token` for `handle` with `op` (a non-empty
	/// subset of `OP_READ | OP_WRITE`) and return the descriptor metadata.
	pub fn check(
		&self,
		service: u16,
		token: u64,
		handle: u32,
		op: u32,
	) -> Result<&BufferDesc, MediaError> {
		let slot = self.lookup_slot(service, token, handle, op)?;
		Ok(&self.descriptors[slot].desc)
	}

	/// Mark the valid byte range of a descriptor (needs `OP_WRITE`).
	pub fn update_valid_range(
		&mut self,
		service: u16,
		token: u64,
		handle: u32,
		valid_start: u64,
		valid_end: u64,
	) -> Result<(), MediaError> {
		let slot = self.lookup_slot(service, token, handle, OP_WRITE)?;
		let length = self.descriptors[slot].desc.length;
		if valid_start > valid_end || valid_end > length {
			return Err(MediaError::BadRange);
		}
		self.descriptors[slot].desc.valid_start = valid_start;
		self.descriptors[slot].desc.valid_end = valid_end;
		Ok(())
	}

	/// Drop the grant for `(handle, service)`.
	pub fn revoke(&mut self, handle: u32, service: u16) -> Result<(), MediaError> {
		let slot = self.grant_slot_for(handle, service).ok_or(MediaError::NoGrant)?;
		self.grants[slot] = GrantSlot::EMPTY;
		Ok(())
	}

	/// Drop one grant by its token.
	pub fn revoke_token(&mut self, token: u64) -> Result<(), MediaError> {
		let slot = self.grant_slot_for_token(token).ok_or(MediaError::BadToken)?;
		self.grants[slot] = GrantSlot::EMPTY;
		Ok(())
	}

	/// Drop every grant held by `service`, returning how many were revoked.
	pub fn revoke_service(&mut self, service: u16) -> usize {
		let mut count = 0;
		for g in self.grants.iter_mut() {
			if g.used && g.service == service {
				*g = GrantSlot::EMPTY;
				count += 1;
			}
		}
		count
	}

	/// Destroy a descriptor (owner token only): revokes every grant and frees
	/// the slot (the next `create` reuses the lowest free slot).
	pub fn destroy(&mut self, caller_token: u64, handle: u32) -> Result<(), MediaError> {
		let slot = self.find_desc(handle).ok_or(MediaError::NoDescriptor)?;
		if caller_token != 0 && caller_token == self.descriptors[slot].owner_token {
			for g in self.grants.iter_mut() {
				if g.used && g.handle == handle {
					*g = GrantSlot::EMPTY;
				}
			}
			self.descriptors[slot] = DescSlot::EMPTY;
			return Ok(());
		}
		if self.grants.iter().any(|g| g.used && g.token == caller_token) {
			return Err(MediaError::RightsDenied);
		}
		Err(MediaError::BadToken)
	}

	/// Descriptor metadata for `handle`.
	pub fn desc(&self, handle: u32) -> Option<&BufferDesc> {
		self.find_desc(handle).map(|i| &self.descriptors[i].desc)
	}

	/// How many grants a descriptor has.
	pub fn grants_of(&self, handle: u32) -> usize {
		self.grants
			.iter()
			.filter(|g| g.used && g.handle == handle)
			.count()
	}

	/// Operations a live grant token carries.
	pub fn grant_ops(&self, token: u64) -> Option<u32> {
		self.grants
			.iter()
			.find(|g| g.used && g.token == token)
			.map(|g| g.ops)
	}

	/// Number of live descriptors.
	pub fn descriptor_count(&self) -> usize {
		self.descriptors.iter().filter(|d| d.used).count()
	}

	/// Number of live grants.
	pub fn grant_count(&self) -> usize {
		self.grants.iter().filter(|g| g.used).count()
	}

	/// Deterministic slot-order iteration over the live descriptors.
	pub fn iter(&self) -> DescriptorIter<'_> {
		DescriptorIter {
			buffers: self,
			index: 0,
		}
	}
}

impl Default for MediaBuffers {
	fn default() -> Self {
		Self::new()
	}
}

/// Deterministic slot-order iterator over live descriptors.
pub struct DescriptorIter<'a> {
	buffers: &'a MediaBuffers,
	index: usize,
}

impl<'a> Iterator for DescriptorIter<'a> {
	type Item = &'a BufferDesc;

	fn next(&mut self) -> Option<&'a BufferDesc> {
		while self.index < MAX_DESCRIPTORS {
			let slot = &self.buffers.descriptors[self.index];
			self.index += 1;
			if slot.used {
				return Some(&slot.desc);
			}
		}
		None
	}
}

/// An audio DMA ring descriptor: capacity in frames, frame size and the
/// producer/consumer positions with wrap.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DmaRing {
	capacity: u32,
	frame_size: u32,
	read_pos: u32,
	write_pos: u32,
	queued: u32,
}

impl DmaRing {
	/// Create a ring over `capacity_frames` frames of `frame_size` bytes.
	pub fn new(capacity_frames: u32, frame_size: u32) -> Result<DmaRing, MediaError> {
		if capacity_frames == 0 || frame_size == 0 {
			return Err(MediaError::ZeroRing);
		}
		Ok(DmaRing {
			capacity: capacity_frames,
			frame_size,
			read_pos: 0,
			write_pos: 0,
			queued: 0,
		})
	}

	/// Ring capacity in frames.
	pub fn capacity_frames(&self) -> u32 {
		self.capacity
	}

	/// Bytes per frame.
	pub fn frame_size(&self) -> u32 {
		self.frame_size
	}

	/// Next frame the producer will fill (wraps modulo capacity).
	pub fn write_pos(&self) -> u32 {
		self.write_pos
	}

	/// Next frame the consumer will read (wraps modulo capacity).
	pub fn read_pos(&self) -> u32 {
		self.read_pos
	}

	/// Frames queued for the consumer.
	pub fn queued_frames(&self) -> u32 {
		self.queued
	}

	/// Frames the producer may still fill.
	pub fn free_frames(&self) -> u32 {
		self.capacity - self.queued
	}

	/// True when the ring is full.
	pub fn is_full(&self) -> bool {
		self.queued == self.capacity
	}

	/// True when the ring is empty.
	pub fn is_empty(&self) -> bool {
		self.queued == 0
	}

	/// Bytes currently queued.
	pub fn bytes_queued(&self) -> u64 {
		self.queued as u64 * self.frame_size as u64
	}

	/// Byte offset of `frame` within the ring; refuses a frame at or past
	/// capacity.
	pub fn frame_offset(&self, frame: u32) -> Result<u64, MediaError> {
		if frame >= self.capacity {
			return Err(MediaError::BadRange);
		}
		Ok(frame as u64 * self.frame_size as u64)
	}

	fn advance(&self, pos: u32, frames: u32) -> u32 {
		let next = (pos as u64 + frames as u64) % self.capacity as u64;
		next as u32
	}

	/// Queue `frames` filled by the producer; refuses zero, overflow past the
	/// ring capacity (`RingFull`) and leaves the ring unchanged on refusal.
	/// Returns the new write position.
	pub fn fill(&mut self, frames: u32) -> Result<u32, MediaError> {
		if frames == 0 {
			return Err(MediaError::ZeroTransfer);
		}
		if frames > self.free_frames() {
			return Err(MediaError::RingFull);
		}
		self.write_pos = self.advance(self.write_pos, frames);
		self.queued += frames;
		Ok(self.write_pos)
	}

	/// Alias for `fill`: queue frames from the producer.
	pub fn queue(&mut self, frames: u32) -> Result<u32, MediaError> {
		self.fill(frames)
	}

	/// Consume `frames` read by the consumer; refuses zero, underflow past the
	/// queued frames (`RingEmpty`) and leaves the ring unchanged on refusal.
	/// Returns the new read position.
	pub fn consume(&mut self, frames: u32) -> Result<u32, MediaError> {
		if frames == 0 {
			return Err(MediaError::ZeroTransfer);
		}
		if frames > self.queued {
			return Err(MediaError::RingEmpty);
		}
		self.read_pos = self.advance(self.read_pos, frames);
		self.queued -= frames;
		Ok(self.read_pos)
	}
}

// ---------------------------------------------------------------------------
// Slice 6: device power states and the media clock.
// ---------------------------------------------------------------------------

/// Power state of a granted media device or service.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PowerState {
	/// The device is clocked and serving streams.
	Active,
	/// No stream for a tick, still clocked.
	Idle,
	/// Idle past the suspend window: the device clock is stopped.
	Suspended,
}

impl PowerState {
	/// Stable short name for kernel log lines and tests.
	pub fn name(self) -> &'static str {
		match self {
			PowerState::Active => "active",
			PowerState::Idle => "idle",
			PowerState::Suspended => "suspended",
		}
	}
}

/// The media device power policy: activity keeps the device Active, an idle
/// timer moves it through Idle to Suspended, and any activity or an explicit
/// resume brings the clock back.
#[derive(Clone, Copy, Debug)]
pub struct DevicePower {
	state: PowerState,
	idle_ticks: u32,
	idle_suspend_after: u32,
	transitions: u32,
}

impl DevicePower {
	/// A device that suspends after `idle_suspend_after` idle ticks.
	pub fn new(idle_suspend_after: u32) -> Result<DevicePower, MediaError> {
		if idle_suspend_after == 0 {
			return Err(MediaError::BadRange);
		}
		Ok(DevicePower {
			state: PowerState::Active,
			idle_ticks: 0,
			idle_suspend_after,
			transitions: 0,
		})
	}

	/// Current power state.
	pub fn state(&self) -> PowerState {
		self.state
	}

	/// Idle ticks since the last activity.
	pub fn idle_ticks(&self) -> u32 {
		self.idle_ticks
	}

	/// State changes made so far.
	pub fn transitions(&self) -> u32 {
		self.transitions
	}

	fn enter(&mut self, next: PowerState) {
		if next != self.state {
			self.state = next;
			self.transitions = self.transitions.saturating_add(1);
		}
	}

	/// Mark stream activity: the device is Active and the idle timer resets.
	pub fn activity(&mut self) -> PowerState {
		self.idle_ticks = 0;
		self.enter(PowerState::Active);
		self.state
	}

	/// Advance one tick with no activity; returns the new state.
	pub fn tick(&mut self) -> PowerState {
		if self.state == PowerState::Suspended {
			return self.state;
		}
		self.idle_ticks = self.idle_ticks.saturating_add(1);
		if self.idle_ticks >= self.idle_suspend_after {
			self.enter(PowerState::Suspended);
		}
		else {
			self.enter(PowerState::Idle);
		}
		self.state
	}

	/// Suspend explicitly (e.g. device close); a suspended device stays so.
	pub fn suspend(&mut self) -> PowerState {
		self.enter(PowerState::Suspended);
		self.state
	}

	/// Resume explicitly; the device is Active with the idle timer reset.
	pub fn resume(&mut self) -> PowerState {
		self.idle_ticks = 0;
		self.enter(PowerState::Active);
		self.state
	}
}

/// A monotonic media clock: sample rate plus the frame position the streams
/// have advanced to.
#[derive(Clone, Copy, Debug)]
pub struct MediaClock {
	rate_hz: u32,
	frame: u64,
	transitions: u32,
}

impl MediaClock {
	/// A clock at `rate_hz` frames per second, at frame 0.
	pub fn new(rate_hz: u32) -> Result<MediaClock, MediaError> {
		if rate_hz == 0 {
			return Err(MediaError::BadRange);
		}
		Ok(MediaClock { rate_hz, frame: 0, transitions: 0 })
	}

	/// Frame rate in Hz.
	pub fn rate_hz(&self) -> u32 {
		self.rate_hz
	}

	/// Current frame position.
	pub fn frame(&self) -> u64 {
		self.frame
	}

	/// Advance by `frames` and return the new position.
	pub fn advance(&mut self, frames: u32) -> u64 {
		self.frame = self.frame.saturating_add(frames as u64);
		self.transitions = self.transitions.saturating_add(1);
		self.frame
	}

	/// Nanoseconds `frames` frames last at this rate.
	pub fn duration_ns(&self, frames: u32) -> u64 {
		((frames as u64).saturating_mul(1_000_000_000)) / (self.rate_hz as u64)
	}

	/// Frames covering `nanoseconds` at this rate.
	pub fn frames_for_ns(&self, nanoseconds: u64) -> u64 {
		(nanoseconds.saturating_mul(self.rate_hz as u64)) / 1_000_000_000
	}

	/// Restart at frame 0.
	pub fn reset(&mut self) {
		self.frame = 0;
		self.transitions = self.transitions.saturating_add(1);
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn spec(owner: u16) -> BufferSpec {
		BufferSpec {
			base: 0x1_0000_0000,
			offset: 0x1000,
			length: 4096,
			format_tag: FORMAT_PCM_S16_LE,
			stride: 0,
			owner,
			valid_start: 0,
			valid_end: 4096,
		}
	}

	#[test]
	fn buffer_descriptor_grant_check_revoke_across_services() {
		let mut table = MediaBuffers::new();
		let (h, owner) = table.create(spec(1)).expect("create");
		let d = table.check(1, owner, h, OP_READ).expect("owner read");
		assert_eq!(d.owner, 1);
		assert_eq!(d.length, 4096);
		assert_eq!(d.format_tag, FORMAT_PCM_S16_LE);
		assert_eq!(d.valid_bytes(), 4096);
		assert_eq!(d.valid_address(), 0x1_0000_0000 + 0x1000);
		assert!(table.check(1, owner, h, OP_WRITE).is_ok());
		let t2 = table.grant(owner, h, 2, OP_READ).expect("grant read");
		assert!(table.check(2, t2, h, OP_READ).is_ok());
		assert_eq!(
			table.check(2, t2, h, OP_WRITE).map(|_| ()),
			Err(MediaError::RightsDenied)
		);
		assert_eq!(
			table.check(3, t2, h, OP_READ).map(|_| ()),
			Err(MediaError::WrongService)
		);
		assert_eq!(
			table.check(2, 999_999, h, OP_READ).map(|_| ()),
			Err(MediaError::BadToken)
		);
		assert_eq!(
			table.check(1, owner, h, 0).map(|_| ()),
			Err(MediaError::BadOp)
		);
		assert_eq!(
			table.check(1, owner, 999, OP_READ).map(|_| ()),
			Err(MediaError::NoDescriptor)
		);
		assert_eq!(table.grant(owner, h, 2, OP_READ), Err(MediaError::GrantExists));
		assert_eq!(table.grant_count(), 1);
		assert_eq!(table.grants_of(h), 1);
		assert_eq!(table.grant_ops(t2), Some(OP_READ));
		table.revoke(h, 2).expect("revoke");
		assert_eq!(table.grant_ops(t2), None);
		assert_eq!(
			table.check(2, t2, h, OP_READ).map(|_| ()),
			Err(MediaError::BadToken)
		);
		assert_eq!(table.revoke(h, 2), Err(MediaError::NoGrant));
		assert!(table.check(1, owner, h, OP_READ).is_ok());
	}

	#[test]
	fn attenuated_token_refuses_wider_ops_and_delegation() {
		let mut table = MediaBuffers::new();
		let (h, owner) = table.create(spec(1)).expect("create");
		let ro = table.grant(owner, h, 2, OP_READ).expect("grant ro");
		assert_eq!(table.grant_ops(ro), Some(OP_READ));
		assert_eq!(table.grant(ro, h, 3, OP_READ), Err(MediaError::RightsDenied));
		assert_eq!(table.grant(owner, h, 3, OP_GRANT), Err(MediaError::BadOp));
		assert_eq!(table.grant(owner, h, 3, 0), Err(MediaError::BadOp));
		assert_eq!(table.grant(owner, h, 3, 0x80), Err(MediaError::BadOp));
		let rw = table.grant(owner, h, 4, OP_ALL).expect("grant rw");
		assert_eq!(table.grant_ops(rw), Some(OP_ALL));
		assert!(table.check(4, rw, h, OP_WRITE).is_ok());
		table.revoke_token(rw).expect("revoke token");
		assert_eq!(table.revoke_token(rw), Err(MediaError::BadToken));
		assert_eq!(
			table.check(4, rw, h, OP_WRITE).map(|_| ()),
			Err(MediaError::BadToken)
		);
	}

	#[test]
	fn revoke_service_and_destroy_free_descriptors() {
		let mut table = MediaBuffers::new();
		let (h1, owner1) = table.create(spec(1)).expect("create h1");
		let (h2, owner2) = table.create(spec(1)).expect("create h2");
		let s2a = table.grant(owner1, h1, 2, OP_READ).expect("grant 2a");
		let s2b = table.grant(owner2, h2, 2, OP_READ).expect("grant 2b");
		let s3 = table.grant(owner1, h1, 3, OP_WRITE).expect("grant 3");
		assert_eq!(table.revoke_service(2), 2);
		assert_eq!(table.revoke_service(2), 0);
		assert_eq!(
			table.check(2, s2a, h1, OP_READ).map(|_| ()),
			Err(MediaError::BadToken)
		);
		assert_eq!(
			table.check(2, s2b, h2, OP_READ).map(|_| ()),
			Err(MediaError::BadToken)
		);
		assert!(table.check(3, s3, h1, OP_WRITE).is_ok());
		assert_eq!(table.destroy(s3, h1), Err(MediaError::RightsDenied));
		assert_eq!(table.grant_count(), 1);
		table.destroy(owner1, h1).expect("destroy h1");
		assert_eq!(table.grant_count(), 0);
		assert!(table.desc(h1).is_none());
		assert_eq!(
			table.check(3, s3, h1, OP_WRITE).map(|_| ()),
			Err(MediaError::NoDescriptor)
		);
		assert_eq!(table.destroy(owner1, h1), Err(MediaError::NoDescriptor));
		assert!(table.desc(h2).is_some());
		assert_eq!(table.descriptor_count(), 1);
	}

	#[test]
	fn descriptor_table_full_is_refused() {
		let mut table = MediaBuffers::new();
		for i in 0..MAX_DESCRIPTORS {
			assert!(table.create(spec(1)).is_ok(), "slot {}", i);
		}
		assert_eq!(table.descriptor_count(), MAX_DESCRIPTORS);
		assert_eq!(
			table.create(spec(1)).unwrap_err(),
			MediaError::TableFull
		);
	}

	#[test]
	fn grant_table_full_is_refused() {
		let mut table = MediaBuffers::new();
		let (h, owner) = table.create(spec(1)).expect("create");
		for svc in 2..(2 + MAX_GRANTS as u16) {
			assert!(table.grant(owner, h, svc, OP_READ).is_ok(), "service {}", svc);
		}
		assert_eq!(table.grant_count(), MAX_GRANTS);
		assert_eq!(
			table.grant(owner, h, 200, OP_READ).unwrap_err(),
			MediaError::TableFull
		);
	}

	#[test]
	fn deterministic_descriptor_iteration() {
		let mut table = MediaBuffers::new();
		let (a, oa) = table.create(spec(1)).expect("create a");
		let (b, _ob) = table.create(spec(1)).expect("create b");
		let (c, _oc) = table.create(spec(1)).expect("create c");
		table.destroy(oa, a).expect("destroy a");
		let (d, _od) = table.create(spec(1)).expect("create d");
		let mut handles = [0u32; 3];
		let mut seen = 0usize;
		for desc in table.iter() {
			assert_eq!(table.desc(desc.handle).map(|x| x.handle), Some(desc.handle));
			if seen < handles.len() {
				handles[seen] = desc.handle;
			}
			seen += 1;
		}
		assert_eq!(seen, 3);
		// First-fit: d reuses a's slot 0, so slot order is d, b, c.
		assert_eq!(handles, [d, b, c]);
		assert_ne!(d, a);
		assert_eq!(table.descriptor_count(), 3);
	}

	#[test]
	fn valid_range_updates_require_write() {
		let mut table = MediaBuffers::new();
		let (h, owner) = table
			.create(BufferSpec {
				valid_start: 0,
				valid_end: 0,
				..spec(1)
			})
			.expect("create");
		let ro = table.grant(owner, h, 2, OP_READ).expect("grant ro");
		assert_eq!(
			table.update_valid_range(2, ro, h, 0, 1024),
			Err(MediaError::RightsDenied)
		);
		table
			.update_valid_range(1, owner, h, 512, 1536)
			.expect("update range");
		let d = table.check(1, owner, h, OP_READ).expect("read desc");
		assert_eq!((d.valid_start, d.valid_end), (512, 1536));
		assert_eq!(d.valid_bytes(), 1024);
		assert_eq!(d.valid_address(), 0x1_0000_0000 + 0x1000 + 512);
		assert_eq!(
			table.update_valid_range(1, owner, h, 512, 8192),
			Err(MediaError::BadRange)
		);
		assert_eq!(
			table.update_valid_range(1, owner, h, 1024, 512),
			Err(MediaError::BadRange)
		);
	}

	#[test]
	fn bad_buffer_specs_are_refused() {
		let mut table = MediaBuffers::new();
		let base = spec(1);
		let cases = [
			BufferSpec {
				length: 0,
				valid_start: 0,
				valid_end: 0,
				..base
			},
			BufferSpec {
				valid_start: 10,
				valid_end: 5,
				..base
			},
			BufferSpec {
				valid_end: 8192,
				..base
			},
			BufferSpec {
				base: u64::MAX - 4,
				offset: 8,
				length: 16,
				valid_start: 0,
				valid_end: 16,
				..base
			},
			BufferSpec {
				base: u64::MAX - 4,
				offset: 0,
				length: 16,
				valid_start: 0,
				valid_end: 16,
				..base
			},
			BufferSpec { stride: 8192, ..base },
		];
		for (i, c) in cases.iter().enumerate() {
			assert_eq!(table.create(*c).unwrap_err(), MediaError::BadRange, "case {}", i);
		}
		assert_eq!(table.descriptor_count(), 0);
	}

	#[test]
	fn dma_ring_fill_consume_wrap_and_errors() {
		assert_eq!(DmaRing::new(0, 4).unwrap_err(), MediaError::ZeroRing);
		assert_eq!(DmaRing::new(8, 0).unwrap_err(), MediaError::ZeroRing);
		let mut ring = DmaRing::new(8, 4).expect("ring");
		assert_eq!((ring.capacity_frames(), ring.frame_size()), (8, 4));
		assert_eq!(
			(ring.read_pos(), ring.write_pos(), ring.queued_frames(), ring.free_frames()),
			(0, 0, 0, 8)
		);
		assert!(ring.is_empty() && !ring.is_full());
		assert_eq!(ring.frame_offset(7), Ok(28));
		assert_eq!(ring.frame_offset(8), Err(MediaError::BadRange));
		assert_eq!(ring.fill(0), Err(MediaError::ZeroTransfer));
		assert_eq!(ring.queue(0), Err(MediaError::ZeroTransfer));
		assert_eq!(ring.consume(0), Err(MediaError::ZeroTransfer));
		assert_eq!(ring.consume(1), Err(MediaError::RingEmpty));
		assert_eq!(ring.fill(3), Ok(3));
		assert_eq!(
			(ring.write_pos(), ring.queued_frames(), ring.free_frames()),
			(3, 3, 5)
		);
		assert_eq!(ring.bytes_queued(), 12);
		assert_eq!(ring.queue(6), Err(MediaError::RingFull));
		assert_eq!((ring.write_pos(), ring.queued_frames()), (3, 3));
		assert_eq!(ring.fill(5), Ok(0));
		assert!(ring.is_full());
		assert_eq!(ring.fill(1), Err(MediaError::RingFull));
		assert_eq!(ring.consume(3), Ok(3));
		assert_eq!((ring.read_pos(), ring.queued_frames()), (3, 5));
		assert_eq!(ring.consume(6), Err(MediaError::RingEmpty));
		assert_eq!((ring.read_pos(), ring.queued_frames()), (3, 5));
		assert_eq!(ring.consume(5), Ok(0));
		assert!(ring.is_empty());
		assert_eq!(ring.consume(1), Err(MediaError::RingEmpty));
	}

	#[test]
	fn dma_ring_wraps_across_cycles() {
		let mut ring = DmaRing::new(4, 2).expect("ring");
		assert_eq!(ring.fill(3), Ok(3));
		assert_eq!(ring.consume(2), Ok(2));
		assert_eq!(ring.fill(3), Ok(2));
		assert!(ring.is_full());
		assert_eq!(ring.fill(1), Err(MediaError::RingFull));
		assert_eq!(ring.consume(4), Ok(2));
		assert!(ring.is_empty());

		let mut ring = DmaRing::new(4, 2).expect("ring");
		let mut total = 0u32;
		for cycle in 0..10u32 {
			let n = if cycle % 2 == 0 { 2 } else { 1 };
			assert!(ring.free_frames() >= n, "cycle {} free", cycle);
			assert_eq!(ring.fill(n), Ok((total + n) % 4));
			assert_eq!(ring.bytes_queued(), ring.queued_frames() as u64 * 2);
			assert_eq!(ring.consume(n), Ok((total + n) % 4));
			assert!(ring.is_empty());
			total += n;
		}
		assert_eq!(total, 15);
		assert_eq!((ring.read_pos(), ring.write_pos()), (3, 3));
	}
}

#[cfg(test)]
mod slice6_tests {
	use super::*;

	#[test]
	fn power_state_idles_then_suspends_and_resumes() {
		assert_eq!(DevicePower::new(0).unwrap_err(), MediaError::BadRange);
		let mut power = DevicePower::new(3).expect("power");
		assert_eq!(power.state(), PowerState::Active);
		assert_eq!(power.state().name(), "active");
		assert_eq!(power.idle_ticks(), 0);
		assert_eq!(power.tick(), PowerState::Idle);
		assert_eq!(power.idle_ticks(), 1);
		// Activity resets the idle timer and keeps the device active.
		assert_eq!(power.activity(), PowerState::Active);
		assert_eq!(power.idle_ticks(), 0);
		// Three idle ticks suspend the device; further ticks leave it so.
		assert_eq!(power.tick(), PowerState::Idle);
		assert_eq!(power.tick(), PowerState::Idle);
		assert_eq!(power.tick(), PowerState::Suspended);
		assert_eq!(power.tick(), PowerState::Suspended);
		assert_eq!(power.state().name(), "suspended");
		let suspended_transitions = power.transitions();
		assert_eq!(power.tick(), PowerState::Suspended);
		assert_eq!(power.transitions(), suspended_transitions);
		// Resume (or activity) brings the clock back with a transition.
		assert_eq!(power.resume(), PowerState::Active);
		assert_eq!(power.idle_ticks(), 0);
		assert!(power.transitions() > suspended_transitions);
		// Explicit suspend counts once; a repeat is a no-op.
		let before = power.transitions();
		assert_eq!(power.suspend(), PowerState::Suspended);
		assert_eq!(power.suspend(), PowerState::Suspended);
		assert_eq!(power.transitions(), before + 1);
		assert_eq!(power.activity(), PowerState::Active);
	}

	#[test]
	fn media_clock_advances_and_converts_frames_and_nanoseconds() {
		assert_eq!(MediaClock::new(0).unwrap_err(), MediaError::BadRange);
		let mut clock = MediaClock::new(48000).expect("clock");
		assert_eq!(clock.rate_hz(), 48000);
		assert_eq!(clock.frame(), 0);
		assert_eq!(clock.duration_ns(48000), 1_000_000_000);
		assert_eq!(clock.duration_ns(960), 20_000_000);
		assert_eq!(clock.frames_for_ns(1_000_000_000), 48000);
		assert_eq!(clock.frames_for_ns(20_000_000), 960);
		assert_eq!(clock.advance(480), 480);
		assert_eq!(clock.advance(480), 960);
		assert_eq!(clock.frame(), 960);
		// A 44.1 kHz clock converts independently of the frame position.
		let hi = MediaClock::new(44100).expect("clock");
		assert_eq!(hi.duration_ns(441), 10_000_000);
		assert_eq!(hi.frames_for_ns(10_000_000), 441);
		clock.reset();
		assert_eq!(clock.frame(), 0);
		// Saturation: a huge advance never wraps.
		let mut big = MediaClock::new(1).expect("clock");
		big.advance(u32::MAX);
		big.advance(u32::MAX);
		assert!(big.frame() >= u32::MAX as u64);
	}
}
