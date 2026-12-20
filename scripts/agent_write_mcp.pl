#!/usr/bin/perl
# Minimal stdio MCP server for the worktree-aware write tool and filtered reads
# (line-delimited JSON-RPC 2.0). Tools: jawnos_write, jawnos_patch, jawnos_read,
# jawnos_grep, jawnos_where, jawnos_semantic and jawnos_run.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use Encode ();
use File::Basename qw(basename dirname);
use FindBin qw($Bin);
use IO::Select;
use IPC::Open3 ();
use JSON::PP ();
use Symbol qw(gensym);
use threads;
use threads::shared;

# Canonical key order makes tools/list byte-identical across server processes, so
# a client that caches the tool prefix at the model provider keeps its hit after
# a restart or a profile switch. The same encoder writes every response.
my $JSON = JSON::PP->new->utf8->canonical;
my $REPO = abs_path("$Bin/..");
my $WRITE = "$Bin/agent_write.pl";
my $MAX_LINE = 5 * 1024 * 1024;
my $MAX_OUT = 50_000;
my $TIMEOUT = 300;
my $PRIVACY_MODULE = "$REPO/lib/JawnOS/Domain/PrivacyFilter.pm";
my $MAX_READ = 60_000;
my $MAX_GREP = 40_000;
my $CLIENT_NAME :shared = '';
# Per-server record of the names jawnos_where answered and the name greps
# already bounced, so a bare-identifier grep is refused once until the locator
# has answered it - the same rule the Coding agent's grep applies.
my %WHERE_LOOKED :shared;
my %GREP_BOUNCED :shared;
my $LOOKUP_LOCK :shared;

# Every read-side tool returns text through the privacy filter. One state for the
# server process keeps numbered placeholders consistent across reads, and
# jawnos_write / jawnos_patch restore them before touching the tree, so a model
# can edit code without ever seeing the hidden term.
my $PRIVACY_STATE;
my $PRIVACY_READY :shared;
my $PRIVACY_LOCK :shared;
my $OUTPUT_LOCK :shared;
my @WORKERS;

sub privacy_state {
	lock($PRIVACY_LOCK);
	return $PRIVACY_STATE if $PRIVACY_STATE;
	return undef if $PRIVACY_READY;
	$PRIVACY_READY = 1;
	unless (defined &subs::privacy_filter_start) {
		return undef unless -f $PRIVACY_MODULE;
		eval { require $PRIVACY_MODULE; 1 } or return undef;
	}
	my $policy = eval {
		subs::privacy_filter_policy('tool', 'agent_mcp', {
			privacy_filter => {
				enabled    => 1,
				mode       => 'all',
				categories => { secret => 1, personal => 1, profanity => 1, anatomy => 1, custom => 1 },
				restore    => { secret => 0, personal => 1, profanity => 1, anatomy => 1, custom => 1 },
			},
		});
	};
	$policy ||= {
		enabled => 1,
		categories => { secret => 1, personal => 1, profanity => 1, anatomy => 1, custom => 1 },
		restore => { secret => 0, personal => 1, profanity => 1, anatomy => 1, custom => 1 },
	};
	my $state = eval { subs::privacy_filter_start($policy) };
	return undef unless ref $state eq 'HASH';
	# threads::shared cannot hold a compiled Regexp; the MCP policy has no
	# extra_terms, so drop extra_re rather than let it stop shared state.
	delete $state->{'extra_re'};
	$PRIVACY_STATE = shared_clone($state);
	return $PRIVACY_STATE;
}
sub privacy_filter_text {
	my ($text) = @_;
	return $text unless defined $text && !ref $text && length $text;
	my $state = privacy_state();
	return $text unless $state;
	lock($PRIVACY_LOCK);
	my $out = eval { subs::privacy_filter_apply($state, $text) };
	return defined $out ? $out : $text;
}
sub privacy_restore_text {
	my ($text) = @_;
	return $text unless defined $text && !ref $text && length $text;
	my $state = privacy_state();
	return $text unless $state;
	lock($PRIVACY_LOCK);
	my $out = eval { subs::privacy_filter_restore($text, $state) };
	return defined $out ? $out : $text;
}

sub cwd_cmd {
	my ($cwd, @cmd) = @_;
	return @cmd unless defined $cwd && length $cwd;
	return ('/bin/sh', '-c', 'cd "$1" || exit 127; shift; exec "$@"', 'sh', $cwd, @cmd);
}

