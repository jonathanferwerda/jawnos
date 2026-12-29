//! Dependency-free image decoding for `jawn-web` (A7).
//!
//! The A7 slice decodes PNG (8-bit grayscale/RGB/palette/gray-alpha/RGBA,
//! non-interlaced) and uncompressed 24/32-bit BMP into the `jawn-ui`
//! `ImageData` pixel buffer, including `data:image/...;base64,...` URLs. The
//! PNG path carries its own stored/fixed/dynamic Huffman inflater and the five
//! PNG row filters, with dimensions and decoded bytes capped so an image bomb
//! cannot allocate unbounded memory. CRC chunks are not used for security;
//! signature, structure, dimensions and zlib/Adler-32 are validated.
//!
//! WebP decodes VP8L lossless images (predictor, cross-colour, subtract-green
//! and colour-indexing transforms, LZ77, colour cache and meta Huffman
//! groups) and VP8 keyframe lossy chunks (intra prediction, inverse DCT/WHT,
//! loop filter, fancy chroma upsampling and libwebp fixed-point YUV-to-RGB);
//! inter frames and VP8X/alpha lossy files are reported as unsupported.

use jawn_ui::{Color, ImageData};

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::canvas::CanvasHub;
use jawn_web_text::html::{Document, Node as HtmlNode};
use jawn_web_net::net::{Credentials, Network, RequestInit, RequestMode};
use jawn_web_core::runtime::{JsError, JsRuntime, JsValue};
use jawn_web_net::storage::CookieJar;

mod vp8;
mod vp8_tables;

/// Largest accepted width or height in pixels.
pub const MAX_IMAGE_DIMENSION: u32 = 8192;
/// Largest accepted decoded pixel count.
pub const MAX_IMAGE_PIXELS: usize = 4_000_000;

const PNG_SIGNATURE: [u8; 8] = [137, 80, 78, 71, 13, 10, 26, 10];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageFormat {
    Png,
    Bmp,
    Gif,
    Jpeg,
    WebP,
}

impl ImageFormat {
    pub fn as_str(self) -> &'static str {
        match self {
            ImageFormat::Png => "png",
            ImageFormat::Bmp => "bmp",
            ImageFormat::Gif => "gif",
            ImageFormat::Jpeg => "jpeg",
            ImageFormat::WebP => "webp",
        }
    }

    pub fn from_mime(mime: &str) -> Option<ImageFormat> {
        let kind = mime.split(';').next().unwrap_or("").trim().to_ascii_lowercase();
        match kind.as_str() {
            "image/png" => Some(ImageFormat::Png),
            "image/bmp" | "image/x-ms-bmp" => Some(ImageFormat::Bmp),
            "image/gif" => Some(ImageFormat::Gif),
            "image/jpeg" | "image/jpg" => Some(ImageFormat::Jpeg),
            "image/webp" => Some(ImageFormat::WebP),
            _ => None,
        }
    }

    pub fn detect(bytes: &[u8]) -> Option<ImageFormat> {
        if bytes.starts_with(&PNG_SIGNATURE) {
            Some(ImageFormat::Png)
        } else if bytes.starts_with(b"BM") {
            Some(ImageFormat::Bmp)
        } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
            Some(ImageFormat::Gif)
        } else if bytes.starts_with(&[0xFF, 0xD8]) {
            Some(ImageFormat::Jpeg)
        } else if bytes.len() >= 12
            && &bytes[0..4] == b"RIFF"
            && &bytes[8..12] == b"WEBP"
        {
            Some(ImageFormat::WebP)
        } else {
            None
        }
    }
}

/// Decode an image from raw bytes, using `mime` when supplied or the magic
/// bytes otherwise.
pub fn decode_image(bytes: &[u8], mime: Option<&str>) -> Result<ImageData, String> {
    let format = match mime {
        Some(mime) => ImageFormat::from_mime(mime)
            .ok_or_else(|| format!("unsupported image MIME type {mime:?}"))?,
        None => ImageFormat::detect(bytes)
            .ok_or_else(|| "unrecognised image format".to_string())?,
    };
    match format {
        ImageFormat::Png => decode_png(bytes),
        ImageFormat::Bmp => decode_bmp(bytes),
        ImageFormat::Gif => decode_gif(bytes),
        ImageFormat::Jpeg => decode_jpeg(bytes),
        ImageFormat::WebP => decode_webp(bytes),
    }
}


/// Decode a `data:image/...;base64,...` (or percent-encoded) image URL.
pub fn decode_data_url(input: &str) -> Result<ImageData, String> {
    let rest = input
        .strip_prefix("data:")
        .ok_or_else(|| "not a data URL".to_string())?;
    let (meta, payload) = rest
        .split_once(',')
        .ok_or_else(|| "data URL has no comma separator".to_string())?;
    let mut parts = meta.split(';');
    let mime = parts.next().unwrap_or("").trim();
    let base64 = parts.any(|part| part.trim().eq_ignore_ascii_case("base64"));
    let bytes = if base64 {
        jawn_web_core::pins::decode_base64(payload)
            .ok_or_else(|| "data URL has invalid base64".to_string())?
    } else {
        jawn_web_net::url_api::percent_decode_component(payload).into_bytes()
    };
    let mime = if mime.is_empty() { None } else { Some(mime) };
    decode_image(&bytes, mime)
}

/// The `Accept` header sent for an image request. The Manager answers an
/// icon-set `.svg` with its lossless WebP sidecar for a client that advertises
/// `image/webp` (lib/JawnOS.pm `negotiate_public_webp`), and this engine decodes
/// bitmaps rather than SVG documents, so an `<img src="/icons/sets/...svg">`
/// paints a real glyph instead of staying blank.
pub const IMAGE_ACCEPT: &str =
    "image/webp,image/png,image/jpeg,image/gif,image/*;q=0.8,*/*;q=0.5";

/// Decode a data URL or fetch a same-origin image URL and decode its body.
/// Shared by `new Image()` and the layout's `<img src>` / CSS `url(...)` cache.
pub fn load_image_source(
    page_url: &str,
    target: &str,
    network: &Network,
    cookies: &CookieJar,
) -> Result<ImageData, String> {
    let target = target.trim();
    if target.is_empty() {
        return Err("empty image URL".to_string());
    }
    if target.starts_with("data:") {
        return decode_data_url(target);
    }
    if target.starts_with("blob:") || target.starts_with("file:") {
        return Err(format!("unsupported image URL scheme: {target}"));
    }
    let mut init = RequestInit::default();
    init.mode = RequestMode::NoCors;
    init.credentials = Credentials::SameOrigin;
    init.headers.insert("accept", IMAGE_ACCEPT);
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0);
    let response = network
        .fetch(page_url, target, &init, cookies, now)
        .map_err(|error| error.to_string())?;
    if !response.is_ok() {
        return Err(format!("image request returned HTTP {}", response.status));
    }
    decode_image(&response.body, response.header("content-type"))
}

/// Per-page decoded image store behind `new Image()` and `ctx.drawImage(Image)`.
#[derive(Clone)]
pub struct ImageHub {
    inner: Arc<Mutex<ImageStore>>,
}

struct ImageStore {
    next_id: u32,
    images: HashMap<u32, ImageData>,
}

impl Default for ImageHub {
    fn default() -> ImageHub {
        ImageHub {
            inner: Arc::new(Mutex::new(ImageStore {
                next_id: 1,
                images: HashMap::new(),
            })),
        }
    }
}

impl ImageHub {
    pub fn new() -> ImageHub {
        ImageHub::default()
    }

    fn lock(&self) -> MutexGuard<'_, ImageStore> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn store(&self, image: ImageData) -> u32 {
        let mut state = self.lock();
        let id = state.next_id.max(1);
        state.next_id = id.wrapping_add(1).max(1);
        state.images.insert(id, image);
        id
    }

    pub fn get(&self, id: u32) -> Option<ImageData> {
        self.lock().images.get(&id).cloned()
    }

    pub fn with_image<R>(&self, id: u32, f: impl FnOnce(&ImageData) -> R) -> Option<R> {
        self.lock().images.get(&id).map(f)
    }

    pub fn remove(&self, id: u32) -> bool {
        self.lock().images.remove(&id).is_some()
    }

    /// Fetch (same-origin path/URL) or decode (data URL) one image, store it
    /// and return `(id, width, height)`.
    pub fn load(
        &self,
        page_url: &str,
        target: &str,
        network: &Network,
        cookies: &CookieJar,
    ) -> Result<(u32, u32, u32), String> {
        let image = load_image_source(page_url, target, network, cookies)?;
        let width = image.width;
        let height = image.height;
        let id = self.store(image);
        Ok((id, width, height))
    }

    /// Install the `__jawn_image_load` / `__jawn_canvas_draw_image` host
    /// functions and the `Image` shim for this page.
    pub fn install_host_functions(
        &self,
        runtime: &mut dyn JsRuntime,
        page_url: &str,
        network: &Network,
        cookies: &CookieJar,
        canvases: Option<&CanvasHub>,
    ) -> Result<(), JsError> {
        let hub = self.clone();
        let page = page_url.to_string();
        let network = network.clone();
        let jar = cookies.clone();
        runtime.define_host_function(
            "__jawn_image_load",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let target = args
                    .first()
                    .and_then(JsValue::as_str)
                    .ok_or_else(|| JsError::new("image src must be a string"))?;
                Ok(JsValue::String(match hub.load(&page, target, &network, &jar) {
                    Ok((id, width, height)) => format!(
                        "{{\"ok\":true,\"id\":{id},\"width\":{width},\"height\":{height}}}"
                    ),
                    Err(error) => format!(
                        "{{\"ok\":false,\"error\":{}}}",
                        json_quote(&error)
                    ),
                }))
            })),
        )?;
        if let Some(canvases) = canvases {
            let hub = self.clone();
            let canvases = canvases.clone();
            runtime.define_host_function(
                "__jawn_canvas_draw_image",
                jawn_web_core::hardening::guard_host(Box::new(move |args| {
                    let dest = u32_arg(args.first(), "canvas drawImage destination")?;
                    let image_id = u32_arg(args.get(1), "canvas drawImage image")?;
                    let sx = i32_arg(args.get(2), "canvas drawImage sx")?;
                    let sy = i32_arg(args.get(3), "canvas drawImage sy")?;
                    let sw = i32_arg(args.get(4), "canvas drawImage sw")?;
                    let sh = i32_arg(args.get(5), "canvas drawImage sh")?;
                    let dx = i32_arg(args.get(6), "canvas drawImage dx")?;
                    let dy = i32_arg(args.get(7), "canvas drawImage dy")?;
                    let dw = i32_arg(args.get(8), "canvas drawImage dw")?;
                    let dh = i32_arg(args.get(9), "canvas drawImage dh")?;
                    match hub.with_image(image_id, |image| {
                        canvases.draw_image_data(dest, image, sx, sy, sw, sh, dx, dy, dw, dh)
                    }) {
                        Some(Ok(())) => Ok(JsValue::Undefined),
                        Some(Err(error)) => Err(error),
                        None => Err(JsError::new(format!("unknown image id {image_id}"))),
                    }
                })),
            )?;
        }
        runtime.eval(IMAGE_SHIM_JS)?;
        Ok(())
    }
}

/// Largest number of distinct `<img src>` values one page render will fetch.
pub const MAX_PAGE_IMAGES: usize = 256;

/// Decoded page images keyed by the raw element `src`/CSS `url(...)` string.
/// `Page` keeps one cache for its lifetime so layout paints a same-origin icon
/// from memory after the first fetch instead of refetching and re-decoding it
/// on every frame. A failed source is remembered as `None`, so a missing icon
/// is requested once rather than on every frame.
#[derive(Clone)]
pub struct ImageCache {
    inner: Arc<Mutex<ImageCacheState>>,
}

/// Retention limits for the per-Page decoded image cache (job 00000592): a
/// long-lived SPA session otherwise accumulates every decoded photo bitmap
/// forever (~1.29GB late PSS). The byte cap holds a generous visible working
/// set (preload runs before every frame, so a smaller cap would refetch and
/// re-decode each frame) while the entry cap bounds tiny icons and `None`
/// failure markers. Eviction only drops the cache's `Arc`; scenes already
/// holding the image keep painting it until the next repaint.
pub const DEFAULT_IMAGE_CACHE_MAX_BYTES: usize = 128 * 1024 * 1024;
pub const DEFAULT_IMAGE_CACHE_MAX_ENTRIES: usize = 512;

struct ImageCacheState {
    entries: HashMap<String, (Option<Arc<ImageData>>, u64)>,
    bytes: usize,
    seq: u64,
    max_bytes: usize,
    max_entries: usize,
}

impl Default for ImageCache {
    fn default() -> ImageCache {
        ImageCache::with_limits(
            DEFAULT_IMAGE_CACHE_MAX_BYTES,
            DEFAULT_IMAGE_CACHE_MAX_ENTRIES,
        )
    }
}

fn image_entry_bytes(image: &Option<Arc<ImageData>>) -> usize {
    image
        .as_ref()
        .map_or(0, |data| data.pixels.capacity() * std::mem::size_of::<jawn_ui::Color>())
}

impl ImageCacheState {
    fn touch(&mut self) -> u64 {
        self.seq += 1;
        self.seq
    }

    fn put(&mut self, key: String, image: Option<Arc<ImageData>>) {
        let bytes = image_entry_bytes(&image);
        let seq = self.touch();
        if let Some((old, _)) = self.entries.insert(key, (image, seq)) {
            self.bytes = self.bytes.saturating_sub(image_entry_bytes(&old));
        }
        self.bytes += bytes;
        self.evict();
    }

    fn evict(&mut self) {
        while self.bytes > self.max_bytes || self.entries.len() > self.max_entries {
            let oldest = self
                .entries
                .iter()
                .min_by_key(|(_, (_, seq))| *seq)
                .map(|(key, _)| key.clone());
            let Some(oldest) = oldest else { break };
            if let Some((old, _)) = self.entries.remove(&oldest) {
                self.bytes = self.bytes.saturating_sub(image_entry_bytes(&old));
            }
        }
    }
}

impl ImageCache {
    pub fn new() -> ImageCache {
        ImageCache::default()
    }

    /// A cache with explicit retention limits (mirrors `HttpCache::with_limits`).
    pub fn with_limits(max_bytes: usize, max_entries: usize) -> ImageCache {
        ImageCache {
            inner: Arc::new(Mutex::new(ImageCacheState {
                entries: HashMap::new(),
                bytes: 0,
                seq: 0,
                max_bytes: max_bytes.max(1),
                max_entries: max_entries.max(1),
            })),
        }
    }

