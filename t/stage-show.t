# tests-for: lib/JawnOS/Stage/Show.pm lib/JawnOS/Stage/Store.pm lib/JawnOS/Controller/manager_stage.pm lib/JawnOS/Routes/manager_stage.pm lib/JawnOS/Domain/Migrations.pm database/schema.sql
# covers:    Stage shows and the cue runner: stage_show saves a named cue list
#            with normalized scene/room/mode/name, a kept music query and
#            machine, the critical flag default and its false spelling; a save
#            refuses a cue with no scene, a stale version is refused, a partial
#            save keeps the cues, and a delete tombstones and is idempotent. The
#            show runner's GO/Back/Jump/Hold: GO runs the next cue through the
#            scene runner and advances, at the end says so; Back steps back and
#            runs the previous cue, at the start says so; Jump takes an index or
#            a cue name; Hold blocks GO until released; a failed critical cue
#            stops without advancing and a non-critical failure moves on. The
#            cue position is kept per machine, and the shows/show/show-go routes
#            answer.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;
use JawnOS::Stage::Store ();
use JawnOS::Stage::Show ();
use JawnOS::Stage::Runner ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name sound_house_level
	setting_grabber setting_setter rightNow signatorial_designer access_app_for_path
	db_query db_insert db_update db_delete random_string_creator tombstone_writer cache_get
);

local *subs::signatorial_designer = sub { return 'stage-show-test-machine' };

require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_stage.pm';

{
	package FakeStageShowC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, json => undef }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'};
		return $self;
	}
}
package main;

my @runs;
my %runner_result;

local *JawnOS::Stage::Runner::stage_run_scene = sub {
	my ($c, $scene, $opts) = @_;
	push @runs, {
		scene => ref $scene ? '' : $scene,
		opts  => ref $opts eq 'HASH' ? { %{ $opts } } : {},
	};
	my $key = ref $scene ? '' : $scene;
	my $given = exists $runner_result{$key} ? $runner_result{$key} : $runner_result{'*'};
	return ref $given eq 'HASH'
		? { %{ $given } }
		: { ok => 1, scene => $key, steps => [] };
};

# ------------------------------------------------------------ the show store
is_deeply(JawnOS::Stage::Store::stage_show_list(), [], 'an empty show registry reads empty');

my $band = JawnOS::Stage::Store::stage_show_save({
	name => 'Band Set',
	room => 'Stage',
	cues => [
		{ name => 'Open', scene => 'Watch Movie', room => 'Living Room', mode => 'movie' },
		{ name => 'Music', scene => 'music_in_the_kitchen', room => 'Kitchen',
			music_query => 'Elliott Smith', machine => 'Kitchen', late_night => 1 },
		{ name => 'Close', scene => 'party', critical => 0 },
	],
});
ok($band->{'ok'}, 'a show saves');
is($band->{'show'}{'name'}, 'band_set', 'with the house spelling');
is($band->{'show'}{'room'}, 'stage', 'and its room key');
is(scalar @{ $band->{'show'}{'cues'} }, 3, 'with three cues');
is($band->{'show'}{'cues'}[0]{'name'}, 'open', 'the cue name is normalized');
is($band->{'show'}{'cues'}[0]{'scene'}, 'watch_movie', 'the cue scene is normalized');
is($band->{'show'}{'cues'}[0]{'room'}, 'living_room', 'the cue room is normalized');
is($band->{'show'}{'cues'}[0]{'mode'}, 'movie', 'the cue mode is kept');
is($band->{'show'}{'cues'}[1]{'music_query'}, 'Elliott Smith',
	'the music query keeps its words');
is($band->{'show'}{'cues'}[1]{'machine'}, 'Kitchen', 'the machine keeps its name');
is($band->{'show'}{'cues'}[1]{'late_night'}, 1, 'late_night is a flag');
is($band->{'show'}{'cues'}[2]{'critical'}, 0, 'critical false is kept');
is($band->{'show'}{'version'}, 1, 'the first save is version 1');
is(scalar @{ JawnOS::Stage::Store::stage_show_list() }, 1, 'the registry lists the show');
is(JawnOS::Stage::Store::stage_show_get('Band Set')->{'name'}, 'band_set',
	'a show is found by the name a person reads');

my $bad_cues = JawnOS::Stage::Store::stage_show_save({
	name => 'Bad Cues', cues => 'not a list',
});
ok(!$bad_cues->{'ok'}, 'cues that are not a list are refused');
like($bad_cues->{'error'}, qr/cues must be a list/, 'naming the shape');

