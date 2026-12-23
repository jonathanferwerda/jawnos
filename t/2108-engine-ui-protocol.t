# tests-for: lib/JawnOS/Domain/UiProtocol.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Routes/manager_ui.pm lib/JawnOS/Controller/manager_ui.pm lib/JawnOS/Routes.pm scripts/engine_ui_bridge.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the A1 protocol screen platform: the generic Manager UiState stream
#            route and line transport, the item/state builders and the first
#            protocol screen (Clock).

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Slurp qw(read_file write_file);
use IO::Select ();
use IPC::Open2 qw(open2);
use JSON::PP ();
use Test::More;
use JawnOSTest;

my $root = abs_path("$FindBin::Bin/..");
my $domain = read_file("$root/lib/JawnOS/Domain/UiProtocol.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_ui.pm");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_ui.pm");
my $script = "$root/scripts/engine_ui_bridge.pl";
my $bridge = read_file($script);

like($domain, qr/^sub ui_protocol_state\b/m, 'the domain builds protocol state lines');
like($domain, qr/^sub ui_protocol_action\b/m, 'and dispatches protocol actions');
like($domain, qr/^sub ui_protocol_register\b/m, 'with a screen registry');
like($domain, qr/'clock\.refresh'/, 'the Clock screen carries its refresh action');
like($routes, qr{\[99904, 'get', '/manager/ui/state', 'action_99904'\]},
	'the route table has the state snapshot route');
like($routes, qr{\[99905, 'websocket', '/manager/ui/stream', 'action_99905'\]},
	'and the streaming websocket route');
like($controller, qr/^sub action_99904\b/m, 'the controller defines the state action');
like($controller, qr/^sub action_99905\b/m, 'and the stream action');
like($controller, qr/ui_protocol_state/, 'both call the shared screen registry');
like(read_file("$root/lib/JawnOS/Routes.pm"), qr/\bmanager_ui\b/,
	'the route module is registered in @NAMES');
like($bridge, qr/IO::Select/, 'the transport waits on stdin with IO::Select');
like($bridge, qr/--app/, 'the transport takes an app name');
like($bridge, qr/--state-command/, 'and a fixture state command');

my $compile = `'$^X' -c '$script' 2>&1`;
is($? >> 8, 0, 'the bridge script compiles') or diag($compile);

ok(subs::provides('ui_protocol_state'), 'the domain loader maps the protocol state builder');
ok(subs::ui_protocol_known('clock'), 'Clock is the first registered protocol screen');
ok(grep({ $_ eq 'clock' } subs::ui_protocol_apps()), 'and the registry lists it');
ok(!subs::ui_protocol_known('not-an-app'), 'an unknown app is refused');

is_deeply(subs::ui_protocol_text_size('12:00', 2), [58, 14],
	'mono text sizing matches the engine 5x7 font');
is_deeply(subs::ui_protocol_text_size('', 1), [0, 0], 'empty text has no size');

my $json = JSON::PP->new->canonical;
my $sample = {
	now => 1798027200000,
	alarms => [
		{ uuid => 'a1', hour => 8, minute => 30, label => 'Wake', enabled => 1,
			next_at => 1798032600000, ringing => 0, snooze_until => 0 },
	],
	timers => [
		{ uuid => 't1', label => 'Tea', ends_at => 1798027380000, state => 'running', kind => 'timer' },
	],
};

