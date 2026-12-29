#!/usr/bin/perl
package subs;

# Hang: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $device;
our $gb;
our $config;
our %m;

# The clothesline is the House's line, not this device's. The rail, the
# anticipatory head and each app's hang live on the House row (`device='all'`),
# so a machine whose clothesline utility is off still reads the line another
# machine hung. Older builds kept a copy per device; those rows are the fallback
# until the House row is written, so an upgrade does not lose the line.
sub clothesline_house_setting {
	my ($app, $setting) = @_;
	my $house = eval { &setting_grabber({ app => $app, setting => $setting, device => 'all' }) };
	return $house if defined $house && length $house;
	return eval { &setting_grabber({ app => $app, setting => $setting }) } || '';
}

# One pill opened from the rail: the app, when, and where it sat in the head the
# person was looking at. The press that follows is already an appointment with
# source press/nfc, so this row is the other half of shown-then-taken. It is
# telemetry only: never a step of the routine, and never read by the model.
# Returns 1 when the row was written, 0 otherwise (a missing table, a blank app).
sub clothesline_open_record {
	my $data = ref $_[0] eq 'HASH' ? $_[0] : (@_ % 2 == 0 ? { @_ } : {});
	my $app = $data->{'app'};
	return 0 unless defined $app && !ref $app && length $app;
	$app = substr($app, 0, 500);
	my $server_time = &rightNow();
	my $timestamp = (defined $data->{'timestamp'} && $data->{'timestamp'} =~ /^\d+$/)
		? $data->{'timestamp'} + 0 : $server_time;
	# The head the person saw is the one last hung, so the rank and wave are read
	# from it rather than recomputed (a recompute would describe a head they did
	# not have in front of them). A pill in the alphabetical tail has no rank.
	my $head = eval { decode_json &clothesline_house_setting('__president', 'clothesline') } || [];
	$head = [] unless ref $head eq 'ARRAY';
	my ($in_head, $rank, $wave, $base_wave) = (0, undef, undef, undef);
	my $at = 0;
	foreach my $item ( @{$head} ) {
		next unless ref $item eq 'HASH';
		if ($item->{'head'}) {
			$at++;
			my $hw = (defined $item->{'wave'} && $item->{'wave'} =~ /^\d+$/) ? 0 + $item->{'wave'} : undef;
			$base_wave = $hw if defined $hw && (!defined $base_wave || $hw < $base_wave);
		}
		next unless defined $item->{'app'} && $item->{'app'} eq $app;
		$in_head = $item->{'head'} ? 1 : 0;
		$rank = $at if $in_head && $at;
		$wave = 0 + $item->{'wave'} if defined $item->{'wave'} && $item->{'wave'} =~ /^\d+$/;
		last;
	}
	# How many waves past the head's first pill the clicked one sat: 0 is
	# the routine under way, 1 the next, 2 the one beyond. A tail pill has
	# no place in that count.
	my $lead = ($in_head && defined $wave && defined $base_wave && $wave >= $base_wave)
		? $wave - $base_wave : undef;
	my $ok = eval {
		&db_insert('clothesline_opens', {
			uuid => &random_string_creator(40),
			app => $app,
			timestamp => $timestamp,
			rank => (defined $rank ? $rank : ''),
			wave => (defined $wave ? $wave : ''),
			lead => (defined $lead ? $lead : ''),
			in_head => $in_head ? 1 : 0,
			browser_tab_id => (defined $data->{'browser_tab_id'} && !ref $data->{'browser_tab_id'} ? substr($data->{'browser_tab_id'}, 0, 255) : ''),
			device_id => (defined $data->{'device_id'} && !ref $data->{'device_id'} ? substr($data->{'device_id'}, 0, 255) : ''),
			hostname => (defined $data->{'hostname'} && !ref $data->{'hostname'} ? substr($data->{'hostname'}, 0, 500) : ''),
			server_time => $server_time,
			ost => $server_time,
			# the month the retained window events keep
			warranty => $server_time + (30 * 86400 * 1000),
		});
		1;
	};
	return $ok ? 1 : 0;
}

# The telemetry the rail records, cut by where the pill sat in the head: the
# opens (what was clicked) and the hangs (what was shown). One read, shared by
# the report card and the reach that shapes the head. An open is paired with
# the first press of the same app inside ten minutes; a hang is paired the same
# way, so a position that is shown but ignored is judged as well as one that is
# opened and abandoned. Positions 1 through 5 are counted on their own, because
# a head that only lands at its first step should not carry the rest. Read-only;
# a missing opens table answers that it cannot judge yet.
sub clothesline_open_stats {
	my ($days) = @_;
	$days = 14 unless defined $days && $days =~ /^\d+$/ && $days > 0;
	my $now = &rightNow();
	my $since = $now - ($days * 86400 * 1000);
	my $window = 10 * 60 * 1000;
	my $threshold = 80;
	# A position needs this many opens (or this many showings) before its rate
	# is allowed to cut the head.
	my $min_rank_opens = 4;
	my $min_shown = 4;
	my $opens = eval {
		&db_query(q{select app, timestamp, rank, in_head from clothesline_opens
			where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ?
			order by cast(timestamp as integer)}, $since, $now)->hashes->to_array;
	};
	return { ok => 0, days => $days, error => 'opens' } unless ref $opens eq 'ARRAY';
	# The press that follows an open is the person's own step, as the line reads
	# it: a press, a tag or a hand-picked model/option, or a row from before the
	# source was kept.
	my $presses = eval {
		&db_query(q{select app, timestamp from appointments
			where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ?
			  and type in (?, ?)
			  and (lower(coalesce(source,'')) in ('press','nfc','manual')
			       or (coalesce(source,'') = '' and coalesce(source_uuid,'') = ''))
			  and coalesce(subtype,'') != 'navigation'},
			$since, $now + $window, 'usual', 'stop')->hashes->to_array;
	} || [];
	my %press;
	foreach my $p ( @{$presses} ) {
		next unless ref $p eq 'HASH' && defined $p->{'app'} && length $p->{'app'};
		next unless defined $p->{'timestamp'} && $p->{'timestamp'} =~ /^\d+$/;
		push @{ $press{$p->{'app'}} }, 0 + $p->{'timestamp'};
	}
	foreach my $app ( keys %press ) {
		@{$press{$app}} = sort { $a <=> $b } @{$press{$app}};
	}
	my %count = (
		head => { opens => 0, taken => 0 },
		tail => { opens => 0, taken => 0 },
	);
	my (%rank_opens, %rank_taken);
	foreach my $o ( @{$opens} ) {
		next unless ref $o eq 'HASH';
		my $app = $o->{'app'};
		my $t = $o->{'timestamp'};
		next unless defined $app && length $app && defined $t && $t =~ /^\d+$/;
		my $in_head = (defined $o->{'in_head'} && $o->{'in_head'}) ? 1 : 0;
		$in_head = 1 if !$in_head && defined $o->{'rank'} && $o->{'rank'} =~ /^\d+$/;
		my $side = $in_head ? 'head' : 'tail';
		$count{$side}{'opens'}++;
		my $taken = 0;
		foreach my $pt ( @{ $press{$app} || [] } ) {
			next if $pt <= $t;
			last if $pt > $t + $window;
			$taken = 1;
			last;
		}
		$count{$side}{'taken'} += $taken;
		if ($in_head && defined $o->{'rank'} && $o->{'rank'} =~ /^\d+$/) {
			my $rank = 0 + $o->{'rank'};
			$rank_opens{$rank}++;
			$rank_taken{$rank} += $taken;
		}
	}
	# The exposure side: each distinct head the rail hung, and whether the pill
	# at each of the first five positions was pressed within ten minutes. A head
	# is recorded only when it changes, so this counts heads rather than views.
	my $hang_raw = eval {
		&db_query(q{select timestamp, head from clothesline_hangs
			where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ?
			order by cast(timestamp as integer)}, $since, $now)->hashes->to_array;
	};
	my $hangs_known = defined $hang_raw ? 1 : 0;
	my $hangs = ref $hang_raw eq 'ARRAY' ? $hang_raw : [];
	my (%rank_shown, %rank_shown_taken, %rank_shown_app);
	my $hang_total = 0;
	foreach my $h ( @{$hangs} ) {
		next unless ref $h eq 'HASH';
		my $t = $h->{'timestamp'};
		next unless defined $t && $t =~ /^\d+$/;
		my $head = eval { decode_json($h->{'head'} || '[]') } || [];
		next unless ref $head eq 'ARRAY' && @{$head};
		$hang_total++;
		for my $i ( 0 .. 4 ) {
			my $item = $head->[$i];
			next unless ref $item eq 'HASH' && defined $item->{'app'} && length $item->{'app'};
			my $rank = $i + 1;
			$rank_shown{$rank}++;
			my $taken = 0;
			foreach my $pt ( @{ $press{$item->{'app'}} || [] } ) {
				next if $pt <= $t;
				last if $pt > $t + $window;
				$taken = 1;
				last;
			}
			$rank_shown_taken{$rank} += $taken;
			$rank_shown_app{$rank}{$item->{'app'}}{'shown'}++;
			$rank_shown_app{$rank}{$item->{'app'}}{'taken'} += $taken;
		}
	}
	my $total = $count{'head'}{'opens'} + $count{'tail'}{'opens'};
	my $rate = sub {
		my ($n, $k) = @_;
		return undef unless $n;
		return int($k / $n * 100 + 0.5);
	};
	# The first five positions on their own. A position past five is not cut by
	# name; the head's reach is decided from these five.
	my @ranks;
	foreach my $rank ( 1 .. 5 ) {
		my $n = $rank_opens{$rank} || 0;
		my $t = $rank_taken{$rank} || 0;
		my $s = $rank_shown{$rank} || 0;
		my $st = $rank_shown_taken{$rank} || 0;
		# The apps that sat in this position, biggest miss first, so the dialog
		# can name what is being ignored as well as how often.
		my @apps = map {
			my $app = $_;
			{
				app => $app,
				shown => $rank_shown_app{$rank}{$app}{'shown'} || 0,
				taken => $rank_shown_app{$rank}{$app}{'taken'} || 0,
				rate => $rate->($rank_shown_app{$rank}{$app}{'shown'} || 0, $rank_shown_app{$rank}{$app}{'taken'} || 0),
			}
		} keys %{ $rank_shown_app{$rank} || {} };
		@apps = sort {
			($b->{'shown'} - $b->{'taken'}) <=> ($a->{'shown'} - $a->{'taken'})
				|| $b->{'shown'} <=> $a->{'shown'}
				|| $a->{'app'} cmp $b->{'app'}
		} @apps;
		@apps = @apps[0 .. 7] if @apps > 8;
		push @ranks, {
			rank => $rank,
			opens => $n, taken => $t, rate => $rate->($n, $t),
			shown => $s, shown_taken => $st, shown_rate => $rate->($s, $st),
			apps => \@apps,
		};
	}
	# How many leading positions still turn into appointments. A position with
	# too few opens and too few showings is not judged. The bar is the
	# alphabetical rest's own open rate, plus a five-point margin: a position
	# stays in the head while it turns into a press clearly more often than the
	# rest does, not merely as often. Opens are the direct evidence; the shown
	# rate is reported but does not cut on its own, because every re-hang counts
	# as a new showing and a pill left for later is not a wrong prediction. A
	# position with no opens at all and almost nothing taken in many showings is
	# dead and still ends the head. Zero means "show the whole head" (nothing
	# measured is failing, or there is too little history to act on). One is the
	# floor: the person turned the head on, so its best guess keeps its place.
	my $head_rate = $rate->($count{'head'}{'opens'}, $count{'head'}{'taken'});
	my $tail_rate = $rate->($count{'tail'}{'opens'}, $count{'tail'}{'taken'});
	my $reach_bar = defined $tail_rate ? $tail_rate + 5 : 50;
	$reach_bar = 50 if $reach_bar < 50;
	$reach_bar = 95 if $reach_bar > 95;
	my $reach = 0;
	if ($total >= 8 || $hang_total >= 8) {
		foreach my $r ( @ranks ) {
			my $opened = $r->{'opens'} >= $min_rank_opens;
			my $shown = $r->{'shown'} >= $min_shown;
			next unless $opened || $shown;
			my $failed = 0;
			if ($opened && defined $r->{'rate'}) {
				$failed = 1 if $r->{'rate'} < $reach_bar;
			}
			elsif ($shown && defined $r->{'shown_rate'}) {
				$failed = 1 if ($r->{'opens'} || 0) == 0 && $r->{'shown_rate'} < 5;
			}
			next unless $failed;
			$reach = $r->{'rank'} > 1 ? $r->{'rank'} - 1 : 1;
			last;
		}
	}
	return {
		ok => 1,
		days => $days,
		window_ms => $window,
		total => $total,
		head => { %{ $count{'head'} }, rate => $head_rate },
		tail => { %{ $count{'tail'} }, rate => $tail_rate },
		head_share => ($total ? int($count{'head'}{'opens'} / $total * 100 + 0.5) : undef),
		accuracy => $head_rate,
		target => 90,
		threshold => $threshold,
		min_rank_opens => $min_rank_opens,
		min_rank_shown => $min_shown,
		reach_bar => $reach_bar,
		hangs => { known => $hangs_known, total => $hang_total },
		ranks => \@ranks,
		reach => $reach,
	};
}

# The anticipatory head's own report card: the shared stats plus the verdict the
# settings dialog prints. The head is on but not helpful when the alphabetical
# rest is chosen more often, when its steps are taken more often, or when the
# head's pills are opened but rarely taken. The reach also counts the positions'
# showings, so a pill that is ignored can end the head too.
sub clothesline_self_test {
	my ($days) = @_;
	my $stats = &clothesline_open_stats($days);
	return $stats unless $stats->{'ok'};
	my $verdict = 'on_target';
	if ($stats->{'total'} < 8) {
		$verdict = 'too_little';
	}
	elsif ($stats->{'tail'}{'opens'} > $stats->{'head'}{'opens'}) {
		$verdict = 'tail_more';
	}
	elsif (!defined $stats->{'accuracy'} || $stats->{'accuracy'} < $stats->{'threshold'}) {
		$verdict = 'not_helpful';
	}
	elsif ($stats->{'accuracy'} < $stats->{'target'}) {
		$verdict = 'below_target';
	}
	my $settings = eval { &clothesline_anticipatory_settings() } || {};
	$stats->{'verdict'} = $verdict;
	$stats->{'anticipatory_on'} = ($settings->{'on'} ? 1 : 0);
	return $stats;
}

# The reach the rail hangs: how many leading pills of the anticipatory head are
# still turning into appointments. Zero means leave the head whole.
sub clothesline_head_reach {
	my ($days) = @_;
	my $stats = &clothesline_open_stats($days);
	return 0 unless $stats->{'ok'};
	return $stats->{'reach'} || 0;
}

# The reach trims the extra pills, not the routine under way: the current
# wave's steps stay even when the self-test's reach is shorter, so a day the
# person is partway through does not collapse to one pill. The reach still
# limits the next routine and any promotion past it. Under way is the
# current wave plus any pill due within two hours: an occurrence head is
# scored, not wave-ordered, so a positional slice would cut a due sleep in
# the next wave while keeping an early wave's leftover ahead of it. The
# selection keeps the head's own order.
sub clothesline_head_keep {
	my ($head, $reach, $current_wave) = @_;
	return $head unless ref $head eq 'ARRAY';
	$reach = 0 unless defined $reach && $reach =~ /^\d+$/;
	my $has_current = (defined $current_wave && $current_wave =~ /^\d+$/) ? 1 : 0;
	my @underway;
	foreach my $i (0 .. $#{$head}) {
		my $row = $head->[$i];
		next unless ref $row eq 'HASH';
		my $in_wave = ($has_current && defined $row->{'wave'} && $row->{'wave'} =~ /^\d+$/ && $row->{'wave'} <= $current_wave) ? 1 : 0;
		my $due_soon = (defined $row->{'delta_min'} && $row->{'delta_min'} =~ /^-?\d+$/ && $row->{'delta_min'} <= 120) ? 1 : 0;
		$underway[$i] = 1 if $in_wave || $due_soon;
	}
	my $current = scalar grep { $_ } @underway;
	my $keep = $reach > $current ? $reach : $current;
	return $head unless $keep > 0 && $keep < scalar @{$head};
	my $fill = $keep - $current;
	my @out;
	foreach my $i (0 .. $#{$head}) {
		if ($underway[$i]) { push @out, $head->[$i]; }
		elsif ($fill > 0) { push @out, $head->[$i]; $fill--; }
	}
	return \@out;
}

# Whether a hung head is newer than this machine's own copy of the day. The line
# is House-wide, but each machine hangs it from the rows it can see; a press
# that syncs elsewhere first leaves this machine behind. When the stored head
# was built from a later step, the machine reuses it instead of overwriting it
# with an older view. A stale marker is only trusted while it is fresh: a line
# hung long ago does not keep every machine from recomputing.
sub clothesline_head_stale {
	my ($meta, $local_last, $now) = @_;
	return 0 unless ref $meta eq 'HASH';
	$now = &rightNow() unless defined $now && $now =~ /^\d+$/;
	my $stored = $meta->{'last_step'};
	my $at = $meta->{'at'};
	return 0 unless defined $stored && $stored =~ /^\d+$/;
	return 0 unless defined $at && $at =~ /^\d+$/;
	return 0 if $now - $at > 10 * 60 * 1000;
	return 0 unless $stored;
	# A machine with no step of its own has not caught up with a head built from
	# one; reuse it rather than replacing it with an empty day.
	return 1 unless defined $local_last && $local_last =~ /^\d+$/;
	# The same step adopts the stored head. A step reaches every machine, and the
	# one that pressed is the one that should hang it: a machine at the same step
	# that recomputed answered the same press a second time, so a start or stop
	# landed as two or three heads a few seconds apart and the rail moved under
	# the person's finger. Equal is not behind - it is the same step.
	return $stored >= $local_last ? 1 : 0;
}

# The hour the day's last routine usually begins, read from the latest own
# hour the day knows (a step after midnight counts as later). No app is named,
# so a house whose bedtime app is called anything still has a Night.
sub clothesline_night_start {
	my ($daily) = @_;
	return undef unless ref $daily eq 'HASH' && ref $daily->{'apps'} eq 'HASH';
	my $clock = sub { my $h = shift; return $h < 5 ? $h + 24 : $h; };
	my @hours;
	foreach my $row ( values %{ $daily->{'apps'} } ) {
		next unless ref $row eq 'HASH' && defined $row->{'hour'} && $row->{'hour'} =~ /^\d+$/;
		push @hours, 0 + $row->{'hour'};
	}
	return undef unless @hours;
	my ($latest) = sort { $clock->($b) <=> $clock->($a) } @hours;
	return $latest;
}

# The apps that belong to that last routine: an own hour at or within an hour
# of the Night start. No app name is special, so "bedtime" works as well as
# "sleep".
sub clothesline_bedtime_apps {
	my ($daily, $night_hour) = @_;
	return {} unless ref $daily eq 'HASH' && ref $daily->{'apps'} eq 'HASH';
	return {} unless defined $night_hour && $night_hour =~ /^\d+$/;
	my $clock = sub { my $h = shift; return $h < 5 ? $h + 24 : $h; };
	my $night_clock = $clock->($night_hour);
	my %bedtime;
	foreach my $app ( keys %{ $daily->{'apps'} } ) {
		my $row = $daily->{'apps'}{$app};
		next unless ref $row eq 'HASH' && defined $row->{'hour'} && $row->{'hour'} =~ /^\d+$/;
		$bedtime{$app} = 1 if $clock->($row->{'hour'}) >= $night_clock - 1;
	}
	return \%bedtime;
}

# A bedtime step is not carried before the Night's own first hour: a day that
# learned it in the Evening wave, or an order that jumped the Night early,
# must not put a bedtime pill in the head at nine. The guard uses the day's
# elapsed time, so after midnight the Night is under way and the pills stay.
# A running step and one the person included are never trimmed.
sub clothesline_night_guard {
	my ($anticipated, $daily, $now, $say) = @_;
	$anticipated = [] unless ref $anticipated eq 'ARRAY';
	my $night_hour = &clothesline_night_start($daily);
	return $anticipated unless defined $night_hour;
	my $bedtime = &clothesline_bedtime_apps($daily, $night_hour);
	return $anticipated unless %{$bedtime};
	$now = &rightNow() unless defined $now && $now =~ /^\d+$/;
	$say = {} unless ref $say eq 'HASH';
	my $start = (ref $daily->{'day'} eq 'HASH' && defined $daily->{'day'}{'start'}) ? $daily->{'day'}{'start'}
		: (ref $daily->{'current'} eq 'HASH' && defined $daily->{'current'}{'start'}) ? $daily->{'current'}{'start'} : undef;
	return $anticipated unless defined $start && $now >= $start;
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my $start_hour = (localtime(int($start / 1000)))[2];
	$restore->() if $restore;
	return $anticipated unless defined $start_hour;
	my $elapsed = $now - $start;
	my $night_off = (($night_hour - $start_hour) % 24) * 3600000;
	return $anticipated if $elapsed >= $night_off;
	my $running = ref $daily->{'running'} eq 'HASH' ? $daily->{'running'} : {};
	return [ grep {
		my $app = ref $_ eq 'HASH' ? $_->{'app'} : undef;
		my $keep = 1;
		# An occurrence row carries its own due minute: one due within two
		# hours (or already overdue) is the night arriving, not an early
		# bedtime pill, so the guard leaves it - the kernel already gated
		# how near it may lead. Rows with no due minute (the sequence path)
		# keep the modal-hour rule below.
		my $due_soon = (ref $_ eq 'HASH' && defined $_->{'delta_min'} && $_->{'delta_min'} =~ /^-?\d+$/ && $_->{'delta_min'} <= 120) ? 1 : 0;
		if (!$due_soon && defined $app && $bedtime->{$app} && !$running->{$app} && ($say->{$app} || '') ne 'include') { $keep = 0; }
		$keep;
	} @{$anticipated} ];
}

# The 9pm preview is a clock reading, not the live head: drop the Night's
# bedtime pills from the wave it shows while the Night is still ahead.
sub clothesline_night_preview {
	my ($preview, $night_hour, $bedtime) = @_;
	return $preview unless ref $preview eq 'HASH' && defined $night_hour && $night_hour =~ /^\d+$/;
	return $preview unless defined $preview->{'hour'} && $preview->{'hour'} =~ /^\d+$/ && $preview->{'hour'} < $night_hour;
	return $preview unless ref $bedtime eq 'HASH' && %{$bedtime};
	my %name = map { &format_name($_) => 1 } keys %{$bedtime};
	my $copy = { %{$preview} };
	$copy->{'wave'} = { %{ $preview->{'wave'} || {} } };
	$copy->{'wave'}{'apps'} = [ grep { !$name{$_} } @{ $preview->{'wave'}{'apps'} || [] } ];
	return $copy;
}

