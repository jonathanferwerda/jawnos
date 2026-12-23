//! The LiteRT C API binding for the optional `vision` feature.
//!
//! LiteRT is the runtime behind the MediaPipe TensorFlow Lite models: the
//! `ai-edge-litert` 1.4.0 wheel ships `libLiteRtRuntimeCApi.so` with the
//! compiled-model surface used here. The declarations are hand-written against
//! the v1.4.0 `litert/c/*.h` headers so no header and no crate binding is
//! needed at build time (docs/vision-engine.md).
//!
//! Every library handle is deleted in reverse creation order; each input and
//! output tensor keeps its own aligned host buffer alive for the interpreter's
//! lifetime, and one compiled model runs the inference on the CPU accelerator
//! with the requested thread count (one thread keeps the always-on pass cheap).

#![allow(non_camel_case_types)]

use std::ffi::{c_char, c_void, CStr, CString};
use std::path::Path;
use std::ptr;
use std::sync::OnceLock;

/// `LiteRtStatus` values (litert/c/litert_common.h).
pub const LITERT_OK: i32 = 0;
const LITERT_HW_ACCELERATOR_CPU: i32 = 1;

/// `LiteRtElementType` values used by the vision models (litert_model.h).
pub const TFLITE_FLOAT32: i32 = 1;
pub const TFLITE_INT32: i32 = 2;
pub const TFLITE_UINT8: i32 = 3;
pub const TFLITE_INT64: i32 = 4;
pub const TFLITE_INT8: i32 = 9;
pub const TFLITE_FLOAT16: i32 = 10;

/// The host buffer alignment LiteRT asks for when wrapping a tensor.
const HOST_BUFFER_ALIGN: usize = 128;

