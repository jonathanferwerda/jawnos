//! J media router (`docs/j-kernel.md` Slice 6).
//!
//! The user-space media graph, generalised from the Studio patchbay to system
//! endpoints: bounded endpoints owned by services, capability-gated edges
//! between a producer and a consumer whose formats match, and buffer routing
//! that forwards a `j-media` descriptor handle by delegating a read-only
//! grant in the buffer table — metadata only, no payload bytes, no codec in
//! the router. Capture devices (microphone, camera, screen) are granted only
//! when a [`CaptureGate`] — the privacy filter and permissions seam — allows
//! that service.
//!
//! No_std and allocation-free; every table is bounded.
#![cfg_attr(not(test), no_std)]

use j_media::{
	BufferDesc, MediaBuffers, MediaError, FORMAT_PCM_F32_LE, FORMAT_PCM_S16_LE,
	FORMAT_VIDEO_RGBA8, OP_READ,
};

/// Endpoints the router can describe.
pub const MAX_ENDPOINTS: usize = 16;
/// Edges the router can connect.
pub const MAX_EDGES: usize = 32;
/// Capture device grants the router can hold.
pub const MAX_DEVICE_GRANTS: usize = 8;
/// Router-delegated consumer grants tracked per edge delivery.
pub const MAX_ROUTE_GRANTS: usize = 32;
/// Bounded engine pipeline table (jawn-audio-core / jawn-video service port).
pub const MAX_PIPELINES: usize = 8;

/// A codec/pipeline stage an engine service (jawn-audio-core, jawn-video)
/// ports onto the media router (j-kernel slice 6 engine port, job 00001369).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PipelineKind {
	/// Audio decode (compressed/PCM input to PCM output).
	AudioDecode,
	/// Audio encode (PCM input to compressed/PCM output).
	AudioEncode,
	/// Video decode/render source (frame input to RGBA output).
	VideoDecode,
	/// Video render (RGBA frame to display endpoint).
	VideoRender,
}

impl PipelineKind {
	/// Stable name for markers and logs.
	pub fn name(self) -> &'static str {
		match self {
			PipelineKind::AudioDecode => "audio_decode",
			PipelineKind::AudioEncode => "audio_encode",
			PipelineKind::VideoDecode => "video_decode",
			PipelineKind::VideoRender => "video_render",
		}
	}

	/// Whether `tag` is a media format this pipeline accepts (audio pipelines
	/// take PCM, video pipelines RGBA).
	pub fn accepts_format(self, tag: u32) -> bool {
		match self {
			PipelineKind::AudioDecode | PipelineKind::AudioEncode => {
				tag == j_media::FORMAT_PCM_S16_LE || tag == j_media::FORMAT_PCM_F32_LE
			}
			PipelineKind::VideoDecode | PipelineKind::VideoRender => tag == j_media::FORMAT_VIDEO_RGBA8,
		}
	}
}

/// One registered engine pipeline edge on the router.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Pipeline {
	/// Pipeline id (1..=MAX_PIPELINES).
	pub id: u16,
	/// The pipeline kind.
	pub kind: PipelineKind,
	/// The owning service.
	pub service: u16,
	/// Input format tag.
	pub input_format: u32,
	/// Output format tag.
	pub output_format: u32,
	/// The capture device this pipeline records from, if any.
	pub capture: Option<CaptureDevice>,
	/// Whether the pipeline is registered (revoked pipelines clear the slot).
	pub active: bool,
}
/// First endpoint owner token handed out (token = FIRST_ENDPOINT_TOKEN + id).
pub const FIRST_ENDPOINT_TOKEN: u64 = 0x4D52_0001;

/// The format family a buffer tag belongs to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FormatClass {
	/// PCM audio.
	Audio,
	/// Video frames.
	Video,
	/// A tag the router does not route.
	Unsupported,
}

/// Classify a `j_media` format tag.
pub fn format_class(tag: u32) -> FormatClass {
	match tag {
		FORMAT_PCM_S16_LE | FORMAT_PCM_F32_LE => FormatClass::Audio,
		FORMAT_VIDEO_RGBA8 => FormatClass::Video,
		_ => FormatClass::Unsupported,
	}
}

/// A capture device the privacy filter gates.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaptureDevice {
	/// The microphone (audio capture).
	Microphone,
	/// The camera (video capture).
	Camera,
	/// The screen (display capture).
	Screen,
}

impl CaptureDevice {
	/// Stable short name for log lines and tests.
	pub fn name(self) -> &'static str {
		match self {
			CaptureDevice::Microphone => "microphone",
			CaptureDevice::Camera => "camera",
			CaptureDevice::Screen => "screen",
		}
	}

	fn bit(self) -> u8 {
		match self {
			CaptureDevice::Microphone => 1 << 0,
			CaptureDevice::Camera => 1 << 1,
			CaptureDevice::Screen => 1 << 2,
		}
	}
}

/// What an endpoint connects: a service's own stream or a system endpoint.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EndpointKind {
	/// A service's own stream port (accepts any routed format family).
	AppStream,
	/// The audio output endpoint (PCM).
	AudioOut,
	/// The audio input endpoint (PCM).
	AudioIn,
	/// The video output endpoint (video frames).
	VideoOut,
	/// The video input endpoint (video frames).
	VideoIn,
	/// The camera capture endpoint (video frames).
	Camera,
	/// The screen capture endpoint (video frames).
	Screen,
	/// The microphone capture endpoint (PCM).
	Microphone,
}

