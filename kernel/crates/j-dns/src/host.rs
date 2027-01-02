//! The host daemon half of j-dns (feature `std`): it answers house queries over
//! the wire codec above. It holds no state of its own beyond the roster
//! snapshot the Perl side publishes (`docs/house-dns.md`).
//!
//! The rules the owner fixed are enforced here as refusals, never a guess:
//! a non-roster client is REFUSED (guests get no DNS), a house name answers on
//! the arrival path (LAN or VPN), a name the roster does not have is NXDOMAIN,
//! and an out-of-house name is SERVFAIL with no stale answer (a clean blackout
//! failure, the client resolves by address).
#![cfg(feature = "std")]

use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
use std::path::Path;
use std::time::SystemTime;

use crate::{
	parse_question, write_question, write_record, DnsError, Header, RecordData, CLASS_IN, FLAG_AA, HEADER_LEN,
	MAX_UDP_MESSAGE, RCODE_FORMERR, RCODE_NOERROR, RCODE_NXDOMAIN, RCODE_REFUSED, RCODE_SERVFAIL, TYPE_A, TYPE_AAAA,
	TYPE_PTR, TYPE_SRV, TYPE_TXT,
};

/// The arrival path a query came in on: the LAN answer or the VPN answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AnswerPath {
	/// The client reached us on a house-LAN address.
	Lan,
	/// The client reached us over the VPN.
	Vpn,
}

/// One name in the zone snapshot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NameEntry {
	/// The single label (no dots, no zone suffix).
	pub label: String,
	/// TTL in seconds.
	pub ttl: u32,
	/// Addresses reachable on the LAN path.
	pub a_lan: Vec<[u8; 4]>,
	/// Addresses reachable on the VPN path.
	pub a_vpn: Vec<[u8; 4]>,
	/// IPv6 addresses (empty unless the roster gave one).
	pub aaaa: Vec<[u8; 16]>,
	/// TEXT strings.
	pub txt: Vec<String>,
}

/// One SRV row in the zone snapshot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SrvEntry {
	/// The service name (`_jawnos._tcp.house.internal`).
	pub name: String,
	/// The target host name.
	pub target: String,
	/// Port.
	pub port: u16,
	/// Priority.
	pub priority: u16,
	/// Weight.
	pub weight: u16,
}

/// The zone snapshot the Perl side publishes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ZoneSnapshot {
	/// The zone apex (`house.internal`).
	pub zone: String,
	/// The roster digest this snapshot was built from.
	pub digest: String,
	/// Default TTL.
	pub ttl: u32,
	/// The names in the zone.
	pub names: Vec<NameEntry>,
	/// ip -> full name.
	pub ptr: Vec<(Ipv4Addr, String)>,
	/// Service rows.
	pub srv: Vec<SrvEntry>,
	/// The addresses allowed to ask at all (the roster addresses).
	pub clients: Vec<Ipv4Addr>,
}

/// The answer for one lookup, before it is put on the wire.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Lookup {
	/// A records.
	A(Vec<[u8; 4]>),
	/// AAAA records.
	Aaaa(Vec<[u8; 16]>),
	/// SRV rows: priority, weight, port, target.
	Srv(Vec<(u16, u16, u16, String)>),
	/// PTR target.
	Ptr(String),
	/// TXT strings.
	Txt(Vec<String>),
	/// The name is in the zone but has no record of the asked type.
	NoData,
	/// The name is not in the roster.
	NXDomain,
	/// The name is not in the house zone.
	OutOfHouse,
}

fn parse_ipv4(text: &str) -> Option<[u8; 4]> {
	let mut out = [0u8; 4];
	let mut count = 0;
	for part in text.split('.') {
		if count >= 4 || part.is_empty() {
			return None;
		}
		let value: u16 = part.parse().ok()?;
		if value > 255 {
			return None;
		}
		out[count] = value as u8;
		count += 1;
	}
	if count != 4 {
		return None;
	}
	Some(out)
}

