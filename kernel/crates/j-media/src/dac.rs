//! Interrupt-driven audio device mechanisms for the media service (j-kernel
//! slice 6 engine port, job 00001369): an interrupt-driven DAC playback ring
//! with period interrupts and underrun handling, a capture ring gated by the
//! service's capture grant, and the DMA-BUF IOMMU mapping table behind the
//! media syscalls' zero-copy buffer sharing.
//!
//! No device register is touched here: the mechanisms are bounded,
//! allocation-free and host-tested over the existing [`DmaRing`], so the QEMU
//! proof and the real virtio-snd/HDA driver service share the exact
//! period/underrun/IOMMU rules. Every refusal is a typed [`MediaError`].
use crate::{
	BufferSpec, DmaRing, MediaBuffers, MediaError, FORMAT_PCM_F32_LE, FORMAT_PCM_S16_LE, OP_READ,
	OP_WRITE,
};

/// Largest DAC ring in frames.
pub const MAX_DAC_RING_FRAMES: u32 = 4096;
/// Largest capture ring in frames.
pub const MAX_CAPTURE_FRAMES: u32 = 1024;
/// Lowest supported sample rate.
pub const MIN_RATE_HZ: u32 = 8_000;
/// Highest supported sample rate.
pub const MAX_RATE_HZ: u32 = 192_000;
/// Largest single queue/push transfer in frames.
pub const MAX_TRANSFER_FRAMES: u32 = 1024;
/// Largest frame size in bytes (8 channels x 4-byte float).
pub const MAX_FRAME_SIZE: u32 = 32;
/// Bounded IOMMU mapping table.
pub const MAX_IOMMU_ENTRIES: usize = 16;
/// Largest single IOMMU mapping in bytes.
pub const MAX_IOMMU_LENGTH: u64 = 64 * 1024 * 1024;
/// IOMMU page granule: mappings start and end on a page boundary.
pub const PAGE_BYTES: u64 = 4096;

/// What one period interrupt did.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IrqOutcome {
	/// A full period played from the DMA ring.
	Played {
		/// Frames consumed from the ring.
		frames: u32,
	},
	/// The ring ran short: the available frames played, the rest of the period
	/// was silence and an underrun was counted.
	Underrun {
		/// Frames consumed from the ring (may be 0).
		frames: u32,
		/// Silent frames that padded the period.
		silence: u32,
	},
}

/// The DAC's observable counters.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DacStatus {
	/// Whether the DAC is started.
	pub running: bool,
	/// Period interrupts handled.
	pub irqs: u32,
	/// Complete periods played.
	pub periods: u32,
	/// Frames played from the ring.
	pub played_frames: u64,
	/// Frames of underrun silence emitted.
	pub silence_frames: u64,
	/// Period interrupts that ran short.
	pub underruns: u32,
	/// Frames currently queued in the DMA ring.
	pub queued_frames: u32,
}

/// An interrupt-driven DAC: one DMA ring, drained one period per interrupt.
pub struct AudioDac {
	ring: DmaRing,
	rate_hz: u32,
	period_frames: u32,
	format: u32,
	running: bool,
	irqs: u32,
	periods: u32,
	played_frames: u64,
	silence_frames: u64,
	underruns: u32,
}

impl AudioDac {
	/// Build a DAC for `rate_hz` and PCM `format`. The period must fit at
	/// least twice in the ring (two periods queued ahead of the interrupt
	/// keeps playback gapless), so `period_frames <= capacity_frames / 2`.
	pub fn new(
		rate_hz: u32,
		capacity_frames: u32,
		frame_size: u32,
		period_frames: u32,
		format: u32,
	) -> Result<AudioDac, MediaError> {
		if !(MIN_RATE_HZ..=MAX_RATE_HZ).contains(&rate_hz)
			|| (format != FORMAT_PCM_S16_LE && format != FORMAT_PCM_F32_LE)
		{
			return Err(MediaError::BadRange);
		}
		if capacity_frames == 0 || capacity_frames > MAX_DAC_RING_FRAMES {
			return Err(MediaError::ZeroRing);
		}
		if frame_size == 0 || frame_size > MAX_FRAME_SIZE {
			return Err(MediaError::BadRange);
		}
		if period_frames == 0 || period_frames > capacity_frames / 2 {
			return Err(MediaError::BadRange);
		}
		let ring = DmaRing::new(capacity_frames, frame_size)?;
		Ok(AudioDac {
			ring,
			rate_hz,
			period_frames,
			format,
			running: false,
			irqs: 0,
			periods: 0,
			played_frames: 0,
			silence_frames: 0,
			underruns: 0,
		})
	}

