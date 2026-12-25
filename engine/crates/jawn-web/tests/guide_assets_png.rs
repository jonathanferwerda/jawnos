//! Decode the real painted Guide assets through jawn-web's image decoder.
//!
//! The companion uses the semi-realistic/realistic character PNGs; the table
//! test found the large 600x720 layers failing while the small sprites loaded.
//! This test runs the real files so the decoder gap is caught in CI.
//!
//! Run with: `cargo test -p jawn-web --test guide_assets_png`

use std::fs;
use std::path::PathBuf;

fn asset_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .join("public/images/characters/strawbeery/semi-realistic")
}

#[test]
fn painted_guide_assets_decode() {
    let dir = asset_dir();
    let mut files: Vec<PathBuf> = fs::read_dir(&dir)
        .unwrap_or_else(|error| panic!("read {}: {error}", dir.display()))
        .filter_map(|entry| entry.ok().map(|item| item.path()))
        .filter(|path| path.extension().and_then(|ext| ext.to_str()) == Some("png"))
        .collect();
    files.sort();
    assert!(!files.is_empty(), "no painted assets in {}", dir.display());
    let mut failures = Vec::new();
    for path in &files {
        let bytes = fs::read(path).unwrap_or_else(|error| panic!("read {}: {error}", path.display()));
        match jawn_web::decode_image(&bytes, Some("image/png")) {
            Ok(image) => {
                assert!(image.width > 0 && image.height > 0);
            }
            Err(error) => failures.push(format!(
                "{}: {error}",
                path.file_name().and_then(|name| name.to_str()).unwrap_or("?")
            )),
        }
    }
    assert!(
        failures.is_empty(),
        "painted Guide assets that failed to decode:\n{}",
        failures.join("\n")
    );
}
