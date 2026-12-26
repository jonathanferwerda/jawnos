package subs;

# The Guide's appointments answers: what the appointment log holds, as the
# panels show it - a day or period listed, the next and upcoming rows, the
# recent past, one appointment read in full (its app, type, when, duration,
# status, amount/total, project and club and note), counts by app, status or
# type, the booked time in a period per app, a word search over notes and
# type, and a free/busy window read through life_free_busy's own overlap
# rule. Read-only and bounded.
#
# This does not duplicate the neighbours that already own their shapes:
# `agenda` keeps the spoken today/next calendar shapes (its event types
# only), `recall` keeps the spoken analytics (what I was doing, the longest,
# how long I spent, who I saw), `history` keeps last-saw, and plain money
# questions - balances, spend, amounts in the ledger - stay money /
# accounting_query's. The fast path declines those shapes; this tool
# answers its own modes when the model calls it. Writing stays with the
# staged appointment tools (create, remind, update, delete, stop, undo,
# promote) and the start/delayed plans in help.pl: no appointments_intent_plan
# is added, because every unambiguous write shape is already staged by those
# tools and the remaining shapes (an unnamed delete, a two-write compound)
# are ambiguous and must decline. Nothing here writes to the table.
#
# Rows are visibility-gated exactly as the agenda gate gates them: the
# app must be visible on this device and a private row is read only while
# the private grant is open.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Scalar::Util qw(blessed);

sub _guide_appointments_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_appointments_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_appointments_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $when = localtime(int($ms / 1000))->strftime('%A, %B %d, %Y at %I:%M %p');
	$when =~ s/ at 0(\d)/ at $1/;
	return $when;
}

sub _guide_appointments_clock {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $clock = localtime(int($ms / 1000))->strftime('%I:%M%p');
	$clock =~ s/^0//;
	$clock = lc $clock;
	$clock =~ s/:00(?=[ap]m\z)//;
	return $clock;
}

