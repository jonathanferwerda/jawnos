//! The TensorFlow Lite C API binding for the optional `vision` feature.
//!
//! Only the small surface the vision worker needs is declared: load a model
//! from a file, create an interpreter with a thread count and an XNNPACK
//! delegate, inspect input/output tensors, copy buffers and invoke. The
//! declarations are hand-written against `tensorflow/lite/core/c/c_api.h` and
//! `tensorflow/lite/delegates/xnnpack/xnnpack_delegate.h` so no header and no
//! crate binding is needed at build time (docs/vision-engine.md).
//!
//! Every pointer returned by the C API is owned by the library. The wrappers
//! delete their objects in reverse creation order: interpreter, then delegate,
//! then model.

#![allow(non_camel_case_types)]

use std::ffi::{c_char, c_void, CStr, CString};
use std::path::Path;
use std::ptr;

/// Opaque model handle.
#[repr(C)]
pub struct TfLiteModel {
    _private: [u8; 0],
}

/// Opaque interpreter handle.
#[repr(C)]
pub struct TfLiteInterpreter {
    _private: [u8; 0],
}

/// Opaque interpreter options handle.
#[repr(C)]
pub struct TfLiteInterpreterOptions {
    _private: [u8; 0],
}

/// Opaque tensor handle.
#[repr(C)]
pub struct TfLiteTensor {
    _private: [u8; 0],
}

/// Opaque XNNPACK delegate handle.
#[repr(C)]
pub struct TfLiteDelegate {
    _private: [u8; 0],
}

/// Opaque delegate pointer accepted by the C API's options function.
type TfLiteOpaqueDelegate = c_void;

/// `TfLiteStatus` values (c_api_types.h).
pub const TFLITE_OK: i32 = 0;

/// `TfLiteType` values used by the vision models (c_api_types.h).
pub const TFLITE_FLOAT32: i32 = 1;
pub const TFLITE_INT32: i32 = 2;
pub const TFLITE_UINT8: i32 = 3;
pub const TFLITE_INT64: i32 = 4;
pub const TFLITE_INT8: i32 = 9;
pub const TFLITE_FLOAT16: i32 = 10;

/// The XNNPACK delegate options struct from `xnnpack_delegate.h`.
#[repr(C)]
struct TfLiteXNNPackDelegateOptions {
    num_threads: i32,
    flags: u32,
    weights_cache: *mut c_void,
    handle_variable_ops: bool,
    experimental_adaptive_avx_optimization: bool,
}

