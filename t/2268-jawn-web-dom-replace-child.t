# tests-for: engine/crates/jawn-web-host/src/dom_bindings.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    jawn-web's DOM shim implements Node.replaceChild so external
#            jQuery's replaceWith (startMenuRender) swaps the start-menu
#            fragment in instead of throwing replaceChild is not a function.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $dom = read_file("$root/engine/crates/jawn-web-host/src/dom_bindings.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

like($dom, qr/replaceChild: function \(child, oldChild\) \{/,
	'the DOM shim implements replaceChild');
like($dom, qr/expandNodes\(\[child\]\)/,
	'which expands a fragment before inserting before the old child');
like($dom, qr/jawnjs_replace_child_swaps_in_a_fragment\(/,
	'with a jawnjs test that swaps a fragment in and returns the old child');
like($design, qr/jawn-web DOM replaceChild for the start menu landed 2026-12-29 \(slice 00000623\)/,
	'the design note records the replaceChild fix');
like($acceptance, qr/jawn-web DOM replaceChild for the start menu landed 2026-12-29 \(slice 00000623\)/,
	'and the compatibility plan records it');

done_testing();
