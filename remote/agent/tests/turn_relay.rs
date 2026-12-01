#![cfg(not(windows))]
//! A mock TURN server drives the real client through the long-term-credential
//! handshake: Allocate (401 challenge, then MESSAGE-INTEGRITY), CreatePermission,
//! ChannelBind, Send/Data and ChannelData. The second test checks that the
//! agent's `answer` includes the relayed candidate in its SDP.
//!
//! The mock verifies MESSAGE-INTEGRITY with its own copy of the long-term key,
//! so a broken encoder or key derivation fails the test rather than passing
//! silently.

use std::collections::{HashMap, HashSet};
use std::net::SocketAddr;
use std::time::{Duration, Instant};

use str0m::{Candidate, Rtc};
use tokio::net::UdpSocket;
use tokio::time::timeout;

use remote_agent::turn::{
    self, ATTR_CHANNEL_NUMBER, ATTR_DATA, ATTR_ERROR_CODE, ATTR_LIFETIME, ATTR_MESSAGE_INTEGRITY,
    ATTR_NONCE, ATTR_REALM, ATTR_XOR_PEER_ADDRESS, ATTR_XOR_RELAYED_ADDRESS, CLASS_ERROR,
    CLASS_INDICATION, CLASS_REQUEST, CLASS_SUCCESS, METHOD_ALLOCATE, METHOD_CHANNEL_BIND,
    METHOD_CREATE_PERMISSION, METHOD_DATA, METHOD_REFRESH, METHOD_SEND, Message,
};
use remote_agent::webrtc::{self, CHANNEL_LABEL, IceServer};

const USERNAME: &str = "jawnos-test";
const REALM: &str = "jawnos.test";
const PASSWORD: &str = "not-a-real-secret";
const NONCE: &str = "0123456789abcdef";
const LIFETIME: u32 = 600;

struct RelayState {
    client: Option<SocketAddr>,
    permissions: HashSet<SocketAddr>,
    channels: HashMap<u16, SocketAddr>,
    peers: HashMap<SocketAddr, u16>,
}

impl RelayState {
    fn new() -> Self {
        RelayState {
            client: None,
            permissions: HashSet::new(),
            channels: HashMap::new(),
            peers: HashMap::new(),
        }
    }
}

/// Bind a mock TURN server and its relay socket. Returns the server address, the
/// relay address and the task handle.
async fn mock_turn() -> (SocketAddr, SocketAddr, tokio::task::JoinHandle<()>) {
    let server = UdpSocket::bind("127.0.0.1:0").await.expect("server bind");
    let relay = UdpSocket::bind("127.0.0.1:0").await.expect("relay bind");
    let server_addr = server.local_addr().expect("server address");
    let relay_addr = relay.local_addr().expect("relay address");
    let task = tokio::spawn(run_mock(server, relay));
    (server_addr, relay_addr, task)
}

async fn run_mock(server: UdpSocket, relay: UdpSocket) {
    let mut state = RelayState::new();
    let mut buf = vec![0u8; 2048];
    let mut relay_buf = vec![0u8; 2048];
    loop {
        tokio::select! {
            received = server.recv_from(&mut buf) => {
                let Ok((length, from)) = received else { return; };
                let datagram = &buf[..length];
                if let Some((channel, payload)) = turn::decode_channel_data(datagram) {
                    if let Some(peer) = state.channels.get(&channel).copied() {
                        let _ = relay.send_to(payload, peer).await;
                    }
                    continue;
                }
                let Ok(message) = Message::parse(datagram) else { continue; };
                handle_request(&server, &relay, &mut state, from, datagram, &message).await;
            }
            received = relay.recv_from(&mut relay_buf) => {
                let Ok((length, peer)) = received else { return; };
                let payload = &relay_buf[..length];
                let Some(client) = state.client else { continue; };
                if !state.permissions.contains(&peer) {
                    continue;
                }
                match state.peers.get(&peer).copied() {
                    Some(channel) => {
                        let datagram = turn::encode_channel_data(channel, payload);
                        let _ = server.send_to(&datagram, client).await;
                    }
                    None => {
                        let transaction = [0u8; 12];
                        let attrs = vec![
                            (
                                ATTR_XOR_PEER_ADDRESS,
                                turn::encode_xor_address(peer, &transaction),
                            ),
                            (ATTR_DATA, payload.to_vec()),
                        ];
                        let message = Message {
                            method: METHOD_DATA,
                            class: CLASS_INDICATION,
                            transaction,
                            attrs,
                        };
                        let _ = server.send_to(&message.encode(None), client).await;
                    }
                }
            }
        }
    }
}

