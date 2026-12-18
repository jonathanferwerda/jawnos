# tests-for: scripts/guide_completion_audit.pl
# covers:    the read-only completion audit over guide_turn. A throwaway store
#           holds a clean run, a six-action cap, a success followed by failed
#           retries, a staged write re-staged on its confirmation, a clean
#           confirmation, and a staged write for an app whose remembered rule
#           waives confirmation. It also holds a write that answered ok but
#           failed its read-back (claimed_unverified, with the miss sentence)
#           and an unverified step followed by a verified proof, which is clean. The script is driven as a process (--db,
#           --days 1, --json) and the JSON findings/flags are asserted; the
#           clean runs and the clean confirmation are not flagged, --strict
#           exits 1 on findings, --conversation narrows the read, --device
#           filters to one device, --since drops earlier turns, and --help
#           exits 0 without a database.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json);

eval { require DBI; require DBD::SQLite; 1 }
	or plan skip_all => 'DBI/DBD::SQLite is not installed';

my $root = "$FindBin::Bin/..";
my $script = "$root/scripts/guide_completion_audit.pl";
plan skip_all => "no completion audit at $script" unless -f $script;

# --------------------------------------------------------------- the store
my $dir = tempdir('guide-completion-audit-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $db_path = "$dir/guide.db";
my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '',
	{ RaiseError => 1, PrintError => 0 });

$dbh->do(q{
	create table guide_turn (
		uuid text, timestamp text, conversation text, question text, answer text,
		action text, action_args text, action_ok text, action_app text,
		outcome text, path text, device text, verify_miss text
	)
});
$dbh->do(q{
	create table settings (
		setting text, value text, timestamp text, id integer primary key autoincrement,
		app text, server_time text, device text
	)
});

my $now_ms = int(time() * 1000);
my $base = $now_ms - 3600 * 1000;
my $n = 0;
my $at = sub { $n++; return $base + $n * 1000 };
# A millisecond bound between the cap rows and the later runs.
my $since_ms = $base + 8500;

my @columns = qw(timestamp conversation question answer action action_args action_ok action_app outcome path device verify_miss);
my $insert = sub {
	my (%row) = @_;
	$row{'device'} = 'laptop' unless defined $row{'device'};
	$dbh->do(
		'insert into guide_turn (' . join(',', @columns) . ') values (' . join(',', ('?') x @columns) . ')',
		undef, @row{@columns});
};

my $app_args = '{"app":"music","do":"pause","params":"[structured]"}';
my $timer_args = '{"app":"timer","do":"start","params":"[structured]"}';

# 1. a clean run: one write that ran, then the terminal answer
$insert->(timestamp => $at->(), conversation => 'clean', question => 'show my volume',
	action => 'volume', action_args => '{"delta":"10"}', action_ok => '1',
	outcome => 'ran', path => 'funnel');
$insert->(timestamp => $at->(), conversation => 'clean', question => 'show my volume',
	answer => 'The volume is 10.', action => 'done', action_ok => '1', outcome => 'ran');

# 2. the cap: six failed volume steps, no terminal answer (on the phone)
for (1 .. 6) {
	$insert->(timestamp => $at->(), conversation => 'cap', question => 'turn it up',
		action => 'volume', action_args => '{"delta":"+10"}', action_ok => '0',
		outcome => 'failed', path => 'model', device => 'phone');
}

# 3. a success, then two failed retries of the same shape, no terminal answer
$insert->(timestamp => $at->(), conversation => 'last', question => 'set volume higher',
	action => 'volume', action_args => '{"delta":"10"}', action_ok => '1', outcome => 'ran');
$insert->(timestamp => $at->(), conversation => 'last', question => 'set volume higher',
	action => 'volume', action_args => '{"delta":"+10"}', action_ok => '0', outcome => 'failed');
$insert->(timestamp => $at->(), conversation => 'last', question => 'set volume higher',
	action => 'volume', action_args => '{"delta":"+10"}', action_ok => '0', outcome => 'failed');

# 4. a staged write re-staged on its own confirmation: staged, the reply to
#    "yes", then the same app/do staged again with no ran/verified row between
$insert->(timestamp => $at->(), conversation => 'loop', question => 'pause music',
	action => 'app', action_args => $app_args, action_ok => '1',
	action_app => 'music', outcome => 'staged');
$insert->(timestamp => $at->(), conversation => 'loop', question => 'yes go ahead',
	answer => 'Okay.', action => 'say', action_ok => '1', outcome => 'ran');
$insert->(timestamp => $at->(), conversation => 'loop', question => 'yes go ahead',
	action => 'app', action_args => $app_args, action_ok => '1',
	action_app => 'music', outcome => 'staged');

# 5. a clean confirmation: staged, then the same write verified
$insert->(timestamp => $at->(), conversation => 'confirm', question => 'start the timer',
	action => 'app', action_args => $timer_args, action_ok => '1',
	action_app => 'timer', outcome => 'staged');
$insert->(timestamp => $at->(), conversation => 'confirm', question => 'yes',
	action => 'app', action_args => $timer_args, action_ok => '1',
	action_app => 'timer', outcome => 'verified', path => 'confirm');