impl EndpointKind {
	/// Stable short name for log lines and tests.
	pub fn name(self) -> &'static str {
		match self {
			EndpointKind::AppStream => "app-stream",
			EndpointKind::AudioOut => "audio-out",
			EndpointKind::AudioIn => "audio-in",
			EndpointKind::VideoOut => "video-out",
			EndpointKind::VideoIn => "video-in",
			EndpointKind::Camera => "camera",
			EndpointKind::Screen => "screen",
			EndpointKind::Microphone => "microphone",
		}
	}

	/// The format family this endpoint carries.
	pub fn format_class(self) -> FormatClass {
		match self {
			EndpointKind::AppStream => FormatClass::Unsupported,
			EndpointKind::AudioOut | EndpointKind::AudioIn | EndpointKind::Microphone => FormatClass::Audio,
			EndpointKind::VideoOut | EndpointKind::VideoIn | EndpointKind::Camera | EndpointKind::Screen => FormatClass::Video,
		}
	}

	/// Whether an endpoint of this kind can carry `tag`.
	pub fn accepts(self, tag: u32) -> bool {
		let class = format_class(tag);
		if class == FormatClass::Unsupported {
			return false;
		}
		match self {
			EndpointKind::AppStream => true,
			_ => self.format_class() == class,
		}
	}

	/// The capture device this endpoint is, if any.
	pub fn capture_device(self) -> Option<CaptureDevice> {
		match self {
			EndpointKind::Microphone => Some(CaptureDevice::Microphone),
			EndpointKind::Camera => Some(CaptureDevice::Camera),
			EndpointKind::Screen => Some(CaptureDevice::Screen),
			_ => None,
		}
	}
}

/// Bounded router error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RouterError {
	/// No free endpoint, edge or device-grant slot.
	TableFull,
	/// No endpoint has that id.
	NoEndpoint,
	/// No edge has that index.
	NoEdge,
	/// The endpoint kind cannot carry the format tag.
	BadFormat,
	/// The two endpoints carry different formats.
	FormatMismatch,
	/// An edge already connects these endpoints in this direction.
	DuplicateEdge,
	/// This service already holds a grant for the device.
	DuplicateGrant,
	/// The service holds no grant for the device.
	NoGrant,
	/// The caller token is not the endpoint owner token.
	NoAuthority,
	/// The capture gate refused the device for this service.
	CaptureDenied,
	/// The underlying buffer table refused the operation.
	Buffer(MediaError),
}

impl From<MediaError> for RouterError {
	fn from(error: MediaError) -> RouterError {
		RouterError::Buffer(error)
	}
}

impl RouterError {
	/// Stable short code for log lines and tests.
	pub fn code(self) -> &'static str {
		match self {
			RouterError::TableFull => "JROUTER_TABLE_FULL",
			RouterError::NoEndpoint => "JROUTER_NO_ENDPOINT",
			RouterError::NoEdge => "JROUTER_NO_EDGE",
			RouterError::BadFormat => "JROUTER_BAD_FORMAT",
			RouterError::FormatMismatch => "JROUTER_FORMAT_MISMATCH",
			RouterError::DuplicateEdge => "JROUTER_DUPLICATE_EDGE",
			RouterError::DuplicateGrant => "JROUTER_DUPLICATE_GRANT",
			RouterError::NoGrant => "JROUTER_NO_GRANT",
			RouterError::NoAuthority => "JROUTER_NO_AUTHORITY",
			RouterError::CaptureDenied => "JROUTER_CAPTURE_DENIED",
			RouterError::Buffer(_) => "JROUTER_BUFFER",
		}
	}
}

/// The privacy filter/permission seam: the router asks it before granting a
/// capture device to a service.
pub trait CaptureGate {
	/// True when `service` may open `device` right now.
	fn allow(&self, device: CaptureDevice, service: u16) -> bool;
}

/// A gate that denies every capture (the default until the user consents).
pub struct DenyAll;

impl CaptureGate for DenyAll {
	fn allow(&self, _device: CaptureDevice, _service: u16) -> bool {
		false
	}
}

/// A gate backed by a bounded per-service permission list: a service may hold
/// at most one bitmask entry (microphone, camera, screen).
#[derive(Clone, Copy)]
pub struct PermissionGate {
	entries: [(u16, u8); MAX_DEVICE_GRANTS],
	len: usize,
}

impl PermissionGate {
	/// An empty gate (denies every capture).
	pub const fn new() -> PermissionGate {
		PermissionGate { entries: [(0, 0); MAX_DEVICE_GRANTS], len: 0 }
	}

	/// Allow `service` to open `device` (the consent the user granted).
	pub fn allow_service(&mut self, service: u16, device: CaptureDevice) -> Result<(), RouterError> {
		for i in 0..self.len {
			if self.entries[i].0 == service {
				self.entries[i].1 |= device.bit();
				return Ok(());
			}
		}
		if self.len >= MAX_DEVICE_GRANTS {
			return Err(RouterError::TableFull);
		}
		self.entries[self.len] = (service, device.bit());
		self.len += 1;
		Ok(())
	}

	/// Withdraw every device permission from `service`; returns entries dropped.
	pub fn revoke_service(&mut self, service: u16) -> usize {
		let mut dropped = 0usize;
		let mut i = 0usize;
		while i < self.len {
			if self.entries[i].0 == service {
				dropped += 1;
				let mut j = i;
				while j + 1 < self.len {
					self.entries[j] = self.entries[j + 1];
					j += 1;
				}
				self.len -= 1;
			}
			else {
				i += 1;
			}
		}
		dropped
	}

	/// Whether the gate allows `device` for `service`.
	pub fn allows(&self, device: CaptureDevice, service: u16) -> bool {
		for i in 0..self.len {
			if self.entries[i].0 == service {
				return self.entries[i].1 & device.bit() != 0;
			}
		}
		false
	}

	/// Services on the gate.
	pub fn len(&self) -> usize {
		self.len
	}

	/// Whether the gate has no entries.
	pub fn is_empty(&self) -> bool {
		self.len == 0
	}
}

impl Default for PermissionGate {
	fn default() -> PermissionGate {
		PermissionGate::new()
	}
}

impl CaptureGate for PermissionGate {
	fn allow(&self, device: CaptureDevice, service: u16) -> bool {
		self.allows(device, service)
	}
}

/// One registered endpoint.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Endpoint {
	/// Endpoint id (its slot index).
	pub id: u16,
	/// What the endpoint connects.
	pub kind: EndpointKind,
	/// Format tag the endpoint offers or accepts.
	pub format: u32,
	/// Owning service id.
	pub service: u16,
	token: u64,
	active: bool,
}

