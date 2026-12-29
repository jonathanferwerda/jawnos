//! C ABI round-trip test: create, pages, commit, checkpoint, check JSON,
//! compact, backup, restore, rekey and error reporting through the exported
//! functions (the Perl/Python adapters call these).

use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::PathBuf;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};

use jawnql_ffi::*;
use jawnql_page::{encode_payload, PageType, PayloadHeader};

static COUNTER: AtomicU64 = AtomicU64::new(0);

fn temp_dir(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    let n = COUNTER.fetch_add(1, Ordering::SeqCst);
    path.push(format!("jawnql-ffi-{}-{}-{}", name, std::process::id(), n));
    let _ = fs::remove_dir_all(&path);
    fs::create_dir_all(&path).expect("create temp dir");
    path
}

fn cpath(p: &PathBuf) -> CString {
    CString::new(p.to_string_lossy().as_bytes().to_vec()).expect("path without NUL")
}

fn last_code() -> String {
    unsafe { CStr::from_ptr(storage_last_error_code()) }
        .to_string_lossy()
        .into_owned()
}

fn last_message() -> String {
    unsafe { CStr::from_ptr(storage_last_error()) }
        .to_string_lossy()
        .into_owned()
}

fn take_json(ptr: *mut c_char) -> String {
    assert!(!ptr.is_null(), "expected JSON pointer");
    let text = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    unsafe { storage_string_free(ptr) };
    text
}

fn meta_page(cell: &[u8]) -> Vec<u8> {
    let header = PayloadHeader {
        page_type: PageType::Meta,
        flags: 0,
        cell_count: 0,
        cell_content_start: 0,
        free_space_end: 0,
        fragmented_free_bytes: 0,
        reserved: 0,
        collection_id: 0,
        page_lsn: 0,
        page_generation: 0,
    };
    // 32-byte payload header + cells must fit after the 16-byte frame header,
    // the 12-byte codec frame header and the 16-byte AEAD tag.
    encode_payload(8192 - 44, &header, &[cell.to_vec()]).expect("encode meta payload")
}

fn put_meta_page(handle: *mut StoreHandle, cell: &[u8]) -> u64 {
    let payload = meta_page(cell);
    let mut page = 0u64;
    assert_eq!(
        store_put_page(handle, 12, payload.as_ptr(), payload.len(), &mut page),
        FFI_OK,
        "put_page: {} {}",
        last_code(),
        last_message()
    );
    page
}

