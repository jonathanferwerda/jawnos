#!/usr/bin/perl
package subs;

# McpSurvey: the pure-core rules behind the MCP server's survey budget.
# scripts/agent_write_mcp.pl requires this file directly (no house boot), the
# way it requires Domain/PrivacyFilter.pm and Domain/ClaimMessages.pm; the
# house loads it through lib/JawnOS/Domain/Loader.pm so tests can call the
# rules without a server process.
#
# Every read/run tool call on a thread scope advances a survey budget: turns
# (calls within $mcp_survey_turn_gap seconds of the previous read are one
# turn - one assistant message's parallel batch) and minutes (wall time since
# the first read after the last progress write). Every read/run answer names
# the turns and minutes left before a write is required. At the soft limit the
# line asks for a write; at the hard limit the read-side tools are refused
# until a changed write to a tracked or new file resets the budget. A write is only a
# candidate until its result is read: a checkpoint or gitignored scratch write,
# a no-op rewrite or a refused/failed write does not reset anything, and a
# lifetime ceiling across writes keeps alternating a trivial write with reads
# from surveying without bound. A thread declared research (jawnos_privacy_scope
# intent "research") is told its totals but never refused: a question was asked,
# not a build.
use strict;
use warnings;
use utf8;

use JSON::PP ();

our $mcp_survey_turns_soft = 12;
our $mcp_survey_turns_hard = 30;
our $mcp_survey_minutes_soft = 10;
our $mcp_survey_minutes_hard = 25;
# Read calls within this many seconds of the last one are one turn (a parallel
# batch from one model reply), so a wide batch does not burn the turn allowance
# while it still costs wall-clock minutes.
our $mcp_survey_turn_gap = 5;
# The lifetime ceiling's default: progress clears the cycle's turns and clock
# but not the cumulative read turns and minutes, so a thread that keeps making
# trivial tracked writes to reopen its budget is still refused after this many
# cycles. Configure's total rows (mcp_survey_turns_total/_minutes_total) override
# the multiple.
our $mcp_survey_total_turns_mult = 4;
our $mcp_survey_total_minutes_mult = 4;
# Seconds of idle between two read/run calls that open a new interactive
# owner-turn / long-build phase; see mcp_survey_owner_turn_reset.
our $mcp_survey_owner_turn_gap = 600;
# Owner top-ups: an explicit owner message (owner_continue) extends the overall
# lifetime cap by one hard window per message, up to this many top-ups per
# thread. The env override is JAWNOS_MCP_SURVEY_OWNER_TOPUPS.
our $mcp_survey_owner_topups = 4;
# Agent-requested survey allowances: a build thread that has spent its current
# read allowance may ask jawnos_survey for extra turns/minutes (reason + paths)
# this many times per thread; each grant is bounded to half a hard window and
# never extends the lifetime cap. The env override is
# JAWNOS_MCP_SURVEY_AGENT_GRANTS.
our $mcp_survey_agent_grants = 2;
# Team-leader survey extensions: a team leader may grant a member extra turns
# and minutes (a shared grant record on the claim board that the member's
# server consumes on its next call). Bounded to this many grants per member
# thread and one hard window per grant; a leader grant extends both the
# current read cycle and the thread's overall lifetime cap. The env override
# is JAWNOS_MCP_SURVEY_LEADER_GRANTS.
our $mcp_survey_leader_grants = 4;

sub mcp_survey_num {
	my ($v, $default, $min, $max) = @_;
	return $default unless defined $v && !ref $v && "$v" =~ /^-?\d+(?:\.\d+)?$/;
	my $n = 0 + $v;
	$n = $min if defined $min && $n < $min;
	$n = $max if defined $max && $n > $max;
	return $n;
}

# The clamped limits. The MCP server derives the raw turns/minutes from the
# Coding agent's Turns per run and Minutes per run rows (mcp_survey_agent_limits)
# and its environment variables override each key for tests or a machine:
# JAWNOS_MCP_SURVEY_TURNS_SOFT/_HARD/_TOTAL and
# JAWNOS_MCP_SURVEY_MINUTES_SOFT/_HARD/_TOTAL, plus
# JAWNOS_MCP_SURVEY_OWNER_TOPUPS for the per-thread owner top-up count. The
# lifetime ceiling is the total rows, defaulting to four times the hard limits
# and always above them. A missing or bad value uses the house default; the low
# and high ends are clamped so a typo cannot make every read refused at once or
# let a thread survey without bound. Hard is always above soft.
# The MCP survey budget follows the Coding agent's own per-run settings:
# Turns per run (mail/coding_turns, default 60, 8..300) is the hard turn
# limit and Minutes per run (mail/coding_run_minutes, default 30, 1..240) is
# the hard minute limit. The soft warning sits at 40 percent of each (the old
# 12/30 and 10/25 ratio); the lifetime cap across writes stays four times hard.
our $mcp_survey_agent_turns_default = 60;
our $mcp_survey_agent_minutes_default = 30;
sub mcp_survey_agent_limits {
	my ($turns, $minutes) = @_;
	my $th = &mcp_survey_num($turns, $mcp_survey_agent_turns_default, 8, 300);
	my $mh = &mcp_survey_num($minutes, $mcp_survey_agent_minutes_default, 1, 240);
	my $ts = int($th * 2 / 5);
	$ts = 1 if $ts < 1;
	$ts = $th - 1 if $ts >= $th && $th > 1;
	my $ms = int($mh * 2 / 5);
	$ms = 1 if $ms < 1;
	$ms = $mh - 1 if $ms >= $mh && $mh > 1;
	return {
		turns_soft => $ts,
		turns_hard => $th,
		minutes_soft => $ms,
		minutes_hard => $mh,
	};
}

