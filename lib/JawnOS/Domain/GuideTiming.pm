package subs;

# GuideTiming: one wall-clock breakdown for one Guide request.
#
# The Guide answers from several front doors - the Help window's typed box,
# its Converse microphone, the Jawn companion bubble, and /manager/help/ask -
# and a spoken turn is two requests (a whisper transcription, then the acting
# turn). Until now the only speed figure was guide_turn.latency_ms, which says
# how long the whole turn took and nothing about where the time went. This
# module times named stages with a monotonic clock, so a slow turn reads as
# "5.2s in whisper.server, 0.4s in ffmpeg" rather than "5s".
#
# The shape:
#
#   guide_timing_start($source, %opts)  -> handle
#   guide_timing_label($h, %opts)       -> set source/conversation/model later
#   guide_timing_mark($h, $name, %meta) -> one stage since the previous mark
#   guide_timing_span($h, $name, $start) -> one externally measured block
#   guide_timing_merge($h, $child, prefix => 'model.') -> pull a forked child's
#                                          stages back into the parent's trace
#   guide_timing_finish($h)             -> plain hash (total_ms + stages)
#   guide_timing_record($h)             -> one guide_timing row, machine-local
#
# A mark measures from the previous mark, so the marks read in order as the
# request's own story. A span is used around a block measured separately (the
# wait for a forked model call, a whisper sub-step) and does not move the
# previous-mark cursor. The report reads stage names, never their order, so a
# nested `whisper.total` and its `whisper.server` child are both visible.
#
# The handle is a plain hash of scalars and arrays: Mojo::IOLoop::Subprocess
# can hand it back from a forked child unchanged.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.

use strict;
use warnings;
use utf8;

use Time::HiRes ();
use Mojo::JSON qw(encode_json decode_json);

# The handle a forked child is timing under. whisper_transcribe and the
# transcription sub-steps read this directly, so a caller outside the Guide
# (the watch, a screened call) leaves it undef and pays nothing but one test.
our $GUIDE_TIMING_CURRENT;

# Monotonic where the platform has it: a wall clock can jump under NTP and turn
# a five-second model call into a negative stage. Falls back to Time::HiRes::time.
sub _guide_timing_now {
	my $now = eval { Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) };
	return defined $now ? $now : Time::HiRes::time();
}

# A stage name is a short dotted token, so the report can group it without a
# second vocabulary and a typo is visible in the printed table.
sub _guide_timing_stage_name {
	my ($name) = @_;
	$name = defined $name && length $name ? "$name" : 'stage';
	$name =~ s/[^A-Za-z0-9_.-]+/_/g;
	$name = substr($name, 0, 60);
	return length $name ? $name : 'stage';
}

# A handle's first moment and the cursor the next mark measures from.
sub guide_timing_start {
	my ($source, %opts) = @_;
	my $now = &_guide_timing_now();
	my %h = (
		source       => &guide_timing_source_normalize($source),
		route        => $opts{'route'},
		conversation => $opts{'conversation'},
		device       => $opts{'device'},
		model        => $opts{'model'},
		turn         => $opts{'turn'},
		topic        => $opts{'topic'},
		started      => &subs::rightNow(),
		t0           => $now,
		last         => $now,
		stages       => [],
		finished     => undef,
	);
	return \%h;
}

# One spelling for a source. text, companion, converse, ask, keyboard and
# associate are the ones the routes send; anything else still records.
sub guide_timing_source_normalize {
	my ($source) = @_;
	$source = defined $source ? lc "$source" : '';
	$source =~ s/[^a-z0-9_]+/_/g;
	$source =~ s/^_+|_+$//g;
	$source = 'unknown' unless length $source;
	return substr($source, 0, 25);
}