extern "C" {
    fn TfLiteModelCreateFromFile(model_path: *const c_char) -> *mut TfLiteModel;
    fn TfLiteModelDelete(model: *mut TfLiteModel);

    fn TfLiteInterpreterOptionsCreate() -> *mut TfLiteInterpreterOptions;
    fn TfLiteInterpreterOptionsDelete(options: *mut TfLiteInterpreterOptions);
    fn TfLiteInterpreterOptionsSetNumThreads(
        options: *mut TfLiteInterpreterOptions,
        num_threads: i32,
    );
    fn TfLiteInterpreterOptionsAddDelegate(
        options: *mut TfLiteInterpreterOptions,
        delegate: *mut TfLiteOpaqueDelegate,
    );

    fn TfLiteInterpreterCreate(
        model: *const TfLiteModel,
        optional_options: *const TfLiteInterpreterOptions,
    ) -> *mut TfLiteInterpreter;
    fn TfLiteInterpreterDelete(interpreter: *mut TfLiteInterpreter);
    fn TfLiteInterpreterAllocateTensors(interpreter: *mut TfLiteInterpreter) -> i32;
    fn TfLiteInterpreterGetInputTensorCount(interpreter: *const TfLiteInterpreter) -> i32;
    fn TfLiteInterpreterGetInputTensor(
        interpreter: *mut TfLiteInterpreter,
        input_index: i32,
    ) -> *mut TfLiteTensor;
    fn TfLiteInterpreterGetOutputTensorCount(interpreter: *const TfLiteInterpreter) -> i32;
    fn TfLiteInterpreterGetOutputTensor(
        interpreter: *const TfLiteInterpreter,
        output_index: i32,
    ) -> *const TfLiteTensor;
    fn TfLiteInterpreterInvoke(interpreter: *mut TfLiteInterpreter) -> i32;

    fn TfLiteTensorType(tensor: *const TfLiteTensor) -> i32;
    fn TfLiteTensorNumDims(tensor: *const TfLiteTensor) -> i32;
    fn TfLiteTensorDim(tensor: *const TfLiteTensor, dim_index: i32) -> i32;
    fn TfLiteTensorByteSize(tensor: *const TfLiteTensor) -> usize;
    fn TfLiteTensorName(tensor: *const TfLiteTensor) -> *const c_char;
    fn TfLiteTensorCopyFromBuffer(
        tensor: *mut TfLiteTensor,
        input_data: *const c_void,
        input_data_size: usize,
    ) -> i32;
    fn TfLiteTensorCopyToBuffer(
        tensor: *const TfLiteTensor,
        output_data: *mut c_void,
        output_data_size: usize,
    ) -> i32;

    fn TfLiteXNNPackDelegateOptionsDefault() -> TfLiteXNNPackDelegateOptions;
    fn TfLiteXNNPackDelegateCreate(
        options: *const TfLiteXNNPackDelegateOptions,
    ) -> *mut TfLiteDelegate;
    fn TfLiteXNNPackDelegateDelete(delegate: *mut TfLiteDelegate);
}

/// A loaded TensorFlow Lite model file.
pub struct TfliteModel {
    raw: *mut TfLiteModel,
}

impl TfliteModel {
    /// Load a `.tflite` model from `path`. A missing or unreadable model is a
    /// one-sentence error, never a panic.
    pub fn load(path: &Path) -> Result<Self, String> {
        let text = CString::new(path.to_string_lossy().as_bytes())
            .map_err(|_| "the model path contains a NUL byte".to_string())?;
        let raw = unsafe { TfLiteModelCreateFromFile(text.as_ptr()) };
        if raw.is_null() {
            return Err(format!(
                "could not load the TensorFlow Lite model {}",
                path.display()
            ));
        }
        Ok(Self { raw })
    }
}

impl Drop for TfliteModel {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { TfLiteModelDelete(self.raw) };
        }
    }
}

/// A loaded model and its interpreter.
pub struct TfliteInterpreter {
    /// The model must outlive the interpreter, so it stays here and is never
    /// dropped before `Drop` deletes the interpreter.
    _model: TfliteModel,
    raw: *mut TfLiteInterpreter,
    delegate: *mut TfLiteDelegate,
    /// True when an XNNPACK delegate was attached.
    xnnpack: bool,
}

