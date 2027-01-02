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
/// source, bounded in size: a full table evicts only a bucket that is FULL
/// (it can start over) or IDLE (nobody has asked for a minute), and refuses a
/// new source while every bucket is live - so a flood of fresh spoofed
/// addresses can neither grow the table nor displace a quiet live client. A
/// source that has spent its burst is refused until it refills.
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
			let added = (((elapsed as u128 * refill as u128) / 1000).min(capacity as u128)) as u32;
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
			// A full table evicts only a bucket that is FULL (it can afford to start
			// over) or IDLE (nobody has asked for a minute). Evicting the least
			// recently seen bucket would let a spoofer cycling fresh addresses
			// displace a quiet live client and hand it a fresh burst, so when every
			// bucket is live and spent the new source is refused instead.
			let idle_ms = 60_000u64;
			if let Some((idx, _)) = self.buckets.iter().enumerate().find(|(_, (_, tokens, at))| {
				*tokens >= capacity || now_ms.saturating_sub(*at) > idle_ms
			}) {
				self.buckets.remove(idx);
			} else {
				self.dropped += 1;
				return false;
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
	serve_udp_with(bind, zone_path, max_queries, None)
}

/// The old serve_udp body was folded into serve_udp_with (upstream optional).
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
		assert!(limiter.allow(client(3), 0));
		assert!(limiter.allow(client(4), 0));
		assert_eq!(limiter.tracked(), 4);
		// The table is full of live buckets: a fresh spoofed source is refused.
		for n in 5..40u8 {
			assert!(!limiter.allow(client(n), n as u64), "a fresh source is refused while every bucket is live");
		}
		assert!(limiter.tracked() <= 4, "a flood of spoofed addresses cannot grow the table");
		// A minute idle and a bucket is reused for a new source.
		assert!(limiter.allow(client(39), 120_000), "an idle bucket is reused");
	}
}

// --- upstream forwarder (out-of-house names) --------------------------------
//
// A forwarded answer is untrusted until it proves it answers *this* question
// from *our* upstream: the source address, the transaction id and the question
// must match, every answer/authority owner must sit inside the question's
// bailiwick, and the TTL is clamped. A reply that fails any check is dropped
// and the client gets the clean SERVFAIL (resolve by address), never a
// poisoned or stale answer.

/// The longest TTL a forwarded answer may keep (seconds).
pub const FORWARD_TTL_CAP: u32 = 300;
/// How long the daemon waits for an upstream answer (milliseconds).
pub const FORWARD_TIMEOUT_MS: u64 = 400;
/// How many forwards may be in flight at once; beyond this a query falls back
/// to the clean SERVFAIL instead of queueing behind a slow upstream.
pub const MAX_IN_FLIGHT_FORWARDS: usize = 8;
/// Largest forwarded reply accepted.
pub const MAX_FORWARD_REPLY: usize = 4096;

/// Why a forwarded reply was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ForwardError {
	/// A buffer is shorter than a header.
	TooShort,
	/// The reply is not marked as a response.
	NotAReply,
	/// The transaction id does not match the query.
	TxidMismatch,
	/// The question (name, type or class) does not match the query.
	QuestionMismatch,
	/// The reply came from an address other than our upstream.
	SourceMismatch,
	/// An answer or authority owner is outside the question's bailiwick.
	Bailiwick,
	/// The reply is larger than [`MAX_FORWARD_REPLY`].
	Oversize,
	/// The reply does not parse.
	Malformed,
	/// The upstream did not answer in time.
	Timeout,
	/// The socket failed.
	Io,
}

fn name_is_within(owner: &str, qname: &str) -> bool {
	let o = owner.trim_end_matches('.').to_ascii_lowercase();
	let q = qname.trim_end_matches('.').to_ascii_lowercase();
	o == q || o.ends_with(&format!(".{q}"))
}

