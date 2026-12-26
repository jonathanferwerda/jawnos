# tests-for: lib/JawnOS/Domain/TheJawnGrounding.pm lib/JawnOS/Domain/TheJawnMood.pm lib/JawnOS/Domain/HealthInitiative.pm lib/JawnOS/Domain/Loader.pm perl/jobs.pl lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/manager_health_app.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm public/js/manager/thejawn_companion.js templates/manager.html.ep templates/apps/health.html.ep public/js/manager/health.js templates/apps/intelligence/guide.html.ep perl/help/topics_apps.pl docs/affect-roadmap.md
# covers:    Slice 8 of the personality roadmap: the utility job that keeps
#             the grounding cache warm (the_jawn_utility_tick on the slow
#             loop, prompts read the cache while fresh), the canned-speech
#             mood tint at the one app-action dispatch site, liked-of-rated
#             in the Health Guide monitor, the companion size choice, and
#             the speech bubble — the initiative tick's bubble row, its
#             read/ack routes, and the companion's poll and quick replies.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir tempfile);
use JSON::PP ();
use POSIX ();
use Time::Local qw(timegm);
use JawnOSTest;

my $root = JawnOSTest::root();
my $grounding = read_file("$root/lib/JawnOS/Domain/TheJawnGrounding.pm");
my $mood_pm   = read_file("$root/lib/JawnOS/Domain/TheJawnMood.pm");
my $loader    = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $jobs      = read_file("$root/perl/jobs.pl");
my $part29    = read_file("$root/lib/JawnOS/Manager/Part29.pm");
my $health_ctl = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
my $help_ctl  = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my $routes    = read_file("$root/lib/JawnOS/Routes/manager_help.pm");
my $companion = js_source('public/js/manager/thejawn_companion.js');
my $manager_ep = read_file("$root/templates/manager.html.ep");
my $health_ep = read_file("$root/templates/apps/intelligence/guide.html.ep");
my $health_js = read_file("$root/public/js/manager/guide.js");
my $topic     = read_file("$root/perl/help/topics_apps.pl");

