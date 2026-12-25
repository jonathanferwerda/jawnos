//! Non-DOS WebGL core shim for `jawn-web` (A7).
//!
//! `WebGlContext` models the small WebGL surface the non-DOS 3D previews use
//! (`WebGLRenderingContext` detection, shader/program objects, vertex buffers,
//! attributes, a colour uniform, `clear`, `viewport`, `readPixels` and
//! `drawArrays`). Drawing rasterizes triangles into a `jawn-ui`-backed RGBA
//! `Canvas`, so `WebGlHub::scene_node`/`present` reuse the same scene path as
//! Canvas 2D. Host functions `__jawn_webgl_*` and `JAWNOS_WEBGL_SHIM_JS`
//! expose the context to page script and install `WebGLRenderingContext`;
//! strides and offsets are in float elements for the shim.
//!
//! **Software raster seam:** `draw_arrays` builds a `RasterState` and calls
//! `rasterize_triangle`, which walks each triangle's pixel box, interpolates
//! depth/colour/UV with barycentrics, applies the stencil test/ops, the depth
//! test (with optional polygon offset), blending and the colour write mask,
//! and writes pixels into the `jawn-ui`-backed `Canvas` (plus the depth and
//! stencil buffers). A future GPU or fixed-function seam plugs in behind
//! `rasterize_triangle` without changing the `WebGlContext` state or the JS
//! surface.
//!
//! **WebGL2 entry points:** `getContext("webgl2")` returns this same context
//! (see the shim's `getContext`), so the WebGL1 surface is reachable from
//! WebGL2 pages. WebGL2-only entry points not yet implemented are tracked:
//! `createVertexArray`/VAOs, `texImage3D`/`texSubImage2D`, transform
//! feedback, uniform buffer objects, instanced draws (`drawArraysInstanced`),
//! the integer/GLSL ES 3.00 shader surface and `getBufferSubData`/
//! `getQueryParameter`.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use jawn_ui::{Color, Node, NodeId, Rect, Scene};

use crate::canvas::Canvas;
use crate::runtime::{JsError, JsRuntime, JsValue};

pub const GL_TRIANGLES: u32 = 0x0004;
pub const GL_TRIANGLE_STRIP: u32 = 0x0005;
pub const GL_TRIANGLE_FAN: u32 = 0x0006;
pub const GL_COLOR_BUFFER_BIT: u32 = 0x4000;
pub const GL_DEPTH_BUFFER_BIT: u32 = 0x0100;
pub const GL_VERTEX_SHADER: u32 = 0x8b31;
pub const GL_FRAGMENT_SHADER: u32 = 0x8b30;
pub const GL_COMPILE_STATUS: u32 = 0x8b81;
pub const GL_LINK_STATUS: u32 = 0x8b82;
pub const GL_ARRAY_BUFFER: u32 = 0x8892;
pub const GL_TEXTURE_2D: u32 = 0x0de1;
pub const GL_TEXTURE0: u32 = 0x84c0;
pub const GL_RGBA: u32 = 0x1908;
pub const GL_NEAREST: u32 = 0x2600;
pub const GL_LINEAR: u32 = 0x2601;
pub const GL_CLAMP_TO_EDGE: u32 = 0x812f;
pub const GL_REPEAT: u32 = 0x2901;
pub const GL_TEXTURE_MIN_FILTER: u32 = 0x2801;
pub const GL_TEXTURE_MAG_FILTER: u32 = 0x2800;
pub const GL_TEXTURE_WRAP_S: u32 = 0x2802;
pub const GL_TEXTURE_WRAP_T: u32 = 0x2803;
pub const GL_DEPTH_TEST: u32 = 0x0b71;
pub const GL_BLEND: u32 = 0x0be2;
pub const GL_CULL_FACE: u32 = 0x0b44;
pub const GL_NEVER: u32 = 0x0200;
pub const GL_LESS: u32 = 0x0201;
pub const GL_EQUAL: u32 = 0x0202;
pub const GL_LEQUAL: u32 = 0x0203;
pub const GL_GREATER: u32 = 0x0204;
pub const GL_NOTEQUAL: u32 = 0x0205;
pub const GL_GEQUAL: u32 = 0x0206;
pub const GL_ALWAYS: u32 = 0x0207;
pub const GL_ZERO: u32 = 0;
pub const GL_ONE: u32 = 1;
pub const GL_SRC_ALPHA: u32 = 0x0302;
pub const GL_ONE_MINUS_SRC_ALPHA: u32 = 0x0303;
pub const GL_DST_ALPHA: u32 = 0x0304;
pub const GL_ONE_MINUS_DST_ALPHA: u32 = 0x0305;
pub const GL_FRONT: u32 = 0x0404;
pub const GL_BACK: u32 = 0x0405;
pub const GL_FRONT_AND_BACK: u32 = 0x0408;
pub const GL_CW: u32 = 0x0900;
pub const GL_CCW: u32 = 0x0901;
pub const GL_STENCIL_TEST: u32 = 0x0b90;
pub const GL_STENCIL_BUFFER_BIT: u32 = 0x0400;
pub const GL_KEEP: u32 = 0x1e00;
pub const GL_REPLACE: u32 = 0x1e01;
pub const GL_INCR: u32 = 0x1e02;
pub const GL_DECR: u32 = 0x1e03;
pub const GL_INVERT: u32 = 0x150a;
pub const GL_INCR_WRAP: u32 = 0x8507;
pub const GL_DECR_WRAP: u32 = 0x8508;
pub const GL_POLYGON_OFFSET_FILL: u32 = 0x8037;
pub const MAX_WEBGL_LINE_WIDTH: f32 = 64.0;
pub const MAX_WEBGL_BUFFER_FLOATS: usize = 65_536;
pub const MAX_WEBGL_DRAW_VERTICES: usize = 16_384;
pub const MAX_WEBGL_DIMENSION: u32 = 4096;
pub const MAX_WEBGL_TEXTURE_PIXELS: usize = 4_000_000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WebGlError {
    UnknownContext(u32),
    UnknownShader(u32),
    UnknownProgram(u32),
    UnknownBuffer(u32),
    UnknownTexture(u32),
    Invalid(String),
}

impl fmt::Display for WebGlError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            WebGlError::UnknownContext(id) => write!(f, "unknown WebGL context {id}"),
            WebGlError::UnknownShader(id) => write!(f, "unknown WebGL shader {id}"),
            WebGlError::UnknownProgram(id) => write!(f, "unknown WebGL program {id}"),
            WebGlError::UnknownBuffer(id) => write!(f, "unknown WebGL buffer {id}"),
            WebGlError::UnknownTexture(id) => write!(f, "unknown WebGL texture {id}"),
            WebGlError::Invalid(reason) => write!(f, "invalid WebGL call: {reason}"),
        }
    }
}

