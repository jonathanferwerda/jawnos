//! Ring-3 network service and minimal network stack (`docs/j-kernel.md` Slice 4).
//!
//! Integrates the host-tested networking crates into one capability-gated
//! service: `j-net` codes the Ethernet/IPv4/UDP frames, `j-route` resolves the
//! next hop and the ARP entry, `j-socket` holds the capability-gated endpoint
//! table, `j-virtio-net` carries the legacy virtio-net packet header and the
//! `j-drivers` HAL grants the virtio-net device's BAR, IRQ line and DMA window
//! to the service.
//!
//! The user-space program is the small native JawnOS service in
//! `services/net-service/service.asm`; the kernel embeds it, copies it into a
//! user code page and starts it at CPL 3. The service calls:
//!
//! - syscall 10 `j_net_bind(device_index, caps)`: bind the virtio-net device
//!   manifest in the HAL as the caller's service (the service id is the pid and
//!   the token comes from the kernel, so no ambient authority);
//! - syscall 11 `j_net_socket(port, proto, caps)`: bind a capability-gated UDP
//!   endpoint; the endpoint's attenuated capability token is derived by the
//!   kernel (the user picks only the port);
//! - syscall 12 `j_net_recv(out_va, caps)`: receive the oldest queued datagram
//!   into the caller's user page (the capability and the user pointer are
//!   validated);
//! - syscall 13 `j_net_send(payload_va, len, caps)`: build and transmit one
//!   Ethernet/IPv4/UDP reply frame from the caller's payload over the route and
//!   ARP entry the inbound request populated.
//!
//! `selftest()` proves the path on a real QEMU virtio-net device: boot PCI scan
//! registers the device, the ring-3 service binds it and its socket endpoint,
//! the kernel delivers a request frame through `receive_frame` (the virtio-net
//! legacy header, IPv4/UDP parse, ARP cache insert and socket delivery), the
//! service reads the payload and answers with `J-NET-ACK`, the reply frame is
//! parsed back (ports, checksums, payload) and a send without the capability is
//! refused. Every value is validated; a refusal returns a negative errno and
//! never panics.
use core::arch::global_asm;
use core::cell::UnsafeCell;
use core::fmt::Write;
use core::ptr;

use crate::drivers;
use crate::priority;
use crate::ring3;
use crate::sched;
use crate::serial;
use j_drivers::{DeviceClass, DeviceId, DriverManifest, Hal, HalError};
use j_route::{ArpCache, Ipv4Addr, MacAddr, RouteTable};
use j_socket::{Cap, Proto, SocketError, SocketTable, OP_ALL};
use j_virtio_net::{VirtioNetHeader, LEGACY_HEADER_LEN};

/// Capability bit a ring-3 process must present to use the network syscalls.
/// Known limitation (the same pattern as slice 3's `CAP_DRIVER_GRANT`): the
/// bit is carried in a user register and tested by the syscall entry, not held
/// by the kernel per process, so any ring-3 process could set it. Moving the
/// capability to kernel-held per-process rights is a follow-up; the QEMU proof
/// runs only the network service.
pub const CAP_NET_SERVICE: u32 = 0x0004_0000;
/// Net service: bind the caller's virtio-net device.
pub const SYS_NET_BIND: u64 = 10;
/// Net service: open a capability-gated UDP socket endpoint.
pub const SYS_NET_SOCKET: u64 = 11;
/// Net service: receive one datagram into a user buffer.
pub const SYS_NET_RECV: u64 = 12;
/// Net service: transmit one UDP reply built from a user buffer.
pub const SYS_NET_SEND: u64 = 13;

const E_RIGHTS_DENIED: i64 = -3;
const E_QUEUE_EMPTY: i64 = -6;
const E_BAD_POINTER: i64 = -9;
const E_NO_CAPABILITY: i64 = -11;
const E_OUT_OF_RANGE: i64 = -12;
const E_NOT_FOUND: i64 = -13;

/// The HAL token for the network service (derived by the kernel, never chosen
/// by the user process).
const TOKEN_NET: u64 = 0xC3;
/// Base of the kernel-derived socket endpoint capability tokens.
const SOCKET_TOKEN_BASE: u32 = 0x00D0_0000;
/// The endpoint port the QEMU proof listens on.
const NET_PORT: u16 = 7000;
/// Peer port the proof request comes from.
const PEER_PORT: u16 = 4660;
const DMA_WINDOW_NET: u64 = 0x3000_0000;
const DMA_WINDOW_LEN: u64 = 0x10000;
const TX_MTU: u32 = 1500;
const PREFIX_LEN: u8 = 24;

