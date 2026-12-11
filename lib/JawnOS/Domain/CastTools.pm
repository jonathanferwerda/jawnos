package subs;

# The Guide cast's own reads: every character has a small read-only tool backed
# by the house's existing readers. They are reads, never writes, so they need no
# confirmation and no new table. The Guide's registry declares them
# (perl/gb/guide_tools.jawncode); the associate and the voice call this one
# function, so every surface behaves the same.
#
# params carries query/period; opts carries chip_id, the screen the turn belongs
# to, so the readers keep their usual Help visibility rules. The health reads
# (Pillow, the Doctor, the Disoriented Cat) sit behind Health's padlock: if the
# padlock state cannot be read, they refuse.

use strict;
use warnings;
use JSON::PP ();

my @CAST_TOOLS = qw(
	jawn_house
	froggoli_quick shrobbes_stores pillow_rest president_record sun_day strawbeery_kitchen
	leonard_wander appetite_wants alien_outside canary_alerts squirrelly_lost
	madam_quiet doctor_check scarapy_route lilys_boyfriend_company disoriented_cat_gentle
);
my %CAST_TOOL = map { $_ => 1 } @CAST_TOOLS;

sub cast_tool_names { return [ @CAST_TOOLS ]; }

sub _cast_clean {
	my ($text, $limit) = @_;
	$text = '' unless defined $text && !ref $text;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	$limit = 120 unless defined $limit && $limit =~ /^\d+$/;
	$text = substr($text, 0, $limit) if length $text > $limit;
	return $text;
}

sub _cast_speech {
	my ($r) = @_;
	return '' unless ref $r eq 'HASH';
	return '' unless $r->{'handled'} || $r->{'ok'};
	my $speech = $r->{'speech'};
	return '' if !defined $speech || ref $speech;
	return _cast_clean($speech, 900);
}

sub _cast_join {
	my (@parts) = @_;
	my @keep = grep { defined $_ && length $_ } @parts;
	return join(' ', @keep);
}

