#!/usr/bin/perl
# Minimal stdio MCP server for scripts/agent_write.pl (line-delimited JSON-RPC 2.0).
# Tools: jawnos_write (whole file) and jawnos_patch (JSON edits or unified diff).

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use Encode ();
use FindBin qw($Bin);
use IO::Select;
use IPC::Open3 ();
use JSON::PP ();
use Symbol qw(gensym);

my $JSON = JSON::PP->new->utf8;
my $REPO = abs_path("$Bin/..");
my $WRITE = "$Bin/agent_write.pl";
my $MAX_LINE = 5 * 1024 * 1024;
my $MAX_OUT = 50_000;
my $TIMEOUT = 300;

binmode(STDIN, ':raw');
binmode(STDOUT, ':raw');
$| = 1;

sub tool_list {
	return [
		{
			name => 'jawnos_write',
			description => 'Write a whole file through the JawnOS worktree-aware agent_write tool '
				. '(path guard, primary-checkout refusal, atomic write, syntax check, preflight checks) '
				. 'and return its JSON result.',
			inputSchema => {
				type => 'object',
				properties => {
					path => { type => 'string' },
					content => { type => 'string' },
					test => { type => 'boolean' },
					dry_run => { type => 'boolean' },
					expect_sha256 => { type => 'string' },
				},
				required => ['path', 'content'],
				additionalProperties => JSON::PP::false(),
			},
		},
		{
			name => 'jawnos_patch',
			description => 'Apply JSON edits or a unified diff through the JawnOS '
				. 'worktree-aware agent_write tool and return its JSON result.',
			inputSchema => {
				type => 'object',
				properties => {
					path => { type => 'string' },
					edits => {
						type => 'array',
						items => {
							type => 'object',
							properties => {
								old => { type => 'string' },
								new => { type => 'string' },
								all => { type => 'boolean' },
							},
							required => ['old', 'new'],
							additionalProperties => JSON::PP::false(),
						},
					},
					diff => { type => 'string' },
					test => { type => 'boolean' },
					dry_run => { type => 'boolean' },
					expect_sha256 => { type => 'string' },
				},
				required => ['path'],
				additionalProperties => JSON::PP::false(),
			},
		},
	];
}

sub is_str {
	my ($v) = @_;
	return defined($v) && !ref($v);
}

sub is_bool {
	my ($v) = @_;
	return 0 unless defined $v;
	return 1 if ref($v) && eval { $v->isa('JSON::PP::Boolean') };
	return 0 if ref($v);
	return 1 if $v eq '0' || $v eq '1';
	return 0;
}

sub check_keys {
	my ($href, @allowed) = @_;
	my %ok = map { $_ => 1 } @allowed;
	for my $k (sort keys %$href) {
		return "unknown argument '$k'" unless $ok{$k};
	}
	return undef;
}

sub tool_result {
	my ($text, $is_error) = @_;
	return {
		content => [{ type => 'text', text => defined $text ? $text : '' }],
		isError => $is_error ? JSON::PP::true() : JSON::PP::false(),
	};
}