# Fill in what was not known at the first line of the route: the source once the
# conversation has been resolved, the model once the parameter has been read.
sub guide_timing_label {
	my ($h, %opts) = @_;
	return $h unless ref $h eq 'HASH';
	$h->{'source'} = &guide_timing_source_normalize($opts{'source'})
		if defined $opts{'source'};
	for my $key (qw(route conversation device model turn topic)) {
		next unless exists $opts{$key};
		my $value = $opts{$key};
		next if ref $value;
		$h->{$key} = $value;
	}
	return $h;
}

# The public clock, for a caller that measures a block itself. Returns seconds
# from an arbitrary monotonic origin; only differences mean anything.
sub guide_timing_clock {
	return &_guide_timing_now();
}

# One stage measured from the previous mark to now. %meta is copied when it is a
# plain scalar (a model name, an engine, a candidate count).
sub guide_timing_mark {
	my ($h, $name, %meta) = @_;
	return $h unless ref $h eq 'HASH';
	my $now = &_guide_timing_now();
	my $last = defined $h->{'last'} ? $h->{'last'} : $h->{'t0'};
	my $ms = int(($now - $last) * 1000 + 0.5);
	my $at = int(($now - $h->{'t0'}) * 1000 + 0.5);
	$h->{'last'} = $now;
	my %stage = (
		name => &_guide_timing_stage_name($name),
		ms   => $ms < 0 ? 0 : $ms,
		at   => $at < 0 ? 0 : $at,
	);
	foreach my $key (sort keys %meta) {
		my $value = $meta{$key};
		next if $key eq 'name' || ref $value || !defined $value;
		$stage{$key} = "$value";
	}
	push @{ $h->{'stages'} }, \%stage;
	return $h;
}

# A block measured between two guide_timing_clock() readings. The cursor is
# left alone, so a span can sit beside the ordered marks without consuming the
# next mark's interval.
sub guide_timing_span {
	my ($h, $name, $start, %meta) = @_;
	return $h unless ref $h eq 'HASH';
	return $h unless defined $start;
	my $now = &_guide_timing_now();
	my $ms = int(($now - $start) * 1000 + 0.5);
	my $at = int(($now - $h->{'t0'}) * 1000 + 0.5);
	my %stage = (
		name => &_guide_timing_stage_name($name),
		ms   => $ms < 0 ? 0 : $ms,
		at   => $at < 0 ? 0 : $at,
		span => 1,
	);
	foreach my $key (sort keys %meta) {
		my $value = $meta{$key};
		next if $key eq 'name' || ref $value || !defined $value;
		$stage{$key} = "$value";
	}
	push @{ $h->{'stages'} }, \%stage;
	return $h;
}

# Add a stage whose milliseconds were measured elsewhere (a caller's own
# timestamp arithmetic, a test fixture).
sub guide_timing_add {
	my ($h, $name, $ms, %meta) = @_;
	return $h unless ref $h eq 'HASH';
	$ms = int($ms + 0.5) if defined $ms && $ms =~ /^-?\d+(?:\.\d+)?$/;
	$ms = 0 unless defined $ms && $ms =~ /^\d+$/;
	my %stage = (name => &_guide_timing_stage_name($name), ms => $ms);
	foreach my $key (sort keys %meta) {
		my $value = $meta{$key};
		next if $key eq 'name' || ref $value || !defined $value;
		$stage{$key} = "$value";
	}
	push @{ $h->{'stages'} }, \%stage;
	return $h;
}

# How long a handle has been open, in milliseconds.
sub guide_timing_elapsed_ms {
	my ($h) = @_;
	return 0 unless ref $h eq 'HASH' && defined $h->{'t0'};
	my $ms = int((&_guide_timing_now() - $h->{'t0'}) * 1000 + 0.5);
	return $ms < 0 ? 0 : $ms;
}

