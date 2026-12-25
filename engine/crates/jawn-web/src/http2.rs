//! Minimal HTTP/2 framing and negotiation for `jawn-web` (A5).
//!
//! The Transport seam stays synchronous HTTP/1.1 by default; this module owns
//! the HTTP/2 client preface, the 9-byte frame header, SETTINGS exchange and
//! the frame stream-id sequencing a host transport can build on.

use std::fmt;

/// The HTTP/2 client connection preface.
pub const HTTP2_PREFACE: &[u8] = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
pub const FRAME_HEADER_LEN: usize = 9;
pub const FRAME_DATA: u8 = 0x0;
pub const FRAME_HEADERS: u8 = 0x1;
pub const FRAME_SETTINGS: u8 = 0x4;
pub const FRAME_PING: u8 = 0x6;
pub const FRAME_WINDOW_UPDATE: u8 = 0x8;
pub const FLAG_END_STREAM: u8 = 0x1;
pub const FLAG_ACK: u8 = 0x1;
pub const FLAG_END_HEADERS: u8 = 0x4;
pub const DEFAULT_MAX_FRAME_SIZE: u32 = 16_384;
pub const MAX_FRAME_SIZE: u32 = 16_777_215;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Http2Error {
    Truncated,
    TooLarge(usize),
    Invalid(String),
}

impl fmt::Display for Http2Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Http2Error::Truncated => f.write_str("HTTP/2 frame is truncated"),
            Http2Error::TooLarge(length) => write!(f, "HTTP/2 frame payload {length} is too large"),
            Http2Error::Invalid(message) => write!(f, "invalid HTTP/2 frame: {message}"),
        }
    }
}

impl std::error::Error for Http2Error {}

/// One HTTP/2 frame.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Http2Frame {
    pub frame_type: u8,
    pub flags: u8,
    pub stream_id: u32,
    pub payload: Vec<u8>,
}

impl Http2Frame {
    pub fn new(
        frame_type: u8,
        flags: u8,
        stream_id: u32,
        payload: Vec<u8>,
    ) -> Result<Http2Frame, Http2Error> {
        if stream_id >= 0x8000_0000 {
            return Err(Http2Error::Invalid(format!(
                "stream id {stream_id} has the reserved bit set"
            )));
        }
        if payload.len() > MAX_FRAME_SIZE as usize {
            return Err(Http2Error::TooLarge(payload.len()));
        }
        Ok(Http2Frame {
            frame_type,
            flags,
            stream_id,
            payload,
        })
    }

    /// Serialize the 9-byte header plus payload.
    pub fn encode(&self) -> Result<Vec<u8>, Http2Error> {
        if self.payload.len() > MAX_FRAME_SIZE as usize {
            return Err(Http2Error::TooLarge(self.payload.len()));
        }
        if self.stream_id >= 0x8000_0000 {
            return Err(Http2Error::Invalid(format!(
                "stream id {} has the reserved bit set",
                self.stream_id
            )));
        }
        let length = self.payload.len() as u32;
        let mut out = Vec::with_capacity(FRAME_HEADER_LEN + self.payload.len());
        out.push((length >> 16) as u8);
        out.push((length >> 8) as u8);
        out.push(length as u8);
        out.push(self.frame_type);
        out.push(self.flags);
        let stream = self.stream_id.to_be_bytes();
        out.extend_from_slice(&stream);
        out.extend_from_slice(&self.payload);
        Ok(out)
    }

    /// Decode one frame from the front of `bytes`, returning the frame and
    /// consumed length (`Ok(None)` means more bytes are needed).
    pub fn decode(bytes: &[u8]) -> Result<Option<(Http2Frame, usize)>, Http2Error> {
        if bytes.len() < FRAME_HEADER_LEN {
            return Ok(None);
        }
        let length =
            ((bytes[0] as usize) << 16) | ((bytes[1] as usize) << 8) | bytes[2] as usize;
        let frame_type = bytes[3];
        let flags = bytes[4];
        let raw_stream = u32::from_be_bytes([bytes[5], bytes[6], bytes[7], bytes[8]]);
        let stream_id = raw_stream & 0x7fff_ffff;
        let total = FRAME_HEADER_LEN + length;
        if bytes.len() < total {
            return Ok(None);
        }
        if length > MAX_FRAME_SIZE as usize {
            return Err(Http2Error::TooLarge(length));
        }
        let payload = bytes[FRAME_HEADER_LEN..total].to_vec();
        Ok(Some((
            Http2Frame {
                frame_type,
                flags,
                stream_id,
                payload,
            },
            total,
        )))
    }

    pub fn is_settings(&self) -> bool {
        self.frame_type == FRAME_SETTINGS
    }

    pub fn is_end_stream(&self) -> bool {
        self.flags & FLAG_END_STREAM != 0
    }
}

pub fn settings_frame(settings: &[(u16, u32)]) -> Result<Http2Frame, Http2Error> {
    let mut payload = Vec::with_capacity(settings.len() * 6);
    for (identifier, value) in settings {
        payload.extend_from_slice(&identifier.to_be_bytes());
        payload.extend_from_slice(&value.to_be_bytes());
    }
    Http2Frame::new(FRAME_SETTINGS, 0, 0, payload)
}