    fn lock(&self) -> MutexGuard<'_, ImageCacheState> {
        self.inner.lock().unwrap_or_else(|poison| poison.into_inner())
    }

    /// Number of retained entries (including remembered failures).
    pub fn len(&self) -> usize {
        self.lock().entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Decoded pixel bytes currently retained.
    pub fn cached_bytes(&self) -> usize {
        self.lock().bytes
    }

    pub fn clear(&self) {
        let mut state = self.lock();
        state.entries.clear();
        state.bytes = 0;
    }

    pub fn get(&self, src: &str) -> Option<Arc<ImageData>> {
        let mut state = self.lock();
        let seq = state.touch();
        match state.entries.get_mut(src.trim()) {
            Some((entry, entry_seq)) => {
                *entry_seq = seq;
                entry.clone()
            }
            None => None,
        }
    }

    pub fn is_known(&self, src: &str) -> bool {
        self.lock().entries.contains_key(src.trim())
    }

    pub fn insert(&self, src: &str, image: Option<ImageData>) -> Option<Arc<ImageData>> {
        let stored = image.map(Arc::new);
        self.lock().put(src.trim().to_string(), stored.clone());
        stored
    }

    /// Resolve one source once: decode a data URL or fetch the same-origin URL
    /// (advertising the WebP sidecar) and remember the result.
    pub fn resolve(
        &self,
        page_url: &str,
        src: &str,
        network: &Network,
        cookies: &CookieJar,
    ) -> Option<Arc<ImageData>> {
        let key = src.trim();
        {
            let mut state = self.lock();
            let seq = state.touch();
            if let Some((entry, entry_seq)) = state.entries.get_mut(key) {
                let hit = entry.clone();
                *entry_seq = seq;
                return hit;
            }
        }
        let stored = load_image_source(page_url, key, network, cookies)
            .ok()
            .map(Arc::new);
        self.lock().put(key.to_string(), stored.clone());
        stored
    }

    /// Fetch and decode every `<img src>` in `document`, bounded so a hostile
    /// page cannot make the renderer issue unbounded requests. Returns how many
    /// sources were newly resolved.
    pub fn preload_document(
        &self,
        page_url: &str,
        document: &Document,
        network: &Network,
        cookies: &CookieJar,
    ) -> usize {
        let mut sources = Vec::new();
        collect_image_sources(&document.children, &mut sources, MAX_PAGE_IMAGES);
        let mut loaded = 0usize;
        for src in sources {
            if self.is_known(&src) {
                continue;
            }
            self.resolve(page_url, &src, network, cookies);
            loaded += 1;
        }
        loaded
    }
}

fn collect_image_sources(nodes: &[HtmlNode], out: &mut Vec<String>, limit: usize) {
    if out.len() >= limit {
        return;
    }
    for node in nodes {
        if let HtmlNode::Element(element) = node {
            if element.tag == "img" {
                if let Some(src) = element.attr("src") {
                    let src = src.trim();
                    if !src.is_empty() && !out.iter().any(|seen| seen == src) {
                        out.push(src.to_string());
                        if out.len() >= limit {
                            return;
                        }
                    }
                }
            }
            collect_image_sources(&element.children, out, limit);
        }
    }
}

fn json_quote(text: &str) -> String {
    let mut out = String::from("\"");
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

fn u32_arg(value: Option<&JsValue>, what: &str) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| number.is_finite() && *number >= 0.0 && *number <= u32::MAX as f64)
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

/// JavaScript `Image` constructor backed by `__jawn_image_load` (data URLs and
/// same-origin paths) and `ctx.drawImage(image)` through `_jawnImageId`.
pub const IMAGE_SHIM_JS: &str = r##"
(function () {
  function fire(target, name) {
    var event = { type: name === 'onload' ? 'load' : 'error', target: target };
    var handler = target[name];
    if (typeof handler === 'function') {
      try { handler.call(target, event); } catch (e) { }
    }
    var key = name === 'onload' ? 'load' : 'error';
    var list = target._listeners && target._listeners[key];
    if (list && list.length) {
      var copy = list.slice();
      for (var i = 0; i < copy.length; i++) {
        try { copy[i].call(target, event); } catch (e) { }
      }
    }
  }
  function later(fn) {
    if (typeof Promise === 'function' && Promise.resolve) {
      Promise.resolve().then(fn);
      return;
    }
    if (typeof queueMicrotask === 'function') { queueMicrotask(fn); return; }
    if (typeof setTimeout === 'function') { setTimeout(fn, 0); return; }
    fn();
  }
  function Image(width, height) {
    if (!(this instanceof Image)) { return new Image(width, height); }
    this._src = '';
    this._jawnImageId = undefined;
    this.naturalWidth = 0;
    this.naturalHeight = 0;
    this.width = Number(width) || 0;
    this.height = Number(height) || 0;
    this.complete = false;
    this.onload = null;
    this.onerror = null;
    this.crossOrigin = null;
    this._listeners = {};
  }
  Object.defineProperty(Image.prototype, 'src', {
    get: function () { return this._src; },
    set: function (value) {
      var text = String(value === undefined || value === null ? '' : value);
      this._src = text;
      this._jawnImageId = undefined;
      this.naturalWidth = 0;
      this.naturalHeight = 0;
      this.width = 0;
      this.height = 0;
      this.complete = false;
      var data = null;
      try {
        data = typeof __jawn_image_load === 'function'
          ? JSON.parse(String(__jawn_image_load(text))) : null;
      } catch (e) { data = null; }
      var self = this;
      if (data && data.ok) {
        this._jawnImageId = Number(data.id);
        this.naturalWidth = Number(data.width) || 0;
        this.naturalHeight = Number(data.height) || 0;
        this.width = this.naturalWidth;
        this.height = this.naturalHeight;
        later(function () {
          self.complete = true;
          fire(self, 'onload');
        });
      } else {
        later(function () {
          self.complete = true;
          fire(self, 'onerror');
        });
      }
    }
  });
  Image.prototype.addEventListener = function (type, listener) {
    if (typeof listener !== 'function') { return; }
    var key = String(type).toLowerCase();
    var list = this._listeners[key] || (this._listeners[key] = []);
    list.push(listener);
  };
  Image.prototype.removeEventListener = function (type, listener) {
    var key = String(type).toLowerCase();
    var list = this._listeners[key];
    if (!list) { return; }
    this._listeners[key] = list.filter(function (item) { return item !== listener; });
  };
  Image.prototype.decode = function () {
    if (typeof Promise === 'function' && Promise.resolve) {
      if (this._jawnImageId !== undefined) { return Promise.resolve(); }
      return Promise.reject(new Error('image not loaded'));
    }
    return undefined;
  };
  function makeBitmap(id, width, height) {
    return {
      width: Number(width) || 0,
      height: Number(height) || 0,
      _jawnImageId: Number(id),
      close: function () { this.width = 0; this.height = 0; this._jawnImageId = undefined; }
    };
  }
  function bitmapFromSource(source) {
    if (source === undefined || source === null) {
      return { ok: false, error: 'createImageBitmap requires an image source' };
    }
    if (typeof source === 'string') {
      if (typeof __jawn_image_load !== 'function') {
        return { ok: false, error: 'image decoding is unavailable' };
      }
      var data = null;
      try { data = JSON.parse(String(__jawn_image_load(source))); } catch (e) { data = null; }
      if (data && data.ok) {
        return { ok: true, id: data.id, width: data.width, height: data.height };
      }
      return { ok: false, error: (data && data.error) ? String(data.error) : 'failed to decode image source' };
    }
    if (typeof source === 'object' && source._jawnImageId !== undefined && source._jawnImageId !== null && !isNaN(Number(source._jawnImageId))) {
      return {
        ok: true,
        id: Number(source._jawnImageId),
        width: Number(source.naturalWidth || source.width) || 0,
        height: Number(source.naturalHeight || source.height) || 0
      };
    }
    return { ok: false, error: 'unsupported createImageBitmap source' };
  }
  function blobDataUrl(blob) {
    if (typeof blob._jawnDataUrl === 'string') { return Promise.resolve(blob._jawnDataUrl); }
    if (typeof blob.dataUrl === 'string') { return Promise.resolve(blob.dataUrl); }
    if (typeof blob.arrayBuffer === 'function' && typeof btoa === 'function' && typeof Uint8Array === 'function') {
      return blob.arrayBuffer().then(function (buffer) {
        var bytes = new Uint8Array(buffer);
        var binary = '';
        for (var i = 0; i < bytes.length; i++) { binary += String.fromCharCode(bytes[i]); }
        return 'data:' + (blob.type || 'application/octet-stream') + ';base64,' + btoa(binary);
      });
    }
    return Promise.reject(new Error('unsupported Blob source for createImageBitmap'));
  }
  globalThis.createImageBitmap = function (source) {
    if (typeof Promise !== 'function' || !Promise.resolve) {
      throw new Error('createImageBitmap requires Promise support');
    }
    return Promise.resolve().then(function () {
      if (source && typeof source === 'object' && typeof source.arrayBuffer === 'function' && source._jawnImageId === undefined) {
        return blobDataUrl(source).then(function (url) {
          var result = bitmapFromSource(url);
          if (!result.ok) { throw new Error(result.error); }
          return makeBitmap(result.id, result.width, result.height);
        });
      }
      var result = bitmapFromSource(source);
      if (!result.ok) { throw new Error(result.error); }
      return makeBitmap(result.id, result.width, result.height);
    });
  };
  globalThis.Image = Image;
  if (globalThis.window) {
    globalThis.window.Image = Image;
    globalThis.window.createImageBitmap = globalThis.createImageBitmap;
  }
})();
"##;

fn validate_dimensions(width: u32, height: u32) -> Result<(), String> {
    if width == 0 || height == 0 {
        return Err("image dimensions must be positive".to_string());
    }
    if width > MAX_IMAGE_DIMENSION || height > MAX_IMAGE_DIMENSION {
        return Err(format!(
            "image {width}x{height} exceeds the {MAX_IMAGE_DIMENSION}px dimension cap"
        ));
    }
    if (width as usize).saturating_mul(height as usize) > MAX_IMAGE_PIXELS {
        return Err(format!(
            "image {width}x{height} exceeds the {MAX_IMAGE_PIXELS}-pixel cap"
        ));
    }
    Ok(())
}

struct Vp8lBits<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Vp8lBits<'a> {
    fn new(data: &'a [u8]) -> Vp8lBits<'a> {
        Vp8lBits { data, pos: 0 }
    }

    fn read(&mut self, count: u32) -> Result<u32, String> {
        if count > 24 {
            return Err("VP8L bit read is too wide".to_string());
        }
        if self.pos + count as usize > self.data.len() * 8 {
            return Err("VP8L bitstream is truncated".to_string());
        }
        let mut value = 0u32;
        for index in 0..count {
            let byte = self.data[self.pos >> 3];
            let bit = (byte >> (self.pos & 7)) & 1;
            value |= (bit as u32) << index;
            self.pos += 1;
        }
        Ok(value)
    }
}

fn reverse_bits(mut code: u32, length: u32) -> u32 {
    let mut out = 0u32;
    for _ in 0..length {
        out = (out << 1) | (code & 1);
        code >>= 1;
    }
    out
}

struct Vp8lHuffman {
    codes: HashMap<(u8, u32), u16>,
    max_length: u8,
    single: Option<u16>,
}

impl Vp8lHuffman {
    fn from_lengths(lengths: &[u8]) -> Result<Vp8lHuffman, String> {
        let mut counts = [0u32; 16];
        let mut max_length = 0u8;
        let mut single = None;
        let mut symbols = 0usize;
        for (symbol, &length) in lengths.iter().enumerate() {
            if length > 15 {
                return Err("VP8L Huffman code is longer than 15 bits".to_string());
            }
            if length > 0 {
                counts[length as usize] += 1;
                max_length = max_length.max(length);
                single = Some(symbol as u16);
                symbols += 1;
            }
        }
        if max_length == 0 {
            return Err("VP8L Huffman tree has no symbols".to_string());
        }
        let single = if symbols == 1 { single } else { None };
        let mut next_code = [0u32; 16];
        let mut code = 0u32;
        for length in 1..=15usize {
            code = (code + counts[length - 1]) << 1;
            next_code[length] = code;
            if code + counts[length] > (1u32 << length) {
                return Err("VP8L Huffman code is oversubscribed".to_string());
            }
        }
        let mut codes = HashMap::new();
        for (symbol, &length) in lengths.iter().enumerate() {
            if length == 0 {
                continue;
            }
            let canonical = next_code[length as usize];
            next_code[length as usize] += 1;
            codes.insert(
                (length, reverse_bits(canonical, length as u32)),
                symbol as u16,
            );
        }
        Ok(Vp8lHuffman {
            codes,
            max_length,
            single,
        })
    }

    fn decode(&self, bits: &mut Vp8lBits<'_>) -> Result<u16, String> {
        if let Some(symbol) = self.single {
            return Ok(symbol);
        }
        let mut code = 0u32;
        for length in 1..=self.max_length {
            let bit = bits.read(1)?;
            code |= bit << (length as u32 - 1);
            if let Some(&symbol) = self.codes.get(&(length, code)) {
                return Ok(symbol);
            }
        }
        Err("VP8L Huffman code is invalid".to_string())
    }
}

fn read_vp8l_huffman(
    bits: &mut Vp8lBits<'_>,
    alphabet_size: usize,
) -> Result<Vp8lHuffman, String> {
    let simple = bits.read(1)?;
    if simple != 0 {
        let num_symbols = bits.read(1)? as usize + 1;
        let first_symbol_len_code = bits.read(1)?;
        let first_bits = if first_symbol_len_code == 0 { 1 } else { 8 };
        let symbol0 = bits.read(first_bits)? as usize;
        if symbol0 >= alphabet_size {
            return Err("VP8L Huffman symbol is out of range".to_string());
        }
        let mut lengths = vec![0u8; alphabet_size];
        lengths[symbol0] = 1;
        if num_symbols == 2 {
            let symbol1 = bits.read(8)? as usize;
            if symbol1 >= alphabet_size {
                return Err("VP8L Huffman symbol is out of range".to_string());
            }
            lengths[symbol1] = 1;
        }
        return Vp8lHuffman::from_lengths(&lengths);
    }
    const ORDER: [usize; 19] = [
        17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
    ];
    let num_codes = bits.read(4)? as usize + 4;
    if num_codes > ORDER.len() {
        return Err("VP8L code-length alphabet is too long".to_string());
    }
    let mut code_lengths = [0u8; 19];
    for index in 0..num_codes {
        code_lengths[ORDER[index]] = bits.read(3)? as u8;
    }
    let length_tree = Vp8lHuffman::from_lengths(&code_lengths)?;
    let mut max_symbols = alphabet_size;
    if bits.read(1)? != 0 {
        let width = bits.read(3)?;
        let extra = bits.read(2 + 2 * width)? as usize;
        max_symbols = extra + 2;
        if max_symbols > alphabet_size {
            return Err("VP8L code-length symbol count overflows the alphabet".to_string());
        }
    }
    let mut lengths = vec![0u8; alphabet_size];
    let mut symbol_index = 0usize;
    let mut previous_non_zero = 8u8;
    while symbol_index < alphabet_size {
        if max_symbols == 0 {
            break;
        }
        max_symbols -= 1;
        let symbol = length_tree.decode(bits)?;
        if symbol < 16 {
            lengths[symbol_index] = symbol as u8;
            symbol_index += 1;
            if symbol != 0 {
                previous_non_zero = symbol as u8;
            }
            continue;
        }
        if symbol > 18 {
            return Err("VP8L code-length symbol is invalid".to_string());
        }
        let group = (symbol - 16) as usize;
        let repeat_bits = [2u32, 3, 7][group];
        let repeat_offsets = [3usize, 3, 11][group];
        let repeat = bits.read(repeat_bits)? as usize + repeat_offsets;
        if symbol_index + repeat > alphabet_size {
            return Err("VP8L code-length repeat overflows the alphabet".to_string());
        }
        let length = if symbol == 16 { previous_non_zero } else { 0 };
        for _ in 0..repeat {
            lengths[symbol_index] = length;
            symbol_index += 1;
        }
    }
    Vp8lHuffman::from_lengths(&lengths)
}