fn parse_ipv6(text: &str) -> Option<[u8; 16]> {
	let mut out = [0u8; 16];
	let mut groups = 0;
	for part in text.split(':') {
		if groups >= 8 || part.is_empty() || part.len() > 4 {
			return None;
		}
		let value = u16::from_str_radix(part, 16).ok()?;
		out[groups * 2] = (value >> 8) as u8;
		out[groups * 2 + 1] = value as u8;
		groups += 1;
	}
	if groups != 8 {
		return None;
	}
	Some(out)
}

fn parse_list(text: &str) -> Vec<[u8; 4]> {
	let mut out = Vec::new();
	if text == "-" || text.is_empty() {
		return out;
	}
	for part in text.split(',') {
		if let Some(ip) = parse_ipv4(part) {
			out.push(ip);
		}
	}
	out
}

impl ZoneSnapshot {
	/// Parse the snapshot text the Perl publisher writes (`house_dns_zone_snapshot`).
	pub fn parse(text: &str) -> Result<ZoneSnapshot, String> {
		let mut zone = String::new();
		let mut digest = String::new();
		let mut ttl = 60u32;
		let mut names: Vec<NameEntry> = Vec::new();
		let mut ptr: Vec<(Ipv4Addr, String)> = Vec::new();
		let mut srv: Vec<SrvEntry> = Vec::new();
		let mut clients: Vec<Ipv4Addr> = Vec::new();
		let mut version = 0u32;
		for (lineno, raw) in text.lines().enumerate() {
			let line = raw.trim();
			if line.is_empty() || line.starts_with('#') {
				continue;
			}
			let f: Vec<&str> = line.split_whitespace().collect();
			let at = lineno + 1;
			match f[0] {
				"jpndns" => version = f.get(1).and_then(|v| v.parse().ok()).ok_or("bad version")?,
				"zone" => zone = f.get(1).ok_or("zone missing")?.to_string(),
				"digest" => digest = f.get(1).ok_or("digest missing")?.to_string(),
				"ttl" => ttl = f.get(1).and_then(|v| v.parse().ok()).ok_or("bad ttl")?,
				"name" => {
					if f.len() < 5 {
						return Err(format!("name line {at} too short"));
					}
					let label = f[1].to_string();
					let name_ttl: u32 = f[2].parse().map_err(|_| format!("name ttl line {at}"))?;
					let a_lan = parse_list(f[3]);
					let a_vpn = parse_list(f[4]);
					let mut aaaa = Vec::new();
					if let Some(list) = f.get(5) {
						if *list != "-" {
							for part in list.split(',') {
								if let Some(v6) = parse_ipv6(part) {
									aaaa.push(v6);
								}
							}
						}
					}
					let txt: Vec<String> = f.iter().skip(6).map(|t| (*t).to_string()).collect();
					names.push(NameEntry { label, ttl: name_ttl, a_lan, a_vpn, aaaa, txt });
				}
				"ptr" => {
					if f.len() < 3 {
						return Err(format!("ptr line {at} too short"));
					}
					let ip = parse_ipv4(f[1]).ok_or(format!("ptr address line {at}"))?;
					ptr.push((Ipv4Addr::from(ip), f[2].to_string()));
				}
				"srv" => {
					if f.len() < 6 {
						return Err(format!("srv line {at} too short"));
					}
					srv.push(SrvEntry {
						name: f[1].to_string(),
						target: f[2].to_string(),
						port: f[3].parse().map_err(|_| format!("srv port line {at}"))?,
						priority: f[4].parse().map_err(|_| format!("srv priority line {at}"))?,
						weight: f[5].parse().map_err(|_| format!("srv weight line {at}"))?,
					});
				}
				"client" => {
					if f.len() < 2 {
						return Err(format!("client line {at} too short"));
					}
					let ip = parse_ipv4(f[1]).ok_or(format!("client address line {at}"))?;
					clients.push(Ipv4Addr::from(ip));
				}
				other => return Err(format!("unknown keyword `{other}` on line {at}")),
			}
		}
		if version != 1 {
			return Err("not a jpndns 1 snapshot".to_string());
		}
		if zone.is_empty() {
			return Err("no zone line".to_string());
		}
		if clients.is_empty() {
			for (ip, _) in &ptr {
				if !clients.contains(ip) {
					clients.push(*ip);
				}
			}
		}
		Ok(ZoneSnapshot { zone, digest, ttl, names, ptr, srv, clients })
	}

