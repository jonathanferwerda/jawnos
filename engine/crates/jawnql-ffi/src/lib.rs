//! jawnql-ffi: the C ABI and wire-protocol boundary for the Perl `DBD::JawnQL`
//! adapter and the desktop Python client.
//!
//! Slice 1 implements the storage handle exports over [`jawnql_storage`]:
//! `store_create` / `store_open` return an opaque [`StoreHandle`]; page
//! read/write, commit, checkpoint, check (JSON), compact, backup, restore and
//! rekey return `0` on success and `-1` on failure, with the stable error code
//! and message readable from `storage_last_error_code()` / `storage_last_error()`.
//! Output parameters are written only on success except `store_read_page`,
//! which reports the required length in `out_len`.
//!
//! The ABI names (`store_*`, `storage_last_error*`) are the contract db-slice
//! and the adapter/CLI agreed for slice 1. Handles are single-threaded like the
//! store they wrap; the caller serialises access.

use std::cell::RefCell;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;

use jawnql_storage::{Store, StoreOptions, DEFAULT_CACHE_LIMIT_BYTES};

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-ffi";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// ABI success return value.
pub const FFI_OK: c_int = 0;
/// ABI failure return value; details are in `storage_last_error*()`.
pub const FFI_ERROR: c_int = -1;

/// Opaque store handle handed to C callers. Holds an open [`Store`].
pub struct StoreHandle {
    inner: Store,
}

type FfiError = (&'static str, String);
type FfiResult<T> = Result<T, FfiError>;

thread_local! {
    static LAST_ERROR: RefCell<(CString, CString)> = RefCell::new((
        CString::new("OK").expect("static code"),
        CString::new("").expect("empty message"),
    ));
}

fn sanitize_text(s: &str) -> String {
    s.replace('\0', " ")
}

fn set_last_error(code: &'static str, message: &str) {
    let c = CString::new(sanitize_text(code)).unwrap_or_else(|_| CString::new("ERROR").expect("static"));
    let m = CString::new(sanitize_text(message)).unwrap_or_else(|_| CString::new("").expect("empty"));
    LAST_ERROR.with(|cell| *cell.borrow_mut() = (c, m));
}

fn clear_last_error() {
    set_last_error("OK", "");
}

fn ffi_run(op: impl FnOnce() -> FfiResult<()>) -> c_int {
    match catch_unwind(AssertUnwindSafe(op)) {
        Ok(Ok(())) => {
            clear_last_error();
            FFI_OK
        }
        Ok(Err((code, message))) => {
            set_last_error(code, &message);
            FFI_ERROR
        }
        Err(_) => {
            set_last_error("PANIC", "internal panic in jawnql-ffi");
            FFI_ERROR
        }
    }
}

fn storage_err(e: jawnql_storage::StorageError) -> FfiError {
    (e.code, e.message)
}

fn c_path(ptr: *const c_char, what: &'static str) -> FfiResult<PathBuf> {
    if ptr.is_null() {
        return Err(("INVALID_ARGUMENT", format!("{what} path is null")));
    }
    let text = unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|_| ("INVALID_ARGUMENT", format!("{what} path is not valid UTF-8")))?;
    if text.is_empty() {
        return Err(("INVALID_ARGUMENT", format!("{what} path is empty")));
    }
    Ok(PathBuf::from(text))
}

fn c_key(ptr: *const u8, len: usize) -> FfiResult<[u8; 32]> {
    if ptr.is_null() {
        return Err(("INVALID_ARGUMENT", "house key pointer is null".to_string()));
    }
    if len != 32 {
        return Err(("INVALID_ARGUMENT", format!("house key length must be 32 (got {len})")));
    }
    let mut key = [0u8; 32];
    key.copy_from_slice(unsafe { std::slice::from_raw_parts(ptr, 32) });
    Ok(key)
}

fn c_bytes(ptr: *const u8, len: usize) -> FfiResult<Vec<u8>> {
    if len == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(("INVALID_ARGUMENT", "payload pointer is null".to_string()));
    }
    Ok(unsafe { std::slice::from_raw_parts(ptr, len) }.to_vec())
}

fn write_u64(ptr: *mut u64, value: u64, what: &'static str) -> FfiResult<()> {
    if ptr.is_null() {
        return Err(("INVALID_ARGUMENT", format!("{what} out pointer is null")));
    }
    unsafe { ptr::write(ptr, value) };
    Ok(())
}

