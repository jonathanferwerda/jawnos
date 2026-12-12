# tests-for: scripts/guide_audit.pl
# covers:    The read-only audit's memory category. guide_audit_report() counts a
#           bare pronoun/ellipsis question ("it", "do that again", "the one")
#           whose outcome failed/ignored/unverified/is missing, and every
#           explicit recall phrase ("earlier", "remember", ...), recording whether
#           each recall succeeded. An ordinary question and a bare pronoun that
#           succeeded are not counted. The text report and --json both carry the
#           memory block, and --help names it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use Time::Local qw(timegm);

my $root = "$FindBin::Bin/..";
require "$root/scripts/guide_audit.pl";

# --------------------------------------------------------------- the predicates
is(_guide_audit_bare_pronoun('it'), 1, 'a lone pronoun is bare');
is(_guide_audit_bare_pronoun('turn it up'), 1, 'a pronoun with a control verb and filler is bare');
is(_guide_audit_bare_pronoun('do that again'), 1, 'a control verb with a pronoun is bare');
is(_guide_audit_bare_pronoun('the one'), 1, '"the one" is a bare ellipsis');
is(_guide_audit_bare_pronoun('what is it'), 0, 'an ordinary question that happens to contain a pronoun is not bare');
is(_guide_audit_bare_pronoun('how do I play music?'), 0, 'a question with a real subject is not bare');
is(_guide_audit_bare_pronoun(''), 0, 'an empty question is not bare');

is(_guide_audit_recall_phrase('what did I say about cigarettes earlier'), 1,
	'an explicit recall phrase is recognised');
is(_guide_audit_recall_phrase('remember the money I spent'), 1, 'a remember phrase is recall');
is(_guide_audit_recall_phrase('the one from yesterday'), 1, 'a period-named ellipsis is recall');
is(_guide_audit_recall_phrase('I mentioned last week'), 1, 'a past mention with a period is recall');
is(_guide_audit_recall_phrase('how do I play music?'), 0, 'an ordinary question is not recall');

# --------------------------------------------------------------- fixtures
my $now = 2_000_000_000_000;
my $at = sub { return $now - $_[0] * 1000 };

my @rows = (
	{   # 1 - a bare pronoun that failed
		timestamp => $at->(1), surface => 'act', path => 'model',
		topic => 'music', question => 'it', action => 'app', action_ok => '0',
		outcome => 'failed',
	},
	{   # 2 - an explicit recall that succeeded
		timestamp => $at->(2), surface => 'ask', path => 'fast',
		topic => 'money', question => 'what did I say about cigarettes earlier',
		action_ok => '1', outcome => 'verified',
	},
	{   # 3 - an ordinary question with a failure: it is not a memory miss
		timestamp => $at->(3), surface => 'ask', path => 'fast',
		topic => 'music', question => 'how do I play music?', outcome => 'failed',
	},
	{   # 4 - a bare pronoun with a control verb that succeeded: not a miss
		timestamp => $at->(4), surface => 'act', path => 'funnel',
		topic => 'music', question => 'turn it up', action_ok => '1',
		outcome => 'verified',
	},
	{   # 5 - a bare pronoun with a control verb that was ignored
		timestamp => $at->(5), surface => 'act', path => 'model',
		topic => 'music', question => 'do that again', outcome => 'ignored',
	},
	{   # 6 - a bare ellipsis with a missing outcome
		timestamp => $at->(6), surface => 'act', path => 'model',
		topic => 'music', question => 'the one',
	},
	{   # 7 - an explicit recall that failed
		timestamp => $at->(7), surface => 'ask', path => 'model',
		topic => 'money', question => 'remember what I spent on cigarettes',
		outcome => 'failed',
	},
	{   # 8 - a prose turn the house replayed as the pending choice
		timestamp => $at->(8), surface => 'act', path => 'model',
		topic => 'music', question => 'the second one is the club',
		rescue => 'choice', outcome => 'verified',
	},
);

my $report = guide_audit_report(\@rows, $now, days => 7, limit => 10, zone => 'America/New_York');
my $memory = $report->{'memory'};
ok($memory, 'the report carries a memory block');

# --------------------------------------------------------------- bare pronouns
my $pronoun = $memory->{'pronoun_ellipsis'};
is($pronoun->{'total'}, 3, 'three bare-pronoun turns missed');
is($pronoun->{'failed'}, 1, 'one was an outright failure');
is($pronoun->{'ignored'}, 1, 'one was ignored');
is($pronoun->{'unverified'}, 0, 'none was unverified');
is($pronoun->{'missing'}, 1, 'one had no outcome at all');
is(scalar @{ $pronoun->{'items'} }, 3, 'every pronoun miss is listed');
is($pronoun->{'items'}[0]{'question'}, 'it', 'the newest pronoun miss leads');
is($pronoun->{'items'}[1]{'question'}, 'do that again', 'the control-verb miss is listed');
is($pronoun->{'items'}[2]{'question'}, 'the one', 'and the bare ellipsis');
my @pronoun_questions = map { $_->{'question'} } @{ $pronoun->{'items'} };
ok(!(grep { $_ eq 'how do I play music?' } @pronoun_questions),
	'an ordinary question is not a pronoun miss');
