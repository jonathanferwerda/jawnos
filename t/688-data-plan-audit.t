# tests-for: scripts/data_plan_audit.pl scripts/data_questions_eval.pl lib/JawnOS/Domain/DataPlanRegistry.pm
# covers:    the read-only data-plan audit. A throwaway database holds a valid
#           rule with a matching example, a rule whose example no longer matches,
#           two rules that tie on an example, an expired rule, and recent
#           guide_turn rows: one answered off the deterministic paths and one
#           failed turn close to an example. The script is driven as a process
#           (--db, --days 7, --json) and the findings are asserted by type. A
#           sentinel setting proves the audit wrote nothing.
#
# The fixture rules are money actions on purpose: an action rule validates
# without a data table, so the test isolates the audit from the catalogue. The
# eval test (t/673) carries the data-plan rule and its table.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Mojo::SQLite;
use Symbol qw(gensym);

my $root = "$FindBin::Bin/..";
my $script = "$root/scripts/data_plan_audit.pl";
plan skip_all => "no data-plan audit at $script" unless -f $script;

# --------------------------------------------------------------- the store
my $dir = tempdir('data-plan-audit-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $db_path = "$dir/audit.db";
my $sql = Mojo::SQLite->new('sqlite:' . $db_path);
my $db = $sql->db;

$db->query('create table settings (setting text, app text, value text, device text)');
$db->query('create table agent_tools (uuid text, updated_at text, kind text, status text, spec text, spec_hash text, note text)');
$db->query('create table guide_turn (uuid text, timestamp text, question text, path text, model text, outcome text, action_ok text)');

my $now = int(time() * 1000);

# One money action rule. Every fixture rule shares the shape so only the phrase
# pattern differs; that keeps a tie a real tie.
sub money_rule {
	my (%o) = @_;
	my %rule = (
		name    => $o{'name'},
		words   => $o{'words'} || ['in the last year'],
		pattern => {
			all  => $o{'all'} || ['spend'],
			any  => $o{'any'} || ['in the last year'],
			slots => {
				vendor => { type => 'string', required => 0, from => 'vendor' },
			},
		},
		kind    => 'action',
		action  => {
			action => 'money', mode => 'spend', period => 'trailing_year',
			vendor => { slot => 'vendor' },
		},
		format   => 'money_speech',
		examples => [ {
			question => $o{'question'},
			expect   => $o{'expect'}
				|| { action => 'money', mode => 'spend', period => 'trailing_year', vendor => 'coffee' },
		} ],
		priority   => exists $o{'priority'} ? $o{'priority'} : 50,
		confidence => exists $o{'confidence'} ? $o{'confidence'} : 0.9,
		read_only  => 1,
		source     => 'guide',
	);
	$rule{'review_after'} = $o{'review_after'} if exists $o{'review_after'};
	return \%rule;
}

my @rules = (
	# a valid rule whose example the matcher must pick
	money_rule(
		name     => 'valid_spend',
		words    => ['in the last year'],
		any      => ['in the last year'],
		question => 'how much did I spend on coffee in the last year',
	),
	# a valid rule whose own example no longer matches its pattern
	money_rule(
		name     => 'broken_example',
		words    => ['last week'],
		any      => ['last week'],
		question => 'how much did I pay on coffee last week',
	),
	# two rules that tie on the same example
	money_rule(
		name     => 'tie_a',
		words    => ['this year'],
		any      => ['this year'],
		question => 'how much did I spend on tea this year',
		expect   => { action => 'money', mode => 'spend', period => 'trailing_year', vendor => 'tea' },
	),
	money_rule(
		name     => 'tie_b',
		words    => ['this year'],
		any      => ['this year'],
		question => 'how much did I spend on tea this year',
		expect   => { action => 'money', mode => 'spend', period => 'trailing_year', vendor => 'tea' },
	),
	# an expired rule is reported, not run
	money_rule(
		name         => 'expired_spend',
		question     => 'how much did I spend on coffee in the last year',
		review_after => $now - 86400 * 1000,
	),
);

$db->query(
	"insert into settings (setting, app, value, device) values ('data_plan_rules', '__president', ?, 'all')",
	JSON::PP->new->canonical->encode(\@rules),
);
$db->query(
	"insert into settings (setting, app, value, device) values ('sentinel', 'test', 'unchanged', 'all')",
);

# A turn that the rule should have answered, but went to the model.
$db->query(
	'insert into guide_turn (uuid, timestamp, question, path, model, outcome, action_ok) values (?, ?, ?, ?, ?, ?, ?)',
	'turn-miss', $now - 3600 * 1000,
	'how much did I spend on coffee in the last year', 'model', 'deepseek', '', '1',
);
# A failed turn close to the same example: correction evidence.
$db->query(
	'insert into guide_turn (uuid, timestamp, question, path, model, outcome, action_ok) values (?, ?, ?, ?, ?, ?, ?)',
	'turn-correct', $now - 1800 * 1000,
	'how much did I spend on coffee in the last year please', 'model', 'deepseek', 'failed', '0',
);
# A turn the deterministic path did answer: not a miss, and a rule hit.
$db->query(
	'insert into guide_turn (uuid, timestamp, question, path, model, outcome, action_ok) values (?, ?, ?, ?, ?, ?, ?)',
	'turn-data', $now - 900 * 1000,
	'how much did I spend on coffee in the last year', 'data', 'rule:valid_spend', 'ran', '1',
);

# --------------------------------------------------------------- run it
sub run_script {
	my (@args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return (($? >> 8), $stdout, $stderr);
}

my ($exit, $stdout, $stderr) = run_script('--db', $db_path, '--days', '7', '--json');
is($exit, 0, 'the audit exits 0 (findings are not failures)')
	or diag("stderr:\n$stderr\nstdout:\n$stdout");

my $report = eval { JSON::PP->new->decode($stdout) };
ok(ref $report eq 'HASH', 'the audit prints one JSON object')
	or diag("stdout:\n$stdout\nstderr:\n$stderr");
is($report->{'read_only'}, 1, 'the report says it was read-only');
is($report->{'days'}, 7, 'the report carries the window');
cmp_ok($report->{'turns_read'}, '>=', 3, 'the recent turn ledger rows were read');

my %rule = map { ($_->{'name'} // '') => $_ } @{ $report->{'rules'} || [] };
ok($rule{'valid_spend'}, 'the valid rule is reported');
is($rule{'valid_spend'}{'valid'}, 1, 'the valid rule still validates');
is($rule{'valid_spend'}{'hash_ok'}, 1, 'and its hash is not reported as drifted');
is($rule{'valid_spend'}{'hits'}, 1, 'a rule:<name> turn counts as a hit');
is($rule{'valid_spend'}{'misses'}, 2, 'the model-path matches count as misses');

my @findings = @{ $report->{'findings'} || [] };
sub findings_of {
	my ($type) = @_;
	return grep { ($_->{'type'} // '') eq $type } @findings;
}

# 1. the valid rule's example is clean: no example_mismatch for it
ok(!(grep { ($_->{'type'} // '') eq 'example_mismatch'
		&& ($_->{'rule'} // '') eq 'valid_spend' } @findings),
	'a valid rule with a matching example is clean');

# 2. the broken example is named with its rule and question
my ($broken) = findings_of('example_mismatch');
ok($broken, 'a broken example is reported as example_mismatch');
is($broken->{'rule'}, 'broken_example', 'the mismatch names the rule');
like($broken->{'question'} // '', qr/pay on coffee last week/,
	'the mismatch carries the question');

# 3. the two tying rules are one conflict
my ($conflict) = findings_of('conflict');
ok($conflict, 'two tying rules are reported as a conflict');
is_deeply([ sort @{ $conflict->{'rules'} || [] } ], [ 'tie_a', 'tie_b' ],
	'the conflict names both rules');

# 4. the expired rule is reported
my ($expired) = findings_of('expired');
ok($expired, 'an expired rule is reported');
is($expired->{'rule'}, 'expired_spend', 'the expired finding names the rule');

# 5. a rule-shaped question answered off the data path is a miss
my @mismatch = findings_of('rule_miss');
ok(@mismatch, 'a rule-shaped turn off the deterministic paths is a rule_miss');
ok((grep { ($_->{'rule'} // '') eq 'valid_spend'
		&& ($_->{'question'} // '') =~ /spend on coffee in the last year/
		&& ($_->{'path'} // '') eq 'model' } @mismatch),
	'the miss is the model-path turn that matches the rule');
ok(!(grep { ($_->{'path'} // '') eq 'data' } @mismatch),
	'a turn the data path answered is not a miss');

# 6. the failed, close turn is correction evidence
my @corrections = findings_of('correction_candidate');
ok(@corrections, 'a failed turn close to an example is a correction_candidate');
ok((grep { ($_->{'rule'} // '') eq 'valid_spend'
		&& ($_->{'outcome'} // '') eq 'failed' } @corrections),
	'the correction candidate names the rule and the outcome');

# --------------------------------------------------------------- read-only
my $after = Mojo::SQLite->new('sqlite:' . $db_path)->db;
my $sentinel = $after->query(
	"select value from settings where setting = 'sentinel'")->hash;
is($sentinel->{'value'}, 'unchanged', 'the audit wrote nothing to the database');

my $rules_after = $after->query(
	"select value from settings where setting = 'data_plan_rules'")->hash;
is($rules_after->{'value'}, JSON::PP->new->canonical->encode(\@rules),
	'the rule setting is untouched');

# --------------------------------------------------------------- setup errors
my ($missing_exit, undef, $missing_err) = run_script('--db', "$dir/no-such.db", '--json');
is($missing_exit, 2, 'a missing database is a setup error');
like($missing_err, qr/no database at/, 'and the error names the missing file');

my ($help_exit, $help_out) = run_script('--help');
is($help_exit, 0, '--help exits 0 without a database');
like($help_out, qr/data_plan_audit\.pl/, 'the help names the script');
like($help_out, qr/--days/, 'the help lists --days');
like($help_out, qr/query_only/, 'the help says the database is read-only');

done_testing();
