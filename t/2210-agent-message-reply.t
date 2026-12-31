#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/ClaimMessages.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/Coding.pm scripts/agent_claim.pl scripts/agent_teams.pl docs/AGENTS-concurrency.md docs/agent-teams.md
# covers:    agent message replies, reply-all, the ack/affirm/dismiss reply status,
#            cross-team sends, the team note default and the realtime push frame:
#            reply status normalisation, reply-all participants, thread roots,
#            agent-family recipient matching, team note default + unknown-type
#            refusal, assignment status transitions (affirm/dismiss terminal),
#            cross-team mailbox routing, permissive plain-message wake, and the
#            websocket push on a real UNIX socket.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(write_file);
use File::Temp qw(tempdir);
use FindBin;
use IO::Socket::UNIX;
use JSON::PP ();
use Sereal::Decoder ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/Coding.pm";

my $JSON = JSON::PP->new->utf8->canonical;

# ---- reply status normalisation ---------------------------------------------
is(subs::claim_message_reply_status('ack'), 'ack', 'ack is a status');
is(subs::claim_message_reply_status('Acknowledged'), 'ack', 'acknowledged normalises to ack');
is(subs::claim_message_reply_status('accept'), 'affirm', 'accept normalises to affirm');
is(subs::claim_message_reply_status('approved'), 'affirm', 'approved normalises to affirm');
is(subs::claim_message_reply_status('yes'), 'affirm', 'yes normalises to affirm');
is(subs::claim_message_reply_status('Declined'), 'dismiss', 'declined normalises to dismiss');
is(subs::claim_message_reply_status('reject'), 'dismiss', 'reject normalises to dismiss');
is(subs::claim_message_reply_status('no'), 'dismiss', 'no normalises to dismiss');
is(subs::claim_message_reply_status('maybe'), '', 'an unknown status is empty');
is(subs::claim_message_reply_status(''), '', 'an empty status is empty');
is(subs::claim_message_reply_status(undef), '', 'undef is empty');

# ---- agent-family recipient matching ----------------------------------------
ok(subs::claim_message_agent_match('mcp:zed', 'mcp:zed/scope-a'), 'an unscoped mcp base reaches its scoped thread');
ok(subs::claim_message_agent_match('mcp:zed/scope-a', 'mcp:zed'), 'a scoped mcp thread reaches the unscoped base');
ok(!subs::claim_message_agent_match('mcp:zed/scope-a', 'mcp:zed/scope-b'), 'two different scoped threads do not match');
ok(subs::claim_message_agent_match('coding-agent', 'coding-agent/scope-a'), 'coding-agent base reaches its scoped thread');
ok(subs::claim_message_agent_match('coding-agent/scope-a', 'coding-agent/scope-a'), 'exact coding agent matches');
ok(!subs::claim_message_agent_match('crux-alpha', 'crux-alpha-2'), 'a bare name is not a wildcard');
ok(subs::claim_message_agent_match('zed', 'zed'), 'a bare agent matches itself');
my $fam_high = { id => '00000050', priority => 'high', from => 'mcp:zed', to => 'mcp:zed', text => 'hello' };
ok(subs::claim_message_matches_agent($fam_high, 'mcp:zed/scope-a'), 'a high note to mcp:zed reaches the scoped MCP thread');

# ---- thread roots and reply-all participants --------------------------------
is(subs::claim_message_thread_of({ id => '00000060' }), '00000060', 'a root note threads on its own id');
is(subs::claim_message_thread_of({ id => '00000061', thread => '00000060' }), '00000060', 'a reply inherits its thread');
my $parent = {
	id => '00000060', from => 'agent-a', to => '00000001',
	to_agents => [ 'agent-a', 'agent-b', 'agent-c' ], priority => 'normal',
};
my $rr = subs::claim_message_reply_recipients($parent, 'agent-b');
is_deeply([ sort @$rr ], [ 'agent-a', 'agent-c' ], 'reply-all addresses the other participants and not the replying agent');
my $rr_self = subs::claim_message_reply_recipients({ from => 'agent-a', to => 'all', to_agents => [ 'agent-a' ] }, 'agent-a');
is_deeply($rr_self, [], 'reply-all from the only participant addresses nobody');

