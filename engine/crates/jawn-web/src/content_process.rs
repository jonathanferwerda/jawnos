//! Content-process session loop for `jawn-web` (A6).
//!
//! A spawned content process opens an `IpcChannel` to the host, sends `hello`
//! and waits for `ready`, then serves host messages until `shutdown`, a crash
//! notice or EOF. The session is a pure state machine over `IpcChannel`, so the
//! same code serves a Unix socket pair, the binary's stdio pipes or an
//! in-memory test stream.

use std::io::{Read, Write};

use crate::ipc::{IpcChannel, IpcError, IpcMessage};
use crate::process::SiteKey;

/// Why a content-process session stopped.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ContentProcessOutcome {
    Shutdown(String),
    Crash(String),
    Closed,
}

#[derive(Clone, Debug)]
pub struct ContentProcessSession {
    pub site: SiteKey,
    pub process_id: Option<u64>,
    handled: Vec<IpcMessage>,
    pings: u64,
}

impl ContentProcessSession {
    pub fn new(site: SiteKey) -> ContentProcessSession {
        ContentProcessSession {
            site,
            process_id: None,
            handled: Vec::new(),
            pings: 0,
        }
    }

    pub fn handled(&self) -> &[IpcMessage] {
        &self.handled
    }

    pub fn take_handled(&mut self) -> Vec<IpcMessage> {
        std::mem::take(&mut self.handled)
    }

    pub fn pings(&self) -> u64 {
        self.pings
    }

    /// Handle one host message; returns the reply to send (`ping` -> `pong`)
    /// or `None` when the message has no reply. `serve` stops on `shutdown`
    /// and `crash`; direct callers see them recorded in `handled`.
    pub fn handle(&mut self, message: IpcMessage) -> Option<IpcMessage> {
        match message {
            IpcMessage::Ping { id } => {
                self.pings += 1;
                self.handled.push(IpcMessage::Ping { id });
                Some(IpcMessage::Pong { id })
            }
            other => {
                self.handled.push(other);
                None
            }
        }
    }

    /// Serve messages on an already-handshaked channel until shutdown, crash
    /// or EOF.
    pub fn serve<S: Read + Write>(
        &mut self,
        channel: &mut IpcChannel<S>,
    ) -> Result<ContentProcessOutcome, IpcError> {
        loop {
            let message = match channel.recv() {
                Ok(message) => message,
                Err(IpcError::Closed) => return Ok(ContentProcessOutcome::Closed),
                Err(error) => return Err(error),
            };
            let terminal = match &message {
                IpcMessage::Shutdown { reason } => {
                    Some(ContentProcessOutcome::Shutdown(reason.clone()))
                }
                IpcMessage::Crash { reason, .. } => {
                    Some(ContentProcessOutcome::Crash(reason.clone()))
                }
                _ => None,
            };
            if let Some(outcome) = terminal {
                self.handled.push(message);
                return Ok(outcome);
            }
            if let Some(reply) = self.handle(message) {
                channel.send(&reply)?;
            }
        }
    }

    /// Perform the content-process handshake on `channel` and serve until the
    /// host stops the session.
    pub fn run<S: Read + Write>(
        &mut self,
        channel: &mut IpcChannel<S>,
    ) -> Result<ContentProcessOutcome, IpcError> {
        let process_id = channel.hello(&self.site.origin, &self.site.profile)?;
        self.process_id = Some(process_id);
        self.serve(channel)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn handle_answers_pings_and_records_every_message() {
        let mut session = ContentProcessSession::new(SiteKey::new(
            "https://example.test",
            "default",
        ));
        assert_eq!(session.pings(), 0);
        assert_eq!(
            session.handle(IpcMessage::Ping { id: 7 }),
            Some(IpcMessage::Pong { id: 7 })
        );
        assert_eq!(session.pings(), 1);
        let input = IpcMessage::Input {
            window_id: 2,
            kind: "key".to_string(),
            detail: "Enter".to_string(),
        };
        assert_eq!(session.handle(input.clone()), None);
        assert_eq!(
            session.handle(IpcMessage::Shutdown {
                reason: "done".to_string()
            }),
            None
        );
        assert_eq!(session.handled().len(), 3);
        assert_eq!(session.handled()[1], input);
        let taken = session.take_handled();
        assert_eq!(taken.len(), 3);
        assert!(session.handled().is_empty());
    }

    #[test]
    fn serve_reports_eof_on_a_closed_stream() {
        use std::io::Cursor;

        let mut session = ContentProcessSession::new(SiteKey::new(
            "https://example.test",
            "default",
        ));
        let mut channel = IpcChannel::new(Cursor::new(Vec::<u8>::new()));
        assert_eq!(
            session.serve(&mut channel).unwrap(),
            ContentProcessOutcome::Closed
        );
    }

    #[cfg(unix)]
    #[test]
    fn content_process_session_handshakes_answers_pings_and_stops_on_shutdown() {
        use std::os::unix::net::UnixStream;
        use std::thread;

        let (host_stream, child_stream) = UnixStream::pair().unwrap();
        let site = SiteKey::new("https://example.test", "default");
        let child_site = site.clone();
        let child = thread::spawn(move || {
            let mut channel = IpcChannel::new(child_stream);
            let mut session = ContentProcessSession::new(child_site);
            let outcome = session.run(&mut channel);
            (outcome, session)
        });

        let mut host = IpcChannel::new(host_stream);
        host.accept_handshake(&site, 11).unwrap();
        host.ping(4).unwrap();
        host.send(&IpcMessage::Input {
            window_id: 2,
            kind: "key".to_string(),
            detail: "Enter".to_string(),
        })
        .unwrap();
        host.send(&IpcMessage::Shutdown {
            reason: "host closed".to_string(),
        })
        .unwrap();

        let (outcome, session) = child.join().unwrap();
        assert_eq!(
            outcome.unwrap(),
            ContentProcessOutcome::Shutdown("host closed".to_string())
        );
        assert_eq!(session.process_id, Some(11));
        assert_eq!(session.pings(), 1);
        assert!(session.handled().iter().any(|message| matches!(
            message,
            IpcMessage::Input { window_id: 2, .. }
        )));
    }
}
