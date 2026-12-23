//! Optional Wayland surface adapter for the retained scene.
//!
//! This is the client-side bridge to `jawnos-compositor` (or any Wayland
//! compositor): it binds `wl_compositor`, `wl_shm` and `xdg_wm_base`, creates
//! one toplevel and presents the CPU target as a `wl_shm` buffer. The
//! compositor stays C/wlroots; this module never links wlroots.
//!
//! It is behind the `wayland` feature and is a first adapter, not a full
//! windowing layer: resize/config events and buffer release handling come with
//! the compositor seam slice.

use std::fs::File;
use std::io::{Seek, SeekFrom, Write};
use std::os::fd::{AsFd, FromRawFd};

use wayland_client::{
    delegate_noop,
    protocol::{wl_buffer, wl_compositor, wl_registry, wl_shm, wl_shm_pool, wl_surface},
    Connection, Dispatch, EventQueue, QueueHandle,
};
use wayland_protocols::xdg::shell::client::{xdg_surface, xdg_toplevel, xdg_wm_base};

use crate::pixel::FrameBuffer;
use crate::wayland_buffer::ShmBuffer;

/// One `wl_shm` toplevel owned by the engine.
pub struct WaylandWindow {
    event_queue: EventQueue<State>,
    state: State,
}

struct State {
    title: String,
    width: u32,
    height: u32,
    running: bool,
    configured: bool,
    compositor: Option<wl_compositor::WlCompositor>,
    shm: Option<wl_shm::WlShm>,
    wm_base: Option<xdg_wm_base::XdgWmBase>,
    surface: Option<wl_surface::WlSurface>,
    xdg: Option<(xdg_surface::XdgSurface, xdg_toplevel::XdgToplevel)>,
    buffer: Option<wl_buffer::WlBuffer>,
    files: Vec<File>,
}

impl WaylandWindow {
    /// Connect and create a configured toplevel of the requested buffer size.
    pub fn open(title: &str, width: u32, height: u32) -> Result<WaylandWindow, String> {
        if width == 0 || height == 0 {
            return Err("window dimensions must be non-zero".into());
        }
        let conn = Connection::connect_to_env().map_err(|e| e.to_string())?;
        let mut event_queue = conn.new_event_queue();
        let qh = event_queue.handle();
        let display = conn.display();
        display.get_registry(&qh, ());

        let mut state = State {
            title: title.to_string(),
            width,
            height,
            running: true,
            configured: false,
            compositor: None,
            shm: None,
            wm_base: None,
            surface: None,
            xdg: None,
            buffer: None,
            files: Vec::new(),
        };

        event_queue
            .roundtrip(&mut state)
            .map_err(|e| e.to_string())?;
        for _ in 0..8 {
            if state.configured || !state.running {
                break;
            }
            event_queue
                .roundtrip(&mut state)
                .map_err(|e| e.to_string())?;
        }
        if !state.configured {
            return Err("the compositor did not configure the window".into());
        }
        Ok(WaylandWindow { event_queue, state })
    }

    /// Present a painted CPU frame as one shm buffer.
    pub fn present(&mut self, frame: &FrameBuffer) -> Result<(), String> {
        if !self.state.running || !self.state.configured {
            return Err("window is not configured".into());
        }
        let surface = self
            .state
            .surface
            .as_ref()
            .ok_or_else(|| "window has no surface".to_string())?;
        let shm_global = self
            .state
            .shm
            .as_ref()
            .ok_or_else(|| "wl_shm is unavailable".to_string())?;
        let buffer = ShmBuffer::from_frame(frame);
        let mut file = create_memfd(buffer.byte_len())?;
        file.seek(SeekFrom::Start(0))
            .map_err(|e| e.to_string())?;
        file.write_all(&buffer.bytes)
            .map_err(|e| e.to_string())?;
        file.flush().map_err(|e| e.to_string())?;

        let qh: QueueHandle<State> = self.event_queue.handle();
        let pool = shm_global.create_pool(file.as_fd(), buffer.byte_len() as i32, &qh, ());
        let wl_buffer = pool.create_buffer(
            0,
            buffer.width as i32,
            buffer.height as i32,
            buffer.stride as i32,
            wl_shm::Format::Argb8888,
            &qh,
            (),
        );
        surface.attach(Some(&wl_buffer), 0, 0);
        surface.damage(0, 0, buffer.width as i32, buffer.height as i32);
        surface.commit();
        self.state.buffer = Some(wl_buffer);
        self.state.files.push(file);
        self.event_queue.flush().map_err(|e| e.to_string())
    }

