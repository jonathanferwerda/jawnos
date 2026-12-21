#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl docs/agent-write-mcp.md
# covers:    jawnos_focus reads only the sections of one file related to a
#           query, with numbered lines, a range/omission header, privacy
#           filtering and clear answers for no match, index failure and bad
#           arguments.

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
my @long = map { "line $_" } 1 .. 60;
$long[10] = 'mail jane@example.com';
put_file("$repo/lib/Long.pm", join("\n", @long));
put_file("$repo/lib/Other.pm", "other one\nother two");
copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
	or die "copy agent_write_mcp.pl: $!";
chmod(0755, "$repo/scripts/agent_write_mcp.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";

put_file("$repo/scripts/code_index.pl", <<'FAKE');
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP ();

my $json = JSON::PP->new->utf8->canonical;
my $logline = sub {
	my ($text) = @_;
	if (my $log = $ENV{FOCUS_LOG}) {
		open(my $fh, '>>', $log) or die "open $log: $!";
		print $fh $text, "\n";
		close $fh;
	}
};
sub answer {
	my ($query) = @_;
	if ($query =~ /nomatch/) { return { ok => 1, matches => [] }; }
	if ($query =~ /fail/) { return { ok => 0, error => 'the code index is not built' }; }
	if ($query =~ /@/) { return { ok => 1, matches => [] }; }
	if ($query =~ /leak/) { return { ok => 1, model => 'fake', matches => [
		{ path => 'lib/testing@example.com.pm', start => 1, end => 2, name => 'testing@example.com', kind => 'sub', score => 0.9 },
	] }; }
	return { ok => 1, model => 'fake', matches => [
		{ path => 'lib/Long.pm', start => 10, end => 12, name => 'a', kind => 'sub', score => 0.9 },
		{ path => 'lib/Long.pm', start => 13, end => 15, name => 'b', kind => 'sub', score => 0.8 },
		{ path => 'lib/Long.pm', start => 40, end => 42, name => 'c', kind => 'sub', score => 0.7 },
		{ path => 'lib/Long.pm', start => 10, end => 42, name => 'whole', kind => 'sub', score => 0.5 },
		{ path => 'lib/Other.pm', start => 1, end => 2, name => 'd', kind => 'sub', score => 0.6 },
	] };
}
my @args = @ARGV;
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
		print $client $json->encode(answer($req->{query} // '')), "\n";
		close $client;
	}
	exit 0;
}
$logline->(join("\0", @args));
my $query = '';
for my $i (0 .. $#args) { $query = $args[$i + 1] if $args[$i] eq '--query' && $i < $#args; }
print $json->encode(answer($query)), "\n";
exit 0;
FAKE
chmod(0755, "$repo/scripts/code_index.pl");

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

my $log = "$tmp/focus.log";
local $ENV{FOCUS_LOG} = $log;
my ($code, $msgs, $err) = run_mcp_steps($repo,
	{ jsonrpc => '2.0', id => 1, method => 'tools/call',
	  params => { name => 'jawnos_focus', arguments => { path => 'lib/Long.pm', query => 'thing' } } },
	{ jsonrpc => '2.0', id => 2, method => 'tools/call',
	  params => { name => 'jawnos_focus', arguments => { path => 'lib/Long.pm', query => 'nomatch' } } },
	{ jsonrpc => '2.0', id => 3, method => 'tools/call',
	  params => { name => 'jawnos_focus', arguments => { path => 'lib/Long.pm', query => 'fail' } } },
	{ jsonrpc => '2.0', id => 4, method => 'tools/call',
	  params => { name => 'jawnos_focus', arguments => { path => 'lib/Long.pm' } } },
	{ jsonrpc => '2.0', id => 5, method => 'tools/call',
	  params => { name => 'jawnos_focus', arguments => { path => 'lib/Long.pm', query => 'testing@example.com' } } },
	{ jsonrpc => '2.0', id => 6, method => 'tools/call',
	  params => { name => 'jawnos_semantic', arguments => { query => 'leak' } } },
	{ jsonrpc => '2.0', id => 7, method => 'tools/call',
	  params => { name => 'jawnos_semantic', arguments => { query => 'thing', path => '../testing@example.com' } } },
	{ jsonrpc => '2.0', id => 8, method => 'tools/call',
	  params => { name => 'jawnos_grep', arguments => { pattern => 'testing@example.com(' } } },
);
is($code, 0, 'focus MCP session exits 0') or diag("stderr: $err");
my $text = $msgs->[0]{result}{content}[0]{text} // '';
is($msgs->[0]{result}{isError}, 0, 'focus result is not an error');
like($text, qr/^lib\/Long\.pm: lines 10-15, 40-42 of 60 \(51 lines omitted\)/m,
	'the header names the ranges and omitted count');
like($text, qr/^10\tline 10$/m, 'the first range starts numbered');
like($text, qr/^15\tline 15$/m, 'an adjacent range is merged');
like($text, qr/^42\tline 42$/m, 'the second range is included');
unlike($text, qr/^20\t/m, 'an unrelated line is omitted');
unlike($text, qr/other one/, 'another file\'s match is not included');
like($text, qr/^11\tmail \[\[EMAIL_1\]\]$/m, 'the selected lines are privacy filtered');
unlike($text, qr/jane\@example\.com/, 'the raw address is not returned');
my $nomatch = $msgs->[1]{result}{content}[0]{text} // '';
is($msgs->[1]{result}{isError}, 0, 'a no-match focus is not an error');
like($nomatch, qr/no indexed sections of lib\/Long\.pm/, 'a no-match focus names the file and query');
my $fail = $msgs->[2]{result}{content}[0]{text} // '';
is($msgs->[2]{result}{isError}, 1, 'an index failure is an error');
like($fail, qr/code index is not built/, 'the index error is returned');
ok($msgs->[3]{error}, 'a missing query is a JSON-RPC error');
is($msgs->[3]{error}{code}, -32602, 'missing query is -32602');
my $logged = read_raw($log);
ok(index($logged, "--paths\0lib/Long.pm") >= 0, 'focus passes --paths with the file to code_index.pl');

my $focus_nomatch = $msgs->[4]{result}{content}[0]{text} // '';
is($msgs->[4]{result}{isError}, 0, 'a no-match focus with an email query is not an error');
unlike($focus_nomatch, qr/testing\@example\.com/, 'a focus no-match message hides an email in the query');
like($focus_nomatch, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'and shows the email placeholder');
my $semantic = $msgs->[5]{result}{content}[0]{text} // '';
is($msgs->[5]{result}{isError}, 0, 'a semantic query succeeds');
unlike($semantic, qr/testing\@example\.com/, 'semantic rows hide an email in a path or name');
like($semantic, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'and show the email placeholder');
ok($msgs->[6]{error}, 'a semantic path with .. is refused');
unlike($msgs->[6]{error}{message} // '', qr/testing\@example\.com/, 'the semantic path error hides an email');
like($msgs->[6]{error}{message} // '', qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'with an email placeholder');
my $bad_pattern = $msgs->[7]{result}{content}[0]{text} // '';
is($msgs->[7]{result}{isError}, 1, 'an invalid grep pattern is an error');
unlike($bad_pattern, qr/testing\@example\.com/, 'the grep pattern error hides an email');
like($bad_pattern, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'with an email placeholder');

done_testing();