	/// Configured sample rate.
	pub fn rate_hz(&self) -> u32 {
		self.rate_hz
	}

	/// Frames drained per period interrupt.
	pub fn period_frames(&self) -> u32 {
		self.period_frames
	}

	/// PCM format tag.
	pub fn format(&self) -> u32 {
		self.format
	}

	/// Start the DAC (the period interrupts are the caller's device IRQ).
	pub fn start(&mut self) -> Result<(), MediaError> {
		if self.running {
			return Err(MediaError::BadOp);
		}
		self.running = true;
		Ok(())
	}

	/// Stop the DAC; queued frames stay queued.
	pub fn stop(&mut self) {
		self.running = false;
	}

	/// Whether the DAC is started.
	pub fn is_running(&self) -> bool {
		self.running
	}

	/// Queue up to `frames` from the service's PCM buffer into the DMA ring.
	/// Bounded by the ring's free space (the full amount requested when it
	/// fits, `RingFull` when none does); a stopped DAC refuses (`BadOp`).
	pub fn queue(&mut self, frames: u32) -> Result<u32, MediaError> {
		if !self.running {
			return Err(MediaError::BadOp);
		}
		if frames == 0 || frames > MAX_TRANSFER_FRAMES {
			return Err(MediaError::ZeroTransfer);
		}
		let n = frames.min(self.ring.free_frames());
		if n == 0 {
			return Err(MediaError::RingFull);
		}
		self.ring.queue(n)?;
		Ok(n)
	}

	/// One period interrupt: drain up to `period_frames` from the ring. A
	/// short ring is an underrun: the available frames play, the remainder of
	/// the period is silence and the underrun is counted (never a panic, never
	/// a stalled interrupt).
	pub fn tick_irq(&mut self) -> Result<IrqOutcome, MediaError> {
		if !self.running {
			return Err(MediaError::BadOp);
		}
		self.irqs = self.irqs.saturating_add(1);
		let available = self.ring.queued_frames().min(self.period_frames);
		if available > 0 {
			// `DmaRing::consume` answers the new read position, so the consumed
			// count is what was available (at most one period).
			let consumed = available;
			self.ring.consume(consumed)?;
			self.played_frames = self.played_frames.saturating_add(consumed as u64);
			if consumed == self.period_frames {
				self.periods = self.periods.saturating_add(1);
				return Ok(IrqOutcome::Played {
					frames: consumed,
				});
			}
			let silence = self.period_frames - consumed;
			self.silence_frames = self.silence_frames.saturating_add(silence as u64);
			self.underruns = self.underruns.saturating_add(1);
			return Ok(IrqOutcome::Underrun {
				frames: consumed,
				silence,
			});
		}
		self.silence_frames = self.silence_frames.saturating_add(self.period_frames as u64);
		self.underruns = self.underruns.saturating_add(1);
		Ok(IrqOutcome::Underrun {
			frames: 0,
			silence: self.period_frames,
		})
	}

	/// The DAC's counters.
	pub fn status(&self) -> DacStatus {
		DacStatus {
			running: self.running,
			irqs: self.irqs,
			periods: self.periods,
			played_frames: self.played_frames,
			silence_frames: self.silence_frames,
			underruns: self.underruns,
			queued_frames: self.ring.queued_frames(),
		}
	}
}

/// The capture ring's observable counters.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CaptureStatus {
	/// Whether capture is running.
	pub running: bool,
	/// Frames accepted into the ring.
	pub frames: u64,
	/// Frames dropped because the ring was full.
	pub dropped: u64,
	/// Frames drained by the service.
	pub drained: u64,
	/// Frames currently queued in the ring.
	pub queued_frames: u32,
}

/// A bounded capture ring (microphone): the service may start it only when
/// the privacy gate granted it the capture device.
pub struct AudioCapture {
	ring: DmaRing,
	rate_hz: u32,
	format: u32,
	running: bool,
	frames_in: u64,
	dropped: u64,
	drained: u64,
}

