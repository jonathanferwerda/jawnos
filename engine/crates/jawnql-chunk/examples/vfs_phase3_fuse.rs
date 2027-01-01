//! Phase-3 FUSE session ring and live measurement (docs/jawnql.md decision 25,
//! job 00001194).
//!
//! Live rootless mount (needs `/dev/fuse` + `fusermount3`, e.g. the laptop):
//!   cargo run --release --offline --manifest-path engine/Cargo.toml \
//!     -p jawnql-chunk --features fuse --example vfs_phase3_fuse -- \
//!     --mount /tmp/jawnos-vfs-fuse --local /tmp
//!
//! Without `--mount` it exercises the in-process FUSE ring (`InProcessRing`)
//! where `/dev/fuse` is absent (this build host), driving the same
//! `FuseSession::handle_request` decode/dispatch/encode path over seeded raw
//! kernel requests.

#[cfg(not(feature = "fuse"))]
fn main() {
    println!("vfs_phase3_fuse requires the fuse feature:");
    println!("  cargo run --offline -p jawnql-chunk --features fuse --example vfs_phase3_fuse");
}

#[cfg(feature = "fuse")]
mod fused {
    use jawnql_chunk::vfs::{NodeAttrs, PooledVfs};
    use jawnql_chunk::vfs_client::{VfsClient, VfsIdentity};
    use jawnql_chunk::vfs_fuse::{
        decode_reply, encode_request, mount_rootless_session, FuseOp, FuseReply, FuseSession,
        InProcessRing, FUSE_OP_GETATTR, FUSE_OP_INIT, FUSE_OP_LOOKUP, FUSE_OP_READDIR,
        FUSE_OP_STATFS,
    };
    use jawnql_chunk::{Chunker, ChunkStore, Compression};
    use std::io::{Read, Seek, SeekFrom, Write};
    use std::time::Instant;

    const NOW_MS: i64 = 1_798_900_000_000;
    const BIG_BYTES: u64 = 4 * 1024 * 1024 * 1024;
    const BIG_REPS: u32 = 4096;
    const SMALL_BYTES: usize = 64 * 1024;

    fn pseudo_random(seed: u64, len: usize) -> Vec<u8> {
        let mut state = seed ^ 0x9E37_79B9_7F4A_7C15;
        let mut out = Vec::with_capacity(len);
        for _ in 0..len {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            out.push((state & 0xff) as u8);
        }
        out
    }

    fn vfs_chunker() -> Chunker {
        // The VFS 1 MiB chunk profile (job 00001137: min 256 KiB, mask 0xFFFFF,
        // max 4 MiB) — the profile the projection is measured against.
        Chunker::new(256 * 1024, 1024 * 1024 - 1, 4 * 1024 * 1024)
    }

    fn client_with_fixtures() -> VfsClient {
        let mut vfs = PooledVfs::with_parts(
            ChunkStore::new(),
            vfs_chunker(),
            Compression::Auto,
        );
        let now = NOW_MS;
        let file = NodeAttrs::file("house", now);
        let dir = NodeAttrs::dir("house", now);
        vfs.mkdir("/apps/photos", &dir).unwrap();
        vfs.put_file("/apps/photos/small.bin", &pseudo_random(7, SMALL_BYTES), &file)
            .unwrap();
        // 4 GiB logical file: one 1 MiB pattern stored once, 4,096 manifest
        // repetitions (the real FUSE reads every chunk back through the seam).
        vfs.put_repeated_file(
            "/apps/photos/big4g.bin",
            &pseudo_random(11, 1024 * 1024),
            BIG_REPS,
            &file,
        )
        .unwrap();
        for i in 0..64u64 {
            vfs.put_file(
                &format!("/apps/photos/w{:02}.bin", i),
                &pseudo_random(100 + i, 8192),
                &file,
            )
            .unwrap();
        }
        let identity = VfsIdentity {
            device: "laptop".to_string(),
            owner: "house".to_string(),
            app: "photos".to_string(),
            guest: false,
            shunned: false,
        };
        let mut client = VfsClient::new(vfs).with_identity(identity);
        client.declare_media_root().unwrap();
        client
    }

    fn hostname() -> String {
        std::fs::read_to_string("/proc/sys/kernel/hostname")
            .map(|s| s.trim().to_string())
            .unwrap_or_else(|_| "unknown".to_string())
    }

    fn kernel_release() -> String {
        std::fs::read_to_string("/proc/sys/kernel/osrelease")
            .map(|s| s.trim().to_string())
            .unwrap_or_else(|_| "unknown".to_string())
    }