/// The shape and type of a ranked tensor (litert/c/litert_layout.h and
/// litert_model.h). GCC/Clang pack the 7-bit `rank` and the `has_strides` bit
/// into one 32-bit word, so the struct is 68 bytes on every supported target.
#[repr(C)]
#[derive(Clone, Copy)]
struct LiteRtLayout {
    flags: u32,
    dimensions: [i32; 8],
    strides: [u32; 8],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct LiteRtRankedTensorType {
    element_type: i32,
    layout: LiteRtLayout,
}

extern "C" {
    fn LiteRtGetStatusString(status: i32) -> *const c_char;
    fn LiteRtGetDefaultLogger() -> *mut c_void;
    fn LiteRtSetMinLoggerSeverity(logger: *mut c_void, min_severity: i8) -> i32;

    fn LiteRtCreateEnvironment(
        num_options: i32,
        options: *const c_void,
        environment: *mut *mut c_void,
    ) -> i32;
    fn LiteRtCreateModelFromFile(filename: *const c_char, model: *mut *mut c_void) -> i32;
    fn LiteRtDestroyModel(model: *mut c_void);
    fn LiteRtGetMainModelSubgraphIndex(
        model: *mut c_void,
        main_subgraph_index: *mut usize,
    ) -> i32;
    fn LiteRtGetModelSubgraph(
        model: *mut c_void,
        subgraph_index: usize,
        subgraph: *mut *mut c_void,
    ) -> i32;
    fn LiteRtGetNumSubgraphInputs(subgraph: *mut c_void, num_inputs: *mut usize) -> i32;
    fn LiteRtGetNumSubgraphOutputs(subgraph: *mut c_void, num_outputs: *mut usize) -> i32;
    fn LiteRtGetSubgraphInput(
        subgraph: *mut c_void,
        input_index: usize,
        input: *mut *mut c_void,
    ) -> i32;
    fn LiteRtGetSubgraphOutput(
        subgraph: *mut c_void,
        output_index: usize,
        output: *mut *mut c_void,
    ) -> i32;
    fn LiteRtGetRankedTensorType(
        tensor: *mut c_void,
        ranked_tensor_type: *mut LiteRtRankedTensorType,
    ) -> i32;

    fn LiteRtCreateOptions(options: *mut *mut c_void) -> i32;
    fn LiteRtDestroyOptions(options: *mut c_void);
    fn LiteRtSetOptionsHardwareAccelerators(
        options: *mut c_void,
        hardware_accelerators: i32,
    ) -> i32;
    fn LiteRtCreateCpuOptions(options: *mut *mut c_void) -> i32;
    fn LiteRtFindCpuOptions(
        opaque_options: *mut c_void,
        cpu_options: *mut *mut c_void,
    ) -> i32;
    fn LiteRtSetCpuOptionsNumThread(options: *mut c_void, num_threads: i32) -> i32;
    fn LiteRtAddOpaqueOptions(options: *mut c_void, opaque_options: *mut c_void) -> i32;

    fn LiteRtCreateCompiledModel(
        environment: *mut c_void,
        model: *mut c_void,
        compilation_options: *mut c_void,
        compiled_model: *mut *mut c_void,
    ) -> i32;
    fn LiteRtDestroyCompiledModel(compiled_model: *mut c_void);
    fn LiteRtGetCompiledModelInputBufferRequirements(
        compiled_model: *mut c_void,
        signature_index: usize,
        input_index: usize,
        buffer_requirements: *mut *mut c_void,
    ) -> i32;
    fn LiteRtGetCompiledModelOutputBufferRequirements(
        compiled_model: *mut c_void,
        signature_index: usize,
        output_index: usize,
        buffer_requirements: *mut *mut c_void,
    ) -> i32;
    fn LiteRtGetTensorBufferRequirementsBufferSize(
        requirements: *mut c_void,
        buffer_size: *mut usize,
    ) -> i32;
    fn LiteRtCreateTensorBufferFromHostMemory(
        tensor_type: *const LiteRtRankedTensorType,
        host_buffer_addr: *mut c_void,
        host_buffer_size: usize,
        deallocator: Option<unsafe extern "C" fn(*mut c_void)>,
        buffer: *mut *mut c_void,
    ) -> i32;
    fn LiteRtDestroyTensorBuffer(buffer: *mut c_void);
    fn LiteRtRunCompiledModel(
        compiled_model: *mut c_void,
        signature_index: usize,
        num_input_buffers: usize,
        input_buffers: *mut *mut c_void,
        num_output_buffers: usize,
        output_buffers: *mut *mut c_void,
    ) -> i32;
}

fn status_text(status: i32) -> String {
    let raw = unsafe { LiteRtGetStatusString(status) };
    if raw.is_null() {
        return format!("status {status}");
    }
    let text = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
    if text.is_empty() {
        format!("status {status}")
    } else {
        format!("status {status}: {text}")
    }
}

fn check(status: i32, what: &str) -> Result<(), String> {
    if status == LITERT_OK {
        Ok(())
    } else {
        Err(format!("LiteRT could not {what} ({})", status_text(status)))
    }
}

/// The one process-wide environment. It has no options and lives for the
/// process lifetime, so every model compiles against the same CPU accelerator.
fn environment() -> Result<*mut c_void, String> {
    static ENV: OnceLock<usize> = OnceLock::new();
    let raw = *ENV.get_or_init(|| {
        // The default logger announces every GPU/NPU probe and model compile;
        // the engine only wants errors, not startup chatter in manager.log.
        let logger = unsafe { LiteRtGetDefaultLogger() };
        if !logger.is_null() {
            unsafe { LiteRtSetMinLoggerSeverity(logger, 3) };
        }
        let mut env: *mut c_void = ptr::null_mut();
        let status = unsafe { LiteRtCreateEnvironment(0, ptr::null(), &mut env) };
        if status == LITERT_OK && !env.is_null() {
            env as usize
        } else {
            0
        }
    });
    if raw == 0 {
        return Err("LiteRT could not create its environment".to_string());
    }
    Ok(raw as *mut c_void)
}

/// A loaded `.tflite` model file.
pub struct TfliteModel {
    raw: *mut c_void,
}

impl TfliteModel {
    /// Load a model from `path`. A missing or unreadable model is a
    /// one-sentence error, never a panic.
    pub fn load(path: &Path) -> Result<Self, String> {
        let text = CString::new(path.to_string_lossy().as_bytes())
            .map_err(|_| "the model path contains a NUL byte".to_string())?;
        let mut raw: *mut c_void = ptr::null_mut();
        let status = unsafe { LiteRtCreateModelFromFile(text.as_ptr(), &mut raw) };
        if status != LITERT_OK || raw.is_null() {
            return Err(format!(
                "could not load the LiteRT model {} ({})",
                path.display(),
                status_text(status)
            ));
        }
        Ok(Self { raw })
    }
}

impl Drop for TfliteModel {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { LiteRtDestroyModel(self.raw) };
        }
    }
}

