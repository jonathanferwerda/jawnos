# tests-for: lib/JawnOS/Domain/Run.pm lib/JawnOS/Domain/Git.pm lib/JawnOS/Domain/Records2.pm lib/JawnOS/Domain/Loader.pm templates/configure/device_lister/body.html.ep templates/configure/device_lister.html.ep public/js/manager/configure.js perl/help/topics_configure.pl
# covers:    the per-machine update branch - its setting, the pull it drives,
#           and the Dev panel control beside the update cadence

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use Cwd qw(getcwd);
use JawnOSTest;

my $have_git = `git --version 2>/dev/null`;
plan skip_all => 'git is not installed' unless $have_git;

subs::preload($_) for qw(git_repo_update git_origin_has_tree sync_update_branch_get git_watcher_check git_peer_update_best);

# --- the setting -------------------------------------------------------------
# A machine's branch is a setting like its cadence: main is the released code,
# testing is the release candidate and working is the newest tested code. An
# unset or unknown value must fall back to main, never to a branch nobody
# publishes.
sub with_setting {
	my ($value, $code) = @_;
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return undef unless ref $q eq 'HASH' && ($q->{'setting'} // '') eq 'update_branch';
		return $value;
	};
	return $code->();
}

is(with_setting(undef, sub { subs::sync_update_branch_get('test') }), 'main',
	'an unset branch falls back to main');
is(with_setting('main', sub { subs::sync_update_branch_get('test') }), 'main',
	'main is kept as chosen');
is(with_setting('working', sub { subs::sync_update_branch_get('test') }), 'working',
	'working is accepted');
is(with_setting('testing', sub { subs::sync_update_branch_get('test') }), 'testing',
	'testing is accepted');
is(with_setting('feature/x', sub { subs::sync_update_branch_get('test') }), 'main',
	'an unknown branch falls back to main');

# --- the pull ----------------------------------------------------------------
# The watcher must fetch and fast-forward the branch this machine chose. All
# three branches exist on origin; a clone of main learns nothing from testing or
# working unless the branch is named.
my $tmp    = tempdir(CLEANUP => 1);
my $origin = "$tmp/origin.git";
my $seed   = "$tmp/seed";
my $dev    = "$tmp/dev";
my $dev2   = "$tmp/dev2";
my $dev3   = "$tmp/dev3";

sub run {
	my ($cwd, @args) = @_;
	system('git', '-C', $cwd, @args) == 0
		or die "git -C $cwd @args failed\n";
}

sub capture {
	my ($cwd, @args) = @_;
	my $out = `git -C "$cwd" @args 2>&1`;
	chomp $out;
	return $out;
}

run($tmp, 'init', '--bare', '-q', '--initial-branch=main', $origin);
run($tmp, 'clone', '-q', $origin, $seed);
run($seed, 'config', 'user.email', 'test@jawnos.invalid');
run($seed, 'config', 'user.name', 'JawnOS test');

write_file("$seed/VERSION", "0.1.1\n");
write_file("$seed/code.txt", "one\n");
run($seed, 'add', '-A');
run($seed, 'commit', '-qm', 'v0.1.1 - one');
run($seed, 'push', '-q', 'origin', 'main');

run($seed, 'checkout', '-q', '-b', 'testing', 'main');
write_file("$seed/VERSION", "0.1.1.1\n");
write_file("$seed/code.txt", "candidate\n");
run($seed, 'add', '-A');
run($seed, 'commit', '-qm', 'v0.1.1.1 - candidate');
run($seed, 'push', '-q', 'origin', 'testing');

run($seed, 'checkout', '-q', '-b', 'working', 'testing');
write_file("$seed/VERSION", "0.1.2\n");
write_file("$seed/code.txt", "two\n");
run($seed, 'add', '-A');
run($seed, 'commit', '-qm', 'v0.1.2 - two');
run($seed, 'push', '-q', 'origin', 'working');
run($seed, 'checkout', '-q', 'main');

run($tmp, 'clone', '-q', $origin, $dev);
run($tmp, 'clone', '-q', $origin, $dev2);
run($tmp, 'clone', '-q', $origin, $dev3);

my ($st, $out) = subs::git_repo_update({ repo => $dev, branch => 'working' });
is($st, 'updated', 'the chosen branch is the one it fast-forwards') or diag($out);
is(capture($dev, 'rev-parse', 'HEAD'), capture($seed, 'rev-parse', 'working'),
	'HEAD is the working tip');

my ($main_st, $main_out) = subs::git_repo_update({ repo => $dev2, branch => 'main' });
is($main_st, 'current', 'a machine on main is already current, though working is ahead')
	or diag($main_out);