my $no_scene = JawnOS::Stage::Store::stage_show_save({
	name => 'No Scene', cues => [ { name => 'Empty' } ],
});
ok(!$no_scene->{'ok'}, 'a cue with no scene is refused');
like($no_scene->{'error'}, qr/cue 1 needs a scene/, 'naming the cue');

my $partial = JawnOS::Stage::Store::stage_show_save({
	name => 'band_set', room => 'Main Stage',
});
ok($partial->{'ok'}, 'a partial show save succeeds');
is($partial->{'show'}{'room'}, 'main_stage', 'and writes the room it names');
is(scalar @{ $partial->{'show'}{'cues'} }, 3, 'keeping the cues it did not name');
is($partial->{'show'}{'version'}, 2, 'with the version moving on');

my $stale = JawnOS::Stage::Store::stage_show_save({
	name => 'band_set', version => 1, room => 'Other',
});
ok(!$stale->{'ok'}, 'a stale show version is refused');
is($stale->{'stale'}, 1, 'marked stale');
is($stale->{'version'}, 2, 'naming the stored version');

# ------------------------------------------------------------- GO and Back
{
	my $state = JawnOS::Stage::Show::stage_show_state('band_set');
	is($state->{'last'}, -1, 'a show starts before its first cue');
	is($state->{'held'}, 0, 'and is not held');
}

@runs = ();
{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'go' });
	ok($answer->{'ok'}, 'GO runs the first cue');
	is($answer->{'action'}, 'go', 'the action is go');
	is($answer->{'cue_index'}, 0, 'on cue index 0');
	is($answer->{'last'}, 0, 'and the last position becomes 0');
	is($answer->{'total'}, 3, 'with three cues in the show');
	is($answer->{'cue'}{'name'}, 'open', 'the cue is named');
	is($answer->{'advanced'}, 1, 'the show advanced');
	is($answer->{'critical'}, 1, 'a cue is critical by default');
	is(scalar @runs, 1, 'the scene runner ran once');
	is($runs[0]{'scene'}, 'watch_movie', 'with the cue scene');
	is($runs[0]{'opts'}{'room'}, 'living_room', 'and the cue room option');
	is($runs[0]{'opts'}{'mode'}, 'movie', 'and the cue mode option');
}

{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'go' });
	ok($answer->{'ok'}, 'the next GO runs the second cue');
	is($answer->{'cue_index'}, 1, 'on cue index 1');
	is($answer->{'last'}, 1, 'advancing last to 1');
	is($runs[-1]{'scene'}, 'music_in_the_kitchen', 'with the second scene');
	is($runs[-1]{'opts'}{'music_query'}, 'Elliott Smith', 'and its music query');
	is($runs[-1]{'opts'}{'machine'}, 'Kitchen', 'and machine');
	is($runs[-1]{'opts'}{'late_night'}, 1, 'and late_night');
}

{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'go' });
	ok($answer->{'ok'}, 'the third GO runs the third cue');
	is($answer->{'cue_index'}, 2, 'on cue index 2');
	is($answer->{'last'}, 2, 'advancing last to 2');
	is($answer->{'critical'}, 0, 'a non-critical cue says so');
	is($runs[-1]{'scene'}, 'party', 'with the third scene');
}

{
	my $before = scalar @runs;
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'go' });
	ok($answer->{'ok'}, 'GO at the end still answers ok');
	is($answer->{'at_end'}, 1, 'and says it is at the end');
	is($answer->{'done'}, 1, 'marked done');
	is($answer->{'last'}, 2, 'with the position unchanged');
	is(scalar @runs, $before, 'and no scene is run');
}

{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'back' });
	ok($answer->{'ok'}, 'Back steps to the previous cue');
	is($answer->{'cue_index'}, 1, 'running cue 1');
	is($answer->{'last'}, 1, 'with last at 1');
	is($runs[-1]{'scene'}, 'music_in_the_kitchen', 'the previous scene runs');
}

{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'back' });
	is($answer->{'cue_index'}, 0, 'a second Back runs cue 0');
	is($answer->{'last'}, 0, 'with last at 0');
}

{
	my $before = scalar @runs;
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'back' });
	ok($answer->{'ok'}, 'Back at the start answers ok');
	is($answer->{'at_start'}, 1, 'and says it is at the start');
	is($answer->{'last'}, 0, 'with the position unchanged');
	is(scalar @runs, $before, 'and no scene is run');
}

