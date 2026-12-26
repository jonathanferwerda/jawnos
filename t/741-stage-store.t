# tests-for: lib/JawnOS/Stage/Store.pm lib/JawnOS/Stage/Runner.pm lib/JawnOS/Controller/manager_stage.pm lib/JawnOS/Routes/manager_stage.pm templates/apps/stage.html.ep lib/JawnOS/Stage/Mode.pm
# covers:    The first Stage store and real runner: the three seeded scenes on
#            the settings collection, get/save with the house name spelling,
#            the compiled mode catalogue and a saved override, the newest-first
#            run collection capped at 20, a music scene through the structured
#            relay and its refusal, the mode/volume, delay, noop and unsupported
#            step vocabulary, the policy gate, the page listing stored scenes
#            and the last run, and the scenes/save routes.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;
use JawnOS::Stage::Store ();
use JawnOS::Stage::Runner ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name sound_house_level
	setting_grabber setting_setter rightNow signatorial_designer access_app_for_path
	db_query db_insert db_update db_delete random_string_creator tombstone_writer
);

# The store keys runs by the machine's signatorial. A fixed test identity keeps
# the run collection in the test's own row and off the sandbox identity path.
local *subs::signatorial_designer = sub { return 'stage-store-test-machine' };

require "$root/perl/help.pl";
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_stage.pm';

{
	package FakeStageStoreC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, json => undef, render => {} }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'};
		return $self;
	}
	sub render_to_string {
		my ($self, %args) = @_;
		$self->{'render'} = { %args };
		return '<div id="stage" app="stage"></div>';
	}
}
package main;

