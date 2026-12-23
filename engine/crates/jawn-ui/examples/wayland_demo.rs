//! Present the retained scene on the live Wayland session.
//!
//! Build/run with the optional adapter:
//!   cargo run --offline -p jawn-ui --features wayland --example wayland_demo -- 3
//!
//! It opens one xdg-toplevel, presents two frames (the second moves/changes a
//! rectangle) and exits; the optional seconds argument bounds the run.

use jawn_ui::{Color, FrameBuffer, Node, Rect, Scene, WaylandWindow};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let seconds: f32 = std::env::args()
        .nth(1)
        .and_then(|value| value.parse().ok())
        .unwrap_or(3.0_f32)
        .max(0.2_f32);
    let width = 320;
    let height = 200;
    let mut window = WaylandWindow::open("jawn-ui wayland demo", width, height)?;
    println!("opened {}x{}", window.width(), window.height());

    let mut target = FrameBuffer::new(width, height);
    let mut scene = Scene::new();
    let red = scene.insert(Node::fill(Rect::new(20, 20, 120, 80), Color::RED));
    scene.insert(Node::fill(Rect::new(180, 100, 100, 60), Color::WHITE));
    if scene.render(&mut target) {
        window.present(&target)?;
    }
    println!("presented frame 1");
    std::thread::sleep(std::time::Duration::from_secs_f32(seconds / 2.0));

    scene.replace(
        red,
        Node::fill(Rect::new(40, 60, 120, 80), Color::rgba(0, 200, 0, 255)),
    );
    if scene.render(&mut target) {
        window.present(&target)?;
    }
    println!("presented frame 2");
    std::thread::sleep(std::time::Duration::from_secs_f32(seconds / 2.0));
    println!("exiting");
    Ok(())
}
