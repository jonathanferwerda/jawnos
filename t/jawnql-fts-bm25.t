# tests-for: engine/crates/jawnql-fts/src/lib.rs engine/crates/jawnql-fts/src/maintenance.rs engine/crates/jawnql-fts/src/fts_migration.rs lib/JawnOS/Domain/Notes.pm
# covers:    jawnql slice 5 (job 705): block-max BM25 pruning in jawnql-fts
#            (BM25_BLOCK_SIZE/BlockMax, FtsIndex::block_max and
#            search_block_max matching search() and pruning candidates),
#            the Notes.pm native-bridge hook ($NOTES_FTS_BRIDGE / bridge opt)
#            that lets the Guide/records reader ask the native index first,
#            and the native FTS content migration of notes_fts,
#            appointments_fts and jawncode_index_fts (FtsMigrator /
#            migrate_fts_rows plus legacy_fts_old_rows all-content selection),
#            the three-table native maintenance index set (FtsIndexSet) and
#            the Notes.pm change-feed hook ($NOTES_FTS_FEED / feed opt).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $lib = "$root/engine/crates/jawnql-fts/src/lib.rs";
my $notes = "$root/lib/JawnOS/Domain/Notes.pm";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $fts = slurp($lib);
my $notes_src = slurp($notes);
my $maint_src = slurp("$root/engine/crates/jawnql-fts/src/maintenance.rs");
my $mig_src = slurp("$root/engine/crates/jawnql-fts/src/fts_migration.rs");

