//! RTC and capture core for `jawn-web` (A7).
//!
//! `RtcHub` models `RTCPeerConnection` signalling/ICE/connection state, local
//! and remote session descriptions, ICE candidates and data channels, plus the
//! capture permission seam (`getUserMedia`/`getDisplayMedia`) that hands fake
//! camera/microphone/display tracks to page script only after the host grants
//! capture. Host functions (`__jawn_rtc_*`) and `JAWNOS_RTC_SHIM_JS` expose
//! `RTCPeerConnection` and `navigator.mediaDevices`; the native transport and
//! `jawn-video`/`jawn-audio` media path plug in behind this seam later.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::runtime::{JsError, JsRuntime, JsValue};

pub const MAX_DATA_CHANNEL_MESSAGE_BYTES: usize = 64 * 1024;
pub const MAX_CAPTURE_WIDTH: u32 = 7680;
pub const MAX_CAPTURE_HEIGHT: u32 = 4320;
pub const MAX_CAPTURE_FRAME_RATE: u32 = 120;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RtcError {
    UnknownConnection(u32),
    UnknownDataChannel(u32),
    UnknownTrack(u32),
    InvalidDescription(String),
    InvalidLabel,
    InvalidState(String),
    MessageTooLarge(usize),
    CaptureDenied(String),
    InvalidConstraint(String),
    InvalidConfiguration(String),
}

impl fmt::Display for RtcError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            RtcError::UnknownConnection(id) => write!(f, "unknown RTC connection {id}"),
            RtcError::UnknownDataChannel(id) => write!(f, "unknown data channel {id}"),
            RtcError::UnknownTrack(id) => write!(f, "unknown capture track {id}"),
            RtcError::InvalidDescription(reason) => {
                write!(f, "invalid RTC session description: {reason}")
            }
            RtcError::InvalidLabel => f.write_str("data channel label must be non-empty"),
            RtcError::InvalidState(reason) => write!(f, "RTC connection state: {reason}"),
            RtcError::MessageTooLarge(size) => {
                write!(f, "data channel message is {size} bytes, over the cap")
            }
            RtcError::CaptureDenied(kind) => {
                write!(f, "{kind} capture is denied by the host")
            }
            RtcError::InvalidConstraint(reason) => {
                write!(f, "invalid capture constraints: {reason}")
            }
            RtcError::InvalidConfiguration(reason) => {
                write!(f, "invalid RTC configuration: {reason}")
            }
        }
    }
}

impl std::error::Error for RtcError {}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SignalingState {
    Stable,
    HaveLocalOffer,
    HaveRemoteOffer,
    Closed,
}