async fn handle_request(
    server: &UdpSocket,
    relay: &UdpSocket,
    state: &mut RelayState,
    from: SocketAddr,
    datagram: &[u8],
    message: &Message,
) {
    match (message.method, message.class) {
        (METHOD_ALLOCATE, CLASS_REQUEST) => {
            state.client = Some(from);
            if message.attr(ATTR_MESSAGE_INTEGRITY).is_none() {
                let attrs = vec![
                    (ATTR_ERROR_CODE, error_code(401)),
                    (ATTR_REALM, REALM.as_bytes().to_vec()),
                    (ATTR_NONCE, NONCE.as_bytes().to_vec()),
                ];
                respond(server, from, message, CLASS_ERROR, attrs).await;
                return;
            }
            if !turn::verify_integrity(datagram, USERNAME, REALM, PASSWORD) {
                return;
            }
            let attrs = vec![
                (
                    ATTR_XOR_RELAYED_ADDRESS,
                    turn::encode_xor_address(
                        relay.local_addr().expect("relay address"),
                        &message.transaction,
                    ),
                ),
                (ATTR_LIFETIME, LIFETIME.to_be_bytes().to_vec()),
            ];
            respond(server, from, message, CLASS_SUCCESS, attrs).await;
        }
        (METHOD_CREATE_PERMISSION, CLASS_REQUEST) => {
            if !turn::verify_integrity(datagram, USERNAME, REALM, PASSWORD) {
                return;
            }
            if let Some(peer) = message.xor_address(ATTR_XOR_PEER_ADDRESS) {
                state.permissions.insert(peer);
            }
            respond(server, from, message, CLASS_SUCCESS, Vec::new()).await;
        }
        (METHOD_CHANNEL_BIND, CLASS_REQUEST) => {
            if !turn::verify_integrity(datagram, USERNAME, REALM, PASSWORD) {
                return;
            }
            let channel = message
                .attr_u32(ATTR_CHANNEL_NUMBER)
                .map(|word| (word >> 16) as u16);
            if let (Some(channel), Some(peer)) =
                (channel, message.xor_address(ATTR_XOR_PEER_ADDRESS))
            {
                state.channels.insert(channel, peer);
                state.peers.insert(peer, channel);
            }
            respond(server, from, message, CLASS_SUCCESS, Vec::new()).await;
        }
        (METHOD_REFRESH, CLASS_REQUEST) => {
            if !turn::verify_integrity(datagram, USERNAME, REALM, PASSWORD) {
                return;
            }
            let attrs = vec![(ATTR_LIFETIME, LIFETIME.to_be_bytes().to_vec())];
            respond(server, from, message, CLASS_SUCCESS, attrs).await;
        }
        (METHOD_SEND, CLASS_INDICATION) => {
            let peer = message.xor_address(ATTR_XOR_PEER_ADDRESS);
            let data = message.attr(ATTR_DATA);
            if let (Some(peer), Some(data)) = (peer, data) {
                let _ = relay.send_to(data, peer).await;
            }
        }
        _ => {}
    }
}

async fn respond(
    server: &UdpSocket,
    to: SocketAddr,
    request: &Message,
    class: u16,
    attrs: Vec<(u16, Vec<u8>)>,
) {
    let message = Message {
        method: request.method,
        class,
        transaction: request.transaction,
        attrs,
    };
    let _ = server.send_to(&message.encode(None), to).await;
}

fn error_code(code: u16) -> Vec<u8> {
    vec![0, 0, (code / 100) as u8, (code % 100) as u8]
}

