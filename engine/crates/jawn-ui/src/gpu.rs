//! Optional wgpu backend for the retained scene.
//!
//! The scene stays backend-neutral: this module turns the same clear/fill
//! operations into a triangle list on a wgpu render pass and reads the target
//! back for tests and the first host adapters. It is behind the `gpu` feature
//! so the default crate stays dependency-free.

use crate::geometry::Rect;
use crate::pixel::{Color, FrameBuffer};
use crate::renderer::RenderTarget;
use crate::scene::Scene;

const SHADER: &str = r#"
struct VsIn {
    @location(0) pos: vec2<f32>,
    @location(1) color: vec4<f32>,
}
struct VsOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) color: vec4<f32>,
}
@vertex
fn vs_main(in: VsIn) -> VsOut {
    var out: VsOut;
    out.pos = vec4<f32>(in.pos, 0.0, 1.0);
    out.color = in.color;
    return out;
}
@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    return in.color;
}
"#;

#[repr(C)]
#[derive(Clone, Copy)]
struct Vertex {
    pos: [f32; 2],
    color: [f32; 4],
}

const ATTRIBUTES: [wgpu::VertexAttribute; 2] =
    wgpu::vertex_attr_array![0 => Float32x2, 1 => Float32x4];

#[derive(Default)]
struct GpuOps {
    clear: Option<Color>,
    rects: Vec<(Rect, Color)>,
}

impl RenderTarget for GpuOps {
    fn clear(&mut self, color: Color) {
        self.clear = Some(color);
    }

    fn clear_rect(&mut self, _rect: Rect, color: Color) {
        // The GPU path paints the whole scene and reads it back; only the CPU
        // fallback uses damage-clipped painting today.
        self.clear = Some(color);
    }

    fn fill_rect(&mut self, rect: Rect, color: Color) {
        if !rect.is_empty() && color.a != 0 {
            self.rects.push((rect, color));
        }
    }
}

/// An offscreen wgpu renderer for one scene size.
pub struct GpuRenderer {
    device: wgpu::Device,
    queue: wgpu::Queue,
    pipeline: wgpu::RenderPipeline,
    texture: wgpu::Texture,
    view: wgpu::TextureView,
    width: u32,
    height: u32,
}

