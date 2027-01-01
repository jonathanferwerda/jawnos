#!/usr/bin/perl
# jawnql_usability.pl - call-type usability matrix for jawnql (job 00001312).
#
#   perl scripts/jawnql_usability.pl                 # full 87-probe matrix, summary
#   perl scripts/jawnql_usability.pl --json          # machine-readable result
#   perl scripts/jawnql_usability.pl --report FILE   # write a dated markdown table
#   perl scripts/jawnql_usability.pl --check         # exit 1 on an unaccounted failure
#   perl scripts/jawnql_usability.pl --only filter   # one category
#   perl scripts/jawnql_usability.pl --writes 4      # store-path writes pass ops
#
# Owner direction (job 00001312): jawnql must be usable, so every type of
# database call the house makes is exercised against the engine, not only the
# sampled bench shapes. Each probe is one statement of a call type (SELECT,
# joins, subqueries, CTE, views, JSON, date/time, aggregates, FTS, PRAGMA,
# DML, ...) declared below with the category it covers.
#
# The harness builds a deterministic SQLite fixture database (fixture values
# only - never the live house DB), runs every probe on SQLite for the golden
# result (scripts/jawnql_differential.pl's typed-cell wrapper), runs the same
# statement through the jawnql read path (scripts/jawnql_dualread_adapter.pl,
# which drives `jawnql bench --rows` over a copy of the fixture), and
# classifies each probe:
#
#   pass         both engines ok, columns and canonical values equal
#   diff         both engines ok, the result (or allowed order) differs
#   gap          jawnql answered pending with a code (a gap job must exist)
#   error        jawnql returned a query error
#   write_path   the read bench adapter refused a DML/DDL statement (writes
#                are exercised by the store/exec crate tests and the SQL
#                corpus classification, job 00001277/00001312)
#   unavailable  no jawnql binary on this host (set --jawnql-bin / JAWNQL_BIN)
#
# The store-path writes pass (`--writes N`, default 4) runs `jawnql bench
# --writes N` over the fixture and turns its verified sampled DML shapes
# (settings upsert, appointments insert/update/delete, cache put/delete) and
# its durable group-commit measurements (insert/update/delete ops, single
# commit latency) into additional write probes (job 00001337).
#
# Every non-pass probe declares the gap job that owns it. --check fails when a
# probe fails without a declared gap job, or when a probe declared as a gap
# now passes (the job id is stale) - so a failure is never hidden and a fix is
# noticed.
#
# Exit: 0 ok / all failures accounted for; 1 --check found a failure without a
# gap job or a stale gap; 2 bad arguments.
use strict;
use warnings;
use utf8;

BEGIN { $ENV{'TZ'} = 'UTC' }

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use DBI;
use File::Basename qw(dirname);
use File::Spec;
use File::Temp qw(tempdir tempfile);
use FindBin;
use IPC::Open2 qw(open2);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Getopt::Long qw(GetOptionsFromArray);
use Symbol qw(gensym);

my $ROOT = abs_path("$FindBin::Bin/..");
my $json = JSON::PP->new->canonical;

my %opt;
my $ok = GetOptionsFromArray(\@ARGV, \%opt,
	'json', 'report=s', 'check', 'only=s', 'db=s', 'jawnql-bin=s',
	'adapter=s', 'writes=i', 'help|h');

sub usage {
	print <<'USAGE';
usage: perl scripts/jawnql_usability.pl [OPTIONS]

  --db PATH          existing SQLite fixture/house copy (default: build the
                     deterministic fixture in a temp dir)
  --jawnql-bin PATH  jawnql engine binary (default JAWNQL_BIN, staged
                     perl/jawnql/jawnql, engine/target/{release,debug}/jawnql)
  --adapter PATH     dual-read adapter command (default
                     scripts/jawnql_dualread_adapter.pl)
  --only CATEGORY    run one probe category (read, filter, order, aggregate,
                     join, subquery, set, cte, view, window, json, datetime,
                     text, rowid, from, values, const, catalog, fts, write)
  --json             print the machine-readable report only
  --report FILE      write a dated markdown table to FILE
  --writes N         ops per store-write shape for the `jawnql bench --writes`
                     store-path writes pass (default 4; 0 disables it)
  --check            exit 1 on an unaccounted failure or a stale gap job id
  -h, --help         this text
USAGE
}

if (!$ok) {
	print STDERR "jawnql_usability: bad arguments (see --help)\n";
	exit 2;
}
if ($opt{help}) { usage(); exit 0 }

my $fixture_mode = defined $opt{db} ? 'existing' : 'built';