# The child's own total, whether it is a live handle or the plain snapshot a
# render callback carried back across the fork.
sub guide_timing_total_ms {
	my ($h) = @_;
	return 0 unless ref $h eq 'HASH';
	my $done = $h->{'total_ms'};
	return $done if defined $done && "$done" =~ /^\d+$/;
	if (ref $h->{'finished'} eq 'HASH') {
		$done = $h->{'finished'}{'total_ms'};
		return $done if defined $done && "$done" =~ /^\d+$/;
	}
	return &guide_timing_elapsed_ms($h);
}

# Pull a forked child's trace into the parent. The child's stages keep their own
# offsets and are prefixed, so `call` under `model.` reads as `model.call`. The
# parent's next mark starts after the merge: the wait for the child must not be
# charged to whatever the parent does next.
sub guide_timing_merge {
	my ($h, $child, %opts) = @_;
	return $h unless ref $h eq 'HASH';
	return $h unless ref $child eq 'HASH';
	my $prefix = defined $opts{'prefix'} ? $opts{'prefix'} : '';
	my $total = &guide_timing_total_ms($child);
	push @{ $h->{'stages'} }, {
		name => &_guide_timing_stage_name($prefix . 'total'),
		ms   => $total,
		at   => &guide_timing_elapsed_ms($h),
		merged => 1,
	};
	foreach my $stage ( @{ $child->{'stages'} || [] } ) {
		next unless ref $stage eq 'HASH';
		my %copy = %{$stage};
		$copy{'name'} = &_guide_timing_stage_name($prefix . ($stage->{'name'} // 'stage'));
		$copy{'merged'} = 1;
		push @{ $h->{'stages'} }, \%copy;
	}
	$h->{'last'} = &_guide_timing_now();
	return $h;
}

# A plain hash a render callback can carry back across the fork, and a test can
# compare. Called once; later calls return the first result, so the finish hook
# and a caller cannot disagree about the total.
sub guide_timing_finish {
	my ($h) = @_;
	return {} unless ref $h eq 'HASH';
	return $h->{'finished'} if ref $h->{'finished'} eq 'HASH';
	my %out = (
		source       => $h->{'source'} // 'unknown',
		route        => $h->{'route'},
		conversation => $h->{'conversation'},
		device       => $h->{'device'},
		model        => $h->{'model'},
		turn         => $h->{'turn'},
		topic        => $h->{'topic'},
		started      => $h->{'started'},
		total_ms     => &guide_timing_elapsed_ms($h),
		stages       => [ map { { %{$_} } } @{ $h->{'stages'} || [] } ],
	);
	foreach my $key (qw(route conversation device model turn topic)) {
		delete $out{$key} unless defined $out{$key};
	}
	$h->{'finished'} = \%out;
	return \%out;
}

# One row in guide_timing. The table is machine-local (gb's forbidden list):
# a timing belongs to the box that ran it, and the rows must not ride the peer
# sync or a backup. A tree whose migration has not created the table yet is
# silent rather than noisy: the probe is read-only and the insert is guarded.
sub guide_timing_record {
	my ($h, %opts) = @_;
	return 0 unless ref $h eq 'HASH';
	my $snap = &guide_timing_finish($h);
	return 0 unless ref $snap eq 'HASH';
	my $has = eval { &subs::db_query('select 1 from guide_timing limit 1'); 1 };
	return 0 unless $has;
	my %row = (
		timestamp    => (defined $snap->{'started'} && length $snap->{'started'})
			? "$snap->{'started'}" : &subs::rightNow(),
		source       => $snap->{'source'},
		route        => (defined $snap->{'route'} ? substr("$snap->{'route'}", 0, 25) : undef),
		conversation => (defined $snap->{'conversation'} ? substr("$snap->{'conversation'}", 0, 255) : undef),
		device       => (defined $snap->{'device'} && !ref $snap->{'device'} && length $snap->{'device'})
			? substr("$snap->{'device'}", 0, 255) : &subs::device_setter(),
		model        => (defined $snap->{'model'} ? substr("$snap->{'model'}", 0, 255) : undef),
		turn         => (defined $snap->{'turn'} ? substr("$snap->{'turn'}", 0, 255) : undef),
		total_ms     => "$snap->{'total_ms'}",
		stages       => encode_json($snap->{'stages'}),
		note         => (defined $opts{'note'} ? substr("$opts{'note'}", 0, 500) : undef),
	);
	my $ok = eval { &subs::db_insert('guide_timing', \%row) };
	# A rolling snapshot is one row per second of speech, so the table needs a
	# bound of its own. The odds keep the delete off the ordinary turn.
	&guide_timing_prune() if $ok && int(rand(50)) == 0;
	return $ok ? 1 : 0;
}

# Keep the diagnostic window bounded. The report's default is one day; two
# weeks leaves room for a weekly look without letting a busy microphone fill
# the disk. Returns the number of days kept, or 0 when the table is absent.
sub guide_timing_prune {
	my ($days) = @_;
	$days = 14 unless defined $days && "$days" =~ /^\d+$/ && $days > 0;
	my $cutoff = &subs::rightNow() - $days * 86400 * 1000;
	my $ok = eval {
		&subs::db_query('delete from guide_timing where cast(timestamp as integer) < ?', $cutoff);
		1;
	};
	return $ok ? int($days) : 0;
}

# ---- the report -----------------------------------------------------------
# The maths lives here, not in either script, so guide_audit.pl and
# guide_timing.pl print the same figures. guide_timing_report() is pure: rows in,
# a structure out. guide_timing_print() is the shared rendering.

# The report never trusts a row's shape: a stage list is decoded, a numeric
# field is checked, and a missing value is skipped rather than shown as zero.
sub _guide_timing_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^\d+(?:\.\d+)?$/;
	return 0 + $v;
}

sub _guide_timing_stage_ms {
	my ($stage) = @_;
	return undef unless ref $stage eq 'HASH';
	return &_guide_timing_num($stage->{'ms'});
}

sub _guide_timing_stages {
	my ($row) = @_;
	return [] unless ref $row eq 'HASH';
	my $raw = $row->{'stages'};
	$raw = eval { decode_json($raw) } if defined $raw && !ref $raw && length $raw;
	return [] unless ref $raw eq 'ARRAY';
	return [ grep { ref $_ eq 'HASH' } @{$raw} ];
}

sub _guide_timing_pct {
	my ($sorted, $p) = @_;
	return 0 unless ref $sorted eq 'ARRAY' && @{$sorted};
	my $i = int((@{$sorted} - 1) * $p / 100 + 0.5);
	$i = 0 if $i < 0;
	$i = $#{$sorted} if $i > $#{$sorted};
	return $sorted->[$i];
}

sub _guide_timing_avg {
	my ($list) = @_;
	return 0 unless ref $list eq 'ARRAY' && @{$list};
	my $sum = 0;
	$sum += $_ for @{$list};
	return int($sum / @{$list} + 0.5);
}

sub _guide_timing_stats {
	my ($list) = @_;
	return { count => 0, avg => 0, p50 => 0, p95 => 0, max => 0 }
		unless ref $list eq 'ARRAY' && @{$list};
	my @sorted = sort { $a <=> $b } @{$list};
	return {
		count => scalar @sorted,
		avg   => &_guide_timing_avg(\@sorted),
		p50   => &_guide_timing_pct(\@sorted, 50),
		p95   => &_guide_timing_pct(\@sorted, 95),
		max   => $sorted[-1],
	};
}

# A stable, human order: the doors the person uses first, then the route
# inside each door, then anything the list does not know (a new client is never
# hidden from the report).
sub _guide_timing_source_order {
	my ($by_source) = @_;
	my @known = qw(text converse converse_provisional converse_prosody companion associate ask keyboard keyboard_provisional keyboard_prosody);
	my %rank;
	my $i = 0;
	$rank{$_} = ++$i for @known;
	return [ sort {
		($rank{ $by_source->{$a}{'source'} } // 99) <=> ($rank{ $by_source->{$b}{'source'} } // 99)
			|| $by_source->{$a}{'source'} cmp $by_source->{$b}{'source'}
			|| ($by_source->{$a}{'route'} // '') cmp ($by_source->{$b}{'route'} // '')
	} keys %{$by_source} ];
}

# The report shape. Rows are the guide_timing hashes as read; %opts carries
# days, limit, source and now. Grouped by front door and route, so a spoken
# turn's transcription and its acting turn are never averaged together.
sub guide_timing_report {
	my ($rows, $now, %opts) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	$now = time() * 1000 unless defined $now && !ref $now && "$now" =~ /^\d+$/;
	my $days = (defined $opts{'days'} && "$opts{'days'}" =~ /^\d+$/ && $opts{'days'} > 0)
		? int($opts{'days'}) : 1;
	my $limit = (defined $opts{'limit'} && "$opts{'limit'}" =~ /^\d+$/ && $opts{'limit'} > 0)
		? int($opts{'limit'}) : 8;
	my $want_source = (defined $opts{'source'} && !ref $opts{'source'} && length $opts{'source'})
		? lc "$opts{'source'}" : '';
	$want_source =~ s/[^a-z0-9_]+/_/g;
	my $window_start = $now - $days * 86400 * 1000;

	my %by_source;
	my @slow;
	my $total_rows = 0;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $ts = &_guide_timing_num($row->{'timestamp'});
		next unless defined $ts;
		next if $ts < $window_start || $ts > $now;
		my $source = defined $row->{'source'} && !ref $row->{'source'}
			? lc "$row->{'source'}" : 'unknown';
		$source =~ s/[^a-z0-9_]+/_/g;
		$source = 'unknown' unless length $source;
		# A rolling provisional read and a pause-only prosody read are the same
		# front door but a different workload; keep them out of the final turn's
		# average so neither hides the other.
		my $note = defined $row->{'note'} && !ref $row->{'note'} ? lc "$row->{'note'}" : '';
		$source .= '_provisional' if $note =~ /provisional/;
		$source .= '_prosody' if $note =~ /prosody/;
		my $base_source = $source;
		$base_source =~ s/_(?:provisional|prosody)$//;
		next if length $want_source && $source ne $want_source && $base_source ne $want_source;
		# A spoken turn is two requests - the transcription and the acting turn -
		# and averaging them together would hide which half is slow. The route is
		# part of the group key; the source stays the front door the person used.
		my $route = defined $row->{'route'} && !ref $row->{'route'} ? lc "$row->{'route'}" : '';
		$route =~ s/[^a-z0-9_]+/_/g;
		my $group = length $route ? "$source/$route" : $source;
		my $total = &_guide_timing_num($row->{'total_ms'});
		$total = 0 unless defined $total;
		$total_rows++;
		my $entry = ($by_source{$group} ||= {
			source => $source, route => $route, count => 0, totals => [], stages => {},
		});
		$entry->{'count'}++;
		push @{ $entry->{'totals'} }, $total;
		my $stages = &_guide_timing_stages($row);
		foreach my $stage ( @{$stages} ) {
			my $name = defined $stage->{'name'} && !ref $stage->{'name'}
				? "$stage->{'name'}" : '';
			next unless length $name;
			my $ms = &_guide_timing_stage_ms($stage);
			next unless defined $ms;
			my $slot = ($entry->{'stages'}{$name} ||= { name => $name, ms => [] });
			push @{ $slot->{'ms'} }, $ms;
		}
		my @top = sort { ($b->{'ms'} // 0) <=> ($a->{'ms'} // 0) }
			grep { defined $_->{'ms'} } @{$stages};
		@top = @top[0 .. 5] if @top > 6;
		push @slow, {
			timestamp => $ts,
			source => $source,
			route => (defined $row->{'route'} && !ref $row->{'route'} ? "$row->{'route'}" : ''),
			model => (defined $row->{'model'} && !ref $row->{'model'} ? "$row->{'model'}" : ''),
			conversation => (defined $row->{'conversation'} && !ref $row->{'conversation'} ? "$row->{'conversation'}" : ''),
			note => $note,
			total_ms => $total,
			stages => [ map { { name => "$_->{'name'}", ms => $_->{'ms'} } } @top ],
		};
	}

	my @sources = map {
		my $entry = $by_source{$_};
		my @stage_names = sort {
			&_guide_timing_avg($entry->{'stages'}{$b}{'ms'}) <=> &_guide_timing_avg($entry->{'stages'}{$a}{'ms'})
				|| $a cmp $b
		} keys %{ $entry->{'stages'} };
		my @stages = map {
			my $slot = $entry->{'stages'}{$_};
			my $stats = &_guide_timing_stats($slot->{'ms'});
			{ name => $slot->{'name'}, %{$stats} }
		} @stage_names;
		{
			source => $entry->{'source'},
			route => $entry->{'route'},
			count => $entry->{'count'},
			total => &_guide_timing_stats($entry->{'totals'}),
			stages => \@stages,
		}
	} @{ &_guide_timing_source_order(\%by_source) };

	@slow = sort { $b->{'total_ms'} <=> $a->{'total_ms'} || $b->{'timestamp'} <=> $a->{'timestamp'} } @slow;
	@slow = @slow[0 .. $limit - 1] if @slow > $limit;

	return {
		generated_at => $now,
		days => $days,
		window_start => $window_start,
		requests => $total_rows,
		sources => \@sources,
		slowest => \@slow,
	};
}

sub guide_timing_ms {
	my ($ms) = @_;
	$ms = 0 unless defined $ms;
	return sprintf('%.2fs', $ms / 1000) if $ms >= 1000;
	return sprintf('%dms', $ms);
}

sub guide_timing_clock_label {
	my ($ms) = @_;
	my @lt = localtime(int($ms / 1000));
	return sprintf('%02d:%02d:%02d', $lt[2], $lt[1], $lt[0]);
}

# The audit's one-block form: the speed line, the three dearest stages per
# source/route, and the two slowest requests. No nested section headers, so it
# sits inside guide_audit.pl's own == SPEED section without repeating it.
sub _guide_timing_print_compact {
	my ($r) = @_;
	my @sources = @{ $r->{'sources'} || [] };
	my @speed = map {
		sprintf('%s/%s n=%d avg=%s p95=%s',
			$_->{'source'}, ($_->{'route'} // ''), $_->{'count'},
			&guide_timing_ms($_->{'total'}{'avg'}),
			&guide_timing_ms($_->{'total'}{'p95'}))
	} @sources;
	print 'speed: ', (@speed ? join('; ', @speed) : '(none)'), "\n";
	foreach my $s ( @sources ) {
		my @st = @{ $s->{'stages'} || [] };
		@st = @st[0 .. 2] if @st > 3;
		next unless @st;
		printf "  %s/%s: %s\n",
			$s->{'source'}, ($s->{'route'} // ''),
			join(', ', map { $_->{'name'} . ' ' . &guide_timing_ms($_->{'avg'}) } @st);
	}
	my @slow = @{ $r->{'slowest'} || [] };
	@slow = @slow[0 .. 1] if @slow > 2;
	my @slow_text;
	foreach my $row ( @slow ) {
		my @st = @{ $row->{'stages'} || [] };
		@st = @st[0 .. 1] if @st > 2;
		push @slow_text, sprintf('%s %s/%s %s%s',
			&guide_timing_clock_label($row->{'timestamp'}), $row->{'source'},
			($row->{'route'} // ''), &guide_timing_ms($row->{'total_ms'}),
			(@st ? ' (' . join(', ', map { $_->{'name'} . ' ' . &guide_timing_ms($_->{'ms'}) } @st) . ')' : ''));
	}
	print 'slowest: ', (@slow_text ? join('; ', @slow_text) : '(none)'), "\n";
}

# The one rendering both scripts use. A caller that already printed its own
# section header passes standalone => 0 / footer => 0; the audit limits the
# slow list to a few rows so its report stays readable.
sub guide_timing_print {
	my ($r, %opts) = @_;
	$r = {} unless ref $r eq 'HASH';
	if ($opts{'compact'}) {
		&_guide_timing_print_compact($r);
		return;
	}
	my $standalone = exists $opts{'standalone'} ? $opts{'standalone'} : 1;
	my $footer = exists $opts{'footer'} ? $opts{'footer'} : 1;
	my $limit = (defined $opts{'limit'} && "$opts{'limit'}" =~ /^\d+$/)
		? int($opts{'limit'}) : scalar @{ $r->{'slowest'} || [] };
	if ($standalone) {
		printf "guide timing - last %d day(s)\n", ($r->{'days'} || 1);
		printf "requests in window: %d\n", ($r->{'requests'} || 0);
	}
	if (!$r->{'requests'}) {
		print "no timed requests yet - say something to the Guide, then run this again\n";
		print "done - nothing written.\n" if $footer;
		return;
	}

	print "\n== SPEED (per request)\n";
	printf "%-12s %-8s %4s %9s %9s %9s %9s\n", 'source', 'route', 'n', 'avg', 'p50', 'p95', 'max';
	foreach my $s ( @{ $r->{'sources'} || [] } ) {
		printf "%-12s %-8s %4d %9s %9s %9s %9s\n",
			$s->{'source'}, ($s->{'route'} // ''), $s->{'count'},
			&guide_timing_ms($s->{'total'}{'avg'}),
			&guide_timing_ms($s->{'total'}{'p50'}),
			&guide_timing_ms($s->{'total'}{'p95'}),
			&guide_timing_ms($s->{'total'}{'max'});
	}

	print "\n== STAGE COST (average ms; nested stages are listed separately)\n";
	foreach my $s ( @{ $r->{'sources'} || [] } ) {
		printf "%s%s (n=%d, avg %s)\n",
			$s->{'source'}, ($s->{'route'} ? '/' . $s->{'route'} : ''),
			$s->{'count'}, &guide_timing_ms($s->{'total'}{'avg'});
		my @stages = @{ $s->{'stages'} || [] };
		if (!@stages) {
			print "  (no named stages)\n";
			next;
		}
		foreach my $st ( @stages ) {
			printf "  %-28s avg %9s  p50 %9s  p95 %9s  n=%d\n",
				$st->{'name'},
				&guide_timing_ms($st->{'avg'}), &guide_timing_ms($st->{'p50'}),
				&guide_timing_ms($st->{'p95'}), $st->{'count'};
		}
	}

	my @slow = @{ $r->{'slowest'} || [] };
	@slow = @slow[0 .. $limit - 1] if $limit >= 0 && @slow > $limit;
	if (@slow) {
		print "\n== SLOWEST REQUESTS\n";
		foreach my $row ( @slow ) {
			my $where = $row->{'model'} ? ' model=' . $row->{'model'} : '';
			my $route = $row->{'route'} ? ' route=' . $row->{'route'} : '';
			my $note = $row->{'note'} ? ' note=' . $row->{'note'} : '';
			printf "%s  %-10s %9s%s%s%s\n",
				&guide_timing_clock_label($row->{'timestamp'}), $row->{'source'},
				&guide_timing_ms($row->{'total_ms'}), $route, $note, $where;
			foreach my $st ( @{ $row->{'stages'} || [] } ) {
				printf "    %-26s %9s\n", $st->{'name'}, &guide_timing_ms($st->{'ms'});
			}
		}
	}
	print "\ndone - nothing written.\n" if $footer;
}

1;
