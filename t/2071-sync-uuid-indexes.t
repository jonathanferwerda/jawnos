# tests-for: database/schema.sql lib/JawnOS/Domain/Migrations.pm
# covers:    The uuid indexes the peer sync merge depends on: warehouse and the
#            other synced tables whose per-row uuid lookup would otherwise scan
#            the whole table on every merged row.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use DBI;

my $root = repo_root();
my $schema = read_file("$root/database/schema.sql");
my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");

like($schema, qr/CREATE INDEX idx7_warehouse on warehouse \(uuid\)/i,
	'the schema indexes warehouse.uuid');

my @statements = grep { /\S/ } split /;[ \t]*\n/, $schema;
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
	{ RaiseError => 1, PrintError => 0 });
for my $statement (@statements) { $dbh->do($statement); }
my $plan = $dbh->selectall_arrayref('EXPLAIN QUERY PLAN SELECT * FROM warehouse WHERE uuid = ?', undef, 'x');
my $detail = join(' ', map { $_->[3] || '' } @$plan);
like($detail, qr/USING (?:COVERING )?INDEX idx7_warehouse/, 'the uuid lookup uses the index');

my @indexes = (
	['idx7_warehouse', 'warehouse'],
	['idx_where_calls_uuid', 'where_calls'],
	['idx_where_feedback_uuid', 'where_feedback'],
	['idx_ai_spend_uuid', 'ai_spend'],
	['idx_ai_jobs_uuid', 'ai_jobs'],
	['idx_ai_house_uuid', 'ai_house'],
	['idx_ai_budget_uuid', 'ai_budget'],
	['idx_ai_balance_reading_uuid', 'ai_balance_reading'],
	['idx_agent_run_uuid', 'agent_run'],
	['idx_scan_house_uuid', 'scan_house'],
	['idx_scan_jobs_uuid', 'scan_jobs'],
	['idx_jawncode_index_uuid', 'jawncode_index'],
	['idx_tunnels_uuid', 'tunnels'],
	['idx_mcp_calls_uuid', 'mcp_calls'],
	['idx_code_index_calls_uuid', 'code_index_calls'],
);
for my $pair (@indexes) {
	my ($name, $table) = @{$pair};
	like($migrations, qr/$name on $table \(uuid\)/i, "the migration indexes $table.uuid");
}

done_testing();
