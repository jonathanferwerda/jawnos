//! The live Manager bridge: the engine's side of the one-line protocol.
//!
//! `Host` is passive: a caller applies state snapshots and drains actions.
//! `Bridge` wires it to any line transport (a pipe, a Unix socket or a
//! WebSocket adapter) so the Manager can keep one live session open instead of
//! spawning a state command per poll. One JSON message per line in each
//! direction, as defined in `protocol`.

use std::io::{self, BufRead, Write};

use crate::host::Host;
use crate::protocol::{Message, PROTOCOL_VERSION};

/// A live line session between one `Host` and the Manager.
pub struct Bridge<R, W> {
    reader: R,
    writer: W,
}

impl<R: BufRead, W: Write> Bridge<R, W> {
    pub fn new(reader: R, writer: W) -> Bridge<R, W> {
        Bridge { reader, writer }
    }

    /// Write one protocol message as a line and flush it.
    pub fn send(&mut self, message: &Message) -> io::Result<()> {
        writeln!(self.writer, "{}", message.to_line())?;
        self.writer.flush()
    }

    /// Greet the Manager with the engine role and protocol version.
    pub fn greet(&mut self, role: &str) -> io::Result<()> {
        self.send(&Message::Hello {
            role: role.into(),
            version: PROTOCOL_VERSION,
        })
    }

    /// Read the next non-blank protocol message; `None` at end of input.
    pub fn read_message(&mut self) -> io::Result<Option<Message>> {
        loop {
            let mut line = String::new();
            let read = self.reader.read_line(&mut line)?;
            if read == 0 {
                return Ok(None);
            }
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            match Message::parse_line(trimmed) {
                Ok(message) => return Ok(Some(message)),
                Err(err) => {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, err));
                }
            }
        }
    }

    /// Apply one Manager message to the host.
    ///
    /// A `state` replaces the scene and answers with an `ack` carrying its
    /// revision; a `hello` is answered with the engine's hello line. Other
    /// message kinds are ignored. Returns true when the host applied a state.
    pub fn apply(&mut self, host: &mut Host, message: Message) -> io::Result<bool> {
        match message {
            Message::State(state) => {
                let revision = state.revision;
                host.set_state(&state);
                self.send(&Message::Ack { revision })?;
                self.flush_actions(host)?;
                Ok(true)
            }
            Message::Hello { .. } => {
                self.greet("engine")?;
                Ok(false)
            }
            Message::Action(_) | Message::Ack { .. } => Ok(false),
        }
    }

    /// Write every queued host action as an `action` line, in order.
    pub fn flush_actions(&mut self, host: &mut Host) -> io::Result<()> {
        for action in host.take_actions() {
            self.send(&Message::Action(action))?;
        }
        Ok(())
    }

    /// Read and apply messages until end of input; returns the count handled.
    pub fn serve(&mut self, host: &mut Host) -> io::Result<usize> {
        let mut handled = 0;
        while let Some(message) = self.read_message()? {
            self.apply(host, message)?;
            handled += 1;
        }
        Ok(handled)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    use crate::geometry::Rect;
    use crate::input::{InputEvent, PointerButton};
    use crate::pixel::Color;
    use crate::protocol::{UiItem, UiState};

    fn sample_state(revision: u64) -> UiState {
        UiState {
            app: "clock".into(),
            title: "Clock".into(),
            revision,
            items: vec![
                UiItem::panel("bg", Rect::new(0, 0, 40, 20), Color::BLACK),
                UiItem::button(
                    "refresh",
                    Rect::new(2, 2, 20, 10),
                    "Refresh",
                    Color::WHITE,
                    Color::BLACK,
                    "clock.refresh",
                ),
            ],
        }
    }

    fn output_lines(buffer: &[u8]) -> Vec<Message> {
        String::from_utf8_lossy(buffer)
            .lines()
            .filter(|line| !line.trim().is_empty())
            .map(|line| Message::parse_line(line).expect("valid output line"))
            .collect()
    }

    #[test]
    fn greet_writes_a_hello_with_the_protocol_version() {
        let mut out = Vec::new();
        let mut bridge = Bridge::new(Cursor::new(Vec::new()), &mut out);
        bridge.greet("engine").unwrap();
        assert_eq!(
            output_lines(&out),
            vec![Message::Hello {
                role: "engine".into(),
                version: PROTOCOL_VERSION,
            }]
        );
    }

    #[test]
    fn serve_applies_a_state_and_answers_with_an_ack() {
        let state = sample_state(9);
        let input = format!("{}\n\n", Message::State(state).to_line());
        let mut out = Vec::new();
        let mut bridge = Bridge::new(Cursor::new(input.into_bytes()), &mut out);
        let mut host = Host::new(40, 20);
        assert_eq!(bridge.serve(&mut host).unwrap(), 1);
        assert_eq!(host.revision(), 9);
        assert!(host.needs_frame(), "the state dirtied the scene");
        assert_eq!(output_lines(&out), vec![Message::Ack { revision: 9 }]);
    }

    #[test]
    fn input_actions_are_flushed_as_action_lines() {
        let state = sample_state(3);
        let mut out = Vec::new();
        let mut bridge = Bridge::new(Cursor::new(Vec::new()), &mut out);
        let mut host = Host::new(40, 20);
        host.set_state(&state);
        host.input(InputEvent::pointer_button(5, 5, PointerButton::Left, true));
        host.input(InputEvent::pointer_button(5, 5, PointerButton::Left, false));
        bridge.flush_actions(&mut host).unwrap();
        let lines = output_lines(&out);
        assert_eq!(lines.len(), 1);
        match &lines[0] {
            Message::Action(action) => {
                assert_eq!(action.value.as_deref(), Some("clock.refresh"));
            }
            other => panic!("expected an action, got {other:?}"),
        }
    }

    #[test]
    fn serve_replies_to_a_manager_hello_and_stops_at_eof() {
        let input = format!(
            "{}\n",
            Message::Hello {
                role: "manager".into(),
                version: PROTOCOL_VERSION,
            }
            .to_line()
        );
        let mut out = Vec::new();
        let mut bridge = Bridge::new(Cursor::new(input.into_bytes()), &mut out);
        let mut host = Host::new(40, 20);
        assert_eq!(bridge.serve(&mut host).unwrap(), 1);
        assert_eq!(
            output_lines(&out),
            vec![Message::Hello {
                role: "engine".into(),
                version: PROTOCOL_VERSION,
            }]
        );
    }

    #[test]
    fn read_message_rejects_a_bad_line() {
        let mut out = Vec::new();
        let mut bridge = Bridge::new(Cursor::new(b"not json\n".to_vec()), &mut out);
        let err = bridge.read_message().unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }
}
