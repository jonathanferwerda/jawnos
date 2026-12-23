# tests-for: lib/JawnOS/Domain/Note.pm lib/JawnOS/Domain/Sensors.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part05.pm lib/JawnOS/Manager/Part17.pm perl/gb/01_state_and_defaults.pl perl/utility_jobs.pl perl/help/topics_web.pl perl/help/topics_features.pl
# covers:    Step readings from the watch and the phone fold into one hourly
#            appointment: cumulative samples become spans, a span crossing an
#            hour is split at the boundary, overlapping device spans count the
#            larger device total once while non-overlapping spans add, the union
#            of two copies settles without echoing, the phone poll sends its
#            counter with source phone and records a timeout's check time without
#            moving the span start, a repaired row filters a peer's old short
#            phone artifacts, and the utility schedule and help name the phone
#            step job.

use strict;
use warnings;
no warnings 'once';
use utf8;
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use JawnOSTest;

subs::preload('step_ingest');
subs::preload('phone_steps_tick');
subs::preload('rightNow');
subs::preload('device_setter');
subs::preload('controller_builder');
subs::preload('self_app');
subs::preload('unformat_name');
subs::preload('setting_grabber');
subs::preload('cache_get');
subs::preload('cache_set');

my $root = root();
my $hour = 1797638400000;   # an exact hour boundary
my $min  = 60000;

sub sum_steps {
	my ($measures) = @_;
	my $n = 0;
	foreach my $m ( @{ $measures || [] } ) { $n += $m->{'steps'} if ref $m eq 'HASH'; }
	return $n;
}

is(subs::step_bucket_ms($hour + 59 * $min), $hour, 'an hour bucket is the hour start');
is(subs::step_bucket_ms($hour - 1), $hour - 3600000, 'the boundary belongs to the next hour');
is(subs::step_appointment_uuid('jon_ferwerda', $hour + $min),
	subs::step_appointment_uuid('jon_ferwerda', $hour + 42 * $min),
	'the same app and hour share one appointment uuid');
isnt(subs::step_appointment_uuid('jon_ferwerda', $hour),
	subs::step_appointment_uuid('jon_ferwerda', $hour + 3600000),
	'the next hour gets a new uuid');

# ---- overlapping spans are one stretch of walking seen twice ----------------
my $watch_hour = { source => 'watch', from => $hour, to => $hour + 3600000, steps => 600 };
my $phone_hour = { source => 'phone', from => $hour, to => $hour + 3600000, steps => 580 };
my $both = subs::step_spans_measures([ $watch_hour, $phone_hour ], $hour);
is(sum_steps($both), 600, 'both worn for the hour counts the larger total once');
is(scalar @{$both}, 60, 'and keeps minute-sized measures inside the hour');

