#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl scripts/where.pl lib/JawnOS/Domain/CodeIndex.pm docs/agent-write-mcp.md
# covers:    the MCP child JAWNOS_AGENT environment label - known clientInfo
#           names fold to one lowercase environment (Zed -> mcp:zed, OpenCode ->
#           mcp:opencode, CommandCode/command-code -> mcp:command-code,
#           coding-agent -> mcp:coding-agent), an unknown client keeps its
#           lowercased name (zed-test -> mcp:zed-test), a stale inherited
#           JAWNOS_AGENT does not override the client label, and with no
#           clientInfo the server reads host markers (OPENCODE_*,
#           COMMAND_CODE, the Coding agent's coding-agent hint) while ignoring
#           an inherited outer mcp:* label. The jawnos_where worker path and
#           the mcp_calls ledger record the same label. where.pl and
#           CodeIndex ignore an empty env and credit a command-code ancestor
#           as agent command-code.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");

sub put_file {
	my ($path, $content) = @_;
	open my $fh, '>:raw', $path or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub read_file {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "open $path: $!";
	local $/;
	my $t = <$fh>;
	close $fh;
	return $t;
}

copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
	or die "copy agent_write_mcp.pl: $!";
chmod(0755, "$repo/scripts/agent_write_mcp.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";
copy("$root/lib/JawnOS/DB.pm", "$repo/lib/JawnOS/DB.pm")
	or die "copy DB.pm: $!";
put_file("$repo/lib/Thing.pm", "package Thing;\nsub thing { 1 }\n1;\n");
put_file("$repo/scripts/where.pl", "#!/usr/bin/perl\nprint \"named by help::things perl/help/topics_things.pl:12\\n\";\nprint \"agent=\" . (defined \$ENV{'JAWNOS_AGENT'} ? \$ENV{'JAWNOS_AGENT'} : '') . \"\\n\";\n");
chmod(0755, "$repo/scripts/where.pl");

sub mcp_line {
	return JSON::PP->new->utf8->encode($_[0]) . "\n";
}

# Run the MCP server with the launcher environment cleared of every agent
# marker (the test itself may run inside an agent shell), then apply %$env.
sub run_mcp_steps {
	my ($env, @requests) = @_;
	my %saved;
	for my $k (keys %ENV) {
		if ($k =~ /^(?:JAWNOS_AGENT|OPENCODE(?:$|_)|COMMAND_?CODE(?:$|_)|ZED_)/i) {
			$saved{$k} = $ENV{$k};
			delete $ENV{$k};
		}
	}
	for my $k (keys %{ $env || {} }) {
		if (defined $env->{$k}) { $ENV{$k} = $env->{$k} }
		else { delete $ENV{$k} }
	}
	$ENV{'JAWNOS_MCP_LOG_OFF'} = 1 unless exists $ENV{'JAWNOS_WHERE_DB'};
	$ENV{'XDG_STATE_HOME'} = "$tmp/state" unless defined $ENV{'XDG_STATE_HOME'};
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
	my $se = '';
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
				if (!defined $n || $n == 0) { $sel->remove($fh); next }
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
		my @ready = $sel->can_read(10);
		last unless @ready;
		for my $fh (@ready) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next }
			$se .= $chunk if fileno($fh) == fileno($err);
		}
	}
	close $out;
	close $err;
	waitpid($pid, 0);
	my $code = $? >> 8;
	delete $ENV{'JAWNOS_MCP_LOG_OFF'} unless exists $saved{'JAWNOS_MCP_LOG_OFF'};
	for my $k (keys %saved) { $ENV{$k} = $saved{$k} }
	return ($code, \@msgs, $se);
}

sub init_req {
	my ($name, $id) = @_;
	$id //= 1;
	my $params = { protocolVersion => '2024-11-05' };
	$params->{clientInfo} = { name => $name, version => '1' } if defined $name;
	return { jsonrpc => '2.0', id => $id, method => 'initialize', params => $params };
}

