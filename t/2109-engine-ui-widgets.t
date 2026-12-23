# tests-for: engine/crates/jawn-ui/src/image.rs engine/crates/jawn-ui/src/protocol.rs engine/crates/jawn-ui/src/scene.rs engine/crates/jawn-ui/src/input.rs engine/crates/jawn-ui/src/host.rs engine/crates/jawn-ui/src/wayland.rs engine/crates/jawn-ui/examples/screen.rs engine/crates/jawn-ui/Cargo.toml lib/JawnOS/Domain/UiProtocol.pm lib/JawnOS/Domain/Loader.pm scripts/engine_ui_bridge.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the A1 widget/role set: input/IME, list/scroll, image and focus in the
#            protocol, scene, host and Wayland text-input adapter, the Perl
#            builders and the live Widgets demo screen and transport.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use IO::Select ();
use IPC::Open2 qw(open2);
use JSON::PP ();
use MIME::Base64 qw(decode_base64);
use Test::More;
use JawnOSTest;

my $root = abs_path("$FindBin::Bin/..");
my $domain = read_file("$root/lib/JawnOS/Domain/UiProtocol.pm");
my $bridge = read_file("$root/scripts/engine_ui_bridge.pl");
my $protocol = read_file("$root/engine/crates/jawn-ui/src/protocol.rs");
my $host = read_file("$root/engine/crates/jawn-ui/src/host.rs");
my $scene = read_file("$root/engine/crates/jawn-ui/src/scene.rs");
my $wayland = read_file("$root/engine/crates/jawn-ui/src/wayland.rs");
my $example = read_file("$root/engine/crates/jawn-ui/examples/screen.rs");
my $toml = read_file("$root/engine/crates/jawn-ui/Cargo.toml");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $matrix = read_file("$root/docs/engine-a-compatibility.md");

like($domain, qr/^sub ui_protocol_input\b/m, 'the domain builds input items');
like($domain, qr/^sub ui_protocol_list\b/m, 'list items');
like($domain, qr/^sub ui_protocol_image\b/m, 'and image items');
like($domain, qr/^sub ui_protocol_image_rgba\b/m, 'with an RGBA helper');
like($domain, qr/app => 'widgets'/, 'the Widgets demo screen is registered');
like($protocol, qr/Input,\n\s+List,\n\s+Image,/, 'the engine protocol has the new roles');
like($protocol, qr/ActionKind::Scroll/, 'and the scroll action');
like($protocol, qr/pub fn input_text_bounds/, 'inputs expose their text area');
like($scene, qr/Image \{ data: Arc<ImageData> \}/, 'the scene paints images');
like($scene, qr/pub clip: Option<Rect>/, 'and clips nodes');
like($host, qr/pub fn ime_active/, 'the host tracks input/IME focus');
like($host, qr/fn cycle_focus/, 'and tabs through focusables');
like($wayland, qr/zwp_text_input_v3::ZwpTextInputV3/, 'Wayland binds text-input v3');
like($wayland, qr/Event::PreeditString/, 'and receives preedit text');
like($example, qr/engine_ui_bridge\.pl/, 'the screen example drives the live bridge');
like($toml, qr/features = \["client", "unstable"\]/, 'the wayland feature enables unstable protocols');
like($toml, qr/name = "screen"[\s\S]*required-features = \["wayland"\]/,
	'and registers the wayland-gated screen example');
like($bridge, qr/ui_protocol_local/, 'the transport skips Manager.pl for local screens');
like($design, qr/A1 widget\/role set landed/, 'the design note records the widget/role landing');
like($design, qr/Verified on the table \(Sway 1\.12, `wayland-1`, 2026-12-23\)/,
	'with the table verification');
like($matrix, qr/widget\/role set \(input\/IME, list\/scroll, image, focus\) plus the Widgets demo/,
	'and the acceptance plan records the widget/role set');

ok(subs::provides('ui_protocol_input'), 'the loader maps the input builder');
ok(subs::provides('ui_protocol_list'), 'the loader maps the list builder');
ok(subs::provides('ui_protocol_image_rgba'), 'the loader maps the image builder');
ok(subs::ui_protocol_known('widgets'), 'Widgets is a known protocol screen');
ok(subs::ui_protocol_local('widgets'), 'and a self-contained one');
ok(!subs::ui_protocol_local('clock'), 'while Clock still needs the Manager');

subs::ui_protocol_action('widgets',
	{ type => 'action', kind => 'press', target => 'clear', value => 'widgets.clear' });

