//! Daemon configuration, the roster-derived peer table and the route plan.
//!
//! The pure pieces live here so a test can pin the peer grants, prefixes and
//! route commands without a TUN device. A peer row names its j-vpn identity
//! (the roster's peer key id), its house VPN address and the prefixes it may
//! route; an exit peer carries the default-route grant.

use std::fmt;
use std::net::{Ipv4Addr, SocketAddr};
use std::path::PathBuf;

use j_vpn::{
	PeerGrant, PeerId, PeerTable, Prefix, VpnError, MAX_PEERS, MAX_PREFIXES, PEER_ID_LEN,
};

use crate::DEFAULT_CIPHER_ALG;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ConfigError {
	BadPeerId,
	BadAddress(&'static str),
	TooManyPeers,
	TooManyPrefixes,
}

impl fmt::Display for ConfigError {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		match self {
			ConfigError::BadPeerId => write!(f, "a peer id must be 64 hex characters"),
			ConfigError::BadAddress(what) => write!(f, "the address is not valid: {what}"),
			ConfigError::TooManyPeers => write!(f, "at most {MAX_PEERS} peers fit the j-vpn table"),
			ConfigError::TooManyPrefixes => write!(f, "a peer grant allows at most {MAX_PREFIXES} prefixes"),
		}
	}
}

impl std::error::Error for ConfigError {}

impl From<VpnError> for ConfigError {
	fn from(err: VpnError) -> Self {
		match err {
			VpnError::Full => ConfigError::TooManyPeers,
			VpnError::BadPeer => ConfigError::BadPeerId,
			VpnError::BadPrefix => ConfigError::BadAddress("prefix"),
			_ => ConfigError::BadAddress("peer"),
		}
	}
}

/// One peer row derived from the house roster and its capability grant.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PeerConfig {
	pub peer_id: PeerId,
	pub name: String,
	pub vpn_ip: Option<Ipv4Addr>,
	pub prefixes: Vec<(Ipv4Addr, u8)>,
	pub exit: bool,
	pub endpoint: Option<SocketAddr>,
}

impl PeerConfig {
	pub fn new(peer_id: PeerId, name: impl Into<String>) -> Self {
		PeerConfig {
			peer_id,
			name: name.into(),
			vpn_ip: None,
			prefixes: Vec::new(),
			exit: false,
			endpoint: None,
		}
	}
}

/// The daemon's configuration for one run.
#[derive(Clone, Debug)]
pub struct DaemonConfig {
	pub tun_name: String,
	pub mtu: u16,
	pub local_address: Option<(Ipv4Addr, u8)>,
	pub listen: Option<SocketAddr>,
	pub status_file: PathBuf,
	pub peers: Vec<PeerConfig>,
	pub exit_peer: Option<PeerId>,
	pub relay: Option<String>,
	pub dry_run: bool,
}

impl Default for DaemonConfig {
	fn default() -> Self {
		DaemonConfig {
			tun_name: "jawnos0".into(),
			mtu: 1420,
			local_address: None,
			listen: None,
			status_file: default_status_file(),
			peers: Vec::new(),
			exit_peer: None,
			relay: None,
			dry_run: false,
		}
	}
}

/// The status file the daemon writes and `scripts/jawnos_network.pl` reads.
pub fn default_status_file() -> PathBuf {
	if let Ok(path) = std::env::var("JAWNOS_VPND_STATUS") {
		if !path.is_empty() {
			return PathBuf::from(path);
		}
	}
	let state = std::env::var("XDG_STATE_HOME").unwrap_or_else(|_| {
		let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
		format!("{home}/.local/state")
	});
	PathBuf::from(state).join("jawnos").join("vpnd.json")
}

/// Parse a 64-character hex peer id into the 32-byte j-vpn identity.
pub fn parse_peer_id(text: &str) -> Result<PeerId, ConfigError> {
	let text = text.trim();
	if text.len() != PEER_ID_LEN * 2 {
		return Err(ConfigError::BadPeerId);
	}
	let mut out = [0u8; PEER_ID_LEN];
	for (i, byte) in out.iter_mut().enumerate() {
		*byte = u8::from_str_radix(&text[i * 2..i * 2 + 2], 16).map_err(|_| ConfigError::BadPeerId)?;
	}
	if out.iter().all(|b| *b == 0) {
		return Err(ConfigError::BadPeerId);
	}
	Ok(out)
}

pub fn peer_id_hex(peer: &PeerId) -> String {
	let mut out = String::with_capacity(PEER_ID_LEN * 2);
	for byte in peer {
		out.push_str(&format!("{byte:02x}"));
	}
	out
}

/// Parse `<ipv4>/<prefix>` (for example `10.77.0.2/32` or `10.77.1.0/24`).
pub fn parse_cidr(text: &str) -> Result<(Ipv4Addr, u8), ConfigError> {
	let (ip, len) = text.split_once('/').ok_or(ConfigError::BadAddress("cidr"))?;
	let ip: Ipv4Addr = ip.trim().parse().map_err(|_| ConfigError::BadAddress("cidr"))?;
	let len: u8 = len.trim().parse().map_err(|_| ConfigError::BadAddress("cidr"))?;
	if len > 32 {
		return Err(ConfigError::BadAddress("prefix length"));
	}
	Ok((ip, len))
}

