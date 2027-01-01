# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/sesh_check.pm lib/JawnOS/Controller/manager_configure5.pm lib/JawnOS/Domain/Backup.pm lib/JawnOS/Domain/Doctor.pm lib/JawnOS/Domain/Records2.pm lib/JawnOS/Manager/Part17.pm scripts/data_plan_audit.pl scripts/guide_legacy_audit.pl scripts/persona_audit.pl scripts/data_questions_eval.pl scripts/settings_audit.pl scripts/settings_time_repair.pl scripts/appointments_time_repair.pl scripts/cache_clean.pl scripts/cards_spread_files.pl scripts/model_duplicates.pl scripts/notifications_dedupe.pl scripts/relational_sc_clean.pl scripts/settings_orphans.pl scripts/coding_tools_audit.pl scripts/coding_transcript_migrate.pl scripts/signatorial_audit.pl scripts/settings_image_files.pl scripts/thumbs_hidden.pl scripts/find_fts_backfill.pl scripts/media_digest_backfill.pl scripts/ledger_retention.pl scripts/power_log_retention.pl scripts/jawn_utility_audit.pl scripts/house_ca.pl scripts/remote_machine.pl scripts/offline_check.pl scripts/privacy_filter.pl scripts/where_audit.pl scripts/accessibility_linux.pl scripts/agent_timing_audit.pl scripts/guide_completion_audit.pl scripts/guide_learn_bench.pl scripts/settings_prune.pl scripts/notifications_retention.pl scripts/factory_seed.pl scripts/jawnos_setup.pl scripts/guide_audit.pl scripts/where.pl scripts/app_displayer.pl scripts/agent_write_mcp.pl scripts/worktree_seed.pl
# covers:    jawnql S9 (job 00000954 remainder, 00001036): sesh_check.pm and the
#            remaining direct Mojo::SQLite callers (manager_configure5, Backup,
#            Doctor, Records2, Manager/Part17) open and probe their SQLite
#            connections through the JawnOS::DB adapter instead of direct
#            Mojo::SQLite connections, and the adapter surface they rely on
#            (sqlite/db/dbh/query/insert/transaction guard) still works.
use strict;
use warnings;
use utf8;

use FindBin;
use File::Find ();
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/../lib";
use Test::More;

sub slurp_src {
	my ($rel) = @_;
	my $path = "$FindBin::Bin/../$rel";
	open my $fh, '<:encoding(UTF-8)', $path or die "cannot read $path: $!";
	local $/;
	my $src = <$fh>;
	close $fh;
	return $src;
}

{
	my $src = slurp_src('lib/JawnOS/Controller/sesh_check.pm');
	unlike($src, qr/Mojo::SQLite->new/, 'sesh_check opens no Mojo::SQLite connection directly');
	unlike($src, qr/^use Mojo::SQLite;/m, 'sesh_check does not import Mojo::SQLite');
	like($src, qr/JawnOS::DB->new\(dbfile => \$database\)/, 'sesh_check probes the database through the JawnOS::DB adapter');
	my $open = () = $src =~ /JawnOS::DB->new\(dbfile => \$database\)/g;
	is($open, 2, 'both the sealed-backup and plain .db branches use the adapter');
}

my @migrated = (
	[ 'lib/JawnOS/Controller/manager_configure5.pm', qr/JawnOS::DB->new\(dbfile => \$database\)/, 2,
		'manager_configure5 opens the new and restored database through the adapter' ],
	[ 'lib/JawnOS/Domain/Backup.pm', qr/JawnOS::DB->new\(dbfile => \$temporary_path\)/, 2,
		'Backup opens both snapshot connections through the adapter' ],
	[ 'lib/JawnOS/Domain/Doctor.pm', qr/JawnOS::DB->new\(dbfile => \$(?:database|newdb)\)/, 4,
		'Doctor opens its scan, salvage, check and live-verification connections through the adapter' ],
	[ 'lib/JawnOS/Domain/Records2.pm', qr/JawnOS::DB->new\(dbfile => \$old_db\)/, 1,
		'Records2 opens the recovered snapshot through the adapter' ],
	[ 'lib/JawnOS/Manager/Part17.pm', qr/JawnOS::DB->new\(dbfile => \$temporary_file\)/, 1,
		'Manager/Part17 probes a merge snapshot through the adapter' ],
	[ 'lib/JawnOS/Manager/Part29.pm', qr/JawnOS::DB->new\(dbfile => \$db\)/, 1,
		'Manager/Part29 opens the Coding sql database through the adapter' ],
);

