package subs;

# The Guide cast's own reads: each make-believe character has a small read-only
# tool backed by the house's existing readers. They are reads, never writes, so
# they need no confirmation and no new table. The Guide's registry declares them
# (perl/gb/guide_tools.jawncode); the associate and the voice call this one
# function, so every surface behaves the same.
#
# params carries query/period; opts carries chip_id, the screen the turn belongs
# to, so the readers keep their usual Help visibility rules. pillow_rest sits
# behind Health's padlock: if the padlock state cannot be read, it refuses.

use strict;
use warnings;
use JSON::PP ();

my @CAST_TOOLS = qw(
	froggoli_quick shrobbes_stores pillow_rest
	president_record sun_day strawbeery_kitchen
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
	return '' unless ref $r eq 'HASH' && $r->{'handled'};
	my $speech = $r->{'speech'};
	return '' if !defined $speech || ref $speech;
	return _cast_clean($speech, 800);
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

sub _cast_market_speech {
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
		if (lc($item->{'kind'} // '') eq 'want') { push @want, $text; }
		else { push @need, $text; }
	}
	return _cast_join(
		_cast_list('Needed at the store', \@need),
		_cast_list('On the wish list', \@want),
	);
}

sub _cast_rest_speech {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $locked = eval { Manager::padlock_global_locked() };
	return { ok => 0, error => 'Health is locked. Unlock it first.' }
		unless defined $locked && !$locked;
	my $now = &subs::rightNow();
	my $derived = eval { &subs::health_logic_derive({ since => $now - 7 * 24 * 60 * 60 * 1000, now => $now }) };
	my @days;
	if (ref $derived eq 'HASH' && ref $derived->{'suggest_rest'} eq 'ARRAY') {
		for my $fact (@{ $derived->{'suggest_rest'} }) {
			next unless ref $fact eq 'ARRAY';
			my $day = $fact->[2];
			next unless defined $day && !ref $day && length $day;
			push @days, _cast_clean($day, 20);
		}
	}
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

	if ($tool eq 'froggoli_quick') {
		my $task = _cast_speech(eval { &subs::voice_funnel_task_answer('what is the next thing on my list', $meta) });
		my $next = _cast_speech(eval { &subs::voice_funnel_agenda_answer('what is my next appointment', $meta) });
		my $speech = _cast_join($task, $next);
		$speech = 'I could not find a next task or appointment right now.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'shrobbes_stores') {
		my @parts;
		if (length $query) {
			my $found = eval { Manager::help_search($query, $chip) };
			if (ref $found eq 'HASH') {
				my $summary = eval { Manager::help_search_summary($found) };
				$summary = _cast_clean($summary, 500);
				if (length $summary && $summary ne 'nothing found') {
					push @parts, 'In the records, ' . $query . ': ' . $summary . '.';
				}
				else {
					push @parts, 'I did not find ' . $query . ' in the records.';
				}
			}
			else {
				push @parts, 'I could not search the records for ' . $query . '.';
			}
		}
		my $market = _cast_market_speech();
		push @parts, $market if length $market;
		my $speech = _cast_join(@parts);
		$speech = 'The store list is empty.' unless length $speech;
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

	if ($tool eq 'sun_day') {
		my $weather = _cast_speech(eval { &subs::voice_funnel_weather_answer('now', 'now', '') });
		my $today = _cast_speech(eval { &subs::voice_funnel_agenda_answer("what's on today", $meta) });
		my $speech = _cast_join($weather, $today);
		$speech = 'I could not read the weather or the day.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	if ($tool eq 'strawbeery_kitchen') {
		my @parts;
		my $market = _cast_market_speech();
		push @parts, $market if length $market;
		my $topic = length $query ? $query : 'dinner';
		my $note = _cast_speech(eval { &subs::voice_funnel_note_answer('what did I note about ' . $topic, $meta) });
		push @parts, $note if length $note;
		my $speech = _cast_join(@parts);
		$speech = 'The kitchen list is empty and I have no note about dinner.' unless length $speech;
		return { ok => 1, tool => $tool, speech => $speech };
	}

	return { ok => 0, error => 'I do not have that read.' };
}

1;
