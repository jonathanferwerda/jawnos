#!/usr/bin/perl
# tests-for: lib/JawnOS/Manager/Part09.pm
# covers:    a band can return one row fewer than the peer's map named because
#            the peer edited or deleted a row between the map and the read. The
#            map and the read are not atomic for ANY band - past or present - so
#            a short band read is soft everywhere: it is logged and the pull
#            carries on instead of aborting the remaining tables. A read that
#            truly failed (the batch is undef) still fails the pull. Appointments
#            compare by total row count when no peer baseline exists (their
#            server_time moves between hours on a re-stamp), so holding at least
#            the peer's count skips the band/whole read.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
require "$FindBin::Bin/../lib/JawnOS/Manager/Part09.pm";

subs::preload('sync_bucket_range');
subs::preload('sync_bucket_normalize');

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

# Appointments localise by the hour. `$PAST` is a closed band well behind the
# current one - the shape the Table actually failed on (band 498977, a yesterday
# hour), which the old open-band-only guard refused to forgive.
my $BAND = 3_600_000;
my $NOW  = ts(2026, 12, 4, 12, 30, 0);
my $OPEN = int($NOW / $BAND);
my $PAST = $OPEN - 3;

# One short table ('appointments') followed by a complete one ('notes'). Each
# walked band answers with three rows; the map's counts decide where the
# shortfall lands. Returns (status, sync, \%merged_by_table, \@log_lines).
#
#   past_short   the closed PAST band is short (the live failure)
#   open_short   the current OPEN band is short
#   failed_batch the first read returns no batch at all
sub run_pull {
	my ($mode) = @_;
	my $count = {
		past_short   => { $OPEN => 3, $PAST => 5 },
		open_short   => { $OPEN => 5, $PAST => 3 },
		failed_batch => { $OPEN => 3, $PAST => 3 },
		covered      => { $OPEN => 3, $PAST => 3 },
	}->{$mode};
	my $peer = 'e9ce731a06afcab8f8b4b502637a717d';
	my $me   = 'de3f1c63ba2b3cfe3910ad2742c5a556';
	my $calls = 0;
	my %merged;
	my @log;
	my $sync = bless {}, 'FakeSync';

	local $subs::sync_table_cache;
	$subs::sync_table_cache = undef;
	local *subs::sync_trace = sub { };
	local *subs::log_writer = sub { push @log, defined $_[0] ? $_[0] : '' };
	local *subs::signatorial_designer = sub { $me };
	local *subs::rightNow = sub { $NOW };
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
	local *subs::sync_table_list = sub { [ 'appointments', 'notes' ] };
	local *subs::sync_carry_tables = sub { [] };
	local *subs::sync_seen_get = sub { {} };
	local *subs::sync_seen_set = sub { };
	local *subs::sync_bucket_band_for = sub { $BAND };
	local *subs::sync_bucket_normalize = sub { $_[0] };
	local *subs::sync_table_buckets = sub {
		return { band => $BAND, buckets => {} } unless $mode eq 'covered';
		return { band => $BAND, buckets => {
			$OPEN      => { count => 20, sum => 20, max => 20 },
			$PAST      => { count => 20, sum => 20, max => 20 },
			$OPEN + 10 => { count => 20, sum => 20, max => 20 },
			$OPEN + 11 => { count => 20, sum => 20, max => 20 },
		} };
	};
	local *subs::sync_bucket_gaps = sub { [ $OPEN, $PAST ] };
	local *subs::sync_bucket_diff = sub { [ $OPEN, $PAST ] };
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
		my ($rm, $sig, $sec, $map_table) = @_;
		my ($open_n, $past_n) = ($map_table eq 'appointments')
			? ($count->{$OPEN}, $count->{$PAST})
			: (3, 3);
		# Four buckets so reading two of four is cheaper than a whole read.
		my %buckets = (
			$OPEN      => { count => $open_n, sum => $open_n, max => $open_n },
			$PAST      => { count => $past_n, sum => $past_n, max => $past_n },
			$OPEN + 10 => { count => 3, sum => 3, max => 3 },
			$OPEN + 11 => { count => 3, sum => 3, max => 3 },
		);
		return ({ band => $BAND, server_time => $NOW, buckets => \%buckets }, undef);
	};
	local *Manager::sync_rows_batch = sub {
		my ($rm, $sig, $sec, $q) = @_;
		return (undef, 'batch exploded') if ($mode eq 'failed_batch' && $q eq 'appointments');
		$calls++;
		my @rows = map { { uuid => chr(96 + $_) . $calls, server_time => $_ } } 1 .. 3;
		return ({ ok => 1, rows => \@rows, next => '', done => 1, wire_bytes => 10 }, undef);
	};
	local *Manager::merge_table_rows = sub {
		my ($ctx, $q, $next_row) = @_;
		my $n = 0;
		while (my $row = $next_row->()) { $n++ }
		$merged{$q} += $n;
		return (0, 0, undef);
	};

	my $c = bless {}, 'FakeC';
	my $params = {
		remote_signatorial => $peer,
		plan => { appointments => 0, notes => 0 },
		default_cut => 0,
		remote_digest => {
			appointments => { count => 20, sum => 20, max => 5 },
			notes => { count => 20, sum => 20, max => 5 },
		},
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
	return ($status, $sync, \%merged, \@log);
}

my ($status, $sync, $merged, $log) = run_pull('past_short');
is($status, 'done', 'a short band read in a closed PAST band is forgiven');
is($sync->{state}, 'done', 'the sync job completes instead of failing');
is($merged->{'appointments'}, 6, 'every row the past band did return was merged');
is($merged->{'notes'}, 6, 'and the remaining tables were not aborted');
like(join("\n", @{$log}), qr/short band read appointments: 6 of 8 band=\Q$PAST\E\b/,
	'and the log names the past band that moved under the map');
like(join("\n", @{$log}), qr/next pull reconciles/,
	'with the reason: the peer moved and the next pull reconciles');

($status, $sync, $merged, $log) = run_pull('open_short');
is($status, 'done', 'a short band read in the open band is forgiven too');
is($merged->{'notes'}, 6, 'and the remaining tables still run');
like(join("\n", @{$log}), qr/short band read appointments: 6 of 8 band=\Q$OPEN\E\b/,
	'and the log names the open band');

($status, $sync, $merged, $log) = run_pull('failed_batch');
is($status, 'failed', 'a failed batch read still fails the pull');
is($sync->{state}, 'failed', 'the sync job reports the failure');
like($sync->{note}, qr/^appointments: batch exploded/,
	'and names the failed read, not a short count');

# A machine holding at least the peer's number of appointments needs no band walk:
# the same rows sit in different hours on each side after a re-stamp.
($status, $sync, $merged, $log) = run_pull('covered');
is($status, 'done', 'a covered appointment table completes');
ok(!$merged->{'appointments'}, 'holding the peer count skips the whole appointment read');
like(join("\n", @{$log}), qr/sync bucket bootstrap appointments: moved=0/,
	'and the bootstrap compares appointments by total count');

done_testing();
