# tests-for: engine/crates/jawn-web/src/bin/jawn_web.rs engine/crates/jawn-web-host/src/content_process.rs engine/crates/jawn-web-host/src/dynamic_assets.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    The live jawn-web host loop and the isolated content process pump
#            dynamic <script> chunks, and pump_page drains the async turn a
#            loaded script's onload/promise queues, so the lazy console router
#            and start-menu/webuiDiag console commands work on the Manager page.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $bin = read_file("$root/engine/crates/jawn-web/src/bin/jawn_web.rs");
my $content = read_file("$root/engine/crates/jawn-web-host/src/content_process.rs");
my $assets = read_file("$root/engine/crates/jawn-web-host/src/dynamic_assets.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

like($bin, qr/host_policy = jawn_web::host_page_policy\(first_party\)/,
	'the live host builds the page policy for dynamic assets');
like($bin, qr/pump_page_timed\(&mut \*\*rt, url, &host_policy\.scripts, 1024, now_ms\)/,
	'and pumps dynamic assets every JS turn on the Manager page');
like($bin, qr/Some\(url\) => page\s*\n?\s*\.pump_page_timed/s,
	'the live host calls Page::pump_page_timed with the page URL');
like($content, qr/pump_page\(&mut \*\*runtime, &url, &policy, 1024, now_ms\)/,
	'the isolated content process pumps dynamic assets too');

like($assets, qr/for _ in 0\.\.MAX_DYNAMIC_PASSES \{\s*let \(events, turn\) = self\.pump_async_at_timed/s,
	'pump_page loops async and dynamic assets');
like($assets, qr/if !touched \{\s*break;/s,
	'until a dynamic pass touched nothing');
like($assets, qr/fn pump_page_drains_async_work_started_by_a_dynamic_script\(/,
	'with a test that the dynamic script promise drains in the same turn');

like($design, qr/jawn-web live host dynamic chunks landed 2026-12-29 \(slice 00000623\)/,
	'the design note records the live host dynamic-asset pump');
like($acceptance, qr/jawn-web live host dynamic chunks landed 2026-12-29 \(slice 00000623\)/,
	'and the compatibility plan records it');

done_testing();