# ------------------------------------------------------- the seeded scene list
my $seeded = JawnOS::Stage::Store::stage_scene_list();
is(scalar @{ $seeded }, 3, 'an empty scene store returns the three seeded scenes');
my %seed = map { ($_->{'name'} // '') => $_ } @{ $seeded };
ok($seed{'watch_movie'}, 'watch_movie is seeded');
is($seed{'watch_movie'}{'room'}, 'living room', 'and belongs to the living room');
is($seed{'watch_movie'}{'mode'}, 'movie', 'with the movie mode');
ok($seed{'music_in_the_kitchen'}, 'the kitchen scene is seeded');
is($seed{'music_in_the_kitchen'}{'room'}, 'kitchen', 'and belongs to the kitchen');
is($seed{'music_in_the_kitchen'}{'mode'}, 'music', 'with the music mode');
is($seed{'music_in_the_kitchen'}{'steps'}[0]{'type'}, 'music', 'and a music step');
is($seed{'music_in_the_kitchen'}{'steps'}[0]{'query'}, '{music_query}',
	'fed by the runtime music query');
is($seed{'party'}{'mode'}, 'party', 'party has the party mode');
is(scalar @{ subs::db_query('select 1 from stage_scene')->hashes }, 0,
	'a read does not write the seed to the table');

# ----------------------------------------------------------- get and save
is(JawnOS::Stage::Store::stage_scene_get('watch_movie')->{'name'}, 'watch_movie',
	'a scene is found by its stored name');
is(JawnOS::Stage::Store::stage_scene_get('Watch Movie')->{'name'}, 'watch_movie',
	'and by the name a person reads');
is(JawnOS::Stage::Store::stage_scene_get('music in the kitchen', 'Kitchen')->{'name'},
	'music_in_the_kitchen', 'a room narrows the lookup in either spelling');
ok(!JawnOS::Stage::Store::stage_scene_get('no such scene'), 'an unknown scene is not found');

my $saved = JawnOS::Stage::Store::stage_scene_save({
	name  => 'Test Scene',
	room  => 'den',
	mode  => 'music',
	steps => [ { type => 'noop' } ],
});
ok($saved->{'ok'}, 'a scene saves');
is($saved->{'scene'}{'name'}, 'test_scene', 'the stored name is the house spelling');
is($saved->{'scene'}{'version'}, 1, 'the first save is version 1');
is(scalar @{ JawnOS::Stage::Store::stage_scene_list() }, 4,
	'the first save keeps the seed and adds the scene');
my $got = JawnOS::Stage::Store::stage_scene_get('test_scene');
is($got->{'room'}, 'den', 'the saved room is read back');
is($got->{'steps'}[0]{'type'}, 'noop', 'and the steps');

my $again = JawnOS::Stage::Store::stage_scene_save({
	name => 'test_scene', room => 'den', mode => 'music', steps => [],
});
is($again->{'scene'}{'version'}, 2, 'a second save increments the version');
is(scalar @{ JawnOS::Stage::Store::stage_scene_list() }, 4, 'and does not duplicate the name');

my $partial_base = JawnOS::Stage::Store::stage_scene_save({
	name => 'partial_probe', room => 'den', mode => 'movie',
	steps => [ { type => 'noop' } ],
});
ok($partial_base->{'ok'}, 'a scene with steps saves');
my $partial = JawnOS::Stage::Store::stage_scene_save({
	name => 'partial_probe', room => 'parlour',
});
is($partial->{'scene'}{'room'}, 'parlour', 'a partial save writes the field it names');
is($partial->{'scene'}{'steps'}[0]{'type'}, 'noop',
	'and keeps the steps it did not name');
is($partial->{'scene'}{'version'}, 2, 'with the version moving on');

my $scene_row = subs::db_query(
	'select name, version from stage_scene where name = ?', 'test_scene',
)->hashes->[0];
is($scene_row ? $scene_row->{'name'} : undef, 'test_scene',
	'the scene collection lives in the stage_scene table');
is($scene_row ? 0 + $scene_row->{'version'} : undef, 2,
	'and carries the version column');

# A save that names a version the stored row has left must not write. A save
# without a version keeps the old last-writer-wins behaviour.
my $stale_scene = JawnOS::Stage::Store::stage_scene_save({
	name => 'test_scene', version => 0, room => 'attic',
});
is($stale_scene->{'ok'}, 0, 'a scene save with a stale version is refused');
is($stale_scene->{'stale'}, 1, 'and marked stale');
like($stale_scene->{'error'}, qr/scene 'test_scene'/, 'naming the scene');
is($stale_scene->{'version'}, 2, 'and giving the current version');
is($stale_scene->{'scene'}{'room'}, 'den', 'with the current row');
is(JawnOS::Stage::Store::stage_scene_get('test_scene')->{'room'}, 'den',
	'and the refused save wrote nothing');

my $omitted_scene = JawnOS::Stage::Store::stage_scene_save({
	name => 'test_scene', room => 'attic',
});
ok($omitted_scene->{'ok'}, 'a scene save with no version still saves');
is($omitted_scene->{'scene'}{'version'}, 3, 'and moves the version on');
is($omitted_scene->{'scene'}{'room'}, 'attic', 'writing the field it names');

# ------------------------------------------------------------------- modes
my $modes = JawnOS::Stage::Store::stage_mode_list();
is(scalar @{ $modes }, 9, 'the empty mode store returns the compiled nine');
my %mode = map { ($_->{'name'} // '') => $_ } @{ $modes };
is($mode{'movie'}{'layer'}, 'room', 'movie keeps its compiled layer');
is($mode{'movie'}{'volume'}, 30, 'and its compiled base');

my $mode_saved = JawnOS::Stage::Store::stage_mode_save({ name => 'movie', volume => 42 });
ok($mode_saved->{'ok'}, 'a mode saves');
my $movie = JawnOS::Stage::Store::stage_mode_get('movie');
is($movie->{'volume'}, 42, 'the saved value is read back');
is($movie->{'layer'}, 'room', 'the compiled layer is kept when the save omits it');
is($movie->{'version'}, 1, 'the first mode save is version 1');

my $dinner = JawnOS::Stage::Store::stage_mode_save({
	name => 'dinner', layer => 'room', volume => 28,
});
ok($dinner->{'ok'}, 'a new mode saves');
is(JawnOS::Stage::Store::stage_mode_get('dinner')->{'volume'}, 28,
	'and is part of the catalogue');
is(scalar @{ JawnOS::Stage::Store::stage_mode_list() }, 10,
	'the catalogue carries the compiled nine plus the new mode');

my $stale_mode = JawnOS::Stage::Store::stage_mode_save({
	name => 'dinner', version => 0, volume => 99,
});
is($stale_mode->{'ok'}, 0, 'a mode save with a stale version is refused');
is($stale_mode->{'stale'}, 1, 'and marked stale');
like($stale_mode->{'error'}, qr/mode 'dinner'/, 'naming the mode');
is($stale_mode->{'version'}, 1, 'and giving the current version');
is($stale_mode->{'mode'}{'volume'}, 28, 'with the current row');
is(JawnOS::Stage::Store::stage_mode_get('dinner')->{'volume'}, 28,
	'and the refused save wrote nothing');

my $omitted_mode = JawnOS::Stage::Store::stage_mode_save({
	name => 'dinner', volume => 30,
});
ok($omitted_mode->{'ok'}, 'a mode save with no version still saves');
is($omitted_mode->{'mode'}{'version'}, 2, 'and moves the version on');
is($omitted_mode->{'mode'}{'volume'}, 30, 'writing the field it names');

# ------------------------------------------------------------- run collection
for my $i (1 .. 22) {
	JawnOS::Stage::Store::stage_run_save({
		scene => "run_$i", ok => 1, started => $i, finished => $i,
	});
}
my $runs = JawnOS::Stage::Store::stage_run_list();
is(scalar @{ $runs }, 20, 'the run collection is capped at 20');
is($runs->[0]{'scene'}, 'run_22', 'and reads newest first');
ok(!(grep { ($_->{'scene'} // '') eq 'run_1' } @{ $runs }), 'the oldest run fell off');

# ------------------------------------------------------------------- runner
# Facts now reads the Silence setting, the clock's ring file and the padlock
# table. Pin the first two quiet for this section so a test never depends on the
# host; the padlock read is an empty security row in the sandbox database.
local *subs::silence_active = sub { return 0 };
local *subs::clock_rings_read = sub { return {} };
local *Manager::padlock_global_locked = sub { return 0 };

# A no-op scene resolves the mode and records the run.
{
	local *subs::sound_house_level = sub { return 'sound' };
	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageStoreC->new(), 'watch_movie', { room => 'living room', mode => 'movie' },
	);
	ok($run->{'ok'}, 'a no-op scene runs');
	is($run->{'scene'}, 'watch_movie', 'the scene is named');
	is($run->{'room'}, 'living room', 'the room is named');
	is($run->{'mode'}{'volume'}, 42, 'the stored movie override now answers');
	is_deeply($run->{'steps'}, [], 'with no steps');
	is($run->{'run_saved'}, 1, 'the run is written');
	ok(ref $run->{'resolved'} eq 'HASH', 'the run carries a resolved view');
	is($run->{'resolved'}{'volume'}, 42, 'with the effective volume');
	is_deeply($run->{'resolved'}{'steps'}, [], 'and its resolved step list');
	is($run->{'resolved'}{'values'}{'volume'}, 42, 'and the values a driver would apply');
	my $record = JawnOS::Stage::Store::stage_run_list()->[0];
	is($record->{'scene'}, 'watch_movie', 'the newest run is the scene');
	is($record->{'ok'}, 1, 'and records its success');
	is($record->{'resolved'}{'volume'}, 42, 'the saved record keeps the resolved volume');
	ok(defined $record->{'started'} && defined $record->{'finished'},
		'with its start and finish');
	cmp_ok($record->{'started'}, '<=', $record->{'finished'}, 'in the right order');
}

# The late-night context still caps the resolved values.
{
	local *subs::sound_house_level = sub { return 'sound' };
	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageStoreC->new(), 'watch_movie',
		{ mode => 'movie', requested => 'action', late_night => 1 },
	);
	is($run->{'mode'}{'volume'}, 25, 'the night cap holds action audio at 25');
	is($run->{'mode'}{'values'}{'bass'}, 2, 'the action bass survives the cap');
}

# A music scene uses the structured relay and carries its speech.
{
	local *subs::sound_house_level = sub { return 'sound' };
	my @calls;
	my $local_search = 0;
	local *Manager::remote_command_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { action => $action, opts => $opts };
		return {
			ok => 1, speech => 'now playing Elliott Smith on the kitchen machine',
			machine => 'kitchen', path => '/music/play_search', title => 'Elliott Smith',
		};
	};
	local *Manager::help_music_file = sub { $local_search++; return {}; };

	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageStoreC->new(), 'music_in_the_kitchen',
		{ room => 'kitchen', music_query => 'Elliott Smith', machine => 'kitchen' },
	);
	ok($run->{'ok'}, 'the music scene runs');
	is(scalar @calls, 1, 'one relay is sent');
	is($calls[0]{'action'}{'action'}, 'play_music', 'it is the named play');
	is($calls[0]{'action'}{'query'}, 'Elliott Smith', 'with the runtime query');
	is($calls[0]{'action'}{'machine'}, 'kitchen', 'and the runtime machine');
	ok($calls[0]{'opts'}{'structured'}, 'asking for the structured result');
	is($run->{'steps'}[0]{'type'}, 'music', 'the step is the music step');
	is($run->{'steps'}[0]{'ok'}, 1, 'the music step succeeds');
	is($run->{'music'}{'ok'}, 1, 'the music result is ok');
	is($run->{'music'}{'speech'}, 'now playing Elliott Smith on the kitchen machine',
		'and its speech is carried');
	is($local_search, 0, 'nothing searches this machine');
	is(JawnOS::Stage::Store::stage_run_list()->[0]{'scene'}, 'music_in_the_kitchen',
		'the music run is recorded');
}

# A refusal fails the music step and the run.
{
	local *subs::sound_house_level = sub { return 'sound' };
	local *Manager::remote_command_execute = sub {
		return {
			ok => 0,
			error => 'I could not find a reachable machine called "kitchen".',
			speech => 'I could not find a reachable machine called "kitchen".',
		};
	};
	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageStoreC->new(), 'music_in_the_kitchen',
		{ room => 'kitchen', music_query => 'Elliott Smith', machine => 'kitchen' },
	);
	is($run->{'ok'}, 0, 'a refused relay fails the run');
	is($run->{'steps'}[0]{'ok'}, 0, 'and the step');
	is($run->{'music'}{'ok'}, 0, 'the music result is not ok');
	like($run->{'music'}{'speech'}, qr/reachable machine/, 'and carries the reason');
	is(JawnOS::Stage::Store::stage_run_list()->[0]{'ok'}, 0, 'the failed run is recorded');
}

# A local play path has no structured result; its one known miss is not a success.
{
	local *subs::sound_house_level = sub { return 'sound' };
	local *Manager::remote_command_execute = sub {
		return 'found nothing to play for "Elliott Smith"';
	};
	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageStoreC->new(), 'music_in_the_kitchen',
		{ music_query => 'Elliott Smith' },
	);
	is($run->{'ok'}, 0, 'a local play miss fails the run');
	is($run->{'steps'}[0]{'ok'}, 0, 'and the music step');
	like($run->{'music'}{'speech'}, qr/found nothing/, 'with the reason it gives');
}

# A blocked house skips the music instead of playing it.
{
	local *subs::sound_house_level = sub { return 'mute' };
	my $called = 0;
	local *Manager::remote_command_execute = sub { $called++; return { ok => 1 }; };
	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageStoreC->new(), 'music_in_the_kitchen',
		{ music_query => 'Elliott Smith', machine => 'kitchen' },
	);
	is($called, 0, 'the policy gate keeps the relay off');
	ok($run->{'mode'}{'blocked'}, 'the resolver reports the block');
	ok($run->{'ok'}, 'a blocked run is still a resolved answer');
	is($run->{'steps'}[0]{'skipped'}, 1, 'the music step is skipped');
	is($run->{'steps'}[0]{'applied'}, 0, 'and applies nothing');
	like($run->{'steps'}[0]{'speech'}, qr/blocking sound/, 'and says why');
}

# The mode/volume, delay and noop step vocabulary.
{
	local *subs::sound_house_level = sub { return 'sound' };
	JawnOS::Stage::Store::stage_scene_save({
		name  => 'step_probe',
		room  => 'den',
		mode  => 'movie',
		steps => [
			{ type => 'mode' },
			{ type => 'volume' },
			{ type => 'delay', ms => 0 },
			{ type => 'noop' },
		],
	});
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), 'step_probe', {});
	ok($run->{'ok'}, 'the step scene runs');
	is(scalar @{ $run->{'steps'} }, 4, 'all four steps are reported');
	is($run->{'steps'}[0]{'type'}, 'mode', 'the mode step is first');
	is($run->{'steps'}[0]{'applied'}, 0, 'with no driver to apply it');
	is($run->{'steps'}[0]{'skipped'}, 1, 'so it is honestly skipped');
	is($run->{'steps'}[0]{'values'}{'volume'}, 42, 'and carries the resolved values');
	is($run->{'steps'}[1]{'type'}, 'volume', 'the volume step is second');
	is($run->{'steps'}[1]{'volume'}, 42, 'and carries the resolved volume');
	is($run->{'resolved'}{'steps'}[0]{'type'}, 'mode', 'the run lists the resolved mode step');
	is($run->{'resolved'}{'steps'}[0]{'volume'}, 42, 'with its resolved volume');
	ok(ref $run->{'resolved'}{'steps'}[0]{'reasons'} eq 'ARRAY', 'and the reasons');
	ok(ref $run->{'resolved'}{'steps'}[0]{'trace'} eq 'ARRAY', 'and the trace');
	is($run->{'steps'}[2]{'type'}, 'delay', 'a delay is accepted');
	is($run->{'steps'}[2]{'waited'}, 0, 'and a zero delay does not wait');
	is($run->{'steps'}[3]{'type'}, 'noop', 'a noop is ok');
	is($run->{'steps'}[3]{'ok'}, 1, 'without a device change');
}

