#!/usr/bin/perl
# tests-for: scripts/agent_write.pl scripts/agent_write_mcp.pl docs/agent-write-mcp.md .agents/skills/agent-write/SKILL.md AGENTS.md
# covers:    scripts/agent_write.pl writes and patches inside a worktree from the
#           path shape agents use (jawnos/.worktrees/<task>/...), refuses a
#           primary-checkout source write, rolls a broken syntax write back, and
#           prints the tests/help/follow-up hints; the agent-write skill exists.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Basename qw(dirname);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Fcntl qw(:DEFAULT :flock);
use FindBin;
use IO::Select;
use JSON::PP ();
use Digest::SHA qw(sha256_hex);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

# An agent shell exports JAWNOS_AGENT; the MCP server derives its own label from
# initialize clientInfo, so a test run inside an agent must not inherit it.
delete $ENV{'JAWNOS_AGENT'};

my $skill = "$root/.agents/skills/agent-write/SKILL.md";
ok(-f $skill, 'the agent-write skill exists');
open(my $sfh, '<:raw', $skill) or die "open $skill: $!";
my $skill_text = do { local $/; <$sfh> };
close $sfh;
like($skill_text, qr/^---\nname: agent-write\n/s, 'skill frontmatter names agent-write');
like($skill_text, qr{scripts/agent_write\.pl}, 'skill names the write tool');

my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
my $wt = "$repo/.worktrees/task";
make_path("$repo/scripts", "$repo/lib", "$repo/lib/JawnOS/Domain", "$repo/t");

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
	my $old = getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/lib/Thing.pm", "package Thing;\nsub thing {\n\treturn 'thing';\n}\n1;\n");
put_file("$repo/lib/Other.pm", "package Other;\n1;\n");
copy("$root/scripts/agent_write.pl", "$repo/scripts/agent_write.pl")
	or die "copy agent_write.pl: $!";
chmod(0755, "$repo/scripts/agent_write.pl");
copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
	or die "copy agent_write_mcp.pl: $!";