fn write_c_int(ptr: *mut c_int, value: c_int, what: &'static str) -> FfiResult<()> {
    if ptr.is_null() {
        return Err(("INVALID_ARGUMENT", format!("{what} out pointer is null")));
    }
    unsafe { ptr::write(ptr, value) };
    Ok(())
}

fn page_type_from_id(id: u8) -> FfiResult<jawnql_page::PageType> {
    jawnql_page::PageType::from_id(id).map_err(|e| (e.code, e.message))
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    for ch in s.chars() {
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
    out
}

fn check_report_json(r: &jawnql_storage::CheckReport) -> String {
    let failure = match &r.first_failure {
        Some(f) => format!(
            "{{\"code\":\"{}\",\"page\":{},\"message\":\"{}\"}}",
            json_escape(f.code),
            f.page.map(|p| p.to_string()).unwrap_or_else(|| "null".to_string()),
            json_escape(&f.message)
        ),
        None => "null".to_string(),
    };
    format!(
        "{{\"ok\":{},\"quick\":{},\"pages_checked\":{},\"superblock_generation\":{},\"first_failure\":{}}}",
        r.ok, r.quick, r.pages_checked, r.superblock_generation, failure
    )
}

/// Library version as a NUL-terminated C string.
#[no_mangle]
pub extern "C" fn jawnql_ffi_version() -> *const c_char {
    static VERSION_C: &str = concat!(env!("CARGO_PKG_VERSION"), "\0");
    VERSION_C.as_ptr() as *const c_char
}

/// Last error code on this thread (stable code such as `KEY_WRONG`, or `OK`).
#[no_mangle]
pub extern "C" fn storage_last_error_code() -> *const c_char {
    LAST_ERROR.with(|cell| cell.borrow().0.as_ptr())
}

/// Last error message on this thread (empty after success).
#[no_mangle]
pub extern "C" fn storage_last_error() -> *const c_char {
    LAST_ERROR.with(|cell| cell.borrow().1.as_ptr())
}

/// Free a string returned by this library (for example `store_check_json`).
///
/// # Safety
/// `s` must be null or a pointer returned by this library and not freed twice.
#[no_mangle]
pub unsafe extern "C" fn storage_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}

/// Create a new encrypted store at `path`, wrapping its DEK under the given
/// 32-byte house key and `key_epoch`. `page_size == 0` uses 8192,
/// `cipher_suite == 0` uses 1 (AES-256-GCM).
#[no_mangle]
pub extern "C" fn store_create(
    path: *const c_char,
    house_key: *const u8,
    key_len: usize,
    key_epoch: u32,
    page_size: usize,
    cipher_suite: u8,
    codec_id: u8,
    out_handle: *mut *mut StoreHandle,
) -> c_int {
    ffi_run(|| {
        if out_handle.is_null() {
            return Err(("INVALID_ARGUMENT", "out_handle is null".to_string()));
        }
        let path = c_path(path, "database")?;
        let key = c_key(house_key, key_len)?;
        let opts = StoreOptions {
            page_size: if page_size == 0 { 8192 } else { page_size },
            cipher_suite: if cipher_suite == 0 { 1 } else { cipher_suite },
            codec_id,
            cache_limit_bytes: DEFAULT_CACHE_LIMIT_BYTES,
        };
        let store = Store::create(&path, &key, key_epoch, opts).map_err(storage_err)?;
        unsafe { ptr::write(out_handle, Box::into_raw(Box::new(StoreHandle { inner: store }))) };
        Ok(())
    })
}

/// Open an existing store, recovering its WAL, with the 32-byte house key.
#[no_mangle]
pub extern "C" fn store_open(
    path: *const c_char,
    house_key: *const u8,
    key_len: usize,
    out_handle: *mut *mut StoreHandle,
) -> c_int {
    ffi_run(|| {
        if out_handle.is_null() {
            return Err(("INVALID_ARGUMENT", "out_handle is null".to_string()));
        }
        let path = c_path(path, "database")?;
        let key = c_key(house_key, key_len)?;
        let store = Store::open(&path, &key).map_err(storage_err)?;
        unsafe { ptr::write(out_handle, Box::into_raw(Box::new(StoreHandle { inner: store }))) };
        Ok(())
    })
}

