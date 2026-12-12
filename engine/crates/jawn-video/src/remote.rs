//! The engine-side remote-desktop viewer session.
//!
//! One session at a time: the serve thread owns the control surface and the
//! broadcast sink; a worker thread with its own tokio runtime owns the
//! `str0m` session ([`crate::remote_session`]) and forwards its events over
//! a std channel. Signaling does **not** come through here — the page still
//! relays `offer`/`answer`/`ice` over the room socket exactly as it does for
//! a browser peer connection, and the Manager passes those strings to the
//! serve commands (`remote_begin` returns the offer SDP, `remote_answer`
//! and `remote_ice` feed the session). What moves in-process is everything
//! after signaling: JRC1 JSON both ways (input up, protocol down) and
//! Motion JPEG pictures, decoded and handed to the serve thread's
//! `BroadcastSink` for the page's `<video>`.
//!
//! The split is deliberate: JRC1 JSON is late-bound and tiny, pictures are
//! the bulk stream, and keeping the sink on the serve thread means the
//! existing broadcast machinery (ports, quality, stats) needs no second
//! owner.

#[cfg(feature = "serve")]
use std::collections::VecDeque;
#[cfg(feature = "serve")]
use std::sync::mpsc as std_mpsc;
#[cfg(feature = "serve")]
use std::thread::JoinHandle;

#[cfg(feature = "serve")]
use tokio::sync::mpsc as tokio_mpsc;

#[cfg(feature = "serve")]
use crate::remote_session::{self, Command, IceServer, SessionEvent, TurnOptions};

/// One event drained from the session thread toward the serve thread.
#[cfg(feature = "serve")]
#[derive(Debug)]
pub enum RemoteEvent {
    /// The data channel is open; the page may send its `hello` now.
    ChannelOpen,
    /// A completed JRC1 JSON message (UTF-8 text).
    Json(String),
    /// A completed Motion JPEG screen frame.
    Picture(Vec<u8>),
    /// A local ICE candidate to trickle to the agent, as JSON text.
    Candidate(String),
    /// The session ended, with the reason.
    Closed(String),
}

/// The serve thread's handle on the one remote session.
#[cfg(feature = "serve")]
pub struct RemoteHost {
    commands: tokio_mpsc::Sender<Command>,
    events: std_mpsc::Receiver<RemoteEvent>,
    worker: Option<JoinHandle<()>>,
    closed: Option<String>,
}

