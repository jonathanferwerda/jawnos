# tests-for: lib/JawnOS/Domain/Note.pm lib/JawnOS/Domain/Loader.pm scripts/steps_repair.pl
# covers:    steps_repair_plan rebuilds phone spans from the counter sequence,
#            drops the hourly rows left empty, keeps watch spans, splits a
#            corrected span across the hour boundaries and marks the rewritten
#            rows; steps_repair_apply writes the plan; a second run is idle

use strict;
use warnings;
use utf8;
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use JawnOSTest;

subs::preload('steps_repair_plan');
subs::preload('steps_repair_apply');
subs::preload('step_spans_measures');
subs::preload('step_spans_merge');
subs::preload('step_spans_decode');
subs::preload('step_bucket_ms');
subs::preload('step_appointment_uuid');
subs::preload('_step_split_into_buckets');

my $root = root();
my $hour = 1797638400000;
my $min  = 60000;
my $app  = 'jon_ferwerda';

package FakeStepsRows;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return $_[0]->{'rows'} }
package main;

sub step_row {
	my ($bucket, $spans, %opt) = @_;
	my $uuid = $opt{'uuid'} || subs::step_appointment_uuid($app, $bucket);
	return {
		app => $app,
		uuid => $uuid,
		type => 'measure',
		subtype => 'steps',
		timestamp => $bucket,
		data => encode_json({ step_spans => $spans }),
		measures => encode_json(subs::step_spans_measures($spans, $bucket)),
		warranty => '2113263317000',
	};
}

sub phone { my ($from, $to, $steps) = @_; return { source => 'phone', from => $from, to => $to, steps => $steps } }
sub watch { my ($from, $to, $steps) = @_; return { source => 'watch', from => $from, to => $to, steps => $steps } }

sub rows_from_actions {
	my ($rows, $plan) = @_;
	my %by_uuid = map { $_->{'uuid'} => { %$_ } } @{$rows};
	foreach my $a ( @{ $plan->{'actions'} } ) {
		next unless $a->{'action'} eq 'update' || $a->{'action'} eq 'insert';
		$by_uuid{ $a->{'uuid'} } = {
			app => $a->{'app'}, uuid => $a->{'uuid'}, type => 'measure', subtype => 'steps',
			timestamp => $a->{'bucket'}, data => $a->{'data'}, measures => $a->{'measures'},
			warranty => $a->{'warranty'},
		};
	}
	foreach my $a ( @{ $plan->{'actions'} } ) {
		delete $by_uuid{ $a->{'uuid'} } if $a->{'action'} eq 'delete';
	}
	return [ values %by_uuid ];
}

sub with_plan_mocks {
	my ($rows, $code) = @_;
	no warnings 'redefine';
	local *subs::db_query = sub { return FakeStepsRows->new([ map { { %$_ } } @{$rows} ]) };
	local *subs::rightNow = sub { return $hour + 5 * 3600 * 1000 };
	local *subs::setting_grabber = sub { return '-10y' };
	local *subs::ago_calc = sub { my ($spec, $now) = @_; return $now + 10 * 365 * 86400 * 1000 };
	return $code->();
}

sub plan_for {
	my ($rows, %opt) = @_;
	return with_plan_mocks($rows, sub { return subs::steps_repair_plan({ since => $opt{'since'} }) });
}

# --- an empty table plans nothing -------------------------------------------
{
	my $plan = plan_for([]);
	is(scalar @{ $plan->{'actions'} }, 0, 'no step rows means no repair actions');
	is($plan->{'summary'}{'artifacts'}, 0, 'and no artifacts');
}

