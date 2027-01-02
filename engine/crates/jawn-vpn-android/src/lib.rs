//! Android VpnService native VPN client over the house `j-vpn` protocol.
//!
//! This cdylib is the native half of the Android `VpnService` client that
//! replaces the embedded Tailscale AAR (job 00001384, parent 00001361,
//! `docs/home-vpn-engine.md`): Java establishes the TUN interface
//! (`VpnService.Builder.establish()`) and hands its fd here. Every IP packet
//! read from the fd is wrapped in a `j-vpn` data packet (the 60-byte header,
//! AEAD tag and 64-counter replay window from `kernel/crates/j-vpn`, via the
//! same `jawnos_vpnd::proto::PeerSession` the Linux daemon uses) and sent to
//! the peer over direct UDP; inbound packets are opened peer by peer (a
//! replay or forged tag moves no state) and written back to the TUN fd.
//!
//! No cipher lives here: the AEAD sits behind `j-vpn`'s `CryptoSuite` seam,
//! injected as a [`DynSuite`] (or, over the C ABI in [`abi`], a
//! `VpnCryptoVtable` function table). Until the house suite is wired the ABI
//! refuses to start rather than pretending to encrypt.
//!
//! The Tunnel relay channel stays `"unavailable"` here exactly as in
//! `jawnos-vpnd` until job 00001315 lands.

pub mod abi;

use std::fs::File;
use std::io::{self, Read, Write};
use std::net::{SocketAddr, UdpSocket};
use std::os::unix::io::{AsRawFd, FromRawFd, RawFd};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

use j_vpn::{
	parse_data_packet, CryptoSuite, DataHeader, PeerGrant, PeerId, VpnError, MAX_DATA_PACKET_LEN,
	MAX_PAYLOAD, TAG_LEN,
};
use jawnos_vpnd::proto::{packet_buffer, PeerSession};

/// A `CryptoSuite` behind a trait object so the C ABI can inject whatever
/// house AEAD the app provides without this crate owning a cipher.
pub struct DynSuite(pub Box<dyn CryptoSuite + Send + Sync>);

impl CryptoSuite for DynSuite {
	fn alg_id(&self) -> u8 {
		self.0.alg_id()
	}

	fn seal(&self, header: &DataHeader, plaintext: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		self.0.seal(header, plaintext, out)
	}

	fn open(&self, header: &DataHeader, sealed: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		self.0.open(header, sealed, out)
	}
}

/// The TUN seam: reads and writes whole IP packets (an Android TUN fd or a
/// test socket pair). Kept behind a trait so the device fd and the host test
/// drive the same client code.
pub trait TunIo: Send {
	fn read_packet(&mut self, buf: &mut [u8]) -> io::Result<usize>;
	fn write_packet(&mut self, buf: &[u8]) -> io::Result<usize>;
	/// The underlying fd when the TUN is a real fd (for poll(2)); None for a
	/// test seam that cannot be polled.
	fn raw_fd(&self) -> Option<RawFd> {
		None
	}
}

/// A TUN fd from `VpnService.Builder.establish()` (parcel fd detached to the
/// native side with `ParcelFileDescriptor.detachFd()`, never `getFd()`) made
/// non-blocking. Ownership transfers here: the client closes the fd on drop
/// (stop or a failed start after the fd was taken), which closes the VPN
/// interface, so Java must re-establish the interface after a failed start.
pub struct FdTun {
	file: File,
}

impl FdTun {
	pub fn from_fd(fd: RawFd) -> io::Result<Self> {
		if fd < 0 {
			return Err(io::Error::new(io::ErrorKind::InvalidInput, "the tun fd is negative"));
		}
		unsafe {
			let flags = libc::fcntl(fd, libc::F_GETFL);
			if flags >= 0 {
				libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
			}
		}
		Ok(FdTun { file: unsafe { File::from_raw_fd(fd) } })
	}

	pub fn fd(&self) -> RawFd {
		self.file.as_raw_fd()
	}
}