impl Endpoint {
	/// The owner token: connecting or routing through this endpoint needs it.
	pub fn token(&self) -> u64 {
		self.token
	}

	/// Whether the endpoint is still live.
	pub fn is_active(&self) -> bool {
		self.active
	}
}

/// One directed edge from a producer endpoint to a consumer endpoint.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Edge {
	/// Producer endpoint id.
	pub from: u16,
	/// Consumer endpoint id.
	pub to: u16,
	/// Whether the edge is live.
	pub active: bool,
	routed: u32,
}

impl Edge {
	/// Buffer handles forwarded along this edge so far.
	pub fn routed(&self) -> u32 {
		self.routed
	}
}

/// One granted capture device.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DeviceGrant {
	/// The capture device.
	pub device: CaptureDevice,
	/// The service that may open it.
	pub service: u16,
}

/// What a successful buffer route returns: the consumer's read-only grant token
/// and the descriptor geometry (identical to the producer's buffer — no copy).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RouteDelivery {
	/// Buffer handle forwarded.
	pub handle: u32,
	/// Endpoint the buffer was routed to.
	pub to_endpoint: u16,
	/// Service that receives it.
	pub to_service: u16,
	/// Format tag of the edge.
	pub format: u32,
	/// Read-only grant token for the receiving service.
	pub token: u64,
	/// Buffer geometry (unchanged: zero copy).
	pub base: u64,
	pub offset: u64,
	pub length: u64,
	pub stride: u32,
	pub valid_start: u64,
	pub valid_end: u64,
}

/// The media router: endpoints, edges, capture grants and the buffer table.
pub struct MediaRouter {
	endpoints: [Option<Endpoint>; MAX_ENDPOINTS],
	edges: [Option<Edge>; MAX_EDGES],
	grants: [Option<DeviceGrant>; MAX_DEVICE_GRANTS],
	route_grants: [Option<(usize, u16, u32, u64)>; MAX_ROUTE_GRANTS],
	pipelines: [Option<Pipeline>; MAX_PIPELINES],
	next_pipeline: u16,
	buffers: MediaBuffers,
	routed: u32,
}

impl MediaRouter {
	/// A router with no endpoints, edges or grants.
	pub const fn new() -> MediaRouter {
		MediaRouter {
			endpoints: [None; MAX_ENDPOINTS],
			edges: [None; MAX_EDGES],
			grants: [None; MAX_DEVICE_GRANTS],
			route_grants: [None; MAX_ROUTE_GRANTS],
			pipelines: [None; MAX_PIPELINES],
			next_pipeline: 1,
			buffers: MediaBuffers::new(),
			routed: 0,
		}
	}

	/// Revoke every consumer grant the router delegated along `edge`.
	fn revoke_route_grants(&mut self, edge: usize) {
		for slot in 0..MAX_ROUTE_GRANTS {
			let token = match self.route_grants[slot] {
				Some((owner_edge, _service, _handle, token)) if owner_edge == edge => Some(token),
				_ => None,
			};
			if let Some(token) = token {
				let _ = self.buffers.revoke_token(token);
				self.route_grants[slot] = None;
			}
		}
	}

	/// Register an engine pipeline (a privileged audio/video service porting a
	/// codec/pipeline stage onto the router): the input and output formats
	/// must belong to the pipeline kind, and a pipeline that records must be
	/// granted its capture device by the privacy gate (`PermissionGate`), else
	/// the registration is refused with `CaptureDenied`. Bounded: at most
	/// `MAX_PIPELINES` live registrations. Answers the pipeline id.
	pub fn register_pipeline(
		&mut self,
		gate: &PermissionGate,
		service: u16,
		kind: PipelineKind,
		input_format: u32,
		output_format: u32,
		capture: Option<CaptureDevice>,
	) -> Result<u16, RouterError> {
		if service == 0 {
			return Err(RouterError::NoAuthority);
		}
		if !kind.accepts_format(input_format) || !kind.accepts_format(output_format) {
			return Err(RouterError::BadFormat);
		}
		if let Some(device) = capture {
			if !gate.allows(device, service) {
				return Err(RouterError::CaptureDenied);
			}
		}
		let slot = self
			.pipelines
			.iter()
			.position(|p| p.is_none())
			.ok_or(RouterError::TableFull)?;
		let id = self.next_pipeline;
		self.next_pipeline = self.next_pipeline.saturating_add(1).max(1);
		self.pipelines[slot] = Some(Pipeline {
			id,
			kind,
			service,
			input_format,
			output_format,
			capture,
			active: true,
		});
		Ok(id)
	}

	/// Look a registered pipeline up by id.
	pub fn pipeline(&self, id: u16) -> Option<&Pipeline> {
		self.pipelines
			.iter()
			.flatten()
			.find(|p| p.active && p.id == id)
	}

	/// Number of live pipelines owned by `service`.
	pub fn pipelines_of(&self, service: u16) -> usize {
		self.pipelines
			.iter()
			.flatten()
			.filter(|p| p.active && p.service == service)
			.count()
	}

	/// Revoke every pipeline a service registered (its grant/capability was
	/// revoked); answers how many were removed.
	pub fn revoke_pipelines(&mut self, service: u16) -> usize {
		let mut removed = 0usize;
		for slot in self.pipelines.iter_mut() {
			if let Some(pipeline) = slot {
				if pipeline.active && pipeline.service == service {
					*slot = None;
					removed += 1;
				}
			}
		}
		removed
	}

	/// Number of live engine pipelines.
	pub fn pipeline_count(&self) -> usize {
		self.pipelines.iter().flatten().filter(|p| p.active).count()
	}

	/// Check a consumer's delegated read access to a routed buffer: returns the
	/// descriptor when the router holds a live read grant on `handle` for
	/// `service`.
	pub fn consumer_check(&self, service: u16, handle: u32) -> Option<&BufferDesc> {
		for slot in self.route_grants.iter().flatten() {
			let (_edge, granted_service, granted_handle, token) = *slot;
			if granted_service == service && granted_handle == handle {
				if let Ok(desc) = self.buffers.check(service, token, handle, OP_READ) {
					return Some(desc);
				}
			}
		}
		None
	}

