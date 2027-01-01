package subs;

# Health logic: the read-only derivation layer over the Health app's stored
# facts, on top of the bounded Datalog evaluator in Datalog.pm.
#
# The LLM stays the parser; this is a resolver. It turns the facts the app
# already keeps - feelings, body-map experiences, the prosody summary and the
# calendar - into ground terms, then asks the evaluator for the few relations
# that follow: a low day (`flat`), a demand that met a low day with no logged
# rest (`suggest_rest`), and a body kind that recurred three times inside 72
# hours (`recur`).
#
# The fact builder is pure over its injected inputs so it can be tested without
# a database. health_logic_facts/1 is the thin impure wrapper: it reads the DB
# and settings the way Feel.pm does, inside eval, and never writes.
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

use Mojo::JSON qw(decode_json);

my $WINDOW_MS = 7 * 24 * 3600 * 1000;
my $EXPERIENCE_CAP = 200;

# The rules. The source is read by the same jawncode reader as every other
# capability, so there is one syntax in the house, not a second one.
#   flat          - the prosody summary called the day low
#   suggest_rest  - a flat, demanding day with no rest logged for that person
#   recur         - three experiences of one zone/kind within 72 hours; the day
#                   in the head is the latest experience's day
sub health_logic_program {
	return <<'PROGRAM';
; Read-only Health derivation. Facts are injected by health_logic_facts/1.
(rule (flat ?p ?d) (mean_low ?p ?d))
(rule (suggest_rest ?p ?d) (flat ?p ?d) (demanding ?d) (not (rest_logged ?p ?d)))
(rule (recur ?p ?z ?k ?d)
  (exp ?p ?z ?k ?sev1 ?t1 ?day1)
  (exp ?p ?z ?k ?sev2 ?t2 ?day2)
  (exp ?p ?z ?k ?sev3 ?t3 ?d)
  (lt ?t1 ?t2)
  (lt ?t2 ?t3)
  (within ?t1 ?t3 259200000))
; The finer recurrence: the same qualified descriptor (itch, rash, popping)
; in the same place, three times inside 72 hours. The broad kind still answers
; when a row predates the descriptor.
(rule (recur_symptom ?p ?z ?s ?d)
  (exp_sym ?p ?z ?s ?sev1 ?t1 ?day1)
  (exp_sym ?p ?z ?s ?sev2 ?t2 ?day2)
  (exp_sym ?p ?z ?s ?sev3 ?t3 ?d)
  (lt ?t1 ?t2)
  (lt ?t2 ?t3)
  (within ?t1 ?t3 259200000))
PROGRAM
}

# ---- pure fact builder ----------------------------------------------------

# Default day: UTC YYYY-MM-DD from epoch milliseconds. The caller may pass its
# own day_of coderef when it wants the house's zone.
sub _health_logic_day_of {
	my ($ms) = @_;
	return 'none' unless defined $ms && !ref $ms && "$ms" =~ /^-?\d+(?:\.\d+)?$/;
	my @t = gmtime(int((0 + $ms) / 1000));
	return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
}

sub _health_logic_text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	my $s = "$value";
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _health_logic_number {
	my ($value, $default) = @_;
	return $default if !defined $value || ref $value;
	return 0 + $value if "$value" =~ /^-?\d+(?:\.\d+)?$/;
	return $default;
}

# A calendar event is "demanding" by a closed heuristic. Work-like apps below
# are always a demand; the rest/leisure set below is never one, so a long nap or
# film cannot count. Anything else is a demand only when it ran at least two
# hours - from start/end when both are present (end >= start), else the stored
# duration. All spans are the log's epoch milliseconds.
my %HEALTH_LOGIC_DEMANDING_APP = map { $_ => 1 } qw(
	work stage studio ide box_office warehouse inventory market store office
	budget tasks travel health house scan process_monitor security agents
);
my %HEALTH_LOGIC_RESTING_APP = map { $_ => 1 } qw(
	sleep nap rest eat meal breakfast lunch dinner coffee tea break presence
	leisure music video media gallery games read browse chat help weather clock
	notifications camera
);
my $HEALTH_LOGIC_DEMAND_MS = 2 * 3600 * 1000;