/// Close a handle created by `store_create` or `store_open`.
#[no_mangle]
pub extern "C" fn store_close(handle: *mut StoreHandle) -> c_int {
    ffi_run(|| {
        if handle.is_null() {
            return Err(("INVALID_ARGUMENT", "store handle is null".to_string()));
        }
        unsafe { drop(Box::from_raw(handle)) };
        Ok(())
    })
}

/// Allocate a new page of `page_type` with `payload`; writes its page number.
#[no_mangle]
pub extern "C" fn store_put_page(
    handle: *mut StoreHandle,
    page_type: u8,
    payload: *const u8,
    payload_len: usize,
    out_page: *mut u64,
) -> c_int {
    ffi_run(|| {
        let handle = unsafe { handle.as_mut() }.ok_or(("INVALID_ARGUMENT", "store handle is null".to_string()))?;
        let page_type = page_type_from_id(page_type)?;
        let payload = c_bytes(payload, payload_len)?;
        let page = handle.inner.put_page(page_type, &payload).map_err(storage_err)?;
        write_u64(out_page, page, "out_page")?;
        Ok(())
    })
}

/// Replace an existing page's payload and type.
#[no_mangle]
pub extern "C" fn store_update_page(
    handle: *mut StoreHandle,
    page_no: u64,
    page_type: u8,
    payload: *const u8,
    payload_len: usize,
) -> c_int {
    ffi_run(|| {
        let handle = unsafe { handle.as_mut() }.ok_or(("INVALID_ARGUMENT", "store handle is null".to_string()))?;
        let page_type = page_type_from_id(page_type)?;
        let payload = c_bytes(payload, payload_len)?;
        handle.inner.update_page(page_no, page_type, &payload).map_err(storage_err)?;
        Ok(())
    })
}

/// Decrypt and read one page payload. Pass `out_buf` null (or `buf_len` 0) to
/// learn the needed size in `out_len`; a too-small buffer reports
/// `BUFFER_TOO_SMALL` and the required size in `out_len`.
///
/// # Safety
/// `out_buf` must be writable for `buf_len` bytes when non-null.
#[no_mangle]
pub unsafe extern "C" fn store_read_page(
    handle: *mut StoreHandle,
    page_no: u64,
    out_buf: *mut u8,
    buf_len: usize,
    out_len: *mut usize,
) -> c_int {
    ffi_run(|| {
        let handle = handle.as_mut().ok_or(("INVALID_ARGUMENT", "store handle is null".to_string()))?;
        if out_len.is_null() {
            return Err(("INVALID_ARGUMENT", "out_len is null".to_string()));
        }
        let data = handle.inner.read_page(page_no).map_err(storage_err)?;
        ptr::write(out_len, data.len());
        if out_buf.is_null() || buf_len == 0 {
            return Ok(());
        }
        if buf_len < data.len() {
            return Err(("BUFFER_TOO_SMALL", format!("need {} bytes", data.len())));
        }
        ptr::copy_nonoverlapping(data.as_ptr(), out_buf, data.len());
        Ok(())
    })
}

/// Commit buffered changes; writes the commit LSN, commit sequence and the
/// superblock generation.
#[no_mangle]
pub extern "C" fn store_commit(
    handle: *mut StoreHandle,
    out_lsn: *mut u64,
    out_commit_seq: *mut u64,
    out_generation: *mut u64,
) -> c_int {
    ffi_run(|| {
        let handle = unsafe { handle.as_mut() }.ok_or(("INVALID_ARGUMENT", "store handle is null".to_string()))?;
        let info = handle.inner.commit().map_err(storage_err)?;
        write_u64(out_lsn, info.lsn, "out_lsn")?;
        write_u64(out_commit_seq, info.commit_seq, "out_commit_seq")?;
        write_u64(out_generation, info.generation, "out_generation")?;
        Ok(())
    })
}

