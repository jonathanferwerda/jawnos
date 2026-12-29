#!/usr/bin/perl
# guide_completion_audit.pl - find Guide turns that did not finish the job.
#
#   perl scripts/guide_completion_audit.pl [--db PATH] [--days N] [--json]
#                                          [--since TIME] [--device NAME]
#                                          [--verbose] [--strict]
#                                          [--conversation NAME] [--limit N]
#
# guide_audit.pl measures the turn ledger; this one reads the same rows and
# looks for the shapes a person would call "the Guide did not complete it":
# repeated failed actions, a run that spent the six-action cap, a staged write
# re-staged on its own confirmation, a success followed by a failed retry, and
# a staged action whose app already has a remembered no-confirmation rule.
#
# Strictly read-only: it opens the database with mode=ro, reads guide_turn and
# the __president/guide_rules setting, prints, and writes nothing.
use strict;
use warnings;

# Audit text is arbitrary Unicode. Give both output streams a UTF-8 layer so
# character strings are encoded on the way out instead of warning
# Wide character in print.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
use FindBin;
use JSON::PP ();
use Time::Local qw(timelocal);

# The flag order is the order a report shows them and the JSON summary carries.
my @FLAG_ORDER = qw(cap repeat_failed retry_after_success claimed_unverified staged_loop no_terminal waived_but_staged pronoun_failed recall_failed);

# A question or answer is clipped so a long spoken sentence cannot push the
# report apart. Nothing from action_args is ever printed.
sub _excerpt {
	my ($text, $cap) = @_;
	$cap = 120 unless defined $cap && $cap > 0;
	return '' unless defined $text && length $text;
	my $s = "$text";
	$s =~ s/[\x00-\x1f\x7f]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s = substr($s, 0, $cap) . '...' if length($s) > $cap;
	return $s;
}

