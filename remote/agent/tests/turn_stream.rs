#![cfg(not(windows))]
//! A mock TURN server over a byte stream drives the real client through the
//! long-term-credential handshake — Allocate (401 challenge, then
//! MESSAGE-INTEGRITY), CreatePermission, ChannelBind, Data/ChannelData framing
//! and Refresh — once over plain TCP (`turn:…?transport=tcp`) and once over TLS
//! (`turns:`) with a throwaway CA.
//!
//! The mock reads frames by the STUN/ChannelData length rules itself instead of
//! calling the client's `frame_length`, so a framing bug on one side fails the
//! test rather than agreeing with itself.

use std::collections::{HashMap, HashSet};
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, UdpSocket};
use tokio::time::timeout;

use remote_agent::turn::{
    self, ATTR_CHANNEL_NUMBER, ATTR_DATA, ATTR_ERROR_CODE, ATTR_LIFETIME, ATTR_MESSAGE_INTEGRITY,
    ATTR_NONCE, ATTR_REALM, ATTR_XOR_PEER_ADDRESS, ATTR_XOR_RELAYED_ADDRESS, CLASS_ERROR,
    CLASS_INDICATION, CLASS_REQUEST, CLASS_SUCCESS, METHOD_ALLOCATE, METHOD_CHANNEL_BIND,
    METHOD_CREATE_PERMISSION, METHOD_DATA, METHOD_REFRESH, METHOD_SEND, Message, TurnConfig,
    TurnTransport,
};

const USERNAME: &str = "jawnos-stream";
const REALM: &str = "jawnos.test";
const PASSWORD: &str = "not-a-real-secret";
const NONCE: &str = "abcdef0123456789";
const LIFETIME: u32 = 600;

/// The mock's view of one allocation.
#[derive(Default)]
struct State {
    permissions: HashSet<SocketAddr>,
    channels: HashMap<u16, SocketAddr>,
}

/// Read one TURN stream frame: a STUN message by its header length, or
/// ChannelData by its explicit length (padding is read and dropped).
async fn read_frame<R: AsyncRead + Unpin>(reader: &mut R) -> std::io::Result<Vec<u8>> {
    let mut head = [0u8; 4];
    reader.read_exact(&mut head).await?;
    let first = u16::from_be_bytes([head[0], head[1]]);
    let length = u16::from_be_bytes([head[2], head[3]]) as usize;
    if (0x4000..=0x7FFF).contains(&first) {
        let mut frame = vec![0u8; 4 + ((length + 3) & !3)];
        frame[..4].copy_from_slice(&head);
        reader.read_exact(&mut frame[4..]).await?;
        frame.truncate(4 + length);
        Ok(frame)
    } else {
        let mut frame = vec![0u8; 20 + length];
        frame[..4].copy_from_slice(&head);
        reader.read_exact(&mut frame[4..]).await?;
        Ok(frame)
    }
}

async fn write_frame<W: AsyncWrite + Unpin>(writer: &mut W, frame: &[u8]) -> std::io::Result<()> {
    writer.write_all(frame).await?;
    writer.flush().await
}

fn error_code(code: u16) -> Vec<u8> {
    vec![0, 0, (code / 100) as u8, (code % 100) as u8]
}

fn response(request: &Message, class: u16, attrs: Vec<(u16, Vec<u8>)>) -> Vec<u8> {
    Message {
        method: request.method,
        class,
        transaction: request.transaction,
        attrs,
    }
    .encode(None)
}

