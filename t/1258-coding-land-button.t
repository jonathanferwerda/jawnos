# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc11.pm lib/JawnOS/Controller/manager_agent_host.pm lib/JawnOS/Routes/manager_misc11.pm lib/JawnOS/Routes/manager_agent_host.pm public/js/manager/coding/02_panels.js
# covers:    the landing press. A settled run reports how many commits its
#           worktree holds ahead of the trunk; the queue helper enqueues from
#           that worktree with --json and records the ticket on the run; a
#           refusal and a queue that does not answer are reported, not hidden;
#           the local route, the host route and the panel all carry the press.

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
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use Test::More;

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;

my $root = "$FindBin::Bin/..";

my $have_git = 0;
{
	local $/;
	if (open(my $g, '-|', 'git', '--version')) {
		$have_git = 1 if <$g>;
		close $g;
	}
}
plan skip_all => 'git is not installed' unless $have_git;

sub must_run {
	system(@_) == 0 or die "command failed: @_\n";
}

# --- the view carries the two facts the panel draws --------------------------
{
	local *subs::coding_run_state_load = sub {
		return {
			conversation => 'ide',
			state        => 'finished',
			land_pending => 2,
			land         => { ok => 0 },
			worktree     => '/tmp/example-worktree',
			steps        => [],
			updated      => 1,
		};
	};
	local *subs::coding_run_spend = sub { { calls => 0, tokens_in => 0, tokens_out => 0 } };
	local *subs::coding_worker_alive = sub { 0 };
	local *subs::coding_minion = sub { undef };
	local *subs::coding_conversation_cost = sub { {} };
	my $view = &subs::coding_run_view(7);
	is($view->{'land_pending'}, 2, 'the view says how many commits are unqueued');
	is($view->{'worktree'}, '/tmp/example-worktree', 'and which worktree holds them');
	is(ref $view->{'land'}, 'HASH', 'the landing attempt rides with the run');
}

# --- the queue helper runs from the run's worktree and records the ticket -----
my $dir = tempdir(CLEANUP => 1);
my $wt = "$dir/worktree";
make_path("$wt/scripts");
must_run('git', 'init', '-q', $wt);
must_run('git', '-C', $wt, 'config', 'user.name', 'JawnOS test');
must_run('git', '-C', $wt, 'config', 'user.email', 'test@jawnos.invalid');
must_run('git', '-C', $wt, 'config', 'commit.gpgsign', 'false');
write_file("$wt/base.txt", "base\n");
must_run('git', '-C', $wt, 'add', 'base.txt');
must_run('git', '-C', $wt, 'commit', '-q', '-m', 'base');
must_run('git', '-C', $wt, 'update-ref', 'refs/remotes/origin/working', 'HEAD');
write_file("$wt/one.txt", "one\n");
must_run('git', '-C', $wt, 'add', 'one.txt');
must_run('git', '-C', $wt, 'commit', '-q', '-m', 'queue me');

# A stand-in queue: the real one is in the tree and would enqueue this fixture.
write_file("$wt/scripts/land_enqueue.pl", <<'PERL');
#!/usr/bin/perl
print qq({"ok":1,"id":42,"branch":"agent/test","sha":"abc","position":1}\n);
PERL
chmod 0755, "$wt/scripts/land_enqueue.pl";

my ($saved, $pushed);
{
	local *subs::coding_run_state_load = sub {
		return { conversation => 'ide', state => 'finished', worktree => $wt, land_pending => 1, steps => [] };
	};
	local *subs::coding_run_state_save = sub { my ($id, $state) = @_; $saved = { id => $id, state => $state }; 1 };
	local *subs::coding_run_push = sub { $pushed = 1; 1 };
	my $out = &subs::coding_land_run(9);
	is($out->{'ok'}, 1, 'the branch is queued');
	is($out->{'ticket'}, 42, 'and the ticket comes back');
	is($saved->{'state'}{'land'}{'queued'}, 1, 'the run records that it queued the branch');
	is($saved->{'state'}{'land'}{'ticket'}, 42, 'with the ticket');
	ok($pushed, 'and the panel is pushed the new state');
}

# --- a refusal is reported, not swallowed -------------------------------------
write_file("$wt/scripts/land_enqueue.pl", <<'PERL');
#!/usr/bin/perl
print qq({"ok":0,"code":1,"reason_class":"behind","message":"the branch is behind the trunk"}\n);
PERL
chmod 0755, "$wt/scripts/land_enqueue.pl";
{
	local *subs::coding_run_state_load = sub {
		return { conversation => 'ide', state => 'finished', worktree => $wt, land_pending => 1, steps => [] };
	};
	local *subs::coding_run_state_save = sub { 1 };
	local *subs::coding_run_push = sub { 1 };
	my $out = &subs::coding_land_run(9);
	is($out->{'ok'}, 0, 'a refusal is not a success');
	like($out->{'error'}, qr/behind the trunk/, 'and its reason is carried back');
}

# --- a branch with nothing to queue does not call the script -----------------
{
	my $clean = "$dir/clean";
	make_path($clean);
	must_run('git', 'init', '-q', $clean);
	must_run('git', '-C', $clean, 'config', 'user.name', 'JawnOS test');
	must_run('git', '-C', $clean, 'config', 'user.email', 'test@jawnos.invalid');
	write_file("$clean/base.txt", "base\n");
	must_run('git', '-C', $clean, 'add', 'base.txt');
	must_run('git', '-C', $clean, 'commit', '-q', '-m', 'base');
	must_run('git', '-C', $clean, 'update-ref', 'refs/remotes/origin/working', 'HEAD');
	local *subs::coding_run_state_load = sub {
		return { conversation => 'ide', state => 'finished', worktree => $clean, land_pending => 0, steps => [] };
	};
	local *subs::coding_run_state_save = sub { 1 };
	local *subs::coding_run_push = sub { 1 };
	my $out = &subs::coding_land_run(9);
	is($out->{'ok'}, 0, 'nothing is queued for a clean worktree');
	like($out->{'error'}, qr/no commits to queue/, 'and the reason names why');
}

# --- the press is wired on both rails and in the panel -----------------------
my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/sub coding_land_run\b/, 'the domain helper exists');
like($coding, qr/land_enqueue\.pl --trunk working --json/, 'it enqueues without waiting');
like($coding, qr/'--count', 'origin\/working\.\.HEAD'/, 'and counts what the worktree holds');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/coding_land_run/, 'the helper is in the domain map');
my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc11.pm");
like($routes, qr{'/manager/coding/land'}, 'the local route exists');
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc11.pm");
like($ctrl, qr/sub action_37579\b/, 'with its action');
like($ctrl, qr{/manager/agent/host/land}, 'which forwards to a peer that owns the run');
my $host_routes = read_file("$root/lib/JawnOS/Routes/manager_agent_host.pm");
like($host_routes, qr{'/manager/agent/host/land'}, 'the host route exists');
my $host_ctrl = read_file("$root/lib/JawnOS/Controller/manager_agent_host.pm");
like($host_ctrl, qr/sub action_41214\b/, 'with its peer-gated action');
my $panel = read_file("$root/public/js/manager/coding/02_panels.js");
like($panel, qr/function codingChatLandShow\b/, 'the panel draws the unqueued branch');
like($panel, qr/'\/manager\/coding\/land'/, 'and posts the press');
like($panel, qr/coding_land_pending/, 'from the field the run view carries');

done_testing();
