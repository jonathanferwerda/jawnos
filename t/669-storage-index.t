# tests-for: database/schema.sql lib/JawnOS/Domain/Migrations.pm
# covers:    Two redundant indexes are retired: continent.idx1_continent (app)
#            is a prefix of idx2_continent (app,uuid), and settings.idx2_settings
#            (setting,device) is a prefix of idx4_settings (setting,device,value).
#            A fresh database no longer creates them, an existing one drops them
#            from the migration list without recreating them, and a second pass
#            is a no-op. The planner still finds a covering index for the two
#            query shapes each shorter index used to serve.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use RepoSource;
use JawnOSTest;

my $root = repo_root();
my $schema = read_file("$root/database/schema.sql");
my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");

# ---------------------------------------------------------------- the tracked sources

unlike($schema, qr/create index idx1_continent\b/i,
	'schema.sql no longer creates idx1_continent');
unlike($schema, qr/create index idx2_settings\b/i,
	'schema.sql no longer creates idx2_settings');
like($schema, qr/create index idx2_continent\b/i,
	'schema.sql keeps the covering idx2_continent');
like($schema, qr/create index idx4_settings\b/i,
	'schema.sql keeps the covering idx4_settings');

like($migrations, qr/drop index if exists idx1_continent/i,
	'the migration drops idx1_continent');
like($migrations, qr/drop index if exists idx2_settings/i,
	'the migration drops idx2_settings');
unlike($migrations, qr/create (?:index|index if not exists) idx1_continent\b/i,
	'the migration does not recreate idx1_continent');
unlike($migrations, qr/create (?:index|index if not exists) idx2_settings\b/i,
	'the migration does not recreate idx2_settings');

# ---------------------------------------------------------------- a fresh database

my @statements = grep { /\S/ } split /;[ \t]*\n/, $schema;

