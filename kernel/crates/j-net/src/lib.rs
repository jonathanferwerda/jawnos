//! J minimal IPv4/UDP packet codec (`docs/j-kernel.md` parallel slice 4a).
//!
//! No_std, no-dependency and allocation-free: Ethernet, IPv4 and UDP headers
//! are parsed from a caller's frame buffer and built into a caller's output
//! buffer, with IPv4 header and UDP pseudo-header checksums verified on parse
//! and computed on build. Every bounds check returns a bounded [`NetError`];
//! the library never allocates.
#![cfg_attr(not(test), no_std)]

/// Ethernet header length in bytes.
pub const ETH_HEADER_LEN: usize = 14;
/// Ethertype for IPv4.
pub const ETHERTYPE_IPV4: u16 = 0x0800;
/// IPv4 header length without options.
pub const IPV4_HEADER_LEN: usize = 20;
/// IPv4 protocol number for UDP.
pub const IP_PROTO_UDP: u8 = 17;
/// UDP header length in bytes.
pub const UDP_HEADER_LEN: usize = 8;
/// Largest UDP payload that fits in one IPv4 packet (65535 - 20 - 8).
pub const MAX_UDP_PAYLOAD: usize = 65_507;

/// Bounded codec error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NetError {
	/// The caller's buffer is shorter than the header or frame needs.
	TooSmall,
	/// The Ethernet ethertype is not IPv4 (0x0800).
	NotEthernet,
	/// The IPv4 version is not 4.
	NotIPv4,
	/// The IPv4 header length is below 5 words or exceeds the total length.
	BadIhl,
	/// The packet is shorter than its own length fields claim.
	Truncated,
	/// A header or UDP checksum did not verify.
	BadChecksum,
	/// The packet is an IPv4 fragment (MF set or a non-zero offset).
	Fragmented,
	/// The UDP length is below 8 or exceeds the IPv4 payload.
	BadUdpLength,
	/// The IPv4 protocol is not UDP.
	NotUdp,
	/// The packet length would not fit its header length fields.
	TooLarge,
}

/// A parsed Ethernet frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EthernetFrame<'a> {
	/// Destination MAC address.
	pub dst: [u8; 6],
	/// Source MAC address.
	pub src: [u8; 6],
	/// Ethertype (0x0800 for IPv4).
	pub ethertype: u16,
	/// Payload after the 14-byte Ethernet header.
	pub payload: &'a [u8],
}

/// A parsed IPv4 packet (without Ethernet framing).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ipv4Packet<'a> {
	/// Header length in bytes (IHL × 4).
	pub header_len: usize,
	/// Total IPv4 length (header + payload).
	pub total_len: u16,
	/// Protocol (17 = UDP).
	pub protocol: u8,
	/// Time to live.
	pub ttl: u8,
	/// Identification field.
	pub identification: u16,
	/// Source address.
	pub src: [u8; 4],
	/// Destination address.
	pub dst: [u8; 4],
	/// Payload after the IPv4 header, trimmed to the total length.
	pub payload: &'a [u8],
}

/// A parsed UDP datagram.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UdpDatagram<'a> {
	/// Source port.
	pub src_port: u16,
	/// Destination port.
	pub dst_port: u16,
	/// UDP length (header + payload).
	pub length: u16,
	/// UDP checksum as carried on the wire (0 = not supplied over IPv4).
	pub checksum: u16,
	/// Payload after the 8-byte UDP header, trimmed to the UDP length.
	pub payload: &'a [u8],
}

/// A parsed Ethernet/IPv4/UDP frame, the shape the stack hands to a socket.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UdpFrame<'a> {
	/// Destination MAC address.
	pub dst_mac: [u8; 6],
	/// Source MAC address.
	pub src_mac: [u8; 6],
	/// Source IPv4 address.
	pub src_ip: [u8; 4],
	/// Destination IPv4 address.
	pub dst_ip: [u8; 4],
	/// IPv4 TTL.
	pub ttl: u8,
	/// Source UDP port.
	pub src_port: u16,
	/// Destination UDP port.
	pub dst_port: u16,
	/// UDP payload.
	pub payload: &'a [u8],
}