impl AudioCapture {
	/// Build a capture ring for `rate_hz` and PCM `format`.
	pub fn new(rate_hz: u32, capacity_frames: u32, frame_size: u32, format: u32) -> Result<AudioCapture, MediaError> {
		if !(MIN_RATE_HZ..=MAX_RATE_HZ).contains(&rate_hz)
			|| (format != FORMAT_PCM_S16_LE && format != FORMAT_PCM_F32_LE)
		{
			return Err(MediaError::BadRange);
		}
		if capacity_frames == 0 || capacity_frames > MAX_CAPTURE_FRAMES {
			return Err(MediaError::ZeroRing);
		}
		if frame_size == 0 || frame_size > MAX_FRAME_SIZE {
			return Err(MediaError::BadRange);
		}
		let ring = DmaRing::new(capacity_frames, frame_size)?;
		Ok(AudioCapture {
			ring,
			rate_hz,
			format,
			running: false,
			frames_in: 0,
			dropped: 0,
			drained: 0,
		})
	}

	/// Configured sample rate.
	pub fn rate_hz(&self) -> u32 {
		self.rate_hz
	}

	/// PCM format tag.
	pub fn format(&self) -> u32 {
		self.format
	}

	/// Start capture; a service without the capture grant is refused
	/// (`RightsDenied`) - the privacy gate's decision is carried in.
	pub fn start(&mut self, granted: bool) -> Result<(), MediaError> {
		if !granted {
			return Err(MediaError::RightsDenied);
		}
		if self.running {
			return Err(MediaError::BadOp);
		}
		self.running = true;
		Ok(())
	}

	/// Stop capture.
	pub fn stop(&mut self) {
		self.running = false;
	}

	/// Whether capture is running.
	pub fn is_running(&self) -> bool {
		self.running
	}

	/// Push captured frames into the ring. Bounded: free space is filled and
	/// the overflow is counted as dropped frames (returned value is the
	/// accepted count).
	pub fn push(&mut self, frames: u32) -> Result<u32, MediaError> {
		if !self.running {
			return Err(MediaError::BadOp);
		}
		if frames == 0 || frames > MAX_TRANSFER_FRAMES {
			return Err(MediaError::ZeroTransfer);
		}
		let accepted = frames.min(self.ring.free_frames());
		if accepted > 0 {
			self.ring.queue(accepted)?;
		}
		self.frames_in = self.frames_in.saturating_add(accepted as u64);
		self.dropped = self.dropped.saturating_add((frames - accepted) as u64);
		if accepted == 0 {
			return Err(MediaError::RingFull);
		}
		Ok(accepted)
	}

	/// Drain up to `frames` for the service; answers how many were drained.
	pub fn drain(&mut self, frames: u32) -> u32 {
		let available = self.ring.queued_frames().min(frames);
		if available == 0 {
			return 0;
		}
		match self.ring.consume(available) {
			Ok(_) => {
				self.drained = self.drained.saturating_add(available as u64);
				available
			}
			Err(_) => 0,
		}
	}

	/// The capture ring's counters.
	pub fn status(&self) -> CaptureStatus {
		CaptureStatus {
			running: self.running,
			frames: self.frames_in,
			dropped: self.dropped,
			drained: self.drained,
			queued_frames: self.ring.queued_frames(),
		}
	}
}

/// One live IOMMU mapping of a media buffer for a service.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct IommuEntry {
	/// Whether the slot holds a live mapping.
	pub active: bool,
	/// The media buffer handle mapped.
	pub handle: u32,
	/// The service the mapping belongs to.
	pub service: u16,
	/// The operation the grant covers (`OP_READ` or `OP_WRITE`).
	pub op: u32,
	/// Device-visible (IO) virtual address the mapping starts at.
	pub iova: u64,
	/// Length in bytes.
	pub length: u64,
	/// Physical/DMA base of the buffer (from its descriptor).
	pub dma_base: u64,
}

const EMPTY_IOMMU: IommuEntry = IommuEntry {
	active: false,
	handle: 0,
	service: 0,
	op: 0,
	iova: 0,
	length: 0,
	dma_base: 0,
};