/// The element count and byte size of one tensor from the model's subgraph.
struct TensorShape {
    dtype: i32,
    dims: Vec<i32>,
    byte_size: usize,
}

fn element_size(dtype: i32) -> usize {
    match dtype {
        TFLITE_INT8 | TFLITE_UINT8 | 6 => 1,
        TFLITE_FLOAT16 | 7 | 17 => 2,
        TFLITE_INT32 | TFLITE_FLOAT32 => 4,
        TFLITE_INT64 | 11 => 8,
        _ => 4,
    }
}

fn shape_of(tensor: *mut c_void) -> Result<TensorShape, String> {
    let mut ranked = LiteRtRankedTensorType {
        element_type: 0,
        layout: LiteRtLayout {
            flags: 0,
            dimensions: [0; 8],
            strides: [0; 8],
        },
    };
    check(
        unsafe { LiteRtGetRankedTensorType(tensor, &mut ranked) },
        "read a tensor type",
    )?;
    let rank = (ranked.layout.flags & 0x7f) as usize;
    if rank == 0 || rank > 8 {
        return Err(format!("LiteRT returned a tensor with rank {rank}"));
    }
    let mut dims = Vec::with_capacity(rank);
    let mut elements: usize = 1;
    for i in 0..rank {
        let dim = ranked.layout.dimensions[i];
        // A dynamic batch (or other dynamic) dimension runs as one.
        let resolved = if dim < 0 { 1 } else { dim as i32 };
        dims.push(resolved);
        elements = elements
            .checked_mul(resolved.max(0) as usize)
            .ok_or_else(|| "the tensor shape overflows the address space".to_string())?;
    }
    let byte_size = elements
        .checked_mul(element_size(ranked.element_type))
        .ok_or_else(|| "the tensor size overflows the address space".to_string())?;
    Ok(TensorShape {
        dtype: ranked.element_type,
        dims,
        byte_size,
    })
}

fn ranked_type(shape: &TensorShape) -> LiteRtRankedTensorType {
    let mut layout = LiteRtLayout {
        flags: shape.dims.len() as u32,
        dimensions: [0; 8],
        strides: [0; 8],
    };
    for (slot, dim) in layout.dimensions.iter_mut().zip(shape.dims.iter()) {
        *slot = *dim;
    }
    LiteRtRankedTensorType {
        element_type: shape.dtype,
        layout,
    }
}

/// One borrowed view over an input or output tensor.
#[derive(Clone, Debug, PartialEq)]
pub struct TfliteTensor {
    dtype: i32,
    dims: Vec<i32>,
    byte_size: usize,
}

impl TfliteTensor {
    /// The tensor's element type code (`TFLITE_FLOAT32`, ...).
    pub fn dtype(&self) -> i32 {
        self.dtype
    }

    /// A readable name for `dtype()`.
    pub fn dtype_name(&self) -> String {
        match self.dtype {
            TFLITE_FLOAT32 => "float32".to_string(),
            TFLITE_INT32 => "int32".to_string(),
            TFLITE_UINT8 => "uint8".to_string(),
            TFLITE_INT64 => "int64".to_string(),
            TFLITE_INT8 => "int8".to_string(),
            TFLITE_FLOAT16 => "float16".to_string(),
            other => format!("type {other}"),
        }
    }

    /// The tensor's shape, with dynamic dimensions resolved to one.
    pub fn dims(&self) -> Vec<i32> {
        self.dims.clone()
    }

    /// The size of one copy in bytes.
    pub fn byte_size(&self) -> usize {
        self.byte_size
    }
}

