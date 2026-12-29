# tests-for: engine/crates/jawn-web-dom/src/css.rs engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web/tests/a4_house_css_caps.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.4 house CSS/display policy caps: the house user stylesheet's
#            overflow cap, body font, tracking-pixel rules, the font-size
#            floor, fixed-overlay downgrade and 1px tracking-pixel hiding,
#            applied to untrusted pages only (first-party author styles kept).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $manifest = "$root/engine/Cargo.toml";
my $css = read_file("$domdir/src/css.rs");
my $style = read_file("$domdir/src/style.rs");
my $test = read_file("$crate/tests/a4_house_css_caps.rs");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

like($css, qr/html, body \{ overflow: auto; \}/,
	'the house stylesheet overrides page overflow for scroll-jacking');
like($css, qr/body \{ color: #111111; font-size: 14px; \}/,
	'the house stylesheet sets the readable body font');
like($css, qr/iframe\[width=\\"1\\"\]/,
	'the house stylesheet hides 1px iframe tracking pixels');
like($style, qr/pub const HOUSE_MIN_FONT_SCALE/,
	'the house font-size floor constant exists');
like($style, qr/fn apply_house_caps/,
	'the house display caps pass exists');
like($style, qr/style\.position == Position::Fixed/,
	'fixed overlays are capped');
like($test, qr/untrusted_pages_get_the_house_display_caps/,
	'the untrusted caps test exists');
like($test, qr/first_party_pages_keep_author_styles/,
	'the first-party author-style test exists');
like($engine_doc, qr/A4\.4 house CSS\/display policy caps/,
	'the engine design doc records the caps');
like($compat_doc, qr/A4\.4 house CSS\/display policy caps/,
	'the compatibility doc records the caps');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 2 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --test a4_house_css_caps 2>&1`;
    is($? >> 8, 0, 'cargo test a4_house_css_caps passes') or diag($out);
    like($out, qr/untrusted_pages_get_the_house_display_caps \.\.\. ok/,
        'the untrusted caps test ran');
}

done_testing();