/// A peer argument is `id=name=ip/prefix[,ip/prefix...][@host:port][!exit]`.
/// It is deliberately small so the Perl wiring can build it without a JSON
/// parser in the daemon; the roster still owns the identity and grants.
pub fn parse_peer_arg(text: &str) -> Result<PeerConfig, ConfigError> {
	let mut rest = text.trim();
	let mut exit = false;
	if let Some(stripped) = rest.strip_suffix("!exit") {
		exit = true;
		rest = stripped;
	}
	let (rest, endpoint) = match rest.rsplit_once('@') {
		Some((head, tail)) => {
			let addr: SocketAddr = tail.parse().map_err(|_| ConfigError::BadAddress("endpoint"))?;
			(head, Some(addr))
		}
		None => (rest, None),
	};
	let mut parts = rest.splitn(3, '=');
	let id_text = parts.next().unwrap_or("");
	let name = parts.next().filter(|n| !n.is_empty()).unwrap_or("peer");
	let routes = parts.next().unwrap_or("");
	let peer_id = parse_peer_id(id_text)?;
	let mut peer = PeerConfig::new(peer_id, name);
	for item in routes.split(',').filter(|r| !r.trim().is_empty()) {
		let (ip, len) = parse_cidr(item)?;
		if peer.vpn_ip.is_none() && len == 32 {
			peer.vpn_ip = Some(ip);
		}
		peer.prefixes.push((ip, len));
	}
	peer.exit = exit;
	peer.endpoint = endpoint;
	if peer.prefixes.is_empty() {
		return Err(ConfigError::BadAddress("prefix"));
	}
	if peer.prefixes.len() > MAX_PREFIXES {
		return Err(ConfigError::TooManyPrefixes);
	}
	Ok(peer)
}

/// Build the bounded j-vpn peer table from the configured rows: every peer's
/// prefixes become a capability grant and an exit peer carries the exit flag.
/// The epoch starts at 1 and is replaced on a handshake rekey.
pub fn build_peer_table(peers: &[PeerConfig]) -> Result<PeerTable, ConfigError> {
	if peers.len() > MAX_PEERS {
		return Err(ConfigError::TooManyPeers);
	}
	let mut table = PeerTable::new();
	for peer in peers {
		let mut grant = PeerGrant::new();
		for (ip, len) in &peer.prefixes {
			let prefix = Prefix::new(u32::from(*ip), *len)?;
			grant.add_prefix(prefix).map_err(|_| ConfigError::TooManyPrefixes)?;
		}
		if peer.exit {
			grant.set_exit(true);
		}
		table.insert(peer.peer_id, grant, 1)?;
	}
	Ok(table)
}

/// One route the daemon installs for a house peer prefix or the exit peer.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RouteEntry {
	pub destination: String,
	pub via_interface: String,
	pub peer: String,
	pub exit: bool,
}

/// The route plan: every peer prefix (longest first), then the default route
/// through the exit peer when one is configured or granted.
pub fn route_plan(cfg: &DaemonConfig) -> Vec<RouteEntry> {
	let mut entries = Vec::new();
	for peer in &cfg.peers {
		for (ip, len) in &peer.prefixes {
			let network = u32::from(*ip) & prefix_mask(*len);
			entries.push(RouteEntry {
				destination: format!("{}/{}", Ipv4Addr::from(network), len),
				via_interface: cfg.tun_name.clone(),
				peer: if peer.name.is_empty() { peer_id_hex(&peer.peer_id) } else { peer.name.clone() },
				exit: false,
			});
		}
	}
	let exit_peer = cfg
		.peers
		.iter()
		.find(|p| p.exit || cfg.exit_peer == Some(p.peer_id));
	if let Some(peer) = exit_peer {
		entries.push(RouteEntry {
			destination: "0.0.0.0/0".into(),
			via_interface: cfg.tun_name.clone(),
			peer: if peer.name.is_empty() { peer_id_hex(&peer.peer_id) } else { peer.name.clone() },
			exit: true,
		});
	}
	entries.sort_by(|a, b| {
		let a_len: u8 = a.destination.split('/').nth(1).and_then(|p| p.parse().ok()).unwrap_or(0);
		let b_len: u8 = b.destination.split('/').nth(1).and_then(|p| p.parse().ok()).unwrap_or(0);
		b_len.cmp(&a_len).then_with(|| a.destination.cmp(&b.destination))
	});
	entries
}