/// Checkpoint dirty pages and report LSN, page count, generation and whether
/// the WAL was recycled.
#[no_mangle]
pub extern "C" fn store_checkpoint(
    handle: *mut StoreHandle,
    out_lsn: *mut u64,
    out_page_count: *mut u64,
    out_generation: *mut u64,
    out_wal_recycled: *mut c_int,
) -> c_int {
    ffi_run(|| {
        let handle = unsafe { handle.as_mut() }.ok_or(("INVALID_ARGUMENT", "store handle is null".to_string()))?;
        let info = handle.inner.checkpoint().map_err(storage_err)?;
        write_u64(out_lsn, info.lsn, "out_lsn")?;
        write_u64(out_page_count, info.page_count, "out_page_count")?;
        write_u64(out_generation, info.generation, "out_generation")?;
        write_c_int(out_wal_recycled, if info.wal_recycled { 1 } else { 0 }, "out_wal_recycled")?;
        Ok(())
    })
}

/// Run integrity check over the store and return its report as a JSON C string
/// (free with `storage_string_free`). The store is opened by the caller's
/// handle; `quick` is nonzero for the superblock/catalog sample check.
#[no_mangle]
pub extern "C" fn store_check_json(
    handle: *mut StoreHandle,
    quick: c_int,
    out_json: *mut *mut c_char,
) -> c_int {
    ffi_run(|| {
        let handle = unsafe { handle.as_mut() }.ok_or(("INVALID_ARGUMENT", "store handle is null".to_string()))?;
        if out_json.is_null() {
            return Err(("INVALID_ARGUMENT", "out_json is null".to_string()));
        }
        let report = handle.inner.check(quick != 0);
        let c = CString::new(check_report_json(&report))
            .map_err(|_| ("FORMAT", "report JSON contained NUL".to_string()))?;
        unsafe { ptr::write(out_json, c.into_raw()) };
        Ok(())
    })
}

/// Compact/rewrite the store and report page counts and reclaimed bytes.
#[no_mangle]
pub extern "C" fn store_compact(
    handle: *mut StoreHandle,
    out_pages_before: *mut u64,
    out_pages_after: *mut u64,
    out_bytes_reclaimed: *mut u64,
) -> c_int {
    ffi_run(|| {
        let handle = unsafe { handle.as_mut() }.ok_or(("INVALID_ARGUMENT", "store handle is null".to_string()))?;
        let report = handle.inner.compact().map_err(storage_err)?;
        write_u64(out_pages_before, report.pages_before, "out_pages_before")?;
        write_u64(out_pages_after, report.pages_after, "out_pages_after")?;
        write_u64(out_bytes_reclaimed, report.bytes_reclaimed, "out_bytes_reclaimed")?;
        Ok(())
    })
}

/// Write an encrypted backup to `dest_path` and report pages, bytes and the
/// snapshot sequence.
#[no_mangle]
pub extern "C" fn store_backup(
    handle: *mut StoreHandle,
    dest_path: *const c_char,
    out_pages: *mut u64,
    out_bytes: *mut u64,
    out_snapshot_seq: *mut u64,
) -> c_int {
    ffi_run(|| {
        let handle = unsafe { handle.as_mut() }.ok_or(("INVALID_ARGUMENT", "store handle is null".to_string()))?;
        let dest = c_path(dest_path, "backup destination")?;
        let report = handle.inner.backup(&dest).map_err(storage_err)?;
        write_u64(out_pages, report.pages, "out_pages")?;
        write_u64(out_bytes, report.bytes, "out_bytes")?;
        write_u64(out_snapshot_seq, report.snapshot_seq, "out_snapshot_seq")?;
        Ok(())
    })
}

/// Restore an encrypted backup into a fresh store at `dest_path`, verifying
/// the pages against the manifest.
#[no_mangle]
pub extern "C" fn store_restore(
    src_path: *const c_char,
    dest_path: *const c_char,
    house_key: *const u8,
    key_len: usize,
    out_pages: *mut u64,
    out_bytes: *mut u64,
    out_verified: *mut c_int,
) -> c_int {
    ffi_run(|| {
        let src = c_path(src_path, "backup source")?;
        let dest = c_path(dest_path, "database destination")?;
        let key = c_key(house_key, key_len)?;
        let report = Store::restore(&src, &dest, &key).map_err(storage_err)?;
        write_u64(out_pages, report.pages, "out_pages")?;
        write_u64(out_bytes, report.bytes, "out_bytes")?;
        write_c_int(out_verified, if report.verified { 1 } else { 0 }, "out_verified")?;
        Ok(())
    })
}