# --- the probe matrix --------------------------------------------------------
# category, name, sql, and the gap job id that owns a known non-pass answer
# (undef: the probe is expected to pass; a failure is an unaccounted gap).
my @PROBES = (
	# SELECT lists, wildcards, aliases
	{ cat => 'read', name => 'select_star_limit',
	  sql => q{SELECT * FROM appointments ORDER BY uuid LIMIT 2},
	  gap => '00001333' },
	{ cat => 'read', name => 'select_list_aliases',
	  sql => q{SELECT app AS a, setting AS s, value AS v FROM settings ORDER BY setting, value, device, uuid LIMIT 5} },
	{ cat => 'read', name => 'select_expression',
	  sql => q{SELECT app, substr(setting, 1, 2) AS s2, length(value) AS len FROM settings ORDER BY setting, value, device, uuid LIMIT 4} },

	# WHERE comparisons, IN, BETWEEN, LIKE, NULL tests
	{ cat => 'filter', name => 'where_eq',
	  sql => q{SELECT uuid FROM appointments WHERE app = 'music' ORDER BY uuid} },
	{ cat => 'filter', name => 'where_in_list',
	  sql => q{SELECT setting, app FROM settings WHERE setting IN ('pos', 'mab') AND value IN ('person', 'vendor') ORDER BY setting, app, device} },
	{ cat => 'filter', name => 'where_between',
	  sql => q{SELECT setting FROM settings WHERE setting BETWEEN 'pos' AND 'radio' ORDER BY setting, value, device, uuid LIMIT 6} },
	{ cat => 'filter', name => 'where_not_between',
	  sql => q{SELECT count(*) AS n FROM settings WHERE id NOT BETWEEN 2 AND 4} },
	{ cat => 'filter', name => 'where_is_null',
	  sql => q{SELECT count(*) AS n FROM appointments WHERE stop_seen IS NULL} },
	{ cat => 'filter', name => 'where_is_not_null',
	  sql => q{SELECT count(*) AS n FROM appointments WHERE stop_seen IS NOT NULL} },
	{ cat => 'filter', name => 'where_like',
	  sql => q{SELECT setting FROM settings WHERE setting LIKE 'p%' ORDER BY setting, value, device, uuid} },
	{ cat => 'filter', name => 'where_like_escape',
	  sql => q{SELECT setting FROM settings WHERE setting LIKE 'pos\_%' ESCAPE '\' ORDER BY setting, value, device, uuid},
	  gap => '00001283' },
	{ cat => 'filter', name => 'where_collate_nocase',
	  sql => q{SELECT count(*) AS n FROM people WHERE name = 'TESTING' COLLATE NOCASE},
	  gap => '00001283' },
	{ cat => 'filter', name => 'where_glob',
	  sql => q{SELECT setting FROM settings WHERE setting GLOB 'p*' ORDER BY setting, value, device, uuid} },

	# ORDER BY (expressions, NULLs, ties), LIMIT/OFFSET, DISTINCT
	{ cat => 'order', name => 'order_by_expression',
	  sql => q{SELECT app FROM appointments ORDER BY cast(timestamp AS INTEGER) DESC, uuid LIMIT 3} },
	{ cat => 'order', name => 'order_by_nulls',
	  sql => q{SELECT stop_seen FROM appointments ORDER BY stop_seen, uuid LIMIT 4} },
	{ cat => 'order', name => 'order_by_ties',
	  sql => q{SELECT uuid FROM appointments ORDER BY app, rowid LIMIT 4} },
	{ cat => 'order', name => 'limit_offset',
	  sql => q{SELECT uuid FROM appointments ORDER BY uuid LIMIT 2 OFFSET 1} },
	{ cat => 'order', name => 'limit_minus_one_offset',
	  sql => q{SELECT uuid FROM appointments ORDER BY uuid LIMIT -1 OFFSET 2},
	  gap => '00001282' },
	{ cat => 'order', name => 'distinct',
	  sql => q{SELECT DISTINCT app FROM appointments ORDER BY app},
	  gap => '00001333' },
	{ cat => 'order', name => 'distinct_count',
	  sql => q{SELECT count(DISTINCT app) AS n FROM appointments} },

	# GROUP BY / HAVING and aggregates
	{ cat => 'aggregate', name => 'group_by_having',
	  sql => q{SELECT app, count(*) AS n FROM appointments GROUP BY app HAVING count(*) > 0 ORDER BY app} },
	{ cat => 'aggregate', name => 'aggregates_core',
	  sql => q{SELECT count(*) AS c, sum(id) AS s, avg(id) AS a, min(id) AS mi, max(id) AS ma FROM settings} },
	{ cat => 'aggregate', name => 'sum_compensated_real',
	  sql => q{SELECT sum(cast(value AS REAL)) AS s FROM settings WHERE value GLOB '[0-9]*'} },
	{ cat => 'aggregate', name => 'group_concat_member_order', allow => 'group_concat_order',
	  sql => q{SELECT group_concat(setting) AS g FROM settings ORDER BY 1} },
	{ cat => 'aggregate', name => 'scalar_two_arg_max_min',
	  sql => q{SELECT max(app, setting) AS mx, min(app, setting) AS mn FROM settings LIMIT 1},
	  gap => '00001293' },

	# joins
	{ cat => 'join', name => 'join_inner',
	  sql => q{SELECT a.uuid, s.value FROM appointments a JOIN settings s ON s.app = a.app ORDER BY a.uuid, s.device, s.uuid LIMIT 5} },
	{ cat => 'join', name => 'join_left',
	  sql => q{SELECT a.uuid, s.value FROM appointments a LEFT JOIN settings s ON s.app = a.app ORDER BY a.uuid, s.device, s.uuid LIMIT 5} },
	{ cat => 'join', name => 'join_cross',
	  sql => q{SELECT a.uuid, s.setting FROM appointments a CROSS JOIN settings s ORDER BY a.uuid, s.setting, s.device, s.uuid LIMIT 3} },
	{ cat => 'join', name => 'join_extra_on_equality',
	  sql => q{SELECT a.uuid FROM appointments a JOIN settings s ON s.app = a.app AND s.setting = 'pos' ORDER BY a.uuid, s.device, s.uuid LIMIT 5} },

	# subqueries
	{ cat => 'subquery', name => 'subquery_scalar',
	  sql => q{SELECT app FROM appointments WHERE timestamp = (SELECT min(timestamp) FROM appointments) ORDER BY app, uuid LIMIT 3} },
	{ cat => 'subquery', name => 'subquery_in_uncorrelated',
	  sql => q{SELECT uuid FROM appointments WHERE app IN (SELECT app FROM settings WHERE setting = 'pos' ORDER BY app LIMIT 5) ORDER BY uuid LIMIT 5} },
	{ cat => 'subquery', name => 'subquery_exists_uncorrelated',
	  sql => q{SELECT count(*) AS n FROM appointments a WHERE EXISTS (SELECT 1 FROM settings s WHERE s.setting = 'pos')} },
	{ cat => 'subquery', name => 'subquery_exists_correlated',
	  sql => q{SELECT uuid FROM appointments a WHERE EXISTS (SELECT 1 FROM settings s WHERE s.app = a.app AND s.setting = 'pos') ORDER BY uuid LIMIT 5} },
	{ cat => 'subquery', name => 'subquery_not_exists_correlated',
	  sql => q{SELECT uuid FROM appointments a WHERE NOT EXISTS (SELECT 1 FROM settings s WHERE s.app = a.app AND s.setting = 'mab') ORDER BY uuid LIMIT 5} },

	# set operations
	{ cat => 'set', name => 'union_all',
	  sql => q{SELECT app FROM appointments UNION ALL SELECT app FROM settings ORDER BY app LIMIT 6},
	  gap => '00001331' },
	{ cat => 'set', name => 'union_order',
	  sql => q{SELECT app FROM settings WHERE setting = 'pos' UNION SELECT app FROM settings WHERE setting = 'mab' ORDER BY app} },
	{ cat => 'set', name => 'except',
	  sql => q{SELECT app FROM settings WHERE setting = 'pos' EXCEPT SELECT app FROM settings WHERE setting = 'mab' ORDER BY app} },
	{ cat => 'set', name => 'intersect',
	  sql => q{SELECT app FROM settings WHERE setting = 'pos' INTERSECT SELECT app FROM settings WHERE setting = 'mab' ORDER BY app} },

	# CTEs, views
	{ cat => 'cte', name => 'cte_plain',
	  sql => q{WITH pos AS (SELECT app FROM settings WHERE setting = 'pos') SELECT app FROM pos ORDER BY app},
	  gap => '00001333' },
	{ cat => 'cte', name => 'cte_recursive',
	  sql => q{WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT count(*) AS n FROM cnt},
	  gap => '00001288' },
	{ cat => 'view', name => 'view_select',
	  sql => q{SELECT app, n FROM usability_counts ORDER BY app},
	  gap => '00001334' },

	# window functions
	{ cat => 'window', name => 'window_row_number',
	  sql => q{SELECT app, row_number() OVER (PARTITION BY app ORDER BY uuid) AS rn FROM appointments ORDER BY app, rn LIMIT 3},
	  gap => '00001286' },
	{ cat => 'window', name => 'window_count_over',
	  sql => q{SELECT app, count(*) OVER (PARTITION BY app) AS c FROM appointments ORDER BY app, uuid LIMIT 3},
	  gap => '00001286' },

	# JSON
	{ cat => 'json', name => 'json_extract_literal',
	  sql => q{SELECT json_extract('{"a":1,"b":[2,3]}', '$.b[1]') AS v},
	  gap => '00001284' },
	{ cat => 'json', name => 'json_object_column',
	  sql => q{SELECT json_object('app', app, 'n', 1) AS v FROM appointments ORDER BY uuid LIMIT 2} },
	{ cat => 'json', name => 'json_each_table',
	  sql => q{SELECT a.uuid, j.value FROM appointments a, json_each('["x","y"]') j ORDER BY a.uuid, j.value LIMIT 4} },
	{ cat => 'json', name => 'json_valid_column',
	  sql => q{SELECT count(*) AS n FROM settings WHERE json_valid(value) = 0} },

	# date/time
	{ cat => 'datetime', name => 'date_unixepoch_column',
	  sql => q{SELECT date(cast(timestamp AS INTEGER) / 1000, 'unixepoch') AS d FROM appointments ORDER BY timestamp, uuid LIMIT 2} },
	{ cat => 'datetime', name => 'strftime_localtime_column',
	  sql => q{SELECT strftime('%Y-%m', cast(timestamp AS INTEGER) / 1000, 'unixepoch') AS m FROM appointments ORDER BY timestamp, uuid LIMIT 2} },
	{ cat => 'datetime', name => 'select_without_from_datetime',
	  sql => q{SELECT date(cast(1754617143453 AS INTEGER) / 1000, 'unixepoch', 'localtime') AS d},
	  gap => '00001284' },

	# text functions, rowid
	{ cat => 'text', name => 'text_functions',
	  sql => q{SELECT upper(app) AS u, length(setting) AS l, substr(value, 1, 3) AS s, trim(app) AS t FROM settings ORDER BY setting, value, device, uuid LIMIT 3} },
	{ cat => 'text', name => 'text_replace_coalesce',
	  sql => q{SELECT coalesce(nullif(stop_seen, ''), 'none') AS s, replace(app, 'music', 'm') AS r FROM appointments ORDER BY uuid LIMIT 3} },
	{ cat => 'rowid', name => 'rowid_column',
	  sql => q{SELECT rowid, app FROM appointments ORDER BY rowid LIMIT 3} },
	{ cat => 'rowid', name => 'rowid_lookup',
	  sql => q{SELECT app FROM appointments WHERE rowid = 2} },

	# FROM forms, VALUES, SELECT without FROM
	{ cat => 'from', name => 'schema_qualified_from',
	  sql => q{SELECT app FROM main.appointments ORDER BY uuid LIMIT 2},
	  gap => '00001297' },
	{ cat => 'from', name => 'indexed_by',
	  sql => q{SELECT app FROM appointments INDEXED BY appointments_app WHERE app = 'music' ORDER BY uuid},
	  gap => '00001296' },
	{ cat => 'values', name => 'standalone_values',
	  sql => q{VALUES (1, 'a'), (2, 'b')},
	  gap => '00001294' },
	{ cat => 'const', name => 'select_without_from_literals',
	  sql => q{SELECT 1 AS one, 'a' AS txt, 2 + 3 AS five},
	  gap => '00001284' },

	# catalog / schema reads
	{ cat => 'catalog', name => 'sqlite_master_types',
	  sql => q{SELECT type, count(*) AS n FROM sqlite_master GROUP BY type ORDER BY type} },
	{ cat => 'catalog', name => 'pragma_table_info',
	  sql => q{SELECT name FROM pragma_table_info('appointments') ORDER BY cid} },
	{ cat => 'catalog', name => 'pragma_index_list',
	  sql => q{SELECT name FROM pragma_index_list('settings') ORDER BY name},
	  gap => '00001332' },

	# FTS5
	{ cat => 'fts', name => 'fts_match',
	  sql => q{SELECT rowid FROM appointments_fts WHERE appointments_fts MATCH 'music' ORDER BY rowid} },

	# DML/DDL: the read bench adapter cannot run writes; they are exercised by
	# the store/exec crate tests and the corpus classification (00001277).
	{ cat => 'write', name => 'insert_values', write => 1,
	  sql => q{INSERT INTO settings (setting, value, app, device, uuid) VALUES ('probe', 'x', 'usability', 'all', 'u-probe')} },
	{ cat => 'write', name => 'insert_or_replace', write => 1,
	  sql => q{INSERT OR REPLACE INTO settings (setting, value, app, device, uuid) VALUES ('probe', 'x', 'usability', 'all', 'u-probe')},
	  gap => '00001292' },
	{ cat => 'write', name => 'update_simple', write => 1,
	  sql => q{UPDATE settings SET value = 'y' WHERE setting = 'pos'} },
	{ cat => 'write', name => 'update_returning', write => 1,
	  sql => q{UPDATE settings SET value = 'y' WHERE setting = 'probe' RETURNING uuid},
	  gap => '00001292' },
	{ cat => 'write', name => 'insert_multi_row', write => 1,
	  sql => q{INSERT INTO settings (setting, value, app, device, uuid) VALUES ('probe', 'x', 'usability', 'all', 'u-probe-1'), ('probe', 'y', 'usability', 'all', 'u-probe-2')} },
	{ cat => 'write', name => 'insert_select', write => 1,
	  sql => q{INSERT INTO settings (setting, value, app, device, uuid) SELECT setting, value, app, device, uuid FROM settings WHERE id = 1},
	  gap => '00001295' },
	{ cat => 'write', name => 'insert_default_values', write => 1,
	  sql => q{INSERT INTO settings DEFAULT VALUES},
	  gap => '00001295' },
	{ cat => 'write', name => 'delete', write => 1,
	  sql => q{DELETE FROM settings WHERE setting = 'probe'} },
	{ cat => 'write', name => 'transaction_begin', write => 1,
	  sql => q{BEGIN} },
	{ cat => 'write', name => 'transaction_rollback', write => 1,
	  sql => q{ROLLBACK} },
	{ cat => 'write', name => 'savepoint', write => 1,
	  sql => q{SAVEPOINT usab_sp} },
	{ cat => 'write', name => 'ddl_create_table', write => 1,
	  sql => q{CREATE TABLE usability_probe (id INTEGER PRIMARY KEY, note TEXT)} },
	{ cat => 'write', name => 'ddl_alter_table', write => 1,
	  sql => q{ALTER TABLE usability_probe ADD COLUMN note2 TEXT} },
	{ cat => 'write', name => 'ddl_drop_table', write => 1,
	  sql => q{DROP TABLE usability_probe} },
	{ cat => 'write', name => 'ddl_create_trigger', write => 1,
	  sql => q{CREATE TRIGGER usability_trig AFTER INSERT ON settings BEGIN SELECT 1; END},
	  gap => '00001340' },
	{ cat => 'write', name => 'ddl_create_index', write => 1,
	  sql => q{CREATE INDEX usability_value_idx ON settings (value)} },
	{ cat => 'write', name => 'fts_rebuild', write => 1,
	  sql => q{INSERT INTO appointments_fts (appointments_fts) VALUES ('rebuild')} },
	{ cat => 'write', name => 'pragma_integrity_check', write => 1,
	  sql => q{PRAGMA integrity_check},
	  gap => '00001339' },
);

my %CATEGORIES = map { $_ => 1 } @PROBES;

# --- the deterministic fixture database -------------------------------------

my @FIXTURE_DDL = (
	q{PRAGMA foreign_keys = OFF},
	q{CREATE TABLE appointments (app TEXT NOT NULL, timestamp TEXT NOT NULL, data TEXT, type TEXT, status TEXT, stop_seen TEXT, uuid TEXT NOT NULL, notes TEXT)},
	q{CREATE INDEX appointments_app ON appointments (app)},
	q{CREATE TABLE settings (setting TEXT, value TEXT, timestamp TEXT, id INTEGER PRIMARY KEY, app TEXT, server_time TEXT, device TEXT, uuid TEXT UNIQUE)},
	q{CREATE INDEX settings_setting ON settings (setting)},
	q{CREATE TABLE people (name TEXT NOT NULL)},
);

my @FIXTURE_ROWS = (
	# appointments: four apps, TEXT timestamps (the house stores them as text)
	[ q{INSERT INTO appointments (app, timestamp, type, status, stop_seen, uuid, notes) VALUES ('music', '1754617143000', 'start', 'ok', NULL, 'u-a1', 'listen to music')} ],
	[ q{INSERT INTO appointments (app, timestamp, type, status, stop_seen, uuid, notes) VALUES ('music', '1754617143453', 'stop', 'ok', '', 'u-a2', 'music done')} ],
	[ q{INSERT INTO appointments (app, timestamp, type, status, stop_seen, uuid, notes) VALUES ('wash_hands', '1754617144000', 'record', 'ok', '1754617145000', 'u-a3', 'soap water')} ],
	[ q{INSERT INTO appointments (app, timestamp, type, status, stop_seen, uuid, notes) VALUES ('wash_hands', '1754617145123', 'start', 'ok', NULL, 'u-a4', 'wash again')} ],
	[ q{INSERT INTO appointments (app, timestamp, type, status, stop_seen, uuid, notes) VALUES ('notes', '1754617146000', 'record', 'ok', NULL, 'u-a5', 'a note')} ],
	[ q{INSERT INTO appointments (app, timestamp, type, status, stop_seen, uuid, notes) VALUES ('radio', '1754617147000', 'start', 'ok', NULL, 'u-a6', 'cbc radio')} ],
	# settings: pos/mab/misc rows across devices
	[ q{INSERT INTO settings (setting, value, timestamp, id, app, device, uuid) VALUES ('pos', 'person', '1754617143000', 1, 'phone', 'all', 'u-s1')} ],
	[ q{INSERT INTO settings (setting, value, timestamp, id, app, device, uuid) VALUES ('mab', 'vendor', '1754617143001', 2, 'phone', 'all', 'u-s2')} ],
	[ q{INSERT INTO settings (setting, value, timestamp, id, app, device, uuid) VALUES ('pos', 'person', '1754617143002', 3, 'work', 'all', 'u-s3')} ],
	[ q{INSERT INTO settings (setting, value, timestamp, id, app, device, uuid) VALUES ('mab', 'corporation', '1754617143003', 4, 'work', 'all', 'u-s4')} ],
	[ q{INSERT INTO settings (setting, value, timestamp, id, app, device, uuid) VALUES ('phones', '2', '1754617143004', 5, 'phone', 'all', 'u-s5')} ],
	[ q{INSERT INTO settings (setting, value, timestamp, id, app, device, uuid) VALUES ('phone', '1', '1754617143005', 6, 'phone', 'all', 'u-s6')} ],
	[ q{INSERT INTO settings (setting, value, timestamp, id, app, device, uuid) VALUES ('workspace_desk_note', 'x', '1754617143006', 7, 'misc', 'all', 'u-s7')} ],
	[ q{INSERT INTO settings (setting, value, timestamp, id, app, device, uuid) VALUES ('currency', '{"code":"CAD"}', '1754617143007', 8, 'misc', 'all', 'u-s8')} ],
	# people
	[ q{INSERT INTO people (name) VALUES ('testing')} ],
	[ q{INSERT INTO people (name) VALUES ('testing two')} ],
);

my @FIXTURE_POST = (
	q{CREATE VIEW usability_counts AS SELECT app, count(*) AS n FROM appointments GROUP BY app},
	q{CREATE VIRTUAL TABLE appointments_fts USING fts5(app, notes, content='appointments', content_rowid='rowid')},
	q{INSERT INTO appointments_fts (rowid, app, notes) SELECT rowid, app, notes FROM appointments},
);

sub build_fixture {
	my $dir = tempdir('jawnql-usability-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $db = File::Spec->catfile($dir, 'usability.db');
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', {
		RaiseError => 1, PrintError => 0, sqlite_unicode => 1, AutoCommit => 1,
	});
	for my $stmt (@FIXTURE_DDL) { $dbh->do($stmt) }
	for my $row (@FIXTURE_ROWS) { $dbh->do($row->[0]) }
	for my $stmt (@FIXTURE_POST) { $dbh->do($stmt) }
	$dbh->disconnect;
	return $db;
}

