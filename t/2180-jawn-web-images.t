# tests-for: engine/crates/jawn-web-dom/src/image_decode.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-host/src/dynamic_assets.rs engine/crates/jawn-web/tests/icon_images.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    jawn-web same-origin <img src> image loading (job 00000475):
#            load_image_source advertises the lossless WebP sidecar for
#            icon-set .svg URLs, ImageCache preloads the document's img src
#            values once, and layout paints <img>/background-image from the
#            cache so Manager icon_set icons show in captures. Crate tests
#            (run by t/2105) cover behavior; this pins the modules, wiring,
#            integration test and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $lib = join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs));
my $image = read_file("$domdir/src/image_decode.rs");
my $layout = read_file("$domdir/src/layout.rs");
my $dynamic = read_file("$host/src/dynamic_assets.rs");
my $test = read_file("$crate/tests/icon_images.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

like($image, qr/pub const IMAGE_ACCEPT\b/, 'image requests advertise the WebP sidecar');
like($image, qr/"image\/webp/, 'the Accept header names image/webp');
like($image, qr/pub fn load_image_source\b/, 'one loader decodes data URLs and fetches same-origin URLs');
like($image, qr/init\.headers\.insert\("accept", IMAGE_ACCEPT\)/,
	'and sends the Accept header on the fetch');
like($image, qr/pub struct ImageCache\b/, 'a per-page image cache stores decoded srcs');
like($image, qr/pub fn preload_document\b/, 'and preloads the document img sources');
like($image, qr/fn load_image_source_advertises_webp_and_decodes_the_sidecar\b/,
	'with a WebP negotiation/decoding test');
like($image, qr/fn image_cache_preloads_distinct_img_sources_once\b/,
	'and a cache once-per-source test');
like($layout, qr/fn image_for_src\b/, 'layout resolves img/background srcs through the cache');
like($layout, qr/pub fn render_scene_with_images\b/, 'render_scene_with_images takes the cache');
like($layout, qr/pub fn render_scene_with_canvas_slots_and_images\b/,
	'and the canvas-slot renderer takes it too');
like($layout, qr/fn img_src_and_background_paint_from_the_image_cache\b/,
	'with an img/background cache paint test');
like(read_file("$domdir/src/style.rs"), qr/element\.tag != "img"/,
	'an img box has no grey UA background placeholder');
like($lib, qr/pub image_cache: ImageCache/, 'Page owns the image cache');
like($lib, qr/pub fn set_page_url\b/, 'Page remembers its URL for relative image srcs');
like($lib, qr/pub fn preload_page_images\b/, 'and preloads the page images before layout');
like(read_file("$crate/src/bin/jawn_web.rs"), qr/page\.set_page_url\(url\)/,
	'the host remembers --url for a static render too');
like($lib, qr/self\.preload_page_images_for\(&document\)/, 'scene/frame preload images from the shared DOM snapshot');
like($lib, qr/render_scene_with_(?:images(?:_and_animations)?|filtered_stylesheet(?:_and_style_cache)?)\(/, 'and pass the cache to layout');
like($dynamic, qr/self\.set_page_url\(url\)/, 'the dynamic asset pump keeps the URL current');
like($test, qr/fn page_frame_fetches_and_paints_a_same_origin_icon\b/,
	'a Page frame fetches and paints a same-origin icon once');
like($design, qr/jawn-web same-origin img icons landed 2026-12-27 \(job 00000475\)/,
	'the design note records same-origin img loading');
like($acceptance, qr/jawn-web same-origin img icons landed 2026-12-27 \(job 00000475\)/,
	'and the acceptance plan records it');

done_testing();
