//! Kernel VPN transport bridge (job 00001351, `docs/j-kernel.md`
//! "Parallel slice — L3 VPN interface (kernel)"): joins slice 4's virtio-net
//! driver service (`net_service.rs`) to the L3 VPN interface (`j-vpn-l3`).
//!
//! The device grant (BAR, IRQ, DMA) stays with the net driver service and the
//! VPN TUN capability stays with `j_vpn_l3::VpnL3`; this module only holds the
//! kernel's one L3 interface and moves frames between the two:
//!
//! - inbound: `net_service::receive_frame_with_crypto` hands a frame whose UDP
//!   destination is `VPN_TRANSPORT_PORT` to [`deliver_transport`], which runs
//!   the L3 `tun_deliver` path (outer `j-net` parse, VPN header, epoch, key
//!   slot, two-phase replay peek/open/commit, peer prefix grant and NAT
//!   boundary) with the caller's `PacketCrypto` seam;
//! - outbound: [`write_inner`] seals one inner IPv4 packet (`tun_write`) and
//!   queues the VPN transport frame; [`next_transport`] drains it for the
//!   network driver (`net_service::vpn_nic_frame`).
//!
//! No cipher lives here: every seal/open goes through the `PacketCrypto` seam
//! (the protocol crate's `j_vpn::CryptoSuite` bridges to it in
//! `j_vpn_l3::bridge`). Bounded: the interface queue and socket ring are
//! `j-vpn-l3`'s own (8 packets / 8 datagrams) and every refusal is a typed
//! `VpnError`, never a panic.
use core::cell::UnsafeCell;

use j_vpn_l3::{
	Cap, InterfaceConfig, PacketCrypto, VpnError, VpnL3, VPN_TRANSPORT_PORT,
};

struct Global(UnsafeCell<Option<VpnL3>>);
unsafe impl Sync for Global {}

static VPN: Global = Global(UnsafeCell::new(None));

/// Whether the kernel's VPN interface has been opened.
pub fn is_open() -> bool {
	unsafe { (*VPN.0.get()).is_some() }
}

/// Close and forget the kernel VPN interface.
pub fn reset() {
	unsafe {
		*VPN.0.get() = None;
	}
}

/// Open the kernel's one L3 VPN interface with `owner`: create it, configure
/// the interface (`config`) and bind the transport port (`VPN_TRANSPORT_PORT`).
pub fn open(
	owner: Cap,
	config: InterfaceConfig,
	port: u16,
) -> Result<&'static mut VpnL3, &'static str> {
	let slot = unsafe { &mut *VPN.0.get() };
	*slot = Some(VpnL3::new());
	let vpn = slot.as_mut().ok_or("vpn slot")?;
	vpn.open(owner).map_err(|_| "vpn open")?;
	vpn.configure_interface(owner, config).map_err(|_| "vpn interface")?;
	vpn.bind_transport(owner, port).map_err(|_| "vpn transport")?;
	Ok(vpn)
}

/// The open interface, if any.
pub fn interface() -> Option<&'static mut VpnL3> {
	unsafe { (*VPN.0.get()).as_mut() }
}

/// Deliver one transport frame from the network driver to the L3 interface
/// (`tun_deliver`), answering the inner packet length queued for `read_inner`.
pub fn deliver_transport(frame: &[u8], crypto: &impl PacketCrypto) -> Result<usize, VpnError> {
	match interface() {
		Some(vpn) => vpn.tun_deliver(frame, crypto),
		None => Err(VpnError::NoInterface),
	}
}

/// Inject one inner IPv4 packet from the host (`tun_write`): routes, NATs,
/// seals and queues the VPN transport frame for [`next_transport`].
pub fn write_inner(owner: Cap, inner: &[u8], crypto: &impl PacketCrypto) -> Result<usize, VpnError> {
	match interface() {
		Some(vpn) => vpn.tun_write(owner, inner, crypto),
		None => Err(VpnError::NoInterface),
	}
}

/// Pull the next queued VPN transport frame (Ethernet/IPv4/UDP on the VPN
/// transport port) for the network driver.
pub fn next_transport(owner: Cap, out: &mut [u8]) -> Result<usize, VpnError> {
	match interface() {
		Some(vpn) => vpn.transport_recv(owner, out),
		None => Err(VpnError::NoInterface),
	}
}

/// Read one inner packet delivered by [`deliver_transport`].
pub fn read_inner(owner: Cap, out: &mut [u8]) -> Result<usize, VpnError> {
	match interface() {
		Some(vpn) => vpn.tun_read(owner, out),
		None => Err(VpnError::NoInterface),
	}
}

/// The UDP transport port the net driver service routes to the VPN interface.
pub fn transport_port() -> u16 {
	VPN_TRANSPORT_PORT
}