is(capture($dev2, 'rev-parse', 'HEAD'), capture($seed, 'rev-parse', 'main'),
	'and it stays on the main tip');

my ($test_st, $test_out) = subs::git_repo_update({ repo => $dev3, branch => 'testing' });
is($test_st, 'updated', 'a machine on testing fast-forwards the candidate') or diag($test_out);
is(capture($dev3, 'rev-parse', 'HEAD'), capture($seed, 'rev-parse', 'testing'),
	'HEAD is the testing tip, between main and working');

my $working_tree = capture($seed, 'rev-parse', 'working^{tree}');
is(subs::git_origin_has_tree($dev2, $working_tree, 'working'), 1,
	'the working tree is known upstream when the branch is named');
is(subs::git_origin_has_tree($dev2, $working_tree, 'main'), 0,
	'and not on main');

# --- a stale remote-tracking branch cannot read as current -------------------
# The phone is a shallow single-branch clone of main (JawnFirstRun), so a bare
# `git fetch origin` never moves origin/working. It once followed working far
# enough that HEAD and origin/working were the same old commit; after that the
# pull compared HEAD with that stale ref and answered "already up to date" while
# the machine sat versions behind. The pull must fetch the branch it compares.
my $phone = "$tmp/phone";
run($tmp, 'clone', '-q', '--single-branch', '--branch', 'main', $origin, $phone);
is(capture($phone, 'config', 'remote.origin.fetch'), '+refs/heads/main:refs/remotes/origin/main',
	'the phone clone is single-branch main, like JawnFirstRun');
# the branch the phone last followed, recorded as if it had fetched it then
run($phone, 'update-ref', 'refs/remotes/origin/working', capture($phone, 'rev-parse', 'HEAD'));
# working moves on upstream
run($seed, 'checkout', '-q', 'working');
write_file("$seed/VERSION", "0.1.3\n");
write_file("$seed/code.txt", "three\n");
run($seed, 'add', '-A');
run($seed, 'commit', '-qm', 'v0.1.3 - three');
run($seed, 'push', '-q', 'origin', 'working');
run($seed, 'checkout', '-q', 'main');
is(capture($phone, 'rev-parse', 'HEAD'), capture($phone, 'rev-parse', 'origin/working'),
	'the phone starts with HEAD equal to a stale origin/working');
my ($stale_st, $stale_out) = subs::git_repo_update({ repo => $phone, branch => 'working' });
is($stale_st, 'updated', 'a stale origin/working is fetched before the comparison')
	or diag($stale_out);
is(capture($phone, 'rev-parse', 'HEAD'), capture($seed, 'rev-parse', 'working'),
	'and the phone reaches the new working tip');

# The same stale-ref rule applies when a peer's pack is laid over the checkout:
# the synced tree must be compared with the branch the machine follows, not with
# a remote-tracking ref a bare fetch leaves behind.
run($seed, 'checkout', '-q', 'working');
write_file("$seed/VERSION", "0.1.4\n");
write_file("$seed/code.txt", "four\n");
run($seed, 'add', '-A');
run($seed, 'commit', '-qm', 'v0.1.4 - four');
run($seed, 'push', '-q', 'origin', 'working');
run($seed, 'checkout', '-q', 'main');
write_file("$phone/VERSION", "0.1.4\n");
write_file("$phone/code.txt", "four\n");
my ($norm_st, $norm_out) = subs::git_checkout_normalize({ repo => $phone, label => 'sync test', branch => 'working' });
is($norm_st, 'reset', 'a code-synced tree is reset to the branch it follows') or diag($norm_out);
is(capture($phone, 'rev-parse', 'HEAD'), capture($seed, 'rev-parse', 'working'),
	'and the phone is at the new working tip');

# --- a failed peer is named --------------------------------------------------
# The watcher can only report a peer it is handed; best must return the row it
# last tried, not undef.
{
	package FakeRows;
	sub new { bless { rows => $_[1] }, $_[0] }
	sub hashes { $_[0]->{'rows'} }
	package main;

	local *subs::db_select = sub { FakeRows->new([ { hostname => 'Laptop', ip => '10.0.0.3', version => '0.1.2' } ]) };
	local *subs::jawn_version = sub { '0.1.1' };
	local *subs::version_newer = sub { 1 };
	local *subs::version_cmp = sub { 0 };
	local *subs::git_peer_update = sub { ('peer-error', 'http=404') };
	my ($st, $out, $rm) = subs::git_peer_update_best({ repo => '.' });
	is($st, 'peer-error', 'the failed status is returned');
	is($rm && $rm->{'hostname'}, 'Laptop', 'and the peer row it tried is named');
}