my ($fresh_fh, $fresh_file) = tempfile('jawnos-storage-fresh-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fresh_fh;
my $fresh_sql = Mojo::SQLite->new('sqlite:' . $fresh_file);
my $fresh = $fresh_sql->db;

my @failed;
for my $i (0 .. $#statements) {
	my $ok = eval { $fresh->query($statements[$i]); 1 };
	push @failed, 'statement ' . ($i + 1) . ': ' . ($@ || 'failed') unless $ok;
}
is_deeply(\@failed, [], 'every schema statement executes') or diag(join("\n", @failed));

my %fresh_index = map { $_->{'name'} => 1 } @{
	$fresh->query(q{select name from sqlite_master where type = 'index' and name not like 'sqlite_%'})->hashes
};
ok(!$fresh_index{'idx1_continent'}, 'a fresh database has no idx1_continent');
ok(!$fresh_index{'idx2_settings'}, 'a fresh database has no idx2_settings');
ok($fresh_index{'idx2_continent'}, 'a fresh database has idx2_continent');
ok($fresh_index{'idx3_settings'}, 'a fresh database has idx3_settings');
ok($fresh_index{'idx4_settings'}, 'a fresh database has idx4_settings');

# ---------------------------------------------------------------- an existing database

# A house that predates the change: the tracked schema plus the two old indexes.
my ($old_fh, $old_file) = tempfile('jawnos-storage-old-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $old_fh;
my $old_sql = Mojo::SQLite->new('sqlite:' . $old_file);
my $old = $old_sql->db;
my @old_failed;
for my $statement (@statements) {
	my $ok = eval { $old->query($statement); 1 };
	push @old_failed, $@ unless $ok;
}
is_deeply(\@old_failed, [], 'the old database builds') or diag(join("\n", @old_failed));
$old->query('create index idx1_continent on continent (app)');
$old->query('create index idx2_settings on settings (setting,device)');

sub indexes_on {
	my ($db, $table) = @_;
	return [ map { $_->{'name'} } @{
		$db->query(q{select name from sqlite_master where type = 'index' and tbl_name = ? and name not like 'sqlite_%' order by name}, $table)->hashes
	} ];
}

my @continent_before = @{ indexes_on($old, 'continent') };
my @settings_before  = @{ indexes_on($old, 'settings') };
ok(grep({ $_ eq 'idx1_continent' } @continent_before), 'the old database starts with idx1_continent');
ok(grep({ $_ eq 'idx2_settings' } @settings_before), 'the old database starts with idx2_settings');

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
is($@, '', 'update_database runs on the old database') or diag($@);

my @continent_after = @{ indexes_on($old, 'continent') };
my @settings_after  = @{ indexes_on($old, 'settings') };

ok(!grep({ $_ eq 'idx1_continent' } @continent_after), 'the migration drops idx1_continent');
ok(!grep({ $_ eq 'idx2_settings' } @settings_after), 'the migration drops idx2_settings');
ok(grep({ $_ eq 'idx2_continent' } @continent_after), 'idx2_continent remains');
ok(grep({ $_ eq 'idx3_settings' } @settings_after), 'idx3_settings remains');
ok(grep({ $_ eq 'idx4_settings' } @settings_after), 'idx4_settings remains');

# Nothing else on either table leaves: every index the old database had, except
# the one being retired, is still there.
my %continent_after = map { $_ => 1 } @continent_after;
my %settings_after  = map { $_ => 1 } @settings_after;
for my $name ( grep { $_ ne 'idx1_continent' } @continent_before ) {
	ok($continent_after{$name}, "continent keeps $name");
}
for my $name ( grep { $_ ne 'idx2_settings' } @settings_before ) {
	ok($settings_after{$name}, "settings keeps $name");
}

# A missing index must be old news, not a failure that blocks the schema version.
subs::preload('migration_already_applied');
ok(&subs::migration_already_applied('DROP INDEX IF EXISTS idx1_continent'),
	'a missing idx1_continent is already applied');
ok(&subs::migration_already_applied('DROP INDEX IF EXISTS idx2_settings'),
	'a missing idx2_settings is already applied');

# ---------------------------------------------------------------- a second run is a no-op

# Forget the recorded version so the migration list is walked again rather than
# short-circuited, then prove the index sets do not move.
$old->query(q{delete from settings where app = '__president' and setting = 'schema_version'});
eval { &subs::update_database({}) };
is($@, '', 'a second update_database runs cleanly') or diag($@);
is_deeply(indexes_on($old, 'continent'), \@continent_after, 'a second run leaves continent indexes unchanged');
is_deeply(indexes_on($old, 'settings'), \@settings_after, 'a second run leaves settings indexes unchanged');

# ---------------------------------------------------------------- the queries still use an index

# Enough rows and statistics for the planner to weigh the indexes; this is a
# throwaway database, so ANALYZE here never touches the house database.
for my $i (0 .. 499) {
	$old->query('insert into continent (uuid, app, latitude, longitude, timestamp) values (?,?,?,?,?)',
		'cont-' . $i, 'app' . ($i % 10), '43.0' . $i, '-81.0' . $i, 1794810077324 - $i);
	$old->query('insert into settings (uuid, setting, device, value, app, server_time) values (?,?,?,?,?,?)',
		'set-' . $i, 'setting' . ($i % 20), 'dev' . ($i % 25), 'value' . $i, 'app' . ($i % 10), 1794810077324 - $i);
}
$old->query('ANALYZE');

my $continent_plan = join ' ', map { $_->{'detail'} // '' } @{
	$old->query('explain query plan select uuid from continent where app = ?', 'app3')->hashes
};
like($continent_plan, qr/idx2_continent/, 'an app-only continent read uses idx2_continent');

my $settings_plan = join ' ', map { $_->{'detail'} // '' } @{
	$old->query('explain query plan select value from settings where setting = ? and device = ?', 'setting3', 'dev3')->hashes
};
like($settings_plan, qr/idx4_settings/, 'a setting+device read uses idx4_settings');

done_testing();
