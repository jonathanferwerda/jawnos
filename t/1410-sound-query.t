# tests-for: lib/JawnOS/Domain/GuideSound.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js perl/help.pl
# covers:    the Guide's sound_query tool: about a hundred and fifty questions
#           about the Sound panel's own reading on this machine - the whole
#           status (default output, default microphone, house level, the app
#           holding it, the house channels), the machine's volume or one named
#           target's or channel's, the default output, the outputs and inputs
#           listed and filtered, the named sound targets (exact, loose,
#           ambiguous, absent), the house channels, the house level and app
#           profiles, and counts - plus the neighbour modes that decline with
#           their reasons (engine meters, patchbay, Clock chimes, the music
#           queue/effects/playback). Commands are asserted at the plan layer
#           only: help::sound_intent_plan stages set_volume/set_target for a
#           house channel, a named target and this machine, and declines
#           reads, Stage/music/patchbay/chime shapes, default-output choosing
#           and mute. Nothing runs a mixer command, and the sources are
#           stubbed (sound_status, sound_targets, sound_channels and the
#           Silence level helpers) - no engine is opened and no level moves.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-soundq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my $now = ts(2026, 11, 7, 12, 0, 0);
local *subs::rightNow = sub { $now };
local *subs::appointment_private_now = sub { 0 };
local *subs::private_reachable_now = sub { 1 };
local *subs::private_revealed = sub { 1 };
local *Manager::help_app_visible = sub { 1 };