const OUR_MAC: [u8; 6] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56];
const OUR_IP: [u8; 4] = [10, 0, 2, 15];
const GATEWAY_IP: [u8; 4] = [10, 0, 2, 2];
const PEER_MAC: [u8; 6] = [0x52, 0x55, 0x0a, 0x00, 0x02, 0x02];
const PEER_IP: [u8; 4] = [10, 0, 2, 2];

/// The request payload the kernel delivers through the stack.
const REQUEST_PAYLOAD: &[u8] = b"J-NET-REQ";
/// The reply payload the user-space service answers with.
const REPLY_PAYLOAD: &[u8] = b"J-NET-ACK";

// User data page layout shared with `services/net-service/service.asm`.
const DATA_BIND: usize = 0;
const DATA_SOCKET: usize = 8;
const DATA_RECV_LEN: usize = 16;
const DATA_SEND: usize = 32;
const DATA_DENIED: usize = 40;
const DATA_STAGE: usize = 48;
const DATA_DEVICE_INDEX: usize = 64;
const DATA_CAPS: usize = 72;
const DATA_PORT: usize = 80;
const DATA_REPLY_LEN: usize = 88;
const DATA_REQUEST: usize = 128;
const DATA_REPLY: usize = 256;
const PROGRAM_DATA_LEN: usize = 512;
const STAGE_LISTENING: u64 = 2;
const STAGE_DONE: u64 = 5;

const MAX_SERVICES: usize = 4;

global_asm!(include_str!("../../../../services/net-service/service.asm"));

struct ServiceSlot {
	active: bool,
	has_irq: bool,
}

const FREE_SLOT: ServiceSlot = ServiceSlot {
	active: false,
	has_irq: false,
};

static BARS: [u8; 1] = [0];
static NET_DMA: [(u64, u64); 1] = [(DMA_WINDOW_NET, DMA_WINDOW_LEN)];

struct Inner {
	hal: Hal,
	nets: [DeviceId; 2],
	net_count: usize,
	slots: [ServiceSlot; MAX_SERVICES],
	bind_grants: usize,
	sockets: SocketTable,
	socket_bound: bool,
	socket_port: u16,
	routes: Option<RouteTable>,
	arp: Option<ArpCache>,
	peer_ip: [u8; 4],
	peer_mac: [u8; 6],
	peer_port: u16,
	delivered: u32,
	tx_frames: u32,
	tx_len: usize,
	tx_payload: [u8; 16],
	tx_payload_len: usize,
	tx_src_port: u16,
	tx_dst_port: u16,
	cross_denied: bool,
}

struct GlobalState(UnsafeCell<Inner>);
unsafe impl Sync for GlobalState {}

static STATE: GlobalState = GlobalState(UnsafeCell::new(Inner {
	hal: Hal::new(),
	nets: [DeviceId::new(0, 0, 0); 2],
	net_count: 0,
	slots: [FREE_SLOT; MAX_SERVICES],
	bind_grants: 0,
	sockets: SocketTable::new(),
	socket_bound: false,
	socket_port: 0,
	routes: None,
	arp: None,
	peer_ip: [0; 4],
	peer_mac: [0; 6],
	peer_port: 0,
	delivered: 0,
	tx_frames: 0,
	tx_len: 0,
	tx_payload: [0; 16],
	tx_payload_len: 0,
	tx_src_port: 0,
	tx_dst_port: 0,
	cross_denied: false,
}));

fn state() -> &'static mut Inner {
	unsafe { &mut *STATE.0.get() }
}

fn manifest_for(service: u32, device: DeviceId, irq: bool) -> DriverManifest {
	DriverManifest {
		service,
		token: TOKEN_NET,
		device,
		class: DeviceClass::Network,
		mmio_bars: &BARS,
		irq,
		dma_windows: &NET_DMA,
		clocks: &[],
		power: &[],
		virtio: true,
	}
}

fn hal_errno(error: HalError) -> i64 {
	match error {
		HalError::AccessDenied => E_RIGHTS_DENIED,
		HalError::WindowOutOfRange => E_OUT_OF_RANGE,
		HalError::NoSuchDevice | HalError::TableFull => E_NOT_FOUND,
		HalError::Grant(_)
		| HalError::DeviceBusy
		| HalError::ClassMismatch
		| HalError::UndeclaredWindow
		| HalError::InvalidDevice => E_RIGHTS_DENIED,
	}
}

