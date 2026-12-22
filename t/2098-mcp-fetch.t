#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl lib/JawnOS/Domain/UrlPublic.pm lib/JawnOS/Domain/Web.pm lib/JawnOS/Domain/Loader.pm docs/agent-write-mcp.md
# covers:    the MCP jawnos_fetch tool - listed with a required url; bad
#           arguments are JSON-RPC errors; a loopback, LAN literal or userinfo
#           address is refused before any fetch (the real Domain/UrlPublic.pm
#           guard); with the guard stubbed to allow, a local test page fetches
#           as headed lines plus title and resolved links with script content
#           stripped, a redirect is followed to its judged target, plain text
#           passes, a binary content type and a 404 are tool errors, and
#           max_chars trims with a marker. The Coding agent's own web_fetch
#           (Guard/Off) is pinned by t/1364; subagents get the fetch verb via
#           this tool (t/2080 pins the spawn verbs' shape).

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IO::Socket::INET ();
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
eval { require Mojo::UserAgent; require Mojo::DOM; require Mojo::URL; 1 }
	or plan skip_all => 'Mojo::UserAgent/Mojo::DOM are required for the fetch path';

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
	or die "copy agent_write_mcp.pl: $!";
chmod(0755, "$repo/scripts/agent_write_mcp.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";
copy("$root/lib/JawnOS/Domain/UrlPublic.pm", "$repo/lib/JawnOS/Domain/UrlPublic.pm")
	or die "copy UrlPublic.pm: $!";

# One-shot pages on loopback. Phase A never reaches them (the real guard
# refuses loopback before any request); phase B stubs the guard in the temp
# copy so the fetch/extraction path runs against this server offline.
my $page_html = '<html><head><title>Fetch Test Page</title></head><body>'
	. '<script>SCRIPT_SECRET_TOKEN</script>'
	. '<h1>Hello fetch heading</h1><p>body paragraph for fetch</p>'
	. '<a href="/other">next page</a></body></html>';
my $long_html = '<html><head><title>Long</title></head><body><p>'
	. ('x' x 1500) . '</p></body></html>';

my ($rd, $wr);
pipe($rd, $wr) or die "pipe: $!";
my $server_pid = fork();
die "fork: $!" unless defined $server_pid;
if ($server_pid == 0) {
	close $rd;
	my $srv = IO::Socket::INET->new(
		LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 8, ReuseAddr => 1, Proto => 'tcp')
		or POSIX::_exit(127);
	my $port = $srv->sockport;
	print $wr "$port\n";
	close $wr;
	while (my $client = $srv->accept) {
		my $req = <$client> // '';
		my ($path) = $req =~ m{^[A-Z]+\s+(\S+)};
		$path //= '/';
		my ($status, $type, $body);
		if ($path eq '/page') {
			($status, $type, $body) = ('200 OK', 'text/html', $page_html);
		}
		elsif ($path eq '/plain') {
			($status, $type, $body) = ('200 OK', 'text/plain', "plain body line\n");
		}
		elsif ($path eq '/redir') {
			print $client "HTTP/1.1 302 Found\r\nLocation: /page\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
			close $client;
			next;
		}
		elsif ($path eq '/binary') {
			($status, $type, $body) = ('200 OK', 'application/octet-stream', "\x00\x01\x02");
		}
		elsif ($path eq '/long') {
			($status, $type, $body) = ('200 OK', 'text/html', $long_html);
		}
		else {
			($status, $type, $body) = ('404 Not Found', 'text/plain', 'nope');
		}
		print $client "HTTP/1.1 $status\r\nContent-Type: $type\r\n"
			. 'Content-Length: ' . length($body) . "\r\nConnection: close\r\n\r\n" . $body;
		close $client;
	}
	POSIX::_exit(0);
}
close $wr;
my $port = <$rd>;
chomp $port;
close $rd;
plan skip_all => 'local test server did not start' unless $port =~ /^\d+$/;
# The test URLs use the name localhost, not the dotted loopback literal: the
# privacy outbound check refuses an address-shaped string before the guard
# is consulted, and phase A wants the guard itself to do the refusing.
my $base = "http://localhost:$port";

sub mcp_line {
	return JSON::PP->new->utf8->encode($_[0]) . "\n";
}

sub run_mcp_steps {
	my (@requests) = @_;
	local $ENV{'JAWNOS_MCP_LOG_OFF'} = 1;
	my $old = getcwd();
	chdir($repo) or die "chdir $repo: $!";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	binmode($in, ':raw');
	binmode($out, ':raw');
	binmode($err, ':raw');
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
			my @ready = $sel->can_read(30);
			die 'timed out waiting for MCP response' unless @ready;
			for my $fh (@ready) {
				my $n = sysread($fh, my $chunk, 65536);
				if (!defined $n || $n == 0) { $sel->remove($fh); next; }
				$buf .= $chunk if fileno($fh) == fileno($out);
			}
		}
		my $msg = eval { JSON::PP->new->utf8->decode($buf) };
		push @msgs, defined $msg ? $msg : { parse_error => "$@" };
	}
	close $in;
	waitpid($pid, 0);
	return \@msgs;
}

