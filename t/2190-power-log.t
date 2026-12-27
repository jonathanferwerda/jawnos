#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/PowerLog.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Sync.pm lib/JawnOS/Domain/Embedded.pm database/schema.sql perl/gb/01_state_and_defaults.pl perl/jobs.pl scripts/power_log_retention.pl scripts/db_maintenance.pl
# covers:    the battery/power log: additive bucket building and coarsening,
#            the PPH history summary and takeoff marker, the 60s sample tick with
#            the version stamp, machine plan/screen fields and board rows, the
#            tiered retention (raw 7d, 15m 30d, 1h 90d, 6h 1y) and the standalone
#            retention script's dry-run/apply contract.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::SQLite;
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/PowerLog.pm";

my $DAY_MS = 86_400_000;
my $HOUR_MS = 3_600_000;
our $NOW = 1_800_000_000_000;

# --- pure bucket building and coarsening -------------------------------------
my $base = 1_799_971_200_000;
my @samples;
for my $i ( 0 .. 120 ) {
	push @samples, {
		device => 'SIG_TEST',
		device_name => 'test-host',
		kind => 'machine',
		version => '0.1.9999',
		at => $base + $i * 60_000,
		pct => 80 - $i / 60,
		status => 'discharging',
		screen_on => $i < 60 ? 1 : 0,
		webui_visible => $i < 30 ? 1 : 0,
		power_plan => $i < 60 ? 'balanced' : 'saver',
		power_source => 'battery',
		cpu_pct => 10 + ($i % 5),
		mem_pct => 40,
	};
}
my $b15 = subs::power_log_build_buckets(\@samples, '15m');
is(scalar @{$b15}, 9, 'two hours at a bucket boundary make nine 15m buckets');
is($b15->[0]{'tier'}, '15m', 'the tier is stamped');
is($b15->[0]{'version'}, '0.1.9999', 'the recording carries the JawnOS version');
is($b15->[0]{'uuid'}, subs::power_log_bucket_uuid('SIG_TEST', '15m', $base), 'the bucket uuid is deterministic');
is($b15->[0]{'kind'}, 'machine', 'the kind is carried');
ok(abs($b15->[-1]{'bucket_end'} - ($base + 8_100_000)) < 1, 'the last bucket ends at the next 15m mark');
is_deeply(decode_json($b15->[0]{'plan_seconds'}), { balanced => 840 }, 'the first 15m bucket is all balanced');

my $h15 = subs::power_log_history_summary($b15, $base, $base + 7_200_000);
is($h15->{'summary'}{'pph'}, 1, 'the overall rate is 1 percent per hour');
is($h15->{'summary'}{'pph_screen_on'}, 1, 'screen-on drain is 1 percent per hour');
is($h15->{'summary'}{'pph_screen_off'}, 1, 'screen-off drain is 1 percent per hour');
is($h15->{'summary'}{'pph_webui_on'}, 1, 'WebUI-visible drain is 1 percent per hour');
is($h15->{'summary'}{'pph_webui_off'}, 1, 'WebUI-hidden drain is 1 percent per hour');
is($h15->{'summary'}{'screen_on_hours'}, 1, 'one hour of screen-on time is counted');
is($h15->{'summary'}{'webui_on_hours'}, 0.5, 'half an hour of WebUI-visible time is counted');
ok(abs($h15->{'summary'}{'plan_seconds'}{'balanced'} - 3600) < 1, 'balanced plan time is one hour');
ok(abs($h15->{'summary'}{'plan_seconds'}{'saver'} - 3600) < 1, 'saver plan time is one hour');
is($h15->{'summary'}{'version'}, '0.1.9999', 'the summary names the recording version');

my $b1h = subs::power_log_coarsen_buckets($b15, '1h');
is(scalar @{$b1h}, 3, 'coarsening the boundary buckets gives three 1h buckets');
my $h1h = subs::power_log_history_summary($b1h, $base, $base + 7_200_000);
is($h1h->{'summary'}{'pph'}, 1, 'the 1h tier keeps the same additive rate');
is($h1h->{'summary'}{'drop_pct'}, $h15->{'summary'}{'drop_pct'}, 'the drop is not lost in coarsening');
is($h1h->{'summary'}{'samples'}, scalar(@samples), 'every raw sample is counted once');
ok(abs($h1h->{'summary'}{'plan_seconds'}{'balanced'} + $h1h->{'summary'}{'plan_seconds'}{'saver'} - 7200) < 1,
	'the plan seconds sum to two hours');