fn socket_errno(error: SocketError) -> i64 {
	match error {
		SocketError::Empty => E_QUEUE_EMPTY,
		SocketError::CapabilityDenied | SocketError::BadCapability => E_RIGHTS_DENIED,
		SocketError::TableFull | SocketError::PortInUse | SocketError::DuplicateToken => {
			E_RIGHTS_DENIED
		}
		SocketError::BadPort
		| SocketError::PayloadTooLarge
		| SocketError::BufferTooSmall
		| SocketError::QueueFull => E_OUT_OF_RANGE,
		SocketError::UnknownEndpoint | SocketError::Closed => E_NOT_FOUND,
	}
}

/// The kernel-derived attenuated capability for the endpoint of `pid`.
fn socket_cap(pid: usize) -> Cap {
	Cap::new(SOCKET_TOKEN_BASE + pid as u32, OP_ALL)
}

/// Whether `pid` holds the active network service slot.
fn bound_service(pid: usize) -> bool {
	pid != 0 && pid < MAX_SERVICES && state().slots[pid].active
}

fn has_capability(caps: u64) -> bool {
	caps as u32 & CAP_NET_SERVICE != 0
}

/// Translate `[va, va + len)` in `pid`'s address space, requiring user access
/// (and write access when `need_write`); the whole range must sit in one page.
fn user_phys(pid: usize, va: u64, len: usize, need_write: bool) -> Option<u64> {
	if len == 0 || pid == 0 || pid >= MAX_SERVICES {
		return None;
	}
	let pid = pid as u32;
	let last = va.checked_add((len - 1) as u64)?;
	let (page, flags) = ring3::proc_flags(pid, va)?;
	let (last_page, _) = ring3::proc_flags(pid, last)?;
	if page != last_page {
		return None;
	}
	if flags & crate::paging::PTE_USER == 0 {
		return None;
	}
	if need_write && flags & crate::paging::PTE_WRITE == 0 {
		return None;
	}
	Some(page | (va & (crate::frame::FRAME_SIZE - 1)))
}

/// Copy `data` into the user page at `va`.
fn user_write(pid: usize, va: u64, data: &[u8]) -> bool {
	let phys = match user_phys(pid, va, data.len(), true) {
		Some(phys) => phys,
		None => return false,
	};
	unsafe {
		ptr::copy_nonoverlapping(data.as_ptr(), phys as *mut u8, data.len());
	}
	true
}

/// Copy `len` bytes out of the user page at `va` into `out`.
fn user_read(pid: usize, va: u64, len: usize, out: &mut [u8]) -> bool {
	if out.len() < len {
		return false;
	}
	let phys = match user_phys(pid, va, len, false) {
		Some(phys) => phys,
		None => return false,
	};
	unsafe {
		ptr::copy_nonoverlapping(phys as *const u8, out.as_mut_ptr(), len);
	}
	true
}

/// syscall 10: bind the caller's virtio-net device manifest in the HAL.
pub fn sys_bind(pid: usize, device_index: u64, caps: u64) -> i64 {
	if !has_capability(caps) {
		return E_NO_CAPABILITY;
	}
	if pid == 0 || pid >= MAX_SERVICES {
		return E_OUT_OF_RANGE;
	}
	let inner = state();
	if inner.slots[pid].active {
		return E_RIGHTS_DENIED;
	}
	if device_index >= inner.net_count as u64 {
		return E_OUT_OF_RANGE;
	}
	let device = inner.nets[device_index as usize];
	let manifest = manifest_for(pid as u32, device, true);
	match inner.hal.bind(&manifest) {
		Ok(report) => {
			inner.bind_grants = report.grants;
			inner.slots[pid] = ServiceSlot {
				active: true,
				has_irq: true,
			};
			0
		}
		Err(error) => hal_errno(error),
	}
}

/// syscall 11: bind a capability-gated UDP endpoint on `port` for the calling
/// service. The endpoint capability token is derived by the kernel from the
/// pid, so a process can neither pick a token nor open another service's port.
pub fn sys_socket(pid: usize, port: u64, proto: u64, caps: u64) -> i64 {
	if !has_capability(caps) {
		return E_NO_CAPABILITY;
	}
	if !bound_service(pid) {
		return E_NOT_FOUND;
	}
	if proto != 0 || port == 0 || port > u16::MAX as u64 {
		return E_OUT_OF_RANGE;
	}
	// The VPN transport port is reserved for the kernel L3 VPN interface (job
	// 00001351): a socket endpoint may not bind it, so a frame for that port
	// always takes `receive_frame_with_crypto`'s VPN path.
	if port == j_vpn_l3::VPN_TRANSPORT_PORT as u64 {
		return E_OUT_OF_RANGE;
	}
	let inner = state();
	if inner.socket_bound {
		return E_RIGHTS_DENIED;
	}
	let cap = socket_cap(pid);
	match inner.sockets.bind(cap, Proto::Udp, port as u16) {
		Ok(()) => {
			inner.socket_bound = true;
			inner.socket_port = port as u16;
			0
		}
		Err(error) => socket_errno(error),
	}
}