impl TunIo for FdTun {
	fn read_packet(&mut self, buf: &mut [u8]) -> io::Result<usize> {
		self.file.read(buf)
	}

	fn write_packet(&mut self, buf: &[u8]) -> io::Result<usize> {
		self.file.write(buf)
	}

	fn raw_fd(&self) -> Option<RawFd> {
		Some(self.fd())
	}
}

/// One peer the client may talk to: its 32-byte identity, UDP address, key
/// epoch and the capability grant (prefixes and/or exit node).
pub struct PeerConfig {
	pub peer_id: PeerId,
	pub addr: SocketAddr,
	pub epoch: u32,
	pub grant: PeerGrant,
}

/// Counters the status JSON reports.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct VpnStats {
	pub packets_in: u64,
	pub packets_out: u64,
	pub bytes_in: u64,
	pub bytes_out: u64,
	pub refused: u64,
	pub replay_refused: u64,
	pub grant_refused: u64,
}

struct PeerRoute<S: CryptoSuite> {
	peer_id: PeerId,
	addr: SocketAddr,
	grant: PeerGrant,
	session: PeerSession<S>,
}

/// The IPv4 destination address of an IP packet (None when the packet is not
/// IPv4). Used only for the per-peer grant lookup; the packet itself is sealed
/// unchanged.
pub fn ipv4_dest(packet: &[u8]) -> Option<u32> {
	if packet.len() < 20 || packet[0] >> 4 != 4 {
		return None;
	}
	Some(u32::from_be_bytes([packet[16], packet[17], packet[18], packet[19]]))
}

fn would_block(error: &io::Error) -> bool {
	error.kind() == io::ErrorKind::WouldBlock
}

/// The deterministic core: one TUN fd, one direct UDP socket and a small peer
/// table. `poll_once` drains the TUN into sealed UDP datagrams and the UDP
/// socket into opened packets on the TUN, the way the Android client thread
/// loops.
pub struct VpnEngine<S: CryptoSuite> {
	tun: Box<dyn TunIo>,
	socket: UdpSocket,
	local: SocketAddr,
	peers: Vec<PeerRoute<S>>,
	stats: VpnStats,
	crypto_alg: u8,
}

const DRAIN_LIMIT: usize = 64;

impl<S: CryptoSuite> VpnEngine<S> {
	pub fn new(
		tun: Box<dyn TunIo>,
		socket: UdpSocket,
		peers: Vec<(PeerConfig, S)>,
	) -> io::Result<Self> {
		socket.set_nonblocking(true)?;
		let local = socket.local_addr()?;
		let mut routes = Vec::new();
		let mut crypto_alg = 0;
		for (config, suite) in peers {
			let alg = suite.alg_id();
			if crypto_alg == 0 {
				crypto_alg = alg;
			}
			routes.push(PeerRoute {
				peer_id: config.peer_id,
				addr: config.addr,
				grant: config.grant,
				session: PeerSession::new(config.peer_id, config.epoch, suite),
			});
		}
		Ok(VpnEngine { tun, socket, local, peers: routes, stats: VpnStats::default(), crypto_alg })
	}

	pub fn local_addr(&self) -> SocketAddr {
		self.local
	}

	pub fn crypto_alg(&self) -> u8 {
		self.crypto_alg
	}

	pub fn stats(&self) -> VpnStats {
		self.stats
	}

	pub fn peer_count(&self) -> usize {
		self.peers.len()
	}

	/// The TUN fd (when the seam is a real fd) and the UDP socket fd, for the
	/// client thread's poll(2) wait.
	pub fn tun_fd(&self) -> Option<RawFd> {
		self.tun.raw_fd()
	}

	pub fn socket_fd(&self) -> RawFd {
		self.socket.as_raw_fd()
	}

