//! The JawnOS house VPN user-space daemon.
//!
//! This crate is the working client beside the J kernel interface
//! (`docs/home-vpn-engine.md` §9): a Linux `/dev/net/tun` daemon that speaks the
//! `j-vpn` protocol from `kernel/crates/j-vpn` and reports into the Network app
//! through `scripts/jawnos_network.pl vpn_status`. It owns no cipher: AEAD and
//! the hybrid handshake sit behind `j-vpn`'s `CryptoSuite` / `HandshakeSuite`
//! traits, and the transport sits behind [`transport::PacketTransport`] so the
//! direct UDP path and the Tunnel relay channel (job 00001315) share one seam.
//! Tailscale stays installed and the parity gate in `docs/tailnet-parity.md`
//! decides when it is retired.

pub mod config;
pub mod proto;
pub mod status;
pub mod transport;
pub mod tun;

/// The one algorithm id this daemon's framing expects until the hybrid suite
/// lands: the data header's cipher id is carried and authenticated, never chosen
/// ad hoc here (see `docs/crypto-profile.md`).
pub const DEFAULT_CIPHER_ALG: u8 = j_vpn::ALG_AES256_GCM;
