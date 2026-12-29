#!/usr/bin/env perl
# clothesline_audit.pl - what the clothesline learned, over the last N days.
#
#   perl scripts/clothesline_audit.pl [--days N] [--json] [--replay] [--help]
#
# Prints one block per learned day: its steps, the rest that opened it, where it
# stands (open, closed, resting or inferred), its waves, and the head the rail
# would hang now. Then the learned profiles, the night window and the pill
# opens. --replay walks the same model over the steps of each day and reports
# how far the head ran ahead of the day's own clock, plus whether its first pill
# was the step the person actually pressed next.
#
# Strictly read-only: it reads appointments and the retained sockets, prints,
# and writes nothing to the database, a setting or a file. The day model itself
# is clothesline_rest_episodes / clothesline_day_segments, the same subs the
# rail calls; nothing here special-cases an app.
use strict;
use warnings;
use Encode qw(decode);
use FindBin;

# Audit text is arbitrary Unicode (em dashes, CJK, emoji). Give both output
# streams a UTF-8 layer; Mojo::JSON returns UTF-8 bytes, so decode its JSON
# to characters before printing through the layer.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my ($days, $json, $help, $replay, $replay_step, $show_hangs, $hangs_limit, $forecast_days) = (7, 0, 0, 0, 5, 0, 20, 0);
for (my $i = 0; $i < @ARGV; $i++) {
	$days = $ARGV[$i + 1] if $ARGV[$i] eq '--days' && defined $ARGV[$i + 1] && $ARGV[$i + 1] =~ /^[0-9]+$/;
	$json = 1 if $ARGV[$i] eq '--json';
	$replay = 1 if $ARGV[$i] eq '--replay';
	$replay_step = $ARGV[$i + 1] if $ARGV[$i] eq '--replay-step' && defined $ARGV[$i + 1] && $ARGV[$i + 1] =~ /^[1-9][0-9]*$/;
	if ($ARGV[$i] eq '--hangs') {
		$show_hangs = 1;
		$hangs_limit = 0 + $ARGV[$i + 1] if defined $ARGV[$i + 1] && $ARGV[$i + 1] =~ /^[1-9][0-9]*$/;
	}
	if ($ARGV[$i] eq '--forecast') {
		$forecast_days = 2;
		$forecast_days = 0 + $ARGV[$i + 1] if defined $ARGV[$i + 1] && $ARGV[$i + 1] =~ /^[1-7]$/;
	}
	$help = 1 if $ARGV[$i] eq '--help' || $ARGV[$i] eq '-h';
}
if ($help) {
	print <<'USAGE';
clothesline_audit.pl - the learned day, over the last N days (read-only)

  perl scripts/clothesline_audit.pl [--days N] [--json] [--hangs [N]] [--forecast [N]]

  --days N        how many calendar days back to report (default 7)
  --json          print the same report as a JSON structure
  --hangs [N]     print the newest N hung heads (default 20)
  --forecast [N]  emulate the next N days' heads, routine by routine (default 2)
  --replay        replay the head over each day's steps and report its lead
  --replay-step N replay every Nth step (default 5; a smaller number is slower)
  --help          this text

Reads the person's own steps (appointments of type usual/stop from a press or a
tag) the way the clothesline does, then prints each learned day, the profile
summary and the night window on the house clock. --replay rebuilds the head at
each sampled step and compares its wave with the wave the canonical day's own
offsets put the person in, then checks whether the first pill was the step they
pressed next within ten minutes. --forecast walks the next days routine by
routine, taking the routines before each hour as done, and prints the head the
rail would hang then; a day the person preprogrammed is their own list. Writes
nothing.
USAGE
	exit 0;
}
$days = 7 unless $days > 0;

require Mojo::JSON;
chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
require './perl/subroutines.pl';

my $now = &subs::rightNow();
my $zone = &subs::clock_zone_house();
my $unzone = &subs::clock_zone_adopt($zone);

# The database this run reads, named in the header. The script chdirs to its own
# tree, so a run from a worktree or a stale checkout reads THAT tree's database -
# and an empty one answers "no learned day" as confidently as the house would.
# Printing the path, and refusing to create one, is what keeps a hollow report
# from being read as a quiet week.
my $db_path = eval { &subs::database_path() } || '';
unless (length $db_path && -e $db_path) {
	print STDERR 'clothesline audit: no database at ' . ($db_path || '(unknown path)') . " - run this from the house's own tree\n";
	exit 2;
}

# The rows the rail itself learns from. clothesline_place_history is the read
# the line uses: at home the last two months, away every visit to that place, and
# always only the person's own press or tag (plus rows from before the source was
# kept). Going through it rather than a hand-rolled query is what makes the audit
# describe the line the person actually sees - and it keeps the model's history
# window the model's own, so --days narrows the report and never the learning.
my ($rows, $window_days, $session_days) = eval { &subs::clothesline_place_history($now) };
unless (defined $rows) {
	print STDERR "clothesline audit: the appointments could not be read\n";
	exit 2;
}
$rows = [] unless ref $rows eq 'ARRAY';
$window_days = 60 unless $window_days;
$session_days = 14 unless $session_days;

# Liveness is what tells a day that was seen from one only inferred. The same
# read clothesline_daily_hours makes; an empty result is a house whose sockets
# were never retained, which the day model treats as no sighting at all.
my $live_raw = eval { &subs::clothesline_device_liveness($now) };
my $live = (ref $live_raw eq 'HASH' && ref $live_raw->{'devices'} eq 'HASH' && %{ $live_raw->{'devices'} }) ? $live_raw : undef;
my $live_devices = $live ? scalar(keys %{ $live->{'devices'} }) : 0;