/// syscall 12: receive the oldest queued datagram into the caller's user page.
pub fn sys_recv(pid: usize, out_va: u64, caps: u64) -> i64 {
	if !has_capability(caps) {
		return E_NO_CAPABILITY;
	}
	if !bound_service(pid) {
		return E_NOT_FOUND;
	}
	let inner = state();
	if !inner.socket_bound {
		return E_NOT_FOUND;
	}
	let port = inner.socket_port;
	let mut buffer = [0u8; j_socket::MAX_PAYLOAD];
	match inner.sockets.recv(socket_cap(pid), Proto::Udp, port, &mut buffer) {
		Ok(len) => {
			if !user_write(pid, out_va, &buffer[..len]) {
				return E_BAD_POINTER;
			}
			len as i64
		}
		Err(error) => socket_errno(error),
	}
}

/// syscall 13: resolve the reply route and ARP entry, build the
/// Ethernet/IPv4/UDP reply frame for the peer that sent the request and verify
/// it parses back; answers the frame length or a negative errno.
pub fn sys_send(pid: usize, payload_va: u64, len: u64, caps: u64) -> i64 {
	if !has_capability(caps) {
		return E_NO_CAPABILITY;
	}
	if !bound_service(pid) {
		return E_NOT_FOUND;
	}
	if len == 0 || len > j_socket::MAX_PAYLOAD as u64 {
		return E_OUT_OF_RANGE;
	}
	let inner = state();
	if !inner.socket_bound {
		return E_NOT_FOUND;
	}
	let mut payload = [0u8; j_socket::MAX_PAYLOAD];
	if !user_read(pid, payload_va, len as usize, &mut payload) {
		return E_BAD_POINTER;
	}
	let payload = &payload[..len as usize];
	let port = inner.socket_port;
	// Socket layer: the endpoint token and operation mask are checked here.
	let mut sock_frame = [0u8; j_socket::FRAME_HEADER_SIZE + j_socket::MAX_PAYLOAD];
	if let Err(error) = inner
		.sockets
		.send(socket_cap(pid), Proto::Udp, port, payload, &mut sock_frame)
	{
		return socket_errno(error);
	}
	// Route layer: the reply destination resolves to its next hop and the ARP
	// cache must hold a MAC for it (the inbound request inserted one).
	let dest = Ipv4Addr::new(inner.peer_ip);
	let now = sched::now_tick();
	let routes = match inner.routes.as_mut() {
		Some(routes) => routes,
		None => return E_NOT_FOUND,
	};
	let route = match routes.lookup(dest) {
		Ok(route) => route,
		Err(_) => return E_NOT_FOUND,
	};
	let arp = match inner.arp.as_mut() {
		Some(arp) => arp,
		None => return E_NOT_FOUND,
	};
	let mac = match arp.lookup(route.arp_target(), now) {
		Some(mac) => mac,
		None => return E_NOT_FOUND,
	};
	// Frame codec: build the reply, prepend the legacy virtio-net header and
	// parse it back so the checksums, ports and payload are proven.
	let mut udp_buf = [0u8; 600];
	let udp_len = match j_net::build_udp_frame(
		&mut udp_buf,
		mac.octets(),
		OUR_MAC,
		OUR_IP,
		inner.peer_ip,
		port,
		inner.peer_port,
		payload,
	) {
		Ok(len) => len,
		Err(_) => return E_OUT_OF_RANGE,
	};
	let header = VirtioNetHeader::none();
	let mut nic_buf = [0u8; 616];
	let hlen = match j_virtio_net::encode_legacy(&header, &mut nic_buf) {
		Ok(len) => len,
		Err(_) => return E_RIGHTS_DENIED,
	};
	if nic_buf.len() < hlen + udp_len {
		return E_OUT_OF_RANGE;
	}
	nic_buf[hlen..hlen + udp_len].copy_from_slice(&udp_buf[..udp_len]);
	if j_virtio_net::validate_header(&header, udp_len).is_err() {
		return E_RIGHTS_DENIED;
	}
	let parsed = match j_net::parse_udp_frame(&udp_buf[..udp_len]) {
		Ok(parsed) => parsed,
		Err(_) => return E_RIGHTS_DENIED,
	};
	if parsed.src_port != port
		|| parsed.dst_port != inner.peer_port
		|| parsed.dst_ip != inner.peer_ip
		|| parsed.payload != payload
	{
		return E_RIGHTS_DENIED;
	}
	inner.tx_frames = inner.tx_frames.saturating_add(1);
	inner.tx_len = hlen + udp_len;
	inner.tx_payload_len = payload.len().min(inner.tx_payload.len());
	inner.tx_payload[..inner.tx_payload_len].copy_from_slice(&payload[..inner.tx_payload_len]);
	inner.tx_src_port = port;
	inner.tx_dst_port = inner.peer_port;
	(inner.tx_len) as i64
}