/// Bounded DMA-BUF IOMMU table: maps a granted media buffer into a service's
/// IO virtual address space so the device (DAC/capture/video) reads or writes
/// it zero-copy, and revokes mappings with the grant.
pub struct IommuMap {
	entries: [IommuEntry; MAX_IOMMU_ENTRIES],
}

impl IommuMap {
	/// An empty mapping table.
	pub const fn new() -> IommuMap {
		IommuMap {
			entries: [EMPTY_IOMMU; MAX_IOMMU_ENTRIES],
		}
	}

	/// Map `handle` for `service` at `iova`: the service must hold a grant on
	/// the buffer covering `op` (`OP_READ` for the device reading, `OP_WRITE`
	/// for capture writing), `length` must fit the buffer's valid bytes and
	/// `[iova, iova + length)` must be page aligned, bounded and disjoint from
	/// every live mapping. Answers `iova`.
	pub fn map(
		&mut self,
		buffers: &MediaBuffers,
		service: u16,
		token: u64,
		handle: u32,
		iova: u64,
		length: u64,
		op: u32,
	) -> Result<u64, MediaError> {
		if op != OP_READ && op != OP_WRITE {
			return Err(MediaError::BadOp);
		}
		if iova % PAGE_BYTES != 0 || length == 0 || length % PAGE_BYTES != 0 || length > MAX_IOMMU_LENGTH {
			return Err(MediaError::BadRange);
		}
		if service == 0 {
			return Err(MediaError::WrongService);
		}
		let desc = buffers.check(service, token, handle, op)?;
		if length > desc.valid_bytes() {
			return Err(MediaError::BadRange);
		}
		let end = iova.checked_add(length).ok_or(MediaError::BadRange)?;
		for entry in self.entries.iter().filter(|e| e.active) {
			let other_end = entry.iova + entry.length;
			if iova < other_end && entry.iova < end {
				return Err(MediaError::GrantExists);
			}
		}
		let slot = self
			.entries
			.iter()
			.position(|e| !e.active)
			.ok_or(MediaError::TableFull)?;
		self.entries[slot] = IommuEntry {
			active: true,
			handle,
			service,
			op,
			iova,
			length,
			dma_base: desc.valid_address(),
		};
		Ok(iova)
	}

	/// Translate `[iova, iova + len)` to the buffer handle and its DMA address.
	pub fn translate(&self, iova: u64, len: u64) -> Result<(u32, u64), MediaError> {
		if len == 0 {
			return Err(MediaError::BadRange);
		}
		let end = iova.checked_add(len).ok_or(MediaError::BadRange)?;
		for entry in self.entries.iter().filter(|e| e.active) {
			if iova >= entry.iova && end <= entry.iova + entry.length {
				return Ok((entry.handle, entry.dma_base + (iova - entry.iova)));
			}
		}
		Err(MediaError::NoDescriptor)
	}

	/// Unmap every mapping of `handle` for `service`; answers how many were
	/// removed.
	pub fn unmap(&mut self, service: u16, handle: u32) -> usize {
		let mut removed = 0usize;
		for entry in self.entries.iter_mut() {
			if entry.active && entry.service == service && entry.handle == handle {
				*entry = EMPTY_IOMMU;
				removed += 1;
			}
		}
		removed
	}

	/// Revoke every mapping a service holds (its capability/grant was revoked);
	/// answers how many were removed.
	pub fn revoke_service(&mut self, service: u16) -> usize {
		let mut removed = 0usize;
		for entry in self.entries.iter_mut() {
			if entry.active && entry.service == service {
				*entry = EMPTY_IOMMU;
				removed += 1;
			}
		}
		removed
	}

	/// Revoke every mapping of `handle` across services (the buffer was
	/// destroyed).
	pub fn revoke_buffer(&mut self, handle: u32) -> usize {
		let mut removed = 0usize;
		for entry in self.entries.iter_mut() {
			if entry.active && entry.handle == handle {
				*entry = EMPTY_IOMMU;
				removed += 1;
			}
		}
		removed
	}

	/// Number of live mappings.
	pub fn len(&self) -> usize {
		self.entries.iter().filter(|e| e.active).count()
	}

	/// Whether the table has no live mapping.
	pub fn is_empty(&self) -> bool {
		self.len() == 0
	}