# The panel's own reading, stubbed. Nothing here opens the engine or a mixer.
my $mixer_calls = 0;
local *subs::sound_command = sub { $mixer_calls++; die 'the sound helper was called by a read' };
local *subs::sound_status = sub {
	return {
		ok => 1, backend => 'pipewire',
		output  => { name => 'Speakers', id => 'sink-1', volume => 55, muted => 0 },
		input   => { name => 'Internal Mic', id => 'src-1', volume => 80, muted => 0 },
		outputs => [
			{ name => 'Speakers', id => 'sink-1', volume => 55, muted => 0 },
			{ name => 'HDMI', id => 'sink-2', volume => 30, muted => 0 },
			{ name => 'Headphones', id => 'sink-3', volume => 20, muted => 0 },
		],
		inputs => [
			{ name => 'Internal Mic', id => 'src-1', volume => 80, muted => 0 },
			{ name => 'USB Mic', id => 'src-2', volume => 45, muted => 0 },
		],
	};
};
local *subs::sound_targets = sub {
	my ($args) = @_;
	return { ok => 0, supported => 0, error => 'device not reachable', targets => [] }
		if ref $args eq 'HASH' && ($args->{'device'} // '') eq 'far-away';
	return {
		ok => 1, supported => 1, backend => 'pipewire',
		targets => [
			{ label => 'Speakers', kind => 'sink', id => 'sink-1', volume => 55, default => 1, channel => 'master' },
			{ label => 'Music', kind => 'channel', channel => 'music', id => 'music', volume => 40 },
			{ app => 'phone', label => 'Phone', kind => 'app', volume => 70, muted => 1 },
			{ label => 'Studio Engine', kind => 'stream', id => 'stream-1', app => 'studio', volume => 60 },
			{ label => 'Podcast', kind => 'stream', id => 'stream-2', app => 'music', media => 'podcast', volume => 50 },
		],
	};
};
local *subs::sound_channels = sub {
	return {
		music => { volume => 40 },
		phone => { volume => 70, muted => 1 },
		alarm => { volume => 100 },
	};
};
local *subs::sound_house_level = sub { 'balanced' };
local *subs::sound_house_setting_level = sub { 'balanced' };
local *subs::sound_running_levels = sub { return { order => [ 'music' ], levels => { music => 'foreground' } } };
local *subs::sound_profiles_list = sub {
	return [
		{ app => 'music', level => 'loud', running => 1 },
		{ app => 'sound', level => 'quiet', running => 0 },
		{ app => 'clock', level => 'passive', running => 0 },
	];
};

sub qa {
	my ($args) = @_;
	return &subs::guide_sound_answer({ timestamp => $now, %{ $args || {} } });
}

# ------------------------------------------------------------ the status
{
	my $r = qa({ mode => 'status' });
	ok($r && $r->{'ok'}, 'the status answers');
	like($r->{'speech'}, qr/^Sound: the default output is 'Speakers' \(the default\) at 55 percent/,
		'the status names the default output and its volume');
	like($r->{'speech'}, qr/the default microphone is 'Internal Mic' \(the default\) at 80 percent/,
		'the status names the default microphone');
	like($r->{'speech'}, qr/the house level is balanced/, 'the status carries the house level');
	like($r->{'speech'}, qr/music is holding it at foreground/, 'the status names the app holding the level');
	like($r->{'speech'}, qr/house channels: alarm 100 percent, music 40 percent, phone 70 percent, muted/,
		'the status carries the house channels');
	$r = qa({ mode => 'summary' });
	like($r->{'speech'}, qr/^Sound: /, 'summary is an alias of status');
	$r = qa({ mode => 'overview' });
	like($r->{'speech'}, qr/^Sound: /, 'overview is an alias of status');
	$r = qa({ mode => 'setup' });
	like($r->{'speech'}, qr/^Sound: /, 'setup is an alias of status');
	$r = qa({});
	like($r->{'speech'}, qr/^Sound: /, 'an empty mode answers the status');
}

# ------------------------------------------------------------ the volume
{
	for my $alias (qw(volume level loudness how_loud)) {
		my $r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^The volume here is 55 percent, on 'Speakers'\.$/,
			"the volume answers through '$alias'");
	}
	my $r = qa({ mode => 'volume', name => 'music' });
	like($r->{'speech'}, qr/^The music channel is at 40 percent/, 'a named house channel reads its own level');
	$r = qa({ mode => 'volume', name => 'phone' });
	like($r->{'speech'}, qr/at 70 percent, muted/, 'a muted house channel says so');
	$r = qa({ mode => 'volume', name => 'alarm' });
	like($r->{'speech'}, qr/at 100 percent/, 'the alarm channel reads its level');
	$r = qa({ mode => 'volume', name => 'studio engine' });
	like($r->{'speech'}, qr/at 60 percent/, 'a named sound target reads its level');
	$r = qa({ mode => 'volume', name => 'podcst' });
	like($r->{'speech'}, qr/^The volume of 'Podcast' at 50 percent\.$/,
		'a misspelled target name still finds the one near target');
	$r = qa({ mode => 'volume', name => 'stuedio engne' });
	like($r->{'speech'}, qr/^The volume of 'Studio Engine' at 60 percent\.$/,
		'a two-word target tolerates a slip in each word');
	$r = qa({ mode => 'volume', name => 'zzz' });
	like($r->{'speech'}, qr/^No sound target on this machine matches zzz\.$/, 'an unknown name says so');
	$r = qa({ mode => 'volume', name => 'e' });
	like($r->{'speech'}, qr/matches more than one sound target, so I will not guess/i,
		'an ambiguous name is refused, never guessed');
	$r = qa({ mode => 'volume', name => 'phone', device => 'far-away' });
	like($r->{'speech'}, qr/^The phone channel is at 70 percent/, 'a house channel still settles on a named device');
	$r = qa({ mode => 'volume', name => 'speakers', device => 'far-away' });
	like($r->{'speech'}, qr/^I cannot read the volume of speakers here: device not reachable\.$/,
		'an unreachable device keeps its reason');
}