sub mcp_agent_label {
	my $name = defined $CLIENT_NAME ? "$CLIENT_NAME" : '';
	$name =~ s/[^A-Za-z0-9._-]+//g;
	$name = substr($name, 0, 40);
	return length $name ? "mcp:$name" : 'mcp';
}

sub run_cmd_capture {
	my ($cwd, $timeout, @cmd) = @_;
	# A worker thread's localized %ENV is not inherited by the forked child, so
	# set the agent label in the child's shell before it execs the command.
	my $agent = (defined $ENV{'JAWNOS_AGENT'} && length $ENV{'JAWNOS_AGENT'})
		? $ENV{'JAWNOS_AGENT'} : mcp_agent_label();
	my ($in, $out, $err) = (undef, gensym(), gensym());
	my $pid;
	{
		local $SIG{PIPE} = 'IGNORE';
		return (1, '', "cannot chdir to $cwd", 0) if defined $cwd && length $cwd && !-d $cwd;
		my @run = cwd_cmd($cwd, @cmd);
		@run = ('/bin/sh', '-c',
			'JAWNOS_AGENT="$1"; export JAWNOS_AGENT; shift; exec "$@"',
			'sh', $agent, @run);
		$pid = eval { IPC::Open3::open3($in, $out, $err, @run) };
		my $oe = $@;
		return (1, '', "cannot start command: $oe", 0) unless $pid;
	}
	eval { close $in };
	my $sel = IO::Select->new($out, $err);
	my $out_fd = fileno($out);
	my ($so, $se) = ('', '');
	my $deadline = defined $timeout && $timeout > 0 ? time() + $timeout : 0;
	my $timed_out = 0;
	while ($sel->count) {
		my $wait = 5;
		if ($deadline) {
			my $left = $deadline - time();
			if ($left <= 0) { $timed_out = 1; last; }
			$wait = $left < 5 ? $left : 5;
		}
		for my $fh ($sel->can_read($wait)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) {
				my $room = $MAX_OUT - length($so);
				$so .= substr($chunk, 0, $room) if $room > 0;
			}
			else {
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
		eval { close $out; close $err };
		return (1, $so, $se . "timed out after ${timeout}s", 1);
	}
	waitpid($pid, 0);
	my $status = $?;
	eval { close $out; close $err };
	return ($status >> 8, $so, $se, 0);
}

sub git_top {
	my ($dir) = @_;
	return '' unless defined $dir && length $dir && -d $dir;
	my (undef, $out) = run_cmd_capture(undef, 5, 'git', '-C', $dir, 'rev-parse', '--show-toplevel');
	$out = '' unless defined $out;
	$out =~ s/^\s+|\s+$//g;
	return '' unless length $out;
	my $real = abs_path($out);
	return defined $real && length $real ? $real : $out;
}

my $SCRIPT_ROOT = abs_path("$Bin/..") // "$Bin/..";
my $PRIMARY = git_top($SCRIPT_ROOT) || $SCRIPT_ROOT;
{
	my (undef, $common) = run_cmd_capture(undef, 5, 'git', '-C', $PRIMARY, 'rev-parse', '--git-common-dir');
	$common = '' unless defined $common;
	$common =~ s/^\s+|\s+$//g;
	if (length $common) {
		$common = "$PRIMARY/$common" unless $common =~ m{^/};
		my $dir = abs_path(dirname($common));
		$PRIMARY = $dir if defined $dir && length $dir;
	}
}
my $PRIMARY_REAL = abs_path($PRIMARY) // $PRIMARY;
my @WT_ROOTS;
{
	my (undef, $out) = run_cmd_capture(undef, 5, 'git', '-C', $PRIMARY, 'worktree', 'list', '--porcelain');
	for my $line (split /\n/, ($out // '')) {
		next unless $line =~ /^worktree\s+(.+)$/;
		my $p = $1;
		my $real = abs_path($p);
		push @WT_ROOTS, (defined $real && length $real ? $real : $p);
	}
}
@WT_ROOTS = grep { length } @WT_ROOTS;
push @WT_ROOTS, $PRIMARY_REAL unless grep { $_ eq $PRIMARY_REAL } @WT_ROOTS;

sub real_path {
	my ($abs) = @_;
	$abs = defined $_[0] ? "$_[0]" : '';
	return '' unless length $abs;
	my @rest;
	my $p = $abs;
	$p =~ s{/+$}{} unless $p eq '/';
	while (1) {
		my $real = abs_path($p);
		if (defined $real && length $real) {
			return @rest ? "$real/" . join('/', @rest) : $real;
		}
		last if $p eq '/' || $p eq '.';
		my ($base) = $p =~ m{([^/]+)$};
		last unless defined $base && length $base;
		unshift @rest, $base;
		$p =~ s{/[^/]+$}{};
		$p = '/' unless length $p;
	}
	return '';
}

sub clean_rel {
	my ($p) = @_;
	return undef unless defined $p;
	return undef if $p =~ /[\x00-\x1f]/;
	$p =~ s{^\./+}{};
	$p =~ s{^/+}{};
	$p =~ s{/+$}{};
	my @parts = grep { length && $_ ne '.' } split m{/+}, $p;
	return undef if grep { $_ eq '..' } @parts;
	return join('/', @parts);
}

my @READ_FORBIDDEN = (
	qr{^(?:\.git|\.secrets|\.president|releases|voices)(?:/|$)},
	qr{(?:^|/)\.env(?:$|\.)},
	qr{(?:^|/)(?:jawnos\.db(?:-wal|-shm)?|initial\.enc)$},
	qr{^config\.json$},
	qr{^\.shots/ticket\.txt$},
);

sub resolve_read_path {
	my ($given) = @_;
	my $p = defined $given ? "$given" : '';
	$p =~ s{^\./+}{};
	my $abs;
	if ($p =~ m{^/}) {
		my $norm = clean_rel($p);
		return (undef, "path may not contain .. or control characters") unless defined $norm && length $norm;
		$abs = '/' . $norm;
	}
	else {
		my $base = $PRIMARY;
		my $cwd_top = git_top(getcwd()) || '';
		$base = $cwd_top if length $cwd_top && $cwd_top ne $PRIMARY;
		my $q = $p;
		my $pname = basename($PRIMARY);
		if (length $pname && $q =~ s{^\Q$pname\E/+}{}) {
			$base = $PRIMARY;
		}
		elsif ($q =~ m{^\.worktrees/}) {
			$base = $PRIMARY;
		}
		my $norm = clean_rel($q);
		return (undef, "path may not contain .. or control characters") unless defined $norm && length $norm;
		$abs = "$base/$norm";
	}
	my @parts = grep { length && $_ ne '.' } split m{/+}, $abs;
	$abs = '/' . join('/', @parts);
	my $real = real_path($abs);
	return (undef, 'could not resolve that path') unless length $real;
	my ($root) = sort { length($b) <=> length($a) } grep {
		$real eq $_ || index($real, "$_/") == 0
	} @WT_ROOTS;
	return (undef, 'that path is outside the repo and its worktrees') unless defined $root;
	my $rel = substr($real, length($root));
	$rel =~ s{^/+}{};
	for my $re (@READ_FORBIDDEN) {
		return (undef, "that path is not readable ($rel)") if $rel =~ $re;
	}
	return (undef, "$rel is under a generated build directory") if $rel =~ m{^(?:\.pio|build)(?:/|$)};
	return ($real, $root, $rel);
}

sub decode_text {
	my ($raw) = @_;
	$raw = '' unless defined $raw;
	my $text = eval { Encode::decode('UTF-8', $raw, Encode::FB_CROAK) };
	$text = Encode::decode('UTF-8', $raw) unless defined $text;
	return defined $text ? $text : $raw;
}

sub clip_text {
	my ($text, $cap, $note) = @_;
	$text = '' unless defined $text;
	$cap = 60_000 unless defined $cap && $cap > 0;
	return $text if length($text) <= $cap;
	my $cut = Encode::encode('UTF-8', $text);
	$cut = substr($cut, 0, $cap);
	my $out = decode_text($cut);
	return $out . "\n... [" . ($note || "truncated at $cap bytes; use offset/limit or a narrower query") . " ...]\n";
}

sub glob_match {
	my ($name, $pattern) = @_;
	return 1 unless defined $pattern && length $pattern;
	my $re = quotemeta($pattern);
	$re =~ s/\\\*/.*/g;
	$re =~ s/\\\?/./g;
	return $name =~ /^$re$/ ? 1 : 0;
}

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
		{
			name => 'jawnos_read',
			description => 'Read a repo file or line range through the JawnOS privacy filter. '
				. 'Hidden values appear as placeholders ([[EMAIL_1]], [[ANATOMY_1]]) instead of the '
				. 'original text; jawnos_write and jawnos_patch restore those placeholders before '
				. 'touching the tree. Use offset (1-based line) and limit to read a slice.',
			inputSchema => {
				type => 'object',
				properties => {
					path => { type => 'string' },
					offset => { type => 'integer' },
					limit => { type => 'integer' },
					max_bytes => { type => 'integer' },
				},
				required => ['path'],
				additionalProperties => JSON::PP::false(),
			},
		},
		{
			name => 'jawnos_grep',
			description => 'Search text files in the repo or a named worktree, returning matched lines '
				. 'through the JawnOS privacy filter. pattern is a Perl regular expression; path '
				. 'narrows the search to a file or folder; include is a filename glob such as *.pm; '
				. 'max_matches caps output (default 50, max 200). Use jawnos_where first for a '
				. 'name, route, help topic or file; use jawnos_grep only for a literal, string or comment '
				. 'the indexes do not know. A bare identifier pattern (an uppercase or underscore name) '
				. 'is refused once until jawnos_where has answered it; send it again '
				. 'after that if you need a literal. For a task described in plain words, call '
				. 'jawnos_semantic first.',
			inputSchema => {
				type => 'object',
				properties => {
					pattern => { type => 'string' },
					path => { type => 'string' },
					include => { type => 'string' },
					max_matches => { type => 'integer' },
					case_sensitive => { type => 'boolean' },
				},
				required => ['pattern'],
				additionalProperties => JSON::PP::false(),
			},
		},
		{
			name => 'jawnos_where',
			description => 'Locate a symbol, route, help topic, file or declaration through '
				. 'scripts/where.pl (filtered). Give name for a normal lookup (optional body, context, '
				. 'terse), or outline for a file symbol outline. Prefer this tool over grepping or '
				. 'shelling out to scripts/where.pl: it runs the locator, filters the output and records '
				. 'the agent caller. A bare-name grep is bounced until this has answered that name.',
			inputSchema => {
				type => 'object',
				properties => {
					name => { type => 'string' },
					outline => { type => 'string' },
					body => { type => 'boolean' },
					context => { type => 'integer' },
					terse => { type => 'boolean' },
				},
				additionalProperties => JSON::PP::false(),
			},
		},
		{
			name => 'jawnos_semantic',
			description => 'Query the JawnOS code semantic index (filtered) for symbols matching a '
				. 'plain-words task description. Returns ranked path:start-end kind name lines. Use '
				. 'this first for a change described in plain words, before grepping or reading broadly; '
				. 'it is the first move for a plain-words task, not a last resort. It runs the code index '
				. 'and records the agent caller.',
			inputSchema => {
				type => 'object',
				properties => {
					query => { type => 'string' },
					limit => { type => 'integer' },
				},
				required => ['query'],
				additionalProperties => JSON::PP::false(),
			},
		},
		{
			name => 'jawnos_run',
			description => 'Run one shell command on the conversation host through the JawnOS '
				. 'privacy filter and return its combined output (capped). Optional cwd is a repo '
				. 'folder; timeout is seconds (default 60, max 300). Commands that read code '
				. 'produce filtered placeholders, not raw private or censor-triggering terms. Do not '
				. 'shell out to scripts/where.pl or scripts/code_index.pl; use jawnos_where and '
				. 'jawnos_semantic so the lookup is recorded and attributed to the agent.',
			inputSchema => {
				type => 'object',
				properties => {
					command => { type => 'string' },
					cwd => { type => 'string' },
					timeout => { type => 'integer' },
				},
				required => ['command'],
				additionalProperties => JSON::PP::false(),
			},
		},
	];
}