# 5b. an orphan action followed by a verified completion: the loop stops with
#     the observation, so no say/done turn is needed and the run is clean.
$insert->(timestamp => $at->(), conversation => 'resume', question => 'pause music',
	action => 'app', action_args => $app_args, action_ok => '',
	action_app => 'music', outcome => '');
$insert->(timestamp => $at->(), conversation => 'resume', question => 'pause music',
	action => 'app', action_args => $app_args, action_ok => '1',
	action_app => 'music', outcome => 'verified', path => 'model');

# 6. a staged write for an app whose rule already says not to confirm
$insert->(timestamp => $at->(), conversation => 'waived', question => 'pause the music',
	action => 'app', action_args => $app_args, action_ok => '1',
	action_app => 'music', outcome => 'staged');

# 7. a write that answered ok but whose read-back disagreed: the app accepted
#    the command and its state still says otherwise. One occurrence is enough.
$insert->(timestamp => $at->(), conversation => 'claim', question => 'resume music',
	action => 'app', action_args => $app_args, action_ok => '1',
	action_app => 'music', outcome => 'unverified', verify_miss => 'the player did not resume');

# 8. an unverified step followed by a verified proof in the same run: the
#    person got the truth, so it is not a claim finding.
$insert->(timestamp => $at->(), conversation => 'claim-ok', question => 'resume music',
	action => 'app', action_args => $app_args, action_ok => '1',
	action_app => 'music', outcome => 'unverified');
$insert->(timestamp => $at->(), conversation => 'claim-ok', question => 'resume music',
	action => 'app', action_args => $app_args, action_ok => '1',
	action_app => 'music', outcome => 'verified');

# The rule names the app only in its words (the older shape), so the audit has
# to infer that "music" is the app it scopes to.
$dbh->do('insert into settings (setting, value, app, device) values (?, ?, ?, ?)',
	undef, 'guide_rules',
	'[{"match":["music"],"rule":"music plays without asking for confirmation","app":""}]',
	'__president', 'all');
$dbh->disconnect;

# --------------------------------------------------------------- run it
sub run_script {
	my (@args) = @_;
	my $err_path = "$dir/stderr.txt";
	unlink $err_path;
	my $pid = open(my $fh, '-|');
	die "cannot run the audit: $!" unless defined $pid;
	if (!$pid) {
		open(STDERR, '>', $err_path) or die "cannot redirect stderr: $!";
		exec($^X, $script, @args) or die "cannot exec the audit: $!";
	}
	local $/;
	my $out = <$fh> || '';
	close $fh;
	my $code = $? >> 8;
	my $err = '';
	if (-e $err_path) {
		open(my $efh, '<', $err_path);
		if ($efh) {
			local $/;
			$err = <$efh> // '';
			close $efh;
		}
	}
	return ($out, $code, $err);
}

my ($json_text, $code) = run_script('--db', $db_path, '--days', '1', '--json');
is($code, 0, 'the audit exits 0 without --strict');
my $report = eval { decode_json($json_text) };
ok(ref $report eq 'HASH', 'the audit prints one JSON object') or BAIL_OUT($json_text);

is($report->{'days'}, 1, 'the report carries the window');
is($report->{'total'}, 22, 'every seeded row is in the window');
is($report->{'runs'}, 12, 'the rows group into twelve runs');
is(ref $report->{'findings'}, 'ARRAY', 'findings is an array');
is(ref $report->{'summary'}, 'HASH', 'summary is an object');