# ------------------------------------------------------------------- Jump
{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'jump', index => 2 });
	ok($answer->{'ok'}, 'Jump by index runs that cue');
	is($answer->{'cue_index'}, 2, 'at cue 2');
	is($answer->{'last'}, 2, 'with last at 2');
	is($runs[-1]{'scene'}, 'party', 'with that scene');
}

{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'jump', cue => 'Open' });
	ok($answer->{'ok'}, 'Jump by cue name runs that cue');
	is($answer->{'cue_index'}, 0, 'at cue 0');
	is($answer->{'last'}, 0, 'with last at 0');
}

{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'jump', cue => 'party' });
	ok($answer->{'ok'}, 'Jump by a cue scene name also finds the cue');
	is($answer->{'cue_index'}, 2, 'at cue 2');
}

{
	my $before = scalar @runs;
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'jump', index => 5 });
	ok(!$answer->{'ok'}, 'Jump outside the show is refused');
	like($answer->{'error'}, qr/outside the show's 3 cues/, 'naming the count');
	my $missing = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'jump' });
	ok(!$missing->{'ok'}, 'Jump with no index or cue is refused');
	like($missing->{'error'}, qr/needs a cue index or cue name/, 'naming the need');
	my $unknown = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'jump', cue => 'Nope' });
	ok(!$unknown->{'ok'}, 'Jump to an unknown cue is refused');
	like($unknown->{'error'}, qr/no cue named 'Nope'/, 'naming the cue');
	is(scalar @runs, $before, 'no scene is run for a refused jump');
}

# ------------------------------------------------------------------- Hold
{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'hold' });
	ok($answer->{'ok'}, 'Hold succeeds');
	is($answer->{'held'}, 1, 'and holds the show');
	is($answer->{'released'}, 0, 'not released');
	is($answer->{'state'}{'held'}, 1, 'the state says held');
}

{
	my $before = scalar @runs;
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'go' });
	ok($answer->{'ok'}, 'GO while held answers ok');
	is($answer->{'held'}, 1, 'still held');
	is($answer->{'skipped'}, 1, 'and skipped');
	is($answer->{'last'}, 2, 'with the position unchanged');
	is(scalar @runs, $before, 'and no scene is run');
}

{
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'hold', release => 1 });
	ok($answer->{'ok'}, 'Hold with release clears the hold');
	is($answer->{'held'}, 0, 'not held');
	is($answer->{'released'}, 1, 'released');
	my $go = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'go' });
	ok($go->{'ok'}, 'and GO runs again');
	is($go->{'at_end'}, 1, 'at the end since last was 2');
}

# ------------------------------------------------------- critical failures
{
	my $fragile = JawnOS::Stage::Store::stage_show_save({
		name => 'Fragile',
		cues => [ { name => 'Fail', scene => 'broken' } ],
	});
	ok($fragile->{'ok'}, 'a fragile show saves');
	$runner_result{'broken'} = { ok => 0, scene => 'broken', steps => [], error => 'a step failed' };
	delete $runner_result{'*'};
	my $before = scalar @runs;
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'fragile', action => 'go' });
	ok(!$answer->{'ok'}, 'a failed critical cue does not answer ok');
	is($answer->{'stopped'}, 1, 'and stops the show');
	is($answer->{'critical'}, 1, 'with the cue critical');
	is($answer->{'advanced'}, 0, 'and not advancing');
	is($answer->{'last'}, -1, 'leaving last before the first cue');
	is(JawnOS::Stage::Show::stage_show_state('fragile')->{'last'}, -1,
		'the stored position did not move');
	is(scalar @runs, $before + 1, 'the cue scene was still attempted once');
	delete $runner_result{'broken'};
}

{
	my $soft = JawnOS::Stage::Store::stage_show_save({
		name => 'Soft',
		cues => [ { name => 'Soft Fail', scene => 'soft_broken', critical => 0 } ],
	});
	ok($soft->{'ok'}, 'a soft show saves');
	$runner_result{'soft_broken'} = { ok => 0, scene => 'soft_broken', steps => [], error => 'a step failed' };
	my $answer = JawnOS::Stage::Show::stage_show_go({}, { show => 'soft', action => 'go' });
	ok(!$answer->{'ok'}, 'a failed non-critical cue still answers ok 0');
	is($answer->{'critical'}, 0, 'the cue is not critical');
	is($answer->{'advanced'}, 1, 'and the show moves on');
	ok(!$answer->{'stopped'}, 'without stopping');
	is($answer->{'last'}, 0, 'with last at 0');
	delete $runner_result{'soft_broken'};
}