	/// The shared media buffer table (descriptors and grants).
	pub fn buffers(&self) -> &MediaBuffers {
		&self.buffers
	}

	/// Mutable access to the media buffer table (services create descriptors).
	pub fn buffers_mut(&mut self) -> &mut MediaBuffers {
		&mut self.buffers
	}

	/// Register an endpoint owned by `service`; returns `(id, owner_token)`.
	pub fn register(&mut self, kind: EndpointKind, format: u32, service: u16) -> Result<(u16, u64), RouterError> {
		if !kind.accepts(format) || format_class(format) == FormatClass::Unsupported {
			return Err(RouterError::BadFormat);
		}
		let slot = self
			.endpoints
			.iter()
			.position(|e| e.is_none())
			.ok_or(RouterError::TableFull)?;
		let id = slot as u16;
		let token = FIRST_ENDPOINT_TOKEN + id as u64;
		self.endpoints[slot] = Some(Endpoint { id, kind, format, service, token, active: true });
		Ok((id, token))
	}

	/// One endpoint by id.
	pub fn endpoint(&self, id: u16) -> Option<&Endpoint> {
		self.endpoints.get(id as usize).and_then(|e| e.as_ref())
	}

	/// Registered endpoints.
	pub fn endpoint_count(&self) -> usize {
		self.endpoints.iter().filter(|e| e.is_some()).count()
	}

	/// Connect endpoint `from` to endpoint `to`. Both owner tokens are required
	/// so neither service can wire the other's endpoint without consent; the
	/// formats must match exactly (the router never converts).
	pub fn connect(&mut self, from: u16, to: u16, from_token: u64, to_token: u64) -> Result<usize, RouterError> {
		if from == to {
			return Err(RouterError::FormatMismatch);
		}
		let a = *self.endpoint(from).ok_or(RouterError::NoEndpoint)?;
		let b = *self.endpoint(to).ok_or(RouterError::NoEndpoint)?;
		if !a.active || !b.active {
			return Err(RouterError::NoEndpoint);
		}
		if from_token != a.token || to_token != b.token {
			return Err(RouterError::NoAuthority);
		}
		if a.format != b.format || format_class(a.format) == FormatClass::Unsupported {
			return Err(RouterError::FormatMismatch);
		}
		for edge in self.edges.iter().flatten() {
			if edge.active && edge.from == from && edge.to == to {
				return Err(RouterError::DuplicateEdge);
			}
		}
		let slot = self.edges.iter().position(|e| e.is_none()).ok_or(RouterError::TableFull)?;
		self.edges[slot] = Some(Edge { from, to, active: true, routed: 0 });
		Ok(slot)
	}

	/// One edge by index.
	pub fn edge(&self, index: usize) -> Option<&Edge> {
		self.edges.get(index).and_then(|e| e.as_ref())
	}

	/// Live edges.
	pub fn edge_count(&self) -> usize {
		self.edges.iter().filter(|e| e.is_some()).count()
	}

	/// Disconnect an edge; either endpoint's owner token consents.
	pub fn disconnect(&mut self, index: usize, caller_token: u64) -> Result<(), RouterError> {
		let edge = self.edge(index).copied().ok_or(RouterError::NoEdge)?;
		let from = self.endpoint(edge.from).ok_or(RouterError::NoEndpoint)?;
		let to = self.endpoint(edge.to).ok_or(RouterError::NoEndpoint)?;
		if caller_token != from.token && caller_token != to.token {
			return Err(RouterError::NoAuthority);
		}
		self.edges[index] = None;
		self.revoke_route_grants(index);
		Ok(())
	}

	/// Route one buffer descriptor along an edge: the producer's endpoint token
	/// consents, the buffer must be the producer service's own and carry the
	/// edge's format, and the consumer receives a read-only grant in the buffer
	/// table. Returns the delivery (same geometry — zero copy).
	pub fn route(
		&mut self,
		edge_index: usize,
		endpoint_token: u64,
		buffer_token: u64,
		handle: u32,
	) -> Result<RouteDelivery, RouterError> {
		let edge = self.edge(edge_index).copied().ok_or(RouterError::NoEdge)?;
		if !edge.active {
			return Err(RouterError::NoEdge);
		}
		let from = *self.endpoint(edge.from).ok_or(RouterError::NoEndpoint)?;
		let to = *self.endpoint(edge.to).ok_or(RouterError::NoEndpoint)?;
		if endpoint_token != from.token {
			return Err(RouterError::NoAuthority);
		}
		// The descriptor must be readable by the producer service with the
		// producer's buffer token, and must carry the edge's format.
		let desc: BufferDesc = *self.buffers.check(from.service, buffer_token, handle, OP_READ)?;
		if desc.format_tag != from.format {
			return Err(RouterError::FormatMismatch);
		}
		// Delegate a read-only grant to the consumer service and confirm it.
		let token = self.buffers.grant(buffer_token, handle, to.service, OP_READ)?;
		let checked = *self.buffers.check(to.service, token, handle, OP_READ)?;
		if checked.handle != handle || checked.format_tag != from.format {
			let _ = self.buffers.revoke_token(token);
			return Err(RouterError::FormatMismatch);
		}
		let grant_slot = match self.route_grants.iter().position(|g| g.is_none()) {
			Some(slot) => slot,
			None => {
				let _ = self.buffers.revoke_token(token);
				return Err(RouterError::TableFull);
			}
		};
		self.route_grants[grant_slot] = Some((edge_index, to.service, handle, token));
		if let Some(edge) = self.edges[edge_index].as_mut() {
			edge.routed = edge.routed.saturating_add(1);
		}
		self.routed = self.routed.saturating_add(1);
		Ok(RouteDelivery {
			handle,
			to_endpoint: to.id,
			to_service: to.service,
			format: from.format,
			token,
			base: desc.base,
			offset: desc.offset,
			length: desc.length,
			stride: desc.stride,
			valid_start: desc.valid_start,
			valid_end: desc.valid_end,
		})
	}