# --- the blocked line names the peer ---------------------------------------
# "peer-error, left alone" alone looked like a watcher that was not running.
{
	my $cwd = getcwd();
	chdir($dev) or die "chdir $dev: $!\n";
	local $subs::logfile = "$tmp/watcher.log";
	write_file($subs::logfile, '');
	local $subs::git_watcher_blocked_note = 0;
	local *subs::git_repo_update = sub { ('error', 'no route') };
	local *subs::git_peer_update_best = sub {
		('peer-error', 'manager=https://peer.invalid:45545 http=404',
			{ hostname => 'Laptop', ip => '10.0.0.3' });
	};
	local *subs::sync_update_method_get = sub { 'any' };
	local *subs::sync_update_branch_get = sub { 'main' };
	subs::git_watcher_check();
	chdir($cwd) or die "chdir back: $!\n";
	my $line = read_file("$tmp/watcher.log");
	like($line, qr/git watcher: peer-error, left alone peer=Laptop/,
		'the blocked line names the peer');
	like($line, qr/http=404/, 'and its HTTP verdict');
}

# --- a pull owns the tree: the watcher stands down ---------------------------
# A sync pull runs inside this tree; updating and restarting to load new code
# kills it mid-merge ("interrupted by restart"). While this machine owns a pull
# the watcher leaves the tree alone for this pass, and the next tick picks the
# update up once the pull finishes.
{
	my $cwd = getcwd();
	chdir($dev) or die "chdir $dev: $!\n";
	local $subs::logfile = "$tmp/watcher.log";
	write_file($subs::logfile, '');
	my $pulled = 0;
	local *subs::git_repo_update = sub { $pulled++; ('error', 'no route') };
	local *subs::git_peer_update_best = sub { ('peer-error', 'http=404', { hostname => 'Laptop' }) };
	local *subs::sync_update_method_get = sub { 'any' };
	local *subs::sync_update_branch_get = sub { 'main' };
	local *subs::remote_upgrade_lock_state = sub {
		return { flag => 'running', busy => 1, value => 'running:424242', server_time => 1700000000000, age => 5000 };
	};
	subs::git_watcher_check();
	chdir($cwd) or die "chdir back: $!\n";
	is($pulled, 0, 'no fetch while this machine owns a pull');
	my $standdown = read_file("$tmp/watcher.log");
	like($standdown, qr/git watcher: this machine owns a pull \(running:424242\); standing down/,
		'the stand-down line names the pull marker');
	write_file($subs::logfile, '');
	local *subs::remote_upgrade_lock_state = sub {
		return { flag => '', busy => 0, value => '', server_time => 0, age => 0 };
	};
	chdir($dev) or die "chdir $dev: $!\n";
	subs::git_watcher_check();
	chdir($cwd) or die "chdir back: $!\n";
	is($pulled, 1, 'the next tick without a pull fetches again');
}

# --- the control -------------------------------------------------------------
# The choice lives in the Dev panel beside Check every, is per machine, and the
# watcher and the Update now button both read it.
my $body = read_file("$FindBin::Bin/../templates/configure/device_lister/body.html.ep");
like($body, qr/id="update_branch_select"[^>]*class="update_branch_select"/,
	'the Dev panel has the branch select');
like($body, qr/class="update_branch_select"[^>]*data-device=/, 'it is saved for this machine');
like($body, qr/value="working"/, 'working is offered');
like($body, qr/value="testing"/, 'testing is offered');
like($body, qr/value="main"/, 'and main is offered');
like(read_file("$FindBin::Bin/../templates/configure/device_lister.html.ep"),
	qr/sync_update_branch_get/, 'the page reads the setting');
like(read_file("$FindBin::Bin/../public/js/manager/configure.js"),
	qr/setting: 'update_branch'/, 'the select saves it');
like(read_file("$FindBin::Bin/../lib/JawnOS/Domain/Git.pm"),
	qr/sync_update_branch_get/, 'the watcher follows the machine branch');
like(read_file("$FindBin::Bin/../lib/JawnOS/Domain/Records2.pm"),
	qr/sub sync_update_branch_get/, 'the setting has one reader');
like(read_file("$FindBin::Bin/../lib/JawnOS/Domain/Run.pm"),
	qr/\$branch = \$opts->\{'branch'\} \|\| 'main'/,
	'the pull takes the branch it was given and defaults to main');

done_testing();