sub call_req {
	my ($id, $args) = @_;
	return { jsonrpc => '2.0', id => $id, method => 'tools/call',
		params => { name => 'jawnos_fetch', arguments => $args } };
}

my $init = {
	jsonrpc => '2.0', id => 1, method => 'initialize',
	params => { protocolVersion => '2024-11-05', clientInfo => { name => 'zed-fetch-test' } },
};

# Phase A: the real public-http guard. Nothing may be fetched from a private,
# local or userinfo address, and bad arguments never reach the network.
my $msgs = run_mcp_steps(
	$init,
	{ jsonrpc => '2.0', id => 2, method => 'tools/list', params => {} },
	call_req(3, {}),
	call_req(4, { url => 'ftp://example.com/x' }),
	call_req(5, { url => "$base/page" }),
	call_req(6, { url => 'https://user:pass@8.8.8.8/x' }),
	call_req(7, { url => 'http://192.168.0.1/x' }),
	call_req(8, { url => 'https://example.com/', bogus => 1 }),
);

my ($listed) = grep { $_->{name} eq 'jawnos_fetch' } @{ $msgs->[1]{result}{tools} // [] };
ok($listed, 'tools/list offers jawnos_fetch') or diag(JSON::PP->new->canonical->encode($msgs->[1]));
is_deeply($listed->{inputSchema}{required}, ['url'], 'url is the one required argument')
	or diag(JSON::PP->new->canonical->encode($listed));
ok(exists $listed->{inputSchema}{properties}{max_chars}, 'max_chars is an optional argument');
ok($msgs->[2]{error}, 'a missing url is a JSON-RPC error')
	or diag(JSON::PP->new->canonical->encode($msgs->[2]));
ok($msgs->[3]{error}, 'a non-http(s) url is a JSON-RPC error');
for my $i (4, 5, 6) {
	my $r = $msgs->[$i];
	is($r->{result}{isError}, 1, "call " . ($i + 1) . " is a tool error") or diag(JSON::PP->new->encode($r));
	like($r->{result}{content}[0]{text}, qr/refused/, 'call ' . ($i + 1) . ' says refused');
}
ok($msgs->[7]{error}, 'an unknown argument is a JSON-RPC error');

# Phase B: stub the guard in the temp copy only (the shipped file is pinned
# by t/264) so extraction runs against the loopback test server.
put_file("$repo/lib/JawnOS/Domain/UrlPublic.pm",
	"package subs;\n# test stub: allow every address so the fetch path runs offline\nsub url_public_http_ok { return 1; }\n1;\n");

$msgs = run_mcp_steps(
	$init,
	call_req(2, { url => "$base/page" }),
	call_req(3, { url => "$base/redir" }),
	call_req(4, { url => "$base/plain" }),
	call_req(5, { url => "$base/binary" }),
	call_req(6, { url => "$base/long", max_chars => 200 }),
	call_req(7, { url => "$base/nope" }),
);

my $page = $msgs->[1]{result}{content}[0]{text} // '';
is($msgs->[1]{result}{isError}, 0, 'a public page fetches') or diag($page);
like($page, qr/^UNTRUSTED WEB CONTENT/, 'the answer is headed as untrusted data');
like($page, qr/^TITLE: Fetch Test Page$/m, 'the page title is kept');
like($page, qr/Hello fetch heading/, 'headings are kept');
like($page, qr/body paragraph for fetch/, 'paragraphs are kept');
like($page, qr/next page -> \Q$base\E\/other/, 'relative links are resolved against the page');
unlike($page, qr/SCRIPT_SECRET_TOKEN/, 'script content is stripped');

my $redir = $msgs->[2]{result}{content}[0]{text} // '';
is($msgs->[2]{result}{isError}, 0, 'a redirect is followed') or diag($redir);
like($redir, qr{^URL: \Q$base\E/page$}m, 'the final judged URL is reported');

my $plain = $msgs->[3]{result}{content}[0]{text} // '';
is($msgs->[3]{result}{isError}, 0, 'plain text fetches') or diag($plain);
like($plain, qr/plain body line/, 'plain text body is returned');

is($msgs->[4]{result}{isError}, 1, 'a binary content type is a tool error');
like($msgs->[4]{result}{content}[0]{text}, qr/not readable text/, 'and says why');
is($msgs->[5]{result}{isError}, 0, 'max_chars still fetches') or diag($msgs->[5]{result}{content}[0]{text});
like($msgs->[5]{result}{content}[0]{text}, qr/\[trimmed\]/, 'and trims with a marker');
is($msgs->[6]{result}{isError}, 1, 'a 404 is a tool error');

kill 'TERM', $server_pid;
waitpid($server_pid, 0);

done_testing();