chmod(0755, "$repo/scripts/agent_write_mcp.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";
copy("$root/lib/JawnOS/DB.pm", "$repo/lib/JawnOS/DB.pm")
	or die "copy DB.pm: $!";
put_file("$repo/scripts/tests_for.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP ();
my @args = @ARGV;
if (my $log = $ENV{AW_TESTS_FOR_LOG}) {
	open(my $fh, '>>', $log) or die "open $log: $!";
	print $fh join(' ', @args), "\n";
	close $fh;
}
my @rels;
for (my $i = 0; $i < @args; $i++) {
	if ($args[$i] eq '--files') { push @rels, @args[$i + 1 .. $#args]; last; }
}
my @tests = ();
if (grep { /NoTest/ } @rels) {
	@tests = ();
}
elsif (grep { /ManyTests/ } @rels) {
	@tests = map { "t/many-$_.t" } 1 .. 25;
}
else {
	push @tests, 't/fake-things.t';
	push @tests, 't/fake-other.t' if grep { /BatchB/ } @rels;
}
my @unmapped = grep { /GateNote/ } @rels;
my @deferred = @unmapped ? ('t/99-untested.t') : ();
print JSON::PP->new->utf8->canonical->encode({
	tests => \@tests,
	unmapped => \@unmapped,
	deferred => \@deferred,
	gate => 1,
}), "\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/tests_for.pl");
put_file("$repo/scripts/run_tests.pl", <<'FAKE');
#!/usr/bin/perl
if (my $log = $ENV{AW_TEST_LOG}) {
	open(my $fh, '>>', $log) or die "open $log: $!";
	print $fh join(' ', @ARGV) . "\n";
	close $fh;
}
my $mode = $ENV{AW_TEST_MODE} // 'pass';
if ($mode eq 'fail') {
	print "1..80\n";
	for my $i (1..80) {
		print "not ok $i - fake failure $i\n";
	}
	exit 1;
}
print "1..1\n";
print "ok 1 - fake pass\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/run_tests.pl");
put_file("$repo/scripts/where.pl", "#!/usr/bin/perl\nprint \"named by help::things perl/help/topics_things.pl:12\\n\";\nprint \"agent=\" . (defined \$ENV{'JAWNOS_AGENT'} ? \$ENV{'JAWNOS_AGENT'} : '') . \"\\n\";\n");
chmod(0755, "$repo/scripts/where.pl");
put_file("$repo/scripts/code_index.pl", <<'FAKE');
#!/usr/bin/perl
use JSON::PP ();
my @args = @ARGV;
my $json = JSON::PP->new->utf8->canonical;
my $logline = sub {
	my ($text) = @_;
	return unless defined $text;
	if (my $log = $ENV{AW_CODE_INDEX_LOG}) {
		open(my $fh, '>>', $log) or die "open $log: $!";
		print $fh $text, "\n";
		close $fh;
	}
};
my $serve = grep { $_ eq '--serve' } @args;
my $sock = '';
for my $i (0 .. $#args) { $sock = $args[$i + 1] if $args[$i] eq '--socket' && $i < $#args; }
if ($serve && length $sock) {
	require IO::Socket::UNIX;
	require Socket;
	unlink $sock if -e $sock;
	my $server = IO::Socket::UNIX->new(Type => Socket::SOCK_STREAM(), Local => $sock, Listen => 8) or exit 1;
	while (my $client = $server->accept()) {
		binmode($client, ':raw');
		my $line = <$client>;
		last unless defined $line;
		my $req = eval { $json->decode($line) } || {};
		my @r = ('--query', $req->{query} // '', '--limit', $req->{limit} // '');
		if (ref $req->{paths} eq 'ARRAY' && @{ $req->{paths} }) {
			push @r, '--paths', join(',', @{ $req->{paths} });
		}
		$logline->(join("\0", @r));
		print $client $json->encode({ ok => 1, model => 'fake', matches => [] }), "\n";
		close $client;
	}
	exit 0;
}
$logline->(join("\0", @args));
print $json->encode({ ok => 1, model => 'fake', matches => [] }), "\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/code_index.pl");

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'test@example.com');
git_in($repo, 'config', 'user.name', 'Test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '.worktrees/task', '-b', 'agent/task'), 0, 'task worktree created');

sub run_aw {
	my ($cwd, $stdin, @args) = @_;
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write.pl", @args);
	chdir($old);
	print $in $stdin if defined $stdin;
	close $in;
	my $sel = IO::Select->new($out, $err);
	my ($so, $se) = ('', '');
	my $out_fd = fileno($out);
	while ($sel->count) {
		for my $fh ($sel->can_read(10)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) { $so .= $chunk } else { $se .= $chunk }
		}
	}
	waitpid($pid, 0);
	return ($? >> 8, $so, $se);
}
sub run_mcp {
	my ($cwd, $stdin) = @_;
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	{
		local $SIG{PIPE} = 'IGNORE';
		binmode($in, ':raw');
		print $in $stdin if defined $stdin;
		close $in;
	}
	my $sel = IO::Select->new($out, $err);
	my ($so, $se) = ('', '');
	my $out_fd = fileno($out);
	while ($sel->count) {
		for my $fh ($sel->can_read(10)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) { $so .= $chunk } else { $se .= $chunk }
		}
	}
	waitpid($pid, 0);
	my $code = $? >> 8;
	my @msgs;
	for my $line (split /\n/, $so) {
		next unless $line =~ /\S/;
		my $msg = eval { JSON::PP->new->utf8->decode($line) };
		push @msgs, defined $msg ? $msg : { parse_error => $@ };
	}
	return ($code, \@msgs, $se, $so);
}

sub mcp_line {
	return JSON::PP->new->utf8->encode($_[0]) . "\n";
}

sub run_mcp_steps {
	my ($cwd, @requests) = @_;
	my $old = getcwd();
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


# --- whole file in a new worktree path, named the way the editor names it ----
my ($code, $out, $err) = run_aw($repo, "package New;\n1;\n", 'jawnos/.worktrees/task/lib/New.pm');
is($code, 0, 'new file in a worktree writes from the primary cwd')
	or diag("stderr: $err");
like($out, qr/wrote \d+ bytes to jawnos\/\.worktrees\/task\/lib\/New\.pm \(new\)/,
	'names the written worktree path');
like($out, qr/tests: t\/fake-things\.t/, 'prints the tests that observe the file');
like($out, qr/help: .*help::things/, 'prints the help topic lead');
like($out, qr/hint: new file: claim it in a test/, 'reminds about the tests-for claim');
ok(-f "$wt/lib/New.pm", 'the file exists in the worktree');
ok(!-e "$repo/lib/New.pm", 'the primary checkout was not touched');

# agent_write's own CLI output is filtered too
put_file("$wt/lib/LeakOut.pm", "alpha\n");
($code, $out, $err) = run_aw($wt, '[{"old":"alpha","new":"mail jane@example.com"}]', '--patch', 'lib/LeakOut.pm');
is($code, 0, 'a patch carrying a fixture email writes');
unlike($out . $err, qr/jane\@example\.com/, 'agent_write output filters the hunk text');
like($out . $err, qr/\[redacted email\]|\[\[EMAIL_\d+\]\]/, 'with an email label');

# --- patch from the worktree cwd with a worktree-relative path --------------
put_file("$wt/lib/Patch.pm", "alpha\nbeta\nalpha\n");
($code, $out, $err) = run_aw($wt, '[{"old":"alpha","new":"x"}]', '--patch', 'lib/Patch.pm');
isnt($code, 0, 'an ambiguous hunk is refused');
like($err, qr/matched 2 times/, 'names the ambiguous match count');
is(read_raw("$wt/lib/Patch.pm"), "alpha\nbeta\nalpha\n", 'nothing was written on refusal');
($code, $out, $err) = run_aw($wt, '[{"old":"alpha","new":"x","all":true}]', '--patch', 'lib/Patch.pm');
is($code, 0, 'an all hunk patches every match') or diag("stderr: $err");
is(read_raw("$wt/lib/Patch.pm"), "x\nbeta\nx\n", 'every match was replaced');

# --- a missing old text refuses and leaves the file alone -------------------
my $thing = read_raw("$wt/lib/Thing.pm");
($code, $out, $err) = run_aw($wt, '[{"old":"not in the file","new":"x"}]', '--patch', 'lib/Thing.pm');
isnt($code, 0, 'a missing old text is refused');
like($err, qr/not found/, 'names the missing old text');
is(read_raw("$wt/lib/Thing.pm"), $thing, 'the file is unchanged');

# --- append and language modes across python, perl, sh and bash -------------
put_file("$wt/lib/Notes.txt", "first\n");
($code, $out, $err) = run_aw($wt, "second\n", '--append', 'lib/Notes.txt');
is($code, 0, '--append exits 0') or diag("stderr: $err");
is(read_raw("$wt/lib/Notes.txt"), "first\nsecond\n", '--append adds stdin to the end of the file');
($code, $out, $err) = run_aw($wt, "print('hi')\n", '--append', '--lang', 'python', 'lib/CatFirst.py');
is($code, 0, '--append --lang python creates a python script') or diag("stderr: $err");
is(read_raw("$wt/lib/CatFirst.py"), "#!/usr/bin/env python3\nprint('hi')\n", '--lang python adds the shebang to a new file');
($code, $out, $err) = run_aw($wt, "print('more')\n", '--append', '--lang', 'python', 'lib/CatFirst.py');
is($code, 0, '--append --lang python appends to the existing script') or diag("stderr: $err");
is(read_raw("$wt/lib/CatFirst.py"), "#!/usr/bin/env python3\nprint('hi')\nprint('more')\n", 'append keeps the first shebang and adds the new line');
put_file("$wt/lib/CatBad.py", "x = 1\n");
($code, $out, $err) = run_aw($wt, "def broken(:\n", '--append', '--lang', 'python', 'lib/CatBad.py');
isnt($code, 0, 'a broken python append is refused');
like($err, qr/breaks it/, 'the refusal says the write breaks the file');
is(read_raw("$wt/lib/CatBad.py"), "x = 1\n", 'the broken py append restores the previous content');
($code, $out, $err) = run_aw($wt, "echo hi\n", '--lang', 'bash', 'lib/CatOk.bash');
is($code, 0, '--lang bash checks a new bash script') or diag("stderr: $err");
like(read_raw("$wt/lib/CatOk.bash"), qr{\A#!/usr/bin/env bash\n}, 'the bash shebang is added');
($code, $out, $err) = run_aw($wt, "if then\n", '--lang', 'sh', 'lib/CatBad.sh');
isnt($code, 0, 'a broken sh script is refused');
ok(!-f "$wt/lib/CatBad.sh", 'the broken new shell script was removed');
($code, $out, $err) = run_aw($wt, "x = 1\n", '--lang', 'perl', 'lib/CatBadPerl.pl');
isnt($code, 0, 'a broken perl script is refused under --lang perl');
($code, $out, $err) = run_aw($wt, "x\n", '--lang', 'ruby', 'lib/CatRuby.txt');
isnt($code, 0, 'an unknown --lang is refused');
like($err, qr/unknown --lang/, 'the refusal names the language option');
($code, $out, $err) = run_aw($wt, "x\n", '--append', '--patch', 'lib/Notes.txt');
isnt($code, 0, '--append and --patch are mutually exclusive');

# --- primary checkout source writes are refused; gitignored scratch is fine -
($code, $out, $err) = run_aw($wt, "x\n", 'jawnos/lib/Thing.pm');
isnt($code, 0, 'a primary checkout source write is refused');
like($err, qr/primary checkout.*read-only/s, 'names the primary checkout rule');
is(read_raw("$repo/lib/Thing.pm"), $thing, 'the primary file is unchanged');
($code, $out, $err) = run_aw($repo, "scratch\n", '.shots/scratch.txt');
is($code, 0, 'gitignored scratch in the primary is allowed') or diag("stderr: $err");
is(read_raw("$repo/.shots/scratch.txt"), "scratch\n", 'the scratch file was written');

# --- protected paths are refused --------------------------------------------
for my $bad ('.git/config', '.secrets/x', '.shots/ticket.txt', 'config.json') {
	($code, $out, $err) = run_aw($wt, "x\n", $bad);
	isnt($code, 0, "refuses $bad");
	like($err, qr/not allowed/, "$bad is named as not allowed");
	ok(!-e "$wt/$bad", "$bad was not created");
}

# --- syntax check rolls back a broken write ---------------------------------
($code, $out, $err) = run_aw($wt, "package Broken;\nsub {\n", 'lib/Broken.pm');
isnt($code, 0, 'a broken new Perl file is refused');
like($err, qr/breaks it/, 'say the write breaks the file');
ok(!-e "$wt/lib/Broken.pm", 'the new broken file was removed');
($code, $out, $err) = run_aw($wt, "package Thing;\nsub {\n", 'lib/Thing.pm');
isnt($code, 0, 'a broken update is refused');
like($err, qr/restored to its previous content/, 'say the previous content was restored');
is(read_raw("$wt/lib/Thing.pm"), $thing, 'the previous content is intact');

# --- absolute and .worktrees/ paths resolve to the same worktree ------------
($code, $out, $err) = run_aw($repo, "package Abs;\n1;\n", "$wt/lib/Abs.pm");
is($code, 0, 'an absolute worktree path works') or diag("stderr: $err");
ok(-f "$wt/lib/Abs.pm", 'the absolute path wrote the worktree file');
($code, $out, $err) = run_aw($repo, "package Dot;\n1;\n", '.worktrees/task/lib/Dot.pm');
is($code, 0, 'a .worktrees/ prefix works') or diag("stderr: $err");
ok(-f "$wt/lib/Dot.pm", 'the .worktrees/ path wrote the worktree file');

# --- a new Manager helper gets the name-map reminder ------------------------
($code, $out, $err) = run_aw($repo,
	"package Manager;\nsub new_helper_probe {\n\treturn 1;\n}\n1;\n",
	'jawnos/.worktrees/task/lib/JawnOS/Manager/Part99.pm');
is($code, 0, 'a new Manager part writes') or diag("stderr: $err");
like($out, qr/Index\.pm.*Declarations\.pm/s, 'new Manager helper names the name maps');
like($out, qr/\(t\/54\)/, 'and its pin test');

# --- a symlink destination is refused ---------------------------------------
my $has_symlink = eval { symlink('Thing.pm', "$wt/lib/Link.pm") } ? 1 : 0;
SKIP: {
	skip 'symlink is not available', 2 unless $has_symlink;
	($code, $out, $err) = run_aw($wt, "package Link;\n1;\n", 'lib/Link.pm');
	isnt($code, 0, 'writing through a symlink is refused');
	like($err, qr/symlink/, 'names the symlink rule');
}

# --- file mode is preserved --------------------------------------------------
put_file("$wt/lib/Mode.pl", "1;\n");
chmod(0755, "$wt/lib/Mode.pl");
($code, $out, $err) = run_aw($wt, "1;\n", 'lib/Mode.pl');
is($code, 0, 'an existing script updates') or diag("stderr: $err");
is((stat("$wt/lib/Mode.pl"))[2] & 07777, 0755, 'the executable mode is kept');

# --- patch prints bounded hunk context with line numbers ---------------------
put_file("$wt/lib/Hunk.txt", "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n");
($code, $out, $err) = run_aw($wt,
	'[{"old":"line4","new":"FOUR"},{"old":"line8","new":"EIGHT"}]',
	'--patch', 'lib/Hunk.txt');
is($code, 0, 'a multi-edit patch writes') or diag("stderr: $err");
like($out, qr/^>\s*4: FOUR$/m, 'hunk shows the first changed line with its number');
like($out, qr/^>\s*8: EIGHT$/m, 'hunk shows the second changed line with its number');
like($out, qr/^\s+3: line3$/m, 'hunk shows context lines with line numbers');
like($out, qr/^\s+5: line5$/m, 'hunk shows post-change context');

my $big_in = join('', map { "row$_\n" } 1 .. 100);
put_file("$wt/lib/HunkBig.txt", $big_in);
my @big_edits = map { qq({"old":"row$_\\n","new":"ROW $_\\n"}) } 1 .. 80;
my $big_json = '[' . join(',', @big_edits) . ']';
($code, $out, $err) = run_aw($wt, $big_json, '--patch', 'lib/HunkBig.txt');
is($code, 0, 'a large multi-hunk patch writes') or diag("stderr: $err");
like($out, qr/^>\s*1: ROW 1$/m, 'bounded hunk output starts with the first change');
like($out, qr/truncated/, 'oversized hunk output says it was truncated');
my @hunk_lines = grep { /^[ >]\s*\d+: / } split /\n/, $out;
cmp_ok(scalar(@hunk_lines), '<=', 60, 'hunk context output is capped');
cmp_ok(length($out), '<=', 8000, 'total output stays bounded');

# --- --test runs scoped tests and reports pass/fail/none ---------------------
my $test_log = "$tmp/test-run.log";
my $tfor_log = "$tmp/tests-for.log";
{
	local $ENV{AW_TEST_LOG} = $test_log;
	local $ENV{AW_TESTS_FOR_LOG} = $tfor_log;
	local $ENV{AW_TEST_MODE} = 'pass';
	($code, $out, $err) = run_aw($wt, "package T;\n1;\n", '--test', 'lib/TestPass.pm');
	is($code, 0, '--test passes') or diag("stderr: $err\n$out");
	like($out, qr/test: PASS \(1 file\(s\)\)/, '--test prints a PASS summary');
	like($out, qr/tests: t\/fake-things\.t/, 'hints still list the tests');
	my @tfor = grep { length } split /\n/, read_raw($tfor_log);
	is(scalar(@tfor), 1, 'tests_for.pl runs once for hints and --test');
	like($tfor[0] // '', qr/--json --gate --files lib\/TestPass\.pm/,
		'it uses the gate picker and passes the path');
	like(read_raw($test_log), qr/--jobs 2 t\/fake-things\.t/, 'runs run_tests.pl with --jobs 2 and the test');
}
put_file("$wt/lib/TestFail.pm", "package T;\n1;\n");
{
	local $ENV{AW_TEST_MODE} = 'fail';
	($code, $out, $err) = run_aw($wt,
		"package T;\nsub extra { return 2; }\n1;\n", '--test', 'lib/TestFail.pm');
	isnt($code, 0, '--test failure exits non-zero');
	like($out, qr/test: FAIL \(exit 1\)/, '--test prints a FAIL summary');
	like($out, qr/not ok 1 - fake failure 1/, '--test prints failing lines');
	unlike($out, qr/not ok 80 - fake failure 80/, 'failure output is capped');
	my @fail_lines = grep { /^\s+not ok/ } split /\n/, $out;
	cmp_ok(scalar(@fail_lines), '<=', 40, 'failure lines are capped at 40');
	like(read_raw("$wt/lib/TestFail.pm"), qr/sub extra/,
		'a test failure does not roll back the written file');
}
{
	local $ENV{AW_TEST_MODE} = 'pass';
	($code, $out, $err) = run_aw($wt, "package NoTest;\n1;\n", '--test', 'lib/NoTest.pm');
	is($code, 0, '--test with no claimed tests exits 0');
	like($out, qr/test: none claimed \(skipped\)/, '--test says none claimed');
}
{
	local $ENV{AW_TEST_MODE} = 'pass';
	($code, $out, $err) = run_aw($wt, "package GateNote;\n1;\n", '--test', 'lib/GateNote.pm');
	is($code, 0, '--test with gate notes exits 0') or diag("stderr: $err\n$out");
	like($out, qr/^hint: no test claims lib\/GateNote\.pm/m, 'hints name an unmapped path');
	like($out, qr/^hint: deferred to promotion: t\/99-untested\.t$/m, 'hints name a deferred audit');
}
{
	local $ENV{AW_TEST_MODE} = 'pass';
	($code, $out, $err) = run_aw($wt, "package ManyTests;\n1;\n", '--test', 'lib/ManyTests.pm');
	is($code, 0, '--test with many tests exits 0') or diag("stderr: $err\n$out");
	like($out, qr/tests: .*\(\+5 more\)/, 'the tests hint is capped with a count');
	like($out, qr/^hint: test selection has 5 more test\(s\)/m, 'and a hint names the extra tests');
}

# --- --batch writes new and patched files, hunks and union tests -------------
put_file("$wt/lib/BatchB.pm", "one\ntwo\nthree\n");
my $batch_json = JSON::PP->new->encode([
	{ path => 'lib/BatchNew.pm', content => "package BatchNew;\n1;\n" },
	{ path => 'lib/BatchB.pm', edits => [{ old => 'two', new => 'TWO' }] },
]);
my $batch_log = "$tmp/batch-run.log";
{
	local $ENV{AW_TEST_LOG} = $batch_log;
	local $ENV{AW_TEST_MODE} = 'pass';
	($code, $out, $err) = run_aw($wt, $batch_json, '--batch', '--test');
	is($code, 0, '--batch writes multiple files') or diag("stderr: $err\n$out");
	like($out, qr/wrote \d+ bytes to .*BatchNew\.pm \(new\)/, 'batch result line for the new file');
	like($out, qr/patched \d+ bytes to .*BatchB\.pm \(updated\)/, 'batch result line for the patched file');
	like($out, qr/^>\s*2: TWO$/m, 'batch prints bounded hunk context');
	like($out, qr/tests: .*fake-things\.t.*fake-other\.t/, 'batch prints deduped union tests');
	like($out, qr/test: PASS \(2 file\(s\)\)/, 'batch runs the union tests once');
	is(read_raw("$wt/lib/BatchNew.pm"), "package BatchNew;\n1;\n", 'batch new file content');
	is(read_raw("$wt/lib/BatchB.pm"), "one\nTWO\nthree\n", 'batch patched file content');
	my @log_lines = grep { length } split /\n/, read_raw($batch_log);
	is(scalar(@log_lines), 1, 'batch runs run_tests.pl once');
	like($log_lines[0] // '', qr/--jobs 2 t\/fake-things\.t t\/fake-other\.t/,
		'batch passes the union of tests to run_tests.pl');
}

# --- --batch is all-or-nothing on a bad entry -------------------------------
put_file("$wt/lib/BatchKeep.pm", "keep\n");
my $bad_batch = JSON::PP->new->encode([
	{ path => 'lib/BatchGood.pm', content => "package BatchGood;\n1;\n" },
	{ path => 'lib/BatchKeep.pm', edits => [{ old => 'missing text', new => 'x' }] },
]);
($code, $out, $err) = run_aw($wt, $bad_batch, '--batch');
isnt($code, 0, 'batch refuses a bad entry');
like($err, qr/batch entry 1 \(lib\/BatchKeep\.pm\)/, 'names the bad entry index and path');
ok(!-e "$wt/lib/BatchGood.pm", 'no file is written when an entry is invalid');
is(read_raw("$wt/lib/BatchKeep.pm"), "keep\n", 'the existing file is untouched on a bad entry');

# --- --batch rolls back every file when a syntax check fails ----------------
my $syn_old = "package SynOld;\n1;\n";
put_file("$wt/lib/SynOld.pm", $syn_old);
my $syn_batch = JSON::PP->new->encode([
	{ path => 'lib/SynOld.pm', content => "package SynOld;\nsub ok { return 1; }\n1;\n" },
	{ path => 'lib/SynBad.pm', content => "package SynBad;\nsub {\n" },
]);
($code, $out, $err) = run_aw($wt, $syn_batch, '--batch');
isnt($code, 0, 'a batch syntax failure exits non-zero');
like($err, qr/batch entry 1 \(lib\/SynBad\.pm\).*breaks it/s, 'names the failing entry index and path');
is(read_raw("$wt/lib/SynOld.pm"), $syn_old, 'the existing file is restored across the batch');
ok(!-e "$wt/lib/SynBad.pm", 'the new file is removed across the batch');

# --- flag conflict and help text --------------------------------------------
($code, $out, $err) = run_aw($wt, '[]', '--patch', '--batch', 'lib/x.pm');
isnt($code, 0, '--patch and --batch are mutually exclusive');
like($err, qr/mutually exclusive/, 'names the flag conflict');
($code, $out, $err) = run_aw($wt, '', '--help');
is($code, 0, '--help exits 0');
like($out, qr/--batch/, 'help describes --batch');
like($out, qr/--test/, 'help describes --test');
like($out, qr/--diff/, 'help describes --diff');
like($out, qr/--dry-run/, 'help describes --dry-run');

# --- --diff applies a multi-hunk unified diff -------------------------------
my $diff_base = join('', map { "row$_\n" } 1 .. 12);
put_file("$wt/lib/DiffFile.txt", $diff_base);
my $unified = <<'DIFF';
--- a/lib/DiffFile.txt
+++ b/lib/DiffFile.txt
@@ -1,4 +1,4 @@
 row1
-row2
+ROW2
 row3
 row4
@@ -8,5 +8,5 @@
 row8
-row9
+ROW9
 row10
 row11
 row12
DIFF
($code, $out, $err) = run_aw($wt, $unified, '--diff', 'lib/DiffFile.txt');
is($code, 0, '--diff applies a unified diff') or diag("stderr: $err");
is(read_raw("$wt/lib/DiffFile.txt"),
	join('', map { $_ == 2 ? "ROW2\n" : $_ == 9 ? "ROW9\n" : "row$_\n" } 1 .. 12),
	'both hunks were applied');
like($out, qr/patched \d+ bytes to .*DiffFile\.txt \(updated\)/, '--diff reports a patch');

# --- --diff with a bad hunk writes nothing -----------------------------------
put_file("$wt/lib/DiffBad.txt", "keep1\nkeep2\n");
my $bad_diff = <<'DIFF';
--- a/lib/DiffBad.txt
+++ b/lib/DiffBad.txt
@@ -1,2 +1,2 @@
 missing
-keep2
+CHANGED
DIFF
($code, $out, $err) = run_aw($wt, $bad_diff, '--diff', 'lib/DiffBad.txt');
isnt($code, 0, '--diff refuses a hunk that does not match');
is(read_raw("$wt/lib/DiffBad.txt"), "keep1\nkeep2\n", 'nothing was written for a bad diff');
my $malformed_diff = "--- a/lib/DiffBad.txt\n+++ b/lib/DiffBad.txt\nnot a hunk\n";
($code, $out, $err) = run_aw($wt, $malformed_diff, '--diff', 'lib/DiffBad.txt');
isnt($code, 0, '--diff refuses a malformed diff');
like($err, qr/malformed diff/, 'names the malformed diff');
is(read_raw("$wt/lib/DiffBad.txt"), "keep1\nkeep2\n", 'malformed diff leaves the file alone');

# --- --diff conflicts with --patch and --batch -------------------------------
($code, $out, $err) = run_aw($wt, '', '--diff', '--patch', 'lib/DiffBad.txt');
isnt($code, 0, '--diff and --patch are mutually exclusive');
like($err, qr/--diff and --patch are mutually exclusive/, 'names the diff/patch conflict');
($code, $out, $err) = run_aw($wt, '[]', '--diff', '--batch', 'lib/DiffBad.txt');
isnt($code, 0, '--diff and --batch are mutually exclusive');
like($err, qr/--diff and --batch are mutually exclusive/, 'names the diff/batch conflict');

# --- --dry-run shows diffs and writes nothing --------------------------------
put_file("$wt/lib/DryPatch.txt", "one\ntwo\nthree\n");
($code, $out, $err) = run_aw($wt,
	'[{"old":"two","new":"TWO"}]', '--dry-run', '--patch', 'lib/DryPatch.txt');
is($code, 0, '--dry-run --patch exits 0') or diag("stderr: $err");
like($out, qr/^--- a\/lib\/DryPatch\.txt$/m, 'dry-run patch shows the old header');
like($out, qr/^\+\+\+ b\/lib\/DryPatch\.txt$/m, 'dry-run patch shows the new header');
like($out, qr/^@@ /m, 'dry-run patch shows a hunk header');
like($out, qr/^\+TWO$/m, 'dry-run patch shows the added line');
unlike($out, qr/patched \d+ bytes/, 'dry-run patch does not claim a write');
is(read_raw("$wt/lib/DryPatch.txt"), "one\ntwo\nthree\n", 'dry-run patch leaves the file untouched');

($code, $out, $err) = run_aw($wt, "package DryNew;\n1;\n", '--dry-run', 'lib/DryNew.pm');
is($code, 0, '--dry-run new file exits 0') or diag("stderr: $err");
like($out, qr/^--- \/dev\/null$/m, 'dry-run new file uses /dev/null as old');
like($out, qr/^\+\+\+ b\/lib\/DryNew\.pm$/m, 'dry-run new file names the new path');
like($out, qr/^\+package DryNew;$/m, 'dry-run new file shows added lines');
ok(!-e "$wt/lib/DryNew.pm", 'dry-run new file is not created');
($code, $out, $err) = run_aw($wt, "package DryBroken;\nsub {\n", '--dry-run', 'lib/DryBroken.pm');
is($code, 0, 'dry-run skips the syntax check');
ok(!-e "$wt/lib/DryBroken.pm", 'dry-run broken new file is not created');

my $dry_batch = JSON::PP->new->encode([
	{ path => 'lib/DryBatchNew.pm', content => "package DryBatchNew;\n1;\n" },
	{ path => 'lib/DryPatch.txt', edits => [{ old => 'one', new => 'ONE' }] },
]);
($code, $out, $err) = run_aw($wt, $dry_batch, '--batch', '--dry-run');
is($code, 0, '--batch --dry-run exits 0') or diag("stderr: $err");
like($out, qr/^\+\+\+ b\/lib\/DryBatchNew\.pm$/m, 'batch dry-run shows the new file diff');
like($out, qr/^--- a\/lib\/DryPatch\.txt$/m, 'batch dry-run shows the edited file diff');
like($out, qr/^\+ONE$/m, 'batch dry-run shows the edited line');
ok(!-e "$wt/lib/DryBatchNew.pm", 'batch dry-run creates nothing');
is(read_raw("$wt/lib/DryPatch.txt"), "one\ntwo\nthree\n", 'batch dry-run leaves the edited file untouched');

# --- --json single write -----------------------------------------------------
my $jtext = "package JsonNew;\n1;\n";
($code, $out, $err) = run_aw($wt, $jtext, '--json', 'lib/JsonNew.pm');
is($code, 0, '--json write exits 0') or diag("stderr: $err");
is($err, '', '--json write leaves stderr empty');
my $jd = eval { JSON::PP->new->decode($out) };
ok($jd && ref $jd eq 'HASH', '--json write prints one JSON object');
ok($jd && $jd->{'ok'}, '--json write ok is true');
is(scalar(@{ $jd->{'files'} // [] }), 1, '--json write lists one file');
my $jf = $jd->{'files'}[0] // {};
is($jf->{'path'}, 'lib/JsonNew.pm', '--json file path');
like($jf->{'display'}, qr/JsonNew\.pm$/, '--json file display');
is($jf->{'rel'}, 'lib/JsonNew.pm', '--json file rel');
ok($jf->{'new'}, '--json file new is true');
ok($jf->{'changed'}, '--json file changed is true');
is($jf->{'bytes'}, length $jtext, '--json file bytes');
like($jf->{'sha256'}, qr/^[0-9a-f]{64}$/, '--json file sha256 is 64 hex');
is($jf->{'sha256'}, sha256_hex($jtext), '--json file sha256 matches content');
is(ref $jd->{'tests'}, 'ARRAY', '--json tests is an array');
ok(exists $jd->{'diff'}, '--json diff key is present');
ok(!defined $jd->{'diff'}, '--json diff is null for a write');
unlike($out, qr/^wrote /m, '--json output has no human result line');
is(read_raw("$wt/lib/JsonNew.pm"), $jtext, '--json write wrote the file');

# --- --json refusal ----------------------------------------------------------
put_file("$wt/lib/Refuse.txt", "keep\n");
($code, $out, $err) = run_aw($wt, '[{"old":"missing","new":"x"}]', '--json', '--patch', 'lib/Refuse.txt');
isnt($code, 0, '--json refusal exits non-zero');
my $jr = eval { JSON::PP->new->decode($out) };
ok($jr && ref $jr eq 'HASH' && !$jr->{'ok'}, '--json refusal ok is false');
like($jr->{'error'} // '', qr/not found|matched/, '--json refusal names the error');
is($err, '', '--json refusal leaves stderr empty');
is(read_raw("$wt/lib/Refuse.txt"), "keep\n", '--json refusal leaves file unchanged');
($code, $out, $err) = run_aw($wt, '', '--json', '--diff', '--patch', 'lib/Refuse.txt');
isnt($code, 0, '--json conflict exits non-zero');
$jr = eval { JSON::PP->new->decode($out) };
ok($jr && !$jr->{'ok'}, '--json conflict is a JSON refusal');
is($err, '', '--json conflict leaves stderr empty');

# --- --json --batch --test ---------------------------------------------------
my $jb = JSON::PP->new->encode([
	{ path => 'lib/JsonBatchNew.pm', content => "package JsonBatchNew;\n1;\n" },
	{ path => 'lib/Thing.pm', edits => [{ old => "return 'thing';", new => "return 'json';" }] },
	{ path => 'lib/Other.pm', content => "package Other;\n1;\n" },
]);
($code, $out, $err) = run_aw($wt, $jb, '--json', '--batch', '--test');
is($code, 0, '--json --batch --test exits 0') or diag("stderr: $err");
$jd = eval { JSON::PP->new->decode($out) };
ok($jd && $jd->{'ok'}, '--json batch ok is true');
is(scalar(@{ $jd->{'files'} // [] }), 3, '--json batch lists all files including unchanged');
my ($unch) = grep { $_->{'rel'} eq 'lib/Other.pm' } @{ $jd->{'files'} // [] };
ok($unch && !$unch->{'changed'}, '--json batch marks unchanged file changed false');
ok($jd->{'test'} && ref $jd->{'test'} eq 'HASH', '--json batch has a test object');
is($jd->{'test'}{'status'}, 'pass', '--json batch test status is pass');
is($jd->{'test'}{'exit'}, 0, '--json batch test exit is 0');
like(join(' ', @{ $jd->{'test'}{'files'} // [] }), qr/fake-things/, '--json batch test lists observed tests');
is($err, '', '--json batch leaves stderr empty');

# --- --json --dry-run --------------------------------------------------------
put_file("$wt/lib/JsonDry.txt", "one\ntwo\nthree\n");
($code, $out, $err) = run_aw($wt, '[{"old":"two","new":"TWO"}]', '--json', '--dry-run', '--patch', 'lib/JsonDry.txt');
is($code, 0, '--json --dry-run exits 0') or diag("stderr: $err");
$jd = eval { JSON::PP->new->decode($out) };
ok($jd && $jd->{'ok'}, '--json dry-run ok is true');
ok(defined $jd->{'diff'}, '--json dry-run includes diff text');
like($jd->{'diff'} // '', qr/^--- a\/lib\/JsonDry\.txt$/m, '--json dry-run diff has the old header');
like($jd->{'diff'} // '', qr/^\+TWO$/m, '--json dry-run diff has the added line');
is(read_raw("$wt/lib/JsonDry.txt"), "one\ntwo\nthree\n", '--json dry-run leaves file unchanged');
is($err, '', '--json dry-run leaves stderr empty');

# --- --json --test failure ---------------------------------------------------
put_file("$wt/lib/JsonTestFail.pm", "package JsonTestFail;\n1;\n");
$ENV{AW_TEST_MODE} = 'fail';
($code, $out, $err) = run_aw($wt, '[{"old":"1;","new":"1; # fail"}]', '--json', '--patch', '--test', 'lib/JsonTestFail.pm');
delete $ENV{AW_TEST_MODE};
isnt($code, 0, '--json --test failure exits non-zero');
my $jfail = eval { JSON::PP->new->decode($out) };
ok($jfail && ref $jfail eq 'HASH' && !$jfail->{'ok'}, '--json --test failure ok is false');
is(($jfail->{'test'} // {})->{'status'}, 'fail', '--json --test failure reports status fail');
like(join("\n", @{ ($jfail->{'test'} // {})->{'lines'} // [] }), qr/not ok|fake failure/, '--json --test failure includes failing lines');
is($err, '', '--json --test failure leaves stderr empty');

# --- --quiet -----------------------------------------------------------------
make_path("$wt/templates/apps");
put_file("$wt/templates/apps/Quiet.html.ep", "hi\n");
($code, $out, $err) = run_aw($wt, '[{"old":"hi","new":"HI"}]', '--quiet', '--patch', 'templates/apps/Quiet.html.ep');
is($code, 0, '--quiet patch exits 0') or diag("stderr: $err");
like($out, qr/^patched \d+ bytes? to .*Quiet\.html\.ep/m, '--quiet patch keeps the result line');
unlike($out, qr/^hunk /m, '--quiet patch suppresses hunk context');
unlike($out, qr/^tests:/m, '--quiet patch suppresses tests line');
unlike($out, qr/^help:/m, '--quiet patch suppresses help line');
unlike($out, qr/^hint:/m, '--quiet patch suppresses hint line');
is(read_raw("$wt/templates/apps/Quiet.html.ep"), "HI\n", '--quiet patch wrote the change');

put_file("$wt/lib/QuietTest.pm", "package QuietTest;\nsub x { 1 }\n1;\n");
($code, $out, $err) = run_aw($wt, '[{"old":"sub x { 1 }","new":"sub x { 2 }"}]', '--quiet', '--patch', '--test', 'lib/QuietTest.pm');
is($code, 0, '--quiet --test exits 0') or diag("stderr: $err");
like($out, qr/^patched /m, '--quiet --test keeps the result line');
like($out, qr/^test: PASS/m, '--quiet --test keeps the test status line');
unlike($out, qr/^hunk /m, '--quiet --test suppresses hunk context');
unlike($out, qr/^tests:/m, '--quiet --test suppresses tests line');
unlike($out, qr/^help:/m, '--quiet --test suppresses help line');

# --- --help ------------------------------------------------------------------
($code, $out, $err) = run_aw($wt, '', '--help');
is($code, 0, '--help exits 0');
like($out, qr/--json/, '--help mentions --json');
like($out, qr/--quiet/, '--help mentions --quiet');

# --- --expect-sha256 / batch expect_sha256 ----------------------------------
put_file("$wt/lib/Guarded.pm", "package Guarded;\n1;\n");
my $g0 = "package Guarded;\n1;\n";
my $g0_sha = sha256_hex($g0);

($code, $out, $err) = run_aw($wt, "package Guarded;\nsub g { 1 }\n1;\n",
	"--expect-sha256", uc($g0_sha), "lib/Guarded.pm");
is($code, 0, "--expect-sha256 (uppercase hex) writes on a matching hash") or diag("stderr: $err");
my $g1 = "package Guarded;\nsub g { 1 }\n1;\n";
is(read_raw("$wt/lib/Guarded.pm"), $g1, "guarded write updated the file");
like($out, qr/^sha256: \Q@{[sha256_hex($g1)]}\E$/m, "guarded write prints the new sha256 line");

my $before_stale = read_raw("$wt/lib/Guarded.pm");
($code, $out, $err) = run_aw($wt, "changed\n", "--expect-sha256", "0" x 64, "lib/Guarded.pm");
isnt($code, 0, "wrong --expect-sha256 is refused");
like($out . $err, qr/stale write: lib\/Guarded\.pm current sha256 \S+ != expected/, "stale refusal names current and expected hash");
is(read_raw("$wt/lib/Guarded.pm"), $before_stale, "wrong hash leaves the file unchanged");

($code, $out, $err) = run_aw($wt, "package NewGuard;\n1;\n", "--expect-sha256", $g0_sha, "lib/NewGuard.pm");
isnt($code, 0, "--expect-sha256 refuses a missing file");
ok(!-e "$wt/lib/NewGuard.pm", "missing-file refusal writes nothing");
like($out . $err, qr/--expect-sha256 needs an existing file: lib\/NewGuard\.pm/, "missing-file refusal names the file");

my $batch_ok = JSON::PP->new->encode([
	{ path => "lib/Guarded.pm", content => "package Guarded;\nsub g { 2 }\n1;\n", expect_sha256 => sha256_hex($before_stale) },
]);
($code, $out, $err) = run_aw($wt, $batch_ok, "--batch");
is($code, 0, "batch expect_sha256 matching writes") or diag("stderr: $err");
my $g2 = "package Guarded;\nsub g { 2 }\n1;\n";
is(read_raw("$wt/lib/Guarded.pm"), $g2, "batch guarded write updated the file");

put_file("$wt/lib/Untouched.pm", "package Untouched;\n1;\n");
my $before_untouched = read_raw("$wt/lib/Untouched.pm");
my $batch_wrong = JSON::PP->new->encode([
	{ path => "lib/Untouched.pm", content => "package Untouched;\n2;\n" },
	{ path => "lib/Guarded.pm", content => "package Guarded;\nsub g { 3 }\n1;\n", expect_sha256 => "0" x 64 },
]);
($code, $out, $err) = run_aw($wt, $batch_wrong, "--batch");
isnt($code, 0, "batch wrong expect_sha256 is refused");
like($out . $err, qr/batch entry 1 \(lib\/Guarded\.pm\): stale write/, "batch stale refusal names the entry and path");
is(read_raw("$wt/lib/Untouched.pm"), $before_untouched, "batch stale refusal wrote nothing");
is(read_raw("$wt/lib/Guarded.pm"), $g2, "batch stale refusal left the guarded file unchanged");

my $batch_dup = JSON::PP->new->encode([
	{ path => "lib/Untouched.pm", content => "package Untouched;\n3;\n" },
	{ path => "lib/Untouched.pm", content => "package Untouched;\n4;\n" },
]);
($code, $out, $err) = run_aw($wt, $batch_dup, "--batch");
isnt($code, 0, "batch duplicate target path is refused");
like($out . $err, qr/batch entry 1 \(lib\/Untouched\.pm\): duplicate path already named by entry 0/, "batch duplicate names both entries");
is(read_raw("$wt/lib/Untouched.pm"), $before_untouched, "batch duplicate writes nothing");

my $g3 = "package Guarded;\nsub g { 4 }\n1;\n";
($code, $out, $err) = run_aw($wt, $g3, "--json", "--expect-sha256", sha256_hex($g2), "lib/Guarded.pm");
is($code, 0, "--json guarded write succeeds") or diag("stderr: $err");
my $jguarded = eval { JSON::PP->new->decode($out) };
ok($jguarded && $jguarded->{"ok"}, "--json guarded write reports ok");
is(($jguarded->{"files"}[0] // {})->{"sha256"}, sha256_hex($g3), "--json guarded write keeps files[].sha256");
unlike($out, qr/^sha256: /m, "--json guarded write prints no human sha256 line");

($code, $out, $err) = run_aw($wt, "", "--help");
like($out, qr/--expect-sha256/, "--help mentions --expect-sha256");


# --- preflight hard refusals: generated/protected targets -------------------
make_path("$wt/perl/gb", "$wt/docs", "$wt/perl/language");
put_file("$wt/VERSION", "1.0.0\n");
put_file("$wt/docs/CHANGELOG.md", "# changelog\n");
put_file("$wt/perl/gb/app_actions_generated.pl", "# generated\n");
for my $case (
	[ 'perl/gb/app_actions_generated.pl', qr/generated jawncode registry.*jawncode_emit_registry\.pl/, "$wt/perl/gb/app_actions_generated.pl" ],
	[ 'VERSION', qr/version_bump\.pl/, "$wt/VERSION" ],
	[ 'docs/CHANGELOG.md', qr/lander writes docs\/CHANGELOG\.md/, "$wt/docs/CHANGELOG.md" ],
) {
	my ($path, $re, $full) = @$case;
	my $before = read_raw($full);
	($code, $out, $err) = run_aw($wt, "changed content\n", $path);
	isnt($code, 0, "refuses generated/protected target $path");
	like($out . $err, $re, "refusal for $path names the right action");
	is(read_raw($full), $before, "$path is unchanged after refusal");
}

# --- preflight hard refusal: secret literal ---------------------------------
($code, $out, $err) = run_aw($wt, "package Secret;\nmy \$k = 'AKIAABCDEFGHIJKLMNOP';\n1;\n", 'lib/Secret.pm');
isnt($code, 0, 'a secret literal refuses the write');
ok(!-e "$wt/lib/Secret.pm", 'secret refusal creates no file');
like($out . $err, qr/secret literal \(AWS access key\) at line 2; not written/, 'secret refusal names the kind and line');
unlike($out . $err, qr/AKIA/, 'secret refusal never echoes the matched value');

my $batch_secret = JSON::PP->new->encode([
	{ path => 'lib/SecretBatchOk.pm', content => "package SecretBatchOk;\n1;\n" },
	{ path => 'lib/SecretBatchBad.pm', content => "package SecretBatchBad;\nmy \$k = 'AKIAABCDEFGHIJKLMNOP';\n1;\n" },
]);
($code, $out, $err) = run_aw($wt, $batch_secret, '--batch');
isnt($code, 0, 'batch refuses a secret literal');
ok(!-e "$wt/lib/SecretBatchOk.pm", 'batch secret refusal writes no earlier entry');
ok(!-e "$wt/lib/SecretBatchBad.pm", 'batch secret refusal creates no bad entry');
like($out . $err, qr/batch entry 1 \(lib\/SecretBatchBad\.pm\): content looks like a secret literal \(AWS access key\) at line 2/, 'batch secret refusal names the entry, path, kind and line');

# --- preflight hint: new core labels in language catalogs -------------------
put_file("$wt/perl/language/en.pl", "our %lang = (\n\t'new_label' => 'New',\n);\n1;\n");
put_file("$wt/perl/language/fr.pl", "our %lang = (\n);\n1;\n");
($code, $out, $err) = run_aw($wt, "package LangDemo;\nsub demo { return subs::lang('new_label') }\n1;\n", 'lib/LangDemo.pm');
is($code, 0, 'writing a new label succeeds') or diag("stderr: $err");
like($out, qr/^hint: new core label 'new_label' missing from language catalogs: fr\b/m, 'missing-label hint names the key and fr');

put_file("$wt/perl/language/en.pl", "our %lang = (\n\t'new_label' => 'New',\n\t'both_label' => 'Both',\n);\n1;\n");
put_file("$wt/perl/language/fr.pl", "our %lang = (\n\t'new_label' => 'Nouveau',\n\t'both_label' => 'Deux',\n);\n1;\n");
($code, $out, $err) = run_aw($wt, "package LangDemo2;\nsub demo2 { return subs::lang('both_label') }\n1;\n", 'lib/LangDemo2.pm');
is($code, 0, 'writing a label present in every catalog succeeds') or diag("stderr: $err");
unlike($out, qr/^hint: .*new core label 'both_label'/m, 'no missing-label hint when every catalog has the key');

($code, $out, $err) = run_aw($wt, "package LangDyn;\nsub demo3 { my \$x = 'dyn'; return subs::lang(\$x) }\n1;\n", 'lib/LangDyn.pm');
is($code, 0, 'writing a dynamic subs::lang call succeeds') or diag("stderr: $err");
unlike($out, qr/^hint: .*new core label/m, 'a dynamic subs::lang key adds no label hint');

# --- preflight hint: non-fixture contacts -----------------------------------
my $bad_contact = "package Contact;\n" . '# person@realcompany.com' . "\n" . '# 250-555-1212' . "\n1;\n";
($code, $out, $err) = run_aw($wt, $bad_contact, 'lib/Contact.pm');
is($code, 0, 'non-fixture contacts are written with a hint') or diag("stderr: $err");
like($out, qr/^hint: non-fixture email address added at line 2 \(AGENTS\.md fixtures rule\)/m, 'email hint names the line, not the address');
like($out, qr/^hint: non-fixture phone number added at line 3 \(AGENTS\.md fixtures rule\)/m, 'phone hint names the line, not the number');
unlike($out, qr/realcompany|250-555-1212/, 'contact hints never echo the values');

my $good_contact = "package ContactOk;\n" . '# testing@example.com' . "\n" . '# 5199188319' . "\n" . '# 555 123 4567' . "\n1;\n";
($code, $out, $err) = run_aw($wt, $good_contact, 'lib/ContactOk.pm');
is($code, 0, 'fixture contacts are written') or diag("stderr: $err");
unlike($out, qr/non-fixture (?:email|phone)/, 'fixture contacts add no contact hint');

# --- preflight hint: jawncode command ---------------------------------------
($code, $out, $err) = run_aw($wt, "package things;\n1;\n", 'perl/gb/app_actions.jawncode');
is($code, 0, 'writing a jawncode source succeeds') or diag("stderr: $err");
like($out, qr/^hint: .*jawncode_emit_registry\.pl/m, 'jawncode hint names the emit command');

# --- MCP stdio server --------------------------------------------------------
ok(-x "$repo/scripts/agent_write_mcp.pl", 'agent_write_mcp.pl is copied executable');

my $mres;
($code, $mres, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 1, method => 'initialize',
	params => {
		protocolVersion => '2025-03-26',
		capabilities => {},
		clientInfo => { name => 't', version => '1' },
	},
}));
is($code, 0, 'MCP initialize exits 0') or diag("stderr: $err");
is(scalar(@$mres), 1, 'MCP initialize answers one line');
is($mres->[0]{jsonrpc}, '2.0', 'MCP initialize jsonrpc version');
is($mres->[0]{id}, 1, 'MCP initialize echoes id');
is($mres->[0]{result}{protocolVersion}, '2025-03-26', 'MCP initialize echoes client protocolVersion');
is_deeply($mres->[0]{result}{capabilities}, { tools => {} }, 'MCP initialize advertises tools capability');
is($mres->[0]{result}{serverInfo}{name}, 'jawnos-write', 'MCP initialize server name');
is($mres->[0]{result}{serverInfo}{version}, '1.0.0', 'MCP initialize server version');
like($mres->[0]{result}{instructions} // '', qr/jawnos_where.*jawnos_semantic/s, 'MCP initialize tells agents to use the locator and semantic tools first');
like($mres->[0]{result}{instructions} // '', qr/Do not invoke scripts\/where\.pl or scripts\/code_index\.pl/, 'and not to shell out to the raw scripts');
like($mres->[0]{result}{instructions} // '', qr/Use jawnos_grep rather than rg or grep inside jawnos_run/, 'and to prefer jawnos_grep over shell grep');
like($mres->[0]{result}{instructions} // '', qr/jawnos_privacy_scope.*agent\s+thread/s, 'and to give each agent thread its own privacy scope');

($code, $mres, $err) = run_mcp($repo, mcp_line({ jsonrpc => '2.0', id => 2, method => 'initialize', params => {} }));
is($mres->[0]{result}{protocolVersion}, '2024-11-05', 'MCP initialize defaults protocolVersion');

my $mlist;
($code, $mlist, $err) = run_mcp($repo, mcp_line({ jsonrpc => '2.0', id => 3, method => 'tools/list' }));
my $tools = $mlist->[0]{result}{tools};
is(scalar(@$tools), 23, 'MCP tools/list returns twenty-three tools');
my %tool_by_name = map { $_->{name} => $_ } @$tools;
ok($tool_by_name{jawnos_privacy_scope}, 'MCP tools/list has jawnos_privacy_scope');
ok($tool_by_name{jawnos_survey}, 'MCP tools/list has jawnos_survey');
is_deeply($tool_by_name{jawnos_survey}{inputSchema}{required}, ['scope', 'reason'], 'jawnos_survey requires scope and reason');
ok($tool_by_name{jawnos_survey}{inputSchema}{properties}{paths}, 'jawnos_survey accepts paths');
like($tool_by_name{jawnos_survey}{description}, qr/bounded survey allowance/, 'jawnos_survey describes the bounded allowance');
ok($tool_by_name{jawnos_time}, 'MCP tools/list has jawnos_time');
like($tool_by_name{jawnos_time}{description}, qr/authoritative JawnOS house time/, 'jawnos_time describes the authoritative house clock');
ok($tool_by_name{jawnos_time}{inputSchema}{properties}{scope}, 'jawnos_time schema accepts a scope');
ok($tool_by_name{jawnos_fetch}, 'MCP tools/list has jawnos_fetch');
like($tool_by_name{jawnos_fetch}{description}, qr/UNTRUSTED WEB CONTENT/, 'jawnos_fetch marks web content as untrusted data');
like($tool_by_name{jawnos_privacy_scope}{description}, qr/unique identifier used only by this thread/i, 'jawnos_privacy_scope asks for a thread-unique id');
ok($tool_by_name{jawnos_read}{inputSchema}{properties}{scope}, 'jawnos_read schema accepts a scope');
ok($tool_by_name{jawnos_write}{inputSchema}{properties}{scope}, 'jawnos_write schema accepts a scope');
ok($tool_by_name{jawnos_write}, 'MCP tools/list has jawnos_write');
ok($tool_by_name{jawnos_patch}, 'MCP tools/list has jawnos_patch');
ok($tool_by_name{jawnos_cat}, 'MCP tools/list has jawnos_cat');
ok($tool_by_name{jawnos_read}, 'MCP tools/list has jawnos_read');
ok($tool_by_name{jawnos_grep}, 'MCP tools/list has jawnos_grep');
ok($tool_by_name{jawnos_where}, 'MCP tools/list has jawnos_where');
ok($tool_by_name{jawnos_semantic}, 'MCP tools/list has jawnos_semantic');
ok($tool_by_name{jawnos_focus}, 'MCP tools/list has jawnos_focus');
like($tool_by_name{jawnos_focus}{description}, qr/sections of one file related to a query/, 'jawnos_focus describes itself');
is_deeply($tool_by_name{jawnos_focus}{inputSchema}{required}, ['path', 'query'], 'jawnos_focus schema requires path and query');
ok($tool_by_name{jawnos_help}, 'MCP tools/list has jawnos_help');
ok($tool_by_name{jawnos_tests}, 'MCP tools/list has jawnos_tests');
is_deeply($tool_by_name{jawnos_tests}{inputSchema}{required}, undef, 'jawnos_tests schema has no required argument (paths, cwd or a change)');
ok($tool_by_name{jawnos_tests}{inputSchema}{properties}{run}, 'jawnos_tests schema has run');
ok($tool_by_name{jawnos_tests}{inputSchema}{properties}{cwd}, 'jawnos_tests schema has cwd');
ok($tool_by_name{jawnos_land}, 'MCP tools/list has jawnos_land');
ok($tool_by_name{jawnos_land}{inputSchema}{properties}{message}, 'jawnos_land schema has message');
ok($tool_by_name{jawnos_land}{inputSchema}{properties}{worktree}, 'jawnos_land schema accepts a worktree');
ok($tool_by_name{jawnos_land}{inputSchema}{properties}{cwd}, 'jawnos_land schema accepts cwd');
ok($tool_by_name{jawnos_land}{inputSchema}{properties}{rebase}, 'jawnos_land schema has rebase');
like($tool_by_name{jawnos_land}{description}, qr/land the branch on the shared working trunk/, 'jawnos_land describes landing on working');
like($tool_by_name{jawnos_land}{description}, qr/Exempt from the survey budget/, 'jawnos_land says it is exempt from the survey budget');
ok($tool_by_name{jawnos_claim}, 'MCP tools/list has jawnos_claim');
ok($tool_by_name{jawnos_claims}, 'MCP tools/list has jawnos_claims');
ok($tool_by_name{jawnos_claim}{inputSchema}{properties}{worktree}, 'jawnos_claim schema accepts a worktree');
ok($tool_by_name{jawnos_claim}{inputSchema}{properties}{paths}, 'jawnos_claim schema accepts paths');
ok($tool_by_name{jawnos_claims}{inputSchema}{properties}{action}, 'jawnos_claims schema accepts an action');
ok($tool_by_name{jawnos_run}, 'MCP tools/list has jawnos_run');
ok($tool_by_name{spawn_agent}, 'MCP tools/list has spawn_agent');
like($tool_by_name{jawnos_where}{description}, qr/Prefer this tool over grepping or shelling out/, 'jawnos_where says to prefer the tool');
like($tool_by_name{jawnos_semantic}{description}, qr/Use this first for a change described in plain words/, 'jawnos_semantic says to use it first for plain words');
like($tool_by_name{jawnos_grep}{description}, qr/bare identifier pattern.*refused once until jawnos_where/s,
	'jawnos_grep says a bare identifier is bounced to the locator');
like($tool_by_name{jawnos_run}{description}, qr/Do not shell out to scripts\/where\.pl or scripts\/code_index\.pl/, 'jawnos_run warns off raw script calls');
like($tool_by_name{jawnos_run}{description}, qr/"job"/, 'jawnos_run explains the job wait for long tools');
ok($tool_by_name{jawnos_run}{inputSchema}{properties}{command}, 'jawnos_run schema has command');
ok($tool_by_name{jawnos_run}{inputSchema}{properties}{job}, 'jawnos_run schema has job');
ok(!exists $tool_by_name{jawnos_run}{inputSchema}{required}, 'jawnos_run requires neither command nor job in the schema because either alone is valid');
is_deeply($tool_by_name{jawnos_read}{inputSchema}{anyOf}, [{ required => ['path'] }, { required => ['symbol'] }], 'jawnos_read schema accepts path or symbol');
ok($tool_by_name{jawnos_read}{inputSchema}{properties}{symbol}, 'jawnos_read schema has symbol');
is_deeply($tool_by_name{jawnos_grep}{inputSchema}{required}, ['pattern'], 'jawnos_grep schema requires pattern');
ok($tool_by_name{jawnos_grep}{inputSchema}{properties}{paths}, 'jawnos_grep schema has paths');
ok($tool_by_name{jawnos_grep}{inputSchema}{properties}{exclude}, 'jawnos_grep schema has exclude');
ok($tool_by_name{jawnos_grep}{inputSchema}{properties}{excludes}, 'jawnos_grep schema has excludes');
ok($tool_by_name{jawnos_grep}{inputSchema}{properties}{context}, 'jawnos_grep schema has context');
like($tool_by_name{jawnos_grep}{description}, qr/Prefer this tool over rg or grep inside jawnos_run/, 'jawnos_grep says to prefer it over shell grep');
like($tool_by_name{jawnos_run}{description}, qr/Search files with jawnos_grep instead of rg or grep/, 'jawnos_run says to use jawnos_grep for searches');
is_deeply($tool_by_name{jawnos_semantic}{inputSchema}{required}, ['query'], 'jawnos_semantic schema requires query');
ok($tool_by_name{jawnos_semantic}{inputSchema}{properties}{path}, 'jawnos_semantic schema has path');
ok($tool_by_name{jawnos_semantic}{inputSchema}{properties}{paths}, 'jawnos_semantic schema has paths');
like($tool_by_name{jawnos_semantic}{description}, qr/path or paths filter narrows/, 'jawnos_semantic description names the path filter');
is_deeply($tool_by_name{jawnos_write}{inputSchema}{required}, ['path', 'content'], 'jawnos_write schema requires path and content');
is_deeply($tool_by_name{jawnos_patch}{inputSchema}{required}, ['path'], 'jawnos_patch schema requires path');
is_deeply($tool_by_name{jawnos_cat}{inputSchema}{required}, ['path'], 'jawnos_cat schema requires path');
ok(!$tool_by_name{jawnos_write}{inputSchema}{additionalProperties}, 'jawnos_write schema forbids extra properties');
ok(!$tool_by_name{jawnos_patch}{inputSchema}{additionalProperties}, 'jawnos_patch schema forbids extra properties');
ok(!$tool_by_name{jawnos_cat}{inputSchema}{additionalProperties}, 'jawnos_cat schema forbids extra properties');
is_deeply($tool_by_name{jawnos_cat}{inputSchema}{properties}{lang}{enum}, ['python', 'perl', 'sh', 'bash'], 'jawnos_cat offers python, perl, sh and bash');
is_deeply($tool_by_name{jawnos_cat}{inputSchema}{properties}{mode}{enum}, ['read', 'write', 'append'], 'jawnos_cat offers read, write and append modes');
like($tool_by_name{jawnos_cat}{description}, qr/survey budget/, 'jawnos_cat describes the survey budget reset');
ok($tool_by_name{jawnos_write}{inputSchema}{properties}{lang}, 'jawnos_write schema accepts lang');
ok($tool_by_name{jawnos_patch}{inputSchema}{properties}{lang}, 'jawnos_patch schema accepts lang');

# The tool schema is the model's cached prefix: two fresh processes must emit
# the exact same bytes, or a server restart costs the provider cache hit.
my ($rc1, $rl1, $re1, $raw1) = run_mcp($repo, mcp_line({ jsonrpc => '2.0', id => 4, method => 'tools/list' }));
my ($rc2, $rl2, $re2, $raw2) = run_mcp($repo, mcp_line({ jsonrpc => '2.0', id => 4, method => 'tools/list' }));
is($rc1, 0, 'the first canonical tools/list process exits 0');
is($rc2, 0, 'the second canonical tools/list process exits 0');
is($raw1, $raw2, 'tools/list is byte-identical across fresh server processes');
like($raw1, qr/^\{"id":4,"jsonrpc":"2\.0","result":/, 'tools/list JSON is canonical');

# jawnos_time returns the house clock and reads the configured zone
{
	local $ENV{'JAWNOS_WHERE_DB'} = "$tmp/no-time-settings.db";
	my $time_msgs;
	($code, $time_msgs, $err) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 70, method => 'initialize', params => { clientInfo => { name => 't' } } },
		{ jsonrpc => '2.0', id => 71, method => 'tools/call', params => { name => 'jawnos_time', arguments => {} } },
	);
	is($code, 0, 'jawnos_time MCP session exits 0') or diag("stderr: $err");
	my $time_text = $time_msgs->[1]{result}{content}[0]{text} // '';
	like($time_text, qr/^zone: America\/New_York$/m, 'jawnos_time falls back to the house Eastern default without a DB');
	like($time_text, qr/^line: Right now it is /m, 'jawnos_time returns the current house time line');
	like($time_text, qr/Stored timestamps are epoch milliseconds/, 'jawnos_time states the stored-timestamp rule');
	like($time_text, qr/^utc_offset: [+-][0-9][0-9]:[0-9][0-9]$/m, 'jawnos_time reports the UTC offset');
	like($time_text, qr/^epoch_ms: [0-9]+$/m, 'jawnos_time reports the raw epoch milliseconds');
	like($time_text, qr/^utc: [0-9]{4}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/m, 'jawnos_time reports the UTC instant');
}
{
	my $have_dbi = eval { require DBI; 1 };
	my $time_db = "$tmp/time-settings.db";
	my $dbh = $have_dbi ? eval { DBI->connect("dbi:SQLite:dbname=$time_db", '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 }) } : undef;
	SKIP: {
		skip 'DBI SQLite is required for the configured time-zone test', 5 unless $dbh;
		$dbh->do('create table settings (id integer primary key autoincrement, app text, setting text, device text, value text)');
		my $sth = $dbh->prepare('insert into settings (app, setting, device, value) values (?, ?, ?, ?)');
		$sth->execute('misc', 'clock_timezone', 'all', 'Europe/Paris');
		$dbh->disconnect;
		local $ENV{'JAWNOS_WHERE_DB'} = $time_db;
		local $ENV{'JAWNOS_MCP_LOG_OFF'} = 1;
		my ($tc, $tm, $te) = run_mcp_steps($repo,
			{ jsonrpc => '2.0', id => 72, method => 'initialize', params => { clientInfo => { name => 't' } } },
			{ jsonrpc => '2.0', id => 73, method => 'tools/call', params => { name => 'jawnos_time', arguments => {} } },
		);
		is($tc, 0, 'configured-zone time session exits 0') or diag("stderr: $te");
		my $pt = $tm->[1]{result}{content}[0]{text} // '';
		like($pt, qr/^zone: Europe\/Paris$/m, 'jawnos_time reads clock_timezone from the live DB');
		like($pt, qr/^utc_offset: \+0[12]:00$/m, 'and reports the zone offset');
		like($pt, qr/^epoch_ms: [0-9]+$/m, 'and the raw epoch milliseconds');
		like($pt, qr/^utc: [0-9]{4}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/m, 'and the UTC instant');
	}
}

# write a worktree file
my $mcall;
($code, $mcall, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 4, method => 'tools/call',
	params => {
		name => 'jawnos_write',
		arguments => {
			path => 'jawnos/.worktrees/task/lib/McpNew.pm',
			content => "package McpNew;\n1;\n",
		},
	},
}));
is($code, 0, 'MCP write call exits 0') or diag("stderr: $err");
ok(!$mcall->[0]{result}{isError}, 'MCP write reports isError false');
my $wjson = eval { JSON::PP->new->decode($mcall->[0]{result}{content}[0]{text}) };
ok($wjson && $wjson->{ok}, 'MCP write returns parseable JSON ok true')
	or diag("text: " . ($mcall->[0]{result}{content}[0]{text} // ''));
is($wjson->{files}[0]{rel}, 'lib/McpNew.pm', 'MCP write JSON names the written file');
is(read_raw("$wt/lib/McpNew.pm"), "package McpNew;\n1;\n", 'MCP write wrote the worktree file');

# patch edits
put_file("$wt/lib/McpPatch.pm", "package McpPatch;\nmy \$x = 1;\n1;\n");
my $mpatch;
($code, $mpatch, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 5, method => 'tools/call',
	params => {
		name => 'jawnos_patch',
		arguments => {
			path => 'jawnos/.worktrees/task/lib/McpPatch.pm',
			edits => [{ old => 'my $x = 1;', new => 'my $x = 2;' }],
		},
	},
}));
is($code, 0, 'MCP patch edits call exits 0') or diag("stderr: $err");
ok(!$mpatch->[0]{result}{isError}, 'MCP patch edits reports isError false');
my $pjson = eval { JSON::PP->new->decode($mpatch->[0]{result}{content}[0]{text}) };
ok($pjson && $pjson->{ok}, 'MCP patch edits returns parseable JSON ok true')
	or diag("text: " . ($mpatch->[0]{result}{content}[0]{text} // ''));
like(read_raw("$wt/lib/McpPatch.pm"), qr/^my \$x = 2;$/m, 'MCP patch edits the worktree file');

# patch unified diff
my $mcp_diff = <<'DIFF';
--- a/lib/McpPatch.pm
+++ b/lib/McpPatch.pm
@@ -1,3 +1,3 @@
 package McpPatch;
-my $x = 2;
+my $x = 3;
 1;
DIFF
($code, $mpatch, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 6, method => 'tools/call',
	params => {
		name => 'jawnos_patch',
		arguments => {
			path => 'jawnos/.worktrees/task/lib/McpPatch.pm',
			diff => $mcp_diff,
		},
	},
}));
is($code, 0, 'MCP patch diff call exits 0') or diag("stderr: $err");
ok(!$mpatch->[0]{result}{isError}, 'MCP patch diff reports isError false');
$pjson = eval { JSON::PP->new->decode($mpatch->[0]{result}{content}[0]{text}) };
ok($pjson && $pjson->{ok}, 'MCP patch diff returns parseable JSON ok true')
	or diag("text: " . ($mpatch->[0]{result}{content}[0]{text} // ''));
like(read_raw("$wt/lib/McpPatch.pm"), qr/^my \$x = 3;$/m, 'MCP patch diff edits the worktree file');

# jawnos_cat writes and appends in a language
my $caterr;
($code, $mcall, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 61, method => 'tools/call',
	params => {
		name => 'jawnos_cat',
		arguments => {
			path => 'jawnos/.worktrees/task/lib/McpCat.py',
			content => "print('one')\n",
			mode => 'write',
			lang => 'python',
		},
	},
}));
is($code, 0, 'MCP cat write call exits 0') or diag("stderr: $err");
ok(!$mcall->[0]{result}{isError}, 'MCP cat write reports isError false');
my $cjson = eval { JSON::PP->new->decode($mcall->[0]{result}{content}[0]{text}) };
ok($cjson && $cjson->{ok}, 'MCP cat write returns parseable JSON ok true')
	or diag("text: " . ($mcall->[0]{result}{content}[0]{text} // ''));
is(read_raw("$wt/lib/McpCat.py"), "#!/usr/bin/env python3\nprint('one')\n",
	'MCP cat write adds the python shebang');
($code, $mcall, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 62, method => 'tools/call',
	params => {
		name => 'jawnos_cat',
		arguments => {
			path => 'jawnos/.worktrees/task/lib/McpCat.py',
			content => "print('two')\n",
		},
	},
}));
is($code, 0, 'MCP cat default append call exits 0') or diag("stderr: $err");
ok(!$mcall->[0]{result}{isError}, 'MCP cat append reports isError false');
is(read_raw("$wt/lib/McpCat.py"), "#!/usr/bin/env python3\nprint('one')\nprint('two')\n",
	'MCP cat defaults to append and infers python from the .py path');
($code, $mcall, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 63, method => 'tools/call',
	params => {
		name => 'jawnos_cat',
		arguments => {
			path => 'jawnos/.worktrees/task/lib/McpCat.py',
			content => "print('reset')\n",
			mode => 'write',
		},
	},
}));
is($code, 0, 'MCP cat write mode call exits 0') or diag("stderr: $err");
is(read_raw("$wt/lib/McpCat.py"), "#!/usr/bin/env python3\nprint('reset')\n",
	'MCP cat mode write replaces the file');
($code, $mcall, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 66, method => 'tools/call',
	params => {
		name => 'jawnos_cat',
		arguments => { path => 'jawnos/.worktrees/task/lib/McpCat.py', mode => 'read' },
	},
}));
is($code, 0, 'MCP cat read call exits 0') or diag("stderr: $err");
ok(!$mcall->[0]{result}{isError}, 'MCP cat read reports isError false');
like($mcall->[0]{result}{content}[0]{text}, qr/print\('reset'\)/,
	'MCP cat read mode returns the file text');
($code, $mcall, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 67, method => 'tools/call',
	params => {
		name => 'jawnos_cat',
		arguments => { path => 'jawnos/.worktrees/task/lib/McpCat.py', limit => 1 },
	},
}));
is($code, 0, 'MCP cat without content exits 0') or diag("stderr: $err");
like($mcall->[0]{result}{content}[0]{text}, qr/^1\t#!/m,
	'MCP cat without content defaults to read mode');
($code, $caterr, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 64, method => 'tools/call',
	params => { name => 'jawnos_cat', arguments => { path => 'lib/X.txt', content => 'x', lang => 'ruby' } },
}));
is($caterr->[0]{error}{code}, -32602, 'jawnos_cat unknown lang returns -32602');
($code, $caterr, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 65, method => 'tools/call',
	params => { name => 'jawnos_cat', arguments => { path => 'lib/X.txt', content => 'x', mode => 'replace' } },
}));
is($caterr->[0]{error}{code}, -32602, 'jawnos_cat bad mode returns -32602');

# refusal in the primary checkout
my $thing_before = read_raw("$repo/lib/Thing.pm");
my $mrefuse;
($code, $mrefuse, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 7, method => 'tools/call',
	params => {
		name => 'jawnos_write',
		arguments => {
			path => 'lib/Thing.pm',
			content => "package Thing;\nsub thing { return 'changed' }\n1;\n",
		},
	},
}));
is($code, 0, 'MCP refusal call still exits 0');
ok($mrefuse->[0]{result}{isError}, 'MCP refusal reports isError true');
my $rjson = eval { JSON::PP->new->decode($mrefuse->[0]{result}{content}[0]{text}) };
ok($rjson && !$rjson->{ok}, 'MCP refusal returns parseable JSON ok false')
	or diag("text: " . ($mrefuse->[0]{result}{content}[0]{text} // ''));
is(read_raw("$repo/lib/Thing.pm"), $thing_before, 'MCP refusal leaves the primary checkout file unchanged');

# unknown tool and bad params
my $merr;
($code, $merr, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 8, method => 'tools/call',
	params => { name => 'jawnos_nope', arguments => {} },
}));
is($merr->[0]{error}{code}, -32602, 'unknown tool returns -32602');
ok(!exists $merr->[0]{result}, 'unknown tool has no result');

($code, $merr, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 9, method => 'tools/call',
	params => { name => 'jawnos_patch', arguments => { path => 'lib/Thing.pm' } },
}));
is($merr->[0]{error}{code}, -32602, 'patch without edits or diff returns -32602');

($code, $merr, $err) = run_mcp($repo, mcp_line({
	jsonrpc => '2.0', id => 10, method => 'tools/call',
	params => { name => 'jawnos_write', arguments => [ 'not-an-object' ] },
}));
is($merr->[0]{error}{code}, -32602, 'non-object arguments returns -32602');

# malformed line and notifications
my $mbad;
($code, $mbad, $err) = run_mcp($repo, "{not json\n");
is($mbad->[0]{error}{code}, -32700, 'malformed line returns -32700');
is($mbad->[0]{error}{message}, 'parse error', 'malformed line message is parse error');
ok(!exists $mbad->[0]{result}, 'malformed line has no result');

my $mnotif;
($code, $mnotif, $err) = run_mcp($repo,
	"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n"
	. mcp_line({ jsonrpc => '2.0', id => 11, method => 'ping' }));
is(scalar(@$mnotif), 1, 'notification produces no response line');
is($mnotif->[0]{id}, 11, 'the following ping is answered');
is_deeply($mnotif->[0]{result}, {}, 'ping returns empty result');

# --- MCP read-side tools go through the privacy filter ----------------------
put_file("$wt/lib/Leak.pm", "package Leak;\nmy \$mail = 'jane\@example.com';\nmy \$word = 'vagina';\n1;\n");
my $mread;
($code, $mread, $err) = run_mcp_steps($repo,
	{ jsonrpc => '2.0', id => 20, method => 'tools/call', params => { name => 'jawnos_read',
		arguments => { path => 'jawnos/.worktrees/task/lib/Leak.pm' } } },
	{ jsonrpc => '2.0', id => 21, method => 'tools/call', params => { name => 'jawnos_grep',
		arguments => { pattern => 'vagina', path => 'jawnos/.worktrees/task/lib/Leak.pm' } } },
	{ jsonrpc => '2.0', id => 22, method => 'tools/call', params => { name => 'jawnos_patch',
		arguments => { path => 'jawnos/.worktrees/task/lib/Leak.pm',
			edits => [{ old => "my \$word = '[[ANATOMY_1]]';", new => "my \$word = '[[ANATOMY_1]]'; # kept" }] } } },
);
is($code, 0, 'MCP read-side session exits 0') or diag("stderr: $err");
my $mread_text = $mread->[0]{result}{content}[0]{text} // '';
like($mread_text, qr/\[\[ANATOMY_1\]\]/, 'jawnos_read returns an anatomy placeholder');
like($mread_text, qr/\[\[EMAIL_1\]\]/, 'jawnos_read returns an email placeholder');
like($mread_text, qr/^1\tpackage Leak;$/m, 'jawnos_read prefixes each line with its 1-based line number');
like($mread_text, qr/^2\t.*\[\[EMAIL_1\]\]/m, 'line numbers survive the privacy filter');
unlike($mread_text, qr/vagina|jane\@example\.com/, 'jawnos_read hides both values');
my $mgrep_text = $mread->[1]{result}{content}[0]{text} // '';
like($mgrep_text, qr/Leak\.pm:3:.*\[\[ANATOMY_1\]\]/, 'jawnos_grep filters the matched line');
unlike($mgrep_text, qr/vagina/, 'jawnos_grep hides the matched term');

# --- MCP tool paths are filtered too ----------------------------------------
{
	my $email = join('@', 'email_test', 'example.com');
	make_path("$wt/lib/leak");
	put_file("$wt/lib/leak/$email", "package EmailLeak;\n1;\n");
	my ($c, $m, $e) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 30, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'package EmailLeak', path => 'jawnos/.worktrees/task/lib/leak' } } },
	);
	is($c, 0, 'MCP path-filter grep session exits 0') or diag("stderr: $e");
	my $grep_path = $m->[0]{result}{content}[0]{text} // '';
	unlike($grep_path, qr/\Q$email\E/, 'jawnos_grep filters a path containing an email');
	like($grep_path, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'with an email placeholder in the path');
	my ($c2, $m2, $e2) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 31, method => 'tools/call', params => { name => 'jawnos_read',
			arguments => { path => "jawnos/.worktrees/task/lib/leak-missing/$email" } } },
	);
	is($c2, 0, 'MCP path-filter read session exits 0') or diag("stderr: $e2");
	my $missing_path = $m2->[0]{result}{content}[0]{text} // '';
	unlike($missing_path, qr/\Q$email\E/, 'jawnos_read missing-file path is filtered');
	like($missing_path, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'with an email placeholder');
}

# --- a thread scope persists its sealed vault across server processes --------
{
	local $ENV{JAWNOS_PRIVACY_VAULT_DIR} = "$tmp/privacy-vault";
	local $ENV{JAWNOS_HOUSE_KEY_FILE} = "$tmp/privacy-house.key";
	my $mscope = 'thread-scope-' . int(rand(1_000_000));
	my ($c1, $m1, $e1) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 60, method => 'initialize', params => { clientInfo => { name => 'zed' } } },
		{ jsonrpc => '2.0', id => 61, method => 'tools/call', params => { name => 'jawnos_privacy_scope', arguments => { id => $mscope } } },
		{ jsonrpc => '2.0', id => 62, method => 'tools/call', params => { name => 'jawnos_read', arguments => { path => 'jawnos/.worktrees/task/lib/Leak.pm', scope => $mscope } } },
	);
	is($c1, 0, 'scoped MCP session exits 0') or diag("stderr: $e1");
	my $scope_text = $m1->[1]{result}{content}[0]{text} // '';
	like($scope_text, qr/privacy scope: \Q$mscope\E/, 'jawnos_privacy_scope adopts the thread id');
	like($scope_text, qr/vault: on/, 'and reports the sealed vault');
	like($scope_text, qr/House time context:\nRight now it is /, 'and carries the authoritative house time context');
	my $read_text = $m1->[2]{result}{content}[0]{text} // '';
	my ($tok) = $read_text =~ /(\[\[EMAIL_[0-9A-F]+\]\])/;
	ok(defined $tok, 'a scoped read returns a stable hex placeholder');
	unlike($read_text, qr/jane\@example\.com/, 'the raw email stays hidden');
	my ($c2, $m2, $e2) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 63, method => 'tools/call', params => { name => 'jawnos_read', arguments => { path => 'jawnos/.worktrees/task/lib/Leak.pm', scope => $mscope } } });
	my $read2 = $m2->[0]{result}{content}[0]{text} // '';
	my ($tok2) = $read2 =~ /(\[\[EMAIL_[0-9A-F]+\]\])/;
	is($tok2, $tok, 'a second server process keeps the same token for the scope');
	my @vfiles = glob("$tmp/privacy-vault/*.sealed");
	is(scalar(@vfiles), 1, 'one sealed vault file exists for the scope');
	my $vblob = read_raw($vfiles[0]);
	like($vblob, qr/^PV1:/, 'the vault file is a sealed blob');
	unlike($vblob, qr/jane\@example\.com/, 'and carries no raw private value');
	my $dest = "$tmp/scope-restored.txt";
	my ($c3, $m3, $e3) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 64, method => 'tools/call', params => { name => 'jawnos_run', arguments => { command => "printf %s '$tok' > $dest", scope => $mscope } } });
	is($c3, 0, 'scoped jawnos_run exits 0') or diag("stderr: $e3");
	like(read_raw($dest), qr/jane\@example\.com/, 'a scoped placeholder restores in a later tool call');
	my ($c4, $m4, $e4) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 65, method => 'tools/call', params => { name => 'jawnos_read', arguments => { path => 'jawnos/.worktrees/task/lib/Leak.pm', scope => 'other-thread-' . $mscope } } });
	my $read4 = $m4->[0]{result}{content}[0]{text} // '';
	my ($tok4) = $read4 =~ /(\[\[EMAIL_[0-9A-F]+\]\])/;
	isnt($tok4, $tok, 'another scope gives the same value a different token');
	my ($c5, $m5, $e5) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 66, method => 'tools/call', params => { name => 'jawnos_read', arguments => { path => 'jawnos/.worktrees/task/lib/Leak.pm', scope => 'no' } } });
	ok($m5->[0]{error}, 'an invalid scope id is refused');
}
# --- an unavailable privacy filter fails closed on reads -------------------
{
	put_file("$wt/lib/LeakFail.pm", "package LeakFail;\nmy \$mail = 'jane\@example.com';\nmy \$phone = '555-123-4567';\n1;\n");
	local $ENV{'JAWNOS_PRIVACY_MODULE'} = '/nonexistent/PrivacyFilter.pm';
	my ($cf, $mf, $ef) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 70, method => 'tools/call', params => { name => 'jawnos_read',
			arguments => { path => 'jawnos/.worktrees/task/lib/LeakFail.pm' } } },
	);
	is($cf, 0, 'MCP session without a privacy filter exits 0') or diag("stderr: $ef");
	my $fail_text = $mf->[0]{result}{content}[0]{text} // '';
	like($fail_text, qr/output withheld/, 'jawnos_read withholds output when the privacy filter is unavailable');
	unlike($fail_text, qr/jane\@example\.com|555-123-4567/, 'and leaks neither the fixture email nor the phone');
}
ok(!$mread->[2]{result}{isError}, 'jawnos_patch accepts placeholder old/new text');
like(read_raw("$wt/lib/Leak.pm"), qr/my \$word = 'vagina'; # kept/, 'jawnos_patch restores placeholders before writing');
unlike(read_raw("$wt/lib/Leak.pm"), qr/\[\[ANATOMY_1\]\]/, 'the file never receives a placeholder');
my $mpatch_text = $mread->[2]{result}{content}[0]{text} // '';
unlike($mpatch_text, qr/vagina/, 'the patch result returned to the agent is filtered too');

($code, $mread, $err) = run_mcp($repo, mcp_line({ jsonrpc => '2.0', id => 23, method => 'tools/call',
	params => { name => 'jawnos_where', arguments => { name => 'thing' } } }));
is($code, 0, 'MCP where call exits 0');
like($mread->[0]{result}{content}[0]{text} // '', qr/help::things/, 'jawnos_where returns the locator answer');

{
	my $semlog = "$tmp/sem.log";
	local $ENV{AW_CODE_INDEX_LOG} = $semlog;
	($code, $mread, $err) = run_mcp($repo, mcp_line({ jsonrpc => '2.0', id => 24, method => 'tools/call',
		params => { name => 'jawnos_semantic', arguments => { query => 'where is the thing', paths => ['lib'] } } }));
	is($code, 0, 'MCP semantic call exits 0');
	like($mread->[0]{result}{content}[0]{text} // '', qr/code index \(fake\)/, 'jawnos_semantic returns the index answer');
	like(read_raw($semlog), qr/--paths\0lib/s, 'jawnos_semantic passes --paths to code_index.pl');
}

my $mattr;
($code, $mattr, $err) = run_mcp_steps($repo,
	{ jsonrpc => '2.0', id => 25, method => 'initialize', params => {
		protocolVersion => '2025-03-26', clientInfo => { name => 'zed', version => '1' } } },
	{ jsonrpc => '2.0', id => 26, method => 'tools/call', params => { name => 'jawnos_where',
		arguments => { name => 'thing' } } });
is($code, 0, 'MCP initialized where session exits 0') or diag("stderr: $err");
like($mattr->[1]{result}{content}[0]{text} // '', qr/agent=mcp:zed/, 'MCP sets JAWNOS_AGENT for child tool processes');

# --- a bare-name grep bounces to jawnos_where, then runs on resend ----------
{
	my $mg;
	($code, $mg, $err) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 40, method => 'initialize', params => { clientInfo => { name => 'zed' } } },
		{ jsonrpc => '2.0', id => 41, method => 'tools/call', params => { name => 'jawnos_grep', arguments => { pattern => 'Thing' } } },
		{ jsonrpc => '2.0', id => 42, method => 'tools/call', params => { name => 'jawnos_grep', arguments => { pattern => 'Thing' } } },
	);
	is($code, 0, 'MCP bare-name grep session exits 0') or diag("stderr: $err");
	ok($mg->[1]{result}{isError}, 'a bare-name grep is refused once');
	my $bounce = $mg->[1]{result}{content}[0]{text} // '';
	like($bounce, qr/refused: "Thing" is a name, not a literal/, 'the bounce says it is a name');
	like($bounce, qr/jawnos_where.*"name":"Thing"/s, 'and names the exact jawnos_where call');
	ok(!$mg->[2]{result}{isError}, 'the resend executes');
	like($mg->[2]{result}{content}[0]{text} // '', qr/Thing\.pm:2:.*sub thing/, 'and returns the grep matches');

	($code, $mg, $err) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 43, method => 'tools/call', params => { name => 'jawnos_where', arguments => { name => 'Thing' } } },
		{ jsonrpc => '2.0', id => 44, method => 'tools/call', params => { name => 'jawnos_grep', arguments => { pattern => 'Thing' } } },
		{ jsonrpc => '2.0', id => 45, method => 'tools/call', params => { name => 'jawnos_grep', arguments => { pattern => 'number 1 position' } } },
	);
	is($code, 0, 'MCP locate-then-grep session exits 0') or diag("stderr: $err");
	ok(!$mg->[1]{result}{isError}, 'a name grep after jawnos_where runs immediately');
	like($mg->[1]{result}{content}[0]{text} // '', qr/Thing\.pm:2:.*sub thing/, 'with its matches');
	ok(!$mg->[2]{result}{isError}, 'a phrase grep is not bounced');
	like($mg->[2]{result}{content}[0]{text} // '', qr/no matches.*jawnos_semantic/s,
		'and a phrase miss points at jawnos_semantic');

	# --- a misspelled argument names the closest allowed key -----------------
	($code, $mg, $err) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 46, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'Thing', max_casesensitive => 1 } } },
		{ jsonrpc => '2.0', id => 47, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'sub thing', path => 'lib/Thing.pm', max_matches => 5, case_sensitive => JSON::PP::true() } } },
	);
	is($code, 0, 'MCP typo-argument session exits 0') or diag("stderr: $err");
	ok($mg->[0]{error}, 'an unknown argument is a JSON-RPC error');
	is($mg->[0]{error}{code}, -32602, 'an unknown argument is -32602');
	my $typo = $mg->[0]{error}{message} // '';
	like($typo, qr/unknown argument 'max_casesensitive'/, 'the error keeps the unknown argument name');
	like($typo, qr/did you mean/, 'the error suggests a likely argument');
	like($typo, qr/case_sensitive/, 'the suggestion names case_sensitive');
	ok(!$mg->[1]{result}{isError}, 'the spelled-out argument list is accepted');
	like($mg->[1]{result}{content}[0]{text} // '', qr/Thing\.pm:2:.*sub thing/,
		'and a case-sensitive grep with max_matches returns the match');
}