impl GpuRenderer {
    /// Build a renderer for an offscreen target, or `None` when no adapter
    /// (including a software fallback) is available.
    pub fn new(width: u32, height: u32) -> Option<GpuRenderer> {
        if width == 0 || height == 0 {
            return None;
        }
        let instance = wgpu::Instance::new(wgpu::InstanceDescriptor::default());
        let adapter = block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::LowPower,
            compatible_surface: None,
            force_fallback_adapter: false,
        }))
        .or_else(|| {
            block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
                power_preference: wgpu::PowerPreference::LowPower,
                compatible_surface: None,
                force_fallback_adapter: true,
            }))
        })?;
        let (device, queue) = block_on(adapter.request_device(
            &wgpu::DeviceDescriptor {
                label: Some("jawn-ui gpu"),
                required_features: wgpu::Features::empty(),
                required_limits: wgpu::Limits::downlevel_defaults(),
            },
            None,
        ))
        .ok()?;

        let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("jawn-ui rect shader"),
            source: wgpu::ShaderSource::Wgsl(SHADER.into()),
        });
        let pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("jawn-ui rect pipeline"),
            layout: None,
            vertex: wgpu::VertexState {
                module: &shader,
                entry_point: "vs_main",
                compilation_options: Default::default(),
                buffers: &[wgpu::VertexBufferLayout {
                    array_stride: std::mem::size_of::<Vertex>() as wgpu::BufferAddress,
                    step_mode: wgpu::VertexStepMode::Vertex,
                    attributes: &ATTRIBUTES,
                }],
            },
            primitive: wgpu::PrimitiveState {
                topology: wgpu::PrimitiveTopology::TriangleList,
                strip_index_format: None,
                front_face: wgpu::FrontFace::Ccw,
                cull_mode: None,
                unclipped_depth: false,
                polygon_mode: wgpu::PolygonMode::Fill,
                conservative: false,
            },
            depth_stencil: None,
            multisample: wgpu::MultisampleState::default(),
            fragment: Some(wgpu::FragmentState {
                module: &shader,
                entry_point: "fs_main",
                compilation_options: Default::default(),
                targets: &[Some(wgpu::ColorTargetState {
                    format: wgpu::TextureFormat::Rgba8Unorm,
                    blend: Some(wgpu::BlendState::ALPHA_BLENDING),
                    write_mask: wgpu::ColorWrites::ALL,
                })],
            }),
            multiview: None,
        });

        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("jawn-ui gpu target"),
            size: wgpu::Extent3d {
                width,
                height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());

        Some(GpuRenderer {
            device,
            queue,
            pipeline,
            texture,
            view,
            width,
            height,
        })
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    /// Render one scene frame if it needs one; false when idle.
    pub fn render_scene(&mut self, scene: &mut Scene) -> bool {
        let mut ops = GpuOps::default();
        if !scene.render(&mut ops) {
            return false;
        }
        self.draw(&ops);
        true
    }

    /// Draw the whole scene into the offscreen texture regardless of damage.
    pub fn paint_scene(&mut self, scene: &Scene) {
        let mut ops = GpuOps::default();
        scene.paint(&mut ops);
        self.draw(&ops);
    }

    /// Draw the whole scene and copy the pixels into a CPU target.
    pub fn paint_into(&mut self, scene: &Scene, frame: &mut FrameBuffer) -> bool {
        if frame.width() != self.width || frame.height() != self.height {
            return false;
        }
        self.paint_scene(scene);
        match self.read_pixels() {
            Some(pixels) => frame.copy_pixels(&pixels),
            None => false,
        }
    }

    /// Read the rendered texture back as straight RGBA rows.
    pub fn read_pixels(&mut self) -> Option<Vec<Color>> {
        let width = self.width;
        let height = self.height;
        let unpadded = width * 4;
        let align = wgpu::COPY_BYTES_PER_ROW_ALIGNMENT;
        let padded = (unpadded + align - 1) / align * align;
        let buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("jawn-ui gpu readback"),
            size: padded as u64 * height as u64,
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });
        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor {
                label: Some("jawn-ui gpu readback encoder"),
            });
        encoder.copy_texture_to_buffer(
            wgpu::ImageCopyTexture {
                texture: &self.texture,
                mip_level: 0,
                origin: wgpu::Origin3d::ZERO,
                aspect: wgpu::TextureAspect::All,
            },
            wgpu::ImageCopyBuffer {
                buffer: &buffer,
                layout: wgpu::ImageDataLayout {
                    offset: 0,
                    bytes_per_row: Some(padded),
                    rows_per_image: Some(height),
                },
            },
            wgpu::Extent3d {
                width,
                height,
                depth_or_array_layers: 1,
            },
        );
        self.queue.submit(Some(encoder.finish()));

        let slice = buffer.slice(..);
        let (sender, receiver) = std::sync::mpsc::channel();
        slice.map_async(wgpu::MapMode::Read, move |result| {
            let _ = sender.send(result);
        });
        let _ = self.device.poll(wgpu::Maintain::Wait);
        receiver.recv().ok()?.ok()?;

        let data = slice.get_mapped_range();
        let mut pixels = Vec::with_capacity((width * height) as usize);
        for row in 0..height {
            let start = (row * padded) as usize;
            for col in 0..width {
                let offset = start + (col * 4) as usize;
                pixels.push(Color::rgba(
                    data[offset],
                    data[offset + 1],
                    data[offset + 2],
                    data[offset + 3],
                ));
            }
        }
        drop(data);
        buffer.unmap();
        Some(pixels)
    }

    fn draw(&mut self, ops: &GpuOps) {
        let mut vertices = Vec::new();
        let clip = Rect::new(0, 0, self.width as i32, self.height as i32);
        for &(rect, color) in &ops.rects {
            let r = rect.intersect(clip);
            if r.is_empty() {
                continue;
            }
            let (x0, y0) = ndc(r.x as f32, r.y as f32, self.width, self.height);
            let (x1, y1) = ndc(
                r.right() as f32,
                r.bottom() as f32,
                self.width,
                self.height,
            );
            let c = [
                color.r as f32 / 255.0,
                color.g as f32 / 255.0,
                color.b as f32 / 255.0,
                color.a as f32 / 255.0,
            ];
            let tl = Vertex { pos: [x0, y0], color: c };
            let tr = Vertex { pos: [x1, y0], color: c };
            let bl = Vertex { pos: [x0, y1], color: c };
            let br = Vertex { pos: [x1, y1], color: c };
            vertices.extend_from_slice(&[tl, tr, bl, tr, br, bl]);
        }

        let clear = ops.clear.unwrap_or(Color::TRANSPARENT);
        let clear = wgpu::Color {
            r: clear.r as f64 / 255.0,
            g: clear.g as f64 / 255.0,
            b: clear.b as f64 / 255.0,
            a: clear.a as f64 / 255.0,
        };
        let vertex_buffer = if vertices.is_empty() {
            None
        } else {
            let bytes = vertex_bytes(&vertices);
            let buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("jawn-ui gpu vertices"),
                size: bytes.len() as u64,
                usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
            self.queue.write_buffer(&buffer, 0, &bytes);
            Some(buffer)
        };

        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor {
                label: Some("jawn-ui gpu encoder"),
            });
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("jawn-ui gpu pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &self.view,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(clear),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            pass.set_pipeline(&self.pipeline);
            if let Some(buffer) = vertex_buffer.as_ref() {
                pass.set_vertex_buffer(0, buffer.slice(..));
                pass.draw(0..vertices.len() as u32, 0..1);
            }
        }
        self.queue.submit(Some(encoder.finish()));
    }
}

