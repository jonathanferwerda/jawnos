#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Peasantry.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/ClaimMessages.pm lib/JawnOS/Domain/GuideCharacters.pm lib/JawnOS/Domain/Coding.pm docs/agent-teams.md docs/AGENTS-concurrency.md perl/help/topics_apps.pl
# suite: fresh-perl
# covers:    Peasantry S6 (board job 00000281, epic 00000276): the end-to-end
#            flow - a parked peasant with a character/model binding is
#            conscripted (drag/move), the leader gets the high-priority join
#            piggyback, the worker is assigned/acked and results, and returns to
#            the pool; a team-to-team move keeps the binding; and the character
#            resolver binds the Coding role. Docs cross-links are pinned.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";
chdir $root or die "cannot chdir to $root: $!";

require JawnOS::Domain::Loader;
require JawnOS::Domain::GuideCharacters;
require JawnOS::Domain::Peasantry;
require JawnOS::Domain::AgentTeams;
require JawnOS::Domain::ClaimMessages;
require JawnOS::Domain::Ai2;
require "$root/perl/crew.pl";

my %settings;
local *subs::setting_grabber = sub {
	my ($opt) = @_;
	return $settings{ $opt->{'setting'} };
};

# A tiny catalogue and reachable placements so the character resolver is
# deterministic in this process (the CLI/model tests live in t/2181/t/2183).
my $catalogue = [
	{ id => 'local', models => [
		{ value => 'local:fast', name => 'Fast Mini', caps => [ 'chat' ], paid => 0, trial => 0, bucket => 'free' },
		{ value => 'local:deep', name => 'Deep Reason Pro', caps => [ 'chat' ], paid => 1, trial => 0, bucket => 'premium' },
	] },
];
local *subs::ai_model_catalogue = sub { return $catalogue };
local *subs::ai_model_thinks = sub { return $_[0] =~ /deep/ ? 1 : 0 };
local *subs::ai_qualify_cached = sub { my ($role, $m) = @_; return $m =~ /deep/ ? { score => 5 } : { score => 2 } };
local *crew::resolve_model = sub { my ($m) = @_; return ($m, 'installed here'); };
local *crew::choose_model = sub { return ('role:fallback', 'role fallback'); };
local *crew::choice_context = sub { return {}; };
local *crew::model_viable = sub { return (1, 'ok'); };

my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");
$settings{'character_models'} = 'squirrelly=local:deep';