sub _cast_list {
	my ($label, $items) = @_;
	my @items = grep { defined $_ && !ref $_ && length $_ } @{ ref $items eq 'ARRAY' ? $items : [] };
	return '' unless @items;
	my $shown = 8;
	my $text = $label . ': ' . join(', ', @items[0 .. (@items < $shown ? $#items : $shown - 1)]);
	$text .= ' and ' . (scalar(@items) - $shown) . ' more' if @items > $shown;
	return $text . '.';
}

sub _cast_health_unlocked {
	my $locked = eval { Manager::padlock_global_locked() };
	return (defined $locked && !$locked) ? 1 : 0;
}

sub _cast_market_speech {
	my ($which) = @_;
	$which = '' unless defined $which && !ref $which;
	# The Market app's own shopping list setting. Reading it here rather than the
	# Manager helper keeps this a domain read and lets a domain test see it.
	my $raw = eval { &subs::setting_grabber({ app => 'market', setting => 'shopping_list' }) };
	my $list = eval { JSON::PP::decode_json($raw) } || [];
	return '' unless ref $list eq 'ARRAY';
	my (@need, @want);
	for my $item (@{$list}) {
		next unless ref $item eq 'HASH';
		my $text = _cast_clean($item->{'text'}, 80);
		next unless length $text;
		my $is_want = lc($item->{'kind'} // '') eq 'want';
		next if $which eq 'want' && !$is_want;
		next if $which eq 'need' && $is_want;
		if ($is_want) { push @want, $text; }
		else { push @need, $text; }
	}
	return _cast_join(
		_cast_list('Needed at the store', \@need),
		_cast_list('On the wish list', \@want),
	);
}

sub _cast_records_search {
	my ($query, $chip) = @_;
	return '' unless defined $query && !ref $query && length $query;
	my $found = eval { Manager::help_search($query, $chip) };
	if (ref $found eq 'HASH') {
		my $summary = eval { Manager::help_search_summary($found) };
		$summary = _cast_clean($summary, 500);
		if (length $summary && $summary ne 'nothing found') {
			return 'In the records, ' . $query . ': ' . $summary . '.';
		}
		return 'I did not find ' . $query . ' in the records.';
	}
	return 'I could not search the records for ' . $query . '.';
}

sub _cast_brief_speech {
	my ($chip) = @_;
	return _cast_speech(eval { &subs::records_brief({ chip_id => $chip }) });
}

sub _cast_rest_days {
	my ($derived) = @_;
	my @days;
	if (ref $derived eq 'HASH' && ref $derived->{'suggest_rest'} eq 'ARRAY') {
		for my $fact (@{ $derived->{'suggest_rest'} }) {
			next unless ref $fact eq 'ARRAY';
			my $day = $fact->[2];
			next unless defined $day && !ref $day && length $day;
			push @days, _cast_clean($day, 20);
		}
	}
	return @days;
}

sub _cast_recur_speech {
	my ($derived) = @_;
	return '' unless ref $derived eq 'HASH' && ref $derived->{'recur'} eq 'ARRAY';
	my (@parts, %seen);
	for my $fact (@{ $derived->{'recur'} }) {
		next unless ref $fact eq 'ARRAY';
		my $zone = _cast_clean($fact->[2], 30);
		my $kind = _cast_clean($fact->[3], 30);
		my $count = _cast_clean($fact->[4], 10);
		next unless length $zone && length $kind;
		my $key = lc($zone . '|' . $kind);
		next if $seen{$key}++;
		push @parts, 'Recurring ' . $kind . ' in the ' . $zone . ' '
			. (length $count ? $count : 'three') . ' times in the last 72 hours.';
	}
	return _cast_join(@parts);
}

sub _cast_health_derive {
	my $now = &subs::rightNow();
	return eval { &subs::health_logic_derive({ since => $now - 7 * 24 * 60 * 60 * 1000, now => $now }) } || {};
}

sub _cast_rest_speech {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, error => 'Health is locked. Unlock it first.' }
		unless _cast_health_unlocked();
	my $derived = _cast_health_derive();
	my @days = _cast_rest_days($derived);
	my $sleep = _cast_speech(eval {
		&subs::voice_funnel_measure_answer('how did I sleep last night', { chip_id => $opts->{'chip_id'} })
	});
	my @parts;
	push @parts, 'Rest is suggested on ' . join(', ', @days) . '.' if @days;
	push @parts, $sleep if length $sleep;
	my $speech = _cast_join(@parts);
	$speech = 'I do not see a rest suggestion for the week, and I have no sleep reading.' unless length $speech;
	return { ok => 1, speech => $speech };
}

sub _cast_doctor_speech {
	my ($meta) = @_;
	return { ok => 0, error => 'Health is locked. Unlock it first.' }
		unless _cast_health_unlocked();
	my $measure = _cast_speech(eval {
		&subs::voice_funnel_measure_answer('what did I measure today', $meta)
	});
	my $recur = _cast_recur_speech(_cast_health_derive());
	my $speech = _cast_join($measure, $recur);
	$speech = 'I do not see a measurement today or a recurring pattern this week.' unless length $speech;
	return { ok => 1, speech => $speech };
}

sub _cast_gentle_speech {
	my ($meta) = @_;
	return { ok => 0, error => 'Health is locked. Unlock it first.' }
		unless _cast_health_unlocked();
	my $derived = _cast_health_derive();
	my @days = _cast_rest_days($derived);
	my $recur = _cast_recur_speech($derived);
	my @parts;
	push @parts, 'A gentler day is suggested on ' . join(', ', @days) . '.' if @days;
	push @parts, $recur if length $recur;
	my $speech = _cast_join(@parts);
	$speech = 'Nothing in the week calls for a gentler day.' unless length $speech;
	return { ok => 1, speech => $speech };
}

sub cast_tool {
	my ($tool, $params, $opts) = @_;
	$params = {} unless ref $params eq 'HASH';
	$opts = {} unless ref $opts eq 'HASH';
	$tool = '' unless defined $tool && !ref $tool;
	$tool = lc $tool;
	$tool =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'I do not have that read.' } unless $CAST_TOOL{$tool};
	my $query = _cast_clean($params->{'query'}, 80);
	my $chip = (defined $opts->{'chip_id'} && !ref $opts->{'chip_id'}) ? $opts->{'chip_id'} : '';
	my $meta = { chip_id => $chip };

	if ($tool eq 'jawn_house' || $tool eq 'alien_outside') {
		my $speech = _cast_brief_speech($chip);
		$speech = 'I have nothing to report right now.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'froggoli_quick') {
		my $task = _cast_speech(eval { &subs::voice_funnel_task_answer('what is the next thing on my list', $meta) });
		my $next = _cast_speech(eval { &subs::voice_funnel_agenda_answer('what is my next appointment', $meta) });
		my $speech = _cast_join($task, $next);
		$speech = 'I could not find a next task or appointment right now.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'shrobbes_stores' || $tool eq 'squirrelly_lost') {
		my @parts;
		push @parts, _cast_records_search($query, $chip) if length $query;
		if ($tool eq 'shrobbes_stores') {
			my $market = _cast_market_speech();
			push @parts, $market if length $market;
		}
		else {
			my $note = _cast_speech(eval { &subs::voice_funnel_note_answer('read my last note', $meta) });
			push @parts, $note if length $note;
			push @parts, 'Tell me what is lost and I will look for it.' unless length $query;
		}
		my $speech = _cast_join(@parts);
		$speech = 'The store list is empty.' if !length $speech && $tool eq 'shrobbes_stores';
		$speech = 'I have no note to read and nothing was named to look for.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'pillow_rest') {
		my $r = _cast_rest_speech($opts);
		$r->{'tool'} = $tool;
		return $r;
	}

	if ($tool eq 'president_record') {
		my $today = _cast_speech(eval { &subs::voice_funnel_agenda_answer("what's on today", $meta) });
		my $next = _cast_speech(eval { &subs::voice_funnel_agenda_answer('what is my next appointment', $meta) });
		my $due = _cast_speech(eval { &subs::voice_funnel_task_answer("what's due today", $meta) });
		my $speech = _cast_join($today, $next, $due);
		$speech = 'The day has no appointments, no next appointment and no tasks due.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'sun_day' || $tool eq 'leonard_wander') {
		my $weather = _cast_speech(eval { &subs::voice_funnel_weather_answer('now', 'now', '') });
		my $today = $tool eq 'sun_day'
			? _cast_speech(eval { &subs::voice_funnel_agenda_answer("what's on today", $meta) })
			: _cast_speech(eval { &subs::voice_funnel_place_answer('where did i go today', $meta) });
		my $speech = _cast_join($weather, $today);
		$speech = $tool eq 'sun_day'
			? 'I could not read the weather or the day.'
			: 'I could not read the weather or where you went today.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'strawbeery_kitchen' || $tool eq 'appetite_wants') {
		my @parts;
		my $market = _cast_market_speech($tool eq 'appetite_wants' ? 'want' : '');
		push @parts, $market if length $market;
		my $topic = length $query ? $query : ($tool eq 'appetite_wants' ? 'snacks' : 'dinner');
		my $note = _cast_speech(eval { &subs::voice_funnel_note_answer('what did I note about ' . $topic, $meta) });
		push @parts, $note if length $note;
		my $speech = _cast_join(@parts);
		$speech = $tool eq 'appetite_wants'
			? 'The wish list is empty and I have no note about snacks.'
			: 'The kitchen list is empty and I have no note about dinner.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'canary_alerts') {
		my $due = _cast_speech(eval { &subs::voice_funnel_task_answer("what's due today", $meta) });
		my $expired = _cast_speech(eval { &subs::voice_funnel_task_answer('what tasks have expired', $meta) });
		my $speech = _cast_join($due, $expired);
		$speech = 'Nothing is due today and no task has expired.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'madam_quiet' || $tool eq 'scarapy_route') {
		my $here = _cast_speech(eval { &subs::voice_funnel_place_answer('where am i', $meta) });
		my $other = $tool eq 'madam_quiet'
			? _cast_speech(eval { &subs::voice_funnel_agenda_answer('what is my next appointment', $meta) })
			: _cast_speech(eval { &subs::voice_funnel_place_answer('where did i go today', $meta) });
		my $speech = _cast_join($here, $other);
		$speech = $tool eq 'madam_quiet'
			? 'I could not find where you are or what is next.'
			: 'I could not work out where you are or where you went.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'doctor_check') {
		my $r = _cast_doctor_speech($meta);
		$r->{'tool'} = $tool;
		return $r;
	}

	if ($tool eq 'disoriented_cat_gentle') {
		my $r = _cast_gentle_speech($meta);
		$r->{'tool'} = $tool;
		return $r;
	}

	if ($tool eq 'lilys_boyfriend_company') {
		my $people = _cast_speech(eval {
			&subs::voice_recall_action({ mode => 'people', period => 'today' }, $meta)
		});
		my $next = _cast_speech(eval { &subs::voice_funnel_agenda_answer('what is my next appointment', $meta) });
		my $speech = _cast_join($people, $next);
		$speech = 'I could not find who you saw today or what is next.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	return { ok => 0, error => 'I do not have that read.' };
}

1;