/// Verify a reply to `request` received from `from` against `upstream`, and
/// clamp every answer/authority TTL to [`FORWARD_TTL_CAP`]. Answers the
/// clamped reply bytes, or the named refusal.
pub fn verify_upstream_reply(
	request: &[u8],
	reply: &[u8],
	from: SocketAddr,
	upstream: SocketAddr,
) -> Result<Vec<u8>, ForwardError> {
	if reply.len() > MAX_FORWARD_REPLY {
		return Err(ForwardError::Oversize);
	}
	if reply.len() < HEADER_LEN || request.len() < HEADER_LEN {
		return Err(ForwardError::TooShort);
	}
	if from != upstream {
		return Err(ForwardError::SourceMismatch);
	}
	let rq = Header::decode(request).map_err(|_| ForwardError::Malformed)?;
	let rp = Header::decode(reply).map_err(|_| ForwardError::Malformed)?;
	if !rp.is_response() {
		return Err(ForwardError::NotAReply);
	}
	if rp.qdcount != 1 {
		return Err(ForwardError::QuestionMismatch);
	}
	if rp.id != rq.id {
		return Err(ForwardError::TxidMismatch);
	}
	let mut qbuf = [0u8; 256];
	let (_rq_next, qtype, qclass, qlen) =
		crate::parse_question(request, HEADER_LEN, &mut qbuf).map_err(|_| ForwardError::Malformed)?;
	let qname = String::from_utf8_lossy(&qbuf[..qlen]).to_string();
	let mut rbuf = [0u8; 256];
	let (mut at, rtype, rclass, rlen) =
		crate::parse_question(reply, HEADER_LEN, &mut rbuf).map_err(|_| ForwardError::Malformed)?;
	let rname = String::from_utf8_lossy(&rbuf[..rlen]).to_string();
	if rtype != qtype || rclass != qclass || !rname.eq_ignore_ascii_case(&qname) {
		return Err(ForwardError::QuestionMismatch);
	}
	let mut out = reply.to_vec();
	let rr_total = rp.ancount as usize + rp.nscount as usize;
	let mut seen = 0usize;
	while seen < rr_total {
		let mut obuf = [0u8; 256];
		let (after_owner, owner_len) =
			crate::parse_name(&out, at, &mut obuf).map_err(|_| ForwardError::Malformed)?;
		let owner = String::from_utf8_lossy(&obuf[..owner_len]).to_string();
		if !name_is_within(&owner, &qname) {
			return Err(ForwardError::Bailiwick);
		}
		if after_owner + 10 > out.len() {
			return Err(ForwardError::Malformed);
		}
		let ttl_at = after_owner + 4;
		let ttl = u32::from_be_bytes([out[ttl_at], out[ttl_at + 1], out[ttl_at + 2], out[ttl_at + 3]]);
		if ttl > FORWARD_TTL_CAP {
			out[ttl_at..ttl_at + 4].copy_from_slice(&FORWARD_TTL_CAP.to_be_bytes());
		}
		let rdlen = ((out[after_owner + 8] as usize) << 8) | out[after_owner + 9] as usize;
		let next = after_owner + 10 + rdlen;
		if next > out.len() {
			return Err(ForwardError::Malformed);
		}
		at = next;
		seen += 1;
	}
	// The ADDITIONAL section is not forwarded: a record there that we did not
	// vet (an out-of-bailiwick A/AAAA, for one) would reach the client
	// untouched. Truncate after the authority section and clear arcount so the
	// client sees a well-formed reply carrying only vetted records.
	out.truncate(at);
	out[10] = 0;
	out[11] = 0;
	Ok(out)
}

/// Send `request` to `upstream` from an ephemeral port and return the verified,
/// TTL-clamped reply. Every check lives in [`verify_upstream_reply`].
///
/// Poisoning resistance: a fresh 16-bit transaction id from the system CSPRNG
/// (`/dev/urandom`) per forward, an ephemeral source port, the source/port
/// match, the question match and the bailiwick check. When `/dev/urandom`
/// cannot be read the client's id is kept and the caller logs that it was.
pub fn forward_query(request: &[u8], upstream: SocketAddr, timeout_ms: u64) -> Result<Vec<u8>, ForwardError> {
	let txid = match random_txid() {
		Some(id) => Some(id),
		None => {
			eprintln!("jawnos-dnsd: /dev/urandom unavailable; keeping the client transaction id");
			None
		},
	};
	forward_query_with_id(request, upstream, timeout_ms, txid)
}

