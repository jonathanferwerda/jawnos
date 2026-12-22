# tests-for: database/schema.sql lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Hang.pm lib/JawnOS/Domain/Appointment.pm lib/JawnOS/Domain/Sync.pm lib/JawnOS/Controller/manager_misc7.pm lib/JawnOS/Controller/manager_misc12.pm templates/apps/clothesline/settings.html.ep public/js/chunks/printer_common.js perl/Alarm.pl perl/utility_jobs.pl lib/JawnOS/Domain/Loader.pm scripts/clothesline_audit.pl
# covers:    clothesline_opens records one row per pill opened from the rail: the
#            app, the moment, and the head position the person was looking at, so
#            the audit can pair shown with taken (the press is an appointment
#            with source press/nfc). The table arrives both ways - schema.sql for
#            a fresh database, update_database for an existing one - is indexed
#            for the app read, the day read and the warranty cull, rides the sync
#            rail, and expires with the same month as the window events. The
#            helper reads the last hung head for the rank, tolerates a missing
#            table and a blank app, and never dies a request. The anticipatory
#            settings dialog runs a self-test over the opens and their presses,
#            and says when the alphabetical rest is doing the work instead. A
#            head position stays while its opened pills land clearly more often
#            as the rest does, not at a fixed 80%; a navigation-automation row
#            is not a press. The clothesline utility banks a 90-day second-order
#            predictor and the press reads that cache.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Time::Local ();
use JSON::PP ();
use RepoSource;
use JawnOSTest;

my $root = repo_root();

my @want_columns = qw(
	uuid app timestamp rank wave lead in_head browser_tab_id device_id
	hostname server_time ost warranty
);
my @want_indexes = qw(
	idx1_clothesline_opens idx2_clothesline_opens idx3_clothesline_opens
);

my $schema = read_file("$root/database/schema.sql");
my @statements = grep { /\S/ } split /;[ \t]*\n/, $schema;

# ---------------------------------------------------------------- a fresh database

