# tests-for: lib/JawnOS/Manager/Part09.pm
# covers:    a band the peer is still writing may return one row fewer than the
#            map counted, because the row moved between the map and the band
#            read. That is the open hour, not a lost read: it is logged and the
#            pull carries on. The same shortfall in a closed band still fails the
#            pull, because a closed band cannot change under the walk.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
require "$FindBin::Bin/../lib/JawnOS/Manager/Part09.pm";

# The helper reaches the domain through subs::sync_bucket_range; preload it so
# the unit assertions below exercise the real band arithmetic.
subs::preload('sync_bucket_range');
subs::preload('sync_bucket_normalize');

# ---------------------------------------------------------------------------
# Unit: which band does a short read belong to?
# ---------------------------------------------------------------------------
# Appointments (and the durable settings map) localise by the hour.
my $band = 3_600_000;
my $now  = ts(2026, 12, 4, 12, 30, 0);
my $open = int($now / $band);

my ($from, $to) = subs::sync_bucket_range($band, $open);
cmp_ok($from, '<=', $now, 'sanity: the open band starts at or before now');
cmp_ok($to,   '>',  $now, 'sanity: the open band ends after now');

ok($Manager::sync_band_short_open->($band, $open, $now),
	'a short read in the band that holds now is the open band (not fatal)');
ok(!$Manager::sync_band_short_open->($band, $open - 1, $now),
	'the same short read in the previous band is a closed band (fatal)');
ok(!$Manager::sync_band_short_open->($band, $open + 1, $now),
	'a short read in the next band is not open yet (fatal)');

# Boundaries: a band is half-open, [start, start + band).
my $start = $open * $band;
ok($Manager::sync_band_short_open->($band, $open, $start),
	'now exactly at the band start is still the open band');
ok(!$Manager::sync_band_short_open->($band, $open, $start - 1),
	'one millisecond before the band start belongs to the closed previous band');
ok($Manager::sync_band_short_open->($band, $open, $start + $band - 1),
	'one millisecond before the band ends is still open');
ok(!$Manager::sync_band_short_open->($band, $open, $start + $band),
	'the next band start is not this band');

# Defensive: a missing band number or clock is never called open.
ok(!$Manager::sync_band_short_open->($band, undef, $now), 'no band number is not open');
ok(!$Manager::sync_band_short_open->($band, $open, undef), 'no clock is not open');

# ---------------------------------------------------------------------------
# Behaviour: the pull forgives a shortfall only in the open band.
# ---------------------------------------------------------------------------
package FakeSync;
sub done { my ($s, $state, $note) = @_; $s->{'state'} = $state; $s->{'note'} = $note; }
package main;

sub fake_result {
	my (@rows) = @_;
	return bless { rows => \@rows }, 'FakeResults';
}
package FakeResults;
sub hashes { return $_[0]->{rows}; }
sub hash { return $_[0]->{rows}[0]; }
package main;

