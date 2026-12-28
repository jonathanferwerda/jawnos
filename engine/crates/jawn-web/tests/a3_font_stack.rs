//! A3 real font stack integration checks: sfnt/TrueType parsing (cmap, hmtx,
//! glyf), antialiased glyph rasterization, the fallback chain, and layout
//! page widths compared with the Qt reference (`QFontMetricsF` measuring
//! Liberation Sans at 14px and 28px: 14px is `font-size: 14px`, scale 2, and
//! 28px is `font-size: 28px`, scale 4).

use std::sync::{Arc, Mutex};

use jawn_web::font::{FontStack, RasterGlyph};
use jawn_web::{
    parse_with_limit, render_frame, render_scene, set_font_stack, FontTextEngine, StyleSheet,
    TextEngine, DEFAULT_MAX_NODES,
};

fn parse(html: &str) -> jawn_web::Document {
    parse_with_limit(html, DEFAULT_MAX_NODES)
}

fn system_stack() -> Option<Arc<FontStack>> {
    FontStack::system().map(Arc::new)
}

static STACK_LOCK: Mutex<()> = Mutex::new(());

fn with_stack<T>(stack: Arc<FontStack>, run: impl FnOnce() -> T) -> T {
    let _guard = STACK_LOCK.lock().unwrap_or_else(|poison| poison.into_inner());
    set_font_stack(Some(stack));
    let result = run();
    set_font_stack(None);
    result
}

fn text_image_nodes(scene: &jawn_ui::Scene) -> Vec<(jawn_ui::Rect, &jawn_ui::ImageData)> {
    scene
        .nodes()
        .into_iter()
        .filter_map(|(_, node)| match &node.paint {
            jawn_ui::Paint::Image { data } => Some((node.bounds, data.as_ref())),
            _ => None,
        })
        .collect()
}

#[test]
fn engine_widths_match_the_qt_reference() {
    let Some(stack) = system_stack() else {
        return;
    };
    let engine = FontTextEngine::new(stack);
    // Qt reference values from QFontMetricsF(LiberationSans-Regular.ttf).
    let cases: &[(&str, i32, f32, f32)] = &[
        ("Hello, world!", 2, 76.953125, 153.953125),
        ("The quick brown fox", 2, 125.171875, 250.40625),
        ("AVATAR", 2, 51.84375, 103.6875),
        ("WAVE", 2, 39.640625, 79.328125),
        ("iiiiiiii", 2, 24.875, 49.75),
        ("WWWWWWWW", 2, 105.625, 211.375),
        ("abc 123", 2, 49.78125, 99.578125),
        ("é", 2, 7.78125, 15.5625),
    ];
    for &(text, scale14, qt14, qt28) in cases {
        let width14 = engine.width(text, scale14) as f32;
        assert!(
            (width14 - qt14).abs() <= 1.0,
            "{text:?} at 14px: engine {width14} vs Qt {qt14}"
        );
        let width28 = engine.width(text, scale14 * 2) as f32;
        assert!(
            (width28 - qt28).abs() <= 2.0,
            "{text:?} at 28px: engine {width28} vs Qt {qt28}"
        );
    }
}

#[test]
fn layout_page_widths_match_the_qt_reference() {
    let Some(stack) = system_stack() else {
        return;
    };
    with_stack(stack.clone(), || {
        let sheet = StyleSheet::parse("div { font-size: 14px; color: #000000; }");
        let cases: &[(&str, f32)] = &[
            ("AVATAR", 51.84375),
            ("WAVE", 39.640625),
            ("iiiiiiii", 24.875),
            ("WWWWWWWW", 105.625),
            ("é", 7.78125),
        ];
        for &(text, qt) in cases {
            let document = parse(&format!("<div>{text}</div>"));
            let scene = render_scene(&document, &sheet, 400, 60);
            let images = text_image_nodes(&scene);
            assert_eq!(images.len(), 1, "one real-font text image for {text:?}");
            let (bounds, _) = images[0];
            let width = bounds.width as f32;
            assert!(
                (width - qt).abs() <= 1.0,
                "layout {text:?} width {width} vs Qt {qt}"
            );
        }
    });
}

