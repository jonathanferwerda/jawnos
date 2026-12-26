# tests-for: scripts/land_enqueue.pl scripts/land_coordinator.pl scripts/verify_change.pl scripts/tests_for.pl
# suite: exclusive
# covers:    the enqueue preflight (a behind warning, a real-file conflict refused
#           before a ticket, a generated-only conflict allowed, --no-preflight),
#           verify_change's qa/lib include for a temp .t, and the picker's
#           ratio/effectively_full output with --max-ratio

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $real = abs_path("$FindBin::Bin/..");

sub sh {
	delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $o . $e);
}

sub git {
	my ($dir, @args) = @_;
	my ($code, $out) = sh('git', '-C', $dir, @args);
	$out =~ s/\s+$//;
	return ($code, $out);
}

sub base_files {
	my ($primary) = @_;
	make_path("$primary/scripts", "$primary/docs", "$primary/qa/coding_night",
		"$primary/.git-hooks");
	write_file("$primary/VERSION", "1\n");
	write_file("$primary/README", "base\n");
	write_file("$primary/real.txt", "base\n");
	write_file("$primary/docs/CHANGELOG.md", "# Changelog\n\n- v1 - base\n");
	write_file("$primary/docs/coding_agent_protocols.md", "protocols base\n");
	write_file("$primary/docs/engine.md", "Feature code lives in lib/feature.pm.\n");
	write_file("$primary/qa/coding_night/agent-index.md", "index base\n");
	write_file("$primary/scripts/land_enqueue.pl", read_file("$real/scripts/land_enqueue.pl"));
	write_file("$primary/scripts/land_lib.pl", read_file("$real/scripts/land_lib.pl"));
	write_file("$primary/scripts/docs_gate.pl", read_file("$real/scripts/docs_gate.pl"));
	write_file("$primary/scripts/docs_gate_accepted.json", read_file("$real/scripts/docs_gate_accepted.json"));
	# land_lib reads its budget from its neighbour.
	write_file("$primary/scripts/test_budget.pl", read_file("$real/scripts/test_budget.pl"));
}

# A bare origin whose trunk is `working`, a primary clone, and one linked
# worktree on agent/one cut from the base. Small on purpose: the preflight reads
# two commit ids and never touches the branch or its worktree.
sub fixture {
	my $dir     = tempdir(CLEANUP => 1);
	my $origin  = "$dir/origin.git";
	my $primary = "$dir/primary";
	my $wt      = "$dir/work";
	my $marker  = "$dir/marker";
	make_path($marker);

	my ($ic, $iout) = sh('git', 'init', '--bare', '-b', 'working', $origin);
	die "bare origin: $iout" if $ic != 0;
	my ($cc, $cout) = sh('git', 'clone', '-q', $origin, $primary);
	die "clone: $cout" if $cc != 0;

	git($primary, 'config', 'user.email', 'land_queue@example.test');
	git($primary, 'config', 'user.name',  'land queue test');
	base_files($primary);
	git($primary, 'add', '-A');
	my ($bc, $bout) = git($primary, 'commit', '-qm', 'v1 - base');
	die "base commit: $bout" if $bc != 0;
	git($primary, 'push', '-q', '-u', 'origin', 'working');
	git($primary, 'config', 'core.hooksPath', '.git-hooks');

	my ($wc, $wout) = git($primary, 'worktree', 'add', '-b', 'agent/one', $wt);
	die "worktree add: $wout" if $wc != 0;

	return {
		dir => $dir, origin => $origin, primary => $primary,
		wt => $wt, marker => $marker,
	};
}

sub commit_in {
	my ($dir, $file, $text, $subject) = @_;
	my $path = "$dir/$file";
	(my $parent = $path) =~ s{/[^/]+$}{};
	make_path($parent) unless -d $parent;
	write_file($path, $text);
	git($dir, 'add', '--', $file);
	my ($rc, $out) = git($dir, 'commit', '-qm', $subject);
	die "commit $subject: $out" if $rc != 0;
}

# Each file is its own commit, so advancing the trunk also puts the branch a
# measurable number of commits behind it.
sub advance {
	my ($f, %files) = @_;
	my $n = 0;
	for my $file (sort keys %files) {
		commit_in($f->{'primary'}, $file, $files{$file}, 'trunk change ' . ++$n);
	}
	my ($rc, $out) = git($f->{'primary'}, 'push', '-q', 'origin', 'working');
	die "trunk push: $out" if $rc != 0;
}