pub fn parse_settings(frame: &Http2Frame) -> Result<Vec<(u16, u32)>, Http2Error> {
    if !frame.is_settings() {
        return Err(Http2Error::Invalid("not a SETTINGS frame".to_string()));
    }
    if frame.flags & FLAG_ACK != 0 {
        if !frame.payload.is_empty() {
            return Err(Http2Error::Invalid(
                "SETTINGS ACK must have an empty payload".to_string(),
            ));
        }
        return Ok(Vec::new());
    }
    if frame.payload.len() % 6 != 0 {
        return Err(Http2Error::Invalid(
            "SETTINGS payload is not a multiple of 6".to_string(),
        ));
    }
    let mut settings = Vec::new();
    for chunk in frame.payload.chunks_exact(6) {
        let identifier = u16::from_be_bytes([chunk[0], chunk[1]]);
        let value = u32::from_be_bytes([chunk[2], chunk[3], chunk[4], chunk[5]]);
        settings.push((identifier, value));
    }
    Ok(settings)
}

/// The client preface plus an empty SETTINGS frame.
pub fn client_preface() -> Result<Vec<u8>, Http2Error> {
    let mut out = HTTP2_PREFACE.to_vec();
    out.extend_from_slice(&settings_frame(&[])?.encode()?);
    Ok(out)
}

/// Client stream ids are odd; this returns the next one above `current`.
pub fn next_stream_id(current: u32) -> Result<u32, Http2Error> {
    let next = if current == 0 {
        1
    } else {
        current
            .checked_add(2)
            .ok_or_else(|| Http2Error::Invalid("stream id overflow".to_string()))?
    };
    if next >= 0x8000_0000 {
        return Err(Http2Error::Invalid("stream ids are exhausted".to_string()));
    }
    Ok(next)
}

/// A tiny client-side HTTP/2 frame state for the host transport seam.
#[derive(Clone, Debug)]
pub struct Http2Connection {
    next_stream: u32,
    peer_max_frame_size: u32,
    settings_acked: bool,
}

impl Default for Http2Connection {
    fn default() -> Self {
        Http2Connection::new()
    }
}

impl Http2Connection {
    pub fn new() -> Http2Connection {
        Http2Connection {
            next_stream: 0,
            peer_max_frame_size: DEFAULT_MAX_FRAME_SIZE,
            settings_acked: false,
        }
    }

    pub fn open_stream(&mut self) -> Result<u32, Http2Error> {
        let id = next_stream_id(self.next_stream)?;
        self.next_stream = id;
        Ok(id)
    }

    pub fn peer_max_frame_size(&self) -> u32 {
        self.peer_max_frame_size
    }

    pub fn settings_acked(&self) -> bool {
        self.settings_acked
    }

    pub fn headers(
        &mut self,
        stream_id: u32,
        header_block: Vec<u8>,
    ) -> Result<Http2Frame, Http2Error> {
        Http2Frame::new(
            FRAME_HEADERS,
            FLAG_END_HEADERS,
            stream_id,
            header_block,
        )
    }

    pub fn data(&self, stream_id: u32, data: Vec<u8>, end_stream: bool) -> Result<Http2Frame, Http2Error> {
        if data.len() > self.peer_max_frame_size as usize {
            return Err(Http2Error::TooLarge(data.len()));
        }
        let flags = if end_stream { FLAG_END_STREAM } else { 0 };
        Http2Frame::new(FRAME_DATA, flags, stream_id, data)
    }

    /// Apply a received SETTINGS frame (acknowledging it) and update limits.
    pub fn apply_settings(&mut self, frame: &Http2Frame) -> Result<Vec<(u16, u32)>, Http2Error> {
        let settings = parse_settings(frame)?;
        if frame.flags & FLAG_ACK != 0 {
            self.settings_acked = true;
            return Ok(settings);
        }
        for (identifier, value) in &settings {
            if *identifier == 0x5 && *value > 0 && *value <= MAX_FRAME_SIZE {
                self.peer_max_frame_size = *value;
            }
        }
        Ok(settings)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_round_trip_and_settings_update_limits() {
        let mut connection = Http2Connection::new();
        let stream = connection.open_stream().unwrap();
        assert_eq!(stream, 1);
        assert_eq!(connection.open_stream().unwrap(), 3);
        let settings = settings_frame(&[(0x5, 32_768), (0x4, 65_535)]).unwrap();
        let wire = settings.encode().unwrap();
        let (decoded, used) = Http2Frame::decode(&wire).unwrap().unwrap();
        assert_eq!(used, wire.len());
        assert_eq!(decoded, settings);
        let parsed = connection.apply_settings(&decoded).unwrap();
        assert_eq!(parsed, vec![(0x5, 32_768), (0x4, 65_535)]);
        assert_eq!(connection.peer_max_frame_size(), 32_768);
        let headers = connection.headers(stream, b"block".to_vec()).unwrap();
        let data = connection.data(stream, b"hello".to_vec(), true).unwrap();
        assert!(data.is_end_stream());
        let wire = headers.encode().unwrap();
        let (round, _) = Http2Frame::decode(&wire).unwrap().unwrap();
        assert_eq!(round.frame_type, FRAME_HEADERS);
        let preface = client_preface().unwrap();
        assert!(preface.starts_with(HTTP2_PREFACE));
        assert!(Http2Frame::decode(&[0, 0, 0, 1]).unwrap().is_none());
        assert!(Http2Frame::new(FRAME_DATA, 0, 0x8000_0000, vec![]).is_err());
        assert!(connection.data(stream, vec![0; 40_000], true).is_err());
    }
}