const VP8L_DISTANCE_MAP: [u8; 120] = [
    0x18, 0x07, 0x17, 0x19, 0x28, 0x06, 0x27, 0x29, 0x16, 0x1a, 0x26, 0x2a, 0x38, 0x05,
    0x37, 0x39, 0x15, 0x1b, 0x36, 0x3a, 0x25, 0x2b, 0x48, 0x04, 0x47, 0x49, 0x14, 0x1c,
    0x35, 0x3b, 0x46, 0x4a, 0x24, 0x2c, 0x58, 0x45, 0x4b, 0x34, 0x3c, 0x03, 0x57, 0x59,
    0x13, 0x1d, 0x56, 0x5a, 0x23, 0x2d, 0x44, 0x4c, 0x55, 0x5b, 0x33, 0x3d, 0x68, 0x02,
    0x67, 0x69, 0x12, 0x1e, 0x66, 0x6a, 0x22, 0x2e, 0x54, 0x5c, 0x43, 0x4d, 0x65, 0x6b,
    0x32, 0x3e, 0x78, 0x01, 0x77, 0x79, 0x53, 0x5d, 0x11, 0x1f, 0x64, 0x6c, 0x42, 0x4e,
    0x76, 0x7a, 0x21, 0x2f, 0x75, 0x7b, 0x31, 0x3f, 0x63, 0x6d, 0x52, 0x5e, 0x00, 0x74,
    0x7c, 0x41, 0x4f, 0x10, 0x20, 0x62, 0x6e, 0x30, 0x73, 0x7d, 0x51, 0x5f, 0x40, 0x72,
    0x7e, 0x61, 0x6f, 0x50, 0x71, 0x7f, 0x60, 0x70,
];

struct Vp8lHuffmanGroup {
    green: Vp8lHuffman,
    red: Vp8lHuffman,
    blue: Vp8lHuffman,
    alpha: Vp8lHuffman,
    distance: Vp8lHuffman,
}

enum Vp8lTransform {
    Predictor {
        bits: u32,
        width: usize,
        image: Vec<Color>,
    },
    CrossColor {
        bits: u32,
        width: usize,
        image: Vec<Color>,
    },
    SubtractGreen,
    ColorIndexing {
        bits: u32,
        width: usize,
        palette: Vec<Color>,
    },
}

fn vp8l_tiles(size: usize, bits: u32) -> usize {
    (size + (1usize << bits) - 1) >> bits
}

fn vp8l_lz77_param(bits: &mut Vp8lBits<'_>, symbol: u32) -> Result<u32, String> {
    if symbol < 4 {
        return Ok(symbol + 1);
    }
    let extra_bits = (symbol - 2) >> 1;
    let offset = (2 + (symbol & 1)) << extra_bits;
    let extra = bits.read(extra_bits)?;
    Ok(offset + extra + 1)
}

fn vp8l_distance(width: usize, code: u32) -> usize {
    if code == 0 {
        return 0;
    }
    if code > 120 {
        return (code - 120) as usize;
    }
    let dist_code = VP8L_DISTANCE_MAP[(code - 1) as usize] as isize;
    let y_offset = dist_code >> 4;
    let x_offset = 8 - (dist_code & 0x0f);
    let distance = y_offset * width as isize + x_offset;
    if distance >= 1 {
        distance as usize
    } else {
        1
    }
}

fn vp8l_decode_pixels(
    bits: &mut Vp8lBits<'_>,
    width: usize,
    height: usize,
    top_level: bool,
) -> Result<Vec<Color>, String> {
    let count = width
        .checked_mul(height)
        .ok_or_else(|| "VP8L dimensions overflow".to_string())?;
    if count > MAX_IMAGE_PIXELS {
        return Err("VP8L image is too large".to_string());
    }
    let mut cache_bits = 0u32;
    let mut cache: Vec<Color> = Vec::new();
    if bits.read(1)? != 0 {
        cache_bits = bits.read(4)?;
        if cache_bits < 1 || cache_bits > 11 {
            return Err("VP8L color cache parameters are invalid".to_string());
        }
        cache = vec![Color::TRANSPARENT; 1usize << cache_bits];
    }
    let mut meta_bits = 0u32;
    let mut meta_image: Vec<Color> = Vec::new();
    let mut meta_tiles_w = 0usize;
    let mut group_count = 1usize;
    if top_level && bits.read(1)? != 0 {
        meta_bits = bits.read(3)? + 2;
        meta_tiles_w = vp8l_tiles(width, meta_bits);
        let meta_tiles_h = vp8l_tiles(height, meta_bits);
        meta_image = vp8l_decode_pixels(bits, meta_tiles_w, meta_tiles_h, false)?;
        let mut max_index = 0usize;
        for pixel in &meta_image {
            let index = ((pixel.r as usize) << 8) | pixel.g as usize;
            if index > max_index {
                max_index = index;
            }
        }
        if max_index >= 2600 {
            return Err("VP8L has too many Huffman groups".to_string());
        }
        group_count = max_index + 1;
    }
    let cache_entries = if cache_bits > 0 {
        1usize << cache_bits
    } else {
        0
    };
    let green_alphabet = 256 + 24 + cache_entries;
    let mut groups = Vec::with_capacity(group_count);
    for _ in 0..group_count {
        groups.push(Vp8lHuffmanGroup {
            green: read_vp8l_huffman(bits, green_alphabet)?,
            red: read_vp8l_huffman(bits, 256)?,
            blue: read_vp8l_huffman(bits, 256)?,
            alpha: read_vp8l_huffman(bits, 256)?,
            distance: read_vp8l_huffman(bits, 40)?,
        });
    }
    let mut pixels: Vec<Color> = Vec::with_capacity(count);
    let mut x = 0usize;
    let mut y = 0usize;
    let mut cached = 0usize;
    let cache_shift = if cache_bits > 0 { 32 - cache_bits } else { 32 };
    while pixels.len() < count {
        let group_index = if meta_bits > 0 {
            let tile = meta_image[(y >> meta_bits) * meta_tiles_w + (x >> meta_bits)];
            let index = ((tile.r as usize) << 8) | tile.g as usize;
            if index >= groups.len() {
                return Err("VP8L Huffman group index is out of range".to_string());
            }
            index
        } else {
            0
        };
        let group = &groups[group_index];
        let green = group.green.decode(bits)? as usize;
        if green < 256 {
            let red = group.red.decode(bits)? as u8;
            let blue = group.blue.decode(bits)? as u8;
            let alpha = group.alpha.decode(bits)? as u8;
            pixels.push(Color::rgba(red, green as u8, blue, alpha));
            x += 1;
            if x == width {
                x = 0;
                y += 1;
            }
        } else if green < 256 + 24 {
            let length = vp8l_lz77_param(bits, (green - 256) as u32)? as usize;
            let distance_symbol = group.distance.decode(bits)? as u32;
            let distance_code = vp8l_lz77_param(bits, distance_symbol)?;
            let distance = vp8l_distance(width, distance_code);
            let end = pixels
                .len()
                .checked_add(length)
                .ok_or_else(|| "VP8L LZ77 length overflow".to_string())?;
            if end > count || distance == 0 || distance > pixels.len() {
                return Err("VP8L LZ77 parameters are invalid".to_string());
            }
            for _ in 0..length {
                let source = pixels.len() - distance;
                let pixel = pixels[source];
                pixels.push(pixel);
            }
            x += length;
            while x >= width {
                x -= width;
                y += 1;
            }
        } else {
            if cache_bits == 0 {
                return Err("VP8L color cache code without a cache".to_string());
            }
            for index in cached..pixels.len() {
                let pixel = pixels[index];
                let argb = ((pixel.a as u32) << 24)
                    | ((pixel.r as u32) << 16)
                    | ((pixel.g as u32) << 8)
                    | pixel.b as u32;
                let slot = (argb.wrapping_mul(0x1e35_a7bd) >> cache_shift) as usize;
                cache[slot] = pixel;
            }
            cached = pixels.len();
            let cache_index = green - (256 + 24);
            if cache_index >= cache.len() {
                return Err("VP8L color cache index is out of range".to_string());
            }
            let pixel = cache[cache_index];
            pixels.push(pixel);
            x += 1;
            if x == width {
                x = 0;
                y += 1;
            }
        }
    }
    Ok(pixels)
}

fn color_add(residual: Color, pred: Color) -> Color {
    Color::rgba(
        residual.r.wrapping_add(pred.r),
        residual.g.wrapping_add(pred.g),
        residual.b.wrapping_add(pred.b),
        residual.a.wrapping_add(pred.a),
    )
}

fn color_avg2(a: Color, b: Color) -> Color {
    Color::rgba(
        ((a.r as u32 + b.r as u32) / 2) as u8,
        ((a.g as u32 + b.g as u32) / 2) as u8,
        ((a.b as u32 + b.b as u32) / 2) as u8,
        ((a.a as u32 + b.a as u32) / 2) as u8,
    )
}

fn clamp_channel(value: i32) -> u8 {
    if value < 0 {
        0
    } else if value > 255 {
        255
    } else {
        value as u8
    }
}

fn clamp_add_subtract_full(a: u8, b: u8, c: u8) -> u8 {
    clamp_channel(a as i32 + b as i32 - c as i32)
}

fn clamp_add_subtract_half(a: u8, b: u8) -> u8 {
    let ai = a as i32;
    clamp_channel(ai + (ai - b as i32) / 2)
}

fn select_predictor(l: Color, t: Color, tl: Color) -> Color {
    let distance = |a: u8, b: u8| (a as i32 - b as i32).abs();
    let tl_to_t = distance(tl.r, t.r)
        + distance(tl.g, t.g)
        + distance(tl.b, t.b)
        + distance(tl.a, t.a);
    let tl_to_l = distance(tl.r, l.r)
        + distance(tl.g, l.g)
        + distance(tl.b, l.b)
        + distance(tl.a, l.a);
    if tl_to_t < tl_to_l {
        l
    } else {
        t
    }
}

fn predictor_value(mode: u8, l: Color, t: Color, tl: Color, tr: Color) -> Color {
    match mode {
        0 => Color::rgba(0, 0, 0, 255),
        1 => l,
        2 => t,
        3 => tr,
        4 => tl,
        5 => color_avg2(color_avg2(l, tr), t),
        6 => color_avg2(l, tl),
        7 => color_avg2(l, t),
        8 => color_avg2(tl, t),
        9 => color_avg2(t, tr),
        10 => color_avg2(color_avg2(l, tl), color_avg2(t, tr)),
        11 => select_predictor(l, t, tl),
        12 => Color::rgba(
            clamp_add_subtract_full(l.r, t.r, tl.r),
            clamp_add_subtract_full(l.g, t.g, tl.g),
            clamp_add_subtract_full(l.b, t.b, tl.b),
            clamp_add_subtract_full(l.a, t.a, tl.a),
        ),
        13 => {
            let average = color_avg2(l, t);
            Color::rgba(
                clamp_add_subtract_half(average.r, tl.r),
                clamp_add_subtract_half(average.g, tl.g),
                clamp_add_subtract_half(average.b, tl.b),
                clamp_add_subtract_half(average.a, tl.a),
            )
        }
        _ => Color::rgba(0, 0, 0, 0),
    }
}

fn vp8l_inverse_predictor(
    pixels: &mut [Color],
    width: usize,
    height: usize,
    tile_bits: u32,
    image: &[Color],
) -> Result<(), String> {
    if pixels.len() != width * height {
        return Err("VP8L predictor image size is invalid".to_string());
    }
    if width == 0 || height == 0 {
        return Ok(());
    }
    pixels[0].a = pixels[0].a.wrapping_add(0xff);
    for x in 1..width {
        let left = pixels[x - 1];
        pixels[x] = color_add(pixels[x], left);
    }
    let tiles_per_row = vp8l_tiles(width, tile_bits);
    for y in 1..height {
        let row = y * width;
        let top_row = (y - 1) * width;
        pixels[row] = color_add(pixels[row], pixels[top_row]);
        let tile_row = (y >> tile_bits) * tiles_per_row;
        for x in 1..width {
            let tile = image
                .get(tile_row + (x >> tile_bits))
                .ok_or_else(|| "VP8L predictor image is too small".to_string())?;
            let mode = tile.g & 0x0f;
            let l = pixels[row + x - 1];
            let t = pixels[top_row + x];
            let tl = pixels[top_row + x - 1];
            let tr = if x + 1 < width {
                pixels[top_row + x + 1]
            } else {
                pixels[row]
            };
            let prediction = predictor_value(mode, l, t, tl, tr);
            pixels[row + x] = color_add(pixels[row + x], prediction);
        }
    }
    Ok(())
}

fn vp8l_color_delta(transform: i32, channel: u8) -> i32 {
    (transform * (channel as i8 as i32)) >> 5
}

fn vp8l_inverse_cross_color(
    pixels: &mut [Color],
    width: usize,
    height: usize,
    tile_bits: u32,
    image: &[Color],
) -> Result<(), String> {
    if pixels.len() != width * height {
        return Err("VP8L colour transform image size is invalid".to_string());
    }
    let tiles_per_row = vp8l_tiles(width, tile_bits);
    for y in 0..height {
        let tile_row = (y >> tile_bits) * tiles_per_row;
        for x in 0..width {
            let tile = image
                .get(tile_row + (x >> tile_bits))
                .ok_or_else(|| "VP8L colour transform image is too small".to_string())?;
            let red_to_blue = tile.r as i8 as i32;
            let green_to_blue = tile.g as i8 as i32;
            let green_to_red = tile.b as i8 as i32;
            let pixel = &mut pixels[y * width + x];
            let green = pixel.g;
            let red = (pixel.r as i32 + vp8l_color_delta(green_to_red, green)) as u8;
            pixel.r = red;
            let blue = (pixel.b as i32
                + vp8l_color_delta(green_to_blue, green)
                + vp8l_color_delta(red_to_blue, red)) as u8;
            pixel.b = blue;
        }
    }
    Ok(())
}

fn vp8l_inverse_subtract_green(pixels: &mut [Color]) {
    for pixel in pixels.iter_mut() {
        let green = pixel.g;
        pixel.r = pixel.r.wrapping_add(green);
        pixel.b = pixel.b.wrapping_add(green);
    }
}

fn vp8l_inverse_color_indexing(
    pixels: Vec<Color>,
    width: usize,
    height: usize,
    width_bits: u32,
    palette: &[Color],
) -> Result<Vec<Color>, String> {
    if width_bits == 0 {
        let mut out = pixels;
        for pixel in out.iter_mut() {
            let index = pixel.g as usize;
            *pixel = palette.get(index).copied().unwrap_or(Color::TRANSPARENT);
        }
        return Ok(out);
    }
    let input_width = vp8l_tiles(width, width_bits);
    if pixels.len() != input_width * height {
        return Err("VP8L palette image size is invalid".to_string());
    }
    let value_mask: u32 = match width_bits {
        1 => 0x0f,
        2 => 0x03,
        3 => 0x01,
        _ => return Err("VP8L palette width bits are invalid".to_string()),
    };
    let x_mask: usize = (1usize << width_bits) - 1;
    let bits_per_pixel = 8u32 >> width_bits;
    let mut out = Vec::with_capacity(width * height);
    for y in 0..height {
        let mut value = 0u32;
        for x in 0..width {
            if x & x_mask == 0 {
                value = pixels[y * input_width + (x >> width_bits)].g as u32;
            }
            let index = (value & value_mask) as usize;
            out.push(palette.get(index).copied().unwrap_or(Color::TRANSPARENT));
            value >>= bits_per_pixel;
        }
    }
    Ok(out)
}