/// One input or output tensor and its aligned host buffer.
struct TensorSlot {
    info: TfliteTensor,
    buffer: *mut c_void,
    memory: Vec<u8>,
    offset: usize,
}

impl TensorSlot {
    fn aligned_addr(&mut self) -> *mut u8 {
        // The Vec allocation is never reallocated after this, so the aligned
        // pointer stays valid for the slot's lifetime.
        unsafe { self.memory.as_mut_ptr().add(self.offset) }
    }
}

/// The handles that must be released in reverse creation order.
struct Owned {
    model: *mut c_void,
    compiled: *mut c_void,
    buffers: Vec<*mut c_void>,
}

impl Drop for Owned {
    fn drop(&mut self) {
        for buffer in self.buffers.drain(..) {
            if !buffer.is_null() {
                unsafe { LiteRtDestroyTensorBuffer(buffer) };
            }
        }
        if !self.compiled.is_null() {
            unsafe { LiteRtDestroyCompiledModel(self.compiled) };
        }
        if !self.model.is_null() {
            unsafe { LiteRtDestroyModel(self.model) };
        }
    }
}

/// A loaded model and its compiled CPU interpreter.
pub struct TfliteInterpreter {
    _owned: Owned,
    signature_index: usize,
    inputs: Vec<TensorSlot>,
    outputs: Vec<TensorSlot>,
    input_handles: Vec<*mut c_void>,
    output_handles: Vec<*mut c_void>,
}

impl TfliteInterpreter {
    /// Build an interpreter over `model` on the CPU accelerator with `threads`
    /// worker threads (one keeps the always-on face and hand passes cheap).
    pub fn new(model: TfliteModel, threads: i32) -> Result<Self, String> {
        let threads = threads.max(1);
        let env = environment()?;
        let mut owned = Owned {
            model: model.raw,
            compiled: ptr::null_mut(),
            buffers: Vec::new(),
        };
        // The model is owned by `owned` from here on, including error paths.
        let model = std::mem::ManuallyDrop::new(model);

        let mut main_index: usize = 0;
        check(
            unsafe { LiteRtGetMainModelSubgraphIndex(model.raw, &mut main_index) },
            "read the model's main subgraph",
        )?;
        let mut subgraph: *mut c_void = ptr::null_mut();
        check(
            unsafe { LiteRtGetModelSubgraph(model.raw, main_index, &mut subgraph) },
            "read the model's main subgraph",
        )?;

        let mut input_count: usize = 0;
        check(
            unsafe { LiteRtGetNumSubgraphInputs(subgraph, &mut input_count) },
            "count the model inputs",
        )?;
        let mut output_count: usize = 0;
        check(
            unsafe { LiteRtGetNumSubgraphOutputs(subgraph, &mut output_count) },
            "count the model outputs",
        )?;
        let mut input_shapes = Vec::with_capacity(input_count);
        for index in 0..input_count {
            let mut tensor: *mut c_void = ptr::null_mut();
            check(
                unsafe { LiteRtGetSubgraphInput(subgraph, index, &mut tensor) },
                "read an input tensor",
            )?;
            input_shapes.push(shape_of(tensor)?);
        }
        let mut output_shapes = Vec::with_capacity(output_count);
        for index in 0..output_count {
            let mut tensor: *mut c_void = ptr::null_mut();
            check(
                unsafe { LiteRtGetSubgraphOutput(subgraph, index, &mut tensor) },
                "read an output tensor",
            )?;
            output_shapes.push(shape_of(tensor)?);
        }

        let mut options: *mut c_void = ptr::null_mut();
        check(
            unsafe { LiteRtCreateOptions(&mut options) },
            "create the interpreter options",
        )?;
        let configured = (|| -> Result<(), String> {
            check(
                unsafe {
                    LiteRtSetOptionsHardwareAccelerators(options, LITERT_HW_ACCELERATOR_CPU)
                },
                "select the CPU accelerator",
            )?;
            let mut opaque: *mut c_void = ptr::null_mut();
            check(
                unsafe { LiteRtCreateCpuOptions(&mut opaque) },
                "create the CPU options",
            )?;
            let mut cpu: *mut c_void = ptr::null_mut();
            check(
                unsafe { LiteRtFindCpuOptions(opaque, &mut cpu) },
                "read the CPU options",
            )?;
            check(
                unsafe { LiteRtSetCpuOptionsNumThread(cpu, threads) },
                "set the CPU thread count",
            )?;
            check(
                unsafe { LiteRtAddOpaqueOptions(options, opaque) },
                "attach the CPU options",
            )
        })();
        if let Err(error) = configured {
            unsafe { LiteRtDestroyOptions(options) };
            return Err(error);
        }
        let created = unsafe {
            LiteRtCreateCompiledModel(env, model.raw, options, &mut owned.compiled)
        };
        unsafe { LiteRtDestroyOptions(options) };
        check(created, "create the compiled model")?;
        if owned.compiled.is_null() {
            return Err("LiteRT returned an empty compiled model".to_string());
        }

        let mut inputs = Vec::with_capacity(input_shapes.len());
        let mut input_handles = Vec::with_capacity(input_shapes.len());
        for (index, shape) in input_shapes.iter().enumerate() {
            let slot = make_slot(&mut owned, index, shape, true, main_index)?;
            input_handles.push(slot.buffer);
            inputs.push(slot);
        }
        let mut outputs = Vec::with_capacity(output_shapes.len());
        let mut output_handles = Vec::with_capacity(output_shapes.len());
        for (index, shape) in output_shapes.iter().enumerate() {
            let slot = make_slot(&mut owned, index, shape, false, main_index)?;
            output_handles.push(slot.buffer);
            outputs.push(slot);
        }
        Ok(Self {
            _owned: owned,
            signature_index: main_index,
            inputs,
            outputs,
            input_handles,
            output_handles,
        })
    }

