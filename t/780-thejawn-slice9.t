# tests-for: lib/JawnOS/Domain/TheJawnGrounding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm public/js/manager/thejawn_companion.js templates/manager.html.ep perl/help/topics_apps.pl
# covers:    Slice 9 of the personality roadmap: noticed things earn bubbles
#             from the utility pass (an appointment starting within 15
#             minutes, a change of place against the previous cache, 5,000
#             steps today — deduped, expiring, behind the padlock and mute
#             gates), the notice kind and expiry on the bubble routes, and
#             the click split: single click toggles the bubble (server line
#             or his greeting), double-click opens the Guide chat.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
my $grounding = read_file("$root/lib/JawnOS/Domain/TheJawnGrounding.pm");
my $loader    = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $help_ctl  = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my $companion = js_source('public/js/manager/thejawn_companion.js');
my $manager_ep = read_file("$root/templates/manager.html.ep");
my $topic     = read_file("$root/perl/help/topics_apps.pl");

# ------------------------------------------------------------------- shape
like($loader, qr/the_jawn_utility_tick/, 'the utility tick stays registered');
like($grounding, qr/notice:appt:/, 'the appointment notice is picked');
like($grounding, qr/notice:place:/, 'the place-change notice is picked');
like($grounding, qr/notice:steps:/, 'the steps notice is picked');
like($grounding, qr/the_jawn_notices_seen/, 'notices are deduped house-wide');
like($grounding, qr/next_ts/, 'the slow facts carry the next instant');
like($help_ctl, qr/\$kind eq 'notice'/, 'the bubble reader accepts the notice kind');
like($help_ctl, qr/\$bubble->\{'kind'\}.*ne 'notice'/s, 'a notice ack touches no budget');
like($help_ctl, qr/until/, 'the bubble reader passes the notice expiry through');
like($companion, qr/function thejawnBubbleToggle/, 'the click toggle exists');
like($companion, qr/function thejawnBubbleShowLocal/, 'the greeting bubble exists');
like($companion, qr/thejawnCompanionClickAt/, 'the second-tap chat path exists');
like($companion, qr/thejawnCompanionClickTimer/, 'single and double click are disambiguated');
like($companion, qr/thejawnBubbleHiddenId/, 'a click-hidden bubble stays hidden across polls');
unlike($manager_ep, qr/hint="[^"]*double-click to talk/, 'no hover hint teaches the click split');
like($topic, qr/double-click him/, 'the topic teaches the click split');
like($topic, qr/Things he notices earn a bubble/, 'the topic explains notices');

# ------------------------------------------------------------- the notices
require "$root/lib/JawnOS/Domain/Loader.pm";
subs::preload($_) for qw(
	db_raw rightNow format_name voice_funnel_self_app
	clothesline_current_place guide_turn_recent appointment_private_now
	setting_grabber setting_setter sound_muted_for
);
require "$root/lib/JawnOS/Domain/TheJawnGrounding.pm";

