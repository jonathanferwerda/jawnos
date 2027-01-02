//! `jawnos-vpnd` — the JawnOS house VPN user-space daemon (Linux TUN half).
//!
//! Commands:
//!   jawnos-vpnd --dry-run [options]      print the route commands and status
//!   jawnos-vpnd route-plan [options]     print the route commands
//!   jawnos-vpnd status                   print the daemon status file
//!   jawnos-vpnd run --control-only [options]
//!                                        open the TUN, install the plan and
//!                                        report prepared (no data plane yet)
//!
//! The hybrid X25519 + ML-KEM-768 crypto suite is not wired into this binary
//! yet (it sits behind j-vpn's `CryptoSuite`/`HandshakeSuite` seams); `run`
//! refuses to claim a data plane without it, and the status file reports
//! `running: false` / `prepared: true`. The route plan, j-vpn framing and
//! replay window, TUN setup and status file are complete and tested.

use std::env;
use std::fs::File;
use std::io::{Read, Write};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::Command;

use jawnos_vpnd::config::{
	default_status_file, parse_peer_arg, route_commands, route_plan, DaemonConfig, PeerConfig,
};
use jawnos_vpnd::status::{write_status, DaemonStatus};
use jawnos_vpnd::transport::{PacketTransport, RelayTransport, UdpTransport};

enum CommandKind {
	Run,
	DryRun,
	RoutePlan,
	Status,
}

struct Cli {
	command: CommandKind,
	control_only: bool,
	config: DaemonConfig,
}

fn usage() -> &'static str {
	"usage: jawnos-vpnd [run [--control-only] | --dry-run | route-plan | status]\n  \
	 --tun NAME            interface name (default jawnos0)\n  \
	 --mtu N               interface MTU (default 1420)\n  \
	 --address IP/PREFIX   this machine's house VPN address\n  \
	 --listen HOST:PORT    bind the direct UDP socket\n  \
	 --peer ID=NAME=IP/PREFIX[,IP/PREFIX...][@HOST:PORT][!exit]\n  \
	 --exit ID             peer id that carries the default route\n  \
	 --relay HOST:PORT     Tunnel relay channel target (reports pending until job 00001315)\n  \
	 --status-file PATH    status JSON path (default $JAWNOS_VPND_STATUS or XDG state)\n"
}

fn parse_args(args: &[String]) -> Result<Cli, String> {
	let mut command = CommandKind::Run;
	let mut control_only = false;
	let mut cfg = DaemonConfig::default();
	let mut status_file_set = false;
	let mut i = 0;
	while i < args.len() {
		let arg = args[i].as_str();
		match arg {
			"--dry-run" => command = CommandKind::DryRun,
			"run" => command = CommandKind::Run,
			"route-plan" => command = CommandKind::RoutePlan,
			"status" => command = CommandKind::Status,
			"--control-only" => control_only = true,
			"-h" | "--help" => return Err(usage().to_string()),
			"--tun" | "--mtu" | "--address" | "--listen" | "--peer" | "--exit" | "--relay" | "--status-file" => {
				i += 1;
				let value = args.get(i).ok_or_else(|| format!("{arg} needs a value"))?;
				match arg {
					"--tun" => cfg.tun_name = value.clone(),
					"--mtu" => cfg.mtu = value.parse::<u16>().map_err(|_| "the MTU must be a number".to_string())?,
					"--address" => {
						let (ip, len) = jawnos_vpnd::config::parse_cidr(value)
							.map_err(|e| e.to_string())?;
						cfg.local_address = Some((ip, len));
					}
					"--listen" => {
						cfg.listen = Some(value.parse::<SocketAddr>().map_err(|_| "the listen address must be HOST:PORT".to_string())?)
					}
					"--peer" => {
						let peer = parse_peer_arg(value).map_err(|e| e.to_string())?;
						cfg.peers.push(peer);
					}
					"--exit" => {
						cfg.exit_peer = Some(jawnos_vpnd::config::parse_peer_id(value).map_err(|e| e.to_string())?);
					}
					"--relay" => cfg.relay = Some(value.clone()),
					"--status-file" => {
						cfg.status_file = PathBuf::from(value);
						status_file_set = true;
					}
					_ => return Err(usage().to_string()),
				}
			}
			other => return Err(format!("unknown argument {other}\n{}", usage())),
		}
		i += 1;
	}
	if !status_file_set {
		cfg.status_file = default_status_file();
	}
	Ok(Cli { command, control_only, config: cfg })
}

fn print_route_plan(cfg: &DaemonConfig) {
	for cmd in route_commands(cfg) {
		println!("{}", cmd.join(" "));
	}
}

