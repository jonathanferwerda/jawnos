#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Sync.pm lib/JawnOS/Domain/Run.pm docs/agent-write-mcp.md docs/sync-transport.md
# covers:    every MCP tool call writes one sanitized mcp_calls row (tool, ok,
#           out_bytes, ms, context) for read and run, including JSON-RPC and
#           tool errors, without storing command or query text; logging is
#           guarded when the database is missing and off with JAWNOS_MCP_LOG_OFF;
#           the migration, sync carry list, retention prune and docs stay wired.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use Encode ();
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
my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;
eval { require DBI; 1 } or plan skip_all => 'DBI is required';

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib", "$repo/lib/JawnOS/Domain", "$repo/database");

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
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
put_file("$repo/lib/Thing.txt", "line one\nline two\nline three\n");
copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
	or die "copy agent_write_mcp.pl: $!";
chmod(0755, "$repo/scripts/agent_write_mcp.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";
copy("$root/lib/JawnOS/DB.pm", "$repo/lib/JawnOS/DB.pm")
	or die "copy DB.pm: $!";

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'jane@example.com');
git_in($repo, 'config', 'user.name', 'Test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');

my $db = "$tmp/calls.db";
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table mcp_calls (uuid text, machine text, minute text, tool text, ok int, out_bytes int, ms int, context text, ost text, server_time text)');
	$dbh->disconnect;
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

my $init = {
	jsonrpc => '2.0', id => 1, method => 'initialize',
	params => { protocolVersion => '2024-11-05', clientInfo => { name => 'zed-test' } },
};
my $run_cmd = 'printf SECRET_CMD_TOKEN';

{
	local $ENV{'JAWNOS_WHERE_DB'} = $db;
	local $ENV{'JAWNOS_MCP_LOG_OFF'};
	delete $ENV{'JAWNOS_MCP_LOG_OFF'};

	my ($code, $msgs, $err) = run_mcp_steps($repo,
		$init,
		{ jsonrpc => '2.0', id => 2, method => 'tools/call',
		  params => { name => 'jawnos_read', arguments => { path => 'lib/Thing.txt', offset => 1, limit => 2 } } },
		{ jsonrpc => '2.0', id => 3, method => 'tools/call',
		  params => { name => 'jawnos_run', arguments => { command => $run_cmd } } },
		{ jsonrpc => '2.0', id => 4, method => 'tools/call',
		  params => { name => 'jawnos_read', arguments => { offset => 1 } } },
		{ jsonrpc => '2.0', id => 5, method => 'tools/call',
		  params => { name => 'jawnos_run', arguments => { command => 'printf SECRET_FAIL_TOKEN; exit 3' } } },
	);
	is($code, 0, 'MCP session exits 0') or diag("stderr: $err");
	is($msgs->[1]{result}{isError}, 0, 'jawnos_read succeeds');
	like($msgs->[1]{result}{content}[0]{text}, qr/^1\tline one$/m, 'read returns its range');
	is($msgs->[2]{result}{isError}, 0, 'jawnos_run succeeds');
	like($msgs->[2]{result}{content}[0]{text}, qr/SECRET_CMD_TOKEN/, 'run output is returned to the model');
	ok($msgs->[3]{error}, 'a missing read path is a JSON-RPC error');
	ok($msgs->[4]{result}{isError}, 'a failing command is a tool error');

	my $check = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my $rows = $check->selectall_arrayref(
		'select uuid, machine, minute, tool, ok, out_bytes, ms, context, ost, server_time from mcp_calls order by rowid',
		{ Slice => {} });
	$check->disconnect;
	is(scalar @$rows, 4, 'one ledger row per tool call, not for initialize');
	# A job-run tool answers before its row commits, so rows can land in any
	# order; classify by tool and outcome instead of relying on rowid order.
	my @reads = grep { $_->{'tool'} eq 'jawnos_read' } @$rows;
	my @runs  = grep { $_->{'tool'} eq 'jawnos_run' } @$rows;
	is(scalar @reads, 2, 'each row names its tool: two reads');
	is(scalar @runs, 2, 'and two runs');
	my ($read_ok)  = grep { $_->{'ok'} == 1 } @reads;
	my ($read_err) = grep { $_->{'ok'} == 0 } @reads;
	my ($run_ok)   = grep { $_->{'ok'} == 1 } @runs;
	my ($run_err)  = grep { $_->{'ok'} == 0 } @runs;
	ok($read_ok && $read_err && $run_ok && $run_err, 'ok records success, bad args and a failing tool');
	my $read_bytes = length(Encode::encode('UTF-8', $msgs->[1]{result}{content}[0]{text}));
	is($read_ok->{'out_bytes'}, $read_bytes, 'out_bytes is the UTF-8 size of the tool result');
	cmp_ok($run_ok->{'out_bytes'}, '>', 0, 'run output is priced too');
	for my $r (@$rows) {
		like($r->{'ms'}, qr/^\d+$/, 'ms is an integer duration');
		like($r->{'minute'}, qr/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$/, 'minute is the ledger key');
		like($r->{'ost'}, qr/^\d+$/, 'ost is a millisecond timestamp');
		like($r->{'server_time'}, qr/^\d+$/, 'server_time rides the sync');
		ok(length $r->{'machine'}, 'the machine is named');
		ok(length $r->{'uuid'}, 'every row has a uuid');
	}
	is(scalar(keys %{ { map { $_->{'uuid'} => 1 } @$rows } }), 4, 'uuids are distinct');

	my %ctx = map { $_->{'uuid'} => JSON::PP->new->utf8->decode($_->{'context'}) } @$rows;
	my $rctx = $ctx{$read_ok->{'uuid'}};
	my $ectx = $ctx{$read_err->{'uuid'}};
	my $uctx = $ctx{$run_ok->{'uuid'}};
	my $fctx = $ctx{$run_err->{'uuid'}};
	is($rctx->{'origin'}, 'agent', 'the call is attributed to an agent');
	is($rctx->{'agent'}, 'mcp:zed-test', 'with the MCP client label');
	is($rctx->{'client'}, 'zed-test', 'and the client name from initialize');
	is(abs_path($rctx->{'cwd'}), abs_path($repo), 'the cwd is recorded');
	is($rctx->{'args'}{'path'}, 'lib/Thing.txt', 'a read records its path');
	is($rctx->{'args'}{'offset'}, 1, 'and its offset');
	is($rctx->{'args'}{'limit'}, 2, 'and its limit');

	is($uctx->{'args'}{'command_bytes'}, length($run_cmd), 'a run records the command size');
	ok(!exists $uctx->{'args'}{'command'}, 'but never the command text');
	unlike($run_ok->{'context'}, qr/SECRET_CMD_TOKEN/, 'so the raw command is not in the ledger');
	like($run_ok->{'context'}, qr/"command_bytes":23/, 'the size is the only command trace');

	like($ectx->{'args'}{'error'}, qr/give path or symbol/, 'a bad-args call records its error');
	is($fctx->{'args'}{'error'}, 'exit 3', 'a failing command records its exit status, not its output');
	unlike($run_err->{'context'}, qr/SECRET_FAIL_TOKEN/, 'so a failing command output never enters the ledger');
}