# ------------------------------------------------------------------- shape
for my $sub (qw(the_jawn_speech_tint the_jawn_speech_tint_live)) {
	like($loader, qr/\b\Q$sub\E\b/, "$sub is registered in the domain loader");
}
for my $sub (qw(the_jawn_utility_tick the_jawn_grounding_slow_facts)) {
	like($loader, qr/\b\Q$sub\E\b/, "$sub is registered in the domain loader");
}
like($mood_pm, qr/^sub the_jawn_speech_tint\b/m, 'the tint is defined in TheJawnMood');
like($part29, qr/the_jawn_speech_tint_live\(\$speech\)/, 'the tint is applied once at app-action dispatch');
like($jobs, qr/name => 'thejawn utility'.*the_jawn_utility_tick/s, 'the utility job is on the slow loop');
like($grounding, qr/the_jawn_grounding_cached/, 'the wrapper reads the utility cache');
like($help_ctl, qr/^sub action_37723\b/m, 'the bubble read action exists');
like($help_ctl, qr/^sub action_37724\b/m, 'the bubble ack action exists');
like($routes, qr/37723[^\n]*\/manager\/thejawn\/bubble'/, 'the bubble read route is registered');
like($routes, qr/37724[^\n]*\/manager\/thejawn\/bubble\/ack'/, 'the bubble ack route is registered');
like($help_ctl, qr/health_initiative_ack/, 'bubble accept/dismiss are the learned verdicts');
like($help_ctl, qr/the_jawn_bubble_seen/, 'a seen bubble settles everywhere');
like($health_ctl, qr/\$s->\{'rated'\}\+\+/, 'the monitor counts rated turns');
like($health_ctl, qr/\$s->\{'liked'\}\+\+/, 'the monitor counts liked turns');
like($health_ep, qr/ui\('Liked'\)/, 'the monitor table heads the Liked column');
like($health_ep, qr/id="health_thejawn_size"/, 'the size select is in the Guide pill');
like($health_ctl, qr/op.*thejawn_companion_size|thejawn_companion_size.*op/s, 'the size op is handled');
like($health_ctl, qr/sub _health_thejawn_companion_size\b/, 'the size reader exists');
like($manager_ep, qr/data-size=/, 'the shell ships the chosen size');
like($manager_ep, qr/thejawn_bubble/, 'the shell ships the bubble');
like($health_js, qr/thejawn_companion_size/, 'the size select posts its op');
like($companion, qr/function thejawnCompanionSize\b/, 'the live size entry point exists');
like($companion, qr{/manager/thejawn/bubble}, 'the companion polls the bubble route');
like($companion, qr/thejawn_bubble_open/, 'the open icon is wired (slice 10 replaced Tell me more)');
like($companion, qr/thejawn_bubble_input/, 'the bubble input is wired (slice 10)');
like($companion, qr/thejawn_bubble_more/, 'More like this is wired');
like($companion, qr/thejawn_bubble_less/, 'Less often is wired');
like($companion, qr/closest\('\.thejawn_bubble'\)/, 'bubble presses never start a drag or open the associate');
like($topic, qr/Jawn size on the desktop/, 'the topic claims the size control');
like($topic, qr/liked of rated/, 'the topic explains the monitor column');
like($topic, qr/speech bubble/, 'the topic explains the bubble');

# ------------------------------------------------------------- speech tint
require "$root/lib/JawnOS/Domain/TheJawnMood.pm";

is(subs::the_jawn_speech_tint('Paused.', { mood => 'pleased', warmth => 0.7, seed => 0 }),
	'Paused. There we go.', 'a pleased mood tints a short statement');
is(subs::the_jawn_speech_tint('Paused', { mood => 'playful', humor => 0.5, seed => 1 }),
	'Paused. There — done.', 'a playful mood tints and punctuates');
is(subs::the_jawn_speech_tint('Volume is 40 percent.', { mood => 'playful', humor => 0.9, seed => 0 }),
	'Volume is 40 percent.', 'a factual line with a number is never tinted');
is(subs::the_jawn_speech_tint('Play it again?', { mood => 'playful', humor => 0.9, seed => 0 }),
	'Play it again?', 'a question is never tinted');
is(subs::the_jawn_speech_tint('Paused.', { mood => 'calm', warmth => 0.9, humor => 0.9, seed => 0 }),
	'Paused.', 'a calm mood leaves the canned line alone');
is(subs::the_jawn_speech_tint('Paused.', { mood => 'pleased', warmth => 0.2, seed => 0 }),
	'Paused.', 'pleased needs the warmth axis');
is(subs::the_jawn_speech_tint('Paused.', { mood => 'playful', humor => 0.1, seed => 0 }),
	'Paused.', 'playful needs the humor axis');
is(subs::the_jawn_speech_tint('Paused.', { mood => 'focused', warmth => 0.9, humor => 0.9, seed => 0 }),
	'Paused.', 'focused speech stays spare');
my $long = ('word ' x 40);
is(subs::the_jawn_speech_tint($long, { mood => 'pleased', warmth => 0.9, seed => 0 }), $long,
	'a long line is never tinted');
is(subs::the_jawn_speech_tint(undef, { mood => 'pleased', warmth => 0.9 }), undef,
	'undef passes through');

{
	no warnings 'redefine';
	local *subs::the_jawn_mood_read = sub { return { valence => 0.5, arousal => 0.4, updated => 0 } };
	local *subs::the_jawn_persona = sub { return { axes => { warmth => 0.8, humor => 0.2 } } };
	like(subs::the_jawn_speech_tint_live('Paused.'), qr/^Paused\. (There we go\.|Done and done\.)$/,
		'the live tint reads mood and axes');
	local *subs::the_jawn_mood_read = sub { return { valence => 0, arousal => 0.3, updated => 0 } };
	is(subs::the_jawn_speech_tint_live('Paused.'), 'Paused.', 'the live tint leaves a calm line alone');
}

# ------------------------------------------------------- utility + the cache
require "$root/lib/JawnOS/Domain/Loader.pm";
subs::preload($_) for qw(
	db_raw rightNow format_name voice_funnel_self_app
	clothesline_current_place guide_turn_recent appointment_private_now
	setting_grabber setting_setter
);
require "$root/lib/JawnOS/Domain/TheJawnGrounding.pm";

{
	no warnings 'redefine';
	my $now_ms = 1796859650000;
	my %store;
	my $top = 'music';
	my $grab = sub {
		my ($opts) = @_;
		return $store{ ($opts->{'app'} // '') . '|' . ($opts->{'setting'} // '') };
	};
	local *subs::setting_grabber = $grab;
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		$store{ ($opts->{'app'} // '') . '|' . ($opts->{'setting'} // '') } = $opts->{'value'};
		return 1;
	};
	local *subs::rightNow = sub { return $now_ms };
	local *subs::format_name = sub { return ucfirst($_[0] // '') };
	local *subs::voice_funnel_self_app = sub { return 'me' };
	local *subs::clothesline_current_place = sub { return { lat => 1, lon => 2, home => 1 } };
	local *subs::guide_turn_recent = sub {
		return [ map { { window_app => $top } } (1 .. 3) ];
	};
	local *subs::appointment_private_now = sub { return 0 };
	local *subs::db_raw = sub {
		my ($sql, @bind) = @_;
		return [ { ts => $now_ms } ] if $sql =~ /from continent/;
		return [ { measures => '[{"steps":1200}]' } ] if $sql =~ /measures from appointments/;
		return [ { app => 'email_test', notes => 'Email test', timestamp => $now_ms + 3600000, status => '' } ]
			if $sql =~ /coalesce\(type/;
		return [];
	};

	my $tick = subs::the_jawn_utility_tick({ now => $now_ms, force => 1 });
	ok($tick->{'ok'}, 'a forced utility pass runs') or diag($tick->{'skipped'} // '');
	ok(defined $store{'__president|the_jawn_grounding'}, 'the cache row is written');
	my $cached = JSON::PP::decode_json($store{'__president|the_jawn_grounding'});
	is($cached->{'facts'}{'top_app'}, 'Music', 'the cache carries the ledger top app');
	is($cached->{'ts'}, $now_ms, 'the cache carries its stamp');

	# Throttled: a second pass inside the window does no reads.
	$top = 'clock';
	my $again = subs::the_jawn_utility_tick({ now => $now_ms + 60000 });
	is($again->{'skipped'}, 'throttled', 'a second pass inside the window is throttled');

	# The prompt line reads the cache, not the (now different) live ledger.
	my $line = subs::the_jawn_grounding_words('principal');
	like($line, qr/mostly asked about Music this week/, 'a fresh cache feeds the line');
	unlike($line, qr/Clock/, 'the stale live reader is not consulted under a fresh cache');

	# A stale cache falls back to the live readers.
	$cached->{'ts'} = $now_ms - 7200_000;
	$store{'__president|the_jawn_grounding'} = JSON::PP::encode_json($cached);
	my $live = subs::the_jawn_grounding_words('principal');
	like($live, qr/mostly asked about Clock this week/, 'a stale cache falls back to live reads');
}

# ------------------------------------------------------------- the bubble
require "$root/lib/JawnOS/Domain/HealthInitiative.pm";
my $LOCK_DIR = tempdir(CLEANUP => 1);
my $NOW_TEN = timegm(0, 0, 10, 8, 11, 126) * 1000;
my $DAY = '2026-12-08';

sub house_utc {
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = 'UTC';
	POSIX::tzset();
	return sub {
		if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
		POSIX::tzset();
	};
}

{
	no warnings 'redefine';
	my %settings;
	my @said;
	my $hint = {};
	my $speaks = 1;
	my $key = sub { join("\x1f", $_[0] // '', $_[1] // '', $_[2] // '') };
	local *subs::rightNow = sub { $NOW_TEN };
	local *subs::runtime_dir = sub { $LOCK_DIR };
	local *subs::_hint_claim_settle = sub { };
	local *subs::machine_name = sub { 'TestMachine' };
	local *subs::day_key = sub { return POSIX::strftime('%Y-%m-%d', localtime(int($_[0] / 1000))) };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_adopt = sub { return house_utc() };
	local *subs::device_setter = sub { 'server' };
	local *subs::sound_muted_for = sub { 0 };
	local *subs::health_initiative_speaks_here = sub { $speaks };
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		return $settings{ $key->($opts->{'app'}, $opts->{'setting'}, $device) };
	};
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		$settings{ $key->($opts->{'app'}, $opts->{'setting'}, $device) } = $opts->{'value'};
		return {};
	};
	local *subs::health_initiative_hint = sub { return $hint };
	local *subs::say_it = sub { push @said, $_[0]; return };
	local *Manager::padlock_global_locked = sub { 0 };

	my $tick = \&subs::health_initiative_speak_tick;
	my $reset = sub {
		%settings = ();
		@said = ();
		$hint = {};
		$speaks = 1;
		$settings{ $key->('__president', 'the_jawn_initiative', 'all') } = 'on';
		$settings{ $key->('__president', 'the_jawn_agenda', 'all') } =
			JSON::PP::encode_json([ 'Have you had some water?', 'A short walk would do you good.' ]);
	};

	# Companion on for this machine, no speaker: the line bubbles and counts as
	# delivered.
	$reset->();
	$speaks = 0;
	$settings{ $key->('health', 'thejawn_companion', 'server') } = 'on';
	is($tick->($NOW_TEN), 1, 'a speakerless companion device still delivers');
	is(scalar @said, 0, 'and says nothing aloud');
	my $bubble = eval { JSON::PP::decode_json($settings{ $key->('__president', 'the_jawn_bubble', 'all') } // '') };
	ok(ref $bubble eq 'HASH', 'the bubble row was written');
	is($bubble->{'text'}, 'Have you had some water?', 'the bubble carries the agenda line');
	is($bubble->{'kind'}, 'agenda', 'the bubble names its kind');
	is($bubble->{'id'}, "$DAY:0", 'the bubble id is the day and slot');

	# A house-wide row from before the per-machine split still opens the turn.
	$reset->();
	$speaks = 0;
	$settings{ $key->('health', 'thejawn_companion', 'all') } = 'on';
	is($tick->($NOW_TEN), 1, 'a legacy house-wide companion row still delivers');

	# A per-machine off beats the legacy house-wide on.
	$reset->();
	$speaks = 0;
	$settings{ $key->('health', 'thejawn_companion', 'all') } = 'on';
	$settings{ $key->('health', 'thejawn_companion', 'server') } = 'off';
	is($tick->($NOW_TEN), 0, 'this machine off overrides the legacy house row');
	ok(!exists $settings{ $key->('__president', 'the_jawn_bubble', 'all') }, 'and writes no bubble');

	# Companion off and no speaker: nothing at all.
	$reset->();
	$speaks = 0;
	is($tick->($NOW_TEN), 0, 'no speaker and no companion -> silent');
	ok(!exists $settings{ $key->('__president', 'the_jawn_bubble', 'all') }, 'and no bubble was written');

	# The rest hint bubbles as rest, and is also spoken where it can be.
	$reset->();
	$settings{ $key->('health', 'initiative_voice', 'all') } = 'on';
	$hint = { ok => 1, app => 'health', day => $DAY, text => 'You have sounded flat today - want to log it?' };
	is($tick->($NOW_TEN), 1, 'the rest hint delivers');
	is(scalar @said, 1, 'and is spoken on a speaker machine');
	my $rest = eval { JSON::PP::decode_json($settings{ $key->('__president', 'the_jawn_bubble', 'all') } // '') };
	is($rest->{'kind'}, 'rest', 'the bubble kind is rest for the hint');
	is($rest->{'text'}, $hint->{'text'}, 'the bubble carries the hint words');
}

# ------------------------------------------------------------- size + bubble JS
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
function sizeEq(got, w, h, msg) { check(got && got.w === w && got.h === h, msg + ': got ' + JSON.stringify(got)); }
sizeEq(sandbox.thejawnCompanionSizePx('small'), 56, 67, 'small');
sizeEq(sandbox.thejawnCompanionSizePx('medium'), 72, 86, 'medium');
sizeEq(sandbox.thejawnCompanionSizePx('large'), 96, 115, 'large');
sizeEq(sandbox.thejawnCompanionSizePx('xl'), 128, 154, 'xl');
sizeEq(sandbox.thejawnCompanionSizePx('gigantic'), 192, 230, 'gigantic');
sizeEq(sandbox.thejawnCompanionSizePx('humungous'), 256, 307, 'humungous');
sizeEq(sandbox.thejawnCompanionSizePx('huge'), 72, 86, 'an unknown size falls back to medium');
sizeEq(sandbox.thejawnCompanionSizePx(undefined), 72, 86, 'no size falls back to medium');
sizeEq(sandbox.thejawnCompanionSizePx('small', true), 44, 53, 'a phone small is one step down');
sizeEq(sandbox.thejawnCompanionSizePx('medium', true), 56, 67, 'a phone medium is the old small');
sizeEq(sandbox.thejawnCompanionSizePx('large', true), 72, 86, 'a phone large is the old medium');
sizeEq(sandbox.thejawnCompanionSizePx('xl', true), 96, 115, 'a phone xl is the old large');
sizeEq(sandbox.thejawnCompanionSizePx('gigantic', true), 128, 154, 'a phone gigantic is the old xl');
sizeEq(sandbox.thejawnCompanionSizePx('humungous', true), 160, 192, 'a phone humungous is still huge');
sizeEq(sandbox.thejawnCompanionSizePx('huge', true), 56, 67, 'a phone unknown size falls back to its medium');
var now = 1796859650000;
check(sandbox.thejawnBubbleFresh({ ts: now - 3600000 }, now) === true, 'an hour-old bubble is fresh');
check(sandbox.thejawnBubbleFresh({ ts: now - 90000000 }, now) === false, 'a day-old bubble is stale');
check(sandbox.thejawnBubbleFresh({ ts: now + 3600000 }, now) === false, 'a future bubble is stale');
check(sandbox.thejawnBubbleFresh(null, now) === false, 'no bubble is not fresh');
check(sandbox.thejawnBubbleFresh({ ts: 'junk' }, now) === false, 'a junk stamp is not fresh');
if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$root/public/js/manager/thejawn_companion.js" 2>&1`;
	is($? >> 8, 0, 'size map and bubble freshness are correct') or diag($out);
	my $syn_out = `$node --check "$root/public/js/manager/thejawn_companion.js" 2>&1`;
	is($? >> 8, 0, 'node --check parses the companion') or diag($syn_out);
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($companion, qr/function thejawnCompanionSizePx\s*\(/, 'the module declares the size map');
	like($companion, qr/function thejawnBubbleFresh\s*\(/, 'the module declares bubble freshness');
}

# The Guide pill monitor reads the liked-of-rated counts from guide_turn rows.
{
	require "$root/lib/JawnOS/Controller/manager_health_app.pm";
	local *subs::guide_turn_recent = sub {
		return [
			{ surface => 'act', verdict => 1, outcome => 'confirmed', latency_ms => 100, model => 'm1' },
			{ surface => 'act', verdict => 0, outcome => 'failed', latency_ms => 300, model => 'm2' },
			{ surface => 'voice', outcome => 'verified', latency_ms => 50, model => 'm3' },
			{ surface => '', verdict => 1 },
		];
	};
	my $monitor = &Manager::_health_guide_monitor();
	is($monitor->{'turns'}, 4, 'the monitor counts every supplied guide_turn row');
	is($monitor->{'rated'}, 3, 'rated is every turn with a verdict');
	is($monitor->{'liked'}, 2, 'liked is the good verdicts');
	my %by_surface = map { $_->{'surface'} => $_ } @{$monitor->{'surfaces'} || []};
	is($by_surface{'act'}{'turns'}, 2, 'the monitor groups turns by surface');
	is($by_surface{'act'}{'rated'}, 2, 'and counts rated per surface');
	is($by_surface{'act'}{'liked'}, 1, 'and liked per surface');
	is($by_surface{'act'}{'ok'}, 1, 'landed counts the good verdict or confirmed outcome');
	is($by_surface{'act'}{'latency_ms'}, 200, 'latency is the surface mean');
	is($by_surface{'act'}{'model'}, 'm2', 'the newest model on the surface is kept');
	is($by_surface{'voice'}{'ok'}, 1, 'a verified outcome lands without a verdict');
	is($by_surface{'guide'}{'liked'}, 1, 'an unnamed surface falls back to guide');
}

done_testing();