	/// One pass: drain every queued packet from the TUN (seal + send) and every
	/// queued UDP datagram (open + write to the TUN). Returns
	/// `(packets read from the tun, packets written to the tun)`.
	pub fn poll_once(&mut self) -> io::Result<(usize, usize)> {
		let mut from_tun = 0usize;
		let mut to_tun = 0usize;
		let mut buf = [0u8; MAX_PAYLOAD];
		while from_tun < DRAIN_LIMIT {
			match self.tun.read_packet(&mut buf) {
				Ok(n) if n > 0 => {
					self.send_from_tun(&buf[..n]);
					from_tun += 1;
				}
				Ok(_) => break,
				Err(error) if would_block(&error) => break,
				Err(_) => break,
			}
		}
		let mut wire = packet_buffer();
		let mut out = [0u8; MAX_PAYLOAD];
		while to_tun < DRAIN_LIMIT {
			match self.socket.recv_from(&mut wire) {
				Ok((n, _from)) => {
					if self.handle_from_peer(&wire[..n], &mut out) {
						to_tun += 1;
					}
				}
				Err(error) if would_block(&error) => break,
				Err(_) => break,
			}
		}
		Ok((from_tun, to_tun))
	}

	/// Route an outbound packet: the longest prefix in any peer's grant, or an
	/// exit node's default route. A packet no grant allows is refused.
	fn route_index(&self, dest: Option<u32>) -> Option<usize> {
		if let Some(dest) = dest {
			let mut best: Option<(usize, u8)> = None;
			for (index, peer) in self.peers.iter().enumerate() {
				if let Some(prefix) = peer.grant.lookup(dest) {
					let longer = best.map(|(_, len)| prefix.prefix_len > len).unwrap_or(true);
					if longer {
						best = Some((index, prefix.prefix_len));
					}
				}
			}
			if let Some((index, _)) = best {
				return Some(index);
			}
		}
		self.peers.iter().position(|peer| peer.grant.allow_exit())
	}

	fn send_from_tun(&mut self, packet: &[u8]) {
		if packet.is_empty() || packet.len().saturating_add(TAG_LEN) > MAX_PAYLOAD {
			self.stats.refused += 1;
			return;
		}
		let dest = ipv4_dest(packet);
		let Some(index) = self.route_index(dest) else {
			self.stats.grant_refused += 1;
			self.stats.refused += 1;
			return;
		};
		let mut wire = packet_buffer();
		let sent = {
			let peer = &mut self.peers[index];
			match peer.session.seal(packet, &mut wire) {
				Ok(n) => self.socket.send_to(&wire[..n], peer.addr).is_ok(),
				Err(_) => false,
			}
		};
		if sent {
			self.stats.packets_out += 1;
			self.stats.bytes_out += packet.len() as u64;
		} else {
			self.stats.refused += 1;
		}
	}

	fn handle_from_peer(&mut self, packet: &[u8], out: &mut [u8]) -> bool {
		if packet.len() > MAX_DATA_PACKET_LEN {
			self.stats.refused += 1;
			return false;
		}
		let Ok((header, _payload)) = parse_data_packet(packet) else {
			self.stats.refused += 1;
			return false;
		};
		let Some(index) = self.peers.iter().position(|peer| peer.peer_id == header.peer) else {
			self.stats.refused += 1;
			return false;
		};
		let opened = match self.peers[index].session.open(packet, out) {
			Ok(n) => n,
			Err(VpnError::Replay) => {
				self.stats.replay_refused += 1;
				self.stats.refused += 1;
				return false;
			}
			Err(_) => {
				self.stats.refused += 1;
				return false;
			}
		};
		match self.tun.write_packet(&out[..opened]) {
			Ok(written) if written == opened => {
				self.stats.packets_in += 1;
				self.stats.bytes_in += opened as u64;
				true
			}
			_ => {
				self.stats.refused += 1;
				false
			}
		}
	}

