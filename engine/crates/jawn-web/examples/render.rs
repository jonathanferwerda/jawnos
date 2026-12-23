//! Render a small HTML/CSS document to a binary PPM.
//!
//! Build/run:
//!   cargo run --offline -p jawn-web --example render -- out.ppm

use std::io::{self, Write};

use jawn_ui::Color;

const DEMO: &str = r#"
<style>
  body { background: #0d1117; color: #ffffff; padding: 12px; }
  .card { background: #161e2b; padding: 12px; margin-bottom: 8px; }
  .title { color: #58a6ff; font-size: 21px; }
  .muted { color: #8b949e; }
</style>
<body>
  <div class="card">
    <div class="title">JawnWeb</div>
    <div class="muted">own engine first slice: HTML + CSS + layout + paint</div>
  </div>
</body>
"#;

fn main() -> io::Result<()> {
    let (width, height) = (480, 160);
    let frame = jawn_web::render_html(DEMO, width, height);
    let mut ppm = Vec::with_capacity((width * height * 3) as usize + 32);
    write!(ppm, "P6\n{} {}\n255\n", width, height)?;
    for y in 0..height {
        for x in 0..width {
            let Color { r, g, b, .. } = frame.pixel(x, y);
            ppm.extend_from_slice(&[r, g, b]);
        }
    }
    match std::env::args().nth(1) {
        Some(path) => std::fs::write(path, &ppm)?,
        None => io::stdout().write_all(&ppm)?,
    }
    Ok(())
}
