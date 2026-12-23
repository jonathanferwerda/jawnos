#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl docs/agent-write-mcp.md
# covers:    jawnos_help wraps scripts/agent_help.pl for app facts and schemas,
#           jawnos_tests wraps scripts/tests_for.pl for the tests claiming paths,
#           both filter output and reject bad arguments.

use strict;
use warnings;
use utf8;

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

my $root = abs_path("$FindBin::Bin/..");
my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib", "$repo/lib/JawnOS/Domain");

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub read_raw {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $d = <$fh>;
	close $fh;
	return defined $d ? $d : '';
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
put_file("$repo/lib/Thing.pm", "package Thing;\nsub thing {\n\treturn 1;\n}\nsub other {\n\treturn 2;\n}\n");
copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
	or die "copy agent_write_mcp.pl: $!";
chmod(0755, "$repo/scripts/agent_write_mcp.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";

put_file("$repo/scripts/agent_help.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
my @args = @ARGV;
if (my $log = $ENV{HELP_LOG}) {
	open(my $fh, '>>', $log) or die "open $log: $!";
	print $fh join("\0", @args), "\n";
	close $fh;
}
print "fake brief: ", join(' ', @args), "\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/agent_help.pl");

put_file("$repo/scripts/tests_for.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
use Cwd ();
use JSON::PP ();
my @args = @ARGV;
if (my $log = $ENV{TESTS_LOG}) {
	open(my $fh, '>>', $log) or die "open $log: $!";
	print $fh join("\0", Cwd::getcwd(), @args), "\n";
	close $fh;
}
my $fail = grep { $_ eq 'lib/Fail.pm' } @args;
my $empty = grep { $_ eq 'lib/Empty.pm' } @args;
my $leak = grep { /email_leak/ } @args;
print JSON::PP->new->utf8->canonical->encode({
	tests => $fail ? ['t/fail.t'] : $empty ? [] : ['t/one.t', 't/two.t'],
	unmapped => $empty ? [] : $leak ? ['lib/testing@example.com.pm'] : ['lib/Other.pm'],
	deferred => [],
}), "\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/tests_for.pl");
put_file("$repo/scripts/run_tests.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
use Cwd ();
my @args = @ARGV;
if (my $log = $ENV{RUN_LOG}) {
	open(my $fh, '>>', $log) or die "open $log: $!";
	print $fh join("\0", Cwd::getcwd(), @args), "\n";
	close $fh;
}
if (grep { $_ eq 't/fail.t' } @args) {
	print "not ok 1 - boom\n";
	print "Result: FAIL (1 test file(s))\n";
	exit 1;
}
print "2 files, 2 assertions, 0.1 s wallclock (HEAD fake)\n";
print "Result: PASS\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/run_tests.pl");

put_file("$repo/scripts/where.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
my @a = @ARGV;
if (@a >= 2 && $a[0] eq '--outline') {
	print "2\tsub thing\n5\tsub other\n";
	exit 0;
}
if (@a && $a[0] eq 'dupe') {
	print "lib/Thing.pm:2\nlib/Other.pm:5\n";
	exit 0;
}
if (@a && $a[0] eq 'missing') {
	warn "where: no missing\n";
	exit 1;
}
if (@a && $a[0] eq 'thing') {
	print "lib/Thing.pm:2\n";
	exit 0;
}
print "lib/Thing.pm:2\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/where.pl");
put_file("$repo/lib/Other.pm", "package Other;\nsub other {\n\t1;\n}\n");
put_file("$repo/lib/Names.txt", "Will met Jordan about a secret condition\n");

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'test@example.com');
git_in($repo, 'config', 'user.name', 'Test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '-q', '-b', 'task', "$repo/.worktrees/task", 'working'), 0, 'task worktree created');
put_file("$repo/.worktrees/task/scripts/tests_for.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
use Cwd ();
use JSON::PP ();
my @args = @ARGV;
if (my $log = $ENV{TESTS_LOG}) {
	open(my $fh, '>>', $log) or die "open $log: $!";
	print $fh join("\0", Cwd::getcwd(), @args), "\n";
	close $fh;
}
print JSON::PP->new->utf8->canonical->encode({
	tests => ['t/' . ((Cwd::getcwd() =~ m{/([^/]+)$}) ? $1 : 'task') . '.t'],
	unmapped => [],
	deferred => [],
}), "\n";
exit 0;
FAKE
chmod(0755, "$repo/.worktrees/task/scripts/tests_for.pl");

sub mcp_line {
	return JSON::PP->new->utf8->encode($_[0]) . "\n";
}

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
		if (ref $req eq 'CODE') { $req->(); next; }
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
				if (fileno($fh) == fileno($out)) { $buf .= $chunk }
				else { $se .= $chunk }
			}
		}
		my $msg = eval { JSON::PP->new->utf8->decode($buf) };
		push @msgs, defined $msg ? $msg : { parse_error => $@ };
	}
	close $in;
	my $sel = IO::Select->new($out, $err);
	while ($sel->count) {
		for my $fh ($sel->can_read(10)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			$se .= $chunk if fileno($fh) == fileno($err);
		}
	}
	waitpid($pid, 0);
	return ($? >> 8, \@msgs, $se);
}