fn prepared_status(cfg: &DaemonConfig, control_only: bool) -> DaemonStatus {
	let mut status = DaemonStatus::default();
	status.running = false;
	status.prepared = true;
	status.interface = cfg.tun_name.clone();
	status.mtu = cfg.mtu;
	status.listen = cfg.listen.map(|a| a.to_string()).unwrap_or_default();
	status.local_ip = cfg
		.local_address
		.map(|(ip, len)| format!("{ip}/{len}"))
		.unwrap_or_default();
	status.transport = if cfg.relay.is_some() {
		if control_only { "udp+relay".into() } else { "relay".into() }
	} else {
		"udp".into()
	};
	status.exit_node = route_plan(cfg)
		.iter()
		.find(|r| r.exit)
		.map(|r| r.peer.clone())
		.unwrap_or_default();
	status.crypto = "pending".into();
	status.peers = cfg
		.peers
		.iter()
		.map(|p: &PeerConfig| jawnos_vpnd::status::PeerStatus {
			peer_id: jawnos_vpnd::config::peer_id_hex(&p.peer_id),
			name: p.name.clone(),
			ip: p.vpn_ip.map(|ip| ip.to_string()).unwrap_or_default(),
			exit: p.exit,
			online: false,
			transport: p
				.endpoint
				.map(|e| e.to_string())
				.unwrap_or_else(|| status.transport.clone()),
		})
		.collect();
	status
}

fn run_control_only(cfg: &DaemonConfig) -> Result<(), String> {
	let tun_config = jawnos_vpnd::tun::TunConfig::new(cfg.tun_name.clone(), cfg.mtu)
		.map_err(|e| format!("the TUN configuration is not valid: {e}"))?;
	let device = jawnos_vpnd::tun::open(&tun_config)
		.map_err(|e| format!("the TUN device could not be opened: {e}"))?;
	for cmd in route_commands(cfg) {
		let out = Command::new(&cmd[0])
			.args(&cmd[1..])
			.output()
			.map_err(|e| format!("could not run ip: {e}"))?;
		if !out.status.success() {
			return Err(format!(
				"the route command failed: {} {}",
				cmd.join(" "),
				String::from_utf8_lossy(&out.stderr).trim()
			));
		}
	}
	if let Some(listen) = cfg.listen {
		let _udp = UdpTransport::bind(listen).map_err(|e| format!("the UDP socket could not bind: {e}"))?;
	}
	if cfg.relay.is_some() {
		let relay = RelayTransport::new(cfg.relay.clone());
		if !relay.available() {
			return Err("the Tunnel relay channel is not wired yet (job 00001315); use direct UDP for now".into());
		}
	}
	let status = prepared_status(cfg, true);
	write_status(&cfg.status_file, &status).map_err(|e| format!("the status file could not be written: {e}"))?;
	// Control-only loop: drain the TUN so it does not fill, but do not pretend
	// to carry peer traffic until the hybrid crypto suite is wired.
	let mut file: File = device.into_file();
	let mut buf = [0u8; 2048];
	let mut seen = 0u64;
	eprintln!(
		"jawnos-vpnd: TUN {} is up and the route plan is installed; the hybrid crypto suite is not wired in this slice, so packets are counted and dropped (control-only).",
		tun_config.name
	);
	loop {
		match file.read(&mut buf) {
			Ok(0) => break,
			Ok(n) => {
				seen += 1;
				if seen % 100 == 0 {
					eprintln!("jawnos-vpnd: control-only, dropped {seen} TUN packet(s)");
				}
				let _ = n;
			}
			Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
			Err(err) => return Err(format!("the TUN read failed: {err}")),
		}
	}
	Ok(())
}

fn main() {
	let args: Vec<String> = env::args().skip(1).collect();
	let cli = match parse_args(&args) {
		Ok(cli) => cli,
		Err(message) => {
			eprintln!("{message}");
			std::process::exit(2);
		}
	};
	match cli.command {
		CommandKind::Status => match jawnos_vpnd::status::read_status_text(&cli.config.status_file) {
			Ok(text) => {
				print!("{text}");
				if !text.ends_with('\n') {
					println!();
				}
			}
			Err(_) => print!("{}", jawnos_vpnd::status::not_running_json()),
		},
		CommandKind::RoutePlan => print_route_plan(&cli.config),
		CommandKind::DryRun => {
			print_route_plan(&cli.config);
			let status = prepared_status(&cli.config, cli.control_only);
			print!("{}", status.to_json());
		}
		CommandKind::Run => {
			if !cli.control_only {
				eprintln!(
					"jawnos-vpnd: the hybrid X25519 + ML-KEM-768 crypto suite is not wired into this slice yet; run with --control-only to bring the TUN and route plan up, or --dry-run to inspect the plan."
				);
				std::process::exit(1);
			}
			if let Err(message) = run_control_only(&cli.config) {
				eprintln!("jawnos-vpnd: {message}");
				std::process::exit(1);
			}
		}
	}
	let _ = std::io::stdout().flush();
}
