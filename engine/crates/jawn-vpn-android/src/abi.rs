//! The plain C ABI the Android JNI shim (`JawnVpnAndroidJni.cpp`) resolves with
//! dlopen/dlsym, the same pattern as `jawn-web-android` (`src/abi.rs`) and the
//! other engine cdylibs: the Rust side exports `jawn_vpn_android_*`, the C++
//! shim exports the `Java_com_jawnos_app_JawnVpnNative_*` JNI symbols.
//!
//! The AEAD is injected through [`VpnCryptoVtable`]: the app passes its house
//! `CryptoSuite` function pointers (`seal`/`open` over the j-vpn header AAD,
//! epoch, counter and peer identity) and this crate never implements a cipher.
//! Until a suite is injected `jawn_vpn_android_start` refuses with an error in
//! the status record instead of pretending to encrypt.

use std::cell::RefCell;
use std::ffi::{CStr, CString};
use std::net::{SocketAddr, UdpSocket};
use std::os::raw::{c_char, c_int, c_void};
use std::sync::Mutex;

use j_vpn::{
	CryptoSuite, DataHeader, PeerGrant, PeerId, Prefix, VpnError, DATA_HEADER_LEN, MAX_PREFIXES,
};

use crate::{DynSuite, FdTun, PeerConfig, VpnClient, VpnEngine};

/// The house `CryptoSuite` vtable the app supplies (AEAD + hybrid handshake
/// owns the keys; this side only frames). `aad` is the 60-byte j-vpn data
/// header the AEAD authenticates (magic, version, cipher alg, epoch, peer id,
/// counter, payload length, checksum); return the written length or a negative
/// value on failure.
#[repr(C)]
pub struct VpnCryptoVtable {
	pub alg_id: u8,
	pub user: *mut c_void,
	pub seal: Option<
		unsafe extern "C" fn(
			user: *mut c_void,
			aad: *const u8,
			aad_len: usize,
			plaintext: *const u8,
			plaintext_len: usize,
			out: *mut u8,
			out_cap: usize,
		) -> isize,
	>,
	pub open: Option<
		unsafe extern "C" fn(
			user: *mut c_void,
			aad: *const u8,
			aad_len: usize,
			sealed: *const u8,
			sealed_len: usize,
			out: *mut u8,
			out_cap: usize,
		) -> isize,
	>,
}

type SealFn = unsafe extern "C" fn(
	user: *mut c_void,
	aad: *const u8,
	aad_len: usize,
	plaintext: *const u8,
	plaintext_len: usize,
	out: *mut u8,
	out_cap: usize,
) -> isize;
type OpenFn = unsafe extern "C" fn(
	user: *mut c_void,
	aad: *const u8,
	aad_len: usize,
	sealed: *const u8,
	sealed_len: usize,
	out: *mut u8,
	out_cap: usize,
) -> isize;

struct VtableSuite {
	alg: u8,
	user: usize,
	seal_fn: SealFn,
	open_fn: OpenFn,
}

// The vtable holds a user pointer owned by the caller (the app's crypto
// context lives for the process lifetime, like the JNI host objects).
unsafe impl Send for VtableSuite {}
unsafe impl Sync for VtableSuite {}

impl VtableSuite {
	fn clone_ref(&self) -> VtableSuite {
		VtableSuite { alg: self.alg, user: self.user, seal_fn: self.seal_fn, open_fn: self.open_fn }
	}
}

impl CryptoSuite for VtableSuite {
	fn alg_id(&self) -> u8 {
		self.alg
	}

	fn seal(&self, header: &DataHeader, plaintext: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		let mut aad = [0u8; DATA_HEADER_LEN];
		let aad_len = header.aad(&mut aad)?;
		let n = unsafe {
			(self.seal_fn)(
				self.user as *mut c_void,
				aad.as_ptr(),
				aad_len,
				plaintext.as_ptr(),
				plaintext.len(),
				out.as_mut_ptr(),
				out.len(),
			)
		};
		if n < 0 || (n as usize) > out.len() {
			Err(VpnError::BadChecksum)
		} else {
			Ok(n as usize)
		}
	}

