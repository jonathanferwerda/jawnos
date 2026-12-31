# tests-for: engine/crates/jawn-ui/src/cursor.rs engine/crates/jawn-ui/src/lib.rs engine/crates/jawn-ui/src/wayland.rs engine/crates/jawn-ui/src/x11.rs engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-dom/src/layout_api.rs engine/crates/jawn-web-host/src/page.rs engine/crates/jawn-web/src/bin/jawn_web.rs docs/engine-a-compatibility.md
# covers: The CSS cursor property for the jawn-web engine: keywords and url() lists parse into the inherited computed style, getComputedStyle reports cursor, Page::cursor_at resolves the pointer-events hit box's cursor, and the Wayland (wl_shm cursor surface) and X11 (cursor font glyph) window backends show it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource;

my $root = repo_root();

my $cursor_rs = read_file("$root/engine/crates/jawn-ui/src/cursor.rs");
like($cursor_rs, qr/pub enum Cursor \{/, 'the engine names the CSS cursor keywords');
like($cursor_rs, qr/pub fn from_keyword\(word: &str\) -> Option<Cursor>/, 'keywords parse case-insensitively');
like($cursor_rs, qr/"not-allowed" \| "no-drop" => Cursor::NotAllowed/, 'the alias keyword resolves');
like($cursor_rs, qr/Cursor::Pointer \| Cursor::Grab \| Cursor::Grabbing => \{/, 'pointer, grab and grabbing draw the hand');
like($cursor_rs, qr/Cursor::Text \| Cursor::VerticalText => CursorImage::from_mask\(IBEAM/, 'text draws the I-beam');
like($cursor_rs, qr/pub fn image\(self\) -> CursorImage/, 'each cursor has a drawn picture');
like($cursor_rs, qr/pub fn argb_bytes\(&self\) -> Vec<u8>/, 'the picture packs into wl_shm ARGB bytes');

my $lib_rs = read_file("$root/engine/crates/jawn-ui/src/lib.rs");
like($lib_rs, qr/^mod cursor;$/m, 'jawn-ui exports the cursor module');
like($lib_rs, qr/pub use cursor::\{Cursor, CursorImage\};/, 'Cursor is the shared UI cursor type');

my $style_rs = read_file("$root/engine/crates/jawn-web-dom/src/style.rs");
like($style_rs, qr/pub cursor: Cursor,/, 'ComputedStyle stores cursor');
like($style_rs, qr/cursor: inherited\.cursor,/, 'cursor inherits down the tree');
like($style_rs, qr/cursor: Cursor::Auto,/, 'the initial cursor is auto');
like($style_rs, qr/fn parse_cursor_value\(value: &str\) -> Option<Cursor>/, 'cursor values parse');
like($style_rs, qr/trimmed\.to_ascii_lowercase\(\)\.starts_with\("url\("\)/, 'a url() item is skipped so the keyword wins');
like($style_rs, qr/lower == "inherit" \|\| lower == "unset"/, 'inherit and unset take the parent cursor');
like($style_rs, qr/lower == "initial"/, 'initial resets to auto');
like($style_rs, qr/"cursor" => \{/, 'apply_property handles cursor');

my $layout_api = read_file("$root/engine/crates/jawn-web-dom/src/layout_api.rs");
like($layout_api, qr/pub fn cursor_at_point\(/, 'layout_api resolves the cursor at a point');
like($layout_api, qr/Some\(style\.cursor\)/, 'the point returns the hit box cursor');
like($layout_api, qr/\\"cursor\\":\\"\{\}\\"/, 'getComputedStyle reports cursor');
like($layout_api, qr/style\.cursor\.css_name\(\)/, 'and reports its keyword');

my $page_rs = read_file("$root/engine/crates/jawn-web-host/src/page.rs");
like($page_rs, qr/pub fn cursor_at\(/, 'Page exposes cursor_at for the host loop');
like($page_rs, qr/crate::layout_api::cursor_at_point\(document, sheet\.as_ref\(\), boxes, x, y\)/, 'Page uses the filtered viewport sheet');

my $bin_rs = read_file("$root/engine/crates/jawn-web/src/bin/jawn_web.rs");
like($bin_rs, qr/fn set_cursor\(&mut self, cursor: jawn_ui::Cursor\) -> Result<\(\), String>/, 'the host window can set the cursor');
like($bin_rs, qr/page\.cursor_at\(document\.as_ref\(\), boxes\.as_slice\(\), w, h, px, py\)/, 'the host loop asks the page for the cursor under the pointer');
like($bin_rs, qr/if cursor != last_cursor \{/, 'and only changes the window cursor when it moves to a new shape');

my $wayland_rs = read_file("$root/engine/crates/jawn-ui/src/wayland.rs");
like($wayland_rs, qr/pub fn set_cursor\(&mut self, cursor: Cursor\) -> Result<\(\), String>/, 'the Wayland window sets a cursor');
like($wayland_rs, qr/pointer\.set_cursor\(self\.pointer_serial, Some\(&surface\), image\.hot_x, image\.hot_y\)/, 'it uploads a wl_shm cursor surface at the hotspot');
like($wayland_rs, qr/wl_shm::Format::Argb8888/, 'the cursor surface is ARGB8888');
like($wayland_rs, qr/wl_pointer::Event::Enter \{\s*serial,/, 'the pointer enter serial is captured for set_cursor');
like($wayland_rs, qr/state\.apply_cursor\(qh\);/, 'a re-enter re-applies the chosen cursor');

my $x11_rs = read_file("$root/engine/crates/jawn-ui/src/x11.rs");
like($x11_rs, qr/pub fn set_cursor\(&mut self, cursor: Cursor\) -> Result<\(\), String>/, 'the X11 window sets a cursor');
like($x11_rs, qr/fn XCreateFontCursor\(/, 'X11 binds the cursor font');
like($x11_rs, qr/XDefineCursor\(self\.display, self\.window, handle\)/, 'and defines it on the window');
like($x11_rs, qr/fn x11_font_cursor\(cursor: Cursor\) -> c_uint/, 'the cursor shape maps to an X glyph');

my $doc = read_file("$root/docs/engine-a-compatibility.md");
like($doc, qr/CSS cursor property landed 2026-12-29/, 'the engine compatibility doc records the cursor property');
like($doc, qr/Page::cursor_at/, 'and names the host lookup');

done_testing();
