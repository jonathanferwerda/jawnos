//! Android `ANativeWindow` adapter and pixel-format conversion.
//!
//! The language-neutral seam is the same `FrameBuffer` the Wayland host
//! presents: Android locks an `ANativeWindow_Buffer`, copies the RGBA pixels
//! into the window's format/stride and posts it. The pure conversion functions
//! are testable on any host; the FFI wrapper is compiled for Android and its
//! entry point takes the `JNIEnv`/`Surface` jobject pair from JNI.
//!
//! Behind the optional `android` feature; the default build stays dependency
//! free and does not link libandroid.

use crate::pixel::FrameBuffer;

pub const ANDROID_FORMAT_RGBA_8888: i32 = 1;
pub const ANDROID_FORMAT_RGBX_8888: i32 = 2;
pub const ANDROID_FORMAT_RGB_565: i32 = 4;

/// Bytes per pixel for a supported Android buffer format.
pub fn bytes_per_pixel(format: i32) -> Option<usize> {
    match format {
        ANDROID_FORMAT_RGBA_8888 | ANDROID_FORMAT_RGBX_8888 => Some(4),
        ANDROID_FORMAT_RGB_565 => Some(2),
        _ => None,
    }
}

/// Copy a frame into an Android buffer memory layout.
///
/// `stride` is in pixels; rows after the frame are left untouched and pixels
/// outside `width`/`height` are clipped. Returns false for an unsupported
/// format or a buffer too small for the requested geometry.
pub fn write_frame_to_slice(
    frame: &FrameBuffer,
    dst: &mut [u8],
    width: i32,
    height: i32,
    stride: i32,
    format: i32,
) -> bool {
    if width < 0 || height < 0 || stride < width {
        return false;
    }
    let Some(bpp) = bytes_per_pixel(format) else {
        return false;
    };
    let needed = (stride as usize) * (height as usize) * bpp;
    if dst.len() < needed {
        return false;
    }
    let copy_w = frame.width().min(width as u32) as i32;
    let copy_h = frame.height().min(height as u32) as i32;
    for y in 0..copy_h {
        let row = y as usize * stride as usize * bpp;
        for x in 0..copy_w {
            let color = frame.pixel(x, y);
            let offset = row + x as usize * bpp;
            match format {
                ANDROID_FORMAT_RGBA_8888 => {
                    let a = color.a as u32;
                    dst[offset] = ((color.r as u32 * a + 127) / 255) as u8;
                    dst[offset + 1] = ((color.g as u32 * a + 127) / 255) as u8;
                    dst[offset + 2] = ((color.b as u32 * a + 127) / 255) as u8;
                    dst[offset + 3] = color.a;
                }
                ANDROID_FORMAT_RGBX_8888 => {
                    dst[offset] = color.r;
                    dst[offset + 1] = color.g;
                    dst[offset + 2] = color.b;
                    dst[offset + 3] = 255;
                }
                ANDROID_FORMAT_RGB_565 => {
                    let r = (color.r as u16 * 31 + 127) / 255;
                    let g = (color.g as u16 * 63 + 127) / 255;
                    let b = (color.b as u16 * 31 + 127) / 255;
                    let value = (r << 11) | (g << 5) | b;
                    dst[offset] = (value & 0xff) as u8;
                    dst[offset + 1] = (value >> 8) as u8;
                }
                _ => unreachable!(),
            }
        }
    }
    true
}

#[cfg(target_os = "android")]
mod ffi {
    use std::os::raw::c_void;

    /// Opaque `ANativeWindow`; only its pointer crosses this boundary.
    #[repr(C)]
    pub struct ANativeWindow {
        _private: [u8; 0],
    }

    /// `ANativeWindow_Buffer` from `<android/native_window.h>`.
    #[repr(C)]
    pub struct ANativeWindow_Buffer {
        pub width: i32,
        pub height: i32,
        pub stride: i32,
        pub format: i32,
        pub bits: *mut c_void,
        pub reserved: [u32; 6],
    }

    #[link(name = "android")]
    extern "C" {
        pub fn ANativeWindow_fromSurface(
            env: *mut c_void,
            surface: *mut c_void,
        ) -> *mut ANativeWindow;
        pub fn ANativeWindow_acquire(window: *mut ANativeWindow);
        pub fn ANativeWindow_release(window: *mut ANativeWindow);
        pub fn ANativeWindow_getWidth(window: *mut ANativeWindow) -> i32;
        pub fn ANativeWindow_getHeight(window: *mut ANativeWindow) -> i32;
        pub fn ANativeWindow_getFormat(window: *mut ANativeWindow) -> i32;
        pub fn ANativeWindow_setBuffersGeometry(
            window: *mut ANativeWindow,
            width: i32,
            height: i32,
            format: i32,
        ) -> i32;
        pub fn ANativeWindow_lock(
            window: *mut ANativeWindow,
            out_buffer: *mut ANativeWindow_Buffer,
            in_out_dirty_rect: *mut c_void,
        ) -> i32;
        pub fn ANativeWindow_unlockAndPost(window: *mut ANativeWindow) -> i32;
    }
}