# ---- task claim owner matching by claim id ----------------------------------
my $board = tempdir(CLEANUP => 1);
my $claims = "$board/agent-claims";
make_path("$claims/messages");
write_file("$claims/00000042.json", $JSON->encode({ id => '00000042', agent => 'mcp:zed/owner-1', task => 't' }));
my $by_claim = { id => '00000070', priority => 'high', from => 'mcp:zed', to => '00000042', text => 'claim note' };
ok(subs::claim_message_matches_agent($by_claim, 'mcp:zed/owner-1', { claims_dir => $claims }),
	'a note addressed by claim id reaches the claim owner when to_agents is empty');
ok(!subs::claim_message_matches_agent($by_claim, 'mcp:zed/other', { claims_dir => $claims }),
	'and not another agent');

# ---- team note default, unknown type and assignment status transitions ------
my $tcommon = tempdir(CLEANUP => 1);
make_path("$tcommon/agent-claims");
my ($team, $terr) = subs::agent_team_create($tcommon, leader => 'lead-1');
ok(!$terr, 'team created') or diag($terr // '');
my $tid = $team->{id};
subs::agent_team_add_member($tcommon, $tid, 'worker-1', role => 'worker');
subs::agent_team_add_member($tcommon, $tid, 'worker-2', role => 'worker');

my ($note, $nerr) = subs::agent_team_send($tcommon, $tid, 'lead-1', "team:$tid/worker-1", 'just a note');
ok(!$nerr, 'a send without a type succeeds') or diag($nerr // '');
is($note->{type}, 'note', 'send defaults to type note');
my ($t) = subs::agent_team_load($tcommon, $tid);
is(scalar(keys %{ $t->{assignments} }), 0, 'a note creates no assignment');
my ($bogus, $berr) = subs::agent_team_send($tcommon, $tid, 'lead-1', "team:$tid/worker-1", 'x', type => 'bogus');
ok($berr && !$bogus, 'an unknown type is refused');
like($berr // '', qr/unknown team message type/, 'refusal names the unknown type');

my ($assign, $aerr) = subs::agent_team_send($tcommon, $tid, 'lead-1', "team:$tid/worker-1",
	'do the slice', type => 'assign');
ok(!$aerr, 'an explicit assign succeeds') or diag($aerr // '');
my $corr = $assign->{correlation_id};
ok($corr, 'assign got a correlation id');
my ($rep1, $r1err) = subs::agent_team_send($tcommon, $tid, 'worker-1', 'leader',
	'yes, doing it', type => 'reply', reply_to => $assign->{id}, correlation_id => $corr, status => 'affirm');
ok(!$r1err, 'affirm reply succeeds') or diag($r1err // '');
is($rep1->{status}, 'affirm', 'reply carries the normalised status');
my ($rep2, $r2err) = subs::agent_team_send($tcommon, $tid, 'worker-1', 'leader',
	'accept', type => 'reply', reply_to => $assign->{id}, correlation_id => $corr);
ok(!$r2err, 'reply reply_to counts as the correlation');
is(subs::agent_team_assignment_transition('queued', 'ack'), 'acked', 'queued -> acked');
is(subs::agent_team_assignment_transition('acked', 'affirm'), 'affirmed', 'acked -> affirmed');
is(subs::agent_team_assignment_transition('queued', 'dismiss'), 'dismissed', 'queued -> dismissed');
is(subs::agent_team_assignment_transition('affirmed', 'ack'), 'affirmed', 'affirmed is terminal for ack');
is(subs::agent_team_assignment_transition('dismissed', 'result'), 'dismissed', 'dismissed is terminal for result');

# ---- reply and reply-all inside a team mailbox ------------------------------
my ($q, $qerr) = subs::agent_team_send($tcommon, $tid, 'lead-1', "team:$tid", 'question for everyone', type => 'note');
ok(!$qerr, 'team-wide note succeeds') or diag($qerr // '');
is_deeply([ sort @{ $q->{to_agents} } ], [ 'worker-1', 'worker-2' ], 'team note addresses every other member');
my ($ra, $raerr) = subs::agent_team_send($tcommon, $tid, 'worker-1', '',
	'my answer to all', reply_all => 1, reply_to => $q->{id});
ok(!$raerr, 'reply-all succeeds') or diag($raerr // '');
is($ra->{type}, 'reply', 'reply-all is a reply');
is($ra->{reply_to}, $q->{id}, 'reply-all records the parent id');
is_deeply([ sort @{ $ra->{to_agents} } ], [ 'lead-1', 'worker-2' ], 'reply-all addresses the other participants');
is($ra->{to}, 'lead-1,worker-2', 'reply-all records the joined recipient list');
my ($m1, $m1err) = subs::agent_team_receive($tcommon, $tid, 'worker-2');
my @got = grep { ($_->{id} // '') eq ($ra->{id} // '') } @$m1;
is(scalar(@got), 1, 'worker-2 receives the reply-all');
my ($m2) = subs::agent_team_receive($tcommon, $tid, 'worker-1');
my @own = grep { ($_->{id} // '') eq ($ra->{id} // '') } @$m2;
is(scalar(@own), 0, 'worker-1 does not receive its own reply-all');

# ---- reply to a message by its bare id -------------------------------------
my ($rp, $rperr) = subs::agent_team_send($tcommon, $tid, 'worker-2', '',
	'ack it', type => 'reply', reply_to => $assign->{id}, status => 'a');
ok($rperr, 'an unknown reply status is refused');
like($rperr // '', qr/status must be ack, affirm or dismiss/, 'refusal names the statuses');

# ---- cross-team sends --------------------------------------------------------
my ($team2, $t2err) = subs::agent_team_create($tcommon, id => 'web', leader => 'web-lead');
ok(!$t2err, 'second team created') or diag($t2err // '');
subs::agent_team_add_member($tcommon, 'web', 'web-worker', role => 'worker');
my ($xt, $xerr) = subs::agent_team_send($tcommon, $tid, 'lead-1', 'team:web/leader',
	'cross-team hello', type => 'note');
ok(!$xerr, 'cross-team send succeeds') or diag($xerr // '');
is($xt->{team_id}, 'web', 'cross-team note lands in the other team');
is($xt->{from_team}, $tid, 'cross-team note records the sending team');
is_deeply([ sort @{ $xt->{to_agents} } ], [ 'web-lead' ], 'team:web/leader is web team leader');
my ($web_in) = subs::agent_team_receive($tcommon, 'web', 'web-lead');
my @xgot = grep { ($_->{id} // '') eq ($xt->{id} // '') } @$web_in;
is(scalar(@xgot), 1, 'the other team leader receives the cross-team note');
my ($old_in) = subs::agent_team_receive($tcommon, $tid, 'lead-1');
my @xold = grep { ($_->{id} // '') eq ($xt->{id} // '') } @$old_in;
is(scalar(@xold), 0, 'and the sending team does not');

# ---- the realtime push frame -------------------------------------------------
my $own = { username => 'x', role => 'worker' };
my $m = $rp // { id => '00000001' };
# persisted plain and team messages do not break the existing readers
my $plain = subs::agent_team_read_json("$tcommon/agent-claims/messages/$assign->{id}.json");
is($plain->{type}, 'assign', 'assign persisted with its type');

# ---- coding_message_wake_tick: a plain high note wakes an idle Coding thread
{
	my $wcommon = tempdir(CLEANUP => 1);
	my $wclaims = "$wcommon/agent-claims";
	make_path("$wclaims/messages", "$wclaims/teams");
	write_file("$wclaims/messages/00000001.json", $JSON->encode({
		id => '00000001', priority => 'high', from => 'mcp:zed', to => 'coding-agent/scope-1',
		text => 'please look at this', time => time(),
	}));
	write_file("$wclaims/messages/00000002.json", $JSON->encode({
		id => '00000002', priority => 'normal', from => 'mcp:zed', to => 'coding-agent/scope-1',
		text => 'a normal note', time => time(),
	}));
	write_file("$wclaims/messages/00000003.json", $JSON->encode({
		id => '00000003', priority => 'high', from => 'mcp:zed', to => 'coding-agent/scope-2',
		text => 'broadcast note', time => time(),
	}));
	my @enq;
	my $res = subs::coding_message_wake_tick(
		common => $wcommon, now => time(),
		registry => sub { return [ { kind => 'coding', name => 'thread-1' } ] },
		scope_for => sub { return 'scope-1' },
		current => sub { return {} },
		config => sub { return { model => 'local:test' } },
		enqueue => sub { my ($p, $c) = @_; push @enq, [ $p, $c ]; return 'run-1'; },
	);
	is($res->{woken}, 2, 'high and normal notes wake an idle Coding thread') or diag(JSON::PP->new->canonical->encode($res));
	is($enq[0][1], 'thread-1', 'the wake goes to the mapped conversation');
	like($enq[0][0], qr/00000001/, 'the prompt names the message id');
	ok((grep { ($_->[0] // '') =~ /00000002/ } @enq), 'the normal note also carries a wake prompt');
	my $again = subs::coding_message_wake_tick(
		common => $wcommon, now => time(),
		registry => sub { return [ { kind => 'coding', name => 'thread-1' } ] },
		current => sub { return {} },
		config => sub { return { model => 'local:test' } },
		enqueue => sub { return 'run-2'; },
	);
	is($again->{woken}, 0, 'the same message wakes a conversation at most once');
	my $live = subs::coding_message_wake_tick(
		common => $wcommon, now => time(),
		registry => sub { return [ { kind => 'coding', name => 'thread-2' } ] },
		scope_for => sub { return 'scope-2' },
		current => sub { return { state => 'active' } },
		config => sub { return { model => 'local:test' } },
		enqueue => sub { return 'run-3'; },
	);
	is($live->{woken}, 0, 'a live turn is never interrupted');
	is(scalar( grep { ($_->{reason} // '') eq 'in_flight' } @{ $live->{skipped_list} || [] }), 1, 'the in-flight turn is skipped');
	my $nomodel = subs::coding_message_wake_tick(
		common => $wcommon, now => time(),
		registry => sub { return [ { kind => 'coding', name => 'thread-2' } ] },
		scope_for => sub { return 'scope-2' },
		current => sub { return {} },
		config => sub { return { model => '' } },
		enqueue => sub { return 'run-4'; },
	);
	is($nomodel->{woken}, 0, 'a thread with no model is not woken');
	is(scalar( grep { ($_->{reason} // '') eq 'no_model' } @{ $nomodel->{skipped_list} || [] }), 1, 'the no-model skip names its reason');
}

# ---- standby: a normal team message wakes a member standing by --------------
{
	my $scommon = tempdir(CLEANUP => 1);
	my $sclaims = "$scommon/agent-claims";
	make_path("$sclaims/messages", "$sclaims/teams");
	my ($team, $terr) = subs::agent_team_create($scommon, leader => 'coding-agent/scope-9');
	ok(ref $team eq 'HASH' && !$terr, 'standby fixture team created') or diag($terr // '');
	my $tid9 = $team->{id};
	subs::agent_team_add_member($scommon, $tid9, 'coding-agent/scope-9', role => 'leader', status => 'ready');
	my ($sst, $serr) = subs::agent_team_set_member_status($scommon, $tid9, 'coding-agent/scope-9', 'standby');
	ok(ref $sst eq 'HASH' && !$serr, 'a member can be set to standby') or diag($serr // '');
	my $on = subs::agent_team_standby_agents($scommon);
	is(($on->{'coding-agent/scope-9'}[0]{team} // ''), $tid9, 'the standby helper lists the member by team');
	my ($note, $nserr) = subs::agent_team_send($scommon, $tid9, 'coding-agent/scope-8', 'leader',
		'please ack the slice', type => 'note', priority => 'normal');
	ok(ref $note eq 'HASH' && !$nserr, 'a normal team note is sent to the standby leader') or diag($nserr // '');
	my @senq;
	my $sres = subs::coding_message_wake_tick(
		common => $scommon, now => time(),
		registry => sub { return [ { kind => 'coding', name => 'thread-9' } ] },
		scope_for => sub { return 'scope-9' },
		current => sub { return {} },
		config => sub { return { model => 'local:test' } },
		enqueue => sub { my ($p, $c) = @_; push @senq, [ $p, $c ]; return 'run-9'; },
	);
	is($sres->{woken}, 1, 'a normal team note wakes a standby member') or diag(JSON::PP->new->canonical->encode($sres));
	is($senq[0][1], 'thread-9', 'the standby wake goes to the mapped conversation');
	like($senq[0][0], qr/please ack the slice/, 'the standby wake carries the message text inline');
	like($senq[0][0], qr/\Q$tid9\E/, 'and names the team');
	like($senq[0][0], qr/standing by for team mail/, 'the prompt says the agent was standing by');
	my ($sr) = subs::agent_team_load($scommon, $tid9);
	is($sr->{members}{'coding-agent/scope-9'}{status}, 'joined', 'standby is cleared once the wake starts a run');
	subs::agent_team_add_member($scommon, $tid9, 'coding-agent/scope-10', role => 'worker', status => 'ready');
	subs::agent_team_send($scommon, $tid9, 'coding-agent/scope-8', "team:$tid9/coding-agent/scope-10",
		'just fyi', type => 'note', priority => 'normal');
	my @enq2;
	my $nres = subs::coding_message_wake_tick(
		common => $scommon, now => time(),
		registry => sub { return [ { kind => 'coding', name => 'thread-10' } ] },
		scope_for => sub { return 'scope-10' },
		current => sub { return {} },
		config => sub { return { model => 'local:test' } },
		enqueue => sub { my ($p, $c) = @_; push @enq2, [ $p, $c ]; return 'run-10'; },
	);
	is($nres->{woken}, 1, 'a normal note also wakes a thread that is not standing by');
	is(scalar @enq2, 1, 'the non-standby thread gets a run for the normal note');
}

# ---- claim_message_push writes the Sereal envelope to a real socket -----------
{
	my $sdir = tempdir(CLEANUP => 1);
	my $sock_path = "$sdir/ws";
	unlink $sock_path if -e $sock_path;
	my $srv = IO::Socket::UNIX->new(Type => Socket::SOCK_STREAM(), Local => $sock_path, Listen => 5)
		or skip 'unix socket unavailable: ' . $!, 2;
	ok($srv, 'listening socket created');
	my $pid = fork();
	if (defined $pid && $pid == 0) {
		my $conn = $srv->accept();
		my $hdr = '';
		while (length($hdr) < 4) {
			my $n = sysread($conn, $hdr, 4 - length($hdr), length($hdr));
			last unless $n;
		}
		my $len = unpack('N', $hdr);
		my $blob = '';
		while (length($blob) < $len) {
			my $n = sysread($conn, $blob, $len - length($blob), length($blob));
			last unless $n;
		}
		my $dec = Sereal::Decoder->new();
		my $wsm = eval { $dec->decode($blob) };
		write_file("$sdir/got.txt", $wsm && ref $wsm eq 'HASH' ? ($wsm->{message} // '') : '');
		close $conn;
		exit 0;
	}
	$ENV{'JAWNOS_WS_SOCKET'} = $sock_path;
	my $pushed = subs::claim_message_push($sdir, $sdir, {
		agent_message => { id => '00000001', from => 'a', to => 'b', priority => 'high', type => 'note' },
		agent_claims => 'changed',
	});
	ok($pushed, 'claim_message_push reports the frame went out');
	if (defined $pid && $pid > 0) {
		waitpid($pid, 0);
		my $got = -f "$sdir/got.txt" ? do { open my $fh, '<', "$sdir/got.txt"; local $/; <$fh> } : '';
		like($got // '', qr/"agent_message"/, 'the websocket server got the JSON agent_message frame');
		like($got // '', qr/"agent_claims":"changed"/, 'and the agent_claims changed marker');
	}
	delete $ENV{'JAWNOS_WS_SOCKET'};
}

done_testing;