#[test]
fn layout_paints_antialiased_glyphs_from_the_font_file() {
    let Some(stack) = system_stack() else {
        return;
    };
    with_stack(stack, || {
        let sheet = StyleSheet::parse("div { font-size: 28px; color: #000000; }");
        let document = parse("<div>A</div>");
        let scene = render_scene(&document, &sheet, 120, 60);
        let images = text_image_nodes(&scene);
        assert_eq!(images.len(), 1, "the text run paints one raster image");
        let (_, data) = images[0];
        let mut partial = 0usize;
        let mut covered = 0usize;
        for pixel in &data.pixels {
            if pixel.a > 0 {
                covered += 1;
            }
            if pixel.a > 0 && pixel.a < 255 {
                partial += 1;
            }
        }
        assert!(covered > 10, "the glyph covers pixels");
        assert!(partial > 0, "the glyph edge is antialiased");

        let frame = render_frame(&document, &sheet, 120, 60);
        let mut grey = 0usize;
        for y in 0..60 {
            for x in 0..120 {
                let pixel = frame.pixel(x, y);
                if pixel.r == pixel.g && pixel.g == pixel.b && pixel.r > 0 && pixel.r < 255 {
                    grey += 1;
                }
            }
        }
        assert!(grey > 0, "the frame shows antialiased glyph edges");
    });
}

#[test]
fn font_stack_reports_cmap_hmtx_raster_and_fallback() {
    let Some(stack) = system_stack() else {
        return;
    };
    let font = stack.primary().expect("primary font");
    let glyph = font.glyph_index('A').expect("cmap has A");
    assert!(glyph > 0);
    let units = font.advance_units(glyph);
    assert!(units > 0);
    let expected = ((units as i64 * 28 + font.units_per_em() as i64 / 2)
        / font.units_per_em() as i64) as i32;
    assert_eq!(font.glyph_advance_px(glyph, 28), expected);

    let raster: RasterGlyph = font.rasterize_char('A', 28).expect("A rasterizes");
    assert!(raster.width > 0 && raster.height > 0);
    assert!(raster.coverage_sum() > 0);
    assert!(raster.has_partial_coverage(), "rasterizer antialiases edges");
    assert_eq!(
        raster.alpha.len(),
        (raster.width * raster.height) as usize
    );

    let paths = jawn_web::font::system_font_paths();
    if paths.iter().any(|path| path.contains("DejaVuSans.ttf")) && stack.font_count() >= 2 {
        assert!(font.glyph_index('⚡').is_none());
        let (index, _) = stack.font_for('⚡').expect("fallback covers U+26A1");
        assert!(index > 0, "fallback face supplies the glyph");
        let (advance, fallback) = stack.advance_px('⚡', 14);
        assert!(fallback && advance > 0);
    }
}

#[test]
fn every_misc_configure_font_family_paints_native_text() {
    // The Misc configure font picker (templates/configure/misc_setting_list.html.ep
    // @fonts plus @gb::theme_fonts in perl/gb/02_labels_and_collectives.pl).
    let families = [
        "system-ui, sans-serif",
        "Noto Sans, system-ui, sans-serif",
        "Inter, system-ui, sans-serif",
        "Cantarell, system-ui, sans-serif",
        "Segoe UI, system-ui, sans-serif",
        "Helvetica Neue, Helvetica, Arial, sans-serif",
        "Helvetica, sans-serif",
        "Arial, sans-serif",
        "Verdana, sans-serif",
        "\"Trebuchet MS\", sans-serif",
        "Trebuchet MS, sans-serif",
        "Georgia, serif",
        "Palatino Linotype, Iowan Old Style, Georgia, serif",
        "Times New Roman, serif",
        "JetBrains Mono, Courier New, monospace",
        "Courier New, monospace",
        "Courier, monospace",
        "Comic Sans MS, cursive",
        "Impact, sans-serif",
    ];
    let mut widths = Vec::new();
    for family in families {
        let sheet = StyleSheet::parse(&format!(
            "div {{ font-size: 28px; color: #000000; font-family: {family}; }}"
        ));
        let document = parse("<div>iiiiWWWW</div>");
        let scene = render_scene(&document, &sheet, 240, 60);
        let images = text_image_nodes(&scene);
        assert_eq!(images.len(), 1, "{family} paints a real-font image");
        let (bounds, data) = images[0];
        let covered = data.pixels.iter().filter(|pixel| pixel.a > 0).count();
        assert!(covered > 10, "{family} paints glyph pixels");
        widths.push((family, bounds.width));
    }
    let sans_width = widths
        .iter()
        .find(|(family, _)| *family == "Arial, sans-serif")
        .map(|(_, width)| *width)
        .unwrap();
    let serif_width = widths
        .iter()
        .find(|(family, _)| *family == "Georgia, serif")
        .map(|(_, width)| *width)
        .unwrap();
    let mono_width = widths
        .iter()
        .find(|(family, _)| *family == "Courier New, monospace")
        .map(|(_, width)| *width)
        .unwrap();
    assert_ne!(sans_width, serif_width, "sans and serif resolve distinct faces");
    assert_ne!(sans_width, mono_width, "sans and mono resolve distinct faces");
}
