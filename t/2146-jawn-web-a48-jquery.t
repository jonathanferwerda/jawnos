# tests-for: scripts/jquery_api_inventory.pl scripts/jawn_web_harness.pl engine/crates/jawn-web-host/src/jquery.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-net/src/policy.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-host/src/dynamic_assets.rs engine/crates/jawn-web/tests/a48_native_jquery.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md t/2146-jawn-web-a48-jquery.t
# covers:    A4.8 native jQuery-compatible core: the measured API inventory,
#            the first native host+shim surface, the harness row and the docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use JSON::PP qw(decode_json);
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $script = "$root/scripts/jquery_api_inventory.pl";
my $jquery = "$root/engine/crates/jawn-web-host/src/jquery.rs";
my $dom_bindings = "$root/engine/crates/jawn-web-host/src/dom_bindings.rs";
my $rust_test = "$root/engine/crates/jawn-web/tests/a48_native_jquery.rs";
my $harness = "$root/scripts/jawn_web_harness.pl";
my $doc = "$root/docs/compositor-backed-engine.md";
my $compat = "$root/docs/engine-a-compatibility.md";

ok(-f $script, 'jquery_api_inventory.pl exists');
ok(-f $jquery, 'native jQuery core module exists');
ok(-f $dom_bindings, 'DOM bindings exist');
ok(-f $rust_test, 'A4.8 Rust integration test exists');
ok(-f $harness, 'compatibility harness exists');
ok(-f $doc && -f $compat, 'roadmap and compatibility docs exist');