/// Outcome of one inbound NIC frame at the net service.
pub enum FrameOutcome {
	/// A UDP datagram delivered to the bound socket endpoint (payload length).
	Datagram(usize),
	/// A VPN transport frame handed to the kernel L3 VPN interface (inner length).
	Vpn(usize),
}

fn parse_nic_udp<'a>(nic_frame: &'a [u8]) -> Result<j_net::UdpFrame<'a>, &'static str> {
	let header = j_virtio_net::decode_legacy(nic_frame).map_err(|_| "bad virtio-net header")?;
	let frame = &nic_frame[LEGACY_HEADER_LEN..];
	j_virtio_net::validate_header(&header, frame.len()).map_err(|_| "invalid virtio-net header")?;
	j_net::parse_udp_frame(frame).map_err(|_| "bad udp frame")
}

fn deliver_datagram(parsed: &j_net::UdpFrame<'_>) -> Result<usize, &'static str> {
	let inner = state();
	let port = inner.socket_port;
	if parsed.dst_port != port {
		return Err("no socket on destination port");
	}
	inner
		.sockets
		.deliver(Proto::Udp, parsed.dst_port, parsed.payload)
		.map_err(|_| "socket delivery refused")?;
	// ARP learning happens only after the endpoint accepted the frame.
	let now = sched::now_tick();
	if let Some(arp) = inner.arp.as_mut() {
		arp.insert(Ipv4Addr::new(parsed.src_ip), MacAddr::new(parsed.src_mac), now)
			.map_err(|_| "arp insert refused")?;
	}
	inner.peer_ip = parsed.src_ip;
	inner.peer_mac = parsed.src_mac;
	inner.peer_port = parsed.src_port;
	inner.delivered = inner.delivered.saturating_add(1);
	Ok(parsed.payload.len())
}

/// Receive path of the minimal stack: decode the legacy virtio-net header,
/// validate it, parse the Ethernet/IPv4/UDP frame, deliver the payload to the
/// socket endpoint on the destination port and only then learn the sender's
/// MAC in the ARP cache, so an inbound frame to a port no socket owns cannot
/// poison the cache. Answers the payload length. A frame for the VPN transport
/// port is refused here because it needs the crypto seam: use
/// [`receive_frame_with_crypto`].
pub fn receive_frame(nic_frame: &[u8]) -> Result<usize, &'static str> {
	let parsed = parse_nic_udp(nic_frame)?;
	if parsed.dst_port == j_vpn_l3::VPN_TRANSPORT_PORT {
		return Err("vpn transport frame without a crypto seam");
	}
	if parsed.dst_ip != OUR_IP {
		return Err("wrong destination ip");
	}
	deliver_datagram(&parsed)
}

/// Receive path with the VPN crypto seam (job 00001351): a frame whose UDP
/// destination port is the VPN transport port is handed to the kernel L3 VPN
/// interface (`vpn_bridge::deliver_transport` -> `j_vpn_l3` `tun_deliver`,
/// which checks the VPN header, epoch, key slot, two-phase replay window,
/// peer prefix grant and NAT boundary); every other datagram takes the
/// socket path.
pub fn receive_frame_with_crypto(
	nic_frame: &[u8],
	crypto: &impl j_vpn_l3::PacketCrypto,
) -> Result<FrameOutcome, &'static str> {
	let parsed = parse_nic_udp(nic_frame)?;
	if parsed.dst_port == j_vpn_l3::VPN_TRANSPORT_PORT {
		// The VPN transport frame's outer address is the L3 interface's own
		// `outer_ip`, not the net service's stack address, so the VPN port is
		// matched before the outer destination-IP check.
		let frame = &nic_frame[LEGACY_HEADER_LEN..];
		let inner = crate::vpn_bridge::deliver_transport(frame, crypto)
			.map_err(|_| "vpn transport refused")?;
		return Ok(FrameOutcome::Vpn(inner));
	}
	if parsed.dst_ip != OUR_IP {
		return Err("wrong destination ip");
	}
	Ok(FrameOutcome::Datagram(deliver_datagram(&parsed)?))
}