	fn open(&self, header: &DataHeader, sealed: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		let mut aad = [0u8; DATA_HEADER_LEN];
		let aad_len = header.aad(&mut aad)?;
		let n = unsafe {
			(self.open_fn)(
				self.user as *mut c_void,
				aad.as_ptr(),
				aad_len,
				sealed.as_ptr(),
				sealed.len(),
				out.as_mut_ptr(),
				out.len(),
			)
		};
		if n < 0 || (n as usize) > out.len() {
			Err(VpnError::BadChecksum)
		} else {
			Ok(n as usize)
		}
	}
}

struct AbiPeer {
	peer_id: PeerId,
	addr: String,
	epoch: u32,
	allow_exit: bool,
	prefixes: Vec<Prefix>,
}

struct AbiConfig {
	listen: String,
	peers: Vec<AbiPeer>,
}

/// A bounded peer table, like the kernel's `MAX_PEERS` (the ABI table is a
/// little larger to allow a house roster with a few spares).
const MAX_ABI_PEERS: usize = 64;

static CONFIG: Mutex<Option<AbiConfig>> = Mutex::new(None);
static SUITE: Mutex<Option<VtableSuite>> = Mutex::new(None);
static CLIENT: Mutex<Option<VpnClient<DynSuite>>> = Mutex::new(None);
static LAST_ERROR: Mutex<Option<String>> = Mutex::new(None);

thread_local! {
	static STATUS: RefCell<CString> = RefCell::new(CString::new("{}").expect("static json"));
}

fn clear_error() {
	if let Ok(mut guard) = LAST_ERROR.lock() {
		*guard = None;
	}
}

fn set_error(message: impl Into<String>) {
	if let Ok(mut guard) = LAST_ERROR.lock() {
		*guard = Some(message.into());
	}
}

/// The string behind a caller-owned C pointer. # Safety: `ptr` must be null
/// or a valid NUL-terminated string for the duration of the call.
unsafe fn c_text<'a>(ptr: *const c_char) -> Option<&'a str> {
	if ptr.is_null() {
		return None;
	}
	CStr::from_ptr(ptr).to_str().ok()
}

fn parse_hex_peer(text: &str) -> Option<PeerId> {
	let bytes = text.as_bytes();
	if bytes.len() != 64 {
		return None;
	}
	let mut id = [0u8; 32];
	for i in 0..32 {
		let hi = (bytes[i * 2] as char).to_digit(16)?;
		let lo = (bytes[i * 2 + 1] as char).to_digit(16)?;
		id[i] = ((hi << 4) | lo) as u8;
	}
	Some(id)
}

fn parse_prefix(text: &str) -> Option<Prefix> {
	let (addr, len) = text.split_once('/')?;
	let octets: Vec<u8> = addr
		.split('.')
		.map(|part| part.parse::<u8>().ok())
		.collect::<Option<Vec<u8>>>()?;
	if octets.len() != 4 {
		return None;
	}
	let network = u32::from_be_bytes([octets[0], octets[1], octets[2], octets[3]]);
	let prefix_len: u8 = len.parse().ok()?;
	Prefix::new(network, prefix_len).ok()
}

fn json_escape(text: &str) -> String {
	let mut out = String::with_capacity(text.len());
	for ch in text.chars() {
		match ch {
			'"' => out.push_str("\\\""),
			'\\' => out.push_str("\\\\"),
			'\n' => out.push_str("\\n"),
			'\r' => out.push_str("\\r"),
			c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
			c => out.push(c),
		}
	}
	out
}

/// Reset the pending client configuration (call before adding peers).
#[no_mangle]
pub extern "C" fn jawn_vpn_android_config_reset() -> c_int {
	clear_error();
	if let Ok(mut guard) = CONFIG.lock() {
		*guard = Some(AbiConfig { listen: "0.0.0.0:0".to_string(), peers: Vec::new() });
		return 1;
	}
	0
}

/// Set the local UDP bind address (default `0.0.0.0:0`).
#[no_mangle]
pub extern "C" fn jawn_vpn_android_config_listen(addr: *const c_char) -> c_int {
	let Some(addr) = (unsafe { c_text(addr) }) else {
		set_error("the listen address is missing");
		return 0;
	};
	if addr.parse::<SocketAddr>().is_err() {
		set_error("the listen address must be ip:port");
		return 0;
	}
	let Ok(mut guard) = CONFIG.lock() else {
		return 0;
	};
	let config = guard.get_or_insert_with(|| AbiConfig { listen: "0.0.0.0:0".to_string(), peers: Vec::new() });
	config.listen = addr.to_string();
	1
}