my ($fresh_fh, $fresh_file) = tempfile('jawnos-opens-fresh-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fresh_fh;
my $fresh_sql = Mojo::SQLite->new('sqlite:' . $fresh_file);
my $fresh = $fresh_sql->db;

my @failed;
for my $i (0 .. $#statements) {
	my $ok = eval { $fresh->query($statements[$i]); 1 };
	push @failed, 'statement ' . ($i + 1) . ': ' . ($@ || 'failed') unless $ok;
}
is_deeply(\@failed, [], 'every schema statement executes') or diag(join("\n", @failed));
ok($fresh->query(q{select 1 from sqlite_master where type = 'table' and name = 'clothesline_opens'})->hashes->[0],
	'schema.sql creates clothesline_opens');
my $columns = $fresh->query('select name from pragma_table_info(?)', 'clothesline_opens')->hashes;
is_deeply([ sort map { $_->{'name'} } @{$columns} ], [ sort @want_columns ],
	'clothesline_opens carries the documented columns');
my $indexes = $fresh->query(q{select name, sql from sqlite_master where type = 'index' and tbl_name = 'clothesline_opens' and name not like 'sqlite_%' order by name})->hashes;
is_deeply([ map { $_->{'name'} } @{$indexes} ], \@want_indexes, 'clothesline_opens has its three indexes');
my %index_sql = map { $_->{'name'} => ($_->{'sql'} || '') } @{$indexes};
like($index_sql{'idx1_clothesline_opens'}, qr/\(app,\s*cast\(timestamp as integer\)\)/, 'the app read is indexed');
like($index_sql{'idx2_clothesline_opens'}, qr/cast\(timestamp as integer\)/, 'the day read is indexed');
like($index_sql{'idx3_clothesline_opens'}, qr/cast\(warranty as integer\)/, 'the warranty cull is indexed');

# ---------------------------------------------------------------- an existing database

my ($old_fh, $old_file) = tempfile('jawnos-opens-old-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $old_fh;
my $old_sql = Mojo::SQLite->new('sqlite:' . $old_file);
my $old = $old_sql->db;
my @old_failed;
for my $statement (@statements) {
	next if $statement =~ /clothesline_opens/;
	my $ok = eval { $old->query($statement); 1 };
	push @old_failed, $@ unless $ok;
}
is_deeply(\@old_failed, [], 'the old database builds without clothesline_opens');
ok(!$old->query(q{select 1 from sqlite_master where type = 'table' and name = 'clothesline_opens'})->hashes->[0],
	'the old database starts without clothesline_opens');

my @stat = stat($old_file);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $old_file,
	db          => $old,
	dbh         => $old->dbh,
	sql         => $old_sql,
	pid         => $$,
	dev         => $stat[0],
	ino         => $stat[1],
};
subs::preload('update_database');
eval { &subs::update_database({}) };
ok($old->query(q{select 1 from sqlite_master where type = 'table' and name = 'clothesline_opens'})->hashes->[0],
	'update_database creates clothesline_opens on an existing database') or diag($@ || '');

# ---------------------------------------------------------------- the helper

# The head the person saw: two in the anticipatory head, one in the tail.
my $head = [
	{ app => 'coffee', head => 1, wave => 0 },
	{ app => 'water',  head => 1, wave => 0 },
	{ app => 'lunch',  head => 1, wave => 1 },
	{ app => 'tea',              wave => 1 },
];
$old->query(q{insert into settings (app, setting, value, device, server_time) values (?,?,?,?,?)},
	'__president', 'clothesline', JSON::PP::encode_json($head), 'all', &subs::rightNow());

subs::preload('clothesline_open_record');
my $ok = &subs::clothesline_open_record({
	app => 'water', timestamp => 1700000000000, browser_tab_id => 'tab-open', device_id => 'dev-open',
});
is($ok, 1, 'a pill open is recorded');
my $row = $old->query(q{select * from clothesline_opens where app = ?}, 'water')->hashes->[0] || {};
is($row->{'app'}, 'water', 'the app round-trips');
is($row->{'timestamp'}, 1700000000000, 'the click timestamp round-trips');
	is($row->{'rank'}, 2, 'the head position is read from the hung head');
	is($row->{'wave'}, 0, 'and its wave');
	is($row->{'lead'}, 0, 'and its place in the head: the routine under way');
	is($row->{'in_head'}, 1, 'the head flag is set');
is($row->{'browser_tab_id'}, 'tab-open', 'the tab round-trips');
ok(defined $row->{'uuid'} && length $row->{'uuid'}, 'the row has a uuid');
like($row->{'server_time'} || '', qr/\A\d{10,}\z/, 'server_time is an epoch millisecond reading');
cmp_ok($row->{'warranty'} || 0, '>', $row->{'server_time'} || 0, 'the warranty is a month ahead');
ok($row->{'ost'} ? 1 : 0, 'ost is stamped for the sync rail');

&subs::clothesline_open_record({ app => 'tea', timestamp => 1700000000001 });
my $tail = $old->query(q{select * from clothesline_opens where app = ?}, 'tea')->hashes->[0] || {};
is($tail->{'rank'}, '', 'a pill in the alphabetical tail has no rank');
is($tail->{'in_head'}, 0, 'and is not marked in the head');
is($tail->{'wave'}, 1, 'but its wave is still kept');
is($tail->{'lead'}, '', 'and a tail pill has no lead');

&subs::clothesline_open_record({ app => 'lunch', timestamp => 1700000000002 });
my $next = $old->query(q{select * from clothesline_opens where app = ?}, 'lunch')->hashes->[0] || {};
is($next->{'rank'}, 3, 'a head pill in the next routine keeps its head position');
is($next->{'lead'}, 1, 'and its lead is one wave past the routine under way');

my $known = $old->query('select count(*) as n from clothesline_opens')->hashes->[0]->{'n'};
is(&subs::clothesline_open_record({ app => '' }), 0, 'a blank app is refused');
is(&subs::clothesline_open_record({ app => undef }), 0, 'and an absent app');
is(&subs::clothesline_open_record('nonsense'), 0, 'a malformed argument returns instead of dying');
is($old->query('select count(*) as n from clothesline_opens')->hashes->[0]->{'n'}, $known,
	'no refused open writes a row');

# ---------------------------------------------------------------- the self-test
# The controller's self-test reads the opens and pairs each with a press of the
# same app inside ten minutes. A tail-heavy window says the head is on but not
# helping; a head-led window says it is.
my $selftest_now = &subs::rightNow();
sub clear_telemetry {
	$old->query('delete from clothesline_opens');
	$old->query('delete from clothesline_hangs');
	$old->query('delete from appointments');
}
sub selftest_open {
	my ($app, $at, $in_head, $rank) = @_;
	$old->query(q{insert into clothesline_opens (uuid, app, timestamp, rank, in_head) values (?,?,?,?,?)},
		'self-open-' . $app . '-' . $at, $app, $at, (defined $rank ? $rank : ''), ($in_head ? 1 : 0));
}
sub selftest_press {
	my ($app, $at) = @_;
	$old->query(q{insert into appointments (app, uuid, type, timestamp, source) values (?,?,?,?,?)},
		$app, 'self-press-' . $app . '-' . $at, 'stop', $at, 'press');
}
sub selftest_hang {
	my ($at, @apps) = @_;
	my (@head, $rank);
	foreach my $app ( @apps ) {
		push @head, { app => $app, wave => 0, rank => ++$rank };
	}
	$old->query(q{insert into clothesline_hangs (uuid, timestamp, head, hash) values (?,?,?,?)},
		'self-hang-' . $at, $at, JSON::PP::encode_json(\@head), 'self-hash-' . $at);
}

&clear_telemetry();
# 10 tail opens and 2 head opens, all taken: the rest is doing the work.
for my $i (0 .. 9) {
	my $at = $selftest_now - 3600000 + $i * 1000;
	&selftest_open('tail_app', $at, 0, '');
	&selftest_press('tail_app', $at + 60000);
}
for my $i (0 .. 1) {
	my $at = $selftest_now - 1800000 + $i * 1000;
	&selftest_open('head_app', $at, 1, $i + 1);
	&selftest_press('head_app', $at + 60000);
}
my $selftest = &subs::clothesline_self_test(14);
is($selftest->{'ok'}, 1, 'the self-test reads the opens');
is($selftest->{'verdict'}, 'tail_more', 'more alphabetical opens than head opens says the head is not helping');
is($selftest->{'head'}{'opens'}, 2, 'the head opens are counted');
is($selftest->{'tail'}{'opens'}, 10, 'and the tail opens');
is($selftest->{'head'}{'taken'}, 2, 'a press within ten minutes is taken');
is($selftest->{'tail'}{'taken'}, 10, 'on both halves');
is($selftest->{'head_share'}, 17, 'the head share is reported');
is($selftest->{'accuracy'}, 100, 'the head accuracy is the share of head opens taken');
is($selftest->{'target'}, 90, 'the target is 90%');
is($selftest->{'threshold'}, 80, 'and below 80% is not helpful');

# 33% accuracy is below the 80% bar, however few tail opens there are.
&clear_telemetry();
for my $i (0 .. 5) {
	my $at = $selftest_now - 3600000 + $i * 1000;
	my $app = 'head_half_' . $i;
	&selftest_open($app, $at, 1, $i + 1);
	&selftest_press($app, $at + 60000) if $i < 2;
}
for my $i (0 .. 3) {
	my $at = $selftest_now - 1800000 + $i * 1000;
	my $app = 'tail_taken_' . $i;
	&selftest_open($app, $at, 0, '');
	&selftest_press($app, $at + 60000);
}
$selftest = &subs::clothesline_self_test(14);
is($selftest->{'accuracy'}, 33, 'six head opens with two presses is 33%');
is($selftest->{'verdict'}, 'not_helpful', 'under 80% is not helpful');

# A head opened with no presses is not helping either.
&clear_telemetry();
for my $i (0 .. 9) {
	my $at = $selftest_now - 3600000 + $i * 1000;
	&selftest_open('idle_head', $at, 1, $i + 1);
}
$selftest = &subs::clothesline_self_test(14);
is($selftest->{'accuracy'}, 0, 'a head opened with no presses is 0%');
is($selftest->{'verdict'}, 'not_helpful', 'and is not helpful');

# 80% is helpful but still below the 90% target.
&clear_telemetry();
for my $i (0 .. 9) {
	my $at = $selftest_now - 3600000 + $i * 1000;
	my $app = 'head_eighty_' . $i;
	&selftest_open($app, $at, 1, $i + 1);
	&selftest_press($app, $at + 60000) if $i < 8;
}
my $tail_eighty = $selftest_now - 1800000;
&selftest_open('tail_eighty', $tail_eighty, 0, '');
&selftest_press('tail_eighty', $tail_eighty + 60000);
$selftest = &subs::clothesline_self_test(14);
is($selftest->{'accuracy'}, 80, 'eight of ten head opens is 80%');
is($selftest->{'verdict'}, 'below_target', '80% is helpful but below the 90% target');

# A navigation-automation row is not the person's press, even though it shares
# the empty source old rows have. It must not turn an opened pill into a taken
# one.
&clear_telemetry();
my $nav_at = $selftest_now - 120000;
&selftest_open('nav_pressed', $nav_at, 1, 1);
$old->query(q{insert into appointments (app, uuid, type, timestamp, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
	'nav_pressed', 'self-nav-press', 'stop', $nav_at + 60000, '', '', 'navigation');
my $nav_stats = &subs::clothesline_open_stats(14);
is($nav_stats->{'head'}{'opens'}, 1, 'the navigation app was opened from the head');
is($nav_stats->{'head'}{'taken'}, 0, 'but its navigation session is not the person pressing it');

# A head-led window with presses says it is on target.
&clear_telemetry();
for my $i (0 .. 9) {
	my $at = $selftest_now - 3600000 + $i * 1000;
	my $app = 'head_ninety_' . $i;
	&selftest_open($app, $at, 1, $i + 1);
	&selftest_press($app, $at + 60000);
}
my $tail_ninety = $selftest_now - 1800000;
&selftest_open('tail_ninety', $tail_ninety, 0, '');
&selftest_press('tail_ninety', $tail_ninety + 60000);
$selftest = &subs::clothesline_self_test(14);
is($selftest->{'accuracy'}, 100, 'ten of ten head opens is 100%');
is($selftest->{'verdict'}, 'on_target', 'and the head is on target');

# Too few opens cannot judge.
&clear_telemetry();
&selftest_open('rare_app', $selftest_now - 60000, 1, 1);
$selftest = &subs::clothesline_self_test(14);
is($selftest->{'verdict'}, 'too_little', 'a handful of opens cannot judge the head');
is($selftest->{'reach'}, 0, 'and too few opens cannot cut the head either');
ok(ref $selftest->{'ranks'} eq 'ARRAY' && scalar @{ $selftest->{'ranks'} } == 5,
	'the self-test carries the first five positions');

# The first five positions are measured on their own. Position one is taken,
# position two is opened and never taken, so the head stops after one.
&clear_telemetry();
for my $i (0 .. 3) {
	my $at = $selftest_now - 3600000 + $i * 1000;
	&selftest_open('rank_one_' . $i, $at, 1, 1);
	&selftest_press('rank_one_' . $i, $at + 60000);
}
for my $i (0 .. 3) {
	my $at = $selftest_now - 1800000 + $i * 1000;
	&selftest_open('rank_two_' . $i, $at, 1, 2);
}
my $ranked = &subs::clothesline_open_stats(14);
is($ranked->{'total'}, 8, 'eight opens are enough to act on');
my ($rank1) = grep { $_->{'rank'} == 1 } @{ $ranked->{'ranks'} };
my ($rank2) = grep { $_->{'rank'} == 2 } @{ $ranked->{'ranks'} };
is($rank1->{'opens'}, 4, 'position one is counted on its own');
is($rank1->{'rate'}, 100, 'and all four were taken');
is($rank2->{'opens'}, 4, 'position two is counted on its own too');
is($rank2->{'rate'}, 0, 'and none of its four were taken');
is($ranked->{'reach'}, 1, 'a position under the bar stops the head before it');
is(&subs::clothesline_head_reach(14), 1, 'the reach helper reads the same answer');

# Every measured position lands, so the head is left whole.
&clear_telemetry();
for my $rank ( 1 .. 5 ) {
	for my $i (0 .. 3) {
		my $at = $selftest_now - 3600000 + ($rank * 10 + $i) * 1000;
		my $app = 'lands_' . $rank . '_' . $i;
		&selftest_open($app, $at, 1, $rank);
		&selftest_press($app, $at + 60000);
	}
}
my $landing = &subs::clothesline_open_stats(14);
is($landing->{'reach'}, 0, 'a head whose first five positions land is left whole');

# A position with too few opens is not judged; it neither cuts the head nor
# hides the position after it.
&clear_telemetry();
for my $rank ( 1, 3 ) {
	for my $i (0 .. 3) {
		my $at = $selftest_now - 3600000 + ($rank * 10 + $i) * 1000;
		my $app = 'sparse_' . $rank . '_' . $i;
		&selftest_open($app, $at, 1, $rank);
		&selftest_press($app, $at + 60000);
	}
}
for my $i (0 .. 2) {
	my $at = $selftest_now - 1800000 + $i * 1000;
	&selftest_open('sparse_two_' . $i, $at, 1, 2);
}
my $sparse = &subs::clothesline_open_stats(14);
is($sparse->{'reach'}, 0, 'a position with too few opens does not cut the head');

# A first position that never lands keeps the best guess rather than emptying
# the head: the off switch is the person's, not the measurement's.
&clear_telemetry();
for my $i (0 .. 3) {
	my $at = $selftest_now - 3600000 + $i * 1000;
	&selftest_open('floor_one_' . $i, $at, 1, 1);
}
for my $i (0 .. 3) {
	my $at = $selftest_now - 1800000 + $i * 1000;
	my $app = 'floor_two_' . $i;
	&selftest_open($app, $at, 1, 2);
	&selftest_press($app, $at + 60000);
}
my $floor = &subs::clothesline_open_stats(14);
is($floor->{'reach'}, 1, 'a failing first position keeps one pill rather than none');

# The exposure side: a head that is shown but never pressed at a position ends
# the head there even when the opens it did get all landed.
&clear_telemetry();
for my $i (0 .. 7) {
	my $at = $selftest_now - 3600000 + $i * 1000;
	&selftest_hang($at, 'shown_one', 'shown_two', 'shown_three');
	&selftest_press('shown_one', $at + 60000);
}
my $exposed = &subs::clothesline_open_stats(14);
is($exposed->{'hangs'}{'total'}, 8, 'eight shown heads are enough to act on');
my ($shown1) = grep { $_->{'rank'} == 1 } @{ $exposed->{'ranks'} };
my ($shown2) = grep { $_->{'rank'} == 2 } @{ $exposed->{'ranks'} };
is($shown1->{'shown'}, 8, 'position one was shown eight times');
is($shown1->{'shown_rate'}, 100, 'and pressed each time');
is($shown2->{'shown'}, 8, 'position two was shown eight times');
is($shown2->{'shown_rate'}, 0, 'and never pressed');
is($shown2->{'apps'}[0]{'app'}, 'shown_two', 'position two names the app it showed and missed');
is($shown2->{'apps'}[0]{'shown'}, 8, 'with every showing counted');
is($shown2->{'apps'}[0]{'taken'}, 0, 'and none taken');
is($exposed->{'reach'}, 1, 'a position that is shown and ignored ends the head');

# A position is kept while it turns into presses clearly more often than the
# alphabetical rest does. Here every head position lands 75% and the tail 50%,
# so the old absolute 80% bar would have cut the head and the new rule keeps it.
&clear_telemetry();
for my $rank ( 1 .. 3 ) {
	for my $i (0 .. 3) {
		my $at = $selftest_now - 3600000 + ($rank * 10 + $i) * 1000;
		my $app = 'beats_' . $rank . '_' . $i;
		&selftest_open($app, $at, 1, $rank);
		&selftest_press($app, $at + 60000) if $i < 3;
	}
}
for my $i (0 .. 3) {
	my $at = $selftest_now - 1800000 + $i * 1000;
	my $app = 'beats_tail_' . $i;
	&selftest_open($app, $at, 0, '');
	&selftest_press($app, $at + 60000) if $i < 2;
}
my $beats = &subs::clothesline_open_stats(14);
is($beats->{'head'}{'rate'}, 75, 'the head positions land three of four');
is($beats->{'tail'}{'rate'}, 50, 'the tail lands two of four');
is($beats->{'reach_bar'}, 55, 'the bar is the tail rate plus five points');
is($beats->{'reach'}, 0, 'a head that beats the rest keeps its positions, even below 80%');

# An opened position that lands is kept even when a different app shown at the
# same position was ignored. The shown rate is reported, not used to cut the
# head, because every re-hang counts as a fresh showing.
&clear_telemetry();
for my $i (0 .. 3) {
	my $at = $selftest_now - 1800000 + $i * 1000;
	my $app1 = 'opened_one_' . $i;
	my $app2 = 'opened_two_' . $i;
	&selftest_open($app1, $at, 1, 1);
	&selftest_press($app1, $at + 60000);
	&selftest_open($app2, $at, 1, 2);
	&selftest_press($app2, $at + 60000);
}
$exposed = &subs::clothesline_open_stats(14);
my ($opened2) = grep { $_->{'rank'} == 2 } @{ $exposed->{'ranks'} };
is($opened2->{'opens'}, 4, 'the opens say position two landed');
is($opened2->{'rate'}, 100, 'and all four were taken');
is($exposed->{'reach'}, 0, 'the opens keep a position that lands, whatever a different showing did');

# The heavy predictor: the utility banks a 90-day first- and second-order
# model, and a press reads that cache.
&selftest_press('heavy_a', $selftest_now - 7200000);
&selftest_press('heavy_b', $selftest_now - 7130000);
&selftest_press('heavy_a', $selftest_now - 7060000);
&selftest_press('heavy_b', $selftest_now - 6990000);
my $heavy_model = &subs::clothesline_predictor_build(90);
ok(ref $heavy_model eq 'HASH' && ($heavy_model->{'gtotal'} || 0) > 0,
	'the heavy 90-day model builds');
ok(ref $heavy_model->{'trans2'} eq 'HASH' && %{ $heavy_model->{'trans2'} },
	'and keeps the second-order transitions');

# The model groups a day on the house clock, not the box's UTC: an 18:30 ->
# 21:30 local pair is 23:30 -> 02:30 UTC and used to fall on two UTC days.
&clear_telemetry();
my $tz_now = &subs::rightNow();
my $tz_restore = &subs::clock_zone_adopt('America/New_York');
my @tz_today = localtime(int($tz_now / 1000));
my $tz_noon = Time::Local::timelocal(0, 0, 12, $tz_today[3], $tz_today[4], $tz_today[5]) * 1000;
my @tz_pairs;
for my $n ( 2 .. 6 ) {
	my $d = &subs::calendar_shift($tz_noon, -$n, 'day');
	my @dt = localtime(int($d / 1000));
	my $a = Time::Local::timelocal(0, 30, 18, $dt[3], $dt[4], $dt[5]) * 1000;
	my $b = Time::Local::timelocal(0, 30, 21, $dt[3], $dt[4], $dt[5]) * 1000;
	push @tz_pairs, [ $a, $b ];
}
$tz_restore->() if $tz_restore;
for my $i ( 0 .. $#tz_pairs ) {
	my ($a, $b) = @{ $tz_pairs[$i] };
	$old->query(q{insert into appointments (app, uuid, type, timestamp, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
		'tz_eve_a', 'tz-day-a-' . $i, 'stop', $a, 'press', '', '');
	$old->query(q{insert into appointments (app, uuid, type, timestamp, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
		'tz_eve_b', 'tz-day-b-' . $i, 'stop', $b, 'press', '', '');
}
{
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	my $tz_model = &subs::clothesline_predictor_build(90);
	ok((($tz_model->{'trans'}{'tz_eve_a'}{'tz_eve_b'} || 0) >= 5),
		'the predictor keeps an evening pair on the same house day');
	ok((($tz_model->{'from'}{'tz_eve_a'} || 0) >= 5),
		'and counts the evening step\'s transitions');
}
my $built = &subs::clothesline_predictor_refresh();
ok(defined $built, 'the utility refresh runs');
my $banked = &subs::cache_get({ app => '__president', context => 'clothesline_predictor' });
ok(ref $banked eq 'HASH' && ($banked->{'gtotal'} || 0) > 0,
	'the utility banks the heavy model for the presses to read');

my $controller12 = read_file("$root/lib/JawnOS/Controller/manager_misc12.pm");
like($controller12, qr/clothesline_self_test/, 'the anticipatory settings dialog runs the self-test');
my $utility = read_file("$root/perl/utility_jobs.pl");
like($utility, qr/clothesline_predictor_refresh/, 'the clothesline utility refreshes the heavy model');
my $self_tpl = read_file("$root/templates/apps/clothesline/settings.html.ep");
like($self_tpl, qr/clothes_selftest_verdict/, 'and draws its verdict');
like($self_tpl, qr/Position/, 'and counts the first five positions on their own');
like($self_tpl, qr/Shown/, 'and counts the heads each position was shown in');
like($self_tpl, qr/Pressed/, 'and how often a press followed');
like($self_tpl, qr/clothes_selftest_missed/, 'and names the apps behind a missed showing');
like($self_tpl, qr/\$st->\{'reach'\}/, 'and says where the head stops');
my $hang_src = read_file("$root/lib/JawnOS/Domain/Hang.pm");
like($hang_src, qr/clothesline_head_keep/, 'the rail trims the head to the measured reach');
like($hang_src, qr/!\$curated_day/,
	'a day the person curated is left whole');

# ---------------------------------------------------------------- the wiring

subs::preload('sync_carry_tables');
my $carry = &subs::sync_carry_tables();
ok((ref $carry eq 'ARRAY' && grep { $_ eq 'clothesline_opens' } @{$carry}),
	'clothesline_opens rides the sync rail');

my $alarm = read_file("$root/perl/Alarm.pl");
like($alarm, qr/delete from clothesline_opens where cast\(warranty as integer\)/,
	'alarm_haircut expires the opens with the window events');

my $migration = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($migration, qr/create table if not exists clothesline_opens/, 'the migration creates the table');
like($migration, qr/alter table clothesline_opens add column lead/, 'and adds the lead to an older table');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/clothesline_open_record/, 'the helper is in the domain name map');
like($loader, qr/clothesline_self_test/, 'and so is the self-test');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc7.pm");
like($controller, qr/&subs::clothesline_open_record\(/, 'the centre view records a clothesline open');
like($controller, qr/eq 'clothesline'/, 'only the clothesline source is recorded');

my $js = read_file("$root/public/js/chunks/printer_common.js");
like($js, qr/'clothesline' : undefined/, 'a clicked garment names the clothesline as its source');
like($js, qr/appointmentGrabber\(o\[4\]\['name'\],timestamp,grab_source\)/,
	'and the source reaches the window opener');

my $audit = read_file("$root/scripts/clothesline_audit.pl");
like($audit, qr/clothesline_opens/, 'the audit reads the opens');
like($audit, qr/became a press within/, 'and reports the shown-to-taken rate');
like($audit, qr/apply_reach/, 'and trims the head it rebuilds to the measured reach');
like($audit, qr/position %d: %d shown, %d pressed/, 'and reports each position shown and pressed');

done_testing();