my $help_log = "$tmp/help.log";
my $tests_log = "$tmp/tests.log";
my $run_log = "$tmp/run.log";
local $ENV{HELP_LOG} = $help_log;
local $ENV{TESTS_LOG} = $tests_log;
local $ENV{RUN_LOG} = $run_log;

my ($code, $msgs, $err) = run_mcp_steps($repo,
	{ jsonrpc => '2.0', id => 1, method => 'tools/call',
	  params => { name => 'jawnos_help', arguments => { app => 'budget' } } },
	{ jsonrpc => '2.0', id => 2, method => 'tools/call',
	  params => { name => 'jawnos_help', arguments => { app => 'budget', schema => 'devices', routes => JSON::PP::true() } } },
	{ jsonrpc => '2.0', id => 3, method => 'tools/call',
	  params => { name => 'jawnos_help', arguments => { schema => 'all' } } },
	{ jsonrpc => '2.0', id => 4, method => 'tools/call',
	  params => { name => 'jawnos_help', arguments => { app => '-bad' } } },
	{ jsonrpc => '2.0', id => 5, method => 'tools/call',
	  params => { name => 'jawnos_help', arguments => { app => '../etc' } } },
	{ jsonrpc => '2.0', id => 6, method => 'tools/call',
	  params => { name => 'jawnos_help', arguments => {} } },
	{ jsonrpc => '2.0', id => 7, method => 'tools/call',
	  params => { name => 'jawnos_tests', arguments => { paths => ['lib/Thing.pm', 'lib/Other.pm'] } } },
	{ jsonrpc => '2.0', id => 8, method => 'tools/call',
	  params => { name => 'jawnos_tests', arguments => { paths => [] } } },
	{ jsonrpc => '2.0', id => 9, method => 'tools/call',
	  params => { name => 'jawnos_tests', arguments => { paths => ['-x'] } } },
	{ jsonrpc => '2.0', id => 10, method => 'tools/call',
	  params => { name => 'jawnos_tests', arguments => { paths => ['lib/email_leak.pm'] } } },
	{ jsonrpc => '2.0', id => 11, method => 'tools/call',
	  params => { name => 'jawnos_tests', arguments => { cwd => 'lib/testing@example.com' } } },
);
is($code, 0, 'context helper MCP session exits 0') or diag("stderr: $err");

