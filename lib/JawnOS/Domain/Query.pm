package subs;

# Query: the Guide's general read layer. One model-free entry point answers a
# structured question over the house's own rows - appointments, notes, people,
# places, measures and the Evaluation's predictions - and a second composes the
# briefing digest ("anything going on with me"). Both are deliberately bounded:
# every table and column pair is whitelisted here, every value is a bound
# parameter, and a list is capped, so a spoken question can never turn into a
# table scan or a dump. A prediction is always labelled `prediction`; it is
# never mixed into a recorded fact without that label.
#
# The caller is the Guide tool (`records`, `brief`) through its routes. An
# unresolved app/person/place is an error, never a guess, so the Guide keeps
# the turn. Visibility and the private lock are read through the same helpers
# Recall and the fast voice path use, so a hidden row is not named here either.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json encode_json);
use Scalar::Util qw(blessed);

our $log;

my %RECORDS_KIND = map { $_ => 1 } qw(appointment note person place measure evaluation);
my %RECORDS_AGGREGATE = map { $_ => 1 } qw(sum_duration count list);
my %RECORDS_SORT = map { $_ => 1 } qw(newest oldest longest most);

# The keys a measure reading carries for the machinery, not as a measure. The
# same set VoiceFunnel's measure reader keeps.
my %RECORDS_MEASURE_META = map { $_ => 1 } qw(ts timestamp uuid location place app server_time);

my $RECORDS_LIMIT_DEFAULT = 20;
my $RECORDS_LIMIT_MAX = 100;
my $RECORDS_NOTE_SCAN = 300;
my $RECORDS_MEASURE_SCAN = 200;
my $RECORDS_PLACE_SCAN = 200;

# ---- the entry point -------------------------------------------------------