#[test]
fn store_handle_roundtrip_via_c_abi() {
    let dir = temp_dir("roundtrip");
    let key = [0x44u8; 32];
    let db = dir.join("house.db");
    let db_c = cpath(&db);

    let mut handle: *mut StoreHandle = ptr::null_mut();
    assert_eq!(
        store_create(db_c.as_ptr(), key.as_ptr(), 32, 0, 8192, 1, 0, &mut handle),
        FFI_OK,
        "create: {} {}",
        last_code(),
        last_message()
    );
    assert!(!handle.is_null());

    let payload = b"ffi store payload";
    let page = put_meta_page(handle, payload);
    assert!(page >= 2, "data page follows superblocks: {page}");

    let mut need = 0usize;
    assert_eq!(unsafe { store_read_page(handle, page, ptr::null_mut(), 0, &mut need) }, FFI_OK);
    assert!(need >= payload.len());
    let mut buf = vec![0u8; need];
    let mut got = 0usize;
    assert_eq!(
        unsafe { store_read_page(handle, page, buf.as_mut_ptr(), buf.len(), &mut got) },
        FFI_OK,
        "read_page: {} {}",
        last_code(),
        last_message()
    );
    assert_eq!(got, need);
    assert!(
        buf.windows(payload.len()).any(|w| w == payload),
        "read payload carries the cell bytes"
    );

    let mut small = [0u8; 1];
    let mut need2 = 0usize;
    assert_eq!(
        unsafe { store_read_page(handle, page, small.as_mut_ptr(), small.len(), &mut need2) },
        FFI_ERROR
    );
    assert_eq!(last_code(), "BUFFER_TOO_SMALL");
    assert_eq!(need2, need);

    let payload2 = b"ffi store payload v2";
    let updated = meta_page(payload2);
    assert_eq!(
        store_update_page(handle, page, 12, updated.as_ptr(), updated.len()),
        FFI_OK,
        "update_page: {} {}",
        last_code(),
        last_message()
    );

    let (mut lsn, mut seq, mut generation) = (0u64, 0u64, 0u64);
    assert_eq!(
        store_commit(handle, &mut lsn, &mut seq, &mut generation),
        FFI_OK,
        "commit: {} {}",
        last_code(),
        last_message()
    );
    assert!(lsn > 0);
    assert!(generation > 0);

    let (mut clsn, mut cpages, mut cgen) = (0u64, 0u64, 0u64);
    let mut recycled: i32 = 0;
    assert_eq!(
        store_checkpoint(handle, &mut clsn, &mut cpages, &mut cgen, &mut recycled),
        FFI_OK,
        "checkpoint: {} {}",
        last_code(),
        last_message()
    );
    assert!(cpages >= 2);

    let mut jptr: *mut c_char = ptr::null_mut();
    assert_eq!(
        store_check_json(handle, 0, &mut jptr),
        FFI_OK,
        "check_json: {} {}",
        last_code(),
        last_message()
    );
    let json = take_json(jptr);
    assert!(json.contains("\"ok\":true"), "{json}");
    assert!(json.contains("\"pages_checked\""), "{json}");
    assert!(json.contains("\"superblock_generation\""), "{json}");

    let mut qptr: *mut c_char = ptr::null_mut();
    assert_eq!(store_check_json(handle, 1, &mut qptr), FFI_OK);
    let qjson = take_json(qptr);
    assert!(qjson.contains("\"quick\":true"), "{qjson}");

    let (mut pb, mut pa, mut br) = (0u64, 0u64, 0u64);
    assert_eq!(
        store_compact(handle, &mut pb, &mut pa, &mut br),
        FFI_OK,
        "compact: {} {}",
        last_code(),
        last_message()
    );

    let bak = dir.join("house.snap");
    let bak_c = cpath(&bak);
    let (mut bpages, mut bbytes, mut bseq) = (0u64, 0u64, 0u64);
    assert_eq!(
        store_backup(handle, bak_c.as_ptr(), &mut bpages, &mut bbytes, &mut bseq),
        FFI_OK,
        "backup: {} {}",
        last_code(),
        last_message()
    );
    assert!(bak.exists(), "backup file exists");
    assert!(bbytes > 0, "backup reports bytes");
    let raw = fs::read(&bak).expect("read backup");
    assert!(
        !String::from_utf8_lossy(&raw).contains("ffi store payload"),
        "backup ciphertext must not contain page plaintext"
    );

    assert_eq!(store_close(handle), FFI_OK);

    let mut h2: *mut StoreHandle = ptr::null_mut();
    assert_eq!(
        store_open(db_c.as_ptr(), key.as_ptr(), 32, &mut h2),
        FFI_OK,
        "open: {} {}",
        last_code(),
        last_message()
    );
    assert!(!h2.is_null());
    assert_eq!(store_close(h2), FFI_OK);

    let db2 = dir.join("restored.db");
    let db2_c = cpath(&db2);
    let (mut rpages, mut rbytes, mut rverified) = (0u64, 0u64, 0i32);
    assert_eq!(
        store_restore(
            bak_c.as_ptr(),
            db2_c.as_ptr(),
            key.as_ptr(),
            32,
            &mut rpages,
            &mut rbytes,
            &mut rverified
        ),
        FFI_OK,
        "restore: {} {}",
        last_code(),
        last_message()
    );
    assert_eq!(rverified, 1, "restore verified the manifest");

    let mut h3: *mut StoreHandle = ptr::null_mut();
    assert_eq!(store_open(db_c.as_ptr(), key.as_ptr(), 32, &mut h3), FFI_OK);
    let new_key = [0x88u8; 32];
    assert_eq!(
        store_rekey(h3, new_key.as_ptr(), 32, 1),
        FFI_OK,
        "rekey: {} {}",
        last_code(),
        last_message()
    );
    assert_eq!(store_close(h3), FFI_OK);

    let mut h4: *mut StoreHandle = ptr::null_mut();
    assert_eq!(
        store_open(db_c.as_ptr(), key.as_ptr(), 32, &mut h4),
        FFI_ERROR,
        "old house key must not open the rekeyed store"
    );
    assert!(h4.is_null());
    assert!(!last_code().is_empty(), "error code set for old key");

    let mut h5: *mut StoreHandle = ptr::null_mut();
    assert_eq!(
        store_open(db_c.as_ptr(), new_key.as_ptr(), 32, &mut h5),
        FFI_OK,
        "new key open: {} {}",
        last_code(),
        last_message()
    );
    assert_eq!(store_close(h5), FFI_OK);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn errors_are_reported_through_last_error() {
    let dir = temp_dir("errors");
    let db = dir.join("missing.db");
    let db_c = cpath(&db);
    let key = [0x12u8; 32];
    let mut handle: *mut StoreHandle = ptr::null_mut();
    assert_eq!(store_open(db_c.as_ptr(), key.as_ptr(), 32, &mut handle), FFI_ERROR);
    assert!(handle.is_null());
    assert!(!last_code().is_empty());
    assert!(!last_message().is_empty());

    // A valid handle with a bad page type reports the page error code.
    let db2 = dir.join("house.db");
    let db2_c = cpath(&db2);
    assert_eq!(
        store_create(db2_c.as_ptr(), key.as_ptr(), 32, 0, 8192, 1, 0, &mut handle),
        FFI_OK,
        "create: {} {}",
        last_code(),
        last_message()
    );
    let mut page = 0u64;
    assert_eq!(
        store_put_page(handle, 99, b"x".as_ptr(), 1, &mut page),
        FFI_ERROR,
        "unknown page type must fail"
    );
    assert_eq!(last_code(), "PAGE_CORRUPT");
    assert_eq!(store_close(handle), FFI_OK);

    assert_eq!(store_close(ptr::null_mut()), FFI_ERROR);
    assert_eq!(last_code(), "INVALID_ARGUMENT");

    let _ = fs::remove_dir_all(&dir);
}