/// Serve one accepted connection until it closes.
async fn run_connection<S>(
    mut stream: S,
    relay: Arc<UdpSocket>,
    relay_addr: SocketAddr,
) -> std::io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let mut state = State::default();
    loop {
        let frame = match read_frame(&mut stream).await {
            Ok(frame) => frame,
            Err(_) => return Ok(()),
        };

        // A ChannelData frame from the client is relayed to the peer as-is.
        if let Some((channel, payload)) = turn::decode_channel_data(&frame) {
            if let Some(peer) = state.channels.get(&channel).copied() {
                let _ = relay.send_to(payload, peer).await;
            }
            continue;
        }

        let Ok(message) = Message::parse(&frame) else {
            continue;
        };

        match (message.method, message.class) {
            (METHOD_ALLOCATE, CLASS_REQUEST) => {
                if message.attr(ATTR_MESSAGE_INTEGRITY).is_none() {
                    let attrs = vec![
                        (ATTR_ERROR_CODE, error_code(401)),
                        (ATTR_REALM, REALM.as_bytes().to_vec()),
                        (ATTR_NONCE, NONCE.as_bytes().to_vec()),
                    ];
                    write_frame(&mut stream, &response(&message, CLASS_ERROR, attrs)).await?;
                    continue;
                }
                if !turn::verify_integrity(&frame, USERNAME, REALM, PASSWORD) {
                    continue;
                }
                let attrs = vec![
                    (
                        ATTR_XOR_RELAYED_ADDRESS,
                        turn::encode_xor_address(relay_addr, &message.transaction),
                    ),
                    (ATTR_LIFETIME, LIFETIME.to_be_bytes().to_vec()),
                ];
                write_frame(&mut stream, &response(&message, CLASS_SUCCESS, attrs)).await?;
            }
            (METHOD_CREATE_PERMISSION, CLASS_REQUEST) => {
                if !turn::verify_integrity(&frame, USERNAME, REALM, PASSWORD) {
                    continue;
                }
                if let Some(peer) = message.xor_address(ATTR_XOR_PEER_ADDRESS) {
                    state.permissions.insert(peer);
                }
                write_frame(&mut stream, &response(&message, CLASS_SUCCESS, Vec::new())).await?;
                // A Data indication between this response and the next request:
                // the client must buffer it while its ChannelBind is in flight.
                if let Some(peer) = state.permissions.iter().next().copied() {
                    let transaction = [7u8; 12];
                    let attrs = vec![
                        (
                            ATTR_XOR_PEER_ADDRESS,
                            turn::encode_xor_address(peer, &transaction),
                        ),
                        (ATTR_DATA, b"data-in".to_vec()),
                    ];
                    let indication = Message {
                        method: METHOD_DATA,
                        class: CLASS_INDICATION,
                        transaction,
                        attrs,
                    }
                    .encode(None);
                    write_frame(&mut stream, &indication).await?;
                }
            }
            (METHOD_CHANNEL_BIND, CLASS_REQUEST) => {
                if !turn::verify_integrity(&frame, USERNAME, REALM, PASSWORD) {
                    continue;
                }
                let channel = message
                    .attr_u32(ATTR_CHANNEL_NUMBER)
                    .map(|word| (word >> 16) as u16);
                if let (Some(channel), Some(peer)) =
                    (channel, message.xor_address(ATTR_XOR_PEER_ADDRESS))
                {
                    state.channels.insert(channel, peer);
                }
                write_frame(&mut stream, &response(&message, CLASS_SUCCESS, Vec::new())).await?;
                // Peer -> client over the stream, as ChannelData with its length.
                if let Some(channel) = channel {
                    write_frame(
                        &mut stream,
                        &turn::encode_channel_data(channel, b"channel-in"),
                    )
                    .await?;
                }
            }
            (METHOD_REFRESH, CLASS_REQUEST) => {
                if !turn::verify_integrity(&frame, USERNAME, REALM, PASSWORD) {
                    continue;
                }
                let attrs = vec![(ATTR_LIFETIME, LIFETIME.to_be_bytes().to_vec())];
                write_frame(&mut stream, &response(&message, CLASS_SUCCESS, attrs)).await?;
            }
            (METHOD_SEND, CLASS_INDICATION) => {
                if let (Some(peer), Some(data)) = (
                    message.xor_address(ATTR_XOR_PEER_ADDRESS),
                    message.attr(ATTR_DATA),
                ) {
                    let _ = relay.send_to(data, peer).await;
                }
            }
            _ => {}
        }
    }
}

