# tests-for: engine/crates/jawn-web/src/routes.rs engine/crates/jawn-web/src/routes_generated.rs engine/crates/jawn-web/src/route_bridge.rs engine/crates/jawn-web/src/dom_bindings.rs engine/crates/jawn-web/examples/route_page.rs engine/crates/jawn-web/Cargo.toml scripts/engine_route_catalog.pl scripts/engine_route_bridge.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the typed route bridge: the generated app.do route catalogue, the
#            Rust RouteBridge/LineRouteTransport over the JsRuntime seam host
#            function, and the Manager-side line bridge with --resolve.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file write_file);
use JSON::PP ();

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $catalog_script = "$root/scripts/engine_route_catalog.pl";
my $bridge_script = "$root/scripts/engine_route_bridge.pl";
my $generated = read_file("$crate/src/routes_generated.rs");

my $check = `'$^X' '$catalog_script' --check 2>&1`;
is($? >> 8, 0, 'the generated route catalogue is current') or diag($check);
like($check, qr/\d+ routes/, 'the catalogue check reports the route count');

like($generated, qr/pub static ROUTES: &\[RouteSpec\]/, 'the catalogue is a typed RouteSpec table');
like($generated, qr/name: "clock\.timers"/, 'it carries the Clock timer route');
like($generated, qr/path: "\/manager\/clock\/state"/, 'with the Manager path');
like($generated, qr/name: "market\.add_item"/, 'and the market write route');
like($generated, qr/kind: RouteKind::Write/, 'with read/write kinds');
like($generated, qr/required: &\["text"\]/, 'and required parameters');

like(read_file("$crate/src/route_bridge.rs"), qr/pub trait RouteTransport/,
	'the Rust route bridge has a transport seam');
like(read_file("$crate/src/route_bridge.rs"), qr/pub const ROUTE_HOST_FUNCTION: &str = "jawnos_route"/,
	'and installs the jawnos_route host function');
like(read_file("$crate/src/route_bridge.rs"), qr/pub const ROUTE_SHIM_JS/,
	'with a JS shim for jawnos.route');
like(read_file("$crate/src/route_bridge.rs"), qr/globalThis\.jawnos\.route = route/,
	'that exposes jawnos.route on the global');
like(read_file("$crate/src/spidermonkey.rs"), qr/pub fn with_route_bridge/,
	'SpiderMonkeyRuntime can be created with the route bridge');
like(read_file("$crate/src/spidermonkey.rs"), qr/pub fn with_default_route_bridge/,
	'or wired to the Manager line bridge by default');
like(read_file("$crate/src/lib.rs"), qr/pub fn run_scripts_with_routes/,
	'Page can install storage and routes before its scripts');
like(read_file("$crate/src/lib.rs"), qr/pub fn run_scripts_for_url_with_dom/,
	'Page can install DOM/window bindings for page scripts');
like(read_file("$crate/src/dom_bindings.rs"), qr/pub const DOM_SHIM_JS/,
	'the DOM shim builds document/window over host functions');
like(read_file("$crate/src/dom_bindings.rs"), qr/globalThis\.document = document/,
	'and binds document on the global');
my $example = "$crate/examples/route_page.rs";
like(read_file($example), qr/with_default_route_bridge/,
	'the route_page example wires the default route bridge');
like(read_file($example), qr/run_scripts_for_url/,
	'and runs the page scripts for its URL');
like(read_file("$crate/src/route_bridge.rs"), qr/pub struct LineRouteTransport/,
	'with a line transport for the Manager bridge');

my $compile = `'$^X' -c '$bridge_script' 2>&1`;
is($? >> 8, 0, 'the route bridge script compiles') or diag($compile);

my $dir = tempdir(CLEANUP => 1);
my $input = "$dir/requests.jsonl";
write_file($input, join("\n",
	'{"name":"clock.timers","params":{}}',
	'{"name":"email.count","params":{"folder":"inbox"}}',
	'{"name":"nope.nope","params":{}}',
	'{"name":"clock.timers","params":{"x":"1"}}',
	'{"name":"market.add_item","params":{}}',
) . "\n");