sub _scalar {
	my ($value, $cap) = @_;
	return '' unless defined $value;
	return _excerpt("$value", $cap // 120);
}

# action_args are stored as JSON. An unreadable payload is treated as empty,
# never as a reason to stop the audit.
sub _decode_args {
	my ($raw) = @_;
	return {} unless defined $raw && length "$raw";
	return $raw if ref $raw eq 'HASH';
	my $decoded = eval { JSON::PP::decode_json("$raw") };
	return ref $decoded eq 'HASH' ? $decoded : {};
}

sub _is_terminal {
	my ($row) = @_;
	my $action = lc($row->{'action'} // '');
	return $action eq 'say' || $action eq 'ask' || $action eq 'done';
}

# A verified or confirmed outcome is a completion even without a following
# say/done: the browser loop stops on the read-back and shows its observation.
sub _is_completion {
	my ($row) = @_;
	return 1 if _is_terminal($row);
	my $outcome = lc($row->{'outcome'} // '');
	return 1 if $outcome eq 'verified' || $outcome eq 'confirmed';
	return 0;
}

# An action row is anything with a named command that is not the terminal
# say/ask/done. A plain ask row (no action) is neither.
sub _is_action {
	my ($row) = @_;
	my $action = $row->{'action'} // '';
	return 0 unless length $action;
	return 0 if _is_terminal($row);
	return 1;
}

sub _is_failed {
	my ($row) = @_;
	return 1 if defined $row->{'action_ok'} && "$row->{'action_ok'}" ne '' && "$row->{'action_ok'}" eq '0';
	my $outcome = lc($row->{'outcome'} // '');
	return 1 if $outcome eq 'failed' || $outcome eq 'unverified';
	return 0;
}

sub _is_success {
	my ($row) = @_;
	return 0 if _is_failed($row);
	# A held write is a successful proposal, not a completed write. It must not
	# become the "last success" that later failures are measured against.
	return 0 if _is_staged($row);
	return 1 if defined $row->{'action_ok'} && "$row->{'action_ok'}" ne '' && "$row->{'action_ok'}" ne '0';
	my $outcome = lc($row->{'outcome'} // '');
	return 1 if $outcome eq 'ran' || $outcome eq 'verified' || $outcome eq 'confirmed';
	return 0;
}

sub _is_staged {
	my ($row) = @_;
	return lc($row->{'outcome'} // '') eq 'staged';
}

# A row that actually ran the write. Such a row between two proposals proves
# the confirmation was not a loop. A terminal say/ask/done row is not a write,
# even when the outcome field says ran.
sub _is_ran {
	my ($row) = @_;
	return 0 unless _is_action($row);
	my $outcome = lc($row->{'outcome'} // '');
	return 1 if $outcome eq 'ran' || $outcome eq 'verified' || $outcome eq 'confirmed';
	return 0;
}

sub _row_app {
	my ($row) = @_;
	my $args = _decode_args($row->{'action_args'});
	my $app = $args->{'app'};
	$app = $row->{'action_app'} if !defined $app || !length $app;
	return defined $app ? "$app" : '';
}

# The action signature the ledger can tell apart. For an app write the nested
# params are redacted to [structured] before they are stored, so the shape is
# the action verb plus app/do - "the same action shape", not the same payload.
sub _row_signature {
	my ($row) = @_;
	my $action = lc($row->{'action'} // '');
	my $args = _decode_args($row->{'action_args'});
	if ($action eq 'app' || $action eq 'program') {
		my $app = $args->{'app'};
		$app = $row->{'action_app'} if !defined $app || !length $app;
		$app = '' unless defined $app;
		my $do = $args->{'do'} // '';
		$app = lc $app;
		$do = lc $do;
		$app =~ s/^\s+|\s+$//g;
		$do =~ s/^\s+|\s+$//g;
		return "$action:$app/$do";
	}
	my @parts;
	foreach my $key (sort keys %{$args}) {
		my $value = $args->{$key};
		if (ref $value) { $value = '[structured]' }
		elsif (!defined $value) { $value = '' }
		else { $value = _scalar($value, 200) }
		push @parts, "$key=$value";
	}
	return $action . (@parts ? '{' . join(',', @parts) . '}' : '');
}

# The same confirmation forms _guide_confirmation_line accepts: a bare yes, or
# a phrase that tells the Guide it may go ahead.
sub _confirmation_question {
	my ($text) = @_;
	$text = '' unless defined $text;
	my $s = lc "$text";
	$s =~ tr/\x{2018}\x{2019}\x{02BC}/'''/;
	$s =~ s/[^a-z0-9'\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return 0 unless length $s;
	return 1 if $s =~ /(?<!\w)(?:yes|yeah|yep|yup|sure|ok|okay|confirm|confirmed|correct|proceed)(?!\w)/;
	return 1 if $s =~ /(?<!\w)(?:go ahead|do it|go for it|please do)(?!\w)/;
	return 1 if $s =~ /(?:don't|do not|no) need to confirm/;
	return 0;
}

# A remembered rule that says the app needs no confirmation. Mirrors
# guide_rule_confirmation_waived(): the phrase must be in the rule sentence, and
# the app is named in the rule or in its trigger words.
sub _no_confirm_text {
	my ($text) = @_;
	$text = '' unless defined $text;
	return 1 if $text =~ /(?:\b(?:without|no|don'?t|do\s+not|never)\b[^.]{0,80}\bconfirm|\bconfirm\b[^.]{0,40}\b(?:off|no|never)\b)/i;
	return 0;
}

# Reduce the guide_rules list to the rules that waive a confirmation.
sub _rule_waivers {
	my ($rules) = @_;
	my @out;
	return \@out unless ref $rules eq 'ARRAY';
	foreach my $r ( @{$rules} ) {
		next unless ref $r eq 'HASH';
		my $app = defined $r->{'app'} ? lc "$r->{'app'}" : '';
		$app =~ s/^\s+|\s+$//g;
		my $rule = defined $r->{'rule'} ? "$r->{'rule'}" : '';
		next unless _no_confirm_text($rule);
		my @match = ref $r->{'match'} eq 'ARRAY' ? @{ $r->{'match'} } : ();
		push @out, { app => $app, words => lc join(' ', $rule, @match) };
	}
	return \@out;
}

sub _app_waived {
	my ($app, $waivers) = @_;
	$app = lc "$app";
	$app =~ s/^\s+|\s+$//g;
	return undef unless length $app;
	my $quoted = quotemeta($app);
	foreach my $w ( @{$waivers} ) {
		if (length $w->{'app'}) {
			return $w if $w->{'app'} eq $app;
			next;
		}
		return $w if $w->{'words'} =~ /(?<![a-z0-9_])$quoted(?![a-z0-9_])/i;
	}
	return undef;
}

sub _success_label {
	my ($row) = @_;
	return '' unless ref $row eq 'HASH';
	my $action = $row->{'action'} // '';
	my $outcome = $row->{'outcome'} // '';
	return $action . (length $outcome ? ":$outcome" : '');
}

# A bare pronoun or ellipsis names no subject of its own: "it", "that", "do it",
# "turn it up", "the one". A control verb or filler may surround the pronoun; any
# other word is a real subject, so the question is not bare. A failed bare turn
# means the Guide lost the thing the person meant.
my %BARE_PRONOUN = map { $_ => 1 } qw(it that this them those these one);
my %BARE_CONTROL = map { $_ => 1 } qw(
	do turn play pause stop start open close show read delete remove mute unmute
	set make put give get take bring send add change fix run launch call check
	tell find move skip next previous resume replay
);
my %BARE_FILLER = map { $_ => 1 } qw(
	please now again just up down on off for me to a an and the
	can could would will you i we
);
sub _bare_pronoun {
	my ($question) = @_;
	return 0 unless defined $question && length $question;
	my $q = lc "$question";
	$q =~ s/[^a-z0-9\s]//g;
	my @words = grep { length } split /\s+/, $q;
	return 0 unless @words;
	my $pronoun = 0;
	foreach my $word ( @words ) {
		if ($BARE_PRONOUN{$word}) { $pronoun = 1; next }
		next if $BARE_CONTROL{$word} || $BARE_FILLER{$word};
		return 0;
	}
	return $pronoun ? 1 : 0;
}

# Explicit recall phrases, mirroring memory_recall_query() in Memory.pm. The
# ledger has no recall column, so the question is the signal it can read.
sub _recall_phrase {
	my ($question) = @_;
	return 0 unless defined $question && length $question;
	my $flat = lc "$question";
	return ($flat =~ /\b(?:earlier|before|previously|the\s+other\s+day|remember|we\s+(?:talked|spoke)\s+about|i\s+(?:said|mentioned|asked)|what\s+did\s+i\s+say|that\s+thing|the\s+one\s+where)\b/) ? 1 : 0;
}

# The report, from rows already in memory. opts:
#   days          window length (default 7)
#   since         lower bound in epoch ms (default now - days)
#   device        only turns from this device (optional)
#   limit         cap on the findings list (default 0 = all)
#   rules         decoded __president/guide_rules (optional)
#   include_clean add clean_runs for the human --verbose view (optional)
sub guide_completion_report {
	my ($rows, $now, %opts) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	$now = int(time() * 1000) unless defined $now && $now =~ /^\d+$/;
	my $days = (defined $opts{'days'} && $opts{'days'} =~ /^\d+$/ && $opts{'days'} > 0)
		? int($opts{'days'}) : 7;
	my $limit = (defined $opts{'limit'} && $opts{'limit'} =~ /^\d+$/ && $opts{'limit'} > 0)
		? int($opts{'limit'}) : 0;
	my $since = (defined $opts{'since'} && "$opts{'since'}" =~ /^\d+$/)
		? int($opts{'since'}) : $now - $days * 86400 * 1000;
	my $device = (defined $opts{'device'} && length "$opts{'device'}") ? "$opts{'device'}" : '';
	my $waivers = _rule_waivers($opts{'rules'} || []);

	# Group by conversation, then time, then rowid. The caller normally hands
	# rows in this order; sorting here keeps a direct report call honest.
	my @ordered = sort {
		($a->{'conversation'} // '') cmp ($b->{'conversation'} // '')
			|| ($a->{'timestamp'} // 0) <=> ($b->{'timestamp'} // 0)
			|| ($a->{'_rowid'} // 0) <=> ($b->{'_rowid'} // 0)
	} grep { ref $_ eq 'HASH' } @{$rows};

	my (@runs, $current);
	my $total = 0;
	foreach my $row ( @ordered ) {
		$total++;
		my $conversation = defined $row->{'conversation'} ? "$row->{'conversation'}" : '';
		my $question = defined $row->{'question'} ? "$row->{'question'}" : '';
		my $terminal = _is_completion($row);
		if (!$current
			|| $current->{'conversation'} ne $conversation
			|| $current->{'question'} ne $question
			|| $current->{'ended'}) {
			$current = {
				conversation => $conversation,
				question => $question,
				started_at => $row->{'timestamp'},
				rows => [],
				ended => 0,
			};
			push @runs, $current;
		}
		push @{ $current->{'rows'} }, $row;
		$row->{'_run'} = $current;
		$current->{'ended'} = 1 if $terminal;
	}

	foreach my $run ( @runs ) {
		my @actions = grep { _is_action($_) } @{ $run->{'rows'} };
		my ($terminal_row, $last_success);
		foreach my $row ( @{ $run->{'rows'} } ) {
			$terminal_row = $row if _is_completion($row);
			$last_success = $row if _is_action($row) && _is_success($row);
		}
		$run->{'actions'} = \@actions;
		$run->{'terminal_row'} = $terminal_row;
		$run->{'has_terminal'} = defined $terminal_row ? 1 : 0;
		$run->{'last_success_row'} = $last_success;

		my %flags;
		my $action_count = scalar @actions;
		$flags{'cap'} = 1 if $action_count >= 6 && !$run->{'has_terminal'};
		$flags{'no_terminal'} = 1 if $action_count >= 2 && !$run->{'has_terminal'};

		my (%failed_signature, $repeat_shape, $repeat_count);
		foreach my $action ( @actions ) {
			next unless _is_failed($action);
			my $signature = _row_signature($action);
			$failed_signature{$signature}++;
			if ($failed_signature{$signature} >= 2 && $failed_signature{$signature} > ($repeat_count // 0)) {
				$repeat_shape = $signature;
				$repeat_count = $failed_signature{$signature};
			}
		}
		$flags{'repeat_failed'} = 1 if defined $repeat_count && $repeat_count >= 2;
		$run->{'repeat_shape'} = $repeat_shape;
		$run->{'repeat_count'} = $repeat_count;

		my $saw_success = 0;
		foreach my $action ( @actions ) {
			if (_is_success($action)) {
				$saw_success = 1;
			}
			elsif ($saw_success && _is_failed($action) && !$run->{'has_terminal'}) {
				$flags{'retry_after_success'} = 1;
			}
		}

		# A write that answered ok but whose read-back disagreed is the "it said
		# it did, but it did not" shape: the app accepted the command and its own
		# state still says otherwise. One occurrence is enough - this is not the
		# repeat flag - and a later verified/confirmed row in the same run is the
		# proof the person actually got, so it is not a finding then.
		my $claimed_unverified = grep {
			_is_action($_) && lc($_->{'outcome'} // '') eq 'unverified'
				&& defined $_->{'action_ok'} && "$_->{'action_ok'}" ne ''
				&& "$_->{'action_ok'}" ne '0'
		} @actions;
		my $proved = grep { lc($_->{'outcome'} // '') =~ /^(?:verified|confirmed)\z/ } @actions;
		$flags{'claimed_unverified'} = 1 if $claimed_unverified && !$proved;

		foreach my $action ( @actions ) {
			next unless _is_staged($action);
			my $app = _row_app($action);
			my $waiver = _app_waived($app, $waivers);
			next unless $waiver;
			$flags{'waived_but_staged'} = 1;
			$run->{'waived_app'} = $app;
			last;
		}

		# A bare pronoun or an explicit recall turn that did not complete is a
		# memory miss: the person leaned on the focus or the archive and the Guide
		# still failed the run. It sits beside the repeated-failure and loop flags.
		my $any_action_failed = scalar grep { _is_failed($_) } @actions;
		if ($any_action_failed || $flags{'repeat_failed'} || $flags{'cap'} || $flags{'no_terminal'}) {
			$flags{'pronoun_failed'} = 1 if _bare_pronoun($run->{'question'});
			$flags{'recall_failed'} = 1 if _recall_phrase($run->{'question'});
		}

		$run->{'flags'} = \%flags;
	}

	# A staged write, a confirmation, then the same write staged again is the
	# loop the per-app rule is meant to end. It spans runs (the confirmation is
	# a new user line), so scan the conversation's rows rather than one run.
	my %rows_by_conversation;
	foreach my $run ( @runs ) {
		push @{ $rows_by_conversation{ $run->{'conversation'} } }, @{ $run->{'rows'} };
	}
	foreach my $conversation ( keys %rows_by_conversation ) {
		my $list = $rows_by_conversation{$conversation};
		for (my $i = 0; $i < @{$list}; $i++) {
			my $first = $list->[$i];
			next unless _is_staged($first);
			my $signature = _row_signature($first);
			my $confirmation_seen = 0;
			for (my $j = $i + 1; $j < @{$list}; $j++) {
				my $row = $list->[$j];
				last if _is_ran($row);
				if (!$confirmation_seen) {
					$confirmation_seen = 1 if _confirmation_question($row->{'question'});
					next;
				}
				next unless _is_staged($row);
				next unless _row_signature($row) eq $signature;
				$first->{'_run'}{'flags'}{'staged_loop'} = 1;
				$first->{'_run'}{'staged_loop_question'} = $row->{'question'};
				last;
			}
		}
	}

	my (@findings, @clean);
	foreach my $run ( @runs ) {
		my $flags = $run->{'flags'} || {};
		my @run_flags = grep { $flags->{$_} } @FLAG_ORDER;
		if (!@run_flags) {
			if ($opts{'include_clean'}) {
				push @clean, {
					conversation => $run->{'conversation'},
					question => _excerpt($run->{'question'}, 120),
					started_at => $run->{'started_at'},
					actions => [ map { _success_label($_) } @{ $run->{'actions'} } ],
					terminal => defined $run->{'terminal_row'}
						? _excerpt($run->{'terminal_row'}{'answer'} // $run->{'terminal_row'}{'outcome'} // $run->{'terminal_row'}{'action'}, 160)
						: undef,
				};
			}
			next;
		}
		my @actions;
		foreach my $action ( @{ $run->{'actions'} } ) {
			push @actions, {
				action => _scalar($action->{'action'}, 40),
				outcome => _scalar($action->{'outcome'}, 30),
				path => _scalar($action->{'path'}, 30),
				ok => (defined $action->{'action_ok'} && "$action->{'action_ok'}" ne '')
					? ("$action->{'action_ok'}" eq '0' ? 0 : 1)
					: undef,
				question => _excerpt($action->{'question'}, 80),
			};
		}
		# The state a claimed-but-unproven write missed on, so the finding says
		# what the read-back saw rather than only that the claim was unproven.
		my $verify_miss;
		if ($flags->{'claimed_unverified'}) {
			foreach my $action ( @{ $run->{'actions'} } ) {
				next unless lc($action->{'outcome'} // '') eq 'unverified';
				my $miss = _excerpt($action->{'verify_miss'} // '', 200);
				if (length $miss) { $verify_miss = $miss; last; }
			}
		}
		push @findings, {
			conversation => $run->{'conversation'},
			question => _excerpt($run->{'question'}, 120),
			started_at => $run->{'started_at'},
			actions => \@actions,
			flags => \@run_flags,
			last_success => defined $run->{'last_success_row'} ? _success_label($run->{'last_success_row'}) : undef,
			terminal => defined $run->{'terminal_row'}
				? _excerpt($run->{'terminal_row'}{'answer'} // $run->{'terminal_row'}{'outcome'} // $run->{'terminal_row'}{'action'}, 160)
				: undef,
			(defined $verify_miss ? (verify_miss => $verify_miss) : ()),
		};
	}

	@findings = sort {
		($a->{'started_at'} // 0) <=> ($b->{'started_at'} // 0)
			|| ($a->{'conversation'} // '') cmp ($b->{'conversation'} // '')
	} @findings;
	@clean = sort {
		($a->{'started_at'} // 0) <=> ($b->{'started_at'} // 0)
			|| ($a->{'conversation'} // '') cmp ($b->{'conversation'} // '')
	} @clean;

	my %summary = map { $_ => 0 } @FLAG_ORDER;
	$summary{$_}++ for map { @{ $_->{'flags'} } } @findings;

	my @shown = @findings;
	my $finding_count = scalar @findings;
	if ($limit && @shown > $limit) {
		@shown = @shown[0 .. $limit - 1];
	}

	my $report = {
		days => $days,
		since => $since,
		device => $device,
		total => $total,
		runs => scalar @runs,
		findings => \@shown,
		summary => \%summary,
	};
	$report->{'clean_runs'} = \@clean if $opts{'include_clean'};
	$report->{'finding_count'} = $finding_count;
	return $report;
}

sub _format_time {
	my ($ms) = @_;
	return '(unknown)' unless defined $ms && "$ms" =~ /^\d+$/;
	my @t = localtime(int($ms / 1000));
	return sprintf('%04d-%02d-%02d %02d:%02d', $t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1]);
}

# Parse a --since value into epoch milliseconds. Accepts an epoch millisecond
# timestamp (13 digits), an epoch seconds timestamp (10 digits), or a local
# date/time (YYYY-MM-DD, YYYY-MM-DD HH:MM, YYYY-MM-DD HH:MM:SS) in the box's
# zone. Returns the millisecond value, or an empty list when it cannot be read.
sub _parse_since {
	my ($value) = @_;
	return () unless defined $value;
	my $s = "$value";
	$s =~ s/^\s+|\s+$//g;
	return () unless length $s;
	return (int($s)) if $s =~ /^\d{13}$/;
	return (int($s) * 1000) if $s =~ /^\d{10}$/;
	my ($y, $mo, $d, $h, $mi, $sec) = (undef, undef, undef, 0, 0, 0);
	if ($s =~ /^(\d{4})-(\d{2})-(\d{2})$/) {
		($y, $mo, $d) = ($1, $2, $3);
	}
	elsif ($s =~ /^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})$/) {
		($y, $mo, $d, $h, $mi) = ($1, $2, $3, $4, $5);
	}
	elsif ($s =~ /^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})$/) {
		($y, $mo, $d, $h, $mi, $sec) = ($1, $2, $3, $4, $5, $6);
	}
	else {
		return ();
	}
	my $epoch = eval { timelocal($sec, $mi, $h, $d, $mo - 1, $y) };
	return () unless defined $epoch;
	return (int($epoch) * 1000);
}

sub _cause {
	my ($finding) = @_;
	my %has = map { $_ => 1 } @{ $finding->{'flags'} || [] };
	my @cause;
	push @cause, 'hit the six-action cap with no final answer' if $has{'cap'};
	push @cause, 'the same action shape failed more than once' if $has{'repeat_failed'};
	push @cause, 'a success was followed by a failed retry' if $has{'retry_after_success'};
	push @cause, 'a write answered ok but its read-back disagreed' if $has{'claimed_unverified'};
	push @cause, 'staged again after the confirmation' if $has{'staged_loop'};
	push @cause, 'no terminal say/ask/done' if $has{'no_terminal'};
	push @cause, 'the app has a no-confirmation rule but the write was staged' if $has{'waived_but_staged'};
	push @cause, 'a bare pronoun/ellipsis question did not complete' if $has{'pronoun_failed'};
	push @cause, 'an explicit recall question did not complete' if $has{'recall_failed'};
	return join('; ', @cause) || 'completion problem';
}

sub guide_completion_print {
	my ($report, %opts) = @_;
	my $device = defined $report->{'device'} ? "$report->{'device'}" : '';
	my $window = $opts{'since_given'}
		? 'since ' . _format_time($report->{'since'})
		: sprintf('last %d day(s)', $report->{'days'});
	$window .= '  device: ' . $device if length $device;
	printf "guide completion audit - %s\n", $window;
	printf "database: %s\n", (defined $opts{'database'} && length $opts{'database'}) ? $opts{'database'} : '(unknown path)';
	my $findings = scalar @{ $report->{'findings'} };
	if (defined $report->{'finding_count'} && $report->{'finding_count'} > $findings) {
		printf "turns: %d   runs: %d   findings: %d (showing %d)\n",
			$report->{'total'}, $report->{'runs'}, $report->{'finding_count'}, $findings;
	}
	else {
		printf "turns: %d   runs: %d   findings: %d\n",
			$report->{'total'}, $report->{'runs'}, $findings;
	}
	print "\n";

	if (!$findings) {
		print "no completion problems in this window\n";
	}
	else {
		foreach my $finding ( @{ $report->{'findings'} } ) {
			printf "[%s] %s  conv=%s\n",
				join(',', @{ $finding->{'flags'} }),
				_format_time($finding->{'started_at'}),
				(length($finding->{'conversation'} // '') ? $finding->{'conversation'} : '-');
			printf "  q: %s\n", (length($finding->{'question'} // '') ? $finding->{'question'} : '(none)');
			my @actions = map {
				(length($_->{'action'} // '') ? $_->{'action'} : '-')
					. (length($_->{'outcome'} // '') ? ':' . $_->{'outcome'} : '')
			} @{ $finding->{'actions'} };
			printf "  actions: %s\n", (@actions ? join(' ', @actions) : '(none)');
			printf "  last success: %s   terminal: %s\n",
				(defined $finding->{'last_success'} ? $finding->{'last_success'} : 'none'),
				(defined $finding->{'terminal'} ? $finding->{'terminal'} : 'none');
			printf "  cause: %s\n", _cause($finding);
		}
	}

	if ($opts{'verbose'}) {
		my $clean = $report->{'clean_runs'} || [];
		print "\n== CLEAN RUNS\n";
		if (!@{$clean}) {
			print "  none\n";
		}
		else {
			foreach my $run ( @{$clean} ) {
				printf "  %s  conv=%s  q: %s  actions: %s  terminal: %s\n",
					_format_time($run->{'started_at'}),
					(length($run->{'conversation'} // '') ? $run->{'conversation'} : '-'),
					(length($run->{'question'} // '') ? $run->{'question'} : '(none)'),
					(@{ $run->{'actions'} } ? join(' ', @{ $run->{'actions'} }) : '(none)'),
					(defined $run->{'terminal'} ? $run->{'terminal'} : 'none');
			}
		}
	}

	print "\ndone - nothing written.\n";
}

# Open the database read-only. The URI form is the primary path; a build that
# does not accept a URI falls back to a normal handle with query_only set, so
# the audit still cannot write.
sub _open_readonly {
	my ($path) = @_;
	my $dbh = eval {
		DBI->connect("dbi:SQLite:uri=file:$path?mode=ro", '', '',
			{ RaiseError => 1, PrintError => 0 });
	};
	return $dbh if $dbh;
	$dbh = eval {
		DBI->connect("dbi:SQLite:dbname=$path", '', '',
			{ RaiseError => 1, PrintError => 0 });
	};
	if ($dbh) {
		eval { $dbh->do('PRAGMA query_only=ON') };
	}
	return $dbh;
}

sub main {
	my (@argv) = @_;
	my %opt = (
		db => './database/jawnos.db', days => 7, json => 0, verbose => 0,
		strict => 0, conversation => '', limit => 0, help => 0,
		since => undef, device => '',
	);
	for (my $i = 0; $i < @argv; $i++) {
		my $arg = $argv[$i];
		if ($arg eq '--db') {
			unless (defined $argv[$i + 1]) {
				print STDERR "guide completion audit: --db needs a path\n";
				return 2;
			}
			$opt{'db'} = $argv[++$i];
		}
		elsif ($arg eq '--days' || $arg eq '--limit') {
			my $value = $argv[$i + 1];
			unless (defined $value && $value =~ /^\d+$/) {
				print STDERR "guide completion audit: $arg needs a whole number\n";
				return 2;
			}
			$opt{ substr($arg, 2) } = $argv[++$i];
		}
		elsif ($arg eq '--since') {
			my $value = $argv[$i + 1];
			if (!defined $value || !length $value) {
				print STDERR "guide completion audit: --since needs a time (epoch ms, epoch seconds, or YYYY-MM-DD[ HH:MM[:SS]])\n";
				return 2;
			}
			my ($ms) = _parse_since($value);
			unless (defined $ms) {
				print STDERR "guide completion audit: cannot read --since '$value' (use epoch ms, epoch seconds, or YYYY-MM-DD[ HH:MM[:SS]])\n";
				return 2;
			}
			$opt{'since'} = $ms;
			$i++;
		}
		elsif ($arg eq '--device') {
			unless (defined $argv[$i + 1]) {
				print STDERR "guide completion audit: --device needs a name\n";
				return 2;
			}
			$opt{'device'} = $argv[++$i];
		}
		elsif ($arg eq '--conversation' && defined $argv[$i + 1]) { $opt{'conversation'} = $argv[++$i] }
		elsif ($arg eq '--json') { $opt{'json'} = 1 }
		elsif ($arg eq '--verbose') { $opt{'verbose'} = 1 }
		elsif ($arg eq '--strict') { $opt{'strict'} = 1 }
		elsif ($arg eq '--help' || $arg eq '-h') { $opt{'help'} = 1 }
		else {
			print STDERR "guide completion audit: unknown option '$arg'\n";
			return 2;
		}
	}
	$opt{'days'} = 7 unless $opt{'days'} > 0;

	if ($opt{'help'}) {
		print <<'USAGE';
guide_completion_audit.pl - find Guide runs that did not complete (read-only)

  perl scripts/guide_completion_audit.pl [--db PATH] [--days N] [--json]
                                         [--since TIME] [--device NAME]
                                         [--verbose] [--strict]
                                         [--conversation NAME] [--limit N]

  --db PATH          database to read (default ./database/jawnos.db)
  --days N           how many days back to read (default 7)
  --since TIME       read turns at or after TIME instead of --days. TIME is
                     epoch milliseconds (13 digits), epoch seconds (10 digits),
                     or YYYY-MM-DD[ HH:MM[:SS]] in the box's local zone
  --device NAME      read one device's turns only (guide_turn.device exactly)
  --json             print the report as one JSON object
  --verbose          also list runs that completed cleanly
  --strict           exit 1 when any finding is present
  --conversation NAME  read one conversation only
  --limit N          show at most N findings (default all)
  --help             this text

Reads guide_turn and the __president/guide_rules setting, and flags a run that
spent the six-action cap, repeated the same failed action shape, retried after a
success, staged the same write again on its confirmation, has no terminal
say/ask/done, staged a write for an app with a no-confirmation rule, or missed a
bare-pronoun / explicit-recall question. Writes nothing.
USAGE
		return 0;
	}

	require DBI;
	my $db_path = $opt{'db'};
	unless (defined $db_path && length $db_path && -e $db_path) {
		print STDERR "guide completion audit: no database at " . ($db_path || '(unknown path)') . "\n";
		return 2;
	}
	my $dbh = _open_readonly($db_path);
	unless ($dbh) {
		print STDERR "guide completion audit: cannot open $db_path read-only: $@\n";
		return 2;
	}

	my $now = int(time() * 1000);
	my $since = defined $opt{'since'} ? $opt{'since'} : $now - $opt{'days'} * 86400 * 1000;
	my $sql = 'select rowid as _rowid, * from guide_turn'
		. " where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and coalesce(path, '') <> 'semantic_shadow'";
	my @bind = ($since, $now);
	if (length $opt{'conversation'}) {
		$sql .= ' and conversation = ?';
		push @bind, $opt{'conversation'};
	}
	if (length $opt{'device'}) {
		$sql .= ' and device = ?';
		push @bind, $opt{'device'};
	}
	$sql .= ' order by conversation asc, cast(timestamp as integer) asc, rowid asc';
	my $rows = eval { $dbh->selectall_arrayref($sql, { Slice => {} }, @bind) };
	unless (defined $rows) {
		print STDERR "guide completion audit: the turn ledger could not be read: $@\n";
		return 2;
	}

	# The rules tell the audit which apps already asked not to be confirmed.
	# A missing row, a missing table or unreadable JSON is simply no rule.
	my $rules = [];
	my $raw = eval {
		$dbh->selectrow_array(
			q{select value from settings where app = ? and setting = ? order by rowid desc limit 1},
			undef, '__president', 'guide_rules');
	};
	if (defined $raw && length $raw) {
		my $decoded = eval { JSON::PP::decode_json($raw) };
		$rules = $decoded if ref $decoded eq 'ARRAY';
	}

	my $report = guide_completion_report($rows, $now,
		days => $opt{'days'},
		since => $since,
		device => $opt{'device'},
		limit => $opt{'limit'},
		rules => $rules,
		include_clean => ($opt{'verbose'} && !$opt{'json'}) ? 1 : 0,
	);

	if ($opt{'json'}) {
		delete $report->{'finding_count'};
		print JSON::PP->new->canonical->encode($report), "\n";
	}
	else {
		guide_completion_print($report, database => $db_path, verbose => $opt{'verbose'},
			since_given => defined $opt{'since'} ? 1 : 0);
	}

	my $any = grep { $report->{'summary'}{$_} } @FLAG_ORDER;
	return ($opt{'strict'} && $any) ? 1 : 0;
}

exit(main(@ARGV)) unless caller;

1;
