#!/usr/bin/perl
# jawnql_sql_corpus.pl - extract every SQL statement, dialect feature and
# introspection query from perl/, lib/, scripts/ and t/ into the jawnql corpus.
#
#   perl scripts/jawnql_sql_corpus.pl --summary
#   perl scripts/jawnql_sql_corpus.pl --json
#   perl scripts/jawnql_sql_corpus.pl --write[=PATH]
#   perl scripts/jawnql_sql_corpus.pl --check
#   perl scripts/jawnql_sql_corpus.pl --unsupported [--strict]
#
# Slice 0 of the jawnql roadmap (docs/jawnql.md) turns the SQL actually used by
# the house into a checked contract instead of a guess. The extractor reads the
# four source areas, pulls Perl string literals that look like SQL, adds the
# statement shapes built by the db_insert/db_update/db_delete helpers (which
# never write SQL text themselves), detects the dialect features each statement
# uses and assigns every construct found in the wild to the slice that owns it.
#
# The corpus is deterministic (no timestamps, sorted by source/line) so --check
# can fail a push when a new query appears without its fixture. --write stores
# it at t/fixtures/jawnql-sql-corpus.json.
#
# Exit: 0 ok, 1 drift (--check) or unsupported constructs with --strict,
#       2 bad arguments.
use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long qw(GetOptionsFromArray);
use Cwd qw(abs_path);
use File::Find ();
use JSON::PP ();

my $ROOT = abs_path("$FindBin::Bin/..");
my $DEFAULT_OUT = 't/fixtures/jawnql-sql-corpus.json';
my $SCHEMA_VERSION = 1;

my @DIRS = qw(perl lib scripts t);
my @EXTS = qw(.pl .pm .t);

# Paths that are vendored, generated or our own jawnql fixtures/tests: scanning
# them would either add somebody else's SQL or make the corpus count itself.
my @SKIP_PATH = (
	qr{^\.worktrees/},
	qr{^t/fixtures/jawnql-},
	qr{^t/jawnql-},
	qr{^scripts/jawnql_},
	qr{^lib/JawnOS/PDF/},
	qr{/(?:vendor|node_modules|build|\.pio)/},
);

my ($opt_json, $opt_summary, $opt_write, $opt_check, $opt_unsupported, $opt_strict, $opt_help);
my $opt_root = $ROOT;
my $opt_out = $DEFAULT_OUT;
my $opt_explain;

unless (GetOptionsFromArray(\@ARGV,
	'json'        => \$opt_json,
	'summary'     => \$opt_summary,
	'write:s'     => \$opt_write,
	'out=s'       => \$opt_out,
	'check'       => \$opt_check,
	'unsupported' => \$opt_unsupported,
	'strict'      => \$opt_strict,
	'root=s'      => \$opt_root,
	'explain=s'   => \$opt_explain,
	'help|h'      => \$opt_help,
)) {
	print STDERR "jawnql_sql_corpus: bad arguments (see --help)\n";
	exit 2;
}

if ($opt_help) {
	print <<'USAGE';
usage: perl scripts/jawnql_sql_corpus.pl [OPTIONS]

  --summary          human summary of statements, kinds, features and tables
  --json             print the full corpus JSON
  --write[=PATH]     write the corpus fixture (default t/fixtures/jawnql-sql-corpus.json)
  --out PATH         fixture path used by --write and --check
  --check            re-extract and compare against the fixture (exit 1 on drift)
  --unsupported      list constructs that fall outside the slice-3/4 SQL target
  --strict           with --unsupported, exit 1 when any is used
  --explain ID       show the SQL of one statement (id or source:line)
  --root DIR         scan DIR instead of this checkout
  --help             this text
USAGE
	exit 0;
}

$opt_root = abs_path($opt_root) if defined $opt_root;
if (defined $opt_write && $opt_write ne '') { $opt_out = $opt_write }
$opt_summary = 1 unless $opt_json || defined $opt_write || $opt_check || $opt_unsupported;

# --- what a dialect feature is, and which slice owns it ----------------------

