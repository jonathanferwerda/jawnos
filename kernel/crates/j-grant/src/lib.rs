//! J device-capability grant table (docs/j-kernel.md parallel slice 3b).
//!
//! The HAL's bookkeeping: which userspace service may touch which MMIO or
//! DMA window, IRQ, clock or power domain. Grants are bounded and
//! allocation-free; overlapping windows and duplicate IRQ/clock/power grants
//! are refused; revoking a service releases everything it held. The kernel
//! keeps this table as mechanism; policy (which service gets what) sits above.
#![cfg_attr(not(test), no_std)]

pub const MAX_GRANTS: usize = 64;

/// A grant-table failure; bounded so the kernel can print it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GrantError {
	/// Every grant slot is in use.
	Full,
	/// The requested window overlaps an existing MMIO or DMA grant.
	Overlap,
	/// That IRQ, clock or power domain is already granted.
	AlreadyGranted,
	/// No grant carries that id.
	UnknownGrant,
	/// The service holds no grants.
	UnknownService,
	/// A window grant with length zero.
	EmptyWindow,
}

/// What a grant covers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GrantKind {
	Mmio { base: u64, len: u64 },
	Dma { base: u64, len: u64 },
	Irq(u16),
	Clock(u32),
	Power(u32),
}

/// One active grant: an id, the owning service, its capability token and the
/// resource granted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Grant {
	pub id: u32,
	pub service: u32,
	pub token: u64,
	pub kind: GrantKind,
}

/// A fixed-capacity grant table for one kernel (or one subsystem).
#[derive(Debug, Clone, Copy)]
pub struct GrantTable {
	entries: [Option<Grant>; MAX_GRANTS],
	next_id: u32,
}

impl GrantTable {
	/// An empty table; ids start at 1.
	pub const fn new() -> Self {
		Self { entries: [None; MAX_GRANTS], next_id: 1 }
	}

	/// Grant a resource to a service, returning the grant id.
	pub fn grant(&mut self, service: u32, token: u64, kind: GrantKind) -> Result<u32, GrantError> {
		if let Some(error) = self.conflict(kind) {
			return Err(error);
		}
		let slot = self.entries.iter().position(|entry| entry.is_none()).ok_or(GrantError::Full)?;
		let id = self.next_id;
		self.next_id = self.next_id.checked_add(1).unwrap_or(1);
		self.entries[slot] = Some(Grant { id, service, token, kind });
		Ok(id)
	}

	/// Revoke one grant by id and return what was held.
	pub fn revoke(&mut self, id: u32) -> Result<Grant, GrantError> {
		for slot in self.entries.iter_mut() {
			if let Some(grant) = slot {
				if grant.id == id {
					let removed = *grant;
					*slot = None;
					return Ok(removed);
				}
			}
		}
		Err(GrantError::UnknownGrant)
	}

	/// Revoke every grant a service holds; returns how many were released.
	pub fn revoke_service(&mut self, service: u32) -> Result<usize, GrantError> {
		let mut released = 0usize;
		for slot in self.entries.iter_mut() {
			if let Some(grant) = slot {
				if grant.service == service {
					*slot = None;
					released += 1;
				}
			}
		}
		if released == 0 { Err(GrantError::UnknownService) } else { Ok(released) }
	}

	/// Look one grant up by id.
	pub fn find(&self, id: u32) -> Option<Grant> {
		self.entries.iter().flatten().find(|grant| grant.id == id).copied()
	}

	/// Whether `service` with `token` may use `kind` right now. A window
	/// request must lie wholly inside one granted window of the same space.
	pub fn permit(&self, service: u32, token: u64, kind: GrantKind) -> bool {
		if empty_window(kind) {
			return false;
		}
		self.entries.iter().flatten().any(|grant| {
			grant.service == service && grant.token == token && kind_allows(grant.kind, kind)
		})
	}

	/// Number of live grants.
	pub fn active_count(&self) -> usize {
		self.entries.iter().filter(|entry| entry.is_some()).count()
	}

	/// Live grants held by one service.
	pub fn service_count(&self, service: u32) -> usize {
		self.entries.iter().flatten().filter(|grant| grant.service == service).count()
	}

	/// Visit every live grant in slot order (deterministic).
	pub fn for_each(&self, mut visit: impl FnMut(Grant)) {
		for entry in self.entries.iter().flatten() {
			visit(*entry);
		}
	}

	fn conflict(&self, kind: GrantKind) -> Option<GrantError> {
		if empty_window(kind) {
			return Some(GrantError::EmptyWindow);
		}
		for entry in self.entries.iter().flatten() {
			if same_resource(kind, entry.kind) {
				return Some(match kind {
					GrantKind::Irq(_) | GrantKind::Clock(_) | GrantKind::Power(_) => GrantError::AlreadyGranted,
					_ => GrantError::Overlap,
				});
			}
		}
		None
	}
}