my $out = `'$^X' '$bridge_script' --resolve < '$input' 2>/dev/null`;
is($? >> 8, 0, '--resolve exits 0') or diag($out);
my @lines = split /\n/, $out;
is(scalar @lines, 5, 'one reply line per request');
my $json = JSON::PP->new->canonical;

my ($clock_line) = grep { /^ok\t/ && /clock\.timers/ } @lines;
ok(defined $clock_line, 'clock.timers resolves');
my $clock = defined $clock_line ? eval { $json->decode($clock_line =~ s/^ok\t//r) } : undef;
is(ref $clock eq 'HASH' ? $clock->{'method'} : undef, 'get', 'with its method');
is(ref $clock eq 'HASH' ? $clock->{'path'} : undef, '/manager/clock/state', 'and path');
is(ref $clock eq 'HASH' ? $clock->{'kind'} : undef, 'read', 'and kind');

my ($email_line) = grep { /^ok\t/ && /email\.count/ } @lines;
ok(defined $email_line, 'email.count resolves');
my $email = defined $email_line ? eval { $json->decode($email_line =~ s/^ok\t//r) } : undef;
is(ref $email eq 'HASH' ? $email->{'params'}{'folder'} : undef, 'inbox', 'and carries its parameter');

like(join("\n", @lines), qr/^error\tunknown route: nope\.nope$/m, 'an unknown route is refused');
like(join("\n", @lines), qr/^error\troute clock\.timers does not take parameter "x"/m,
	'an undeclared parameter is refused');
like(join("\n", @lines), qr/^error\troute market\.add_item needs the "text" parameter/m,
	'a missing required parameter is refused');

my $doc = read_file("$root/docs/compositor-backed-engine.md");
like($doc, qr/typed route bridge/i, 'the engine note records the typed route bridge');
like(read_file("$root/docs/engine-a-compatibility.md"), qr/typed route bridge/i,
	'and the acceptance plan names it');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 3 unless length $cargo;

	my $manifest = "$root/engine/Cargo.toml";
	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	my $test = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-web passes') or diag($test);
	like($test, qr/route_bridge::tests::catalog_carries_the_clock_email_and_market_routes/,
		'the route catalogue test ran');
	like($test, qr/route_bridge::tests::installing_registers_the_host_function_on_the_runtime/,
		'the host function registration test ran');
}

my $include = $ENV{'MOZJS_INCLUDE_DIR'} || '';
my $lib = $ENV{'MOZJS_LIB_DIR'} || '';
SKIP: {
	skip 'MOZJS_INCLUDE_DIR/MOZJS_LIB_DIR unset', 7
		unless length $cargo && length $include && length $lib;

	my $manifest = "$root/engine/Cargo.toml";
	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	local $ENV{'LD_LIBRARY_PATH'} = join(':', $lib, $ENV{'LD_LIBRARY_PATH'} || '');
	my $test = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --features spidermonkey 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-web --features spidermonkey passes') or diag($test);
	like($test, qr/route_bridge::tests::spider_monkey_calls_the_typed_route_host_function/,
		'SpiderMonkey calls jawnos_route through the route bridge');
	like($test, qr/route_bridge::tests::spider_monkey_runtime_constructor_wires_the_route_bridge/,
		'and jawnos.route is installed by SpiderMonkeyRuntime::with_route_bridge');
	like($test, qr/dom_bindings::tests::spider_monkey_renders_route_data_into_the_page/,
		'page script renders route data into the DOM');
	my $run = `'$cargo' run --offline --manifest-path '$manifest' -p jawn-web --features spidermonkey --example route_page -- --resolve 2>/dev/null`;
	is($? >> 8, 0, 'the route_page example runs with --resolve') or diag($run);
	like($run, qr/clock\.timers/, 'and calls the typed route from page script');
	like($run, qr{/manager/clock/state}, 'via the resolved Manager route');
}

done_testing();