fn ndc(x: f32, y: f32, width: u32, height: u32) -> (f32, f32) {
    (
        (x / width as f32) * 2.0 - 1.0,
        1.0 - (y / height as f32) * 2.0,
    )
}

fn vertex_bytes(vertices: &[Vertex]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(vertices.len() * std::mem::size_of::<Vertex>());
    for vertex in vertices {
        for value in vertex.pos.iter().chain(vertex.color.iter()) {
            bytes.extend_from_slice(&value.to_ne_bytes());
        }
    }
    bytes
}

fn block_on<F: std::future::Future>(future: F) -> F::Output {
    use std::sync::Arc;
    use std::task::{Context, Poll, Wake, Waker};

    struct ThreadWake(std::thread::Thread);
    impl Wake for ThreadWake {
        fn wake(self: Arc<Self>) {
            self.0.unpark();
        }
    }

    let waker = Waker::from(Arc::new(ThreadWake(std::thread::current())));
    let mut context = Context::from_waker(&waker);
    let mut future = Box::pin(future);
    loop {
        match future.as_mut().poll(&mut context) {
            Poll::Ready(value) => return value,
            Poll::Pending => std::thread::park(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scene::Node;

    #[test]
    fn gpu_renders_a_scene_when_an_adapter_is_available() {
        let mut renderer = match GpuRenderer::new(16, 16) {
            Some(renderer) => renderer,
            None => {
                eprintln!("skipping gpu test: no wgpu adapter on this machine");
                return;
            }
        };
        let mut scene = Scene::new();
        scene.insert(Node::fill(Rect::new(2, 2, 4, 4), Color::RED));
        assert!(renderer.render_scene(&mut scene));
        assert!(!renderer.render_scene(&mut scene), "an idle scene draws nothing");
        let pixels = renderer.read_pixels().expect("readback");
        let pixel = |x: u32, y: u32| pixels[(y * renderer.width() + x) as usize];
        assert_eq!(pixel(2, 2), Color::RED);
        assert_eq!(pixel(7, 7), Color::TRANSPARENT);
    }
}