# Anything else is unsupported, and the run fails with the type named.
{
	local *subs::sound_house_level = sub { return 'sound' };
	JawnOS::Stage::Store::stage_scene_save({
		name  => 'light_probe',
		room  => 'den',
		mode  => 'movie',
		steps => [ { type => 'light', look => 'movie' } ],
	});
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), 'light_probe', {});
	is($run->{'ok'}, 0, 'an unsupported step fails the run');
	is($run->{'steps'}[0]{'unsupported'}, 1, 'the step is marked unsupported');
	is($run->{'steps'}[0]{'type'}, 'light', 'with the type named');
	like($run->{'steps'}[0]{'error'}, qr/unsupported step type 'light'/, 'in the error');
}

# A missing scene is refused without writing a run.
{
	my $before = scalar @{ JawnOS::Stage::Store::stage_run_list() };
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), 'no_such_scene', {});
	is($run->{'ok'}, 0, 'a missing scene is refused');
	like($run->{'error'}, qr/no scene named 'no_such_scene'/, 'and names the scene');
	is_deeply($run->{'steps'}, [], 'with no steps');
	is(scalar @{ JawnOS::Stage::Store::stage_run_list() }, $before,
		'and writes no run record');
}

# ------------------------------------------------------- All off and room cards (203)
{
	require JawnOS::Stage::Devices;
	JawnOS::Stage::Devices::stage_device_save({
		name => 'Off Screen', room => 'den', kind => 'tv', driver => 'ir',
		capabilities => [ 'power' ],
	});
	JawnOS::Stage::Devices::stage_device_save({
		name => 'Off Amp', room => 'den', kind => 'receiver', driver => 'ir',
		capabilities => [ 'state' ],
	});
	my $all_off = JawnOS::Stage::Store::stage_scene_get('all_off');
	ok(ref $all_off eq 'HASH', 'the built-in All off scene is offered');
	is($all_off->{'name'}, 'all_off', 'under the all_off name');
	is(scalar @{ $all_off->{'steps'} }, 2, 'with one step per known device');
	is($all_off->{'steps'}[0]{'device'}, 'off_screen', 'naming the first device');
	is($all_off->{'steps'}[0]{'set'}{'power'}, 'off', 'turning its declared power capability off');
	is($all_off->{'steps'}[1]{'set'}{'state'}, 'off', 'and the next device its declared state');
	local *subs::sound_house_level = sub { return 'sound' };
	require JawnOS::Stage::Driver;
	local *JawnOS::Stage::Driver::stage_apply_step = sub {
		return { type => 'device', ok => 1, applied => 1, skipped => 0, speech => 'turned off' };
	};
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), 'all_off', {});
	ok($run->{'ok'}, 'the All off scene runs through the runner');
	is($run->{'scene'}, 'all_off', 'as the generated scene');
	is(scalar @{ $run->{'steps'} }, 2, 'running every device step');

	JawnOS::Stage::Store::stage_room_save({
		name => 'Den', default_scene => 'watch_movie', audio_zone => 'den',
	});
	require JawnOS::Stage::Decks;
	local *JawnOS::Stage::Decks::stage_deck_read = sub {
		return {
			ok    => 1,
			audio => { transport => { playing => 1, state => 'playing', title => 'Den Song', artist => 'House Band' } },
		};
	};
	my $home = JawnOS::Stage::Store::stage_room_home();
	ok($home->{'ok'}, 'the room home cards read');
	my ($den) = grep { ($_->{'name'} // '') eq 'den' } @{ $home->{'cards'} };
	ok($den, 'one card per stored room');
	is($den->{'now_playing'}{'title'}, 'Den Song', 'with the house now-playing title');
	is($den->{'audio_zone'}, 'den', 'and the room audio zone');
}

# -------------------------------------------------- read-back skips correct steps (204)
{
	require JawnOS::Stage::Devices;
	require JawnOS::Stage::Driver;
	JawnOS::Stage::Devices::stage_device_save({
		name => 'Two Way Receiver', room => 'den', kind => 'receiver', driver => 'network',
		protocol => 'denon', address => 'denon.test',
		capabilities => [ 'power', 'input', 'volume' ],
	});
	JawnOS::Stage::Store::stage_scene_save({
		name => 'receiver_recall', room => 'den', mode => 'movie',
		steps => [ { type => 'device', device => 'Two Way Receiver', set => { power => 'on', input => 'tv' } } ],
	});
	local *subs::sound_house_level = sub { return 'sound' };
	local *JawnOS::Stage::Driver::_denon_read = sub {
		return { ok => 1, state => { power => 'on', input => 'TV', volume => 35, mute => 'off' } };
	};
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), 'receiver_recall', {});
	my $step = $run->{'steps'}[0];
	is($step->{'skipped'}, 1, 'a step whose receiver state already matches is skipped');
	is($step->{'applied'}, 0, 'and applies nothing');
	like($step->{'reason'}, qr/already at/, 'reporting the already-correct reason');
	is($step->{'state'}{'input'}, 'TV', 'with the read-back state recorded');

	local *JawnOS::Stage::Driver::_denon_read = sub {
		return { ok => 1, state => { power => 'standby', input => 'TV', volume => 35, mute => 'off' } };
	};
	my $called = 0;
	local *JawnOS::Stage::Driver::stage_apply_step = sub {
		$called++;
		return { type => 'device', ok => 1, applied => 1, skipped => 0, device => 'two_way_receiver', speech => 'applied' };
	};
	my $run2 = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), 'receiver_recall', {});
	is($called, 1, 'a mismatched receiver state still reaches the driver');
	is($run2->{'steps'}[0]{'skipped'}, 0, 'and is recorded as applied');
}