sub run_child {
	my ($args, $stdin_bytes) = @_;
	my @cmd = ($^X, $WRITE, @$args);
	my ($in, $out, $err);
	my $old = getcwd();
	my $pid;
	{
		local $SIG{PIPE} = 'IGNORE';
		return tool_result("cannot chdir to repo: $!", 1) unless defined $old && chdir($REPO);
		$pid = eval { IPC::Open3::open3($in, $out, $err, @cmd) };
		my $oe = $@;
		chdir($old);
		return tool_result("cannot start agent_write: $oe", 1) unless $pid;
	}
	{
		local $SIG{PIPE} = 'IGNORE';
		eval { binmode($in, ':raw'); print $in $stdin_bytes if defined $stdin_bytes; };
		eval { close $in; };
	}
	my $sel = IO::Select->new($out, $err);
	my $out_fd = fileno($out);
	my ($so, $se) = ('', '');
	my $deadline = time() + $TIMEOUT;
	my $timed_out = 0;
	while ($sel->count) {
		my $left = $deadline - time();
		if ($left <= 0) { $timed_out = 1; last; }
		my $wait = $left > 5 ? 5 : $left;
		for my $fh ($sel->can_read($wait)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) {
				my $room = $MAX_OUT - length($so);
				$so .= substr($chunk, 0, $room) if $room > 0;
			} else {
				my $room = $MAX_OUT - length($se);
				$se .= substr($chunk, 0, $room) if $room > 0;
			}
		}
	}
	if ($timed_out) {
		kill 'TERM', $pid;
		for (1 .. 20) {
			my $r = waitpid($pid, 1);
			last if $r == $pid || $r == -1;
			select(undef, undef, undef, 0.05);
		}
		kill 'KILL', $pid;
		waitpid($pid, 0);
		eval { close $out; close $err; };
		return tool_result("timed out after ${TIMEOUT}s", 1);
	}
	waitpid($pid, 0);
	my $status = $?;
	eval { close $out; close $err; };
	my $raw = length($so) ? $so : $se;
	my $text = eval { Encode::decode('UTF-8', $raw, Encode::FB_CROAK) };
	$text = Encode::decode('UTF-8', $raw) unless defined $text;
	return tool_result($text, $status == 0 ? 0 : 1);
}

sub call_tool {
	my ($name, $args) = @_;
	return (undef, { code => -32602, message => "unknown tool '$name'" })
		unless $name eq 'jawnos_write' || $name eq 'jawnos_patch';

	my $e = check_keys($args, qw(path content test dry_run expect_sha256 edits diff));
	return (undef, { code => -32602, message => $e }) if defined $e;

	my $path = $args->{path};
	return (undef, { code => -32602, message => 'path must be a non-empty string' })
		unless is_str($path) && length $path;

	if (exists $args->{test} && !is_bool($args->{test})) {
		return (undef, { code => -32602, message => 'test must be a boolean' });
	}
	if (exists $args->{dry_run} && !is_bool($args->{dry_run})) {
		return (undef, { code => -32602, message => 'dry_run must be a boolean' });
	}
	if (exists $args->{expect_sha256}
		&& (!is_str($args->{expect_sha256}) || !length $args->{expect_sha256})) {
		return (undef, { code => -32602, message => 'expect_sha256 must be a non-empty string' });
	}

	my @cmd = ('--json');
	push @cmd, '--test' if exists $args->{test} && ($args->{test} ? 1 : 0);
	push @cmd, '--dry-run' if exists $args->{dry_run} && ($args->{dry_run} ? 1 : 0);
	push @cmd, '--expect-sha256', $args->{expect_sha256} if exists $args->{expect_sha256};

	if ($name eq 'jawnos_write') {
		my $ce = check_keys($args, qw(path content test dry_run expect_sha256));
		return (undef, { code => -32602, message => $ce }) if defined $ce;
		my $content = $args->{content};
		return (undef, { code => -32602, message => 'content must be a string' })
			unless is_str($content);
		push @cmd, $path;
		return (run_child(\@cmd, Encode::encode('UTF-8', $content)), undef);
	}

	my $pe = check_keys($args, qw(path edits diff test dry_run expect_sha256));
	return (undef, { code => -32602, message => $pe }) if defined $pe;
	my $has_edits = exists $args->{edits} && defined $args->{edits};
	my $has_diff = exists $args->{diff} && defined $args->{diff};
	return (undef, { code => -32602, message => 'provide exactly one of edits or diff' })
		unless $has_edits xor $has_diff;

	my $stdin_bytes;
	if ($has_edits) {
		my $edits = $args->{edits};
		return (undef, { code => -32602, message => 'edits must be a non-empty array' })
			unless ref($edits) eq 'ARRAY' && @$edits;
		for my $i (0 .. $#$edits) {
			my $h = $edits->[$i];
			return (undef, { code => -32602, message => "edits[$i] must be an object" })
				unless ref($h) eq 'HASH';
			my $he = check_keys($h, qw(old new all));
			return (undef, { code => -32602, message => "edits[$i]: $he" }) if defined $he;
			return (undef, { code => -32602, message => "edits[$i].old must be a string" })
				unless is_str($h->{old});
			return (undef, { code => -32602, message => "edits[$i].new must be a string" })
				unless is_str($h->{new});
			if (exists $h->{all} && !is_bool($h->{all})) {
				return (undef, { code => -32602, message => "edits[$i].all must be a boolean" });
			}
		}
		$stdin_bytes = $JSON->encode($edits);
		push @cmd, '--patch', $path;
	}
	else {
		my $diff = $args->{diff};
		return (undef, { code => -32602, message => 'diff must be a non-empty string' })
			unless is_str($diff) && length $diff;
		$stdin_bytes = Encode::encode('UTF-8', $diff);
		push @cmd, '--diff', $path;
	}
	return (run_child(\@cmd, $stdin_bytes), undef);
}

