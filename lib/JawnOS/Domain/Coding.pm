#!/usr/bin/perl
package subs;

# The Coding agent's background run.
# (Index module: first contiguous range of Coding subs; the rest live in
# Coding2.pm, mapped in lib/JawnOS/Domain/Loader.pm.)
#
# A run used to be one blocking request: the browser held the connection while
# the model, the tools and the git routine ran, so a reload, a tree restart or
# the agent's own "restart" step killed the answer it had already earned. It is
# a Minion job now, on its own `coding` queue, and perl/Coding.pl consumes that
# queue from a process the master starts and leaves alone across a tree restart.
#
# The job row is Minion's; the run the panel watches is a per-device setting
# (`coding_run_<id>`), written after every step. That is what lets a re-opened
# page reattach to a run that is still going, and read the finished one without
# the browser having been present for it.
#
# The heavy lifting stays where it was: Manager::coding_execute (the checked
# toolset), Manager::coding_system_prompt (the prompt plus AGENTS.md) and
# Manager::coding_conversation_*. The worker boots the app before it runs a
# job, so those helpers are there; a test that only exercises the job record
# does not need them.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;

use Mojo::JSON qw(decode_json encode_json);
use Minion;
use MIME::Base64 ();
use File::Temp ();
use File::Path ();
use Digest::SHA ();
use POSIX ();
use Cwd ();
use IO::Handle ();
use Time::HiRes ();
use JawnOS::Platform::Process ();
our $coding_approve_poll;
our $coding_approve_timeout;
our $coding_conversation_repo;
our $coding_conversation_slug;
our $coding_diff_view_bytes;
our $coding_git_run;
our $coding_ping_seconds;
our $coding_push_delta_max;
our %coding_push_steps_sent;

# The coding queue is its own SQLite file, not the tree's minion.db unless
# the jawnql backend is selected (below). The master wipes ~/.president on a
# reload (that is how the tree gets a clean run state), and a queued coding
# run must not be part of what that clears. Both the web process (enqueue,
# poll) and perl/Coding.pl (consume) open this one.
our $coding_minion;

sub coding_minion {
	unless ($coding_minion) {
		# Backend selection mirrors Archive.pm minion_grabber (slice 9): the
		# misc/minion_backend setting or JAWNOS_MINION_BACKEND picks 'jawnql',
		# else the house database_engine (misc/database_engine setting or
		# JAWNOS_DATABASE_ENGINE) when it is 'jawnql'; anything else stays on
		# the coding-queue.db SQLite file. The jawnql socket is the
		# misc/minion_jawnql_socket setting or JAWNQL_SOCKET.
		my $engine = eval { &setting_grabber({ app => 'misc', setting => 'minion_backend' }) };
		$engine = $ENV{'JAWNOS_MINION_BACKEND'}
			if (!defined $engine || !length "$engine") && defined $ENV{'JAWNOS_MINION_BACKEND'};
		if (!defined $engine || !length "$engine") {
			my $house = eval { &setting_grabber({ app => 'misc', setting => 'database_engine' }) };
			$engine = $house if defined $house && lc("$house") eq 'jawnql';
		}
		$engine = $ENV{'JAWNOS_DATABASE_ENGINE'}
			if (!defined $engine || !length "$engine") && defined $ENV{'JAWNOS_DATABASE_ENGINE'};
		$engine = lc(defined $engine ? "$engine" : '');
		my $dir = &subs::home('~/.president');
		if ($engine eq 'jawnql') {
			eval { require Minion::Backend::JawnQL };
			my $socket = eval { &setting_grabber({ app => 'misc', setting => 'minion_jawnql_socket' }) };
			$socket = $ENV{'JAWNQL_SOCKET'}
				if (!defined $socket || !length "$socket") && defined $ENV{'JAWNQL_SOCKET'};
			$coding_minion = (defined $socket && length "$socket")
				? Minion->new(JawnQL => socket => "$socket")
				: Minion->new(JawnQL => db => 'jawnql');
		}
		else {
			$coding_minion = Minion->new(SQLite => $dir . '/coding-queue.db');
		}
		$coding_minion->add_task(coding_run => \&coding_run_job);
	}
	return $coding_minion;
}

# How much of a tool's answer the panel keeps. The model still sees all of it;
# this is the step list a person reads, so a 40 KB file dump is trimmed here.
our $coding_step_view_bytes = 1200;

# How much of the model's reasoning the panel keeps beside a step.
our $coding_reasoning_view_bytes = 4000;

# The number of model turns one run gets. A full fix, scoped test and landing
# needs more than the old request's twelve; the Plat coding rows can choose any
# number in the clamped range below.
our $coding_run_turns = 60;

# The configured turn budget: Configure -> Plat -> Coding -> Turns per run. A
# missing, empty or non-numeric value uses the default, and the low/high ends are
# clamped so a typo cannot make a run tiny or unbounded.
sub coding_run_turn_max {
	my $n = &subs::setting_grabber({ app => 'mail', setting => 'coding_turns' });
	return $coding_run_turns unless defined $n && "$n" =~ /^\d+$/;
	$n = $n + 0;
	return 8 if $n < 8;
	# The high end is 300: a run that has not written anything by then is
	# surveying, and a larger budget only pays for more of the same.
	return 300 if $n > 300;
	return $n;
}

# The wall-clock budget for one run: Configure -> Plat -> Coding -> Minutes per
# run. A missing, empty or non-numeric value uses the default thirty minutes,
# and the ends are clamped so a typo cannot make a run tiny or unbounded.
our $coding_run_minutes = 30;
our $coding_run_minutes_min = 1;
our $coding_run_minutes_max = 240;

sub coding_run_minutes_setting {
	my $n = &subs::setting_grabber({ app => 'mail', setting => 'coding_run_minutes' });
	return $coding_run_minutes unless defined $n && "$n" =~ /^\d+$/;
	$n = $n + 0;
	return $coding_run_minutes_min if $n < $coding_run_minutes_min;
	return $coding_run_minutes_max if $n > $coding_run_minutes_max;
	return $n;
}

sub coding_run_wall_seconds {
	return &coding_run_minutes_setting() * 60;
}

# The lifetime caps across progress resets, mirroring the MCP thread's survey
# budget (McpSurvey): a changed write resets the cycle's turns and wall clock,
# and the lifetime cap is four times the cycle (Turns per run and Minutes per
# run), so a long job that keeps writing is not cut off mid-work while a run
# that never finishes still stops. Pure settings reads.
our $coding_budget_lifetime_mult = 4;

sub coding_run_turn_lifetime {
	return &coding_run_turn_max() * $coding_budget_lifetime_mult;
}

sub coding_run_wall_lifetime_seconds {
	return &coding_run_wall_seconds() * $coding_budget_lifetime_mult;
}

# The instruction beside the history names the turn and its budget. A model
# cannot manage a budget it cannot see: past the halfway mark it is told to
# write with what it has and finish, rather than survey the tree for another
# turn. Pure, so the wording is tested without a run.
sub coding_turn_note {
	my ($turn, $turn_max, $total, $total_max) = @_;
	$turn = (defined $turn && "$turn" =~ /^\d+$/) ? $turn + 0 : 0;
	$turn_max = (defined $turn_max && "$turn_max" =~ /^\d+$/) ? $turn_max + 0 : 0;
	return '' unless $turn > 0 && $turn_max > 0;
	my $note = "Turn $turn of $turn_max.";
	if ($turn > $turn_max) {
		$note .= " The turn budget for this cycle is spent: write or patch with what"
			. " you have now; a changed write resets the turn and time budget, reads"
			. " are closed until then.";
	}
	elsif ($turn * 2 > $turn_max) {
		$note .= " You are past half the turn budget: write what you have now"
			. " (patch, test, bump, commit, land). Do not survey further; if"
			. " something is still missing, say what it is and stop.";
	}
	if (defined $total && "$total" =~ /^\d+$/ && defined $total_max && "$total_max" =~ /^\d+$/ && $total_max > 0) {
		$note .= " Run total: $total of $total_max turns.";
	}
	return $note;
}

# The wall-clock line the instruction carries beside the turn count. A model
# cannot manage a deadline it cannot see either: it always knows the time left,
# and past half the time budget it is told to write and finish this run.
sub coding_wall_note {
	my ($left, $budget, $total_left, $total_budget) = @_;
	$left = (defined $left && "$left" =~ /^-?\d+(?:\.\d+)?$/) ? $left + 0 : 0;
	$budget = (defined $budget && "$budget" =~ /^\d+$/) ? $budget + 0 : 0;
	return '' unless $budget > 0;
	my $budget_m = int(($budget + 59) / 60);
	my $note;
	if ($left <= 0) {
		$note = "Time left in this run: 0m of ${budget_m}m."
			. " The time budget for this cycle is spent: write or patch with what"
			. " you have now; a changed write resets the turn and time budget, reads"
			. " are closed until then.";
	}
	else {
		my $left_m = int(($left + 59) / 60);
		$left_m = 1 if $left_m < 1;
		$note = "Time left in this run: ${left_m}m of ${budget_m}m.";
		if ($left * 2 <= $budget) {
			$note .= " You are past half the time budget: write what you have now"
				. " and finish this run; do not survey further.";
		}
	}
	if (defined $total_left && "$total_left" =~ /^-?\d+(?:\.\d+)?$/
		&& defined $total_budget && "$total_budget" =~ /^\d+$/ && $total_budget > 0) {
		my $tl = int(($total_left + 59) / 60);
		$tl = 0 if $tl < 0;
		my $tb = int(($total_budget + 59) / 60);
		$note .= " Run total: ${tl}m of ${tb}m left.";
	}
	return $note;
}

# What a run that spent its wall-clock budget without finishing says. One
# wording for the loop stop and the foot check.
sub coding_wall_stop_text {
	my ($seconds) = @_;
	$seconds = (defined $seconds && "$seconds" =~ /^\d+$/ && $seconds > 0)
		? $seconds + 0 : &coding_run_wall_seconds();
	my $m = int(($seconds + 59) / 60);
	$m = 1 if $m < 1;
	return "the run used its ${m}-minute wall-clock budget without finishing; the worktree may hold a partial change";
}

# What a run that spent its lifetime wall-clock cap across write resets says.
sub coding_wall_lifetime_stop_text {
	my ($seconds) = @_;
	$seconds = (defined $seconds && "$seconds" =~ /^\d+$/ && $seconds > 0)
		? $seconds + 0 : &coding_run_wall_lifetime_seconds();
	my $m = int(($seconds + 59) / 60);
	$m = 1 if $m < 1;
	return "the run used its ${m}-minute lifetime wall-clock budget across writes without finishing; the worktree may hold a partial change";
}

# What a run that spent its lifetime turn cap across write resets says.
sub coding_turn_lifetime_stop_text {
	my ($turns) = @_;
	$turns = (defined $turns && "$turns" =~ /^\d+$/ && $turns > 0)
		? $turns + 0 : &coding_run_turn_lifetime();
	return "the run used its $turns-turn lifetime budget across writes without finishing; the worktree may hold a partial change";
}

# The refusal when the cycle budget is spent (turns or wall) and the model asks
# for a look instead of a write: the MCP thread's hard survey refusal, worded
# for the Coding run. Write/patch/cat write, bump, commit, land, say, done,
# test and a wait are still allowed (coding_action_cycle_ok). Pure.
sub coding_cycle_refusal {
	my ($turns, $turn_max, $left, $budget) = @_;
	$turns = (defined $turns && "$turns" =~ /^\d+$/) ? $turns + 0 : 0;
	$turn_max = (defined $turn_max && "$turn_max" =~ /^\d+$/) ? $turn_max + 0 : 0;
	$budget = (defined $budget && "$budget" =~ /^\d+$/) ? $budget + 0 : 0;
	my $why = $turn_max > 0 && $turns > $turn_max
		? "the $turn_max-turn budget"
		: "the " . (int(($budget + 59) / 60) || 1) . "-minute wall-clock budget";
	return "refused: $why for this cycle is spent. Read-only actions (including terminal)"
		. " are closed until you write a changed tracked or new file; write or patch with"
		. " what you have, or reply done and say what is still missing.";
}

# An action still allowed when the run's cycle budget is spent: a progress write
# (which resets the cycle), a final answer, or an exempt test/land/wait. The
# MCP thread's hard survey limit likewise refuses reads but lets a changed write
# reset the cycle. Pure.
sub coding_action_cycle_ok {
	my ($action) = @_;
	return 0 unless ref $action eq 'HASH';
	return 1 if &coding_action_progress($action, undef);
	my $verb = $action->{'action'} // '';
	$verb = '' if ref $verb;
	return 1 if $verb eq 'say' || $verb eq 'done' || $verb eq 'goodbye';
	return 1 if $verb eq 'test' || $verb eq 'land';
	return 1 if &coding_action_wait($action);
	return 0;
}

# Clip a model call's timeouts to the run's remaining wall budget. The role
# default is 600s; a call that starts near the deadline must not outlive it by
# that whole ceiling.
sub coding_wall_model_opt {
	my ($opt, $deadline) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	$deadline = (defined $deadline && !ref $deadline && "$deadline" =~ /^\d+(?:\.\d+)?$/) ? $deadline + 0 : 0;
	return $opt unless $deadline > 0;
	my $left = $deadline - time();
	return $opt if $left <= 0;
	my %copy = %$opt;
	my $cap = int($left);
	$cap = 1 if $cap < 1;
	$copy{'request_timeout'} = $cap if !defined $copy{'request_timeout'} || $copy{'request_timeout'} > $cap;
	$copy{'inactivity_timeout'} = $cap if !defined $copy{'inactivity_timeout'} || $copy{'inactivity_timeout'} > $cap;
	return \%copy;
}

# The survey budget for a write task: turns that only read do not change the
# tree, so a model can survey forever without doing the work. After this many
# read-only turns the instruction says to stop and write; at the hard limit a
# read-only reply is refused. A write, patch, cat write/append, bump or commit
# resets it, so the agent can survey again to check a change it made. cat in
# read mode is a look like read and NEVER counts as progress.
our $coding_survey_soft = 6;
our $coding_survey_hard = 12;

sub coding_survey_note {
	my ($read_turns, $soft, $hard) = @_;
	$read_turns = (defined $read_turns && "$read_turns" =~ /^\d+$/) ? $read_turns + 0 : 0;
	$soft = (defined $soft && "$soft" =~ /^\d+$/) ? $soft + 0 : $coding_survey_soft;
	$soft = 0 if $soft < 0;
	$hard = (defined $hard && "$hard" =~ /^\d+$/) ? $hard + 0 : $coding_survey_hard;
	$hard = $soft + 1 if $hard <= $soft;
	return 'Survey: team leader (status: leader) - exempt from the survey budget;'
		. ' reads stay open without a write while you watch your team.'
		if $hard >= 99_000;
	return '' if $read_turns < $soft;
	if ($read_turns >= $hard) {
		return "Survey budget spent: $read_turns turns without a write. Read-only"
			. " replies (a batch, a terminal survey, a read) are refused now;"
			. " write or patch with what you have, or answer done and say what"
			. " is still missing.";
	}
	return "You have spent $read_turns turns reading without writing. Stop the"
		. " broad survey: at most one more targeted read (a terminal survey"
		. " counts as a read), then write or patch with what you have.";
}

# The survey budget for one conversation: its own soft/hard settings first,
# then the mail app's, then 6/12. Clamped so a typo cannot fail every write
# task at once or let a run survey without bound. Any failure is the default.
sub coding_survey_limits {
	my ($conversation) = @_;
	my ($soft, $hard) = (6, 12);
	# A Coding thread whose agent holds a team leader seat is exempt from the
	# survey budget: a lead writes nothing, it watches its team and answers the
	# writers, so its read streak is never capped.
	my $leads = eval {
		my $scope = &coding_privacy_scope($conversation);
		my $agent = &coding_claim_agent($scope);
		my $common = &subs::claim_message_common_dir(
			(defined $subs::coding_repo_override && length $subs::coding_repo_override)
				? $subs::coding_repo_override : &subs::coding_repo());
		length($agent || '') && length($common || '')
			&& ($_subs_provides->('agent_team_agent_leads'))
			&& length(&subs::agent_team_agent_leads($common, $agent));
	};
	return (99_999, 99_999) if $leads;
	my $ok = eval {
		my $name = &coding_conversation_key($conversation);
		my $pick = sub {
			my ($per_conv, $mail_name) = @_;
			my $clean = sub {
				my ($v) = @_;
				return undef if !defined $v || ref $v;
				$v = "$v";
				$v =~ s/^\s+|\s+$//g;
				return $v =~ /^\d+$/ ? $v + 0 : undef;
			};
			my $v = $clean->(&coding_conv_setting($per_conv, $name));
			$v = $clean->(&subs::setting_grabber({ app => 'mail', setting => $mail_name }))
				unless defined $v;
			return $v;
		};
		my $soft_v = $pick->('coding_survey_soft_', 'coding_survey_soft');
		my $hard_v = $pick->('coding_survey_hard_', 'coding_survey_hard');
		# Defaults follow the MCP thread's survey budget (40 percent soft, hard
		# at Turns per run): a coding run that has not written after that many
		# reads is told to write, on the same numbers as the Zed MCP thread.
		my $turn_max = &coding_run_turn_max();
		my $soft_d = int($turn_max * 2 / 5);
		$soft_d = 1 if $soft_d < 1;
		my $hard_d = $turn_max;
		$soft = defined $soft_v ? $soft_v : $soft_d;
		$hard = defined $hard_v ? $hard_v : $hard_d;
		$soft = 0 if $soft < 0;
		$soft = 120 if $soft > 120;
		$hard = $soft + 1 if $hard <= $soft;
		$hard = 300 if $hard > 300;
		1;
	};
	return (6, 12) unless $ok;
	return ($soft, $hard);
}

# Whether a shell command only looks around, rather than running a check or
# changing something. A write/check token wins over a read token: `cat x`
# surveys, `cargo test` and `make x >log` do not, and neither is refused or
# counted as a read by the survey budget. Pure.
sub coding_terminal_read_only {
	my ($command) = @_;
	return 0 if !defined $command || ref $command;
	my $cmd = "$command";
	return 0 unless length $cmd;
	return 0 if $cmd =~ /\b(?:test|prove|make|cargo|gradle|pio|build|commit|land|patch|bump|mv|cp|rm|chmod|tee)\b/;
	return 0 if index($cmd, '>') >= 0;
	return 0 if $cmd =~ /\bsed\s+-\w*i\w*(?:\s|$)/;
	return 0 if $cmd =~ m{scripts/run_tests} || $cmd =~ /\brun_tests\b/;
	return 0 if $cmd =~ /\b(?:agent_land|land_enqueue)\b/;
	return 1 if $cmd =~ /\b(?:cat|grep|rg|head|tail|ls|find|wc|stat|file|echo)\b/;
	return 1 if $cmd =~ /\bsed\s+-n(?:\s|$)/;
	return 1 if $cmd =~ /\bgit\s+(?:log|show|diff|status|blame)\b/;
	return 1 if $cmd =~ /\bperl\s+(?:-I\s*\S+\s+)*-c(?:\s|$)/;
	return 1 if $cmd =~ /where\.pl|tests_for|agent_help|code_index/;
	return 0;
}