#[tokio::test]
async fn tcp_stream_allocates_and_carries_channel_data() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("server bind");
    let server_addr = listener.local_addr().expect("server address");
    let relay = Arc::new(UdpSocket::bind("127.0.0.1:0").await.expect("relay bind"));
    let relay_addr = relay.local_addr().expect("relay address");
    let task = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.expect("accept");
        let _ = run_connection(stream, relay, relay_addr).await;
    });

    let mut config = TurnConfig::new(server_addr, USERNAME, PASSWORD);
    config.transport = TurnTransport::Tcp;
    let mut client = timeout(
        Duration::from_secs(5),
        turn::TurnClient::allocate(&config, "127.0.0.1:0".parse().expect("bind")),
    )
    .await
    .expect("allocate timed out")
    .expect("allocate");
    assert_eq!(client.transport(), TurnTransport::Tcp);
    assert_eq!(client.relay_addr(), relay_addr);

    let peer = UdpSocket::bind("127.0.0.1:0").await.expect("peer bind");
    let peer_addr = peer.local_addr().expect("peer address");
    timeout(Duration::from_secs(5), client.ensure_peer(peer_addr))
        .await
        .expect("permission timed out")
        .expect("permission");

    // The Data indication the server wrote between the permission and the bind
    // response was buffered, not lost.
    let queued = client.take_pending();
    assert_eq!(queued.len(), 1);
    let (from, payload) = client.parse_incoming(&queued[0]).expect("data indication");
    assert_eq!(from, peer_addr);
    assert_eq!(payload, b"data-in");

    // ChannelData queued right after the bind response.
    let mut frame = Vec::new();
    timeout(Duration::from_secs(2), client.recv_message(&mut frame))
        .await
        .expect("channel receive timed out")
        .expect("channel receive");
    let (from, payload) = client.parse_incoming(&frame).expect("channel data");
    assert_eq!(from, peer_addr);
    assert_eq!(payload, b"channel-in");

    // Client -> relay -> peer over the same stream.
    client.relay(peer_addr, b"out").await.expect("relay");
    let mut buf = [0u8; 64];
    let (length, _) = timeout(Duration::from_secs(2), peer.recv_from(&mut buf))
        .await
        .expect("peer receive timed out")
        .expect("peer receive");
    assert_eq!(&buf[..length], b"out");

    timeout(Duration::from_secs(5), client.refresh())
        .await
        .expect("refresh timed out")
        .expect("refresh");
    task.abort();
}

/// A throwaway CA and a `localhost` leaf, as PEM, for the TLS tests. The leaf
/// DER is returned so a test can pin it.
fn test_identity() -> (native_tls::Identity, String, Vec<u8>) {
    let ca_key = rcgen::KeyPair::generate().expect("ca key");
    let mut ca_params = rcgen::CertificateParams::new(Vec::<String>::new()).expect("ca params");
    ca_params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    // A named CA keeps the leaf's issuer distinct from its own subject; an
    // all-empty DN lets OpenSSL mistake the leaf for a self-signed one.
    ca_params
        .distinguished_name
        .push(rcgen::DnType::CommonName, "JawnOS TURN test CA");
    ca_params.key_usages = vec![
        rcgen::KeyUsagePurpose::DigitalSignature,
        rcgen::KeyUsagePurpose::KeyCertSign,
    ];
    ca_params.not_before = rcgen::date_time_ymd(2020, 1, 1);
    ca_params.not_after = rcgen::date_time_ymd(2100, 1, 1);
    let ca = ca_params.self_signed(&ca_key).expect("ca cert");

    let leaf_key = rcgen::KeyPair::generate().expect("leaf key");
    let mut leaf_params =
        rcgen::CertificateParams::new(vec!["localhost".to_string()]).expect("leaf params");
    leaf_params
        .distinguished_name
        .push(rcgen::DnType::CommonName, "localhost");
    leaf_params.not_before = rcgen::date_time_ymd(2020, 1, 1);
    leaf_params.not_after = rcgen::date_time_ymd(2100, 1, 1);
    leaf_params.extended_key_usages = vec![rcgen::ExtendedKeyUsagePurpose::ServerAuth];
    let issuer = rcgen::Issuer::from_params(&ca_params, &ca_key);
    let leaf = leaf_params
        .signed_by(&leaf_key, &issuer)
        .expect("leaf cert");

    let identity = native_tls::Identity::from_pkcs8(
        leaf.pem().as_bytes(),
        leaf_key.serialize_pem().as_bytes(),
    )
    .expect("identity");
    (identity, ca.pem(), leaf.der().as_ref().to_vec())
}

async fn mock_tls(identity: native_tls::Identity) -> (SocketAddr, tokio::task::JoinHandle<()>) {
    let acceptor = tokio_native_tls::TlsAcceptor::from(
        native_tls::TlsAcceptor::new(identity).expect("tls acceptor"),
    );
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("server bind");
    let server_addr = listener.local_addr().expect("server address");
    let relay = Arc::new(UdpSocket::bind("127.0.0.1:0").await.expect("relay bind"));
    let relay_addr = relay.local_addr().expect("relay address");
    let task = tokio::spawn(async move {
        let Ok((tcp, _)) = listener.accept().await else {
            return;
        };
        let Ok(stream) = acceptor.accept(tcp).await else {
            return;
        };
        let _ = run_connection(stream, relay, relay_addr).await;
    });
    (server_addr, task)
}