my $state = subs::ui_protocol_state('clock', 480, 320, $sample, 5);
ok(ref $state eq 'HASH', 'the Clock screen builds a state');
is($state->{'type'}, 'state', 'the state line carries its protocol type');
is($state->{'app'}, 'clock', 'and the app name');
is($state->{'title'}, 'Clock', 'and the title');
is($state->{'revision'}, 5, 'and the caller revision');
my %item = map { ($_->{'id'} // '') => $_ } @{ $state->{'items'} || [] };
is($item{'time'}{'role'}, 'text', 'the time is a text item');
is($item{'time'}{'text'}, '07:00', 'in the house Eastern clock');
is($item{'date'}{'text'}, 'Wed, Dec 23', 'the date line is formatted');
like($item{'next'}{'text'}, qr/^Next alarm\s+08:30\s+Wake/, 'the next alarm line is built');
is($item{'timer_0'}{'text'}, '03:00  Tea', 'a running timer counts down');
is($item{'refresh'}{'role'}, 'button', 'the refresh button is a button item');
is($item{'refresh'}{'action'}, 'clock.refresh', 'with the refresh action');
is($item{'refresh'}{'rect'}[2], 92, 'and the mobile-safe minimum width at 480');

my $offline = subs::ui_protocol_state('clock', 320, 200, {}, 1);
my %off_item = map { ($_->{'id'} // '') => $_ } @{ $offline->{'items'} || [] };
ok($off_item{'offline'}, 'an empty raw state shows the offline line');
ok(!defined subs::ui_protocol_state('not-an-app', 480, 320, $sample, 1),
	'unknown apps have no state');

my $refresh_result = subs::ui_protocol_action('clock',
	{ type => 'action', revision => 1, kind => 'press', target => 'refresh', value => 'clock.refresh' });
ok($refresh_result->{'handled'} && $refresh_result->{'force'},
	'a clock.refresh action asks for a re-read');
my $unknown_result = subs::ui_protocol_action('clock',
	{ type => 'action', revision => 1, kind => 'press', target => 'x', value => 'clock.nope' });
ok(!$unknown_result->{'handled'}, 'an unknown action is ignored');

my $first_state = subs::ui_protocol_state('clock', 480, 320, $sample, 1);
my $renumbered = subs::ui_protocol_state('clock', 480, 320, $sample, 9);
is(subs::ui_protocol_signature($first_state), subs::ui_protocol_signature($renumbered),
	'the stream signature ignores the revision counter');
$renumbered->{'items'}[2]{'text'} = '07:01';
isnt(subs::ui_protocol_signature($first_state), subs::ui_protocol_signature($renumbered),
	'and changes when the visible screen changes');

my $dir = tempdir(CLEANUP => 1);
my $state_file = "$dir/state.json";
write_file($state_file, $json->encode($sample) . "\n");
my $state_cmd = "cat '$state_file'";

my $once = `'$^X' '$script' --app clock --once --state-command "$state_cmd" 2>&1`;
is($? >> 8, 0, '--once exits 0') or diag($once);
my $decoded = eval { $json->decode($once) };
ok(ref $decoded eq 'HASH' && ($decoded->{'type'} // '') eq 'state'
	&& ($decoded->{'app'} // '') eq 'clock', 'and emits the raw protocol state line');
my ($refresh_button) = grep {
	ref $_ eq 'HASH' && ($_->{'id'} // '') eq 'refresh'
} @{ $decoded->{'items'} || [] };
is(ref $refresh_button eq 'HASH' ? $refresh_button->{'action'} : undef, 'clock.refresh',
	'with the Clock refresh action');

my $bad = `'$^X' '$script' --app not-an-app --once --state-command "$state_cmd" 2>&1`;
is($? >> 8, 2, 'an unknown app is refused');
like($bad, qr/unknown app/, 'with a named error');

my ($reader, $writer);
my $pid = open2($reader, $writer, $^X, $script,
	'--app', 'clock', '--interval-ms', '5000', '--state-command', $state_cmd);
my $select = IO::Select->new($reader);

sub read_line {
	my ($timeout) = @_;
	return undef unless $select->can_read($timeout);
	my $line = <$reader>;
	return undef if !defined $line;
	chomp $line;
	return $line;
}

my $line_one = read_line(5);
ok(defined $line_one, 'the bridge emits a state line on start');
my $state_one = defined $line_one ? eval { $json->decode($line_one) } : undef;
is(ref $state_one eq 'HASH' ? ($state_one->{'revision'} // 0) : 0, 1,
	'with revision 1');

my $later = { %{$sample}, now => 1798027260000 };
write_file($state_file, $json->encode($later) . "\n");
my $refresh_line = '{"type":"action","revision":1,"kind":"press","target":"refresh","value":"clock.refresh"}';
print $writer $refresh_line, "\n";
$writer->flush();
my $line_two = read_line(5);
ok(defined $line_two, 'a clock.refresh action emits a fresh state line');
my $state_two = defined $line_two ? eval { $json->decode($line_two) } : undef;
is(ref $state_two eq 'HASH' ? ($state_two->{'revision'} // 0) : 0, 2,
	'with the next revision');
my ($time_two) = grep {
	ref $_ eq 'HASH' && ($_->{'id'} // '') eq 'time'
} @{ ref $state_two eq 'HASH' ? ($state_two->{'items'} || []) : [] };
is(ref $time_two eq 'HASH' ? $time_two->{'text'} : undef, '07:01',
	'and the refreshed time');

close $writer;
waitpid($pid, 0);
is($? >> 8, 0, 'closing stdin ends the bridge cleanly');

done_testing();
