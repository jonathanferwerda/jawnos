# tests-for: database/schema.sql lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Hang.pm lib/JawnOS/Domain/Sync.pm lib/JawnOS/Controller/manager_misc7.pm public/js/manager/printer_common.js perl/Alarm.pl lib/JawnOS/Domain/Loader.pm scripts/clothesline_audit.pl
# covers:    clothesline_opens records one row per pill opened from the rail: the
#            app, the moment, and the head position the person was looking at, so
#            the audit can pair shown with taken (the press is an appointment
#            with source press/nfc). The table arrives both ways - schema.sql for
#            a fresh database, update_database for an existing one - is indexed
#            for the app read, the day read and the warranty cull, rides the sync
#            rail, and expires with the same month as the window events. The
#            helper reads the last hung head for the rank, tolerates a missing
#            table and a blank app, and never dies a request.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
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

my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc7.pm");
like($controller, qr/&subs::clothesline_open_record\(/, 'the centre view records a clothesline open');
like($controller, qr/eq 'clothesline'/, 'only the clothesline source is recorded');

my $js = read_file("$root/public/js/manager/printer_common.js");
like($js, qr/'clothesline' : undefined/, 'a clicked garment names the clothesline as its source');
like($js, qr/appointmentGrabber\(o\[4\]\['name'\],timestamp,grab_source\)/,
	'and the source reaches the window opener');

my $audit = read_file("$root/scripts/clothesline_audit.pl");
like($audit, qr/clothesline_opens/, 'the audit reads the opens');
like($audit, qr/became a press within/, 'and reports the shown-to-taken rate');

done_testing();