/// Read a fresh 16-bit transaction id from the system CSPRNG (`/dev/urandom`).
/// None when the source cannot be read: the caller then falls back to the
/// client's id.
pub fn random_txid() -> Option<u16> {
	use std::io::Read;
	let mut bytes = [0u8; 2];
	let mut file = std::fs::File::open("/dev/urandom").ok()?;
	file.read_exact(&mut bytes).ok()?;
	Some(u16::from_be_bytes(bytes))
}

/// As [`forward_query`], with the upstream transaction id supplied (`None` sends
/// the client's own id). The query goes out with `txid`, the reply is verified
/// against it, and the client's id is restored in the reply header so the
/// client sees the answer to its own question.
pub fn forward_query_with_id(
	request: &[u8],
	upstream: SocketAddr,
	timeout_ms: u64,
	txid: Option<u16>,
) -> Result<Vec<u8>, ForwardError> {
	if request.len() < HEADER_LEN {
		return Err(ForwardError::TooShort);
	}
	let client_id = [request[0], request[1]];
	let sent_id = match txid {
		Some(id) => id.to_be_bytes(),
		None => client_id,
	};
	let mut outgoing = request.to_vec();
	outgoing[0] = sent_id[0];
	outgoing[1] = sent_id[1];
	let bind: SocketAddr = if upstream.is_ipv4() {
		SocketAddr::from(([0, 0, 0, 0], 0))
	} else {
		SocketAddr::from(([0u16; 8], 0))
	};
	let socket = UdpSocket::bind(bind).map_err(|_| ForwardError::Io)?;
	socket
		.set_read_timeout(Some(std::time::Duration::from_millis(timeout_ms.max(1))))
		.map_err(|_| ForwardError::Io)?;
	socket.send_to(&outgoing, upstream).map_err(|_| ForwardError::Io)?;
	let mut buf = vec![0u8; MAX_FORWARD_REPLY];
	let (n, from) = socket.recv_from(&mut buf).map_err(|why| {
		if why.kind() == std::io::ErrorKind::WouldBlock || why.kind() == std::io::ErrorKind::TimedOut {
			ForwardError::Timeout
		} else {
			ForwardError::Io
		}
	})?;
	let mut reply = verify_upstream_reply(&outgoing, &buf[..n], from, upstream)?;
	reply[0] = client_id[0];
	reply[1] = client_id[1];
	Ok(reply)
}

/// Serve one UDP socket until `max_queries` requests have been answered (0 =
/// run until killed), forwarding out-of-house names to `upstream` when one is
/// given. The snapshot is re-read when the zone file's mtime changes, so a
/// roster change is picked up without a restart; a snapshot that fails to parse
/// leaves the previous one in service and is logged.
/// The clean SERVFAIL reply for a forwarded query whose upstream failed or was
/// over the in-flight cap: header, the client's question, no records. It never
/// carries a stale or unvetted answer — the client resolves by address.
pub fn servfail_reply(request: &[u8]) -> Option<Vec<u8>> {
	let query = Header::decode(request).ok()?;
	let mut name = [0u8; 256];
	let (_after, qtype, qclass, name_len) = crate::parse_question(request, HEADER_LEN, &mut name).ok()?;
	let qname = core::str::from_utf8(&name[..name_len]).ok()?.to_string();
	let mut reply = query.reply_to(RCODE_SERVFAIL);
	reply.flags &= !FLAG_AA;
	reply.qdcount = 1;
	reply.ancount = 0;
	reply.nscount = 0;
	reply.arcount = 0;
	let mut out = [0u8; 512];
	reply.encode(&mut out).ok()?;
	let n = write_question(&qname, qtype, qclass, &mut out[HEADER_LEN..]).ok()? + HEADER_LEN;
	Some(out[..n].to_vec())
}