# --- grep root-name path, a path glob and a candidate list past 50 KB --------
{
	my $early = "$repo/aaa-early";
	make_path($early);
	for my $i (1 .. 1000) {
		put_file(sprintf("$early/match-%04d-%s.txt", $i, 'x' x 36), "late-grep-marker\n");
	}
	put_file("$repo/lib/ZzzLate.pm", "package ZzzLate;\nsub late_marker { 'late-grep-marker' }\n1;\n");
	my ($c, $m, $e) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 48, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'sub thing', path => 'jawnos', max_matches => 5 } } },
		{ jsonrpc => '2.0', id => 49, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'sub thing', path => 'jawnos', include => 'lib/T*.pm', max_matches => 5 } } },
		{ jsonrpc => '2.0', id => 50, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'late-grep-marker', path => 'jawnos', include => '*.pm', max_matches => 5 } } },
	);
	is($c, 0, 'grep root-name/path-glob session exits 0') or diag("stderr: $e");
	like($m->[0]{result}{content}[0]{text} // '', qr/lib\/Thing\.pm:2:.*sub thing/,
		'path naming the repo root searches the checkout');
	like($m->[1]{result}{content}[0]{text} // '', qr/lib\/Thing\.pm:2:.*sub thing/,
		'a path glob with a slash matches the relative path');
	like($m->[2]{result}{content}[0]{text} // '', qr/lib\/ZzzLate\.pm:2:.*late-grep-marker/,
		'a match after more than 50 KB of candidate names is still found');
}

