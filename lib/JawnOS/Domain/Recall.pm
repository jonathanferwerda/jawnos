package subs;

# Recall: model-free analytics over the appointment log and the people the
# house knows. Extracted into its own domain module so the fast voice path, the
# Guide tool and the help screen all read one answer from the rows already in
# `appointments` and `settings`.
#
# The answers here are deliberately conservative. An app, a person or a period
# that does not resolve to exactly one thing returns undef, so the Guide keeps
# the turn instead of the watch guessing. Durations are stored in milliseconds
# and read through abs(), exactly as voice_funnel_history_answer and
# appointment_overlap read them; a session is one row updated in place from
# start to stop, so a completed session is a `stop` whose duration is the
# measured span. A row still open is a `start`, and the duration it carries is
# the length the session was planned for, not the time it has run: the reads
# the reads below go through _recall_session_totals, which ignores a start's stored
# duration and counts a running start from its timestamp to the period's edge.
# A session that crosses the period (started in November and stopped in
# December) contributes only the part inside the period, so "this month" is
# every minute actually lived in it.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Time::Local qw(timelocal);
use Scalar::Util qw(blessed);

our $log;

my %RECALL_WEEKDAY = (
	sunday => 0, monday => 1, tuesday => 2, wednesday => 3,
	thursday => 4, friday => 5, saturday => 6,
);

# The spoken analytics resolver. Returns { handled => 1, kind => 'recall',
# speech => '...' } for a question it can answer from the person's own rows, and
# undef for everything else. Its callers are voice_funnel_fast (before the
# person/place/agenda/history resolvers) and the Guide's recall action.
sub voice_recall_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	return undef unless length $low;
	my $device = $meta->{'chip_id'} // '';
	my $now = &subs::rightNow();
	# "today", "yesterday" and a named clock time are the person's calendar, not
	# the box's UTC. Adopt the configured house zone for the whole answer, as the
	# clock and the day-bounds helper do, then put the worker's zone back.
	my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my $answer;
	foreach my $finder (
		\&_recall_doing, \&_recall_longest, \&_recall_pace, \&_recall_time_spent,
		\&_recall_friends, \&_recall_count, \&_recall_seen, \&_recall_unseen,
		\&_recall_last_talk, \&_recall_most_time,
	) {
		$answer = $finder->($low, $device, $now);
		last if $answer;
	}
	$restore_zone->() if ref $restore_zone eq 'CODE';
	return $answer;
}

# The Guide tool's structured arguments turned into the question the resolver
# reads, then answered. undef when the arguments name nothing answerable.
sub voice_recall_action($action, $meta = {}) {
	return undef unless ref $action eq 'HASH';
	my $text = &_recall_ask_text($action);
	return undef unless length $text;
	return &voice_recall_answer($text, $meta);
}