impl Default for GrantTable {
	fn default() -> Self {
		Self::new()
	}
}

fn empty_window(kind: GrantKind) -> bool {
	matches!(kind, GrantKind::Mmio { len: 0, .. } | GrantKind::Dma { len: 0, .. })
}

fn contains(base: u64, len: u64, want_base: u64, want_len: u64) -> bool {
	if want_len == 0 {
		return false;
	}
	match (base.checked_add(len), want_base.checked_add(want_len)) {
		(Some(end), Some(want_end)) => want_base >= base && want_end <= end,
		_ => false,
	}
}

fn windows_overlap(a_base: u64, a_len: u64, b_base: u64, b_len: u64) -> bool {
	match (a_base.checked_add(a_len), b_base.checked_add(b_len)) {
		(Some(a_end), Some(b_end)) => a_base < b_end && b_base < a_end,
		_ => true,
	}
}

fn kind_allows(granted: GrantKind, requested: GrantKind) -> bool {
	match (granted, requested) {
		(GrantKind::Mmio { base, len }, GrantKind::Mmio { base: rb, len: rl }) => contains(base, len, rb, rl),
		(GrantKind::Dma { base, len }, GrantKind::Dma { base: rb, len: rl }) => contains(base, len, rb, rl),
		(GrantKind::Irq(a), GrantKind::Irq(b)) => a == b,
		(GrantKind::Clock(a), GrantKind::Clock(b)) => a == b,
		(GrantKind::Power(a), GrantKind::Power(b)) => a == b,
		_ => false,
	}
}