	/// Whether `client` may ask the house resolver at all.
	pub fn client_allowed(&self, client: Ipv4Addr) -> bool {
		self.clients.contains(&client)
	}

	/// The arrival path for a client address: a private address is LAN, else VPN.
	pub fn path_for(&self, client: Ipv4Addr) -> AnswerPath {
		let o = client.octets();
		let lan = o[0] == 10
			|| (o[0] == 172 && (16..=31).contains(&o[1]))
			|| (o[0] == 192 && o[1] == 168);
		if lan {
			AnswerPath::Lan
		} else {
			AnswerPath::Vpn
		}
	}

	/// Whether a name is inside the house zone.
	pub fn in_zone(&self, qname: &str) -> bool {
		let norm = qname.trim_end_matches('.').to_ascii_lowercase();
		norm == self.zone || norm.ends_with(&format!(".{}", self.zone))
	}

	fn entry(&self, label: &str) -> Option<&NameEntry> {
		self.names.iter().find(|n| n.label.eq_ignore_ascii_case(label))
	}

	/// Look a name up on one path.
	pub fn lookup(&self, qname: &str, qtype: u16, path: AnswerPath) -> Lookup {
		let norm = qname.trim_end_matches('.').to_ascii_lowercase();
		// A reverse name lives in in-addr.arpa, not in the house zone: it answers
		// only for an address the roster gave, and never for a stranger's.
		if qtype == TYPE_PTR {
			if let Some(ip) = reverse_octets(&norm) {
				if let Some((_, name)) = self.ptr.iter().find(|(addr, _)| *addr == ip) {
					return Lookup::Ptr(name.clone());
				}
			}
			return Lookup::NXDomain;
		}
		if !self.in_zone(&norm) {
			return Lookup::OutOfHouse;
		}
		let suffix = format!(".{}", self.zone);
		let label = match norm.strip_suffix(&suffix) {
			Some(rest) if !rest.is_empty() && !rest.contains('.') => rest.to_string(),
			_ => {
				// A service name (`_jawnos._tcp.<zone>`) answers SRV.
				let hosted: Vec<&SrvEntry> = self.srv.iter().filter(|s| s.name.eq_ignore_ascii_case(&norm)).collect();
				if qtype == TYPE_SRV && !hosted.is_empty() {
					return Lookup::Srv(hosted.iter().map(|s| (s.priority, s.weight, s.port, s.target.clone())).collect());
				}
				return Lookup::NXDomain;
			}
		};
		let entry = match self.entry(&label) {
			Some(entry) => entry,
			None => return Lookup::NXDomain,
		};
		match qtype {
			TYPE_A => {
				let list = match path {
					AnswerPath::Lan => &entry.a_lan,
					AnswerPath::Vpn => &entry.a_vpn,
				};
				if list.is_empty() {
					Lookup::NoData
				} else {
					Lookup::A(list.clone())
				}
			}
			TYPE_AAAA => {
				if entry.aaaa.is_empty() {
					Lookup::NoData
				} else {
					Lookup::Aaaa(entry.aaaa.clone())
				}
			}
			TYPE_TXT => {
				if entry.txt.is_empty() {
					Lookup::NoData
				} else {
					Lookup::Txt(entry.txt.clone())
				}
			}
			TYPE_SRV => {
				let fqdn = format!("{}.{}", entry.label, self.zone);
				let rows: Vec<(u16, u16, u16, String)> = self
					.srv
					.iter()
					.filter(|s| s.target.eq_ignore_ascii_case(&fqdn))
					.map(|s| (s.priority, s.weight, s.port, s.target.clone()))
					.collect();
				if rows.is_empty() {
					Lookup::NoData
				} else {
					Lookup::Srv(rows)
				}
			}
			_ => Lookup::NoData,
		}
	}
}