for my $entry (@migrated) {
	my ($rel, $re, $count, $label) = @$entry;
	my $src = slurp_src($rel);
	unlike($src, qr/Mojo::SQLite->new/, "$rel opens no Mojo::SQLite connection directly");
	unlike($src, qr/^use Mojo::SQLite;/m, "$rel does not import Mojo::SQLite");
	like($src, qr/require JawnOS::DB;/, "$rel loads the adapter on demand");
	my $open = () = $src =~ /$re/g;
	is($open, $count, $label);
}

my @migrated_scripts = (
	[ 'scripts/data_plan_audit.pl', qr/JawnOS::DB->new\(dbfile => \$DB_PATH\)/, 1,
		'data_plan_audit opens the house database through the adapter' ],
	[ 'scripts/guide_legacy_audit.pl', qr/JawnOS::DB->new\(dbfile => \$DB_PATH\)/, 1,
		'guide_legacy_audit opens the house database through the adapter' ],
	[ 'scripts/persona_audit.pl', qr/JawnOS::DB->new\(dbfile => \$db_override\)/, 1,
		'persona_audit opens the --db override through the adapter' ],
	[ 'scripts/data_questions_eval.pl', qr/JawnOS::DB->new\(dbfile => (?:\$path|':memory:')\)/, 2,
		'data_questions_eval opens the live and fixture databases through the adapter' ],
	[ 'scripts/settings_audit.pl', qr/JawnOS::DB->new\(dbfile => \$old_db\)/, 1,
		'settings_audit opens the snapshot through the adapter' ],
	[ 'scripts/settings_time_repair.pl', qr/JawnOS::DB->new\(dbfile => \$old_db\)/, 1,
		'settings_time_repair opens the snapshot through the adapter' ],
	[ 'scripts/appointments_time_repair.pl', qr/JawnOS::DB->new\(dbfile => \$(?:old_db|db)\)/, 2,
		'appointments_time_repair opens the snapshot and the SQL runner database through the adapter' ],
);

for my $entry (@migrated_scripts) {
	my ($rel, $re, $count, $label) = @$entry;
	my $src = slurp_src($rel);
	unlike($src, qr/Mojo::SQLite->new/, "$rel opens no Mojo::SQLite connection directly");
	unlike($src, qr/^use Mojo::SQLite;/m, "$rel does not import Mojo::SQLite");
	like($src, qr/require JawnOS::DB;|use JawnOS::DB;/, "$rel loads the adapter");
	my $open = () = $src =~ /$re/g;
	is($open, $count, $label);
}

my @migrated_dbi_scripts = (
	[ 'scripts/cache_clean.pl', qr/JawnOS::DB->new\(dbfile => \$database\)/, 1,
		'cache_clean opens the house database through the adapter' ],
	[ 'scripts/cards_spread_files.pl', qr/JawnOS::DB->new\(dbfile => \$database\)/, 1,
		'cards_spread_files opens the house database through the adapter' ],
	[ 'scripts/model_duplicates.pl', qr/JawnOS::DB->new\(dbfile => \$database\)/, 1,
		'model_duplicates opens the house database through the adapter' ],
	[ 'scripts/notifications_dedupe.pl', qr/JawnOS::DB->new\(dbfile => \$db\)/, 1,
		'notifications_dedupe opens the house database through the adapter' ],
	[ 'scripts/relational_sc_clean.pl', qr/JawnOS::DB->new\(dbfile => \$database\)/, 1,
		'relational_sc_clean opens the house database through the adapter' ],
	[ 'scripts/settings_orphans.pl', qr/JawnOS::DB->new\(dbfile => \$database\)/, 1,
		'settings_orphans opens the house database through the adapter' ],
);

for my $entry (@migrated_dbi_scripts) {
	my ($rel, $re, $count, $label) = @$entry;
	my $src = slurp_src($rel);
	unlike($src, qr/DBI->connect/, "$rel opens no DBI connection directly");
	unlike($src, qr/^use DBI;/m, "$rel does not import DBI");
	like($src, qr/^use JawnOS::DB;/m, "$rel imports the adapter");
	my $open = () = $src =~ /$re/g;
	is($open, $count, $label);
}

