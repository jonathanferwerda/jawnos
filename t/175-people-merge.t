# tests-for: lib/JawnOS/Manager/Part17.pm
# covers:    a synced row is merged even when its table has no `timestamp`
#            column. `people` has none, and the merge used to gate the whole
#            write path on `timestamp`: every people row was read, reported as
#            merged, and silently dropped. A table that does have `timestamp`
#            (notes) keeps merging as before. An appointment's set autostop is
#            not erased by a newer peer row that carries no value. A refused
#            insert is also reported apart from a short read, so a carry stream
#            cannot call it done.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use Mojo::SQLite;

# A throwaway SQLite file installed as the holder, so the live database is
# never touched (the same shape t/164 uses for the settings merge).
my ($fh, $dbfile) = tempfile('jawnos-people-merge-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table people (uuid text, name text, privilege text, status text, '
	. 'created text, ost text, server_time text, app text)');
# A natural key the test can collide on, so an insert can be refused the way a
# damaged index refuses one.
$db->query('create unique index idx_people_name on people(name)');
$db->query('create table notes (uuid text, app text, text text, timestamp text, '
	. 'server_time text, ost text)');
$db->query('create table appointments (uuid text, app text, type text, subtype text, '
	. 'timestamp text, server_time text, stop_seen text, stop_timestamp text, '
	. 'duration text, autostop text, source_uuid text, app_uuid text, source text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (app text, context text, subcontext text, data text, '
	. 'device text, timestamp text, server_time text, uuid text, ost text)');
$db->query('create table remote_machines (uuid text, signatorial text, deletions text, server_time text, ost text)');
$db->query('create table sync_log (id integer primary key autoincrement, '
	. 'server_time text, signatorial text, tbl text, app text, uuid text, '
	. 'scope text, additional text, ost text)');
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
$subs::sync_table_cache = undef;

# The Manager part defines package Manager directly; requiring the file is
# enough (Manager.pm itself wants a live Mojolicious app).
require JawnOS::Manager::Part17;

my $device = &subs::device_setter();

# One row, driven through the same merge the sync uses. No `deletions`, no job.
sub merge_row {
	my ($table, $row) = @_;
	my $served = 0;
	my $next = sub { return $served++ ? undef : $row; };
	my $ctx = {
		configuration      => {},
		misc_settings      => {},
		device             => $device,
		deletions          => [],
		universal_settings => {},
		updateables        => [],
		sync_job           => undef,
		auuid              => 'test-auuid',
		colour             => '#000000',
	};
	return Manager::merge_table_rows($ctx, $table, $next, 1, 1, 1);
}

sub count_rows {
	my ($table, $where) = @_;
	return &subs::db_select($table, ['uuid'], $where)->hashes || [];
}

# `people` has no `timestamp` column. It used to be dropped before the insert.
my $short = merge_row('people', {
	uuid => 'person-1', name => 'Glen', privilege => '', status => 'active',
	created => '100', server_time => '100', ost => '100', app => 'glen',
});
is(scalar @{ count_rows('people', { uuid => 'person-1' }) }, 1,
	'a table without a timestamp column still merges its row');
is($short, 0, 'and the merge reports a complete table');

# The row is a normal row: a newer peer copy updates it in place.
merge_row('people', {
	uuid => 'person-1', name => 'Glen', privilege => 'citizen', status => 'active',
	created => '100', server_time => '200', ost => '200', app => 'glen',
});
my $updated = count_rows('people', { uuid => 'person-1' });
is(scalar @{$updated}, 1, 'a newer copy updates rather than duplicating');
is($updated->[0]->{'uuid'}, 'person-1', 'by uuid');

# A table that does carry `timestamp` keeps the old path.
merge_row('notes', {
	uuid => 'note-1', app => 'notes', text => 'peer copy',
	timestamp => '100', server_time => '100', ost => '100',
});
is(scalar @{ count_rows('notes', { uuid => 'note-1' }) }, 1,
	'a table with a timestamp still merges');

# A peer on newer code can carry a column this database has not been migrated
# for. The merge must drop the unknown column and land the row, not refuse the
# insert and pull the same batch again on every tick.
my $skewed = merge_row('people', {
	uuid => 'person-skewed', name => 'Skewed', privilege => '', status => 'active',
	created => '100', server_time => '400', ost => '400', app => 'glen',
	recorded => 'a column this database does not have',
});
is($skewed, 0, 'a row with an unknown column is not reported short');
is(scalar @{ count_rows('people', { uuid => 'person-skewed' }) }, 1,
	'and its known columns still merge');

