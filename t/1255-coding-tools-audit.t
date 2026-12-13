# tests-for: scripts/coding_tools_audit.pl
# covers:    the coding tools audit runs read-only against the ledger, accepts
#            --days N and --days=N, and emits per-mode groups as JSON.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
my $script = "$root/scripts/coding_tools_audit.pl";

# The seeded sandbox ledger may lack ai_spend (it arrives by migration, not
# schema.sql); the audit reads it, so create the shape it needs if absent.
require DBI;
my $dbh = DBI->connect("dbi:SQLite:dbname=$root/database/jawnos.db", '', '',
	{ RaiseError => 1, PrintError => 0 });
$dbh->do('create table if not exists ai_spend (uuid text, run text, tokens_in int, tokens_out int, tokens_cached int, tokens_cache_write int, calls int, metered int)');
# A sandbox whose ledger predates the cache columns gets them here; a duplicate
# ADD COLUMN is the expected no-op.
eval { $dbh->do('alter table ai_spend add column tokens_cached int') };
eval { $dbh->do('alter table ai_spend add column tokens_cache_write int') };
$dbh->do('delete from ai_spend where run = ?', undef, '990001');
$dbh->do('delete from agent_step where run_id = ?', undef, '990001');
$dbh->do('delete from agent_run where id = ?', undef, '990001');

foreach my $args (['--days=1'], ['--days', '1']) {
	my $out = `perl "$script" @$args --json 2>/dev/null`;
	is($? >> 8, 0, "audit exits clean with @{$args}");
	my $data = eval { JSON::PP->new->decode($out) };
	ok(ref $data eq 'HASH' && ref $data->{'modes'} eq 'HASH', 'and emits per-mode JSON groups');
	is($data->{'days'} + 0, 1, 'and honours the day window');
}
my $bad = `perl "$script" --days=banana 2>&1`;
ok($? != 0, 'a non-numeric --days is refused');

# A seeded run in a known mode groups and prices correctly (the empty-ledger
# runs above never reach the aggregation the first live run crashed in).
{
	my $now = time() * 1000;
	my $state = JSON::PP->new->encode({ semantic_mode => 'audit', steps => [] });
	$dbh->do('insert into agent_run (id, kind, name, state, started, finished, state_json) values (?,?,?,?,?,?,?)',
		undef, '990001', 'coding', 'audit-fixture', 'finished', "$now", "$now", $state);
	$dbh->do('insert into agent_step (uuid, run_id, seq, action_json, observation) values (?,?,?,?,?)',
		undef, 'audit-fixture-1', '990001', 0, '{"action":"grep","pattern":"x"}', '');
	$dbh->do('insert into agent_step (uuid, run_id, seq, action_json, observation) values (?,?,?,?,?)',
		undef, 'audit-fixture-2', '990001', 1, '{"action":"read","path":"a.pl","symbol":"foo"}', '');
	$dbh->do('insert into agent_step (uuid, run_id, seq, action_json, observation) values (?,?,?,?,?)',
		undef, 'audit-fixture-3', '990001', 2, '{"action":"grep","pattern":"coding_read_range"}', '');
	$dbh->do('insert into agent_step (uuid, run_id, seq, action_json, observation) values (?,?,?,?,?)',
		undef, 'audit-fixture-4', '990001', 3, '{"action":"grep","pattern":"a phrase"}', '(no matches)');
	$dbh->do('insert into ai_spend (uuid, run, tokens_in, tokens_out, tokens_cached, calls, metered) values (?,?,?,?,?,?,?)',
		undef, 'audit-fixture-5', '990001', 1234, 10, 500, 1, 1);
	my $out = `perl "$script" --days 1 --json 2>/dev/null`;
	my $data = eval { JSON::PP->new->decode($out) };
	ok(ref $data->{'modes'}{'audit'} eq 'HASH', 'a run groups under its mode');
	cmp_ok($data->{'modes'}{'audit'}{'runs'} + 0, '>=', 1, '...as a counted run');
	cmp_ok($data->{'modes'}{'audit'}{'finished'} + 0, '>=', 1, '...counted finished');
	is($data->{'modes'}{'audit'}{'tin_med'} + 0, 1234, '...with its banked tokens');
	is($data->{'modes'}{'audit'}{'tools_mean'}{'grep'} + 0, 3, '...counting every grep');
	is($data->{'modes'}{'audit'}{'tools_mean'}{'idgrep'} + 0, 1, '...the identifier-shaped one');
	is($data->{'modes'}{'audit'}{'tools_mean'}{'nomatch'} + 0, 1, '...and the empty one');
	is($data->{'modes'}{'audit'}{'reads_per_patch'} + 0, 0, 'reads/patch is 0 when nothing patched');
	is($data->{'modes'}{'audit'}{'cached_mean'} + 0, 500, 'the cached input is counted');
	is($data->{'modes'}{'audit'}{'cache_pct'} + 0, 41, 'and priced as a share of the input');
	$dbh->do('delete from ai_spend where run = ?', undef, '990001');
	$dbh->do('delete from agent_step where run_id = ?', undef, '990001');
	$dbh->do('delete from agent_run where id = ?', undef, '990001');
	$dbh->disconnect;
}

done_testing();