fn decode_vp8l(data: &[u8]) -> Result<ImageData, String> {
    let mut bits = Vp8lBits::new(data);
    if bits.read(8)? != 0x2f {
        return Err("invalid VP8L signature".to_string());
    }
    let width = bits.read(14)? as usize + 1;
    let height = bits.read(14)? as usize + 1;
    let _alpha = bits.read(1)?;
    let version = bits.read(3)?;
    if version != 0 {
        return Err("unsupported VP8L version".to_string());
    }
    validate_dimensions(width as u32, height as u32)?;
    let mut current_width = width;
    let mut transforms: Vec<Vp8lTransform> = Vec::new();
    let mut seen = [false; 4];
    loop {
        if bits.read(1)? == 0 {
            break;
        }
        let transform_type = bits.read(2)? as usize;
        if seen[transform_type] {
            return Err("VP8L repeated transform".to_string());
        }
        seen[transform_type] = true;
        match transform_type {
            0 | 1 => {
                let tile_bits = bits.read(3)? + 2;
                let tiles_w = vp8l_tiles(current_width, tile_bits);
                let tiles_h = vp8l_tiles(height, tile_bits);
                let image = vp8l_decode_pixels(&mut bits, tiles_w, tiles_h, false)?;
                if transform_type == 0 {
                    transforms.push(Vp8lTransform::Predictor {
                        bits: tile_bits,
                        width: current_width,
                        image,
                    });
                } else {
                    transforms.push(Vp8lTransform::CrossColor {
                        bits: tile_bits,
                        width: current_width,
                        image,
                    });
                }
            }
            2 => transforms.push(Vp8lTransform::SubtractGreen),
            3 => {
                let color_count = bits.read(8)? as usize + 1;
                let width_bits = if color_count <= 2 {
                    3
                } else if color_count <= 4 {
                    2
                } else if color_count <= 16 {
                    1
                } else {
                    0
                };
                let old_width = current_width;
                current_width = vp8l_tiles(current_width, width_bits);
                let mut palette = vp8l_decode_pixels(&mut bits, color_count, 1, false)?;
                for index in 1..palette.len() {
                    let previous = palette[index - 1];
                    let entry = palette[index];
                    palette[index] = Color::rgba(
                        entry.r.wrapping_add(previous.r),
                        entry.g.wrapping_add(previous.g),
                        entry.b.wrapping_add(previous.b),
                        entry.a.wrapping_add(previous.a),
                    );
                }
                palette.resize(256, Color::TRANSPARENT);
                transforms.push(Vp8lTransform::ColorIndexing {
                    bits: width_bits,
                    width: old_width,
                    palette,
                });
            }
            _ => return Err("VP8L transform is invalid".to_string()),
        }
    }
    let mut pixels = vp8l_decode_pixels(&mut bits, current_width, height, true)?;
    for transform in transforms.iter().rev() {
        match transform {
            Vp8lTransform::Predictor {
                bits: tile_bits,
                width: transform_width,
                image,
            } => {
                vp8l_inverse_predictor(&mut pixels, *transform_width, height, *tile_bits, image)?;
                current_width = *transform_width;
            }
            Vp8lTransform::CrossColor {
                bits: tile_bits,
                width: transform_width,
                image,
            } => {
                vp8l_inverse_cross_color(&mut pixels, *transform_width, height, *tile_bits, image)?;
                current_width = *transform_width;
            }
            Vp8lTransform::SubtractGreen => vp8l_inverse_subtract_green(&mut pixels),
            Vp8lTransform::ColorIndexing {
                bits: width_bits,
                width: transform_width,
                palette,
            } => {
                pixels = vp8l_inverse_color_indexing(
                    pixels,
                    *transform_width,
                    height,
                    *width_bits,
                    palette,
                )?;
                current_width = *transform_width;
            }
        }
    }
    if pixels.len() != width * height || current_width != width {
        return Err("VP8L decoded image size is invalid".to_string());
    }
    Ok(ImageData {
        width: width as u32,
        height: height as u32,
        pixels,
    })
}

fn decode_webp(bytes: &[u8]) -> Result<ImageData, String> {
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WEBP" {
        return Err("invalid WebP header".to_string());
    }
    let mut offset = 12usize;
    let mut lossy: Option<&[u8]> = None;
    while offset + 8 <= bytes.len() {
        let tag = &bytes[offset..offset + 4];
        let size = u32::from_le_bytes([
            bytes[offset + 4],
            bytes[offset + 5],
            bytes[offset + 6],
            bytes[offset + 7],
        ]) as usize;
        let start = offset + 8;
        let end = start
            .checked_add(size)
            .ok_or_else(|| "WebP chunk size overflows".to_string())?;
        if end > bytes.len() {
            return Err("WebP chunk is truncated".to_string());
        }
        if tag == b"VP8L" {
            return decode_vp8l(&bytes[start..end]);
        }
        if tag == b"VP8 " {
            lossy = Some(&bytes[start..end]);
        }
        offset = end + (size & 1);
    }
    if let Some(data) = lossy {
        return vp8::decode_vp8(data);
    }
    Err("WebP has no VP8L image chunk".to_string())
}

fn decode_png(bytes: &[u8]) -> Result<ImageData, String> {
    if !bytes.starts_with(&PNG_SIGNATURE) {
        return Err("invalid PNG signature".to_string());
    }
    let mut offset = PNG_SIGNATURE.len();
    let mut header: Option<PngHeader> = None;
    let mut palette: Vec<[u8; 3]> = Vec::new();
    let mut transparency: Vec<u8> = Vec::new();
    let mut idat: Vec<u8> = Vec::new();
    let mut saw_end = false;
    while offset + 12 <= bytes.len() {
        let length = u32::from_be_bytes([
            bytes[offset],
            bytes[offset + 1],
            bytes[offset + 2],
            bytes[offset + 3],
        ]) as usize;
        let kind = &bytes[offset + 4..offset + 8];
        let data_start = offset + 8;
        let data_end = data_start
            .checked_add(length)
            .ok_or_else(|| "PNG chunk length overflows".to_string())?;
        let next = data_end
            .checked_add(4)
            .ok_or_else(|| "PNG chunk length overflows".to_string())?;
        if next > bytes.len() {
            return Err("PNG chunk runs past the end of the file".to_string());
        }
        let data = &bytes[data_start..data_end];
        match kind {
            b"IHDR" => {
                if data.len() != 13 {
                    return Err("PNG IHDR has the wrong length".to_string());
                }
                let width = u32::from_be_bytes([data[0], data[1], data[2], data[3]]);
                let height = u32::from_be_bytes([data[4], data[5], data[6], data[7]]);
                validate_dimensions(width, height)?;
                let bit_depth = data[8];
                let color_type = data[9];
                let compression = data[10];
                let filter = data[11];
                let interlace = data[12];
                if bit_depth != 8 {
                    return Err(format!("PNG bit depth {bit_depth} is not supported"));
                }
                if compression != 0 || filter != 0 || interlace != 0 {
                    return Err(
                        "only non-interlaced PNG with standard compression/filter is supported"
                            .to_string(),
                    );
                }
                let channels = match color_type {
                    0 => 1,
                    2 => 3,
                    3 => 1,
                    4 => 2,
                    6 => 4,
                    other => return Err(format!("unsupported PNG colour type {other}")),
                };
                header = Some(PngHeader {
                    width,
                    height,
                    color_type,
                    channels,
                });
            }
            b"PLTE" => {
                if data.len() % 3 != 0 || data.is_empty() || data.len() > 256 * 3 {
                    return Err("PNG palette has an invalid length".to_string());
                }
                palette = data
                    .chunks_exact(3)
                    .map(|chunk| [chunk[0], chunk[1], chunk[2]])
                    .collect();
            }
            b"tRNS" => {
                transparency = data.to_vec();
            }
            b"IDAT" => {
                idat.extend_from_slice(data);
            }
            b"IEND" => {
                saw_end = true;
                break;
            }
            _ => {}
        }
        offset = next;
    }
    if !saw_end {
        return Err("PNG has no IEND chunk".to_string());
    }
    let header = header.ok_or_else(|| "PNG has no IHDR chunk".to_string())?;
    if header.color_type == 3 && palette.is_empty() {
        return Err("indexed PNG has no PLTE palette".to_string());
    }
    if idat.is_empty() {
        return Err("PNG has no IDAT image data".to_string());
    }
    let stride = header.width as usize * header.channels;
    let expected = (stride + 1) * header.height as usize;
    let filtered = inflate_zlib(&idat, expected)
        .map_err(|error| format!("{error} (idat {} bytes, expected {expected}, {}x{} channels {})", idat.len(), header.width, header.height, header.channels))?;
    if filtered.len() < expected {
        return Err(format!(
            "PNG image data has {} byte(s), expected at least {expected}",
            filtered.len()
        ));
    }
    let raw = unfilter_png(&filtered, header.width as usize, header.height as usize, header.channels)?;
    let mut pixels = Vec::with_capacity(header.width as usize * header.height as usize);
    for y in 0..header.height as usize {
        for x in 0..header.width as usize {
            let row = y * stride;
            let pixel = x * header.channels;
            let color = match header.color_type {
                0 => {
                    let gray = raw[row + pixel];
                    let alpha = if transparency.len() == 2
                        && u16::from_be_bytes([transparency[0], transparency[1]]) == gray as u16
                    {
                        0
                    } else {
                        255
                    };
                    Color::rgba(gray, gray, gray, alpha)
                }
                2 => {
                    let r = raw[row + pixel];
                    let g = raw[row + pixel + 1];
                    let b = raw[row + pixel + 2];
                    let alpha = if transparency.len() == 6
                        && transparency[0] == 0
                        && transparency[1] == r
                        && transparency[2] == 0
                        && transparency[3] == g
                        && transparency[4] == 0
                        && transparency[5] == b
                    {
                        0
                    } else {
                        255
                    };
                    Color::rgba(r, g, b, alpha)
                }
                3 => {
                    let index = raw[row + pixel] as usize;
                    let rgb = palette
                        .get(index)
                        .ok_or_else(|| format!("PNG palette index {index} is out of range"))?;
                    let alpha = transparency.get(index).copied().unwrap_or(255);
                    Color::rgba(rgb[0], rgb[1], rgb[2], alpha)
                }
                4 => {
                    let gray = raw[row + pixel];
                    let alpha = raw[row + pixel + 1];
                    Color::rgba(gray, gray, gray, alpha)
                }
                6 => Color::rgba(
                    raw[row + pixel],
                    raw[row + pixel + 1],
                    raw[row + pixel + 2],
                    raw[row + pixel + 3],
                ),
                _ => unreachable!("validated colour type"),
            };
            pixels.push(color);
        }
    }
    Ok(ImageData {
        width: header.width,
        height: header.height,
        pixels,
    })
}

struct PngHeader {
    width: u32,
    height: u32,
    color_type: u8,
    channels: usize,
}

fn unfilter_png(
    filtered: &[u8],
    width: usize,
    height: usize,
    channels: usize,
) -> Result<Vec<u8>, String> {
    let stride = width * channels;
    let mut raw = vec![0u8; stride * height];
    for row in 0..height {
        let start = row * (stride + 1);
        let filter = filtered[start];
        for x in 0..stride {
            let value = filtered[start + 1 + x];
            let left = if x >= channels {
                raw[row * stride + x - channels]
            } else {
                0
            };
            let above = if row > 0 {
                raw[(row - 1) * stride + x]
            } else {
                0
            };
            let upper_left = if row > 0 && x >= channels {
                raw[(row - 1) * stride + x - channels]
            } else {
                0
            };
            let predictor = match filter {
                0 => 0,
                1 => left,
                2 => above,
                3 => ((left as u16 + above as u16) / 2) as u8,
                4 => paeth(left, above, upper_left),
                other => return Err(format!("PNG row filter {other} is unknown")),
            };
            raw[row * stride + x] = value.wrapping_add(predictor);
        }
    }
    Ok(raw)
}

fn paeth(a: u8, b: u8, c: u8) -> u8 {
    let p = a as i32 + b as i32 - c as i32;
    let pa = (p - a as i32).abs();
    let pb = (p - b as i32).abs();
    let pc = (p - c as i32).abs();
    if pa <= pb && pa <= pc {
        a
    } else if pb <= pc {
        b
    } else {
        c
    }
}

fn decode_bmp(bytes: &[u8]) -> Result<ImageData, String> {
    if bytes.len() < 54 || &bytes[0..2] != b"BM" {
        return Err("invalid BMP header".to_string());
    }
    let data_offset = u32::from_le_bytes([bytes[10], bytes[11], bytes[12], bytes[13]]) as usize;
    let dib_size = u32::from_le_bytes([bytes[14], bytes[15], bytes[16], bytes[17]]) as usize;
    if dib_size < 40 || bytes.len() < 14 + dib_size {
        return Err("unsupported BMP DIB header".to_string());
    }
    let width = i32::from_le_bytes([bytes[18], bytes[19], bytes[20], bytes[21]]);
    let raw_height = i32::from_le_bytes([bytes[22], bytes[23], bytes[24], bytes[25]]);
    let planes = u16::from_le_bytes([bytes[26], bytes[27]]);
    let bpp = u16::from_le_bytes([bytes[28], bytes[29]]);
    let compression = u32::from_le_bytes([bytes[30], bytes[31], bytes[32], bytes[33]]);
    if width <= 0 || raw_height == 0 {
        return Err("BMP dimensions are invalid".to_string());
    }
    if planes != 1 {
        return Err("BMP planes must be 1".to_string());
    }
    if bpp != 24 && bpp != 32 {
        return Err(format!("BMP bit depth {bpp} is not supported"));
    }
    if compression != 0 {
        return Err(format!("BMP compression {compression} is not supported"));
    }
    let top_down = raw_height < 0;
    let height = raw_height.unsigned_abs();
    let width = width as u32;
    validate_dimensions(width, height)?;
    let bytes_per_pixel = (bpp / 8) as usize;
    let stride = ((width as usize * bpp as usize + 31) / 32) * 4;
    let required = data_offset
        .checked_add(stride.saturating_mul(height as usize))
        .ok_or_else(|| "BMP pixel data length overflows".to_string())?;
    if data_offset < 14 + dib_size || bytes.len() < required {
        return Err("BMP pixel data is truncated".to_string());
    }
    let mut pixels = Vec::with_capacity(width as usize * height as usize);
    for y in 0..height as usize {
        let source_row = if top_down { y } else { height as usize - 1 - y };
        let row = data_offset + source_row * stride;
        for x in 0..width as usize {
            let base = row + x * bytes_per_pixel;
            let b = bytes[base];
            let g = bytes[base + 1];
            let r = bytes[base + 2];
            let a = if bytes_per_pixel == 4 {
                let alpha = bytes[base + 3];
                if alpha == 0 { 255 } else { alpha }
            } else {
                255
            };
            pixels.push(Color::rgba(r, g, b, a));
        }
    }
    Ok(ImageData {
        width,
        height,
        pixels,
    })
}

const JPEG_ZIGZAG: [usize; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48,
    41, 34, 27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15,
    23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

struct JpegHuffman {
    min_code: [i32; 17],
    max_code: [i32; 17],
    val_ptr: [i32; 17],
    symbols: Vec<u8>,
}

impl JpegHuffman {
    fn build(counts: [u8; 16], symbols: Vec<u8>) -> Result<JpegHuffman, String> {
        let total: usize = counts.iter().map(|count| *count as usize).sum();
        if total == 0 || total != symbols.len() {
            return Err("JPEG Huffman table counts do not match its symbols".to_string());
        }
        let mut min_code = [0i32; 17];
        let mut max_code = [-1i32; 17];
        let mut val_ptr = [0i32; 17];
        let mut code = 0i32;
        let mut index = 0usize;
        for length in 1..=16usize {
            val_ptr[length] = index as i32;
            min_code[length] = code;
            let count = counts[length - 1] as i32;
            if code + count > (1 << length) {
                return Err("JPEG Huffman table is oversubscribed".to_string());
            }
            code += count;
            max_code[length] = code - 1;
            index += count as usize;
            code <<= 1;
        }
        Ok(JpegHuffman {
            min_code,
            max_code,
            val_ptr,
            symbols,
        })
    }

    fn decode(&self, reader: &mut JpegBitReader<'_>) -> Result<u8, String> {
        let mut code = 0i32;
        for length in 1..=16usize {
            code = (code << 1) | reader.read_bit()? as i32;
            if self.max_code[length] >= 0
                && code >= self.min_code[length]
                && code <= self.max_code[length]
            {
                let index = self.val_ptr[length] + (code - self.min_code[length]);
                return self
                    .symbols
                    .get(index as usize)
                    .copied()
                    .ok_or_else(|| "JPEG Huffman symbol index is out of range".to_string());
            }
        }
        Err("invalid JPEG Huffman code".to_string())
    }
}

struct JpegBitReader<'a> {
    bytes: &'a [u8],
    pos: usize,
    current: u8,
    bits_left: u8,
}