#[tokio::test]
async fn tls_stream_allocates_with_a_configured_ca() {
    let (identity, ca_pem, _leaf_der) = test_identity();
    let (server_addr, task) = mock_tls(identity).await;

    let mut config = TurnConfig::new(server_addr, USERNAME, PASSWORD);
    config.transport = TurnTransport::Tls;
    config.server_name = Some("localhost".to_string());
    config.tls_roots = vec![ca_pem.into_bytes()];

    let mut client = timeout(
        Duration::from_secs(5),
        turn::TurnClient::allocate(&config, "127.0.0.1:0".parse().expect("bind")),
    )
    .await
    .expect("allocate timed out")
    .expect("allocate");
    assert_eq!(client.transport(), TurnTransport::Tls);

    let peer = UdpSocket::bind("127.0.0.1:0").await.expect("peer bind");
    let peer_addr = peer.local_addr().expect("peer address");
    timeout(Duration::from_secs(5), client.ensure_peer(peer_addr))
        .await
        .expect("permission timed out")
        .expect("permission");

    client.relay(peer_addr, b"tls-out").await.expect("relay");
    let mut buf = [0u8; 64];
    let (length, _) = timeout(Duration::from_secs(2), peer.recv_from(&mut buf))
        .await
        .expect("peer receive timed out")
        .expect("peer receive");
    assert_eq!(&buf[..length], b"tls-out");
    task.abort();
}

#[tokio::test]
async fn an_untrusted_tls_certificate_fails_without_naming_the_credential() {
    let (identity, _ca_pem, _leaf_der) = test_identity();
    let (server_addr, task) = mock_tls(identity).await;

    let mut config = TurnConfig::new(server_addr, USERNAME, PASSWORD);
    config.transport = TurnTransport::Tls;
    config.server_name = Some("localhost".to_string());
    // No trust anchor and not insecure: the throwaway CA must be rejected.

    let error =
        match turn::TurnClient::allocate(&config, "127.0.0.1:0".parse().expect("bind")).await {
            Ok(_) => panic!("an untrusted certificate must fail"),
            Err(error) => error,
        };
    let text = error.to_string();
    assert!(!text.contains(PASSWORD), "{text}");
    assert!(!text.contains(USERNAME), "{text}");
    assert!(text.contains("TLS"), "{text}");
    task.abort();
}

#[tokio::test]
async fn a_matching_tls_pin_allocates_over_tls() {
    let (identity, ca_pem, leaf_der) = test_identity();
    let pin = turn::cert_pin(&leaf_der);
    let (server_addr, task) = mock_tls(identity).await;

    let mut config = TurnConfig::new(server_addr, USERNAME, PASSWORD);
    config.transport = TurnTransport::Tls;
    config.server_name = Some("localhost".to_string());
    config.tls_roots = vec![ca_pem.into_bytes()];
    config.tls_pin = Some(pin);

    let client = timeout(
        Duration::from_secs(5),
        turn::TurnClient::allocate(&config, "127.0.0.1:0".parse().expect("bind")),
    )
    .await
    .expect("allocate timed out")
    .expect("a matching pin allocates");
    assert_eq!(client.transport(), TurnTransport::Tls);
    task.abort();
}

#[tokio::test]
async fn a_wrong_tls_pin_fails_without_naming_the_credential() {
    let (identity, ca_pem, _leaf_der) = test_identity();
    let (server_addr, task) = mock_tls(identity).await;

    let mut config = TurnConfig::new(server_addr, USERNAME, PASSWORD);
    config.transport = TurnTransport::Tls;
    config.server_name = Some("localhost".to_string());
    config.tls_roots = vec![ca_pem.into_bytes()];
    config.tls_pin = Some([0x5A; 32]);

    let error =
        match turn::TurnClient::allocate(&config, "127.0.0.1:0".parse().expect("bind")).await {
            Ok(_) => panic!("a wrong certificate pin must fail"),
            Err(error) => error,
        };
    let text = error.to_string();
    assert!(text.contains("pin mismatch"), "{text}");
    assert!(!text.contains(PASSWORD), "{text}");
    assert!(!text.contains(USERNAME), "{text}");
    task.abort();
}
