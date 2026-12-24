# tests-for: scripts/docs_gate.pl scripts/docs_gate_accepted.json
# covers:    the docs gate: a changed source path named by a tracked doc fails
#            unless one of those docs changed in the same set; the accepted-reason
#            allowlist; tightened keys (full path, distinctive suffix, CamelCase
#            stem; generic basenames ignored); --range/--staged/--worktree modes;
#            --rev reads the docs from a revision; the JSON report and the real
#            allowlist file parse

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $real = abs_path("$FindBin::Bin/..");
my $script = "$real/scripts/docs_gate.pl";
my $real_allow = "$real/scripts/docs_gate_accepted.json";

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

sub write_text {
	my ($path, $text) = @_;
	if ($path =~ m{^(.*)/[^/]+$}) { make_path($1) unless -d $1 }
	open my $fh, '>', $path or die "$path: $!";
	print $fh $text;
	close $fh;
}

sub commit {
	my ($dir, $msg) = @_;
	git($dir, 'add', '-A');
	my ($rc, $out) = git($dir, 'commit', '-qm', $msg);
	die "commit $msg: $out" if $rc != 0;
}

sub fixture {
	my %docs = @_;
	my $dir = tempdir(CLEANUP => 1);
	sh('git', 'init', '-q', '-b', 'main', $dir);
	git($dir, 'config', 'user.email', 'docs-gate-test@example.invalid');
	git($dir, 'config', 'user.name',  'docs gate test');
	git($dir, 'config', 'commit.gpgsign', 'false');
	$docs{'docs/engine.md'} = "The engine lives in src/cache.rs and JawnNativeThing.java.\n"
		unless exists $docs{'docs/engine.md'};
	$docs{'docs/config.md'} = "A note on config_loader.py in tools/.\n"
		unless exists $docs{'docs/config.md'};
	$docs{'docs/generic.md'} = "Nothing special: only lib.rs is mentioned.\n"
		unless exists $docs{'docs/generic.md'};
	for my $file (sort keys %docs) {
		write_text("$dir/$file", $docs{$file});
	}
	commit($dir, 'base');
	return $dir;
}

sub run_gate {
	my ($dir, @args) = @_;
	return sh($^X, $script, '--root', $dir, @args);
}

