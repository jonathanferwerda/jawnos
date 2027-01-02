# tests-for: scripts/jawnql_sql_corpus.pl t/fixtures/jawnql-sql-corpus.json database/schema.sql
# covers:    the jawnql SQL corpus extractor: literals and heredocs become
#            statements, the db_insert/db_update/db_delete helper shapes become
#            typed table/column rows, non-SQL and regex strings are skipped,
#            dialect features are detected and assigned to their owner slice,
#            --write/--check pin the fixture and --unsupported/--strict report
#            constructs outside the slice-3/4 SQL target; database/schema.sql
#            declares the runtime house tables and columns the corpus SQL names.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP ();
use DBI;

my $root = "$FindBin::Bin/..";
my $script = "$root/scripts/jawnql_sql_corpus.pl";

sub write_text {
	my ($path, $text) = @_;
	my ($dir) = $path =~ m{^(.*)/[^/]+\z};
	make_path($dir) if defined $dir && length $dir && !-d $dir;
	open(my $fh, '>:raw', $path) or die "write $path: $!";
	print {$fh} $text;
	close $fh;
}

sub slurp {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $data = <$fh>;
	close $fh;
	return defined $data ? $data : '';
}

my $seq = 0;
sub run_corpus {
	my (@args) = @_;
	$seq++;
	my $out = "$FindBin::Bin/../.jawnql-corpus-out.$$.$seq";
	my $err = "$FindBin::Bin/../.jawnql-corpus-err.$$.$seq";
	my $cmd = join(' ', map { my $a = $_; $a =~ s/'/'\\''/g; "'$a'" } ($^X, $script, @args));
	my $rc = system("$cmd > '$out' 2> '$err'") >> 8;
	my $stdout = slurp($out);
	my $stderr = slurp($err);
	unlink $out, $err;
	return ($rc, $stdout, $stderr);
}

# --- a miniature tree with one of each SQL shape ----------------------------
my $tmp = tempdir(CLEANUP => 1);

write_text("$tmp/lib/Fake.pm", <<'PERL');
package Fake;
sub run {
    my $u = 'x';
    my $rows = &subs::db_query('select uuid, name from people where app = ? limit 1', 'x');
    my $dyn = &subs::db_query("select * from appointments where uuid = '$u'");
    &subs::db_insert('tickets', { uuid => $id, status => 'active', nested => { a => 1 }, amount => 5 });
    &subs::db_update('tickets', { status => 'done', server_time => 1 }, { uuid => $id });
    &subs::db_delete('cache', { uuid => $id, context => 'x' });
    &subs::db_raw(q{select json_extract(data, '$.a') as a from appointments where json_valid(data)});
    my $sql = <<'SQL';
select name from appointments_fts where appointments_fts match 'quick' order by bm25(appointments_fts) limit 5;
SQL
    my $not_sql = 'please select an option from the menu';
    return 1 if $q =~ /select .* from/;
}
1;
PERL

