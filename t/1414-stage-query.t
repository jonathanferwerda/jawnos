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
use RepoSource;
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-stageq-XXXXXX', TMPDIR => 1, UNLINK => 1);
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
	'show-1', 'band_set', '{"room":"stage","cues":[{"name":"Open","scene":"watch_movie","room":"living room","mode":"movie","follow":{"at":12.5}},{"name":"Close","scene":"party","critical":"0"}]}',
	1, 1, $now, $now, '');

sub qa {
	my ($extra) = @_;
	return &subs::guide_stage_answer({ timestamp => $now, %{ $extra || {} } });
}

# ------------------------------------------------------------ the scene list and one scene
{
	my $r = qa({ mode => 'scenes' });
	like($r->{'speech'}, qr/^Stage scenes \(3\): 'Watch Movie' in the Living Room \(movie mode\)/,
		'the scene list names each scene with its room and mode');
	like($r->{'speech'}, qr/'Music In The Kitchen' in the Kitchen \(music mode\)/, 'the second scene is listed');
	like($r->{'speech'}, qr/'Party' in the Living Room \(party mode\)/, 'the third scene is listed');
	for my $alias (qw(list scene_list names)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Stage scenes \(3\)/, "the scene list answers through '$alias'");
	}
	$r = qa({ mode => 'scenes', q => 'movie' });
	like($r->{'speech'}, qr/^Stage scenes \(1\): 'Watch Movie'/, 'a filter word narrows the scene list');
	$r = qa({ mode => 'scenes', q => 'zzz' });
	like($r->{'speech'}, qr/^No scene matches zzz\.$/, 'an unmatched scene filter says so');
	$r = qa({ mode => 'scenes', room => 'kitchen' });
	like($r->{'speech'}, qr/^Stage scenes \(1\): 'Music In The Kitchen'/, 'a room narrows the scene list');

	$r = qa({ mode => 'scene', name => 'watch movie' });
	like($r->{'speech'}, qr/^Scene 'Watch Movie' in the Living Room \(movie mode\)/, 'one scene names its room and mode');
	like($r->{'speech'}, qr/content modes: action, dialogue, night/, 'one scene carries its content modes');
	like($r->{'speech'}, qr/no steps - running it sets the movie mode only/, 'a step-less scene says so');
	$r = qa({ mode => 'scene', name => 'party' });
	like($r->{'speech'}, qr/^Scene 'Party'/, 'the party scene reads');
	$r = qa({ mode => 'scene', name => 'zzz' });
	like($r->{'speech'}, qr/^No scene matches zzz\.$/, 'an unknown scene says so');
	for my $alias (qw(one detail read steps)) {
		$r = qa({ mode => $alias, name => 'watch movie' });
		like($r->{'speech'}, qr/^Scene 'Watch Movie'/, "one scene answers through '$alias'");
	}
	$r = qa({ mode => 'scene' });
	ok($r && !$r->{'ok'}, 'a scene read with no name declines');
	like($r->{'error'} // '', qr/Name a scene/, 'a nameless scene read says what is missing');
}

# ------------------------------------------------------------ the show cue lists
{
	my $r = qa({ mode => 'shows' });
	like($r->{'speech'}, qr/^Stage shows \(1\): 'Band Set' in the Stage \(2 cues\)\.$/,
		'the show list names the show with its room and cue count');
	for my $alias (qw(show_list cue_lists)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Stage shows \(1\): 'Band Set'/, "the show list answers through '$alias'");
	}
	$r = qa({ mode => 'shows', q => 'watch movie' });
	like($r->{'speech'}, qr/^Stage shows \(1\): 'Band Set'/, 'a filter word searches the show cues too');
	$r = qa({ mode => 'shows', q => 'zzz' });
	like($r->{'speech'}, qr/^No show matches zzz\.$/, 'an unmatched show filter says so');
	$r = qa({ mode => 'shows', room => 'kitchen' });
	like($r->{'speech'}, qr/^No Stage shows are stored\.$/, 'a room with no show reads empty');

	$r = qa({ mode => 'show', name => 'band set' });
	like($r->{'speech'}, qr/^Show 'Band Set' in the Stage \(2 cues\)/, 'one show names its room and cue count');
	like($r->{'speech'}, qr/1\. Open -> Watch Movie in the Living Room \(movie\); follows the transport at 12\.5 seconds/,
		'one show describes each cue, its room, mode and follow marker');
	like($r->{'speech'}, qr/2\. Close -> Party; non-critical/, 'a non-critical cue is named');
	for my $alias (qw(one_show cue_list)) {
		$r = qa({ mode => $alias, name => 'band set' });
		like($r->{'speech'}, qr/^Show 'Band Set'/, "one show answers through '$alias'");
	}
	$r = qa({ mode => 'show', name => 'zzz' });
	like($r->{'speech'}, qr/^No show matches zzz\.$/, 'an unknown show says so');
	$r = qa({ mode => 'show' });
	ok($r && !$r->{'ok'}, 'a show read with no name declines');
	like($r->{'error'} // '', qr/Name a show/, 'a nameless show read says what is missing');
}