    /// Load and compile a model file in one step.
    pub fn from_file(path: &Path, threads: i32) -> Result<Self, String> {
        Self::new(TfliteModel::load(path)?, threads)
    }

    /// How many input tensors the model has.
    pub fn input_count(&self) -> i32 {
        self.inputs.len() as i32
    }

    /// How many output tensors the model has.
    pub fn output_count(&self) -> i32 {
        self.outputs.len() as i32
    }

    /// Borrow input tensor `index`.
    pub fn input(&self, index: i32) -> Result<TfliteTensor, String> {
        self.tensor(&self.inputs, index, "input")
    }

    /// Borrow output tensor `index`.
    pub fn output(&self, index: i32) -> Result<TfliteTensor, String> {
        self.tensor(&self.outputs, index, "output")
    }

    fn tensor(&self, slots: &[TensorSlot], index: i32, what: &str) -> Result<TfliteTensor, String> {
        if index < 0 || index as usize >= slots.len() {
            return Err(format!("{what} tensor {index} is out of range"));
        }
        Ok(slots[index as usize].info.clone())
    }

    /// Run one inference.
    pub fn invoke(&mut self) -> Result<(), String> {
        let status = unsafe {
            LiteRtRunCompiledModel(
                self._owned.compiled,
                self.signature_index,
                self.input_handles.len(),
                self.input_handles.as_mut_ptr(),
                self.output_handles.len(),
                self.output_handles.as_mut_ptr(),
            )
        };
        check(status, "run the model")
    }

    /// Copy one `f32` input tensor.
    pub fn set_input_f32(&mut self, index: i32, data: &[f32]) -> Result<(), String> {
        let slot = self
            .inputs
            .get_mut(index.max(0) as usize)
            .ok_or_else(|| format!("input tensor {index} is out of range"))?;
        if index < 0 {
            return Err(format!("input tensor {index} is out of range"));
        }
        if slot.info.dtype != TFLITE_FLOAT32 {
            return Err(format!(
                "input tensor {index} is {}, not float32",
                slot.info.dtype_name()
            ));
        }
        if data.len() * 4 != slot.info.byte_size {
            return Err(format!(
                "input tensor {index} wants {} values, got {}",
                slot.info.byte_size / 4,
                data.len()
            ));
        }
        let addr = slot.aligned_addr();
        let bytes = unsafe { std::slice::from_raw_parts_mut(addr, data.len() * 4) };
        for (chunk, value) in bytes.chunks_exact_mut(4).zip(data.iter()) {
            chunk.copy_from_slice(&value.to_ne_bytes());
        }
        Ok(())
    }