/// Outbound VPN path (job 00001351): seal one inner IPv4 packet into a VPN
/// transport frame through `vpn_bridge` (`j_vpn_l3` `tun_write` then
/// `transport_recv`) and hand the network driver the legacy-virtio-net-framed
/// NIC frame, ready for the wire or for [`receive_frame_with_crypto`].
pub fn vpn_nic_frame(
	owner: j_vpn_l3::Cap,
	inner: &[u8],
	crypto: &impl j_vpn_l3::PacketCrypto,
	out: &mut [u8],
) -> Result<usize, &'static str> {
	crate::vpn_bridge::write_inner(owner, inner, crypto).map_err(|_| "vpn tun_write refused")?;
	let mut udp = [0u8; 1600];
	let len = crate::vpn_bridge::next_transport(owner, &mut udp)
		.map_err(|_| "vpn transport_recv refused")?;
	let header = VirtioNetHeader::none();
	let hlen = j_virtio_net::encode_legacy(&header, out).map_err(|_| "encode net header")?;
	if out.len() < hlen + len {
		return Err("vpn frame too large");
	}
	out[hlen..hlen + len].copy_from_slice(&udp[..len]);
	j_virtio_net::validate_header(&header, len).map_err(|_| "validate net header")?;
	Ok(hlen + len)
}

extern "C" {
	static j_net_service_program: u8;
	static j_net_service_program_end: u8;
}

fn program() -> &'static [u8] {
	unsafe {
		let start = ptr::addr_of!(j_net_service_program) as u64;
		let end = ptr::addr_of!(j_net_service_program_end) as u64;
		core::slice::from_raw_parts(start as *const u8, end.saturating_sub(start) as usize)
	}
}

fn read_written(pid: u32, index: usize) -> Option<u64> {
	let phys = ring3::data_frame(pid)?;
	Some(unsafe { ptr::read_volatile((phys as *const u64).add(index)) })
}

fn data_bytes(pid: u32, offset: usize, len: usize) -> Option<&'static [u8]> {
	let phys = ring3::data_frame(pid)?;
	Some(unsafe { core::slice::from_raw_parts((phys + offset as u64) as *const u8, len) })
}

fn write_word(data: &mut [u8; PROGRAM_DATA_LEN], offset: usize, value: u64) {
	data[offset..offset + 8].copy_from_slice(&value.to_le_bytes());
}

/// Build the request frame as the NIC would hand it to the driver: legacy
/// virtio-net header followed by the Ethernet/IPv4/UDP request.
fn build_request_frame(out: &mut [u8]) -> Result<usize, &'static str> {
	let mut udp = [0u8; 128];
	let udp_len = j_net::build_udp_frame(
		&mut udp,
		OUR_MAC,
		PEER_MAC,
		PEER_IP,
		OUR_IP,
		PEER_PORT,
		NET_PORT,
		REQUEST_PAYLOAD,
	)
	.map_err(|_| "build request frame")?;
	let header = VirtioNetHeader::none();
	let hlen = j_virtio_net::encode_legacy(&header, out).map_err(|_| "encode net header")?;
	if out.len() < hlen + udp_len {
		return Err("request frame too large");
	}
	out[hlen..hlen + udp_len].copy_from_slice(&udp[..udp_len]);
	j_virtio_net::validate_header(&header, udp_len).map_err(|_| "validate net header")?;
	Ok(hlen + udp_len)
}

