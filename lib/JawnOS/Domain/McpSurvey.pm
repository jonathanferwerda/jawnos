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
# the first read after the last write). Every read/run answer names the turns
# and minutes left before a write is required. At the soft limit the line asks
# for a write; at the hard limit the read-side tools are refused until a
# write, patch or claim resets the budget. A thread declared research
# (jawnos_privacy_scope intent "research") is told its totals but never
# refused: a question was asked, not a build.
use strict;
use warnings;
use utf8;

our $mcp_survey_turns_soft = 12;
our $mcp_survey_turns_hard = 30;
our $mcp_survey_minutes_soft = 10;
our $mcp_survey_minutes_hard = 25;
# Read calls within this many seconds of the last one are one turn (a parallel
# batch from one model reply), so a wide batch does not burn the turn allowance
# while it still costs wall-clock minutes.
our $mcp_survey_turn_gap = 5;

sub mcp_survey_num {
	my ($v, $default, $min, $max) = @_;
	return $default unless defined $v && !ref $v && "$v" =~ /^-?\d+(?:\.\d+)?$/;
	my $n = 0 + $v;
	$n = $min if defined $min && $n < $min;
	$n = $max if defined $max && $n > $max;
	return $n;
}

# The clamped limits. A missing or bad value uses the house default; the low
# and high ends are clamped so a typo cannot make every read refused at once
# or let a thread survey without bound. Hard is always above soft.
sub mcp_survey_limits {
	my ($raw) = @_;
	$raw = {} unless ref $raw eq 'HASH';
	my $ts = &mcp_survey_num($raw->{'turns_soft'}, $mcp_survey_turns_soft, 1, 60);
	my $th = &mcp_survey_num($raw->{'turns_hard'}, $mcp_survey_turns_hard, 2, 300);
	$th = $ts + 1 if $th <= $ts;
	my $ms = &mcp_survey_num($raw->{'minutes_soft'}, $mcp_survey_minutes_soft, 1, 60);
	my $mh = &mcp_survey_num($raw->{'minutes_hard'}, $mcp_survey_minutes_hard, 2, 180);
	$mh = $ms + 1 if $mh <= $ms;
	return {
		turns_soft => $ts,
		turns_hard => $th,
		minutes_soft => $ms,
		minutes_hard => $mh,
	};
}

# How one call counts: a write, patch or claim (and a write-scope subagent)
# resets the survey; a read, grep, run, tests, help, fetch or read-scope
# subagent is a survey turn; the scope and clock tools are neutral.
sub mcp_survey_tool_kind {
	my ($tool, $args) = @_;
	return 'none' unless defined $tool && !ref $tool && length $tool;
	return 'none' if $tool eq 'jawnos_privacy_scope' || $tool eq 'jawnos_time';
	return 'progress' if $tool eq 'jawnos_write' || $tool eq 'jawnos_patch';
	if ($tool eq 'jawnos_claim') {
		my $action = (ref $args eq 'HASH' && defined $args->{'action'} && !ref $args->{'action'})
			? "$args->{'action'}" : 'claim';
		return $action eq 'claim' ? 'progress' : 'read';
	}
	if ($tool eq 'spawn_agent') {
		my $scope = (ref $args eq 'HASH' && defined $args->{'scope'} && !ref $args->{'scope'})
			? "$args->{'scope'}" : 'read';
		return $scope eq 'write' ? 'progress' : 'read';
	}
	return 'read';
}

sub mcp_survey_intent {
	my ($state) = @_;
	my $i = ref $state eq 'HASH' ? ($state->{'intent'} // '') : '';
	$i = '' if ref $i;
	return $i eq 'research' ? 'research' : 'build';
}

# The state after one call: progress (a write, patch or claim) resets the
# turns and the clock and returns the thread to build; a read advances a turn
# only when it arrives more than the gap after the previous read. Pure.
sub mcp_survey_step {
	my ($state, $action, $now, $gap) = @_;
	my $intent = &mcp_survey_intent($state);
	my $turns = ref $state eq 'HASH' ? &mcp_survey_num($state->{'turns'}, 0, 0, undef) : 0;
	my $started = ref $state eq 'HASH' ? &mcp_survey_num($state->{'started'}, 0, 0, undef) : 0;
	my $last = ref $state eq 'HASH' ? &mcp_survey_num($state->{'last'}, 0, 0, undef) : 0;
	$now = &mcp_survey_num($now, 0, 0, undef);
	$gap = &mcp_survey_num($gap, $mcp_survey_turn_gap, 0, undef);
	if (defined $action && $action eq 'progress') {
		return { turns => 0, started => 0, last => 0, intent => 'build' };
	}
	return { turns => $turns, started => $started, last => $last, intent => $intent }
		unless defined $action && $action eq 'read';
	if ($started <= 0 || $turns <= 0) {
		return { turns => 1, started => $now, last => $now, intent => $intent };
	}
	if ($now - $last > $gap) {
		return { turns => $turns + 1, started => $started, last => $now, intent => $intent };
	}
	return { turns => $turns, started => $started, last => $now, intent => $intent };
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

# 'research' never refuses; otherwise 'hard' at either hard limit, 'soft' at
# either soft limit, 'ok' below both.
sub mcp_survey_verdict {
	my ($state, $limits, $now) = @_;
	my $l = &mcp_survey_limits($limits);
	return 'research' if &mcp_survey_intent($state) eq 'research';
	my $turns = &mcp_survey_turns_used($state);
	my $min = &mcp_survey_minutes_used($state, $now);
	return 'hard' if $turns >= $l->{'turns_hard'} || $min >= $l->{'minutes_hard'};
	return 'soft' if $turns >= $l->{'turns_soft'} || $min >= $l->{'minutes_soft'};
	return 'ok';
}

# The line appended to every read/run tool answer: the turns and minutes left
# before a write is required, and what to do in the last stretch.
sub mcp_survey_note {
	my ($state, $limits, $now) = @_;
	my $l = &mcp_survey_limits($limits);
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
			. " (a write, patch or claim still resets it).";
	}
	my $v = &mcp_survey_verdict($state, $l, $now);
	if ($v eq 'hard') {
		return "Survey budget spent: $turns turns and " . sprintf('%.0f', $min)
			. " min without a write; read-only and run tools are closed until you write, patch or claim.";
	}
	if ($v eq 'soft') {
		return "Survey low: $tleft turns and $mleft min left before a write is required"
			. " - write with what you have now (or say what is still missing);"
			. " a write, patch or claim resets it.";
	}
	return "Survey: $tleft turns and $mleft min left before a write is required"
		. " (a write, patch or claim resets it).";
}

# The refusal shown when a read/run call arrives past a hard limit. Empty below
# it. Names the numbers, what resets the budget, and the research declaration.
sub mcp_survey_refusal {
	my ($state, $limits, $now) = @_;
	return '' unless &mcp_survey_verdict($state, $limits, $now) eq 'hard';
	my $turns = &mcp_survey_turns_used($state);
	my $min = &mcp_survey_minutes_used($state, $now);
	return 'refused: survey budget spent (' . $turns . ' turns and ' . sprintf('%.0f', $min)
		. ' min without a write). Read-only and run tools are closed until you write, patch'
		. ' or claim; write with what you have, or say what is still missing. If this thread'
		. ' is research only (no build was asked for), call jawnos_privacy_scope with'
		. ' intent "research" to keep reading.';
}

1;