#[cfg(feature = "serve")]
impl RemoteHost {
    /// Start a session: build the offer on the worker (TURN allocation
    /// included), return its SDP. `servers` are the room's ICE servers in
    /// the JSON shape the page already carries.
    pub fn begin(ice_servers: Vec<IceServer>) -> Result<(Self, String), String> {
        let (offer_tx, offer_rx) = std_mpsc::sync_channel::<Result<String, String>>(1);
        let (cmd_tx, cmd_rx) = tokio_mpsc::channel::<Command>(64);
        let (ev_tx, ev_rx) = std_mpsc::sync_channel::<RemoteEvent>(256);
        let worker = std::thread::spawn(move || {
            let runtime = match tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                Ok(runtime) => runtime,
                Err(error) => {
                    let _ = offer_tx.send(Err(format!("runtime: {error}")));
                    return;
                }
            };
            runtime.block_on(async move {
                let options = TurnOptions {
                    insecure: true,
                    roots: Vec::new(),
                    tls_pin: None,
                };
                let (session, offer) = match remote_session::offer(
                    &ice_servers,
                    None,
                    &options,
                )
                .await
                {
                    Ok(pair) => pair,
                    Err(error) => {
                        let _ = offer_tx.send(Err(error));
                        return;
                    }
                };
                if offer_tx.send(Ok(offer)).is_err() {
                    return;
                }
                let (fwd_tx, mut fwd_rx) =
                    tokio_mpsc::channel::<SessionEvent>(256);
                let forwarder = tokio::spawn(async move {
                    while let Some(event) = fwd_rx.recv().await {
                        let mapped = match event {
                            SessionEvent::ChannelOpen => RemoteEvent::ChannelOpen,
                            SessionEvent::Json(payload) => RemoteEvent::Json(
                                String::from_utf8_lossy(&payload).into_owned(),
                            ),
                            SessionEvent::Camera(_) => continue,
                            SessionEvent::Picture(payload) => RemoteEvent::Picture(payload),
                            SessionEvent::Candidate(value) => {
                                RemoteEvent::Candidate(value.to_string())
                            }
                            SessionEvent::Closed(reason) => RemoteEvent::Closed(reason),
                        };
                        if ev_tx.send(mapped).is_err() {
                            break;
                        }
                    }
                });
                let _ = session.run(cmd_rx, fwd_tx).await;
                let _ = forwarder.await;
            });
        });
        let offer = offer_rx
            .recv()
            .map_err(|_| "remote worker died before offering".to_string())??;
        Ok((
            Self {
                commands: cmd_tx,
                events: ev_rx,
                worker: Some(worker),
                closed: None,
            },
            offer,
        ))
    }

    /// Feed the agent's SDP answer.
    pub fn answer(&self, sdp: &str) -> Result<(), String> {
        self.commands
            .try_send(Command::RemoteAnswer(sdp.to_string()))
            .map_err(|error| format!("remote answer: {error}"))
    }

    /// Trickle one of the agent's ICE candidates (JSON object text).
    pub fn remote_candidate(&self, candidate: serde_json::Value) -> Result<(), String> {
        self.commands
            .try_send(Command::RemoteCandidate(candidate))
            .map_err(|error| format!("remote candidate: {error}"))
    }

    /// Send one webcam JPEG (the agent's `kind 2` camera message).
    pub fn send_camera(&self, jpeg: Vec<u8>) -> Result<(), String> {
        self.commands
            .try_send(Command::SendCamera(jpeg))
            .map_err(|error| format!("remote camera: {error}"))
    }

    /// Send one JRC1 JSON message (input, clipboard, …) verbatim.
    pub fn send_json(&self, payload: Vec<u8>) -> Result<(), String> {
        self.commands
            .try_send(Command::SendJson(payload))
            .map_err(|error| format!("remote input: {error}"))
    }

    /// Drain pending events without blocking. A closed session reports its
    /// reason once here and then stays quiet.
    pub fn poll(&mut self) -> (VecDeque<RemoteEvent>, Option<String>) {
        let mut out = VecDeque::new();
        if self.closed.is_some() {
            return (out, self.closed.clone());
        }
        loop {
            match self.events.try_recv() {
                Ok(RemoteEvent::Closed(reason)) => {
                    self.closed = Some(reason);
                    break;
                }
                Ok(event) => out.push_back(event),
                Err(std_mpsc::TryRecvError::Empty) => break,
                Err(std_mpsc::TryRecvError::Disconnected) => {
                    self.closed = Some("remote session ended".to_string());
                    break;
                }
            }
        }
        (out, self.closed.clone())
    }

    /// Whether the data channel has opened (latched by the event pump in
    /// `poll`'s caller keeping the `ChannelOpen` event).
    pub fn is_closed(&self) -> bool {
        self.closed.is_some()
    }
}

#[cfg(all(test, feature = "serve"))]
mod tests {
    use super::*;
    use crate::remote_session::{self, Command as SessionCommand, SessionEvent, TurnOptions};
    use std::net::SocketAddr;
    use std::time::Duration;