fn be16(bytes: &[u8]) -> u16 {
	((bytes[0] as u16) << 8) | bytes[1] as u16
}

fn put_be16(out: &mut [u8], value: u16) {
	out[0] = (value >> 8) as u8;
	out[1] = value as u8;
}

/// Add 16-bit big-endian words into a 32-bit accumulator (odd byte padded on
/// the high side).
fn add_words(sum: &mut u32, data: &[u8]) {
	let mut i = 0;
	while i + 1 < data.len() {
		*sum += be16(&data[i..i + 2]) as u32;
		i += 2;
	}
	if i < data.len() {
		*sum += (data[i] as u32) << 8;
	}
}

/// Fold a 32-bit one's-complement sum down to 16 bits.
fn fold(mut sum: u32) -> u16 {
	while (sum >> 16) != 0 {
		sum = (sum & 0xFFFF) + (sum >> 16);
	}
	sum as u16
}

/// RFC 1071 checksum over `data`: the one's-complement of the folded 16-bit
/// word sum. Verifying a header that carries its checksum yields 0.
pub fn checksum16(data: &[u8]) -> u16 {
	let mut sum = 0u32;
	add_words(&mut sum, data);
	!fold(sum)
}

/// Parse the 14-byte Ethernet header, refusing a non-IPv4 ethertype.
pub fn parse_ethernet(frame: &[u8]) -> Result<EthernetFrame<'_>, NetError> {
	if frame.len() < ETH_HEADER_LEN {
		return Err(NetError::TooSmall);
	}
	let mut dst = [0u8; 6];
	let mut src = [0u8; 6];
	dst.copy_from_slice(&frame[0..6]);
	src.copy_from_slice(&frame[6..12]);
	let ethertype = be16(&frame[12..14]);
	if ethertype != ETHERTYPE_IPV4 {
		return Err(NetError::NotEthernet);
	}
	Ok(EthernetFrame { dst, src, ethertype, payload: &frame[ETH_HEADER_LEN..] })
}

/// Parse an IPv4 packet: version/IHL, total length, protocol, addresses,
/// fragmentation refusal and header checksum. Options are accepted; the
/// header checksum covers them.
pub fn parse_ipv4(packet: &[u8]) -> Result<Ipv4Packet<'_>, NetError> {
	if packet.len() < IPV4_HEADER_LEN {
		return Err(NetError::TooSmall);
	}
	let version = packet[0] >> 4;
	if version != 4 {
		return Err(NetError::NotIPv4);
	}
	let ihl = (packet[0] & 0x0F) as usize;
	if ihl < 5 {
		return Err(NetError::BadIhl);
	}
	let header_len = ihl * 4;
	if header_len > packet.len() {
		return Err(NetError::Truncated);
	}
	let total_len = be16(&packet[2..4]) as usize;
	if total_len < header_len {
		return Err(NetError::BadIhl);
	}
	if total_len > packet.len() {
		return Err(NetError::Truncated);
	}
	// MF (0x2000) and the fragment offset (0x1FFF); DF and reserved are not
	// fragmentation.
	let flags_frag = be16(&packet[6..8]);
	if flags_frag & 0x3FFF != 0 {
		return Err(NetError::Fragmented);
	}
	if checksum16(&packet[..header_len]) != 0 {
		return Err(NetError::BadChecksum);
	}
	let mut src = [0u8; 4];
	let mut dst = [0u8; 4];
	src.copy_from_slice(&packet[12..16]);
	dst.copy_from_slice(&packet[16..20]);
	Ok(Ipv4Packet {
		header_len,
		total_len: total_len as u16,
		protocol: packet[9],
		ttl: packet[8],
		identification: be16(&packet[4..6]),
		src,
		dst,
		payload: &packet[header_len..total_len],
	})
}