fn same_resource(a: GrantKind, b: GrantKind) -> bool {
	match (a, b) {
		(GrantKind::Mmio { base: ab, len: al }, GrantKind::Mmio { base: bb, len: bl }) => windows_overlap(ab, al, bb, bl),
		(GrantKind::Dma { base: ab, len: al }, GrantKind::Dma { base: bb, len: bl }) => windows_overlap(ab, al, bb, bl),
		(GrantKind::Mmio { base: ab, len: al }, GrantKind::Dma { base: bb, len: bl }) => windows_overlap(ab, al, bb, bl),
		(GrantKind::Dma { base: ab, len: al }, GrantKind::Mmio { base: bb, len: bl }) => windows_overlap(ab, al, bb, bl),
		(GrantKind::Irq(a), GrantKind::Irq(b)) => a == b,
		(GrantKind::Clock(a), GrantKind::Clock(b)) => a == b,
		(GrantKind::Power(a), GrantKind::Power(b)) => a == b,
		_ => false,
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	const SERVICE: u32 = 7;
	const TOKEN: u64 = 0xabc;

	#[test]
	fn grant_and_permit_window() {
		let mut table = GrantTable::new();
		let id = table.grant(SERVICE, TOKEN, GrantKind::Mmio { base: 0xfebf_0000, len: 0x1000 }).unwrap();
		assert_eq!(id, 1);
		assert!(table.permit(SERVICE, TOKEN, GrantKind::Mmio { base: 0xfebf_0100, len: 0x100 }));
		assert!(table.permit(SERVICE, TOKEN, GrantKind::Mmio { base: 0xfebf_0000, len: 0x1000 }));
		assert!(!table.permit(SERVICE, TOKEN, GrantKind::Mmio { base: 0xfebf_0f00, len: 0x200 }));
		assert!(!table.permit(SERVICE, TOKEN, GrantKind::Mmio { base: 0xfec0_0000, len: 0x100 }));
		assert!(!table.permit(SERVICE, TOKEN + 1, GrantKind::Mmio { base: 0xfebf_0000, len: 0x100 }));
		assert!(!table.permit(SERVICE + 1, TOKEN, GrantKind::Mmio { base: 0xfebf_0000, len: 0x100 }));
		assert!(!table.permit(SERVICE, TOKEN, GrantKind::Dma { base: 0xfebf_0000, len: 0x100 }));
		assert!(!table.permit(SERVICE, TOKEN, GrantKind::Mmio { base: 0xfebf_0000, len: 0 }));
		table.revoke(id).unwrap();
		assert!(!table.permit(SERVICE, TOKEN, GrantKind::Mmio { base: 0xfebf_0000, len: 0x100 }));
		assert_eq!(table.active_count(), 0);
	}

	#[test]
	fn duplicate_grants_refused() {
		let mut table = GrantTable::new();
		table.grant(1, 1, GrantKind::Irq(5)).unwrap();
		assert_eq!(table.grant(2, 2, GrantKind::Irq(5)).err(), Some(GrantError::AlreadyGranted));
		table.grant(1, 1, GrantKind::Clock(3)).unwrap();
		assert_eq!(table.grant(2, 2, GrantKind::Clock(3)).err(), Some(GrantError::AlreadyGranted));
		table.grant(1, 1, GrantKind::Power(4)).unwrap();
		assert_eq!(table.grant(2, 2, GrantKind::Power(4)).err(), Some(GrantError::AlreadyGranted));
		// Same numeric id on a different resource kind is fine.
		assert!(table.grant(2, 2, GrantKind::Clock(5)).is_ok());
		assert!(table.grant(2, 2, GrantKind::Power(3)).is_ok());
	}

	#[test]
	fn overlapping_windows_refused() {
		let mut table = GrantTable::new();
		table.grant(1, 1, GrantKind::Mmio { base: 0x1000, len: 0x1000 }).unwrap();
		assert_eq!(
			table.grant(2, 2, GrantKind::Mmio { base: 0x1800, len: 0x1000 }).err(),
			Some(GrantError::Overlap)
		);
		assert_eq!(
			table.grant(2, 2, GrantKind::Dma { base: 0x1f00, len: 0x200 }).err(),
			Some(GrantError::Overlap)
		);
		assert!(table.grant(2, 2, GrantKind::Mmio { base: 0x2000, len: 0x1000 }).is_ok());
		assert_eq!(
			table.grant(3, 3, GrantKind::Dma { base: 0x0, len: 0x0 }).err(),
			Some(GrantError::EmptyWindow)
		);
		table.grant(3, 3, GrantKind::Dma { base: 0x4000, len: 0x100 }).unwrap();
		assert_eq!(
			table.grant(4, 4, GrantKind::Dma { base: 0x4080, len: 0x100 }).err(),
			Some(GrantError::Overlap)
		);
	}

	#[test]
	fn revoke_service_frees_everything() {
		let mut table = GrantTable::new();
		table.grant(SERVICE, TOKEN, GrantKind::Irq(1)).unwrap();
		table.grant(SERVICE, TOKEN, GrantKind::Clock(2)).unwrap();
		table.grant(9, 9, GrantKind::Power(3)).unwrap();
		assert_eq!(table.service_count(SERVICE), 2);
		assert_eq!(table.revoke_service(SERVICE).unwrap(), 2);
		assert_eq!(table.service_count(SERVICE), 0);
		assert_eq!(table.active_count(), 1);
		assert!(!table.permit(SERVICE, TOKEN, GrantKind::Irq(1)));
		assert!(table.permit(9, 9, GrantKind::Power(3)));
		assert_eq!(table.revoke_service(SERVICE).err(), Some(GrantError::UnknownService));
		assert_eq!(table.revoke(999).err(), Some(GrantError::UnknownGrant));
	}

	#[test]
	fn full_table_refused_then_freed() {
		let mut table = GrantTable::new();
		for index in 0..MAX_GRANTS {
			table.grant(1, 1, GrantKind::Irq(index as u16)).unwrap();
		}
		assert_eq!(table.active_count(), MAX_GRANTS);
		assert_eq!(table.grant(1, 1, GrantKind::Irq(1000)).err(), Some(GrantError::Full));
		let first = table.for_each_first();
		table.revoke(first).unwrap();
		assert_eq!(table.active_count(), MAX_GRANTS - 1);
		assert!(table.grant(1, 1, GrantKind::Irq(1000)).is_ok());
	}

	#[test]
	fn revoke_by_id_returns_grant() {
		let mut table = GrantTable::new();
		let id = table.grant(4, 0x55, GrantKind::Dma { base: 0x2000, len: 0x200 }).unwrap();
		let grant = table.find(id).unwrap();
		assert_eq!(grant.service, 4);
		assert_eq!(grant.token, 0x55);
		assert_eq!(grant.kind, GrantKind::Dma { base: 0x2000, len: 0x200 });
		let removed = table.revoke(id).unwrap();
		assert_eq!(removed, grant);
		assert_eq!(table.find(id), None);
	}

	#[test]
	fn iteration_is_deterministic_by_slot() {
		let mut table = GrantTable::new();
		let a = table.grant(1, 1, GrantKind::Irq(1)).unwrap();
		let b = table.grant(2, 2, GrantKind::Clock(2)).unwrap();
		let c = table.grant(1, 1, GrantKind::Power(3)).unwrap();
		let mut seen = [0u32; 3];
		let mut index = 0;
		table.for_each(|grant| {
			seen[index] = grant.id;
			index += 1;
		});
		assert_eq!(&seen[..index], &[a, b, c]);
	}

	impl GrantTable {
		fn for_each_first(&self) -> u32 {
			let mut first = 0;
			self.for_each(|grant| {
				if first == 0 {
					first = grant.id;
				}
			});
			first
		}
	}
}