write_text("$tmp/perl/thing.pl", <<'PERL');
my $r = &subs::db_query('select count(*) as n from appointments');
$dbh->do(qq{select substr(name, 1, 3) from people where name like 'a%' escape '\'});
&subs::db_insert($tbl, $data);
my $dyn = "select uuid from notes where uuid = ?";
PERL

write_text("$tmp/scripts/tool.pl", <<'PERL');
#!/usr/bin/perl
my $dbh = DBI->connect('dbi:SQLite:dbname=x', '', '');
$dbh->do("insert into settings (app, setting, value) values (?, ?, ?)", undef, 'a', 'b', 'c');
$dbh->selectall_arrayref('select name from sqlite_master where type = ?', undef, 'table');
$dbh->do('create table if not exists extra (id integer primary key autoincrement, name text not null unique, n integer default 0)');
$dbh->do("update settings set value = 'x' where app = 'a'");
$dbh->do("delete from cache where uuid = 'z'");
$dbh->do("pragma journal_mode=WAL");
$dbh->do("insert into x (a) values (1) on conflict(a) do update set a = 2 returning a");
$dbh->do('create trigger extra_trig after insert on extra begin select 1; end');
$dbh->do('drop trigger if exists extra_trig');
PERL

write_text("$tmp/t/fake.t", <<'PERL');
my $r = $db->selectrow_arrayref("SELECT id FROM t WHERE id IN (1,2) GROUP BY id HAVING count(*) > 0 ORDER BY id DESC");
my $trunc = 'select count(*) as c from ';
my $prose = 'select chooses an option from a keyed list';
my $multi = 'select 1; delete from appointments';
my $paren = 'select * from t where (';
PERL

my ($rc, $out, $err) = run_corpus('--root', $tmp, '--summary');
is($rc, 0, 'extractor summary succeeds on the mini tree') or diag($err);
like($out, qr/statements:\s+\d+/, 'the summary reports statements');

($rc, $out, $err) = run_corpus('--root', $tmp, '--json');
is($rc, 0, 'extractor json succeeds');
my $c = eval { JSON::PP->new->utf8->decode($out) };
is(ref $c, 'HASH', 'the output is a JSON object') or diag("decode: $@");

my @st = @{ $c->{'statements'} || [] };
my $find = sub {
	my ($pred) = @_;
	my ($hit) = grep { $pred->($_) } @st;
	return $hit;
};

# literal db_query statement with helper and features
{
	my $s = $find->(sub { $_->{'source'} eq 'lib/Fake.pm' && $_->{'helper'} eq 'db_query' && $_->{'sql'} =~ /from people/ });
	ok($s, 'a literal db_query string is extracted') or diag(explain([map { "$_->{source}:$_->{line} $_->{kind}" } @st]));
	is($s->{'kind'}, 'select', 'and classified as a select');
	is($s->{'area'}, 'lib', 'with its area');
	like($s->{'sql'}, qr/select uuid, name from people/, 'keeping the SQL text');
	ok((grep { $_ eq 'select' } @{ $s->{'features'} }), 'feature select');
	ok((grep { $_ eq 'limit' } @{ $s->{'features'} }), 'feature limit');
	is($s->{'dynamic'}, 0, 'a single-quoted statement is not dynamic');
}

# interpolated double-quoted statement is flagged dynamic
{
	my $s = $find->(sub { $_->{'source'} eq 'lib/Fake.pm' && $_->{'sql'} =~ /from appointments where uuid/ });
	ok($s, 'an interpolated db_query string is extracted');
	is($s->{'dynamic'}, 1, 'and marked dynamic');
}

# helper-built INSERT shape with top-level hash keys
{
	my $s = $find->(sub { $_->{'kind'} eq 'insert-helper' && ($_->{'table'} // '') eq 'tickets' });
	ok($s, 'db_insert with a literal table and hash is extracted');
	is($s->{'sql'}, 'INSERT INTO tickets (uuid, status, nested, amount) VALUES (?,?,?,?)',
		'built into an INSERT with the literal top-level columns');
	is_deeply($s->{'columns'}, [qw(uuid status nested amount)], 'columns keep the source order');
	is($s->{'helper'}, 'db_insert', 'helper recorded');
}

# helper-built UPDATE shape with SET and WHERE columns
{
	my $s = $find->(sub { $_->{'kind'} eq 'update-helper' && ($_->{'table'} // '') eq 'tickets' });
	ok($s, 'db_update with a literal table and hashes is extracted');
	is($s->{'sql'}, 'UPDATE tickets SET status = ?, server_time = ? WHERE uuid = ?', 'UPDATE shape with WHERE');
	is_deeply($s->{'columns'}, [qw(status server_time)], 'SET columns');
	is_deeply($s->{'where'}, [qw(uuid)], 'WHERE columns');
}

# helper-built DELETE shape
{
	my $s = $find->(sub { $_->{'kind'} eq 'delete-helper' && ($_->{'table'} // '') eq 'cache' });
	ok($s, 'db_delete with a literal table and hash is extracted');
	is($s->{'sql'}, 'DELETE FROM cache WHERE uuid = ? AND context = ?', 'DELETE shape');
	is_deeply($s->{'where'}, [qw(uuid context)], 'WHERE columns');
}

# q{} string and JSON1 features
{
	my $s = $find->(sub { $_->{'source'} eq 'lib/Fake.pm' && $_->{'helper'} eq 'db_raw' });
	ok($s, 'a q{} SQL string is extracted');
	like($s->{'sql'}, qr/json_extract/, 'JSON1 SQL kept');
	ok((grep { $_ eq 'json1' } @{ $s->{'features'} }), 'feature json1');
	ok((grep { $_ eq 'json_path' } @{ $s->{'features'} }), 'feature json_path');
}

# heredoc SQL with FTS features
{
	my $s = $find->(sub { ($_->{'how'} // '') eq 'heredoc' });
	ok($s, 'a heredoc SQL string is extracted');
	like($s->{'sql'}, qr/match 'quick'/, 'heredoc body kept');
	ok((grep { $_ eq 'fts_match' } @{ $s->{'features'} }), 'feature fts_match');
	ok((grep { $_ eq 'fts_bm25' } @{ $s->{'features'} }), 'feature fts_bm25');
	ok((grep { $_ eq 'order_by' } @{ $s->{'features'} }), 'feature order_by');
}

# non-SQL and regex context are skipped
ok(!(grep { ($_->{'sql'} // '') =~ /please select an option/ } @st), 'a prose string with SQL words is not a statement');
ok(!(grep { ($_->{'sql'} // '') =~ /^select \.\* from/ } @st), 'a regex literal is not a statement');

# pragma and upsert in scripts
{
	my $s = $find->(sub { $_->{'kind'} eq 'pragma' });
	ok($s, 'a PRAGMA statement is extracted');
	like($s->{'sql'}, qr/journal_mode/, 'pragma text kept');
	ok((grep { $_ eq 'pragma' } @{ $s->{'features'} }), 'feature pragma');

	my $u = $find->(sub { ($_->{'sql'} // '') =~ /on conflict\(a\) do update/ });
	ok($u, 'an upsert statement is extracted');
	ok((grep { $_ eq 'upsert' } @{ $u->{'features'} }), 'feature upsert');
	ok((grep { $_ eq 'returning' } @{ $u->{'features'} }), 'feature returning');
}

# substr and LIKE ESCAPE
{
	my $s = $find->(sub { ($_->{'sql'} // '') =~ /substr\(name/ });
	ok($s, 'a substr query is extracted');
	ok((grep { $_ eq 'substr' } @{ $s->{'features'} }), 'feature substr');
	ok((grep { $_ eq 'like' } @{ $s->{'features'} }), 'feature like');
	ok((grep { $_ eq 'like_escape' } @{ $s->{'features'} }), 'feature like_escape');
}

# select features in the test file
{
	my $s = $find->(sub { $_->{'source'} eq 't/fake.t' });
	ok($s, 'a SQL string in a test file is extracted');
	ok((grep { $_ eq 'in_list' } @{ $s->{'features'} }), 'feature in_list');
	ok((grep { $_ eq 'having' } @{ $s->{'features'} }), 'feature having');
	ok((grep { $_ eq 'group_by' } @{ $s->{'features'} }), 'feature group_by');
}

# runnable classification: a truncated fragment of a concatenated query, a
# prose string that starts with a keyword, an unbalanced-paren fragment and a
# two-statement string stay in the corpus but are not runnable SQL (job 00001299)
{
	my $trunc = $find->(sub { ($_->{'sql'} // '') =~ /^select count\(\*\) as c from\s*\z/ });
	ok($trunc, 'a truncated SQL prefix is extracted');
	is($trunc->{'runnable'}, JSON::PP::false, 'and marked non-runnable');
	is($trunc->{'non_runnable'}, 'dangling-keyword', 'with the dangling-keyword reason');

	my $paren = $find->(sub { ($_->{'sql'} // '') =~ /^select \* from t where \(\s*\z/ });
	ok($paren, 'an unbalanced-paren fragment is extracted');
	is($paren->{'runnable'}, JSON::PP::false, 'and marked non-runnable');
	is($paren->{'non_runnable'}, 'unbalanced-parens', 'with the unbalanced-parens reason');

	my $prose = $find->(sub { ($_->{'sql'} // '') =~ /^select chooses an option/ });
	ok($prose, 'a prose string starting with select is extracted');
	is($prose->{'runnable'}, JSON::PP::false, 'and marked non-runnable');
	is($prose->{'non_runnable'}, 'prose-words', 'with the prose-words reason');

	my $multi = $find->(sub { ($_->{'sql'} // '') =~ /^select 1; delete from/ });
	ok($multi, 'a two-statement string is extracted');
	is($multi->{'runnable'}, JSON::PP::false, 'and marked non-runnable');
	is($multi->{'non_runnable'}, 'multi-statement', 'with the multi-statement reason');

	my $lit = $find->(sub { $_->{'source'} eq 'lib/Fake.pm' && ($_->{'helper'} // '') eq 'db_query' && ($_->{'sql'} // '') =~ /from people/ });
	is($lit->{'runnable'}, JSON::PP::true, 'a literal statement is runnable');
	ok(!exists $lit->{'non_runnable'}, 'and carries no non-runnable reason');

	my $dyn = $find->(sub { $_->{'source'} eq 'lib/Fake.pm' && ($_->{'sql'} // '') =~ /from appointments where uuid/ });
	is($dyn->{'runnable'}, JSON::PP::false, 'an interpolated statement is not runnable');
	is($dyn->{'non_runnable'}, 'dynamic', 'with the dynamic reason');

	my $trig = $find->(sub { ($_->{'sql'} // '') =~ /^create trigger/i });
	is($trig->{'runnable'}, JSON::PP::true, 'a trigger body with its own semicolons stays runnable');

	my $facts = $c->{'summary'};
	is($facts->{'runnable'} + $facts->{'non_runnable'}, $facts->{'statements'},
		'summary runnable and non-runnable sum to the statements');
	is($facts->{'non_runnable_reasons'}{'prose-words'} // 0, 1, 'summary counts the prose-words reason');
	is($facts->{'non_runnable_reasons'}{'dynamic'} // 0, 1, 'summary counts the dynamic reason');
}

# opaque helper call is counted, not silently dropped
is($c->{'opaque_helper_calls'}{'db_insert'}, 1, 'a db_insert with a variable table is counted as opaque');

# unsupported constructs are assigned to owner slices
{
	my %unsupported = map { $_->{'feature'} => $_ } @{ $c->{'unsupported'} || [] };
	ok($unsupported{'pragma'}, 'pragma is listed outside the slice-3/4 target');
	is($unsupported{'pragma'}{'slice'}, 6, 'pragma belongs to the service slice');
	is($unsupported{'pragma'}{'job'}, '00000706', 'pragma owner job recorded');
	ok($unsupported{'pragma'}{'status'}, 'status recorded');

	ok($unsupported{'fts_match'}, 'fts_match is assigned to slice 5');
	is($unsupported{'fts_match'}{'slice'}, 5, 'fts_match slice');
	is($unsupported{'fts_match'}{'job'}, '00000705', 'fts_match job');

	ok($unsupported{'upsert'}, 'upsert assigned');
	is($unsupported{'upsert'}{'slice'}, 4, 'upsert slice');
	is($unsupported{'returning'}{'slice'}, 4, 'returning slice');

	my %assign = map { $_->{'feature'} => $_ } @{ $c->{'assignments'} || [] };
	ok($assign{'json1'}, 'json1 assigned');
	is($assign{'json1'}{'status'}, 'target', 'JSON1 is in the compatibility target');
	is($assign{'json_path'}{'job'}, '00000719', 'JDoc paths belong to slice 6b');
	is($assign{'json_path'}{'supported_in_target'}, JSON::PP::false, 'JDoc paths are outside the slice-3/4 target');
}

# --unsupported and --strict
($rc, $out, $err) = run_corpus('--root', $tmp, '--unsupported');
is($rc, 0, '--unsupported is informational without --strict');
like($out, qr/fts_match\s+\d+\s+slice 5\s+job 00000705/, 'the unsupported report names the owner slice and job');
($rc, $out, $err) = run_corpus('--root', $tmp, '--unsupported', '--strict');
is($rc, 1, '--strict exits 1 when unsupported constructs are used');

# --explain
{
	my ($s) = grep { $_->{'kind'} eq 'insert-helper' } @st;
	my ($erc, $eout, $eerr) = run_corpus('--root', $tmp, '--explain', $s->{'id'});
	is($erc, 0, '--explain finds a statement by id');
	like($eout, qr/INSERT INTO tickets/, 'and prints its SQL');
}

# --write and --check pin the fixture
($rc, $out, $err) = run_corpus('--root', $tmp, '--write', '--out', 'corpus.json');
is($rc, 0, '--write records the corpus fixture') or diag($err);
ok(-e "$tmp/corpus.json", 'the fixture file exists');
($rc, $out, $err) = run_corpus('--root', $tmp, '--check', '--out', 'corpus.json');
is($rc, 0, '--check passes on an unchanged tree') or diag("$out$err");

open(my $add, '>>:raw', "$tmp/perl/thing.pl") or die $!;
print {$add} qq{my \$more = &subs::db_query('select 1 from settings');\n};
close $add;
($rc, $out, $err) = run_corpus('--root', $tmp, '--check', '--out', 'corpus.json');
is($rc, 1, '--check fails when a new SQL statement appears without the fixture');
like($err, qr/drift: 1 added/, 'and names the added count');

# triggers are their own deferred feature, never target DDL (job 00001340)
{
	my $trig = $find->(sub { ($_->{'sql'} // '') =~ /^create trigger/i });
	ok($trig, 'a CREATE TRIGGER statement is extracted');
	is($trig->{'kind'}, 'trigger', 'and classified as kind trigger, not ddl');
	ok((grep { $_ eq 'trigger' } @{ $trig->{'features'} }), 'with the trigger feature');
	ok(!(grep { $_ eq 'ddl' } @{ $trig->{'features'} }), 'and not the target ddl feature');
	my $dropt = $find->(sub { ($_->{'sql'} // '') =~ /^drop trigger/i });
	ok($dropt, 'a DROP TRIGGER statement is extracted');
	is($dropt->{'kind'}, 'trigger', 'and classified as kind trigger too');
	ok(!(grep { $_ eq 'ddl' } @{ $dropt->{'features'} }), 'with no target ddl feature');
}

# --- the committed fixture is internally consistent; the live tree extracts --
{
	my $fixture = eval { JSON::PP->new->utf8->decode(slurp("$root/t/fixtures/jawnql-sql-corpus.json")) };
	is(ref $fixture, 'HASH', 'the committed corpus fixture is readable');
	is(scalar(@{ $fixture->{'statements'} }), $fixture->{'summary'}{'statements'},
		'the fixture statement count matches its summary');
	my %assigned = map { $_->{'feature'} => 1 } @{ $fixture->{'assignments'} };
	my @unassigned = grep { !$assigned{$_} } @{ $fixture->{'features'} };
	is_deeply(\@unassigned, [], 'every feature in the fixture has an owner assignment');
	my @not_unsupported = grep { $_->{'supported_in_target'} } @{ $fixture->{'unsupported'} };
	is_deeply(\@not_unsupported, [], 'no assignment marked target appears in the unsupported list');
	my ($pm) = grep { $_->{'feature'} eq 'pragma_maintenance' } @{ $fixture->{'assignments'} };
	is($pm && $pm->{'status'}, 'engine', 'maintenance/tuning PRAGMAs are classified engine-tooling (job 00001339)');
	like($pm->{'note'} // '', qr/jawnql store check.*jawnql store compact/, 'the classification names the tooling replacement');
	ok(scalar(@{ $fixture->{'statements'} }) > 1000, 'the snapshot holds the whole tree corpus');
	my $facts = $fixture->{'summary'} || {};
	is(($facts->{'runnable'} // 0) + ($facts->{'non_runnable'} // 0), $facts->{'statements'} // 0,
		'the fixture summary counts runnable and non-runnable statements');
	ok(($facts->{'non_runnable'} // 0) > 0, 'the fixture records the non-runnable literals');
	ok(($facts->{'non_runnable_reasons'}{'unbalanced-parens'} // 0) > 0, 'and counts the truncated fragments');
	my @wrong_flags = grep { ($_->{'runnable'} ? 0 : 1) != (exists $_->{'non_runnable'} ? 1 : 0) }
		@{ $fixture->{'statements'} };
	is_deeply(\@wrong_flags, [], 'a statement is non-runnable exactly when it carries a reason');
	my @non_runnable_with_semicolon = grep {
		!$_->{'runnable'} && ($_->{'non_runnable'} // '') eq 'multi-statement'
			&& ($_->{'sql'} // '') =~ /^\s*create\s+(?:temp(?:orary)?\s+)?trigger\b/i
	} @{ $fixture->{'statements'} };
	is(scalar @non_runnable_with_semicolon, 0, 'a trigger body is never marked multi-statement');
	my $by_kind = $fixture->{'summary'}{'by_kind'} || {};
	ok(($by_kind->{'trigger'} // 0) > 0, 'the fixture counts trigger statements under kind trigger');
	my @trigger_ddl = grep {
		($_->{'kind'} // '') eq 'ddl' && ($_->{'sql'} // '') =~ /\b(?:create|drop)\s+(?:temp(?:orary)?\s+)?trigger\b/i
	} @{ $fixture->{'statements'} };
	is(scalar @trigger_ddl, 0, 'no trigger statement is classified as target ddl');
	my ($trig_own) = grep { $_->{'feature'} eq 'trigger' } @{ $fixture->{'assignments'} };
	ok($trig_own && !$trig_own->{'supported_in_target'}, 'the trigger feature is owned and not supported in the target');

	# --check compares the snapshot with the tree and exits 1 when line numbers or
	# queries moved on since it was recorded. That is a refresh prompt for the
	# slice's maintainers, not a landing gate: the shared tree moves every landing.
	($rc, $out, $err) = run_corpus('--root', $root, '--json');
	is($rc, 0, 'the extractor runs cleanly on the live tree') or diag($err);
	my $live = eval { JSON::PP->new->utf8->decode($out) };
	is(ref $live, 'HASH', 'and produces a JSON corpus');
	ok(($live->{'summary'}{'statements'} // 0) >= 1000, 'with the house statements');
	for my $f (qw(select ddl insert json1 fts_match pragma)) {
		ok((grep { $_ eq $f } @{ $live->{'features'} || [] }), "the live corpus keeps feature $f");
	}
}

# --- database/schema.sql declares the runtime house tables the corpus SQL names
# (job 00001298). The runtime creates in Migrations.pm / Run.pm / Scan.pm and the
# alter columns in Manager/Part30.pm used to be missing from the tracked schema,
# so a fresh schema.sql-only import hit EXEC_UNKNOWN_TABLE on house SQL. The index
# stores (chunk/chunk_fts/meta/report) live in their own database files, and the
# test-local names (t, base, base_fts, plain_fts, seeded, dbstat) stay out.
{
	my $schema = slurp("$root/database/schema.sql");
	ok(length $schema, 'database/schema.sql is readable');
	my @statements = grep { /\S/ } split /;[ \t]*\n/, $schema;
	my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
		{ RaiseError => 1, PrintError => 0 });
	$dbh->do($_) for @statements;
	my %object = map { lc($_->[0]) => $_->[1] }
		@{ $dbh->selectall_arrayref(
			"SELECT name, type FROM sqlite_master WHERE type IN ('table','view')") };
	for my $tbl (qw(
		ledger_accounts journal staged_records staged_fixes migrations
		ai_house ai_jobs ai_budget ai_spend ai_spend_daily
		where_calls where_feedback code_index_calls mcp_calls where_audit
		numbering number_blocks backfills scan_house scan_jobs
		steps_daily steps_in_session steps_per_session
	)) {
		ok($object{$tbl}, "schema.sql declares $tbl");
	}
	my %want_column = (
		warehouse => [qw(kind app movement vendor manufacturer currency amount tax aux total duration notes state source_uuid)],
		continent => [qw(signatorial speed altitude)],
		remote_machines => [qw(ollama_models)],
		paired_devices => [qw(kind app_kind app_pubkey)],
		device_requests => [qw(kind app_kind app_pubkey)],
	);
	for my $tbl (sort keys %want_column) {
		my %col = map { $_->[1] => 1 } @{ $dbh->selectall_arrayref("PRAGMA table_info(\"$tbl\")") };
		my @missing = grep { !$col{$_} } @{ $want_column{$tbl} };
		is_deeply(\@missing, [], "schema.sql $tbl has the runtime-added columns")
			or diag("missing: " . join(', ', @missing));
	}
}

done_testing();