    /// Read one `f32` output tensor after `invoke`.
    pub fn output_f32(&self, index: i32) -> Result<Vec<f32>, String> {
        if index < 0 || index as usize >= self.outputs.len() {
            return Err(format!("output tensor {index} is out of range"));
        }
        let slot = &self.outputs[index as usize];
        if slot.info.dtype != TFLITE_FLOAT32 {
            return Err(format!(
                "output tensor {index} is {}, not float32",
                slot.info.dtype_name()
            ));
        }
        let addr = unsafe { slot.memory.as_ptr().add(slot.offset) };
        let bytes = unsafe { std::slice::from_raw_parts(addr, slot.info.byte_size) };
        let mut values = Vec::with_capacity(bytes.len() / 4);
        for chunk in bytes.chunks_exact(4) {
            values.push(f32::from_ne_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
        }
        Ok(values)
    }
}

fn make_slot(
    owned: &mut Owned,
    index: usize,
    shape: &TensorShape,
    is_input: bool,
    signature_index: usize,
) -> Result<TensorSlot, String> {
    let mut requirements: *mut c_void = ptr::null_mut();
    let status = if is_input {
        unsafe {
            LiteRtGetCompiledModelInputBufferRequirements(
                owned.compiled,
                signature_index,
                index,
                &mut requirements,
            )
        }
    } else {
        unsafe {
            LiteRtGetCompiledModelOutputBufferRequirements(
                owned.compiled,
                signature_index,
                index,
                &mut requirements,
            )
        }
    };
    let what = if is_input { "input" } else { "output" };
    check(status, &format!("read {what} tensor {index} requirements"))?;
    let mut required: usize = 0;
    check(
        unsafe { LiteRtGetTensorBufferRequirementsBufferSize(requirements, &mut required) },
        &format!("read {what} tensor {index} size"),
    )?;
    let size = required.max(shape.byte_size).max(1);
    let mut memory = vec![0u8; size + HOST_BUFFER_ALIGN];
    let base = memory.as_mut_ptr() as usize;
    let offset = (HOST_BUFFER_ALIGN - (base % HOST_BUFFER_ALIGN)) % HOST_BUFFER_ALIGN;
    let addr = unsafe { memory.as_mut_ptr().add(offset) };
    let tensor_type = ranked_type(shape);
    let mut buffer: *mut c_void = ptr::null_mut();
    check(
        unsafe {
            LiteRtCreateTensorBufferFromHostMemory(
                &tensor_type,
                addr as *mut c_void,
                size,
                None,
                &mut buffer,
            )
        },
        &format!("allocate {what} tensor {index}"),
    )?;
    if buffer.is_null() {
        return Err(format!("LiteRT returned an empty {what} buffer"));
    }
    owned.buffers.push(buffer);
    Ok(TensorSlot {
        info: TfliteTensor {
            dtype: shape.dtype,
            dims: shape.dims.clone(),
            byte_size: shape.byte_size,
        },
        buffer,
        memory,
        offset,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_missing_model_is_a_sentence_not_a_panic() {
        let error = TfliteInterpreter::from_file(Path::new("/nonexistent/model.tflite"), 1)
            .err()
            .expect("a missing model is refused");
        assert!(
            error.contains("model"),
            "the error names the model: {error}"
        );
    }

    #[test]
    fn type_names_are_readable() {
        assert_eq!(TFLITE_FLOAT32, 1);
        assert_eq!(TFLITE_INT8, 9);
    }

    #[test]
    fn the_tensor_type_matches_the_c_layout() {
        // litert_layout.h and litert_model.h (GCC/Clang packing).
        assert_eq!(std::mem::size_of::<LiteRtLayout>(), 68);
        assert_eq!(std::mem::size_of::<LiteRtRankedTensorType>(), 72);
    }
}
