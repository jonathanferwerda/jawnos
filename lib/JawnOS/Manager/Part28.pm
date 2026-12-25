package Manager;

# Manager helpers, part 28 of 37. Moved out of Manager.pl so a
# helper can be read and changed without opening 24k lines. The package is
# still Manager, and lib/JawnOS/Manager/Index.pm maps every sub name here to
# this file; Manager.pm loads it on the first call.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Time::HiRes ();
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;
use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, %remote_input_http_best, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# the nearest thing we have measured, for naming a fix
sub help_nearest_place($lat, $lon, $within_km = 0.15) {
	my $rows = &subs::db_query("select app, value from settings where setting = 'home_plate' and value like '%latitude%' limit 400")->hashes;
	my ($best, $best_km);
	foreach my $r ( @{$rows} ) {
		my $hp = eval { decode_json $r->{'value'} } || {};
		my $anchor = &subs::plate_anchor($hp);
		next unless $anchor;
		my $d = help_distance_km($lat, $lon, $anchor->{'lat'}, $anchor->{'lon'});
		($best, $best_km) = ($r->{'app'}, $d) if !defined $best_km || $d < $best_km;
	}
	return undef unless defined $best_km && $best_km <= $within_km;
	return { app => $best, km => $best_km };
}

# the distance walked between two moments, read from the walk app's own fixes.
# A step is only counted between fixes close in time and at a walking pace, so
# the quiet hours between two walks do not read as one long stride.
sub help_walk_distance_km($start, $end) {
	my $rows = &subs::db_query("select latitude, longitude, timestamp from continent where app = 'walk' and cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and latitude is not null and latitude != '' order by cast(timestamp as integer) asc", $start, $end)->hashes;
	my ($total, $prev) = (0, undef);
	foreach my $r ( @{$rows} ) {
		next unless $r->{'latitude'} =~ /^-?[0-9.]+$/ && $r->{'longitude'} =~ /^-?[0-9.]+$/;
		my ($lat, $lon) = ($r->{'latitude'} + 0, $r->{'longitude'} + 0);
		if ($prev) {
			my $dt = ($r->{'timestamp'} - $prev->{'timestamp'}) / 1000;
			my $km = help_distance_km($prev->{'lat'}, $prev->{'lon'}, $lat, $lon);
			$total += $km if $dt > 0 && $dt <= 1200 && (($km / $dt) * 3600) <= 15;
		}
		$prev = { lat => $lat, lon => $lon, timestamp => $r->{'timestamp'} };
	}
	return ($total, scalar @{$rows});
}

# the person's weight trend, read from their logged measurements, projected to a
# target: a line through the recent readings, taken to where it meets the budget
sub help_weight_projection($app, $target) {
	my $rows = &subs::db_query('select timestamp, measures from appointments where app = ? and measures like ? order by cast(timestamp as integer) asc', $app, '%"weight"%')->hashes;
	my @pts;
	foreach my $r ( @{$rows} ) {
		next unless ($r->{'measures'} || '') =~ /"weight":"?([0-9.]+)"?/;
		push @pts, [ $r->{'timestamp'} + 0, $1 + 0 ];
	}
	return { readings => 0 } unless @pts;
	# the pace is the recent weeks, not all time: a turn only shows there
	my $cutoff = $pts[-1][0] - (90 * 86400 * 1000);
	my @recent = grep { $_->[0] >= $cutoff } @pts;
	@recent = @pts if scalar @recent < 3;
	my ($n, $sx, $sy, $sxx, $sxy) = (0, 0, 0, 0, 0);
	my $t0 = $recent[0][0];
	foreach my $p ( @recent ) {
		my $x = ($p->[0] - $t0) / 86400000;  # days
		my $y = $p->[1];
		$n++; $sx += $x; $sy += $y; $sxx += $x * $x; $sxy += $x * $y;
	}
	my $latest = $pts[-1][1];
	my $den = $n * $sxx - $sx * $sx;
	return { readings => scalar @pts, latest => $latest } unless $den;
	my $slope = ($n * $sxy - $sx * $sy) / $den;  # per day
	my ($days, $when);
	if (defined $target && $target ne '' && abs($slope) > 0.00001) {
		my $d = ($target - $latest) / $slope;
		if ($d > 0) {
			$days = int($d + 0.5);
			$when = localtime(($pts[-1][0] + $d * 86400000) / 1000)->strftime('%B %d, %Y');
		}
	}
	return { readings => scalar @pts, latest => $latest, target => $target,
		slope_per_week => sprintf('%.3f', $slope * 7), days => $days, when => $when };
}

