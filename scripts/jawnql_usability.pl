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
#   tooling      jawnql refused a maintenance/tuning PRAGMA on purpose; the
#                probe names the tooling that replaces it (no gap job owed)
#   error        jawnql returned a query error
#   write_path   the read bench adapter refused a DML/DDL statement (writes
#                are exercised by the store/exec crate tests and the SQL
#                corpus classification, job 00001277/00001312)
#   refused      a documented design refusal: a probe marked
#                `refused => 'reason'` was declined with UNSUPPORTED (never a
#                gap job; the matrix fails if it stops being refused)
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

# Decoded JSON and names are printed to the terminal: give the output layer
# UTF-8 explicitly (t/2289-utf8-output-audit).
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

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
use Time::HiRes ();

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
	  sql => q{SELECT * FROM appointments ORDER BY uuid LIMIT 2} },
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
	  sql => q{SELECT setting FROM settings WHERE setting LIKE 'pos\_%' ESCAPE '\' ORDER BY setting, value, device, uuid} },
	{ cat => 'filter', name => 'where_collate_nocase',
	  sql => q{SELECT count(*) AS n FROM people WHERE name = 'TESTING' COLLATE NOCASE} },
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
	  sql => q{SELECT uuid FROM appointments ORDER BY uuid LIMIT -1 OFFSET 2} },
	{ cat => 'order', name => 'distinct',
	  sql => q{SELECT DISTINCT app FROM appointments ORDER BY app} },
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
	  sql => q{SELECT max(app, setting) AS mx, min(app, setting) AS mn FROM settings LIMIT 1} },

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
	  sql => q{SELECT app FROM appointments UNION ALL SELECT app FROM settings ORDER BY app LIMIT 6} },
	{ cat => 'set', name => 'union_order',
	  sql => q{SELECT app FROM settings WHERE setting = 'pos' UNION SELECT app FROM settings WHERE setting = 'mab' ORDER BY app} },
	{ cat => 'set', name => 'except',
	  sql => q{SELECT app FROM settings WHERE setting = 'pos' EXCEPT SELECT app FROM settings WHERE setting = 'mab' ORDER BY app} },
	{ cat => 'set', name => 'intersect',
	  sql => q{SELECT app FROM settings WHERE setting = 'pos' INTERSECT SELECT app FROM settings WHERE setting = 'mab' ORDER BY app} },

	# CTEs, views
	{ cat => 'cte', name => 'cte_plain',
	  sql => q{WITH pos AS (SELECT app FROM settings WHERE setting = 'pos') SELECT app FROM pos ORDER BY app} },
	{ cat => 'cte', name => 'cte_recursive',
	  sql => q{WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT count(*) AS n FROM cnt},
	  gap => '00001288' },
	{ cat => 'view', name => 'view_select',
	  sql => q{SELECT app, n FROM usability_counts ORDER BY app} },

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
	  sql => q{SELECT app FROM main.appointments ORDER BY uuid LIMIT 2} },
	{ cat => 'from', name => 'indexed_by',
	  sql => q{SELECT app FROM appointments INDEXED BY appointments_app WHERE app = 'music' ORDER BY uuid} },
	{ cat => 'values', name => 'standalone_values',
	  sql => q{VALUES (1, 'a'), (2, 'b')} },
	{ cat => 'const', name => 'select_without_from_literals',
	  sql => q{SELECT 1 AS one, 'a' AS txt, 2 + 3 AS five},
	  gap => '00001284' },

	# catalog / schema reads
	{ cat => 'catalog', name => 'sqlite_master_types',
	  sql => q{SELECT type, count(*) AS n FROM sqlite_master GROUP BY type ORDER BY type} },
	{ cat => 'catalog', name => 'pragma_table_info',
	  sql => q{SELECT name FROM pragma_table_info('appointments') ORDER BY cid} },
	{ cat => 'catalog', name => 'pragma_index_list',
	  sql => q{SELECT name FROM pragma_index_list('settings') ORDER BY name} },

	# FTS5
	{ cat => 'fts', name => 'fts_match',
	  sql => q{SELECT rowid FROM appointments_fts WHERE appointments_fts MATCH 'music' ORDER BY rowid} },

	# DML/DDL: the read bench adapter cannot run writes; they are exercised by
	# the store/exec crate tests and the corpus classification (00001277).
	{ cat => 'write', name => 'insert_values', write => 1,
	  sql => q{INSERT INTO settings (setting, value, app, device, uuid) VALUES ('probe', 'x', 'usability', 'all', 'u-probe')} },
	{ cat => 'write', name => 'insert_or_replace', write => 1,
	  sql => q{INSERT OR REPLACE INTO settings (setting, value, app, device, uuid) VALUES ('probe', 'x', 'usability', 'all', 'u-probe')} },
	{ cat => 'write', name => 'update_simple', write => 1,
	  sql => q{UPDATE settings SET value = 'y' WHERE setting = 'pos'} },
	{ cat => 'write', name => 'update_returning', write => 1,
	  sql => q{UPDATE settings SET value = 'y' WHERE setting = 'probe' RETURNING uuid} },
	{ cat => 'write', name => 'insert_multi_row', write => 1,
	  sql => q{INSERT INTO settings (setting, value, app, device, uuid) VALUES ('probe', 'x', 'usability', 'all', 'u-probe-1'), ('probe', 'y', 'usability', 'all', 'u-probe-2')} },
	{ cat => 'write', name => 'insert_select', write => 1,
	  sql => q{INSERT INTO settings (setting, value, app, device, uuid) SELECT setting, value, app, device, uuid FROM settings WHERE id = 1} },
	{ cat => 'write', name => 'insert_default_values', write => 1,
	  sql => q{INSERT INTO settings DEFAULT VALUES} },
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
	  refused => 'CREATE TRIGGER refused by design (job 00001340): engine-native FTS index maintenance and the change feed replace FTS sync triggers' },
	{ cat => 'write', name => 'ddl_create_index', write => 1,
	  sql => q{CREATE INDEX usability_value_idx ON settings (value)} },
	{ cat => 'write', name => 'fts_rebuild', write => 1,
	  sql => q{INSERT INTO appointments_fts (appointments_fts) VALUES ('rebuild')} },
	# maintenance/tuning PRAGMAs (job 00001339): refused on the query path by
	# design - integrity is the store tooling (`jawnql store check`/`doctor`),
	# connection tuning is service/storage policy. The read-side classification
	# records the expected tooling refusal instead of a gap job.
	{ cat => 'catalog', name => 'pragma_integrity_check',
	  sql => q{PRAGMA integrity_check},
	  tooling => '`jawnql store check` / `jawnql doctor`' },
	{ cat => 'catalog', name => 'pragma_foreign_keys',
	  sql => q{PRAGMA foreign_keys},
	  tooling => 'store/service connection policy (not SQL)' },
);