# --- a baseline counter, a normal stretch and a boundary-crossing reset ------
my $h1 = $hour + 3600000;
my $h2 = $h1 + 3600000;
my $baseline = phone($hour + 10 * $min, $hour + 11 * $min, 1000);
my $normal1 = phone($h1 + 5 * $min, $h1 + 10 * $min, 100);
my $tail = phone($h2 - 40 * 1000, $h2, 1200);
my $head = phone($h2, $h2 + 20 * 1000, 800);
my $normal2 = phone($h2 + 20 * 1000, $h2 + 5 * $min, 30);
my $w1 = watch($h1 + 20 * $min, $h1 + 21 * $min, 20);
my $w2 = watch($h2 + $min, $h2 + 2 * $min, 15);
my $rows = [
	step_row($hour, [ $baseline ]),
	step_row($h1, [ $normal1, $w1, $tail ]),
	step_row($h2, [ $head, $normal2, $w2 ]),
];
my $plan = plan_for($rows);
is($plan->{'summary'}{'artifacts'}, 3, 'the baseline and the two halves of the crossing artifact are found');
my %act = map { $_->{'bucket'} => $_ } @{ $plan->{'actions'} };
is($act{$hour}{'action'}, 'delete', 'the baseline-only hour is removed');
is($act{$h1}{'action'}, 'update', 'the hour with walking and a reset is updated');
is($act{$h2}{'action'}, 'update', 'and so is the next hour');
my $new1 = decode_json($act{$h1}{'data'});
my $new2 = decode_json($act{$h2}{'data'});
ok($new1->{'repaired'}{'phone'}, 'the rewritten row carries the phone repair mark');
ok($new2->{'repaired'}{'phone'}, 'both rewritten rows carry it');
my $sum1 = 0; $sum1 += $_->{'steps'} for grep { $_->{'source'} eq 'phone' } @{ $new1->{'step_spans'} };
my $sum2 = 0; $sum2 += $_->{'steps'} for grep { $_->{'source'} eq 'phone' } @{ $new2->{'step_spans'} };
is($sum1 + $sum2, 1030, 'the rebuilt phone steps are the counter deltas, not the full counter');
my @watch1 = grep { $_->{'source'} eq 'watch' } @{ $new1->{'step_spans'} };
is(scalar @watch1, 1, 'the watch span stays in the rewritten hour');
is($watch1[0]{'steps'}, 20, 'with its steps');
is($plan->{'summary'}{'phone_after'}, 1030, 'the summary reports the rebuilt phone total');

# --- the repair is idle when run again --------------------------------------
my $again = plan_for(rows_from_actions($rows, $plan));
is(scalar @{ $again->{'actions'} }, 0, 'a second pass over repaired rows changes nothing');

# --- --since leaves the older row alone but still uses its counter ----------
my $since_plan = plan_for($rows, since => $h1);
my @since_buckets = sort { $a <=> $b } map { $_->{'bucket'} } @{ $since_plan->{'actions'} };
is_deeply(\@since_buckets, [ $h1, $h2 ], 'a since bound skips the older bucket but keeps later repairs');

# --- a corrected span crossing an empty hour inserts that hour --------------
{
	my $base = phone($hour + 10 * $min, $hour + 11 * $min, 1000);
	my $later = phone($h1 + 2 * 3600000 + 10 * $min, $h1 + 2 * 3600000 + 11 * $min, 1500);
	my $two_rows = [ step_row($hour, [ $base ]), step_row($h1 + 2 * 3600000, [ $later ]) ];
	my $p = plan_for($two_rows);
	my %acts = map { $_->{'action'} . ':' . $_->{'bucket'} => $_ } @{ $p->{'actions'} };
	my $empty_hour = $hour + 3600000;
	ok($acts{'insert:' . $empty_hour}, 'the empty hour the corrected span crosses is inserted');
	is($acts{'insert:' . $empty_hour}{'uuid'}, subs::step_appointment_uuid($app, $empty_hour), 'with the hourly step uuid');
	my $after = 0;
	foreach my $a ( @{ $p->{'actions'} } ) {
		next unless $a->{'data'};
		my $d = decode_json($a->{'data'});
		$after += $_->{'steps'} for grep { $_->{'source'} eq 'phone' } @{ $d->{'step_spans'} };
	}
	is($after, 500, 'and the rebuilt steps keep only the counter increase past the baseline');
}

