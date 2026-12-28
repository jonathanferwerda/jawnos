# tests-for: lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/AgentTeamsAssign.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/intelligence/claim_board.html.ep public/js/manager/ide_agent.js perl/help/topics_apps.pl docs/agent-teams.md
# covers:    Peasantry S15 (board job 00000378, roadmap 00000373): from the Teams
#            board a leader assigns an existing open job to a member with a
#            correlation id, and Ack / Result move the assignment through
#            queued -> acked -> replied for the same correlation id.
#
# suite: fresh-perl
# The assignment helpers take the shared board lock; run in a clean interpreter.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";

my $JSON = JSON::PP->new->utf8->canonical;
my $common = tempdir(CLEANUP => 1);
my $base = "$common/agent-claims";
make_path("$base/jobs");

sub write_json {
	my ($path, $data) = @_;
	open(my $fh, '>:raw', $path) or die "cannot write $path: $!";
	print $fh $JSON->encode($data);
	close $fh;
	return $path;
}

write_json("$base/jobs/00000400.json", { id => '00000400', title => 'a ready slice', status => 'open', parent_id => '00000373', labels => [ 'slice' ] });
write_json("$base/jobs/00000401.json", { id => '00000401', title => 'already done', status => 'done', parent_id => '00000373', labels => [ 'slice' ] });