my @migrated_dbi_scripts_batch2 = (
	[ 'scripts/coding_tools_audit.pl', qr/JawnOS::DB->new\(dbfile => "\$root\/database\/jawnos\.db"\)/, 1,
		'coding_tools_audit opens the house database through the adapter' ],
	[ 'scripts/coding_transcript_migrate.pl', qr/JawnOS::DB->new\(dbfile => \$db_path\)/, 1,
		'coding_transcript_migrate opens the house database through the adapter' ],
	[ 'scripts/signatorial_audit.pl', qr/JawnOS::DB->new\(dbfile => \$db_file\)/, 1,
		'signatorial_audit opens the house database through the adapter' ],
	[ 'scripts/settings_image_files.pl', qr/JawnOS::DB->new\(dbfile => \$database\)/, 1,
		'settings_image_files opens the house database through the adapter' ],
	[ 'scripts/thumbs_hidden.pl', qr/JawnOS::DB->new\(dbfile => \$db_file\)/, 1,
		'thumbs_hidden opens the house database through the adapter' ],
	[ 'scripts/find_fts_backfill.pl', qr/JawnOS::DB->new\(dbfile => \$db_path\)/, 1,
		'find_fts_backfill opens the house database through the adapter' ],
	[ 'scripts/media_digest_backfill.pl', qr/JawnOS::DB->new\(dbfile => \$db_file\)/, 1,
		'media_digest_backfill opens the house database through the adapter' ],
	[ 'scripts/ledger_retention.pl', qr/JawnOS::DB->new\(dbfile => \$opt\{'db'\}\)/, 1,
		'ledger_retention opens the house database through the adapter' ],
	[ 'scripts/power_log_retention.pl', qr/JawnOS::DB->new\(dbfile => \$db\)/, 1,
		'power_log_retention opens the database through the adapter' ],
	[ 'scripts/jawn_utility_audit.pl', qr/JawnOS::DB->new\(dbfile => \$db_path\)/, 1,
		'jawn_utility_audit opens the house database through the adapter' ],
);

for my $entry (@migrated_dbi_scripts_batch2) {
	my ($rel, $re, $count, $label) = @$entry;
	my $src = slurp_src($rel);
	unlike($src, qr/DBI->connect/, "$rel opens no DBI connection directly");
	unlike($src, qr/^use DBI;/m, "$rel does not import DBI");
	like($src, qr/^use JawnOS::DB;/m, "$rel imports the adapter");
	my $open = () = $src =~ /$re/g;
	is($open, $count, $label);
}

my @migrated_dbi_scripts_batch3 = (
	[ 'scripts/house_ca.pl', qr/JawnOS::DB->new\(dbfile => \$db\)/, 1,
		'house_ca opens the database through the adapter' ],
	[ 'scripts/remote_machine.pl', qr/JawnOS::DB->new\(dbfile => \$db\)/, 1,
		'remote_machine opens the database through the adapter' ],
	[ 'scripts/offline_check.pl', qr/JawnOS::DB->new\(dbfile => \$path\)/, 1,
		'offline_check opens the database through the adapter' ],
	[ 'scripts/privacy_filter.pl', qr/JawnOS::DB->new\(dbfile => \$db\)/, 2,
		'privacy_filter opens both raw and SQL databases through the adapter' ],
	[ 'scripts/where_audit.pl', qr/JawnOS::DB->new\(dbfile => \$db\)/, 1,
		'where_audit opens the ledger database through the adapter' ],
	[ 'scripts/accessibility_linux.pl', qr/JawnOS::DB->new\(dbfile => \$db_path\)/, 1,
		'accessibility_linux opens the house database through the adapter' ],
	[ 'scripts/agent_timing_audit.pl', qr/JawnOS::DB->new\(dbfile => \$(?:label|path)\)/, 2,
		'agent_timing_audit opens the index and spend databases through the adapter' ],
	[ 'scripts/guide_completion_audit.pl', qr/JawnOS::DB->new\(dbfile => \$path\)/, 1,
		'guide_completion_audit opens the database through the adapter' ],
	[ 'scripts/guide_learn_bench.pl', qr/JawnOS::DB->new\(dbfile => \$path\)/, 1,
		'guide_learn_bench opens the live ledger through the adapter' ],
	[ 'scripts/settings_prune.pl', qr/JawnOS::DB->new\(dbfile => \$database\)/, 1,
		'settings_prune opens the --db database through the adapter' ],
	[ 'scripts/notifications_retention.pl', qr/JawnOS::DB->new\(dbfile => \$(?:backup|db_path|opt\{'db'\})\)/, 3,
		'notifications_retention opens the main, backup and vacuum databases through the adapter' ],
	[ 'scripts/factory_seed.pl', qr/JawnOS::DB->new\(dbfile => \$tmp\)/, 1,
		'factory_seed opens the seed database through the adapter' ],
	[ 'scripts/jawnos_setup.pl', qr/JawnOS::DB->new\(dbfile => \$(?:working|live_db)\)/, 2,
		'jawnos_setup opens the working and live databases through the adapter' ],
	[ 'scripts/guide_audit.pl', qr/JawnOS::DB->new\(dbfile => \$path\)/, 3,
		'guide_audit opens its marker, mark and read databases through the adapter' ],
	[ 'scripts/where.pl', qr/JawnOS::DB->new\(dbfile => \$db\)/, 2,
		'where opens the ledger and feedback databases through the adapter' ],
);