{
	no warnings 'redefine';
	my $NOW = 1796859650000;
	my %store;
	my $delta_ms = 600_000;
	my $place_home = 1;
	my $steps_now = 1200;
	my $locked = 0;
	my $muted = 0;

	my $key = sub { join('|', $_[0] // '', $_[1] // '') };
	my $seed_prev = sub {
		my ($place) = @_;
		$store{ $key->('__president', 'the_jawn_grounding') } = JSON::PP::encode_json({
			ts => $NOW, facts => { place => $place, steps => 100 },
		});
	};
	my $bubble = sub {
		my $raw = $store{ $key->('__president', 'the_jawn_bubble') };
		return undef unless defined $raw && length $raw;
		return eval { JSON::PP::decode_json($raw) };
	};

	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		return $store{ $key->($opts->{'app'}, $opts->{'setting'}) };
	};
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		$store{ $key->($opts->{'app'}, $opts->{'setting'}) } = $opts->{'value'};
		return 1;
	};
	local *subs::rightNow = sub { return $NOW };
	local *subs::format_name = sub { return ucfirst($_[0] // '') };
	local *subs::voice_funnel_self_app = sub { return 'me' };
	local *subs::clothesline_current_place = sub { return { lat => 1, lon => 2, home => $place_home } };
	local *subs::guide_turn_recent = sub { return [ map { { window_app => 'music' } } (1 .. 3) ] };
	local *subs::appointment_private_now = sub { return 0 };
	local *subs::sound_muted_for = sub { return $muted };
	local *Manager::padlock_global_locked = sub { return $locked };
	local *subs::db_raw = sub {
		my ($sql, @bind) = @_;
		return [ { ts => $NOW } ] if $sql =~ /from continent/;
		return [ { measures => '[{"steps":' . $steps_now . '}]' } ] if $sql =~ /measures from appointments/;
		if ($sql =~ /coalesce\(type/) {
			return [ {
				uuid => 'appt1', app => 'health', notes => 'Dentist',
				timestamp => $NOW + $delta_ms, status => '',
			} ];
		}
		return [];
	};

	my $run = sub {
		my $r = subs::the_jawn_utility_tick({ now => $NOW, force => 1 });
		return $r;
	};
	my $reset = sub {
		%store = ();
		$delta_ms = 600_000;
		$place_home = 1;
		$steps_now = 1200;
		$locked = 0;
		$muted = 0;
	};

	# An appointment in ten minutes earns its bubble, once.
	$reset->();
	$seed_prev->('home');
	my $first = $run->();
	ok($first->{'ok'}, 'the utility pass runs');
	like($first->{'notice'} // '', qr/^notice:appt:appt1:/, 'the appointment notice is picked');
	my $b = $bubble->();
	ok(ref $b eq 'HASH', 'the bubble row was written');
	is($b->{'kind'}, 'notice', 'the bubble kind is notice');
	is($b->{'text'}, 'Dentist starts in 10 minutes.', 'the bubble says what and when');
	is($b->{'until'}, $NOW + 600_000, 'the bubble expires at the appointment');
	my $second = $run->();
	is($second->{'notice'}, undef, 'the same appointment does not bubble twice');
	is($bubble->()->{'ts'}, $NOW, 'and the bubble row is untouched the second time');

	# Arriving home against the previous cache.
	$reset->();
	$seed_prev->('away');
	$delta_ms = 7_200_000;
	$run->();
	is($bubble->()->{'text'}, 'Welcome home.', 'a place change home bubbles');
	is($bubble->()->{'kind'}, 'notice', 'and is a notice');

	# The step milestone.
	$reset->();
	$seed_prev->('home');
	$delta_ms = 7_200_000;
	$steps_now = 5200;
	$run->();
	is($bubble->()->{'text'}, '5,200 steps today.', '5,000 steps earns its bubble');

	# Nothing noticed, nothing written.
	$reset->();
	$seed_prev->('home');
	$delta_ms = 7_200_000;
	$run->();
	ok(!defined $bubble->(), 'a quiet pass writes no bubble');

	# The house gates hold: locked and muted both stay silent.
	$reset->();
	$seed_prev->('home');
	$locked = 1;
	$run->();
	ok(!defined $bubble->(), 'a locked house notices nothing out loud');

	$reset->();
	$seed_prev->('home');
	$muted = 1;
	$run->();
	ok(!defined $bubble->(), 'a muted house notices nothing out loud');
}

# ------------------------------------------------------------- bubble expiry
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var sandbox = {
	document: {},
	$: function () { return { on: function () { return this; }, attr: function () { return ''; }, length: 0, find: function () { return this; } }; }
};
sandbox.window = sandbox;
vm.createContext(sandbox);
try {
	vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);
} catch (e) {
	console.log('the module did not evaluate: ' + e.message);
	process.exit(1);
}
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
var now = 1796859650000;
check(sandbox.thejawnBubbleFresh({ ts: now - 600000, until: now + 600000 }, now) === true, 'a notice before its expiry is fresh');
check(sandbox.thejawnBubbleFresh({ ts: now - 600000, until: now - 1 }, now) === false, 'a notice past its expiry is stale');
check(sandbox.thejawnBubbleFresh({ ts: now - 3600000 }, now) === true, 'an until-less bubble still lives a day');
check(sandbox.thejawnBubbleFresh({ ts: now - 90000000 }, now) === false, 'an until-less bubble still dies after a day');
if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$root/public/js/manager/thejawn_companion.js" 2>&1`;
	is($? >> 8, 0, 'bubble expiry is honoured') or diag($out);
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($companion, qr/until/, 'the module mentions bubble expiry');
}

done_testing();
