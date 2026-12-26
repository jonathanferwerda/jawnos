#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_agent_host.pm lib/JawnOS/Routes/manager_agent_host.pm perl/utility_jobs.pl docs/agent-teams.md
# covers:    Agent teams idle wake (board job 00000258, design note 00000081):
#            a house Coding thread member with a queued team assignment is
#            woken by a new observation run that reads its team mailbox; an
#            in-flight run is skipped (never interrupted), a thread with no
#            model is skipped, non-Coding workers are skipped, each attempt
#            wakes once, and a requeued attempt wakes again. The wake follows
#            the coding host: when the conversation's coding host resolves to a
#            remote peer (the IDE machine dropdown, e.g. dev; else the house
#            default coding box) it is FORWARDED to that peer's /manager/agent/host/wake
#            endpoint; only a local host queues here; an unknown host is skipped
#            and a failed forward is throttled. The utility watcher calls the
#            wake tick beside the board watcher.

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
require JawnOS::Domain::AgentTeams;
require JawnOS::Domain::Coding;

my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

my ($team, $terr) = subs::agent_team_create($common, leader => 'lead-w');
ok(ref $team eq 'HASH' && !$terr, 'team created') or diag($terr // '');
my $tid = $team->{'id'};

subs::agent_team_add_member($common, $tid, 'coding-agent/scope-1',
	role => 'worker', status => 'ready', thread => 'slice-7777', host => 'local');

my ($assign, $ae) = subs::agent_team_send($common, $tid, 'lead-w',
	"team:$tid/coding-agent/scope-1", 'do the slice', type => 'assign', correlation_id => 'wake-corr-1');
ok(ref $assign eq 'HASH' && !$ae, 'assign sent to the Coding worker') or diag($ae // '');

my $corr = 'wake-corr-1';
my @enq;
my %cur_state;
my $enqueue = sub {
	my (@a) = @_;
	push @enq, \@a;
	$cur_state{ $a[1] } = 'queued';
	return 4300 + scalar(@enq);
};
my $current = sub { my ($t) = @_; return { state => ($cur_state{$t} // 'none') }; };
my $config  = sub { return { model => 'local:fast' }; };
my @fwd;
my $forward = sub {
	my ($host, $thread, $prompt, $tid2, $corr2, $worker) = @_;
	push @fwd, { host => $host, thread => $thread, prompt => $prompt, team => $tid2, corr => $corr2, worker => $worker };
	return { ok => 1, run => 7000 + scalar(@fwd) };
};
# This machine is the coding host: conversation host local, default box local.
my %h_local = (
	host_for     => sub { return 'local' },
	host_default => sub { return 'local' },
	host_resolve => sub { return ('local', undef) },
);
my $hr_simple = sub {
	my ($t, $r, $h) = @_;
	return ('local', undef) if !defined $h || !length $h || lc($h) eq 'local';
	return ($h, { signatorial => $h });
};

# ---- wake an idle Coding worker --------------------------------------------
my $r = subs::coding_team_wake_tick(common => $common, %h_local, forward => $forward,
	enqueue => $enqueue, current => $current, config => $config, now => 1000);
ok($r->{'ok'}, 'wake tick ok');
is($r->{'woken'}, 1, 'one idle Coding thread woken');
is($r->{'forwarded'}, 0, 'a local host is not forwarded');
is(scalar @enq, 1, 'one observation run enqueued');
is(scalar @fwd, 0, 'no forward on a local host');
my ($prompt, $thread) = @{ $enq[0] };
is($thread, 'slice-7777', 'enqueued on the member thread conversation');
like($prompt, qr/Team \Q$tid\E assignment wake-corr-1/, 'prompt names the team and assignment');
like($prompt, qr/do the slice/, 'prompt carries the assign text');
like($prompt, qr/receive --id \Q$tid\E --agent coding-agent\/scope-1/, 'prompt tells the worker to read its mailbox');
like($prompt, qr/--corr wake-corr-1/, 'prompt names the correlation');

my ($fresh) = subs::agent_team_load($common, $tid);
is($fresh->{'assignments'}{$corr}{'wake_key'}, "wake-corr-1:1:coding-agent/scope-1", 'wake key recorded on the assignment');
is($fresh->{'assignments'}{$corr}{'last_wake_run'}, 4301, 'wake run id recorded');
is($fresh->{'assignments'}{$corr}{'last_wake_at'}, 1000, 'wake time recorded');

# ---- each attempt wakes once (no wake loop) --------------------------------
$cur_state{'slice-7777'} = 'none';   # pretend the run finished without an ack
my $r2 = subs::coding_team_wake_tick(common => $common, %h_local, forward => $forward,
	enqueue => $enqueue, current => $current, config => $config, now => 1010);
is($r2->{'woken'}, 0, 'the same attempt is not woken twice');
is(scalar @enq, 1, 'no second run for the same attempt');

# ---- an in-flight run is never interrupted ---------------------------------
subs::agent_team_send($common, $tid, 'lead-w',
	"team:$tid/coding-agent/scope-1", 'second', type => 'assign', correlation_id => 'wake-corr-2');
$cur_state{'slice-7777'} = 'active';
my $r3 = subs::coding_team_wake_tick(common => $common, %h_local, forward => $forward,
	enqueue => $enqueue, current => $current, config => $config, now => 1020);
is($r3->{'woken'}, 0, 'an active run is not interrupted');
ok((grep { ($_->{'reason'} // '') eq 'in_flight' } @{ $r3->{'skipped_list'} || [] }),
	'in_flight is recorded as skipped');

# ---- a thread with no model is skipped -------------------------------------
$cur_state{'slice-7777'} = 'none';
my $no_model = sub { return { model => '' } };
my $r4 = subs::coding_team_wake_tick(common => $common, %h_local, forward => $forward,
	enqueue => $enqueue, current => $current, config => $no_model, now => 1030);
is($r4->{'woken'}, 0, 'a thread with no model is not woken');
ok((grep { ($_->{'reason'} // '') eq 'no_model' } @{ $r4->{'skipped_list'} || [] }),
	'no_model is recorded as skipped');

# ---- a remote Coding worker wake is forwarded; a non-Coding worker is skipped
my $common2 = tempdir(CLEANUP => 1);
make_path("$common2/agent-claims");
my ($t2) = subs::agent_team_create($common2, leader => 'lead-2');
subs::agent_team_add_member($common2, $t2->{'id'}, 'coding-agent/scope-2',
	role => 'worker', status => 'ready', thread => 'slice-8888', host => 'laptop');
subs::agent_team_send($common2, $t2->{'id'}, 'lead-2',
	"team:$t2->{'id'}/coding-agent/scope-2", 'remote work', type => 'assign', correlation_id => 'remote-corr');
my ($t3) = subs::agent_team_create($common2, leader => 'lead-3');
subs::agent_team_add_member($common2, $t3->{'id'}, 'mcp:zed/scope-3',
	role => 'worker', status => 'ready', thread => 'mcp-thread', host => 'local');
subs::agent_team_send($common2, $t3->{'id'}, 'lead-3',
	"team:$t3->{'id'}/mcp:zed/scope-3", 'mcp work', type => 'assign', correlation_id => 'mcp-corr');
my $r5 = subs::coding_team_wake_tick(common => $common2, forward => $forward,
	enqueue => $enqueue, current => sub { return { state => 'none' } }, config => $config,
	host_for => sub { return '' }, host_default => sub { return 'dev-box' },
	host_resolve => $hr_simple, now => 1040);
is($r5->{'woken'}, 1, 'the remote Coding worker wake is forwarded, the non-Coding worker skipped');
is($r5->{'forwarded'}, 1, 'one wake was forwarded');
is(scalar @enq, 1, 'no local run queued for the remote Coding worker');
is(scalar @fwd, 1, 'one forward call made');
is($fwd[0]{host}, 'laptop', 'forwarded to the worker host');
is($fwd[0]{thread}, 'slice-8888', 'forward names the thread conversation');
like($fwd[0]{prompt} // '', qr/remote work/, 'forward carries the assign prompt');

# ---- a requeued attempt wakes again ----------------------------------------
subs::agent_team_with_lock($common, sub {
	my ($ros) = subs::agent_team_load($common, $tid);
	my $a = $ros->{'assignments'}{'wake-corr-2'};
	$a->{'wake_key'} = 'wake-corr-2:1:coding-agent/scope-1';   # woken at attempt 1
	$a->{'attempts'} = 2;                                      # then requeued
	$a->{'worker'} = 'coding-agent/scope-1';
	subs::agent_team_save($common, $ros);
	return 1;
});
$cur_state{'slice-7777'} = 'none';
my $r6 = subs::coding_team_wake_tick(common => $common, %h_local, forward => $forward,
	enqueue => $enqueue, current => $current, config => $config, now => 1050);
is($r6->{'woken'}, 1, 'a requeued attempt is woken again');
is(scalar @enq, 2, 'a second run is enqueued for the requeued attempt');

# ---- coding host gate: dev is the box, so another machine forwards ---------
my $common3 = tempdir(CLEANUP => 1);
make_path("$common3/agent-claims");
my ($t4) = subs::agent_team_create($common3, leader => 'lead-4');
subs::agent_team_add_member($common3, $t4->{'id'}, 'coding-agent/scope-4',
	role => 'worker', status => 'ready', thread => 'slice-9000', host => 'local');
subs::agent_team_send($common3, $t4->{'id'}, 'lead-4',
	"team:$t4->{'id'}/coding-agent/scope-4", 'boxed work', type => 'assign', correlation_id => 'host-corr');

# conversation host unset and the house default coding box is a peer (dev):
# a manager on another machine must forward to dev, not queue locally, even
# though the roster host reads 'local' (relative to where the thread started).
my @enq3;
my $enq3 = sub { push @enq3, [@_]; return 5001 };
my $r7 = subs::coding_team_wake_tick(common => $common3, forward => $forward,
	enqueue => $enq3, current => sub { return { state => 'none' } }, config => $config,
	host_for => sub { return '' }, host_default => sub { return 'dev-box' },
	host_resolve => $hr_simple, now => 1100);
is($r7->{'woken'}, 1, 'a machine that is not the coding box forwards the wake');
is($r7->{'forwarded'}, 1, 'one wake forwarded to the coding box');
is(scalar @enq3, 0, 'no local run queued for the remote box');
is($fwd[-1]{host}, 'dev-box', 'forwarded to the house default coding box');
is($fwd[-1]{thread}, 'slice-9000', 'forward names the thread conversation');
my ($fr) = subs::agent_team_load($common3, $t4->{'id'});
is($fr->{'assignments'}{'host-corr'}{'last_wake_forward'}, 'dev-box', 'the roster records the forwarded host');
is($fr->{'assignments'}{'host-corr'}{'wake_key'}, 'host-corr:1:coding-agent/scope-4', 'the forwarded wake is marked woken');

# the dropdown explicitly set to this machine (local): local queueing allowed.
subs::agent_team_send($common3, $t4->{'id'}, 'lead-4',
	"team:$t4->{'id'}/coding-agent/scope-4", 'local work', type => 'assign', correlation_id => 'local-corr');
my $r8 = subs::coding_team_wake_tick(common => $common3, forward => $forward,
	enqueue => $enq3, current => sub { return { state => 'none' } }, config => $config,
	host_for => sub { return 'local' }, host_default => sub { return 'dev-box' },
	host_resolve => $hr_simple, now => 1110);
is($r8->{'woken'}, 1, 'an explicit local machine choice wakes locally');
is(scalar @enq3, 1, 'one local run queued when the dropdown says this machine');
is(scalar @fwd, 2, 'an explicit local choice does not forward');

# an unknown coding host is not queued locally or forwarded.
my $common4 = tempdir(CLEANUP => 1);
make_path("$common4/agent-claims");
my ($t5) = subs::agent_team_create($common4, leader => 'lead-5');
subs::agent_team_add_member($common4, $t5->{'id'}, 'coding-agent/scope-5',
	role => 'worker', status => 'ready', thread => 'slice-9100', host => 'local');
subs::agent_team_send($common4, $t5->{'id'}, 'lead-5',
	"team:$t5->{'id'}/coding-agent/scope-5", 'ghost host', type => 'assign', correlation_id => 'ghost-corr');
my @enq4;
my $fwd_before = scalar @fwd;
my $r9 = subs::coding_team_wake_tick(common => $common4,
	enqueue => sub { push @enq4, [@_]; return 5002 },
	forward => sub { push @fwd, { unexpected => 1 }; return { ok => 0 }; },
	current => sub { return { state => 'none' } }, config => $config,
	host_for => sub { return '' }, host_default => sub { return 'ghost-box' },
	host_resolve => sub { my ($t, $r, $h) = @_; return ('local', undef, "unknown agent host: $h"); },
	now => 1120);
is($r9->{'woken'}, 0, 'an unknown coding host is not queued locally');
ok((grep { ($_->{'reason'} // '') eq 'unknown_host' } @{ $r9->{'skipped_list'} || [] }),
	'unknown_host records the skip');
is(scalar @enq4, 0, 'no run queued for an unknown host');
is(scalar @fwd, $fwd_before, 'no forward for an unknown host');

# ---- a failed forward is throttled, then retried ---------------------------
my $common5 = tempdir(CLEANUP => 1);
make_path("$common5/agent-claims");
my ($t6) = subs::agent_team_create($common5, leader => 'lead-6');
subs::agent_team_add_member($common5, $t6->{'id'}, 'coding-agent/scope-6',
	role => 'worker', status => 'ready', thread => 'slice-9200', host => 'local');
subs::agent_team_send($common5, $t6->{'id'}, 'lead-6',
	"team:$t6->{'id'}/coding-agent/scope-6", 'retry work', type => 'assign', correlation_id => 'retry-corr');
my @fwd5;
my $forward_fail = sub { push @fwd5, 1; return { error => 'the peer did not answer' }; };
my %h_dev = (host_for => sub { return '' }, host_default => sub { return 'dev-box' }, host_resolve => $hr_simple);
my $r10 = subs::coding_team_wake_tick(common => $common5, %h_dev,
	enqueue => sub { return 6001 }, current => sub { return { state => 'none' } }, config => $config,
	forward => $forward_fail, now => 1200);
is($r10->{'woken'}, 0, 'a failed forward wakes nothing');
is(scalar @fwd5, 1, 'the forward was attempted once');
ok((grep { ($_->{'reason'} // '') =~ /^forward_failed/ } @{ $r10->{'skipped_list'} || [] }),
	'forward_failed is recorded');
my $r11 = subs::coding_team_wake_tick(common => $common5, %h_dev,
	enqueue => sub { return 6001 }, current => sub { return { state => 'none' } }, config => $config,
	forward => $forward_fail, now => 1210);
is($r11->{'woken'}, 0, 'a throttled retry does not wake');
is(scalar @fwd5, 1, 'the failed forward is not retried inside the throttle window');
ok((grep { ($_->{'reason'} // '') eq 'retry_wait' } @{ $r11->{'skipped_list'} || [] }),
	'retry_wait is recorded');
my $r12 = subs::coding_team_wake_tick(common => $common5, %h_dev,
	enqueue => sub { return 6001 }, current => sub { return { state => 'none' } }, config => $config,
	forward => $forward_fail, now => 1240);
is(scalar @fwd5, 2, 'the forward is retried after the throttle window');

# ---- peer wake route, utility watcher wiring and docs ----------------------
my $hostctl = read_file("$root/lib/JawnOS/Controller/manager_agent_host.pm");
like($hostctl, qr/sub action_41220\b/, 'the peer host controller has the wake action');
like($hostctl, qr{/manager/agent/host/wake}, 'the wake is the peer host wake endpoint');
like($hostctl, qr/coding_run_enqueue\(\$task, \$conversation/, 'the peer wake enqueues a new observation run');
my $hostroutes = read_file("$root/lib/JawnOS/Routes/manager_agent_host.pm");
like($hostroutes, qr/\[41220, 'post', '\/manager\/agent\/host\/wake', 'action_41220'\]/, 'the wake peer route is registered');

my $util = read_file("$root/perl/utility_jobs.pl");
like($util, qr/intelligence_claim_watch_tick\(\)/, 'the utility watcher keeps the board tick');
like($util, qr/coding_team_wake_tick\(\)/, 'the utility watcher calls the idle wake tick');
my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/sub coding_team_wake_tick\b/, 'Coding.pm defines the idle wake tick');
like($coding, qr{/manager/agent/host/wake}, 'Coding.pm forwards the wake to the peer wake route');
like($coding, qr/is already in your mailbox/, 'the wake prompt tells the worker the assign is in its mailbox');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/coding_team_wake_tick/, 'Loader maps the wake tick for the utility worker');
my $doc = read_file("$root/docs/agent-teams.md");
like($doc, qr/idle Coding.thread (?:push|wake)/i, 'docs/agent-teams.md records the idle Coding-thread wake');
like($doc, qr/coding host|machine the conversation/i, 'docs/agent-teams.md records the coding-host gate');
like($doc, qr{/manager/agent/host/wake|forwarded to}, 'docs/agent-teams.md records the wake forward');

done_testing();