# -------------------------------------------------- scheduled scenes through Clock (205)
{
	local *subs::sound_house_level = sub { return 'sound' };
	JawnOS::Stage::Store::stage_scene_save({
		name => 'clock_scene', room => 'den', mode => 'movie', steps => [],
	});
	my $sched = JawnOS::Stage::Runner::stage_scene_schedule({
		scene => 'clock_scene', room => 'den', at => 1000, mode => 'movie',
	});
	ok($sched->{'ok'}, 'a scene schedules a Clock time');
	my $list = JawnOS::Stage::Runner::stage_scene_schedules();
	is(scalar @{ $list }, 1, 'the schedule list carries it');
	is(JawnOS::Stage::Runner::stage_schedule_next_time(), 1000, 'the next schedule time is reported');
	my $ran = JawnOS::Stage::Runner::stage_schedule_tick(2000);
	is(scalar @{ $ran }, 1, 'the schedule fires when its time is due');
	ok($ran->[0]{'result'}{'ok'}, 'and the scene runs');
	my $newest = JawnOS::Stage::Store::stage_run_list()->[0];
	is($newest->{'scene'}, 'clock_scene', 'the firing writes a stage_run');
	is($newest->{'resolved'}{'volume'}, 42, 'with its effective level');
	ok(ref $newest->{'resolved'}{'reasons'} eq 'ARRAY' && @{ $newest->{'resolved'}{'reasons'} },
		'and its reasons');
	is(scalar @{ JawnOS::Stage::Runner::stage_scene_schedules() }, 0,
		'a fired one-shot schedule leaves the list');
	my $alarm = read_file("$root/perl/Alarm.pl");
	like($alarm, qr/stage_schedule_tick/, 'Clock asks the runner for due scenes');
	like($alarm, qr/stage_schedule_next_time/, 'and wakes for the next scheduled scene');
}

