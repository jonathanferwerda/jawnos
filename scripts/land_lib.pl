#!/usr/bin/perl

# The landing queue's shared pieces: where the repo is, where the queue lives,
# how a ticket is written and read, and which files are hot.
#
# This is a library, not a command: land_enqueue.pl, land_status.pl and
# land_coordinator.pl require it. The queue sits in the git common dir, so every
# worktree of this checkout sees the same tickets and a landing that cannot
# finish leaves the work reachable from origin.
#
# A ticket is one committed branch waiting to land:
#
#   { id, branch, sha, base, worktree, box, agent, reason, submitted_at,
#     state, attempts, not_before, pid, started_at, finished_at, result, jobs,
#     task, priority, fixes_tests, blocker_fingerprint }
#
# `task` is the optional timing record: the caller's scope original time and
# survey totals, the worktree claim snapshot at enqueue, an optional model
# speed block (output tokens per second), and the landing times mark_landed
# fills in before releasing the claim. The ticket, .shots/LANDED.json and the
# landed event in land.jsonl carry it as background for later tuning.
#
# `jobs` names the claim-board job ids (scripts/agent_jobs.pl) the branch's
# commits marked with a `Jawn-Job:` trailer: the coordinator completes them when
# the ticket lands. A partial branch names none and completes none.
#
# `priority` is the enqueue triage declaration (normal | urgent | blocker,
# land_enqueue.pl --priority), `fixes_tests` the failing tests a blocker
# ticket claims to fix (--fixes-test), and `blocker_fingerprint` the stamp
# the coordinator writes when it auto-detects a queued trunk-blocker fix.
# The refusal ledger behind them is triage.json in the queue dir (below).
#
# state: queued -> running -> landed | refused | blocked | superseded
# queued and running are live; the rest are terminal and never retried.

package LandQueue;

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use Fcntl qw(:flock);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use IO::Handle ();
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Sys::Hostname qw(hostname);
use Time::HiRes ();

# All callers run from the repo root and tests require this file by absolute
# path, so dirname(__FILE__) is the reliable way to find the shared budget.
require (dirname(__FILE__) . '/test_budget.pl');

# The files nearly every task edits. One branch touching these can join a wave;
# a second one waits, because integrating two of them is where the conflicts are.
my @HOT = qw(
	lib/JawnOS/Manager/Index.pm
	lib/JawnOS/Manager/Declarations.pm
	lib/JawnOS/Domain/Loader.pm
	perl/language.pl
);
my @HOT_PREFIX = qw(
	lib/JawnOS/Routes/
	perl/help/topics_
);

# Files the landing train owns. VERSION is bumped at the tip, the changelog is
# written there, and the agent index and baked protocols are regenerated there.
# A branch's hunk in any of them is never the answer: a conflict on only these
# is resolved in the trunk's favour and the train writes them again.
our @GENERATED = qw(
	VERSION
	docs/CHANGELOG.md
	qa/coding_night/agent-index.md
	docs/coding_agent_protocols.md
);

sub is_generated_path {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	return 1 if grep { $path eq $_ } @GENERATED;
	return 0;
}

# Prose and documentation paths. Many branches append to the same doc tail,
# so conflicts confined to these are resolved by keeping both sides instead of
# blocking the landing; code conflicts still need a human.
sub is_doc_path {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	return 1 if $path =~ m{^docs/} || $path =~ m{^\.agents/};
	return 1 if $path eq 'AGENTS.md' || $path eq 'LICENSE' || $path =~ m{\.md$};
	return 0;
}

# A landing needs a restart only when it changes code a running process cannot
# reload. JS, CSS and .ep templates are read from disk per request (the bundle
# rebuilds from their mtimes, the template loader checks mtimes), so an
# asset-only landing is marked for the running workers instead. Everything
# unknown is treated as server code: a new kind of file has to opt in, not out.
sub path_needs_restart {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	return 1 if $path eq 'jawn' || $path eq 'config.json';
	return 1 if $path =~ m{^(?:lib|perl|database)/};
	return 0 if $path =~ m{^(?:public|templates|docs|qa|t|releases|jt|jw|jp|scripts|desktop)/};
	return 0 if $path eq 'VERSION' || $path eq 'LICENSE' || $path =~ /\.md$/;
	return 1;
}

sub is_runtime_asset_path {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	return 1 if $path =~ m{^(?:public|templates)/};
	return 0;
}

# (needs_restart, has_runtime_asset) for the paths a landing touched.
sub landing_restart_plan {
	my ($paths) = @_;
	my ($restart, $runtime) = (0, 0);
	for my $p ( @{ $paths || [] } ) {
		$restart = 1 if path_needs_restart($p);
		$runtime = 1 if is_runtime_asset_path($p);
	}
	return ($restart, $runtime);
}

# The marker a running worker stats. An asset-only landing touches it after the
# primary checkout is fast-forwarded; the workers re-hash the asset half of the
# code revision and push it on the next beat. The path is overridable so a test
# never writes into the real house.
sub asset_revision_marker_path {
	return $ENV{'JAWNOS_ASSET_REVISION_FILE'}
		if defined $ENV{'JAWNOS_ASSET_REVISION_FILE'} && length $ENV{'JAWNOS_ASSET_REVISION_FILE'};
	return ($ENV{'HOME'} || '.') . '/.president/asset-revision';
}

sub touch_asset_revision {
	my $path = asset_revision_marker_path();
	my $dir = dirname($path);
	eval { make_path($dir) } if length $dir && !-d $dir;
	open(my $fh, '>', $path) or return 0;
	print {$fh} time . "\n";
	close $fh;
	return 1;
}

sub json { return JSON::PP->new->canonical }

# Git exports GIT_DIR and friends into hooks and pre-commit children. A helper
# that answers `git -C <fixture>` must not inherit them, or it acts on the live
# checkout instead of the one it was pointed at.
sub run_cmd_split {
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, @cmd);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

sub run_cmd {
	my ($code, $stdout, $stderr) = run_cmd_split(@_);
	$stdout =~ s/\s+$//;
	$stderr =~ s/\s+$//;
	my $all = $stdout;
	$all .= (length $all ? "\n" : '') . $stderr if length $stderr;
	return ($code, $all);
}

sub run_in_split {
	my ($dir, @cmd) = @_;
	my $old = getcwd();
	chdir $dir or return (127, '', "cannot enter $dir: $!");
	my @out = run_cmd_split(@cmd);
	chdir $old;
	return @out;
}

sub run_in {
	my ($dir, @cmd) = @_;
	my ($code, $stdout, $stderr) = run_in_split($dir, @cmd);
	$stdout =~ s/\s+$//;
	$stderr =~ s/\s+$//;
	my $all = $stdout;
	$all .= (length $all ? "\n" : '') . $stderr if length $stderr;
	return ($code, $all);
}