my $watch_first = { source => 'watch', from => $hour, to => $hour + 30 * $min, steps => 300 };
my $phone_second = { source => 'phone', from => $hour + 30 * $min, to => $hour + 60 * $min, steps => 280 };
my $sequential = subs::step_spans_measures([ $watch_first, $phone_second ], $hour);
is(sum_steps($sequential), 580, 'watch first half then phone second half counts both');
my @outside = grep { ($_->{'timestamp'} // 0) < $hour || ($_->{'timestamp'} // 0) > $hour + 3600000 } @{$sequential};
ok(!@outside, 'measures stay inside the hour');

my $watch_only = subs::step_spans_measures([ $watch_hour ], $hour);
is(sum_steps($watch_only), 600, 'a span only the watch covered counts on its own');
my $phone_only = subs::step_spans_measures([ $phone_hour ], $hour);
is(sum_steps($phone_only), 580, 'a span only the phone covered counts on its own');

my $watch_full = { source => 'watch', from => $hour, to => $hour + 60 * $min, steps => 600 };
my $phone_part = { source => 'phone', from => $hour + 45 * $min, to => $hour + 60 * $min, steps => 100 };
is(sum_steps(subs::step_spans_measures([ $watch_full, $phone_part ], $hour)), 600,
	'a phone span inside a watch span does not add to it');

# ---- merging two copies of the hourly row -----------------------------------
my $merged_spans = subs::step_spans_merge([ $watch_hour ], [ $watch_hour, $phone_hour ]);
is(scalar @{$merged_spans}, 2, 'the span union drops an identical copy and keeps the phone span');
my $existing = {
	app => 'jon_ferwerda', type => 'measure', subtype => 'steps', timestamp => $hour,
	data => encode_json({ step_spans => [ $watch_hour ] }),
	measures => encode_json(subs::step_spans_measures([ $watch_hour ], $hour)),
};
my $incoming = {
	app => 'jon_ferwerda', type => 'measure', subtype => 'steps', timestamp => $hour,
	data => encode_json({ step_spans => [ $phone_hour ] }),
	measures => encode_json(subs::step_spans_measures([ $phone_hour ], $hour)),
};
my ($fields, $changed) = subs::step_appointment_union($existing, $incoming);
ok($changed, 'the phone copy changes the watch row');
my $settled_spans = decode_json($fields->{'data'})->{'step_spans'};
is(scalar @{$settled_spans}, 2, 'the settled row holds both device spans');
is(sum_steps(decode_json($fields->{'measures'})), 600,
	'the settled row holds the merged total, not the sum of both devices');
my $settled = { %{$existing}, %{$fields} };
my ($again, $changed_again) = subs::step_appointment_union($settled, $incoming);
ok(!$changed_again, 're-offering the same phone copy settles without an update');
is($again->{'measures'}, $fields->{'measures'}, 'and names the same measures');

# A repaired row's phone mark drops an unrepaired peer's 60 s artifact, so the
# old copy cannot union the inflated counter span back after a sync.
my $artifact = { source => 'phone', from => $hour, to => $hour + $min, steps => 4861 };
my $normal = { source => 'phone', from => $hour + $min, to => $hour + 6 * $min, steps => 100 };
my $watch_span = { source => 'watch', from => $hour + $min, to => $hour + 2 * $min, steps => 30 };
my $repaired = {
	app => 'jon_ferwerda', type => 'measure', subtype => 'steps', timestamp => $hour,
	data => encode_json({ step_spans => [ $watch_span, $normal ], repaired => { phone => 1 } }),
	measures => encode_json(subs::step_spans_measures([ $watch_span, $normal ], $hour)),
};
my $peer = {
	app => 'jon_ferwerda', type => 'measure', subtype => 'steps', timestamp => $hour,
	data => encode_json({ step_spans => [ $artifact, $watch_span ] }),
	measures => encode_json(subs::step_spans_measures([ $artifact, $watch_span ], $hour)),
};
my ($fixed, $fixed_changed) = subs::step_appointment_union($peer, $repaired);
ok($fixed_changed, 'the repaired copy changes the peer row');
my $fixed_doc = decode_json($fixed->{'data'});
ok(1 == $fixed_doc->{'repaired'}{'phone'}, 'the repaired phone mark is kept');
my @fixed_phone = grep { ($_->{'source'} // '') eq 'phone' } @{ $fixed_doc->{'step_spans'} };
is(scalar(@fixed_phone), 1, 'the peer 60 s phone artifact is dropped, the repaired span kept');
is($fixed_phone[0]{'steps'}, 100, 'with the reconstructed steps');
my ($fixed_watch) = grep { ($_->{'source'} // '') eq 'watch' } @{ $fixed_doc->{'step_spans'} };
ok($fixed_watch, 'the watch span is still unioned from both copies');

# The repair moment bounds the drop: a real reset (a short span produced after
# it) is not mistaken for an old artifact.
my $cutoff = $hour + 5 * $min;
my $repaired_cut = {
	app => 'jon_ferwerda', type => 'measure', subtype => 'steps', timestamp => $hour,
	data => encode_json({ step_spans => [ $normal ], repaired => { phone => $cutoff } }),
	measures => encode_json(subs::step_spans_measures([ $normal ], $hour)),
};
my $reboot = { source => 'phone', from => $hour + 9 * $min, to => $hour + 10 * $min, steps => 12 };
my $live = {
	app => 'jon_ferwerda', type => 'measure', subtype => 'steps', timestamp => $hour,
	data => encode_json({ step_spans => [ $reboot ] }),
	measures => encode_json(subs::step_spans_measures([ $reboot ], $hour)),
};
my ($cut_fields) = subs::step_appointment_union($repaired_cut, $live);
my @cut_phone = grep { ($_->{'source'} // '') eq 'phone' } @{ decode_json($cut_fields->{'data'})->{'step_spans'} };
is(scalar(@cut_phone), 2, 'a short phone span after the repair moment is kept beside the repaired one');
ok( (grep { $_->{'steps'} == 12 } @cut_phone), 'with its reboot steps');

# ---- step_ingest turns cumulative samples into hourly spans -----------------
my %CACHE;
my @CACHE_PUT;
my @ROWS;
my $NOW = $hour + 50 * $min;
{
	no warnings 'redefine';
	local *subs::cache_get = sub {
		my ($p) = @_;
		my $key = join('|', map { $p->{$_} // '' } qw(context subcontext));
		return ref $CACHE{$key} eq 'HASH' ? { %{ $CACHE{$key} } } : undef;
	};
	local *subs::cache_set = sub {
		my ($p, $data) = @_;
		push @CACHE_PUT, { %{$p} };
		my $key = join('|', map { $p->{$_} // '' } qw(context subcontext));
		$CACHE{$key} = ref $data eq 'HASH' ? { %{$data} } : $data;
		return 1;
	};
	local *subs::rightNow = sub { return $NOW };
	local *subs::self_app = sub { return 'jon_ferwerda' };
	local *subs::unformat_name = sub { return 'jon_ferwerda' };
	local *subs::setting_grabber = sub { return '' };
	local *subs::controller_builder = sub { return {} };
	local *Manager::appointment_writer = sub {
		my ($c, $row) = @_;
		push @ROWS, { %{$row} };
		return $row;
	};

	my $t0 = $hour + 10 * $min;
	subs::step_ingest([ { timestamp => int($t0 / 1000), steps => 120 } ], 100, { source => 'watch' });
	is(scalar @ROWS, 1, 'one sample makes one hourly appointment call');
	my $row = $ROWS[0];
	is($row->{'type'}, 'measure', 'it is a measurement appointment');
	is($row->{'subtype'}, 'steps', 'marked as a step row');
	is($row->{'timestamp'}, $hour, 'anchored to the hour bucket');
	is($row->{'uuid'}, subs::step_appointment_uuid('jon_ferwerda', $hour), 'with the deterministic hourly uuid');
	my $spans = decode_json($row->{'data'})->{'step_spans'};
	is(scalar @{$spans}, 1, 'the row carries its raw span');
	is($spans->[0]{'source'}, 'watch', 'from the watch');
	is($spans->[0]{'steps'}, 20, 'the delta against the base');
	ok($spans->[0]{'from'} > 0 && $spans->[0]{'to'} > $spans->[0]{'from'}, 'with a real interval');
	is(sum_steps(decode_json($row->{'measures'})), 20, 'and its measure total');
	is($CACHE{'step_source|watch'}{'counter'}, 120, 'the source state remembers the counter');
	is($CACHE{'step_source|watch'}{'ts'}, $t0, 'and its sample time');
	is($CACHE_PUT[0]{'warranty'}, '-1y', 'the step source state is given a warranty ahead so the hourly haircut keeps it');

	# A failed check records when it was checked but must not move the span start:
	# the next delta covers the whole interval since the last successful sample.
	subs::step_source_touch('watch', $t0 + 5 * $min);
	is($CACHE{'step_source|watch'}{'ts'}, $t0, 'a timeout leaves the last sample time alone');
	is($CACHE{'step_source|watch'}{'checked'}, $t0 + 5 * $min, 'and records the check time separately');

	@ROWS = ();
	my $t1 = $t0 + 2 * $min;
	subs::step_ingest([ { timestamp => int($t1 / 1000), steps => 180 } ], 120, { source => 'watch' });
	is(scalar @ROWS, 1, 'the next watch sample updates the same hourly row');
	is($ROWS[0]{'uuid'}, $row->{'uuid'}, 'under the same hourly uuid');
	my $later_spans = decode_json($ROWS[0]{'data'})->{'step_spans'};
	is($later_spans->[0]{'from'}, $t0, 'its span starts at the last watch sample');
	is($later_spans->[0]{'to'}, $t1, 'and ends at this one');
	is($later_spans->[0]{'steps'}, 60, 'carrying the steps between them');

	@ROWS = ();
	subs::step_ingest([ { timestamp => int(($t1 + 60 * 1000) / 1000), steps => 180 } ], 180, { source => 'watch' });
	is(scalar @ROWS, 0, 'a sample with no new steps writes no row');

	@ROWS = ();
	subs::step_ingest([ { timestamp => int(($t1 + 2 * $min) / 1000), steps => 5 } ], 180, { source => 'watch' });
	is(scalar @ROWS, 1, 'a reset counter writes a sample of its own');
	is(decode_json($ROWS[0]{'data'})->{'step_spans'}[0]{'steps'}, 5, 'the reset sample stands on its own');

	# A span crossing the hour boundary is split across both hours.
	@ROWS = ();
	my $cross = $hour + 3600000 - 10 * $min;
	subs::step_ingest([
		{ timestamp => int($cross / 1000), steps => 50 },
		{ timestamp => int(($cross + 20 * $min) / 1000), steps => 250 },
	], 50, { source => 'phone' });
	is(scalar @ROWS, 2, 'a span across two hours writes two hourly rows');
	is($ROWS[0]{'timestamp'}, $hour, 'the first half stays in the earlier hour');
	is($ROWS[1]{'timestamp'}, $hour + 3600000, 'the second half lands in the next hour');
	my $split_total = 0;
	foreach my $r ( @ROWS ) {
		$split_total += sum_steps(decode_json($r->{'measures'}));
	}
	is($split_total, 200, 'and the split preserves the steps');
}

# ---- the phone poll ---------------------------------------------------------
{
	no warnings 'redefine';
	my (@ingested, @touched);
	local *subs::device_setter = sub { return 'mobile' };
	local *subs::rightNow = sub { return $hour + 15 * $min };
	local *subs::sensor_phone_read = sub { return { ok => 1, values => [4321] } };
	local *subs::step_source_state_read = sub { return { counter => 4000, ts => $hour + 10 * $min } };
	local *subs::step_ingest = sub {
		my ($steps, $base, $opts) = @_;
		push @ingested, [ $steps, $base, $opts ];
		return 1;
	};
	local *subs::step_source_touch = sub { push @touched, [ @_ ]; return {} };
	my $r = subs::phone_steps_tick();
	ok($r->{'ok'}, 'a phone step reading is ingested');
	is(scalar @ingested, 1, 'one ingest for the reading');
	is($ingested[0][2]{'source'}, 'phone', 'named as the phone source');
	is($ingested[0][0][0]{'steps'}, 4321, 'carrying the cumulative counter');
	is($ingested[0][1], 4000, 'deltas against the counter the phone last reported');

	local *subs::sensor_phone_read = sub { return { error => 'timeout' } };
	my $miss = subs::phone_steps_tick();
	ok(!$miss->{'ok'}, 'a timed-out read is not ingested');
	is(scalar @ingested, 1, 'and calls step_ingest no further');
	is(scalar @touched, 1, 'it still touches the source state');
	is($touched[0][0], 'phone', 'for the phone source');
	is($touched[0][1], $hour + 15 * $min, 'at the check time');
}

# ---- the schedule, the wiring and the help ----------------------------------
my $defaults = read_file("$root/perl/gb/01_state_and_defaults.pl");
my $jobs     = read_file("$root/perl/utility_jobs.pl");
my $part05   = read_file("$root/lib/JawnOS/Manager/Part05.pm");
my $part17   = read_file("$root/lib/JawnOS/Manager/Part17.pm");
my $loader   = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $help_web = read_file("$root/perl/help/topics_web.pl");
my $help_feat = read_file("$root/perl/help/topics_features.pl");

like($defaults, qr/'phone_steps'\s*=>\s*\{\s*interval\s*=>\s*5\s*\*\s*60/,
	'the phone step poll is a five-minute utility job');
like($jobs, qr/\$gb::timeouts->\{'phone_steps'\}->\{'subroutine'\}/,
	'and has a utility subroutine attached');
like($part05, qr/step_appointment_union\(\$existing_step, \$app\)/,
	'appointment_writer merges a step row instead of inserting a twin');
like($part17, qr/step_appointment_union\(\$h, \$r\)/,
	'sync unions the two machines\' step rows');
like($loader, qr/JawnOS::Domain::Note' for qw\([^)]*\bstep_appointment_union\b/,
	'the step merge helpers are mapped to Domain::Note');
like($loader, qr/JawnOS::Domain::Sensors' for qw\([^)]*\bphone_steps_tick\b/,
	'the phone poll is mapped to Domain::Sensors');
like($help_web, qr/polled every five minutes/, 'the house help names the phone step poll');
like($help_feat, qr/phone step counter/, 'and the utility help names the job');

done_testing();