# One head the rail actually hung: the pills in the anticipatory head, their
# waves, the day it was read from and the source of that head. The opens table
# records a click; this records the exposure the click was chosen from, so the
# audit can ask what was shown and not clicked as well as what was clicked. It
# writes only when the head changes (the hash of the wave order), so a press that
# leaves the head as it was costs one read and no row. Telemetry only: never a
# step of the routine, never read by the model. Returns 1 when a row was written.
sub clothesline_hang_record {
	my $data = ref $_[0] eq 'HASH' ? $_[0] : (@_ % 2 == 0 ? { @_ } : {});
	my $line = ref $data->{'head'} eq 'ARRAY' ? $data->{'head'} : [];
	my (@head, $rank);
	foreach my $item ( @{$line} ) {
		next unless ref $item eq 'HASH' && $item->{'head'};
		my $app = defined $item->{'app'} && length $item->{'app'} ? $item->{'app'} : $item->{'name'};
		next unless defined $app && length $app;
		push @head, {
			app => substr($app, 0, 500),
			wave => (defined $item->{'wave'} && $item->{'wave'} =~ /^\d+$/) ? 0 + $item->{'wave'} : undef,
			rank => ++$rank,
		};
	}
	return 0 unless @head;
	my $current_wave = (defined $data->{'current_wave'} && $data->{'current_wave'} =~ /^\d+$/)
		? 0 + $data->{'current_wave'}
		: (defined $head[0]{'wave'} ? $head[0]{'wave'} : 0);
	my $wave_count = 1;
	foreach my $item ( @head ) {
		$wave_count = $item->{'wave'} + 1 if defined $item->{'wave'} && $item->{'wave'} + 1 > $wave_count;
	}
	my $source = (defined $data->{'source'} && $data->{'source'} =~ /^(?:learned|curated|reused)$/)
		? $data->{'source'} : 'learned';
	my $head_json = encode_json(\@head);
	my $hash = sha256_hex(join("\x1f", $current_wave, $source,
		map { $_->{'app'} . ':' . (defined $_->{'wave'} ? $_->{'wave'} : '') } @head));
	my $server_time = &rightNow();
	# The House line is shared, so the newest row is the head this write would
	# repeat, whichever device hung it.
	my $last = eval { &db_query(q{select hash from clothesline_hangs order by cast(timestamp as integer) desc limit 1})->hashes->[0] };
	return 0 if $last && defined $last->{'hash'} && $last->{'hash'} eq $hash;
	my $ok = eval {
		&db_insert('clothesline_hangs', {
			uuid => &random_string_creator(40),
			timestamp => $server_time,
			day_start => (defined $data->{'day_start'} && $data->{'day_start'} =~ /^\d+$/ ? 0 + $data->{'day_start'} : ''),
			profile => (defined $data->{'profile'} && $data->{'profile'} =~ /^\d+$/ ? 0 + $data->{'profile'} : ''),
			pause => (defined $data->{'pause'} && $data->{'pause'} =~ /^\d+$/ ? 0 + $data->{'pause'} : ''),
			current_wave => $current_wave,
			wave_count => $wave_count,
			source => $source,
			head => $head_json,
			hash => $hash,
			browser_tab_id => (defined $data->{'browser_tab_id'} && !ref $data->{'browser_tab_id'} ? substr($data->{'browser_tab_id'}, 0, 255) : ''),
			device_id => (defined $data->{'device_id'} && !ref $data->{'device_id'} ? substr($data->{'device_id'}, 0, 255) : ''),
			hostname => (defined $data->{'hostname'} && !ref $data->{'hostname'} ? substr($data->{'hostname'}, 0, 500) : ''),
			server_time => $server_time,
			ost => $server_time,
			warranty => $server_time + (30 * 86400 * 1000),
		});
		1;
	};
	return $ok ? 1 : 0;
}

# One app's hang as the House keeps it: the `all` row wins, otherwise the newest
# of the per-device copies, so a hang set on the phone is the one the laptop
# reads before either has saved the House row.
sub clothesline_app_setting {
	my ($app) = @_;
	return '' unless defined $app && length $app;
	my $row = eval {
		&db_query(
			"select value from settings where setting = 'clothesline' and app = ? and value is not null"
			. " order by case when device = 'all' then 1 else 0 end desc, cast(server_time as integer) desc limit 1",
			$app
		)->hashes->[0]
	};
	return (defined $row && defined $row->{'value'}) ? $row->{'value'} : '';
}

# The line's tail: the apps whose own hang wears at $server_time, with the
# person's say over the head and the phrases that ran out and were read again.
# The rail and the forecast read it the same way, so a future hour's tail is the
# one that hour would really have. Nothing is written here; the caller saves a
# renewed phrase after the line is read.
sub clothesline_line_tail {
	my ($server_time) = @_;
	$server_time = &rightNow() unless defined $server_time && $server_time =~ /^\d+$/;
	my $returner = [];
	# The line is the House's: every app's hang is one row every machine reads,
	# whichever device wrote it. The `all` row wins; otherwise the newest copy,
	# so the phone's hang is on the laptop's line before either saved the House
	# row. A per-device row is the fallback from before the line was shared.
	my $cls = &db_query(
		"select * from settings where setting = 'clothesline' and app != '__president' and value is not null"
		. " order by case when device = 'all' then 1 else 0 end desc, cast(server_time as integer) desc"
	)->hashes;
	# The alphabetical tail is the apps whose own hang is on now. A time slot
	# was picked in the house's words, so the match reads the house clock: the
	# box keeps UTC, and a slot must not open eight o'clock late.
	my @slot = &clothesline_slot_now($server_time);
	# The person's own say over the anticipatory head, and the apps they took off
	# the line altogether, gathered as the rows are read.
	my (%say, %hidden, %renew, %seen_row);

	foreach my $clr ( @{$cls} ) {

		my $cl = eval { return decode_json $clr->{'value'} } || {};
		my $app = &unformat_name($clr->{'app'});
		# one row per app, the House row or the newest copy; the query orders them
		next if $seen_row{$app}++;
		$say{$app} = $cl->{'anticipatory'} if defined $cl->{'anticipatory'} && $cl->{'anticipatory'} =~ /\S/;
		if ($cl->{'hidden'}) {
			$hidden{$app} = 1;
			next;
		}
		# A phrase whose days have run out is read again from the plan it was made
		# from: the dates are the plan's own, so this costs no model call.
		$renew{$app} = $cl if &clothesline_schedule_renew($cl, $server_time);
		my $settings = &settings_grabber({ app => $app });
		my $app_data = { name => $app, app => $app, formatted_name => &format_name($app), colour => $settings->{'colour'}, dark_colour => $settings->{'dark_colour'} };
		# a registration by date and time, or one by budget: nothing with no
		# registration hangs itself in the tail
		push @{$returner}, $app_data if (&clothesline_slot_wears($cl, \@slot) || &clothesline_schedule_wears($cl, $server_time)) && !&app_hidden_now($app);
		next if grep { $_->{'app'} eq $app } @{$returner};
		# a running session stays even outside its slots, but only while the
		# app has time slots of its own: a line with no registration at all
		# does not hang
		if (&clothesline_registered($cl)) {
			my $running_since = $server_time - (6 * 60 * 60 * 1000);
        my $running_appts = &db_query('select * from appointments where app = ? and (type = ? or type = ?) and stop_seen is null and cast(timestamp as integer) <= ? and cast(timestamp as integer) >= ?', $app, 'start', 'record', $server_time, $running_since)->hashes;
			if (scalar @{$running_appts}) {
				push @{$returner}, $app_data unless &app_hidden_now($app);
				next;
			}
		}
		foreach my $circumstance( keys %{$gb::budget_modes} ) {
			if ($cl->{$circumstance . '_budget'}) {
				my $budget = &subs::cache_get({ app => $app, context => 'budget', subcontext => $circumstance });
				if ($budget && grep { $budget->{'status'} eq $_ } @{$cl->{$circumstance . '_budget'}}) {
					push @{$returner}, $app_data unless &app_hidden_now($app);
					last;
				}
			}
		}

	}
	return { line => $returner, say => \%say, hidden => \%hidden, renew => \%renew };
}