/// Rewrap the file DEK under a new house key and key epoch (K_house rotation).
#[no_mangle]
pub extern "C" fn store_rekey(
    handle: *mut StoreHandle,
    new_house_key: *const u8,
    new_key_len: usize,
    new_epoch: u32,
) -> c_int {
    ffi_run(|| {
        let handle = unsafe { handle.as_mut() }.ok_or(("INVALID_ARGUMENT", "store handle is null".to_string()))?;
        let key = c_key(new_house_key, new_key_len)?;
        handle.inner.rekey(&key, new_epoch).map_err(storage_err)?;
        Ok(())
    })
}

/// Slice 6 service boundary: read a running `jawnqld`'s status over its
/// local socket and return the rendered metrics (`json` nonzero for the
/// JSON line, else the text block) as a C string (free with
/// `storage_string_free`). The Perl/Python adapters can report status
/// without opening the database file or the DEK.
#[no_mangle]
pub extern "C" fn jawnql_ffi_service_status(
    socket_path: *const c_char,
    client_name: *const c_char,
    json: c_int,
    out_json: *mut *mut c_char,
) -> c_int {
    ffi_run(|| {
        if out_json.is_null() {
            return Err(("INVALID_ARGUMENT", "out_json is null".to_string()));
        }
        let path = c_path(socket_path, "socket")?;
        let name = if client_name.is_null() {
            "jawnos-ffi".to_string()
        } else {
            unsafe { CStr::from_ptr(client_name) }
                .to_str()
                .map_err(|_| ("INVALID_ARGUMENT", "client name is not valid UTF-8".to_string()))?
                .to_string()
        };
        let name = if name.is_empty() { "jawnos-ffi".to_string() } else { name };
        let mut client = jawnql_service::transport::connect(&path)
            .map_err(|e| ("SERVICE_CONNECT", format!("connect: {}: {}", e.code(), e)))?;
        let (session, token) = client
            .hello(&name)
            .map_err(|e| ("SERVICE_AUTH", format!("hello: {}: {}", e.code(), e)))?;
        let metrics = client
            .status(session, &token)
            .map_err(|e| ("SERVICE_STATUS", format!("status: {}: {}", e.code(), e)))?;
        let _ = client.bye(session, &token);
        let text = if json != 0 {
            jawnql_service::ops::status_json(&metrics)
        } else {
            jawnql_service::ops::status_text(&metrics)
        };
        let c = CString::new(text)
            .map_err(|_| ("FORMAT", "status text contained NUL".to_string()))?;
        unsafe { ptr::write(out_json, c.into_raw()) };
        Ok(())
    })
}

fn c_client_name(ptr: *const c_char) -> FfiResult<String> {
    if ptr.is_null() {
        return Ok("jawnos-ffi".to_string());
    }
    let name = unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|_| ("INVALID_ARGUMENT", "client name is not valid UTF-8".to_string()))?;
    Ok(if name.is_empty() { "jawnos-ffi".to_string() } else { name.to_string() })
}

fn c_text(ptr: *const c_char, what: &'static str) -> FfiResult<String> {
    if ptr.is_null() {
        return Err(("INVALID_ARGUMENT", format!("{what} is null")));
    }
    let text = unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|_| ("INVALID_ARGUMENT", format!("{what} is not valid UTF-8")))?;
    if text.is_empty() {
        return Err(("INVALID_ARGUMENT", format!("{what} is empty")));
    }
    Ok(text.to_string())
}

fn doctor_report_json(r: &jawnql_service::ops::DoctorReport) -> String {
    let failure = match &r.check.first_failure {
        Some(f) => format!(
            "{{\"code\":\"{}\",\"page\":{},\"message\":\"{}\"}}",
            json_escape(f.code),
            f.page.map(|p| p.to_string()).unwrap_or_else(|| "null".to_string()),
            json_escape(&f.message)
        ),
        None => "null".to_string(),
    };
    format!(
        "{{\"ok\":{},\"quick\":{},\"pages_checked\":{},\"superblock_generation\":{},\"lock_present\":{},\"first_failure\":{}}}\n",
        r.check.ok, r.check.quick, r.check.pages_checked, r.check.superblock_generation, r.lock_present, failure
    )
}

