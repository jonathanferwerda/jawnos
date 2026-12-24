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
pub const GL_DEPTH_TEST: u32 = 0x0b71;
pub const GL_BLEND: u32 = 0x0be2;
pub const GL_CULL_FACE: u32 = 0x0b44;
pub const MAX_WEBGL_BUFFER_FLOATS: usize = 65_536;
pub const MAX_WEBGL_DRAW_VERTICES: usize = 16_384;
pub const MAX_WEBGL_DIMENSION: u32 = 4096;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WebGlError {
    UnknownContext(u32),
    UnknownShader(u32),
    UnknownProgram(u32),
    UnknownBuffer(u32),
    Invalid(String),
}

impl fmt::Display for WebGlError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            WebGlError::UnknownContext(id) => write!(f, "unknown WebGL context {id}"),
            WebGlError::UnknownShader(id) => write!(f, "unknown WebGL shader {id}"),
            WebGlError::UnknownProgram(id) => write!(f, "unknown WebGL program {id}"),
            WebGlError::UnknownBuffer(id) => write!(f, "unknown WebGL buffer {id}"),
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
struct Vertex {
    x: f64,
    y: f64,
    color: [f32; 4],
}

/// One software WebGL context backed by an RGBA canvas.
#[derive(Clone, Debug, PartialEq)]
pub struct WebGlContext {
    pub id: u32,
    width: u32,
    height: u32,
    clear_color: [f32; 4],
    viewport: Option<(i32, i32, i32, i32)>,
    depth_test: bool,
    blend: bool,
    cull_face: bool,
    next_shader: u32,
    next_program: u32,
    next_buffer: u32,
    shaders: BTreeMap<u32, Shader>,
    programs: BTreeMap<u32, Program>,
    buffers: BTreeMap<u32, Buffer>,
    bound_buffer: Option<u32>,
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
            depth_test: false,
            blend: false,
            cull_face: false,
            next_shader: 1,
            next_program: 1,
            next_buffer: 1,
            shaders: BTreeMap::new(),
            programs: BTreeMap::new(),
            buffers: BTreeMap::new(),
            bound_buffer: None,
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

    pub fn enable(&mut self, cap: u32) {
        match cap {
            GL_DEPTH_TEST => self.depth_test = true,
            GL_BLEND => self.blend = true,
            GL_CULL_FACE => self.cull_face = true,
            _ => {}
        }
    }

    pub fn disable(&mut self, cap: u32) {
        match cap {
            GL_DEPTH_TEST => self.depth_test = false,
            GL_BLEND => self.blend = false,
            GL_CULL_FACE => self.cull_face = false,
            _ => {}
        }
    }