# Resolve one conflicted doc file in a working tree by union-merging its
# stage-1 base, stage-2 ours and stage-3 theirs blobs (`git merge-file
# --union`) and staging the result. Returns (ok, message); a result that still
# contains conflict markers is refused.
# Split a doc into normalized non-trivial prose blocks for duplicate detection.
sub doc_union_blocks {
	my ($text) = @_;
	$text = '' unless defined $text;
	my @blocks;
	for my $b (split /\n{2,}/, $text) {
		$b =~ s/^\s+|\s+$//g;
		$b =~ s/\s+/ /g;
		next if length($b) < 24;
		next unless $b =~ /[A-Za-z]/;
		next if $b =~ /^[|=~#\-\s\d.:]+$/;
		push @blocks, $b;
	}
	return @blocks;
}

# Prose blocks the union driver repeated (shared context emitted from both
# sides, or both competing rewrites of the same region).
sub doc_union_duplicates {
	my ($merged) = @_;
	my (%count, @order);
	for my $b (doc_union_blocks($merged)) {
		push @order, $b unless $count{$b};
		$count{$b}++;
	}
	my @dups;
	for my $b (@order) {
		next unless $count{$b} > 1;
		my $preview = substr($b, 0, 80);
		push @dups, $preview unless grep { $_ eq $preview } @dups;
	}
	return @dups;
}

# The safe shared-notes union: both sides are the base plus independent tail
# additions (the base is a prefix of each side). In-place paragraph rewrites are
# not tail appends and overlap in the merge.
sub doc_union_is_tail_append {
	my ($base, $ours, $theirs) = @_;
	return 0 unless defined $base && length $base;
	for my $side ($ours, $theirs) {
		return 0 unless defined $side && length $side;
		my $b = $base;
		my $s = $side;
		$b =~ s/\s+\z//;
		$s =~ s/\s+\z//;
		return 0 unless index($s, $b) == 0;
		return 0 unless length($s) > length($b);
	}
	return 1;
}

sub resolve_doc_union {
	my ($dir, $path) = @_;
	return (0, 'no path') unless defined $path && length $path;
	my $root = abs_path($dir) || $dir;
	my %blob;
	for my $stage (1, 2, 3) {
		my ($rc, $out, $err) = run_in_split($root, 'git', 'show', ":$stage:$path");
		return (0, "cannot read stage $stage of $path: $err") if $rc != 0;
		$blob{$stage} = $out;
	}
	my $tmp = "$root/.git-union-$$";
	mkdir $tmp or return (0, "cannot create $tmp: $!");
	my ($cur, $base, $other) = ("$tmp/ours", "$tmp/base", "$tmp/theirs");
	for my $pair ([$cur, $blob{2}], [$base, $blob{1}], [$other, $blob{3}]) {
		open(my $fh, '>', $pair->[0])
			or return (0, "cannot write $pair->[0]: $!");
		binmode $fh;
		print {$fh} $pair->[1];
		close $fh;
	}
	my ($mrc, $mout) = run_cmd('git', 'merge-file', '--union', $cur, $base, $other);
	open(my $in, '<', $cur) or return (0, "cannot read merged $path: $!");
	binmode $in;
	local $/;
	my $merged = <$in> // '';
	close $in;
	unlink $cur, $base, $other;
	rmdir $tmp;
	if ($mrc != 0 && length $mout && $mout =~ /error/i) {
		return (0, "git merge-file --union failed for $path: $mout");
	}
	return (0, "union merge left conflict markers in $path")
		if $merged =~ /^<<<<<<< /m;
	my $dest = "$root/$path";
	my ($parent) = $dest =~ m{^(.*)/[^/]+$};
	if (defined $parent && length $parent && !-d $parent) {
		make_path($parent);
	}
	open(my $out, '>', $dest) or return (0, "cannot write $dest: $!");
	binmode $out;
	print {$out} $merged;
	close $out;
	my ($arc, $aout) = run_in($root, 'git', 'add', '--', $path);
	return (0, "cannot stage merged $path: $aout") if $arc != 0;
	my @dups = doc_union_duplicates($merged);
	my $append_only = doc_union_is_tail_append($blob{1}, $blob{2}, $blob{3});
	my $overlap = (@dups || !$append_only) ? 1 : 0;
	if ($overlap) {
		my $snippets = join(' | ', @dups[0 .. 2]);
		my $detail = @dups ? "duplicated blocks: $snippets" : 'both competing prose versions were kept';
		my $report = "overlapping doc edits union-merged in $path (merge conflicts=$mrc; $detail); review the merged paragraph and split or tidy duplicated prose";
		print STDOUT "DOC-UNION-OVERLAP $report\n";
		return (1, "union; DOC-UNION-OVERLAP $report", {
			overlap => 1, conflicts => $mrc, duplicates => \@dups,
			append_only => $append_only, report => $report,
		});
	}
	return (1, 'union');
}

sub repo {
	my ($rc, $root) = run_cmd('git', 'rev-parse', '--show-toplevel');
	die "not inside a git worktree\n$root\n" if $rc != 0 || !length $root;
	my ($crc, $common) = run_cmd('git', 'rev-parse', '--path-format=absolute', '--git-common-dir');
	if ($crc != 0 || $common !~ m{^/}) {
		($crc, $common) = run_cmd('git', 'rev-parse', '--git-common-dir');
		$common = abs_path($common) if $crc == 0 && $common !~ m{^/};
	}
	die "cannot find the git common dir\n" if $crc != 0 || !defined $common || !length $common;
	$root = abs_path($root);
	return ($root, $common);
}

sub queue_dir {
	my ($common) = @_;
	my $dir = "$common/land-queue";
	make_path($dir) unless -d $dir;
	return $dir;
}

# The claim board's dir sits beside the queue (scripts/agent_claim.pl owns the
# format). A landed ticket releases the claim of its local worktree, so the
# board does not show a finished task as still working until the TTL; a remote
# ticket carries no worktree path and is left to the worker's own release.
# A landed ticket's worktree is stamped under .shots/ (gitignored, so the tree
# stays clean for the sweep) with the version it landed as and the moment. The
# sweep reads it as proof the task is finished, instead of guessing from a
# rebased commit's subject, and it ages a worktree from the landing rather than
# from a directory mtime the agent may have moved earlier.
sub landed_marker_path {
	my ($worktree) = @_;
	return unless defined $worktree && length $worktree;
	return "$worktree/.shots/LANDED.json";
}

sub write_landed_marker {
	my ($worktree, %a) = @_;
	my $path = landed_marker_path($worktree);
	return unless defined $path && -d $worktree;
	my $dir = dirname($path);
	make_path($dir) unless -d $dir;
	my $at = int($a{'landed_at'} // time);
	my %m = (
		version    => $a{'version'},
		subject    => $a{'subject'},
		sha        => $a{'sha'},
		landed_sha => $a{'landed_sha'},
		trunk      => $a{'trunk'},
		landed_at  => $at,
	);
	$m{'task'} = $a{'task'} if ref $a{'task'} eq 'HASH' && %{ $a{'task'} };
	open(my $fh, '>', $path) or return;
	print $fh json()->encode(\%m), "\n";
	close $fh or return;
	return $at;
}

sub read_landed_marker {
	my ($worktree) = @_;
	my $path = landed_marker_path($worktree);
	return unless defined $path && -f $path;
	open(my $fh, '<', $path) or return;
	local $/;
	my $j = eval { json()->decode(<$fh> // '') };
	close $fh;
	return ref $j eq 'HASH' ? $j : undef;
}

# The claim lease's landing phase: a queued ticket's worktree claim moves to the
# slow landing lease (default 3600s) and is pulsed whenever the wave touches
# the ticket, so a landing blocked behind a long suite queue does not go stale
# while the agent waits, yet a crash during the wait still expires. Loads the
# pure ClaimPulse module beside this library (no house boot).
sub claim_pulse_module {
	return 1 if defined &subs::claim_pulse_touch;
	my $mod = dirname(__FILE__) . '/../lib/JawnOS/Domain/ClaimPulse.pm';
	return eval { require $mod; 1 } ? 1 : 0;
}

sub claim_worktree_pulse {
	my ($common, $worktree, %a) = @_;
	return 0 unless defined $common && length $common
		&& defined $worktree && length $worktree;
	return 0 unless claim_pulse_module();
	my %q = (worktree => $worktree);
	$q{'phase'} = $a{'phase'} if defined $a{'phase'} && length $a{'phase'};
	$q{'ticket'} = $a{'ticket'} if defined $a{'ticket'} && length $a{'ticket'};
	$q{'tool'} = $a{'tool'} if defined $a{'tool'} && length $a{'tool'};
	$q{'next'} = $a{'next'} if defined $a{'next'} && length $a{'next'};
	my $r = eval { subs::claim_pulse_touch($common, %q) };
	return ref $r eq 'HASH' && $r->{'ok'} ? 1 : 0;
}

sub claim_sweep_stale {
	my ($common, %a) = @_;
	return () unless defined $common && length $common;
	return () unless claim_pulse_module();
	my @r = eval { subs::claim_pulse_sweep($common, %a) };
	return @r;
}

# An emergency note on the claim board reaches every other running agent (MCP
# or Coding) on its next tool result; the lander uses it to say a landing was
# refused and why, so agents know a fix is needed before they land. The helper
# owns the message store and its lock, and a missing helper or failed write is
# a no-op so a refused landing is never turned into an error by the notice.
sub broadcast_emergency {
	my ($root, $from, $text) = @_;
	return 0 unless defined $root && length $root
		&& defined $text && length $text;
	my $helper = dirname(__FILE__) . '/agent_claim.pl';
	return 0 unless -f $helper;
	my ($rc) = run_in($root, $^X, $helper, 'message',
		'--priority', 'emergency',
		'--agent', (defined $from && length $from ? $from : 'land_coordinator'),
		'--text', $text);
	return $rc == 0 ? 1 : 0;
}

# A worktree path normalized the way the claim board matches it (scripts/agent_claim.pl
# stores the worktree path from whichever checkout ran the claim).
sub _norm_worktree_path {
	my ($p) = @_;
	$p = defined $p ? "$p" : '';
	$p =~ s/^\s+|\s+$//g;
	$p =~ s{^\./}{};
	$p =~ s{/+$}{};
	$p =~ s{/+}{/}g;
	return $p;
}

# One worktree's claim JSON from the claim board, without releasing it. The
# ticket's task record snapshots the claim's id, start time, paths and pulse
# count at enqueue so the timing survives the claim release at landing.
sub worktree_claim {
	my ($common, $worktree) = @_;
	return undef unless defined $common && length $common
		&& defined $worktree && length $worktree;
	my $dir = "$common/agent-claims";
	return undef unless -d $dir;
	my $want = _norm_worktree_path($worktree);
	opendir(my $dh, $dir) or return undef;
	my $found;
	for my $name (sort readdir $dh) {
		next unless $name =~ /^\d+\.json$/;
		open(my $fh, '<', "$dir/$name") or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		my $c = eval { json()->decode($text // '') };
		next unless ref $c eq 'HASH';
		next unless _norm_worktree_path($c->{'worktree'} // '') eq $want;
		$found = $c;
		last;
	}
	closedir $dh;
	return $found;
}

# The claim fields a task record keeps: the claim id, when the task was claimed,
# its task slug and paths, the pulse count and the last activity. Goal text is
# deliberately left on the claim board, not copied into the landing queue.
sub task_claim_snapshot {
	my ($c) = @_;
	return {} unless ref $c eq 'HASH';
	my %t;
	$t{'claim_id'} = "$c->{'id'}" if defined $c->{'id'} && length "$c->{'id'}";
	$t{'claim_started'} = int($c->{'started'})
		if defined $c->{'started'} && !ref $c->{'started'} && "$c->{'started'}" =~ /^\d+$/;
	$t{'claim_task'} = "$c->{'task'}"
		if defined $c->{'task'} && !ref $c->{'task'} && "$c->{'task'}" =~ /^[A-Za-z0-9._-]{1,100}$/;
	if (ref $c->{'paths'} eq 'ARRAY' && @{ $c->{'paths'} }) {
		my @paths = grep { defined $_ && !ref $_ && length "$_" } @{ $c->{'paths'} };
		$t{'claim_paths'} = [ @paths[ 0 .. ($#paths > 39 ? 39 : $#paths) ] ] if @paths;
	}
	$t{'claim_pulse_count'} = int($c->{'pulse_count'})
		if defined $c->{'pulse_count'} && !ref $c->{'pulse_count'} && "$c->{'pulse_count'}" =~ /^\d+$/;
	my $last = defined $c->{'pulse'} ? $c->{'pulse'} : $c->{'updated'};
	$t{'claim_last_pulse'} = int($last)
		if defined $last && !ref $last && "$last" =~ /^\d+$/;
	$t{'claim_phase'} = "$c->{'phase'}"
		if defined $c->{'phase'} && !ref $c->{'phase'} && "$c->{'phase'}" =~ /^(?:working|landing|blocked|review)$/;
	return \%t;
}

# A task's model-speed record: provider and model, token counts and output
# tokens per second against the model's own generation time (the same ratio
# the Coding panel shows). Missing values are omitted; a zero or impossible
# model_ms leaves tokens_per_second out rather than dividing by zero.
sub task_speed_record {
	my (%a) = @_;
	my %s;
	for my $k (qw(model provider)) {
		my $v = $a{$k};
		next unless defined $v && !ref $v && length "$v";
		$v = "$v";
		$v =~ s/[\x00-\x1f]+/ /g;
		$v = substr($v, 0, 120) if length($v) > 120;
		$s{$k} = $v if length $v;
	}
	for my $k (qw(tokens_in tokens_out tokens_cached)) {
		my $v = $a{$k};
		$s{$k} = int($v) if defined $v && !ref $v && "$v" =~ /^\d+$/;
	}
	my $ms = $a{'model_ms'};
	if (defined $ms && !ref $ms && "$ms" =~ /^\d+$/ && $ms > 0) {
		$s{'model_ms'} = int($ms);
		my $out = $s{'tokens_out'} // 0;
		$s{'tokens_per_second'} = int(($out / ($s{'model_ms'} / 1000)) * 10 + 0.5) / 10
			if $out > 0;
	}
	return \%s;
}

sub release_worktree_claim {
	my ($common, $worktree) = @_;
	return () unless defined $common && length $common
		&& defined $worktree && length $worktree;
	my $dir = "$common/agent-claims";
	return () unless -d $dir;
	my $want = _norm_worktree_path($worktree);
	my @released;
	open(my $lock, '>>', "$dir/.lock") or return ();
	flock($lock, LOCK_EX);
	opendir(my $dh, $dir) or do { close $lock; return () };
	for my $name (sort readdir $dh) {
		next unless $name =~ /^(\d+)\.json$/;
		my $id = $1;
		my $path = "$dir/$name";
		open(my $fh, '<', $path) or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		my $c = eval { json()->decode($text // '') };
		next unless ref $c eq 'HASH';
		next unless _norm_worktree_path($c->{'worktree'} // '') eq $want;
		unlink $path or next;
		push @released, (defined $c->{'id'} && length $c->{'id'} ? $c->{'id'} : $id);
	}
	closedir $dh;
	close $lock;
	return @released;
}

# --- claim-board jobs named by a commit -------------------------------------
# An agent marks the job a commit completes with a `Jawn-Job: 00000042`
# trailer (the eight-digit id of scripts/agent_jobs.pl). A partial commit
# leaves the trailer off and names nothing, so landing completes only what a
# commit actually claimed. The trailer block is read first; a marker written
# inline at the end of the subject or a collapsed one-line message (the common
# agent shape) is read too, while a job id mentioned in prose without the
# Jawn-Job label is never a mark.
sub parse_job_ids {
	my (@raw) = @_;
	my (@ids, %seen);
	for my $chunk (@raw) {
		next unless defined $chunk && length $chunk;
		for my $part (split /[\s,\x00\x1e]+/, $chunk) {
			next unless $part =~ /^\d+$/;
			my $id = sprintf('%08d', $part);
			next if $seen{$id}++;
			push @ids, $id;
		}
	}
	return @ids;
}

# Trailing `Jawn-Job: N` markers on the subject or last line of a commit
# message, including the parenthesised `(Jawn-Job: N)` form. Only a marker at
# the end of the line counts, so a mid-sentence example in prose is ignored.
sub commit_inline_job_ids {
	my ($message) = @_;
	return () unless defined $message && length $message;
	my @lines = grep { /\S/ } split /\n/, $message;
	return () unless @lines;
	my (@ids, %seen);
	for my $line ($lines[0], $lines[-1]) {
		next unless defined $line && $line =~ /Jawn-Job:/i;
		next unless $line =~ /(?:^|[\s(])Jawn-Job:\s*\d+\s*\)?\s*$/i;
		for my $one ($line =~ /Jawn-Job:\s*(\d+)/gi) {
			next if $seen{$one}++;
			push @ids, $one;
		}
	}
	return @ids;
}

# The job ids the branch's own commits name (base..sha, never the trunk's).
sub commit_jobs {
	my ($root, $base, $sha) = @_;
	return () unless defined $root && length $root
		&& defined $sha && length $sha;
	my $range = (defined $base && length $base) ? "$base..$sha" : $sha;
	my ($rc, $out) = run_cmd('git', '-C', $root, 'log',
		'--format=%x1e%(trailers:key=Jawn-Job,valueonly,unfold,separator=%x00)%x1f%B', $range);
	return () if $rc != 0;
	my @ids;
	for my $rec (split /\x1e/, $out) {
		next unless defined $rec && length $rec;
		my ($trailers, $message) = split /\x1f/, $rec, 2;
		push @ids, parse_job_ids($trailers);
		push @ids, commit_inline_job_ids($message);
	}
	return parse_job_ids(@ids);
}

# Mark each named job done through the board's own writer, so the free-text
# checks and auto-close rules of agent_jobs.pl complete stay in one place. A
# landing never fails on a job: a job deleted or not found is reported back
# with ok false and the ticket still lands.
sub complete_jobs {
	my ($root, $jobs, %a) = @_;
	my @ids = parse_job_ids(@{ $jobs || [] });
	return [] unless @ids;
	my $script = (defined $a{'script'} && length $a{'script'}) ? $a{'script'}
		: (defined $root && length $root ? "$root/scripts/agent_jobs.pl" : '');
	return [ map { { id => $_, ok => 0, message => "no scripts/agent_jobs.pl in $root" } } @ids ]
		unless length $script && -f $script;
	my $agent = (defined $a{'agent'} && length $a{'agent'}) ? $a{'agent'} : 'land';
	my @results;
	for my $id (@ids) {
		my ($rc, $out) = run_in($root, $^X, $script, 'complete',
			'--id', $id, '--agent', $agent, '--json');
		my $j = eval { json()->decode($out) };
		if ($rc == 0 && ref $j eq 'HASH' && $j->{'ok'}) {
			push @results, { id => $id, ok => 1,
				(($j->{'already_done'} ? 1 : 0) ? (already_done => 1) : ()) };
		}
		else {
			my $why = (ref $j eq 'HASH' && defined $j->{'message'} && length $j->{'message'})
				? $j->{'message'} : $out;
			$why =~ s/\s+/ /g;
			$why = substr($why, 0, 300);
			push @results, { id => $id, ok => 0, message => $why };
		}
	}
	return \@results;
}

sub metrics_path {
	my ($dir) = @_;
	return "$dir/land.jsonl";
}

# The coordinator pushes the exact tree its suite just passed, so the pushed tip
# is a tested whole. The promoter reads this record and fast-forwards main to it
# without running the suite again; a tip that does not match (a hand push, a
# ticket landed by an older coordinator) still gets the full gate.
#
# `tested.json` is one slot: every wave overwrites it, which is fine for the
# working->main step while working and main are the only two branches. A middle
# candidate branch (testing) needs its own record, or the next wave erases the
# proof the release step would trust. The branch form is a second file named for
# the destination branch; a caller that asks for it reads that file first and
# falls back to the one slot when the branch has no record yet.
sub tested_path {
	my ($dir) = @_;
	return "$dir/tested.json";
}

# A branch name made safe for a filename. Branch names here are simple, but a
# slash or a dot must never turn the record into a path outside the queue dir.
sub tested_branch_path {
	my ($dir, $branch) = @_;
	return undef unless defined $branch && length $branch;
	my $key = $branch;
	$key =~ s/[^A-Za-z0-9_.-]+/_/g;
	$key =~ s/^[._]+//;
	return undef unless length $key;
	return "$dir/tested-$key.json";
}

sub tested_read {
	my ($dir, $branch) = @_;
	my $path = tested_path($dir);
	if (defined $branch && length $branch) {
		my $bpath = tested_branch_path($dir, $branch);
		$path = $bpath if defined $bpath && -e $bpath;
	}
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	my $r = eval { json()->decode($text) };
	return ref $r eq 'HASH' ? $r : undef;
}

sub tested_write {
	my ($dir, $sha, %a) = @_;
	return 0 unless defined $sha && $sha =~ /^[0-9a-f]{7,64}$/;
	my $branch = delete $a{'branch'};
	my $ok = _tested_write_file(tested_path($dir), $sha, %a);
	if (defined $branch && length $branch) {
		my $bpath = tested_branch_path($dir, $branch);
		$ok = _tested_write_file($bpath, $sha, %a) && $ok if defined $bpath;
	}
	return $ok;
}

sub _tested_write_file {
	my ($path, $sha, %a) = @_;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>', $tmp) or return 0;
	print $fh json()->encode({ sha => $sha, at => time, %a });
	close $fh;
	return rename($tmp, $path) ? 1 : 0;
}

sub ticket_path {
	my ($dir, $id) = @_;
	return "$dir/$id.json";
}

sub next_id {
	my ($dir) = @_;
	my $path = "$dir/.seq";
	open(my $fh, '+>>', $path) or die "cannot open $path: $!\n";
	flock($fh, LOCK_EX);
	seek($fh, 0, 0);
	my $n = <$fh> // '0';
	$n = 0 unless defined $n && $n =~ /^\d+/;
	$n++;
	seek($fh, 0, 0);
	truncate($fh, 0);
	print $fh "$n\n";
	$fh->flush;
	flock($fh, LOCK_UN);
	close $fh;
	return sprintf('%08d', $n);
}

sub read_ticket {
	my ($path) = @_;
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	my $t = eval { json()->decode($text) };
	return ref $t eq 'HASH' ? $t : undef;
}

# --- ticket summary index ---------------------------------------------------
# Listing or polling the queue used to JSON-decode every ticket file in the
# directory: the real queue holds thousands of tickets, so a `land_status
# --branch` poll spent seconds of CPU and `--refused` rescanned the queue once
# per printed ticket. The index beside the queue directory keeps one line per
# ticket with only the scalar fields a lookup needs (id, state, submitted_at,
# branch, started_at, finished_at) plus the ticket file's mtime and size. Readers trust the
# index while the queue directory's mtime matches, re-stat the entries they
# use, and reconcile (statting every ticket, re-reading only the changed ones)
# when the directory moved; every write_ticket keeps it current. Directory
# mtimes are compared at Time::HiRes resolution so two writes in the same
# second are distinct.

sub ticket_index_path {
	my ($dir) = @_;
	return "$dir.index";
}

sub _idx_escape {
	my ($s) = @_;
	$s = '' unless defined $s && !ref $s;
	$s =~ s/\\/\\\\/g;
	$s =~ s/\t/\\t/g;
	$s =~ s/\n/\\n/g;
	$s =~ s/\r/\\r/g;
	return $s;
}

sub _idx_unescape {
	my ($s) = @_;
	$s = '' unless defined $s;
	return $s if index($s, '\\') < 0;
	$s =~ s/\\([\\tnr])/$1 eq 't' ? "\t" : $1 eq 'n' ? "\n" : $1 eq 'r' ? "\r" : '\\'/ge;
	return $s;
}

sub _idx_dir_mtime {
	my ($dir) = @_;
	my @st = Time::HiRes::stat($dir);
	return @st ? sprintf('%.6f', $st[9]) : '0';
}

sub _idx_ticket_stat {
	my ($path) = @_;
	my @st = Time::HiRes::stat($path);
	return () unless @st;
	return (sprintf('%.6f', $st[9]), $st[7]);    # mtime, size
}

sub _idx_row_from_fields {
	my ($id, $state, $submitted_at, $branch, $mtime, $size, $started_at, $finished_at) = @_;
	return {
		id           => defined $id && length $id ? "$id" : '',
		state        => defined $state && length $state ? "$state" : 'queued',
		submitted_at => (defined $submitted_at && "$submitted_at" =~ /^\d+(?:\.\d+)?$/) ? 0 + $submitted_at : 0,
		branch       => defined $branch ? "$branch" : '',
		mtime        => defined $mtime ? "$mtime" : '0',
		size         => defined $size ? int($size) : -1,
		started_at   => (defined $started_at && "$started_at" =~ /^\d+(?:\.\d+)?$/) ? 0 + $started_at : 0,
		finished_at  => (defined $finished_at && "$finished_at" =~ /^\d+(?:\.\d+)?$/) ? 0 + $finished_at : 0,
	};
}

sub _idx_row_from_ticket {
	my ($t, $mtime, $size) = @_;
	return _idx_row_from_fields(
		$t->{'id'}, $t->{'state'} // 'queued', $t->{'submitted_at'},
		$t->{'branch'} // '', $mtime, $size,
		$t->{'started_at'}, $t->{'finished_at'},
	);
}

# Top-level scalar fields of one ticket JSON without decoding its nested
# result/excerpt/task objects (a refusal can carry a whole suite log). Only the
# keys a queue lookup needs are kept, and their JSON string values are
# unescaped.
sub _ticket_raw_summary {
	my ($raw) = @_;
	my %o;
	return %o unless defined $raw && length $raw;
	my %want = map { $_ => 1 } qw(id state submitted_at branch started_at finished_at);
	my $len = length $raw;
	my $i = index($raw, '{');
	return %o if $i < 0;
	$i++;
	while ($i < $len) {
		$i++ while $i < $len && substr($raw, $i, 1) =~ /[\s,]/;
		last if $i >= $len || substr($raw, $i, 1) ne '"';
		my $kstart = $i + 1;
		my $j = $kstart;
		while ($j < $len) {
			my $c = substr($raw, $j, 1);
			if ($c eq '\\') { $j += 2; next }
			last if $c eq '"';
			$j++;
		}
		last if $j >= $len;
		my $key = substr($raw, $kstart, $j - $kstart);
		$i = $j + 1;
		$i++ while $i < $len && substr($raw, $i, 1) =~ /[\s:]/;
		last if $i >= $len;
		my $ch = substr($raw, $i, 1);
		if ($ch eq '"') {
			my $s = $i + 1;
			my $e = $s;
			while ($e < $len) {
				my $c = substr($raw, $e, 1);
				if ($c eq '\\') { $e += 2; next }
				last if $c eq '"';
				$e++;
			}
			last if $e >= $len;
			if ($want{$key}) {
				my $lit = substr($raw, $s, $e - $s);
				if ($key eq 'branch') {
					my $val = eval { json()->decode('"' . $lit . '"') };
					$o{$key} = defined $val ? "$val" : $lit;
				}
				else {
					$o{$key} = $lit;
				}
			}
			$i = $e + 1;
		}
		elsif ($ch eq '{' || $ch eq '[') {
			my $open = $ch;
			my $close = $ch eq '{' ? '}' : ']';
			my $depth = 0;
			my $in = 0;
			my $j = $i;
			while ($j < $len) {
				my $c = substr($raw, $j, 1);
				if ($in) {
					if ($c eq '\\') { $j += 2; next }
					$in = 0 if $c eq '"';
				}
				else {
					if ($c eq '"') { $in = 1 }
					elsif ($c eq $open) { $depth++ }
					elsif ($c eq $close) { $depth--; last if $depth == 0 }
				}
				$j++;
			}
			$i = $j + 1;
		}
		else {
			my $e = $i;
			$e++ while $e < $len && substr($raw, $e, 1) =~ /[^,}\s]/;
			$o{$key} = substr($raw, $i, $e - $i) if $want{$key};
			$i = $e;
		}
	}
	return %o;
}

sub _idx_parse {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my @lines = split /\n/, $text;
	my $head = shift @lines;
	my ($tag, $ver, $mtime) = split /\t/, ($head // '');
	return undef unless ($tag // '') eq 'landq' && ($ver // '') eq '2';
	my %rows;
	for my $line (@lines) {
		next unless length $line;
		my @f = split /\t/, $line, -1;
		next unless @f >= 6;
		my $id = $f[0];
		next unless length $id && $id =~ /^\d+$/;
		$rows{$id} = _idx_row_from_fields(
			$id, $f[1], $f[2], _idx_unescape($f[3]), $f[4], $f[5],
			$f[6], $f[7],
		);
	}
	return { mtime => ($mtime // '0'), rows => \%rows };
}

sub _index_read {
	my ($dir) = @_;
	my $path = ticket_index_path($dir);
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	return _idx_parse($text);
}

sub _index_write {
	my ($dir, $idx) = @_;
	my $path = ticket_index_path($dir);
	my $rows = $idx->{'rows'} || {};
	my @ids = sort keys %$rows;
	my @out = ("landq\t2\t" . ($idx->{'mtime'} // '0') . "\t" . scalar(@ids));
	for my $id (@ids) {
		my $r = $rows->{$id};
		push @out, join("\t",
			$id, $r->{'state'}, ($r->{'submitted_at'} // 0),
			_idx_escape($r->{'branch'}),
			($r->{'mtime'} // '0'), ($r->{'size'} // -1),
			($r->{'started_at'} // 0), ($r->{'finished_at'} // 0));
	}
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>:raw', $tmp) or return 0;
	print $fh join("\n", @out), "\n";
	close $fh;
	return rename($tmp, $path) ? 1 : 0;
}

sub _index_lock {
	my ($dir) = @_;
	my $lock = ticket_index_path($dir) . '.lock';
	open(my $fh, '>>', $lock) or return undef;
	flock($fh, LOCK_EX);
	return $fh;
}

# Every ticket's summary row, keyed by id. A fresh index (directory mtime
# matches) answers in one read; otherwise every ticket file is statted and
# only the files whose mtime/size changed (or that are new) are re-read. A
# process keeps the rows it just parsed while the directory has not moved, so
# one command that looks up, positions and counts reads the index once.
my %INDEX_CACHE;

sub ticket_index_rows {
	my ($dir) = @_;
	my $now = _idx_dir_mtime($dir);
	my $cached = $INDEX_CACHE{$dir};
	return $cached->{'rows'} if $cached && $cached->{'mtime'} eq $now;
	my $idx = _index_read($dir);
	if ($idx && ($idx->{'mtime'} // '') eq $now) {
		$INDEX_CACHE{$dir} = { mtime => $now, rows => $idx->{'rows'} };
		return $idx->{'rows'};
	}

	my $old = $idx ? $idx->{'rows'} : undef;
	for my $attempt (1 .. 3) {
		my %rows;
		opendir(my $dh, $dir);
		my @names = $dh ? grep { /^\d+\.json$/ } readdir $dh : ();
		closedir $dh if $dh;
		my $changed = !$old;
		for my $name (@names) {
			my ($id) = $name =~ /^(\d+)\.json$/;
			my $path = "$dir/$name";
			my ($mtime, $size) = _idx_ticket_stat($path);
			next unless defined $mtime;
			my $prev = $old ? $old->{$id} : undef;
			if ($prev && ($prev->{'mtime'} // '') eq $mtime && ($prev->{'size'} // -1) == $size) {
				$rows{$id} = $prev;
				next;
			}
			open(my $fh, '<:raw', $path) or next;
			local $/;
			my $raw = <$fh>;
			close $fh;
			my %f = _ticket_raw_summary($raw);
			$rows{$id} = _idx_row_from_fields(
				$id, $f{'state'} // 'queued', $f{'submitted_at'},
				$f{'branch'} // '', $mtime, $size,
				$f{'started_at'}, $f{'finished_at'},
			);
			$changed = 1;
		}
		$changed = 1 if $old && scalar(keys %rows) != scalar(keys %$old);
		# The directory moved while we scanned: scan again rather than record a
		# mtime newer than the rows it covers. On the last attempt write the rows
		# with a never-fresh mtime so the next reader reconciles.
		my $check = _idx_dir_mtime($dir);
		if ($check ne $now) {
			$now = $check;
			$old = \%rows;
			if ($attempt < 3) { next }
			$now = '0';
		}
		my $lock = _index_lock($dir);
		if ($lock) {
			my $cur_now = _idx_dir_mtime($dir);
			my $cur = _index_read($dir);
			# Another reader or writer moved the index past our scan: its rows are
			# current, while ours may miss a change that landed since. Answer from
			# it rather than writing our older view back with a fresh stamp.
			if ($cur && ($cur->{'mtime'} // '') eq $cur_now) {
				close $lock;
				$INDEX_CACHE{$dir} = { mtime => $cur_now, rows => $cur->{'rows'} };
				return $cur->{'rows'};
			}
			# Stamp the scanned time only while the directory has not moved past
			# the rows we read; otherwise leave the index un-fresh for the next
			# reader to reconcile.
			my $stamp = ($cur_now eq $now) ? $now : '0';
			_index_write($dir, { mtime => $stamp, rows => \%rows });
			close $lock;
			if ($cur_now eq $now) {
				$INDEX_CACHE{$dir} = { mtime => $now, rows => \%rows };
			}
		}
		return \%rows;
	}
	return $old || {};
}

# Re-read one row when its ticket file changed under the index (an in-place
# edit by a test or a hand repair). Cheap enough to run on the few entries a
# lookup touches.
sub _ticket_row_refresh {
	my ($dir, $row) = @_;
	return undef unless ref $row eq 'HASH';
	my $id = $row->{'id'} // '';
	return undef unless length $id && $id =~ /^\d+$/;
	my $path = ticket_path($dir, $id);
	my ($mtime, $size) = _idx_ticket_stat($path);
	return undef unless defined $mtime;
	if (($row->{'mtime'} // '') eq $mtime && ($row->{'size'} // -1) == $size) {
		return $row;
	}
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my %f = _ticket_raw_summary($raw);
	return _idx_row_from_fields($id, $f{'state'} // 'queued', $f{'submitted_at'},
		$f{'branch'} // '', $mtime, $size,
		$f{'started_at'}, $f{'finished_at'});
}

# Every ticket's summary row, keyed by id.
sub ticket_rows {
	my ($dir) = @_;
	return ticket_index_rows($dir);
}

# State counts over every ticket row, without decoding the history. Live rows
# are re-stat'd so an in-place change is seen.
sub ticket_state_counts {
	my ($dir) = @_;
	my $rows = ticket_index_rows($dir);
	my %c;
	for my $row (values %$rows) {
		my $r = live($row) ? (_ticket_row_refresh($dir, $row) || $row) : $row;
		my $s = $r->{'state'} // 'queued';
		$c{$s}++;
	}
	return \%c;
}

# Live ticket rows in queue order (submitted_at, then id). Only the live rows
# are re-stat'd.
sub live_rows {
	my ($dir) = @_;
	my $rows = ticket_index_rows($dir);
	my @live;
	for my $row (values %$rows) {
		next unless live($row);
		my $cur = _ticket_row_refresh($dir, $row) || next;
		push @live, $cur if live($cur);
	}
	@live = sort {
		($a->{'submitted_at'} // 0) <=> ($b->{'submitted_at'} // 0)
			|| ($a->{'id'} // '') cmp ($b->{'id'} // '')
	} @live;
	return @live;
}

# Keep an existing index current after a ticket write. The header only takes
# the new directory mtime when this rename is the only change since the index
# was read; otherwise the index stays marked stale so the next reader
# reconciles rather than trusting rows a concurrent writer has not added yet.
sub _index_note_ticket {
	my ($dir, $t, $path, $before, $after) = @_;
	return unless -f ticket_index_path($dir);
	my ($mtime, $size) = _idx_ticket_stat($path);
	return unless defined $mtime;
	my $lock = _index_lock($dir);
	return unless $lock;
	my $idx = _index_read($dir);
	if ($idx) {
		$idx->{'rows'}{ "$t->{'id'}" } = _idx_row_from_ticket($t, $mtime, $size);
		my $now = _idx_dir_mtime($dir);
		if (($idx->{'mtime'} // '') eq $before && $now eq $after) {
			$idx->{'mtime'} = $after;
		}
		_index_write($dir, $idx);
		delete $INDEX_CACHE{$dir};
	}
	close $lock;
}

sub write_ticket {
	my ($dir, $t) = @_;
	my $id = $t->{'id'} or die "ticket has no id\n";
	my $path = ticket_path($dir, $id);
	my $tmp  = "$path.$$.tmp";
	my $before = _idx_dir_mtime($dir);
	open(my $fh, '>', $tmp) or die "cannot write $tmp: $!\n";
	print $fh json()->encode($t);
	close $fh;
	rename $tmp, $path or die "cannot rename $tmp: $!\n";
	my $after = _idx_dir_mtime($dir);
	_index_note_ticket($dir, $t, $path, $before, $after);
	return $path;
}

sub tickets {
	my ($dir) = @_;
	opendir(my $dh, $dir) or return [];
	my @paths = map { "$dir/$_" } grep { /^\d+\.json$/ } readdir $dh;
	closedir $dh;
	my @t;
	for my $path (@paths) {
		my $t = read_ticket($path);
		push @t, $t if $t;
	}
	return [ sort {
		($a->{'submitted_at'} // 0) <=> ($b->{'submitted_at'} // 0)
			|| ($a->{'id'} // '') cmp ($b->{'id'} // '')
	} @t ];
}

# Full tickets whose state is one of @states, in queue order. The summary index
# names the files to open, so a queue with thousands of landed tickets costs one
# index read instead of decoding every ticket (tickets() took ~3s of CPU on a
# 5,400-ticket queue, and the coordinator called it on every wave and every
# settle poll). Each candidate is re-read and its state checked again, so an
# in-place edit is never trusted from a stale row.
sub tickets_in_states {
	my ($dir, @states) = @_;
	my %want = map { $_ => 1 } grep { defined && length } @states;
	return [] unless %want;
	my $rows = ticket_index_rows($dir);
	my @ids = sort {
		($rows->{$a}{'submitted_at'} // 0) <=> ($rows->{$b}{'submitted_at'} // 0)
			|| ($a // '') cmp ($b // '')
	} grep { $want{ ($rows->{$_}{'state'}) // 'queued' } } keys %$rows;
	my @t;
	for my $id (@ids) {
		my $t = ticket_by_id($dir, $id) or next;
		next unless $want{ ($t->{'state'}) // 'queued' };
		push @t, $t;
	}
	return \@t;
}

sub find_ticket {
	my ($dir, %want) = @_;
	my $rows = ticket_index_rows($dir);
	if (defined $want{'id'}) {
		my $row = $rows->{$want{'id'}};
		if (!$row) {
			($row) = grep { ($_->{'id'} // '') eq $want{'id'} } values %$rows;
		}
		return undef unless $row;
		my $cur = _ticket_row_refresh($dir, $row) || return undef;
		return undef if defined $want{'live'} && $want{'live'} && !live($cur);
		return ticket_by_id($dir, $cur->{'id'}) || $row;
	}
	return undef unless defined $want{'branch'};
	my @cand = grep { ($_->{'branch'} // '') eq $want{'branch'} } values %$rows;
	@cand = sort {
		($a->{'submitted_at'} // 0) <=> ($b->{'submitted_at'} // 0)
			|| ($a->{'id'} // '') cmp ($b->{'id'} // '')
	} @cand;
	# The newest ticket for a branch is the one to report; an older landed one
	# must not hide the refusal that came after it.
	for my $row (reverse @cand) {
		my $cur = _ticket_row_refresh($dir, $row) || next;
		next unless ($cur->{'branch'} // '') eq $want{'branch'};
		next if defined $want{'live'} && $want{'live'} && !live($cur);
		my $full = ticket_by_id($dir, $cur->{'id'});
		return $full if $full;
	}
	return undef;
}

# Read one ticket by id, without scanning the queue. The wait loops poll
# this every couple of seconds for up to half an hour, per waiting agent;
# going through find_ticket/tickets() rescanned and decoded every ticket
# file in the queue (2,600+) on every poll. A non-numeric id is never a
# path: it reads as undef.
sub ticket_by_id {
	my ($dir, $id) = @_;
	return undef unless defined $id && $id =~ /^\d+$/;
	return read_ticket(ticket_path($dir, $id));
}

sub live {
	my ($t) = @_;
	my $s = $t->{'state'} // 'queued';
	return $s eq 'queued' || $s eq 'running';
}

sub due {
	my ($t) = @_;
	# Time::HiRes hands the coordinator a float; an integer comparison keeps a
	# zero-delay requeue due in the same second the wave returned.
	return int($t->{'not_before'} // 0) <= time;
}

sub position {
	my ($dir, $id) = @_;
	my $n = 0;
	for my $row (live_rows($dir)) {
		$n++;
		return $n if ($row->{'id'} // '') eq ($id // '');
	}
	return 0;
}

sub live_count {
	my ($dir) = @_;
	return scalar live_rows($dir);
}

sub counts {
	my ($dir) = @_;
	my %c = (queued => 0, running => 0);
	for my $row (live_rows($dir)) {
		my $s = $row->{'state'} // 'queued';
		$c{$s}++ if exists $c{$s};
	}
	return \%c;
}

# Live progress for the Plat -> QA panel: while a wave runs, each running
# ticket's result carries the stage it is in ({ phase, scope, tests }) so the
# card can show real progress instead of a bare "running" for the whole
# suite. A landed or refused ticket overwrites result whole, and a requeue
# clears it, so a phase never outlives the attempt that wrote it. Only
# running tickets are stamped; a ticket refused mid-wave keeps its result.
sub stamp_phase {
	my ($dir, $tickets, $phase, %extra) = @_;
	for my $t (@{$tickets || []}) {
		next unless ($t->{'state'} // '') eq 'running';
		$t->{'result'} = { phase => $phase, %extra };
		write_ticket($dir, $t);
	}
	return;
}

# A ticket left running by a coordinator that died is not live: its pid is gone.
# Requeue it so the next drain picks it up; the branch is on origin either way.
sub reap {
	my ($dir) = @_;
	my @reaped;
	for my $row (grep { ($_->{'state'} // '') eq 'running' } live_rows($dir)) {
		my $t = ticket_by_id($dir, $row->{'id'}) or next;
		next unless ($t->{'state'} // '') eq 'running';
		my $pid = $t->{'pid'} // 0;
		my $alive = $pid && kill(0, $pid);
		next if $alive;
		$t->{'state'}      = 'queued';
		$t->{'pid'}        = 0;
		$t->{'started_at'} = 0;
		$t->{'result'}     = {};
		$t->{'not_before'} = time;
		$t->{'reaped_at'}  = time;
		write_ticket($dir, $t);
		push @reaped, $t->{'id'};
	}
	return @reaped;
}

sub is_hot_path {
	my ($path) = @_;
	return 1 if grep { $path eq $_ } @HOT;
	return 1 if grep { index($path, $_) == 0 } @HOT_PREFIX;
	return 0;
}

sub is_hot_ticket {
	my ($root, $t) = @_;
	my $base = $t->{'base'} // '';
	my $sha  = $t->{'sha'} // '';
	return 0 unless length $base && length $sha;
	for my $path (changed_files($root, $base, $sha)) {
		return 1 if is_hot_path($path);
	}
	return 0;
}

# Cheap answer to "will this ticket need a rebase before it can land?".
# merge-tree decides from the commit ids alone - no worktree, no cherry-pick,
# no suite - so the coordinator can refuse the ticket before it builds the
# train or runs a test, and the agent rebases and enqueues again at once.
# A conflict confined to the lander's generated files or shared docs is not a
# rebase (the train resolves those); an error past a plain conflict (an old
# git, missing objects) is not a refusal either - integration stays the judge.
sub prescan_ticket {
	my ($root, $t, $trunk) = @_;
	local $ENV{'LC_ALL'} = 'C';
	my $sha = $t->{'sha'} // '';
	return (0, 'stale', 'the ticket has no sha') unless length $sha;

	my ($erc) = run_cmd('git', '-C', $root, 'cat-file', '-e', "$sha^{commit}");
	return (0, 'stale', "the ticket's commit $sha is not in the repository; enqueue again", [])
		if $erc != 0;

	my ($brc, $base) = run_cmd('git', '-C', $root, 'merge-base', $trunk, $sha);
	return (0, 'stale', "cannot find the merge base of $sha with $trunk", [])
		unless $brc == 0 && defined $base && length $base;

	my ($mrc, $merges) = run_cmd('git', '-C', $root, 'rev-list', '--merges', '--count', "$base..$sha");
	return (0, 'rebase', 'the branch contains merge commits; rebase it linear before enqueueing', [])
		if $mrc == 0 && ($merges // 0) > 0;

	my ($crc, $count) = run_cmd('git', '-C', $root, 'rev-list', '--count', "$base..$sha");
	return (0, 'nothing', 'the branch has no commits left to land; it is already on the trunk', [])
		if $crc == 0 && ($count // 0) == 0;

	my ($trc, $tout) = run_cmd('git', '-C', $root, 'merge-tree',
		'--write-tree', '--name-only', $trunk, $sha);
	return (1, '', '', []) unless $trc == 1;    # clean, or a git too old to judge

	my @lines = split /\n/, ($tout // '');
	shift @lines if @lines;    # the merged tree's oid
	my @conflicts;
	for my $line (@lines) {
		last unless length $line;    # a blank line opens the informational messages
		push @conflicts, $line;
	}
	my @real = grep { !is_generated_path($_) && !is_doc_path($_) } @conflicts;
	return (1, '', '', \@conflicts) unless @real;

	return (0, 'rebase', 'the branch conflicts with the train (' . join(', ', @real) . '); '
		. 'rebase it onto the new trunk and enqueue again '
		. '(perl scripts/coding_rebase.pl fetches and rebases the worktree; resolve its named files, '
		. 'then run it with --continue)', \@conflicts);
}

# base..sha names immutable commits, so one process that asks twice (select_wave
# twice per wave, is_hot_ticket in run_wave, changed_files for the scope) pays
# for the git diff once. The cache is bounded so a long drain does not grow it.
my %CHANGED_FILES_CACHE;
sub changed_files {
	my ($root, $base, $sha) = @_;
	return () unless defined $root && length $root
		&& defined $base && length $base && defined $sha && length $sha;
	my $key = join("\0", $root, $base, $sha);
	return @{ $CHANGED_FILES_CACHE{$key} } if exists $CHANGED_FILES_CACHE{$key};
	my ($rc, $out) = run_cmd('git', '-C', $root, 'diff', '--name-only', "$base..$sha");
	return () if $rc != 0;
	my @files = grep { length } split /\n/, $out;
	%CHANGED_FILES_CACHE = () if keys(%CHANGED_FILES_CACHE) >= 512;
	$CHANGED_FILES_CACHE{$key} = \@files;
	return @files;
}

# Why a push was refused decides whether trying again can help. A moved trunk
# is worth a short retry; the pre-push guard is deterministic and will refuse
# every time, so it must never be requeued; a network failure backs off and
# eventually gives up; anything unknown is treated as deterministic so a bug we
# do not understand cannot spin the queue forever.
sub push_failure_class {
	my ($out) = @_;
	$out = '' unless defined $out;
	return 'guard' if $out =~ /verify_change|help_audit|pre-push:/i;
	return 'trunk' if $out =~ /non-fast-forward|fetch first|stale info|\[rejected\]/i;
	return 'network' if $out =~ /could not read from remote|Connection|Permission denied|timed out|unable to access/i;
	return 'other';
}

# The runner team is adding a reserved-slot `land` role (JAWNOS_TEST_ROLE=land,
# and later --role land). The environment variable is harmless on an older
# runner, but an unknown --role is forwarded to prove and would fail the run, so
# hand the flag over only when the runner's own source names it.
sub suite_role_args {
	my ($runner) = @_;
	return () unless defined $runner && length $runner && -f $runner;
	open(my $fh, '<', $runner) or return ();
	local $/;
	my $src = <$fh> // '';
	close $fh;
	return $src =~ /--role\b|role=s|JAWNOS_TEST_ROLE/ ? ('--role', 'land') : ();
}

# The working gate's narrower picker mode (--gate in tests_for.pl), handed
# over only when the integrated tree's picker supports it - a train built on
# an older trunk keeps the old claiming instead of failing on a bad switch.
sub suite_gate_args {
	my ($picker) = @_;
	return () unless defined $picker && length $picker && -f $picker;
	open(my $fh, '<', $picker) or return ();
	local $/;
	my $src = <$fh> // '';
	close $fh;
	return $src =~ /'gate'\s*=>|--gate\b/ ? ('--gate') : ();
}

# Which tests observe a set of changed files in tree $tmp, through that
# tree's own picker. Shared by the coordinator (the wave gate), the warden
# (its rescue check), agent_land.pl and land_promote.pl (the release gates
# that land on main), so every caller pays for the tests that claim the
# change and none pays for the full suite. Returns
# (scope, tests, selection): 'full' with undef tests (run the bare suite),
# 'none' with [], or 'paths' with the list. No picker, a bad answer, or a
# full selection all mean 'full' - the picker's own fail-safe, unchanged.
#
# $mode is 'gate' (default: the working gate, audits deferred) or 'release'
# (the same narrowing, but audits and claimed nightly tests included). A
# tree whose picker predates --release falls back to 'full', never to the
# narrower gate: a release caller must not silently get the working tier.
sub suite_scope_for {
	my ($tmp, $paths, $mode) = @_;
	$mode = 'gate' unless defined $mode && $mode eq 'release';
	my %seen;
	my @files = grep { length && !$seen{$_}++ } @{ $paths || [] };
	return ('full', undef, undef) unless @files;
	my $picker = "$tmp/scripts/tests_for.pl";
	return ('full', undef, undef) unless -f $picker;
	my @gate;
	if ($mode eq 'release') {
		open(my $fh, '<', $picker) or return ('full', undef, undef);
		local $/;
		my $src = <$fh> // '';
		close $fh;
		return ('full', undef, undef) unless $src =~ /'release'\s*=>|--release\b/;
		@gate = ('--release');
	}
	else {
		@gate = suite_gate_args($picker);
	}
	my ($rc, $out) = run_in($tmp, $^X, $picker, '--files', @files, '--json', @gate);
	my ($line) = ($out // '') =~ /(\{[^\n]*\})/;
	my $sel = $line ? eval { json()->decode($line) } : undef;
	return ('full', undef, undef) unless $rc == 0 && ref $sel eq 'HASH';
	return ('full', undef, $sel) if $sel->{'full'};
	my @tests = @{ $sel->{'tests'} || [] };
	return ('none', [], $sel) unless @tests;
	return ('paths', \@tests, $sel);
}

# A coordinator drain is one long-lived process, and the primary checkout's
# scripts change under it whenever a landing (or the code sync) moves the
# tree. Without a check, a drain started before the lander fix keeps running
# the old code for hours - every wave it refuses is blamed on the new code
# that is not actually running. The stamp names the lander files as they
# were at process start; lander_changed says the tree moved since.
sub lander_stamp {
	my @files = @_;
	my @parts;
	for my $f (@files) {
		my @st = stat($f);
		push @parts, @st ? "$f:$st[9]:$st[7]" : "$f:missing";
	}
	return join("\n", @parts);
}

sub lander_changed {
	my ($stamp, @files) = @_;
	return lander_stamp(@files) ne ($stamp // '');
}

# The suite's job count for a landing comes from the shared test budget. It
# sizes the suite from the box's cores, leaves the house its headroom, clamps to
# the pool's capacity and honors JAWNOS_LAND_JOBS, so a bigger box gets more than
# eight and every caller (coordinator, agent_land, warden, promote) agrees.
# --jobs still overrides it; see scripts/test_budget.pl.
sub suite_jobs {
	return TestBudget::lander_jobs();
}

# Per-suite test progress, written beside the queue directory (not inside it,
# so test completions never move the queue's mtime) and read cheaply by the
# landing-queue watcher while a wave is in its suite. A dead coordinator's
# record is ignored by its pid on the reader side.
sub progress_path {
	my ($dir) = @_;
	return undef unless defined $dir && length $dir;
	return "$dir.progress";
}

sub progress_write {
	my ($dir, $rec) = @_;
	my $path = progress_path($dir);
	return 0 unless defined $path && ref $rec eq 'HASH';
	my %out = %{$rec};
	$out{'pid'} = $$;
	$out{'at'} = time;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>:raw', $tmp) or return 0;
	print $fh json()->encode(\%out);
	close $fh;
	return rename($tmp, $path) ? 1 : 0;
}

sub progress_clear {
	my ($dir) = @_;
	my $path = progress_path($dir);
	return 0 unless defined $path;
	return unlink($path) ? 1 : 0;
}

# Which test failed, and where. run_tests_fork prints a `--- <file> failed`
# block whose `not ok` lines are followed by `#   at <file> line <n>`; prove
# prints the same `not ok` lines without the block. A refusal that says only
# "the suite failed" makes the agent read the whole output to find the file, so
# this names each failing test file and the assertion's own line, and caps a
# broken helper that fails every test at a readable list.
#
# Returns an arrayref of { test, assertions => [ { number, description, file,
# line } ] }, in the order the tests failed.
sub suite_failures {
	my ($out) = @_;
	my @lines = split /\n/, ($out // '');
	my (@order, %by, $current);
	my $ensure = sub {
		my ($test) = @_;
		$test = 'unknown test' unless defined $test && length $test;
		return $by{$test} if $by{$test};
		$by{$test} = { test => $test, assertions => [] };
		push @order, $by{$test};
		return $by{$test};
	};

	for my $i (0 .. $#lines) {
		my $line = $lines[$i];
		if ($line =~ /^---\s+(\S+)\s+failed\s*$/) {
			$current = $1;
			$ensure->($current);
			next;
		}
		# The fork engine's per-file row: `t/01-names.t  FAIL  123 ms`.
		if ($line =~ /^(\S+\.t)\s+FAIL\b/) {
			$ensure->($1);
			next;
		}
		# prove names the test as it starts it: `t/01-names.t .. `. It has no
		# `--- failed` block, so this is what keeps a failure whose `at` line is
		# a helper attributed to the test that called it.
		if ($line =~ /^(\S+\.t)\s+\.\.(?:\s|$)/) {
			$current = $1;
			$ensure->($current);
			next;
		}
		next unless $line =~ /^\s*not ok\b/;
		next if $line =~ /#\s*TODO\b/i;

		my ($number) = $line =~ /^\s*not ok\s+(\d+)/;
		my ($description) = $line =~ /^\s*not ok\s+\d+\s*(?:-\s*)?(.*)$/;
		$description = defined $description ? $description : '';
		$description =~ s/\s+$//;

		# The diagnostic Test::More prints right after the assertion. The
		# excerpt indents every line, so allow the leading spaces.
		my ($file, $line_no);
		for my $j ($i + 1 .. ($i + 4 > $#lines ? $#lines : $i + 4)) {
			next unless $lines[$j] =~ /^\s*#\s+at\s+(\S+)\s+line\s+(\d+)/;
			($file, $line_no) = ($1, $2);
			last;
		}

		my $test = defined $current && length $current ? $current
			: defined $file && length $file ? $file
			: 'unknown test';
		push @{ $ensure->($test)->{'assertions'} }, {
			number      => $number,
			description => $description,
			file        => $file,
			line        => $line_no,
		};
	}

	return \@order;
}

# A test that died before printing TAP has no `not ok` line; the reason it failed
# sits in its `--- <test> failed` block. Prefer a timeout note, then a harness
# boot/die line, then the last lines the child managed to print.
sub failure_reason {
	my ($out, $test) = @_;
	my @lines = split /\n/, ($out // '');
	my $start;
	for my $i (0 .. $#lines) {
		if ($lines[$i] =~ /^---\s+\Q$test\E\s+failed\s*$/) {
			$start = $i;
			last;
		}
	}
	return '' unless defined $start;

	my @block;
	for my $i ($start + 1 .. $#lines) {
		last if $lines[$i] =~ /^---\s+\S+\s+failed\s*$/;
		last if $lines[$i] =~ /^Result:\s/;
		push @block, $lines[$i];
	}

	for my $pattern (qr/TIMEOUT/i, qr/timed out/i, qr/run_tests_fork:|cannot boot/i) {
		my ($hit) = grep { $_ =~ $pattern } @block;
		return failure_reason_text($hit) if defined $hit;
	}
	my @nonempty = grep { /\S/ } @block;
	return '' unless @nonempty;
	my @tail = @nonempty > 3 ? @nonempty[-3 .. -1] : @nonempty;
	return failure_reason_text(join(' ', @tail));
}

sub failure_reason_text {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/^\s+//;
	$text =~ s/\s+$//;
	$text =~ s/\s+/ /g;
	$text = substr($text, 0, 180) . '...' if length $text > 180;
	return $text;
}

# A one-line-ish answer for a refusal or a ticket result: the failing files, the
# first assertion in each with its line, and a count when a test fails more than
# once. Falls back to the failure-looking lines when the output is not one of the
# two shapes this understands - better than an empty verdict.
sub suite_failure_summary {
	my ($out) = @_;
	my $failures = suite_failures($out);

	if (!@$failures) {
		my @lines = grep { /\S/ } split /\n/, ($out // '');
		return 'the suite failed (no output)' unless @lines;
		my @fail = grep { /not ok|FAILED|Failed test|Result: FAIL|tests failed/i } @lines;
		my @pick = @fail ? @fail : @lines[(@lines > 12 ? -12 : 0) .. $#lines];
		@pick = @pick[0 .. 19] if @pick > 20;
		return "the suite failed:\n" . join("\n", @pick);
	}

	my @parts;
	for my $f (@$failures) {
		last if @parts >= 6;
		my $a = $f->{'assertions'}[0];
		if (!$a) {
			my $reason = failure_reason($out, $f->{'test'});
			push @parts, $reason ne ''
				? "$f->{'test'}: $reason"
				: "$f->{'test'}: failed with no assertions";
			next;
		}
		my $description = $a->{'description'} // '';
		$description =~ s/\s+/ /g;
		$description = substr($description, 0, 100) . '...' if length $description > 100;
		my $what = 'not ok' . (defined $a->{'number'} ? " $a->{'number'}" : '')
			. (length $description ? " - $description" : '');
		my $where = defined $a->{'line'}
			? ' (at ' . ($a->{'file'} // $f->{'test'}) . " line $a->{'line'})"
			: '';
		my $more = @{ $f->{'assertions'} } > 1
			? ' (+' . (@{ $f->{'assertions'} } - 1) . ' more)'
			: '';
		push @parts, "$f->{'test'}: $what$where$more";
	}

	my $extra = @$failures > @parts
		? '; ' . (@$failures - @parts) . ' more test file(s)'
		: '';
	return 'the suite failed: ' . join('; ', @parts) . $extra;
}

# The files a failed run named, for a retry that runs only them. The fork
# runner prints one `--- <test> failed` block per failing file (finish_test and
# the summary), so that block is the whole answer. Order is the runner's order
# and a block can repeat; a runner that died names nothing and the caller falls
# back to the full selection.
sub suite_failed_tests {
	my ($out) = @_;
	my (@tests, %seen);
	while (($out // '') =~ /^--- (\S+) failed$/mg) {
		push @tests, $1 unless $seen{$1}++;
	}
	return @tests;
}

# --- refusal triage: the queue remembers why it refused ----------------------
#
# A suite refusal used to be a dead end: the ticket carried its why, but the
# next ticket against the same red trunk paid a whole suite to learn it
# again, and the one queued branch that fixed the trunk waited its FIFO turn
# behind every doomed ticket. The ledger in triage.json (beside the tickets,
# so tickets() never sees it) remembers each suite failure by a stable
# fingerprint - class, first failing test, first assertion - across drains.
# The second refusal of one fingerprint escalates it to a trunk blocker:
# the coordinator then lands a queued fix alone and parks the rest instead
# of refusing them one by one (see triage_blockers and select_wave in
# land_coordinator.pl). A fingerprint with no failing test (a suite timeout
# under load) is remembered but never escalates: load is not a trunk bug.

sub triage_path {
	my ($dir) = @_;
	return "$dir/triage.json";
}

sub _triage_lock {
	my ($dir) = @_;
	open(my $fh, '>>', "$dir/triage.lock") or return undef;
	$fh->autoflush(1);
	flock($fh, LOCK_EX);
	return $fh;
}

sub _triage_read {
	my ($dir) = @_;
	my $path = triage_path($dir);
	return { blockers => {} } unless -f $path;
	open(my $fh, '<', $path) or return { blockers => {} };
	local $/;
	my $text = <$fh>;
	close $fh;
	my $data = eval { json()->decode($text // '') };
	return { blockers => {} } unless ref $data eq 'HASH' && ref $data->{'blockers'} eq 'HASH';
	return $data;
}

sub _triage_write {
	my ($dir, $data) = @_;
	my $path = triage_path($dir);
	my $tmp  = "$path.$$.tmp";
	open(my $fh, '>', $tmp) or return 0;
	print $fh json()->encode($data);
	close $fh;
	return rename($tmp, $path) ? 1 : 0;
}

# Repo paths a failure text names (the train prefix, quotes and trailing
# punctuation stripped): a fix for a trunk failure touches one of these, or
# a path the failing test claims in its tests-for header.
sub triage_paths_in_text {
	my ($text) = @_;
	my %seen;
	while (($text // '') =~ m{((?:templates|public|lib|perl|scripts|t|docs|database)/[A-Za-z0-9_./\-]+)}g) {
		my $p = $1;
		$p =~ s/[.\-]+$//;
		next unless length $p;
		$seen{$p} = 1;
	}
	return sort keys %seen;
}

# The paths a test's `# tests-for:` header claims, read from the tree at
# $root (the trunk copy in the coordinator, a fixture in t/2280).
sub _tests_for_paths_in_lines {
	my ($lines) = @_;
	my @paths;
	for my $line (@$lines) {
		last unless $line =~ /^#/;
		next unless $line =~ /^#\s*tests-for:\s*(.+)$/;
		my $rest = $1;
		$rest =~ s/\s+$//;
		push @paths, grep { length } map { s/,$//r } split /\s+/, $rest;
		last;
	}
	return @paths;
}

sub tests_for_paths {
	my ($root, $test) = @_;
	return () unless defined $root && defined $test && length $test;
	open(my $fh, '<', "$root/$test") or return ();
	my @lines = <$fh>;
	close $fh;
	return _tests_for_paths_in_lines(\@lines);
}

# The same header read from a git ref's tree (the trunk), for a checkout that
# may lag the trunk: what the failing test claims there is what its suite
# will run against a wave integrated there, not what an older tree says.
sub tests_for_paths_at {
	my ($root, $ref, $test) = @_;
	return () unless defined $root && length $root && defined $ref && length $ref
		&& defined $test && length $test;
	my ($rc, $out) = run_cmd('git', '-C', $root, 'show', "$ref:$test");
	return () if $rc != 0;
	my @lines = split /\n/, ($out // '');
	return _tests_for_paths_in_lines(\@lines);
}

sub _triage_norm {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	$text =~ s/\.\.\.$//;
	return $text;
}

# One fingerprint for a refusal: the reason class, the first failing test
# and its first assertion. The same trunk failure reads the same from any
# branch (the ticket id, the train path and the wave size never enter), and
# a branch that adds a second failure of its own still fingerprints on the
# trunk's first. Returns (fingerprint, {failing_tests, first, paths}).
sub refusal_fingerprint {
	my ($class, $why, $excerpt) = @_;
	my $text = join("\n", grep { defined } ($excerpt, $why));
	my $failures = suite_failures($excerpt // '');
	my %test_seen;
	my @failing;
	for my $t (suite_failed_tests($text), map { $_->{'test'} } @$failures) {
		next unless defined $t && length $t && !$test_seen{$t}++;
		next if $t eq 'unknown test';
		push @failing, $t;
	}
	@failing = sort @failing;
	my $first = '';
	if (@$failures && @{ $failures->[0]{'assertions'} }) {
		$first = _triage_norm($failures->[0]{'assertions'}[0]{'description'});
	}
	if (!length $first && defined $why) {
		($first) = $why =~ /not ok\s+\d+\s*(?:-\s*)?([^\n]+)/;
		$first = _triage_norm($first);
	}
	$first = substr($first, 0, 120) if length $first > 120;
	my $fp = @failing
		? join('|', $class // 'suite', $failing[0], $first)
		: join('|', $class // 'suite', 'no-failing-test', substr(_triage_norm($why), 0, 120));
	my @paths = triage_paths_in_text($text);
	return ($fp, {
		failing_tests => \@failing, first => $first, paths => \@paths,
	});
}

# Record one refusal in the ledger (the coordinator calls this for suite
# refusals only - a rebase or hot refusal is a property of one branch, not
# of the trunk). Returns {fingerprint, record, count, seen_before,
# newly_escalated}; the caller broadcasts once on newly_escalated and stays
# quiet on a repeat, instead of an emergency note per doomed ticket.
sub triage_record_refusal {
	my ($dir, %a) = @_;
	return undef unless defined $dir && length $dir;
	my $class = $a{'class'} // 'suite';
	my ($fp, $info) = refusal_fingerprint($class, $a{'why'}, $a{'excerpt'});
	my $at = $a{'at'} // time;
	my $lock = _triage_lock($dir);
	return undef unless $lock;
	my $data = _triage_read($dir);
	my $rec = $data->{'blockers'}{$fp};
	my $count_before = $rec ? ($rec->{'count'} // 0) : 0;
	if (!$rec) {
		$rec = {
			fingerprint => $fp, class => $class,
			failing_tests => [@{$info->{'failing_tests'}}], first => $info->{'first'},
			paths => [], count => 0, branches => {}, tickets => [],
			first_at => $at, status => 'watching', escalations => 0,
		};
		$data->{'blockers'}{$fp} = $rec;
	}
	$rec->{'count'} = ($rec->{'count'} // 0) + 1;
	$rec->{'last_at'} = $at;
	my $branch = $a{'ticket'} ? ($a{'ticket'}{'branch'} // '') : '';
	$rec->{'branches'}{$branch} = 1 if length $branch;
	my $tid = $a{'ticket'} ? ($a{'ticket'}{'id'} // '') : '';
	push @{ $rec->{'tickets'} }, $tid if length $tid;
	@{ $rec->{'tickets'} } = @{ $rec->{'tickets'} }[ -50 .. -1 ]
		if @{ $rec->{'tickets'} } > 50;
	my %paths = map { $_ => 1 } @{ $rec->{'paths'} || [] };
	$paths{$_} = 1 for @{ $info->{'paths'} }, @{ $info->{'failing_tests'} },
		@{ $a{'paths'} || [] };
	$rec->{'paths'} = [sort keys %paths];
	$rec->{'class'} = $class;
	@{ $rec->{'failing_tests'} } = @{ $info->{'failing_tests'} }
		if @{ $info->{'failing_tests'} };
	$rec->{'first'} = $info->{'first'} if length $info->{'first'};
	$rec->{'sample'} = substr(_triage_norm($a{'why'}), 0, 300);
	$rec->{'trunk_sha'} = $a{'trunk_sha'}
		if defined $a{'trunk_sha'} && length $a{'trunk_sha'};
	my $newly = 0;
	if (@{ $info->{'failing_tests'} } && $rec->{'count'} >= 2
		&& ($rec->{'status'} // '') ne 'blocked') {
		$rec->{'status'} = 'blocked';
		$rec->{'escalated_at'} = $at;
		$rec->{'escalations'} = ($rec->{'escalations'} // 0) + 1;
		delete $rec->{'resolved_at'};
		delete $rec->{'resolved_by'};
		$newly = 1;
	}
	_triage_write($dir, $data);
	close $lock;
	return {
		fingerprint => $fp, count => $rec->{'count'},
		seen_before => $count_before > 0 ? 1 : 0, newly_escalated => $newly,
		record => { %$rec,
			failing_tests => [@{$rec->{'failing_tests'} || []}],
			paths => [@{$rec->{'paths'} || []}],
			tickets => [@{$rec->{'tickets'} || []}] },
	};
}

# Every ledger record, blocked first then newest refusal first; with
# status => 'blocked' only the escalated trunk blockers.
sub triage_records {
	my ($dir, %opt) = @_;
	my $data = _triage_read($dir);
	my @recs = values %{ $data->{'blockers'} };
	@recs = grep { ($_->{'status'} // '') eq $opt{'status'} } @recs
		if defined $opt{'status'};
	return [sort {
		(($b->{'status'} // '') eq 'blocked') <=> (($a->{'status'} // '') eq 'blocked')
		|| (($b->{'last_at'} // 0) <=> ($a->{'last_at'} // 0))
		|| (($a->{'fingerprint'} // '') cmp ($b->{'fingerprint'} // ''))
	} @recs];
}

sub triage_blockers {
	my ($dir) = @_;
	my $data = _triage_read($dir);
	my @recs = grep { ($_->{'status'} // '') eq 'blocked' } values %{ $data->{'blockers'} };
	return [sort {
		(($a->{'escalated_at'} // $a->{'first_at'} // 0) <=> ($b->{'escalated_at'} // $b->{'first_at'} // 0))
		|| (($a->{'fingerprint'} // '') cmp ($b->{'fingerprint'} // ''))
	} @recs];
}

sub triage_clear {
	my ($dir, $fps, %opt) = @_;
	return () unless ref $fps eq 'ARRAY' && @$fps;
	my $lock = _triage_lock($dir);
	return () unless $lock;
	my $data = _triage_read($dir);
	my @cleared;
	for my $fp (@$fps) {
		my $rec = $data->{'blockers'}{$fp} or next;
		next unless ($rec->{'status'} // '') eq 'blocked';
		$rec->{'status'} = 'resolved';
		$rec->{'resolved_at'} = $opt{'at'} // time;
		$rec->{'resolved_by'} = $opt{'by'} if defined $opt{'by'};
		push @cleared, $fp;
	}
	_triage_write($dir, $data) if @cleared;
	close $lock;
	return @cleared;
}

# Announce a parked queue at most once an hour per blocker: the drain loops
# on a timer, and a parked queue is already everything the escalation said.
sub triage_touch_park {
	my ($dir, $fp, %opt) = @_;
	my $lock = _triage_lock($dir);
	return 0 unless $lock;
	my $data = _triage_read($dir);
	my $rec = $data->{'blockers'}{$fp};
	my $announce = 0;
	if ($rec) {
		my $at = $opt{'at'} // time;
		my $last = $rec->{'park_announced_at'} // 0;
		if ($at - $last >= 3600) {
			$rec->{'park_announced_at'} = $at;
			_triage_write($dir, $data);
			$announce = 1;
		}
	}
	close $lock;
	return $announce;
}

# The escalated blocker (if any) a ticket fixes: an explicit --fixes-test or
# fingerprint match first, then its diff touching a path the failure named
# or the failing test claims. A ticket may carry its changed files in
# `changed_files` (tests, the coordinator's scan); otherwise they are read
# from base..sha. Returns the fingerprint or undef.
sub ticket_blocker_fix {
	my ($root, $t, $blockers) = @_;
	return undef unless ref $t eq 'HASH' && ref $blockers eq 'ARRAY' && @$blockers;
	my %fix_tests = map { $_ => 1 } @{ $t->{'fixes_tests'} || [] };
	my %fix_fps = map { $_ => 1 } @{ $t->{'fixes_fingerprints'} || [] };
	$fix_fps{ $t->{'blocker_fingerprint'} } = 1
		if defined $t->{'blocker_fingerprint'} && length $t->{'blocker_fingerprint'};
	for my $b (@$blockers) {
		return $b->{'fingerprint'} if $fix_fps{ $b->{'fingerprint'} };
		return $b->{'fingerprint'}
			if grep { $fix_tests{$_} } @{ $b->{'failing_tests'} || [] };
	}
	my @changed;
	if (ref $t->{'changed_files'} eq 'ARRAY') {
		@changed = @{ $t->{'changed_files'} };
	}
	elsif (defined $root && length $root) {
		@changed = changed_files($root, $t->{'base'} // '', $t->{'sha'} // '');
	}
	return undef unless @changed;
	my %changed = map { $_ => 1 } @changed;
	for my $b (@$blockers) {
		return $b->{'fingerprint'}
			if grep { $changed{$_} } @{ $b->{'paths'} || [] }, @{ $b->{'failing_tests'} || [] };
	}
	return undef;
}

# 0 = fixes an escalated blocker (absolute priority, alone), 1 = declared
# urgent/blocker, 2 = ordinary FIFO.
sub triage_tier {
	my ($t, $fixer_fp) = @_;
	return 0 if defined $fixer_fp && length $fixer_fp;
	my $p = ref $t eq 'HASH' ? ($t->{'priority'} // '') : '';
	return 1 if $p eq 'blocker' || $p eq 'urgent';
	return 2;
}

# FIFO within a tier, tiers ahead of it. $fixer_of maps ticket id to the
# fingerprint it fixes (see ticket_blocker_fix).
sub triage_order {
	my ($queued, $fixer_of) = @_;
	my %fix = ref $fixer_of eq 'HASH' ? %$fixer_of : ();
	return [sort {
		(triage_tier($a, $fix{ $a->{'id'} }) <=> triage_tier($b, $fix{ $b->{'id'} }))
		|| (($a->{'submitted_at'} // 0) <=> ($b->{'submitted_at'} // 0))
		|| (($a->{'id'} // '') cmp ($b->{'id'} // ''))
	} @$queued];
}

# The ticket that gets the next wave when blockers are escalated: the oldest
# blocker's queued fix, ahead of everything. A ticket declared
# --priority blocker with no fingerprint match is taken at its word and
# fixes the oldest blocker. Returns (ticket, blocker) or ().
sub triage_fixer_ticket {
	my ($queued, $blockers, $fixer_of) = @_;
	my %fix = ref $fixer_of eq 'HASH' ? %$fixer_of : ();
	return () unless ref $blockers eq 'ARRAY' && @$blockers && ref $queued eq 'ARRAY';
	for my $b (@$blockers) {
		my ($t) = grep { ($fix{ $_->{'id'} } // '') eq $b->{'fingerprint'} } @$queued;
		return ($t, $b) if $t;
	}
	my ($declared) = grep { ($_->{'priority'} // '') eq 'blocker' } @$queued;
	return ($declared, $blockers->[0]) if $declared;
	return ();
}

# Can a ticket bypass the park? Only on proof its landing wave will not run
# any escalated blocker's failing test: the coordinator's own gate picker
# (suite_scope_for) scopes it to no tests, or to tests excluding every
# failing test - and the diff touches neither a blocker's named paths nor a
# path a failing test claims on the trunk ($guard_paths, read there by the
# caller). Full or unknown scope (no picker, a picker error, an old tree)
# is dependent and stays parked: bypass is earned, never assumed.
# Returns (ok, reason).
sub triage_bypass_ok {
	my ($changed, $scope, $scoped, $blockers, $guard_paths) = @_;
	return (0, 'no changed files')
		unless ref $changed eq 'ARRAY' && @$changed;
	return (1, 'no active blocker')
		unless ref $blockers eq 'ARRAY' && @$blockers;
	my %changed = map { $_ => 1 } @$changed;
	my %failing;
	for my $b (@$blockers) {
		return (0, 'touches blocker paths')
			if grep { $changed{$_} } @{ $b->{'paths'} || [] }, @{ $b->{'failing_tests'} || [] };
		$failing{$_} = 1 for @{ $b->{'failing_tests'} || [] };
	}
	return (0, 'claimed by a failing test on the trunk')
		if ref $guard_paths eq 'ARRAY'
			&& grep { $changed{$_} } @$guard_paths;
	return (1, 'no test observes this change') if ($scope // '') eq 'none';
	if (($scope // '') eq 'paths') {
		return (0, 'gate scope named no tests')
			unless ref $scoped eq 'ARRAY' && @$scoped;
		return (0, 'gate suite includes a failing test')
			if grep { $failing{$_} } @$scoped;
		return (1, 'gate suite excludes every failing test');
	}
	return (0, 'suite scope is full or unknown');
}

# Blockers a landed ticket clears: the one it was stamped/chosen to fix, one
# it declared, or one whose named paths its diff touched.
sub triage_clear_for_landed {
	my ($dir, $t, $changed) = @_;
	my $blockers = triage_blockers($dir);
	my @fps;
	my %fix_tests = map { $_ => 1 } @{ $t->{'fixes_tests'} || [] };
	my %changed = map { $_ => 1 } @{ $changed || [] };
	for my $b (@$blockers) {
		my $hit = ($t->{'blocker_fingerprint'} // '') eq $b->{'fingerprint'}
			|| grep { $fix_tests{$_} } @{ $b->{'failing_tests'} || [] };
		$hit ||= grep { $changed{$_} }
			@{ $b->{'paths'} || [] }, @{ $b->{'failing_tests'} || [] };
		push @fps, $b->{'fingerprint'} if $hit;
	}
	return triage_clear($dir, \@fps, by => $t->{'branch'} // $t->{'id'} // 'landed');
}

# A blocker whose paths moved on the trunk (a hand-land, a promoter, any
# path around the coordinator) is stale: clear it so the queue resumes and
# the next identical refusal re-escalates from memory instead.
sub triage_prune_stale {
	my ($root, $dir, $trunk_ref) = @_;
	return () unless defined $root && length $root;
	my @fps;
	for my $b (@{ triage_blockers($dir) }) {
		my $from = $b->{'trunk_sha'} // '';
		next unless length $from;
		my ($rc, $out) = run_cmd('git', '-C', $root, 'diff', '--name-only', "$from..$trunk_ref");
		next if $rc != 0;
		my %moved = map { $_ => 1 } grep { length } split /\n/, ($out // '');
		push @fps, $b->{'fingerprint'}
			if grep { $moved{$_} } @{ $b->{'paths'} || [] }, @{ $b->{'failing_tests'} || [] };
	}
	return triage_clear($dir, \@fps, by => 'trunk moved');
}

sub event {
	my ($dir, $entry) = @_;
	$entry->{'at'} = time unless defined $entry->{'at'};
	open(my $fh, '>>', metrics_path($dir)) or return;
	flock($fh, LOCK_EX);
	print $fh json()->encode($entry), "\n";
	$fh->flush;
	flock($fh, LOCK_UN);
	close $fh;
}

sub events {
	my ($dir) = @_;
	open(my $fh, '<', metrics_path($dir)) or return [];
	my @out;
	while (my $line = <$fh>) {
		next unless $line =~ /\S/;
		my $e = eval { json()->decode($line) };
		push @out, $e if ref $e eq 'HASH';
	}
	close $fh;
	return \@out;
}

sub percentile {
	my ($values, $p) = @_;
	return undef unless @$values;
	my @v = sort { $a <=> $b } @$values;
	my $i = int((@v - 1) * $p + 0.5);
	$i = 0 if $i < 0;
	$i = $#v if $i > $#v;
	return $v[$i];
}

# Record landed commits in docs/CHANGELOG.md. Every branch would edit the same
# spot at the top of that file, so a changelog hunk carried by each branch would
# conflict on the next cherry-pick; it is written here, at the landing, after the
# commits are integrated. Entries are newest first and grouped by the commit's
# author date. A subject already present by description is skipped, so a
# re-enqueued branch does not double-record. Returns the number of lines added
# (0 when there is no changelog or nothing is new).
sub append_changelog {
	my ($dir, $entries) = @_;
	return 0 unless defined $dir && ref $entries eq 'ARRAY' && @$entries;
	my $path = "$dir/docs/CHANGELOG.md";
	return 0 unless -f $path;
	open(my $in, '<', $path) or return 0;
	my @lines = <$in>;
	close $in;
	chomp @lines;

	my %have;
	for my $l (@lines) {
		next unless $l =~ /^- (.*)$/;
		my $d = $1;
		$d =~ s/^v\d+\.\d+\.\d+\s+-\s+//;
		$have{$d} = 1;
	}

	my @new;
	my %seen;
	for my $e (@$entries) {
		next unless ref $e eq 'HASH';
		my $date = $e->{'date'} // '';
		my $subj = $e->{'subject'} // '';
		next unless $date =~ /^\d{4}-\d{2}-\d{2}$/ && length $subj;
		my $d = $subj;
		$d =~ s/^v\d+\.\d+\.\d+\s+-\s+//;
		next if $have{$d} || $seen{$d};
		$seen{$d} = 1;
		push @new, [ $date, $subj ];
	}
	return 0 unless @new;

	my (@dates, %by);
	for my $n (@new) {
		my ($date, $subj) = @$n;
		push @dates, $date unless exists $by{$date};
		push @{$by{$date}}, $subj;
	}

	for my $date (@dates) {
		my $at = -1;
		for my $i (0 .. $#lines) {
			if ($lines[$i] eq "## $date") { $at = $i; last }
		}
		if ($at >= 0) {
			# after the header's blank line, so the newest entry stays on top
			my $ins = $at + 1;
			$ins++ if $ins <= $#lines && $lines[$ins] eq '';
			splice @lines, $ins, 0, map { "- $_" } @{$by{$date}};
			next;
		}
		# A date with no section: insert it before the first existing section
		# that is older, or at the end when it is the oldest.
		my $ins;
		for my $i (0 .. $#lines) {
			next unless $lines[$i] =~ /^## (\d{4}-\d{2}-\d{2})$/;
			if ($1 lt $date) { $ins = $i; last }
		}
		$ins = scalar @lines unless defined $ins;
		my @block = ("## $date", '', (map { "- $_" } @{$by{$date}}), '');
		unshift @block, '' if $ins > 0 && $lines[$ins - 1] ne '';
		splice @lines, $ins, 0, @block;
	}

	my @clean;
	for my $l (@lines) {
		next if $l eq '' && @clean && $clean[-1] eq '';
		push @clean, $l;
	}
	pop @clean while @clean && $clean[-1] eq '';

	open(my $out, '>', $path) or return 0;
	print $out "$_\n" for @clean;
	close $out;
	return scalar @new;
}

# One argument, safe to place in a remote shell command line. Reason and agent
# are free text; a branch is git-validated but a path in a root is not.
sub shell_quote {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

sub primary_checkout {
	my ($root) = @_;
	my (undef, $out) = run_cmd('git', '-C', $root, 'worktree', 'list', '--porcelain');
	my ($p) = ($out // '') =~ /^worktree\s+(.+)$/m;
	return defined $p && length $p ? $p : $root;
}

sub is_local_host {
	my ($h) = @_;
	return 0 unless defined $h && length $h;
	return 1 if $h eq 'localhost' || $h eq '127.0.0.1' || $h eq '::1';
	my $host = hostname();
	return 1 if $h eq $host || $h eq "$host.local";
	return 0;
}

# Hand a command to the authority. A local authority is just the primary's copy
# of the script (so a same-box worker does not need sshd); a remote one is one
# ssh with a batch-mode, short connect so an absent box fails now, not in 150 s.
# The authority's checkout defaults to $HOME/jawnos and expands in its shell.
sub run_authority {
	my (%a) = @_;
	my $host   = $a{'host'} // '';
	my $port   = defined $a{'port'} && length $a{'port'} ? $a{'port'} : 8022;
	my $root   = $a{'root'} // '$HOME/jawnos';
	my $script = $a{'script'} // 'scripts/land_enqueue.pl';
	my @args   = @{ $a{'args'} || [] };

	return (2, '', 'no authority host was given') unless length $host;
	return (2, '', "the authority root '$root' has characters a remote shell would interpret")
		unless $root =~ m{^[~\$A-Za-z0-9_./-]+$};
	return (2, '', "the authority script '$script' is not a relative path")
		unless $script =~ m{^[A-Za-z0-9_./-]+$};
	return (2, '', "the authority host '$host' is not a hostname")
		if $host =~ /^-/ || $host !~ /^[A-Za-z0-9._\@:-]+$/;
	return (2, '', "the authority port '$port' is not a port") unless $port =~ /^\d+$/;

	if (is_local_host($host)) {
		my $primary = $a{'primary'} // '';
		return (2, '', 'no local primary checkout to run the authority command in')
			unless length $primary;
		return run_in_split($primary, $^X, "$primary/$script", @args);
	}

	my $cmd = 'cd ' . $root . ' && perl ' . $script . ' '
		. join(' ', map { shell_quote($_) } @args);
	return run_cmd_split('ssh', '-p', $port, '-o', 'BatchMode=yes',
		'-o', 'ConnectTimeout=10', $host, $cmd);
}

1;