# --- canonical values and SQLite goldens -------------------------------------

sub quote_ident {
	my ($name) = @_;
	$name =~ s/"/""/g;
	return '"' . $name . '"';
}

sub canon_value {
	my ($type, $v) = @_;
	return undef if !defined $type || $type eq 'null';
	return "$v" if $type eq 'integer';
	return sprintf('%.17g', $v) if $type eq 'real';
	return unpack('H*', "$v") if $type eq 'blob';
	return "$v";
}

sub infer_type {
	my ($v) = @_;
	return 'null' unless defined $v;
	return 'text' if $v =~ /\A[+-]?0\d/;
	return 'integer' if $v =~ /\A[+-]?(?:0|[1-9]\d*)\z/;
	return 'real' if $v =~ /\A[+-]?(?:\d+\.\d*|\.\d+|\d+)(?:[eE][+-]?\d+)?\z/;
	return 'text';
}

# Run one read probe on SQLite. Types come from SQLite's typeof() through a
# wrapper subquery so text '1' and integer 1 stay distinct; PRAGMA/EXPLAIN
# cannot be wrapped and fall back to inferring the Perl scalar type.
sub sqlite_run {
	my ($dbh, $sql) = @_;
	my $q = $sql;
	$q =~ s/;\s*\z//;
	$q =~ s/^\s+|\s+\z//g;
	my $sth = $dbh->prepare($q);
	return { error => $dbh->errstr || 'prepare failed' } unless $sth;
	unless ($sth->execute) {
		my $err = $sth->errstr || $dbh->errstr || 'execute failed';
		return { error => $err };
	}
	my @cols = @{ $sth->{NAME} || [] };
	my @rows;
	my $wrapped;
	if (@cols) {
		my @sel;
		for my $i (0 .. $#cols) {
			my $qi = quote_ident($cols[$i]);
			push @sel, "typeof($qi) AS __t$i", "$qi AS __v$i";
		}
		my $wrap = 'SELECT ' . join(', ', @sel) . ' FROM (' . $q . ') AS __w';
		my $w = $dbh->prepare($wrap);
		if ($w && $w->execute) {
			$wrapped = $w;
			while (my @r = $w->fetchrow_array) {
				my @cells;
				for my $i (0 .. $#cols) {
					my ($t, $v) = ($r[$i * 2], $r[$i * 2 + 1]);
					push @cells, canon_value($t, $v);
				}
				push @rows, \@cells;
			}
			$w->finish;
		}
	}
	if (!$wrapped) {
		my $s2 = $dbh->prepare($q);
		if ($s2 && $s2->execute) {
			while (my $row = $s2->fetchrow_arrayref) {
				push @rows, [ map { my $t = infer_type($_); defined $_ ? "$_" : undef } @$row ];
			}
			$s2->finish;
		} elsif ($s2) {
			return { error => $s2->errstr || $dbh->errstr || 'execute failed' };
		}
	}
	$sth->finish;
	return { columns => \@cols, rows => \@rows };
}

