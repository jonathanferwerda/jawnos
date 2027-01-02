//! Host tests for the Android VpnService native VPN client (job 00001384).
//!
//! The TUN seam is a `UnixDatagram` socket pair (the Android side hands a
//! `VpnService` TUN fd), the peer is a loopback UDP socket with its own
//! `j-vpn` PeerSession and the same deterministic test CryptoSuite. Covers the
//! framing/AEAD/replay/grant path over direct UDP and the C ABI the JNI shim
//! resolves, with no device and no cipher owned by this crate.

use std::ffi::{CStr, CString};
use std::net::{SocketAddr, UdpSocket};
use std::os::fd::IntoRawFd;
use std::os::raw::c_void;
use std::os::unix::net::UnixDatagram;
use std::time::Duration;

use j_vpn::{
	parse_data_packet, CryptoSuite, DataHeader, PeerGrant, PeerId, Prefix, VpnError,
	ALG_AES256_GCM, TAG_LEN,
};
use jawn_vpn_android::abi::{
	jawn_vpn_android_config_listen, jawn_vpn_android_config_peer, jawn_vpn_android_config_prefix,
	jawn_vpn_android_config_reset, jawn_vpn_android_set_crypto, jawn_vpn_android_start,
	jawn_vpn_android_status, jawn_vpn_android_stop, VpnCryptoVtable,
};
use jawn_vpn_android::{DynSuite, FdTun, PeerConfig, VpnClient, VpnEngine};
use jawnos_vpnd::proto::PeerSession;

/// Deterministic stand-in for the injected house AEAD (never a real cipher).
struct TestSuite {
	key: u8,
}

impl CryptoSuite for TestSuite {
	fn alg_id(&self) -> u8 {
		ALG_AES256_GCM
	}

	fn seal(&self, _header: &DataHeader, plaintext: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		let need = plaintext.len() + TAG_LEN;
		if out.len() < need {
			return Err(VpnError::BufferTooSmall);
		}
		for (i, byte) in plaintext.iter().enumerate() {
			out[i] = byte ^ self.key;
		}
		for i in plaintext.len()..need {
			out[i] = self.key;
		}
		Ok(need)
	}

	fn open(&self, _header: &DataHeader, sealed: &[u8], out: &mut [u8]) -> Result<usize, VpnError> {
		if sealed.len() < TAG_LEN {
			return Err(VpnError::Truncated);
		}
		let plain_len = sealed.len() - TAG_LEN;
		if out.len() < plain_len {
			return Err(VpnError::BufferTooSmall);
		}
		if sealed[plain_len..].iter().any(|byte| *byte != self.key) {
			return Err(VpnError::BadChecksum);
		}
		for (i, byte) in sealed[..plain_len].iter().enumerate() {
			out[i] = byte ^ self.key;
		}
		Ok(plain_len)
	}
}

fn peer_id(seed: u8) -> PeerId {
	let mut id = [0u8; 32];
	for (i, byte) in id.iter_mut().enumerate() {
		*byte = seed.wrapping_add(i as u8).max(1);
	}
	id
}

fn ipv4_packet(src: [u8; 4], dst: [u8; 4]) -> Vec<u8> {
	let mut packet = vec![0u8; 28];
	packet[0] = 0x45;
	packet[2..4].copy_from_slice(&28u16.to_be_bytes());
	packet[8] = 64;
	packet[12..16].copy_from_slice(&src);
	packet[16..20].copy_from_slice(&dst);
	packet[20..28].copy_from_slice(b"payload!");
	packet
}

struct Fixture {
	engine: VpnEngine<DynSuite>,
	remote: UdpSocket,
	remote_session: PeerSession<TestSuite>,
	tun_peer: UnixDatagram,
	local_addr: SocketAddr,
}

