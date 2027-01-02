// jawnos_dnsd — the house DNS listener over the j-dns wire codec.
//
//   jawnos_dnsd --zone FILE [--bind 127.0.0.1:53] [--max-queries N]
//
// Reads the roster snapshot the Perl side publishes (house_dns_zone_snapshot),
// serves UDP :53 and reloads the zone when the file changes. The rules live in
// j_dns::host: a non-roster client is refused, a house name answers on the
// arrival path, a foreign name fails cleanly (no stale answer).

#[cfg(not(feature = "std"))]
fn main() {
	eprintln!("jawnos_dnsd needs the `std` feature: cargo build -p j-dns --features std --bin jawnos_dnsd");
}

#[cfg(feature = "std")]
fn main() {
	let mut zone: Option<String> = None;
	let mut bind = String::from("127.0.0.1:53");
	let mut upstream: Option<String> = None;
	let mut max_queries: u64 = 0;
	let mut args = std::env::args().skip(1);
	while let Some(arg) = args.next() {
		match arg.as_str() {
			"--zone" => zone = args.next(),
			"--bind" => {
				if let Some(value) = args.next() {
					bind = value;
				}
			}
			"--upstream" => upstream = args.next(),
			"--max-queries" => {
				if let Some(value) = args.next() {
					max_queries = value.parse().unwrap_or(0);
				}
			}
			"--help" | "-h" => {
				println!("usage: jawnos_dnsd --zone FILE [--bind ADDR:PORT] [--upstream ADDR:PORT] [--max-queries N]");
				return;
			}
			other => {
				eprintln!("jawnos_dnsd: unknown argument `{other}`");
				std::process::exit(2);
			}
		}
	}
	let zone_path = match zone {
		Some(path) => path,
		None => {
			eprintln!("jawnos_dnsd: --zone FILE is required");
			std::process::exit(2);
		}
	};
	// A snapshot that will not parse is refused before the socket is bound, so a
	// bad publish never takes the port from a working daemon.
	if let Err(why) = std::fs::read_to_string(&zone_path).and_then(|text| {
		j_dns::host::ZoneSnapshot::parse(&text).map(|_| ()).map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))
	}) {
		eprintln!("jawnos_dnsd: zone snapshot refused: {why}");
		std::process::exit(1);
	}
	// An upstream is optional: without one an out-of-house name fails cleanly
	// (SERVFAIL, resolve by address) rather than reaching the WAN.
	let upstream_addr = match upstream {
		Some(text) => match text.parse::<std::net::SocketAddr>() {
			Ok(addr) => Some(addr),
			Err(_) => {
				eprintln!("jawnos_dnsd: --upstream must be ADDR:PORT");
				std::process::exit(2);
			}
		},
		None => None,
	};
	if let Err(why) = j_dns::host::serve_udp_with(&bind, std::path::Path::new(&zone_path), max_queries, upstream_addr) {
		eprintln!("jawnos_dnsd: {why}");
		std::process::exit(1);
	}
}