	/// Buffer deliveries through the router so far.
	pub fn routed_count(&self) -> u32 {
		self.routed
	}

	/// Withdraw an endpoint (needs its owner token): it and its edges go.
	pub fn revoke_endpoint(&mut self, id: u16, caller_token: u64) -> Result<(), RouterError> {
		let slot = id as usize;
		let endpoint = self.endpoints.get(slot).and_then(|e| *e).ok_or(RouterError::NoEndpoint)?;
		if caller_token != endpoint.token {
			return Err(RouterError::NoAuthority);
		}
		self.endpoints[slot] = None;
		for index in 0..MAX_EDGES {
			let incident = match self.edges[index] {
				Some(e) => e.from == id || e.to == id,
				None => false,
			};
			if incident {
				self.edges[index] = None;
				self.revoke_route_grants(index);
			}
		}
		Ok(())
	}

	/// The service stopped (restart or exit): drop its endpoints, edges,
	/// capture grants and buffer grants. Returns entries dropped.
	pub fn revoke_service(&mut self, service: u16) -> usize {
		let mut dropped = 0usize;
		for endpoint in self.endpoints.iter_mut() {
			if let Some(e) = endpoint {
				if e.service == service {
					*endpoint = None;
					dropped += 1;
				}
			}
		}
		let mut live = [false; MAX_ENDPOINTS];
		for (index, endpoint) in self.endpoints.iter().enumerate() {
			live[index] = endpoint.is_some();
		}
		for index in 0..MAX_EDGES {
			let gone = match self.edges[index] {
				Some(e) => {
					!live.get(e.from as usize).copied().unwrap_or(false)
						|| !live.get(e.to as usize).copied().unwrap_or(false)
				}
				None => false,
			};
			if gone {
				self.edges[index] = None;
				self.revoke_route_grants(index);
				dropped += 1;
			}
		}
		for grant in self.grants.iter_mut() {
			if let Some(g) = grant {
				if g.service == service {
					*grant = None;
					dropped += 1;
				}
			}
		}
		dropped += self.buffers.revoke_service(service);
		dropped
	}

	/// Grant a capture device to `service` only when `gate` (the privacy filter
	/// and permissions seam) allows it.
	pub fn grant_device(
		&mut self,
		device: CaptureDevice,
		service: u16,
		gate: &impl CaptureGate,
	) -> Result<(), RouterError> {
		if !gate.allow(device, service) {
			return Err(RouterError::CaptureDenied);
		}
		for grant in self.grants.iter().flatten() {
			if grant.device == device && grant.service == service {
				return Err(RouterError::DuplicateGrant);
			}
		}
		let slot = self.grants.iter().position(|g| g.is_none()).ok_or(RouterError::TableFull)?;
		self.grants[slot] = Some(DeviceGrant { device, service });
		Ok(())
	}

	/// Whether `service` holds a live grant for `device`.
	pub fn device_granted(&self, device: CaptureDevice, service: u16) -> bool {
		self.grants
			.iter()
			.flatten()
			.any(|g| g.device == device && g.service == service)
	}

	/// Withdraw one capture grant.
	pub fn revoke_device(&mut self, device: CaptureDevice, service: u16) -> Result<(), RouterError> {
		for grant in self.grants.iter_mut() {
			if let Some(g) = grant {
				if g.device == device && g.service == service {
					*grant = None;
					return Ok(());
				}
			}
		}
		Err(RouterError::NoGrant)
	}

	/// Capture grants held.
	pub fn device_grant_count(&self) -> usize {
		self.grants.iter().filter(|g| g.is_some()).count()
	}
}

