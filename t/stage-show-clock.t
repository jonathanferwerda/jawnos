#!/usr/bin/perl
# tests-for: lib/JawnOS/Stage/Show.pm lib/JawnOS/Stage/Store.pm perl/Alarm.pl
# covers:    Stage wall-clock and timecode cues: a show cue carries `time`
#            (HH:MM[:SS] wall clock, normalized by the store) or `timecode`
#            (HH:MM:SS[:FF] with fps) instead of a manual GO or the audio
#            transport; the tick action waits before the marker and runs the
#            cue when the clock or timecode reaches it, naming the timing and
#            the marker in the answer; a manual next cue waits; the store
#            refuses a malformed time/timecode, both on one cue and a zero fps;
#            stage_show_tick fires the timed show on Alarm's tick, including
#            with a fixed epoch in the house zone.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use POSIX ();
use Time::Local qw(timegm);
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
	clock_zone_house clock_zone_adopt
);

local *subs::signatorial_designer = sub { return 'stage-show-clock-machine' };

my @runs;
local *JawnOS::Stage::Runner::stage_run_scene = sub {
	my ($c, $scene, $opts) = @_;
	push @runs, { scene => ref $scene ? '' : $scene, opts => ref $opts eq 'HASH' ? { %{ $opts } } : {} };
	return { ok => 1, scene => (ref $scene ? '' : $scene), steps => [] };
};

# ------------------------------------------------------ store validation
my $saved = JawnOS::Stage::Store::stage_show_save({
	name => 'Clock Show',
	cues => [
		{ name => 'Doors', scene => 'clock_a', time => '20:30' },
		{ name => 'Act', scene => 'clock_b', timecode => '00:01:00:15', fps => 25 },
		{ name => 'Plain', scene => 'clock_c' },
	],
});
ok($saved->{'ok'}, 'a show with wall-clock and timecode cues saves');
is($saved->{'show'}{'cues'}[0]{'time'}, '20:30:00', 'a bare HH:MM wall time normalizes to HH:MM:SS');
is($saved->{'show'}{'cues'}[1]{'timecode'}, '00:01:00:15', 'the timecode keeps its frames');
is($saved->{'show'}{'cues'}[1]{'fps'}, 25, 'and its fps');