#[cfg(target_os = "android")]
mod window {
    use std::os::raw::c_void;

    use super::ffi;
    use super::{
        bytes_per_pixel, write_frame_to_slice, ANDROID_FORMAT_RGBA_8888,
    };
    use crate::host::Host;
    use crate::input::{InputEvent, InputOutcome};
    use crate::pixel::FrameBuffer;
    use crate::protocol::UiAction;

    /// One Android surface (`SurfaceView`/`TextureView`) owned by the engine.
    pub struct AndroidSurface {
        window: *mut ffi::ANativeWindow,
    }

    // The JNI bridge serialises all calls behind a mutex; the surface pointer is
    // only used from the thread that holds it, one call at a time.
    unsafe impl Send for AndroidSurface {}

    impl AndroidSurface {
        /// Adopt a Java `Surface` jobject; JNI supplies `env` and `surface`.
        pub fn from_surface(env: *mut c_void, surface: *mut c_void) -> Option<AndroidSurface> {
            let window = unsafe { ffi::ANativeWindow_fromSurface(env, surface) };
            if window.is_null() {
                None
            } else {
                Some(AndroidSurface { window })
            }
        }

        /// Adopt a window pointer the caller already acquired.
        pub fn from_window(window: *mut c_void) -> Option<AndroidSurface> {
            if window.is_null() {
                None
            } else {
                unsafe { ffi::ANativeWindow_acquire(window as *mut ffi::ANativeWindow) };
                Some(AndroidSurface {
                    window: window as *mut ffi::ANativeWindow,
                })
            }
        }

        pub fn width(&self) -> i32 {
            unsafe { ffi::ANativeWindow_getWidth(self.window) }
        }

        pub fn height(&self) -> i32 {
            unsafe { ffi::ANativeWindow_getHeight(self.window) }
        }

        pub fn format(&self) -> i32 {
            unsafe { ffi::ANativeWindow_getFormat(self.window) }
        }

        /// Set the buffer geometry; 0 on success.
        pub fn resize(&mut self, width: i32, height: i32, format: i32) -> i32 {
            unsafe {
                ffi::ANativeWindow_setBuffersGeometry(self.window, width, height, format)
            }
        }

        /// Lock, copy one frame and post it back to the compositor.
        pub fn present(&mut self, frame: &FrameBuffer) -> Result<(), String> {
            let mut buffer = ffi::ANativeWindow_Buffer {
                width: 0,
                height: 0,
                stride: 0,
                format: 0,
                bits: std::ptr::null_mut(),
                reserved: [0; 6],
            };
            let rc = unsafe {
                ffi::ANativeWindow_lock(self.window, &mut buffer, std::ptr::null_mut())
            };
            if rc != 0 {
                return Err(format!("ANativeWindow_lock failed: {rc}"));
            }
            let ok = if buffer.bits.is_null() {
                false
            } else if let Some(bpp) = bytes_per_pixel(buffer.format) {
                let len = buffer.stride.max(0) as usize
                    * buffer.height.max(0) as usize
                    * bpp;
                let bytes = unsafe {
                    std::slice::from_raw_parts_mut(buffer.bits as *mut u8, len)
                };
                write_frame_to_slice(
                    frame,
                    bytes,
                    buffer.width,
                    buffer.height,
                    buffer.stride,
                    buffer.format,
                )
            } else {
                false
            };
            let post = unsafe { ffi::ANativeWindow_unlockAndPost(self.window) };
            if post != 0 {
                return Err(format!("ANativeWindow_unlockAndPost failed: {post}"));
            }
            if !ok {
                return Err(format!(
                    "unsupported ANativeWindow format {} or buffer size",
                    buffer.format
                ));
            }
            Ok(())
        }
    }

    impl Drop for AndroidSurface {
        fn drop(&mut self) {
            if !self.window.is_null() {
                unsafe { ffi::ANativeWindow_release(self.window) };
                self.window = std::ptr::null_mut();
            }
        }
    }

    /// The runnable Android host: one `Host` presenting to an `ANativeWindow`.
    pub struct AndroidHost {
        surface: AndroidSurface,
        host: Host,
    }