fn fixture(allow_exit: bool) -> Fixture {
	let id = peer_id(7);
	let tun_pair = UnixDatagram::pair().expect("tun pair");
	let tun_fd = tun_pair.0.into_raw_fd();
	let remote = UdpSocket::bind("127.0.0.1:0").expect("remote udp");
	remote.set_nonblocking(true).expect("remote nonblocking");
	let local = UdpSocket::bind("127.0.0.1:0").expect("local udp");
	let mut grant = PeerGrant::new();
	if allow_exit {
		grant.set_exit(true);
	} else {
		grant
			.add_prefix(Prefix::new(u32::from_be_bytes([10, 0, 0, 0]), 24).expect("prefix"))
			.expect("grant");
	}
	let config = PeerConfig {
		peer_id: id,
		addr: remote.local_addr().expect("remote addr"),
		epoch: 1,
		grant,
	};
	let tun = FdTun::from_fd(tun_fd).expect("fd tun");
	let engine = VpnEngine::new(
		Box::new(tun),
		local,
		vec![(config, DynSuite(Box::new(TestSuite { key: 0x5a })))],
	)
	.expect("engine");
	let local_addr = engine.local_addr();
	tun_pair.1.set_nonblocking(true).expect("tun peer nonblocking");
	let remote_session = PeerSession::new(id, 1, TestSuite { key: 0x5a });
	Fixture { engine, remote, remote_session, tun_peer: tun_pair.1, local_addr }
}

fn wait_for_tun(fixture: &mut Fixture) -> usize {
	let mut total = 0;
	for _ in 0..100 {
		let (_, to_tun) = fixture.engine.poll_once().expect("poll");
		total += to_tun;
		if total > 0 {
			break;
		}
		std::thread::sleep(Duration::from_millis(1));
	}
	total
}

#[test]
fn tun_packet_is_sealed_to_the_peer_and_a_reply_reaches_the_tun() {
	let mut f = fixture(false);
	let packet = ipv4_packet([10, 0, 0, 1], [10, 0, 0, 5]);
	f.tun_peer.send(&packet).expect("write to tun");
	let (from_tun, _) = f.engine.poll_once().expect("poll");
	assert_eq!(from_tun, 1, "the tun packet was read");
	let mut wire = [0u8; 2048];
	let (n, from) = f.remote.recv_from(&mut wire).expect("peer got the datagram");
	assert_eq!(from, f.local_addr, "sent from the client's bound UDP socket");
	let (header, _) = parse_data_packet(&wire[..n]).expect("j-vpn header");
	assert_eq!(header.peer, peer_id(7));
	assert_eq!(header.counter, 0);
	let mut recovered = [0u8; 2048];
	let got = f.remote_session.open(&wire[..n], &mut recovered).expect("peer opens");
	assert_eq!(&recovered[..got], packet.as_slice(), "the IP packet is the plaintext");

	let reply = ipv4_packet([10, 0, 0, 5], [10, 0, 0, 1]);
	let mut sealed = [0u8; 2048];
	let sealed_len = f.remote_session.seal(&reply, &mut sealed).expect("peer seals");
	f.remote.send_to(&sealed[..sealed_len], f.local_addr).expect("send reply");
	assert_eq!(wait_for_tun(&mut f), 1, "the reply reached the tun");
	let mut buf = [0u8; 2048];
	let n = f.tun_peer.recv(&mut buf).expect("read tun");
	assert_eq!(&buf[..n], reply.as_slice());
	assert_eq!(f.engine.stats().packets_in, 1);
	assert_eq!(f.engine.stats().packets_out, 1);
}

#[test]
fn replayed_packet_is_refused_without_touching_the_tun() {
	let mut f = fixture(false);
	let reply = ipv4_packet([10, 0, 0, 5], [10, 0, 0, 1]);
	let mut sealed = [0u8; 2048];
	let sealed_len = f.remote_session.seal(&reply, &mut sealed).expect("peer seals");
	f.remote.send_to(&sealed[..sealed_len], f.local_addr).expect("send reply");
	assert_eq!(wait_for_tun(&mut f), 1);
	let mut buf = [0u8; 2048];
	assert_eq!(f.tun_peer.recv(&mut buf).expect("read tun"), reply.len());
	// The same counter again is a replay: refused, nothing written.
	f.remote.send_to(&sealed[..sealed_len], f.local_addr).expect("replay");
	assert_eq!(wait_for_tun(&mut f), 0);
	assert_eq!(f.engine.stats().replay_refused, 1);
	assert!(f.tun_peer.recv(&mut buf).is_err(), "no replayed packet reached the tun");
}