impl TfliteInterpreter {
    /// Build an interpreter over `model` with `threads` CPU threads and the
    /// XNNPACK delegate when the runtime exposes it.
    pub fn new(model: TfliteModel, threads: i32) -> Result<Self, String> {
        let threads = threads.max(1);
        let options = unsafe { TfLiteInterpreterOptionsCreate() };
        if options.is_null() {
            return Err("TensorFlow Lite could not create interpreter options".to_string());
        }
        unsafe { TfLiteInterpreterOptionsSetNumThreads(options, threads) };

        // XNNPACK is the CPU fast path for these small models. A build without
        // the delegate still runs; the interpreter then uses its standard CPU
        // kernels, which is slower but correct.
        let mut delegate: *mut TfLiteDelegate = ptr::null_mut();
        let mut delegate_options = unsafe { TfLiteXNNPackDelegateOptionsDefault() };
        delegate_options.num_threads = threads;
        let created = unsafe { TfLiteXNNPackDelegateCreate(&delegate_options) };
        if !created.is_null() {
            delegate = created;
            unsafe {
                TfLiteInterpreterOptionsAddDelegate(
                    options,
                    delegate as *mut TfLiteOpaqueDelegate,
                )
            };
        }

        let raw = unsafe { TfLiteInterpreterCreate(model.raw, options) };
        unsafe { TfLiteInterpreterOptionsDelete(options) };
        if raw.is_null() {
            if !delegate.is_null() {
                unsafe { TfLiteXNNPackDelegateDelete(delegate) };
            }
            return Err("TensorFlow Lite could not create the interpreter".to_string());
        }
        let allocated = unsafe { TfLiteInterpreterAllocateTensors(raw) };
        if allocated != TFLITE_OK {
            unsafe { TfLiteInterpreterDelete(raw) };
            if !delegate.is_null() {
                unsafe { TfLiteXNNPackDelegateDelete(delegate) };
            }
            return Err(format!(
                "TensorFlow Lite could not allocate its tensors (status {allocated})"
            ));
        }
        let xnnpack = !delegate.is_null();
        Ok(Self {
            _model: model,
            raw,
            delegate,
            xnnpack,
        })
    }

    /// Load and wrap the model file in one step.
    pub fn from_file(path: &Path, threads: i32) -> Result<Self, String> {
        Self::new(TfliteModel::load(path)?, threads)
    }

    /// Whether the XNNPACK delegate was attached.
    pub fn xnnpack(&self) -> bool {
        self.xnnpack
    }

    /// How many input tensors the model has.
    pub fn input_count(&self) -> i32 {
        unsafe { TfLiteInterpreterGetInputTensorCount(self.raw) }
    }

    /// How many output tensors the model has.
    pub fn output_count(&self) -> i32 {
        unsafe { TfLiteInterpreterGetOutputTensorCount(self.raw) }
    }

    /// Borrow input tensor `index`.
    pub fn input(&mut self, index: i32) -> Result<TfliteTensor<'_>, String> {
        if index < 0 || index >= self.input_count() {
            return Err(format!("input tensor {index} is out of range"));
        }
        let raw = unsafe { TfLiteInterpreterGetInputTensor(self.raw, index) };
        if raw.is_null() {
            return Err(format!("input tensor {index} is unavailable"));
        }
        Ok(TfliteTensor {
            raw,
            _borrow: std::marker::PhantomData,
        })
    }

    /// Borrow output tensor `index`.
    pub fn output(&self, index: i32) -> Result<TfliteTensor<'_>, String> {
        if index < 0 || index >= self.output_count() {
            return Err(format!("output tensor {index} is out of range"));
        }
        let raw = unsafe { TfLiteInterpreterGetOutputTensor(self.raw, index) };
        if raw.is_null() {
            return Err(format!("output tensor {index} is unavailable"));
        }
        Ok(TfliteTensor {
            raw,
            _borrow: std::marker::PhantomData,
        })
    }

    /// Run one inference.
    pub fn invoke(&mut self) -> Result<(), String> {
        let status = unsafe { TfLiteInterpreterInvoke(self.raw) };
        if status != TFLITE_OK {
            return Err(format!("TensorFlow Lite inference failed (status {status})"));
        }
        Ok(())
    }

    /// Copy one `f32` input tensor. The tensor must be float32 and match
    /// `data.len()`'s byte size.
    pub fn set_input_f32(&mut self, index: i32, data: &[f32]) -> Result<(), String> {
        let tensor = self.input(index)?;
        if tensor.dtype() != TFLITE_FLOAT32 {
            return Err(format!(
                "input tensor {index} is {}, not float32",
                tensor.dtype_name()
            ));
        }
        let mut bytes = Vec::with_capacity(data.len() * 4);
        for value in data {
            bytes.extend_from_slice(&value.to_ne_bytes());
        }
        tensor.copy_from(&bytes)
    }

    /// Read one `f32` output tensor after `invoke`.
    pub fn output_f32(&self, index: i32) -> Result<Vec<f32>, String> {
        let tensor = self.output(index)?;
        if tensor.dtype() != TFLITE_FLOAT32 {
            return Err(format!(
                "output tensor {index} is {}, not float32",
                tensor.dtype_name()
            ));
        }
        let mut bytes = vec![0u8; tensor.byte_size()];
        tensor.copy_to(&mut bytes)?;
        let mut values = Vec::with_capacity(bytes.len() / 4);
        for chunk in bytes.chunks_exact(4) {
            values.push(f32::from_ne_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
        }
        Ok(values)
    }
}