impl<'a> JpegBitReader<'a> {
    fn new(bytes: &'a [u8], pos: usize) -> JpegBitReader<'a> {
        JpegBitReader {
            bytes,
            pos,
            current: 0,
            bits_left: 0,
        }
    }

    fn read_byte(&mut self) -> Result<u8, String> {
        if self.pos >= self.bytes.len() {
            return Err("JPEG entropy data is truncated".to_string());
        }
        let byte = self.bytes[self.pos];
        self.pos += 1;
        if byte != 0xFF {
            return Ok(byte);
        }
        while self.pos < self.bytes.len() && self.bytes[self.pos] == 0xFF {
            self.pos += 1;
        }
        if self.pos >= self.bytes.len() {
            return Err("JPEG entropy data ends on an escape byte".to_string());
        }
        let next = self.bytes[self.pos];
        self.pos += 1;
        if next == 0x00 {
            Ok(0xFF)
        } else {
            Err(format!(
                "unexpected JPEG marker 0xFF{next:02X} in entropy data"
            ))
        }
    }

    fn read_bit(&mut self) -> Result<u8, String> {
        if self.bits_left == 0 {
            self.current = self.read_byte()?;
            self.bits_left = 8;
        }
        let shift = self.bits_left - 1;
        self.bits_left -= 1;
        Ok((self.current >> shift) & 1)
    }

    fn read_bits(&mut self, count: u8) -> Result<i32, String> {
        let mut value = 0i32;
        for _ in 0..count {
            value = (value << 1) | self.read_bit()? as i32;
        }
        Ok(value)
    }

    fn receive_extend(&mut self, size: u8) -> Result<i32, String> {
        if size == 0 {
            return Ok(0);
        }
        if size > 15 {
            return Err("JPEG coefficient size is too large".to_string());
        }
        let value = self.read_bits(size)?;
        let threshold = 1 << (size - 1);
        if value < threshold {
            Ok(value - ((1 << size) - 1))
        } else {
            Ok(value)
        }
    }

    fn restart(&mut self) -> Result<(), String> {
        self.bits_left = 0;
        if self.pos >= self.bytes.len() || self.bytes[self.pos] != 0xFF {
            return Err("JPEG restart marker is missing".to_string());
        }
        while self.pos < self.bytes.len() && self.bytes[self.pos] == 0xFF {
            self.pos += 1;
        }
        if self.pos >= self.bytes.len() {
            return Err("JPEG restart marker is truncated".to_string());
        }
        let marker = self.bytes[self.pos];
        self.pos += 1;
        if !(0xD0..=0xD7).contains(&marker) {
            return Err(format!(
                "expected a JPEG restart marker, found 0xFF{marker:02X}"
            ));
        }
        Ok(())
    }
}

struct JpegComponent {
    id: u8,
    h: u32,
    v: u32,
    quant: usize,
}

struct JpegFrame {
    width: u32,
    height: u32,
    components: Vec<JpegComponent>,
    hmax: u32,
    vmax: u32,
}

struct JpegScanComponent {
    frame_index: usize,
    dc: usize,
    ac: usize,
}

struct JpegPlane {
    width: usize,
    height: usize,
    samples: Vec<u8>,
}

fn parse_jpeg_frame(segment: &[u8]) -> Result<JpegFrame, String> {
    if segment.len() < 6 {
        return Err("JPEG frame header is truncated".to_string());
    }
    let precision = segment[0];
    if precision != 8 {
        return Err(format!("JPEG precision {precision} is not supported"));
    }
    let height = u16::from_be_bytes([segment[1], segment[2]]) as u32;
    let width = u16::from_be_bytes([segment[3], segment[4]]) as u32;
    validate_dimensions(width, height)?;
    let count = segment[5] as usize;
    if count == 0 || count > 4 {
        return Err(format!("JPEG has an unsupported component count {count}"));
    }
    if segment.len() < 6 + count * 3 {
        return Err("JPEG component list is truncated".to_string());
    }
    let mut components = Vec::with_capacity(count);
    let mut hmax = 1u32;
    let mut vmax = 1u32;
    for index in 0..count {
        let base = 6 + index * 3;
        let id = segment[base];
        let sampling = segment[base + 1];
        let h = ((sampling >> 4) & 0x0F) as u32;
        let v = (sampling & 0x0F) as u32;
        if h == 0 || v == 0 || h > 4 || v > 4 {
            return Err("JPEG sampling factor is not supported".to_string());
        }
        let quant = segment[base + 2] as usize;
        if quant >= 4 {
            return Err("JPEG quantisation table selector is out of range".to_string());
        }
        hmax = hmax.max(h);
        vmax = vmax.max(v);
        components.push(JpegComponent {
            id,
            h,
            v,
            quant,
        });
    }
    Ok(JpegFrame {
        width,
        height,
        components,
        hmax,
        vmax,
    })
}

fn parse_jpeg_quant(
    segment: &[u8],
    quant: &mut [[u16; 64]; 4],
    defined: &mut [bool; 4],
) -> Result<(), String> {
    let mut offset = 0usize;
    while offset < segment.len() {
        let info = segment[offset];
        offset += 1;
        let precision = info >> 4;
        let table = (info & 0x0F) as usize;
        if table >= 4 {
            return Err("JPEG quantisation table selector is out of range".to_string());
        }
        let bytes_per_value = match precision {
            0 => 1usize,
            1 => 2usize,
            _ => return Err("JPEG quantisation precision is not supported".to_string()),
        };
        if offset + 64 * bytes_per_value > segment.len() {
            return Err("JPEG quantisation table is truncated".to_string());
        }
        for step in 0..64usize {
            let value = if bytes_per_value == 1 {
                segment[offset + step] as u16
            } else {
                u16::from_be_bytes([
                    segment[offset + step * 2],
                    segment[offset + step * 2 + 1],
                ])
            };
            quant[table][JPEG_ZIGZAG[step]] = value;
        }
        offset += 64 * bytes_per_value;
        defined[table] = true;
    }
    Ok(())
}

fn parse_jpeg_huffman(
    segment: &[u8],
    dc: &mut [Option<JpegHuffman>; 4],
    ac: &mut [Option<JpegHuffman>; 4],
) -> Result<(), String> {
    let mut offset = 0usize;
    while offset < segment.len() {
        if offset + 17 > segment.len() {
            return Err("JPEG Huffman table header is truncated".to_string());
        }
        let info = segment[offset];
        offset += 1;
        let class = info >> 4;
        let id = (info & 0x0F) as usize;
        if id >= 4 || class > 1 {
            return Err("JPEG Huffman table selector is not supported".to_string());
        }
        let mut counts = [0u8; 16];
        counts.copy_from_slice(&segment[offset..offset + 16]);
        offset += 16;
        let total: usize = counts.iter().map(|count| *count as usize).sum();
        if offset + total > segment.len() {
            return Err("JPEG Huffman symbols are truncated".to_string());
        }
        let symbols = segment[offset..offset + total].to_vec();
        offset += total;
        let table = JpegHuffman::build(counts, symbols)?;
        if class == 0 {
            dc[id] = Some(table);
        } else {
            ac[id] = Some(table);
        }
    }
    Ok(())
}

fn parse_jpeg_scan(
    segment: &[u8],
    frame: &JpegFrame,
) -> Result<Vec<JpegScanComponent>, String> {
    if segment.is_empty() {
        return Err("JPEG scan header is truncated".to_string());
    }
    let count = segment[0] as usize;
    if count == 0 || segment.len() < 1 + count * 2 + 3 {
        return Err("JPEG scan header is truncated".to_string());
    }
    let spectral_start = segment[1 + count * 2];
    let spectral_end = segment[2 + count * 2];
    let approximation = segment[3 + count * 2];
    if spectral_start != 0 || spectral_end != 63 || approximation != 0 {
        return Err("JPEG scan is not baseline sequential".to_string());
    }
    if count != frame.components.len() {
        return Err("JPEG non-interleaved scans are not supported".to_string());
    }
    let mut components = Vec::with_capacity(count);
    for index in 0..count {
        let id = segment[1 + index * 2];
        let tables = segment[2 + index * 2];
        let frame_index = frame
            .components
            .iter()
            .position(|component| component.id == id)
            .ok_or_else(|| format!("JPEG scan references unknown component {id}"))?;
        let dc = (tables >> 4) as usize;
        let ac = (tables & 0x0F) as usize;
        if dc >= 4 || ac >= 4 {
            return Err("JPEG scan Huffman selector is out of range".to_string());
        }
        components.push(JpegScanComponent {
            frame_index,
            dc,
            ac,
        });
    }
    Ok(components)
}

fn decode_jpeg(bytes: &[u8]) -> Result<ImageData, String> {
    if bytes.len() < 2 || bytes[0] != 0xFF || bytes[1] != 0xD8 {
        return Err("invalid JPEG signature".to_string());
    }
    let mut pos = 2usize;
    let mut quant = [[0u16; 64]; 4];
    let mut quant_defined = [false; 4];
    let mut dc_tables: [Option<JpegHuffman>; 4] = [None, None, None, None];
    let mut ac_tables: [Option<JpegHuffman>; 4] = [None, None, None, None];
    let mut frame: Option<JpegFrame> = None;
    let mut restart_interval = 0usize;
    loop {
        while pos < bytes.len() && bytes[pos] != 0xFF {
            pos += 1;
        }
        while pos < bytes.len() && bytes[pos] == 0xFF {
            pos += 1;
        }
        if pos >= bytes.len() {
            return Err("JPEG ended before a scan".to_string());
        }
        let marker = bytes[pos];
        pos += 1;
        match marker {
            0xD8 | 0x01 | 0xD0..=0xD7 => continue,
            0xD9 => return Err("JPEG ended before a scan".to_string()),
            _ => {}
        }
        if pos + 2 > bytes.len() {
            return Err("JPEG segment length is truncated".to_string());
        }
        let length = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]) as usize;
        if length < 2 || pos + length > bytes.len() {
            return Err("JPEG segment runs past the file".to_string());
        }
        let segment = &bytes[pos + 2..pos + length];
        pos += length;
        match marker {
            0xC0 | 0xC1 => frame = Some(parse_jpeg_frame(segment)?),
            0xC2 => return Err("progressive JPEG is not supported".to_string()),
            0xDB => parse_jpeg_quant(segment, &mut quant, &mut quant_defined)?,
            0xC4 => parse_jpeg_huffman(segment, &mut dc_tables, &mut ac_tables)?,
            0xDD => {
                if segment.len() != 2 {
                    return Err("invalid DRI segment".to_string());
                }
                restart_interval = u16::from_be_bytes([segment[0], segment[1]]) as usize;
            }
            0xDA => {
                let header = frame
                    .as_ref()
                    .ok_or_else(|| "JPEG scan before a frame header".to_string())?;
                let scan = parse_jpeg_scan(segment, header)?;
                return decode_jpeg_scan(
                    bytes,
                    pos,
                    header,
                    &scan,
                    &quant,
                    &quant_defined,
                    &dc_tables,
                    &ac_tables,
                    restart_interval,
                );
            }
            _ => {}
        }
    }
}

fn decode_jpeg_scan(
    bytes: &[u8],
    pos: usize,
    frame: &JpegFrame,
    scan: &[JpegScanComponent],
    quant: &[[u16; 64]; 4],
    quant_defined: &[bool; 4],
    dc_tables: &[Option<JpegHuffman>; 4],
    ac_tables: &[Option<JpegHuffman>; 4],
    restart_interval: usize,
) -> Result<ImageData, String> {
    let component_count = frame.components.len();
    if component_count != 1 && component_count != 3 {
        return Err(format!(
            "JPEG with {component_count} colour components is not supported"
        ));
    }
    let mcus_x = ((frame.width as usize) + 8 * frame.hmax as usize - 1)
        / (8 * frame.hmax as usize);
    let mcus_y = ((frame.height as usize) + 8 * frame.vmax as usize - 1)
        / (8 * frame.vmax as usize);
    let mut planes: Vec<JpegPlane> = frame
        .components
        .iter()
        .map(|component| {
            let width = mcus_x * 8 * component.h as usize;
            let height = mcus_y * 8 * component.v as usize;
            JpegPlane {
                width,
                height,
                samples: vec![0u8; width * height],
            }
        })
        .collect();
    let mut reader = JpegBitReader::new(bytes, pos);
    let mut dc_pred = vec![0i32; component_count];
    let mut mcu_index = 0usize;
    for mcu_y in 0..mcus_y {
        for mcu_x in 0..mcus_x {
            if restart_interval > 0 && mcu_index > 0 && mcu_index % restart_interval == 0 {
                reader.restart()?;
                dc_pred.fill(0);
            }
            for scan_component in scan {
                let component = &frame.components[scan_component.frame_index];
                if !quant_defined[component.quant] {
                    return Err("JPEG quantisation table is missing".to_string());
                }
                let dc_table = dc_tables[scan_component.dc]
                    .as_ref()
                    .ok_or_else(|| "JPEG DC Huffman table is missing".to_string())?;
                let ac_table = ac_tables[scan_component.ac]
                    .as_ref()
                    .ok_or_else(|| "JPEG AC Huffman table is missing".to_string())?;
                let qtable = &quant[component.quant];
                for block_y in 0..component.v as usize {
                    for block_x in 0..component.h as usize {
                        let mut coefficients = [0i32; 64];
                        let size = dc_table.decode(&mut reader)?;
                        if size > 11 {
                            return Err("JPEG DC coefficient size is too large".to_string());
                        }
                        let diff = reader.receive_extend(size)?;
                        dc_pred[scan_component.frame_index] += diff;
                        coefficients[0] = dc_pred[scan_component.frame_index];
                        let mut k = 1usize;
                        while k < 64 {
                            let rs = ac_table.decode(&mut reader)?;
                            let run = (rs >> 4) as usize;
                            let size = rs & 0x0F;
                            if size == 0 {
                                if run == 15 {
                                    k += 16;
                                    continue;
                                }
                                break;
                            }
                            if size > 10 {
                                return Err("JPEG AC coefficient size is too large".to_string());
                            }
                            k += run;
                            if k >= 64 {
                                return Err("JPEG AC coefficient runs past the block".to_string());
                            }
                            let value = reader.receive_extend(size)?;
                            coefficients[JPEG_ZIGZAG[k]] = value;
                            k += 1;
                        }
                        let mut dequant = [0f32; 64];
                        for index in 0..64 {
                            dequant[index] = coefficients[index] as f32 * qtable[index] as f32;
                        }
                        let block = jpeg_idct(&dequant);
                        let plane = &mut planes[scan_component.frame_index];
                        let base_x = (mcu_x * component.h as usize + block_x) * 8;
                        let base_y = (mcu_y * component.v as usize + block_y) * 8;
                        for row in 0..8 {
                            for column in 0..8 {
                                plane.samples[(base_y + row) * plane.width + base_x + column] =
                                    block[row * 8 + column];
                            }
                        }
                    }
                }
            }
            mcu_index += 1;
        }
    }
    let sample = |plane: &JpegPlane, component: &JpegComponent, x: usize, y: usize| -> u8 {
        let sx = ((x * component.h as usize) / frame.hmax as usize)
            .min(plane.width.saturating_sub(1));
        let sy = ((y * component.v as usize) / frame.vmax as usize)
            .min(plane.height.saturating_sub(1));
        plane
            .samples
            .get(sy * plane.width + sx)
            .copied()
            .unwrap_or(0)
    };
    let mut pixels = Vec::with_capacity((frame.width * frame.height) as usize);
    for y in 0..frame.height as usize {
        for x in 0..frame.width as usize {
            if component_count == 1 {
                let luma = sample(&planes[0], &frame.components[0], x, y);
                pixels.push(Color::rgba(luma, luma, luma, 255));
            } else {
                let yv = sample(&planes[0], &frame.components[0], x, y) as f32;
                let cb = sample(&planes[1], &frame.components[1], x, y) as f32 - 128.0;
                let cr = sample(&planes[2], &frame.components[2], x, y) as f32 - 128.0;
                let r = (yv + 1.402 * cr).round().clamp(0.0, 255.0) as u8;
                let g = (yv - 0.344_136 * cb - 0.714_136 * cr)
                    .round()
                    .clamp(0.0, 255.0) as u8;
                let b = (yv + 1.772 * cb).round().clamp(0.0, 255.0) as u8;
                pixels.push(Color::rgba(r, g, b, 255));
            }
        }
    }
    Ok(ImageData {
        width: frame.width,
        height: frame.height,
        pixels,
    })
}