# --------------------------------------------------------- the page and routes
# Save a distinctive scene and run it, then ask the page for its list and note.
{
	local *subs::sound_house_level = sub { return 'sound' };
	JawnOS::Stage::Store::stage_scene_save({
		name => 'page_probe', room => 'study', mode => 'movie', steps => [],
	});
	JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), 'page_probe', {});
}
{
	local *subs::ui = sub { return $_[0] };
	local *Manager::window_maker = sub {
		return { app => $_[0]{'app'}, contents => $_[0]{'contents'} };
	};
	my $c = FakeStageStoreC->new({ timestamp => 123456, user_agent => 'test-agent' });
	Manager::action_53100($c);
	is($c->{'render'}{'template'}, 'apps/stage', 'the page renders the stage template');
	ok((grep { ($_->{'name'} // '') eq 'page_probe' } @{ $c->{'render'}{'scenes'} || [] }),
		'the page lists the stored scene');
	like($c->{'render'}{'note'}, qr/Last run:/, 'the note names the last run');
	like($c->{'render'}{'note'}, qr/Page Probe/, 'and the scene that ran');
	is($c->{'json'}{'window'}{'app'}, 'stage', 'the page answers as a Stage window');
}

my %route;
foreach my $row ( @{ JawnOS::Routes->table } ) {
	$route{ lc($row->[1]) . ' ' . $row->[2] } = [ $row->[0], $row->[3], $row->[4] ];
}
my $scenes_route = $route{'get /manager/stage/scenes'};
ok($scenes_route, 'GET /manager/stage/scenes is registered');
is($scenes_route ? $scenes_route->[0] : undef, 53102, 'as route 53102');
is($scenes_route ? $scenes_route->[1] : undef, 'action_53102', 'with its action');
my $scene_route = $route{'post /manager/stage/scene'};
ok($scene_route, 'POST /manager/stage/scene is registered');
is($scene_route ? $scene_route->[0] : undef, 53103, 'as route 53103');
is($scene_route ? $scene_route->[1] : undef, 'action_53103', 'with its action');
is(subs::access_app_for_path('/manager/stage/scenes'), 'stage',
	'the scene list is the stage permission');
is(subs::access_app_for_path('/manager/stage/scene'), 'stage',
	'the scene save is the stage permission');

{
	my $read = FakeStageStoreC->new();
	Manager::action_53102($read);
	is($read->{'json'}{'ok'}, 1, 'the scene list answers ok');
	ok(ref $read->{'json'}{'scenes'} eq 'ARRAY' && @{ $read->{'json'}{'scenes'} },
		'with the scenes');
	ok(ref $read->{'json'}{'modes'} eq 'ARRAY' && @{ $read->{'json'}{'modes'} },
		'and the modes');
	ok(ref $read->{'json'}{'runs'} eq 'ARRAY', 'and the runs');
}

{
	my $save = FakeStageStoreC->new({
		scene => '{"name":"route_probe","room":"hall","mode":"music","steps":[{"type":"noop"}]}',
	});
	Manager::action_53103($save);
	is($save->{'json'}{'ok'}, 1, 'the scene save route saves');
	is($save->{'json'}{'scene'}{'name'}, 'route_probe', 'and names the scene');
	is(JawnOS::Stage::Store::stage_scene_get('route_probe')->{'room'}, 'hall',
		'and the scene is in the store');

	my $bad = FakeStageStoreC->new({ scene => 'not json' });
	Manager::action_53103($bad);
	is($bad->{'json'}{'ok'}, 0, 'a scene that is not an object is refused');
	like($bad->{'json'}{'error'}, qr/JSON object/, 'and says why');
}

# ------------------------------------------------------- backfill from settings
# Older peers still write the three settings collections. When the table for a
# collection is empty and the old row exists, a read copies it in once. The old
# settings row is never deleted (a peer on the older build keeps working).
{
	subs::db_query('delete from stage_scene');
	subs::db_query('delete from stage_mode');
	subs::db_query('delete from stage_run');
	subs::setting_setter({
		app => 'stage', setting => 'stage_scene', device => 'all',
		value => encode_json([
			{ name => 'legacy_scene', kind => 'home', room => 'attic', mode => 'movie',
			  modes => [], params => [], steps => [] },
		]),
	});
	subs::setting_setter({
		app => 'stage', setting => 'stage_mode', device => 'all',
		value => encode_json([ { name => 'legacy_mode', layer => 'room', volume => 12 } ]),
	});
	subs::setting_setter({
		app => 'stage', setting => 'stage_run', device => 'stage-store-test-machine',
		value => encode_json([
			{ scene => 'legacy_run_new', ok => 1, started => 2, finished => 2 },
			{ scene => 'legacy_run_old', ok => 1, started => 1, finished => 1 },
		]),
	});

	my $scenes = JawnOS::Stage::Store::stage_scene_list();
	is(scalar @{ $scenes }, 1, 'an empty scene table reads the old settings row');
	is($scenes->[0]{'name'}, 'legacy_scene', 'and the legacy scene is copied');
	is(scalar @{ subs::db_query('select 1 from stage_scene')->hashes }, 1,
		'the scene backfill is persisted to the table');
	JawnOS::Stage::Store::stage_scene_list();
	is(scalar @{ subs::db_query('select 1 from stage_scene')->hashes }, 1,
		'a second read does not duplicate the backfill');
	ok(subs::setting_grabber({ app => 'stage', setting => 'stage_scene', device => 'all' }),
		'the old settings row is kept for older peers');

	is(scalar @{ JawnOS::Stage::Store::stage_mode_list() }, 1,
		'an empty mode table reads the old settings row');
	is(JawnOS::Stage::Store::stage_mode_get('legacy_mode')->{'volume'}, 12,
		'and the legacy mode is copied');

	my $runs = JawnOS::Stage::Store::stage_run_list();
	is(scalar @{ $runs }, 2, "an empty run table reads this machine's old row");
	is($runs->[0]{'scene'}, 'legacy_run_new', 'newest first after the backfill');
	is(scalar @{ subs::db_query('select 1 from stage_run')->hashes }, 2,
		'the run backfill is persisted to the table');
}

# ------------------------------------------------------------ delete/tombstone
# Start from a clean Stage store and a clean deletion log so the seed assertions
# are real. Every write here is in the test's own sandbox database.
subs::db_query('delete from stage_scene');
subs::db_query('delete from stage_mode');
subs::db_query('delete from sync_log where tbl = ?', $_) for qw(stage_scene stage_mode stage_device);
subs::setting_setter({ app => 'stage', setting => $_, device => 'all', value => '[]' })
	for qw(stage_scene stage_mode);

is(scalar @{ JawnOS::Stage::Store::stage_scene_list() }, 3, 'the seed reads again after a clean store');

# A seeded scene is not a row. The delete materializes the surviving seed with
# its stable uuid, tombstones the named one and removes just that row.
my $party_gone = JawnOS::Stage::Store::stage_scene_delete({ name => 'party' });
ok($party_gone->{'ok'}, 'a seeded scene deletes');
is($party_gone->{'deleted'}, 1, 'and reports the row deleted');
is($party_gone->{'name'}, 'party', 'naming the scene');
is($party_gone->{'uuid'}, 'stage_scene_seed_party', 'with the seed stable uuid');
is($party_gone->{'count'}, 2, 'leaving two stored rows');
is(scalar @{ JawnOS::Stage::Store::stage_scene_list() }, 2, 'so the list no longer shows it');
ok(!JawnOS::Stage::Store::stage_scene_get('party'), 'and it cannot be fetched by name');
is(scalar @{ subs::db_query('select 1 from stage_scene')->hashes }, 2,
	'the surviving seed was materialized as rows');

my @scene_tomb = @{ subs::db_query(
	q{select tbl, app, uuid, scope from sync_log where tbl = 'stage_scene'})->hashes };
is(scalar @scene_tomb, 1, 'one durable tombstone was written');
is($scene_tomb[0]{'tbl'}, 'stage_scene', 'for the scene table');
is($scene_tomb[0]{'app'}, 'stage', 'under the stage app');
is($scene_tomb[0]{'scope'}, 'single', 'with the single-row scope the merge honours');
is($scene_tomb[0]{'uuid'}, 'stage_scene_seed_party', 'naming the deleted uuid');

my $party_again = JawnOS::Stage::Store::stage_scene_delete({ name => 'party' });
ok($party_again->{'ok'}, 'a second delete is not an error');
is($party_again->{'deleted'}, 0, 'it deletes nothing');
is($party_again->{'already'}, 1, 'and says the record was already gone');
is(scalar @{ subs::db_query(q{select 1 from sync_log where tbl = 'stage_scene'})->hashes }, 1,
	'and writes no second tombstone');

# The empty-table fallback must not bring a deleted seed back.
JawnOS::Stage::Store::stage_scene_delete({ name => 'watch_movie' });
JawnOS::Stage::Store::stage_scene_delete({ name => 'music_in_the_kitchen' });
is(scalar @{ JawnOS::Stage::Store::stage_scene_list() }, 0,
	'all three deleted seeds stay deleted');
ok(!JawnOS::Stage::Store::stage_scene_get('party'), 'a deleted seed does not reappear');
is(scalar @{ subs::db_query('select 1 from stage_scene')->hashes }, 0, 'the scene table is empty');

my $missing_scene = JawnOS::Stage::Store::stage_scene_delete({ name => 'no_such_scene' });
is($missing_scene->{'ok'}, 0, 'an unknown scene is refused');
like($missing_scene->{'error'}, qr/no scene named 'no_such_scene'/, 'and named');

# A saved scene deletes by uuid or by name, once.
my $saved_probe = JawnOS::Stage::Store::stage_scene_save({
	name => 'delete_probe', room => 'den', mode => 'movie', steps => [],
});
ok($saved_probe->{'ok'}, 'a normal scene saves after the seeds are gone');
my $probe_uuid = subs::db_query(
	q{select uuid from stage_scene where name = 'delete_probe'})->hashes->[0]{'uuid'};
my $probe_gone = JawnOS::Stage::Store::stage_scene_delete({ uuid => $probe_uuid });
ok($probe_gone->{'ok'}, 'and deletes by uuid');
is($probe_gone->{'deleted'}, 1, 'removing the row');
is(scalar @{ JawnOS::Stage::Store::stage_scene_list() }, 0, 'so it no longer lists');
my $probe_again = JawnOS::Stage::Store::stage_scene_delete({ name => 'delete_probe' });
is($probe_again->{'deleted'}, 0, 'a second delete by name is idempotent');

# A compiled mode has no row, so there is nothing to tombstone. Refuse rather
# than writing a tombstone the empty-table fallback would ignore.
subs::db_query('delete from stage_mode');
subs::db_query('delete from sync_log where tbl = ?', 'stage_mode');
is(scalar @{ JawnOS::Stage::Store::stage_mode_list() }, 9, 'the compiled nine read again');
my $compiled = JawnOS::Stage::Store::stage_mode_delete({ name => 'movie' });
is($compiled->{'ok'}, 0, 'a compiled mode with no stored row is refused');
is($compiled->{'compiled'}, 1, 'and marked compiled');
like($compiled->{'error'}, qr/compiled mode 'movie'/, 'naming the mode');
like($compiled->{'error'}, qr/save an override/, 'and saying how to change it');

# Save an override, then delete the stored row.
my $dinner_saved = JawnOS::Stage::Store::stage_mode_save({
	name => 'dinner', layer => 'room', volume => 28,
});
ok($dinner_saved->{'ok'}, 'a mode saves');
my $dinner_uuid = subs::db_query(
	q{select uuid from stage_mode where name = 'dinner'})->hashes->[0]{'uuid'};
my $dinner_gone = JawnOS::Stage::Store::stage_mode_delete({ name => 'dinner' });
ok($dinner_gone->{'ok'}, 'the stored mode deletes');
is($dinner_gone->{'deleted'}, 1, 'removing the row');
is($dinner_gone->{'uuid'}, $dinner_uuid, 'naming the tombstoned uuid');
ok(!JawnOS::Stage::Store::stage_mode_get('dinner'), 'and it is gone from the catalogue');
is(scalar @{ JawnOS::Stage::Store::stage_mode_list() }, 9,
	'while the compiled catalogue remains');
my $dinner_again = JawnOS::Stage::Store::stage_mode_delete({ name => 'dinner' });
is($dinner_again->{'ok'}, 1, 'a second mode delete is not an error');
is($dinner_again->{'deleted'}, 0, 'and deletes nothing');
is($dinner_again->{'already'}, 1, 'because the tombstone already holds it');

my @mode_tomb = @{ subs::db_query(
	q{select uuid, scope, app from sync_log where tbl = 'stage_mode'})->hashes };
is(scalar @mode_tomb, 1, 'one mode tombstone was written');
is($mode_tomb[0]{'scope'}, 'single', 'with the single-row scope');
is($mode_tomb[0]{'app'}, 'stage', 'under the stage app');
is($mode_tomb[0]{'uuid'}, $dinner_uuid, 'for the deleted uuid');

# Once a compiled name has a stored row, deleting that override removes it from
# the catalogue (the compiled fallback only answers an empty table).
my $movie_uuid = subs::db_query(
	q{select uuid from stage_mode where name = 'movie'})->hashes->[0]{'uuid'};
my $movie_gone = JawnOS::Stage::Store::stage_mode_delete({ name => 'movie' });
ok($movie_gone->{'ok'}, 'a stored override of a compiled mode deletes');
is($movie_gone->{'deleted'}, 1, 'removing the row');
is($movie_gone->{'uuid'}, $movie_uuid, 'naming its uuid');
ok(!JawnOS::Stage::Store::stage_mode_get('movie'), 'so the catalogue no longer holds it');
is(scalar @{ JawnOS::Stage::Store::stage_mode_list() }, 8, 'with eight stored modes left');
my $movie_again = JawnOS::Stage::Store::stage_mode_delete({ name => 'movie' });
is($movie_again->{'deleted'}, 0, 'a second delete is idempotent, not a compiled refusal');
is($movie_again->{'already'}, 1, 'and reports the completed deletion');

my %route_after = map { lc($_->[1]) . ' ' . $_->[2] => $_ }
	@{ JawnOS::Routes->table };
my $delete_route = $route_after{'post /manager/stage/delete'};
ok($delete_route, 'POST /manager/stage/delete is registered');
is($delete_route ? $delete_route->[0] : undef, 53107, 'as route 53107');
is($delete_route ? $delete_route->[3] : undef, 'action_53107', 'with its action');
is(subs::access_app_for_path('/manager/stage/delete'), 'stage',
	'and classified under the stage permission');
{
	my $c = FakeStageStoreC->new({ kind => 'scene', name => 'watch_movie' });
	Manager::action_53107($c);
	ok($c->{'json'}{'ok'}, 'the delete route answers ok');
	is($c->{'json'}{'deleted'}, 0, 'an already deleted seed is idempotent through the route');

	my $mode_c = FakeStageStoreC->new({ kind => 'mode', name => 'not_a_mode' });
	Manager::action_53107($mode_c);
	is($mode_c->{'json'}{'ok'}, 0, 'an unknown mode via the route is refused');
	like($mode_c->{'json'}{'error'}, qr/no mode named/, 'and named');

	my $bad = FakeStageStoreC->new({ kind => 'toaster', name => 'x' });
	Manager::action_53107($bad);
	is($bad->{'json'}{'ok'}, 0, 'an unknown kind is refused');
	like($bad->{'json'}{'error'}, qr/unknown kind 'toaster'/, 'naming the kind');
}

# ------------------------------------------------------------- mixer steps
# A mixer step writes through Sound's own routes: the engine's patch params
# for patch source/route faders, subs::sound_apps_set for channels and apps.
# The engine subs and the apps writer are stubbed here, as t/344 stubs the
# engine for the patchbay.
require JawnOS::Audio::Engine;
{
	my $scene = {
		name  => 'mixer_probe',
		room  => 'den',
		mode  => 'movie',
		steps => [
			{ type => 'mixer', target => 'patch_route', index => 2, param => 'gain', value => '0.5' },
			{ type => 'mixer', target => 'patch_source', index => 1, param => 'gain', value => 2 },
			{ type => 'mixer', target => 'channel', name => 'music', param => 'volume', value => '{volume}' },
			{ type => 'mixer', target => 'app', name => 'music', param => 'level', value => 'quiet' },
		],
	};
	my (@engine_calls, @apps_calls);
	local *subs::sound_house_level = sub { return 'sound' };
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 1 };
	local *JawnOS::Audio::Engine::audio_engine_patch_param = sub {
		my ($route, $name, $value) = @_;
		push @engine_calls, [ 'route', $route, $name, $value ];
		return { ok => 1 };
	};
	local *JawnOS::Audio::Engine::audio_engine_patch_source_param = sub {
		my ($source, $name, $value) = @_;
		push @engine_calls, [ 'source', $source, $name, $value ];
		return { ok => 1 };
	};
	local *subs::sound_apps_set = sub {
		my ($kind, $name, $id, $volume, $muted, $level) = @_;
		push @apps_calls, [ $kind, $name, $volume, $muted, $level ];
		return { ok => 1 };
	};

	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), $scene, {});
	ok($run->{'ok'}, 'a scene of mixer steps runs');
	is(scalar @{ $run->{'steps'} }, 4, 'with four step results');
	is_deeply([ map { $_->{'applied'} } @{ $run->{'steps'} } ], [ 1, 1, 1, 1 ],
		'and every fader applied');
	is_deeply($engine_calls[0], [ 'route', 2, 'gain', 0.5 ],
		'the route fader posts route, name and value to the engine');
	is_deeply($engine_calls[1], [ 'source', 1, 'gain', 2 ],
		'the source fader posts source, name and value to the engine');
	is_deeply($apps_calls[0], [ 'channel', 'music', $run->{'resolved'}{'volume'}, undef, undef ],
		'the channel fader writes the resolved {volume} through sound_apps_set');
	is_deeply($apps_calls[1], [ 'app', 'music', undef, undef, 'quiet' ],
		'the app fader writes its level through sound_apps_set');
	like($run->{'steps'}[0]{'speech'}, qr/patch route 2 gain to 0\.5/,
		'and says what it set');
}