/// Verify a UDP datagram and its pseudo-header checksum against the IPv4
/// source/destination addresses. A zero checksum field is accepted (IPv4
/// allows it); a non-zero checksum must verify.
pub fn parse_udp(payload: &[u8], src_ip: [u8; 4], dst_ip: [u8; 4]) -> Result<UdpDatagram<'_>, NetError> {
	if payload.len() < UDP_HEADER_LEN {
		return Err(NetError::TooSmall);
	}
	let src_port = be16(&payload[0..2]);
	let dst_port = be16(&payload[2..4]);
	let length = be16(&payload[4..6]) as usize;
	let checksum = be16(&payload[6..8]);
	if length < UDP_HEADER_LEN {
		return Err(NetError::BadUdpLength);
	}
	if length > payload.len() {
		return Err(NetError::BadUdpLength);
	}
	let datagram = &payload[..length];
	if checksum != 0 {
		let mut sum = 0u32;
		add_words(&mut sum, &src_ip);
		add_words(&mut sum, &dst_ip);
		add_words(&mut sum, &[0u8, IP_PROTO_UDP]);
		add_words(&mut sum, &payload[4..6]);
		add_words(&mut sum, datagram);
		if fold(sum) != 0xFFFF {
			return Err(NetError::BadChecksum);
		}
	}
	Ok(UdpDatagram {
		src_port,
		dst_port,
		length: length as u16,
		checksum,
		payload: &datagram[UDP_HEADER_LEN..],
	})
}

/// Parse a full Ethernet/IPv4/UDP frame.
pub fn parse_udp_frame(frame: &[u8]) -> Result<UdpFrame<'_>, NetError> {
	let eth = parse_ethernet(frame)?;
	let ip = parse_ipv4(eth.payload)?;
	if ip.protocol != IP_PROTO_UDP {
		return Err(NetError::NotUdp);
	}
	let udp = parse_udp(ip.payload, ip.src, ip.dst)?;
	Ok(UdpFrame {
		dst_mac: eth.dst,
		src_mac: eth.src,
		src_ip: ip.src,
		dst_ip: ip.dst,
		ttl: ip.ttl,
		src_port: udp.src_port,
		dst_port: udp.dst_port,
		payload: udp.payload,
	})
}

/// Write a 14-byte Ethernet header into `out`, returning its length.
pub fn write_ethernet(out: &mut [u8], dst: [u8; 6], src: [u8; 6], ethertype: u16) -> Result<usize, NetError> {
	if out.len() < ETH_HEADER_LEN {
		return Err(NetError::TooSmall);
	}
	out[0..6].copy_from_slice(&dst);
	out[6..12].copy_from_slice(&src);
	put_be16(&mut out[12..14], ethertype);
	Ok(ETH_HEADER_LEN)
}

/// Write a 20-byte IPv4 header (no options, DF set, TTL 64) with its header
/// checksum into `out`, returning its length. `payload_len` is the UDP or
/// other payload following the header.
pub fn write_ipv4(
	out: &mut [u8],
	src: [u8; 4],
	dst: [u8; 4],
	protocol: u8,
	payload_len: usize,
) -> Result<usize, NetError> {
	let total = IPV4_HEADER_LEN.checked_add(payload_len).ok_or(NetError::TooLarge)?;
	if total > u16::MAX as usize {
		return Err(NetError::TooLarge);
	}
	if out.len() < IPV4_HEADER_LEN {
		return Err(NetError::TooSmall);
	}
	for byte in &mut out[..IPV4_HEADER_LEN] {
		*byte = 0;
	}
	out[0] = 0x45; // version 4, IHL 5 (20 bytes)
	out[1] = 0;
	put_be16(&mut out[2..4], total as u16);
	put_be16(&mut out[4..6], 0);
	put_be16(&mut out[6..8], 0x4000); // don't fragment
	out[8] = 64; // TTL
	out[9] = protocol;
	out[12..16].copy_from_slice(&src);
	out[16..20].copy_from_slice(&dst);
	let checksum = checksum16(&out[..IPV4_HEADER_LEN]);
	put_be16(&mut out[10..12], checksum);
	Ok(IPV4_HEADER_LEN)
}

