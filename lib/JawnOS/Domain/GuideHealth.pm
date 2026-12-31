package subs;

# The Guide's health answers: today's feelings and current symptoms, recent
# feelings listed or searched by words, one symptom's record, a period's
# counts and recurring patterns, whether rest is suggested this week, and the
# body profile fields actually recorded - read-only and bounded.
#
# Health is a fingerprint-gated hidden app: the same unlock the Health window
# requires is subs::private_reachable_now() together with
# subs::private_revealed($device) (lib/JawnOS/Domain/Appointment.pm). The gate
# comes FIRST in guide_health_answer, exactly as the Folders answer gates:
# while the private lock is not open on this device every mode returns the one
# locked speech below with needs_fingerprint set, and NO health source is read
# at all - no feeling row, no symptom experience, no profile field. The route
# passes no device of its own, so a query cannot name another device's grant;
# internal callers may pass "device" (the voice chip) and it is handed to
# private_revealed as-is.
#
# Revealed answers carry ephemeral => 1: Health answers are private by
# construction, and health_query is registered in GuidePrivate.pm's
# %PRIVATE_VERB, so the private core (landed) consumes the markers - a locked
# turn interrupts into the 30s fingerprint episode at the executor, and a
# revealed turn stays out of the long-term ledger, cache and lessons (the
# thread vanishes on lock). This file only sets the markers, exactly as the
# retrofitted folders answer does. The locked speech carries no data, so it
# needs no ephemeral marker.
#
# Reads use the same sources the Health panel uses, read directly because a
# Domain sub may not call Manager subs (t/49):
# - feelings: the pos=feel appointments the feel writer files
#   (Domain/Feel.pm health_feel_write), read with the same query
#   HealthLogic.pm's _health_logic_read_feel makes, widened with the row's
#   app and notes so the panel's private rule can be mirrored: a private row
#   (subs::appointment_private_now, as _health_appointments filters) is only
#   ever included while the private grant is open - which the gate above has
#   already required, so a locked answer excludes every private row by
#   reading none of them;
# - symptoms: the stored body-map experiences, cleaned by Feel.pm's own
#   _feel_experiences reader (known zone and kind only), the same list the
#   window's _health_experiences shows;
# - recurring patterns and rest: subs::health_logic_derive, the panel's own
#   derivation (recur / recur_symptom / suggest_rest over the last week);
# - the body profile: the fields actually present in the health/body setting
#   or in the Me app's app_measures setting (the alias list the panel's
#   _health_profile uses), never the panel's neutral-adult defaults - an
#   unrecorded field is not spoken as if it were measured.
#
# Boundaries, deliberately not duplicated here:
# - logging a feeling ("I feel ...") stays with the Health window's own feel
#   follow-up and its staged feel app action (POST /manager/wellness/
#   appointments); check-in answers likewise stay in the Health window. There
#   is no staged health write this answer routes a command to - the health
#   app_actions are search (read) and feel (the logging write above) - so
#   log/edit/delete-feeling and symptom-edit shapes decline in the funnel and
#   the Guide rule rather than inventing a health write;
# - feel_actions relational links, the doctor_check cast and the pillow_rest
#   cast keep their own reads: this tool's history mode states the recurring
#   facts the derivation found and its rest mode states the suggested days,
#   but the fast path declines doctor, sleep and rest questions outright;
# - sleep readings and weight/height/step questions stay with the measure
#   tool and its spoken shapes; the profile mode here is a settings summary
#   for a model-called read, never a spoken measure answer;
# - people, travel and the appointment agenda stay people_query's,
#   travel_query's and appointments_query's.
#
# The controller route is GET /manager/help/health_query (action_37748); the
# voice fast path is _voice_funnel_health_params in VoiceFunnel.pm.

use strict;
use warnings;
use utf8;
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_health_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	$v =~ s/\s+/ /g;
	return $v;
}

sub _guide_health_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

# The one locked speech. It names the fingerprint unlock and nothing else:
# no counts, no feeling or symptom names, no hint that any record exists.
sub _guide_health_locked_speech {
	return 'Health is locked. Unlock it with your fingerprint first, and I can read your feelings, symptoms and health record.';
}