impl Default for MediaRouter {
	fn default() -> MediaRouter {
		MediaRouter::new()
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use j_media::{BufferSpec, DmaRing, MediaError, OP_WRITE};

	fn spec(owner: u16, format_tag: u32, length: u64) -> BufferSpec {
		BufferSpec {
			base: 0x1_0000_0000,
			offset: 0x1000,
			length,
			format_tag,
			stride: 0,
			owner,
			valid_start: 0,
			valid_end: length,
		}
	}

	#[test]
	fn endpoints_validate_kind_and_format() {
		let mut router = MediaRouter::new();
		let (audio_out, token) = router.register(EndpointKind::AudioOut, FORMAT_PCM_S16_LE, 2).expect("audio-out");
		assert_eq!(router.endpoint(audio_out).unwrap().kind.name(), "audio-out");
		assert_eq!(router.endpoint(audio_out).unwrap().token(), token);
		assert_eq!(router.endpoint(audio_out).unwrap().service, 2);
		assert_eq!(router.endpoint_count(), 1);
		// Kind/format mismatches and unknown tags are refused.
		assert_eq!(router.register(EndpointKind::AudioOut, FORMAT_VIDEO_RGBA8, 2), Err(RouterError::BadFormat));
		assert_eq!(router.register(EndpointKind::VideoIn, FORMAT_PCM_F32_LE, 3), Err(RouterError::BadFormat));
		assert_eq!(router.register(EndpointKind::AppStream, 0xDEAD_BEEF, 1), Err(RouterError::BadFormat));
		// An app stream accepts either family.
		let (app_audio, _) = router.register(EndpointKind::AppStream, FORMAT_PCM_F32_LE, 1).expect("app audio");
		let (app_video, _) = router.register(EndpointKind::AppStream, FORMAT_VIDEO_RGBA8, 1).expect("app video");
		assert_eq!(router.endpoint(app_audio).unwrap().kind.format_class(), FormatClass::Unsupported);
		assert_eq!(router.endpoint(app_video).unwrap().format, FORMAT_VIDEO_RGBA8);
		assert_eq!(format_class(FORMAT_PCM_S16_LE), FormatClass::Audio);
		assert_eq!(format_class(FORMAT_VIDEO_RGBA8), FormatClass::Video);
		assert_eq!(format_class(12345), FormatClass::Unsupported);
		// Capture endpoints name their devices.
		assert_eq!(EndpointKind::Screen.capture_device(), Some(CaptureDevice::Screen));
		assert_eq!(EndpointKind::Camera.capture_device(), Some(CaptureDevice::Camera));
		assert_eq!(EndpointKind::Microphone.capture_device(), Some(CaptureDevice::Microphone));
		assert_eq!(EndpointKind::AudioOut.capture_device(), None);
		// The endpoint table is bounded.
		let mut full = MediaRouter::new();
		for _ in 0..MAX_ENDPOINTS {
			full.register(EndpointKind::AppStream, FORMAT_PCM_S16_LE, 9).expect("endpoint");
		}
		assert_eq!(full.register(EndpointKind::AppStream, FORMAT_PCM_S16_LE, 9), Err(RouterError::TableFull));
	}

	#[test]
	fn connect_requires_endpoint_tokens_and_matching_format() {
		let mut router = MediaRouter::new();
		let (app, app_token) = router.register(EndpointKind::AppStream, FORMAT_PCM_S16_LE, 1).expect("app");
		let (out, out_token) = router.register(EndpointKind::AudioOut, FORMAT_PCM_S16_LE, 2).expect("out");
		let (video, video_token) = router.register(EndpointKind::VideoOut, FORMAT_VIDEO_RGBA8, 3).expect("video");
		let (app_f32, _) = router.register(EndpointKind::AppStream, FORMAT_PCM_F32_LE, 1).expect("app f32");
		// Both tokens are required.
		assert_eq!(router.connect(app, out, 0, out_token), Err(RouterError::NoAuthority));
		assert_eq!(router.connect(app, out, app_token, 0), Err(RouterError::NoAuthority));
		assert_eq!(router.connect(app, out, out_token, app_token), Err(RouterError::NoAuthority));
		// Cross-class and format differences are refused (no codec in the router).
		assert_eq!(router.connect(app, video, app_token, video_token), Err(RouterError::FormatMismatch));
		assert_eq!(router.connect(app, app, app_token, app_token), Err(RouterError::FormatMismatch));
		assert_eq!(router.connect(app_f32, out, 0x4D52_0004, out_token), Err(RouterError::FormatMismatch));
		assert_eq!(router.connect(999, out, app_token, out_token), Err(RouterError::NoEndpoint));
		// A matching pair connects once.
		let edge = router.connect(app, out, app_token, out_token).expect("connect");
		assert_eq!(router.edge(edge).unwrap().from, app);
		assert_eq!(router.edge(edge).unwrap().to, out);
		assert_eq!(router.edge_count(), 1);
		assert_eq!(router.connect(app, out, app_token, out_token), Err(RouterError::DuplicateEdge));
		// Disconnect needs one of the two tokens.
		assert_eq!(router.disconnect(edge, 0), Err(RouterError::NoAuthority));
		assert_eq!(router.disconnect(7, app_token), Err(RouterError::NoEdge));
		assert_eq!(router.disconnect(edge, app_token), Ok(()));
		assert_eq!(router.edge_count(), 0);
		// The edge table is bounded: every endpoint pair in both directions
		// fills 32 edges, and the next connection is refused.
		let mut full = MediaRouter::new();
		let ids: [(u16, u64); MAX_ENDPOINTS] = core::array::from_fn(|i| {
			let kind = if i % 2 == 0 { EndpointKind::AppStream } else { EndpointKind::AudioOut };
			full.register(kind, FORMAT_PCM_S16_LE, 1 + i as u16).expect("endpoint")
		});
		let mut made = 0usize;
		'fill: for a in 0..MAX_ENDPOINTS {
			for b in 0..MAX_ENDPOINTS {
				if a == b {
					continue;
				}
				if full.connect(ids[a].0, ids[b].0, ids[a].1, ids[b].1).is_err() {
					break 'fill;
				}
				made += 1;
			}
		}
		assert_eq!(made, MAX_EDGES);
		assert_eq!(full.edge_count(), MAX_EDGES);
		// The pair that would be the 33rd connection is refused.
		let extra = full.connect(ids[2].0, ids[3].0, ids[2].1, ids[3].1);
		assert_eq!(extra, Err(RouterError::TableFull));
	}

	#[test]
	fn buffer_route_grants_read_only_and_refuses_format_or_authority() {
		let mut router = MediaRouter::new();
		let (app, app_token) = router.register(EndpointKind::AppStream, FORMAT_PCM_S16_LE, 1).expect("app");
		let (out, out_token) = router.register(EndpointKind::AudioOut, FORMAT_PCM_S16_LE, 2).expect("out");
		let edge = router.connect(app, out, app_token, out_token).expect("edge");
		let (handle, buffer_token) = router
			.buffers_mut()
			.create(spec(1, FORMAT_PCM_S16_LE, 8192))
			.expect("buffer");
		let delivery = router.route(edge, app_token, buffer_token, handle).expect("route");
		assert_eq!(delivery.handle, handle);
		assert_eq!(delivery.to_service, 2);
		assert_eq!(delivery.to_endpoint, out);
		assert_eq!(delivery.format, FORMAT_PCM_S16_LE);
		// Zero copy: the geometry and valid range are the producer's.
		assert_eq!(delivery.base, 0x1_0000_0000);
		assert_eq!(delivery.offset, 0x1000);
		assert_eq!(delivery.length, 8192);
		assert_eq!(delivery.valid_start, 0);
		assert_eq!(delivery.valid_end, 8192);
		// The consumer reads with its token and cannot write through it.
		let desc = router.buffers().check(2, delivery.token, handle, OP_READ).expect("consumer read");
		assert_eq!(desc.base, delivery.base);
		assert_eq!(router.consumer_check(2, handle).map(|d| d.length), Some(8192));
		assert!(router.consumer_check(3, handle).is_none());
		assert_eq!(router.buffers().check(2, delivery.token, handle, OP_WRITE), Err(MediaError::RightsDenied));
		assert_eq!(router.routed_count(), 1);
		assert_eq!(router.edge(edge).unwrap().routed(), 1);
		// A buffer of another format or another owner is refused.
		let (f32_handle, f32_token) = router
			.buffers_mut()
			.create(spec(1, FORMAT_PCM_F32_LE, 4096))
			.expect("f32 buffer");
		assert_eq!(
			router.route(edge, app_token, f32_token, f32_handle),
			Err(RouterError::FormatMismatch)
		);
		let (other_handle, other_token) = router
			.buffers_mut()
			.create(spec(7, FORMAT_PCM_S16_LE, 4096))
			.expect("other buffer");
		assert_eq!(
			router.route(edge, app_token, other_token, other_handle),
			Err(RouterError::Buffer(MediaError::WrongService))
		);
		// Wrong endpoint token or missing buffer refused.
		assert_eq!(
			router.route(edge, out_token, buffer_token, handle),
			Err(RouterError::NoAuthority)
		);
		assert_eq!(router.route(edge, app_token, buffer_token, 999), Err(RouterError::Buffer(MediaError::NoDescriptor)));
		assert_eq!(router.route(9, app_token, buffer_token, handle), Err(RouterError::NoEdge));
		assert_eq!(RouterError::CaptureDenied.code(), "JROUTER_CAPTURE_DENIED");
		assert_eq!(RouterError::Buffer(MediaError::BadToken).code(), "JROUTER_BUFFER");
	}