my %opt = (window_days => $window_days, session_days => $session_days);
my $model = &subs::clothesline_day_segments($rows, $live, $now, %opt);
my $scan = &subs::clothesline_routine_scan($rows, $now, live => $live, %opt);
my $self_test = eval { &subs::clothesline_self_test($days) } || { ok => 0, days => $days, error => 'self-test' };
# The live rail stops the head where the opens say its positions stop landing.
# The audit rebuilds the head itself, so it applies the same reach here; without
# it "head now" and the replay would describe a longer line than the rail hangs.
my $head_reach = (ref $self_test eq 'HASH' && $self_test->{'ok'} && $self_test->{'reach'})
	? $self_test->{'reach'} : 0;
my $apply_reach = sub {
	my ($list) = @_;
	my @out = ref $list eq 'ARRAY' ? @{$list} : ();
	$#out = $head_reach - 1 if $head_reach > 0 && $head_reach < @out;
	return \@out;
};
my $anticipation = &subs::clothesline_sequence_anticipate($scan, $now, limit => 8);
# The heavy model the clothesline utility banks; the audit builds it in memory
# so the replay measures the same 90-day model without writing the cache.
my $predictor_model = eval { &subs::clothesline_predictor_build(90) } || {};
# The same head the rail builds: the learned rhythms and every due habit and
# registered app as candidates, ranked by the next-step predictor.
my $head_order = sub {
	my ($sc, $at, $ant) = @_;
	my $base = ref $ant->{'list'} eq 'ARRAY' ? $ant->{'list'} : [];
	my $rhythms = &subs::clothesline_anticipatory_habits($base, $sc, rhythms_only => 1, skip_done => 1);
	my $pool = &subs::clothesline_anticipatory_habits($base, $sc, skip_done => 1);
	my %seen = map { $_->{'app'} => 1 } grep { ref $_ eq 'HASH' && defined $_->{'app'} } @{$pool};
	foreach my $app ( sort keys %{ $sc->{'apps'} || {} } ) {
		my $r = $sc->{'apps'}{$app};
		next unless ref $r eq 'HASH' && $r->{'due'};
		next unless defined $r->{'hour'} && $r->{'hour'} =~ /^\d+$/;
		next if $seen{$app}++;
		next if &subs::clothesline_app_off_line($app);
		push @{$pool}, { app => $app, wave => ($ant->{'current_wave'} || 0) };
	}
	my $ranked = &subs::clothesline_next_step_order($sc, $at, $pool, head => $rhythms, model => $predictor_model);
	my $top = @{$ranked} > 8 ? 8 : scalar @{$ranked};
	return $top ? [ @{$ranked}[0 .. $top - 1] ] : [];
};
my $head = $apply_reach->($head_order->($scan, $now, $anticipation));

# One block per day in the requested window. The segment's own day is the local
# day its wake opened, so a night that ends this morning belongs to today.
my $today = &subs::clothesline_day_index($now);
my $first_day = $today - $days + 1;
my @segments = grep {
	ref $_ eq 'HASH' && defined $_->{'day'} && $_->{'day'} >= $first_day && $_->{'day'} <= $today
} @{ $model->{'segments'} || [] };

my $hhmm = sub {
	my ($ms) = @_;
	return '--:--' unless defined $ms && $ms =~ /^\d/;
	return &subs::clock_zone_text($ms, $zone, '%H:%M');
};
my $date_text = sub {
	my ($ms) = @_;
	return '----------' unless defined $ms && $ms =~ /^\d/;
	return &subs::clock_zone_text($ms, $zone, '%Y-%m-%d %a');
};
my $hour_text = sub {
	my ($h) = @_;
	return '--:--' unless defined $h;
	$h -= 24 * int($h / 24);
	my $mins = int($h * 60 + 0.5) % (24 * 60);
	return sprintf('%02d:%02d', int($mins / 60), $mins % 60);
};
my $span_text = sub {
	my ($ms) = @_;
	return '--' unless defined $ms;
	my $mins = int($ms / 60000 + 0.5);
	return sprintf('%dh %02dm', int($mins / 60), $mins % 60);
};
my $gap_text = sub {
	my ($ms) = @_;
	return '--' unless defined $ms;
	return int($ms / 60000 + 0.5) . 'm';
};