fn jpeg_idct(coefficients: &[f32; 64]) -> [u8; 64] {
    let mut cos = [[0f32; 8]; 8];
    for u in 0..8 {
        for x in 0..8 {
            cos[u][x] = (((2 * x + 1) as f32 * u as f32 * std::f32::consts::PI) / 16.0).cos();
        }
    }
    let mut temp = [0f32; 64];
    for v in 0..8 {
        for x in 0..8 {
            let mut sum = 0f32;
            for u in 0..8 {
                let cu = if u == 0 {
                    std::f32::consts::FRAC_1_SQRT_2
                } else {
                    1.0
                };
                sum += coefficients[v * 8 + u] * cu * cos[u][x];
            }
            temp[v * 8 + x] = sum;
        }
    }
    let mut out = [0u8; 64];
    for y in 0..8 {
        for x in 0..8 {
            let mut sum = 0f32;
            for v in 0..8 {
                let cv = if v == 0 {
                    std::f32::consts::FRAC_1_SQRT_2
                } else {
                    1.0
                };
                sum += temp[v * 8 + x] * cv * cos[v][y];
            }
            out[y * 8 + x] = (0.25 * sum + 128.0).round().clamp(0.0, 255.0) as u8;
        }
    }
    out
}

fn decode_gif(bytes: &[u8]) -> Result<ImageData, String> {
    if bytes.len() < 13 {
        return Err("GIF header is truncated".to_string());
    }
    if &bytes[0..6] != b"GIF87a" && &bytes[0..6] != b"GIF89a" {
        return Err("invalid GIF signature".to_string());
    }
    let screen_width = u16::from_le_bytes([bytes[6], bytes[7]]) as u32;
    let screen_height = u16::from_le_bytes([bytes[8], bytes[9]]) as u32;
    validate_dimensions(screen_width, screen_height)?;
    let packed = bytes[10];
    let mut offset = 13usize;
    let global_table = if packed & 0x80 != 0 {
        let entries = 1usize << ((packed & 0x07) + 1);
        Some(read_gif_table(bytes, &mut offset, entries)?)
    } else {
        None
    };
    let mut transparency: Option<u8> = None;
    let mut frame: Option<(u32, u32, u32, u32, Vec<u8>, Vec<[u8; 3]>, bool)> = None;
    while offset < bytes.len() {
        match bytes[offset] {
            0x21 => {
                offset += 1;
                if offset >= bytes.len() {
                    return Err("GIF extension is truncated".to_string());
                }
                let label = bytes[offset];
                offset += 1;
                if label == 0xF9 && offset + 1 < bytes.len() {
                    let size = bytes[offset] as usize;
                    if size >= 4 && offset + 1 + size <= bytes.len() {
                        let gce_packed = bytes[offset + 1];
                        if gce_packed & 0x01 != 0 {
                            transparency = Some(bytes[offset + 4]);
                        }
                    }
                }
                skip_gif_sub_blocks(bytes, &mut offset)?;
            }
            0x2C => {
                offset += 1;
                if offset + 9 > bytes.len() {
                    return Err("GIF image descriptor is truncated".to_string());
                }
                let left = u16::from_le_bytes([bytes[offset], bytes[offset + 1]]) as u32;
                let top = u16::from_le_bytes([bytes[offset + 2], bytes[offset + 3]]) as u32;
                let width = u16::from_le_bytes([bytes[offset + 4], bytes[offset + 5]]) as u32;
                let height = u16::from_le_bytes([bytes[offset + 6], bytes[offset + 7]]) as u32;
                let image_packed = bytes[offset + 8];
                offset += 9;
                if width == 0 || height == 0 {
                    return Err("GIF frame has zero dimensions".to_string());
                }
                let interlaced = image_packed & 0x40 != 0;
                let local_table = if image_packed & 0x80 != 0 {
                    let entries = 1usize << ((image_packed & 0x07) + 1);
                    Some(read_gif_table(bytes, &mut offset, entries)?)
                } else {
                    None
                };
                let table = local_table
                    .as_ref()
                    .or(global_table.as_ref())
                    .ok_or_else(|| "GIF frame has no colour table".to_string())?
                    .clone();
                if offset >= bytes.len() {
                    return Err("GIF LZW minimum code size is missing".to_string());
                }
                let min_code_size = bytes[offset];
                offset += 1;
                let mut blocks = Vec::new();
                loop {
                    if offset >= bytes.len() {
                        return Err("GIF image data is truncated".to_string());
                    }
                    let size = bytes[offset] as usize;
                    offset += 1;
                    if size == 0 {
                        break;
                    }
                    if offset + size > bytes.len() {
                        return Err("GIF sub-block runs past the file".to_string());
                    }
                    blocks.extend_from_slice(&bytes[offset..offset + size]);
                    offset += size;
                }
                let indices = gif_lzw_decode(&blocks, min_code_size)?;
                let needed = width as usize * height as usize;
                if indices.len() < needed {
                    return Err(format!(
                        "GIF frame has {} decoded pixels, expected at least {needed}",
                        indices.len()
                    ));
                }
                frame = Some((
                    left,
                    top,
                    width,
                    height,
                    indices[..needed].to_vec(),
                    table,
                    interlaced,
                ));
                break;
            }
            0x3B => break,
            other => {
                return Err(format!("unknown GIF block 0x{other:02X}"));
            }
        }
    }
    let (left, top, width, height, indices, table, interlaced) =
        frame.ok_or_else(|| "GIF has no image frame".to_string())?;
    let mut pixels = vec![Color::TRANSPARENT; screen_width as usize * screen_height as usize];
    let rows: Vec<usize> = if interlaced {
        let mut order = Vec::new();
        for (start, step) in [(0usize, 8usize), (4, 8), (2, 4), (1, 2)] {
            let mut row = start;
            while row < height as usize {
                order.push(row);
                row += step;
            }
        }
        order
    } else {
        (0..height as usize).collect()
    };
    for (stored_row, target_row) in rows.iter().enumerate() {
        for x in 0..width as usize {
            let sx = left as usize + x;
            let sy = top as usize + *target_row;
            if sx >= screen_width as usize || sy >= screen_height as usize {
                continue;
            }
            let index = indices[stored_row * width as usize + x] as usize;
            let color = if transparency == Some(index as u8) {
                Color::TRANSPARENT
            } else {
                let rgb = table
                    .get(index)
                    .ok_or_else(|| format!("GIF palette index {index} is out of range"))?;
                Color::rgba(rgb[0], rgb[1], rgb[2], 255)
            };
            pixels[sy * screen_width as usize + sx] = color;
        }
    }
    Ok(ImageData {
        width: screen_width,
        height: screen_height,
        pixels,
    })
}

fn read_gif_table(
    bytes: &[u8],
    offset: &mut usize,
    entries: usize,
) -> Result<Vec<[u8; 3]>, String> {
    let end = offset
        .checked_add(entries * 3)
        .ok_or_else(|| "GIF colour table overflows".to_string())?;
    if end > bytes.len() {
        return Err("GIF colour table is truncated".to_string());
    }
    let table = bytes[*offset..end]
        .chunks_exact(3)
        .map(|chunk| [chunk[0], chunk[1], chunk[2]])
        .collect();
    *offset = end;
    Ok(table)
}

fn skip_gif_sub_blocks(bytes: &[u8], offset: &mut usize) -> Result<(), String> {
    loop {
        if *offset >= bytes.len() {
            return Err("GIF data sub-blocks are truncated".to_string());
        }
        let size = bytes[*offset] as usize;
        *offset += 1;
        if size == 0 {
            return Ok(());
        }
        if *offset + size > bytes.len() {
            return Err("GIF sub-block runs past the file".to_string());
        }
        *offset += size;
    }
}

fn gif_lzw_decode(data: &[u8], min_code_size: u8) -> Result<Vec<u8>, String> {
    if !(2..=8).contains(&min_code_size) {
        return Err(format!("GIF LZW code size {min_code_size} is invalid"));
    }
    let clear_code = 1usize << min_code_size;
    let end_code = clear_code + 1;
    let min_code_size = min_code_size as usize;
    let mut table: Vec<Vec<u8>> = Vec::with_capacity(4096);
    for value in 0..clear_code {
        table.push(vec![value as u8]);
    }
    table.push(Vec::new());
    table.push(Vec::new());
    let mut next_code = clear_code + 2;
    let mut code_size = min_code_size + 1;
    let mut reader = BitReader { data, bit: 0 };
    let mut out = Vec::new();
    let mut previous: Option<Vec<u8>> = None;
    let limit = MAX_IMAGE_PIXELS.saturating_mul(2);
    while reader.bit + code_size <= data.len() * 8 {
        let code = reader.read_bits(code_size as u32)? as usize;
        if code == clear_code {
            table.truncate(clear_code + 2);
            next_code = clear_code + 2;
            code_size = min_code_size + 1;
            previous = None;
            continue;
        }
        if code == end_code {
            break;
        }
        let entry = if code < table.len() && code < next_code {
            table[code].clone()
        } else if code == next_code {
            let Some(prev) = previous.as_ref() else {
                return Err("GIF LZW starts with a dictionary code".to_string());
            };
            let mut entry = prev.clone();
            entry.push(prev[0]);
            entry
        } else {
            return Err(format!("GIF LZW code {code} is out of range"));
        };
        out.extend_from_slice(&entry);
        if out.len() > limit {
            return Err("GIF LZW output exceeds the image cap".to_string());
        }
        if let Some(prev) = previous {
            if next_code < 4096 {
                let mut new_entry = prev;
                new_entry.push(entry[0]);
                if table.len() == next_code {
                    table.push(new_entry);
                } else if table.len() > next_code {
                    table[next_code] = new_entry;
                } else {
                    table.push(new_entry);
                }
                next_code += 1;
                if next_code == (1 << code_size) && code_size < 12 {
                    code_size += 1;
                }
            }
        }
        previous = Some(entry);
    }
    Ok(out)
}

fn inflate_zlib(data: &[u8], max_output: usize) -> Result<Vec<u8>, String> {
    if data.len() < 6 {
        return Err("zlib stream is too short".to_string());
    }
    let cmf = data[0];
    let flg = data[1];
    if cmf & 0x0f != 8 || (cmf >> 4) > 7 {
        return Err("zlib compression method is not deflate".to_string());
    }
    if (((cmf as u16) << 8) | flg as u16) % 31 != 0 {
        return Err("zlib header checksum is invalid".to_string());
    }
    if flg & 0x20 != 0 {
        return Err("zlib preset dictionaries are not supported".to_string());
    }
    let body = &data[2..data.len() - 4];
    let mut reader = BitReader { data: body, bit: 0 };
    let mut out = Vec::new();
    let mut block_index = 0usize;
    loop {
        let bit_at_block = reader.bit;
        let final_block = reader.read_bit()? != 0;
        let block_type = reader.read_bits(2)?;
        let context = format!("block {block_index} at bit {bit_at_block}, type {block_type}");
        match block_type {
            0 => {
                reader.align_byte();
                let length = reader.read_aligned_u16()? as usize;
                let complement = reader.read_aligned_u16()?;
                if length as u16 != !complement {
                    return Err(format!("stored deflate block has a bad length ({context})"));
                }
                reader.copy_aligned(&mut out, length, max_output)?;
            }
            1 => {
                let lit = fixed_literal_huffman();
                let dist = fixed_distance_huffman();
                decode_deflate_block(&mut reader, &lit, &dist, &mut out, max_output)
                    .map_err(|error| format!("{error} ({context})"))?;
            }
            2 => {
                let (lit, dist) = dynamic_huffman(&mut reader)
                    .map_err(|error| format!("{error} ({context})"))?;
                decode_deflate_block(&mut reader, &lit, &dist, &mut out, max_output)
                    .map_err(|error| format!("{error} ({context})"))?;
            }
            _ => return Err(format!("deflate block type is invalid ({context})")),
        }
        block_index += 1;
        if final_block {
            break;
        }
    }
    let expected_adler = u32::from_be_bytes([
        data[data.len() - 4],
        data[data.len() - 3],
        data[data.len() - 2],
        data[data.len() - 1],
    ]);
    if adler32(&out) != expected_adler {
        return Err("zlib Adler-32 checksum mismatch".to_string());
    }
    Ok(out)
}

struct BitReader<'a> {
    data: &'a [u8],
    bit: usize,
}

impl<'a> BitReader<'a> {
    fn read_bit(&mut self) -> Result<u32, String> {
        let byte = self.bit / 8;
        if byte >= self.data.len() {
            return Err("deflate stream ended early".to_string());
        }
        let value = (self.data[byte] >> (self.bit % 8)) & 1;
        self.bit += 1;
        Ok(value as u32)
    }

    fn read_bits(&mut self, count: u32) -> Result<u32, String> {
        let mut value = 0u32;
        for index in 0..count {
            value |= self.read_bit()? << index;
        }
        Ok(value)
    }

    fn align_byte(&mut self) {
        if self.bit % 8 != 0 {
            self.bit += 8 - (self.bit % 8);
        }
    }

    fn read_aligned_u16(&mut self) -> Result<u16, String> {
        let byte = self.bit / 8;
        if byte + 2 > self.data.len() {
            return Err("deflate stream ended early".to_string());
        }
        let value = u16::from_le_bytes([self.data[byte], self.data[byte + 1]]);
        self.bit += 16;
        Ok(value)
    }

    fn copy_aligned(&mut self, out: &mut Vec<u8>, length: usize, max_output: usize) -> Result<(), String> {
        let byte = self.bit / 8;
        if byte + length > self.data.len() {
            return Err("stored deflate block runs past the stream".to_string());
        }
        if out.len() + length > max_output {
            return Err("deflate output exceeds the expected image size".to_string());
        }
        out.extend_from_slice(&self.data[byte..byte + length]);
        self.bit += length * 8;
        Ok(())
    }
}

struct Huffman {
    counts: [u16; 16],
    symbols: Vec<u16>,
}