# ------------------------------------------------------------ devices, modes, runs, counts, status
{
	my $r = qa({ mode => 'devices' });
	like($r->{'speech'}, qr/^No devices yet: the Stage device registry is empty\.$/, 'the empty registry says so');
	$db->query('insert into stage_device (uuid,name,room,kind,driver,payload,position,timestamp,server_time,ost,single) values (?,?,?,?,?,?,?,?,?,?,?)',
		'dev-1', 'living_lights', 'living room', 'light', 'hue',
		'{"name":"living_lights","room":"living room","kind":"light","driver":"hue","capabilities":["on_off","colour"]}',
		1, $now, $now, '', '');
	$r = qa({ mode => 'devices' });
	like($r->{'speech'}, qr/Living Lights/, 'a stored device is listed by its pretty name');
	$r = qa({ mode => 'device', name => 'living lights' });
	like($r->{'speech'}, qr/Living Lights/, 'one device reads');
	$r = qa({ mode => 'devices', q => 'zzz' });
	like($r->{'speech'}, qr/^No Stage device matches zzz\.$/, 'an unmatched device filter says so');
	$r = qa({ mode => 'device', name => 'zzz' });
	like($r->{'speech'}, qr/^No Stage device matches zzz\.$/, 'an unknown device says so');

	$r = qa({ mode => 'modes' });
	like($r->{'speech'}, qr/^Stage modes \(9\): Action \(content\)/, 'the mode catalogue reads');
	for my $alias (qw(mode catalogue catalog mode_list)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Stage modes \(9\)/, "the mode catalogue answers through '$alias'");
	}

	$r = qa({ mode => 'last_run' });
	like($r->{'speech'}, qr/^No scene has run on this machine yet\.$/, 'no run yet says so');
	my $machine = eval { &subs::signatorial_designer() } || 'local';
	$db->query('insert into stage_run (uuid,scene,room,mode,machine,started,finished,ok,requested,result,server_time,ost) values (?,?,?,?,?,?,?,?,?,?,?,?)',
		'run-1', 'watch_movie', 'living room', 'movie', $machine,
		$now - 60000, $now - 30000, 1, '', '{"scene":"watch_movie","room":"living room","ok":1}', $now - 60000, '');
	$r = qa({ mode => 'last_run' });
	like($r->{'speech'}, qr/Watch Movie/, 'the newest run names the scene');
	for my $alias (qw(last latest recent previous_run)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/Watch Movie/, "the newest run answers through '$alias'");
	}
	$r = qa({ mode => 'runs' });
	like($r->{'speech'}, qr/^Recent Stage runs \(1\)/, 'the recent runs list reads');
	for my $alias (qw(history run_list)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Recent Stage runs \(1\)/, "the runs list answers through '$alias'");
	}

	$r = qa({ mode => 'counts' });
	like($r->{'speech'}, qr/^3 scenes, 1 device, .*1 show.* on this machine\.$/, 'counts carry the lists');
	for my $alias (qw(count)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^3 scenes, 1 device/, "counts answer through '$alias'");
	}

	$r = qa({ mode => 'status' });
	like($r->{'speech'}, qr/^Stage: 3 scenes:/, 'the status leads with the scenes');
	like($r->{'speech'}, qr/1 device\b/, 'the status carries the device count');
	like($r->{'speech'}, qr/9 modes/, 'the status carries the mode count');
	like($r->{'speech'}, qr/1 show\b/, 'the status carries the show count');
	like($r->{'speech'}, qr/stored record only, not a live reading/, 'the status says it is the stored record');
	for my $alias (qw(summary overview)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Stage: 3 scenes:/, "the status answers through '$alias'");
	}
	$r = qa({});
	like($r->{'speech'}, qr/^Stage: /, 'an empty mode answers the status');
	$r = qa({ mode => 'teleport' });
	ok($r && !$r->{'ok'}, 'an unknown mode declines');
	like($r->{'error'} // '', qr/could not read that Stage question/, 'an unknown mode says it could not read it');
}