# With no engine running a patch fader is a named skip, never an applied
# change, and the scene still answers ok (the DSP driver's contract).
{
	my $scene = {
		name => 'mixer_off_probe', room => 'den', mode => 'movie',
		steps => [
			{ type => 'mixer', target => 'patch_route', index => 0, param => 'pan', value => '0.25' },
		],
	};
	local *subs::sound_house_level = sub { return 'sound' };
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 0 };
	local *JawnOS::Audio::Engine::audio_engine_patch_param = sub {
		die 'the engine must not be asked while it is off';
	};
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), $scene, {});
	ok($run->{'ok'}, 'a scene whose engine is off still answers ok');
	my $step = $run->{'steps'}[0];
	is($step->{'skipped'}, 1, 'the patch fader is skipped');
	is($step->{'applied'}, 0, 'and not applied');
	like($step->{'error'}, qr/engine is not running/, 'with the reason named');
}

# An engine refusal (a muted route) is the same named skip.
{
	my $scene = {
		name => 'mixer_refused_probe', room => 'den', mode => 'movie',
		steps => [
			{ type => 'mixer', target => 'route', index => 0, param => 'gain', value => '0.5' },
		],
	};
	local *subs::sound_house_level = sub { return 'sound' };
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 1 };
	local *JawnOS::Audio::Engine::audio_engine_patch_param = sub {
		return { ok => 0, error => 'route 0 is muted' };
	};
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), $scene, {});
	my $step = $run->{'steps'}[0];
	is($step->{'ok'}, 1, 'a refused fader still answers ok');
	is($step->{'skipped'}, 1, 'as a skip');
	is($step->{'error'}, 'route 0 is muted', 'carrying the engine\'s reason');
}