my $json_out = `cd '$root' && $^X '$script' --json 2>&1`;
is($? >> 8, 0, 'jquery_api_inventory.pl --json exits 0') or diag($json_out);
my $data = eval { decode_json($json_out) };
ok(ref $data eq 'HASH', 'the inventory JSON parses') or diag($@ || $json_out);
ok(($data->{files_scanned} // 0) >= 700, 'the scan covers public/js and templates')
    or diag('files_scanned=' . ($data->{files_scanned} // 'undef'));
ok(($data->{selector_calls} // 0) > 10000, 'selector call sites are counted')
    or diag('selector_calls=' . ($data->{selector_calls} // 'undef'));
ok(($data->{selector_file_count} // 0) > 250, 'selector call sites span the web UI')
    or diag('selector_file_count=' . ($data->{selector_file_count} // 'undef'));

my %api = map { $_->{name} => $_ } @{ $data->{api} || [] };
for my $name (qw(attr text on find val append each closest css)) {
    my $row = $api{$name};
    ok($row && $row->{count} > 0, "inventory finds .$name")
        or diag("missing row: $name");
    ok($row && $row->{implemented}, "native core implements .$name")
        or diag(".$name is not in JQUERY_SUPPORTED_API");
}
for my $name (qw(ajax then fail done post)) {
    my $row = $api{$name};
    ok($row && $row->{count} > 0, "inventory finds the Ajax/Deferred row .$name")
        or diag("missing Ajax/Deferred row: $name");
    ok($row && $row->{implemented}, ".$name is marked implemented")
        or diag(".$name is not in JQUERY_SUPPORTED_API");
}
for my $name (qw(stop animate fadeIn fadeOut finish slideToggle load wrap unwrap queue)) {
    my $row = $api{$name};
    ok($row && $row->{count} > 0, "inventory finds the effects/wrapping row .$name")
        or diag("missing effects/wrapping row: $name");
    ok($row && $row->{implemented}, ".$name is marked implemented")
        or diag(".$name is not in JQUERY_SUPPORTED_API");
}
my @needed = grep { $_->{count} > 0 && !$_->{implemented} } @{ $data->{api} || [] };
is(scalar(@needed), 0, 'no used jQuery API rows remain needed')
    or diag('needed: ' . join(', ', map { $_->{name} } @needed));
my %static_names = map { $_->{name} => $_ } @{ $data->{static} || [] };
for my $name (qw(ajax each post trim get isArray extend getJSON grep map contains)) {
    ok($static_names{$name} && $static_names{$name}{count} > 0,
        "inventory finds static \$.$name")
        or diag("missing static row: $name");
}
my %supported = map { $_ => 1 } @{ $data->{supported} || [] };
ok($supported{attr} && $supported{text} && $supported{on}, 'supported list carries core rows');
ok($supported{ajax} && $supported{then} && $supported{Deferred} && $supported{when},
    'supported list claims Ajax/Deferred');
for my $name (qw(isNumeric makeArray inArray merge unique camelCase escapeSelector parseJSON)) {
    ok($supported{$name}, "native core implements the utility row \$.$name")
        or diag("missing supported utility: $name");
}
for my $name (qw(nextUntil prevUntil parentsUntil contents detach wrapAll wrapInner replaceAll)) {
    ok($supported{$name}, "native core implements the traversal/manipulation row .$name")
        or diag("missing supported method: $name");
}

my $text_out = `cd '$root' && $^X '$script' 2>&1`;
is($? >> 8, 0, 'text mode exits 0');
like($text_out, qr/selector calls: \d+ in \d+ files/, 'text mode prints the selector summary');
like($text_out, qr/^\s*dom\s+\.attr\s+\d+\s+\d+\s+implemented/m, 'text mode marks .attr implemented');

my $source = read_file($jquery);
like($source, qr/pub const JQUERY_SUPPORTED_API/, 'the API list lives in the core module');
for my $host (
    '__jawn_jquery_select', '__jawn_jquery_filter', '__jawn_jquery_matches_any',
    '__jawn_jquery_closest', '__jawn_jquery_children', '__jawn_jquery_parents',
    '__jawn_jquery_contains'
) {
    like($source, qr/\Q$host\E/, "native host function $host is registered");
}
like($source, qr/g\.\$ = jQuery/, 'the shim exposes the \$ global');
like($source, qr/g\.jQuery = jQuery/, 'the shim exposes the jQuery global');
like($source, qr/jawnos-native-1/, 'the native core reports its version');
for my $needle (qw(jQuery.Deferred jQuery.when jQuery.ajax jQuery.ajaxSetup jQuery.ajaxPrefilter jQuery.getJSON jQuery.post)) {
    like($source, qr/\Q$needle\E/, "the native core defines $needle");
}
like($source, qr/function encodeParam/, 'the core has its own URL parameter encoder for jawnjs');
for my $needle (qw(JQ.prototype.animate JQ.prototype.stop JQ.prototype.finish JQ.prototype.queue JQ.prototype.wrap JQ.prototype.unwrap JQ.prototype.load)) {
    like($source, qr/\Q$needle\E/, "the native core defines $needle");
}
like($source, qr/__jawn_jquery_data_attrs/, 'the data-* attribute host is registered');
like($source, qr/function jqSelect/, 'the native core has the jQuery selector extension path');
like($source, qr/function parseJQSelector/, 'the native core parses jQuery extension pseudo-classes');
like($source, qr/jQuery\.fn\.extend = jQuery\.extend/, 'plugins can extend jQuery.fn');
like($source, qr/jQuery\.escapeSelector = function/, 'the core has the escapeSelector utility');
like($source, qr/JQ\.prototype\.wrapAll = function/, 'the core has wrapAll/wrapInner');
like($source, qr/JQ\.prototype\.detach = function/, 'the core has detach and contents');
like($source, qr/function boxDimension/, 'the core computes content-box dimensions');
unlike($source, qr/jQuery v3\.6\.1/, 'upstream jQuery source is not embedded');

my $bindings = read_file($dom_bindings);
like($bindings, qr/mod jquery;/, 'dom_bindings declares the nested jQuery module');
like($bindings, qr/install_jquery_bindings/, 'dom_bindings installs the native jQuery core');
like($bindings, qr/globalThis\.__jawn_wrap = wrap;/, 'the DOM shim exposes the id wrapper bridge');

my $test_src = read_file($rust_test);
like($test_src, qr/page_dom_install_registers_the_native_jquery_core/, 'the installer is tested');
like($test_src, qr/jawnjs_runs_the_native_jquery_core/, 'the native core runs on jawnjs');
like($test_src, qr/jawnjs_runs_native_jquery_deferred_and_ajax/, 'the Ajax/Deferred layer is tested');
like($test_src, qr/jawnjs_runs_native_jquery_effects_wrapping_queue_and_load/, 'the effects/wrapping layer is tested');
like($test_src, qr/jquery_policy_gates_install_by_origin_and_reports_capability/, 'the origin policy is tested');
like($test_src, qr/jawnjs_honors_jquery_policy_caps/, 'the animation/queue caps are tested');
like($test_src, qr/jawnjs_runs_jquery_selector_extensions/, 'the selector extensions are tested');
like($test_src, qr/jawnjs_runs_jquery_event_parity/, 'the event parity slice is tested');
like($test_src, qr/jawnjs_runs_jquery_utilities_and_plugins/, 'the utility/plugin slice is tested');
like($test_src, qr/jawnjs_runs_jquery_traversal_and_manipulation/, 'the traversal/manipulation slice is tested');
like($test_src, qr/jawnjs_runs_jquery_data_and_dimensions/, 'the data/dimensions slice is tested');

my $harness_src = read_file($harness);
like($harness_src, qr/jquery_native/, 'the compatibility harness names the jQuery row');
my $harness_list = `cd '$root' && $^X '$harness' --list 2>&1`;
is($? >> 8, 0, 'harness --list exits 0');
like($harness_list, qr/^jquery_native\s+/m, 'harness --list prints the jQuery row');

my $roadmap = read_file($doc);
like($roadmap, qr/A4\.8 — jQuery as a first-class/, 'the roadmap has the A4.8 section');
like($roadmap, qr/Option B native core/, 'the roadmap records the native core decision');
like($roadmap, qr/Landed 2026-12-24 — A4\.8\.1/, 'the roadmap records the landed matrix/slice');
like($roadmap, qr/engine\/crates\/jawn-web-host\/src\/jquery\.rs/, 'the roadmap names the core module');
like($roadmap, qr/A4\.8\.4 origin policy and capability report landed/, 'the roadmap records the A4.8.4 slice');
like($roadmap, qr/A4\.8\.5 next five slices landed/, 'the roadmap records the A4.8.5 five-slice landing');
like($roadmap, qr/JQueryPolicy/, 'the roadmap records the jQuery policy type');
my $policy_src = read_file("$root/engine/crates/jawn-web-net/src/policy.rs");
like($policy_src, qr/pub struct JQueryPolicy/, 'JQueryPolicy lives in policy.rs');
like($policy_src, qr/pub fn allows_origin/, 'the policy checks allowed origins');
like($policy_src, qr/pub jquery: JQueryPolicy/, 'PagePolicy carries the jQuery policy');
my $lib_src = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
like($lib_src, qr/pub fn jquery_enabled/, 'Page exposes the jQuery policy decision');
like($lib_src, qr/pub fn jquery_capability_report/, 'Page exposes the capability report');
like($lib_src, qr/JQueryPolicy/, 'lib re-exports JQueryPolicy');
my $compat_src = read_file($compat);
like($compat_src, qr/^## A4\.8 native jQuery-compatible core/m, 'the matrix has an A4.8 section');
like($compat_src, qr/14,\d{3}/, 'the matrix records the measured selector call count');
like($compat_src, qr/\| `\.attr` \|[^\n]*implemented/, 'the matrix marks .attr implemented');
like($compat_src, qr/\| `\.ajax` \|[^\n]*implemented/, 'the matrix marks .ajax implemented');
like($compat_src, qr/\| `\.stop` \|[^\n]*implemented/, 'the matrix marks .stop implemented');
like($compat_src, qr/A4\.8\.3 Ajax\/Deferred landed/, 'the matrix records the A4.8.3 slice');
like($compat_src, qr/A4\.8\.3b effects\/wrapping\/queue\/load landed/, 'the matrix records the A4.8.3b slice');
like($compat_src, qr/A4\.8\.4 origin policy and capability report landed/, 'the matrix records the A4.8.4 slice');
like($compat_src, qr/A4\.8\.5 next five native jQuery slices landed/, 'the matrix records the A4.8.5 five-slice landing');

done_testing();