/// Write an 8-byte UDP header and its pseudo-header checksum into `out`,
/// returning the UDP length (8 + `payload_len`). The caller must have placed
/// the payload at `out[8..8 + payload_len]` already; `out.len()` must cover
/// header and payload.
pub fn write_udp(
	out: &mut [u8],
	src_ip: [u8; 4],
	dst_ip: [u8; 4],
	src_port: u16,
	dst_port: u16,
	payload_len: usize,
) -> Result<usize, NetError> {
	let length = UDP_HEADER_LEN.checked_add(payload_len).ok_or(NetError::TooLarge)?;
	if length > u16::MAX as usize {
		return Err(NetError::TooLarge);
	}
	if out.len() < length {
		return Err(NetError::TooSmall);
	}
	put_be16(&mut out[0..2], src_port);
	put_be16(&mut out[2..4], dst_port);
	put_be16(&mut out[4..6], length as u16);
	put_be16(&mut out[6..8], 0);
	let mut sum = 0u32;
	add_words(&mut sum, &src_ip);
	add_words(&mut sum, &dst_ip);
	add_words(&mut sum, &[0u8, IP_PROTO_UDP]);
	add_words(&mut sum, &out[4..6]);
	add_words(&mut sum, &out[..length]);
	let mut checksum = !fold(sum);
	if checksum == 0 {
		// A zero UDP checksum means "not supplied"; send all ones instead.
		checksum = 0xFFFF;
	}
	put_be16(&mut out[6..8], checksum);
	Ok(length)
}

/// Build a complete Ethernet/IPv4/UDP frame with computed header and
/// pseudo-header checksums into `out`, returning the frame length.
pub fn build_udp_frame(
	out: &mut [u8],
	dst_mac: [u8; 6],
	src_mac: [u8; 6],
	src_ip: [u8; 4],
	dst_ip: [u8; 4],
	src_port: u16,
	dst_port: u16,
	payload: &[u8],
) -> Result<usize, NetError> {
	if payload.len() > MAX_UDP_PAYLOAD {
		return Err(NetError::TooLarge);
	}
	let udp_len = UDP_HEADER_LEN + payload.len();
	let total = ETH_HEADER_LEN + IPV4_HEADER_LEN + udp_len;
	if out.len() < total {
		return Err(NetError::TooSmall);
	}
	let ip_at = ETH_HEADER_LEN;
	let udp_at = ip_at + IPV4_HEADER_LEN;
	write_ethernet(out, dst_mac, src_mac, ETHERTYPE_IPV4)?;
	out[udp_at + UDP_HEADER_LEN..total].copy_from_slice(payload);
	write_ipv4(&mut out[ip_at..], src_ip, dst_ip, IP_PROTO_UDP, udp_len)?;
	write_udp(&mut out[udp_at..], src_ip, dst_ip, src_port, dst_port, payload.len())?;
	Ok(total)
}

#[cfg(test)]
mod tests {
	use super::*;

