#!/usr/bin/perl
package subs;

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

our $coding_batch_item_chars;
our $coding_batch_max;
our $coding_batch_total_chars;
our $coding_child_depth;
our $coding_child_event_bytes;
our $coding_child_event_file_bytes;
our $coding_child_max;
our $coding_child_steps_max;
our $coding_child_tree_max;
our $coding_child_turns;
our $coding_child_turns_max;
our $coding_compact_chars;
our $coding_live_bytes;
our $coding_minion;
our $coding_reasoning_view_bytes;
our $coding_run_turns;
our $coding_step_view_bytes;
our $coding_survey_hard;
our $coding_survey_soft;
our $coding_window_cap;
our $coding_window_compact_ratio;
our $coding_window_estimate_chars;
our $coding_window_floor;
our $coding_window_observation;
our $coding_window_summary_bytes;
our $coding_window_token_chars;
our %coding_conversation_spend_cache;
our %coding_run_spend_cache;
our @CODING_CACHE_EVICT_VERBS;
our @CODING_READ_VERBS;
our @CODING_READ_WORDS;
our @CODING_SURVEY_READ_VERBS;
our @CODING_TERMINAL_RISK;
our @CODING_VERB_ORDER;
our @CODING_WRITE_VERBS;
our @CODING_WRITE_WORDS;

sub coding_window_budget {
	my ($num_ctx, $system_chars, $output_tokens) = @_;
	return $coding_window_cap
		unless defined $num_ctx && !ref $num_ctx && $num_ctx =~ /^\d+$/ && $num_ctx > 0;
	$system_chars = 0 unless defined $system_chars && !ref $system_chars && $system_chars =~ /^\d+$/;
	$output_tokens = 0 unless defined $output_tokens && !ref $output_tokens && $output_tokens =~ /^\d+$/;
	# One system message costs a few tokens of framing on top of its text.
	my $system_tokens = int(($system_chars + $coding_window_token_chars - 1) / $coding_window_token_chars) + 4;
	my $cap = int(($num_ctx - $system_tokens - $output_tokens) * $coding_window_token_chars);
	return $cap < $coding_window_floor ? $coding_window_floor : $cap;
}

# The window's cap for a model, resolved from the model's own context on the
# machine making the call. The window is a fact about the selected model, so it
# is known for every provider: a local daemon states it (ai_model_context_window
# reads `/api/show` once per model), a hosted family publishes it, and a peer's
# model is resolved here rather than asked of the peer. A local daemon's role
# setting still applies, because that is the num_ctx the call actually sends. A
# model whose window this house cannot know keeps the fixed fallback.
sub coding_window_cap_for {
	my ($model, $system_chars, $thinking) = @_;
	$model = '' unless defined $model && !ref $model;
	return $coding_window_cap unless length $model;
	my $window = eval { &subs::ai_model_context_window($model) };
	return $coding_window_cap unless defined $window && $window =~ /^\d+$/ && $window > 0;
	my $provider = eval { &subs::ai_model_provider($model) } // '';
	my $opt = {};
	my $num_ctx;
	if ($provider eq 'ollama' && $model !~ /:[\w.-]*cloud\b/i) {
		$opt = eval { &subs::ai_ollama_role_override('coding_assistant') };
		$opt = {} unless ref $opt eq 'HASH';
		$num_ctx = eval { &subs::ai_ollama_num_ctx($model, &subs::ai_mem_available(), 'coding_assistant', $opt) };
	}
	else {
		$num_ctx = eval { &subs::ai_model_context_budget($model, &subs::ai_mem_available()) };
	}
	return $coding_window_cap unless defined $num_ctx && $num_ctx =~ /^\d+$/;
	my $output = eval { &subs::ai_ollama_predict_budget($model, 'coding_assistant', $opt, $thinking) };
	$output = 0 unless defined $output && $output =~ /^\d+$/;
	return &coding_window_budget($num_ctx, $system_chars, $output);
}

# ---- keeping the model context warm -----------------------------------------
# A local Ollama daemon unloads a model (and its KV cache) when keep_alive runs
# out, a hosted provider expires its prefix cache after a quiet stretch, and a
# different model call can evict the cached prefix altogether. A coding run is
# quiet for minutes while a terminal command, a test or a review wait runs, and
# the next turn then re-reads the whole conversation at full price. While the
# worker waits, the run pings its own model with the stable prefix it last sent
# (system + history) plus a tiny trailing user message and a one-token output
# cap: the cache stays warm and the next turn extends that same prefix.
#
# How long a quiet stretch may last before a ping. This is the fallback default;
# Configure -> Plat carries a per-provider Ping interval setting (0 turns pings
# off for that provider), read through ai_model_ping_seconds. Two minutes leaves
# margin under a typical five-minute prefix-cache TTL and a local daemon's
# 15-minute keep_alive, and a five-minute terminal command pays at most two
# pings.
our $coding_ping_seconds = 120;

# Whether a quiet stretch is long enough to ping. Pure, so the gate is tested
# without waiting or a model.
sub coding_ping_due {
	my ($last, $now, $interval) = @_;
	$last = (defined $last && !ref $last && $last =~ /^\d+(?:\.\d+)?$/) ? $last + 0 : 0;
	$now = (defined $now && !ref $now && $now =~ /^\d+(?:\.\d+)?$/) ? $now + 0 : 0;
	$interval = $coding_ping_seconds
		unless defined $interval && !ref $interval && $interval =~ /^\d+(?:\.\d+)?$/;
	return 0 if $interval <= 0;
	return ($now - $last >= $interval) ? 1 : 0;
}