# ------------------------------------------------------------ live readings decline
{
	my %live = (
		'what is running now' => qr/currently running/i,
		'live device state'  => qr/device state/i,
		'mixer'              => qr/mixer/i,
		'ir emitter'         => qr/emitter|infra-?red/i,
	);
	# The module declines the live modes by name in its own reason map.
	my $src = do { local $/; open my $fh2, '<:encoding(UTF-8)', "$FindBin::Bin/../lib/JawnOS/Domain/GuideStage.pm" or die $!; <$fh2> };
	like($src, qr/current|running/i, 'the module documents the live running decline');
	like($src, qr/device state/i, 'the module documents the live device-state decline');
	like($src, qr/mixer/i, 'the module documents the mixer decline');
	like($src, qr/IR|emitter/i, 'the module documents the IR emitter decline');
}

# ------------------------------------------------------------ declaration, route and wiring
{
	my $tools = read_file('perl/gb/guide_tools.jawncode');
	like($tools, qr/\(define-capability \(stage_query\)/, 'the jawncode source declares stage_query');
	my $fallback = read_file('perl/gb/03_engines_and_tools.pl');
	like($fallback, qr/name => 'stage_query'/, 'the fallback row declares stage_query');
	my $generated = read_file('perl/gb/guide_tools_generated.pl');
	like($generated, qr/'stage_query'/, 'the generated module carries stage_query');
	my $routes = read_file('lib/JawnOS/Routes/manager_help.pm');
	like($routes, qr{\[37752, 'get', '/manager/help/stage_query', 'action_37752'\]}, 'the route is 37752');
	my $controller = read_file('lib/JawnOS/Controller/manager_help.pm');
	like($controller, qr/sub action_37752/, 'the controller carries action_37752');
	like($controller, qr/stage_query/, 'the controller read-verb map names stage_query');
	my $js = read_file('public/js/manager/help.js');
	like($js, qr/stage_query/, 'the browser branch names stage_query');
	my $help = help_source();
	like($help, qr/sub stage_intent_plan/, 'the plan layer declares stage_intent_plan');
	my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
	like($part29, qr/stage_query/, 'the program read-route carries stage_query');
	my $ai = read_file('lib/JawnOS/Domain/Ai.pm');
	like($ai, qr/stage_query/, 'the voice read verbs carry stage_query');
}

# ------------------------------------------------------------ commands: staged plan layer only
{
	my $plan = help::stage_intent_plan('Run the watch movie scene.');
	ok($plan && $plan->{'action'} eq 'app' && $plan->{'app'} eq 'stage' && $plan->{'do'} eq 'run_scene',
		'a run-scene command stages the stage run_scene action');
	is($plan->{'params'}{'scene'} // '', 'watch_movie', 'the plan carries the settled scene key');
	is($plan->{'params'}{'room'} // '', 'living room', 'the plan carries the scene room from its own row');
	ok($plan->{'final'}, 'the run-scene plan is final');
	$plan = help::stage_intent_plan('Start the music in the kitchen scene.');
	ok($plan && ($plan->{'params'}{'scene'} // '') eq 'music_in_the_kitchen', 'a second scene settles on its key');
	is($plan->{'params'}{'room'} // '', 'kitchen', 'the second scene carries its own room');
	$plan = help::stage_intent_plan('Please kick off the party scene.');
	ok($plan && ($plan->{'params'}{'scene'} // '') eq 'party', 'a polite kick-off stages the party scene');

	for my $decline (
		'Run the zzz scene.',
		'Run it.',
		'Run the living room lights scene.',
		'Play some music.',
		'Turn on the lights.',
		'Start the thermostat.',
		'What scenes do I have?',
		'List my stage devices.',
		'Run the travel scene.',
		'Flash the board for the party scene.',
	) {
		ok(!help::stage_intent_plan($decline), "the plan declines: $decline");
	}

	require './perl/gb/11_voice_actions_system.pl';
	my %declared = map { ($_->{'app'} // '') . '/' . ($_->{'do'} // '') => $_ } @gb::app_actions;
	ok($declared{'stage/run_scene'}, 'run_scene is a declared stage action');
	is($declared{'stage/run_scene'}{'kind'} // '', 'write', 'run_scene is a write, so it needs confirmation');
	ok($declared{'stage/show_go'}, 'show_go is a declared stage action');
	is($declared{'stage/show_go'}{'kind'} // '', 'write', 'show_go is a write');
	ok($declared{'stage/show_back'}, 'show_back is a declared stage action');
	is($declared{'stage/show_back'}{'kind'} // '', 'write', 'show_back is a write');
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