sub respond {
	my ($msg) = @_;
	print STDOUT $JSON->encode($msg), "\n";
}

sub jerr {
	my ($id, $code, $msg) = @_;
	return { jsonrpc => '2.0', id => $id, error => { code => $code, message => $msg } };
}

sub handle_line {
	my ($line) = @_;
	return unless defined $line && $line =~ /\S/;
	my $req = eval { $JSON->decode($line) };
	if ($@) {
		respond(jerr(undef, -32700, 'parse error'));
		return;
	}
	if (ref($req) ne 'HASH') {
		respond(jerr(undef, -32600, 'invalid request'));
		return;
	}
	return unless exists $req->{id};
	my $id = $req->{id};
	my $method = $req->{method};
	my $params = $req->{params};
	if (!defined $method || ref($method) || !length $method) {
		respond(jerr($id, -32600, 'invalid request'));
		return;
	}
	if ($method eq 'initialize') {
		my $pv = '2024-11-05';
		if (ref($params) eq 'HASH'
			&& is_str($params->{protocolVersion}) && length $params->{protocolVersion}) {
			$pv = $params->{protocolVersion};
		}
		respond({
			jsonrpc => '2.0',
			id => $id,
			result => {
				protocolVersion => $pv,
				capabilities => { tools => {} },
				serverInfo => { name => 'jawnos-write', version => '1.0.0' },
			},
		});
		return;
	}
	if ($method eq 'ping') {
		respond({ jsonrpc => '2.0', id => $id, result => {} });
		return;
	}
	if ($method eq 'tools/list') {
		respond({ jsonrpc => '2.0', id => $id, result => { tools => tool_list() } });
		return;
	}
	if ($method eq 'tools/call') {
		if (ref($params) ne 'HASH') {
			respond(jerr($id, -32602, 'invalid params'));
			return;
		}
		my $name = $params->{name};
		if (!is_str($name) || !length $name) {
			respond(jerr($id, -32602, 'invalid params: name required'));
			return;
		}
		my $args = $params->{arguments};
		if (ref($args) ne 'HASH') {
			respond(jerr($id, -32602, 'invalid params: arguments must be an object'));
			return;
		}
		my ($result, $error) = call_tool($name, $args);
		if ($error) {
			respond(jerr($id, $error->{code}, $error->{message}));
			return;
		}
		respond({ jsonrpc => '2.0', id => $id, result => $result });
		return;
	}
	respond(jerr($id, -32601, 'method not found'));
}

my $buf = '';
my $too_long = 0;
while (1) {
	my $n = sysread(STDIN, my $chunk, 65536);
	if (!defined $n) {
		next if $!{EINTR};
		last;
	}
	last if $n == 0;
	if ($too_long) {
		my $nl = index($chunk, "\n");
		next if $nl < 0;
		$chunk = substr($chunk, $nl + 1);
		$too_long = 0;
	}
	$buf .= $chunk;
	while ((my $nl = index($buf, "\n")) >= 0) {
		my $line = substr($buf, 0, $nl);
		substr($buf, 0, $nl + 1, '');
		$line =~ s/\r$//;
		if (length($line) > $MAX_LINE) {
			respond(jerr(undef, -32600, 'request line too long'));
			next;
		}
		handle_line($line);
	}
	if (length($buf) > $MAX_LINE) {
		respond(jerr(undef, -32600, 'request line too long'));
		$buf = '';
		$too_long = 1;
	}
}
if (length($buf) && length($buf) <= $MAX_LINE) {
	$buf =~ s/\r$//;
	handle_line($buf);
}