for my $entry (@migrated_dbi_scripts_batch3) {
	my ($rel, $re, $count, $label) = @$entry;
	my $src = slurp_src($rel);
	unlike($src, qr/DBI->connect/, "$rel opens no DBI connection directly");
	unlike($src, qr/require DBI\b/, "$rel never requires DBI");
	unlike($src, qr/^use DBI;/m, "$rel does not import DBI");
	like($src, qr/use JawnOS::DB(?:\s*\(\))?;|require JawnOS::DB;/, "$rel loads the adapter");
	my $open = () = $src =~ /$re/g;
	is($open, $count, $label);
}

{
	my $src = slurp_src('scripts/app_displayer.pl');
	unlike($src, qr/^use Mojo::SQLite;/m, 'app_displayer does not import Mojo::SQLite');
}

{
	my $src = slurp_src('scripts/agent_write_mcp.pl');
	unlike($src, qr/DBI->connect/, 'agent_write_mcp opens no DBI connection directly');
	unlike($src, qr/require DBI\b/, 'agent_write_mcp never requires DBI');
	like($src, qr/\$DB_MODULE = "\$REPO\/lib\/JawnOS\/DB\.pm"/, 'agent_write_mcp loads the adapter by path lazily');
	my $open = () = $src =~ /JawnOS::DB->new\(dbfile => \$db\)/g;
	is($open, 1, 'agent_write_mcp opens the house database through the adapter helper');
}

{
	my $src = slurp_src('scripts/worktree_seed.pl');
	unlike($src, qr/DBI->connect/, 'worktree_seed opens no DBI connection directly');
	unlike($src, qr/require DBI\b/, 'worktree_seed never requires DBI');
	like($src, qr/require JawnOS::DB;/, 'worktree_seed loads the adapter');
	my $open = () = $src =~ /JawnOS::DB->new\(dbfile => \$db\)/g;
	is($open, 1, 'worktree_seed opens the test database through the adapter');
}

subtest 'lib keeps no unused Mojo::SQLite type import' => sub {
	my %keep = (
		'lib/JawnOS/Manager/Part05.pm' => 'kept until the pre-existing t/440-completed-stop-row.t trunk failure is fixed (it claims Part05.pm)',
	);
	my @imported;
	File::Find::find({
		wanted => sub {
			return unless -f && /\.pm$/;
			open my $fh, '<:encoding(UTF-8)', $_ or return;
			local $/;
			my $src = <$fh>;
			close $fh;
			return unless defined $src && $src =~ /^use Mojo::SQLite;/m;
			my $rel = "$File::Find::name";
			$rel =~ s{^\Q$FindBin::Bin/..\E/}{};
			push @imported, $rel unless $keep{$rel};
		},
		no_chdir => 1,
	}, "$FindBin::Bin/../lib");
	is(scalar(@imported), 0, 'lib imports Mojo::SQLite only where explicitly kept (the adapter seam owns it)');
	diag("still importing: " . join(', ', @imported)) if @imported;
};

subtest 'JawnOS::DB adapter surface used by the migrated callers' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $dbfile = "$tmp/probe.db";
	require JawnOS::DB;
	my $conn = JawnOS::DB->new(dbfile => $dbfile);
	ok($conn->sqlite, 'sqlite() exposes the Mojo::SQLite handle');
	like($conn->sqlite->dsn, qr/\Q$dbfile\E/, 'sqlite dsn names the opened file');
	ok($conn->db, 'db() exposes the Mojo::SQLite::Database');
	ok($conn->dbh, 'dbh() exposes the DBI handle');
	$conn->query('create table probe (id integer primary key, v text)');
	$conn->insert('probe', { v => 'one' });
	my $row = $conn->query('select v from probe where id = 1')->hash;
	is($row->{'v'}, 'one', 'insert/query round-trip through the adapter');
	my $tx = $conn->db->begin;
	$conn->insert('probe', { v => 'two' });
	$tx->commit;
	is(scalar @{ $conn->query('select * from probe')->hashes }, 2, 'db()->begin transaction guard still works');
	eval { $conn->dbh->disconnect };
};

done_testing();