my (@report, %day_out);
for my $i ( 0 .. $#segments ) {
	my $seg = $segments[$i];
	my $times = ref $seg->{'times'} eq 'ARRAY' ? $seg->{'times'} : [];
	my $newest = ($i == $#segments);
	my $opener = ref $seg->{'opened_by'} eq 'HASH' ? $seg->{'opened_by'} : undef;
	my $night = ref $seg->{'night'} eq 'HASH' ? $seg->{'night'} : undef;
	my $waves = ref $seg->{'waves'} eq 'ARRAY' ? $seg->{'waves'} : [];
	my $wave_count = @{$waves} ? $waves->[-1] + 1 : 0;
	my ($state, $closed_at);
	if ($seg->{'resting'}) { $state = 'resting'; $closed_at = $seg->{'closed_at'}; }
	elsif ($seg->{'inferred'}) { $state = 'inferred'; $closed_at = $seg->{'closed_at'}; }
	elsif (defined $seg->{'stop'}) { $state = 'closed'; }
	else { $state = 'open'; }
	if (!defined $closed_at && $night && defined $night->{'start'}) { $closed_at = $night->{'start'}; }

	my $block = {
		day_index => $seg->{'day'},
		date => $date_text->($seg->{'start'}),
		first_step => @{$times} ? &subs::clock_zone_text($times->[0], $zone, '%Y-%m-%d %H:%M') : undef,
		first_step_text => @{$times} ? $hhmm->($times->[0]) : '--:--',
		last_step => @{$times} ? &subs::clock_zone_text($times->[-1], $zone, '%Y-%m-%d %H:%M') : undef,
		last_step_text => @{$times} ? $hhmm->($times->[-1]) : '--:--',
		steps => scalar @{$times},
		rest => $opener ? {
			start_text => $hhmm->($opener->{'start'}),
			stop_text => $hhmm->($opener->{'stop'}),
			length_ms => $opener->{'length'},
			length_text => $span_text->($opener->{'length'}),
			mid_hour => $opener->{'mid_hour'},
			mid_text => $hour_text->($opener->{'mid_hour'}),
			profile_id => (ref $opener->{'profile'} eq 'HASH' ? $opener->{'profile'}{'id'} : undef),
		} : undef,
		state => $state,
		closed_at_text => defined $closed_at ? $hhmm->($closed_at) : undef,
		waves => {
			count => $wave_count,
			gap_ms => $seg->{'gap'},
			gap_text => $gap_text->($seg->{'gap'}),
		},
	};
	if ($newest) {
		$block->{'head'} = {
			list => [ map { { app => $_->{'app'}, wave => (defined $_->{'wave'} ? $_->{'wave'} : 0) } } @{$head} ],
			current_wave => $anticipation->{'current_wave'} || 0,
		};
	}
	push @report, $block;
}

my $selected = ref $model->{'profile'} eq 'HASH' ? $model->{'profile'} : undef;
my @profiles;
for my $p ( @{ $model->{'profiles'} || [] } ) {
	push @profiles, {
		id => $p->{'id'},
		count => $p->{'count'},
		start_hour => $p->{'start_hour'},
		start_text => $hour_text->($p->{'start_hour'}),
		stop_hour => $p->{'stop_hour'},
		stop_text => $hour_text->($p->{'stop_hour'}),
		opener => $p->{'start_app'},
		pause_ms => $p->{'pause'},
		selected => ($selected && defined $p->{'id'} && defined $selected->{'id'} && $p->{'id'} == $selected->{'id'}) ? 1 : 0,
	};
}
my $window = ref $model->{'window'} eq 'HASH' ? $model->{'window'} : undef;
my $night_out = $window ? {
	start_hour => $window->{'start_hour'},
	start_text => $hour_text->($window->{'start_hour'}),
	stop_hour => $window->{'stop_hour'},
	stop_text => $hour_text->($window->{'stop_hour'}),
	rests => $window->{'days'},
} : undef;

# ---- the pill opens, and the presses they became --------------------------
# One read of the telemetry the manager records when a rail pill is opened. An
# open followed by a press for the same app within the window is the
# shown-to-taken rate: a rank-1 open that is not taken says the head was wrong;
# a tail open that is taken says the head buried the step. A database without
# the table (an older house, a fresh fixture) reports none rather than an error.
my $open_window_ms = 10 * 60 * 1000;
my $open_since = $now - ($days * 86400 * 1000);
# The lead column arrived after the table; an older house still reports its
# opens, just without the by-lead cut.
my $has_lead = eval {
	&subs::db_query(q{select 1 from pragma_table_info('clothesline_opens') where name = 'lead'})->hashes->[0]
} ? 1 : 0;
my $open_raw = eval {
	&subs::db_query(q{select app, timestamp, rank, wave, in_head} . ($has_lead ? q{, lead} : q{})
		. q{ from clothesline_opens where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? order by cast(timestamp as integer)}, $open_since, $now)->hashes->to_array;
};
my $opens_known = defined $open_raw ? 1 : 0;
my $opens = ref $open_raw eq 'ARRAY' ? $open_raw : [];
my %presses;
foreach my $r ( @{$rows} ) {
	next unless ref $r eq 'HASH';
	my $src = lc($r->{'source'} // '');
	next unless $src eq 'press' || $src eq 'nfc';
	my $typ = lc($r->{'type'} // '');
	next unless $typ eq 'usual' || $typ eq 'stop';
	next unless defined $r->{'timestamp'} && $r->{'timestamp'} =~ /^\d+$/;
	push @{ $presses{$r->{'app'}} }, 0 + $r->{'timestamp'};
}
my $part_of_day = sub {
	my @t = localtime(int($_[0] / 1000));
	my $h = $t[2];
	return 'morning' if $h >= 5 && $h < 11;
	return 'midday' if $h >= 11 && $h < 14;
	return 'afternoon' if $h >= 14 && $h < 17;
	return 'evening' if $h >= 17 && $h < 22;
	return 'night';
};
my ($open_total, $open_taken) = (0, 0);
my (%rank_n, %rank_taken, %part_n, %part_taken, %app_n, %app_taken, %lead_n, %lead_taken);
foreach my $o ( @{$opens} ) {
	next unless ref $o eq 'HASH';
	my $app = $o->{'app'};
	my $t = $o->{'timestamp'};
	next unless defined $app && length $app && defined $t && $t =~ /^\d+$/;
	$open_total++;
	my $taken = 0;
	foreach my $pt ( @{ $presses{$app} || [] } ) {
		if ($pt > $t && $pt <= $t + $open_window_ms) { $taken = 1; last; }
	}
	$open_taken++ if $taken;
	my $rank = (defined $o->{'rank'} && $o->{'rank'} =~ /^\d+$/) ? 0 + $o->{'rank'} : undef;
	my $rk = !defined $rank ? 'tail' : $rank <= 5 ? 'rank' . $rank : 'rank6+';
	$rank_n{$rk}++; $rank_taken{$rk} += $taken;
	my $lead = (defined $o->{'lead'} && $o->{'lead'} =~ /^\d+$/) ? 0 + $o->{'lead'} : undef;
	my $lk = !defined $lead ? 'unknown' : $lead <= 0 ? '0' : $lead == 1 ? '1' : '2+';
	$lead_n{$lk}++; $lead_taken{$lk} += $taken;
	my $pk = $part_of_day->($t);
	$part_n{$pk}++; $part_taken{$pk} += $taken;
	$app_n{$app}++; $app_taken{$app} += $taken;
}
my $rate = sub { my ($n, $k) = @_; return $n ? int($k / $n * 100 + 0.5) : 0; };
my @open_rank = map { { key => $_, n => $rank_n{$_}, taken => $rank_taken{$_}, rate => $rate->($rank_n{$_}, $rank_taken{$_}) } }
	grep { $rank_n{$_} } qw(rank1 rank2 rank3 rank4 rank5 rank6+ tail);
my @open_part;
foreach my $pk ( qw(morning midday afternoon evening night) ) {
	next unless $part_n{$pk};
	push @open_part, { key => $pk, n => $part_n{$pk}, taken => $part_taken{$pk}, rate => $rate->($part_n{$pk}, $part_taken{$pk}) };
}
my @open_apps = map { { app => $_, n => $app_n{$_}, taken => $app_taken{$_}, rate => $rate->($app_n{$_}, $app_taken{$_}) } }
	sort { $app_n{$b} <=> $app_n{$a} || $a cmp $b } grep { $app_n{$_} } keys %app_n;
my @open_lead = map { { key => $_, n => $lead_n{$_}, taken => $lead_taken{$_}, rate => $rate->($lead_n{$_}, $lead_taken{$_}) } }
	grep { $lead_n{$_} } qw(0 1 2+ unknown);
my $opens_out = {
	known => $opens_known,
	window_ms => $open_window_ms,
	total => $open_total,
	taken => $open_taken,
	rate => $rate->($open_total, $open_taken),
	by_rank => \@open_rank,
	by_lead => \@open_lead,
	by_part => \@open_part,
	apps => [ @open_apps[0 .. (@open_apps > 12 ? 11 : $#open_apps)] ],
};

# ---- the heads that were actually hung -------------------------------------
# The opens table only knows what was clicked. The hangs table keeps the head
# that was on the rail, so this is the exposure side: every head pill shown, and
# whether it (or the head's first or first three) became a press within ten
# minutes. The first five positions also name the apps that were shown and not
# pressed, so an ignored slot can be traced to the app sitting in it. A missing
# table is an older house, reported as none.
my $hang_raw = eval {
	&subs::db_query(q{select timestamp, day_start, profile, pause, current_wave, wave_count, source, head from clothesline_hangs where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? order by cast(timestamp as integer)}, $open_since, $now)->hashes->to_array;
};
my $hangs_known = defined $hang_raw ? 1 : 0;
my $hangs = ref $hang_raw eq 'ARRAY' ? $hang_raw : [];
my ($hang_total, $hang_pills, $hang_pill_taken) = (0, 0, 0);
my ($hang_top1, $hang_top3, $hang_next, $hang_next_top1, $hang_next_top3) = (0, 0, 0, 0, 0);
my (%hang_source, @hang_history);
my (%hang_rank_n, %hang_rank_taken, %hang_rank_app);
foreach my $h ( @{$hangs} ) {
	next unless ref $h eq 'HASH';
	my $t = $h->{'timestamp'};
	next unless defined $t && $t =~ /^\d+$/;
	my $head = eval { Mojo::JSON::decode_json($h->{'head'} || '[]') } || [];
	next unless ref $head eq 'ARRAY' && @{$head};
	$hang_total++;
	$hang_source{ $h->{'source'} }++ if defined $h->{'source'} && length $h->{'source'};
	my @items = grep { ref $_ eq 'HASH' && defined $_->{'app'} && length $_->{'app'} } @{$head};
	next unless @items;
	push @hang_history, {
		timestamp => 0 + $t,
		at => &subs::clock_zone_text($t, $zone, '%Y-%m-%d %H:%M'),
		source => (defined $h->{'source'} && length $h->{'source'} ? $h->{'source'} : ''),
		current_wave => (defined $h->{'current_wave'} && $h->{'current_wave'} =~ /^\d+$/ ? 0 + $h->{'current_wave'} : undef),
		wave_count => (defined $h->{'wave_count'} && $h->{'wave_count'} =~ /^\d+$/ ? 0 + $h->{'wave_count'} : undef),
		apps => [ map { $_->{'app'} } @items ],
	};
	my ($top1, $top3) = (0, 0);
	for my $i ( 0 .. $#items ) {
		my $app = $items[$i]{'app'};
		$hang_pills++;
		my $taken = 0;
		foreach my $pt ( @{ $presses{$app} || [] } ) {
			if ($pt > $t && $pt <= $t + $open_window_ms) { $taken = 1; last; }
		}
		$hang_pill_taken++ if $taken;
		if ($i < 5) {
			my $rank = $i + 1;
			$hang_rank_n{$rank}++;
			$hang_rank_taken{$rank}++ if $taken;
			$hang_rank_app{$rank}{$app}{'shown'}++;
			$hang_rank_app{$rank}{$app}{'taken'}++ if $taken;
		}
		$top1 = 1 if $i == 0 && $taken;
		$top3 = 1 if $i < 3 && $taken;
	}
	$hang_top1 += $top1;
	$hang_top3 += $top3;
	# The action the person actually took next, compared with the head they saw.
	my ($next_app, $next_at);
	foreach my $app ( keys %presses ) {
		foreach my $pt ( @{ $presses{$app} } ) {
			next unless $pt > $t && $pt <= $t + $open_window_ms;
			if (!defined $next_at || $pt < $next_at) { $next_at = $pt; $next_app = $app; }
		}
	}
	next unless defined $next_app;
	$hang_next++;
	$hang_next_top1++ if $next_app eq $items[0]{'app'};
	$hang_next_top3++ if grep { $_->{'app'} eq $next_app } @items[0 .. ($#items > 2 ? 2 : $#items)];
}
my @hang_positions = map {
	my $rank = $_;
	my @apps = map {
		my $app = $_;
		{
			app => $app,
			shown => $hang_rank_app{$rank}{$app}{'shown'} || 0,
			taken => $hang_rank_app{$rank}{$app}{'taken'} || 0,
			rate => $rate->($hang_rank_app{$rank}{$app}{'shown'} || 0, $hang_rank_app{$rank}{$app}{'taken'} || 0),
		}
	} keys %{ $hang_rank_app{$rank} || {} };
	@apps = sort {
		($b->{'shown'} - $b->{'taken'}) <=> ($a->{'shown'} - $a->{'taken'})
			|| $b->{'shown'} <=> $a->{'shown'}
			|| $a->{'app'} cmp $b->{'app'}
	} @apps;
	my @top = @apps > 8 ? @apps[0 .. 7] : @apps;
	{
		rank => $rank,
		shown => $hang_rank_n{$rank},
		taken => $hang_rank_taken{$rank},
		rate => $rate->($hang_rank_n{$rank}, $hang_rank_taken{$rank}),
		apps => \@top,
	}
} grep { $hang_rank_n{$_} } 1 .. 5;
my @hang_sources = map { { source => $_, n => $hang_source{$_} } } sort keys %hang_source;
my @history_out = reverse @hang_history;
@history_out = @history_out[0 .. $hangs_limit - 1] if $hangs_limit > 0 && @history_out > $hangs_limit;
my $hangs_out = {
	known => $hangs_known,
	total => $hang_total,
	pills => $hang_pills,
	pill_taken => $hang_pill_taken,
	pill_rate => $rate->($hang_pills, $hang_pill_taken),
	positions => \@hang_positions,
	top1 => $hang_top1,
	top1_rate => $rate->($hang_total, $hang_top1),
	top3 => $hang_top3,
	top3_rate => $rate->($hang_total, $hang_top3),
	next => $hang_next,
	next_top1 => $hang_next_top1,
	next_top1_rate => $rate->($hang_next, $hang_next_top1),
	next_top3 => $hang_next_top3,
	next_top3_rate => $rate->($hang_next, $hang_next_top3),
	sources => \@hang_sources,
	history => ($show_hangs ? \@history_out : undef),
};

# ---- the head replayed over each day's steps -------------------------------
# The audit's own measurement of the line: at each sampled step rebuild the head
# from the rows that had happened by then, and compare the wave it claims with
# the wave the canonical day's clock puts the person in. A positive lead is the
# head running ahead of the day; an empty head is the line with nothing to say.
# The next completed step within ten minutes is the step the head was meant to
# lead to, so a first-pill hit is a shown-and-taken the opens table cannot see.
my $replay_out;
if ($replay) {
	my $stride = ($replay_step && $replay_step > 0) ? $replay_step : 5;
	my $anti = eval { &subs::clothesline_anticipatory_settings() } || {};
	my $next_wave = (defined $anti->{'next_wave'} && !$anti->{'next_wave'}) ? 0 : 1;
	my (@rdays, %bucket);
	my ($samples, $empty, $lead_sum, $lead_n, $max_lead) = (0, 0, 0, 0, 0);
	my ($next_n, $top1, $top3) = (0, 0, 0);
	my ($occ_top1, $occ_top3) = (0, 0);
	foreach my $seg ( @segments ) {
		my $times = ref $seg->{'times'} eq 'ARRAY' ? $seg->{'times'} : [];
		my $seq = ref $seg->{'seq'} eq 'ARRAY' ? $seg->{'seq'} : [];
		next unless @{$times} && @{$seq};
		my ($ds, $de, $dl, $dln, $dm) = (0, 0, 0, 0, 0);
		my ($dn, $d1, $d3) = (0, 0, 0);
		for (my $i = 0; $i < @{$times}; $i += $stride) {
			my $t = $times->[$i];
			next unless defined $t && $t =~ /^\d+$/;
			my @past = grep { ref $_ eq 'HASH' && defined $_->{'timestamp'} && $_->{'timestamp'} =~ /^\d+$/ && $_->{'timestamp'} <= $t } @{$rows};
			my $scan = &subs::clothesline_routine_scan(\@past, $t, live => $live, %opt);
			my $ant = &subs::clothesline_sequence_anticipate($scan, $t, limit => 8, next_wave => $next_wave);
			$ant->{'list'} = $head_order->($scan, $t, $ant);
			my $wake_hour;
			if (ref $scan->{'apps'} eq 'HASH' && defined $scan->{'start_app'}) {
				my $wake_row = $scan->{'apps'}{ $scan->{'start_app'} };
				$wake_hour = 0 + $wake_row->{'hour'}
					if ref $wake_row eq 'HASH' && defined $wake_row->{'hour'} && $wake_row->{'hour'} =~ /^\d+$/;
			}
			my $canon = &subs::clothesline_sequence_canonical($scan->{'sessions'}, $scan->{'start_app'}, undef,
				(defined $wake_hour ? (wake_hour => $wake_hour) : ()));
			my $day_start = (ref $scan->{'day'} eq 'HASH' && defined $scan->{'day'}{'start'}) ? $scan->{'day'}{'start'}
				: (ref $scan->{'current'} eq 'HASH' && defined $scan->{'current'}{'start'}) ? $scan->{'current'}{'start'} : undef;
			my $elapsed = defined $day_start ? $t - $day_start : undef;
			my $clock_wave = 0;
			if (defined $elapsed && ref $canon->{'times'} eq 'ARRAY' && defined $canon->{'times'}[0]) {
				my $b0 = 0 + $canon->{'times'}[0];
				for my $j ( 0 .. $#{$canon->{'seq'}} ) {
					next unless defined $canon->{'times'}[$j] && defined $canon->{'waves'}[$j];
					my $off = (0 + $canon->{'times'}[$j]) - $b0;
					$clock_wave = $canon->{'waves'}[$j] if $off <= $elapsed;
				}
			}
			my @head = @{ $apply_reach->($ant->{'list'}) };
			my $cw = defined $ant->{'current_wave'} ? $ant->{'current_wave'} : 0;
			my $lead = $cw - $clock_wave;
			$samples++; $ds++;
			$empty++ if !@head; $de++ if !@head;
			$lead_sum += $lead; $lead_n++; $dl += $lead; $dln++;
			$max_lead = $lead if $lead > $max_lead; $dm = $lead if $lead > $dm;
			my $bk = $lead < 0 ? 'behind' : $lead == 0 ? 'zero' : $lead == 1 ? 'one' : 'two_plus';
			$bucket{$bk}++;
			my $next_app = $i < $#{$seq} ? $seq->[$i + 1] : undef;
			my $next_t = $i < $#{$times} ? $times->[$i + 1] : undef;
			if (defined $next_app && defined $next_t && $next_t > $t && ($next_t - $t) <= $open_window_ms) {
				$next_n++; $dn++;
				my $first = (@head && ref $head[0] eq 'HASH' && defined $head[0]{'app'}) ? $head[0]{'app'} : undef;
				if (defined $first && $first eq $next_app) { $top1++; $d1++; }
				my @top = map { $_->{'app'} } grep { ref $_ eq 'HASH' && defined $_->{'app'} }
					@head[0 .. (@head > 3 ? 2 : $#head)];
				if (grep { $_ eq $next_app } @top) { $top3++; $d3++; }
				# The occurrence model on the same as-of scan: the rebuild's own
				# next-step score, beside the head the rail hangs today.
				my $occ = eval { &subs::clothesline_occurrence_head($scan, $t, limit => 8) } || {};
				my @occ_apps = map { $_->{'app'} } grep { ref $_ eq 'HASH' && defined $_->{'app'} } @{ $occ->{'list'} || [] };
				if (@occ_apps && $occ_apps[0] eq $next_app) { $occ_top1++; }
				if (@occ_apps && grep { $_ eq $next_app } @occ_apps[0 .. (@occ_apps > 3 ? 2 : $#occ_apps)]) { $occ_top3++; }
			}
		}
		next unless $ds;
		push @rdays, {
			date => $date_text->($seg->{'start'}),
			day_index => $seg->{'day'},
			samples => $ds,
			empty => $de,
			mean_lead => $dln ? int($dl / $dln * 10 + 0.5) / 10 : 0,
			max_lead => $dm,
			next => $dn,
			top1 => $d1,
			top1_rate => $rate->($dn, $d1),
			top3 => $d3,
			top3_rate => $rate->($dn, $d3),
		};
	}
	$replay_out = {
		step => $stride,
		samples => $samples,
		empty => $empty,
		mean_lead => $lead_n ? int($lead_sum / $lead_n * 10 + 0.5) / 10 : 0,
		max_lead => $max_lead,
		behind => $bucket{'behind'} || 0,
		zero => $bucket{'zero'} || 0,
		one => $bucket{'one'} || 0,
		two_plus => $bucket{'two_plus'} || 0,
		next => $next_n,
		top1 => $top1,
		top1_rate => $rate->($next_n, $top1),
		top3 => $top3,
		top3_rate => $rate->($next_n, $top3),
		occ_top1 => $occ_top1,
		occ_top1_rate => $rate->($next_n, $occ_top1),
		occ_top3 => $occ_top3,
		occ_top3_rate => $rate->($next_n, $occ_top3),
		days => \@rdays,
	};
}

my $out = {
	generated_at_text => &subs::clock_zone_text($now, $zone, '%Y-%m-%d %H:%M'),
	database => $db_path,
	days_requested => $days,
	zone => $zone,
	liveness => { used => $live ? 1 : 0, devices => $live_devices, up => ($live ? ($live->{'up'} ? 1 : 0) : 0) },
	days => \@report,
	profiles => \@profiles,
	selected_profile => ($selected ? $selected->{'id'} : undef),
	night_window => $night_out,
	source => $model->{'source'},
	opens => $opens_out,
	hangs => $hangs_out,
	self_test => $self_test,
};
$out->{'replay'} = $replay_out if $replay_out;

if ($json) {
	print decode('UTF-8', Mojo::JSON::encode_json($out)), "\n";
	$unzone->() if $unzone;
	exit 0;
}

printf "clothesline audit - last %d day(s), house clock %s, generated %s\n",
	$days, $zone, $out->{'generated_at_text'};
printf "database: %s\n", $db_path;
if ($live) {
	printf "liveness: %d device(s), house %s; a night the house was out for is inferred\n",
		$live_devices, ($live->{'up'} ? 'up' : 'down');
}
else {
	print "liveness: none (no retained sockets) - the rests decide alone\n";
}
print "\n";

if (!@report) {
	print "no learned day in this window: too few runs to place a rest.\n";
}
else {
	print "== DAYS\n";
	foreach my $d ( @report ) {
		printf "%s  %s-%s  %d step(s)\n", $d->{'date'}, $d->{'first_step_text'}, $d->{'last_step_text'}, $d->{'steps'};
		if ($d->{'rest'}) {
			printf "  opened by rest %s->%s (%s, mid %s, profile %s)\n",
				$d->{'rest'}{'start_text'}, $d->{'rest'}{'stop_text'}, $d->{'rest'}{'length_text'},
				$d->{'rest'}{'mid_text'}, (defined $d->{'rest'}{'profile_id'} ? $d->{'rest'}{'profile_id'} : '-');
		}
		else {
			print "  opened by nothing in the window (its rest is before it)\n";
		}
		my $when = defined $d->{'closed_at_text'} ? 'at ' . $d->{'closed_at_text'} : '';
		printf "  %s%s\n", $d->{'state'}, (length $when ? " $when" : '');
		printf "  waves %d, gap %s\n", $d->{'waves'}{'count'}, $d->{'waves'}{'gap_text'};
		if ($d->{'head'}) {
			my @pills = map { $_->{'app'} } @{ $d->{'head'}{'list'} };
			my $shown = join(' -> ', @pills[0 .. (@pills > 5 ? 4 : $#pills)]);
			$shown = '(none)' unless length $shown;
			printf "  head now: %s  (wave %d)\n", $shown, $d->{'head'}{'current_wave'};
		}
		print "\n";
	}
}

print "== FORECAST\n" if $forecast_days;
if ($forecast_days) {
	my $fc = eval { &subs::clothesline_anticipatory_forecast($now, days => $forecast_days, model => $predictor_model) } || [];
	if (!@{$fc}) {
		print "no day to emulate: too few runs to place a rest.\n";
	}
	foreach my $day ( @{$fc} ) {
		printf "%s  %s%s\n", $day->{'key'}, $day->{'label'}, ($day->{'curated'} ? ' (preprogrammed' . (length($day->{'source'}) ? ', ' . $day->{'source'} : '') . ')' : ' (learned)');
		foreach my $r ( @{ $day->{'routines'} || [] } ) {
			my @pills = @{ $r->{'head'} || [] };
			printf "  %s %-9s -> %s\n", $r->{'at_text'}, (defined $r->{'label'} ? $r->{'label'} : ''), (@pills ? join(', ', @pills) : '(empty)');
		}
		print "\n";
	}
}

print "== PROFILES\n";
if (!@profiles) {
	print "no profile learned yet (one rest is not a shape)\n";
}
else {
	printf "%d profile(s) from the rests in this window\n", scalar @profiles;
	foreach my $p ( @profiles ) {
		printf "  profile %s%s  %d rest(s)  %s->%s  opener %s\n",
			(defined $p->{'id'} ? $p->{'id'} : '-'), ($p->{'selected'} ? ' *' : '  '),
			$p->{'count'}, $p->{'start_text'}, $p->{'stop_text'},
			(defined $p->{'opener'} && length $p->{'opener'} ? $p->{'opener'} : '-');
	}
	print "  * = the profile the most recent rest selected\n";
}
if ($night_out) {
	printf "night window %s->%s over %d rest(s)\n", $night_out->{'start_text'}, $night_out->{'stop_text'}, $night_out->{'rests'};
}
else {
	print "night window: not learned yet\n";
}
print "\n== SELF-TEST\n";
if (!$self_test->{'ok'}) {
	print "no opens table or not enough history to judge the head yet\n";
}
else {
	my %word = (
		on_target => 'on target (90% or more)',
		below_target => 'helping, but below the 90% target',
		not_helpful => 'not helping (below 80%)',
		tail_more => 'not helping: the alphabetical rest is opened more',
		too_little => 'too little to judge',
	);
	my $acc = defined $self_test->{'accuracy'} ? $self_test->{'accuracy'} . '%' : '--';
	printf "accuracy %s (head %d/%d taken), target %d%%, %s\n",
		$acc, $self_test->{'head'}{'taken'}, $self_test->{'head'}{'opens'},
		$self_test->{'target'}, $word{ $self_test->{'verdict'} } || $self_test->{'verdict'};
	printf "tail %d%% (%d/%d taken), head share %s%% over %d day(s)\n",
		(defined $self_test->{'tail'}{'rate'} ? $self_test->{'tail'}{'rate'} : 0),
		$self_test->{'tail'}{'taken'}, $self_test->{'tail'}{'opens'},
		(defined $self_test->{'head_share'} ? $self_test->{'head_share'} : 0), $self_test->{'days'};
	if ($self_test->{'reach'}) {
		printf "head stops after position %d (the rest fall back to the alphabetical rest)\n", $self_test->{'reach'};
	}
}

print "\n== OPENS\n";
if (!$opens_out->{'known'}) {
	print "no opens table in this database - nothing recorded yet\n";
}
elsif (!$opens_out->{'total'}) {
	print "no pill opens in this window\n";
}
else {
	printf "%d open(s), %d became a press within %d min (%d%%)\n",
		$opens_out->{'total'}, $opens_out->{'taken'}, int($opens_out->{'window_ms'} / 60000), $opens_out->{'rate'};
	foreach my $r ( @{ $opens_out->{'by_rank'} } ) {
		printf "  %-8s %4d open(s)  %3d%% taken\n", $r->{'key'}, $r->{'n'}, $r->{'rate'};
	}
	if ($has_lead && @{ $opens_out->{'by_lead'} || [] }) {
		foreach my $l ( @{ $opens_out->{'by_lead'} } ) {
			printf "  lead %-6s %4d open(s)  %3d%% taken\n", $l->{'key'}, $l->{'n'}, $l->{'rate'};
		}
	}
	foreach my $p ( @{ $opens_out->{'by_part'} } ) {
		printf "  %-9s %4d open(s)  %3d%% taken\n", $p->{'key'}, $p->{'n'}, $p->{'rate'};
	}
	my @top = @{ $opens_out->{'apps'} };
	if (@top) {
		print "  top apps: " . join(', ', map { $_->{'app'} . ' ' . $_->{'taken'} . '/' . $_->{'n'} } @top) . "\n";
	}
}

print "\n== HANGS\n";
if (!$hangs_out->{'known'}) {
print "no head history in this database - nothing recorded yet\n";
}
elsif (!$hangs_out->{'total'}) {
print "no heads hung in this window\n";
}
else {
printf "%d head(s) hung, %d pill(s) shown\n", $hangs_out->{'total'}, $hangs_out->{'pills'};
printf "  head pills pressed within %d min: %d%% (%d/%d)\n",
	int($opens_out->{'window_ms'} / 60000), $hangs_out->{'pill_rate'}, $hangs_out->{'pill_taken'}, $hangs_out->{'pills'};
foreach my $p ( @{ $hangs_out->{'positions'} || [] } ) {
	printf "  position %d: %d shown, %d pressed (%d%%)\n", $p->{'rank'}, $p->{'shown'}, $p->{'taken'}, $p->{'rate'};
	my @missed = grep { $_->{'shown'} > $_->{'taken'} } @{ $p->{'apps'} || [] };
	if (@missed) {
		my @say = map { $_->{'app'} . ' ' . $_->{'taken'} . '/' . $_->{'shown'} } @missed;
		@say = @say[0 .. 5] if @say > 6;
		print '    missed: ' . join(', ', @say) . "\n";
	}
}
printf "  first pill was the next press: %d%% (%d/%d)\n",
	$hangs_out->{'top1_rate'}, $hangs_out->{'top1'}, $hangs_out->{'total'};
printf "  any of the first three was: %d%% (%d/%d)\n",
	$hangs_out->{'top3_rate'}, $hangs_out->{'top3'}, $hangs_out->{'total'};
if ($hangs_out->{'next'}) {
	printf "  next action came from the head: top-1 %d%%, top-3 %d%% (%d sample(s))\n",
		$hangs_out->{'next_top1_rate'}, $hangs_out->{'next_top3_rate'}, $hangs_out->{'next'};
}
	my @src = @{ $hangs_out->{'sources'} || [] };
	if (@src) {
		print "  sources: " . join(', ', map { $_->{'source'} . ' ' . $_->{'n'} } @src) . "\n";
	}
}

if ($show_hangs && $hangs_out->{'known'}) {
	print "\n== HEAD HISTORY (newest first)\n";
	if (!@history_out) {
		print "no heads hung in this window\n";
	}
	else {
		foreach my $h ( @history_out ) {
			my @apps = @{ $h->{'apps'} || [] };
			my $more = '';
			if (@apps > 12) {
				$more = ' ... (+' . (scalar(@apps) - 12) . ')';
				@apps = @apps[0 .. 11];
			}
			printf "%s  %-7s wave %-2s  %s%s\n", $h->{'at'},
				($h->{'source'} || '-'), (defined $h->{'current_wave'} ? $h->{'current_wave'} : '-'),
				join(' -> ', @apps), $more;
		}
	}
}

if ($replay_out) {
print "\n== REPLAY\n";
my $r = $replay_out;
if (!$r->{'samples'}) {
	print "no steps to replay in this window\n";
}
else {
	printf "%d sample(s), %d empty head(s), mean lead %+s wave(s), max %s\n",
		$r->{'samples'}, $r->{'empty'}, $r->{'mean_lead'}, $r->{'max_lead'};
	my $pct = sub { my $n = shift; return $r->{'samples'} ? int($n / $r->{'samples'} * 100 + 0.5) : 0; };
	printf "  lead: behind %d%%, 0 %d%%, 1 %d%%, 2+ %d%%\n",
		$pct->($r->{'behind'}), $pct->($r->{'zero'}), $pct->($r->{'one'}), $pct->($r->{'two_plus'});
	if ($r->{'next'}) {
		printf "  next step: top-1 %d%% (%d/%d), top-3 %d%%\n",
			$r->{'top1_rate'}, $r->{'top1'}, $r->{'next'}, $r->{'top3_rate'};
		printf "  occurrence next step: top-1 %d%% (%d/%d), top-3 %d%%\n",
			$r->{'occ_top1_rate'}, $r->{'occ_top1'}, $r->{'next'}, $r->{'occ_top3_rate'};
	}
	foreach my $d ( @{ $r->{'days'} || [] } ) {
		printf "  %s  %d sample(s)  empty %d  mean lead %+s  max %s  next %d  top1 %d%%  top3 %d%%\n",
			$d->{'date'}, $d->{'samples'}, $d->{'empty'}, $d->{'mean_lead'}, $d->{'max_lead'},
			$d->{'next'}, $d->{'top1_rate'}, $d->{'top3_rate'};
	}
}
}

print "\ndone - nothing written.\n";

$unzone->() if $unzone;
exit 0;