    impl AndroidHost {
        /// Adopt a Java Surface and configure an RGBA_8888 buffer.
        pub fn from_surface(
            env: *mut c_void,
            surface: *mut c_void,
            width: u32,
            height: u32,
        ) -> Option<AndroidHost> {
            let mut surface = AndroidSurface::from_surface(env, surface)?;
            if surface.resize(width as i32, height as i32, ANDROID_FORMAT_RGBA_8888) != 0 {
                return None;
            }
            Some(AndroidHost {
                surface,
                host: Host::new(width, height),
            })
        }

        pub fn host(&self) -> &Host {
            &self.host
        }

        pub fn host_mut(&mut self) -> &mut Host {
            &mut self.host
        }

        pub fn surface(&self) -> &AndroidSurface {
            &self.surface
        }

        /// Resize both the host and the window geometry; false when unchanged.
        pub fn resize(&mut self, width: u32, height: u32) -> bool {
            if !self.host.resize(width, height) {
                return false;
            }
            self.surface.resize(
                width as i32,
                height as i32,
                ANDROID_FORMAT_RGBA_8888,
            ) == 0
        }

        /// Render and post one frame if the scene changed; false when idle.
        pub fn present_if_needed(&mut self) -> Result<bool, String> {
            if !self.host.needs_frame() {
                return Ok(false);
            }
            if self.host.render().is_none() {
                return Ok(false);
            }
            if self.host.frame().width() as i32 != self.surface.width()
                || self.host.frame().height() as i32 != self.surface.height()
            {
                let _ = self.surface.resize(
                    self.host.frame().width() as i32,
                    self.host.frame().height() as i32,
                    ANDROID_FORMAT_RGBA_8888,
                );
            }
            self.surface.present(self.host.frame())?;
            Ok(true)
        }

        /// Feed a JNI touch/key event into the shared host input path.
        pub fn input(&mut self, event: InputEvent) -> InputOutcome {
            self.host.input(event)
        }

        pub fn take_action(&mut self) -> Option<UiAction> {
            self.host.take_action()
        }
    }
}

#[cfg(all(feature = "android", target_os = "android"))]
pub use window::{AndroidHost, AndroidSurface};

#[cfg(test)]
mod tests {
    use super::*;
    use crate::geometry::Rect;
    use crate::pixel::Color;

    #[test]
    fn rgba_format_premultiplies_and_honours_stride() {
        let mut frame = FrameBuffer::new(2, 2);
        frame.fill_rect(Rect::new(0, 0, 2, 2), Color::rgba(255, 0, 0, 128));
        let mut out = vec![0u8; 3 * 2 * 4];
        assert!(write_frame_to_slice(
            &frame,
            &mut out,
            2,
            2,
            3,
            ANDROID_FORMAT_RGBA_8888
        ));
        assert_eq!(&out[0..4], &[128, 0, 0, 128]);
        assert_eq!(&out[4..8], &[128, 0, 0, 128]);
        assert_eq!(&out[8..12], &[0, 0, 0, 0], "stride padding is untouched");
        assert_eq!(&out[12..16], &[128, 0, 0, 128]);
    }

    #[test]
    fn rgbx_and_rgb565_convert_colours() {
        let mut frame = FrameBuffer::new(1, 1);
        frame.fill_rect(Rect::new(0, 0, 1, 1), Color::rgba(255, 0, 0, 200));
        let mut rgbx = [0u8; 4];
        assert!(write_frame_to_slice(
            &frame,
            &mut rgbx,
            1,
            1,
            1,
            ANDROID_FORMAT_RGBX_8888
        ));
        assert_eq!(rgbx, [255, 0, 0, 255]);
        let mut rgb565 = [0u8; 2];
        assert!(write_frame_to_slice(
            &frame,
            &mut rgb565,
            1,
            1,
            1,
            ANDROID_FORMAT_RGB_565
        ));
        assert_eq!(u16::from_le_bytes(rgb565), 0xF800);
    }

    #[test]
    fn clipping_and_invalid_buffers_are_refused() {
        let frame = FrameBuffer::new(4, 4);
        let mut small = [0u8; 4];
        assert!(!write_frame_to_slice(
            &frame,
            &mut small,
            4,
            4,
            4,
            ANDROID_FORMAT_RGBA_8888
        ));
        let mut out = vec![0u8; 32];
        assert!(!write_frame_to_slice(
            &frame,
            &mut out,
            4,
            4,
            2,
            ANDROID_FORMAT_RGBA_8888
        ));
        assert!(!write_frame_to_slice(
            &frame,
            &mut out,
            4,
            4,
            4,
            99
        ));
        assert!(write_frame_to_slice(
            &frame,
            &mut out,
            2,
            2,
            2,
            ANDROID_FORMAT_RGBA_8888
        ));
    }
}