	/// The status record `docs/home-vpn-engine.md` and `/manager/network/status`
	/// read on the Linux daemon, in the same field names, for the Android
	/// client. Direct UDP only: the Tunnel relay channel stays unavailable.
	pub fn status_json(&self, running: bool) -> String {
		format!(
			"{{\"running\":{},\"remote\":\"udp\",\"relay\":\"unavailable\",\"proto\":\"jvpn\",\"crypto_alg\":{},\"local_addr\":\"{}\",\"peers\":{},\"packets_in\":{},\"packets_out\":{},\"bytes_in\":{},\"bytes_out\":{},\"refused\":{},\"replay_refused\":{},\"grant_refused\":{}}}",
			running,
			self.crypto_alg,
			self.local,
			self.peers.len(),
			self.stats.packets_in,
			self.stats.packets_out,
			self.stats.bytes_in,
			self.stats.bytes_out,
			self.stats.refused,
			self.stats.replay_refused,
			self.stats.grant_refused
		)
	}
}

/// Wait until the TUN fd or the UDP socket is readable, or `timeout_ms`
/// elapses (`libc::poll(2)`). The client thread wakes when a packet arrives
/// and backs off to a 50 ms poll timeout when idle instead of spinning at
/// 200 wakeups/s (Freja II review, job 00001384).
fn wait_readable(tun_fd: Option<RawFd>, socket_fd: RawFd, timeout_ms: i32) {
	let Some(tun_fd) = tun_fd else {
		std::thread::sleep(Duration::from_millis(timeout_ms.max(1) as u64));
		return;
	};
	if socket_fd < 0 {
		std::thread::sleep(Duration::from_millis(timeout_ms.max(1) as u64));
		return;
	}
	let mut fds = [
		libc::pollfd { fd: tun_fd, events: libc::POLLIN, revents: 0 },
		libc::pollfd { fd: socket_fd, events: libc::POLLIN, revents: 0 },
	];
	unsafe {
		libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout_ms);
	}
}

/// A running VPN client: the engine on a polling thread (5 ms idle cadence),
/// stop-flag driven. `status_json` is safe to call from the JNI thread.
pub struct VpnClient<S: CryptoSuite + Send + 'static> {
	engine: Arc<Mutex<VpnEngine<S>>>,
	stop: Arc<AtomicBool>,
	thread: Option<JoinHandle<()>>,
}

impl<S: CryptoSuite + Send + 'static> VpnClient<S> {
	pub fn start(engine: VpnEngine<S>) -> Self {
		let engine = Arc::new(Mutex::new(engine));
		let stop = Arc::new(AtomicBool::new(false));
		let thread_engine = Arc::clone(&engine);
		let thread_stop = Arc::clone(&stop);
		let thread = std::thread::Builder::new()
			.name("jawn-vpn".to_string())
			.spawn(move || {
				let mut idle_ms: i32 = 0;
				while !thread_stop.load(Ordering::Relaxed) {
					let (traffic, tun_fd, socket_fd) = match thread_engine.lock() {
						Ok(mut guard) => {
							let traffic = guard
								.poll_once()
								.map(|(from_tun, to_tun)| from_tun + to_tun)
								.unwrap_or(0);
							(traffic, guard.tun_fd(), guard.socket_fd())
						}
						Err(_) => (0, None, -1),
					};
					if traffic > 0 {
						idle_ms = 0;
						continue;
					}
					idle_ms = if idle_ms == 0 { 5 } else { (idle_ms * 5).min(50) };
					wait_readable(tun_fd, socket_fd, idle_ms);
				}
			})
			.ok();
		VpnClient { engine, stop, thread }
	}

	pub fn status_json(&self) -> String {
		match self.engine.lock() {
			Ok(guard) => guard.status_json(!self.stop.load(Ordering::Relaxed)),
			Err(_) => "{\"running\":false,\"remote\":\"udp\",\"relay\":\"unavailable\",\"error\":\"engine lock poisoned\"}"
				.to_string(),
		}
	}

	pub fn stop(mut self) {
		self.shutdown();
	}

	fn shutdown(&mut self) {
		self.stop.store(true, Ordering::Relaxed);
		if let Some(handle) = self.thread.take() {
			let _ = handle.join();
		}
	}
}

impl<S: CryptoSuite + Send + 'static> Drop for VpnClient<S> {
	fn drop(&mut self) {
		self.shutdown();
	}
}