/// Slice 6: online backup through a running `jawnqld` socket. Returns
/// `{"ok":true,"dest":…,"pages":…,"bytes":…,"snapshot_seq":…}` as a C
/// string (free with `storage_string_free`). The daemon owns the store;
/// nothing here opens the database file or the DEK.
#[no_mangle]
pub extern "C" fn jawnql_ffi_service_backup(
    socket_path: *const c_char,
    client_name: *const c_char,
    dest: *const c_char,
    out_json: *mut *mut c_char,
) -> c_int {
    ffi_run(|| {
        if out_json.is_null() {
            return Err(("INVALID_ARGUMENT", "out_json is null".to_string()));
        }
        let path = c_path(socket_path, "socket")?;
        let name = c_client_name(client_name)?;
        let dest = c_text(dest, "backup destination")?;
        let mut client = jawnql_service::transport::connect(&path)
            .map_err(|e| ("SERVICE_CONNECT", format!("connect: {}: {}", e.code(), e)))?;
        let (session, token) = client
            .hello(&name)
            .map_err(|e| ("SERVICE_AUTH", format!("hello: {}: {}", e.code(), e)))?;
        let report = client
            .backup(session, &token, &dest)
            .map_err(|e| ("SERVICE_BACKUP", format!("backup: {}: {}", e.code(), e)))?;
        let _ = client.bye(session, &token);
        let (pages, bytes, snapshot_seq) = jawnql_service::embedded::decode_backup_report(&report)
            .map_err(|e| ("REPORT", format!("backup report: {e}")))?;
        let text = format!(
            "{{\"ok\":true,\"dest\":\"{}\",\"pages\":{},\"bytes\":{},\"snapshot_seq\":{}}}\n",
            json_escape(&dest), pages, bytes, snapshot_seq
        );
        let c = CString::new(text).map_err(|_| ("FORMAT", "backup report contained NUL".to_string()))?;
        unsafe { ptr::write(out_json, c.into_raw()) };
        Ok(())
    })
}

/// Slice 6: restore a backup into a new database path through the running
/// `jawnqld`. Returns `{"ok":true,"src":…,"dest":…,"pages":…,"bytes":…,"verified":…}`.
#[no_mangle]
pub extern "C" fn jawnql_ffi_service_restore(
    socket_path: *const c_char,
    client_name: *const c_char,
    src: *const c_char,
    dest: *const c_char,
    out_json: *mut *mut c_char,
) -> c_int {
    ffi_run(|| {
        if out_json.is_null() {
            return Err(("INVALID_ARGUMENT", "out_json is null".to_string()));
        }
        let path = c_path(socket_path, "socket")?;
        let name = c_client_name(client_name)?;
        let src = c_text(src, "backup source")?;
        let dest = c_text(dest, "restore destination")?;
        let mut client = jawnql_service::transport::connect(&path)
            .map_err(|e| ("SERVICE_CONNECT", format!("connect: {}: {}", e.code(), e)))?;
        let (session, token) = client
            .hello(&name)
            .map_err(|e| ("SERVICE_AUTH", format!("hello: {}: {}", e.code(), e)))?;
        let report = client
            .restore(session, &token, &src, &dest)
            .map_err(|e| ("SERVICE_RESTORE", format!("restore: {}: {}", e.code(), e)))?;
        let _ = client.bye(session, &token);
        let (pages, bytes, verified) = jawnql_service::embedded::decode_restore_report(&report)
            .map_err(|e| ("REPORT", format!("restore report: {e}")))?;
        let text = format!(
            "{{\"ok\":true,\"src\":\"{}\",\"dest\":\"{}\",\"pages\":{},\"bytes\":{},\"verified\":{}}}\n",
            json_escape(&src), json_escape(&dest), pages, bytes, verified
        );
        let c = CString::new(text).map_err(|_| ("FORMAT", "restore report contained NUL".to_string()))?;
        unsafe { ptr::write(out_json, c.into_raw()) };
        Ok(())
    })
}