    pub fn is_running(&self) -> bool {
        self.state.running
    }

    pub fn width(&self) -> u32 {
        self.state.width
    }

    pub fn height(&self) -> u32 {
        self.state.height
    }
}

impl State {
    fn init_xdg(&mut self, qh: &QueueHandle<State>) {
        let Some(wm_base) = self.wm_base.as_ref() else {
            return;
        };
        let Some(compositor) = self.compositor.as_ref() else {
            return;
        };
        if self.surface.is_some() {
            return;
        }
        let surface = compositor.create_surface(qh, ());
        let xdg_surface = wm_base.get_xdg_surface(&surface, qh, ());
        let toplevel = xdg_surface.get_toplevel(qh, ());
        toplevel.set_title(self.title.clone());
        surface.commit();
        self.surface = Some(surface);
        self.xdg = Some((xdg_surface, toplevel));
    }
}

impl Dispatch<wl_registry::WlRegistry, ()> for State {
    fn event(
        state: &mut Self,
        registry: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &(),
        _: &Connection,
        qh: &QueueHandle<Self>,
    ) {
        if let wl_registry::Event::Global {
            name,
            interface,
            version,
        } = event
        {
            match interface.as_str() {
                "wl_compositor" => {
                    state.compositor = Some(registry.bind::<wl_compositor::WlCompositor, _, _>(
                        name,
                        version.min(4),
                        qh,
                        (),
                    ));
                }
                "wl_shm" => {
                    state.shm = Some(registry.bind::<wl_shm::WlShm, _, _>(
                        name,
                        version.min(1),
                        qh,
                        (),
                    ));
                }
                "xdg_wm_base" => {
                    state.wm_base = Some(registry.bind::<xdg_wm_base::XdgWmBase, _, _>(
                        name,
                        version.min(1),
                        qh,
                        (),
                    ));
                }
                _ => {}
            }
            state.init_xdg(qh);
        }
    }
}

impl Dispatch<xdg_wm_base::XdgWmBase, ()> for State {
    fn event(
        _state: &mut Self,
        wm_base: &xdg_wm_base::XdgWmBase,
        event: xdg_wm_base::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let xdg_wm_base::Event::Ping { serial } = event {
            wm_base.pong(serial);
        }
    }
}

impl Dispatch<xdg_surface::XdgSurface, ()> for State {
    fn event(
        state: &mut Self,
        xdg_surface: &xdg_surface::XdgSurface,
        event: xdg_surface::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let xdg_surface::Event::Configure { serial, .. } = event {
            xdg_surface.ack_configure(serial);
            state.configured = true;
        }
    }
}

impl Dispatch<xdg_toplevel::XdgToplevel, ()> for State {
    fn event(
        state: &mut Self,
        _toplevel: &xdg_toplevel::XdgToplevel,
        event: xdg_toplevel::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let xdg_toplevel::Event::Close = event {
            state.running = false;
        }
    }
}

delegate_noop!(State: ignore wl_compositor::WlCompositor);
delegate_noop!(State: ignore wl_surface::WlSurface);
delegate_noop!(State: ignore wl_shm::WlShm);
delegate_noop!(State: ignore wl_shm_pool::WlShmPool);
delegate_noop!(State: ignore wl_buffer::WlBuffer);

fn create_memfd(len: usize) -> Result<File, String> {
    let name = b"jawn-ui-shm\0";
    let fd = unsafe { libc::memfd_create(name.as_ptr() as *const libc::c_char, 0) };
    if fd < 0 {
        return Err(format!(
            "memfd_create failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    let file = unsafe { File::from_raw_fd(fd) };
    file.set_len(len as u64).map_err(|e| e.to_string())?;
    Ok(file)
}