is($msgs->[0]{result}{isError}, 0, 'help app call is not an error');
like($msgs->[0]{result}{content}[0]{text} // '', qr/fake brief: budget/, 'jawnos_help returns the brief');
like(read_raw($help_log), qr/^budget$/m, 'jawnos_help passes the app to agent_help.pl');

is($msgs->[1]{result}{isError}, 0, 'help with schema and routes is not an error');
like(read_raw($help_log), qr/--schema=devices\0--routes\0budget/s, 'schema and routes flags reach agent_help.pl');

is($msgs->[2]{result}{isError}, 0, 'schema-only help is not an error');
like($msgs->[2]{result}{content}[0]{text} // '', qr/fake brief: --schema/, 'schema-only help runs --schema without an app');

ok($msgs->[3]{error}, 'an app starting with - is a JSON-RPC error');
is($msgs->[3]{error}{code}, -32602, 'bad app name is -32602');
ok($msgs->[4]{error}, 'an app with .. is a JSON-RPC error');
ok($msgs->[5]{error}, 'help with no arguments is a JSON-RPC error');

is($msgs->[6]{result}{isError}, 0, 'tests call is not an error');
my $ttext = $msgs->[6]{result}{content}[0]{text} // '';
like($ttext, qr/tests for 2 path\(s\) \(2\):/, 'jawnos_tests reports the path and test counts');
like($ttext, qr/^root: primary checkout$/m, 'jawnos_tests names the checkout root');
like($ttext, qr/^t\/one\.t$/m, 'jawnos_tests lists the first test');
like($ttext, qr/^t\/two\.t$/m, 'jawnos_tests lists the second test');
like($ttext, qr/unmapped .*lib\/Other\.pm/, 'jawnos_tests names the unclaimed path');
like(read_raw($tests_log), qr/\Q$repo\E\0--json\0--gate\0--files\0lib\/Thing\.pm\0lib\/Other\.pm/s,
	'jawnos_tests passes the paths in the primary checkout');

ok($msgs->[7]{error}, 'empty paths is a JSON-RPC error');
is($msgs->[7]{error}{code}, -32602, 'empty paths is -32602');
ok($msgs->[8]{error}, 'a path starting with - is a JSON-RPC error');
my $leak_text = $msgs->[9]{result}{content}[0]{text} // '';
is($msgs->[9]{result}{isError}, 0, 'tests with an email-named unmapped path succeeds');
unlike($leak_text, qr/testing\@example\.com/, 'tests output hides an email in an unmapped path');
like($leak_text, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'and shows the email placeholder');
ok($msgs->[10]{error}, 'an email-named cwd that is not a folder is an error');
unlike($msgs->[10]{error}{message} // '', qr/testing\@example\.com/, 'the tests cwd error hides an email in the path');
like($msgs->[10]{error}{message} // '', qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'and shows the email placeholder');

# --- a worktree's own picker, a cwd, and change selectors -------------------
{
	my $wt_log = "$tmp/tests-wt.log";
	local $ENV{TESTS_LOG} = $wt_log;
	my ($wc, $wmsgs) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 30, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => '.worktrees/task', paths => ['lib/Thing.pm'] } } },
		{ jsonrpc => '2.0', id => 31, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { paths => ['.worktrees/task/lib/Thing.pm'] } } },
		{ jsonrpc => '2.0', id => 32, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => '.worktrees/task' } } },
		{ jsonrpc => '2.0', id => 33, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => '.worktrees/task', range => 'HEAD~1..HEAD' } } },
		{ jsonrpc => '2.0', id => 34, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => '.worktrees/task', staged => JSON::PP::true() } } },
		{ jsonrpc => '2.0', id => 35, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => 'lib', paths => ['.worktrees/task/lib/Thing.pm'] } } },
	);
	is($wc, 0, 'worktree tests session exits 0') or diag("stderr: $err");
	for my $i (0 .. 4) {
		my $text = $wmsgs->[$i]{result}{content}[0]{text} // '';
		like($text, qr/^root: \.worktrees\/task$/m, "tests call $i names the worktree root");
		like($text, qr/^t\/task\.t$/m, "tests call $i uses the worktree's own tests_for");
	}
	my $wtlog = read_raw($wt_log);
	like($wtlog, qr/\Q$repo\E\/\.worktrees\/task\0--json\0--gate\0--files\0lib\/Thing\.pm\n/,
		'cwd runs the worktree picker with the stripped path');
	like($wtlog, qr/\0--json\0--gate\n/, 'a cwd-only call maps that checkout');
	like($wtlog, qr/\0--json\0--gate\0--range\0HEAD~1\.\.HEAD\n/, 'a range reaches the picker');
	like($wtlog, qr/\0--json\0--gate\0--staged\n/, 'a staged selection reaches the picker');
	like($wmsgs->[2]{result}{content}[0]{text} // '', qr/tests for the working tree \(1\):/,
		'a change selection names the working tree');
	ok($wmsgs->[5]{error}, 'a path in another checkout is refused');
	is($wmsgs->[5]{error}{code}, -32602, 'different-checkout path is -32602');
}