    pub fn is_enabled(&self, cap: u32) -> bool {
        match cap {
            GL_DEPTH_TEST => self.depth_test,
            GL_BLEND => self.blend,
            GL_CULL_FACE => self.cull_face,
            _ => false,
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
        if !self
            .programs
            .get(&program_id)
            .map(|program| program.linked)
            .unwrap_or(false)
        {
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
        let position_location = if locations.contains(&0) {
            0
        } else {
            locations[0]
        };
        let position_attrib = self.attribs[&position_location].clone();
        let position_buffer_id = position_attrib
            .buffer
            .or(self.bound_buffer)
            .ok_or_else(|| WebGlError::Invalid("no buffer bound to position attribute".to_string()))?;
        let position_buffer = self
            .buffers
            .get(&position_buffer_id)
            .ok_or(WebGlError::UnknownBuffer(position_buffer_id))?
            .clone();
        let position_stride = if position_attrib.stride > 0 {
            position_attrib.stride as usize
        } else {
            position_attrib.size.max(1) as usize
        };
        let color_location = locations.iter().find(|location| **location == 1).copied();
        let color_attrib = color_location.map(|location| self.attribs[&location].clone());
        let color_buffer = match color_attrib.as_ref() {
            Some(attrib) => {
                let id = attrib
                    .buffer
                    .or(self.bound_buffer)
                    .ok_or_else(|| WebGlError::Invalid("no buffer bound to colour attribute".to_string()))?;
                Some(
                    self.buffers
                        .get(&id)
                        .ok_or(WebGlError::UnknownBuffer(id))?
                        .clone(),
                )
            }
            None => None,
        };
        let constant_color = self.constant_color(program_id);
        let mut vertices = Vec::with_capacity(count as usize);
        for index in 0..count as usize {
            let vertex_index = first as usize + index;
            let base = position_attrib.offset as usize + vertex_index * position_stride;
            if base + 2 > position_buffer.data.len() {
                return Err(WebGlError::Invalid(
                    "position attribute reads past the buffer".to_string(),
                ));
            }
            let color = match (color_attrib.as_ref(), color_buffer.as_ref()) {
                (Some(attrib), Some(buffer)) => {
                    let size = attrib.size.max(1) as usize;
                    let stride = if attrib.stride > 0 {
                        attrib.stride as usize
                    } else {
                        size
                    };
                    let base = attrib.offset as usize + vertex_index * stride;
                    if base + size > buffer.data.len() {
                        return Err(WebGlError::Invalid(
                            "colour attribute reads past the buffer".to_string(),
                        ));
                    }
                    let r = clamp_unit(buffer.data[base]);
                    let g = clamp_unit(buffer.data[base + 1]);
                    let b = clamp_unit(buffer.data[base + 2]);
                    let a = if size >= 4 {
                        clamp_unit(buffer.data[base + 3])
                    } else {
                        1.0
                    };
                    [r, g, b, a]
                }
                _ => constant_color,
            };
            vertices.push(Vertex {
                x: position_buffer.data[base] as f64,
                y: position_buffer.data[base + 1] as f64,
                color,
            });
        }
        let triangles = triangles_for_mode(mode, count as usize)?;
        let (vx, vy, vw, vh) = self.effective_viewport();
        let mut drawn = 0usize;
        for (i0, i1, i2) in triangles {
            let a = &vertices[i0];
            let b = &vertices[i1];
            let c = &vertices[i2];
            let (ax, ay) = to_screen(a.x, a.y, vx, vy, vw, vh);
            let (bx, by) = to_screen(b.x, b.y, vx, vy, vw, vh);
            let (cx, cy) = to_screen(c.x, c.y, vx, vy, vw, vh);
            if self.cull_face && signed_area(ax, ay, bx, by, cx, cy) < 0.0 {
                continue;
            }
            rasterize_triangle(
                &mut self.canvas,
                (ax, ay, a.color),
                (bx, by, b.color),
                (cx, cy, c.color),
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

fn rasterize_triangle(
    canvas: &mut Canvas,
    a: (f64, f64, [f32; 4]),
    b: (f64, f64, [f32; 4]),
    c: (f64, f64, [f32; 4]),
) {
    let area = signed_area(a.0, a.1, b.0, b.1, c.0, c.1);
    if area.abs() < 1e-9 {
        return;
    }
    let sign = if area > 0.0 { 1.0 } else { -1.0 };
    let min_x = a.0.min(b.0).min(c.0).floor() as i32;
    let max_x = a.0.max(b.0).max(c.0).ceil() as i32;
    let min_y = a.1.min(b.1).min(c.1).floor() as i32;
    let max_y = a.1.max(b.1).max(c.1).ceil() as i32;
    let width = canvas.width() as i32;
    let height = canvas.height() as i32;
    let start_x = min_x.max(0);
    let end_x = max_x.min(width);
    let start_y = min_y.max(0);
    let end_y = max_y.min(height);
    if start_x >= end_x || start_y >= end_y {
        return;
    }
    for y in start_y..end_y {
        for x in start_x..end_x {
            let px = x as f64 + 0.5;
            let py = y as f64 + 0.5;
            let w0 = edge(b.0, b.1, c.0, c.1, px, py) * sign;
            let w1 = edge(c.0, c.1, a.0, a.1, px, py) * sign;
            let w2 = edge(a.0, a.1, b.0, b.1, px, py) * sign;
            if w0 < 0.0 || w1 < 0.0 || w2 < 0.0 {
                continue;
            }
            let total = (w0 + w1 + w2).max(1e-9);
            let l0 = w0 / total;
            let l1 = w1 / total;
            let l2 = w2 / total;
            let channel = |index: usize| -> u8 {
                let value = l0 * a.2[index] as f64
                    + l1 * b.2[index] as f64
                    + l2 * c.2[index] as f64;
                unit_to_u8(value as f32)
            };
            let color = Color::rgba(channel(0), channel(1), channel(2), channel(3));
            if color.a > 0 {
                canvas.fill_rect(x, y, 1, 1, color);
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
    DEPTH_TEST: 0x0b71,
    BLEND: 0x0be2,
    CULL_FACE: 0x0b44,
    NO_ERROR: 0
  };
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
      enable: function (cap) { __jawn_webgl_enable(this._id, Number(cap) || 0); },
      disable: function (cap) { __jawn_webgl_disable(this._id, Number(cap) || 0); },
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
}