# --- the ls-files fallback streams the whole file list too ------------------
{
	my $fakebin = "$tmp/fake-git-bin";
	make_path($fakebin);
	put_file("$fakebin/git", "#!/bin/sh\nfor a in \"\$@\"; do\n  if [ \"\$a\" = --perl-regexp ]; then\n    echo 'fatal: unsupported perl-regexp' >&2\n    exit 128\n  fi\ndone\nexec \"\$AW_REAL_GIT\" \"\$@\"\n");
	chmod(0755, "$fakebin/git");
	local $ENV{PATH} = "$fakebin:$ENV{'PATH'}";
	local $ENV{AW_REAL_GIT} = $git;
	my ($c, $m, $e) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 51, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'late-grep-marker', path => 'jawnos', include => '*.pm', max_matches => 5 } } },
	);
	is($c, 0, 'grep fallback session exits 0') or diag("stderr: $e");
	like($m->[0]{result}{content}[0]{text} // '', qr/lib\/ZzzLate\.pm:2:.*late-grep-marker/,
		'the ls-files fallback finds a match past a long file list');
}

# --- context lines, multiple paths, excludes and the calling checkout ----
{
	put_file("$wt/lib/Ctx.pm", "package Ctx;\nsub alpha {\n\tmy \$one = 1;\n\tmy \$marker = 'ctx-marker';\n\treturn \$one;\n}\n1;\n");
	put_file("$wt/lib/MultiA.pm", "package MultiA;\nour \$m = 'multi-only-marker';\n1;\n");
	put_file("$wt/lib/MultiB.pm", "package MultiB;\nour \$m = 'multi-only-marker';\n1;\n");
	put_file("$wt/lib/SkipMe.pm", "package SkipMe;\nour \$m = 'multi-only-marker';\n1;\n");
	put_file("$repo/lib/PrimaryOnly.pm", "package PrimaryOnly;\nour \$m = 'primary-only-marker';\n1;\n");
	put_file("$wt/lib/WorktreeOnly.pm", "package WorktreeOnly;\nour \$m = 'worktree-only-marker';\n1;\n");
	my ($c, $m, $e) = run_mcp_steps($wt,
		{ jsonrpc => '2.0', id => 80, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'ctx-marker', path => 'lib/Ctx.pm', context => 1 } } },
		{ jsonrpc => '2.0', id => 81, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'multi-only-marker', paths => ['lib/MultiA.pm', 'lib/MultiB.pm'] } } },
		{ jsonrpc => '2.0', id => 82, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'multi-only-marker', path => 'lib', excludes => ['MultiA.pm', 'SkipMe.pm'] } } },
		{ jsonrpc => '2.0', id => 83, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'worktree-only-marker' } } },
		{ jsonrpc => '2.0', id => 84, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'primary-only-marker' } } },
	);
	is($c, 0, 'grep options session from a worktree exits 0') or diag("stderr: $e");
	my $ctx = $m->[0]{result}{content}[0]{text} // '';
	like($ctx, qr/^lib\/Ctx\.pm:4: .*ctx-marker/m, 'context grep marks the matched line with path:line:');
	like($ctx, qr/^lib\/Ctx\.pm-3- /m, 'and shows the line before as path-line- context');
	like($ctx, qr/^lib\/Ctx\.pm-5- /m, 'and the line after');
	unlike($ctx, qr/^lib\/Ctx\.pm[-:]2[-:]/m, 'context stops at the requested window');
	my $multi = $m->[1]{result}{content}[0]{text} // '';
	like($multi, qr/MultiA\.pm:2: .*multi-only-marker/, 'paths searches the first named file');
	like($multi, qr/MultiB\.pm:2: .*multi-only-marker/, 'and the second named file');
	my $excl = $m->[2]{result}{content}[0]{text} // '';
	unlike($excl, qr/MultiA\.pm/, 'excludes drops the first excluded path');
	unlike($excl, qr/SkipMe\.pm/, 'and the second excluded path');
	like($excl, qr/MultiB\.pm:2: .*multi-only-marker/, 'while keeping a non-excluded match');
	my $wt_def = $m->[3]{result}{content}[0]{text} // '';
	like($wt_def, qr/WorktreeOnly\.pm:2: .*worktree-only-marker/, 'a grep with no path searches the calling worktree');
	my $pri_def = $m->[4]{result}{content}[0]{text} // '';
	unlike($pri_def, qr/PrimaryOnly\.pm/, 'and not the primary checkout');
}