# --- a worktree created after the server started, and a ghost folder -----
{
	my $late_log = "$tmp/tests-late.log";
	local $ENV{TESTS_LOG} = $late_log;
	my ($lc, $lmsgs, $lerr) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 50, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => '.worktrees/task', paths => ['lib/Thing.pm'] } } },
		sub {
			# the server is up and has snapshotted its worktree list; the
			# usual agent flow creates its worktree only now
			is(git_in($repo, 'worktree', 'add', '-q', '-b', 'late', "$repo/.worktrees/late", 'working'), 0,
				'late worktree created while the server runs');
			copy("$repo/.worktrees/task/scripts/tests_for.pl", "$repo/.worktrees/late/scripts/tests_for.pl")
				or die "copy late tests_for: $!";
			chmod(0755, "$repo/.worktrees/late/scripts/tests_for.pl");
			make_path("$repo/.worktrees/ghost");
		},
		{ jsonrpc => '2.0', id => 51, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => '.worktrees/late', paths => ['lib/Thing.pm'] } } },
		{ jsonrpc => '2.0', id => 52, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { paths => ['.worktrees/late/lib/Thing.pm'] } } },
		{ jsonrpc => '2.0', id => 53, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => '.worktrees/ghost', paths => ['lib/Thing.pm'] } } },
	);
	is($lc, 0, 'late worktree session exits 0') or diag("stderr: $lerr");
	my $first = $lmsgs->[0]{result}{content}[0]{text} // '';
	like($first, qr/^root: \.worktrees\/task$/m, 'the first call names the pre-existing worktree');
	for my $i (1, 2) {
		my $text = $lmsgs->[$i]{result}{content}[0]{text} // '';
		like($text, qr/^root: \.worktrees\/late$/m, "late worktree call $i names the late worktree, not the primary");
		like($text, qr/^t\/late\.t$/m, "late worktree call $i uses the late worktree's own tests_for");
	}
	like(read_raw($late_log), qr/\Q$repo\E\/\.worktrees\/late\0--json\0--gate\0--files\0lib\/Thing\.pm\n/,
		'the late worktree picker ran in the late worktree');
	ok($lmsgs->[3]{error}, 'an unregistered .worktrees folder as cwd is refused, not the primary');
	is($lmsgs->[3]{error}{code}, -32602, 'ghost cwd is -32602');
	like($lmsgs->[3]{error}{message} // '', qr/no such worktree: \.worktrees\/ghost/, 'and names the ghost folder');
}