impl SignalingState {
    pub fn as_str(self) -> &'static str {
        match self {
            SignalingState::Stable => "stable",
            SignalingState::HaveLocalOffer => "have-local-offer",
            SignalingState::HaveRemoteOffer => "have-remote-offer",
            SignalingState::Closed => "closed",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IceState {
    New,
    Gathering,
    Complete,
    Closed,
}

impl IceState {
    pub fn as_str(self) -> &'static str {
        match self {
            IceState::New => "new",
            IceState::Gathering => "gathering",
            IceState::Complete => "complete",
            IceState::Closed => "closed",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectionState {
    New,
    Connecting,
    Connected,
    Closed,
}

impl ConnectionState {
    pub fn as_str(self) -> &'static str {
        match self {
            ConnectionState::New => "new",
            ConnectionState::Connecting => "connecting",
            ConnectionState::Connected => "connected",
            ConnectionState::Closed => "closed",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DescriptionKind {
    Offer,
    Answer,
}

impl DescriptionKind {
    pub fn as_str(self) -> &'static str {
        match self {
            DescriptionKind::Offer => "offer",
            DescriptionKind::Answer => "answer",
        }
    }

    fn parse(text: &str) -> Result<DescriptionKind, RtcError> {
        match text.trim().to_ascii_lowercase().as_str() {
            "offer" => Ok(DescriptionKind::Offer),
            "answer" => Ok(DescriptionKind::Answer),
            other => Err(RtcError::InvalidDescription(format!(
                "unknown description type {other:?}"
            ))),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionDescription {
    pub kind: DescriptionKind,
    pub sdp: String,
}

impl SessionDescription {
    pub fn validate(&self) -> Result<(), RtcError> {
        if self.sdp.trim().is_empty() || !self.sdp.contains("v=0") {
            return Err(RtcError::InvalidDescription(
                "SDP must be non-empty and start with v=0".to_string(),
            ));
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IceCandidate {
    pub candidate: String,
    pub sdp_mid: Option<String>,
    pub sdp_mline_index: Option<u32>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DataChannelState {
    Connecting,
    Open,
    Closing,
    Closed,
}

impl DataChannelState {
    pub fn as_str(self) -> &'static str {
        match self {
            DataChannelState::Connecting => "connecting",
            DataChannelState::Open => "open",
            DataChannelState::Closing => "closing",
            DataChannelState::Closed => "closed",
        }
    }
}

/// Reliability and init configuration for a data channel.
///
/// `max_retransmits` and `max_packet_life_time_ms` are mutually exclusive per
/// the WebRTC data channel spec; leaving both unset keeps the default reliable
/// ordered channel.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DataChannelReliability {
    pub ordered: bool,
    pub max_retransmits: Option<u16>,
    pub max_packet_life_time_ms: Option<u16>,
    pub protocol: String,
}

impl DataChannelReliability {
    /// Ordered reliable channel with no extra options (the spec default).
    pub fn ordered() -> DataChannelReliability {
        DataChannelReliability {
            ordered: true,
            max_retransmits: None,
            max_packet_life_time_ms: None,
            protocol: String::new(),
        }
    }

    /// Default reliability for a channel created with just the `ordered` flag.
    pub fn from_ordered(ordered: bool) -> DataChannelReliability {
        DataChannelReliability {
            ordered,
            max_retransmits: None,
            max_packet_life_time_ms: None,
            protocol: String::new(),
        }
    }

    /// Reject configurations the WebRTC spec forbids.
    pub fn validate(&self) -> Result<(), RtcError> {
        if self.max_retransmits.is_some() && self.max_packet_life_time_ms.is_some() {
            return Err(RtcError::InvalidConfiguration(
                "maxRetransmits and maxPacketLifeTime are mutually exclusive".to_string(),
            ));
        }
        Ok(())
    }
}

impl Default for DataChannelReliability {
    fn default() -> DataChannelReliability {
        DataChannelReliability::ordered()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RtcDataChannel {
    pub id: u32,
    pub label: String,
    pub ordered: bool,
    pub max_retransmits: Option<u16>,
    pub max_packet_life_time_ms: Option<u16>,
    pub protocol: String,
    pub state: DataChannelState,
    pub messages: Vec<String>,
    pub received: Vec<String>,
    pub binary_messages: Vec<Vec<u8>>,
    pub received_binary: Vec<Vec<u8>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DtmfSender {
    pub id: u32,
    pub tones: Vec<String>,
    pub duration_ms: u16,
    pub inter_tone_gap_ms: u16,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IceCandidatePair {
    pub local: String,
    pub remote: String,
    pub protocol: String,
    pub local_priority: u32,
    pub remote_priority: u32,
    pub nominated: bool,
}

impl IceCandidatePair {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"local\":{},\"remote\":{},\"protocol\":{},\"localPriority\":{},\
             \"remotePriority\":{},\"nominated\":{}}}",
            json_quote(&self.local),
            json_quote(&self.remote),
            json_quote(&self.protocol),
            self.local_priority,
            self.remote_priority,
            self.nominated
        )
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RtcStats {
    pub connection_id: u32,
    pub bytes_sent: u64,
    pub bytes_received: u64,
    pub messages_sent: u64,
    pub messages_received: u64,
    pub data_channels_open: usize,
    pub data_channels_total: usize,
    pub local_candidates: usize,
    pub remote_candidates: usize,
    pub selected_pair: Option<IceCandidatePair>,
    pub round_trip_ms: Option<u32>,
}

impl RtcStats {
    fn to_json(&self) -> String {
        format!(
            "{{\"connectionId\":{},\"bytesSent\":{},\"bytesReceived\":{},\
             \"messagesSent\":{},\"messagesReceived\":{},\"dataChannelsOpen\":{},\
             \"dataChannelsTotal\":{},\"localCandidates\":{},\"remoteCandidates\":{},\
             \"selectedPair\":{},\"roundTripMs\":{}}}",
            self.connection_id,
            self.bytes_sent,
            self.bytes_received,
            self.messages_sent,
            self.messages_received,
            self.data_channels_open,
            self.data_channels_total,
            self.local_candidates,
            self.remote_candidates,
            self.selected_pair
                .as_ref()
                .map(IceCandidatePair::to_json)
                .unwrap_or_else(|| "null".to_string()),
            self.round_trip_ms
                .map(|value| value.to_string())
                .unwrap_or_else(|| "null".to_string())
        )
    }
}

struct ParsedIceCandidate {
    component: u32,
    protocol: String,
    priority: u32,
}

fn parse_ice_candidate(candidate: &str) -> Option<ParsedIceCandidate> {
    let trimmed = candidate.trim();
    let text = trimmed.strip_prefix("a=").unwrap_or(trimmed);
    let text = text.strip_prefix("candidate:").unwrap_or(text);
    let tokens: Vec<&str> = text.split_whitespace().collect();
    if tokens.len() < 6 {
        return None;
    }
    let component = tokens[1].parse::<u32>().ok()?;
    let protocol = tokens[2].to_ascii_lowercase();
    let priority = tokens[3].parse::<u32>().ok()?;
    let _port = tokens[5].parse::<u16>().ok()?;
    Some(ParsedIceCandidate {
        component,
        protocol,
        priority,
    })
}

/// One peer connection's signalling, ICE and data-channel state.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RtcConnection {
    pub id: u32,
    pub signaling_state: SignalingState,
    pub ice_state: IceState,
    pub connection_state: ConnectionState,
    pub local_description: Option<SessionDescription>,
    pub remote_description: Option<SessionDescription>,
    pub candidates: Vec<IceCandidate>,
    pub local_candidates: Vec<IceCandidate>,
    pub selected_pair: Option<IceCandidatePair>,
    pub round_trip_ms: Option<u32>,
    bytes_sent: u64,
    bytes_received: u64,
    messages_sent: u64,
    messages_received: u64,
    pub data_channels: BTreeMap<u32, RtcDataChannel>,
    next_channel: u32,
    next_dtmf_sender: u32,
    dtmf_senders: BTreeMap<u32, DtmfSender>,
}

impl RtcConnection {
    fn new(id: u32) -> RtcConnection {
        RtcConnection {
            id,
            signaling_state: SignalingState::Stable,
            ice_state: IceState::New,
            connection_state: ConnectionState::New,
            local_description: None,
            remote_description: None,
            candidates: Vec::new(),
            local_candidates: Vec::new(),
            selected_pair: None,
            round_trip_ms: None,
            bytes_sent: 0,
            bytes_received: 0,
            messages_sent: 0,
            messages_received: 0,
            data_channels: BTreeMap::new(),
            next_channel: 1,
            next_dtmf_sender: 1,
            dtmf_senders: BTreeMap::new(),
        }
    }

    fn ensure_open(&self) -> Result<(), RtcError> {
        if self.signaling_state == SignalingState::Closed
            || self.connection_state == ConnectionState::Closed
        {
            return Err(RtcError::InvalidState("connection is closed".to_string()));
        }
        Ok(())
    }

    fn synthetic_sdp(&self, kind: DescriptionKind) -> String {
        format!(
            "v=0\r\no=- {} 2 IN IP4 127.0.0.1\r\ns=jawn-web\r\nt=0 0\r\n\
             m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na={}\r\n",
            self.id,
            kind.as_str()
        )
    }

    /// Create a local offer and enter `have-local-offer`.
    pub fn create_offer(&mut self) -> Result<SessionDescription, RtcError> {
        self.ensure_open()?;
        let description = SessionDescription {
            kind: DescriptionKind::Offer,
            sdp: self.synthetic_sdp(DescriptionKind::Offer),
        };
        self.local_description = Some(description.clone());
        self.signaling_state = SignalingState::HaveLocalOffer;
        self.ice_state = IceState::Gathering;
        Ok(description)
    }

    /// Create an answer to an applied remote offer.
    pub fn create_answer(&mut self) -> Result<SessionDescription, RtcError> {
        self.ensure_open()?;
        let remote = self
            .remote_description
            .clone()
            .ok_or_else(|| RtcError::InvalidState("no remote offer to answer".to_string()))?;
        if remote.kind != DescriptionKind::Offer {
            return Err(RtcError::InvalidState(
                "remote description is not an offer".to_string(),
            ));
        }
        let description = SessionDescription {
            kind: DescriptionKind::Answer,
            sdp: self.synthetic_sdp(DescriptionKind::Answer),
        };
        self.local_description = Some(description.clone());
        self.signaling_state = SignalingState::Stable;
        self.connection_state = ConnectionState::Connected;
        self.ice_state = IceState::Gathering;
        Ok(description)
    }

    pub fn set_local_description(&mut self, description: SessionDescription) -> Result<(), RtcError> {
        self.ensure_open()?;
        description.validate()?;
        match description.kind {
            DescriptionKind::Offer => {
                if self.signaling_state == SignalingState::Closed {
                    return Err(RtcError::InvalidState("connection is closed".to_string()));
                }
                self.signaling_state = SignalingState::HaveLocalOffer;
                self.ice_state = IceState::Gathering;
            }
            DescriptionKind::Answer => {
                if self.signaling_state != SignalingState::HaveRemoteOffer
                    && self.signaling_state != SignalingState::Stable
                {
                    return Err(RtcError::InvalidState(
                        "an answer needs a remote offer".to_string(),
                    ));
                }
                self.signaling_state = SignalingState::Stable;
                self.connection_state = ConnectionState::Connected;
            }
        }
        self.local_description = Some(description);
        Ok(())
    }

    pub fn set_remote_description(
        &mut self,
        description: SessionDescription,
    ) -> Result<(), RtcError> {
        self.ensure_open()?;
        description.validate()?;
        match description.kind {
            DescriptionKind::Offer => {
                self.signaling_state = SignalingState::HaveRemoteOffer;
                self.connection_state = ConnectionState::Connecting;
                self.ice_state = IceState::Gathering;
            }
            DescriptionKind::Answer => {
                if self.signaling_state != SignalingState::HaveLocalOffer
                    && self.signaling_state != SignalingState::Stable
                {
                    return Err(RtcError::InvalidState(
                        "an answer needs a local offer".to_string(),
                    ));
                }
                self.signaling_state = SignalingState::Stable;
                self.connection_state = ConnectionState::Connected;
            }
        }
        self.remote_description = Some(description);
        Ok(())
    }

    /// Record a remote ICE candidate.
    pub fn add_ice_candidate(
        &mut self,
        candidate: &str,
        sdp_mid: Option<&str>,
        sdp_mline_index: Option<u32>,
    ) -> Result<(), RtcError> {
        self.ensure_open()?;
        let trimmed = candidate.trim();
        if trimmed.is_empty() {
            return Err(RtcError::InvalidDescription(
                "ICE candidate is empty".to_string(),
            ));
        }
        self.candidates.push(IceCandidate {
            candidate: trimmed.to_string(),
            sdp_mid: sdp_mid.map(str::to_string),
            sdp_mline_index,
        });
        self.ice_state = IceState::Complete;
        Ok(())
    }

    /// Record a local ICE candidate gathered for this connection.
    pub fn add_local_ice_candidate(
        &mut self,
        candidate: &str,
        sdp_mid: Option<&str>,
        sdp_mline_index: Option<u32>,
    ) -> Result<(), RtcError> {
        self.ensure_open()?;
        let trimmed = candidate.trim();
        if trimmed.is_empty() {
            return Err(RtcError::InvalidDescription(
                "local ICE candidate is empty".to_string(),
            ));
        }
        self.local_candidates.push(IceCandidate {
            candidate: trimmed.to_string(),
            sdp_mid: sdp_mid.map(str::to_string),
            sdp_mline_index,
        });
        self.ice_state = IceState::Gathering;
        Ok(())
    }

    /// Candidate pairs formed from local and remote candidates, highest
    /// priority first (paired by protocol and component).
    pub fn candidate_pairs(&self) -> Vec<IceCandidatePair> {
        let mut pairs = Vec::new();
        for local in &self.local_candidates {
            let Some(local_parsed) = parse_ice_candidate(&local.candidate) else {
                continue;
            };
            for remote in &self.candidates {
                let Some(remote_parsed) = parse_ice_candidate(&remote.candidate) else {
                    continue;
                };
                if local_parsed.protocol != remote_parsed.protocol
                    || local_parsed.component != remote_parsed.component
                {
                    continue;
                }
                pairs.push(IceCandidatePair {
                    local: local.candidate.clone(),
                    remote: remote.candidate.clone(),
                    protocol: local_parsed.protocol.clone(),
                    local_priority: local_parsed.priority,
                    remote_priority: remote_parsed.priority,
                    nominated: false,
                });
            }
        }
        pairs.sort_by(|a, b| {
            (b.local_priority as u64 + b.remote_priority as u64)
                .cmp(&(a.local_priority as u64 + a.remote_priority as u64))
                .then_with(|| a.local.cmp(&b.local))
                .then_with(|| a.remote.cmp(&b.remote))
        });
        pairs
    }

    /// Nominate the highest-priority candidate pair.
    pub fn select_candidate_pair(&mut self) -> Result<IceCandidatePair, RtcError> {
        self.ensure_open()?;
        let mut pairs = self.candidate_pairs();
        if pairs.is_empty() {
            return Err(RtcError::InvalidState(
                "no ICE candidate pair is available".to_string(),
            ));
        }
        let mut pair = pairs.remove(0);
        pair.nominated = true;
        self.selected_pair = Some(pair.clone());
        self.ice_state = IceState::Complete;
        if self.connection_state == ConnectionState::New {
            self.connection_state = ConnectionState::Connecting;
        }
        Ok(pair)
    }

    /// Reset ICE gathering and drop the selected pair.
    pub fn restart_ice(&mut self) -> Result<(), RtcError> {
        self.ensure_open()?;
        self.ice_state = IceState::Gathering;
        self.selected_pair = None;
        Ok(())
    }

    pub fn record_round_trip(&mut self, milliseconds: u32) -> Result<(), RtcError> {
        self.ensure_open()?;
        self.round_trip_ms = Some(milliseconds);
        Ok(())
    }

    /// Current transport and data-channel counters for `getStats()`.
    pub fn stats(&self) -> RtcStats {
        let data_channels_open = self
            .data_channels
            .values()
            .filter(|channel| channel.state == DataChannelState::Open)
            .count();
        RtcStats {
            connection_id: self.id,
            bytes_sent: self.bytes_sent,
            bytes_received: self.bytes_received,
            messages_sent: self.messages_sent,
            messages_received: self.messages_received,
            data_channels_open,
            data_channels_total: self.data_channels.len(),
            local_candidates: self.local_candidates.len(),
            remote_candidates: self.candidates.len(),
            selected_pair: self.selected_pair.clone(),
            round_trip_ms: self.round_trip_ms,
        }
    }

    /// Create a data channel with an explicit reliability configuration.
    pub fn create_data_channel_with_reliability(
        &mut self,
        label: &str,
        reliability: DataChannelReliability,
    ) -> Result<u32, RtcError> {
        reliability.validate()?;
        self.ensure_open()?;
        let label = label.trim();
        if label.is_empty() {
            return Err(RtcError::InvalidLabel);
        }
        let id = self.next_channel;
        self.next_channel = id.wrapping_add(1).max(1);
        let state = if self.signaling_state == SignalingState::Stable
            && self.local_description.is_some()
            && self.remote_description.is_some()
        {
            DataChannelState::Open
        } else {
            DataChannelState::Connecting
        };
        self.data_channels.insert(
            id,
            RtcDataChannel {
                id,
                label: label.to_string(),
                ordered: reliability.ordered,
                max_retransmits: reliability.max_retransmits,
                max_packet_life_time_ms: reliability.max_packet_life_time_ms,
                protocol: reliability.protocol,
                state,
                messages: Vec::new(),
                received: Vec::new(),
                binary_messages: Vec::new(),
                received_binary: Vec::new(),
            },
        );
        Ok(id)
    }

    /// Create a data channel; it opens once the connection is negotiated.
    pub fn create_data_channel(
        &mut self,
        label: &str,
        ordered: bool,
    ) -> Result<u32, RtcError> {
        self.create_data_channel_with_reliability(label, DataChannelReliability::from_ordered(ordered))
    }

    /// Create a DTMF sender on this connection (needs an open connection).
    pub fn create_dtmf_sender(&mut self) -> Result<u32, RtcError> {
        self.ensure_open()?;
        let id = self.next_dtmf_sender.max(1);
        self.next_dtmf_sender = id.wrapping_add(1).max(1);
        self.dtmf_senders.insert(
            id,
            DtmfSender {
                id,
                tones: Vec::new(),
                duration_ms: 100,
                inter_tone_gap_ms: 70,
            },
        );
        Ok(id)
    }

    /// Queue DTMF tones on a sender, validating tone characters and timing.
    pub fn insert_dtmf(
        &mut self,
        sender_id: u32,
        tones: &str,
        duration_ms: u16,
        inter_tone_gap_ms: u16,
    ) -> Result<Vec<String>, RtcError> {
        self.ensure_open()?;
        if duration_ms != 0 && !(40..=6000).contains(&duration_ms) {
            return Err(RtcError::InvalidConfiguration(
                "DTMF duration must be 40..=6000 ms".to_string(),
            ));
        }
        if inter_tone_gap_ms != 0 && !(30..=6000).contains(&inter_tone_gap_ms) {
            return Err(RtcError::InvalidConfiguration(
                "DTMF interToneGap must be 30..=6000 ms".to_string(),
            ));
        }
        let mut queued = Vec::new();
        for ch in tones.chars() {
            if ch.is_whitespace() {
                continue;
            }
            let upper = ch.to_ascii_uppercase();
            if !matches!(upper, '0'..='9' | '#' | '*' | 'A'..='D') {
                return Err(RtcError::InvalidConfiguration(format!(
                    "invalid DTMF tone {ch:?}"
                )));
            }
            queued.push(upper.to_string());
        }
        if queued.is_empty() {
            return Err(RtcError::InvalidConfiguration(
                "DTMF tones must not be empty".to_string(),
            ));
        }
        let sender = self
            .dtmf_senders
            .get_mut(&sender_id)
            .ok_or(RtcError::UnknownDataChannel(sender_id))?;
        sender.duration_ms = if duration_ms == 0 { 100 } else { duration_ms };
        sender.inter_tone_gap_ms = if inter_tone_gap_ms == 0 { 70 } else { inter_tone_gap_ms };
        sender.tones.extend(queued.iter().cloned());
        Ok(queued)
    }

    /// Drain queued tones for a sender (the shim's `toneBuffer`).
    pub fn take_dtmf_tones(&mut self, sender_id: u32) -> Result<Vec<String>, RtcError> {
        let sender = self
            .dtmf_senders
            .get_mut(&sender_id)
            .ok_or(RtcError::UnknownDataChannel(sender_id))?;
        Ok(std::mem::take(&mut sender.tones))
    }

    pub fn dtmf_sender(&self, sender_id: u32) -> Option<DtmfSender> {
        self.dtmf_senders.get(&sender_id).cloned()
    }

    /// Queue a text message on an open data channel.
    pub fn send_data_channel(&mut self, channel_id: u32, message: &str) -> Result<(), RtcError> {
        self.ensure_open()?;
        if message.len() > MAX_DATA_CHANNEL_MESSAGE_BYTES {
            return Err(RtcError::MessageTooLarge(message.len()));
        }
        let channel = self
            .data_channels
            .get_mut(&channel_id)
            .ok_or(RtcError::UnknownDataChannel(channel_id))?;
        if channel.state != DataChannelState::Open {
            return Err(RtcError::InvalidState(format!(
                "data channel is {}",
                channel.state.as_str()
            )));
        }
        channel.messages.push(message.to_string());
        self.messages_sent += 1;
        self.bytes_sent += message.len() as u64;
        Ok(())
    }

    /// Deliver a text message into an open data channel's receive queue.
    pub fn receive_data_channel(&mut self, channel_id: u32, message: &str) -> Result<(), RtcError> {
        self.ensure_open()?;
        if message.len() > MAX_DATA_CHANNEL_MESSAGE_BYTES {
            return Err(RtcError::MessageTooLarge(message.len()));
        }
        let channel = self
            .data_channels
            .get_mut(&channel_id)
            .ok_or(RtcError::UnknownDataChannel(channel_id))?;
        if channel.state != DataChannelState::Open {
            return Err(RtcError::InvalidState(format!(
                "data channel is {}",
                channel.state.as_str()
            )));
        }
        channel.received.push(message.to_string());
        self.messages_received += 1;
        self.bytes_received += message.len() as u64;
        Ok(())
    }

    /// Queue a binary message on an open data channel.
    pub fn send_data_channel_binary(
        &mut self,
        channel_id: u32,
        payload: &[u8],
    ) -> Result<(), RtcError> {
        self.ensure_open()?;
        if payload.len() > MAX_DATA_CHANNEL_MESSAGE_BYTES {
            return Err(RtcError::MessageTooLarge(payload.len()));
        }
        let channel = self
            .data_channels
            .get_mut(&channel_id)
            .ok_or(RtcError::UnknownDataChannel(channel_id))?;
        if channel.state != DataChannelState::Open {
            return Err(RtcError::InvalidState(format!(
                "data channel is {}",
                channel.state.as_str()
            )));
        }
        channel.binary_messages.push(payload.to_vec());
        self.messages_sent += 1;
        self.bytes_sent += payload.len() as u64;
        Ok(())
    }

    /// Deliver a binary message into an open data channel's receive queue.
    pub fn receive_data_channel_binary(
        &mut self,
        channel_id: u32,
        payload: &[u8],
    ) -> Result<(), RtcError> {
        self.ensure_open()?;
        if payload.len() > MAX_DATA_CHANNEL_MESSAGE_BYTES {
            return Err(RtcError::MessageTooLarge(payload.len()));
        }
        let channel = self
            .data_channels
            .get_mut(&channel_id)
            .ok_or(RtcError::UnknownDataChannel(channel_id))?;
        if channel.state != DataChannelState::Open {
            return Err(RtcError::InvalidState(format!(
                "data channel is {}",
                channel.state.as_str()
            )));
        }
        channel.received_binary.push(payload.to_vec());
        self.messages_received += 1;
        self.bytes_received += payload.len() as u64;
        Ok(())
    }

    /// Drain the pending received binary messages for a data channel.
    pub fn take_data_channel_binary_messages(
        &mut self,
        channel_id: u32,
    ) -> Result<Vec<Vec<u8>>, RtcError> {
        let channel = self
            .data_channels
            .get_mut(&channel_id)
            .ok_or(RtcError::UnknownDataChannel(channel_id))?;
        Ok(std::mem::take(&mut channel.received_binary))
    }

    /// Drain the pending received messages for a data channel.
    pub fn take_data_channel_messages(&mut self, channel_id: u32) -> Result<Vec<String>, RtcError> {
        let channel = self
            .data_channels
            .get_mut(&channel_id)
            .ok_or(RtcError::UnknownDataChannel(channel_id))?;
        Ok(std::mem::take(&mut channel.received))
    }

    /// Bytes queued for sending on a data channel.
    pub fn buffered_amount(&self, channel_id: u32) -> Result<usize, RtcError> {
        let channel = self
            .data_channels
            .get(&channel_id)
            .ok_or(RtcError::UnknownDataChannel(channel_id))?;
        let text: usize = channel.messages.iter().map(|message| message.len()).sum();
        let binary: usize = channel
            .binary_messages
            .iter()
            .map(|payload| payload.len())
            .sum();
        Ok(text + binary)
    }

    fn channel_state_json(&self, channel_id: u32) -> Result<String, RtcError> {
        let channel = self
            .data_channels
            .get(&channel_id)
            .ok_or(RtcError::UnknownDataChannel(channel_id))?;
        Ok(format!(
            "{{\"id\":{},\"label\":{},\"ordered\":{},\"readyState\":\"{}\",\
             \"bufferedAmount\":{},\"received\":{},\"receivedBinary\":{},\
             \"maxRetransmits\":{},\"maxPacketLifeTime\":{},\"protocol\":{}}}",
            channel.id,
            json_quote(&channel.label),
            channel.ordered,
            channel.state.as_str(),
            channel
                .messages
                .iter()
                .map(|message| message.len())
                .sum::<usize>()
                + channel
                    .binary_messages
                    .iter()
                    .map(|payload| payload.len())
                    .sum::<usize>(),
            channel.received.len(),
            channel.received_binary.len(),
            channel
                .max_retransmits
                .map(|v| v.to_string())
                .unwrap_or_else(|| "null".to_string()),
            channel
                .max_packet_life_time_ms
                .map(|v| v.to_string())
                .unwrap_or_else(|| "null".to_string()),
            json_quote(&channel.protocol)
        ))
    }

    pub fn close_data_channel(&mut self, channel_id: u32) -> bool {
        match self.data_channels.get_mut(&channel_id) {
            Some(channel) => {
                channel.state = DataChannelState::Closed;
                true
            }
            None => false,
        }
    }

    /// Close the connection and every data channel it owns.
    pub fn close(&mut self) {
        self.signaling_state = SignalingState::Closed;
        self.ice_state = IceState::Closed;
        self.connection_state = ConnectionState::Closed;
        for channel in self.data_channels.values_mut() {
            channel.state = DataChannelState::Closed;
        }
    }

    fn state_json(&self) -> String {
        format!(
            "{{\"id\":{},\"signalingState\":\"{}\",\"iceState\":\"{}\",\
             \"connectionState\":\"{}\",\"localDescription\":{},\"remoteDescription\":{},\
             \"candidates\":{},\"channels\":{}}}",
            self.id,
            self.signaling_state.as_str(),
            self.ice_state.as_str(),
            self.connection_state.as_str(),
            self.local_description.is_some(),
            self.remote_description.is_some(),
            self.candidates.len(),
            self.data_channels.len()
        )
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaptureKind {
    UserMedia,
    DisplayMedia,
}

impl CaptureKind {
    pub fn as_str(self) -> &'static str {
        match self {
            CaptureKind::UserMedia => "user",
            CaptureKind::DisplayMedia => "display",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CaptureConstraints {
    pub audio: bool,
    pub video: bool,
    pub width: u32,
    pub height: u32,
    pub frame_rate: u32,
}

impl Default for CaptureConstraints {
    fn default() -> CaptureConstraints {
        CaptureConstraints {
            audio: true,
            video: true,
            width: 640,
            height: 480,
            frame_rate: 30,
        }
    }
}

impl CaptureConstraints {
    pub fn audio_only() -> CaptureConstraints {
        CaptureConstraints {
            audio: true,
            video: false,
            ..CaptureConstraints::default()
        }
    }

    pub fn video_only(width: u32, height: u32, frame_rate: u32) -> CaptureConstraints {
        CaptureConstraints {
            audio: false,
            video: true,
            width,
            height,
            frame_rate,
        }
    }

    fn validate(&self) -> Result<(), RtcError> {
        if !self.audio && !self.video {
            return Err(RtcError::InvalidConstraint(
                "at least audio or video is required".to_string(),
            ));
        }
        if self.video {
            if self.width == 0 || self.width > MAX_CAPTURE_WIDTH {
                return Err(RtcError::InvalidConstraint(format!(
                    "width must be 1..={MAX_CAPTURE_WIDTH}"
                )));
            }
            if self.height == 0 || self.height > MAX_CAPTURE_HEIGHT {
                return Err(RtcError::InvalidConstraint(format!(
                    "height must be 1..={MAX_CAPTURE_HEIGHT}"
                )));
            }
            if self.frame_rate == 0 || self.frame_rate > MAX_CAPTURE_FRAME_RATE {
                return Err(RtcError::InvalidConstraint(format!(
                    "frameRate must be 1..={MAX_CAPTURE_FRAME_RATE}"
                )));
            }
        }
        Ok(())
    }
}

/// Host capture grant consulted on each capture request: the per-origin
/// permission decision behind `getUserMedia`/`getDisplayMedia`. A hub with a
/// grant installed asks it for every capture; without one the page-level
/// `allow_capture` flag decides.
pub trait CaptureGrant: std::fmt::Debug + Send + Sync {
    fn authorize(
        &self,
        kind: CaptureKind,
        constraints: &CaptureConstraints,
    ) -> Result<(), RtcError>;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrackKind {
    Audio,
    Video,
}

impl TrackKind {
    pub fn as_str(self) -> &'static str {
        match self {
            TrackKind::Audio => "audio",
            TrackKind::Video => "video",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CaptureTrack {
    pub id: u32,
    pub kind: TrackKind,
    pub label: String,
    pub enabled: bool,
    pub muted: bool,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub frame_rate: Option<u32>,
}

/// One fake RGBA frame handed to the `jawn-video`/`jawn-audio` seam.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CaptureFrame {
    pub track_id: u32,
    pub width: u32,
    pub height: u32,
    pub frame_index: u64,
    /// Row-major RGBA bytes (`width * height * 4`).
    pub pixels: Vec<u8>,
}

/// Cap on the fake capture frame buffer so a huge constraint cannot allocate
/// an unbounded frame.
pub const MAX_CAPTURE_FRAME_PIXELS: usize = 2_000_000;

#[derive(Debug, Default)]
struct RtcHubState {
    next_connection: u32,
    connections: BTreeMap<u32, RtcConnection>,
    next_track: u32,
    tracks: BTreeMap<u32, CaptureTrack>,
    capture_granted: bool,
    grant: Option<Arc<dyn CaptureGrant>>,
    transport: Option<Box<dyn RtcTransport>>,
}

/// A message handed to the native RTC transport seam.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TransportSend {
    pub connection: u32,
    pub channel: u32,
    pub message: String,
}

/// The native transport seam for data-channel traffic.
///
/// The default hub has no transport (messages queue on the channel only). A
/// host installs a transport to forward sends and connection closes to the
/// native backend; `RecordingRtcTransport` is the test fake.
pub trait RtcTransport: std::fmt::Debug + Send {
    fn send(&mut self, connection: u32, channel: u32, message: &str);
    fn close(&mut self, connection: u32);
}

/// A recording transport fake for tests.
#[derive(Clone, Debug, Default)]
pub struct RecordingRtcTransport {
    sent: Arc<Mutex<Vec<TransportSend>>>,
    closed: Arc<Mutex<Vec<u32>>>,
}

impl RecordingRtcTransport {
    pub fn new() -> RecordingRtcTransport {
        RecordingRtcTransport::default()
    }

    pub fn sent(&self) -> Vec<TransportSend> {
        self.sent.lock().map(|list| list.clone()).unwrap_or_default()
    }

    pub fn closed(&self) -> Vec<u32> {
        self.closed.lock().map(|list| list.clone()).unwrap_or_default()
    }
}

impl RtcTransport for RecordingRtcTransport {
    fn send(&mut self, connection: u32, channel: u32, message: &str) {
        if let Ok(mut list) = self.sent.lock() {
            list.push(TransportSend {
                connection,
                channel,
                message: message.to_string(),
            });
        }
    }

    fn close(&mut self, connection: u32) {
        if let Ok(mut list) = self.closed.lock() {
            list.push(connection);
        }
    }
}

/// Per-page RTC connections and capture tracks; clones share the same state.
#[derive(Clone, Debug, Default)]
pub struct RtcHub {
    inner: Arc<Mutex<RtcHubState>>,
}

impl RtcHub {
    pub fn new() -> RtcHub {
        RtcHub::default()
    }

    fn lock(&self) -> MutexGuard<'_, RtcHubState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn create_connection(&self) -> u32 {
        let mut state = self.lock();
        let id = state.next_connection.max(1);
        state.next_connection = id.wrapping_add(1).max(1);
        state.connections.insert(id, RtcConnection::new(id));
        id
    }

    pub fn connection(&self, id: u32) -> Option<RtcConnection> {
        self.lock().connections.get(&id).cloned()
    }

    fn with_connection<R>(
        &self,
        id: u32,
        f: impl FnOnce(&mut RtcConnection) -> Result<R, RtcError>,
    ) -> Result<R, RtcError> {
        let mut state = self.lock();
        let connection = state
            .connections
            .get_mut(&id)
            .ok_or(RtcError::UnknownConnection(id))?;
        f(connection)
    }

    pub fn create_offer(&self, id: u32) -> Result<SessionDescription, RtcError> {
        self.with_connection(id, |connection| connection.create_offer())
    }

    pub fn create_answer(&self, id: u32) -> Result<SessionDescription, RtcError> {
        self.with_connection(id, |connection| connection.create_answer())
    }

    pub fn set_local_description(
        &self,
        id: u32,
        kind: DescriptionKind,
        sdp: &str,
    ) -> Result<(), RtcError> {
        self.with_connection(id, |connection| {
            connection.set_local_description(SessionDescription {
                kind,
                sdp: sdp.to_string(),
            })
        })
    }

    pub fn set_remote_description(
        &self,
        id: u32,
        kind: DescriptionKind,
        sdp: &str,
    ) -> Result<(), RtcError> {
        self.with_connection(id, |connection| {
            connection.set_remote_description(SessionDescription {
                kind,
                sdp: sdp.to_string(),
            })
        })
    }

    pub fn add_ice_candidate(
        &self,
        id: u32,
        candidate: &str,
        sdp_mid: Option<&str>,
        sdp_mline_index: Option<u32>,
    ) -> Result<(), RtcError> {
        self.with_connection(id, |connection| {
            connection.add_ice_candidate(candidate, sdp_mid, sdp_mline_index)
        })
    }

    pub fn add_local_ice_candidate(
        &self,
        id: u32,
        candidate: &str,
        sdp_mid: Option<&str>,
        sdp_mline_index: Option<u32>,
    ) -> Result<(), RtcError> {
        self.with_connection(id, |connection| {
            connection.add_local_ice_candidate(candidate, sdp_mid, sdp_mline_index)
        })
    }

    pub fn candidate_pairs(&self, id: u32) -> Result<Vec<IceCandidatePair>, RtcError> {
        self.with_connection(id, |connection| Ok(connection.candidate_pairs()))
    }

    pub fn select_candidate_pair(&self, id: u32) -> Result<IceCandidatePair, RtcError> {
        self.with_connection(id, |connection| connection.select_candidate_pair())
    }

    pub fn restart_ice(&self, id: u32) -> Result<(), RtcError> {
        self.with_connection(id, |connection| connection.restart_ice())
    }

    pub fn record_round_trip(&self, id: u32, milliseconds: u32) -> Result<(), RtcError> {
        self.with_connection(id, |connection| connection.record_round_trip(milliseconds))
    }

    pub fn stats(&self, id: u32) -> Result<RtcStats, RtcError> {
        self.with_connection(id, |connection| Ok(connection.stats()))
    }

    pub fn stats_json(&self, id: u32) -> Result<String, RtcError> {
        self.with_connection(id, |connection| Ok(connection.stats().to_json()))
    }

    pub fn create_data_channel(
        &self,
        id: u32,
        label: &str,
        ordered: bool,
    ) -> Result<u32, RtcError> {
        self.with_connection(id, |connection| {
            connection.create_data_channel(label, ordered)
        })
    }

    pub fn send_data_channel(
        &self,
        id: u32,
        channel_id: u32,
        message: &str,
    ) -> Result<(), RtcError> {
        self.with_connection(id, |connection| {
            connection.send_data_channel(channel_id, message)
        })?;
        let mut state = self.lock();
        if let Some(transport) = state.transport.as_mut() {
            transport.send(id, channel_id, message);
        }
        Ok(())
    }

    pub fn create_data_channel_with_reliability(
        &self,
        id: u32,
        label: &str,
        reliability: DataChannelReliability,
    ) -> Result<u32, RtcError> {
        self.with_connection(id, |connection| {
            connection.create_data_channel_with_reliability(label, reliability)
        })
    }

    pub fn create_dtmf_sender(&self, id: u32) -> Result<u32, RtcError> {
        self.with_connection(id, |connection| connection.create_dtmf_sender())
    }

    pub fn insert_dtmf(
        &self,
        id: u32,
        sender_id: u32,
        tones: &str,
        duration_ms: u16,
        inter_tone_gap_ms: u16,
    ) -> Result<Vec<String>, RtcError> {
        self.with_connection(id, |connection| {
            connection.insert_dtmf(sender_id, tones, duration_ms, inter_tone_gap_ms)
        })
    }

    pub fn take_dtmf_tones(&self, id: u32, sender_id: u32) -> Result<Vec<String>, RtcError> {
        self.with_connection(id, |connection| connection.take_dtmf_tones(sender_id))
    }

    pub fn dtmf_sender(&self, id: u32, sender_id: u32) -> Option<DtmfSender> {
        self.connection(id).and_then(|c| c.dtmf_sender(sender_id))
    }

    pub fn set_transport(&self, transport: Box<dyn RtcTransport>) {
        self.lock().transport = Some(transport);
    }

    pub fn clear_transport(&self) {
        self.lock().transport = None;
    }

    pub fn receive_data_channel(
        &self,
        id: u32,
        channel_id: u32,
        message: &str,
    ) -> Result<(), RtcError> {
        self.with_connection(id, |connection| {
            connection.receive_data_channel(channel_id, message)
        })
    }

    pub fn send_data_channel_binary(
        &self,
        id: u32,
        channel_id: u32,
        payload: &[u8],
    ) -> Result<(), RtcError> {
        self.with_connection(id, |connection| {
            connection.send_data_channel_binary(channel_id, payload)
        })
    }

    pub fn receive_data_channel_binary(
        &self,
        id: u32,
        channel_id: u32,
        payload: &[u8],
    ) -> Result<(), RtcError> {
        self.with_connection(id, |connection| {
            connection.receive_data_channel_binary(channel_id, payload)
        })
    }

    pub fn take_data_channel_binary_messages(
        &self,
        id: u32,
        channel_id: u32,
    ) -> Result<Vec<Vec<u8>>, RtcError> {
        self.with_connection(id, |connection| {
            connection.take_data_channel_binary_messages(channel_id)
        })
    }

    pub fn take_data_channel_messages(
        &self,
        id: u32,
        channel_id: u32,
    ) -> Result<Vec<String>, RtcError> {
        self.with_connection(id, |connection| {
            connection.take_data_channel_messages(channel_id)
        })
    }

    pub fn buffered_amount(&self, id: u32, channel_id: u32) -> Result<usize, RtcError> {
        self.with_connection(id, |connection| connection.buffered_amount(channel_id))
    }

    pub fn channel_state(&self, id: u32, channel_id: u32) -> Result<String, RtcError> {
        self.with_connection(id, |connection| connection.channel_state_json(channel_id))
    }

    pub fn close_connection(&self, id: u32) -> bool {
        let mut state = self.lock();
        let closed = match state.connections.get_mut(&id) {
            Some(connection) => {
                connection.close();
                true
            }
            None => false,
        };
        if closed {
            if let Some(transport) = state.transport.as_mut() {
                transport.close(id);
            }
        }
        closed
    }

    /// Grant the host capture permission for this page.
    pub fn allow_capture(&self) {
        self.lock().capture_granted = true;
    }

    pub fn revoke_capture(&self) {
        self.lock().capture_granted = false;
    }

    pub fn is_capture_allowed(&self) -> bool {
        self.lock().capture_granted
    }

    /// Install (or clear) the host capture grant consulted on each capture.
    pub fn set_capture_grant(&self, grant: Option<Arc<dyn CaptureGrant>>) {
        self.lock().grant = grant;
    }

    /// Ask the page-level flag or the installed host capture grant whether a
    /// capture of `kind` with `constraints` is allowed.
    fn check_capture_grant(
        &self,
        kind: CaptureKind,
        constraints: &CaptureConstraints,
    ) -> Result<(), RtcError> {
        if self.is_capture_allowed() {
            return Ok(());
        }
        let grant = self.lock().grant.clone();
        match grant {
            Some(grant) => grant.authorize(kind, constraints),
            None => Err(RtcError::CaptureDenied(kind.as_str().to_string())),
        }
    }

    /// Capture fake tracks after the host granted permission.
    pub fn capture(
        &self,
        kind: CaptureKind,
        constraints: &CaptureConstraints,
    ) -> Result<Vec<CaptureTrack>, RtcError> {
        self.check_capture_grant(kind, constraints)?;
        constraints.validate()?;
        let mut state = self.lock();
        let mut tracks = Vec::new();
        let mut push = |state: &mut RtcHubState, track_kind: TrackKind, label: &str,
                        width: Option<u32>, height: Option<u32>, frame_rate: Option<u32>| {
            let id = state.next_track.max(1);
            state.next_track = id.wrapping_add(1).max(1);
            let track = CaptureTrack {
                id,
                kind: track_kind,
                label: label.to_string(),
                enabled: true,
                muted: false,
                width,
                height,
                frame_rate,
            };
            state.tracks.insert(id, track.clone());
            tracks.push(track);
        };
        if constraints.audio {
            let label = match kind {
                CaptureKind::UserMedia => "fake-microphone",
                CaptureKind::DisplayMedia => "fake-display-audio",
            };
            push(&mut state, TrackKind::Audio, label, None, None, None);
        }
        if constraints.video {
            let label = match kind {
                CaptureKind::UserMedia => "fake-camera",
                CaptureKind::DisplayMedia => "fake-display",
            };
            push(
                &mut state,
                TrackKind::Video,
                label,
                Some(constraints.width),
                Some(constraints.height),
                Some(constraints.frame_rate),
            );
        }
        Ok(tracks)
    }

    pub fn get_user_media(
        &self,
        constraints: &CaptureConstraints,
    ) -> Result<Vec<CaptureTrack>, RtcError> {
        self.capture(CaptureKind::UserMedia, constraints)
    }

    pub fn get_display_media(
        &self,
        constraints: &CaptureConstraints,
    ) -> Result<Vec<CaptureTrack>, RtcError> {
        self.capture(CaptureKind::DisplayMedia, constraints)
    }

    pub fn tracks(&self) -> Vec<CaptureTrack> {
        self.lock().tracks.values().cloned().collect()
    }

    pub fn track(&self, id: u32) -> Option<CaptureTrack> {
        self.lock().tracks.get(&id).cloned()
    }

    pub fn stop_track(&self, id: u32) -> bool {
        self.lock().tracks.remove(&id).is_some()
    }

    pub fn set_track_enabled(&self, id: u32, enabled: bool) -> bool {
        match self.lock().tracks.get_mut(&id) {
            Some(track) => {
                track.enabled = enabled;
                true
            }
            None => false,
        }
    }

    pub fn set_track_muted(&self, id: u32, muted: bool) -> bool {
        match self.lock().tracks.get_mut(&id) {
            Some(track) => {
                track.muted = muted;
                true
            }
            None => false,
        }
    }

    /// Produce a deterministic fake RGBA frame for a video capture track.
    pub fn capture_frame(&self, track_id: u32, frame_index: u64) -> Result<CaptureFrame, RtcError> {
        let track = self
            .track(track_id)
            .ok_or(RtcError::UnknownTrack(track_id))?;
        if track.kind != TrackKind::Video {
            return Err(RtcError::InvalidConstraint(
                "audio capture track has no video frame".to_string(),
            ));
        }
        let width = track.width.unwrap_or(640);
        let height = track.height.unwrap_or(480);
        if width == 0 || height == 0 || (width as usize).saturating_mul(height as usize) > MAX_CAPTURE_FRAME_PIXELS {
            return Err(RtcError::InvalidConstraint(
                "capture frame dimensions are out of range".to_string(),
            ));
        }
        let mut pixels = Vec::with_capacity(width as usize * height as usize * 4);
        for y in 0..height {
            for x in 0..width {
                let r = (x * 255 / width) as u8;
                let g = (y * 255 / height) as u8;
                let b = ((frame_index.wrapping_mul(17) + x as u64 + y as u64) & 0xff) as u8;
                pixels.extend_from_slice(&[r, g, b, 255]);
            }
        }
        Ok(CaptureFrame {
            track_id,
            width,
            height,
            frame_index,
            pixels,
        })
    }

    /// Register the `__jawn_rtc_*` host functions and evaluate
    /// `JAWNOS_RTC_SHIM_JS`, with no host capture grant (the page-level
    /// `allow_capture` flag decides capture).
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        self.install_host_functions_with_grant(runtime, None)
    }

    /// Register the `__jawn_rtc_*` host functions and evaluate
    /// `JAWNOS_RTC_SHIM_JS`, wiring a host capture grant per origin.
    pub fn install_host_functions_with_grant(
        &self,
        runtime: &mut dyn JsRuntime,
        grant: Option<Arc<dyn CaptureGrant>>,
    ) -> Result<(), JsError> {
        self.set_capture_grant(grant);
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_create",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(hub.create_connection() as f64)))),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_state",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let connection = hub
                    .connection(id)
                    .ok_or_else(|| JsError::new(format!("unknown RTC connection {id}")))?;
                Ok(JsValue::String(connection.state_json()))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_create_offer",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let description = hub
                    .create_offer(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(description.sdp))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_create_answer",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let description = hub
                    .create_answer(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(description.sdp))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_set_local_description",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let kind = description_kind(args.get(1))?;
                let sdp = string_arg(args.get(2), "RTC local description")?;
                hub.set_local_description(id, kind, &sdp)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_set_remote_description",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let kind = description_kind(args.get(1))?;
                let sdp = string_arg(args.get(2), "RTC remote description")?;
                hub.set_remote_description(id, kind, &sdp)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_add_ice_candidate",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let candidate = string_arg(args.get(1), "ICE candidate")?;
                let mid = args
                    .get(2)
                    .and_then(JsValue::as_str)
                    .filter(|text| !text.is_empty());
                let index = args
                    .get(3)
                    .and_then(JsValue::as_f64)
                    .filter(|value| *value >= 0.0 && *value <= u32::MAX as f64)
                    .map(|value| value as u32);
                hub.add_ice_candidate(id, &candidate, mid, index)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_add_local_candidate",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let candidate = string_arg(args.get(1), "local ICE candidate")?;
                let mid = args
                    .get(2)
                    .and_then(JsValue::as_str)
                    .filter(|text| !text.is_empty());
                let index = args
                    .get(3)
                    .and_then(JsValue::as_f64)
                    .filter(|value| *value >= 0.0 && *value <= u32::MAX as f64)
                    .map(|value| value as u32);
                hub.add_local_ice_candidate(id, &candidate, mid, index)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_candidate_pairs",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let pairs = hub
                    .candidate_pairs(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let text: Vec<String> = pairs.iter().map(IceCandidatePair::to_json).collect();
                Ok(JsValue::String(format!("[{}]", text.join(","))))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_select_pair",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let pair = hub
                    .select_candidate_pair(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(pair.to_json()))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_restart_ice",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                hub.restart_ice(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_record_rtt",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let milliseconds = u32_arg(args.get(1), "round-trip ms")?;
                hub.record_round_trip(id, milliseconds)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_stats",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let stats = hub
                    .stats_json(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(stats))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_create_data_channel",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let label = string_arg(args.get(1), "data channel label")?;
                let ordered = args.get(2).and_then(JsValue::as_bool).unwrap_or(true);
                let channel = hub
                    .create_data_channel(id, &label, ordered)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(channel as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_create_data_channel_reliable",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let label = string_arg(args.get(1), "data channel label")?;
                let ordered = args.get(2).and_then(JsValue::as_bool).unwrap_or(true);
                let max_retransmits = optional_u32(args.get(3)).map(|v| v.min(u16::MAX as u32) as u16);
                let max_packet_life_time_ms =
                    optional_u32(args.get(4)).map(|v| v.min(u16::MAX as u32) as u16);
                let protocol = args
                    .get(5)
                    .and_then(JsValue::as_str)
                    .unwrap_or("")
                    .to_string();
                let reliability = DataChannelReliability {
                    ordered,
                    max_retransmits,
                    max_packet_life_time_ms,
                    protocol,
                };
                let channel = hub
                    .create_data_channel_with_reliability(id, &label, reliability)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(channel as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_create_dtmf_sender",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let sender = hub
                    .create_dtmf_sender(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(sender as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_insert_dtmf",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let sender = u32_arg(args.get(1), "dtmf sender id")?;
                let tones = string_arg(args.get(2), "dtmf tones")?;
                let duration = optional_u32(args.get(3)).unwrap_or(100) as u16;
                let gap = optional_u32(args.get(4)).unwrap_or(70) as u16;
                hub.insert_dtmf(id, sender, &tones, duration, gap)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_take_dtmf_tones",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let sender = u32_arg(args.get(1), "dtmf sender id")?;
                let tones = hub
                    .take_dtmf_tones(id, sender)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(messages_json(&tones)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_send_data",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let channel = u32_arg(args.get(1), "data channel id")?;
                let message = string_arg(args.get(2), "data channel message")?;
                hub.send_data_channel(id, channel, &message)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_close",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                Ok(JsValue::Bool(hub.close_connection(id)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_capture",
            crate::hardening::guard_host(Box::new(move |args| {
                let kind = match string_arg(args.first(), "capture kind")?
                    .trim()
                    .to_ascii_lowercase()
                    .as_str()
                {
                    "display" => CaptureKind::DisplayMedia,
                    "user" => CaptureKind::UserMedia,
                    other => {
                        return Err(JsError::new(format!(
                            "unknown capture kind {other:?}"
                        )))
                    }
                };
                let audio = args.get(1).and_then(JsValue::as_bool).unwrap_or(true);
                let video = args.get(2).and_then(JsValue::as_bool).unwrap_or(true);
                let width = optional_u32(args.get(3)).unwrap_or(640);
                let height = optional_u32(args.get(4)).unwrap_or(480);
                let frame_rate = optional_u32(args.get(5)).unwrap_or(30);
                let constraints = CaptureConstraints {
                    audio,
                    video,
                    width,
                    height,
                    frame_rate,
                };
                let tracks = hub.capture(kind, &constraints).map_err(|error| {
                    let message = error.to_string();
                    if matches!(error, RtcError::CaptureDenied(_)) {
                        JsError::with_name("NotAllowedError", message)
                    } else {
                        JsError::new(message)
                    }
                })?;
                Ok(JsValue::String(tracks_json(&tracks)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_channel_state",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let channel = u32_arg(args.get(1), "data channel id")?;
                let state = hub
                    .channel_state(id, channel)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(state))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_receive_data",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let channel = u32_arg(args.get(1), "data channel id")?;
                let message = string_arg(args.get(2), "data channel message")?;
                hub.receive_data_channel(id, channel, &message)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_take_messages",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let channel = u32_arg(args.get(1), "data channel id")?;
                let messages = hub
                    .take_data_channel_messages(id, channel)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(messages_json(&messages)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_send_binary",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let channel = u32_arg(args.get(1), "data channel id")?;
                let text = string_arg(args.get(2), "binary data channel payload")?;
                let payload = crate::pins::decode_base64(&text)
                    .ok_or_else(|| JsError::new("binary data channel payload is not base64"))?;
                hub.send_data_channel_binary(id, channel, &payload)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_receive_binary",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let channel = u32_arg(args.get(1), "data channel id")?;
                let text = string_arg(args.get(2), "binary data channel payload")?;
                let payload = crate::pins::decode_base64(&text)
                    .ok_or_else(|| JsError::new("binary data channel payload is not base64"))?;
                hub.receive_data_channel_binary(id, channel, &payload)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_take_binary_messages",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "rtc connection id")?;
                let channel = u32_arg(args.get(1), "data channel id")?;
                let messages = hub
                    .take_data_channel_binary_messages(id, channel)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(binary_messages_json(&messages)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_capture_frame",
            crate::hardening::guard_host(Box::new(move |args| {
                let track = u32_arg(args.first(), "capture track id")?;
                let frame_index = args
                    .get(1)
                    .and_then(JsValue::as_f64)
                    .filter(|value| *value >= 0.0)
                    .unwrap_or(0.0) as u64;
                let frame = hub
                    .capture_frame(track, frame_index)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let data = crate::pins::base64_encode(&frame.pixels);
                Ok(JsValue::String(format!(
                    "{{\"trackId\":{},\"width\":{},\"height\":{},\"frame\":{},\"data\":\"{}\"}}",
                    frame.track_id, frame.width, frame.height, frame.frame_index, data
                )))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_track_enabled",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "capture track id")?;
                let enabled = args.get(1).and_then(JsValue::as_bool).unwrap_or(true);
                Ok(JsValue::Bool(hub.set_track_enabled(id, enabled)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_track_muted",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "capture track id")?;
                let muted = args.get(1).and_then(JsValue::as_bool).unwrap_or(false);
                Ok(JsValue::Bool(hub.set_track_muted(id, muted)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_stop_track",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = u32_arg(args.first(), "capture track id")?;
                Ok(JsValue::Bool(hub.stop_track(id)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_rtc_tracks",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::String(tracks_json(&hub.tracks()))))),
        )?;
        runtime.eval(JAWNOS_RTC_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript shims for `RTCPeerConnection` and capture over `__jawn_rtc_*`.
pub const JAWNOS_RTC_SHIM_JS: &str = r#"
(function () {
  function promise(fn) {
    try { return Promise.resolve(fn()); }
    catch (error) { return Promise.reject(error); }
  }
  function base64FromBytes(bytes) {
    var alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var out = "";
    for (var i = 0; i < bytes.length; i += 3) {
      var b0 = bytes[i] & 255;
      var b1 = i + 1 < bytes.length ? (bytes[i + 1] & 255) : 0;
      var b2 = i + 2 < bytes.length ? (bytes[i + 2] & 255) : 0;
      out += alphabet.charAt(b0 >> 2);
      out += alphabet.charAt(((b0 & 3) << 4) | (b1 >> 4));
      out += i + 1 < bytes.length
        ? alphabet.charAt(((b1 & 15) << 2) | (b2 >> 6)) : "=";
      out += i + 2 < bytes.length ? alphabet.charAt(b2 & 63) : "=";
    }
    return out;
  }
  function base64FromData(data) {
    if (data === null || data === undefined) { return ""; }
    if (typeof data === "string") { return data; }
    if (typeof Uint8Array !== "undefined") {
      if (typeof data.byteLength === "number" && typeof data.length !== "number") {
        return base64FromBytes(new Uint8Array(data));
      }
      if (data instanceof Uint8Array) { return base64FromBytes(data); }
    }
    return base64FromBytes(data);
  }
  function bytesFromBase64(text) {
    var alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var lookup = {};
    for (var index = 0; index < alphabet.length; index += 1) {
      lookup[alphabet.charAt(index)] = index;
    }
    var clean = String(text);
    while (clean.length > 0 && clean.charAt(clean.length - 1) === "=") {
      clean = clean.substring(0, clean.length - 1);
    }
    var bytes = [];
    var value = 0;
    var bits = 0;
    for (var i = 0; i < clean.length; i += 1) {
      var digit = lookup[clean.charAt(i)];
      if (digit === undefined) { continue; }
      value = (value << 6) | digit;
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        bytes.push((value >> bits) & 255);
      }
    }
    if (typeof Uint8Array !== "undefined") { return new Uint8Array(bytes); }
    return bytes;
  }
  function listen(target, type, fn, options) {
    if (typeof fn !== "function") { return; }
    var key = String(type).toLowerCase();
    if (!target._listeners[key]) { target._listeners[key] = []; }
    target._listeners[key].push({ fn: fn, once: !!(options && options.once) });
  }
  function unlisten(target, type, fn) {
    var list = target._listeners[String(type).toLowerCase()];
    if (!list) { return; }
    target._listeners[String(type).toLowerCase()] = list.filter(function (entry) {
      return entry.fn !== fn;
    });
  }
  function emit(target, type, event) {
    var key = String(type).toLowerCase();
    event.type = key;
    event.target = target;
    var property = "on" + key;
    if (typeof target[property] === "function") { target[property].call(target, event); }
    var list = (target._listeners[key] || []).slice();
    for (var i = 0; i < list.length; i++) {
      list[i].fn.call(target, event);
      if (list[i].once) { unlisten(target, key, list[i].fn); }
    }
  }
  function RTCPeerConnection(configuration) {
    this._id = Number(__jawn_rtc_create());
    this._listeners = {};
    this._channels = {};
    this._configuration = configuration || {};
    this.localDescription = null;
    this.remoteDescription = null;
    this.signalingState = "stable";
    this.iceConnectionState = "new";
    this.connectionState = "new";
    this.onicecandidate = null;
    this.ondatachannel = null;
    this.onconnectionstatechange = null;
    this.oniceconnectionstatechange = null;
  }
  RTCPeerConnection.prototype = {
    createOffer: function () {
      var self = this;
      return promise(function () {
        return { type: "offer", sdp: String(__jawn_rtc_create_offer(self._id)) };
      });
    },
    createAnswer: function () {
      var self = this;
      return promise(function () {
        return { type: "answer", sdp: String(__jawn_rtc_create_answer(self._id)) };
      });
    },
    setLocalDescription: function (description) {
      var self = this;
      return promise(function () {
        var type = String(description && description.type || "offer");
        __jawn_rtc_set_local_description(self._id, type, String(description && description.sdp || ""));
        self.localDescription = { type: type, sdp: String(description && description.sdp || "") };
        self.signalingState = type === "offer" ? "have-local-offer" : "stable";
      });
    },
    setRemoteDescription: function (description) {
      var self = this;
      return promise(function () {
        var type = String(description && description.type || "offer");
        __jawn_rtc_set_remote_description(self._id, type, String(description && description.sdp || ""));
        self.remoteDescription = { type: type, sdp: String(description && description.sdp || "") };
        if (type === "offer") {
          self.signalingState = "have-remote-offer";
          self.connectionState = "connecting";
        } else {
          self.signalingState = "stable";
          self.connectionState = "connected";
        }
        emit(self, "connectionstatechange", {});
      });
    },
    addIceCandidate: function (candidate) {
      var self = this;
      return promise(function () {
        var text = typeof candidate === "string" ? candidate : String(candidate && candidate.candidate || "");
        var mid = candidate && candidate.sdpMid !== undefined ? String(candidate.sdpMid) : "";
        var index = candidate && candidate.sdpMLineIndex !== undefined ? Number(candidate.sdpMLineIndex) : 0;
        __jawn_rtc_add_ice_candidate(self._id, text, mid, index);
        self.iceConnectionState = "complete";
      });
    },
    addLocalIceCandidate: function (candidate) {
      var self = this;
      return promise(function () {
        var text = typeof candidate === "string" ? candidate : String(candidate && candidate.candidate || "");
        var mid = candidate && candidate.sdpMid !== undefined ? String(candidate.sdpMid) : "";
        var index = candidate && candidate.sdpMLineIndex !== undefined ? Number(candidate.sdpMLineIndex) : 0;
        __jawn_rtc_add_local_candidate(self._id, text, mid, index);
        self.iceConnectionState = "gathering";
      });
    },
    getCandidatePairs: function () {
      return JSON.parse(String(__jawn_rtc_candidate_pairs(this._id)));
    },
    selectCandidatePair: function () {
      return JSON.parse(String(__jawn_rtc_select_pair(this._id)));
    },
    restartIce: function () {
      var self = this;
      return promise(function () {
        __jawn_rtc_restart_ice(self._id);
        self.iceConnectionState = "gathering";
      });
    },
    recordRoundTrip: function (milliseconds) {
      return !!__jawn_rtc_record_rtt(this._id, Math.round(Number(milliseconds) || 0));
    },
    getStats: function () {
      var self = this;
      return promise(function () {
        return JSON.parse(String(__jawn_rtc_stats(self._id)));
      });
    },
    createDataChannel: function (label, options) {
      var ordered = !(options && options.ordered === false);
      var retransmits = options && options.maxRetransmits !== undefined && options.maxRetransmits !== null
        ? Number(options.maxRetransmits) : null;
      var lifetime = options && options.maxPacketLifeTime !== undefined && options.maxPacketLifeTime !== null
        ? Number(options.maxPacketLifeTime) : null;
      var protocol = options && options.protocol !== undefined ? String(options.protocol) : "";
      var id = Number(__jawn_rtc_create_data_channel_reliable(
        this._id, String(label), ordered, retransmits, lifetime, protocol
      ));
      var self = this;
      var channel = {
        id: id,
        label: String(label),
        ordered: ordered,
        maxRetransmits: retransmits,
        maxPacketLifeTime: lifetime,
        protocol: protocol,
        binaryType: "arraybuffer",
        readyState: "open",
        _listeners: {},
        onmessage: null,
        onopen: null,
        onclose: null,
        send: function (data) {
          if (typeof data === "string") {
            __jawn_rtc_send_data(self._id, id, data);
          } else {
            __jawn_rtc_send_binary(self._id, id, base64FromData(data));
          }
        },
        sendBinary: function (data) {
          return !!__jawn_rtc_send_binary(self._id, id, base64FromData(data));
        },
        receive: function (message) {
          if (typeof message === "string") {
            __jawn_rtc_receive_data(self._id, id, message);
          } else {
            __jawn_rtc_receive_binary(self._id, id, base64FromData(message));
          }
          return this.dispatchMessages();
        },
        dispatchMessages: function () {
          var raw = JSON.parse(String(__jawn_rtc_take_messages(self._id, id)));
          for (var i = 0; i < raw.length; i++) {
            var event = { type: "message", data: raw[i], target: this, currentTarget: this };
            if (typeof this.onmessage === "function") { this.onmessage.call(this, event); }
            var list = (this._listeners.message || []).slice();
            for (var j = 0; j < list.length; j++) { list[j].call(this, event); }
          }
          var binary = JSON.parse(String(__jawn_rtc_take_binary_messages(self._id, id)));
          for (var k = 0; k < binary.length; k++) {
            var bevent = { type: "message", data: bytesFromBase64(binary[k]), target: this, currentTarget: this };
            if (typeof this.onmessage === "function") { this.onmessage.call(this, bevent); }
            var blist = (this._listeners.message || []).slice();
            for (var m = 0; m < blist.length; m++) { blist[m].call(this, bevent); }
          }
          return raw.length + binary.length;
        },
        state: function () {
          return JSON.parse(String(__jawn_rtc_channel_state(self._id, id)));
        },
        close: function () { this.readyState = "closed"; emit(this, "close", {}); },
        addEventListener: function (type, fn, options) { listen(this, type, fn, options); },
        removeEventListener: function (type, fn) { unlisten(this, type, fn); }
      };
      Object.defineProperty(channel, "bufferedAmount", {
        get: function () { return Number(this.state().bufferedAmount) || 0; }
      });
      this._channels[id] = channel;
      return channel;
    },
    close: function () {
      __jawn_rtc_close(this._id);
      this.signalingState = "closed";
      this.iceConnectionState = "closed";
      this.connectionState = "closed";
      var keys = Object.keys(this._channels);
      for (var i = 0; i < keys.length; i++) { this._channels[keys[i]].readyState = "closed"; }
      emit(this, "connectionstatechange", {});
    },
    createDTMFSender: function () {
      var self = this;
      var senderId = Number(__jawn_rtc_create_dtmf_sender(this._id));
      var sender = {
        _id: senderId,
        toneBuffer: "",
        ontonechange: null,
        _listeners: {},
        insertDTMF: function (tones, duration, interToneGap) {
          __jawn_rtc_insert_dtmf(
            self._id, senderId, String(tones),
            duration === undefined ? 100 : Number(duration),
            interToneGap === undefined ? 70 : Number(interToneGap)
          );
          var queued = JSON.parse(String(__jawn_rtc_take_dtmf_tones(self._id, senderId)));
          this.toneBuffer = queued.join("");
          var event = { type: "tonechange", toneBuffer: this.toneBuffer, target: this, currentTarget: this };
          if (typeof this.ontonechange === "function") { this.ontonechange.call(this, event); }
          var list = (this._listeners.tonechange || []).slice();
          for (var j = 0; j < list.length; j++) { list[j].call(this, event); }
          return this.toneBuffer;
        },
        addEventListener: function (type, fn) { listen(this, type, fn); },
        removeEventListener: function (type, fn) { unlisten(this, type, fn); }
      };
      return sender;
    },
    addEventListener: function (type, fn, options) { listen(this, type, fn, options); },
    removeEventListener: function (type, fn) { unlisten(this, type, fn); }
  };
  globalThis.RTCPeerConnection = globalThis.RTCPeerConnection || RTCPeerConnection;

  function wrapTracks(raw) {
    var out = [];
    for (var i = 0; i < raw.length; i++) {
      (function (item) {
        var track = {
          id: "track-" + String(item.id),
          kind: item.kind,
          label: item.label,
          enabled: !!item.enabled,
          muted: !!item.muted,
          readyState: "live",
          _id: item.id,
          stop: function () {
            __jawn_rtc_stop_track(item.id);
            this.enabled = false;
            this.readyState = "ended";
          },
          getSettings: function () {
            return {
              width: Number(item.width) || undefined,
              height: Number(item.height) || undefined,
              frameRate: Number(item.frameRate) || undefined
            };
          },
          getCapabilities: function () { return this.getSettings(); },
          getFrame: function (frameIndex) {
            return JSON.parse(String(__jawn_rtc_capture_frame(
              item.id, Number(frameIndex) || 0
            )));
          },
          setEnabled: function (value) {
            if (__jawn_rtc_track_enabled(item.id, !!value)) { this.enabled = !!value; }
          },
          setMuted: function (value) {
            if (__jawn_rtc_track_muted(item.id, !!value)) { this.muted = !!value; }
          }
        };
        out.push(track);
      })(raw[i]);
    }
    return out;
  }
  function tracksOfKind(tracks, kind) {
    var out = [];
    for (var i = 0; i < tracks.length; i++) {
      if (tracks[i].kind === kind) { out.push(tracks[i]); }
    }
    return out;
  }
  function mediaStream(raw) {
    var tracks = wrapTracks(raw);
    return {
      id: tracks.length ? "stream-" + String(tracks[0]._id) : "stream-0",
      active: true,
      getTracks: function () {
        var out = [];
        for (var i = 0; i < tracks.length; i++) { out.push(tracks[i]); }
        return out;
      },
      getAudioTracks: function () { return tracksOfKind(tracks, "audio"); },
      getVideoTracks: function () { return tracksOfKind(tracks, "video"); },
      getTrackById: function (id) {
        for (var i = 0; i < tracks.length; i++) {
          if (tracks[i].id === String(id)) { return tracks[i]; }
        }
        return null;
      },
      addTrack: function (track) {
        if (track && typeof track === "object") { tracks.push(track); }
      },
      removeTrack: function (track) {
        for (var i = 0; i < tracks.length; i++) {
          if (tracks[i] === track) { tracks.splice(i, 1); return; }
        }
      }
    };
  }
  function capture(kind, constraints) {
    return promise(function () {
      var settings = constraints || {};
      var audio = settings.audio === undefined ? false : !!settings.audio;
      var video = settings.video === undefined ? false : !!settings.video;
      var videoSettings = settings.video && typeof settings.video === "object" ? settings.video : {};
      var width = Number(videoSettings.width) || 640;
      var height = Number(videoSettings.height) || 480;
      var frameRate = Number(videoSettings.frameRate) || 30;
      var raw;
      try {
        raw = JSON.parse(String(__jawn_rtc_capture(kind, audio, video, width, height, frameRate)));
      } catch (error) {
        var message = String(error && error.message ? error.message : error);
        if (message.toLowerCase().indexOf("capture is denied") !== -1) {
          var denied = new Error(message);
          denied.name = "NotAllowedError";
          throw denied;
        }
        throw error;
      }
      return mediaStream(raw);
    });
  }
  if (typeof globalThis.navigator === "undefined" || globalThis.navigator === null) {
    globalThis.navigator = {};
  }
  var mediaDevices = globalThis.navigator.mediaDevices;
  if (!mediaDevices) { mediaDevices = globalThis.navigator.mediaDevices = {}; }
  if (typeof mediaDevices.getUserMedia !== "function") {
    mediaDevices.getUserMedia = function (constraints) {
      return capture("user", constraints);
    };
  }
  if (typeof mediaDevices.getDisplayMedia !== "function") {
    mediaDevices.getDisplayMedia = function (constraints) {
      return capture("display", constraints);
    };
  }
})();
"#;

fn u32_arg(value: Option<&JsValue>, what: &str) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .ok_or_else(|| JsError::new(format!("{what} must be a non-negative number")))?;
    Ok(number as u32)
}

fn optional_u32(value: Option<&JsValue>) -> Option<u32> {
    value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .map(|number| number as u32)
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

fn description_kind(value: Option<&JsValue>) -> Result<DescriptionKind, JsError> {
    let kind = string_arg(value, "RTC description type")?;
    match kind.trim().to_ascii_lowercase().as_str() {
        "offer" => Ok(DescriptionKind::Offer),
        "answer" => Ok(DescriptionKind::Answer),
        other => Err(JsError::new(format!(
            "unknown RTC description type {other:?}"
        ))),
    }
}

fn json_quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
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
    out.push('"');
    out
}

fn messages_json(messages: &[String]) -> String {
    let mut out = String::from("[");
    for (index, message) in messages.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&json_quote(message));
    }
    out.push(']');
    out
}

fn binary_messages_json(messages: &[Vec<u8>]) -> String {
    let mut out = String::from("[");
    for (index, message) in messages.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push('"');
        out.push_str(&crate::pins::base64_encode(message));
        out.push('"');
    }
    out.push(']');
    out
}

fn tracks_json(tracks: &[CaptureTrack]) -> String {
    let mut out = String::from("[");
    for (index, track) in tracks.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&format!(
            "{{\"id\":{},\"kind\":\"{}\",\"label\":{},\"enabled\":{},\"muted\":{},\
             \"width\":{},\"height\":{},\"frameRate\":{}}}",
            track.id,
            track.kind.as_str(),
            json_quote(&track.label),
            track.enabled,
            track.muted,
            track.width.map_or("0".to_string(), |value| value.to_string()),
            track.height.map_or("0".to_string(), |value| value.to_string()),
            track
                .frame_rate
                .map_or("0".to_string(), |value| value.to_string())
        ));
    }
    out.push(']');
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;

    fn answer_for(hub: &RtcHub, id: u32, offer_sdp: &str) -> String {
        hub.set_remote_description(id, DescriptionKind::Offer, offer_sdp)
            .unwrap();
        hub.create_answer(id).unwrap().sdp
    }

    #[test]
    fn rtc_connection_offer_answer_and_data_channel_flow() {
        let hub = RtcHub::new();
        let caller = hub.create_connection();
        let callee = hub.create_connection();
        assert_ne!(caller, callee);

        let offer = hub.create_offer(caller).unwrap();
        assert_eq!(offer.kind, DescriptionKind::Offer);
        assert!(offer.sdp.contains("v=0"));
        let state = hub.connection(caller).unwrap();
        assert_eq!(state.signaling_state, SignalingState::HaveLocalOffer);
        assert_eq!(state.ice_state, IceState::Gathering);
        assert_eq!(state.local_description.as_ref().unwrap().kind, DescriptionKind::Offer);

        let answer_sdp = answer_for(&hub, callee, &offer.sdp);
        let callee_state = hub.connection(callee).unwrap();
        assert_eq!(callee_state.signaling_state, SignalingState::Stable);
        assert_eq!(callee_state.connection_state, ConnectionState::Connected);
        assert_eq!(
            callee_state.local_description.as_ref().unwrap().kind,
            DescriptionKind::Answer
        );
        hub.set_remote_description(caller, DescriptionKind::Answer, &answer_sdp)
            .unwrap();
        let caller_state = hub.connection(caller).unwrap();
        assert_eq!(caller_state.signaling_state, SignalingState::Stable);
        assert_eq!(caller_state.connection_state, ConnectionState::Connected);

        let channel = hub.create_data_channel(caller, "control", true).unwrap();
        let channel_state = hub
            .connection(caller)
            .unwrap()
            .data_channels
            .get(&channel)
            .cloned()
            .unwrap();
        assert_eq!(channel_state.state, DataChannelState::Open);
        assert!(channel_state.ordered);
        hub.send_data_channel(caller, channel, "ping").unwrap();
        hub.send_data_channel(caller, channel, "pong").unwrap();
        let state = hub.connection(caller).unwrap();
        let channel_state = state.data_channels.get(&channel).unwrap();
        assert_eq!(channel_state.messages, vec!["ping", "pong"]);
        assert!(matches!(
            hub.send_data_channel(caller, channel + 99, "x"),
            Err(RtcError::UnknownDataChannel(_))
        ));
        assert!(matches!(
            hub.create_data_channel(caller, "   ", true),
            Err(RtcError::InvalidLabel)
        ));
        assert!(matches!(
            hub.send_data_channel(caller, channel, &"x".repeat(MAX_DATA_CHANNEL_MESSAGE_BYTES + 1)),
            Err(RtcError::MessageTooLarge(_))
        ));

        hub.add_ice_candidate(caller, "candidate:1 1 UDP 1 127.0.0.1 9000 typ host", Some("0"), Some(0))
            .unwrap();
        let state = hub.connection(caller).unwrap();
        assert_eq!(state.candidates.len(), 1);
        assert_eq!(state.ice_state, IceState::Complete);
        assert!(state.candidates[0].sdp_mid.as_deref() == Some("0"));

        assert!(hub.close_connection(caller));
        let closed = hub.connection(caller).unwrap();
        assert_eq!(closed.signaling_state, SignalingState::Closed);
        assert_eq!(
            closed.data_channels.get(&channel).unwrap().state,
            DataChannelState::Closed
        );
        assert!(matches!(
            hub.create_offer(caller),
            Err(RtcError::InvalidState(_))
        ));
        assert!(!hub.close_connection(999));
        assert!(matches!(
            hub.set_local_description(caller, DescriptionKind::Offer, "bad"),
            Err(RtcError::InvalidState(_))
        ));
        let invalid = hub.create_connection();
        assert!(matches!(
            hub.set_local_description(invalid, DescriptionKind::Offer, "not sdp"),
            Err(RtcError::InvalidDescription(_))
        ));
    }

    #[test]
    fn rtc_capture_requires_host_grant_and_produces_tracks() {
        let hub = RtcHub::new();
        assert!(!hub.is_capture_allowed());
        assert_eq!(
            hub.get_user_media(&CaptureConstraints::default()),
            Err(RtcError::CaptureDenied("user".to_string()))
        );
        assert_eq!(
            hub.get_display_media(&CaptureConstraints::default()),
            Err(RtcError::CaptureDenied("display".to_string()))
        );
        hub.allow_capture();
        assert!(hub.is_capture_allowed());

        let tracks = hub
            .get_user_media(&CaptureConstraints::video_only(1280, 720, 60))
            .unwrap();
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].kind, TrackKind::Video);
        assert_eq!(tracks[0].label, "fake-camera");
        assert_eq!(tracks[0].width, Some(1280));
        assert_eq!(tracks[0].height, Some(720));
        assert_eq!(tracks[0].frame_rate, Some(60));

        let both = hub.get_user_media(&CaptureConstraints::default()).unwrap();
        assert_eq!(both.len(), 2);
        assert!(both.iter().any(|track| track.label == "fake-microphone"));

        let display = hub
            .get_display_media(&CaptureConstraints::default())
            .unwrap();
        assert_eq!(display.len(), 2);
        assert!(display.iter().any(|track| track.label == "fake-display"));
        assert!(display.iter().any(|track| track.label == "fake-display-audio"));
        assert_eq!(hub.tracks().len(), 5);
        assert!(hub.stop_track(display[0].id));
        assert!(!hub.stop_track(display[0].id));
        assert_eq!(hub.tracks().len(), 4);

        assert!(matches!(
            hub.get_user_media(&CaptureConstraints {
                audio: false,
                video: false,
                ..CaptureConstraints::default()
            }),
            Err(RtcError::InvalidConstraint(_))
        ));
        assert!(matches!(
            hub.get_user_media(&CaptureConstraints::video_only(0, 480, 30)),
            Err(RtcError::InvalidConstraint(_))
        ));
        assert!(matches!(
            hub.get_user_media(&CaptureConstraints::video_only(640, 480, 1000)),
            Err(RtcError::InvalidConstraint(_))
        ));
        hub.revoke_capture();
        assert!(!hub.is_capture_allowed());
    }

    #[test]
    fn rtc_host_functions_cross_the_runtime_seam() {
        let hub = RtcHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("RTCPeerConnection"))
            .expect("the RTC shim is installed");
        assert!(shim.contains("getUserMedia"));
        assert!(shim.contains("getDisplayMedia"));
        assert!(shim.contains("mediaDevices"));

        let connection = runtime.call_global("__jawn_rtc_create", &[]).unwrap();
        let connection = connection.as_f64().unwrap();
        let offer = runtime
            .call_global("__jawn_rtc_create_offer", &[connection.into()])
            .unwrap();
        let offer = offer.as_str().unwrap();
        assert!(offer.contains("v=0"));
        let state = runtime
            .call_global("__jawn_rtc_state", &[connection.into()])
            .unwrap();
        let state = state.as_str().unwrap();
        assert!(state.contains("\"signalingState\":\"have-local-offer\""), "{state}");
        assert!(state.contains("\"localDescription\":true"), "{state}");

        let channel = runtime
            .call_global(
                "__jawn_rtc_create_data_channel",
                &[connection.into(), "data".into(), true.into()],
            )
            .unwrap()
            .as_f64()
            .unwrap();
        assert!(
            runtime
                .call_global(
                    "__jawn_rtc_send_data",
                    &[connection.into(), channel.into(), "hello".into()],
                )
                .is_err(),
            "the channel is connecting until negotiation completes"
        );

        assert!(runtime
            .call_global(
                "__jawn_rtc_capture",
                &[
                    "user".into(),
                    true.into(),
                    false.into(),
                    640.0.into(),
                    480.0.into(),
                    30.0.into(),
                ],
            )
            .is_err());
        hub.allow_capture();
        let tracks = runtime
            .call_global(
                "__jawn_rtc_capture",
                &[
                    "user".into(),
                    true.into(),
                    true.into(),
                    640.0.into(),
                    480.0.into(),
                    30.0.into(),
                ],
            )
            .unwrap();
        let tracks = tracks.as_str().unwrap();
        assert!(tracks.contains("\"label\":\"fake-camera\""), "{tracks}");
        assert!(tracks.contains("\"label\":\"fake-microphone\""), "{tracks}");
        assert_eq!(
            runtime
                .call_global("__jawn_rtc_stop_track", &[1.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_rtc_close", &[connection.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(runtime
            .call_global("__jawn_rtc_state", &[connection.into()])
            .unwrap()
            .as_str()
            .unwrap()
            .contains("\"connectionState\":\"closed\""));
    }

    #[test]
    fn rtc_data_channel_receive_queue_and_buffered_amount() {
        let hub = RtcHub::new();
        let caller = hub.create_connection();
        let callee = hub.create_connection();
        let offer = hub.create_offer(caller).unwrap();
        let answer = answer_for(&hub, callee, &offer.sdp);
        hub.set_remote_description(caller, DescriptionKind::Answer, &answer)
            .unwrap();
        let channel = hub.create_data_channel(caller, "control", true).unwrap();
        hub.send_data_channel(caller, channel, "hi").unwrap();
        hub.send_data_channel(caller, channel, "there").unwrap();
        assert_eq!(hub.buffered_amount(caller, channel).unwrap(), 7);

        hub.receive_data_channel(caller, channel, "one").unwrap();
        hub.receive_data_channel(caller, channel, "two").unwrap();
        assert_eq!(
            hub.take_data_channel_messages(caller, channel).unwrap(),
            vec!["one", "two"]
        );
        assert!(hub.take_data_channel_messages(caller, channel).unwrap().is_empty());
        assert!(matches!(
            hub.receive_data_channel(
                caller,
                channel,
                &"x".repeat(MAX_DATA_CHANNEL_MESSAGE_BYTES + 1)
            ),
            Err(RtcError::MessageTooLarge(_))
        ));
        let state = hub.channel_state(caller, channel).unwrap();
        assert!(state.contains("\"readyState\":\"open\""), "{state}");
        assert!(state.contains("\"bufferedAmount\":7"), "{state}");

        assert!(hub.close_connection(caller));
        assert!(matches!(
            hub.receive_data_channel(caller, channel, "late"),
            Err(RtcError::InvalidState(_))
        ));
        assert!(matches!(
            hub.take_data_channel_messages(caller, channel + 9),
            Err(RtcError::UnknownDataChannel(_))
        ));
    }

    #[test]
    fn rtc_data_channel_reliability_validates_and_defaults() {
        // Default/ordered constructors give a reliable ordered channel.
        let ordered = DataChannelReliability::ordered();
        assert!(ordered.ordered);
        assert_eq!(ordered.max_retransmits, None);
        assert_eq!(ordered.max_packet_life_time_ms, None);
        assert_eq!(ordered.protocol, "");
        assert!(ordered.validate().is_ok());

        let unordered = DataChannelReliability::from_ordered(false);
        assert!(!unordered.ordered);
        assert!(unordered.validate().is_ok());

        assert!(DataChannelReliability::default().ordered);

        // Each reliability option is allowed on its own.
        let retransmits = DataChannelReliability {
            max_retransmits: Some(3),
            ..DataChannelReliability::ordered()
        };
        assert!(retransmits.validate().is_ok());

        let lifetime = DataChannelReliability {
            max_packet_life_time_ms: Some(500),
            ..DataChannelReliability::ordered()
        };
        assert!(lifetime.validate().is_ok());

        // Setting both maxRetransmits and maxPacketLifeTime is forbidden.
        let both = DataChannelReliability {
            max_retransmits: Some(3),
            max_packet_life_time_ms: Some(500),
            ..DataChannelReliability::ordered()
        };
        assert!(matches!(
            both.validate(),
            Err(RtcError::InvalidConfiguration(reason))
                if reason.contains("mutually exclusive")
        ));
    }

    #[test]
    fn rtc_binary_data_channels_queue_cap_and_host_seam() {
        let hub = RtcHub::new();
        let caller = hub.create_connection();
        let callee = hub.create_connection();
        let offer = hub.create_offer(caller).unwrap();
        let answer = answer_for(&hub, callee, &offer.sdp);
        hub.set_remote_description(caller, DescriptionKind::Answer, &answer)
            .unwrap();
        let channel = hub.create_data_channel(caller, "binary", true).unwrap();
        hub.send_data_channel_binary(caller, channel, &[1, 2, 3, 4])
            .unwrap();
        hub.send_data_channel(caller, channel, "hi").unwrap();
        assert_eq!(hub.buffered_amount(caller, channel).unwrap(), 6);
        hub.receive_data_channel_binary(caller, channel, &[9, 8, 7])
            .unwrap();
        hub.receive_data_channel(caller, channel, "text").unwrap();
        assert_eq!(
            hub.take_data_channel_binary_messages(caller, channel)
                .unwrap(),
            vec![vec![9, 8, 7]]
        );
        assert!(hub
            .take_data_channel_binary_messages(caller, channel)
            .unwrap()
            .is_empty());
        assert_eq!(
            hub.take_data_channel_messages(caller, channel).unwrap(),
            vec!["text"]
        );
        assert!(matches!(
            hub.send_data_channel_binary(
                caller,
                channel,
                &vec![0u8; MAX_DATA_CHANNEL_MESSAGE_BYTES + 1]
            ),
            Err(RtcError::MessageTooLarge(_))
        ));
        let state = hub.channel_state(caller, channel).unwrap();
        assert!(state.contains("\"receivedBinary\":0"), "{state}");
        let stats = hub.stats(caller).unwrap();
        assert_eq!(stats.messages_sent, 2);
        assert_eq!(stats.messages_received, 2);
        assert_eq!(stats.bytes_sent, 6);
        assert_eq!(stats.bytes_received, 7);

        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("createDataChannel"))
            .expect("the RTC shim is installed");
        for needle in [
            "__jawn_rtc_send_binary",
            "__jawn_rtc_receive_binary",
            "__jawn_rtc_take_binary_messages",
            "bytesFromBase64",
            "base64FromData",
            "binaryType",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the RTC shim");
        }
        let connection = runtime
            .call_global("__jawn_rtc_create", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        let callee = runtime
            .call_global("__jawn_rtc_create", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        let offer = runtime
            .call_global("__jawn_rtc_create_offer", &[connection.into()])
            .unwrap()
            .as_str()
            .unwrap()
            .to_string();
        runtime
            .call_global(
                "__jawn_rtc_set_remote_description",
                &[callee.into(), "offer".into(), offer.into()],
            )
            .unwrap();
        let answer = runtime
            .call_global("__jawn_rtc_create_answer", &[callee.into()])
            .unwrap()
            .as_str()
            .unwrap()
            .to_string();
        runtime
            .call_global(
                "__jawn_rtc_set_remote_description",
                &[connection.into(), "answer".into(), answer.into()],
            )
            .unwrap();
        let channel = runtime
            .call_global(
                "__jawn_rtc_create_data_channel",
                &[connection.into(), "pipe".into(), true.into()],
            )
            .unwrap()
            .as_f64()
            .unwrap();
        let payload = crate::pins::base64_encode(&[1u8, 2, 3, 4]);
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_rtc_send_binary",
                    &[connection.into(), channel.into(), payload.clone().into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_rtc_receive_binary",
                    &[connection.into(), channel.into(), payload.clone().into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        let taken = runtime
            .call_global(
                "__jawn_rtc_take_binary_messages",
                &[connection.into(), channel.into()],
            )
            .unwrap();
        assert_eq!(taken.as_str().unwrap(), "[\"AQIDBA==\"]");
        let empty = runtime
            .call_global(
                "__jawn_rtc_take_binary_messages",
                &[connection.into(), channel.into()],
            )
            .unwrap();
        assert_eq!(empty.as_str().unwrap(), "[]");
        assert!(runtime
            .call_global(
                "__jawn_rtc_send_binary",
                &[connection.into(), channel.into(), "!!!".into()],
            )
            .is_err());
    }

    #[test]
    fn rtc_capture_frame_seam_produces_rgba_frames() {
        let hub = RtcHub::new();
        hub.allow_capture();
        let tracks = hub
            .get_user_media(&CaptureConstraints::default())
            .unwrap();
        let video = tracks.iter().find(|track| track.kind == TrackKind::Video).unwrap();
        let audio = tracks.iter().find(|track| track.kind == TrackKind::Audio).unwrap();
        let frame = hub.capture_frame(video.id, 0).unwrap();
        assert_eq!((frame.width, frame.height), (640, 480));
        assert_eq!(frame.pixels.len(), 640 * 480 * 4);
        assert_eq!(&frame.pixels[0..4], &[0, 0, 0, 255]);
        assert_eq!(frame.pixels[3], 255);
        assert_eq!(&frame.pixels[4..8], &[0, 0, 1, 255]);
        assert!(matches!(
            hub.capture_frame(audio.id, 0),
            Err(RtcError::InvalidConstraint(_))
        ));
        assert!(matches!(
            hub.capture_frame(999, 0),
            Err(RtcError::UnknownTrack(999))
        ));
        assert!(hub.set_track_enabled(video.id, false));
        assert!(hub.set_track_muted(video.id, true));
        let track = hub.track(video.id).unwrap();
        assert!(!track.enabled);
        assert!(track.muted);
        assert!(!hub.set_track_enabled(999, true));
        assert!(!hub.set_track_muted(999, true));

        let small = hub
            .get_user_media(&CaptureConstraints::video_only(2, 2, 30))
            .unwrap();
        let small = small[0].id;
        let first = hub.capture_frame(small, 0).unwrap();
        assert_eq!(first.pixels.len(), 16);
        assert_eq!(&first.pixels[0..4], &[0, 0, 0, 255]);
        assert_eq!(&first.pixels[4..8], &[127, 0, 1, 255]);
        let second = hub.capture_frame(small, 1).unwrap();
        assert_eq!(&second.pixels[0..4], &[0, 0, 17, 255]);
        assert_ne!(first.pixels, second.pixels);
    }

    #[test]
    fn rtc_data_and_capture_frame_host_functions_cross_the_seam() {
        let hub = RtcHub::new();
        hub.allow_capture();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("dispatchMessages"))
            .expect("the data-channel shim is installed");
        assert!(shim.contains("getFrame"));
        assert!(shim.contains("bufferedAmount"));
        let tracks = hub
            .get_user_media(&CaptureConstraints::video_only(2, 2, 30))
            .unwrap();
        let track = tracks[0].id;
        let json = runtime
            .call_global(
                "__jawn_rtc_capture_frame",
                &[(track as f64).into(), 1.0.into()],
            )
            .unwrap();
        let json = json.as_str().unwrap();
        assert!(json.contains("\"width\":2"), "{json}");
        assert!(json.contains("\"frame\":1"), "{json}");
        let expected = crate::pins::base64_encode(&hub.capture_frame(track, 1).unwrap().pixels);
        assert!(json.contains(&format!("\"data\":\"{expected}\"")), "{json}");
        assert_eq!(
            runtime
                .call_global("__jawn_rtc_track_enabled", &[(track as f64).into(), false.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_rtc_track_muted", &[(track as f64).into(), true.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(!runtime
            .call_global("__jawn_rtc_capture_frame", &[999.0.into(), 0.0.into()])
            .is_ok());
    }

    #[test]
    fn rtc_ice_candidates_pair_by_protocol_and_component() {
        let hub = RtcHub::new();
        let id = hub.create_connection();
        hub.add_local_ice_candidate(
            id,
            "candidate:1 1 UDP 100 192.168.1.2 5000 typ host",
            Some("0"),
            Some(0),
        )
        .unwrap();
        hub.add_local_ice_candidate(
            id,
            "candidate:2 1 TCP 300 192.168.1.2 5001 typ host",
            Some("0"),
            Some(0),
        )
        .unwrap();
        hub.add_ice_candidate(
            id,
            "candidate:3 1 UDP 200 192.168.1.9 6000 typ host",
            Some("0"),
            Some(0),
        )
        .unwrap();
        hub.add_ice_candidate(
            id,
            "candidate:4 1 TCP 400 192.168.1.9 6001 typ host",
            Some("0"),
            Some(0),
        )
        .unwrap();
        let pairs = hub.candidate_pairs(id).unwrap();
        assert_eq!(pairs.len(), 2);
        assert_eq!(pairs[0].protocol, "tcp");
        assert_eq!(pairs[0].local_priority, 300);
        assert!(pairs[1].protocol == "udp");
        let selected = hub.select_candidate_pair(id).unwrap();
        assert!(selected.nominated);
        assert_eq!(selected.protocol, "tcp");
        assert_eq!(selected.local_priority + selected.remote_priority, 700);
        let state = hub.connection(id).unwrap();
        assert_eq!(state.ice_state, IceState::Complete);
        assert_eq!(state.selected_pair, Some(selected));

        hub.restart_ice(id).unwrap();
        let state = hub.connection(id).unwrap();
        assert_eq!(state.ice_state, IceState::Gathering);
        assert!(state.selected_pair.is_none());
        assert!(hub.select_candidate_pair(id).is_ok());

        let empty = hub.create_connection();
        assert!(matches!(
            hub.select_candidate_pair(empty),
            Err(RtcError::InvalidState(_))
        ));
        assert!(matches!(
            hub.add_local_ice_candidate(empty, "  ", None, None),
            Err(RtcError::InvalidDescription(_))
        ));
    }

    #[test]
    fn rtc_stats_track_messages_channels_and_round_trip() {
        let hub = RtcHub::new();
        let caller = hub.create_connection();
        let callee = hub.create_connection();
        let offer = hub.create_offer(caller).unwrap();
        let answer = answer_for(&hub, callee, &offer.sdp);
        hub.set_remote_description(caller, DescriptionKind::Answer, &answer)
            .unwrap();
        let channel = hub.create_data_channel(caller, "control", true).unwrap();
        hub.send_data_channel(caller, channel, "hi").unwrap();
        hub.send_data_channel(caller, channel, "there").unwrap();
        hub.receive_data_channel(caller, channel, "one").unwrap();
        hub.add_local_ice_candidate(
            caller,
            "candidate:1 1 UDP 100 10.0.0.1 5000 typ host",
            None,
            None,
        )
        .unwrap();
        hub.add_ice_candidate(
            caller,
            "candidate:2 1 UDP 200 10.0.0.2 6000 typ host",
            None,
            None,
        )
        .unwrap();
        hub.select_candidate_pair(caller).unwrap();
        hub.record_round_trip(caller, 42).unwrap();

        let stats = hub.stats(caller).unwrap();
        assert_eq!(stats.connection_id, caller);
        assert_eq!(stats.messages_sent, 2);
        assert_eq!(stats.bytes_sent, 7);
        assert_eq!(stats.messages_received, 1);
        assert_eq!(stats.bytes_received, 3);
        assert_eq!(stats.data_channels_open, 1);
        assert_eq!(stats.data_channels_total, 1);
        assert_eq!(stats.local_candidates, 1);
        assert_eq!(stats.remote_candidates, 1);
        assert_eq!(stats.round_trip_ms, Some(42));
        assert!(stats.selected_pair.as_ref().unwrap().nominated);
        let json = hub.stats_json(caller).unwrap();
        assert!(json.contains("\"bytesSent\":7"), "{json}");
        assert!(json.contains("\"roundTripMs\":42"), "{json}");
        assert!(json.contains("\"selectedPair\":{"), "{json}");

        let state = hub.connection(caller).unwrap();
        let mut mine = state.clone();
        assert!(mine.close_data_channel(channel));
        assert_eq!(mine.stats().data_channels_open, 0);
        assert!(matches!(
            hub.record_round_trip(999, 10),
            Err(RtcError::UnknownConnection(999))
        ));
        assert!(matches!(
            hub.stats_json(999),
            Err(RtcError::UnknownConnection(999))
        ));
    }

    #[test]
    fn rtc_stats_and_pair_host_functions_cross_the_seam() {
        let hub = RtcHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("getStats"))
            .expect("the stats shim is installed");
        assert!(shim.contains("restartIce"));
        assert!(shim.contains("selectCandidatePair"));
        let connection = runtime
            .call_global("__jawn_rtc_create", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_rtc_add_local_candidate",
                &[
                    connection.into(),
                    "candidate:1 1 UDP 100 10.0.0.1 5000 typ host".into(),
                    "0".into(),
                    0.0.into(),
                ],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_rtc_add_ice_candidate",
                &[
                    connection.into(),
                    "candidate:2 1 UDP 200 10.0.0.2 6000 typ host".into(),
                    "0".into(),
                    0.0.into(),
                ],
            )
            .unwrap();
        let pairs = runtime
            .call_global("__jawn_rtc_candidate_pairs", &[connection.into()])
            .unwrap();
        assert!(pairs.as_str().unwrap().contains("100"));
        let selected = runtime
            .call_global("__jawn_rtc_select_pair", &[connection.into()])
            .unwrap();
        assert!(selected.as_str().unwrap().contains("\"nominated\":true"));
        assert_eq!(
            runtime
                .call_global("__jawn_rtc_record_rtt", &[connection.into(), 42.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        let stats = runtime
            .call_global("__jawn_rtc_stats", &[connection.into()])
            .unwrap();
        let stats = stats.as_str().unwrap();
        assert!(stats.contains("\"roundTripMs\":42"), "{stats}");
        assert!(stats.contains("\"localCandidates\":1"), "{stats}");
        assert!(stats.contains("\"remoteCandidates\":1"), "{stats}");
        assert_eq!(
            runtime
                .call_global("__jawn_rtc_restart_ice", &[connection.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        let stats = runtime
            .call_global("__jawn_rtc_stats", &[connection.into()])
            .unwrap();
        assert!(stats.as_str().unwrap().contains("\"selectedPair\":null"));
    }

    #[test]
    fn rtc_reliability_reaches_create_data_channel_host_and_shim() {
        let hub = RtcHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime.evals.iter().any(|script| {
            script.contains("createDataChannel")
                && script.contains("maxRetransmits")
                && script.contains("maxPacketLifeTime")
                && script.contains("createDTMFSender")
        }));
        let id = hub.create_connection();
        let channel = runtime
            .call_global(
                "__jawn_rtc_create_data_channel_reliable",
                &[
                    (id as f64).into(),
                    "cfg".into(),
                    false.into(),
                    3.0.into(),
                    JsValue::Null,
                    "proto".into(),
                ],
            )
            .unwrap()
            .as_f64()
            .unwrap() as u32;
        let stored = hub.connection(id).unwrap();
        let stored = stored.data_channels.get(&channel).unwrap();
        assert!(!stored.ordered);
        assert_eq!(stored.max_retransmits, Some(3));
        assert_eq!(stored.max_packet_life_time_ms, None);
        assert_eq!(stored.protocol, "proto");
        let state = hub.channel_state(id, channel).unwrap();
        assert!(state.contains("\"maxRetransmits\":3"), "{state}");
        assert!(state.contains("\"protocol\":\"proto\""), "{state}");
        assert!(runtime
            .call_global(
                "__jawn_rtc_create_data_channel_reliable",
                &[
                    (id as f64).into(),
                    "bad".into(),
                    true.into(),
                    3.0.into(),
                    500.0.into(),
                    "".into(),
                ],
            )
            .is_err());
    }

    #[test]
    fn rtc_dtmf_sender_validates_and_queues_tones() {
        let hub = RtcHub::new();
        let id = hub.create_connection();
        let sender = hub.create_dtmf_sender(id).unwrap();
        assert_eq!(
            hub.insert_dtmf(id, sender, "123", 100, 70).unwrap(),
            vec!["1", "2", "3"]
        );
        assert_eq!(
            hub.insert_dtmf(id, sender, "a#d*", 0, 0).unwrap(),
            vec!["A", "#", "D", "*"]
        );
        assert!(hub.insert_dtmf(id, sender, "12Z", 100, 70).is_err());
        assert!(hub.insert_dtmf(id, sender, "1", 10, 70).is_err());
        assert!(hub.insert_dtmf(id, sender, "1", 100, 10).is_err());
        assert!(hub.insert_dtmf(id, sender, "   ", 100, 70).is_err());
        assert_eq!(
            hub.take_dtmf_tones(id, sender).unwrap(),
            vec!["1", "2", "3", "A", "#", "D", "*"]
        );
        assert!(hub.take_dtmf_tones(id, sender).unwrap().is_empty());
        assert_eq!(hub.dtmf_sender(id, sender).unwrap().duration_ms, 100);
    }

    #[test]
    fn rtc_native_transport_seam_records_sends() {
        let hub = RtcHub::new();
        let recorder = RecordingRtcTransport::new();
        hub.set_transport(Box::new(recorder.clone()));
        let caller = hub.create_connection();
        let callee = hub.create_connection();
        let offer = hub.create_offer(caller).unwrap();
        let answer_sdp = answer_for(&hub, callee, &offer.sdp);
        hub.set_remote_description(caller, DescriptionKind::Answer, &answer_sdp)
            .unwrap();
        let channel = hub.create_data_channel(caller, "chat", true).unwrap();
        hub.send_data_channel(caller, channel, "hello").unwrap();
        hub.send_data_channel(caller, channel, "again").unwrap();
        assert_eq!(
            recorder.sent(),
            vec![
                TransportSend {
                    connection: caller,
                    channel,
                    message: "hello".to_string(),
                },
                TransportSend {
                    connection: caller,
                    channel,
                    message: "again".to_string(),
                },
            ]
        );
        assert!(hub.close_connection(caller));
        assert_eq!(recorder.closed(), vec![caller]);
        hub.clear_transport();
    }

    #[test]
    fn rtc_stats_and_dtmf_host_functions_cross_the_seam() {
        let hub = RtcHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let id = hub.create_connection();
        let sender = runtime
            .call_global("__jawn_rtc_create_dtmf_sender", &[(id as f64).into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_rtc_insert_dtmf",
                    &[
                        (id as f64).into(),
                        sender.into(),
                        "12".into(),
                        100.0.into(),
                        70.0.into()
                    ]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(runtime
            .call_global(
                "__jawn_rtc_insert_dtmf",
                &[
                    (id as f64).into(),
                    sender.into(),
                    "Z".into(),
                    100.0.into(),
                    70.0.into()
                ]
            )
            .is_err());
        let tones = runtime
            .call_global(
                "__jawn_rtc_take_dtmf_tones",
                &[(id as f64).into(), sender.into()],
            )
            .unwrap();
        assert_eq!(tones.as_str().unwrap(), "[\"1\",\"2\"]");
        let stats = runtime
            .call_global("__jawn_rtc_stats", &[(id as f64).into()])
            .unwrap();
        let stats = stats.as_str().unwrap();
        assert!(stats.contains("\"connectionId\":"), "{stats}");
    }
}