sub is_str {
	my ($v) = @_;
	return defined($v) && !ref($v);
}

# A grep pattern that is really a code name: one bare identifier carrying an
# uppercase letter or an underscore. Mirrors the Coding agent's
# coding_name_pattern: a name is what jawnos_where answers, not a literal.
sub grep_name_pattern {
	my ($pattern) = @_;
	$pattern = '' unless defined $pattern;
	$pattern =~ s/^\s+|\s+$//g;
	return '' unless $pattern =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
	return '' unless $pattern =~ /[A-Z_]/;
	return $pattern;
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
	my @cmd = cwd_cmd($REPO, $^X, $WRITE, @$args);
	my ($in, $out, $err);
	my $pid;
	{
		local $SIG{PIPE} = 'IGNORE';
		$pid = eval { IPC::Open3::open3($in, $out, $err, @cmd) };
		my $oe = $@;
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
	$text = privacy_filter_text($text);
	return tool_result($text, $status == 0 ? 0 : 1);
}

sub _bad_arg {
	my ($msg) = @_;
	return (undef, { code => -32602, message => $msg });
}

sub _int_arg {
	my ($v, $name, $min, $max) = @_;
	return (undef, undef) unless defined $v;
	return (undef, "$name must be an integer") if ref($v) || "$v" !~ /^-?\d+$/;
	my $n = int($v + 0);
	$n = $min if defined $min && $n < $min;
	$n = $max if defined $max && $n > $max;
	return ($n, undef);
}

sub call_read_tool {
	my ($args) = @_;
	my $e = check_keys($args, qw(path offset limit max_bytes));
	return _bad_arg($e) if defined $e;
	my $path = $args->{path};
	return _bad_arg('path must be a non-empty string') unless is_str($path) && length $path;
	my ($offset, $oe) = _int_arg($args->{offset}, 'offset', 1, undef);
	return _bad_arg($oe) if defined $oe;
	my ($limit, $le) = _int_arg($args->{limit}, 'limit', 1, undef);
	return _bad_arg($le) if defined $le;
	my ($cap, $ce) = _int_arg($args->{max_bytes}, 'max_bytes', 1000, 200000);
	return _bad_arg($ce) if defined $ce;
	$cap //= $MAX_READ;
	my ($abs, $root, $rel) = resolve_read_path($path);
	return (tool_result($abs || 'cannot read that path', 1), undef) unless defined $abs && length $abs;
	return (tool_result("no such file: $rel", 1), undef) unless -f $abs;
	return (tool_result("cannot read $rel: too large", 1), undef) if -s $abs > 5_000_000;
	open(my $fh, '<:raw', $abs) or return (tool_result("cannot read $rel: $!", 1), undef);
	local $/;
	my $raw = <$fh>;
	close $fh;
	$raw = '' unless defined $raw;
	return (tool_result("$rel is a binary file", 1), undef) if index($raw, "\0") >= 0;
	my $text = decode_text($raw);
	my @lines = split /\n/, $text, -1;
	my $total = scalar @lines;
	my $start = $offset // 1;
	return (tool_result("offset $start is past the end ($total lines)", 1), undef) if $start > $total;
	my $end = defined $limit ? $start + $limit - 1 : $total;
	$end = $total if $end > $total;
	my $body = join("\n", @lines[$start - 1 .. $end - 1]);
	$body = privacy_filter_text($body);
	$body = clip_text($body, $cap, 'truncated; use offset/limit to read more');
	return (tool_result($body, 0), undef);
}

sub call_grep_tool {
	my ($args) = @_;
	my $e = check_keys($args, qw(pattern path include max_matches case_sensitive));
	return _bad_arg($e) if defined $e;
	my $pattern = $args->{pattern};
	return _bad_arg('pattern must be a non-empty string')
		unless is_str($pattern) && length $pattern && length($pattern) <= 500;
	my $include = $args->{include};
	return _bad_arg('include must be a string') if defined $include && !is_str($include);
	my ($max, $me) = _int_arg($args->{max_matches}, 'max_matches', 1, 200);
	return _bad_arg($me) if defined $me;
	$max //= 50;
	my $case = exists $args->{case_sensitive} ? (is_bool($args->{case_sensitive}) ? ($args->{case_sensitive} ? 1 : 0) : undef) : 0;
	return _bad_arg('case_sensitive must be a boolean') unless defined $case;
	my $re = eval { $case ? qr/$pattern/ : qr/$pattern/i };
	return (tool_result('invalid pattern: ' . ($@ || 'bad regex'), 1), undef) unless $re;
	my $name = grep_name_pattern($pattern);
	if (length $name) {
		my $bounce = 0;
		lock($LOOKUP_LOCK);
		if (!$WHERE_LOOKED{$name} && !$GREP_BOUNCED{$name}) {
			$GREP_BOUNCED{$name} = 1;
			$bounce = 1;
		}
		if ($bounce) {
			return (tool_result('refused: "' . $name . '" is a name, not a literal. Call jawnos_where first: '
				. '{"name":"' . $name . '","body":true} - it gives the declaration and its body in one step. '
				. 'After that, send this grep again if you need where it is used, and it will run.', 1), undef);
		}
	}
	my ($abs, $root, $rel);
	if (defined $args->{path} && is_str($args->{path}) && length $args->{path}) {
		($abs, $root, $rel) = resolve_read_path($args->{path});
		return (tool_result($abs || 'cannot search that path', 1), undef) unless defined $abs && length $abs;
	}
	else {
		$abs = $PRIMARY_REAL;
		$root = $PRIMARY_REAL;
		$rel = '';
	}
	my @files;
	if (-f $abs) {
		push @files, $rel;
	}
	elsif (-d $abs) {
		my $target = length $rel ? $rel : '.';
		my ($code, $out, $err) = run_cmd_capture(undef, 30, 'git', '-C', $root,
			'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', $target);
		return (tool_result('search failed: ' . ($err || 'git ls-files failed'), 1), undef) if $code != 0 && !length $out;
		for my $f (split /\0/, ($out // '')) {
			next unless length $f;
			push @files, $f;
		}
	}
	else {
		return (tool_result('no such file or folder', 1), undef);
	}
	my (@matches, @notes);
	my $bytes = 0;
	my $truncated = 0;
	FILE: for my $f (sort @files) {
		next if $f =~ /[\x00-\x1f]/;
		for my $re_forbid (@READ_FORBIDDEN) { next FILE if $f =~ $re_forbid }
		next if $f =~ m{^(?:\.pio|build|node_modules)(?:/|$)};
		next unless glob_match(basename($f), $include);
		my $file = "$root/$f";
		next unless -f $file;
		next if -s $file > 2_000_000;
		open(my $fh, '<:raw', $file) or next;
		local $/;
		my $raw = <$fh>;
		close $fh;
		$raw = '' unless defined $raw;
		next if index($raw, "\0") >= 0;
		my $text = decode_text($raw);
		my @lines = split /\n/, $text, -1;
		for my $i (0 .. $#lines) {
			next unless $lines[$i] =~ $re;
			if (@matches >= $max || $bytes >= $MAX_GREP) { $truncated = 1; last FILE; }
			my $shown = privacy_filter_text($lines[$i]);
			$shown = substr($shown, 0, 500) . '...' if length($shown) > 500;
			my $row = $f . ':' . ($i + 1) . ': ' . $shown;
			push @matches, $row;
			$bytes += length($row) + 1;
		}
	}
	if (!@matches) {
		my $hint = '(no matches)';
		if (length $name) {
			$hint .= ' ' . $name . ' is a name, not a literal: call jawnos_where with {"name":"' . $name . '"} for its declaration, or jawnos_semantic for the words it comes from.';
		}
		elsif ($pattern =~ /\s/) {
			$hint .= " Those look like the person's words, not the code's: call jawnos_semantic with the same sentence - it ranks source symbols by meaning.";
		}
		return (tool_result($hint, 0), undef);
	}
	my $out = join("\n", @matches);
	$out .= "\n... [more matches omitted: max_matches=$max or byte cap; narrow the pattern or path]" if $truncated;
	return (tool_result($out, 0), undef);
}

sub call_where_tool {
	my ($args) = @_;
	my $e = check_keys($args, qw(name outline body context terse));
	return _bad_arg($e) if defined $e;
	my $name = $args->{name};
	my $outline = $args->{outline};
	return _bad_arg('give name or outline') unless (is_str($name) && length $name) || (is_str($outline) && length $outline);
	return _bad_arg('name must be a string') if defined $name && !is_str($name);
	return _bad_arg('outline must be a string') if defined $outline && !is_str($outline);
	my ($context, $ce) = _int_arg($args->{context}, 'context', 0, 50);
	return _bad_arg($ce) if defined $ce;
	my @cmd = ($^X, "$REPO/scripts/where.pl");
	if (defined $outline && length $outline) {
		my ($abs, $root, $rel) = resolve_read_path($outline);
		return (tool_result($abs || 'cannot outline that path', 1), undef) unless defined $abs && length $abs;
		return (tool_result("no such file: $rel", 1), undef) unless -f $abs;
		push @cmd, '--outline', $abs;
	}
	else {
		$name = "$name";
		return _bad_arg('name is too long') if length($name) > 200;
		return _bad_arg('name must not start with -') if $name =~ /^-/;
		{
			lock($LOOKUP_LOCK);
			$WHERE_LOOKED{$name} = 1;
		}
		push @cmd, $name;
	}
	push @cmd, '--body' if is_bool($args->{body}) && $args->{body} && (!$args->{body} || "$args->{body}" ne '0');
	if (defined $context && $context > 0 && !(defined $outline && length $outline)) {
		push @cmd, '--context', $context;
	}
	push @cmd, '--terse' if exists $args->{terse} && is_bool($args->{terse}) && ($args->{terse} && "$args->{terse}" ne '0');
	my ($code, $out, $err) = run_cmd_capture($REPO, 30, @cmd);
	my $text = length($out) ? $out : $err;
	$text = decode_text($text);
	$text = privacy_filter_text($text);
	return (tool_result($text || 'where found nothing', ($code != 0 && !length($out)) ? 1 : 0), undef);
}

sub call_run_tool {
	my ($args) = @_;
	my $e = check_keys($args, qw(command cwd timeout));
	return _bad_arg($e) if defined $e;
	my $cmd = $args->{command};
	return _bad_arg('command must be a non-empty string')
		unless is_str($cmd) && length $cmd && length($cmd) <= 8000;
	my ($timeout, $te) = _int_arg($args->{timeout}, 'timeout', 1, 300);
	return _bad_arg($te) if defined $te;
	$timeout //= 60;
	my $cwd = $REPO;
	if (defined $args->{cwd}) {
		return _bad_arg('cwd must be a string') unless is_str($args->{cwd}) && length $args->{cwd};
		my ($abs, $root, $rel) = resolve_read_path($args->{cwd});
		return (tool_result($abs || 'cannot resolve cwd', 1), undef) unless defined $abs && length $abs;
		return (tool_result("not a folder: $rel", 1), undef) unless -d $abs;
		$cwd = $abs;
	}
	my ($code, $out, $err, $timed_out) = run_cmd_capture($cwd, $timeout, '/bin/sh', '-c', $cmd);
	my $text = decode_text($out);
	my $eout = decode_text($err);
	$text .= (length($text) && length($eout) ? "\n" : '') . $eout if length $eout;
	$text = privacy_filter_text($text);
	$text = clip_text($text, $MAX_OUT, 'output truncated');
	if (!length $text && $code != 0) { $text = "(no output; exit $code)"; }
	elsif (length $text && $code != 0) { $text .= "\n(exit $code)"; }
	return (tool_result($text, ($code == 0 && !$timed_out) ? 0 : 1), undef);
}

sub call_semantic_tool {
	my ($args) = @_;
	my $e = check_keys($args, qw(query limit));
	return _bad_arg($e) if defined $e;
	my $query = $args->{query};
	return _bad_arg('query must be a non-empty string')
		unless is_str($query) && length $query && length($query) <= 400;
	my ($limit, $le) = _int_arg($args->{limit}, 'limit', 1, 20);
	return _bad_arg($le) if defined $le;
	$limit //= 8;
	my ($code, $out, $err) = run_cmd_capture($REPO, 60,
		$^X, "$REPO/scripts/code_index.pl", '--query', $query, '--limit', $limit);
	my $raw = length($out) ? $out : $err;
	my $text = decode_text($raw);
	my $decoded = eval { $JSON->decode($text) };
	if (ref $decoded eq 'HASH' && $decoded->{ok}) {
		my @lines = ('code index (' . ($decoded->{model} // '') . '):');
		for my $row (@{ $decoded->{matches} || [] }) {
			next unless ref $row eq 'HASH';
			my $name = privacy_filter_text($row->{name} // '');
			push @lines, sprintf('%.3f  %s:%s-%s  %s %s',
				$row->{score} // 0, $row->{path} // '', $row->{start} // '',
				$row->{end} // '', $row->{kind} // '', $name);
		}
		return (tool_result(join("\n", @lines), 0), undef);
	}
	my $error = (ref $decoded eq 'HASH' && defined $decoded->{error}) ? $decoded->{error} : ($text || 'semantic query failed');
	$error = privacy_filter_text($error);
	return (tool_result($error, 1), undef);
}

sub call_tool {
	my ($name, $args) = @_;
	return call_read_tool($args) if $name eq 'jawnos_read';
	return call_grep_tool($args) if $name eq 'jawnos_grep';
	return call_where_tool($args) if $name eq 'jawnos_where';
	return call_semantic_tool($args) if $name eq 'jawnos_semantic';
	return call_run_tool($args) if $name eq 'jawnos_run';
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
		$content = privacy_restore_text($content);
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
			$h->{old} = privacy_restore_text($h->{old});
			$h->{new} = privacy_restore_text($h->{new});
		}
		$stdin_bytes = $JSON->encode($edits);
		push @cmd, '--patch', $path;
	}
	else {
		my $diff = $args->{diff};
		return (undef, { code => -32602, message => 'diff must be a non-empty string' })
			unless is_str($diff) && length $diff;
		$diff = privacy_restore_text($diff);
		$stdin_bytes = Encode::encode('UTF-8', $diff);
		push @cmd, '--diff', $path;
	}
	return (run_child(\@cmd, $stdin_bytes), undef);
}

sub respond {
	my ($msg) = @_;
	my $line = JSON::PP->new->utf8->canonical->encode($msg) . "\n";
	lock($OUTPUT_LOCK);
	my $off = 0;
	my $len = length $line;
	while ($off < $len) {
		my $n = syswrite(STDOUT, $line, $len - $off, $off);
		last unless defined $n && $n > 0;
		$off += $n;
	}
}

sub answer_tool_call {
	my ($id, $name, $args) = @_;
	my ($result, $error) = eval { call_tool($name, $args) };
	if ($@) {
		my $err = "$@";
		$err =~ s/\s+$//;
		respond(jerr($id, -32603, length $err ? $err : 'internal error'));
		return;
	}
	if ($error) {
		respond(jerr($id, $error->{code}, $error->{message}));
		return;
	}
	respond({ jsonrpc => '2.0', id => $id, result => $result });
}

sub reap_workers {
	my @live;
	for my $thr (@WORKERS) {
		if (eval { $thr->is_joinable }) {
			$thr->join;
			next;
		}
		push @live, $thr;
	}
	@WORKERS = @live;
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
		if (ref($params) eq 'HASH' && ref($params->{clientInfo}) eq 'HASH'
			&& is_str($params->{clientInfo}{name}) && length $params->{clientInfo}{name}) {
			my $client = $params->{clientInfo}{name};
			$client =~ s/[^A-Za-z0-9._-]+//g;
			$CLIENT_NAME = substr($client, 0, 40);
		}
		respond({
			jsonrpc => '2.0',
			id => $id,
			result => {
				protocolVersion => $pv,
				capabilities => { tools => {} },
				serverInfo => { name => 'jawnos-write', version => '1.0.0' },
				instructions => 'Use jawnos_where for a symbol, route, help topic or file and '
					. 'jawnos_semantic for a change described in plain words before grepping or '
					. 'shelling out; semantic is the first move for a plain-words task. A jawnos_grep '
					. 'pattern that is a bare identifier is refused once until jawnos_where answers it - '
					. 'grep only for a literal, string or comment. Use jawnos_read for '
					. 'source ranges, jawnos_write/jawnos_patch for edits, and jawnos_run for tests and '
					. 'commands. Do not invoke scripts/where.pl or scripts/code_index.pl through '
					. 'jawnos_run; the dedicated tools run the same indexes, filter output and record '
					. 'the agent caller.',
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
		my $thr = eval { threads->create(\&answer_tool_call, $id, $name, $args) };
		if (!$thr) {
			respond(jerr($id, -32603, 'cannot start request worker: ' . ($@ || 'threads unavailable')));
			return;
		}
		push @WORKERS, $thr;
		return;
	}
	respond(jerr($id, -32601, 'method not found'));
}

privacy_state();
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
	reap_workers();
}
if (length($buf) && length($buf) <= $MAX_LINE) {
	$buf =~ s/\r$//;
	handle_line($buf);
}
for my $thr (@WORKERS) { $thr->join; }