# ---- two teams ---------------------------------------------------------------
my ($team, $err) = subs::agent_team_create($common, leader => 'lead-e2e', root_job => '00000281');
ok(ref $team eq 'HASH' && !$err, 'team 1 created') or diag($err // '');
my $tid = $team->{'id'};

my ($team2, $err2) = subs::agent_team_create($common, leader => 'lead-2');
ok(ref $team2 eq 'HASH' && !$err2, 'team 2 created') or diag($err2 // '');
my $tid2 = $team2->{'id'};

# ---- park with a character/model binding ------------------------------------
my ($rec, $rerr) = subs::agent_peasant_register($common,
	agent => 'worker-e2e', character => 'squirrelly', thread => 'th-e2e', host => 'box', ttl => 120);
ok(ref $rec eq 'HASH' && !$rerr, 'worker parked') or diag($rerr // '');
is($rec->{'status'}, 'idle', 'worker parked idle');
is($rec->{'character'}, 'squirrelly', 'character recorded');
is($rec->{'model'}, 'local:deep', 'character override model resolved');
is($rec->{'model_source'}, 'override', 'model source is override');
ok(ref $rec->{'work_profile'} eq 'HASH' && $rec->{'work_profile'}{'reasoning'}, 'work profile stored on the pool record');

# ---- drag/conscript (peasantry -> team) carries the binding -----------------
my ($mv, $merr) = subs::agent_peasant_move($common, 'worker-e2e', $tid, from => 'owner');
ok(ref $mv eq 'HASH' && !$merr, 'move conscripts the worker') or diag($merr // '');
is($mv->{'peasant'}{'status'}, 'busy', 'worker is busy after conscription');
is($mv->{'peasant'}{'team_id'}, $tid, 'pool record bound to team 1');

my ($roster, $le) = subs::agent_team_load($common, $tid);
my $member = $roster->{'members'}{'worker-e2e'};
ok(ref $member eq 'HASH', 'worker is on the team roster');
is($member->{'character'}, 'squirrelly', 'member row carries the character');
is($member->{'model'}, 'local:deep', 'member row carries the resolved model');
is($member->{'model_source'}, 'override', 'member row carries the model source');
ok(ref $member->{'work_profile'} eq 'HASH' && $member->{'work_profile'}{'reasoning'}, 'member row carries the work profile');

# ---- the join note is a high piggyback to the leader ------------------------
my ($inbox, $ie) = subs::agent_team_receive($common, $tid, 'lead-e2e');
my ($join) = grep { ($_->{'type'} // '') eq 'join' } @{ $inbox || [] };
ok(ref $join eq 'HASH', 'the leader receives the join note');
is($join->{'priority'}, 'high', 'join note is high priority');
ok(subs::claim_message_is_piggyback($join), 'join note is a piggyback note');
ok(subs::claim_message_matches_agent($join, 'lead-e2e'), 'join note matches the leader');
like($join->{'text'} // '', qr/worker-e2e/, 'join note names the worker');

# ---- assign, await wake, ack, result, return to the pool -------------------
my ($assign, $ae) = subs::agent_team_send($common, $tid, 'lead-e2e', "team:$tid/worker-e2e",
	'do the slice', type => 'assign', correlation_id => 'e2e-corr-1');
ok(ref $assign eq 'HASH' && !$ae, 'leader assigns the worker') or diag($ae // '');
is($assign->{'correlation_id'}, 'e2e-corr-1', 'assignment carries the correlation id');

my ($awake, $we) = subs::agent_peasant_await($common, 'worker-e2e', wait => 0);
ok(ref $awake eq 'HASH' && !$we, 'await returns') or diag($we // '');
ok($awake->{'conscripted'}, 'await reports conscripted');
my ($asg) = grep { ($_->{'corr'} // '') eq 'e2e-corr-1' } @{ $awake->{'assignments'} || [] };
ok(ref $asg eq 'HASH', 'await carries the assigned correlation');
is($asg->{'state'}, 'queued', 'assignment is queued before the ack');

my ($ack, $ake) = subs::agent_team_send($common, $tid, 'worker-e2e', 'leader',
	'ack e2e-corr-1', type => 'ack', correlation_id => 'e2e-corr-1');
ok(ref $ack eq 'HASH' && !$ake, 'worker acks') or diag($ake // '');
($roster, $le) = subs::agent_team_load($common, $tid);
is($roster->{'assignments'}{'e2e-corr-1'}{'state'}, 'acked', 'assignment moves to acked');

my ($res, $rse) = subs::agent_team_send($common, $tid, 'worker-e2e', 'leader',
	'done', type => 'result', correlation_id => 'e2e-corr-1');
ok(ref $res eq 'HASH' && !$rse, 'worker posts the result') or diag($rse // '');
($roster, $le) = subs::agent_team_load($common, $tid);
is($roster->{'assignments'}{'e2e-corr-1'}{'state'}, 'replied', 'assignment is replied after the result');

# Goodbye before return: a live claim held by the worker is released by
# the return itself, before the worker is parked idle in the pool.
my $ret_claim = "$common/agent-claims/00000999.json";
subs::agent_team_write_json_atomic($ret_claim,
	{ id => '00000999', agent => 'worker-e2e', task => 'e2e-slice', updated => time() });
ok(-f $ret_claim, 'worker claim is on the board before the return');
my ($ret, $rte) = subs::agent_peasant_return($common, 'worker-e2e', team => $tid);
ok(ref $ret eq 'HASH' && !$rte, 'worker returns to the peasantry') or diag($rte // '');
is($ret->{'peasant'}{'status'}, 'idle', 'worker is idle in the pool again');
ok(!-f $ret_claim, 'the return releases the worker claim (goodbye before return)');
is_deeply([ map { $_->{'id'} } @{ $ret->{'claims_released'} || [] } ], [ '00000999' ],
	'the return reports the claim it released');
is($ret->{'peasant'}{'character'}, 'squirrelly', 'character survives the return');
is($ret->{'peasant'}{'model'}, 'local:deep', 'model binding survives the return');
($roster, $le) = subs::agent_team_load($common, $tid);
ok(!$roster->{'members'}{'worker-e2e'}, 'worker is off the team roster after the return');

# ---- team -> team reassignment keeps the character/model binding ------------
my ($mv2, $e2) = subs::agent_peasant_move($common, 'worker-e2e', $tid, from => 'owner');
ok(ref $mv2 eq 'HASH' && !$e2, 'worker conscripted again');
my ($mv3, $e3) = subs::agent_peasant_move($common, 'worker-e2e', $tid2, from => 'owner');
ok(ref $mv3 eq 'HASH' && !$e3, 'worker reassigned team-to-team') or diag($e3 // '');
my ($roster2, $l2) = subs::agent_team_load($common, $tid2);
is($roster2->{'members'}{'worker-e2e'}{'character'}, 'squirrelly', 'binding carried on reassignment');
is($roster2->{'members'}{'worker-e2e'}{'model'}, 'local:deep', 'model carried on reassignment');
is($roster2->{'members'}{'worker-e2e'}{'model_source'}, 'override', 'model source carried on reassignment');

# ---- the character resolver binds the Coding role ---------------------------
{
	$settings{'coding_assistant'} = 'house:default';
	$settings{'coding_assistant_character'} = 'squirrelly';
	local *subs::agent_peasant_resolve_model = sub {
		my ($char, %a) = @_;
		return { model => 'bound:model', reason => 'character binding', role => $a{'role'} };
	};
	my ($primary, $fallback) = subs::ai_role_models('coding_assistant');
	is($primary, 'bound:model', 'the Coding role uses the character-resolved model');
}

my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/coding_assistant_character/, 'the House Coding config reads the character binding');
like($coding, qr/agent_peasant_resolve_model\(\$house_char/, 'and resolves it through the character resolver');

# ---- docs cross-links and help ---------------------------------------------
my $doc = read_file("$root/docs/agent-teams.md");
like($doc, qr/Peasantry Slice 6/, 'docs/agent-teams.md records the e2e slice');
like($doc, qr/Peasantry Slice 2.*park and await|agent_peasant_await/s, 'docs/agent-teams.md records the await protocol');
my $conc = read_file("$root/docs/AGENTS-concurrency.md");
like($conc, qr/docs\/agent-teams\.md/, 'docs/AGENTS-concurrency.md links to the teams single home');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Peasantry.*idle|idle-worker commons|parked/i, 'the help topic describes the peasantry pool');

done_testing();
