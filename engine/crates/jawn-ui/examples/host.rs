//! Run the engine host on the live Wayland session.
//!
//! Build/run with the optional adapter (add `gpu` to render through wgpu and
//! read the frame back before presenting):
//!   cargo run --offline -p jawn-ui --features wayland --example host -- 3
//!
//! The optional seconds argument bounds the run; omit it to stay until the
//! toplevel is closed. Only changed frames are presented and an idle scene
//! blocks on the Wayland socket with zero frames.

use jawn_ui::{Color, Node, Rect, WaylandHost};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let seconds: Option<f32> = std::env::args().nth(1).and_then(|value| value.parse().ok());
    let mut app = WaylandHost::open("jawn-ui host", 320, 200)?;
    {
        let scene = app.host_mut().scene_mut();
        scene.insert(Node::fill(Rect::new(20, 20, 120, 80), Color::RED));
        scene.insert(Node::fill(Rect::new(180, 100, 100, 60), Color::WHITE));
    }
    println!("opened {}x{}", app.host().width(), app.host().height());
    app.run(seconds)?;
    println!("presented {} frame(s)", app.host().frame_count());
    Ok(())
}