/// The exact `ip` commands the daemon runs to bring the TUN up and install
/// that plan. Kept pure: `--dry-run` prints these and the daemon executes them
/// only after the TUN is open.
pub fn route_commands(cfg: &DaemonConfig) -> Vec<Vec<String>> {
	let mut cmds = Vec::new();
	let dev = cfg.tun_name.as_str();
	cmds.push(vec![
		"ip".into(), "link".into(), "set".into(), "dev".into(), dev.into(),
		"mtu".into(), cfg.mtu.to_string(), "up".into(),
	]);
	if let Some((ip, len)) = cfg.local_address {
		cmds.push(vec![
			"ip".into(), "-4".into(), "addr".into(), "replace".into(),
			format!("{ip}/{len}"), "dev".into(), dev.into(),
		]);
	}
	for entry in route_plan(cfg) {
		cmds.push(vec![
			"ip".into(), "-4".into(), "route".into(), "replace".into(),
			entry.destination, "dev".into(), entry.via_interface,
		]);
	}
	cmds
}

fn prefix_mask(len: u8) -> u32 {
	if len == 0 {
		0
	} else if len >= 32 {
		u32::MAX
	} else {
		!(u32::MAX >> len)
	}
}

/// The cipher id this daemon puts on its data header; pinned so the shell and
/// the j-vpn framing agree with the crypto profile.
pub fn cipher_alg() -> u8 {
	DEFAULT_CIPHER_ALG
}

#[cfg(test)]
mod tests {
	use super::*;

	fn id(n: u8) -> PeerId {
		let mut id = [0u8; PEER_ID_LEN];
		for (i, b) in id.iter_mut().enumerate() {
			*b = n.wrapping_add(i as u8).max(1);
		}
		id
	}

	#[test]
	fn peer_id_round_trip() {
		let peer = id(7);
		let text = peer_id_hex(&peer);
		assert_eq!(text.len(), 64);
		assert_eq!(parse_peer_id(&text).unwrap(), peer);
		assert!(parse_peer_id("not-hex").is_err());
		assert!(parse_peer_id(&"00".repeat(32)).is_err());
	}

	#[test]
	fn cidr_and_peer_arg_parse() {
		let (ip, len) = parse_cidr("10.77.0.2/32").unwrap();
		assert_eq!(ip, Ipv4Addr::new(10, 77, 0, 2));
		assert_eq!(len, 32);
		assert!(parse_cidr("10.77.0.2/33").is_err());

		let peer = id(3);
		let arg = format!("{}=laptop=10.77.0.2/32,10.77.1.0/24@192.168.1.9:51820!exit", peer_id_hex(&peer));
		let parsed = parse_peer_arg(&arg).unwrap();
		assert_eq!(parsed.peer_id, peer);
		assert_eq!(parsed.name, "laptop");
		assert_eq!(parsed.vpn_ip, Some(Ipv4Addr::new(10, 77, 0, 2)));
		assert_eq!(parsed.prefixes.len(), 2);
		assert!(parsed.exit);
		assert_eq!(parsed.endpoint.unwrap().port(), 51820);
	}

	#[test]
	fn grants_and_route_plan() {
		let mut laptop = PeerConfig::new(id(1), "laptop");
		laptop.prefixes.push((Ipv4Addr::new(10, 77, 0, 2), 32));
		laptop.vpn_ip = Some(Ipv4Addr::new(10, 77, 0, 2));
		let mut ks5 = PeerConfig::new(id(2), "ks5");
		ks5.prefixes.push((Ipv4Addr::new(10, 77, 0, 3), 32));
		ks5.exit = true;

		let mut cfg = DaemonConfig::default();
		cfg.local_address = Some((Ipv4Addr::new(10, 77, 0, 1), 32));
		cfg.peers = vec![laptop, ks5];
		cfg.exit_peer = Some(id(2));

		let table = build_peer_table(&cfg.peers).unwrap();
		assert_eq!(table.len(), 2);
		let grant = table.get(&id(2)).unwrap().grant;
		assert!(grant.allow_exit());
		assert!(grant.can_route(0, true));
		assert!(table.get(&id(1)).unwrap().grant.can_route(u32::from(Ipv4Addr::new(10, 77, 0, 2)), false));

		let plan = route_plan(&cfg);
		assert_eq!(plan.len(), 3);
		assert_eq!(plan.last().unwrap().destination, "0.0.0.0/0");
		assert!(plan.last().unwrap().exit);

		let cmds = route_commands(&cfg);
		assert_eq!(cmds[0], vec!["ip", "link", "set", "dev", "jawnos0", "mtu", "1420", "up"]);
		assert_eq!(cmds[1], vec!["ip", "-4", "addr", "replace", "10.77.0.1/32", "dev", "jawnos0"]);
		assert!(cmds.iter().any(|c| c.contains(&"0.0.0.0/0".to_string())));
		assert_eq!(cipher_alg(), j_vpn::ALG_AES256_GCM);
	}

	#[test]
	fn too_many_peers_is_refused() {
		let mut peers = Vec::new();
		for n in 1..=(MAX_PEERS as u8 + 1) {
			let mut p = PeerConfig::new(id(n), format!("p{n}"));
			p.prefixes.push((Ipv4Addr::new(10, 77, 0, n), 32));
			peers.push(p);
		}
		assert_eq!(build_peer_table(&peers), Err(ConfigError::TooManyPeers));
	}
}
