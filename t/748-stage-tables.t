# tests-for: database/schema.sql lib/JawnOS/Stage/Store.pm lib/JawnOS/Stage/Devices.pm
# covers:    The Stage scene/mode/run/device tables: the schema shape and indexes,
#            the server_time column the sync rail keys on, and the idempotent
#            create the stores fall back to when the boot migration has not run.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use DBI;
use JawnOSTest;
use JawnOS::Stage::Store ();
use JawnOS::Stage::Devices ();

my $root = root();

# Every column the API reads or writes, in the order docs/stage-tables.md records
# it. `values` is quoted in the schema because SQLite reserves the keyword.
my %want = (
	stage_scene => [qw(uuid name kind room mode payload position version updated server_time ost)],
	stage_mode  => [qw(uuid name layer priority values constraints version updated server_time ost)],
	stage_run   => [qw(uuid scene room mode requested started finished ok resolved steps result machine server_time ost)],
	stage_device => [qw(uuid name room kind driver payload position version updated server_time ost)],
	stage_room   => [qw(uuid name payload position version updated server_time ost)],
	stage_show   => [qw(uuid name payload position version updated server_time ost)],
);

# ---------------------------------------------------------------- schema.sql
my $sql = do {
	local $/;
	open(my $fh, '<', "$root/database/schema.sql") or die "schema.sql: $!";
	<$fh>;
};
my @statements = grep { /\S/ } split /;[ \t]*\n/, $sql;

my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
	{ RaiseError => 1, PrintError => 0 });
my @failed;
for my $statement (@statements) {
	my $ok = eval { $dbh->do($statement); 1 };
	push @failed, $@ || 'failed' unless $ok;
}
is_deeply(\@failed, [], 'every schema statement executes') or diag(join("\n", @failed));

for my $table ( sort keys %want ) {
	my $cols = $dbh->selectall_arrayref(qq{PRAGMA table_info("$table")});
	my %have = map { $_->[1] => 1 } @{ $cols };
	ok(%have, "schema has table $table");
	my @missing = grep { !$have{$_} } @{ $want{$table} };
	is_deeply(\@missing, [], "$table has its columns") or diag(join(', ', @missing));
	ok($have{'server_time'} && $have{'ost'},
		"$table carries server_time and ost for the sync rail");
}

my %index = map { $_->[0] => 1 } @{ $dbh->selectall_arrayref(
	q{SELECT name FROM sqlite_master WHERE type = 'index' AND name LIKE 'idx%stage%'}) };
ok($index{'idx1_stage_scene'}, 'stage_scene has its name/room index');
ok($index{'idx1_stage_mode'}, 'stage_mode has its name index');
ok($index{'idx1_stage_run'}, 'stage_run has its machine/started index');
ok($index{'idx1_stage_device'}, 'stage_device has its name/room index');
ok($index{'idx2_stage_device'}, 'stage_device has its name index');
ok($index{'idx1_stage_room'}, 'stage_room has its name index');
ok($index{'idx1_stage_show'}, 'stage_show has its name index');

# ------------------------------------------------- the app database and sync
# The store creates its tables idempotently, so a script or a database that
# predates the boot migration still works. The sandbox database starts from the
# schema, so this only proves the fallback is safe and that sync discovers them.
subs::preload('db_query sync_table_list');

my $table_names = sub {
	my %names = map { $_->{'name'} => 1 }
		@{ subs::db_query(q{select name from sqlite_master where type = 'table'})->hashes || [] };
	return %names;
};

JawnOS::Stage::Store::stage_scene_list();
JawnOS::Stage::Devices::stage_device_list();
JawnOS::Stage::Store::stage_room_list();
JawnOS::Stage::Store::stage_show_list();
my %have = $table_names->();
for my $table ( sort keys %want ) {
	ok($have{$table}, "$table exists in the app database");
}

# A fresh read must find the tables by their server_time column. sync_table_list
# caches its answer, so clear the cache this process may have filled earlier.
$subs::sync_table_cache = undef;
$gb::forbidden = {} unless ref $gb::forbidden eq 'HASH';
$gb::forbidden->{'tables'} = [] unless ref $gb::forbidden->{'tables'} eq 'ARRAY';
my %sync = map { $_ => 1 } @{ subs::sync_table_list() || [] };
ok($sync{'stage_scene'} && $sync{'stage_mode'} && $sync{'stage_run'} && $sync{'stage_device'} && $sync{'stage_room'} && $sync{'stage_show'},
	'the sync rail discovers all six stage tables through server_time');

done_testing();