    /// The engine offerer and an agent-style answerer meet over loopback:
    /// candidates trickle both ways, the channel opens, JSON rides each
    /// way, and a picture arrives whole. This is the transport splice the
    /// viewer page will rely on, witnessed without any browser or switch.
    #[test]
    fn offerer_and_answerer_exchange_json_and_a_picture() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("runtime");
        runtime.block_on(async {
            let options = TurnOptions {
                insecure: true,
                roots: Vec::new(),
                tls_pin: None,
            };
            // The engine side: its own thread + runtime, as in production.
            let (mut host, offer_sdp) =
                RemoteHost::begin(Vec::new()).expect("engine offer");
            // The agent side, in this runtime.
            let bind: SocketAddr = "127.0.0.1:0".parse().unwrap();
            let (session, answer_sdp) =
                remote_session::answer(&offer_sdp, &[], Some(bind), &options)
                    .await
                    .expect("agent answer");
            host.answer(&answer_sdp).expect("feed answer");

            let (agent_cmd, agent_cmd_rx) = tokio_mpsc::channel::<SessionCommand>(64);
            let (agent_ev, mut agent_ev_rx) = tokio_mpsc::channel::<SessionEvent>(64);
            let agent_task = tokio::spawn(session.run(agent_cmd_rx, agent_ev));

            let mut offerer_open = false;
            let mut agent_open = false;
            let mut agent_json: Vec<String> = Vec::new();
            let mut engine_json: Vec<String> = Vec::new();
            let mut saw_picture_early = false;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
            while tokio::time::Instant::now() < deadline
                && !(offerer_open && agent_open && !engine_json.is_empty())
            {
                // Engine -> agent: drain the host, trickle its candidates.
                let (events, closed) = host.poll();
                assert!(closed.is_none(), "engine session closed early");
                for event in events {
                    match event {
                        RemoteEvent::ChannelOpen => offerer_open = true,
                        RemoteEvent::Candidate(text) => {
                            let value: serde_json::Value =
                                serde_json::from_str(&text).expect("candidate json");
                            let _ = agent_cmd
                                .try_send(SessionCommand::RemoteCandidate(value));
                        }
                        RemoteEvent::Json(text) => agent_json.push(text),
                        RemoteEvent::Picture(bytes) => {
                            if bytes.starts_with(&[0xFF, 0xD8]) {
                                saw_picture_early = true;
                            }
                        }
                        RemoteEvent::Closed(_) => {}
                    }
                }
                // Agent -> engine.
                while let Ok(event) = agent_ev_rx.try_recv() {
                    match event {
                        SessionEvent::ChannelOpen => agent_open = true,
                        SessionEvent::Candidate(value) => {
                            let _ = host.remote_candidate(value);
                        }
                        SessionEvent::Json(payload) => {
                            engine_json.push(String::from_utf8_lossy(&payload).into_owned())
                        }
                        SessionEvent::Camera(_) | SessionEvent::Picture(_) => {}
                        SessionEvent::Closed(reason) => {
                            panic!("agent session closed: {reason}")
                        }
                    }
                }
                if offerer_open && agent_open && engine_json.is_empty() && agent_json.is_empty() {
                    // One JSON each way and one picture, agent -> engine.
                    let _ = agent_cmd.try_send(SessionCommand::SendJson(
                        br#"{"type":"hello","from":"agent"}"#.to_vec(),
                    ));
                    let _ = agent_cmd.try_send(SessionCommand::SendPicture(vec![
                        0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3,
                    ]));
                    let _ = host.send_json(br#"{"type":"input","key":"x"}"#.to_vec());
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            assert!(offerer_open, "engine channel never opened");
            assert!(agent_open, "agent channel never opened");
            assert!(
                engine_json.iter().any(|t| t.contains("\"input\"")),
                "agent never received the engine JSON: {engine_json:?}"
            );
            // The hello may already have been drained above; the picture
            // may still be in flight.
            let mut saw_hello = agent_json.iter().any(|t| t.contains("hello"));
            let mut saw_picture = saw_picture_early;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
            while tokio::time::Instant::now() < deadline && !(saw_hello && saw_picture) {
                let (events, _) = host.poll();
                for event in events {
                    match event {
                        RemoteEvent::Json(text) if text.contains("hello") => saw_hello = true,
                        RemoteEvent::Picture(bytes) if bytes.starts_with(&[0xFF, 0xD8]) => {
                            saw_picture = true
                        }
                        _ => {}
                    }
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            assert!(saw_hello, "engine never received the agent hello");
            assert!(saw_picture, "engine never received the picture");
            let _ = agent_cmd.try_send(SessionCommand::Close);
            drop(host);
            let _ = tokio::time::timeout(Duration::from_secs(5), agent_task).await;
        });
    }
}

#[cfg(feature = "serve")]
impl Drop for RemoteHost {
    fn drop(&mut self) {
        let _ = self.commands.try_send(Command::Close);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}