# --- run: pass, fail, no tests, and argument checks --------------------------
{
	local $ENV{TESTS_LOG} = "$tmp/tests-run.log";
	my ($rc, $rmsgs) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 40, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => '.worktrees/task', paths => ['lib/Thing.pm'], run => JSON::PP::true() } } },
		{ jsonrpc => '2.0', id => 41, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { paths => ['lib/Fail.pm'], run => JSON::PP::true() } } },
		{ jsonrpc => '2.0', id => 42, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { paths => ['lib/Empty.pm'], run => JSON::PP::true() } } },
		{ jsonrpc => '2.0', id => 43, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { run => 'yes' } } },
		{ jsonrpc => '2.0', id => 44, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { paths => ['lib/Thing.pm'], staged => JSON::PP::true() } } },
		{ jsonrpc => '2.0', id => 45, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { range => '--output=/tmp/x' } } },
		{ jsonrpc => '2.0', id => 46, method => 'tools/call',
		  params => { name => 'jawnos_tests', arguments => { cwd => 'nope' } } },
	);
	is($rc, 0, 'tests run session exits 0') or diag("stderr: $err");
	is($rmsgs->[0]{result}{isError}, 0, 'a passing run is not an error');
	my $rp = $rmsgs->[0]{result}{content}[0]{text} // '';
	like($rp, qr/^root: \.worktrees\/task$/m, 'the run names the worktree root');
	like($rp, qr/selected 1 test\(s\)/, 'the run reports the selection');
	like($rp, qr/^\s+t\/task\.t$/m, 'and lists the test it ran');
	like($rp, qr/Result: PASS/, 'and returns the runner summary');
	like(read_raw($run_log), qr/\Q$repo\E\/\.worktrees\/task\0--quiet\0t\/task\.t\n/,
		'the runner ran in the worktree with --quiet');

	is($rmsgs->[1]{result}{isError}, 1, 'a failing run is a tool error');
	my $rf = $rmsgs->[1]{result}{content}[0]{text} // '';
	like($rf, qr/not ok 1 - boom/, 'a failure includes the failing assertion');
	like($rf, qr/Result: FAIL/, 'and the runner result line');

	is($rmsgs->[2]{result}{isError}, 0, 'an empty selection is not an error');
	like($rmsgs->[2]{result}{content}[0]{text} // '', qr/no test needs to run for this change/,
		'and says nothing needs to run');

	ok($rmsgs->[3]{error}, 'a non-boolean run is a JSON-RPC error');
	is($rmsgs->[3]{error}{code}, -32602, 'non-boolean run is -32602');
	ok($rmsgs->[4]{error}, 'paths with staged is a JSON-RPC error');
	ok($rmsgs->[5]{error}, 'a range starting with - is a JSON-RPC error');
	ok($rmsgs->[6]{error}, 'a missing cwd is a JSON-RPC error');
	like($rmsgs->[6]{error}{message} // '', qr/not a folder/, 'and says it is not a folder');
}

# --- read by symbol: one call returns the declaration body ------------------
my ($rc, $rmsgs) = run_mcp_steps($repo,
	{ jsonrpc => '2.0', id => 10, method => 'tools/call',
	  params => { name => 'jawnos_read', arguments => { path => 'lib/Thing.pm', symbol => 'thing' } } },
	{ jsonrpc => '2.0', id => 11, method => 'tools/call',
	  params => { name => 'jawnos_read', arguments => { symbol => 'thing' } } },
	{ jsonrpc => '2.0', id => 12, method => 'tools/call',
	  params => { name => 'jawnos_read', arguments => { path => 'lib/Thing.pm', symbol => 'nope' } } },
	{ jsonrpc => '2.0', id => 13, method => 'tools/call',
	  params => { name => 'jawnos_read', arguments => { symbol => 'bad-name' } } },
	{ jsonrpc => '2.0', id => 14, method => 'tools/call',
	  params => { name => 'jawnos_read', arguments => { symbol => 'dupe' } } },
	{ jsonrpc => '2.0', id => 15, method => 'tools/call',
	  params => { name => 'jawnos_read', arguments => {} } },
);
is($rc, 0, 'symbol read session exits 0') or diag("stderr: $err");
is($rmsgs->[0]{result}{isError}, 0, 'path + symbol read succeeds');
my $sym0 = $rmsgs->[0]{result}{content}[0]{text} // '';
like($sym0, qr/^2\tsub thing \{/m, 'the symbol body starts at its declaration line with a line number');
like($sym0, qr/^4\t\}/m, 'and includes the closing line');
unlike($sym0, qr/sub other/, 'and stops before the next declaration');
is($rmsgs->[1]{result}{isError}, 0, 'symbol alone resolves a single hit');
like($rmsgs->[1]{result}{content}[0]{text} // '', qr/^2\tsub thing \{/m, 'and reads the same body');
is($rmsgs->[2]{result}{isError}, 1, 'an unknown symbol is a tool error');
like($rmsgs->[2]{result}{content}[0]{text} // '', qr/not a declaration.*Outline symbols: thing, other.*jawnos_where/s,
	'the error names the outline symbols and points at jawnos_where');
ok($rmsgs->[3]{error}, 'a bogus symbol name is a JSON-RPC error');
is($rmsgs->[3]{error}{code}, -32602, 'bogus symbol name is -32602');
is($rmsgs->[4]{result}{isError}, 1, 'a symbol matching several files is a tool error');
like($rmsgs->[4]{result}{content}[0]{text} // '', qr/matches 2 files.*Pass path/s,
	'and it lists candidates and asks for path');
ok($rmsgs->[5]{error}, 'a read with neither path nor symbol is a JSON-RPC error');
is($rmsgs->[5]{error}{code}, -32602, 'missing path/symbol is -32602');

# --- compiled term matchers in a shared privacy state -----------------------
{
	local $ENV{JAWNOS_PRIVACY_NAMES} = 'Will,Jordan';
	local $ENV{JAWNOS_PRIVACY_SENSITIVE} = 'secret condition';
	my ($nc, $nmsgs, $nerr) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 70, method => 'tools/call',
		  params => { name => 'jawnos_read', arguments => { path => 'lib/Names.txt' } } },
	);
	is($nc, 0, 'a server with case-sensitive names and sensitive terms exits 0') or diag("stderr: $nerr");
	is($nmsgs->[0]{result}{isError}, 0, 'read with a shared privacy state succeeds');
	my $ntext = $nmsgs->[0]{result}{content}[0]{text} // '';
	unlike($ntext, qr/Will|Jordan|secret condition/, 'shared state hides names and sensitive terms');
	like($ntext, qr/\[\[CUSTOM_\d+\]\]/, 'with a custom placeholder');
	like($ntext, qr/\[\[SENSITIVE_\d+\]\]/, 'and a sensitive placeholder');
}

