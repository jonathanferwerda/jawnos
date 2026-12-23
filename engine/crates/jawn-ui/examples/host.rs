//! Run the engine host on the live Wayland session.
//!
//! Build/run with the optional adapter (add `gpu` to render through wgpu and
//! read the frame back before presenting):
//!   cargo run --offline -p jawn-ui --features wayland --example host -- 3
//!
//! The optional seconds argument bounds the run; omit it to stay until the
//! toplevel is closed. Only changed frames are presented and an idle scene
//! blocks on the Wayland socket with zero frames.

use jawn_ui::{Color, Message, Rect, UiItem, UiState, WaylandHost};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let seconds: Option<f32> = std::env::args().nth(1).and_then(|value| value.parse().ok());
    let mut app = WaylandHost::open("jawn-ui host", 320, 200)?;
    let mut button = UiItem::button(
        "click",
        Rect::new(16, 60, 140, 28),
        "Click me",
        Color::rgba(40, 120, 200, 255),
        Color::WHITE,
        "host.click",
    );
    button.radius = 6;
    let state = UiState {
        app: "host".into(),
        title: "jawn-ui host".into(),
        revision: 1,
        items: vec![
            UiItem::panel("bg", Rect::new(0, 0, 320, 200), Color::BLACK),
            UiItem::text(
                "title",
                Rect::new(16, 16, 300, 24),
                "jawn-ui host",
                Color::WHITE,
                2,
            ),
            button,
            UiItem::text(
                "hint",
                Rect::new(16, 110, 300, 16),
                "click the button",
                Color::WHITE,
                1,
            ),
        ],
    };
    app.host_mut().set_state(&state);
    println!("opened {}x{}", app.host().width(), app.host().height());
    app.run(seconds)?;
    for action in app.take_actions() {
        println!("action: {}", Message::Action(action).to_line());
    }
    println!("presented {} frame(s)", app.host().frame_count());
    Ok(())
}