my ($team, $terr) = subs::agent_team_create($common, id => 'web1', leader => 'lead-assign', root_job => '00000373');
ok(ref $team eq 'HASH' && !$terr, 'team web1 created') or diag($terr // '');
subs::agent_team_add_member($common, 'web1', 'worker-a', role => 'worker');
subs::agent_team_add_member($common, 'web1', 'worker-b', role => 'worker');

sub roster {
	my ($r, $e) = subs::agent_team_load($common, 'web1');
	die "load failed: $e" if $e || !$r;
	return $r;
}

# ---- assign an open job to a member -----------------------------------------
my ($ans, $err) = subs::agent_team_assign_job($common, 'web1',
	from => 'lead-assign', worker => 'worker-a', job => '00000400', text => 'do the slice');
ok(ref $ans eq 'HASH' && !$err, 'assign job ok') or diag($err // '');
is($ans->{'ok'}, 1, 'assign answer is ok');
is($ans->{'worker'}, 'worker-a', 'assign answer names the worker');
is($ans->{'job'}, '00000400', 'assign answer names the job');
my $corr = $ans->{'corr'} // $ans->{'correlation_id'} // '';
ok(length $corr, 'assign answer carries a correlation id');

my $r = roster();
my $as = $r->{'assignments'}{$corr};
ok(ref $as eq 'HASH', 'assignment recorded on the roster');
is($as->{'state'}, 'queued', 'assignment starts queued');
is($as->{'worker'}, 'worker-a', 'assignment names worker-a');
cmp_ok($as->{'lease_until'}, '>', time(), 'assignment carries a lease in the future');

my ($in_a) = subs::agent_team_receive($common, 'web1', 'worker-a');
my @assign_mail = grep { ($_->{'correlation_id'} // '') eq $corr } @{ $in_a || [] };
is(scalar(@assign_mail), 1, 'worker-a got one assign message for the correlation');
if (@assign_mail) {
	is($assign_mail[0]->{'type'}, 'assign', 'the message is an assign');
	ok(subs::claim_message_is_piggyback($assign_mail[0]), 'the assign is high/piggyback');
	like($assign_mail[0]->{'text'} // '', qr/00000400/, 'the assign text names the job');
}

# ---- refusals leave the roster unchanged ------------------------------------
my $before = scalar(keys %{ roster()->{'assignments'} });
my ($bad1, $e1) = subs::agent_team_assign_job($common, 'web1', from => 'lead-assign', worker => 'nobody', job => '00000400', text => 'x');
ok(!$bad1 && $e1, 'assign to a non-member is refused');
my ($bad2, $e2) = subs::agent_team_assign_job($common, 'web1', from => 'lead-assign', worker => 'worker-a', job => '00000401', text => 'x');
ok(!$bad2 && $e2, 'assign of a done job is refused');
like($e2 // '', qr/done|closed/, 'the done-job refusal says why');
my ($bad3, $e3) = subs::agent_team_assign_job($common, 'web1', from => 'lead-assign', worker => 'worker-a', job => '00000499', text => 'x');
ok(!$bad3 && $e3, 'assign of a missing job is refused');
my ($bad4, $e4) = subs::agent_team_assign_job($common, 'no-such-team', from => 'lead-assign', worker => 'worker-a', job => '00000400', text => 'x');
ok(!$bad4 && $e4, 'assign to an unknown team is refused');
is(scalar(keys %{ roster()->{'assignments'} }), $before, 'refusals left the assignment count unchanged');

# ---- ack then result ---------------------------------------------------------
my ($ack, $aerr) = subs::agent_team_assignment_update($common, 'web1',
	from => 'worker-a', corr => $corr, action => 'ack', text => 'on it');
ok(ref $ack eq 'HASH' && !$aerr, 'ack ok') or diag($aerr // '');
is($ack->{'state'}, 'acked', 'ack answer reports acked');
is(roster()->{'assignments'}{$corr}{'state'}, 'acked', 'roster assignment moved to acked');

my ($res, $rerr) = subs::agent_team_assignment_update($common, 'web1',
	from => 'worker-a', corr => $corr, action => 'result', text => 'finished it');
ok(ref $res eq 'HASH' && !$rerr, 'result ok') or diag($rerr // '');
is($res->{'state'}, 'replied', 'result answer reports replied');
is(roster()->{'assignments'}{$corr}{'state'}, 'replied', 'roster assignment moved to replied');

my ($in_l) = subs::agent_team_receive($common, 'web1', 'lead-assign');
my @res_mail = grep { ($_->{'correlation_id'} // '') eq $corr && ($_->{'type'} // '') eq 'result' } @{ $in_l || [] };
is(scalar(@res_mail), 1, 'the leader received one result for the correlation');
like($res_mail[0]->{'text'} // '', qr/finished it/, 'the result carries the text') if @res_mail;

# ---- update refusals ---------------------------------------------------------
my ($ubad, $uerr) = subs::agent_team_assignment_update($common, 'web1',
	from => 'worker-b', corr => $corr, action => 'ack', text => 'not mine');
ok(!$ubad && $uerr, 'a different worker cannot update another worker assignment');
my ($ubad2, $uerr2) = subs::agent_team_assignment_update($common, 'web1',
	from => 'worker-a', corr => 'no-such-corr', action => 'ack', text => 'x');
ok(!$ubad2 && $uerr2, 'an unknown correlation is refused');

# ---- wiring and board controls ----------------------------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::AgentTeamsAssign.*agent_team_assign_job|agent_team_assign_job.*JawnOS::Domain::AgentTeamsAssign/s,
	'Loader maps agent_team_assign_job to AgentTeamsAssign.pm');
like($loader, qr/JawnOS::Domain::AgentTeamsAssign.*agent_team_assignment_update|agent_team_assignment_update.*JawnOS::Domain::AgentTeamsAssign/s,
	'Loader maps agent_team_assignment_update to AgentTeamsAssign.pm');
my $assign_mod = read_file("$root/lib/JawnOS/Domain/AgentTeamsAssign.pm");
like($assign_mod, qr/sub agent_team_assign_job\b/, 'AgentTeamsAssign.pm defines agent_team_assign_job');
like($assign_mod, qr/sub agent_team_assignment_update\b/, 'AgentTeamsAssign.pm defines agent_team_assignment_update');
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr/\[\s*92035\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/team\/assign_job'\s*,\s*'action_92035'\s*\]/,
	'assign route is 92035 POST /manager/intelligence/claims/team/assign_job');
like($routes, qr/\[\s*92036\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/team\/assignment'\s*,\s*'action_92036'\s*\]/,
	'assignment route is 92036 POST /manager/intelligence/claims/team/assignment');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/sub\s+action_92035\b/, 'the controller defines the assign job action');
like($controller, qr/sub\s+action_92036\b/, 'the controller defines the assignment update action');
like($controller, qr/agent_team_assign_job/, 'the assign action calls agent_team_assign_job');
like($controller, qr/agent_team_assignment_update/, 'the assignment action calls agent_team_assignment_update');
my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
like($board, qr/data-claim-action="team-assign"/, 'a team card has an Assign job form');
like($board, qr/class="claim_team_ack"/, 'an assignment row has an Ack control');
like($board, qr/class="claim_team_result"/, 'an assignment row has a Result control');
my $js = read_file("$root/public/js/manager/ide_agent.js");
like($js, qr/\/manager\/intelligence\/claims\/team\/assign_job/, 'the JS posts to the assign job route');
like($js, qr/\/manager\/intelligence\/claims\/team\/assignment/, 'the JS posts to the assignment route');
like($js, qr/claim_team_ack/, 'the JS binds the Ack control');
like($js, qr/claim_team_result/, 'the JS binds the Result control');

# The Teams board polls and swaps #ide_claims HTML every few seconds. The
# assign form lives in the team detail, outside .claim_team_controls, so its
# submit needs the shared delegated handler to match it; and a focused field
# (assign job/note, worker select, concurrency, add-team/worker) must survive
# the swap with its value, focus and caret intact.
like($js, qr/on\('submit', '#ide_claims \.claim_team_controls form, #ide_claims \.claim_team_assign_form'/, 'the team assign form submits through the shared delegated handler');
like($js, qr/function ideFieldSelector\b/, 'the poll can re-find a focused form control by a stable selector after the HTML swap');
like($js, qr/var activeDraft = null;/, 'the refresh captures the focused form field before replacing the pane HTML');
like($js, qr/ideFieldSelector\(el\).*?target\.html\(response\.html\)/s, 'the focused field is keyed before the poll swaps the pane HTML');
like($js, qr/activeDraft\.selector.*?draftEl\.focus\(\)/s, 'the captured field value, focus and caret are restored after the swap');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Assign job/, 'the help topic names the Assign job control');
like($help, qr/assignment row has Ack and Result/, 'the help topic describes Ack and Result');
my $docs = read_file("$root/docs/agent-teams.md");
like($docs, qr/agent_team_assign_job/, 'docs/agent-teams.md records agent_team_assign_job');

done_testing();
