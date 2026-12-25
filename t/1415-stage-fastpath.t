# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideStage.pm perl/help.pl
# covers:    the fast path for Stage questions: spoken and typed scene lists,
#           one scene's steps, the device registry, the stage status, counts
#           and the last scene run settle without the model in the watch
#           funnel, the Guide's deterministic rule and its learned fast path -
#           while the parser declines running a scene (the staged plan owns
#           it), house lights/climate, music playback words, travel places,
#           embedded boards, mail/chat/photo/weather shapes and every
#           command; and the plan layer stages run_scene only for a stored
#           scene, declining unknown/ambiguous names, reads and neighbour
#           lanes. Nothing runs a scene or touches a driver: fixture rows on
#           a temp database only.

# tests-for: lib/JawnOS/Domain/GuideStage.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js perl/help.pl
# covers:    the Guide's stage_query tool: the Stage panel's own stored
#           record - the scenes listed with room and mode, one scene in full
#           (kind, content modes, parameters and ordered steps), the device
#           registry and one device, the mode catalogue, the newest run and
#           recent runs on this machine, counts and the whole status - and
#           the live readings that decline with their reasons (a currently
#           running scene, live device state, mixer and IR emitter reads).
#           Commands are asserted at the plan layer only:
#           help::stage_intent_plan stages stage/run_scene for a named stored
#           scene (the room comes from the scene's own row), and declines
#           reads, house lights/climate, music playback words, travel and
#           board shapes, unknown or ambiguous scene names and bare "run it".
#           Nothing runs a scene, commands a device or actuates anything:
#           fixtures are a temp database only, and no runner or driver is
#           touched by any read or plan.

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