sub _guide_health_private_open {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $device = $args->{'device'};
	$device = undef if defined $device && (!length $device || ref $device);
	my $reachable = eval { &subs::private_reachable_now() } ? 1 : 0;
	return 0 unless $reachable;
	return eval { &subs::private_revealed($device) } ? 1 : 0;
}

my $DAY_MS = 24 * 60 * 60 * 1000;

sub _guide_health_now {
	my $now = eval { &subs::rightNow() };
	return (defined $now && !ref $now && "$now" =~ /^[0-9]+$/) ? 0 + $now : 0;
}

# UTC calendar day label for an epoch-ms moment, as HealthLogic days its facts.
sub _guide_health_day_label {
	my ($ts, $now) = @_;
	return '' unless defined $ts && !ref $ts && "$ts" =~ /^[0-9]+$/;
	$now = _guide_health_now() unless defined $now && !ref $now && "$now" =~ /^[0-9]+$/;
	my $label = sub {
		my @t = gmtime(int((0 + $_[0]) / 1000));
		return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
	};
	return 'today' if $label->($ts) eq $label->($now);
	return 'yesterday' if $label->($ts) eq $label->($now - $DAY_MS);
	return $label->($ts);
}

sub _guide_health_day_start {
	my ($now) = @_;
	$now = _guide_health_now() unless defined $now && !ref $now && "$now" =~ /^[0-9]+$/;
	return int((0 + $now) / $DAY_MS) * $DAY_MS;
}

sub _guide_health_slug {
	my ($v) = @_;
	my $s = lc(_guide_health_clean($v));
	$s =~ s/[^a-z0-9]+/_/g;
	$s =~ s/^_+|_+$//g;
	$s = substr($s, 0, 60);
	$s =~ s/_+$//;
	return $s;
}

sub _guide_health_words {
	my ($v) = @_;
	my $pretty = eval { &subs::format_name($v) };
	return _guide_health_clean($pretty) if defined $pretty && !ref $pretty && length _guide_health_clean($pretty);
	my $s = _guide_health_clean($v);
	$s =~ s/_/ /g;
	return $s;
}