impl Huffman {
    fn new(lengths: &[u8]) -> Result<Huffman, String> {
        let mut counts = [0u16; 16];
        for &length in lengths {
            if length as usize >= 16 {
                return Err("deflate code length is out of range".to_string());
            }
            if length > 0 {
                counts[length as usize] += 1;
            }
        }
        let mut offsets = [0usize; 16];
        let mut total = 0usize;
        for length in 1..16 {
            offsets[length] = total;
            total += counts[length] as usize;
        }
        let mut symbols = vec![0u16; total];
        let mut next = offsets;
        for (symbol, &length) in lengths.iter().enumerate() {
            if length > 0 {
                symbols[next[length as usize]] = symbol as u16;
                next[length as usize] += 1;
            }
        }
        Ok(Huffman { counts, symbols })
    }

    fn decode(&self, reader: &mut BitReader) -> Result<u16, String> {
        let mut code: i32 = 0;
        let mut first: i32 = 0;
        let mut index: i32 = 0;
        for length in 1..=15 {
            code |= reader.read_bit()? as i32;
            let count = self.counts[length] as i32;
            if code - count < first {
                let symbol = self.symbols[(index + (code - first)) as usize];
                return Ok(symbol);
            }
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        Err("invalid deflate Huffman code".to_string())
    }
}

fn fixed_literal_huffman() -> Huffman {
    let mut lengths = [0u8; 288];
    for item in lengths.iter_mut().take(144) {
        *item = 8;
    }
    for item in lengths.iter_mut().take(256).skip(144) {
        *item = 9;
    }
    for item in lengths.iter_mut().take(280).skip(256) {
        *item = 7;
    }
    for item in lengths.iter_mut().skip(280) {
        *item = 8;
    }
    Huffman::new(&lengths).expect("fixed literal lengths are valid")
}

fn fixed_distance_huffman() -> Huffman {
    Huffman::new(&[5u8; 32]).expect("fixed distance lengths are valid")
}

fn dynamic_huffman(reader: &mut BitReader) -> Result<(Huffman, Huffman), String> {
    let hlit = reader.read_bits(5)? as usize + 257;
    let hdist = reader.read_bits(5)? as usize + 1;
    let hclen = reader.read_bits(4)? as usize + 4;
    if hlit > 286 || hdist > 30 {
        return Err("dynamic deflate tree is too large".to_string());
    }
    const ORDER: [usize; 19] = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
    ];
    let mut code_lengths = [0u8; 19];
    for &position in ORDER.iter().take(hclen) {
        code_lengths[position] = reader.read_bits(3)? as u8;
    }
    let code_huffman = Huffman::new(&code_lengths)?;
    let total = hlit + hdist;
    let mut lengths = Vec::with_capacity(total);
    while lengths.len() < total {
        let symbol = code_huffman.decode(reader)?;
        match symbol {
            0..=15 => lengths.push(symbol as u8),
            16 => {
                if lengths.is_empty() {
                    return Err("deflate repeat has no previous code length".to_string());
                }
                let previous = *lengths.last().expect("checked non-empty");
                let repeat = reader.read_bits(2)? as usize + 3;
                for _ in 0..repeat {
                    lengths.push(previous);
                }
            }
            17 => {
                let repeat = reader.read_bits(3)? as usize + 3;
                for _ in 0..repeat {
                    lengths.push(0);
                }
            }
            18 => {
                let repeat = reader.read_bits(7)? as usize + 11;
                for _ in 0..repeat {
                    lengths.push(0);
                }
            }
            _ => return Err("unknown code-length symbol".to_string()),
        }
    }
    if lengths.len() > total {
        return Err("dynamic deflate code lengths overrun the tree".to_string());
    }
    let literal = Huffman::new(&lengths[..hlit])?;
    let distance = Huffman::new(&lengths[hlit..])?;
    Ok((literal, distance))
}

const LENGTH_BASE: [u16; 29] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115,
    131, 163, 195, 227, 258,
];
const LENGTH_EXTRA: [u8; 29] = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
];
const DIST_BASE: [u16; 30] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
    2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];
const DIST_EXTRA: [u8; 30] = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12,
    13, 13,
];

fn decode_deflate_block(
    reader: &mut BitReader,
    literal: &Huffman,
    distance: &Huffman,
    out: &mut Vec<u8>,
    max_output: usize,
) -> Result<(), String> {
    loop {
        let symbol = literal.decode(reader)?;
        match symbol {
            0..=255 => {
                if out.len() >= max_output {
                    return Err("deflate output exceeds the expected image size".to_string());
                }
                out.push(symbol as u8);
            }
            256 => return Ok(()),
            257..=285 => {
                let index = (symbol - 257) as usize;
                let mut length = LENGTH_BASE[index] as usize;
                let extra = LENGTH_EXTRA[index] as u32;
                if extra > 0 {
                    length += reader.read_bits(extra)? as usize;
                }
                let dist_symbol = distance.decode(reader)? as usize;
                if dist_symbol >= 30 {
                    return Err("deflate distance symbol is invalid".to_string());
                }
                let mut dist = DIST_BASE[dist_symbol] as usize;
                let dist_extra = DIST_EXTRA[dist_symbol] as u32;
                if dist_extra > 0 {
                    dist += reader.read_bits(dist_extra)? as usize;
                }
                if dist > out.len() {
                    return Err("deflate back-reference before the start".to_string());
                }
                if out.len() + length > max_output {
                    return Err("deflate output exceeds the expected image size".to_string());
                }
                for _ in 0..length {
                    let byte = out[out.len() - dist];
                    out.push(byte);
                }
            }
            _ => return Err("deflate literal/length symbol is invalid".to_string()),
        }
    }
}

fn adler32(data: &[u8]) -> u32 {
    let mut a: u32 = 1;
    let mut b: u32 = 0;
    for &byte in data {
        a = (a + byte as u32) % 65521;
        b = (b + a) % 65521;
    }
    (b << 16) | a
}

#[cfg(test)]
mod tests {
    use super::*;

    fn png_chunk(kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        out.extend_from_slice(kind);
        out.extend_from_slice(data);
        out.extend_from_slice(&[0, 0, 0, 0]);
        out
    }

    fn adler(data: &[u8]) -> u32 {
        adler32(data)
    }

    fn zlib_stored(data: &[u8]) -> Vec<u8> {
        let mut out = vec![0x78, 0x01];
        let mut offset = 0;
        loop {
            let end = (offset + 65535).min(data.len());
            let final_block = end >= data.len();
            out.push(if final_block { 1 } else { 0 });
            let length = (end - offset) as u16;
            out.extend_from_slice(&length.to_le_bytes());
            out.extend_from_slice(&(!length).to_le_bytes());
            out.extend_from_slice(&data[offset..end]);
            offset = end;
            if final_block {
                break;
            }
        }
        out.extend_from_slice(&adler(data).to_be_bytes());
        out
    }

    struct BitWriter {
        bytes: Vec<u8>,
        bit: usize,
    }

    impl BitWriter {
        fn new() -> BitWriter {
            BitWriter {
                bytes: Vec::new(),
                bit: 0,
            }
        }

        fn write_bits(&mut self, value: u32, count: u32) {
            for index in 0..count {
                let bit = (value >> index) & 1;
                if self.bit % 8 == 0 {
                    self.bytes.push(0);
                }
                if bit != 0 {
                    let byte = self.bytes.len() - 1;
                    self.bytes[byte] |= 1 << (self.bit % 8);
                }
                self.bit += 1;
            }
        }

        fn write_code(&mut self, code: u32, length: u32) {
            let reversed = (0..length).fold(0u32, |acc, index| {
                acc | (((code >> (length - 1 - index)) & 1) << index)
            });
            self.write_bits(reversed, length);
        }

        fn finish(self) -> Vec<u8> {
            self.bytes
        }
    }

    fn zlib_fixed(data: &[u8]) -> Vec<u8> {
        let mut writer = BitWriter::new();
        writer.write_bits(1, 1);
        writer.write_bits(1, 2);
        for &byte in data {
            let symbol = byte as u32;
            if symbol <= 143 {
                writer.write_code(0x30 + symbol, 8);
            } else {
                writer.write_code(0x190 + symbol - 144, 9);
            }
        }
        writer.write_code(0, 7);
        let mut out = vec![0x78, 0x01];
        out.extend_from_slice(&writer.finish());
        out.extend_from_slice(&adler(data).to_be_bytes());
        out
    }

    fn build_png(width: u32, height: u32, color_type: u8, raw: &[u8], extra: &[Vec<u8>]) -> Vec<u8> {
        let mut out = Vec::from(PNG_SIGNATURE);
        let mut ihdr = Vec::new();
        ihdr.extend_from_slice(&width.to_be_bytes());
        ihdr.extend_from_slice(&height.to_be_bytes());
        ihdr.extend_from_slice(&[8, color_type, 0, 0, 0]);
        out.extend_from_slice(&png_chunk(b"IHDR", &ihdr));
        for chunk in extra {
            out.extend_from_slice(chunk);
        }
        out.extend_from_slice(&png_chunk(b"IDAT", &zlib_stored(raw)));
        out.extend_from_slice(&png_chunk(b"IEND", &[]));
        out
    }

    #[test]
    fn deflate_distance_extra_bits_match_rfc1951() {
        assert_eq!(DIST_EXTRA.len(), DIST_BASE.len());
        assert_eq!(LENGTH_EXTRA.len(), LENGTH_BASE.len());
        assert_eq!(DIST_EXTRA[28], 13);
        assert_eq!(DIST_EXTRA[29], 13);
        for index in 0..DIST_BASE.len() {
            let max_distance = DIST_BASE[index] as u32 + ((1u32 << DIST_EXTRA[index]) - 1);
            if index + 1 < DIST_BASE.len() {
                assert!(
                    max_distance < DIST_BASE[index + 1] as u32,
                    "distance table entry {index} overlaps the next"
                );
            }
        }
    }

    #[test]
    fn png_decodes_rgba_with_sub_and_up_filters() {
        // 2x2 RGBA: red, green / blue, white. Row 0 uses Sub, row 1 uses Up.
        let mut raw = Vec::new();
        raw.push(1);
        raw.extend_from_slice(&[255, 0, 0, 255]);
        raw.extend_from_slice(&[1, 255, 0, 0]);
        raw.push(2);
        raw.extend_from_slice(&[1, 0, 255, 0]);
        raw.extend_from_slice(&[255, 0, 255, 0]);
        let png = build_png(2, 2, 6, &raw, &[]);
        let image = decode_image(&png, None).unwrap();
        assert_eq!((image.width, image.height), (2, 2));
        assert_eq!(image.pixels[0], Color::rgba(255, 0, 0, 255));
        assert_eq!(image.pixels[1], Color::rgba(0, 255, 0, 255));
        assert_eq!(image.pixels[2], Color::rgba(0, 0, 255, 255));
        assert_eq!(image.pixels[3], Color::rgba(255, 255, 255, 255));
    }

    #[test]
    fn png_decodes_palette_and_paeth_rows() {
        let mut extra = Vec::new();
        extra.push(png_chunk(b"PLTE", &[255, 0, 0, 0, 0, 255]));
        extra.push(png_chunk(b"tRNS", &[128]));
        let raw = vec![0, 0, 1];
        let png = build_png(2, 1, 3, &raw, &extra);
        let image = decode_image(&png, Some("image/png")).unwrap();
        assert_eq!(image.pixels[0], Color::rgba(255, 0, 0, 128));
        assert_eq!(image.pixels[1], Color::rgba(0, 0, 255, 255));

        // 2x2 grayscale with Paeth on the second row.
        let raw = vec![0, 10, 20, 4, 20, 10];
        let png = build_png(2, 2, 0, &raw, &[]);
        let image = decode_image(&png, None).unwrap();
        assert_eq!(image.pixels[0], Color::rgba(10, 10, 10, 255));
        assert_eq!(image.pixels[1], Color::rgba(20, 20, 20, 255));
        assert_eq!(image.pixels[2], Color::rgba(30, 30, 30, 255));
        assert_eq!(image.pixels[3], Color::rgba(40, 40, 40, 255));
    }

    #[test]
    fn png_decodes_fixed_huffman_deflate_stream() {
        let raw = vec![0, 7, 8, 9, 10];
        let mut out = Vec::from(PNG_SIGNATURE);
        let mut ihdr = Vec::new();
        ihdr.extend_from_slice(&4u32.to_be_bytes());
        ihdr.extend_from_slice(&1u32.to_be_bytes());
        ihdr.extend_from_slice(&[8, 0, 0, 0, 0]);
        out.extend_from_slice(&png_chunk(b"IHDR", &ihdr));
        out.extend_from_slice(&png_chunk(b"IDAT", &zlib_fixed(&raw)));
        out.extend_from_slice(&png_chunk(b"IEND", &[]));
        let image = decode_image(&out, None).unwrap();
        assert_eq!(image.pixels[0], Color::rgba(7, 7, 7, 255));
        assert_eq!(image.pixels[3], Color::rgba(10, 10, 10, 255));
    }

    #[test]
    fn bmp_decodes_bottom_up_and_top_down_24_bit() {
        let mut bmp = vec![0u8; 54];
        bmp[0] = b'B';
        bmp[1] = b'M';
        bmp[10..14].copy_from_slice(&54u32.to_le_bytes());
        bmp[14..18].copy_from_slice(&40u32.to_le_bytes());
        bmp[18..22].copy_from_slice(&2i32.to_le_bytes());
        bmp[22..26].copy_from_slice(&1i32.to_le_bytes());
        bmp[26..28].copy_from_slice(&1u16.to_le_bytes());
        bmp[28..30].copy_from_slice(&24u16.to_le_bytes());
        // stride for 2 pixels at 24 bpp is 8 bytes: BGR red, BGR green, pad.
        bmp.extend_from_slice(&[0, 0, 255, 0, 255, 0, 0, 0]);
        let image = decode_image(&bmp, Some("image/bmp")).unwrap();
        assert_eq!((image.width, image.height), (2, 1));
        assert_eq!(image.pixels[0], Color::rgba(255, 0, 0, 255));
        assert_eq!(image.pixels[1], Color::rgba(0, 255, 0, 255));

        bmp[22..26].copy_from_slice(&(-1i32).to_le_bytes());
        let top_down = decode_image(&bmp, None).unwrap();
        assert_eq!(top_down.pixels[0], Color::rgba(255, 0, 0, 255));
    }

    fn gif_lzw_literals(indices: &[u8], min_code_size: u8) -> Vec<u8> {
        let clear = 1u32 << min_code_size;
        let end = clear + 1;
        let bits = min_code_size as u32 + 1;
        let mut writer = BitWriter::new();
        for &index in indices {
            writer.write_bits(clear, bits);
            writer.write_bits(index as u32, bits);
        }
        writer.write_bits(end, bits);
        writer.finish()
    }

