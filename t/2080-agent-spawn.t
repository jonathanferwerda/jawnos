#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl scripts/agent_subagent.pl docs/agent-write-mcp.md .agents/skills/agent-write/SKILL.md .agents/skills/subagent-brief/SKILL.md
# covers:    the spawn_agent MCP tool runs a subagent loop over the filtered,
#           worktree-aware tools, scopes writes to its paths, refuses recursion
#           and shipping commands, passes the caller's model to the bridge, and
#           returns its final summary; the model bridge reports a bad request
#           cleanly.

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
	my $old = Cwd::getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$repo/lib/Thing.pm", "package Thing;\nsub thing {\n\treturn 'thing';\n}\n1;\n");
put_file("$repo/lib/Other.pm", "package Other;\n1;\n");
for my $name (qw(agent_write.pl agent_write_mcp.pl agent_subagent.pl)) {
	copy("$root/scripts/$name", "$repo/scripts/$name") or die "copy $name: $!";
	chmod(0755, "$repo/scripts/$name");
}
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";
put_file("$repo/scripts/tests_for.pl", <<'FAKE');
#!/usr/bin/perl
exit 0;
FAKE
chmod(0755, "$repo/scripts/tests_for.pl");
put_file("$repo/scripts/run_tests.pl", "#!/usr/bin/perl\nprint \"1..1\\nok 1 - fake pass\\n\";\nexit 0;\n");
chmod(0755, "$repo/scripts/run_tests.pl");
put_file("$repo/scripts/where.pl", "#!/usr/bin/perl\nprint \"named by help::things perl/help/topics_things.pl:12\\n\";\n");
chmod(0755, "$repo/scripts/where.pl");

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'test@example.com');
git_in($repo, 'config', 'user.name', 'Test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '.worktrees/task', '-b', 'agent/task'), 0, 'task worktree created');

my $fake_model = "$tmp/fake_model.pl";
put_file($fake_model, <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
use utf8;

use Getopt::Long qw(GetOptions);
use JSON::PP ();

my ($req_path, $res_path, $serve);
GetOptions('request=s' => \$req_path, 'result=s' => \$res_path, 'serve' => \$serve) or exit 2;
my $J = JSON::PP->new->utf8;
my $plain = JSON::PP->new->canonical;

sub out {
	my ($h) = @_;
	open(my $fh, '>:raw', $res_path) or exit 1;
	print $fh $J->encode($h), "\n";
	close $fh;
}

sub handle {
my $mode = $ENV{'SPAWN_FAKE_MODE'} // 'read';
if ($mode eq 'fail') {
	out({ ok => 0, error => 'fake model down' });
	return;
}
open(my $fh, '<:raw', $req_path) or do { out({ ok => 0, error => 'no request' }); return };
local $/;
my $raw = <$fh>;
close $fh;
my $req = eval { $J->decode(defined $raw ? $raw : '') } || {};
if (my $log = $ENV{'SPAWN_REQUEST_LOG'}) {
	open(my $logfh, '>>', $log) or die "open $log: $!";
	print $logfh $plain->encode($req), "\n";
	close $logfh;
}
my $msgs = ref $req->{messages} eq 'ARRAY' ? $req->{messages} : [];
my $turns = scalar grep { ($_->{role} // '') eq 'assistant' } @$msgs;
my $last = @$msgs && ref $msgs->[-1] eq 'HASH' ? ($msgs->[-1]{content} // '') : '';
my $text;
if ($mode eq 'read') {
	$text = $turns == 0
		? $plain->encode({ action => 'read', path => 'lib/Thing.pm' })
		: $plain->encode({ action => 'done', text => 'SAW:' . (index($last, 'thing') >= 0 ? 'thing' : 'nothing') });
}
elsif ($mode eq 'prose') {
	$text = 'Plain prose summary with no JSON action.';
}
elsif ($mode eq 'unicode') {
	$text = $plain->encode({ action => 'done', text => "UNI\x{2014}DONE" });
}
elsif ($mode eq 'write' || $mode eq 'write_outside' || $mode eq 'read_write') {
	$text = $turns == 0
		? $plain->encode({ action => 'write', path => '.worktrees/task/lib/Out.pm', content => "package Out;\n1;\n" })
		: $plain->encode({ action => 'done', text => 'OBS:' . $last });
}
elsif ($mode eq 'write_absolute_denied') {
	my $target = defined $ENV{'SPAWN_FAKE_PATH'} ? $ENV{'SPAWN_FAKE_PATH'} : '';
	$text = $turns == 0
		? $plain->encode({ action => 'write', path => $target, content => "package Denied;\n1;\n" })
		: $plain->encode({ action => 'done', text => 'OBS:' . $last });
}
elsif ($mode eq 'run_blocked' || $mode eq 'run_git') {
	my $cmd = $mode eq 'run_git' ? 'git commit -am x' : 'perl scripts/restart.pl';
	$text = $turns == 0
		? $plain->encode({ action => 'run', command => $cmd })
		: $plain->encode({ action => 'done', text => 'OBS:' . $last });
}
elsif ($mode eq 'bad_json') {
	$text = $turns == 0
		? '{"action":"read","path":"lib/Thing.pm"'
		: $plain->encode({ action => 'done', text => 'AFTER_RETRY' });
}
elsif ($mode eq 'unknown') {
	$text = $turns == 0
		? $plain->encode({ action => 'sql', query => 'select 1' })
		: $plain->encode({ action => 'done', text => 'OBS:' . $last });
}
elsif ($mode eq 'nested_deep') {
	# Every level spawns one more until the depth cap refuses the innermost spawn.
	$text = $turns == 0
		? $plain->encode({ action => 'spawn', task => 'deeper still', scope => 'read' })
		: $plain->encode({ action => 'done', text => 'DEEP:' . $last });
}
elsif ($mode =~ /^nested/) {
	# The nested child is the second process to ask this mode its first question;
	# a counter file under the temp dir tells the two first turns apart.
	my $count_file = (defined $ENV{'SPAWN_FAKE_COUNTER'} && length $ENV{'SPAWN_FAKE_COUNTER'})
		? $ENV{'SPAWN_FAKE_COUNTER'} : (File::Temp::tempdir(CLEANUP => 1) . '/counter');
	if ($turns == 0) {
		my $n = 0;
		if (open(my $cf, '<', $count_file)) { local $/; $n = (<$cf> // 0) + 0; close $cf; }
		$n++;
		if (open(my $cf, '>', $count_file)) { print $cf $n; close $cf; }
		if ($n > 1) {
			$text = $plain->encode({ action => 'done', text => 'nested child done' });
		}
		else {
			my $act = $mode eq 'nested' ? { action => 'spawn', task => 'nested read', scope => 'read' }
				: $mode eq 'nested_write_from_read' ? { action => 'spawn', task => 'nested write', scope => 'write', paths => ['lib/Out.pm'] }
				: { action => 'spawn', task => 'nested write', scope => 'write', paths => ['perl/Out.pm'] };
			$text = $plain->encode($act);
		}
	}
	else {
		$text = $plain->encode({ action => 'done', text => 'NESTED:' . $mode . ':' . $last });
	}
}
elsif ($mode eq 'xml') {
	$text = $turns == 0
		? "<invoke name=\"read\">\n<parameter name=\"path\">lib/Thing.pm</parameter>\n</invoke>"
		: $plain->encode({ action => 'done', text => 'XML:' . ($last =~ /one JSON/ ? 'BOUNCED' : 'NO') });
}
elsif ($mode eq 'cwd') {
	$text = $plain->encode({ action => 'done', text => 'CWD-OK' });
}
elsif ($mode eq 'pii') {
	$text = $plain->encode({ action => 'done', text => 'mail jane@example.com' });
}
elsif ($mode eq 'pii_path') {
	$text = $turns == 0
		? $plain->encode({ action => 'read', path => 'lib/[[EMAIL_1]]/Thing.pm' })
		: $plain->encode({ action => 'done', text => 'OBS:' . (index($last, 'EMAILPATH') >= 0 ? 'OK' : 'NO') });
}
elsif ($mode eq 'never') {
	$text = $plain->encode({ action => 'read', path => 'lib/Thing.pm' });
}
elsif ($mode eq 'batch') {
	$text = $turns == 0
		? $plain->encode({ actions => [
			{ action => 'read', path => 'lib/Thing.pm' },
			{ action => 'read', path => 'lib/Other.pm' },
		] })
		: $plain->encode({ action => 'done', text => 'BATCH:' . (($last =~ /\[1\/2\]/ && $last =~ /\[2\/2\]/ && $last =~ /package Thing/ && $last =~ /package Other/) ? 'OK' : 'BAD') });
}
elsif ($mode eq 'batch_write' || $mode eq 'batch_seven') {
	my @items = $mode eq 'batch_write'
		? ({ action => 'write', path => '.worktrees/task/lib/Out.pm', content => "package Out;\n1;\n" })
		: (map { { action => 'read', path => 'lib/Thing.pm' } } 1 .. 7);
	$text = $turns == 0
		? $plain->encode({ actions => \@items })
		: $plain->encode({ action => 'done', text => ($mode eq 'batch_seven'
			? ($last =~ /1 to 6/ ? 'LIMIT' : 'BAD')
			: ($last =~ /may carry only/ ? 'REFUSED' : 'BAD')) });
}
else {
	$text = $plain->encode({ action => 'done', text => 'MODE ' . $mode });
}
out({ ok => 1, text => $text });
}

if ($serve) {
	if (defined $ENV{'SPAWN_FAKE_BOOTS'}) {
		open(my $lfh, '>>', $ENV{'SPAWN_FAKE_BOOTS'});
		print $lfh "$$\n" if $lfh;
		close $lfh if $lfh;
	}
	$| = 1;
	while (defined(my $line = <STDIN>)) {
		$line =~ s/\r?\n$//;
		next unless length $line;
		my $job = eval { $J->decode($line) } or last;
		next unless ref $job eq 'HASH' && defined $job->{request} && defined $job->{result};
		$req_path = $job->{request};
		$res_path = $job->{result};
		handle();
	}
	exit 0;
}
handle();
FAKE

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
			# The max_turns clamp test runs 300 turns through the bridge; each turn
			# costs a file round-trip, so a loaded house takes ~50s for that one
			# spawn. Other MCP tests allow 20-25s.
			my @ready = $sel->can_read(180);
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

sub spawn_call {
	my ($id, $args, $mode, $env, $cwd) = @_;
	local $ENV{'SPAWN_FAKE_MODE'} = $mode;
	local $ENV{'JAWNOS_SUBAGENT_MODEL'} = $fake_model;
	my %restore;
	for my $k (sort keys %{ $env || {} }) {
		$restore{$k} = $ENV{$k};
		$ENV{$k} = $env->{$k};
	}
	my ($code, $msgs, $err) = run_mcp_steps($cwd || $repo,
		{ jsonrpc => '2.0', id => $id, method => 'tools/call',
		  params => { name => 'spawn_agent', arguments => $args } });
	for my $k (sort keys %restore) {
		if (defined $restore{$k}) { $ENV{$k} = $restore{$k} } else { delete $ENV{$k} }
	}
	return ($code, $msgs->[0], $err);
}

# --- the tool is listed and described for delegation -------------------------
my ($code, $mlist, $err) = run_mcp_steps($repo,
	{ jsonrpc => '2.0', id => 1, method => 'tools/list' });
is($code, 0, 'tools/list exits 0') or diag("stderr: $err");
my $tools = $mlist->[0]{result}{tools} || [];
is(scalar(@$tools), 24, 'tools/list returns twenty-four tools including spawn_agent, jawnos_fetch, jawnos_time, jawnos_claim, jawnos_cat, jawnos_media, jawnos_loiter, jawnos_goodbye, jawnos_survey and jawnos_privacy_scope');
my %by_name = map { $_->{name} => $_ } @$tools;
ok($by_name{jawnos_focus}, 'jawnos_focus is listed');
ok($by_name{jawnos_help}, 'jawnos_help is listed');
ok($by_name{jawnos_tests}, 'jawnos_tests is listed');
ok($by_name{jawnos_land}, 'jawnos_land is listed');
ok($by_name{jawnos_claim}, 'jawnos_claim is listed');
ok($by_name{jawnos_cat}, 'jawnos_cat is listed');
ok($by_name{jawnos_claims}, 'jawnos_claims is listed');
ok($by_name{jawnos_time}, 'jawnos_time is listed');
ok($by_name{spawn_agent}, 'spawn_agent is listed');
ok($by_name{jawnos_privacy_scope}, 'jawnos_privacy_scope is listed');
ok($by_name{jawnos_survey}, 'jawnos_survey is listed');
is_deeply($by_name{spawn_agent}{inputSchema}{required}, ['task'], 'spawn_agent requires task');
is_deeply($by_name{spawn_agent}{inputSchema}{properties}{scope}{enum}, ['read', 'write'], 'spawn_agent scope is read or write');
ok($by_name{spawn_agent}{inputSchema}{properties}{model}, 'spawn_agent accepts a model');
is($by_name{spawn_agent}{inputSchema}{properties}{model}{type}, 'string', 'the model argument is a string');
like($by_name{spawn_agent}{description} // '', qr/cannot see this thread/, 'spawn_agent says the brief must be self-contained');
like($by_name{spawn_agent}{description} // '', qr/never commits, pushes or restarts/, 'spawn_agent says a subagent cannot ship');
like($by_name{spawn_agent}{description} // '', qr/may start a nested subagent up to three levels/, 'spawn_agent says a subagent may nest, bounded');

# --- read scope: the subagent reads through the filtered tool and answers ----
{
	my ($c, $r) = spawn_call(10, { task => 'Look at the thing in lib/Thing.pm and report what it is.' }, 'read');
	is($c, 0, 'read spawn exits 0');
	ok(!$r->{error}, 'read spawn is not a JSON-RPC error');
	is($r->{result}{isError}, 0, 'read spawn is not an error result');
	is($r->{result}{content}[0]{text} // '', 'SAW:thing', 'subagent read the file and returned its summary');
}

# --- prose reply is accepted as the final answer -----------------------------
{
	my ($c, $r) = spawn_call(11, { task => 'Say something.' }, 'prose');
	is($r->{result}{isError}, 0, 'a prose final answer is not an error');
	like($r->{result}{content}[0]{text} // '', qr/Plain prose summary/, 'prose reply is returned as the summary');
}

# --- a subagent reply with private data is filtered -------------------------
{
	my ($c, $r) = spawn_call(13, { task => 'Return the address.' }, 'pii');
	is($r->{result}{isError}, 0, 'a reply containing a fixture email is not an error');
	my $text = $r->{result}{content}[0]{text} // '';
	unlike($text, qr/jane\@example\.com/, 'the subagent reply hides the fixture email');
	like($text, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'with an email label');
}

# --- a non-ASCII reply is parsed, not bounced on wide characters ------------
{
	my ($c, $r) = spawn_call(110, { task => 'Answer with a dash.' }, 'unicode');
	is($r->{result}{isError}, 0, 'a non-ASCII model reply does not fail the spawn');
	like($r->{result}{content}[0]{text} // '', qr/UNI\x{2014}DONE/, 'and the unicode summary is returned');
}

# --- a malformed action gets one bounce, then finishes -----------------------
{
	my ($c, $r) = spawn_call(12, { task => 'Read the thing.' }, 'bad_json');
	is($r->{result}{isError}, 0, 'bad JSON action recovers');
	is($r->{result}{content}[0]{text} // '', 'AFTER_RETRY', 'the retried turn completes the task');
}

# --- an XML tool-call reply is bounced back to a JSON action ---------------
{
	my ($c, $r) = spawn_call(120, { task => 'Read the thing.' }, 'xml');
	is($r->{result}{isError}, 0, 'an XML tool-call reply does not end the spawn');
	is($r->{result}{content}[0]{text} // '', 'XML:BOUNCED', 'the XML reply is bounced back to JSON');
}

# --- an unknown action is refused -------------------------------------------
{
	my ($c, $r) = spawn_call(13, { task => 'Try an unknown verb.' }, 'unknown');
	is($r->{result}{isError}, 0, 'unknown action does not fail the spawn');
	like($r->{result}{content}[0]{text} // '', qr/refused: a subagent may not "sql"/, 'a subagent may not use an access-gated verb like sql');
}

# --- a subagent may start a nested subagent, bounded by depth and tree -------
{
	my $counter = "$tmp/nested-counter";
	unlink $counter;
	my ($c, $r) = spawn_call(60, { task => 'Start a nested read.' }, 'nested', { SPAWN_FAKE_COUNTER => $counter });
	is($r->{result}{isError}, 0, 'a nested spawn succeeds');
	like($r->{result}{content}[0]{text} // '', qr/NESTED:nested:.*nested child done/s, 'the nested read child ran and its summary came back to the child');
}
{
	my $counter = "$tmp/nested-write-counter";
	unlink $counter;
	my ($c, $r) = spawn_call(61, { task => 'Try a nested write from read.' }, 'nested_write_from_read', { SPAWN_FAKE_COUNTER => $counter });
	is($r->{result}{isError}, 0, 'a read-scope nested write attempt still completes');
	like($r->{result}{content}[0]{text} // '', qr/read-scope subagent may not start a write-scope subagent/, 'a read-scope child may not start a write-scope child');
}
{
	my $counter = "$tmp/nested-outside-counter";
	unlink $counter;
	my ($c, $r) = spawn_call(62, { task => 'Try a nested write outside.', scope => 'write', paths => ['.worktrees/task/lib'] }, 'nested_write_outside', { SPAWN_FAKE_COUNTER => $counter });
	is($r->{result}{isError}, 0, 'a nested write outside attempt still completes');
	like($r->{result}{content}[0]{text} // '', qr/nested write path perl\/Out\.pm is outside this subagent's allowed paths/, 'a nested write path outside the parent scope is refused');
}
{
	my $counter = "$tmp/nested-deep-counter";
	unlink $counter;
	my ($c, $r) = spawn_call(63, { task => 'Nest deep.' }, 'nested_deep', { SPAWN_FAKE_COUNTER => $counter });
	is($r->{result}{isError}, 0, 'a deeply nested spawn still completes');
	like($r->{result}{content}[0]{text} // '', qr/deepest level \(3\) may not start another subagent/, 'a subagent at the deepest level may not start another');
}

# --- read scope refuses writes, and nothing lands in the worktree ------------
{
	unlink "$wt/lib/Out.pm";
	my ($c, $r) = spawn_call(14, { task => 'Write a file.', scope => 'read' }, 'read_write');
	is($r->{result}{isError}, 0, 'read-scope write attempt still completes');
	like($r->{result}{content}[0]{text} // '', qr/read-only/, 'read scope tells the subagent it is read-only');
	ok(!-e "$wt/lib/Out.pm", 'read scope wrote no file');
}

# --- write scope writes inside its paths -------------------------------------
{
	unlink "$wt/lib/Out.pm";
	my ($c, $r) = spawn_call(15, {
		task => 'Create the file.',
		scope => 'write',
		paths => ['.worktrees/task/lib'],
	}, 'write');
	is($r->{result}{isError}, 0, 'write spawn succeeds') or diag('got: ' . ($r->{result}{content}[0]{text} // ''));
	ok(-f "$wt/lib/Out.pm", 'write scope wrote the file in the worktree');
	is(read_raw("$wt/lib/Out.pm"), "package Out;\n1;\n", 'the written content is exact');
	ok(!-e "$repo/lib/Out.pm", 'the primary checkout was not touched');
}

# --- write scope refuses a path outside its allowed paths --------------------
{
	unlink "$wt/lib/Out.pm";
	my ($c, $r) = spawn_call(16, {
		task => 'Create the file.',
		scope => 'write',
		paths => ['.worktrees/task/lib/Allowed.pm'],
	}, 'write_outside');
	is($r->{result}{isError}, 0, 'out-of-scope write attempt still completes');
	like($r->{result}{content}[0]{text} // '', qr/not one of this subagent's allowed paths/, 'out-of-scope write is refused');
	ok(!-e "$wt/lib/Out.pm", 'out-of-scope write wrote nothing');
}

# --- an absolute primary path to a denied release dir is refused even in . scope
{
	my $denied = "$repo/desktop/mkosi/agent-deny-test.txt";
	unlink $denied;
	my ($c, $r) = spawn_call(50, {
		task => 'Write the image build file.',
		scope => 'write',
		paths => ['.'],
	}, 'write_absolute_denied', { SPAWN_FAKE_PATH => $denied });
	is($r->{result}{isError}, 0, 'absolute denied write attempt still completes');
	like($r->{result}{content}[0]{text} // '', qr/not one of this subagent's allowed paths/,
		'absolute primary release path is canonicalized and denied in . scope');
	ok(!-e $denied, 'denied absolute path wrote nothing');
}

# --- run refuses shipping and restarting commands ----------------------------
for my $case ([17, 'run_blocked', qr/restart\/land\/bump\/publish/, 'a restart script'],
              [18, 'run_git', qr/may not commit, push/, 'git commit']) {
	my ($id, $mode, $re, $label) = @$case;
	my ($c, $r) = spawn_call($id, { task => 'Do a forbidden command.' }, $mode);
	is($r->{result}{isError}, 0, "$label attempt still completes");
	like($r->{result}{content}[0]{text} // '', $re, "$label is refused");
}

# --- a failed model call is an error result with the reason ------------------
{
	my ($c, $r) = spawn_call(19, { task => 'Will fail.' }, 'fail');
	is($c, 0, 'failed-model spawn exits 0');
	is($r->{result}{isError}, 1, 'failed-model spawn is an error result');
	like($r->{result}{content}[0]{text} // '', qr/fake model down/, 'the model error is returned');
}

# --- recursion is refused at the tool boundary and in bad arguments ----------
{
	my ($c, $r) = spawn_call(20, { task => 'Nested.' }, 'read', { JAWNOS_SUBAGENT_DEPTH => 3 });
	is($r->{result}{isError}, 1, 'a depth-3 server refuses spawn_agent');
	like($r->{result}{content}[0]{text} // '', qr/deepest level \(3\) may not start another subagent/, 'the recursion refusal names the rule');
}
{
	my ($c, $r) = spawn_call(21, { task => 'x', scope => 'write' }, 'read');
	ok($r->{error}, 'write scope without paths is a JSON-RPC error');
	is($r->{error}{code}, -32602, 'missing paths is -32602');
	like($r->{error}{message} // '', qr/write scope needs a non-empty paths list/, 'the error says paths are required');
}
{
	my ($c, $r) = spawn_call(22, { task => '' }, 'read');
	ok($r->{error}, 'empty task is a JSON-RPC error');
	is($r->{error}{code}, -32602, 'empty task is -32602');
}
{
	my ($c, $r) = spawn_call(25, { task => 'x', scope => 'write', paths => ['../testing@example.com'] }, 'read');
	ok($r->{error}, 'a disallowed spawn path is a JSON-RPC error');
	unlike($r->{error}{message} // '', qr/testing\@example\.com/, 'the spawn path error hides an email');
	like($r->{error}{message} // '', qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'with an email placeholder');
}

# --- the spawned prompt hides emails in the task, cwd and allowed paths ----
{
	my $spawn_dir = "$repo/testing\@example.com";
	make_path($spawn_dir);
	my $req_log = "$tmp/spawn-request.log";
	unlink $req_log;
	my ($c, $r) = spawn_call(24, {
		task => 'Find testing@example.com in the files.',
		scope => 'write',
		paths => [ 'lib/testing@example.com.pm' ],
	}, 'cwd', { SPAWN_REQUEST_LOG => $req_log }, $spawn_dir);
	is($r->{result}{isError}, 0, 'a spawn from an email-named folder succeeds');
	is($r->{result}{content}[0]{text} // '', 'CWD-OK', 'the summary came back');
	my $logged = read_raw($req_log);
	unlike($logged, qr/testing\@example\.com/, 'the spawned prompt hides emails in the task, cwd and allowed paths');
	like($logged, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'and shows the email placeholder');
	like($logged, qr/Working folder: [^\n]*\[\[EMAIL_\d+\]\]/, 'the working folder is filtered');
	like($logged, qr/Allowed paths: lib\/\[\[EMAIL_\d+\]\]/, 'the allowed path is filtered');
}

# --- the caller's model is passed to the bridge ------------------------------
{
	my $req_log = "$tmp/spawn-model.log";
	unlink $req_log;
	my ($c, $r) = spawn_call(26, {
		task  => 'Use the parent model.',
		model => 'alibaba_subscription:deepseek-v4.1-flash-1214',
	}, 'prose', { SPAWN_REQUEST_LOG => $req_log });
	is($r->{result}{isError}, 0, 'a spawn with an explicit model succeeds');
	my ($line) = split /\n/, read_raw($req_log);
	my $req = eval { JSON::PP->new->utf8->decode($line) } || {};
	is($req->{model} // '', 'alibaba_subscription:deepseek-v4.1-flash-1214',
		'the model reaches the bridge request');
}
{
	my ($c, $r) = spawn_call(27, { task => 'x', model => '' }, 'read');
	ok($r->{error}, 'an empty model is a JSON-RPC error');
	is($r->{error}{code}, -32602, 'empty model is -32602');
}
{
	my ($c, $r) = spawn_call(28, { task => 'x', model => "bad\nmodel" }, 'read');
	ok($r->{error}, 'a control character in model is a JSON-RPC error');
}

# --- the model bridge boots once for the whole subagent ----------------------
{
	my $boots = "$tmp/bridge-boots.txt";
	unlink $boots;
	my ($c, $r) = spawn_call(23, { task => 'Read the thing.' }, 'read', { SPAWN_FAKE_BOOTS => $boots });
	is($r->{result}{isError}, 0, 'a persistent-bridge spawn succeeds');
	is($r->{result}{content}[0]{text} // '', 'SAW:thing', 'and the read turn reached the summary');
	open(my $bfh, '<', $boots) or die "open $boots: $!";
	my @boots = grep { /\S/ } <$bfh>;
	close $bfh;
	is(scalar(@boots), 1, 'the model bridge boots once across the subagent turns');
}

# --- an idle bridge is reused by the next subagent ---------------------------
{
	my $boots = "$tmp/bridge-reuse-boots.txt";
	unlink $boots;
	local $ENV{'SPAWN_FAKE_MODE'} = 'read';
	local $ENV{'JAWNOS_SUBAGENT_MODEL'} = $fake_model;
	local $ENV{'SPAWN_FAKE_BOOTS'} = $boots;
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 30, method => 'tools/call',
		  params => { name => 'spawn_agent', arguments => { task => 'Read the thing.' } } },
		{ jsonrpc => '2.0', id => 31, method => 'tools/call',
		  params => { name => 'spawn_agent', arguments => { task => 'Read the thing again.' } } },
	);
	is($code, 0, 'a two-spawn session exits 0') or diag("stderr: $err");
	is($msgs->[0]{result}{content}[0]{text} // '', 'SAW:thing', 'the first subagent finishes');
	is($msgs->[1]{result}{content}[0]{text} // '', 'SAW:thing', 'the second subagent finishes');
	my @boots;
	if (open my $bfh, '<', $boots) {
		@boots = grep { /\S/ } <$bfh>;
		close $bfh;
	}
	is(scalar(@boots), 1, 'an idle model bridge is reused by the next subagent');
}

# --- the bridge script fails cleanly on a missing request --------------------
{
	my $res = "$tmp/bridge-result.json";
	my $code = system($^X, "$repo/scripts/agent_subagent.pl",
		'--request', "$tmp/does-not-exist.json", '--result', $res);
	my $rc = $code >> 8;
	is($rc, 1, 'the bridge exits 1 on a missing request');
	my $out = eval { JSON::PP->new->utf8->decode(read_raw($res)) } || {};
	is($out->{ok}, 0, 'the bridge result says ok is false');
	like($out->{error} // '', qr/cannot read request/, 'the bridge names the read failure');
}

# --- a subagent has the agent's own turn and time budget --------------------
{
	my ($c, $r) = spawn_call(40, { task => 'Never finish.' }, 'never');
	is($r->{result}{isError}, 1, 'a subagent that never finishes is an error result');
	like($r->{result}{content}[0]{text} // '', qr/used all 60 turns/, 'the default turn cap is 60, the Coding agent\'s own default');
}
{
	my ($c, $r) = spawn_call(41, { task => 'Never finish.', max_turns => 500 }, 'never');
	like($r->{result}{content}[0]{text} // '', qr/used all 300 turns/, 'the turn cap clamps to 300');
}

# --- a subagent gets its own survey budget, not the parent thread's ----------
{
	my $mcp = read_raw("$repo/scripts/agent_write_mcp.pl");
	like($mcp, qr/mcp_survey_declare\(\$survey_key, \$scope eq 'write' \? 'build' : 'research'\)/,
		'a read-scope subagent is declared research on its own survey key; a write-scope one is build');
	like($mcp, qr/\$opt->\{survey_key\} = \$survey_key/, 'the survey key rides the subagent options');
	like($mcp, qr/call_tool\(\$tool, \$targs, \{[^}]*survey_key => \$opt->\{survey_key\}/s,
		'its tool calls run under its own survey key');
	like($mcp, qr/sub mcp_survey_drop/, 'a finished subagent\'s survey state is dropped');
	like($mcp, qr/\$SPAWN_LIMIT = 6/, 'six subagents may run at once');
}
{
	my $mcp = read_raw("$repo/scripts/agent_write_mcp.pl");
	my ($key_line) = $mcp =~ /(#spawn-.*)/;
	ok(defined $key_line, 'the subagent survey key is namespaced apart from the parent scope');
}

# --- the model request carries no forced thinking slot -----------------------
{
	my $req_log = "$tmp/spawn-think.log";
	unlink $req_log;
	my ($c, $r) = spawn_call(46, { task => 'Say something.' }, 'prose', { SPAWN_REQUEST_LOG => $req_log });
	my ($line) = split /\n/, read_raw($req_log);
	my $req = eval { JSON::PP->new->utf8->decode($line) } || {};
	is($req->{thinking} // '', '', 'the subagent request leaves thinking to the bridge (the Coding agent\'s configured level)');
}

# --- a batch of read-only actions runs in one turn ---------------------------
{
	my ($c, $r) = spawn_call(42, { task => 'Read two files.' }, 'batch');
	is($r->{result}{isError}, 0, 'a batched read spawn succeeds') or diag('got: ' . ($r->{result}{content}[0]{text} // ''));
	is($r->{result}{content}[0]{text} // '', 'BATCH:OK', 'a batch runs both reads and returns both observations');
}
{
	unlink "$wt/lib/Out.pm";
	my ($c, $r) = spawn_call(43, { task => 'Write in a batch.', scope => 'write', paths => ['.worktrees/task/lib'] }, 'batch_write');
	is($r->{result}{content}[0]{text} // '', 'REFUSED', 'a batch refuses a write item') or diag('got: ' . ($r->{result}{content}[0]{text} // ''));
	ok(!-e "$wt/lib/Out.pm", 'and writes nothing');
}
{
	my ($c, $r) = spawn_call(44, { task => 'Too many.' }, 'batch_seven');
	like($r->{result}{content}[0]{text} // '', qr/LIMIT/, 'a batch over the cap is refused');
}

# --- a placeholder path in a subagent action restores to the real path ------
{
	make_path("$repo/lib/testing\@example.com");
	put_file("$repo/lib/testing\@example.com/Thing.pm", "package Thing;\n# EMAILPATH\n1;\n");
	my ($c, $r) = spawn_call(45, { task => 'Read lib/testing@example.com/Thing.pm.' }, 'pii_path');
	is($r->{result}{isError}, 0, 'a spawn whose action path has a placeholder succeeds');
	is($r->{result}{content}[0]{text} // '', 'OBS:OK', 'the placeholder path is restored before the read');
}

# --- a direct read restores a privacy placeholder in its path argument -------
{
	make_path("$repo/lib/testing\@example.com");
	put_file("$repo/lib/testing\@example.com/Thing.pm", "package Thing;\n# EMAILPATH\n1;\n");
	my ($code, $msgs, $err) = run_mcp_steps($repo,
		{ jsonrpc => '2.0', id => 46, method => 'tools/call',
		  params => { name => 'jawnos_run', arguments => { command => 'printf testing@example.com' } } },
		{ jsonrpc => '2.0', id => 47, method => 'tools/call',
		  params => { name => 'jawnos_read', arguments => { path => 'lib/[[EMAIL_1]]/Thing.pm' } } },
	);
	is($code, 0, 'the placeholder read session exits 0') or diag("stderr: $err");
	my $run_text = $msgs->[0]{result}{content}[0]{text} // '';
	like($run_text, qr/\[\[EMAIL_1\]\]/, 'the run output allocates the email placeholder');
	my $read = $msgs->[1]{result}{content}[0]{text} // '';
	like($read, qr/EMAILPATH/, 'jawnos_read restores the placeholder path and reads the file');
}

# --- the model bridge retries a rate-limited call ----------------------------
{
	my $house = "$tmp/house";
	make_path("$house/perl");
	put_file("$house/perl/Manager.pl", <<'STUB');
package subs;
use strict;
use warnings;
our $calls = 0;
sub coding_conversation_config { return { model => 'fake-model', fallback => '', thinking => '' }; }
sub setting_grabber { return 'fake-model'; }
sub ai_chat_parts_with_fallback {
	$calls++;
	if (open(my $fh, '>', $ENV{'SPAWN_CALLS'})) { print $fh $calls; close $fh; }
	return (undef, 'could not reach the model: Too Many Requests') if $calls < 3;
	return ([ { type => 'text', text => '{"action":"done","text":"RETRIED"}' } ], undef);
}
sub ai_parts_text {
	my ($parts, $type) = @_;
	join '', map { $_->{text} } grep { ($_->{type} // '') eq $type } @{ $parts || [] };
}
sub privacy_filter_index_state { return {}; }
sub privacy_filter_apply { return $_[1]; }
1;
STUB
	my $req = "$tmp/rate-req.json";
	put_file($req, '{"messages":[{"role":"user","content":"hi"}]}');
	my $res = "$tmp/rate-res.json";
	my $calls_file = "$tmp/rate-calls.txt";
	unlink $res, $calls_file;
	{
		local $ENV{'JAWNOS_SUBAGENT_HOME'} = $house;
		local $ENV{'JAWNOS_SUBAGENT_RETRY_SECONDS'} = '0';
		local $ENV{'SPAWN_CALLS'} = $calls_file;
		my $code = system($^X, "$repo/scripts/agent_subagent.pl", '--request', $req, '--result', $res);
		is($code >> 8, 0, 'the bridge succeeds after a rate limit clears');
	}
	my $out = eval { JSON::PP->new->utf8->decode(read_raw($res)) } || {};
	is($out->{ok}, 1, 'the retried call returns ok');
	like($out->{text} // '', qr/RETRIED/, 'and the answer from the retry is used');
	is(read_raw($calls_file), '3', 'the model was called three times');
}

# --- an unreachable caller model falls back to the configured coding model ---
{
	my $house = "$tmp/house-fallback";
	make_path("$house/perl");
	put_file("$house/perl/Manager.pl", <<'STUB');
package subs;
use strict;
use warnings;
sub coding_conversation_config { return { model => 'house:configured', fallback => '', thinking => '' }; }
sub setting_grabber { return 'house:configured'; }
sub ai_model_resolve_name { return $_[0]; }
sub ai_chat_parts_with_fallback {
	my ($model, $fallback) = @_;
	if (open(my $fh, '>', $ENV{'SPAWN_FALLBACK_LOG'})) { print $fh "$model|$fallback"; close $fh; }
	return (undef, 'could not reach the model: Forbidden') unless defined $fallback && $fallback eq 'house:configured';
	return ([ { type => 'text', text => '{"action":"done","text":"FELL_BACK"}' } ], undef);
}
sub ai_parts_text {
	my ($parts, $type) = @_;
	join '', map { $_->{text} } grep { ($_->{type} // '') eq $type } @{ $parts || [] };
}
sub privacy_filter_index_state { return {}; }
sub privacy_filter_apply { return $_[1]; }
1;
STUB
	my $req = "$tmp/fallback-req.json";
	put_file($req, '{"messages":[{"role":"user","content":"hi"}],"model":"trial:exhausted"}');
	my $res = "$tmp/fallback-res.json";
	my $log = "$tmp/fallback-log.txt";
	unlink $res, $log;
	{
		local $ENV{'JAWNOS_SUBAGENT_HOME'} = $house;
		local $ENV{'SPAWN_FALLBACK_LOG'} = $log;
		my $code = system($^X, "$repo/scripts/agent_subagent.pl", '--request', $req, '--result', $res);
		is($code >> 8, 0, 'the bridge succeeds when the fallback answers');
	}
	is(read_raw($log), 'trial:exhausted|house:configured', 'the configured model is passed as the fallback');
	my $out = eval { JSON::PP->new->utf8->decode(read_raw($res)) } || {};
	is($out->{ok}, 1, 'the fallback answer is returned');
	like($out->{text} // '', qr/FELL_BACK/, 'and its text is used');
}

done_testing();