# ------------------------------------------------------------ output(s) and input(s)
{
	my $r = qa({ mode => 'output' });
	like($r->{'speech'}, qr/^The default output is 'Speakers' \(the default\)/, 'the output names the default');
	for my $alias (qw(default_output current_output current_target target)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/default output/, "the output answers through '$alias'");
	}
	$r = qa({ mode => 'outputs' });
	like($r->{'speech'}, qr/^Sound outputs \(3\): 'Speakers' \(the default\) at 55 percent; 'HDMI' at 30 percent; 'Headphones' at 20 percent\.$/,
		'the outputs list marks the default and bounds itself');
	$r = qa({ mode => 'outputs', count => 2 });
	like($r->{'speech'}, qr/'HDMI' at 30 percent; and 1 more\.$/, 'count bounds the outputs list');
	$r = qa({ mode => 'outputs', q => 'hdmi' });
	like($r->{'speech'}, qr/^Sound outputs \(1\): 'HDMI' at 30 percent\.$/, 'a filter word narrows the outputs');
	$r = qa({ mode => 'outputs', q => 'zzz' });
	like($r->{'speech'}, qr/^No sound output on this machine matches zzz\.$/, 'an unmatched filter says so');
	$r = qa({ mode => 'inputs' });
	like($r->{'speech'}, qr/^Sound inputs \(2\): 'Internal Mic' \(the default\) at 80 percent; 'USB Mic' at 45 percent\.$/,
		'the inputs list marks the default');
	$r = qa({ mode => 'inputs', q => 'usb' });
	like($r->{'speech'}, qr/^Sound inputs \(1\): 'USB Mic'/, 'a filter word narrows the inputs');
	$r = qa({ mode => 'inputs', q => 'zzz' });
	like($r->{'speech'}, qr/^No sound input on this machine matches zzz\.$/, 'an unmatched input filter says so');
	for my $alias (qw(devices speakers output_list)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Sound outputs \(3\)/, "the outputs answer through '$alias'");
	}
	for my $alias (qw(input microphones mics mic)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Sound inputs \(2\)/, "the inputs answer through '$alias'");
	}
}

# ------------------------------------------------------------ the targets
{
	my $r = qa({ mode => 'targets' });
	like($r->{'speech'}, qr/^Sound targets \(5\): 'Speakers' \(the default output\) at 55 percent/,
		'the targets list marks the default output');
	like($r->{'speech'}, qr/'Phone' at 70 percent, muted/, 'a muted app target says so');
	like($r->{'speech'}, qr/'Studio Engine' at 60 percent/, 'a stream target is listed');
	$r = qa({ mode => 'targets', count => 2 });
	like($r->{'speech'}, qr/; and 3 more\.$/, 'count bounds the target list and says how many more');
	$r = qa({ mode => 'targets', q => 'podcast' });
	like($r->{'speech'}, qr/^Sound targets \(1\): 'Podcast' at 50 percent/, 'a filter word narrows the targets');
	$r = qa({ mode => 'targets', q => 'zzz' });
	like($r->{'speech'}, qr/^No sound target on this machine matches zzz\.$/, 'an unmatched target filter says so');
	$r = qa({ mode => 'targets', device => 'far-away' });
	like($r->{'speech'}, qr/^I cannot list the sound targets here: device not reachable\.$/,
		'an unreachable device keeps its reason for the list');
	for my $alias (qw(stream_targets sound_targets)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Sound targets \(5\)/, "the targets answer through '$alias'");
	}
}

# ------------------------------------------------------------ channels, profiles, counts
{
	my $r = qa({ mode => 'channels' });
	like($r->{'speech'}, qr/^House channels: alarm at 100 percent; music at 40 percent; phone at 70 percent, muted\.$/,
		'the channels list the three house channels with their levels');
	for my $alias (qw(house_channels channel)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^House channels: /, "the channels answer through '$alias'");
	}
	$r = qa({ mode => 'channels', name => 'music' });
	like($r->{'speech'}, qr/^House channels: music at 40 percent\.$/, 'a named channel narrows the channels list');
	$r = qa({ mode => 'channels', name => 'zzz' });
	like($r->{'speech'}, qr/^No house channel matches zzz\.$/, 'an unmatched channel says so');
	$r = qa({ mode => 'profiles' });
	like($r->{'speech'}, qr/^Sound levels: the house level is balanced; music is holding it at foreground; app levels: music is loud \(running\); sound is quiet; clock is passive\.$/,
		'the profiles read the house level and the app profiles');
	$r = qa({ mode => 'profiles', count => 1 });
	like($r->{'speech'}, qr/app levels: music is loud \(running\); 2 more/, 'count bounds the profiles and says how many more');
	for my $alias (qw(house_level levels apps)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Sound levels: /, "the profiles answer through '$alias'");
	}
	$r = qa({ mode => 'counts' });
	like($r->{'speech'}, qr/^3 sound outputs, 2 sound inputs, 5 sound targets, and 3 house channels \(1 muted\); the default output is Speakers\.$/,
		'counts carry the four lists and the muted channels');
	$r = qa({ mode => 'count' });
	like($r->{'speech'}, qr/^3 sound outputs/, 'count is an alias of counts');
}