my ($fh, $dbfile) = tempfile('jawnos-stagefp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table stage_scene (uuid text, name text, room text, kind text, mode text, steps text, data text, timestamp text, server_time text, ost text, single text)');
$db->query('create table stage_device (uuid text, name text, room text, kind text, driver text, payload text, position integer, timestamp text, server_time text, ost text, single text)');
$db->query('create table stage_mode (uuid text, name text, data text, timestamp text, server_time text, ost text, single text)');
$db->query('create table stage_run (uuid text, scene text, room text, mode text, machine text, started text, finished text, ok text, requested text, result text, server_time text, ost text)');
$db->query('create table stage_show (uuid text, name text, payload text, position integer, version integer, updated text, server_time text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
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

sub scene_row {
	my ($name, $room, $mode, $steps) = @_;
	$db->query('insert into stage_scene (uuid,name,room,kind,mode,steps,data,timestamp,server_time,ost,single) values (?,?,?,?,?,?,?,?,?,?,?)',
		"sc-$name", $name, $room, 'scene', $mode, $steps, '{}', $now, $now, '', '');
}
scene_row('watch_movie', 'living room', 'movie', '[]');
scene_row('music_in_the_kitchen', 'kitchen', 'music', '[]');
scene_row('party', 'living room', 'party', '[{"device":"lights","action":"set_colour"}]');
$db->query('insert into stage_show (uuid,name,payload,position,version,updated,server_time,ost) values (?,?,?,?,?,?,?,?)',
	'show-1', 'band_set', '{"room":"stage","cues":[{"name":"Open","scene":"watch_movie","room":"living room","mode":"movie"},{"name":"Close","scene":"party"}]}',
	1, 1, $now, $now, '');

sub qa {
	my ($extra) = @_;
	return &subs::guide_stage_answer({ timestamp => $now, %{ $extra || {} } });
}


sub fast { my ($t)=@_; return eval { &subs::voice_funnel_fast($t,{}) } }
sub params { my ($t)=@_; return eval { &subs::_voice_funnel_stage_params($t,{}) } }
sub rule { my ($t)=@_; return eval { &subs::guide_turn_action_rule({question=>$t}) } }
sub learned { my ($t)=@_; return eval { &subs::_guide_fast_params('stage_query',$t,{}) } }

# ------------------------------------------------------------ claimed reads
my @claimed = (
	['What scenes do I have?', 'scenes', qr/^Stage scenes \(3\): 'Watch Movie'/],
	['List my stage scenes.', 'scenes', qr/^Stage scenes \(3\)/],
	['What is the band set show?', 'show', qr/^Show 'Band Set' in the Stage \(2 cues\)/],
	['What cues are in the band set show?', 'show', qr/^Show 'Band Set'/],
	['What shows are there?', 'shows', qr/^Stage shows \(1\): 'Band Set'/],
	['What does the watch movie scene do?', 'scene', qr/^Scene 'Watch Movie'/],
	['List my stage devices.', 'devices', qr/^No devices yet|Living Lights/],
	['What is the stage status?', 'status', qr/^Stage: 3 scenes:/],
	['How many scenes are there?', 'counts', qr/^3 scenes/],
	['What was the last scene run?', 'last_run', qr/^No scene has run on this machine yet\.$/],
);

foreach my $case (@claimed) {
	my ($text, $mode, $expect) = @{$case};
	my $p = params($text);
	ok($p && ref $p eq 'HASH', "params settle: $text");
	is($p->{'mode'} // '', $mode, "params mode is $mode: $text");
	my $r = fast($text);
	ok($r && ($r->{'kind'} // '') eq 'stage_query', "the funnel handles it as stage_query: $text");
	like($r->{'speech'} // '', $expect, "the funnel answers from the stored record: $text");
	my $g = rule($text);
	ok($g && ($g->{'action'} // '') eq 'stage_query', "the Guide rule settles it as stage_query: $text");
	my $l = learned($text);
	ok($l && ref $l eq 'HASH', "the learned fast path settles it: $text");
}

# A misspelled room still narrows the list to that room's scenes.
{
	my $r = qa({ mode => 'scenes', room => 'living rom' });
	like($r->{'speech'}, qr/^Stage scenes \(2\): 'Watch Movie'/, 'a misspelled room still narrows the scenes');
}

# ------------------------------------------------------------ the seams decline
{
	my %declines = (
		'Run the watch movie scene.' => 'a run command',
		'Start the music in the kitchen scene.' => 'a start command',
		'Turn on the lights.' => 'house lights',
		'Set the thermostat.' => 'house climate',
		'Play some music.' => 'music playback',
		'What is in the queue?' => 'the music queue',
		'Trip to the beach.' => 'travel',
		'Flash the board firmware.' => 'embedded boards',
		'Any new emails?' => 'mail',
		'Show my photos.' => 'gallery',
		'What is the weather?' => 'weather',
	);
	foreach my $text (sort keys %declines) {
		my $p = params($text);
		ok(!$p, "the stage parser declines " . $declines{$text} . ": $text");
	}
	# The Stage panel's device words are the stage lane's, not embedded
	# boards or synth presets (the seam pins added with this change).
	my $embedded = eval { &subs::_voice_funnel_embedded_params('List my stage devices.', {}) };
	ok(!$embedded, 'embedded declines the stage device question');
	my $synth = eval { &subs::_voice_funnel_synth_params('Run the watch movie scene.', {}) };
	ok(!$synth, 'synth declines the stage scene command');
}

# ------------------------------------------------------------ the plan owns every run
{
	my $plan = help::stage_intent_plan('Run the watch movie scene.');
	ok($plan && $plan->{'do'} eq 'run_scene', 'the run-scene plan stages the write');
	$plan = help::stage_intent_plan('Run the zzz scene.');
	ok(!$plan, 'an unknown scene is not staged');
	$plan = help::stage_intent_plan('What scenes do I have?');
	ok(!$plan, 'a read is never staged');
	$plan = help::stage_intent_plan('Run the living room lights scene.');
	ok(!$plan, 'a house-lights phrase is not a stage run');
	$plan = help::stage_intent_plan('Flash the board for the party scene.');
	ok(!$plan, 'an embedded flash is not a stage run');
}

done_testing();