/// Serve one UDP socket until `max_queries` requests have been answered (0 =
/// run until killed), forwarding out-of-house names to `upstream` when one is
/// given. The snapshot is re-read when the zone file's mtime changes, so a
/// roster change is picked up without a restart; a snapshot that fails to parse
/// leaves the previous one in service and is logged.
///
/// A forward runs on its own worker thread, capped at
/// [`MAX_IN_FLIGHT_FORWARDS`]: a slow or silent upstream can never stall the
/// house zone for every other client. Over the cap, or when the upstream
/// refuses the reply, the query falls through to the clean SERVFAIL.
pub fn serve_udp_with(
	bind: &str,
	zone_path: &Path,
	max_queries: u64,
	upstream: Option<SocketAddr>,
) -> std::io::Result<()> {
	let socket = UdpSocket::bind(bind)?;
	socket.set_read_timeout(Some(std::time::Duration::from_millis(50)))?;
	let mut snapshot = ZoneSnapshot::parse(&std::fs::read_to_string(zone_path)?)
		.map_err(|why| std::io::Error::new(std::io::ErrorKind::InvalidData, why))?;
	let mut stamp = modified(zone_path);
	eprintln!(
		"jawnos-dnsd listening on {} zone={} digest={} names={} upstream={}",
		socket.local_addr()?,
		snapshot.zone,
		snapshot.digest,
		snapshot.names.len(),
		upstream.map(|u| u.to_string()).unwrap_or_else(|| "none".to_string())
	);
	let (tx_done, rx_done) = std::sync::mpsc::channel::<(SocketAddr, Vec<u8>)>();
	let in_flight = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
	let mut buf = [0u8; 2048];
	let mut out = [0u8; 4096];
	let mut served = 0u64;
	let mut limiter = RateLimiter::new(60, 30, 64);
	let start = SystemTime::now();
	let mut last_drop_log_ms = 0u64;
	let mut last_v6_log_ms = 0u64;
	loop {
		// Send any forward that finished while we waited for the next query.
		while let Ok((to, reply)) = rx_done.try_recv() {
			let len = reply.len().min(out.len());
			out[..len].copy_from_slice(&reply[..len]);
			socket.send_to(&out[..len], to)?;
			served += 1;
			if max_queries > 0 && served >= max_queries {
				return Ok(());
			}
		}
		let (n, from) = match socket.recv_from(&mut buf) {
			Ok(pair) => pair,
			Err(why) => {
				if why.kind() == std::io::ErrorKind::WouldBlock || why.kind() == std::io::ErrorKind::TimedOut {
					continue;
				}
				return Err(why);
			}
		};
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
		// The roster is IPv4: a v4-mapped v6 source is its v4 address, and any other
		// v6 source is refused (one shared bucket across every v6 peer would let a
		// single v6 source drain all of their allowance).
		let client = match from {
			SocketAddr::V4(v4) => *v4.ip(),
			SocketAddr::V6(v6) => match v6.ip().to_ipv4_mapped() {
				Some(v4) => v4,
				None => {
					if now_ms.saturating_sub(last_v6_log_ms) >= 1000 {
						last_v6_log_ms = now_ms;
						eprintln!("jawnos-dnsd refused a non-IPv4 client {from}");
					}
					continue;
				}
			},
		};
		if !limiter.allow(client, now_ms) {
			// Throttle the drop line: a flood must not turn into unbounded stderr
			// writes (once a second, with the running dropped count).
			if now_ms.saturating_sub(last_drop_log_ms) >= 1000 {
				last_drop_log_ms = now_ms;
				eprintln!("jawnos-dnsd rate limit dropped a query from {client} (dropped={})", limiter.dropped());
			}
			continue;
		}
		// An out-of-house name goes upstream when one is configured: on a worker
		// thread, verified and TTL-clamped, or the clean SERVFAIL.
		if let Some(up) = upstream {
			let mut nb = [0u8; 256];
			if let Ok((_a, qtype, _c, nlen)) = crate::parse_question(&buf[..n], HEADER_LEN, &mut nb) {
				let qname = String::from_utf8_lossy(&nb[..nlen]).to_string();
				let lookup = snapshot.lookup(&qname, qtype, snapshot.path_for(client));
				if matches!(lookup, Lookup::OutOfHouse) && snapshot.client_allowed(client) {
					if in_flight.load(std::sync::atomic::Ordering::Relaxed) < MAX_IN_FLIGHT_FORWARDS {
						in_flight.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
						let tx = tx_done.clone();
						let counter = std::sync::Arc::clone(&in_flight);
						let request = buf[..n].to_vec();
						std::thread::spawn(move || {
							let reply = match forward_query(&request, up, FORWARD_TIMEOUT_MS) {
								Ok(reply) => Some(reply),
								Err(why) => {
									eprintln!("jawnos-dnsd forward refused: {why:?}");
									None
								}
							};
							let send = reply.or_else(|| servfail_reply(&request));
							if let Some(bytes) = send {
								let _ = tx.send((from, bytes));
							}
							counter.fetch_sub(1, std::sync::atomic::Ordering::Relaxed);
						});
						continue;
					}
					// Over the cap: fall through to the clean SERVFAIL below so the
					// house zone is never blocked behind a slow upstream.
				}
			}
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

#[cfg(test)]
mod forward_tests {
	use super::*;
	use crate::{build_query, write_question, write_record, RecordData, CLASS_IN as IN, TYPE_A};

	fn upstream_addr() -> SocketAddr {
		SocketAddr::from(([127, 0, 0, 1], 5353))
	}

	fn other_addr() -> SocketAddr {
		SocketAddr::from(([127, 0, 0, 1], 9999))
	}

	fn query_for(name: &str) -> Vec<u8> {
		let mut q = [0u8; 256];
		let n = build_query(0x2468, name, TYPE_A, &mut q).expect("query");
		q[..n].to_vec()
	}

	fn reply_for(name: &str, owner: &str, ttl: u32, id: u16) -> Vec<u8> {
		let mut buf = [0u8; 512];
		let header = Header { id, flags: 0x8180, qdcount: 1, ancount: 1, nscount: 0, arcount: 0 };
		header.encode(&mut buf).expect("header");
		let mut at = write_question(name, TYPE_A, IN, &mut buf[HEADER_LEN..]).expect("q") + HEADER_LEN;
		at += write_record(owner, TYPE_A, IN, ttl, &RecordData::A([93, 184, 216, 34]), &mut buf[at..]).expect("a");
		buf[..at].to_vec()
	}

	#[test]
	fn forward_verifies_source_txid_question_and_clamps_ttl() {
		let request = query_for("example.com");
		let reply = reply_for("example.com", "example.com", 86400, 0x2468);
		let ok = verify_upstream_reply(&request, &reply, upstream_addr(), upstream_addr()).expect("good reply");
		// The TTL is clamped to FORWARD_TTL_CAP.
		let mut nb = [0u8; 256];
		let (after_q, _, _, _) = crate::parse_question(&ok, HEADER_LEN, &mut nb).expect("question");
		let mut ob = [0u8; 256];
		let mut tb = [0u8; 256];
		let (_next, record) = crate::parse_record(&ok, after_q, &mut ob, &mut tb).expect("answer");
		assert_eq!(record.ttl, FORWARD_TTL_CAP, "the TTL is capped");
		// A reply from another address is refused.
		assert_eq!(
			verify_upstream_reply(&request, &reply, other_addr(), upstream_addr()).unwrap_err(),
			ForwardError::SourceMismatch
		);
		// A wrong transaction id is refused.
		let wrong_id = reply_for("example.com", "example.com", 60, 0x1111);
		assert_eq!(
			verify_upstream_reply(&request, &wrong_id, upstream_addr(), upstream_addr()).unwrap_err(),
			ForwardError::TxidMismatch
		);
		// A reply for another question is refused.
		let wrong_q = reply_for("other.example", "other.example", 60, 0x2468);
		assert_eq!(
			verify_upstream_reply(&request, &wrong_q, upstream_addr(), upstream_addr()).unwrap_err(),
			ForwardError::QuestionMismatch
		);
		// A not-a-reply packet is refused.
		let not_reply = reply_for("example.com", "example.com", 60, 0x2468);
		let mut nr = not_reply;
		nr[2] = 0x01;
		assert_eq!(
			verify_upstream_reply(&request, &nr, upstream_addr(), upstream_addr()).unwrap_err(),
			ForwardError::NotAReply
		);
		// An answer owner outside the question's bailiwick is refused.
		let poisoned = reply_for("example.com", "attacker.example.net", 60, 0x2468);
		assert_eq!(
			verify_upstream_reply(&request, &poisoned, upstream_addr(), upstream_addr()).unwrap_err(),
			ForwardError::Bailiwick
		);
		// A short buffer is TooShort, a malformed one Malformed.
		assert_eq!(
			verify_upstream_reply(&request, &[0u8; 5], upstream_addr(), upstream_addr()).unwrap_err(),
			ForwardError::TooShort
		);
		let mut truncated = reply_for("example.com", "example.com", 60, 0x2468);
		truncated.truncate(header_and_question_len(&truncated));
		assert_eq!(
			verify_upstream_reply(&request, &truncated, upstream_addr(), upstream_addr()).unwrap_err(),
			ForwardError::Malformed
		);
	}

	fn header_and_question_len(buf: &[u8]) -> usize {
		let mut nb = [0u8; 256];
		match crate::parse_question(buf, HEADER_LEN, &mut nb) {
			Ok((next, _, _, _)) => next,
			Err(_) => HEADER_LEN,
		}
	}

	#[test]
	fn forward_query_talks_to_a_loopback_upstream() {
		// A one-shot loopback upstream that answers every query with a reply.
		let server = UdpSocket::bind("127.0.0.1:0").expect("bind upstream");
		let addr = server.local_addr().expect("addr");
		let handle = std::thread::spawn(move || {
			let mut buf = [0u8; 512];
			let (n, from) = server.recv_from(&mut buf).expect("recv");
			let mut nb = [0u8; 256];
			let (_a, _t, _c, len) = crate::parse_question(&buf[..n], HEADER_LEN, &mut nb).expect("q");
			let qname = String::from_utf8_lossy(&nb[..len]).to_string();
			let id = Header::decode(&buf[..n]).expect("h").id;
			let reply = reply_for(&qname, &qname, 999, id);
			server.send_to(&reply, from).expect("send");
		});
		let request = query_for("example.org");
		let reply = forward_query(&request, addr, 1500).expect("forwarded");
		let header = Header::decode(&reply).expect("header");
		assert!(header.is_response());
		assert_eq!(header.id, 0x2468);
		assert_eq!(header.ancount, 1);
		handle.join().expect("upstream thread");
	}

	#[test]
	fn forward_query_times_out_without_an_answer() {
		let silent = UdpSocket::bind("127.0.0.1:0").expect("bind");
		let addr = silent.local_addr().expect("addr");
		let request = query_for("example.org");
		assert_eq!(forward_query(&request, addr, 200).unwrap_err(), ForwardError::Timeout);
	}
}

#[cfg(test)]
mod evict_tests {
	use super::*;
	use std::net::Ipv4Addr;

	fn c(n: u8) -> Ipv4Addr {
		Ipv4Addr::new(100, 64, 0, n)
	}

	#[test]
	fn a_flood_of_fresh_sources_cannot_displace_live_buckets() {
		// Two sources: one live and spent, one live and refilling.
		let mut limiter = RateLimiter::new(2, 1, 2);
		assert!(limiter.allow(c(1), 0));
		assert!(limiter.allow(c(1), 0));
		assert!(!limiter.allow(c(1), 0), "source 1 spent its burst");
		assert!(limiter.allow(c(2), 0));
		// Both buckets are live and spent: a fresh source is refused, not
		// allowed to evict either of them.
		assert!(!limiter.allow(c(99), 0), "a spoofed fresh source is refused when every bucket is live");
		assert_eq!(limiter.tracked(), 2, "the table did not grow");
		// The live source gets its refill back one second later.
		assert!(limiter.allow(c(1), 1000), "the quiet live client keeps its bucket");
		// An idle bucket is evicted for a new source: after a minute with no
		// query, source 2 is fair game.
		assert!(limiter.allow(c(99), 120_000), "an idle bucket is reused");
		assert_eq!(limiter.tracked(), 2);
	}
}

#[cfg(test)]
mod forward_strip_tests {
	use super::*;
	use crate::{build_query, write_question, write_record, RecordData, CLASS_IN as IN, TYPE_A};

	fn query_for(name: &str) -> Vec<u8> {
		let mut q = [0u8; 256];
		let n = build_query(0x1357, name, TYPE_A, &mut q).expect("query");
		q[..n].to_vec()
	}

	#[test]
	fn additional_section_is_stripped_and_qdcount_must_be_one() {
		let mut buf = [0u8; 512];
		let header = Header { id: 0x1357, flags: 0x8180, qdcount: 1, ancount: 1, nscount: 0, arcount: 1 };
		header.encode(&mut buf).expect("header");
		let mut at = write_question("example.com", TYPE_A, IN, &mut buf[HEADER_LEN..]).expect("q") + HEADER_LEN;
		at += write_record("example.com", TYPE_A, IN, 60, &RecordData::A([93, 184, 216, 34]), &mut buf[at..]).expect("a");
		// An additional record naming a house host: it must not reach the client.
		at += write_record("hub.house.internal", TYPE_A, IN, 60, &RecordData::A([100, 64, 0, 5]), &mut buf[at..]).expect("ar");
		let reply = buf[..at].to_vec();
		let request = query_for("example.com");
		let up = SocketAddr::from(([127, 0, 0, 1], 5353));
		let out = verify_upstream_reply(&request, &reply, up, up).expect("verified");
		let h = Header::decode(&out).expect("header");
		assert_eq!(h.arcount, 0, "the additional section is stripped");
		assert_eq!(h.ancount, 1, "the verified answer is kept");
		assert!(out.len() < reply.len(), "the additional bytes are gone");
		// A reply claiming two questions is refused outright.
		let mut two = reply;
		two[4] = 0;
		two[5] = 2;
		assert_eq!(verify_upstream_reply(&request, &two, up, up).unwrap_err(), ForwardError::QuestionMismatch);
	}

	#[test]
	fn servfail_reply_echoes_the_question_with_no_records() {
		let request = query_for("example.com");
		let reply = servfail_reply(&request).expect("servfail reply");
		let h = Header::decode(&reply).expect("header");
		assert_eq!(h.rcode(), RCODE_SERVFAIL);
		assert_eq!(h.qdcount, 1);
		assert_eq!(h.ancount, 0);
		assert_eq!(h.id, 0x1357);
		// A short buffer has no reply to build.
		assert!(servfail_reply(&[0u8; 5]).is_none());
	}
}

#[cfg(test)]
mod forward_txid_tests {
	use super::*;
	use crate::{build_query, write_question, write_record, RecordData, CLASS_IN as IN, TYPE_A};
	use std::sync::{Arc, Mutex};

	#[test]
	fn forward_query_rewrites_the_txid_and_restores_the_client_id() {
		let server = UdpSocket::bind("127.0.0.1:0").expect("bind");
		let addr = server.local_addr().expect("addr");
		let seen = Arc::new(Mutex::new(0u16));
		let seen2 = Arc::clone(&seen);
		let handle = std::thread::spawn(move || {
			let mut buf = [0u8; 512];
			let (n, from) = server.recv_from(&mut buf).expect("recv");
			let got = Header::decode(&buf[..n]).expect("h").id;
			*seen2.lock().expect("lock") = got;
			let mut nb = [0u8; 256];
			let (_a, _t, _c, len) = crate::parse_question(&buf[..n], HEADER_LEN, &mut nb).expect("q");
			let qname = String::from_utf8_lossy(&nb[..len]).to_string();
			let mut reply = [0u8; 512];
			let header = Header { id: got, flags: 0x8180, qdcount: 1, ancount: 1, nscount: 0, arcount: 0 };
			header.encode(&mut reply).expect("h");
			let mut at = write_question(&qname, TYPE_A, IN, &mut reply[HEADER_LEN..]).expect("q") + HEADER_LEN;
			at += write_record(&qname, TYPE_A, IN, 60, &RecordData::A([93, 184, 216, 34]), &mut reply[at..]).expect("a");
			server.send_to(&reply[..at], from).expect("send");
		});
		let mut q = [0u8; 256];
		let n = build_query(0x2468, "example.com", TYPE_A, &mut q).expect("query");
		let reply = forward_query_with_id(&q[..n], addr, 1500, Some(0xBEEF)).expect("forwarded");
		let header = Header::decode(&reply).expect("header");
		assert_eq!(*seen.lock().expect("lock"), 0xBEEF, "the upstream saw our txid, not the client's");
		assert_eq!(header.id, 0x2468, "the client sees its own transaction id back");
		assert_eq!(header.ancount, 1);
		assert_eq!(header.rcode(), RCODE_NOERROR);
		handle.join().expect("thread");
	}

	#[test]
	fn random_txid_answers_from_the_system_csprng() {
		// /dev/urandom is readable here: the draw answers and stays a u16.
		let id = random_txid().expect("urandom is readable");
		let _: u16 = id;
		assert!(random_txid().is_some());
	}

	#[test]
	fn forward_query_without_a_txid_keeps_the_clients_id() {
		let server = UdpSocket::bind("127.0.0.1:0").expect("bind");
		let addr = server.local_addr().expect("addr");
		let seen = Arc::new(Mutex::new(0u16));
		let seen2 = Arc::clone(&seen);
		let handle = std::thread::spawn(move || {
			let mut buf = [0u8; 512];
			let (n, from) = server.recv_from(&mut buf).expect("recv");
			let got = Header::decode(&buf[..n]).expect("h").id;
			*seen2.lock().expect("lock") = got;
			let mut nb = [0u8; 256];
			let (_a, _t, _c, len) = crate::parse_question(&buf[..n], HEADER_LEN, &mut nb).expect("q");
			let qname = String::from_utf8_lossy(&nb[..len]).to_string();
			let mut reply = [0u8; 512];
			let header = Header { id: got, flags: 0x8180, qdcount: 1, ancount: 0, nscount: 0, arcount: 0 };
			header.encode(&mut reply).expect("h");
			let at = write_question(&qname, TYPE_A, IN, &mut reply[HEADER_LEN..]).expect("q") + HEADER_LEN;
			server.send_to(&reply[..at], from).expect("send");
		});
		let mut q = [0u8; 256];
		let n = build_query(0x0111, "example.com", TYPE_A, &mut q).expect("query");
		let reply = forward_query_with_id(&q[..n], addr, 1500, None).expect("forwarded");
		assert_eq!(*seen.lock().expect("lock"), 0x0111, "with no random id the client's id is sent");
		assert_eq!(Header::decode(&reply).expect("header").id, 0x0111);
		handle.join().expect("thread");
	}

	#[test]
	fn forward_query_refuses_a_short_request() {
		let addr = SocketAddr::from(([127, 0, 0, 1], 9));
		assert_eq!(forward_query_with_id(&[0u8; 4], addr, 50, Some(1)).unwrap_err(), ForwardError::TooShort);
	}
}