/// Add one peer: 64 hex chars (32-byte peer id, matches `j-vpn` PEER_ID_LEN),
/// its UDP `ip:port`, key epoch and whether it is an exit node. Returns the
/// peer index for `config_prefix`, or -1 on error.
#[no_mangle]
pub extern "C" fn jawn_vpn_android_config_peer(
	peer_hex: *const c_char,
	addr: *const c_char,
	epoch: u32,
	allow_exit: c_int,
) -> c_int {
	let (Some(hex), Some(addr)) = (unsafe { c_text(peer_hex) }, unsafe { c_text(addr) }) else {
		set_error("the peer id or address is missing");
		return -1;
	};
	let Some(peer_id) = parse_hex_peer(hex) else {
		set_error("the peer id must be 64 hex characters (32 bytes)");
		return -1;
	};
	if addr.parse::<SocketAddr>().is_err() {
		set_error("the peer address must be ip:port");
		return -1;
	}
	let Ok(mut guard) = CONFIG.lock() else {
		return -1;
	};
	let config = guard.get_or_insert_with(|| AbiConfig { listen: "0.0.0.0:0".to_string(), peers: Vec::new() });
	if config.peers.len() >= MAX_ABI_PEERS {
		set_error("too many peers (max 64)");
		return -1;
	}
	config.peers.push(AbiPeer {
		peer_id,
		addr: addr.to_string(),
		epoch,
		allow_exit: allow_exit != 0,
		prefixes: Vec::new(),
	});
	(config.peers.len() - 1) as c_int
}

/// Add a routed prefix (e.g. `10.0.0.0/24`) to peer `index`'s grant.
#[no_mangle]
pub extern "C" fn jawn_vpn_android_config_prefix(index: c_int, prefix: *const c_char) -> c_int {
	let Some(text) = (unsafe { c_text(prefix) }) else {
		set_error("the prefix is missing");
		return 0;
	};
	let Some(prefix) = parse_prefix(text) else {
		set_error("the prefix must be a.b.c.d/len");
		return 0;
	};
	let Ok(mut guard) = CONFIG.lock() else {
		return 0;
	};
	let Some(config) = guard.as_mut() else {
		set_error("call jawn_vpn_android_config_reset first");
		return 0;
	};
	if index < 0 {
		set_error("no such peer index");
		return 0;
	}
	let Some(peer) = config.peers.get_mut(index as usize) else {
		set_error("no such peer index");
		return 0;
	};
	if peer.prefixes.len() >= MAX_PREFIXES {
		set_error("the peer grant is full");
		return 0;
	}
	peer.prefixes.push(prefix);
	1
}

/// Inject the house crypto suite vtable. The client owns no cipher.
#[no_mangle]
pub extern "C" fn jawn_vpn_android_set_crypto(vtable: *const VpnCryptoVtable) -> c_int {
	if vtable.is_null() {
		set_error("the crypto vtable is missing");
		return 0;
	}
	let vtable = unsafe { &*vtable };
	let (Some(seal), Some(open)) = (vtable.seal, vtable.open) else {
		set_error("the crypto vtable needs both seal and open");
		return 0;
	};
	if !j_vpn::cipher_alg_supported(vtable.alg_id) {
		set_error("unsupported cipher alg id");
		return 0;
	}
	let suite = VtableSuite { alg: vtable.alg_id, user: vtable.user as usize, seal_fn: seal, open_fn: open };
	if let Ok(mut guard) = SUITE.lock() {
		*guard = Some(suite);
		return 1;
	}
	0
}