my @findings = @{ $report->{'findings'} };
my $finding_with = sub {
	my ($conversation, $flag) = @_;
	foreach my $finding ( @findings ) {
		next unless ($finding->{'conversation'} // '') eq $conversation;
		next unless grep { $_ eq $flag } @{ $finding->{'flags'} || [] };
		return $finding;
	}
	return undef;
};

my $cap = $finding_with->('cap', 'cap');
ok($cap, 'the six-action run is flagged as a cap');
ok($finding_with->('cap', 'repeat_failed'), 'the same failed action shape is flagged');
ok($finding_with->('cap', 'no_terminal'), 'the cap run has no terminal answer');
is(scalar @{ $cap->{'actions'} }, 6, 'the cap finding lists its six actions');
is($cap->{'actions'}[0]{'action'}, 'volume', 'the action is named');
is($cap->{'actions'}[0]{'ok'}, 0, 'the failed action is marked not ok');
ok(!defined $cap->{'terminal'}, 'the cap finding has no terminal answer');

my $last = $finding_with->('last', 'retry_after_success');
ok($last, 'a success followed by failed retries is flagged');
like($last->{'last_success'} // '', qr/^volume/, 'the last success is shown');
ok(!defined $last->{'terminal'}, 'the failed retry has no terminal answer');

ok($finding_with->('loop', 'staged_loop'), 'a staged write re-staged on its confirmation is a loop');
ok($finding_with->('waived', 'waived_but_staged'),
	'a staged write for an app with a no-confirmation rule is flagged');
ok($finding_with->('claim', 'claimed_unverified'),
	'a write that answered ok but failed its read-back is flagged');
my $claim = $finding_with->('claim', 'claimed_unverified');
is($claim->{'verify_miss'}, 'the player did not resume',
	'and the finding names the state the read-back missed on');

ok(!(grep { ($_->{'conversation'} // '') eq 'clean' } @findings),
	'the clean run is not flagged');
ok(!(grep { ($_->{'conversation'} // '') eq 'confirm' } @findings),
	'the clean confirmation is not flagged');
ok(!(grep { ($_->{'conversation'} // '') eq 'resume' } @findings),
	'an orphan step followed by a verified completion is not flagged');
ok(!(grep { ($_->{'conversation'} // '') eq 'claim-ok' } @findings),
	'an unverified step followed by a verified proof is not flagged');

cmp_ok($report->{'summary'}{'cap'}, '>=', 1, 'the summary counts the cap');
cmp_ok($report->{'summary'}{'repeat_failed'}, '>=', 1, 'the summary counts repeated failures');
cmp_ok($report->{'summary'}{'retry_after_success'}, '>=', 1, 'the summary counts the failed retry');
cmp_ok($report->{'summary'}{'staged_loop'}, '>=', 1, 'the summary counts the staged loop');
cmp_ok($report->{'summary'}{'no_terminal'}, '>=', 1, 'the summary counts runs with no terminal');
cmp_ok($report->{'summary'}{'waived_but_staged'}, '>=', 1, 'the summary counts waived-but-staged');
cmp_ok($report->{'summary'}{'claimed_unverified'}, '>=', 1, 'the summary counts the unproven claim');
unlike($json_text, qr/\bparams\b/, 'action_args and their nested params never reach the report');

# --------------------------------------------------------------- options
my ($strict_text, $strict_code) = run_script('--db', $db_path, '--days', '1', '--json', '--strict');
is($strict_code, 1, '--strict exits 1 when there is a finding');
ok(ref decode_json($strict_text) eq 'HASH', '--strict still prints the report');

my ($one_text, $one_code) = run_script('--db', $db_path, '--days', '1', '--json',
	'--conversation', 'cap');
is($one_code, 0, 'the conversation filter exits 0');
my $one = decode_json($one_text);
is($one->{'total'}, 6, 'the conversation filter reads only that conversation');
is($one->{'runs'}, 1, 'and it is one run');

# --------------------------------------------------------------- device
my ($phone_text, $phone_code) = run_script('--db', $db_path, '--days', '1', '--json',
	'--device', 'phone');
is($phone_code, 0, 'the device filter exits 0');
my $phone = decode_json($phone_text);
is($phone->{'device'}, 'phone', 'the report carries the device filter');
is($phone->{'total'}, 6, 'the device filter reads only that device');
is($phone->{'runs'}, 1, 'and those rows are one run');
my $phone_cap;
foreach my $finding ( @{ $phone->{'findings'} } ) {
	next unless ($finding->{'conversation'} // '') eq 'cap';
	next unless grep { $_ eq 'cap' } @{ $finding->{'flags'} || [] };
	$phone_cap = $finding;
}
ok($phone_cap, 'the phone run still shows the cap finding');

# --------------------------------------------------------------- since
like("$since_ms", qr/^\d{13}$/, 'the since bound is a 13-digit millisecond stamp');
my ($since_text, $since_code) = run_script('--db', $db_path, '--json', '--since', $since_ms);
is($since_code, 0, 'the since filter exits 0');
my $since_report = decode_json($since_text);
is($since_report->{'since'}, $since_ms, 'the report carries the since bound');
is($since_report->{'total'}, 14, 'the since filter drops the early rows');
my %since_conversations = map { ($_->{'conversation'} // '') => 1 } @{ $since_report->{'findings'} };
ok(!exists $since_conversations{'clean'}, 'the clean run before the bound is excluded');
ok(!exists $since_conversations{'cap'}, 'the cap run before the bound is excluded');
ok(exists $since_conversations{'last'}, 'a run after the bound is read');

my ($bad_days_out, $bad_days_code, $bad_days_err) = run_script('--db', $db_path, '--days', 'lots');
is($bad_days_code, 2, 'a bad --days value exits 2');
like($bad_days_err, qr/needs a whole number/, 'and says it needs a whole number');

my ($bad_since_out, $bad_since_code, $bad_since_err) = run_script('--db', $db_path, '--since', 'whenever');
is($bad_since_code, 2, 'a bad --since value exits 2');
like($bad_since_err, qr/cannot read --since/, 'and names the unreadable value');

my ($help, $help_code) = run_script('--help');
is($help_code, 0, '--help exits 0 without a database');
like($help, qr/guide_completion_audit\.pl/, 'the help names the script');
like($help, qr/--strict/, 'the help lists --strict');
like($help, qr/--json/, 'the help lists --json');
like($help, qr/--since/, 'the help lists --since');
like($help, qr/--device/, 'the help lists --device');
like($help, qr/epoch milliseconds/, 'the help explains the --since forms');

done_testing();