/// Slice 6: offline integrity check of an encrypted store with the 32-byte
/// house key (`quick` nonzero samples superblock-adjacent pages; 0 checks
/// every page, the `verify` form). Returns the `jawnql doctor --json` body
/// as a C string (free with `storage_string_free`).
#[no_mangle]
pub extern "C" fn jawnql_ffi_doctor(
    db_path: *const c_char,
    house_key: *const u8,
    key_len: usize,
    quick: c_int,
    out_json: *mut *mut c_char,
) -> c_int {
    ffi_run(|| {
        if out_json.is_null() {
            return Err(("INVALID_ARGUMENT", "out_json is null".to_string()));
        }
        let db = c_path(db_path, "database")?;
        let key = c_key(house_key, key_len)?;
        let holder = jawnql_service::ops::KeyHolder::from_bytes(key);
        let report = jawnql_service::ops::doctor(&db, &holder, quick != 0)
            .map_err(|e| ("DOCTOR", format!("doctor: {}: {}", e.code, e.message)))?;
        let c = CString::new(doctor_report_json(&report))
            .map_err(|_| ("FORMAT", "doctor report contained NUL".to_string()))?;
        unsafe { ptr::write(out_json, c.into_raw()) };
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-ffi");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn version_c_string_is_nul_terminated() {
        let ptr = jawnql_ffi_version();
        let version = unsafe { CStr::from_ptr(ptr) }.to_str().expect("version utf8");
        assert_eq!(version, VERSION);
    }

    #[test]
    fn service_ops_report_null_and_dead_socket_errors() {
        let sock = CString::new("/tmp/jawnql-ffi-no-such-socket-v2").unwrap();
        let dest = CString::new("/tmp/jawnql-ffi-dest").unwrap();
        let mut out: *mut c_char = ptr::null_mut();
        assert_eq!(
            jawnql_ffi_service_backup(sock.as_ptr(), ptr::null(), dest.as_ptr(), &mut out),
            FFI_ERROR
        );
        assert!(out.is_null());
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "SERVICE_CONNECT");
        assert_eq!(
            jawnql_ffi_service_restore(sock.as_ptr(), ptr::null(), dest.as_ptr(), dest.as_ptr(), &mut out),
            FFI_ERROR
        );
        assert!(out.is_null());
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "SERVICE_CONNECT");
        assert_eq!(
            jawnql_ffi_service_backup(sock.as_ptr(), ptr::null(), ptr::null(), &mut out),
            FFI_ERROR
        );
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "INVALID_ARGUMENT");
        assert_eq!(
            jawnql_ffi_doctor(ptr::null(), [0u8; 32].as_ptr(), 32, 1, &mut out),
            FFI_ERROR
        );
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "INVALID_ARGUMENT");
        assert_eq!(
            jawnql_ffi_doctor(dest.as_ptr(), ptr::null(), 32, 1, ptr::null_mut()),
            FFI_ERROR
        );
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "INVALID_ARGUMENT");
    }

    #[test]
    fn service_status_reports_dead_socket_and_null_arguments() {
        let sock = CString::new("/tmp/jawnql-ffi-no-such-socket").unwrap();
        let mut out: *mut c_char = ptr::null_mut();
        assert_eq!(
            jawnql_ffi_service_status(sock.as_ptr(), ptr::null(), 1, &mut out),
            FFI_ERROR
        );
        assert!(out.is_null());
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "SERVICE_CONNECT");
        assert_eq!(
            jawnql_ffi_service_status(sock.as_ptr(), ptr::null(), 1, ptr::null_mut()),
            FFI_ERROR
        );
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "INVALID_ARGUMENT");
    }

    #[test]
    fn null_handles_and_paths_report_invalid_argument() {
        assert_eq!(store_close(ptr::null_mut()), FFI_ERROR);
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "INVALID_ARGUMENT");
        let mut h: *mut StoreHandle = ptr::null_mut();
        assert_eq!(store_open(ptr::null(), [0u8; 32].as_ptr(), 32, &mut h), FFI_ERROR);
        assert!(h.is_null());
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "INVALID_ARGUMENT");
        let msg = unsafe { CStr::from_ptr(storage_last_error()) }.to_str().unwrap();
        assert!(msg.contains("null"));
        // Short key is rejected before touching the filesystem.
        let path = CString::new("/tmp/does-not-matter").unwrap();
        assert_eq!(store_open(path.as_ptr(), [0u8; 32].as_ptr(), 16, &mut h), FFI_ERROR);
        let code = unsafe { CStr::from_ptr(storage_last_error_code()) }.to_str().unwrap();
        assert_eq!(code, "INVALID_ARGUMENT");
    }
}
