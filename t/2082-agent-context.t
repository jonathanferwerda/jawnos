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
use JSON::PP ();
my @args = @ARGV;
if (my $log = $ENV{TESTS_LOG}) {
	open(my $fh, '>>', $log) or die "open $log: $!";
	print $fh join("\0", @args), "\n";
	close $fh;
}
print JSON::PP->new->utf8->canonical->encode({
	tests => ['t/one.t', 't/two.t'],
	unmapped => ['lib/Other.pm'],
}), "\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/tests_for.pl");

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

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'test@example.com');
git_in($repo, 'config', 'user.name', 'Test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');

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
local $ENV{HELP_LOG} = $help_log;
local $ENV{TESTS_LOG} = $tests_log;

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
	  params => { name => 'jawnos_tests', arguments => { paths => ['lib/Thing.pm', '.worktrees/task/lib/Other.pm'] } } },
	{ jsonrpc => '2.0', id => 8, method => 'tools/call',
	  params => { name => 'jawnos_tests', arguments => { paths => [] } } },
	{ jsonrpc => '2.0', id => 9, method => 'tools/call',
	  params => { name => 'jawnos_tests', arguments => { paths => ['-x'] } } },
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
like($ttext, qr/^t\/one\.t$/m, 'jawnos_tests lists the first test');
like($ttext, qr/^t\/two\.t$/m, 'jawnos_tests lists the second test');
like($ttext, qr/unmapped .*lib\/Other\.pm/, 'jawnos_tests names the unclaimed path');
like(read_raw($tests_log), qr/--json\0--files\0lib\/Thing\.pm\0lib\/Other\.pm/s,
	'jawnos_tests strips the worktree prefix and passes the paths');

ok($msgs->[7]{error}, 'empty paths is a JSON-RPC error');
is($msgs->[7]{error}{code}, -32602, 'empty paths is -32602');
ok($msgs->[8]{error}, 'a path starting with - is a JSON-RPC error');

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

done_testing();
