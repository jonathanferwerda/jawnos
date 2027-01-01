//! Verify a packed J update slot image with the real j-reload crate and print
//! its descriptor as JSON. Used by `t/2350-j-kernel-reload-stage.t` to check
//! that the Perl runner and the Rust crate agree on the slot format.
use std::env;
use std::fs;

fn main() {
    let args: Vec<String> = env::args().collect();
    let path = match args.get(1) {
        Some(path) => path,
        None => {
            eprintln!("usage: verify_slot <slot-file>");
            std::process::exit(2);
        }
    };
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) => {
            println!("{{\"ok\":false,\"error\":\"read: {error}\"}}");
            std::process::exit(1);
        }
    };
    match j_reload::verify_slot_image(&bytes) {
        Ok(desc) => {
            let mut hex = [0u8; 16];
            j_reload::write_hex16(desc.build_id, &mut hex);
            println!(
                "{{\"ok\":true,\"verified\":true,\"magic\":\"JRELOAD1\",\"slot\":\"{}\",\"version\":\"{}\",\"build_id\":\"{}\",\"checksum\":\"{:08x}\",\"image_bytes\":{}}}",
                desc.slot.name(),
                desc.version_str().unwrap_or(""),
                String::from_utf8_lossy(&hex),
                desc.checksum,
                desc.image_len
            );
        }
        Err(error) => {
            println!("{{\"ok\":false,\"error\":\"{}\"}}", error.code());
            std::process::exit(1);
        }
    }
}