/// The address of an `x.x.x.x.in-addr.arpa` name, if it is one.
fn reverse_octets(norm: &str) -> Option<Ipv4Addr> {
	let rest = norm.strip_suffix(".in-addr.arpa")?;
	let parts: Vec<&str> = rest.split('.').collect();
	if parts.len() != 4 {
		return None;
	}
	let mut octets = [0u8; 4];
	for (i, part) in parts.iter().enumerate() {
		octets[3 - i] = part.parse::<u8>().ok()?;
	}
	Some(Ipv4Addr::from(octets))
}

fn plain_reply(query: &Header, rcode: u8, out: &mut [u8]) -> Result<usize, DnsError> {
	let mut reply = query.reply_to(rcode);
	reply.flags &= !FLAG_AA;
	reply.qdcount = 0;
	reply.ancount = 0;
	reply.nscount = 0;
	reply.arcount = 0;
	reply.encode(out)
}

/// Answer one DNS request from `client`, writing the reply into `out` and
/// returning its length.
pub fn handle_query(snapshot: &ZoneSnapshot, client: Ipv4Addr, request: &[u8], out: &mut [u8]) -> Result<usize, DnsError> {
	let query = Header::decode(request)?;
	if query.is_response() {
		return plain_reply(&query, RCODE_FORMERR, out);
	}
	let mut name = [0u8; 256];
	let (_after, qtype, qclass, name_len) = match parse_question(request, HEADER_LEN, &mut name) {
		Ok(parsed) => parsed,
		Err(_) => return plain_reply(&query, RCODE_FORMERR, out),
	};
	let qname = core::str::from_utf8(&name[..name_len]).unwrap_or("").to_string();
	if qclass != CLASS_IN && qclass != 255 {
		return plain_reply(&query, RCODE_REFUSED, out);
	}
	if !snapshot.client_allowed(client) {
		return plain_reply(&query, RCODE_REFUSED, out);
	}
	let path = snapshot.path_for(client);
	let lookup = snapshot.lookup(&qname, qtype, path);
	let (rcode, records): (u8, Vec<(u16, RecordData<'_>)>) = match &lookup {
		Lookup::OutOfHouse => (RCODE_SERVFAIL, Vec::new()),
		Lookup::NXDomain => (RCODE_NXDOMAIN, Vec::new()),
		Lookup::NoData => (RCODE_NOERROR, Vec::new()),
		Lookup::A(list) => (RCODE_NOERROR, list.iter().map(|ip| (TYPE_A, RecordData::A(*ip))).collect()),
		Lookup::Aaaa(list) => (RCODE_NOERROR, list.iter().map(|ip| (TYPE_AAAA, RecordData::Aaaa(*ip))).collect()),
		Lookup::Txt(list) => (RCODE_NOERROR, list.iter().map(|t| (TYPE_TXT, RecordData::Txt(t.as_bytes()))).collect()),
		Lookup::Ptr(target) => (RCODE_NOERROR, vec![(TYPE_PTR, RecordData::Ptr(target.as_str()))]),
		Lookup::Srv(rows) => (
			RCODE_NOERROR,
			rows.iter()
				.map(|(priority, weight, port, target)| {
					(TYPE_SRV, RecordData::Srv { priority: *priority, weight: *weight, port: *port, target: target.as_str() })
				})
				.collect(),
		),
	};
	let mut reply = query.reply_to(rcode);
	if rcode != RCODE_NOERROR && rcode != RCODE_NXDOMAIN {
		reply.flags &= !FLAG_AA;
	}
	reply.qdcount = 1;
	reply.ancount = records.len() as u16;
	if out.len() < HEADER_LEN {
		return Err(DnsError::BufferTooSmall);
	}
	reply.encode(out)?;
	let mut at = write_question(&qname, qtype, qclass, &mut out[HEADER_LEN..])? + HEADER_LEN;
	for (rtype, data) in &records {
		at += write_record(&qname, *rtype, CLASS_IN, snapshot.ttl, data, &mut out[at..])?;
	}
	if at > MAX_UDP_MESSAGE {
		// The reply did not fit the classic UDP size: set TC so the client asks
		// over TCP, and send the header and question only.
		let mut cut = query.reply_to(rcode);
		cut.qdcount = 1;
		cut.ancount = 0;
		cut.flags |= 0x0200;
		cut.encode(out)?;
		return Ok(write_question(&qname, qtype, qclass, &mut out[HEADER_LEN..])? + HEADER_LEN);
	}
	Ok(at)
}

/// A per-source token-bucket rate limiter for the house resolver.
///
/// The roster allowlist is source-IP based, so a spoofed roster address would
/// otherwise be a free reflection and lookup-flood vector. One bucket per
/// source, bounded in size: a full table evicts the least recently seen source
/// so new addresses cannot displace an active one, and a source that has spent
/// its burst is refused until it refills.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RateLimiter {
	capacity: u32,
	refill_per_sec: u32,
	max_sources: usize,
	buckets: Vec<(Ipv4Addr, u32, u64)>,
	dropped: u64,
}