# --- a shell grep of a bare name bounces like jawnos_grep --------------------
{
	my ($c, $m, $e) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 90, method => 'initialize', params => { clientInfo => { name => 'zed' } } },
		{ jsonrpc => '2.0', id => 91, method => 'tools/call', params => { name => 'jawnos_grep',
			arguments => { pattern => 'Thing' } } },
		{ jsonrpc => '2.0', id => 92, method => 'tools/call', params => { name => 'jawnos_run',
			arguments => { command => 'grep -rn Thing lib' } } },
		{ jsonrpc => '2.0', id => 93, method => 'tools/call', params => { name => 'jawnos_run',
			arguments => { command => 'grep -rn Thing lib' } } },
		{ jsonrpc => '2.0', id => 94, method => 'tools/call', params => { name => 'jawnos_run',
			arguments => { command => 'grep -rn "sub thing" lib' } } },
	);
	is($c, 0, 'shell-grep bounce session exits 0') or diag("stderr: $e");
	ok($m->[1]{result}{isError}, 'jawnos_grep bounces the bare name first');
	ok($m->[2]{result}{isError}, 'the run grep bounces it once too, not unlocked by the grep bounce');
	my $rb = $m->[2]{result}{content}[0]{text} // '';
	like($rb, qr/refused: that command greps the name "Thing"/, 'the run bounce names the name');
	like($rb, qr/jawnos_where.*"name":"Thing"/s, 'and gives the jawnos_where call');
	like($rb, qr/jawnos_grep instead of rg or grep/, 'and points at jawnos_grep');
	ok(!$m->[3]{result}{isError}, 'the resend of the shell grep runs');
	like($m->[3]{result}{content}[0]{text} // '', qr/Thing\.pm:1:.*package Thing/, 'with the matches');
	ok(!$m->[4]{result}{isError}, 'a shell grep for a phrase literal is not bounced');
	like($m->[4]{result}{content}[0]{text} // '', qr/Thing\.pm:2:.*sub thing/, 'and returns its matches');

	($c, $m, $e) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 95, method => 'tools/call', params => { name => 'jawnos_where', arguments => { name => 'Thing' } } },
		{ jsonrpc => '2.0', id => 96, method => 'tools/call', params => { name => 'jawnos_run', arguments => { command => 'grep -rn Thing lib' } } },
	);
	is($c, 0, 'where-then-shell-grep session exits 0') or diag("stderr: $e");
	ok(!$m->[1]{result}{isError}, 'after jawnos_where the shell grep of the name runs immediately');
	like($m->[1]{result}{content}[0]{text} // '', qr/Thing\.pm:1:.*package Thing/, 'with its matches');
}

