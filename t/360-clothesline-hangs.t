# tests-for: database/schema.sql lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Hang.pm lib/JawnOS/Domain/Appointment.pm lib/JawnOS/Domain/Sync.pm lib/JawnOS/Domain/DataCatalog.pm lib/JawnOS/Domain/Loader.pm perl/Alarm.pl scripts/clothesline_audit.pl
# covers:    clothesline_hangs keeps the head the rail actually hung: the pills
#            with their waves, the day and profile they were read from, and the
#            source (learned, curated or reused). The helper writes one row only
#            when the head changes, the table arrives for a fresh and an existing
#            database, rides the sync rail, expires with the opens, and the audit
#            reads it as the exposure half of shown-to-taken. A machine behind
#            the newest step reuses the hung head instead of overwriting it.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON ();
use RepoSource;
use JawnOSTest;

my $root = repo_root();

my @want_columns = qw(
	uuid timestamp day_start profile pause current_wave wave_count source
	head hash browser_tab_id device_id hostname server_time ost warranty
);
my @want_indexes = qw(idx1_clothesline_hangs idx2_clothesline_hangs);

my $schema = read_file("$root/database/schema.sql");
my @statements = grep { /\S/ } split /;[ \t]*\n/, $schema;

# ---------------------------------------------------------------- a fresh database