    fn build_gif(
        width: u16,
        height: u16,
        palette: &[[u8; 3]],
        indices: &[u8],
        transparent: Option<u8>,
        interlaced: bool,
    ) -> Vec<u8> {
        let mut out = Vec::from(&b"GIF89a"[..]);
        out.extend_from_slice(&width.to_le_bytes());
        out.extend_from_slice(&height.to_le_bytes());
        let size_bits = match palette.len() {
            2 => 0u8,
            4 => 1,
            8 => 2,
            16 => 3,
            256 => 7,
            _ => 1,
        };
        out.push(0x80 | size_bits);
        out.push(0);
        out.push(0);
        for rgb in palette {
            out.extend_from_slice(rgb);
        }
        if let Some(index) = transparent {
            out.extend_from_slice(&[0x21, 0xF9, 0x04, 0x01, 0, 0, index, 0]);
        }
        out.push(0x2C);
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&width.to_le_bytes());
        out.extend_from_slice(&height.to_le_bytes());
        out.push(if interlaced { 0x40 } else { 0 });
        out.push(2);
        let lzw = gif_lzw_literals(indices, 2);
        for chunk in lzw.chunks(255) {
            out.push(chunk.len() as u8);
            out.extend_from_slice(chunk);
        }
        out.push(0);
        out.push(0x3B);
        out
    }

    #[test]
    fn gif_decodes_palette_transparency_and_interlace() {
        let palette = [
            [255, 0, 0],
            [0, 255, 0],
            [0, 0, 255],
            [255, 255, 255],
        ];
        let gif = build_gif(2, 2, &palette, &[0, 1, 2, 3], Some(0), false);
        assert_eq!(ImageFormat::detect(&gif), Some(ImageFormat::Gif));
        let image = decode_image(&gif, None).unwrap();
        assert_eq!((image.width, image.height), (2, 2));
        assert_eq!(image.pixels[0], Color::TRANSPARENT);
        assert_eq!(image.pixels[1], Color::rgba(0, 255, 0, 255));
        assert_eq!(image.pixels[2], Color::rgba(0, 0, 255, 255));
        assert_eq!(image.pixels[3], Color::rgba(255, 255, 255, 255));

        let interlaced = build_gif(1, 4, &palette, &[0, 1, 2, 3], None, true);
        let image = decode_image(&interlaced, Some("image/gif")).unwrap();
        assert_eq!(image.pixels[0], Color::rgba(255, 0, 0, 255));
        assert_eq!(image.pixels[1], Color::rgba(0, 0, 255, 255));
        assert_eq!(image.pixels[2], Color::rgba(0, 255, 0, 255));
        assert_eq!(image.pixels[3], Color::rgba(255, 255, 255, 255));

        let url = format!("data:image/gif;base64,{}", jawn_web_core::pins::base64_encode(&gif));
        assert_eq!(decode_data_url(&url).unwrap(), decode_image(&gif, None).unwrap());
    }

    #[test]
    fn gif_rejects_missing_palette_and_truncated_frames() {
        let palette = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255]];
        let gif = build_gif(2, 2, &palette, &[0, 1, 2, 3], None, false);
        assert!(decode_image(&gif[..gif.len() - 5], None).is_err());

        let mut no_table = Vec::from(&b"GIF89a"[..]);
        no_table.extend_from_slice(&2u16.to_le_bytes());
        no_table.extend_from_slice(&2u16.to_le_bytes());
        no_table.extend_from_slice(&[0, 0, 0]);
        no_table.extend_from_slice(&[0x2C, 0, 0, 0, 0, 2, 0, 2, 0, 0, 2, 1, 0, 0]);
        assert!(decode_image(&no_table, None).is_err());
        assert!(decode_gif(&[b'G', b'I', b'F', b'8', b'9', b'a']).is_err());
    }

    fn build_minimal_jpeg(width: u16, height: u16) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(&[0xFF, 0xD8]);
        out.extend_from_slice(&[0xFF, 0xDB, 0x00, 0x43, 0x00]);
        out.extend_from_slice(&[1u8; 64]);
        out.extend_from_slice(&[0xFF, 0xC0, 0x00, 0x0B, 0x08]);
        out.extend_from_slice(&height.to_be_bytes());
        out.extend_from_slice(&width.to_be_bytes());
        out.extend_from_slice(&[0x01, 0x01, 0x11, 0x00]);
        out.extend_from_slice(&[0xFF, 0xC4, 0x00, 0x14, 0x00]);
        out.extend_from_slice(&[1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        out.push(0x00);
        out.extend_from_slice(&[0xFF, 0xC4, 0x00, 0x14, 0x10]);
        out.extend_from_slice(&[1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        out.push(0x00);
        out.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00]);
        let mcus_x = (width as usize + 7) / 8;
        let mcus_y = (height as usize + 7) / 8;
        for _ in 0..mcus_x * mcus_y {
            out.push(0x00);
        }
        out.extend_from_slice(&[0xFF, 0xD9]);
        out
    }

    #[test]
    fn jpeg_baseline_decodes_gray_blocks_and_rejects_progressive() {
        let jpeg = build_minimal_jpeg(8, 8);
        assert_eq!(ImageFormat::detect(&jpeg), Some(ImageFormat::Jpeg));
        assert_eq!(ImageFormat::from_mime("image/jpeg"), Some(ImageFormat::Jpeg));
        assert_eq!(
            ImageFormat::from_mime("image/jpeg; charset=binary"),
            Some(ImageFormat::Jpeg)
        );
        assert_eq!(ImageFormat::Jpeg.as_str(), "jpeg");
        let image = decode_image(&jpeg, None).unwrap();
        assert_eq!((image.width, image.height), (8, 8));
        assert_eq!(image.pixels.len(), 64);
        for pixel in &image.pixels {
            assert_eq!(*pixel, Color::rgba(128, 128, 128, 255));
        }
        let url = format!(
            "data:image/jpeg;base64,{}",
            jawn_web_core::pins::base64_encode(&jpeg)
        );
        assert_eq!(decode_data_url(&url).unwrap(), image);
        let big = build_minimal_jpeg(16, 16);
        let image = decode_image(&big, Some("image/jpeg")).unwrap();
        assert_eq!((image.width, image.height), (16, 16));
        assert_eq!(image.pixels[17], Color::rgba(128, 128, 128, 255));

        let mut progressive = jpeg.clone();
        let sof = progressive
            .windows(2)
            .position(|pair| pair == [0xFF, 0xC0])
            .unwrap();
        progressive[sof + 1] = 0xC2;
        assert!(decode_image(&progressive, None).is_err());
        assert!(decode_image(&jpeg[..jpeg.len() - 4], None).is_err());
        assert!(decode_image(&[0xFF, 0xD8, 0xFF, 0xD9], None).is_err());
        assert!(decode_image(&[0xFF, 0xD8], None).is_err());
        assert!(decode_image(&jpeg, Some("image/jpeg")).is_ok());
    }

    #[test]
    fn webp_vp8l_known_vector_decodes_and_rejects_corrupt_or_lossy() {
        // A 4x4 lossless WebP (VP8L, simple Huffman tables, no transforms)
        // encoded by hand and validated by ImageMagick: red #ff0000 and
        // #ff8000 in a checkerboard.
        let webp: Vec<u8> = vec![
            82, 73, 70, 70, 26, 0, 0, 0, 87, 69, 66, 80, 86, 80, 56, 76, 14, 0, 0, 0, 47, 3,
            192, 0, 0, 56, 0, 96, 255, 163, 255, 161, 165, 5,
        ];
        assert_eq!(ImageFormat::detect(&webp), Some(ImageFormat::WebP));
        assert_eq!(ImageFormat::from_mime("image/webp"), Some(ImageFormat::WebP));
        assert_eq!(ImageFormat::WebP.as_str(), "webp");
        let image = decode_image(&webp, None).unwrap();
        assert_eq!((image.width, image.height), (4, 4));
        assert_eq!(image.pixels[0], Color::rgba(255, 0, 0, 255));
        assert_eq!(image.pixels[1], Color::rgba(255, 128, 0, 255));
        assert_eq!(image.pixels[4], Color::rgba(255, 128, 0, 255));
        assert_eq!(image.pixels[5], Color::rgba(255, 0, 0, 255));
        let url = format!("data:image/webp;base64,{}", jawn_web_core::pins::base64_encode(&webp));
        assert_eq!(decode_data_url(&url).unwrap(), image);
        assert!(decode_image(&webp[..webp.len() - 3], None).is_err());
        let mut bad = Vec::from(&b"RIFF"[..]);
        bad.extend_from_slice(&20u32.to_le_bytes());
        bad.extend_from_slice(b"WEBP");
        bad.extend_from_slice(b"VP8 ");
        bad.extend_from_slice(&12u32.to_le_bytes());
        bad.extend_from_slice(&[0u8; 12]);
        assert!(decode_image(&bad, None).unwrap_err().contains("VP8"));
    }

    #[test]
    fn data_url_decodes_png_and_rejects_bad_input() {
        let raw = vec![0, 9, 8, 7];
        let png = build_png(3, 1, 0, &raw, &[]);
        let url = format!("data:image/png;base64,{}", jawn_web_core::pins::base64_encode(&png));
        let image = decode_data_url(&url).unwrap();
        assert_eq!(image.pixels[0], Color::rgba(9, 9, 9, 255));
        assert_eq!(image.pixels[2], Color::rgba(7, 7, 7, 255));

        assert!(decode_data_url("http://example.com/a.png").is_err());
        assert!(decode_data_url("data:image/png;base64,!!!").is_err());
        assert!(decode_data_url("data:image/gif;base64,AAAA").is_err());
        assert!(decode_image(&png, Some("image/jpeg")).is_err());
        assert!(decode_image(b"not an image", None).is_err());
        assert!(decode_image(&png[..png.len() - 5], None).is_err());
    }

    #[test]
    fn image_dimension_and_corrupt_stream_caps_are_enforced() {
        let mut ihdr = Vec::new();
        ihdr.extend_from_slice(&(MAX_IMAGE_DIMENSION + 1).to_be_bytes());
        ihdr.extend_from_slice(&1u32.to_be_bytes());
        ihdr.extend_from_slice(&[8, 6, 0, 0, 0]);
        let mut png = Vec::from(PNG_SIGNATURE);
        png.extend_from_slice(&png_chunk(b"IHDR", &ihdr));
        png.extend_from_slice(&png_chunk(b"IEND", &[]));
        assert!(decode_png(&png).is_err());

        let mut bad = zlib_stored(&[0, 1, 2, 3]);
        let last = bad.len() - 1;
        bad[last] ^= 0xff;
        assert!(inflate_zlib(&bad, 16).is_err());
    }

    fn tiny_webp_icon() -> Vec<u8> {
        // A 4x4 VP8L lossless WebP (red/#ff8000 checker), the known vector above.
        vec![
            82, 73, 70, 70, 26, 0, 0, 0, 87, 69, 66, 80, 86, 80, 56, 76, 14, 0, 0, 0, 47, 3,
            192, 0, 0, 56, 0, 96, 255, 163, 255, 161, 165, 5,
        ]
    }

    #[test]
    fn load_image_source_advertises_webp_and_decodes_the_sidecar() {
        use std::io::{Read, Write};
        use std::net::TcpListener;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let body = tiny_webp_icon();
        let handle = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).unwrap();
            let req = String::from_utf8_lossy(&buf[..n]).to_string();
            assert!(
                req.starts_with("GET /icons/sets/outline/trash.svg "),
                "{req}"
            );
            assert!(
                req.to_ascii_lowercase().contains("accept: image/webp"),
                "{req}"
            );
            let head = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: image/webp\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            stream.write_all(head.as_bytes()).unwrap();
            stream.write_all(&body).unwrap();
            stream.flush().unwrap();
        });
        let network = Network::with_transport(jawn_web_net::net::TcpTransport::default());
        let cookies = CookieJar::new();
        let page = format!("http://{addr}/manager");
        let image = load_image_source(&page, "/icons/sets/outline/trash.svg", &network, &cookies)
            .unwrap();
        assert_eq!((image.width, image.height), (4, 4));
        assert_eq!(image.pixels[0], Color::rgba(255, 0, 0, 255));
        handle.join().unwrap();
    }

    #[test]
    fn image_cache_evicts_least_recently_used_under_byte_and_entry_caps() {
        // (job 00000592) 4x4 images are 64 bytes of pixels.
        fn tiny_image(color: Color) -> ImageData {
            ImageData {
                width: 4,
                height: 4,
                pixels: vec![color; 16],
            }
        }
        let cache = ImageCache::with_limits(128, 2);
        let clipped_a = cache.insert("a", Some(tiny_image(Color::rgba(255, 0, 0, 255))));
        cache.insert("b", Some(tiny_image(Color::rgba(0, 255, 0, 255))));
        cache.insert("c", Some(tiny_image(Color::rgba(0, 0, 255, 255))));
        assert!(cache.cached_bytes() <= 128, "bytes {}", cache.cached_bytes());
        assert!(cache.len() <= 2);
        assert!(cache.get("a").is_none(), "least recently used evicted");
        assert!(cache.get("c").is_some());
        // An Arc cloned out before eviction still paints correctly.
        assert_eq!(
            clipped_a.expect("insert returns the image").pixels[0],
            Color::rgba(255, 0, 0, 255)
        );

        // get() refreshes recency: touching "a" makes "b" the victim.
        let cache = ImageCache::with_limits(128, 512);
        cache.insert("a", Some(tiny_image(Color::rgba(255, 0, 0, 255))));
        cache.insert("b", Some(tiny_image(Color::rgba(0, 255, 0, 255))));
        assert!(cache.get("a").is_some());
        cache.insert("c", Some(tiny_image(Color::rgba(0, 0, 255, 255))));
        assert!(cache.get("a").is_some(), "touched entry survives");
        assert!(cache.get("b").is_none(), "untouched entry evicted");

        // Replacing a key does not double-count its bytes.
        let cache = ImageCache::with_limits(128, 512);
        cache.insert("a", Some(tiny_image(Color::rgba(255, 0, 0, 255))));
        cache.insert("a", Some(tiny_image(Color::rgba(0, 255, 0, 255))));
        assert_eq!(cache.cached_bytes(), 64);
        assert_eq!(cache.len(), 1);

        // An image larger than the whole budget is returned but not retained.
        let cache = ImageCache::with_limits(16, 512);
        let big = cache.insert("big", Some(tiny_image(Color::rgba(9, 9, 9, 255))));
        assert!(big.is_some());
        assert!(cache.get("big").is_none());
        assert_eq!(cache.cached_bytes(), 0);

        // Remembered failures count toward the entry cap and evict by LRU.
        let cache = ImageCache::with_limits(1 << 20, 2);
        cache.insert("missing-a", None);
        cache.insert("missing-b", None);
        cache.insert("missing-c", None);
        assert_eq!(cache.len(), 2);
        assert!(!cache.is_known("missing-a"));
        assert!(cache.is_known("missing-c"));
    }

    #[test]
    fn image_cache_preloads_distinct_img_sources_once() {
        use std::io::{Read, Write};
        use std::net::TcpListener;
        use std::sync::atomic::{AtomicUsize, Ordering};
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let hits = std::sync::Arc::new(AtomicUsize::new(0));
        let seen = hits.clone();
        let body = tiny_webp_icon();
        std::thread::spawn(move || {
            for _ in 0..2 {
                let Ok((mut stream, _)) = listener.accept() else {
                    break;
                };
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).unwrap();
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                seen.fetch_add(1, Ordering::SeqCst);
                let missing = req.contains("/missing.svg");
                let status = if missing { "404 Not Found" } else { "200 OK" };
                let payload: &[u8] = if missing { &[] } else { &body };
                let head = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: image/webp\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    payload.len()
                );
                let _ = stream.write_all(head.as_bytes());
                let _ = stream.write_all(payload);
                let _ = stream.flush();
            }
        });
        let cache = ImageCache::new();
        let network = Network::with_transport(jawn_web_net::net::TcpTransport::default());
        let cookies = CookieJar::new();
        let page = format!("http://{addr}/manager");
        let document = jawn_web_text::html::parse(
            "<body><img src=\"/icons/sets/outline/trash.svg\"><img src=\"/icons/sets/outline/trash.svg\"><img src=\"/icons/sets/outline/missing.svg\"></body>",
        );
        assert_eq!(
            cache.preload_document(&page, &document, &network, &cookies),
            2
        );
        assert!(cache.get("/icons/sets/outline/trash.svg").is_some());
        assert!(cache.is_known("/icons/sets/outline/missing.svg"));
        assert!(cache
            .get("/icons/sets/outline/missing.svg")
            .is_none());
        // A second pass resolves nothing: successes and failures are remembered.
        assert_eq!(
            cache.preload_document(&page, &document, &network, &cookies),
            0
        );
        assert_eq!(hits.load(Ordering::SeqCst), 2);
    }
}