sub mcp_survey_limits {
	my ($raw) = @_;
	$raw = {} unless ref $raw eq 'HASH';
	my $ts = &mcp_survey_num($raw->{'turns_soft'}, $mcp_survey_turns_soft, 1, 120);
	my $th = &mcp_survey_num($raw->{'turns_hard'}, $mcp_survey_turns_hard, 2, 300);
	$th = $ts + 1 if $th <= $ts;
	my $ms = &mcp_survey_num($raw->{'minutes_soft'}, $mcp_survey_minutes_soft, 1, 120);
	my $mh = &mcp_survey_num($raw->{'minutes_hard'}, $mcp_survey_minutes_hard, 2, 240);
	$mh = $ms + 1 if $mh <= $ms;
	# Accept either the raw Configure key (turns_total) or an already-computed
	# limits hash (turns_total_hard) so calling limits on a limits hash is
	# idempotent and keeps a configured ceiling.
	my $tt = &mcp_survey_num(
		defined $raw->{'turns_total'} ? $raw->{'turns_total'} : $raw->{'turns_total_hard'},
		$th * $mcp_survey_total_turns_mult, 2, 2000);
	$tt = $th + 1 if $tt <= $th;
	my $mt = &mcp_survey_num(
		defined $raw->{'minutes_total'} ? $raw->{'minutes_total'} : $raw->{'minutes_total_hard'},
		$mh * $mcp_survey_total_minutes_mult, 2, 1200);
	$mt = $mh + 1 if $mt <= $mh;
	my $ot = &mcp_survey_num(
		defined $raw->{'owner_topups'} ? $raw->{'owner_topups'} : $raw->{'owner_topups_max'},
		$mcp_survey_owner_topups, 0, 20);
	my $ag = &mcp_survey_num(
		defined $raw->{'agent_grants'} ? $raw->{'agent_grants'} : $raw->{'agent_grants_max'},
		$mcp_survey_agent_grants, 0, 6);
	my $lg = &mcp_survey_num(
		defined $raw->{'leader_grants'} ? $raw->{'leader_grants'} : $raw->{'leader_grants_max'},
		$mcp_survey_leader_grants, 0, 8);
	return {
		turns_soft => $ts,
		turns_hard => $th,
		minutes_soft => $ms,
		minutes_hard => $mh,
		turns_total_hard => $tt,
		minutes_total_hard => $mt,
		owner_topups_max => $ot,
		agent_grants_max => $ag,
		leader_grants_max => $lg,
	};
}

# How one call counts. A write, patch or cat write/append is a *candidate* for progress: the
# server checks its result after the write runs (mcp_survey_write_progress) and
# only a changed tracked or new (untracked) file resets the budget - a
# scratch/checkpoint file, a no-op rewrite or a refused/failed write does not.
# A jawnos_run that invokes git commit is a progress candidate too (decided by
# mcp_survey_commit_progress from the exit status and output), since committing
# the tracked work is progress. They keep the legacy 'progress' label so an old
# server script resets on it as before and a new script treats it as the
# post-result candidate too; an old script with a new library can never fall
# through to a refusal on an unknown kind. jawnos_cat in read mode is a survey
# read (never progress), exactly like a read, grep, run, tests, help, fetch or
# subagent (any scope: delegation is a survey turn, not a tracked write by this
# thread); the scope, clock and claim-board tools are neutral bookkeeping.
# A team wait: a leader sitting for agents' mail, not surveying the tree. Only
# the blocking waits count - jawnos_team wait (including a joins wait), receive
# with a wait key (the server sends --wait for it) and peasant await/
# park_and_wait. A plain receive, a list or an inbox reads the mailbox and is
# still a survey call. Pure.
sub mcp_survey_team_wait {
	my ($tool, $args) = @_;
	return 0 unless defined $tool && !ref $tool && $tool eq 'jawnos_team';
	return 0 unless ref $args eq 'HASH';
	my $action = (defined $args->{'action'} && !ref $args->{'action'}) ? lc "$args->{'action'}" : 'list';
	return 1 if $action eq 'wait';
	if ($action eq 'receive') {
		return (defined $args->{'wait'} && !ref $args->{'wait'}) ? 1 : 0;
	}
	if ($action eq 'peasant') {
		my $op = (defined $args->{'op'} && !ref $args->{'op'}) ? lc "$args->{'op'}" : 'list';
		return ($op eq 'await' || $op eq 'park_and_wait') ? 1 : 0;
	}
	return 0;
}

# A loiter wait: an agent hanging around for a new message, a landing verdict,
# a file change or a clock time instead of ending its turn, not surveying the
# tree. The whole jawnos_loiter call is idle time: no turn, no minutes, no
# repeat refusal, and the server pauses the survey clock for its wall time.
sub mcp_survey_loiter_wait {
	my ($tool, $args) = @_;
	return (defined $tool && !ref $tool && $tool eq 'jawnos_loiter') ? 1 : 0;
}

# A call that is exempt from the survey budget entirely: the landing tool
# (shipping is not surveying), a test RUN (a suite's wall time and turn are
# the work, not a look at the tree), a team wait and a loiter wait (idle time
# waiting for an agent's message, a landing, a file or a clock time, not a look
# at the repo). Exempt calls are neither counted, refused, repeat-tracked nor
# clocked: the server pauses the survey clock for their wall time.
sub mcp_survey_exempt_time {
	my ($tool, $args) = @_;
	return 0 unless defined $tool && !ref $tool && length $tool;
	return 1 if $tool eq 'jawnos_land';
	return 1 if &mcp_survey_team_wait($tool, $args);
	return 1 if &mcp_survey_loiter_wait($tool, $args);
	return 0 unless $tool eq 'jawnos_tests' && ref $args eq 'HASH' && $args->{'run'};
	return 0 if "$args->{'run'}" eq '0' || "$args->{'run'}" eq 'false';
	return 1;
}
sub mcp_survey_tool_kind {
	my ($tool, $args) = @_;
	return 'none' unless defined $tool && !ref $tool && length $tool;
	return 'none' if $tool eq 'jawnos_privacy_scope' || $tool eq 'jawnos_time' || $tool eq 'jawnos_survey';
	if ($tool eq 'jawnos_cat') {
		my $mode = (ref $args eq 'HASH' && defined $args->{'mode'} && !ref $args->{'mode'})
			? lc "$args->{'mode'}"
			: ((ref $args eq 'HASH' && exists $args->{'content'}) ? 'append' : 'read');
		return $mode eq 'read' ? 'read' : 'progress';
	}
	return 'progress' if $tool eq 'jawnos_write' || $tool eq 'jawnos_patch';
	if ($tool eq 'jawnos_run' && ref $args eq 'HASH' && &mcp_survey_git_commit($args->{'command'})) {
		return 'progress';
	}
	return 'none' if $tool eq 'jawnos_claim';
	return 'none' if $tool eq 'jawnos_goodbye';
	return 'none' if &mcp_survey_exempt_time($tool, $args);
	return 'read';
}

# Pause the survey clock for a call whose wall time is exempt (a test run or a
# landing): advance the cycle start and last-call stamps by the elapsed seconds
# so the next read does not count that time as surveying. Lifetime totals and
# spent minutes are untouched. Returns the same state ref when there is nothing
# to pause. Pure.
sub mcp_survey_pause {
	my ($state, $elapsed) = @_;
	return $state unless ref $state eq 'HASH';
	my $e = &mcp_survey_num($elapsed, 0, 0, undef);
	return $state if $e <= 0;
	my $started = &mcp_survey_num($state->{'started'}, 0, 0, undef);
	my $last = &mcp_survey_num($state->{'last'}, 0, 0, undef);
	return $state if $started <= 0 && $last <= 0;
	my %next = %{$state};
	$next{'started'} = $started + $e if $started > 0;
	$next{'last'} = $last + $e if $last > 0;
	return \%next;
}