	#[test]
	fn capture_devices_need_privacy_consent() {
		let mut router = MediaRouter::new();
		// Default gate denies everything.
		assert_eq!(
			router.grant_device(CaptureDevice::Screen, 3, &DenyAll),
			Err(RouterError::CaptureDenied)
		);
		assert!(!router.device_granted(CaptureDevice::Screen, 3));
		assert_eq!(router.device_grant_count(), 0);
		// The privacy filter consents per service and device.
		let mut gate = PermissionGate::new();
		assert!(gate.is_empty());
		assert_eq!(gate.allow_service(1, CaptureDevice::Microphone), Ok(()));
		assert_eq!(gate.allow_service(1, CaptureDevice::Camera), Ok(()));
		assert_eq!(gate.len(), 1);
		assert!(gate.allows(CaptureDevice::Microphone, 1));
		assert!(!gate.allows(CaptureDevice::Screen, 1));
		assert!(!gate.allows(CaptureDevice::Microphone, 2));
		assert_eq!(router.grant_device(CaptureDevice::Microphone, 1, &gate), Ok(()));
		assert_eq!(router.grant_device(CaptureDevice::Camera, 1, &gate), Ok(()));
		assert_eq!(
			router.grant_device(CaptureDevice::Screen, 1, &gate),
			Err(RouterError::CaptureDenied)
		);
		assert_eq!(
			router.grant_device(CaptureDevice::Microphone, 2, &gate),
			Err(RouterError::CaptureDenied)
		);
		// No duplicate grant.
		assert_eq!(
			router.grant_device(CaptureDevice::Microphone, 1, &gate),
			Err(RouterError::DuplicateGrant)
		);
		assert!(router.device_granted(CaptureDevice::Microphone, 1));
		assert!(router.device_granted(CaptureDevice::Camera, 1));
		assert!(!router.device_granted(CaptureDevice::Microphone, 2));
		assert_eq!(router.device_grant_count(), 2);
		// Revoking one device leaves the other; revoking an unknown grant fails.
		assert_eq!(router.revoke_device(CaptureDevice::Camera, 1), Ok(()));
		assert!(!router.device_granted(CaptureDevice::Camera, 1));
		assert_eq!(router.revoke_device(CaptureDevice::Camera, 1), Err(RouterError::NoGrant));
		assert_eq!(router.revoke_device(CaptureDevice::Camera, 1), Err(RouterError::NoGrant));
		// The permission gate drops a service's consents and is bounded.
		assert_eq!(gate.revoke_service(1), 1);
		assert!(gate.is_empty());
		for service in 1..=(MAX_DEVICE_GRANTS as u16) {
			assert_eq!(gate.allow_service(service, CaptureDevice::Screen), Ok(()));
		}
		assert_eq!(gate.allow_service(999, CaptureDevice::Screen), Err(RouterError::TableFull));
		// The grant table is bounded too.
		let mut all = PermissionGate::new();
		for service in 1..=(MAX_DEVICE_GRANTS as u16) {
			all.allow_service(service, CaptureDevice::Screen).expect("gate");
		}
		let mut full = MediaRouter::new();
		for service in 1..=(MAX_DEVICE_GRANTS as u16) {
			full.grant_device(CaptureDevice::Screen, service, &all).expect("grant");
		}
		assert_eq!(
			full.grant_device(CaptureDevice::Screen, 20, &all),
			Err(RouterError::CaptureDenied)
		);
		// The gate already allows service 1; a second device for it reaches the
		// router's full grant table.
		all.allow_service(1, CaptureDevice::Camera).expect("gate bit");
		assert_eq!(
			full.grant_device(CaptureDevice::Camera, 1, &all),
			Err(RouterError::TableFull)
		);
		assert_eq!(full.device_granted(CaptureDevice::Screen, 1), true);
		assert_eq!(full.device_granted(CaptureDevice::Screen, 20), false);
	}

