#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl scripts/agent_jobs.pl docs/agent-write-mcp.md
# covers:    jawnos_jobs MCP tool - tools/list, post, list, take, status and complete
#            through the shared claim-board job store in a temp git worktree

use strict;
use warnings;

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
make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");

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
put_file("$repo/README", "fixture\n");
copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl") or die "copy mcp: $!";
chmod(0755, "$repo/scripts/agent_write_mcp.pl");
copy("$root/scripts/agent_claim.pl", "$repo/scripts/agent_claim.pl") or die "copy claim: $!";
chmod(0755, "$repo/scripts/agent_claim.pl");
copy("$root/scripts/agent_jobs.pl", "$repo/scripts/agent_jobs.pl") or die "copy jobs: $!";
chmod(0755, "$repo/scripts/agent_jobs.pl");
copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
	or die "copy privacy: $!";

is(git_in($repo, 'init', '-q'), 0, 'temp repo initialised');
git_in($repo, 'config', 'user.email', 'claim-test@example.test');
git_in($repo, 'config', 'user.name',  'jobs mcp test');
git_in($repo, 'checkout', '-q', '-b', 'working');
git_in($repo, 'add', '.');
is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');
is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task", '-b', 'agent/task'), 0, 'fixture worktree');

my $task  = abs_path("$repo/.worktrees/task");
my $jobs  = "$repo/.git/agent-claims/jobs";
my $JSON  = JSON::PP->new->utf8;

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
				if (fileno($fh) == fileno($out)) { $buf .= $chunk; }
				else { $se .= $chunk; }
			}
		}
		my $msg = eval { JSON::PP->new->utf8->decode($buf) };
		push @msgs, defined $msg ? $msg : { parse_error => $@ };
	}
	close $in;
	waitpid($pid, 0);
	return ($? >> 8, \@msgs, $se);
}

sub call {
	my ($id, $name, $args) = @_;
	return {
		jsonrpc => '2.0', id => $id, method => 'tools/call',
		params => { name => $name, arguments => $args },
	};
}

sub job_file {
	my ($id) = @_;
	my $text = read_raw("$jobs/$id.json");
	return undef unless length $text;
	my $j = eval { $JSON->decode($text) };
	return ref $j eq 'HASH' ? $j : undef;
}

my ($code, $msgs, $err) = run_mcp_steps($repo,
	{ jsonrpc => '2.0', id => 1, method => 'tools/list' },
	call(2, 'jawnos_jobs', {
		action => 'post', title => 'MCP job board smoke test',
		body => 'posted through jawnos_jobs', labels => [ 'bug', 'critical' ],
		paths => [ 'lib/Foo.pm' ], worktree => 'task', scope => 'jobsscope01',
	}),
	call(3, 'jawnos_jobs', {
		action => 'list', worktree => 'task', scope => 'jobsscope01',
	}),
	call(4, 'jawnos_jobs', {
		action => 'take', id => '1', worktree => 'task', scope => 'jobsscope01',
	}),
	call(5, 'jawnos_jobs', {
		action => 'complete', id => '1', worktree => 'task', scope => 'jobsscope01',
	}),
	call(6, 'jawnos_jobs', {
		action => 'list', status => 'done', worktree => 'task', scope => 'jobsscope01',
	}),
	call(7, 'jawnos_jobs', {
		action => 'post', title => 'MCP phase job', worktree => 'task', scope => 'jobsscope01',
	}),
	call(8, 'jawnos_jobs', {
		action => 'take', id => '2', status => 'planning', worktree => 'task', scope => 'jobsscope01',
	}),
	call(9, 'jawnos_jobs', {
		action => 'status', id => '2', status => 'building', worktree => 'task', scope => 'jobsscope01',
	}),
	call(10, 'jawnos_jobs', {
		action => 'list', status => 'building', worktree => 'task', scope => 'jobsscope01',
	}),
	call(11, 'jawnos_jobs', {
		action => 'complete', id => '2', worktree => 'task', scope => 'jobsscope01',
	}),
	call(12, 'jawnos_jobs', {
		action => 'similar', title => 'MCP job board smoke test', paths => [ 'lib/Foo.pm' ], all => 1,
		worktree => 'task', scope => 'jobsscope01',
	}),
	call(13, 'jawnos_jobs', {
		action => 'overlaps', worktree => 'task', scope => 'jobsscope01',
	}),
	call(14, 'jawnos_jobs', {
		action => 'post', title => 'MCP roadmap parent', body => 'Status: active',
		labels => [ 'roadmap' ], worktree => 'task', scope => 'jobsscope01',
	}),
	call(15, 'jawnos_jobs', {
		action => 'post', title => 'MCP child slice', parent => '3',
		labels => [ 'slice' ], paths => [ 'lib/Foo.pm' ],
		worktree => 'task', scope => 'jobsscope01',
	}),
	call(16, 'jawnos_jobs', {
		action => 'list', roots => 1, status => 'all', worktree => 'task', scope => 'jobsscope01',
	}),
	call(17, 'jawnos_jobs', {
		action => 'tree', id => '3', depth => 2, worktree => 'task', scope => 'jobsscope01',
	}),
	call(18, 'jawnos_jobs', {
		action => 'children', id => '3', worktree => 'task', scope => 'jobsscope01',
	}),
	call(19, 'jawnos_jobs', {
		action => 'ready', parent => '3', worktree => 'task', scope => 'jobsscope01',
	}),
	call(20, 'jawnos_jobs', {
		action => 'gate', id => '4', worktree => 'task', scope => 'jobsscope01',
	}),
	call(21, 'jawnos_jobs', {
		action => 'list', parent => '3', worktree => 'task', scope => 'jobsscope01',
	}),
);