#[test]
fn packet_no_grant_covers_is_refused_and_an_exit_node_takes_the_default_route() {
	let mut f = fixture(false);
	let denied = ipv4_packet([10, 0, 0, 1], [192, 168, 1, 9]);
	f.tun_peer.send(&denied).expect("write to tun");
	let (from_tun, _) = f.engine.poll_once().expect("poll");
	assert_eq!(from_tun, 1);
	let mut wire = [0u8; 2048];
	assert!(f.remote.recv_from(&mut wire).is_err(), "no datagram for an ungranted dst");
	assert_eq!(f.engine.stats().grant_refused, 1);

	let mut exit = fixture(true);
	let outside = ipv4_packet([10, 0, 0, 1], [8, 8, 8, 8]);
	exit.tun_peer.send(&outside).expect("write to tun");
	let (from_tun, _) = exit.engine.poll_once().expect("poll");
	assert_eq!(from_tun, 1);
	let (n, _) = exit.remote.recv_from(&mut wire).expect("exit node takes the default route");
	assert!(n > 0);
}

#[test]
fn status_record_names_direct_udp_and_the_unavailable_relay() {
	let mut f = fixture(false);
	let status = f.engine.status_json(true);
	assert!(status.contains("\"running\":true"), "{status}");
	assert!(status.contains("\"remote\":\"udp\""), "{status}");
	assert!(status.contains("\"relay\":\"unavailable\""), "{status}");
	assert!(status.contains("\"proto\":\"jvpn\""), "{status}");
	assert!(status.contains("\"crypto_alg\":1"), "{status}");
	assert!(status.contains("\"peers\":1"), "{status}");
	assert!(status.contains("\"local_addr\":\"127.0.0.1:"), "{status}");
	let packet = ipv4_packet([10, 0, 0, 1], [192, 168, 1, 9]);
	f.tun_peer.send(&packet).expect("write to tun");
	let _ = f.engine.poll_once().expect("poll");
	let after = f.engine.status_json(true);
	assert!(after.contains("\"refused\":1"), "{after}");
	assert!(after.contains("\"grant_refused\":1"), "{after}");
}

#[test]
fn client_thread_runs_polls_and_stops() {
	let f = fixture(false);
	let client = VpnClient::start(f.engine);
	let live = client.status_json();
	assert!(live.contains("\"running\":true"), "{live}");
	client.stop();
}

#[test]
fn overlapping_prefixes_route_to_the_longest_match() {
	let wide = UdpSocket::bind("127.0.0.1:0").expect("wide udp");
	wide.set_nonblocking(true).expect("wide nonblocking");
	let narrow = UdpSocket::bind("127.0.0.1:0").expect("narrow udp");
	narrow.set_nonblocking(true).expect("narrow nonblocking");
	let tun_pair = UnixDatagram::pair().expect("tun pair");
	let tun_fd = tun_pair.0.into_raw_fd();
	let local = UdpSocket::bind("127.0.0.1:0").expect("local udp");
	let mut wide_grant = PeerGrant::new();
	wide_grant
		.add_prefix(Prefix::new(u32::from_be_bytes([10, 1, 0, 0]), 16).expect("wide prefix"))
		.expect("wide grant");
	let mut narrow_grant = PeerGrant::new();
	narrow_grant
		.add_prefix(Prefix::new(u32::from_be_bytes([10, 1, 2, 0]), 24).expect("narrow prefix"))
		.expect("narrow grant");
	let peers = vec![
		(
			PeerConfig {
				peer_id: peer_id(11),
				addr: wide.local_addr().expect("wide addr"),
				epoch: 1,
				grant: wide_grant,
			},
			DynSuite(Box::new(TestSuite { key: 1 })),
		),
		(
			PeerConfig {
				peer_id: peer_id(12),
				addr: narrow.local_addr().expect("narrow addr"),
				epoch: 1,
				grant: narrow_grant,
			},
			DynSuite(Box::new(TestSuite { key: 2 })),
		),
	];
	let tun = FdTun::from_fd(tun_fd).expect("fd tun");
	let mut engine = VpnEngine::new(Box::new(tun), local, peers).expect("engine");
	tun_pair
		.1
		.send(&ipv4_packet([10, 0, 0, 1], [10, 1, 2, 5]))
		.expect("write to tun");
	let (from_tun, _) = engine.poll_once().expect("poll");
	assert_eq!(from_tun, 1);
	let mut wire = [0u8; 2048];
	assert!(wide.recv_from(&mut wire).is_err(), "the /16 peer must not win over the /24");
	let (n, _) = narrow.recv_from(&mut wire).expect("the /24 peer takes the packet");
	let (header, _) = parse_data_packet(&wire[..n]).expect("j-vpn header");
	assert_eq!(header.peer, peer_id(12));
}