/// Run the ring-3 network-service proof when a virtio-net device is present.
/// Returns Ok when no network device was found (nothing to prove on that boot).
pub fn selftest() -> Result<(), &'static str> {
	{
		let inner = state();
		inner.hal = Hal::new();
		inner.slots = [FREE_SLOT; MAX_SERVICES];
		inner.net_count = 0;
		inner.bind_grants = 0;
		inner.sockets = SocketTable::new();
		inner.socket_bound = false;
		inner.socket_port = 0;
		inner.routes = None;
		inner.arp = None;
		inner.delivered = 0;
		inner.tx_frames = 0;
		inner.tx_len = 0;
		inner.cross_denied = false;
	}
	let scan = {
		let inner = state();
		drivers::scan_into(&mut inner.hal)
	};
	if scan.net_count == 0 {
		return Ok(());
	}
	let net = scan.nets[0];
	{
		let inner = state();
		inner.nets = scan.nets;
		inner.net_count = scan.net_count;
	}
	let (bar_base, bar_len) = state().hal.bar_window_of(net, 0).ok_or("network device BAR0 window")?;
	let irq = state().hal.device_irq(net).ok_or("network device IRQ line")?;
	// The minimal stack's route table: our on-link interface and gateway.
	{
		let inner = state();
		let mut routes = RouteTable::new();
		let index = routes
			.add_interface(Ipv4Addr::new(OUR_IP), PREFIX_LEN, TX_MTU)
			.map_err(|_| "route interface refused")?;
		routes
			.set_gateway(Ipv4Addr::new(GATEWAY_IP), index)
			.map_err(|_| "route gateway refused")?;
		inner.routes = Some(routes);
		inner.arp = Some(ArpCache::new());
	}

	let _ = writeln!(
		serial::Console,
		"J: net device {:02x}:{:02x}.{} class=net",
		net.bus, net.device, net.function
	);
	crate::ring3::init();
	if !j_hal::x86::interrupts_enabled() {
		// The fast --net boot skips the selftest suite; bring up the PIT timer
		// here because the user service needs timer preemption.
		crate::arch::init_interrupts();
	}
	if !j_hal::x86::interrupts_enabled() {
		return Err("interrupts are not running");
	}
	sched::sched().init_main(priority::PRIO_HOUSE);
	ring3::reset_processes();

	let mut facts = [0u8; PROGRAM_DATA_LEN];
	write_word(&mut facts, DATA_DEVICE_INDEX, 0);
	write_word(&mut facts, DATA_CAPS, CAP_NET_SERVICE as u64);
	write_word(&mut facts, DATA_PORT, NET_PORT as u64);
	write_word(&mut facts, DATA_REPLY_LEN, REPLY_PAYLOAD.len() as u64);
	facts[DATA_REPLY..DATA_REPLY + REPLY_PAYLOAD.len()].copy_from_slice(REPLY_PAYLOAD);
	let caps = CAP_NET_SERVICE as u64;
	let thread = ring3::spawn_user(
		1,
		priority::PRIO_HOUSE,
		program(),
		&facts,
		ring3::DATA_VA,
		0,
		caps,
	)?;
	// Wait until the user service bound the device and opened its endpoint.
	let mut waited: u64 = 0;
	loop {
		if read_written(1, DATA_STAGE / 8).unwrap_or(0) >= STAGE_LISTENING {
			break;
		}
		if waited >= 600 {
			return Err("net service never opened its endpoint");
		}
		sched::sleep_until(sched::now_tick() + 2);
		waited += 2;
	}
	// The endpoint must be listening on the kernel-derived port.
	if !state().socket_bound || state().socket_port != NET_PORT {
		return Err("net service endpoint not bound");
	}
	let _ = writeln!(
		serial::Console,
		"J: net bind service=1 grants={}",
		state().bind_grants
	);
	let _ = writeln!(serial::Console, "J: net socket port={}", NET_PORT);
	// Deliver the request through the stack as the NIC would.
	let mut nic = [0u8; 256];
	let nic_len = build_request_frame(&mut nic)?;
	let request_len = receive_frame(&nic[..nic_len]).map_err(|why| {
		let _ = writeln!(serial::Console, "J: net FAIL request {}", why);
		"deliver request frame"
	})?;
	if request_len != REQUEST_PAYLOAD.len() {
		return Err("delivered request length");
	}
	let _ = writeln!(
		serial::Console,
		"J: net request delivered port={} len={}",
		NET_PORT, request_len
	);
	// Wait until the user answered and the denied send came back.
	waited = 0;
	loop {
		if read_written(1, DATA_STAGE / 8).unwrap_or(0) >= STAGE_DONE {
			break;
		}
		if waited >= 600 {
			return Err("net service never answered the request");
		}
		sched::sleep_until(sched::now_tick() + 2);
		waited += 2;
	}
	unsafe {
		j_hal::x86::cli();
	}
	let outcome = check_service(bar_base, bar_len, irq);
	{
		let s = sched::sched();
		s.threads[thread].state = sched::ThreadState::Done;
	}
	unsafe {
		j_hal::x86::sti();
	}
	outcome
}

