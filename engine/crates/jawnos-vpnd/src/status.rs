//! The daemon's status surface and its atomic JSON file.
//!
//! `scripts/jawnos_network.pl` reads this file for the Network app's House VPN
//! card (`vpn_status`). The JSON is hand-rendered with no dependency; every
//! string is escaped, and only the documented fields are written so a peer key
//! or secret can never leak into the status file. `present: true` says the
//! daemon wrote the file; `running` is true only when the data plane is up and
//! carrying packets (a control-only start reports `prepared: true`, not
//! `running`).

use std::fs;
use std::io;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PeerStatus {
	pub peer_id: String,
	pub name: String,
	pub ip: String,
	pub exit: bool,
	pub online: bool,
	pub transport: String,
}

impl Default for PeerStatus {
	fn default() -> Self {
		PeerStatus {
			peer_id: String::new(),
			name: String::new(),
			ip: String::new(),
			exit: false,
			online: false,
			transport: "udp".into(),
		}
	}
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DaemonStatus {
	pub running: bool,
	pub prepared: bool,
	pub interface: String,
	pub mtu: u16,
	pub listen: String,
	pub local_ip: String,
	pub transport: String,
	pub exit_node: String,
	pub crypto: String,
	pub peers: Vec<PeerStatus>,
	pub updated_at: u64,
}

impl Default for DaemonStatus {
	fn default() -> Self {
		DaemonStatus {
			running: false,
			prepared: false,
			interface: "jawnos0".into(),
			mtu: 1420,
			listen: String::new(),
			local_ip: String::new(),
			transport: "udp".into(),
			exit_node: String::new(),
			crypto: "pending".into(),
			peers: Vec::new(),
			updated_at: now_ms(),
		}
	}
}

pub fn now_ms() -> u64 {
	SystemTime::now()
		.duration_since(UNIX_EPOCH)
		.map(|d| d.as_millis() as u64)
		.unwrap_or(0)
}

fn json_escape(text: &str) -> String {
	let mut out = String::with_capacity(text.len());
	for ch in text.chars() {
		match ch {
			'"' => out.push_str("\\\""),
			'\\' => out.push_str("\\\\"),
			'\n' => out.push_str("\\n"),
			'\r' => out.push_str("\\r"),
			'\t' => out.push_str("\\t"),
			c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
			c => out.push(c),
		}
	}
	out
}

impl DaemonStatus {
	/// One JSON object with stable keys for the Network card and tests.
	pub fn to_json(&self) -> String {
		let peers: Vec<String> = self
			.peers
			.iter()
			.map(|p| {
				format!(
					"{{\"peer_id\":\"{}\",\"name\":\"{}\",\"ip\":\"{}\",\"exit\":{},\"online\":{},\"transport\":\"{}\"}}",
					json_escape(&p.peer_id),
					json_escape(&p.name),
					json_escape(&p.ip),
					p.exit,
					p.online,
					json_escape(&p.transport),
				)
			})
			.collect();
		format!(
			"{{\"present\":true,\"running\":{},\"prepared\":{},\"interface\":\"{}\",\"mtu\":{},\"listen\":\"{}\",\"local_ip\":\"{}\",\"transport\":\"{}\",\"exit_node\":\"{}\",\"crypto\":\"{}\",\"peers\":[{}],\"updated_at\":{}}}\n",
			self.running,
			self.prepared,
			json_escape(&self.interface),
			self.mtu,
			json_escape(&self.listen),
			json_escape(&self.local_ip),
			json_escape(&self.transport),
			json_escape(&self.exit_node),
			json_escape(&self.crypto),
			peers.join(","),
			self.updated_at,
		)
	}
}

/// The answer when no daemon status file exists yet.
pub fn not_running_json() -> &'static str {
	"{\"present\":false,\"running\":false}\n"
}

/// Write the status atomically: a sibling temp file then a rename, so a reader
/// never sees half a JSON object.
pub fn write_status(path: &Path, status: &DaemonStatus) -> io::Result<()> {
	if let Some(dir) = path.parent() {
		if !dir.as_os_str().is_empty() {
			fs::create_dir_all(dir)?;
		}
	}
	let tmp = path.with_extension(format!("json.tmp.{}", std::process::id()));
	fs::write(&tmp, status.to_json())?;
	fs::rename(&tmp, path)
}

/// Read the raw status text; the Network script validates the JSON shape.
pub fn read_status_text(path: &Path) -> io::Result<String> {
	fs::read_to_string(path)
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::path::PathBuf;

	fn temp_file(tag: &str) -> PathBuf {
		let mut path = std::env::temp_dir();
		path.push(format!("jawnos-vpnd-test-{}-{}-{}.json", tag, std::process::id(), now_ms()));
		path
	}

	#[test]
	fn status_json_carries_the_card_fields_and_escapes() {
		let mut status = DaemonStatus::default();
		status.running = true;
		status.interface = "jawnos0".into();
		status.exit_node = "ks5".into();
		status.crypto = "hybrid".into();
		status.peers.push(PeerStatus {
			peer_id: "ab".repeat(32),
			name: "lap\"top".into(),
			ip: "10.77.0.2".into(),
			exit: false,
			online: true,
			transport: "udp".into(),
		});
		let json = status.to_json();
		assert!(json.starts_with("{\"present\":true,\"running\":true"));
		assert!(json.contains("\"interface\":\"jawnos0\""));
		assert!(json.contains("\"exit_node\":\"ks5\""));
		assert!(json.contains("lap\\\"top"));
		assert!(json.contains("\"peers\":[{"));
		assert!(json.trim_end().ends_with('}'));
	}

	#[test]
	fn status_file_is_written_atomically() {
		let path = temp_file("atomic");
		let mut status = DaemonStatus::default();
		status.prepared = true;
		status.interface = "jawnos9".into();
		write_status(&path, &status).unwrap();
		let text = read_status_text(&path).unwrap();
		assert!(text.contains("\"prepared\":true"));
		assert!(text.contains("jawnos9"));
		// A second write replaces the first cleanly and leaves no temp sibling.
		status.running = true;
		write_status(&path, &status).unwrap();
		let text = read_status_text(&path).unwrap();
		assert!(text.contains("\"running\":true"));
		let base = path.file_name().unwrap().to_string_lossy().to_string();
		let leftovers: Vec<_> = fs::read_dir(path.parent().unwrap())
			.unwrap()
			.filter_map(|e| e.ok())
			.filter(|e| {
				let name = e.file_name().to_string_lossy().to_string();
				name.starts_with(&base) && name.contains(".tmp.")
			})
			.collect();
		assert!(leftovers.is_empty());
		let _ = fs::remove_file(&path);
	}

	#[test]
	fn not_running_is_honest() {
		let json = not_running_json();
		assert!(json.contains("\"present\":false"));
		assert!(json.contains("\"running\":false"));
	}
}