impl Drop for TfliteInterpreter {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { TfLiteInterpreterDelete(self.raw) };
        }
        if !self.delegate.is_null() {
            unsafe { TfLiteXNNPackDelegateDelete(self.delegate) };
        }
    }
}

/// A borrowed view over one input or output tensor.
pub struct TfliteTensor<'a> {
    raw: *const TfLiteTensor,
    _borrow: std::marker::PhantomData<&'a ()>,
}

impl TfliteTensor<'_> {
    /// The tensor's element type code (`TFLITE_FLOAT32`, ...).
    pub fn dtype(&self) -> i32 {
        unsafe { TfLiteTensorType(self.raw) }
    }

    /// A readable name for `dtype()`.
    pub fn dtype_name(&self) -> String {
        match self.dtype() {
            TFLITE_FLOAT32 => "float32".to_string(),
            TFLITE_INT32 => "int32".to_string(),
            TFLITE_UINT8 => "uint8".to_string(),
            TFLITE_INT64 => "int64".to_string(),
            TFLITE_INT8 => "int8".to_string(),
            TFLITE_FLOAT16 => "float16".to_string(),
            other => format!("type {other}"),
        }
    }

    /// The tensor's shape.
    pub fn dims(&self) -> Vec<i32> {
        let count = unsafe { TfLiteTensorNumDims(self.raw) };
        if count <= 0 {
            return Vec::new();
        }
        (0..count)
            .map(|index| unsafe { TfLiteTensorDim(self.raw, index) })
            .collect()
    }

    /// The size of one copy in bytes.
    pub fn byte_size(&self) -> usize {
        unsafe { TfLiteTensorByteSize(self.raw) }
    }

    /// The tensor's name, when the model supplies one.
    pub fn name(&self) -> String {
        let name = unsafe { TfLiteTensorName(self.raw) };
        if name.is_null() {
            return String::new();
        }
        unsafe { CStr::from_ptr(name) }
            .to_string_lossy()
            .into_owned()
    }

    /// Copy `bytes` into the tensor.
    pub fn copy_from(&self, bytes: &[u8]) -> Result<(), String> {
        if bytes.len() != self.byte_size() {
            return Err(format!(
                "tensor wants {} bytes, got {}",
                self.byte_size(),
                bytes.len()
            ));
        }
        let status = unsafe {
            TfLiteTensorCopyFromBuffer(self.raw as *mut TfLiteTensor, bytes.as_ptr() as *const c_void, bytes.len())
        };
        if status != TFLITE_OK {
            return Err(format!("copy into tensor failed (status {status})"));
        }
        Ok(())
    }

    /// Copy the tensor's bytes out.
    pub fn copy_to(&self, bytes: &mut [u8]) -> Result<(), String> {
        if bytes.len() != self.byte_size() {
            return Err(format!(
                "tensor has {} bytes, buffer is {}",
                self.byte_size(),
                bytes.len()
            ));
        }
        let status = unsafe {
            TfLiteTensorCopyToBuffer(self.raw, bytes.as_mut_ptr() as *mut c_void, bytes.len())
        };
        if status != TFLITE_OK {
            return Err(format!("copy out of tensor failed (status {status})"));
        }
        Ok(())
    }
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
}