like($fts, qr/pub mod fts_migration;/, 'the native FTS migration module is public');
like($fts, qr/pub fn term_count\(/, 'the index exposes its distinct term count');
like($mig_src, qr/pub struct FtsMigrationRow</, 'the content row shape is public');
like($mig_src, qr/pub enum FtsRowOutcome \{/, 'a migration row outcome is reported');
like($mig_src, qr/pub struct FtsMigrationCounts \{/, 'the migration row counts are public');
like($mig_src, qr/pub struct FtsMigrationReport \{/, 'the migration report is public');
like($mig_src, qr/pub struct FtsMigrator \{/, 'the migrator is public');
like($mig_src, qr/pub fn add_row\(/, 'one content row can be migrated');
like($mig_src, qr/pub fn add_rows\(/, 'a batch of content rows can be migrated');
like($mig_src, qr/pub fn migrate_fts_rows\(/, 'the one-shot migration is public');
like($mig_src, qr/notes_fts/, 'notes_fts is named as a migrated table');
like($mig_src, qr/appointments_fts/, 'appointments_fts is named as a migrated table');
like($mig_src, qr/jawncode_index_fts/, 'jawncode_index_fts is named as a migrated table');
like($mig_src, qr/FtsTable::ALL/, 'the three migrated tables are enumerated');
like($mig_src, qr/fn migrated_notes_and_appointments_match_the_trigger_maintained_index/, 'the crate test pins migration parity with the trigger path');
like($mig_src, qr/fn migrated_jawncode_rows_use_the_six_field_shape/, 'the crate test pins the jawncode six-field shape');
like($mig_src, qr/fn wrong_width_rows_are_refused_and_reruns_replace_by_rowid/, 'the crate test pins refusal and rowid replacement');
like($mig_src, qr/fn empty_migration_stays_empty/, 'the crate test pins the empty migration');
like($maint_src, qr/pub const ALL: \[FtsTable; 3\]/, 'the maintained tables have an ALL list');

like($fts, qr/pub mod maintenance;/, 'the native FTS maintenance module is public');
like($maint_src, qr/pub enum FtsTable \{/, 'the maintained FTS tables are enumerated');
like($maint_src, qr/pub enum FtsChange</, 'the row-change shape is public');
like($maint_src, qr/pub struct FtsMaintainer \{/, 'the maintainer is public');
like($maint_src, qr/pub fn apply\(/, 'a row change can be applied');
like($maint_src, qr/notes_fts/, 'notes_fts trigger parity is named');
like($maint_src, qr/appointments_fts/, 'appointments_fts trigger parity is named');
like($maint_src, qr/fn maintenance_matches_triggers/, 'the crate test pins trigger parity');
like($notes_src, qr/our \$NOTES_FTS_MAINTAINER;/, 'Notes.pm carries the native maintainer hook');
like($notes_src, qr/\$args->\{'maintainer'\}/, 'the maintainer can be overridden per call');
like($maint_src, qr/pub struct FtsChangeFeed \{/, 'the native change feed is public');
like($maint_src, qr/pub enum OwnedFtsChange/, 'feed changes own their field values');
like($maint_src, qr/pub struct FtsFeedReport/, 'a drain reports recorded/coalesced/applied/refused counts');
like($maint_src, qr/pub fn record\(/, 'row writes can be recorded on the feed');
like($maint_src, qr/pub fn coalesce\(/, 'queued changes fold per rowid');
like($maint_src, qr/pub fn drain\(/, 'the feed drains through the maintainer');
like($maint_src, qr/fn feed_folds_insert_update_delete/, 'the crate test pins feed folding to nothing');
like($maint_src, qr/fn feed_delete_then_insert_replaces/, 'the crate test pins delete+insert folding to an update');
like($maint_src, qr/JawncodeIndex/, 'jawncode_index_fts is a maintained FtsTable');
like($maint_src, qr/"jawncode_index_fts"/, 'the jawncode FTS table name is pinned');
like($maint_src, qr/fn feed_drives_appointments_and_jawncode_tables/, 'the crate test pins appointments and jawncode feed parity');
like($maint_src, qr/pub struct FtsIndexSet \{/, 'the native index set owns the three maintained indexes');
like($maint_src, qr/pub fn drain_all\(/, 'the index set drains every maintained table');
like($maint_src, qr/pub fn migrate\(/, 'the index set migrates a table from its content rows');
like($maint_src, qr/fn index_set_drains_each_table_into_its_own_index/, 'the crate test pins per-table feed draining');
like($maint_src, qr/fn index_set_migrates_and_searches_the_three_tables/, 'the crate test pins index-set migration and search');
like($maint_src, qr/fn index_set_applies_a_single_change_directly/, 'the crate test pins a direct single change');
like($notes_src, qr/our \$NOTES_FTS_FEED;/, 'Notes.pm carries the native change-feed hook');
like($notes_src, qr/\$args->\{'feed'\}/, 'the change feed can be overridden per call');

like($fts, qr/pub const BM25_BLOCK_SIZE/, 'the block-max block size is public');
like($fts, qr/pub struct BlockMax \{/, 'the BlockMax summary type is public');
like($fts, qr/pub fn block_max\(/, 'per-term block-max summaries are public');
like($fts, qr/pub fn search_block_max\(/, 'block-max BM25 search is public');
like($fts, qr/fn block_max_bm25_matches_search_and_prunes/, 'the crate test pins block-max parity');
like($notes_src, qr/our \$NOTES_FTS_BRIDGE;/, 'Notes.pm carries the native FTS bridge hook');
like($notes_src, qr/\$opts->\{'bridge'\}/, 'the bridge can be overridden per call');

# The bridge answers notes_fts_search before the SQLite FTS5 path.
unshift @INC, "$root/lib";
require JawnOS::Domain::Loader;
eval { subs::preload(qw(notes_fts_search notes_fts_available legacy_fts_maintain legacy_fts_config)) };
{
	my @calls;
	local $subs::NOTES_FTS_BRIDGE = sub {
		my ($terms, $opts) = @_;
		push @calls, [ $terms, $opts ];
		return [ 'u-1', 'u-2' ];
	};
	# The availability probe is not reached when the bridge answers.
	local *subs::notes_fts_available = sub { die 'availability should not be probed' };
	my $hits = subs::notes_fts_search('alpha beta', { limit => 5 });
	is_deeply($hits, [ 'u-1', 'u-2' ], 'the native bridge answers the search first');
	is(scalar @calls, 1, 'the bridge was called once');
	is($calls[0][0], 'alpha beta', 'the bridge receives the raw terms');
	is($calls[0][1]{limit}, 5, 'the bridge receives the clamped limit');
}
{
	my $probes = 0;
	local *subs::notes_fts_available = sub { $probes++; return 0 };
	local $subs::NOTES_FTS_BRIDGE = sub { return undef };
	my $none = subs::notes_fts_search('alpha', { limit => 3 });
	is($none, undef, 'a declining bridge falls through to the legacy path');
	is($probes, 1, 'the legacy availability probe ran on fallback');
}
{
	local *subs::notes_fts_available = sub { return 0 };
	local $subs::NOTES_FTS_BRIDGE = undef;
	my $hits = subs::notes_fts_search('alpha', {
		bridge => sub { my ($terms, $opts) = @_; return [ 'opt-uuid' ]; },
	});
	is_deeply($hits, [ 'opt-uuid' ], 'a per-call bridge option wins over the package hook');
}

# The maintainer answers legacy_fts_maintain before the SQLite external-content path.
{
	local *subs::legacy_fts_config = sub {
		return { table => 'notes', fts => 'notes_fts', cols => [ 'text', 'app' ] };
	};
	local *subs::legacy_fts_available = sub { die 'legacy availability should not be probed when the maintainer answers' };
	my @calls;
	local $subs::NOTES_FTS_MAINTAINER = sub {
		my ($op, $table, $args) = @_;
		push @calls, [ $op, $table ];
		return 1;
	};
	my $ok = subs::legacy_fts_maintain('insert', 'notes', { row => { text => 'x', app => 'notes', _fts_rowid => 7 } });
	is($ok, 1, 'the native maintainer handles legacy_fts_maintain first');
	is_deeply(\@calls, [ [ 'insert', 'notes' ] ], 'the maintainer receives the op and table');
}
{
	local *subs::legacy_fts_config = sub {
		return { table => 'notes', fts => 'notes_fts', cols => [ 'text', 'app' ] };
	};
	local *subs::legacy_fts_available = sub { return 0 };
	local $subs::NOTES_FTS_MAINTAINER = sub { return 0 };
	my $ok = subs::legacy_fts_maintain('insert', 'notes', { row => { text => 'x', app => 'notes', _fts_rowid => 7 } });
	is($ok, 0, 'a declining maintainer falls through to the legacy availability check');
}
{
	local *subs::legacy_fts_config = sub {
		return { table => 'notes', fts => 'notes_fts', cols => [ 'text', 'app' ] };
	};
	local *subs::legacy_fts_available = sub { die 'availability should not be probed' };
	my @calls;
	my $ok = subs::legacy_fts_maintain('delete', 'notes', {
		old_rows => [ { _fts_rowid => 9, text => 'old', app => 'notes' } ],
		maintainer => sub {
			my ($op, $table, $args) = @_;
			push @calls, [ $op, $table, $args->{old_rows}[0]{_fts_rowid} ];
			return 1;
		},
	});
	is($ok, 1, 'a per-call maintainer option wins over the package hook');
	is_deeply(\@calls, [ [ 'delete', 'notes', 9 ] ], 'the per-call maintainer receives the change');
}

# The change feed records every normalised row change; it never skips the
# SQLite path, a dying feed cannot fail the write, and a native maintainer
# that already answered the change is not also told.
{
	local *subs::legacy_fts_config = sub {
		return { table => 'notes', fts => 'notes_fts', cols => [ 'text', 'app' ] };
	};
	local *subs::legacy_fts_available = sub { return 1 };
	my @indexed;
	local *subs::legacy_fts_index_row = sub { push @indexed, [ 'insert', $_[1]{_fts_rowid} ]; return 1 };
	local *subs::legacy_fts_delete_row = sub { push @indexed, [ 'delete', $_[1]{_fts_rowid} ]; return 1 };
	my @changes;
	local $subs::NOTES_FTS_FEED = sub { push @changes, $_[0] };

	my $ok = subs::legacy_fts_maintain('insert', 'notes', {
		rowid => 7,
		row   => { text => 'alpha', app => 'notes' },
	});
	is($ok, 1, 'the write still takes the SQLite path when a feed is set');
	is_deeply([ @{$changes[0]}{qw(op table fts rowid)} ], [ 'insert', 'notes', 'notes_fts', 7 ],
		'the feed receives an insert change');
	is_deeply($changes[0]{new}, [ 'alpha', 'notes' ], 'the insert new values are in column order');
	is_deeply($changes[0]{old}, [], 'an insert has no old values');
	is_deeply(\@indexed, [ [ 'insert', 7 ] ], 'the SQLite index row was written once');

	@changes = ();
	$ok = subs::legacy_fts_maintain('update', 'notes', {
		old_rows => [ { _fts_rowid => 9, text => 'old', app => 'notes' } ],
		data     => { text => 'new' },
	});
	is($ok, 1, 'the update still takes the SQLite path with a feed');
	is_deeply([ @{$changes[0]}{qw(op old new)} ],
		[ 'update', [ 'old', 'notes' ], [ 'new', 'notes' ] ],
		'an update change carries the merged old/new values');
	is($changes[0]{rowid}, 9, 'the update change is keyed by rowid');

	@changes = ();
	$ok = subs::legacy_fts_maintain('delete', 'notes', {
		old_rows => [ { _fts_rowid => 9, text => 'new', app => 'notes' } ],
	});
	is($ok, 1, 'the delete still takes the SQLite path with a feed');
	is_deeply([ @{$changes[0]}{qw(op old new)} ], [ 'delete', [ 'new', 'notes' ], [] ],
		'a delete change carries the old values and no new ones');

	my @opt;
	$ok = subs::legacy_fts_maintain('delete', 'notes', {
		old_rows => [ { _fts_rowid => 10, text => 'x', app => 'notes' } ],
		feed     => sub { push @opt, $_[0]{rowid} },
	});
	is_deeply(\@opt, [ 10 ], 'a per-call feed option wins over the package hook');
	is($ok, 1, 'the per-call feed write still succeeds');

	$ok = subs::legacy_fts_maintain('delete', 'notes', {
		old_rows => [ { _fts_rowid => 11, text => 'x', app => 'notes' } ],
		feed     => sub { die "feed down\n" },
	});
	is($ok, 1, 'a dying feed cannot fail the write');

	@changes = ();
	@indexed = ();
	local $subs::NOTES_FTS_MAINTAINER = sub { return 1 };
	$ok = subs::legacy_fts_maintain('insert', 'notes', {
		rowid => 8,
		row   => { text => 'z', app => 'notes' },
	});
	is($ok, 1, 'the native maintainer still answers first');
	is(scalar @changes, 0, 'an answered native change is not also recorded to the feed');
	is(scalar @indexed, 0, 'an answered native change skips the SQLite path');
}

# ---- legacy_fts_old_rows selects every content row when no filter is given ----
{
	require DBI;
	require File::Temp;
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	mkdir "$dir/database" or die "mkdir fixture database: $!";
	my $db_file = "$dir/database/jawnos.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db_file", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do(q{
		create table notes (
			uuid varchar(255) unique, timestamp varchar(255), server_time varchar(255),
			app varchar(255), device varchar(255), text longtext, ost varchar(25),
			category varchar(255), status varchar(255) default 'open'
		)
	});
	my $ins = $dbh->prepare('insert into notes (uuid, timestamp, server_time, app, text, ost) values (?,?,?,?,?,?)');
	$ins->execute('n1', '1700000000000', '1700000000000', 'notes', 'alpha launch notes', '');
	$ins->execute('n2', '1700000001000', '1700000001000', 'work',  'beta budget review', '');
	$ins->finish;
	$dbh->disconnect;
	$gb::database_holder = {};
	$subs::install_dir = $dir;
	require JawnOS::Domain::Key;
	require JawnOS::Domain::Notes;
	my $rows = subs::legacy_fts_old_rows('notes');
	is(scalar(@$rows), 2, 'no filter selects every content row for migration');
	is_deeply([ map { $_->{'_fts_rowid'} } @$rows ], [ 1, 2 ], 'rows come back in rowid order');
	is_deeply([ map { $_->{'text'} } @$rows ], [ 'alpha launch notes', 'beta budget review' ], 'the indexed fields are selected in table order');
	my $filtered = subs::legacy_fts_old_rows('notes', { uuid => 'n2' });
	is(scalar(@$filtered), 1, 'a filter still narrows to matching rows');
	is($filtered->[0]{'app'}, 'work', 'the filtered row carries its fields');
}

# Build and run the crate tests when cargo is here.
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 1 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$root/engine/Cargo.toml' -p jawnql-fts 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnql-fts passes (including block-max bm25)') or diag($out);
	like($out, qr/fts_migration::tests::migrated_notes_and_appointments_match_the_trigger_maintained_index \.\.\. ok/,
		'the native FTS migration crate tests ran and passed');
}

done_testing;
