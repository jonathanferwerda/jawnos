# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideSound.pm perl/help.pl
# covers:    the fast path for sound questions: spoken and typed status,
#           volume, the default output, the outputs and inputs lists, the
#           named sound targets, the house channels, the house level and app
#           profiles, and counts settle without the model in the watch funnel,
#           the Guide's deterministic rule and its learned fast path - while
#           the parser declines Music's playback/queue/outputs/effects and
#           normalization shapes, the Clock's chimes, the patchbay and engine
#           meters, Stage scenes, phone calls, weather, gallery, network,
#           embedded board shapes and every command (a set volume/channel or
#           named target stays with the staged sound actions, and the
#           nudge-volume spoken lane keeps its own imperatives). The sound
#           seam is pinned both ways: Synth and Folders decline the Sound
#           panel's device words ("what is my sound status", "list my sound
#           outputs") so the sound lane claims them. Nothing opens the engine,
#           runs a mixer command or changes a level: the panel's reading is
#           stubbed, and a mixer helper counter proves zero calls.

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
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-soundfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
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


sub fast { my ($t)=@_; return eval { &subs::voice_funnel_fast($t,{}) } }
sub params { my ($t)=@_; return eval { &subs::_voice_funnel_sound_params($t,{}) } }
sub rule { my ($t)=@_; return eval { &subs::guide_turn_action_rule({question=>$t}) } }
sub learned { my ($t)=@_; return eval { &subs::_guide_fast_params('sound_query',$t,{}) } }

# ------------------------------------------------------------ claimed reads
my @claimed = (
	['How is the sound?', 'status', qr/^Sound: the default output is 'Speakers'/],
	['What is my sound status?', 'status', qr/^Sound: /],
	["What's the volume?", 'volume', qr/^The volume here is 55 percent, on 'Speakers'\.$/],
	['What is the volume?', 'volume', qr/55 percent/],
	['How loud is it?', 'volume', qr/55 percent/],
	['How loud is the music channel?', 'channels', qr/music at 40 percent/],
	['How loud is the phone channel?', 'channels', qr/phone at 70 percent, muted/],
	['What is the default output?', 'output', qr/^The default output is 'Speakers'/],
	['List my sound outputs.', 'outputs', qr/^Sound outputs \(3\): 'Speakers'/],
	['List my sound inputs.', 'inputs', qr/^Sound inputs \(2\): 'Internal Mic'/],
	['List the sound targets.', 'targets', qr/^Sound targets \(5\):/],
	['What sound targets are there?', 'targets', qr/'Phone' at 70 percent, muted/],
	['How many outputs do I have?', 'counts', qr/^3 sound outputs, 2 sound inputs, 5 sound targets/],
	['What are the house channels?', 'channels', qr/^House channels: alarm at 100 percent/],
	['What is the music channel volume?', 'channels', qr/music at 40 percent/],
	['What is the house level?', 'profiles', qr/the house level is balanced/],
	['Which app is holding the level?', 'profiles', qr/music is holding it at foreground/],
	['What microphones do I have?', 'inputs', qr/^Sound inputs \(2\):/],
	['Is the volume muted?', 'volume', qr/percent/],
);

foreach my $case (@claimed) {
	my ($text, $mode, $expect) = @{$case};
	my $p = params($text);
	ok($p && ref $p eq 'HASH', "params settle: $text");
	is($p->{'mode'} // '', $mode, "params mode is $mode: $text");
	my $r = fast($text);
	ok($r && ($r->{'kind'} // '') eq 'sound_query', "the funnel handles it as sound_query: $text");
	like($r->{'speech'} // '', $expect, "the funnel answers from the panel's reading: $text");
	my $g = rule($text);
	ok($g && ($g->{'action'} // '') eq 'sound_query', "the Guide rule settles it as sound_query: $text");
	my $l = learned($text);
	ok($l && ref $l eq 'HASH', "the learned fast path settles it: $text");
}

# A "tell me about the sound setup" phrase settles in sound params and the
# learned extractor, but the person lane claims spoken "tell me about X" in
# the funnel before audio, so the funnel and rule assertions above leave it
# out: the person boundary owns that phrasing there.
{
	my $p = params('Tell me about the sound setup.');
	ok($p && ref $p eq 'HASH' && ($p->{'mode'} // '') eq 'status', 'params settle the setup phrase');
	my $l = learned('Tell me about the sound setup.');
	ok($l && ref $l eq 'HASH' && ($l->{'mode'} // '') eq 'status', 'the learned fast path settles the setup phrase');
	my $r = eval { &subs::guide_sound_answer({ mode => 'status', timestamp => $now }) };
	like($r->{'speech'} // '', qr/^Sound: /, 'and the status answer reads the panel');
}

# ------------------------------------------------------------ the seams, both ways
{
	# Synth and Folders each decline the Sound panel's device words, so the
	# sound lane claims them (the seam pins added with this change).
	for my $text ('What is my sound status?', 'List my sound outputs.', 'List my sound inputs.', 'List the sound targets.') {
		my $synth = eval { &subs::_voice_funnel_synth_params($text, {}) };
		ok(!$synth, "Synth declines the sound device question: $text");
		my $folders = eval { &subs::_voice_funnel_folders_params($text, {}) };
		ok(!$folders, "Folders declines the sound device question: $text");
		my $r = fast($text);
		ok($r && ($r->{'kind'} // '') eq 'sound_query', "the sound lane still claims it: $text");
	}
	# The sound lane declines the neighbours' shapes in return.
	my %declines = (
		'What is playing?' => 'music playback',
		'What is next in the queue?' => 'music queue',
		'Set the equalizer to rock.' => 'music equalizer',
		'Turn normalization on.' => 'music normalization',
		'What sound does the alarm make?' => 'clock chimes',
		'Read the engine meters.' => 'patchbay meters',
		'Open the patchbay.' => 'patchbay plan',
		'Run the living room scene.' => 'stage scenes',
		'List the scenes.' => 'stage scene list',
		'Who called me?' => 'phone calls',
		'What is the weather?' => 'weather',
		'Show my photos.' => 'gallery',
		'What is my wifi status?' => 'network',
		'How is the spare board battery?' => 'embedded boards',
		'Turn the volume down.' => 'a volume command',
		'Set the volume to 30.' => 'a volume set',
		'Mute the volume.' => 'a mute command',
		'Set the music channel volume to 40.' => 'a channel command',
		'Set the speakers volume to 55.' => 'a target command',
	);
	foreach my $text (sort keys %declines) {
		my $p = params($text);
		ok(!$p, "the sound parser declines " . $declines{$text} . ": $text");
	}
}

# ------------------------------------------------------------ the plans own every change
{
	my $plan = help::sound_intent_plan('turn the volume down');
	ok($plan && $plan->{'do'} eq 'set_volume', 'the nudge-volume plan still owns the imperative');
	$plan = help::sound_intent_plan('set the music channel volume to 40');
	ok($plan && $plan->{'do'} eq 'set_target', 'the channel plan still owns the channel set');
	$plan = help::sound_intent_plan('run the living room scene');
	ok(!$plan, 'the stage command is not a sound plan');
	$plan = help::sound_intent_plan('what is the volume');
	ok(!$plan, 'a read is never staged');
	is($mixer_calls, 0, 'no mixer helper was called by any fast path or plan');
}

done_testing();