# --- shell grep wrappers, subshells and substitutions all bounce -------------
{
	put_file("$repo/lib/WrapTargets.pm", "package WrapTargets;\n# WrapSh\n# WrapSub\n# WrapXargs\n# WrapFind\n# WrapEval\n# WrapTimeout\n# WrapEnv\n# WrapSubst\n# WrapBacktick\n1;\n");
	my @cases = (
		[ q{sh -c 'grep -rn WrapSh lib'}, qr/WrapSh/ ],
		[ q{(grep -rn WrapSub lib)}, qr/WrapSub/ ],
		[ q{echo lib/WrapTargets.pm | xargs grep -n WrapXargs}, qr/WrapXargs/ ],
		[ q{find lib -name WrapTargets.pm -exec grep -n WrapFind {} +}, qr/WrapFind/ ],
		[ q{eval 'grep -rn WrapEval lib'}, qr/WrapEval/ ],
		[ q{timeout 5 grep -rn WrapTimeout lib}, qr/WrapTimeout/ ],
		[ q{env LC_ALL=C grep -rn WrapEnv lib}, qr/WrapEnv/ ],
		[ q{echo $(grep -n WrapSubst lib/WrapTargets.pm)}, qr/WrapSubst/ ],
		[ q{echo `grep -n WrapBacktick lib/WrapTargets.pm`}, qr/WrapBacktick/ ],
		[ q{git grep -n Thing -- lib}, qr/Thing\.pm:1:.*package Thing/ ],
	);
	my @reqs;
	my $id = 100;
	for my $c (@cases) {
		push @reqs, { jsonrpc => '2.0', id => $id++, method => 'tools/call',
			params => { name => 'jawnos_run', arguments => { command => $c->[0] } } };
	}
	my $first_count = scalar @cases;
	for my $c (@cases) {
		push @reqs, { jsonrpc => '2.0', id => $id++, method => 'tools/call',
			params => { name => 'jawnos_run', arguments => { command => $c->[0] } } };
	}
	push @reqs,
		{ jsonrpc => '2.0', id => $id++, method => 'tools/call', params => { name => 'jawnos_run', arguments => { command => 'echo grep Thing' } } },
		{ jsonrpc => '2.0', id => $id++, method => 'tools/call', params => { name => 'jawnos_run', arguments => { command => q{printf '%s\n' 'grep Thing'} } } },
		{ jsonrpc => '2.0', id => $id++, method => 'tools/call', params => { name => 'jawnos_run', arguments => { command => 'git log --oneline --grep=Thing' } } };
	my ($c, $m, $e) = run_mcp_steps($repo, @reqs);
	is($c, 0, 'wrapper shell-grep session exits 0') or diag("stderr: $e");
	for my $i (0 .. $#cases) {
		my $cmd = $cases[$i][0];
		ok($m->[$i]{result}{isError}, "wrapper shape bounces: $cmd");
		like($m->[$i]{result}{content}[0]{text} // '', qr/refused: that command greps the name/,
			"with the run-bounce refusal: $cmd");
	}
	for my $i (0 .. $#cases) {
		my $j = $first_count + $i;
		my $cmd = $cases[$i][0];
		ok(!$m->[$j]{result}{isError}, "wrapper resend runs: $cmd");
		like($m->[$j]{result}{content}[0]{text} // '', $cases[$i][1], "and returns its match: $cmd");
	}
	my $base = 2 * scalar @cases;
	ok(!$m->[$base]{result}{isError}, 'echo grep Thing is not bounced');
	like($m->[$base]{result}{content}[0]{text} // '', qr/grep Thing/, 'and prints the text');
	ok(!$m->[$base + 1]{result}{isError}, 'printf of a grep string is not bounced');
	ok(!$m->[$base + 2]{result}{isError}, 'git log --grep=Thing is not bounced');
}

($code, $mread, $err) = run_mcp($repo, mcp_line({ jsonrpc => '2.0', id => 24, method => 'tools/call',
	params => { name => 'jawnos_run', arguments => { command => q{printf "mail jane@example.com about vagina\n"} } } }));
is($code, 0, 'MCP run call exits 0');
my $mrun_text = $mread->[0]{result}{content}[0]{text} // '';
($code, $mread, $err) = run_mcp($repo, mcp_line({ jsonrpc => '2.0', id => 27, method => 'tools/call',
	params => { name => 'jawnos_run', arguments => { command => q{printf "%s" "$JAWNOS_AGENT"} } } }));
like($mread->[0]{result}{content}[0]{text} // '', qr/^mcp/, 'jawnos_run also carries the agent label');
unlike($mrun_text, qr/jane\@example\.com|vagina/, 'jawnos_run filters command output');
like($mrun_text, qr/\[\[EMAIL_1\]\]/, 'jawnos_run gives an email placeholder');
like($mrun_text, qr/\[\[ANATOMY_1\]\]/, 'jawnos_run gives an anatomy placeholder');

# --- long tool calls run concurrently, not blocking other requests ---------
my $mconc;
($code, $mconc, $err) = run_mcp($repo,
	mcp_line({ jsonrpc => '2.0', id => 30, method => 'tools/call', params => { name => 'jawnos_run',
		arguments => { command => q{sleep 1; printf "slow-done\n"} } } })
	. mcp_line({ jsonrpc => '2.0', id => 31, method => 'tools/call', params => { name => 'jawnos_read',
		arguments => { path => 'jawnos/.worktrees/task/lib/Leak.pm' } } })
	. mcp_line({ jsonrpc => '2.0', id => 32, method => 'ping' }));
is($code, 0, 'MCP concurrent session exits 0') or diag("stderr: $err");
my %pos = map { $mconc->[$_]{id} => $_ } 0 .. $#$mconc;
ok(($pos{31} // 99) < ($pos{30} // -1), 'jawnos_read completes while jawnos_run is still sleeping');
ok(($pos{32} // 99) < ($pos{30} // -1), 'ping completes while jawnos_run is still sleeping');
my ($conc_run) = grep { $_->{id} && $_->{id} == 30 } @$mconc;
like($conc_run->{result}{content}[0]{text} // '', qr/slow-done/, 'the slow run still returns its output');

# --- a long call yields so the agent takes a turn before the prompt cache expires
{
	local $ENV{'JAWNOS_MCP_KEEP_WARM_SECONDS'} = 0.4;
	my $old = getcwd();
	chdir($repo) or die "chdir $repo: $!";
	my $yin;
	my $yout = gensym();
	my $yerr = gensym();
	my $ypid = open3($yin, $yout, $yerr, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	binmode($yin, ':raw');
	binmode($yout, ':raw');
	binmode($yerr, ':raw');
	my $ybuf = '';
	my $yse = '';
	my $exchange = sub {
		my ($req) = @_;
		my $line = mcp_line($req);
		my $off = 0;
		while ($off < length $line) {
			my $n = syswrite($yin, $line, length($line) - $off, $off);
			die "write yield request: $!" unless defined $n && $n > 0;
			$off += $n;
		}
		my $sel = IO::Select->new($yout, $yerr);
		while ($ybuf !~ /\n/) {
			my @ready = $sel->can_read(10);
			die 'timed out waiting for yielding MCP response' unless @ready;
			for my $fh (@ready) {
				my $n = sysread($fh, my $chunk, 65536);
				if (!defined $n || $n == 0) { $sel->remove($fh); next; }
				if (fileno($fh) == fileno($yout)) { $ybuf .= $chunk }
				else { $yse .= $chunk }
			}
		}
		my ($one, $rest) = split /\n/, $ybuf, 2;
		$ybuf = defined $rest ? $rest : '';
		return JSON::PP->new->utf8->decode($one);
	};
	my $r1 = $exchange->({ jsonrpc => '2.0', id => 90, method => 'tools/call', params => {
		name => 'jawnos_run', arguments => { command => q{sleep 1.1; printf "warm-done\n"}, timeout => 10 } } });
	my $t1 = $r1->{result}{content}[0]{text} // '';
	ok(!$r1->{result}{isError}, 'the yielded answer is not an error');
	like($t1, qr/still running after \d+s .*job [0-9a-fx]+/, 'a long run yields with a job id');
	like($t1, qr/jawnos_run with \{"job":"[0-9a-fx]+"\}/, 'and tells the agent how to keep waiting');
	like($t1, qr/prompt cache warm/, 'and why');
	my ($job) = $t1 =~ /job ([0-9a-fx]+)/;
	ok(defined $job && length $job, 'the job id is present');
	my ($final, $saw_wait);
	for my $i (0 .. 12) {
		my $r = $exchange->({ jsonrpc => '2.0', id => 91 + $i, method => 'tools/call', params => {
			name => 'jawnos_run', arguments => { job => ($job // 'missing') } } });
		my $txt = $r->{result}{content}[0]{text} // '';
		if ($txt =~ /warm-done/) { $final = $r; last; }
		$saw_wait = 1 if $txt =~ /still running/;
	}
	ok($saw_wait, 'a wait that finishes early returns still running again');
	ok($final, 'a later wait returns the final output');
	like($final ? ($final->{result}{content}[0]{text} // '') : '', qr/warm-done/, 'the final result carries the command output');
	my $rx = $exchange->({ jsonrpc => '2.0', id => 120, method => 'tools/call', params => {
		name => 'jawnos_run', arguments => { job => 'no-such-job' } } });
	ok($rx->{error}, 'an unknown job id is refused');
	close $yin;
	my $sel = IO::Select->new($yout, $yerr);
	while ($sel->count) {
		for my $fh ($sel->can_read(10)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			$yse .= $chunk if fileno($fh) == fileno($yerr);
		}
	}
	waitpid($ypid, 0);
	is($? >> 8, 0, 'the yielding MCP session exits 0') or diag("stderr: $yse");
}

# --- concurrent edits to the same file serialize on a cross-process lock -----
my $locked = "$wt/lib/Locked.pm";
put_file($locked, "package Locked;\nmy \$n = 0;\n1;\n");
my $lock_dir = "$repo/.git/jawnos-agent-write-locks";
make_path($lock_dir) unless -d $lock_dir;
my $lock_file = "$lock_dir/" . sha256_hex(abs_path($locked)) . '.lock';
sysopen(my $lock_fh, $lock_file, O_RDWR() | O_CREAT(), 0666)
	or die "open $lock_file: $!";
flock($lock_fh, LOCK_EX) or die "lock $lock_file: $!";
my $lock_in;
my $lock_out = gensym();
my $lock_err = gensym();
my $lock_pid = open3($lock_in, $lock_out, $lock_err, $^X, "$repo/scripts/agent_write.pl",
	'--patch', 'jawnos/.worktrees/task/lib/Locked.pm');
{
	local $SIG{PIPE} = 'IGNORE';
	print $lock_in '[{"old":"my $n = 0;","new":"my $n = 1;"}]';
	close $lock_in;
}
select(undef, undef, undef, 0.4);
my $early = waitpid($lock_pid, 1);
is($early, 0, 'a second edit waits while the target file is locked');
flock($lock_fh, LOCK_UN) or die "unlock $lock_file: $!";
close $lock_fh;
my $waited = $early == 0 ? waitpid($lock_pid, 0) : $early;
my $lock_code = $? >> 8;
my $lock_so = do { local $/; <$lock_out> };
my $lock_se = do { local $/; <$lock_err> };
is($lock_code, 0, 'the waiting edit succeeds after the lock is released')
	or diag("stderr: $lock_se");
like(read_raw($locked), qr/^my \$n = 1;$/m, 'the waiting edit applied after the lock was released');

# --- a serve-capable where.pl worker serves both calls without a new process ---
{
	put_file("$repo/scripts/where.pl", <<'FAKE');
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
	if (my $log = $ENV{AW_WHERE_BOOTS}) {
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
		print $c $J->encode({ ok => 1, code => 0, out => "named by help::things perl/help/topics_things.pl:12\n", err => '' }), "\n";
		close $c;
	}
	exit 0;
}
print "one-shot\n";
exit 0;
FAKE
	chmod(0755, "$repo/scripts/where.pl");
	my $boots = "$tmp/where-boots.log";
	unlink $boots;
	local $ENV{AW_WHERE_BOOTS} = $boots;
	my ($wc, $wm, $werr) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 80, method => 'initialize', params => { protocolVersion => '2025-03-26', clientInfo => { name => 'zed' } } },
		{ jsonrpc => '2.0', id => 81, method => 'tools/call', params => { name => 'jawnos_where', arguments => { name => 'thing' } } },
		{ jsonrpc => '2.0', id => 82, method => 'tools/call', params => { name => 'jawnos_where', arguments => { name => 'thing' } } },
	);
	is($wc, 0, 'the where-worker session exits 0') or diag("stderr: $werr");
	like($wm->[1]{result}{content}[0]{text} // '', qr/help::things/, 'the worker answers the first lookup');
	like($wm->[2]{result}{content}[0]{text} // '', qr/help::things/, 'and the second lookup');
	my @boots;
	if (open my $bfh, '<', $boots) {
		@boots = grep { /\S/ } <$bfh>;
		close $bfh;
	}
	is(scalar(@boots), 1, 'one persistent where worker serves both lookups');
}

# --- hints skip the where.pl and tests_for.pl subprocesses where they can ----
# A prose note is never a help topic's template: the doc write still asks
# tests_for.pl (tests claim docs) but not where.pl. A scratch (.shots/) write
# has neither a test mapping nor a help topic, so neither subprocess runs.
my $where_fake = "#!/usr/bin/perl\nif (my \$log = \$ENV{'AW_WHERE_LOG'}) { open(my \$fh, '>>', \$log) or die; print \$fh join(' ', \@ARGV), \"\\n\"; close \$fh; }\nprint \"named by help::things perl/help/topics_things.pl:12\\n\";\n";
for my $wr ("$repo/scripts/where.pl", "$wt/scripts/where.pl") {
	put_file($wr, $where_fake);
	chmod(0755, $wr);
}
my $where_log = "$tmp/where.log";
{
	local $ENV{AW_WHERE_LOG} = $where_log;
	put_file("$wt/docs/note.md", "doc note\n");
	($code, $out, $err) = run_aw($wt, "doc note two\n", 'docs/note.md');
	is($code, 0, 'a docs write succeeds') or diag("stderr: $err");
	like($out, qr/^tests: t\/fake-things\.t/m, 'docs write still asks tests_for.pl');
	unlike($out, qr/^help: /m, 'docs write skips the where.pl help lookup');
	is(read_raw($where_log), '', 'where.pl is not spawned for a prose write');
}
{
	unlink $where_log;
	local $ENV{AW_WHERE_LOG} = $where_log;
	($code, $out, $err) = run_aw($wt, "package WhereProbe;\n1;\n", 'lib/WhereProbe.pm');
	is($code, 0, 'a source write succeeds') or diag("stderr: $err");
	like($out, qr/^help: .*help::things/m, 'source write still shows the help topic');
	like(read_raw($where_log), qr/WhereProbe/, 'where.pl ran for a source write');
}
{
	unlink $where_log;
	my $tfor_log2 = "$tmp/tfor-scratch.log";
	unlink $tfor_log2;
	local $ENV{AW_WHERE_LOG} = $where_log;
	local $ENV{AW_TESTS_FOR_LOG} = $tfor_log2;
	make_path("$wt/.shots");
	($code, $out, $err) = run_aw($wt, "scratch note\n", '.shots/note.txt');
	is($code, 0, 'a scratch write succeeds') or diag("stderr: $err");
	like($out, qr/^tests: none \(prose, skill or scratch\)$/m, 'scratch write reports no tests');
	is(read_raw($where_log), '', 'where.pl is not spawned for a scratch write');
	is(read_raw($tfor_log2), '', 'tests_for.pl is not spawned for a scratch write');
}

# --- a batch write runs the claim guard once per worktree -------------------
# write-guard checks the worktree's claim and its linked slice job, not the
# file, so two files in one worktree need one guard call.
my $claim_log = "$tmp/claim-guard.log";
put_file("$repo/scripts/agent_claim.pl", <<'FAKE');
#!/usr/bin/perl
use JSON::PP ();
if (my $log = $ENV{AW_CLAIM_LOG}) {
	open(my $fh, '>>', $log) or die "open $log: $!";
	print $fh join(' ', @ARGV), "\n";
	close $fh;
}
my $cmd = @ARGV ? $ARGV[0] : '';
print JSON::PP->new->utf8->canonical->encode(
	$cmd eq 'warn'
		? { ok => JSON::PP::true, warnings => [] }
		: { ok => JSON::PP::true, claim => { id => '00000001' }, job => { id => '00000001', status => 'claimed' } }
), "\n";
exit 0;
FAKE
make_path("$repo/.git/agent-claims");
{
	local $ENV{AW_CLAIM_LOG} = $claim_log;
	my $batch = JSON::PP->new->utf8->encode([
		{ path => 'lib/BatchA.pm', content => "package BatchA;\n1;\n" },
		{ path => 'lib/BatchB.pm', content => "package BatchB;\n1;\n" },
	]);
	($code, $out, $err) = run_aw($wt, $batch, '--batch', '--no-hints');
	is($code, 0, 'a batch write of two files succeeds') or diag("stderr: $err\n$out");
	ok(-f "$wt/lib/BatchA.pm" && -f "$wt/lib/BatchB.pm", 'both batch files were written');
	my @calls = grep { length } split /\n/, read_raw($claim_log);
	my @guards = grep { /^write-guard\b/ } @calls;
	is(scalar(@guards), 1, 'write-guard runs once for a two-file batch in one worktree');
	my @warns = grep { /^warn\b/ } @calls;
	is(scalar(@warns), 1, 'warn runs once for the batch');
}

done_testing();