sub _health_logic_demanding {
	my ($row) = @_;
	my $app = lc(_health_logic_text($row->{app}));
	return 1 if $HEALTH_LOGIC_DEMANDING_APP{$app};
	return 0 if $HEALTH_LOGIC_RESTING_APP{$app};
	my $start = _health_logic_number($row->{start}, undef);
	my $end   = _health_logic_number($row->{end}, undef);
	my $span;
	if (defined $start && defined $end && $end >= $start) {
		$span = $end - $start;
	} else {
		$span = _health_logic_number($row->{duration}, undef);
	}
	return (defined $span && $span >= $HEALTH_LOGIC_DEMAND_MS) ? 1 : 0;
}

# Turn normalized inputs into ground terms. `$feel_rows` and `$experiences` carry
# their own person when present; `$opts->{person}` is the fallback subject.
# Missing kind/zone values become the ground symbol `none`.
sub _health_logic_facts_from {
	my ($feel_rows, $experiences, $summary, $calendar, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $person = _health_logic_text($opts->{person});
	$person = 'none' unless length $person;
	my $day_of = ref $opts->{day_of} eq 'CODE' ? $opts->{day_of} : \&_health_logic_day_of;
	my $now = _health_logic_number($opts->{now}, undef);
	$now = _health_logic_number($opts->{since}, 0) unless defined $now;
	my $since = _health_logic_number($opts->{since}, undef);
	$since = $now - $WINDOW_MS unless defined $since;

	my (@facts, %seen);
	my $push = sub {
		my ($term) = @_;
		return unless $term;
		my $key = join("\x1f", map { defined $_ ? length("$_") . ":$_" : '~' } @$term);
		return if $seen{$key}++;
		push @facts, $term;
	};

	for my $row ( @{ $feel_rows || [] } ) {
		next unless ref $row eq 'HASH';
		my $who  = _health_logic_text($row->{person});
		$who = $person unless length $who;
		my $kind = lc(_health_logic_text($row->{kind}));
		$kind = 'none' unless length $kind;
		my $zone = lc(_health_logic_text($row->{zone}));
		$zone = 'none' unless length $zone;
		my $ts = _health_logic_number($row->{ts}, undef);
		next unless defined $ts;
		next if defined $since && $ts < $since;
		my $day = $day_of->($ts);
		$push->([
			'feel', $who, $kind, $zone,
			_health_logic_number($row->{intensity}, 0),
			_health_logic_number($row->{polarity}, 0),
			$ts, $day,
		]);
		my $label = lc(_health_logic_text($row->{subtype} // $row->{feeling}));
		$push->([ 'rest_logged', $who, $day ]) if $label eq 'rest';
	}

	for my $row ( @{ $experiences || [] } ) {
		next unless ref $row eq 'HASH';
		my $who  = _health_logic_text($row->{person});
		$who = $person unless length $who;
		my $zone = lc(_health_logic_text($row->{zone}));
		$zone = 'none' unless length $zone;
		my $kind = lc(_health_logic_text($row->{kind}));
		$kind = 'none' unless length $kind;
		my $ts = _health_logic_number($row->{ts}, undef);
		next unless defined $ts;
		next if defined $since && $ts < $since;
		$push->([
			'exp', $who, $zone, $kind,
			_health_logic_number($row->{severity}, 0),
			$ts, $day_of->($ts),
		]);
		my $symptom = lc(_health_logic_text($row->{symptom}));
		$symptom = $kind unless length $symptom;
		$push->([
			'exp_sym', $who, $zone, $symptom,
			_health_logic_number($row->{severity}, 0),
			$ts, $day_of->($ts),
		]);
	}

	if (ref $summary eq 'HASH' && $summary->{low}) {
		$push->([ 'mean_low', $person, $day_of->($now) ]);
	}

	for my $row ( @{ $calendar || [] } ) {
		next unless ref $row eq 'HASH';
		next unless _health_logic_demanding($row);
		my $day = _health_logic_text($row->{day});
		$day = $day_of->(_health_logic_number($row->{start}, $now)) unless length $day;
		$push->([ 'demanding', $day ]) if length $day;
	}

	my $step = 24 * 3600 * 1000;
	my %days;
	for (my $t = $since; $t <= $now; $t += $step) {
		$days{ $day_of->($t) } = 1;
	}
	$days{ $day_of->($now) } = 1;
	$push->([ 'day', $_ ]) for sort keys %days;

	return \@facts;
}

# ---- impure wrapper -------------------------------------------------------

# The feeling rows the window writes: pos=feel, measures carry intensity and
# polarity, data carries the person, feeling, subtype and zone.
sub _health_logic_read_feel {
	my ($since) = @_;
	my $rows = eval {
		&subs::db_raw(
			"select measures, data, timestamp from appointments where pos = 'feel'"
				. " and cast(timestamp as integer) >= ?"
				. " order by cast(timestamp as integer) asc",
			$since
		);
	} || [];
	my @out;
	for my $row ( @{ $rows || [] } ) {
		next unless ref $row eq 'HASH';
		my $data     = eval { decode_json($row->{'data'} // '') } || {};
		my $measures = eval { decode_json($row->{'measures'} // '') } || [];
		my $measure  = (ref $measures eq 'ARRAY' && ref $measures->[0] eq 'HASH')
			? $measures->[0] : {};
		my $ts = _health_logic_number($measure->{ts}, undef);
		$ts = _health_logic_number($row->{'timestamp'}, 0) unless defined $ts;
		push @out, {
			person    => _health_logic_text($data->{person}),
			kind      => _health_logic_text($data->{feeling} // $data->{kind}),
			zone      => _health_logic_text($data->{zone}),
			intensity => _health_logic_number($measure->{intensity}, 0),
			polarity  => _health_logic_number($measure->{polarity}, 0),
			ts        => $ts,
			subtype   => _health_logic_text($data->{subtype}),
			feeling   => _health_logic_text($data->{feeling}),
		};
	}
	return \@out;
}

sub _health_logic_read_experiences {
	my ($person, $since) = @_;
	my $list = eval {
		decode_json(&subs::setting_grabber({ app => 'health', setting => 'experiences' }))
	} || [];
	$list = [] unless ref $list eq 'ARRAY';
	my @out;
	for my $row ( @{ $list } ) {
		next unless ref $row eq 'HASH';
		my $ts = _health_logic_number($row->{ts}, undef);
		next unless defined $ts;
		next if defined $since && $ts < $since;
		push @out, {
			person   => $person,
			zone     => _health_logic_text($row->{zone}),
			kind     => _health_logic_text($row->{kind}),
			symptom  => _health_logic_text($row->{symptom}),
			part     => _health_logic_text($row->{part}),
			severity => _health_logic_number($row->{severity}, 0),
			ts       => $ts,
		};
	}
	# The recurrence rule is a three-way self-join; keep the pure evaluator well
	# inside its step budget even if the settings list has grown for years.
	@out = @out[-$EXPERIENCE_CAP .. -1] if @out > $EXPERIENCE_CAP;
	return \@out;
}

# The window's calendar: every appointment that started inside it. Duration is
# the log's own milliseconds; stop_timestamp is the end when the session is
# still open.
sub _health_logic_read_calendar {
	my ($since, $now) = @_;
	my $rows = eval {
		&subs::db_raw(
			"select app, timestamp, stop_timestamp, duration from appointments"
				. " where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ?"
				. " and coalesce(app, '') <> '' and coalesce(pos, '') <> 'feel'"
				. " order by cast(timestamp as integer) asc",
			$since, $now
		);
	} || [];
	my @out;
	for my $row ( @{ $rows || [] } ) {
		next unless ref $row eq 'HASH';
		push @out, {
			app      => _health_logic_text($row->{app}),
			start    => _health_logic_number($row->{timestamp}, undef),
			end      => _health_logic_number($row->{stop_timestamp}, undef),
			duration => _health_logic_number($row->{duration}, undef),
		};
	}
	return \@out;
}

# Read the facts. Injection keys (feel_rows/experiences/summary/calendar) are a
# test seam; production callers leave them out and the reads below run.
sub health_logic_facts {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = _health_logic_number($opts->{now}, undef);
	$now = &subs::rightNow() unless defined $now;
	my $since = _health_logic_number($opts->{since}, undef);
	$since = $now - $WINDOW_MS unless defined $since;
	my $person = _health_logic_text($opts->{person});
	$person = eval { &subs::health_subject() } || '' unless length $person;
	my $day_of = ref $opts->{day_of} eq 'CODE' ? $opts->{day_of} : \&_health_logic_day_of;

	my $feel_rows = ref $opts->{feel_rows} eq 'ARRAY'
		? $opts->{feel_rows} : _health_logic_read_feel($since);
	my $experiences = ref $opts->{experiences} eq 'ARRAY'
		? $opts->{experiences} : _health_logic_read_experiences($person, $since);
	my $summary = ref $opts->{summary} eq 'HASH'
		? $opts->{summary}
		: (eval { &subs::health_prosody_summary($since, $person) } || {});
	my $calendar = ref $opts->{calendar} eq 'ARRAY'
		? $opts->{calendar} : _health_logic_read_calendar($since, $now);

	return _health_logic_facts_from($feel_rows, $experiences, $summary, $calendar, {
		%$opts, now => $now, since => $since, person => $person, day_of => $day_of,
	});
}

# Load the evaluator without assuming the Loader ran (a direct require in a
# test, or a bare `perl -c`).
sub _health_logic_load_datalog {
	return if defined &subs::datalog_eval;
	eval { require JawnOS::Domain::Datalog; 1 };
	return;
}

sub health_logic_derive {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $facts = health_logic_facts($opts);
	_health_logic_load_datalog();
	my $eval = eval { &subs::datalog_eval(health_logic_program(), $facts, $opts) };
	return { ok => 0, error => 'datalog_missing' } unless ref $eval eq 'HASH';
	return { ok => 0, error => $eval->{error} // 'datalog_error', detail => $eval->{detail} }
		unless $eval->{ok};
	my $by = $eval->{by_pred} || {};
	return {
		ok           => 1,
		flat         => $by->{flat} || [],
		recur        => $by->{recur} || [],
		recur_symptom => $by->{recur_symptom} || [],
		suggest_rest => $by->{suggest_rest} || [],
		facts        => $eval->{facts} || [],
		steps        => $eval->{steps} || 0,
	};
}

# A plain sentence per derived relation for one person, read from the proof.
# Empty string when nothing is derived for that person.
sub health_logic_explain {
	my ($person, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $who = _health_logic_text($person);
	my $facts = health_logic_facts($opts);
	_health_logic_load_datalog();
	return '' unless $_subs_provides->('datalog_eval') && subs::provides('datalog_explain');
	my $eval = &subs::datalog_eval(health_logic_program(), $facts, $opts);
	return '' unless $eval->{ok};
	my $by = $eval->{by_pred} || {};
	my @lines;
	for my $fact ( @{ $by->{suggest_rest} || [] } ) {
		next if length $who && lc($fact->[1]) ne lc($who);
		my $proof = &subs::datalog_explain(health_logic_program(), $facts, $fact, $opts);
		next unless $proof->{ok} && $proof->{proved};
		push @lines, "suggest rest on $fact->[2]: the mean voice energy was low and the day carried a demanding event, and no rest was logged.";
	}
	for my $fact ( @{ $by->{recur} || [] } ) {
		next if length $who && lc($fact->[1]) ne lc($who);
		my $proof = &subs::datalog_explain(health_logic_program(), $facts, $fact, $opts);
		next unless $proof->{ok} && $proof->{proved};
		push @lines, "recurring $fact->[3] in the $fact->[2] three times within 72 hours, through $fact->[4].";
	}
	return join("\n", @lines);
}

1;
