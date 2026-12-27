//! Same-origin `<img src>` icons (the Manager's `/icons/sets/...svg`) load
//! through the Page image cache: the request advertises the WebP sidecar,
//! decodes it and paints the glyph, and a second frame uses the cache.

use std::io::{Read, Write};
use std::net::TcpListener;

fn tiny_webp_icon() -> Vec<u8> {
    // A 4x4 VP8L lossless WebP (red/#ff8000 checker), the known vector from
    // the image_decode tests.
    vec![
        82, 73, 70, 70, 26, 0, 0, 0, 87, 69, 66, 80, 86, 80, 56, 76, 14, 0, 0, 0, 47, 3, 192,
        0, 0, 56, 0, 96, 255, 163, 255, 161, 165, 5,
    ]
}

#[test]
fn page_frame_fetches_and_paints_a_same_origin_icon() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let body = tiny_webp_icon();
    let handle = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buf = [0u8; 4096];
        let n = stream.read(&mut buf).unwrap();
        let req = String::from_utf8_lossy(&buf[..n]).to_string();
        assert!(
            req.starts_with("GET /icons/sets/outline/trash.svg "),
            "{req}"
        );
        assert!(
            req.to_ascii_lowercase().contains("accept: image/webp"),
            "{req}"
        );
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: image/webp\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        stream.write_all(head.as_bytes()).unwrap();
        stream.write_all(&body).unwrap();
        stream.flush().unwrap();
    });
    let page = jawn_web::Page::parse(
        "<body style=\"margin:0\"><img width=\"4\" height=\"4\" src=\"/icons/sets/outline/trash.svg\"></body>",
    );
    page.network
        .set_transport(Box::new(jawn_web::TcpTransport::default()));
    page.set_page_url(&format!("http://{addr}/manager"));
    let frame = page.frame(8, 8);
    let pixel = frame.pixel(2, 2);
    assert_eq!((pixel.r, pixel.g, pixel.b), (255, 0, 0));
    // The second frame paints the cached image; the server saw one request.
    let again = page.frame(8, 8);
    let pixel = again.pixel(2, 2);
    assert_eq!((pixel.r, pixel.g, pixel.b), (255, 0, 0));
    handle.join().unwrap();
}