impl std::error::Error for WebGlError {}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Shader {
    kind: u32,
    source: String,
    compiled: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Program {
    vertex: Option<u32>,
    fragment: Option<u32>,
    linked: bool,
    attrib_locations: BTreeMap<String, u32>,
    uniform_locations: BTreeMap<String, u32>,
}

#[derive(Clone, Debug, Default, PartialEq)]
struct Buffer {
    data: Vec<f32>,
}

#[derive(Clone, Debug, PartialEq)]
struct VertexAttrib {
    enabled: bool,
    size: u32,
    stride: u32,
    offset: u32,
    buffer: Option<u32>,
}

impl Default for VertexAttrib {
    fn default() -> VertexAttrib {
        VertexAttrib {
            enabled: false,
            size: 4,
            stride: 0,
            offset: 0,
            buffer: None,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
struct Texture {
    width: u32,
    height: u32,
    pixels: Vec<Color>,
    min_filter: u32,
    mag_filter: u32,
    wrap_s: u32,
    wrap_t: u32,
}

impl Texture {
    fn new() -> Texture {
        Texture {
            width: 0,
            height: 0,
            pixels: Vec::new(),
            min_filter: GL_LINEAR,
            mag_filter: GL_LINEAR,
            wrap_s: GL_CLAMP_TO_EDGE,
            wrap_t: GL_CLAMP_TO_EDGE,
        }
    }

    fn texel(&self, x: i32, y: i32) -> Color {
        if self.width == 0 || self.height == 0 {
            return Color::TRANSPARENT;
        }
        if self.wrap_s == GL_REPEAT {
            let x = x.rem_euclid(self.width as i32);
            let y = y.rem_euclid(self.height as i32);
            return self
                .pixels
                .get(y as usize * self.width as usize + x as usize)
                .copied()
                .unwrap_or(Color::TRANSPARENT);
        }
        let x = x.clamp(0, self.width as i32 - 1) as usize;
        let y = y.clamp(0, self.height as i32 - 1) as usize;
        self.pixels
            .get(y * self.width as usize + x)
            .copied()
            .unwrap_or(Color::TRANSPARENT)
    }

    fn sample(&self, u: f64, v: f64, linear: bool) -> Color {
        if self.width == 0 || self.height == 0 {
            return Color::TRANSPARENT;
        }
        let wrap = |coord: f64, wrap_mode: u32, size: u32| -> f64 {
            let value = if wrap_mode == GL_REPEAT {
                coord.rem_euclid(1.0)
            } else {
                coord.clamp(0.0, 1.0)
            };
            value * size as f64
        };
        let x = wrap(u, self.wrap_s, self.width);
        let y = wrap(v, self.wrap_t, self.height);
        if !linear {
            return self.texel(x.floor() as i32, y.floor() as i32);
        }
        let fx = x - 0.5;
        let fy = y - 0.5;
        let x0 = fx.floor() as i32;
        let y0 = fy.floor() as i32;
        let tx = fx - x0 as f64;
        let ty = fy - y0 as f64;
        let c00 = self.texel(x0, y0);
        let c10 = self.texel(x0 + 1, y0);
        let c01 = self.texel(x0, y0 + 1);
        let c11 = self.texel(x0 + 1, y0 + 1);
        let mix = |a: u8, b: u8, c: u8, d: u8| -> u8 {
            let top = a as f64 * (1.0 - tx) + b as f64 * tx;
            let bottom = c as f64 * (1.0 - tx) + d as f64 * tx;
            (top * (1.0 - ty) + bottom * ty).round().clamp(0.0, 255.0) as u8
        };
        Color::rgba(
            mix(c00.r, c10.r, c01.r, c11.r),
            mix(c00.g, c10.g, c01.g, c11.g),
            mix(c00.b, c10.b, c01.b, c11.b),
            mix(c00.a, c10.a, c01.a, c11.a),
        )
    }
}

#[derive(Clone, Debug, PartialEq)]
struct Vertex {
    x: f64,
    y: f64,
    z: f64,
    color: [f32; 4],
    uv: Option<(f64, f64)>,
}

/// One software WebGL context backed by an RGBA canvas.
#[derive(Clone, Debug, PartialEq)]
pub struct WebGlContext {
    pub id: u32,
    width: u32,
    height: u32,
    clear_color: [f32; 4],
    viewport: Option<(i32, i32, i32, i32)>,
    scissor: Option<(i32, i32, i32, i32)>,
    scissor_test: bool,
    color_mask: [bool; 4],
    depth_test: bool,
    depth_func: u32,
    depth_mask: bool,
    clear_depth: f32,
    depth_buffer: Vec<f32>,
    stencil_test: bool,
    stencil_func: u32,
    stencil_ref: u8,
    stencil_value_mask: u8,
    stencil_fail: u32,
    stencil_zfail: u32,
    stencil_zpass: u32,
    stencil_write_mask: u8,
    clear_stencil: i32,
    stencil_buffer: Vec<u8>,
    polygon_offset: Option<(f32, f32)>,
    polygon_offset_fill: bool,
    line_width: f32,
    blend: bool,
    blend_src: u32,
    blend_dst: u32,
    cull_face: bool,
    cull_mode: u32,
    front_face_ccw: bool,
    next_shader: u32,
    next_program: u32,
    next_buffer: u32,
    next_texture: u32,
    shaders: BTreeMap<u32, Shader>,
    programs: BTreeMap<u32, Program>,
    buffers: BTreeMap<u32, Buffer>,
    textures: BTreeMap<u32, Texture>,
    bound_buffer: Option<u32>,
    active_texture: u32,
    bound_textures: BTreeMap<u32, Option<u32>>,
    sampler_units: BTreeMap<(u32, u32), u32>,
    current_program: Option<u32>,
    uniforms: BTreeMap<(u32, u32), [f32; 4]>,
    attribs: BTreeMap<u32, VertexAttrib>,
    canvas: Canvas,
    draw_calls: usize,
    triangles_drawn: usize,
}

impl WebGlContext {
    pub fn new(id: u32, width: u32, height: u32) -> WebGlContext {
        let width = width.clamp(1, MAX_WEBGL_DIMENSION);
        let height = height.clamp(1, MAX_WEBGL_DIMENSION);
        WebGlContext {
            id,
            width,
            height,
            clear_color: [0.0, 0.0, 0.0, 1.0],
            viewport: None,
            scissor: None,
            scissor_test: false,
            color_mask: [true, true, true, true],
            depth_test: false,
            depth_func: GL_LESS,
            depth_mask: true,
            clear_depth: 1.0,
            depth_buffer: vec![1.0; (width * height) as usize],
            stencil_test: false,
            stencil_func: GL_ALWAYS,
            stencil_ref: 0,
            stencil_value_mask: 0xff,
            stencil_fail: GL_KEEP,
            stencil_zfail: GL_KEEP,
            stencil_zpass: GL_KEEP,
            stencil_write_mask: 0xff,
            clear_stencil: 0,
            stencil_buffer: vec![0u8; (width * height) as usize],
            polygon_offset: None,
            polygon_offset_fill: false,
            line_width: 1.0,
            blend: false,
            blend_src: GL_ONE,
            blend_dst: GL_ZERO,
            cull_face: false,
            cull_mode: GL_BACK,
            front_face_ccw: true,
            next_shader: 1,
            next_program: 1,
            next_buffer: 1,
            next_texture: 1,
            shaders: BTreeMap::new(),
            programs: BTreeMap::new(),
            buffers: BTreeMap::new(),
            textures: BTreeMap::new(),
            bound_buffer: None,
            active_texture: GL_TEXTURE0,
            bound_textures: BTreeMap::new(),
            sampler_units: BTreeMap::new(),
            current_program: None,
            uniforms: BTreeMap::new(),
            attribs: BTreeMap::new(),
            canvas: Canvas::new(width, height),
            draw_calls: 0,
            triangles_drawn: 0,
        }
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn canvas(&self) -> &Canvas {
        &self.canvas
    }

    pub fn into_canvas(self) -> Canvas {
        self.canvas
    }

    pub fn draw_calls(&self) -> usize {
        self.draw_calls
    }

    pub fn triangles_drawn(&self) -> usize {
        self.triangles_drawn
    }

    pub fn clear_color_rgba(&self) -> [f32; 4] {
        self.clear_color
    }

    pub fn set_clear_color(&mut self, r: f32, g: f32, b: f32, a: f32) {
        self.clear_color = [
            clamp_unit(r),
            clamp_unit(g),
            clamp_unit(b),
            clamp_unit(a),
        ];
    }

    pub fn clear(&mut self, mask: u32) {
        if mask & GL_COLOR_BUFFER_BIT != 0 {
            let color = self.clear_color;
            self.canvas.clear();
            self.canvas.fill_rect(
                0,
                0,
                self.width as i32,
                self.height as i32,
                Color::rgba(
                    unit_to_u8(color[0]),
                    unit_to_u8(color[1]),
                    unit_to_u8(color[2]),
                    unit_to_u8(color[3]),
                ),
            );
        }
        if mask & GL_DEPTH_BUFFER_BIT != 0 {
            let depth = self.clear_depth;
            self.depth_buffer.fill(depth);
        }
        if mask & GL_STENCIL_BUFFER_BIT != 0 {
            let value = self.clear_stencil as u8;
            self.stencil_buffer.fill(value);
        }
    }

    pub fn viewport(&mut self, x: i32, y: i32, width: i32, height: i32) {
        if width < 0 || height < 0 {
            return;
        }
        self.viewport = Some((x, y, width, height));
    }

    pub fn effective_viewport(&self) -> (i32, i32, i32, i32) {
        self.viewport
            .unwrap_or((0, 0, self.width as i32, self.height as i32))
    }

    pub fn set_scissor(&mut self, x: i32, y: i32, width: i32, height: i32) -> bool {
        if width < 0 || height < 0 {
            return false;
        }
        self.scissor = Some((x, y, width, height));
        true
    }

    pub fn scissor(&self) -> Option<(i32, i32, i32, i32)> {
        self.scissor
    }

    pub fn set_scissor_test(&mut self, on: bool) {
        self.scissor_test = on;
    }

    pub fn scissor_test(&self) -> bool {
        self.scissor_test
    }

    pub fn set_color_mask(&mut self, r: bool, g: bool, b: bool, a: bool) {
        self.color_mask = [r, g, b, a];
    }

    pub fn color_mask(&self) -> [bool; 4] {
        self.color_mask
    }

    pub fn enable(&mut self, cap: u32) {
        match cap {
            GL_DEPTH_TEST => self.depth_test = true,
            GL_BLEND => self.blend = true,
            GL_CULL_FACE => self.cull_face = true,
            GL_STENCIL_TEST => self.stencil_test = true,
            GL_POLYGON_OFFSET_FILL => self.polygon_offset_fill = true,
            0x0c11 => self.scissor_test = true, // GL_SCISSOR_TEST
            _ => {}
        }
    }

    pub fn disable(&mut self, cap: u32) {
        match cap {
            GL_DEPTH_TEST => self.depth_test = false,
            GL_BLEND => self.blend = false,
            GL_CULL_FACE => self.cull_face = false,
            GL_STENCIL_TEST => self.stencil_test = false,
            GL_POLYGON_OFFSET_FILL => self.polygon_offset_fill = false,
            0x0c11 => self.scissor_test = false, // GL_SCISSOR_TEST
            _ => {}
        }
    }

    pub fn is_enabled(&self, cap: u32) -> bool {
        match cap {
            GL_DEPTH_TEST => self.depth_test,
            GL_BLEND => self.blend,
            GL_CULL_FACE => self.cull_face,
            GL_STENCIL_TEST => self.stencil_test,
            GL_POLYGON_OFFSET_FILL => self.polygon_offset_fill,
            0x0c11 => self.scissor_test, // GL_SCISSOR_TEST
            _ => false,
        }
    }

    pub fn set_depth_function(&mut self, func: u32) -> bool {
        if !is_depth_function(func) {
            return false;
        }
        self.depth_func = func;
        true
    }

    pub fn depth_function(&self) -> u32 {
        self.depth_func
    }

    pub fn set_depth_mask(&mut self, mask: bool) {
        self.depth_mask = mask;
    }

    pub fn depth_mask(&self) -> bool {
        self.depth_mask
    }

    pub fn set_clear_depth(&mut self, depth: f32) {
        self.clear_depth = clamp_unit(depth);
    }

    pub fn clear_depth_value(&self) -> f32 {
        self.clear_depth
    }

    pub fn set_stencil_function(&mut self, func: u32, reference: i32, mask: u32) -> bool {
        if !is_depth_function(func) {
            return false;
        }
        self.stencil_func = func;
        self.stencil_ref = reference.clamp(0, 255) as u8;
        self.stencil_value_mask = (mask & 0xff) as u8;
        true
    }

    pub fn stencil_function(&self) -> (u32, u8, u8) {
        (self.stencil_func, self.stencil_ref, self.stencil_value_mask)
    }

    pub fn set_stencil_op(&mut self, fail: u32, zfail: u32, zpass: u32) -> bool {
        if !is_stencil_op(fail) || !is_stencil_op(zfail) || !is_stencil_op(zpass) {
            return false;
        }
        self.stencil_fail = fail;
        self.stencil_zfail = zfail;
        self.stencil_zpass = zpass;
        true
    }

    pub fn stencil_op(&self) -> (u32, u32, u32) {
        (self.stencil_fail, self.stencil_zfail, self.stencil_zpass)
    }

    pub fn set_stencil_mask(&mut self, mask: u32) {
        self.stencil_write_mask = (mask & 0xff) as u8;
    }

    pub fn stencil_mask(&self) -> u8 {
        self.stencil_write_mask
    }

    pub fn set_clear_stencil(&mut self, value: i32) {
        self.clear_stencil = value.clamp(0, 255);
    }

    pub fn clear_stencil_value(&self) -> i32 {
        self.clear_stencil
    }

    pub fn set_polygon_offset(&mut self, factor: f32, units: f32) -> bool {
        if !factor.is_finite() || !units.is_finite() {
            return false;
        }
        self.polygon_offset = Some((factor, units));
        true
    }

    pub fn polygon_offset(&self) -> Option<(f32, f32)> {
        self.polygon_offset
    }

    pub fn set_line_width(&mut self, width: f32) -> bool {
        if !width.is_finite() || width < 0.0 {
            return false;
        }
        self.line_width = width.min(MAX_WEBGL_LINE_WIDTH);
        true
    }

    pub fn line_width(&self) -> f32 {
        self.line_width
    }

    pub fn stencil_at(&self, x: u32, y: u32) -> Option<u8> {
        if x >= self.width || y >= self.height {
            return None;
        }
        self.stencil_buffer
            .get((y * self.width + x) as usize)
            .copied()
    }

    pub fn depth_at(&self, x: u32, y: u32) -> Option<f32> {
        if x >= self.width || y >= self.height {
            return None;
        }
        self.depth_buffer
            .get((y * self.width + x) as usize)
            .copied()
    }

    pub fn set_blend_function(&mut self, src: u32, dst: u32) -> bool {
        if !is_blend_factor(src) || !is_blend_factor(dst) {
            return false;
        }
        self.blend_src = src;
        self.blend_dst = dst;
        true
    }

    pub fn blend_function(&self) -> (u32, u32) {
        (self.blend_src, self.blend_dst)
    }

    pub fn set_cull_face_mode(&mut self, mode: u32) -> bool {
        if !matches!(mode, GL_FRONT | GL_BACK | GL_FRONT_AND_BACK) {
            return false;
        }
        self.cull_mode = mode;
        true
    }

    pub fn cull_face_mode(&self) -> u32 {
        self.cull_mode
    }

    pub fn set_front_face(&mut self, face: u32) -> bool {
        match face {
            GL_CW => {
                self.front_face_ccw = false;
                true
            }
            GL_CCW => {
                self.front_face_ccw = true;
                true
            }
            _ => false,
        }
    }

    pub fn front_face(&self) -> u32 {
        if self.front_face_ccw {
            GL_CCW
        } else {
            GL_CW
        }
    }

    pub fn create_shader(&mut self, kind: u32) -> Result<u32, WebGlError> {
        if kind != GL_VERTEX_SHADER && kind != GL_FRAGMENT_SHADER {
            return Err(WebGlError::Invalid(format!(
                "unknown shader type {kind}"
            )));
        }
        let id = self.next_shader.max(1);
        self.next_shader = id.wrapping_add(1).max(1);
        self.shaders.insert(
            id,
            Shader {
                kind,
                source: String::new(),
                compiled: false,
            },
        );
        Ok(id)
    }

    pub fn shader_source(&mut self, shader: u32, source: &str) -> Result<(), WebGlError> {
        let entry = self
            .shaders
            .get_mut(&shader)
            .ok_or(WebGlError::UnknownShader(shader))?;
        entry.source = source.to_string();
        entry.compiled = false;
        Ok(())
    }

    pub fn compile_shader(&mut self, shader: u32) -> Result<bool, WebGlError> {
        let entry = self
            .shaders
            .get_mut(&shader)
            .ok_or(WebGlError::UnknownShader(shader))?;
        entry.compiled = !entry.source.trim().is_empty();
        Ok(entry.compiled)
    }

    pub fn shader_parameter(&self, shader: u32, _pname: u32) -> Result<bool, WebGlError> {
        let entry = self
            .shaders
            .get(&shader)
            .ok_or(WebGlError::UnknownShader(shader))?;
        Ok(entry.compiled)
    }

    pub fn create_program(&mut self) -> u32 {
        let id = self.next_program.max(1);
        self.next_program = id.wrapping_add(1).max(1);
        self.programs.insert(
            id,
            Program {
                vertex: None,
                fragment: None,
                linked: false,
                attrib_locations: BTreeMap::new(),
                uniform_locations: BTreeMap::new(),
            },
        );
        id
    }

    pub fn attach_shader(&mut self, program: u32, shader: u32) -> Result<(), WebGlError> {
        if !self.shaders.contains_key(&shader) {
            return Err(WebGlError::UnknownShader(shader));
        }
        let kind = self.shaders[&shader].kind;
        let entry = self
            .programs
            .get_mut(&program)
            .ok_or(WebGlError::UnknownProgram(program))?;
        if kind == GL_VERTEX_SHADER {
            entry.vertex = Some(shader);
        } else {
            entry.fragment = Some(shader);
        }
        entry.linked = false;
        Ok(())
    }

    pub fn link_program(&mut self, program: u32) -> Result<bool, WebGlError> {
        let (vertex, fragment) = {
            let entry = self
                .programs
                .get(&program)
                .ok_or(WebGlError::UnknownProgram(program))?;
            (entry.vertex, entry.fragment)
        };
        let vertex_ok = vertex
            .and_then(|id| self.shaders.get(&id))
            .map(|shader| shader.compiled)
            .unwrap_or(false);
        let fragment_ok = fragment
            .and_then(|id| self.shaders.get(&id))
            .map(|shader| shader.compiled)
            .unwrap_or(false);
        if !vertex_ok || !fragment_ok {
            if let Some(entry) = self.programs.get_mut(&program) {
                entry.linked = false;
            }
            return Ok(false);
        }
        let vertex_source = vertex
            .and_then(|id| self.shaders.get(&id))
            .map(|shader| shader.source.clone())
            .unwrap_or_default();
        let fragment_source = fragment
            .and_then(|id| self.shaders.get(&id))
            .map(|shader| shader.source.clone())
            .unwrap_or_default();
        let mut attrib_locations = BTreeMap::new();
        let mut next_attrib = 0u32;
        for name in declared_names(&vertex_source, "attribute") {
            if !attrib_locations.contains_key(&name) {
                attrib_locations.insert(name, next_attrib);
                next_attrib += 1;
            }
        }
        let mut uniform_locations = BTreeMap::new();
        let mut next_uniform = 0u32;
        for source in [&vertex_source, &fragment_source] {
            for name in declared_names(source, "uniform") {
                if !uniform_locations.contains_key(&name) {
                    uniform_locations.insert(name, next_uniform);
                    next_uniform += 1;
                }
            }
        }
        if let Some(entry) = self.programs.get_mut(&program) {
            entry.linked = true;
            entry.attrib_locations = attrib_locations;
            entry.uniform_locations = uniform_locations;
        }
        Ok(true)
    }

    pub fn program_parameter(&self, program: u32, _pname: u32) -> Result<bool, WebGlError> {
        let entry = self
            .programs
            .get(&program)
            .ok_or(WebGlError::UnknownProgram(program))?;
        Ok(entry.linked)
    }

    pub fn use_program(&mut self, program: u32) -> Result<(), WebGlError> {
        if program != 0 && !self.programs.contains_key(&program) {
            return Err(WebGlError::UnknownProgram(program));
        }
        self.current_program = if program == 0 { None } else { Some(program) };
        Ok(())
    }

    pub fn get_attrib_location(&self, program: u32, name: &str) -> Result<i32, WebGlError> {
        let entry = self
            .programs
            .get(&program)
            .ok_or(WebGlError::UnknownProgram(program))?;
        Ok(entry
            .attrib_locations
            .get(name)
            .map(|location| *location as i32)
            .unwrap_or(-1))
    }

    pub fn get_uniform_location(&self, program: u32, name: &str) -> Result<i32, WebGlError> {
        let entry = self
            .programs
            .get(&program)
            .ok_or(WebGlError::UnknownProgram(program))?;
        Ok(entry
            .uniform_locations
            .get(name)
            .map(|location| *location as i32)
            .unwrap_or(-1))
    }

    pub fn create_buffer(&mut self) -> u32 {
        let id = self.next_buffer.max(1);
        self.next_buffer = id.wrapping_add(1).max(1);
        self.buffers.insert(id, Buffer::default());
        id
    }

    pub fn bind_buffer(&mut self, buffer: u32) -> Result<(), WebGlError> {
        if buffer != 0 && !self.buffers.contains_key(&buffer) {
            return Err(WebGlError::UnknownBuffer(buffer));
        }
        self.bound_buffer = if buffer == 0 { None } else { Some(buffer) };
        Ok(())
    }

    pub fn buffer_data(&mut self, data: &[f32]) -> Result<(), WebGlError> {
        if data.len() > MAX_WEBGL_BUFFER_FLOATS {
            return Err(WebGlError::Invalid(format!(
                "vertex buffer has {} floats, over the {MAX_WEBGL_BUFFER_FLOATS} cap",
                data.len()
            )));
        }
        let id = self
            .bound_buffer
            .ok_or_else(|| WebGlError::Invalid("no ARRAY_BUFFER is bound".to_string()))?;
        let buffer = self
            .buffers
            .get_mut(&id)
            .ok_or(WebGlError::UnknownBuffer(id))?;
        buffer.data = data.to_vec();
        Ok(())
    }

    pub fn buffer_sub_data(&mut self, offset: usize, data: &[f32]) -> Result<(), WebGlError> {
        let id = self
            .bound_buffer
            .ok_or_else(|| WebGlError::Invalid("no ARRAY_BUFFER is bound".to_string()))?;
        let buffer = self
            .buffers
            .get_mut(&id)
            .ok_or(WebGlError::UnknownBuffer(id))?;
        let end = offset
            .checked_add(data.len())
            .ok_or_else(|| WebGlError::Invalid("bufferSubData overflows".to_string()))?;
        if end > buffer.data.len() {
            return Err(WebGlError::Invalid(
                "bufferSubData runs past the buffer".to_string(),
            ));
        }
        buffer.data[offset..end].copy_from_slice(data);
        Ok(())
    }

    pub fn create_texture(&mut self) -> u32 {
        let id = self.next_texture.max(1);
        self.next_texture = id.wrapping_add(1).max(1);
        self.textures.insert(id, Texture::new());
        id
    }

    pub fn delete_texture(&mut self, texture: u32) -> bool {
        if self.textures.remove(&texture).is_none() {
            return false;
        }
        for bound in self.bound_textures.values_mut() {
            if *bound == Some(texture) {
                *bound = None;
            }
        }
        true
    }

    pub fn active_texture(&mut self, unit: u32) {
        if (GL_TEXTURE0..GL_TEXTURE0 + 32).contains(&unit) {
            self.active_texture = unit;
        }
    }

    pub fn active_texture_unit(&self) -> u32 {
        self.active_texture
    }

    pub fn bind_texture(&mut self, texture: u32) -> Result<(), WebGlError> {
        if texture != 0 && !self.textures.contains_key(&texture) {
            return Err(WebGlError::UnknownTexture(texture));
        }
        self.bound_textures.insert(
            self.active_texture,
            if texture == 0 { None } else { Some(texture) },
        );
        Ok(())
    }

    pub fn bound_texture(&self) -> Option<u32> {
        self.bound_textures
            .get(&self.active_texture)
            .copied()
            .flatten()
    }

    pub fn tex_image_2d(
        &mut self,
        width: u32,
        height: u32,
        rgba: &[u8],
    ) -> Result<(), WebGlError> {
        let id = self
            .bound_texture()
            .ok_or_else(|| WebGlError::Invalid("no TEXTURE_2D is bound".to_string()))?;
        if width == 0 || height == 0 || width > MAX_WEBGL_DIMENSION || height > MAX_WEBGL_DIMENSION {
            return Err(WebGlError::Invalid(format!(
                "texture dimensions {width}x{height} are out of range"
            )));
        }
        if (width as usize).saturating_mul(height as usize) > MAX_WEBGL_TEXTURE_PIXELS {
            return Err(WebGlError::Invalid(
                "texture exceeds the pixel cap".to_string(),
            ));
        }
        let expected = width as usize * height as usize * 4;
        if rgba.len() != expected {
            return Err(WebGlError::Invalid(format!(
                "texture has {} byte(s), expected {expected}",
                rgba.len()
            )));
        }
        let pixels = rgba
            .chunks_exact(4)
            .map(|chunk| Color::rgba(chunk[0], chunk[1], chunk[2], chunk[3]))
            .collect();
        let texture = self
            .textures
            .get_mut(&id)
            .ok_or(WebGlError::UnknownTexture(id))?;
        texture.width = width;
        texture.height = height;
        texture.pixels = pixels;
        Ok(())
    }

    pub fn tex_image_data_url(&mut self, url: &str) -> Result<(), WebGlError> {
        let image = crate::image_decode::decode_data_url(url)
            .map_err(WebGlError::Invalid)?;
        let mut rgba = Vec::with_capacity(image.pixels.len() * 4);
        for pixel in &image.pixels {
            rgba.extend_from_slice(&[pixel.r, pixel.g, pixel.b, pixel.a]);
        }
        self.tex_image_2d(image.width, image.height, &rgba)
    }

    pub fn tex_parameteri(&mut self, pname: u32, param: u32) -> Result<(), WebGlError> {
        let id = self
            .bound_texture()
            .ok_or_else(|| WebGlError::Invalid("no TEXTURE_2D is bound".to_string()))?;
        let texture = self
            .textures
            .get_mut(&id)
            .ok_or(WebGlError::UnknownTexture(id))?;
        match pname {
            GL_TEXTURE_MIN_FILTER => {
                if param != GL_NEAREST && param != GL_LINEAR {
                    return Err(WebGlError::Invalid(
                        "texture filter must be NEAREST or LINEAR".to_string(),
                    ));
                }
                texture.min_filter = param;
            }
            GL_TEXTURE_MAG_FILTER => {
                if param != GL_NEAREST && param != GL_LINEAR {
                    return Err(WebGlError::Invalid(
                        "texture filter must be NEAREST or LINEAR".to_string(),
                    ));
                }
                texture.mag_filter = param;
            }
            GL_TEXTURE_WRAP_S => {
                if param != GL_CLAMP_TO_EDGE && param != GL_REPEAT {
                    return Err(WebGlError::Invalid(
                        "texture wrap must be CLAMP_TO_EDGE or REPEAT".to_string(),
                    ));
                }
                texture.wrap_s = param;
            }
            GL_TEXTURE_WRAP_T => {
                if param != GL_CLAMP_TO_EDGE && param != GL_REPEAT {
                    return Err(WebGlError::Invalid(
                        "texture wrap must be CLAMP_TO_EDGE or REPEAT".to_string(),
                    ));
                }
                texture.wrap_t = param;
            }
            _ => {
                return Err(WebGlError::Invalid(format!(
                    "unknown texture parameter {pname}"
                )))
            }
        }
        Ok(())
    }

    pub fn texture_size(&self, texture: u32) -> Option<(u32, u32)> {
        self.textures
            .get(&texture)
            .map(|texture| (texture.width, texture.height))
    }

    /// Sample a bound texture's pixel at `(u, v)` using its filter/wrap.
    pub fn texture_pixel(&self, texture: u32, u: f64, v: f64) -> Option<Color> {
        let entry = self.textures.get(&texture)?;
        Some(entry.sample(u, v, entry.mag_filter == GL_LINEAR))
    }

    pub fn enable_vertex_attrib_array(&mut self, location: u32) {
        self.attribs.entry(location).or_default().enabled = true;
    }

    pub fn disable_vertex_attrib_array(&mut self, location: u32) {
        self.attribs.entry(location).or_default().enabled = false;
    }

    pub fn vertex_attrib_pointer(&mut self, location: u32, size: u32, stride: u32, offset: u32) {
        let entry = self.attribs.entry(location).or_default();
        entry.size = size.clamp(1, 4);
        entry.stride = stride;
        entry.offset = offset;
        entry.buffer = self.bound_buffer;
    }

    pub fn uniform1f(&mut self, location: i32, value: f32) -> Result<(), WebGlError> {
        self.set_uniform(location, [value, 0.0, 0.0, 1.0])
    }

    pub fn uniform2f(&mut self, location: i32, x: f32, y: f32) -> Result<(), WebGlError> {
        self.set_uniform(location, [x, y, 0.0, 1.0])
    }

    pub fn uniform3f(&mut self, location: i32, x: f32, y: f32, z: f32) -> Result<(), WebGlError> {
        self.set_uniform(location, [x, y, z, 1.0])
    }

    pub fn uniform4f(
        &mut self,
        location: i32,
        x: f32,
        y: f32,
        z: f32,
        w: f32,
    ) -> Result<(), WebGlError> {
        self.set_uniform(location, [x, y, z, w])
    }

    pub fn uniform1i(&mut self, location: i32, value: i32) -> Result<(), WebGlError> {
        if location < 0 {
            return Ok(());
        }
        let program = self
            .current_program
            .ok_or_else(|| WebGlError::Invalid("no program is in use".to_string()))?;
        let unit = GL_TEXTURE0.wrapping_add(value.max(0) as u32);
        self.sampler_units.insert((program, location as u32), unit);
        Ok(())
    }

    fn set_uniform(&mut self, location: i32, value: [f32; 4]) -> Result<(), WebGlError> {
        if location < 0 {
            return Ok(());
        }
        let program = self
            .current_program
            .ok_or_else(|| WebGlError::Invalid("no program is in use".to_string()))?;
        self.uniforms
            .insert((program, location as u32), value.map(clamp_unit));
        Ok(())
    }

    fn constant_color(&self, program: u32) -> [f32; 4] {
        let Some(entry) = self.programs.get(&program) else {
            return [1.0, 1.0, 1.0, 1.0];
        };
        let location = entry
            .uniform_locations
            .get("uColor")
            .or_else(|| entry.uniform_locations.get("u_color"))
            .or_else(|| entry.uniform_locations.values().next())
            .copied();
        location
            .and_then(|location| self.uniforms.get(&(program, location)).copied())
            .unwrap_or([1.0, 1.0, 1.0, 1.0])
    }

    /// Rasterize a `drawArrays` call into the canvas; returns triangles drawn.
    pub fn draw_arrays(
        &mut self,
        mode: u32,
        first: u32,
        count: u32,
    ) -> Result<usize, WebGlError> {
        let program_id = self
            .current_program
            .ok_or_else(|| WebGlError::Invalid("no program is in use".to_string()))?;
        let program = self
            .programs
            .get(&program_id)
            .cloned()
            .ok_or(WebGlError::UnknownProgram(program_id))?;
        if !program.linked {
            return Err(WebGlError::Invalid(
                "the current program is not linked".to_string(),
            ));
        }
        if count as usize > MAX_WEBGL_DRAW_VERTICES {
            return Err(WebGlError::Invalid(format!(
                "drawArrays count {count} exceeds the {MAX_WEBGL_DRAW_VERTICES} vertex cap"
            )));
        }
        let locations: Vec<u32> = self
            .attribs
            .iter()
            .filter(|(_, attrib)| attrib.enabled)
            .map(|(location, _)| *location)
            .collect();
        if locations.is_empty() {
            return Err(WebGlError::Invalid(
                "no enabled vertex attributes".to_string(),
            ));
        }
        let named_location = |keywords: &[&str]| -> Option<u32> {
            program.attrib_locations.iter().find_map(|(name, location)| {
                let lower = name.to_ascii_lowercase();
                if keywords.iter().any(|keyword| lower.contains(keyword)) {
                    Some(*location)
                } else {
                    None
                }
            })
        };
        let uv_location = named_location(&["uv", "texcoord", "tex_coord", "texture"]);
        let color_location = named_location(&["color", "colour"]).or_else(|| {
            if uv_location != Some(1) && locations.contains(&1) {
                Some(1)
            } else {
                None
            }
        });
        let position_location = named_location(&["position", "vertex"])
            .or_else(|| if locations.contains(&0) { Some(0) } else { None })
            .unwrap_or(locations[0]);
        let constant_color = self.constant_color(program_id);
        let mut vertices = Vec::with_capacity(count as usize);
        for index in 0..count as usize {
            let vertex_index = first as usize + index;
            let position = read_attrib_values(
                &self.attribs,
                &self.buffers,
                self.bound_buffer,
                position_location,
                2,
                vertex_index,
            )?;
            let color = if let Some(location) = color_location {
                let values = read_attrib_values(
                    &self.attribs,
                    &self.buffers,
                    self.bound_buffer,
                    location,
                    3,
                    vertex_index,
                )?;
                [
                    clamp_unit(*values.first().unwrap_or(&0.0)),
                    clamp_unit(*values.get(1).unwrap_or(&0.0)),
                    clamp_unit(*values.get(2).unwrap_or(&0.0)),
                    clamp_unit(*values.get(3).unwrap_or(&1.0)),
                ]
            } else {
                constant_color
            };
            let uv = if let Some(location) = uv_location {
                let values = read_attrib_values(
                    &self.attribs,
                    &self.buffers,
                    self.bound_buffer,
                    location,
                    2,
                    vertex_index,
                )?;
                Some((
                    *values.first().unwrap_or(&0.0) as f64,
                    *values.get(1).unwrap_or(&0.0) as f64,
                ))
            } else {
                None
            };
            vertices.push(Vertex {
                x: position[0] as f64,
                y: position[1] as f64,
                z: position.get(2).copied().unwrap_or(0.0) as f64,
                color,
                uv,
            });
        }
        let sampler_location = program.uniform_locations.iter().find_map(|(name, location)| {
            let lower = name.to_ascii_lowercase();
            if lower.contains("sampler")
                || lower.contains("texture")
                || lower.contains("u_tex")
            {
                Some(*location)
            } else {
                None
            }
        });
        let sampler_unit = sampler_location.map(|location| {
            self.sampler_units
                .get(&(program_id, location))
                .copied()
                .unwrap_or(GL_TEXTURE0)
        });
        let texture = sampler_unit
            .and_then(|unit| self.bound_textures.get(&unit).copied().flatten())
            .and_then(|id| self.textures.get(&id).cloned());
        let triangles = triangles_for_mode(mode, count as usize)?;
        let (vx, vy, vw, vh) = self.effective_viewport();
        let raster = RasterState {
            depth_test: self.depth_test,
            depth_func: self.depth_func,
            depth_mask: self.depth_mask,
            blend: if self.blend {
                Some((self.blend_src, self.blend_dst))
            } else {
                None
            },
            stencil_test: self.stencil_test,
            stencil_func: self.stencil_func,
            stencil_ref: self.stencil_ref,
            stencil_value_mask: self.stencil_value_mask,
            stencil_fail: self.stencil_fail,
            stencil_zfail: self.stencil_zfail,
            stencil_zpass: self.stencil_zpass,
            stencil_write_mask: self.stencil_write_mask,
            polygon_offset: self.polygon_offset,
            polygon_offset_fill: self.polygon_offset_fill,
        };
        let mut drawn = 0usize;
        for (i0, i1, i2) in triangles {
            let a = &vertices[i0];
            let b = &vertices[i1];
            let c = &vertices[i2];
            let (ax, ay) = to_screen(a.x, a.y, vx, vy, vw, vh);
            let (bx, by) = to_screen(b.x, b.y, vx, vy, vw, vh);
            let (cx, cy) = to_screen(c.x, c.y, vx, vy, vw, vh);
            if self.cull_face
                && culled(
                    self.cull_mode,
                    self.front_face_ccw,
                    signed_area(ax, ay, bx, by, cx, cy),
                )
            {
                continue;
            }
            rasterize_triangle(
                &mut self.canvas,
                &mut self.depth_buffer,
                &mut self.stencil_buffer,
                &raster,
                RasterVertex { x: ax, y: ay, z: a.z, color: a.color, uv: a.uv },
                RasterVertex { x: bx, y: by, z: b.z, color: b.color, uv: b.uv },
                RasterVertex { x: cx, y: cy, z: c.z, color: c.color, uv: c.uv },
                texture.as_ref(),
            );
            drawn += 1;
        }
        self.draw_calls += 1;
        self.triangles_drawn += drawn;
        Ok(drawn)
    }

    pub fn read_pixels(&self, x: i32, y: i32, width: i32, height: i32) -> Vec<u8> {
        let width = width.max(0) as usize;
        let height = height.max(0) as usize;
        let mut out = vec![0u8; width * height * 4];
        for row in 0..height {
            for column in 0..width {
                let px = x + column as i32;
                let py = y + row as i32;
                if px < 0 || py < 0 {
                    continue;
                }
                if let Some(color) = self.canvas.pixel(px as u32, py as u32) {
                    let index = (row * width + column) * 4;
                    out[index..index + 4]
                        .copy_from_slice(&[color.r, color.g, color.b, color.a]);
                }
            }
        }
        out
    }
}

fn clamp_unit(value: f32) -> f32 {
    if value.is_finite() {
        value.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

fn unit_to_u8(value: f32) -> u8 {
    (clamp_unit(value) * 255.0).round() as u8
}

fn declared_names(source: &str, keyword: &str) -> Vec<String> {
    let mut names = Vec::new();
    for line in source.lines() {
        let line = line.split("//").next().unwrap_or("").trim();
        if !line.starts_with(keyword) {
            continue;
        }
        let declaration = line.trim_end_matches(';').trim();
        if let Some(name) = declaration.split_whitespace().last() {
            let cleaned = name
                .trim_end_matches(',')
                .trim_start_matches('*')
                .trim();
            let cleaned = cleaned.split('[').next().unwrap_or(cleaned).trim();
            if !cleaned.is_empty() {
                names.push(cleaned.to_string());
            }
        }
    }
    names
}

fn read_attrib_values(
    attribs: &BTreeMap<u32, VertexAttrib>,
    buffers: &BTreeMap<u32, Buffer>,
    bound_buffer: Option<u32>,
    location: u32,
    min_components: usize,
    vertex_index: usize,
) -> Result<Vec<f32>, WebGlError> {
    let attrib = attribs.get(&location).ok_or_else(|| {
        WebGlError::Invalid(format!("attribute location {location} is not configured"))
    })?;
    let id = attrib
        .buffer
        .or(bound_buffer)
        .ok_or_else(|| WebGlError::Invalid("no buffer bound to attribute".to_string()))?;
    let buffer = buffers.get(&id).ok_or(WebGlError::UnknownBuffer(id))?;
    let size = attrib.size.max(min_components as u32) as usize;
    let stride = if attrib.stride > 0 {
        attrib.stride as usize
    } else {
        attrib.size.max(1) as usize
    };
    let base = attrib.offset as usize + vertex_index * stride;
    if base + min_components > buffer.data.len() {
        return Err(WebGlError::Invalid(
            "attribute reads past the buffer".to_string(),
        ));
    }
    let available = size.min(buffer.data.len() - base);
    Ok(buffer.data[base..base + available].to_vec())
}

fn triangles_for_mode(mode: u32, count: usize) -> Result<Vec<(usize, usize, usize)>, WebGlError> {
    let mut triangles = Vec::new();
    match mode {
        GL_TRIANGLES => {
            let mut index = 0;
            while index + 2 < count {
                triangles.push((index, index + 1, index + 2));
                index += 3;
            }
        }
        GL_TRIANGLE_STRIP => {
            if count >= 3 {
                for index in 2..count {
                    if index % 2 == 0 {
                        triangles.push((index - 2, index - 1, index));
                    } else {
                        triangles.push((index - 1, index - 2, index));
                    }
                }
            }
        }
        GL_TRIANGLE_FAN => {
            if count >= 3 {
                for index in 1..count - 1 {
                    triangles.push((0, index, index + 1));
                }
            }
        }
        other => {
            return Err(WebGlError::Invalid(format!(
                "drawArrays mode {other} is not supported"
            )))
        }
    }
    Ok(triangles)
}

fn to_screen(x: f64, y: f64, vx: i32, vy: i32, vw: i32, vh: i32) -> (f64, f64) {
    (
        vx as f64 + (x + 1.0) * 0.5 * vw as f64,
        vy as f64 + (1.0 - y) * 0.5 * vh as f64,
    )
}

fn signed_area(ax: f64, ay: f64, bx: f64, by: f64, cx: f64, cy: f64) -> f64 {
    (cx - ax) * (by - ay) - (cy - ay) * (bx - ax)
}

fn edge(ax: f64, ay: f64, bx: f64, by: f64, px: f64, py: f64) -> f64 {
    (px - ax) * (by - ay) - (py - ay) * (bx - ax)
}

fn culled(mode: u32, front_face_ccw: bool, signed: f64) -> bool {
    if signed == 0.0 {
        return mode == GL_FRONT_AND_BACK;
    }
    let ccw = signed > 0.0;
    let front = if front_face_ccw { ccw } else { !ccw };
    match mode {
        GL_FRONT => front,
        GL_BACK => !front,
        GL_FRONT_AND_BACK => true,
        _ => false,
    }
}

fn is_depth_function(func: u32) -> bool {
    matches!(
        func,
        GL_NEVER
            | GL_LESS
            | GL_EQUAL
            | GL_LEQUAL
            | GL_GREATER
            | GL_NOTEQUAL
            | GL_GEQUAL
            | GL_ALWAYS
    )
}

fn is_blend_factor(factor: u32) -> bool {
    matches!(
        factor,
        GL_ZERO
            | GL_ONE
            | GL_SRC_ALPHA
            | GL_ONE_MINUS_SRC_ALPHA
            | GL_DST_ALPHA
            | GL_ONE_MINUS_DST_ALPHA
    )
}

fn depth_compare(func: u32, incoming: f32, stored: f32) -> bool {
    match func {
        GL_NEVER => false,
        GL_LESS => incoming < stored,
        GL_EQUAL => incoming == stored,
        GL_LEQUAL => incoming <= stored,
        GL_GREATER => incoming > stored,
        GL_NOTEQUAL => incoming != stored,
        GL_GEQUAL => incoming >= stored,
        _ => true,
    }
}

fn is_stencil_op(op: u32) -> bool {
    matches!(
        op,
        GL_ZERO
            | GL_KEEP
            | GL_REPLACE
            | GL_INCR
            | GL_DECR
            | GL_INVERT
            | GL_INCR_WRAP
            | GL_DECR_WRAP
    )
}

fn stencil_compare(func: u32, reference: u8, stored: u8) -> bool {
    match func {
        GL_NEVER => false,
        GL_LESS => reference < stored,
        GL_EQUAL => reference == stored,
        GL_LEQUAL => reference <= stored,
        GL_GREATER => reference > stored,
        GL_NOTEQUAL => reference != stored,
        GL_GEQUAL => reference >= stored,
        _ => true,
    }
}

fn apply_stencil_op(buffer: &mut [u8], index: usize, op: u32, write_mask: u8, reference: u8) {
    let Some(slot) = buffer.get_mut(index) else {
        return;
    };
    let stored = *slot;
    let next = match op {
        GL_ZERO => 0,
        GL_REPLACE => reference,
        GL_INCR => stored.saturating_add(1),
        GL_DECR => stored.saturating_sub(1),
        GL_INVERT => !stored,
        GL_INCR_WRAP => stored.wrapping_add(1),
        GL_DECR_WRAP => stored.wrapping_sub(1),
        _ => stored,
    };
    *slot = (stored & !write_mask) | (next & write_mask);
}

fn blend_factor_value(factor: u32, src_alpha: f32, dst_alpha: f32) -> f32 {
    match factor {
        GL_ZERO => 0.0,
        GL_ONE => 1.0,
        GL_SRC_ALPHA => src_alpha,
        GL_ONE_MINUS_SRC_ALPHA => 1.0 - src_alpha,
        GL_DST_ALPHA => dst_alpha,
        GL_ONE_MINUS_DST_ALPHA => 1.0 - dst_alpha,
        _ => 1.0,
    }
}

fn blend_pixel(src: Color, dst: Color, src_factor: u32, dst_factor: u32) -> Color {
    let s = [
        src.r as f32 / 255.0,
        src.g as f32 / 255.0,
        src.b as f32 / 255.0,
        src.a as f32 / 255.0,
    ];
    let d = [
        dst.r as f32 / 255.0,
        dst.g as f32 / 255.0,
        dst.b as f32 / 255.0,
        dst.a as f32 / 255.0,
    ];
    let sf = blend_factor_value(src_factor, s[3], d[3]);
    let df = blend_factor_value(dst_factor, s[3], d[3]);
    let channel = |index: usize| -> u8 {
        unit_to_u8((s[index] * sf + d[index] * df).clamp(0.0, 1.0))
    };
    Color::rgba(channel(0), channel(1), channel(2), channel(3))
}

struct RasterState {
    depth_test: bool,
    depth_func: u32,
    depth_mask: bool,
    blend: Option<(u32, u32)>,
    stencil_test: bool,
    stencil_func: u32,
    stencil_ref: u8,
    stencil_value_mask: u8,
    stencil_fail: u32,
    stencil_zfail: u32,
    stencil_zpass: u32,
    stencil_write_mask: u8,
    polygon_offset: Option<(f32, f32)>,
    polygon_offset_fill: bool,
}

struct RasterVertex {
    x: f64,
    y: f64,
    z: f64,
    color: [f32; 4],
    uv: Option<(f64, f64)>,
}

fn rasterize_triangle(
    canvas: &mut Canvas,
    depth_buffer: &mut [f32],
    stencil_buffer: &mut [u8],
    state: &RasterState,
    a: RasterVertex,
    b: RasterVertex,
    c: RasterVertex,
    texture: Option<&Texture>,
) {
    let area = signed_area(a.x, a.y, b.x, b.y, c.x, c.y);
    if area.abs() < 1e-9 {
        return;
    }
    let sign = if area > 0.0 { 1.0 } else { -1.0 };
    let min_x = a.x.min(b.x).min(c.x).floor() as i32;
    let max_x = a.x.max(b.x).max(c.x).ceil() as i32;
    let min_y = a.y.min(b.y).min(c.y).floor() as i32;
    let max_y = a.y.max(b.y).max(c.y).ceil() as i32;
    let canvas_width = canvas.width() as i32;
    let height = canvas.height() as i32;
    let start_x = min_x.max(0);
    let end_x = max_x.min(canvas_width);
    let start_y = min_y.max(0);
    let end_y = max_y.min(height);
    if start_x >= end_x || start_y >= end_y {
        return;
    }
    for y in start_y..end_y {
        for x in start_x..end_x {
            let px = x as f64 + 0.5;
            let py = y as f64 + 0.5;
            let w0 = edge(b.x, b.y, c.x, c.y, px, py) * sign;
            let w1 = edge(c.x, c.y, a.x, a.y, px, py) * sign;
            let w2 = edge(a.x, a.y, b.x, b.y, px, py) * sign;
            if w0 < 0.0 || w1 < 0.0 || w2 < 0.0 {
                continue;
            }
            let total = (w0 + w1 + w2).max(1e-9);
            let l0 = w0 / total;
            let l1 = w1 / total;
            let l2 = w2 / total;
            let z = l0 * a.z + l1 * b.z + l2 * c.z;
            let mut fragment_depth = ((z + 1.0) * 0.5).clamp(0.0, 1.0) as f32;
            if state.polygon_offset_fill {
                if let Some((factor, units)) = state.polygon_offset {
                    let slope =
                        ((a.z - b.z).abs() + (b.z - c.z).abs() + (c.z - a.z).abs()) as f32;
                    fragment_depth = (fragment_depth + factor * slope + units / 65536.0)
                        .clamp(0.0, 1.0);
                }
            }
            let index = (y as u32 * canvas.width() + x as u32) as usize;
            if state.stencil_test {
                let stored = stencil_buffer.get(index).copied().unwrap_or(0);
                if !stencil_compare(
                    state.stencil_func,
                    state.stencil_ref & state.stencil_value_mask,
                    stored & state.stencil_value_mask,
                ) {
                    apply_stencil_op(
                        stencil_buffer,
                        index,
                        state.stencil_fail,
                        state.stencil_write_mask,
                        state.stencil_ref,
                    );
                    continue;
                }
            }
            if state.depth_test {
                let stored = depth_buffer.get(index).copied().unwrap_or(1.0);
                if !depth_compare(state.depth_func, fragment_depth, stored) {
                    if state.stencil_test {
                        apply_stencil_op(
                            stencil_buffer,
                            index,
                            state.stencil_zfail,
                            state.stencil_write_mask,
                            state.stencil_ref,
                        );
                    }
                    continue;
                }
            }
            if state.stencil_test {
                apply_stencil_op(
                    stencil_buffer,
                    index,
                    state.stencil_zpass,
                    state.stencil_write_mask,
                    state.stencil_ref,
                );
            }
            let texel = texture.map(|texture| {
                let uv = match (a.uv, b.uv, c.uv) {
                    (Some(ua), Some(ub), Some(uc)) => (
                        l0 * ua.0 + l1 * ub.0 + l2 * uc.0,
                        l0 * ua.1 + l1 * ub.1 + l2 * uc.1,
                    ),
                    _ => (0.0, 0.0),
                };
                texture.sample(uv.0, uv.1, texture.mag_filter == GL_LINEAR)
            });
            let channel = |index: usize| -> u8 {
                let base = l0 * a.color[index] as f64
                    + l1 * b.color[index] as f64
                    + l2 * c.color[index] as f64;
                let value = match texel {
                    Some(texel) => {
                        let component = match index {
                            0 => texel.r,
                            1 => texel.g,
                            2 => texel.b,
                            _ => texel.a,
                        };
                        base * component as f64 / 255.0
                    }
                    None => base,
                };
                unit_to_u8(value as f32)
            };
            let color = Color::rgba(channel(0), channel(1), channel(2), channel(3));
            if color.a == 0 {
                continue;
            }
            let written = match state.blend {
                Some((src_factor, dst_factor)) => {
                    let dst = canvas
                        .pixel(x as u32, y as u32)
                        .unwrap_or(Color::TRANSPARENT);
                    blend_pixel(color, dst, src_factor, dst_factor)
                }
                None => color,
            };
            canvas.put_image_region(x, y, 1, 1, &[written]);
            if state.depth_test && state.depth_mask {
                if let Some(slot) = depth_buffer.get_mut(index) {
                    *slot = fragment_depth;
                }
            }
        }
    }
}

#[derive(Debug, Default)]
struct WebGlHubState {
    next_id: u32,
    contexts: BTreeMap<u32, WebGlContext>,
}

/// Per-page WebGL contexts with host functions and a JS shim.
#[derive(Clone, Debug, Default)]
pub struct WebGlHub {
    inner: Arc<Mutex<WebGlHubState>>,
}

impl WebGlHub {
    pub fn new() -> WebGlHub {
        WebGlHub::default()
    }

    fn lock(&self) -> MutexGuard<'_, WebGlHubState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn create(&self, width: u32, height: u32) -> u32 {
        let mut state = self.lock();
        let id = state.next_id.max(1);
        state.next_id = id.wrapping_add(1).max(1);
        state
            .contexts
            .insert(id, WebGlContext::new(id, width, height));
        id
    }

    pub fn context(&self, id: u32) -> Option<WebGlContext> {
        self.lock().contexts.get(&id).cloned()
    }

    pub fn remove(&self, id: u32) -> bool {
        self.lock().contexts.remove(&id).is_some()
    }

    pub fn scene_node(&self, id: u32, bounds: Rect) -> Option<Node> {
        self.lock()
            .contexts
            .get(&id)
            .map(|context| context.canvas().scene_node(bounds))
    }

    pub fn present(
        &self,
        id: u32,
        bounds: Rect,
        scene: &mut Scene,
    ) -> Result<NodeId, JsError> {
        let node = self
            .scene_node(id, bounds)
            .ok_or_else(|| JsError::new(format!("unknown WebGL context id {id}")))?;
        Ok(scene.insert(node))
    }

    fn with_context<R>(
        &self,
        id: u32,
        f: impl FnOnce(&mut WebGlContext) -> Result<R, WebGlError>,
    ) -> Result<R, JsError> {
        let mut state = self.lock();
        let context = state
            .contexts
            .get_mut(&id)
            .ok_or(WebGlError::UnknownContext(id))
            .map_err(|error| JsError::new(error.to_string()))?;
        f(context).map_err(|error| JsError::new(error.to_string()))
    }

    /// Register the `__jawn_webgl_*` host functions and evaluate
    /// `JAWNOS_WEBGL_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_create",
            Box::new(move |args| {
                let width = u32_arg(args.first(), "webgl width")?;
                let height = u32_arg(args.get(1), "webgl height")?;
                Ok(JsValue::Number(hub.create(width, height) as f64))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_clear_color",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let r = number_arg(args.get(1), "clear red")? as f32;
                let g = number_arg(args.get(2), "clear green")? as f32;
                let b = number_arg(args.get(3), "clear blue")? as f32;
                let a = number_arg(args.get(4), "clear alpha")? as f32;
                hub.with_context(id, |ctx| {
                    ctx.set_clear_color(r, g, b, a);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_clear",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let mask = u32_arg(args.get(1), "clear mask")?;
                hub.with_context(id, |ctx| {
                    ctx.clear(mask);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_viewport",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let x = i32_arg(args.get(1), "viewport x")?;
                let y = i32_arg(args.get(2), "viewport y")?;
                let width = i32_arg(args.get(3), "viewport width")?;
                let height = i32_arg(args.get(4), "viewport height")?;
                hub.with_context(id, |ctx| {
                    ctx.viewport(x, y, width, height);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_scissor",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let x = i32_arg(args.get(1), "scissor x")?;
                let y = i32_arg(args.get(2), "scissor y")?;
                let width = i32_arg(args.get(3), "scissor width")?;
                let height = i32_arg(args.get(4), "scissor height")?;
                let ok = hub.with_context(id, |ctx| Ok(ctx.set_scissor(x, y, width, height)))?;
                Ok(JsValue::Bool(ok))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_color_mask",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let r = args.get(1).and_then(JsValue::as_bool).unwrap_or(false);
                let g = args.get(2).and_then(JsValue::as_bool).unwrap_or(false);
                let b = args.get(3).and_then(JsValue::as_bool).unwrap_or(false);
                let a = args.get(4).and_then(JsValue::as_bool).unwrap_or(false);
                hub.with_context(id, |ctx| {
                    ctx.set_color_mask(r, g, b, a);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_enable",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let cap = u32_arg(args.get(1), "webgl cap")?;
                hub.with_context(id, |ctx| {
                    ctx.enable(cap);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_disable",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let cap = u32_arg(args.get(1), "webgl cap")?;
                hub.with_context(id, |ctx| {
                    ctx.disable(cap);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_depth_function",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let func = u32_arg(args.get(1), "depth function")?;
                let ok = hub.with_context(id, |ctx| Ok(ctx.set_depth_function(func)))?;
                Ok(JsValue::Bool(ok))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_depth_mask",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let mask = args.get(1).and_then(JsValue::as_bool).unwrap_or(false);
                hub.with_context(id, |ctx| {
                    ctx.set_depth_mask(mask);
                    Ok(())
                })?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_clear_depth",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let depth = number_arg(args.get(1), "clear depth")? as f32;
                hub.with_context(id, |ctx| {
                    ctx.set_clear_depth(depth);
                    Ok(())
                })?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_blend_func",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let src = u32_arg(args.get(1), "blend source factor")?;
                let dst = u32_arg(args.get(2), "blend destination factor")?;
                let ok = hub.with_context(id, |ctx| Ok(ctx.set_blend_function(src, dst)))?;
                Ok(JsValue::Bool(ok))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_cull_face_mode",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let mode = u32_arg(args.get(1), "cull face mode")?;
                let ok = hub.with_context(id, |ctx| Ok(ctx.set_cull_face_mode(mode)))?;
                Ok(JsValue::Bool(ok))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_front_face",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let face = u32_arg(args.get(1), "front face")?;
                let ok = hub.with_context(id, |ctx| Ok(ctx.set_front_face(face)))?;
                Ok(JsValue::Bool(ok))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_create_shader",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let kind = u32_arg(args.get(1), "shader kind")?;
                let shader = hub.with_context(id, |ctx| ctx.create_shader(kind))?;
                Ok(JsValue::Number(shader as f64))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_shader_source",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let shader = u32_arg(args.get(1), "shader id")?;
                let source = string_arg(args.get(2), "shader source")?;
                hub.with_context(id, |ctx| ctx.shader_source(shader, &source))?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_compile_shader",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let shader = u32_arg(args.get(1), "shader id")?;
                let compiled = hub.with_context(id, |ctx| ctx.compile_shader(shader))?;
                Ok(JsValue::Bool(compiled))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_shader_parameter",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let shader = u32_arg(args.get(1), "shader id")?;
                let pname = u32_arg(args.get(2), "shader parameter")?;
                let value = hub.with_context(id, |ctx| ctx.shader_parameter(shader, pname))?;
                Ok(JsValue::Bool(value))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_create_program",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let program = hub.with_context(id, |ctx| Ok(ctx.create_program()))?;
                Ok(JsValue::Number(program as f64))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_attach_shader",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let program = u32_arg(args.get(1), "program id")?;
                let shader = u32_arg(args.get(2), "shader id")?;
                hub.with_context(id, |ctx| ctx.attach_shader(program, shader))?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_link_program",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let program = u32_arg(args.get(1), "program id")?;
                let linked = hub.with_context(id, |ctx| ctx.link_program(program))?;
                Ok(JsValue::Bool(linked))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_program_parameter",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let program = u32_arg(args.get(1), "program id")?;
                let pname = u32_arg(args.get(2), "program parameter")?;
                let value = hub.with_context(id, |ctx| ctx.program_parameter(program, pname))?;
                Ok(JsValue::Bool(value))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_use_program",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let program = u32_arg(args.get(1), "program id")?;
                hub.with_context(id, |ctx| ctx.use_program(program))?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_attrib_location",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let program = u32_arg(args.get(1), "program id")?;
                let name = string_arg(args.get(2), "attribute name")?;
                let location = hub.with_context(id, |ctx| ctx.get_attrib_location(program, &name))?;
                Ok(JsValue::Number(location as f64))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_uniform_location",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let program = u32_arg(args.get(1), "program id")?;
                let name = string_arg(args.get(2), "uniform name")?;
                let location = hub.with_context(id, |ctx| ctx.get_uniform_location(program, &name))?;
                Ok(JsValue::Number(location as f64))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_create_buffer",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let buffer = hub.with_context(id, |ctx| Ok(ctx.create_buffer()))?;
                Ok(JsValue::Number(buffer as f64))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_bind_buffer",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let buffer = u32_arg(args.get(1), "buffer id")?;
                hub.with_context(id, |ctx| ctx.bind_buffer(buffer))?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_buffer_data",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let data = string_arg(args.get(1), "buffer data")?;
                let values = parse_f32_list(&data)?;
                hub.with_context(id, |ctx| ctx.buffer_data(&values))?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_enable_attrib",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let location = u32_arg(args.get(1), "attrib location")?;
                hub.with_context(id, |ctx| {
                    ctx.enable_vertex_attrib_array(location);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_vertex_attrib_pointer",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let location = u32_arg(args.get(1), "attrib location")?;
                let size = u32_arg(args.get(2), "attrib size")?;
                let stride = u32_arg(args.get(3), "attrib stride")?;
                let offset = u32_arg(args.get(4), "attrib offset")?;
                hub.with_context(id, |ctx| {
                    ctx.vertex_attrib_pointer(location, size, stride, offset);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_uniform4f",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let location = i32_arg(args.get(1), "uniform location")?;
                let r = number_arg(args.get(2), "uniform red")? as f32;
                let g = number_arg(args.get(3), "uniform green")? as f32;
                let b = number_arg(args.get(4), "uniform blue")? as f32;
                let a = number_arg(args.get(5), "uniform alpha")? as f32;
                hub.with_context(id, |ctx| ctx.uniform4f(location, r, g, b, a))?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_uniform1i",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let location = i32_arg(args.get(1), "uniform location")?;
                let value = i32_arg(args.get(2), "uniform integer")?;
                hub.with_context(id, |ctx| ctx.uniform1i(location, value))?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_create_texture",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let texture = hub.with_context(id, |ctx| Ok(ctx.create_texture()))?;
                Ok(JsValue::Number(texture as f64))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_bind_texture",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let texture = u32_arg(args.get(1), "texture id")?;
                hub.with_context(id, |ctx| ctx.bind_texture(texture))?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_active_texture",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let unit = u32_arg(args.get(1), "texture unit")?;
                hub.with_context(id, |ctx| {
                    ctx.active_texture(unit);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_tex_image_2d",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let width = u32_arg(args.get(1), "texture width")?;
                let height = u32_arg(args.get(2), "texture height")?;
                let data = string_arg(args.get(3), "texture data")?;
                let bytes = crate::pins::decode_base64(&data)
                    .ok_or_else(|| JsError::new("texture data is not valid base64"))?;
                hub.with_context(id, |ctx| ctx.tex_image_2d(width, height, &bytes))?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_tex_image_data_url",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let url = string_arg(args.get(1), "texture data URL")?;
                hub.with_context(id, |ctx| ctx.tex_image_data_url(&url))?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_tex_parameteri",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let pname = u32_arg(args.get(1), "texture parameter")?;
                let param = u32_arg(args.get(2), "texture parameter value")?;
                hub.with_context(id, |ctx| ctx.tex_parameteri(pname, param))?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_texture_size",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let texture = u32_arg(args.get(1), "texture id")?;
                let size = hub.with_context(id, |ctx| {
                    Ok(ctx.texture_size(texture))
                })?;
                Ok(match size {
                    Some((width, height)) => JsValue::String(format!("[{width},{height}]")),
                    None => JsValue::Null,
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_texture_pixel",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let texture = u32_arg(args.get(1), "texture id")?;
                let u = number_arg(args.get(2), "texture u")?;
                let v = number_arg(args.get(3), "texture v")?;
                let pixel = hub.with_context(id, |ctx| Ok(ctx.texture_pixel(texture, u, v)))?;
                Ok(match pixel {
                    Some(color) => JsValue::String(format!(
                        "[{},{},{},{}]",
                        color.r, color.g, color.b, color.a
                    )),
                    None => JsValue::Null,
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_draw_arrays",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let mode = u32_arg(args.get(1), "draw mode")?;
                let first = u32_arg(args.get(2), "draw first")?;
                let count = u32_arg(args.get(3), "draw count")?;
                let triangles = hub.with_context(id, |ctx| ctx.draw_arrays(mode, first, count))?;
                Ok(JsValue::Number(triangles as f64))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_read_pixels",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let x = i32_arg(args.get(1), "readPixels x")?;
                let y = i32_arg(args.get(2), "readPixels y")?;
                let width = i32_arg(args.get(3), "readPixels width")?;
                let height = i32_arg(args.get(4), "readPixels height")?;
                let pixels = hub.with_context(id, |ctx| Ok(ctx.read_pixels(x, y, width, height)))?;
                Ok(JsValue::String(crate::pins::base64_encode(&pixels)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_stencil_func",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let func = u32_arg(args.get(1), "stencil function")?;
                let reference = i32_arg(args.get(2), "stencil reference")?;
                let mask = u32_arg(args.get(3), "stencil value mask")?;
                let ok =
                    hub.with_context(id, |ctx| Ok(ctx.set_stencil_function(func, reference, mask)))?;
                Ok(JsValue::Bool(ok))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_stencil_op",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let fail = u32_arg(args.get(1), "stencil fail op")?;
                let zfail = u32_arg(args.get(2), "stencil zfail op")?;
                let zpass = u32_arg(args.get(3), "stencil zpass op")?;
                let ok = hub.with_context(id, |ctx| Ok(ctx.set_stencil_op(fail, zfail, zpass)))?;
                Ok(JsValue::Bool(ok))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_stencil_mask",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let mask = u32_arg(args.get(1), "stencil write mask")?;
                hub.with_context(id, |ctx| {
                    ctx.set_stencil_mask(mask);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_clear_stencil",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let value = i32_arg(args.get(1), "clear stencil")?;
                hub.with_context(id, |ctx| {
                    ctx.set_clear_stencil(value);
                    Ok(())
                })?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_polygon_offset",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let factor = number_arg(args.get(1), "polygon offset factor")? as f32;
                let units = number_arg(args.get(2), "polygon offset units")? as f32;
                let ok = hub.with_context(id, |ctx| Ok(ctx.set_polygon_offset(factor, units)))?;
                Ok(JsValue::Bool(ok))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_line_width",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                let width = number_arg(args.get(1), "line width")? as f32;
                let ok = hub.with_context(id, |ctx| Ok(ctx.set_line_width(width)))?;
                Ok(JsValue::Bool(ok))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_webgl_remove",
            Box::new(move |args| {
                let id = u32_arg(args.first(), "webgl context")?;
                Ok(JsValue::Bool(hub.remove(id)))
            }),
        )?;
        runtime.eval(JAWNOS_WEBGL_SHIM_JS)?;
        Ok(())
    }
}

fn parse_f32_list(text: &str) -> Result<Vec<f32>, JsError> {
    let mut values = Vec::new();
    for part in text.split(|ch: char| ch == ',' || ch.is_whitespace()) {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        let value: f32 = part
            .parse()
            .map_err(|_| JsError::new(format!("bad buffer number {part:?}")))?;
        if !value.is_finite() {
            return Err(JsError::new("buffer number must be finite"));
        }
        values.push(value);
        if values.len() > MAX_WEBGL_BUFFER_FLOATS {
            return Err(JsError::new("buffer data exceeds the float cap"));
        }
    }
    Ok(values)
}

fn u32_arg(value: Option<&JsValue>, what: &str) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .ok_or_else(|| JsError::new(format!("{what} must be a non-negative number")))?;
    Ok(number as u32)
}

fn i32_arg(value: Option<&JsValue>, what: &str) -> Result<i32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| number.is_finite())
        .ok_or_else(|| JsError::new(format!("{what} must be a number")))?;
    Ok(number.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32)
}

fn number_arg(value: Option<&JsValue>, what: &str) -> Result<f64, JsError> {
    value
        .and_then(JsValue::as_f64)
        .filter(|number| number.is_finite())
        .ok_or_else(|| JsError::new(format!("{what} must be a number")))
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

/// JavaScript that exposes the WebGL host functions as a `webgl` context and
/// installs `WebGLRenderingContext`. When the canvas shim is present, its
/// canvases answer `getContext("webgl")`/`"webgl2"` with this context.
pub const JAWNOS_WEBGL_SHIM_JS: &str = r#"
(function () {
  var constants = {
    DEPTH_BUFFER_BIT: 0x0100,
    STENCIL_BUFFER_BIT: 0x0400,
    COLOR_BUFFER_BIT: 0x4000,
    TRIANGLES: 0x0004,
    TRIANGLE_STRIP: 0x0005,
    TRIANGLE_FAN: 0x0006,
    FRAGMENT_SHADER: 0x8b30,
    VERTEX_SHADER: 0x8b31,
    COMPILE_STATUS: 0x8b81,
    LINK_STATUS: 0x8b82,
    ARRAY_BUFFER: 0x8892,
    STATIC_DRAW: 0x88e4,
    DYNAMIC_DRAW: 0x88e8,
    FLOAT: 0x1406,
    TEXTURE_2D: 0x0de1,
    TEXTURE0: 0x84c0,
    RGBA: 0x1908,
    UNSIGNED_BYTE: 0x1401,
    NEAREST: 0x2600,
    LINEAR: 0x2601,
    CLAMP_TO_EDGE: 0x812f,
    REPEAT: 0x2901,
    TEXTURE_MIN_FILTER: 0x2801,
    TEXTURE_MAG_FILTER: 0x2800,
    TEXTURE_WRAP_S: 0x2802,
    TEXTURE_WRAP_T: 0x2803,
    DEPTH_TEST: 0x0b71,
    BLEND: 0x0be2,
    CULL_FACE: 0x0b44,
    SCISSOR_TEST: 0x0c11,
    NEVER: 0x0200,
    LESS: 0x0201,
    EQUAL: 0x0202,
    LEQUAL: 0x0203,
    GREATER: 0x0204,
    NOTEQUAL: 0x0205,
    GEQUAL: 0x0206,
    ALWAYS: 0x0207,
    ZERO: 0,
    ONE: 1,
    SRC_ALPHA: 0x0302,
    ONE_MINUS_SRC_ALPHA: 0x0303,
    DST_ALPHA: 0x0304,
    ONE_MINUS_DST_ALPHA: 0x0305,
    FRONT: 0x0404,
    BACK: 0x0405,
    FRONT_AND_BACK: 0x0408,
    CW: 0x0900,
    CCW: 0x0901,
    STENCIL_TEST: 0x0b90,
    STENCIL_BUFFER_BIT: 0x0400,
    KEEP: 0x1e00,
    REPLACE: 0x1e01,
    INCR: 0x1e02,
    DECR: 0x1e03,
    INVERT: 0x150a,
    INCR_WRAP: 0x8507,
    DECR_WRAP: 0x8508,
    POLYGON_OFFSET_FILL: 0x8037,
    NO_ERROR: 0
  };
  function base64FromBytes(bytes) {
    var alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var out = "";
    for (var i = 0; i < bytes.length; i += 3) {
      var b0 = bytes[i] & 0xff;
      var b1 = i + 1 < bytes.length ? bytes[i + 1] & 0xff : 0;
      var b2 = i + 2 < bytes.length ? bytes[i + 2] & 0xff : 0;
      out += alphabet.charAt(b0 >> 2);
      out += alphabet.charAt(((b0 & 3) << 4) | (b1 >> 4));
      out += i + 1 < bytes.length
        ? alphabet.charAt(((b1 & 15) << 2) | (b2 >> 6)) : "=";
      out += i + 2 < bytes.length ? alphabet.charAt(b2 & 63) : "=";
    }
    return out;
  }
  function makeContext(id, width, height) {
    var ctx = {
      _id: id,
      canvas: { width: width, height: height },
      drawingBufferWidth: width,
      drawingBufferHeight: height,
      clearColor: function (r, g, b, a) {
        __jawn_webgl_clear_color(
          this._id, Number(r), Number(g), Number(b),
          a === undefined ? 1 : Number(a)
        );
      },
      clear: function (mask) { __jawn_webgl_clear(this._id, Number(mask) || 0); },
      viewport: function (x, y, w, h) {
        __jawn_webgl_viewport(
          this._id, Number(x), Number(y), Number(w), Number(h)
        );
      },
      scissor: function (x, y, w, h) {
        return !!__jawn_webgl_scissor(
          this._id, Number(x), Number(y), Number(w), Number(h)
        );
      },
      colorMask: function (r, g, b, a) {
        __jawn_webgl_color_mask(this._id, !!r, !!g, !!b, !!a);
      },
      enable: function (cap) { __jawn_webgl_enable(this._id, Number(cap) || 0); },
      disable: function (cap) { __jawn_webgl_disable(this._id, Number(cap) || 0); },
      depthFunc: function (func) {
        return !!__jawn_webgl_depth_function(this._id, Number(func) || 0);
      },
      depthMask: function (flag) {
        return __jawn_webgl_depth_mask(this._id, !!flag);
      },
      clearDepth: function (depth) {
        return __jawn_webgl_clear_depth(this._id, Number(depth));
      },
      blendFunc: function (src, dst) {
        return !!__jawn_webgl_blend_func(
          this._id, Number(src) || 0, Number(dst) || 0
        );
      },
      cullFace: function (mode) {
        return !!__jawn_webgl_cull_face_mode(this._id, Number(mode) || 0);
      },
      frontFace: function (face) {
        return !!__jawn_webgl_front_face(this._id, Number(face) || 0);
      },
      stencilFunc: function (func, ref, mask) {
        return !!__jawn_webgl_stencil_func(
          this._id, Number(func) || 0, Number(ref) || 0,
          mask === undefined ? 255 : Number(mask) || 0
        );
      },
      stencilOp: function (fail, zfail, zpass) {
        return !!__jawn_webgl_stencil_op(
          this._id, Number(fail) || 0, Number(zfail) || 0, Number(zpass) || 0
        );
      },
      stencilMask: function (mask) {
        return __jawn_webgl_stencil_mask(this._id, Number(mask) || 0);
      },
      clearStencil: function (value) {
        return __jawn_webgl_clear_stencil(this._id, Math.round(Number(value) || 0));
      },
      polygonOffset: function (factor, units) {
        return !!__jawn_webgl_polygon_offset(
          this._id, Number(factor) || 0, Number(units) || 0
        );
      },
      lineWidth: function (width) {
        return !!__jawn_webgl_line_width(this._id, Number(width) || 0);
      },
      createShader: function (kind) {
        return __jawn_webgl_create_shader(this._id, Number(kind) || 0);
      },
      shaderSource: function (shader, source) {
        __jawn_webgl_shader_source(this._id, Number(shader), String(source));
      },
      compileShader: function (shader) {
        return __jawn_webgl_compile_shader(this._id, Number(shader));
      },
      getShaderParameter: function (shader, pname) {
        return __jawn_webgl_shader_parameter(
          this._id, Number(shader), Number(pname) || 0
        );
      },
      getShaderInfoLog: function () { return ""; },
      createProgram: function () { return __jawn_webgl_create_program(this._id); },
      attachShader: function (program, shader) {
        __jawn_webgl_attach_shader(this._id, Number(program), Number(shader));
      },
      linkProgram: function (program) {
        return __jawn_webgl_link_program(this._id, Number(program));
      },
      getProgramParameter: function (program, pname) {
        return __jawn_webgl_program_parameter(
          this._id, Number(program), Number(pname) || 0
        );
      },
      getProgramInfoLog: function () { return ""; },
      useProgram: function (program) {
        __jawn_webgl_use_program(this._id, Number(program));
      },
      getAttribLocation: function (program, name) {
        return Number(__jawn_webgl_attrib_location(
          this._id, Number(program), String(name)
        ));
      },
      getUniformLocation: function (program, name) {
        var location = Number(__jawn_webgl_uniform_location(
          this._id, Number(program), String(name)
        ));
        return location < 0 ? null : location;
      },
      createBuffer: function () { return __jawn_webgl_create_buffer(this._id); },
      bindBuffer: function (target, buffer) {
        __jawn_webgl_bind_buffer(this._id, Number(buffer) || 0);
      },
      bufferData: function (target, data) {
        var values = [];
        for (var i = 0; i < data.length; i++) {
          values.push(Number(data[i]));
        }
        __jawn_webgl_buffer_data(this._id, values.join(","));
      },
      activeTexture: function (unit) {
        __jawn_webgl_active_texture(this._id, Number(unit) || 0);
      },
      createTexture: function () {
        return Number(__jawn_webgl_create_texture(this._id));
      },
      bindTexture: function (target, texture) {
        __jawn_webgl_bind_texture(this._id, Number(texture) || 0);
      },
      texParameteri: function (target, pname, param) {
        __jawn_webgl_tex_parameteri(
          this._id, Number(pname) || 0, Number(param) || 0
        );
      },
      texImage2D: function (target, level, internalformat, width, height) {
        var source = null;
        var w = Number(width) || 1;
        var h = Number(height) || 1;
        if (width && typeof width === "object") {
          source = width;
          if (source && source.width !== undefined && source.height !== undefined) {
            w = Number(source.width) || 1;
            h = Number(source.height) || 1;
          }
        } else if (arguments.length === 6) {
          source = arguments[5];
        } else if (arguments.length >= 9) {
          source = arguments[8];
        }
        if (source && typeof source === "object" && source.data && source.width !== undefined) {
          w = Number(source.width) || 1;
          h = Number(source.height) || 1;
          source = source.data;
        }
        if (typeof source === "string") {
          __jawn_webgl_tex_image_data_url(this._id, source);
          return;
        }
        var bytes = [];
        if (source) {
          for (var i = 0; i < source.length; i++) {
            bytes.push(Number(source[i]) & 0xff);
          }
        }
        __jawn_webgl_tex_image_2d(
          this._id, w, h, base64FromBytes(bytes)
        );
      },
      enableVertexAttribArray: function (location) {
        __jawn_webgl_enable_attrib(this._id, Number(location) || 0);
      },
      vertexAttribPointer: function (location, size, type, normalized, stride, offset) {
        __jawn_webgl_vertex_attrib_pointer(
          this._id, Number(location) || 0, Number(size) || 1,
          Number(stride) || 0, Number(offset) || 0
        );
      },
      uniform1f: function (location, x) {
        __jawn_webgl_uniform4f(
          this._id, Number(location), Number(x), 0, 0, 1
        );
      },
      uniform2f: function (location, x, y) {
        __jawn_webgl_uniform4f(
          this._id, Number(location), Number(x), Number(y), 0, 1
        );
      },
      uniform3f: function (location, x, y, z) {
        __jawn_webgl_uniform4f(
          this._id, Number(location), Number(x), Number(y), Number(z), 1
        );
      },
      uniform4f: function (location, x, y, z, w) {
        __jawn_webgl_uniform4f(
          this._id, Number(location), Number(x), Number(y), Number(z), Number(w)
        );
      },
      uniform1i: function (location, value) {
        __jawn_webgl_uniform1i(
          this._id, Number(location), Number(value) || 0
        );
      },
      drawArrays: function (mode, first, count) {
        return Number(__jawn_webgl_draw_arrays(
          this._id, Number(mode) || 0, Number(first) || 0, Number(count) || 0
        ));
      },
      readPixels: function (x, y, width, height) {
        return String(__jawn_webgl_read_pixels(
          this._id, Number(x) || 0, Number(y) || 0,
          Number(width) || 0, Number(height) || 0
        ));
      },
      getError: function () { return 0; },
      remove: function () { return __jawn_webgl_remove(this._id); }
    };
    for (var key in constants) {
      if (constants.hasOwnProperty(key)) { ctx[key] = constants[key]; }
    }
    return ctx;
  }
  globalThis.WebGLRenderingContext = globalThis.WebGLRenderingContext || function () {};
  globalThis.jawnosWebGL = {
    create: function (width, height) {
      var w = Number(width) || 1;
      var h = Number(height) || 1;
      var id = Number(__jawn_webgl_create(w, h));
      var ctx = makeContext(id, w, h);
      return {
        width: w,
        height: h,
        getContext: function (type) {
          var name = String(type).toLowerCase();
          if (name === "webgl" || name === "webgl2" || name === "experimental-webgl") {
            return ctx;
          }
          return null;
        }
      };
    }
  };
  if (globalThis.jawnosCanvas && !globalThis.jawnosCanvas._webglWrapped) {
    var originalCreate = globalThis.jawnosCanvas.create;
    globalThis.jawnosCanvas.create = function (width, height) {
      var canvas = originalCreate.call(globalThis.jawnosCanvas, width, height);
      var originalGetContext = canvas.getContext;
      var webglContext = null;
      canvas.getContext = function (type) {
        var name = String(type).toLowerCase();
        if (name === "webgl" || name === "webgl2" || name === "experimental-webgl") {
          if (!webglContext) {
            var wid = Number(__jawn_webgl_create(canvas.width, canvas.height));
            webglContext = makeContext(wid, canvas.width, canvas.height);
          }
          return webglContext;
        }
        return originalGetContext.call(canvas, type);
      };
      return canvas;
    };
    globalThis.jawnosCanvas._webglWrapped = true;
  }
})();
"#;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;

    const VERTEX: &str = "attribute vec2 aPosition;\nuniform vec4 uColor;\nvoid main() { gl_Position = vec4(aPosition, 0.0, 1.0); }";
    const FRAGMENT: &str = "precision mediump float;\nuniform vec4 uColor;\nvoid main() { gl_FragColor = uColor; }";

    fn program(ctx: &mut WebGlContext) -> u32 {
        let vertex = ctx.create_shader(GL_VERTEX_SHADER).unwrap();
        ctx.shader_source(vertex, VERTEX).unwrap();
        assert!(ctx.compile_shader(vertex).unwrap());
        let fragment = ctx.create_shader(GL_FRAGMENT_SHADER).unwrap();
        ctx.shader_source(fragment, FRAGMENT).unwrap();
        assert!(ctx.compile_shader(fragment).unwrap());
        let program = ctx.create_program();
        ctx.attach_shader(program, vertex).unwrap();
        ctx.attach_shader(program, fragment).unwrap();
        assert!(ctx.link_program(program).unwrap());
        ctx.use_program(program).unwrap();
        program
    }

    #[test]
    fn webgl_scissor_and_color_mask_state_validate_and_round_trip() {
        let mut ctx = WebGlContext::new(1, 8, 8);
        assert_eq!(ctx.scissor(), None);
        assert!(!ctx.scissor_test());
        assert_eq!(ctx.color_mask(), [true, true, true, true]);
        assert!(ctx.set_scissor(1, 2, 3, 4));
        assert_eq!(ctx.scissor(), Some((1, 2, 3, 4)));
        assert!(!ctx.set_scissor(0, 0, -1, 4));
        assert!(!ctx.set_scissor(0, 0, 4, -2));
        assert_eq!(ctx.scissor(), Some((1, 2, 3, 4)));
        ctx.set_scissor_test(true);
        assert!(ctx.scissor_test());
        ctx.enable(0x0c11);
        assert!(ctx.scissor_test());
        ctx.disable(0x0c11);
        assert!(!ctx.scissor_test());
        ctx.set_scissor_test(false);
        assert!(!ctx.scissor_test());
        ctx.set_color_mask(true, false, true, false);
        assert_eq!(ctx.color_mask(), [true, false, true, false]);
    }

    #[test]
    fn webgl_context_clears_and_rasterizes_a_triangle() {
        let mut ctx = WebGlContext::new(1, 8, 8);
        ctx.set_clear_color(1.0, 0.0, 0.0, 1.0);
        ctx.clear(GL_COLOR_BUFFER_BIT);
        assert_eq!(ctx.canvas().pixel(0, 0), Some(Color::rgba(255, 0, 0, 255)));

        let program = program(&mut ctx);
        let uniform = ctx.get_uniform_location(program, "uColor").unwrap();
        assert_eq!(uniform, 0);
        assert_eq!(ctx.get_attrib_location(program, "aPosition").unwrap(), 0);
        assert_eq!(ctx.get_attrib_location(program, "nope").unwrap(), -1);
        ctx.uniform4f(uniform, 0.0, 1.0, 0.0, 1.0).unwrap();
        let buffer = ctx.create_buffer();
        ctx.bind_buffer(buffer).unwrap();
        ctx.buffer_data(&[-1.0, -1.0, 3.0, -1.0, -1.0, 3.0]).unwrap();
        ctx.enable_vertex_attrib_array(0);
        ctx.vertex_attrib_pointer(0, 2, 0, 0);
        let triangles = ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap();
        assert_eq!(triangles, 1);
        assert_eq!(ctx.draw_calls(), 1);
        assert_eq!(ctx.triangles_drawn(), 1);
        assert_eq!(ctx.canvas().pixel(4, 4), Some(Color::rgba(0, 255, 0, 255)));
        let pixels = ctx.read_pixels(4, 4, 1, 1);
        assert_eq!(pixels, vec![0, 255, 0, 255]);

        let scene = ctx.canvas().scene_node(Rect::new(0, 0, 8, 8));
        assert!(matches!(scene.paint, jawn_ui::Paint::Image { .. }));
    }

    #[test]
    fn webgl_shader_program_buffers_and_errors() {
        let mut ctx = WebGlContext::new(1, 4, 4);
        let vertex = ctx.create_shader(GL_VERTEX_SHADER).unwrap();
        assert!(!ctx.compile_shader(vertex).unwrap(), "empty source does not compile");
        assert!(!ctx.shader_parameter(vertex, GL_COMPILE_STATUS).unwrap());
        assert!(ctx.shader_source(vertex, VERTEX).is_ok());
        assert!(ctx.compile_shader(vertex).unwrap());
        assert!(ctx.shader_parameter(vertex, GL_COMPILE_STATUS).unwrap());
        let fragment = ctx.create_shader(GL_FRAGMENT_SHADER).unwrap();
        ctx.shader_source(fragment, FRAGMENT).unwrap();
        ctx.compile_shader(fragment).unwrap();
        let program = ctx.create_program();
        assert!(!ctx.program_parameter(program, GL_LINK_STATUS).unwrap());
        ctx.attach_shader(program, vertex).unwrap();
        assert!(!ctx.link_program(program).unwrap());
        ctx.attach_shader(program, fragment).unwrap();
        assert!(ctx.link_program(program).unwrap());
        assert!(ctx.program_parameter(program, GL_LINK_STATUS).unwrap());
        ctx.use_program(program).unwrap();
        assert_eq!(ctx.get_uniform_location(program, "uColor").unwrap(), 0);
        assert!(matches!(
            ctx.uniform4f(0, 1.0, 0.0, 0.0, 1.0),
            Ok(())
        ));
        let buffer = ctx.create_buffer();
        ctx.bind_buffer(buffer).unwrap();
        ctx.buffer_data(&[0.0, 0.0, 1.0, 0.0, 0.0, 1.0]).unwrap();
        ctx.buffer_sub_data(1, &[0.5]).unwrap();
        ctx.enable_vertex_attrib_array(0);
        ctx.vertex_attrib_pointer(0, 2, 0, 0);
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        assert!(matches!(
            ctx.draw_arrays(GL_TRIANGLE_FAN + 100, 0, 3),
            Err(WebGlError::Invalid(_))
        ));
        assert!(matches!(
            ctx.bind_buffer(999),
            Err(WebGlError::UnknownBuffer(999))
        ));
        assert!(matches!(
            ctx.shader_source(999, "x"),
            Err(WebGlError::UnknownShader(999))
        ));
        assert!(matches!(
            ctx.use_program(999),
            Err(WebGlError::UnknownProgram(999))
        ));
        assert!(ctx.buffer_data(&vec![0.0; MAX_WEBGL_BUFFER_FLOATS + 1]).is_err());
        ctx.enable(GL_DEPTH_TEST);
        assert!(ctx.is_enabled(GL_DEPTH_TEST));
        ctx.disable(GL_DEPTH_TEST);
        assert!(!ctx.is_enabled(GL_DEPTH_TEST));
        ctx.viewport(1, 1, 2, 2);
        assert_eq!(ctx.effective_viewport(), (1, 1, 2, 2));
    }

    #[test]
    fn webgl_textures_upload_sample_filter_wrap_and_tint() {
        let mut ctx = WebGlContext::new(1, 4, 4);
        let texture = ctx.create_texture();
        assert!(matches!(
            ctx.tex_image_2d(1, 1, &[0, 0, 0, 255]),
            Err(WebGlError::Invalid(_))
        ));
        ctx.bind_texture(texture).unwrap();
        let rgba = [
            255, 0, 0, 255, 0, 255, 0, 255,
            0, 0, 255, 255, 255, 255, 255, 255,
        ];
        ctx.tex_image_2d(2, 2, &rgba).unwrap();
        assert_eq!(ctx.texture_size(texture), Some((2, 2)));
        ctx.tex_parameteri(GL_TEXTURE_MAG_FILTER, GL_NEAREST).unwrap();
        assert_eq!(ctx.texture_pixel(texture, 0.25, 0.25), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(ctx.texture_pixel(texture, 0.75, 0.25), Some(Color::rgba(0, 255, 0, 255)));
        assert_eq!(ctx.texture_pixel(texture, 0.25, 0.75), Some(Color::rgba(0, 0, 255, 255)));
        assert_eq!(ctx.texture_pixel(texture, 0.75, 0.75), Some(Color::rgba(255, 255, 255, 255)));

        ctx.tex_parameteri(GL_TEXTURE_MAG_FILTER, GL_LINEAR).unwrap();
        let middle = ctx.texture_pixel(texture, 0.5, 0.5).unwrap();
        assert!((127..=128).contains(&middle.r), "{middle:?}");
        assert!((127..=128).contains(&middle.g), "{middle:?}");
        assert!((127..=128).contains(&middle.b), "{middle:?}");
        assert_eq!(middle.a, 255);

        ctx.tex_parameteri(GL_TEXTURE_MAG_FILTER, GL_NEAREST).unwrap();
        ctx.tex_parameteri(GL_TEXTURE_WRAP_S, GL_REPEAT).unwrap();
        assert_eq!(ctx.texture_pixel(texture, 1.25, 0.25), Some(Color::rgba(255, 0, 0, 255)));
        ctx.tex_parameteri(GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE).unwrap();
        assert_eq!(ctx.texture_pixel(texture, 1.5, 0.25), Some(Color::rgba(0, 255, 0, 255)));

        assert!(matches!(
            ctx.bind_texture(999),
            Err(WebGlError::UnknownTexture(999))
        ));
        assert!(ctx.tex_image_2d(2, 2, &rgba[..15]).is_err());
        assert!(ctx.tex_parameteri(GL_TEXTURE_MAG_FILTER, 1234).is_err());
        assert!(ctx.tex_image_data_url("not a url").is_err());
        assert!(ctx.delete_texture(texture));
        assert!(!ctx.delete_texture(texture));

        // Textured triangle: UV (0,0)=red, (1,0)=green, (0,1)=blue.
        let mut ctx = WebGlContext::new(1, 4, 4);
        let vertex = ctx
            .create_shader(GL_VERTEX_SHADER)
            .unwrap();
        ctx.shader_source(
            vertex,
            "attribute vec2 aPosition;\nattribute vec2 aTexCoord;\n\
             void main() { gl_Position = vec4(aPosition, 0.0, 1.0); }",
        )
        .unwrap();
        ctx.compile_shader(vertex).unwrap();
        let fragment = ctx
            .create_shader(GL_FRAGMENT_SHADER)
            .unwrap();
        ctx.shader_source(
            fragment,
            "precision mediump float;\nuniform sampler2D uTexture;\n\
             void main() { gl_FragColor = texture2D(uTexture, vTex); }",
        )
        .unwrap();
        ctx.compile_shader(fragment).unwrap();
        let program = ctx.create_program();
        ctx.attach_shader(program, vertex).unwrap();
        ctx.attach_shader(program, fragment).unwrap();
        assert!(ctx.link_program(program).unwrap());
        ctx.use_program(program).unwrap();
        assert_eq!(ctx.get_attrib_location(program, "aPosition").unwrap(), 0);
        assert_eq!(ctx.get_attrib_location(program, "aTexCoord").unwrap(), 1);
        let uniform = ctx.get_uniform_location(program, "uTexture").unwrap();
        assert_eq!(uniform, 0);
        ctx.uniform1i(uniform, 0).unwrap();
        let texture = ctx.create_texture();
        ctx.bind_texture(texture).unwrap();
        ctx.tex_image_2d(2, 2, &rgba).unwrap();
        ctx.tex_parameteri(GL_TEXTURE_MAG_FILTER, GL_NEAREST).unwrap();
        let buffer = ctx.create_buffer();
        ctx.bind_buffer(buffer).unwrap();
        ctx.buffer_data(&[
            -1.0, 1.0, 0.0, 0.0,
            1.0, 1.0, 1.0, 0.0,
            -1.0, -1.0, 0.0, 1.0,
        ])
            .unwrap();
        ctx.enable_vertex_attrib_array(0);
        ctx.vertex_attrib_pointer(0, 2, 4, 0);
        ctx.enable_vertex_attrib_array(1);
        ctx.vertex_attrib_pointer(1, 2, 4, 2);
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        assert_eq!(ctx.canvas().pixel(0, 0), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(ctx.canvas().pixel(3, 0), Some(Color::rgba(0, 255, 0, 255)));
        assert_eq!(ctx.canvas().pixel(0, 3), Some(Color::rgba(0, 0, 255, 255)));
    }

    #[test]
    fn webgl_texture_host_functions_cross_the_seam() {
        let hub = WebGlHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("createTexture"))
            .expect("the texture shim is installed");
        assert!(shim.contains("texImage2D"));
        assert!(shim.contains("uniform1i"));
        let ctx = runtime
            .call_global("__jawn_webgl_create", &[4.0.into(), 4.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        let texture = runtime
            .call_global("__jawn_webgl_create_texture", &[ctx.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global("__jawn_webgl_bind_texture", &[ctx.into(), texture.into()])
            .unwrap();
        runtime
            .call_global(
                "__jawn_webgl_tex_parameteri",
                &[
                    ctx.into(),
                    (GL_TEXTURE_MAG_FILTER as f64).into(),
                    (GL_NEAREST as f64).into(),
                ],
            )
            .unwrap();
        let rgba = [
            255u8, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255,
        ];
        let data = crate::pins::base64_encode(&rgba);
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_tex_image_2d",
                    &[ctx.into(), 2.0.into(), 2.0.into(), data.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_webgl_texture_size", &[ctx.into(), texture.into()])
                .unwrap(),
            JsValue::String("[2,2]".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_texture_pixel",
                    &[ctx.into(), texture.into(), 0.25.into(), 0.25.into()],
                )
                .unwrap(),
            JsValue::String("[255,0,0,255]".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_active_texture",
                    &[ctx.into(), (GL_TEXTURE0 as f64).into()],
                )
                .unwrap(),
            JsValue::Undefined
        );
        let store = runtime
            .call_global(
                "__jawn_webgl_tex_image_2d",
                &[ctx.into(), 2.0.into(), 2.0.into(), "!!!".into()],
            );
        assert!(store.is_err());
        assert_eq!(hub.context(ctx as u32).unwrap().bound_texture(), Some(texture as u32));
    }

    fn depth_program(ctx: &mut WebGlContext) -> u32 {
        let vertex = ctx.create_shader(GL_VERTEX_SHADER).unwrap();
        ctx.shader_source(
            vertex,
            "attribute vec3 aPosition;\nuniform vec4 uColor;\nvoid main() { gl_Position = vec4(aPosition, 1.0); }",
        )
        .unwrap();
        assert!(ctx.compile_shader(vertex).unwrap());
        let fragment = ctx.create_shader(GL_FRAGMENT_SHADER).unwrap();
        ctx.shader_source(fragment, FRAGMENT).unwrap();
        assert!(ctx.compile_shader(fragment).unwrap());
        let program = ctx.create_program();
        ctx.attach_shader(program, vertex).unwrap();
        ctx.attach_shader(program, fragment).unwrap();
        assert!(ctx.link_program(program).unwrap());
        ctx.use_program(program).unwrap();
        program
    }

    #[test]
    fn webgl_depth_blend_and_cull_state_shape_drawing() {
        let mut ctx = WebGlContext::new(1, 4, 4);
        assert_eq!(ctx.depth_function(), GL_LESS);
        assert!(ctx.depth_mask());
        assert_eq!(ctx.clear_depth_value(), 1.0);
        assert!(!ctx.set_depth_function(1234));
        assert!(ctx.set_depth_function(GL_LESS));
        let depth_program_id = depth_program(&mut ctx);
        let uniform = ctx.get_uniform_location(depth_program_id, "uColor").unwrap();
        let buffer = ctx.create_buffer();
        ctx.bind_buffer(buffer).unwrap();
        ctx.enable_vertex_attrib_array(0);
        ctx.vertex_attrib_pointer(0, 3, 0, 0);
        ctx.enable(GL_DEPTH_TEST);

        ctx.uniform4f(uniform, 1.0, 0.0, 0.0, 1.0).unwrap();
        ctx.buffer_data(&[-1.0, -1.0, 0.5, 3.0, -1.0, 0.5, -1.0, 3.0, 0.5])
            .unwrap();
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        assert_eq!(ctx.canvas().pixel(2, 2), Some(Color::rgba(255, 0, 0, 255)));
        assert!((ctx.depth_at(2, 2).unwrap() - 0.75).abs() < 1e-6);

        ctx.uniform4f(uniform, 0.0, 1.0, 0.0, 1.0).unwrap();
        ctx.buffer_data(&[-1.0, -1.0, -0.5, 3.0, -1.0, -0.5, -1.0, 3.0, -0.5])
            .unwrap();
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        assert_eq!(ctx.canvas().pixel(2, 2), Some(Color::rgba(0, 255, 0, 255)));
        assert!((ctx.depth_at(2, 2).unwrap() - 0.25).abs() < 1e-6);

        ctx.uniform4f(uniform, 1.0, 0.0, 0.0, 1.0).unwrap();
        ctx.buffer_data(&[-1.0, -1.0, 0.5, 3.0, -1.0, 0.5, -1.0, 3.0, 0.5])
            .unwrap();
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        assert_eq!(ctx.canvas().pixel(2, 2), Some(Color::rgba(0, 255, 0, 255)));

        ctx.set_depth_mask(false);
        assert!(!ctx.depth_mask());
        ctx.uniform4f(uniform, 0.0, 0.0, 1.0, 1.0).unwrap();
        ctx.buffer_data(&[-1.0, -1.0, -1.0, 3.0, -1.0, -1.0, -1.0, 3.0, -1.0])
            .unwrap();
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        assert_eq!(ctx.canvas().pixel(2, 2), Some(Color::rgba(0, 0, 255, 255)));
        assert!((ctx.depth_at(2, 2).unwrap() - 0.25).abs() < 1e-6);
        ctx.set_depth_mask(true);

        ctx.set_clear_depth(0.5);
        assert_eq!(ctx.clear_depth_value(), 0.5);
        ctx.clear(GL_DEPTH_BUFFER_BIT);
        assert!((ctx.depth_at(2, 2).unwrap() - 0.5).abs() < 1e-6);
        ctx.set_clear_color(0.0, 0.0, 0.0, 1.0);
        ctx.clear(GL_COLOR_BUFFER_BIT);
        assert_eq!(ctx.canvas().pixel(2, 2), Some(Color::rgba(0, 0, 0, 255)));

        let mut ctx = WebGlContext::new(1, 4, 4);
        assert_eq!(ctx.blend_function(), (GL_ONE, GL_ZERO));
        assert!(!ctx.set_blend_function(GL_ONE, 1234));
        assert!(!ctx.set_blend_function(1234, GL_ZERO));
        assert!(ctx.set_blend_function(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA));
        assert_eq!(
            ctx.blend_function(),
            (GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)
        );
        ctx.set_clear_color(0.0, 0.0, 1.0, 1.0);
        ctx.clear(GL_COLOR_BUFFER_BIT);
        let blend_program = program(&mut ctx);
        let uniform = ctx.get_uniform_location(blend_program, "uColor").unwrap();
        let buffer = ctx.create_buffer();
        ctx.bind_buffer(buffer).unwrap();
        ctx.buffer_data(&[-1.0, -1.0, 3.0, -1.0, -1.0, 3.0]).unwrap();
        ctx.enable_vertex_attrib_array(0);
        ctx.vertex_attrib_pointer(0, 2, 0, 0);
        ctx.enable(GL_BLEND);
        ctx.uniform4f(uniform, 1.0, 0.0, 0.0, 0.5).unwrap();
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        let blended = ctx.canvas().pixel(2, 2).unwrap();
        assert!((126..=129).contains(&blended.r), "{blended:?}");
        assert_eq!(blended.g, 0);
        assert!((126..=129).contains(&blended.b), "{blended:?}");
        assert!((190..=192).contains(&blended.a), "{blended:?}");

        assert!(ctx.set_blend_function(GL_ONE, GL_ONE));
        ctx.set_clear_color(0.0, 0.0, 1.0, 1.0);
        ctx.clear(GL_COLOR_BUFFER_BIT);
        ctx.uniform4f(uniform, 1.0, 0.0, 0.0, 1.0).unwrap();
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        assert_eq!(ctx.canvas().pixel(2, 2), Some(Color::rgba(255, 0, 255, 255)));

        let mut ctx = WebGlContext::new(1, 4, 4);
        assert_eq!(ctx.cull_face_mode(), GL_BACK);
        assert_eq!(ctx.front_face(), GL_CCW);
        assert!(!ctx.set_cull_face_mode(1234));
        assert!(!ctx.set_front_face(GL_LESS));
        assert!(ctx.set_cull_face_mode(GL_BACK));
        let cull_program = program(&mut ctx);
        let uniform = ctx.get_uniform_location(cull_program, "uColor").unwrap();
        let buffer = ctx.create_buffer();
        ctx.bind_buffer(buffer).unwrap();
        ctx.enable_vertex_attrib_array(0);
        ctx.vertex_attrib_pointer(0, 2, 0, 0);
        ctx.enable(GL_CULL_FACE);
        ctx.uniform4f(uniform, 1.0, 0.0, 0.0, 1.0).unwrap();
        ctx.buffer_data(&[0.0, 0.0, 0.5, 0.0, 0.0, 0.5]).unwrap();
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        ctx.buffer_data(&[0.0, 0.0, 0.0, 0.5, 0.5, 0.0]).unwrap();
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 0);
        assert!(ctx.set_cull_face_mode(GL_FRONT));
        ctx.buffer_data(&[0.0, 0.0, 0.5, 0.0, 0.0, 0.5]).unwrap();
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 0);
        assert!(ctx.set_front_face(GL_CW));
        assert_eq!(ctx.front_face(), GL_CW);
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 1);
        assert!(ctx.set_cull_face_mode(GL_FRONT_AND_BACK));
        assert_eq!(ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap(), 0);

        let hub = WebGlHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("depthFunc"))
            .expect("the WebGL state shim is installed");
        for needle in [
            "depthMask",
            "clearDepth",
            "blendFunc",
            "cullFace",
            "frontFace",
            "ONE_MINUS_SRC_ALPHA",
            "FRONT_AND_BACK",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the WebGL shim");
        }
        let id = runtime
            .call_global("__jawn_webgl_create", &[4.0.into(), 4.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_depth_function",
                    &[id.into(), (GL_LEQUAL as f64).into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_webgl_depth_function", &[id.into(), 1234.0.into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_webgl_depth_mask", &[id.into(), false.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_webgl_clear_depth", &[id.into(), 0.25.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_blend_func",
                    &[
                        id.into(),
                        (GL_SRC_ALPHA as f64).into(),
                        (GL_ONE_MINUS_SRC_ALPHA as f64).into(),
                    ],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_cull_face_mode",
                    &[id.into(), (GL_FRONT as f64).into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_front_face",
                    &[id.into(), (GL_CW as f64).into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        let ctx = hub.context(id as u32).unwrap();
        assert_eq!(ctx.depth_function(), GL_LEQUAL);
        assert!(!ctx.depth_mask());
        assert_eq!(ctx.clear_depth_value(), 0.25);
        assert_eq!(
            ctx.blend_function(),
            (GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)
        );
        assert_eq!(ctx.cull_face_mode(), GL_FRONT);
        assert_eq!(ctx.front_face(), GL_CW);
    }

    #[test]
    fn webgl_host_functions_and_shim_cross_the_seam() {
        let hub = WebGlHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("WebGLRenderingContext"))
            .expect("the WebGL shim is installed");
        assert!(shim.contains("createShader"));
        assert!(shim.contains("drawArrays"));
        assert!(shim.contains("jawnosWebGL"));

        let ctx = runtime
            .call_global("__jawn_webgl_create", &[4.0.into(), 4.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_webgl_clear_color",
                &[ctx.into(), 0.0.into(), 0.0.into(), 1.0.into(), 1.0.into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_webgl_clear",
                &[ctx.into(), (GL_COLOR_BUFFER_BIT as f64).into()],
            )
            .unwrap();
        let vertex = runtime
            .call_global(
                "__jawn_webgl_create_shader",
                &[ctx.into(), (GL_VERTEX_SHADER as f64).into()],
            )
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_webgl_shader_source",
                &[ctx.into(), vertex.into(), VERTEX.into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_webgl_compile_shader", &[ctx.into(), vertex.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        let fragment = runtime
            .call_global(
                "__jawn_webgl_create_shader",
                &[ctx.into(), (GL_FRAGMENT_SHADER as f64).into()],
            )
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_webgl_shader_source",
                &[ctx.into(), fragment.into(), FRAGMENT.into()],
            )
            .unwrap();
        runtime
            .call_global("__jawn_webgl_compile_shader", &[ctx.into(), fragment.into()])
            .unwrap();
        let program = runtime
            .call_global("__jawn_webgl_create_program", &[ctx.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_webgl_attach_shader",
                &[ctx.into(), program.into(), vertex.into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_webgl_attach_shader",
                &[ctx.into(), program.into(), fragment.into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_webgl_link_program", &[ctx.into(), program.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        runtime
            .call_global("__jawn_webgl_use_program", &[ctx.into(), program.into()])
            .unwrap();
        let attrib = runtime
            .call_global(
                "__jawn_webgl_attrib_location",
                &[ctx.into(), program.into(), "aPosition".into()],
            )
            .unwrap();
        assert_eq!(attrib, JsValue::Number(0.0));
        let uniform = runtime
            .call_global(
                "__jawn_webgl_uniform_location",
                &[ctx.into(), program.into(), "uColor".into()],
            )
            .unwrap();
        assert_eq!(uniform, JsValue::Number(0.0));
        runtime
            .call_global(
                "__jawn_webgl_uniform4f",
                &[
                    ctx.into(),
                    0.0.into(),
                    0.0.into(),
                    1.0.into(),
                    0.0.into(),
                    1.0.into(),
                ],
            )
            .unwrap();
        let buffer = runtime
            .call_global("__jawn_webgl_create_buffer", &[ctx.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global("__jawn_webgl_bind_buffer", &[ctx.into(), buffer.into()])
            .unwrap();
        runtime
            .call_global(
                "__jawn_webgl_buffer_data",
                &[ctx.into(), "-1,-1,3,-1,-1,3".into()],
            )
            .unwrap();
        runtime
            .call_global("__jawn_webgl_enable_attrib", &[ctx.into(), 0.0.into()])
            .unwrap();
        runtime
            .call_global(
                "__jawn_webgl_vertex_attrib_pointer",
                &[ctx.into(), 0.0.into(), 2.0.into(), 0.0.into(), 0.0.into()],
            )
            .unwrap();
        let drawn = runtime
            .call_global(
                "__jawn_webgl_draw_arrays",
                &[ctx.into(), 4.0.into(), 0.0.into(), 3.0.into()],
            )
            .unwrap();
        assert_eq!(drawn, JsValue::Number(1.0));
        let pixels = runtime
            .call_global(
                "__jawn_webgl_read_pixels",
                &[ctx.into(), 2.0.into(), 2.0.into(), 1.0.into(), 1.0.into()],
            )
            .unwrap();
        assert!(!pixels.as_str().unwrap().is_empty());
        assert_eq!(hub.context(ctx as u32).unwrap().draw_calls(), 1);
        assert_eq!(
            runtime
                .call_global("__jawn_webgl_remove", &[ctx.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
    }

    #[test]
    fn webgl_stencil_func_ops_mask_and_clear_state() {
        let mut ctx = WebGlContext::new(1, 4, 4);
        assert_eq!(ctx.stencil_function(), (GL_ALWAYS, 0, 0xff));
        assert_eq!(ctx.stencil_op(), (GL_KEEP, GL_KEEP, GL_KEEP));
        assert_eq!(ctx.stencil_mask(), 0xff);
        assert_eq!(ctx.clear_stencil_value(), 0);
        assert!(ctx.set_stencil_function(GL_LESS, 300, 0x1ff));
        assert_eq!(ctx.stencil_function(), (GL_LESS, 255, 0xff));
        assert!(!ctx.set_stencil_function(0xdead, 0, 0xff));
        assert_eq!(ctx.stencil_function(), (GL_LESS, 255, 0xff));
        assert!(ctx.set_stencil_op(GL_KEEP, GL_REPLACE, GL_INVERT));
        assert_eq!(ctx.stencil_op(), (GL_KEEP, GL_REPLACE, GL_INVERT));
        assert!(!ctx.set_stencil_op(0xdead, GL_KEEP, GL_KEEP));
        assert_eq!(ctx.stencil_op(), (GL_KEEP, GL_REPLACE, GL_INVERT));
        ctx.set_stencil_mask(0x0f);
        assert_eq!(ctx.stencil_mask(), 0x0f);
        assert!(!ctx.is_enabled(GL_STENCIL_TEST));
        ctx.enable(GL_STENCIL_TEST);
        assert!(ctx.is_enabled(GL_STENCIL_TEST));
        ctx.disable(GL_STENCIL_TEST);
        assert!(!ctx.is_enabled(GL_STENCIL_TEST));
        ctx.set_clear_stencil(200);
        assert_eq!(ctx.clear_stencil_value(), 200);
        ctx.clear(GL_STENCIL_BUFFER_BIT);
        assert_eq!(ctx.stencil_at(0, 0), Some(200));
        assert_eq!(ctx.stencil_at(4, 0), None);
    }

    #[test]
    fn webgl_stencil_test_masks_pixels_in_raster() {
        let mut ctx = WebGlContext::new(1, 8, 8);
        ctx.set_clear_color(0.0, 0.0, 0.0, 1.0);
        ctx.clear(GL_COLOR_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
        let program = program(&mut ctx);
        let uniform = ctx.get_uniform_location(program, "uColor").unwrap();
        ctx.uniform4f(uniform, 1.0, 0.0, 0.0, 1.0).unwrap();
        let buffer = ctx.create_buffer();
        ctx.bind_buffer(buffer).unwrap();
        ctx.buffer_data(&[-1.0, -1.0, 3.0, -1.0, -1.0, 3.0]).unwrap();
        ctx.enable_vertex_attrib_array(0);
        ctx.vertex_attrib_pointer(0, 2, 0, 0);
        ctx.enable(GL_STENCIL_TEST);
        assert!(ctx.set_stencil_function(GL_ALWAYS, 1, 0xff));
        assert!(ctx.set_stencil_op(GL_KEEP, GL_KEEP, GL_REPLACE));
        ctx.set_stencil_mask(0xff);
        ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap();
        assert_eq!(ctx.stencil_at(4, 4), Some(1));
        assert_eq!(ctx.canvas().pixel(4, 4), Some(Color::rgba(255, 0, 0, 255)));
        ctx.set_clear_color(0.0, 0.0, 0.0, 1.0);
        ctx.clear(GL_COLOR_BUFFER_BIT);
        assert_eq!(ctx.stencil_at(4, 4), Some(1));
        ctx.uniform4f(uniform, 0.0, 1.0, 0.0, 1.0).unwrap();
        assert!(ctx.set_stencil_function(GL_EQUAL, 0, 0xff));
        ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap();
        assert_eq!(ctx.canvas().pixel(4, 4), Some(Color::rgba(0, 0, 0, 255)));
        assert!(ctx.set_stencil_function(GL_EQUAL, 1, 0xff));
        ctx.draw_arrays(GL_TRIANGLES, 0, 3).unwrap();
        assert_eq!(ctx.canvas().pixel(4, 4), Some(Color::rgba(0, 255, 0, 255)));
    }

    #[test]
    fn webgl_polygon_offset_and_line_width_state_validate() {
        let mut ctx = WebGlContext::new(1, 4, 4);
        assert_eq!(ctx.line_width(), 1.0);
        assert!(ctx.set_line_width(2.5));
        assert_eq!(ctx.line_width(), 2.5);
        assert!(ctx.set_line_width(999.0));
        assert_eq!(ctx.line_width(), MAX_WEBGL_LINE_WIDTH);
        assert!(!ctx.set_line_width(-1.0));
        assert!(!ctx.set_line_width(f32::NAN));
        assert_eq!(ctx.line_width(), MAX_WEBGL_LINE_WIDTH);
        assert_eq!(ctx.polygon_offset(), None);
        assert!(ctx.set_polygon_offset(1.0, 2.0));
        assert_eq!(ctx.polygon_offset(), Some((1.0, 2.0)));
        assert!(!ctx.set_polygon_offset(f32::INFINITY, 0.0));
        assert!(!ctx.set_polygon_offset(0.0, f32::NAN));
        assert_eq!(ctx.polygon_offset(), Some((1.0, 2.0)));
        assert!(!ctx.is_enabled(GL_POLYGON_OFFSET_FILL));
        ctx.enable(GL_POLYGON_OFFSET_FILL);
        assert!(ctx.is_enabled(GL_POLYGON_OFFSET_FILL));
        ctx.disable(GL_POLYGON_OFFSET_FILL);
        assert!(!ctx.is_enabled(GL_POLYGON_OFFSET_FILL));
    }

    #[test]
    fn webgl_stencil_offset_line_width_hosts_and_shim_cross_the_seam() {
        let hub = WebGlHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime.evals.iter().any(|script| {
            script.contains("stencilFunc")
                && script.contains("stencilOp")
                && script.contains("polygonOffset")
                && script.contains("lineWidth")
                && script.contains("STENCIL_TEST: 0x0b90")
        }));
        let ctx = runtime
            .call_global("__jawn_webgl_create", &[4.0.into(), 4.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_stencil_func",
                    &[
                        ctx.into(),
                        (GL_ALWAYS as f64).into(),
                        1.0.into(),
                        255.0.into()
                    ]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_stencil_op",
                    &[
                        ctx.into(),
                        (GL_KEEP as f64).into(),
                        (GL_KEEP as f64).into(),
                        (GL_REPLACE as f64).into()
                    ]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        runtime
            .call_global("__jawn_webgl_stencil_mask", &[ctx.into(), 15.0.into()])
            .unwrap();
        runtime
            .call_global("__jawn_webgl_clear_stencil", &[ctx.into(), 9.0.into()])
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_webgl_polygon_offset",
                    &[ctx.into(), 1.0.into(), 2.0.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_webgl_line_width", &[ctx.into(), 3.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        let stored = hub.context(ctx as u32).unwrap();
        assert_eq!(stored.stencil_function(), (GL_ALWAYS, 1, 255));
        assert_eq!(stored.stencil_op(), (GL_KEEP, GL_KEEP, GL_REPLACE));
        assert_eq!(stored.stencil_mask(), 15);
        assert_eq!(stored.clear_stencil_value(), 9);
        assert_eq!(stored.polygon_offset(), Some((1.0, 2.0)));
        assert_eq!(stored.line_width(), 3.0);
    }
}