unsafe extern "C" fn test_seal(
	_user: *mut c_void,
	_aad: *const u8,
	_aad_len: usize,
	plaintext: *const u8,
	plaintext_len: usize,
	out: *mut u8,
	out_cap: usize,
) -> isize {
	let need = plaintext_len + TAG_LEN;
	if out_cap < need {
		return -1;
	}
	let input = std::slice::from_raw_parts(plaintext, plaintext_len);
	let output = std::slice::from_raw_parts_mut(out, out_cap);
	for (i, byte) in input.iter().enumerate() {
		output[i] = byte ^ 0x5au8;
	}
	for i in plaintext_len..need {
		output[i] = 0x5a;
	}
	need as isize
}

unsafe extern "C" fn test_open(
	_user: *mut c_void,
	_aad: *const u8,
	_aad_len: usize,
	sealed: *const u8,
	sealed_len: usize,
	out: *mut u8,
	out_cap: usize,
) -> isize {
	if sealed_len < TAG_LEN {
		return -1;
	}
	let plain_len = sealed_len - TAG_LEN;
	if out_cap < plain_len {
		return -1;
	}
	let input = std::slice::from_raw_parts(sealed, sealed_len);
	if input[plain_len..].iter().any(|byte| *byte != 0x5a) {
		return -1;
	}
	let output = std::slice::from_raw_parts_mut(out, out_cap);
	for (i, byte) in input[..plain_len].iter().enumerate() {
		output[i] = byte ^ 0x5au8;
	}
	plain_len as isize
}

#[test]
fn abi_starts_the_client_with_an_injected_crypto_vtable_and_reports_status() {
	let id = peer_id(3);
	let hex: String = id.iter().map(|byte| format!("{byte:02x}")).collect();
	let c_hex = CString::new(hex).unwrap();
	let listen = CString::new("127.0.0.1:0").unwrap();
	let peer_addr = CString::new("127.0.0.1:9").unwrap();
	let prefix = CString::new("10.0.0.0/24").unwrap();
	assert_eq!(jawn_vpn_android_config_reset(), 1);
	assert_eq!(jawn_vpn_android_config_listen(listen.as_ptr()), 1);
	let index = jawn_vpn_android_config_peer(c_hex.as_ptr(), peer_addr.as_ptr(), 1, 0);
	assert_eq!(index, 0);
	assert_eq!(jawn_vpn_android_config_prefix(index, prefix.as_ptr()), 1);

	// Without a crypto suite the client refuses to start rather than pretend.
	let pair = UnixDatagram::pair().expect("tun pair");
	let fd = pair.0.into_raw_fd();
	assert_eq!(jawn_vpn_android_start(fd), 0);
	let refused = unsafe { CStr::from_ptr(jawn_vpn_android_status()) }.to_string_lossy().to_string();
	assert!(refused.contains("\"running\":false"), "{refused}");
	assert!(refused.contains("no crypto suite injected"), "{refused}");

	let vtable = VpnCryptoVtable {
		alg_id: ALG_AES256_GCM,
		user: std::ptr::null_mut(),
		seal: Some(test_seal),
		open: Some(test_open),
	};
	assert_eq!(jawn_vpn_android_set_crypto(&vtable), 1);
	assert_eq!(jawn_vpn_android_start(fd), 1);
	let live = unsafe { CStr::from_ptr(jawn_vpn_android_status()) }.to_string_lossy().to_string();
	assert!(live.contains("\"running\":true"), "{live}");
	assert!(live.contains("\"crypto_alg\":1"), "{live}");
	assert!(live.contains("\"peers\":1"), "{live}");
	assert!(live.contains("\"relay\":\"unavailable\""), "{live}");
	assert_eq!(jawn_vpn_android_stop(), 1);
	let stopped = unsafe { CStr::from_ptr(jawn_vpn_android_status()) }.to_string_lossy().to_string();
	assert!(stopped.contains("\"running\":false"), "{stopped}");
}
