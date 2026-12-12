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
$dbh->do('create table if not exists ai_spend (uuid text, run text, tokens_in int, tokens_out int, calls int, metered int)');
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
	my $state = JSON::PP->new->encode({ semantic_mode => 'block', steps => [] });
	$dbh->do('insert into agent_run (id, kind, name, state, started, finished, state_json) values (?,?,?,?,?,?,?)',
		undef, '990001', 'coding', 'audit-fixture', 'finished', "$now", "$now", $state);
	$dbh->do('insert into agent_step (uuid, run_id, seq, action_json, observation) values (?,?,?,?,?)',
		undef, 'audit-fixture-1', '990001', 0, '{"action":"grep","pattern":"x"}', '');
	$dbh->do('insert into agent_step (uuid, run_id, seq, action_json, observation) values (?,?,?,?,?)',
		undef, 'audit-fixture-2', '990001', 1, '{"action":"read","path":"a.pl","symbol":"foo"}', '');
	$dbh->do('insert into ai_spend (uuid, run, tokens_in, tokens_out, calls, metered) values (?,?,?,?,?,?)',
		undef, 'audit-fixture-3', '990001', 1234, 10, 1, 1);
	my $out = `perl "$script" --days 1 --json 2>/dev/null`;
	my $data = eval { JSON::PP->new->decode($out) };
	ok(ref $data->{'modes'}{'block'} eq 'HASH', 'a block-mode run groups under block');
	cmp_ok($data->{'modes'}{'block'}{'runs'} + 0, '>=', 1, '...as a counted run');
	cmp_ok($data->{'modes'}{'block'}{'finished'} + 0, '>=', 1, '...counted finished');
	is($data->{'modes'}{'block'}{'tin_med'} + 0, 1234, '...with its banked tokens');
	$dbh->do('delete from ai_spend where run = ?', undef, '990001');
	$dbh->do('delete from agent_step where run_id = ?', undef, '990001');
	$dbh->do('delete from agent_run where id = ?', undef, '990001');
	$dbh->disconnect;
}

done_testing();