sub _recall_ask_text($action) {
	my $mode = lc($action->{'mode'} // '');
	$mode = 'people' if $mode eq 'seen' || $mode eq 'saw';
	my $when = $action->{'when'} // '';
	my $period = lc($action->{'period'} // '');
	$period = 'this week' if $period eq 'week';
	$period = 'this month' if $period eq 'month';
	$period = 'today' if $period eq 'day';
	$period = 'all time' if $period eq 'all' || $period eq 'alltime' || $period eq 'total' || $period eq 'ever';
	my $app = $action->{'app'} // '';
	my $person = $action->{'person'} // '';
	$app =~ s/^\s+|\s+$//g;
	$person =~ s/^\s+|\s+$//g;
	$when =~ s/^\s+|\s+$//g;

	if ($mode eq 'doing') {
		return length $when ? 'what was i doing at ' . $when : '';
	}
	if ($mode eq 'longest') {
		return length $app ? "what's the longest i've spent $app" : '';
	}
	if ($mode eq 'time') {
		if (!length $app && length $person && length $period) {
			return "how much time did i spend with $person $period";
		}
		return (length $app && length $period) ? "how much time did i spend on $app $period" : '';
	}
	if ($mode eq 'pace') {
		return (length $app && length $period) ? "how much $app am i on pace to do $period" : '';
	}
	if ($mode eq 'friends') {
		return 'who are my friends';
	}
	if ($mode eq 'people') {
		return length $period ? "who did i see $period" : '';
	}
	if ($mode eq 'unseen') {
		my $span = length $period ? $period : 'a month';
		$span = 'a month' if $span eq 'month' || $span eq 'last month' || $span eq 'this month';
		return "who haven't i seen in $span";
	}
	if ($mode eq 'last_talk') {
		my $name = length $person ? $person : $app;
		return length $name ? "when did i last talk to $name" : '';
	}
	if ($mode eq 'most_time') {
		return length $period ? "who did i spend the most time with $period" : '';
	}
	return '';
}

# ---- the shapes ------------------------------------------------------------

# "What was I doing at 3pm yesterday?" - the appointments whose own span
# [timestamp, timestamp + abs(duration)) covers that moment.
sub _recall_doing($low, $device, $now) {
	return undef unless $low =~ /\bwhat\s+(?:was|were)\s+(?:i|we)\s+doing\b/;
	my $at = &_recall_moment($low, $now);
	return undef unless defined $at;
	# A session can be long, but a look-back of a week covers any single one the
	# house logs without turning the query into a table scan.
	my $rows = &_recall_rows(
		"select app, type, subtype, timestamp, duration, notes from appointments where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? order by cast(timestamp as integer) asc",
		$at - 7 * 86400000, $at);
	my $open = &_recall_private_open($device);
	my @cover;
	foreach my $row ( @{$rows} ) {
		next unless &_recall_row_visible($row, $device, $open);
		my $from = $row->{'timestamp'};
		next unless defined $from && $from =~ /^\d+$/;
		my $duration = &_recall_duration_ms($row);
		next unless defined $duration && $duration > 0;
		$from += 0;
		next unless $from <= $at && $at < $from + $duration;
		push @cover, { row => $row, from => $from, duration => $duration };
	}
	return undef unless @cover;
	# A nested session (an app inside another app) starts later and is the more
	# specific answer; a tie goes to the longer span.
	my ($pick) = sort { $b->{'from'} <=> $a->{'from'} || $b->{'duration'} <=> $a->{'duration'} } @cover;
	my $label = &_recall_app_name($pick->{'row'}->{'app'});
	return undef unless length $label;
	my $clock = &subs::_voice_funnel_agenda_clock($at);
	my $day = &_recall_day_word($low);
	my $speech = 'At ' . $clock . ' ' . $day . ' you were doing ' . $label . '.';
	return { handled => 1, kind => 'recall', mode => 'doing', app => $pick->{'row'}->{'app'}, speech => $speech };
}

# "What's the longest I've spent programming?" - the largest abs(duration) for
# one app, read off its session rows.
sub _recall_longest($low, $device, $now) {
	return undef unless $low =~ /\blongest\b/
		&& $low =~ /\bspen[dt]\b|\bspending\b|\bspend\b/;
	my $entity;
	if ($low =~ /\bspen[dt]\s+(?:doing\s+|on\s+|in\s+)?(.+?)\s*[?.!]*$/) { $entity = $1; }
	elsif ($low =~ /\bspending\s+(?:on\s+|in\s+)?(.+?)\s*[?.!]*$/) { $entity = $1; }
	return undef unless defined $entity && length $entity;
	$entity =~ s/^\s*(?:the|my|our|time|doing)\s+//;
	$entity =~ s/\s+$//;
	return undef unless length $entity;
	my $app = &_recall_resolve_app($entity, $device);
	return undef unless length $app;
	my $rows = &_recall_rows(
		"select app, type, subtype, timestamp, duration, notes from appointments where app = ? order by cast(timestamp as integer) asc",
		$app);
	my $open = &_recall_private_open($device);
	my @visible = grep { &_recall_row_visible($_, $device, $open) } @{$rows};
	my @timed;
	foreach my $part ( @{ &_recall_session_totals(\@visible, $now) } ) {
		next unless defined $part->{'ms'} && $part->{'ms'} > 0;
		push @timed, {
			row => $part->{'row'},
			duration => $part->{'ms'},
			ts => 0 + ($part->{'row'}->{'timestamp'} // 0),
		};
	}
	return undef unless @timed;
	# Prefer the session rows; a row with no elapsed kind (a picture, a note)
	# is only read when the app has no session at all.
	my @session = grep { lc($_->{'row'}->{'type'} // '') =~ /^(?:start|stop|pause|record)$/ } @timed;
	@timed = @session if @session;
	my ($best) = sort { $b->{'duration'} <=> $a->{'duration'} || $b->{'ts'} <=> $a->{'ts'} } @timed;
	my $label = &_recall_app_name($app);
	my $speech = 'The longest you have spent on ' . $label . ' was '
		. &_recall_duration_words($best->{'duration'}) . ', on '
		. &subs::_voice_funnel_when($best->{'ts'}) . '.';
	return { handled => 1, kind => 'recall', mode => 'longest', app => $app, seconds => int($best->{'duration'} / 1000), speech => $speech };
}

# "How much programming am I on pace to do this week?" - the rate carried to the
# end of a period still running, read from the same appointment statistics the
# window's Time view shows. A finished period has no pace to carry, so the tool
# only asks this for today, this week, this month or the year.
sub _recall_pace($low, $device, $now) {
	return undef unless $low =~ /\bpace\b/;
	my $period = &_recall_period_word($low);
	return undef unless length $period;
	return undef unless $period eq 'today' || $period eq 'this week'
		|| $period eq 'this month' || $period eq 'all';
	my $entity = '';
	if ($low =~ /\bhow\s+much\s+(.+?)\s+(?:am\s+i|are\s+we|have\s+i|did\s+i)\b/s) {
		$entity = $1;
	}
	elsif ($low =~ /\bmy\s+(.+?)\s+pace\b/s) { $entity = $1; }
	elsif ($low =~ /\bpace\s+for\s+(.+?)\s*$/s) { $entity = $1; }
	return undef unless defined $entity && length $entity;
	$entity =~ s/\s+(?:today|yesterday|this\s+week|last\s+week|this\s+month|last\s+month|all[\s-]*time|in\s+total|so\s+far)\b.*$//s;
	$entity =~ s/^\s*(?:the|my|our|time|doing|spending|on)\s+//;
	$entity =~ s/\s+$//;
	return undef unless length $entity;
	my $app = &_recall_resolve_app($entity, $device);
	return undef unless length $app && &_recall_app_visible($app, $device);
	my $key = $period eq 'today' ? 'today'
		: $period eq 'this week' ? 'week'
		: $period eq 'this month' ? 'month' : 'year';
	my $stats = eval { &subs::appointment_statistics_for($app, $now) };
	return undef unless ref $stats eq 'HASH';
	my ($p) = grep { ref $_ eq 'HASH' && ($_->{'key'} // '') eq $key }
		@{ $stats->{'periods'} || [] };
	return undef unless $p;
	my $label = &_recall_app_name($app);
	my $done = int(($p->{'duration'} || 0) / 1000);
	my $projected = ref $p->{'projected'} eq 'HASH' ? $p->{'projected'}->{'duration'} : undef;
	my $when = $period eq 'all' ? 'this year' : $period;
	my $speech;
	if (defined $projected) {
		$speech = 'You are on pace for ' . &_recall_duration_words($projected)
			. ' of ' . $label . ' ' . $when . '.';
		$speech .= ' You have done ' . &_recall_duration_words($done * 1000) . ' so far.' if $done > 0;
	}
	else {
		$speech = 'You have done ' . &_recall_duration_words($done * 1000)
			. ' of ' . $label . ' ' . $when
			. '; it is too early to carry a pace yet.';
	}
	return { handled => 1, kind => 'recall', mode => 'pace', app => $app,
		seconds => $done,
		projected_seconds => (defined $projected ? int($projected / 1000) : undef),
		speech => $speech };
}

# "How much time did I spend on <app> this week?" - the sum of the app's
# durations in one period. The same answer serves the shapes the person
# actually says: "how much programming have I done this week", "how many
# hours have I spent programming this week", "how long have I spent drinking
# water this week", "how much time have I spent vaping this week" and "how
# much time have I been programming this week". The continuous form ("have I
# been ...") is as common as the perfect one and names the app after the
# auxiliaries, so it carries its own reading. The entity is whatever sits
# between the question word and the period; only an app that resolves to
# exactly one visible app is answered.
sub _recall_time_spent($low, $device, $now) {
	my $spent = $low =~ /\bspen[dt]\b|\bspending\b|\bspend\b/ ? 1 : 0;
	my $done = $low =~ /\bhow\s+much\b.*\bhave\s+(?:i|we)\s+done\b/ ? 1 : 0;
	my $been = $low =~ /\bhow\s+(?:much|many|long)\b.*\bhave\s+(?:i|we|you)\s+been\b/ ? 1 : 0;
	return undef unless $spent || $done || $been;
	return undef unless $low =~ /\bhow\s+much\s+time\b/
		|| $low =~ /\bhow\s+many\s+(?:hours?|minutes?)\b/
		|| $low =~ /\bhow\s+long\b/
		|| $done || $been;
	my $period = &_recall_period_word($low);
	return undef unless length $period;
	my ($entity, $prep);
	if ($been) {
		# "how much programming have I been doing" puts the app before the
		# auxiliaries; "how much time have I been programming" puts it after.
		if ($low =~ /\bhow\s+much\s+(.+?)\s+have\s+(?:i|we|you)\s+been\s+(?:doing|spending)\b/s) { $entity = $1; }
		elsif ($low =~ /\bhow\s+(?:much\s+time|many\s+(?:hours?|minutes?)|long)\s+have\s+(?:i|we|you)\s+been\s+(.+?)\s*$/s) { $entity = $1; }
	}
	elsif ($done) {
		if ($low =~ /\bhow\s+much\s+(.+?)\s+have\s+(?:i|we)\s+done\b/s) { $entity = $1; }
	}
	else {
		if ($low =~ /\bspen[dt]\s+(?:doing\s+)?(on|with|in)\s+(.+?)\s*$/s) { $prep = $1; $entity = $2; }
		elsif ($low =~ /\bspen[dt]\s+(.+?)\s*$/s) { $entity = $1; }
		elsif ($low =~ /\bspending\s+(on|with|in)\s+(.+?)\s*$/s) { $prep = $1; $entity = $2; }
		elsif ($low =~ /\bspending\s+(.+?)\s*$/s) { $entity = $1; }
	}
	return undef unless defined $entity && length $entity;
	$entity =~ s/\s+(?:this|last)\s+(?:year|month|week)\s*$//;
	$entity =~ s/\s+(?:today|yesterday)\s*$//;
	$entity =~ s/\s+(?:all[\s-]*time|in\s+total|ever|all)\s*$//;
	$entity =~ s/^\s*(?:the|my|our|time|doing|spending|working\s+on)\s+//;
	$entity =~ s/\s+$//;
	return undef unless length $entity;
	my $person = (defined $prep && $prep eq 'with') ? 1 : 0;
	my @apps;
	if ($person) {
		# "spent with <person>" names a person, never an app; an ambiguous or
		# unknown name declines so the Guide can ask rather than guess.
		my $who = &_recall_resolve_person($entity, $device);
		return undef unless length $who;
		@apps = ($who);
	}
	else {
		# One app, or several joined by "and"/"," for a combined total. The whole
		# phrase is tried first, so an app whose own name carries "and" (Riverside Gas
		# and Variety) is not split.
		my @parts = grep { length } map { my $p = $_; $p =~ s/^\s+|\s+$//g; $p }
			split /\s+and\s+|\s*,\s*|\s*\+\s*/i, $entity;
		if (scalar @parts > 1) {
			my @resolved = map { &_recall_resolve_app($_, $device) } @parts;
			if (!grep { !length } @resolved) {
				my %distinct;
				@resolved = grep { !$distinct{$_}++ } @resolved;
				@apps = @resolved if scalar @resolved > 1;
			}
		}
		unless (@apps) {
			my $whole = &_recall_resolve_app($entity, $device);
			return undef unless length $whole;
			@apps = ($whole);
		}
	}
	my %seen_app;
	@apps = grep { !$seen_app{$_}++ } @apps;
	my ($begin, $end) = &_recall_period_bounds($period, $now);
	return undef unless defined $begin && defined $end;
	my $open = &_recall_private_open($device);
	my @visible;
	foreach my $app ( @apps ) {
		# Every session that can touch the period: a stop that began before it,
		# or a start still running. A row wholly before the start or after the end
		# is left out.
		my $rows = &_recall_rows(
			"select app, type, subtype, timestamp, stop_timestamp, duration, notes from appointments where app = ? and cast(timestamp as integer) < ? and (stop_timestamp is null or stop_timestamp = '' or cast(stop_timestamp as integer) > ?) order by cast(timestamp as integer) asc",
			$app, $end, $begin);
		foreach my $row ( @{$rows} ) {
			next unless &_recall_row_visible($row, $device, $open);
			next unless ($row->{'app'} // '') eq $app;
			next unless &_recall_presence($row);
			push @visible, $row;
		}
	}
	# A session that crosses a boundary contributes only the part inside it: a
	# running start reaches to the period's edge, and a stop that began before
	# the period is clipped at its start. This is why a November session's
	# December portion is counted in December.
	my $asof = (defined $now && defined $end && $now > $end) ? $end : $now;
	my $total = 0;
	foreach my $part ( @{ &_recall_session_totals(\@visible, $asof, $begin, $end) } ) {
		$total += $part->{'ms'} if defined $part->{'ms'};
	}
	return undef unless $total > 0;
	my @labels = map { &_recall_app_name($_) } @apps;
	my $label = @labels == 1 ? $labels[0] : &_recall_list(@labels);
	my $when = $period eq 'all' ? 'in total' : $period;
	my $speech = 'You spent ' . &_recall_duration_words($total)
		. ($person ? ' with ' : ' on ') . $label . ' ' . $when . '.';
	my %answer = (
		handled => 1, kind => 'recall', mode => 'time',
		app => join(',', @apps), seconds => int($total / 1000), speech => $speech,
	);
	$answer{'person'} = $apps[0] if $person;
	return \%answer;
}

# "Who are my friends?" - the person apps whose relationship setting is friend.
sub _recall_friends($low, $device, $now) {
	return undef unless $low =~ /\bwho(?:'s|\s+(?:are|r))\s+(?:my|our)\s+friends?\b/;
	my $people = eval { &subs::person_relationships() } || {};
	return undef unless ref $people eq 'HASH' && scalar keys %{$people};
	my @names;
	foreach my $app ( sort keys %{$people} ) {
		next unless (($people->{$app}->{'value'} // '') eq 'friend');
		next unless &_recall_app_visible($app, $device);
		my $name = &_recall_app_name($app);
		push @names, $name if length $name;
	}
	return undef unless @names;
	my $speech = @names == 1
		? 'Your friend is ' . $names[0] . '.'
		: 'Your friends are ' . &_recall_list(@names[0 .. ($#names > 11 ? 11 : $#names)])
			. ($#names > 11 ? ' and ' . ($#names - 11) . ' more' : '') . '.';
	return { handled => 1, kind => 'recall', mode => 'friends', count => scalar @names, speech => $speech };
}

# "How many people do I know?" - the active person apps the house holds. A
# hidden person is not counted, and a house with no people leaves the turn.
sub _recall_count($low, $device, $now) {
	return undef unless $low =~ /\bhow\s+many\s+(?:people|contacts|persons?)\b/;
	# "know" and "have records" are the count's own shapes; a bare "have"
	# would also claim "how many people have I seen", which is a history read.
	return undef unless $low =~ /\bknow\b/
		|| $low =~ /\bhow\s+many\s+(?:people|contacts|persons?)\s+do\s+(?:i|we)\s+have\b/
		|| $low =~ /\bhow\s+many\s+(?:people|contacts|persons?)\s+does\s+the\s+house\s+have\b/
		|| $low =~ /\brecords?\b/;
	my $apps = &_recall_person_apps();
	return undef unless @{$apps};
	my @visible = grep { &_recall_app_visible($_, $device) } @{$apps};
	return undef unless @visible;
	my $n = scalar @visible;
	my $speech = $n == 1 ? 'You know one person.' : 'You know ' . $n . ' people.';
	return { handled => 1, kind => 'recall', mode => 'count', count => $n, speech => $speech };
}

# "Who did I see last week?" - the person apps with a presence row in a period.
sub _recall_seen($low, $device, $now) {
	return undef unless $low =~ /\bwho\s+did\s+(?:i|we)\s+see\b/;
	my $period = &_recall_period_word($low);
	return undef unless length $period;
	my ($begin, $end) = &_recall_period_bounds($period, $now);
	return undef unless defined $begin && defined $end;
	my $apps = &_recall_person_apps();
	return undef unless @{$apps};
	my $rows = &_recall_rows_for_apps($apps);
	my $open = &_recall_private_open($device);
	my %seen;
	foreach my $row ( @{$rows} ) {
		next unless &_recall_row_visible($row, $device, $open);
		next unless &_recall_presence($row);
		my $ts = $row->{'timestamp'};
		next unless defined $ts && $ts =~ /^\d+$/;
		next unless $ts + 0 >= $begin && $ts + 0 < $end;
		my $app = $row->{'app'};
		$seen{$app} = $ts + 0 if !defined $seen{$app} || $ts + 0 > $seen{$app};
	}
	return undef unless scalar keys %seen;
	my @names = map { &_recall_app_name($_) } sort { $seen{$b} <=> $seen{$a} } keys %seen;
	@names = grep { length } @names;
	return undef unless @names;
	my @shown = @names > 8 ? @names[0 .. 7] : @names;
	my $more = @names > 8 ? ' and ' . (scalar(@names) - 8) . ' more' : '';
	my $speech = ($period eq 'all' ? 'In total' : ucfirst($period)) . ' you saw ' . &_recall_list(@shown) . $more . '.';
	return { handled => 1, kind => 'recall', mode => 'seen', period => $period, count => scalar @names, speech => $speech };
}

# "Who haven't I seen in a month?" - person apps whose newest presence row is
# older than the span.
sub _recall_unseen($low, $device, $now) {
	return undef unless $low =~ /\bwho\b.*\bhaven'?t\b.*\bseen\b/;
	my $days = &_recall_unseen_days($low);
	return undef unless defined $days;
	my $cutoff = $now - $days * 86400000;
	my $apps = &_recall_person_apps();
	return undef unless @{$apps};
	my $rows = &_recall_rows_for_apps($apps);
	my $open = &_recall_private_open($device);
	my (%last, %ever);
	foreach my $row ( @{$rows} ) {
		next unless &_recall_row_visible($row, $device, $open);
		next unless &_recall_presence($row);
		my $ts = $row->{'timestamp'};
		next unless defined $ts && $ts =~ /^\d+$/;
		next if $ts + 0 > $now;
		my $app = $row->{'app'};
		$ever{$app} = 1;
		$last{$app} = $ts + 0 if !defined $last{$app} || $ts + 0 > $last{$app};
	}
	# A person with no presence row at all was never seen, which is a different
	# answer: only the ones the house has actually met are named here.
	my @names = map { &_recall_app_name($_) }
		sort { ($last{$a} // 0) <=> ($last{$b} // 0) }
		grep { $ever{$_} && defined $last{$_} && $last{$_} < $cutoff }
		keys %ever;
	@names = grep { length } @names;
	return undef unless @names;
	my @shown = @names > 8 ? @names[0 .. 7] : @names;
	my $more = @names > 8 ? ' and ' . (scalar(@names) - 8) . ' more' : '';
	my $span = &_recall_span_words($days);
	my $speech = 'You have not seen ' . &_recall_list(@shown) . $more . ' in ' . $span . '.';
	return { handled => 1, kind => 'recall', mode => 'unseen', days => $days, count => scalar @names, speech => $speech };
}

# "When did I last talk to Casey?" - the newest call or SMS row under the
# person's own app.
sub _recall_last_talk($low, $device, $now) {
	my $name;
	if ($low =~ /\bwhen\s+did\s+(?:i|we)\s+last\s+(?:talk|speak|chat)\s+(?:to|with)\s+(.+?)\s*[?.!]*$/) {
		$name = $1;
	}
	elsif ($low =~ /\bwhen\s+did\s+(?:i|we)\s+last\s+(?:call|text|message)\s+(.+?)\s*[?.!]*$/) {
		$name = $1;
	}
	else {
		return undef;
	}
	$name =~ s/^\s+|\s+$//g;
	return undef unless length $name;
	my $app = &_recall_resolve_person($name, $device);
	return undef unless length $app;
	my $rows = &_recall_rows(
		"select app, type, subtype, timestamp, notes from appointments where app = ? and (type = 'sms' or subtype = 'phone') order by cast(timestamp as integer) desc",
		$app);
	my $open = &_recall_private_open($device);
	my $latest;
	foreach my $row ( @{$rows} ) {
		next unless &_recall_row_visible($row, $device, $open);
		my $ts = $row->{'timestamp'};
		next unless defined $ts && $ts =~ /^\d+$/;
		next if $ts + 0 > $now;
		$latest = { row => $row, ts => $ts + 0 } if !$latest || $ts + 0 > $latest->{'ts'};
	}
	return undef unless $latest;
	my $label = &_recall_app_name($app);
	my $type = lc($latest->{'row'}->{'type'} // '');
	my $subtype = lc($latest->{'row'}->{'subtype'} // '');
	my $speech;
	if ($subtype eq 'phone' && $type eq 'start' && ($now - $latest->{'ts'}) <= 12 * 3600000) {
		$speech = 'You are talking to ' . $label . ' now, since ' . &subs::_voice_funnel_when($latest->{'ts'}) . '.';
	}
	else {
		$speech = 'You last talked to ' . $label . ' on ' . &subs::_voice_funnel_when($latest->{'ts'}) . '.';
	}
	return { handled => 1, kind => 'recall', mode => 'last_talk', app => $app, speech => $speech };
}

# "Who did I spend the most time with this month?" - the person app with the
# largest summed duration in one period.
sub _recall_most_time($low, $device, $now) {
	return undef unless $low =~ /\bwho\s+did\s+(?:i|we)\s+spend\s+the\s+most\s+time\s+with\b/;
	my $period = &_recall_period_word($low);
	return undef unless length $period;
	my ($begin, $end) = &_recall_period_bounds($period, $now);
	return undef unless defined $begin && defined $end;
	my $apps = &_recall_person_apps();
	return undef unless @{$apps};
	my $rows = &_recall_rows_for_apps($apps);
	my $open = &_recall_private_open($device);
	my @visible;
	foreach my $row ( @{$rows} ) {
		next unless &_recall_row_visible($row, $device, $open);
		next unless &_recall_presence($row);
		push @visible, $row;
	}
	# A session that crosses the period contributes only its part inside it.
	my $asof = (defined $now && defined $end && $now > $end) ? $end : $now;
	my %total;
	foreach my $part ( @{ &_recall_session_totals(\@visible, $asof, $begin, $end) } ) {
		next unless defined $part->{'ms'};
		my $app = $part->{'row'}->{'app'} // '';
		$total{$app} += $part->{'ms'} if length $app;
	}
	my @ranked = sort { $total{$b} <=> $total{$a} } grep { ($total{$_} // 0) > 0 } keys %total;
	return undef unless @ranked;
	# A tie is a question the resolver cannot answer without guessing.
	return undef if @ranked > 1 && $total{$ranked[0]} == $total{$ranked[1]};
	my $app = $ranked[0];
	my $label = &_recall_app_name($app);
	return undef unless length $label;
	my $speech = 'You spent the most time with ' . $label . ' ' . ($period eq 'all' ? 'in total' : $period) . ', '
		. &_recall_duration_words($total{$app}) . '.';
	return { handled => 1, kind => 'recall', mode => 'most_time', app => $app, period => $period, seconds => int($total{$app} / 1000), speech => $speech };
}

# ---- resolution and row helpers -------------------------------------------

# An app by the words the person used. guide_resolve_target is model-free and
# handles aliases and the display name; an ambiguous name returns '' so the
# Guide keeps the turn. The whole phrase is tried first, then the last word of
# a multi-word phrase ("drinking water" -> "water"), then a small stem fallback
# for the trailing -ing/-ed/-s ("vaping" -> "vape"). Exactly one visible app
# must resolve; anything else is left to the Guide. The record search is the
# same fallback history uses.
sub _recall_resolve_app($name, $device) {
	$name = defined $name ? $name : '';
	$name =~ s/^\s+|\s+$//g;
	return '' unless length $name;
	my @phrase = ($name);
	if ($name =~ /\s/) {
		my ($last) = $name =~ /(\S+)\s*$/;
		push @phrase, $last if defined $last && length $last && $last ne $name;
	}
	my (%resolved, %seen);
	my $ambiguous = 0;
	foreach my $base ( @phrase ) {
		foreach my $word ( $base, &_recall_app_stems($base) ) {
			next unless defined $word && length $word;
			next if $seen{$word}++;
			my $r = eval { &subs::guide_resolve_target($word, kind => 'app') } || {};
			if (ref $r eq 'HASH' && $r->{'ok'} && ref $r->{'target'} eq 'HASH') {
				my $app = $r->{'target'}->{'app'} // '';
				$resolved{$app} = 1 if length $app && &_recall_app_visible($app, $device);
			}
			elsif (ref $r eq 'HASH' && (($r->{'reason'} // '') eq 'ambiguous')) {
				$ambiguous = 1;
			}
		}
	}
	return '' if $ambiguous;
	my @apps = keys %resolved;
	return @apps == 1 ? $apps[0] : '' if @apps;
	my $found = eval { &Manager::help_search($name, $device) };
	return '' unless ref $found eq 'HASH' && ref $found->{'apps'} eq 'ARRAY' && @{ $found->{'apps'} };
	my @found = @{ $found->{'apps'} };
	return '' if @found > 1 && ($found[0]->{'count'} // 0) == ($found[1]->{'count'} // 0);
	my $app = $found[0]->{'app'} // '';
	return length $app && &_recall_app_visible($app, $device) ? $app : '';
}

# The stem forms a spoken name may carry: the trailing -ing/-ed/-s is dropped,
# and the usual silent e or doubled consonant is offered beside it. This is a
# handful of candidates, not a general stemmer: an app named `vape` is reached
# from "vaping", an app named `program` from "programmed", and a plural reaches
# its singular. Nothing here decides by itself - _recall_resolve_app accepts a
# candidate only when it resolves to exactly one visible app.
sub _recall_app_stems($name) {
	my $word = lc(defined $name ? $name : '');
	my @stem;
	if ($word =~ /^(.{3,})ing$/) {
		my $base = $1;
		push @stem, $base;
		push @stem, $base . 'e';
		push @stem, substr($base, 0, -1) if $base =~ /(.)\1$/;
	}
	if ($word =~ /^(.{3,})ed$/) {
		my $base = $1;
		push @stem, $base;
		push @stem, $base . 'e';
		push @stem, substr($base, 0, -1) if $base =~ /(.)\1$/;
	}
	if ($word =~ /^(.{3,})s$/ && $word !~ /ss$/) {
		push @stem, $1;
	}
	return @stem;
}

sub _recall_resolve_person($name, $device) {
	$name = defined $name ? $name : '';
	$name =~ s/^\s+|\s+$//g;
	return '' unless length $name;
	my $r = eval { &subs::guide_resolve_target($name, kind => 'person') } || {};
	return '' unless ref $r eq 'HASH' && $r->{'ok'} && ref $r->{'target'} eq 'HASH';
	my $app = $r->{'target'}->{'app'} // '';
	return length $app && &_recall_app_visible($app, $device) ? $app : '';
}

# The person apps: every active person construct's app, as the People table keeps
# it (a person construct is a row with an app; a house account has none).
sub _recall_person_apps() {
	my $rows = &_recall_rows(
		"select app from people where app is not null and app != '' and status = 'active'");
	my %seen;
	my @apps;
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'} // '';
		next unless length $app;
		next if $seen{$app}++;
		push @apps, $app;
	}
	return \@apps;
}

sub _recall_rows_for_apps($apps) {
	return [] unless ref $apps eq 'ARRAY' && @{$apps};
	my $placeholders = join ', ', map { '?' } @{$apps};
	return &_recall_rows(
		"select app, type, subtype, timestamp, duration, notes from appointments where app in ($placeholders) order by cast(timestamp as integer) desc",
		@{$apps});
}

sub _recall_rows($sql, @args) {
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

sub _recall_app_visible($app, $device) {
	return 0 unless defined $app && length $app;
	return eval { &Manager::help_app_visible($app, $device) } ? 1 : 0;
}

sub _recall_private_open($device) {
	return eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
}

sub _recall_row_visible($row, $device, $open) {
	my $app = $row->{'app'} // '';
	return 0 unless length $app;
	return 0 unless &_recall_app_visible($app, $device);
	return 0 if (eval { &subs::appointment_private_now($row) } || 0) && !$open;
	return 1;
}

# A row's length in milliseconds. The log stores a session as a negative
# accrual (-1h) and a call as a positive span; both are read by size.
sub _recall_duration_ms($row) {
	my $d = $row->{'duration'};
	return undef unless defined $d && $d =~ /^\s*-?\d+(?:\.\d+)?\s*$/;
	return abs(int($d + 0));
}

# The length each row actually contributes, with sessions read the way the log
# stores them. A `stop`, a `record` or a plain row carries the measured span in
# `duration` (and, for a finished stop, its own start and stop timestamps). A
# `start` row is different: its duration is the length the session was *planned*
# for, not the time it has run, so it is never read. A start that a later stop
# completes is covered by that stop's measured span and adds nothing; a start
# with no following stop is still running and counts from its timestamp to the
# period's edge. The rows are walked in time order, so a start can only pair with
# a stop that follows it. The contribution is clipped to [begin,end], so a
# session that opened in November and closed in December gives December only its
# December part. With no bounds the whole span counts (the longest-session read).
sub _recall_session_totals($rows, $now, $begin = undef, $end = undef) {
	my @sorted = sort {
		(0 + ($a->{'timestamp'} // 0)) <=> (0 + ($b->{'timestamp'} // 0))
	} @{ ref $rows eq 'ARRAY' ? $rows : [] };
	my $asof = defined $now ? int($now + 0) : 0;
	$asof = $end if defined $end && $end < $asof;
	my $period_begin = defined $begin ? int($begin + 0) : 0;
	my $period_end = defined $end ? int($end + 0) : $asof + 1;
	my $overlap = sub {
		my ($from, $to) = @_;
		$from = $period_begin if $from < $period_begin;
		$to = $period_end if $to > $period_end;
		return $to > $from ? $to - $from : 0;
	};
	my %open;
	my @out;
	foreach my $row ( @sorted ) {
		my $type = lc($row->{'type'} // '');
		my $app = $row->{'app'} // '';
		my $ts = $row->{'timestamp'};
		next unless defined $ts && $ts =~ /^\d+$/;
		$ts += 0;
		if ($type eq 'start') {
			push @{$open{$app}}, $row;
			next;
		}
		if ($type eq 'stop' && @{$open{$app} || []}) {
			# This stop is the measured end of the latest start before it, so
			# the start's planned duration is not counted a second time.
			pop @{$open{$app}};
		}
		my $stop = $row->{'stop_timestamp'};
		my $finish;
		if (defined $stop && $stop =~ /^\d+$/ && $stop + 0 > $ts) {
			$finish = $stop + 0;
		}
		else {
			my $ms = &_recall_duration_ms($row);
			$finish = defined $ms ? $ts + $ms : $ts;
		}
		my $ms = $overlap->($ts, $finish);
		push @out, { row => $row, ms => $ms } if $ms > 0;
	}
	foreach my $app ( keys %open ) {
		foreach my $row ( @{$open{$app}} ) {
			my $ms = $overlap->(0 + $row->{'timestamp'}, $asof);
			push @out, { row => $row, ms => $ms } if $ms > 0;
		}
	}
	return \@out;
}

# A presence row: the person's own app was started, stopped or recorded, but a
# call or a text is conversation, not a visit.
sub _recall_presence($row) {
	my $type = lc($row->{'type'} // '');
	my $subtype = lc($row->{'subtype'} // '');
	return 0 if $type eq 'sms' || $subtype eq 'phone';
	return $type =~ /^(?:start|stop|record)$/ ? 1 : 0;
}

sub _recall_app_name($app) {
	my $name = eval { &subs::format_name($app) } || $app;
	$name = $app unless defined $name && length $name;
	return $name // '';
}

# A period named in the question, in the bounds helper's vocabulary.
sub _recall_period_word($low) {
	return 'last year' if $low =~ /\blast\s+year\b/;
	return 'this year' if $low =~ /\bthis\s+year\b/;
	return 'last month' if $low =~ /\blast\s+month\b/;
	return 'this month' if $low =~ /\bthis\s+month\b/;
	return 'last week' if $low =~ /\blast\s+week\b/;
	return 'this week' if $low =~ /\bthis\s+week\b/;
	return 'yesterday' if $low =~ /\byesterday\b/;
	return 'today' if $low =~ /\btoday\b/;
	return 'all' if $low =~ /\ball[\s-]*time\b/ || $low =~ /\bin\s+total\b/
		|| $low =~ /\bever\b/ || $low =~ /\bentire\s+history\b/ || $low =~ /\ball\b/;
	return '';
}

# The start and end of a named period, on the same calendar the agenda and the
# budget read: a week begins on Sunday, a month is however many days it holds,
# and every boundary is in the configured house zone. Yesterday and last week
# are the period before today's own start, not "now minus 24 hours": on the
# clock-change day that subtraction lands on the wrong date.
sub _recall_period_bounds($period, $now) {
	my ($begin, $end);
	if ($period eq 'all') {
		my $at = defined $now ? $now : &subs::rightNow();
		return (0, $at + 1);
	}
	if ($period eq 'today') {
		($begin, $end) = &subs::period_bounds('day', $now);
	}
	elsif ($period eq 'yesterday') {
		my ($today) = &subs::period_bounds('day', $now);
		($begin, $end) = &subs::period_bounds('day', $today - 1);
	}
	elsif ($period eq 'this week') {
		($begin, $end) = &subs::period_bounds('week', $now);
	}
	elsif ($period eq 'last week') {
		my ($this) = &subs::period_bounds('week', $now);
		($begin, $end) = &subs::period_bounds('week', $this - 1);
	}
	elsif ($period eq 'this month') {
		($begin, $end) = &subs::period_bounds('month', $now);
	}
	elsif ($period eq 'last month') {
		my ($this) = &subs::period_bounds('month', $now);
		($begin, $end) = &subs::period_bounds('month', $this - 1);
	}
	elsif ($period eq 'this year') {
		($begin, $end) = &subs::period_bounds('year', $now);
	}
	elsif ($period eq 'last year') {
		my ($this) = &subs::period_bounds('year', $now);
		($begin, $end) = &subs::period_bounds('year', $this - 1);
	}
	return unless defined $begin && defined $end;
	return ($begin, $end);
}

# "in a month" / "in two weeks" / "in a year": the look-back for "who haven't I
# seen". undef when the question names no span, so the Guide keeps the turn.
sub _recall_unseen_days($low) {
	return 1095 if $low =~ /\bin\s+(?:three|3)\s+years?\b/;
	return 730 if $low =~ /\bin\s+(?:two|2)\s+years?\b/;
	return 365 if $low =~ /\bin\s+(?:a|an|one)\s+years?\b/;
	return 30 if $low =~ /\bin\s+(?:a|an|one)\s+months?\b/;
	return 14 if $low =~ /\bin\s+(?:two|2)\s+weeks?\b/;
	return 7 if $low =~ /\bin\s+(?:a|an|one)\s+weeks?\b/;
	return undef;
}

sub _recall_span_words($days) {
	return $days % 365 == 0 ? ($days / 365 == 1 ? 'a year' : ($days / 365) . ' years')
		: $days % 30 == 0 ? ($days / 30 == 1 ? 'a month' : ($days / 30) . ' months')
		: $days % 7 == 0 ? ($days / 7 == 1 ? 'a week' : ($days / 7) . ' weeks')
		: $days . ' days';
}

# A moment named as a clock time on a day word. "3pm yesterday" and "yesterday
# at 3pm" are the same moment. A clock with no day, or a day with no clock, is
# not specific enough to answer, so it returns undef.
sub _recall_moment($low, $now) {
	my ($hour, $min);
	if ($low =~ /\b(\d{1,2}):(\d{2})\s*(am|pm)\b/) {
		($hour, $min) = ($1 + 0, $2 + 0);
		if ($3 eq 'pm' && $hour < 12) { $hour += 12; }
		elsif ($3 eq 'am' && $hour == 12) { $hour = 0; }
	}
	elsif ($low =~ /\b(\d{1,2})\s*(am|pm)\b/) {
		($hour, $min) = ($1 + 0, 0);
		if ($2 eq 'pm' && $hour < 12) { $hour += 12; }
		elsif ($2 eq 'am' && $hour == 12) { $hour = 0; }
	}
	elsif ($low =~ /\b(\d{1,2}):(\d{2})\b/) {
		($hour, $min) = ($1 + 0, $2 + 0);
	}
	else {
		return undef;
	}
	return undef if $hour > 23 || $min > 59;
	my @day = localtime($now / 1000);
	my $year = $day[5];
	my $mon = $day[4];
	my $mday = $day[3];
	if ($low =~ /\byesterday\b/) {
		($year, $mon, $mday) = (localtime(($now - 86400000) / 1000))[5, 4, 3];
	}
	elsif ($low =~ /\btoday\b/) {
		# the clock's own day
	}
	elsif ($low =~ /\b(?:last|this)\s+(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b/) {
		my $word = $1;
		my $want = $RECALL_WEEKDAY{$word};
		my $have = $day[6];
		my $back = ($have - $want + 7) % 7;
		$back = 7 if $back == 0 && $low =~ /\blast\b/;
		($year, $mon, $mday) = (localtime(($now - $back * 86400000) / 1000))[5, 4, 3];
	}
	else {
		return undef;
	}
	my $epoch = eval { timelocal(0, $min, $hour, $mday, $mon, $year) };
	return defined $epoch ? $epoch * 1000 : undef;
}

sub _recall_day_word($low) {
	return 'yesterday' if $low =~ /\byesterday\b/;
	return 'today' if $low =~ /\btoday\b/;
	if ($low =~ /\b(?:last|this)\s+(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b/) {
		return 'on ' . ucfirst($1);
	}
	return 'then';
}

sub _recall_duration_words($ms) {
	my $seconds = int(abs($ms) / 1000);
	my $hours = int($seconds / 3600);
	my $minutes = int(($seconds % 3600) / 60);
	my $rest = $seconds % 60;
	my @part;
	push @part, $hours . ($hours == 1 ? ' hour' : ' hours') if $hours;
	push @part, $minutes . ($minutes == 1 ? ' minute' : ' minutes') if $minutes;
	push @part, $rest . ($rest == 1 ? ' second' : ' seconds') if $rest || !@part;
	return join ' ', @part;
}

# "A", "A and B", "A, B and C".
sub _recall_list(@items) {
	my @list = grep { defined $_ && length $_ } @items;
	return '' unless @list;
	return $list[0] if @list == 1;
	my $last = pop @list;
	return join(', ', @list) . ' and ' . $last;
}

1;