# One best-effort keep-warm ping. The prefix is exactly the system prompt and
# history the run's last turn sent; the trailing message is tiny and the reply
# is ignored. On an Ollama provider the thinking level is kept too, because
# Ollama keys its cache slot by it; other providers cache by content and get no
# thinking spend. A failure is swallowed: a ping must never fail a run or become
# a step in its record.
sub coding_model_ping {
	my ($model, $system, $history, $thinking, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return 0 unless defined $model && !ref $model && length $model;
	$system = (defined $system && !ref $system) ? "$system" : '';
	$history = (defined $history && !ref $history) ? "$history" : '';
	my @messages;
	push @messages, { role => 'system', content => $system } if length $system;
	push @messages, { role => 'user', content => $history } if length $history;
	push @messages, { role => 'user', content => 'ping' };
	my $provider = eval { &subs::ai_model_provider($model) } // '';
	my $slot = ($provider eq 'ollama' || $provider eq 'ollama_cloud' || $provider eq 'ollama_remote')
		? $thinking : '';
	$slot = (defined $slot && !ref $slot) ? "$slot" : '';
	my $why = (defined $opt->{'why'} && !ref $opt->{'why'}) ? "$opt->{'why'}" : '';
	my %ping_opt = (
		ping                 => 1,
		json                 => 1,
		num_predict          => 1,
		cache_note           => 'keep-warm ping' . (length $why ? ' (' . $why . ')' : ''),
		connect_timeout      => 3,
		inactivity_timeout   => 15,
		request_timeout      => 30,
		slot_wait            => 3,
	);
	$ping_opt{'run'} = $opt->{'run'} if defined $opt->{'run'} && length "$opt->{'run'}";
	$ping_opt{'privacy_scope'} = $opt->{'privacy_scope'}
		if defined $opt->{'privacy_scope'} && length "$opt->{'privacy_scope'}";
	my $ok = eval {
		# A keep-warm ping is silent: a transient failure must not be spoken aloud.
		no warnings 'once';
		local *subs::say_it = sub { 1 };
		my ($parts, $err) = &subs::ai_chat_parts_with_fallback(
			$model, '', \@messages, $slot, 'coding_assistant', \%ping_opt);
		$err ? 0 : 1;
	};
	return ($ok && !$@) ? 1 : 0;
}

# Add one turn's trim to the run's counters. Pure: it returns a new hash, so a
# test can prove what a trim counts without running a job. `full_chars` is the
# run stream that would have been sent and `sent_chars` what the window sent;
# the difference is the characters this turn did not pay for. The token figure
# follows from the whole running total, so it cannot drift from the char count.
sub coding_window_trim_note {
	my ($trim, $full_chars, $sent_chars) = @_;
	$trim = {} unless ref $trim eq 'HASH';
	$full_chars = 0 unless defined $full_chars && !ref $full_chars && $full_chars =~ /^\d+$/;
	$sent_chars = 0 unless defined $sent_chars && !ref $sent_chars && $sent_chars =~ /^\d+$/;
	my $saved = $full_chars - $sent_chars;
	$saved = 0 if $saved < 0;
	my $chars = ($trim->{'chars_elided'} // 0) + $saved;
	return {
		trims        => ($trim->{'trims'} // 0) + 1,
		chars_elided => $chars,
		tokens_saved => int($chars / $coding_window_estimate_chars),
	};
}

# What one action asked for, in a line: the verb and its target. `command` and
# `task` are here because a run and an agent step name their work there, not in
# a path.
sub coding_window_label {
	my ($action) = @_;
	$action = {} unless ref $action eq 'HASH';
	my $verb = $action->{'action'} // '';
	my $detail = $action->{'path'} // $action->{'name'} // $action->{'pattern'}
		// $action->{'app'} // $action->{'query'} // $action->{'command'}
		// $action->{'task'} // '';
	$detail = join(', ', @{ $action->{'paths'} }) if ref $detail eq 'ARRAY';
	$detail = "$detail";
	$detail =~ s/\s+/ /g;
	$detail = substr($detail, 0, 100) if length($detail) > 100;
	return length($verb) ? (length($detail) ? "$verb $detail" : $verb) : ($detail || 'a step');
}

# One old turn as a single line: what was tried, and the first of its answer.
# A batch is named by its items rather than as an opaque verb.
sub coding_window_summary {
	my ($action_line, $observation) = @_;
	my $json = defined $action_line ? "$action_line" : '';
	$json =~ s/^ACTION:\s*//;
	my $action = eval { decode_json($json) };
	$action = {} unless ref $action eq 'HASH';
	my $what = '';
	if (ref $action->{'actions'} eq 'ARRAY' && scalar @{ $action->{'actions'} }) {
		$what = 'batch of ' . scalar(@{ $action->{'actions'} }) . ': '
			. join('; ', map { &coding_window_label($_) } @{ $action->{'actions'} });
	}
	else { $what = &coding_window_label($action); }
	$what = substr($what, 0, 160) . '...' if length($what) > 160;
	my $said = defined $observation ? "$observation" : '';
	$said =~ s/\x00//g;
	$said =~ s/\s+/ /g;
	$said =~ s/^\s+|\s+$//g;
	$said = substr($said, 0, $coding_window_summary_bytes) . '...'
		if length($said) > $coding_window_summary_bytes;
	$said = '(no output)' unless length $said;
	return "STEP (elided): $what -> $said";
}

# One turn's observation, bounded before it joins the window. A read can carry
# a whole file; the model only needs enough of it to decide the next move, and
# the whole answer is on disk. Keep the head and the tail (the tail carries the
# error, the last line, or the match the model is looking for) and say how to
# get the rest. Pure.
sub coding_window_turn {
	my ($full) = @_;
	$full = defined $full ? "$full" : '';
	return $full unless length($full) > $coding_window_observation;
	my $marker = "\nOBSERVATION: ";
	my $at = rindex($full, $marker);
	return $full if $at < 0;
	my $head = substr($full, 0, $at);
	my $obs = substr($full, $at + length($marker));
	my $keep = $coding_window_observation;
	my $half = int(($keep - 90) / 2);
	$half = 0 if $half < 0;
	my $note = "\n... [observation trimmed to $keep chars; the run record has it whole - re-read a narrower range for the rest]\n";
	my $tail = $half > 0 ? substr($obs, -$half) : '';
	my $body = substr($obs, 0, $half) . $note . $tail;
	return $head . $marker . $body;
}

# The lines a run sends as its history, and the thread count that history
# carries. With a window carried from the previous run (AgentStore keeps the
# text under database/coding-runs/windows), the run starts from that text and
# appends only the thread turns saved since `turns`, so its request extends the
# last one: the provider's prefix cache reaches the prior pass and the
# observations it gathered are still in the prompt. Without one - a first run,
# a compacted or forgotten thread, or a window more than 40 turns behind - it
# falls back to the recent thread, as before. The task is appended last either
# way; the returned count is the thread size after the caller saves it, which is
# what the next run's window cursor will be, and the last flag says whether the
# carried window was used (only then does its slot apply).
sub coding_thread_lines {
	my ($carried, $remembered, $task) = @_;
	$task = '' unless defined $task && !ref $task;
	my @thread = ref $remembered eq 'ARRAY' ? @{$remembered} : ();
	my $count = scalar @thread;
	my $from = $count > 40 ? $count - 40 : 0;
	my $base = '';
	my $used = 0;
	if (ref $carried eq 'HASH'
		&& defined $carried->{'text'} && !ref $carried->{'text'} && length $carried->{'text'}
		&& defined $carried->{'turns'} && !ref $carried->{'turns'} && "$carried->{'turns'}" =~ /^\d+$/) {
		my $at = $carried->{'turns'} + 0;
		# A compacted or forgotten thread is shorter than the window records, so
		# the window belongs to a history that no longer exists. A window more
		# than 40 turns behind is not worth carrying either: the run rebuilds
		# from the recent thread instead of replaying a stale one.
		if ($at <= $count && $count - $at <= 40) {
			$from = $at;
			$base = $carried->{'text'};
			$used = 1;
		}
	}
	# Prefer the logical records saved beside the text: an observation may hold
	# a source line that starts with "ACTION: ", and re-splitting the text on
	# newlines would misread it as the start of a step on the next pass. A
	# window from before records were kept still falls back to the split.
	my @lines = (ref $carried eq 'HASH' && ref $carried->{'lines'} eq 'ARRAY' && $used)
		? @{ $carried->{'lines'} }
		: (length $base ? split(/\n/, $base) : ());
	foreach my $m ( @thread[ $from .. $#thread ] ) {
		next unless ref $m eq 'HASH';
		next unless defined $m->{'content'} && length $m->{'content'};
		push @lines, (($m->{'role'} || 'user') eq 'user' ? 'USER: ' : 'AGENT: ') . $m->{'content'};
	}
	push @lines, 'USER: ' . $task;
	push @lines, 'TASK: ' . $task;
	return (\@lines, $count + 1, $used);
}

# The model window from the run's line stream. Returns { text, chars, full_chars,
# steps, keep_from, elided, omitted, capped, trimmed }. `cap` may be overridden
# for a test; `keep_from` carries the first turn still sent whole across calls;
# `protect` is a list of turn indexes kept verbatim while the cap allows them
# (the turns that staged a command for the person's yes). The newest turn is
# always sent, but its observation is bounded by $coding_window_observation,
# because it is the answer the next turn reads and a single file dump must not
# dominate the call. The thread/task head is bounded by half the window, so a
# known model window keeps the whole thread and the 60,000-character fallback
# still bounds an unknown one. `full_chars` is the stream that would have been
# sent without a window, so a caller can count what a trim saved.
sub coding_model_window {
	my ($lines, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my @in = ref $lines eq 'ARRAY' ? @{$lines} : ();
	my $cap = defined $opt->{'cap'} ? $opt->{'cap'} + 0 : $coding_window_cap;
	$cap = 0 if $cap < 0;
	# The first turn the window still sends whole. The caller keeps the value
	# from one call to the next: while it does not move, the prompt is a strict
	# prefix of the next turn's prompt and a provider cache reaches all of it.
	my $keep_from = (defined $opt->{'keep_from'} && !ref $opt->{'keep_from'}
		&& "$opt->{'keep_from'}" =~ /^\d+$/) ? $opt->{'keep_from'} + 0 : 0;
	my %protect;
	foreach my $i ( ref $opt->{'protect'} eq 'ARRAY' ? @{ $opt->{'protect'} } : () ) {
		$protect{ $i + 0 } = 1 if defined $i && "$i" =~ /^\d+$/;
	}
	# A carried window already contains its elided-steps block. Left in the line
	# stream that block looks like part of the thread head, so the next pass both
	# drops it from the summary budget and re-summarises the body beside it:
	# on a small window that fills the cap and falls back to a trimmed tail,
	# rewriting the whole prefix on every follow-up run. Pull the marked block
	# out before splitting head from turns, and keep it in the summary zone.
	my $prefix_start = '===JAWNOS-ELIDED-PREFIX===';
	my $prefix_end = '===JAWNOS-END-ELIDED-PREFIX===';
	my @seq;
	my @carried_prefix;
	for (my $i = 0; $i <= $#in; $i++) {
		if ($in[$i] eq $prefix_start) {
			my $j = $i + 1;
			$j++ while $j <= $#in && $in[$j] ne $prefix_end;
			if ($j <= $#in) {
				push @carried_prefix, @in[ $i + 1 .. $j - 1 ];
				$i = $j;
				next;
			}
		}
		push @seq, $in[$i];
	}
	# Everything before the first ACTION is the thread and the task; each
	# ACTION and what follows it is one turn of this run.
	my @starts = grep { $seq[$_] =~ /^ACTION: / } 0 .. $#seq;
	# Windows written before the markers kept their summaries as unmarked lines
	# between the thread head and the first turn. Read those as the same block
	# once, so an upgrade does not replay them as thread history.
	if (!@carried_prefix && @starts) {
		my $legacy_at;
		for my $i ( 0 .. $starts[0] - 1 ) {
			if ($seq[$i] =~ /^(?:STEP \(elided\): |\(\d+ earlier steps? omitted from this window; the run record keeps them\)\z)/) {
				$legacy_at = $i;
				last;
			}
		}
		if (defined $legacy_at) {
			push @carried_prefix, splice(@seq, $legacy_at, $starts[0] - $legacy_at);
			@starts = grep { $seq[$_] =~ /^ACTION: / } 0 .. $#seq;
		}
	}
	my $first = @starts ? $starts[0] : scalar @seq;
	my @head = $first ? @seq[ 0 .. $first - 1 ] : ();
	my @groups;
	foreach my $i (0 .. $#starts) {
		my $end = $i < $#starts ? $starts[ $i + 1 ] - 1 : $#seq;
		push @groups, [ @seq[ $starts[$i] .. $end ] ];
	}
	my $n = scalar @groups;
	$keep_from = 0 if $keep_from < 0;
	$keep_from = $n if $keep_from > $n;
	# The task is the one line the window must never lose; a history long
	# enough to crowd the steps gives up its oldest turns instead. A carried
	# window puts the newest task after the steps it follows, not in the head,
	# so the newest TASK line anywhere in the stream is the one to keep.
	my $task_line = '';
	foreach my $l ( reverse @seq ) { if ($l =~ /^TASK: /) { $task_line = $l; last } }
	my @head_records = @head;
	my $head_text = join("\n", @head_records);
	my $head_room = int($cap / 2);
	if (length($head_text) > $head_room) {
		my (@kept, $len);
		$len = 0;
		foreach my $l ( reverse @head_records ) {
			$len += length($l) + 1;
			last if $len > $head_room;
			unshift @kept, $l;
		}
		@kept = ($task_line) if !@kept && length $task_line;
		@head_records = (
			'(older thread turns omitted from this window; the transcript keeps them)',
			@kept,
		);
		$head_text = join("\n", @head_records);
	}
	# The head and the elided block share half the window; the body gets the
	# rest. Counting them together is what guarantees a compaction can actually
	# get under the cap instead of filling both halves and tripping the fallback.
	my $prefix_budget = int($cap / 2);
	$prefix_budget = 12000 if $prefix_budget > 12000;
	$prefix_budget -= length($head_text);
	$prefix_budget = 0 if $prefix_budget < 0;
	my $wrapped_prefix_len = sub {
		my ($records) = @_;
		return 0 unless ref $records eq 'ARRAY' && @{$records};
		return length($prefix_start) + 1 + length(join("\n", @{$records}))
			+ 1 + length($prefix_end);
	};
	# A legacy block can predate the shared budget; keep the newest records that
	# fit once, rather than letting it push the body into the hard cap.
	if (&$wrapped_prefix_len(\@carried_prefix) > $prefix_budget && @carried_prefix) {
		my (@keep, $len);
		$len = 0;
		for my $l ( reverse @carried_prefix ) {
			last if $len + length($l) + 1 > $prefix_budget;
			unshift @keep, $l;
			$len += length($l) + 1;
		}
		@carried_prefix = @keep;
	}
	my $carried_block_len = &$wrapped_prefix_len(\@carried_prefix);
	# The one-line record of the turns before $keep_from. A protected turn (one
	# that staged a command for the person's yes) is sent whole here; the rest
	# are summaries. The block is stable while $keep_from is, which is what keeps
	# the prompt append-only between compactions. The carried block stays at the
	# front of it, unchanged, so a follow-up pass extends the previous window.
	my $prefix_for = sub {
		my ($upto) = @_;
		my $budget = $prefix_budget - $carried_block_len;
		$budget -= 160 if $upto > 0;
		$budget = 0 if $budget < 0;
		my (@out, $len, $summarised, $omitted);
		$len = 0;
		$summarised = 0;
		$omitted = 0;
		for (my $i = $upto - 1; $i >= 0; $i--) {
			my $line;
			if ($protect{$i}) {
				$line = &coding_window_turn(join("\n", @{ $groups[$i] }));
			}
			else {
				# A carried turn is one record holding ACTION, OBSERVATION and
				# NOTE on separate lines; the summary wants the action line and
				# the observation text, not a decode of the whole record.
				my $action_line = $groups[$i][0];
				$action_line =~ s/\n.*//s;
				my $observe = '';
				foreach my $l ( @{ $groups[$i] } ) {
					next unless defined $l;
					if ($l =~ /^OBSERVATION: (.*)$/s) { $observe = $1; last }
					if ($l =~ /(?:^|\n)OBSERVATION: (.*)$/s) { $observe = $1; last }
				}
				$line = &coding_window_summary($action_line, $observe);
				if ($len + length($line) + 1 > $budget) {
					$omitted++;
					next;
				}
			}
			unshift @out, $line;
			$len += length($line) + 1;
			$summarised++ unless $protect{$i};
		}
		my @footer;
		if ($omitted) {
			push @footer, "($omitted earlier step" . ($omitted == 1 ? '' : 's')
				. ' omitted from this window; the run record keeps them)';
		}
		my @records;
		if (@carried_prefix || @out || @footer) {
			push @records, $prefix_start;
			push @records, @carried_prefix;
			push @records, @out;
			push @records, @footer;
			push @records, $prefix_end;
		}
		my $text = join("\n", @records);
		return ($text, $summarised, $omitted, \@records);
	};
	my $render = sub {
		my ($from) = @_;
		my ($prefix, $summarised, $omitted, $prefix_records) = $prefix_for->($from);
		my (@body_records, $obs_trimmed);
		$obs_trimmed = 0;
		for (my $i = $from; $i < $n; $i++) {
			my $full = join("\n", @{ $groups[$i] });
			my $turn = &coding_window_turn($full);
			$obs_trimmed = 1 if length($turn) < length($full);
			push @body_records, $turn;
		}
		my @records;
		push @records, @head_records if length $head_text;
		push @records, @{$prefix_records};
		push @records, grep { defined $_ && length $_ } @body_records;
		my $text = join("\n", @records);
		return ($text, $summarised, $omitted, $obs_trimmed, \@records);
	};
	my ($text, $elided, $omitted, $obs_trimmed, $records) = $render->($keep_from);
	# Over budget: drop whole turns from the front until the window is back under
	# the low-water mark. Doing it in one batch (rather than one turn per call)
	# is what leaves a stretch of append-only calls before the next cache bust.
	# The newest turn is never dropped; if it alone overflows, the cap fallback
	# below keeps the task and its tail.
	if (length($text) > $cap && $keep_from < $n - 1) {
		my $low = int($cap * $coding_window_compact_ratio);
		$low = $cap if $low <= 0;
		my $next = $keep_from;
		for (my $i = $keep_from; $i < $n - 1; $i++) {
			my ($candidate) = $render->($i);
			$next = $i;
			last if length($candidate) <= $low;
		}
		$keep_from = $next;
		($text, $elided, $omitted, $obs_trimmed, $records) = $render->($keep_from);
	}
	my $capped = 0;
	if (length($text) > $cap) {
		# Last resort: a single step bigger than the cap, or a task line and a
		# history that together overflow. Keep the task and the newest tail.
		$capped = 1;
		my $room_left = $cap - length($task_line) - 60;
		$room_left = 0 if $room_left < 0;
		my $tail = $room_left > 0 ? substr($text, -$room_left) : '';
		$text = ($task_line ? "$task_line\n" : '') . '... [window trimmed to fit]' . "\n" . $tail;
		$text = substr($text, 0, $cap) if $cap > 0 && length($text) > $cap;
		# The tail is a byte slice, not record boundaries; carry it as plain
		# lines so the next pass reads it the old way.
		@$records = split(/\n/, $text);
	}
	return {
		text    => $text,
		lines   => $records,
		chars   => length $text,
		full_chars => length join("\n", @in),
		steps   => $n,
		keep_from => $keep_from,
		elided  => $elided,
		omitted => $omitted,
		capped  => $capped,
		trimmed => ($keep_from || $elided || $omitted || $capped || $obs_trimmed) ? 1 : 0,
	};
}

sub coding_step_view {
	my ($observation) = @_;
	my $text = defined $observation ? "$observation" : '';
	$text =~ s/\x00//g;
	if (length $text > $coding_step_view_bytes) {
		$text = substr($text, 0, $coding_step_view_bytes) . '…';
	}
	return $text;
}

sub coding_reasoning_view {
	my ($text) = @_;
	$text = defined $text ? "$text" : '';
	$text =~ s/\x00//g;
	if (length $text > $coding_reasoning_view_bytes) {
		$text = substr($text, 0, $coding_reasoning_view_bytes) . '…';
	}
	return $text;
}

# A child's tool vocabulary: the read-phase investigation and check verbs,
# plus run; write is deliberately not here: it is allowed only when the child
# was given write scope and the path is inside one of its own allowed paths
# (coding_child_write_ok). The access-gated verbs (sql, web_search, web_fetch,
# terminal, screen, webui) and the shipping verbs are the parent's alone.
sub coding_child_allowed {
	my ($action) = @_;
	$action = '' unless defined $action;
	return 1 if $action eq 'list' || $action eq 'read' || $action eq 'grep'
		|| $action eq 'git' || $action eq 'tests_for' || $action eq 'test'
		|| $action eq 'locate' || $action eq 'help' || $action eq 'semantic'
		|| $action eq 'run' || $action eq 'say' || $action eq 'done'
		|| $action eq 'agent';
	return 0;
}

# A child may run checks and read-only commands, but the buttons that ship or
# tear the house down are the parent's alone. `run` otherwise reaches every
# `perl scripts/*`, restart.pl and manager_killer.pl included.
sub coding_child_run_ok {
	my ($command) = @_;
	my $c = defined $command ? "$command" : '';
	$c =~ s/^\s+|\s+$//g;
	return 0 if $c =~ m{\bgit\s+(?:commit|push|checkout|reset|clean|branch|tag|merge|rebase)\b};
	# A path can be spelled scripts/./restart.pl or ./scripts//x.pl: judge the
	# basename of every word, so no spelling reaches a shipping script.
	for my $word (split /\s+/, $c) {
		(my $base = $word) =~ s{.*/}{};
		return 0 if $base =~ /^(?:restart|manager_killer|app_build|app_publish|git_bootstrap_update|git_peer_update|version_bump|land_enqueue|land_promote|agent_land)\.pl$/;
	}
	return 1;
}

# $max children per run (the configured cap by default), and a child at or
# below $coding_child_depth may not start one of its own. A max of 0 refuses
# every child.
sub coding_child_limit_ok {
	my ($depth, $count, $max) = @_;
	$depth = 0 unless defined $depth;
	$count = 0 unless defined $count;
	$max = &coding_child_max_setting() unless defined $max;
	return 0 if $depth > $coding_child_depth;
	return 0 if $count >= $max;
	return 1;
}

# The real path of $abs, resolving symlinks in the part that already exists. A
# path that does not exist yet is resolved through its deepest existing ancestor,
# so a guard can answer for a file the agent is about to create. Empty when the
# path cannot be resolved at all.
sub coding_real_path {
	my $abs = defined $_[0] ? "$_[0]" : '';
	return '' unless length $abs;
	my @rest;
	my $p = $abs;
	$p =~ s{/+$}{} unless $p eq '/';
	while (1) {
		my $real = Cwd::abs_path($p);
		if (defined $real && length $real) {
			return @rest ? "$real/" . join('/', @rest) : $real;
		}
		last if $p eq '/' || $p eq '.';
		my ($base) = $p =~ m{([^/]+)$};
		last unless defined $base && length $base;
		unshift @rest, $base;
		$p =~ s{/[^/]+$}{};
		$p = '/' unless length $p;
	}
	return '';
}

# The same normalisation the repo guard uses (drop a leading ./ or /, and a
# trailing /), kept in one place so a path is compared one way everywhere. A
# scope written as ./ or / means the repo root, not nothing.
sub coding_child_norm_path {
	my $in = defined $_[0] ? "$_[0]" : '';
	my $p = $in;
	$p =~ s{^\./+}{};
	$p =~ s{^/+}{};
	$p =~ s{/+$}{};
	return '.' if !length $p && length $in;
	return $p;
}

# Is $path a write the child may make? Both sides are normalised the way
# Manager::coding_rel does it (drop a leading ./ or /), then the path must sit
# under one of the allowed paths and must not be one of the things no subagent
# may touch, even when its scope nominally covers them.
sub coding_child_write_ok {
	my ($path, $paths) = @_;
	return 0 unless ref $paths eq 'ARRAY' && scalar @{$paths};
	my $rel = &coding_child_norm_path($path);
	return 0 unless length $rel;
	return 0 if $rel =~ m{(^|/)\.\.(/|$)};
	return 0 if $rel =~ m{[\x00-\x1f"`\\]};
	my @deny = qw(.git .secrets .president voices VERSION database releases desktop/mkosi config.json);
	foreach my $d (@deny) {
		return 0 if $rel eq $d || index($rel, "$d/") == 0;
	}
	# the one file in the scratch folder that must never be overwritten
	return 0 if $rel eq '.shots/ticket.txt';
	# The name is not the file: a symlink inside the repo can point anywhere.
	# Judge the file it really names, and refuse it when that is out of the repo.
	my $repo = &subs::coding_repo();
	my $repo_real = (defined $repo && length $repo) ? &coding_real_path($repo) : '';
	my $full_real = $repo_real ? &coding_real_path("$repo/$rel") : '';
	if ($repo_real && length $full_real) {
		return 0 unless $full_real eq $repo_real || index($full_real, "$repo_real/") == 0;
	}
	foreach my $allowed (@{$paths}) {
		my $dir = &coding_child_norm_path($allowed);
		next unless length $dir;
		next if $dir =~ m{(^|/)\.\.(/|$)};
		return 1 if $dir eq '.';
		next unless $rel eq $dir || index($rel, "$dir/") == 0;
		# the string says yes; the folder it really names must say yes too
		next unless $repo_real && length $full_real;
		my $dir_real = &coding_real_path("$repo/$dir");
		next unless length $dir_real;
		return 1 if $full_real eq $dir_real || index($full_real, "$dir_real/") == 0;
		return 0;
	}
	return 0;
}

# A child's last word is sometimes the action object itself (the model quotes
# the JSON back), and a display that shows {"action":"done",...} under the
# parent's step is noise. Peel up to two layers of an action-shaped object and
# return its text; prose is returned unchanged.
sub coding_unwrap_final {
	my ($text) = @_;
	my $out = defined $text ? "$text" : '';
	for (1 .. 2) {
		my $obj = eval { decode_json($out) };
		last unless ref $obj eq 'HASH' && defined $obj->{'text'} && length $obj->{'text'};
		$out = "$obj->{'text'}";
	}
	$out =~ s/^\s+|\s+$//g;
	return $out;
}

# A subagent's thread name, shown in its card header: the task trimmed to one
# line, or the numbered fallback when a task is blank.
sub coding_child_name {
	my ($task, $slot) = @_;
	my $name = defined $task ? "$task" : '';
	$name =~ s/\s+/ /g;
	$name =~ s/^\s+|\s+$//g;
	$name = substr($name, 0, 80) . '…' if length($name) > 80;
	return length($name) ? $name : ('subagent ' . ((defined $slot && "$slot" =~ /^\d+$/) ? $slot + 1 : 1));
}

# Ask one child of a batch to stop: the flag is its own setting so a sibling's
# snapshot save cannot lose it, and the child's own loop (and the parent's fork
# loop) checks it between steps.
sub coding_child_cancel {
	my ($run, $slot) = @_;
	return 0 unless defined $run && "$run" =~ /^[0-9]+$/;
	return 0 unless defined $slot && "$slot" =~ /^[0-9]+$/;
	&subs::setting_setter({
		app     => '__president',
		setting => 'coding_child_cancel_' . $run . '_' . $slot,
		value   => &subs::rightNow(),
	});
	return 1;
}

sub coding_child_cancel_requested {
	my ($run, $slot) = @_;
	return 0 unless defined $run && "$run" =~ /^[0-9]+$/;
	return 0 unless defined $slot && "$slot" =~ /^[0-9]+$/;
	my $v = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_child_cancel_' . $run . '_' . $slot }) };
	return (defined $v && "$v" =~ /^[0-9]+$/ && $v > 0) ? 1 : 0;
}

# A slot number is reused by the next batch or the next single child in the
# same run; clear the old Stop before a new child takes the slot.
sub coding_child_cancel_clear {
	my ($run, $slot) = @_;
	return 0 unless defined $run && "$run" =~ /^[0-9]+$/;
	return 0 unless defined $slot && "$slot" =~ /^[0-9]+$/;
	eval { &subs::setting_deleter({ app => '__president', setting => 'coding_child_cancel_' . $run . '_' . $slot }) };
	return 1;
}

# Run one child loop for an `agent` action. It is handed no parent transcript
# and no sink, so its tokens and its view stay small; it can only answer with
# the checked toolset, and write only inside the paths it was given. A failure
# is recorded on the child, never thrown at the parent.
sub coding_run_subagent {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $child_t0 = Time::HiRes::time();
	my $action = ref $opt->{'action'} eq 'HASH' ? $opt->{'action'} : {};
	my $task = $action->{'task'} // '';
	$task = "$task";
	my $scope = lc($action->{'scope'} // 'read');
	$scope = 'read' unless $scope eq 'write';
	my @paths = ref $action->{'paths'} eq 'ARRAY' ? @{$action->{'paths'}} : ();
	my $record = {
		task    => $task,
		name    => &coding_child_name($task, ($opt->{'slot'} // 0)),
		model   => ($opt->{'model'} // ''),
		scope   => $scope,
		paths   => [ @paths ],
		steps   => [],
		started => &subs::rightNow(),
	};
	my $depth = $opt->{'depth'} // 0;
	my $tree_left = defined $opt->{'tree_left'} ? $opt->{'tree_left'} + 0 : $coding_child_tree_max;
	my $child_slot = ($opt->{'slot'} // 0);
	my $child_run = $opt->{'run'};
	&coding_child_cancel_clear($child_run, $child_slot) if defined $child_run && $depth == 0;
	my $count = $opt->{'count'} // 0;
	my $max = $opt->{'max'};
	$max = &coding_child_max_setting() unless defined $max;
	unless (&coding_child_limit_ok($depth, $count, $max)) {
		$record->{'error'} = $depth > $coding_child_depth
			? 'a subagent at the deepest level (' . $coding_child_depth . ') may not start another subagent'
			: "this run has already used its $max subagents";
		$record->{'ms'} = int((Time::HiRes::time() - $child_t0) * 1000);
		return $record;
	}
	if ($scope eq 'write') {
		my @given = grep { defined $_ && length "$_" } @paths;
		unless (@given) {
			$record->{'error'} = 'write scope needs a non-empty paths list';
			$record->{'ms'} = int((Time::HiRes::time() - $child_t0) * 1000);
			return $record;
		}
	}
	my %touched;
	# The child's generation time comes back with its record, so the parent's
	# tok/s counts the subagent calls that spent the run's tokens too (a forked
	# child cannot write the parent's snapshot).
	my $model_ms = 0;
	my $child_last_warm = Time::HiRes::time();
	my $child_turns = &coding_child_turns_setting();
	# The parent run's wall-clock deadline, when it has one, is the child's too:
	# a subagent cannot outlive the run that started it.
	my $child_wall_deadline = (defined $opt->{'wall_deadline'} && !ref $opt->{'wall_deadline'}
		&& "$opt->{'wall_deadline'}" =~ /^\d+(?:\.\d+)?$/ && $opt->{'wall_deadline'} > 0) ? $opt->{'wall_deadline'} + 0 : 0;
	my $child_wall_budget = (defined $opt->{'wall_budget'} && !ref $opt->{'wall_budget'}
		&& "$opt->{'wall_budget'}" =~ /^\d+$/ && $opt->{'wall_budget'} > 0) ? $opt->{'wall_budget'} + 0 : 0;
	my $child_wall_extra = 0;
	my $child_agent_line = (defined $opt->{'agent_line'} && !ref $opt->{'agent_line'} && length $opt->{'agent_line'})
		? "$opt->{'agent_line'}" : '';
	my $child_wall_left = sub {
		return $child_wall_deadline > 0 ? $child_wall_deadline + $child_wall_extra - time() : -1;
	};
	eval {
		my $timed_model = sub {
			my $t0 = Time::HiRes::time();
			my ($p, $e) = &subs::ai_chat_parts_with_fallback(@_);
			$child_last_warm = Time::HiRes::time();
			$model_ms += int((Time::HiRes::time() - $t0) * 1000);
			return ($p, $e);
		};
		my $child_tail = "\n\nYou are a subagent. Do only the task below. Do not bump, commit, push or restart." . ($depth < $coding_child_depth ? '' : ' Do not ask for another agent: you are at the deepest level (' . $coding_child_depth . ').') . ' Read what you need. When done, reply with done and a short summary.'
			# The prompt above is the parent's: its tool list and finishing
			# routine promise verbs a child may not send, and a refusal burns
			# one of its few turns. State the child's real vocabulary here,
			# overriding the list, so nothing it sends is refused for scope.
			. " Your verbs, overriding the list and rules above: list, read, cat, grep, git, tests_for, test, locate, help, semantic, run, say and done"
			. ($depth < $coding_child_depth ? ', plus agent for a nested subagent (you are level ' . ($depth + 1) . '; up to ' . $coding_child_depth . ' levels)' : '')
			. ($scope eq 'write'
				? ', plus patch and write only inside ALLOWED PATHS (every hunk path too)'
				: '')
			. ". Batch the read-only ones (list, read, grep, git, tests_for, test, locate, help, semantic) up to 6 as one actions object, when several independent reads are needed. Every other verb above (sql, web_search, web_fetch, terminal, screen, webui, bump, commit, push, restart, learn, and patch/write in read scope) will be refused, and the bump/commit/land finishing routine is the parent's, not yours.";
		# A child gets the same stable head as the run: the full protocols on every
		# call, so its prompt is append-only and the provider cache holds it.
		# The child shares the run's phase so a read-only task's subagents do
		# not build (and pay for) the write-phase tool list and rules. When the
		# parent passes its exact system prompt, the child uses it byte for byte
		# (the child tail moves to the first user message below): the whole head
		# is then a cache hit against the parent's last call, not just the base
		# before the parent's own subagent note.
		my $system_full = (defined $opt->{'system'} && !ref $opt->{'system'} && length $opt->{'system'})
			? $opt->{'system'}
			: &Manager::coding_system_prompt($opt->{'conversation'}, { phase => $opt->{'phase'} });
		my $prompt = 'PARENT TASK: ' . ($opt->{'parent_task'} // '') . "\n"
			. 'SUBAGENT TASK: ' . $task . "\n"
			. 'SCOPE: ' . $scope . "\n"
			. 'ALLOWED PATHS: ' . (@paths ? join(', ', map { "$_" } @paths) : '(any in the repo; read only)')
			. $child_tail;
		my @lines = ($prompt);
		my ($child_keep_system, $child_keep_history, $child_keep_thinking) = ($system_full, '', '');
		# The provider's own ping interval (0 disables pings for this provider).
		my $child_ping_seconds = eval { &subs::ai_model_ping_seconds($opt->{'model'}) };
		$child_ping_seconds = $coding_ping_seconds
			unless defined $child_ping_seconds && $child_ping_seconds =~ /^\d+$/;
		my $child_ping = sub {
			my ($why, $force) = @_;
			$why = defined $why && !ref $why ? "$why" : '';
			return 0 if $child_ping_seconds <= 0;
			return 0 unless length $child_keep_history || length $child_keep_system;
			my $now = Time::HiRes::time();
			return 0 if !$force && !&coding_ping_due($child_last_warm, $now, $child_ping_seconds);
			$child_last_warm = $now;
			return &coding_model_ping($opt->{'model'}, $child_keep_system, $child_keep_history,
				$child_keep_thinking, { run => $opt->{'run'}, why => $why, privacy_scope => $opt->{'privacy_scope'} });
		};
		my $turns = 0;
		# The child's own cycle count and lifetime turn cap across progress resets,
		# the same shape as the run loop (MCP survey parity).
		my $child_cycle_turns = 0;
		my $child_turn_lifetime = $child_turns * $subs::coding_budget_lifetime_mult;
		my $child_parse_fail_streak = 0;
		my $child_force_no_thinking = 0;
		my $last_act;
		my %child_think_state;
		# A write-scope child has the same survey guardrail as a write run: a
		# streak of read-only turns past the hard limit is refused until it writes.
		# A read-scope child is an investigation (research): told its count, never
		# refused a read.
		my ($child_survey_soft, $child_survey_hard) = &coding_survey_limits($opt->{'conversation'});
		my $child_read_streak = 0;
		# A child's window is sized the same way: the role's context, less its
		# own system prompt and the output budget. Its stream is short (the
		# child turn budget above), so this mostly matters on a small local window.
		my $window_cap = &coding_window_cap_for($opt->{'model'}, length $system_full, $opt->{'thinking'});
		my $window_keep_from = 0;
		my ($batch_bounced, $batch_seen) = (0, 0);
		my $parent = $opt->{'parent_pid'} || 0;
		my $child_last_thinking;
		while ($turns++ < $child_turn_lifetime) {
			$child_cycle_turns++;
			# A child outlives nothing: if the process that started it is gone,
			# it must not keep writing to the tree for a run nobody is watching.
			die "the parent process is gone\n" if $parent && !kill(0, $parent);
			if ($child_wall_deadline > 0 && time() >= $child_wall_deadline + $child_wall_extra) {
				$record->{'error'} = 'the run wall-clock budget is spent';
				last;
			}
			if (&coding_child_cancel_requested($child_run, $child_slot)) {
				$record->{'error'} = 'stopped at your request';
				$record->{'final'} = 'Stopped at your request.';
				$record->{'stopped'} = 1;
				last;
			}
			my $empty_retry = 0;
			my $parse_retry = 0;
			my $system = $system_full;
			my $window_now = sub {
				my $w = &coding_model_window(\@lines, { cap => $window_cap, keep_from => $window_keep_from });
				$window_keep_from = $w->{'keep_from'} if defined $w->{'keep_from'};
				return $w;
			};
			my $child_thinking = &coding_thinking_for_turn($opt->{'thinking'}, $last_act, 0, 1, \%child_think_state);
			$child_thinking = '' if $child_force_no_thinking;
			my $child_cache_note = $turns == 1 ? 'subagent first call'
				: (defined $child_last_thinking && $child_thinking ne $child_last_thinking
					? 'subagent thinking slot change' : 'subagent next turn');
			$child_last_thinking = $child_thinking;
			my $child_call_win = $window_now->();
			$child_keep_system = $system;
			$child_keep_history = $child_call_win->{'text'};
			$child_keep_thinking = $child_thinking;
			my $child_survey_note = $scope eq 'write'
				? &coding_survey_note($child_read_streak, $child_survey_soft, $child_survey_hard) : '';
			my $child_survey_prefix = length $child_survey_note ? $child_survey_note . "\n\n" : '';
			my ($parts, $err) = $timed_model->(
				$opt->{'model'}, $opt->{'fallback'},
				[ { role => 'system', content => $system },
				  { role => 'user', content => $child_call_win->{'text'} },
				  { role => 'user', content => $child_survey_prefix . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, cat, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($child_cycle_turns, $child_turns, $turns, $child_turn_lifetime) . "\n" . &coding_wall_note($child_wall_left->(), $child_wall_budget) . "\n" . &coding_time_line() . (length $child_agent_line ? "\n" . $child_agent_line : '') } ],
				$child_thinking, 'coding_assistant', &subs::coding_wall_model_opt({ run => $opt->{'run'}, json => 1, cache_note => $child_cache_note, privacy_scope => $opt->{'privacy_scope'} }, $child_wall_deadline)
			);
			my $text = &subs::ai_parts_text($parts, 'text');
			my $reasoning = &subs::ai_parts_text($parts, 'reasoning');
			my $first_reasoning = $reasoning;
			if (($err || !defined $text || !length $text) && !$empty_retry) {
				$empty_retry = 1;
				push @lines, 'INSTRUCTION: The previous reply contained no JSON action. Reply with the single next JSON action object now, and nothing else.';
				my $retry_win = $window_now->();
				$child_keep_system = $system;
				$child_keep_history = $retry_win->{'text'};
				$child_keep_thinking = '';
				($parts, $err) = $timed_model->(
					$opt->{'model'}, $opt->{'fallback'},
					[ { role => 'system', content => $system },
					  { role => 'user', content => $retry_win->{'text'} },
					  { role => 'user', content => $child_survey_prefix . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, cat, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($child_cycle_turns, $child_turns, $turns, $child_turn_lifetime) . "\n" . &coding_wall_note($child_wall_left->(), $child_wall_budget) . "\n" . &coding_time_line() . (length $child_agent_line ? "\n" . $child_agent_line : '') } ],
					'', 'coding_assistant', &subs::coding_wall_model_opt({ run => $opt->{'run'}, json => 1, num_predict => 16384, cache_note => 'subagent retry (thinking off, raised output)', privacy_scope => $opt->{'privacy_scope'} }, $child_wall_deadline)
				);
				$text = &subs::ai_parts_text($parts, 'text');
				$reasoning = &subs::ai_parts_text($parts, 'reasoning');
				$reasoning = $first_reasoning if !length $reasoning;
			}
			if ($err || !defined $text || !length $text) {
				die(($err || 'the model returned nothing') . "\n");
			}
			# The parent's live tree sees each turn as it lands. Both callbacks are
			# wrapped: a broken writer must never fail the child's own work.
			if (ref $opt->{'on_delta'} eq 'CODE') {
				eval { $opt->{'on_delta'}->('reasoning', $reasoning) } if length $reasoning;
				eval { $opt->{'on_delta'}->('text', $text) } if length $text;
			}
			my $act = &coding_parse_action($text);
			# A cut-off action is not the child's answer. Retry once without thinking
			# and with the raised 16384-token budget, so the fragment is never
			# recorded as the final word nor cut off at the same ceiling again.
			if (!$act && !$parse_retry && &coding_looks_like_action($text)) {
				$parse_retry = 1;
				push @lines, 'INSTRUCTION: Your previous reply was not one complete JSON action object. Do not use XML or tool-call tags. Reply with exactly one complete action object (a batch of read-only actions counts as one), on one line, and nothing else.';
				my $retry_win = $window_now->();
				$child_keep_system = $system;
				$child_keep_history = $retry_win->{'text'};
				$child_keep_thinking = '';
				($parts, $err) = $timed_model->(
					$opt->{'model'}, $opt->{'fallback'},
					[ { role => 'system', content => $system },
					  { role => 'user', content => $retry_win->{'text'} },
					  { role => 'user', content => $child_survey_prefix . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, cat, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($child_cycle_turns, $child_turns, $turns, $child_turn_lifetime) . "\n" . &coding_wall_note($child_wall_left->(), $child_wall_budget) . "\n" . &coding_time_line() . (length $child_agent_line ? "\n" . $child_agent_line : '') } ],
					'', 'coding_assistant', &subs::coding_wall_model_opt({ run => $opt->{'run'}, json => 1, num_predict => 16384, cache_note => 'subagent retry (thinking off, raised output)', privacy_scope => $opt->{'privacy_scope'} }, $child_wall_deadline)
				);
				$text = &subs::ai_parts_text($parts, 'text');
				$reasoning = &subs::ai_parts_text($parts, 'reasoning');
				$reasoning = $first_reasoning if !length $reasoning;
				$act = &coding_parse_action($text) unless $err || !defined $text || !length $text;
			}
			unless ($act) {
				# Invalid JSON does not stop the child's thread: its own reply goes
				# into the history, it is told what went wrong, and it gets another
				# turn to land one action object. On the last turn the record
				# itself fails, so the parent sees a failed child, not an exception.
				if (&coding_looks_like_action($text)) {
					push @lines, 'ACTION: ' . $text;
					push @lines, 'OBSERVATION: Your reply was not valid JSON, so no action ran (' . ($err || 'the reply was not one complete action object') . '). Reply with exactly one complete action object (a batch of read-only actions counts as one), on one line, and nothing else.';
					$child_parse_fail_streak++;
					$child_force_no_thinking = 1 if $child_parse_fail_streak >= 2;
					if ($turns < $child_turns) {
						eval { $opt->{'on_delta'}->('text', '') } if ref $opt->{'on_delta'} eq 'CODE';
						next;
					}
					$record->{'error'} = ($err || 'the model returned an incomplete JSON action');
					$record->{'final'} = '';
					last;
				}
				$record->{'final'} = &coding_unwrap_final($text);
				last;
			}
			$child_parse_fail_streak = 0;
			$child_force_no_thinking = 0;
			my $verb = $act->{'action'} // '';
			# say and done are the child's answer, not another tool step; that
			# keeps its record to the work it actually did.
			if ($verb eq 'done' || $verb eq 'say') {
				$record->{'final'} = &coding_unwrap_final($act->{'text'} // '');
				last;
			}
			my $obs;
			my $child_action_t0 = Time::HiRes::time();
			my @batch_steps;
			my $child_survey_refused = '';
			if ($scope eq 'write' && $child_read_streak >= $child_survey_hard
				&& &coding_action_read_only($act)) {
				$child_survey_refused = "refused: the survey budget is spent ($child_read_streak turns without a write). Read-only actions are closed for this task; write or patch with what you have, or reply done and say what is still missing.";
			}
			# A spent cycle refuses looks in a write child too; a progress write
			# resets the cycle (below), a final answer and test/land still run.
			my $child_budget_refused = '';
			if ($scope eq 'write' && $child_cycle_turns > $child_turns
				&& !&subs::coding_action_cycle_ok($act)) {
				$child_budget_refused = &subs::coding_cycle_refusal($child_cycle_turns, $child_turns, $child_wall_left->(), $child_wall_budget);
			}
			my $bounce = (length $child_survey_refused || length $child_budget_refused) ? '' : &coding_batch_bounce($act, 1, $batch_bounced, $batch_seen);
			if (length $child_budget_refused) {
				$obs = $child_budget_refused;
			}
			elsif (length $child_survey_refused) {
				$obs = $child_survey_refused;
			}
			elsif (length $bounce) {
				$batch_bounced = 1;
				$obs = $bounce;
			}
			elsif (defined $act->{'actions'}) {
				# A child's batch is the list/read pair it may already use: its
				# its turns go further when three files arrive in one answer.
				my ($batch_list, $batch_err) = &coding_batch_validate($act, 1);
				if (defined $batch_err) {
					$obs = 'refused: ' . $batch_err;
				}
				else {
					my @items;
					foreach my $batch_idx (0 .. $#{$batch_list}) {
						my $sub = $batch_list->[$batch_idx];
						my $sobs = &Manager::coding_execute(undef, $sub, \%touched, { ping => $child_ping, run => $opt->{'run'}, privacy_scope => $opt->{'privacy_scope'}, wall_deadline => ($child_wall_deadline > 0 ? $child_wall_deadline + $child_wall_extra : 0) });
						push @items, { action => $sub, obs => (defined $sobs ? $sobs : '') };
						# Labelled like the combined answer the model sees, so the
						# stored step itself shows it rode in a batch - unlabelled,
						# batch items persisted as ordinary single steps and the
						# batching read as not taken.
						push @batch_steps, { action => $sub, observation => '[' . ($batch_idx + 1) . '/' . scalar(@{$batch_list}) . '] ' . &coding_batch_label($sub) . "\n" . &coding_step_view($sobs) };
					}
					$obs = &coding_batch_combine(\@items);
					$batch_seen = 1 if @{$batch_list} >= 2;
				}
			}
			elsif ($verb eq 'agent') {
				$obs = &coding_child_agent($act, $opt, $depth, $tree_left, \%touched, \$model_ms);
			}
			elsif (($verb eq 'write' || $verb eq 'patch') && $scope eq 'write') {
				# Every path the patch will write, not just the top-level one:
				# a multi-hunk patch may name a path per hunk, and checking
				# only the top path let a hunk land outside the child's scope.
				my @check_paths = ($act->{'path'});
				if (ref $act->{'patches'} eq 'ARRAY') {
					push @check_paths, map {
						(ref $_ eq 'HASH' && defined $_->{'path'}) ? $_->{'path'} : $act->{'path'}
					} @{ $act->{'patches'} };
				}
				my $write_ok = 1;
				foreach my $p (@check_paths) {
					$write_ok = 0 unless &coding_child_write_ok($p, \@paths);
				}
				$obs = $write_ok
					? &Manager::coding_execute(undef, $act, \%touched, { ping => $child_ping, run => $opt->{'run'}, privacy_scope => $opt->{'privacy_scope'}, wall_deadline => ($child_wall_deadline > 0 ? $child_wall_deadline + $child_wall_extra : 0) })
					: 'refused: that path is not one of this subagent\'s allowed paths';
			}
			elsif ($verb eq 'write' || $verb eq 'patch') {
				$obs = 'refused: this subagent is read-only; it may not write or patch';
			}
			elsif ($verb eq 'cat') {
				my $cmode = (defined $act->{'mode'} && !ref $act->{'mode'}) ? lc "$act->{'mode'}" : 'read';
				if ($cmode eq 'read') {
					$obs = &Manager::coding_execute(undef, $act, \%touched, { ping => $child_ping, run => $opt->{'run'}, privacy_scope => $opt->{'privacy_scope'}, wall_deadline => $child_wall_deadline });
				}
				elsif ($scope eq 'write' && &coding_child_write_ok($act->{'path'}, \@paths)) {
					$obs = &Manager::coding_execute(undef, $act, \%touched, { ping => $child_ping, run => $opt->{'run'}, privacy_scope => $opt->{'privacy_scope'}, wall_deadline => $child_wall_deadline });
				}
				elsif ($scope ne 'write') {
					$obs = 'refused: this subagent is read-only; it may cat in read mode but not write or append';
				}
				else {
					$obs = 'refused: that path is not one of this subagent\'s allowed paths';
				}
			}
			elsif (&coding_child_allowed($verb)) {
				if ($verb eq 'run' && !&coding_child_run_ok($act->{'command'})) {
					$obs = 'refused: a subagent may not ship or restart the tree';
				}
				else { $obs = &Manager::coding_execute(undef, $act, \%touched, { ping => $child_ping, run => $opt->{'run'}, privacy_scope => $opt->{'privacy_scope'}, wall_deadline => ($child_wall_deadline > 0 ? $child_wall_deadline + $child_wall_extra : 0) }); }
			}
			else {
				$obs = 'refused: a subagent may not ' . ($verb || 'do that')
					. '; it may list, read, cat (read mode), grep, git, tests_for, test, locate, help, semantic, run, agent, say and done'
					. ($scope eq 'write' ? ', and write, patch or cat write/append inside its allowed paths' : '');
			}
			if (@batch_steps) {
				my $first = 1;
				foreach my $step (@batch_steps) {
					$step->{'reasoning'} = &coding_reasoning_view($reasoning) if $first && length $reasoning;
					$first = 0;
					push @{$record->{'steps'}}, $step;
					if (ref $opt->{'on_step'} eq 'CODE') { eval { $opt->{'on_step'}->($step) } }
				}
			}
			else {
				my $step = { action => $act, observation => &coding_step_view($obs) };
				$step->{'reasoning'} = &coding_reasoning_view($reasoning) if length $reasoning;
				push @{$record->{'steps'}}, $step;
				if (ref $opt->{'on_step'} eq 'CODE') { eval { $opt->{'on_step'}->($step) } }
			}
			push @lines, 'ACTION: ' . encode_json($act);
			push @lines, 'OBSERVATION: ' . (defined $obs ? $obs : '');
			my $child_digest = &coding_reasoning_digest($reasoning);
			push @lines, 'NOTE: ' . $child_digest if length $child_digest;
			$child_read_streak = &coding_survey_streak($child_read_streak, $act, (length $child_survey_refused || length $child_budget_refused) ? 1 : 0, $obs)
				if $scope eq 'write';
			# A progress write in a write child resets its cycle turns, the same
			# rule the parent run and the MCP thread follow.
			if ($scope eq 'write' && !length $child_budget_refused && !length $child_survey_refused
				&& (defined $obs ? $obs : '') !~ /^refused:/ && &subs::coding_action_progress($act, $obs)) {
				$child_cycle_turns = 0;
			}
			# A test run or a landing is exempt from the child's turn and
			# wall-clock budget: free its turn and add the time it took back.
			if (!ref $act->{'actions'} && ($verb eq 'test' || $verb eq 'land')
				&& (defined $obs ? $obs : '') !~ /^refused:/) {
				$child_wall_extra += (Time::HiRes::time() - $child_action_t0);
				$turns-- if $turns > 0;
				$child_cycle_turns-- if $child_cycle_turns > 0;
			}
			$last_act = $act;
		}
		1;
	};
	if ($@) {
		my $err = $@;
		$err =~ s/\s+$//;
		$record->{'error'} = $err;
	}
	$record->{'model_ms'} = $model_ms;
	# What the child wrote is the parent's business too: the commit that follows
	# stages this set, and a write made by a subagent used to vanish from it.
	$record->{'touched'} = [ sort keys %touched ];
	unless (defined $record->{'final'} && length $record->{'final'}) {
		my $last = @{$record->{'steps'}} ? $record->{'steps'}[-1]{'observation'} : '';
		$record->{'final'} = length $last ? $last : 'stopped after ' . scalar(@{$record->{'steps'}}) . ' steps';
	}
	$record->{'ms'} = int((Time::HiRes::time() - $child_t0) * 1000);
	return $record;
}

# The tasks one `agent` action asks for, in order. A single `task` is the same
# thing as a `tasks` list of one, so the model may use whichever reads better.
sub coding_action_tasks {
	my ($action) = @_;
	$action = {} unless ref $action eq 'HASH';
	my @tasks;
	if (ref $action->{'tasks'} eq 'ARRAY') {
		foreach my $t ( @{$action->{'tasks'}} ) {
			next unless ref $t eq 'HASH';
			push @tasks, $t;
		}
		return @tasks if @tasks;
	}
	if (defined $action->{'task'} && length "$action->{'task'}") {
		push @tasks, {
			task  => $action->{'task'},
			scope => $action->{'scope'},
			paths => $action->{'paths'},
		};
	}
	return @tasks;
}

# A child may nest one subagent while it is below $coding_child_depth, and
# never beyond it. Returns the refusal reason, or '' when the nested task may
# run: a read-scope parent may not start a write-scope child, and a write-scope
# child's paths must sit inside the parent's allowed paths (a nested child never
# widens its parent's write scope).
sub coding_child_spawn_ok {
	my ($depth, $parent_scope, $parent_paths, $task) = @_;
	$depth = defined $depth && "$depth" =~ /^\d+$/ ? $depth + 0 : 0;
	$parent_scope = lc(defined $parent_scope ? "$parent_scope" : 'read');
	$parent_scope = 'read' unless $parent_scope eq 'write';
	$parent_paths = [] unless ref $parent_paths eq 'ARRAY';
	$task = {} unless ref $task eq 'HASH';
	return 'a subagent at the deepest level (' . $coding_child_depth . ') may not start another subagent'
		if $depth >= $coding_child_depth;
	my $scope = lc($task->{'scope'} // 'read');
	$scope = 'read' unless $scope eq 'write';
	if ($scope eq 'write') {
		return 'a read-scope subagent may not start a write-scope subagent' unless $parent_scope eq 'write';
		my @paths = ref $task->{'paths'} eq 'ARRAY' ? grep { defined $_ && length "$_" } @{ $task->{'paths'} } : ();
		return 'a nested write-scope subagent needs its own paths list' unless @paths;
		my $parent_rooted = grep { &coding_child_norm_path($_) eq '.' } @{$parent_paths};
		return '' if $parent_rooted;
		foreach my $p (@paths) {
			my $np = &coding_child_norm_path($p);
			my $inside = 0;
			foreach my $a (@{$parent_paths}) {
				my $na = &coding_child_norm_path($a);
				next unless length $na && length $np;
				$inside = 1 if $np eq $na || index($np, "$na/") == 0;
			}
			return "nested write path $p is outside this subagent's allowed paths" unless $inside;
		}
	}
	return '';
}

# A child (depth 0 is the run's own agent) may start another child while it is
# below $coding_child_depth; the tree's remaining spawns ($tree_left) are shared
# by every nested child so a loop cannot multiply model spend without bound.
sub coding_child_agent {
	my ($act, $opt, $depth, $tree_left, $touched, $model_ms) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	$depth = defined $depth ? $depth + 0 : 0;
	$tree_left = defined $tree_left ? $tree_left + 0 : $coding_child_tree_max;
	my $parent_scope = lc($opt->{'action'} && ref $opt->{'action'} eq 'HASH' ? ($opt->{'action'}{'scope'} // 'read') : 'read');
	my $parent_paths = $opt->{'action'} && ref $opt->{'action'} eq 'HASH' && ref $opt->{'action'}{'paths'} eq 'ARRAY'
		? $opt->{'action'}{'paths'} : [];
	my @asked = &coding_action_tasks($act);
	return 'no task to run' unless @asked;
	my @tasks;
	my @refusals;
	foreach my $t (@asked) {
		my $why = &coding_child_spawn_ok($depth, $parent_scope, $parent_paths, $t);
		if (length $why) { push @refusals, 'refused: ' . (defined $t->{'task'} && length "$t->{'task'}" ? substr("$t->{'task'}", 0, 60) . ': ' : '') . $why; next; }
		push @tasks, $t;
	}
	return join("\n", @refusals) unless @tasks;
	return "refused: the nested subagent budget is spent" if $tree_left <= 0;
	my $extra = 0;
	if (scalar @tasks > $tree_left) {
		$extra = scalar(@tasks) - $tree_left;
		@tasks = @tasks[ 0 .. ($tree_left - 1) ];
	}
	my $clash = &coding_child_batch_clash(\@tasks);
	return $clash if length $clash;
	my $left = $tree_left - scalar(@tasks);
	my $share = $left > 0 ? int($left / scalar(@tasks)) : 0;
	my $child_opt = {
		model        => $opt->{'model'},
		fallback     => $opt->{'fallback'},
		thinking     => $opt->{'thinking'},
		parent_task  => ($opt->{'action'} && ref $opt->{'action'} eq 'HASH' ? ($opt->{'action'}{'task'} // '') : ''),
		depth        => $depth + 1,
		tree_left    => $share,
		count        => 0,
		run          => $opt->{'run'},
		privacy_scope => $opt->{'privacy_scope'},
		wall_deadline => $opt->{'wall_deadline'},
		wall_budget  => $opt->{'wall_budget'},
		conversation => $opt->{'conversation'},
		phase        => $opt->{'phase'},
		system       => $opt->{'system'},
		parent_pid   => $opt->{'parent_pid'},
	};
	my $batch = &coding_run_subagents(\@tasks, $child_opt);
	foreach my $r (@{ $batch->{'records'} }) {
		if (ref $touched eq 'HASH') {
			foreach my $f ( ref $r->{'touched'} eq 'ARRAY' ? @{ $r->{'touched'} } : () ) { $touched->{$f} = 1; }
		}
		if (ref $model_ms eq 'SCALAR') { $$model_ms += ($r->{'model_ms'} // 0); }
	}
	my @lines = map { &coding_child_line($_) } @{ $batch->{'records'} };
	push @lines, "$extra more tasks were not attempted (nested subagent budget spent)" if $extra;
	push @lines, @refusals if @refusals;
	return join("\n", @lines);
}

# The record a task that never ran still gets, so the parent has one answer per
# task and the person can see which one was refused and why.
sub coding_child_refused {
	my ($action, $why) = @_;
	$action = {} unless ref $action eq 'HASH';
	my $scope = lc($action->{'scope'} // 'read');
	$scope = 'read' unless $scope eq 'write';
	return {
		task    => ($action->{'task'} // ''),
		scope   => $scope,
		paths   => (ref $action->{'paths'} eq 'ARRAY' ? [ @{$action->{'paths'}} ] : []),
		steps   => [],
		touched => [],
		error   => (defined $why && length $why ? "$why" : 'the subagent could not run'),
	};
}

# Two write-scope subagents running at the same time must not share a path: the
# second write would replace the first and neither would say so. Read-only
# children may overlap freely. Returns the reason a batch is refused, or ''.
sub coding_child_batch_clash {
	my ($tasks) = @_;
	$tasks = [] unless ref $tasks eq 'ARRAY';
	return '' if scalar @{$tasks} < 2;
	my @writes;
	foreach my $i ( 0 .. $#{$tasks} ) {
		my $t = $tasks->[$i];
		next unless ref $t eq 'HASH' && lc($t->{'scope'} // 'read') eq 'write';
		next unless ref $t->{'paths'} eq 'ARRAY';
		push @writes, [ $i + 1, $t ];
	}
	my $repo = &subs::coding_repo();
	my $repo_ok = defined $repo && length $repo ? 1 : 0;
	for my $a ( 0 .. $#writes ) {
		for my $b ( $a + 1 .. $#writes ) {
			my ($na, $ta) = @{ $writes[$a] };
			my ($nb, $tb) = @{ $writes[$b] };
			foreach my $x ( @{ $ta->{'paths'} } ) {
				foreach my $y ( @{ $tb->{'paths'} } ) {
					my $px = &coding_child_norm_path($x);
					my $py = &coding_child_norm_path($y);
					next unless length $px && length $py;
					# judge the folder each scope really names: two names for one
					# folder (a symlink, a different spelling) clash just the same
					if ($repo_ok) {
						my $rx = &coding_real_path("$repo/$px");
						my $ry = &coding_real_path("$repo/$py");
						$px = $rx if length $rx;
						$py = $ry if length $ry;
					}
					my $clash = ($px eq '.' || $py eq '.'
						|| $px eq $py
						|| index($px, "$py/") == 0
						|| index($py, "$px/") == 0) ? 1 : 0;
					next unless $clash;
					return "tasks $na and $nb may both write under $px and $py; send them one at a time";
				}
			}
		}
	}
	return '';
}

# One child's record, off the file it wrote. A missing or unreadable file is a
# refusal record, never a hole in the list the parent is handed.
sub coding_child_record_read {
	my ($scratch, $slot, $task, $stopped) = @_;
	my $json = '';
	if (open(my $fh, '<', "$scratch/$slot.json")) {
		local $/;
		$json = <$fh>;
		close $fh;
	}
	my $record = length $json ? eval { decode_json($json) } : undef;
	return $record if ref $record eq 'HASH';
	return &coding_child_refused($task, length $stopped
		? "the run was $stopped before this subagent finished"
		: 'the subagent ended without a record');
}

# Run a batch of subagent tasks at the same time, one forked child each, and
# return { records => [...], stopped => '' } - the records in the order the tasks
# were asked for, and why the batch stopped short when it did. A child re-dials
# its own database connection (database_grabber detaches an inherited handle on
# a pid change), writes its record to a file of its own, and leaves with
# POSIX::_exit so it never runs the parent's destructors. One task is the plain
# path: no fork, no files.
sub coding_run_subagents {
	my ($tasks, $opt) = @_;
	$tasks = [] unless ref $tasks eq 'ARRAY';
	$opt = {} unless ref $opt eq 'HASH';
	my @records;
	my $out = { records => \@records, stopped => '' };
	return $out unless @{$tasks};
	if (scalar @{$tasks} == 1) {
		my %child_opt = (
			%{$opt},
			action => $tasks->[0],
			slot   => 0,
			count  => ($opt->{'count'} // 0),
		);
		# One task is the plain path, but it shows the same live child the forked
		# batch does: the parent's current.children[0] is written by callbacks,
		# never by a child of its own.
		my $state = $opt->{'state'};
		if (ref $state eq 'HASH') {
			my $action = ref $tasks->[0] eq 'HASH' ? $tasks->[0] : {};
			$state->{'current'} = {
				state    => 'subagents',
				total    => 1,
				done     => 0,
				children => [ {
					slot      => 0,
					task      => substr(($action->{'task'} // ''), 0, 120),
					name      => &coding_child_name(($action->{'task'} // ''), 0),
					model     => ($opt->{'model'} // ''),
					started   => &subs::rightNow(),
					state     => 'thinking',
					reasoning => '',
					steps     => [],
				} ],
				at => &subs::rightNow(),
			};
			my $live = &coding_child_live_saver($state, $opt);
			$live->();
			$child_opt{'on_delta'} = sub {
				my ($kind, $piece) = @_;
				return unless defined $piece && length $piece;
				my $kid = $state->{'current'}{'children'}[0];
				return unless ref $kid eq 'HASH';
				$kid->{'state'} = 'thinking';
				if (($kind // 'text') eq 'reasoning') {
					$kid->{'reasoning'} = &coding_child_cap_head($piece);
				}
				$live->();
			};
			$child_opt{'on_step'} = sub {
				my ($step) = @_;
				my $kid = $state->{'current'}{'children'}[0];
				return unless ref $kid eq 'HASH';
				my $line = &coding_child_step_line($step);
				if (length $line) {
					$kid->{'state'} = 'acting';
					push @{ $kid->{'steps'} }, $line;
					splice(@{ $kid->{'steps'} }, 0, scalar(@{ $kid->{'steps'} }) - $coding_child_steps_max)
						if scalar(@{ $kid->{'steps'} }) > $coding_child_steps_max;
				}
				$live->();
			};
		}
		$records[0] = &coding_run_subagent(\%child_opt);
		# A single child converges the same way a batch does: its finished
		# summary replaces the live entry, and the parent's done count moves.
		if (ref $opt->{'on_child'} eq 'CODE') {
			eval { $opt->{'on_child'}->($records[0], 0) };
		}
		return $out;
	}
	my $scratch = File::Temp::tempdir(CLEANUP => 1);
	my @pids;
	my $fork_failed = 0;
	foreach my $slot ( 0 .. $#{$tasks} ) {
		my $action = $tasks->[$slot];
		my $pid = fork();
		unless (defined $pid) { $fork_failed = 1; last; }
		if (!$pid) {
			# Its own process group, so a stop reaches the commands the child
			# itself runs, not just the perl process.
			eval { setpgrp(0, 0) };
			# This child's own append-only stream. It opens, appends and flushes
			# each event here; the parent reads it and never the other way round.
			my $event_path = "$scratch/$slot.events";
			my $event_bytes = -f $event_path ? (-s $event_path) : 0;
			$event_bytes = 0 unless defined $event_bytes;
			my ($event_fh, $event_closed);
			my $task_text = ref $action eq 'HASH' ? ($action->{'task'} // '') : '';
			my $emit = sub {
				my ($kind, $fields) = @_;
				return if $event_closed || $event_bytes >= $coding_child_event_file_bytes;
				$fields = {} unless ref $fields eq 'HASH';
				my $ev = {
					at    => &subs::rightNow(),
					kind  => ($kind // ''),
					slot  => $slot,
					task  => substr("$task_text", 0, 120),
					name  => &coding_child_name($task_text, $slot),
					model => ($opt->{'model'} // ''),
					%$fields,
				};
				my $line = eval { encode_json($ev) };
				return unless defined $line;
				$line .= "\n";
				unless ($event_fh) {
					unless (open($event_fh, '>>', $event_path)) { $event_closed = 1; return }
					$event_fh->autoflush(1);
				}
				print $event_fh $line;
				$event_bytes += length $line;
			};
			my $on_delta = sub {
				my ($kind, $piece) = @_;
				return unless defined $piece && length $piece;
				if (($kind // 'text') eq 'reasoning') {
					$emit->('thinking', { reasoning => &coding_child_cap_head($piece) });
				}
				else {
					$emit->('thinking', { text => &coding_child_cap_tail($piece) });
				}
			};
			my $on_step = sub {
				my ($step) = @_;
				$emit->('acting', { step => &coding_child_step_line($step) });
			};
			my $record;
			my $ok = eval {
				$record = &coding_run_subagent({
					%{$opt},
					action     => $action,
					slot       => $slot,
					count      => ($opt->{'count'} // 0) + $slot,
					parent_pid => $$,
					on_delta   => $on_delta,
					on_step    => $on_step,
				});
				1;
			};
			if (!$ok || ref $record ne 'HASH') {
				my $why = $@ || 'the subagent process ended without a record';
				$why =~ s/\s+$//;
				$record = &coding_child_refused($action, $why);
			}
			my $failed = (($record->{'error'} // '') ne '') ? 1 : 0;
			my $said = $failed ? 'failed: ' . $record->{'error'}
				: (length($record->{'final'} // '') ? $record->{'final'} : 'done');
			$emit->('done', { said => &coding_child_cap_head($said), ok => $failed ? 0 : 1, ms => ($record->{'ms'} // 0) });
			my $json = eval { encode_json($record) };
			if (!defined $json) {
				# Keep the reason, even when the record itself will not encode.
				$json = eval { encode_json(&coding_child_refused($action, 'the subagent record could not be written')) };
			}
			if (defined $json && open(my $fh, '>', "$scratch/$slot.json")) {
				print $fh $json;
				close $fh;
			}
			POSIX::_exit(0);
		}
		$pids[$slot] = $pid;
	}
	if ($fork_failed) {
		# A batch that cannot start whole starts not at all, and charges nothing.
		my @started = grep { defined } @pids;
		foreach my $pid ( @started ) { kill 'TERM', -$pid; kill 'TERM', $pid; }
		foreach my $pid ( @started ) { waitpid($pid, 0); }
		my $why = 'could not start every subagent in the batch';
		$out->{'records'} = [ map { &coding_child_refused($_, $why) } @{$tasks} ];
		return $out;
	}
	my %alive = map { defined $_ ? ($_ => 1) : () } @pids;
	my %slot_of = map { defined $pids[$_] ? ($pids[$_] => $_) : () } 0 .. $#pids;
	my %stopped_slot;
	my $stopped = '';
	my $master = $ENV{JAWNOS_MASTER_PID} || 0;
	# The live view the parent folds its children's events into. The first look is
	# one interval out, so a child that finishes at once is reported by its
	# record, not by a half-drawn row.
	my $state = $opt->{'state'};
	my @slot_tasks = map { ref $_ eq 'HASH' ? ($_->{'task'} // '') : '' } @{$tasks};
	my %event_pos;
	my $last_merge = &subs::rightNow();
	my $last_save = $last_merge;
	my $dirty = 0;
	while (%alive) {
		foreach my $pid ( keys %alive ) {
			my $done = waitpid($pid, POSIX::WNOHANG);
			# -1 with ECHILD means it was already reaped; -1 on EINTR does not.
			next unless $done == $pid || ($done == -1 && $!{ECHILD});
			delete $alive{$pid};
			my $slot = $slot_of{$pid};
			next unless defined $slot && !defined $records[$slot];
			# A finished child has written its record; read it now, so the panel
			# can count it while the others are still working.
			if ($stopped_slot{$slot}) {
				my $rec = &coding_child_refused($tasks->[$slot], 'stopped at your request');
				$rec->{'stopped'} = 1;
				$rec->{'final'} = 'Stopped at your request.';
				$rec->{'name'} = &coding_child_name(($tasks->[$slot]{'task'} // ''), $slot);
				$rec->{'model'} = ($opt->{'model'} // '');
				$records[$slot] = $rec;
			}
			else {
				$records[$slot] = &coding_child_record_read($scratch, $slot, $tasks->[$slot], '');
			}
			if (ref $opt->{'on_child'} eq 'CODE') {
				eval { $opt->{'on_child'}->($records[$slot], $slot) };
			}
		}
		last unless %alive;
		# A run stopped at the person's request, or a house whose master is
		# gone, must not keep several model calls going.
		my $fresh = $opt->{'run'} ? &coding_run_state_load($opt->{'run'}) : {};
		if (ref $fresh eq 'HASH' && $fresh->{'cancel'}) { $stopped = 'cancelled'; last; }
		if ($master && !kill(0, $master)) { $stopped = 'orphaned'; last; }
		if (defined $opt->{'wall_deadline'} && $opt->{'wall_deadline'} > 0 && time() >= $opt->{'wall_deadline'}) {
			$stopped = 'wall clock';
			last;
		}
		# A single child's Stop asks just that fork to end; the others keep
		# working. Its process group goes with it so a command does not outlive
		# the press.
		foreach my $pid ( keys %alive ) {
			my $slot = $slot_of{$pid};
			next unless defined $slot && !$stopped_slot{$slot};
			if (&coding_child_cancel_requested($opt->{'run'}, $slot)) {
				$stopped_slot{$slot} = 1;
				kill 'TERM', -$pid; kill 'TERM', $pid;
			}
		}
		# Merge each child's new events into the parent's snapshot about twice a
		# second, and save at most about once a second. Only this parent reads
		# those files; a child never writes `coding_run_<id>`.
		if (ref $state eq 'HASH' && ($state->{'current'}{'state'} // '') eq 'subagents') {
			my $now = &subs::rightNow();
			if (($now - $last_merge) >= 500) {
				$last_merge = $now;
				$dirty = 1 if &coding_child_events_merge($state, scalar(@{$tasks}), $scratch, \%event_pos, \@slot_tasks);
			}
			if ($dirty && ($now - $last_save) >= 700) {
				$last_save = $now;
				$dirty = 0;
				$state->{'updated'} = $now;
				&coding_run_state_save($opt->{'run'}, $state) if defined $opt->{'run'};
				&coding_run_push($opt->{'run'}, $opt->{'conversation'}, $state);
			}
		}
		select(undef, undef, undef, 0.25);
	}
	if (length $stopped) {
		foreach my $pid ( keys %alive ) { kill 'TERM', -$pid; kill 'TERM', $pid; }
		# A child that will not take the message must not hold the one worker
		# slot forever.
		my %left = %alive;
		my $give_up = time + 5;
		while (%left && time <= $give_up) {
			foreach my $pid ( keys %left ) {
				my $done = waitpid($pid, POSIX::WNOHANG);
				delete $left{$pid} if $done == $pid || ($done == -1 && $!{ECHILD});
			}
			last unless %left;
			select(undef, undef, undef, 0.1);
		}
		foreach my $pid ( keys %left ) { kill 'KILL', $pid; waitpid($pid, 0); }
	}
	foreach my $slot ( 0 .. $#{$tasks} ) {
		next if defined $records[$slot];
		$records[$slot] = &coding_child_record_read($scratch, $slot, $tasks->[$slot], $stopped);
	}
	$out->{'stopped'} = $stopped;
	return $out;
}

# One line the parent's transcript can carry for a child: its last word, or why
# it failed.
sub coding_child_line {
	my ($record) = @_;
	$record = {} unless ref $record eq 'HASH';
	my $line = (($record->{'error'} // '') ne '')
		? 'subagent failed: ' . $record->{'error'}
		: 'subagent: ' . (length($record->{'final'} // '') ? $record->{'final'} : 'done');
	$line = substr($line, 0, 2000) . '…' if length($line) > 2000;
	return $line;
}

# The head of a child's reasoning and the tail of its answer: the start of a
# thought is where it began, the end of an answer is where it arrived. Both are
# capped hard, so a batch of ten children cannot make a run snapshot large.
sub coding_child_cap_head {
	my ($text, $max) = @_;
	return '' unless defined $text;
	$text = "$text";
	$max = $coding_child_event_bytes unless defined $max;
	return $text if length($text) <= $max;
	return substr($text, 0, $max) . '…';
}

sub coding_child_cap_tail {
	my ($text, $max) = @_;
	return '' unless defined $text;
	$text = "$text";
	$max = $coding_child_event_bytes unless defined $max;
	return $text if length($text) <= $max;
	return '…' . substr($text, -$max);
}

# One child action as the single line the parent's live tree shows: the verb and
# what it acted on, never the observation, so a row stays a row.
sub coding_child_step_line {
	my ($step) = @_;
	$step = {} unless ref $step eq 'HASH';
	my $act = ref $step->{'action'} eq 'HASH' ? $step->{'action'} : {};
	my $verb = defined $act->{'action'} ? "$act->{'action'}" : '';
	my $what = '';
	if ($verb eq 'run') { $what = defined $act->{'command'} ? "$act->{'command'}" : '' }
	elsif (defined $act->{'path'}) { $what = "$act->{'path'}" }
	elsif (defined $act->{'dir'}) { $what = "$act->{'dir'}" }
	my $line = length $what ? "$verb $what" : $verb;
	$line =~ s/\x00//g;
	$line =~ s/\s+/ /g;
	$line =~ s/^\s+|\s+$//g;
	$line = substr($line, 0, 160) . '…' if length($line) > 160;
	return $line;
}

# Fold the new lines of every child's append-only event file into the run's
# `current` children. Only the parent calls this: a child writes its own file and
# never the parent's snapshot. `$positions` remembers how far each file was read
# and `$tasks` names the slot a file belongs to. Returns how many events were
# read, so the caller can throttle its own save.
sub coding_child_events_merge {
	my ($state, $total, $scratch, $positions, $tasks) = @_;
	return 0 unless ref $state eq 'HASH' && defined $scratch && length $scratch;
	$positions = {} unless ref $positions eq 'HASH';
	$tasks = [] unless ref $tasks eq 'ARRAY';
	my $cur = ref $state->{'current'} eq 'HASH' ? $state->{'current'} : {};
	return 0 unless ($cur->{'state'} // '') eq 'subagents';
	my %kids;
	foreach my $k ( ref $cur->{'children'} eq 'ARRAY' ? @{ $cur->{'children'} } : () ) {
		next unless ref $k eq 'HASH' && defined $k->{'slot'};
		$kids{ $k->{'slot'} } = $k;
	}
	my $read = 0;
	foreach my $slot ( 0 .. $#{$tasks} ) {
		my $path = "$scratch/$slot.events";
		next unless -f $path;
		my $pos = $positions->{$slot} // 0;
		my $size = -s $path;
		$size = 0 unless defined $size;
		$pos = 0 if $pos > $size;
		next if $size <= $pos;
		open(my $fh, '<', $path) or next;
		binmode($fh);
		seek($fh, $pos, 0) if $pos;
		my $consumed = $pos;
		while (my $line = <$fh>) {
			# A write caught mid-line is not an event yet: leave it for next time.
			last unless $line =~ /\n\z/;
			$consumed += length $line;
			my $ev = eval { decode_json($line) };
			next unless ref $ev eq 'HASH';
			$read++;
			my $kid = $kids{$slot} // {
				slot      => $slot,
				task      => substr(defined $tasks->[$slot] ? "$tasks->[$slot]" : '', 0, 120),
				name      => &coding_child_name((defined $tasks->[$slot] ? "$tasks->[$slot]" : ''), $slot),
				model     => ($ev->{'model'} // ''),
				started   => ($ev->{'at'} // &subs::rightNow()),
				state     => 'thinking',
				reasoning => '',
				steps     => [],
			};
			my $kind = $ev->{'kind'} // '';
			if ($kind eq 'thinking') {
				$kid->{'state'} = 'thinking';
				if (defined $ev->{'reasoning'} && length $ev->{'reasoning'}) {
					$kid->{'reasoning'} = &coding_child_cap_head($ev->{'reasoning'});
				}
			}
			elsif ($kind eq 'acting') {
				$kid->{'state'} = 'acting';
				my $step = defined $ev->{'step'} ? "$ev->{'step'}" : '';
				if (length $step) {
					push @{ $kid->{'steps'} }, $step;
					splice(@{ $kid->{'steps'} }, 0, scalar(@{ $kid->{'steps'} }) - $coding_child_steps_max)
						if scalar(@{ $kid->{'steps'} }) > $coding_child_steps_max;
				}
			}
			elsif ($kind eq 'done') {
				$kid->{'state'} = 'done';
				$kid->{'said'} = &coding_child_cap_head($ev->{'said'}) if defined $ev->{'said'};
				$kid->{'ok'} = $ev->{'ok'} ? 1 : 0 if defined $ev->{'ok'};
				$kid->{'ms'} = $ev->{'ms'} + 0 if defined $ev->{'ms'};
			}
			$kids{$slot} = $kid;
		}
		close $fh;
		$positions->{$slot} = $consumed;
	}
	return 0 unless $read;
	my @out = map { $kids{$_} } sort { $a <=> $b } keys %kids;
	$state->{'current'} = {
		%$cur,
		state    => 'subagents',
		total    => $total,
		done     => scalar(grep { defined $_->{'ok'} } @out),
		children => [ @out ],
		at       => &subs::rightNow(),
	};
	return $read;
}

# A throttled save+push for a live child update, the same idea as the parent's own
# sink: at most one snapshot every 700 ms, so a chatty child cannot rewrite the
# run once per token. No run id, no save: a direct caller only gets the state.
sub coding_child_live_saver {
	my ($state, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $last_save;
	return sub {
		return 0 unless ref $state eq 'HASH' && defined $opt->{'run'};
		my $now = &subs::rightNow();
		return 0 if defined $last_save && ($now - $last_save) < 700;
		$last_save = $now;
		$state->{'updated'} = $now;
		&coding_run_state_save($opt->{'run'}, $state);
		&coding_run_push($opt->{'run'}, $opt->{'conversation'}, $state);
		return 1;
	};
}

# Apply one exact patch to $text. The block is a literal, not a pattern: exact
# match only, unique unless "all" is set, so a small change stays small and a
# miss is reported rather than guessed at. Returns ($new_text, $line, $count) or
# (undef, 0, 0, $why).
# A source file is bytes on disk and characters in the model's context. Decode a
# valid UTF-8 read so a comment's arrow is the arrow, not the two mojibake
# characters; invalid bytes are left as they came. Writes stay byte-safe in
# coding_write_file, so the round trip preserves the file's UTF-8.
sub coding_text_chars {
	my ($text) = @_;
	return '' unless defined $text;
	return $text if utf8::is_utf8($text);
	my $copy = $text;
	return utf8::decode($copy) ? $copy : $text;
}

sub coding_patch_text {
	my ($text, $old, $new, $all) = @_;
	$text = '' unless defined $text;
	$old  = '' unless defined $old;
	$new  = '' unless defined $new;
	return (undef, 0, 0, 'patch needs a non-empty "old" block') unless length $old;
	return (undef, 0, 0, 'patch "old" and "new" are identical') if $old eq $new;
	return (undef, 0, 0, 'refused: a patch block is capped at 200000 bytes')
		if length($old) > 200_000 || length($new) > 200_000;

	my $quoted = quotemeta $old;
	my $count  = () = $text =~ /$quoted/g;
	return (undef, 0, 0, 'no match: the "old" text does not appear in that file') unless $count;
	return (undef, 0, 0, "ambiguous: the \"old\" text appears $count times; include more context or set \"all\"")
		if $count > 1 && !$all;

	my $at  = 1 + ( substr($text, 0, index($text, $old)) =~ tr/\n// );
	my $out = $text;
	if ($all) { $out =~ s/$quoted/$new/g }
	else      { $out =~ s/$quoted/$new/ }
	return ($out, $at, $count);
}

# One range of a file, so an agent that needs a symbol does not pull a
# 1,000-line file into its context. offset is 1-based; limit is capped so a bad
# number cannot silently become a whole-file read.
sub coding_read_range {
	my ($text, $offset, $limit) = @_;
	$text = '' unless defined $text;
	my @lines = split /\n/, $text;
	return '' unless @lines;
	my $from  = (defined $offset && $offset =~ /^\d+$/ && $offset > 0) ? $offset + 0 : 1;
	my $count = (defined $limit  && $limit  =~ /^\d+$/ && $limit  > 0) ? $limit  + 0 : 200;
	$count = 200 if $count > 200;
	return 'no such range' if $from > @lines;
	my $to = $from + $count - 1;
	$to = scalar @lines if $to > @lines;
	return join("\n", @lines[ $from - 1 .. $to - 1 ]);
}

# Write $content to $abs, which coding_path has already resolved and checked. A
# destination that is a symlink is refused rather than followed, and the file is
# written whole (a temp file in the same folder, then a rename) so neither the
# verifier nor a commit can read a half-written file. Returns '' on success, or
# the sentence to hand the agent.
sub coding_write_file {
	my ($abs, $content) = @_;
	return 'could not write that file' unless defined $abs && length $abs;
	$content = '' unless defined $content;
	# A symlink planted where the file goes would take the write with it. The
	# resolved path has no symlink in it, so one can only appear after the check.
	return 'refused: that path is a symlink, which the agent may not write through' if -l $abs;
	require File::Basename;
	my $dir = File::Basename::dirname($abs);
	unless (-d $dir) {
		require File::Path;
		eval { File::Path::make_path($dir) };
		return 'could not make that folder' unless -d $dir;
	}
	my $bytes = $content;
	# The same bytes the old whole-file write produced, without a wide-character
	# warning on the way out.
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	# A rename would otherwise hand an executable script the plain file mode.
	my $mode = -f $abs ? ((stat($abs))[2] & 07777) : undef;
	require Fcntl;
	my $tmp = $abs . '.jawn-tmp-' . $$;
	my $flags = Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL();
	$flags |= Fcntl::O_NOFOLLOW() if defined &Fcntl::O_NOFOLLOW;
	my $fh;
	unless (sysopen($fh, $tmp, $flags, 0666)) {
		return 'could not write that file';
	}
	binmode($fh);
	# sysopen's mode is filtered by the umask; an existing file keeps its own.
	chmod($mode, $tmp) if defined $mode;
	my $ok = print $fh $bytes;
	$ok = 0 unless close($fh);
	unless ($ok) {
		unlink $tmp;
		return 'could not write that file';
	}
	# rename replaces the destination entry; it does not follow a symlink there.
	unless (rename($tmp, $abs)) {
		unlink $tmp;
		return 'could not write that file';
	}
	return '';
}

# A path as one shell word. The review and the commit both build a command line
# from filenames the agent chose, and a name may hold a space - or a `$`, which
# a double-quoted word would expand.
sub coding_shell_quote {
	my $s = defined $_[0] ? "$_[0]" : '';
	$s =~ s/'/'\\''/g;
	return "'" . $s . "'";
}

# The paths a commit stages: what the run wrote, plus VERSION, which the commit
# always includes. The review and the commit read this one list, so what a person
# approves is what the commit stages - VERSION used to be committed unreviewed.
sub coding_review_files {
	my ($touched) = @_;
	my %seen;
	my @files;
	foreach my $f ( ref $touched eq 'HASH' ? sort keys %{$touched} : () ) {
		next unless defined $f && length "$f";
		next if $seen{"$f"}++;
		push @files, "$f";
	}
	my $repo = &subs::coding_repo();
	if (defined $repo && length $repo && -f "$repo/VERSION" && !$seen{'VERSION'}++) {
		push @files, 'VERSION';
	}
	return @files;
}

# The diff a commit would ship, for the person reviewing it, and a fingerprint of
# it. A new file is invisible to `git diff` until it is in an index, so `add -N`
# marks it intent-to-add in a throwaway index seeded from HEAD: the real index is
# never touched, because an intent-to-add left behind by a refused review changes
# what the person's next commit does.
#
# The review fails closed. A path this cannot put on a command line, or a git
# call that fails, is an error - never an empty diff that a caller would read as
# "nothing to review" and auto-approve.
our $coding_diff_view_bytes = 20000;

sub coding_diff_bundle {
	my ($files) = @_;
	my $out = { text => '', hash => '', truncated => 0, error => '' };
	return $out unless ref $files eq 'ARRAY' && scalar @{$files};
	my $repo = &subs::coding_repo();
	unless (defined $repo && length $repo) {
		$out->{'error'} = 'the repository is not set, so the change cannot be shown';
		return $out;
	}
	my @safe;
	foreach my $path ( @{$files} ) {
		my $raw = defined $path ? "$path" : '';
		my $rel = $raw;
		$rel =~ s{^\./+}{};
		$rel =~ s{^/+}{};
		$rel =~ s{/+$}{};
		next unless length $rel;
		# Refused, not rewritten: a rewritten name matches no file (a `+` becomes
		# nothing, a non-ASCII letter loses its bytes) and the empty diff that
		# follows would read as an approval of a change nobody saw.
		if ($rel =~ m{(^|/)\.\.(/|$)} || $rel !~ m{^[A-Za-z0-9_.][A-Za-z0-9_./-]*$}) {
			$out->{'error'} = 'cannot show a diff for that path: ' . $raw;
			return $out;
		}
		push @safe, $rel;
	}
	unless (@safe) {
		$out->{'error'} = 'there is nothing to review';
		return $out;
	}
	my $scratch = File::Temp::tempdir(CLEANUP => 1);
	my $index = "$scratch/index";
	my $list = join(' ', map { &coding_shell_quote($_) } @safe);
	my $git = 'GIT_INDEX_FILE=' . &coding_shell_quote($index);
	my $cd = 'cd ' . &coding_shell_quote($repo);
	my $trim = sub {
		my $t = defined $_[0] ? "$_[0]" : '';
		$t =~ s/\s+/ /g;
		$t =~ s/^\s+|\s+$//g;
		return substr($t, 0, 300);
	};
	my $setup = `$cd && $git git read-tree HEAD 2>&1`;
	if ($? >> 8) { $out->{'error'} = 'could not read the repository state: ' . $trim->($setup); return $out; }
	my $added = `$cd && $git git add -N -- $list 2>&1`;
	if ($? >> 8) { $out->{'error'} = 'could not prepare the change for review: ' . $trim->($added); return $out; }
	my $text = `$cd && $git git diff --no-color -- $list 2>&1`;
	if ($? >> 8) { $out->{'error'} = 'could not read the diff: ' . $trim->($text); return $out; }
	$text = '' unless defined $text;
	$text =~ s/\x00//g;
	my $full = $text;
	if (length $text > $coding_diff_view_bytes) {
		my $cut = substr($text, 0, $coding_diff_view_bytes);
		# Never end on half a character: the text is encoded into the run state,
		# and half a UTF-8 sequence is not something JSON can carry.
		for (1 .. 3) {
			my $probe = $cut;
			last if utf8::decode($probe);
			chop $cut;
		}
		$text = $cut . "\n... the rest of the diff is not shown\n";
		$out->{'truncated'} = 1;
	}
	$out->{'text'} = $text;
	$out->{'hash'} = Digest::SHA::sha256_hex(join("\n", @safe) . "\x00" . $full);
	return $out;
}

# The diff text alone, for a caller that only wants to show it. An error is an
# empty string here; the gate uses coding_diff_bundle so it can tell the two
# apart and refuse.
sub coding_diff_text {
	my ($files) = @_;
	my $bundle = &coding_diff_bundle($files);
	return $bundle->{'text'};
}

# The answer to a paused commit lives in its own setting, not in the run
# snapshot. The worker owns that snapshot and rewrites it every step and on a
# timeout; a route that read-modify-wrote the same blob could lose either
# write, resurrecting a review no worker will ever consume.
sub coding_verdict_set {
	my ($id, $verdict) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/;
	$verdict = defined $verdict ? "$verdict" : '';
	$verdict = '' unless $verdict eq 'approve' || $verdict eq 'reject' || $verdict eq 'cancel' || $verdict =~ /^choice:[A-Za-z0-9_-]{1,40}$/;
	&subs::setting_setter({ app => '__president', setting => 'coding_verdict_' . $id, value => $verdict });
	return 1;
}


# Read the verdict and clear it in one step, so one answer is consumed once and
# a stale verdict from an earlier pause cannot answer the next one.
sub coding_verdict_take {
	my ($id) = @_;
	return '' unless defined $id && $id =~ /^[0-9]+$/;
	my $v = &subs::setting_grabber({ app => '__president', setting => 'coding_verdict_' . $id });
	$v = defined $v ? "$v" : '';
	# One answer vocabulary for every pause: approve, reject, a bare cancel, or
	# the key of a multiple-choice question (`choice:<key>`). The key is a short
	# word, so the setting stays one short value and a pasted blob cannot name a
	# choice.
	return '' unless length $v && ($v eq 'approve' || $v eq 'reject' || $v eq 'cancel' || $v =~ /^choice:[A-Za-z0-9_-]{1,40}$/);
	&subs::setting_setter({ app => '__president', setting => 'coding_verdict_' . $id, value => '' });
	return $v;
}

# How often a paused run looks for the person's verdict, and how long it waits
# before giving up. The deadline may be handed in for a test, as an absolute ms
# timestamp.
our $coding_approve_poll = 2;
our $coding_approve_timeout = 30 * 60;

# Drop the review offer and put the run back to working.
sub coding_await_resume {
	my ($id, $conversation) = @_;
	my $state = &coding_run_state_load($id);
	$state = {} unless ref $state eq 'HASH';
	delete $state->{'pending_commit'};
	delete $state->{'pending_terminal'};
	delete $state->{'pending_question'};
	$state->{'state'} = 'active';
	$state->{'current'} = { state => 'active', at => &subs::rightNow() };
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	return 1;
}

# The review could not happen (or the tree moved under it): say why and leave the
# offer off the panel. Nothing is committed.
sub coding_await_fail {
	my ($id, $conversation, $why) = @_;
	my $state = &coding_run_state_load($id);
	$state = {} unless ref $state eq 'HASH';
	delete $state->{'pending_commit'};
	$state->{'state'} = 'active';
	$state->{'error'} = defined $why && length $why ? "$why" : 'the change could not be shown for review';
	$state->{'current'} = { state => 'active', at => &subs::rightNow() };
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	return 1;
}

# Pause before a commit and wait for approve/reject/cancel. Returns one word:
# `approved` (run the commit), `rejected`, `cancelled`, `timeout`, `orphaned`,
# `diff_failed` (nothing could be shown) or `changed` (the tree moved after it
# was shown). Only the first of those lets the commit run; every other answer
# stops short, so an unshowable change is never quietly committed.
sub coding_await_commit {
	my ($id, $conversation, $files, $deadline, $ping) = @_;
	$files = [] unless ref $files eq 'ARRAY';
	# Nothing was written. There is no change to show, and the commit itself says
	# so; this is not a review that was skipped.
	return 'approved' unless scalar @{$files};
	my $bundle = &coding_diff_bundle($files);
	if (length $bundle->{'error'}) {
		&coding_await_fail($id, $conversation, $bundle->{'error'});
		return 'diff_failed';
	}
	unless (length $bundle->{'text'}) {
		&coding_await_fail($id, $conversation, 'there is no change to show for this commit');
		return 'diff_failed';
	}
	my $hash = $bundle->{'hash'};
	# A verdict left from an earlier pause must not answer this one.
	&coding_verdict_set($id, '');
	my $now = &subs::rightNow();
	$deadline = $now + $coding_approve_timeout * 1000 unless defined $deadline;
	my $state = &coding_run_state_load($id);
	$state = {} unless ref $state eq 'HASH';
	$state->{'state'} = 'awaiting_approval';
	$state->{'pending_commit'} = {
		files     => [ @{$files} ],
		diff      => $bundle->{'text'},
		hash      => $hash,
		truncated => $bundle->{'truncated'} ? 1 : 0,
		at        => $now,
	};
	$state->{'current'} = { state => 'awaiting_approval', at => $now };
	$state->{'updated'} = $now;
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	my $master = $ENV{JAWNOS_MASTER_PID} || 0;
	while (1) {
		select(undef, undef, undef, $coding_approve_poll);
		if ($master && !kill(0, $master)) { return 'orphaned'; }
		my $verdict = &coding_verdict_take($id);
		if ($verdict eq 'approve') {
			# The commit stages the tree as it is now, so the tree as it is now
			# must still be the change the person was shown.
			my $again = &coding_diff_bundle($files);
			if (length $again->{'error'} || $again->{'hash'} ne $hash) {
				&coding_await_fail($id, $conversation, 'the change moved after it was shown, so nothing was committed');
				return 'changed';
			}
			&coding_await_resume($id, $conversation);
			return 'approved';
		}
		if ($verdict eq 'reject') {
			&coding_await_resume($id, $conversation);
			return 'rejected';
		}
		# The cancel flag still lives in the snapshot; read it, never rewrite it.
		my $fresh = &coding_run_state_load($id);
		if (ref $fresh eq 'HASH' && $fresh->{'cancel'}) {
			return 'cancelled';
		}
		if (&subs::rightNow() > $deadline) {
			return 'timeout';
		}
		if (ref $ping eq 'CODE') { eval { $ping->('waiting for review') }; }
	}
}

# Pause before a terminal command that could destroy something and wait for
# approve/reject/cancel. Returns `approved` (run it), `rejected`, `cancelled`,
# `timeout` or `orphaned`; only the first lets the command run. The proposal is
# the exact command (masked where it carries a secret) and the reason, so the
# person answers the thing they were shown.
sub coding_await_terminal {
	my ($id, $conversation, $action, $why, $deadline, $ping) = @_;
	$action = {} unless ref $action eq 'HASH';
	my $command = &coding_terminal_redact($action->{'command'} // '');
	my $host = ($action->{'host'} // '') =~ /\S/ ? "$action->{'host'}" : 'local';
	&coding_verdict_set($id, '');
	my $now = &subs::rightNow();
	$deadline = $now + $coding_approve_timeout * 1000 unless defined $deadline;
	my $state = &coding_run_state_load($id);
	$state = {} unless ref $state eq 'HASH';
	$state->{'state'} = 'awaiting_approval';
	$state->{'pending_terminal'} = {
		command => $command,
		host    => $host,
		why     => ($why // ''),
		at      => $now,
	};
	$state->{'current'} = { state => 'awaiting_terminal', at => $now };
	$state->{'updated'} = $now;
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	my $master = $ENV{JAWNOS_MASTER_PID} || 0;
	while (1) {
		select(undef, undef, undef, $coding_approve_poll);
		if ($master && !kill(0, $master)) { return 'orphaned'; }
		my $verdict = &coding_verdict_take($id);
		if ($verdict eq 'approve') {
			&coding_await_resume($id, $conversation);
			return 'approved';
		}
		if ($verdict eq 'reject') {
			&coding_await_resume($id, $conversation);
			return 'rejected';
		}
		my $fresh = &coding_run_state_load($id);
		if (ref $fresh eq 'HASH' && $fresh->{'cancel'}) {
			return 'cancelled';
		}
		if (&subs::rightNow() > $deadline) {
			return 'timeout';
		}
		if (ref $ping eq 'CODE') { eval { $ping->('waiting for approval') }; }
	}
}

# ---- auto-answer for ask questions ------------------------------------------
# A routine question should not stop continuous play: a standing rule, the
# asking agent's own recommendation, or the oracle decides it. The person is
# asked only when none of those can settle it (the oracle turns the answer
# away, or nobody named a recommendation and no rule matches).
#
# Standing rules live in __president/coding_ask_rules as a JSON list of
# { match => [words...], answer => key, why => later }; a guide rule
# (guide_rules_read) whose rule text names "answer <key>" also matches when
# the question carries one of its match words. The first match wins.
my @CODING_ASK_SACRED = (
	qr/\b(?:delete|drop|truncate|destroy|wipe|force[- ]push|reset --hard)\b/i,
	qr/\b(?:security|password|secret|credential|token|key|unlock|padlock)\b/i,
	qr/\b(?:money|pay|payment|refund|price|cost|budget|spend)\b/i,
	qr/\b(?:send|email|sms|text|call|phone|message)\b/i,
	qr/\b(?:main|production|release|publish|deploy)\b/i,
);

sub coding_ask_rules_read {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_ask_rules', device => 'all' }) } || '';
	my $rows = eval { decode_json($raw) } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	my @out;
	foreach my $r ( @{$rows} ) {
		next unless ref $r eq 'HASH';
		my $answer = defined $r->{'answer'} ? "$r->{'answer'}" : '';
		$answer =~ s/[^A-Za-z0-9_-]//g;
		next unless length $answer;
		my @match = ref $r->{'match'} eq 'ARRAY' ? grep { defined && length } @{ $r->{'match'} } : ();
		@match = grep { length } map { my $w = lc "$_"; $w =~ s/^\s+|\s+$//g; $w } @match;
		next unless @match;
		my $why = defined $r->{'why'} ? "$r->{'why'}" : '';
		$why =~ s/\s+/ /g;
		push @out, { match => \@match, answer => $answer, why => substr($why, 0, 160) };
	}
	return \@out;
}

sub coding_ask_rules_write {
	my ($rows) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	&subs::setting_setter({ app => '__president', setting => 'coding_ask_rules', device => 'all', value => encode_json($rows) });
	return 1;
}

sub coding_ask_rule_match {
	my ($question, $opts) = @_;
	my $q = lc(defined $question ? "$question" : '');
	$q =~ s/\s+/ /g;
	my %keys = map { $_->{'key'} => 1 } grep { ref $_ eq 'HASH' } @{ ref $opts eq 'ARRAY' ? $opts : [] };
	for my $r ( @{ &coding_ask_rules_read() } ) {
		next unless $keys{ $r->{'answer'} };
		for my $w ( @{ $r->{'match'} } ) {
			return { key => $r->{'answer'}, why => 'standing rule' . (length $r->{'why'} ? ': ' . $r->{'why'} : '') }
				if index($q, $w) >= 0;
		}
	}
	# A Guide rule ("answer <key> ...") is a standing rule too: its match words
	# are the trigger and the key is named after "answer".
	my $rules = eval { &subs::guide_rules_read() } || [];
	for my $g ( @{$rules} ) {
		next unless ref $g eq 'HASH';
		my $txt = lc($g->{'rule'} // '');
		next unless $txt =~ /\banswer\s+([a-z0-9_-]{1,40})/;
		my $key = $1;
		next unless $keys{$key};
		for my $w ( @{ $g->{'match'} || [] } ) {
			my $lw = lc "$w";
			return { key => $key, why => 'standing rule: ' . substr($g->{'rule'}, 0, 120) }
				if length $lw && index($q, $lw) >= 0;
		}
	}
	return undef;
}

# The oracle's veto over an auto-answer. Default rules turn away a question
# about something sacred or risky (money, security, deleting, sending, main);
# an oracle_call seam lets a caller ask the house oracle role instead. Returns
# { ok => 1 } to allow the auto-answer or { ok => 0, why => ... } to turn it
# away so the person is asked.
sub coding_ask_oracle {
	my ($question, $opts, $key, $recommend, %opt) = @_;
	if (ref $opt{'oracle_call'} eq 'CODE') {
		my $v = $opt{'oracle_call'}->($question, $opts, $key, $recommend);
		return { ok => 1 } if ref $v eq 'HASH' && $v->{'ok'};
		return { ok => 0, why => (ref $v eq 'HASH' && length($v->{'why'} // '')) ? "$v->{'why'}" : 'the oracle turned it away' };
	}
	my $blob = defined $question ? "$question" : '';
	my ($chosen) = grep { ref $_ eq 'HASH' && ($_->{'key'} // '') eq (defined $key ? "$key" : '') } @{ ref $opts eq 'ARRAY' ? $opts : [] };
	$blob .= ' ' . ($chosen ? (($chosen->{'label'} // '') . ' ' . ($chosen->{'key'} // '')) : (defined $key ? "$key" : ''));
	for my $re ( @CODING_ASK_SACRED ) {
		if ($blob =~ $re) {
			return { ok => 0, why => 'the oracle turned it away: that decision is the person\'s to make' };
		}
	}
	return { ok => 1 };
}

sub coding_ask_auto_answer {
	my ($conversation, $question, $opts, $recommend, %opt) = @_;
	$opts = [] unless ref $opts eq 'ARRAY';
	my %keys = map { $_->{'key'} => 1 } grep { ref $_ eq 'HASH' } @$opts;
	my $rule = &coding_ask_rule_match($question, $opts);
	if ($rule) { return $rule; }
	my $key = defined $recommend ? "$recommend" : '';
	$key =~ s/[^A-Za-z0-9_-]//g;
	return undef unless length $key && $keys{$key};
	my $oracle = &coding_ask_oracle($question, $opts, $key, $key, %opt);
	return undef unless ref $oracle eq 'HASH' && $oracle->{'ok'};
	return { key => $key, why => 'recommendation: ' . $key };
}

# Pause and ask the person a multiple-choice question. Returns the chosen key,
# or 'cancelled', 'orphaned', 'timeout' or 'invalid'. The question is one brief
# line (under 400 characters) and 2-4 options; the run waits in the same
# awaiting_approval state the commit review uses, and the person answers from
# the web panel's pills or the phone notification's actions. Only the first
# answer is taken: the verdict is consumed once, and a key that was not offered
# answers nothing.
sub coding_await_choice {
	my ($id, $conversation, $question, $options, $deadline, $ping, $recommend, $auto_opts) = @_;
	$auto_opts = {} unless ref $auto_opts eq 'HASH';
	$options = [] unless ref $options eq 'ARRAY';
	my @opts;
	foreach my $o ( @{$options} ) {
		next unless ref $o eq 'HASH';
		my $key = defined $o->{'key'} ? "$o->{'key'}" : '';
		$key =~ s/[^A-Za-z0-9_-]//g;
		$key = substr($key, 0, 40);
		next unless length $key;
		next if grep { $_->{'key'} eq $key } @opts;
		my $label = defined $o->{'label'} ? "$o->{'label'}" : $key;
		$label =~ s/\s+/ /g;
		$label =~ s/^\s+|\s+$//g;
		$label = substr($label, 0, 60);
		next unless length $label;
		push @opts, { key => $key, label => $label };
		last if scalar @opts >= 4;
	}
	return 'invalid' unless scalar @opts >= 2;
	my $line = defined $question ? "$question" : '';
	$line =~ s/\x00//g;
	$line =~ s/\s+/ /g;
	$line =~ s/^\s+|\s+$//g;
	$line = substr($line, 0, 399) if length($line) > 399;
	$line = 'Which one?' unless length $line;
	&coding_verdict_set($id, '');
	my $now = &subs::rightNow();
	$deadline = $now + $coding_approve_timeout * 1000 unless defined $deadline;
	my $state = &coding_run_state_load($id);
	$state = {} unless ref $state eq 'HASH';
	$state->{'state'} = 'awaiting_approval';
	$state->{'pending_question'} = {
		question => $line,
		options  => [ map { { key => $_->{'key'}, label => $_->{'label'} } } @opts ],
		at       => $now,
	};
	$state->{'current'} = { state => 'awaiting_question', at => $now };
	$state->{'updated'} = $now;
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	my %valid = map { $_->{'key'} => 1 } @opts;
	# Auto-answer: a standing rule, the agent's own recommendation or the oracle
	# decide a routine question so continuous play keeps moving and the person is
	# only asked when neither a rule, the recommendation nor the oracle can settle
	# it. The recommendation is the option key the asking agent named; a standing
	# rule (__president/coding_ask_rules, or a guide rule naming "answer <key>")
	# matched by the question's words wins over it, and the oracle can turn the
	# answer away (sacred or risky) so the person still gets the question. An
	# auto-answered question posts no notice: the person has nothing to press.
	my $auto = &coding_ask_auto_answer($conversation, $line, \@opts, $recommend, %$auto_opts);
	if (ref $auto eq 'HASH' && defined $auto->{'key'} && $valid{ $auto->{'key'} }) {
		$state->{'pending_question'}{'auto'} = $auto->{'why'};
		$state->{'pending_question'}{'auto_key'} = $auto->{'key'};
		$state->{'pending_question'}{'auto_at'} = &subs::rightNow();
		# The auto-answer is on the run state (pending_question auto/auto_key/
		# auto_at) so the panel and the audit can see why it was answered.
		&coding_run_state_save($id, $state);
		&coding_run_push($id, $conversation, $state);
		&coding_await_resume($id, $conversation);
		return $auto->{'key'};
	}
	# Not auto-answered: the question goes to the person. The handle the answer
	# route reads: a uuid that does not name this run cannot answer it, and the
	# phone replaces its own notice by that name.
	my $seed = 'coding-ask-' . $id;
	my $uuid = eval { &subs::notification_event_uuid($seed) };
	unless (defined $uuid && length $uuid) {
		require Mojo::Util;
		$uuid = 'notevent-' . Mojo::Util::md5_sum($seed);
	}
	eval { &subs::setting_setter({ app => '__president', setting => 'coding_choice_' . $uuid,
		value => encode_json({ run => $id + 0, conversation => "$conversation", options => \@opts, at => $now }) }) };
	my $brief = $line;
	$brief = substr($brief, 0, 117) . '...' if length($brief) > 120;
	my @acts = map {
		{ label => $_->{'label'}, url => '/manager/notifications/choice?uuid=' . $uuid . '&choice=' . $_->{'key'} . '&run=' . ($id + 0) }
	} @opts[ 0 .. (scalar(@opts) > 3 ? 2 : scalar(@opts) - 1) ];
	eval {
		&subs::notification_sender({
			app          => 'ide',
			role         => 'citizen',
			title        => 'Coding agent asks',
			message      => $brief,
			silent       => 1,
			chime        => 0,
			speak        => 0,
			uuid         => $uuid,
			dedupe       => 'coding-ask-' . $id,
			conversation => "$conversation",
			actions      => \@acts,
		}, undef);
	};
	my $master = $ENV{JAWNOS_MASTER_PID} || 0;
	while (1) {
		select(undef, undef, undef, $coding_approve_poll);
		if ($master && !kill(0, $master)) { return 'orphaned'; }
		my $verdict = &coding_verdict_take($id);
		if ($verdict =~ /^choice:(.+)$/) {
			my $key = $1;
			if ($valid{$key}) {
				&coding_await_resume($id, $conversation);
				return $key;
			}
		}
		elsif ($verdict eq 'reject' || $verdict eq 'cancel') {
			&coding_await_resume($id, $conversation);
			return 'cancelled';
		}
		my $fresh = &coding_run_state_load($id);
		if (ref $fresh eq 'HASH' && $fresh->{'cancel'}) {
			return 'cancelled';
		}
		if (&subs::rightNow() > $deadline) {
			return 'timeout';
		}
		if (ref $ping eq 'CODE') { eval { $ping->('waiting for your answer') }; }
	}
}

# Tell an open panel that a run it may be watching just changed. The worker has
# Websocket.pl loaded; a test or a process without the socket must never have a
# save fail because of it, so the send is wrapped.
#
# The frame carries what changed, not only "something changed": the new steps
# (with the index they start at), the live line, the state and the snapshot's
# sequence. A panel that is watching this run draws the frame directly instead
# of waiting for its next poll; the poll stays as a watchdog and for a remote
# host, whose push belongs to the host's websocket, not this gateway's.
# A process that did not send the earlier frames (the web process handling a
# cancel, say) has no sent-count, so its delta is capped to the newest steps;
# the panel asks the poll for anything it is missing.
our %coding_push_steps_sent;
our $coding_push_delta_max = 20;
sub coding_run_push {
	my ($id, $conversation, $state) = @_;
	return 1 unless defined $id && $id =~ /^[0-9]+$/;
	$state = &coding_run_state_load($id) unless ref $state eq 'HASH';
	return 1 unless ref $state eq 'HASH' && scalar keys %{$state};
	my $steps = ref $state->{'steps'} eq 'ARRAY' ? $state->{'steps'} : [];
	my $from = $coding_push_steps_sent{$id} // 0;
	$from = 0 if $from > scalar @{$steps};
	my @tail = $from < scalar @{$steps} ? @{$steps}[ $from .. $#{$steps} ] : ();
	if (@tail > $coding_push_delta_max) {
		@tail = @tail[ -$coding_push_delta_max .. -1 ];
		$from = scalar(@{$steps}) - scalar(@tail);
	}
	$coding_push_steps_sent{$id} = scalar @{$steps};
	my $terminal = ($state->{'state'} // '') eq 'finished' || ($state->{'state'} // '') eq 'failed';
	delete $coding_push_steps_sent{$id} if $terminal;
	# The panel's stats line (elapsed, tokens up/down, tok/s) rides the same
	# frame as the steps, so a push-driven run does not need the poll to keep it
	# current. The ledger read is cached for two seconds: the streaming sink
	# pushes far more often than the spend can move.
	my $spend = &coding_run_spend($id, 2000);
	$conversation = defined $conversation && length $conversation
		? "$conversation" : ($state->{'conversation'} // '');
	my $run_cost = &coding_tokens_cost(($spend->{'tokens_in'} || 0) + ($spend->{'tokens_out'} || 0));
	my $cost = &coding_conversation_cost($conversation);
	# The thread's whole spend, so the bar's Σ total moves on a push, not only
	# on the poll.
	my $conv_spend = &coding_conversation_spend($conversation);
	my $frame = {
		coding_run          => $id + 0,
		coding_conversation => $conversation,
		coding_seq          => ($state->{'seq'} // 0) + 0,
		coding_state        => ($state->{'state'} // ''),
		coding_updated      => ($state->{'updated'} // 0) + 0,
		coding_step_start   => $from + 0,
		coding_steps_len    => scalar @{$steps},
		coding_calls        => $spend->{'calls'},
		coding_tokens_in    => $spend->{'tokens_in'},
		coding_tokens_out   => $spend->{'tokens_out'},
		coding_tokens_cached => ($spend->{'tokens_cached'} // 0) + 0,
		coding_cache_rate   => (($spend->{'tokens_in'} // 0) > 0
			? int(100 * ($spend->{'tokens_cached'} // 0) / $spend->{'tokens_in'} + 0.5) : 0),
		coding_conversation_tokens_in  => ($conv_spend->{'tokens_in'} // 0) + 0,
		coding_conversation_tokens_out => ($conv_spend->{'tokens_out'} // 0) + 0,
		coding_run_cost     => $run_cost->{'cost'} || 0,
		coding_run_cost_currency => ($run_cost->{'cost_currency'} // ''),
		coding_run_cost_text => ($run_cost->{'cost_text'} // ''),
		coding_cost         => $cost->{'cost'} || 0,
		coding_cost_currency => ($cost->{'cost_currency'} // ''),
		coding_cost_text    => ($cost->{'cost_text'} // ''),
		coding_started      => ($state->{'started'} // 0) + 0,
		coding_finished     => ($state->{'finished'} // 0) + 0,
		coding_model_ms     => ($state->{'model_ms'} // 0) + 0,
		coding_semantic_mode => ($state->{'semantic_mode'} // ''),
		coding_tools        => &coding_tool_counts($steps),
		coding_diff         => &subs::coding_diff_tally($state->{'worktree'} // ''),
		coding_steps        => [ @tail ],
		coding_current      => (ref $state->{'current'} eq 'HASH' ? $state->{'current'} : {}),
		coding_final        => ($state->{'final'} // ''),
		coding_version      => ($state->{'version'} // ''),
		coding_error        => ($state->{'error'} // ''),
		coding_title        => ($state->{'title'} // ''),
		coding_pending_commit => (ref $state->{'pending_commit'} eq 'HASH' ? $state->{'pending_commit'} : {}),
		coding_pending_terminal => (ref $state->{'pending_terminal'} eq 'HASH' ? $state->{'pending_terminal'} : {}),
		coding_access       => ($state->{'access'} // 'sandbox'),
		coding_phase        => ($state->{'phase'} // 'write'),
		coding_stop_reason  => ($state->{'stop_reason'} // ''),
	};
	eval { &Websocket::send('server', $frame); };
	# A gateway watching this run from another machine hears this machine's
	# websocket only through the relay. The final frame goes out before the
	# subscription is dropped.
	eval { &subs::agent_host_relay($id, $frame) };
	eval { &subs::agent_host_relay_forget($id) } if $terminal;
	return 1;
}

# A Pen handoff asked the run from a room, so its answer belongs back in that
# room as well as in the IDE thread: a person who pressed "Send to Coding agent"
# should not have to open another window to learn what it said. The row is a
# plain, public message (Pen's own render seals it on the way out, exactly like
# a sense's) attributed to the Coding agent, and the live frame carries the
# envelope the mail socket already delivers. The uuid is derived from the run,
# so a retried finish updates the one bubble instead of appending a second.
# Best effort: a Pen write must never fail the run.
sub coding_pen_reply {
	my ($id, $state) = @_;
	$state = &coding_run_state_load($id) unless ref $state eq 'HASH';
	return 0 unless ref $state eq 'HASH' && scalar keys %{$state};
	my $uuid = (defined $state->{'pen_uuid'} && !ref $state->{'pen_uuid'}) ? "$state->{'pen_uuid'}" : '';
	# A handoff from before the room id rode the job still names it in the
	# conversation, so an older queued run answers too.
	if (!length $uuid) {
		my $conversation = defined $state->{'conversation'} ? "$state->{'conversation'}" : '';
		# `pen-room` is the client's fallback name when it knows no conversation;
		# there is no room to answer, so it is not one.
		$uuid = $1 if $conversation =~ /\Apen-([A-Za-z0-9_-]{1,80})\z/ && $1 ne 'room';
	}
	$uuid =~ s/[^A-Za-z0-9_-]//g;
	return 0 unless length $uuid;
	my $final = (defined $state->{'final'} && !ref $state->{'final'}) ? "$state->{'final'}" : '';
	my $error = (defined $state->{'error'} && !ref $state->{'error'}) ? "$state->{'error'}" : '';
	# The same words the IDE thread files as the run's answer, so the room and
	# the panel never disagree about what the run said.
	my $text = length $final ? $final
		: (length $error ? 'The run failed: ' . $error : 'The run finished.');
	my $now = &subs::rightNow();
	my $row = {
		uuid => substr(Digest::SHA::sha1_hex('coding-pen-reply:' . $state->{'conversation'} . ':' . $id), 0, 40),
		conversation_uuid => $uuid,
		timestamp => $now,
		server_time => $now,
		manager_file => &subs::manager_file_maker('pen'),
		person => 'coding',
		subject => 'Coding agent',
		status => 'public',
		body => $text,
		contact => 'pen',
	};
	# Upsert: a deterministic uuid means a second finish (a retry, a repaired
	# job) refreshes the bubble rather than doubling it.
	my $existing = eval { &subs::db_select('pen_messages', undef, { uuid => $row->{'uuid'} })->hash } || {};
	if (ref $existing eq 'HASH' && scalar keys %{$existing}) {
		eval { &subs::db_update('pen_messages', { body => $text, status => 'public', server_time => $now }, { uuid => $row->{'uuid'} }) };
	}
	else {
		eval { &subs::db_insert('pen_messages', $row) };
	}
	# Push the finished bubble to the windows watching Pen, the road a sense
	# answer takes. A worker with no live window still filed the row; the next
	# render draws it from the store.
	$row->{'decrypted'} = 'yes';
	my $controller = eval { &subs::c_maker() };
	my $me = eval { &subs::manager_file_maker('') } || '';
	if (ref $controller) {
		my $envelope = eval {
			$controller->render_to_string(
				template => 'mail/message',
				'm' => $row,
				'me' => $me,
			);
		};
		if (defined $envelope && length $envelope) {
			$row->{'envelope'} = $envelope;
			$row->{'type'} = 'message';
			eval { &Websocket::mail_send($row) };
		}
	}
	return 1;
}

# Run one git command with an argument list - never a shell - and hand back its
# merged output and whether it succeeded. The worktree name is sanitised below,
# but the list form means a name can never become a command even if that changes.
# A coderef, like Subtitle's private reader: the domain loader maps every public
# sub and this one is only called from this file.
our $coding_git_run = sub {
	my @args = @_;
	require IPC::Open3;
	require Symbol;
	my $fh = Symbol::gensym();
	my $in;
	my $pid = eval { IPC::Open3::open3($in, $fh, $fh, @args) };
	return ('could not start git', 0) unless $pid;
	close $in if $in;
	my $out = do { local $/; <$fh> };
	close $fh;
	waitpid($pid, 0);
	my $ok = ($? == 0) ? 1 : 0;
	$out = '' unless defined $out;
	$out =~ s/\s+/ /g;
	$out =~ s/^ //;
	$out = substr($out, 0, 300);
	return ($out, $ok);
};

# The filesystem name for one conversation's worktree: the same sanitiser the
# run record uses, so a title can never climb out of .worktrees. The fallback is
# `coding`, exactly as coding_run_current does it.
our $coding_conversation_slug = sub {
	my ($conversation) = @_;
	$conversation = 'coding' unless defined $conversation && length $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	return $conversation;
};

# The worktree one conversation writes in: ~/jawnos/.worktrees/coding-<name> on
# agent/coding-<name> from origin/working (the coding night's pattern). Two
# agents cannot share a checkout, so this is the second line of defence after
# the enqueue guard. Returns the path, or dies with a one-line reason the run
# reports. It never falls back to the primary checkout: that is the collision
# this exists to prevent.
our $coding_conversation_repo = sub {
	my ($conversation) = @_;
	my $slug = $coding_conversation_slug->($conversation);
	my $folder = &coding_conversation_folder($conversation);
	require File::Basename;
	# A folder that is not a git repository has no history to branch from, so the
	# run works in it directly. A git folder (or a subfolder of one) gets a
	# worktree from that repository, which is the collision protection.
	my ($primary, $is_git) = $coding_git_run->('git', '-C', $folder, 'rev-parse', '--show-toplevel');
	$primary = '' unless defined $primary;
	$primary =~ s/^\s+|\s+$//g;
	return $folder unless $is_git && length $primary && -d $primary;
	my $default_repo = &subs::home('~/jawnos');
	# The nightly tree branches from origin/working. Another repository has no such
	# remote convention, so its worktree starts at the commit it is on now --
	# unless the project registry names its base ref, which is then fetched
	# best-effort and used when it resolves.
	my $project = eval { &subs::coding_project_for_path($primary) } || {};
	my $project_base = (ref $project eq 'HASH') ? ($project->{'base_ref'} || '') : '';
	my $default = ($primary eq $default_repo
		|| ((($project->{'kind'} || '') eq 'jawnos') && (($project->{'path'} || '') eq $primary))) ? 1 : 0;
	my $scope = $default ? '' : '-' . substr(Digest::SHA::sha1_hex($primary), 0, 8);
	# The Android app keeps its worktrees beside the checkout
	# (~/jawnos-app/worktrees, its own AGENTS.md rule), not under .worktrees/.
	my $base = (($primary =~ m{/termux-app$}) && -d File::Basename::dirname($primary))
		? File::Basename::dirname($primary) . '/worktrees'
		: "$primary/.worktrees";
	my $path = "$base/coding-$slug$scope";
	# A worktree added earlier is reused as it is: its branch may hold work that
	# has not landed yet, and throwing it away would lose it.
	return $path if -e "$path/.git";
	unless (-d $base) {
		File::Path::make_path($base);
	}
	die "could not create the worktree folder $base\n" unless -d $base;
	my $branch = "agent/coding-$slug$scope";
	# Two jobs may start conversations at the same moment; git's own locks make
	# a concurrent `worktree add` fail, so creation waits on one small lock. A
	# read-only base just proceeds without it rather than refusing the work.
	my $lock_fh;
	if (open($lock_fh, '>>', "$base/.coding-worktree.lock")) {
		require Fcntl;
		eval { flock($lock_fh, Fcntl::LOCK_EX()) };
	}
	# Another job may have made it while this one waited.
	if (-e "$path/.git") {
		if ($lock_fh) {
			eval { flock($lock_fh, Fcntl::LOCK_UN()) };
			close $lock_fh;
		}
		return $path;
	}
	my $base_ref = 'HEAD';
	if ($default) {
		# Best effort: a fetch that cannot reach the network must not stop the run.
		$coding_git_run->('git', '-C', $primary, 'fetch', 'origin', 'working');
		$base_ref = 'origin/working';
	}
	elsif (length $project_base && $project_base ne 'HEAD') {
		my $remote_branch = $project_base;
		$remote_branch =~ s/^origin\///;
		$coding_git_run->('git', '-C', $primary, 'fetch', 'origin', $remote_branch);
		my (undef, $has_ref) = $coding_git_run->('git', '-C', $primary, 'rev-parse', '--verify', '--quiet', $project_base);
		if ($has_ref) {
			$base_ref = $project_base;
		}
		else {
			my (undef, $has_head) = $coding_git_run->('git', '-C', $primary, 'rev-parse', '--verify', 'HEAD');
			unless ($has_head) {
				if ($lock_fh) {
					eval { flock($lock_fh, Fcntl::LOCK_UN()) };
					close $lock_fh;
				}
				return $folder;
			}
		}
	}
	else {
		# A repository with no commit yet has nothing to branch from; work in it in
		# place rather than refusing the task.
		my (undef, $has_head) = $coding_git_run->('git', '-C', $primary, 'rev-parse', '--verify', 'HEAD');
		if (!$has_head) {
			if ($lock_fh) { eval { flock($lock_fh, Fcntl::LOCK_UN()) }; close $lock_fh; }
			return $folder;
		}
	}
	my (undef, $have_branch) = $coding_git_run->(
		'git', '-C', $primary, 'show-ref', '--verify', '--quiet', "refs/heads/$branch");
	my ($out, $ok);
	if ($have_branch) {
		($out, $ok) = $coding_git_run->('git', '-C', $primary, 'worktree', 'add', $path, $branch);
	}
	else {
		($out, $ok) = $coding_git_run->(
			'git', '-C', $primary, 'worktree', 'add', $path, '-b', $branch, $base_ref);
	}
	if ($lock_fh) {
		eval { flock($lock_fh, Fcntl::LOCK_UN()) };
		close $lock_fh;
	}
	unless ($ok) {
		die "could not create the worktree $path" . (length $out ? ": $out" : '') . "\n";
	}
	return $path;
};

# The Minion task. Runs in perl/Coding.pl; anything it writes for the panel is
# a state snapshot, and its one observable side effect on failure is a failed
# job plus a state row saying why.
sub coding_run_job {
	my ($job, $data) = @_;
	my $id = $job->id;
	$data = {} unless ref $data eq 'HASH';
	my $conversation = $data->{'conversation'} || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	my $task = $data->{'task'} // '';
	my $note_uuid = $data->{'note_uuid'} // '';
	$note_uuid =~ s/[^A-Za-z0-9_-]//g;
	my $pen_uuid = $data->{'pen_uuid'} // '';
	$pen_uuid =~ s/[^A-Za-z0-9_-]//g;
	# A long thread is compacted before this run's own state goes active, while
	# the queue's `queued` state is the only marker. A failure leaves the thread
	# as it was; the run still starts.
	my $auto_compact = '';
	my $prior = &Manager::coding_conversation_load($conversation);
	if (&coding_compact_wanted($prior)) {
		my $result = eval { &subs::coding_conversation_compact($conversation, { force => 1 }) };
		if (ref $result eq 'HASH' && $result->{'ok'}) {
			$auto_compact = ($result->{'before'} // 0) . ' turns into '
				. ($result->{'after'} // 0) . ' before this run started';
		}
	}
	my $access = &subs::coding_conversation_access($conversation);
	# A terse follow-up inherits this thread's last phase: keyword guessing
	# flipped write threads read-only when the person just said "go ahead".
	my $phase_key = eval { &coding_conversation_key($conversation) } // '';
	my $prev_phase = length $phase_key
		? (eval { &coding_conv_setting('coding_phase_', $phase_key) } // '') : '';
	my $phase = &subs::coding_task_phase($task, $prev_phase);
	# The wall-clock budget for this run. It starts before the worktree and
	# model setup, and a wait for the person's yes (a staged terminal or a
	# commit review) pauses it: that wait is their time, not the run's.
	my $wall_budget = &coding_run_wall_seconds();
	my $wall_start = time();
	my $wall_paused = 0;
	# Wall-clock seconds spent in a test run or a landing (exempt from the run's
	# budget: finishing the work is not surveying). Added back by $wall_left.
	my $wall_exempt = 0;
	# Seconds folded from finished cycles on a progress write, and the lifetime
	# cap across write resets (four times the cycle, the MCP thread's ceiling).
	my $wall_spent = 0;
	my $wall_lifetime = &subs::coding_run_wall_lifetime_seconds();
	# Wall-clock seconds refunded for team waits in this run, capped by
	# coding_wait_refund so a waiting leader cannot hold the run open forever.
	my $wait_exempt = 0;
	# The phase is written back below, after the model check: nothing before
	# that point may write a setting (a first write can load modules whose
	# reads the config below has not made yet).
	my $state = {
		run          => $id + 0,
		conversation => $conversation,
		task         => $task,
		state        => 'active',
		# The Minion job child this run performs in, and the start token that
		# proves the pid is still this process when a Stop arrives. The cancel
		# route kills this tree, so a Stop ends the step in flight at once.
		pid          => $$,
		pid_start    => (eval { JawnOS::Platform::Process::start_time($$) } // ''),
		steps        => [],
		access       => $access,
		phase        => $phase,
		( length $auto_compact ? ( compacted => $auto_compact ) : () ),
		semantic_mode => (eval { &coding_semantic_mode() } // ''),
		( length $note_uuid ? ( note_uuid => $note_uuid ) : () ),
		# The build this run started on. A bump does not touch it: the worker
		# keeps its build until the run ends, so the panel can tell a held run
		# from one that is simply slow. The finish overwrites it with the build
		# the run ended on, and by then nothing is waiting.
		version      => &subs::jawn_version(),
		( length $pen_uuid ? ( pen_uuid => $pen_uuid ) : () ),
		started      => &subs::rightNow(),
		updated      => &subs::rightNow(),
	};
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);

	my $wall_left = sub {
		return $wall_budget - ((time() - $wall_start) - $wall_paused - $wall_exempt);
	};
	my $wall_lifetime_left = sub {
		my $used = $wall_budget - $wall_left->();
		my $left = $wall_lifetime - ($wall_spent + ($used > 0 ? $used : 0));
		return $left > 0 ? $left : 0;
	};
	my $wall_deadline = sub {
		my $left = $wall_lifetime_left->();
		return time() + ($left > 0 ? $left : 0);
	};
	my $wall_pause = sub {
		my ($fn) = @_;
		my $t0 = Time::HiRes::time();
		my @out = eval { $fn->() };
		my $err = $@;
		$wall_paused += (Time::HiRes::time() - $t0);
		die $err if length $err;
		return wantarray ? @out : $out[0];
	};
	my $wall_stop_now = sub {
		my ($steps_ref, $text) = @_;
		$state->{'steps'} = $steps_ref if ref $steps_ref eq 'ARRAY';
		$state->{'stop_reason'} = 'wall clock';
		$state->{'updated'} = &subs::rightNow();
		&coding_run_state_save($id, $state);
		&coding_run_push($id, $conversation, $state);
		return defined $text && length $text ? $text : &subs::coding_wall_stop_text($wall_budget);
	};
	my $wall_model_opt = sub {
		return &subs::coding_wall_model_opt($_[0], $wall_deadline->());
	};

	my $final = '';
	my $error = '';
	eval {
		# This run writes only in its own worktree. Set before the model loop and
		# before any tool, so every coding_path, the review and the commit resolve
		# there; a failure to create it becomes the run's error, never a silent
		# fall back to the shared checkout.
		$subs::coding_repo_override = $coding_conversation_repo->($conversation);
		$state->{'worktree'} = $subs::coding_repo_override
			if defined $subs::coding_repo_override && length $subs::coding_repo_override;
		my $child_max = &coding_child_max_setting();
		my $child_note = $child_max > 0
			? "\nYou may use at most $child_max subagents in this run; use them only for self-contained work."
			: "\nDo not use subagents in this run.";
		my $config = &subs::coding_conversation_config($conversation);
		my $model = $config->{'model'} // '';
		my $fallback = $config->{'fallback'} // '';
		my $thinking = &subs::coding_conversation_thinking($config);
		die "No Coding model is set (Configure \x{2192} Platform).\n" unless length $model;
		$state->{'model'} = $model;
		# This thread's privacy scope: one stable id shared with its subagents
		# and tool calls, so the sealed placeholder vault keeps the same tokens
		# across calls and across processes.
		my $privacy_scope = &coding_privacy_scope($conversation);
		my $claim_agent = &coding_claim_agent($privacy_scope);
		my $claim_common = eval {
			&subs::claim_message_common_dir(
				defined $subs::coding_repo_override && length $subs::coding_repo_override
					? $subs::coding_repo_override : &subs::coding_repo());
		} // '';
		# This thread's identity line: its agent id, chosen human-readable name (or
		# how to pick one) and the active names, shown beside the clock so it does
		# not duplicate another agent. Subagents inherit the same line.
		my $agent_line = eval { &subs::coding_agent_line($privacy_scope, $claim_common) } // '';
		my $claim_cache = {};
		# The claim lease: every turn and every long tool wait refreshes the
		# pulse of the claim this thread holds, so a crashed or disconnected run
		# stops pulsing and its claim goes stale at the lease instead of the 12h
		# hard TTL. Throttled to 20s; a no-op when the thread holds no claim.
		my $claim_pulse_at = 0;
		my $claim_pulse = sub {
			my ($what) = @_;
			return 0 unless length $claim_common && length $claim_agent;
			my $now = time();
			return 0 if $claim_pulse_at > 0 && $now - $claim_pulse_at < 20;
			$claim_pulse_at = $now;
			my $ok = 0;
			if (($_subs_provides->('claim_pulse_touch'))) {
				my $r = eval { &subs::claim_pulse_touch($claim_common, agent => $claim_agent,
					tool => (defined $what && length $what ? $what : 'coding')) };
				$ok = ref $r eq 'HASH' && $r->{'ok'} ? 1 : 0;
			}
			# The same life sign extends the team assignments this Coding agent
			# holds, so a worker in a long turn is not reaped as lost while its
			# 300 s assignment lease counts down mid-job.
			unless (($_subs_provides->('agent_team_extend_agent_leases'))) {
				eval { require "$claim_common/../lib/JawnOS/Domain/AgentTeams.pm"; 1 };
			}
			if (($_subs_provides->('agent_team_extend_agent_leases'))) {
				eval { &subs::agent_team_extend_agent_leases($claim_common, $claim_agent,
					tool => (defined $what && length $what ? $what : 'coding')) };
			}
			return $ok;
		};
		# The prior thread tells us whether this is a first ask or a follow-up. A
		# follow-up already has the context, so the new hint is for a vague first
		# ask; the carried window below decides if the prior hint stays.
		my $remembered = &Manager::coding_conversation_load($conversation);
		my $turns = ref $remembered eq 'ARRAY' ? scalar @$remembered : 0;
		# The store keeps up to 200 turns; the prompt only needs the recent thread,
		# so an old conversation cannot grow the model call without bound. A
		# carried window already holds the thread it was captured from.
		# A follow-up run starts from the previous run's carried window, not
		# from the thread alone: its prompt then extends the last request byte
		# for byte, so the provider's prefix cache reaches the prior pass and
		# the observations that pass gathered stay in the prompt. A compaction,
		# a forgotten thread, or a window too far behind falls back to the
		# recent thread. Read it before the system prompt, so a follow-up can
		# carry the prior pass's system hint too.
		my $carried = eval { &subs::agent_store_window_load($conversation) };
		my ($thread_lines, $window_turns, $window_used) = &coding_thread_lines($carried, $remembered, $task);
		# The system prompt is built once for the run. Its only changing line used
		# to be the clock; that moved to the instruction beside the history, so the
		# prefix every turn sends is byte-identical and a provider can cache it.
		#
		# The full protocols ride every call. A digest after the first call saved
		# tokens on paper, but changing the head mid-run made the provider re-read
		# the whole prefix; a stable head is append-only from call one, which is the
		# cheaper trade now that the file is cached.
		my $system_full = &Manager::coding_system_prompt($conversation, { phase => $phase }) . $child_note;
		# Automatic retrieval: the prompt switch is separate from the semantic
		# tool, and code_index_context self-gates on it. An empty block (off, no
		# index, no match) leaves the prompt unchanged. When a carried window is
		# used, the follow-up reuses the hint that window's system prompt carried:
		# dropping it would change the head on the boundary call and miss the
		# whole carried prefix the window was saved to hit.
		my $semantic_hint = '';
		if (eval { &subs::coding_semantic_hint_wanted($task, $turns) }) {
			my $hint = eval { &subs::code_index_context($task, { repo => $subs::coding_repo_override, limit => 4 }) };
			$semantic_hint = $hint if defined $hint && !ref $hint && length $hint;
		}
		elsif ($window_used && ref $carried eq 'HASH'
			&& defined $carried->{'system_hint'} && !ref $carried->{'system_hint'}
			&& length $carried->{'system_hint'}) {
			$semantic_hint = $carried->{'system_hint'};
		}
		$system_full .= "\n" . $semantic_hint if length $semantic_hint;
		# The window is sized to the role's context. The system prompt and the
		# output budget are spent from num_ctx too, so only what is left may
		# carry the history; the full prompt is what it is sized against
		# because the first call sends that. A model whose window this house
		# cannot know keeps the fixed fallback. A known window carries the whole
		# run append-only, the way OpenCode and Zed send a conversation: the
		# provider's prefix cache makes the full history cheaper than a truncated
		# one that misses the cache, and compaction waits for a real overflow.
		my $window_cap = &coding_window_cap_for($model, length $system_full, $thinking);
		my $window_keep_from = 0;
		# The history text the last call sent. The pass hands it to the next run
		# in this thread, so its observations (and the provider's cache) survive.
		my $history_sent = '';
		# The same window as its logical records; see agent_store_window_save.
		my $history_lines;
		# The thinking level of that same call. The window keeps it so the next
		# pass can start in the same provider cache slot instead of flipping.
		my $history_thinking = '';
		my @lines = @{$thread_lines};
		# The ask joins the thread before the model runs, not only at the end: a
		# worker that dies mid-run (a reboot, a kill) must leave the task visible
		# to another device, and the rail must list a new conversation while it is
		# still going. The final save appends the answer to these same turns.
		push @{$remembered}, { role => 'user', content => $task, run_id => $id };
		&Manager::coding_conversation_save($conversation, $remembered);
		# Naming is a model call, and a run must not die before its first turn
		# because a title could not be made. The turns are already durable; the
		# final note retries the name when the run ends.
		eval { &Manager::agent_registry_note('coding', $conversation, $remembered) };
		my %touched;
		# A conversation worktree can already hold a previous run's uncommitted
		# files; they belong to this conversation, so the verifier, the review
		# and the commit see them. A linked worktree only (its .git is a file):
		# the primary checkout and a person's own repo keep their WIP out.
		if (defined $subs::coding_repo_override && length $subs::coding_repo_override
			&& -f "$subs::coding_repo_override/.git") {
			%touched = %{ &coding_worktree_touched($subs::coding_repo_override) };
		}
		my @steps;
		if (length $auto_compact) {
			push @steps, {
				action      => { action => 'compact' },
				observation => "Compacted the earlier thread into a handoff note ($auto_compact).",
			};
		}
		my $master = $ENV{JAWNOS_MASTER_PID} || 0;
		my $tries = 0;
		# The cycle's own turn count (reset by a progress write, like the MCP
		# survey cycle) and the lifetime cap across resets.
		my $cycle_turns = 0;
		my $turn_lifetime = &subs::coding_run_turn_lifetime();
		my $cycle_refused_streak = 0;
		# Consecutive turns that only read (or checked) since the last write.
		# Past the survey budget the instruction says to write, and a read-only
		# reply is refused rather than executed.
		my $read_streak = 0;
		my $last_action;
		my %think_state;
		my $last_call_thinking;
		my $last_window_elided = 0;
		# Keep the run's stable prefix (system + the history the last call sent)
		# beside the turn loop: a long command, a review wait, or a tool that runs
		# another model can leave the KV/prefix cache cold before the next turn.
		# The ping replays that prefix with a tiny tail, throttled by last_warm.
		my ($keep_system, $keep_history, $keep_thinking) = ($system_full, '', '');
		my $last_warm = Time::HiRes::time();
		# The provider's own ping interval (0 disables pings for this provider).
		my $ping_seconds = eval { &subs::ai_model_ping_seconds($model) };
		$ping_seconds = $coding_ping_seconds
			unless defined $ping_seconds && $ping_seconds =~ /^\d+$/;
		my $ping_run = sub {
			my ($why, $force) = @_;
			$why = defined $why && !ref $why ? "$why" : '';
			# The long tool wait calls this tick every loop; pulsing the claim
			# here is what keeps a long test suite's lease alive without a model
			# call (the model ping below stays disabled when its interval is 0).
			$claim_pulse->(length $why ? "long:$why" : 'long');
			return 0 if $ping_seconds <= 0;
			return 0 unless length $keep_history || length $keep_system;
			my $now = Time::HiRes::time();
			return 0 if !$force && !&coding_ping_due($last_warm, $now, $ping_seconds);
			$last_warm = $now;
			return &coding_model_ping($model, $keep_system, $keep_history, $keep_thinking,
				{ run => $id, why => $why, privacy_scope => $privacy_scope });
		};
		# The carried window also carries the level its last call ran at: start
		# this pass in that slot, so its first request extends the predecessor in
		# both bytes and options. One log line names the slot, so a boundary that
		# still misses can be told from an eviction.
		if ($window_used && ref $carried eq 'HASH') {
			$think_state{'first'} = $carried->{'thinking'}
				if exists $carried->{'thinking'} && defined $carried->{'thinking'}
					&& !ref $carried->{'thinking'};
			eval { &subs::log_writer('coding run ' . $id . ': pass window of run '
				. ($carried->{'run'} // '?') . ' continues in thinking slot '
				. (length($carried->{'thinking'} // '') ? $carried->{'thinking'} : 'none')) };
		}
		my $survey_refusals = 0;
		# Consecutive replies with no usable JSON action (empty or cut off).
		# The third in a row ends the run; the second forces thinking off,
		# because reasoning can eat the output budget and cut the JSON.
		my $parse_fail_streak = 0;
		my $force_no_thinking = 0;
		my ($batch_bounced, $batch_seen) = (0, 0);
		# The lookup state is per run: %lookup_state is the bounce's own memory
		# ({once, "name:X"}), %located_name the names that have been through
		# locate. They replace the old once-per-run flag, which one locate
		# satisfied before a hundred greps.
		my %lookup_state;
		my %located_name;
		# Refused verbs per run, so a second refusal of the same tool ends the
		# run instead of being retried.
		my %refused_verb;
		# The turns that staged something for the person's yes. Their steps stay
		# verbatim in the model window while the cap allows: a pending yes is
		# answered against the action that asked, and a one-line summary would
		# not carry the command.
		my %staged_turn;
		# The trim is logged once per run: a run that keeps eliding would
		# otherwise write the same line every turn.
		my $window_logged = 0;
		# The live answer is for the wait, not for the record: each turn starts
		# it empty, the sink below rewrites `current` while the model writes, and
		# the step that follows replaces it.
		my ($live_text, $live_reasoning, $last_live) = ('', '', undef);
		my $live_tail = sub {
			my $text = defined $_[0] ? "$_[0]" : '';
			return $text if length($text) <= $coding_live_bytes;
			return '…' . substr($text, -$coding_live_bytes);
		};
		my $turn_max = &coding_run_turn_max();
		my ($survey_soft, $survey_hard) = &coding_survey_limits($conversation);
		if (length $phase_key) {
			eval {
				&subs::setting_setter({
					app => '__president', setting => 'coding_phase_' . $phase_key,
					value => $phase, device => 'all',
				});
			};
		}
		while (1) {
			# The master owns this process. If it was SIGKILLed, there is
			# nobody left to report to; stop between steps rather than keep
			# changing the tree for a house that is gone.
			if ($master && !kill(0, $master)) { $error = 'the master that owns this worker is gone'; last; }
			# The lifetime cap across write resets (four times the cycle, the
			# MCP thread's ceiling): a spent lifetime ends the run; a spent
			# cycle only closes reads and lets a changed write reset it.
			if ($wall_lifetime_left->() <= 0) {
				$error = $wall_stop_now->(\@steps, &subs::coding_wall_lifetime_stop_text($wall_lifetime));
				last;
			}
			if ($tries >= $turn_lifetime) {
				$error = &subs::coding_turn_lifetime_stop_text($turn_lifetime);
				last;
			}
			$tries++;
			$cycle_turns++;
			$claim_pulse->('turn');
			if (&coding_run_cancel_requested($id)) { $final = 'Stopped at your request.'; last; }
			my $fresh = &coding_run_state_load($id);
			# A steer waits for the step to finish, then joins the conversation
			# as a user turn: the model reads it on its next call and the run
			# keeps its place instead of starting over. @lines is the history
			# the next request sends, so appending here is what a turn does.
			if (ref $fresh->{'steer'} eq 'ARRAY' && @{$fresh->{'steer'}}) {
				my @notes = @{$fresh->{'steer'}};
				$fresh->{'steer'} = [];
				# the local copy is cleared too, so a later save of $state does
				# not put these notes back and have the run read them twice
				$state->{'steer'} = [];
				foreach my $note (@notes) {
					my $word = ref $note eq 'HASH' ? ($note->{'text'} // '') : "$note";
					next unless length $word;
					push @lines, 'USER: ' . $word;
					push @lines, 'INSTRUCTION: That message arrived while you were working. Read it, change what you are doing to match it, and carry on the same task in this run; do not start over.';
					$state->{'steers'} = ($state->{'steers'} || 0) + 1;
				}
				&coding_run_state_save($id, $fresh);
				&coding_run_push($id, $conversation, $fresh);
			}
			# What the poller shows while the model is answering.
			$live_text = '';
			$live_reasoning = '';
			$last_live = undef;
			my %live_started;
			my $sink = sub {
				my ($kind, $piece) = @_;
				return unless defined $piece && length $piece;
				my $what = (($kind // 'text') eq 'reasoning') ? 'reasoning' : 'text';
				if ($what eq 'reasoning') { $live_reasoning .= $piece }
				else { $live_text .= $piece }
				# The first slice of each half shows at once; after that the live
				# save/push is held to one every two seconds, because each one
				# rewrites the whole state (steps included) and the panel only
				# needs the line to move.
				my $first = !$live_started{$what}++;
				my $now = &subs::rightNow();
				return if !$first && defined $last_live && ($now - $last_live) < 2000;
				$last_live = $now;
				$state->{'current'} = {
					state          => 'thinking',
					live_text      => $live_tail->($live_text),
					live_reasoning => $live_tail->($live_reasoning),
					at             => $now,
				};
				$state->{'updated'} = $now;
				&coding_run_state_save($id, $state);
				&coding_run_push($id, $conversation, $state);
			};
			my $empty_retry = 0;
			my $parse_retry = 0;
			$state->{'current'} = { state => 'thinking', at => &subs::rightNow() };
			$state->{'updated'} = &subs::rightNow();
			&coding_run_state_save($id, $state);
			&coding_run_push($id, $conversation, $state);
			# History and the reply instruction are two messages on purpose: the
			# history grows only at its tail each turn, so it is a strict prefix of
			# the next turn's request and the provider's cache reaches it. The
			# instruction carries the clock and stays outside that prefix.
			#
			# A model call is timed as it is made: the stats line reads output
			# tokens against this time, so tok/s is generation speed rather than
			# the whole run's wall clock (which includes tools and review waits).
			my $timed_model = sub {
				my $t0 = Time::HiRes::time();
				my ($p, $e) = &subs::ai_chat_parts_with_fallback(@_);
				$last_warm = Time::HiRes::time();
				$state->{'model_ms'} = ($state->{'model_ms'} || 0)
					+ int((Time::HiRes::time() - $t0) * 1000);
				return ($p, $e);
			};
			# The window is rebuilt at each call so a retry's INSTRUCTION is in
			# it, the same way the old whole-stream send behaved. Nothing durable
			# is dropped: @lines and the state's steps keep the run entire.
			#
			# One trim is counted per turn, not per call: a turn can call the
			# model three times (an empty retry, a parse retry) and counting
			# each would triple what the same history saved, while the first
			# call is the one the turn's history actually cost.
			my $window_counted = 0;
			my $window_now = sub {
				my $w = &coding_model_window(\@lines, { protect => [ keys %staged_turn ], cap => $window_cap, keep_from => $window_keep_from });
				$window_keep_from = $w->{'keep_from'} if defined $w->{'keep_from'};
				$history_sent = $w->{'text'};
				$history_lines = $w->{'lines'} if ref $w->{'lines'} eq 'ARRAY';
				if ($w->{'trimmed'} && !$window_counted++) {
					$state->{'window_trim'} = &coding_window_trim_note(
						$state->{'window_trim'}, $w->{'full_chars'}, $w->{'chars'});
					$state->{'updated'} = &subs::rightNow();
					&coding_run_state_save($id, $state);
				}
				if ($w->{'trimmed'} && !$window_logged) {
					$window_logged = 1;
					eval { &subs::log_writer('coding run ' . $id . ': model window trimmed to '
						. $w->{'chars'} . ' of ' . $w->{'steps'} . ' steps ('
						. $w->{'elided'} . ' elided'
						. ($w->{'omitted'} ? ', ' . $w->{'omitted'} . ' omitted' : '')
						. ($w->{'capped'} ? ', capped' : '')
						. '); the run record keeps every step') };
				}
				return $w;
			};
			my $system = $system_full;
			my $survey_note = &coding_survey_note($read_streak, $survey_soft, $survey_hard);
			my $turn_thinking = &coding_thinking_for_turn($thinking, $last_action, $read_streak, $survey_soft, \%think_state);
			# After two unusable replies, reasoning may be what cut the JSON:
			# spend no more of the output budget on it.
			$turn_thinking = '' if $force_no_thinking;
			$history_thinking = $turn_thinking;
			my $call_win = $window_now->();
			$keep_system = $system;
			$keep_history = $call_win->{'text'};
			$keep_thinking = $turn_thinking;
			# Why this call is expected to hit or miss the prefix cache. It rides
			# the call options and is only logged when the reported hit is poor,
			# so a residual miss can be told from an eviction without another run.
			my $cache_note;
			if ($tries == 1) {
				$cache_note = $window_used
					? 'continuation first call, slot ' . (length $history_thinking ? $history_thinking : 'none')
					: 'new conversation first call';
			}
			elsif (defined $last_call_thinking && $turn_thinking ne $last_call_thinking) {
				$cache_note = 'thinking slot change (' . (length $last_call_thinking ? $last_call_thinking : 'none')
					. ' -> ' . (length $turn_thinking ? $turn_thinking : 'none') . ')';
			}
			elsif (($call_win->{'elided'} // 0) > $last_window_elided) {
				$cache_note = 'window compacted';
			}
			else {
				$cache_note = 'next turn';
			}
			$last_call_thinking = $turn_thinking;
			$last_window_elided = $call_win->{'elided'} // 0;
			my ($parts, $err) = $timed_model->(
				$model, $fallback,
				[ { role => 'system', content => $system },
				  { role => 'user', content => $call_win->{'text'} },
				  { role => 'user', content => (length $survey_note ? $survey_note . "\n\n" : '') . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, cat, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($cycle_turns, $turn_max, $tries, $turn_lifetime) . "\n" . &coding_wall_note($wall_left->(), $wall_budget, $wall_lifetime_left->(), $wall_lifetime) . "\n" . &coding_time_line() . (length $agent_line ? "\n" . $agent_line : '') } ],
				$turn_thinking, 'coding_assistant', $wall_model_opt->({ on_delta => $sink, run => $id, json => 1, cache_note => $cache_note, privacy_scope => $privacy_scope })
			);
			my $text = &subs::ai_parts_text($parts, 'text');
			my $reasoning = &subs::ai_parts_text($parts, 'reasoning');
			# A thinking model can spend the turn on its reasoning and return no
			# text. One retry with thinking forced off gives it the chance to land
			# the JSON action; the first answer's reasoning is kept for the panel.
			my $first_reasoning = $reasoning;
			if (($err || !defined $text || !length $text) && !$empty_retry) {
				if ($wall_left->() <= 0) { $error = $wall_stop_now->(\@steps); last; }
				$empty_retry = 1;
				push @lines, 'INSTRUCTION: The previous reply contained no JSON action. Reply with the single next JSON action object now, and nothing else.';
				$history_thinking = '';
				$last_call_thinking = '';
				my $retry_win = $window_now->();
				$keep_system = $system;
				$keep_history = $retry_win->{'text'};
				$keep_thinking = '';
				($parts, $err) = $timed_model->(
					$model, $fallback,
					[ { role => 'system', content => $system },
					  { role => 'user', content => $retry_win->{'text'} },
					  { role => 'user', content => (length $survey_note ? $survey_note . "\n\n" : '') . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, cat, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($cycle_turns, $turn_max, $tries, $turn_lifetime) . "\n" . &coding_wall_note($wall_left->(), $wall_budget, $wall_lifetime_left->(), $wall_lifetime) . "\n" . &coding_time_line() . (length $agent_line ? "\n" . $agent_line : '') } ],
					'', 'coding_assistant', $wall_model_opt->({ on_delta => $sink, run => $id, json => 1, num_predict => 16384, cache_note => 'retry (thinking off, raised output)', privacy_scope => $privacy_scope })
				);
				$text = &subs::ai_parts_text($parts, 'text');
				$reasoning = &subs::ai_parts_text($parts, 'reasoning');
				$reasoning = $first_reasoning if !length $reasoning;
			}
			if ($err || !defined $text || !length $text) {
				if ($wall_left->() <= 0) { $error = $wall_stop_now->(\@steps); last; }
				$error = $err || 'the model returned nothing';
				my $failed = { action => { action => 'error' }, observation => $error };
				$failed->{'reasoning'} = &coding_reasoning_view($reasoning) if length $reasoning;
				push @steps, $failed;
				my $why = "Your reply contained no JSON action, so no action ran ($error). Reply with the single next JSON action object now, and nothing else.";
				push @lines, 'ACTION: ' . (defined $text ? $text : '');
				push @lines, 'OBSERVATION: ' . $why;
				$parse_fail_streak++;
				$force_no_thinking = 1 if $parse_fail_streak >= 2;
				# Three unusable replies in a row end the run, like the
				# survey-refusal stop: by the third, thinking was already
				# forced off, so another turn would only spend the budget.
				if ($parse_fail_streak >= 3) {
					$state->{'steps'} = \@steps;
					$state->{'stop_reason'} = 'incomplete JSON action three times in a row';
					$state->{'updated'} = &subs::rightNow();
					&coding_run_state_save($id, $state);
					&coding_run_push($id, $conversation, $state);
					$final = 'I stopped: the model repeatedly returned an incomplete JSON action, so no further action ran. The work so far is in the handoff below.';
					$error = '';
					last;
				}
				if ($tries < $turn_max) {
					$state->{'current'} = { state => 'thinking', at => &subs::rightNow() };
					$state->{'updated'} = &subs::rightNow();
					&coding_run_state_save($id, $state);
					&coding_run_push($id, $conversation, $state);
					next;
				}
				last;
			}
			my $action = &coding_parse_action($text);
			# A reply that is an attempted action but is cut off (a provider output
			# limit, a dropped stream) is not a final answer. Retry once with thinking
			# off, a terse instruction and the raised 16384-token output budget
			# (num_predict above, honoured by every provider in ai_chat_raw), so
			# the retry is not cut off at the same ceiling; if it still does not
			# parse, record an error rather than saving the fragment as the answer.
			if (!$action && !$parse_retry && &coding_looks_like_action($text)) {
				if ($wall_left->() <= 0) { $error = $wall_stop_now->(\@steps); last; }
				$parse_retry = 1;
				push @lines, 'INSTRUCTION: Your previous reply was not one complete JSON action object. Do not use XML or tool-call tags. Reply with exactly one complete action object (a batch of read-only actions counts as one), on one line, and nothing else.';
				$history_thinking = '';
				$last_call_thinking = '';
				my $retry_win = $window_now->();
				$keep_system = $system;
				$keep_history = $retry_win->{'text'};
				$keep_thinking = '';
				($parts, $err) = $timed_model->(
					$model, $fallback,
					[ { role => 'system', content => $system },
					  { role => 'user', content => $retry_win->{'text'} },
					  { role => 'user', content => (length $survey_note ? $survey_note . "\n\n" : '') . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, cat, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($cycle_turns, $turn_max, $tries, $turn_lifetime) . "\n" . &coding_wall_note($wall_left->(), $wall_budget, $wall_lifetime_left->(), $wall_lifetime) . "\n" . &coding_time_line() . (length $agent_line ? "\n" . $agent_line : '') } ],
					'', 'coding_assistant', $wall_model_opt->({ on_delta => $sink, run => $id, json => 1, num_predict => 16384, cache_note => 'retry (thinking off, raised output)', privacy_scope => $privacy_scope })
				);
				$text = &subs::ai_parts_text($parts, 'text');
				$reasoning = &subs::ai_parts_text($parts, 'reasoning');
				$reasoning = $first_reasoning if !length $reasoning;
				$action = &coding_parse_action($text) unless $err || !defined $text || !length $text;
			}
			unless ($action) {
				# Invalid JSON does not stop the thread at once: the reply goes
				# into the history, the agent is told what was wrong, and the
				# loop gives it another turn to send one correct action object.
				# But three in a row (the second already forced thinking off,
				# since reasoning can eat the output budget and cut the JSON)
				# end the run gracefully instead of burning the whole budget.
				if (&coding_looks_like_action($text)) {
					$error = $err || 'the model returned an incomplete JSON action';
					my $why = "Your reply was not valid JSON, so no action ran ($error). Reply with exactly one complete action object (a batch of read-only actions counts as one), on one line, and nothing else.";
					my $failed = { action => { action => 'error' }, observation => $why };
					$failed->{'reasoning'} = &coding_reasoning_view($reasoning) if length $reasoning;
					push @steps, $failed;
					push @lines, 'ACTION: ' . $text;
					push @lines, 'OBSERVATION: ' . $why;
					$parse_fail_streak++;
					$force_no_thinking = 1 if $parse_fail_streak >= 2;
					if ($parse_fail_streak >= 3) {
						$state->{'steps'} = \@steps;
						$state->{'stop_reason'} = 'incomplete JSON action three times in a row';
						$state->{'updated'} = &subs::rightNow();
						&coding_run_state_save($id, $state);
						&coding_run_push($id, $conversation, $state);
						$final = 'I stopped: the model repeatedly returned an incomplete JSON action, so no further action ran. The work so far is in the handoff below.';
						$error = '';
						last;
					}
					if ($tries < $turn_max) {
						$state->{'current'} = { state => 'thinking', at => &subs::rightNow() };
						$state->{'updated'} = &subs::rightNow();
						&coding_run_state_save($id, $state);
						&coding_run_push($id, $conversation, $state);
						next;
					}
				}
				else { $final = $text; }
				last;
			}
			# A parsed action clears any earlier failure: a stale $error must
			# not land in the state when the run later finishes cleanly.
			$error = '';
			$parse_fail_streak = 0;
			$force_no_thinking = 0;
			# Past the cycle budget a write-phase run may only write (which resets
			# the cycle), answer or take an exempt test/land/wait; a look is
			# refused below the way the MCP thread's hard survey limit refuses
			# reads. A non-write task stops at its cycle as before.
			my $verb_wall = $action->{'action'} // '';
			my $cycle_spent = ($wall_left->() <= 0 || $cycle_turns > $turn_max) ? 1 : 0;
			if ($cycle_spent && $phase ne 'write' && $verb_wall ne 'say' && $verb_wall ne 'done') {
				$error = $wall_stop_now->(\@steps);
				last;
			}
			# A Stop pressed while the model was thinking must not be erased by
			# the save at the foot of this turn. The durable flag is checked, not
			# only this snapshot's copy.
			if (&coding_run_cancel_requested($id)) { $final = 'Stopped at your request.'; last; }
			# The turn is over; the live line must not linger on the step that
			# replaces it. The step keeps the reasoning the way it always has.
			if (ref $state->{'current'} eq 'HASH') {
				delete $state->{'current'}{'live_text'};
				delete $state->{'current'}{'live_reasoning'};
			}
			# What the poller shows while the tool is running.
			$state->{'current'} = { state => 'acting', action => $action, at => &subs::rightNow() };
			$state->{'updated'} = &subs::rightNow();
			&coding_run_state_save($id, $state);
			&coding_run_push($id, $conversation, $state);
			my $obs;
			my @children;
			my @batch_steps;
			my $stop_after = '';
			# Set when the person said yes to a staged terminal command, so the
			# step's audit record says it was approved rather than run silently.
			my $terminal_confirmed = 0;
			# How long the tool ran, for the frame's foot. Each batch item carries
			# its own time; a single action (or a subagent batch) uses the whole
			# block's.
			my $tool_t0 = Time::HiRes::time();
			# Only the tools this run offers may be used. A name outside the
			# list is refused for the step with the allowed verbs named, and the
			# same refusal twice ends the run instead of looping: the model is
			# told to answer with done rather than ask again.
			my ($gate_ok, $gate_verb, $gate_text) = &subs::coding_tool_gate($action, $access, $phase);
			my $gated = $gate_ok ? 0 : 1;
			# A write task that has spent its survey budget gets no more looks.
			# The refusal is the turn's observation, so the next instruction
			# says to write; a patch or write resets the budget at the foot.
			my $survey_refused = '';
			if (!$gated && $phase eq 'write' && $read_streak >= $survey_hard
				&& &coding_action_read_only($action)) {
				$survey_refused = "refused: the survey budget is spent ($read_streak turns without a write). Read-only actions (including terminal) are closed for this task; write or patch with what you have, or reply done and say what is still missing.";
			}
			# A spent cycle refuses looks the way the MCP hard limit does; a
			# progress write, a final answer and an exempt test/land/wait still run.
			my $budget_refused = '';
			if (!$gated && $phase eq 'write' && $cycle_spent && !&subs::coding_action_cycle_ok($action)) {
				$budget_refused = &subs::coding_cycle_refusal($cycle_turns, $turn_max, $wall_left->(), $wall_budget);
			}
			my $refused_step_verb = '';
			my $stopped_verb = '';
			if ($gated) {
				$refused_step_verb = $gate_verb;
				$obs = $gate_text;
				$stopped_verb = $gate_verb if &subs::coding_tool_gate_record(\%refused_verb, $gate_verb);
				$state->{'refused_tools'} = { %refused_verb };
				$state->{'updated'} = &subs::rightNow();
			}
			if ($gated) { }
			elsif (length $budget_refused) { $obs = $budget_refused; }
			elsif (length $survey_refused) { $obs = $survey_refused; }
			elsif (($action->{'action'} // '') eq 'agent') {
				my @tasks = &coding_action_tasks($action);
				# A reply with two hundred tasks must not fill the run state: keep
				# only what the run could ever start, and say what was not tried.
				my $extra = 0;
				if (scalar @tasks > $child_max + 1) {
					$extra = scalar(@tasks) - ($child_max + 1);
					@tasks = @tasks[ 0 .. $child_max ];
				}
				my $children = $state->{'children'} // 0;
				# Only the tasks the run has room for may start; the rest are told
				# why, rather than dropped without a word.
				my (@run, @over);
				foreach my $t ( @tasks ) {
					if (&coding_child_limit_ok(0, $children + scalar(@run), $child_max)) { push @run, $t }
					else { push @over, $t }
				}
				# A batch that cannot run whole runs not at all: half the work done,
				# with no way to tell which half, is worse than a plain refusal.
				my $clash = &coding_child_batch_clash(\@run);
				if (length $clash) {
					push @children, &coding_child_refused($_, $clash) foreach @run;
					@run = ();
				}
				if (@run) {
					$state->{'children'} = $children + scalar(@run);
					my $batch_total = scalar @run;
					my @progress;
					# A batch is work in progress, not one silent action: the panel is
					# told how many are running, how many have finished, and what each
					# finished one said.
					$state->{'current'} = { state => 'subagents', total => $batch_total, done => 0, children => [], at => &subs::rightNow() }
						if $batch_total > 1;
					&coding_run_state_save($id, $state);
					&coding_run_push($id, $conversation, $state);
					my $batch = &coding_run_subagents(\@run, {
						model        => $model,
						fallback     => $fallback,
						thinking     => $thinking,
						parent_task  => $task,
						depth        => 0,
						tree_left    => $coding_child_tree_max,
						count        => $children,
						max          => $child_max,
						run          => $id,
						privacy_scope => $privacy_scope,
						agent_line   => $agent_line,
						wall_deadline => $wall_deadline->(),
						wall_budget  => $wall_budget,
						conversation => $conversation,
						phase        => $phase,
						system       => $system_full,
						state        => $state,
						on_child    => sub {
							my ($r, $slot) = @_;
							my $failed = (($r->{'error'} // '') ne '') ? 1 : 0;
							my $said = $failed ? 'failed: ' . $r->{'error'}
								: (length($r->{'final'} // '') ? $r->{'final'} : 'done');
							my $where = defined $slot ? $slot : scalar(@progress);
							$progress[$where] = {
								slot    => $where,
								task    => substr(($r->{'task'} // ''), 0, 120),
								name    => ($r->{'name'} // &coding_child_name(($r->{'task'} // ''), $where)),
								model   => ($r->{'model'} // $model),
								started => ($r->{'started'} // 0),
								ms      => ($r->{'ms'} // 0),
								state   => $failed ? 'failed' : 'done',
								said    => substr($said, 0, 160),
								ok      => $failed ? 0 : 1,
							};
							# Keep the live rows of the children still working; only this
							# slot becomes its finished summary.
							my $cur = ref $state->{'current'} eq 'HASH' ? $state->{'current'} : {};
							my %kids;
							foreach my $k ( ref $cur->{'children'} eq 'ARRAY' ? @{ $cur->{'children'} } : () ) {
								next unless ref $k eq 'HASH' && defined $k->{'slot'};
								$kids{ $k->{'slot'} } = $k;
							}
							$kids{$where} = $progress[$where];
							my @kids = map { $kids{$_} } sort { $a <=> $b } keys %kids;
							$state->{'current'} = {
								state    => 'subagents',
								total    => $batch_total,
								done     => scalar(grep { defined } @progress),
								children => [ @kids ],
								at       => &subs::rightNow(),
							};
							$state->{'updated'} = &subs::rightNow();
							&coding_run_state_save($id, $state);
							&coding_run_push($id, $conversation, $state);
						},
					});
					push @children, @{ $batch->{'records'} };
					$stop_after = $batch->{'stopped'} if length $batch->{'stopped'};
				}
				push @children, &coding_child_refused($_, "this run has already used its $child_max subagents") foreach @over;
				push @children, &coding_child_refused({ task => '' }, "$extra more tasks were not attempted") if $extra;
				$obs = join("\n", map { &coding_child_line($_) } @children);
				$obs = 'no task to run' unless length $obs;
				# A subagent's writes are the parent's to commit, and its model
				# time joins the run's so tok/s counts the whole run's work.
				foreach my $r ( @children ) {
					$state->{'model_ms'} = ($state->{'model_ms'} || 0) + ($r->{'model_ms'} // 0);
					foreach my $f ( ref $r->{'touched'} eq 'ARRAY' ? @{ $r->{'touched'} } : () ) { $touched{$f} = 1; }
				}
			}
			elsif (defined $action->{'actions'}) {
				# Independent actions in one reply: run them here, in order, in
				# this turn, and hand the answers back together. Validation is
				# all-or-nothing before anything runs (an unbatchable verb
				# refuses the whole batch), and a refused item after writes
				# rolls those writes back from the pre-batch snapshot.
				my ($batch_list, $batch_err) = &coding_batch_validate($action, 0, \%located_name, $access);
				if (defined $batch_err) {
					$obs = 'refused: ' . $batch_err;
				}
				else {
					my @items;
					my $batch_stop = '';
					my $batch_backup = &coding_batch_snapshot($batch_list);
					my %touched_before = %touched;
					foreach my $batch_idx (0 .. $#{$batch_list}) {
						my $sub = $batch_list->[$batch_idx];
						my $item_t0 = Time::HiRes::time();
						my $sobs;
						if (length $batch_stop) {
							$sobs = 'refused: not run - an earlier command in this batch stopped (' . $batch_stop . ')';
						}
						elsif (($sub->{'action'} // '') eq 'terminal' && $access eq 'guard') {
							# Batched commands go through the same staging a lone
							# terminal action does: destructive ones wait for a yes
							# unless the thread auto-approves, then run confirmed.
							my $bwhy = &subs::coding_terminal_destructive($sub->{'command'} // '');
							if (length $bwhy && &coding_conversation_auto_approve($conversation)) {
								$sobs = &Manager::coding_execute(undef, $sub, \%touched, { access => $access, run => $id, confirmed => 1, ping => $ping_run, privacy_scope => $privacy_scope, wall_deadline => $wall_deadline->() });
							}
							elsif (length $bwhy) {
								$staged_turn{ $tries - 1 } = 1;
								my $bverdict = $wall_pause->(sub { &coding_await_terminal($id, $conversation, $sub, $bwhy, undef, $ping_run) });
								if ($bverdict eq 'approved') {
									$sobs = &Manager::coding_execute(undef, $sub, \%touched, { access => $access, run => $id, confirmed => 1, ping => $ping_run, privacy_scope => $privacy_scope, wall_deadline => $wall_deadline->() });
								}
								elsif ($bverdict eq 'rejected') {
									$sobs = 'refused: the person declined that command, so nothing ran.';
								}
								else {
									$sobs = 'refused: the staged command stopped (' . $bverdict . ')';
									$batch_stop = $bverdict;
								}
							}
							else {
								$sobs = &Manager::coding_execute(undef, $sub, \%touched, { access => $access, run => $id, confirmed => $terminal_confirmed, ping => $ping_run, privacy_scope => $privacy_scope, wall_deadline => $wall_deadline->() });
							}
						}
						else {
							$sobs = &Manager::coding_execute(undef, $sub, \%touched, { access => $access, run => $id, confirmed => $terminal_confirmed, ping => $ping_run, privacy_scope => $privacy_scope, wall_deadline => $wall_deadline->() });
							if (($sub->{'action'} // '') eq 'run' && defined $sobs && $sobs =~ /^refused:/) {
								$sobs = &subs::coding_tool_run_refusal($sobs);
								$refused_step_verb = 'run';
								$batch_stop = 'run refused twice' if &coding_tool_gate_record(\%refused_verb, 'run');
							}
							my $wverb = $sub->{'action'} // '';
							my $wcat = $wverb eq 'cat' && ((defined $sub->{'mode'} && !ref $sub->{'mode'}) ? lc "$sub->{'mode'}" : 'read') =~ /^(?:write|append)$/;
							if (($wverb eq 'write' || $wverb eq 'patch' || $wcat)
								&& defined $sobs && $sobs =~ /^refused:/) {
								$batch_stop = 'a write was refused';
							}
						}
						my $item_ms = int((Time::HiRes::time() - $item_t0) * 1000);
						push @items, { action => $sub, obs => (defined $sobs ? $sobs : '') };
						# Labelled like the combined answer the model sees, so the
						# stored step itself shows it rode in a batch - unlabelled,
						# batch items persisted as ordinary single steps and the
						# batching read as not taken. Each item keeps its own time.
						push @batch_steps, { action => $sub, observation => '[' . ($batch_idx + 1) . '/' . scalar(@{$batch_list}) . '] ' . &coding_batch_label($sub) . "\n" . &coding_step_view($sobs), ms => $item_ms };
					}
					$obs = &coding_batch_combine(\@items);
					if ((length $batch_stop
						|| grep { my $bv = ($_->{'action'}->{'action'} // '');
							($bv =~ /^(?:write|patch|run|terminal|test)$/
								|| ($bv eq 'cat' && ((defined $_->{'action'}->{'mode'} && !ref $_->{'action'}->{'mode'}) ? lc "$_->{'action'}->{'mode'}" : 'read') =~ /^(?:write|append)$/))
							&& (($_->{'obs'} // '') =~ /^refused:/) } @items)
						&& scalar keys %{$batch_backup}) {
						my $rolled = &coding_batch_rollback($batch_backup);
						%touched = %touched_before;
						$obs .= "\n[batch rolled back: $rolled file(s) restored - nothing from this batch was kept]";
					}
					$batch_seen = 1 if @{$batch_list} >= 2;
					foreach my $sub (@{$batch_list}) {
						my $verb = $sub->{'action'} // '';
						if ($verb eq 'locate') {
							my $name = $sub->{'name'} // '';
							$located_name{$name} = 1 if length $name;
							$lookup_state{'seen'} = 1;
						}
						elsif ($verb eq 'semantic') {
							$lookup_state{'seen'} = 1;
						}
					}
				}
			}
			else {
				my $verb = $action->{'action'} // '';
				# A terminal command that could destroy something is staged: the
				# person sees the exact command (masked where it carries a secret)
				# and the reason, and it runs only on their yes. A benign command
				# runs at once. Sandbox never reaches the executor: the prompt does
				# not list terminal there, and the executor refuses it.
				my $staged_stop = '';
				if ($verb eq 'terminal' && $access eq 'guard') {
					my $why = &subs::coding_terminal_destructive($action->{'command'} // '');
					if (length $why && &coding_conversation_auto_approve($conversation)) {
						$terminal_confirmed = 1;
					}
					elsif (length $why) {
						$staged_turn{ $tries - 1 } = 1;
						my $verdict = $wall_pause->(sub { &coding_await_terminal($id, $conversation, $action, $why, undef, $ping_run) });
						if ($verdict eq 'approved') { $terminal_confirmed = 1; }
						elsif ($verdict eq 'rejected') {
							$obs = 'refused: the person declined that command, so nothing ran. Say what you meant to do and ask, or choose a command that only reads.';
						}
						else { $staged_stop = $verdict; }
					}
				}
				if (length $staged_stop) {
					if ($staged_stop eq 'cancelled') { $final = 'Stopped at your request.'; }
					else {
						$error = $staged_stop eq 'timeout'
							? 'the staged command waited more than 30 minutes for a yes'
							: 'the master that owns this worker is gone';
					}
					last;
				}
				if (!defined $obs) {
				my $lbounce = &coding_locate_bounce($action, \%lookup_state, \%located_name, $access);
				my $bounce = length $lbounce ? '' : &coding_batch_bounce($action, 0, $batch_bounced, $batch_seen);
				if (length $lbounce) {
					$obs = $lbounce;
				}
				elsif (length $bounce) {
					$batch_bounced = 1;
					$obs = $bounce;
				}
				# A question for the person pauses the run the way a commit review
				# does; the answer comes back as the chosen key and rides on as the
				# tool's observation.
				elsif (($action->{'action'} // '') eq 'ask') {
					my @ask_opts = ref $action->{'options'} eq 'ARRAY' ? @{$action->{'options'}} : ();
					my $answer = $wall_pause->(sub { &coding_await_choice($id, $conversation, ($action->{'question'} // $action->{'text'} // ''), \@ask_opts, undef, $ping_run, ($action->{'recommend'} // '')) });
					if ($answer eq 'cancelled') {
						$final = 'Stopped at your request.';
						last;
					}
					if ($answer eq 'timeout' || $answer eq 'orphaned') {
						$error = $answer eq 'timeout'
							? 'the question waited more than 30 minutes for an answer'
							: 'the master that owns this worker is gone';
						last;
					}
					$obs = $answer eq 'invalid'
						? 'refused: ask needs a brief question and 2-4 options, each with a short key and a label.'
						: 'the person answered: ' . $answer;
				}
				# A commit or a landing that follows a review uses the same touched
				# set: the diff a person approved is the one the commit stages.
				elsif ((($action->{'action'} // '') eq 'commit' || ($action->{'action'} // '') eq 'land')
					&& &coding_review_setting()
					&& !&coding_conversation_auto_approve($conversation)) {
					my @files = &coding_review_files(\%touched);
					$staged_turn{ $tries - 1 } = 1;
					my $verdict = $wall_pause->(sub { &coding_await_commit($id, $conversation, \@files, undef, $ping_run) });
					if ($verdict eq 'rejected') {
						$final = 'Stopped: the commit was rejected. The changed files are still in the tree.';
						last;
					}
					if ($verdict eq 'cancelled') {
						$final = 'Stopped at your request.';
						last;
					}
					if ($verdict eq 'timeout' || $verdict eq 'orphaned') {
						$error = $verdict eq 'timeout'
							? 'the commit waited more than 30 minutes for review'
							: 'the master that owns this worker is gone';
						last;
					}
					# Nothing was shown, or the tree moved under it: fail closed.
					if ($verdict eq 'diff_failed' || $verdict eq 'changed') {
						$error = $verdict eq 'changed'
							? 'the change moved after it was shown, so nothing was committed'
							: 'the change could not be shown for review, so nothing was committed';
						last;
					}
				}
				if (!length $lbounce && !length $bounce) {
					if ($verb eq 'locate') {
						my $name = $action->{'name'} // '';
						$located_name{$name} = 1 if length $name;
						$lookup_state{'seen'} = 1;
					}
					elsif ($verb eq 'semantic') {
						$lookup_state{'seen'} = 1;
					}
					$obs = &Manager::coding_execute(undef, $action, \%touched,
						{ access => $access, run => $id, confirmed => $terminal_confirmed, ping => $ping_run, privacy_scope => $privacy_scope, wall_deadline => $wall_deadline->() });
					# A run command that missed its whitelist is the same loop
					# in another shape: harden it and count it like any other
					# refused tool. The second one ends the run.
					if ($verb eq 'run' && defined $obs && $obs =~ /^refused:/) {
						$obs = &subs::coding_tool_run_refusal($obs);
						$refused_step_verb = 'run';
						$stopped_verb = 'run' if &subs::coding_tool_gate_record(\%refused_verb, 'run');
						$state->{'refused_tools'} = { %refused_verb };
						$state->{'updated'} = &subs::rightNow();
					}
				}
				}
			}
			# Unread high-priority or emergency claim-board notes ride on this
			# turn's observation, so the next model call sees them once each.
			if (length $claim_common) {
				my $claim_note = eval { &coding_claim_messages_note($claim_common, $claim_agent, $claim_cache) } // '';
				$obs = (defined $obs ? $obs : '') . $claim_note if length $claim_note;
			}
			my $tool_ms = int((Time::HiRes::time() - $tool_t0) * 1000);
			# A test run or a landing is exempt from the run's turns and wall
			# clock: free its turn and add the time it took back to the budget.
			# A team wait (the leader sitting for a message) is the same idle
			# time, capped per run (coding_wait_refund).
			my $is_wait = &subs::coding_action_wait($action);
			if (!ref $action->{'actions'} && (($action->{'action'} // '') =~ /^(?:test|land)$/ || $is_wait)
				&& (defined $obs ? $obs : '') !~ /^refused:/) {
				my $elapsed = Time::HiRes::time() - $tool_t0;
				if ($is_wait) {
					my $add = &subs::coding_wait_refund($elapsed, $wait_exempt);
					$wall_exempt += $add;
					$wait_exempt += $add;
				}
				else {
					$wall_exempt += $elapsed;
				}
				$tries-- if $tries > 0;
				$cycle_turns-- if $cycle_turns > 0;
			}
			# One step per batch item and per child, so a batch reads as the
			# parallel work it was; the reasoning belongs to the turn, so only
			# its first step carries it. Each step keeps how long its tool took,
			# which the frame shows at its foot.
			if (@batch_steps) {
				my $first = 1;
				foreach my $s (@batch_steps) {
					$s->{'reasoning'} = &coding_reasoning_view($reasoning) if $first && length $reasoning;
					$first = 0;
					push @steps, $s;
				}
			}
			elsif (scalar @children > 1) {
				my $first = 1;
				foreach my $r ( @children ) {
					my $s = { action => $action, observation => &coding_step_view(&coding_child_line($r)), subagent => $r };
					$s->{'reasoning'} = &coding_reasoning_view($reasoning) if $first && length $reasoning;
					$s->{'ms'} = ($r->{'ms'} // $tool_ms) + 0;
					$first = 0;
					push @steps, $s;
				}
			}
			else {
				my $step = { action => $action, observation => &coding_step_view($obs) };
				$step->{'ms'} = $tool_ms;
				# A refused tool is in the record with the verb, so a run that
				# kept asking for a tool it was not offered can be read back.
				$step->{'refused_tool'} = $refused_step_verb if length $refused_step_verb;
				# The audit record: which mode ran it, where, the command as it
				# ran (masked where it carries a secret), and whether a person
				# said yes before it ran.
				if (($action->{'action'} // '') eq 'terminal') {
					$step->{'terminal'} = {
						mode      => $access,
						host      => (defined $action->{'host'} && "$action->{'host'}" =~ /\S/ ? "$action->{'host'}" : 'local'),
						command   => &subs::coding_terminal_redact($action->{'command'} // ''),
						confirmed => $terminal_confirmed ? 1 : 0,
					};
				}
				$step->{'reasoning'} = &coding_reasoning_view($reasoning) if length $reasoning;
				$step->{'subagent'} = $children[0] if ref $children[0] eq 'HASH';
				$step->{'ms'} = ($children[0]{'ms'} // $tool_ms) + 0 if ref $children[0] eq 'HASH';
				push @steps, $step;
			}
			# The survey streak: a progress turn resets it, a read-only turn
			# advances it, and a refused turn or a check (run/test/a non-read
			# terminal) leaves it alone — none of those looked any further.
			my $refused_turn = ($gated || length $budget_refused || length $survey_refused
				|| (defined $obs && $obs =~ /^refused:/)) ? 1 : 0;
			$read_streak = &coding_survey_streak($read_streak, $action, $refused_turn, $obs);
			# A progress write (a changed tracked or new file, bump, commit or
			# land) resets the cycle's turns and clock, folding the cycle's
			# elapsed time into the lifetime total: the same rule the MCP
			# thread uses on a changed write, so a job that keeps writing is
			# not cut off mid-work. Refused, no-op, rolled-back and scratch
			# writes do not count.
			if ($phase eq 'write' && !$refused_turn && &subs::coding_action_progress($action, $obs)) {
				my $used = $wall_budget - $wall_left->();
				$wall_spent += $used if $used > 0;
				$wall_start = time();
				$wall_paused = 0;
				$wall_exempt = 0;
				$wait_exempt = 0;
				$cycle_turns = 0;
				$cycle_refused_streak = 0;
			}
			# A spent cycle refuses looks; three in a row are a loop, so the
			# run stops instead of paying for more of the same.
			if (length $budget_refused && ++$cycle_refused_streak >= 3) {
				$error = $cycle_turns > $turn_max
					? "the run used its $turn_max-turn budget without finishing; the worktree may hold a partial change"
					: &subs::coding_wall_stop_text($wall_budget);
				last;
			}
			push @lines, 'ACTION: ' . encode_json($action);
			push @lines, 'OBSERVATION: ' . (defined $obs ? $obs : '');
			# Carry one line of the reasoning forward: it is the plan the
			# action came from, and without it the next turn re-derives the
			# task from ACTION/OBSERVATION lines alone.
			my $digest = &coding_reasoning_digest($reasoning);
			push @lines, 'NOTE: ' . $digest if length $digest;
			$last_action = $action;
			# A branch leaves the worktree through the queue, so the run records
			# the attempt: the panel then tells "queued" from "committed and
			# forgotten", which used to look identical.
			if (($action->{'action'} // '') eq 'run'
				&& ($action->{'command'} // '') =~ m{\bland_enqueue\.pl\b}) {
				my $said = &coding_step_view($obs);
				$state->{'land'} = {
					at      => &subs::rightNow(),
					command => substr($action->{'command'} // '', 0, 300),
					ok      => ($said =~ /^(?:refused|usage)/i || $said =~ /refused:/i) ? 0 : 1,
					said    => substr($said, 0, 400),
				};
			}
			$state->{'steps'} = \@steps;
			delete $state->{'current'};
			# A Stop pressed during this turn is a fact about the run, not a stale
			# field of this copy: carry it forward, or the save below erases it.
			$state->{'cancel'} = 1 if &coding_run_cancel_requested($id);
			$state->{'updated'} = &subs::rightNow();
			&coding_run_state_save($id, $state);
			&coding_run_push($id, $conversation, $state);
			# Two survey refusals in a row end the run instead of a third
			# identical refusal: the model is not going to write with what it
			# has, and each refusal still costs a full model call. The
			# handoff appended to the final answer carries what was read.
			if (defined $obs && $obs =~ /^refused: the survey budget is spent/) {
				$survey_refusals++;
			}
			else {
				$survey_refusals = 0;
			}
			if ($survey_refusals >= 2) {
				$state->{'stop_reason'} = 'survey budget: reads refused twice';
				$state->{'updated'} = &subs::rightNow();
				&coding_run_state_save($id, $state);
				&coding_run_push($id, $conversation, $state);
				$final = 'I stopped: the survey budget is spent and reads are refused, so I cannot look further this run; what was read so far is in the handoff below.';
				last;
			}
			# The same off-limits tool asked for twice ends the run: the stop
			# is recorded on the run and the answer says what it cannot do,
			# instead of the loop asking a third time.
			if (length $stopped_verb) {
				$state->{'stop_reason'} = 'refused twice: ' . $stopped_verb;
				$state->{'refused_tools'} = { %refused_verb };
				$state->{'updated'} = &subs::rightNow();
				&coding_run_state_save($id, $state);
				&coding_run_push($id, $conversation, $state);
				$final = &subs::coding_tool_stop_text($stopped_verb);
				last;
			}
			if ($stop_after eq 'cancelled') { $final = 'Stopped at your request.'; last; }
			if ($stop_after eq 'orphaned') { $error = 'the master that owns this worker is gone'; last; }
			if (($action->{'action'} || '') eq 'done' || ($action->{'action'} || '') eq 'say') {
				$final = $action->{'text'} // '';
				last;
			}
			# A tool that ran another model (a subagent, the vision role, an
			# embedding query) has left the cached context holding that call, not
			# this run's prefix. Re-warm the run's prefix now so the next turn
			# starts from it again.
			if (&subs::coding_action_evicts_cache($action)) {
				my $evwhy = ref $action->{'actions'} eq 'ARRAY' ? 'after tool batch'
					: 'after ' . ($action->{'action'} // 'tool');
				$ping_run->($evwhy, 1);
			}
		}
		# Hand the next run in this thread the window this pass ended with. It is
		# the last request's history (the final answer is appended to the thread
		# below, so it is not in this text) plus the thread count it already
		# carries. A run that never called the model leaves the previous window
		# in place; a compaction, a forget, or a thread that shrank past the
		# cursor makes the reader ignore it.
		if (length $history_sent) {
			eval { &subs::agent_store_window_save($conversation, $history_sent, $window_turns, $id, $history_thinking, $history_lines, $semantic_hint) };
		}
		# A run that used its whole budget without a final answer is not a
		# success: say so, or the panel would show the last step as if the work
		# had finished cleanly.
		if (!length $final && !length $error && $wall_lifetime_left->() <= 0) {
			$error = &subs::coding_wall_lifetime_stop_text($wall_lifetime);
			$state->{'stop_reason'} = 'wall clock';
		}
		if (!length $final && !length $error && $tries >= $turn_lifetime) {
			$error = &subs::coding_turn_lifetime_stop_text($turn_lifetime);
		}
		# The transcript is the next turn's memory, so it must not say "done"
		# for a run that failed. Put the reason in the record instead. The ask is
		# already saved above, so only the answer is appended here.
		my $said = length $final ? $final
			: (length $error ? 'The run failed: ' . $error : 'done');
		# An incomplete run's answer is the next run's memory, and a bare
		# "budget spent" teaches it nothing: append what was read and written
		# so an extension resumes instead of re-surveying the same files.
		my $incomplete = length $error
			|| $said =~ /survey budget|budget is spent|could not|can(?:not|'t)|have not|not (?:yet )?(?:finished|finish|fixed|complete)|stopped/i;
		if ($incomplete) {
			my $handoff = eval {
				&coding_run_handoff($state->{'steps'},
					length $error ? $error : substr($said, 0, 160));
			} // '';
			$said .= "\n\n" . $handoff if length $handoff;
		}
		push @{$remembered}, { role => 'assistant', content => $said, run_id => $id };
		&Manager::coding_conversation_save($conversation, $remembered);
		my $noted = &Manager::agent_registry_note('coding', $conversation, $remembered);
		$state->{'title'} = $noted->{'title'} || '' if ref $noted eq 'HASH';
		1;
	};
	if ($@) {
		$error = $@;
		$error =~ s/\s+$//;
	}
	# The worktree was this run's alone. The next job gets its own fork, but clear
	# the override so nothing here is mistaken for a repo root afterwards.
	my $worktree = $subs::coding_repo_override;
	$subs::coding_repo_override = undef;
	# What the run leaves behind. A branch with commits the trunk does not have
	# is work nobody queued: record it beside the run, so a settled panel can
	# say so instead of looking finished.
	if (defined $worktree && length $worktree && -d $worktree) {
		my ($ahead) = $coding_git_run->('git', '-C', $worktree, 'rev-list', '--count', 'origin/working..HEAD');
		$ahead = '' unless defined $ahead;
		$ahead =~ s/\s+//g;
		$ahead = 0 unless $ahead =~ /^\d+$/;
		$state->{'worktree'} = $worktree;
		$state->{'land_pending'} = $ahead + 0;
	}
	# A finished or failed run has nothing in flight; the panel must not keep
	# showing the last step as still acting, nor a commit still waiting.
	delete $state->{'current'};
	delete $state->{'pending_commit'};
	# No live process is left to stop: a later cancel must not signal a recycled pid.
	delete $state->{'pid'};
	delete $state->{'pid_start'};
	$state->{'final'} = $final;
	$state->{'error'} = $error if length $error;
	$state->{'version'} = &subs::jawn_version();
	$state->{'state'} = length $error ? 'failed' : 'finished';
	# A note that asked for this work is completed only when the run finished
	# cleanly; a failed or stopped run leaves it open so the nightly can try again.
	if (!length $error && !$state->{'cancel'} && length $note_uuid) {
		$state->{'note_completed'} = eval { &subs::notes_status_set($note_uuid, 'completed') } ? 1 : 0;
	}
	$state->{'finished'} = &subs::rightNow();
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	# A Pen handoff gets its answer back in the room it was asked from. After
	# the run record is durable, so a Pen failure can never cost the run; the
	# helper is a no-op for every conversation that is not a handoff.
	eval { &coding_pen_reply($id, $state) };
	# The run is over; its Stop row has no more work to do.
	&subs::setting_setter({
		app     => '__president',
		setting => 'coding_cancel_' . $id,
		value   => '',
	});
	# A finished, failed or stopped run is the moment the work can be read as a
	# feeling. It is off unless the person turned the source on, and it never reads
	# the code: only the person's follow-up words, the outcome and the run history.
	# Guarded: a mood failure must never take the worker down after its work is
	# done.
	eval {
		require JawnOS::Domain::Feel unless defined &subs::health_coding_feel;
		# The transcript was just saved, so reload it here rather than reach into
		# the loop's own scope; the person's follow-up turns are the tone.
		my $thread = eval { &Manager::coding_conversation_load($conversation) };
		$thread = [] unless ref $thread eq 'ARRAY';
		&subs::health_coding_feel({
			conversation => $conversation,
			task => $task,
			messages => $thread,
			ok => (length $error ? 0 : 1),
			failed => (length $error ? 1 : 0),
			cancelled => ($state->{'cancel'} ? 1 : 0),
			model_read => 1,
			now => &subs::rightNow(),
		});
	};
	if (length $error) { $job->fail($error); return }
	$job->finish({ conversation => $conversation, version => $state->{'version'} });
	return;
}

# Estimate a coding conversation's context usage against its model window. The
# window is what the next run would send (the carried window plus the thread
# turns after it and the task), sized against the model's own context via
# coding_window_cap_for. Returns { conversation, model, used_chars, cap_chars,
# pct } with pct = round(100 * used_chars / cap_chars), or undef when the
# conversation has no model or the window cannot be sized. Tests can pass
# config, carried, turns, system_chars and cap seams directly.
sub coding_conversation_context {
	my ($conversation, %o) = @_;
	$conversation = '' unless defined $conversation && !ref $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	return undef unless length $conversation;
	my $cfg = exists $o{'config'} ? $o{'config'} : eval { &subs::coding_conversation_config($conversation) };
	$cfg = {} unless ref $cfg eq 'HASH';
	my $model = defined $o{'model'} && !ref $o{'model'} ? "$o{'model'}"
		: (defined $cfg->{'model'} && !ref $cfg->{'model'} ? "$cfg->{'model'}" : '');
	return undef unless length $model;
	my $carried = exists $o{'carried'} ? $o{'carried'} : eval { &subs::agent_store_window_load($conversation) };
	$carried = undef unless ref $carried eq 'HASH';
	my $turns = exists $o{'turns'} ? $o{'turns'} : eval { &Manager::coding_conversation_load($conversation) };
	$turns = [] unless ref $turns eq 'ARRAY';
	my $task = defined $o{'task'} && !ref $o{'task'} ? "$o{'task'}" : '';
	my ($lines) = &coding_thread_lines($carried, $turns, $task);
	$lines = [] unless ref $lines eq 'ARRAY';
	my $used = 0;
	$used += length($_) + 1 for grep { defined $_ && !ref $_ } @{$lines};
	$used-- if $used > 0;
	my $cap = defined $o{'cap'} && !ref $o{'cap'} && "$o{'cap'}" =~ /^\d+$/ ? int($o{'cap'}) : 0;
	if ($cap <= 0) {
		my $sys = exists $o{'system_chars'} && !ref $o{'system_chars'} && "$o{'system_chars'}" =~ /^\d+$/
			? int($o{'system_chars'})
			: length(eval { &Manager::coding_system_prompt($conversation, { phase => 'write' }) } // '');
		$cap = eval { &coding_window_cap_for($model, $sys, (defined $cfg->{'thinking'} ? "$cfg->{'thinking'}" : '')) } || 0;
	}
	return undef unless $cap > 0;
	my $pct = int(100 * $used / $cap + 0.5);
	$pct = 100 if $pct > 100;
	return {
		conversation => $conversation,
		model => $model,
		used_chars => $used,
		cap_chars => $cap,
		pct => $pct,
	};
}

# Whether a conversation's context is at or over the full threshold (default
# 70%): { pct, limit, full, context }. No readable context is not full.
sub coding_context_full {
	my ($conversation, %o) = @_;
	my $limit = defined $o{'limit'} && !ref $o{'limit'} && "$o{'limit'}" =~ /^\d+$/ ? int($o{'limit'}) : 70;
	my $ctx = &coding_conversation_context($conversation, %o);
	return { pct => undef, limit => $limit, full => 0, context => undef } unless ref $ctx eq 'HASH';
	return { pct => $ctx->{'pct'}, limit => $limit, full => ($ctx->{'pct'} >= $limit ? 1 : 0), context => $ctx };
}

1;