#[tokio::test]
async fn allocate_permissions_channels_and_relayed_datagrams() {
    let (server_addr, relay_addr, mock) = mock_turn().await;

    let config = turn::TurnConfig {
        server: server_addr,
        username: USERNAME.to_string(),
        credential: PASSWORD.to_string(),
    };
    let mut client = turn::TurnClient::allocate(&config, "127.0.0.1:0".parse().expect("bind"))
        .await
        .expect("allocate");
    assert_eq!(client.relay_addr(), relay_addr);

    let peer = UdpSocket::bind("127.0.0.1:0").await.expect("peer bind");
    let peer_addr = peer.local_addr().expect("peer address");
    let mut buf = [0u8; 64];

    // Create the permission and channel first; the mock only forwards a
    // permitted peer.
    client.ensure_peer(peer_addr).await.expect("permission");

    // Peer -> relay -> client: with a channel bound this is ChannelData.
    peer.send_to(b"incoming", relay_addr)
        .await
        .expect("peer send");
    let (length, _) = timeout(Duration::from_secs(2), client.socket().recv_from(&mut buf))
        .await
        .expect("client receive")
        .expect("client receive");
    let (from, payload) = client
        .parse_incoming(&buf[..length])
        .expect("peer datagram");
    assert_eq!(from, peer_addr);
    assert_eq!(payload, b"incoming");

    // Client -> relay -> peer: ChannelData after the bind.
    client.relay(peer_addr, b"channel").await.expect("relay");
    let (length, _) = timeout(Duration::from_secs(2), peer.recv_from(&mut buf))
        .await
        .expect("peer receive")
        .expect("peer receive");
    assert_eq!(&buf[..length], b"channel");

    client.refresh().await.expect("refresh");
    mock.abort();
}

#[tokio::test]
async fn a_send_indication_is_relayed_before_a_channel_exists() {
    let (server_addr, relay_addr, mock) = mock_turn().await;
    let config = turn::TurnConfig {
        server: server_addr,
        username: USERNAME.to_string(),
        credential: PASSWORD.to_string(),
    };
    let client = turn::TurnClient::allocate(&config, "127.0.0.1:0".parse().expect("bind"))
        .await
        .expect("allocate");

    let peer = UdpSocket::bind("127.0.0.1:0").await.expect("peer bind");
    let peer_addr = peer.local_addr().expect("peer address");
    let mut buf = [0u8; 64];

    // No channel yet, so this is a Send indication. The mock relays it even
    // though no permission exists; framing is what this test checks.
    client.relay(peer_addr, b"indication").await.expect("relay");
    let (length, _) = timeout(Duration::from_secs(2), peer.recv_from(&mut buf))
        .await
        .expect("peer receive")
        .expect("peer receive");
    assert_eq!(&buf[..length], b"indication");

    // The relay address is the one the agent would advertise.
    assert!(relay_addr.ip().is_loopback());
    mock.abort();
}

#[tokio::test]
async fn the_answer_advertises_the_relayed_candidate() {
    let (server_addr, relay_addr, mock) = mock_turn().await;

    let viewer_socket = UdpSocket::bind("127.0.0.1:0").await.expect("viewer bind");
    let viewer_local = viewer_socket.local_addr().expect("viewer address");
    let mut viewer = Rtc::new(Instant::now());
    viewer.add_local_candidate(Candidate::host(viewer_local, "udp").expect("candidate"));
    let mut change = viewer.sdp_api();
    change.add_channel(CHANNEL_LABEL.to_string());
    let (offer, _pending) = change.apply().expect("offer");

    let servers = vec![IceServer {
        urls: vec![format!("turn:{server_addr}")],
        username: Some(USERNAME.to_string()),
        credential: Some(PASSWORD.to_string()),
    }];
    let (_session, answer_sdp) = webrtc::answer(
        &offer.to_sdp_string(),
        &servers,
        Some("127.0.0.1:0".parse().expect("agent bind")),
    )
    .await
    .expect("answer");

    assert!(answer_sdp.contains("typ relay"), "{answer_sdp}");
    assert!(
        answer_sdp.contains(&format!(
            "{} {} typ relay",
            relay_addr.ip(),
            relay_addr.port()
        )),
        "{answer_sdp}"
    );
    mock.abort();
}