# Split a shell command into simple commands (token word lists), splitting on
# unquoted ; | & newlines and parentheses and respecting single/double quotes,
# backslash escapes and comments. Used only to recognise a git commit.
sub mcp_survey_shell_segments {
	my ($command) = @_;
	return () unless defined $command && !ref $command && length $command;
	my (@segments, @words);
	my $word = '';
	my $in_word = 0;
	my $quote = '';
	my $i = 0;
	my $n = length $command;
	my $push_word = sub {
		if ($in_word) {
			push @words, $word;
			$word = '';
			$in_word = 0;
		}
	};
	my $push_seg = sub {
		$push_word->();
		push @segments, [ @words ] if @words;
		@words = ();
	};
	while ($i < $n) {
		my $c = substr($command, $i, 1);
		if (length $quote) {
			if ($c eq '\\' && $quote eq '"' && $i + 1 < $n) {
				$word .= substr($command, $i + 1, 1);
				$i += 2;
				next;
			}
			if ($c eq $quote) { $quote = ''; $i++; next; }
			$word .= $c;
			$i++;
			next;
		}
		if ($c eq "'" || $c eq '"') {
			$quote = $c;
			$in_word = 1;
			$i++;
			next;
		}
		if ($c eq '\\' && $i + 1 < $n) {
			$word .= substr($command, $i + 1, 1);
			$in_word = 1;
			$i += 2;
			next;
		}
		if ($c eq ' ' || $c eq "\t" || $c eq "\r" || $c eq '>' || $c eq '<') {
			$push_word->();
			$i++;
			next;
		}
		if ($c eq ';' || $c eq "\n" || $c eq '|' || $c eq '&' || $c eq '(' || $c eq ')' || $c eq '{' || $c eq '}') {
			$push_seg->();
			$i++;
			next;
		}
		if ($c eq '#' && !$in_word) {
			$push_seg->();
			$i++ while $i < $n && substr($command, $i, 1) ne "\n";
			next;
		}
		$word .= $c;
		$in_word = 1;
		$i++;
	}
	$push_seg->();
	return @segments;
}

# Whether a shell command invokes git commit for real: a segment whose command
# is git (after environment assignments and common wrappers), whose subcommand
# is commit, and which is not a --dry-run or --help. A git log/show grep for
# "git commit", an echo or a quoted string is not a commit. Pure.
sub mcp_survey_git_commit {
	my ($command) = @_;
	return 0 unless defined $command && !ref $command && length $command;
	my %commit_value = map { $_ => 1 }
		qw(-m -F -C -c --author --date --fixup --squash --template --cleanup --trailer --pathspec-from-file -S --reuse-message -t);
	for my $words (&mcp_survey_shell_segments($command)) {
		next unless ref $words eq 'ARRAY' && @$words;
		my @w = @$words;
		while (@w) {
			my $t = $w[0];
			last unless defined $t;
			if ($t =~ /^[A-Za-z_][A-Za-z0-9_]*=/) { shift @w; next; }
			if ($t eq 'env' || $t eq 'command' || $t eq 'exec' || $t eq 'time' || $t eq 'timeout' || $t eq 'sudo') {
				shift @w;
				while (@w) {
					my $o = $w[0];
					if ($o =~ /^-/) {
						shift @w;
						shift @w if $o eq '-u' || $o eq '-g' || $o eq '-C' || $o eq '-n' || $o eq '-s' || $o eq '--user' || $o eq '--chdir';
						next;
					}
					if ($o =~ /^[A-Za-z_][A-Za-z0-9_]*=/) { shift @w; next; }
					if ($t eq 'timeout' && $o =~ /^\d/) { shift @w; next; }
					last;
				}
				next;
			}
			last;
		}
		next unless @w;
		(my $cmd = $w[0]) =~ s{.*/}{};
		next unless $cmd eq 'git';
		shift @w;
		my $sub = '';
		while (@w) {
			my $t = shift @w;
			if (defined $t && $t =~ /^-/) {
				shift @w if $t eq '-C' || $t eq '-c' || $t eq '--git-dir' || $t eq '--work-tree'
					|| $t eq '--namespace' || $t eq '--exec-path' || $t eq '--config-env';
				next;
			}
			$sub = defined $t ? $t : '';
			last;
		}
		next unless $sub eq 'commit';
		my $bad = 0;
		while (@w) {
			my $a = shift @w;
			last if !defined $a;
			last if $a eq '--';
			if ($commit_value{$a}) { shift @w; next; }
			if ($a eq '--dry-run' || $a eq '--help' || $a eq '-h') { $bad = 1; last; }
		}
		return 0 if $bad;
		return 1;
	}
	return 0;
}

# Whether a git commit run result counts as progress: the command exited 0 and
# git did not report that there was nothing to commit. $result is
# { ok => 0/1, text => ... }. Pure.
sub mcp_survey_commit_progress {
	my ($result) = @_;
	return 0 unless ref $result eq 'HASH';
	return 0 unless $result->{'ok'};
	my $text = $result->{'text'};
	$text = '' unless defined $text && !ref $text;
	return 0 if $text =~ /\b(?:nothing|no changes) (?:added )?to commit\b/i;
	return 1;
}

# Whether a write/patch/cat write result counts as progress: the write succeeded, at
# least one file was created or changed, and the path is not gitignored
# scratch (a checkpoint in .shots/, a build artifact, a release asset). A new
# file in a worktree is untracked in git but still counts: it is the work.
# $result is the decoded agent_write JSON. Pure.
sub mcp_survey_write_progress {
	my ($result) = @_;
	return 0 unless ref $result eq 'HASH';
	return 0 unless $result->{'ok'};
	return 0 if $result->{'dry_run'};
	my $files = ref $result->{'files'} eq 'ARRAY' ? $result->{'files'} : [];
	for my $f (@$files) {
		next unless ref $f eq 'HASH';
		next unless $f->{'changed'} || $f->{'new'};
		next if $f->{'ignored'};
		return 1;
	}
	return 0;
}