    extern "C" {
        fn setxattr(
            path: *const i8,
            name: *const i8,
            value: *const std::ffi::c_void,
            size: usize,
            flags: i32,
        ) -> i32;
        fn getxattr(
            path: *const i8,
            name: *const i8,
            value: *mut std::ffi::c_void,
            size: usize,
        ) -> isize;
    }

    fn cstring(text: &str) -> Vec<i8> {
        let mut bytes: Vec<i8> = text.bytes().map(|b| b as i8).collect();
        bytes.push(0);
        bytes
    }

    fn measure_live(mount_dir: &str) {
        let small = format!("{}/apps/photos/small.bin", mount_dir);
        let big = format!("{}/apps/photos/big4g.bin", mount_dir);
        let photos = format!("{}/apps/photos", mount_dir);
        let small_c = cstring(&small);
        let xattr_name = cstring("user.jawnos.camera");

        // Per-op: stat (lookup + getattr).
        let n = 2000usize;
        let start = Instant::now();
        let mut ok = 0usize;
        for _ in 0..n {
            if std::fs::metadata(&small).is_ok() {
                ok += 1;
            }
        }
        let secs = start.elapsed().as_secs_f64();
        println!(
            "per_op_stat: n={} ok={} total_ms={:.1} us_per_op={:.1}",
            n,
            ok,
            secs * 1000.0,
            secs * 1e6 / n as f64
        );

        // Per-op: open + close (OPEN read + RELEASE).
        let n = 1000usize;
        let start = Instant::now();
        let mut ok = 0usize;
        for _ in 0..n {
            if std::fs::File::open(&small).is_ok() {
                ok += 1;
            }
        }
        let secs = start.elapsed().as_secs_f64();
        println!(
            "per_op_open_close: n={} ok={} total_ms={:.1} us_per_op={:.1}",
            n,
            ok,
            secs * 1000.0,
            secs * 1e6 / n as f64
        );

        // Per-op: readdir of the 66-entry photo directory.
        let n = 200usize;
        let start = Instant::now();
        let mut entries = 0usize;
        for _ in 0..n {
            if let Ok(rd) = std::fs::read_dir(&photos) {
                entries = rd.count();
            }
        }
        let secs = start.elapsed().as_secs_f64();
        println!(
            "per_op_readdir: n={} entries={} total_ms={:.1} us_per_op={:.1}",
            n,
            entries,
            secs * 1000.0,
            secs * 1e6 / n as f64
        );

        // Per-op: xattr set + get (user.jawnos.<key>).
        let n = 500usize;
        let value = b"phone";
        let start = Instant::now();
        let mut ok = 0usize;
        for _ in 0..n {
            let set = unsafe {
                setxattr(
                    small_c.as_ptr(),
                    xattr_name.as_ptr(),
                    value.as_ptr() as *const std::ffi::c_void,
                    value.len(),
                    0,
                )
            };
            let mut buf = [0u8; 32];
            let got = unsafe {
                getxattr(
                    small_c.as_ptr(),
                    xattr_name.as_ptr(),
                    buf.as_mut_ptr() as *mut std::ffi::c_void,
                    buf.len(),
                )
            };
            if set == 0 && got == value.len() as isize {
                ok += 1;
            }
        }
        let secs = start.elapsed().as_secs_f64();
        println!(
            "per_op_xattr_set_get: n={} ok={} total_ms={:.1} us_per_op={:.1}",
            n,
            ok,
            secs * 1000.0,
            secs * 1e6 / n as f64
        );

        // 4 GiB sequential read in 1 MiB buffers (kernel readahead + seam
        // prefetch of the next four chunks).
        let mut file = std::fs::File::open(&big).expect("open 4 GiB file");
        let mut buf = vec![0u8; 1024 * 1024];
        let start = Instant::now();
        let mut total = 0u64;
        loop {
            let n = file.read(&mut buf).expect("sequential read");
            if n == 0 {
                break;
            }
            total += n as u64;
        }
        let secs = start.elapsed().as_secs_f64();
        println!(
            "seq_4gib_read: bytes={} expected_bytes={} seconds={:.3} mib_per_s={:.1}",
            total,
            BIG_BYTES,
            secs,
            total as f64 / (1024.0 * 1024.0) / secs
        );

        // Random seek + open + 4 KiB read + close, 1,000 times across 4 GiB.
        let n = 1000usize;
        let mut state = 0x1234_5678_9abc_def0u64;
        let start = Instant::now();
        let mut ok = 0usize;
        let mut chunk = [0u8; 4096];
        for _ in 0..n {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            let offset = state % (BIG_BYTES - 4096);
            if let Ok(mut f) = std::fs::File::open(&big) {
                if f.seek(SeekFrom::Start(offset)).is_ok() && f.read_exact(&mut chunk).is_ok() {
                    ok += 1;
                }
            }
        }
        let secs = start.elapsed().as_secs_f64();
        println!(
            "random_seek_open: n={} ok={} total_ms={:.1} us_per_op={:.1}",
            n,
            ok,
            secs * 1000.0,
            secs * 1e6 / n as f64
        );

        // Write/commit: 64 x 256 KiB files, each close commits the CAS write.
        let n = 64usize;
        let size = 256 * 1024;
        let payload = pseudo_random(4242, size);
        let out_dir = format!("{}/apps/photos/write", mount_dir);
        std::fs::create_dir_all(&out_dir).expect("mkdir write dir");
        let start = Instant::now();
        let mut written = 0usize;
        for i in 0..n {
            let path = format!("{}/w{:02}.bin", out_dir, i);
            let mut f = std::fs::File::create(&path).expect("create write file");
            f.write_all(&payload).expect("write file");
            drop(f);
            written += payload.len();
        }
        let secs = start.elapsed().as_secs_f64();
        println!(
            "write_commit: n={} bytes={} total_ms={:.1} files_per_s={:.1} mib_per_s={:.1}",
            n,
            written,
            secs * 1000.0,
            n as f64 / secs,
            written as f64 / (1024.0 * 1024.0) / secs
        );
    }