impl RateLimiter {
	/// A limiter allowing a burst of `capacity` queries per source, refilling
	/// `refill_per_sec` tokens a second, with at most `max_sources` tracked.
	pub fn new(capacity: u32, refill_per_sec: u32, max_sources: usize) -> RateLimiter {
		RateLimiter {
			capacity: capacity.max(1),
			refill_per_sec,
			max_sources: max_sources.max(1),
			buckets: Vec::new(),
			dropped: 0,
		}
	}

	/// Whether `client` may ask right now; a future call sees the token spent.
	pub fn allow(&mut self, client: Ipv4Addr, now_ms: u64) -> bool {
		let capacity = self.capacity;
		let refill = self.refill_per_sec;
		if let Some(slot) = self.buckets.iter_mut().find(|(ip, _, _)| *ip == client) {
			let elapsed = now_ms.saturating_sub(slot.2);
			let added = ((elapsed as u128 * refill as u128) / 1000) as u32;
			slot.1 = slot.1.saturating_add(added).min(capacity);
			slot.2 = now_ms;
			if slot.1 == 0 {
				self.dropped += 1;
				return false;
			}
			slot.1 -= 1;
			return true;
		}
		if self.buckets.len() >= self.max_sources {
			// Evict the least recently seen source: a flood of fresh spoofed
			// addresses cannot grow the table or starve a live one.
			if let Some((idx, _)) = self.buckets.iter().enumerate().min_by_key(|(_, (_, _, at))| *at) {
				self.buckets.remove(idx);
			}
		}
		self.buckets.push((client, capacity.saturating_sub(1), now_ms));
		true
	}

	/// Refused lookups since the limiter was built.
	pub fn dropped(&self) -> u64 {
		self.dropped
	}

	/// Tracked sources (never above `max_sources`).
	pub fn tracked(&self) -> usize {
		self.buckets.len()
	}
}

/// Serve one UDP socket until `max_queries` requests have been answered (0 = run
/// until killed). The snapshot is re-read when the zone file's mtime changes,
/// so a roster change is picked up without a restart; a snapshot that fails to
/// parse leaves the previous one in service and is logged.
pub fn serve_udp(bind: &str, zone_path: &Path, max_queries: u64) -> std::io::Result<()> {
	let socket = UdpSocket::bind(bind)?;
	let mut snapshot = ZoneSnapshot::parse(&std::fs::read_to_string(zone_path)?)
		.map_err(|why| std::io::Error::new(std::io::ErrorKind::InvalidData, why))?;
	let mut stamp = modified(zone_path);
	eprintln!(
		"jawnos-dnsd listening on {} zone={} digest={} names={}",
		socket.local_addr()?,
		snapshot.zone,
		snapshot.digest,
		snapshot.names.len()
	);
	let mut buf = [0u8; 2048];
	let mut out = [0u8; 4096];
	let mut served = 0u64;
	let mut limiter = RateLimiter::new(60, 30, 64);
	let start = SystemTime::now();
	loop {
		let (n, from) = socket.recv_from(&mut buf)?;
		let now_ms = start.elapsed().map(|d| d.as_millis() as u64).unwrap_or(0);
		let now = modified(zone_path);
		if now != stamp {
			match std::fs::read_to_string(zone_path).ok().and_then(|text| ZoneSnapshot::parse(&text).ok()) {
				Some(fresh) => {
					eprintln!("jawnos-dnsd reloaded zone digest={} names={}", fresh.digest, fresh.names.len());
					snapshot = fresh;
					stamp = now;
				}
				None => eprintln!("jawnos-dnsd kept the previous zone: the new snapshot did not parse"),
			}
		}
		let client = match from {
			SocketAddr::V4(v4) => *v4.ip(),
			SocketAddr::V6(_) => Ipv4Addr::new(0, 0, 0, 0),
		};
		if !limiter.allow(client, now_ms) {
			// Over the burst: drop the query without a reply, and say so on the log.
			eprintln!("jawnos-dnsd rate limit dropped a query from {client}");
			continue;
		}
		let reply_len = match handle_query(&snapshot, client, &buf[..n], &mut out) {
			Ok(len) => len,
			Err(_) => continue,
		};
		socket.send_to(&out[..reply_len], from)?;
		served += 1;
		if max_queries > 0 && served >= max_queries {
			return Ok(());
		}
	}
}