sub mcp_survey_intent {
	my ($state) = @_;
	my $i = ref $state eq 'HASH' ? ($state->{'intent'} // '') : '';
	$i = '' if ref $i;
	return 'leader' if $i eq 'leader';
	return $i eq 'research' ? 'research' : 'build';
}

# The state after one call: progress clears the cycle's turns and clock (folding
# the cycle's read time into spent) and returns the thread to build, but keeps
# the cumulative total turns and spent minutes so the lifetime ceiling holds; a
# read advances a turn only when it arrives more than the gap after the previous
# read. Pure.
sub mcp_survey_step {
	my ($state, $action, $now, $gap) = @_;
	my $intent = &mcp_survey_intent($state);
	my $turns = ref $state eq 'HASH' ? &mcp_survey_num($state->{'turns'}, 0, 0, undef) : 0;
	my $started = ref $state eq 'HASH' ? &mcp_survey_num($state->{'started'}, 0, 0, undef) : 0;
	my $last = ref $state eq 'HASH' ? &mcp_survey_num($state->{'last'}, 0, 0, undef) : 0;
	my $total = ref $state eq 'HASH' ? &mcp_survey_num($state->{'total'}, 0, 0, undef) : 0;
	my $spent = ref $state eq 'HASH' ? &mcp_survey_num($state->{'spent'}, 0, 0, undef) : 0;
	my $topups = ref $state eq 'HASH' ? &mcp_survey_num($state->{'topups'}, 0, 0, undef) : 0;
	my $gt = ref $state eq 'HASH' ? &mcp_survey_num($state->{'grant_turns'}, 0, 0, undef) : 0;
	my $gm = ref $state eq 'HASH' ? &mcp_survey_num($state->{'grant_minutes'}, 0, 0, undef) : 0;
	my $grants = ref $state eq 'HASH' ? &mcp_survey_num($state->{'grants'}, 0, 0, undef) : 0;
	my $lt = ref $state eq 'HASH' ? &mcp_survey_num($state->{'leader_turns'}, 0, 0, undef) : 0;
	my $lm = ref $state eq 'HASH' ? &mcp_survey_num($state->{'leader_minutes'}, 0, 0, undef) : 0;
	my $lgr = ref $state eq 'HASH' ? &mcp_survey_num($state->{'leader_grants'}, 0, 0, undef) : 0;
	$now = &mcp_survey_num($now, 0, 0, undef);
	$gap = &mcp_survey_num($gap, $mcp_survey_turn_gap, 0, undef);
	if (defined $action && $action eq 'progress') {
		$spent += ($now - $started) / 60 if $started > 0 && $now > $started;
		return { turns => 0, started => 0, last => 0, intent => ($intent eq 'leader' ? 'leader' : 'build'), total => $total, spent => $spent, topups => $topups,
			grant_turns => 0, grant_minutes => 0, grants => $grants,
			leader_turns => $lt, leader_minutes => $lm, leader_grants => $lgr };
	}
	return { turns => $turns, started => $started, last => $last, intent => $intent, total => $total, spent => $spent, topups => $topups,
		grant_turns => $gt, grant_minutes => $gm, grants => $grants,
		leader_turns => $lt, leader_minutes => $lm, leader_grants => $lgr }
		unless defined $action && $action eq 'read';
	if ($started <= 0 || $turns <= 0) {
		return { turns => 1, started => $now, last => $now, intent => $intent, total => $total + 1, spent => $spent, topups => $topups,
			grant_turns => $gt, grant_minutes => $gm, grants => $grants,
			leader_turns => $lt, leader_minutes => $lm, leader_grants => $lgr };
	}
	if ($now - $last > $gap) {
		return { turns => $turns + 1, started => $started, last => $now, intent => $intent, total => $total + 1, spent => $spent, topups => $topups,
			grant_turns => $gt, grant_minutes => $gm, grants => $grants,
			leader_turns => $lt, leader_minutes => $lm, leader_grants => $lgr };
	}
	return { turns => $turns, started => $started, last => $now, intent => $intent, total => $total, spent => $spent, topups => $topups,
		grant_turns => $gt, grant_minutes => $gm, grants => $grants,
		leader_turns => $lt, leader_minutes => $lm, leader_grants => $lgr };
}

# A new interactive phase after a large gap since the previous tool call: the
# person sent another message (the MCP server cannot see chat turns, so human
# think/type/away time is the available signal) or a single long
# build/publish/run elapsed. The server applies this BEFORE the hard-refusal
# gate, so an owner "go/continue" after a blocked or long-op thread reopens the
# cycle window. It is deliberately NOT a progress-write reset: the cycle's
# elapsed minutes fold into spent and the cumulative lifetime total turns and
# spent minutes carry over (the overall ceiling still hard-stops a runaway
# thread, job 00000349), research threads and fresh/post-progress cycles are
# untouched, and a tight automated loop never idles this long, so
# scratch/claim/spawn activity cannot invoke it. Returns the same $state ref
# when no boundary applies so the server can detect "unchanged".
sub mcp_survey_owner_turn_reset {
	my ($state, $now) = @_;
	return $state unless ref $state eq 'HASH';
	my $intent = &mcp_survey_intent($state);
	return $state if $intent ne 'build';
	my $started = &mcp_survey_num($state->{'started'}, 0, 0, undef);
	my $turns   = &mcp_survey_num($state->{'turns'}, 0, 0, undef);
	my $last    = &mcp_survey_num($state->{'last'}, 0, 0, undef);
	my $total   = &mcp_survey_num($state->{'total'}, 0, 0, undef);
	my $spent   = &mcp_survey_num($state->{'spent'}, 0, 0, undef);
	my $topups  = &mcp_survey_num($state->{'topups'}, 0, 0, undef);
	my $grants  = &mcp_survey_num($state->{'grants'}, 0, 0, undef);
	my $lt      = &mcp_survey_num($state->{'leader_turns'}, 0, 0, undef);
	my $lm      = &mcp_survey_num($state->{'leader_minutes'}, 0, 0, undef);
	my $lgr     = &mcp_survey_num($state->{'leader_grants'}, 0, 0, undef);
	$now = &mcp_survey_num($now, 0, 0, undef);
	return $state unless $started > 0 && $turns > 0 && $last > 0;
	return $state unless $now > $last && ($now - $last) >= $mcp_survey_owner_turn_gap;
	# Fold the cycle's elapsed minutes into the lifetime spent total so an idle
	# rescue cannot erase used minutes from the overall minute ceiling.
	$spent += ($now - $started) / 60 if $started > 0 && $now > $started;
	return { turns => 0, started => 0, last => 0, intent => 'build', total => $total, spent => $spent, topups => $topups,
		grant_turns => 0, grant_minutes => 0, grants => $grants,
		leader_turns => $lt, leader_minutes => $lm, leader_grants => $lgr };
}

# An explicit owner turn: the person sent a new message (a new request or
# "go ahead/continue") and the thread relays it on the scope tool
# (owner_continue). It tops up the read cycle immediately without waiting for
# the idle gap, and extends the overall thread budget by one hard window
# (Turns per run / Minutes per run) - up to owner_topups_max top-ups per
# thread - so a long conversation keeps going across messages without an
# endless lifetime. The cycle's elapsed minutes fold into spent and the
# cumulative lifetime total turns and spent minutes carry; once the base cap
# and every owner top-up are spent, the owner starts a fresh thread (a new
# scope). The unattended-runaway backstop still holds within one unsupervised
# run (progress writes and the passive idle reset keep lifetime totals), and it
# is an explicit logged owner-turn signal, never a scratch/claim/spawn
# self-reset. Research and a fully fresh state are no-ops. Returns the same
# $state ref when nothing changes so the server can detect "unchanged".
sub mcp_survey_owner_grant {
	my ($state, $now, $limits) = @_;
	return $state unless ref $state eq 'HASH';
	my $intent = &mcp_survey_intent($state);
	return $state if $intent ne 'build';
	my $l = &mcp_survey_limits($limits);
	my $max_topups = $l->{'owner_topups_max'} // $mcp_survey_owner_topups;
	my $started = &mcp_survey_num($state->{'started'}, 0, 0, undef);
	my $turns   = &mcp_survey_num($state->{'turns'}, 0, 0, undef);
	my $last    = &mcp_survey_num($state->{'last'}, 0, 0, undef);
	my $total   = &mcp_survey_num($state->{'total'}, 0, 0, undef);
	my $spent   = &mcp_survey_num($state->{'spent'}, 0, 0, undef);
	my $topups  = &mcp_survey_num($state->{'topups'}, 0, 0, undef);
	my $grants  = &mcp_survey_num($state->{'grants'}, 0, 0, undef);
	my $lt      = &mcp_survey_num($state->{'leader_turns'}, 0, 0, undef);
	my $lm      = &mcp_survey_num($state->{'leader_minutes'}, 0, 0, undef);
	my $lgr     = &mcp_survey_num($state->{'leader_grants'}, 0, 0, undef);
	$now = &mcp_survey_num($now, 0, 0, undef);
	my $active_cycle = ($started > 0 && $turns > 0 && $last > 0);
	my $used_any = ($total > 0 || $spent > 0 || $topups > 0);
	# A fully fresh state has nothing to top up.
	return $state unless $active_cycle || $used_any;
	my $new_topups = $topups < $max_topups ? $topups + 1 : $topups;
	return $state if !$active_cycle && $new_topups == $topups;
	$spent += ($now - $started) / 60 if $active_cycle && $started > 0 && $now > $started;
	return {
		turns => 0, started => 0, last => 0, intent => 'build',
		total => $total, spent => $spent, topups => $new_topups,
		grant_turns => 0, grant_minutes => 0, grants => $grants,
		leader_turns => $lt, leader_minutes => $lm, leader_grants => $lgr,
	};
}

sub mcp_survey_turns_used {
	my ($state) = @_;
	return ref $state eq 'HASH' ? &mcp_survey_num($state->{'turns'}, 0, 0, undef) : 0;
}

sub mcp_survey_minutes_used {
	my ($state, $now) = @_;
	my $started = ref $state eq 'HASH' ? &mcp_survey_num($state->{'started'}, 0, 0, undef) : 0;
	$now = &mcp_survey_num($now, 0, 0, undef);
	return 0 if $started <= 0 || $now <= $started;
	return ($now - $started) / 60;
}

sub mcp_survey_total_turns_used {
	my ($state) = @_;
	return ref $state eq 'HASH' ? &mcp_survey_num($state->{'total'}, 0, 0, undef) : 0;
}

sub mcp_survey_total_minutes_used {
	my ($state, $now) = @_;
	my $spent = ref $state eq 'HASH' ? &mcp_survey_num($state->{'spent'}, 0, 0, undef) : 0;
	return $spent + &mcp_survey_minutes_used($state, $now);
}

# The thread's survey totals as one small hash for the landing task record:
# lifetime turns and minutes spent reading, the current cycle's turns, owner
# top-ups used and the declared intent. Pure.
sub mcp_survey_summary {
	my ($state, $now) = @_;
	my $min = &mcp_survey_total_minutes_used($state, $now);
	$min = 0 if $min < 0;
	return {
		turns => &mcp_survey_total_turns_used($state),
		minutes => int($min * 10 + 0.5) / 10,
		cycle_turns => &mcp_survey_turns_used($state),
		topups => ref $state eq 'HASH' ? &mcp_survey_num($state->{'topups'}, 0, 0, undef) : 0,
		leader_grants => ref $state eq 'HASH' ? &mcp_survey_num($state->{'leader_grants'}, 0, 0, undef) : 0,
		intent => &mcp_survey_intent($state),
	};
}

# Cycle limits with any self-granted survey allowance added: the base
# soft/hard thresholds plus the turns/minutes granted for this read cycle.
# The lifetime caps are unchanged, so a grant cannot raise the overall ceiling.
# Pure.
sub mcp_survey_cycle_limits {
	my ($state, $limits) = @_;
	return $limits if ref $limits eq 'HASH' && $limits->{'cycle_applied'};
	my $l = &mcp_survey_limits($limits);
	my $gt = ref $state eq 'HASH' ? &mcp_survey_num($state->{'grant_turns'}, 0, 0, undef) : 0;
	my $gm = ref $state eq 'HASH' ? &mcp_survey_num($state->{'grant_minutes'}, 0, 0, undef) : 0;
	my $lt = ref $state eq 'HASH' ? &mcp_survey_num($state->{'leader_turns'}, 0, 0, undef) : 0;
	my $lm = ref $state eq 'HASH' ? &mcp_survey_num($state->{'leader_minutes'}, 0, 0, undef) : 0;
	my %c = %{$l};
	$c{'turns_soft'} += $gt + $lt;
	$c{'turns_hard'} += $gt + $lt;
	$c{'minutes_soft'} += $gm + $lm;
	$c{'minutes_hard'} += $gm + $lm;
	$c{'turns_soft'} = $c{'turns_hard'} - 1 if $c{'turns_soft'} >= $c{'turns_hard'} && $c{'turns_hard'} > 1;
	$c{'minutes_soft'} = $c{'minutes_hard'} - 1 if $c{'minutes_soft'} >= $c{'minutes_hard'} && $c{'minutes_hard'} > 1;
	$c{'cycle_applied'} = 1;
	return \%c;
}

# The allowance a task's files justify: file count and code-index chunks (when
# supplied) scaled into extra turns and minutes, bounded to half a hard window.
# Phase 2's timing audit supplies the baseline these starting constants can be
# tuned from; a pure rule so a caller can show the recommendation before
# granting it. Pure.
sub mcp_survey_allowance_recommend {
	my ($limits, $breadth) = @_;
	my $l = &mcp_survey_limits($limits);
	$breadth = {} unless ref $breadth eq 'HASH';
	my $files = int(&mcp_survey_num($breadth->{'files'}, 0, 0, 200));
	my $chunks = int(&mcp_survey_num($breadth->{'chunks'}, 0, 0, 100000));
	my $half_t = int($l->{'turns_hard'} / 2);
	$half_t = 1 if $half_t < 1;
	my $half_m = int($l->{'minutes_hard'} / 2);
	$half_m = 1 if $half_m < 1;
	my $turns = 6 + 2 * $files + int($chunks / 25);
	my $minutes = 5 + $files + int($chunks / 60);
	$turns = $half_t if $turns > $half_t;
	$minutes = $half_m if $minutes > $half_m;
	$turns = 1 if $turns < 1;
	$minutes = 1 if $minutes < 1;
	return { turns => $turns + 0, minutes => $minutes + 0, files => $files + 0, chunks => $chunks + 0 };
}

# One agent-requested allowance for the current read cycle. Allowed only when
# the current effective hard limit is spent, at most agent_grants_max times per
# thread (default 2), and never past the thread's remaining lifetime turns or
# minutes (the grant adds to this cycle, not the lifetime cap). A research
# thread never refuses reads so it needs none. Returns a hash with ok, state,
# turns/minutes granted and the recommendation details; state is the same ref
# when refused. Pure.
sub mcp_survey_agent_grant {
	my ($state, $now, $limits, $breadth) = @_;
	my $l = &mcp_survey_limits($limits);
	my $st = ref $state eq 'HASH' ? $state : {};
	my $now_n = &mcp_survey_num($now, 0, 0, undef);
	if (&mcp_survey_intent($st) eq 'research') {
		return { ok => 0, state => $state, error => 'research thread: reads are never refused, so no survey allowance is needed' };
	}
	if (&mcp_survey_intent($st) eq 'leader') {
		return { ok => 0, state => $state, error => 'team leader: reads are exempt from the survey budget, so no survey allowance is needed' };
	}
	my $max = $l->{'agent_grants_max'} // $mcp_survey_agent_grants;
	my $used = int(&mcp_survey_num($st->{'grants'}, 0, 0, undef));
	my $gt = &mcp_survey_num($st->{'grant_turns'}, 0, 0, undef);
	my $gm = &mcp_survey_num($st->{'grant_minutes'}, 0, 0, undef);
	if (&mcp_survey_lifetime_spent($st, $l, $now_n)) {
		return { ok => 0, state => $state, error => 'overall survey budget spent: a survey allowance adds to the current read cycle only and cannot extend the lifetime cap - write with what you have, wait for a new owner message, or start a fresh thread' };
	}
	if ($used >= $max) {
		return { ok => 0, state => $state, error => "no agent survey allowance remains for this thread ($used of $max used): write with what you have and finish, or start a fresh thread" };
	}
	my $turns_used = &mcp_survey_turns_used($st);
	my $minutes_used = &mcp_survey_minutes_used($st, $now_n);
	my $cur_turns = $l->{'turns_hard'} + $gt + &mcp_survey_num($st->{'leader_turns'}, 0, 0, undef);
	my $cur_minutes = $l->{'minutes_hard'} + $gm + &mcp_survey_num($st->{'leader_minutes'}, 0, 0, undef);
	if ($turns_used < $cur_turns && $minutes_used < $cur_minutes) {
		my $tleft = $cur_turns - $turns_used;
		my $mleft = int($cur_minutes - $minutes_used + 0.999999);
		return { ok => 0, state => $state, remaining_turns => $tleft, remaining_minutes => $mleft,
			error => "the current survey allowance is not spent yet ($tleft turns and $mleft min left): use it, or write with what you have; request again only when it is spent" };
	}
	my $rec = &mcp_survey_allowance_recommend($l, $breadth);
	my $allow = &mcp_survey_lifetime_allowance($st, $l);
	my $total_turns = &mcp_survey_total_turns_used($st);
	my $total_minutes = &mcp_survey_total_minutes_used($st, $now_n);
	my $rem_turns = $allow->{'turns_hard'} - $total_turns;
	$rem_turns = 0 if $rem_turns < 0;
	my $rem_minutes = $allow->{'minutes_hard'} - $total_minutes;
	$rem_minutes = 0 if $rem_minutes < 0;
	my $grant_turns = $rec->{'turns'};
	$grant_turns = int($rem_turns) if $grant_turns > $rem_turns;
	my $grant_minutes = $rec->{'minutes'};
	$grant_minutes = int($rem_minutes) if $grant_minutes > $rem_minutes;
	if ($grant_turns <= 0 && $grant_minutes <= 0) {
		return { ok => 0, state => $state, error => 'no lifetime survey allowance remains to grant: write with what you have and finish, or start a fresh thread' };
	}
	my %new = %{$st};
	$new{'grant_turns'} = $gt + $grant_turns;
	$new{'grant_minutes'} = $gm + $grant_minutes;
	$new{'grants'} = $used + 1;
	return {
		ok => 1, state => \%new,
		turns => $grant_turns + 0, minutes => $grant_minutes + 0,
		recommended_turns => $rec->{'turns'}, recommended_minutes => $rec->{'minutes'},
		files => $rec->{'files'}, chunks => $rec->{'chunks'},
		grants => $used + 1, grants_max => $max, grants_left => $max - ($used + 1),
		total_turns => $total_turns, total_minutes => int($total_minutes * 10 + 0.5) / 10,
		lifetime_turns_hard => $allow->{'turns_hard'},
		lifetime_minutes_hard => $allow->{'minutes_hard'},
	};
}

# The overall (lifetime) allowance for a thread: the base four-times-hard cap
# plus one hard window for every owner top-up used, up to owner_topups_max,
# and the cumulative team-leader extension granted to this thread.
sub mcp_survey_lifetime_allowance {
	my ($state, $limits) = @_;
	my $l = &mcp_survey_limits($limits);
	my $max = $l->{'owner_topups_max'} // $mcp_survey_owner_topups;
	my $used = ref $state eq 'HASH' ? &mcp_survey_num($state->{'topups'}, 0, 0, undef) : 0;
	$used = $max if $used > $max;
	my $lt = ref $state eq 'HASH' ? &mcp_survey_num($state->{'leader_turns'}, 0, 0, undef) : 0;
	my $lm = ref $state eq 'HASH' ? &mcp_survey_num($state->{'leader_minutes'}, 0, 0, undef) : 0;
	return {
		turns_hard => $l->{'turns_total_hard'} + $used * $l->{'turns_hard'} + $lt,
		minutes_hard => $l->{'minutes_total_hard'} + $used * $l->{'minutes_hard'} + $lm,
		topups => $used,
		topups_max => $max,
		topups_left => $max - $used,
		leader_turns => $lt,
		leader_minutes => $lm,
	};
}

# One team-leader survey extension for this member thread: extends both the
# current read cycle and the thread's overall lifetime cap by the granted
# turns/minutes. Bounded per thread by leader_grants_max (default 4) and each
# grant is clamped to at most one hard window; a missing turns or minutes
# defaults to half a hard window. Research and leader threads need none.
# Returns ok, state, turns/minutes granted and the grants left; state is the
# same ref when refused. Pure.
sub mcp_survey_leader_grant {
	my ($state, $now, $limits, $turns, $minutes) = @_;
	my $l = &mcp_survey_limits($limits);
	my $st = ref $state eq 'HASH' ? $state : {};
	my $intent = &mcp_survey_intent($st);
	if ($intent eq 'research') {
		return { ok => 0, state => $state, error => 'research thread: reads are never refused, so no leader survey extension is needed' };
	}
	if ($intent eq 'leader') {
		return { ok => 0, state => $state, error => 'team leader: reads are exempt from the survey budget, so no leader survey extension is needed' };
	}
	my $max = $l->{'leader_grants_max'} // $mcp_survey_leader_grants;
	my $used = int(&mcp_survey_num($st->{'leader_grants'}, 0, 0, undef));
	if ($used >= $max) {
		return { ok => 0, state => $state, error => "no team-leader survey extension remains for this thread ($used of $max used): finish or start a fresh thread" };
	}
	my $def_t = int($l->{'turns_hard'} / 2);
	$def_t = 1 if $def_t < 1;
	my $def_m = int($l->{'minutes_hard'} / 2);
	$def_m = 1 if $def_m < 1;
	my $g_turns = defined $turns && !ref $turns && "$turns" =~ /^\d+$/ ? int($turns) : $def_t;
	my $g_minutes = defined $minutes && !ref $minutes && "$minutes" =~ /^\d+$/ ? int($minutes) : $def_m;
	$g_turns = 1 if $g_turns < 1;
	$g_minutes = 1 if $g_minutes < 1;
	$g_turns = $l->{'turns_hard'} if $g_turns > $l->{'turns_hard'};
	$g_minutes = $l->{'minutes_hard'} if $g_minutes > $l->{'minutes_hard'};
	my $lt = &mcp_survey_num($st->{'leader_turns'}, 0, 0, undef);
	my $lm = &mcp_survey_num($st->{'leader_minutes'}, 0, 0, undef);
	my %new = %{$st};
	$new{'leader_turns'} = $lt + $g_turns;
	$new{'leader_minutes'} = $lm + $g_minutes;
	$new{'leader_grants'} = $used + 1;
	return {
		ok => 1, state => \%new,
		turns => $g_turns + 0, minutes => $g_minutes + 0,
		grants => $used + 1, grants_max => $max, grants_left => $max - ($used + 1),
		leader_turns => $lt + $g_turns + 0, leader_minutes => $lm + $g_minutes + 0,
	};
}

# True when the lifetime ceiling is reached: progress cannot clear total/spent,
# so a write no longer reopens reads past it; an owner top-up raises the cap.
sub mcp_survey_lifetime_spent {
	my ($state, $limits, $now) = @_;
	my $a = &mcp_survey_lifetime_allowance($state, $limits);
	return 1 if &mcp_survey_total_turns_used($state) >= $a->{'turns_hard'};
	return 1 if &mcp_survey_total_minutes_used($state, $now) >= $a->{'minutes_hard'};
	return 0;
}

# 'research' never refuses; otherwise 'hard' at either hard limit or the
# lifetime ceiling, 'soft' at either cycle soft limit, 'ok' below both.
sub mcp_survey_verdict {
	my ($state, $limits, $now) = @_;
	my $l = &mcp_survey_cycle_limits($state, $limits);
	my $intent = &mcp_survey_intent($state);
	return $intent if $intent eq 'research' || $intent eq 'leader';
	my $turns = &mcp_survey_turns_used($state);
	my $min = &mcp_survey_minutes_used($state, $now);
	return 'hard' if $turns >= $l->{'turns_hard'} || $min >= $l->{'minutes_hard'};
	return 'hard' if &mcp_survey_lifetime_spent($state, $l, $now);
	return 'soft' if $turns >= $l->{'turns_soft'} || $min >= $l->{'minutes_soft'};
	return 'ok';
}

# The line appended to every read/run tool answer: the turns and minutes left
# before a write is required, and what to do in the last stretch.
sub mcp_survey_note {
	my ($state, $limits, $now) = @_;
	my $l = &mcp_survey_cycle_limits($state, $limits);
	my $turns = &mcp_survey_turns_used($state);
	my $min = &mcp_survey_minutes_used($state, $now);
	my $tleft = $l->{'turns_hard'} - $turns;
	$tleft = 0 if $tleft < 0;
	my $mleft = $l->{'minutes_hard'} - $min;
	$mleft = 0 if $mleft < 0;
	$mleft = int($mleft + 0.999999);
	if (&mcp_survey_intent($state) eq 'research') {
		return "Survey (research): $turns turns and " . sprintf('%.0f', $min)
			. " min surveyed; no write is required on a research thread"
			. " (a changed write to a tracked or new file still resets the cycle).";
	}
	if (&mcp_survey_intent($state) eq 'leader') {
		return "Survey (leader): $turns turns and " . sprintf('%.0f', $min)
			. " min surveyed; team leads are exempt from the survey budget"
			. " - no write is required and reads stay open while you watch your team.";
	}
	my $v = &mcp_survey_verdict($state, $l, $now);
	if ($v eq 'hard') {
		if (&mcp_survey_lifetime_spent($state, $l, $now)) {
			my $a = &mcp_survey_lifetime_allowance($state, $l);
			my $tail = $a->{'topups_left'} > 0
				? "a write no longer reopens reads - write with what you have and finish, or a new owner message can top up the overall budget (" . $a->{'topups_left'} . " left)."
				: "a write no longer reopens reads and every owner top-up is used - write with what you have and finish, or start a fresh thread.";
			return "Survey budget spent for this thread: "
				. &mcp_survey_total_turns_used($state) . " turns and "
				. sprintf('%.0f', &mcp_survey_total_minutes_used($state, $now))
				. " min across writes (cap " . $a->{'turns_hard'} . " turns / " . $a->{'minutes_hard'} . " min); " . $tail;
		}
		return "Survey budget spent: $turns turns and " . sprintf('%.0f', $min)
			. " min without a write; read-only and run tools are closed until you write a changed tracked or new file (a checkpoint or scratch write does not count).";
	}
	if ($v eq 'soft') {
		return "Survey low: $tleft turns and $mleft min left before a write is required"
			. " - write with what you have now (or say what is still missing);"
			. " a changed write to a tracked or new file resets it.";
	}
	return "Survey: $tleft turns and $mleft min left before a write is required"
		. " (a changed write to a tracked or new file resets it; scratch writes do not).";
}

# The refusal shown when a read/run call arrives past a hard limit. Empty below
# it. Names the numbers, what resets the budget, and the research declaration.
sub mcp_survey_refusal {
	my ($state, $limits, $now) = @_;
	return '' unless &mcp_survey_verdict($state, $limits, $now) eq 'hard';
	if (&mcp_survey_lifetime_spent($state, $limits, $now)) {
		my $a = &mcp_survey_lifetime_allowance($state, $limits);
		my $l = &mcp_survey_limits($limits);
		my $head = 'refused: this thread has spent its overall survey budget ('
			. &mcp_survey_total_turns_used($state) . ' turns and '
			. sprintf('%.0f', &mcp_survey_total_minutes_used($state, $now))
			. ' min across writes; cap ' . $a->{'turns_hard'} . ' turns / ' . $a->{'minutes_hard'} . ' min).';
		if ($a->{'topups_left'} > 0) {
			return $head . ' A new owner message extends the overall budget by one window ('
				. $l->{'turns_hard'} . ' turns / ' . $l->{'minutes_hard'} . ' min; '
				. $a->{'topups_left'} . ' top-ups left): if the owner just sent one, call jawnos_privacy_scope with your scope id and owner_continue true to record the owner turn and extend the budget, then retry; otherwise write with what you have and finish, or start a fresh thread.';
		}
		return $head . ' Every owner top-up is used, so a new message no longer extends it: write with what you have and finish, or start a fresh thread.';
	}
	my $turns = &mcp_survey_turns_used($state);
	my $min = &mcp_survey_minutes_used($state, $now);
	my $max_grants = &mcp_survey_limits($limits)->{'agent_grants_max'} // $mcp_survey_agent_grants;
	my $grants_used = ref $state eq 'HASH' ? int(&mcp_survey_num($state->{'grants'}, 0, 0, undef)) : 0;
	my $allowance = ($max_grants > 0 && $grants_used < $max_grants)
		? ' You may request a bounded survey allowance with jawnos_survey (a reason and the files you are touching); it adds to this read cycle only and never extends the overall cap.'
		: '';
	return 'refused: survey budget spent (' . $turns . ' turns and ' . sprintf('%.0f', $min)
		. ' min without a write). Read-only and run tools are closed until you write a changed'
		. ' tracked or new file (a checkpoint or gitignored scratch write does not count); write with'
		. ' what you have, or say what is still missing. If the owner just sent a new message telling you to go ahead or continue, call jawnos_privacy_scope with your scope id and owner_continue true to record the owner turn, reopen the read cycle and extend the overall budget by one window while top-ups remain, then retry. If this thread is research only (no'
		. ' build was asked for), call jawnos_privacy_scope with intent "research" to keep reading.' . $allowance;
}

# What a write, patch, cat or claim says back is covered by the reset; a repeat of a
# read the thread already answered twice is refused by request fingerprint.
# The key is the tool name and its arguments (without scope), canonically
# encoded; an empty string means the call is not repeat-tracked (writes, the
# scope and clock tools, and a job wait, which repeats by design). Pure.
sub mcp_survey_repeat_key {
	my ($tool, $args) = @_;
	return '' unless &mcp_survey_tool_kind($tool, $args) eq 'read';
	my %a = ref $args eq 'HASH' ? %{$args} : ();
	delete $a{'scope'};
	return '' if defined $tool && $tool eq 'jawnos_run' && defined $a{'job'};
	my $key = eval { JSON::PP->new->canonical->encode(\%a) };
	return '' unless defined $key && length $key;
	return $tool . "\0" . $key;
}

# The records are a list of [count, key] pairs, oldest first. A repeat is
# refused once the key has been answered twice already (count >= 2), so a read
# after an outside change still gets a second look while a loop is cut short.
sub mcp_survey_repeat_count {
	my ($seen, $key) = @_;
	return 0 unless ref $seen eq 'ARRAY' && defined $key && !ref $key && length $key;
	for my $row (@{$seen}) {
		next unless ref $row eq 'ARRAY' && defined $row->[1] && $row->[1] eq $key;
		return &mcp_survey_num($row->[0], 0, 0, undef);
	}
	return 0;
}

sub mcp_survey_repeat_record {
	my ($seen, $key, $cap) = @_;
	my @rows = ref $seen eq 'ARRAY'
		? map { [ &mcp_survey_num($_->[0], 0, 0, undef), "$_->[1]" ] }
			grep { ref $_ eq 'ARRAY' && defined $_->[1] } @{$seen}
		: ();
	$cap = &mcp_survey_num($cap, 60, 1, 500);
	return [] unless defined $key && !ref $key && length $key;
	my @next;
	my $hit = 0;
	for my $row (@rows) {
		if ($row->[1] eq $key) {
			push @next, [ $row->[0] + 1, $key ];
			$hit = 1;
			next;
		}
		push @next, $row;
	}
	push @next, [ 1, $key ] unless $hit;
	@next = @next[ scalar(@next) - $cap .. $#next ] if scalar(@next) > $cap;
	return \@next;
}

sub mcp_survey_repeat_refusal {
	my ($count, $tool, $intent) = @_;
	$count = &mcp_survey_num($count, 0, 0, undef);
	return '' if $count < 2;
	return '' if defined $intent && !ref $intent && "$intent" eq 'leader';
	my $what = defined $tool && !ref $tool && length $tool ? " ($tool)" : '';
	my $ask = (defined $intent && !ref $intent && "$intent" eq 'research')
		? 'change the request or stop and answer with what you have.'
		: 'write with what you have, change the request, or stop and say what is still missing.';
	return "refused: this is the same request this thread already answered $count times$what;"
		. " the answer will not change - $ask";
}

# The line a read without a scope carries: the budget is keyed by the thread
# scope, so an unscoped call is not counted or refused (mcp_survey_begin in
# the server) instead of sharing one process-wide bucket across threads.
sub mcp_survey_unscoped_note {
	return 'Survey: no scope on this call - it is not counted; call jawnos_privacy_scope'
		. ' once for this thread and pass its scope on every call so the survey budget'
		. ' is tracked per thread.';
}

1;