my $state = subs::ui_protocol_state('widgets', 480, 320, undef, 1);
ok(ref $state eq 'HASH', 'the Widgets screen builds a state');
my %item = map { ($_->{'id'} // '') => $_ } @{ $state->{'items'} || [] };
is($item{'name'}{'role'}, 'input', 'the name field is an input item');
is($item{'name'}{'placeholder'}, 'Type a name', 'with a placeholder');
ok($item{'rows'}{'role'} eq 'list', 'the rows container is a list item');
cmp_ok($item{'rows'}{'scroll_max'}, '>', 0, 'with a scrollable extent');
is($item{'logo'}{'role'}, 'image', 'the logo is an image item');
is($item{'logo'}{'image_width'}, 16, 'with its width');
my $image_bytes = decode_base64($item{'logo'}{'image'} // '');
is(length($image_bytes), 16 * 16 * 4, 'and a full RGBA payload');
ok(ref $item{'row_0'}{'clip'} eq 'ARRAY', 'list rows carry a clip rectangle');
is($item{'row_0'}{'action'}, 'widgets.select:0', 'and their own selection action');

my $text_action = subs::ui_protocol_action('widgets',
	{ type => 'action', kind => 'text', target => 'name', value => 'Ada' });
ok($text_action->{'handled'}, 'typing into the input is handled');
my $updated = subs::ui_protocol_state('widgets', 480, 320, undef, 2);
my %updated_item = map { ($_->{'id'} // '') => $_ } @{ $updated->{'items'} || [] };
is($updated_item{'name'}{'text'}, 'Ada', 'and lands in the input value');
subs::ui_protocol_action('widgets',
	{ type => 'action', kind => 'key', target => 'name', value => 'Backspace' });
$updated = subs::ui_protocol_state('widgets', 480, 320, undef, 3);
%updated_item = map { ($_->{'id'} // '') => $_ } @{ $updated->{'items'} || [] };
is($updated_item{'name'}{'text'}, 'Ad', 'backspace trims the last character');
subs::ui_protocol_action('widgets',
	{ type => 'action', kind => 'key', target => 'name', value => 'Enter' });
$updated = subs::ui_protocol_state('widgets', 480, 320, undef, 4);
%updated_item = map { ($_->{'id'} // '') => $_ } @{ $updated->{'items'} || [] };
is($updated_item{'value'}{'text'}, 'Count: 1', 'Enter counts the value');

my $scroll_max = $item{'rows'}{'scroll_max'};
my $scroll = subs::ui_protocol_action('widgets',
	{ type => 'action', kind => 'scroll', target => 'rows', value => '24' });
ok($scroll->{'handled'}, 'a wheel scroll is handled');
$updated = subs::ui_protocol_state('widgets', 480, 320, undef, 5);
%updated_item = map { ($_->{'id'} // '') => $_ } @{ $updated->{'items'} || [] };
is($updated_item{'rows'}{'scroll'}, 24, 'and moves the list offset');
subs::ui_protocol_action('widgets',
	{ type => 'action', kind => 'scroll', target => 'rows', value => '99999' });
$updated = subs::ui_protocol_state('widgets', 480, 320, undef, 6);
%updated_item = map { ($_->{'id'} // '') => $_ } @{ $updated->{'items'} || [] };
is($updated_item{'rows'}{'scroll'}, $scroll_max, 'clamped at the bottom of the list');
subs::ui_protocol_action('widgets',
	{ type => 'action', kind => 'key', target => 'rows', value => 'Home' });
$updated = subs::ui_protocol_state('widgets', 480, 320, undef, 6);
%updated_item = map { ($_->{'id'} // '') => $_ } @{ $updated->{'items'} || [] };
is($updated_item{'rows'}{'scroll'}, 0, 'Home scrolls a focused list to the top');
subs::ui_protocol_action('widgets',
	{ type => 'action', kind => 'key', target => 'rows', value => 'Down' });
$updated = subs::ui_protocol_state('widgets', 480, 320, undef, 6);
%updated_item = map { ($_->{'id'} // '') => $_ } @{ $updated->{'items'} || [] };
is($updated_item{'rows'}{'scroll'}, 24, 'and Down scrolls it one row');
subs::ui_protocol_action('widgets',
	{ type => 'action', kind => 'press', target => 'row_3', value => 'widgets.select:3' });
$updated = subs::ui_protocol_state('widgets', 480, 320, undef, 7);
%updated_item = map { ($_->{'id'} // '') => $_ } @{ $updated->{'items'} || [] };
is($updated_item{'row_3'}{'color'}, '#264a6e', 'a pressed row shows as selected');

my ($reader, $writer);
my $pid = open2($reader, $writer, $^X, "$root/scripts/engine_ui_bridge.pl",
	'--app', 'widgets', '--width', '480', '--height', '320', '--interval-ms', '5000');
my $select = IO::Select->new($reader);
my $json = JSON::PP->new->canonical;

sub read_line {
	my ($timeout) = @_;
	return undef unless $select->can_read($timeout);
	my $line = <$reader>;
	return undef if !defined $line;
	chomp $line;
	return $line;
}

my $line = read_line(5);
ok(defined $line, 'the local Widgets bridge emits a state line without Manager.pl');
my $first = defined $line ? eval { $json->decode($line) } : undef;
is(ref $first eq 'HASH' ? ($first->{'app'} // '') : '', 'widgets', 'for the widgets app');
print $writer $json->encode({
	type => 'action', revision => 1, kind => 'text', target => 'name', value => 'Bo',
}), "\n";
$writer->flush();
my $second_line = read_line(5);
ok(defined $second_line, 'typing emits a fresh state line');
my $second = defined $second_line ? eval { $json->decode($second_line) } : undef;
my ($name_item) = grep {
	ref $_ eq 'HASH' && ($_->{'id'} // '') eq 'name'
} @{ ref $second eq 'HASH' ? ($second->{'items'} || []) : [] };
is(ref $name_item eq 'HASH' ? ($name_item->{'text'} // '') : '', 'Bo',
	'and the bridge state carries the typed text');
close $writer;
waitpid($pid, 0);
is($? >> 8, 0, 'closing stdin ends the bridge cleanly');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 6 unless length $cargo;
	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	my $test_out = `'$cargo' test --offline --manifest-path '$root/engine/Cargo.toml' -p jawn-ui 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-ui passes') or diag($test_out);
	like($test_out, qr/protocol::tests::widget_items_roundtrip_all_fields/,
		'the widget protocol roundtrip test ran');
	like($test_out, qr/scene::tests::node_clip_limits_painting_and_hit_testing/,
		'the scene clip test ran');
	like($test_out, qr/host::tests::host_focus_survives_state_updates_and_drives_input_actions/,
		'the host focus/input test ran');
	like($test_out, qr/host::tests::host_wheel_over_a_list_emits_a_scroll_action/,
		'the wheel scroll test ran');
	like($test_out, qr/host::tests::host_preedit_is_local_and_commit_clears_it/,
		'the IME preedit test ran');
}

done_testing();