sub _guide_appointments_text {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/<[^>]*>/ /g;
	$v =~ s/&nbsp;/ /g;
	$v =~ s/&amp;/&/g;
	$v =~ s/&gt;/>/g;
	$v =~ s/&lt;/</g;
	$v =~ s/&quot;/"/g;
	$v =~ s/&#39;/'/g;
	$v =~ s/\s+/ /g;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_appointments_label {
	my ($row) = @_;
	return 'appointment' unless ref $row eq 'HASH';
	my $title = _guide_appointments_text($row->{'notes'} // '');
	if (length $title) {
		if (length($title) > 80) {
			my (@kept, $chars);
			foreach my $word (split / /, $title) {
				my $add = @kept ? 1 + length($word) : length($word);
				last if ($chars // 0) + $add > 80;
				push @kept, $word;
				$chars += $add;
			}
			$title = join ' ', @kept;
			$title =~ s/\s+$//g;
		}
		return $title;
	}
	my $app = $row->{'app'} // '';
	my $label = eval { &subs::format_name($app) } || $app;
	return length $label ? $label : 'appointment';
}

sub _guide_appointments_app_name {
	my ($app) = @_;
	my $name = eval { &subs::format_name($app) };
	return (defined $name && length $name) ? $name : ($app // '');
}

sub _guide_appointments_visible {
	my ($row, $device, $private_open) = @_;
	return 0 unless ref $row eq 'HASH';
	my $app = $row->{'app'} // '';
	return 0 unless length $app;
	my $visible = eval { &Manager::help_app_visible($app, $device) };
	$visible = 1 if $@;
	return 0 unless $visible;
	return 0 if (eval { &subs::appointment_private_now($row) } || 0) && !$private_open;
	return 1;
}

# Every appointment row the panels read, newest query bounded. The columns
# are the appointment_details/wrapper fields: app, type, timestamp,
# duration, stop, warranty/ost, project, quantity, amount/total, notes.
sub _guide_appointments_rows {
	my ($device) = @_;
	my $rows = eval {
		&subs::db_query(
			'select uuid, app, type, subtype, timestamp, duration, stop_timestamp, status, notes, start_notes, end_notes, amount, total, quantity, unit, account, vendor, project, club, movement, pos, warranty, ost, source from appointments where cast(timestamp as integer) >= 0 order by cast(timestamp as integer) asc limit 2000'
		)->hashes;
	} || [];
	$rows = $rows->to_array if blessed($rows) && $rows->can('to_array');
	$rows = [] unless ref $rows eq 'ARRAY';
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	my @kept;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		next unless defined $row->{'timestamp'} && $row->{'timestamp'} =~ /^\d+$/;
		next unless _guide_appointments_visible($row, $device, $private_open);
		$row->{'ts'} = 0 + $row->{'timestamp'};
		push @kept, $row;
	}
	return \@kept;
}

# Resolve a spoken app/person/place name to the one appointment app it names
# among the rows: by its own key, by recall's resolver for that house, or by
# the formatted name. '' when nothing settles.
sub _guide_appointments_resolve_app {
	my ($name, $rows, $kind) = @_;
	$name = _guide_appointments_clean($name);
	return '' unless length $name;
	my $key = eval { &subs::unformat_name($name) } || '';
	my %apps;
	foreach my $row (@{$rows}) {
		$apps{ $row->{'app'} } = 1 if length($row->{'app'} // '');
		if (length $key && ($row->{'app'} // '') eq $key) {
			return $key;
		}
	}
	my $resolved = '';
	if (($kind // '') eq 'person') {
		$resolved = eval { &subs::_recall_resolve_person($name, '') } || '';
	}
	$resolved = eval { &subs::_recall_resolve_app($name, '') } || '' unless length $resolved;
	return $resolved if length $resolved && $apps{$resolved};
	my $want = lc $name;
	my @hits;
	foreach my $app (sort keys %apps) {
		my $spoken = lc _guide_appointments_app_name($app);
		push @hits, $app if $spoken eq $want || $want eq lc $app;
	}
	return $hits[0] if @hits == 1;
	# A spoken name one or two letters off still names the app when one wins
	# clearly; two near names stay unresolved for the Guide.
	my @near;
	foreach my $app (sort keys %apps) {
		my $s = &subs::guide_name_near_score($name, $app);
		my $sn = &subs::guide_name_near_score($name, _guide_appointments_app_name($app));
		$s = $sn if $sn > $s;
		push @near, [ $app, $s ] if $s >= 0.75;
	}
	if (@near) {
		@near = sort { $b->[1] <=> $a->[1] } @near;
		return $near[0][0] if scalar @near == 1 || $near[0][1] - $near[1][1] >= 0.05;
	}
	return '';
}

sub _guide_appointments_period {
	my ($period, $anchor) = @_;
	$period = lc _guide_appointments_clean($period);
	$period =~ s/_/ /g;
	$period =~ s/\s+/ /g;
	$period = 'today' unless length $period;
	return (0, $anchor + 1, 'all time') if $period =~ /^(?:all(?: time)?|ever|total)$/;
	my ($begin, $end, $label) = eval { &subs::_guide_warehouse_period_bounds($period, $anchor) };
	if (defined $begin && defined $end) {
		return ($begin, $end, $period);
	}
	my $unit = $period =~ /week/ ? 'week' : $period =~ /month/ ? 'month' : $period =~ /year/ ? 'year' : 'day';
	my $off = $period =~ /yesterday|last/ ? -1 : $period =~ /tomorrow|next/ ? 1 : 0;
	my $at = $anchor;
	if ($off < 0) {
		my ($today) = &subs::period_bounds($unit, $anchor);
		$at = $today - 1 if defined $today;
	}
	elsif ($off > 0) {
		my (undef, $end0) = &subs::period_bounds($unit, $anchor);
		$at = $end0 if defined $end0;
	}
	my ($b, $e) = &subs::period_bounds($unit, $at);
	return ($b, $e, $period) if defined $b && defined $e;
	return ();
}

sub _guide_appointments_match {
	my ($row, $want) = @_;
	# $want: {app, project, club, type, status, q}
	if (length($want->{'app'} // '')) {
		return 0 unless ($row->{'app'} // '') eq $want->{'app'};
	}
	if (length($want->{'project'} // '')) {
		my $cell = lc _guide_appointments_clean($row->{'project'} // '');
		my $needle = lc _guide_appointments_clean($want->{'project'});
		my $key = eval { &subs::unformat_name($needle) } || $needle;
		return 0 unless $cell eq $needle || $cell eq $key || index($cell, $needle) >= 0
			|| &subs::guide_name_near_score($needle, $cell) >= 0.75;
	}
	if (length($want->{'club'} // '')) {
		my $cell = lc _guide_appointments_clean($row->{'club'} // '');
		my $needle = lc _guide_appointments_clean($want->{'club'});
		my $key = eval { &subs::unformat_name($needle) } || $needle;
		return 0 unless $cell eq $needle || $cell eq $key || index($cell, $needle) >= 0
			|| &subs::guide_name_near_score($needle, $cell) >= 0.75;
	}
	if (length($want->{'type'} // '')) {
		return 0 unless lc($row->{'type'} // '') eq lc($want->{'type'});
	}
	if (length($want->{'status'} // '')) {
		return 0 unless lc($row->{'status'} // '') eq lc($want->{'status'});
	}
	if (length($want->{'q'} // '')) {
		my $hay = lc join ' ', map { _guide_appointments_text($_ // '') }
			($row->{'notes'}, $row->{'type'}, $row->{'subtype'}, $row->{'app'},
			$row->{'project'}, $row->{'club'}, $row->{'vendor'}, $row->{'status'});
		my $needle = lc _guide_appointments_clean($want->{'q'});
		return 0 unless index($hay, $needle) >= 0;
	}
	return 1;
}

sub _guide_appointments_duration_ms {
	my ($row) = @_;
	my $d = $row->{'duration'};
	return 0 unless defined $d && !ref $d && "$d" =~ /^-?\d+(?:\.\d+)?$/;
	return abs(int($d + 0));
}

sub _guide_appointments_duration_text {
	my ($ms) = @_;
	return '' unless defined $ms && $ms > 0;
	my $spoken = eval { &subs::duration_sayer($ms / 1000) };
	return defined $spoken ? $spoken : '';
}

sub _guide_appointments_line {
	my ($row, $with_day) = @_;
	my $text = _guide_appointments_clock($row->{'ts'});
	$text = localtime(int($row->{'ts'} / 1000))->strftime('%a %b %d') . ' ' . $text if $with_day;
	$text .= ' ' . _guide_appointments_label($row);
	my $app = _guide_appointments_app_name($row->{'app'});
	my $label = _guide_appointments_label($row);
	$text .= ' (' . $app . ')' if length $app && lc $app ne lc $label;
	my $dur = _guide_appointments_duration_text(_guide_appointments_duration_ms($row));
	$text .= ' for ' . $dur if length $dur;
	return $text;
}

sub _guide_appointments_one_text {
	my ($row) = @_;
	my @parts;
	push @parts, _guide_appointments_label($row);
	my $app = _guide_appointments_app_name($row->{'app'});
	push @parts, $app if length $app;
	my $type = _guide_appointments_clean($row->{'type'} // '');
	push @parts, $type if length $type;
	my $speech = join(', ', @parts) . ' at ' . _guide_appointments_when($row->{'ts'});
	my $dur = _guide_appointments_duration_text(_guide_appointments_duration_ms($row));
	$speech .= ', for ' . $dur if length $dur;
	my $stop = $row->{'stop_timestamp'};
	if (defined $stop && !ref $stop && "$stop" =~ /^\d+$/ && $stop + 0 > $row->{'ts'}) {
		$speech .= ', ending ' . _guide_appointments_when(0 + $stop);
	}
	my @extra;
	push @extra, 'status ' . $row->{'status'} if length _guide_appointments_clean($row->{'status'} // '');
	if (length _guide_appointments_clean($row->{'project'} // '')) {
		push @extra, 'project ' . _guide_appointments_app_name($row->{'project'});
	}
	if (length _guide_appointments_clean($row->{'club'} // '')) {
		push @extra, 'club ' . _guide_appointments_app_name($row->{'club'});
	}
	if (length _guide_appointments_clean($row->{'vendor'} // '')) {
		push @extra, 'vendor ' . _guide_appointments_app_name($row->{'vendor'});
	}
	if (length _guide_appointments_clean($row->{'account'} // '')) {
		push @extra, 'account ' . _guide_appointments_app_name($row->{'account'});
	}
	my $amount = _guide_appointments_clean($row->{'amount'} // '');
	$amount = _guide_appointments_clean($row->{'total'} // '') unless length $amount;
	if (length $amount && $amount =~ /^-?[0-9]+(?:\.[0-9]+)?$/) {
		my $unit = _guide_appointments_clean($row->{'unit'} // '');
		push @extra, 'amount ' . $amount . (length $unit ? ' ' . $unit : '');
	}
	if (length _guide_appointments_clean($row->{'quantity'} // '')) {
		push @extra, 'quantity ' . _guide_appointments_clean($row->{'quantity'});
	}
	$speech .= ' (' . join(', ', @extra) . ')' if @extra;
	my $note = _guide_appointments_text($row->{'notes'} // '');
	if (length $note) {
		$note = substr($note, 0, 280) . '...' if length $note > 280;
		my $label = _guide_appointments_label($row);
		$speech .= ': ' . $note if lc $note ne lc substr($label, 0, length $note);
	}
	return $speech . '.';
}

# Answer one appointments question. $args: mode (list, next, upcoming,
# recent, search, one, counts, duration, freebusy, status), period, app,
# person, place, project, club, q/search, type, status, uuid, group,
# start, end, count, timestamp. Returns {ok, speech} or {ok => 0, error}.
sub guide_appointments_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_appointments_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'list' unless length $mode;
	$mode = 'one' if $mode eq 'appointment' || $mode eq 'detail' || $mode eq 'document' || $mode eq 'read';
	$mode = 'next' if $mode eq 'next_appointment';
	$mode = 'upcoming' if $mode eq 'coming_up' || $mode eq 'future';
	$mode = 'recent' if $mode eq 'past' || $mode eq 'latest';
	$mode = 'search' if $mode eq 'find';
	$mode = 'counts' if $mode eq 'count';
	$mode = 'duration' if $mode eq 'total_time' || $mode eq 'time';
	$mode = 'freebusy' if $mode eq 'free_busy' || $mode eq 'busy' || $mode eq 'gaps';
	$mode = 'status' if $mode eq 'summary';
	my %known = map { $_ => 1 } qw(list next upcoming recent search one counts duration freebusy status);
	return { ok => 0, error => 'I could not read that appointments question.' } unless $known{$mode};

	my $anchor = _guide_appointments_num($args->{'timestamp'});
	if (defined $anchor && $anchor > 0 && $anchor < 100000000000) {
		$anchor *= 1000;
	}
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;
	$anchor = int($anchor);

	my $count = _guide_appointments_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	# Money totals stay with money/accounting_query: a counts/duration group
	# naming money, balance or spend is declined, never summed here.
	if ($mode eq 'counts') {
		my $group = lc _guide_appointments_clean($args->{'group'} // 'app');
		return { ok => 0, error => 'Money amounts stay with the money tool.' }
			if $group =~ /^(?:money|balance|spend|spending|amount|total_money)$/;
	}

	my $rows = _guide_appointments_rows($args->{'device'} // '');

	my %want;
	my $app_word = _guide_appointments_clean($args->{'app'} // '');
	my $person_word = _guide_appointments_clean($args->{'person'} // '');
	my $place_word = _guide_appointments_clean($args->{'place'} // '');
	if (length $app_word) {
		$want{'app'} = _guide_appointments_resolve_app($app_word, $rows, 'app');
		$want{'app'} = (eval { &subs::unformat_name($app_word) } || $app_word) unless length($want{'app'} // '');
	}
	if (length $person_word) {
		my $app = _guide_appointments_resolve_app($person_word, $rows, 'person');
		$want{'app'} = $app if length $app && !length($want{'app'} // '');
		$want{'person_unresolved'} = $person_word unless length($want{'app'} // '');
	}
	if (length $place_word) {
		my $app = _guide_appointments_resolve_app($place_word, $rows, 'place');
		$want{'app'} = $app if length $app && !length($want{'app'} // '');
		$want{'place_unresolved'} = $place_word unless length($want{'app'} // '');
	}
	$want{'project'} = _guide_appointments_clean($args->{'project'} // '');
	$want{'club'} = _guide_appointments_clean($args->{'club'} // '');
	$want{'type'} = _guide_appointments_clean($args->{'type'} // '');
	$want{'status'} = _guide_appointments_clean($args->{'status'} // '');
	$want{'q'} = _guide_appointments_clean($args->{'q'} // $args->{'search'} // '');

	my $filter_phrase = '';
	if (length $app_word) {
		$filter_phrase .= ' for ' . _guide_appointments_app_name($want{'app'} || $app_word);
	}
	elsif (length $person_word) {
		$filter_phrase .= ' with ' . ($want{'person_unresolved'} || _guide_appointments_app_name($want{'app'} // $person_word));
	}
	elsif (length $place_word) {
		$filter_phrase .= ' at ' . ($want{'place_unresolved'} || _guide_appointments_app_name($want{'app'} // $place_word));
	}
	if (length $want{'project'}) {
		$filter_phrase .= ' in project ' . _guide_appointments_app_name($want{'project'});
	}
	if (length $want{'club'}) {
		$filter_phrase .= ' in club ' . _guide_appointments_app_name($want{'club'});
	}

	my $period_word = _guide_appointments_clean($args->{'period'} // '');
	my ($begin, $end, $label) = _guide_appointments_period(length $period_word ? $period_word : 'today', $anchor);
	my @in_period = grep { $_->{'ts'} >= $begin && $_->{'ts'} < $end } @{$rows};
	my @filtered_period = grep { _guide_appointments_match($_, \%want) } @in_period;
	my @filtered_all = grep { _guide_appointments_match($_, \%want) } @{$rows};

	if ($mode eq 'freebusy') {
		my $start = _guide_appointments_num($args->{'start'});
		my $finish = _guide_appointments_num($args->{'end'});
		if (defined $start && $start > 0 && $start < 100000000000) { $start *= 1000; }
		if (defined $finish && $finish > 0 && $finish < 100000000000) { $finish *= 1000; }
		return { ok => 0, error => 'Name a start and an end for the free/busy check.' }
			unless defined $start && defined $finish && $finish > $start;
		return { ok => 0, error => 'That window is too long to check.' }
			if $finish - $start > 7 * 86400000;
		my $r = eval { &subs::life_free_busy(int($start), int($finish)) };
		return { ok => 0, error => 'I could not check that window.' }
			unless ref $r eq 'HASH' && $r->{'ok'};
		my $when = _guide_appointments_when(int($start));
		if (!$r->{'busy'}) {
			return { ok => 1, speech => 'You are free from ' . $when . ' to ' . _guide_appointments_clock(int($finish)) . '.' };
		}
		my @spoken = map {
			(length($_->{'label'} // '') ? $_->{'label'} : _guide_appointments_label($_))
				. ' from ' . _guide_appointments_clock($_->{'start'})
				. ' to ' . _guide_appointments_clock($_->{'end'})
		} @{ $r->{'rows'} || [] };
		return { ok => 1, speech => 'Not free ' . $when . ': ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'one') {
		my $uuid = _guide_appointments_clean($args->{'uuid'} // '');
		my $row;
		if (length $uuid) {
			my ($hit) = grep { ($_->{'uuid'} // '') eq $uuid } @{$rows};
			$row = $hit;
		}
		else {
			# Newest existing row matching the filters/words, else the next one.
			my @pool = @filtered_all;
			if (!@pool && length $want{'q'}) {
				@pool = @filtered_all;
			}
			my @future = grep { $_->{'ts'} >= $anchor } @pool;
			$row = @future ? $future[0] : $pool[-1];
			$row = $filtered_all[0] if !defined $row && @filtered_all;
		}
		return { ok => 1, speech => 'No appointment matches that.' } unless $row;
		return { ok => 1, speech => _guide_appointments_one_text($row) };
	}

	if ($mode eq 'next') {
		my ($hit) = grep { $_->{'ts'} >= $anchor } @filtered_all;
		return { ok => 1, speech => 'No upcoming appointment' . $filter_phrase . '.' } unless $hit;
		my $speech = 'Next appointment' . $filter_phrase . ': ' . _guide_appointments_label($hit)
			. ' at ' . _guide_appointments_when($hit->{'ts'});
		my $dur = _guide_appointments_duration_text(_guide_appointments_duration_ms($hit));
		$speech .= ', for ' . $dur if length $dur;
		my $app = _guide_appointments_app_name($hit->{'app'});
		$speech .= ' (' . $app . ')' if length $app && lc $app ne lc _guide_appointments_label($hit);
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'upcoming') {
		my @up = grep { $_->{'ts'} >= $anchor } @filtered_all;
		return { ok => 1, speech => 'No upcoming appointments' . $filter_phrase . '.' } unless @up;
		my @spoken = map { _guide_appointments_line($_, 1) } @up[0 .. (@up < $count ? $#up : $count - 1)];
		my $speech = 'Upcoming appointments' . $filter_phrase . ' (' . scalar(@up) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@up - $count) . ' more' if @up > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'recent') {
		my @past = grep { $_->{'ts'} < $anchor } @filtered_all;
		return { ok => 1, speech => 'No past appointments' . $filter_phrase . '.' } unless @past;
		my @desc = reverse @past;
		my @spoken = map { _guide_appointments_line($_, 1) } @desc[0 .. (@desc < $count ? $#desc : $count - 1)];
		my $speech = 'Recent appointments' . $filter_phrase . ' (' . scalar(@desc) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@desc - $count) . ' more' if @desc > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'search') {
		return { ok => 0, error => 'Name the words to search the appointments for.' }
			unless length $want{'q'};
		return { ok => 1, speech => 'No appointments match ' . $want{'q'} . '.' } unless @filtered_all;
		my @spoken = map { _guide_appointments_line($_, 1) }
			@filtered_all[0 .. (@filtered_all < $count ? $#filtered_all : $count - 1)];
		my $speech = scalar(@filtered_all) . ' appointment' . (@filtered_all == 1 ? '' : 's')
			. ' matching ' . $want{'q'} . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@filtered_all - $count) . ' more' if @filtered_all > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'counts') {
		my $group = lc _guide_appointments_clean($args->{'group'} // 'app');
		$group = 'app' unless $group =~ /^(?:app|status|type)$/;
		my %by;
		foreach my $row (@filtered_period) {
			my $key = $group eq 'app' ? _guide_appointments_app_name($row->{'app'})
				: $group eq 'status' ? (_guide_appointments_clean($row->{'status'} // '') || 'no status')
				: (_guide_appointments_clean($row->{'type'} // '') || 'no type');
			$by{$key}++;
		}
		my @spoken = map { $_ . ' (' . $by{$_} . ')' }
			sort { $by{$b} <=> $by{$a} || lc $a cmp lc $b } keys %by;
		my $speech = scalar(@filtered_period) . ' appointment' . (@filtered_period == 1 ? '' : 's')
			. $filter_phrase . ' ' . $label;
		$speech .= ': ' . join(', ', @spoken) . ' by ' . $group if @spoken;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'duration') {
		# Booked time: each row's own duration by size, the length it was
		# booked/measured for. Spoken "how long did I spend" analytics stay
		# recall's; the fast path declines them.
		my %by_app;
		my $total_ms = 0;
		my $n = 0;
		foreach my $row (@filtered_period) {
			my $ms = _guide_appointments_duration_ms($row);
			next unless $ms > 0;
			$n++;
			$total_ms += $ms;
			$by_app{ _guide_appointments_app_name($row->{'app'}) } += $ms;
		}
		my $total = _guide_appointments_duration_text($total_ms);
		return { ok => 1, speech => 'No booked time' . $filter_phrase . ' ' . $label . '.' }
			unless $n && length $total;
		my @spoken = map { $_ . ' ' . (_guide_appointments_duration_text($by_app{$_}) // '') }
			sort { $by_app{$b} <=> $by_app{$a} || lc $a cmp lc $b } keys %by_app;
		my $speech = 'Booked time' . $filter_phrase . ' ' . $label . ': ' . $total
			. ' across ' . $n . ' appointment' . ($n == 1 ? '' : 's');
		$speech .= ': ' . join(', ', @spoken) if @spoken > 1;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'status') {
		my ($hit) = grep { $_->{'ts'} >= $anchor } @{$rows};
		my @parts;
		push @parts, scalar(@filtered_period) . ' appointment' . (@filtered_period == 1 ? '' : 's') . ' ' . $label;
		if ($hit) {
			push @parts, 'next: ' . _guide_appointments_label($hit) . ' at ' . _guide_appointments_clock($hit->{'ts'});
		}
		else {
			push @parts, 'nothing upcoming';
		}
		my $upcoming = grep { $_->{'ts'} >= $anchor } @{$rows};
		push @parts, $upcoming . ' upcoming';
		return { ok => 1, speech => 'Appointments: ' . join('; ', @parts) . '.' };
	}

	# list: the period's rows, in time order.
	return { ok => 1, speech => 'No appointments' . $filter_phrase . ' ' . $label . '.' }
		unless @filtered_period;
	my @spoken = map { _guide_appointments_line($_, $period_word =~ /week|month|year|all/ ? 1 : 0) }
		@filtered_period[0 .. (@filtered_period < $count ? $#filtered_period : $count - 1)];
	my $speech = 'Appointments' . $filter_phrase . ' ' . $label . ' (' . scalar(@filtered_period) . '): '
		. join('; ', @spoken);
	$speech .= '; and ' . (@filtered_period - $count) . ' more' if @filtered_period > $count;
	return { ok => 1, speech => $speech . '.' };
}

# The visible appointment rows for the native Appointments screen, newest
# first and bounded. It reuses the spoken answer's own row rule (the app
# visibility and private gate) so a private appointment never appears while
# the gate is closed.
sub appointments_recent {
	my ($count) = @_;
	$count = 200 unless defined $count && "$count" =~ /^\d+$/ && $count > 0;
	$count = 500 if $count > 500;
	my $rows = _guide_appointments_rows(undef);
	my @sorted = sort { ($b->{'ts'} // 0) <=> ($a->{'ts'} // 0) } @{ ref $rows eq 'ARRAY' ? $rows : [] };
	splice(@sorted, $count) if @sorted > $count;
	my @out;
	foreach my $row (@sorted) {
		next unless ref $row eq 'HASH';
		my $app = defined $row->{'app'} ? "$row->{'app'}" : '';
		next unless length $app;
		push @out, {
			uuid => defined $row->{'uuid'} ? "$row->{'uuid'}" : '',
			app => $app,
			name => _guide_appointments_app_name($app),
			label => _guide_appointments_label($row),
			type => defined $row->{'type'} ? "$row->{'type'}" : '',
			at => defined $row->{'ts'} ? int($row->{'ts'}) : 0,
		};
	}
	return \@out;
}

1;
