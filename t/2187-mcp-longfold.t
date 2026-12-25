#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl
# covers:    Agent teams runtime wake (board job 00000258, design note 00000081):
#            while a long jawnos_run call blocks, an unread high/emergency note
#            folds into an early return at the await boundary so the leader can
#            act, instead of waiting the full keep-warm slice. The note still
#            rides the normal one-time piggyback on the tool result.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use JSON::PP ();
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;
use Time::HiRes qw(time);

my $root = abs_path("$FindBin::Bin/..");
my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub git_in {
	my ($dir, @args) = @_;
	my $old = Cwd::getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/README", "fixture\n");

sub copy_exe {
	my ($src, $dst) = @_;
	copy($src, $dst) or die "copy $src -> $dst: $!";
	chmod(0755, $dst);
}
copy_exe("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl");
copy_exe("$root/scripts/agent_claim.pl", "$repo/scripts/agent_claim.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";
copy("$root/lib/JawnOS/Domain/ClaimMessages.pm", "$repo/lib/JawnOS/Domain/ClaimMessages.pm")
	or die "copy ClaimMessages.pm: $!";

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'test@example.invalid');
git_in($repo, 'config', 'user.name',  'longfold test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task", '-b', 'agent/task'), 0, 'fixture worktree');

sub mcp_line { return JSON::PP->new->utf8->encode($_[0]) . "\n"; }

sub run_mcp_steps {
	my ($cwd, @requests) = @_;
	my $old = Cwd::getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	binmode($in, ':raw');
	binmode($out, ':raw');
	binmode($err, ':raw');
	my $se = '';
	my @msgs;
	for my $req (@requests) {
		my $line = mcp_line($req);
		my $off = 0;
		while ($off < length $line) {
			my $n = syswrite($in, $line, length($line) - $off, $off);
			die "write mcp request: $!" unless defined $n && $n > 0;
			$off += $n;
		}
		my $buf = '';
		my $sel = IO::Select->new($out, $err);
		while ($buf !~ /\n/) {
			my @ready = $sel->can_read(20);
			die 'timed out waiting for MCP response' unless @ready;
			for my $fh (@ready) {
				my $n = sysread($fh, my $chunk, 65536);
				if (!defined $n || $n == 0) { $sel->remove($fh); next; }
				if (fileno($fh) == fileno($out)) { $buf .= $chunk; }
				else { $se .= $chunk; }
			}
		}
		my $msg = eval { JSON::PP->new->utf8->decode($buf) };
		push @msgs, defined $msg ? $msg : { parse_error => $@ };
	}
	close $in;
	waitpid($pid, 0);
	return ($? >> 8, \@msgs, $se);
}

sub call {
	my ($id, $name, $args) = @_;
	return {
		jsonrpc => '2.0', id => $id, method => 'tools/call',
		params => { name => $name, arguments => $args },
	};
}

# A child writes one high-priority note to the claim's task after 4s, while the
# server's long jawnos_run call is blocked; the fold should wake it early.
my $writer = fork();
die "fork: $!" unless defined $writer;
if (!$writer) {
	sleep 4;
	chdir($repo) or exit 2;
	my $rc = system($^X, "$repo/scripts/agent_claim.pl", 'message',
		'--to', 'foldtask', '--priority', 'high', '--text', 'folded high note');
	exit($rc ? 1 : 0);
}

my $t0 = time();
{
	local $ENV{'JAWNOS_MCP_KEEP_WARM_SECONDS'} = 30;
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		call(1, 'jawnos_claim', {
			action => 'claim', goal => 'fold test', task => 'foldtask',
			paths => [ 'lib/Fold.pm' ], worktree => 'task', scope => 'foldscopeA',
		}),
		call(2, 'jawnos_run', { command => 'sleep 15', scope => 'foldscopeA' }),
	);
	my $elapsed = time() - $t0;
	is($code, 0, 'MCP session exits 0') or diag("stderr: $err");
	my $claim = $msgs->[0]{result}{content}[0]{text} // '';
	is($msgs->[0]{result}{isError}, 0, 'claim succeeds') or diag($claim);
	like($claim, qr/claimed \d+/, 'claim gets an id');
	my $run = $msgs->[1]{result}{content}[0]{text} // '';
	is($msgs->[1]{result}{isError}, 0, 'long run result is not an error') or diag($run);
	like($run, qr/still running/, 'the long call yielded instead of blocking to the end');
	like($run, qr/unread high-priority message/, 'the high note folded into the early return');
	like($run, qr/folded high note/, 'the folded note carries its text');
	cmp_ok($elapsed, '<', 18, "the call returned early at the await boundary ({elapsed}s < 30s slice)");
}

waitpid($writer, 0);
is($? >> 8, 0, 'the concurrent message writer succeeded');

done_testing();
