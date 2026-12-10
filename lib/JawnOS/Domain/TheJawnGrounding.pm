package subs;

# TheJawnGrounding: one bounded line of house ground-truth appended after the
# persona block and the mood words, for the principal only. It is how the
# character knows the day it is speaking into without scraping anything:
# the wall clock, the clothesline's place from the continent fixes, the top
# app in the week's Guide turns (the evaluation ledger), the next appointment
# that is not private, and the watch's steps today. Every fact is read behind
# its own eval and simply absent when its source has nothing, so a missing
# table, a locked house or a stale fix degrades to a shorter line, never to a
# wrong one. The composer is pure; the wrapper is the only impure part. See
# docs/personality-roadmap.md slice 7.
use strict;
use warnings;
use JSON::PP ();

my $THE_JAWN_GROUNDING_CAP = 260;

my @the_jawn_grounding_weekdays = qw(Sunday Monday Tuesday Wednesday Thursday Friday Saturday);

# The pure composer: display-ready facts in, one line or '' out. Callers
# pre-format (format_name, the clock) so this stays a string join a test can
# pin byte for byte.
sub the_jawn_grounding_words_for {
	my ($facts) = @_;
	$facts = {} unless ref $facts eq 'HASH';
	my @clause;
	my $when = '';
	my $weekday = (defined $facts->{'weekday'} && !ref $facts->{'weekday'}) ? "$facts->{'weekday'}" : '';
	my $daypart = (defined $facts->{'daypart'} && !ref $facts->{'daypart'}) ? "$facts->{'daypart'}" : '';
	$when = join(' ', grep { length $_ } ($weekday, $daypart));
	push @clause, $when if length $when;
	my $place = (defined $facts->{'place'} && !ref $facts->{'place'}) ? "$facts->{'place'}" : '';
	push @clause, ($place eq 'away' ? 'away from home' : 'at home') if $place eq 'home' || $place eq 'away';
	my $top = (defined $facts->{'top_app'} && !ref $facts->{'top_app'}) ? "$facts->{'top_app'}" : '';
	push @clause, "mostly asked about $top this week" if length $top;
	my $next_title = (defined $facts->{'next_title'} && !ref $facts->{'next_title'}) ? "$facts->{'next_title'}" : '';
	my $next_when = (defined $facts->{'next_when'} && !ref $facts->{'next_when'}) ? "$facts->{'next_when'}" : '';
	if (length $next_title) {
		push @clause, 'next up ' . $next_title . (length $next_when ? " at $next_when" : '');
	}
	my $steps = $facts->{'steps'};
	if (defined $steps && !ref $steps && "$steps" =~ /^\d+(?:\.\d+)?$/) {
		my $n = $steps + 0;
		push @clause, ($n < 1000 ? 'mostly still today' : ($n < 5000 ? 'some walking today' : 'a lot of walking today'));
	}
	return '' unless @clause;
	my $line = 'House ground: ' . join('; ', @clause) . '.';
	$line = substr($line, 0, $THE_JAWN_GROUNDING_CAP) if length($line) > $THE_JAWN_GROUNDING_CAP;
	return $line;
}