# --- a serve-capable agent_help worker answers both calls without a new boot --
{
	put_file("$repo/scripts/agent_help.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP ();
my @a = @ARGV;
my ($serve, $sock) = (0, '');
for my $i (0 .. $#a) {
	$serve = 1 if $a[$i] eq '--serve';
	$sock = $a[$i + 1] if $a[$i] eq '--socket' && $i < $#a;
}
if ($serve && length $sock) {
	if (my $log = $ENV{AW_HELP_BOOTS}) {
		open my $fh, '>>', $log or die $!;
		print $fh "$$\n";
		close $fh;
	}
	require IO::Socket::UNIX;
	require Socket;
	unlink $sock if -e $sock;
	my $server = IO::Socket::UNIX->new(Type => Socket::SOCK_STREAM(), Local => $sock, Listen => 8) or exit 1;
	my $J = JSON::PP->new->utf8->canonical;
	while (my $c = $server->accept()) {
		binmode($c, ':raw');
		my $line = <$c>;
		last unless defined $line;
		my $req = eval { $J->decode($line) } || {};
		my $out = 'fake serve brief: ' . join(' ', @{ $req->{argv} || [] }) . "\n";
		print $c $J->encode({ ok => 1, code => 0, out => $out, err => '' }), "\n";
		close $c;
	}
	exit 0;
}
print "one-shot\n";
exit 0;
FAKE
	chmod(0755, "$repo/scripts/agent_help.pl");
	my $boots = "$tmp/help-boots.log";
	unlink $boots;
	local $ENV{AW_HELP_BOOTS} = $boots;
	my ($hc, $hm, $herr) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 90, method => 'initialize', params => { protocolVersion => '2025-03-26', clientInfo => { name => 'zed' } } },
		{ jsonrpc => '2.0', id => 91, method => 'tools/call', params => { name => 'jawnos_help', arguments => { app => 'budget' } } },
		{ jsonrpc => '2.0', id => 92, method => 'tools/call', params => { name => 'jawnos_help', arguments => { schema => 'devices' } } },
	);
	is($hc, 0, 'the help-worker session exits 0') or diag("stderr: $herr");
	like($hm->[1]{result}{content}[0]{text} // '', qr/fake serve brief: budget/, 'the worker answers the first help call');
	like($hm->[2]{result}{content}[0]{text} // '', qr/fake serve brief: --schema=devices/, 'and the second help call');
	my @boots;
	if (open my $bfh, '<', $boots) {
		@boots = grep { /\S/ } <$bfh>;
		close $bfh;
	}
	is(scalar(@boots), 1, 'one persistent help worker serves both calls');
}

done_testing();