	/// The mapping at `slot`, if any.
	pub fn entry(&self, slot: usize) -> Option<&IommuEntry> {
		self.entries.get(slot).filter(|e| e.active)
	}
}

/// A 4 KiB PCM buffer spec for the DAC/capture device (S16 stereo: 4 bytes per
/// frame, 1024 frames) owned by `owner`.
pub fn pcm_buffer_spec(owner: u16, length: u64, format_tag: u32) -> BufferSpec {
	BufferSpec {
		base: 0x4000_0000,
		offset: 0,
		length,
		format_tag,
		stride: 4,
		owner,
		valid_start: 0,
		valid_end: length,
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn dac_plays_periods_and_counts_underruns() {
		let mut dac = AudioDac::new(48_000, 64, 4, 16, FORMAT_PCM_S16_LE).unwrap();
		assert_eq!(dac.rate_hz(), 48_000);
		assert_eq!(dac.period_frames(), 16);
		assert_eq!(dac.format(), FORMAT_PCM_S16_LE);
		assert_eq!(dac.tick_irq(), Err(MediaError::BadOp));
		assert_eq!(dac.queue(16), Err(MediaError::BadOp));
		dac.start().unwrap();
		assert!(dac.is_running());
		assert_eq!(dac.queue(32).unwrap(), 32);
		assert_eq!(dac.tick_irq().unwrap(), IrqOutcome::Played { frames: 16 });
		assert_eq!(dac.tick_irq().unwrap(), IrqOutcome::Played { frames: 16 });
		// The ring is now empty: the interrupt emits a full period of silence.
		assert_eq!(
			dac.tick_irq().unwrap(),
			IrqOutcome::Underrun {
				frames: 0,
				silence: 16
			}
		);
		// A short ring plays what it has and pads the period.
		assert_eq!(dac.queue(8).unwrap(), 8);
		assert_eq!(
			dac.tick_irq().unwrap(),
			IrqOutcome::Underrun {
				frames: 8,
				silence: 8
			}
		);
		let st = dac.status();
		assert_eq!(st.irqs, 5);
		assert_eq!(st.periods, 2);
		assert_eq!(st.played_frames, 40);
		assert_eq!(st.silence_frames, 24);
		assert_eq!(st.underruns, 2);
		assert_eq!(st.queued_frames, 0);
		// Ring full refuses; zero transfer refuses; stop refuses interrupts.
		assert_eq!(dac.queue(64).unwrap(), 64);
		assert_eq!(dac.queue(64), Err(MediaError::RingFull));
		assert_eq!(dac.queue(0), Err(MediaError::ZeroTransfer));
		dac.stop();
		assert_eq!(dac.tick_irq(), Err(MediaError::BadOp));
		// Construction bounds.
		assert!(AudioDac::new(1_000, 64, 4, 16, FORMAT_PCM_S16_LE).is_err());
		assert!(AudioDac::new(48_000, 64, 4, 16, 0x9999).is_err());
		assert!(AudioDac::new(48_000, 0, 4, 16, FORMAT_PCM_S16_LE).is_err());
		assert!(AudioDac::new(48_000, 64, 0, 16, FORMAT_PCM_S16_LE).is_err());
		assert!(AudioDac::new(48_000, 64, 4, 40, FORMAT_PCM_S16_LE).is_err());
		assert!(AudioDac::new(48_000, 64, 4, 16, FORMAT_PCM_F32_LE).is_ok());
	}

	#[test]
	fn capture_is_gated_and_bounded() {
		let mut cap = AudioCapture::new(48_000, 32, 4, FORMAT_PCM_S16_LE).unwrap();
		// No capture grant: the privacy gate refuses the microphone.
		assert_eq!(cap.start(false), Err(MediaError::RightsDenied));
		cap.start(true).unwrap();
		assert!(cap.is_running());
		assert_eq!(cap.push(16).unwrap(), 16);
		// More than fits: accepted is the free space, the overflow is dropped.
		assert_eq!(cap.push(48).unwrap(), 16);
		let st = cap.status();
		assert_eq!(st.frames, 32);
		assert_eq!(st.dropped, 32);
		assert_eq!(st.queued_frames, 32);
		assert_eq!(cap.push(1), Err(MediaError::RingFull));
		assert_eq!(cap.drain(32), 32);
		assert_eq!(cap.drain(1), 0);
		assert_eq!(cap.status().drained, 32);
		assert_eq!(cap.push(8).unwrap(), 8);
		cap.stop();
		assert_eq!(cap.push(1), Err(MediaError::BadOp));
		assert!(AudioCapture::new(48_000, 0, 4, FORMAT_PCM_S16_LE).is_err());
		assert!(AudioCapture::new(48_000, 32, 4, 0x9999).is_err());
	}

	#[test]
	fn iommu_maps_granted_buffers_and_revokes() {
		let mut buffers = MediaBuffers::new();
		let spec = pcm_buffer_spec(1, 8192, FORMAT_PCM_S16_LE);
		let (handle, owner_token) = buffers.create(spec).unwrap();
		let read_token = buffers.grant(owner_token, handle, 2, OP_READ).unwrap();
		let write_token = buffers.grant(owner_token, handle, 3, OP_WRITE).unwrap();
		let mut iommu = IommuMap::new();
		assert!(iommu.is_empty());
		let iova = 0x1_0000_0000u64;
		assert_eq!(
			iommu
				.map(&buffers, 2, read_token, handle, iova, 4096, OP_READ)
				.unwrap(),
			iova
		);
		assert_eq!(iommu.len(), 1);
		assert_eq!(iommu.translate(iova, 16).unwrap(), (handle, 0x4000_0000));
		assert_eq!(
			iommu.translate(iova + 4096 - 16, 16).unwrap(),
			(handle, 0x4000_0000 + 4096 - 16)
		);
		// Out of the mapped range: no translation.
		assert_eq!(iommu.translate(iova + 4096, 16), Err(MediaError::NoDescriptor));
		assert_eq!(iommu.translate(iova, 0), Err(MediaError::BadRange));
		// Unaligned IOVA, zero/overlong length and an overlap are refused.
		assert_eq!(
			iommu.map(&buffers, 2, read_token, handle, iova + 64, 4096, OP_READ),
			Err(MediaError::BadRange)
		);
		assert_eq!(
			iommu.map(&buffers, 2, read_token, handle, iova + 0x2000_0000, 0, OP_READ),
			Err(MediaError::BadRange)
		);
		assert_eq!(
			iommu.map(&buffers, 2, read_token, handle, iova + 2048, 4096, OP_READ),
			Err(MediaError::BadRange)
		);
		assert_eq!(
			iommu.map(&buffers, 3, write_token, handle, iova, 4096, OP_WRITE),
			Err(MediaError::GrantExists)
		);
		// A service without the matching grant cannot map the buffer.
		assert_eq!(
			iommu.map(&buffers, 2, write_token, handle, iova + 0x1000, 4096, OP_READ),
			Err(MediaError::WrongService)
		);
		assert_eq!(
			iommu.map(&buffers, 3, write_token, handle, iova + 0x1000, 4096, OP_READ),
			Err(MediaError::RightsDenied)
		);
		// A second mapping for the capture service, disjoint IOVA.
		let iova2 = iova + 0x1000;
		iommu
			.map(&buffers, 3, write_token, handle, iova2, 4096, OP_WRITE)
			.unwrap();
		assert_eq!(iommu.len(), 2);
		assert_eq!(iommu.revoke_service(3), 1);
		assert_eq!(iommu.translate(iova2, 16), Err(MediaError::NoDescriptor));
		assert_eq!(iommu.translate(iova, 16).unwrap().0, handle);
		assert_eq!(iommu.unmap(2, handle), 1);
		assert!(iommu.is_empty());
		// Buffer destruction revokes every remaining mapping.
		iommu.map(&buffers, 2, read_token, handle, iova, 8192, OP_READ).unwrap();
		assert_eq!(iommu.revoke_buffer(handle), 1);
		assert!(iommu.is_empty());
		assert!(iommu.entry(0).is_none());
		// Table bounded at MAX_IOMMU_ENTRIES.
		let mut full = IommuMap::new();
		for i in 0..MAX_IOMMU_ENTRIES as u64 {
			full.map(&buffers, 2, read_token, handle, iova + i * 8192, 4096, OP_READ)
				.unwrap();
		}
		assert_eq!(
			full.map(&buffers, 2, read_token, handle, iova + 0x100_0000, 4096, OP_READ),
			Err(MediaError::TableFull)
		);
	}
}