# A step that names no such fader fails, and the run says so.
{
	my $scene = {
		name => 'mixer_bad_probe', room => 'den', mode => 'movie',
		steps => [
			{ type => 'mixer', target => 'toaster', param => 'gain', value => '1' },
			{ type => 'mixer', target => 'patch_route', index => 0, param => 'volume', value => '1' },
			{ type => 'mixer', target => 'channel', name => 'music', param => 'volume', value => 'loud' },
		],
	};
	local *subs::sound_house_level = sub { return 'sound' };
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 1 };
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), $scene, {});
	is($run->{'ok'}, 0, 'a scene with malformed mixer steps fails');
	like($run->{'steps'}[0]{'error'}, qr/unknown mixer target 'toaster'/, 'naming the target');
	like($run->{'steps'}[1]{'error'}, qr/named gain or pan/, 'naming the route faders');
	like($run->{'steps'}[2]{'error'}, qr/number from 0 to 100/, 'and the channel value');
}

# A blocked house skips the mixer step like every other sound step, and a
# `{volume}` placeholder resolves to the scene's effective volume.
{
	my $scene = {
		name => 'mixer_blocked_probe', room => 'den', mode => 'movie',
		steps => [
			{ type => 'mixer', target => 'channel', name => 'music', param => 'volume', value => '{volume}' },
		],
	};
	my @apps_calls;
	local *subs::sound_apps_set = sub { push @apps_calls, 1; return { ok => 1 } };
	local *subs::sound_house_level = sub { return 'mute' };
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageStoreC->new(), $scene, {});
	my $step = $run->{'steps'}[0];
	is($step->{'skipped'}, 1, 'a blocked house skips the mixer step');
	is($step->{'blocked'}, 1, 'and says it was blocked');
	is(scalar @apps_calls, 0, 'without writing the channel');
	like($run->{'resolved'}{'steps'}[0]{'value'}, qr/^\{volume\}$|^\d+$/,
		'while the record carries the step as resolved');
}

done_testing();