sub enqueue {
	my ($f, @args) = @_;
	local $ENV{'LAND_TEST_DIR'} = $f->{'marker'};
	local $ENV{'JAWNOS_LAND_NO_KICK'} = 1;
	my $cwd = getcwd();
	chdir $f->{'wt'} or die "chdir $f->{'wt'}: $!";
	my ($rc, $out) = sh($^X, 'scripts/land_enqueue.pl',
		'--trunk', 'working', '--no-kick', '--json', @args);
	chdir $cwd or die "chdir back: $!";
	return ($rc, $out);
}

sub tickets {
	my ($f) = @_;
	return glob("$f->{'primary'}/.git/land-queue/*.json");
}

# --- behind + a generated-only conflict: warn, still enqueue -------------------
subtest 'a behind branch with a generated-only conflict still enqueues' => sub {
	my $f = fixture();
	commit_in($f->{'wt'}, 'VERSION', "agent\n", 'agent version');
	commit_in($f->{'wt'}, 'qa/coding_night/agent-index.md', "agent index\n", 'agent index');
	advance($f,
		'VERSION' => "trunk\n",
		'qa/coding_night/agent-index.md' => "trunk index\n",
		'trunk-only.txt' => "trunk\n",
	);

	my ($rc, $out) = enqueue($f);
	is($rc, 0, 'the enqueue is accepted') or diag($out);
	like($out, qr/behind origin\/working/, 'it warns that the branch is behind the trunk');
	like($out, qr/conflicts only in generated files/,
		'it notes the conflict is only in files the lander regenerates');
	my @t = tickets($f);
	is(scalar @t, 1, 'a ticket was written');
};

# --- a real-file conflict is refused as a rebase, and --no-preflight skips the checks
subtest 'a real-file conflict is refused before a ticket is written' => sub {
	my $f = fixture();
	commit_in($f->{'wt'}, 'real.txt', "agent\n", 'agent real');
	advance($f,
		'real.txt' => "trunk\n",
		'VERSION'  => "trunk\n",
	);

	my ($rc, $out) = enqueue($f);
	is($rc, 1, 'the enqueue is refused');
	like($out, qr/"reason_class":"rebase"/, 'the reason class is rebase (the agent rebases its own worktree)');
	like($out, qr/real\.txt/, 'the message names the real file');
	like($out, qr/coding_rebase\.pl/, 'and points at the sanctioned rebase');
	my @t = tickets($f);
	is(scalar @t, 0, 'no ticket was written');
	like($out, qr/behind origin\/working/, 'it still warns that the branch is behind');

	my ($rc2, $out2) = enqueue($f, '--no-preflight');
	is($rc2, 0, '--no-preflight queues the branch anyway') or diag($out2);
	unlike($out2, qr/behind origin\/working/, 'no behind warning with --no-preflight');
	unlike($out2, qr/conflicts only in generated files/, 'no conflict note either');
	my @t2 = tickets($f);
	is(scalar @t2, 1, 'a ticket is written');
};

# --- the agent rebases itself: after a fetch + rebase the same branch enqueues --
subtest 'a branch that carries merge commits is told to rebase linear' => sub {
	my $f = fixture();
	commit_in($f->{'wt'}, 'one.txt', "one\n", 'one: on the branch');
	# Merge the trunk into the branch the way a busy agent might: the branch
	# now carries a merge commit the lander refuses.
	advance($f, 'two.txt' => "two\n");
	git($f->{'wt'}, 'fetch', 'origin', 'working');
	git($f->{'wt'}, 'merge', '--no-edit', 'origin/working');

	my ($rc, $out) = enqueue($f);
	is($rc, 1, 'the enqueue is refused');
	like($out, qr/"reason_class":"rebase"/, 'with the rebase class');
	like($out, qr/merge commits/, 'naming the merge commits');
	my @t = tickets($f);
	is(scalar @t, 0, 'no ticket was written');

	git($f->{'wt'}, 'rebase', 'origin/working');
	my ($rc2, $out2) = enqueue($f);
	is($rc2, 0, 'once the agent rebases, the branch enqueues') or diag($out2);
	my @t2 = tickets($f);
	is(scalar @t2, 1, 'a ticket is written');
};