sub hang_to_dry {
	my %opt = @_;
	my $server_time = &rightNow();
	# The person's own settings for the anticipatory head: on or off, whether the
	# next routine's pills ride along, whether a press recomputes it, and the
	# per-day lists they curated. Read once, used by the head below.
	my $anticipatory = &clothesline_anticipatory_settings();
	# The line's tail and the person's say over the head, read once.
	my $tail = &clothesline_line_tail($server_time);
	my $returner = $tail->{'line'};
	my %say = %{ $tail->{'say'} };
	my %hidden = %{ $tail->{'hidden'} };
	my %renew = %{ $tail->{'renew'} };
	# a renewed phrase is saved once, after every row has been read
	foreach my $app ( sort keys %renew ) {
		&setting_setter({ app => $app, setting => 'clothesline', value => encode_json($renew{$app}), device => 'all' });
	}
	# The anticipatory head: the next steps of the routine under way, in the order
	# the person takes them, whether it begins at eight or at ten. The rest of
	# what belongs on the line follows alphabetically. An app in the head is not
	# repeated in the tail, and a step the routine takes twice is one name in the
	# head - the next time it comes round.
	# The freshness marker the last hang left with the House: the step it was
	# built from, when it was hung and the wave it was on. A machine whose own
	# rows end before that step reuses the hung head instead of replacing it
	# with an older view; the marker is only fresh for a little while.
	my $head_meta = eval { decode_json(&clothesline_house_setting('__president', 'clothesline_meta') || '') } || {};
	my $local_last = &clothesline_last_step($server_time);
	my ($today) = &clothesline_house_day($server_time);
	# The background refresh reuses the hung head while the person's step has
	# not moved, it was hung today, and it is younger than the head's cadence.
	# The utility wakes on its own slow beat (thirty minutes); without this it
	# rebuilt the whole learned day on every wake because the ten-minute
	# cross-machine marker had already gone stale. A press, a settings save, a
	# new step or a new day still recomputes; only the utility's idle re-hang
	# reads the head it already has, and the window lets the horizon move again
	# within the hour.
	my $reuse_fresh = 0;
	if ($opt{'reuse_fresh'} && ref $head_meta eq 'HASH') {
		my $meta_step = $head_meta->{'last_step'};
		my $meta_at = $head_meta->{'at'};
		my $meta_day = $head_meta->{'day'};
		$reuse_fresh = 1
			if defined $meta_step && $meta_step =~ /^\d+$/
				&& defined $local_last && $local_last =~ /^\d+$/
				&& $meta_step == $local_last
				&& defined $meta_at && $meta_at =~ /^\d+$/
				&& $server_time >= $meta_at
				&& ($server_time - $meta_at) <= (45 * 60 * 1000)
				&& defined $meta_day && $meta_day =~ /\S/
				&& $meta_day eq $today;
	}
	my $reuse_stored = ($opt{'reuse_head'} || $reuse_fresh || &clothesline_head_stale($head_meta, $local_last, $server_time)) ? 1 : 0;
	my $anticipated = [];
	my ($daily, $reused);
	my $head_rebuilt = 0;
	my ($head_source, $head_wave, $head_subwave) = ('learned', undef, undef);
	my $curated_day = 0;
	$reused = 0;
	if ($anticipatory->{'on'}) {
		# A press can reuse the head already hung (the person asked that a press
		# not recompute it), and a machine behind the newest step reuses it too,
		# so a routine scan only runs when it is wanted.
		if ($reuse_stored) {
			my $stored = eval { decode_json &clothesline_house_setting('__president', 'clothesline') } || [];
			$anticipated = [ map { { app => $_->{'app'}, wave => (defined $_->{'wave'} ? $_->{'wave'} : 0) } }
				grep { ref $_ eq 'HASH' && $_->{'head'} && defined $_->{'app'} && length $_->{'app'} } @{$stored} ];
			$reused = @{$anticipated} ? 1 : 0;
			$head_source = 'reused' if $reused;
			$head_wave = 0 + $head_meta->{'current_wave'}
				if defined $head_meta->{'current_wave'} && $head_meta->{'current_wave'} =~ /^\d+$/;
		}
		if (!@{$anticipated}) {
			# The learned head, built by the same sub the forecast uses, so a
			# future hour's head is the one the rail would really hang then.
			$head_rebuilt = 1;
			$daily = &clothesline_daily_hours();
			my $build = &clothesline_head_build($daily, $server_time,
				line => $returner, say => \%say, next_wave => $anticipatory->{'next_wave'});
			$anticipated = $build->{'head'};
			$head_wave = $build->{'wave'}; $head_subwave = $build->{'subwave'};
		}
	}
	# The sequence, the habits and the predictor each choose a pill; the last two
	# can name a later routine without the sequence's horizon, so the whole head is
	# read against the day once more. A running step and one the person included are
	# never trimmed.
	if ($daily && !$reused) {
		$anticipated = &clothesline_head_horizon($anticipated, $daily, $server_time, \%say, $head_wave, $head_subwave);
		$anticipated = &clothesline_night_guard($anticipated, $daily, $server_time, \%say);
	}
	my %have = map { $_->{'app'} => $_ } @{$returner};
	my @head;
	foreach my $row ( @{$anticipated} ) {
		my $app = $row->{'app'};
		next unless defined $app && length $app;
		next if $hidden{$app};
		next if &app_hidden_now($app);
		my $item = $have{$app};
		unless ($item) {
			my $aset = &settings_grabber({ app => $app });
			$item = { name => $app, app => $app, formatted_name => &format_name($app), colour => $aset->{'colour'}, dark_colour => $aset->{'dark_colour'} };
		}
		$item->{'wave'} = $row->{'wave'};
		# Carry the occurrence row's due minute onto the hung item: the
		# reach trim below reads it to keep a due pill in the next wave, and
		# the tail item it reuses does not carry it on its own.
		for my $k (qw(delta_min elapsed_min hour occ)) {
			$item->{$k} = $row->{$k} if ref $row eq 'HASH' && defined $row->{$k};
		}
		push @head, $item;
	}
	if ($anticipatory->{'on'}) {
		# The person's own say over the head: an app they excluded leaves it, and
		# one they included joins the front even when the routine has not learned it.
		my ($kept, $included) = &clothesline_anticipation_apply(\@head, \%say);
		my @lead;
		foreach my $app ( @{$included} ) {
			next if $hidden{$app} || &app_hidden_now($app);
			my $item = $have{$app};
			unless ($item) {
				my $aset = &settings_grabber({ app => $app });
				$item = { name => $app, app => $app, formatted_name => &format_name($app), colour => $aset->{'colour'}, dark_colour => $aset->{'dark_colour'} };
			}
			push @lead, $item;
		}
		@head = (@lead, @{$kept});
		# The day's own list wins when the person curated this day in the
		# anticipatory settings: it is those pills, in their order, but the head
		# still advances through them. The same sequence call subtracts a step
		# already taken, keeps the wave limit, and leaves a hand-added pill in
		# place, so a planned day does not freeze while the person takes it. A
		# press told to reuse the head keeps the list already hung.
		my $day = $anticipatory->{'days'}{$today};
		my ($day_apps, $day_sections) = (undef, {});
		if (ref $day eq 'ARRAY') { $day_apps = $day; }
		elsif (ref $day eq 'HASH' && ref $day->{'apps'} eq 'ARRAY') {
			$day_apps = $day->{'apps'};
			$day_sections = $day->{'sections'} if ref $day->{'sections'} eq 'HASH';
		}
		# A curated day is the person's own list, rebuilt or reused.
		$curated_day = 1 if $day_apps;
		if ($day_apps && !$reused && $daily) {
			my (@apps, @waves, @keep);
			my %once;
			foreach my $app ( @{$day_apps} ) {
				next unless defined $app && length $app;
				next if $once{$app}++;
				next if $hidden{$app} || &app_hidden_now($app);
				# the routine the person put it in is where the rail draws its own
				# divider, so a curated day keeps the sections it was written in
				my $section = $day_sections->{$app};
				my $wave = (defined $section && $section =~ /^w(\d+)$/) ? (0 + $1) : 0;
				push @keep, $app if defined $section && $section eq 'more';
				push @apps, $app;
				push @waves, $wave;
			}
			my $curated = &clothesline_sequence_anticipate($daily, $server_time,
				limit => 40,
				sequence => \@apps,
				waves => \@waves,
				keep => \@keep,
				force_due => 1,
				next_wave => ($anticipatory->{'next_wave'} ? 1 : 0));
			$head_source = 'curated';
			$head_wave = $curated->{'current_wave'};
			my $curated_list = $curated->{'list'} || [];
			# A step started again after the routine had already taken it is
			# subtracted as done and has no occurrence left in the curated list;
			# put the running step at the head anyway, where the routine usually
			# stops it, so the pill in hand is never left in the tail.
			my $curated_running = ($daily->{'current'} && $daily->{'current'}{'running'}) ? $daily->{'current'}{'running'} : undef;
			if (defined $curated_running && length $curated_running && !grep { $_->{'app'} eq $curated_running } @{$curated_list}) {
				unshift @{$curated_list}, { app => $curated_running, wave => ($curated->{'current_wave'} || 0) };
			}
			my @manual;
			foreach my $row ( @{$curated_list} ) {
				my $app = $row->{'app'};
				next unless defined $app && length $app;
				my $item = $have{$app};
				unless ($item) {
					my $aset = &settings_grabber({ app => $app });
					$item = { name => $app, app => $app, formatted_name => &format_name($app), colour => $aset->{'colour'}, dark_colour => $aset->{'dark_colour'} };
				}
				$item->{'wave'} = $row->{'wave'};
				push @manual, $item;
			}
			@head = @manual;
		}
	}
	# The rail shows only as many anticipatory pills as are still turning into
	# appointments. The first judged position below the helpful bar ends the
	# head there; its pills fall back to the alphabetical rest (or off the line
	# when they do not belong at this hour). A day the person curated is their
	# own list and is left whole.
	if ($anticipatory->{'on'} && @head && !$curated_day) {
		my $reach = &clothesline_head_reach();
		@head = @{ &clothesline_head_keep(\@head, $reach, $head_wave) };
	}
	# The rail draws its divider where the anticipatory steps end and the
	# alphabetical rest begins.
	foreach my $item ( @head ) { $item->{'head'} = 1; }
	@{$returner} = @{ &clothesline_line_order(\@head, $returner) };
	# A machine behind the newest step must not record a head the House has
	# already moved past: the exposure that counts is the one the fresh head
	# showed. This also keeps the line itself from being overwritten below.
	my $head_fresh = eval { decode_json(&clothesline_house_setting('__president', 'clothesline_meta') || '') } || {};
	return 0 if &clothesline_head_stale($head_fresh, $local_last, $server_time);
	# The exposure half of the opens telemetry: the head that was just hung, with
	# its waves and the day it was read from. The helper is telemetry-only and
	# writes only when the head changes; a failure never blocks the rail.
	eval {
		my $day_start = (ref $daily eq 'HASH') ? ($daily->{'current'}{'start'} // $daily->{'day'}{'start'}) : undef;
		my $profile = (ref $daily eq 'HASH' && ref $daily->{'day'} eq 'HASH') ? $daily->{'day'}{'profile'} : undef;
		my $pause = (ref $daily eq 'HASH') ? $daily->{'pause'} : undef;
		my $hostname = eval { &machine_hostname() } || '';
		&clothesline_hang_record({
			head => $returner,
			current_wave => $head_wave,
			day_start => $day_start,
			profile => $profile,
			pause => $pause,
			source => $head_source,
			device_id => $device,
			hostname => $hostname,
		});
	};
	&subs::subprocessor(sub {
		my %done;
		foreach my $clothes ( @{$returner} ) {
			my $app = &subs::unformat_name($clothes->{'app'});
			next if $done{$app}++;
			&Manager::centre_view_grabber({ app => $app, timestamp => &subs::rightNow() });
		}
	}, { name => 'clothesline centreview cacher' });
	my $jreturner = encode_json $returner;
	# Re-read the freshness marker after the scan: another machine may have hung
	# a head from a later step while this one was reading. A machine that has not
	# caught up leaves that head and its own line alone rather than replacing
	# them with an older view.
	my $fresh_meta = eval { decode_json(&clothesline_house_setting('__president', 'clothesline_meta') || '') } || {};
	return 0 if &clothesline_head_stale($fresh_meta, $local_last, $server_time);
	# The rail is a cache of the line and belongs to the House too, so a device
	# whose clothesline utility is off still reads the line another machine hung.
	# Skip an identical write: this runs every five minutes and a changed stamp
	# would be nothing but churn.
	my $previous = eval { &setting_grabber({ app => '__president', setting => 'clothesline', device => 'all' }) };
	unless (defined $previous && $previous eq $jreturner) {
		&setting_setter({ app => '__president', setting => 'clothesline', value => $jreturner, device => 'all' });
	}
	# The marker the next hang compares against. It moves when the person takes a
	# step or the routine moves to another wave, not on every poll.
	my $meta_last = defined $local_last ? $local_last : 0;
	my $meta_wave = defined $head_wave && $head_wave =~ /^\d+$/ ? 0 + $head_wave : 0;
	my $meta_day = defined $today ? $today : '';
	my $meta_moved = !defined $fresh_meta->{'last_step'}
		|| $meta_last > ($fresh_meta->{'last_step'} || 0)
		|| (($fresh_meta->{'current_wave'} // '') ne $meta_wave)
		|| (($fresh_meta->{'day'} // '') ne $meta_day)
		|| $head_rebuilt;
	if ($meta_moved) {
		&setting_setter({
			app => '__president',
			setting => 'clothesline_meta',
			value => encode_json({
				last_step => $meta_last,
				at => $server_time,
				current_wave => $meta_wave,
				day => $meta_day,
				device => (defined $device ? $device : ''),
			}),
			device => 'all',
		});
	}
	return 0;

}

# The learned head the rail hangs, built from a routine scan: the sequence's
# next steps, a learned habit that is due, and the predictor's re-rank, all
# trimmed to the day's horizon and its night. The rail calls this with the live
# scan; the forecast calls it with a scan built from a future hour, so both
# heads come from the same rules. $scan carries the day's apps and where the
# person stands; %opt: line (the tail now), say, next_wave, model (a test's).
sub clothesline_head_build {
	my ($scan, $server_time, %opt) = @_;
	$scan = {} unless ref $scan eq 'HASH';
	$server_time = &rightNow() unless defined $server_time && $server_time =~ /^\d+$/;
	# The head's clock is the house clock: the wave parts, the horizon and the
	# night guard are the person's day, not the worker's zone.
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my $line = ref $opt{'line'} eq 'ARRAY' ? $opt{'line'} : [];
	my $say = ref $opt{'say'} eq 'HASH' ? $opt{'say'} : {};
	my $next_wave = $opt{'next_wave'} ? 1 : 0;
	my %model = (ref $opt{'model'} eq 'HASH' ? (model => $opt{'model'}) : ());
	# The occurrence head first: the next due occurrences of the training days,
	# each scored by how often its slot is kept, how near its usual minute it
	# sits in elapsed, clock and gap-since-last frames, and what follows the
	# last step. A step taken twice a day offers its second occurrence; a step
	# taken early does not drag the day forward. When the training days teach
	# no slot twice (a fresh house, a synthetic scan) the sequence path below
	# stands as it did.
	my $occ = eval { &clothesline_occurrence_head($scan, $server_time, limit => 40,
		horizon => ($next_wave ? (240 * 60 * 1000) : (90 * 60 * 1000))) } || {};
	if (ref $occ->{'list'} eq 'ARRAY' && @{ $occ->{'list'} }) {
		my $rows = &clothesline_rail_filter_rows($occ->{'list'}, $scan);
		my $running_occ = ($scan->{'current'} && $scan->{'current'}{'running'}) ? $scan->{'current'}{'running'} : undef;
		if (defined $running_occ && length $running_occ && !grep { $_->{'app'} eq $running_occ } @{$rows}) {
			unshift @{$rows}, { app => $running_occ, wave => ($occ->{'current_wave'} || 0), sub => $occ->{'current_subwave'} };
		}
		$rows = &clothesline_head_horizon($rows, $scan, $server_time, $say, $occ->{'current_wave'}, $occ->{'current_subwave'});
		$rows = &clothesline_night_guard($rows, $scan, $server_time, $say);
		$restore->() if $restore;
		return { head => $rows, wave => ($occ->{'current_wave'} || 0),
			subwave => (defined $occ->{'current_subwave'} ? $occ->{'current_subwave'} : 0), list => $rows };
	}
	# Every app's days and the order the day runs in. The appointment scan reads
	# only the steps the person starts and stops themselves, so a task or a
	# default option does not teach the line a routine of its own.
	my $anticipation = &clothesline_sequence_anticipate($scan, $server_time, limit => 40, next_wave => $next_wave);
	my $current_wave = $anticipation->{'current_wave'} || 0;
    my $current_subwave = defined $anticipation->{'current_subwave'} ? $anticipation->{'current_subwave'} : 0;
	my $head_rows = &clothesline_rail_filter_rows($anticipation->{'list'} || [], $scan);
	$anticipation->{'list'} = $head_rows;
	my $anticipated = &clothesline_anticipatory_habits($head_rows, $scan, rhythms_only => 1, skip_done => 1);
	# The line leads with the step the person is most likely to press next. The
	# transitions of their own recent days re-rank the head, and a learned habit
	# or a pill from the alphabetical rest is promoted when it is the likelier
	# next step. The rest of the routine keeps its order. A habit the clothesline
	# puts at another hour is not in the pool: the ranker may not pull the
	# evening's dinner into a midday head.
	my $pool = &clothesline_head_pool($head_rows, $scan, $line);
	my %pool_seen = map { $_->{'app'} => 1 } grep { ref $_ eq 'HASH' && defined $_->{'app'} } @{$pool};
	foreach my $item ( @{$line} ) {
		next unless ref $item eq 'HASH' && defined $item->{'app'} && length $item->{'app'};
		next if $pool_seen{$item->{'app'}}++;
		push @{$pool}, { app => $item->{'app'}, wave => ($current_wave || 0), sub => $current_subwave };
	}
	my $ranked = &clothesline_next_step_order($scan, $server_time, $pool, head => $anticipated, %model);
	my @leading;
	if (@{$ranked}) {
		my $top_n = scalar(@{$anticipated}) + 2;
		$top_n = 8 if $top_n > 8;
		my $last = $top_n - 1 > $#{$ranked} ? $#{$ranked} : $top_n - 1;
		@leading = @{$ranked}[0 .. $last];
	}
	my %leading = map { $_->{'app'} => 1 } @leading;
	push @leading, grep { !$leading{$_->{'app'}}++ } @{$anticipated};
	$anticipated = \@leading;
	# The anticipate step already sets a running step at the place the routine
	# usually stops it. Only a session the sequence does not name at all - one
	# started out of its order, or off its day - is put at the head here, so a
	# running app never falls off the line.
	my $running = ($scan->{'current'} && $scan->{'current'}{'running'}) ? $scan->{'current'}{'running'} : undef;
	if (defined $running && length $running && !grep { $_->{'app'} eq $running } @{$anticipated}) {
		unshift @{$anticipated}, { app => $running, wave => $current_wave, sub => $current_subwave };
	}
	# The sequence, the habits and the predictor each choose a pill; the last two
	# can name a later routine without the sequence's horizon, so the whole head is
	# read against the day once more. A running step and one the person included
	# are never trimmed.
	$anticipated = &clothesline_head_horizon($anticipated, $scan, $server_time, $say, $current_wave, $current_subwave);
	$anticipated = &clothesline_night_guard($anticipated, $scan, $server_time, $say);
	$restore->() if $restore;
	return { head => $anticipated, wave => $current_wave, subwave => $current_subwave, list => $anticipation->{'list'} || [] };
}

# The pills still inside the day's horizon. The sequence applies this to the
# next routine; the habits and the predictor can name a later routine without it,
# so the same rule is applied to the whole head. A pill whose learned hour is
# more than the horizon ahead of the day's elapsed time waits for its hour, so a
# night's sleep is not offered at nine because the evening finished early. A
# running step and one the person included are never trimmed.
sub clothesline_head_horizon {
	my ($anticipated, $daily, $now, $say, $current_wave, $current_subwave) = @_;
	$anticipated = [] unless ref $anticipated eq 'ARRAY';
	return $anticipated unless ref $daily eq 'HASH' && ref $daily->{'apps'} eq 'HASH';
	$now = &rightNow() unless defined $now && $now =~ /^\d+$/;
	$say = {} unless ref $say eq 'HASH';
	$current_wave = undef unless defined $current_wave && $current_wave =~ /^\d+$/;
    $current_subwave = undef unless defined $current_subwave && $current_subwave =~ /^\d+$/;
	my $start = (ref $daily->{'day'} eq 'HASH' && defined $daily->{'day'}{'start'}) ? $daily->{'day'}{'start'}
		: (ref $daily->{'current'} eq 'HASH' && defined $daily->{'current'}{'start'}) ? $daily->{'current'}{'start'} : undef;
	return $anticipated unless defined $start && $now >= $start;
	my $elapsed = $now - $start;
	my $horizon = 90 * 60 * 1000;
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my $start_hour = (localtime(int($start / 1000)))[2];
	$restore->() if $restore;
	return $anticipated unless defined $start_hour;
	my $running = ref $daily->{'running'} eq 'HASH' ? $daily->{'running'} : {};
	return [ grep {
		my $app = ref $_ eq 'HASH' ? $_->{'app'} : undef;
		my $keep = 0;
		if (defined $app && length $app) {
			my $wave = ref $_ eq 'HASH' && defined $_->{'wave'} && $_->{'wave'} =~ /^\d+$/ ? 0 + $_->{'wave'} : undef;
            my $sub = ref $_ eq 'HASH' && defined $_->{'sub'} && $_->{'sub'} =~ /^\d+$/ ? 0 + $_->{'sub'} : undef;
			if ($running->{$app} || ($say->{$app} || '') eq 'include' || $_->{'keep'}) { $keep = 1; }
			else {
				my $row = $daily->{'apps'}{$app};
				my $hour = (ref $_ eq 'HASH' && defined $_->{'hour'} && $_->{'hour'} =~ /^\d+$/) ? (0 + $_->{'hour'})
					: (ref $row eq 'HASH' ? $row->{'hour'} : undef);
				# An occurrence row knows its due minute since the day's start:
				# the integer hour alone inflates it (a 3am median reads as
				# the whole hour ahead), so the elapsed minute is the offset.
				if (ref $_ eq 'HASH' && defined $_->{'elapsed_min'} && $_->{'elapsed_min'} =~ /^\d+$/) {
					$keep = ((0 + $_->{'elapsed_min'}) * 60000) <= $elapsed + $horizon ? 1 : 0;
				}
				elsif (!defined $hour || $hour !~ /^\d+$/) { $keep = 1; }
				else {
					my $off = (($hour - $start_hour) % 24) * 3600000;
					$keep = $off <= $elapsed + $horizon ? 1 : 0;
				}
			}
		}
		$keep;
	} @{$anticipated} ];
}

# The head at a given house hour, read from the learned day's waves: the wave
# under way, the next wave's learned hour, how many minutes away it is, and
# whether the ninety-minute head would already carry it. This is the plain clock
# reading the person asks for (at nine, the night is two hours off), not the
# order-and-elapsed rule the rail itself runs.
sub clothesline_head_preview {
	my ($waves, $hour) = @_;
	$waves = [] unless ref $waves eq 'ARRAY';
	$hour = 21 unless defined $hour && $hour =~ /^\d+$/;
	my @w = sort { ($a->{'hour'} // 999) <=> ($b->{'hour'} // 999) }
		grep { ref $_ eq 'HASH' && defined $_->{'hour'} && $_->{'hour'} =~ /^\d+$/ } @{$waves};
	return undef unless @w;
	my ($current, $next);
	foreach my $w ( @w ) {
		if ($w->{'hour'} <= $hour) { $current = $w; }
		elsif (!$next) { $next = $w; }
	}
	$current ||= $w[0];
	my $in = defined $next ? (($next->{'hour'} - $hour) + 24) % 24 : undef;
	my $in_minutes = defined $in ? $in * 60 : undef;
	my $names = sub {
		my ($list) = @_;
		return [ map { ref $_ eq 'HASH' ? ($_->{'name'} || $_->{'app'}) : $_ } @{ $list || [] } ];
	};
	return {
		hour => 0 + $hour,
		label => &clothesline_hour_word($hour),
		wave => { key => $current->{'key'}, label => $current->{'label'}, hour => 0 + $current->{'hour'}, apps => $names->($current->{'apps'}) },
		($next ? (next => {
			key => $next->{'key'}, label => $next->{'label'}, hour => 0 + $next->{'hour'},
			in_minutes => $in_minutes, in_head => ($in_minutes <= 90 ? 1 : 0),
			apps => $names->($next->{'apps'}),
		}) : ()),
	};
}

# The house clock's parts in the panel's own words: a saved time slot ('9am',
# 'Sun', 'Nov') is picked against these. The box keeps UTC, so this one read
# adopts the house zone instead of trusting the worker's clock.
sub clothesline_slot_now {
	my ($server_time) = @_;
	my @slot;
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my $now = localtime($server_time / 1000);
	if (ref $now) {
		@slot = map { $now->[$_] } 0 .. 8;
		$slot[4] = $now->monname;
		$slot[5] = $now->[5] + 1900;
		$slot[6] = $now->wdayname;
	}
	$restore->() if $restore;
	return @slot;
}

# An app's own clothesline registration: at least one chosen time slot. A
# running session hangs in the tail only for an app that has one; a budget is
# a different kind of registration and does not keep a running app up.
sub clothesline_registered {
	my ($cl) = @_;
	return 0 unless ref $cl eq 'HASH';
	my $slots = $cl->{'time_plinko'};
	if (ref $slots eq 'HASH') {
		foreach my $chosen ( values %{$slots} ) {
			return 1 if ref $chosen eq 'ARRAY' && scalar @{$chosen};
		}
	}
	# a phrase the house read is a registration of its own, so a running app that
	# hangs by its words keeps its pill outside the hours the phrase names
	foreach my $rule ( @{ &clothesline_schedule_list($cl) } ) {
		next unless ref $rule eq 'HASH' && ref $rule->{'days'} eq 'HASH';
		return 1 if scalar keys %{ $rule->{'days'} };
	}
	return 0;
}

# Does an app's own clothesline registration wear at this moment? Every chosen
# time slot must match, and a slot reading `all` matches any value; an app with
# no time slots never hangs itself this way, though a budget below still can.
sub clothesline_slot_wears {
	my ($cl, $slot) = @_;
	return 0 unless ref $cl eq 'HASH' && ref $slot eq 'ARRAY';
	my $time_plinko = $cl->{'time_plinko'} || {};
	my $count = scalar keys %{$time_plinko};
	return 0 unless $count;
	my $matched = 0;
	foreach my $tp ( @{$gb::time_plinkos} ) {
		my $chosen = $time_plinko->{$tp->{'name'}};
		next unless ref $chosen eq 'ARRAY' && scalar @{$chosen};
		my $ft = $slot->[$tp->{'n'}];
		next unless defined $ft;
		if ($tp->{'name'} eq 'hour') {
			if ($ft == 0) { $ft = '12am'; }
			elsif ($ft >= 12) {
				$ft = 24 if $ft == 12;
				$ft = ($ft - 12) . 'pm';
			}
			else { $ft .= 'am'; }
		}
		$matched++ if grep { defined $_ && ($_ eq $ft || $_ eq 'all') } @{$chosen};
	}
	return $matched >= $count ? 1 : 0;
}

# Order the rail: the anticipatory steps keep the order they were learned in,
# and everything else follows alphabetically by its printed name. An app in the
# head is removed from the tail, so the line never carries the same pill twice.
sub clothesline_line_order {
	my ($head, $tail) = @_;
	$head = [] unless ref $head eq 'ARRAY';
	$tail = [] unless ref $tail eq 'ARRAY';
	my %head_app = map { $_->{'app'} => 1 } @{$head};
	my (%seen, @rest);
	foreach my $item ( sort {
			lc($a->{'formatted_name'} || '') cmp lc($b->{'formatted_name'} || '')
			|| ($a->{'app'} || '') cmp ($b->{'app'} || '')
		} grep { ref $_ eq 'HASH' && !$head_app{$_->{'app'}} } @{$tail} ) {
		next if $seen{$item->{'app'}}++;
		push @rest, $item;
	}
	return [ @{$head}, @rest ];
}

# ---- the anticipatory settings ---------------------------------------------
# The context menu's Settings dialog owns the head: whether it shows at all,
# whether the next routine rides along, whether a press recomputes it, and the
# per-day lists the person curated for this week. Every switch defaults on, so
# an install that never opened the dialog behaves exactly as it did.
sub clothesline_anticipatory_settings {
	# The head's switches and curated days are the House's: every machine reads
	# the same row, so a day planned on the phone is the day the laptop leads
	# with, and a machine whose clothesline utility is off still reads it.
	my $house = eval { &setting_grabber({ app => '__president', setting => 'clothesline_anticipatory', device => 'all' }) };
	my $s;
	if (defined $house && $house =~ /\S/) {
		$s = eval { decode_json $house } || {};
	}
	else {
		# Upgrade: the copies older builds kept per device are merged once into
		# the House row - the switches from the newest copy, and every day from
		# the newest copy that has it, so no curated day is lost.
		my $rows = eval { &db_query("select value, server_time from settings where setting = 'clothesline_anticipatory' and value is not null")->hashes } || [];
		my @parsed;
		foreach my $r ( @{$rows} ) {
			my $v = eval { decode_json $r->{'value'} } || {};
			next unless ref $v eq 'HASH';
			push @parsed, [ (0 + ($r->{'server_time'} || 0)), $v ];
		}
		@parsed = sort { $b->[0] <=> $a->[0] } @parsed;
		$s = {};
		if (@parsed) {
			my $newest = $parsed[0][1];
			foreach my $key ( qw/on next_wave on_reset/ ) {
				$s->{$key} = $newest->{$key} if defined $newest->{$key};
			}
			my %days;
			foreach my $p ( @parsed ) {
				my $d = $p->[1]{'days'};
				next unless ref $d eq 'HASH';
				foreach my $date ( keys %{$d} ) {
					next if exists $days{$date};
					$days{$date} = $d->{$date};
				}
			}
			$s->{'days'} = \%days;
			&setting_setter({ app => '__president', setting => 'clothesline_anticipatory', value => encode_json($s), device => 'all' });
		}
	}
	$s = {} unless ref $s eq 'HASH';
	foreach my $key ( qw/on next_wave on_reset/ ) { $s->{$key} = 1 unless defined $s->{$key}; }
	$s->{'days'} = {} unless ref $s->{'days'} eq 'HASH';
	return $s;
}

sub clothesline_anticipatory_save {
	my ($payload) = @_;
	return 0 unless ref $payload eq 'HASH';
	my $s = &clothesline_anticipatory_settings();
	foreach my $key ( qw/on next_wave on_reset/ ) {
		$s->{$key} = $payload->{$key} ? 1 : 0 if exists $payload->{$key};
	}
	$s->{'evaluation_auto'} = $payload->{'evaluation_auto'} ? 1 : 0 if exists $payload->{'evaluation_auto'};
	if (ref $payload->{'days'} eq 'HASH') {
		foreach my $date ( keys %{ $payload->{'days'} } ) {
			next unless $date =~ /^\d{4}-\d{2}-\d{2}$/;
			my $day = $payload->{'days'}{$date};
			if (!defined $day) { delete $s->{'days'}{$date}; next; }
			# A day is its pills in order; a pill the person put in a routine
			# outright also keeps that routine, which is what the dialog's section
			# picker stores. The older shape (a plain list) is still read.
			my ($list, $sections) = (undef, {});
			if (ref $day eq 'ARRAY') { $list = $day; }
			elsif (ref $day eq 'HASH' && ref $day->{'apps'} eq 'ARRAY') {
				$list = $day->{'apps'};
				$sections = $day->{'sections'} if ref $day->{'sections'} eq 'HASH';
			}
			next unless ref $list eq 'ARRAY';
			# A day the agent proposed is tagged so a later proposal can replace it,
			# while a day the person curated is never overwritten.
			my $source = (ref $day eq 'HASH' && ($day->{'source'} // '') eq 'agent') ? 'agent' : 'person';
			my %seen;
			my @keep = grep { defined $_ && length $_ && !$seen{$_}++ } map { "$_" } @{$list};
			my %kept;
			foreach my $app ( @keep ) {
				my $key = $sections->{$app};
				$kept{$app} = "$key" if defined $key && $key =~ /^(?:w\d+|more)$/;
			}
			$s->{'days'}{$date} = ($source eq 'agent' || %kept)
				? { apps => \@keep, (%kept ? (sections => \%kept) : ()), source => $source }
				: \@keep;
		}
	}
	&setting_setter({ app => '__president', setting => 'clothesline_anticipatory', value => encode_json($s), device => 'all' });
	return 1;
}

# The apps the dialog may put in a day: every app the appointment log knows,
# under its printed name, minus the ones the rail already keeps off the desk.
sub clothesline_anticipatory_apps {
	# Music plays are filed under the track's own name (account gallery, or
	# the older source music rows); a track is a play, not a pill the line
	# may offer. A built-in the house knows by name keeps its place.
	my %gallery_only;
	my $known_appts;
	{ no warnings 'once'; $known_appts = $gb::known_appts; }
	$known_appts = {} unless ref $known_appts eq 'HASH';
	my $gallery_rows = eval { &db_query("select distinct app from appointments where (account = 'gallery' or source = 'music') and app is not null and app != ''")->hashes } || [];
	foreach my $r ( @{$gallery_rows} ) {
		my $app = $r->{'app'};
		$gallery_only{$app} = 1 if defined $app && length $app && !$known_appts->{$app};
	}
	my $rows = eval { &db_query("select distinct app from appointments where app is not null and app != '' order by app")->hashes } || [];
	my %seen;
	my @apps;
	foreach my $r ( @{$rows} ) {
		my $app = $r->{'app'};
		next unless defined $app && length $app;
		next if $gallery_only{$app};
		next if $seen{$app}++;
		next if eval { &clothesline_app_off_line($app) || &app_private_now($app) };
		push @apps, { app => $app, name => &format_name($app) };
	}
	# an app with a clothesline setting but no appointment yet is still a pill
	my $clothes = eval { &db_query("select distinct app from settings where setting = 'clothesline' and app != ? and value is not null", '__president')->hashes } || [];
	foreach my $r ( @{$clothes} ) {
		my $app = &unformat_name($r->{'app'});
		next unless length $app && !$seen{$app}++;
		next if $gallery_only{$app};
		next if eval { &clothesline_app_off_line($app) || &app_private_now($app) };
		push @apps, { app => $app, name => &format_name($app) };
	}
	@apps = sort { lc($a->{'name'}) cmp lc($b->{'name'}) || $a->{'app'} cmp $b->{'app'} } @apps;
	return \@apps;
}

# The shape of the day, as the evaluation agent reads it: each wave and the hour
# it usually begins, the steps and their own hours, the head that is actually
# hung, the opens it earned over the last two weeks, and the heads the rail hung
# since. Small on purpose - the prompt is the bill - and public-only: a private
# app and a caller's number never enter it.
sub clothesline_evaluation_briefing {
	my ($now) = @_;
	$now = &rightNow() unless defined $now && $now =~ /^\d+$/;
	my $s = &clothesline_anticipatory_settings();
	my ($today_key, $hour, $minute) = &clothesline_house_day($now);
	my $week = eval { &clothesline_anticipatory_week($now) } || [];
	my ($today) = grep { ref $_ eq 'HASH' && $_->{'today'} } @{$week};
	$today ||= {};
	# The routine scan carries each app's learned hour, how many of the last
	# fourteen days it happened, and its rhythm; the week carries the waves.
	my $scan = eval { &clothesline_daily_hours($now) } || {};
	my $apps = (ref $scan->{'apps'} eq 'HASH') ? $scan->{'apps'} : {};
	my $app_brief = sub {
		my ($app) = @_;
		return undef unless defined $app && length $app;
		my $row = $apps->{$app};
		my %b = ( app => $app, name => &format_name($app) );
		if (ref $row eq 'HASH') {
			$b{'hour'} = 0 + $row->{'hour'} if defined $row->{'hour'} && $row->{'hour'} =~ /^\d+$/;
			$b{'recent_days'} = 0 + $row->{'recent_days'} if defined $row->{'recent_days'} && $row->{'recent_days'} =~ /^\d+$/;
			$b{'cadence'} = 0 + $row->{'cadence'} if defined $row->{'cadence'} && $row->{'cadence'} =~ /^\d+$/;
			$b{'due'} = 1 if $row->{'due'};
		}
		return \%b;
	};
	my @waves;
	foreach my $phase ( @{ $today->{'phases'} || [] } ) {
		next unless ref $phase eq 'HASH';
		my @pills = grep { defined } map { $app_brief->($_) } @{ $phase->{'apps'} || [] };
		push @waves, {
			key => $phase->{'key'},
			label => $phase->{'label'},
			(defined $phase->{'hour'} ? (hour => 0 + $phase->{'hour'}) : ()),
			apps => \@pills,
		};
	}
		my $preview = &clothesline_head_preview(\@waves, 21);
	my $night_hour = &clothesline_night_start($scan);
	my $bedtime = &clothesline_bedtime_apps($scan, $night_hour);
	$preview = &clothesline_night_preview($preview, $night_hour, $bedtime);
		# The person's own include/exclude, so the model does not propose against it.
		my %say_now;
		my $say_rows = eval { &db_query("select app, value from settings where setting = 'clothesline' and app != '__president' and value is not null")->hashes } || [];
		foreach my $r ( @{$say_rows} ) {
			next unless ref $r eq 'HASH' && defined $r->{'app'} && length $r->{'app'};
			my $cl = eval { decode_json($r->{'value'}) } || {};
			next unless ref $cl eq 'HASH';
			my $v = $cl->{'anticipatory'};
			$say_now{$r->{'app'}} = $v if defined $v && ($v eq 'include' || $v eq 'exclude');
		}
		# The next seven days from today, so a proposal always covers the week ahead
		# rather than the calendar week that may be mostly past.
		my @week_out;
		if (ref $week eq 'ARRAY' && @{$week}) {
			my ($wi) = grep { ref $week->[$_] eq 'HASH' && defined $week->[$_]{'key'} && $week->[$_]{'key'} eq $today_key } 0 .. $#{$week};
			$wi = 0 unless defined $wi;
			for my $n ( 0 .. 6 ) {
				my $d = $week->[ ($wi + $n) % scalar(@{$week}) ];
				next unless ref $d eq 'HASH';
				push @week_out, {
					key => $d->{'key'},
					label => $d->{'label'},
					today => ($n == 0 ? 1 : 0),
					curated => ($d->{'override'} ? 1 : 0),
					source => ($d->{'source'} || ''),
					learned => [ @{ (ref $d->{'learned'} eq 'ARRAY' ? $d->{'learned'} : []) } ],
					phases => [ map {
						{ key => $_->{'key'}, label => $_->{'label'}, (defined $_->{'hour'} ? (hour => 0 + $_->{'hour'}) : ()), apps => [ @{ $_->{'apps'} || [] } ] }
					} grep { ref $_ eq 'HASH' } @{ $d->{'learned_phases'} || [] } ],
					# the person's own list for the day, when they preprogrammed one
					(($d->{'override'} && ref $d->{'phases'} eq 'ARRAY')
						? (planned => [ map {
							{ key => $_->{'key'}, label => $_->{'label'}, (defined $_->{'hour'} ? (hour => 0 + $_->{'hour'}) : ()), apps => [ @{ $_->{'apps'} || [] } ] }
						} grep { ref $_ eq 'HASH' } @{ $d->{'phases'} } ])
						: ()),
				};
			}
		}
		# The head the rail actually hung, enriched with each pill's learned hour so a
	# wave offered early can be read against the hour it usually happens.
	my $hung = eval { decode_json(&clothesline_house_setting('__president', 'clothesline') || '') } || [];
	my @head;
	my $rank = 0;
	foreach my $item ( @{$hung} ) {
		next unless ref $item eq 'HASH' && $item->{'head'} && defined $item->{'app'} && length $item->{'app'};
		my $b = $app_brief->($item->{'app'}) || { app => $item->{'app'}, name => &format_name($item->{'app'}) };
		$b->{'rank'} = ++$rank;
		$b->{'wave'} = 0 + $item->{'wave'} if defined $item->{'wave'} && $item->{'wave'} =~ /^\d+$/;
		push @head, $b;
	}
	my $self = eval { &clothesline_self_test(14) } || {};
	my ($sh, $st) = (ref $self->{'head'} eq 'HASH' ? $self->{'head'} : {}, ref $self->{'tail'} eq 'HASH' ? $self->{'tail'} : {});
	my @ranks;
	foreach my $r ( @{ $self->{'ranks'} || [] } ) {
		next unless ref $r eq 'HASH';
		my @missed = map {
			{ app => $_->{'app'}, name => &format_name($_->{'app'}), taken => 0 + ($_->{'taken'} || 0), shown => 0 + ($_->{'shown'} || 0) }
		} grep { ref $_ eq 'HASH' && defined $_->{'app'} && ($_->{'shown'} || 0) > ($_->{'taken'} || 0) } @{ $r->{'apps'} || [] };
		splice(@missed, 4) if @missed > 4;
		push @ranks, {
			rank => 0 + ($r->{'rank'} || 0),
			shown => 0 + ($r->{'shown'} || 0),
			opens => 0 + ($r->{'opens'} || 0),
			(defined $r->{'shown_rate'} ? (shown_rate => 0 + $r->{'shown_rate'}) : ()),
			(defined $r->{'rate'} ? (rate => 0 + $r->{'rate'}) : ()),
			missed => \@missed,
		};
	}
	splice(@ranks, 8) if @ranks > 8;
	# The days ahead, routine by routine: the head each would hang, emulated in
	# the day's own order. A preprogrammed day is the person's list; the others
	# are learned. The briefing keeps one sample per named routine (the first of
	# the Morning, Midday, Afternoon, Evening and Night) and six pills, so a
	# review reads the shape without paying for every wave.
	my $forecast_raw = eval { &clothesline_anticipatory_forecast($now, days => 2) } || [];
	my @forecast;
	foreach my $d ( @{$forecast_raw} ) {
		next unless ref $d eq 'HASH';
		my (%seen, @routines);
		foreach my $r ( @{ $d->{'routines'} || [] } ) {
			next unless ref $r eq 'HASH';
			my $label = defined $r->{'label'} ? $r->{'label'} : '';
			next if $seen{$label}++;
			my @head = @{ ref $r->{'head'} eq 'ARRAY' ? $r->{'head'} : [] };
			splice(@head, 6) if @head > 6;
			push @routines, { at => ($r->{'at_text'} || ''), label => $label, head => \@head };
			last if @routines >= 5;
		}
		push @forecast, {
			key => $d->{'key'}, label => $d->{'label'},
			curated => ($d->{'curated'} ? 1 : 0),
			source => ($d->{'source'} || ''),
			routines => \@routines,
		};
	}
	my $hangs = eval {
		&db_query(
			"select timestamp, source, current_wave, wave_count, head from clothesline_hangs"
			. " where cast(timestamp as integer) >= ? order by cast(timestamp as integer) desc limit 12",
			$now - 7 * 86400000
		)->hashes;
	} || [];
	my @recent;
	foreach my $h ( @{$hangs} ) {
		next unless ref $h eq 'HASH';
		my $list = eval { decode_json($h->{'head'} || '') } || [];
		my @names = map { $_->{'app'} } grep { ref $_ eq 'HASH' && defined $_->{'app'} } @{$list};
		splice(@names, 12) if @names > 12;
		push @recent, {
			at => 0 + ($h->{'timestamp'} || 0),
			at_text => &clock_zone_text(0 + ($h->{'timestamp'} || 0), &clock_zone_house()),
			source => ($h->{'source'} || ''),
			wave => 0 + ($h->{'current_wave'} || 0),
			apps => \@names,
		};
	}
	return {
		now => { day => $today_key, hour => $hour, minute => $minute, text => &clock_zone_text($now, &clock_zone_house()) },
		settings => {
			on => ($s->{'on'} ? 1 : 0),
			next_wave => ($s->{'next_wave'} ? 1 : 0),
			on_reset => ($s->{'on_reset'} ? 1 : 0),
			curated_days => scalar keys %{ $s->{'days'} || {} },
			say => \%say_now,
		},
		today => {
			label => ($today->{'label'} || ''),
			curated => ($today->{'override'} ? 1 : 0),
			learned => [ @{ (ref $today->{'learned'} eq 'ARRAY' ? $today->{'learned'} : []) } ],
			waves => \@waves,
		},
		head => \@head,
		preview => $preview,
		week => \@week_out,
		forecast => \@forecast,
		self_test => {
			ok => ($self->{'ok'} ? 1 : 0),
			days => 0 + ($self->{'days'} || 0),
			total => 0 + ($self->{'total'} || 0),
			head => { opens => 0 + ($sh->{'opens'} || 0), taken => 0 + ($sh->{'taken'} || 0), (defined $sh->{'rate'} ? (rate => 0 + $sh->{'rate'}) : ()) },
			tail => { opens => 0 + ($st->{'opens'} || 0), taken => 0 + ($st->{'taken'} || 0), (defined $st->{'rate'} ? (rate => 0 + $st->{'rate'}) : ()) },
			reach => 0 + ($self->{'reach'} || 0),
			ranks => \@ranks,
		},
		recent_hangs => \@recent,
	};
}

# Keep a report to a hard word cap without losing its first line or its
# paragraphs. The Plan line is taken out before this runs, so a capped report
# still carries its proposal.
sub clothesline_trim_words {
	my ($text, $cap) = @_;
	$text = '' unless defined $text;
	$cap = 400 unless defined $cap && $cap =~ /^\d+$/ && $cap > 0;
	my @lines = split /\n/, $text, -1;
	my $words = 0;
	my @out;
	foreach my $line ( @lines ) {
		if ($line !~ /\S/) { push @out, $line; next; }
		my @w = split /\s+/, $line;
		if ($words + scalar(@w) > $cap) {
			my $take = $cap - $words;
			push @out, join(' ', @w[0 .. $take - 1]) . '...' if $take > 0;
			$words = $cap;
			last;
		}
		push @out, $line;
		$words += scalar(@w);
	}
	return join("\n", @out);
}

# The dialog's view of a report: a one-line brief is shown whole, because
# evaluation_report_pieces shortens a headline for the accordion and a brief
# report has no body to carry the rest. A longer report keeps its headline and
# body.
sub clothesline_report_show {
	my ($report) = @_;
	$report = {} unless ref $report eq 'HASH';
	my $pieces = &evaluation_report_pieces($report);
	my $body = join '', map { defined $_->{'text'} ? $_->{'text'} : '' } @{ $pieces->{'chunks'} || [] };
	my $headline = length($body) ? ($pieces->{'headline'} || '') : ($report->{'text'} || '');
	return { headline => $headline, body => $body };
}

# The evaluation run for the rail. The report is what the Intelligence app and
# the clothesline settings show; the head is not touched here. It reads the
# learned shape and the hung head, sends them with a shape-first prompt, and
# banks the answer the way every other scope banks its report, so the same
# worker, cadence, ledger and catch-up carry it.
sub clothesline_evaluation_agent {
	my ($period) = @_;
	my $model_settings = &settings_grabber({ app => 'mail', settings => [ 'eval_assistant' ] });
	my $model = $model_settings->{'eval_assistant'};
	my $now = &rightNow();
	my $zone = &clock_zone_house();
	my $now_text = &clock_zone_text($now, $zone);
	my $briefing = &clothesline_evaluation_briefing($now);
	my $depth = ((&setting_grabber({ app => '__clothesline', setting => 'evaluation_depth' }) || '') eq 'full') ? 'full' : 'brief';
	my $system = 'You are the clothesline reviewer of JawnOS, a house that logs its life as timed appointments. The clothesline is a rail along the top of the desktop that leads with the next steps of the person\'s routine, grouped into waves (morning, midday, afternoon, evening, night). Each wave is learned from the hours its pills usually happen. The rail reads the day by the order the person takes it, not by the clock, so a wave can arrive early when the person finishes the one before it sooner than usual. The head leads with the routine under way and may carry the next one only when its first steps fall within the next ninety minutes, so a wave whose first step is hours away belongs in the tail, not the head. A briefing follows: now is the house clock; today.waves lists each wave with its learned hour and its steps, each with its own learned hour, recent_days (how many of the last fourteen days it happened) and cadence (the rhythm in days, 1 for a daily step); head is the pills actually hung now, in rank order, each with its wave and learned hour; the 9pm preview is a separate clock check, not the current head; self_test is the last two weeks of pill opens - head and tail opens and taken, the reach the extra positions the self-test keeps (the routine under way keeps its own steps, so the head can be longer than the reach), and per-position shown/opens/rate with the apps that were shown and not taken; recent_hangs is the heads the rail hung over the last week, newest first; week is the next seven days from today, each with its key, label, curated (the person preprogrammed the day), source, learned pills and their learned sections, and planned - the person\'s own pills and routines for a preprogrammed day; forecast is the next two days routine by routine, each with the hour it starts and the head the rail would hang then, emulated in the day\'s own order (the routines before that hour taken, the rest not), so read it to judge a planned day before it happens; preview is the head at 9pm on the clock: the wave under way and the next wave and its learned hour, how many minutes away it is, and whether the ninety-minute head would already carry it; settings carries the head switches and say, the apps the person already set to include or exclude by hand, which you must not propose against. Use only the numbers given. The house\'s time zone is ' . $zone . '; it is ' . $now_text . ' there now. When you name an hour, write it in ' . $zone . ', never UTC. Timestamps in the briefing are epoch milliseconds (an absolute UTC instant); do not infer the zone from the model host, browser or provider location.';
	my $instructions = $depth eq 'brief'
		? 'Write one line only - a headline, at most twenty words, no label and no headings - saying what the head holds at the current house time (now) and whether it sits at its learned hours or a wave is early or late; then the 9pm preview as a separate clock check: which pills it would show at nine and when the next routine begins. If the head shows fewer pills than the routine, say whether the self-test reach trimmed it or a routine is split across waves; if it is split, propose a day that keeps its steps together. If the current head or the 9pm preview shows a Night pill (Sleep, Bed, Toothbrushing) while the Night routine begins later, propose a day that moves that pill into the Night wave. If forecast shows a preprogrammed day whose head at one of its routines is wrong, make that the point. Keep the whole answer under 120 words. If the shape needs a change, end with one line: Plan: {"days":{"YYYY-MM-DD":{"apps":["app","app"],"sections":{"app":"w0"}}},"say":{"app":"include"},"note":"..."} - the full list per day, in order, copied from the learned day and changed only where the shape is wrong, using only the day keys and apps in the briefing. If no change is needed, end with: Plan: none. Use say only for an app the person has not set by hand (settings.say names those); a pill the self-test shows repeatedly as shown but not taken is a candidate to exclude. Write nothing after the Plan line.'
		: 'Begin with a single headline line - at most twenty words, no label - that names the shape of the day: whether the waves are arriving in their usual hours or one has drifted, or that the shape held. Then a blank line. Then answer under exactly three headings: Shape, Drift, Predictions. Under Shape start with the head at the current house time (now): the pills actually hung, their waves and learned hours, and whether they sit at their learned hours. Then walk today\'s waves in order, giving each wave\'s learned hour and its first step, and say whether the day\'s order still matches the hours. Give the 9pm preview the briefing carries: which pills the head would show at nine, and when the next routine begins; if the next routine is more than ninety minutes away, say it is not in the head. Under Drift compare the head and the recent hangs against those hours: name every pill offered before its wave\'s usual hour (for example, a night\'s sleep offered at 9pm when it usually begins after 11pm), give the pill, the hour it was offered and the hour it usually happens, and say whether the learned hour is wrong or the order brought the wave forward. If none drifted, say so. Under Predictions give two or three concrete, falsifiable things to watch in the coming week, and read the forecast for the next two days: for each preprogrammed day (week.curated and week.planned), say whether each routine would hang its own pills at its hour, and name any routine that would open with a pill from another routine or drop one the person planned. If the head is short, say whether the self-test reach trimmed it or a routine is split across several waves with the same hour; if it is the split, propose a day that keeps those steps together; if the current head or the 9pm preview shows a Night pill while the Night routine begins later, propose a day that moves it into the Night wave. Keep the whole answer under 400 words; the Plan line is outside that count. Plain text. If the shape needs a change, end with one line: Plan: {"days":{"YYYY-MM-DD":{"apps":["app","app"],"sections":{"app":"w0"}}},"say":{"app":"include"},"note":"the night was moved later"} - the full list per day, in order, copied from the learned day and changed only where the shape is wrong, using only the day keys and apps in the briefing. If no change is needed, end with: Plan: none. Use say only for an app the person has not set by hand (settings.say names those): include joins the head and exclude leaves it to the tail; a pill the self-test shows repeatedly as shown but not taken is a candidate to exclude. Write nothing after the Plan line.';
	my $user = $instructions . "\n\n" . encode_json($briefing);
	my $run = 'eval_' . md5_sum('__clothesline|' . $now . '|' . rand());
	my ($text, $error);
	if ($model && &evaluation_agent_ready()) {
		# This review is one line and a plan: no thinking budget, so the model
		# does not spend its output before it reaches the Plan line.
		($text, $error) = &evaluation_model_call_role('eval_assistant', $system, $user, 0, { app => '__clothesline', run => $run });
		# A model can spend its whole output on reasoning and return no text; one
		# plain retry gets the answer.
		if (!defined $text || $text !~ /\S/) {
			($text, $error) = &evaluation_model_call_role('eval_assistant', $system, $user, 0, { app => '__clothesline', run => $run });
		}
	}
	elsif ($model) {
		$error = 'no evaluation agent is reachable from this machine';
	}
	else {
		$error = 'no evaluation model is chosen - pick one in the mailbox configuration';
	}
	my ($tokens_in, $tokens_out) = (0, 0);
	my $spent = eval {
		&db_query(
			'select coalesce(sum(tokens_in), 0) as tokens_in, coalesce(sum(tokens_out), 0) as tokens_out from ai_spend where run = ?',
			$run,
		)->hash;
	};
	if (ref $spent eq 'HASH') {
		$tokens_in = ($spent->{'tokens_in'} || 0) + 0;
		$tokens_out = ($spent->{'tokens_out'} || 0) + 0;
	}
	my $machine = &setting_grabber({ app => 'me', setting => 'my_name' }) || '';
	# The model may end with a Plan line; it is not part of the prose. The plan is
	# validated before it is stored, and nothing touches the line unless the person
	# applies it or turned on the automatic apply.
	my ($prose, $plan) = &clothesline_evaluation_split_plan($text);
	$text = $prose if defined $prose && length $prose;
	my $cap = $depth eq 'brief' ? 120 : 400;
	$text = &clothesline_trim_words($text, $cap) if defined $text && length $text;
	my $proposal = $plan ? &clothesline_evaluation_proposal($plan, $briefing) : undef;
	my %proposal_summary;
	my $applied;
	if ($proposal) {
		&setting_setter({ app => '__clothesline', setting => 'clothesline_proposal', value => encode_json($proposal), device => 'all' });
		if (&clothesline_anticipatory_settings()->{'evaluation_auto'}) {
			$applied = &clothesline_proposal_apply($proposal) ? 1 : 0;
		}
		$proposal_summary{'proposal'} = {
			days => [ sort keys %{ $proposal->{'days'} } ],
			(defined $proposal->{'note'} ? (note => $proposal->{'note'}) : ()),
			(ref $proposal->{'say'} eq 'HASH' && scalar keys %{ $proposal->{'say'} } ? (say => { %{ $proposal->{'say'} } }) : ()),
		};
		$proposal_summary{'applied'} = $applied if defined $applied;
	}
	my $report = {
		text => $text || ('The evaluation could not run: ' . $error),
		model => $model,
		machine => $machine,
		timestamp => $now,
		run => $run,
		tokens_in => $tokens_in,
		tokens_out => $tokens_out,
		tokens => $tokens_in + $tokens_out,
		($error ? (error => $error) : ()),
		%proposal_summary,
	};
	# A run that could not reach the model must not erase the last report that
	# did; the failed text is still returned, but the house keeps the good report
	# until a run actually answers.
	my $previous = eval { &evaluation_report_for('__clothesline') } || {};
	if (!$error || $previous->{'error'} || !(($previous->{'text'} || '') =~ /\S/)) {
		eval { &cache_set({ app => '__clothesline', context => 'evaluation_report', warranty => '-1M' }, $report) };
		&setting_setter({ app => '__clothesline', setting => 'evaluation_report', value => encode_json($report) });
		my $headline = (&evaluation_report_pieces($report))->{'headline'};
		if (($headline || '') =~ /\S/) {
			my @heads = @{ (&evaluation_headline_list('__clothesline')) || [] };
			unshift @heads, { timestamp => $report->{'timestamp'}, headline => $headline };
			splice(@heads, 40) if @heads > 40;
			&setting_setter({ app => '__clothesline', setting => 'evaluation_headlines', value => encode_json(\@heads) });
		}
	}
	return $report;
}

# ---- the agent's proposal ---------------------------------------------------
# The agent may name a corrected day for any day in the week it was shown. The
# plan is a full list per day, copied from the learned day and changed only where
# the shape is wrong; it is validated against the apps the dialog may use and the
# days the briefing handed over, so a hallucinated name or a past day is dropped
# before it is ever stored. Nothing here changes the line until a person applies
# it, or turns on the automatic apply.
sub clothesline_evaluation_split_plan {
	my ($text) = @_;
	my $plan;
	my $prose = defined $text ? $text : '';
	if ($prose =~ /^\s*Plan:\s*(.*?)\s*$/mi) {
		my $raw = $1;
		$raw =~ s/^`+|`+$//g;
		$prose =~ s/^\s*Plan:.*$//mi;
		$prose =~ s/\s+\z//;
		$plan = eval { decode_json($raw) } if $raw !~ /^none\b/i;
	}
	return ($prose, $plan);
}

sub clothesline_evaluation_proposal {
	my ($plan, $briefing) = @_;
	return undef unless ref $plan eq 'HASH' && (ref $plan->{'days'} eq 'HASH' || ref $plan->{'say'} eq 'HASH');
	my $week = ref $briefing->{'week'} eq 'ARRAY' ? $briefing->{'week'} : [];
	my %day = map { $_->{'key'} => $_ } grep { ref $_ eq 'HASH' && defined $_->{'key'} } @{$week};
	return undef unless %day || ref $plan->{'say'} eq 'HASH';
	my $apps = &clothesline_anticipatory_apps();
	my %known = map { $_->{'app'} => 1 } grep { ref $_ eq 'HASH' } @{$apps};
	my %out;
		my $plan_days = ref $plan->{'days'} eq 'HASH' ? $plan->{'days'} : {};
	foreach my $key ( sort keys %{$plan_days} ) {
		next unless defined $key && $key =~ /^\d{4}-\d{2}-\d{2}$/ && $day{$key};
		my $raw = $plan->{'days'}{$key};
		next unless ref $raw eq 'HASH' && ref $raw->{'apps'} eq 'ARRAY';
		# the learned section each pill sits in, so a plan that names no section
		# still puts a pill where the day already keeps it
		my %default;
		foreach my $phase ( @{ $day{$key}{'phases'} || [] } ) {
			next unless ref $phase eq 'HASH' && defined $phase->{'key'};
			$default{$_} = $phase->{'key'} for @{ $phase->{'apps'} || [] };
		}
		my (%seen, @keep, %sections);
		foreach my $app ( @{ $raw->{'apps'} } ) {
			next unless defined $app && !ref $app && length $app && $known{$app} && !$seen{$app}++;
			my $section = ref $raw->{'sections'} eq 'HASH' ? $raw->{'sections'}{$app} : undef;
			$section = $default{$app} unless defined $section && $section =~ /^(?:w\d+|more)$/;
			push @keep, $app;
			$sections{$app} = $section if defined $section && $section =~ /^(?:w\d+|more)$/;
		}
		next unless @keep;
		$out{$key} = { apps => \@keep, (%sections ? (sections => \%sections) : ()), source => 'agent' };
	}
	my %say;
	if (ref $plan->{'say'} eq 'HASH') {
		foreach my $app ( sort keys %{ $plan->{'say'} } ) {
			next unless defined $app && !ref $app && length $app && $known{$app};
			my $v = $plan->{'say'}{$app};
			next unless defined $v && ($v eq 'include' || $v eq 'exclude');
			# The person's own include/exclude wins; the briefing names those so the
			# model does not propose against them, and the apply guards it again.
			next if ref $briefing->{'settings'} eq 'HASH' && ref $briefing->{'settings'}{'say'} eq 'HASH' && defined $briefing->{'settings'}{'say'}{$app};
			$say{$app} = $v;
		}
	}
	return undef unless %out || %say;
	my $note = $plan->{'note'};
	$note = substr("$note", 0, 500) if defined $note && length "$note" > 500;
	return {
		days => \%out,
		(%say ? (say => \%say) : ()),
		(defined $note && $note =~ /\S/ ? (note => "$note") : ()),
		timestamp => &rightNow(),
	};
}

sub clothesline_proposal_get {
	my $raw = eval { &clothesline_house_setting('__clothesline', 'clothesline_proposal') } || '';
	return {} unless $raw =~ /\S/;
	my $p = eval { decode_json($raw) };
	return (ref $p eq 'HASH' && ((ref $p->{'days'} eq 'HASH' && scalar keys %{ $p->{'days'} }) || (ref $p->{'say'} eq 'HASH' && scalar keys %{ $p->{'say'} }))) ? $p : {};
}

sub clothesline_proposal_dismiss {
	&setting_setter({ app => '__clothesline', setting => 'clothesline_proposal', value => '', device => 'all' });
	return 1;
}

sub clothesline_proposal_apply {
	my ($proposal) = @_;
	$proposal = &clothesline_proposal_get() unless ref $proposal eq 'HASH';
	return 0 unless ref $proposal eq 'HASH' && (ref $proposal->{'days'} eq 'HASH' || ref $proposal->{'say'} eq 'HASH');
	my $s = &clothesline_anticipatory_settings();
	my ($today) = &clothesline_house_day();
	my $apps = &clothesline_anticipatory_apps();
	my %known = map { $_->{'app'} => 1 } grep { ref $_ eq 'HASH' } @{$apps};
	my %payload;
		my $prop_days = ref $proposal->{'days'} eq 'HASH' ? $proposal->{'days'} : {};
	foreach my $key ( sort keys %{$prop_days} ) {
		next unless defined $key && $key =~ /^\d{4}-\d{2}-\d{2}$/ && $key ge $today;
		my $existing = $s->{'days'}{$key};
		# A day the person curated themselves is never overwritten; only an agent
		# day (or an empty day) can take the new suggestion.
		next if ref $existing eq 'HASH' && ($existing->{'source'} // '') ne 'agent';
		next if ref $existing eq 'ARRAY';
		my $day = $proposal->{'days'}{$key};
		next unless ref $day eq 'HASH' && ref $day->{'apps'} eq 'ARRAY';
		my (%seen, @keep, %sections);
		foreach my $app ( @{ $day->{'apps'} } ) {
			next unless defined $app && !ref $app && length $app && $known{$app} && !$seen{$app}++;
			push @keep, $app;
			$sections{$app} = $day->{'sections'}{$app}
				if ref $day->{'sections'} eq 'HASH'
				&& defined $day->{'sections'}{$app}
				&& $day->{'sections'}{$app} =~ /^(?:w\d+|more)$/;
		}
		next unless @keep;
		$payload{$key} = { apps => \@keep, (%sections ? (sections => \%sections) : ()), source => 'agent' };
	}
	my $say = ref $proposal->{'say'} eq 'HASH' ? $proposal->{'say'} : {};
	my @say_applied;
	foreach my $app ( sort keys %{$say} ) {
		next unless defined $app && !ref $app && length $app && $known{$app};
		my $v = $say->{$app};
		next unless defined $v && ($v eq 'include' || $v eq 'exclude');
		my $cl = eval { decode_json(&clothesline_app_setting($app)) } || {};
		next unless ref $cl eq 'HASH';
		my $current = $cl->{'anticipatory'} || 'default';
		# The person's own include/exclude wins; the agent only sets a default.
		next unless $current eq 'default';
		$cl->{'anticipatory'} = $v;
		&setting_setter({ app => $app, setting => 'clothesline', value => encode_json($cl), device => 'all' });
		push @say_applied, $app;
	}
	return 0 unless %payload || @say_applied;
	&clothesline_anticipatory_save({ days => \%payload }) if %payload;
	&setting_setter({ app => '__clothesline', setting => 'clothesline_proposal', value => '', device => 'all' });
	&hang_to_dry();
	return 1;
}

# A person's Review now: one manual run of the rail's evaluation on the queue,
# not in the request. The job is the scheduled one, marked manual so a phone or
# tablet may start it and the vacation skip does not apply; the dialog polls the
# status route until the run record lands.
sub clothesline_review_now {
	my $key = 'eval:__clothesline';
	my $job = eval { &db_select('ai_jobs', undef, { job => $key })->hashes->[0] } || {};
	my $now = &rightNow();
	if ((($job->{'state'} || '') =~ /^(?:running|dispatched)$/) && (($job->{'at'} || 0) + 0) > $now - 15 * 60 * 1000) {
		return '';  # already running or waiting for its owner; the caller polls
	}
	if (!&evaluation_agent_ready()) {
		# A phone or tablet may still ask: hand the one-off to a ready server or
		# computer, the same way the scheduled dispatch does. The phone polls the
		# shared job row and the report syncs back.
		my $owner = eval { &evaluation_manual_assign($key) } || '';
		return '' if length $owner;
		return 'no evaluation agent is reachable from this machine';
	}
	my $ok = eval {
		&minion_grabber()->enqueue(
			'appointment_evaluation' => [ { app => '__clothesline', each_run => 1, manual => 1 } ],
			{ attempts => 2 },
		);
		1;
	};
	return $ok ? '' : 'the review could not be queued';
}

sub clothesline_review_status {
	my $key = 'eval:__clothesline';
	my $job = eval { &db_select('ai_jobs', undef, { job => $key })->hashes->[0] } || {};
	my $now = &rightNow();
	my $running = (($job->{'state'} || '') =~ /^(?:running|dispatched)$/ && (($job->{'at'} || 0) + 0) > $now - 15 * 60 * 1000) ? 1 : 0;
	my $runs = eval { decode_json(&setting_grabber({ app => '__clothesline', setting => 'evaluation_runs' }) || '') } || [];
	my $last = (ref $runs eq 'ARRAY' && ref $runs->[0] eq 'HASH') ? $runs->[0] : {};
	my $report = eval { &evaluation_report_for('__clothesline') } || {};
	return {
		ok => 1,
		running => $running,
		run => {
			timestamp => 0 + ($last->{'timestamp'} || 0),
			outcome => ($last->{'outcome'} || ''),
			note => ($last->{'note'} || ''),
			tokens => 0 + ($last->{'tokens'} || 0),
		},
		report => {
			timestamp => 0 + ($report->{'timestamp'} || 0),
			tokens => 0 + ($report->{'tokens'} || 0),
			model => ($report->{'model'} || ''),
		},
	};
}

# The newest run the rail has, so a poll can tell the run it started from one
# that was already there without comparing the browser's clock to the house's.
sub clothesline_review_mark {
	my $runs = eval { decode_json(&setting_grabber({ app => '__clothesline', setting => 'evaluation_runs' }) || '') } || [];
	my $last = (ref $runs eq 'ARRAY' && ref $runs->[0] eq 'HASH') ? $runs->[0] : {};
	return 0 + ($last->{'timestamp'} || 0);
}

# The current week, Monday first: the learned head for each day, and the
# person's own list where they curated one. The dialog walks these. A day is
# shown as the waves the routine keeps - the morning, the midday, the
# afternoon, the evening - so the whole day is there to curate, not only the
# wave the head happens to be on now.
sub clothesline_anticipatory_week {
	my ($now) = @_;
	$now = &rightNow() unless defined $now;
	my $s = &clothesline_anticipatory_settings();
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my @lt = localtime(int($now / 1000));
	my $today = &day_key($now);
	my $start = timelocal(0, 0, 0, $lt[3], $lt[4], $lt[5]) * 1000;
	my $monday = &calendar_shift($start, -(($lt[6] + 6) % 7), 'day');
	# The near two months are read once for the whole week: a scan a day would
	# read the same history seven times, and that read was the dialog's wait. The
	# sockets are read once for the same reason, and handed to every day, so the
	# days that were only inferred are marked by one sighting rather than seven.
	my $history = [ &clothesline_place_history($now) ];
	my $live = &clothesline_device_liveness($now);
	$live = undef unless ref $live eq 'HASH' && ref $live->{'devices'} eq 'HASH' && %{ $live->{'devices'} };
	my @week;
	for my $i ( 0 .. 6 ) {
		my $day_ms = &calendar_shift($monday, $i, 'day');
		my @d = localtime(int($day_ms / 1000));
		my $morning = timelocal(0, 0, 9, $d[3], $d[4], $d[5]) * 1000;
		my $key = &day_key($morning);
		my $daily = &clothesline_daily_hours($morning, history => $history, live => $live);
		# The whole day, not the head: every routine the day keeps, and every habit
		# the one day the routine was read from happened to leave out.
		# The whole day from the occurrence model: every slot the training
		# days kept, in the day's own order. The sequence walk stands by
		# when no slot qualifies (a fresh house).
		my $occ_week = &clothesline_occurrence_head($daily, $morning, limit => 400, all => 1);
		my $ant_list = (ref $occ_week->{'list'} eq 'ARRAY' && @{ $occ_week->{'list'} })
			? [ grep { ref $_ eq 'HASH' && defined $_->{'app'} && length $_->{'app'} } @{ $occ_week->{'list'} } ]
			: undef;
		my $ant = $ant_list ? { list => $ant_list, base => undef }
			: &clothesline_sequence_anticipate($daily, $morning, limit => 400, all_waves => 1);
		my @rows = $ant_list ? @{$ant_list}
			: @{ &clothesline_anticipatory_habits(
				[ grep { ref $_ eq 'HASH' && defined $_->{'app'} && length $_->{'app'} } @{ $ant->{'list'} || [] } ],
				$daily) };
		my @learned = map { $_->{'app'} } @rows;
		# A day the person curated is its own pills in their order, each in the
		# routine they put it in; the older shape (a plain list) still reads.
		my $day_value = $s->{'days'}{$key};
		my ($override, $sections) = (undef, {});
		if (ref $day_value eq 'ARRAY') { $override = $day_value; }
		elsif (ref $day_value eq 'HASH' && ref $day_value->{'apps'} eq 'ARRAY') {
			$override = $day_value->{'apps'};
			$sections = $day_value->{'sections'} if ref $day_value->{'sections'} eq 'HASH';
		}
		my $day_source = !defined $day_value ? '' : (ref $day_value eq 'HASH' && ($day_value->{'source'} // '') eq 'agent') ? 'agent' : 'person';
		# a day curated before the house kept an app private must not carry it now
		my @apps = grep { defined $_ && length $_ && !&clothesline_app_off_line($_) } ($override ? @{$override} : @learned);
		push @week, {
			key => $key,
			label => POSIX::strftime('%A, %B %d', @d),
			today => ($key eq $today ? 1 : 0),
			learned => \@learned,
			apps => \@apps,
			phases => &clothesline_anticipatory_phases(\@apps, \@rows, $daily, $sections, $ant->{'base'}),
			learned_phases => &clothesline_anticipatory_phases(\@learned, \@rows, $daily, undef, $ant->{'base'}),
			override => ($override ? 1 : 0),
			source => $day_source,
		};
	}
	$restore->() if $restore;
	return \@week;
}

# A day's pills grouped into the routines it runs, so the settings dialog can
# show the morning, the midday, the afternoon and the evening as their own
# sections. The section a pill sits in is the one the person put it in, else the
# one the routine learned it in, else the day's own last section - so a curated
# day never loses a pill. The sections are ordered by the time of day their
# pills usually happen, not by where the pauses happened to fall.
sub clothesline_anticipatory_phases {
	my ($list, $rows, $scan, $sections, $base_ms) = @_;
	$list = [] unless ref $list eq 'ARRAY';
	$rows = [] unless ref $rows eq 'ARRAY';
	$sections = {} unless ref $sections eq 'HASH';
	my $apps = (ref $scan eq 'HASH' && ref $scan->{'apps'} eq 'HASH') ? $scan->{'apps'} : {};
	my (%wave_of, %off_of);
	for my $r ( @{$rows} ) {
		next unless ref $r eq 'HASH' && defined $r->{'app'} && length $r->{'app'};
		$wave_of{$r->{'app'}} = $r->{'wave'} || 0 unless defined $wave_of{$r->{'app'}};
		$off_of{$r->{'app'}} = 0 + $r->{'off'}
			if defined $r->{'off'} && $r->{'off'} =~ /^\d+$/ && !defined $off_of{$r->{'app'}};
	}
		my $start_app = (ref $scan eq 'HASH' && defined $scan->{'start_app'}) ? $scan->{'start_app'} : 'wake_up';
	my $wake_hour = (ref $apps eq 'HASH' && ref $apps->{$start_app} eq 'HASH'
		&& defined $apps->{$start_app}{'hour'} && $apps->{$start_app}{'hour'} =~ /^\d+$/)
		? 0 + $apps->{$start_app}{'hour'} : undef;
	my (@phases, %slot);
	for my $app ( @{$list} ) {
		next unless defined $app && length $app;
		my $key = $sections->{$app};
		$key = (defined $wave_of{$app} ? 'w' . $wave_of{$app} : 'more')
			unless defined $key && length $key;
		unless ($slot{$key}) {
			$slot{$key} = { key => $key, wave => ($key =~ /^w(\d+)$/ ? (0 + $1) : 99), apps => [], hours => [] };
			push @phases, $slot{$key};
		}
		push @{$slot{$key}{'apps'}}, $app;
		my $hour;
		if (defined $base_ms && $base_ms =~ /^\d+$/ && defined $off_of{$app}) {
			# The routine's own clock time (the merged wave's canonical step),
			# so a day-part is named for when it happens, not for the mode hour
			# of the pills inside it.
			my @lt = localtime(int(($base_ms + $off_of{$app}) / 1000));
			$hour = $lt[2];
		}
		else {
			my $row = $apps->{$app};
			$hour = ref $row eq 'HASH' ? $row->{'hour'} : undef;
		}
		push @{$slot{$key}{'hours'}}, (0 + $hour) if defined $hour && $hour =~ /^\d+$/;
	}
	# The routine's hour is the hour most of its pills happen, not the first
	# one's: a single 2am step must not name a morning routine the night. A tie
	# goes to the earlier hour.
	for my $phase ( @phases ) {
		my %count;
		$count{$_}++ for @{$phase->{'hours'}};
		my $best = -1;
		foreach my $hour ( sort { $a <=> $b } keys %count ) {
			if ($count{$hour} > $best) { ($phase->{'hour'}, $best) = (0 + $hour, $count{$hour}); }
		}
		$phase->{'label'} = $phase->{'key'} eq 'more' ? 'Added' : &clothesline_anticipatory_wave_name($phase->{'hour'}, $wake_hour);
	}
	# the day runs from the morning into the small hours, so one in the morning
	# sorts after eleven at night rather than before the day it ends
	my $clock = sub {
		my $hour = shift;
		return 99 unless defined $hour;
		return $hour < 5 ? $hour + 24 : $hour;
	};
	return [ sort {
		$clock->($a->{'hour'}) <=> $clock->($b->{'hour'})
			|| $a->{'wave'} <=> $b->{'wave'}
			|| $a->{'key'} cmp $b->{'key'}
	} @phases ];
}

# One day's routines and the head each would hang, emulated in the day's own
# order: the routines before a moment are taken and the rest are not, and the
# same anticipate/rank/horizon the rail runs answers. A curated day is the
# person's own list, shown whole as the rail shows it. $day carries the phases,
# their start moments (ats), the day's sequence and, for a curated day, the
# times the sequence keeps. Nothing is written.
sub clothesline_forecast_day {
	my ($day, %opt) = @_;
	return undef unless ref $day eq 'HASH';
	my $phases = ref $day->{'phases'} eq 'ARRAY' ? $day->{'phases'} : [];
	my $ats = ref $day->{'ats'} eq 'ARRAY' ? $day->{'ats'} : [];
	my $scan = ref $day->{'scan'} eq 'HASH' ? $day->{'scan'} : {};
	my $start = $day->{'start'};
	my $seq = ref $day->{'seq'} eq 'ARRAY' ? $day->{'seq'} : [];
	my $waves = ref $day->{'waves'} eq 'ARRAY' ? $day->{'waves'} : [];
	my $times = ref $day->{'times'} eq 'ARRAY' ? $day->{'times'} : [];
	my $curated = $day->{'curated'} ? 1 : 0;
	return undef unless @{$phases} && @{$ats} >= @{$phases} && defined $start && $start =~ /^\d+$/;
	return undef if $curated && (!@{$seq} || @{$times} < @{$seq});
	my $say = ref $opt{'say'} eq 'HASH' ? $opt{'say'} : {};
	my $next_wave = $opt{'next_wave'} ? 1 : 0;
	my $line_at = sub {
		my ($at) = @_;
		if (ref $opt{'line_of'} eq 'CODE') {
			my $t = &{ $opt{'line_of'} }($at);
			return ref $t eq 'HASH' ? ($t->{'line'} || []) : (ref $t eq 'ARRAY' ? $t : []);
		}
		return ref $opt{'line'} eq 'ARRAY' ? $opt{'line'} : [];
	};
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my (@out, @done_order);
	for my $p ( 0 .. $#{$phases} ) {
		# The routines before this one are taken; this one has not started.
		my (%done, %done_ms);
		for my $q ( 0 .. $p - 1 ) {
			my $ms = $ats->[$q];
			foreach my $app ( @{ $phases->[$q]{'apps'} || [] } ) {
				next unless defined $app && length $app;
				$done{$app}++;
				push @{$done_ms{$app}}, $ms;
			}
		}
		my @last_two = @done_order ? @done_order[($#done_order > 0 ? $#done_order - 1 : 0) .. $#done_order] : ();
		my $synth = {
			%{$scan},
			sessions => ($curated ? [] : (ref $scan->{'sessions'} eq 'ARRAY' ? $scan->{'sessions'} : [])),
			done => \%done,
			done_ms => \%done_ms,
			last_two => \@last_two,
			day => { start => $start },
			current => { start => $start, running => undef },
		};
		my @head;
		if ($curated) {
			my $got = &clothesline_sequence_anticipate($synth, $ats->[$p],
				limit => 40, sequence => $seq, waves => $waves, times => $times,
				force_due => 1, next_wave => $next_wave);
			@head = map { $_->{'app'} } @{ $got->{'list'} || [] };
		}
		else {
			my $built = &clothesline_head_build($synth, $ats->[$p],
				line => &{$line_at}($ats->[$p]), say => $say, next_wave => $next_wave,
				(ref $opt{'model'} eq 'HASH' ? (model => $opt{'model'}) : ()));
			@head = map { $_->{'app'} } @{ $built->{'head'} || [] };
		}
		splice(@head, 8) if @head > 8;
		push @out, {
			key => $phases->[$p]{'key'},
			label => $phases->[$p]{'label'},
			hour => (defined $phases->[$p]{'hour'} ? 0 + $phases->[$p]{'hour'} : undef),
			at => 0 + $ats->[$p],
			at_text => POSIX::strftime('%H:%M', localtime($ats->[$p] / 1000)),
			head => \@head,
		};
		push @done_order, grep { defined $_ && length $_ } @{ $phases->[$p]{'apps'} || [] };
	}
	$restore->() if $restore;
	return { key => $day->{'key'}, label => $day->{'label'}, source => $day->{'source'}, curated => $curated, routines => \@out };
}

# The next days' heads, routine by routine: the learned day for every day and,
# where the person preprogrammed a day, their own list, each moment placed by
# that day's clock and answered by the rail's own build. The evaluation agent
# reads this to judge a planned day before it happens. $now, %opt: days (how
# many, 2 by default and 7 at most).
sub clothesline_anticipatory_forecast {
	my ($now, %opt) = @_;
	$now = &rightNow() unless defined $now && $now =~ /^\d+$/;
	my $days = (defined $opt{'days'} && $opt{'days'} =~ /^\d+$/ && $opt{'days'} > 0) ? 0 + $opt{'days'} : 2;
	$days = 7 if $days > 7;
	my $s = &clothesline_anticipatory_settings();
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my @lt = localtime(int($now / 1000));
	my $midnight = timelocal(0, 0, 0, $lt[3], $lt[4], $lt[5]) * 1000;
	my $tail_now = &clothesline_line_tail($now);
	my $say = $tail_now->{'say'};
	my $next_wave = $s->{'next_wave'} ? 1 : 0;
	my $model = $opt{'model'};
	my @out;
	for my $n ( 0 .. $days - 1 ) {
		my $mid = &calendar_shift($midnight, $n, 'day');
		my @mt = localtime(int($mid / 1000));
		my $morning = timelocal(0, 0, 9, $mt[3], $mt[4], $mt[5]) * 1000;
		my $key = &day_key($morning);
		my $scan = eval { &clothesline_daily_hours($morning) } || {};
		next unless ref $scan eq 'HASH';
		my $value = $s->{'days'}{$key};
		my ($apps, $sections);
		if (ref $value eq 'ARRAY') { $apps = $value; }
		elsif (ref $value eq 'HASH' && ref $value->{'apps'} eq 'ARRAY') {
			$apps = $value->{'apps'};
			$sections = ref $value->{'sections'} eq 'HASH' ? $value->{'sections'} : {};
		}
		my $curated = ref $apps eq 'ARRAY' && @{$apps} ? 1 : 0;
		my $source = !defined $value ? '' : (ref $value eq 'HASH' && ($value->{'source'} // '') eq 'agent') ? 'agent' : 'person';
		my $ant = &clothesline_sequence_anticipate($scan, $morning, limit => 400, all_waves => 1);
		my $rows = &clothesline_anticipatory_habits([ grep { defined $_ && length $_ } @{ $ant->{'list'} || [] } ], $scan);
		my ($phases, $seq, $waves, $times, $start, @ats);
		if ($curated) {
			my @keep = grep { defined $_ && length $_ && !&clothesline_app_off_line($_) } @{$apps};
			$phases = &clothesline_anticipatory_phases(\@keep, $rows, $scan, $sections || {});
			next unless ref $phases eq 'ARRAY' && @{$phases};
			# the day's own clock: each routine starts at its learned hour, and a
			# night after eleven is the next calendar morning
			my (@sq, @wv, @tm);
			my ($at0, $prev);
			for my $p ( 0 .. $#{$phases} ) {
				my $hour = (defined $phases->[$p]{'hour'} && $phases->[$p]{'hour'} =~ /^\d+$/) ? 0 + $phases->[$p]{'hour'} : 9;
				my $clock = $hour < 5 ? $hour + 24 : $hour;
				if (!defined $at0) { $at0 = $mid + $hour * 3600000; $prev = $clock; }
				else {
					my $adv = $clock - $prev;
					$adv += 24 if $adv <= 0 && $clock != $prev;
					$at0 += $adv * 3600000;
					$prev = $clock;
				}
				$ats[$p] = $at0;
				foreach my $app ( @{ $phases->[$p]{'apps'} || [] } ) {
					next unless defined $app && length $app;
					push @sq, $app;
					push @wv, $p;
					push @tm, $at0;
				}
			}
			next unless @sq;
			($seq, $waves, $times, $start) = (\@sq, \@wv, \@tm, $tm[0]);
		}
		else {
			my $wake_hour;
			if (ref $scan->{'apps'} eq 'HASH' && defined $scan->{'start_app'}) {
				my $wake_row = $scan->{'apps'}{ $scan->{'start_app'} };
				$wake_hour = 0 + $wake_row->{'hour'}
					if ref $wake_row eq 'HASH' && defined $wake_row->{'hour'} && $wake_row->{'hour'} =~ /^\d+$/;
			}
			my $canon = &clothesline_sequence_canonical($scan->{'sessions'}, $scan->{'start_app'}, undef,
				(defined $wake_hour ? (wake_hour => $wake_hour) : ()));
			next unless ref $canon eq 'HASH' && ref $canon->{'seq'} eq 'ARRAY' && @{ $canon->{'seq'} }
				&& ref $canon->{'times'} eq 'ARRAY' && @{ $canon->{'times'} };
			$seq = $canon->{'seq'};
			$waves = ref $canon->{'waves'} eq 'ARRAY' ? $canon->{'waves'} : [];
			my $ct = $canon->{'times'};
			my @c0 = localtime(int($ct->[0] / 1000));
			my $tod = $c0[2] * 3600 + $c0[1] * 60 + $c0[0];
			$start = $mid + $tod * 1000;
			# The learned day's own routines are its waves, one sample at each
			# wave's first step. The phases read the day's apps once each, which
			# is right for the dialog but collapses a step the day keeps twice
			# (the water and the vape), so the forecast reads the waves here.
			my %by_wave;
			for my $i ( 0 .. $#{$seq} ) {
				my $w = defined $waves->[$i] ? $waves->[$i] : 0;
				my $off = defined $ct->[$i] ? $ct->[$i] - $ct->[0] : 0;
				push @{ $by_wave{$w} }, { app => $seq->[$i], off => $off };
			}
			my @ph;
			for my $w ( sort { $a <=> $b } keys %by_wave ) {
				my $min = (sort { $a <=> $b } map { $_->{'off'} } @{ $by_wave{$w} })[0];
				my $at_ms = $start + (defined $min ? $min : 0);
				my @t = localtime(int($at_ms / 1000));
				$ats[scalar @ph] = $at_ms;
				push @ph, {
					key => 'w' . $w,
					label => &clothesline_anticipatory_wave_name($t[2]),
					hour => $t[2],
					apps => [ map { $_->{'app'} } @{ $by_wave{$w} } ],
				};
			}
			$phases = \@ph;
			next unless @{$phases};
		}
		my $day = {
			key => $key,
			label => POSIX::strftime('%A, %B %d', localtime($mid / 1000)),
			source => $source,
			curated => $curated,
			scan => $scan,
			phases => $phases,
			ats => \@ats,
			start => $start,
			seq => $seq,
			waves => $waves,
			times => $times,
		};
		my $fc = &clothesline_forecast_day($day,
			say => $say, next_wave => $next_wave,
			line_of => sub { &clothesline_line_tail($_[0]) },
			(defined $model ? (model => $model) : ()),
		);
		push @out, $fc if ref $fc eq 'HASH';
	}
	$restore->() if $restore;
	return \@out;
}

# The rail's high-evidence habit bar. Whole-day settings can still show a
# two-episode rhythm or a daily habit seen five of fourteen days; the rail
# head is stricter. Missing episode segmentation keeps the legacy cadence
# bar for older scans and focused unit fixtures; explicit low evidence fails.
sub clothesline_rail_periodic_ok {
    my ($row) = @_;
    return 0 unless ref $row eq 'HASH';
    my $cadence = (defined $row->{'rhythm_cadence'} && $row->{'rhythm_cadence'} > 0)
        ? $row->{'rhythm_cadence'} : $row->{'cadence'};
    return 0 unless defined $cadence && $cadence =~ /^\d+$/ && $cadence >= 5 && $cadence <= 31;
    return 0 if defined $row->{'due'} && !$row->{'due'};
    return 0 if defined $row->{'rhythm_fresh'} && !$row->{'rhythm_fresh'};
    my $episodes = $row->{'rhythm_episodes'};
    if (defined $episodes) {
        return 0 unless $episodes >= 4;
        return 0 unless $row->{'rhythm_regular'};
        my $confidence = defined $row->{'rhythm_confidence'} ? $row->{'rhythm_confidence'}
            : ($row->{'rhythm_regular'} ? 1 : 0);
        return 0 unless $confidence >= 0.8;
    }
    else {
        return 0 unless ($row->{'days'} || 0) >= 2;
    }
    return 1;
}

sub clothesline_rail_candidate_ok {
    my ($app, $row) = @_;
    return 1 unless ref $row eq 'HASH';
    my $cadence = defined $row->{'cadence'} ? (0 + $row->{'cadence'}) : 1;
    $cadence = 1 if $cadence < 1;
    my $rhythm_cadence = $row->{'rhythm_cadence'};
    # Periodic means the step's own cadence is weekly or slower. A daily
    # step whose episodes happen to gap eight days apart (bed, taken in
    # bursts) is a daily habit, judged by the recent-days bar below, not
    # by the rhythm confidence its episodes fail.
    my $periodic = $cadence >= 5
        && ((defined $rhythm_cadence && $rhythm_cadence >= 5)
            || (!defined $rhythm_cadence || $rhythm_cadence == 0));
    if ($periodic) {
        return &clothesline_rail_periodic_ok($row);
    }
    return 1 unless defined $row->{'recent_days'};
    my $expected = int(14 / $cadence);
    $expected = 1 if $expected < 1;
    my $confidence = (0 + $row->{'recent_days'}) / $expected;
    $confidence = 1 if $confidence > 1;
    return $confidence >= 0.8 ? 1 : 0;
}

sub clothesline_rail_filter_rows {
    my ($rows, $scan) = @_;
    $rows = [] unless ref $rows eq 'ARRAY';
    my $apps = (ref $scan eq 'HASH' && ref $scan->{'apps'} eq 'HASH') ? $scan->{'apps'} : {};
    return [ grep {
        my $item = $_;
        my $app = ref $item eq 'HASH' ? $item->{'app'} : undef;
        my $row = defined $app ? $apps->{$app} : undef;
        !defined $app || !ref $row || $item->{'keep'}
            || &clothesline_rail_candidate_ok($app, $row);
    } @{$rows} ];
}

# The habits one day's shape leaves out. The routine is read from the one day
# most like the others, so a step that happens most days but not on that day is
# invisible - the yogurt at noon the chosen day happened to miss. A daily habit
# is a step the person starts and stops themselves, due today, and seen on five
# of the last fourteen days. A weekly or monthly step is a rhythm instead: a
# cadence of five days or longer, due today, at least two separate episodes
# (consecutive days are one burst), whose gaps keep a steady multiple of the
# median cadence, not stale for its span, and recent enough for its cadence.
# Either is
# placed by its own hour, in the routine of the step it falls before, so the day
# still reads in its own order. A one-off is never a habit. A caller may ask for
# rhythms only (the rail's head), leaving the daily habits to the settings week
# that shows the whole learned day.
sub clothesline_anticipatory_habits {
	my ($rows, $scan, %opt) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	my $apps = (ref $scan eq 'HASH' && ref $scan->{'apps'} eq 'HASH') ? $scan->{'apps'} : {};
	my %have = map { $_->{'app'} => 1 } grep { ref $_ eq 'HASH' && defined $_->{'app'} } @{$rows};
	my @add;
	foreach my $app ( sort keys %{$apps} ) {
		next if $have{$app};
		my $row = $apps->{$app};
		next unless ref $row eq 'HASH';
		next unless $row->{'due'};
		next unless defined $row->{'hour'} && $row->{'hour'} =~ /^\d+$/;
		my $recent = $row->{'recent_days'} || 0;
		my $cadence = $row->{'cadence'} || 1;
		my $daily_habit = $recent >= 5;
		# A weekly or monthly rhythm is a cadence of five days or longer. An
		# every-other-day bathroom task is not the weekly/monthly step the line
		# was missing, and the rail asks for rhythms only so its head stays the
		# routine in hand rather than every habit the chosen day missed. The scan
		# keeps the rhythm evidence too: consecutive days are one burst episode,
		# the gaps between episodes must be a steady multiple of their median
		# cadence, and the rhythm must be recent enough for its span. A rare burst
		# (peameal bacon at dinner and the leftovers next day) fails that bar and
		# stays out of the head and the whole-day list.
		my $rhythm;
		if (defined $row->{'rhythm_cadence'}) {
			$rhythm = ($row->{'rhythm_cadence'} >= 5 && $row->{'rhythm_cadence'} <= 31
				&& ($row->{'rhythm_episodes'} || 0) >= 2
				&& $row->{'rhythm_regular'}
				&& (!defined $row->{'rhythm_fresh'} || $row->{'rhythm_fresh'})) ? 1 : 0;
		}
		else {
			$rhythm = $cadence >= 5 && ($row->{'days'} || 0) >= 2;
		}
		next unless $opt{'rhythms_only'} ? $rhythm : ($daily_habit || $rhythm);
		next if $opt{'rhythms_only'} && !&clothesline_rail_candidate_ok($app, $row);
		# the line is a public surface: a private app and a caller's number are not
		# habits, however often they happen
		next if &clothesline_app_off_line($app);
		# A habit that has reached its learned daily count is not a future step. The canonical
		# sequence subtracts its own done occurrences; a habit added here is absent
		# from that sequence, so a just-logged child option learned as a rare rhythm
		# would otherwise be re-offered for the rest of the evening. Whole-day callers
		# leave skip_done off.
		if ($opt{'skip_done'} && ref $scan->{'done'} eq 'HASH') {
				my $done_count = $scan->{'done'}{$app} || 0;
				my $expected_count = 0 + ($row->{'max_daily_count'} || 1);
				$expected_count = 1 if $expected_count < 1;
				next if $done_count >= $expected_count;
			}
		push @add, { app => $app, hour => (0 + $row->{'hour'}) };
	}
	return [ @{$rows} ] unless @add;
	my @out = @{$rows};
	foreach my $new ( sort { $a->{'hour'} <=> $b->{'hour'} || $a->{'app'} cmp $b->{'app'} } @add ) {
		# The step it happens beside, not the next one down the order: the day's
		# order can wander (a 2am step at its end), so a noon habit placed by the
		# first later hour landed in the evening. The nearest hour is the routine
		# it belongs to.
		my ($at, $best) = (scalar @out, undef);
		for my $i ( 0 .. $#out ) {
			my $row = $apps->{ $out[$i]{'app'} };
			my $hour = ref $row eq 'HASH' ? $row->{'hour'} : undef;
			next unless defined $hour && $hour =~ /^\d+$/;
			my $gap = abs((0 + $hour) - $new->{'hour'});
			# an equal gap goes to the routine the day reaches first, and the wave
			# number is that order
			my $wave = $out[$i]{'wave'} || 0;
			my $kept = ($at < scalar @out) ? ($out[$at]{'wave'} || 0) : 99;
			if (!defined $best || $gap < $best || ($gap == $best && $wave < $kept)) {
				($at, $best) = ($i, $gap);
			}
		}
		# A habit in the hour before another routine is that routine's run-up: the
		# eleven o'clock yogurt belongs with the noon lunch, not with the ten
		# o'clock steps it is numerically nearest. Between two routines, the one it
		# leads into wins.
		my $runup;
		for my $i ( 0 .. $#out ) {
			my $row = $apps->{ $out[$i]{'app'} };
			my $hour = ref $row eq 'HASH' ? $row->{'hour'} : undef;
			next unless defined $hour && $hour =~ /^\d+$/;
			next unless (0 + $hour) > $new->{'hour'} && ((0 + $hour) - $new->{'hour'}) <= 1;
			my $wave = $out[$i]{'wave'} || 0;
			my $key = [ (0 + $hour) - $new->{'hour'}, $wave, $i ];
			$runup = [ $key, $i ] if !$runup || ($key->[0] <=> $runup->[0][0]) < 0
				|| (($key->[0] <=> $runup->[0][0]) == 0 && (($key->[1] <=> $runup->[0][1]) < 0
					|| (($key->[1] <=> $runup->[0][1]) == 0 && ($key->[2] <=> $runup->[0][2]) < 0)));
		}
		$at = $runup->[1] if $runup;
		# a habit earlier than the step it sits beside goes before it
		my $wave = 0;
		if (@out) {
			my $row = $apps->{ $out[$at]{'app'} };
			my $hour = ref $row eq 'HASH' ? $row->{'hour'} : undef;
			$at++ if defined $hour && $hour =~ /^\d+$/ && (0 + $hour) < $new->{'hour'};
			$wave = $out[ $at < scalar @out ? $at : scalar @out - 1 ]{'wave'} || 0;
			# A habit well before the nearest later routine, with no run-up into it,
			# is a leftover of an already-finished earlier part of the day: an evening
			# dinner rhythm hours from the late-night list would otherwise be stamped
			# with the night wave and the reach/horizon could not place it back. Leave
			# it for its own reach; the whole-day forecast and settings week carry it
			# in the routine it belongs to. An imminent run-up (yogurt before lunch) and
			# a habit later than its anchor still place as before.
			if (!$runup && defined $best && $best > 2
				&& defined $hour && $hour =~ /^\d+$/ && (0 + $hour) > $new->{'hour'}) {
				next;
			}
		}
		my $sub = (@out && $at < scalar @out && defined $out[$at]{'sub'}) ? $out[$at]{'sub'} : undef;
        splice @out, $at, 0, { app => $new->{'app'}, wave => $wave, (defined $sub ? (sub => $sub) : ()) };
	}
	return \@out;
}

# The next-step predictor's candidate pool: the routine's own steps, plus the
# learned habits whose own hang is on the line now. The alphabetical rest is
# added after this, and the pool stays the routine and the habits that belong
# at this hour: a habit the clothesline puts at five o'clock is not the next
# step at one, however a rare transition points. $line is the apps whose hang
# wears now (the rail's own tail), so the ranker can promote a habit to the
# head but never past its registration.
sub clothesline_head_pool {
	my ($rows, $scan, $line) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	my $pool = &clothesline_anticipatory_habits($rows, $scan, skip_done => 1);
	my %in_head = map { $_->{'app'} => 1 } grep { ref $_ eq 'HASH' && defined $_->{'app'} } @{$rows};
	my %line_now;
	foreach my $item ( ref $line eq 'ARRAY' ? @{$line} : () ) {
		next unless ref $item eq 'HASH' && defined $item->{'app'} && length $item->{'app'};
		$line_now{ $item->{'app'} } = 1;
	}
	return [ grep {
		ref $_ eq 'HASH' && defined $_->{'app'} && length $_->{'app'}
			&& ($in_head{ $_->{'app'} } || $line_now{ $_->{'app'} })
	} @{$pool} ];
}

# The word a wave is called by, from the hour its first step usually happens.
# English here, so a test can name it; the dialog translates it.
sub clothesline_anticipatory_wave_name {
	my ($hour, $wake_hour) = @_;
	return 'Routine' unless defined $hour && $hour =~ /^\d+$/;
	$hour = 0 + $hour;
	my $pre_wake_night = defined $wake_hour && $wake_hour =~ /^\d+$/ && $wake_hour >= 5 && $wake_hour < 12
		&& $hour < 12 && $hour < (0 + $wake_hour);
	return 'Night' if $pre_wake_night;
	return 'Morning' if $hour >= 5 && $hour < 11;
	return 'Midday' if $hour >= 11 && $hour < 14;
	return 'Afternoon' if $hour >= 14 && $hour < 17;
	return 'Evening' if $hour >= 17 && $hour < 22;
	return 'Night';
}

# The person's own say over the anticipatory head. $say maps an app to its
# clothesline setting: 'exclude' takes it out of the learned sequence, 'include'
# names it for the front even when the routine has not learned it, and anything
# else (or no entry) is the routine's own decision. Returns the kept head and the
# included apps the head does not already carry, in name order.
sub clothesline_anticipation_apply {
	my ($head, $say) = @_;
	$head = [] unless ref $head eq 'ARRAY';
	$say = {} unless ref $say eq 'HASH';
	my @kept = grep { ($say->{$_->{'app'}} || '') ne 'exclude' } grep { ref $_ eq 'HASH' } @{$head};
	my %in = map { $_->{'app'} => 1 } @kept;
	my @included = grep { ($say->{$_} || '') eq 'include' && !$in{$_} } sort keys %{$say};
	return (\@kept, \@included);
}

# ---- a schedule written in words -------------------------------------------
# The editor's phrase is read by the Guide associate into the same recurrence
# plans the rest of the house already understands, then expanded here into the
# days (and hours) the rail can match without asking a model again.

# The house day, hour and minute a moment falls on. The box keeps UTC, so the rail
# reads the person's own clock, matching the time slots it already matches against.
sub clothesline_house_day {
	my ($now) = @_;
	$now = &rightNow() unless defined $now;
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my $key = &day_key($now);
	my @t = localtime(int($now / 1000));
	$restore->() if $restore;
	return ($key, defined $t[2] ? $t[2] + 0 : 0, defined $t[1] ? $t[1] + 0 : 0);
}

# '3pm' from the 24-hour clock, the same words the time-slot grid uses.
sub clothesline_hour_word {
	my $h = int(shift || 0);
	return '12am' if $h == 0;
	return (($h > 12 ? $h - 12 : $h) . ($h >= 12 ? 'pm' : 'am'));
}

# Every day the plan names, from the top of today onward, keyed YYYY-MM-DD, and
# the hours of the day it hangs. A plan is read from the day before today so
# today's own occurrence is included; a bounded plan stops at its own end.
sub clothesline_schedule_expand {
	my ($plan, $now) = @_;
	$now = &rightNow() unless defined $now;
	$plan = {} unless ref $plan eq 'HASH';
	my $plans = ref $plan->{'plans'} eq 'ARRAY' ? $plan->{'plans'} : [];
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my @lt = localtime(int($now / 1000));
	my $start = timelocal(0, 0, 0, $lt[3], $lt[4], $lt[5]) * 1000 - 1;
	my $horizon = &calendar_shift($start, 50, 'year');
	my (%days, $ask);
	foreach my $one ( @{$plans} ) {
		next unless ref $one eq 'HASH';
		my ($dates, $until, $why) = &recurrence_expand($one, $start, max => 500, default_until => $horizon);
		if (defined $why && length $why) { $ask = $why unless defined $ask && length $ask; next; }
		$days{ &day_key($_) } = 1 for @{$dates || []};
	}
	my @raw = ();
	if (ref $plan->{'hours'} eq 'ARRAY') { @raw = @{ $plan->{'hours'} }; }
	elsif (defined $plan->{'hours'} && $plan->{'hours'} =~ /^\s*\d+\s*$/) { @raw = ( $plan->{'hours'} ); }
	my %seen;
	my @hours = sort { $a <=> $b } grep { defined $_ && $_ =~ /^\s*\d+\s*$/ && $_ >= 0 && $_ <= 23 && !$seen{$_ + 0}++ } @raw;
	# a model that answers a span with its two ends ("9am to 12pm" -> 9 and 12)
	# means the hours between them; the end hour is the boundary, not covered
	@hours = ( $hours[0] .. $hours[1] - 1 ) if scalar(@hours) == 2 && $hours[1] - $hours[0] > 1;
	my @mraw = ();
	if (ref $plan->{'minutes'} eq 'ARRAY') { @mraw = @{ $plan->{'minutes'} }; }
	my %mseen;
	my @minutes = sort { $a <=> $b } grep { defined $_ && $_ =~ /^\s*\d+\s*$/ && $_ >= 0 && $_ <= 59 && !$mseen{$_ + 0}++ } @mraw;
	# a model that lists every minute is saying the whole hour, not a minute range
	@minutes = () if scalar(@minutes) == 60 && $minutes[0] == 0 && $minutes[-1] == 59;
	$restore->() if $restore;
	return { days => \%days, hours => \@hours, minutes => \@minutes, ask => ($ask || '') };
}

# The app's schedules, newest shape first. An app scheduled before a phrase could
# hold more than one is one schedule, read where it stands.
sub clothesline_schedule_list {
	my ($cl) = @_;
	return [] unless ref $cl eq 'HASH';
	return $cl->{'schedules'} if ref $cl->{'schedules'} eq 'ARRAY';
	return [ $cl->{'schedule_rule'} ] if ref $cl->{'schedule_rule'} eq 'HASH';
	return [];
}

# Does any of the app's phrases wear at this moment? A schedule's day must be one
# it names, and its hour and minute (when it named any) must be among them.
sub clothesline_schedule_wears {
	my ($cl, $now) = @_;
	my $list = &clothesline_schedule_list($cl);
	return 0 unless @{$list};
	my ($day, $hour, $minute) = &clothesline_house_day($now);
	foreach my $rule ( @{$list} ) {
		next unless ref $rule eq 'HASH';
		my $days = ref $rule->{'days'} eq 'HASH' ? $rule->{'days'} : {};
		next unless scalar keys %{$days} && $days->{$day};
		my @hours = @{ ref $rule->{'hours'} eq 'ARRAY' ? $rule->{'hours'} : [] };
		next if @hours && !grep { $_ =~ /^\d+$/ && $_ == $hour } @hours;
		my @minutes = @{ ref $rule->{'minutes'} eq 'ARRAY' ? $rule->{'minutes'} : [] };
		next if @minutes && !grep { $_ =~ /^\d+$/ && $_ == $minute } @minutes;
		return 1;
	}
	return 0;
}

# A phrase's days are a window: once its last day has passed, the plan is read
# again from today. A bounded plan (an explicit until) yields no days after its
# end and is left to expire, which is what the person asked for.
sub clothesline_schedule_renew {
	my ($cl, $now) = @_;
	my $list = &clothesline_schedule_list($cl);
	return 0 unless @{$list};
	my ($today) = &clothesline_house_day($now);
	my $changed = 0;
	foreach my $rule ( @{$list} ) {
		next unless ref $rule eq 'HASH' && ref $rule->{'plan'} eq 'HASH';
		my $days = ref $rule->{'days'} eq 'HASH' ? $rule->{'days'} : {};
		next unless scalar keys %{$days};
		my @keys = sort keys %{$days};
		next if $keys[-1] ge $today;
		my $fresh = &clothesline_schedule_expand($rule->{'plan'}, $now);
		next unless scalar keys %{ $fresh->{'days'} };
		$rule->{'days'} = $fresh->{'days'};
		$rule->{'refreshed'} = $now;
		$changed = 1;
	}
	return $changed;
}

# ---- reading a phrase without a model --------------------------------------
# The words name the recurrence, the part of the day and the horizon; the house's
# own recurrence plans carry the dates. The app's appointment history is never
# consulted, so a new app can be scheduled the first time it is asked. The Guide
# is asked only when a clause names nothing this reader knows.

my %clothesline_weekday_number = (
	sunday => 0, sun => 0, monday => 1, mon => 1, tuesday => 2, tue => 2, tues => 2,
	wednesday => 3, wed => 3, thursday => 4, thu => 4, thur => 4, thurs => 4,
	friday => 5, fri => 5, saturday => 6, sat => 6,
);
my @clothesline_weekday_short = qw(sun mon tue wed thu fri sat);
my @clothesline_month_name = qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec);
my %clothesline_month = (
	jan => 1, january => 1, feb => 2, february => 2, mar => 3, march => 3,
	apr => 4, april => 4, may => 5, jun => 6, june => 6, jul => 7, july => 7,
	aug => 8, august => 8, sep => 9, sept => 9, september => 9, oct => 10,
	october => 10, nov => 11, november => 11, dec => 12, december => 12,
);
my $clothesline_month_re = join '|', sort { length $b <=> length $a } keys %clothesline_month;
# The words a clause may leave behind and still be understood. Anything else - a
# foreign word, or one the reader has never met - sends the whole phrase to the
# Guide, which is the path that can read any language.
my %clothesline_stop_word = map { $_ => 1 } qw(
	the and or as well on at in of for from to until through every each my our me
	house whole all day days time times around about between first second half
	hour hours minute minutes a an is it this that then when while during plus
);

# The hours a named part of the day covers. `night` wraps midnight, so it is a
# set, not a range. `dinner` and `supper` are the house's early evening.
sub clothesline_day_part {
	my $name = lc(shift // '');
	$name =~ s/\s*(?:time|hours?)\s*$//;
	my %part = (
		morning   => [ 6 .. 11 ],
		afternoon => [ 12 .. 16 ],
		evening   => [ 17 .. 20 ],
		dinner    => [ 17 .. 19 ],
		supper    => [ 17 .. 19 ],
		lunch     => [ 12, 13 ],
		breakfast => [ 7, 8, 9 ],
		noon      => [ 12 ],
		midnight  => [ 0 ],
		night     => [ 0 .. 4, 21 .. 23 ],
	);
	return $part{$name};
}

# The fixed dates the reader knows by name: lower-case name => [month, day].
sub clothesline_named_days {
	return {
		'christmas' => [12,25], 'christmas day' => [12,25],
		'boxing day' => [12,26],
		'valentines' => [2,14], 'valentines day' => [2,14], "valentine's day" => [2,14],
		'new years' => [1,1], 'new years day' => [1,1],
		'halloween' => [10,31],
		'canada day' => [7,1],
		'independence day' => [7,4],
		'remembrance day' => [11,11],
		'groundhog day' => [2,2],
		'april fools' => [4,1], 'april fools day' => [4,1],
		'st patricks day' => [3,17],
	};
}

# The house's own birthday, as [month, day].
sub clothesline_house_birthday {
	my ($now) = @_;
	$now = &rightNow() unless defined $now;
	my $born = eval { $config->{'birthday'} };
	return undef unless defined $born && $born =~ /\S/;
	# the config keeps a written date ("Jan. 1 2000 12pm"); its month and day
	# are all a yearly schedule needs
	if ($born =~ /($clothesline_month_re)\.?\s+(\d{1,2})(?:st|nd|rd|th)?/i) {
		my $m = $clothesline_month{lc $1};
		return [ $m, $2 + 0 ] if $m && $2 >= 1 && $2 <= 31;
	}
	my $ms = &resolve_when($born, $now);
	return undef unless defined $ms;
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my @t = localtime(int($ms / 1000));
	$restore->() if $restore;
	return [ $t[4] + 1, $t[3] ];
}

# '4pm', '16:30' or '9' as (hour, minute). A bare number is the 24-hour clock.
sub clothesline_clock {
	my $text = lc(shift // '');
	if ($text =~ /(\d{1,2})\s*:\s*(\d{2})\s*(am|pm)?/) {
		my ($h, $m, $ap) = ($1 + 0, $2 + 0, $3);
		$h += 12 if defined $ap && $ap eq 'pm' && $h < 12;
		$h = 0 if defined $ap && $ap eq 'am' && $h == 12;
		return ($h, $m) if $h <= 23 && $m <= 59;
	}
	if ($text =~ /(\d{1,2})\s*(am|pm)/) {
		my ($h, $ap) = ($1 + 0, $2);
		$h = 0 if $ap eq 'am' && $h == 12;
		$h += 12 if $ap eq 'pm' && $h < 12;
		return ($h, 0) if $h <= 23;
	}
	if ($text =~ /^\s*(\d{1,2})\s*$/) {
		my $h = $1 + 0;
		return ($h, 0) if $h <= 23;
	}
	return;
}

# Take the part of the day out of a clause. Returns the hours, the minutes, the
# clause without them, whether any were named, and whether it said "all day".
sub clothesline_take_time {
	my ($text) = @_;
	my (@hours, @minutes);
	my $found = 0;
	my $all_day = 0;
	if ($text =~ s/\b(?:all|the\s+whole|whole)\s+day\b//) { $found = 1; $all_day = 1; }
	my $part = qr/morning|afternoon|evening|night|dinner(?:\s*time)?|supper(?:\s*time)?|lunch(?:\s*time)?|breakfast|noon|midnight/;
	my $time = qr/[0-9]{1,2}(?::[0-9]{2})?\s*(?:am|pm)?/;
	my ($h1, $m1, $h2, $m2);
	if ($text =~ /\b(?:between|from)\s+($time)\s*(?:and|to|until|-|–)\s*($time)\b/) {
		my ($a, $b) = ($1, $2);
		($h1, $m1) = &clothesline_clock($a);
		($h2, $m2) = &clothesline_clock($b);
		$text =~ s/\b(?:between|from)\s+\Q$a\E\s*(?:and|to|until|-|–)\s*\Q$b\E\b//;
	}
	elsif ($text =~ /\b($time)\s*(?:to|until|-|–)\s*($time)\b/) {
		my ($a, $b) = ($1, $2);
		($h1, $m1) = &clothesline_clock($a);
		($h2, $m2) = &clothesline_clock($b);
		$text =~ s/\b\Q$a\E\s*(?:to|until|-|–)\s*\Q$b\E\b//;
	}
	if (defined $h1 && defined $h2) {
		$h1 += 12 if $h1 < 12 && $h2 >= 12 && $text !~ /\bam\b/i;
		if ($h2 > $h1) { @hours = ($m2 ? ($h1 .. $h2) : ($h1 .. $h2 - 1)); }
		elsif ($h2 < $h1) { @hours = ($h1 .. 23, 0 .. ($m2 ? $h2 : $h2 - 1)); }
		else { @hours = ($h1); }
		$found = 1;
	}
	if (!$found && $text =~ s/\b(?:around|about|at|by)\s+($time)\b//) {
		my ($h, $m) = &clothesline_clock($1);
		if (defined $h) { @hours = ($h); $found = 1; }
	}
	if (!$found && $text =~ s/\b(\d{1,2}(?::\d{2})?\s*(?:am|pm))\b//) {
		my $cap = $1;
		my ($h, $m) = &clothesline_clock($cap);
		if (defined $h) { @hours = ($h); $found = 1; }
		else { $text = " $cap $text"; }
	}
	if (!$found && $text =~ s/\b(?:in|during|around|about|at|on)?\s*(?:the\s+)?($part)s?\b//) {
		my $span = &clothesline_day_part($1);
		if ($span) { @hours = @{$span}; $found = 1; }
	}
	if ($text =~ s/\b(?:for\s+)?(?:the\s+)?first\s+half(?:\s*(?:of\s+)?(?:the\s+)?hour)?\b//) { @minutes = (0 .. 29); $found = 1; }
	elsif ($text =~ s/\b(?:for\s+)?(?:the\s+)?second\s+half(?:\s*(?:of\s+)?(?:the\s+)?hour)?\b//) { @minutes = (30 .. 59); $found = 1; }
	elsif ($text =~ s/\b(?:a\s+)?quarter\s+(?:past|after)\b//) { @minutes = (15); $found = 1; }
	elsif ($text =~ s/\bhalf\s+past\b//) { @minutes = (30); $found = 1; }
	elsif ($text =~ s/\b(?:for\s+)?(?:the\s+)?first\s+(\d{1,2})\s+minutes?\b//) { my $n = $1 + 0; $n = 59 if $n > 59; @minutes = (0 .. $n - 1); $found = 1; }
	return (\@hours, \@minutes, $text, $found, $all_day);
}

# 'until July 24 2027', 'through June', 'for the next 6 weeks'.
sub clothesline_take_horizon {
	my ($text, $now) = @_;
	my $until;
	if ($text =~ s/\b(?:until|through|till|til|ending(?:\s+on)?)\s+(.+?)\s*$//) {
		my $when = $1;
		$until = &resolve_when($when, $now);
		if (!defined $until && $when =~ /($clothesline_month_re)\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})/i) {
			my $restore = &clock_zone_adopt(&clock_zone_house());
			$until = timelocal(0, 0, 12, $2 + 0, $clothesline_month{lc $1} - 1, $3 - 1900) * 1000;
			$restore->() if $restore;
		}
	}
	elsif ($text =~ s/\bfor\s+the\s+next\s+(\d{1,3})\s+(day|week|month|year)s?\b//) {
		$until = &calendar_shift($now, $1 + 0, $2);
	}
	return ($until, $text);
}

# Take the recurrence out of a clause: [plans], the clause without it, and
# whether a recurrence was named.
sub clothesline_take_days {
	my ($text, $now) = @_;
	my @plans;
	my $found = 0;
	if ($text =~ s/\b(?:every|each)\s+single\s+day\b// || $text =~ s/\b(?:every\s+day|each\s+day|daily)\b//) {
		push @plans, { kind => 'interval', interval => '1d' };
		$found = 1;
	}
	if ($text =~ s/\bevery\s+other\s+(day|week|month)\b//) {
		my $unit = $1 eq 'day' ? 'd' : $1 eq 'week' ? 'w' : 'M';
		push @plans, { kind => 'interval', interval => "2$unit" };
		$found = 1;
	}
	elsif ($text =~ s/\bevery\s+(\d+)\s+(day|week|month|year)s?\b//) {
		my ($n, $u) = ($1, $2);
		my $unit = $u eq 'day' ? 'd' : $u eq 'week' ? 'w' : $u eq 'month' ? 'M' : 'y';
		push @plans, { kind => 'interval', interval => "$n$unit" };
		$found = 1;
	}
	if ($text =~ s/\b(?:every\s+)?weekdays?\b//) {
		push @plans, { kind => 'weekdays', weekdays => [qw(mon tue wed thu fri)] };
		$found = 1;
	}
	if ($text =~ s/\b(?:every\s+)?weekends?\b//) {
		push @plans, { kind => 'weekdays', weekdays => [qw(sat sun)] };
		$found = 1;
	}
	if ($text =~ s/\b(?:the\s+|each\s+|every\s+)?(first|second|third|fourth|fifth|last)\s+(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\s*(?:of\s+(?:the\s+|each\s+|every\s+)?month|each\s+month|every\s+month)\b//) {
		my %nth = (first => 1, second => 2, third => 3, fourth => 4, fifth => 5, last => -1);
		my $w = $clothesline_weekday_number{$2};
		push @plans, { kind => 'monthly_nth_weekday', nth => $nth{$1}, weekday => $clothesline_weekday_short[$w] } if defined $w;
		$found = 1;
	}
	if ($text =~ s/\b(?:every|each)\s+full\s+moon\b// || $text =~ s/\bfull\s+moon\b//) {
		push @plans, { kind => 'full_moon' };
		$found = 1;
	}
	if ($text =~ s/\b(?:on\s+)?(?:my|the\s+house(?:'s)?)\s+birthday\b//) {
		my $day = &clothesline_house_birthday($now);
		push @plans, { kind => 'annual', month => $day->[0], day => $day->[1] } if $day;
		$found = 1;
	}
	elsif ($text =~ s/\b([a-z][a-z' -]{1,40}?)\s*'s\s+birthday\b//) {
		my $who = $1;
		$who =~ s/^\s*(?:on|for|my)\s+//;
		$who =~ s/^\s+|\s+$//g;
		push @plans, { kind => 'birthday', person => $who } if length $who;
		$found = 1;
	}
	my $named = &clothesline_named_days();
	foreach my $name ( sort { length $b <=> length $a } keys %{$named} ) {
		while ($text =~ s/\b\Q$name\E\b//) {
			push @plans, { kind => 'annual', month => $named->{$name}->[0], day => $named->{$name}->[1] };
			$found = 1;
		}
	}
	if ($text =~ s/\b($clothesline_month_re)\.?\s+(\d{1,2})(?:st|nd|rd|th)?\b//i) {
		my ($m, $d) = ($clothesline_month{lc $1}, $2 + 0);
		push @plans, { kind => 'annual', month => $m, day => $d } if $m && $d >= 1 && $d <= 31;
		$found = 1;
	}
	if ($text =~ s/\b(\d{1,2})(?:st|nd|rd|th)?\s+(?:of\s+)?($clothesline_month_re)\b//i) {
		my ($d, $m) = ($1 + 0, $clothesline_month{lc $2});
		push @plans, { kind => 'annual', month => $m, day => $d } if $m && $d >= 1 && $d <= 31;
		$found = 1;
	}
	if ($text =~ /\b(sunday|monday|tuesday|wednesday|thursday|friday|saturday|sun|mon|tue|tues|wed|thu|thur|thurs|fri|sat)s?\b/i) {
		my @w;
		while ($text =~ s/\b(sunday|monday|tuesday|wednesday|thursday|friday|saturday|sun|mon|tue|tues|wed|thu|thur|thurs|fri|sat)s?\b//i) {
			my $w = $clothesline_weekday_number{lc $1};
			next unless defined $w;
			my $short = $clothesline_weekday_short[$w];
			push @w, $short unless grep { $_ eq $short } @w;
		}
		if (@w) { push @plans, { kind => 'weekdays', weekdays => \@w }; $found = 1; }
	}
	return (\@plans, $text, $found);
}

# "from 4pm to 6pm", "at 9pm", "all day".
sub clothesline_time_words {
	my ($hours, $minutes) = @_;
	my @h = @{ ref $hours eq 'ARRAY' ? $hours : [] };
	my @m = @{ ref $minutes eq 'ARRAY' ? $minutes : [] };
	@m = () if scalar(@m) == 60 && $m[0] == 0 && $m[-1] == 59;
	return &ui('all day') unless @h;
	return &ui('at') . ' ' . &clothesline_hour_word($h[0]) . ' ' . &ui('minutes') . ' ' . $m[0] . ' ' . &ui('to') . ' ' . $m[-1] if @m;
	if (@h == 1) { return &ui('at') . ' ' . &clothesline_hour_word($h[0]); }
	my $contig = 1;
	for my $i ( 1 .. $#h ) { $contig = 0 if $h[$i] != $h[$i - 1] + 1; }
	if ($contig && $h[-1] < 23) {
		return &ui('from') . ' ' . &clothesline_hour_word($h[0]) . ' ' . &ui('to') . ' ' . &clothesline_hour_word($h[-1] + 1);
	}
	return join(', ', map { &clothesline_hour_word($_) } @h);
}

# The plans in the house's own words, for the editor's card and the summary.
sub clothesline_plan_words {
	my ($plan) = @_;
	$plan = {} unless ref $plan eq 'HASH';
	my $kind = $plan->{'kind'} // '';
	if ($kind eq 'interval' && ($plan->{'interval'} // '') eq '1d') { return &ui('Every day'); }
	if ($kind eq 'interval') { return &ui('Every') . ' ' . ($plan->{'interval'} // '?'); }
	if ($kind eq 'weekdays') {
		my @names = map { ucfirst $_ } @{ $plan->{'weekdays'} || [] };
		return &ui('Every') . ' ' . join(', ', @names);
	}
	if ($kind eq 'monthly_nth_weekday') {
		my %nth = (1 => 'first', 2 => 'second', 3 => 'third', 4 => 'fourth', 5 => 'fifth', -1 => 'last');
		return ucfirst(&ui($nth{$plan->{'nth'} + 0} || 'first')) . ' ' . ucfirst($plan->{'weekday'} // '') . ' ' . &ui('of the month');
	}
	if ($kind eq 'annual') {
		my $m = int($plan->{'month'} || 0);
		my $d = int($plan->{'day'} || 0);
		return &ui('Every') . ' ' . ($clothesline_month_name[$m - 1] || '?') . ' ' . $d if $m >= 1 && $m <= 12 && $d;
	}
	if ($kind eq 'birthday') { return ucfirst($plan->{'person'} // '') . ' ' . &ui('birthday'); }
	if ($kind eq 'full_moon') { return &ui('Every full moon'); }
	if ($kind eq 'dates') { return &ui('On a list of dates'); }
	return &ui('A schedule');
}

sub clothesline_plans_words {
	my ($plan) = @_;
	my $plans = (ref $plan eq 'HASH' && ref $plan->{'plans'} eq 'ARRAY') ? $plan->{'plans'} : [];
	return join('; ', map { &clothesline_plan_words($_) } grep { ref $_ eq 'HASH' } @{$plans});
}

sub clothesline_schedule_say {
	my ($plans, $hours, $minutes) = @_;
	my @bits = map { &clothesline_plan_words($_) } grep { ref $_ eq 'HASH' } @{ $plans || [] };
	my $when = &clothesline_time_words($hours, $minutes);
	return join(', ', @bits) . ($when && $when ne &ui('all day') ? ', ' . $when : '');
}

# One comma-separated clause into a schedule. A clause that names only a time of
# day is a modifier on the one before it.
sub clothesline_schedule_clause {
	my ($clause, $now, $later, $original) = @_;
	my $shown = (defined $original && length $original) ? $original : $clause;
	my $rest = $clause;
	my ($until, $after_horizon) = &clothesline_take_horizon($rest, $now);
	$rest = $after_horizon;
	my ($hours, $minutes, $after_time, $time_found, $all_day) = &clothesline_take_time($rest);
	$rest = $after_time;
	my ($plans, $left, $day_found) = &clothesline_take_days($rest, $now);
	return (undef, 0) if !$day_found && !$time_found;
	# words the reader did not use mean it did not understand the clause: a phrase
	# in another language goes to the Guide whole, not half-read here
	my @leftover = grep { length($_) > 2 && !$clothesline_stop_word{$_} } split /[^a-z']+/, lc($left // '');
	return (undef, 0) if @leftover;
	if (!$day_found) {
		return ({ text => $shown, plans => [], hours => $hours, minutes => $minutes, all_day => $all_day, modifier => 1 }, 1) if $later;
		push @{$plans}, { kind => 'interval', interval => '1d' };
	}
	if (defined $until) {
		foreach my $p ( @{$plans} ) { $p->{'until'} = $until unless defined $p->{'until'}; }
	}
	return ({ text => $shown, plans => $plans, hours => $hours, minutes => $minutes, all_day => $all_day, say => &clothesline_schedule_say($plans, $hours, $minutes) }, 1);
}

# The whole phrase: comma-separated clauses, each its own schedule, with a
# time-only clause merged into the one before it.
sub clothesline_schedule_parse {
	my ($text, %opt) = @_;
	my $now = $opt{'now'} || &rightNow();
	my @raw = grep { /\S/ } map { s/^\s+|\s+$//gr } split /\s*,\s*/, (defined $text ? "$text" : '');
	my @clauses = map { my $c = lc $_; $c =~ s/[\x{2019}]/'/g; $c } @raw;
	return { ask => &ui('Say when this routine should hang.') } unless @clauses;
	my (@schedules, $unread);
	$unread = 0;
	for my $i ( 0 .. $#clauses ) {
		my ($sched, $ok) = &clothesline_schedule_clause($clauses[$i], $now, $i > 0, $raw[$i]);
		if (!$ok) { $unread++; next; }
		if ($sched->{'modifier'}) {
			if (!@schedules) { $unread++; next; }
			my $prev = $schedules[-1];
			if ($sched->{'all_day'}) { $prev->{'hours'} = []; $prev->{'minutes'} = []; }
			else {
				my (%h, %m);
				$h{$_} = 1 for @{ $prev->{'hours'} || [] }, @{ $sched->{'hours'} || [] };
				$m{$_} = 1 for @{ $prev->{'minutes'} || [] }, @{ $sched->{'minutes'} || [] };
				$prev->{'hours'} = [ sort { $a <=> $b } keys %h ];
				$prev->{'minutes'} = [ sort { $a <=> $b } keys %m ];
			}
			$prev->{'say'} = &clothesline_schedule_say($prev->{'plans'}, $prev->{'hours'}, $prev->{'minutes'});
			next;
		}
		push @schedules, $sched;
	}
	return { ask => &ui('I could not read that schedule. Can you say it another way?') } unless @schedules;
	return { schedules => \@schedules, unread => $unread };
}

# The Guide's read, for words the fast reader does not know. It answers with one
# schedule per comma-separated part, each with its own hours and minutes.
sub clothesline_schedule_model_read {
	my ($text, $now, $model) = @_;
	my $restore = &clock_zone_adopt(&clock_zone_house());
	my @lt = localtime(int($now / 1000));
	my $when = POSIX::strftime('%A, %B %d %Y, %I:%M%P', @lt);
	$restore->() if $restore;
	my %bday = eval { %{ &birthday_directory() || {} } };
	my $bday_text = join('; ', map { $_ . ' = ' . $bday{$_} } sort keys %bday) || '(none saved)';
	my $system = <<"TXT";
You turn a person's plain-language schedule for a JawnOS clothesline pill into one JSON object.
It is $when now. The pill hangs when its app is in its own registered time.

Reply with EXACTLY ONE JSON object and nothing else, in this shape:
{"schedules":[{"text":"their words for this part","plans":[ ... ],"hours":[16,17],"minutes":[0,29],"say":"one short sentence"}]}
One schedule for each distinct time of day; a comma-separated list of different times of day is several schedules.
Each plan is one recurrence, in one of these shapes:
{"kind":"weekdays","weekdays":["thu"],"until":"2027-07-24"}
{"kind":"interval","interval":"1d","count":10} or {"kind":"interval","interval":"1M","until":"2027-06-01"}
{"kind":"monthly_nth_weekday","nth":3,"weekday":"sat","count":12}
{"kind":"annual","month":2,"day":14}
{"kind":"birthday","person":"mom"}
{"kind":"full_moon","until":"2036-07-01"}
{"kind":"dates","dates":["2026-11-26","2026-12-24"]}
"hours" are 24-hour clock integers: a span's end hour is the boundary, not covered ("9am to 12pm" is [9,10,11]); "minutes" are 0-59 integers, only for part of an hour ("the first half hour" is 0-29); leave both out for all day.
A time of day NEVER goes in "until". "until" is only the last date the schedule runs, as an absolute date.
"count" is how many repeats. "count" and "until" are the only ways to bound a rule.
Add "exclude_holidays":true for "except on holidays", and "except":["2026-12-25"] for other named days.
Named days: New Year's Day 1/1, Valentine's Day 2/14, Canada Day 7/1, Independence Day 7/4, Halloween 10/31, Remembrance Day 11/11, Christmas Day 12/25, Boxing Day 12/26.
Their saved birthdays: $bday_text.
The phrase may be written in any language. Read it as it is, and write "say" and "ask" in that same language; the JSON keys and the plan values stay as shown.
If the phrase is ambiguous, reply {"ask":"a short question"}.
Do not write prose. Do not invent a date you are unsure of.
TXT
	my ($out, $err) = &evaluation_model_call_role('help_assistant', $system, $text, &ai_role_thinking_effective('help_assistant'));
	return { ask => ($err || &ui('The Guide did not answer that.')) } unless defined $out && $out =~ /\S/;
	# A model writes Perl characters and decode_json wants UTF-8 bytes, so one
	# accent in a French or Spanish sentence made the whole answer unreadable.
	# json_from_model encodes first and also tolerates a code fence or prose.
	my $answer = &json_from_model($out);
	return { ask => &ui('I could not read that schedule. Can you say it another way?') } unless ref $answer eq 'HASH';
	return { ask => $answer->{'ask'} } if defined $answer->{'ask'} && $answer->{'ask'} =~ /\S/;
	my $list = ref $answer->{'schedules'} eq 'ARRAY' ? $answer->{'schedules'} : [];
	if (!@{$list} && ref $answer->{'plans'} eq 'ARRAY') { push @{$list}, $answer; }
	my @out;
	foreach my $s ( @{$list} ) {
		next unless ref $s eq 'HASH';
		my $expanded = &clothesline_schedule_expand({ plans => $s->{'plans'}, hours => $s->{'hours'}, minutes => $s->{'minutes'} }, $now);
		next unless scalar keys %{ $expanded->{'days'} };
		push @out, {
			text => ($s->{'text'} // $text),
			say => ($s->{'say'} // ''),
			days => $expanded->{'days'},
			hours => $expanded->{'hours'},
			minutes => $expanded->{'minutes'},
			plan => { plans => $s->{'plans'}, hours => $expanded->{'hours'}, minutes => $expanded->{'minutes'} },
			made => $now,
		};
	}
	return { ask => &ui('I could not find any days in that schedule. Can you say it another way?') } unless @out;
	return { schedules => \@out };
}

# The editor's phrase: the fast reader first, the Guide only when it must be.
# Nothing here writes; the caller stores the schedules.
sub clothesline_schedule_read {
	my ($text, %opt) = @_;
	$text = defined $text ? "$text" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return { ask => &ui('Say when this routine should hang.') } unless length $text;
	my $now = $opt{'now'} || &rightNow();
	my $parsed = &clothesline_schedule_parse($text, now => $now);
	my @out;
	my $why = '';
	if (!$parsed->{'ask'} && !$parsed->{'unread'}) {
		foreach my $s ( @{ $parsed->{'schedules'} || [] } ) {
			my $expanded = &clothesline_schedule_expand({ plans => $s->{'plans'}, hours => $s->{'hours'}, minutes => $s->{'minutes'} }, $now);
			if (!scalar keys %{ $expanded->{'days'} }) { $why = $expanded->{'ask'} if !length $why; next; }
			push @out, {
				text => $s->{'text'},
				say => ($s->{'say'} || ''),
				days => $expanded->{'days'},
				hours => $expanded->{'hours'},
				minutes => $expanded->{'minutes'},
				plan => { plans => $s->{'plans'}, hours => $expanded->{'hours'}, minutes => $expanded->{'minutes'} },
				made => $now,
			};
		}
		return { schedules => \@out } if @out;
		# a phrase the reader knew but could not carry out (an unsaved birthday,
		# say) is answered by the reader, not handed to a model that cannot know
		return { ask => $why } if length $why;
	}
	my $model = $opt{'model'} || &setting_grabber({ app => 'mail', setting => 'help_assistant' });
	return { ask => &ui('A schedule written in words needs the Guide model, and none is set.') } unless defined $model && length $model;
	return &clothesline_schedule_model_read($text, $now, $model);
}

# What the editor prints under the phrase box: how many days it read, the last
# of them, and the hours it hangs. The person's own words are the field's value.
# What the editor prints under the phrase box: each schedule's days and hours,
# joined. The person's own words are the field's value; the cards carry the rest.
sub clothesline_schedule_status {
	my ($cl) = @_;
	my @lines;
	foreach my $rule ( @{ &clothesline_schedule_list($cl) } ) {
		next unless ref $rule eq 'HASH';
		my $days = ref $rule->{'days'} eq 'HASH' ? $rule->{'days'} : {};
		my $count = scalar keys %{$days};
		next unless $count;
		my @keys = sort keys %{$days};
		my @hours = sort { $a <=> $b } @{ ref $rule->{'hours'} eq 'ARRAY' ? $rule->{'hours'} : [] };
		my @minutes = sort { $a <=> $b } @{ ref $rule->{'minutes'} eq 'ARRAY' ? $rule->{'minutes'} : [] };
		push @lines, &ui('Hangs on') . ' ' . $count . ' ' . ($count == 1 ? &ui('day') : &ui('days'))
			. ' ' . &ui('through') . ' ' . $keys[-1] . ', ' . &clothesline_time_words(\@hours, \@minutes);
	}
	return join('; ', @lines);
}

# The editor's audit: one card per schedule, with the recurrence it read, the
# days it matches, the hours and minutes, and the next few dates.
sub clothesline_schedule_cards {
	my ($cl) = @_;
	my @cards;
	my $list = &clothesline_schedule_list($cl);
	for my $i ( 0 .. $#$list ) {
		my $rule = $list->[$i];
		next unless ref $rule eq 'HASH';
		my $days = ref $rule->{'days'} eq 'HASH' ? $rule->{'days'} : {};
		my @keys = sort keys %{$days};
		my @hours = sort { $a <=> $b } @{ ref $rule->{'hours'} eq 'ARRAY' ? $rule->{'hours'} : [] };
		my @minutes = sort { $a <=> $b } @{ ref $rule->{'minutes'} eq 'ARRAY' ? $rule->{'minutes'} : [] };
		push @cards, {
			index => $i,
			text => ($rule->{'text'} // ''),
			say => (defined $rule->{'say'} && $rule->{'say'} =~ /\S/) ? $rule->{'say'} : &clothesline_schedule_say(
				(ref $rule->{'plan'} eq 'HASH' && ref $rule->{'plan'}->{'plans'} eq 'ARRAY') ? $rule->{'plan'}->{'plans'} : [],
				\@hours, \@minutes),
			plans => &clothesline_plans_words($rule->{'plan'}),
			count => scalar @keys,
			first => ($keys[0] // ''),
			last => ($keys[-1] // ''),
			hours => &clothesline_time_words(\@hours, \@minutes),
			next => [ @keys[0 .. ($#keys < 7 ? $#keys : 7)] ],
		};
	}
	return \@cards;
}

# ---- web measures ----------------------------------------------------------
# A web measure used to be a CSS selector plus a count, applied to whatever the
# last fetch stored. That works until a page reorders, and it cannot say where
# a JSON value lives. One spec now covers both worlds:
#
#   JSON:  { "path": "properties.currentConditions.temperature.value.en" }
#   HTML:  { "selector": "#price", "count": 0, "attribute": "text" }
#          { "row": "tr", "match": "Gold", "within": "td" }
#
# with optional regex, fallback, number/unit/scale and the old prev/next
# context. The old selector/count specs keep working unchanged; a JSON id from
# the prettyfier is mapped back to its path, so weather's old selectors start
# reading the decoded JSON instead of the rendered DOM.
sub web_measure_clean_text {
	my ($s) = @_;
	return '' unless defined $s;
	$s =~ s/\x{00A0}/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub web_measure_json_path {
	my ($json, $path) = @_;
	return undef unless defined $path && length $path;
	my $p = $path;
	$p =~ s/^\$//;
	$p =~ s/\[(\d+)\]/.$1/g;
	my @t = grep { length } split /\./, $p;
	my $node = $json;
	for my $t (@t) {
		if (ref $node eq 'HASH') {
			return undef unless exists $node->{$t};
			$node = $node->{$t};
		}
		elsif (ref $node eq 'ARRAY') {
			return undef unless $t =~ /^\d+$/ && $t < scalar @{$node};
			$node = $node->[$t];
		}
		else {
			return undef;
		}
	}
	return $node;
}

# The JSON prettyfier writes <span id="propertiescurrentConditions..."> by
# concatenating the keys (arrays become 1arr, 2arr...). Recover the real path
# from that id, so an old JSON selector keeps working and can be read as a
# path instead of through the rendered page.
sub web_measure_json_id_path {
	my ($json, $id) = @_;
	return undef unless defined $id && length $id;
	my $flat = sub { my $s = shift; $s =~ s/[^A-Za-z0-9]//g; return $s; };
	my $want = $flat->($id);
	my $walk;
	$walk = sub {
		my ($node, $parts, $idparts) = @_;
		if (ref $node eq 'HASH') {
			foreach my $k ( sort keys %{$node} ) {
				my $r = $walk->($node->{$k}, [@{$parts}, $k], [@{$idparts}, $k]);
				return $r if defined $r;
			}
		}
		elsif (ref $node eq 'ARRAY') {
			for my $i ( 0 .. $#{$node} ) {
				my $r = $walk->($node->[$i], [@{$parts}, $i], [@{$idparts}, ($i + 1) . 'arr']);
				return $r if defined $r;
			}
		}
		else {
			return join('.', @{$parts}) if $flat->(join '', @{$idparts}) eq $want;
		}
		return undef;
	};
	return $walk->($json, [], []);
}

# Every scalar path a JSON response offers, for the picker and the audit tool.
sub web_measure_json_paths {
	my ($json, $prefix, $out, $limit) = @_;
	$prefix = '' unless defined $prefix;
	$out = [] unless ref $out eq 'ARRAY';
	$limit ||= 4000;
	return $out if scalar @{$out} >= $limit;
	if (ref $json eq 'HASH') {
		foreach my $k ( sort keys %{$json} ) {
			my $p = length $prefix ? $prefix . '.' . $k : $k;
			&web_measure_json_paths($json->{$k}, $p, $out, $limit);
		}
	}
	elsif (ref $json eq 'ARRAY') {
		for my $i ( 0 .. $#{$json} ) {
			my $p = (length $prefix ? $prefix : '') . '[' . $i . ']';
			&web_measure_json_paths($json->[$i], $p, $out, $limit);
		}
	}
	else {
		push @{$out}, { path => $prefix, value => $json };
	}
	return $out;
}

# One number parser for every source. Currency, percent, a degree sign and a
# unit suffix are stripped; a comma decimal and a thousands separator are read
# by position; a leading minus (or parentheses) is kept. appt_measure_writer
# used to strip everything but digits and dots, which quietly turned -0.5 into
# 0.5.
sub web_measure_number {
	my ($raw, $spec) = @_;
	$spec ||= {};
	return undef unless defined $raw;
	my $s = &web_measure_clean_text($raw);
	return undef unless length $s;
	my $neg = 0;
	if ($s =~ /^\((.*)\)\s*$/) { $neg = 1; $s = $1; }
	my ($token) = $s =~ /([+\-]?(?:\d[\d.,']*|\.\d+)(?:[eE][+\-]?\d+)?)/;
	return undef unless defined $token;
	$token =~ s/['\s]//g;
	my $sign = 1;
	if ($token =~ s/^-//) { $sign = -1; }
	$token =~ s/^\+//;
	my $dec = $spec->{'decimal'};
	my $thou = $spec->{'thousands'};
	if (!defined $dec || !length $dec) {
		my $last_comma = rindex($token, ',');
		my $last_dot = rindex($token, '.');
		if ($last_comma >= 0 && $last_dot >= 0) {
			if ($last_comma > $last_dot) { $dec = ','; $thou = '.'; }
			else { $dec = '.'; $thou = ','; }
		}
		elsif ($last_comma >= 0) {
			my @c = split /,/, $token;
			if (scalar @c == 2 && length($c[1]) && length($c[1]) <= 2) { $dec = ','; $thou = ''; }
			else { $dec = '.'; $thou = ','; }
		}
		else { $dec = '.'; $thou = ''; }
	}
	if ($thou) { $token =~ s/\Q$thou\E//g; }
	if ($dec ne '.') { $token =~ s/\Q$dec\E/./g; }
	return undef unless $token =~ /^\d*(?:\.\d*)?$/ && $token =~ /\d/;
	my $n = $token + 0;
	$n = -$n if $neg || $sign < 0;
	my $scale = $spec->{'scale'};
	$n *= $scale if defined $scale && $scale =~ /^-?\d+(?:\.\d+)?$/;
	if (defined $spec->{'decimals'} && $spec->{'decimals'} =~ /^\d+$/) {
		return sprintf('%.' . $spec->{'decimals'} . 'f', $n);
	}
	# Keep the precision the page wrote. A fixed %.10f rounds 149,095,031.14
	# through a float and prints 149095031.1399999857.
	my $dp = ($token =~ /\.(\d+)$/) ? length($1) : 0;
	$dp = 10 if $dp > 10;
	my $out = sprintf('%.' . $dp . 'f', $n);
	$out =~ s/0+$// if $out =~ /\./;
	$out =~ s/\.$//;
	return $out;
}

# Some pages write a label as bare text, with the value in the next element:
#   Phase: <span>Waxing Crescent</span><br>
# Mojo::DOM drops text nodes from children(), so match the label in the
# container's own markup and return the first element that follows it.
sub web_measure_after_text_label {
	my ($dom, $container, $label, $skip) = @_;
	return undef unless $dom && defined $container && length $container && defined $label && length $label;
	my $box = $dom->at($container) or return undef;
	my $html = $box->to_string;
	my $needle = lc $label;
	my $pos = -1;
	for (my $i = 0; $i <= ($skip || 0); $i++) {
		$pos = index(lc($html), $needle, $pos + 1);
		return undef if $pos < 0;
	}
	my $cursor = 0;
	foreach my $child ( @{$box->children} ) {
		next unless $child->type eq 'tag';
		my $markup = $child->to_string;
		my $at = index($html, $markup, $cursor);
		next unless $at >= 0;
		$cursor = $at + length $markup;
		next unless $at > $pos;
		my $tag = lc($child->tag || '');
		next if $tag eq 'br' || $tag eq 'hr' || $tag eq 'wbr';
		return $child;
	}
	return undef;
}

# Extract one value from a fetched page. $ctx is { format, json, dom, raw }.
sub web_measure_extract {
	my ($spec, $ctx) = @_;
	$spec ||= {};
	$ctx ||= {};
	require Mojo::DOM;
	require Mojo::Collection;
	my $result = { ok => 0, value => undef, raw => undef, used => '', error => '' };
	my $json = $ctx->{'json'};
	my $dom = $ctx->{'dom'};
	my $raw_value;
	my $used = '';
	my $attr = $spec->{'attribute'} || 'text';

	# 1. an explicit JSON path
	if (ref $json && defined $spec->{'path'} && length $spec->{'path'}) {
		my $v = &web_measure_json_path($json, $spec->{'path'});
		if (defined $v && !ref $v) { $raw_value = $v; $used = 'path'; }
		else { $result->{'error'} = 'JSON path not found'; }
	}

	# 2. an old JSON id selector, mapped back to a path
	if (!defined $raw_value && ref $json && defined $spec->{'selector'} && $spec->{'selector'} =~ /^\s*\[id\s*=\s*["']?([^"'\]]+)["']?\]\s*$/i) {
		my $id = $1;
		my $path = &web_measure_json_id_path($json, $id);
		if (defined $path) {
			my $v = &web_measure_json_path($json, $path);
			if (defined $v && !ref $v) {
				$raw_value = $v;
				$used = 'path (from id)';
				$result->{'path'} = $path;
			}
		}
	}

	# 3. label then value: the label's own next cell/sibling, or a selector
	# inside the label's row. This survives a reordered page where a global
	# count does not.
	if (!defined $raw_value && $dom && defined $spec->{'label'} && length $spec->{'label'}) {
		my $want = $spec->{'label'};
		my $match_label = sub {
			my $t = &web_measure_clean_text(shift);
			return 0 unless length $t && length $t <= 200;
			if ($want =~ m{^/(.*)/([i]?)$}) { return $t =~ /$1/i ? 1 : 0; }
			return index(lc($t), lc($want)) >= 0 ? 1 : 0;
		};
		my $scope = $dom;
		if (defined $spec->{'container'} && length $spec->{'container'}) {
			my $box = $dom->at($spec->{'container'});
			$scope = $box if $box;
		}
		# all_text, not text: text only returns an element's own text, so a
		# <td><a>Silver</a></td> or <dd><span>2.4</span></dd> would look empty.
		my @labels = $scope->find('td, th, dt, dd, b, strong, span, div, label, h1, h2, h3, h4, h5, h6, p')->each;
		my @picked = grep { $match_label->($_->all_text) } @labels;
		# the tightest match wins: a <dt>Condition:</dt> is the label, not the
		# <dl> that contains it and its value
		@picked = sort { length($a->all_text) <=> length($b->all_text) } @picked;
		my $label_node = $picked[ $spec->{'label_count'} || 0 ];
		my $node;
		if ($label_node) {
			my $value = $spec->{'value'};
			if (defined $value && $value eq 'parent_next') {
				my $p = $label_node->parent;
				$node = $p ? $p->next : undef;
			}
			elsif (defined $value && $value eq 'next') {
				$node = $label_node->next;
			}
			elsif (defined $spec->{'value_selector'} && length $spec->{'value_selector'}) {
				my $scope = $label_node->parent;
				if (defined $spec->{'row'} && length $spec->{'row'}) {
					my $r = $label_node->ancestors($spec->{'row'})->[0];
					$scope = $r if $r;
				}
				my $nodes = $scope ? $scope->find($spec->{'value_selector'}) : Mojo::Collection->new;
				$node = $nodes->[ $spec->{'count'} || 0 ];
			}
			else {
				# a bare label means "the cell or sibling beside it"
				$node = $label_node->next;
			}
		}
		elsif (defined $spec->{'container'} && length $spec->{'container'}) {
			# a label written as bare text (moongiant: "Moon Angle: <span>0.49</span>")
			# has no element to match; walk the container's children instead.
			$node = &web_measure_after_text_label($dom, $spec->{'container'}, $want, $spec->{'label_count'} || 0);
		}
		if ($node) {
			$raw_value = ($attr ne 'text') ? $node->attr($attr) : $node->all_text;
			$used = 'label';
		}
	}

	# 4. HTML row + label + cell (the stable way to read a table)
	if (!defined $raw_value && $dom && defined $spec->{'row'} && length $spec->{'row'}) {
		my @rows = $dom->find($spec->{'row'})->each;
		my @cand;
		my $match = $spec->{'match'};
		foreach my $row (@rows) {
			my $t = &web_measure_clean_text($row->all_text);
			if (defined $match && length $match) {
				if ($match =~ m{^/(.*)/([i]?)$}) { next unless $t =~ /$1/i; }
				else { next unless index(lc($t), lc($match)) >= 0; }
			}
			if (defined $spec->{'contains'} && length $spec->{'contains'}) {
				next unless index(lc($t), lc($spec->{'contains'})) >= 0;
			}
			push @cand, $row;
		}
		my $row = $cand[ $spec->{'row_count'} || 0 ];
		if ($row) {
			my $nodes = (defined $spec->{'within'} && length $spec->{'within'})
				? $row->find($spec->{'within'})
				: Mojo::Collection->new($row);
			my $node = $nodes->[ $spec->{'count'} || 0 ];
			if ($node) {
				$raw_value = ($attr ne 'text') ? $node->attr($attr) : $node->all_text;
				$used = 'row';
			}
		}
	}

	# 5. the classic CSS selector + count. An [id="…"] selector is a JSON id
	# only when there is JSON to read; on an HTML page it is a real selector
	# (tradingeconomics puts prices in <td id="p">).
	if (!defined $raw_value && $dom && defined $spec->{'selector'} && length $spec->{'selector'} && ($spec->{'selector'} !~ /^\s*\[id\s*=/i || !ref $json)) {
		my @nodes = $dom->find($spec->{'selector'})->each;
		if (defined $spec->{'contains'} && length $spec->{'contains'}) {
			@nodes = grep { index(lc(&web_measure_clean_text($_->all_text)), lc($spec->{'contains'})) >= 0 } @nodes;
		}
		my $node;
		if ((defined $spec->{'prev'} && length $spec->{'prev'}) || (defined $spec->{'next'} && length $spec->{'next'})) {
			foreach my $n ( @nodes ) {
				my $p = $n->previous;
				my $q = $n->next;
				my $okp = !defined $spec->{'prev'} || !length $spec->{'prev'} || ($p && index(lc(&web_measure_clean_text($p->all_text)), lc($spec->{'prev'})) >= 0);
				my $okq = !defined $spec->{'next'} || !length $spec->{'next'} || ($q && index(lc(&web_measure_clean_text($q->all_text)), lc($spec->{'next'})) >= 0);
				if ($okp && $okq) { $node = $n; last; }
			}
		}
		$node ||= $nodes[ $spec->{'count'} || 0 ];
		if ($node) {
			$raw_value = ($attr ne 'text') ? $node->attr($attr) : $node->all_text;
			$used = 'selector';
		}
	}

	# 6. named fallbacks
	if (!defined $raw_value && ref $spec->{'fallback'} eq 'ARRAY') {
		foreach my $f ( @{$spec->{'fallback'}} ) {
			next unless ref $f eq 'HASH';
			my $r = &web_measure_extract($f, $ctx);
			return $r if $r->{'ok'};
		}
	}

	unless (defined $raw_value) {
		$result->{'error'} ||= 'no element matched';
		return $result;
	}

	if (defined $spec->{'regex'} && length $spec->{'regex'}) {
		my $re = $spec->{'regex'};
		if ($re =~ m{^/(.*)/([i]?)$}) { $re = $1; }
		if ($raw_value =~ /$re/) { $raw_value = defined $1 ? $1 : $&; }
		else { $result->{'error'} = 'regex did not match'; return $result; }
	}

	$raw_value = &web_measure_clean_text($raw_value);
	if ($spec->{'number'}) {
		my $n = &web_measure_number($raw_value, $spec);
		return { %{$result}, error => 'not a number' } unless defined $n;
		$raw_value = $n;
	}
	return { ok => 1, value => $raw_value, raw => $raw_value, used => $used, error => '', path => $result->{'path'} };
}

# Suggest working specs for a label on this page. The useful shape for a table
# is "the row that contains Gold, cell N", where N is the first cell *after*
# the label. Every candidate is tested against the page before it is offered,
# so a suggestion is a value the extractor will really read.
sub web_measure_suggest {
	my ($ctx, $label) = @_;
	my $dom = $ctx->{'dom'};
	return [] unless $dom && defined $label && length $label;
	my @out;
	my $seen;
	my $add = sub {
		my ($spec, $value) = @_;
		my $key = join '|', map { $_ . '=' . (defined $spec->{$_} ? $spec->{$_} : '') } sort keys %{$spec};
		return if $seen->{$key}++;
		push @out, { spec => $spec, value => $value };
	};
	my $test = sub {
		my ($spec) = @_;
		my $r = &web_measure_extract($spec, $ctx);
		return undef unless $r->{'ok'} && defined $r->{'value'} && length $r->{'value'};
		return &web_measure_clean_text($r->{'value'});
	};

	# the row that holds the label, then the cells after the label's own cell
	my @rows = grep {
		index(lc(&web_measure_clean_text($_->all_text)), lc($label)) >= 0
	} $dom->find('tr')->each;
	foreach my $row ( @rows ) {
		my @cells = $row->find('td, th')->each;
		my $label_idx = -1;
		for my $i ( 0 .. $#cells ) {
			if (index(lc(&web_measure_clean_text($cells[$i]->all_text)), lc($label)) >= 0) { $label_idx = $i; last; }
		}
		next if $label_idx < 0;
		for my $j ( $label_idx + 1 .. $#cells ) {
			my $txt = &web_measure_clean_text($cells[$j]->all_text);
			next unless length $txt;
			my $spec = { row => 'tr', match => $label, within => 'td, th', count => $j };
			my $v = $test->($spec);
			$add->($spec, $v) if defined $v;
		}
		foreach my $sel ( '[data-testid="change"]', '.price', '.value', 'span', 'b', 'strong' ) {
			my $spec = { row => 'tr', match => $label, within => $sel, count => 0 };
			my $v = $test->($spec);
			$add->($spec, $v) if defined $v;
		}
		last if scalar @out >= 4;
	}

	# definition-list / label-and-next shapes
	foreach my $spec ( { label => $label, value => 'next' }, { label => $label, value => 'parent_next' } ) {
		my $v = $test->($spec);
		$add->($spec, $v) if defined $v;
	}

	# a label written as bare text inside a container that has an id
	# (moongiant: "Moon Angle: <span>0.49</span>")
	my $scanned = 0;
	foreach my $box ( $dom->find('[id]')->each ) {
		last if scalar @out >= 4 || $scanned++ >= 200;
		my $kids = $box->children;
		next if scalar @{$kids} > 100;
		my $html = $box->to_string;
		foreach my $child ( @{$kids} ) {
			next unless $child->type eq 'tag';
			next if ($child->tag || '') =~ /^(?:br|hr|wbr)$/i;
			my $markup = $child->to_string;
			my $at = index($html, $markup);
			next if $at <= 0;
			my ($tail) = substr($html, 0, $at) =~ /([^<>]*)$/;
			$tail = &web_measure_clean_text($tail);
			next unless $tail =~ /([A-Za-z][A-Za-z0-9 .\/#%()+_-]{0,40}:)\s*$/;
			my $near = $1;
			next unless index(lc($near), lc($label)) >= 0;
			my $spec = { container => '#' . $box->attr('id'), label => $near };
			my $v = $test->($spec);
			$add->($spec, $v) if defined $v;
			last if scalar @out >= 4;
		}
	}
	return \@out;
}

1;