/// Start the client on a TUN fd. Returns 1 started, 0 refused (the status
/// record names why). `tun_fd` ownership transfers on success: Java must pass
/// `ParcelFileDescriptor.detachFd()`, never `getFd()`. The fd is closed when
/// the client stops, or when `VpnEngine` construction fails after the fd was
/// taken (the status error says so; re-establish the interface).
#[no_mangle]
pub extern "C" fn jawn_vpn_android_start(tun_fd: c_int) -> c_int {
	clear_error();
	let previous = CLIENT.lock().ok().and_then(|mut guard| guard.take());
	if let Some(client) = previous {
		client.stop();
	}
	let suite = match SUITE.lock() {
		Ok(guard) => guard.as_ref().map(VtableSuite::clone_ref),
		Err(_) => None,
	};
	let Some(suite) = suite else {
		set_error("no crypto suite injected");
		return 0;
	};
	let config = match CONFIG.lock() {
		Ok(guard) => match guard.as_ref() {
			Some(config) => AbiConfig {
				listen: config.listen.clone(),
				peers: config
					.peers
					.iter()
					.map(|peer| AbiPeer {
						peer_id: peer.peer_id,
						addr: peer.addr.clone(),
						epoch: peer.epoch,
						allow_exit: peer.allow_exit,
						prefixes: peer.prefixes.clone(),
					})
					.collect(),
			},
			None => {
				set_error("no configuration");
				return 0;
			}
		},
		Err(_) => return 0,
	};
	if config.peers.is_empty() {
		set_error("at least one peer is required");
		return 0;
	}
	let listen: SocketAddr = match config.listen.parse() {
		Ok(addr) => addr,
		Err(_) => {
			set_error("bad listen address");
			return 0;
		}
	};
	let socket = match UdpSocket::bind(listen) {
		Ok(socket) => socket,
		Err(error) => {
			set_error(format!("udp bind failed: {error}"));
			return 0;
		}
	};
	if let Err(error) = socket.set_nonblocking(true) {
		set_error(format!("udp nonblocking failed: {error}"));
		return 0;
	}
	let mut peers = Vec::new();
	for peer in &config.peers {
		let addr: SocketAddr = match peer.addr.parse() {
			Ok(addr) => addr,
			Err(_) => {
				set_error("bad peer address");
				return 0;
			}
		};
		let mut grant = PeerGrant::new();
		grant.set_exit(peer.allow_exit);
		for prefix in &peer.prefixes {
			if grant.add_prefix(*prefix).is_err() {
				set_error("the peer grant is full");
				return 0;
			}
		}
		let injected = VtableSuite {
			alg: suite.alg,
			user: suite.user,
			seal_fn: suite.seal_fn,
			open_fn: suite.open_fn,
		};
		peers.push((PeerConfig { peer_id: peer.peer_id, addr, epoch: peer.epoch, grant }, DynSuite(Box::new(injected))));
	}
	// The fd is taken LAST, after every fallible check: from_fd transfers
	// ownership (File closes it on drop), so an earlier failure leaves the
	// caller's fd open.
	let tun = match FdTun::from_fd(tun_fd) {
		Ok(tun) => tun,
		Err(error) => {
			set_error(format!("bad tun fd: {error}"));
			return 0;
		}
	};
	let engine = match VpnEngine::new(Box::new(tun), socket, peers) {
		Ok(engine) => engine,
		Err(error) => {
			set_error(format!(
				"vpn engine: {error} (the tun fd was taken and closed; re-establish the VpnService interface)"
			));
			return 0;
		}
	};
	let client = VpnClient::start(engine);
	if let Ok(mut guard) = CLIENT.lock() {
		*guard = Some(client);
		return 1;
	}
	0
}

/// Stop the running client (closes the TUN fd with it).
#[no_mangle]
pub extern "C" fn jawn_vpn_android_stop() -> c_int {
	let previous = CLIENT.lock().ok().and_then(|mut guard| guard.take());
	if let Some(client) = previous {
		client.stop();
	}
	1
}

/// The status JSON (same field names as the Linux daemon's status record).
/// The pointer is a thread-local buffer valid until the next call on the same
/// thread; copy it before the next call.
#[no_mangle]
pub extern "C" fn jawn_vpn_android_status() -> *const c_char {
	let json = current_status();
	STATUS.with(|cell| {
		let mut buffer = cell.borrow_mut();
		if let Ok(text) = CString::new(json) {
			*buffer = text;
		}
		buffer.as_ptr()
	})
}

fn current_status() -> String {
	if let Ok(guard) = CLIENT.lock() {
		if let Some(client) = guard.as_ref() {
			return client.status_json();
		}
	}
	let error = LAST_ERROR.lock().ok().and_then(|guard| guard.clone());
	let mut out = String::from(
		"{\"running\":false,\"remote\":\"udp\",\"relay\":\"unavailable\",\"proto\":\"jvpn\"",
	);
	if let Some(error) = error {
		out.push_str(",\"error\":\"");
		out.push_str(&json_escape(&error));
		out.push('"');
	}
	out.push('}');
	out
}