	const DST_MAC: [u8; 6] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x01];
	const SRC_MAC: [u8; 6] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x02];
	const SRC_IP: [u8; 4] = [192, 168, 1, 10];
	const DST_IP: [u8; 4] = [192, 168, 1, 20];

	fn built(payload: &[u8]) -> ([u8; 256], usize) {
		let mut buf = [0u8; 256];
		let len = build_udp_frame(&mut buf, DST_MAC, SRC_MAC, SRC_IP, DST_IP, 4000, 4001, payload).unwrap();
		(buf, len)
	}

	#[test]
	fn round_trip_build_then_parse() {
		let payload = b"hello jawnos";
		let (buf, len) = built(payload);
		assert_eq!(len, ETH_HEADER_LEN + IPV4_HEADER_LEN + UDP_HEADER_LEN + payload.len());
		assert_eq!(&buf[12..14], &[0x08, 0x00], "ethertype 0x0800");
		assert_eq!(buf[14], 0x45, "IPv4 version 4, IHL 5");
		assert_eq!(buf[14 + 9], IP_PROTO_UDP, "protocol UDP");
		let frame = parse_udp_frame(&buf[..len]).unwrap();
		assert_eq!(frame.dst_mac, DST_MAC);
		assert_eq!(frame.src_mac, SRC_MAC);
		assert_eq!(frame.src_ip, SRC_IP);
		assert_eq!(frame.dst_ip, DST_IP);
		assert_eq!(frame.src_port, 4000);
		assert_eq!(frame.dst_port, 4001);
		assert_eq!(frame.payload, payload);
	}

	#[test]
	fn empty_and_large_payloads_round_trip() {
		let (buf, len) = built(&[]);
		let frame = parse_udp_frame(&buf[..len]).unwrap();
		assert_eq!(frame.payload, &[] as &[u8]);

		let mut big = [0u8; 2048];
		for (i, b) in big.iter_mut().enumerate() {
			*b = (i % 251) as u8;
		}
		let mut out = [0u8; 4096];
		let len = build_udp_frame(&mut out, DST_MAC, SRC_MAC, SRC_IP, DST_IP, 53, 5353, &big).unwrap();
		let frame = parse_udp_frame(&out[..len]).unwrap();
		assert_eq!(frame.payload, &big[..]);
		assert_eq!(frame.dst_port, 5353);
	}

	#[test]
	fn checksums_verify_and_corruption_is_refused() {
		let (buf, len) = built(b"checksum payload");
		assert_eq!(checksum16(&buf[14..14 + IPV4_HEADER_LEN]), 0, "IPv4 header checksum verifies");
		let ip = parse_ipv4(&buf[14..len]).unwrap();
		let udp = parse_udp(ip.payload, ip.src, ip.dst).unwrap();
		assert_ne!(udp.checksum, 0, "UDP checksum is computed");
		assert_eq!(checksum16(&buf[14..14 + IPV4_HEADER_LEN]), 0);

		// Flip one bit in the IPv4 header (TTL) -> header checksum refusal.
		let mut bad = buf;
		bad[14 + 8] ^= 0x01;
		assert_eq!(parse_ipv4(&bad[14..len]), Err(NetError::BadChecksum));

		// Flip one bit in the UDP payload -> UDP checksum refusal.
		let mut bad = buf;
		let payload_at = len - 5;
		bad[payload_at] ^= 0x80;
		let eth = parse_ethernet(&bad[..len]).unwrap();
		let ip = parse_ipv4(eth.payload).unwrap();
		assert_eq!(parse_udp(ip.payload, ip.src, ip.dst), Err(NetError::BadChecksum));

		// Flip one bit in the UDP header (source port) -> checksum refusal.
		let mut bad = buf;
		bad[14 + 20] ^= 0x40;
		let eth = parse_ethernet(&bad[..len]).unwrap();
		let ip = parse_ipv4(eth.payload).unwrap();
		assert_eq!(parse_udp(ip.payload, ip.src, ip.dst), Err(NetError::BadChecksum));

		// Flip one bit in the IPv4 source address; the IPv4 header checksum is
		// recomputed so parse_ipv4 succeeds and the UDP pseudo-header check fails.
		let mut bad = buf;
		bad[14 + 12] ^= 0x10;
		bad[14 + 10] = 0;
		bad[14 + 11] = 0;
		let header_csum = checksum16(&bad[14..14 + IPV4_HEADER_LEN]);
		put_be16(&mut bad[14 + 10..14 + 12], header_csum);
		let eth = parse_ethernet(&bad[..len]).unwrap();
		let ip = parse_ipv4(eth.payload).unwrap();
		assert_eq!(ip.src[0], SRC_IP[0] ^ 0x10);
		assert_eq!(parse_udp(ip.payload, ip.src, ip.dst), Err(NetError::BadChecksum));
	}

	#[test]
	fn zero_udp_checksum_is_accepted() {
		let (mut buf, len) = built(b"no checksum");
		let udp_at = ETH_HEADER_LEN + IPV4_HEADER_LEN;
		buf[udp_at + 6] = 0;
		buf[udp_at + 7] = 0;
		let frame = parse_udp_frame(&buf[..len]).unwrap();
		assert_eq!(frame.payload, b"no checksum" as &[u8]);
	}

	#[test]
	fn ethernet_refusals() {
		// Short frame.
		assert_eq!(parse_ethernet(&[0u8; 13]), Err(NetError::TooSmall));
		assert_eq!(parse_ethernet(&[]), Err(NetError::TooSmall));
		// Wrong ethertype (ARP 0x0806).
		let mut frame = [0u8; 14];
		frame[12] = 0x08;
		frame[13] = 0x06;
		assert_eq!(parse_ethernet(&frame), Err(NetError::NotEthernet));
		// Build refuses a too-small output buffer.
		let mut small = [0u8; 13];
		assert_eq!(write_ethernet(&mut small, DST_MAC, SRC_MAC, ETHERTYPE_IPV4), Err(NetError::TooSmall));
	}

	#[test]
	fn ipv4_version_and_ihl_refusals() {
		let (buf, len) = built(b"ihl");
		// Version 6.
		let mut bad = buf;
		bad[14] = 0x65;
		assert_eq!(parse_ipv4(&bad[14..len]), Err(NetError::NotIPv4));
		// IHL 4 (16 bytes) is below the minimum.
		let mut bad = buf;
		bad[14] = 0x44;
		assert_eq!(parse_ipv4(&bad[14..len]), Err(NetError::BadIhl));
		// IHL 15 (60 bytes) claims more header than the packet holds.
		let mut bad = buf;
		bad[14] = 0x4F;
		assert_eq!(parse_ipv4(&bad[14..len]), Err(NetError::Truncated));
		// Total length below the header length.
		let mut bad = buf;
		put_be16(&mut bad[16..18], 10);
		assert_eq!(parse_ipv4(&bad[14..len]), Err(NetError::BadIhl));
		// Short packet.
		assert_eq!(parse_ipv4(&[0u8; 19]), Err(NetError::TooSmall));
	}

	#[test]
	fn truncation_is_refused() {
		let (buf, len) = built(b"truncate me");
		// Buffer shorter than the IPv4 total length.
		assert_eq!(parse_ipv4(&buf[14..len - 1]), Err(NetError::Truncated));
		// UDP length beyond the IPv4 payload.
		let eth = parse_ethernet(&buf[..len]).unwrap();
		let ip = parse_ipv4(eth.payload).unwrap();
		assert_eq!(parse_udp(&ip.payload[..ip.payload.len() - 1], ip.src, ip.dst), Err(NetError::BadUdpLength));
		// UDP header shorter than 8 bytes.
		assert_eq!(parse_udp(&ip.payload[..7], ip.src, ip.dst), Err(NetError::TooSmall));
	}

	#[test]
	fn fragments_are_refused() {
		let (mut buf, len) = built(b"fragment");
		// MF bit set.
		let mut bad = buf;
		bad[14 + 6] = 0x20;
		// Recompute nothing: fragment check runs before the checksum.
		assert_eq!(parse_ipv4(&bad[14..len]), Err(NetError::Fragmented));
		// Non-zero fragment offset.
		bad[14 + 6] = 0x40;
		bad[14 + 7] = 0x01;
		assert_eq!(parse_ipv4(&bad[14..len]), Err(NetError::Fragmented));
		// DF alone (0x4000) is accepted.
		buf[14 + 6] = 0x40;
		buf[14 + 7] = 0x00;
		assert!(parse_ipv4(&buf[14..len]).is_ok());
	}

	#[test]
	fn malformed_udp_lengths_are_refused() {
		let (buf, len) = built(b"udp length");
		let udp_at = ETH_HEADER_LEN + IPV4_HEADER_LEN;
		let eth = parse_ethernet(&buf[..len]).unwrap();
		let ip = parse_ipv4(eth.payload).unwrap();
		// UDP length below the 8-byte header.
		let mut bad = buf;
		put_be16(&mut bad[udp_at + 4..udp_at + 6], 7);
		let eth = parse_ethernet(&bad[..len]).unwrap();
		let ip = parse_ipv4(eth.payload).unwrap();
		assert_eq!(parse_udp(ip.payload, ip.src, ip.dst), Err(NetError::BadUdpLength));
		// UDP length beyond the IPv4 payload.
		let mut bad = buf;
		put_be16(&mut bad[udp_at + 4..udp_at + 6], ip.payload.len() as u16 + 1);
		let eth = parse_ethernet(&bad[..len]).unwrap();
		let ip = parse_ipv4(eth.payload).unwrap();
		assert_eq!(parse_udp(ip.payload, ip.src, ip.dst), Err(NetError::BadUdpLength));
	}

	#[test]
	fn non_udp_protocol_is_refused() {
		let (buf, len) = built(b"tcp-ish");
		// Rebuild the IPv4 header with protocol 6 (TCP); IPv4 checksum recomputed.
		let mut bad = buf;
		let written = write_ipv4(&mut bad[14..], SRC_IP, DST_IP, 6, UDP_HEADER_LEN + 7).unwrap();
		assert_eq!(written, IPV4_HEADER_LEN);
		assert_eq!(parse_udp_frame(&bad[..len]), Err(NetError::NotUdp));
	}

	#[test]
	fn builder_bounds_and_oversize_are_refused() {
		let payload = [0u8; 16];
		let total = ETH_HEADER_LEN + IPV4_HEADER_LEN + UDP_HEADER_LEN + payload.len();
		let mut out = [0u8; 256];
		// One byte short of the whole frame.
		assert_eq!(
			build_udp_frame(&mut out[..total - 1], DST_MAC, SRC_MAC, SRC_IP, DST_IP, 1, 2, &payload),
			Err(NetError::TooSmall)
		);
		// Header builder bounds.
		let mut small = [0u8; 19];
		assert_eq!(write_ipv4(&mut small, SRC_IP, DST_IP, IP_PROTO_UDP, 8), Err(NetError::TooSmall));
		let mut small_udp = [0u8; 7];
		assert_eq!(write_udp(&mut small_udp, SRC_IP, DST_IP, 1, 2, 0), Err(NetError::TooSmall));
		// IPv4 total length above 65535.
		assert_eq!(write_ipv4(&mut out, SRC_IP, DST_IP, IP_PROTO_UDP, 70_000), Err(NetError::TooLarge));
		// UDP length above 65535.
		assert_eq!(write_udp(&mut out, SRC_IP, DST_IP, 1, 2, 70_000), Err(NetError::TooLarge));
		// Payload above the IPv4/UDP maximum.
		let big = [0u8; MAX_UDP_PAYLOAD + 1];
		let mut huge = [0u8; 4];
		assert_eq!(
			build_udp_frame(&mut huge, DST_MAC, SRC_MAC, SRC_IP, DST_IP, 1, 2, &big),
			Err(NetError::TooLarge)
		);
	}

	#[test]
	fn checksum16_known_vector() {
		// RFC 1071 example: 00 01 f2 03 f4 f5 f6 f7 -> 0x220d.
		let data = [0x00u8, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7];
		assert_eq!(checksum16(&data), 0x220d);
		// Odd length pads the trailing byte high: 0x00 0x01 0x02 -> complement
		// of 0x0001 + 0x0200.
		let odd = [0x00u8, 0x01, 0x02];
		assert_eq!(checksum16(&odd), !(0x0001u16.wrapping_add(0x0200)));
	}

	#[test]
	fn ipv4_options_are_parsed_and_checksummed() {
		// Build an IPv4 packet with a 4-byte option (IHL 6 = 24 bytes).
		let mut packet = [0u8; 64];
		let payload = b"opts";
		packet[0] = 0x46; // version 4, IHL 6
		put_be16(&mut packet[2..4], (24 + payload.len()) as u16);
		packet[8] = 64;
		packet[9] = IP_PROTO_UDP;
		packet[12..16].copy_from_slice(&SRC_IP);
		packet[16..20].copy_from_slice(&DST_IP);
		packet[20..24].copy_from_slice(&[0x01, 0x01, 0x01, 0x00]);
		packet[24..24 + payload.len()].copy_from_slice(payload);
		let csum = checksum16(&packet[..24]);
		put_be16(&mut packet[10..12], csum);
		let ip = parse_ipv4(&packet[..24 + payload.len()]).unwrap();
		assert_eq!(ip.header_len, 24);
		assert_eq!(ip.payload, payload);
		assert_eq!(ip.protocol, IP_PROTO_UDP);
	}
}
