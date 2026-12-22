#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl
# covers:    an MCP server keeps answering when a yielding tool call (its inner
#           job thread) overlaps the main loop reaping a finished tool thread;
#           Perl's threads module deadlocked on that join/create pair.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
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
my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/jawnos";
make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

put_file("$repo/lib/Thing.pm", "package Thing;\nsub thing {\n\treturn 1;\n}\n1;\n");
copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
	or die "copy agent_write_mcp.pl: $!";
chmod(0755, "$repo/scripts/agent_write_mcp.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy PrivacyFilter.pm: $!";

local $ENV{'JAWNOS_MCP_KEEP_WARM_SECONDS'} = 0.15;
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

my $buf = '';
my $se = '';
my $json = JSON::PP->new->utf8->canonical;
my $send = sub {
	my ($req) = @_;
	my $line = $json->encode($req) . "\n";
	my $off = 0;
	while ($off < length $line) {
		my $n = syswrite($in, $line, length($line) - $off, $off);
		die "write MCP request: $!" unless defined $n && $n > 0;
		$off += $n;
	}
};
my $next_msg;
{
	my $pending = [];
	$next_msg = sub {
		my ($deadline) = @_;
		while (1) {
			if (@$pending) { return shift @$pending; }
			if ($buf =~ /\n/) {
				my ($line, $rest) = split /\n/, $buf, 2;
				$buf = defined $rest ? $rest : '';
				push @$pending, $json->decode($line);
				next;
			}
			my $left = $deadline - time();
			return undef if $left <= 0;
			my $sel = IO::Select->new($out, $err);
			my @ready = $sel->can_read($left > 1 ? 1 : $left);
			next unless @ready;
			for my $fh (@ready) {
				my $n = sysread($fh, my $chunk, 65536);
				if (!defined $n || $n == 0) { $sel->remove($fh); next; }
				if (fileno($fh) == fileno($out)) { $buf .= $chunk }
				else { $se .= $chunk }
			}
		}
	};
}

$send->({ jsonrpc => '2.0', id => 1, method => 'initialize',
	params => { protocolVersion => '2024-11-05', clientInfo => { name => 'Zed' } } });
my $init = $next_msg->(time() + 20);
ok($init && $init->{id} && $init->{id} == 1, 'the MCP server answers initialize');
$send->({ jsonrpc => '2.0', method => 'notifications/initialized' });
$send->({ jsonrpc => '2.0', id => 2, method => 'tools/call',
	params => { name => 'jawnos_privacy_scope', arguments => { id => 'threadrace01' } } });
my $scope = $next_msg->(time() + 20);
ok($scope && $scope->{id} && $scope->{id} == 2, 'the privacy scope call answers');

# A yielding jawnos_run starts an inner job thread from a worker thread. The
# main loop then reaps the finished previous tool threads. Old code hung in
# threads->create / threads->join on the first few iterations.
my $ok_all = 1;
my $id = 10;
for my $i (1 .. 20) {
	my $run_id = $id++;
	my $read_id = $id++;
	$send->({ jsonrpc => '2.0', id => $run_id, method => 'tools/call',
		params => { name => 'jawnos_run', arguments => {
			command => 'sleep 0.4; printf "race-done\n"', timeout => 10, scope => 'threadrace01' } } });
	$send->({ jsonrpc => '2.0', id => $read_id, method => 'tools/call',
		params => { name => 'jawnos_read', arguments => {
			path => 'jawnos/lib/Thing.pm', scope => 'threadrace01' } } });
	my %got;
	my $deadline = time() + 12;
	while (!$got{$run_id} || !$got{$read_id}) {
		my $msg = $next_msg->($deadline);
		last unless $msg;
		$got{$msg->{id}} = $msg if defined $msg->{id};
	}
	my $both = $got{$run_id} && $got{$read_id};
	my $run_txt = ($got{$run_id} && $got{$run_id}{result}{content}[0]{text}) // '';
	my $read_txt = ($got{$read_id} && $got{$read_id}{result}{content}[0]{text}) // '';
	if (!$both || $run_txt !~ /still running after \d+s .*job [0-9a-fx]+/
		|| $read_txt !~ /sub thing/) {
		$ok_all = 0;
		ok(0, "iteration $i: both concurrent calls answered (run=" . (length $run_txt ? $run_txt : 'MISSING')
			. ', read=' . (length $read_txt ? 'ok' : 'MISSING') . ')');
		last;
	}
}
ok($ok_all, '20 overlapping yielding-run and read pairs all answered');
if (!$ok_all) { diag("stderr: $se") if length $se; }

close $in;
my $select = IO::Select->new($out, $err);
my $exit_deadline = time() + 20;
while ($select->count && time() < $exit_deadline) {
	for my $fh ($select->can_read(0.5)) {
		my $n = sysread($fh, my $chunk, 65536);
		if (!defined $n || $n == 0) { $select->remove($fh); next; }
		$se .= $chunk if fileno($fh) == fileno($err);
	}
}
kill 'TERM', $pid if $select->count;
waitpid($pid, 0);
my $exit_code = $? >> 8;
is($exit_code, 0, 'the MCP server exits 0 after stdin closes') or diag("stderr: $se");

done_testing();