# --------------------------------------------------------------- refusals
{
	my $unknown = JawnOS::Stage::Show::stage_show_go({}, { show => 'band_set', action => 'dance' });
	ok(!$unknown->{'ok'}, 'an unknown action is refused');
	like($unknown->{'error'}, qr/unknown show action 'dance'/, 'naming the action');
	my $missing = JawnOS::Stage::Show::stage_show_go({}, { show => 'no such show' });
	ok(!$missing->{'ok'}, 'an unknown show is refused');
	like($missing->{'error'}, qr/no show named 'no_such_show'/, 'naming the show');
	my $blank = JawnOS::Stage::Show::stage_show_go({}, {});
	ok(!$blank->{'ok'}, 'a show command with no show is refused');
	like($blank->{'error'}, qr/names no show/, 'naming the need');
}

# ---------------------------------------------------------- follow the transport
{
	my $show = JawnOS::Stage::Store::stage_show_save({
		name => 'Follow Show',
		cues => [
			{ name => 'After Five', scene => 'follow_a', follow => 5 },
			{ name => 'Second Bar', scene => 'follow_b', follow => { bar => 2, beat => 1, bpm => 120 } },
			{ name => 'Plain', scene => 'follow_c' },
		],
	});
	ok($show->{'ok'}, 'a show with follow markers saves');
	is($show->{'show'}{'cues'}[0]{'follow'}{'at'}, 5, 'a bare follow number normalizes to seconds');
	is($show->{'show'}{'cues'}[1]{'follow'}{'bar'}, 2, 'a follower bar marker is kept');
	is($show->{'show'}{'cues'}[1]{'follow'}{'bpm'}, 120, 'with its bpm');

	for my $case (
		[ { follow => 'soon' }, qr/cue 1 follow 'soon' is not a non-negative number/, 'a non-number follow value' ],
		[ { follow => {} }, qr/cue 1 follow needs at, beat or bar/, 'an empty follow object' ],
		[ { follow => { bar => 0 } }, qr/cue 1 follow field 'bar' counts from 1/, 'bar zero' ],
		[ { follow => { beat => 1, bpm => 0 } }, qr/cue 1 follow field 'bpm' must be greater than zero/, 'bpm zero' ],
	) {
		my ($follow, $pattern, $label) = @{$case};
		my $bad = JawnOS::Stage::Store::stage_show_save({
			name => 'Bad Follow', cues => [ { scene => 'watch_movie', %{$follow} } ],
		});
		ok(!$bad->{'ok'}, "a show save refuses $label");
		like($bad->{'error'} // '', $pattern, "naming $label");
	}

	my $runs_before = scalar @runs;
	my $early = JawnOS::Stage::Show::stage_show_go({}, { show => 'Follow Show', action => 'follow', position => '4.9' });
	ok($early->{'ok'}, 'a follow before its marker answers ok');
	is($early->{'waiting'}, 1, 'and waits');
	is($early->{'due_at'}, 5, 'naming the due position');
	is($early->{'position'}, 4.9, 'and the current position');
	is(scalar @runs, $runs_before, 'no cue runs before the marker');

	my $due = JawnOS::Stage::Show::stage_show_go({}, { show => 'Follow Show', action => 'follow', position => '5' });
	ok($due->{'ok'}, 'a follow at its marker runs the cue');
	is($due->{'action'}, 'follow', 'the action is follow');
	is($due->{'cue_index'}, 0, 'on the next cue');
	is($due->{'followed'}, 1, 'marked followed');
	is($due->{'follow_at'}, 5, 'with the marker position');
	is($due->{'last'}, 0, 'and the show advances');
	is(scalar @runs, $runs_before + 1, 'one cue ran');
	is($runs[-1]{'scene'}, 'follow_a', 'the cue scene came from the show');
	like($due->{'speech'}, qr/following the transport at 5 seconds/, 'the speech names the follow marker');

	my $bar = JawnOS::Stage::Show::stage_show_go({}, { show => 'Follow Show', action => 'follow', position => '2' });
	ok($bar->{'ok'}, 'a bar marker at 2 seconds runs at position 2');
	is($bar->{'cue_index'}, 1, 'on the second cue');
	is($bar->{'follow_at'}, 2, 'bar 2 beat 1 at 120 bpm is two seconds');
	is($runs[-1]{'scene'}, 'follow_b', 'the second cue ran');

	my $plain = JawnOS::Stage::Show::stage_show_go({}, { show => 'Follow Show', action => 'follow', position => '99' });
	ok($plain->{'ok'}, 'a follow pointing at a manual cue answers ok');
	is($plain->{'waiting'}, 1, 'and waits');
	is($plain->{'manual'}, 1, 'because the next cue has no follow marker');
	is($plain->{'next_index'}, 2, 'naming the manual cue');
	is($plain->{'last'}, 1, 'without advancing');

	my $go = JawnOS::Stage::Show::stage_show_go({}, { show => 'Follow Show', action => 'go' });
	ok($go->{'ok'}, 'a manual GO still runs the plain cue');
	is($go->{'cue_index'}, 2, 'on cue 2');
	my $end = JawnOS::Stage::Show::stage_show_go({}, { show => 'Follow Show', action => 'follow', position => '200' });
	ok($end->{'ok'}, 'a follow at the end answers ok');
	ok($end->{'at_end'}, 'and says the show is at its end');
}

{
	JawnOS::Stage::Store::stage_show_save({
		name => 'Beat Show',
		cues => [ { scene => 'beat_a', follow => { beat => 3, bpm => 120 } } ],
	});
	my $wait = JawnOS::Stage::Show::stage_show_go({}, { show => 'Beat Show', action => 'follow', position => '0.9' });
	is($wait->{'due_at'}, 1, 'beat 3 at 120 bpm is one second');
	ok($wait->{'waiting'}, 'the cue waits before one second');
	my $run = JawnOS::Stage::Show::stage_show_go({}, { show => 'Beat Show', action => 'follow', position => '1' });
	ok($run->{'ok'} && $run->{'cue_index'} == 0, 'the beat cue runs at one second');
}

{
	JawnOS::Stage::Store::stage_show_save({
		name => 'Local Show',
		cues => [ { scene => 'local_a', follow => { at => 5 } } ],
	});
	local *subs::cache_get = sub { return { state => 0, currentTime => 5 } };
	my $paused = JawnOS::Stage::Show::stage_show_go({}, { show => 'Local Show', action => 'follow' });
	ok($paused->{'ok'}, 'a follow with a paused transport answers ok');
	is($paused->{'playing'}, 0, 'and says the transport is paused');
	ok($paused->{'waiting'}, 'so the cue waits');
	is($paused->{'position'}, 5, 'it reads the player cache position');
	local *subs::cache_get = sub { return { state => 1, currentTime => 5 } };
	my $ran = JawnOS::Stage::Show::stage_show_go({}, { show => 'Local Show', action => 'follow' });
	ok($ran->{'ok'} && $ran->{'cue_index'} == 0, 'a playing transport at the marker runs the cue');
	is($ran->{'followed'}, 1, 'as a followed cue');
}

{
	JawnOS::Stage::Store::stage_show_save({
		name => 'Held Follow', cues => [ { scene => 'held_a', follow => 1 } ],
	});
	JawnOS::Stage::Show::stage_show_go({}, { show => 'Held Follow', action => 'hold' });
	my $held = JawnOS::Stage::Show::stage_show_go({}, { show => 'Held Follow', action => 'follow', position => '10' });
	ok($held->{'ok'}, 'a held show answers ok to follow');
	ok($held->{'held'} && $held->{'skipped'}, 'and skips the cue while held');
	JawnOS::Stage::Show::stage_show_go({}, { show => 'Held Follow', action => 'hold', release => 1 });
	my $bad = JawnOS::Stage::Show::stage_show_go({}, { show => 'Held Follow', action => 'follow', position => 'soon' });
	ok(!$bad->{'ok'}, 'a non-numeric follow position is refused');
	like($bad->{'error'} // '', qr/not a non-negative number/, 'naming the position');
}

# ------------------------------------------------------------ per machine
JawnOS::Stage::Store::stage_show_save({
	name => 'Tour', cues => [ { name => 'One', scene => 'tour_scene' } ],
});
{
	local *subs::signatorial_designer = sub { return 'show-machine-a' };
	my $go = JawnOS::Stage::Show::stage_show_go({}, { show => 'tour', action => 'go' });
	ok($go->{'ok'}, 'machine A GO succeeds');
	is(JawnOS::Stage::Show::stage_show_state('tour')->{'last'}, 0, 'machine A is at cue 0');
}
{
	local *subs::signatorial_designer = sub { return 'show-machine-b' };
	is(JawnOS::Stage::Show::stage_show_state('tour')->{'last'}, -1,
		'machine B keeps its own position, still before the first cue');
	my $go = JawnOS::Stage::Show::stage_show_go({}, { show => 'tour', action => 'go' });
	ok($go->{'ok'}, 'machine B runs its own first cue');
	is(JawnOS::Stage::Show::stage_show_state('tour')->{'last'}, 0, 'and machine B is at cue 0');
}
{
	local *subs::signatorial_designer = sub { return 'show-machine-a' };
	is(JawnOS::Stage::Show::stage_show_state('tour')->{'last'}, 0,
		'machine A still reads its own position');
}

# ------------------------------------------------------------- the routes
{
	my $c = FakeStageShowC->new({});
	Manager::action_53122($c);
	is($c->{'json'}{'ok'}, 1, 'the shows route answers ok');
	ok($c->{'json'}{'count'} >= 3, 'with the stored shows counted');
	ok((grep { $_->{'name'} eq 'band_set' } @{ $c->{'json'}{'shows'} }),
		'and the band show listed');
}

{
	my $c = FakeStageShowC->new({
		show => encode_json({ name => 'Route Show', cues => [ { scene => 'watch_movie' } ] }),
	});
	Manager::action_53123($c);
	is($c->{'json'}{'ok'}, 1, 'the show save route saves a show');
	is($c->{'json'}{'show'}{'name'}, 'route_show', 'under its stored name');
	is($c->{'json'}{'show'}{'cues'}[0]{'scene'}, 'watch_movie', 'with its cue scene');
}

{
	my $c = FakeStageShowC->new({ show => 'Route Show', action => 'go' });
	Manager::action_53124($c);
	is($c->{'json'}{'ok'}, 1, 'the show go route runs a cue');
	is($c->{'json'}{'cue_index'}, 0, 'on cue 0');
	is($c->{'json'}{'show'}, 'route_show', 'for the named show');
}

{
	my $save = FakeStageShowC->new({
		show => encode_json({ name => 'Route Follow', cues => [ { scene => 'watch_movie', follow => { at => 5 } } ] }),
	});
	Manager::action_53123($save);
	is($save->{'json'}{'ok'}, 1, 'a route show with a follow marker saves');
	my $c = FakeStageShowC->new({ show => 'Route Follow', action => 'follow', position => '4' });
	Manager::action_53124($c);
	is($c->{'json'}{'ok'}, 1, 'the show go route carries a follow action');
	is($c->{'json'}{'action'}, 'follow', 'with the follow action named');
	is($c->{'json'}{'waiting'}, 1, 'and waits before the marker');
	is($c->{'json'}{'due_at'}, 5, 'using the position the route passed');
}

{
	my $c = FakeStageShowC->new({ show => 'Route Show' });
	Manager::action_53125($c);
	is($c->{'json'}{'ok'}, 1, 'the show back route answers ok');
	is($c->{'json'}{'action'}, 'back', 'always asking the show runner for back');
	is($c->{'json'}{'show'}, 'route_show', 'for the named show');
}

{
	my $c = FakeStageShowC->new({ kind => 'show', name => 'Route Show' });
	Manager::action_53107($c);
	ok($c->{'json'}{'ok'}, 'the delete route removes a show by kind show');
	is($c->{'json'}{'deleted'}, 1, 'reporting one deleted');
	ok(!JawnOS::Stage::Store::stage_show_get('route_show'), 'and the show is gone');
}

{
	my $c = FakeStageShowC->new({ kind => 'show', name => 'Route Show' });
	Manager::action_53107($c);
	ok($c->{'json'}{'ok'}, 'a second show delete answers ok');
	is($c->{'json'}{'deleted'}, 0, 'as an idempotent delete');
}

{
	my $removed = JawnOS::Stage::Store::stage_show_delete({ name => 'soft' });
	ok($removed->{'ok'}, 'a direct show delete tombstones and removes the show');
	is($removed->{'deleted'}, 1, 'reporting one deleted');
	ok(!JawnOS::Stage::Store::stage_show_get('soft'), 'and the show no longer resolves');
	my $go = JawnOS::Stage::Show::stage_show_go({}, { show => 'soft', action => 'go' });
	ok(!$go->{'ok'}, 'a deleted show cannot be run');
}

done_testing();