    fn wait_for_mount(mount_dir: &str) {
        for _ in 0..200 {
            if let Ok(mut rd) = std::fs::read_dir(mount_dir) {
                if rd.next().is_some() {
                    return;
                }
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
    }

    fn run_live(mount_point: &str, local: &str) {
        let client = client_with_fixtures();
        let mut mounted = match mount_rootless_session(client, mount_point, local) {
            Ok(m) => m,
            Err(err) => {
                eprintln!("mount failed: {}", err);
                std::process::exit(2);
            }
        };
        let mount_dir = mounted.mount.mount_point.clone();
        let helper = mounted.helper.clone();
        println!("vfs_phase3_fuse");
        println!("host={}", hostname());
        println!("kernel={}", kernel_release());
        println!("mount={}", mount_dir);
        println!("rootless={}", mounted.mount.rootless);
        println!("local_passthrough={}", mounted.mount.local_passthrough);
        std::thread::scope(|scope| {
            let handle = scope.spawn(move || {
                let res = mounted.serve();
                (mounted, res)
            });
            wait_for_mount(&mount_dir);
            measure_live(&mount_dir);
            let _ = std::process::Command::new(&helper)
                .arg("-u")
                .arg("-z")
                .arg(&mount_dir)
                .stdin(std::process::Stdio::null())
                .status();
            let (mut mounted, res) = handle.join().expect("session thread");
            match res {
                Ok(()) => {}
                Err(err) if err.raw_os_error() == Some(19) => {}
                Err(err) => eprintln!("session serve ended: {}", err),
            }
            println!(
                "session_requests={} session_replies={}",
                mounted.session.requests, mounted.session.replies
            );
            mounted.unmount();
        });
    }

    fn lookup_payload(name: &str) -> Vec<u8> {
        let mut payload = name.as_bytes().to_vec();
        payload.push(0);
        payload
    }

    fn u32_payload(values: &[u32]) -> Vec<u8> {
        let mut out = Vec::new();
        for v in values {
            out.extend_from_slice(&v.to_le_bytes());
        }
        out
    }

    fn u64_payload(values: &[u64]) -> Vec<u8> {
        let mut out = Vec::new();
        for v in values {
            out.extend_from_slice(&v.to_le_bytes());
        }
        out
    }

    fn run_in_process() {
        let client = client_with_fixtures();
        let mut session = FuseSession::new(client);
        let refs = session
            .dispatcher
            .client
            .vfs()
            .manifest_refs("/apps/photos/big4g.bin")
            .map(|r| r.len())
            .unwrap_or(0);
        // Seam read cost on the 4 GiB file: 1 MiB and 4 KiB reads (1 MiB
        // chunk pattern repeated 4,096 times; prefetch cache of 16 chunks).
        let read_handle = match session
            .dispatcher
            .dispatch(FuseOp::Open {
                path: "/apps/photos/big4g.bin".to_string(),
                write: false,
            })
            .expect("open big4g")
        {
            FuseReply::Opened(handle, _) => handle,
            other => panic!("expected Opened, got {:?}", other),
        };
        let big_bytes = BIG_BYTES;
        let mut t1 = 0usize;
        let start = Instant::now();
        for i in 0..32u64 {
            let offset = (i * 1024 * 1024) % (big_bytes - 1024 * 1024);
            if let Ok(FuseReply::Data(d)) = session.dispatcher.dispatch(FuseOp::Read {
                handle: read_handle,
                offset,
                len: 1024 * 1024,
            }) {
                t1 += d.len();
            }
        }
        let big_secs = start.elapsed().as_secs_f64();
        let start = Instant::now();
        let mut t2 = 0usize;
        for i in 0..256u64 {
            let offset = (i * 4096) % (big_bytes - 4096);
            if let Ok(FuseReply::Data(d)) = session.dispatcher.dispatch(FuseOp::Read {
                handle: read_handle,
                offset,
                len: 4096,
            }) {
                t2 += d.len();
            }
        }
        let small_secs = start.elapsed().as_secs_f64();
        let _ = session.dispatcher.dispatch(FuseOp::Release { handle: read_handle });
        let mut ring = InProcessRing::new();
        // INIT (7.31, max_readahead 128 KiB), then root lookups, readdir, statfs.
        ring.push(encode_request(
            FUSE_OP_INIT,
            1,
            0,
            &u32_payload(&[7, 31, 128 * 1024, 33, 0]),
        ));
        ring.push(encode_request(FUSE_OP_LOOKUP, 2, 1, &lookup_payload("apps")));
        let apps_id = match session.dispatcher.dispatch(FuseOp::Lookup {
            path: "/apps".to_string(),
        }) {
            Ok(FuseReply::Attr(_)) => session.inodes.nodeid("/apps"),
            other => panic!("in-process lookup failed: {:?}", other),
        };
        ring.push(encode_request(
            FUSE_OP_LOOKUP,
            3,
            apps_id,
            &lookup_payload("photos"),
        ));
        let photos_id = session.inodes.nodeid("/apps/photos");
        ring.push(encode_request(FUSE_OP_GETATTR, 4, photos_id, &u64_payload(&[0])));
        ring.push(encode_request(
            FUSE_OP_READDIR,
            5,
            photos_id,
            &u64_payload(&[0, 0, 4096, 0]),
        ));
        ring.push(encode_request(FUSE_OP_STATFS, 6, 1, &[]));
        session.run_loop(&mut ring).expect("in-process ring loop");
        let mut lookup_nodeid = 0u64;
        let mut readdir_bytes = 0usize;
        let mut ok_replies = 0usize;
        for raw in ring.replies() {
            if let Some((header, body)) = decode_reply(raw) {
                if header.error == 0 {
                    ok_replies += 1;
                }
                if header.unique == 3 && body.len() >= 8 {
                    lookup_nodeid = u64::from_le_bytes([
                        body[0], body[1], body[2], body[3], body[4], body[5], body[6], body[7],
                    ]);
                }
                if header.unique == 5 {
                    readdir_bytes = body.len();
                }
            }
        }
        println!("vfs_phase3_fuse");
        println!("host={}", hostname());
        println!("kernel={}", kernel_release());
        println!("mode=in-process-ring (no /dev/fuse)");
        println!("in_process_requests={}", session.requests);
        println!(
            "in_process_replies={} ok_replies={}",
            ring.replies().len(),
            ok_replies
        );
        println!("in_process_lookup_photos_nodeid={}", lookup_nodeid);
        println!("in_process_readdir_bytes={}", readdir_bytes);
        println!("big4g_chunk_refs={}", refs);
        println!(
            "seam_read_1mib: n=32 bytes={} us_per_op={:.1} mib_per_s={:.1}",
            t1,
            big_secs * 1e6 / 32.0,
            t1 as f64 / (1024.0 * 1024.0) / big_secs
        );
        println!(
            "seam_read_4kib: n=256 bytes={} us_per_op={:.1}",
            t2,
            small_secs * 1e6 / 256.0
        );
        println!("live_measurement=run with --mount <dir> on a host with /dev/fuse");
    }

    pub fn main() {
        let args: Vec<String> = std::env::args().collect();
        let mut mount: Option<String> = None;
        let mut local = "/local".to_string();
        let mut i = 1;
        while i < args.len() {
            match args[i].as_str() {
                "--mount" => {
                    i += 1;
                    mount = args.get(i).cloned();
                }
                "--local" => {
                    i += 1;
                    if let Some(v) = args.get(i) {
                        local = v.clone();
                    }
                }
                _ => {}
            }
            i += 1;
        }
        match mount {
            Some(dir) => run_live(&dir, &local),
            None => run_in_process(),
        }
    }
}

#[cfg(feature = "fuse")]
fn main() {
    fused::main();
}