my %CATEGORIES = map { $_ => 1 } @PROBES;
$CATEGORIES{realpath} = 1;
$CATEGORIES{maintenance} = 1;
$CATEGORIES{sync} = 1;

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

# --- real JawnOS paths pass --------------------------------------------------
#
# The real engine path the house uses: a SQLite fixture imported with
# scripts/jawnql_import_sqlite.pl and `jawnql import-bundle`, served by a
# running `jawnqld --device-class leaf` daemon, reached through DBD::JawnQL and
# DBD::JawnQL::Backend into JawnOS::DB (engine => 'jawnql') and the
# Minion::Backend::JawnQL queue. Fixture values only; the daemon, store, socket
# and key live in a temp dir removed on exit.

sub find_tool {
	my ($name, @envs) = @_;
	for my $e (@envs) {
		return $ENV{$e} if defined $ENV{$e} && length $ENV{$e};
	}
	for my $c ("$ROOT/perl/jawnql/$name", "$ROOT/engine/target/release/$name", "$ROOT/engine/target/debug/$name") {
		return $c if -f $c && -x $c;
	}
	return undef;
}

my $REAL_CLIENT = <<'CLIENT';
use strict;
use warnings;
use utf8;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
$| = 1;
my ($mode, $sock) = @ARGV;
use JSON::PP ();
my $json = JSON::PP->new->canonical;
use Time::HiRes ();
sub emit { my ($step, $ok, $detail) = @_; print $json->encode({ step => $step, ok => ($ok ? 1 : 0), detail => $detail }), "\n"; }
sub errstr { my ($e) = @_; $e //= ''; $e =~ s/\s+/ /g; $e =~ s/^\s+|\s+$//g; return substr($e, 0, 220); }
require DBI;
require DBD::JawnQL;
if ($mode eq 'basic') {
	my $ok = eval {
		my $dbh = DBI->connect("dbi:JawnQL:socket=$sock", '', '', { RaiseError => 1, PrintError => 0 });
		$dbh->func('jawnql_status');
		eval { $dbh->disconnect };
		1;
	};
	emit('connect_status', $ok, $ok ? 'connected and jawnql_status ok' : errstr($@));
}
elsif ($mode eq 'concurrent') {
	my $ok = eval {
		my $a = DBI->connect("dbi:JawnQL:socket=$sock", '', '', { RaiseError => 1, PrintError => 0 });
		$a->func('jawnql_status');
		my $b = DBD::JawnQL::Backend->new(socket => $sock);
		eval { $a->disconnect };
		1;
	};
	emit('second_client', $ok, $ok ? 'second client answered while the first session was open' : errstr($@));
}
elsif ($mode eq 'crud') {
	require JawnOS::DB;
	my $b = eval { DBD::JawnQL::Backend->new(socket => $sock) };
	if (!$b) { emit('open', 0, errstr($@)); exit 0 }
	my $db = JawnOS::DB->new(engine => 'jawnql', backend => $b);
	my @steps = (
		['insert', sub { $db->insert('settings', { setting => 'pos', value => 'person', app => 'phone', id => 1 }) }, 'rows'],
		['insert2', sub { $db->insert('settings', { setting => 'mab', value => 'vendor', app => 'work', id => 2 }) }, 'rows'],
		['select_builder', sub { $db->select('settings', ['setting', 'value'], { app => 'phone' }, { order_by => 'setting' }) }, 'rows'],
		['query', sub { $db->query('SELECT setting, value FROM settings WHERE setting = ? ORDER BY setting', 'pos') }, 'rows'],
		['update', sub { $db->update('settings', { value => 'p2' }, { setting => 'pos' }) }, 'rows'],
		['delete', sub { $db->delete('settings', { setting => 'mab' }) }, 'rows'],
		['tx', sub { $db->tx(sub { $db->insert('settings', { setting => 'tx', value => 'v', app => 'u', id => 3 }); return 'tx-ok' }) }, 'value'],
	);
	for my $s (@steps) {
		my ($name, $fn, $kind) = @$s;
		my $r = eval { $fn->() };
		if ($@) { emit($name, 0, errstr($@)); next }
		my $detail;
		if ($kind eq 'rows' && ref $r && $r->can('rows')) {
			my $arrays = $r->can('arrays') ? [ map { ref $_ eq 'ARRAY' ? [@$_] : $_ } @{ $r->arrays } ] : [];
			$detail = 'rows=' . $r->rows . ' arrays=' . $json->encode($arrays);
			$detail .= ' wrong_result' if $name eq 'query' && !(@$arrays && $arrays->[0][0] eq 'pos' && $arrays->[0][1] eq 'person');
		} else {
			$detail = 'value=' . (defined $r ? "$r" : 'undef');
		}
		emit($name, 1, $detail);
	}
}
elsif ($mode eq 'minion') {
	require Minion::Backend::JawnQL;
	my $b = eval { Minion::Backend::JawnQL->new(socket => $sock) };
	if (!$b) { emit('minion_enqueue', 0, 'connect: ' . errstr($@)); exit 0 }
	my $id = eval { $b->enqueue('usability', [1, 2], { queue => 'default', attempts => 3 }) };
	if (!$id) { emit('minion_enqueue', 0, 'enqueue: ' . errstr($@)); exit 0 }
	my $job = eval { $b->dequeue(7, 0, { queues => ['default'] }) };
	if (!$job) { emit('minion_enqueue', 0, 'dequeue: ' . errstr($@)); exit 0 }
	my $jid = ref $job eq 'HASH' ? ($job->{id} // $id) : $id;
	my $fin = eval { $b->finish_job($jid, 0, 'ok') };
	emit('minion_enqueue', ($fin ? 1 : 0), 'job=' . $jid . ($fin ? ' enqueued, dequeued and finished' : ' finish failed: ' . errstr($@)));
}
elsif ($mode eq 'sync') {
	my ($sockB) = @ARGV[2];
	require JawnOS::DB;
	my $b = eval { DBD::JawnQL::Backend->new(socket => $sock) };
	if (!$b) {
		emit('insert_a', 0, 'daemon A connect: ' . errstr($@));
		emit('replicate_b', 0, 'daemon A unavailable');
	} else {
		my $db = JawnOS::DB->new(engine => 'jawnql', backend => $b);
		my $r = eval { $db->insert('settings', { setting => 'pos', value => 'person', app => 'phone', id => 1 }) };
		if ($@) {
			emit('insert_a', 0, errstr($@));
			emit('replicate_b', 0, 'insert on A failed');
		} else {
			emit('insert_a', 1, 'rows=' . $r->rows . ' inserted on daemon A');
			my $bb = eval { DBD::JawnQL::Backend->new(socket => $sockB) };
			if (!$bb) {
				emit('replicate_b', 0, 'daemon B connect: ' . errstr($@));
			} else {
				my $db2 = JawnOS::DB->new(engine => 'jawnql', backend => $bb);
				my ($found, $qerr) = (0, '');
				for (1 .. 4) {
					Time::HiRes::sleep(0.5);
					my $q = eval { $db2->query('SELECT setting, value FROM settings WHERE setting = ?', 'pos') };
					if ($@) { $qerr = errstr($@); next }
					if ($q) { my @a = @{ $q->arrays }; $found = 1 if @a; }
				}
				emit('replicate_b', ($found ? 1 : 0), $found
					? 'the row inserted on A is visible on B'
					: 'the row inserted on A is absent on B after 2s' . ($qerr ne '' ? " (B query: $qerr)" : ''));
			}
		}
	}
	my $dbh = eval { DBI->connect("dbi:JawnQL:socket=$sock", '', '', { RaiseError => 1, PrintError => 0 }) };
	my ($pe, $pe_detail) = (0, 'no jawnql_peer_envelope function on DBD::JawnQL (no handle)');
	if ($dbh) {
		my $accepted = eval { $dbh->func('JQPEER1-unsigned', 'jawnql_peer_envelope'); 1 };
		if ($accepted) {
			$pe = 1;
			$pe_detail = 'jawnql_peer_envelope round-tripped an envelope through the daemon Peer=13 handler';
		}
		elsif ($@ && $@ =~ /REPL_BAD_SIGNATURE|REPL_BAD_BATCH|SVC_UNSUPPORTED/) {
			# The function exists and the daemon's peer handler answered: unsigned
			# bytes are refused with the stable REPL_* code (SVC_UNSUPPORTED when
			# the daemon runs without --node/--sync-key-file).
			$pe = 1;
			$pe_detail = 'jawnql_peer_envelope reached the daemon Peer=13 handler, which refused the unsigned bytes ('
				. errstr($@) . ')';
		}
		else {
			$pe_detail = 'no jawnql_peer_envelope function on DBD::JawnQL (' . errstr($@) . ')';
		}
	}
	emit('peer_envelope', ($pe ? 1 : 0), $pe_detail);
	eval { $dbh->disconnect } if $dbh;
}
elsif ($mode eq 'maint') {
	my ($src, $dest) = @ARGV[2, 3];
	my $dbh = eval { DBI->connect("dbi:JawnQL:socket=$sock", '', '', { RaiseError => 1, PrintError => 0 }) };
	if (!$dbh) { emit('dbd_backup_restore', 0, 'connect: ' . errstr($@)); exit 0 }
	my $ok = eval {
		$dbh->func($src, 'jawnql_backup');
		$dbh->func($src, $dest, 'jawnql_restore');
		1;
	};
	emit('dbd_backup_restore', ($ok ? 1 : 0), $ok ? 'jawnql_backup then jawnql_restore funcs answered' : errstr($@));
	eval { $dbh->disconnect };
}
CLIENT

sub start_real_daemon {
	my ($bin, $dir, $tag, $db, $key) = @_;
	my $sock = "$dir/$tag.sock";
	my $out = "$dir/$tag.out";
	my $err = "$dir/$tag.err";
	my $pid = fork();
	return (undef, $sock, 'fork failed: ' . ($! // 'unknown')) unless defined $pid;
	if (!$pid) {
		open STDOUT, '>', $out or exit 127;
		open STDERR, '>', $err or exit 127;
		exec($bin, '--db', $db, '--key-hex', $key, '--socket', $sock, '--device-class', 'leaf', '--json');
		exit 127;
	}
	my $deadline = Time::HiRes::time() + 5;
	my $ready = 0;
	while (Time::HiRes::time() < $deadline) {
		if (-S $sock) { $ready = 1; last }
		my $alive = waitpid($pid, 1);
		last if $alive == $pid || $alive == -1;
		Time::HiRes::sleep(0.05);
	}
	my $text = '';
	if (open my $fh, '<', $err) { local $/; $text = <$fh> // ''; close $fh }
	if (!$ready) {
		waitpid($pid, 0);
		$text =~ s/\s+/ /g;
		return (undef, $sock, substr($text, 0, 240));
	}
	return ($pid, $sock, $text);
}

sub stop_real_daemon {
	my ($pid) = @_;
	return unless $pid;
	kill 'TERM', $pid;
	my $deadline = Time::HiRes::time() + 5;
	while (Time::HiRes::time() < $deadline) {
		my $r = waitpid($pid, 1);
		return if $r == $pid || $r == -1;
		Time::HiRes::sleep(0.05);
	}
	kill 'KILL', $pid;
	waitpid($pid, 0);
}

sub realpath_results {
	my ($fixture_db) = @_;
	my @names = qw(
		realpath_import_bundle realpath_daemon_opens_imported_store realpath_daemon_fresh_store
		realpath_dbd_connect_status realpath_dbd_second_client realpath_jawnos_db_insert
		realpath_jawnos_db_query realpath_jawnos_db_update realpath_jawnos_db_delete
		realpath_jawnos_db_select_builder realpath_jawnos_db_tx realpath_minion_enqueue
	);
	# Every real-path probe passes on trunk v0.2.75 (00001352, 00001353,
	# 00001355 and 00001354 landed); a regression is unaccounted until a new
	# gap is declared here.
	my %GAP = (
	);
	my $mk = sub {
		my ($name, $status, $detail) = @_;
		my %r = (
			category => 'realpath',
			name     => $name,
			sql      => 'real jawnqld + DBD::JawnQL + JawnOS::DB path on a copied fixture',
			status   => $status,
			detail   => $detail,
			realpath => 1,
		);
		$r{gap} = $GAP{$name} if $GAP{$name} && $status ne 'pass';
		return \%r;
	};
	my $jawnql = resolve_engine_bin();
	my $jawnqld = find_tool('jawnqld', qw(JAWNQLD_BIN JAWNQLD));
	unless (defined $jawnql && -x $jawnql && defined $jawnqld && -x $jawnqld) {
		return map { $mk->($_, 'unavailable', 'no jawnql/jawnqld binary on this host') } @names;
	}
	my $dir = tempdir('jawnql-usability-real-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $key = join('', map { sprintf('%02x', int(rand(256))) } 1 .. 32);
	my $client = "$dir/client.pl";
	open my $cfh, '>', $client or return map { $mk->($_, 'error', "cannot write client: $!") } @names;
	print {$cfh} $REAL_CLIENT;
	close $cfh;
	my @results;
	my $bundle = "$dir/bundle";
	my $imported = "$dir/imported.jawnql";
	my ($iout, $ierr, $iexit) = run_capture(60, $^X, "$ROOT/scripts/jawnql_import_sqlite.pl",
		'--source', $fixture_db, '--dest', $bundle, '--json');
	my ($bout, $berr, $bexit) = run_capture(180, $jawnql, 'import-bundle', '--bundle', $bundle,
		'--db', $imported, '--key-hex', $key, '--json');
	my ($dout, $derr, $dexit) = run_capture(60, $jawnql, 'doctor', '--db', $imported,
		'--key-hex', $key, '--json');
	if ($iexit == 0 && $bexit == 0) {
		my $doc = eval { $json->decode($dout // '') };
		my $doctor_ok = $dexit == 0 && ref $doc eq 'HASH' && !$doc->{first_failure};
		push @results, $mk->('realpath_import_bundle', $doctor_ok ? 'pass' : 'gap',
			'import_sqlite ' . ($iexit == 0 ? 'ok' : 'failed') . ', import-bundle ' . ($bexit == 0 ? 'ok' : 'failed')
			. ', store doctor ' . ($doctor_ok ? 'ok' : 'failed')) if 1;
	} else {
		my $why = ($ierr // '') . ' ' . ($berr // '');
		$why =~ s/\s+/ /g;
		push @results, $mk->('realpath_import_bundle', 'gap', 'import/bundle failed: ' . substr($why, 0, 200));
	}
	push @results, $mk->('realpath_daemon_opens_imported_store', 'gap',
		'skipped: import failed') if $results[0]{status} ne 'pass';
	my ($ipid, $isock, $ierrtext) = (undef, "$dir/imported.sock", '');
	if ($results[0]{status} eq 'pass') {
		($ipid, $isock, $ierrtext) = start_real_daemon($jawnqld, $dir, 'imported', $imported, $key);
		if ($ipid) {
			push @results, $mk->('realpath_daemon_opens_imported_store', 'pass', 'daemon ready on the imported store');
			stop_real_daemon($ipid);
		} else {
			push @results, $mk->('realpath_daemon_opens_imported_store', 'gap',
				'daemon exited or never bound the socket: ' . substr($ierrtext, 0, 200));
		}
	}
	my $fresh = "$dir/fresh.jawnql";
	my ($fpid, $fsock, $ferrtext) = start_real_daemon($jawnqld, $dir, 'fresh', $fresh, $key);
	if (!$fpid) {
		push @results, $mk->('realpath_daemon_fresh_store', 'error', 'fresh daemon failed: ' . substr($ferrtext, 0, 200));
		push @results, map { $mk->($_, 'gap', 'fresh daemon unavailable (see realpath_daemon_fresh_store)') } qw(
			realpath_dbd_connect_status realpath_dbd_second_client realpath_jawnos_db_insert
			realpath_jawnos_db_query realpath_jawnos_db_update realpath_jawnos_db_delete
			realpath_jawnos_db_select_builder realpath_jawnos_db_tx realpath_minion_enqueue);
		return @results;
	}
	push @results, $mk->('realpath_daemon_fresh_store', 'pass', 'daemon ready on a fresh store');
	my $run_client = sub {
		my ($mode, $timeout) = @_;
		my ($co, $ce, $cc) = run_capture($timeout, $^X, "-I$ROOT/lib", $client, $mode, $fsock);
		my @lines;
		for my $line (split /\n/, $co // '') {
			my $d = eval { $json->decode($line) };
			push @lines, $d if ref $d eq 'HASH' && defined $d->{step};
		}
		if (!@lines) {
			my $why = ($ce // '') . ' ' . ($co // '');
			$why =~ s/\s+/ /g;
			$why = 'timed out after ' . $timeout . 's' if $cc == -1 && !length $ce;
			push @lines, { step => $mode, ok => 0, detail => 'client produced no step line: ' . substr($why, 0, 180) };
		}
		return \@lines;
	};
	my $basic = $run_client->('basic', 8);
	my $bs = $basic->[0];
	push @results, $mk->('realpath_dbd_connect_status', $bs->{ok} ? 'pass' : 'gap', $bs->{detail});
	my $conc = $run_client->('concurrent', 4);
	my $cs = $conc->[0];
	if ($cs->{ok}) {
		push @results, $mk->('realpath_dbd_second_client', 'pass', $cs->{detail});
	} else {
		my $detail = $cs->{detail};
		$detail = $detail =~ /no step line/ ? 'second client blocked while an idle first session was open (' . $detail . ')' : $detail;
		push @results, $mk->('realpath_dbd_second_client', 'gap', $detail);
	}
	my $crud = $run_client->('crud', 20);
	my %by = map { $_->{step} => $_ } @$crud;
	for my $pair (
		[insert => 'realpath_jawnos_db_insert'],
		[query => 'realpath_jawnos_db_query'],
		[update => 'realpath_jawnos_db_update'],
		[delete => 'realpath_jawnos_db_delete'],
		[select_builder => 'realpath_jawnos_db_select_builder'],
		[tx => 'realpath_jawnos_db_tx'],
	) {
		my ($step, $name) = @$pair;
		my $s = $by{$step};
		if (!$s) {
			push @results, $mk->($name, 'gap', 'client did not report the ' . $step . ' step (crashed or timed out after open)');
			next;
		}
		my $ok = $s->{ok} && ($s->{detail} // '') !~ /wrong_result/;
		push @results, $mk->($name, $ok ? 'pass' : 'gap', $s->{detail});
	}
	my $minion = $run_client->('minion', 10);
	my $ms = $minion->[0];
	push @results, $mk->('realpath_minion_enqueue', $ms->{ok} ? 'pass' : 'gap', $ms->{detail});
	stop_real_daemon($fpid);
	return @results;
}

# --- maintenance matrix pass ------------------------------------------------
#
# Backup/restore/doctor/check/compact/rekey on the jawnql store and service
# paths (job 00001359): the store CLI (store check/compact/backup/restore/rekey,
# doctor, verify), the daemon socket ops (jawnqld health, jawnql backup/restore
# --socket), the DBD::JawnQL backup/restore funcs, plus the sync/replication and
# backup-retention probes.
sub maintenance_results {
	my ($fixture_db) = @_;
	my @names = qw(
		maint_store_check maint_store_compact maint_store_backup maint_store_restore
		maint_store_rekey maint_verify maint_doctor maint_service_health maint_service_backup
		maint_service_restore maint_dbd_backup_restore maint_sync_peer maint_backup_retention
	);
	my %GAP = (
	);
	my $mk = sub {
		my ($name, $status, $detail) = @_;
		my %r = (category => 'maintenance', name => $name,
			sql => 'jawnql maintenance path (store CLI + daemon + DBD::JawnQL)',
			status => $status, detail => $detail, maintenance => 1);
		$r{gap} = $GAP{$name} if $GAP{$name} && $status ne 'pass';
		return \%r;
	};
	my $jawnql = resolve_engine_bin();
	my $jawnqld = find_tool('jawnqld', qw(JAWNQLD_BIN JAWNQLD));
	unless (defined $jawnql && -x $jawnql && defined $jawnqld && -x $jawnqld) {
		return map { $mk->($_, 'unavailable', 'no jawnql/jawnqld binary on this host') } @names;
	}
	my $dir = tempdir('jawnql-usability-maint-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $key = join('', map { sprintf('%02x', int(rand(256))) } 1 .. 32);
	my $key2 = join('', map { sprintf('%02x', int(rand(256))) } 1 .. 32);
	my $bundle = "$dir/bundle";
	my $store = "$dir/maint.jawnql";
	my ($io, $ie, $ic) = run_capture(60, $^X, "$ROOT/scripts/jawnql_import_sqlite.pl",
		'--source', $fixture_db, '--dest', $bundle, '--json');
	my ($bo, $be, $bc) = run_capture(180, $jawnql, 'import-bundle', '--bundle', $bundle,
		'--db', $store, '--key-hex', $key, '--json');
	if ($ic != 0 || $bc != 0) {
		return map { $mk->($_, 'gap', 'store import failed') } @names;
	}
	my $short = sub { my ($t) = @_; $t //= ''; $t =~ s/\s+/ /g; $t =~ s/^\s+|\s+$//g; return substr($t, 0, 180); };
	my $run = sub {
		my ($timeout, @cmd) = @_;
		my ($o, $e, $c) = run_capture($timeout, @cmd);
		return ($c, $short->($o), $short->($e));
	};
	my @results;
	my ($c1, $o1, $e1) = $run->(60, $jawnql, 'store', 'check', '--db', $store, '--key-hex', $key, '--json');
	push @results, $mk->('maint_store_check', $c1 == 0 ? 'pass' : 'gap', $c1 == 0 ? "store check: $o1" : "store check failed: $e1");
	my ($c2, $o2, $e2) = $run->(60, $jawnql, 'store', 'compact', '--db', $store, '--key-hex', $key, '--json');
	push @results, $mk->('maint_store_compact', $c2 == 0 ? 'pass' : 'gap', $c2 == 0 ? "store compact: $o2" : "store compact failed: $e2");
	my $backup = "$dir/store-backup.jawnql";
	my ($c3, $o3, $e3) = $run->(60, $jawnql, 'store', 'backup', '--db', $store, '--dest', $backup, '--key-hex', $key, '--json');
	push @results, $mk->('maint_store_backup', ($c3 == 0 && -f $backup) ? 'pass' : 'gap', $c3 == 0 ? "store backup: $o3" : "store backup failed: $e3");
	my $restored = "$dir/restored.jawnql";
	my ($c4, $o4, $e4) = $run->(60, $jawnql, 'store', 'restore', '--src', $backup, '--db', $restored, '--key-hex', $key, '--json');
	push @results, $mk->('maint_store_restore', ($c4 == 0 && -f $restored) ? 'pass' : 'gap', $c4 == 0 ? "store restore: $o4" : "store restore failed: $e4");
	my ($c5, $o5, $e5) = $run->(60, $jawnql, 'store', 'rekey', '--db', $restored, '--epoch', '2', '--new-key-hex', $key2, '--key-hex', $key, '--json');
	my $rekey_ok = $c5 == 0;
	if ($rekey_ok) {
		my ($dc, $do, $de) = $run->(60, $jawnql, 'doctor', '--db', $restored, '--key-hex', $key2, '--json');
		$rekey_ok = $dc == 0;
		$o5 = "$o5 ; doctor after rekey: $do";
	}
	push @results, $mk->('maint_store_rekey', $rekey_ok ? 'pass' : 'gap', $rekey_ok ? "store rekey: $o5" : "store rekey failed: $e5");
	my ($c6, $o6, $e6) = $run->(60, $jawnql, 'verify', '--db', $restored, '--key-hex', $key2, '--json');
	push @results, $mk->('maint_verify', $c6 == 0 ? 'pass' : 'gap', $c6 == 0 ? "verify: $o6" : "verify failed: $e6");
	my ($c7, $o7, $e7) = $run->(60, $jawnql, 'doctor', '--db', $store, '--key-hex', $key, '--json');
	push @results, $mk->('maint_doctor', $c7 == 0 ? 'pass' : 'gap', $c7 == 0 ? "doctor: $o7" : "doctor failed: $e7");
	my $fresh = "$dir/fresh.jawnql";
	my ($fpid, $fsock, $ferrtext) = start_real_daemon($jawnqld, $dir, 'fresh', $fresh, $key);
	if (!$fpid) {
		push @results, map { $mk->($_, 'gap', 'daemon start failed: ' . substr($ferrtext, 0, 160)) } qw(
			maint_service_health maint_service_backup maint_service_restore maint_dbd_backup_restore);
	} else {
		my ($c8, $o8, $e8) = $run->(20, $jawnqld, 'health', '--socket', $fsock, '--json');
		push @results, $mk->('maint_service_health', $c8 == 0 ? 'pass' : 'gap', $c8 == 0 ? "health: $o8" : "health failed: $e8");
		my $sbak = "$dir/service-backup.enc";
		my ($c9, $o9, $e9) = $run->(30, $jawnql, 'backup', '--socket', $fsock, '--dest', $sbak, '--json');
		push @results, $mk->('maint_service_backup', ($c9 == 0 && -f $sbak) ? 'pass' : 'gap', $c9 == 0 ? "service backup: $o9" : "service backup failed: $e9");
		my $srest = "$dir/service-restored.enc";
		my ($c10, $o10, $e10) = $run->(30, $jawnql, 'restore', '--socket', $fsock, '--src', $sbak, '--dest', $srest, '--json');
		push @results, $mk->('maint_service_restore', ($c10 == 0 && -f $srest) ? 'pass' : 'gap', $c10 == 0 ? "service restore: $o10" : "service restore failed: $e10");
		my $client = "$dir/maint-client.pl";
		open my $cfh, '>', $client;
		print {$cfh} $REAL_CLIENT;
		close $cfh;
		my $dbak = "$dir/dbd-backup.enc";
		my $drest = "$dir/dbd-restored.enc";
		my ($co, $ce, $cc) = run_capture(15, $^X, "-I$ROOT/lib", $client, 'maint', $fsock, $dbak, $drest);
		my @lines;
		for my $line (split /\n/, $co // '') {
			my $d = eval { $json->decode($line) };
			push @lines, $d if ref $d eq 'HASH' && defined $d->{step};
		}
		if (@lines) {
			my $s = $lines[0];
			my $ok = $s->{ok} && -f $dbak;
			push @results, $mk->('maint_dbd_backup_restore', $ok ? 'pass' : 'gap', $s->{detail}
				. ($ok || !$s->{ok} ? '' : ' (backup file missing)'));
		} else {
			my $why = ($ce // '') . ' ' . ($co // '');
			$why =~ s/\s+/ /g;
			push @results, $mk->('maint_dbd_backup_restore', 'gap', 'client produced no step line: ' . substr($why, 0, 140)
				. ($cc == -1 ? ' (timed out)' : ''));
		}
		stop_real_daemon($fpid);
	}
	# sync/replication: the daemon's --node/--sync-key-file peer surface.
	my $sdir = "$dir/sync";
	mkdir $sdir;
	my $sfile = "$sdir/sync.key";
	open my $sfh, '>', $sfile;
	print {$sfh} pack('H*', $key);
	close $sfh;
	my $sdb = "$sdir/sync.jawnql";
	my $ssock = "$sdir/sync.sock";
	my $serr = "$sdir/sync.err";
	my $spid = fork();
	if (defined $spid && !$spid) {
		open STDOUT, '>', "$sdir/sync.out" or exit 127;
		open STDERR, '>', $serr or exit 127;
		exec($jawnqld, '--db', $sdb, '--key-hex', $key, '--socket', $ssock,
			'--device-class', 'leaf', '--node', 'usab-node', '--sync-key-file', $sfile, '--json');
		exit 127;
	}
	my $sready = 0;
	if (defined $spid) {
		my $deadline = Time::HiRes::time() + 4;
		while (Time::HiRes::time() < $deadline) {
			if (-S $ssock) { $sready = 1; last }
			my $alive = waitpid($spid, 1);
			last if $alive == $spid || $alive == -1;
			Time::HiRes::sleep(0.05);
		}
	}
	if ($sready) {
		push @results, $mk->('maint_sync_peer', 'pass', 'jawnqld --node/--sync-key-file started and bound its socket');
		stop_real_daemon($spid);
	} else {
		my $stext = '';
		if (open my $rf, '<', $serr) { local $/; $stext = <$rf> // ''; close $rf }
		stop_real_daemon($spid) if defined $spid;
		$stext =~ s/\s+/ /g;
		push @results, $mk->('maint_sync_peer', 'gap', 'peer sync daemon did not start: ' . substr($stext, 0, 180));
	}
	# retention: three snapshots in one family with --keep 2 leave the two
	# newest and prune the oldest (job 00001363).
	my $snapdir = "$dir/retention";
	mkdir $snapdir;
	my @snap_run;
	for my $n (1 .. 3) {
		my ($r, $o, $e) = $run->(60, $jawnql, 'store', 'backup', '--db', $store,
			'--dest', "$snapdir/store-$n.jawnql", '--keep', '2', '--key-hex', $key, '--json');
		push @snap_run, [$r, $o, $e];
		select(undef, undef, undef, 0.05);
	}
	my @snaps = sort grep { -f $_ } glob("$snapdir/store-*.jawnql");
	if ($snap_run[2][0] == 0 && @snaps == 2 && !-e "$snapdir/store-1.jawnql"
		&& -e "$snapdir/store-2.jawnql" && -e "$snapdir/store-3.jawnql") {
		push @results, $mk->('maint_backup_retention', 'pass',
			'store backup --keep 2 kept the 2 newest snapshots and pruned the oldest (' . scalar(@snaps) . ' left)');
	} else {
		my $why = $snap_run[2][0] != 0 ? $snap_run[2][2] : 'left ' . scalar(@snaps) . ' snapshots';
		push @results, $mk->('maint_backup_retention', 'gap',
			'backup retention failed: ' . substr($why // '', 0, 140));
	}
	return @results;
}

# --- sync/replication pass ---------------------------------------------------
#
# Two real jawnqld daemons in peer mode (--node/--sync-key-file, one shared
# sync key, own stores/sockets): does a change made on A reach B, and can the
# Perl house seam exchange a signed Peer=13 envelope at all (job 00001364).
sub sync_results {
	my @names = qw(
		sync_two_daemons_peer_mode sync_two_daemon_change_replication sync_peer_envelope_client
	);
	my %GAP = (
	);
	my $mk = sub {
		my ($name, $status, $detail) = @_;
		my %r = (category => 'sync', name => $name,
			sql => 'two jawnqld daemons in peer mode (--node/--sync-key-file)',
			status => $status, detail => $detail, sync => 1);
		$r{gap} = $GAP{$name} if $GAP{$name} && $status ne 'pass';
		return \%r;
	};
	my $jawnql = resolve_engine_bin();
	my $jawnqld = find_tool('jawnqld', qw(JAWNQLD_BIN JAWNQLD));
	unless (defined $jawnql && -x $jawnql && defined $jawnqld && -x $jawnqld) {
		return map { $mk->($_, 'unavailable', 'no jawnql/jawnqld binary on this host') } @names;
	}
	require DBI;
	my $dir = tempdir('jawnql-usability-sync-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $key = join('', map { sprintf('%02x', int(rand(256))) } 1 .. 32);
	my $sfile = "$dir/sync.key";
	open my $sfh, '>', $sfile or return map { $mk->($_, 'error', "cannot write sync key: $!") } @names;
	print {$sfh} pack('H*', $key);
	close $sfh;
	my $client = "$dir/sync-client.pl";
	open my $cfh, '>', $client or return map { $mk->($_, 'error', "cannot write client: $!") } @names;
	print {$cfh} $REAL_CLIENT;
	close $cfh;
	my @results;
	my %daemons;
	for my $tag (qw(a b)) {
		my $sock = "$dir/$tag.sock";
		my $err = "$dir/$tag.err";
		my $pid = fork();
		next unless defined $pid;
		if (!$pid) {
			open STDOUT, '>', "$dir/$tag.out" or exit 127;
			open STDERR, '>', $err or exit 127;
			my $other = $tag eq 'a' ? 'b' : 'a';
			exec($jawnqld, '--db', "$dir/$tag.jawnql", '--key-hex', $key, '--socket', $sock,
				'--device-class', 'leaf', '--node', "usab-$tag", '--sync-key-file', $sfile,
				'--sync-peer', "usab-$other=$dir/$other.sock", '--json');
			exit 127;
		}
		$daemons{$tag} = { pid => $pid, sock => $sock, err => $err };
	}
	my $deadline = Time::HiRes::time() + 5;
	while (Time::HiRes::time() < $deadline) {
		last if -S $daemons{a}{sock} && -S $daemons{b}{sock};
		Time::HiRes::sleep(0.05);
	}
	my $both = -S $daemons{a}{sock} && -S $daemons{b}{sock};
	if ($both) {
		push @results, $mk->('sync_two_daemons_peer_mode', 'pass',
			'both jawnqld daemons started with --node usab-a|usab-b and the shared --sync-key-file');
		my ($co, $ce, $cc) = run_capture(25, $^X, "-I$ROOT/lib", $client, 'sync',
			$daemons{a}{sock}, $daemons{b}{sock});
		my %by;
		for my $line (split /\n/, $co // '') {
			my $d = eval { $json->decode($line) };
			$by{ $d->{step} } = $d if ref $d eq 'HASH' && defined $d->{step};
		}
		my $ins = $by{insert_a};
		if (!@results || !$ins) {
			my $why = ($ce // '') . ' ' . ($co // '');
			$why =~ s/\s+/ /g;
			push @results, $mk->('sync_two_daemon_change_replication', 'gap',
				'client produced no insert step line: ' . substr($why, 0, 160) . ($cc == -1 ? ' (timed out)' : ''));
		} elsif (!$ins->{ok}) {
			push @results, $mk->('sync_two_daemon_change_replication', 'gap', 'insert on A failed: ' . ($ins->{detail} // ''));
		} else {
			my $rep = $by{replicate_b};
			my $ok = $rep && $rep->{ok};
			push @results, $mk->('sync_two_daemon_change_replication', $ok ? 'pass' : 'gap',
				$rep ? (($ins->{detail} // '') . '; ' . ($rep->{detail} // '')) : 'no replication step reported');
		}
		my $pe = $by{peer_envelope};
		my $pe_ok = $pe && $pe->{ok};
		push @results, $mk->('sync_peer_envelope_client', $pe_ok ? 'pass' : 'gap',
			$pe ? ($pe->{detail} // '') : 'client did not report the peer_envelope step');
	} else {
		push @results, $mk->('sync_two_daemons_peer_mode', 'error', 'daemons did not bind both sockets');
		push @results, map { $mk->($_, 'gap', 'peer-mode daemons unavailable') }
			qw(sync_two_daemon_change_replication sync_peer_envelope_client);
	}
	for my $tag (qw(a b)) {
		stop_real_daemon($daemons{$tag}{pid}) if $daemons{$tag};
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
			if ($p->{tooling}) {
				# An expected tooling refusal (job 00001339): the engine refuses a
				# maintenance/tuning PRAGMA on purpose and the probe names the
				# tooling that does the job instead; no gap job is owed.
				$r{status} = 'tooling';
				$r{code} = $resp->{code} // 'PENDING';
				$r{detail} = "expected tooling refusal: $p->{tooling} (engine: "
					. ($resp->{error} // $resp->{blocker} // 'refused') . ')';
			} else {
				$r{status} = 'gap';
				$r{code} = $resp->{code} // 'PENDING';
				$r{detail} = $resp->{error} // $resp->{blocker};
			}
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
	if ($p->{refused}
		&& ($r{status} eq 'gap' || $r{status} eq 'error')
		&& (($r{code} // '') eq 'UNSUPPORTED' || ($r{detail} // '') =~ /UNSUPPORTED/)) {
		$r{status} = 'refused';
		$r{refused} = $p->{refused};
	}
	$counts{$r{status}}++;
	# Bookkeeping: every non-pass answer must have an owning gap job, and a
	# declared gap that now passes is stale.
	if ($r{status} eq 'pass' || $r{status} eq 'pass_allowed') {
		push @stale, "$r{name} (declared $p->{gap}) passes now" if $p->{gap} && $r{status} eq 'pass';
		push @stale, "$r{name} (declared tooling $p->{tooling}) passes now"
			if $p->{tooling} && $r{status} eq 'pass';
		push @stale, "$r{name} (documented refusal) is no longer refused" if $p->{refused};
	} elsif ($r{status} eq 'tooling') {
		push @unaccounted, "$r{name}: tooling refusal without a declared tooling replacement"
			unless $p->{tooling};
	} elsif ($r{status} eq 'unavailable') {
		# No engine binary on this host: nothing to judge here; --check does
		# not fail on an unavailable engine (the report says so).
	} elsif ($r{status} eq 'refused') {
		push @unaccounted, "$r{name}: refused without a documented refusal" unless $p->{refused};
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

# Real JawnOS paths pass (the real daemon + adapter + Minion seams).
if (!$opt{only} || $opt{only} eq 'realpath') {
	for my $s (realpath_results($sqlite_db)) {
		$counts{$s->{status}}++;
		if ($s->{status} eq 'unavailable' || $s->{status} eq 'pass' || $s->{status} eq 'pass_allowed') {
			# nothing to account for
		} elsif (!$s->{gap}) {
			push @unaccounted, "$s->{name}: $s->{status}" . (defined $s->{detail} ? " ($s->{detail})" : '');
		}
		push @results, $s;
	}
}

# Maintenance matrix pass (backup/restore/doctor/check/compact/rekey + sync/retention).
if (!$opt{only} || $opt{only} eq 'maintenance') {
	for my $s (maintenance_results($sqlite_db)) {
		$counts{$s->{status}}++;
		if ($s->{status} eq 'unavailable' || $s->{status} eq 'pass' || $s->{status} eq 'pass_allowed') {
			# nothing to account for
		} elsif (!$s->{gap}) {
			push @unaccounted, "$s->{name}: $s->{status}" . (defined $s->{detail} ? " ($s->{detail})" : '');
		}
		push @results, $s;
	}
}

# Sync/replication pass (two peer-mode daemons, change replication, peer envelope client).
if (!$opt{only} || $opt{only} eq 'sync') {
	for my $s (sync_results()) {
		$counts{$s->{status}}++;
		if ($s->{status} eq 'unavailable' || $s->{status} eq 'pass' || $s->{status} eq 'pass_allowed') {
			# nothing to account for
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