my ($fresh_fh, $fresh_file) = tempfile('jawnos-hangs-fresh-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fresh_fh;
my $fresh_sql = Mojo::SQLite->new('sqlite:' . $fresh_file);
my $fresh = $fresh_sql->db;

my @failed;
for my $i (0 .. $#statements) {
	my $ok = eval { $fresh->query($statements[$i]); 1 };
	push @failed, 'statement ' . ($i + 1) . ': ' . ($@ || 'failed') unless $ok;
}
is_deeply(\@failed, [], 'every schema statement executes') or diag(join("\n", @failed));
ok($fresh->query(q{select 1 from sqlite_master where type = 'table' and name = 'clothesline_hangs'})->hashes->[0],
	'schema.sql creates clothesline_hangs');
my $columns = $fresh->query('select name from pragma_table_info(?)', 'clothesline_hangs')->hashes;
is_deeply([ sort map { $_->{'name'} } @{$columns} ], [ sort @want_columns ],
	'clothesline_hangs carries the documented columns');
my $indexes = $fresh->query(q{select name from sqlite_master where type = 'index' and tbl_name = 'clothesline_hangs' and name not like 'sqlite_%' order by name})->hashes;
is_deeply([ map { $_->{'name'} } @{$indexes} ], \@want_indexes, 'clothesline_hangs has its two indexes');

# ---------------------------------------------------------------- an existing database

my ($old_fh, $old_file) = tempfile('jawnos-hangs-old-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $old_fh;
my $old_sql = Mojo::SQLite->new('sqlite:' . $old_file);
my $old = $old_sql->db;
my @old_failed;
for my $statement (@statements) {
	next if $statement =~ /clothesline_hangs/;
	my $ok = eval { $old->query($statement); 1 };
	push @old_failed, $@ unless $ok;
}
is_deeply(\@old_failed, [], 'the old database builds without clothesline_hangs');
ok(!$old->query(q{select 1 from sqlite_master where type = 'table' and name = 'clothesline_hangs'})->hashes->[0],
	'the old database starts without clothesline_hangs');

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
ok($old->query(q{select 1 from sqlite_master where type = 'table' and name = 'clothesline_hangs'})->hashes->[0],
	'update_database creates clothesline_hangs on an existing database') or diag($@ || '');

# ---------------------------------------------------------------- the helper

my $head = [
	{ app => 'coffee', head => 1, wave => 0 },
	{ app => 'water',  head => 1, wave => 0 },
	{ app => 'lunch',  head => 1, wave => 1 },
	{ app => 'tea',              wave => 1 },
];
subs::preload('clothesline_hang_record');
my $ok = &subs::clothesline_hang_record({
	head => $head,
	current_wave => 0,
	day_start => 1700000000000,
	profile => 2,
	pause => 5400000,
	source => 'learned',
	device_id => 'dev-hang',
	hostname => 'house',
});
is($ok, 1, 'a hung head is recorded');
my $row = $old->query(q{select * from clothesline_hangs})->hashes->[0] || {};
is($row->{'current_wave'}, 0, 'the current wave round-trips');
is($row->{'wave_count'}, 2, 'the wave count is kept');
is($row->{'source'}, 'learned', 'the source round-trips');
is($row->{'day_start'}, 1700000000000, 'the day start round-trips');
is($row->{'profile'}, 2, 'the profile round-trips');
is($row->{'pause'}, 5400000, 'the pause round-trips');
is($row->{'device_id'}, 'dev-hang', 'the device round-trips');
my $stored = eval { Mojo::JSON::decode_json($row->{'head'} || '[]') } || [];
is(scalar @{$stored}, 3, 'only the head pills are stored, not the tail');
is_deeply([ map { $_->{'app'} } @{$stored} ], [qw(coffee water lunch)], 'in the head order');
is_deeply([ map { $_->{'rank'} } @{$stored} ], [ 1, 2, 3 ], 'with their positions');
ok(defined $row->{'hash'} && length $row->{'hash'}, 'the head carries a hash');
ok($row->{'ost'} ? 1 : 0, 'ost is stamped for the sync rail');
cmp_ok($row->{'warranty'} || 0, '>', $row->{'server_time'} || 0, 'the warranty is a month ahead');

is(&subs::clothesline_hang_record({ head => $head, current_wave => 0, source => 'learned' }), 0,
	'an unchanged head is not written again');
is($old->query('select count(*) as n from clothesline_hangs')->hashes->[0]->{'n'}, 1,
	'and the table still has one row');
my $changed = [
	{ app => 'water', head => 1, wave => 1 },
	{ app => 'lunch', head => 1, wave => 1 },
];
is(&subs::clothesline_hang_record({ head => $changed, current_wave => 1, source => 'curated' }), 1,
	'a changed head is written');
my $newest = $old->query(q{select * from clothesline_hangs order by cast(timestamp as integer) desc limit 1})->hashes->[0] || {};
is($newest->{'source'}, 'curated', 'with its own source');
is($newest->{'current_wave'}, 1, 'and its own wave');
is(&subs::clothesline_hang_record({ head => [ { app => 'tea', wave => 1 } ] }), 0,
	'a line with no head pills writes nothing');

# ---------------------------------------------------------------- the wiring

subs::preload('sync_carry_tables');
my $carry = &subs::sync_carry_tables();
ok((ref $carry eq 'ARRAY' && grep { $_ eq 'clothesline_hangs' } @{$carry}),
	'clothesline_hangs rides the sync rail');

my $alarm = read_file("$root/perl/Alarm.pl");
like($alarm, qr/delete from clothesline_hangs where cast\(warranty as integer\)/,
	'alarm_haircut expires the hangs with the opens');

my $migration = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($migration, qr/create table if not exists clothesline_hangs/, 'the migration creates the table');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/clothesline_hang_record/, 'the helper is in the domain name map');

my $catalog = read_file("$root/lib/JawnOS/Domain/DataCatalog.pm");
like($catalog, qr/clothesline_hangs/, 'the table is named in the data catalog');

my $audit = read_file("$root/scripts/clothesline_audit.pl");
like($audit, qr/clothesline_hangs/, 'the audit reads the hangs');
like($audit, qr/head pills pressed within/, 'and reports shown-to-taken from the heads');

# ---------------------------------------------------------------- freshness
# The line is House-wide but every machine builds it from its own rows. A
# machine that has not seen the newest step must reuse the hung head instead of
# overwriting it with an older view.
subs::preload('clothesline_head_stale', 'clothesline_last_step');
ok(&subs::clothesline_head_stale({ last_step => 20000, at => 1000000 }, 1000, 1000000),
	'a head built from a later step is newer than this machine');
ok(&subs::clothesline_head_stale({ last_step => 20000, at => 1000000 }, 20000, 1000000),
	'a machine at the same step adopts the hung head, so one press hangs one line');
ok(!&subs::clothesline_head_stale({ last_step => 20000, at => 1000000 }, 30000, 1000000),
	'a machine that has the later step is not behind');
ok(!&subs::clothesline_head_stale({ last_step => 20000, at => 1000000 }, 1000, 1000000 + 11 * 60 * 1000),
	'a marker older than the freshness window is not trusted');
ok(!&subs::clothesline_head_stale({ last_step => 20000 }, 1000, 1000000),
	'a marker with no hang time is not trusted');
ok(&subs::clothesline_head_stale({ last_step => 20000, at => 1000000 }, undef, 1000000),
	'a machine with no step of its own reuses the hung head');

my $last_now = 1_800_000_000_000;
$old->query(q{delete from appointments where uuid like 'test-last-%'});
$old->query(q{insert into appointments (uuid, app, timestamp, type, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
	'test-last-press', 'test_last_press', $last_now - 120000, 'stop', 'press', '', '');
$old->query(q{insert into appointments (uuid, app, timestamp, type, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
	'test-last-nav', 'test_last_nav', $last_now - 60000, 'stop', '', '', 'navigation');
is(&subs::clothesline_last_step($last_now), $last_now - 120000,
	'the last step is the press, not the newer navigation row');
$old->query(q{delete from appointments where uuid like 'test-last-%'});

like($loader, qr/clothesline_head_stale/, 'the freshness helper is in the domain name map');
like($loader, qr/clothesline_last_step/, 'the last-step helper is in the domain name map');

done_testing();