# A reply that only looks: a read verb, a read-only batch (every item a look,
# including a survey-shaped terminal command), a cat in read mode, or a
# read-scope subagent. run and test are checks, not reads: they are not refused,
# but they do not reset the survey budget either.
our @CODING_SURVEY_READ_VERBS = qw(list read media grep git tests_for locate help sql web_search web_fetch semantic screen webui);
sub coding_action_read_only {
	my ($action) = @_;
	return 0 unless ref $action eq 'HASH';
	if (ref $action->{'actions'} eq 'ARRAY') {
		return 0 unless @{ $action->{'actions'} };
		foreach my $item (@{ $action->{'actions'} }) {
			return 0 unless &coding_action_read_only($item);
		}
		return 1;
	}
	my $verb = $action->{'action'} // '';
	$verb = '' if ref $verb;
	return &coding_terminal_read_only($action->{'command'} // '') if $verb eq 'terminal';
	if ($verb eq 'agent') {
		my $scope = $action->{'scope'} // 'read';
		$scope = '' if ref $scope;
		return $scope eq 'write' ? 0 : 1;
	}
	if ($verb eq 'cat') {
		# cat read mode is a look; cat write/append is not.
		my $mode = (defined $action->{'mode'} && !ref $action->{'mode'}) ? lc "$action->{'mode'}" : 'read';
		return $mode eq 'read' ? 1 : 0;
	}
	my %read = map { $_ => 1 } @CODING_SURVEY_READ_VERBS;
	return $read{$verb} ? 1 : 0;
}

# A team wait action: the Coding agent sitting for a team message (team wait,
# receive with wait, peasant await/park_and_wait). Waiting is idle time, not
# work on the tree, so the run refunds the turn and adds the wall time back
# (Coding2's refund block and Part29's wall-deadline exemption) and the wait is
# not clipped to the wall deadline. A plain receive, list or status is not a
# wait. Pure.
sub coding_action_wait {
	my ($action) = @_;
	return 0 unless ref $action eq 'HASH';
	return 0 if ref $action->{'actions'} eq 'ARRAY';
	my $verb = $action->{'action'} // '';
	$verb = '' if ref $verb;
	return 0 unless $verb eq 'team';
	my $do = (defined $action->{'do'} && !ref $action->{'do'}) ? lc "$action->{'do'}" : 'list';
	return 1 if $do eq 'wait';
	return 1 if $do eq 'receive' && defined $action->{'wait'} && !ref $action->{'wait'};
	if ($do eq 'peasant') {
		my $op = (defined $action->{'op'} && !ref $action->{'op'}) ? lc "$action->{'op'}" : 'list';
		return ($op eq 'await' || $op eq 'park_and_wait') ? 1 : 0;
	}
	return 0;
}

# The most wall seconds of team waiting one run refunds in total: a leader that
# waits out long silences must not hold the run open forever, so past this cap a
# wait counts against the run's wall budget like any other tool. Pure.
our $coding_wait_refund_cap = 1800;
sub coding_wait_refund {
	my ($elapsed, $used, $cap) = @_;
	$elapsed = (defined $elapsed && "$elapsed" =~ /^\d+(?:\.\d+)?$/ && $elapsed > 0) ? $elapsed + 0 : 0;
	$used = (defined $used && "$used" =~ /^\d+(?:\.\d+)?$/ && $used > 0) ? $used + 0 : 0;
	$cap = (defined $cap && "$cap" =~ /^\d+(?:\.\d+)?$/ && $cap >= 0) ? $cap + 0 : $coding_wait_refund_cap;
	my $room = $cap - $used;
	$room = 0 if $room < 0;
	return $elapsed < $room ? $elapsed : $room;
}

# Where a write or patch points: the top-level path plus any per-hunk paths.
# Pure.
sub coding_action_paths {
	my ($action) = @_;
	my @p;
	push @p, $action->{'path'} if defined $action->{'path'} && !ref $action->{'path'};
	if (ref $action->{'patches'} eq 'ARRAY') {
		for my $h (@{ $action->{'patches'} }) {
			push @p, $h->{'path'} if ref $h eq 'HASH' && defined $h->{'path'} && !ref $h->{'path'};
		}
	}
	return @p;
}

# A path that is gitignored scratch or outside the tree: a write there does not
# change the tracked work, so it must not reset the survey budget. Covers the
# .shots/ checkpoint and conventional build/temp locations; a path inside a
# linked worktree (.worktrees/<task>/...) is real work and returns 0. Pure.
sub coding_path_scratch {
	my ($path) = @_;
	return 0 unless defined $path && !ref $path && length $path;
	my $p = "$path";
	$p =~ s{\\}{/}g;
	$p =~ s{^\./}{};
	return 1 if $p =~ m{(?:^|/)\.shots(?:/|$)};
	return 1 if $p =~ m{(?:^|/)\.pio(?:/|$)};
	return 1 if $p =~ m{(?:^|/)node_modules(?:/|$)};
	return 1 if $p =~ m{^/(?:tmp|var/tmp)/};
	return 0;
}

# A turn that changes the tree (or ships it) resets the survey budget. A refused
# or rolled-back write or patch does not (it changed nothing), and neither does a
# no-op write (`no change`) or a write to a gitignored scratch/checkpoint path:
# those count as an ordinary turn. A cat in read mode is explicit bookkeeping: it
# is a look, never progress, even on a tracked path; cat write/append counts like
# write. A new (untracked) file in a worktree is the work and does count, and a
# batch counts when any item is a progress action. A write-scope subagent is
# delegation, not a tracked write by this turn. Pure.
sub coding_action_progress {
	my ($action, $obs) = @_;
	return 0 unless ref $action eq 'HASH';
	return 0 if defined $obs && $obs =~ /^(?:refused:|no change\b)/;
	return 0 if defined $obs && $obs =~ /batch rolled back/;
	if (ref $action->{'actions'} eq 'ARRAY') {
		foreach my $item (@{ $action->{'actions'} }) {
			return 1 if &coding_action_progress($item, undef);
		}
		return 0;
	}
	my $verb = $action->{'action'} // '';
	$verb = '' if ref $verb;
	if ($verb eq 'cat') {
		my $mode = (defined $action->{'mode'} && !ref $action->{'mode'}) ? lc "$action->{'mode'}" : 'read';
		return 0 unless $mode eq 'write' || $mode eq 'append';
	}
	if ($verb eq 'write' || $verb eq 'patch' || $verb eq 'cat') {
		my @paths = &coding_action_paths($action);
		return 0 if @paths && !grep { !&coding_path_scratch($_) } @paths;
		return 1;
	}
	return 1 if $verb =~ /^(?:bump|commit|land|learn)$/;
	return 0;
}

# A tool whose own model call can evict the run's KV/prefix cache: a subagent
# runs another context of the coding model, `screen`/`webui` ask the vision
# role, and `semantic` embeds through the same daemon. The run refreshes its
# context after one of these returns so the next turn is served from the cache
# rather than re-reading the conversation. Pure.
our @CODING_CACHE_EVICT_VERBS = qw(agent semantic screen webui);
sub coding_action_evicts_cache {
	my ($action) = @_;
	return 0 unless ref $action eq 'HASH';
	my %evict = map { $_ => 1 } @CODING_CACHE_EVICT_VERBS;
	if (ref $action->{'actions'} eq 'ARRAY') {
		return 1 if grep { ref $_ eq 'HASH' && $evict{ $_->{'action'} // '' } } @{ $action->{'actions'} };
	}
	return $evict{ $action->{'action'} // '' } ? 1 : 0;
}

# The next survey streak after one turn. A progress turn resets it; a refused
# turn leaves it alone (it never looked); a read-only turn advances it; any
# other turn (a run, a test, a non-read terminal) is work of a kind, so it
# leaves the streak where it was rather than counting as another look. Pure.
sub coding_survey_streak {
	my ($streak, $action, $refused, $obs) = @_;
	$streak = (defined $streak && !ref $streak && "$streak" =~ /^\d+$/) ? $streak + 0 : 0;
	return $streak if $refused;
	return 0 if &coding_action_progress($action, $obs);
	return $streak + 1 if &coding_action_read_only($action);
	return $streak;
}

# One line of a turn's reasoning carried into the next turn's window. The
# reasoning itself is never fed back (only ACTION/OBSERVATION lines are), so
# without this the model re-derives its plan from scratch every turn and the
# panel's thinking reads as if it had lost the assignment. The last substantial
# paragraph is the decision the reasoning reached; cap it at a line's worth.
# Pure.
sub coding_reasoning_digest {
	my ($text) = @_;
	return '' if !defined $text || ref $text;
	$text = "$text";
	return '' unless $text =~ /\S/;
	my @paras = grep { length $_ }
		map { my $p = "$_"; $p =~ s/^\s+|\s+$//g; $p =~ s/\s+/ /g; $p }
		split /\n\s*\n/, $text;
	my @substantial = grep { length $_ >= 20 } @paras;
	my $pick = @substantial ? $substantial[-1]
		: (@paras ? $paras[-1] : '');
	return '' unless length $pick;
	if (length($pick) > 320) {
		my $cut = substr($pick, 0, 317);
		$cut =~ s/\s*\S*$// if $cut =~ /\s\S/;
		$cut =~ s/\s+$//;
		$pick = substr($cut, 0, 317) . '...';
	}
	return $pick;
}

# A bounded handoff appendix for an incomplete run's final answer: what it
# read (with ranges), what it wrote, the last things it saw, and why it
# stopped. The final answer is the next run's memory (the thread turns are
# resent, the steps are not), so without this an extension re-surveys the
# same files at full price. Pure over the step list.
sub coding_run_handoff {
	my ($steps, $reason) = @_;
	$steps = [] unless ref $steps eq 'ARRAY';
	$reason = (defined $reason && !ref $reason) ? "$reason" : '';
	$reason =~ s/\s+/ /g;
	$reason =~ s/^\s+|\s+$//g;
	$reason = substr($reason, 0, 297) . '...' if length($reason) > 300;
	my (@reads, %seen_read, @writes, %seen_write, @last_obs);
	my $visit;
	$visit = sub {
		my ($action) = @_;
		return unless ref $action eq 'HASH';
		if (ref $action->{'actions'} eq 'ARRAY') {
			&{$visit}($_) foreach @{ $action->{'actions'} };
			return;
		}
		my $verb = $action->{'action'} // '';
		return if ref $verb;
		my $path = $action->{'path'} // $action->{'name'} // '';
		$path = '' if ref $path;
		if ($verb eq 'read' || ($verb eq 'cat' && ((defined $action->{'mode'} && !ref $action->{'mode'}) ? lc "$action->{'mode'}" : 'read') eq 'read') && length $path) {
			my $entry = $path;
			if (defined $action->{'offset'} && !ref $action->{'offset'}
				&& defined $action->{'limit'} && !ref $action->{'limit'}) {
				$entry .= ' (offset ' . $action->{'offset'} . ', limit ' . $action->{'limit'} . ')';
			}
			push @reads, $entry unless $seen_read{$entry}++;
		}
		elsif (($verb =~ /^(?:write|patch|commit|bump)$/
			|| ($verb eq 'cat' && ((defined $action->{'mode'} && !ref $action->{'mode'}) ? lc "$action->{'mode'}" : 'read') =~ /^(?:write|append)$/))
			&& length $path) {
			push @writes, $path unless $seen_write{$path}++;
		}
	};
	foreach my $step (@{$steps}) {
		next unless ref $step eq 'HASH';
		&{$visit}($step->{'action'});
		my $obs = $step->{'observation'};
		if (defined $obs && !ref $obs && "$obs" =~ /\S/) {
			my $flat = "$obs";
			$flat =~ s/\s+/ /g;
			$flat =~ s/^\s+|\s+$//g;
			$flat = substr($flat, 0, 237) . '...' if length($flat) > 240;
			push @last_obs, $flat;
		}
	}
	@reads = @reads[0 .. 11] if @reads > 12;
	@writes = @writes[0 .. 7] if @writes > 8;
	@last_obs = @last_obs[-2 .. -1] if @last_obs > 2;
	my @lines;
	push @lines, 'Reads: ' . join('; ', @reads) if @reads;
	push @lines, 'Writes: ' . join('; ', @writes) if @writes;
	push @lines, 'Last observations: ' . join(' | ', @last_obs) if @last_obs;
	push @lines, 'Stopped: ' . $reason if length $reason;
	return '' unless @lines;
	my $text = join("\n", @lines);
	if (length($text) > 1600) {
		my $cut = substr($text, 0, 1597);
		$cut =~ s/\s*\S*$// if $cut =~ /\s\S/;
		$cut =~ s/\s+$//;
		$text = substr($cut, 0, 1597) . '...';
	}
	return $text;
}

# Whether a thread has grown enough that its next run should compact before it
# starts. The whole thread is re-sent on every model call, so past this size the
# cost is paid on every turn; a compacted thread keeps the meaning in one
# handoff note and its last two turns. A normal thread is left alone, and the
# threshold is high enough that a quick follow-up never pays for a summary.
#
# The size gate applies at any turn count: a two-turn thread carrying a large
# log is as expensive as a long one. The turn gate still compacts a long thread
# of small turns.
our $coding_compact_chars = 96000;
sub coding_compact_wanted {
	my ($turns) = @_;
	return 0 unless ref $turns eq 'ARRAY';
	my $chars = 0;
	foreach my $m (@{$turns}) {
		next unless ref $m eq 'HASH';
		my $text = defined $m->{'content'} ? "$m->{'content'}" : '';
		$chars += length $text;
	}
	return 1 if $chars >= $coding_compact_chars;
	return 0 if @{$turns} < 20;
	return 1 if @{$turns} >= 24;
	return 0;
}

# Whether the automatic code-index hint belongs in this run's prompt. The hint
# costs prompt tokens on every turn, so only a vague first ask earns it: a task
# that already names a path or a symbol tells the agent exactly where to look,
# and a follow-up already has the thread in context. Pure, so the rule can be
# tested without a repo or a model.
sub coding_semantic_hint_wanted {
	my ($task, $turns) = @_;
	return 0 if defined $turns && $turns > 0;
	$task = '' unless defined $task;
	foreach my $token ( split /\s+/, $task ) {
		$token =~ s/^[^\w.\/~-]+|[^\w.\/~-]+$//g;
		next unless length $token;
		# A path: a source extension, two or more slashes, or an explicit
		# `./`, `~/` or `/` prefix. A bare `on/off` or `24/7` is prose, not a path.
		my $slashes = () = $token =~ m{/}g;
		return 0 if $token =~ /\.(?:pm|pl|js|ep|t|jawncode)$/i
			|| $slashes >= 2
			|| $token =~ m{^(?:\./|~/|/)};
		# A snake_case identifier, long enough to be a symbol rather than prose.
		return 0 if $token =~ /_/ && length($token) > 6;
		# A camelCase or PascalCase identifier with two or more humps.
		my $humps = () = $token =~ /[a-z0-9][A-Z]/g;
		return 0 if $humps >= 2;
	}
	return 1;
}

# Which semantic delivery this run is under - the explicit tool, the automatic
# prompt block, both, or neither - from the two machine settings. Snapshotted
# into the run state at start so the ledger can price each mode afterwards
# (scripts/coding_tools_audit.pl); a run whose settings flip mid-flight keeps
# the mode it started under.
sub coding_semantic_mode {
	my $tool = eval { &subs::code_index_enabled() } ? 1 : 0;
	my $block = eval { &subs::code_index_prompt_enabled() } ? 1 : 0;
	return $tool && $block ? 'both' : $tool ? 'tool' : $block ? 'block' : 'off';
}

# Per-verb step counts for a run's steps: what the panel summary shows beside
# the call count, and what the audit averages per mode. Pure.
sub coding_tool_counts {
	my ($steps) = @_;
	my %counts;
	return \%counts unless ref $steps eq 'ARRAY';
	foreach my $step (@{$steps}) {
		next unless ref $step eq 'HASH' && ref $step->{'action'} eq 'HASH';
		my $verb = $step->{'action'}{'action'} // '';
		next unless length $verb;
		$counts{$verb}++;
		$counts{'symread'}++
			if $verb eq 'read' && defined $step->{'action'}{'symbol'} && length "$step->{'action'}{'symbol'}";
	}
	return \%counts;
}

# What a terminal command could destroy, in the person's words, or '' for a
# command that only reads or runs something ordinary. The list is deliberately
# concrete: the tool description names the same shapes, and the run stages any
# match for the person's yes rather than trusting the model to ask by itself.
# A match is a proposal, not a verdict on the command's intent.
our @CODING_TERMINAL_RISK = (
	[ qr/(?:^|[;&|(]\s*)rm\s/, 'deletes files (rm)' ],
	[ qr/(?:^|[;&|(]\s*)mv\s/, 'moves or overwrites files (mv)' ],
	[ qr/(?:^|[;&|(]\s*)(?:dd|mkfs(?:\.\w+)?|shred|wipefs|fdisk|parted)\b/,
		'writes to a disk or destroys its contents' ],
	[ qr/(?:^|[;&|(]\s*)truncate\s/, 'empties a file (truncate)' ],
	[ qr/(?:^|[;&|(]\s*)sudo\b|\bdoas\b/, 'runs as root (sudo)' ],
	[ qr/(?:^|[;&|(]\s*)chmod\s|\bchown\s/, 'changes ownership or permissions (chmod/chown)' ],
	[ qr/\|\s*(?:sudo\s+)?(?:ba|da|z|k|fi)?sh\b/, 'pipes into a shell' ],
	[ qr/\bgit\s+reset\s+--hard\b/, 'discards uncommitted work (git reset --hard)' ],
	[ qr/\bgit\s+clean\s+-[A-Za-z]*f/, 'deletes untracked files (git clean -f)' ],
	[ qr/\bgit\s+(?:push\s+(?:--force|-f)\b|branch\s+-D\b)/,
		'rewrites or deletes remote branch history' ],
	[ qr/\bdrop\s+(?:table|database|index|view)\b/i, 'drops a database object (SQL drop)' ],
	[ qr/\btruncate\s+table\b/i, 'empties a table (SQL truncate)' ],
	[ qr/\bdelete\s+from\b/i, 'deletes database rows (SQL delete)' ],
	[ qr/>>?\s*\/(?:etc|usr|bin|sbin|boot|lib|opt|var\/lib|System)\//,
		'redirects output into a system path' ],
	# A redirect to /dev/null (or /dev/stdout, /dev/stderr) is a quiet
	# diagnostic, not a write; a redirect to a disk device is the dangerous one.
	[ qr/>>?\s*\/dev\/(?:sd|hd|nvme|disk|mmcblk|mapper)\w*/,
		'writes to a disk device' ],
	[ qr/\b(?:shutdown|reboot|halt|poweroff)\b/, 'stops the machine' ],
);

# Where a diagnostic verb's host names a machine. '' and 'local' and this
# machine's own signatorial are local; any other name must be a dialable
# remote_machines peer (its row carries a manager URL). Returns (host, error):
# host is 'local' or the peer signatorial, error is '' or why it was refused.
sub coding_host_peer {
	my ($host) = @_;
	$host = (defined $host && !ref $host) ? "$host" : '';
	$host =~ s/^\s+|\s+$//g;
	$host =~ s/[^A-Za-z0-9_-]//g;
	return ('local', '') if !length $host || lc($host) eq 'local';
	my $me = eval { &subs::agent_host_sig() } // '';
	return ('local', '') if length $me && $host eq $me;
	my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $host })->hashes->[0] };
	return ('', 'unknown host ' . $host . '; the host is local or a known remote_machines peer')
		unless $rm && length($rm->{'manager'} // '');
	return ($host, '');
}

# A small PATH lookup for the diagnostics helpers: first executable file, or ''.
sub coding_tool_which {
	my ($name) = @_;
	$name = '' unless defined $name;
	return '' unless length $name;
	for my $dir ( split /:/, ($ENV{'PATH'} // '/usr/local/bin:/usr/bin:/bin') ) {
		next unless length $dir;
		return "$dir/$name" if -f "$dir/$name" && -x "$dir/$name";
	}
	return '';
}

# Capture what is on this machine's screen and shrink it to a small WebP the
# vision model can read (max 1024x1024, quality 82 - docs/AGENTS-agent-work.md).
# With `file` it skips the capture and shrinks that existing image instead
# (webui probe screenshots). Returns { ok, mime, data (base64), bytes, width,
# height, display } or { ok => 0, error }. Never dies.
sub coding_screen_grab {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $src = (defined $opt->{'file'} && !ref $opt->{'file'} && length $opt->{'file'}) ? "$opt->{'file'}" : undef;
	my $tmpdir = File::Temp->newdir(CLEANUP => 1);
	my $dir = "$tmpdir";
	my $png = defined $src ? $src : "$dir/capture.png";
	return { ok => 0, error => 'no image file to shrink' } if defined $src && !-s $png;
	my $display = '';
	if (!defined $src) {
		my $want = (defined $opt->{'display'} && !ref $opt->{'display'}) ? "$opt->{'display'}" : '';
		$want =~ s/^\s+|\s+$//g;
		$want = ':' . $want if length $want && $want =~ /^\d+(?:\.\d+)?$/;
		return { ok => 0, error => 'display must look like :0 or :0.0' }
			if length $want && $want !~ /^:[0-9]+(?:\.[0-9]+)?$/;
		$display = $want;
		if (!length $display && ($ENV{'DISPLAY'} // '') =~ /^:[0-9]+(?:\.[0-9]+)?$/) {
			$display = $ENV{'DISPLAY'};
		}
		if (!length $display) {
			my $set = eval { &subs::setting_grabber({ app => 'teletype', setting => 'display' }) } // '';
			$display = ":$1" if defined $set && $set =~ /^:?(\d+(?:\.\d+)?)$/;
		}
		if (!length $display && -S '/tmp/.X11-unix/X0') { $display = ':0'; }
		$display = ':0' unless length $display;
		my %env = ( 'DISPLAY' => $display );
		my $auth = $ENV{'XAUTHORITY'} // '';
		if (!length $auth) {
			my $set = eval { &subs::setting_grabber({ app => 'teletype', setting => 'xauthority' }) } // '';
			$auth = $set if defined $set && -r $set;
		}
		my $home_auth = &subs::home('~/.Xauthority');
		$auth = $home_auth if (!length $auth || !-r $auth) && -r $home_auth;
		$env{'XAUTHORITY'} = $auth if length $auth;
		my ($cmd, $label);
		my $import = &coding_tool_which('import');
		my $scrot = &coding_tool_which('scrot');
		my $gnome = &coding_tool_which('gnome-screenshot');
		my $grim = &coding_tool_which('grim');
		if (length $import) { $cmd = [ $import, '-window', 'root', $png ]; $label = 'import'; }
		elsif (length $scrot) { $cmd = [ $scrot, '-o', $png ]; $label = 'scrot'; }
		elsif (length $gnome) { $cmd = [ $gnome, '-f', $png ]; $label = 'gnome-screenshot'; }
		elsif (length $grim && ($ENV{'WAYLAND_DISPLAY'} // '') ne '') {
			$cmd = [ $grim, $png ]; $label = 'grim'; delete $env{'DISPLAY'};
		}
		else {
			return { ok => 0, error => 'no screen capture tool on this machine (need ImageMagick import, scrot or gnome-screenshot)' };
		}
		my $run = eval {
			&subs::subprocessor_command($cmd, {
				name => 'screen capture', stdout => 'capture', stderr => 'stdout',
				warranty => '20s', env => \%env,
			}) };
		$run = { ok => 0, error => 'screen capture could not start' } unless ref $run eq 'HASH';
		if (!-s $png) {
			my $why = $run->{'timed_out'} ? 'the capture timed out'
				: (($run->{'output'} // $run->{'error'} // '') =~ s/\s+/ /gr);
			$why = 'no image was written' unless length $why;
			return { ok => 0, error => "screen capture on display $display failed ($label): $why" };
		}
	}
	my $conv = &coding_tool_which('magick') || &coding_tool_which('convert');
	return { ok => 0, error => 'ImageMagick convert is not installed' } unless length $conv;
	my $webp = "$dir/screen.webp";
	my $cr = eval {
		&subs::subprocessor_command([ $conv, $png, '-resize', '1024x1024>', '-quality', '82', $webp ], {
			name => 'screen resize', stdout => 'capture', stderr => 'stdout', warranty => '20s',
		}) };
	$cr = {} unless ref $cr eq 'HASH';
	if (!-s $webp) {
		my $why = (($cr->{'output'} // $cr->{'error'} // '') =~ s/\s+/ /gr);
		$why = 'no WebP was written' unless length $why;
		return { ok => 0, error => 'could not convert the screenshot: ' . substr($why, 0, 400) };
	}
	my ($width, $height) = (0, 0);
	my $id = &coding_tool_which('identify');
	if (length $id) {
		my $ir = eval { &subs::subprocessor_command([ $id, '-format', '%w %h', $webp ], {
			name => 'screen size', stdout => 'capture', stderr => 'stdout', warranty => '10s' }) };
		($width, $height) = ($1 + 0, $2 + 0) if ref $ir eq 'HASH' && ($ir->{'output'} // '') =~ /^\s*(\d+)\s+(\d+)/;
	}
	my $raw = '';
	if (open(my $fh, '<:raw', $webp)) {
		local $/;
		$raw = <$fh> // '';
		close $fh;
	}
	return { ok => 0, error => 'the resized screenshot was unreadable' } unless length $raw;
	return {
		ok      => 1,
		mime    => 'image/webp',
		data    => MIME::Base64::encode_base64($raw, ''),
		bytes   => length $raw,
		width   => $width,
		height  => $height,
		display => $display,
	};
}

# Turn a screenshot grab into words the Coding agent can read: ask the house's
# Vision role (visual_assistant) about it, and add local tesseract OCR as the
# fallback and exact-text supplement. Never dies.
sub coding_screen_describe {
	my ($grab, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return 'screen capture failed: ' . ($grab->{'error'} // 'unknown error')
		unless ref $grab eq 'HASH' && $grab->{'ok'};
	my $question = (defined $opt->{'question'} && !ref $opt->{'question'}) ? "$opt->{'question'}" : '';
	$question =~ s/^\s+|\s+$//g;
	$question = 'Describe what is visible on this screen for a software engineer diagnosing the JawnOS WebUI or desktop. Name the window or page, what state it is in, any visible error message, dialog, blank or broken area, and transcribe the key visible words.'
		unless length $question;
	my ($vision, $verr) = ('', '');
	eval {
		my ($text, $err) = &subs::ai_chat_role(
			'visual_assistant',
			[ { role => 'system', content => 'You look at screenshots of a computer screen and report exactly what is visible. Be concise and factual. Transcribe error text exactly; do not guess text you cannot read.' },
			  { role => 'user', content => $question,
			    images => [ { data => $grab->{'data'}, mime => ($grab->{'mime'} || 'image/webp') } ] } ],
			&subs::ai_role_thinking_effective('visual_assistant')
		);
		$vision = defined $text ? "$text" : '';
		$verr = defined $err ? "$err" : '';
		1;
	} or do { $verr = "$@" unless length $verr; };
	my $ocr = '';
	my $ocr_ran = 0;
	my $want_ocr = exists $opt->{'ocr'} ? $opt->{'ocr'} : 1;
	if ($want_ocr) {
		my $tess = &coding_tool_which('tesseract');
		if (length $tess) {
			$ocr_ran = 1;
			my $td = File::Temp->newdir(CLEANUP => 1);
			my $f = "$td/screen.webp";
			if (open(my $fh, '>:raw', $f)) {
				print {$fh} MIME::Base64::decode_base64($grab->{'data'});
				close $fh;
				my $r = eval { &subs::subprocessor_command([ $tess, $f, 'stdout' ], {
					name => 'screen ocr', stdout => 'capture', stderr => 'stdout', warranty => '25s' }) };
				$ocr = (ref $r eq 'HASH' ? ($r->{'output'} // '') : '');
				$ocr =~ s/\s+/ /g;
				$ocr =~ s/^\s+|\s+$//g;
				$ocr = substr($ocr, 0, 1800);
			}
		}
	}
	my @out;
	my $disp = length($grab->{'display'} // '') ? " display $grab->{'display'}" : '';
	my $dim = ($grab->{'width'} && $grab->{'height'}) ? " ($grab->{'width'}x$grab->{'height'})" : '';
	push @out, "Screenshot$disp$dim:";
	if (length $vision) { push @out, $vision; }
	elsif (length $verr) { push @out, "Vision model unavailable: $verr"; }
	else { push @out, 'Vision model returned nothing.'; }
	push @out, "OCR text: $ocr" if length $ocr;
	push @out, '(no OCR tool installed)' if !$ocr_ran;
	my $text = join "\n", @out;
	$text = substr($text, 0, 6000) . "\n... [trimmed]" if length($text) > 6000;
	return $text;
}


# The storage half of a WebUI page snapshot, shared by the headless probe and
# the live page report: localStorage/sessionStorage (masked values), IndexedDB
# databases/stores/counts/sample keys, Service Workers, Cache Storage, cookie
# names and the storage estimate.
sub coding_webui_storage_lines {
	my ($st) = @_;
	$st = {} unless ref $st eq 'HASH';
	my @lines;
					for my $key (qw(localStorage sessionStorage)) {
				my $items = ref $st->{$key} eq 'ARRAY' ? $st->{$key} : [];
				push @lines, "$key: " . scalar(@{$items}) . ' item(s)'
					. (defined $st->{$key . 'Error'} ? " (error: $st->{$key . 'Error'})" : '');
				if (@{$items}) {
					my $cap = @{$items} > 15 ? 14 : $#{$items};
					push @lines, map { '  - ' . ($_->{'key'} // '') . ' = ' . substr(($_->{'value'} // ''), 0, 200) } @{$items}[0 .. $cap];
					push @lines, '  ... ' . (@{$items} - 15) . ' more' if @{$items} > 15;
				}
			}
			my $idb = ref $st->{'indexedDB'} eq 'ARRAY' ? $st->{'indexedDB'} : [];
			push @lines, 'IndexedDB: ' . scalar(@{$idb}) . ' database(s)'
				. (defined $st->{'indexedDBError'} ? " (error: $st->{'indexedDBError'})" : '');
			if (@{$idb}) {
				my $cap = @{$idb} > 12 ? 11 : $#{$idb};
				foreach my $db ( @{$idb}[0 .. $cap] ) {
					next unless ref $db eq 'HASH';
					my @stores;
					foreach my $s ( @{ ref $db->{'stores'} eq 'ARRAY' ? $db->{'stores'} : [] } ) {
						next unless ref $s eq 'HASH';
						my $line = ($s->{'name'} // '?') . '(' . (defined $s->{'count'} ? $s->{'count'} : '?') . ')';
						$line .= ' keys: ' . join(', ', @{$s->{'keys'}}) if ref $s->{'keys'} eq 'ARRAY' && @{$s->{'keys'}};
						push @stores, $line;
					}
					push @lines, '  - ' . ($db->{'name'} // '?') . ' v' . ($db->{'version'} // '?') . ': ' . (@stores ? join('; ', @stores) : '(no stores)');
				}
			}
			my $sws = ref $st->{'serviceWorkers'} eq 'ARRAY' ? $st->{'serviceWorkers'} : [];
			push @lines, 'Service workers: ' . scalar(@{$sws})
				. (defined $st->{'serviceWorkersError'} ? " (error: $st->{'serviceWorkersError'})" : '');
			if (@{$sws}) {
				my $cap = @{$sws} > 10 ? 9 : $#{$sws};
				foreach my $sw ( @{$sws}[0 .. $cap] ) {
					next unless ref $sw eq 'HASH';
					push @lines, '  - scope ' . ($sw->{'scope'} // '') . ' active=' . ($sw->{'active'} // 'none')
						. (($sw->{'waiting'} // '') ne '' ? ' waiting=' . $sw->{'waiting'} : '')
						. (($sw->{'installing'} // '') ne '' ? ' installing=' . $sw->{'installing'} : '');
				}
			}
			my $caches = ref $st->{'caches'} eq 'ARRAY' ? $st->{'caches'} : [];
			push @lines, 'Cache Storage: ' . (@{$caches} ? join(', ', @{$caches}) : 'none')
				. (defined $st->{'cacheStorageError'} ? " (error: $st->{'cacheStorageError'})" : '');
			push @lines, 'Cookies: ' . ($st->{'cookieCount'} // 0) . ' name(s) (names only): '
				. join(', ', @{ ref $st->{'cookieNames'} eq 'ARRAY' ? $st->{'cookieNames'} : [] });

			if (ref $st->{'estimate'} eq 'HASH') {
				push @lines, 'Storage estimate: used ' . ($st->{'estimate'}{'usageBytes'} // 0) . 'B of quota ' . ($st->{'estimate'}{'quotaBytes'} // 0) . 'B';
			}
	return @lines;
}

# Load the JawnOS WebUI once in headless Chromium (scripts/webui_probe.js, over
# CDP) using this machine's live box-office ticket, and report what happened:
# final URL, title, DOM state, visible text snippet, console errors/warnings,
# uncaught exceptions, failed requests, bad responses, and a screenshot shrunk
# to a WebP grab. The ticket secret never leaves this sub. Never dies.
sub coding_webui_probe {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $node = &coding_tool_which('node');
	if (!length $node) {
		my $cand = &subs::home('~/.local/opt/node/bin/node');
		$node = $cand if length $cand && -x $cand;
	}
	return { ok => 0, error => 'node is not installed on this machine (needed for the live WebUI probe)' }
		unless length $node;
	my $repo = '';
	for my $cand ( (eval { &subs::coding_repo() } // ''), &subs::home('~/jawnos') ) {
		next unless defined $cand && length $cand;
		if (-f "$cand/scripts/webui_probe.js") { $repo = $cand; last; }
	}
	return { ok => 0, error => 'scripts/webui_probe.js was not found in the repo' } unless length $repo;
	my $path = (defined $opt->{'path'} && !ref $opt->{'path'}) ? "$opt->{'path'}" : '';
	$path =~ s/^\s+|\s+$//g;
	$path = '' unless $path =~ m{^/[A-Za-z0-9_\-./?=&%]*$};
	my $url = '';
	for my $cand ( "$repo/.shots/ticket.txt", &subs::home('~/jawnos/.shots/ticket.txt'), &subs::home('~/.local/share/jawnos/.shots/ticket.txt') ) {
		next unless defined $cand && length $cand && -r $cand;
		open(my $fh, '<', $cand) or next;
		my $line = <$fh> // '';
		close $fh;
		$line =~ s/^\s+|\s+$//g;
		if ($line =~ m{^(https?://\S+)}) { $url = $1; last; }
	}
	my $ticket = length $url ? 1 : 0;
	if (!length $url) {
		my $port = '3000';
		if (open(my $cf, '<', "$repo/config.json")) {
			local $/;
			my $raw = <$cf> // '';
			close $cf;
			my $cfg = eval { decode_json($raw) };
			$port = "$cfg->{'port'}" if ref $cfg eq 'HASH' && ($cfg->{'port'} // '') =~ /^\d+$/;
		}
		$url = "https://127.0.0.1:$port/manager";
	}
	my $wait = (defined $opt->{'wait'} && "$opt->{'wait'}" =~ /^\d+$/) ? $opt->{'wait'} + 0 : 3200;
	$wait = 1000 if $wait < 1000;
	$wait = 15000 if $wait > 15000;
	my $tmp = File::Temp->newdir(CLEANUP => 1);
	my $out = "$tmp";
	my $run = eval {
		&subs::subprocessor_command([ $node, "$repo/scripts/webui_probe.js", $url, $out, $path, "$wait" ], {
			name => 'webui probe', stdout => 'capture', stderr => 'stdout', warranty => '70s',
		}) };
	$run = {} unless ref $run eq 'HASH';
	my $json = '';
	if (open(my $fh, '<:raw', "$out/probe.json")) {
		local $/;
		$json = <$fh> // '';
		close $fh;
	}
	my $data = length $json ? eval { decode_json($json) } : undef;
	if (ref $data ne 'HASH') {
		my $why = $run->{'timed_out'} ? 'the probe timed out'
			: (($run->{'output'} // $run->{'error'} // '') =~ s/\s+/ /gr);
		$why = 'no probe result was written' unless length $why;
		return { ok => 0, error => 'webui probe failed: ' . substr($why, 0, 500) };
	}
	my $image;
	if (($data->{'screenshot'} // '') ne '' && -s $data->{'screenshot'}) {
		$image = &coding_screen_grab({ file => $data->{'screenshot'} });
	}
	delete $data->{'screenshot'};
	delete $data->{'url'};
	return { ok => 1, data => $data, image => $image, ticket => $ticket };
}

# Ask the real pages connected to this machine's manager for a live snapshot via
# the `webuiDiag` console command (public/js/universal/09_webui_diag.js), wait
# for their answers in ~/.president/webui_diag, and report them in compact text:
# frame pacing over the window and the rolling last-3-minutes history, video
# playback quality/buffering/drift, console ring, resource timing, JS heap and
# the real browser profile's storage/IndexedDB/Service Workers. Never dies.
sub coding_webui_live_report {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $seconds = (defined $opt->{'seconds'} && "$opt->{'seconds'}" =~ /^\d+(?:\.\d+)?$/) ? $opt->{'seconds'} + 0 : 4;
	$seconds = 1 if $seconds < 1;
	$seconds = 15 if $seconds > 15;
	my $wait = (defined $opt->{'wait'} && "$opt->{'wait'}" =~ /^\d+$/) ? $opt->{'wait'} + 0 : 0;
	$wait = int($seconds) + 5 if $wait < int($seconds) + 2;
	$wait = 30 if $wait > 30;
	my $host = eval { &subs::machine_hostname() } // '';
	my $sig = eval { &subs::agent_host_sig() } // '';
	my $dir = &subs::home('~/.president/webui_diag');
	eval { File::Path::make_path($dir) } unless -d $dir;
	my $rid = 'd' . int(Time::HiRes::time() * 1000) . '_' . sprintf('%08x', int(rand(0xffffffff)));
	my ($sent, $send_err) = (0, '');
	eval {
		my $cmd = &Websocket::console_command('webuiDiag', $rid, $seconds);
		&Websocket::send('server', { console => $cmd });
		$sent = 1;
		1;
	} or do { $send_err = "$@"; $send_err =~ s/\s+/ /g; };
	my (@payloads, %seen);
	my $started = Time::HiRes::time();
	my $deadline = $started + $wait;
	while (Time::HiRes::time() < $deadline) {
		foreach my $file ( glob("$dir/${rid}_*.json") ) {
			next if $seen{$file}++;
			my $raw = '';
			if (open(my $fh, '<:raw', $file)) { local $/; $raw = <$fh> // ''; close $fh; }
			my $doc = length $raw ? eval { decode_json($raw) } : undef;
			push @payloads, $doc if ref $doc eq 'HASH' && ref $doc->{'snapshot'} eq 'HASH';
			unlink $file;
		}
		last if @payloads && Time::HiRes::time() >= $started + $seconds + 0.8;
		select(undef, undef, undef, 0.2);
	}
	unlink glob("$dir/${rid}_*.json");
	my @out;
	push @out, 'Live page diagnostics on ' . (length $host ? $host : 'this machine') . (length $sig ? " ($sig)" : '');
	if (!@payloads) {
		if (!$sent) {
			push @out, 'Could not ask the connected pages: ' . (length $send_err ? $send_err : 'the websocket send failed') . '. Is the manager websocket worker running?';
		}
		else {
			push @out, 'No connected live page answered within ' . $wait . 's. Open the JawnOS WebUI (the desktop app or a browser tab) on this machine and ask again; a page that is asleep or whose websocket is down cannot answer.';
		}
		return { ok => 1, text => join("\n", @out) };
	}
	my $n = 0;
	foreach my $doc ( @payloads ) {
		my $p = $doc->{'snapshot'};
		$n++;
		push @out, '--- page ' . $n . ': ' . ($p->{'href'} // '?') . ' | ' . ($p->{'title'} // '') . ' ---';
		my @meta;
		push @meta, 'surface ' . $p->{'surface'}
			if defined $p->{'surface'} && !ref $p->{'surface'} && length $p->{'surface'};
		push @meta, 'visibility ' . ($p->{'visibility'} // '?');
		push @meta, 'hidden' if $p->{'hidden'};
		push @meta, 'fullscreen' if $p->{'fullscreen'};
		push @meta, 'online=' . ($p->{'online'} ? 'yes' : 'no') if defined $p->{'online'};
		push @meta, 'viewport ' . ($p->{'viewport'}{'width'} // '?') . 'x' . ($p->{'viewport'}{'height'} // '?') . '@' . ($p->{'viewport'}{'dpr'} // 1)
			if ref $p->{'viewport'} eq 'HASH';
		push @meta, 'screen ' . ($p->{'screen'}{'width'} // '?') . 'x' . ($p->{'screen'}{'height'} // '?')
			if ref $p->{'screen'} eq 'HASH';
		push @out, 'Page: ' . join(' | ', @meta) if @meta;
		push @out, 'Client: ' . substr(($p->{'userAgent'} // ''), 0, 160) if length($p->{'userAgent'} // '');
		if (ref $p->{'hardware'} eq 'HASH') {
			my @hw;
			push @hw, ($p->{'hardware'}{'cores'} // 0) . ' cores' if defined $p->{'hardware'}{'cores'};
			push @hw, $p->{'hardware'}{'deviceMemoryGb'} . ' GB memory' if defined $p->{'hardware'}{'deviceMemoryGb'};
			push @out, 'Hardware: ' . join(', ', @hw) if @hw;
		}
		if (ref $p->{'windows'} eq 'HASH') {
			my $w = $p->{'windows'};
			my $apps = ref $w->{'apps'} eq 'ARRAY' ? $w->{'apps'} : [];
			my @an = map { ($_->{'app'} // '') . '(' . ($_->{'count'} // 0) . ')' } grep { ref $_ eq 'HASH' } @{$apps};
			push @out, 'Windows: ' . ($w->{'total'} // 0) . ' total, ' . ($w->{'open'} // 0) . ' open, '
				. ($w->{'minimized'} // 0) . ' minimized, ' . ($w->{'hidden'} // 0) . ' hidden'
				. (@an ? ' | apps: ' . join(', ', @an) : '');
		}
		if (ref $p->{'timers'} eq 'HASH') {
			my $tm = $p->{'timers'};
			my $secs = defined $tm->{'windowSeconds'} ? $tm->{'windowSeconds'} : ($p->{'sampleSeconds'} // '?');
			push @out, 'Timers: ' . ($tm->{'intervals'} // 0) . ' intervals live, ' . ($tm->{'timeouts'} // 0)
				. ' timeouts pending, ' . ($tm->{'rafs'} // 0) . ' rAF pending | in ' . $secs . 's: '
				. ($tm->{'intervalRuns'} // 0) . ' interval callbacks, ' . ($tm->{'timeoutRuns'} // 0)
				. ' timeout callbacks, ' . ($tm->{'rafRuns'} // 0) . ' rAF callbacks';
		}
		if (ref $p->{'connection'} eq 'HASH' && ($p->{'connection'}{'effectiveType'} // '') ne '') {
			push @out, 'Connection: ' . $p->{'connection'}{'effectiveType'}
				. (defined $p->{'connection'}{'downlinkMbps'} ? ', ~' . $p->{'connection'}{'downlinkMbps'} . ' Mbps' : '')
				. (defined $p->{'connection'}{'rttMs'} ? ', rtt ' . $p->{'connection'}{'rttMs'} . 'ms' : '')
				. ($p->{'connection'}{'saveData'} ? ', save-data' : '');
		}
		my $j = ref $p->{'jank'} eq 'HASH' ? $p->{'jank'} : {};
		push @out, 'Frame pacing (' . ($p->{'sampleSeconds'} // '?') . 's window): ' . ($j->{'frames'} // 0) . ' frames, '
			. ($j->{'fps'} // 0) . ' fps avg, avg frame ' . ($j->{'avgFrameMs'} // 0) . 'ms, p95 ' . ($j->{'p95FrameMs'} // 0)
			. 'ms, max gap ' . ($j->{'maxGapMs'} // 0) . 'ms, ' . ($j->{'jankyFrames'} // 0) . ' janky (>50ms), '
			. ($j->{'longFrames'} // 0) . ' long (>100ms)'
			. ($j->{'hiddenDuring'} ? ' [page hidden during window]' : '');
		my $lt = ref $p->{'longTasks'} eq 'HASH' ? $p->{'longTasks'} : {};
		if (($lt->{'count'} // 0) > 0) {
			push @out, 'Long tasks in window: ' . $lt->{'count'} . ' (' . ($lt->{'totalMs'} // 0) . 'ms total, worst ' . ($lt->{'maxMs'} // 0) . 'ms)';
		}
		my $hist = ref $p->{'history'} eq 'ARRAY' ? $p->{'history'} : [];
		my @vis = grep { ref $_ eq 'HASH' && !$_->{'hidden'} } @{$hist};
		my @recent = @vis > 60 ? @vis[-60 .. -1] : @vis;
		if (@recent) {
			my @bad = grep {
				($_->{'fps'} // 60) < 45 || ($_->{'jankyFrames'} // 0) > 0
					|| (ref $_->{'video'} eq 'HASH' && (($_->{'video'}{'droppedDelta'} // 0) > 0 || ($_->{'video'}{'stallsDelta'} // 0) > 0))
			} @recent;
			my @low = sort { ($a->{'fps'} // 999) <=> ($b->{'fps'} // 999) } @recent;
			my ($drop, $stalls, $stall_secs) = (0, 0, 0);
			foreach my $b ( @recent ) {
				next unless ref $b->{'video'} eq 'HASH';
				$drop += ($b->{'video'}{'droppedDelta'} // 0);
				$stalls += ($b->{'video'}{'stallsDelta'} // 0);
				$stall_secs++ if ($b->{'video'}{'stallsDelta'} // 0) > 0;
			}
			push @out, 'Last ' . scalar(@recent) . 's history: ' . scalar(@bad) . ' janky second(s), worst fps '
				. ($low[0]{'fps'} // '?') . ', video dropped +' . $drop . ', stalls ' . $stalls
				. ($stall_secs ? " in $stall_secs s" : '');
			if (@bad) {
				my @last = @bad > 8 ? @bad[-8 .. -1] : @bad;
				push @out, '  Janky seconds (most recent last):';
				foreach my $b ( @last ) {
					my $vid = ref $b->{'video'} eq 'HASH' ? $b->{'video'} : {};
					push @out, '   - ' . scalar(localtime($b->{'t'} // time)) . ': ' . ($b->{'fps'} // '?') . ' fps, max gap '
						. ($b->{'maxGapMs'} // '?') . 'ms, janky frames ' . ($b->{'jankyFrames'} // 0)
						. (($vid->{'droppedDelta'} // 0) ? ', video dropped +' . $vid->{'droppedDelta'} : '')
						. (($vid->{'stallsDelta'} // 0) ? ', video stalls +' . $vid->{'stallsDelta'} : '')
						. (defined $vid->{'bufferAhead'} ? ', buffer ' . $vid->{'bufferAhead'} . 's' : '');
				}
			}
		}
		my $vids = ref $p->{'videos'} eq 'ARRAY' ? $p->{'videos'} : [];
		if (@{$vids}) {
			push @out, 'Video (' . scalar(@{$vids}) . ' element(s)):';
			foreach my $v ( @{$vids} ) {
				next unless ref $v eq 'HASH';
				my $win = ref $v->{'window'} eq 'HASH' ? $v->{'window'} : {};
				my $state = $v->{'paused'} ? 'PAUSED' : ($v->{'ended'} ? 'ENDED' : 'playing');
				push @out, '  - ' . $state . ' readyState=' . ($v->{'readyState'} // '?') . ' netState=' . ($v->{'netState'} // '?')
					. ' ' . ($v->{'width'} // 0) . 'x' . ($v->{'height'} // 0) . ' rate=' . ($v->{'playbackRate'} // 1)
					. ' at ' . ($v->{'currentTime'} // 0) . 's' . (defined $v->{'duration'} ? '/' . $v->{'duration'} . 's' : '')
					. ' bufferAhead=' . ($v->{'bufferedAhead'} // 0) . 's' . ($v->{'visible'} ? '' : ' (not visible)');
				my @fr;
				push @fr, 'total=' . (defined $v->{'totalFrames'} ? $v->{'totalFrames'} : '?') if defined $v->{'totalFrames'};
				push @fr, 'dropped=' . (defined $v->{'droppedFrames'} ? $v->{'droppedFrames'} : '?') if defined $v->{'droppedFrames'};
				push @fr, 'corrupted=' . (defined $v->{'corruptedFrames'} ? $v->{'corruptedFrames'} : '?') if defined $v->{'corruptedFrames'};
				push @out, '    frames: ' . join(', ', @fr) if @fr;
				if (%{$win}) {
					my @w;
					push @w, 'wall ' . ($win->{'wallSeconds'} // '?') . 's';
					push @w, 'media advanced ' . ($win->{'mediaAdvance'} // '?') . 's';
					push @w, 'drift ' . ($win->{'driftSeconds'} // '?') . 's';
					push @w, 'dropped +' . ($win->{'droppedDelta'} // 0) if defined $win->{'droppedDelta'};
					push @w, 'stalls ' . ($win->{'stallsDelta'} // 0) if defined $win->{'stallsDelta'};
					push @out, '    this window: ' . join(', ', @w);
				}
				push @out, '    src: ' . ($v->{'src'} // '') if length($v->{'src'} // '');
			}
		}
		else {
			push @out, 'Video: none on this page';
		}
		my $logs = ref $p->{'console'} eq 'ARRAY' ? $p->{'console'} : [];
		my @errs = grep { ($_->{'level'} // '') eq 'error' } grep { ref $_ eq 'HASH' } @{$logs};
		my @warns = grep { ($_->{'level'} // '') eq 'warn' } grep { ref $_ eq 'HASH' } @{$logs};
		my @others = grep { ($_->{'level'} // '') eq 'log' } grep { ref $_ eq 'HASH' } @{$logs};
		if (@errs) {
			my @last = @errs > 8 ? @errs[-8 .. -1] : @errs;
			push @out, 'Console errors (last ' . scalar(@last) . ' of ' . scalar(@errs) . '):';
			push @out, map { '  - ' . substr(($_->{'message'} // ''), 0, 400) } @last;
		}
		if (@warns) {
			my @last = @warns > 5 ? @warns[-5 .. -1] : @warns;
			push @out, 'Console warnings (last ' . scalar(@last) . ' of ' . scalar(@warns) . '):';
			push @out, map { '  - ' . substr(($_->{'message'} // ''), 0, 300) } @last;
		}
		if (@others) {
			my @last = @others > 5 ? @others[-5 .. -1] : @others;
			push @out, 'Recent console logs: ' . join(' | ', map { substr(($_->{'message'} // ''), 0, 160) } @last);
		}
		push @out, 'Console ring: no errors or warnings captured.' unless @errs || @warns;
		my $res = ref $p->{'resources'} eq 'HASH' ? $p->{'resources'} : {};
		my $slow = ref $res->{'slowest'} eq 'ARRAY' ? $res->{'slowest'} : [];
		push @out, 'Resources: ' . ($res->{'count'} // 0) . ' entries, ' . ($res->{'totalTransferBytes'} // 0) . ' bytes transfer'
			. (@{$slow} ? '; slowest:' : '');
		if (@{$slow}) {
			my @last = @{$slow}[0 .. (@{$slow} > 5 ? 4 : $#{$slow})];
			push @out, map { '  - ' . ($_->{'durationMs'} // 0) . 'ms ' . ($_->{'transferBytes'} // 0) . 'B ' . substr(($_->{'name'} // ''), 0, 240) } @last;
		}
		my $mem = ref $p->{'memory'} eq 'HASH' ? $p->{'memory'} : undef;
		push @out, 'JS heap: used ' . ($mem->{'usedBytes'} // 0) . 'B of ' . ($mem->{'limitBytes'} // 0) . 'B' if $mem;
		push @out, 'DOM nodes: ' . ($p->{'domNodes'} // 0) if defined $p->{'domNodes'};
		push @out, &subs::coding_webui_storage_lines($p->{'storage'}) if ref $p->{'storage'} eq 'HASH' && %{$p->{'storage'}};
	}
	my $text = join("\n", @out);
	$text = substr($text, 0, 8000) . "\n... [trimmed]" if length($text) > 8000;
	return { ok => 1, text => $text };
}

# Ask the real pages connected to this machine's manager for a DOM snapshot
# via the `webuiDom` console command (public/js/universal/10_webui_dom.js),
# wait for their answers in ~/.president/webui_diag, and report compact text:
# page shape (surface, readyState, viewport, landmarks, windows, element counts,
# console, visible text), plus one literal CSS selector query and one visible-
# text search. No sample window, no JavaScript evaluation, no screenshot.
# Never dies.
sub coding_webui_dom_report {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $selector = (defined $opt->{'selector'} && !ref $opt->{'selector'}) ? "$opt->{'selector'}" : '';
	$selector =~ s/[\x00-\x1f\x7f]+/ /g;
	$selector =~ s/^\s+|\s+$//g;
	$selector = substr($selector, 0, 200);
	my $needle = (defined $opt->{'text'} && !ref $opt->{'text'}) ? "$opt->{'text'}" : '';
	$needle =~ s/[\x00-\x1f\x7f]+/ /g;
	$needle =~ s/^\s+|\s+$//g;
	$needle = substr($needle, 0, 200);
	my $wait = (defined $opt->{'wait'} && "$opt->{'wait'}" =~ /^\d+(?:\.\d+)?$/) ? $opt->{'wait'} + 0 : 5;
	$wait = 1 if $wait < 1;
	$wait = 30 if $wait > 30;
	my $host = eval { &subs::machine_hostname() } // '';
	my $sig = eval { &subs::agent_host_sig() } // '';
	my $dir = &subs::home('~/.president/webui_diag');
	eval { File::Path::make_path($dir) } unless -d $dir;
	my $rid = 'q' . int(Time::HiRes::time() * 1000) . '_' . sprintf('%08x', int(rand(0xffffffff)));
	my ($sent, $send_err) = (0, '');
	eval {
		my $cmd = &Websocket::console_command('webuiDom', $rid, $selector, $needle);
		&Websocket::send('server', { console => $cmd });
		$sent = 1;
		1;
	} or do { $send_err = "$@"; $send_err =~ s/\s+/ /g; };
	my (@payloads, %seen);
	my $started = Time::HiRes::time();
	my $deadline = $started + $wait;
	while (Time::HiRes::time() < $deadline) {
		foreach my $file ( glob("$dir/${rid}_*.json") ) {
			next if $seen{$file}++;
			my $raw = '';
			if (open(my $fh, '<:raw', $file)) { local $/; $raw = <$fh> // ''; close $fh; }
			my $doc = length $raw ? eval { decode_json($raw) } : undef;
			push @payloads, $doc if ref $doc eq 'HASH' && ref $doc->{'snapshot'} eq 'HASH';
			unlink $file;
		}
		last if @payloads && Time::HiRes::time() >= $started + 0.5;
		select(undef, undef, undef, 0.2);
	}
	unlink glob("$dir/${rid}_*.json");
	my @out;
	push @out, 'DOM snapshot on ' . (length $host ? $host : 'this machine') . (length $sig ? " ($sig)" : '');
	if (!@payloads) {
		if (!$sent) {
			push @out, 'Could not ask the connected pages: ' . (length $send_err ? $send_err : 'the websocket send failed') . '. Is the manager websocket worker running?';
		}
		else {
			push @out, 'No connected live page answered within ' . $wait . 's. Open the JawnOS WebUI (the desktop app or a browser tab) on this machine and ask again; a page that is asleep or whose websocket is down cannot answer.';
		}
		return { ok => 1, text => join("\n", @out) };
	}
	my $n = 0;
	foreach my $doc ( @payloads ) {
		my $p = $doc->{'snapshot'};
		$n++;
		push @out, '--- page ' . $n . ': ' . ($p->{'href'} // '?') . ' | ' . ($p->{'title'} // '') . ' ---';
		my @meta;
		push @meta, 'surface ' . ($p->{'surface'} // '?');
		push @meta, 'ready ' . ($p->{'readyState'} // '?');
		push @meta, 'visibility ' . ($p->{'visibility'} // '?');
		push @meta, 'hidden' if $p->{'hidden'};
		push @meta, 'fullscreen' if $p->{'fullscreen'};
		push @meta, 'viewport ' . ($p->{'viewport'}{'width'} // '?') . 'x' . ($p->{'viewport'}{'height'} // '?') . '@' . ($p->{'viewport'}{'dpr'} // 1)
			if ref $p->{'viewport'} eq 'HASH';
		push @out, 'Page: ' . join(' | ', @meta);
		my @client;
		push @client, substr($p->{'userAgent'}, 0, 160) if length($p->{'userAgent'} // '');
		push @client, $p->{'platform'} if length($p->{'platform'} // '');
		if (ref $p->{'hardware'} eq 'HASH') {
			push @client, ($p->{'hardware'}{'cores'} // 0) . ' cores' if defined $p->{'hardware'}{'cores'};
			push @client, $p->{'hardware'}{'deviceMemoryGb'} . ' GB memory' if defined $p->{'hardware'}{'deviceMemoryGb'};
		}
		push @out, 'Client: ' . join(' | ', @client) if @client;
		my $lm = ref $p->{'landmarks'} eq 'HASH' ? $p->{'landmarks'} : {};
		if (%{$lm}) {
			my @l;
			push @l, 'start menu ' . ($lm->{'startMenu'} ? 'yes' : 'no');
			push @l, 'taskbar ' . ($lm->{'taskbar'} ? 'yes' : 'no');
			push @l, 'desktop app ' . ($lm->{'desktop'} ? 'yes' : 'no');
			push @l, 'bridge ' . ($lm->{'bridge'} ? 'yes' : 'no');
			push @out, 'Landmarks: ' . join(' | ', @l);
		}
		if (ref $p->{'windows'} eq 'HASH') {
			my $w = $p->{'windows'};
			my $apps = ref $w->{'apps'} eq 'ARRAY' ? $w->{'apps'} : [];
			my @an = map { ($_->{'app'} // '') . '(' . ($_->{'count'} // 0) . ')' } grep { ref $_ eq 'HASH' } @{$apps};
			push @out, 'Windows: ' . ($w->{'total'} // 0) . ' total, ' . ($w->{'open'} // 0) . ' open, '
				. ($w->{'minimized'} // 0) . ' minimized, ' . ($w->{'hidden'} // 0) . ' hidden'
				. (@an ? ' | apps: ' . join(', ', @an) : '');
		}
		my $cnt = ref $p->{'counts'} eq 'HASH' ? $p->{'counts'} : {};
		if (%{$cnt}) {
			my @bits;
			for my $k (qw(buttons links inputs dialogs images videos canvases headings)) {
				push @bits, "$k " . ($cnt->{$k} // 0);
			}
			push @out, 'Elements: ' . join(', ', @bits) . ' | DOM nodes: ' . ($p->{'domNodes'} // 0);
		}
		elsif (defined $p->{'domNodes'}) {
			push @out, 'DOM nodes: ' . $p->{'domNodes'};
		}
		my $con = ref $p->{'console'} eq 'HASH' ? $p->{'console'} : {};
		if (%{$con}) {
			push @out, 'Console: ' . ($con->{'errors'} // 0) . ' errors, ' . ($con->{'warnings'} // 0)
				. ' warnings, ' . ($con->{'logs'} // 0) . ' logs';
			my $re = ref $con->{'recentErrors'} eq 'ARRAY' ? $con->{'recentErrors'} : [];
			if (@{$re}) {
				push @out, '  recent errors:';
				my $cap = @{$re} > 6 ? 5 : $#{$re};
				push @out, map { '  - ' . substr("$_", 0, 300) } @{$re}[0 .. $cap];
			}
			my $rw = ref $con->{'recentWarnings'} eq 'ARRAY' ? $con->{'recentWarnings'} : [];
			push @out, '  recent warnings: ' . join(' | ', map { substr("$_", 0, 160) } @{$rw}) if @{$rw};
		}
		my $vt = $p->{'visibleText'} // '';
		$vt = substr($vt, 0, 700) . '...' if length($vt) > 700;
		push @out, 'Visible text: ' . $vt if length $vt;
		if (ref $p->{'selector'} eq 'HASH') {
			my $q = $p->{'selector'};
			if (defined $q->{'error'} && length $q->{'error'}) {
				push @out, 'Selector "' . ($q->{'selector'} // '') . '": ERROR: ' . $q->{'error'};
			}
			else {
				push @out, 'Selector "' . ($q->{'selector'} // '') . '": ' . ($q->{'count'} // 0) . ' match(es)';
				my $matches = ref $q->{'matches'} eq 'ARRAY' ? $q->{'matches'} : [];
				foreach my $m ( @{$matches} ) {
					next unless ref $m eq 'HASH';
					my $line = '  - ' . ($m->{'tag'} // '?');
					$line .= '#' . $m->{'id'} if defined $m->{'id'} && length $m->{'id'};
					$line .= '.' . join('.', split /\s+/, $m->{'className'}) if defined $m->{'className'} && length $m->{'className'};
					$line .= ' [' . ($m->{'visible'} ? 'visible' : 'hidden') . ']';
					if (ref $m->{'rect'} eq 'HASH') {
						$line .= ' ' . $m->{'rect'}{'width'} . 'x' . $m->{'rect'}{'height'}
							. ' at ' . $m->{'rect'}{'x'} . ',' . $m->{'rect'}{'y'};
					}
					my @attrs;
					for my $k (qw(role type name ariaLabel title placeholder alt href)) {
						next unless defined $m->{$k} && !ref $m->{$k} && length $m->{$k};
						push @attrs, $k . '=' . $m->{$k};
					}
					for my $k (qw(disabled checked open expanded)) {
						push @attrs, $k if $m->{$k};
					}
					$line .= ' ' . join(' ', @attrs) if @attrs;
					$line .= ' "' . substr($m->{'text'} // '', 0, 160) . '"' if length($m->{'text'} // '');
					push @out, $line;
				}
			}
		}
		if (ref $p->{'textSearch'} eq 'HASH') {
			my $ts = $p->{'textSearch'};
			if ($ts->{'found'}) {
				push @out, 'Text "' . ($ts->{'text'} // '') . '": found (' . ($ts->{'count'} // 0) . ' occurrence(s))'
					. (length($ts->{'context'} // '') ? ' - "' . $ts->{'context'} . '"' : '');
			}
			else {
				push @out, 'Text "' . ($ts->{'text'} // '') . '": not found in visible text';
			}
		}
	}
	my $out_text = join("\n", @out);
	$out_text = substr($out_text, 0, 8000) . "\n... [trimmed]" if length($out_text) > 8000;
	return { ok => 1, text => $out_text };
}

# One diagnostic report about the JawnOS WebUI on this machine:
#   errors (default) - recent browser JS fatals from staged_fixes, browser
#                      error reports from the Terminal app's log, error-watch
#                      state, and recent error-looking lines from manager.log
#                      and pty.log;
#   logs             - tail of manager.log and pty.log, optional "lines"/"grep";
#   probe            - live headless Chromium load of the WebUI (path default
#                      the ticket landing, usually /manager) with console
#                      errors, exceptions, failed/bad requests and a screenshot;
#   dom              - DOM snapshot of the real connected page(s) with an
#                      optional literal CSS selector query and visible-text
#                      search (no sample window, no JS eval, no screenshot).
# Returns { ok, text, image? } or { ok => 0, error }. Never dies.
sub coding_webui_report {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $mode = lc((defined $opt->{'mode'} && !ref $opt->{'mode'}) ? "$opt->{'mode'}" : 'errors');
	$mode = 'errors' unless $mode =~ /^(?:errors|logs|probe|live|dom)$/;
	my $host = eval { &subs::machine_hostname() } // '';
	my $sig = eval { &subs::agent_host_sig() } // '';
	if ($mode eq 'live') {
		return &coding_webui_live_report($opt);
	}
	if ($mode eq 'dom') {
		return &coding_webui_dom_report($opt);
	}
	if ($mode eq 'probe') {
		my $p = &coding_webui_probe($opt);
		return { ok => 0, error => $p->{'error'} } unless $p->{'ok'};
		my $d = $p->{'data'} || {};
		my @out;
		push @out, 'Live WebUI probe' . (length $host ? " on $host" : '')
			. ($p->{'ticket'} ? ' (with the local ticket)' : ' (no ticket found; this may be the Gate page)');
		push @out, 'URL: ' . ($d->{'finalUrl'} // '') if length($d->{'finalUrl'} // '');
		push @out, 'Title: ' . ($d->{'title'} // '') . ' | readyState: ' . ($d->{'readyState'} // '')
			. ' | DOM nodes: ' . ($d->{'nodes'} // 0)
			. ' | start menu: ' . ($d->{'hasStartMenu'} ? 'yes' : 'NO');
		my $visible = $d->{'text'} // '';
		$visible = substr($visible, 0, 700) . '...' if length($visible) > 700;
		push @out, 'Visible text: ' . $visible if length $visible;
		my $errors = 0;
		for my $pair ( [ 'Exceptions', $d->{'exceptions'} ], [ 'Console errors', $d->{'consoleErrors'} ],
			[ 'Console warnings', $d->{'consoleWarnings'} ], [ 'Failed requests', $d->{'failedRequests'} ],
			[ 'Bad responses', $d->{'badResponses'} ] ) {
			my ($name, $list) = @{$pair};
			next unless ref $list eq 'ARRAY' && @{$list};
			$errors += scalar @{$list} unless $name eq 'Console warnings';
			push @out, "$name (" . scalar(@{$list}) . "):";
			my $cap = @{$list} > 12 ? 11 : $#{$list};
			push @out, map { '  - ' . substr("$_", 0, 500) } @{$list}[0 .. $cap];
		}
		push @out, 'No console errors, exceptions, failed requests or bad responses.'
			unless $errors;
		if (ref $d->{'consoleLogs'} eq 'ARRAY' && @{$d->{'consoleLogs'}}) {
			my $logs = $d->{'consoleLogs'};
			push @out, 'Console messages (' . scalar(@{$logs}) . '):';
			my $cap = @{$logs} > 10 ? 9 : $#{$logs};
			push @out, map { '  - ' . substr("$_", 0, 400) } @{$logs}[0 .. $cap];
		}
		my $net = ref $d->{'network'} eq 'ARRAY' ? $d->{'network'} : [];
		if (@{$net}) {
			my ($bad, $bytes) = (0, 0);
			foreach my $r ( @{$net} ) {
				next unless ref $r eq 'HASH';
				$bad++ if ($r->{'failed'} // '') ne '' || ($r->{'status'} || 0) >= 400;
				$bytes += ($r->{'bytes'} || 0);
			}
			push @out, 'Network: ' . scalar(@{$net}) . " requests, $bad failed/bad, $bytes bytes transferred";
			my @rows = sort { ($b->{'durationMs'} // 0) <=> ($a->{'durationMs'} // 0) } grep { ref $_ eq 'HASH' } @{$net};
			my $cap = @rows > 12 ? 11 : $#rows;
			push @out, map {
				my $r = $_;
				'  - ' . ($r->{'method'} // '?') . ' ' . ($r->{'status'} || 'ERR')
					. (($r->{'failed'} // '') ne '' ? " ($r->{'failed'})" : '')
					. ' ' . ($r->{'type'} // '')
					. (defined $r->{'durationMs'} ? " $r->{'durationMs'}ms" : '')
					. (defined $r->{'bytes'} ? " $r->{'bytes'}B" : '')
					. ' ' . substr(($r->{'url'} // ''), 0, 300)
			} @rows[0 .. $cap];
			push @out, '  ... ' . (scalar(@rows) - 12) . ' more requests (not shown)' if @rows > 12;
		}
		my $perf = ref $d->{'performance'} eq 'HASH' ? $d->{'performance'} : {};
		my $timing = ref $perf->{'timing'} eq 'HASH' ? $perf->{'timing'} : undef;
		my $metrics = ref $perf->{'metrics'} eq 'HASH' ? $perf->{'metrics'} : {};
		if ($timing || %{$metrics} || $perf->{'resourceCount'}) {
			my @bits;
			if ($timing) {
				push @bits, 'TTFB ' . ($timing->{'ttfbMs'} // 0) . 'ms',
					'DOMContentLoaded ' . ($timing->{'domContentLoadedMs'} // 0) . 'ms',
					'load ' . ($timing->{'loadEventMs'} // 0) . 'ms',
					'transfer ' . ($timing->{'transferBytes'} // 0) . 'B';
			}
			push @bits, 'resources ' . ($perf->{'resourceCount'} // 0) if exists $perf->{'resourceCount'};
			for my $k (qw(JSHeapUsedSize JSHeapTotalSize Nodes Documents LayoutCount RecalcStyleCount ScriptDuration TaskDuration)) {
				push @bits, "$k " . $metrics->{$k} if defined $metrics->{$k};
			}
			my $mem = ref $perf->{'memory'} eq 'HASH' ? $perf->{'memory'} : undef;
			push @bits, 'JS heap used ' . $mem->{'usedBytes'} . 'B' if $mem && $mem->{'usedBytes'};
			push @out, 'Performance: ' . join(' | ', @bits) if @bits;
			my $slow = ref $perf->{'slowestResources'} eq 'ARRAY' ? $perf->{'slowestResources'} : [];
			if (@{$slow}) {
				push @out, 'Slowest resources:';
				my $cap = @{$slow} > 5 ? 4 : $#{$slow};
				push @out, map { '  - ' . ($_->{'durationMs'} // 0) . 'ms ' . ($_->{'transferBytes'} // 0) . 'B ' . substr(($_->{'name'} // ''), 0, 300) } @{$slow}[0 .. $cap];
			}
		}
		my $st = ref $d->{'storage'} eq 'HASH' ? $d->{'storage'} : {};
		push @out, &subs::coding_webui_storage_lines($st) if %{$st};
		return { ok => 1, text => join("\n", @out), image => $p->{'image'} };
	}
	my @out;
	push @out, 'WebUI diagnostics on ' . (length $host ? $host : 'this machine')
		. (length $sig ? " ($sig)" : '');
	my $tail = sub {
		my ($file, $wanted, $grep, $chunk) = @_;
		$chunk ||= 65536;
		return [] unless defined $file && -r $file;
		my $size = -s $file;
		open(my $fh, '<:raw', $file) or return [];
		my $start = $size > $chunk ? $size - $chunk : 0;
		seek($fh, $start, 0);
		my $raw = '';
		{ local $/; $raw = <$fh> // ''; }
		close $fh;
		my @lines = split /\r?\n/, $raw;
		shift @lines if $start > 0 && @lines;
		@lines = grep { /$grep/i } @lines if defined $grep && length $grep;
		return [] unless @lines;
		@lines = @lines[ -$wanted .. -1 ] if @lines > $wanted;
		return \@lines;
	};
	if ($mode eq 'logs') {
		my $lines = (defined $opt->{'lines'} && "$opt->{'lines'}" =~ /^\d+$/) ? $opt->{'lines'} + 0 : 40;
		$lines = 10 if $lines < 10;
		$lines = 200 if $lines > 200;
		my $grep = (defined $opt->{'grep'} && !ref $opt->{'grep'}) ? "$opt->{'grep'}" : '';
		$grep =~ s/^\s+|\s+$//g;
		$grep = substr($grep, 0, 100);
		my $found = 0;
		for my $name ( 'manager.log', 'pty.log' ) {
			my $path = &subs::home("~/$name");
			my $rows = $tail->($path, $lines, length($grep) ? $grep : undef, 131072);
			next unless @{$rows};
			$found++;
			push @out, "--- $name (last " . scalar(@{$rows}) . ' lines' . (length $grep ? " matching /$grep/i" : '') . ') ---';
			push @out, map { substr($_, 0, 500) } @{$rows};
		}
		push @out, 'No readable manager.log or pty.log on this machine.' unless $found;
	} else {
		my $watch = eval { &subs::setting_grabber({ app => 'mail', setting => 'error_watch' }) } // '';
		push @out, 'Error watch: ' . (($watch eq 'on') ? 'on' : 'off (browser fatals are only recorded while it is on)');
		my $rows = eval {
			&subs::db_query("select source, sample, tally, status, coalesce(last_seen, server_time, '') as seen from staged_fixes where source = 'js' order by cast(coalesce(last_seen, server_time, '0') as integer) desc limit 12")->hashes
		} || [];
		if (@{$rows}) {
			push @out, 'Recent browser JS fatals (staged_fixes, source=js): ' . scalar(@{$rows});
			foreach my $row ( @{$rows} ) {
				my $sample = $row->{'sample'} // '';
				$sample =~ s/\s+/ /g;
				$sample = substr($sample, 0, 500);
				push @out, '  - [' . ($row->{'status'} // '?') . ', x' . ($row->{'tally'} // 1) . '] ' . $sample;
			}
		}
		else {
			push @out, 'No browser JS fatals recorded in staged_fixes (source=js).';
		}
		my $term_raw = eval { &subs::setting_grabber({ app => 'terminal', setting => 'errors' }) } // '';
		my $term = length "$term_raw" ? eval { decode_json("$term_raw") } : undef;
		if (ref $term eq 'ARRAY' && @{$term}) {
			my @recent = @{$term}[ (@{$term} > 10 ? scalar(@{$term}) - 10 : 0) .. $#{$term} ];
			push @out, 'Recent Terminal browser error reports (' . scalar(@recent) . ' of ' . scalar(@{$term}) . '):';
			foreach my $e ( @recent ) {
				next unless ref $e eq 'HASH';
				my $msg = $e->{'msg'} // $e->{'message'} // '';
				$msg =~ s/\s+/ /g;
				push @out, '  - ' . ($e->{'code'} // 'browser') . ': ' . substr($msg, 0, 400);
			}
		}
		my $err_re = qr/(?:error|fatal|warn|exception|uncaught|failed|traceback)/i;
		for my $name ( 'manager.log', 'pty.log' ) {
			my $path = &subs::home("~/$name");
			my $lines = $tail->($path, 12, $err_re, 131072);
			next unless @{$lines};
			push @out, "--- $name, recent error-like lines (last " . scalar(@{$lines}) . ') ---';
			push @out, map { substr($_, 0, 400) } @{$lines};
		}
	}
	my $text = join "\n", @out;
	$text = substr($text, 0, 7000) . "\n... [trimmed]" if length($text) > 7000;
	return { ok => 1, text => $text };
}

sub coding_terminal_destructive {
	my ($command) = @_;
	$command = defined $command ? "$command" : '';
	return '' unless length $command;
	foreach my $row ( @CODING_TERMINAL_RISK ) {
		return $row->[1] if $command =~ $row->[0];
	}
	return '';
}

# The audit record keeps what ran, never a secret it carried. Obvious secret
# shapes are masked: a --password/token argument, a KEY=value whose name says
# secret, and a bearer token. The panel shows the same masked text, so the log
# and the person's screen never hold the value.
sub coding_terminal_redact {
	my ($command) = @_;
	my $text = defined $command ? "$command" : '';
	$text =~ s{((?:--?(?:password|passwd|token|secret|api[-_]?key|authorization)\b(?:=|\s+)))("[^"]*"|'[^']*'|\S+)}{$1 . '***'}gie;
	$text =~ s{\b((?:PASSWORD|PASSWD|TOKEN|SECRET|API_KEY|AUTHORIZATION|AWS_SECRET_ACCESS_KEY)\s*=\s*)("[^"]*"|'[^']*'|\S+)}{$1 . '***'}gie;
	$text =~ s{\b(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}}{$1 . '***'}gie;
	return $text;
}

# How many turns a child one parent hands a task to may take, and how many
# children one run may use. A child now gets the parent's own turn-budget shape
# by default: a bounded child that ran out of turns mid-investigation cost more
# than the guardrail saved.
our $coding_child_turns = 60;
our $coding_child_turns_max = 300;

# How much of the live answer the panel keeps while the model is thinking. The
# newest text is the useful part, so the tail is kept and the cut is marked.
our $coding_live_bytes = 4000;

# How many subagents one run may start (the fallback when no setting is
# readable), and how deep one may go. A child is depth 1, so the depth check
# refuses a child that asks for another child.
our $coding_child_max = 30;
# Depth cap for nested subagents: the run's own child is depth 0, a child of a
# child depth 1, and a child at $coding_child_depth may not start another (so
# up to $coding_child_depth + 1 levels of subagents). A tree of nested children
# under one run shares $coding_child_tree_max spawns, so recursion cannot
# multiply model spend without bound.
our $coding_child_depth = 2;
our $coding_child_tree_max = 12;

# A child's live stream is bounded on purpose: one event keeps at most this much
# of a reasoning or answer, the parent shows at most this many one-line steps,
# and one child's event file stops growing at this many bytes. Ten children must
# not be able to make a run snapshot large.
our $coding_child_event_bytes = 1200;
our $coding_child_steps_max = 6;
our $coding_child_event_file_bytes = 200_000;

# One reply may carry several independent read-only actions as
# {"actions":[...]}: they run server-side in that one turn and their answers
# come back together, so a batch of reads costs one model call (and one
# resend of the prompt and history) instead of one call per read. Bounded
# like every other answer the loop hands back: at most this many actions,
# each item trimmed to $coding_batch_item_chars, the whole observation to
# $coding_batch_total_chars. The item cap has to pass a whole typical
# function - probe-edit-3 gave up because batched symbol reads of the pin
# helpers were cut at 2400 chars, before the pin-row text a patch needs
# verbatim - so it sits at a full sub's worth, and the total still bounds
# the turn. Writes never batch: patch has its own multi-hunk form, and
# run/test/say/done/agent stay single actions because they act on the
# tree, the purse or the conversation itself.
our $coding_batch_max = 6;
our $coding_batch_item_chars = 6000;
our $coding_batch_total_chars = 14000;

# The configured cap: Configure -> Plat -> Coding -> Subagents. A missing,
# empty or non-numeric setting falls back to the same thirty, zero turns
# subagents off, and anything above thirty is capped at thirty.
sub coding_child_max_setting {
	my $n = &subs::setting_grabber({ app => 'mail', setting => 'coding_subagents' });
	return $coding_child_max unless defined $n && "$n" =~ /^[0-9]+$/;
	$n = $n + 0;
	return $coding_child_max if $n > $coding_child_max;
	return $n;
}

# The configured turn budget for one child: Configure -> Plat -> Coding ->
# Subagent turns. A missing, empty or non-numeric setting falls back to the
# same sixty; the loop always gets at least one turn and at most three hundred,
# the same shape as the run's own turn budget (coding_run_turn_max).
sub coding_child_turns_setting {
	my $n = &subs::setting_grabber({ app => 'mail', setting => 'coding_child_turns' });
	return $coding_child_turns unless defined $n && "$n" =~ /^[0-9]+$/;
	$n = $n + 0;
	return $coding_child_turns_max if $n > $coding_child_turns_max;
	return 1 if $n < 1;
	return $n;
}

# A commit is the one coding action that writes the repo's history, so it waits
# for a person when review is on. The setting is on unless it was explicitly
# turned off: a missing or empty row means the default, not "off".
sub coding_review_setting {
	my $v = &subs::setting_grabber({ app => 'mail', setting => 'coding_review' });
	return 1 unless defined $v && length "$v";
	$v = "$v";
	$v =~ s/^\s+|\s+$//g;
	return lc($v) eq 'off' ? 0 : 1;
}

# The volatile time/zone line the run puts in the instruction beside its
# history, never in the stable system prompt: a changing line at the head of a
# request makes every provider's prefix cache miss, and the whole conversation
# behind it is re-read at the full rate. The shared Clock helper reads the house
# zone and says stored timestamps are epoch ms, so the model does not borrow the
# box's UTC or the LLM host's zone.
sub coding_time_line {
	return &subs::clock_agent_time_line();
}

# A conversation name keyed the same way every other coding setting keys it.
sub coding_conversation_key {
	my ($conversation) = @_;
	$conversation = '' unless defined $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	return length $conversation ? $conversation : 'coding';
}

# The thread's privacy scope: one stable, thread-unique identifier used for its
# sealed placeholder vault. Subagents inherit it through the run options, so
# the same value keeps the same token across the parent, the children and every
# tool call while another thread never shares the map.
sub coding_privacy_scope {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $scope = eval { &subs::privacy_scope_for_thread('coding', $name) };
	return $scope if defined $scope && !ref $scope && length $scope;
	require Digest::SHA;
	return substr(Digest::SHA::sha256_hex("jawnos-coding-scope\0" . $name), 0, 32);
}

# The agent id this Coding thread uses on the shared claim board: a run's
# tool shells carry the same value in JAWNOS_AGENT (Manager::coding_execute),
# and the run loop uses it to pick up unread notes on the next observation.
# An inherited JAWNOS_AGENT wins, matching the child-tool convention.
sub coding_claim_agent {
	my ($scope) = @_;
	my $env = $ENV{'JAWNOS_AGENT'};
	return $env if defined $env && length $env;
	$scope = defined $scope && !ref $scope ? "$scope" : '';
	return length $scope ? "coding-agent/$scope" : 'coding-agent';
}

# The thread's displayed title (the coding chat header and the rail row): the
# thread agent's chosen name shortened to seven letters, then the thread title
# ("George: Fix the build"). A thread whose agent has not taken a name keeps
# the bare title.
sub coding_agent_title {
	my ($conversation, $title, $common) = @_;
	$title = defined $title && !ref $title ? "$title" : '';
	return '' unless length $title;
	my $scope = eval { &coding_privacy_scope($conversation) } // '';
	return $title unless defined $scope && !ref $scope && length $scope;
	my $agent = "coding-agent/$scope";
	if (!defined $common || ref $common || !length $common) {
		$common = eval { &subs::claim_message_common_dir(&subs::coding_repo()) } // '';
	}
	return $title unless defined $common && length $common;
	my $name = (($_subs_provides->('agent_name_for'))) ? eval { &subs::agent_name_for($common, $agent) } : '';
	$name = '' unless defined $name && !ref $name;
	return $title unless length $name;
	my $short = (($_subs_provides->('shorthand_name'))) ? eval { &subs::shorthand_name($name, 7) } : '';
	$short = '' unless defined $short && !ref $short;
	return $title unless length $short;
	# Already prefixed (a peer's row relayed through /manager/agents/list):
	# never stack the name twice.
	return $title if index($title, "$short: ") == 0;
	return "$short: $title";
}

# The thread agent's chosen human name (full), or '' when it has none yet. The
# chat header beside the diff tally and the thread route carry it so a person
# sees the agent by name rather than its privacy-scope id.
sub coding_agent_name {
	my ($conversation, $common) = @_;
	my $scope = eval { &coding_privacy_scope($conversation) } // '';
	return '' unless defined $scope && !ref $scope && length $scope;
	my $agent = "coding-agent/$scope";
	if (!defined $common || ref $common || !length $common) {
		$common = eval { &subs::claim_message_common_dir(&subs::coding_repo()) } // '';
	}
	return '' unless defined $common && length $common;
	my $name = (($_subs_provides->('agent_name_for'))) ? eval { &subs::agent_name_for($common, $agent) } : '';
	return defined $name && !ref $name ? "$name" : '';
}

# The volatile identity line a Coding run (and its subagents, which share the
# thread's scope) sees beside the clock: the thread's agent id, its chosen
# human-readable name (or how to pick one), and the active names so it does not
# duplicate another agent. Names live on the shared claim board
# (Domain/AgentNames.pm); an unreadable board leaves only the agent id.
sub coding_agent_line {
	my ($scope, $common) = @_;
	my $agent = &coding_claim_agent($scope);
	return '' unless defined $agent && length $agent;
	if (!defined $common || !length $common) {
		$common = eval { &subs::claim_message_common_dir(&subs::coding_repo()) } // '';
	}
	return "Agent identity: $agent" unless defined $common && length $common;
	my $name = (($_subs_provides->('agent_name_for'))) ? eval { &subs::agent_name_for($common, $agent) } : '';
	$name = '' unless defined $name;
	my $rows = (($_subs_provides->('agent_name_list'))) ? eval { &subs::agent_name_list($common) } : [];
	$rows = [] unless ref $rows eq 'ARRAY';
	my @bits = map { "$_->{'name'} ($_->{'agent'})" } grep { ref $_ eq 'HASH' } @$rows;
	if (@bits > 30) { my $more = @bits - 30; @bits = @bits[0 .. 29]; push @bits, "+$more more"; }
	my $active = @bits ? join(', ', @bits) : '(none)';
	if (length $name) {
		return "Agent identity: $agent; your name is \"$name\". Active names: $active. Other agents can address you by that name in team messages (team:<id>/<name> or to <name>) and claim messages.";
	}
	my $sugg = (($_subs_provides->('agent_name_suggestions'))) ? eval { &subs::agent_name_suggestions($common, seed => $agent) } : undef;
	my $rec = (ref $sugg eq 'HASH' && ref $sugg->{'recommended'} eq 'HASH') ? $sugg->{'recommended'} : {};
	my $rf = (defined $rec->{'female'} && !ref $rec->{'female'}) ? "$rec->{'female'}" : '';
	my $rm = (defined $rec->{'male'} && !ref $rec->{'male'}) ? "$rec->{'male'}" : '';
	my @parts;
	push @parts, "\"$rf\" (female)" if length $rf;
	push @parts, "\"$rm\" (male)" if length $rm;
	my $tip = @parts
		? 'Recommended names: ' . join(' or ', @parts) . ' - set one with the team verb: {"action":"team","do":"name","name":"<name>"}.'
		: 'Ask the team verb name without a name for two recommended names, one female and one male.';
	return "Agent identity: $agent; you have no name yet. Active names: $active. $tip Names are 3-40 letters, digits, spaces, . _ ' - and not in that list; other agents can then address you by that name.";
}

# Read the shared board's messages for unread high-priority or emergency notes
# addressed to this agent (or broadcast to all) and return the compact suffix
# to append to the turn's observation. The cache is per run, so each message
# file is opened once; delivered ids are recorded per agent like the MCP server.
sub coding_claim_messages_note {
	my ($common, $agent, $cache) = @_;
	return '' unless defined $common && length $common && defined $agent && length $agent;
	my $msgs = eval {
		&subs::claim_message_take({
			messages_dir  => &subs::claim_message_messages_dir($common),
			delivered_dir => &subs::claim_message_delivered_dir($common),
			agent         => $agent,
			cache         => $cache,
		});
	};
	return '' unless ref $msgs eq 'ARRAY' && @$msgs;
	return &subs::claim_message_suffix($msgs);
}

# ---- team idle wake --------------------------------------------------------
# An idle house Coding thread addressed by a team assign is woken by queuing a
# NEW observation run that reads its team mailbox and acks (docs/agent-teams.md,
# design note 00000081). The five-second utility tick calls this beside the
# board watcher, so a parked or between-turns worker does not poll and a live
# turn is never interrupted: a run already in flight is skipped (its existing
# piggyback delivers the assign on the next observation), and a thread with no
# model configured is skipped. Each assignment attempt wakes at most once
# (keyed by corr, attempts and worker), so a thread that wakes and never acks
# is not woken in a loop; a requeued attempt or a new assign changes the key.
# A Coding-thread member (agent coding-agent/...) with a thread conversation is
# woken on the machine its coding host resolves to: local here, or forwarded to
# the peer's /manager/agent/host/wake when the conversation's host is remote
# (e.g. the IDE machine dropdown is set to dev).
sub coding_team_wake_tick {
	my (%o) = @_;
	my $common = (defined $o{'common'} && !ref $o{'common'} && length $o{'common'}) ? "$o{'common'}" : '';
	if (!length $common) {
		my ($rc, $root) = eval { &subs::land_queue_git('rev-parse', '--show-toplevel') };
		$root =~ s/\s+$// if defined $root;
		$common = eval { &subs::claim_message_common_dir($root) } // ''
			if $rc == 0 && defined $root && length $root;
	}
	return { ok => 0, error => 'no claim board', woken => 0, skipped => 0 } unless length $common;
	my $teams_dir = eval { &subs::agent_team_teams_dir($common) } // '';
	return { ok => 0, error => 'no team board', woken => 0, skipped => 0 }
		unless defined $teams_dir && length $teams_dir && -d $teams_dir;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $enqueue = ref $o{'enqueue'} eq 'CODE' ? $o{'enqueue'} : \&coding_run_enqueue;
	my $current = ref $o{'current'} eq 'CODE' ? $o{'current'} : \&coding_run_current;
	my $config  = ref $o{'config'}  eq 'CODE' ? $o{'config'}  : \&coding_conversation_config;
	my $host_for     = ref $o{'host_for'}     eq 'CODE' ? $o{'host_for'}     : \&subs::agent_host_for;
	my $host_default = ref $o{'host_default'} eq 'CODE' ? $o{'host_default'} : \&subs::agent_host_default;
	my $host_resolve = ref $o{'host_resolve'} eq 'CODE' ? $o{'host_resolve'} : \&subs::agent_host_resolve;
	my $forward = ref $o{'forward'} eq 'CODE' ? $o{'forward'} : sub {
		my ($host, $thread, $prompt, $tid, $corr, $worker) = @_;
		return &subs::agent_host_forward($host, 'post', '/manager/agent/host/wake',
			{ conversation => $thread, task => $prompt, team => $tid, corr => $corr, worker => $worker },
			{ connect_timeout => 3, inactivity_timeout => 8, request_timeout => 15 });
	};
	my $msgdir = eval { &subs::agent_team_messages_dir($common) } // '';
	my $record_wake = sub {
		my ($tid, $corr, $worker, $attempts, $key, %f) = @_;
		my $ok = eval {
			&subs::agent_team_with_lock($common, sub {
				my ($fresh) = &subs::agent_team_load($common, $tid);
				return 0 unless ref $fresh eq 'HASH' && ref $fresh->{'assignments'} eq 'HASH';
				my $fa = $fresh->{'assignments'}{$corr};
				return 0 unless ref $fa eq 'HASH' && (($fa->{'state'} // 'queued') eq 'queued');
				return 0 unless (($fa->{'worker'} // '') eq $worker);
				return 0 unless (($fa->{'attempts'} // 1) + 0) == $attempts;
				if ($f{'success'}) {
					$fa->{'wake_key'} = $key;
					$fa->{'last_wake_at'} = $now;
					$fa->{'last_wake_run'} = $f{'run'} if defined $f{'run'} && length $f{'run'};
					$fa->{'last_wake_forward'} = $f{'forward'} if defined $f{'forward'} && length $f{'forward'};
					$fa->{'last_wake_skipped'} = $f{'skipped'} if defined $f{'skipped'} && length $f{'skipped'};
					delete @{$fa}{qw(wake_try_key wake_try_at)};
				}
				else {
					$fa->{'wake_try_key'} = $key;
					$fa->{'wake_try_at'} = $now;
					$fa->{'last_wake_error'} = $f{'error'} if defined $f{'error'} && length $f{'error'};
				}
				$fa->{'updated_at'} = $now;
				&subs::agent_team_save($common, $fresh);
				return 1;
			});
		};
		return $ok ? 1 : 0;
	};
	my (@woken, @skipped);
	opendir(my $dh, $teams_dir)
		or return { ok => 1, woken => 0, skipped => 0, woken_list => [], skipped_list => [] };
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $roster = eval { &subs::agent_team_read_json("$teams_dir/$name") };
		next unless ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH' && ref $roster->{'assignments'} eq 'HASH';
		my $tid = $roster->{'id'} // '';
		next unless length $tid;
		for my $corr (sort keys %{ $roster->{'assignments'} }) {
			my $a = $roster->{'assignments'}{$corr};
			next unless ref $a eq 'HASH';
			next unless (($a->{'state'} // 'queued') eq 'queued');
			my $worker = $a->{'worker'} // '';
			next unless defined $worker && length $worker;
			my $member = $roster->{'members'}{$worker};
			next unless ref $member eq 'HASH';
			my $thread = $member->{'thread'} // '';
			next unless length $thread;
			next unless $worker =~ /^coding-agent(?:\/|$)/;
			my $attempts = ($a->{'attempts'} // 1) + 0;
			my $key = join(':', $corr, $attempts, $worker);
			next if defined $a->{'wake_key'} && $a->{'wake_key'} eq $key;
			if (defined $a->{'wake_try_key'} && $a->{'wake_try_key'} eq $key
				&& ($a->{'wake_try_at'} // 0) && ($now - $a->{'wake_try_at'}) < 30) {
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => 'retry_wait' };
				next;
			}
			# Which machine owns the conversation's coding host: the IDE machine
			# dropdown (agent_host_for) and, when unset, the house default coding
			# box (agent_host_default, e.g. dev). A roster's 'local' is relative to
			# wherever the thread started, so it never decides. A remote host gets
			# the wake forwarded to its manager; an unknown host is skipped.
			my $ch = eval { $host_for->($thread) };
			$ch = '' unless defined $ch && !ref $ch;
			if (!length $ch) {
				my $mh = $member->{'host'} // '';
				$mh = '' unless defined $mh && !ref $mh;
				$ch = (length $mh && lc($mh) ne 'local') ? $mh : (eval { $host_default->() } // '');
				$ch = '' unless defined $ch && !ref $ch;
			}
			my @res = eval { $host_resolve->($thread, undef, $ch) };
			my $resolved = @res ? $res[0] : 'local';
			my $herr = @res > 2 ? $res[2] : undef;
			if (defined $herr && length $herr) {
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => 'unknown_host', host => $ch };
				next;
			}
			my $remote = (defined $resolved && length $resolved && lc($resolved) ne 'local') ? $resolved : '';
			my $from = '';
			my $text = '';
			my $mid = $a->{'message_id'} // '';
			if (length $mid && length $msgdir) {
				my $m = eval { &subs::agent_team_read_json("$msgdir/$mid.json") };
				if (ref $m eq 'HASH') {
					$from = $m->{'from'} // '';
					$text = $m->{'text'} // '';
				}
			}
			$text =~ s/\s+/ /g;
			$text = substr($text, 0, 1200) . '...' if length $text > 1200;
			my $prompt = "Team $tid assignment $corr from " . (length($from) ? $from : 'leader') . ": "
				. (length($text) ? $text : '(see the team mailbox)') . "\n"
				. "You are worker $worker on team $tid. Read the team mailbox and act now: "
				. "agent_teams.pl receive --id $tid --agent $worker --json ; "
				. "ack with --type ack --corr $corr ; do the work in your worktree, "
				. "then post result with the same --corr. "
				. "(Idle-push wake: the assignment is already in your mailbox.)";
			if (length $remote) {
				my $reply = eval { $forward->($remote, $thread, $prompt, $tid, $corr, $worker) };
				my $ferr = $@ ? "$@" : '';
				if (!length $ferr && ref $reply eq 'HASH' && $reply->{'ok'}) {
					my $run = defined $reply->{'run'} && !ref $reply->{'run'} ? "$reply->{'run'}" : '';
					my $pskip = defined $reply->{'skipped'} && !ref $reply->{'skipped'} ? "$reply->{'skipped'}" : '';
					my $saved = $record_wake->($tid, $corr, $worker, $attempts, $key,
						success => 1, run => $run, forward => $remote, skipped => $pskip);
					push @woken, {
						team => $tid, corr => $corr, worker => $worker, thread => $thread,
						run => $run, via => 'forward', forwarded_to => $remote,
						(length $pskip ? (peer_skipped => $pskip) : ()),
						recorded => ($saved ? 1 : 0),
					};
					next;
				}
				my $msg = length $ferr ? $ferr
					: (ref $reply eq 'HASH' ? ($reply->{'error'} // 'the host did not queue the wake') : 'the host did not answer');
				$msg =~ s/\s+/ /g;
				$record_wake->($tid, $corr, $worker, $attempts, $key, success => 0, error => $msg);
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => "forward_failed: $msg", host => $remote };
				next;
			}
			my $cur = eval { $current->($thread) } || {};
			my $cstate = ref $cur eq 'HASH' ? ($cur->{'state'} // '') : '';
			if ($cstate eq 'queued' || $cstate eq 'active' || $cstate eq 'thinking'
				|| $cstate eq 'subagents' || $cstate eq 'awaiting_approval') {
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => 'in_flight' };
				next;
			}
			my $cfg = eval { $config->($thread) } || {};
			my $model = ref $cfg eq 'HASH' ? ($cfg->{'model'} // '') : '';
			if (!length $model) {
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => 'no_model' };
				next;
			}
			my $run = eval { $enqueue->($prompt, $thread, undef, '') };
			my $erre = $@ ? "$@" : '';
			if (length $erre) {
				$erre =~ s/\s+/ /g;
				$record_wake->($tid, $corr, $worker, $attempts, $key, success => 0, error => $erre);
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => "enqueue_failed: $erre" };
				next;
			}
			next unless defined $run && length $run;
			my $saved = $record_wake->($tid, $corr, $worker, $attempts, $key, success => 1, run => $run);
			push @woken, { team => $tid, corr => $corr, worker => $worker, thread => $thread, run => $run, via => 'local', recorded => ($saved ? 1 : 0) };
		}
	}
	return { ok => 1, woken => scalar(@woken), skipped => scalar(@skipped),
		forwarded => scalar(grep { ($_->{'via'} // '') eq 'forward' } @woken),
		woken_list => \@woken, skipped_list => \@skipped };
}

# ---- plain message idle wake ------------------------------------------------
# A house Coding thread addressed by a plain (non-assign) high-priority or
# emergency claim/team message is woken the same cooperative way the team
# assign tick wakes it: a NEW observation run is enqueued to read its inbox,
# and a live turn is never interrupted. The message store sunders every runtime
# (the same messages/ dir claims and teams share); a message names a Coding
# thread as coding-agent/<scope> (to, to_agents, or the owner of a to_claims
# claim), so the scope is mapped back to its conversation through the
# conversation registry. Each message wakes one conversation at most once
# (keyed by message id + agent).
sub coding_message_wake_tick {
	my (%o) = @_;
	my $common = (defined $o{'common'} && !ref $o{'common'} && length $o{'common'}) ? "$o{'common'}" : '';
	if (!length $common) {
		my ($rc, $root) = eval { &subs::land_queue_git('rev-parse', '--show-toplevel') };
		$root =~ s/\s+$// if defined $root;
		$common = eval { &subs::claim_message_common_dir($root) } // ''
			if $rc == 0 && defined $root && length $root;
	}
	return { ok => 0, error => 'no claim board', woken => 0, skipped => 0 } unless length $common;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $enqueue = ref $o{'enqueue'} eq 'CODE' ? $o{'enqueue'} : \&coding_run_enqueue;
	my $current = ref $o{'current'} eq 'CODE' ? $o{'current'} : \&coding_run_current;
	my $config  = ref $o{'config'}  eq 'CODE' ? $o{'config'}  : \&coding_conversation_config;
	my $registry = ref $o{'registry'} eq 'CODE' ? $o{'registry'} : sub {
		return [] unless ($_subs_provides->('agent_store_registry'));
		my $rows = eval { &subs::agent_store_registry() };
		return ref $rows eq 'ARRAY' ? $rows : [];
	};
	my $scope_for = ref $o{'scope_for'} eq 'CODE' ? $o{'scope_for'} : \&coding_privacy_scope;
	my $mdir = eval { &subs::claim_message_messages_dir($common) } // '';
	my $cdir = eval { &subs::claim_message_messages_dir($common) } // '';
	return { ok => 0, error => 'no message board', woken => 0, skipped => 0 }
		unless length $mdir && -d $mdir;
	$cdir =~ s{/messages$}{};
	my $state_path = "$common/agent-claims/message_wake.json";
	my $seen = {};
	if (-f $state_path) {
		$seen = eval { &subs::agent_team_read_json($state_path) } || {};
	}
	# The scope -> conversation map, computed once per tick from the registry.
	my %scope_conv;
	for my $row (@{ $registry->() }) {
		next unless ref $row eq 'HASH';
		my $kind = defined $row->{'kind'} && length $row->{'kind'} ? $row->{'kind'} : 'coding';
		next unless $kind eq 'coding';
		my $name = $row->{'name'} // '';
		next unless length $name;
		my $scope = eval { $scope_for->($name) } // '';
		return '' unless defined $scope && length $scope;
		$scope_conv{"coding-agent/$scope"} = $name;
	}
	return { ok => 1, woken => 0, skipped => 0, woken_list => [], skipped_list => [] }
		unless %scope_conv;
	# Every addressed message wakes an idle Coding thread; standby members use
	# the same path with their roster status cleared after the wake.
	my $standby = eval { &subs::agent_team_standby_agents($common) } || {};
	$standby = {} unless ref $standby eq 'HASH';
	opendir(my $dh, $mdir) or return { ok => 1, woken => 0, skipped => 0, woken_list => [], skipped_list => [] };
	my @ids = sort { $a <=> $b } map { /^(\d+)\.json$/ ? $1 : () } readdir($dh);
	closedir $dh;
	@ids = @ids[ -300 .. $#ids ] if @ids > 300;
	my (@woken, @skipped);
	my $changed = 0;
	for my $id (@ids) {
		# Stat-keyed decode cache: this tick runs every 5s in the long-lived
		# utility worker, so an unchanged message file is decoded once per
		# process, not once per tick (the returned hash is read-only here).
		my $m = &subs::claim_message_read_cached("$mdir/$id.json");
		next unless ref $m eq 'HASH';
		my $piggy = &subs::claim_message_is_piggyback($m);
		next unless $piggy || %$standby;
		for my $agent (sort keys %scope_conv) {
			my $is_standby = $standby->{$agent} ? 1 : 0;
			next unless $piggy || $is_standby;
			next unless &subs::claim_message_matches_agent($m, $agent, { claims_dir => $cdir });
			my $thread = $scope_conv{$agent};
			my $key = "$id|$agent";
			next if $seen->{$key};
			my $cur = eval { $current->($thread) } || {};
			my $cstate = ref $cur eq 'HASH' ? ($cur->{'state'} // '') : '';
			if ($cstate eq 'queued' || $cstate eq 'active' || $cstate eq 'thinking'
				|| $cstate eq 'subagents' || $cstate eq 'awaiting_approval') {
				push @skipped, { message => $id, thread => $thread, agent => $agent, reason => 'in_flight' };
				next;
			}
			my $cfg = eval { $config->($thread) } || {};
			my $model = ref $cfg eq 'HASH' ? ($cfg->{'model'} // '') : '';
			if (!length $model) {
				push @skipped, { message => $id, thread => $thread, agent => $agent, reason => 'no_model' };
				next;
			}
			my $from = $m->{'from'} // '';
			my $text = $m->{'text'} // '';
			my $team = ($m->{'team_id'} // '');
			my $prompt;
			if ($is_standby && length $team) {
				$prompt = "Unread team message #$id in team $team from " . (length($from) ? $from : 'another agent')
					. ' (' . ($m->{'priority'} // 'normal') . '): ' . (length $text ? $text : '(see the team mailbox)')
					. "\nYou are $agent and you are standing by for team mail. Read the team mailbox now (scripts/agent_teams.pl receive --id $team --agent $agent --json)"
					. " and reply or act on it (scripts/agent_teams.pl reply --id $team --from $agent --reply-to $id --text ...).";
			}
			else {
				$prompt = "Unread claim-board message #$id from " . (length($from) ? $from : 'another agent')
					. ' (' . ($m->{'priority'} // 'high') . '): ' . (length $text ? $text : '(see the inbox)')
					. "\nYou are $agent. Read your inbox now (jawnos_claims action inbox, or perl scripts/agent_claim.pl inbox)"
					. " and act on it; reply with jawnos_claim action reply (or agent_claim.pl reply --id $id).";
			}
			my $run = eval { $enqueue->($prompt, $thread, undef, '') };
			my $erre = $@ ? "$@" : '';
			if (length $erre) {
				$erre =~ s/\s+/ /g;
				push @skipped, { message => $id, thread => $thread, agent => $agent, reason => "enqueue_failed: $erre" };
				next;
			}
			next unless defined $run && length $run;
			$seen->{$key} = $now;
			$changed = 1;
			if ($is_standby) {
				eval { &subs::agent_team_standby_clear($common, $agent) };
			}
			push @woken, { message => $id, thread => $thread, agent => $agent, run => $run, via => 'local',
				(($is_standby) ? (standby => 1, team => $team) : ()) };
		}
	}
	if ($changed) {
		eval { &subs::agent_team_with_lock($common, sub { &subs::agent_team_write_json_atomic($state_path, $seen) }) };
	}
	return { ok => 1, woken => scalar(@woken), skipped => scalar(@skipped),
		woken_list => \@woken, skipped_list => \@skipped };
}

# One conversation's model, thinking and host choices. A conversation that never
# chose any of them answers with the house's coding role, so an old thread keeps
# behaving as it did and only a deliberate choice departs from the default.
# `thinking` is the explicit on/off switch; `thinking_level` is the rung the
# switch uses ('' means the model's own default, and the run asks for `high` when
# the switch is on but no rung was chosen).
# Normalise a thinking rung without reaching into Ai2: this module's config
# helper is called by tests that load only it, and `none` means "send no level".
sub coding_thinking_level {
	my ($v) = @_;
	return '' unless defined $v && length $v;
	return $v if $v =~ /^(?:low|high|max)$/;
	return '';
}

# The folder a conversation works in. The default is this tree, so every old
# thread keeps behaving as it did. A path is expanded, resolved and required to
# exist; a missing or bad value falls back to the default rather than letting a
# run loose in the wrong place.
# A conversation's setting is one value for the house. The per-device row is the
# fallback for a choice made before the value was shared. `defined` matters: an
# explicit empty value (the person chose "Default" or cleared the folder) is a
# real answer and must not fall through to an older per-device row.
sub coding_conv_setting {
	my ($prefix, $name) = @_;
	my $house = &subs::setting_grabber({
		app => '__president', setting => $prefix . $name, device => 'all',
	});
	return $house if defined $house;
	return &subs::setting_grabber({ app => '__president', setting => $prefix . $name });
}

sub coding_conversation_folder {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $default = &subs::home('~/jawnos');
	my $chosen = &coding_conv_setting('coding_folder_', $name);
	return $default unless defined $chosen && length $chosen;
	my $path = &subs::home($chosen);
	my $abs = eval { Cwd::abs_path($path) };
	return (defined $abs && length $abs && -d $abs) ? $abs : $default;
}

# A folder the pane may choose: absolute after expansion, resolved, and a real
# directory. '' clears the choice back to the default. Returns the stored folder
# or '' when the path is not usable, so the caller can say why.
sub coding_conversation_folder_set {
	my ($conversation, $folder) = @_;
	my $name = &coding_conversation_key($conversation);
	$folder = '' unless defined $folder;
	$folder =~ s/^\s+|\s+$//g;
	unless (length $folder) {
		# An empty house row is the explicit "default", and it must win over an
		# older per-device row.
		&subs::setting_setter({ app => '__president', setting => 'coding_folder_' . $name, value => '', device => 'all' });
		return &coding_conversation_folder($name);
	}
	$folder = &subs::home($folder);
	my $abs = eval { Cwd::abs_path($folder) };
	return '' unless defined $abs && length $abs && -d $abs;
	&subs::setting_setter({ app => '__president', setting => 'coding_folder_' . $name, value => $abs, device => 'all' });
	return $abs;
}

# ---- the project registry ---------------------------------------------------
# A project is a folder the IDE and its agents can work in on purpose: a name,
# where it lives, the ref its worktrees branch from, and which instruction pack
# a run there follows (the house's own, or the project's plain one). One house
# setting holds the saved list. The misc *_location rows the IDE used to borrow
# as roots import as plain projects, so nothing already configured stops
# appearing in the files side or the agent's folder picker.

sub coding_project_default {
	return { name => 'jawnos', label => 'jawnos', path => &subs::home('~/jawnos'),
		base_ref => 'origin/working', kind => 'jawnos', test_command => '' };
}

# The sibling checkout the house also works in (the website). It is a built-in
# plain project while its folder is there, branching from main. The Android app
# now lives at android/ in this tree.
sub coding_project_siblings {
	my @out;
	for my $spec (
		[ 'jawnos-website', 'JawnOS Website', '~/jawnos-website', 'main' ],
	) {
		my ($name, $label, $path, $base) = @$spec;
		$path = &subs::home($path);
		next unless -d $path && -d "$path/.git";
		push @out, { name => $name, label => $label, path => $path,
			base_ref => $base, kind => 'plain', test_command => '' };
	}
	return @out;
}

# Every sibling root a Coding path may name beyond the run's own repo: the
# website with its own worktree list. Real paths, longest first.
sub coding_sibling_roots {
	my @roots;
	my %seen;
	my $add = sub {
		my ($p) = @_;
		return unless defined $p && length $p && -d $p;
		my $real = &coding_real_path($p);
		$real = $p unless length $real;
		push @roots, $real unless $seen{$real}++;
	};
	for my $spec (
		'~/jawnos-website',
	) {
		my $primary = &subs::home($spec);
		next unless -d "$primary/.git";
		$add->($primary);
		if (defined $coding_git_run) {
			my ($out, $ok) = $coding_git_run->('git', '-C', $primary, 'worktree', 'list', '--porcelain');
			# The git helper hands back one trimmed line (newlines joined as spaces),
			# so the worktree rows are read by their "worktree PATH" to "HEAD" shape.
			for my $m ((defined $ok && $ok ? ($out // '') : '') =~ /worktree\s+(\S+)\s+HEAD/g) {
				$add->($m);
			}
		}
	}
	return sort { length($b) <=> length($a) } @roots;
}

# The checkout root a real absolute path resolves in: the run's own repo first,
# then a sibling root that contains it. '' when it is in neither.
sub coding_root_for {
	my ($abs) = @_;
	return '' unless defined $abs && length $abs;
	my @cands;
	my $rr = &coding_real_path(&coding_repo());
	push @cands, $rr if length $rr;
	push @cands, &coding_sibling_roots();
	my %seen;
	for my $r (sort { length($b) <=> length($a) } grep { !$seen{$_}++ } @cands) {
		return $r if $abs eq $r || index($abs, "$r/") == 0;
	}
	return '';
}

# The sibling checkout the house also works in (the website). It is a built-in
# plain project while its folder is there, branching from main. The Android app
# now lives at android/ in this tree.
sub coding_project_siblings {
	my @out;
	for my $spec (
		[ 'jawnos-website', 'JawnOS Website', '~/jawnos-website', 'main' ],
	) {
		my ($name, $label, $path, $base) = @$spec;
		$path = &subs::home($path);
		next unless -d $path && -d "$path/.git";
		push @out, { name => $name, label => $label, path => $path,
			base_ref => $base, kind => 'plain', test_command => '' };
	}
	return @out;
}

sub coding_project_saved_list {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_projects', device => 'all' }) };
	$raw = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_projects' }) }
		unless defined $raw && length $raw;
	my $saved = (defined $raw && length $raw) ? eval { decode_json($raw) } : undef;
	return (ref $saved eq 'ARRAY') ? $saved : [];
}

sub coding_project_list {
	my @out;
	my %seen;
	my $push = sub {
		my ($rec) = @_;
		return unless ref $rec eq 'HASH' && defined $rec->{'path'} && length $rec->{'path'};
		my $path = &subs::home($rec->{'path'});
		return if $seen{$path}++;
		my $base = $rec->{'base_ref'} || '';
		$base = 'HEAD' unless $base =~ /^[A-Za-z0-9][A-Za-z0-9._\/-]*$/;
		push @out, {
			name         => ($rec->{'name'} || ''),
			label        => (length($rec->{'label'} || '') ? $rec->{'label'} : ($rec->{'name'} || $path)),
			path         => $path,
			base_ref     => $base,
			kind         => ($rec->{'kind'} || '') eq 'jawnos' ? 'jawnos' : 'plain',
			test_command => ($rec->{'test_command'} || ''),
		};
	};
	$push->(&coding_project_default());
	$push->($_) for &coding_project_siblings();
	$push->($_) for @{&coding_project_saved_list()};
	# Legacy roots: every configured *_location folder is a plain project too.
	my $misc = eval { &subs::misc_setting_list() } || {};
	my $device = eval { &subs::device_setter() } || '';
	my $rows = (ref $misc eq 'HASH' && ref $misc->{$device} eq 'HASH') ? $misc->{$device} : {};
	foreach my $key (sort keys %{$rows}) {
		next unless $key =~ /_location$/;
		my $path = $rows->{$key};
		next unless defined $path && length $path;
		my $name = $key;
		$name =~ s/_location$//;
		$push->({ name => $name, label => &subs::format_name($name), path => $path,
			base_ref => 'HEAD', kind => 'plain' });
	}
	return \@out;
}

# Add or replace one saved project. Returns the record as listed, or '' when
# the name or the folder will not do (the folder must exist, as the picker
# promises only folders a run can really work in).
sub coding_project_save {
	my ($rec) = @_;
	return '' unless ref $rec eq 'HASH';
	my $name = lc($rec->{'name'} || '');
	$name =~ s/[^a-z0-9_-]/-/g;
	$name =~ s/^-+//;
	$name =~ s/-+$//;
	return '' unless length $name;
	return '' if $name eq 'jawnos';
	my $abs = eval { Cwd::abs_path(&subs::home($rec->{'path'} || '')) };
	return '' unless defined $abs && length $abs && -d $abs;
	my $label = $rec->{'label'} || '';
	$label =~ s/^\s+|\s+$//g;
	$label = substr($label, 0, 60);
	my $base = $rec->{'base_ref'} || '';
	$base =~ s/^\s+|\s+$//g;
	$base = 'HEAD' unless $base =~ /^[A-Za-z0-9][A-Za-z0-9._\/-]*$/;
	my $test = $rec->{'test_command'} || '';
	$test =~ s/^\s+|\s+$//g;
	my $clean = {
		name => $name, label => (length $label ? $label : $name), path => $abs,
		base_ref => $base, kind => ($rec->{'kind'} || '') eq 'jawnos' ? 'jawnos' : 'plain',
		test_command => substr($test, 0, 200),
	};
	my $saved = [ grep { ($_->{'name'} || '') ne $name } @{&coding_project_saved_list()} ];
	push @{$saved}, $clean;
	&subs::setting_setter({ app => '__president', setting => 'coding_projects',
		value => encode_json($saved), device => 'all' });
	return $clean;
}

sub coding_project_remove {
	my ($name) = @_;
	$name = lc($name || '');
	return 0 unless length $name && $name ne 'jawnos';
	my $saved = &coding_project_saved_list();
	my $kept = [ grep { ($_->{'name'} || '') ne $name } @{$saved} ];
	return 0 if scalar @{$kept} == scalar @{$saved};
	&subs::setting_setter({ app => '__president', setting => 'coding_projects',
		value => encode_json($kept), device => 'all' });
	return 1;
}

# Mirror a project folder to the house devices: the same home-relative base
# on every device, registered with each peer and given its first collect
# pass - the Folders app's CloudSync start, minus its dialog. Only a folder
# inside home can sync (the base is how a peer names the same place).
sub coding_project_cloudsync_register {
	my ($path) = @_;
	$path = &subs::home($path || '');
	$path =~ s{/+$}{} unless $path eq '/';
	return { ok => 0, error => 'folder is not there' } unless -d $path;
	my $base = eval { &subs::cloud_sync_base_for($path) } // '';
	return { ok => 0, error => 'only a folder inside your home can sync' }
		unless length $base;
	my $totals = eval { &subs::cloud_sync_totals($path) } || {};
	my $rows = eval { &subs::cloud_sync_space_rows($base, $totals->{'bytes'} // 0) } || [];
	my (@chosen, @refused);
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		if ($row->{'ok'}) {
			push @chosen, { uuid => $row->{'uuid'}, signatorial => $row->{'signatorial'},
				hostname => $row->{'hostname'} };
		}
		else {
			push @refused, ($row->{'hostname'} || 'a device') . ': ' . ($row->{'error'} || 'no room');
		}
	}
	return { ok => 0, error => 'no device can take it (' . join('; ', @refused) . ')' }
		unless @chosen;
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		my @keep = grep { (($_->{'path'} || '') ne $path) } @{$list};
		push @keep, { path => $path, base => $base, devices => \@chosen,
			added => &subs::rightNow(), starting => &subs::rightNow() };
		@{$list} = @keep;
		return 1;
	});
	my @members = (eval { &subs::cloud_sync_self_row() } || {},
		map { { uuid => $_->{'uuid'}, signatorial => $_->{'signatorial'}, hostname => $_->{'hostname'} } } @chosen);
	my @errors = @refused;
	foreach my $device (@chosen) {
		my $reg = eval { &subs::cloud_sync_register_peer($device, $base, \@members) } || {};
		push @errors, ($device->{'hostname'} || 'a device') . ': ' . ($reg->{'error'} || 'the device did not register the folder')
			if $reg->{'error'};
	}
	my $job_id = eval { &subs::minion_grabber()->enqueue(cloud_sync => [ {
		path => $path, base => $base, devices => \@chosen, collect => 1,
	} ] => { retries => 1 }) };
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		foreach my $row (@{$list}) {
			next unless (($row->{'path'} || '') eq $path);
			$row->{'job'} = $job_id;
			delete $row->{'starting'};
		}
		return 1;
	});
	return { ok => 1, base => $base,
		devices => [ map { $_->{'hostname'} } @chosen ], errors => \@errors };
}

# Delete a conversation wherever it lives: on the peer that owns it when it
# is remote (forwarded, with the gateway's peer-list memo busted so the row
# cannot resurrect on the next refresh), else here. An unknown host is an
# error the caller surfaces, never a silent local delete that changes
# nothing the rail shows. Returns (ok, error).
sub coding_conversation_delete {
	my ($kind, $name, $explicit_host) = @_;
	$kind = ($kind // '') eq 'coding' ? 'coding' : 'guide';
	$name = $name // '';
	$name =~ s/[^A-Za-z0-9_-]//g;
	return (0, 'no such conversation') unless length $name;
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($name, undef, $explicit_host);
	if ($kind eq 'coding' && $host ne 'local' && $rm) {
		my $reply = &subs::agent_host_forward($host, 'post', '/manager/agent/host/delete', { kind => $kind, name => $name });
		&subs::agent_host_agents_forget($host) if ref $reply eq 'HASH' && $reply->{'ok'};
		return (0, ($reply->{'error'} // 'the host did not delete it'))
			unless ref $reply eq 'HASH' && $reply->{'ok'};
		# The gateway keeps its own rail row for a thread run on the peer (the
		# heal route notes one so the rail shows it) and the house-wide choices
		# the thread pointed at. Forget them here too, or the row the peer just
		# deleted reappears on the very next list refresh.
		&coding_conversation_delete_local($kind, $name);
		return (1, '');
	}
	return (0, $host_err) if length($host_err // '');
	&coding_conversation_delete_local($kind, $name);
	&subs::agent_host_agents_forget($host);
	return (1, '');
}

sub coding_conversation_delete_local {
	my ($kind, $name) = @_;
	&subs::setting_setter({ app => '__president', setting => ($kind eq 'coding' ? 'coding_conversation_' : 'guide_conversation_') . $name, value => encode_json([]) });
	# The registry row goes first: a hiccup in the settings cleanup below must
	# never strand the thread in the rail (deleted untitled threads lingered).
	&Manager::agent_registry_forget($kind, $name);
	eval {
		# The conversation is gone, so its per-conversation choices must not haunt a
		# future thread that happens to reuse the name. The choices are stored as
		# house-wide rows (device 'all') with a per-device fallback, so delete both;
		# the access mode's current key is coding_access_v2_.
		if ($kind eq 'coding') {
			foreach my $key (qw(model thinking thinking_level folder access access_v2 auto_approve)) {
				&subs::setting_deleter({ app => '__president', setting => 'coding_' . $key . '_' . $name, device => 'all' });
				&subs::setting_deleter({ app => '__president', setting => 'coding_' . $key . '_' . $name });
			}
			&subs::setting_deleter({ app => '__president', setting => 'coding_archived_' . $name, device => 'all' });
			&subs::setting_deleter({ app => '__president', setting => 'agent_host_' . $name, device => 'all' });
			&subs::setting_deleter({ app => '__president', setting => 'agent_host_' . $name });
			# A conversation deleted starts fresh if the name is ever used again; spend
			# from the deleted thread stays in the ledger but is not the new one's.
			&subs::coding_conversation_epoch_bump($name);
			&subs::agent_store_window_forget($name);
		}
	};
	return 1;
}

# The project a folder belongs to: the longest registered path it sits in or
# under, so a subfolder of a project still picks that project up. Undef when
# the folder is in no project (the run then treats it as plain, in place).
sub coding_project_for_path {
	my ($folder) = @_;
	my $abs = eval { Cwd::abs_path(&subs::home($folder || '')) };
	$abs = &subs::home($folder || '') unless defined $abs && length $abs;
	return undef unless length $abs;
	my $best;
	foreach my $rec (@{&coding_project_list()}) {
		my $path = $rec->{'path'};
		next unless $abs eq $path || index($abs, "$path/") == 0;
		$best = $rec if !$best || length($path) > length($best->{'path'});
	}
	return $best;
}

# Whether a model reasons before it answers. This mirrors Ai2's test by name,
# kept local so reading a conversation's settings never lazy-loads the transport
# module (a unit test may have localized the model call it replaces).
sub coding_model_thinks {
	my ($model) = @_;
	return 0 unless defined $model && length $model;
	if ($model =~ /^custom_[a-z0-9_]+:/) {
		my $spec = eval { &subs::ai_custom_model_spec($model) };
		if (ref $spec eq 'HASH') {
			my $eff = $spec->{'reasoning_effort'};
			return 1 if defined $eff && !ref $eff && $eff =~ /\S/ && $eff !~ /^(?:none|off|false|0)$/i;
			my $c = ref $spec->{'capabilities'} eq 'HASH' ? $spec->{'capabilities'} : {};
			return 1 if $c->{'interleaved_reasoning'} || $c->{'reasoning'};
		}
	}
	my $v = lc $model;
	$v =~ s/^\@cf\///;
	$v =~ s/^ollama_cloud://;
	foreach my $p (qw(openai anthropic google xai mistral cohere groq openrouter deepseek opencode alibaba alibaba_subscription)) {
		if ($v =~ /^\Q$p\E:(.*)$/) { $v = $1; last; }
	}
	$v =~ s/^custom_[a-z0-9_]+://;
	return 1 if $v =~ /(?:^|[-_.\/])(?:o1|o3|o4|gpt-5|qwq|qwen[34]|glm|kimi|minimax|magistral|gpt-oss|deepseek-(?:r1|reasoner|v4-pro|v4(?:\.\d+)?-flash|flash)|reason|thinking)(?:$|[-_.:\/])/;
	return 1 if $v =~ /^claude/ && $v =~ /(?:3[.-]7|[4-9])/;
	return 1 if $v =~ /^(?:gemini-(?:2\.5|3)|grok-(?:3|4))/;
	return 0;
}

# The role's thinking rung with this device's off switch applied, read straight
# from settings for the same reason as coding_model_thinks.
sub coding_role_thinking_effective {
	my $level = &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant_thinking' });
	$level = &subs::setting_grabber({ app => 'mail', setting => 'coding_thinking' })
		unless defined $level && length $level;
	$level = '' unless defined $level;
	my $switch = &subs::setting_grabber({ app => 'misc', setting => 'thinking_off' });
	foreach my $off ( split /[,\s]+/, ($switch // '') ) {
		return '' if length $off && $off eq 'coding_assistant';
	}
	return '' if ((&subs::setting_grabber({ app => 'mail', setting => 'coding_thinking_off' }) // '') eq 'off');
	return &coding_thinking_level($level);
}

# The IDE defaults a new conversation starts from: the layer between a
# conversation's own choices and the house mail settings, so the person picks
# model/thinking/auto-approve once here instead of in every new thread. ''
# means unset at each key. Read like coding_conv_setting (the house-wide row
# first, defined wins even when empty, then the per-device row), but eval-safe:
# a settings hiccup reads as unset rather than dying on a config read.
sub coding_defaults_get {
	my $read = sub {
		my ($key) = @_;
		my $v = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_default_' . $key, device => 'all' }) };
		return "$v" if defined $v && !ref $v;
		my $fallback = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_default_' . $key }) };
		return (defined $fallback && !ref $fallback) ? "$fallback" : '';
	};
	return {
		model          => $read->('model'),
		thinking       => $read->('thinking'),
		thinking_level => $read->('thinking_level'),
		access         => $read->('access'),
		auto_approve   => $read->('auto_approve'),
	};
}

# Store only the default keys the caller names, sanitised exactly as
# coding_conversation_config_set sanitises a conversation's own choices, except
# thinking/auto_approve keep '' for anything but the deliberate on/off words so
# clearing a default really unsets it. Bad input never dies: a non-hash just
# reads the current defaults back.
sub coding_defaults_set {
	my ($set) = @_;
	return &coding_defaults_get() unless ref $set eq 'HASH';
	if (exists $set->{'model'}) {
		my $model = (defined $set->{'model'} && !ref $set->{'model'}) ? "$set->{'model'}" : '';
		$model =~ s/[\x00-\x1f\x7f]//g;
		$model =~ s/^\s+|\s+$//g;
		&subs::setting_setter({ app => '__president', setting => 'coding_default_model', value => $model, device => 'all' });
	}
	if (exists $set->{'thinking'}) {
		my $word = (defined $set->{'thinking'} && !ref $set->{'thinking'}) ? lc("$set->{'thinking'}") : '';
		my $thinking = ($word eq 'on') ? 'on' : (($word eq 'off') ? 'off' : '');
		&subs::setting_setter({ app => '__president', setting => 'coding_default_thinking', value => $thinking, device => 'all' });
	}
	if (exists $set->{'thinking_level'}) {
		my $raw = (defined $set->{'thinking_level'} && !ref $set->{'thinking_level'}) ? $set->{'thinking_level'} : '';
		my $level = &coding_thinking_level($raw);
		&subs::setting_setter({ app => '__president', setting => 'coding_default_thinking_level', value => $level, device => 'all' });
	}
	if (exists $set->{'access'}) {
		my $word = (defined $set->{'access'} && !ref $set->{'access'}) ? lc("$set->{'access'}") : '';
		my $access = ($word =~ /^(?:off|guard|sandbox)$/) ? $word : '';
		&subs::setting_setter({ app => '__president', setting => 'coding_default_access', value => $access, device => 'all' });
	}
	if (exists $set->{'auto_approve'}) {
		my $word = (defined $set->{'auto_approve'} && !ref $set->{'auto_approve'}) ? lc("$set->{'auto_approve'}") : '';
		my $auto = ($word eq 'on') ? 'on' : (($word eq 'off') ? 'off' : '');
		&subs::setting_setter({ app => '__president', setting => 'coding_default_auto_approve', value => $auto, device => 'all' });
	}
	return &coding_defaults_get();
}

sub coding_conversation_config {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	# Fetched once for the whole config: model, thinking switch, level and
	# auto-approve all layer per-conversation > these defaults > house mail.
	my $defaults = &coding_defaults_get();
	my $house_model = &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant' });
	$house_model = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' })
		unless defined $house_model && length $house_model;
	my $house_char = &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant_character' });
	if (defined $house_char && !ref $house_char && length $house_char) {
		my $bind = eval { &subs::agent_peasant_resolve_model($house_char, role => 'coding_assistant') };
		$house_model = $bind->{'model'} if ref $bind eq 'HASH' && defined $bind->{'model'} && length $bind->{'model'};
	}
	my $house_fallback = &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant_fallback' });
	my $chosen = &coding_conv_setting('coding_model_', $name);
	my $model = (defined $chosen && length $chosen) ? $chosen
		: (length($defaults->{'model'} // '') ? $defaults->{'model'} : ($house_model // ''));
	my $house_level = &coding_role_thinking_effective();
	my $chosen_think = &coding_conv_setting('coding_thinking_', $name);
	my $chosen_level = &coding_conv_setting('coding_thinking_level_', $name);
	my $level = defined $chosen_level
		? &coding_thinking_level($chosen_level)
		: (length($defaults->{'thinking_level'} // '')
			? &coding_thinking_level($defaults->{'thinking_level'})
			: &coding_thinking_level($house_level));
	my $thinking;
	if (defined $chosen_think && length $chosen_think) {
		$thinking = (lc($chosen_think) eq 'on') ? 'on' : 'off';
	}
	elsif (defined $defaults->{'thinking'} && lc($defaults->{'thinking'}) eq 'on') {
		$thinking = 'on';
	}
	elsif (defined $defaults->{'thinking'} && lc($defaults->{'thinking'}) eq 'off') {
		$thinking = 'off';
	}
	else {
		$thinking = length($house_level // '') ? 'on' : 'off';
	}
	my $house_host = &subs::agent_host_for($name);
	return {
		conversation  => $name,
		model         => $model,
		fallback      => ($house_fallback // ''),
		thinking      => $thinking,
		thinking_level => $level,
		thinks        => (&coding_model_thinks($model) ? 1 : 0),
		house_model   => ($house_model // ''),
		house_thinking => (length($house_level // '') ? 'on' : 'off'),
		house_thinking_level => &coding_thinking_level($house_level),
		host          => $house_host,
		folder        => &coding_conversation_folder($name),
		access        => &coding_conversation_access($name),
		auto_approve  => (&coding_conversation_auto_approve($name, $defaults) ? 'on' : 'off'),
	};
}

# How much of the machine this conversation's runs may touch. `sandbox` is the
# only mode until the person deliberately turns it off per thread: the agent has
# the repo tools and no shell. `off` adds the terminal verb, and a command that
# could destroy something is still staged for the person's yes. One value for
# the house, like the model, so a thread picked up on the phone carries the same
# access as the laptop that started it.
sub coding_conversation_access {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	# Three levels: off (a shell, no guard), guard (a shell, a destructive
	# command waits for a yes - the OpenCode/Zed kind) and sandbox (the repo
	# tools only). A conversation that chose before guard existed stored `off`,
	# which then meant the guarded shell; read that as guard so nobody is
	# quietly unguarded, and write the new choice under its own key.
	my $chosen = &coding_conv_setting('coding_access_v2_', $name);
	if (!defined $chosen || !length $chosen) {
		my $legacy = &coding_conv_setting('coding_access_', $name);
		$legacy = (defined $legacy && !ref $legacy) ? lc("$legacy") : '';
		if (length $legacy) {
			$chosen = $legacy eq 'off' ? 'guard' : 'sandbox';
		}
		else {
			# No choice of its own: the IDE default access layer, then sandbox.
			my $default = &coding_defaults_get()->{'access'};
			$default = (defined $default && !ref $default) ? lc("$default") : '';
			$chosen = $default;
		}
	}
	$chosen = lc("$chosen");
	return ($chosen eq 'off' || $chosen eq 'guard') ? $chosen : 'sandbox';
}

# Whether this thread answers yes itself: a commit goes ahead without the
# review pause, a guarded destructive command runs without waiting, and the
# commit+land path may pass --allow-dirty (the primary's uncommitted work is
# left for promotion, never swept in). Off unless the thread chose it in its
# Configure row, or the IDE default (see coding_defaults_get) is on and the
# thread chose nothing; no row at either layer is off, never silently on. The
# optional second argument lets coding_conversation_config pass the defaults
# it already fetched, so a config read fetches them once.
sub coding_conversation_auto_approve {
	my ($conversation, $defaults) = @_;
	my $name = &coding_conversation_key($conversation);
	my $chosen = &coding_conv_setting('coding_auto_approve_', $name);
	if (defined $chosen && !ref $chosen && length $chosen) {
		return (lc("$chosen") eq 'on') ? 1 : 0;
	}
	$defaults = &coding_defaults_get() unless ref $defaults eq 'HASH';
	my $fallback = $defaults->{'auto_approve'};
	return (defined $fallback && !ref $fallback && lc("$fallback") eq 'on') ? 1 : 0;
}

# What the task is asking for, in two phases: `read` is an investigation or a
# question, `write` is a change. The phase picks the tool list: a read-only run
# is not offered write, patch, agent, bump, commit or learn, so the prompt never
# names a tool it may not use (and the prefix is smaller). A task that names any
# change verb is a write task even when it also says "check".
our @CODING_WRITE_WORDS = qw(fix change add remove rename update implement build make write patch commit ship land refactor move delete create bump repair set install enable disable revert correct replace);
our @CODING_READ_WORDS = qw(where what which who when why how explain tell show list find locate read review audit assess evaluate compare explore understand clarify investigate summarise summarize describe check inspect look search trace verify);

sub coding_task_phase {
	my ($task, $prev_phase) = @_;
	$task = (defined $task && !ref $task) ? "$task" : '';
	$prev_phase = (defined $prev_phase && !ref $prev_phase) ? "$prev_phase" : '';
	my $word = qr/\b(?:${\ join('|', @CODING_WRITE_WORDS)})\b/i;
	return 'write' if $task =~ $word;
	my $ask = qr/\b(?:${\ join('|', @CODING_READ_WORDS)})\b/i;
	return 'read' if $task =~ $ask;
	return 'read' if $task =~ /\?\s*$/;
	# A terse follow-up ("can you build it?" is a write word, but "go ahead" is
	# neither) inherits this thread's last phase instead of flipping a write
	# thread to read-only; a first ask with no keywords keeps the write default.
	return 'write' if $prev_phase eq 'write';
	return 'read' if $prev_phase eq 'read';
	return 'write';
}

# The verbs a phase offers, in the order the prompt has always listed them.
# Read runs keep every investigation and check tool; the write and ship set
# appears only when the task asks for a change. `terminal` is off-access only.
# `cat` is offered in both phases: cat mode read is a look available to a
# read-only task, while cat write/append is gated to a write task in
# coding_tool_gate.
our @CODING_VERB_ORDER = qw(list read media cat grep git tests_for test locate help sql web_search web_fetch semantic write patch run terminal screen webui agent bump commit land learn claim job team ask say done);
our @CODING_READ_VERBS = qw(list read media cat grep git tests_for test locate help semantic run claim job team ask say done);
our @CODING_WRITE_VERBS = qw(write patch agent bump commit land learn);

sub coding_tool_offers {
	my ($access, $phase) = @_;
	$access = (defined $access && $access =~ /^(?:off|guard)$/) ? $access : 'sandbox';
	$phase = (defined $phase && $phase eq 'read') ? 'read' : 'write';
	my %offer = map { $_ => 1 } @CODING_READ_VERBS;
	if ($phase eq 'write') { $offer{$_} = 1 for @CODING_WRITE_VERBS; }
	$offer{'terminal'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'screen'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'webui'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'sql'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'web_search'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'web_fetch'} = 1 if $access eq 'off' || $access eq 'guard';
	return \%offer;
}

sub coding_tool_offered {
	my ($verb, $access, $phase) = @_;
	return 0 unless defined $verb && length $verb;
	my $offer = &coding_tool_offers($access, $phase);
	return $offer->{$verb} ? 1 : 0;
}

# The offered verbs, in the prompt's own order, for a refusal to name.
sub coding_tool_order {
	my ($offer) = @_;
	$offer = {} unless ref $offer eq 'HASH';
	my @order = grep { $offer->{$_} } @CODING_VERB_ORDER;
	my %seen = map { $_ => 1 } @order;
	push @order, sort grep { $offer->{$_} && !$seen{$_} } keys %{$offer};
	return @order;
}

# The one-line hard stop a run gets when it keeps naming a tool it was not
# offered. It is the run's final answer, not another observation.
sub coding_tool_stop_text {
	my ($verb) = @_;
	$verb = 'that tool' unless defined $verb && length $verb;
	return "I stopped: $verb is not available in this conversation's access mode and phase, so I cannot do that here. Tell me to change the task (a fix is a write task) or turn Access to Off if a shell is needed.";
}

# A tool the run must not use. The refusal is terminal for the step - it names
# the tools that may be used and tells the model not to resend it - because a
# soft refusal is what produced the retry loop.
sub coding_tool_refusal_text {
	my ($verb, $access, $phase, $offer) = @_;
	$offer = &coding_tool_offers($access, $phase) unless ref $offer eq 'HASH';
	my $mode = (defined $access && $access eq 'off') ? 'Off' : 'Sandbox';
	my $when = (defined $phase && $phase eq 'read') ? 'read-only' : 'write';
	my $allowed = join(', ', &coding_tool_order($offer));
	return "STOP: $verb is not offered in this run ($mode access, $when task). You may use only: $allowed. "
		. "Do not send $verb again in this run; continue with one of those tools, or reply with done and say what you cannot do.";
}

# Check one action (or a whole actions-batch) against the offered set. Returns
# (ok, verb, refusal_text); a batch is refused whole when any item is unoffered.
sub coding_tool_gate {
	my ($action, $access, $phase) = @_;
	return (1, '', '') unless ref $action eq 'HASH';
	my $offer = &coding_tool_offers($access, $phase);
	$phase = (defined $phase && $phase eq 'read') ? 'read' : 'write';
	my @items = ref $action->{'actions'} eq 'ARRAY' ? @{ $action->{'actions'} } : ($action);
	my @verbs = map { ref $_ eq 'HASH' ? ($_->{'action'} // '') : '' } @items;
	my @bad = grep { length && !$offer->{$_} } @verbs;
	my ($verb, $cat_mode);
	if (@bad) {
		$verb = $bad[0];
	}
	elsif ($phase eq 'read') {
		# cat is offered in both phases, but cat write/append is a write-task
		# mode: in a read-only task cat mode read still runs, while cat
		# write/append is refused here without closing cat read.
		foreach my $item (@items) {
			next unless ref $item eq 'HASH' && ($item->{'action'} // '') eq 'cat';
			my $mode = (defined $item->{'mode'} && !ref $item->{'mode'}) ? lc "$item->{'mode'}" : 'read';
			next if $mode eq 'read';
			$verb = 'cat';
			$cat_mode = $mode;
			last;
		}
	}
	return (1, '', '') unless defined $verb && length $verb;
	if (defined $cat_mode) {
		my $allowed = join(', ', &coding_tool_order($offer));
		my $mode_word = (defined $access && $access eq 'off') ? 'Off' : 'Sandbox';
		return (0, 'cat', "STOP: cat mode $cat_mode is not offered in this run ($mode_word access, read-only task); "
			. "cat mode read is a look and stays available here. You may use only: $allowed. "
			. "Do not send cat mode $cat_mode again in this run; continue with one of those tools, or reply with done and say what you cannot do.");
	}
	return (0, $verb, &coding_tool_refusal_text($verb, $access, $phase, $offer));
}

# Count a refused verb for the run. The second refusal of one verb is the stop:
# the agent would otherwise keep asking for the same off-limits tool.
sub coding_tool_gate_record {
	my ($seen, $verb) = @_;
	return 0 unless ref $seen eq 'HASH' && defined $verb && length $verb;
	$seen->{$verb} = ($seen->{$verb} // 0) + 1;
	return $seen->{$verb} >= 2 ? 1 : 0;
}

# The paths a conversation worktree already has modified or untracked when a
# run starts. `git status --porcelain -z` is NUL-separated; a rename carries the
# new path first and the old path as the next entry, which is skipped.
sub coding_status_paths {
	my ($out) = @_;
	my %paths;
	my @entries = split /\0/, (defined $out ? "$out" : '');
	for (my $i = 0; $i < @entries; $i++) {
		my $entry = $entries[$i];
		next unless length $entry >= 4;
		my $xy = substr($entry, 0, 2);
		my $path = substr($entry, 3);
		$i++ if $xy =~ /[RC]/ && $i + 1 < @entries;
		$paths{$path} = 1 if length $path;
	}
	return \%paths;
}

# A resumed conversation inherits the previous run's uncommitted work. The
# commit action stages only the files the run touched, so without this the
# branch is left half-committed and the queue refuses it. Only a linked
# worktree (its .git is a file) seeds: the primary checkout and a person's own
# git repo keep their work-in-progress out of a commit.
sub coding_worktree_touched {
	my ($repo) = @_;
	return {} unless defined $repo && length $repo && -d $repo;
	# Quote first, then interpolate the variable: t/185 rejects a function call
	# written inside backticks, and the plain variable keeps the command readable.
	my $quoted = &coding_shell_quote($repo);
	my $out = `cd $quoted && git status --porcelain -z 2>/dev/null`;
	return &coding_status_paths($out);
}

# A compile check of a module that `use`s a sibling needs -Ilib, and the run
# tool refuses the flag when the model adds it. Add it here for a plain
# `perl -c <file>`; an explicit -I from the model is left alone.
sub coding_run_command {
	my ($cmd) = @_;
	$cmd = defined $cmd ? "$cmd" : '';
	$cmd =~ s/^\s+|\s+$//g;
	if ($cmd =~ /^perl\s+(?:-I\S+\s+)*-c\s+(?:-I\S+\s+)*\S+$/) {
		$cmd =~ s/^perl\s+/perl -Ilib / unless $cmd =~ /^perl\s+-I/ || $cmd =~ /\s-I\S+/;
	}
	return $cmd;
}

# A `run` command that missed its whitelist is the same loop in another shape:
# the executor's soft refusal invites a resend. Turn it into the hard text and
# let the caller count it.
sub coding_tool_run_refusal {
	my ($obs) = @_;
	$obs = defined $obs ? "$obs" : '';
	return '' unless $obs =~ /^refused:/;
	my $why = $obs;
	$why =~ s/^refused:\s*//;
	return 'STOP: that run command is not allowed here (' . $why . '). The only shapes are '
		. 'perl -c <file> (the executor adds -Ilib), perl scripts/<file>, prove, and a read-only git command '
		. '(status, diff, log, show, rev-parse, branch, remote -v). Do not resend it; '
		. 'pick an allowed shape or reply with done.';
}

# The level the next turn actually carries: nothing when thinking is off or the
# model cannot reason, the chosen rung when there is one, and `high` when the
# switch was turned on without choosing a rung (a bare `on` has to become a
# concrete effort, or a reasoning model is left to its own default).
sub coding_conversation_thinking {
	my ($config) = @_;
	return '' unless ref $config eq 'HASH';
	return '' unless ($config->{'thinking'} // '') eq 'on';
	return '' unless $config->{'thinks'};
	my $level = &coding_thinking_level($config->{'thinking_level'});
	return length $level ? $level : 'high';
}

# The thinking level for one turn, not the whole run. A survey-continuation
# turn only has to emit the next read batch, and the plan it is following
# already rides in the window as the previous turn's NOTE digest, so paying
# the configured high/max effort there mostly buys reasoning that is then
# discarded except for that one line. Keep the full level for the first turn
# (planning the survey is a decision), at the survey soft limit (write now
# or stop is a decision), and after any turn that was not a pure look (a
# patch, a check, a refusal: a decision is likely). Pure.
sub coding_thinking_for_turn {
	my ($level, $last_action, $read_streak, $soft, $state) = @_;
	$level = &coding_thinking_level($level);
	# A new pass continues the provider cache slot the previous pass ended in.
	# The caller puts that call's level in `first`; the first request then
	# extends the predecessor in both bytes and options instead of flipping
	# slots, which would pay the whole carried window at full price once (run
	# 235: 106k prompt, 1% cached, then 96% on the next call). The value is
	# consumed, so the second turn adapts as usual. An empty `first` is a call
	# that ran without thinking (a retry); it is ignored rather than muting the
	# new pass, and an unknown value falls back to the configured level.
	my $first;
	if (ref $state eq 'HASH' && exists $state->{'first'}) {
		$first = $state->{'first'};
		delete $state->{'first'};
	}
	return '' unless length $level;
	if (defined $first && !ref $first && length $first && &coding_thinking_level($first) eq $first) {
		return $first;
	}
	$soft = (defined $soft && !ref $soft && "$soft" =~ /^\d+$/) ? $soft + 0 : 6;
	$read_streak = (defined $read_streak && !ref $read_streak && "$read_streak" =~ /^\d+$/)
		? $read_streak + 0 : 0;
	# Once a decision turn escalates the level it sticks for the rest of
	# the run (when the caller passes a $state hashref to hold it in):
	# flipping low/high on alternate turns puts each call in a different
	# provider cache slot, and Ollama Cloud measured 0% cached on every
	# flip against ~45% when alternating slots (2026-12-14 probe). One
	# escalation busts the cache once; flipping back and forth busts it
	# every other call. The first turn keeps the full level without
	# latching, so a survey that follows still drops to low.
	if (ref $state eq 'HASH' && length($state->{'latched'} // '')) {
		return $state->{'latched'};
	}
	my $turn;
	if (ref $last_action ne 'HASH') {
		$turn = $level;
	}
	elsif ($read_streak >= $soft) {
		$turn = $level;
	}
	elsif (&coding_action_read_only($last_action)) {
		$turn = 'low';
	}
	else {
		$turn = $level;
	}
	if (ref $state eq 'HASH' && ref $last_action eq 'HASH' && $turn eq $level) {
		$state->{'latched'} = $level;
	}
	return $turn;
}

# Remember the choices a conversation made. Only the keys the caller names are
# touched, so the model picker cannot reset the thinking switch and vice versa.
# `model` '' deliberately means the house role again, and host goes through the
# host module so a remote choice is read by every route that resolves a host.
sub coding_conversation_config_set {
	my ($conversation, $opt) = @_;
	my $name = &coding_conversation_key($conversation);
	$opt = {} unless ref $opt eq 'HASH';
	if (exists $opt->{'model'}) {
		my $model = defined $opt->{'model'} ? "$opt->{'model'}" : '';
		$model =~ s/[\x00-\x1f\x7f]//g;
		$model =~ s/^\s+|\s+$//g;
		&subs::setting_setter({ app => '__president', setting => 'coding_model_' . $name, value => $model, device => 'all' });
	}
	if (exists $opt->{'thinking'}) {
		my $on = (defined $opt->{'thinking'} && lc("$opt->{'thinking'}") eq 'on') ? 'on' : 'off';
		&subs::setting_setter({ app => '__president', setting => 'coding_thinking_' . $name, value => $on, device => 'all' });
	}
	if (exists $opt->{'thinking_level'}) {
		my $level = &coding_thinking_level($opt->{'thinking_level'});
		&subs::setting_setter({ app => '__president', setting => 'coding_thinking_level_' . $name, value => $level, device => 'all' });
	}
	if (exists $opt->{'folder'}) {
		# An unusable path leaves the stored choice as it was; the config the route
		# answers with still reports the folder the next run will really use.
		&coding_conversation_folder_set($name, $opt->{'folder'});
	}
	if (exists $opt->{'access'}) {
		# Only the deliberate words `off` and `guard` widen the mode; every
		# other value is the sandbox, so a stale or garbled save cannot quietly
		# open a shell.
		my $mode = defined $opt->{'access'} ? lc("$opt->{'access'}") : '';
		$mode =~ s/^\s+|\s+$//g;
		$mode = ($mode eq 'off' || $mode eq 'guard') ? $mode : 'sandbox';
		&subs::setting_setter({ app => '__president', setting => 'coding_access_v2_' . $name, value => $mode, device => 'all' });
	}
	if (exists $opt->{'auto_approve'}) {
		my $on = (defined $opt->{'auto_approve'} && lc("$opt->{'auto_approve'}") eq 'on') ? 'on' : 'off';
		&subs::setting_setter({ app => '__president', setting => 'coding_auto_approve_' . $name, value => $on, device => 'all' });
	}
	if (exists $opt->{'host'}) {
		my $host = defined $opt->{'host'} ? "$opt->{'host'}" : '';
		$host =~ s/^\s+|\s+$//g;
		$host =~ s/[^A-Za-z0-9_-]//g;
		# "This machine" is stored as this machine's signatorial, not the word
		# `local`. On this machine the signatorial still resolves as local, while
		# another device (the phone after the laptop closes) can dial it as a peer
		# and read the same thread. Storing `local` made a conversation started on
		# the laptop invisible to every other device.
		if (!length $host || lc($host) eq 'local') {
			my $mine = &subs::agent_host_sig();
			$host = length $mine ? $mine : 'local';
		}
		&subs::agent_host_set($name, $host);
	}
	return &coding_conversation_config($name);
}

# The archive flag. Unlike the model/host choices this is one value for the
# house, not one per device: an archived thread is archived on the phone that
# pressed Archive and on the laptop that opens the rail next.
# Compact a conversation into a handoff note plus its last two turns. A long
# coding thread re-sends every earlier turn on each run; a compacted thread keeps
# the meaning and drops the transcript. The summary is the thread's own model, so
# it reads the same words the next run will. A person's press is refused while a
# run is live; the worker itself may compact its own queued thread before the
# first call, with { force => 1 }.
sub coding_conversation_compact {
	my ($conversation, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	$conversation = &coding_conversation_key($conversation);
	my $turns = &Manager::coding_conversation_load($conversation);
	return { ok => 0, error => 'this conversation is empty' }
		unless ref $turns eq 'ARRAY' && @{$turns};
	return { ok => 0, error => 'this conversation is already short' }
		if @{$turns} < 6;
	my $current = &coding_run_current($conversation);
	my $state = $current->{'state'} // '';
	# The worker compacts its own thread before the run starts, when the queued
	# state is live but nobody else is writing; a person's press still waits for
	# a stopped run.
	return { ok => 0, error => 'stop the run before compacting this conversation' }
		if !$opt->{'force'} && $state =~ /^(?:queued|active|thinking|subagents|awaiting_approval)$/;
	my $config = &coding_conversation_config($conversation);
	my $model = $config->{'model'} // '';
	my $fallback = $config->{'fallback'} // '';
	return { ok => 0, error => 'no Coding model is set (Configure -> Platform)' }
		unless length $model;
	# The tail of the thread, bounded: the summary is about the work in hand,
	# not a transcript of everything ever said.
	my @recent = @{$turns};
	splice(@recent, 0, @recent - 40) if @recent > 40;
	my $transcript = '';
	foreach my $m (@recent) {
		next unless ref $m eq 'HASH';
		my $role = ($m->{'role'} // '') eq 'assistant' ? 'AGENT' : 'USER';
		my $text = $m->{'content'} // '';
		$text = substr($text, 0, 4000);
		$transcript .= $role . ': ' . $text . "\n\n";
	}
	$transcript = substr($transcript, 0, 60000);
	my $system = "You are compacting a coding conversation for a fresh agent that will not see the transcript. "
		. "Write a handoff note it can act on, under 500 words, with these short headings on their own lines: "
		. "Objective; Requirements; Decisions; Work state; Next move; Files; Context. "
		. "Work state gives Completed, Active and Blocked in one line each. "
		. "Keep every file path, symbol, route, command, setting and version exact; say what was tried and failed; "
		. "do not greet, do not invent, and do not restate the request in general terms.";
	my ($parts, $err) = &subs::ai_chat_parts_with_fallback(
		$model, $fallback,
		[ { role => 'system', content => $system },
		  { role => 'user', content => $transcript } ],
		0, 'coding_assistant', { app => 'coding' },
	);
	return { ok => 0, error => ($err || 'the model returned nothing') } if $err;
	my $summary = &subs::ai_parts_text($parts, 'text');
	$summary = '' unless defined $summary;
	$summary =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'the model returned an empty summary' } unless length $summary;
	my @keep = @{$turns};
	splice(@keep, 0, @keep - 2) if @keep > 2;
	my @next = (
		{ role => 'assistant', content => "Compacted earlier context:\n" . $summary },
		@keep,
	);
	&Manager::coding_conversation_save($conversation, \@next);
	# The compacted thread replaces the history the carried window was taken
	# from, so that window must not be replayed into the next run.
	eval { &subs::agent_store_window_forget($conversation) };
	return {
		ok        => 1,
		compacted => 1,
		before    => scalar @{$turns},
		after     => scalar @next,
		summary_chars => length $summary,
	};
}

sub coding_conversation_archived {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $v = &subs::setting_grabber({ app => '__president', setting => 'coding_archived_' . $name, device => 'all' });
	return (defined $v && $v =~ /^(?:1|on|yes|true)$/i) ? 1 : 0;
}

sub coding_conversation_archived_set {
	my ($conversation, $on) = @_;
	my $name = &coding_conversation_key($conversation);
	&subs::setting_setter({ app => '__president', setting => 'coding_archived_' . $name, value => ($on ? 1 : 0), device => 'all' });
	return ($on ? 1 : 0);
}

# The moment a conversation was last emptied. The thread keeps one name, so a
# Forget or a Delete starts a new thread under it; spend banked before that
# moment belongs to the old thread and must not appear in the new one's cost.
# One value for the house, like the archive flag.
sub coding_conversation_epoch {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $v = &subs::setting_grabber({ app => '__president', setting => 'coding_conversation_epoch_' . $name, device => 'all' });
	return (defined $v && $v =~ /^[0-9]+$/) ? $v + 0 : 0;
}

sub coding_conversation_epoch_bump {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $now = &subs::rightNow();
	&subs::setting_setter({ app => '__president', setting => 'coding_conversation_epoch_' . $name, value => $now, device => 'all' });
	return $now + 0;
}

# Snapshot a run for the panel. The settings row is only the slim live flags:
# the durable copy minus `steps`, plus `steps_len`. `steps` itself lives in
# the JSONL transcript (agent_store_transcript_*) and the agent_step index,
# so a save no longer rewrites the whole ~1MB step list into the settings
# row on every tick; a load re-attaches the steps from the transcript (then
# the durable store). The settings snapshot is deleted once the run reaches
# a terminal state (finished/failed): after that the durable agent_run row
# plus the transcript/agent_step are the history a re-opened panel loads.
sub coding_run_state_save {
	my ($id, $state) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/ && ref $state eq 'HASH';
	# A monotonic version for the panel. The poll and the live WebSocket push both
	# carry it, so a frame that arrives late (or a poll that started before a
	# push) can be dropped instead of drawing the log backwards.
	$state->{'seq'} = (defined $state->{'seq'} ? $state->{'seq'} : 0) + 1;
	# The slim copy both rows carry: no step list (the transcript and
	# agent_step hold it), but the step count a load uses to know what to
	# rebuild. Writing the same list into state_json on each save doubled a
	# long run's database work for a copy nothing reads.
	my $durable = { %{$state} };
	my $steps = delete $durable->{'steps'};
	# The read-only marker is local knowledge about where this list came from,
	# not part of the run; a future load must not inherit it.
	delete $durable->{'steps_loaded'};
	$durable->{'steps_len'} = ref $steps eq 'ARRAY' ? scalar @{$steps} : 0;
	# Dual-write, durable first. A missing or malformed table must never fail
	# the live run, so the durable copy is best-effort and its own module
	# swallows the reason. Doing it before the settings row means a crash
	# between the two leaves the durable copy the newest one a load sees.
	eval { &subs::agent_store_run_save($id, $state, encode_json($durable)) };
	# A terminal run needs no live snapshot: delete its settings row instead
	# of writing it, so finished runs do not strand a ~1MB row forever. The
	# durable row above (with the transcript/agent_step) is its history.
	# db_delete on settings is the house delete (cf. Part30/Misc settings
	# deletes); it also clears the settings memo. Best-effort like the store.
	my $terminal = ($state->{'state'} // '') eq 'finished' || ($state->{'state'} // '') eq 'failed';
	if ($terminal) {
		eval { &subs::db_delete('settings', { app => '__president', setting => 'coding_run_' . $id }) };
	}
	else {
		&subs::setting_setter({
			app     => '__president',
			setting => 'coding_run_' . $id,
			value   => encode_json($durable),
		});
	}
	return 1;
}

sub coding_run_state_load {
	my ($id) = @_;
	return {} unless defined $id && $id =~ /^[0-9]+$/;
	my $raw = &subs::setting_grabber({ app => '__president', setting => 'coding_run_' . $id });
	my $state = eval { decode_json $raw } if defined $raw && length $raw;
	# The setting is the slim live snapshot (live flags win, e.g. cancel/
	# steer); when it is gone (a finished run's row was deleted, or an older
	# run) the durable table is the history a re-opened panel can still show.
	my $from_settings = ref $state eq 'HASH' ? 1 : 0;
	unless ($from_settings) {
		my $stored = eval { &subs::agent_store_run_load($id) };
		$state = ref $stored eq 'HASH' ? $stored : {};
	}
	# The slim snapshot carries no steps. Re-attach them: the JSONL transcript
	# first (eval-guarded: it may not exist yet for an older run/process, and
	# returns undef when there is no file), then, when the state came from
	# the settings and no transcript gave steps, the durable store's copy.
	# Only a copy that actually has steps is attached, so a state with no
	# steps anywhere comes back exactly as it was read.
	my $has_steps = ref $state->{'steps'} eq 'ARRAY' && scalar @{$state->{'steps'}};
	if (!$has_steps && scalar keys %{$state}) {
		my $steps = eval { &subs::agent_store_transcript_steps($id) };
		if (ref $steps ne 'ARRAY' || !scalar @{$steps}) {
			$steps = undef;
			if ($from_settings) {
				my $stored = eval { &subs::agent_store_run_load($id) };
				if (ref $stored eq 'HASH' && ref $stored->{'steps'} eq 'ARRAY'
					&& scalar @{$stored->{'steps'}}) {
					$steps = $stored->{'steps'};
				}
			}
		}
		if (ref $steps eq 'ARRAY') {
			$state->{'steps'} = $steps;
			$state->{'steps_len'} = scalar @{$steps};
		}
	}
	# These steps are the run's history read back, not this process's appends.
	# A caller that saves this state (the manager answering a stop or a steer,
	# the worker's own steer boundary) must update the run row without writing
	# the list again: agent_store_run_save appends only steps a process made, and
	# re-appending a loaded list doubled a live run's transcript and step rows
	# (run 226, 2026-12-14: 17 steps became 34).
	$state->{'steps_loaded'} = 1
		if ref $state eq 'HASH' && ref $state->{'steps'} eq 'ARRAY' && scalar @{$state->{'steps'}};
	return $state;
}

# Queue a run and remember it against the conversation, so a panel that opens
# later finds the newest run without knowing its id.
sub coding_run_enqueue {
	my ($task, $conversation, $note_uuid, $pen_uuid) = @_;
	$task = '' unless defined $task;
	$conversation = 'coding' unless defined $conversation && length $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	$note_uuid = '' unless defined $note_uuid;
	$note_uuid =~ s/[^A-Za-z0-9_-]//g;
	# A Pen handoff names the room its answer belongs back in; the worker
	# carries the id (it is not derivable once the conversation is named
	# something else) and files the finished run there.
	$pen_uuid = '' unless defined $pen_uuid;
	$pen_uuid =~ s/[^A-Za-z0-9_-]//g;
	# One writer per conversation: a second ask while a run is in flight would
	# race the first for the worktree, so it is refused before it is queued. A
	# finished, failed or stale run does not block a new one.
	my $current = &coding_run_current($conversation);
	my $in_flight = $current->{'state'} // '';
	die "a run is already going in this conversation\n"
		if $in_flight eq 'queued' || $in_flight eq 'active' || $in_flight eq 'thinking'
			|| $in_flight eq 'subagents' || $in_flight eq 'awaiting_approval';
	my $minion = &coding_minion();
	my %job_data = ( task => $task, conversation => $conversation );
	$job_data{'note_uuid'} = $note_uuid if length $note_uuid;
	$job_data{'pen_uuid'} = $pen_uuid if length $pen_uuid;
	my $id = $minion->enqueue(
		coding_run => [ \%job_data ],
		{ queue => 'coding', attempts => 1 }
	);
	&coding_run_state_save($id, {
		run          => $id + 0,
		conversation => $conversation,
		task         => $task,
		state        => 'queued',
		steps        => [],
		( length $note_uuid ? ( note_uuid => $note_uuid ) : () ),
		( length $pen_uuid ? ( pen_uuid => $pen_uuid ) : () ),
		queued       => &subs::rightNow(),
		updated      => &subs::rightNow(),
	});
	&subs::setting_setter({
		app     => '__president',
		setting => 'coding_run_for_' . $conversation,
		value   => $id,
	});
	return $id;
}

# Turn one open JawnOS note into a coding thread. The conversation name is the
# note's stable identity, so a second night finds the same rail row instead of a
# new one. A run still in flight is left alone; a finished or failed run may be
# asked again, which is what reopening a note is for.
sub coding_note_thread {
	my ($uuid, $text) = @_;
	$uuid = '' unless defined $uuid;
	$uuid =~ s/[^A-Za-z0-9_-]//g;
	$text = '' unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'a note uuid and its words are required' }
		unless length $uuid && length $text;
	my $conversation = 'note-' . $uuid;
	my $current = &coding_run_current($conversation);
	my $state = ($current->{'state'} // '');
	if ($state eq 'queued' || $state eq 'active' || $state eq 'thinking'
		|| $state eq 'subagents' || $state eq 'awaiting_approval') {
		return {
			ok => 1, skipped => 'running',
			run => ($current->{'run'} // 0), conversation => $conversation,
		};
	}
	my $run = eval { &coding_run_enqueue($text, $conversation, $uuid) };
	if ($@) {
		my $why = $@;
		$why =~ s/\s+/ /g;
		return { ok => 0, error => $why || 'the coding queue could not be written' };
	}
	# The run's own end titles the thread; this makes the rail row visible while
	# it is still queued. A title failure must not lose the run.
	eval { &Manager::agent_registry_note('coding', $conversation, [ { role => 'user', content => $text } ]) };
	return { ok => 1, run => $run, conversation => $conversation };
}

# The run the panel for `$conversation` should show: the newest one asked for,
# whether it is queued, active or done. A conversation that never ran anything
# answers `none` rather than an error.
sub coding_run_current {
	my ($conversation) = @_;
	$conversation = 'coding' unless defined $conversation && length $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	my $id = &subs::setting_grabber({ app => '__president', setting => 'coding_run_for_' . $conversation });
	return {
		run => 0, conversation => $conversation, state => 'none', steps => [], current => {},
		calls => 0, tokens_in => 0, tokens_out => 0, started => 0, model_ms => 0,
		conversation_calls => 0, conversation_tokens_in => 0, conversation_tokens_out => 0,
		cost => 0, cost_currency => '', cost_text => '',
		run_cost => 0, run_cost_currency => '', run_cost_text => '',
		worker => &coding_worker_alive(),
	} unless defined $id && $id =~ /^[0-9]+$/;
	return &coding_run_view($id);
}

sub coding_worker_alive {
	my $path = &subs::home('~/.president/coding.pid');
	return 0 unless -f $path;
	open(my $fh, '<', $path) or return 0;
	my $pid = <$fh>;
	close $fh;
	$pid = '' unless defined $pid;
	$pid =~ s/\s+//g;
	return 0 unless $pid =~ /^[0-9]+$/ && kill(0, $pid);
	# a recycled pid is not a worker; the command line says which it is. An
	# unreadable command line (no process table, another user) is not evidence
	# against it, so the name test is skipped rather than failed.
	my $cmd = JawnOS::Platform::Process::command_line($pid);
	return 0 if length $cmd && $cmd !~ /Coding\.pl/;
	return 1;
}

# Metered model calls banked for a run, with the tokens they spent: ai_spend
# holds one row per call, so against the step count this is the batching ratio -
# steps per call above 1 rode in actions-batches - and tokens_in/out are the
# run's own token up and down. Every row the run's calls wrote (the parent's and
# a forked subagent's alike) names the run, so the sum is the whole run. 0 when
# the ledger has no rows for it (older runs, unmetered calls).
#
# A live run is read from this in the poll and in every push, so a short cache
# keeps a chatty worker (a snapshot every 700 ms while the model streams) from
# scanning the ledger that often; the poll asks for a fresher answer than the
# push. The cache is per process and only ever grows per run id in flight.
our %coding_run_spend_cache;
sub coding_run_spend {
	my ($id, $ttl) = @_;
	my $empty = { calls => 0, tokens_in => 0, tokens_out => 0, tokens_cached => 0 };
	return $empty unless defined $id && $id =~ /^[0-9]+$/;
	my $now = Time::HiRes::time() * 1000;
	my $cached = $coding_run_spend_cache{$id};
	if ($cached && (!defined $ttl || $now - $cached->{'at'} < $ttl)) {
		return $cached;
	}
	my $row = eval {
		&subs::db_query(
			'select count(*) as n,'
			. ' coalesce(sum(tokens_in), 0) as tokens_in,'
			. ' coalesce(sum(tokens_out), 0) as tokens_out,'
			. ' coalesce(sum(tokens_cached), 0) as tokens_cached'
			. ' from ai_spend where run = ?', "$id")->hashes->[0];
	};
	my $spend = { at => $now, %{$empty} };
	if (ref $row eq 'HASH') {
		$spend->{'calls'}         = ($row->{'n'} // 0) + 0;
		$spend->{'tokens_in'}     = ($row->{'tokens_in'} // 0) + 0;
		$spend->{'tokens_out'}    = ($row->{'tokens_out'} // 0) + 0;
		$spend->{'tokens_cached'} = ($row->{'tokens_cached'} // 0) + 0;
	}
	$coding_run_spend_cache{$id} = $spend;
	if (keys %coding_run_spend_cache > 200) {
		delete @coding_run_spend_cache{ grep { $now - ($coding_run_spend_cache{$_}{'at'} // 0) > 60_000 } keys %coding_run_spend_cache };
	}
	return $spend;
}

# Spend banked for a whole conversation, across every run it has had. The live
# run's own count is in coding_run_spend; this is the thread's lifetime, the
# number the stats line shows as the conversation's cost. Runs are joined by the
# durable agent_run name, and nothing started before the conversation's epoch
# counts: a Forget or a Delete begins a fresh thread under the same name, and the
# money the old one spent must not follow it. A short cache keeps the poll and the
# streaming push from scanning the ledger several times a second.
our %coding_conversation_spend_cache;
sub coding_conversation_spend {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $now = Time::HiRes::time() * 1000;
	my $cached = $coding_conversation_spend_cache{$name};
	if ($cached && $now - $cached->{'at'} < 2000) {
		return $cached;
	}
	my $epoch = eval { &coding_conversation_epoch($name) } || 0;
	my $row = eval {
		&subs::db_query(
			'select count(*) as calls,'
			. ' coalesce(sum(s.tokens_in), 0) as tokens_in,'
			. ' coalesce(sum(s.tokens_out), 0) as tokens_out'
			. ' from ai_spend s join agent_run r on r.id = s.run'
			. ' where r.kind = ? and r.name = ?'
			. ' and (? = 0 or cast(coalesce(nullif(r.started, \'\'), 0) as integer) >= ?)',
			'coding', $name, $epoch, $epoch
		)->hashes->[0];
	};
	my $spend = { at => $now, calls => 0, tokens_in => 0, tokens_out => 0 };
	if (ref $row eq 'HASH') {
		$spend->{'calls'}      = ($row->{'calls'} // 0) + 0;
		$spend->{'tokens_in'}  = ($row->{'tokens_in'} // 0) + 0;
		$spend->{'tokens_out'} = ($row->{'tokens_out'} // 0) + 0;
	}
	$coding_conversation_spend_cache{$name} = $spend;
	if (keys %coding_conversation_spend_cache > 100) {
		delete @coding_conversation_spend_cache{ grep { $now - ($coding_conversation_spend_cache{$_}{'at'} // 0) > 60_000 } keys %coding_conversation_spend_cache };
	}
	return $spend;
}

# Turn a token count into the house's money estimate. Both the live run and the
# whole thread are priced through this, so the two figures read at the same rate.
# An unpriced ledger keeps an empty text and the display says it does not know.
sub coding_tokens_cost {
	my ($tokens) = @_;
	$tokens = (defined $tokens && $tokens =~ /^[0-9]+$/) ? $tokens + 0 : 0;
	my $cost = { cost => 0, cost_currency => '', cost_text => '' };
	return $cost unless $tokens > 0;
	my $per_k = eval { &subs::ai_token_price('1w') };
	return $cost unless defined $per_k && $per_k > 0;
	my $money = $per_k * $tokens / 1000;
	my $currency = eval { &subs::crypto_report_currency() } || 'USD';
	$cost->{'cost'} = $money;
	$cost->{'cost_currency'} = $currency;
	$cost->{'cost_text'} = &subs::currency_money($money) . ' ' . $currency;
	$cost->{'price_per_k'} = $per_k;
	return $cost;
}

# The thread's spend priced at the house's inferred rate. `per_k` is what the
# balance readings say a thousand tokens cost (ai_token_price); the text is
# ready for the stats line, so the browser does not need the currency picker or
# a second money format.
sub coding_conversation_cost {
	my ($conversation) = @_;
	my $spend = &coding_conversation_spend($conversation);
	my $tokens = ($spend->{'tokens_in'} || 0) + ($spend->{'tokens_out'} || 0);
	return {
		conversation_calls      => $spend->{'calls'} || 0,
		conversation_tokens_in  => $spend->{'tokens_in'} || 0,
		conversation_tokens_out => $spend->{'tokens_out'} || 0,
		%{ &coding_tokens_cost($tokens) },
	};
}

sub coding_run_calls {
	my ($id) = @_;
	return (&coding_run_spend($id))->{'calls'};
}

# Is this run still held on an older build? A bump does not move a run in
# flight: the worker keeps the build it started with until the job ends, then
# recycles. The panel says so, instead of leaving a person to wonder why a run
# that began before the newest version is still on the old one. Only a run that
# can still act is held; a finished one has nothing waiting on it, and both
# versions must be known, so an older snapshot (or a run recorded before this
# field existed) never claims a difference it cannot prove.
sub coding_run_restart_waiting {
	my ($state, $tree_version) = @_;
	$state = {} unless ref $state eq 'HASH';
	return 0 unless ($state->{'state'} // '') =~ /^(?:active|awaiting_approval)$/;
	my $run_version = $state->{'version'} // '';
	return 0 unless length $run_version && defined $tree_version && length $tree_version;
	return $run_version eq $tree_version ? 0 : 1;
}

# Lines added and removed in a conversation worktree since its base commit: the
# running tally beside the run number. Tracked changes (working tree plus any
# branch commits) come from `git diff --numstat <base>`; untracked files count
# their lines as added. The base is the merge-base of HEAD and origin/working,
# so a worktree left behind the trunk does not count trunk changes; a plain
# folder with no origin/working compares with HEAD and counts only uncommitted
# work. A missing directory or a git failure is the zero tally, never an error.
# Cached for a couple of seconds so the 1s panel poll does not spawn git every
# time; set $coding_diff_tally_ttl to 0 in a test that wants every call fresh.
our $coding_diff_tally_ttl = 2;
our %coding_diff_tally_cache;
sub coding_diff_tally {
	my ($dir) = @_;
	my $empty = { added => 0, removed => 0, files => 0 };
	return $empty unless defined $dir && !ref $dir && length $dir && -d $dir;
	my $now = time();
	if ($coding_diff_tally_ttl > 0 && ref $coding_diff_tally_cache{$dir} eq 'HASH'
		&& $now - ($coding_diff_tally_cache{$dir}{'at'} // 0) < $coding_diff_tally_ttl) {
		my $hit = $coding_diff_tally_cache{$dir};
		return { added => $hit->{'added'}, removed => $hit->{'removed'}, files => $hit->{'files'} };
	}
	my $quoted = &coding_shell_quote($dir);
	my $base = `cd $quoted && git merge-base HEAD origin/working 2>/dev/null`;
	$base = defined $base ? "$base" : '';
	$base =~ s/\s+$//;
	$base = 'HEAD' unless $base =~ /^[0-9a-fA-F]{7,40}$/;
	my ($added, $removed, $files) = (0, 0, 0);
	my $numstat = `cd $quoted && git diff --numstat $base 2>/dev/null`;
	for my $line (split /\n/, (defined $numstat ? $numstat : '')) {
		next unless $line =~ /^(\d+|-)\t(\d+|-)\t(.+)$/;
		my ($a, $r, $path) = ($1, $2, $3);
		next unless length $path;
		$files++;
		$added += $a if $a =~ /^\d+$/;
		$removed += $r if $r =~ /^\d+$/;
	}
	my $untracked = `cd $quoted && git ls-files --others --exclude-standard -z 2>/dev/null`;
	for my $path (split /\0/, (defined $untracked ? $untracked : '')) {
		next unless length $path;
		my $full = "$dir/$path";
		next unless -f $full && -r $full;
		$files++;
		next if (-s $full // 0) > 2_000_000;
		my $n = eval {
			open(my $fh, '<:raw', $full) or return 0;
			local $/;
			my $data = <$fh>;
			close $fh;
			return 0 unless defined $data && length $data;
			return 0 if index(substr($data, 0, 8192), "\0") >= 0;
			my $c = ($data =~ tr/\n//);
			$c++ if $data !~ /\n$/;
			return $c;
		};
		$n = 0 unless defined $n && $n =~ /^\d+$/;
		$added += $n;
	}
	my $tally = { added => $added + 0, removed => $removed + 0, files => $files + 0 };
	$coding_diff_tally_cache{$dir} = { %$tally, at => $now } if $coding_diff_tally_ttl > 0;
	return $tally;
}

sub coding_run_view {
	my ($id, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $state = &coding_run_state_load($id);
	my $spend = &coding_run_spend($id, 500);
	my $tree_version = &subs::jawn_version();
	my $all_steps = ref $state->{'steps'} eq 'ARRAY' ? $state->{'steps'} : [];
	# A poller already holds the steps it has drawn; `from` sends only the new
	# tail. A long run's whole step list (a write's full content included) was
	# re-sent every second, which cost more on the wire and in the decode than
	# drawing the one or two new steps did. A missing or out-of-range value
	# sends the whole list, so a first look (and an older caller) still works.
	my $from = (defined $opts->{'from'} && $opts->{'from'} =~ /^\d+$/) ? $opts->{'from'} + 0 : 0;
	$from = 0 if $from > scalar @{$all_steps};
	my @tail = $from < scalar @{$all_steps} ? @{$all_steps}[ $from .. $#{$all_steps} ] : ();
	my $window_trim = ref $state->{'window_trim'} eq 'HASH' ? $state->{'window_trim'} : {};
	my $view = {
		run          => (defined $id && $id =~ /^[0-9]+$/) ? $id + 0 : 0,
		conversation => ($state->{'conversation'} // ''),
		task         => ($state->{'task'} // ''),
		state        => ($state->{'state'} // 'none'),
		seq          => ($state->{'seq'} // 0) + 0,
		calls        => $spend->{'calls'},
		tokens_in    => $spend->{'tokens_in'},
		tokens_out   => $spend->{'tokens_out'},
		tokens_cached => ($spend->{'tokens_cached'} // 0) + 0,
		cache_rate   => (($spend->{'tokens_in'} // 0) > 0
			? int(100 * ($spend->{'tokens_cached'} // 0) / $spend->{'tokens_in'} + 0.5) : 0),
		started      => ($state->{'started'} // 0) + 0,
		model_ms     => ($state->{'model_ms'} // 0) + 0,
		semantic_mode => ($state->{'semantic_mode'} // ''),
		tools        => &coding_tool_counts($all_steps),
		# What the model window cost this run: how many turns sent a shortened
		# history, and what that saved. A run that never trimmed reads zeros, and
		# the panel says nothing. The durable record keeps every step regardless.
		window_trim  => {
			trims        => ($window_trim->{'trims'} // 0) + 0,
			chars_elided => ($window_trim->{'chars_elided'} // 0) + 0,
			tokens_saved => ($window_trim->{'tokens_saved'} // 0) + 0,
		},
		step_start   => $from,
		steps_len    => scalar @{$all_steps},
		steps        => \@tail,
		children     => ($state->{'children'} // 0) + 0,
		current      => (ref $state->{'current'} eq 'HASH' ? $state->{'current'} : {}),
		pending_commit => (ref $state->{'pending_commit'} eq 'HASH' ? $state->{'pending_commit'} : {}),
		pending_terminal => (ref $state->{'pending_terminal'} eq 'HASH' ? $state->{'pending_terminal'} : {}),
		pending_question => (ref $state->{'pending_question'} eq 'HASH' ? $state->{'pending_question'} : {}),
		access       => ($state->{'access'} // 'sandbox'),
		phase        => ($state->{'phase'} // 'write'),
		refused_tools => (ref $state->{'refused_tools'} eq 'HASH' ? $state->{'refused_tools'} : {}),
		stop_reason  => ($state->{'stop_reason'} // ''),
		final        => ($state->{'final'} // ''),
		version      => ($state->{'version'} // ''),
		tree_version => $tree_version,
		# True while this run is deliberately finishing on the build it started
		# on because a newer one has landed. The recycle waits for the job to
		# end, so the panel can name the wait instead of leaving it invisible.
		restart_waiting => &coding_run_restart_waiting($state, $tree_version),
		title        => ($state->{'title'} // ''),
		error        => ($state->{'error'} // ''),
		queued       => ($state->{'queued'} // 0) + 0,
		land         => (ref $state->{'land'} eq 'HASH' ? $state->{'land'} : {}),
		land_pending => ($state->{'land_pending'} // 0) + 0,
		worktree     => ($state->{'worktree'} // ''),
		updated      => ($state->{'updated'} // 0) + 0,
		finished     => ($state->{'finished'} // 0) + 0,
		cancel       => ($state->{'cancel'} // 0) ? 1 : 0,
		worker       => &coding_worker_alive(),
		diff         => &coding_diff_tally($state->{'worktree'} // ''),
		agent_name   => &coding_agent_name($state->{'conversation'} // ''),
	};
	# The run's own spend and the thread's lifetime spend, both priced from the
	# balance readings, sit beside the token counts: the line says what this run
	# has cost so far and what the whole conversation has cost.
	my $run_cost = &coding_tokens_cost(($spend->{'tokens_in'} || 0) + ($spend->{'tokens_out'} || 0));
	$view->{'run_cost'} = $run_cost->{'cost'};
	$view->{'run_cost_currency'} = $run_cost->{'cost_currency'};
	$view->{'run_cost_text'} = $run_cost->{'cost_text'};
	my $cost = &coding_conversation_cost($view->{'conversation'});
	$view->{$_} = $cost->{$_} for keys %{$cost};
	# A run whose job row vanished (the master wipes ~/.president/minion.db on
	# a reload) and whose worker never wrote a finish is stale, not forever
	# queued. Say so instead of leaving the panel polling.
	my $job = eval { &coding_minion()->job($id) };
	if ($job) {
		my $info = eval { $job->info } || {};
		my $minion_state = $info->{'state'} // '';
		if ($minion_state eq 'failed' && ($view->{'state'} eq 'queued' || $view->{'state'} eq 'active')) {
			$view->{'state'} = 'failed';
			$view->{'error'} = $info->{'error'} if defined $info->{'error'} && length $info->{'error'};
		}
	}
	elsif ($view->{'state'} eq 'queued' || $view->{'state'} eq 'active') {
		$view->{'state'} = 'stale';
		$view->{'error'} = 'the background coding process is not running this job';
	}
	# A review only a running worker will ever take. Polling it forever, with
	# buttons that answer into the void, is worse than saying it is over.
	if ($view->{'state'} eq 'awaiting_approval' && !$view->{'worker'}) {
		$view->{'state'} = 'stale';
		$view->{'error'} = 'the background coding process is not running, so nothing would take the answer';
	}
	return $view;
}

# Ask a running job to stop. The flag is written first, so a worker that
# outlives the kill (or an older worker with no pid in its snapshot) still
# stops between steps; when the snapshot carries the Minion job child's pid,
# the whole tree is signalled at once and the snapshot settled here instead of
# waiting for the step in flight to finish.
sub coding_run_cancel {
	my ($id) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/;
	my $state = &coding_run_state_load($id);
	return 0 unless ref $state eq 'HASH' && scalar keys %{$state};
	# The request gets its own setting, not just the state blob: the worker
	# saves the whole state after every step and every live delta, and a save
	# prepared before this one would write the flag back to 0. The setting is a
	# single row nothing else rewrites, so a Stop survives.
	&subs::setting_setter({
		app     => '__president',
		setting => 'coding_cancel_' . $id,
		value   => &subs::rightNow(),
	});
	$state->{'cancel'} = 1;
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $state->{'conversation'}, $state);
	# Hard stop. Only a run that is still going has a live process to end, and
	# the start token guards against a recycled pid. kill_tree signals every
	# descendant (the model call, a command, a forked subagent) before the job
	# child itself.
	my $run_state = $state->{'state'} // '';
	my $pid = $state->{'pid'};
	if ($run_state !~ /^(?:finished|failed|stale|none)$/
		&& defined $pid && $pid =~ /^[0-9]+$/ && $pid > 1
		&& JawnOS::Platform::Process::same_process($pid, $state->{'pid_start'})) {
		my $sent = JawnOS::Platform::Process::kill_tree($pid, 'TERM');
		if ($sent) {
			# TERM reaches a command that handles it cleanly; a short wait and
			# then KILL on the whole tree keeps a child that ignores TERM from
			# holding the Stop open.
			my $give_up = time() + 0.5;
			while (time() < $give_up && JawnOS::Platform::Process::same_process($pid, $state->{'pid_start'})) {
				select(undef, undef, undef, 0.02);
			}
			JawnOS::Platform::Process::kill_tree($pid, 'KILL');
			delete $state->{'current'};
			delete $state->{'pending_commit'};
			delete $state->{'pid'};
			delete $state->{'pid_start'};
			$state->{'state'} = 'finished';
			$state->{'final'} = 'Stopped at your request.';
			$state->{'cancel'} = 1;
			$state->{'finished'} = &subs::rightNow();
			$state->{'updated'} = &subs::rightNow();
			&coding_run_state_save($id, $state);
			&coding_run_push($id, $state->{'conversation'}, $state);
			# The killed loop never reaches its own finish, so the thread's
			# memory and the queue job are settled here.
			eval {
				my $conversation = $state->{'conversation'} // 'coding';
				my $remembered = &Manager::coding_conversation_load($conversation);
				$remembered = [] unless ref $remembered eq 'ARRAY';
				my $last = @{$remembered} ? $remembered->[-1] : undef;
				unless (ref $last eq 'HASH' && ($last->{'content'} // '') =~ /^Stopped at your request\./) {
					my $said = 'Stopped at your request.';
					my $handoff = eval { &coding_run_handoff($state->{'steps'}, $said) } // '';
					$said .= "\n\n" . $handoff if length $handoff;
					push @{$remembered}, { role => 'assistant', content => $said, run_id => $id };
					&Manager::coding_conversation_save($conversation, $remembered);
				}
			};
			eval { my $job = &coding_minion()->job($id); $job->fail('stopped at your request') if $job };
			eval { &subs::setting_setter({ app => '__president', setting => 'coding_cancel_' . $id, value => '' }) };
		}
	}
	return 1;
}

# Whether a Stop has been asked for this run: the durable setting first, then
# the snapshot's own flag (an older run, or a request that only reached the
# state). A worker checks this between steps, so the flag can never be lost to a
# state save racing it.
sub coding_run_cancel_requested {
	my ($id) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/;
	my $v = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_cancel_' . $id }) };
	return 1 if defined $v && $v =~ /^\d+$/ && $v > 0;
	my $state = &coding_run_state_load($id);
	return (ref $state eq 'HASH' && $state->{'cancel'}) ? 1 : 0;
}

# A person's word to a run that is already going. The run finishes the step it
# is on, then the loop reads this between steps and joins it to the conversation
# as a user turn before the next model call - so a steer changes course without
# losing the run's place. Notes are queued, so two in one step both land, in order.
sub coding_run_steer {
	my ($id, $text) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/;
	$text = defined $text ? "$text" : '';
	$text =~ s/^\s+|\s+$//g;
	return 0 unless length $text;
	my $state = &coding_run_state_load($id);
	return 0 unless ref $state eq 'HASH' && scalar keys %{$state};
	# a stopped or settled run has nobody left to read the note
	my $run_state = $state->{'state'} // '';
	return 0 if $state->{'cancel'} || $run_state =~ /^(?:finished|failed|stale|none)$/;
	my $notes = ref $state->{'steer'} eq 'ARRAY' ? $state->{'steer'} : [];
	push @{$notes}, { text => $text, at => &subs::rightNow() };
	$state->{'steer'} = $notes;
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $state->{'conversation'}, $state);
	return 1;
}

# Queue a settled run's branch from the panel. The run already committed; this
# is the step a spent turn budget or a stray done can leave out, and it used to
# leave a branch nobody queued. It enqueues without --wait, so the request
# returns with the ticket and the coordinator lands it in its own time; the
# verdict is `perl scripts/land_status.pl --branch <branch>`.
sub coding_land_run {
	my ($id) = @_;
	return { ok => 0, error => 'no run' } unless defined $id && $id =~ /^[0-9]+$/;
	my $state = &coding_run_state_load($id);
	return { ok => 0, error => 'no run' } unless ref $state eq 'HASH' && scalar keys %{$state};
	my $conversation = $state->{'conversation'} // '';
	my $worktree = $state->{'worktree'} // '';
	if (!length $worktree) {
		$worktree = eval { $subs::coding_conversation_repo->($conversation) } // '';
	}
	return { ok => 0, error => 'this run has no worktree to queue' }
		unless length $worktree && -d $worktree;
	my ($ahead) = $subs::coding_git_run->('git', '-C', $worktree, 'rev-list', '--count', 'origin/working..HEAD');
	$ahead = '' unless defined $ahead;
	$ahead =~ s/\s+//g;
	$ahead = 0 unless $ahead =~ /^\d+$/;
	return { ok => 0, error => 'the branch has no commits to queue' } unless $ahead > 0;
	my $cmd = 'cd ' . &subs::coding_shell_quote($worktree)
		. ' && perl scripts/land_enqueue.pl --trunk working --json'
		. (&coding_conversation_auto_approve($conversation) ? ' --allow-dirty' : '') . ' 2>&1';
	my $out = `$cmd`;
	$out = '' unless defined $out;
	my $row;
	foreach my $line ( split /\n/, $out ) {
		next unless $line =~ /^\s*\{/;
		$row = eval { decode_json($line) };
		last if ref $row eq 'HASH' && scalar keys %{$row};
	}
	return { ok => 0, error => 'the queue did not answer', said => substr($out, 0, 400) }
		unless ref $row eq 'HASH' && scalar keys %{$row};
	if (!$row->{'ok'}) {
		return { ok => 0, error => ($row->{'message'} // 'the queue refused it'), said => substr($out, 0, 400) };
	}
	$state->{'land'} = {
		at     => &subs::rightNow(),
		ok     => 1,
		queued => 1,
		ticket => $row->{'id'} // '',
		branch => $row->{'branch'} // '',
		said   => 'queued as ticket ' . ($row->{'id'} // '?'),
	};
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	return {
		ok       => 1,
		ticket   => ($row->{'id'} // ''),
		branch   => ($row->{'branch'} // ''),
		position => $row->{'position'},
	};
}

# The model's reply as one action, or undef when the turn was prose. Kept pure
# so the fallback parsing is testable without a model.
sub coding_parse_action {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my $action = eval { decode_json $text };
	return $action if ref $action eq 'HASH'
		&& (($action->{'action'} // '') ne ''
			|| (ref $action->{'actions'} eq 'ARRAY' && @{ $action->{'actions'} }));
	# A model sometimes emits several JSON actions in one reply, or prose around
	# them. Collect every complete object: one returns itself (the old
	# behaviour), several return as one batch when every one of them is a
	# read-only action the batch validator accepts - a model that reaches for
	# parallel calls gets them, in the one turn it already spent. A reply
	# mixing a write verb in falls back to its first object alone, exactly as
	# before, so nothing is ever reordered into an execution it did not ask
	# for in that order.
	my @found;
	my ($depth, $start, $in_string, $escape) = (0, -1, 0, 0);
	for my $i ( 0 .. length($text) - 1 ) {
		my $ch = substr($text, $i, 1);
		if ($in_string) {
			if ($escape) { $escape = 0; next; }
			if ($ch eq '\\') { $escape = 1; next; }
			$in_string = 0 if $ch eq '"';
			next;
		}
		if ($ch eq '"') { $in_string = 1; next; }
		if ($ch eq '{') { $start = $i if $start < 0; $depth++; next; }
		next unless $ch eq '}' && $depth > 0;
		$depth--;
		next unless $depth == 0 && $start >= 0;
		my $candidate = substr($text, $start, $i - $start + 1);
		my $obj = eval { decode_json $candidate };
		if (ref $obj eq 'HASH'
			&& (($obj->{'action'} // '') ne ''
				|| (ref $obj->{'actions'} eq 'ARRAY' && @{ $obj->{'actions'} }))) {
			push @found, $obj;
		}
		$start = -1;
	}
	return undef unless @found;
	return $found[0] if @found == 1;
	my ($list, $err) = &coding_batch_validate({ actions => \@found }, 0);
	return $err ? $found[0] : { actions => $list };
}

# A reply that was an attempted action but did not parse: it opens a JSON
# object (possibly cut off by an output limit) or carries an `"action"` key.
# Prose is not this, and prose is a final answer rather than a broken turn.
sub coding_looks_like_action {
	my ($text) = @_;
	return 0 unless defined $text && length $text;
	return 1 if $text =~ /^\s*[<\[]/;
	return 1 if $text =~ /^\s*\{/;
	return 1 if $text =~ /\{\s*"action"\s*:/;
	# Some models answer in a tool-call block instead of the one JSON object this
	# agent asks for. That is an attempted action, never a final answer, so the
	# loop retries with the JSON instruction and fails loudly if it persists.
	# A final that opens with < or [ is already caught above; these catch a tag
	# anywhere in the reply, including <tool_result>/<tool_use> and the Anthropic
	# <antml:invoke> / </output> shapes.
	return 1 if $text =~ m{</?(?:[A-Za-z_]+[.:])?(?:invoke|result|tool_call|tool_use|tool_result|function_call|arguments|parameter|output|name)\b[^>]*>}i;
	return 0;
}

# The verbs one {"actions":[...]} batch may carry, parent and child. A child
# gets the read-only investigation and check verbs (list, read, grep, git,
# tests_for, test, locate, help, semantic). A parent may also batch the checked commands (run,
# terminal) and the writes (write, patch, cat, test): items run in order through
# the same gates as lone actions, and the batch loop snapshots a write's
# targets first so a refused item rolls the whole batch back. commit, bump,
# learn and the turn-ending verbs stay lone - they are the run's own finish.
sub coding_batch_validate {
	my ($action, $child, $located, $access) = @_;
	return (undef, undef) unless ref $action eq 'HASH' && defined $action->{'actions'};
	my $list = $action->{'actions'};
	return (undef, 'a batch needs an "actions" list of batchable actions')
		unless ref $list eq 'ARRAY' && @{$list};
	return (undef, "a batch carries at most $coding_batch_max actions; split the rest into the next turn")
		if @{$list} > $coding_batch_max;
	# semantic is the answer to the person's words; a grep of those same words
	# in the same reply competes with it, and the model followed the grep in the
	# measured probes. Keep the two in separate turns, and let semantic's best
	# match be read or patched.
	if (!$child && @{$list} >= 2) {
		my @verbs = map { ref $_ eq 'HASH' ? ($_->{'action'} // '') : '' } @{$list};
		if ((grep { $_ eq 'semantic' } @verbs) && (grep { $_ eq 'grep' } @verbs)) {
			return (undef, 'a batch cannot carry semantic and grep together: ask semantic alone, read or patch its best match (it carries the code and the tests), then grep only for a literal you still need. A grep of the same words competes with the answer.');
		}
	}
	my %ok = $child
		? map { $_ => 1 } qw(list read grep git tests_for test locate help semantic)
		: map { $_ => 1 } qw(list read grep git tests_for locate help sql web_search web_fetch semantic run terminal screen webui write patch cat test);
	# The names this batch has located so far: seeded from the run, then each
	# locate item in order, so [locate X, grep X] is allowed while a bare
	# grep X is not.
	my %located_so_far = ref $located eq 'HASH' ? %{$located} : ();
	foreach my $i (0 .. $#{$list}) {
		my $sub = $list->[$i];
		return (undef, 'batch item ' . ($i + 1) . ' is not an action object')
			unless ref $sub eq 'HASH';
		return (undef, 'batch item ' . ($i + 1) . ' nests another batch; send its actions flat')
			if defined $sub->{'actions'};
		my $verb = $sub->{'action'} // '';
		return (undef, 'batch item ' . ($i + 1) . ' has no "action" verb')
			unless length $verb;
		return (undef, $child
			? "batch item " . ($i + 1) . " ($verb): a subagent batch may carry only list, read, grep, git, tests_for, test, locate, help and semantic; drop $verb or send an allowed verb alone"
			: "batch item " . ($i + 1) . " ($verb) cannot batch; batch only list, read, grep, git, tests_for, locate, help, sql, web_search, web_fetch, semantic, run, terminal, screen, webui, write, patch, cat, test - send $verb alone next turn")
			unless $ok{$verb};
		if (!$child && $verb eq 'locate') {
			my $name = $sub->{'name'} // '';
			$located_so_far{$name} = 1 if length $name;
		}
		# A batch is where most greps ride, so the name rule has to hold here
		# too: grepping a symbol name is the declare-then-use step that locate
		# answers in one line. [locate X, grep X] is the intended batch. The rule
		# is the same in every access mode: a shell does not make a name a literal.
		if (!$child && $verb eq 'grep' && ref $located eq 'HASH') {
			my $name = &coding_name_pattern($sub->{'pattern'});
			if (length $name && !$located_so_far{$name}) {
				return (undef, 'batch item ' . ($i + 1) . ' greps the name ' . $name
					. '; ask locate ' . $name . ' ("body":true) first - it gives the declaration and its body, '
					. 'then batch the grep for its uses. A name is not a literal.');
			}
		}
	}
	return ($list, undef);
}

# Snapshot every file a batch's write/patch items will touch, before item one
# runs: its path, whether it existed, and its text (small files only - a file
# past the cap is recorded as absent-sized and skipped by the rollback, which
# is still better than no batch). coding_batch_rollback puts them all back,
# so a refused item mid-batch leaves nothing from the batch behind.
sub coding_batch_snapshot {
	my ($list) = @_;
	my %backup;
	return \%backup unless ref $list eq 'ARRAY';
	foreach my $sub (@{$list}) {
		next unless ref $sub eq 'HASH';
		my $verb = $sub->{'action'} // '';
		my $cat_write = 0;
		if ($verb eq 'cat') {
			my $mode = (defined $sub->{'mode'} && !ref $sub->{'mode'}) ? lc "$sub->{'mode'}" : 'read';
			$cat_write = ($mode eq 'write' || $mode eq 'append') ? 1 : 0;
		}
		next unless $verb eq 'write' || $verb eq 'patch' || $cat_write;
		my @paths;
		if ($verb eq 'patch' && ref $sub->{'patches'} eq 'ARRAY') {
			push @paths, map { (ref $_ eq 'HASH') ? ($_->{'path'} // $sub->{'path'}) : undef } @{ $sub->{'patches'} };
		}
		else {
			push @paths, $sub->{'path'};
		}
		foreach my $p (@paths) {
			next unless defined $p && length $p;
			my $rel = $p;
			$rel =~ s{^\./+}{};
			$rel =~ s{^/+}{};
			next if exists $backup{$rel};
			my $abs = &coding_path($p);
			next unless defined $abs && length $abs;
			if (-f $abs && (-s $abs // 0) < 1_000_000) {
				my $text = eval {
					open my $fh, '<', $abs or die $!;
					local $/;
					my $t = <$fh>;
					close $fh;
					$t // '';
				};
				# An unreadable file is skipped, never recorded as empty:
				# rollback must not truncate what it could not snapshot.
				$backup{$rel} = defined $text
					? { abs => $abs, exists => 1, text => $text }
					: { abs => $abs, skip => 1 };
			}
			elsif (-e $abs) {
				# Too large to snapshot: rollback leaves it alone rather than
				# mistaking it for a file the batch created.
				$backup{$rel} = { abs => $abs, skip => 1 };
			}
			else {
				$backup{$rel} = { abs => $abs, exists => 0, text => '' };
			}
		}
	}
	return \%backup;
}

sub coding_batch_rollback {
	my ($backup) = @_;
	return 0 unless ref $backup eq 'HASH';
	my $n = 0;
	foreach my $rel (keys %{$backup}) {
		my $rec = $backup->{$rel};
		next unless ref $rec eq 'HASH' && defined $rec->{'abs'} && length $rec->{'abs'};
		next if $rec->{'skip'};
		if ($rec->{'exists'}) {
			&coding_write_file($rec->{'abs'}, $rec->{'text'} // '');
			$n++;
		}
		elsif (-e $rec->{'abs'}) {
			unlink $rec->{'abs'};
			$n++;
		}
	}
	return $n;
}

# A grep pattern that is really a code name: one bare identifier carrying an
# uppercase letter or an underscore. It is the shape where.pl answers with the
# declaration (and its body), so a grep for it is a turn spent rediscovering
# the file. Lowercase words, phrases, patterns and paths are not this.
sub coding_name_pattern {
	my ($pattern) = @_;
	$pattern = '' unless defined $pattern;
	$pattern =~ s/^\s+|\s+$//g;
	return '' unless $pattern =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
	return '' unless $pattern =~ /[A-Z_]/;
	return $pattern;
}

# Whether a single batchable read is bounced back once, unexecuted, so the
# model resends it inside an actions-batch. Prompting alone did not take:
# three measured probes after the batch-by-default wording (v0.1.5509,
# v0.1.5511) ran 49 read-only steps and not one batch - the first single
# action sets the precedent the whole history then copies. One bounce per
# run, and none once a real batch (>= 2 items) has run: a genuinely lone
# read resends alone and executes, so dependent reads after the first cost
# nothing extra. $bounced/$batched are the loop's flags; '' means run it.
sub coding_batch_bounce {
	my ($action, $child, $bounced, $batched) = @_;
	return '' if $bounced || $batched;
	return '' unless ref $action eq 'HASH' && !defined $action->{'actions'};
	# locate, semantic and grep stay out of the batch bounce: the first two are
	# first moves whose answer the next read or patch follows, and a grep after
	# one of them is a deliberate literal, not a read to gather.
	my %ok = $child
		? map { $_ => 1 } qw(list read)
		: map { $_ => 1 } qw(list read git tests_for help);
	return '' unless $ok{ $action->{'action'} // '' };
	return $child
		? "refused: that read can batch. Send ONE actions-batch - {\"actions\":[{...},{...}]} with up to $coding_batch_max list/read actions for every independent read you need next, and the answers come back together labelled [1/N]. Do not spend a turn per read. If this turn truly needs only this one read, send it alone again and it will run."
		: "refused: that read can batch. Send ONE actions-batch - {\"actions\":[{...},{...}]} with up to $coding_batch_max read-only actions (list, read, git, tests_for, help, run, terminal, write, patch, cat, test) for every independent read you need next, and the answers come back together labelled [1/N]. Do not spend a turn per read. If this turn truly needs only this one read, send it alone again and it will run.";
}

# Whether a single grep bounces, unexecuted, toward the tool that answers it.
#
# Two rules, both measured: the probes used locate about 0-1 times per run
# while grep ran 22-100, and a quarter to a third of those greps were a bare
# name where.pl declares in one line. So:
#
# - A pattern that is a name (coding_name_pattern) bounces once per name until
#   that name has been through locate in this run; the same name greps freely
#   after that, because "where is it used" is a real grep.
# - Any other first grep still bounces once per run until locate or semantic
#   has run, as before.
#
# Both rules hold in every access mode, Guard and Off included: a shell makes a
# survey cheap, not a name search right. A resend executes, so a literal the
# indexes cannot know is never blocked for long. Parent only: a child may not
# locate or semantic. $state is the loop's hash ({once, "name:X"}), $located
# the run's set of located names; '' means run it. $access is accepted for
# callers but no longer relaxes the rule.
sub coding_locate_bounce {
	my ($action, $state, $located, $access) = @_;
	return '' unless ref $action eq 'HASH' && !defined $action->{'actions'};
	return '' unless ($action->{'action'} // '') eq 'grep';
	$state = {} unless ref $state eq 'HASH';
	$located = {} unless ref $located eq 'HASH';
	my $name = &coding_name_pattern($action->{'pattern'});
	if (length $name) {
		return '' if $located->{$name};
		return '' if $state->{'name:' . $name};
		$state->{'name:' . $name} = 1;
		return 'refused: "' . $name . '" is a name, not a literal. Ask locate first: '
			. '{"action":"locate","name":"' . $name . '","body":true} - it gives the declaration and its body in one step. '
			. 'After that, send this grep again if you need where it is used, and it will run.';
	}
	return '' if $state->{'once'} || $state->{'seen'};
	$state->{'once'} = 1;
	return 'refused: before grepping for where something lives, use locate (scripts/where.pl) for a name, route or file, or semantic for a plain-words description - they answer in one step what grep takes several to find. Grep is for a literal, a string or a comment the indexes do not know. If this grep is for such a literal, send it alone again and it will run.';
}

# One line naming what a batch item asked for, capped, for its [i/n] header.
sub coding_batch_label {
	my ($action) = @_;
	$action = {} unless ref $action eq 'HASH';
	my $verb = $action->{'action'} // '';
	my $detail = $action->{'path'} // $action->{'name'} // $action->{'pattern'}
		// $action->{'app'} // $action->{'query'} // $action->{'paths'} // '';
	$detail = join(', ', @{ $action->{'paths'} }) if ref $detail eq 'ARRAY';
	$detail = "$detail";
	$detail =~ s/\s+/ /g;
	$detail = substr($detail, 0, 120) if length($detail) > 120;
	return length($detail) ? "$verb $detail" : $verb;
}

# The answers of a batch as one observation: a labelled block per item, each
# trimmed, the whole capped. Pure, so the caps are testable without a model.
sub coding_batch_combine {
	my ($items) = @_;
	$items = [] unless ref $items eq 'ARRAY';
	my $n = scalar @{$items};
	my $out = '';
	foreach my $i (0 .. $#{$items}) {
		my $item = $items->[$i] || {};
		my $obs = defined $item->{'obs'} ? "$item->{'obs'}" : '';
		$obs =~ s/\x00//g;
		if (length($obs) > $coding_batch_item_chars) {
			$obs = substr($obs, 0, $coding_batch_item_chars) . "\n... [batch item trimmed]";
		}
		$out .= '[' . ($i + 1) . "/$n] " . &coding_batch_label($item->{'action'}) . "\n$obs\n\n";
	}
	$out =~ s/\n+\z/\n/;
	return $out unless length($out) > $coding_batch_total_chars;
	return substr($out, 0, $coding_batch_total_chars) . "\n... [batch trimmed]";
}

# ---- the model window --------------------------------------------------------
# Every turn rebuilt the model's history from the run's line stream - the
# thread, the task, and one ACTION/OBSERVATION pair per turn - and sent all of
# it, so a run that read a few large files paid for them on every later call
# (one real run reached 108k prompt tokens). The window keeps turns verbatim
# until a character budget and replaces the oldest with one line saying what was
# tried and what came back. The newest observation and the task are never elided,
# and a step that staged something for the person's yes is kept as well.
#
# The elision boundary is sticky, not a sliding `newest six'. A sliding boundary
# rewrites the middle of the prompt every turn: the provider's prefix cache ends
# where the first summarised turn begins, so the whole recent tail was re-read at
# full price on every call (measured 17-54% cache on a run that should have been
# 95%+). The caller carries `keep_from` across the run; turns stay verbatim until
# the budget is exceeded, then a batch of the oldest is compacted at once. Between
# compactions the prompt is append-only, so a provider cache can hold all of it.
#
# Only the prompt shrinks. @lines is still the run's own stream, and the durable
# record (the state's steps, the ledger, the transcript) keeps every byte, so
# the panel and the next thread read the whole run.
our $coding_window_cap = 60000;     # characters (~15k tokens): when no context is known
# After a compaction, leave this share of the budget free. Filling to the brim
# would force another one-turn compaction on the next call; the low-water mark
# buys a run of append-only turns between batches.
our $coding_window_compact_ratio = 0.7;
our $coding_window_observation = 12000; # one turn's observation ceiling (~3k tokens)
our $coding_window_summary_bytes = 220;
# The budget's conservative ratio. English and source code run about four
# characters to a token, so a window planned at three leaves a quarter of its
# room in hand for the tokenizer to disagree with us.
our $coding_window_token_chars = 3;
# The smallest window worth sending: a task line and the newest tail. A role
# context too small for anything more still gets this, and the staged
# degradation above it still applies.
our $coding_window_floor = 4000;
# What a count of characters is worth in tokens, for the counter a person
# reads. Four characters to a token is the house's prompt estimator's ratio
# (ai_ollama_prompt_tokens); the budget above plans at three, so it
# under-fills rather than overruns.
our $coding_window_estimate_chars = 4;

# The window's character cap for a model's context. num_ctx is the model's whole
# window, and the system prompt and the output budget are spent from it too, so
# only what is left may carry the run's history. `undef` (a provider that does
# not report a window) keeps the fixed fallback. Pure: nothing is read here, so
# the arithmetic is testable without a model or a machine.

require "JawnOS/Domain/Coding2.pm";

1;