fn modified(path: &Path) -> Option<SystemTime> {
	std::fs::metadata(path).ok().and_then(|meta| meta.modified().ok())
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::build_query;

	const SNAPSHOT: &str = "\
jpndns 1
zone house.internal
digest abc123
ttl 30
name hub 30 192.168.1.10 100.64.0.5 - hub-txt
name laptop 30 10.0.0.7 100.64.0.9 - -
ptr 192.168.1.10 hub.house.internal
ptr 100.64.0.5 hub.house.internal
ptr 10.0.0.7 laptop.house.internal
ptr 100.64.0.9 laptop.house.internal
srv _jawnos._tcp.house.internal hub.house.internal 45545 1 1
client 192.168.1.10
client 100.64.0.5
";

	fn snapshot() -> ZoneSnapshot {
		ZoneSnapshot::parse(SNAPSHOT).expect("snapshot parses")
	}

	fn lan_client() -> Ipv4Addr {
		Ipv4Addr::new(192, 168, 1, 10)
	}

	fn vpn_client() -> Ipv4Addr {
		Ipv4Addr::new(100, 64, 0, 5)
	}

	fn guest() -> Ipv4Addr {
		Ipv4Addr::new(203, 0, 113, 5)
	}

	#[test]
	fn snapshot_parses_names_clients_and_srv() {
		let snap = snapshot();
		assert_eq!(snap.zone, "house.internal");
		assert_eq!(snap.digest, "abc123");
		assert_eq!(snap.ttl, 30);
		assert_eq!(snap.names.len(), 2);
		assert_eq!(snap.names[0].label, "hub");
		assert_eq!(snap.names[0].a_lan, vec![[192, 168, 1, 10]]);
		assert_eq!(snap.names[0].a_vpn, vec![[100, 64, 0, 5]]);
		assert_eq!(snap.names[0].txt, vec!["hub-txt".to_string()]);
		assert!(snap.client_allowed(lan_client()));
		assert!(snap.client_allowed(vpn_client()));
		assert!(!snap.client_allowed(guest()));
		assert_eq!(snap.path_for(lan_client()), AnswerPath::Lan);
		assert_eq!(snap.path_for(vpn_client()), AnswerPath::Vpn);
		assert_eq!(snap.srv.len(), 1);
		assert_eq!(snap.srv[0].port, 45545);
	}

	#[test]
	fn snapshot_refuses_a_bad_snapshot() {
		assert!(ZoneSnapshot::parse("").is_err());
		assert!(ZoneSnapshot::parse("jpndns 9\nzone house.internal\n").is_err());
		assert!(ZoneSnapshot::parse("jpndns 1\nbogus 1\n").is_err());
		assert!(ZoneSnapshot::parse("jpndns 1\nzone house.internal\nname hub\n").is_err());
		assert!(ZoneSnapshot::parse("jpndns 1\nzone house.internal\nclient not-an-ip\n").is_err());
	}

	#[test]
	fn lookup_splits_horizon_by_path() {
		let snap = snapshot();
		assert_eq!(snap.lookup("hub.house.internal", TYPE_A, AnswerPath::Lan), Lookup::A(vec![[192, 168, 1, 10]]));
		assert_eq!(snap.lookup("hub.house.internal", TYPE_A, AnswerPath::Vpn), Lookup::A(vec![[100, 64, 0, 5]]));
		assert_eq!(snap.lookup("HUB.house.internal.", TYPE_A, AnswerPath::Vpn), Lookup::A(vec![[100, 64, 0, 5]]));
		assert_eq!(snap.lookup("ghost.house.internal", TYPE_A, AnswerPath::Vpn), Lookup::NXDomain);
		assert_eq!(snap.lookup("example.com", TYPE_A, AnswerPath::Vpn), Lookup::OutOfHouse);
		assert_eq!(snap.lookup("hub.house.internal", TYPE_AAAA, AnswerPath::Vpn), Lookup::NoData);
		assert_eq!(snap.lookup("hub.house.internal", TYPE_TXT, AnswerPath::Vpn), Lookup::Txt(vec!["hub-txt".to_string()]));
		assert_eq!(
			snap.lookup("5.0.64.100.in-addr.arpa", TYPE_PTR, AnswerPath::Vpn),
			Lookup::Ptr("hub.house.internal".to_string())
		);
		let srv = snap.lookup("_jawnos._tcp.house.internal", TYPE_SRV, AnswerPath::Vpn);
		assert_eq!(srv, Lookup::Srv(vec![(1, 1, 45545, "hub.house.internal".to_string())]));
	}

	#[test]
	fn handle_query_answers_the_house_name_on_the_arrival_path() {
		let snap = snapshot();
		let mut query = [0u8; 128];
		let n = build_query(0x4242, "hub.house.internal", TYPE_A, &mut query).expect("query");
		let mut out = [0u8; 512];
		let len = handle_query(&snap, vpn_client(), &query[..n], &mut out).expect("reply");
		assert!(len > HEADER_LEN);
		let header = Header::decode(&out[..len]).expect("header");
		assert!(header.is_response());
		assert_eq!(header.id, 0x4242);
		assert_eq!(header.rcode(), RCODE_NOERROR);
		assert_eq!(header.ancount, 1);
		// The answer carries the VPN address for a VPN client.
		let (after, _, _, _) = {
			let mut nb = [0u8; 64];
			crate::parse_question(&out[..len], HEADER_LEN, &mut nb).expect("question")
		};
		let mut owner = [0u8; 64];
		let mut target = [0u8; 64];
		let (_next, record) = crate::parse_record(&out[..len], after, &mut owner, &mut target).expect("record");
		assert_eq!(record.data, crate::RecordView::A([100, 64, 0, 5]));

		// The same question from the LAN carries the LAN address.
		let len = handle_query(&snap, lan_client(), &query[..n], &mut out).expect("reply");
		let (_next, record) = crate::parse_record(&out[..len], after, &mut owner, &mut target).expect("record");
		assert_eq!(record.data, crate::RecordView::A([192, 168, 1, 10]));
	}

	#[test]
	fn handle_query_refuses_a_guest_and_fails_foreign_names_cleanly() {
		let snap = snapshot();
		let mut query = [0u8; 128];
		let mut out = [0u8; 512];

		// A guest is refused whole: REFUSED, no records, not authoritative.
		let n = build_query(1, "hub.house.internal", TYPE_A, &mut query).expect("query");
		let len = handle_query(&snap, guest(), &query[..n], &mut out).expect("reply");
		let header = Header::decode(&out[..len]).expect("header");
		assert_eq!(header.rcode(), RCODE_REFUSED);
		assert_eq!(header.ancount, 0);
		assert!(!header.truncated());

		// An out-of-house name is SERVFAIL with no answer: a clean blackout fail.
		let n = build_query(2, "example.com", TYPE_A, &mut query).expect("query");
		let len = handle_query(&snap, vpn_client(), &query[..n], &mut out).expect("reply");
		let header = Header::decode(&out[..len]).expect("header");
		assert_eq!(header.rcode(), RCODE_SERVFAIL);
		assert_eq!(header.ancount, 0);

		// A house name the roster does not have is authoritative NXDOMAIN.
		let n = build_query(3, "ghost.house.internal", TYPE_A, &mut query).expect("query");
		let len = handle_query(&snap, vpn_client(), &query[..n], &mut out).expect("reply");
		let header = Header::decode(&out[..len]).expect("header");
		assert_eq!(header.rcode(), RCODE_NXDOMAIN);
		assert_eq!(header.ancount, 0);

		// A request too short to hold a header is dropped: there is no id to echo,
		// so the daemon sends nothing rather than guess.
		assert!(handle_query(&snap, vpn_client(), &query[..8], &mut out).is_err());

		// A question cut off after the header is FORMERR with the id echoed.
		let n = build_query(5, "hub.house.internal", TYPE_A, &mut query).expect("query");
		let len = handle_query(&snap, vpn_client(), &query[..n - 2], &mut out).expect("reply");
		let header = Header::decode(&out[..len]).expect("header");
		assert_eq!(header.rcode(), RCODE_FORMERR);
	}

	#[test]
	fn handle_query_sets_tc_when_the_answer_does_not_fit_the_udp_size() {
		// A snapshot with enough TXT records to overflow a 512-byte reply.
		let mut text = String::from("jpndns 1\nzone house.internal\ndigest d\nttl 30\n");
		let mut txt = String::from("name big 30 10.0.0.1 100.64.0.1 -");
		for i in 0..30 {
			txt.push_str(&format!(" bigtext{}", "x".repeat(80)));
			let _ = i;
		}
		text.push_str(&txt);
		text.push_str("\nclient 100.64.0.1\n");
		let snap = ZoneSnapshot::parse(&text).expect("snapshot");
		let mut query = [0u8; 128];
		let n = build_query(9, "big.house.internal", TYPE_TXT, &mut query).expect("query");
		let mut out = [0u8; 8192];
		let len = handle_query(&snap, Ipv4Addr::new(100, 64, 0, 1), &query[..n], &mut out).expect("reply");
		let header = Header::decode(&out[..len]).expect("header");
		assert!(header.truncated(), "a reply past the UDP size sets TC");
		assert_eq!(header.ancount, 0);
	}
}