my $b6h = subs::power_log_coarsen_buckets($b1h, '6h');
is(scalar @{$b6h}, 1, 'coarsening two hours gives one 6h bucket');
is($b6h->[0]{'version'}, '0.1.9999', 'the newest version survives into the coarsest tier');
is($b6h->[0]{'samples'}, scalar(@samples), 'the 6h bucket carries every sample');

# A target bucket with no finer row at its own start is not rebuilt: an older
# target keeps its existing row instead of being overwritten with a partial sum.
my @partial = @{$b15}[1 .. $#{$b15}];
my $partial_1h = subs::power_log_coarsen_buckets(\@partial, '1h');
is(scalar @{$partial_1h}, 2, 'a partial finer set only rebuilds the targets it fully starts');
is($partial_1h->[0]{'bucket_start'}, $base + 3_600_000, 'the first partial target is skipped');

# --- the takeoff marker -------------------------------------------------------
my @week;
for my $h ( 0 .. 25 ) {
	my $pph = $h < 24 ? 2 : 5;
	push @week, {
		device => 'SIG_TEST', tier => '1h', bucket_start => $base + $h * $HOUR_MS,
		bucket_end => $base + ($h + 1) * $HOUR_MS, samples => 60, version => '0.1.9999',
		battery_start => 80, battery_end => 80 - $pph, battery_min => 80 - $pph, battery_max => 80,
		battery_avg => 80 - $pph / 2, span_hours => 1,
		drop_pct => $pph, discharge_hours => 1, charge_hours => 0, ac_hours => 0,
		screen_on_hours => 0, webui_on_hours => 0,
		discharge_screen_on => 0, discharge_screen_off => 1,
		discharge_webui_on => 0, discharge_webui_off => 1,
		drop_screen_on => 0, drop_screen_off => $pph,
		drop_webui_on => 0, drop_webui_off => $pph,
		cpu_avg => 5, cpu_max => 9, mem_avg => 40,
		plan_seconds => '{}', source_seconds => '{}',
	};
}
my $take = subs::power_log_history_summary(\@week, $base, $base + 26 * $HOUR_MS);
ok(ref $take->{'summary'}{'takeoff'} eq 'HASH', 'a sustained jump produces a takeoff marker');
is($take->{'summary'}{'takeoff'}{'at'}, $base + 24 * $HOUR_MS, 'takeoff marks the first elevated bucket');
is($take->{'summary'}{'takeoff'}{'baseline'}, 2, 'the baseline is the first day median');
is($take->{'summary'}{'takeoff'}{'pph'}, 5, 'the elevated rate is reported');
is($take->{'summary'}{'takeoff'}{'ratio'}, 2.5, 'the ratio is shown');
is(scalar @{$take->{'notable'}}, 1, 'one takeoff run is listed');

# --- the DB-backed tick, history, rollup and retention -----------------------
my $schema = read_file("$root/database/schema.sql");
my ($block) = $schema =~ /(-- Battery and power log.*)\z/s;
ok(defined $block, 'schema.sql carries the power log block');
my ($fh, $dbfile) = tempfile('jawnos-powerlog-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
foreach my $stmt ( split /;\s*\n/, $block ) {
	next unless $stmt =~ /create\s+(?:table|index)/i;
	$db->query($stmt);
}
my @st = stat($dbfile);
local $gb::database_holder = {
	server_time => $NOW,
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
local *subs::rightNow = sub { $NOW };
local *subs::jawn_version = sub { '0.1.9999' };
local *subs::signatorial_designer = sub { 'SIG_TEST' };
local *subs::machine_hostname = sub { 'test-host' };
local *subs::device_setter = sub { 'computer' };
local *subs::power_plan_valid = sub { my $p = shift; return (defined $p && $p =~ /^(?:auto|saver|balanced|performance)$/) ? 1 : 0; };
local *subs::cache_get = sub { undef };
local *subs::cache_set = sub { 1 };
local *subs::device_call = sub { { screen_on => 1, battery_saver => 0, thermal_status => 0 } };

# --- system_usage_sample: a reboot resets the /proc/stat counters --------------
{
	require "$root/lib/JawnOS/Domain/Embedded.pm";
	my $stored;
	my $writes = 0;
	my $clock = $NOW + 60_000;
	local *subs::rightNow = sub { $clock };
	local *subs::cache_get = sub { return ref $stored eq 'HASH' ? { %$stored } : undef };
	local *subs::cache_set = sub { my ($params, $data) = @_; $writes++; $stored = { %{$data || {}} }; return 1; };

	# A row saved before a reboot: its counters are larger than today's
	# /proc/stat, so the delta would be negative and the stale row kept forever.
	$stored = { at => $NOW, total => 9_000_000_000_000, idle => 8_000_000_000_000,
		scope => 'system', boot => 'pre-boot', pct => 0 };
	my $s1 = &subs::system_usage_sample();
	ok(defined $s1->{'cpu'}, 'a pre-boot cache row does not wedge the CPU sample at null');
	is($s1->{'cpu_scope'}, 'system', 'the CPU scope stays system');
	ok(defined $s1->{'cpu'} && $s1->{'cpu'} >= 0 && $s1->{'cpu'} <= 100, 'the reset sample is a percentage');
	ok($writes >= 1, 'the stale row is refreshed in the cache');
	ok(($stored->{'total'} || 0) < 9_000_000_000_000, 'the refreshed row holds the post-boot counter');
	if (-r '/proc/sys/kernel/random/boot_id') {
		open(my $boot_fh, '<', '/proc/sys/kernel/random/boot_id');
		my $current = <$boot_fh>;
		close $boot_fh;
		$current = '' unless defined $current;
		$current =~ s/^\s+|\s+$//g;
		is($stored->{'boot'}, $current, 'the refreshed row carries the current boot id');
	}

	# A changed boot id alone is a reboot too (counters that look forward).
	$writes = 0;
	$clock += 60_000;
	$stored = { at => $NOW, total => 1, idle => 0, scope => 'system', boot => 'a-different-boot', pct => 0 };
	my $s2 = &subs::system_usage_sample();
	ok(defined $s2->{'cpu'}, 'a changed boot id resets the CPU sample');
	ok($writes >= 1, 'and refreshes the cache row');
	ok(($stored->{'total'} || 0) > 1, 'with the current counter');
}

my $clicked = {};
sub subs::db_insert_ok { return 1; }
# db_insert/db_query are loaded by JawnOSTest's core; require them explicitly
# only if a fixture has not pulled the domain in yet.
require 'JawnOS/Domain/Key.pm' unless defined &subs::db_query;

my $r1 = subs::power_log_tick({
	device => 'SIG_TEST', device_name => 'test-host', version => '0.1.9999', now => $NOW,
	force => 1,
	battery => { percentage => 73, status => 'Discharging', source => 'sysfs', temperature => 30,
		voltage => 3.8, current => -500, power => 1.9 },
	usage => { cpu => 12, cpu_scope => 'system', mem => 45, cores => 4 },
	applied => { plan => 'saver', source => 'battery', limit => 70, boost => 1 },
	cpu => { governor => 'schedutil', epp => 'power', firmware_profile => 'low-power', temp_c => 42, fan_rpm => 0 },
	phone_state => {},
	webui_visible => 1,
});
ok($r1->{'inserted'}, 'the 60s tick inserts a machine sample');
my $raw = $db->query('select * from power_sample where device = ?', 'SIG_TEST')->hashes->[0];
is($raw->{'version'}, '0.1.9999', 'the raw sample carries the version stamp');
is($raw->{'pct'}, '73', 'the percentage is recorded');
is($raw->{'power_plan'}, 'saver', 'the laptop plan is recorded');
is($raw->{'power_source'}, 'battery', 'the source is recorded');
is($raw->{'plan_limit'}, '70', 'the plan limit is recorded');
is($raw->{'governor'}, 'schedutil', 'the governor is recorded');
is($raw->{'webui_visible'}, '1', 'the WebUI presence flag is recorded');
is($raw->{'screen_on'}, undef, 'a laptop has no phone screen flag');
is($raw->{'kind'}, 'machine', 'the row is a machine row');

my $r2 = subs::power_log_tick({
	device => 'SIG_TEST', device_name => 'test-host', version => '0.1.9999', now => $NOW + 30_000,
	battery => { percentage => 73, status => 'Discharging', source => 'sysfs' },
	usage => { cpu => 12, cpu_scope => 'system', mem => 45, cores => 4 },
	applied => { plan => 'saver', source => 'battery', limit => 70, boost => 1 },
	cpu => { governor => 'schedutil' },
	phone_state => {},
	webui_visible => 1,
});
is($r2->{'inserted'}, 0, 'a second tick within 60s in the same state is skipped');
is($r2->{'skipped'}, 'recent', 'and says why');
my $r3 = subs::power_log_tick({
	device => 'SIG_TEST', device_name => 'test-host', version => '0.1.9999', now => $NOW + 30_000,
	battery => { percentage => 73, status => 'Discharging', source => 'sysfs' },
	usage => { cpu => 12, cpu_scope => 'system', mem => 45, cores => 4 },
	applied => { plan => 'performance', source => 'battery', limit => 100, boost => 0 },
	cpu => { governor => 'schedutil' },
	phone_state => {},
	webui_visible => 1,
});
is($r3->{'inserted'}, 1, 'a plan change writes at once inside the minute');

my $phone = subs::power_log_tick({
	device => 'PHONE_TEST', device_name => 'pixel', version => '0.1.9999', now => $NOW,
	force => 1, kind => 'machine',
	battery => { percentage => 90, status => 'Discharging', source => 'bridge' },
	usage => { cpu => 4, cpu_scope => 'jawnos', mem => 51, cores => 8 },
	applied => {},
	cpu => {},
	phone_state => { screen_on => 1, battery_saver => 1, thermal_status => 0 },
	webui_visible => 0,
});
my $praw = $db->query('select * from power_sample where device = ?', 'PHONE_TEST')->hashes->[0];
is($praw->{'screen_on'}, '1', 'the phone screen state is recorded');
is($praw->{'battery_saver'}, '1', 'the battery saver state is recorded');
is($praw->{'thermal_status'}, '0', 'the thermal status is recorded');
is($praw->{'cpu_scope'}, 'jawnos', 'the phone CPU scope is kept');

my $board = subs::power_log_board_tick([
	{ chip_id => 'CHIP1', name => 'T-Watch', online => 1, battery => 64, status => 'Discharging',
		battery_mv => 3900, usage => { cpu => 5, mem => 20, cores => 1 } },
], { now => $NOW, version => '0.1.9999', force => 1 });
is($board->{'inserted'}, 1, 'a board row is logged');
my $braw = $db->query('select * from power_sample where device = ?', 'CHIP1')->hashes->[0];
is($braw->{'kind'}, 'board', 'the board row is marked as a board');
is($braw->{'version'}, '0.1.9999', 'the board row carries the version');
is($braw->{'pct'}, '64', 'the board charge is recorded');
is($braw->{'voltage'}, '3.9', 'the board millivolts become volts');

# Rollup: build 15m/1h/6h, then prune by the tier ages.
my $ret_now = $NOW + 1_500_000_000;
my $old_raw_at = $ret_now - 8 * $DAY_MS;
for my $i ( 0 .. 4 ) {
	subs::db_insert('power_sample', {
		device => 'RET_TEST', device_name => 'ret', kind => 'machine', version => '0.1.9',
		at => $old_raw_at + $i * 60_000, pct => 80 - $i, status => 'discharging',
		screen_on => 0, webui_visible => 0, power_plan => 'balanced', power_source => 'battery',
		cpu_pct => 10, mem_pct => 40,
		server_time => $ret_now, ost => $ret_now,
	});
}
subs::db_insert('power_sample', {
	device => 'RET_TEST', device_name => 'ret', kind => 'machine', version => '0.1.9',
	at => $ret_now - 30 * 60_000, pct => 70, status => 'discharging',
	screen_on => 0, webui_visible => 0, power_plan => 'balanced', power_source => 'battery',
	cpu_pct => 10, mem_pct => 40,
	server_time => $ret_now, ost => $ret_now,
});
sub mk_bucket {
	my ($tier, $start) = @_;
	return {
		device => 'RET_TEST', device_name => 'ret', kind => 'machine', version => '0.1.9',
		tier => $tier, bucket_start => $start, bucket_end => $start + subs::power_log_tier_ms($tier),
		samples => 1, battery_start => 50, battery_end => 49, battery_min => 49, battery_max => 50,
		battery_avg => 49.5, span_hours => 1, drop_pct => 1, discharge_hours => 1,
		charge_hours => 0, ac_hours => 0, screen_on_hours => 0, webui_on_hours => 0,
		discharge_screen_on => 0, discharge_screen_off => 1, discharge_webui_on => 0, discharge_webui_off => 1,
		drop_screen_on => 0, drop_screen_off => 1, drop_webui_on => 0, drop_webui_off => 1,
		cpu_avg => 10, cpu_max => 10, mem_avg => 40, plan_seconds => '{"balanced":3600}',
		source_seconds => '{"battery":3600}',
	};
}
my %keep = (
	'15m_kept' => [ '15m', $ret_now - 20 * $DAY_MS ],
	'15m_old' => [ '15m', $ret_now - 31 * $DAY_MS ],
	'1h_kept' => [ '1h', $ret_now - 60 * $DAY_MS ],
	'1h_old' => [ '1h', $ret_now - 95 * $DAY_MS ],
	'6h_kept' => [ '6h', $ret_now - 200 * $DAY_MS ],
	'6h_old' => [ '6h', $ret_now - 366 * $DAY_MS ],
);
foreach my $k ( keys %keep ) {
	my ($tier, $start) = @{$keep{$k}};
	my $b = mk_bucket($tier, $start);
	$b->{'bucket_start'} = $start;
	subs::power_log_upsert_bucket($b);
}
my $maint = subs::power_log_maintenance({ now => $ret_now });
ok($maint->{'ok'}, 'the maintenance pass succeeds');
is($maint->{'rollup'}{'raw_rows'} > 0, 1, 'it read the raw rows before pruning');
is($db->query('select count(*) as c from power_sample where device = ? and cast(at as integer) < ?', 'RET_TEST', $ret_now - 7 * $DAY_MS)->hashes->[0]->{'c'},
	0, 'raw samples older than 7 days are removed');
is($db->query('select count(*) as c from power_sample where device = ?', 'RET_TEST')->hashes->[0]->{'c'},
	1, 'the recent raw sample stays');
my $built15 = $db->query("select count(*) as c from power_bucket where device = 'RET_TEST' and tier = '15m' and bucket_start = ?",
	subs::power_log_bucket_start($old_raw_at, 900_000))->hashes->[0]->{'c'};
is($built15, 1, 'the 15m bucket for the old raw rows survives their delete');
is($db->query("select count(*) as c from power_bucket where device = 'RET_TEST' and tier = '15m' and cast(bucket_start as integer) = ?", $ret_now - 20 * $DAY_MS)->hashes->[0]->{'c'},
	1, 'a 20-day 15m bucket is kept');
is($db->query("select count(*) as c from power_bucket where device = 'RET_TEST' and tier = '15m' and cast(bucket_start as integer) = ?", $ret_now - 31 * $DAY_MS)->hashes->[0]->{'c'},
	0, 'a 31-day 15m bucket is deleted');
is($db->query("select count(*) as c from power_bucket where device = 'RET_TEST' and tier = '1h' and cast(bucket_start as integer) = ?", $ret_now - 60 * $DAY_MS)->hashes->[0]->{'c'},
	1, 'a 60-day 1h bucket is kept');
is($db->query("select count(*) as c from power_bucket where device = 'RET_TEST' and tier = '1h' and cast(bucket_start as integer) = ?", $ret_now - 95 * $DAY_MS)->hashes->[0]->{'c'},
	0, 'a 95-day 1h bucket is deleted');
is($db->query("select count(*) as c from power_bucket where device = 'RET_TEST' and tier = '6h' and cast(bucket_start as integer) = ?", $ret_now - 200 * $DAY_MS)->hashes->[0]->{'c'},
	1, 'a 200-day 6h bucket is kept');
is($db->query("select count(*) as c from power_bucket where device = 'RET_TEST' and tier = '6h' and cast(bucket_start as integer) = ?", $ret_now - 366 * $DAY_MS)->hashes->[0]->{'c'},
	0, 'a 366-day 6h bucket is deleted');

my $hist = subs::power_log_history('RET_TEST', { from => $ret_now - 7 * $DAY_MS, to => $ret_now, tier => '15m' });
ok($hist->{'ok'}, 'the history read answers');
is($hist->{'tier'}, '15m', 'the requested tier is used');
ok(ref $hist->{'buckets'} eq 'ARRAY' && scalar @{$hist->{'buckets'}} >= 1, 'it returns buckets');
is($hist->{'summary'}{'version'}, '0.1.9', 'the summary names the version');

# The standalone retention script: a dry run deletes nothing, --apply prunes.
my ($sfh, $sdb) = tempfile('jawnos-powerlog-script-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $sfh;
my $snow = int(time() * 1000);
my $ssql = Mojo::SQLite->new('sqlite:' . $sdb);
my $sdbh = $ssql->db;
foreach my $stmt ( split /;\s*\n/, $block ) {
	next unless $stmt =~ /create\s+(?:table|index)/i;
	$sdbh->query($stmt);
}
$sdbh->query('insert into power_sample (uuid, device, kind, version, at, pct, status) values (?,?,?,?,?,?,?)',
	'old1', 'SCRIPT', 'machine', '0.1.9', $snow - 8 * $DAY_MS, 80, 'discharging');
$sdbh->query('insert into power_sample (uuid, device, kind, version, at, pct, status) values (?,?,?,?,?,?,?)',
	'new1', 'SCRIPT', 'machine', '0.1.9', $snow - 60_000, 70, 'discharging');
$sdbh->query("insert into power_bucket (uuid, device, kind, version, tier, bucket_start, bucket_end, samples) values (?,?,?,?,?,?,?,?)",
	'old6', 'SCRIPT', 'machine', '0.1.9', '6h', $snow - 366 * $DAY_MS, $snow - 366 * $DAY_MS + 21_600_000, 1);
my $run_script = sub {
	my (@args) = @_;
	my $out = '';
	open(my $fh, '-|', $^X, "$root/scripts/power_log_retention.pl", @args) or die "start script: $!";
	local $/;
	$out = <$fh> // '';
	close $fh;
	my $rc = $? >> 8;
	return ($rc, $out);
};
my ($rc_dry, $out) = $run_script->('--db', $sdb, '--dry-run', '--json');
is($rc_dry, 0, 'the standalone script dry run succeeds');
my $dry = eval { decode_json($out) };
ok(ref $dry eq 'HASH' && $dry->{'apply'} == 0, 'the dry run reports apply false');
is($sdbh->query("select count(*) as c from power_sample where uuid = 'old1'")->hashes->[0]->{'c'}, 1,
	'a dry run deletes nothing');
my ($rc_apply, $out2) = $run_script->('--db', $sdb, '--apply', '--json');
is($rc_apply, 0, 'the standalone script apply succeeds');
my $applied = eval { decode_json($out2) };
ok(ref $applied eq 'HASH' && $applied->{'apply'} == 1, 'the apply reports apply true');
is($sdbh->query("select count(*) as c from power_sample where uuid = 'old1'")->hashes->[0]->{'c'}, 0,
	'--apply deletes the 8-day raw row');
is($sdbh->query("select count(*) as c from power_sample where uuid = 'new1'")->hashes->[0]->{'c'}, 1,
	'--apply keeps the recent raw row');
is($sdbh->query("select count(*) as c from power_bucket where uuid = 'old6'")->hashes->[0]->{'c'}, 0,
	'--apply deletes the 366-day 6h bucket');

# --- wiring -------------------------------------------------------------------
my $mig = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
my $forbid = read_file("$root/perl/gb/01_state_and_defaults.pl");
my $sync = read_file("$root/lib/JawnOS/Domain/Sync.pm");
my $jobs = read_file("$root/perl/jobs.pl");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $embedded = read_file("$root/lib/JawnOS/Domain/Embedded.pm");
like($schema, qr/CREATE TABLE IF NOT EXISTS power_sample/, 'schema.sql creates power_sample');
like($schema, qr/CREATE TABLE IF NOT EXISTS power_bucket/, 'schema.sql creates power_bucket');
like($schema, qr/CREATE TABLE IF NOT EXISTS webui_presence/, 'schema.sql creates webui_presence');
like($mig, qr/create table if not exists power_sample/, 'Migrations creates power_sample');
like($mig, qr/create table if not exists power_bucket/, 'Migrations creates power_bucket');
like($forbid, qr/'power_sample'/, 'power_sample is local-only in the forbidden list');
like($forbid, qr/'webui_presence'/, 'webui_presence is local-only in the forbidden list');
like($sync, qr/power_bucket/, 'power_bucket rides the sync carry list');
like($jobs, qr/'power log', first => 30, every => 60/, 'the 60s power log loop rides slow loops');
like($jobs, qr/'power log rollup', first => 45, every => 3600/, 'the hourly rollup loop rides slow loops');
like($loader, qr/JawnOS::Domain::PowerLog/, 'Loader registers PowerLog');
like($embedded, qr/power_log_board_tick/, 'house_levels_sync logs boards');

done_testing();