# --- jawnql leg: the dual-read adapter ---------------------------------------

my $engine_bin = $opt{'jawnql-bin'} // $ENV{'JAWNQL_BIN'};
my $adapter = $opt{adapter} // File::Spec->catfile($ROOT, 'scripts', 'jawnql_dualread_adapter.pl');

# Resolve the engine binary the same way the adapter does when no path is
# given: JAWNQL_BIN / JAWNQL, the staged perl/jawnql/jawnql, then the release
# or debug engine build.
sub resolve_engine_bin {
	return $engine_bin if defined $engine_bin && length $engine_bin;
	for my $v ($ENV{'JAWNQL_BIN'}, $ENV{'JAWNQL'}) {
		return $v if defined $v && length $v;
	}
	for my $c ("$ROOT/perl/jawnql/jawnql", "$ROOT/engine/target/release/jawnql", "$ROOT/engine/target/debug/jawnql") {
		return $c if -f $c && -x $c;
	}
	return undef;
}

sub jawnql_run {
	my ($db, $sql) = @_;
	my @cmd = ($^X, $adapter, '--jawnql-db', $db);
	push @cmd, ('--jawnql-bin', $engine_bin) if defined $engine_bin && length $engine_bin;
	my ($in, $out);
	my $pid = eval { open2($out, $in, @cmd) };
	return { error => "cannot start adapter: $@" } unless $pid;
	print {$in} $json->encode({ sql => $sql }), "\n";
	close $in;
	my $line = <$out>;
	close $out;
	waitpid $pid, 0;
	return { error => 'adapter produced no output line' } unless defined $line && $line =~ /\S/;
	my $resp = eval { $json->decode($line) };
	return { error => 'adapter output is not JSON' } unless ref $resp eq 'HASH';
	return $resp;
}

