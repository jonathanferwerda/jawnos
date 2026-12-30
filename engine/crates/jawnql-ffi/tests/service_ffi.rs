//! Live round trip for the slice 6 service FFI boundary: status, online
//! backup and restore through a real in-process `jawnqld` (a `ServiceCore`
//! serving a `DurableHandler` over a temp encrypted store), plus the
//! offline doctor check with the same house key.

use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::PathBuf;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};

use jawnql_ffi::*;
use jawnql_service::embedded::DurableHandler;
use jawnql_service::transport::LocalServer;
use jawnql_service::ServiceCore;

static COUNTER: AtomicU64 = AtomicU64::new(0);

fn temp_dir(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    let n = COUNTER.fetch_add(1, Ordering::SeqCst);
    path.push(format!("jawnql-ffi-svc-{}-{}-{}", name, std::process::id(), n));
    let _ = fs::remove_dir_all(&path);
    fs::create_dir_all(&path).expect("create temp dir");
    path
}

fn ctext(path: &PathBuf) -> CString {
    CString::new(path.to_string_lossy().as_bytes().to_vec()).expect("path without NUL")
}

fn take_json(ptr: *mut c_char) -> String {
    assert!(!ptr.is_null(), "expected JSON pointer");
    let text = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    unsafe { storage_string_free(ptr) };
    text
}

fn last_code() -> String {
    unsafe { CStr::from_ptr(storage_last_error_code()) }
        .to_string_lossy()
        .into_owned()
}

#[test]
fn service_status_backup_restore_and_doctor_roundtrip() {
    let dir = temp_dir("roundtrip");
    let db = dir.join("house.jawnql");
    let sock = dir.join("jawnqld.sock");
    let backup = dir.join("backup.jawnql");
    let restored = dir.join("restored.jawnql");
    let key = [7u8; 32];

    let handler = DurableHandler::open_default(&db, &key).expect("open durable handler");
    let server = LocalServer::bind(&sock).expect("bind local socket");
    let handle = std::thread::spawn(move || {
        let mut core = ServiceCore::new(handler, 23);
        server.serve_n(&mut core, 3).expect("serve status, backup and restore");
    });

    let sock_c = ctext(&sock);
    let name_c = CString::new("ffi-test").unwrap();
    let mut out: *mut c_char = ptr::null_mut();

    assert_eq!(
        jawnql_ffi_service_status(sock_c.as_ptr(), name_c.as_ptr(), 1, &mut out),
        FFI_OK,
        "{}",
        last_code()
    );
    let status = take_json(out);
    assert!(status.contains("\"sessions\":1"), "status json: {status}");
    out = ptr::null_mut();

    let backup_c = ctext(&backup);
    assert_eq!(
        jawnql_ffi_service_backup(sock_c.as_ptr(), name_c.as_ptr(), backup_c.as_ptr(), &mut out),
        FFI_OK,
        "{}",
        last_code()
    );
    let backup_json = take_json(out);
    assert!(backup_json.contains("\"ok\":true"), "backup json: {backup_json}");
    assert!(backup_json.contains("\"snapshot_seq\":"), "backup json: {backup_json}");
    assert!(backup.exists(), "backup file was written");
    out = ptr::null_mut();

    let restored_c = ctext(&restored);
    assert_eq!(
        jawnql_ffi_service_restore(
            sock_c.as_ptr(),
            name_c.as_ptr(),
            backup_c.as_ptr(),
            restored_c.as_ptr(),
            &mut out
        ),
        FFI_OK,
        "{}",
        last_code()
    );
    let restore_json = take_json(out);
    assert!(restore_json.contains("\"ok\":true"), "restore json: {restore_json}");
    assert!(restore_json.contains("\"verified\":true"), "restore json: {restore_json}");
    assert!(restored.exists(), "restored file was written");
    out = ptr::null_mut();

    handle.join().expect("daemon thread");
    assert!(!sock.exists(), "listener removed its socket on drop");

    let db_c = ctext(&db);
    assert_eq!(
        jawnql_ffi_doctor(db_c.as_ptr(), key.as_ptr(), key.len(), 1, &mut out),
        FFI_OK,
        "{}",
        last_code()
    );
    let doctor_json = take_json(out);
    assert!(doctor_json.contains("\"ok\":true"), "doctor json: {doctor_json}");
    assert!(doctor_json.contains("\"quick\":true"), "doctor json: {doctor_json}");
    out = ptr::null_mut();

    let wrong = [8u8; 32];
    assert_eq!(
        jawnql_ffi_doctor(db_c.as_ptr(), wrong.as_ptr(), wrong.len(), 1, &mut out),
        FFI_ERROR
    );
    assert!(out.is_null());
    assert_eq!(last_code(), "DOCTOR");

    let _ = fs::remove_dir_all(&dir);
}