# One table, two walked bands. Each band answers with three rows. The map names
# five in the open band; the closed band matches unless the test moves the
# shortfall there. Returns (status, sync, band_calls, merged).
sub run_pull {
	my ($closed_short) = @_;
	my $band = 3_600_000;
	my $now   = ts(2026, 12, 4, 12, 30, 0);
	my $open  = int($now / $band);
	my $old   = $open - 3;
	my %count = ($open => 5, $old => ($closed_short ? 5 : 3));
	my $peer = 'e9ce731a06afcab8f8b4b502637a717d';
	my $me   = 'de3f1c63ba2b3cfe3910ad2742c5a556';
	my ($band_calls, $merged) = (0, 0);
	my $seen_map;
	my $sync = bless {}, 'FakeSync';

	local $subs::sync_table_cache;
	$subs::sync_table_cache = undef;
	local *subs::sync_trace = sub { };
	local *subs::log_writer = sub { };
	local *subs::signatorial_designer = sub { $me };
	local *subs::rightNow = sub { $now };
	local *subs::random_string_creator = sub { 'TRACE' };
	local *subs::session_suds = sub { 'suds' };
	local *subs::suds_grabber = sub { 'suds' };
	local *subs::decrypter = sub { 'secret' };
	local *subs::device_setter = sub { 'controller' };
	local *subs::db_query = sub { return fake_result() };
	local *subs::db_select = sub {
		my ($q) = @_;
		return fake_result({ credential => 'cred' }) if $q eq 'security';
		return fake_result();
	};
	local *subs::sync_table_list = sub { [ 'appointments' ] };
	local *subs::sync_carry_tables = sub { [] };
	local *subs::sync_seen_get = sub { {} };
	local *subs::sync_seen_set = sub { $seen_map = $_[1] };
	local *subs::sync_bucket_band_for = sub { $band };
	local *subs::sync_bucket_normalize = sub { $_[0] };
	local *subs::sync_table_buckets = sub { { band => $band, buckets => {} } };
	local *subs::sync_bucket_gaps = sub { [ $open, $old ] };
	local *subs::sync_bucket_diff = sub { [ $open, $old ] };
	# Do not stub sync_bucket_range: the helper must see the real band maths.
	local *subs::sync_job_step = sub { };
	local *subs::sync_resume_get = sub { undef };
	local *subs::sync_resume_clear = sub { };
	local *subs::sync_resume_put = sub { };
	local *subs::sync_table_complete = sub { 1 };
	local *subs::db_insert = sub { 1 };
	local *subs::db_update = sub { 1 };
	local *subs::sync_backoff_active = sub { 0 };
	local *subs::sync_backoff_clear = sub { };
	local *subs::sync_bands_complete = sub { 0 };
	local *subs::data_size = sub { '1 KB' };
	local *Manager::update_database = sub { };
	local *Manager::misc_setting_list = sub { [] };
	local *Manager::merge_finish = sub { };
	local *Manager::sync_buckets_batch = sub {
		# Four buckets so the walk (two of four) is cheaper than a whole read.
		my %buckets = (
			$open      => { count => $count{$open}, sum => $count{$open}, max => $count{$open} },
			$old       => { count => $count{$old},  sum => $count{$old},  max => $count{$old} },
			$open + 10 => { count => 3, sum => 3, max => 3 },
			$open + 11 => { count => 3, sum => 3, max => 3 },
		);
		return ({ band => $band, server_time => $now, buckets => \%buckets }, undef);
	};
	local *Manager::sync_rows_batch = sub {
		$band_calls++;
		my @rows = map { { uuid => chr(96 + $_) . $band_calls, server_time => $_ } } 1 .. 3;
		return ({ ok => 1, rows => \@rows, next => '', done => 1, wire_bytes => 10 }, undef);
	};
	local *Manager::merge_table_rows = sub {
		my ($ctx, $q, $next_row) = @_;
		while (my $row = $next_row->()) { $merged++ }
		return (0, 0, undef);
	};

	my $c = bless {}, 'FakeC';
	my $params = {
		remote_signatorial => $peer,
		plan => { appointments => 0 },
		default_cut => 0,
		remote_digest => { appointments => { count => 20, sum => 20, max => 5 } },
		gimme => 0,
		database => 'sandbox.db',
	};
	my $remote = {
		manager => 'https://192.0.2.1:3000',
		manager_verified => 1,
		signatorial => $peer,
		deletions => '[]',
		data => { manager_colour => 'blue', device => 'computer' },
	};
	my $status = Manager::sync_rows_pull($c, $params, $sync, 'job-1', $remote, 'auuid');
	return ($status, $sync, $band_calls, $merged);
}

my ($status, $sync, $band_calls, $merged) = run_pull(0);
is($status, 'done', 'a short read confined to the open band does not fail the pull');
is($sync->{state}, 'done', 'the sync job completes');
ok($band_calls >= 2, 'the walk still read every band');
is($merged, 6, 'every row that arrived was merged');

($status, $sync, $band_calls, $merged) = run_pull(1);
is($status, 'failed', 'the same short read in a closed band still fails the pull');
is($sync->{state}, 'failed', 'the sync job reports the failure');
like($sync->{note}, qr/^appointments: short band read: 6 of 10/,
	'and names the table and the count it fell short of');

done_testing();