sub rows_from_adapter {
	my ($resp) = @_;
	my @rows;
	for my $row (@{ $resp->{rows} || [] }) {
		push @rows, [ map { my $c = $_; ref $c eq 'ARRAY' ? canon_value($c->[0], $c->[1]) : (defined $c ? "$c" : undef) } @$row ];
	}
	return \@rows;
}

sub result_sha {
	my ($cols, $rows) = @_;
	return sha256_hex($json->utf8->encode([$cols, $rows]));
}

# --- store-path writes pass ------------------------------------------------

my $WRITES_OPS = defined $opt{writes} ? $opt{writes} : 4;

sub run_capture {
	my ($timeout, @cmd) = @_;
	my ($in, $out, $err);
	$err = gensym;
	my $pid = eval { open3($in, $out, $err, @cmd) };
	return (undef, "cannot start @cmd: $@", -1) unless $pid;
	close $in if $in;
	my ($stdout, $stderr);
	my $finished = eval {
		local $SIG{ALRM} = sub { die "timeout after ${timeout}s\n" };
		alarm $timeout;
		$stdout = do { local $/; <$out> };
		$stderr = do { local $/; <$err> };
		alarm 0;
		1;
	};
	alarm 0;
	if (!$finished) {
		my $why = $@ || 'unknown';
		chomp $why;
		kill 'KILL', $pid if $pid;
		waitpid $pid, 0;
		return (undef, "command failed or timed out: $why", -1);
	}
	close $out if $out;
	close $err if $err;
	waitpid $pid, 0;
	return ($stdout // '', $stderr // '', $? >> 8);
}

# `jawnql bench --writes N` runs the sampled DML shapes (settings upsert,
# appointments insert/update/delete, cache put/delete; final state verified per
# shape) and the durable group-commit store insert/update/delete ops plus the
# single-commit latency (engine/crates/jawnql-bench/src/bench.rs
# run_sampled_dml / run_writes). Every verified shape and positive throughput
# measurement is a store write-path probe result.
sub store_write_results {
	my ($db, $ops) = @_;
	return () unless $ops;
	my %STORE_GAP = ();
	my $mk = sub {
		my ($name, $status, $detail) = @_;
		my %r = (
			category => 'write',
			name     => $name,
			sql      => "jawnql bench --writes $ops (durable store write path)",
			status   => $status,
			detail   => $detail,
			store_write => 1,
		);
		$r{gap} = $STORE_GAP{$name} if $STORE_GAP{$name};
		return \%r;
	};
	my @names = qw(
		store_dml_settings_upsert store_dml_appointments_crud store_dml_cache_put_delete
		store_group_commit_insert store_group_commit_update store_group_commit_delete
		store_single_commit
	);
	my $bin = resolve_engine_bin();
	unless (defined $bin && -f $bin && -x $bin) {
		return map { $mk->($_, 'unavailable', 'no jawnql engine binary on this host') } @names;
	}
	my ($fh, $qfile) = tempfile('jawnql-usability-writes-XXXXXX', SUFFIX => '.json', UNLINK => 1);
	print {$fh} $json->encode({
		schema => 'jawnql-usability-writes/1',
		profiles => { single => { queries => [
			{ name => 'q1', kind => 'query', sql => 'SELECT count(*) AS n FROM appointments' },
		] } },
	});
	close $fh;
	my ($out, $err, $exit) = run_capture(120, $bin, 'bench', '--db', $db, '--queries', $qfile,
		'--profile', 'single', '--repeat', '1', '--writes', $ops, '--json');
	if ($exit != 0) {
		my $msg = ($err // '') . ' ' . ($out // '');
		$msg =~ s/\s+/ /g;
		$msg = substr($msg, 0, 200);
		return map { $mk->($_, 'error', "bench --writes failed: $msg") } @names;
	}
	my $rep = eval { $json->decode($out) };
	if (ref $rep ne 'HASH') {
		return map { $mk->($_, 'error', 'bench --writes returned invalid JSON') } @names;
	}
	my $dml = $rep->{dml} // {};
	my $shapes = $dml->{shapes} // {};
	my $writes = $rep->{writes} // {};
	my @results;
	for my $pair (
		[settings_upsert => 'store_dml_settings_upsert'],
		[appointments_insert_update_delete => 'store_dml_appointments_crud'],
		[cache_put_delete => 'store_dml_cache_put_delete'],
	) {
		my ($shape, $name) = @$pair;
		my $s = $shapes->{$shape};
		if (ref $s eq 'HASH' && $s->{verified} && ($dml->{status} // '') eq 'ok') {
			push @results, $mk->($name, 'pass', sprintf('verified ops=%s ops_per_sec=%.0f',
				$s->{ops} // '?', $s->{ops_per_sec} // 0));
		} else {
			push @results, $mk->($name, 'diff', "sampled DML shape $shape not verified (dml status="
				. ($dml->{status} // 'none') . ')');
		}
	}
	for my $pair (
		[insert_ops_per_sec => 'store_group_commit_insert'],
		[update_ops_per_sec => 'store_group_commit_update'],
		[delete_ops_per_sec => 'store_group_commit_delete'],
	) {
		my ($metric, $name) = @$pair;
		my $v = $writes->{$metric};
		if (defined $v && $v > 0) {
			push @results, $mk->($name, 'pass', sprintf('ops_per_sec=%.0f fsyncs_per_commit_batch=%s writes_status=%s',
				$v, (defined $writes->{fsyncs_per_commit_batch} ? $writes->{fsyncs_per_commit_batch} : '?'),
				($writes->{status} // '?')));
		} else {
			push @results, $mk->($name, 'diff', "no positive $metric in the bench writes result (writes status="
				. ($writes->{status} // 'none') . ')');
		}
	}
	my $single = $writes->{single_commit};
	if (ref $single eq 'HASH' && defined $single->{p50_ms}) {
		push @results, $mk->('store_single_commit', 'pass', sprintf('single commit p50=%.3f ms p95=%.3f ms runs=%s',
			$single->{p50_ms}, $single->{p95_ms} // 0, $single->{runs} // '?'));
	} else {
		push @results, $mk->('store_single_commit', 'diff', 'no single_commit latency in the bench writes result');
	}
	return @results;
}

# --- run the matrix ----------------------------------------------------------

my $sqlite_db = $fixture_mode eq 'existing'
	? abs_path($opt{db})
	: build_fixture();
my $read_dbh = DBI->connect("dbi:SQLite:dbname=$sqlite_db", '', '', {
	RaiseError => 0, PrintError => 0, sqlite_unicode => 1, AutoCommit => 1,
});
die "jawnql_usability: cannot open $sqlite_db: " . DBI->errstr . "\n" unless $read_dbh;
$read_dbh->do('PRAGMA query_only = 1');

my @probes = @PROBES;
@probes = grep { $_->{cat} eq $opt{only} } @probes if defined $opt{only};
if ($opt{only} && !@probes && !$CATEGORIES{$opt{only}}) {
	print STDERR "jawnql_usability: unknown category '$opt{only}'\n";
	exit 2;
}

my @results;
my %counts;
my @unaccounted;
my @stale;
for my $p (@probes) {
	my %r = (
		category => $p->{cat},
		name     => $p->{name},
		sql      => $p->{sql},
		gap      => $p->{gap},
	);
	if ($p->{write}) {
		# A write statement is not run on the read-only golden handle; the
		# adapter is asked and the answer is classified (write_path when the
		# bench adapter refuses a DML/DDL statement, gap when the engine
		# reports a named lowering gap).
		my $resp = jawnql_run($sqlite_db, $p->{sql});
		my $detail = $resp->{error} // $resp->{blocker} // '';
		my $write_boundary = $detail =~ /is a write|use store_write|only SELECT\/INSERT\/UPDATE\/DELETE\/PRAGMA are supported/i;
		if (exists $resp->{pending} && $resp->{pending}) {
			my $code = $resp->{code} // 'PENDING';
			if ($code eq 'ENGINE_UNAVAILABLE') {
				$r{status} = 'unavailable';
				$r{code} = $code;
				$r{detail} = $detail;
			} elsif ($write_boundary || $code =~ /WRITE|READ_ONLY|BENCH/i) {
				$r{status} = 'write_path';
				$r{detail} = "read-path boundary: $code" . (length $detail ? " ($detail)" : '');
			} else {
				$r{status} = 'gap';
				$r{code} = $code;
				$r{detail} = $detail;
			}
		} elsif (defined $resp->{error} && !exists $resp->{rows}) {
			$r{status} = 'gap';
			$r{code} = 'ERROR';
			$r{detail} = $resp->{error};
		} else {
			$r{status} = 'write_path';
			$r{detail} = 'engine accepted the statement on the read path';
		}
	} else {
		my $gold = sqlite_run($read_dbh, $p->{sql});
		my $resp = jawnql_run($sqlite_db, $p->{sql});
		if (defined $gold->{error}) {
			$r{status} = 'golden_error';
			$r{detail} = $gold->{error};
		} elsif (exists $resp->{pending} && $resp->{pending} && ($resp->{code} // '') eq 'ENGINE_UNAVAILABLE') {
			$r{status} = 'unavailable';
			$r{code} = 'ENGINE_UNAVAILABLE';
			$r{detail} = $resp->{error} // $resp->{blocker};
		} elsif (exists $resp->{pending} && $resp->{pending}) {
			$r{status} = 'gap';
			$r{code} = $resp->{code} // 'PENDING';
			$r{detail} = $resp->{error} // $resp->{blocker};
		} elsif (defined $resp->{error} && !exists $resp->{rows}) {
			$r{status} = 'error';
			$r{detail} = $resp->{error};
		} elsif (exists $resp->{rows} || exists $resp->{columns}) {
			my $cols = $resp->{columns} || [];
			my $rows = rows_from_adapter($resp);
			my $gsha = result_sha($gold->{columns}, $gold->{rows});
			my $jsha = result_sha($cols, $rows);
			my $gn = scalar @{ $gold->{rows} };
			my $jn = scalar @$rows;
			$r{columns_match} = $json->encode($gold->{columns} || []) eq $json->encode($cols) ? JSON::PP::true : JSON::PP::false;
			my $cols_equal = $r{columns_match};
			my $rows_equal = $json->encode($gold->{rows}) eq $json->encode($rows);
			if ($gsha eq $jsha) {
				$r{status} = 'pass';
			} elsif ($p->{allow} && $gn == $jn) {
				$r{status} = 'pass_allowed';
				$r{allow} = $p->{allow};
				$r{detail} = "rows=$jn equal; value/order differs under allowance $p->{allow}";
			} elsif ($rows_equal && !$cols_equal) {
				# Same result rows; only the column labels differ, which the
				# read bench path cannot report (the adapter derives them from
				# the SELECT list): an adapter gap, not a row mismatch.
				$r{status} = 'pass_rows';
				$r{detail} = 'rows equal; column labels differ (sqlite='
					. $json->encode($gold->{columns} || []) . ' jawnql=' . $json->encode($cols) . ')';
			} else {
				$r{status} = 'diff';
				my $diffat = '';
				my $max = $gn < $jn ? $gn : $jn;
				for my $i (0 .. $max - 1) {
					my ($a, $b) = ($gold->{rows}[$i], $rows->[$i]);
					next if $json->encode($a) eq $json->encode($b);
					my ($sa, $sb) = ($json->encode($a), $json->encode($b));
					$sa = substr($sa, 0, 90) . '...' if length($sa) > 93;
					$sb = substr($sb, 0, 90) . '...' if length($sb) > 93;
					$diffat = "first diff row $i sqlite=$sa jawnql=$sb";
					last;
				}
				$r{detail} = "sqlite rows=$gn sha=" . substr($gsha, 0, 12) . " jawnql rows=$jn sha=" . substr($jsha, 0, 12)
					. ($cols_equal ? '' : ' columns differ') . ($diffat ne '' ? " $diffat" : '');
			}
		} else {
			$r{status} = 'error';
			$r{detail} = 'adapter returned neither rows nor a pending/error answer';
		}
	}
	$counts{$r{status}}++;
	# Bookkeeping: every non-pass answer must have an owning gap job, and a
	# declared gap that now passes is stale.
	if ($r{status} eq 'pass' || $r{status} eq 'pass_allowed') {
		push @stale, "$r{name} (declared $p->{gap}) passes now" if $p->{gap} && $r{status} eq 'pass';
	} elsif ($r{status} eq 'unavailable') {
		# No engine binary on this host: nothing to judge here; --check does
		# not fail on an unavailable engine (the report says so).
	} elsif ($r{status} eq 'pass_rows') {
		push @unaccounted, "$r{name}: pass_rows without a gap job" unless $p->{gap};
	} elsif ($r{status} eq 'write_path') {
		push @unaccounted, "$r{name}: write_path on a read probe" unless $p->{write};
	} elsif (!$p->{gap}) {
		push @unaccounted, "$r{name}: $r{status}" . (defined $r{detail} ? " ($r{detail})" : '');
	}
	push @results, \%r;
}

# Store-path writes: run the bench --writes pass for the write category (or the
# whole matrix when no --only filter is given).
if (!$opt{only} || $opt{only} eq 'write') {
	for my $s (store_write_results($sqlite_db, $WRITES_OPS)) {
		$counts{$s->{status}}++;
		if ($s->{status} eq 'unavailable' || $s->{status} eq 'pass' || $s->{status} eq 'pass_allowed') {
			# nothing to account for
		} elsif ($s->{status} eq 'write_path') {
			push @unaccounted, "$s->{name}: write_path on a store write probe";
		} elsif (!$s->{gap}) {
			push @unaccounted, "$s->{name}: $s->{status}" . (defined $s->{detail} ? " ($s->{detail})" : '');
		}
		push @results, $s;
	}
}

my $report = {
	schema         => 'jawnql-usability/1',
	fixture        => $fixture_mode,
	fixture_db     => $fixture_mode eq 'existing' ? $sqlite_db : 'built:deterministic',
	jawnql_bin     => $engine_bin // '',
	generated_at   => time(),
	total          => scalar @results,
	counts         => \%counts,
	results        => \@results,
	unaccounted    => \@unaccounted,
	stale_gaps     => \@stale,
};

if ($opt{json}) {
	print JSON::PP->new->canonical->pretty->encode($report);
} else {
	printf "jawnql usability matrix (%d probes, fixture=%s, engine=%s)\n",
		$report->{total}, $fixture_mode, ($engine_bin // $report->{jawnql_bin} || 'auto');
	print "  $_: $counts{$_}\n" for sort keys %counts;
	for my $r (@results) {
		next if $r->{status} =~ /^pass/;
		printf "  %-10s %-8s %-32s %s %s\n", $r->{status}, $r->{category}, $r->{name},
			($r->{gap} ? "gap=$r->{gap}" : 'NO GAP JOB'),
			($r->{code} ? "code=$r->{code}" : '');
	}
	print "  unaccounted failures: $_\n" for @unaccounted;
	print "  stale gap declarations: $_\n" for @stale;
}

if (defined $opt{report}) {
	my @lines;
	my $date = scalar gmtime($report->{generated_at});
	push @lines, "### jawnql usability matrix (job 00001312) - $date", '';
	push @lines, sprintf('Probes: %d (%s). Engine: `%s`. Fixture: %s.',
		$report->{total}, join(', ', map { "$_ $counts{$_}" } sort keys %counts),
		$report->{jawnql_bin} || 'auto', $report->{fixture_db}), '';
	push @lines, '| category | probe | status | gap job | detail |', '| --- | --- | --- | --- | --- |';
	for my $r (@results) {
		my $detail = $r->{detail} // '';
		$detail =~ s/\|/\\|/g;
		$detail =~ s/\s+/ /g;
		$detail = substr($detail, 0, 120);
		push @lines, sprintf('| %s | %s | %s | %s | %s |',
			$r->{category}, $r->{name}, $r->{status}, $r->{gap} // '', $detail);
	}
	push @lines, '';
	open my $rfh, '>', $opt{report} or die "jawnql_usability: cannot write $opt{report}: $!\n";
	print {$rfh} join("\n", @lines), "\n";
	close $rfh;
}

if ($opt{check} && (@unaccounted || @stale)) {
	print STDERR "jawnql_usability: --check failed\n";
	print STDERR "  unaccounted failure: $_\n" for @unaccounted;
	print STDERR "  stale gap: $_\n" for @stale;
	exit 1;
}
exit 0;