# --- a docs gate refusal blocks the branch before a ticket --------------------
subtest 'a branch changing a documented path without a doc update is refused' => sub {
	my $f = fixture();
	commit_in($f->{'wt'}, 'lib/feature.pm', "package Feature; 1;\n", 'feature source');

	my ($rc, $out) = enqueue($f);
	is($rc, 1, 'the enqueue is refused') or diag($out);
	like($out, qr/"reason_class":"docs"/, 'the reason class is docs');
	like($out, qr/lib\/feature\.pm/, 'the message names the changed path');
	like($out, qr/docs\/engine\.md/, 'and the doc that names it');
	like($out, qr/docs_gate_accepted\.json/, 'and the accepted-reason escape');
	my @t = tickets($f);
	is(scalar @t, 0, 'no ticket was written');

	commit_in($f->{'wt'}, 'docs/engine.md', "Feature code lives in lib/feature.pm (updated).\n", 'engine doc update');
	my ($rc2, $out2) = enqueue($f);
	is($rc2, 0, 'updating the naming doc lets the branch enqueue') or diag($out2);
	my @t2 = tickets($f);
	is(scalar @t2, 1, 'a ticket is written');
};

# --- --allow-dirty is recorded on the ticket --------------------------------------
subtest '--allow-dirty is recorded on the ticket' => sub {
	my $f = fixture();
	commit_in($f->{'wt'}, 'real.txt', "agent\n", 'agent real');
	my ($rc, $out) = enqueue($f, '--allow-dirty');
	is($rc, 0, 'the enqueue is accepted') or diag($out);
	my @t = tickets($f);
	is(scalar @t, 1, 'a ticket was written');
	like(read_file($t[0]), qr/allow_dirty[^0-9]*1/, 'carrying allow_dirty for the coordinator apply step');
	like(read_file("$real/scripts/land_coordinator.pl"), qr/wave_allow_dirty/,
		'and the coordinator skips the primary fast-forward for such a wave');
};

# --- verify_change: a temp .t that uses qa/lib/Probe compiles in --range -------
subtest 'a temp .t that uses qa/lib/Probe compiles under --range' => sub {
	my $repo = tempdir(CLEANUP => 1);
	make_path("$repo/scripts", "$repo/qa/lib", "$repo/t");
	write_file("$repo/scripts/verify_change.pl",
		read_file("$real/scripts/verify_change.pl"));
	write_file("$repo/qa/lib/Probe.pm", "package Probe;\nsub ok { 1 }\n1;\n");
	write_file("$repo/t/probe.t", "1;\n");

	sh('git', '-C', $repo, 'init', '-q');
	sh('git', '-C', $repo, 'config', 'user.email', 'land_queue@example.test');
	sh('git', '-C', $repo, 'config', 'user.name',  'land queue test');
	sh('git', '-C', $repo, 'config', 'commit.gpgsign', 'false');
	sh('git', '-C', $repo, 'add', '-A');
	sh('git', '-C', $repo, 'commit', '-qm', 'base');

	# The .t is the only file in the range, so verify_change copies it to a temp
	# file and compiles it there - the exact shape that failed when qa/lib was
	# not on @INC.
	write_file("$repo/t/probe.t", "use Probe;\n1;\n");
	sh('git', '-C', $repo, 'add', '-A');
	sh('git', '-C', $repo, 'commit', '-qm', 'probe');

	my ($rc, $out) = sh($^X, "$repo/scripts/verify_change.pl",
		'--range', 'HEAD~1..HEAD', '--quiet');
	is($rc, 0, 'the .t compiles with qa/lib on @INC') or diag($out);
	unlike($out, qr/FAIL/, 'and nothing is reported as failed');
};

# --- the picker reports how broad a "scoped" selection is ----------------------
subtest 'the picker emits ratio and effectively_full' => sub {
	my ($rc, $out) = sh($^X, "$real/scripts/tests_for.pl",
		'--files', 'lib/JawnOS/Domain/Format.pm', '--json');
	is($rc, 0, 'the picker runs') or diag($out);
	like($out, qr/"ratio":\d+\.\d+/, 'it reports a ratio');
	like($out, qr/"effectively_full":[01]/, 'and whether that is effectively the full suite');

	my ($frc, $fout) = sh($^X, "$real/scripts/tests_for.pl", '--files', 't/10-language.t',
		'--max-ratio', '0', '--json');
	is($frc, 0, '--max-ratio runs');
	like($fout, qr/"full":1/, 'a selection over the cap runs the full suite');
	like($fout, qr/"ratio":1\.00/, 'and the ratio reports the whole suite');
	like($fout, qr/"effectively_full":1/, 'which is flagged effectively full');
};

done_testing();