sub label_for {
	my ($env, $client) = @_;
	my ($code, $msgs, $err) = run_mcp_steps($env,
		init_req($client, 1),
		{ jsonrpc => '2.0', id => 2, method => 'tools/call',
			params => { name => 'jawnos_run', arguments => { command => 'printf "%s" "$JAWNOS_AGENT"' } } });
	is($code, 0, "MCP session exits 0 for " . (defined $client ? $client : '(no clientInfo)')) or diag("stderr: $err");
	my $text = $msgs->[1]{result}{content}[0]{text} // '';
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

# 1. Client names fold to one canonical lowercase environment.
is(label_for({}, 'Zed'), 'mcp:zed', 'clientInfo Zed labels mcp:zed');
is(label_for({}, 'zed'), 'mcp:zed', 'clientInfo zed labels mcp:zed');
is(label_for({}, 'OpenCode'), 'mcp:opencode', 'clientInfo OpenCode labels mcp:opencode');
is(label_for({}, 'opencode-acp'), 'mcp:opencode', 'clientInfo opencode-acp labels mcp:opencode');
is(label_for({}, 'CommandCode'), 'mcp:command-code', 'clientInfo CommandCode labels mcp:command-code');
is(label_for({}, 'command-code'), 'mcp:command-code', 'clientInfo command-code labels mcp:command-code');
is(label_for({}, 'coding-agent'), 'mcp:coding-agent', 'clientInfo coding-agent labels mcp:coding-agent');
is(label_for({}, 'zed-test'), 'mcp:zed-test', 'an unknown client keeps its lowercase name');
is(label_for({}, 'Zed-Test'), 'mcp:zed-test', 'and is case-folded');

# 2. A stale outer JAWNOS_AGENT does not override the session's client label.
is(label_for({ JAWNOS_AGENT => 'mcp:Zed' }, 'OpenCode'), 'mcp:opencode',
	'inherited mcp:Zed from an outer shell does not override clientInfo OpenCode');
is(label_for({ JAWNOS_AGENT => 'coding-agent' }, 'CommandCode'), 'mcp:command-code',
	'inherited coding-agent does not override clientInfo CommandCode');

# 3. With no clientInfo, host markers and the launcher hint name the environment.
is(label_for({ OPENCODE_CLIENT => '1' }, undef), 'mcp:opencode',
	'no clientInfo: OPENCODE_CLIENT marker labels mcp:opencode');
is(label_for({ COMMAND_CODE => '1' }, undef), 'mcp:command-code',
	'no clientInfo: COMMAND_CODE marker labels mcp:command-code');
is(label_for({ JAWNOS_AGENT => 'coding-agent' }, undef), 'mcp:coding-agent',
	'no clientInfo: coding-agent hint labels mcp:coding-agent');
{
	my $l = label_for({ JAWNOS_AGENT => 'mcp:Zed' }, undef);
	isnt($l, 'mcp:Zed', 'a stale inherited outer mcp label is not reused');
	like($l, qr/^mcp(?::[a-z0-9._-]+)?$/, 'fallback is a lowercase mcp label');
}

# 4. The worker fork path (jawnos_where) receives the same label.
{
	my ($code, $msgs, $err) = run_mcp_steps({},
		init_req('OpenCode', 1),
		{ jsonrpc => '2.0', id => 2, method => 'tools/call',
			params => { name => 'jawnos_where', arguments => { name => 'thing' } } });
	is($code, 0, 'the where worker session exits 0') or diag("stderr: $err");
	like($msgs->[1]{result}{content}[0]{text} // '', qr/agent=mcp:opencode/,
		'jawnos_where child process sees JAWNOS_AGENT=mcp:opencode');
}

# 5. The mcp_calls ledger records the canonical label and the raw client name.
{
	require DBI;
	my $db = "$tmp/mcp.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table mcp_calls (uuid text, machine text, minute text, tool text, ok int, out_bytes int, ms int, context text, ost text, server_time text)');
	$dbh->disconnect;
	my ($code, $msgs, $err) = run_mcp_steps({ JAWNOS_WHERE_DB => $db },
		init_req('Zed', 1),
		{ jsonrpc => '2.0', id => 2, method => 'tools/call',
			params => { name => 'jawnos_run', arguments => { command => 'printf "%s" "$JAWNOS_AGENT"' } } });
	is($code, 0, 'the ledger session exits 0') or diag("stderr: $err");
	my $check = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my ($ctx) = $check->selectrow_array('select context from mcp_calls limit 1');
	$check->disconnect;
	my $c = JSON::PP->new->decode($ctx // '{}');
	is($c->{'agent'}, 'mcp:zed', 'the ledger agent label is canonical mcp:zed for client Zed');
	is($c->{'client'}, 'Zed', 'the ledger keeps the raw client name');
}

# 6. where.pl and CodeIndex credit a command-code ancestor when no env is set.
{
	require DBI;
	my $bin = "$tmp/bin";
	make_path($bin);
	my $wrap = "$bin/command-code";
	put_file($wrap, "#!/bin/sh\n\"\$@\"\nexit \$?\n");
	chmod(0755, $wrap);

	my $wdb = "$tmp/where.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$wdb", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table where_calls (uuid text, machine text, minute text, name text, hit int, hits int, context text, ost text, server_time text)');
	$dbh->disconnect;

	my %saved;
	for my $k (keys %ENV) {
		if ($k =~ /^(?:JAWNOS_AGENT|JAWNOS_ORIGIN|JAWNOS_WHERE_LOG_OFF|OPENCODE(?:$|_)|COMMAND_?CODE(?:$|_)|ZED_|TERM_PROGRAM|TERM)$/i) {
			$saved{$k} = $ENV{$k};
			delete $ENV{$k};
		}
	}
	$ENV{'JAWNOS_WHERE_DB'} = $wdb;
	my $old = getcwd();
	chdir($root) or die "chdir $root: $!";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, '/bin/sh', $wrap, $^X, "$root/scripts/where.pl", 'jawnosAgentsPanel');
	chdir($old);
	close $in;
	local $/;
	<$out>;
	<$err>;
	waitpid($pid, 0);
	my $check = DBI->connect("dbi:SQLite:dbname=$wdb", '', '', { RaiseError => 1, PrintError => 0 });
	my ($ctx) = $check->selectrow_array('select context from where_calls limit 1');
	$check->disconnect;
	my $c = JSON::PP->new->decode($ctx // '{}');
	is($c->{'origin'}, 'agent', 'where.pl credits the command-code wrapper as an agent');
	is($c->{'agent'}, 'command-code', 'where.pl names the ancestor command-code');

	my $code = 'require "JawnOS/Domain/CodeIndex.pm"; my ($o, $a) = subs::_code_index_caller({}); print "$o/$a";';
	my $cmd = 'exec </dev/null; ' . $^X . ' -I' . "$root/lib" . ' -e ' . "'$code'" . ' 2>/dev/null';
	my $pin;
	my $pout = gensym();
	my $perr = gensym();
	{
		my $cwd = getcwd();
		my $pid2 = open3($pin, $pout, $perr, '/bin/sh', $wrap, '/bin/sh', '-c', $cmd);
		close $pin;
		local $/;
		my $res = <$pout>;
		waitpid($pid2, 0);
		is(($res // ''), 'agent/command-code', 'CodeIndex names the ancestor command-code');
	}
	for my $k (keys %saved) { $ENV{$k} = $saved{$k} }
}

done_testing;