# The feeling rows in a window, shaped for speech. $private_open mirrors
# _health_appointments($private_open, $zones): a private row is skipped unless
# the grant is open. The caller has already passed the gate, so this is the
# panel's second lock, kept so the rule lives where the rows are read.
sub _guide_health_feel_rows {
	my ($since, $until, $private_open) = @_;
	$since = 0 unless defined $since && !ref $since && "$since" =~ /^[0-9]+$/;
	$until = undef unless defined $until && !ref $until && "$until" =~ /^[0-9]+$/;
	my $rows = eval {
		&subs::db_raw(
			"select uuid, app, timestamp, measures, data, notes from appointments where pos = 'feel'"
				. " and cast(timestamp as integer) >= ?"
				. (defined $until ? " and cast(timestamp as integer) < ?" : '')
				. " order by cast(timestamp as integer) asc limit 2000",
			defined $until ? ($since, $until) : ($since)
		);
	} || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	my @out;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		my $is_private = eval { &subs::appointment_private_now($row) } ? 1 : 0;
		next if $is_private && !$private_open;
		my $data = eval { decode_json($row->{'data'} // '') } || {};
		$data = {} unless ref $data eq 'HASH';
		my $measures = eval { decode_json($row->{'measures'} // '') } || [];
		my $measure = (ref $measures eq 'ARRAY' && ref $measures->[0] eq 'HASH') ? $measures->[0] : {};
		my $ts = $measure->{'ts'};
		$ts = $row->{'timestamp'} unless defined $ts && !ref $ts && "$ts" =~ /^[0-9]+$/;
		$ts = 0 unless defined $ts && !ref $ts && "$ts" =~ /^[0-9]+$/;
		push @out, {
			uuid => _guide_health_clean($row->{'uuid'}),
			feeling => _guide_health_clean($data->{'feeling'} // $data->{'kind'} // ''),
			kind => _guide_health_clean($data->{'kind'} // ''),
			zone => _guide_health_clean($data->{'zone'} // ''),
			symptom => _guide_health_clean($data->{'symptom'} // ''),
			custom => _guide_health_clean($data->{'custom'} // ''),
			subtype => _guide_health_clean($data->{'subtype'} // ''),
			person => _guide_health_clean($data->{'person'} // ''),
			notes => _guide_health_clean($row->{'notes'} // ''),
			intensity => _guide_health_num($measure->{'intensity'}),
			polarity => _guide_health_num($measure->{'polarity'}),
			ts => 0 + $ts,
			private => $is_private,
		};
	}
	return \@out;
}

# The stored body-map experiences, as the window's own reader cleans them.
sub _guide_health_experiences {
	my $list = eval { &subs::_feel_experiences() } || [];
	return [] unless ref $list eq 'ARRAY';
	my @out;
	foreach my $e (@{$list}) {
		next unless ref $e eq 'HASH';
		my $ts = $e->{'ts'};
		$ts = 0 unless defined $ts && !ref $ts && "$ts" =~ /^[0-9]+$/;
		push @out, {
			uuid => _guide_health_clean($e->{'uuid'}),
			zone => _guide_health_clean($e->{'zone'}),
			kind => _guide_health_clean($e->{'kind'}),
			symptom => _guide_health_clean($e->{'symptom'}),
			custom => _guide_health_clean($e->{'custom'}),
			part => _guide_health_clean($e->{'part'}),
			feeling => _guide_health_clean($e->{'feeling'}),
			severity => _guide_health_num($e->{'severity'}),
			ts => 0 + $ts,
			historical => ($e->{'historical'} ? 1 : 0),
		};
	}
	return \@out;
}

sub _guide_health_derive {
	my ($since, $now) = @_;
	$now = _guide_health_now() unless defined $now && !ref $now && "$now" =~ /^[0-9]+$/;
	$since = $now - 7 * $DAY_MS unless defined $since && !ref $since && "$since" =~ /^[0-9]+$/;
	my $derived = eval { &subs::health_logic_derive({ since => 0 + $since, now => 0 + $now }) } || {};
	return {} unless ref $derived eq 'HASH' && $derived->{'ok'};
	return $derived;
}

sub _guide_health_experience_label {
	my ($e) = @_;
	return '' unless ref $e eq 'HASH';
	my $label = '';
	if (length($e->{'custom'} // '')) {
		$label = _guide_health_clean($e->{'custom'});
	}
	elsif (length($e->{'symptom'} // '')) {
		my $meta = eval { &subs::health_symptom_meta($e->{'symptom'}) } || {};
		$label = _guide_health_clean($meta->{'label'})
			if ref $meta eq 'HASH' && length($meta->{'label'} // '');
		$label = _guide_health_words($e->{'symptom'}) unless length $label;
	}
	else {
		$label = _guide_health_words($e->{'kind'});
	}
	return $label;
}

sub _guide_health_experience_line {
	my ($e) = @_;
	return '' unless ref $e eq 'HASH';
	my $label = _guide_health_experience_label($e);
	return '' unless length $label;
	my $place = _guide_health_words($e->{'part'} || $e->{'zone'} || '');
	$label = lcfirst($label);
	return length($place) ? ($label . ' at the ' . lc($place)) : $label;
}

sub _guide_health_feel_label {
	my ($row) = @_;
	return '' unless ref $row eq 'HASH';
	my $label = length($row->{'custom'} // '') ? _guide_health_clean($row->{'custom'})
		: _guide_health_words($row->{'feeling'} || $row->{'kind'} || '');
	# A physical feeling names its place beside its words, as the window does.
	if (length($row->{'zone'} // '') && length($row->{'symptom'} // '')) {
		my $meta = eval { &subs::health_symptom_meta($row->{'symptom'}) } || {};
		my $sym = (ref $meta eq 'HASH' && length($meta->{'label'} // '')) ? $meta->{'label'} : '';
		$label = $sym if length $sym;
	}
	return $label;
}

sub _guide_health_feel_line {
	my ($row, $now) = @_;
	return '' unless ref $row eq 'HASH';
	my $label = _guide_health_feel_label($row);
	return '' unless length $label;
	my $day = _guide_health_day_label($row->{'ts'}, $now);
	my $line = length($day) ? ($day . ': ' . lc($label)) : lc($label);
	my $place = _guide_health_words($row->{'zone'} || '');
	$line .= ' at the ' . lc($place) if length $place && length($row->{'symptom'} // '');
	if (defined $row->{'intensity'}) {
		my $n = int($row->{'intensity'});
		$line .= ' (intensity ' . $n . ')';
	}
	return $line;
}

sub _guide_health_person_want {
	my ($args) = @_;
	my $raw = _guide_health_clean($args->{'person'} // '');
	return '' unless length $raw;
	my $un = eval { &subs::unformat_name($raw) };
	$raw = $un if defined $un && !ref $un && length $un;
	$raw = _guide_health_slug($raw);
	return $raw =~ /^[a-z0-9_]{1,60}$/ ? $raw : '';
}

sub _guide_health_days_want {
	my ($args, $default) = @_;
	my $period = lc(_guide_health_clean($args->{'period'} // ''));
	if (length $period) {
		return 1 if $period eq 'today';
		return 7 if $period =~ /\bweek\b/;
		return 30 if $period =~ /\bmonth\b/;
		if ($period =~ /\b(\d{1,3})\s+weeks?\b/) { return 0 + $1 * 7; }
		return 0 + $1 if $period =~ /^\s*(\d{1,3})\s*(?:days?)?\s*$/;
		return 0 + $1 if $period =~ /\b(\d{1,3})\s+days?\b/;
	}
	my $days = _guide_health_num($args->{'days'});
	$days = $default unless defined $days && $days >= 1;
	$days = 90 if $days > 90;
	return int($days);
}

sub _guide_health_join_lines {
	my ($parts) = @_;
	my @keep = grep { defined $_ && !ref $_ && length $_ } @{$parts || []};
	return join('; ', @keep);
}

# One symptom/kind/zone settled against both records: experiences by their
# shelf fields, feelings by theirs. $want is a slug.
sub _guide_health_symptom_speech {
	my ($args, $private_open, $now, $count) = @_;
	my $want = _guide_health_slug($args->{'symptom'} // $args->{'kind'} // $args->{'zone'} // $args->{'q'} // $args->{'search'} // $args->{'name'} // '');
	return 'Name a symptom, a body part or a feeling.' unless length $want;
	my $experiences = _guide_health_experiences();
	my @exp_hit = grep {
		my $e = $_;
		length($want) && (
			_guide_health_slug($e->{'symptom'}) eq $want
			|| _guide_health_slug($e->{'kind'}) eq $want
			|| _guide_health_slug($e->{'zone'}) eq $want
			|| _guide_health_slug($e->{'part'}) eq $want
			|| _guide_health_slug($e->{'feeling'}) eq $want
			|| _guide_health_slug($e->{'custom'}) eq $want
		)
	} @{$experiences};
	my $rows = _guide_health_feel_rows($now - 90 * $DAY_MS, undef, $private_open);
	my $person = _guide_health_person_want($args);
	my @feel_hit = grep {
		my $r = $_;
		(!length($person) || ($r->{'person'} // '') eq $person)
		&& (
			_guide_health_slug($r->{'symptom'}) eq $want
			|| _guide_health_slug($r->{'kind'}) eq $want
			|| _guide_health_slug($r->{'zone'}) eq $want
			|| _guide_health_slug($r->{'feeling'}) eq $want
			|| _guide_health_slug($r->{'custom'}) eq $want
		)
	} @{$rows};
	my $label = _guide_health_words($want);
	return 'No record of ' . lc($label) . ' in your health record.' unless @exp_hit || @feel_hit;
	my @parts;
	push @parts, scalar(@exp_hit) . ' symptom record' . (@exp_hit == 1 ? '' : 's') if @exp_hit;
	push @parts, scalar(@feel_hit) . ' feeling' . (@feel_hit == 1 ? '' : 's') if @feel_hit;
	my $speech = ucfirst($label) . ': ' . join('; ', @parts) . '.';
	# The newest record, whichever list carries it.
	my @lines;
	foreach my $e (sort { ($b->{'ts'} || 0) <=> ($a->{'ts'} || 0) } @exp_hit) {
		my $line = _guide_health_experience_line($e);
		push @lines, $line if length $line;
		last if @lines >= $count;
	}
	if (@feel_hit) {
		my $latest = (sort { ($b->{'ts'} || 0) <=> ($a->{'ts'} || 0) } @feel_hit)[0];
		my $line = _guide_health_feel_line($latest, $now);
		push @lines, $line if length $line && (!@lines || $lines[0] ne $line);
	}
	$speech .= ' Latest: ' . _guide_health_join_lines(\@lines) . '.' if @lines;
	return $speech;
}

sub _guide_health_recur_lines {
	my ($derived) = @_;
	return [] unless ref $derived eq 'HASH';
	my (@lines, %seen);
	foreach my $fact (@{ $derived->{'recur_symptom'} || [] }) {
		next unless ref $fact eq 'ARRAY' && @{$fact} >= 4;
		my $zone = _guide_health_words($fact->[2]);
		my $sym = _guide_health_slug($fact->[3]);
		my $meta = eval { &subs::health_symptom_meta($sym) } || {};
		my $label = (ref $meta eq 'HASH' && length($meta->{'label'} // '')) ? $meta->{'label'} : _guide_health_words($sym);
		next unless length $zone && length $label;
		my $line = 'recurring ' . lc($label) . ' at the ' . lc($zone) . ' three times in 72 hours';
		next if $seen{ lc $line }++;
		push @lines, $line;
	}
	foreach my $fact (@{ $derived->{'recur'} || [] }) {
		next unless ref $fact eq 'ARRAY' && @{$fact} >= 4;
		my $zone = _guide_health_words($fact->[2]);
		my $kind = _guide_health_words($fact->[3]);
		next unless length $zone && length $kind;
		my $line = 'recurring ' . lc($kind) . ' at the ' . lc($zone) . ' three times in 72 hours';
		next if $seen{ lc $line }++;
		push @lines, $line;
	}
	return \@lines;
}

sub _guide_health_rest_days {
	my ($derived) = @_;
	my @days;
	return \@days unless ref $derived eq 'HASH' && ref $derived->{'suggest_rest'} eq 'ARRAY';
	foreach my $fact (@{ $derived->{'suggest_rest'} }) {
		next unless ref $fact eq 'ARRAY';
		my $day = _guide_health_clean($fact->[2]);
		next unless $day =~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/;
		push @days, $day unless grep { $_ eq $day } @days;
	}
	return \@days;
}

sub _guide_health_status_speech {
	my ($private_open, $now) = @_;
	my $start = _guide_health_day_start($now);
	my $today_rows = _guide_health_feel_rows($start, $start + $DAY_MS, $private_open);
	my $experiences = _guide_health_experiences();
	my @current = grep { !$_->{'historical'} } @{$experiences};
	my $derived = _guide_health_derive($now - 7 * $DAY_MS, $now);
	my $recur = _guide_health_recur_lines($derived);
	my $rest_days = _guide_health_rest_days($derived);
	my @parts;
	if (@{$today_rows}) {
		my @newest = sort { ($b->{'ts'} || 0) <=> ($a->{'ts'} || 0) } @{$today_rows};
		my (@labels, %seen_label);
		foreach my $row (@newest) {
			my $label = lc(_guide_health_feel_label($row));
			next unless length $label;
			next if $seen_label{$label}++;
			push @labels, $label;
			last if @labels >= 3;
		}
		my $part = scalar(@{$today_rows}) . ' feeling' . (@{$today_rows} == 1 ? '' : 's') . ' today';
		$part .= ' (' . join(', ', @labels) . ')' if @labels;
		push @parts, $part;
	}
	else {
		push @parts, 'no feelings recorded today';
	}
	if (@current) {
		my @lines;
		foreach my $e (@current) {
			my $line = _guide_health_experience_line($e);
			push @lines, $line if length $line;
			last if @lines >= 3;
		}
		my $part = scalar(@current) . ' current symptom' . (@current == 1 ? '' : 's');
		$part .= ' (' . join(', ', @lines) . ')' if @lines;
		push @parts, $part;
	}
	else {
		push @parts, 'no current symptoms';
	}
	push @parts, scalar(@{$recur}) . ' recurring pattern' . (@{$recur} == 1 ? '' : 's') . ' this week' if @{$recur};
	push @parts, 'rest suggested on ' . join(', ', @{$rest_days}) if @{$rest_days};
	return 'Health: ' . join('; ', @parts) . '.';
}

sub _guide_health_today_speech {
	my ($private_open, $now) = @_;
	my $start = _guide_health_day_start($now);
	my $rows = _guide_health_feel_rows($start, $start + $DAY_MS, $private_open);
	my $experiences = _guide_health_experiences();
	my @today_exp = grep { ($_->{'ts'} || 0) >= $start && ($_->{'ts'} || 0) < $start + $DAY_MS } @{$experiences};
	my @lines;
	foreach my $row (sort { ($b->{'ts'} || 0) <=> ($a->{'ts'} || 0) } @{$rows}) {
		my $line = _guide_health_feel_line($row, $now);
		push @lines, $line if length $line;
	}
	foreach my $e (sort { ($b->{'ts'} || 0) <=> ($a->{'ts'} || 0) } @today_exp) {
		my $line = _guide_health_experience_line($e);
		push @lines, $line if length $line;
	}
	return 'No feelings or symptoms recorded today.' unless @lines;
	my $shown = @lines > 8 ? [@lines[0 .. 7]] : \@lines;
	my $speech = 'Today: ' . _guide_health_join_lines($shown);
	$speech .= '; and ' . (@lines - 8) . ' more' if @lines > 8;
	return $speech . '.';
}

sub _guide_health_feelings_speech {
	my ($args, $private_open, $now, $count) = @_;
	my $q = _guide_health_clean($args->{'q'} // $args->{'search'} // '');
	my $rows = _guide_health_feel_rows($now - 90 * $DAY_MS, undef, $private_open);
	my $person = _guide_health_person_want($args);
	my @words = length $q ? grep { length } split /\s+/, lc($q) : ();
	my @rows = @{$rows};
	if (@words) {
		@rows = grep {
			my $hay = lc(join(' ', $_->{'feeling'}, $_->{'kind'}, $_->{'zone'}, $_->{'symptom'}, $_->{'custom'}, $_->{'subtype'}, $_->{'notes'}));
			my $ok = 1;
			foreach my $w (@words) { $ok = 0 if index($hay, $w) < 0; }
			$ok;
		} @rows;
	}
	@rows = grep { !length($person) || ($_->{'person'} // '') eq $person } @rows;
	my @desc = sort { ($b->{'ts'} || 0) <=> ($a->{'ts'} || 0) } @rows;
	my $where = length $q ? (' matching ' . $q) : '';
	return 'No feelings' . (length $q ? (' match ' . $q) : ' are recorded') . '.' unless @desc;
	my $shown = @desc > $count ? [@desc[0 .. $count - 1]] : \@desc;
	my @lines = grep { length } map { _guide_health_feel_line($_, $now) } @{$shown};
	my $speech = 'Feelings' . $where . ' (' . scalar(@desc) . '): ' . _guide_health_join_lines(\@lines);
	$speech .= '; and ' . (@desc - $count) . ' more' if @desc > $count;
	return $speech . '.';
}

sub _guide_health_history_speech {
	my ($args, $private_open, $now) = @_;
	my $days = _guide_health_days_want($args, 7);
	my $since = $now - $days * $DAY_MS;
	my $rows = _guide_health_feel_rows($since, undef, $private_open);
	my $person = _guide_health_person_want($args);
	@{$rows} = grep { !length($person) || ($_->{'person'} // '') eq $person } @{$rows};
	my %by_feeling;
	foreach my $row (@{$rows}) {
		my $label = lc(_guide_health_feel_label($row));
		next unless length $label;
		$by_feeling{$label}++;
	}
	my @top = sort { $by_feeling{$b} <=> $by_feeling{$a} || $a cmp $b } keys %by_feeling;
	@top = @top[0 .. 2] if @top > 3;
	my $experiences = _guide_health_experiences();
	my @exp_hit = grep { ($_->{'ts'} || 0) >= $since } @{$experiences};
	my $derived = _guide_health_derive($since, $now);
	my $recur = _guide_health_recur_lines($derived);
	my @parts;
	my $head = 'In the last ' . $days . ' day' . ($days == 1 ? '' : 's') . ': '
		. scalar(@{$rows}) . ' feeling' . (@{$rows} == 1 ? '' : 's');
	if (@top) {
		$head .= ' (' . join(', ', map { $_ . ' ' . $by_feeling{$_} } @top) . ')';
	}
	push @parts, $head;
	push @parts, scalar(@exp_hit) . ' symptom record' . (@exp_hit == 1 ? '' : 's') if @exp_hit;
	push @parts, join('; ', @{$recur}) if @{$recur};
	return _guide_health_join_lines(\@parts) . '.';
}

sub _guide_health_profile_speech {
	my ($now) = @_;
	my %fields;
	# The manual body setting, in either stored shape the panel reads.
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'body' }) } || '';
	my $body = eval { decode_json($raw) } || {};
	$body = {} unless ref $body eq 'HASH';
	my $values = ref $body->{'values'} eq 'HASH' ? $body->{'values'} : $body;
	foreach my $field (qw(sex age height_cm weight_kg shoulders_cm hips_cm pant_length_cm)) {
		my $v = $values->{$field};
		next if !defined $v || ref $v || !length "$v";
		$fields{$field} = _guide_health_clean("$v");
	}
	# The Me app's own measurements, the panel's fallback source.
	if (!%fields || !defined $fields{'height_cm'} || !defined $fields{'weight_kg'}) {
		my $app = eval { &subs::voice_funnel_self_app() } || '';
		if (length $app) {
			my $mraw = eval { &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || '';
			my $measures = eval { decode_json($mraw) } || {};
			if (ref $measures eq 'HASH') {
				my %alias = (
					sex => [qw(sex gender)],
					age => [qw(age years)],
					height_cm => [qw(height height_cm height_in height_ft stature body_height)],
					weight_kg => [qw(weight body_weight mass weight_kg weight_lb weight_lbs)],
					shoulders_cm => [qw(shoulders shoulder shoulder_width shoulders_cm shoulders_in)],
					hips_cm => [qw(hips hip hip_width hips_cm hips_in)],
					pant_length_cm => [qw(pant_length pants_length inseam leg_length pant_length_cm pant_length_in)],
				);
				foreach my $field (sort keys %alias) {
					next if defined $fields{$field};
					foreach my $key (@{ $alias{$field} }) {
						my $entry = $measures->{$key};
						next unless defined $entry;
						my $v = ref $entry eq 'HASH' ? $entry->{'value'} : $entry;
						next if !defined $v || ref $v || !length "$v";
						my $unit = ref $entry eq 'HASH' ? _guide_health_clean($entry->{'unit'} // '') : '';
						$fields{$field} = _guide_health_clean("$v") . (length $unit ? ' ' . $unit : '');
						last;
					}
				}
			}
		}
	}
	return 'No body profile is recorded.' unless %fields;
	my %label = (
		sex => 'sex', age => 'age',
		height_cm => 'height', weight_kg => 'weight',
		shoulders_cm => 'shoulders', hips_cm => 'hips', pant_length_cm => 'pant length',
	);
	my %unit = (
		height_cm => 'cm', weight_kg => 'kg',
		shoulders_cm => 'cm', hips_cm => 'cm', pant_length_cm => 'cm',
	);
	my @parts;
	foreach my $field (qw(sex age height_cm weight_kg shoulders_cm hips_cm pant_length_cm)) {
		next unless defined $fields{$field} && length $fields{$field};
		my $v = $fields{$field};
		$v .= ' ' . $unit{$field} if $unit{$field} && $v =~ /^[0-9]+(?:\.[0-9]+)?$/;
		push @parts, $label{$field} . ' ' . $v;
	}
	return 'Body profile: ' . join('; ', @parts) . '.';
}

# Answer one health question. $args: mode (status, today, feelings, symptom,
# history, rest, profile, counts), q/search (feelings words), symptom/kind/
# zone (one symptom), person (narrows feelings), period/days (history and
# counts bound), count, device (internal only), and timestamp (accepted,
# unused). Returns {ok, speech, ephemeral => 1} for a revealed answer,
# {ok => 1, speech => locked, needs_fingerprint => 1} while locked, or
# {ok => 0, error} for an unknown mode.
sub guide_health_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	# The fingerprint gate comes first, before any health source is read: a
	# locked answer carries no data in any mode, known or not.
	return { ok => 1, speech => _guide_health_locked_speech(), needs_fingerprint => 1 }
		unless _guide_health_private_open($args);
	my $private_open = 1;

	my $mode = lc _guide_health_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode =~ s/_+$//;
	$mode = 'status' if $mode eq 'summary' || $mode eq 'overview' || $mode eq 'now';
	$mode = 'feelings' if $mode eq 'list' || $mode eq 'recent' || $mode eq 'search' || $mode eq 'find';
	$mode = 'symptom' if $mode eq 'one' || $mode eq 'single';
	$mode = 'history' if $mode eq 'week' || $mode eq 'trend' || $mode eq 'trends';
	$mode = 'rest' if $mode eq 'sleep_rest' || $mode eq 'suggest_rest';
	$mode = 'profile' if $mode eq 'body' || $mode eq 'measures' || $mode eq 'body_profile';
	$mode = 'today' if $mode eq 'day';
	$mode = 'counts' if $mode eq 'count';
	$mode = 'status' unless length $mode;
	my %known = map { $_ => 1 } qw(status today feelings symptom history rest profile counts);
	return { ok => 0, error => 'I could not read that health question.' } unless $known{$mode};

	my $count = _guide_health_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $now = _guide_health_now();
	my $speech;

	if ($mode eq 'symptom') {
		$speech = _guide_health_symptom_speech($args, $private_open, $now, $count);
	}
	elsif ($mode eq 'history') {
		$speech = _guide_health_history_speech($args, $private_open, $now);
	}
	elsif ($mode eq 'rest') {
		my $derived = _guide_health_derive($now - 7 * $DAY_MS, $now);
		my $days = _guide_health_rest_days($derived);
		$speech = @{$days}
			? 'Rest is suggested on ' . join(', ', @{$days}) . '.'
			: 'No rest is suggested for this week in your health record.';
	}
	elsif ($mode eq 'profile') {
		$speech = _guide_health_profile_speech($now);
	}
	elsif ($mode eq 'counts') {
		my $days = _guide_health_days_want($args, 90);
		my $since = $now - $days * $DAY_MS;
		my $rows = _guide_health_feel_rows($since, undef, $private_open);
		my $start = _guide_health_day_start($now);
		my $today_n = grep { ($_->{'ts'} || 0) >= $start && ($_->{'ts'} || 0) < $start + $DAY_MS } @{$rows};
		my $experiences = _guide_health_experiences();
		my @current = grep { !$_->{'historical'} } @{$experiences};
		my $derived = _guide_health_derive($now - 7 * $DAY_MS, $now);
		my $recur = _guide_health_recur_lines($derived);
		$speech = scalar(@{$rows}) . ' feeling' . (@{$rows} == 1 ? '' : 's')
			. ' in the last ' . $days . ' day' . ($days == 1 ? '' : 's')
			. " ($today_n today); " . scalar(@current) . ' current symptom' . (@current == 1 ? '' : 's')
			. ' on your record; ' . scalar(@{$recur}) . ' recurring pattern' . (@{$recur} == 1 ? '' : 's') . ' this week.';
	}
	elsif ($mode eq 'today') {
		$speech = _guide_health_today_speech($private_open, $now);
	}
	elsif ($mode eq 'feelings') {
		$speech = _guide_health_feelings_speech($args, $private_open, $now, $count);
	}
	else {
		$speech = _guide_health_status_speech($private_open, $now);
	}

	# Every revealed health answer is ephemeral: the private core consumes
	# this marker to keep the turn out of the ledger, cache and lessons.
	return { ok => 1, speech => $speech, ephemeral => 1 };
}

1;