# ------------------------------------------------------------ neighbours decline with their reasons
{
	my %reason = (
		engine   => qr/do not read the audio engine's live meters/,
		patchbay => qr/do not read the patchbay plan/,
		plan     => qr/do not read the patchbay plan/,
		chime    => qr/Clock app's own sounds/,
		chimes   => qr/Clock app's own sounds/,
		queue    => qr/music queue is Music's own/,
		effects  => qr/Music and Studio own their effects racks/,
		effect   => qr/Music and Studio own their effects racks/,
		playback => qr/What is playing and Music's stream outputs are Music's own/,
		now_playing => qr/What is playing is Music's own/,
	);
	foreach my $mode (sort keys %reason) {
		my $r = qa({ mode => $mode });
		ok($r && !$r->{'ok'}, "the $mode mode declines");
		like($r->{'error'} // '', $reason{$mode}, "the $mode mode names why");
	}
	my $r = qa({ mode => 'zzz' });
	ok($r && !$r->{'ok'}, 'an unknown mode declines');
	like($r->{'error'} // '', qr/could not read that sound question/, 'an unknown mode says it could not read it');
}

# ------------------------------------------------------------ an empty reading invents nothing
{
	local *subs::sound_status = sub { return { ok => 0, backend => 'none', outputs => [], inputs => [] } };
	local *subs::sound_targets = sub { return { ok => 0, supported => 0, error => 'no targets', targets => [] } };
	local *subs::sound_channels = sub { return {} };
	local *subs::sound_house_level = sub { undef };
	local *subs::sound_house_setting_level = sub { undef };
	local *subs::sound_running_levels = sub { return {} };
	local *subs::sound_profiles_list = sub { return [] };
	my $r = qa({ mode => 'status' });
	like($r->{'speech'}, qr/no sound backend is showing/, 'no backend says so');
	$r = qa({ mode => 'volume' });
	like($r->{'speech'}, qr/^This machine has no sound output to read a volume from\.$/, 'no output has no volume');
	$r = qa({ mode => 'output' });
	like($r->{'speech'}, qr/^This machine has no default sound output showing\.$/, 'no output says so');
	$r = qa({ mode => 'outputs' });
	like($r->{'speech'}, qr/^This machine shows no sound outputs\.$/, 'no outputs says so');
	$r = qa({ mode => 'inputs' });
	like($r->{'speech'}, qr/^This machine shows no sound inputs\.$/, 'no inputs says so');
	$r = qa({ mode => 'targets' });
	like($r->{'speech'}, qr/^I cannot list the sound targets here: no targets\.$/, 'no targets keeps the reason');
	$r = qa({ mode => 'channels' });
	like($r->{'speech'}, qr/^No house channels are stored\.$/, 'no channels says so');
	$r = qa({ mode => 'profiles' });
	like($r->{'speech'}, qr/no app carries a sound profile of its own/, 'no profiles says so');
	$r = qa({ mode => 'counts' });
	like($r->{'speech'}, qr/^0 sound outputs, 0 sound inputs, 0 sound targets, and 0 house channels \(0 muted\)\.$/,
		'empty counts say zero and invent no default output');
}

# ------------------------------------------------------------ the declaration, route, controller and browser branch
{
	my $tools = read_file('perl/gb/guide_tools.jawncode');
	like($tools, qr/\(define-capability \(sound_query\)/, 'the jawncode source declares sound_query');
	my $fallback = read_file('perl/gb/03_engines_and_tools.pl');
	like($fallback, qr/name => 'sound_query'/, 'the fallback row declares sound_query');
	my $generated = read_file('perl/gb/guide_tools_generated.pl');
	like($generated, qr/'sound_query'/, 'the generated module carries sound_query');
	my $routes = read_file('lib/JawnOS/Routes/manager_help.pm');
	like($routes, qr{\[37750, 'get', '/manager/help/sound_query', 'action_37750'\]}, 'the route is 37750');
	my $controller = read_file('lib/JawnOS/Controller/manager_help.pm');
	like($controller, qr/sub action_37750/, 'the controller carries action_37750');
	like($controller, qr/sound_query/, 'the controller read-verb map names sound_query');
	my $js = read_file('public/js/manager/help.js');
	like($js, qr/sound_query/, 'the browser branch names sound_query');
	my $help = help_source();
	like($help, qr/sub sound_intent_plan/, 'the plan layer declares sound_intent_plan');
	my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
	like($part29, qr/sound_query/, 'the program read-route carries sound_query');
	my $ai = read_file('lib/JawnOS/Domain/Ai.pm');
	like($ai, qr/sound_query/, 'the voice read verbs carry sound_query');
}

# ------------------------------------------------------------ commands: staged plan layer only, never executed
{
	my $plan = help::sound_intent_plan('set the music channel volume to 40');
	ok($plan && $plan->{'action'} eq 'app' && $plan->{'app'} eq 'sound' && $plan->{'do'} eq 'set_target',
		'a house channel set stages sound set_target');
	is($plan->{'params'}{'channel'} // '', 'music', 'the channel plan names the channel');
	is($plan->{'params'}{'volume'} // '', '40', 'the channel plan carries the level');
	ok($plan->{'final'}, 'the channel plan is final');

	$plan = help::sound_intent_plan('turn the alarm channel up by 10');
	is($plan->{'params'}{'delta'} // '', '10', 'an up-by delta stages a positive delta');
	$plan = help::sound_intent_plan('make the phone channel quieter by 5');
	is($plan->{'params'}{'delta'} // '', '-5', 'a quieter-by delta stages a negative delta');
	$plan = help::sound_intent_plan('set the speakers volume to 55');
	ok($plan && $plan->{'do'} eq 'set_target', 'a named target set stages set_target');
	is($plan->{'params'}{'id'} // '', 'sink-1', 'the named target settles on its id');
	is($plan->{'params'}{'volume'} // '', '55', 'the named target carries the level');
	$plan = help::sound_intent_plan('set the podcast volume to 20');
	ok($plan && ($plan->{'params'}{'id'} // '') eq 'stream-2', 'a second named target settles on its id');
	$plan = help::sound_intent_plan('turn the volume down');
	ok($plan && $plan->{'do'} eq 'set_volume', 'a bare volume nudge stages set_volume');
	is($plan->{'params'}{'target'} // '', 'self', 'a bare volume nudge targets this machine');
	is($plan->{'params'}{'delta'} // '', '-10', 'a bare down stages minus ten');
	$plan = help::sound_intent_plan('set volume to 30');
	ok($plan && $plan->{'do'} eq 'set_volume', 'a bare volume set stages set_volume');
	is($plan->{'params'}{'volume'} // '', '30', 'a bare volume set carries the level');
	$plan = help::sound_intent_plan('turn the volume up by 15');
	is($plan->{'params'}{'delta'} // '', '15', 'an up-by nudge carries the step');

	# Range and neighbour declines: nothing settles, nothing is staged.
	for my $decline (
		'set the music channel volume to 150',
		'turn the volume down by 200',
		'run the stage scene',
		'start the stage scene',
		'list the scenes',
		'open the patchbay',
		'read the engine meters',
		'set the alarm chime',
		'change the alarm sound',
		'queue the next track',
		'set the equalizer',
		'mute the volume',
		'unmute the sound',
		'make the speakers the default output',
		'what is the volume',
		'how loud is the music channel',
		'set the zzz volume to 20',
		'set the e volume to 20',
		'play music',
	) {
		my $p = eval { help::sound_intent_plan($decline) };
		ok(!$p, "the plan declines: $decline");
	}

	# The staged sound actions are the registry's own; the plan never ran one.
	require './perl/gb/11_voice_actions_system.pl';
	my %declared = map { ($_->{'app'} // '') . '/' . ($_->{'do'} // '') => $_ } @gb::app_actions;
	ok($declared{'sound/set_volume'}, 'set_volume is a declared sound action');
	ok($declared{'sound/set_target'}, 'set_target is a declared sound action');
	is($declared{'sound/set_volume'}{'kind'} // '', 'write', 'set_volume is a write, so it needs confirmation');
	is($declared{'sound/set_target'}{'kind'} // '', 'write', 'set_target is a write, so it needs confirmation');
	is($mixer_calls, 0, 'no mixer helper was called by any read or plan');
}

sub read_file {
	my ($path) = @_;
	open my $fh2, '<:encoding(UTF-8)', "$FindBin::Bin/../$path" or die "$path: $!";
	local $/;
	my $text = <$fh2>;
	close $fh2;
	return $text;
}

done_testing();