	#[test]
	fn service_restart_drops_endpoints_edges_and_capture() {
		let mut router = MediaRouter::new();
		let (app, app_token) = router.register(EndpointKind::AppStream, FORMAT_PCM_S16_LE, 1).expect("app");
		let (out, out_token) = router.register(EndpointKind::AudioOut, FORMAT_PCM_S16_LE, 2).expect("out");
		let (app2, app2_token) = router.register(EndpointKind::AppStream, FORMAT_PCM_S16_LE, 1).expect("app2");
		let edge = router.connect(app, out, app_token, out_token).expect("edge");
		let edge2 = router.connect(app2, out, app2_token, out_token).expect("edge2");
		let mut gate = PermissionGate::new();
		gate.allow_service(1, CaptureDevice::Microphone).expect("gate");
		router.grant_device(CaptureDevice::Microphone, 1, &gate).expect("grant");
		let (handle, buffer_token) = router.buffers_mut().create(spec(1, FORMAT_PCM_S16_LE, 4096)).expect("buffer");
		let delivery = router.route(edge, app_token, buffer_token, handle).expect("route");
		assert!(router.buffers().check(2, delivery.token, handle, OP_READ).is_ok());
		// Service 1 restarts: its endpoints, its edges, its capture and its
		// buffer grants all go; service 2's endpoint stays.
		let dropped = router.revoke_service(1);
		assert!(dropped >= 4, "dropped {}", dropped);
		assert!(router.endpoint(app).is_none());
		assert!(router.endpoint(app2).is_none());
		assert!(router.endpoint(out).is_some());
		assert_eq!(router.edge(edge), None);
		assert_eq!(router.edge(edge2), None);
		assert_eq!(router.edge_count(), 0);
		assert!(!router.device_granted(CaptureDevice::Microphone, 1));
		assert_eq!(router.device_grant_count(), 0);
		assert_eq!(router.buffers().check(2, delivery.token, handle, OP_READ), Err(MediaError::BadToken));
		// Endpoint revocation needs the owner token and drops incident edges.
		let (fresh, fresh_token) = router.register(EndpointKind::AppStream, FORMAT_PCM_S16_LE, 9).expect("fresh");
		let e = router.connect(fresh, out, fresh_token, out_token).expect("connect");
		assert_eq!(router.revoke_endpoint(fresh, 0), Err(RouterError::NoAuthority));
		assert_eq!(router.revoke_endpoint(fresh, fresh_token), Ok(()));
		assert_eq!(router.edge(e), None);
		assert!(router.endpoint(fresh).is_none());
	}

	#[test]
	fn audio_and_video_services_exchange_zero_copy_buffers() {
		// The Slice 6 exit in host form: an audio service plays a PCM buffer to
		// the audio-out endpoint at real-time class, a video service routes a
		// video buffer to video-out, neither copy payload, and a capture device
		// is granted only to the authorised service.
		let mut router = MediaRouter::new();
		let (audio_app, audio_token) = router.register(EndpointKind::AppStream, FORMAT_PCM_S16_LE, 1).expect("audio app");
		let (audio_out, out_token) = router.register(EndpointKind::AudioOut, FORMAT_PCM_S16_LE, 2).expect("audio out");
		let (video_app, video_token) = router.register(EndpointKind::AppStream, FORMAT_VIDEO_RGBA8, 3).expect("video app");
		let (video_out, vout_token) = router.register(EndpointKind::VideoOut, FORMAT_VIDEO_RGBA8, 4).expect("video out");
		let audio_edge = router.connect(audio_app, audio_out, audio_token, out_token).expect("audio edge");
		let video_edge = router.connect(video_app, video_out, video_token, vout_token).expect("video edge");
		// The router never crosses families: audio to video is refused.
		assert_eq!(
			router.connect(audio_app, video_out, audio_token, vout_token),
			Err(RouterError::FormatMismatch)
		);
		// Audio service: create a PCM buffer and route it; play frames through a
		// DMA ring while it is queued.
		let (pcm_handle, pcm_token) = router.buffers_mut().create(spec(1, FORMAT_PCM_S16_LE, 48000)).expect("pcm");
		let pcm = router.route(audio_edge, audio_token, pcm_token, pcm_handle).expect("pcm route");
		assert_eq!(pcm.to_service, 2);
		let mut ring = DmaRing::new(16, 4).expect("ring");
		ring.fill(8).expect("fill");
		ring.queue(8).expect("queue");
		while !ring.is_empty() {
			ring.consume(1).expect("consume");
		}
		assert_eq!(ring.queued_frames(), 0);
		assert_eq!(ring.bytes_queued(), 0);
		// Video service: a video buffer with a stride routes independently and
		// keeps its geometry (zero copy).
		let mut video_spec = spec(3, FORMAT_VIDEO_RGBA8, 1024 * 4 * 8);
		video_spec.stride = 1024 * 4;
		let (video_handle, video_buffer_token) = router.buffers_mut().create(video_spec).expect("video buffer");
		let video = router.route(video_edge, video_token, video_buffer_token, video_handle).expect("video route");
		assert_eq!(video.to_service, 4);
		assert_eq!(video.length, 1024 * 4 * 8);
		assert_eq!(video.stride, 1024 * 4);
		// Cross-routing a buffer into the wrong family is refused.
		assert_eq!(
			router.route(video_edge, video_token, pcm_token, pcm_handle),
			Err(RouterError::Buffer(MediaError::WrongService))
		);
		// Both consumers read with their own read-only grants.
		assert!(router.buffers().check(2, pcm.token, pcm_handle, OP_READ).is_ok());
		assert!(router.buffers().check(4, video.token, video_handle, OP_READ).is_ok());
		assert_eq!(router.buffers().check(4, video.token, video_handle, OP_WRITE), Err(MediaError::RightsDenied));
		// Capture is granted only to the authorised service: the screen to the
		// capture service (5), the microphone to the audio service (1).
		let mut gate = PermissionGate::new();
		gate.allow_service(1, CaptureDevice::Microphone).expect("mic consent");
		gate.allow_service(5, CaptureDevice::Screen).expect("screen consent");
		router.grant_device(CaptureDevice::Microphone, 1, &gate).expect("mic grant");
		router.grant_device(CaptureDevice::Screen, 5, &gate).expect("screen grant");
		assert!(!router.device_granted(CaptureDevice::Microphone, 3));
		assert_eq!(
			router.grant_device(CaptureDevice::Microphone, 3, &gate),
			Err(RouterError::CaptureDenied)
		);
		assert_eq!(
			router.grant_device(CaptureDevice::Camera, 5, &gate),
			Err(RouterError::CaptureDenied)
		);
		assert_eq!(router.routed_count(), 2);
	}
}
