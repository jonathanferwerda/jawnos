//! Linux `/dev/net/tun` setup, with the interface name and MTU validated before
//! any syscall. The TUN is an L3 interface (IFF_TUN) without the packet-info
//! prefix (IFF_NO_PI), matching the house VPN's IP packet path in
//! `docs/home-vpn-engine.md` §8-§9.

use std::fs::{File, OpenOptions};
use std::io;

/// IFF_TUN: L3 tunnel device carrying IP packets.
pub const IFF_TUN: i16 = 0x0001;
/// IFF_NO_PI: no 4-byte packet-info header before each packet.
pub const IFF_NO_PI: i16 = 0x1000;
/// Linux `_IOW('T', 202, int)`: TUNSETIFF.
#[cfg(target_os = "linux")]
const TUNSETIFF: u64 = 0x4004_54ca;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TunConfig {
	pub name: String,
	pub mtu: u16,
}

impl TunConfig {
	pub fn new(name: impl Into<String>, mtu: u16) -> io::Result<Self> {
		let name = name.into();
		validate_name(&name)?;
		if !(1280..=9000).contains(&mtu) {
			return Err(io::Error::new(
				io::ErrorKind::InvalidInput,
				"the interface MTU must be between 1280 and 9000",
			));
		}
		Ok(TunConfig { name, mtu })
	}

	/// The 16-byte `ifr_name` field, NUL padded.
	pub fn ifr_name_bytes(&self) -> [u8; 16] {
		let mut out = [0u8; 16];
		let bytes = self.name.as_bytes();
		let n = bytes.len().min(15);
		out[..n].copy_from_slice(&bytes[..n]);
		out
	}

	/// The flags word: L3 TUN with no packet-info prefix.
	pub fn flags(&self) -> i16 {
		IFF_TUN | IFF_NO_PI
	}
}

fn validate_name(name: &str) -> io::Result<()> {
	let bytes = name.as_bytes();
	if bytes.is_empty() || bytes.len() > 15 {
		return Err(io::Error::new(
			io::ErrorKind::InvalidInput,
			"the interface name must be 1 to 15 characters",
		));
	}
	if !bytes.iter().all(|b| b.is_ascii_alphanumeric() || *b == b'_' || *b == b'-') {
		return Err(io::Error::new(
			io::ErrorKind::InvalidInput,
			"the interface name may hold letters, digits, _ and - only",
		));
	}
	Ok(())
}

/// An open TUN device. Reads and writes are whole IP packets.
pub struct TunDevice {
	file: File,
	config: TunConfig,
}

impl TunDevice {
	pub fn config(&self) -> &TunConfig {
		&self.config
	}

	pub fn file_mut(&mut self) -> &mut File {
		&mut self.file
	}

	pub fn into_file(self) -> File {
		self.file
	}
}

#[cfg(all(target_os = "linux", any(target_pointer_width = "64", target_arch = "arm")))]
pub fn open(config: &TunConfig) -> io::Result<TunDevice> {
	use std::ffi::c_void;
	use std::os::unix::io::AsRawFd;

	#[repr(C)]
	struct IfReq {
		ifr_name: [u8; 16],
		ifr_flags: i16,
		_pad: [u8; 22],
	}

	extern "C" {
		fn ioctl(fd: i32, request: u64, arg: *mut c_void) -> i32;
	}

	let file = OpenOptions::new().read(true).write(true).open("/dev/net/tun")?;
	let mut req = IfReq { ifr_name: config.ifr_name_bytes(), ifr_flags: config.flags(), _pad: [0u8; 22] };
	let rc = unsafe { ioctl(file.as_raw_fd(), TUNSETIFF, &mut req as *mut IfReq as *mut c_void) };
	if rc < 0 {
		return Err(io::Error::last_os_error());
	}
	// The kernel may rewrite the name field (it keeps the requested one when
	// free); keep the name it actually gave us.
	let end = req.ifr_name.iter().position(|b| *b == 0).unwrap_or(req.ifr_name.len());
	let actual = String::from_utf8_lossy(&req.ifr_name[..end]).to_string();
	let config = if actual.is_empty() || actual == config.name {
		config.clone()
	} else {
		TunConfig { name: actual, mtu: config.mtu }
	};
	Ok(TunDevice { file, config })
}

#[cfg(not(all(target_os = "linux", any(target_pointer_width = "64", target_arch = "arm"))))]
pub fn open(_config: &TunConfig) -> io::Result<TunDevice> {
	Err(io::Error::new(
		io::ErrorKind::Unsupported,
		"the Linux TUN daemon needs /dev/net/tun on a 64-bit Linux host",
	))
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn config_validates_name_and_mtu() {
		let cfg = TunConfig::new("jawnos0", 1420).unwrap();
		assert_eq!(cfg.flags(), IFF_TUN | IFF_NO_PI);
		let bytes = cfg.ifr_name_bytes();
		assert_eq!(&bytes[..7], b"jawnos0");
		assert_eq!(bytes[7], 0);
		assert!(TunConfig::new("", 1420).is_err());
		assert!(TunConfig::new("0123456789abcdef", 1420).is_err());
		assert!(TunConfig::new("bad name", 1420).is_err());
		assert!(TunConfig::new("jawnos0", 100).is_err());
		assert!(TunConfig::new("jawnos0", 9001).is_err());
	}

	#[test]
	fn open_is_honest_when_the_device_is_missing() {
		let cfg = TunConfig::new("jawnos_test", 1420).unwrap();
		// The suite has no /dev/net/tun access; opening must return an error,
		// never a fake device.
		if !std::path::Path::new("/dev/net/tun").exists() {
			assert!(open(&cfg).is_err());
		}
	}
}