# Read the facts. Principal only: place, next appointment and movement are
# the principal's own ground, and the relation line in the persona block
# already says who may be familiar with what. Anything unreadable is absent.
sub the_jawn_grounding_words {
	my ($relation) = @_;
	return '' unless defined $relation && !ref $relation && $relation eq 'principal';

	my %facts;
	my $now_ms = eval { &subs::rightNow() };
	return '' unless defined $now_ms && !ref $now_ms && "$now_ms" =~ /^\d+(?:\.\d+)?$/;
	my $now = $now_ms / 1000;

	# The clock: the same local read the mood words use.
	my $clock = eval { [localtime(int($now))] };
	if (ref $clock eq 'ARRAY') {
		my $wday = $clock->[6];
		$facts{'weekday'} = $the_jawn_grounding_weekdays[$wday]
			if defined $wday && $wday =~ /^\d$/ && $the_jawn_grounding_weekdays[$wday];
		my $hour = $clock->[2];
		if (defined $hour && "$hour" =~ /^\d+$/) {
			$facts{'daypart'} = $hour < 5 ? 'night' : $hour < 12 ? 'morning' : $hour < 18 ? 'afternoon' : 'evening';
		}
	}

	# The place: the clothesline's answer from the continent fixes, but only
	# while a fix is fresh — its own fallback is the newest fix ever held,
	# which would happily report last month's hotel as tonight's ground.
	my $fresh = eval {
		my ($row) = @{ &subs::db_raw(q{select cast(timestamp as integer) as ts from continent where latitude is not null and latitude != '' and longitude is not null and longitude != '' order by cast(timestamp as integer) desc limit 1}) || [] };
		(ref $row eq 'HASH' && defined $row->{'ts'} && "$row->{'ts'}" =~ /^\d+$/) ? $row->{'ts'} : undef;
	};
	if (defined $fresh && $fresh >= $now_ms - 48 * 3600 * 1000) {
		my $place = eval { &subs::clothesline_current_place($now_ms) };
		if (ref $place eq 'HASH' && defined $place->{'lat'} && defined $place->{'lon'}) {
			$facts{'place'} = $place->{'home'} ? 'home' : 'away';
		}
	}

	# The week in the ledger: the window app the Guide was opened for most.
	my $top_app = eval {
		my $turns = &subs::guide_turn_recent({ limit => 200 });
		return undef unless ref $turns eq 'ARRAY';
		my %count;
		for my $row ( @{$turns} ) {
			next unless ref $row eq 'HASH';
			my $app = $row->{'window_app'};
			next unless defined $app && !ref $app && $app =~ /^[a-z0-9_]{1,60}$/ && $app ne 'help';
			$count{$app}++;
		}
		my ($best) = sort { $count{$b} <=> $count{$a} || $a cmp $b } keys %count;
		(defined $best && $count{$best} >= 3) ? $best : undef;
	};
	if (defined $top_app) {
		my $shown = eval { &subs::format_name($top_app) };
		$facts{'top_app'} = (defined $shown && !ref $shown && length $shown) ? $shown : $top_app;
	}

	# The next appointment that is not private — the same reduction the
	# Health window trusts, minus the window: first upcoming row whose
	# private read is false, titled by its notes' first line.
	my $next = eval {
		my $rows = &subs::db_raw(
			q{select * from appointments where cast(timestamp as integer) >= ? and coalesce(type, '') <> 'measure' and coalesce(type, '') <> 'stop' order by cast(timestamp as integer) asc limit 6},
			$now_ms) || [];
		my $picked;
		for my $row ( @{$rows} ) {
			next unless ref $row eq 'HASH';
			next if eval { &subs::appointment_private_now($row) };
			my $status = $row->{'status'} // '';
			next if !ref $status && $status eq 'cancel';
			$picked = $row;
			last;
		}
		$picked;
	};
	if (ref $next eq 'HASH') {
		my $title = $next->{'notes'} // '';
		$title = '' if ref $title;
		$title =~ s/\s*\n.*\z//s;
		$title =~ s/^\s+|\s+$//g;
		$title = substr($title, 0, 60) if length($title) > 60;
		if (!length $title) {
			my $app = $next->{'app'} // '';
			if (!ref $app && $app =~ /^[a-z0-9_]{1,60}$/) {
				my $shown = eval { &subs::format_name($app) };
				$title = (defined $shown && !ref $shown && length $shown) ? $shown : $app;
			}
		}
		$facts{'next_title'} = $title if length $title;
		my $ts = $next->{'timestamp'};
		if (defined $ts && !ref $ts && "$ts" =~ /^\d+$/ && length $title) {
			my $when = eval { localtime(int($ts / 1000))->strftime('%l:%M%P') };
			if (defined $when && !ref $when && length $when) {
				$when =~ s/^\s+//;
				$facts{'next_when'} = $when;
			}
		}
	}

	# The watch's steps today, off the person's own measure rows (the
	# {steps, speed} entries the watch and phone write). The day boundary is
	# UTC — the same day the ledger rows are stamped in; a house-zone day is
	# a refinement, not a correctness issue for a one-word clause.
	my $steps = eval {
		my $self_app = &subs::voice_funnel_self_app();
		return undef unless defined $self_app && !ref $self_app && $self_app =~ /^[a-z0-9_]{1,60}$/;
		my $day_start = int($now_ms / 86400000) * 86400000;
		my $rows = &subs::db_raw(
			q{select measures from appointments where app = ? and type = 'measure' and cast(timestamp as integer) >= ? order by cast(timestamp as integer) asc limit 1000},
			$self_app, $day_start) || [];
		return undef unless @{$rows};
		my $total = 0;
		my $saw = 0;
		for my $row ( @{$rows} ) {
			next unless ref $row eq 'HASH';
			my $raw = $row->{'measures'};
			next unless defined $raw && !ref $raw && length $raw;
			my $list = eval { JSON::PP::decode_json($raw) };
			next unless ref $list eq 'ARRAY';
			for my $entry ( @{$list} ) {
				next unless ref $entry eq 'HASH';
				my $n = $entry->{'steps'};
				next unless defined $n && !ref $n && "$n" =~ /^-?\d+(?:\.\d+)?$/;
				$total += ($n + 0 > 0 ? $n + 0 : 0);
				$saw++;
			}
		}
		$saw ? $total : undef;
	};
	$facts{'steps'} = $steps if defined $steps;

	return the_jawn_grounding_words_for(\%facts);
}

1;
