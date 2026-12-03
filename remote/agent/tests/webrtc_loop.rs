#![cfg(not(windows))]
//! Two str0m endpoints over loopback UDP: a viewer offers an `application` /
//! `webrtc-datachannel` m-line and opens `jawnos-remote`; the agent answers and
//! sends one chunked JSON message and one multi-chunk picture. The viewer
//! reassembles both with the production `JRC1` codec.
//!
//! The Windows build is excluded on purpose: running it here would inject real
//! input on the host.

use std::time::{Duration, Instant};

use str0m::change::SdpAnswer;
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, Input, Output, Rtc};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;

use remote_agent::chunk::{Kind, MAX_CHUNK_PAYLOAD, Reassembler};
use remote_agent::protocol::{FRAME_MAGIC, build_frame};
use remote_agent::webrtc::{self, CHANNEL_LABEL, Command, SessionEvent, TurnOptions};

const JSON_MESSAGE: &[u8] = br#"{"type":"hello","version":1}"#;

#[tokio::test]
async fn chunked_json_and_picture_cross_the_data_channel() {
    let viewer_socket = UdpSocket::bind("127.0.0.1:0").await.expect("bind viewer");
    let viewer_local = viewer_socket.local_addr().expect("viewer address");

    let mut viewer = Rtc::new(Instant::now());
    viewer.add_local_candidate(Candidate::host(viewer_local, "udp").expect("viewer candidate"));
    let mut change = viewer.sdp_api();
    let offer_cid = change.add_channel(CHANNEL_LABEL.to_string());
    let (offer, pending) = change.apply().expect("offer");

    let (session, answer_sdp) = webrtc::answer(
        &offer.to_sdp_string(),
        &[],
        Some("127.0.0.1:0".parse().expect("agent address")),
        &TurnOptions::default(),
    )
    .await
    .expect("answer");
    assert!(answer_sdp.contains("m=application"), "{answer_sdp}");
    assert!(answer_sdp.contains("webrtc-datachannel"), "{answer_sdp}");

    viewer
        .sdp_api()
        .accept_answer(
            pending,
            SdpAnswer::from_sdp_string(&answer_sdp).expect("answer SDP"),
        )
        .expect("accept answer");

    let (commands, commands_rx) = mpsc::channel(16);
    let (events, mut events_rx) = mpsc::channel(16);
    let task = tokio::spawn(session.run(commands_rx, events));

    let mut reassembler = Reassembler::new();
    let mut got_json = None;
    let mut got_picture = None;
    let mut viewer_cid = None;
    let mut viewer_open = false;
    let mut agent_open = false;
    let mut sent = false;

    let mut buf = vec![0u8; 2000];
    let started = Instant::now();

    while got_json.is_none() || got_picture.is_none() {
        assert!(
            started.elapsed() < Duration::from_secs(20),
            "the data channel delivered nothing within 20 s"
        );

        while let Ok(event) = events_rx.try_recv() {
            match event {
                SessionEvent::ChannelOpen => agent_open = true,
                SessionEvent::Closed(reason) => panic!("the agent session closed: {reason}"),
                SessionEvent::Candidate(_) | SessionEvent::Json(_) | SessionEvent::Camera(_) => {}
            }
        }

        let deadline = loop {
            match viewer.poll_output().expect("viewer output") {
                Output::Timeout(next) => break next,
                Output::Transmit(transmit) => {
                    viewer_socket
                        .send_to(&transmit.contents, transmit.destination)
                        .await
                        .expect("viewer send");
                }
                Output::Event(event) => match event {
                    Event::ChannelOpen(id, label) => {
                        assert_eq!(label, CHANNEL_LABEL);
                        assert_eq!(id, offer_cid);
                        viewer_cid = Some(id);
                        viewer_open = true;
                    }
                    Event::ChannelData(data) => {
                        if Some(data.id) != viewer_cid || !data.binary {
                            continue;
                        }
                        if let Some(message) = reassembler.push(&data.data).expect("chunk") {
                            match message.kind {
                                Kind::Json => got_json = Some(message.payload),
                                Kind::Picture => got_picture = Some(message.payload),
                                Kind::Camera => {}
                            }
                        }
                    }
                    _ => {}
                },
            }
        };

        if viewer_open && agent_open && !sent {
            sent = true;
            commands
                .send(Command::SendJson(JSON_MESSAGE.to_vec()))
                .await
                .expect("queue JSON");
            let jpeg = vec![0xAB; MAX_CHUNK_PAYLOAD * 2 + 100];
            let frame = build_frame(1.5, 1, &jpeg);
            commands
                .send(Command::SendPicture(frame))
                .await
                .expect("queue picture");
        }

        let wait = deadline
            .saturating_duration_since(Instant::now())
            .min(Duration::from_millis(10));
        match tokio::time::timeout(
            wait.max(Duration::from_millis(1)),
            viewer_socket.recv_from(&mut buf),
        )
        .await
        {
            Ok(Ok((len, source))) => {
                let receive = Receive::new(Protocol::Udp, source, viewer_local, &buf[..len])
                    .expect("viewer packet");
                viewer
                    .handle_input(Input::Receive(Instant::now(), receive))
                    .expect("viewer input");
            }
            Ok(Err(error)) => panic!("viewer receive: {error}"),
            Err(_) => viewer
                .handle_input(Input::Timeout(Instant::now()))
                .expect("viewer timeout"),
        }
    }

    assert_eq!(got_json.expect("JSON arrived"), JSON_MESSAGE);
    let picture = got_picture.expect("picture arrived");
    assert_eq!(&picture[0..4], &FRAME_MAGIC.to_le_bytes(), "DIVM magic");
    let seq = u32::from_le_bytes(picture[12..16].try_into().expect("seq"));
    assert_eq!(seq, 1);
    assert_eq!(&picture[16..], &vec![0xAB; MAX_CHUNK_PAYLOAD * 2 + 100][..]);
    assert!(
        picture.len() > MAX_CHUNK_PAYLOAD * 2,
        "the picture must be split into more than two chunks"
    );

    let _ = commands.send(Command::Close).await;
    let joined = tokio::time::timeout(Duration::from_secs(5), task)
        .await
        .expect("the agent session should stop")
        .expect("the agent task should not panic");
    joined.expect("the agent session should close cleanly");
}