# --- apply writes updates, inserts and deletes with a tombstone --------------
{
	my $base = phone($hour + 10 * $min, $hour + 11 * $min, 1000);
	my $later = phone($h1 + 10 * $min, $h1 + 11 * $min, 1400);
	my $apply_rows = [ step_row($hour, [ $base ]), step_row($h1, [ $later ]) ];
	my (@updates, @inserts, @deletes, @tombstones, @rollups);
	my $apply_plan;
	with_plan_mocks($apply_rows, sub {
		my $plan = subs::steps_repair_plan({});
		local *subs::db_update = sub { push @updates, [ @_ ]; return 1 };
		local *subs::db_insert = sub { push @inserts, [ @_ ]; return 1 };
		local *subs::db_delete = sub { push @deletes, [ @_ ]; return 1 };
		local *subs::deletion_registration_many = sub { push @tombstones, [ @_ ]; return 1 };
		local *subs::rollup_refresh = sub { push @rollups, [ @_ ]; return { ok => 1 } };
		$apply_plan = subs::steps_repair_apply({ apply => 1 });
	});
	ok($apply_plan->{'applied'} > 0, 'apply reports the rows it wrote');
	is(scalar @updates, 2, 'both hourly rows are updated');
	is(scalar @inserts, 0, 'no row needs inserting when both hours existed');
	is(scalar @deletes, 0, 'and none is deleted');
	ok(scalar @rollups >= 1, 'the daily rollup is refreshed');
	is($updates[0][1]{'seen'}, 'yes', 'an updated row is marked seen');
	ok(defined $updates[0][1]{'server_time'}, 'and gets a fresh server time so sync pulls it');
}

# --- apply deletes an emptied hour with a tombstone and inserts a crossed one -
{
	my $base = phone($hour + 10 * $min, $hour + 11 * $min, 1000);
	my $later = phone($h2 + 10 * $min, $h2 + 11 * $min, 1500);
	my $apply_rows = [ step_row($hour, [ $base ]), step_row($h2, [ $later ]) ];
	my (@updates, @inserts, @deletes, @tombstones);
	with_plan_mocks($apply_rows, sub {
		local *subs::db_update = sub { push @updates, [ @_ ]; return 1 };
		local *subs::db_insert = sub { push @inserts, [ @_ ]; return 1 };
		local *subs::db_delete = sub { push @deletes, [ @_ ]; return 1 };
		local *subs::deletion_registration_many = sub { push @tombstones, [ @_ ]; return 1 };
		local *subs::rollup_refresh = sub { return { ok => 1 } };
		subs::steps_repair_apply({ apply => 1 });
	});
	is(scalar @inserts, 1, 'the empty crossed hour is inserted');
	is($inserts[0][1]{'subtype'}, 'steps', 'as a steps measure');
	is($inserts[0][1]{'type'}, 'measure', 'of a measure row');
	is($inserts[0][1]{'timestamp'}, $h1, 'anchored to that hour');
	ok(scalar @updates >= 1, 'the rows on either side are updated');
	is(scalar @deletes, 0, 'and nothing is deleted while the corrected span still covers those hours');

	my $empty_rows = [ step_row($hour, [ phone($hour + 10 * $min, $hour + 11 * $min, 1000) ]) ];
	my (@d_updates, @d_deletes, @d_tombstones);
	with_plan_mocks($empty_rows, sub {
		local *subs::db_update = sub { push @d_updates, [ @_ ]; return 1 };
		local *subs::db_insert = sub { return 1 };
		local *subs::db_delete = sub { push @d_deletes, [ @_ ]; return 1 };
		local *subs::deletion_registration_many = sub { push @d_tombstones, [ @_ ]; return 1 };
		local *subs::rollup_refresh = sub { return { ok => 1 } };
		subs::steps_repair_apply({ apply => 1 });
	});
	is(scalar @d_deletes, 1, 'a baseline-only hour is deleted');
	is(scalar @d_tombstones, 1, 'and its deletion is registered as a tombstone');
	is($d_tombstones[0][0][0]{'table'}, 'appointments', 'for the appointments table');
	is($d_tombstones[0][0][0]{'scope'}, 'single', 'as a single-row tombstone');
}

# --- the script is dry-run by default --------------------------------------
my $script = read_file("$root/scripts/steps_repair.pl");
like($script, qr/my \$apply = 0;/, 'the repair script defaults to dry run');
like($script, qr/--apply/, 'and names the flag that writes');
like($script, qr/subs::steps_repair_apply/, 'driving the planner and applier');

done_testing();
