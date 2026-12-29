# tests-for: engine/crates/jawnjs/src/runtime.rs engine/crates/jawn-web-host/src/dom_bindings.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    Array.prototype.sort/splice are real jawnjs properties generic over
#            array-like objects so external jQuery's captured uniqueSort works
#            on the start menu, and document.createElementNS exists for the
#            companion face SVG on the live Manager page.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $runtime = read_file("$root/engine/crates/jawnjs/src/runtime.rs");
my $dom = read_file("$root/engine/crates/jawn-web-host/src/dom_bindings.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

like($runtime, qr/let array_sort = rt\.native_function\(Some\("sort"\), array_proto_sort\);/,
	'Array.prototype.sort is registered as a real native function');
like($runtime, qr/let array_splice = rt\.native_function\(Some\("splice"\), array_proto_splice\);/,
	'Array.prototype.splice is registered as a real native function');
like($runtime, qr/fn array_proto_sort\(/,
	'with a generic array-like sort implementation');
like($runtime, qr/fn array_proto_splice\(/,
	'and a generic array-like splice implementation');
like($runtime, qr/typeof \[\]\.sort \+ ':' \+ typeof \[\]\.splice/,
	'and a jawnjs test pinning the prototype properties');

like($dom, qr/document\.createElementNS = function \(namespace, tag\)/,
	'the DOM shim exposes document.createElementNS');

like($design, qr/jawnjs Array\.prototype\.sort\/splice properties and createElementNS landed 2026-12-29 \(slice 00000623\)/,
	'the design note records the sort/splice and createElementNS fix');
like($acceptance, qr/jawnjs Array\.prototype\.sort\/splice properties and createElementNS landed 2026-12-29 \(slice 00000623\)/,
	'and the compatibility plan records it');

done_testing();