ok(!(grep { $_ eq 'turn it up' } @pronoun_questions),
	'a bare pronoun that succeeded is not a miss');

# --------------------------------------------------------------- recall
my $recall = $memory->{'recall'};
is($recall->{'total'}, 2, 'two turns used explicit recall');
is($recall->{'success'}, 1, 'one recall succeeded');
is($recall->{'failed'}, 1, 'one recall missed');
is(scalar @{ $recall->{'items'} }, 2, 'both recall turns are listed');
my %recall = map { ($_->{'question'} // '') => $_ } @{ $recall->{'items'} };
is($recall{'what did I say about cigarettes earlier'}{'succeeded'}, 1,
	'the successful recall is marked as a success');
is($recall{'remember what I spent on cigarettes'}{'succeeded'}, 0,
	'the failed recall is marked as a miss');

# --------------------------------------------------------------- choice rescue
my $rescue = $memory->{'choice_rescue'};
ok($rescue, 'the report carries a choice-rescue block');
is($rescue->{'total'}, 1, 'one turn was a choice rescue');
is($rescue->{'by_reason'}{'choice'}, 1, 'counted under the choice reason');
is($rescue->{'rate'}, 13, 'the rescue rate is a share of all eight turns');
my $trend = $rescue->{'trend'};
ok(ref $trend eq 'ARRAY', 'the report carries a rescue trend');
is(scalar @$trend, 8, 'with a bucket for each house day the window touches');
is($trend->[-1]{'turns'}, 8, 'the newest bucket counts the turns');
is($trend->[-1]{'rescues'}, 1, 'and the rescue');
is($trend->[-1]{'rate'}, 13, 'with its rate');
is($trend->[0]{'label'}, 'May 10', 'the oldest label is on the house clock');
is($trend->[-1]{'label'}, 'May 17', 'and so is the newest');
is($trend->[0]{'turns'}, 0, 'the partial first day has no rows');

# A spring-forward day is still one bucket, and the next local day follows it.
my $dst_now = timegm(30, 30, 4, 9, 2, 126) * 1000; # 2026-03-09 04:30 UTC
my $dst = _guide_audit_rescue_trend([], $dst_now - 2 * 86_400_000, $dst_now, 2, 'America/New_York');
is(scalar @$dst, 4, 'the trend covers each local day across a DST change');
is($dst->[2]{'label'}, 'Mar 08', 'the spring-forward day is a bucket');
is($dst->[3]{'label'}, 'Mar 09', 'and the next local day follows it');

# --------------------------------------------------------------- the text report
my $text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$text) or die "capture stdout: $!";
	guide_audit_print($report);
}
like($text, qr/== MEMORY \/ RECALL/, 'the text report has a memory section');
like($text, qr/bare pronoun misses: 3 \(failed 1, ignored 1, unverified 0, missing 1\)/,
	'the pronoun counts are printed');
like($text, qr/explicit recall: 2 turn\(s\), succeeded 1, missed 1/,
	'the recall counts are printed');
like($text, qr/\[pronoun\] .*the one/, 'a pronoun miss is listed in words');
like($text, qr/\[recall\] .*remember what I spent/, 'a recall turn is listed in words');
like($text, qr/choice rescue: 1 turn\(s\), 13% \(choice 1\)/,
	'the text report prints the choice-rescue line');
like($text, qr/choice rescue trend:/, 'the text report prints the trend');

# --------------------------------------------------------------- the JSON shape
my $decoded = decode_json(encode_json($report));
is(ref $decoded->{'memory'}, 'HASH', '--json carries the memory block');
is($decoded->{'memory'}{'pronoun_ellipsis'}{'total'}, 3,
	'the pronoun total survives the JSON round trip');
is($decoded->{'memory'}{'recall'}{'success'}, 1,
	'the recall success count survives the JSON round trip');
is($decoded->{'memory'}{'choice_rescue'}{'total'}, 1,
	'--json carries the rescue total');
is($decoded->{'memory'}{'choice_rescue'}{'by_reason'}{'choice'}, 1,
	'and the rescue reason');
is($decoded->{'memory'}{'choice_rescue'}{'trend'}[-1]{'rescues'}, 1,
	'--json carries the trend');

# --------------------------------------------------------------- --help
my $help = '';
{
	open(my $fh, '-|', $^X, "$root/scripts/guide_audit.pl", '--help')
		or die "cannot run --help: $!";
	local $/;
	$help = <$fh> || '';
	close $fh;
}
is($?, 0, '--help exits 0');
like($help, qr/memory\/recall check/, 'the help names the memory check');

done_testing();