fn check_service(bar_base: u64, bar_len: u64, irq: u16) -> Result<(), &'static str> {
	let inner = state();
	if read_written(1, DATA_BIND / 8) != Some(0) {
		return Err("service 1 bind failed");
	}
	if read_written(1, DATA_SOCKET / 8) != Some(0) {
		return Err("service 1 socket refused");
	}
	if read_written(1, DATA_RECV_LEN / 8) != Some(REQUEST_PAYLOAD.len() as u64) {
		return Err("service 1 received request length");
	}
	let got = data_bytes(1, DATA_REQUEST, REQUEST_PAYLOAD.len()).ok_or("read user request")?;
	if got != REQUEST_PAYLOAD {
		return Err("service 1 received payload");
	}
	let _ = writeln!(
		serial::Console,
		"J: net user request ok len={}",
		REQUEST_PAYLOAD.len()
	);
	if read_written(1, DATA_SEND / 8) != Some(inner.tx_len as u64) {
		return Err("service 1 reply was not sent");
	}
	if inner.tx_frames == 0 || inner.tx_len == 0 {
		return Err("no reply frame was built");
	}
	if &inner.tx_payload[..inner.tx_payload_len] != REPLY_PAYLOAD {
		return Err("reply payload mismatch");
	}
	if inner.tx_src_port != NET_PORT || inner.tx_dst_port != PEER_PORT {
		return Err("reply ports mismatch");
	}
	let _ = writeln!(
		serial::Console,
		"J: net reply payload={} port={}",
		core::str::from_utf8(REPLY_PAYLOAD).map_err(|_| "reply text")?,
		inner.tx_dst_port
	);
	if read_written(1, DATA_DENIED / 8) != Some(E_NO_CAPABILITY as u64) {
		return Err("send without capability was allowed");
	}
	// HAL isolation: the service reaches its own BAR and DMA window, another
	// service does not, and the IRQ line routes only to service 1.
	if !inner.slots[1].active || !inner.slots[1].has_irq {
		return Err("service 1 slot is not bound");
	}
	if inner
		.hal
		.check_mmio_access(1, TOKEN_NET, bar_base, bar_len)
		.is_err()
	{
		return Err("service 1 own MMIO denied");
	}
	if inner.hal.check_mmio_access(2, TOKEN_NET, bar_base, bar_len) != Err(HalError::AccessDenied) {
		return Err("service 2 reached the network device MMIO");
	}
	if inner
		.hal
		.check_dma_access(1, TOKEN_NET, DMA_WINDOW_NET, DMA_WINDOW_LEN)
		.is_err()
	{
		return Err("service 1 own DMA denied");
	}
	if inner.hal.check_dma_access(1, TOKEN_NET, DMA_WINDOW_NET + DMA_WINDOW_LEN, 0x1000)
		!= Err(HalError::AccessDenied)
	{
		return Err("DMA outside the grant allowed");
	}
	if inner.hal.irq_owner(irq) != Some(1) {
		return Err("IRQ not routed to service 1");
	}
	inner.cross_denied = true;
	let _ = writeln!(serial::Console, "J: net isolation cross=denied");
	// Kernel-side capability checks: no ambient authority, no unbound service.
	if sys_bind(2, 0, 0) != E_NO_CAPABILITY {
		return Err("net bind without capability allowed");
	}
	if sys_socket(2, 7001, 0, CAP_NET_SERVICE as u64) != E_NOT_FOUND {
		return Err("unbound service opened a socket");
	}
	if sys_send(2, 0, 5, 0) != E_NO_CAPABILITY {
		return Err("net send without capability allowed");
	}
	if sys_send(2, 0, 5, CAP_NET_SERVICE as u64) != E_NOT_FOUND {
		return Err("unbound service sent a reply");
	}
	let _ = writeln!(serial::Console, "J: net capability denied");
	let _ = writeln!(serial::Console, "J: net done ok");
	Ok(())
}

/// Run the network-service proof when a virtio-net device is present; print
/// nothing when it is not (a plain, storage, drivers or handoff boot is
/// unchanged).
pub fn boot_if_present() {
	let mut hal = Hal::new();
	let scan = drivers::scan_into(&mut hal);
	if scan.net_count == 0 {
		return;
	}
	match selftest() {
		Ok(()) => {
			let _ = writeln!(serial::Console, "J: net ring3 ok");
		}
		Err(why) => {
			let _ = writeln!(serial::Console, "J: net FAIL {}", why);
		}
	}
}