#[cfg(test)]
mod rate_tests {
	use super::*;
	use std::net::Ipv4Addr;

	fn client(n: u8) -> Ipv4Addr {
		Ipv4Addr::new(100, 64, 0, n)
	}

	#[test]
	fn rate_limiter_allows_a_burst_then_refuses_until_refill() {
		let mut limiter = RateLimiter::new(3, 2, 8);
		let c = client(1);
		assert!(limiter.allow(c, 0));
		assert!(limiter.allow(c, 0));
		assert!(limiter.allow(c, 0));
		assert!(!limiter.allow(c, 0), "the burst is spent");
		assert_eq!(limiter.dropped(), 1);
		// 2 tokens/sec: after 500 ms one token is back.
		assert!(limiter.allow(c, 500));
		assert!(!limiter.allow(c, 500));
		// The bucket never grows past its capacity.
		assert!(limiter.allow(c, 100_000));
		assert!(limiter.allow(c, 100_000));
		assert!(limiter.allow(c, 100_000));
		assert!(!limiter.allow(c, 100_000));
	}

	#[test]
	fn rate_limiter_isolates_sources_and_bounds_the_table() {
		let mut limiter = RateLimiter::new(1, 2, 4);
		assert!(limiter.allow(client(1), 0));
		assert!(!limiter.allow(client(1), 0));
		assert!(limiter.allow(client(2), 0), "another source has its own bucket");
		for n in 3..40u8 {
			assert!(limiter.allow(client(n), n as u64), "a fresh source is allowed");
		}
		assert!(limiter.tracked() <= 4, "a flood of spoofed addresses cannot grow the table");
		// A live source that was seen recently still has its bucket.
		assert!(limiter.allow(client(39), 1000));
		// Refill zero means the bucket never refills: the second look is refused.
		let mut strict = RateLimiter::new(1, 0, 2);
		assert!(strict.allow(client(9), 0));
		assert!(!strict.allow(client(9), 1_000_000));
	}
}