# "where was I at a moment" - the newest fix at or before it, named if we can
sub help_where($when) {
	my $target;
	if (defined $when && $when =~ /^\d{10,}$/) { $target = $when + 0; }
	else {
		# A written moment ("yesterday at 3pm") is on the person's clock, not the
		# box's UTC; parse it in the configured house zone.
		my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
		my $t = eval { str2time($when // '') };
		$restore_zone->() if ref $restore_zone eq 'CODE';
		$target = $t ? $t * 1000 : undef;
	}
	return { error => "I could not read the time '" . ($when // '') . "'." } unless $target;
	my $now = &subs::rightNow();
	$target = $now if $target > $now;
	my $row = &subs::db_query('select latitude, longitude, timestamp from continent where cast(timestamp as integer) <= ? and cast(timestamp as integer) <= ? and latitude is not null and latitude != ? order by cast(timestamp as integer) desc limit 1', $target, $now, '')->hash;
	return { when => $target, found => 0 } unless $row && $row->{'latitude'};
	my $at = localtime($row->{'timestamp'} / 1000)->strftime('%A, %B %d %Y at %I:%M%P');
	my $near = help_nearest_place($row->{'latitude'}, $row->{'longitude'});
	return {
		found => 1, latitude => $row->{'latitude'}, longitude => $row->{'longitude'},
		timestamp => $row->{'timestamp'}, at => $at,
		place => ($near ? &subs::format_name($near->{'app'}) : undef),
		place_km => ($near ? sprintf('%.3f', $near->{'km'}) : undef)
	};
}

# "how far did I walk", "what do I weigh" and the newer single readings -
# read from the fixes and the logged measurements, answered in the guide's own
# voice. `when` narrows a reading (last, trend, goal, last night) and `reading`
# names a measure for its newest value. The same arguments are taken by the
# /manager/help/measure route, so the screen and the wrist read one answer.
sub help_measure($measure, $period, $target, $when = undef, $reading = undef) {
	$measure = lc($measure // '');
	$period = lc($period // 'month');
	$when = lc($when // '');
	$reading = lc($reading // '');
	my $now = &subs::rightNow();
	my $person = '';
	if ($measure =~ /weight|weigh|step|sleep|mass|pounds?|lbs?|kilos?|kg|today|measured|measurements|reading|goal/ || length $reading) {
		$person = &subs::self_app()
			|| &subs::unformat_name(&subs::setting_grabber({ app => 'me', setting => 'my_name' }) || '')
			|| &subs::voice_funnel_self_app() || '';
	}
	return { error => 'I do not know whose measurements to read.' }
		if !length($person) && $measure =~ /^(?:today|measured|measurements|steps?|sleep|reading|step_goal)$/;
	# what was measured today: the day's readings, one line per measure, with
	# the steps summed and every other measure at its newest value
	if ($measure eq 'today' || $measure eq 'measured' || $measure eq 'measurements') {
		my ($from, $to) = &subs::period_bounds('day', $now);
		my $entries = &subs::_voice_funnel_measure_entries($person, $from, $to);
		return { measure => 'today', count => 0, error => 'You have not measured anything today.' } unless scalar @{$entries};
		my (%seen, %sum, %count, %latest, @order);
		foreach my $e ( @{$entries} ) {
			my $key = $e->{'key'};
			unless ($seen{$key}++) { push @order, $key; }
			$count{$key}++;
			$sum{$key} += 0 + $e->{'value'} if $e->{'value'} =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
			$latest{$key} = $e if !$latest{$key} || $e->{'ts'} >= $latest{$key}->{'ts'};
		}
		my @said;
		foreach my $key ( @order ) {
			my $label = eval { &subs::format_name($key) } || $key;
			my $unit = &subs::_voice_funnel_measure_unit($person, $key);
			$unit = '' if lc($unit) eq $key;
			my $value;
			if ($key eq 'steps' && $count{$key} > 1) { $value = &subs::_voice_funnel_measure_number($sum{$key}); }
			elsif ($latest{$key}) { $value = &subs::_voice_funnel_measure_number($latest{$key}->{'value'}); }
			next unless defined $value && length $value;
			push @said, $label . ' ' . $value . (length $unit ? ' ' . $unit : '');
		}
		return { measure => 'today', count => 0, error => 'You have not measured anything today.' } unless @said;
		return { measure => 'today', count => scalar @order, text => 'Today you measured ' . &subs::_voice_funnel_list(@said) . '.' };
	}
	# the newest value of a named measure
	if (length $reading) {
		my $key = &subs::_voice_funnel_measure_key($person, $reading);
		return { measure => 'reading', reading => $reading, count => 0, error => 'I have no readings for ' . $reading . '.' } unless length $key;
		my ($last);
		foreach my $e ( @{ &subs::_voice_funnel_measure_entries($person) } ) {
			next unless $e->{'key'} eq $key;
			$last = $e if !$last || $e->{'ts'} >= $last->{'ts'};
		}
		return { measure => 'reading', reading => $key, count => 0, error => 'I have no readings for ' . &subs::format_name($key) . '.' } unless $last;
		my $unit = &subs::_voice_funnel_measure_unit($person, $key);
		$unit = '' if lc($unit) eq $key;
		my $label = &subs::format_name($key);
		my $value = $last->{'value'};
		$value = &subs::_voice_funnel_measure_number($value) if $value =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
		my $at = localtime(int($last->{'ts'} / 1000))->strftime('%A, %B %d, %Y');
		my $text = 'Your latest ' . lc($label) . ' reading was ' . $value . (length $unit ? ' ' . $unit : '') . ' on ' . $at . '.';
		return { measure => 'reading', reading => $key, value => $last->{'value'}, timestamp => $last->{'ts'}, unit => $unit, text => $text };
	}
	# last night's sleep, only when a sleep measure is recorded
	if ($measure =~ /sleep/) {
		my $key = &subs::_voice_funnel_measure_key($person, 'sleep') || 'sleep';
		my ($last);
		foreach my $e ( @{ &subs::_voice_funnel_measure_entries($person, $now - 24 * 3600000, $now + 60000) } ) {
			next unless $e->{'key'} eq $key;
			$last = $e if !$last || $e->{'ts'} >= $last->{'ts'};
		}
		return { measure => 'sleep', key => $key, count => 0, error => 'I have no sleep reading for last night.' } unless $last;
		my $unit = &subs::_voice_funnel_measure_unit($person, $key);
		my $value = $last->{'value'};
		$value = &subs::_voice_funnel_measure_number($value) if $value =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
		my $text = ($unit =~ /^(?:h|hr|hrs|hour|hours)$/i)
			? 'You slept ' . $value . ' hours last night.'
			: 'Your sleep reading last night was ' . $value . (length $unit ? ' ' . $unit : '') . '.';
		return { measure => 'sleep', key => $key, value => $last->{'value'}, timestamp => $last->{'ts'}, unit => $unit, text => $text };
	}
	# steps in a period, or the step goal read by the budget calculator
	if ($measure =~ /^(?:steps?|step_goal)$/) {
		if ($when =~ /goal|target/ || $measure eq 'step_goal') {
			my $budget = eval { &subs::setting_grabber({ app => $person, setting => 'budget' }) } || '';
			return { measure => 'steps', when => 'goal', count => 0, error => 'You have no step goal set.' } unless $budget =~ /steps?/i;
			my $b = eval { &subs::budget_calculator({ app => $person, circumstance => 'steps', ts => 'this', timestamp => $now, budget => $budget }) } || {};
			return { measure => 'steps', when => 'goal', count => 0, error => 'I have no step readings today.' }
				if !$b->{'budgeted'} || $b->{'no_data'} || !$b->{'measure_readings'};
			my $target = &subs::_voice_funnel_measure_number($b->{'budgeted'});
			my $value = &subs::_voice_funnel_measure_number($b->{'value'});
			my $scope = $b->{'scope_name'} // 'day';
			my $on = ($b->{'on_track'} || '') eq 'yes' ? 'on track' : 'behind';
			my $text = 'Your step goal is ' . $target . ' a ' . lc($scope) . '; you are at ' . $value . ' today, so you are ' . $on . '.';
			return { measure => 'steps', when => 'goal', target => $b->{'budgeted'}, value => $b->{'value'}, on_track => ($b->{'on_track'} // ''), text => $text };
		}
		# the per-day average over the period, over the days that carry a
		# reading: a day with none is no data, not a zero in the mean
		if ($when =~ /^(?:average|avg|mean|per[_ ]?day|daily)$/) {
			my ($from, $to, $label) = &subs::period_span($period, $now);
			return { measure => 'steps', when => 'average', count => 0, error => 'I could not read that period.' }
				unless defined $from && defined $to;
			my $pts = &subs::_voice_funnel_measure_readings($person, 'steps', $from, $to);
			return { measure => 'steps', when => 'average', count => 0, error => 'I have no step readings ' . $label . '.' } unless scalar @{$pts};
			my (%day, %seen);
			foreach my $p ( @{$pts} ) {
				my $d = localtime(int($p->{'ts'} / 1000))->strftime('%Y-%m-%d');
				$day{$d} += $p->{'value'};
				$seen{$d} = 1;
			}
			my $days = scalar keys %seen;
			my $total = 0;
			$total += $_ for values %day;
			my $mean = $days ? $total / $days : 0;
			my $text = 'You averaged ' . &subs::_voice_funnel_measure_number($mean) . ' steps a day ' . $label
				. ', across ' . ($days == 1 ? 'one day' : $days . ' days') . ' with readings.';
			return { measure => 'steps', when => 'average', period => $period, count => $days,
				total => $total, value => $mean, text => $text };
		}
		# the day's steps by part of the day, for "when did I walk"
		if ($when =~ /^(?:parts?|part[_ ]?of[_ ]?day|by[_ ]?hour|hourly|breakdown|when)$/) {
			my ($from, $to) = &subs::period_bounds('day', $now);
			my $pts = &subs::_voice_funnel_measure_readings($person, 'steps', $from, $to);
			return { measure => 'steps', when => 'parts', count => 0, error => 'I have no step readings today.' } unless scalar @{$pts};
			my @order = (
				[ 'night', 0, 6 ], [ 'morning', 6, 12 ],
				[ 'afternoon', 12, 18 ], [ 'evening', 18, 24 ],
			);
			my (%sum, %seen);
			foreach my $p ( @{$pts} ) {
				my $hour = (localtime(int($p->{'ts'} / 1000)))[2];
				my ($part) = map { $_->[0] } grep { $hour >= $_->[1] && $hour < $_->[2] } @order;
				next unless defined $part;
				$sum{$part} += $p->{'value'};
				$seen{$part} = 1;
			}
			my @said = map { &subs::_voice_funnel_measure_number($sum{$_->[0]}) . ' steps in the ' . $_->[0] }
				grep { $seen{$_->[0]} } @order;
			return { measure => 'steps', when => 'parts', count => scalar @said, error => 'I have no step readings today.' }
				unless @said;
			my $text = 'Today you walked ' . &subs::_voice_funnel_list(@said) . '.';
			return { measure => 'steps', when => 'parts', count => scalar @said, text => $text };
		}
		my $unit = ($period =~ /^(day|week|month|year)$/) ? $period : 'day';
		my ($from, $to) = &subs::period_bounds($unit, $now);
		return { measure => 'steps', period => $unit, count => 0, error => 'I have no step readings.' } unless defined $from && defined $to;
		my $pts = &subs::_voice_funnel_measure_readings($person, 'steps', $from, $to);
		my $n = scalar @{$pts};
		my $sum = 0;
		$sum += $_->{'value'} for @{$pts};
		my $label = { day => 'today', week => 'this week', month => 'this month', year => 'this year' }->{$unit};
		return { measure => 'steps', period => $unit, count => 0, error => 'I have no step readings ' . $label . '.' } unless $n;
		return { measure => 'steps', period => $unit, count => $n, value => $sum, text => 'You took ' . &subs::_voice_funnel_measure_number($sum) . ' steps ' . $label . '.' };
	}
	if ($measure =~ /walk|distance|km|steps?|far/) {
		my $unit = ($period =~ /^(day|week|month|year)$/) ? $period : 'month';
		my ($start) = &subs::period_bounds($unit, $now);
		my ($km, $fixes) = help_walk_distance_km($start, $now);
		my $label = { day => 'today', week => 'this week', month => 'this month', year => 'this year' }->{$unit};
		my $text = sprintf('You have walked about %.1f km %s', $km, $label) . ($fixes ? ' (from ' . $fixes . ' place fixes).' : '.');
		return { measure => 'walk', period => $unit, km => sprintf('%.2f', $km), fixes => $fixes, text => $text };
	}
	if ($measure =~ /weight|pounds?|lbs?|kilos?|kg|mass/) {
		return { error => 'I do not know whose weight to read.' } unless $person;
		my $settings = &subs::settings_grabber({ app => $person });
		my $unit = 'lb';
		my $units = &subs::db_select('settings', ['value'], { app => $person, setting => 'unit' })->hashes;
		foreach my $u ( @{$units} ) {
			my $v = $u->{'value'};
			if ($v && $gb::measures->{$v} && grep { $_ eq 'weight' || $_ eq 'mass' } @{ $gb::measures->{$v}->{'types'} || [] }) { $unit = $v; last; }
		}
		if ($when =~ /^(?:last|latest|most recent)$/) {
			my ($last);
			foreach my $p ( @{ &subs::_voice_funnel_measure_readings($person, 'weight') } ) {
				$last = $p if !$last || $p->{'ts'} >= $last->{'ts'};
			}
			return { measure => 'weight', when => 'last', count => 0, error => 'I have no weight readings logged yet.' } unless $last;
			my $at = localtime(int($last->{'ts'} / 1000))->strftime('%A, %B %d, %Y');
			my $clock = &subs::_voice_funnel_agenda_clock($last->{'ts'});
			my $text = sprintf('You last weighed yourself on %s at %s: %s %s.', $at, $clock, &subs::_voice_funnel_measure_number($last->{'value'}), $unit);
			return { measure => 'weight', when => 'last', unit => $unit, value => $last->{'value'}, timestamp => $last->{'ts'}, text => $text };
		}
		# the all-time lightest or heaviest reading the house recorded
		if ($when =~ /^(?:low|lowest|least|lightest|minimum|min)$/
			|| $when =~ /^(?:high|highest|heaviest|maximum|max|most)$/) {
			my $high = $when =~ /^(?:high|highest|heaviest|maximum|max|most)$/;
			my $readings = &subs::_voice_funnel_measure_readings($person, 'weight');
			return { measure => 'weight', when => ($high ? 'high' : 'low'), count => 0, error => 'I have no weight readings logged yet.' }
				unless scalar @{$readings};
			my ($pick);
			foreach my $r ( @{$readings} ) {
				$pick = $r if !$pick || ($high ? $r->{'value'} > $pick->{'value'} : $r->{'value'} < $pick->{'value'});
			}
			my $at = localtime(int($pick->{'ts'} / 1000))->strftime('%A, %B %d, %Y');
			my $value = &subs::_voice_funnel_measure_number($pick->{'value'});
			my $text = $high
				? 'Your highest recorded weight was ' . $value . ' ' . $unit . ' on ' . $at . '.'
				: 'Your lowest recorded weight was ' . $value . ' ' . $unit . ' on ' . $at . '.';
			return { measure => 'weight', when => ($high ? 'high' : 'low'), unit => $unit, value => $pick->{'value'}, timestamp => $pick->{'ts'}, text => $text };
		}
		# the change between the reading at the start of the span and the latest;
		# a named span with the older "trend" word reads as this change too
		if ($when =~ /^(?:change|gain|gained|lost|loss|losing|difference)$/
			|| ($when =~ /trend/ && $period =~ /\d+\s*(?:minute|hour|day|week|month|year)/)) {
			my ($from, $to, $label) = &subs::period_span($period, $now);
			return { measure => 'weight', when => 'change', count => 0, error => 'I could not read that period.' }
				unless defined $from && defined $to;
			my $readings = &subs::_voice_funnel_measure_readings($person, 'weight');
			my ($base) = grep { $_->{'ts'} <= $from } reverse @{$readings};
			my @in = grep { $_->{'ts'} >= $from && (!defined $to || $_->{'ts'} <= $to) } @{$readings};
			$base = $in[0] if !$base && @in;
			my $latest = @in ? $in[-1] : (@{$readings} ? $readings->[-1] : undef);
			return { measure => 'weight', when => 'change', count => 0, error => 'I have no weight readings ' . $label . '.' }
				unless $base && $latest && $base->{'ts'} != $latest->{'ts'};
			my $delta = $latest->{'value'} - $base->{'value'};
			my $from_value = &subs::_voice_funnel_measure_number($base->{'value'});
			my $to_value = &subs::_voice_funnel_measure_number($latest->{'value'});
			my $from_at = localtime(int($base->{'ts'} / 1000))->strftime('%B %d, %Y');
			my $to_at = localtime(int($latest->{'ts'} / 1000))->strftime('%B %d, %Y');
			my $text;
			if (abs($delta) < 0.05) {
				$text = 'Your weight is about the same ' . $label . ', at ' . $to_value . ' ' . $unit . '.';
			}
			else {
				my $dir = $delta > 0 ? 'gained' : 'lost';
				$text = 'You have ' . $dir . ' ' . &subs::_voice_funnel_measure_number(abs($delta)) . ' ' . $unit
					. ' ' . $label . ', from ' . $from_value . ' ' . $unit . ' on ' . $from_at
					. ' to ' . $to_value . ' ' . $unit . ' on ' . $to_at . '.';
			}
			return { measure => 'weight', when => 'change', unit => $unit, delta => $delta,
				from => $base->{'value'}, from_ts => $base->{'ts'}, value => $latest->{'value'},
				timestamp => $latest->{'ts'}, text => $text };
		}
		if (!$target) {
			my $budgets = &subs::db_select('settings', ['value'], { app => $person, setting => 'budget' })->hashes;
			foreach my $b ( @{$budgets} ) {
				if (($b->{'value'} || '') =~ /([0-9.]+)\s*weight/i) { $target = $1; last; }
			}
		}
		my $proj = help_weight_projection($person, $target);
		my $text;
		if (!$proj->{'readings'}) { $text = 'I have no weight readings logged yet.'; }
		else {
			my $latest = $proj->{'latest'};
			my $rate = abs($proj->{'slope_per_week'} + 0);
			my $dir = $proj->{'slope_per_week'} >= 0 ? 'gaining' : 'losing';
			if (defined $target && $target ne '' && $proj->{'days'}) {
				$text = sprintf("You are at %.1f %s and %s about %.1f %s a week. At that pace you would reach %s %s around %s (about %d days).", $latest, $unit, $dir, $rate, $unit, $target, $unit, $proj->{'when'}, $proj->{'days'});
			}
			elsif (defined $target && $target ne '') {
				$text = sprintf("You are at %.1f %s. The trend has been flat or moving away from %s %s recently, so I cannot say when you would reach it.", $latest, $unit, $target, $unit);
			}
			else {
				$text = sprintf("You are at %.1f %s, %s about %.1f %s a week.", $latest, $unit, $dir, $rate, $unit);
			}
		}
		return { measure => 'weight', unit => $unit, target => $target, %{$proj}, text => $text };
	}
	return { error => 'I can only measure walking distance and weight so far.' };
}

# "play <x>" - run the music app's own folder walk (Music::music_search) over
# every known location, then name what was asked for. The library's shape is the
# answer: a bare artist is every track by it, an album (with or without the
# artist, "and" or "&", punctuation ignored) is that one folder's tracks in
# order, and a track is its album starting at that track so playback carries on
# through the release. Only when none of those names one thing does the older
# word search (all the words in the path, best match first) run. Hands back the
# ordered list to play. Shared by the guide's route and the remote command
# channel.
sub help_music_file($c, $q, $shuffle, $add = 0) {
	$q = '' unless defined $q;
	$q =~ s/^\s+//; $q =~ s/\s+$//;
	$add = $add ? 1 : 0;
	# "add <x> to the playlist" (or the queue) is a different request from
	# "play <x>": the named track goes into the list already playing instead of
	# replacing it, so the rest of that list follows. Strip the wrapper here so
	# the same resolver names the track.
	if ($q =~ /^\s*(?:please\s+)?(?:add|put|append)\s+(.+?)\s+(?:to|in|into)\s+(?:the\s+|my\s+|our\s+)?(?:playlist|queue|list)\s*$/i) {
		$q = $1; $add = 1;
	}
	elsif ($q =~ /^\s*(?:please\s+)?queue\s+(?:up\s+)?(.+?)\s*$/i) {
		$q = $1; $add = 1;
	}
	# the model may pass the person's words with the verb still on them
	$q =~ s/^\s*(?:please\s+)?(?:play|start|listen\s+to|put\s+on)\s+//i;
	$q =~ s/\s+(?:for\s+me|please)\s*$//i;
	$q =~ s/^\s+//; $q =~ s/\s+$//;
	return { q => $q, found => 0 } unless length $q;
	$shuffle = $shuffle ? 1 : 0;
	my $unlocked = &help_media_revealed(&media_unlock_device($c)) ? 1 : 0;
	my $settings = &subs::settings_grabber({ app => 'music' });
	# The guide searches the whole library, not the music window's browsing pick:
	# music_search reads a selected artist or album as *the folder set to walk*,
	# so with one artist lit the guide answered "found nothing" while the file
	# sat in the library ("The Test Band Track Eight" against a lit ac/dc). The
	# person's own words are the scope here.
	$settings->{'artist'} = [];
	$settings->{'album'} = [];
	my $misc = &misc_setting_list();
	my @every = sort grep { /_location$/ } keys %{ &music_machine_settings($misc) };
	my $port = $c->req->url->base->port;
	my $res = &music_search({ settings => $settings, c => $c, now_playing => {}, port => $port, misc_settings => $misc, return_files => 1, folders => \@every, permissive => $unlocked });
	my @files = @{ $res->{'files'} || [] };

	# One spelling to compare in: lowercase, "&" said the way the person says it,
	# every run of punctuation or space flattened to one space. Both the query and
	# the library names go through this, so case, "and"/"&" and a hyphen do not
	# hide a match.
	my $norm = sub {
		my $s = lc($_[0] // '');
		$s =~ s/&/ and /g;
		$s =~ s/[^a-z0-9]+/ /g;
		$s =~ s/^\s+//; $s =~ s/\s+$//;
		$s =~ s/\s+/ /g;
		return $s;
	};
	my $stem_of = sub {
		my $base = $_[0] // '';
		$base =~ s{.*/}{};
		$base =~ s/\.enc$//i;
		$base =~ s/\.[a-z0-9]+$//i;
		return $base;
	};

	# The library's own shape: one folder is one album, its parent is the artist.
	# Grouping by the whole folder path keeps two libraries' same-named albums
	# apart. The files keep the walk's order, which is the album's order.
	my (@album_order, %album_at);
	foreach my $f ( @files ) {
		next unless defined $f && length $f;
		my $p = $f; $p =~ s{\\}{/}g;
		my @seg = split m{/}, $p;
		my $base = pop @seg;
		next unless defined $base && length $base;
		my $dir = join '/', @seg;
		my $album = @seg ? $seg[-1] : '';
		my $artist = @seg > 1 ? $seg[-2] : '';
		unless (exists $album_at{$dir}) {
			$album_at{$dir} = { artist => $artist, album => $album, files => [] };
			push @album_order, $dir;
		}
		push @{$album_at{$dir}->{'files'}}, $f;
	}

	# What the words name. artist+album and album+artist are a strong album
	# request; a bare album title is weak and only counts when one album has it.
	# A bare artist name stays an artist request even when an album shares it.
	my $q_n = $norm->($q);
	my (@album_strong, @album_weak, %artist_named, %artist_dirs);
	foreach my $dir ( @album_order ) {
		my $a = $album_at{$dir};
		my $artist_n = $norm->($a->{'artist'});
		my $album_n = $norm->($a->{'album'});
		if (length $artist_n) {
			$artist_named{$artist_n} = 1;
			push @{ $artist_dirs{$artist_n} }, $dir;
		}
		next unless length $album_n;
		my $join = $norm->($a->{'artist'} . ' ' . $a->{'album'});
		my $join_rev = $norm->($a->{'album'} . ' ' . $a->{'artist'});
		if ($q_n eq $join || $q_n eq $join_rev) { push @album_strong, $dir; }
		elsif ($q_n eq $album_n) { push @album_weak, $dir; }
	}
	my $artist_only = (!@album_strong && $artist_named{$q_n}) ? 1 : 0;

	my (@resolved, $kind, $start_file);
	if (!$artist_only && scalar @album_strong == 1) {
		@resolved = @{ $album_at{$album_strong[0]}->{'files'} };
		$kind = 'album';
	}
	elsif (!$artist_only && scalar @album_strong > 1) {
		# one artist and album in two libraries: both albums, as a list
		@resolved = map { @{ $album_at{$_}->{'files'} } } @album_strong;
		$kind = 'album';
	}
	elsif (!$artist_only && scalar @album_weak == 1) {
		@resolved = @{ $album_at{$album_weak[0]}->{'files'} };
		$kind = 'album';
	}
	elsif (!$artist_only && !@album_strong && !@album_weak) {
		# A track name: load its album and start at that track, so the next track
		# follows instead of silence after the one song. A title repeated across
		# albums is not guessed at; neither is a lone file in a folder (it is not
		# an album).
		my @track_hits;
		foreach my $dir ( @album_order ) {
			my $a = $album_at{$dir};
			my $in = $a->{'files'};
			for my $i ( 0 .. $#{$in} ) {
				my $stem = $stem_of->($in->[$i]);
				# a leading track number is the album's ordering, not its name
				my $bare = $stem; $bare =~ s/^\s*\d+[\s._-]+//;
				my $track_n = $norm->($stem);
				my $bare_n = $norm->($bare);
				my @cand = ($track_n, $bare_n);
				push @cand, $norm->($a->{'artist'} . ' ' . $bare);
				push @cand, $norm->($a->{'album'} . ' ' . $bare);
				push @cand, $norm->($a->{'artist'} . ' ' . $a->{'album'} . ' ' . $bare);
				next unless grep { length $_ && $_ eq $q_n } @cand;
				push @track_hits, { dir => $dir, index => $i };
			}
		}
		if (scalar @track_hits == 1) {
			my $hit = $track_hits[0];
			my $in = $album_at{$hit->{'dir'}}->{'files'};
			if (scalar @{$in}) {
				# The album is the playlist: load all of it and start at the named
				# track, so the next track follows instead of silence after one song.
				@resolved = @{$in};
				$start_file = $in->[$hit->{'index'}];
				$kind = 'track';
			}
		}
	}

	# A spoken name can misspell what the library holds: "Sufjahn Stevens" is
	# "Sufjan Stevens". Only after every exact shape missed do we compare the
	# words with a small edit budget, and only a name that wins by a clear
	# margin is trusted - two close names are a question, not a guess.
	if (!$artist_only && !@resolved) {
		my $word_edits = sub {
			my ($a, $b) = @_;
			return 0 if $a eq $b;
			my ($la, $lb) = (length $a, length $b);
			return 99 if $la < 3 || $lb < 3;
			return 99 if abs($la - $lb) > 2;
			# Damerau-Levenshtein: an adjacent swap ("bnad" for "band") is
			# one slip of the tongue, not two edits.
			my @d;
			for my $i ( 0 .. $la ) { $d[$i][0] = $i; }
			for my $j ( 0 .. $lb ) { $d[0][$j] = $j; }
			for my $i ( 1 .. $la ) {
				for my $j ( 1 .. $lb ) {
					my $cost = substr($a, $i - 1, 1) eq substr($b, $j - 1, 1) ? 0 : 1;
					my $v = $d[$i - 1][$j] + 1;
					my $ins = $d[$i][$j - 1] + 1;
					my $sub = $d[$i - 1][$j - 1] + $cost;
					$v = $ins if $ins < $v;
					$v = $sub if $sub < $v;
					if ($i > 1 && $j > 1
						&& substr($a, $i - 1, 1) eq substr($b, $j - 2, 1)
						&& substr($a, $i - 2, 1) eq substr($b, $j - 1, 1)) {
						my $tr = $d[$i - 2][$j - 2] + 1;
						$v = $tr if $tr < $v;
					}
					$d[$i][$j] = $v;
				}
			}
			return $d[$la][$lb];
		};
		my $near_name = sub {
			my ($qname, $cname) = @_;
			my $qn = $norm->($qname);
			my $cn = $norm->($cname);
			return 0 unless length $qn && length $cn;
			return 1 if $qn eq $cn;
			my @qt = grep { length } split / /, $qn;
			my @ct = grep { length } split / /, $cn;
			return 0 unless @qt && scalar @qt == scalar @ct;
			# pair the words by their closest spelling first
			my @pair;
			for my $i ( 0 .. $#qt ) {
				for my $j ( 0 .. $#ct ) {
					push @pair, [ $i, $j, $word_edits->($qt[$i], $ct[$j]) ];
				}
			}
			@pair = sort { $a->[2] <=> $b->[2] || $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] } @pair;
			my (%used_q, %used_c);
			my ($edits, $chars) = (0, 0);
			foreach my $p ( @pair ) {
				next if $used_q{$p->[0]} || $used_c{$p->[1]};
				$used_q{$p->[0]} = 1;
				$used_c{$p->[1]} = 1;
				my $d = $p->[2];
				return 0 if $d > 2;
				my $lq = length $qt[$p->[0]];
				my $lc = length $ct[$p->[1]];
				my $longest = $lq > $lc ? $lq : $lc;
				return 0 if $longest >= 3 && (1 - $d / $longest) < 0.75;
				$edits += $d;
				$chars += $longest;
			}
			return 0 unless scalar(keys %used_q) == scalar(@qt);
			return $chars ? (1 - $edits / $chars) : 0;
		};

		my (@near_artist, @near_album, @near_track);
		foreach my $artist_n ( sort keys %artist_dirs ) {
			my $s = $near_name->($q, $artist_n);
			push @near_artist, { key => 'artist:' . $artist_n, name => $artist_n, score => $s,
				dirs => $artist_dirs{$artist_n} }
				if $s >= 0.8;
		}
		my %album_at_near;
		foreach my $dir ( @album_order ) {
			my $a = $album_at{$dir};
			my $album_n = $norm->($a->{'album'});
			next unless length $album_n;
			my $s = $near_name->($q, $album_n);
			my $sj = $near_name->($q, $a->{'artist'} . ' ' . $a->{'album'});
			$s = $sj if $sj > $s;
			next unless $s >= 0.8;
			# two artists' albums of one name stay two names, never merged
			my $key = $norm->($a->{'artist'}) . '|' . $album_n;
			if (!$album_at_near{$key}) {
				$album_at_near{$key} = { key => 'album:' . $key, name => $album_n, score => $s,
					dirs => [$dir] };
				push @near_album, $album_at_near{$key};
			}
			else {
				push @{ $album_at_near{$key}->{'dirs'} }, $dir;
				$album_at_near{$key}->{'score'} = $s if $s > $album_at_near{$key}->{'score'};
			}
		}
		foreach my $dir ( @album_order ) {
			my $a = $album_at{$dir};
			my $in = $a->{'files'};
			for my $i ( 0 .. $#{$in} ) {
				my $stem = $stem_of->($in->[$i]);
				my $bare = $stem;
				$bare =~ s/^\s*\d+[\s._-]+//;
				my $bn = $norm->($bare);
				next unless length $bn;
				my $s = $near_name->($q, $bare);
				push @near_track, { key => 'track:' . $dir . ':' . $i, name => $bn, score => $s,
					dir => $dir, index => $i }
					if $s >= 0.8;
			}
		}
		my @near = (
			(map { [ 'artist', $_ ] } @near_artist),
			(map { [ 'album', $_ ] } @near_album),
			(map { [ 'track', $_ ] } @near_track),
		);
		@near = sort { $b->[1]->{'score'} <=> $a->[1]->{'score'} } @near;
		if (@near) {
			my ($fk, $best) = @{ $near[0] };
			my $clear = 1;
			foreach my $cand ( @near[1 .. $#near] ) {
				# a different name this close to the best is a guess, not a match
				if ($cand->[1]->{'key'} ne $best->{'key'}
					&& $cand->[1]->{'score'} >= $best->{'score'} - 0.05) {
					$clear = 0;
					last;
				}
			}
			if ($clear && $fk eq 'artist') {
				my %want = map { $_ => 1 } @{ $best->{'dirs'} || [] };
				my @list;
				foreach my $dir ( @album_order ) {
					push @list, @{ $album_at{$dir}->{'files'} } if $want{$dir};
				}
				if (@list) {
					@resolved = @list;
					$kind = 'artist';
				}
			}
			elsif ($clear && $fk eq 'album') {
				my %want = map { $_ => 1 } @{ $best->{'dirs'} || [] };
				my @list;
				foreach my $dir ( @album_order ) {
					push @list, @{ $album_at{$dir}->{'files'} } if $want{$dir};
				}
				if (@list) {
					@resolved = @list;
					$kind = 'album';
				}
			}
			elsif ($clear && $fk eq 'track') {
				my $in = $album_at{$best->{'dir'}}->{'files'};
				if (scalar @{$in}) {
					@resolved = @{$in};
					$start_file = $in->[$best->{'index'}];
					$kind = 'track';
				}
			}
		}
	}

	my (@all, $same_order, $found);
	if (@resolved) {
		@all = @resolved;
		$found = scalar @resolved;
		# the resolved list is already in album order; keep the player from
		# re-sorting a track-first list back to the top of the album
		$same_order = 1;
	}
	else {
		# The older word search: every word somewhere in the path, the words
		# landing earliest being the tighter match (the artist folder holds the
		# artist, the track name holds the song), a shorter path breaking a tie.
		# An artist-only "The Test Band" lands here, as does a title two albums
		# share, so the broader answer is kept rather than a guess.
		my @words = grep { length } split /\s+/, lc $q;
		my @hits;
		foreach my $f ( @files ) {
			my $lf = lc $f;
			my $ok = 1;
			my $last = -1;
			foreach my $w ( @words ) {
				my $at = index($lf, $w);
				if ($at < 0) { $ok = 0; last; }
				$last = $at if $at > $last;
			}
			next unless $ok;
			push @hits, { file => $f, last => $last };
		}
		return { q => $q, found => 0 } unless @hits;
		$found = scalar @hits;
		my @ranked = sort { $a->{'last'} <=> $b->{'last'} || length($a->{'file'}) <=> length($b->{'file'}) } @hits;
		my @ranked_files = map { $_->{'file'} } @ranked;
		$same_order = 0;
		$kind = $artist_only ? 'artist' : 'search';
		# A lone match inside a folder is a track on an album: queue the folder
		# from that track, so a word the naming map did not settle still does not
		# stop after one song.
		if (scalar @ranked_files == 1) {
			my $hit = $ranked_files[0];
			my $dir_of = sub {
				my $p = $_[0] // '';
				$p =~ s{\\}{/}g;
				$p =~ s{/[^/]*$}{};
				return $p;
			};
			my $hdir = $dir_of->($hit);
			my @folder = grep { $dir_of->($_) eq $hdir } @files;
			if (scalar @folder > 1) {
				@all = @folder;
				$start_file = $hit;
				$same_order = 1;
				$kind = 'track';
			}
			else { @all = @ranked_files; }
		}
		else { @all = @ranked_files; }
	}

	# Every match rides along, so "watch friends" plays the whole show rather
	# than one episode. The player splices its queue to the max_files setting, so
	# only what it will actually play is handed over; a requested shuffle happens
	# here, and same_order keeps the player from re-sorting it away.
	my $max = &subs::setting_grabber({ app => 'misc', setting => 'max_files' }) || 30;
	@all = @all[0 .. $max - 1] if scalar @all > $max;
	# a named track must still be in the list it starts from
	if (defined $start_file && !grep { defined $_ && $_ eq $start_file } @all) {
		unshift @all, $start_file;
		pop @all if scalar @all > $max;
	}
	if ($shuffle && scalar @all > 1) {
		@all = shuffle(@all);
		$same_order = 1;
	}
	return { q => $q, found => 0 } unless @all;

	# "add <x> to the playlist": put the named track into the list already
	# playing, after the row the player last reported, instead of replacing it.
	# With no remembered queue there is nothing to add to, so the album above is
	# the new list. The track starts now and the rest of the playlist follows.
	if ($add) {
		my $remembered = eval { &music_queue_recall($settings, $unlocked) } || {};
		my @queue = @{ (ref $remembered->{'files'} eq 'ARRAY') ? $remembered->{'files'} : [] };
		if (@queue) {
			my %in = map { $_ => 1 } @queue;
			my @wanted = ($kind eq 'track' && defined $start_file) ? ($start_file) : @all;
			my @added = grep { defined $_ && length $_ && !$in{$_} } @wanted;
			my $player = eval { &subs::cache_get({ app => 'music', context => 'player' }) } || {};
			my $now = $player->{'file'} // '';
			my $at = -1;
			for my $i ( 0 .. $#queue ) { if (($queue[$i] // '') eq $now) { $at = $i; last; } }
			# after the playing row; with nothing playing, at the end
			splice @queue, ($at >= 0 ? $at + 1 : scalar @queue), 0, @added if @added;
			@all = @queue;
			$start_file = (defined $start_file && $in{$start_file}) ? $start_file
				: (@added ? $added[0] : $all[0]);
			$same_order = 1;
			$kind = 'track';
			$found = scalar @all;
		}
	}

	my $file = (defined $start_file) ? $start_file : $all[0];
	$file = $all[0] unless grep { defined $_ && $_ eq $file } @all;
	my $title = $file;
	$title =~ s{.*/}{};
	$title =~ s/\.[a-z0-9]+$//i;
	return { q => $q, found => $found, kind => ($kind || 'search'), start => $file,
		file => $file, title => $title, files => \@all, same_order => $same_order,
		add => ($add ? 1 : 0) };
}

# A name a write route was handed by our own client or by the model. An id wins
# over a name, so a rename is not an identity change; a name that now means more
# than one thing asks instead of acting on the wrong one. An exact app key the
# client sent is trusted even when the name is ambiguous, because a key is not a
# guess. A name nothing matches is handed back unchanged: stage may be naming an
# app that does not exist yet.
# exact => 1 is for a create: there a partial name is a new thing being named,
# not a shorthand for an old one, so only the key itself (or an id) is accepted.
sub guide_request_app {
	my ($app, $app_uuid, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$app = '' unless defined $app;
	$app_uuid = '' unless defined $app_uuid;
	my $key = &subs::unformat_name($app);
	if (length $app_uuid) {
		my $row = eval { &subs::db_query("select app from settings where setting = 'construct_uuid' and value = ? limit 1", $app_uuid)->hash };
		return { ok => 1, app => $row->{'app'}, uuid => $app_uuid } if $row && length($row->{'app'} || '');
	}
	my $r = &guide_resolve_target($app, kind => 'app');
	if ($r->{'ok'}) {
		my $score = $r->{'target'}->{'score'} || 0;
		return { ok => 1, app => $r->{'target'}->{'app'}, uuid => $r->{'target'}->{'uuid'} || '' }
			if !$opts->{'exact'} || $score >= 100;
	}
	my $cands = $r->{'candidates'} || [];
	my $top = @{$cands} ? ($cands->[0]->{'score'} || 0) : 0;
	if (length $key) {
		my @exact = grep { ($_->{'app'} || '') eq $key && ($_->{'score'} || 0) >= 60 } @{$cands};
		return { ok => 1, app => $key, uuid => $exact[0]->{'uuid'} || '' } if scalar @exact == 1;
	}
	# an exact tie is a question in both modes; a fuzzy or prefix tie is only a
	# question when the route meant an existing construct
	if (($r->{'reason'} || '') eq 'ambiguous' && (!$opts->{'exact'} || $top >= 100)) {
		return { ok => 0, ask => &guide_ask_candidates($app, $cands)->{'text'} };
	}
	return { ok => 1, app => $key, uuid => '' };
}

# The peer's built-in surface: the guide tools remote_command_execute runs
# directly. The registry row's `peer` flag names them (open_app, close_app,
# play_music, measure, where_when, say, ask, done), so one list feeds both the
# prompt and the verb gate: a verb cannot be offered without somewhere to run,
# and cannot be run without being offered. A cross-machine guide tool is flagged
# `peer` in perl/gb/03_engines_and_tools.pl and given a branch in
# remote_command_execute (docs/voice-funnel.md).
#
# The rest of the peer surface is compiled and needs no change here:
# $remote_peer_verbs adds every approved definition whose compiled
# capabilities all declare `peer` (help::definition_verb_names), every
# approved binding (help::binding_verb_names), and every learned verb, exactly
# as the Guide and voice allow-lists read them. A binding is a closed primitive
# the peer executor can run through guide_verb_execute, so it belongs here too:
# the prompt already offers it, and without this hash the gate refused the same
# name.
#
# `peer` is registry data, not a compiled surface: capability_lang_emit_guide_tool
# writes the generic `tool` primitive and %CAP_PRIM_SURFACE keeps `tool` off the
# peer surface, so a compiled guide tool still carries `voice guide associate
# script` and never `peer`. The emitter copies the flag from the fallback rows
# into the generated module, and this projection reads it; t/641 pins the set.
# The projection is a closure, not a load-time snapshot: perl/gb/03 runs before
# this part in the boot, but a harness that loads Part28 first would freeze an
# empty list here. Read the registry each time the peer rail asks.
my $_remote_peer_guide_verbs = sub {
	return map { $_->{'name'} }
		grep { ref $_ eq 'HASH' && $_->{'peer'} && !$_->{'planned'} } @gb::guide_tools;
};

# The peer allow-list at runtime, from the same records the other surfaces read:
# the registry-flagged guide tools, the compiled definitions that declare
# `peer`, the approved bindings, and the learned verbs this executor runs. Both
# the prompt and the gate take this hash, so neither can offer a verb the other
# refuses.
my $remote_peer_verbs = sub {
	my %verbs = map { $_ => 1 } $_remote_peer_guide_verbs->();
	my @defs = @{ (eval { &help::definition_verb_names('peer') }) || [] };
	foreach my $d ( @defs ) {
		next unless ref $d eq 'HASH';
		my $name = $d->{'name'} // '';
		$verbs{$name} = 1 if $name =~ /^[a-z][a-z0-9_]{1,40}$/;
	}
	my @bindings = @{ (eval { &help::binding_verb_names() }) || [] };
	foreach my $b ( @bindings ) {
		next unless ref $b eq 'HASH';
		my $name = $b->{'name'} // '';
		$verbs{$name} = 1 if $name =~ /^[a-z][a-z0-9_]{1,40}$/;
	}
	my @learned = @{ (eval { &help::learned_verbs() }) || [] };
	foreach my $v ( @learned ) {
		next unless ref $v eq 'HASH';
		my $name = $v->{'name'} // '';
		$verbs{$name} = 1 if $name =~ /^[a-z][a-z0-9_]{1,40}$/;
	}
	return \%verbs;
};

sub remote_command_run($c, $data) {
	my $text = $data->{'text'} // '';
	my $verb = $data->{'verb'} // '';
	my $args = $data->{'args'};
	$args = eval { decode_json $args } if !ref $args && defined $args && length $args;
	$args = {} unless ref $args eq 'HASH';
	my $action;
	if ($verb) {
		my $live = $remote_peer_verbs->();
		# qa_install is a machine action, not a Guide verb: the Configure panel
		# sends it over this same signed rail to prepare the target's QA
		# environment. qa_retime and qa_run_now are the same kind of action -
		# they write a timer drop-in and start a unit on the machine the house
		# chose. release_probe and release_now are the same kind of action too:
		# a machine with no promotion service asks its peers which one has it,
		# then hands that machine the release. None is offered to the model.
		return { ok => 0, error => 'unknown verb: ' . $verb }
			unless $live->{$verb}
				|| $verb eq 'qa_install'
				|| $verb eq 'qa_retime'
				|| $verb eq 'qa_run_now'
				|| $verb eq 'release_probe'
				|| $verb eq 'release_now';
		$action = { action => $verb, %{$args} };
	}
	elsif (length $text) {
		# the peer's own guide reads it, so the command stays on that machine
		my $model = $data->{'model'} || &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
		return { ok => 0, error => 'no agent on this machine to read that' } unless $model;
		# The same peer set the verb gate uses: the built-in verbs this executor
		# runs, plus the compiled definitions that declare `peer` and the learned
		# verbs. The prompt cannot name an action whose effect has nowhere to go.
		my $system = &help::actions_prompt($remote_peer_verbs->(), undef, '', 1, 'peer', undef, 'trusted') . "\n\nRight now it is " . localtime(&subs::rightNow() / 1000)->strftime('%A, %B %d %Y, %I:%M%P') . ".\n";
		# The peer rail is a trusted house rail; the house padlock is its door.
		# Only a health turn reads the projection, and only while the house is
		# unlocked - an unrelated command or a locked house reads no health fact.
		if (&subs::_voice_health_interest($text)) {
			my $locked = eval { &Manager::padlock_global_locked() };
			$system .= &subs::health_logic_projection_block('peer', {
				since => &subs::rightNow() - 7 * 24 * 3600 * 1000,
				allow => (defined $locked && !$locked) ? 1 : 0,
			});
		}
		my ($out) = &subs::evaluation_model_call_role('help_assistant', $system, 'USER: ' . $text . "\n\nReply with the single JSON action.", &subs::ai_role_thinking_effective('help_assistant'), { json => 1 });
		$action = $out ? &subs::json_from_model($out) : undef;
		return { ok => 0, error => 'the guide returned nothing readable' } unless $action && $action->{'action'};
	}
	else {
		return { ok => 0, error => 'send text, or a verb' };
	}
	my $obs = remote_command_execute($c, $action);
	return { ok => 1, action => $action, observation => $obs };
}

# A relay answer can be lost while the command still lands: a phone's request
# times out, a peer's route is slow, or the response is cut on the way back. The
# player's own state is the proof. Read it a few times, because the browser
# writes the cache after the transport command reaches it.
sub guide_music_remote_playing($c, $uuid, $tries = undef) {
	$tries = 1 unless defined $tries && $tries =~ /^\d+$/ && $tries > 0;
	my $state;
	foreach my $try (1 .. $tries) {
		select(undef, undef, undef, $try == 1 ? 0.4 : 0.3);
		my $r = eval { &music_remote_get($c, $uuid, '/music/transport_state', {}) };
		next unless ref $r eq 'HASH' && $r->{'ok'} && $r->{'playing'};
		my $title = $r->{'title'} // '';
		$title = $r->{'file'} // '' unless length $title;
		$state = { %{$r}, title => $title };
		last;
	}
	return $state;
}

# A relay's own words for "the request may still be on its way". Only these
# leave the play uncertain; a "found nothing to play" is a real answer.
sub guide_music_remote_uncertain($error) {
	return 0 unless defined $error && length "$error";
	return ("$error" =~ /(?:did not answer|not reachable|no answer|no route|transport|connection|connect|timed? out|timeout|refused)/i) ? 1 : 0;
}

# A play that names another machine is one answer for both the top-level
# executor and a program step. The structured result names what happened and
# whether it succeeded. Returns undef when no machine was named (or the name is
# this machine), so the caller keeps its local play path. It never calls the
# local primitive, so a program step cannot recurse back into itself.
sub guide_play_music_machine_result($c, $action) {
	$action = {} unless ref $action eq 'HASH';
	my $named = $action->{'machine'} // '';
	$named = '' if ref $named;
	$named =~ s/^\s+|\s+$//g;
	return undef unless length $named && $named !~ /^(?:local|me|this|here)$/i;
	my $q = $action->{'query'} // '';
	$q = '' if ref $q;
	$q =~ s/^\s+|\s+$//g;
	my $uuid = &Manager::remote_machine_by_words($named);
	$uuid = $named unless length $uuid;
	my $row = eval { &music_remote_row($uuid) };
	unless ($row && $row->{'uuid'}) {
		my $speech = 'I could not find a reachable machine called "' . $named . '".';
		return { ok => 0, error => $speech, speech => $speech,
			machine => $named, target => $uuid, path => '' };
	}
	my $label = $row->{'hostname'} || $row->{'fqdn'} || $named;
	my $me = eval { &subs::signatorial_designer() } || '';
	return undef if length $me && (($row->{'signatorial'} // '') eq $me);
	if ($q =~ /^(?:the music|some music|a thing|music|something|anything|stuff|it|that|this|more)$/i) {
		my $reply = eval { &music_remote_send($c, $uuid, '/music/transport', { action => 'play' }) }
			|| { ok => 0, error => 'that machine did not answer' };
		unless ($reply->{'ok'}) {
			my $state = &guide_music_remote_playing($c, $uuid);
			if ($state) {
				return {
					ok => 1, verified => 1, recovered => 1,
					speech => 'The music is playing on ' . $label . '.',
					machine => $label, target => $uuid, path => '/music/transport', action => 'play',
					title => ($state->{'title'} // ''),
				};
			}
			my $error = $reply->{'error'} || ('I could not reach ' . $label . '.');
			if (&guide_music_remote_uncertain($error)) {
				my $speech = 'I sent the resume to ' . $label
					. ', but it did not confirm in time. It may still be starting.';
				return { ok => 1, uncertain => 1, error => $error, speech => $speech,
					machine => $label, target => $uuid, path => '/music/transport', action => 'play' };
			}
			return { ok => 0, error => $error, speech => $error,
				machine => $label, target => $uuid, path => '/music/transport', action => 'play' };
		}
		return {
			ok => 1,
			speech => 'Resumed the music on ' . $label . '.',
			machine => $label, target => $uuid, path => '/music/transport', action => 'play',
		};
	}
	my $reply = eval {
		&music_remote_send($c, $uuid, '/music/play_search', {
			query => $action->{'query'},
			shuffle => ($action->{'shuffle'} ? 1 : 0),
			add => ($action->{'add'} ? 1 : 0),
		})
	} || { ok => 0, error => 'that machine did not answer' };
	my $reply_ok = $reply->{'ok'} ? 1 : 0;
	my $add = $reply->{'add'} ? 1 : 0;
	my $playing = $reply->{'playing'};
	# The peer reads its own player back before answering, so a delivered play
	# usually carries `playing`. An unconfirmed play or a lost reply gets one
	# more look at the player before the answer calls it a failure.
	my $state;
	if (!$reply_ok
		|| (!$add && defined $playing && !$playing)) {
		my $error = $reply->{'error'} // '';
		$state = &guide_music_remote_playing($c, $uuid)
			if !$reply_ok && &guide_music_remote_uncertain($error);
		$state = &guide_music_remote_playing($c, $uuid, 2)
			if $reply_ok && !$add && !$playing;
	}
	if (!$reply_ok) {
		my $error = $reply->{'error'} || ('I could not play that on ' . $label . '.');
		if ($state) {
			my $title = $state->{'title'} // '';
			return {
				ok => 1, verified => 1, recovered => 1,
				speech => 'now playing ' . (length $title ? $title : 'your music') . ' on ' . $label,
				machine => $label, target => $uuid, path => '/music/play_search',
				action => 'play_music', query => $action->{'query'},
			};
		}
		$error = 'found nothing to play on ' . $label if $error eq 'found nothing to play';
		if (&guide_music_remote_uncertain($error)) {
			my $speech = 'I sent it to ' . $label
				. ', but it did not confirm in time. It may still be starting.';
			return { ok => 1, uncertain => 1, error => $error, speech => $speech,
				machine => $label, target => $uuid, path => '/music/play_search',
				action => 'play_music', query => $action->{'query'} };
		}
		return { ok => 0, error => $error, speech => $error,
			machine => $label, target => $uuid, path => '/music/play_search',
			action => 'play_music', query => $action->{'query'} };
	}
	my $title = $reply->{'title'} // '';
	my $count = 0 + ($reply->{'count'} // 0);
	my $playing_title = $reply->{'playing_title'} // '';
	my $verified = (defined $playing && $playing) ? 1 : 0;
	if (defined $playing && !$playing && !$add) {
		if ($state) {
			$playing_title = $state->{'title'} // '';
			$verified = 1;
		}
		else {
			my $speech = 'I found ' . (length $title ? $title : 'it') . ' on ' . $label
				. ', but it has not started playing yet.';
			return { ok => 1, uncertain => 1, speech => $speech,
				machine => $label, target => $uuid, path => '/music/play_search',
				action => 'play_music', query => $action->{'query'},
				title => $title, count => $count, add => $add };
		}
	}
	my $shown = length $playing_title ? $playing_title : $title;
	my $speech = $add
		? ('added ' . $title . ' to the playlist on ' . $label)
		: ($count > 1 && !length $playing_title
			? ('now playing ' . $count . ' matches on ' . $label)
			: ('now playing ' . (length $shown ? $shown : 'your music') . ' on ' . $label));
	return {
		ok => 1, speech => $speech, verified => ($verified ? 1 : 0),
		machine => $label, target => $uuid, path => '/music/play_search', action => 'play_music',
		query => $action->{'query'}, title => $title, count => $count,
		add => $add,
	};
}

# Existing callers speak a sentence; keep that contract over the structured answer.
sub guide_play_music_machine($c, $action) {
	my $result = &guide_play_music_machine_result($c, $action);
	return undef unless ref $result eq 'HASH';
	return (defined $result->{'speech'} && length $result->{'speech'})
		? $result->{'speech'}
		: ($result->{'error'} // '');
}

# Run one action here. Client effects go to our own tabs over the websocket;
# anything that is only words is answered directly.
sub remote_command_execute($c, $action, $opts = undef) {
	$action = &guide_resolve_action($action) if ref $action eq 'HASH';
	return $action->{'text'} if ref $action eq 'HASH' && ($action->{'action'} || '') eq 'ask';
	my $a = $action->{'action'};
	# The release promotion is its own machine action: a peer asks whether this
	# machine holds the service, and then hands it the release. It is never a
	# Guide verb and it is not tied to the nightly switch.
	if ($a eq 'release_probe') {
		return &subs::release_service_check();
	}
	if ($a eq 'release_now') {
		return &subs::release_now_local({ dry_run => ($action->{'dry_run'} ? 1 : 0) });
	}
	# Off is a house decision the far end honours too: no timer edit and no
	# systemctl start may happen while the nightly system is turned off.
	if (($a eq 'qa_install' || $a eq 'qa_retime' || $a eq 'qa_run_now')
		&& &subs::qa_nightly_is_off(&subs::qa_nightly_device())) {
		return { ok => 0, error => 'the nightly system is off; choose a machine to turn it on' };
	}
	# Preparing the QA environment is local work the Configure panel asked for
	# over the peer rail; it never goes near the Guide's action table. A phone
	# or tablet refuses it even if someone sends the verb by hand.
	if ($a eq 'qa_install') {
		return { ok => 0, error => 'not an eligible device (computer or server only)' }
			unless &subs::qa_device_kind_eligible(&subs::device_setter());
		return &subs::qa_install_local({ dry_run => ($action->{'dry_run'} ? 1 : 0) });
	}
	# The nightly's schedule and its Run now are the same class of action: a
	# timer drop-in and a `systemctl start`, both on the one machine the house
	# chose. A phone refuses them, and so does any machine the setting does not
	# name - the panel's own guard already said no, but the far end must too.
	if ($a eq 'qa_retime' || $a eq 'qa_run_now') {
		return { ok => 0, error => 'not an eligible device (computer or server only)' }
			unless &subs::qa_device_kind_eligible(&subs::device_setter());
		my $chosen = &subs::qa_nightly_device();
		my $mine = &subs::signatorial_designer();
		return { ok => 0, error => 'this machine is not the chosen nightly device' }
			if length $chosen && (!$mine || $chosen ne $mine);
		if ($a eq 'qa_retime') {
			return &subs::qa_retime_local({
				times => (ref $action->{'times'} eq 'HASH' ? $action->{'times'} : {}),
				dry_run => ($action->{'dry_run'} ? 1 : 0),
			});
		}
		return &subs::qa_run_now_local($action->{'run'} // '', { dry_run => ($action->{'dry_run'} ? 1 : 0) });
	}
	# An approved definition is a named bundle; a peer may ask for one only when
	# its surfaces include `peer` (the compiler's default does not). The lookup
	# is eval'd so a tree that loaded this part without the lazy Manager loader
	# (a narrow test) keeps the old path when the executor is absent.
	my $definition = eval { &_guide_definition_lookup($a) };
	if ($definition) {
		my $r = guide_verb_execute($c, $action, { surface => 'peer' });
		return ref $r eq 'HASH' ? ($r->{'speech'} || $r->{'error'} || '') : (defined $r ? "$r" : '');
	}
	# a runtime (learned) verb runs through the same primitive executor
	return guide_verb_execute($c, $action) if grep { $_->{'name'} eq ($a // '') } @{ &help::learned_verbs() };
	# An approved binding is offered in the peer prompt beside a learned verb, so
	# it must run here too. It is neither a definition nor a learned verb; hand it
	# to the shared executor, which re-reads the active set and keeps a binding to
	# its closed primitives (say, open_app, find, play_music, app). A disabled or
	# unapproved binding is absent from help::binding_verb_names, so it never
	# reaches this branch and the verb gate refuses the name above.
	my $bound = eval { &help::binding_verb_names() } || [];
	if (grep { ($_->{'name'} // '') eq ($a // '') } @{$bound}) {
		my $r = guide_verb_execute($c, $action, { surface => 'peer' });
		return ref $r eq 'HASH' ? ($r->{'speech'} || $r->{'error'} || '') : (defined $r ? "$r" : '');
	}
	if ($a eq 'open_app' && $action->{'app'}) {
		my $js = &Websocket::console_command('appWindowOpener', $action->{'app'});
		&Websocket::send('server', { console => $js });
		return 'opened the ' . $action->{'app'} . ' window';
	}
	if ($a eq 'close_app' && $action->{'app'}) {
		# The same press as the window's X, so its save, relock and encryption
		# still run; one window per tab is closed (the topmost of that app).
		my $app = &subs::unformat_name($action->{'app'});
		my $js = &Websocket::console_command('appWindowCloser', $app);
		&Websocket::send('server', { console => $js });
		return 'closed the ' . $app . ' window';
	}
	if ($a eq 'play_music' && $action->{'query'}) {
		# A bare play is a transport resume, not a library search for the word.
		# The primitive executor owns that answer, so the voice, a program step and
		# a learned verb share it with the local Guide. A named track, artist,
		# album, show or episode keeps the search path below unchanged.
		my $q = $action->{'query'};
		$q = '' if ref $q;
		$q =~ s/^\s+|\s+$//g;
		# A named machine's play is shared with a program step; it returns undef
		# when no machine (or this machine) was named, so the local path below
		# still answers.
		my $machine_result = &guide_play_music_machine_result($c, $action);
		if (ref $machine_result eq 'HASH') {
			return $machine_result if ref $opts eq 'HASH' && $opts->{'structured'};
			return $machine_result->{'speech'} // '';
		}
		if ($q =~ /^(?:the music|some music|a thing|music|something|anything|stuff|it|that|this|more)$/i) {
			my %p = map { $_ => $action->{$_} }
				grep { defined $action->{$_} && !ref $action->{$_} } qw(query shuffle add);
			return &_guide_primitive_execute($c, 'play_music', \%p, $action, {});
		}
		my $r = help_music_file($c, $action->{'query'}, $action->{'shuffle'}, $action->{'add'});
		my $miss = 'found nothing to play for "' . $action->{'query'} . '"';
		unless ($r->{'found'}) {
			return { ok => 0, local => 1, error => $miss, speech => $miss }
				if ref $opts eq 'HASH' && $opts->{'structured'};
			return $miss;
		}
		my $list = ($r->{'files'} && scalar @{$r->{'files'}}) ? $r->{'files'} : [ $r->{'file'} ];
		# A named track starts inside the queue the player already has when it
		# holds that row, and otherwise opens on this list at the row. An album,
		# an artist or a show replaces the list and starts at its head.
		my $start = $r->{'start'} || $r->{'file'};
		if (($r->{'kind'} // '') eq 'track') {
			my $js = &Websocket::console_command('musicPlayTrack', $start, $list, ($r->{'same_order'} ? 1 : 0), '');
			&Websocket::send('server', { console => $js });
			return $r->{'add'} ? ('added ' . $r->{'title'} . ' to the playlist') : ('now playing ' . $r->{'title'});
		}
		my $js = &Websocket::console_command('musicToggle', $list, ($r->{'same_order'} ? 1 : 0));
		&Websocket::send('server', { console => $js });
		return scalar(@{$list}) > 1 ? ('now playing ' . scalar(@{$list}) . ' matches') : ('now playing ' . $r->{'title'});
	}
	if ($a eq 'measure') {
		my $r = help_measure($action->{'measure'}, $action->{'period'}, $action->{'target'}, $action->{'when'}, $action->{'reading'});
		return $r->{'text'} || $r->{'error'} || 'I measured nothing.';
	}
	if ($a eq 'where_when') {
		my $r = help_where($action->{'when'});
		return $r->{'error'} if $r->{'error'};
		return 'I have no place fix for ' . ($action->{'when'} // 'then') . '.' unless $r->{'found'};
		return 'The nearest fix before then was at ' . $r->{'at'} . ($r->{'place'} ? (', by ' . $r->{'place'}) : '') . '.';
	}
	# "Show me <place> on the map": resolve the name to a measured place the same
	# way the help route does, write that ground into Travel's saved view and open
	# the window. The browser paints the map from that view.
	if ($a eq 'show_place') {
		my $q = $action->{'place'} // $action->{'query'} // '';
		$q =~ s/^\s+|\s+$//g;
		return 'No place was named.' unless length $q;
		my $like = '%' . join('%', split /\s+/, $q) . '%';
		my @pts;
		my $rows = eval { &subs::db_query("select app, value from settings where setting = 'home_plate' and app like ? limit 300", $like)->hashes } || [];
		foreach my $r ( @{$rows} ) {
			my $hp = eval { decode_json $r->{'value'} } || {};
			next unless $hp->{'latitude'} && $hp->{'longitude'};
			push @pts, { app => $r->{'app'}, lat => $hp->{'latitude'} + 0, lon => $hp->{'longitude'} + 0 };
		}
		if (!@pts) {
			# a place that only exists as a tracked fix
			my $crows = eval { &subs::db_query("select app, latitude, longitude from continent where app like ? and latitude is not null and latitude != '' limit 300", $like)->hashes } || [];
			foreach my $r ( @{$crows} ) {
				next unless ($r->{'latitude'} // '') =~ /^-?[0-9.]+$/ && ($r->{'longitude'} // '') =~ /^-?[0-9.]+$/;
				push @pts, { app => $r->{'app'}, lat => $r->{'latitude'} + 0, lon => $r->{'longitude'} + 0 };
			}
		}
		return 'I have no measured place called ' . $q . '.' unless @pts;
		my $exact = &subs::unformat_name($q);
		my ($sel) = grep { $_->{'app'} eq $exact } @pts;
		my ($lat, $lon, $label);
		my $count = scalar @pts;
		if ($sel) {
			($lat, $lon) = ($sel->{'lat'}, $sel->{'lon'});
			$label = &subs::format_name($exact);
		}
		else {
			my ($sx, $sy) = (0, 0);
			foreach my $p ( @pts ) { $sx += $p->{'lat'}; $sy += $p->{'lon'}; }
			$lat = $sx / $count;
			$lon = $sy / $count;
			$label = &subs::format_name($exact);
		}
		&subs::setting_setter({ app => 'travel', setting => 'map_view', value => encode_json({ lat => $lat + 0, lon => $lon + 0, z => 16 }) });
		&Websocket::send('server', { console => &Websocket::console_command('appWindowOpener', 'travel') });
		my $extra = $count > 1 ? (' (the middle of ' . $count . ' places named for it)') : '';
		return 'Opened Travel on ' . $label . $extra . '.';
	}
	# "Show me photos from <album>": resolve the album from the recorded names,
	# set Gallery's album or search, and open the window. The same two settings the
	# browser's own guide writes.
	if ($a eq 'open_gallery') {
		my $device = &media_unlock_device($c);
		my @apps;
		my $search = '';
		my $one = &subs::unformat_name($action->{'app'} // '');
		if (length $one) {
			return 'That album is hidden here, so I left it shut.' unless help_app_visible($one, $device);
			push @apps, $one;
		}
		elsif (ref $action->{'names'} eq 'ARRAY' && @{ $action->{'names'} }) {
			my @names = map { ref $_ eq 'HASH' ? ($_->{'name'} // $_->{'app'} // '') : $_ } @{ $action->{'names'} };
			@names = grep { defined && length } @names;
			foreach my $n ( @names ) {
				my $r = eval { &help_search($n, $device) } || {};
				my $app = ($r->{'apps'} && @{ $r->{'apps'} }) ? $r->{'apps'}->[0]->{'app'} : '';
				push @apps, $app if length $app;
			}
			$search = join(' ', @names) unless @apps;
		}
		elsif (defined $action->{'search'} && length $action->{'search'}) {
			$search = $action->{'search'};
			my $r = eval { &help_search($search, $device) } || {};
			push @apps, grep { length($_->{'app'} // '') } map { $_->{'app'} } @{ $r->{'apps'} || [] };
			$search = '' if @apps;
		}
		my %seen;
		@apps = grep { length && !$seen{$_}++ } @apps;
		if (@apps) {
			&subs::setting_setter({ app => 'gallery', setting => 'apps', value => encode_json(\@apps) });
			&subs::setting_setter({ app => 'gallery', setting => 'search', value => '' });
		}
		elsif (length $search) {
			&subs::setting_setter({ app => 'gallery', setting => 'search', value => $search });
		}
		&Websocket::send('server', { console => &Websocket::console_command('appWindowOpener', 'gallery') });
		my $what = @apps ? ('the ' . join(' and ', @apps) . ' photos')
			: length $search ? ('what I found for ' . $search)
			: 'the Gallery';
		return 'Opened Gallery to ' . $what . '.';
	}
	# "Translate ... into ...": the translation engine the Translation page uses.
	# A voice turn has no screen text, so the words must be in the request.
	if ($a eq 'translate') {
		my $t = $action->{'text'} // '';
		$t =~ s/^\s+|\s+$//g;
		return 'I did not catch what to translate.' unless length $t;
		my $r = eval { &subs::translate_engine({
			to => ($action->{'to'} // ''),
			from => ($action->{'from'} // ''),
			text => $t,
			model => ($action->{'model'} // ''),
		}) } || {};
		return $r->{'error'} || 'I could not translate that.' unless $r->{'ok'};
		my $out = $r->{'translation'} // '';
		return 'I could not translate that.' unless length $out;
		my $lang = (ref $r->{'to'} eq 'HASH')
			? ($r->{'to'}->{'native'} || $r->{'to'}->{'name'} || '')
			: '';
		return length $lang ? ('In ' . $lang . ': ' . $out) : ('Translation: ' . $out);
	}
	# "What languages can you translate?" reads the engine's own list.
	if ($a eq 'translate_languages') {
		my $list = eval { &subs::translation_languages() } || [];
		$list = [] unless ref $list eq 'ARRAY';
		my @names = grep { defined && length } map { $_->{'native'} || $_->{'name'} || $_->{'code'} } @{$list};
		return 'I cannot list the languages right now.' unless @names;
		my $n = scalar @names;
		my @sample = @names[0 .. ($n > 8 ? 7 : $n - 1)];
		return 'I can translate into ' . $n . ' languages, including '
			. join(', ', @sample) . ($n > scalar(@sample) ? ', and more.' : '.');
	}
	# The visible page is translated by the browser's own translator. The voice
	# sends the same command a Guide window would run, so a device with an open
	# tab gets the translation instead of being told the ability does not exist.
	if ($a eq 'translate_page') {
		my $to = $action->{'to'} // '';
		$to = '' if ref $to;
		$to =~ s/^\s+|\s+$//g;
		return 'Name a language to translate into.' unless length $to;
		my $model = $action->{'model'} // '';
		$model = '' if ref $model;
		my $js = &Websocket::console_command('jawnosTranslatePage', $to, $model);
		&Websocket::send('server', { console => $js });
		return 'translating this window into ' . $to;
	}
	# The phone screen tools share the Guide's executor so the screen read stays
	# volatile and a screen action meets the same confirmation gate here.
	if ($a eq 'screen_context' || $a eq 'accessibility_action') {
		my $r = eval { &guide_verb_execute($c, $action, ref $opts eq 'HASH' ? $opts : {}) };
		return ref $r eq 'HASH' ? ($r->{'speech'} || $r->{'error'} || '') : $r;
	}
	# "What's my home address?" and any other saved value: the person's own
	# settings first, then the records and contact lines the help route reads.
	if ($a eq 'lookup') {
		my $q = $action->{'query'} // '';
		$q =~ s/^\s+|\s+$//g;
		return 'Give me a word to look up.' unless length($q) >= 2;
		my $flat = lc $q;
		$flat =~ s/[^\p{L}\p{N}\s]+/ /g;
		$flat =~ s/^\s+|\s+$//g;
		if ($flat =~ /\baddress\b/ && $flat !~ /\b(?:email|e mail|ip|web|url|site|host|machine|network)\b/) {
			my $row = eval { &subs::db_query("select value from settings where app = 'me' and setting = 'address' and value != '' order by cast(server_time as integer) desc limit 1")->hash };
			my $addr = $row ? ($row->{'value'} // '') : '';
			return length $addr ? ('Your home address is ' . $addr . '.') : 'I do not have a home address saved.';
		}
		my $device = &media_unlock_device($c);
		my $found = eval { &help_search($q, $device) } || {};
		my @bits;
		my @apps = map { $_->{'app'} } grep { length($_->{'app'} // '') } @{ $found->{'apps'} || [] };
		push @bits, 'apps: ' . join(', ', @apps) if @apps;
		my $summary = eval { &help_search_summary($found) } || '';
		$summary =~ s/^apps: [^;]*;?\s*//;
		push @bits, $summary if length $summary && $summary ne 'nothing found';
		# The contact lines the search named, read through the house's own reader.
		my %contact_app = map { $_ => 1 } @apps;
		my @lines;
		foreach my $app ( sort keys %contact_app ) {
			foreach my $kind ( qw(phone email) ) {
				my $lines = eval { &subs::contact_lines($kind) } || {};
				my $list = $lines->{$app};
				next unless ref $list eq 'ARRAY' && @{$list};
				my $value = $list->[0]->{'value'} // '';
				push @lines, $kind . ' ' . $value if length $value;
			}
		}
		push @bits, 'contacts: ' . join('; ', @lines) if @lines;
		return @bits ? (join('; ', @bits) . '.') : ('I found nothing in your records for ' . $q . '.');
	}
	# A page read needs the attached window's form, which arrives on a browser turn
	# (the `page` request parameter), never on a voice clip. The server has no
	# screen to read, so it leaves the turn rather than claiming it.
	if ($a eq 'page') {
		return undef;
	}
	return $action->{'text'} || ('did ' . ($a // 'nothing'));
}

# The machine a person named in words: "the table", "my phone", a hostname,
# fqdn or IP. The Network panel's command box and the voice turn both resolve a
# name here, so they cannot disagree about which machine was meant.
sub remote_machine_by_words($machine) {
	my $want = lc(defined $machine ? $machine : '');
	$want =~ s/^\s*(?:the|my|a|an)\s+//;
	$want =~ s/\s+$//;
	return '' unless length $want;
	my $fuzzy;
	foreach my $rm ( @{ &subs::remote_machine_lister() } ) {
		next unless ref $rm eq 'HASH';
		my @names = grep { defined && length } ( lc($rm->{'hostname'} // ''), lc($rm->{'fqdn'} // ''), lc($rm->{'ip'} // '') );
		# a machine the hub knows arrives as "X (mirror)"; match on its real name
		my @labels = map { my $x = $_; $x =~ s/\s*\(mirror\)$//; $x =~ s/\..*$//; $x } @names;
		return $rm->{'uuid'} if grep { $_ eq $want } (@names, @labels);
		$fuzzy ||= $rm if grep { index($_, $want) >= 0 || index($want, $_) >= 0 } @labels;
	}
	return $fuzzy ? ($fuzzy->{'uuid'} // '') : '';
}

# The local half: this machine sends a command to a peer. The route plan is
# walked (measured routes first, fallbacks after) and a peer that cannot be
# reached directly is carried by another house machine through the relay hop.
sub remote_command_send($data) {
	my $uuid = $data->{'uuid'};
	my $rm = &subs::remote_machine_lister({ uuid => $uuid, limit => 1 });
	return { ok => 0, error => 'no such machine' } unless $rm && $rm->{'uuid'};
	my $label = $rm->{'hostname'} || $rm->{'fqdn'} || $uuid;
	$rm = &remote_useragent_maker({ signatorial => $rm->{'signatorial'}, rm => $rm });
	return { ok => 0, error => 'that machine is not reachable' } unless $rm->{'ua'};
	my $ua = $rm->{'ua'};
	my $inactive = defined $data->{'inactivity_timeout'} ? $data->{'inactivity_timeout'} : 30;
	my $request_timeout = (defined $data->{'request_timeout'} && $data->{'request_timeout'} =~ /^\d+$/)
		? $data->{'request_timeout'} : 30;
	$ua->inactivity_timeout($inactive);
	$ua->request_timeout($request_timeout);
	my %form = (
		signatorial => &subs::signatorial_designer(),
		text => $data->{'text'} || '',
		verb => $data->{'verb'} || '',
		args => (ref $data->{'args'} ? encode_json($data->{'args'}) : ($data->{'args'} || '')),
		target => $data->{'target'} || '',
	);
	my @routes = eval { &subs::remote_relay_routes($rm) };
	@routes = ($rm->{'manager'}) unless grep { defined $_ && length $_ } @routes;
	my ($res, $refused_res, $answered) = (undef, undef, '');
	foreach my $route ( @routes ) {
		next unless defined $route && length $route;
		my $r = eval { $ua->post($route . '/manager/remote_command' => form => \%form)->result };
		next unless $r && eval { $r->is_success };
		my $refused = &subs::relay_refused($r);
		if (length $refused) { $refused_res = $r; next; }
		$res = $r;
		$answered = $route;
		last;
	}
	if (!defined $res) {
		my ($hres, $hsig, $hbase, $hfail) = eval {
			&subs::peer_hop_call($rm, {
				method => 'POST',
				path => '/manager/remote_command',
				params => \%form,
				timeout => $request_timeout,
			}, { inactivity => $inactive, request => $request_timeout })
		};
		if (defined $hres && eval { $hres->is_success }) {
			$res = $hres;
			$rm->{'relay_hop'} = $hsig if defined $hsig && length $hsig;
		}
		elsif ($refused_res) { $res = $refused_res; }
	}
	if (length $answered && $answered ne ($rm->{'manager'} || '')) {
		eval { &subs::peer_manager_remember($rm, $answered) };
	}
	return { ok => 0, error => 'no reply from ' . $label } unless $res && eval { $res->is_success };
	my $parsed = eval { decode_json $res->body };
	# a login gate coming back means the peer no longer trusts our session
	return { ok => 0, error => $label . ' did not accept the sign-in (a fresh ticket there would renew it)' } unless $parsed && ref $parsed eq 'HASH';
	return $parsed;
}

# Remote keyboard and mouse, the peer half: a linked machine that this house
# already trusts sends one batch of pointer/key events and they are injected
# here. It is the same path the T-Deck's teletype uses, shared through
# remote_input.pl, so an X11 or Wayland backend installed for one serves both.
#
# The batch is small and arrives in order from the sending manager; moves are
# absolute fractions of this screen, so a lost or reordered batch cannot leave
# the pointer drifting.
sub remote_input_geometry {
	if (time - $remote_input_geometry_at > 10 || !$remote_input_geometry_cache) {
		$remote_input_geometry_cache = &remote_input::screen_geometry();
		$remote_input_geometry_at = time;
	}
	return $remote_input_geometry_cache;
}

# Adjacent moves and typed characters are one action each: a fast typist must
# not become a process per character, and a dragged pointer only needs its last
# position. A relative move keeps every step, summed, because the target has no
# screen size to hit: that is what lets a headless target move its pointer.
sub remote_input_clamp_delta($v) {
	$v = int($v || 0);
	return 2000 if $v > 2000;
	return -2000 if $v < -2000;
	return $v;
}

sub remote_input_coalesce($events) {
	my @out;
	foreach my $e ( @{$events} ) {
		next unless ref $e eq 'HASH';
		my $last = @out ? $out[-1] : undef;
		if (($e->{'t'} || '') eq 'move' && $last && ($last->{'t'} || '') eq 'move') {
			$out[-1] = $e;
		}
		elsif (($e->{'t'} || '') eq 'move_rel' && $last && ($last->{'t'} || '') eq 'move_rel') {
			$last->{'dx'} = &remote_input_clamp_delta(($last->{'dx'} // 0) + ($e->{'dx'} // 0));
			$last->{'dy'} = &remote_input_clamp_delta(($last->{'dy'} // 0) + ($e->{'dy'} // 0));
		}
		elsif (($e->{'t'} || '') eq 'type' && $last && ($last->{'t'} || '') eq 'type') {
			$last->{'s'} = substr((($last->{'s'} // '') . ($e->{'s'} // '')), -2000);
		}
		else {
			push @out, $e;
		}
	}
	return \@out;
}

# A clipboard image crosses the mesh inline, so it is bounded: 4 MB of PNG is a
# full-screen screenshot and stays clear of the websocket frame cap.
our $REMOTE_IMAGE_MAX = 4 * 1024 * 1024;

# The keys and buttons the remote session is holding on this machine. A local
# interruption releases exactly these, not a key the person here is holding.
our %remote_input_held;

sub remote_input_apply($events) {
	$events = &remote_input_coalesce($events);
	$remote_input_clipboard = undef;
	my $geometry = &remote_input_geometry();
	# The backend is chosen once for the batch, not once per event: a fast
	# pointer used to make this worker stat every tool and read a setting for
	# every step, which is what let the target fall behind the sender.
	my $backend = &remote_input::backend();
	my $applied = 0;
	# The frame is accumulated and handed to one backend process; a release or a
	# clipboard action flushes it first so the order the person made is kept.
	my @batch;
	my $flush = sub {
		return 0 unless @batch;
		my @actions = @batch;
		@batch = ();
		return &remote_input::inject_batch($backend, \@actions);
	};
	foreach my $e ( @{$events} ) {
		next unless ref $e eq 'HASH';
		my $t = $e->{'t'} || '';
		if ($t eq 'move') {
			next unless $geometry && $geometry->[0] && $geometry->[1];
			my ($w, $h) = @{$geometry};
			my $x = int(($e->{'x'} // 0) * $w);
			my $y = int(($e->{'y'} // 0) * $h);
			$x = 0 if $x < 0;
			$y = 0 if $y < 0;
			$x = $w - 1 if $x >= $w;
			$y = $h - 1 if $y >= $h;
			push @batch, [ 'move', $x, $y, $w, $h ];
		}
		elsif ($t eq 'move_rel') {
			my ($dx, $dy) = (int($e->{'dx'} // 0), int($e->{'dy'} // 0));
			next unless $dx || $dy;
			push @batch, [ 'move_rel', $dx, $dy ];
		}
		elsif ($t eq 'button') {
			my $button = lc($e->{'b'} // 'left');
			$button = 'left' unless $button =~ /^(?:left|middle|right)$/;
			if ($e->{'d'}) { $remote_input_held{'button'}->{$button} = 1; }
			else { delete $remote_input_held{'button'}->{$button} if $remote_input_held{'button'}; }
			push @batch, [ $e->{'d'} ? 'mousedown' : 'mouseup', $button ];
		}
		elsif ($t eq 'wheel') {
			my ($dy, $dx) = (int($e->{'dy'} // 0), int($e->{'dx'} // 0));
			next unless $dy || $dx;
			push @batch, [ 'wheel', $dy, $dx ];
		}
		elsif ($t eq 'key') {
			# A key spec is a name, never a sentence: it is written to dotool's
			# stdin, where a newline would queue a second action.
			my $spec = $e->{'k'} // '';
			next unless $spec =~ /^[A-Za-z0-9_+]{1,40}$/;
			# A held modifier (Shift across a click, Ctrl across a drag) arrives
			# as keydown/keyup; a plain key is still one press and release.
			my $action = exists $e->{'d'} ? ($e->{'d'} ? 'keydown' : 'keyup') : 'key';
			if ($action eq 'keydown') { $remote_input_held{'key'}->{$spec} = 1; }
			elsif ($action eq 'keyup') { delete $remote_input_held{'key'}->{$spec} if $remote_input_held{'key'}; }
			push @batch, [ $action, $spec ];
		}
		elsif ($t eq 'type') {
			my $text = $e->{'s'} // '';
			next unless length $text;
			# xdotool and dotool read bytes; a character string would warn and
			# could lose an accent.
			utf8::encode($text) if utf8::is_utf8($text);
			push @batch, [ 'type', substr($text, 0, 4096) ];
		}
		elsif ($t eq 'release') {
			$applied += $flush->();
			%remote_input_held = ();
			$applied++ if &remote_input::inject_via($backend, 'release');
		}
		elsif ($t eq 'clipboard_get') {
			$applied += $flush->();
			# An image is tried before text: a browser copy of a picture may also
			# offer a filename as text, and the picture is what the person pasted.
			my $image = &remote_input::clipboard_image_read();
			if ($image && length($image->{'data'} // '')) {
				if (length($image->{'data'}) <= $REMOTE_IMAGE_MAX) {
					require MIME::Base64;
					$remote_input_clipboard = {
						kind => 'image',
						mime => ($image->{'mime'} || 'image/png'),
						data => MIME::Base64::encode_base64($image->{'data'}, ''),
					};
				}
				else {
					$remote_input_clipboard = { kind => 'error', error => 'that image is too large to bring over' };
				}
			}
			else {
				$remote_input_clipboard = { kind => 'text', text => &remote_input::clipboard_read() };
			}
			$applied++;
		}
		elsif ($t eq 'clipboard_set' || $t eq 'paste') {
			$applied += $flush->();
			my $kind = lc($e->{'kind'} // 'text');
			if ($kind eq 'image') {
				require MIME::Base64;
				my $bytes = MIME::Base64::decode_base64($e->{'data'} // '') // '';
				next unless length $bytes && length $bytes <= $REMOTE_IMAGE_MAX;
				my $wrote = &remote_input::clipboard_image_write($e->{'mime'} // 'image/png', $bytes);
				next unless $wrote;
				# the selection owner needs a moment before the paste key arrives
				select(undef, undef, undef, $t eq 'paste' ? 0.08 : 0.05);
				my $ok = 1;
				$ok = &remote_input::inject_via($backend, 'key', 'ctrl+v') if $t eq 'paste';
				$applied++ if $ok;
			}
			else {
				my $text = $e->{'s'} // '';
				next unless length $text;
				if ($t eq 'paste') {
					$applied++ if &remote_input::clipboard_paste($text);
				}
				elsif (&remote_input::clipboard_write($text)) {
					select(undef, undef, undef, 0.05);
					$applied++;
				}
			}
		}
	}
	$applied += $flush->();
	return $applied;
}

# A peer that answered the handshake with a page or a refusal is not asked again
# for a short while: the signed HTTP route still carries input, and an old peer must
# not pay a dial on every batch. Long enough to stop a storm, short enough that a
# peer whose manager was restarting recovers without a minute of HTTP-only input.
sub remote_input_socket_cooling($key) {
	my $until = $remote_input_ws_failed{$key} || 0;
	return $until > time ? 1 : 0;
}

# The roster row is read on every batch otherwise (a SQLite query per 6 ms of
# typing). Ten seconds is long enough to save the work and short enough to
# follow a tunnel that moved.
sub remote_input_machine($uuid) {
	return undef unless $uuid;
	my $hit = $remote_input_rm{$uuid};
	return $hit->{'rm'} if $hit && time - $hit->{'at'} < 10;
	my $rm = &subs::remote_machine_lister({ uuid => $uuid, limit => 1 });
	$remote_input_rm{$uuid} = { rm => $rm, at => time } if $rm;
	return $rm;
}

sub remote_input_batch($events) {
	$events = eval { decode_json $events } unless ref $events eq 'ARRAY';
	$events = [] unless ref $events eq 'ARRAY';
	$#$events = 119 if @{$events} > 120;
	return $events;
}

# Mojo builds a text frame from a character string and would encode a byte
# string again, so an accented letter typed on one side would arrive mangled.
# Decode exactly once, as websocket_sender does.
sub remote_input_frame($object) {
	my $wire = encode_json($object);
	utf8::decode($wire) if defined $wire && length $wire && !utf8::is_utf8($wire);
	return $wire;
}

# ---- the remote input probe ------------------------------------------------
# A trace event rides in a batch only while the panel's Trace input box is
# ticked. It is never injected: the target stamps receive and apply around the
# batch, the sender stamps send and ack, and both halves meet in one log line so
# scripts/remote_input_probe.pl can compare the hop with the target's own work.

sub remote_input_probe_start($events) {
	my @traces;
	foreach my $e ( ref $events eq 'ARRAY' ? @{$events} : () ) {
		next unless ref $e eq 'HASH' && (($e->{'t'} || '') eq 'trace') && defined $e->{'id'};
		push @traces, $e;
	}
	return undef unless @traces;
	# Only the newest probes matter; older ones describe movement that was
	# already superseded when the batch was folded.
	splice(@traces, 0, @traces - 8) if @traces > 8;
	return { recv => Time::HiRes::time() * 1000, traces => \@traces };
}

sub remote_input_probe_finish($probe) {
	return undef unless $probe && ref $probe eq 'HASH';
	$probe->{'done'} = Time::HiRes::time() * 1000;
	return $probe;
}

sub remote_input_probe_ack($entry, $probe) {
	return 0 unless $entry && ref $probe eq 'HASH';
	my $traces = $probe->{'traces'};
	return 0 unless ref $traces eq 'ARRAY' && @{$traces};
	my $ack = Time::HiRes::time() * 1000;
	my $apply = (defined $probe->{'recv'} && defined $probe->{'done'})
		? $probe->{'done'} - $probe->{'recv'} : undef;
	my $last;
	foreach my $tr (@{$traces}) {
		next unless ref $tr eq 'HASH' && defined $tr->{'id'};
		my $sent = $entry->{'probe_sent'}
			? delete $entry->{'probe_sent'}->{ $tr->{'id'} } : undef;
		my $e2e = defined $tr->{'t0'} ? $ack - $tr->{'t0'} : undef;
		my $row = {
			at => int($ack),
			uuid => $entry->{'uuid'},
			id => $tr->{'id'},
			t0 => $tr->{'t0'},
			sent => (defined $sent ? int($sent) : undef),
			ack => int($ack),
			e2e => (defined $e2e ? int($e2e) : undef),
			rtt => (defined $sent ? int($ack - $sent) : (defined $e2e ? int($e2e) : undef)),
			recv => (defined $probe->{'recv'} ? int($probe->{'recv'}) : undef),
			done => (defined $probe->{'done'} ? int($probe->{'done'}) : undef),
			apply => (defined $apply ? int($apply) : undef),
			network => (defined $e2e && defined $apply ? int($e2e - $apply) : undef),
			n => $tr->{'n'},
			keys => $tr->{'keys'}, types => $tr->{'types'},
			dx => $tr->{'dx'}, dy => $tr->{'dy'},
			rdx => $tr->{'rdx'}, rdy => $tr->{'rdy'},
			sw => $tr->{'sw'}, sh => $tr->{'sh'},
			tw => $tr->{'tw'}, th => $tr->{'th'},
		};
		$last = $row;
		$log->info('remote input probe source ' . encode_json($row)) if $log;
	}
	$entry->{'probe_sent'} = {} if $entry->{'probe_sent'} && keys(%{$entry->{'probe_sent'}}) > 512;
	&remote_input_socket_notify($entry, { ok => 1, socket => 1, probe => $last }) if $last;
	return $last ? 1 : 0;
}

# The signed HTTP relay, used when a control socket cannot be opened. Every call
# signs and verifies with openssl, which is exactly why the socket exists.
sub remote_input_http($rm, $events) {
	my $key = &remote_input_socket_key($rm);
	my $cache_key = ($rm->{'uuid'} || '') . '|' . ($rm->{'manager'} || '');
	my $ua = $remote_input_ua{$cache_key};
	unless ($ua) {
		my $peer = eval { &remote_useragent_maker({ signatorial => $rm->{'signatorial'}, rm => $rm }) };
		$ua = $peer ? $peer->{'ua'} : undef;
	}
	return { ok => 0, error => 'that machine is not reachable' } unless $ua;
	$remote_input_ua{$cache_key} = $ua;
	$ua->inactivity_timeout(2);
	$ua->request_timeout(4);
	my @bases = &remote_input_http_bases($rm);
	return { ok => 0, error => 'that machine is not reachable' } unless @bases;
	my $status;
	foreach my $base (@bases) {
		my $res = eval {
			$ua->post($base . '/manager/remote_input' => form => {
				signatorial => &subs::signatorial_designer(),
				events => $events,
			})->result;
		};
		$status = $res ? $res->code : '';
		next unless $res && $res->is_success;
		# The route that answered is the one to try first next time.
		$remote_input_http_best{$key} = $base;
		my $parsed = eval { decode_json $res->body };
		return $parsed if ref $parsed eq 'HASH';
		return { ok => 0, error => 'that machine did not understand the input' };
	}
	return { ok => 0, error => 'no reply from ' . ($rm->{'hostname'} || $rm->{'fqdn'} || $rm->{'uuid'} || '') . ($status ? " ($status)" : '') };
}

# One control socket per peer, held by the websocket worker: the only process
# whose event loop outlives a batch. A request worker that started the dial was
# gone before the peer's hello, so the fast path never became ready and every
# batch paid the signed HTTP route (the choppy pointer).
#
# Signing the handshake is the expensive part (openssl at each end), so it is
# paid once; frames after it are cheap bytes in order. Nothing is dropped while
# the dial runs: a batch joins the entry's queue and leaves the moment hello
# arrives. The queue is bounded and adjacent moves coalesce on the way out, so
# a slow dial catches up at the pointer's latest position instead of replaying
# a minute of motion.
sub remote_input_socket_key($rm) {
	return ($rm->{'uuid'} || $rm->{'signatorial'} || '') . '|' . ($rm->{'manager'} || '');
}

# Only the oldest events go when a long dial overflows the queue: a move that
# has been overtaken is worth less than a fresh key or click.
sub remote_input_queue($entry, $events) {
	return 0 unless $entry && ref $entry eq 'HASH';
	$events = &remote_input_batch($events) unless ref $events eq 'ARRAY';
	return 0 unless ref $events eq 'ARRAY' && @{$events};
	my $pending = $entry->{'pending'} ||= [];
	push @{$pending}, @{$events};
	my $over = @{$pending} - 480;
	splice(@{$pending}, 0, $over) if $over > 0;
	return 1;
}

# Send what is queued, in order, in batches the peer accepts. A peer that
# advertises acks gets one batch on the wire at a time: the next frame waits for
# the answer, and the movement that arrives meanwhile folds into the queue. A
# target that applies input slower than the browser makes it can no longer
# accrue a backlog (a fast pointer used to run tens of seconds behind). An old
# peer keeps the fire-and-forget path, and an ack that never comes releases the
# gate after two seconds so input cannot wedge.
sub remote_input_socket_flush($entry) {
	return 0 unless $entry && $entry->{'ready'} && $entry->{'socket'};
	my $pending = $entry->{'pending'} || [];
	return 1 unless @{$pending};
	if ($entry->{'ack_capable'} && $entry->{'awaiting_ack'}) {
		return 0 if time - ($entry->{'awaiting_since'} || 0) < 2;
		delete $entry->{'awaiting_ack'};
		delete $entry->{'awaiting_since'};
	}
	my $batch = &remote_input_coalesce([ @{$pending} ]);
	# With acks, only the first part leaves; the rest stays queued for the ack.
	my $limit = $entry->{'ack_capable'} ? 1 : scalar(@{$batch});
	my $sent = 0;
	while (@{$batch} && $sent < $limit) {
		my @part = splice(@{$batch}, 0, 120);
		my $probe_now = Time::HiRes::time() * 1000;
		foreach my $trace_event (@part) {
			next unless ref $trace_event eq 'HASH' && (($trace_event->{'t'} || '') eq 'trace') && defined $trace_event->{'id'};
			$entry->{'probe_sent'}->{ $trace_event->{'id'} } = $probe_now;
		}
		my $frame = &remote_input_frame({ events => \@part });
		last unless eval { $entry->{'socket'}->send($frame); 1 };
		$sent++;
		if ($entry->{'ack_capable'}) {
			$entry->{'awaiting_ack'} = 1;
			$entry->{'awaiting_since'} = time;
		}
	}
	$entry->{'pending'} = $batch;
	$entry->{'last_send'} = time if $sent;
	return $sent ? 1 : 0;
}

# The answer goes to the tab that sent the batch, not to whichever tab owns
# the socket now, so a reloaded page does not hear another window's result.
sub remote_input_socket_notify($entry, $result) {
	return 0 unless $entry && ref $result eq 'HASH';
	my $dest = $entry->{'browser_tab_id'} || '';
	return 0 unless $dest;
	&Websocket::send('server', {
		%{$result},
		type => 'remote_input_result',
		destination => $dest,
		remote_uuid => $entry->{'uuid'},
	});
	return 1;
}

# Decide on the https manager before it is rewritten to wss: the verified route
# is the house-CA peer listener, and that is the address the socket must dial.
# An unverified peer keeps the stored manager and the signed fallback.
# The hosts a peer can be reached on, deduped and without loopback. The row's
# ip is what sync last reached, so it leads; the tailnet and the fqdn follow so
# a machine that roamed to another network still has a route to answer on.
sub remote_input_hosts($rm) {
	my $manager = $rm->{'manager'} || '';
	my $mhost = eval { Mojo::URL->new($manager)->host };
	# A manager hostname is the tailnet name, so the tailnet literal replaces it
	# when one is known. The literal the manager names leads because sync itself
	# reached it; the tailnet follows as the route that survives a network move.
	my $mname = ($mhost && $mhost !~ /^\d+\.\d+\.\d+\.\d+$/ && $mhost !~ /:/) ? 1 : 0;
	my @order;
	push @order, $mhost if $mhost && !$mname;
	push @order, $rm->{'tailnet_ip'} if $rm->{'tailnet_ip'};
	push @order, $mhost if $mname && !$rm->{'tailnet_ip'};
	push @order, $rm->{'ip'};
	push @order, $rm->{'fqdn'} unless $rm->{'tailnet_ip'};
	my @hosts;
	for my $candidate (@order) {
		next unless defined $candidate && length $candidate;
		$candidate =~ s/^\[|\]$//g;
		next if $candidate eq '127.0.0.1' || $candidate eq '::1' || $candidate eq 'localhost';
		next if grep { $_ eq $candidate } @hosts;
		push @hosts, $candidate;
	}
	return @hosts;
}

# The manager-port base URLs for the signed HTTP fallback, the route that last
# answered first. A tailnet base is included so a peer on another network still
# takes input when the LAN route is not there.
sub remote_input_http_bases($rm) {
	my $u = eval { Mojo::URL->new($rm->{'manager'} || '') };
	return () unless $u && $u->host;
	my $scheme = $u->scheme || 'https';
	my $port = $u->port || 45545;
	my $key = &remote_input_socket_key($rm);
	my @bases;
	push @bases, $remote_input_http_best{$key} if $remote_input_http_best{$key};
	# The manager URL is the route sync itself uses, so it leads unless another
	# base answered last.
	my $manager_base = $scheme . '://' . $u->host . ':' . $port;
	push @bases, $manager_base unless grep { $_ eq $manager_base } @bases;
	foreach my $host (&remote_input_hosts($rm)) {
		my $base = $scheme . '://' . $host . ':' . $port;
		next if grep { $_ eq $base } @bases;
		push @bases, $base;
	}
	return @bases;
}

# One socket's handlers, from the 101 on. Kept apart from the dial so the race
# below can adopt the winner and close the rest without duplicating this.
sub remote_input_socket_adopt($entry, $socket, $ua, $key, $rm, $generation) {
	$entry->{'socket'} = $socket;
	$entry->{'tx'} = $socket;
	$entry->{'ua'} = $ua;
	delete $entry->{'awaiting_ack'};
	delete $entry->{'awaiting_since'};
	$ua->inactivity_timeout(0);
	# An idle control socket must survive the peer's own read timeout. A tiny
	# frame is ignored by the events-only handler but keeps the connection
	# counted as live, so leaving the pointer still for ten seconds does not
	# drop the fast path.
	$entry->{'ping'} = Mojo::IOLoop->recurring(5 => sub {
		return unless $entry->{'socket'};
		eval { $entry->{'socket'}->send('{"t":"ping"}') };
	});
	my $hello = 0;
	# The peer answers hello as soon as the upgrade is accepted, but a busy
	# machine or a cold TLS handshake can take longer than two seconds. A
	# timeout here used to leave a trusted peer on the signed HTTP path for a
	# minute, which reads as "it worked, then stopped".
	$entry->{'hello_timer'} = Mojo::IOLoop->timer(6 => sub {
		return if $hello;
		my $sock = delete $entry->{'socket'};
		eval { $sock->finish } if $sock;
		Mojo::IOLoop->remove($entry->{'ping'}) if $entry->{'ping'};
		delete $entry->{'ping'};
		$entry->{'ready'} = 0;
		$entry->{'dialing_at'} = 0;
		$entry->{'failed_until'} = time + 5;
		$remote_input_ws_failed{$key} = time + 5;
		$log->info('remote input socket silent for ' . ($entry->{'uuid'} || '?')) if $log;
		&remote_input_http_flush($entry, $rm);
	});
	$socket->on(message => sub($socket, $msg) {
		my $m = eval { decode_json $msg } || {};
		my $kind = $m->{'t'} || '';
		if ($kind eq 'hello') {
			$hello = 1;
			Mojo::IOLoop->remove(delete $entry->{'hello_timer'}) if $entry->{'hello_timer'};
			# Only a peer that says it acks gets the one-batch window; an older
			# peer keeps receiving frames as fast as the browser sends them.
			$entry->{'ack_capable'} = $m->{'ack'} ? 1 : 0;
			# The peer sends one on upgrade and answers our request with
			# another; only the first turns the socket on.
			return if $entry->{'ready'};
			$entry->{'ready'} = 1;
			delete $remote_input_ws_failed{$key};
			$log->info('remote input socket ready for ' . ($entry->{'uuid'} || '?')) if $log;
			&remote_input_socket_notify($entry, {
				ok => 1,
				socket => 1,
				backend => $m->{'backend'},
				screen => $m->{'screen'},
				caps => $m->{'caps'},
			});
			# what was held while dialling goes now, in order
			&remote_input_socket_flush($entry);
		}
		elsif ($kind eq 'ack') {
			# The peer applied the batch; send what accumulated while it did.
			delete $entry->{'awaiting_ack'};
			delete $entry->{'awaiting_since'};
			&remote_input_socket_local($entry, $m);
			&remote_input_probe_ack($entry, $m->{'probe'});
			&remote_input_socket_flush($entry);
		}
		elsif ($kind eq 'clipboard') {
			&remote_input_socket_notify($entry, { ok => 1, clipboard => $m->{'text'} });
		}
	});
	$socket->on(finish => sub {
		Mojo::IOLoop->remove(delete $entry->{'hello_timer'}) if $entry->{'hello_timer'};
		Mojo::IOLoop->remove(delete $entry->{'ping'}) if $entry->{'ping'};
		Mojo::IOLoop->remove(delete $entry->{'dial_timer'}) if $entry->{'dial_timer'};
		my $was_ready = $entry->{'ready'} ? 1 : 0;
		$log->info('remote input socket closed for ' . ($entry->{'uuid'} || '?') . ($was_ready ? ' (was ready)' : '')) if $log;
		delete $entry->{'socket'};
		$entry->{'ready'} = 0;
		$entry->{'dialing_at'} = 0;
		delete $entry->{'awaiting_ack'};
		delete $entry->{'awaiting_since'};
		delete $entry->{'probe_sent'};
		delete $entry->{'dial_uas'};
		delete $entry->{'local_until'};
		# A clean finish is the peer's release: the next batch may dial at
		# once, so taking control again does not wait out a cooldown.
		$entry->{'failed_until'} = $was_ready ? 0 : time + 5;
		$remote_input_ws_failed{$key} = $entry->{'failed_until'} unless $was_ready;
		&remote_input_http_flush($entry, $rm) if $entry->{'pending'} && @{$entry->{'pending'}};
	});
	# The peer's hello can be written in the same read as the 101, before this
	# callback attaches on(message). Ask once now that the listener is attached,
	# and the peer answers on a later read.
	eval { $socket->send('{"t":"hello"}') };
	return 1;
}

# Dial every address the row advertises at once and keep the first that answers
# 101. Serial attempts pay a full connect timeout on the network the machines
# are not sharing, and that gap is what reads as "it works, then stops": the
# LAN and the tailnet are different paths, and either may be the live one.
# Dial the row's routes in turn, the one it reached last first, and keep the
# first that answers 101. The LAN and the tailnet are different paths and
# either may be the live one; a dead address costs only its own connect
# timeout before the next starts, and a fast refusal moves on at once.
# Dial the row's routes in turn, the one it reached last first, and keep the
# first that answers 101. The LAN and the tailnet are different paths and
# either may be the live one; a dead address costs only its own connect
# timeout before the next starts, and a fast refusal moves on at once.
# Dial the row's routes and keep the first that answers 101. The next address
# is opened while the first is still connecting (a short stagger), so a
# machine that roamed off the LAN is reached over the tailnet in about a
# second instead of after a full connect timeout; a refusal moves on at once.
sub remote_input_socket_dial($rm, $key, $entry) {
	return 0 unless $rm && $entry && !$entry->{'socket'};
	return 0 unless ($rm->{'manager'} || '');
	my $now = time;
	return 0 if $entry->{'dialing_at'} && $now - $entry->{'dialing_at'} < 8;
	return 0 if ($entry->{'failed_until'} || 0) > $now;
	my @hosts = &remote_input_hosts($rm);
	return 0 unless @hosts;
	$entry->{'dialing_at'} = $now;
	$entry->{'at'} = $now;
	delete $entry->{'failed_until'};
	# A dial that hangs can be replaced by a later one. The old callbacks must
	# not adopt a new socket or the new timers when they finally answer.
	my $generation = ++$entry->{'dial_generation'};
	if (my $win = $entry->{'dial_host'}) { @hosts = ($win, grep { $_ ne $win } @hosts) }
	my $peer_port = &subs::peer_port_for($rm) || 45551;
	my $index = 0;
	my $started = 0;
	my $answered = 0;
	my $won = 0;
	my $clear_next = sub {
		Mojo::IOLoop->remove(delete $entry->{'dial_next'}) if $entry->{'dial_next'};
	};
	my $give_up = sub {
		return if $won || $entry->{'socket'};
		return unless ($entry->{'dial_generation'} || 0) == $generation;
		&$clear_next();
		$entry->{'dialing_at'} = 0;
		$entry->{'failed_until'} = time + 5;
		$remote_input_ws_failed{$key} = time + 5;
		delete $entry->{'dial_uas'};
		$log->info('remote input socket declined for ' . ($entry->{'uuid'} || '?') . ' (every address)') if $log;
		&remote_input_http_flush($entry, $rm);
	};
	my $start;
	$start = sub {
		return if $won || $entry->{'socket'};
		return unless ($entry->{'dial_generation'} || 0) == $generation;
		return if $index >= @hosts;
		my $host = $hosts[$index++];
		$started++;
		my $ua = Mojo::UserAgent->new;
		$ua->insecure(1);
		# Mojo holds the connection's user agent weakly, so an agent that only
		# lives in this closure is collected the moment $start returns: the
		# connection closes before the handshake can answer ("Premature
		# connection close"). The entry keeps every dialling agent alive until
		# one answer settles the dial.
		$entry->{'dial_uas'}->{$host} = $ua;
		my $url = Mojo::URL->new('wss://' . $host . ':' . $peer_port . '/manager/remote_input/ws');
		$url->query(signatorial => &subs::signatorial_designer());
		$log->info('remote input socket dialling for ' . ($entry->{'uuid'} || '?') . ' at ' . $host . ':' . $peer_port) if $log && $entry->{'uuid'};
		# A busy worker can take two seconds to finish the handshake; six leaves
		# room for that without waiting out a dead route, because the next
		# address has already started by then.
		$ua->connect_timeout(6);
		$ua->inactivity_timeout(20);
		$ua->on(start => sub {
			my ($ua, $tx) = @_;
			my $ok = eval { &subs::peer_sign_request($tx->req); 1 };
			$log->info('remote input socket sign failed for ' . ($entry->{'uuid'} || '?') . ': ' . ($@ || 'no key')) if !$ok && $log;
		});
		$ua->websocket($url->to_string => sub {
			my ($ua, $tx) = @_;
			return unless ($entry->{'dial_generation'} || 0) == $generation;
			# Mojolicious 9 hands the websocket transaction itself to this
			# callback; the older shape put it on the handshake response.
			my $socket = eval { $tx ? $tx->res->websocket : undef };
			$socket ||= $tx if $tx && eval { $tx->is_websocket };
			unless ($socket) {
				$answered++;
				my $snippet = ($tx && $tx->res) ? substr(($tx->res->body // ''), 0, 80) : '';
				$log->info('remote input socket declined for ' . ($entry->{'uuid'} || '?') . ' at ' . $host . ' code=' . ($tx && $tx->res ? ($tx->res->code // 'none') : 'none') . ($tx && $tx->error ? ' (' . ($tx->error->{'message'} // '') . ')' : '') . ($snippet ne '' ? ' body=' . $snippet : '')) if $log;
				if (!$won && !$entry->{'socket'}) {
					if ($index < @hosts) { return &$start() }
					&$give_up() if $answered >= $started;
				}
				return;
			}
			unless ($won) {
				if ($entry->{'socket'}) { eval { $socket->finish }; return }
				$won = 1;
				$entry->{'dial_host'} = $host;
				$log->info('remote input socket answered for ' . ($entry->{'uuid'} || '?') . ' at ' . $host) if $log;
				&$clear_next();
				Mojo::IOLoop->remove(delete $entry->{'dial_timer'}) if $entry->{'dial_timer'};
				&remote_input_socket_adopt($entry, $socket, $ua, $key, $rm, $generation);
				delete $entry->{'dial_uas'};
				return;
			}
			# The other address answered after this one: let this socket go.
			delete $entry->{'dial_uas'}->{$host};
			eval { $socket->finish };
		});
		# Open the next address while this one is still in its handshake.
		if ($index < @hosts) {
			$entry->{'dial_next'} = Mojo::IOLoop->timer(1.2 => sub {
				delete $entry->{'dial_next'};
				return if $won || $entry->{'socket'};
				return unless ($entry->{'dial_generation'} || 0) == $generation;
				&$start();
			});
		}
	};
	# A dial whose callbacks never run must not hold the queue for the rest of
	# the hold: give up on it and let the signed route carry what is waiting.
	$entry->{'dial_timer'} = Mojo::IOLoop->timer(10 => sub {
		return unless ($entry->{'dial_generation'} || 0) == $generation;
		return if $entry->{'socket'};
		delete $entry->{'dial_timer'};
		&$clear_next();
		$entry->{'dialing_at'} = 0;
		$entry->{'failed_until'} = time + 5;
		$remote_input_ws_failed{$key} = time + 5;
		delete $entry->{'dial_uas'};
		$log->info('remote input socket dial gave up for ' . ($entry->{'uuid'} || '?') . ' (no answer)') if $log;
		&remote_input_http_flush($entry, $rm);
	});
	$start->();
	$log->info('remote input socket dial queued for ' . ($entry->{'uuid'} || '?') . ' at ' . join(', ', @hosts)) if $log;
	return 1;
}

# Queue a batch against a peer: send it now if the socket is ready, hold it
# otherwise. Returns 1 only when the batch left on the socket.
# Let go of the keys and buttons the remote session was holding. Called when the
# local pointer or keyboard wins, so a remote Shift or drag cannot stay down.
sub remote_input_release_held() {
	my @actions;
	if ($remote_input_held{'key'}) {
		push @actions, [ 'keyup', $_ ] for sort keys %{ $remote_input_held{'key'} };
	}
	if ($remote_input_held{'button'}) {
		push @actions, [ 'mouseup', $_ ] for sort keys %{ $remote_input_held{'button'} };
	}
	%remote_input_held = ();
	return 0 unless @actions;
	my $backend = &remote_input::backend();
	return &remote_input::inject_batch($backend, \@actions);
}

# The target says its own pointer or keyboard was used: hold every remote frame
# for a moment and drop what was already queued, so the local action wins.
sub remote_input_socket_local($entry, $message) {
	return 0 unless $entry && ref $message eq 'HASH' && $message->{'local'};
	$entry->{'local_until'} = Time::HiRes::time() + 0.4;
	$entry->{'pending'} = [];
	return 1;
}

sub remote_input_socket_for($rm, $browser_tab_id, $events) {
	my $key = &remote_input_socket_key($rm);
	my $entry = $remote_input_ws{$key};
	if ($entry) {
		$entry->{'browser_tab_id'} = $browser_tab_id if $browser_tab_id;
		# Local input on the target wins: drop the frame and the motion already
		# queued behind it until the person there stops.
		if (($entry->{'local_until'} || 0) > Time::HiRes::time()) {
			$entry->{'pending'} = [];
			return 1;
		}
		if ($entry->{'ready'} && $entry->{'socket'}) {
			&remote_input_queue($entry, $events);
			&remote_input_socket_flush($entry);
			return 1;
		}
		# A dial whose callback never ran must not wedge the fast path forever.
		# After ten seconds the entry is asked to dial again, subject to its own
		# cooldown, and the queue is carried in the meantime.
		my $now = time;
		if (!$entry->{'dialing_at'} || $now - $entry->{'dialing_at'} > 10) {
			# A peer that just refused is not asked again yet: this batch goes
			# over the signed route and is not also left in the queue.
			return -1 if ($entry->{'failed_until'} || 0) > $now;
			&remote_input_queue($entry, $events);
			&remote_input_socket_dial($rm, $key, $entry);
			return 0;
		}
		&remote_input_queue($entry, $events);
		return 0;
	}
	return -1 if &remote_input_socket_cooling($key);
	$entry = $remote_input_ws{$key} = {
		uuid => $rm->{'uuid'} || '',
		browser_tab_id => $browser_tab_id || '',
		pending => [],
		at => time,
	};
	&remote_input_queue($entry, $events);
	&remote_input_socket_dial($rm, $key, $entry);
	return 0;
}

# While the socket is dialling, or after the peer refused one, the batch still
# has to move. This runs in the websocket worker, so an async signed request
# neither blocks its loop nor dies with a request worker. A fresh dial gets a
# moment first: the socket is the whole point, and the signed route pays an
# openssl at each end.
sub remote_input_http_flush($entry, $rm) {
	return 0 unless $entry && $rm && $rm->{'manager'};
	return 0 if $entry->{'ready'} && $entry->{'socket'};
	return 0 if $entry->{'http_busy'};
	my $pending = $entry->{'pending'} || [];
	return 0 unless @{$pending};
	return 0 if $entry->{'dialing_at'} && time - $entry->{'dialing_at'} < 2;
	my $ua = $entry->{'http_ua'};
	unless ($ua) {
		my $peer = eval { &remote_useragent_maker({ signatorial => $rm->{'signatorial'}, rm => $rm }) };
		$ua = $peer ? $peer->{'ua'} : undef;
		return 0 unless $ua;
		$ua->inactivity_timeout(2);
		$ua->request_timeout(4);
		$entry->{'http_ua'} = $ua;
	}
	my $batch = &remote_input_coalesce([ @{$pending} ]);
	$entry->{'pending'} = [];
	splice(@{$batch}, 120) if @{$batch} > 120;
	my $events = encode_json($batch);
	my $key = &remote_input_socket_key($rm);
	my @bases = &remote_input_http_bases($rm);
	return 0 unless @bases;
	my $attempt = 0;
	my $send;
	$send = sub {
		my $base = $bases[$attempt];
		$entry->{'http_busy'} = 1;
		my $started = eval {
			$ua->post($base . '/manager/remote_input' => form => {
				signatorial => &subs::signatorial_designer(),
				events => $events,
			} => sub {
				my ($ua, $tx) = @_;
				my $res = eval { $tx->result };
				my $parsed = ($res && $res->is_success) ? eval { decode_json $res->body } : undef;
				# The LAN route can be gone while the tailnet one answers: move
				# to the next base before reporting failure.
				if (ref $parsed ne 'HASH' && $attempt + 1 < scalar @bases) {
					$attempt++;
					return $send->();
				}
				$entry->{'http_busy'} = 0;
				if (ref $parsed eq 'HASH') {
					$remote_input_http_best{$key} = $base;
				}
				else {
					my $status = $res ? $res->code : '';
					$parsed = { ok => 0, error => 'no reply from ' . ($rm->{'hostname'} || $rm->{'fqdn'} || $rm->{'uuid'} || '') . ($status ? " ($status)" : '') };
				}
				$parsed->{'socket'} = 0;
				&remote_input_socket_notify($entry, $parsed);
				&remote_input_http_flush($entry, $rm) if $entry->{'pending'} && @{$entry->{'pending'}};
			});
		};
		unless ($started) {
			if ($attempt + 1 < scalar @bases) { $attempt++; return $send->() }
			$entry->{'http_busy'} = 0;
		}
		return $started;
	};
	return $send->() ? 1 : 0;
}

# The websocket worker's entry point for one forwarded batch. It owns the
# control socket, so this is the only place a dial can outlive its caller.
sub remote_input_worker($req) {
	return 0 unless ref $req eq 'HASH';
	my $uuid = $req->{'remote_uuid'} || '';
	return 0 unless length $uuid;
	my $rm = &remote_input_machine($uuid);
	unless ($rm && $rm->{'uuid'} && $rm->{'manager'}) {
		$log->info('remote input worker: no machine for ' . $uuid) if $log;
		return 0;
	}
	my $events = $req->{'events'};
	$events = eval { decode_json $events } unless ref $events eq 'ARRAY';
	$events = [] unless ref $events eq 'ARRAY';
	return 0 unless @{$events};
	$log->info('remote input worker: ' . scalar(@{$events}) . ' event(s) for ' . $uuid) if $log && !$remote_input_ws{&remote_input_socket_key($rm)};
	return 1 if &remote_input_socket_for($rm, $req->{'browser_tab_id'}, $events);
	my $entry = $remote_input_ws{&remote_input_socket_key($rm)};
	&remote_input_http_flush($entry, $rm) if $entry;
	return 0;
}

sub remote_input_send($data) {
	my $uuid = $data->{'uuid'};
	my $rm = &remote_input_machine($uuid);
	return { ok => 0, error => 'no such machine' } unless $rm && $rm->{'uuid'} && $rm->{'manager'};
	my $events = $data->{'events'};
	$events = encode_json($events) if ref $events eq 'ARRAY';
	$events = '[]' unless defined $events && length $events;
	# The browser's own manager socket is served by one long-lived worker, and
	# that is the process whose loop keeps this peer's control socket. Dialling
	# here means the callback belongs to a worker that is still there when the
	# peer answers (a request worker's dial was gone before its hello).
	my $state = &remote_input_socket_for($rm, $data->{'browser_tab_id'}, $events);
	return { ok => 1, queued => 1, socket => 1 } if $state == 1;
	# A young dial already holds this batch and will flush it on hello (or on
	# the signed route if the dial gives up), so sending it here too would
	# apply it twice.
	return { ok => 1, queued => 1, socket => 0 } if $state == 0;
	my $result = &remote_input_http($rm, $events);
	$result->{'socket'} = 0 if ref $result eq 'HASH';
	return $result;
}

# ---- the Guide's write path: stage, then promote or drop ------------------
# The Guide never writes an appointment straight in. It stages a proposal, the
# person sees it, and only a promote turns it into a real appointment.
# The Guide's write path as named subs, so the routes and the voice brain share
# one implementation: a proposal staged by a spoken "remind me to ..." lands in
# the same staged_appointments row a typed one would.
sub guide_stage_appointment($c, $params) {
	my $uuid = &subs::random_string_creator(40);
	my $now = &subs::rightNow();
	my $app = &subs::unformat_name($params->{'app'} || '');
	# An appointment with no app is not a thing to file: ask which one rather than
	# staging a blank row that would show up unnamed in Running.
	return { ask => 'Which app should that appointment go under?' } unless length $app;
	my $type = $params->{'type'} || 'stop';
	$type = 'stop' if $type eq 'usual';
	my $timestamp = &guide_when_ms($params->{'timestamp'});
	# A proposed moment still ahead has nothing to stop: a create that named no
	# type is a start the alarm fires then. Left as "stop", the writer found no
	# open session, wrote nothing, and promote still answered "saved".
	$type = 'start' if $type eq 'stop' && !$params->{'type'} && $timestamp > $now + 60_000;
	# A reminder's standalone Clock alarm now carries the moment it is for, so it
	# can fire on any day; the house-zone day is still handed back so a caller can
	# say which day it is, but it no longer decides whether an alarm is set. Decide
	# it here, in the house zone, so the screen and the wrist read the same answer.
	my $today = &subs::clock_zone_text($now, undef, '%Y-%m-%d');
	my $day = &subs::clock_zone_text($timestamp, undef, '%Y-%m-%d');
	my $same_day = ($day ne '' && $day eq $today) ? 1 : 0;
	my $title = $params->{'title'} || '';
	my $notes = $params->{'notes'} || '';
	my $data = $params->{'data'} || '';
	# resolved to the tree's own sign now (a start accrues negative), so the staged
	# row shows the length the person will get
	my $duration = &guide_duration_ms($params->{'duration'}, $type);
	# The standalone Clock alarm a reminder sets takes the moment it is for as an
	# exact epoch millisecond, so a later day rings there too. The hour and minute
	# are read here, in the house zone, for the row's face and for a caller that
	# can only carry a clock time; the date names the house-zone day the same way.
	my $alarm_hour = &subs::clock_zone_text($timestamp, undef, '%H');
	my $alarm_minute = &subs::clock_zone_text($timestamp, undef, '%M');
	my $alarm = {
		action => 'add',
		hour => ($alarm_hour =~ /^\d+$/) ? 0 + $alarm_hour : 0,
		minute => ($alarm_minute =~ /^\d+$/) ? 0 + $alarm_minute : 0,
		label => ($title ne '' ? $title : $app),
		same_day => $same_day,
		at => $timestamp,
		date => $day,
	};
	&subs::db_insert('staged_appointments', {
		uuid => $uuid, staged_time => $now, source => ($params->{'source'} || 'guide'),
		app => $app, type => $type, timestamp => $timestamp, title => $title,
		notes => $notes, data => $data, duration => (defined $duration ? $duration : ''),
		device => ($params->{'device'} || &subs::device_setter()), status => 'pending'
	});
	return { staged => $uuid, app => $app, type => $type, timestamp => $timestamp, title => $title, duration => $duration, same_day => $same_day, alarm => $alarm };
}

sub guide_promote_staged($c, $uuid) {
	my $row = &subs::db_select('staged_appointments', undef, { uuid => $uuid })->hash;
	return { error => 'no such staged appointment' } unless $row;
	# A proposal can be promoted once. A repeated request (a double press, a
	# retry, a second yes) must not write a second appointment or reapply the
	# same change.
	if (defined $row->{'status'} && length $row->{'status'} && $row->{'status'} ne 'pending') {
		return { error => 'that appointment was already handled' };
	}
	# a staged change edits an appointment that already exists, a staged delete
	# removes one, a staged create makes a new one - the row's kind tells them apart
	return guide_promote_delete($c, $row) if (($row->{'kind'} || '') eq 'delete');
	return guide_promote_update($c, $row) if (($row->{'kind'} || '') eq 'update');
	my $real_uuid = &subs::random_string_creator(40);
	my $notes = $row->{'title'} ? ($row->{'title'} . ($row->{'notes'} ? (" \x{2014} " . $row->{'notes'}) : '')) : $row->{'notes'};
	# Write through appointment_writer, not straight to the table. A bare insert
	# left the app's model/options empty, and the details view then met a string
	# where it wanted a hash; the writer works those out, fires the header, alarms
	# and budget, and stamps the row. source 'guide' marks it as the Guide's own,
	# so its auto-made appointments can be told apart from the person's.
	my $type = (($row->{'type'} // '') eq '' || ($row->{'type'} // '') eq 'usual') ? 'stop' : $row->{'type'};
	my $appt = {
		uuid => $real_uuid,
		app => $row->{'app'},
		type => $type,
		timestamp => $row->{'timestamp'},
		server_time => &subs::rightNow(),
		notes => $notes,
		source => 'guide',
		device => $row->{'device'} || &subs::device_setter(),
		# A create whose type is stop is a one-off log entry, not a press that
		# closes an open session: the writer inserts a finished record for it.
		($type eq 'stop' ? (completed_row => 1) : ()),
	};
	# only hand data on when it is real JSON; an empty string is not
	$appt->{'data'} = $row->{'data'} if defined $row->{'data'} && $row->{'data'} =~ /^\s*[\[\{]/;
	# the length the person gave rides through as the negative accrual the tree stores
	$appt->{'duration'} = $row->{'duration'} if defined $row->{'duration'} && $row->{'duration'} =~ /^-?[0-9]+$/ && $row->{'duration'} != 0;
	my $written = &Manager::appointment_writer($c, $appt);
	# A stop with no open session - or one the replay guard dropped - writes no row
	# and returns an empty hash. Do not mark that promoted or answer "saved": the
	# person would look for an appointment that was never written.
	if (ref $written eq 'HASH' && !scalar keys %{$written}) {
		return { error => 'nothing was written: there is no open '
			. (&subs::format_name($row->{'app'}) || 'appointment') . ' session to stop' };
	}
	# The writer returns the row it was handed even when the insert never
	# landed, so an empty hash is not the only "nothing was written" case. A
	# create this promote names as a start or a record must be readable back at
	# the uuid it was given; otherwise say so instead of marking it promoted.
	if (($appt->{'type'} // '') =~ /^(?:start|record)$/) {
		my $landed = &subs::db_select('appointments', undef, { uuid => $real_uuid })->hash;
		return { error => 'nothing was written: the appointment did not reach the log' }
			unless $landed;
	}
	&subs::db_update('staged_appointments', { status => 'promoted' }, { uuid => $uuid });
	return { promoted => $uuid, uuid => $real_uuid, app => $row->{'app'} };
}

1;