for my $case (
	[ { time => '25:00' }, qr/cue 1 time must be HH:MM or HH:MM:SS/, 'an out-of-range wall time' ],
	[ { time => 'soon' }, qr/cue 1 time must be HH:MM or HH:MM:SS/, 'a non-time wall time' ],
	[ { timecode => '00:61:00' }, qr/cue 1 timecode must be HH:MM:SS or HH:MM:SS:FF/, 'a bad timecode minute' ],
	[ { timecode => '00:01:00:25', fps => 25 }, qr/cue 1 timecode must be HH:MM:SS or HH:MM:SS:FF/, 'a frame at fps' ],
	[ { timecode => '00:01:00', fps => 0 }, qr/cue 1 fps must be a positive number/, 'zero fps' ],
	[ { time => '20:30', timecode => '00:01:00' }, qr/cue 1 cannot carry both time and timecode/, 'both timings on one cue' ],
) {
	my ($fields, $pattern, $label) = @{$case};
	my $bad = JawnOS::Stage::Store::stage_show_save({
		name => 'Bad Clock', cues => [ { scene => 'clock_a', %{ $fields } } ],
	});
	ok(!$bad->{'ok'}, "a show save refuses $label");
	like($bad->{'error'} // '', $pattern, "naming $label");
}

# ------------------------------------------------------------ the tick
my $early = JawnOS::Stage::Show::stage_show_go({}, {
	show => 'Clock Show', action => 'tick', time => '20:29:59',
});
ok($early->{'ok'}, 'a tick before the wall time answers ok');
is($early->{'waiting'}, 1, 'and waits');
is($early->{'kind'}, 'wall', 'for the wall clock');
is($early->{'due_at'}, 20 * 3600 + 30 * 60, 'naming the due seconds');
is($early->{'due_text'}, '20:30:00', 'and the due wall time');
like($early->{'speech'} // '', qr/wall clock at 20:30:00/, 'the speech names the wall clock');
is(scalar @runs, 0, 'no cue runs before the wall time');

my $due = JawnOS::Stage::Show::stage_show_go({}, {
	show => 'Clock Show', action => 'tick', time => '20:30:00',
});
ok($due->{'ok'}, 'a tick at the wall time runs the cue');
is($due->{'cue_index'}, 0, 'on the first cue');
is($due->{'timed'}, 'wall', 'marked timed');
is($due->{'timed_at'}, '20:30:00', 'with the wall time');
is($due->{'last'}, 0, 'and the show advances');
is(scalar @runs, 1, 'one cue ran');
is($runs[-1]{'scene'}, 'clock_a', 'the cue scene came from the show');
like($due->{'speech'} // '', qr/on the wall clock at 20:30:00/, 'the speech names the timing');

my $no_tc = JawnOS::Stage::Show::stage_show_go({}, {
	show => 'Clock Show', action => 'tick', time => '20:31:00',
});
ok($no_tc->{'ok'}, 'a timecode cue with no timecode position answers ok');
is($no_tc->{'waiting'}, 1, 'and waits');
is($no_tc->{'kind'}, 'timecode', 'for the timecode');
is($no_tc->{'due_at'}, 60.6, 'naming the timecode seconds');
is($no_tc->{'last'}, 0, 'without advancing');

my $tc_early = JawnOS::Stage::Show::stage_show_go({}, {
	show => 'Clock Show', action => 'tick', timecode => '00:01:00',
});
ok($tc_early->{'ok'}, 'a tick before the timecode answers ok');
is($tc_early->{'waiting'}, 1, 'and waits');
is($tc_early->{'position'}, 60, 'naming the position in seconds');
is(scalar @runs, 1, 'no cue runs before the timecode');

my $tc_due = JawnOS::Stage::Show::stage_show_go({}, {
	show => 'Clock Show', action => 'tick', timecode => '00:01:00:15',
});
ok($tc_due->{'ok'}, 'a tick at the timecode runs the cue');
is($tc_due->{'cue_index'}, 1, 'on the second cue');
is($tc_due->{'timed'}, 'timecode', 'marked timed');
is($tc_due->{'timed_at'}, '00:01:00:15', 'with the timecode text');
is($runs[-1]{'scene'}, 'clock_b', 'the second cue ran');
like($tc_due->{'speech'} // '', qr/on the timecode at 00:01:00:15/, 'the speech names the timecode');

my $manual = JawnOS::Stage::Show::stage_show_go({}, {
	show => 'Clock Show', action => 'tick', timecode => '00:02:00',
});
ok($manual->{'ok'}, 'a tick pointing at a manual cue answers ok');
is($manual->{'waiting'}, 1, 'and waits');
is($manual->{'manual'}, 1, 'because the next cue has no timing marker');
is($manual->{'next_index'}, 2, 'naming the manual cue');
is($manual->{'last'}, 1, 'without advancing');

JawnOS::Stage::Store::stage_show_save({
	name => 'Bad Wall Position', cues => [ { scene => 'pos_a', time => '10:00' } ],
});
JawnOS::Stage::Store::stage_show_save({
	name => 'Bad Timecode Position', cues => [ { scene => 'pos_b', timecode => '00:00:30' } ],
});
my $bad_time = JawnOS::Stage::Show::stage_show_go({}, {
	show => 'Bad Wall Position', action => 'tick', time => 'soon',
});
ok(!$bad_time->{'ok'}, 'a non-time wall position is refused');
like($bad_time->{'error'} // '', qr/not HH:MM or HH:MM:SS/, 'naming the wall time');

my $bad_tc = JawnOS::Stage::Show::stage_show_go({}, {
	show => 'Bad Timecode Position', action => 'tick', timecode => 'night',
});
ok(!$bad_tc->{'ok'}, 'a non-timecode position is refused');
like($bad_tc->{'error'} // '', qr/not HH:MM:SS/, 'naming the timecode');

my $go = JawnOS::Stage::Show::stage_show_go({}, { show => 'Clock Show', action => 'go' });
ok($go->{'ok'} && $go->{'cue_index'} == 2, 'a manual GO still runs the plain cue');
my $end = JawnOS::Stage::Show::stage_show_go({}, {
	show => 'Clock Show', action => 'tick', time => '23:00:00',
});
ok($end->{'ok'} && $end->{'at_end'}, 'a tick at the end says the show is at its end');

# ------------------------------------------------- stage_show_tick
JawnOS::Stage::Store::stage_show_save({
	name => 'Morning Clock',
	cues => [ { scene => 'morning_a', time => '07:00' } ],
});
JawnOS::Stage::Store::stage_show_save({
	name => 'Manual Only',
	cues => [ { scene => 'manual_a' } ],
});
my $fired = JawnOS::Stage::Show::stage_show_tick({ time => '07:00:00' });
ok(ref $fired eq 'ARRAY', 'stage_show_tick answers a list');
is(scalar @{ $fired }, 1, 'firing the one timed show');
is($fired->[0]{'show'}, 'morning_clock', 'naming the timed show');
is($fired->[0]{'answer'}{'cue_index'}, 0, 'at its first cue');
is($runs[-1]{'scene'}, 'morning_a', 'running the timed scene');

my $again = JawnOS::Stage::Show::stage_show_tick({ time => '07:00:00' });
is(scalar @{ $again }, 0, 'a second tick at the same time fires nothing more');

# ------------------------------------------- the runner tick with a fixed clock
local *subs::clock_zone_house = sub { return 'UTC' };
local *subs::clock_zone_adopt = sub {
	my ($zone) = @_;
	$ENV{TZ} = $zone if defined $zone && length $zone;
	POSIX::tzset();
	return sub { POSIX::tzset(); };
};
JawnOS::Stage::Store::stage_show_save({
	name => 'Runner Clock',
	cues => [ { scene => 'runner_a', time => '06:00' } ],
});
my $epoch = timegm(0, 0, 6, 1, 0, 2027) * 1000;
my $ticked = JawnOS::Stage::Show::stage_show_tick({ now => $epoch });
ok(ref $ticked eq 'ARRAY', 'stage_show_tick with a fixed epoch answers a list');
my ($show_entry) = grep { ref $_ eq 'HASH' && ($_->{'show'} // '') eq 'runner_clock' } @{ $ticked };
ok($show_entry, 'the fixed epoch in the house zone fires the timed show cue');
ok($show_entry->{'answer'}{'ok'} && $show_entry->{'answer'}{'advanced'}, 'and the cue ran and advanced');
is($show_entry->{'answer'}{'timed'}, 'wall', 'as a wall-clock timed cue');
is($runs[-1]{'scene'}, 'runner_a', 'running the scene from the show');

done_testing();