sub json_of {
	my ($out) = @_;
	my ($obj) = $out =~ /(\{.*\})/s;
	return eval { JSON::PP->new->decode($obj // '') } || {};
}

# --- a source change named by a doc fails without a doc update ---------------
subtest 'a changed source path named by a doc needs a naming doc updated' => sub {
	my $dir = fixture();
	write_text("$dir/src/cache.rs", "fn cache() {}\n");
	commit($dir, 'cache change');

	my ($rc, $out) = run_gate($dir, '--range', 'HEAD~1..HEAD');
	is($rc, 1, 'the gate refuses a source change with no doc update') or diag($out);
	like($out, qr{src/cache\.rs}, 'it names the changed source path');
	like($out, qr{docs/engine\.md}, 'and the doc that names it');
	like($out, qr{docs_gate_accepted\.json}, 'and the accepted-reason escape');

	my ($jrc, $jout) = run_gate($dir, '--range', 'HEAD~1..HEAD', '--json');
	is($jrc, 1, 'the JSON run also exits 1');
	my $j = json_of($jout);
	ok(!$j->{'ok'}, 'the JSON report is not ok');
	my @v = @{ $j->{'violations'} || [] };
	is(scalar @v, 1, 'one violation is reported');
	is($v[0]{'path'}, 'src/cache.rs', 'for the changed path');
	ok(grep({ $_ eq 'docs/engine.md' } @{ $v[0]{'docs'} || [] }), 'naming the doc');

	write_text("$dir/docs/engine.md", "The engine lives in src/cache.rs (updated).\n");
	commit($dir, 'engine doc update');
	my ($rc2, $out2) = run_gate($dir, '--range', 'HEAD~2..HEAD');
	is($rc2, 0, 'updating a naming doc in the same change passes') or diag($out2);
	like($out2, qr/docs_gate: pass/, 'and the pass is reported');
};

# --- the accepted-reason allowlist ------------------------------------------
subtest 'an accepted path reason excuses the doc update' => sub {
	my $dir = fixture();
	write_text("$dir/src/cache.rs", "fn cache() {}\n");
	commit($dir, 'cache change');

	my $allow = "$dir/allow.json";
	write_text($allow, JSON::PP->new->canonical->encode({
		'src/cache.rs' => 'cache internals; the owning doc is not changed by this slice',
	}) . "\n");
	my ($rc, $out) = run_gate($dir, '--range', 'HEAD~1..HEAD', '--allow', $allow);
	is($rc, 0, 'an accepted reason passes the gate') or diag($out);
	like($out, qr/1 accepted/, 'and reports the accepted path');

	my ($jrc, $jout) = run_gate($dir, '--range', 'HEAD~1..HEAD', '--allow', $allow, '--json');
	is($jrc, 0, 'the JSON report passes too');
	my $j = json_of($jout);
	is(($j->{'accepted'}[0]{'path'} // ''), 'src/cache.rs', 'with the accepted path');
	like(($j->{'accepted'}[0]{'reason'} // ''), qr/cache internals/, 'and its reason');

	my $bad = "$dir/bad.json";
	write_text($bad, "{\"src/cache.rs\": \"  \"}\n");
	my ($brc, $bout) = run_gate($dir, '--range', 'HEAD~1..HEAD', '--allow', $bad);
	is($brc, 2, 'an accepted entry with no reason is a configuration error');
	like($bout, qr/has no reason/, 'and says so');

	my ($mrc, $mout) = run_gate($dir, '--range', 'HEAD~1..HEAD', '--allow', "$dir/missing.json");
	is($mrc, 2, 'an explicit missing allowlist is an error');
	like($mout, qr/does not exist/, 'and says so');
};

# --- tightened keys ---------------------------------------------------------
subtest 'matching uses full path, distinctive suffix and CamelCase stem, not a generic basename' => sub {
	my $dir = fixture();

	# A generic basename mentioned in a doc must not make an unrelated lib.rs a
	# required doc update.
	write_text("$dir/a/src/lib.rs", "pub fn x() {}\n");
	commit($dir, 'generic lib.rs');
	my ($lrc, $lout) = run_gate($dir, '--range', 'HEAD~1..HEAD');
	is($lrc, 0, 'a generic basename alone does not trip the gate') or diag($lout);

	# A CamelCase stem finds the doc naming the class.
	write_text("$dir/app/src/main/java/com/jawnos/app/JawnNativeThing.java", "class X {}\n");
	commit($dir, 'camel class');
	my ($crc, $cout) = run_gate($dir, '--range', 'HEAD~1..HEAD');
	is($crc, 1, 'a CamelCase symbol stem still finds the owning doc') or diag($cout);
	like($cout, qr{docs/engine\.md}, 'and names the doc');

	# A distinctive basename (few docs mention it) catches a suffixed path.
	write_text("$dir/tools/config_loader.py", "print('x')\n");
	commit($dir, 'loader');
	my ($prc, $pout) = run_gate($dir, '--range', 'HEAD~1..HEAD');
	is($prc, 1, 'a distinctive basename catches the doc mention') or diag($pout);
	like($pout, qr{docs/config\.md}, 'and names that doc');

	# Generated paths and docs never require a doc update.
	write_text("$dir/VERSION", "2\n");
	write_text("$dir/docs/CHANGELOG.md", "- v2\n");
	commit($dir, 'generated');
	my ($grc, $gout) = run_gate($dir, '--range', 'HEAD~1..HEAD');
	is($grc, 0, 'VERSION and the changelog are not source changes') or diag($gout);
};

# --- staged, worktree and --rev ---------------------------------------------
subtest 'staged and worktree modes judge the uncommitted change' => sub {
	my $dir = fixture();
	write_text("$dir/src/cache.rs", "fn cache() {}\n");

	my ($wrc, $wout) = run_gate($dir, '--worktree');
	is($wrc, 1, '--worktree sees the new source file') or diag($wout);
	like($wout, qr{src/cache\.rs}, 'and names it');

	git($dir, 'add', '--', 'src/cache.rs');
	my ($src, $sout) = run_gate($dir, '--staged');
	is($src, 1, '--staged sees the staged source file') or diag($sout);

	write_text("$dir/docs/engine.md", "Updated: src/cache.rs.\n");
	git($dir, 'add', '--', 'docs/engine.md');
	my ($src2, $sout2) = run_gate($dir, '--staged');
	is($src2, 0, 'staging the naming doc passes') or diag($sout2);
};

subtest '--rev reads the docs from that revision, not the working tree' => sub {
	my $dir = fixture();
	write_text("$dir/src/cache.rs", "fn cache() {}\n");
	commit($dir, 'cache change');
	my (undef, $base) = git($dir, 'rev-parse', 'HEAD~1');
	my (undef, $head) = git($dir, 'rev-parse', 'HEAD');

	# The working tree's doc no longer mentions the path, but the committed doc does.
	write_text("$dir/docs/engine.md", "Nothing to see.\n");
	my ($rc, $out) = run_gate($dir, '--range', "$base..$head", '--rev', $head);
	is($rc, 1, '--rev judges the committed doc set') or diag($out);
	like($out, qr{docs/engine\.md}, 'and finds the doc at that revision');
	my ($wrc, $wout) = run_gate($dir, '--range', "$base..$head");
	is($wrc, 0, 'without --rev the working tree doc is used') or diag($wout);
};

subtest '--rev reads the accepted map from that revision, not the working tree' => sub {
	my $dir = fixture();
	write_text("$dir/src/cache.rs", "fn cache() {}\n");
	write_text("$dir/scripts/docs_gate_accepted.json", JSON::PP->new->canonical->encode({
		'src/cache.rs' => 'cache internals; the owning doc is not changed by this slice',
	}) . "\n");
	commit($dir, 'cache change with an accepted reason');
	my (undef, $base) = git($dir, 'rev-parse', 'HEAD~1');
	my (undef, $head) = git($dir, 'rev-parse', 'HEAD');

	# The working tree's accepted map lacks the reason (as the authority's
	# primary checkout does); the revision has it.
	unlink("$dir/scripts/docs_gate_accepted.json") or die "unlink: $!";
	my ($rc, $out) = run_gate($dir, '--range', "$base..$head", '--rev', $head);
	is($rc, 0, '--rev reads the accepted reason from that revision') or diag($out);
	like($out, qr/1 accepted/, 'and counts it as accepted');

	my ($wrc2, $wout2) = run_gate($dir, '--range', "$base..$head");
	is($wrc2, 1, 'without --rev the working-tree map is used') or diag($wout2);
	like($wout2, qr{src/cache\.rs}, 'so the path still needs a doc update');

	# An explicit --allow still wins over the revision's map.
	my $empty = "$dir/empty.json";
	write_text($empty, "{}\n");
	my ($erc, $eout) = run_gate($dir, '--range', "$base..$head", '--rev', $head, '--allow', $empty);
	is($erc, 1, 'an explicit --allow wins over the revision map') or diag($eout);
	like($eout, qr{src/cache\.rs}, 'so the path is judged against the explicit map');
};

# --- the real allowlist file ------------------------------------------------
subtest 'the shipped allowlist is a JSON object of non-empty reasons' => sub {
	ok(-f $real_allow, 'scripts/docs_gate_accepted.json exists');
	open my $fh, '<', $real_allow or die $!;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP::decode_json($raw // '') };
	is(ref $data, 'HASH', 'it is a JSON object');
	for my $path (sort keys %{ $data || {} }) {
		like($data->{$path}, qr/\S/, "accepted entry $path has a reason");
	}
};

done_testing();
