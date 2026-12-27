#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Coding2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc11.pm public/js/manager/coding.js public/js/manager/ide_agent.js templates/apps/ide_agent.html.ep templates/apps/coding_chat.html.ep
# covers:    Stop. The request is its own setting, so the worker's state save
#           (after a step, or a live delta) cannot write the flag back to 0; the
#           worker checks that setting as well as the snapshot; a live run's
#           job process tree is killed at once and settled here; the pane sends
#           the run id and the route accepts the older "run" name too.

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
use File::Slurp qw(read_file);
use Test::More;

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;

my $root = "$FindBin::Bin/..";

my (%settings, %states);
{
	no warnings 'redefine';
	local *subs::setting_setter = sub {
		my ($o) = @_;
		$settings{ $o->{'setting'} } = $o->{'value'};
		return 1;
	};
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $settings{ $o->{'setting'} };
	};
	local *subs::coding_run_state_load = sub {
		my ($id) = @_;
		return $states{$id} || {};
	};
	local *subs::coding_run_state_save = sub {
		my ($id, $state) = @_;
		$states{$id} = { %{$state} };
		return 1;
	};
	local *subs::coding_run_push = sub { 1 };
	local *subs::rightNow = sub { 1_700_000_000_000 };

	$states{7} = { conversation => 'ide', state => 'active', steps => [] };
	ok(&subs::coding_run_cancel(7), 'a stop is accepted');
	is($settings{'coding_cancel_7'}, 1_700_000_000_000, 'the durable flag is written');
	is($states{7}{'cancel'}, 1, 'and the snapshot carries it');

	# The worker saves its own copy after the step; that copy may not have the
	# flag. The durable setting is what must still answer.
	$states{7} = { conversation => 'ide', state => 'active', steps => [] };
	ok(&subs::coding_run_cancel_requested(7), 'the durable flag survives a state save');

	delete $settings{'coding_cancel_7'};
	ok(!&subs::coding_run_cancel_requested(7), 'with neither copy the run is not stopped');
	$states{7}{'cancel'} = 1;
	ok(&subs::coding_run_cancel_requested(7), 'an older snapshot flag is still honoured');
}

{
	no warnings 'redefine';
	local *subs::coding_run_state_load = sub { return {} };
	local *subs::setting_setter = sub { 1 };
	ok(!&subs::coding_run_cancel(99), 'a stop for an unknown run is refused');
}

# ---- a live run is ended at once: the job process tree is killed and the
# snapshot is settled by the cancel route, not by the step in flight.
{
	my (%set, %st, @kills);
	my $same = 1;
	no warnings 'redefine';
	local *subs::setting_setter = sub { my ($o) = @_; $set{ $o->{'setting'} } = $o->{'value'}; return 1 };
	local *subs::setting_grabber = sub { my ($o) = @_; return $set{ $o->{'setting'} } };
	local *subs::coding_run_state_load = sub { my ($id) = @_; return $st{$id} || {} };
	local *subs::coding_run_state_save = sub { my ($id, $s) = @_; $st{$id} = { %{$s} }; return 1 };
	local *subs::coding_run_push = sub { 1 };
	local *subs::coding_run_handoff = sub { return '' };
	local *subs::rightNow = sub { 1_700_000_000_000 };
	local *Manager::coding_conversation_load = sub { return [] };
	local *Manager::coding_conversation_save = sub { return 1 };
	local *subs::coding_minion = sub { return undef };
	local *JawnOS::Platform::Process::same_process = sub {
		my ($pid, $start) = @_;
		return ($same && $pid == 4242 && $start eq '777') ? 1 : 0;
	};
	local *JawnOS::Platform::Process::kill_tree = sub {
		my ($pid, $sig) = @_;
		push @kills, "$sig:$pid";
		$same = 0 if ($sig // '') eq 'TERM';
		return 1;
	};

	$st{7} = { conversation => 'ide', state => 'active', steps => [],
		pid => 4242, pid_start => '777', current => { state => 'acting' }, pending_commit => { x => 1 } };
	ok(&subs::coding_run_cancel(7), 'a stop for a live run is accepted');
	is_deeply(\@kills, [ 'TERM:4242', 'KILL:4242' ], 'the job tree takes TERM then KILL');
	is($st{7}{'state'}, 'finished', 'the snapshot is settled at once');
	is($st{7}{'final'}, 'Stopped at your request.', 'and says why it stopped');
	is($st{7}{'cancel'}, 1, 'and carries the stop flag');
	ok(!exists $st{7}{'pid'}, 'the pid is cleared from the settled snapshot');
	ok(!exists $st{7}{'current'}, 'the live step is cleared');
	is($set{'coding_cancel_7'}, '', 'the stop flag row is cleared after the kill');

	# A recycled pid (a different start token) must not be signalled; the
	# cooperative flag still ends the run at its next step.
	%st = ();
	@kills = ();
	$same = 0;
	$st{8} = { conversation => 'ide', state => 'active', steps => [], pid => 4242, pid_start => '777' };
	ok(&subs::coding_run_cancel(8), 'a stop with a stale pid is still accepted');
	is_deeply(\@kills, [], 'but nothing is signalled');
	is($st{8}{'state'}, 'active', 'the worker keeps its own snapshot');
	is($st{8}{'cancel'}, 1, 'and the cooperative flag still ends it between steps');
}

# ---- the press is wired to the id and the worker checks the durable flag ----
my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/sub coding_run_cancel_requested\b/, 'the worker has the durable check');
like($coding, qr/coding_cancel_/, 'the flag has its own setting');
like($coding, qr/&coding_run_cancel_requested\(\$id\)/, 'and the loop calls it');
like($coding, qr/setting_setter\(\{/, 'the stop writes the setting');
like($coding, qr/kill_tree\(\$pid, 'TERM'\)/, 'a live run is signalled at once');
like($coding, qr/same_process\(\$pid, \$state->\{'pid_start'\}\)/, 'only a process matching its start token is killed');
like($coding, qr/pid\s*=>\s*\$\$/, 'the run snapshot records the job process pid');
like($coding, qr/delete \$state->\{'pid'\}/, 'and drops it when the run settles');

my $js = read_file("$root/public/js/manager/coding.js");
like($js, qr/id: run/, 'the pane sends the run id');
like($js, qr/run: run/, 'and keeps the older name for an older server');
my $ide_js = read_file("$root/public/js/manager/ide_agent.js");
like($ide_js, qr/Stopping now\./, 'the IDE stop says it is stopping now');
unlike($ide_js, qr/stops after the step/, 'and no longer says it waits for the step');
like(read_file("$root/templates/apps/ide_agent.html.ep"), qr/hint="Stop now"/, 'the IDE stop hint says Stop now');
like(read_file("$root/templates/apps/coding_chat.html.ep"), qr/hint="Stop now"/, 'the floating chat stop hint says Stop now');

my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc11.pm");
like($ctrl, qr/\$c->param\('run'\)/, 'the route accepts the older "run" name');
like($ctrl, qr/sub action_37570\b/, 'the cancel action is present');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/coding_run_cancel_requested/, 'the helper is in the domain map');

done_testing();