# Answer a structured records question. $filters is a hash of the Guide tool's
# arguments (kind, app, person, place, from, to, text, aggregate, sort, limit);
# $meta may carry chip_id, the screen a private reveal belongs to. Returns
# { ok, speech, rows } plus an error line when ok is false.
sub records_query($filters, $meta = {}) {
	$filters = {} unless ref $filters eq 'HASH';
	$meta = {} unless ref $meta eq 'HASH';
	my $device = $meta->{'chip_id'} // '';

	my $kind = lc($filters->{'kind'} // '');
	return _records_reply(0, 'Ask me what records to read: appointments, notes, people, places, measures or an evaluation.')
		unless length $kind && $RECORDS_KIND{$kind};

	my $aggregate = lc($filters->{'aggregate'} // '');
	$aggregate = 'list' unless length $aggregate;
	return _records_reply(0, 'I can list, count or sum the time in records.')
		unless $RECORDS_AGGREGATE{$aggregate};

	my $sort = lc($filters->{'sort'} // '');
	$sort = '' unless $RECORDS_SORT{$sort};
	my $limit = _records_limit($filters->{'limit'});
	my ($from, $to) = _records_bounds($filters);

	if ($kind eq 'appointment') {
		return _records_appointment($filters, $device, $aggregate, $sort, $limit, $from, $to);
	}
	if ($kind eq 'note') {
		return _records_note($filters, $device, $aggregate, $sort, $limit, $from, $to);
	}
	if ($kind eq 'person') {
		return _records_person($filters, $device, $aggregate, $sort, $limit, $from, $to);
	}
	if ($kind eq 'place') {
		return _records_place($filters, $device, $aggregate, $sort, $limit, $from, $to);
	}
	if ($kind eq 'measure') {
		return _records_measure($filters, $device, $aggregate, $sort, $limit, $from, $to);
	}
	return _records_evaluation($filters, $device, $aggregate, $sort, $limit);
}

# ---- the briefing ----------------------------------------------------------

# "Anything going on with me": a deterministic digest from a handful of
# indexed reads - the current place, today and the next appointment, the open
# tasks, the newest notes, the latest measures and the Evaluation headline -
# with no model and no full scan. The Evaluation line is labelled a prediction.
sub records_brief($meta = {}) {
	$meta = {} unless ref $meta eq 'HASH';
	my $device = $meta->{'chip_id'} // '';
	my %sections;
	my @say;

	my $here = eval { &subs::_voice_funnel_place_here($device) };
	if (ref $here eq 'HASH' && $here->{'handled'} && length($here->{'speech'} // '')) {
		$sections{'place'} = { speech => $here->{'speech'} };
		push @say, $here->{'speech'};
	}

	my $today = eval { &subs::voice_funnel_agenda_answer("what's on today", { chip_id => $device }) };
	if (ref $today eq 'HASH' && $today->{'handled'} && length($today->{'speech'} // '')) {
		$sections{'today'} = { speech => $today->{'speech'} };
		push @say, $today->{'speech'};
	}

	my $next = eval { &subs::voice_funnel_agenda_answer('what is my next appointment', { chip_id => $device }) };
	if (ref $next eq 'HASH' && $next->{'handled'} && length($next->{'speech'} // '')) {
		$sections{'next'} = { speech => $next->{'speech'} };
		push @say, $next->{'speech'};
	}

	my $open = _records_open_tasks($device);
	if (ref $open eq 'ARRAY' && @{$open}) {
		my @shown = @{$open}[0 .. ($#{$open} > 4 ? 4 : $#{$open})];
		my $more = @{$open} > 5 ? ' and ' . (scalar(@{$open}) - 5) . ' more' : '';
		$sections{'tasks'} = {
			count => scalar @{$open},
			rows => [ map { { task => $_ } } @shown ],
			speech => 'You have ' . scalar(@{$open}) . (@{$open} == 1 ? ' open task' : ' open tasks')
				. ': ' . &subs::_voice_funnel_list(@shown) . $more . '.',
		};
		push @say, $sections{'tasks'}->{'speech'};
	}

	my $notes = records_query({ kind => 'note', limit => 3, sort => 'newest' }, $meta);
	if ($notes->{'ok'} && ref $notes->{'rows'} eq 'ARRAY' && @{ $notes->{'rows'} }) {
		my $newest = $notes->{'rows'}->[0];
		$sections{'notes'} = {
			rows => $notes->{'rows'},
			speech => 'Your last note says: ' . $newest->{'text'},
		};
		push @say, $sections{'notes'}->{'speech'};
	}

	my $measures = records_query({ kind => 'measure', limit => 20, sort => 'newest' }, $meta);
	if ($measures->{'ok'} && ref $measures->{'rows'} eq 'ARRAY' && @{ $measures->{'rows'} }) {
		my %latest;
		foreach my $row ( @{ $measures->{'rows'} } ) {
			my $key = $row->{'measure'} // '';
			next unless length $key;
			$latest{$key} //= $row;
		}
		my @pick;
		foreach my $key ( qw(weight sleep steps) ) {
			push @pick, $latest{$key} if $latest{$key};
		}
		if (!@pick) {
			@pick = map { $latest{$_} } sort keys %latest;
		}
		@pick = @pick[0 .. 1] if @pick > 2;
		if (@pick) {
			my @line;
			foreach my $row ( @pick ) {
				my $key = $row->{'measure'} // 'reading';
				my $value = $row->{'value'} // '';
				push @line, 'Your latest ' . $key . ' was ' . $value;
			}
			$sections{'measures'} = { rows => \@pick, speech => join('; ', @line) . '.' };
			push @say, $sections{'measures'}->{'speech'};
		}
	}

	my $eval_app = $meta->{'app'} // '__president';
	$eval_app = '__president' unless defined $eval_app && length $eval_app;
	my $heads = eval { &subs::evaluation_headline_list($eval_app) } || [];
	my $report = eval { &subs::evaluation_report_for($eval_app) } || {};
	my $headline = '';
	if (ref $heads eq 'ARRAY' && ref $heads->[0] eq 'HASH') {
		$headline = _records_clip($heads->[0]->{'headline'} // '', 200);
	}
	if (!length $headline && ref $report eq 'HASH') {
		$headline = _records_clip($report->{'text'} // '', 200);
	}
	if (length $headline) {
		$sections{'evaluation'} = { label => 'prediction', app => $eval_app, headline => $headline };
		push @say, 'The latest evaluation prediction is: ' . $headline . '.';
	}

	my $speech = @say ? _records_clip(join(' ', @say), 900) : 'I have nothing to report right now.';
	$speech .= '.' unless $speech =~ /[.!?]\s*$/;
	return { ok => 1, speech => $speech, sections => \%sections };
}

# ---- reply and filter helpers ---------------------------------------------

sub _records_reply($ok, $speech, $rows = []) {
	$speech = '' unless defined $speech;
	my %reply = (
		ok => $ok ? 1 : 0,
		speech => $speech,
		rows => (ref $rows eq 'ARRAY' ? $rows : []),
	);
	$reply{'error'} = $speech unless $ok;
	return \%reply;
}

sub _records_limit($value) {
	return $RECORDS_LIMIT_DEFAULT unless defined $value && $value =~ /^\d+$/;
	my $n = $value + 0;
	return 1 if $n < 1;
	return $RECORDS_LIMIT_MAX if $n > $RECORDS_LIMIT_MAX;
	return $n;
}

# A records bound is an epoch millisecond, the unit the appointment log stores.
# The Guide (or a model behind it) can hand over a period in Unix seconds or
# microseconds instead - a ten- or sixteen-digit figure - and a strict compare
# then excludes every row and reads as "no time recorded". Normalise the
# plausible units to milliseconds; anything non-numeric is no bound at all, so
# a bad bound can only widen a read, never empty the window.
sub _records_bound($value) {
	return undef unless defined $value && $value =~ /^\d+$/;
	my $n = $value + 0;
	return 0 unless $n > 0;
	$n *= 1000 if $n >= 1_000_000_000 && $n < 10_000_000_000;
	$n = int($n / 1000) if $n >= 100_000_000_000_000;
	return $n;
}

sub _records_bounds($filters) {
	my $from = _records_bound($filters->{'from'});
	my $to = _records_bound($filters->{'to'});
	($from, $to) = ($to, $from) if defined $from && defined $to && $from > $to;
	return ($from, $to);
}

sub _records_text($value) {
	my $text = defined $value ? '' . $value : '';
	$text =~ s/^\s+|\s+$//g;
	$text =~ s/\s+/ /g;
	return length($text) > 200 ? substr($text, 0, 200) : $text;
}

sub _records_rows($sql, @args) {
	my $q = eval { &subs::db_query($sql, @args) };
	return [] unless $q && $q->can('hashes');
	my $rows = eval { $q->hashes } || [];
	# Mojo::SQLite::Results->hashes answers a Mojo::Collection, not a plain
	# arrayref. It dereferences as one, but ref() names the class, so the old
	# ref-ARRAY test threw every row away in the live app while the arrayref
	# test double kept passing.
	$rows = $rows->to_array if blessed($rows) && $rows->can('to_array');
	return ref $rows eq 'ARRAY' ? $rows : [];
}

sub _records_clip($text, $max) {
	$text = defined $text ? '' . $text : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	$max = 280 unless defined $max && $max > 0;
	return $text if length($text) <= $max;
	my @kept;
	my $chars = 0;
	foreach my $word ( split / /, $text ) {
		my $add = @kept ? 1 + length($word) : length($word);
		last if $chars + $add > $max;
		push @kept, $word;
		$chars += $add;
	}
	return join ' ', @kept;
}

# One appointment as a bounded row: the title is read, never the raw payload.
sub _records_appointment_row($row) {
	my $ts = ($row->{'timestamp'} // 0) + 0;
	return {
		app => ($row->{'app'} // ''),
		type => ($row->{'type'} // ''),
		subtype => ($row->{'subtype'} // ''),
		timestamp => $ts,
		seconds => int((&subs::_recall_duration_ms($row) // 0) / 1000),
		notes => &subs::_voice_funnel_note_text($row->{'notes'} // ''),
	};
}

# ---- appointments and people ----------------------------------------------

sub _records_appointment($filters, $device, $aggregate, $sort, $limit, $from, $to) {
	my $name = _records_text($filters->{'app'});
	my $app = '';
	if (length $name) {
		$app = &subs::_recall_resolve_app($name, $device);
		return _records_reply(0, 'I could not find an app called ' . $name . '.')
			unless length $app;
		unless (eval { &Manager::help_app_visible($app, $device) }) {
			return _records_reply(0, 'That app is hidden here.');
		}
	}
	return _records_appointment_for_app($app, $filters, $device, $aggregate, $sort, $limit, $from, $to);
}

sub _records_appointment_for_app($app, $filters, $device, $aggregate, $sort, $limit, $from, $to) {
	my @where;
	my @args;
	if (length $app) {
		push @where, 'app = ?';
		push @args, $app;
	}
	if (defined $from) {
		push @where, 'cast(timestamp as integer) >= ?';
		push @args, $from;
	}
	if (defined $to) {
		push @where, 'cast(timestamp as integer) < ?';
		push @args, $to;
	}
	my $text = _records_text($filters->{'text'});
	if (length $text) {
		push @where, 'notes like ?';
		push @args, '%' . $text . '%';
	}
	my $where = @where ? ' where ' . join(' and ', @where) : '';

	if ($aggregate eq 'list') {
		my $order = $sort eq 'oldest' ? 'cast(timestamp as integer) asc'
			: $sort eq 'longest' ? 'abs(cast(duration as integer)) desc, cast(timestamp as integer) desc'
			: 'cast(timestamp as integer) desc';
		my $rows = _records_rows(
			"select app, type, subtype, timestamp, duration, notes from appointments$where order by $order limit ?",
			@args, $limit);
		my $open = &subs::_recall_private_open($device);
		my @out;
		foreach my $row ( @{$rows} ) {
			next unless &subs::_recall_row_visible($row, $device, $open);
			push @out, _records_appointment_row($row);
			last if @out >= $limit;
		}
		my $label = length $app ? &subs::_recall_app_name($app) : 'appointments';
		my $speech = @out
			? 'I found ' . scalar(@out) . ' record' . (@out == 1 ? '' : 's')
				. (length $app ? ' for ' . $label : '')
				. '; the newest is ' . &subs::_voice_funnel_when($out[0]->{'timestamp'}) . '.'
			: 'I found no records' . (length $app ? ' for ' . $label : '') . '.';
		return _records_reply(1, $speech, \@out);
	}

	my @out;
	# A named app is read row by row, the same gate Recall's time-spent answer
	# uses: a visible app can still hold a private row, and a grouped sum would
	# count it. A whole-house aggregate keeps the grouped shape and the app-level
	# visibility gate; name an app when the sum must be strict.
	if (length $app) {
		my $rows = _records_rows(
			"select app, type, subtype, timestamp, duration, notes from appointments$where"
				. " order by cast(timestamp as integer) asc",
			@args);
		my $open = &subs::_recall_private_open($device);
		my ($count, $total) = (0, 0);
		foreach my $row ( @{$rows} ) {
			next unless &subs::_recall_row_visible($row, $device, $open);
			$count++;
			my $d = &subs::_recall_duration_ms($row);
			$total += $d if defined $d;
		}
		push @out, {
			app => $app,
			count => $count,
			seconds => int($total / 1000),
		};
	}
	else {
		my $order = $aggregate eq 'count' ? 'count desc' : 'duration desc';
		my $rows = _records_rows(
			"select app, count(*) as count, sum(abs(cast(duration as integer))) as duration"
				. " from appointments$where group by app order by $order limit ?",
			@args, $limit);
		foreach my $row ( @{$rows} ) {
			my $group_app = $row->{'app'} // '';
			next unless length $group_app;
			next unless eval { &Manager::help_app_visible($group_app, $device) };
			push @out, {
				app => $group_app,
				count => 0 + ($row->{'count'} // 0),
				seconds => int((($row->{'duration'} // 0) + 0) / 1000),
			};
		}
	}
	my $speech;
	if ($aggregate eq 'count') {
		my $total = 0;
		$total += $_->{'count'} for @out;
		if (length $app) {
			my $label = &subs::_recall_app_name($app);
			$speech = 'There ' . ($total == 1 ? 'is one record' : 'are ' . $total . ' records') . ' for ' . $label . '.';
		}
		else {
			$speech = @out
				? ('The most records are in ' . &subs::_recall_app_name($out[0]->{'app'}) . ' (' . $out[0]->{'count'} . ').')
				: 'I found no records.';
		}
	}
	else {
		if (length $app) {
			my $label = &subs::_recall_app_name($app);
			my $seconds = @out ? $out[0]->{'seconds'} : 0;
			$speech = $seconds > 0
				? ('You spent ' . &subs::_recall_duration_words($seconds * 1000) . ' on ' . $label . '.')
				: ('I found no time recorded for ' . $label . '.');
		}
		else {
			$speech = @out
				? ('The most time was on ' . &subs::_recall_app_name($out[0]->{'app'}) . ': '
					. &subs::_recall_duration_words($out[0]->{'seconds'} * 1000) . '.')
				: 'I found no recorded time.';
		}
	}
	return _records_reply(1, $speech, \@out);
}

sub _records_person($filters, $device, $aggregate, $sort, $limit, $from, $to) {
	my $name = _records_text($filters->{'person'});
	$name = _records_text($filters->{'text'}) unless length $name;
	return _records_reply(0, 'Name the person.') unless length $name;
	my $app = &subs::_recall_resolve_person($name, $device);
	return _records_reply(0, 'I could not find that person.')
		unless length $app;
	unless (eval { &Manager::help_app_visible($app, $device) }) {
		return _records_reply(0, 'That person is hidden here.');
	}
	my $reply = _records_appointment_for_app($app, $filters, $device, $aggregate, $sort, $limit, $from, $to);
	# The appointment answer names the app; for a person, say the person's name.
	my $label = &subs::_recall_app_name($app);
	$reply->{'speech'} = 'For ' . $label . ': ' . $reply->{'speech'}
		if $reply->{'ok'} && !($reply->{'speech'} =~ /\Q$label\E/);
	return $reply;
}

# ---- notes ----------------------------------------------------------------

sub _records_note($filters, $device, $aggregate, $sort, $limit, $from, $to) {
	return _records_reply(0, 'I can list or count notes, not sum their time.')
		if $aggregate eq 'sum_duration';
	my @where = ("coalesce(text, '') != ''", "coalesce(ost, '') != ?");
	my @args = (&subs::_voice_funnel_note_marker());
	my $app = _records_text($filters->{'app'});
	if (length $app) {
		push @where, 'app = ?';
		push @args, $app;
	}
	if (defined $from) {
		push @where, 'cast(timestamp as integer) >= ?';
		push @args, $from;
	}
	if (defined $to) {
		push @where, 'cast(timestamp as integer) < ?';
		push @args, $to;
	}
	my $text = _records_text($filters->{'text'});
	if (length $text) {
		# The index narrows to matching uuids first, so the query keeps the app, time
		# and tombstone filters and its own order. When the index is absent or answers
		# nothing, the LIKE scan is the fallback, exactly as before.
		my $hits = &subs::notes_fts_search($text, { limit => $RECORDS_NOTE_SCAN });
		if (defined $hits && @{$hits}) {
			push @where, 'uuid in (' . join(',', map { '?' } @{$hits}) . ')';
			push @args, @{$hits};
		}
		else {
			push @where, 'text like ?';
			push @args, '%' . $text . '%';
		}
	}
	my $order = $sort eq 'oldest' ? 'asc' : 'desc';
	my $rows = _records_rows(
		'select uuid, text, timestamp, app from notes where ' . join(' and ', @where)
			. ' order by cast(timestamp as integer) ' . $order . ' limit ?',
		@args, $RECORDS_NOTE_SCAN);
	my @out;
	my $count = 0;
	foreach my $row ( @{$rows} ) {
		my $row_app = ($row->{'app'} // '') ne '' ? $row->{'app'} : 'notes';
		next unless eval { &Manager::help_app_visible($row_app, $device) };
		$count++;
		next if $aggregate eq 'count';
		push @out, {
			app => $row_app,
			timestamp => ($row->{'timestamp'} // 0) + 0,
			text => &subs::_voice_funnel_note_text($row->{'text'}),
		};
		last if @out >= $limit;
	}
	if ($aggregate eq 'count') {
		return _records_reply(1, 'There ' . ($count == 1 ? 'is one note' : 'are ' . $count . ' notes') . '.', []);
	}
	my $speech = @out
		? ('Your newest note says: ' . $out[0]->{'text'})
		: 'I found no notes.';
	return _records_reply(1, $speech, \@out);
}

# ---- places ---------------------------------------------------------------

sub _records_place($filters, $device, $aggregate, $sort, $limit, $from, $to) {
	return _records_reply(0, 'I can list or count place fixes, not sum their time.')
		if $aggregate eq 'sum_duration';
	my $name = _records_text($filters->{'place'});
	$name = _records_text($filters->{'text'}) unless length $name;
	my $app = '';
	if (length $name) {
		$app = &subs::_recall_resolve_app($name, $device);
		return _records_reply(0, 'I could not find a place called ' . $name . '.')
			unless length $app;
	}
	my @where = ("latitude is not null", "latitude != ''");
	my @args;
	if (length $app) {
		push @where, 'app = ?';
		push @args, $app;
	}
	if (defined $from) {
		push @where, 'cast(timestamp as integer) >= ?';
		push @args, $from;
	}
	if (defined $to) {
		push @where, 'cast(timestamp as integer) < ?';
		push @args, $to;
	}
	my $order = $sort eq 'oldest' ? 'asc' : 'desc';
	my $rows = _records_rows(
		'select app, latitude, longitude, timestamp from continent where ' . join(' and ', @where)
			. ' order by cast(timestamp as integer) ' . $order . ' limit ?',
		@args, $RECORDS_PLACE_SCAN);
	my @out;
	my $count = 0;
	foreach my $row ( @{$rows} ) {
		my $row_app = $row->{'app'} // '';
		next unless length $row_app;
		next unless eval { &Manager::help_app_visible($row_app, $device) };
		$count++;
		next if $aggregate eq 'count';
		push @out, {
			app => $row_app,
			latitude => ($row->{'latitude'} // '') + 0,
			longitude => ($row->{'longitude'} // '') + 0,
			timestamp => ($row->{'timestamp'} // 0) + 0,
		};
		last if @out >= $limit;
	}
	my $label = length $app ? &subs::_recall_app_name($app) : 'place fixes';
	if ($aggregate eq 'count') {
		my $speech = 'There ' . ($count == 1 ? 'is one fix' : 'are ' . $count . ' fixes') . ' for ' . $label . '.';
		return _records_reply(1, $speech, []);
	}
	my $speech = @out
		? ('I found ' . scalar(@out) . ' fix' . (@out == 1 ? '' : 'es') . ' for ' . $label
			. '; the newest is ' . &subs::_voice_funnel_when($out[0]->{'timestamp'}) . '.')
		: ('I found no fixes for ' . $label . '.');
	return _records_reply(1, $speech, \@out);
}

# ---- measures -------------------------------------------------------------

sub _records_measure($filters, $device, $aggregate, $sort, $limit, $from, $to) {
	return _records_reply(0, 'I can list or count measure readings, not sum their time.')
		if $aggregate eq 'sum_duration';
	my $name = _records_text($filters->{'app'});
	my $app = '';
	if (length $name) {
		$app = &subs::_recall_resolve_app($name, $device);
		$app = $name unless length $app;
	}
	my $want = _records_measure_key($app, _records_text($filters->{'text'}));
	my @where = ("measures like '%{%'");
	my @args;
	if (length $app) {
		push @where, 'app = ?';
		push @args, $app;
	}
	if (defined $from) {
		push @where, 'cast(timestamp as integer) >= ?';
		push @args, $from;
	}
	if (defined $to) {
		push @where, 'cast(timestamp as integer) < ?';
		push @args, $to;
	}
	my $order = $sort eq 'oldest' ? 'asc' : 'desc';
	my $rows = _records_rows(
		'select uuid, app, timestamp, measures from appointments where ' . join(' and ', @where)
			. ' order by cast(timestamp as integer) ' . $order . ' limit ?',
		@args, $RECORDS_MEASURE_SCAN);
	my @out;
	my $count = 0;
	foreach my $row ( @{$rows} ) {
		my $row_app = $row->{'app'} // '';
		next unless length $row_app;
		next unless eval { &Manager::help_app_visible($row_app, $device) };
		my $arr = eval { decode_json($row->{'measures'} // '') } || [];
		next unless ref $arr eq 'ARRAY';
		foreach my $m ( @{$arr} ) {
			next unless ref $m eq 'HASH';
			foreach my $key ( sort keys %{$m} ) {
				next if $RECORDS_MEASURE_META{$key};
				next unless $key =~ /^[a-z][a-z0-9_]*$/;
				my $value = $m->{$key};
				next if !defined $value || ref $value || !length "$value";
				next if length $want && !_records_measure_match($key, $want);
				my $ts = $m->{'ts'} // $m->{'timestamp'} // $row->{'timestamp'};
				next unless defined $ts && $ts =~ /^\d+$/;
				$count++;
				next if $aggregate eq 'count';
				push @out, {
					app => $row_app,
					measure => $key,
					value => "$value",
					timestamp => 0 + $ts,
				};
				last if @out >= $limit;
			}
			last if $aggregate ne 'count' && @out >= $limit;
		}
		last if $aggregate ne 'count' && @out >= $limit;
	}
	if ($aggregate eq 'count') {
		my $label = length $want ? $want : 'measurements';
		return _records_reply(1, 'There ' . ($count == 1 ? 'is one reading' : 'are ' . $count . ' readings') . ' for ' . $label . '.', []);
	}
	if (!@out) {
		return _records_reply(1, 'I found no measurements' . (length $want ? ' for ' . $want : '') . '.', []);
	}
	my $newest = $out[0];
	my $speech = 'Your latest ' . $newest->{'measure'} . ' was ' . $newest->{'value'}
		. ' on ' . &subs::_voice_funnel_when($newest->{'timestamp'}) . '.';
	return _records_reply(1, $speech, \@out);
}

# The measure key a spoken name means. The exact slug is tried first, then its
# singular; the caller's app may narrow the reading, but an unknown key is left
# as written so a filter simply matches nothing rather than guessing.
sub _records_measure_key($app, $words) {
	$words = defined $words ? lc '' . $words : '';
	$words =~ s/[^a-z0-9]+/_/g;
	$words =~ s/^_+|_+$//g;
	return '' unless length $words;
	if (defined $app && length $app) {
		my $key = eval { &subs::_voice_funnel_measure_key($app, $words) } // '';
		return $key if length $key;
	}
	return $words;
}

sub _records_measure_match($key, $want) {
	return 1 if $key eq $want;
	my $singular = $want;
	$singular =~ s/s$//;
	return 1 if length $singular && $key eq $singular;
	my $key_singular = $key;
	$key_singular =~ s/s$//;
	return 1 if length $key_singular && $key_singular eq $want;
	return 0;
}

# ---- evaluation -----------------------------------------------------------

# The Evaluation's own answer, always labelled a prediction: it is a model's
# reading of the recorded rows, never a recorded fact. The report's text is a
# fallback when the rolling headline list is empty.
sub _records_evaluation($filters, $device, $aggregate, $sort, $limit) {
	return _records_reply(0, 'I can list or count evaluation predictions, not sum their time.')
		if $aggregate eq 'sum_duration';
	my $name = _records_text($filters->{'app'});
	my $scope = '__president';
	if (length $name && $name ne '__president') {
		my $app = &subs::_recall_resolve_app($name, $device);
		$scope = length $app ? $app : $name;
	}
	my $heads = eval { &subs::evaluation_headline_list($scope) } || [];
	my @out;
	foreach my $head ( @{$heads} ) {
		next unless ref $head eq 'HASH';
		my $line = _records_clip($head->{'headline'} // '', 240);
		next unless length $line;
		push @out, {
			kind => 'evaluation',
			label => 'prediction',
			app => $scope,
			timestamp => ($head->{'timestamp'} // 0) + 0,
			headline => $line,
		};
	}
	if (!@out) {
		my $report = eval { &subs::evaluation_report_for($scope) } || {};
		my $line = ref $report eq 'HASH' ? _records_clip($report->{'text'} // '', 240) : '';
		if (length $line) {
			push @out, {
				kind => 'evaluation',
				label => 'prediction',
				app => $scope,
				timestamp => ($report->{'timestamp'} // 0) + 0,
				headline => $line,
			};
		}
	}
	my $order = $sort eq 'oldest' ? 1 : -1;
	@out = sort { $order * ($a->{'timestamp'} <=> $b->{'timestamp'}) } @out;
	@out = @out[0 .. $limit - 1] if @out > $limit;
	if ($aggregate eq 'count') {
		return _records_reply(1, 'There ' . (@out == 1 ? 'is one evaluation prediction' : 'are ' . scalar(@out) . ' evaluation predictions') . '.', []);
	}
	my $label = $scope eq '__president' ? 'the house' : &subs::_recall_app_name($scope);
	my $speech = @out
		? ('The latest evaluation prediction for ' . $label . ' is: ' . $out[0]->{'headline'})
		: ('There is no evaluation prediction for ' . $label . ' yet.');
	$speech .= '.' unless $speech =~ /[.!?]\s*$/;
	return _records_reply(1, $speech, \@out);
}

# ---- the briefing's task read ---------------------------------------------

# The app's own Open rule, read through the task helpers so the briefing and the
# task answer agree: not ticked done, or its renewal has elapsed again; an
# expired task is not open.
sub _records_open_tasks($device) {
	my @apps = eval { &subs::_voice_funnel_task_apps() } || ();
	my @visible = grep { eval { &Manager::help_app_visible($_, $device) } } @apps;
	my $now = &subs::rightNow();
	my @names;
	foreach my $app ( @visible ) {
		foreach my $task ( @{ &subs::_voice_funnel_task_list($app) } ) {
			next unless &subs::_voice_funnel_task_open($task, $now);
			my $name = eval { &subs::format_name($task->{'task'}) } // $task->{'task'};
			push @names, $name if defined $name && length $name;
		}
	}
	return \@names;
}

1;