# [name, detector, owner slice, owner job, status, note]
# status: target    - inside the decision 4 compatibility target (slices 3/4)
#         deferred  - a later dedicated slice; SQL support is not promised by
#                     the target subset
#         engine    - replaced by an engine-native mechanism, not SQL text
#         implemented - SQL support landed in a later dedicated slice; it is
#                     outside the slice-3/4 target subset
my @FEATURES = (
	[ 'select', sub { $_[0] =~ /^\s*(?:--[^\n]*\n\s*)*select\b/i }, 3, '00000703', 'target', 'basic read' ],
	[ 'insert', sub { $_[0] =~ /\binsert\s+(?:or\s+\w+\s+)?into\b/i }, 3, '00000703', 'target', 'basic CRUD' ],
	[ 'update', sub { $_[0] =~ /\bupdate\s+[\w"`\[\]$.]+\s+set\b/i }, 3, '00000703', 'target', 'basic CRUD' ],
	[ 'delete', sub { $_[0] =~ /\bdelete\s+from\b/i }, 3, '00000703', 'target', 'basic CRUD' ],
	[ 'ddl', sub { $_[0] =~ /\bcreate\s+(?:unique\s+)?(?:temp(?:orary)?\s+)?(?:table|index|view|virtual\s+table)\b|\balter\s+table\b|\bdrop\s+(?:table|index|view)\b/i }, 3, '00000703', 'target', 'catalog and DDL' ],
	[ 'primary_key', sub { $_[0] =~ /\bprimary\s+key\b|\browid\b/i }, 3, '00000703', 'target', 'rowid and primary keys' ],
	[ 'unique_constraint', sub { $_[0] =~ /\bunique\b/i }, 3, '00000703', 'target', 'unique keys' ],
	[ 'not_null', sub { $_[0] =~ /\bnot\s+null\b/i }, 3, '00000703', 'target', 'NOT NULL' ],
	[ 'default_value', sub { $_[0] =~ /\bdefault\s+(?:\(|[-\w'"])/i }, 3, '00000703', 'target', 'column defaults' ],
	[ 'check_constraint', sub { $_[0] =~ /\bcheck\s*\(/i }, 3, '00000703', 'target', 'DDL check constraint' ],
	[ 'foreign_key', sub { $_[0] =~ /\bforeign\s+key\b|\breferences\b/i }, 3, '00000703', 'target', 'DDL references' ],
	[ 'without_rowid', sub { $_[0] =~ /\bwithout\s+rowid\b/i }, 3, '00000703', 'target', 'rowid storage shape' ],
	[ 'autoincrement', sub { $_[0] =~ /\bautoincrement\b/i }, 3, '00000703', 'target', 'implicit key' ],
	[ 'alter_add_column', sub { $_[0] =~ /\balter\s+table\s+\S+\s+add(?:\s+column)?\b/i }, 3, '00000703', 'target', 'ALTER TABLE ADD COLUMN' ],
	[ 'insert_select', sub { $_[0] =~ /\binsert\s+(?:or\s+\w+\s+)?into\b[^;]*\bselect\b/i }, 3, '00000703', 'target', 'INSERT ... SELECT' ],
	[ 'alter_rename', sub { $_[0] =~ /\balter\s+table\s+\S+\s+rename\b/i }, 4, '00000704', 'deferred', 'ALTER TABLE RENAME outside the target subset; schema migration is slice 7' ],
	[ 'alter_drop_column', sub { $_[0] =~ /\balter\s+table\s+\S+\s+drop(?:\s+column)?\b/i }, 4, '00000704', 'deferred', 'ALTER TABLE DROP COLUMN outside the target subset' ],
	[ 'join', sub { $_[0] =~ /\bjoin\b/i }, 4, '00000704', 'target', 'joins' ],
	[ 'subquery', sub { $_[0] =~ /\(\s*select\b/i }, 4, '00000704', 'target', 'subqueries' ],
	[ 'aggregate', sub { $_[0] =~ /\b(?:count|sum|avg|total|group_concat|min|max)\s*\(/i }, 4, '00000704', 'target', 'aggregates (min/max also scalar)' ],
	[ 'group_concat', sub { $_[0] =~ /\bgroup_concat\s*\(/i }, 4, '00000704', 'target', 'group_concat aggregate' ],
	[ 'group_by', sub { $_[0] =~ /\bgroup\s+by\b/i }, 4, '00000704', 'target', 'GROUP BY' ],
	[ 'having', sub { $_[0] =~ /\bhaving\b/i }, 4, '00000704', 'target', 'HAVING' ],
	[ 'distinct', sub { $_[0] =~ /\bselect\s+distinct\b/i }, 4, '00000704', 'target', 'SELECT DISTINCT' ],
	[ 'union', sub { $_[0] =~ /\b(?:union(?:\s+all)?|intersect|except)\b/i }, 4, '00000704', 'target', 'UNION/INTERSECT/EXCEPT' ],
	[ 'case', sub { $_[0] =~ /\bcase\b/i }, 4, '00000704', 'target', 'CASE' ],
	[ 'cast', sub { $_[0] =~ /\bcast\s*\(/i }, 4, '00000704', 'target', 'CAST and affinity' ],
	[ 'like', sub { $_[0] =~ /\blike\b/i }, 4, '00000704', 'target', 'LIKE' ],
	[ 'like_escape', sub { $_[0] =~ /\blike\b[^;]*\bescape\b/i }, 4, '00000704', 'target', 'LIKE ... ESCAPE' ],
	[ 'glob', sub { $_[0] =~ /\bglob\b/i }, 4, '00000704', 'target', 'GLOB' ],
	[ 'regexp', sub { $_[0] =~ /\bregexp\b/i }, 4, '00000704', 'target', 'REGEXP (app-registered function)' ],
	[ 'collate', sub { $_[0] =~ /\bcollate\s+\w+/i }, 4, '00000704', 'deferred', 'COLLATE NOCASE/BINARY semantics outside the first subset' ],
	[ 'nulls_ordering', sub { $_[0] =~ /\bnulls\s+(?:first|last)\b/i }, 4, '00000704', 'deferred', 'NULLS FIRST/LAST ordering' ],
	[ 'order_by', sub { $_[0] =~ /\border\s+by\b/i }, 3, '00000703', 'target', 'ordering' ],
	[ 'limit', sub { $_[0] =~ /\blimit\s+\S+/i }, 3, '00000703', 'target', 'LIMIT' ],
	[ 'offset', sub { $_[0] =~ /\boffset\s+\S+/i }, 3, '00000703', 'target', 'OFFSET' ],
	[ 'upsert', sub { $_[0] =~ /\bon\s+conflict\b/i || $_[0] =~ /\binsert\s+or\s+(?:replace|ignore|abort|fail|rollback)\b/i }, 4, '00000704', 'deferred', 'UPSERT / conflict clauses' ],
	[ 'returning', sub { $_[0] =~ /\breturning\b/i }, 4, '00000704', 'deferred', 'RETURNING clause' ],
	[ 'window', sub { $_[0] =~ /\bover\s*\(/i }, 4, '00000704', 'deferred', 'window functions' ],
	[ 'filter_clause', sub { $_[0] =~ /\bfilter\s*\(\s*where\b/i }, 4, '00000704', 'deferred', 'aggregate FILTER (WHERE ...)' ],
	[ 'is_distinct', sub { $_[0] =~ /\bis\s+(?:not\s+)?distinct\s+from\b/i }, 4, '00000704', 'deferred', 'IS DISTINCT FROM' ],
	[ 'update_from', sub { $_[0] =~ /\bupdate\s+[\w"`\[\]]+\s+set\b[^;]*\bfrom\b/i }, 4, '00000704', 'deferred', 'UPDATE ... FROM' ],
	[ 'delete_limit', sub { $_[0] =~ /\bdelete\s+from\b[^;]*\blimit\b/i }, 4, '00000704', 'deferred', 'DELETE ... LIMIT (non-standard build option)' ],
	[ 'values_standalone', sub { $_[0] =~ /^\s*values\s*\(/i }, 4, '00000704', 'target', 'standalone VALUES list' ],
	[ 'generated_column', sub { $_[0] =~ /\bgenerated\s+always\b/i }, 4, '00000704', 'deferred', 'generated columns' ],
	[ 'cte', sub { $_[0] =~ /\bwith\s+(?:recursive\s+)?[\w"`\[\]$.]+\s*(?:\([^)]*\)\s*)?as\s*\(/i }, 4, '00000704', 'target', 'CTEs' ],
	[ 'cte_recursive', sub { $_[0] =~ /\bwith\s+recursive\b/i }, 4, '00000704', 'deferred', 'WITH RECURSIVE' ],
	[ 'view', sub { $_[0] =~ /\bcreate\s+(?:temp\s+)?view\b/i }, 4, '00000704', 'target', 'views' ],
	[ 'explain', sub { $_[0] =~ /^\s*explain\b/i }, 3, '00000703', 'target', 'EXPLAIN / query plan snapshots' ],
	[ 'substr', sub { $_[0] =~ /\bsubstr(?:ing)?\s*\(/i }, 4, '00000704', 'target', 'substr' ],
	[ 'date_function', sub { $_[0] =~ /\b(?:date|datetime|time|julianday|strftime|unixepoch)\s*\(/i }, 4, '00000704', 'target', 'date/strftime functions' ],
	[ 'date_localtime', sub { $_[0] =~ /['"](?:localtime|utc)['"]|\blocaltime\b/i }, 4, '00000704', 'target', 'date(..., localtime)' ],
	[ 'string_function', sub { $_[0] =~ /\b(?:replace|trim|ltrim|rtrim|length|lower|upper|hex|quote|instr|char|unicode|printf|format|concat|concat_ws|zeroblob)\s*\(/i }, 4, '00000704', 'target', 'scalar string functions' ],
	[ 'math_function', sub { $_[0] =~ /\b(?:abs|round|random|randomblob)\s*\(/i }, 4, '00000704', 'target', 'scalar math functions' ],
	[ 'coalesce_nullif', sub { $_[0] =~ /\b(?:coalesce|ifnull|nullif|iif)\s*\(/i }, 4, '00000704', 'target', 'coalesce/ifnull/nullif/iif' ],
	[ 'exists_clause', sub { $_[0] =~ /\bexists\s*\(/i }, 4, '00000704', 'target', 'EXISTS' ],
	[ 'in_list', sub { $_[0] =~ /\bin\s*\(/i }, 4, '00000704', 'target', 'IN lists/subqueries' ],
	[ 'between', sub { $_[0] =~ /\bbetween\b/i }, 4, '00000704', 'target', 'BETWEEN' ],
	[ 'json1', sub { $_[0] =~ /\bjson_(?:extract|each|tree|valid|type|array_length|object|array|group_array|group_object|quote|set|insert|replace|remove|patch|pretty|error_position)\b/i }, 4, '00000704', 'target', 'JSON1 compatibility functions' ],
	[ 'json_operator', sub { $_[0] =~ /->>|(?<!-)->(?!>)/ }, 6, '00000719', 'deferred', 'JSON -> / ->> operators and native path indexes (slice 6b JDoc)' ],
	[ 'json_path', sub { $_[0] =~ /'\$\.[^']*'|"\$\.[^"]*"/ }, 6, '00000719', 'deferred', 'native JDoc path extraction/indexes (slice 6b)' ],
	[ 'fts5_ddl', sub { $_[0] =~ /\busing\s+fts5\b/i }, 5, '00000705', 'implemented', 'FTS5 virtual tables are catalog tables backed by the native FTS index' ],
	[ 'virtual_table', sub { $_[0] =~ /\bcreate\s+virtual\s+table\b/i }, 5, '00000705', 'implemented', 'virtual tables are engine-native modules (fts5)' ],
	[ 'fts_match', sub { $_[0] =~ /\bmatch\b/i }, 5, '00000705', 'implemented', 'FTS MATCH lowers to Plan::Search over the native FTS index' ],
	[ 'fts_bm25', sub { $_[0] =~ /\bbm25\s*\(/i }, 5, '00000705', 'implemented', 'FTS5 bm25() scalar and ORDER BY bm25()' ],
	[ 'fts_snippet', sub { $_[0] =~ /\b(?:snippet|highlight)\s*\(/i }, 5, '00000705', 'implemented', 'FTS5 snippet()/highlight()' ],
	[ 'fts_optimize', sub { $_[0] =~ /\boptimize\b/i && $_[0] =~ /fts/i }, 5, '00000705', 'engine', 'FTS optimize is engine-native index maintenance; the INSERT optimize command is accepted as a no-op' ],
	[ 'trigger', sub { $_[0] =~ /\b(?:create\s+(?:temp(?:orary)?\s+)?|drop\s+)trigger\b/i }, 5, '00000705', 'deferred', 'CREATE/DROP TRIGGER are refused by design (job 00001340): the house schema carries no triggers, and engine-native FTS index maintenance and the change feed replace FTS sync triggers' ],
	[ 'partial_index', sub { $_[0] =~ /\bcreate\s+(?:unique\s+)?index\b[^;]*\bwhere\b/i }, 3, '00000703', 'target', 'partial indexes' ],
	[ 'expression_index', sub { $_[0] =~ /\bcreate\s+(?:unique\s+)?index\b[^;]*\([^;]*\b(?:cast|substr|coalesce|json_extract|lower|upper|ifnull|trim|printf|length|typeof)\s*\(/i }, 3, '00000703', 'target', 'expression indexes' ],
	[ 'pragma', sub { $_[0] =~ /^\s*pragma\s+[a-z_]+/i }, 6, '00000706', 'engine', 'connection tuning pragmas are service and storage policy, not SQL; the maintenance/tuning set is pragma_maintenance' ],
	[ 'pragma_maintenance', sub { $_[0] =~ /^\s*pragma\s+(?:integrity_check|quick_check|optimize|analysis_limit|wal_checkpoint|incremental_vacuum|auto_vacuum|foreign_keys|defer_foreign_keys|recursive_triggers|ignore_check_constraints|journal_mode|synchronous|cache_size|busy_timeout|mmap_size|temp_store|locking_mode|query_only|journal_size_limit|cache_spill|max_page_count|page_size|encoding|user_version|application_id|schema_version|read_uncommitted|secure_delete|trusted_schema|reverse_unordered_selects|case_sensitive_like|legacy_file_format|legacy_alter_table|automatic_index|cell_size_check|checkpoint_fullfsync|threads|writable_schema|hard_heap_limit|soft_heap_limit|page_count|freelist_count)\b/i }, 1, '00000701', 'engine', 'maintenance/tuning PRAGMAs are refused on the query path by design (job 00001339): integrity_check/quick_check are jawnql store check / jawnql doctor, compaction is jawnql store compact, connection tuning is service/storage policy' ],
	[ 'pragma_table_info', sub { $_[0] =~ /\bpragma_(?:table_info|index_list|table_xinfo|foreign_key_list|index_info|index_xinfo)\b/i }, 3, '00000703', 'target', 'table-valued pragma shims' ],
	[ 'sqlite_master', sub { $_[0] =~ /\bsqlite_(?:master|schema|temp_master)\b/i }, 3, '00000703', 'target', 'sqlite_master/sqlite_schema shim' ],
	[ 'rowid', sub { $_[0] =~ /\browid\b/i }, 3, '00000703', 'target', 'rowid' ],
	[ 'transaction', sub { $_[0] =~ /^\s*(?:begin|commit|rollback|savepoint|release)\b/i }, 2, '00000702', 'engine', 'transactions are explicit txn APIs and MVCC snapshots' ],
	[ 'begin_immediate', sub { $_[0] =~ /\bbegin\s+(?:immediate|exclusive)\b/i }, 2, '00000702', 'engine', 'writer serialization is the service writer sequencer, not BEGIN IMMEDIATE' ],
	[ 'savepoint', sub { $_[0] =~ /\bsavepoint\b|\brelease\s+(?:savepoint\s+)?\w+/i }, 2, '00000702', 'engine', 'nested transactions are service savepoints' ],
	[ 'vacuum', sub { $_[0] =~ /^\s*vacuum\b/i }, 1, '00000701', 'engine', 'compaction replaces VACUUM' ],
	[ 'analyze', sub { $_[0] =~ /^\s*analyze\b/i }, 1, '00000701', 'engine', 'planner statistics maintenance replaces ANALYZE' ],
	[ 'reindex', sub { $_[0] =~ /^\s*reindex\b/i }, 1, '00000701', 'engine', 'reindex is compact/rebuild' ],
	[ 'attach', sub { $_[0] =~ /^\s*(?:attach|detach)\b/i }, 6, '00000706', 'deferred', 'multiple database files are separate services or slices' ],
	[ 'integrity_check', sub { $_[0] =~ /\bintegrity_check\b|\bquick_check\b/i }, 1, '00000701', 'engine', 'check CLI replaces PRAGMA integrity_check/quick_check: jawnql store check (--quick) / jawnql doctor' ],
	[ 'fts_auxiliary', sub { $_[0] =~ /\b(?:fts5vocab|fts3_tokenizer)\b/i }, 5, '00000705', 'deferred', 'FTS auxiliary modules' ],
);

my %FEATURE_OWNER = map {
	my ($name, $re, $slice, $job, $status, $note) = @$_;
	$name => { 'feature' => $name, 'slice' => $slice, 'job' => $job, 'status' => $status, 'note' => $note }
} @FEATURES;

# A few statement keywords only count at a statement start; otherwise a bare
# prefix "with"/"begin" in a message or a column name would tag a query.
sub features_of {
	my ($sql) = @_;
	my @out;
	for my $rule (@FEATURES) {
		my ($name, $det) = @$rule;
		next if $name =~ /^(?:pragma|pragma_maintenance|transaction|vacuum|analyze|reindex|attach)\z/
			&& $sql !~ /(?:^\s*|;)\s*(?:pragma|begin|commit|rollback|savepoint|release|vacuum|analyze|reindex|attach|detach)\b/i;
		push @out, $name if $det->($sql);
	}
	return \@out;
}

# --- file walking ------------------------------------------------------------

	sub walk_files {
	my ($root) = @_;
	my @files;
	for my $dir (@DIRS) {
		my $start = "$root/$dir";
		next unless -d $start;
		File::Find::find({
			no_chdir => 1,
			wanted => sub {
				my $path = $File::Find::name;
				return unless -f $path;
				my $rel = $path;
				$rel =~ s/^\Q$root\E\/?//;
				return if grep { $rel =~ $_ } @SKIP_PATH;
				return unless grep { $rel =~ /\Q$_\E\z/ } @EXTS;
				push @files, $rel;
			},
		}, $start);
	}
	return [sort @files];
}

# --- lexical extraction ------------------------------------------------------

sub line_starts {
	my ($text) = @_;
	my @starts = (0);
	my $pos = 0;
	while (($pos = index($text, "\n", $pos)) >= 0) {
		push @starts, $pos + 1;
		$pos++;
	}
	return \@starts;
}

sub line_of {
	my ($starts, $offset) = @_;
	my ($lo, $hi) = (0, scalar(@$starts) - 1);
	while ($lo < $hi) {
		my $mid = int(($lo + $hi + 1) / 2);
		if ($starts->[$mid] <= $offset) { $lo = $mid } else { $hi = $mid - 1 }
	}
	return $lo + 1;
}

sub decode_sq {
	my ($s) = @_;
	$s =~ s/\\([\\'])/$1/g;
	return $s;
}

sub decode_dq {
	my ($s) = @_;
	$s =~ s/\\([\\"'\$@])/$1/g;
	$s =~ s/\\n/\n/g;
	$s =~ s/\\t/\t/g;
	$s =~ s/\\r/\r/g;
	return $s;
}

sub read_delimited {
	my ($text, $i, $open, $close, $interp) = @_;
	my $len = length $text;
	my $depth = 1;
	my $out = '';
	$i++;
	while ($i < $len) {
		my $c = substr($text, $i, 1);
		if ($c eq '\\' && $i + 1 < $len) {
			my $n = substr($text, $i + 1, 1);
			if ($n eq $open && $open ne $close) { $out .= $open; $i += 2; next }
			if ($n eq $close) { $out .= $close; $i += 2; next }
			if ($n eq '\\') { $out .= '\\'; $i += 2; next }
			if ($interp && $n eq 'n') { $out .= "\n"; $i += 2; next }
			if ($interp && $n eq 't') { $out .= "\t"; $i += 2; next }
			if ($interp && ($n eq '$' || $n eq '@' || $n eq '"')) { $out .= $n; $i += 2; next }
			$out .= '\\' . $n;
			$i += 2;
			next;
		}
		if ($open ne $close && $c eq $open) { $depth++; $out .= $c; $i++; next }
		if ($c eq $close) {
			$depth--;
			last if $depth == 0;
			$out .= $c;
			$i++;
			next;
		}
		$out .= $c;
		$i++;
	}
	return ($out, $i + 1);
}

sub scan_strings {
	my ($text) = @_;
	my $len = length $text;
	my $starts = line_starts($text);
	my @out;
	my $i = 0;
	while ($i < $len) {
		# Hop straight to the next quote, comment, heredoc or q-string
		# opener; scanning every character made the corpus pass take minutes.
		pos($text) = $i;
		if ($text !~ /\G[^'"#<q]*/gc) { last }
		$i = pos($text);
		last if $i >= $len;
		my $c = substr($text, $i, 1);
		if ($c eq '#') {
			my $nl = index($text, "\n", $i);
			$i = $nl < 0 ? $len : $nl + 1;
			next;
		}
		if ($c eq '<' && substr($text, $i, 2) eq '<<') {
			my $rest = substr($text, $i, 80);
			if ($rest =~ /^<<(~?)\s*\\?(['"]?)([A-Za-z_][A-Za-z0-9_]*)\2/) {
				my ($indent, $q, $tag) = ($1, $2, $3);
				my $nl = index($text, "\n", $i);
				my $found = 0;
				if ($nl >= 0) {
					my $body_start = $nl + 1;
					my $pos = $body_start;
					while ($pos <= $len) {
						my $nxt = index($text, "\n", $pos);
						my $end = $nxt < 0 ? $len : $nxt;
						my $ln = substr($text, $pos, $end - $pos);
						$ln =~ s/\r\z//;
						my $cmp = $ln;
						$cmp =~ s/^\s+// if $indent;
						if ($cmp eq $tag) {
							my $body = substr($text, $body_start, $pos - $body_start);
							my $pre = substr($text, ($i > 200 ? $i - 200 : 0), ($i > 200 ? 200 : $i));
							push @out, {
								offset => $body_start,
								line   => line_of($starts, $body_start),
								text   => $body,
								how    => 'heredoc',
								pre    => $pre,
							};
							$i = $nxt < 0 ? $len : $nxt + 1;
							$found = 1;
							last;
						}
						$pos = $nxt < 0 ? $len + 1 : $nxt + 1;
					}
				}
				next if $found;
				# An unterminated <<TAG (a backtick command string whose closing
				# line is "PY`;", for example) is not a heredoc this scanner can
				# read; step past the << instead of retrying the same offset, which
				# looped forever on t/2390-jawn-web-seam-report.t.
				$i += 2;
				next;
			}
			$i++;
			next;
		}
		if ($c eq "'" || $c eq '"') {
			my $start = $i;
			my $q = $c;
			my $j = $i + 1;
			my $close = -1;
			while ($j < $len) {
				my $hit = index($text, $q, $j);
				last if $hit < 0;
				my $bs = 0;
				my $k = $hit - 1;
				while ($k >= $start && substr($text, $k, 1) eq '\\') { $bs++; $k-- }
				if ($bs % 2 == 0) { $close = $hit; last }
				$j = $hit + 1;
			}
			if ($close < 0) { $i = $len; last }
			my $raw = substr($text, $start + 1, $close - $start - 1);
			my $str = $q eq '"' ? decode_dq($raw) : decode_sq($raw);
			my $pre = substr($text, ($start > 200 ? $start - 200 : 0), ($start > 200 ? 200 : $start));
			push @out, {
				offset => $start,
				line   => line_of($starts, $start),
				text   => $str,
				how    => $q eq '"' ? 'dq' : 'sq',
				pre    => $pre,
			};
			$i = $close + 1;
			next;
		}
		if ($c eq 'q') {
			my $prev = $i > 0 ? substr($text, $i - 1, 1) : '';
			my $two = substr($text, $i, 3);
			if ($prev !~ /[\w\$]/ && $two =~ /^qq?(?=\s*[\/\(\[\{<\|!'"])/) {
				my ($tag) = $two =~ /^(qq?)/;
				my $j = $i + length($tag);
				$j++ while $j < $len && substr($text, $j, 1) =~ /\s/;
				if ($j < $len) {
					my $d = substr($text, $j, 1);
					my %pair = ('(' => ')', '[' => ']', '{' => '}', '<' => '>');
					my $close_d = $pair{$d} // $d;
					my ($str, $next) = read_delimited($text, $j, $d, $close_d, $tag eq 'qq' ? 1 : 0);
					my $start = $i;
					my $pre = substr($text, ($start > 200 ? $start - 200 : 0), ($start > 200 ? 200 : $start));
					push @out, {
						offset => $start,
						line   => line_of($starts, $start),
						text   => $str,
						how    => $tag,
						pre    => $pre,
					};
					$i = $next;
					next;
				}
			}
			$i++;
			next;
		}
		$i++;
	}
	return \@out;
}

# --- SQL recognition and classification --------------------------------------

sub looks_like_sql {
	my ($s) = @_;
	return 0 unless defined $s && length $s;
	my $t = $s;
	$t =~ s/^\s+//;
	$t =~ s/\s+$//;
	return 0 if length($t) < 6;
	$t =~ s/^(?:--[^\n]*\n\s*)+//;
	return 1 if $t =~ /^(?:explain\s+(?:query\s+plan\s+)?)?select\b[\s\S]*\bfrom\b/i;
	return 1 if $t =~ /^(?:explain\s+(?:query\s+plan\s+)?)?select\s+(?:\d|'|"|\(|case\b|exists\b|not\b|count\b|sum\b|max\b|min\b|avg\b|coalesce\b|ifnull\b|json_\w+|pragma_\w+|sqlite_\w+|group_concat\b|distinct\b|cast\b|substr\b)/i;
	return 1 if $t =~ /^(?:insert|replace)\s+(?:or\s+(?:replace|ignore|abort|fail|rollback)\s+)?into\b/i;
	return 1 if $t =~ /^update\s+(?:or\s+\w+\s+)?[\w"`\[\]$.]+\s+set\b/i;
	return 1 if $t =~ /^delete\s+from\b/i;
	return 1 if $t =~ /^create\s+(?:unique\s+)?(?:temp(?:orary)?\s+)?(?:table|index|view|trigger|virtual\s+table)\b/i;
	return 1 if $t =~ /^drop\s+(?:table|index|view|trigger)\b/i;
	return 1 if $t =~ /^alter\s+table\b/i;
	return 1 if $t =~ /^pragma\s+[a-z_]/i;
	return 1 if $t =~ /^(?:begin|commit|end\s+transaction|rollback|savepoint|release)\b/i;
	return 1 if $t =~ /^(?:vacuum|analyze|reindex|attach|detach)\b/i;
	return 1 if $t =~ /^with\s+(?:recursive\s+)?[\w"`\[\]]+\s*(?:\([^)]*\)\s*)?as\s*\(/i;
	return 1 if $t =~ /^values\s*\(/i;
	return 0;
}

sub kind_of {
	my ($sql) = @_;
	my $t = $sql;
	$t =~ s/^\s+//;
	$t =~ s/^(?:--[^\n]*\n\s*)+//;
	return 'explain'     if $t =~ /^explain\b/i;
	return 'select'      if $t =~ /^select\b/i;
	return 'select'      if $t =~ /^with\b/i;
	return 'select'      if $t =~ /^values\b/i;
	return 'insert'      if $t =~ /^(?:insert|replace)\b/i;
	return 'update'      if $t =~ /^update\b/i;
	return 'delete'      if $t =~ /^delete\b/i;
	return 'trigger'     if $t =~ /^(?:create\s+(?:temp(?:orary)?\s+)?|drop\s+)trigger\b/i;
	return 'ddl'         if $t =~ /^(?:create|alter|drop)\b/i;
	return 'pragma'      if $t =~ /^pragma\b/i;
	return 'transaction' if $t =~ /^(?:begin|commit|rollback|savepoint|release|end\s+transaction)\b/i;
	return 'maintenance' if $t =~ /^(?:vacuum|analyze|reindex|attach|detach)\b/i;
	return 'sql';
}

# --- runnable classification -------------------------------------------------
#
# The corpus is read as a contract: the parser target test
# (engine/crates/jawnql-sql-parser/tests/sql_dialect.rs) and the coverage pass
# expect every statement still marked runnable to be SQL an engine can prepare.
# A literal that only starts a concatenated query and stops mid-clause, a test
# title or help sentence that merely begins with a keyword, or a string holding
# two statements is not runnable SQL. It stays in the corpus for the record with
# runnable=false and the reason (job 00001299). The check looks at the text
# only (no engine), so it is a shape test: the dangling end of a fragment, the
# paren balance, and runs of bare words where SQL allows at most an
# identifier and its alias.

my %SQL_KEYWORD = map { $_ => 1 } qw(
	select from where group by order having limit offset as distinct all and or not in is
	null like glob regexp match escape between exists case when then else end cast collate
	insert into values update set delete replace create drop alter \table index view trigger
	virtual using primary key unique check default references foreign constraint autoincrement
	without rowid if temp temporary explain query plan pragma begin commit rollback savepoint
	release vacuum analyze reindex attach detach transaction immediate exclusive deferred
	union intersect except join inner left right full outer cross natural on asc desc
	conflict do nothing returning over partition window filter recursive with
	integer int real text blob numeric current_timestamp current_date current_time true false
	abort ignore fail of to column add rename action cascade restrict
);

# Words that cannot end a complete SQL statement: the clause they open needs
# something after them. A literal ending here is a truncated prefix.
my %SQL_END_KEYWORD = map { $_ => 1 } qw(
	from where and or not by into values set select distinct as on in is like between having
	join union all case when then else exists using inner left right outer cross natural
	primary key references unique constraint check column add rename to with recursive
	index view trigger temp temporary if update delete insert create drop alter pragma
	group order limit offset
);

my %SQL_DANGLING_OP = map { $_ => 1 }
	'(', ',', '=', '+', '-', '*', '/', '%', '<', '>', '<=', '>=', '<>', '!=', '||', '.', '->', '->>';

# Coarse SQL tokens: words, quoted strings, numbers, placeholders, operators.
sub sql_tokens {
	my ($sql) = @_;
	my @tokens;
	my $len = length $sql;
	my $i = 0;
	while ($i < $len) {
		my $c = substr($sql, $i, 1);
		if ($c =~ /\s/) { $i++; next }
		if (substr($sql, $i, 2) eq '--') {
			my $nl = index($sql, "\n", $i);
			$i = $nl < 0 ? $len : $nl + 1;
			next;
		}
		if (substr($sql, $i, 2) eq '/*') {
			my $end = index($sql, '*/', $i + 2);
			$i = $end < 0 ? $len : $end + 2;
			next;
		}
		if ($c eq "'" || $c eq '"' || $c eq '`') {
			my $j = $i + 1;
			while ($j < $len) {
				my $ch = substr($sql, $j, 1);
				if ($ch eq $c) {
					if (substr($sql, $j + 1, 1) eq $c) { $j += 2; next }
					last;
				}
				$j++;
			}
			push @tokens, [ 'string', substr($sql, $i, $j - $i + 1) ];
			$i = $j + 1;
			next;
		}
		if (substr($sql, $i) =~ /\A([A-Za-z_][A-Za-z0-9_]*)/) {
			push @tokens, [ 'word', $1 ];
			$i += length $1;
			next;
		}
		if (substr($sql, $i) =~ /\A(\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)/) {
			push @tokens, [ 'number', $1 ];
			$i += length $1;
			next;
		}
		if ($c eq '?' || $c eq '$' || $c eq ':' || $c eq '@') {
			push @tokens, [ 'param', $c ];
			$i++;
			next;
		}
		my $three = substr($sql, $i, 3);
		if ($three eq '->>') { push @tokens, [ 'op', '->>' ]; $i += 3; next }
		my $two = substr($sql, $i, 2);
		if ($two =~ /\A(?:\|\||<>|!=|<=|>=|<<|>>|->|\.\.)\z/) {
			push @tokens, [ 'op', $two ];
			$i += 2;
			next;
		}
		push @tokens, [ 'op', $c ];
		$i++;
	}
	return \@tokens;
}

sub non_runnable_reason {
	my ($sql) = @_;
	my $t = $sql;
	$t =~ s/^\s+//;
	$t =~ s/\s+$//;
	return 'empty' unless length $t;
	my $tok = sql_tokens($t);
	return 'empty' unless @$tok;
	pop @$tok while @$tok && $tok->[-1][0] eq 'op' && $tok->[-1][1] eq ';';
	return 'empty' unless @$tok;

	# A trigger body is one statement with its own semicolons and BEGIN..END.
	my $is_trigger = $t =~ /^create\s+(?:temp(?:orary)?\s+)?trigger\b/i ? 1 : 0;
	my $is_pragma = $t =~ /^pragma\b/i ? 1 : 0;

	if (!$is_trigger) {
		for my $k (0 .. $#$tok - 1) {
			return 'multi-statement' if $tok->[$k][0] eq 'op' && $tok->[$k][1] eq ';';
		}
	}

	my ($open, $close) = (0, 0);
	for my $k (@$tok) {
		$open++ if $k->[0] eq 'op' && $k->[1] eq '(';
		$close++ if $k->[0] eq 'op' && $k->[1] eq ')';
	}
	return 'unbalanced-parens' if $open != $close;

	my $last = $tok->[-1];
	return 'dangling-operator' if $last->[0] eq 'op' && $SQL_DANGLING_OP{ $last->[1] };
	return 'dangling-keyword'
		if !$is_pragma && $last->[0] eq 'word' && $SQL_END_KEYWORD{ lc $last->[1] };

	# SQL allows an identifier and its alias side by side, never three bare
	# words in a row: a test title or help sentence does.
	my $depth = 0;
	my $run = 0;
	for my $k (@$tok) {
		if ($k->[0] eq 'op' && $k->[1] eq '(') { $depth++; $run = 0; next }
		if ($k->[0] eq 'op' && $k->[1] eq ')') { $depth-- if $depth > 0; $run = 0; next }
		if ($depth == 0 && $k->[0] eq 'word' && !$SQL_KEYWORD{ lc $k->[1] }) {
			$run++;
			return 'prose-words' if $run >= 3;
		} else {
			$run = 0;
		}
	}

	# BEGIN only starts a transaction: BEGIN [transaction|immediate|exclusive|deferred].
	if ($tok->[0][0] eq 'word' && lc($tok->[0][1]) eq 'begin' && @$tok > 1) {
		my $next = $tok->[1];
		return 'prose-starter'
			unless $next->[0] eq 'word'
			&& lc($next->[1]) =~ /^(?:transaction|immediate|exclusive|deferred)\z/;
	}

	return '';
}

sub normalized_sql {
	my ($sql) = @_;
	my $n = $sql;
	$n =~ s/\s+/ /g;
	$n =~ s/^\s+|\s+$//g;
	$n =~ s/\s*([(),;=<>!])\s*/$1/g;
	return $n;
}

sub helper_context {
	my ($pre) = @_;
	return undef unless defined $pre;
	return $1 if $pre =~ /(?:&?\s*subs::)?(db_query|db_raw|db_insert|db_update|db_delete|db_fresh)\s*\(?\s*$/s;
	return '->' . $1 if $pre =~ /->\s*(query|do|select|selectrow_hashref|selectrow_arrayref|selectrow_array|selectall_hashref|selectall_arrayref|selectcol_arrayref|prepare)\s*\(\s*$/s;
	return undef;
}

sub regex_context {
	my ($pre) = @_;
	return 0 unless defined $pre;
	return 1 if $pre =~ /(?<![\w\$])(?:qr|m)\s*[\/\(\[\{<\|!]\s*$/;
	return 1 if $pre =~ /(?<![\w\$])s\s*[\/\(\[\{<\|!][^\/\(\[\{<\|!]*[\/\(\[\{<\|!]\s*$/;
	return 1 if $pre =~ /[=!]~\s*(?:qr\s*)?[\/\(\[\{<\|!]?\s*$/;
	return 0;
}

sub tables_of {
	my ($sql) = @_;
	my @tables;
	push @tables, $2 while $sql =~ /\b(?:from|join|into|update)\s+(["`\[]?)([A-Za-z_][A-Za-z0-9_]*)\1/gi;
	return \@tables;
}

sub hash_keys {
	my ($text, $open) = @_;
	my $len = length $text;
	my $i = $open + 1;
	my ($cdepth, $pdepth, $bdepth) = (1, 0, 0);
	my @keys;
	my $end;
	while ($i < $len) {
		my $c = substr($text, $i, 1);
		if ($c eq '#') {
			my $nl = index($text, "\n", $i);
			$i = $nl < 0 ? $len : $nl;
			next;
		}
		if ($cdepth == 1 && $pdepth == 0 && $bdepth == 0) {
			# Match the key at pos($text) with \G instead of substr($text, $i):
			# copying the rest of the file per character was quadratic and made
			# the whole extraction take over an hour on the big hash tables
			# (t/jawnql-sql-corpus.t timed out; job 00001471). Same match.
			pos($text) = $i;
			if ($text =~ /\G([A-Za-z_][A-Za-z0-9_]*|'[^']*'|"[^"]*")\s*=>/gc) {
				my $key = $1;
				$key =~ s/^['"]|['"]$//g;
				push @keys, $key;
				$i = pos($text);
				next;
			}
		}
		if ($c eq "'" || $c eq '"') {
			my ($str, $next) = read_delimited($text, $i, $c, $c, 0);
			$i = $next;
			next;
		}
		if ($c eq '{') { $cdepth++; $i++; next }
		if ($c eq '}') {
			$cdepth--;
			if ($cdepth == 0) { $end = $i; last }
			$i++;
			next;
		}
		if ($c eq '(') { $pdepth++; $i++; next }
		if ($c eq ')') { $pdepth-- if $pdepth > 0; $i++; next }
		if ($c eq '[') { $bdepth++; $i++; next }
		if ($c eq ']') { $bdepth-- if $bdepth > 0; $i++; next }
		$i++;
	}
	return (\@keys, $end);
}

sub scan_helpers {
	my ($text, $rel) = @_;
	my $starts = line_starts($text);
	my @out;
	my %opaque;
	pos($text) = 0;
	while ($text =~ /(?:&?\s*subs::)?(db_insert|db_update|db_delete)\s*\(/g) {
		my $helper = $1;
		my $open_end = $+[0];
		my $line = line_of($starts, $-[0]);
		my $i = $open_end;
		my $len = length $text;
		$i++ while $i < $len && substr($text, $i, 1) =~ /\s/;
		next if $i >= $len;
		my $c = substr($text, $i, 1);
		unless ($c eq "'" || $c eq '"') {
			$opaque{$helper}++;
			next;
		}
		my ($table, $after) = read_delimited($text, $i, $c, $c, 0);
		$table =~ s/\s+//g;
		unless ($table =~ /^[A-Za-z_][A-Za-z0-9_]*\z/) {
			$opaque{$helper}++;
			next;
		}
		my $j = $after;
		$j++ while $j < $len && substr($text, $j, 1) =~ /\s/;
		unless (substr($text, $j, 1) eq ',') {
			$opaque{$helper}++;
			next;
		}
		$j++;
		$j++ while $j < $len && substr($text, $j, 1) =~ /\s/;
		my @set_keys;
		my @where_keys;
		if (substr($text, $j, 1) eq '{') {
			my ($keys, $end) = hash_keys($text, $j);
			if ($helper eq 'db_insert') {
				@set_keys = @$keys;
			} elsif ($helper eq 'db_update') {
				@set_keys = @$keys;
				my $k = defined $end ? $end + 1 : $len;
				$k++ while $k < $len && substr($text, $k, 1) =~ /\s/;
				if (substr($text, $k, 1) eq ',') {
					$k++;
					$k++ while $k < $len && substr($text, $k, 1) =~ /\s/;
					if (substr($text, $k, 1) eq '{') {
						my ($wk) = hash_keys($text, $k);
						@where_keys = @$wk;
					}
				}
			} else {
				@where_keys = @$keys;
			}
		}
		my ($sql, $kind, $dynamic);
		if ($helper eq 'db_insert') {
			$kind = 'insert-helper';
			$dynamic = @set_keys ? 0 : 1;
			$sql = @set_keys
				? "INSERT INTO $table (" . join(', ', @set_keys) . ') VALUES (' . join(',', map { '?' } @set_keys) . ')'
				: "INSERT INTO $table (<dynamic columns>) VALUES (<dynamic values>)";
		} elsif ($helper eq 'db_update') {
			$kind = 'update-helper';
			$dynamic = (@set_keys && @where_keys) ? 0 : 1;
			my $set = @set_keys ? join(', ', map { "$_ = ?" } @set_keys) : '<dynamic set>';
			my $where = @where_keys ? ' WHERE ' . join(' AND ', map { "$_ = ?" } @where_keys) : ' WHERE <dynamic>';
			$sql = "UPDATE $table SET $set$where";
		} else {
			$kind = 'delete-helper';
			$dynamic = @where_keys ? 0 : 1;
			my $where = @where_keys ? ' WHERE ' . join(' AND ', map { "$_ = ?" } @where_keys) : ' WHERE <dynamic>';
			$sql = "DELETE FROM $table$where";
		}
		push @out, {
			'source'     => $rel,
			'line'       => $line,
			'area'       => area_of($rel),
			'helper'     => $helper,
			'kind'       => $kind,
			'sql'        => $sql,
			'normalized' => normalized_sql($sql),
			'dynamic'    => $dynamic,
			'table'      => $table,
			'columns'    => [@set_keys],
			'where'      => [@where_keys],
			'features'   => [],
		};
	}
	return (\@out, \%opaque);
}

sub area_of {
	my ($rel) = @_;
	my ($top) = split m{/}, $rel;
	return $top // '';
}

# --- build the corpus --------------------------------------------------------

sub build_corpus {
	my ($root) = @_;
	my $files = walk_files($root);
	my @statements;
	my %opaque_total;
	my $files_scanned = 0;
	my $files_with_sql = 0;
	for my $rel (@$files) {
		my $path = "$root/$rel";
		open(my $fh, '<:raw', $path) or next;
		my $text = do { local $/; <$fh> };
		close $fh;
		next unless defined $text && length $text;
		$files_scanned++;
		my $before = scalar @statements;
		my $strings = ($text =~ /\b(?:select|insert|update|delete|create|alter|drop|pragma|replace|begin|commit|rollback|savepoint|vacuum|analyze|reindex|attach|detach|values|db_(?:insert|update|delete|query|raw|fresh))\b/i)
			? scan_strings($text) : [];
		for my $s (@$strings) {
			next if regex_context($s->{'pre'});
			my $sql = $s->{'text'};
			next unless looks_like_sql($sql);
			my $helper = helper_context($s->{'pre'});
			my $feats = features_of($sql);
			my $dynamic = ($s->{'how'} eq 'dq' || $s->{'how'} eq 'qq')
				&& ($sql =~ /\$\{?[A-Za-z_]|\@\{?[A-Za-z_]/) ? 1 : 0;
			my $kind = kind_of($sql);
			push @statements, {
				'source'     => $rel,
				'line'       => $s->{'line'},
				'area'       => area_of($rel),
				'helper'     => $helper,
				'kind'       => $kind,
				'sql'        => $sql,
				'normalized' => normalized_sql($sql),
				'dynamic'    => $dynamic,
				'tables'     => tables_of($sql),
				'features'   => $feats,
				'how'        => $s->{'how'},
			};
		}
		my ($helper_entries, $opaque) = scan_helpers($text, $rel);
		push @statements, @$helper_entries;
		$opaque_total{$_} += $opaque->{$_} for keys %$opaque;
		$files_with_sql++ if scalar(@statements) > $before;
	}

	@statements = sort {
		$a->{'source'} cmp $b->{'source'}
			|| $a->{'line'} <=> $b->{'line'}
			|| $a->{'kind'} cmp $b->{'kind'}
			|| $a->{'normalized'} cmp $b->{'normalized'}
	} @statements;
	my %seen_id;
	for my $s (@statements) {
		my $base = $s->{'source'} . ':' . $s->{'line'};
		my $n = ++$seen_id{$base};
		$s->{'id'} = $n > 1 ? "$base#$n" : $base;
		my $reason = $s->{'dynamic'} ? 'dynamic' : non_runnable_reason($s->{'sql'});
		$s->{'runnable'} = $reason ? JSON::PP::false : JSON::PP::true;
		$s->{'non_runnable'} = $reason if $reason;
	}

	my (%by_kind, %by_area, %by_helper, %by_feature, %tables);
	my ($literal, $dynamic) = (0, 0);
	my ($runnable, $not_runnable) = (0, 0);
	my %non_runnable_reasons;
	for my $s (@statements) {
		$by_kind{$s->{'kind'}}++;
		$by_area{$s->{'area'}}++;
		$by_helper{$s->{'helper'}}++ if $s->{'helper'};
		$dynamic++ if $s->{'dynamic'};
		$literal++ unless $s->{'dynamic'};
		if ($s->{'runnable'}) { $runnable++ } else {
			$not_runnable++;
			$non_runnable_reasons{ $s->{'non_runnable'} // 'unknown' }++;
		}
		$by_feature{$_}++ for @{ $s->{'features'} || [] };
		$tables{$_}++ for @{ $s->{'tables'} || [] };
	}

	my @assignments;
	for my $name (sort keys %by_feature) {
		my $own = $FEATURE_OWNER{$name} or next;
		push @assignments, {
			'feature' => $name,
			'count'   => $by_feature{$name},
			'slice'   => $own->{'slice'},
			'job'     => $own->{'job'},
			'status'  => $own->{'status'},
			'supported_in_target' => $own->{'status'} eq 'target' ? JSON::PP::true : JSON::PP::false,
			'note'    => $own->{'note'},
		};
	}
	my @unsupported = grep { !$_->{'supported_in_target'} } @assignments;

	my @tables_sorted = sort { $tables{$b} <=> $tables{$a} || $a cmp $b } keys %tables;
	my @features_sorted = sort { $by_feature{$b} <=> $by_feature{$a} || $a cmp $b } keys %by_feature;

	return {
		'schema'    => $SCHEMA_VERSION,
		'generator' => 'scripts/jawnql_sql_corpus.pl',
		'scanned_dirs' => [@DIRS],
		'files_scanned' => $files_scanned,
		'files_with_sql' => $files_with_sql,
		'summary' => {
			'statements'  => scalar(@statements),
			'literal'     => $literal,
			'dynamic'     => $dynamic,
			'runnable'    => $runnable,
			'non_runnable' => $not_runnable,
			'non_runnable_reasons' => \%non_runnable_reasons,
			'by_kind'     => \%by_kind,
			'by_area'     => \%by_area,
			'by_helper'   => \%by_helper,
			'tables'      => scalar(@tables_sorted),
			'features'    => scalar(@features_sorted),
			'unsupported_features' => scalar(@unsupported),
		},
		'opaque_helper_calls' => \%opaque_total,
		'features'    => [@features_sorted],
		'tables'      => [@tables_sorted],
		'assignments' => \@assignments,
		'unsupported' => \@unsupported,
		'statements'  => \@statements,
	};
}

sub json_canonical {
	my ($data) = @_;
	return JSON::PP->new->utf8->canonical->encode($data);
}

# --- main --------------------------------------------------------------------

my $corpus = build_corpus($opt_root);
my $json = json_canonical($corpus);

if ($opt_explain) {
	my $want = $opt_explain;
	my @hits = grep { $_->{'id'} eq $want || (($_->{'source'} . ':' . $_->{'line'}) eq $want) } @{ $corpus->{'statements'} };
	if (!@hits) {
		print STDERR "jawnql_sql_corpus: no statement matches $want\n";
		exit 1;
	}
	for my $h (@hits) {
		print "$h->{'id'} [$h->{'kind'}]\n$h->{'sql'}\n\n";
	}
	exit 0;
}

if ($opt_check) {
	my $path = "$opt_root/$opt_out";
	unless (-e $path) {
		print STDERR "jawnql_sql_corpus: missing fixture $opt_out; run --write\n";
		exit 1;
	}
	open(my $fh, '<:raw', $path) or die "jawnql_sql_corpus: $path: $!\n";
	my $have = do { local $/; <$fh> };
	close $fh;
	if (($have // '') eq $json) {
		print "jawnql_sql_corpus: corpus matches $opt_out (" . scalar(@{ $corpus->{'statements'} }) . " statements)\n";
		exit 0;
	}
	my $old = eval { JSON::PP->new->utf8->decode($have) };
	if (ref $old eq 'HASH' && ref $old->{'statements'} eq 'ARRAY') {
		my %old_ids = map { $_->{'id'} => 1 } @{ $old->{'statements'} };
		my %new_ids = map { $_->{'id'} => 1 } @{ $corpus->{'statements'} };
		my @added = grep { !$old_ids{$_} } sort keys %new_ids;
		my @removed = grep { !$new_ids{$_} } sort keys %old_ids;
		print STDERR "jawnql_sql_corpus: fixture drift: " . scalar(@added) . " added, " . scalar(@removed) . " removed\n";
		for my $list (\@added, \@removed) {
			my $n = $#$list > 14 ? 14 : $#$list;
			print STDERR ($list == \@added ? "  + " : "  - ") . $list->[$_] . "\n" for 0 .. $n;
		}
	} else {
		print STDERR "jawnql_sql_corpus: fixture drift (format changed)\n";
	}
	print STDERR "run: perl scripts/jawnql_sql_corpus.pl --write\n";
	exit 1;
}

if (defined $opt_write) {
	my $path = "$opt_root/$opt_out";
	open(my $fh, '>:raw', $path) or die "jawnql_sql_corpus: $path: $!\n";
	print {$fh} $json;
	close $fh;
	print "jawnql_sql_corpus: wrote $opt_out (" . scalar(@{ $corpus->{'statements'} }) . " statements, "
		. scalar(@{ $corpus->{'unsupported'} }) . " unsupported constructs)\n";
	exit 0;
}

if ($opt_unsupported) {
	my $unsupported = $corpus->{'unsupported'};
	if (!@$unsupported) {
		print "jawnql_sql_corpus: no constructs outside the slice-3/4 target are used\n";
		exit 0;
	}
	print "Constructs outside the slice-3/4 SQL target (assigned to their owner slice):\n";
	for my $u (@$unsupported) {
		printf "  %-20s %5d  slice %-2s job %s  %s\n",
			$u->{'feature'}, $u->{'count'}, $u->{'slice'}, $u->{'job'}, $u->{'note'};
	}
	exit($opt_strict ? 1 : 0);
}

if ($opt_json) {
	print $json;
	exit 0;
}

if ($opt_summary) {
	my $s = $corpus->{'summary'};
	print "SQL corpus from @{[ join(', ', @DIRS) ]}\n";
	print "  files scanned: $corpus->{'files_scanned'} ($corpus->{'files_with_sql'} with SQL)\n";
	print "  statements:    $s->{'statements'} (literal $s->{'literal'}, dynamic $s->{'dynamic'})\n";
	print "  runnable:      $s->{'runnable'} (non-runnable $s->{'non_runnable'}: "
		. join(', ', map { "$_=$s->{'non_runnable_reasons'}{$_}" } sort keys %{ $s->{'non_runnable_reasons'} }) . ")\n";
	print "  kinds:         " . join(', ', map { "$_=$s->{'by_kind'}{$_}" } sort keys %{ $s->{'by_kind'} }) . "\n";
	print "  areas:         " . join(', ', map { "$_=$s->{'by_area'}{$_}" } sort keys %{ $s->{'by_area'} }) . "\n";
	print "  helpers:       " . join(', ', map { "$_=$s->{'by_helper'}{$_}" } sort keys %{ $s->{'by_helper'} }) . "\n";
	print "  opaque helper calls: " . join(', ', map { "$_=$corpus->{'opaque_helper_calls'}{$_}" } sort keys %{ $corpus->{'opaque_helper_calls'} }) . "\n";
	print "  tables:        $s->{'tables'}\n";
	print "  features ($s->{'features'}): " . join(', ', @{ $corpus->{'features'} }) . "\n";
	print "  unsupported (outside slice 3/4 target): $s->{'unsupported_features'}\n";
	for my $u (@{ $corpus->{'unsupported'} }) {
		printf "    %-20s %4d  -> slice %-2s job %s  %s\n", $u->{'feature'}, $u->{'count'}, $u->{'slice'}, $u->{'job'}, $u->{'note'};
	}
	print "  top tables:    " . join(', ', @{ $corpus->{'tables'} }[0 .. ($#{ $corpus->{'tables'} } > 9 ? 9 : $#{ $corpus->{'tables'} })]) . "\n";
	exit 0;
}