is($code, 0, 'jobs MCP session exits 0') or diag("stderr: $err");
my @tools = map { $_->{name} } @{ $msgs->[0]{result}{tools} // [] };
ok(scalar(grep { $_ eq 'jawnos_jobs' } @tools), 'tools/list offers jawnos_jobs');

my $post = $msgs->[1]{result}{content}[0]{text} // '';
is($msgs->[1]{result}{isError}, 0, 'post succeeds through MCP');
like($post, qr/posted job 00000001/, 'post prints job id');
my $j1 = job_file('00000001');
ok(defined $j1, 'job file written');
is($j1->{'title'}, 'MCP job board smoke test', 'title recorded');
is_deeply($j1->{'labels'}, [ 'bug', 'critical' ], 'labels recorded');

my $list = $msgs->[2]{result}{content}[0]{text} // '';
is($msgs->[2]{result}{isError}, 0, 'list succeeds');
like($list, qr/MCP job board smoke test/, 'list shows posted job');

my $take = $msgs->[3]{result}{content}[0]{text} // '';
is($msgs->[3]{result}{isError}, 0, 'take succeeds without an active claim');
like($take, qr/took job 00000001/, 'take prints job id');

my $complete = $msgs->[4]{result}{content}[0]{text} // '';
is($msgs->[4]{result}{isError}, 0, 'complete succeeds');
like($complete, qr/completed job 00000001/, 'complete prints job id');
my $done = job_file('00000001');
is($done->{'status'}, 'done', 'job done');
like($done->{'completed_by'}, qr{/jobsscope01$}, 'agent carries thread scope');

my $done_list = $msgs->[5]{result}{content}[0]{text} // '';
is($msgs->[5]{result}{isError}, 0, 'done list succeeds');
like($done_list, qr/MCP job board smoke test/, 'status=done shows completed job');

my ($jobs_tool) = grep { ($_->{name} // '') eq 'jawnos_jobs' } @{ $msgs->[0]{result}{tools} || [] };
my $action_enum = $jobs_tool->{inputSchema}{properties}{action}{enum} || [];
ok((grep { $_ eq 'status' } @$action_enum), 'the schema offers the status action');
ok((grep { $_ eq 'tree' } @$action_enum), 'the schema offers the tree action');
ok((grep { $_ eq 'ready' } @$action_enum), 'the schema offers the ready action');
ok($jobs_tool->{inputSchema}{properties}{roots}, 'the schema offers the roots filter');
ok($jobs_tool->{inputSchema}{properties}{depth}, 'the schema offers the tree depth');
my $status_enum = $jobs_tool->{inputSchema}{properties}{status}{enum} || [];
ok((grep { $_ eq 'building' } @$status_enum), 'the schema offers the building phase');
like($jobs_tool->{description} // '', qr/Post a job for any work/, 'the description tells agents to post discovered work');

is($msgs->[7]{result}{isError}, 0, 'take with a phase succeeds');
like($msgs->[7]{result}{content}[0]{text} // '', qr/took job 00000002/, 'take prints the phase job');

is($msgs->[8]{result}{isError}, 0, 'status action succeeds');
like($msgs->[8]{result}{content}[0]{text} // '', qr/status -> building/, 'status prints the new phase');

my $building_list = $msgs->[9]{result}{content}[0]{text} // '';
is($msgs->[9]{result}{isError}, 0, 'status=building list succeeds');
like($building_list, qr/MCP phase job/, 'status=building shows the phase job');

is($msgs->[10]{result}{isError}, 0, 'phase job completes');
is(job_file('00000002')->{'status'}, 'done', 'phase job done');

my $similar_ans = $msgs->[11]{result}{content}[0]{text} // '';
is($msgs->[11]{result}{isError}, 0, 'similar action succeeds');
like($similar_ans, qr/MCP job board smoke test/, 'similar names the matching job');
like($similar_ans, qr/similar/, 'similar answers with its ranked list');

my $overlaps_ans = $msgs->[12]{result}{content}[0]{text} // '';
is($msgs->[12]{result}{isError}, 0, 'overlaps action succeeds');
like($overlaps_ans, qr/job overlaps|overlaps/, 'overlaps answers with its pair list');

my $parent_post = $msgs->[13]{result}{content}[0]{text} // '';
is($msgs->[13]{result}{isError}, 0, 'parent roadmap post succeeds');
like($parent_post, qr/posted job 00000003/, 'parent post prints its id');
my $child_post = $msgs->[14]{result}{content}[0]{text} // '';
is($msgs->[14]{result}{isError}, 0, 'child slice post succeeds');
like($child_post, qr/posted job 00000004/, 'child post prints its id');
is(job_file('00000004')->{'parent_id'}, '00000003', 'child records the parent');

my $roots_ans = $msgs->[15]{result}{content}[0]{text} // '';
is($msgs->[15]{result}{isError}, 0, 'roots list succeeds');
like($roots_ans, qr/MCP roadmap parent/, 'roots list shows the roadmap parent');
unlike($roots_ans, qr/MCP child slice/, 'roots list hides the child slice');

my $tree_ans = $msgs->[16]{result}{content}[0]{text} // '';
is($msgs->[16]{result}{isError}, 0, 'tree action succeeds');
like($tree_ans, qr/MCP roadmap parent/, 'tree shows the root job');
like($tree_ans, qr/MCP child slice/, 'tree shows the child slice');

my $children_ans = $msgs->[17]{result}{content}[0]{text} // '';
is($msgs->[17]{result}{isError}, 0, 'children action succeeds');
like($children_ans, qr/MCP child slice/, 'children shows the direct slice');

my $ready_ans = $msgs->[18]{result}{content}[0]{text} // '';
is($msgs->[18]{result}{isError}, 0, 'ready action succeeds');
like($ready_ans, qr/MCP child slice/, 'ready shows the child slice');
like($ready_ans, qr/ready\s+00000004\s+MCP child slice/, 'ready marks the child ready');

my $gate_ans = $msgs->[19]{result}{content}[0]{text} // '';
is($msgs->[19]{result}{isError}, 0, 'gate action succeeds');
like($gate_ans, qr/^ready\s+00000004\b/m, 'gate reports the child ready');

my $child_list = $msgs->[20]{result}{content}[0]{text} // '';
is($msgs->[20]{result}{isError}, 0, 'parent list succeeds');
like($child_list, qr/MCP child slice/, 'parent list shows the child slice');
unlike($child_list, qr/MCP roadmap parent/, 'parent list hides the parent itself');

done_testing;