# --- missing database: logging is skipped and the call still works ---------
{
	local $ENV{'JAWNOS_WHERE_DB'} = "$tmp/missing.db";
	local $ENV{'JAWNOS_MCP_LOG_OFF'};
	delete $ENV{'JAWNOS_MCP_LOG_OFF'};
	my ($code, $msgs) = run_mcp_steps($repo,
		$init,
		{ jsonrpc => '2.0', id => 2, method => 'tools/call',
		  params => { name => 'jawnos_read', arguments => { path => 'lib/Thing.txt' } } },
	);
	is($code, 0, 'a missing ledger database does not break the session');
	is($msgs->[1]{result}{isError}, 0, 'and the tool call still succeeds');
	ok(!-e "$tmp/missing.db", 'and no database file is created');
}

# --- JAWNOS_MCP_LOG_OFF turns the ledger off ---------------------------------
{
	local $ENV{'JAWNOS_WHERE_DB'} = $db;
	local $ENV{'JAWNOS_MCP_LOG_OFF'} = 1;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my ($before) = $dbh->selectrow_array('select count(*) from mcp_calls');
	$dbh->disconnect;
	my ($code, $msgs) = run_mcp_steps($repo,
		$init,
		{ jsonrpc => '2.0', id => 2, method => 'tools/call',
		  params => { name => 'jawnos_read', arguments => { path => 'lib/Thing.txt' } } },
		{ jsonrpc => '2.0', id => 3, method => 'tools/call',
		  params => { name => 'jawnos_run', arguments => { command => 'true' } } },
	);
	is($code, 0, 'the session runs with logging off');
	is($msgs->[1]{result}{isError}, 0, 'and reads still succeed');
	my $dbh2 = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my ($after) = $dbh2->selectrow_array('select count(*) from mcp_calls');
	$dbh2->disconnect;
	is($after, $before, 'no row is written when JAWNOS_MCP_LOG_OFF is set');
}

# --- migration, sync, retention and docs are wired ---------------------------
sub slurp_file {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}
my $mig = slurp_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($mig, qr/create table if not exists mcp_calls/s, 'the migration creates mcp_calls');
like($mig, qr/idx_mcp_calls_minute on mcp_calls/s, 'with a minute index');
my $sync = slurp_file("$root/lib/JawnOS/Domain/Sync.pm");
like($sync, qr/sync_carry_tables.*?\bmcp_calls\b/s, 'mcp_calls rides the carry tables');
my $run = slurp_file("$root/lib/JawnOS/Domain/Run.pm");
like($run, qr/delete from mcp_calls where minute/s, 'the retention prune ages out mcp_calls');
my $doc = slurp_file("$root/docs/agent-write-mcp.md");
like($doc, qr/mcp_calls/, 'the MCP doc names the call ledger');
like($doc, qr/JAWNOS_MCP_LOG_OFF/, 'and its off switch');
my $sdoc = slurp_file("$root/docs/sync-transport.md");
like($sdoc, qr/mcp_calls/, 'the sync doc lists the carry table');

done_testing();