# ---- a set autostop survives a newer peer row that lacks it ----------------
# The details bar's per-session switch is one column on a whole-row sync. A
# machine that never saw the switch can write the same session later (a stop,
# say) from its stale copy; that newer row must not erase the off here.
&subs::db_insert('appointments', {
	uuid => 'appt-off', app => 'urbaniak', type => 'start', subtype => 'navigation',
	timestamp => '1790000000000', server_time => '1790000000000',
	stop_seen => undef, autostop => 'off', ost => '1790000000000',
});
merge_row('appointments', {
	uuid => 'appt-off', app => 'urbaniak', type => 'stop', subtype => 'navigation',
	timestamp => '1790000000000', server_time => '1790000001000',
	stop_seen => 'yes', stop_timestamp => '1790000001000', duration => '-1000',
	autostop => undef, ost => '1790000001000',
});
my $settled = &subs::db_select('appointments', ['type', 'autostop'], { uuid => 'appt-off' })->hashes->[0];
is($settled->{'type'}, 'stop', 'the newer peer stop lands');
is($settled->{'autostop'}, 'off', 'but an empty value does not erase the set autostop');

# A newer non-empty value is a real choice (the person ticked it again).
merge_row('appointments', {
	uuid => 'appt-off', app => 'urbaniak', type => 'stop', subtype => 'navigation',
	timestamp => '1790000000000', server_time => '1790000002000',
	stop_seen => 'yes', stop_timestamp => '1790000002000', duration => '-2000',
	autostop => 'on', ost => '1790000002000',
});
my $ticked = &subs::db_select('appointments', ['autostop'], { uuid => 'appt-off' })->hashes->[0];
is($ticked->{'autostop'}, 'on', 'and a newer non-empty autostop still wins');

# ---- a v3 row stream still reports progress -------------------------------
# sync_rows_pull passes results_size 0: a row stream has no snapshot to size.
# The per-row yellow frame was gated on `$results_size > 1`, so a long merge
# sent one table frame and then nothing; the dot hid after 20 s while the start
# menu's polling card kept showing the job. The expected count is the
# denominator now, and every frame carries the ring's overall progress.
{
	my @frames;
	no warnings 'redefine';
	local *Websocket::send = sub { push @frames, $_[1] };
	my $clock = 1000;
	local *subs::rightNow = sub { return $clock += 1000 };
	my $served = 0;
	my $next = sub {
		return undef if $served >= 3;
		$served++;
		return { uuid => 'note-progress-' . $served, app => 'notes', text => 'row ' . $served,
			timestamp => '100', server_time => '10' . $served, ost => '100' };
	};
	my $ctx = {
		configuration      => {},
		misc_settings      => {},
		device             => $device,
		deletions          => [],
		universal_settings => {},
		updateables        => [],
		sync_job           => undef,
		auuid              => 'test-auuid',
		colour             => '#000000',
	};
	my $short = Manager::merge_table_rows($ctx, 'notes', $next, 0, 1, 1, 3);
	is($short, 0, 'a row-stream merge with no snapshot size completes');
	my @row_frames = grep { ref $_ eq 'HASH' && defined $_->{'yellow'} && $_->{'yellow'} =~ m{ / 3 } } @frames;
	ok(scalar @row_frames > 0, 'a row stream sends per-row progress frames');
	ok((grep { defined $_->{'progress'} } @row_frames), 'and each frame carries the ring progress');
}

# ---- a refused row is reported apart from a short read --------------------
# The row stream needs the difference: a refused insert on a carry stream is a
# failed merge and must not be reported as a finished pull, while a short read
# is the stream moving under the map. merge_table_rows answers both in list
# context, and scalar callers still get the boolean they always did.
{
	my $served = 0;
	my $next = sub {
		return $served++ ? undef : {
			uuid => 'person-2', name => 'Glen', privilege => '', status => 'active',
			created => '100', server_time => '300', ost => '300', app => 'glen',
		};
	};
	my $ctx = {
		configuration      => {},
		misc_settings      => {},
		device             => $device,
		deletions          => [],
		universal_settings => {},
		updateables        => [],
		sync_job           => undef,
		auuid              => 'test-auuid',
		colour             => '#000000',
	};
	my ($short, $errors, $first) = Manager::merge_table_rows($ctx, 'people', $next, 0, 1, 1, 1);
	ok($short, 'a refused row still makes the table short');
	is($errors, 1, 'and the merge reports how many rows were refused');
	like($first, qr/^person-2: /, 'the first refusal names the row');
	is(scalar @{ count_rows('people', { uuid => 'person-2' }) }, 0, 'and the refused row did not land');
}

done_testing();
