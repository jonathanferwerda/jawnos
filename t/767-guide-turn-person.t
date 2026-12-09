# tests-for: database/schema.sql lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Ai.pm
# covers:    The Guide's turn ledger records who was speaking in guide_turn.person:
#            the session person (or the paired device's person) on the ask/act
#            routes, and the chip's person on a voice turn. The column is bounded,
#            an empty or absent person stays null, a recent read can filter by it,
#            and the migration adds it to a ledger created before the column.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use DBI;
use JawnOSTest;

subs::preload($_) for qw(guide_turn_open guide_turn_recent update_database);

my $root = root();

# -------------------------------------------------------------- schema.sql
my $sql = read_file("$root/database/schema.sql");
like($sql, qr/CREATE TABLE IF NOT EXISTS guide_turn/, 'schema.sql declares guide_turn');
my @statements = grep { /\S/ } split /;[ \t]*\n/, $sql;
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
	{ RaiseError => 1, PrintError => 0 });
my @failed;
for my $i (0 .. $#statements) {
	my $ok = eval { $dbh->do($statements[$i]); 1 };
	push @failed, 'statement ' . ($i + 1) . ': ' . ($@ || 'failed')
		unless $ok;
}
is_deeply(\@failed, [], 'every schema statement executes')
	or diag(join("\n", @failed));
my $columns = $dbh->selectall_arrayref("PRAGMA table_info('guide_turn')");
my %column = map { $_->[1] => $_->[2] } @$columns;
is($column{'person'}, 'VARCHAR(255)', 'schema guide_turn has person VARCHAR(255)');

# Force one schema pass into the sandbox so guide_turn exists with the column.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-turn-person-schema' });
subs::update_database({});
subs::db_query('delete from guide_turn');

sub turn_by_uuid {
	my ($uuid) = @_;
	return subs::db_query('select * from guide_turn where uuid = ?', $uuid)->hashes->[0];
}
sub person_columns {
	return subs::db_query("select * from pragma_table_info('guide_turn') where name = ?", 'person')->hashes;
}

# -------------------------------------------------------------- open/recent
my $uuid = subs::guide_turn_open({
	surface => 'ask', path => 'model', question => 'who am I?',
	answer => 'you are here', person => 'person-abc',
});
my $row = turn_by_uuid($uuid);
is($row->{'person'}, 'person-abc', 'guide_turn_open stores the person id');

my $long_uuid = subs::guide_turn_open({ surface => 'ask', person => ('p' x 300) });
is(length(turn_by_uuid($long_uuid)->{'person'}), 255, 'the person id is bounded to 255');

my $empty_uuid = subs::guide_turn_open({ surface => 'ask', person => '' });
ok(!defined turn_by_uuid($empty_uuid)->{'person'}, 'an empty person stays null');

my $absent_uuid = subs::guide_turn_open({ surface => 'ask' });
ok(!defined turn_by_uuid($absent_uuid)->{'person'}, 'an absent person stays null');

my $recent = subs::guide_turn_recent({ person => 'person-abc' });
is(scalar @{$recent}, 1, 'recent can filter by person');
is($recent->[0]->{'person'}, 'person-abc', 'recent returns the person column');
is(scalar @{ subs::guide_turn_recent({}) }, 4, 'recent without a filter returns every turn');

# -------------------------------------------------------------- migration
subs::db_query('alter table guide_turn drop column person');
is(scalar @{ person_columns() }, 0, 'an old ledger has no person column');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-turn-person-migrate' });
subs::update_database({});
is(scalar @{ person_columns() }, 1, 'update_database adds person to an existing ledger');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-turn-person-migrate-2' });
subs::update_database({});
is(scalar @{ person_columns() }, 1, 'a second schema pass does not duplicate the column');

# -------------------------------------------------------------- callers
my $controller = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
like($controller, qr/\$c->session\('person_uuid'\)/,
	'the ask/act routes read the session person');
like($controller, qr/person_for_device\(\$paired\)/,
	'they fall back to the paired device person');
like($controller, qr/person => \$person,/,
	'the ask/act turns record the person id');
unlike($controller, qr/person => \$c->session\('name'\)/,
	'the route never records a name');

my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
like($ai, qr/person_for_device\(\$meta->\{'chip_id'\}\)/,
	'a voice turn resolves the chip person');
like($ai, qr/person => \$person_uuid,/,
	'the voice turn records the person id');

done_testing();
