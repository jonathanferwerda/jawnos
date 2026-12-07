package Manager;

# Manager helpers, part 16 of 37. Moved out of Manager.pl so a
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
use Time::HiRes ();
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

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# The inventory measure fast path pulls the displayed reading out of every
# measures batch with SQLite's JSON1 functions instead of decoding each row's
# whole batch with JSON::PP. The extracted series is cached per worker: the
# key is the app and display, the version is the app's row count and newest
# write stamps, so a write - which always stamps a fresh server_time - makes
# the next request miss instead of serving a stale historical period. The
# hash is bounded by a small entry cap; the oldest entry is dropped first.
our %inventory_measure_series_cache;
our %inventory_measure_series_stats;
our $inventory_measure_series_seq = 0;
our $inventory_json1_ok = 1;

sub inventory_details($c,$settings) {
	my $app = $c->param('app');
	my $server_time = &subs::rightNow();
	my $timestamp = $c->param('timestamp');
	# The windows are built from this request's moment, so a running session is
	# read to that moment too. Using the later server time left a sliver of the
	# session past every "Nnext" window's opening edge, which put a second or so
	# of duration on every future scope.
	my $view_now = ($timestamp && $timestamp =~ /^[0-9]+$/) ? $timestamp : $server_time;
	my $appts = [];
	if ($c->param('display')) {
		$settings->{'s_display'} = $c->param('display');
		$settings->{'s_movement'} = $c->param('movement');
		$settings->{'s_scope_count'} = $c->param('scope_count');
		$settings->{'s_visual'} = $c->param('visual');
		$settings->{'s_calc'} = $c->param('calc');
		$settings->{'s_lock'} = $c->param('lock');
	}
	# the canvas a walk happened on lends its unit to the page button: the fresh
	# gesture carries it on the request, the setting keeps it for the loads after
	my $page_scope = $c->param('page_scope') || $settings->{'s_page_scope'} || '';

	unless ($settings->{'s_display'}) {
		&subs::setting_setter({ app => $app, setting => 's_display', value => 'occurences'});
		$settings->{'s_display'} = 'occurences';
	}
	my $s_display = $settings->{'s_display'};
	# The Allocation visual is hidden: its table mixed unrelated value ranges in
	# one numbered grid. A stored choice reads as the timeline until it is rebuilt.
	$settings->{'s_visual'} = 'historical' if (($settings->{'s_visual'} || '') eq 'allocation');
	$settings->{'s_movement'} = eval { decode_json $settings->{'s_movement'} } || ['all'];
	# Only the columns this panel reads (the row walk, the share wheel, the
	# budget pass that is handed $appts, and the row hashes the returner points
	# at) are fetched, rather than every column of the wide appointments table.
	# `model` is matched in the WHERE and returned with the row: it names the
	# app for some rows, and it keeps the row the same shape the query matched.
	$appts = &subs::db_query('select uuid, app, model, type, timestamp, duration, total, quantity, amount, unit, measures, server_time, source from appointments where app = ? or model = ? order by timestamp', $app, $app)->hashes;
	my $movements = [ 'all' ];
	my %movement_seen = ( all => 1 );
	foreach my $a ( @{$appts} ) {
		push @{$movements}, $a->{'type'} unless $movement_seen{$a->{'type'}}++;
	}
	push @{$movements}, 'start' unless $movement_seen{'start'};
	if ($settings->{'s_movement'} == undef || grep { $_ eq 'all' } @{$settings->{'s_movement'}} ) {
	}
	else {
		my $new_appts = [];
		foreach my $sm ( @{$settings->{'s_movement'}} ) {
			push @{$new_appts}, grep { $_->{'type'} eq $sm } @{$appts};
		}
		$appts = $new_appts;
	}
	my @display_options;
	foreach my $k ( keys %{$gb::budget_modes} ) {
		my $formatted_name = &subs::format_name($k);
		if ($k eq 'quantity') {
			$formatted_name = $formatted_name . ' (' . $settings->{'unit'} . ')';
		}
		my $bm = { name => $k, formatted_name => $formatted_name };
		push @display_options, $bm;

	}
	my $am = eval { return decode_json $settings->{'app_measures'} } || {};
	foreach my $ameas ( keys %{$am} ) {
		my $formatted_name = &subs::format_name($ameas);
		# A measure definition is a hash; an older row may carry the reading
		# itself as a bare value, and that one simply has no unit.
		my $entry = $am->{$ameas};
		my $unit = (ref $entry eq 'HASH') ? $entry->{'unit'} : undef;
		if ($unit) {
			$formatted_name = $formatted_name . ' (' . $unit . ')';
		}
		push @display_options, { name => $ameas, formatted_name => $formatted_name } unless grep { $_->{'name'} eq $ameas } @display_options;
	}
	# A measure remembers its own reading: steps is summed, weight averaged. The
	# app's s_calc is only the fallback for one that was never set, and while a
	# measure is displayed its own calc is the one in force - so the statistic, the
	# budget and the panel all agree without re-picking. measure_calc_json rides
	# out to the calc select, so the client knows which ones are measures.
	my %measure_calc;
	foreach my $ameas ( keys %{$am} ) {
		my $mc = &subs::setting_grabber({ app => $app, setting => 'measure_calc', subsetting => $ameas });
		$mc = $settings->{'s_calc'} unless (defined $mc && length $mc);
		$mc = 'sum' unless (defined $mc && length $mc);
		$measure_calc{$ameas} = $mc;
	}
	$settings->{'s_calc'} = $measure_calc{$s_display} if defined $measure_calc{$s_display};
	my $is_measure = defined $measure_calc{$s_display};
	my $measure_calc_json = encode_json(\%measure_calc);

	my @time_scopes;
	my @time_widths;
	my $scope_page = 0;
	my $scope_page_max = 24;

	my @time_lengths = qw/minute hour day week month year/;
	if ($settings->{'s_visual'} eq 'allocation') {
		@time_scopes = undef;
		for (my $n = 0; $n <= 366; $n++) {
			push @time_scopes, $n;
		}
		@time_lengths = qw/second minute hour mday month year wday yday isdst/;
		@time_widths = ( 60, 60, 24, 31, 12, 150, 7, 365, 2 );
	}
	else {
		# the page of periods the rows cover: now first, then the blocks before
		# it (or the ones past next) as a graph is scrolled sideways
		$scope_page = $settings->{'s_scope_page'} || 0;
		$scope_page = $scope_page_max if $scope_page > $scope_page_max;
		$scope_page = -$scope_page_max if $scope_page < -$scope_page_max;
		@time_scopes = &subs::time_scope_page({ count => $settings->{'s_scope_count'} || 30, page => $scope_page });
	}

	if ($c->param('scope')) {
		my $scope = &subs::unformat_name($c->param('scope'));
		my $return_n = 0;
		for ( my $n = 0; $n <= scalar @time_lengths; $n++ ) {
			if ( $time_lengths[$n] eq $scope ) { $return_n = $n - 1; }
			if ($c->param('zone')) {
				if ($return_n > 1) {
					my @timey_widths = ( 60, 24, 7, 30, 12, 10 );
					@time_scopes = ('this','last');
					push @time_widths, $timey_widths[$return_n];
					for (my $n = 2; $n <= $timey_widths[$return_n]; $n++) {
						push @time_scopes, $n . 'last';
					}

				}
			}
		}
		@time_lengths = grep { $_ eq $time_lengths[$return_n] } @time_lengths;
	}
	# when the app happens, as profiles for the "when" wheel: by the hour of the
	# day and by the day of the week, read off the appointments themselves
	my @hour_profile = (0) x 24;
	my @weekday_profile = (0) x 7;
	foreach my $a ( @{$appts} ) {
		next unless ($a->{'timestamp'} || '') =~ /[0-9]/;
		my @lt = localtime( ($a->{'timestamp'} + 0) / 1000 );
		$hour_profile[$lt[2]]++;
		$weekday_profile[$lt[6]]++;
	}
	my @revised_time_scopes = @time_scopes;
	my $returner = {
		longest => $appts->[0],
		shortest => $appts->[0],
		betweens => [],
		between_total => 0,
		between_average => 0,
		longest_between => {},
		shortest_between => {},
		first_seen => $appts->[0],
		'last_seen' => $appts->[0],
		first_recorded => {},
		last_recorded => {},
		average_duration => 0,
		total_duration => 0,
		total_occurences => 0,
		settings => $settings,
		scopes => \@time_scopes,
		time_lengths => \@time_lengths,
		time_widths => \@time_widths,
		timestamp => $timestamp,
		scope_page => $scope_page,
		scope_page_max => $scope_page_max,
		page_scope => $page_scope,
		app => $app,
		hour_profile => \@hour_profile,
		weekday_profile => \@weekday_profile,
		budget_status => {},
	};
	my $bmt = scalar grep { $_ eq $s_display } keys %{$gb::budget_modes};
	# duration_sayer re-parses and re-formats its argument on every call, but the
	# window loops ask for the same handful of values thousands of times
	my %duration_sayer_cache;
	my $duration_sayer = sub {
		my $value = shift;
		my $key = defined $value ? $value : '';
		return $duration_sayer_cache{$key} if exists $duration_sayer_cache{$key};
		return $duration_sayer_cache{$key} = &subs::duration_sayer($value);
	};
	# measures only feed the two custom-measure paths below, so the JSON decode can
	# be skipped entirely for the budget-mode displays
	my $measures_required = ($settings->{'s_visual'} eq 'allocation') || ($bmt == 0);

	# "$a" => the extracted (timestamp, displayed value) list for a row that
	# is taking the SQL fast path. Keyed by the row's address so no extra field
	# rides out on the appointment hash the returner hands the client.
	my %measure_fast;
	my %measure_pending;
	my %measure_fast_bucket;
	my %measure_mutate;
	my $measure_series;
	my $measure_text = 0;

	if ( scalar @{$appts} > 0 ) {
		# The whole app's readings in the displayed measure, pulled out once with
		# SQLite's JSON1 functions and cached per worker. Rows whose readings do
		# not all sit inside every window they would be tested against fall back
		# to the decoder below, so the promote-to-own-row path is untouched.
		if ($measures_required && ($settings->{'s_visual'} eq 'historical' || $settings->{'s_visual'} eq '')) {
			my $measure_info = inventory_measure_series($app, $s_display);
			if ($measure_info) {
				$measure_series = $measure_info->{'series'};
				$measure_text = 1 if ($measure_info->{'type'} || '') eq 'text';
				# A high/low bucket holds the winning reading itself, so a display
				# that mixes text and numeric readings would make the bucket's
				# scalar type depend on the winner. Leave that shape to the decoder;
				# sum and average numify and do not care.
				if (($measure_info->{'type'} || '') eq 'mixed'
					&& ($settings->{'s_calc'} eq 'high' || $settings->{'s_calc'} eq 'low')) {
					$measure_series = undef;
				}
			}
		}
		# the time windows only depend on the request timestamp, so they are computed
		# once here instead of calling father_time for every appointment
		my @time_windows;
		if ($settings->{'s_visual'} eq 'historical' || $settings->{'s_visual'} eq '') {
			foreach my $ts (@time_scopes) {
				foreach my $scope (@time_lengths) {
					my ($bt, $temp_timestamp) = &father_time({
						scope => $scope,
						ts => $ts,
						lock => $settings->{'s_lock'},
						timestamp => $timestamp
					});
					push @time_windows, [ $ts, $scope, $bt, $temp_timestamp ];
				}
			}
		}
		# The windows a row can belong to, grouped by length: the "this" and
		# "Nlast" windows tile the timeline without overlapping, so a row lands in
		# at most one of them and a binary search finds it. Only the "Nnext"
		# windows stack (each reaches past the one before it), so they are walked
		# only when a row actually reaches into them. Comparing every row against
		# all 366 windows is what made a busy app's panel slow.
		my %windows_by_length;
		my $window_order = 0;
		foreach my $window (@time_windows) {
			$window->[4] = $window_order++;
			my $w_scope = $window->[1];
			my $group = ($window->[0] =~ /next/) ? 'nested' : 'tiled';
			push @{$windows_by_length{$w_scope}->{$group}}, $window;
		}
		foreach my $w_scope (keys %windows_by_length) {
			foreach my $group (qw/tiled nested/) {
				my $list = $windows_by_length{$w_scope}->{$group} or next;
				@{$list} = sort { $a->[2] <=> $b->[2] || $a->[3] <=> $b->[3] } @{$list};
				my $min_bt = $list->[0]->[2];
				my $max_tt = $list->[0]->[3];
				foreach my $w (@{$list}) {
					$min_bt = $w->[2] if $w->[2] < $min_bt;
					$max_tt = $w->[3] if $w->[3] > $max_tt;
				}
				$windows_by_length{$w_scope}->{$group . '_min_bt'} = $min_bt;
				$windows_by_length{$w_scope}->{$group . '_max_tt'} = $max_tt;
			}
		}
		# What the deferred budget readings add up to: the running value each
		# bucket held when a row was added, and how many rows were added.
		my %budget_accumulator;
		# The scopes an occurrence display touched. Its average is the scope total
		# over the fixed number of tiled periods, so it only has to be written once
		# after the walk instead of once per row in the window.
		my %occ_scope_seen;

		# A measures row carries a batch of unrelated readings (a weather row
		# holds pressure, humidity, condition and temperature), and the panel
		# shows one. Decoding the whole batch with JSON::PP for every row was
		# most of a busy panel's time; this pulls out the objects that carry the
		# display and decodes only those, falling back to the whole array when it
		# cannot be sure of the boundaries.
		# The display is fixed for the request, so its encoded form is read once
		# instead of re-encoding the same key for every row.
		my $display_quoted = $measures_required ? encode_json($s_display) : '';
		my $measure_readings = sub {
			my ($raw, $display) = @_;
			return [] unless defined $raw && length $raw;
			# the display is fixed for the request, so its encoded form is read
			# once instead of re-encoding the same key for every row
			my $quoted = $display eq $s_display ? $display_quoted : encode_json($display);
			return [] if index($raw, $quoted) < 0;
			my $needle = $quoted . ':';
			unless (index($raw, $needle) >= 0) {
				my $all = eval { decode_json($raw) };
				return ref $all eq 'ARRAY' ? $all : [];
			}
			my (@kept, %seen);
			my $pos = 0;
			while (($pos = index($raw, $needle, $pos)) >= 0) {
				my $start = rindex($raw, '{', $pos);
				my $end = $start >= 0 ? index($raw, '}', $pos) : undef;
				$end = undef if defined $end && $end < 0;
				unless (defined $end) {
					my $all = eval { decode_json($raw) };
					return ref $all eq 'ARRAY' ? $all : [];
				}
				my $object = eval { decode_json(substr($raw, $start, $end - $start + 1)) };
				unless (ref $object eq 'HASH' && defined $object->{$display}) {
					my $all = eval { decode_json($raw) };
					return ref $all eq 'ARRAY' ? $all : [];
				}
				push @kept, $object unless $seen{$start}++;
				$pos = $end + 1;
			}
			return \@kept;
		};

		# The windows one moment can belong to, in the order the walk visits
		# them. The "this" and "Nlast" windows tile the timeline and the "Nnext"
		# windows stack; a row's candidate list is the tiled window that holds it
		# plus the next windows that reach past it. Shared by the normal walk and
		# the promotion emulation so both see the same windows in the same order.
		my $candidate_for = sub {
			my ($starts_t, $ends_at, $use_overlap) = @_;
			my @candidate_windows;
			foreach my $w_scope (@time_lengths) {
				my $groups = $windows_by_length{$w_scope} or next;
				my $tiled = $groups->{'tiled'};
				if ($tiled && @{$tiled}) {
					my ($lo, $hi) = (0, scalar @{$tiled});
					while ($lo < $hi) {
						my $mid = int(($lo + $hi) / 2);
						if ($tiled->[$mid]->[3] <= $starts_t) { $lo = $mid + 1 }
						else { $hi = $mid }
					}
					for (my $i = $lo; $i < scalar @{$tiled}; $i++) {
						my $w = $tiled->[$i];
						last if $use_overlap ? ($w->[2] >= $ends_at) : ($w->[2] > $starts_t);
						next unless $use_overlap ? ($w->[2] < $ends_at && $w->[3] > $starts_t) : ($w->[2] <= $starts_t && $w->[3] > $starts_t);
						push @candidate_windows, $w;
					}
				}
				my $nested = $groups->{'nested'};
				if ($nested && @{$nested}
					&& $groups->{'nested_max_tt'} > $starts_t
					&& ($use_overlap ? ($groups->{'nested_min_bt'} < $ends_at) : ($groups->{'nested_min_bt'} <= $starts_t))) {
					foreach my $w (@{$nested}) {
						next unless $use_overlap ? ($w->[2] < $ends_at && $w->[3] > $starts_t) : ($w->[2] <= $starts_t && $w->[3] > $starts_t);
						push @candidate_windows, $w;
					}
				}
			}
			@candidate_windows = sort { $Manager::a->[4] <=> $Manager::b->[4] } @candidate_windows if scalar @candidate_windows > 1;
			return @candidate_windows;
		};

		# One reading folded into a window's bucket, exactly as both the decoder
		# walk and the fast path do it. An average's running value is only read
		# after a window's readings are in, so accumulate it here and format it
		# once in $finalize_average instead of on every reading.
		my $add_measure_reading = sub {
			my ($bucket, $value, $scope) = @_;
			my $mk = $s_display;
			$bucket->{$mk . '_occurences'} += 1;
			if ($settings->{'s_calc'} eq 'average') {
				$bucket->{'t_' . $mk} += $value;
			}
			elsif ($settings->{'s_calc'} eq 'high') {
				$bucket->{$mk} = $value unless $bucket->{$mk};
				my $current = $bucket->{$mk};
				if ($value > 0 + $current) { $bucket->{$mk} = $value; }
			}
			elsif ($settings->{'s_calc'} eq 'low') {
				$bucket->{$mk} = $value unless $bucket->{$mk};
				my $current = $bucket->{$mk};
				if ($value < 0 + $current) { $bucket->{$mk} = $value; }
			}
			else {
				$bucket->{$mk} += $value;
			}
			$returner->{'total'}->{$scope}->{$mk} += 1;
		};

		# The average a window's bucket ends on, formatted once with the last
		# reading's precision (the decoder formats after every reading, but only
		# the value at the end of the window is ever read).
		my $finalize_average = sub {
			my ($bucket, $last_value) = @_;
			return unless $settings->{'s_calc'} eq 'average' && defined $last_value;
			my $mk = $s_display;
			my $sprinter = ($last_value < 1 && $last_value > -1) ? "%.4f" : "%.2f";
			$bucket->{$mk} = sprintf($sprinter, $bucket->{'t_' . $mk} / $bucket->{$mk . '_occurences'});
			$bucket->{$mk} = 0 unless defined $bucket->{$mk};
		};

		# The per-row bookkeeping a window receives after its readings, for the
		# promotion emulation (starts_here always true, no duration overlap).
		my $bookkeep_measure = sub {
			my ($bucket, $window, $row_ts, $row_value) = @_;
			my ($ts, $scope, $bt, $tt) = @{$window};
			$bucket->{'timestamp'} = $row_ts;
			$bucket->{'occurences'} += 1;
			if ($ts !~ /^[0-9]+next/) {
				my $contribution = abs $row_value;
				$returner->{'total'}->{$scope}->{$s_display} += $contribution;
				$returner->{'count'}->{$scope}->{$s_display} += 1;
			}
			if ($settings->{'budget'} && $bucket->{$s_display} != 0 && ($settings->{'s_calc'} eq 'sum' || $is_measure)) {
				my $bkey = $ts . "\x1f" . $scope;
				my $acc = ($budget_accumulator{$bkey} ||= {
					ts => $ts, scope => $scope, bucket => $bucket,
					count => 0, sum => 0, last_value => 0,
				});
				$acc->{'count'}++;
				$acc->{'sum'} += $bucket->{$s_display};
				$acc->{'last_value'} = $bucket->{$s_display};
			}
			my $name = $s_display;
			my $value = $bucket->{$name};
			if ($value > $returner->{'highest'}->{$scope}->{$name}) {
				$returner->{'highest'}->{$scope}->{$name} = $value;
			}
			elsif ($returner->{'highest'}->{$scope}->{$name} == undef) {
				$returner->{'highest'}->{$scope}->{$name} = $value;
			}
			if ($value < $returner->{'lowest'}->{$scope}->{$name}) {
				$returner->{'lowest'}->{$scope}->{$name} = $value;
			}
			elsif ($returner->{'lowest'}->{$scope}->{$name} == undef) {
				$returner->{'lowest'}->{$scope}->{$name} = $value;
			}
			$bucket->{'start_timestamp'} = $bt;
			$bucket->{'end_timestamp'} = $tt;
		};

		# When the decoder nulls an aliased reading ($measure = undef), the rest
		# of that window's key loop still runs on the empty hash it autovivifies:
		# every key after the display aggregates "undef", creating t_<key> and
		# <key>_occurences in the bucket. Fold that in so a promoted shape's
		# buckets are byte-identical.
		my $add_null_reading = sub {
			my ($bucket, $mk, $scope) = @_;
			$bucket->{$mk . '_occurences'} += 1;
			if ($settings->{'s_calc'} eq 'average') {
				$bucket->{'t_' . $mk} += 0;
				$bucket->{$mk} = sprintf("%.4f", $bucket->{'t_' . $mk} / $bucket->{$mk . '_occurences'});
				$bucket->{$mk} = 0 unless defined $bucket->{$mk};
			}
			elsif ($settings->{'s_calc'} eq 'high' || $settings->{'s_calc'} eq 'low') {
				$bucket->{$mk} = undef unless $bucket->{$mk};
			}
			else {
				$bucket->{$mk} += 0;
			}
			$returner->{'total'}->{$scope}->{$mk} += 1;
		};

		# Two JSON paths can spell the same reading value (an integral real is
		# 1.0 to JSON1 and 1 to JSON::PP); compare textually, then numerically.
		my $same_value = sub {
			my ($x, $y) = @_;
			return 1 if !defined $x && !defined $y;
			return 0 if !defined $x || !defined $y;
			my $xs = "$x";
			my $ys = "$y";
			return 1 if $xs eq $ys;
			if ($xs =~ /^-?[0-9]+(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?$/ && $ys =~ /^-?[0-9]+(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?$/) {
				return $x == $y ? 1 : 0;
			}
			return 0;
		};

		# constant time membership test for measures promoted to their own appointment
		my %appt_uuids;
		$appt_uuids{$_->{'uuid'}} = 1 for @{$appts};
		foreach my $a ( @{$appts} ) {
			if ($measures_required && $a->{'measures'} && !$a->{'measure_dejsonified'} && !ref $a->{'measures'}) {
				# A row whose extracted series is known is decoded only if one of
				# its readings needs the promote path; that decision waits until the
				# row's candidate windows are known. Everything else decodes now.
				# A synthetic row pushed below already carries its decoded reading
				# as an array, so the ref test keeps it from being decoded again.
				if ($measure_series && defined $a->{'uuid'} && exists $measure_series->{$a->{'uuid'}}) {
					$measure_pending{"$a"} = $measure_series->{$a->{'uuid'}};
				}
				else {
					$a->{'measures'} = $measure_readings->($a->{'measures'}, $s_display);
				}
				$a->{'measure_dejsonified'} = 1;
			}
			if (($a->{'type'} eq 'start' || $a->{'type'} eq 'record')) {
				if ($a->{'timestamp'} < $view_now) {
					$a->{'duration'} = $view_now - $a->{'timestamp'};
				}
				else {
					# A play session measures the play; it never borrows the app's usual
					# duration to make a future bar look long.
					$a->{'duration'} = ((lc($a->{'source'} // '') =~ /^(?:game|browser_game)$/)
						|| ($a->{'app'} // '') eq 'games')
						? 0 : &subs::time_abbrev_translator($settings->{'duration'});
				}
			}
			# The open session is why a current row can be far larger than the
			# app duration; name it so the numbers do not read as recorded time.
			if (($a->{'type'} eq 'start' || $a->{'type'} eq 'record') && $a->{'timestamp'} < $view_now) {
				if (!$returner->{'running'} || $a->{'timestamp'} > $returner->{'running'}->{'timestamp'}) {
					$returner->{'running'} = {
						timestamp => $a->{'timestamp'},
						duration => $a->{'duration'},
						duration_text => $duration_sayer->($a->{'duration'} / 1000),
					};
				}
			}
			$a->{'duration'} = abs $a->{'duration'};
			# where the session ends: read once so a window that cannot overlap it
			# costs only the two comparisons below
			my $ends_at = ($a->{'timestamp'} || 0) + ($a->{'duration'} || 0);
			if (($s_display eq 'total') && ($a->{'total'} == 0 || $a->{'total'} == undef)) {
				next;
			}
			if ($settings->{'s_visual'} eq 'historical' || $settings->{'s_visual'} eq '') {
				# Only the windows this row can touch: the one tiled window that
				# holds its moment (and, for a duration, the few the session
				# spans), plus any next window it reaches into.
				my $starts_t = $a->{'timestamp'};
				my $use_overlap = ($s_display eq 'duration' && $ends_at > $starts_t);
				my @candidate_windows = $candidate_for->($starts_t, $ends_at, $use_overlap);
				# A row takes the extracted-series fast path only when every reading
				# already sits inside every window the row touches. If one is outside,
				# the promote-to-own-row path runs: the decoder for a general shape, or
				# the emulation below for a single duration-less measure row.
				if ($bmt == 0 && $measure_pending{"$a"}) {
					my $series = $measure_pending{"$a"};
					my $all_inside = 1;
					foreach my $reading (@{$series}) {
						my $rts = $reading->{'ts'};
						foreach my $w (@candidate_windows) {
							if (!defined $rts || $rts < $w->[2] || $rts >= $w->[3]) { $all_inside = 0; last }
						}
						last unless $all_inside;
					}
					if ($all_inside) {
						$measure_fast{"$a"} = $series;
						# With no candidate window the decoded walk never ran, so it never
						# moved a reading's ts to timestamp; remember that for the
						# metadata rows decoded after the walk.
						$measure_mutate{$a->{'uuid'}} = @candidate_windows ? 1 : 0;
						$inventory_measure_series_stats{'fast_rows'}++;
					}
					else {
						# The promotion path, emulated for the single-row measure shape:
						# decode the batch once for the few rows the returner points at,
						# run a reading state machine over the ordered windows, and
						# aggregate each promoted reading into its own windows instead of
						# building a row object for every one of 20k readings.
						my $emulated = 0;
						my $raw = defined $a->{'measures'} ? $a->{'measures'} : '';
						my $all = eval { decode_json($raw) };
						my $guard = ($a->{'type'} ne 'start' && $a->{'type'} ne 'record')
							&& (!defined $a->{'duration'} || $a->{'duration'} == 0)
							&& @{$appts} == 1;
						if ($guard && ref $all eq 'ARRAY') {
							my @objs = grep { ref $_ eq 'HASH' && defined $_->{$s_display} } @{$all};
							my $needle = encode_json($s_display) . ':';
							# The decoder's measure_readings() takes the same objects only when
							# the display key is a plain "name": token; otherwise it returns
							# the whole array. Verify the extracted series lines up before
							# trusting the decoded batch in its place.
							if (index($raw, $needle) >= 0 && scalar(@objs) == scalar(@{$series})) {
								my $ok = 1;
								my @orig_keys;
								foreach my $i (0 .. $#objs) {
									my $o = $objs[$i];
									# The key order the decoder's first window captured, before the
									# ts -> timestamp move changes the hash.
									$orig_keys[$i] = [ keys %{$o} ];
									# The decoder moves ts to timestamp on the first window, so do it
									# now and let every later step read the moved value.
									if ($o->{'ts'} && $o->{'ts'} ne '') {
										$o->{'timestamp'} = $o->{'ts'};
										delete $o->{'ts'};
									}
									# The state machine takes the uuid from the extracted series; make
									# sure the decoded object agrees before it is used in its place.
									if ($same_value->($o->{$s_display}, $series->[$i]->{$s_display})
										&& $same_value->($o->{'uuid'}, $series->[$i]->{'uuid'})) {
										next;
									}
									$ok = 0;
									last;
								}
								if ($ok) {
									# Parent windows: aggregate the alive readings in array order,
									# record a first-time outside reading for promotion, and kill
									# one already promoted when it is outside again. A dead reading
									# is skipped in every later window, exactly as the decoder's
									# aliased $measure = undef suppresses it.
									my $count = scalar @objs;
									my @dead = (0) x $count;
									my @null_slot;   # died in the last window with nothing after it to autovivify
									my %seen = %appt_uuids;
									my @promos;
									my $widx = 0;
									my $last_widx = $#candidate_windows;
									foreach my $window (@candidate_windows) {
										my ($ts, $scope, $bt, $tt) = @{$window};
										my $bucket = $returner->{$ts}->{$scope} ||= {};
										my $last_added;
										for my $i (0 .. $count - 1) {
											next if $dead[$i];
											my $o = $objs[$i];
											my $rt = $o->{'timestamp'};
											if (defined $rt && $rt >= $bt && $rt < $tt) {
												$last_added = $o->{$s_display};
												$add_measure_reading->($bucket, $o->{$s_display}, $scope);
											}
											else {
												my $su = $series->[$i]->{'uuid'};
												my $ukey = defined $su ? $su : '';
												if ($seen{$ukey}) {
													$dead[$i] = 1;
													# The rest of this window's key loop runs on the empty hash
													# the alias left behind; the first window still had ts,
													# a later one has timestamp.
													my @keys = $widx == 0 ? @{$orig_keys[$i]} : keys %{$o};
													my $hit = 0;
													my $has_after = 0;
													foreach my $mk (@keys) {
														if (!$hit) { $hit = 1 if $mk eq $s_display; next; }
														next if $mk eq 'uuid';
														$has_after = 1;
														$add_null_reading->($bucket, $mk, $scope);
													}
													# With no later window and no key after the display to autovivify
													# the slot, the decoder leaves it undef (JSON null).
													$null_slot[$i] = 1 if $widx == $last_widx && !$has_after;
												}
												else {
													$seen{$ukey} = 1;
													push @promos, [ $o->{'timestamp'} || $o->{'ts'}, $su, $i ];
												}
											}
										}
										$finalize_average->($bucket, $last_added);
										$bookkeep_measure->($bucket, $window, $a->{'timestamp'}, $a->{$s_display});
										$widx++;
									}
									$a->{'occurences'} = 1;
									# The decoder's window test compares the appointment timestamp
									# numerically, which makes JSON::PP encode it as a number; do the
									# same here, and keep server_time a string until the cloned gap
									# rows have copied it (as the decoder does).
									$a->{'timestamp'} += 0 if defined $a->{'timestamp'};
									# The parent's returned batch: the readings still alive (ts already
									# moved to timestamp) and {} where the decoder's nulled slot was
									# autovivified.
									$a->{'measures'} = [ map { $dead[$_] ? ($null_slot[$_] ? undef : {}) : $objs[$_] } 0 .. $count - 1 ];
									$a->{'measure_dejsonified'} = 1;
									# Each promoted reading aggregates into the windows of its own ts,
									# in promotion order. Readings that share an instant share their
									# candidate windows, so compute them once per ts.
									my @promo_had;
									my %cand_cache;
									foreach my $p (@promos) {
										my ($pts, $puuid, $pidx) = @{$p};
										my $ck = defined $pts ? $pts : '';
										my $pw = $cand_cache{$ck} ||= [ $candidate_for->($pts, $pts, 0) ];
										foreach my $window (@{$pw}) {
											my ($ts, $scope) = @{$window};
											my $bucket = $returner->{$ts}->{$scope} ||= {};
											my $pv = $objs[$pidx]->{$s_display};
											$add_measure_reading->($bucket, $pv, $scope);
											$finalize_average->($bucket, $pv);
											$bookkeep_measure->($bucket, $window, $pts, undef);
										}
										push @promo_had, scalar(@{$pw});
									}
									# The metadata the returner exposes, in processing order (parent,
									# then promotions): betweens, last seen, the recorded extremes
									# and the longest/shortest gap.
									my @rows = ( [ 'parent', undef, $a->{'timestamp'}, $a->{'server_time'} ] );
									push @rows, [ 'promo', $_, $promos[$_]->[0], undef ] for 0 .. $#promos;
									my $last_ts = $a->{'timestamp'};
									my ($longest_kind, $longest_id, $longest_val);
									my ($shortest_kind, $shortest_id, $shortest_val);
									my ($last_seen_kind, $last_seen_id) = ('parent', undef);
									my ($first_rec_kind, $first_rec_id, $first_rec_sp);
									my ($last_rec_kind, $last_rec_id, $last_rec_sp);
									my $occ = 0;
									foreach my $r (@rows) {
										my ($kind, $id, $rts, $rsp) = @{$r};
										$occ++;
										my $between = $rts - $last_ts;
										if (defined $longest_val ? ($between > $longest_val) : ($between > 0)) {
											($longest_kind, $longest_id, $longest_val) = ($kind, $id, $between);
										}
										if (!defined $shortest_val || $between < $shortest_val) {
											($shortest_kind, $shortest_id, $shortest_val) = ($kind, $id, $between);
										}
										push @{$returner->{'betweens'}}, $between;
										$last_ts = $rts;
										($last_seen_kind, $last_seen_id) = ($kind, $id);
										my $spn = defined $rsp ? $rsp + 0 : 0;
										if ($spn > ($last_rec_sp // 0)) {
											($last_rec_kind, $last_rec_id, $last_rec_sp) = ($kind, $id, $spn);
										}
										# The decoder keeps moving first_recorded while the stored
										# server_time is undef (numeric 0), which a promoted row always
										# is; reproduce that test rather than a plain minimum.
										my $fsp = $first_rec_sp // 0;
										if ($spn < $fsp || $fsp == 0) {
											($first_rec_kind, $first_rec_id, $first_rec_sp) = ($kind, $id, $spn);
										}
									}
									$returner->{'total_occurences'} = $occ;
									$returner->{'total_duration'} = 0;
									# The average each scope ends on: the decoder wrote it after every
									# row, but only the final value is read.
									foreach my $scope (keys %{ $returner->{'count'} || {} }) {
										next unless $returner->{'count'}->{$scope}->{$s_display};
										$returner->{'average'}->{$scope}->{$s_display} = sprintf("%.2f", $returner->{'total'}->{$scope}->{$s_display} / $returner->{'count'}->{$scope}->{$s_display});
									}
									my %promo_row;
									my $promo_row = sub {
										my $id = shift;
										return $promo_row{$id} if $promo_row{$id};
										my ($pts, $puuid, $pidx) = @{$promos[$id]};
										# Decode the reading's own raw object (as the decoder does for the
										# promoted row) and move ts to timestamp.
										my $pm = eval { decode_json($series->[$pidx]->{'raw'}) };
										$pm = $objs[$pidx] unless ref $pm eq 'HASH';
										if ($pm->{'ts'} && $pm->{'ts'} ne '') {
											$pm->{'timestamp'} = $pm->{'ts'};
											delete $pm->{'ts'};
										}
										my $row = {
											app => $a->{'app'},
											timestamp => $pts,
											type => 'measure',
											uuid => $puuid,
											measures => [ $pm ],
											measure_dejsonified => 1,
											duration => 0,
										};
										$row->{'occurences'} = 1 if $promo_had[$id];
										return $promo_row{$id} = $row;
									};
									my $row_for = sub {
										my ($kind, $id) = @_;
										return $a if $kind eq 'parent';
										return $promo_row->($id);
									};
									$returner->{'last_seen'} = $row_for->($last_seen_kind, $last_seen_id);
									$returner->{'first_recorded'} = $row_for->($first_rec_kind, $first_rec_id) if defined $first_rec_kind;
									$returner->{'last_recorded'} = $row_for->($last_rec_kind, $last_rec_id) if defined $last_rec_kind;
									if (defined $longest_kind) {
										my $row = $longest_kind eq 'parent' ? { %$a } : { %{ $promo_row->($longest_id) } };
										$row->{'duration'} = $longest_val;
										$returner->{'longest_between'} = $row;
									}
									if (defined $shortest_kind) {
										my $row = $shortest_kind eq 'parent' ? { %$a } : { %{ $promo_row->($shortest_id) } };
										$row->{'duration'} = $shortest_val;
										$returner->{'shortest_between'} = $row;
									}
									$a->{'server_time'} += 0 if defined $a->{'server_time'};
									$inventory_measure_series_stats{'emulated_rows'}++;
									$inventory_measure_series_stats{'promoted_readings'} += scalar @promos;
									$emulated = 1;
								}
							}
						}
						if ($emulated) {
							delete $measure_pending{"$a"};
							next;
						}
						$a->{'measures'} = $measure_readings->($a->{'measures'}, $s_display);
						$inventory_measure_series_stats{'fallback_rows'}++;
					}
					delete $measure_pending{"$a"};
				}
				foreach my $window (@candidate_windows) {
					# half open [bt, tt): an instant on an edge belongs to the window
					# it opens, so the windows never overlap and never leave a gap
					my $starts_here = ($a->{'timestamp'} >= $window->[2] && $a->{'timestamp'} < $window->[3]);
					# A session that runs over a period's edge belongs to both periods:
					# its occurrence stays with the one it started in, but its time is
					# counted where it was actually spent. Other readings are instants and
					# stay in the window they open.
					my $overlap = 0;
					if ($s_display eq 'duration' && $a->{'timestamp'} < $window->[3] && $ends_at > $window->[2]) {
						$overlap = &appointment_overlap($a, $window->[2], $window->[3]);
					}
					next unless $starts_here || $overlap > 0;
					{
						# only unpack the matching windows: unpacking all of them is most of
						# what this loop spends its time on
						my ($ts, $scope, $bt, $temp_timestamp) = @{$window};
						# ||= creates the bucket: a plain read of the chain would leave it undef
						my $bucket = $returner->{$ts}->{$scope} ||= {};
						if ($bmt == 0 && $measure_fast{"$a"}) {
							# The extracted series already carries only readings in the
							# displayed measure, and every one of them is inside every
							# window this row touches, so each aggregates here exactly as
							# the decoded walk's display-key branch would.
							my $mk = $s_display;
							$measure_fast_bucket{"$ts\x1f$scope"} = 1 if @{$measure_fast{"$a"}};
							foreach my $reading (@{$measure_fast{"$a"}}) {
								my $value = $reading->{$mk};
								next unless defined $value;
								$bucket->{$mk . '_occurences'} += 1;
								if ($settings->{'s_calc'} eq 'average') {
									$bucket->{'t_' . $mk} += $value;
									my $sprinter = ($value < 1 && $value > -1) ? "%.4f" : "%.2f";
									$bucket->{$mk} = sprintf($sprinter, $bucket->{'t_' . $mk} / $bucket->{$mk . '_occurences'});
									$bucket->{$mk} = 0 unless defined $bucket->{$mk};
								}
								elsif ($settings->{'s_calc'} eq 'high') {
									$bucket->{$mk} = $value unless $bucket->{$mk};
									my $current = $bucket->{$mk};
									if ($value > 0 + $current) { $bucket->{$mk} = $value; }
								}
								elsif ($settings->{'s_calc'} eq 'low') {
									$bucket->{$mk} = $value unless $bucket->{$mk};
									my $current = $bucket->{$mk};
									if ($value < 0 + $current) { $bucket->{$mk} = $value; }
								}
								else {
									$bucket->{$mk} += $value;
								}
								$returner->{'total'}->{$scope}->{$mk} += 1;
							}
						}
						elsif ($a->{'measures'} && $bmt == 0 ) {

							foreach my $measure ( @{$a->{'measures'}} ) {
								# A reading that does not carry the chosen measure is skipped;
								# it must not stop the walk over the rest of the array (a
								# weight reading behind a steps reading was lost that way).
								# "defined" is the test: a zero or empty reading is a reading,
								# while a missing key (or a null) is not - the numeric
								# fallback here used to let every other key through and made
								# a weather row walk five unrelated readings per window.
								unless (defined $measure->{$s_display}) {
									next;
								}
								foreach my $mk ( keys %{$measure} ) {
									next if $mk eq 'uuid';

									if ($measure->{'ts'} && $measure->{'ts'} ne '') {
										$measure->{'timestamp'} = $measure->{'ts'};
										delete $measure->{'ts'};
									}
									# out once tt arrives, to match the appointment test above
									if (($measure->{'timestamp'} < $bt || $measure->{'timestamp'} >= $temp_timestamp) && $s_display eq $mk) {

										unless ($appt_uuids{$measure->{'uuid'}}) {
											my $new_measure = {
												app => $a->{'app'},
												timestamp => $measure->{'timestamp'} || $measure->{'ts'},
												type => 'measure',
												uuid => $measure->{'uuid'},
												measures => [ $measure ],
												# The decoder sets this when it decodes the synthetic's batch; the
												# row is handed out as part of the returner, so keep the field.
												measure_dejsonified => 1,
											};
											push @{$appts}, $new_measure;
											$appt_uuids{$new_measure->{'uuid'}} = 1;
										#	@{$a->{'measures'}} = grep { $_->{'uuid'} ne $measure->{'uuid'} } @{$a->{'measures'}};
											next;
										}
										$measure = undef;
									}
									else {
										if (($measure->{$mk} || $measure->{$mk} == 0) && $measure->{$s_display}  eq $measure->{$mk}) {

											$bucket->{$mk . '_occurences'} += 1;
											if ($settings->{'s_calc'} eq 'average' ) {
												$bucket->{'t_' . $mk} += $measure->{$mk};
												my $sprinter = "%.2f";
												if ($measure->{$mk} < 1 && $measure->{$mk} > -1) {
													$sprinter = "%.4f";
												}

												# a zero measure is an average like any other: the divisor
												# is how many it has seen, never the measure itself
												$bucket->{$mk} = sprintf($sprinter, $bucket->{'t_' . $mk} / $bucket->{$mk . '_occurences'});
												$bucket->{$mk} = 0 unless defined $bucket->{$mk};
											}
											elsif ($settings->{'s_calc'} eq 'high') {
												$bucket->{$mk} = $measure->{$mk} unless $bucket->{$mk};

												if ($measure->{$mk} > $bucket->{$mk}) {
													$bucket->{$mk} = $measure->{$mk};
												}
											}
											elsif ($settings->{'s_calc'} eq 'low') {
												$bucket->{$mk} = $measure->{$mk} unless $bucket->{$mk};
												if ($measure->{$mk} < $bucket->{$mk}) {
													$bucket->{$mk} = $measure->{$mk};
												}
											}
											else {
												$bucket->{$mk} += $measure->{$mk};# if $measure->{$mk} != undef;

											}
											$returner->{'total'}->{$scope}->{$mk} += 1;
										}
									}
								}
							}
						}
						elsif ($bmt > 0) {

							if ($s_display eq 'quantity') {
								if ($a->{'unit'} ne $settings->{'unit'}) {
									my $neg = 0;
									if ($a->{'quantity'} < 0) { $neg = 1; }
									$a->{'quantity'} = abs $a->{'quantity'};
									my ($formula,$evaluation,$uom,$format) = &formula_calculator($a->{'quantity'} . $a->{'unit'} . ' to ' . $settings->{'unit'});
									$a->{'quantity'} = $evaluation unless $evaluation == 0;
									$a->{'quantity'} = (abs $a->{'quantity'}) * -1 if $neg == 1;
									$a->{'unit'} = $settings->{'unit'} unless $evaluation == 0;
								}
							}

							my $amount = ($s_display eq 'duration') ? $overlap : $a->{$s_display};

							if ($settings->{'s_calc'} eq 'average' ) {
								$bucket->{'t_' . $s_display} += $amount;
								$bucket->{'c_' . $s_display} += 1;
								my $sprinter = "%.2f";
								if ($amount < 1 && $amount > -1) {
									$sprinter = "%.4f";
								}
								$bucket->{$s_display} = sprintf($sprinter, $bucket->{'t_' . $s_display} / $bucket->{'c_' . $s_display});
								if ($bucket->{$s_display} == 0) {
									$bucket->{$s_display} = 0;
								}
							}
							elsif ($settings->{'s_calc'} eq 'high') {
								$bucket->{$s_display} = 0 unless $bucket->{$s_display};
								if ($amount > $bucket->{$s_display}) {
									$bucket->{$s_display} = $amount;
								}
							}
							elsif ($settings->{'s_calc'} eq 'low') {
								$bucket->{$s_display} = $amount unless $bucket->{$s_display};
								if ($amount < $bucket->{$s_display}) {
									$bucket->{$s_display} = $amount;
								}
							}
							else {
								$bucket->{$s_display} += $amount unless $s_display eq 'occurences';
							}
						}
						$bucket->{'timestamp'} = $a->{'timestamp'} if $starts_here;
						$bucket->{'occurences'} += 1 if $starts_here;# unless $s_display eq 'occurences';
						$a->{'occurences'} = 1;

						# formatted_duration is a function of the bucket's final value;
						# writing it here reformatted every running total (a distinct value
						# every row), so it is set once per bucket after the walk.
				#		$bucket->{'total'} += abs $a->{'total'} if $a->{'total'};
				#		$bucket->{'amount'} += abs $a->{'amount'} if $a->{'amount'};
						# the "Nnext" windows reach past this period from the request on,
						# so they hold what it and "next" hold again, and the per period
						# totals and average leave them out
						if ($ts !~ /^[0-9]+next/) {
							my $contribution = ($s_display eq 'duration') ? $overlap : abs $a->{$s_display};
							$returner->{'total'}->{$scope}->{$s_display} += $contribution;
							$returner->{'count'}->{$scope}->{$s_display} += 1;
							$returner->{'average'}->{$scope}->{$s_display} = sprintf("%.2f", $returner->{'total'}->{$scope}->{$s_display} / $returner->{'count'}->{$scope}->{$s_display});
						}
						# The budget is a reading of the bucket, not of one row. The
						# bucket's value grows as rows are added, so asking the
						# calculator on every row recomputed the same window (and
						# re-read the clock zone) thousands of times. Remember the
						# running value and take one reading per bucket after the walk.
						if ($settings->{'budget'} && $bucket->{$s_display} != 0 && ($settings->{'s_calc'} eq 'sum' || $is_measure)) {
							my $bkey = $ts . "\x1f" . $scope;
							my $acc = ($budget_accumulator{$bkey} ||= {
								ts => $ts, scope => $scope, bucket => $bucket,
								count => 0, sum => 0, last_value => 0,
							});
							$acc->{'count'}++;
							$acc->{'sum'} += $bucket->{$s_display};
							$acc->{'last_value'} = $bucket->{$s_display};
						}

						if ($s_display eq 'occurences') {
							$occ_scope_seen{$scope} = 1;
						}
						# The graph reads only the display on screen, so its axis needs only
						# that reading's lowest and highest. Walking every display option
						# here cost one hash pass per option for every row in every window
						# (nineteen options on the weather station).
						my $name = $s_display;
						my $value = $bucket->{$name};
						if ($value > $returner->{'highest'}->{$scope}->{$name}) {
							$returner->{'highest'}->{$scope}->{$name} = $value;
						}
						elsif ($returner->{'highest'}->{$scope}->{$name} == undef) {
							$returner->{'highest'}->{$scope}->{$name} = $value;
						}
						if ($value < $returner->{'lowest'}->{$scope}->{$name}) {
							$returner->{'lowest'}->{$scope}->{$name} = $value;
						}
						elsif ($returner->{'lowest'}->{$scope}->{$name} == undef) {
							$returner->{'lowest'}->{$scope}->{$name} = $value;
						}
						$bucket->{'start_timestamp'} = $bt;
						$bucket->{'end_timestamp'} = $temp_timestamp;
					}
				}
			}
			elsif ($settings->{'s_visual'} eq 'allocation') {
				my @localtime = localtime($a->{'timestamp'} / 1000);
				if ($a->{'measures'}) {
					foreach my $measure ( @{$a->{'measures'}} ) {
						foreach my $mk ( keys %{$measure} ) {
							unless ($measure->{$s_display} || $measure->{$s_display} == 0) {
								next;
							}

							if (!$measure->{'uuid'}) {
								$measure->{'uuid'} = &subs::random_string_creator(15);
							}
							if ($measure->{'ts'} && $measure->{'ts'} ne '') {
								$measure->{'timestamp'} = $measure->{'ts'};
								delete $measure->{'ts'};
							}

							if ($s_display eq $mk) {
								unless ($appt_uuids{$measure->{'uuid'}}) {
									my $new_measure = {
										app => $a->{'app'},
										timestamp => $measure->{'timestamp'} || $measure->{'ts'},
										type => 'measure',
										uuid => $measure->{'uuid'} || &subs::random_string_creator(8),
										$mk => $measure->{$s_display},
										measures => encode_json [ $measure ],
									};
									push @{$appts}, $new_measure;
									$appt_uuids{$new_measure->{'uuid'}} = 1;
									undef $a;
								}
								$measure = undef;
							}
						}
					}
				}
				next unless $a->{'uuid'};
				# a split duration has already been added to every component the
				# session touched, so the start bucket takes only its occurrence
				my $split_duration = ($s_display eq 'duration' && ($settings->{'s_calc'} || 'sum') eq 'sum');
				&allocation_duration_add($returner, $a, $s_display, \@display_options) if $split_duration;
				for (my $n = 0; $n <= scalar @time_lengths; $n++) {
					if (($a->{$s_display} || $a->{$s_display} == 0) || ( $bmt > 0 )) {
						my $scope = $time_lengths[$n];
						my $ts = $localtime[$n];
						if ($scope eq 'month') { $ts += 1; }
						if ($scope eq 'year') { $ts += 1900; }
						my $bucket = $returner->{$ts}->{$scope} ||= {};
					#	if ($scope eq 'wday') { $ts += 1; }
						$bucket->{'occurences'} += 1;
						if ($settings->{'s_calc'} eq 'average' ) {
							$bucket->{'t_' . $s_display} += $a->{$s_display};
							$bucket->{$s_display} = sprintf("%.2f", $bucket->{'t_' . $s_display} / $bucket->{'occurences'});
							if ($bucket->{$s_display} == 0) {
								$bucket->{$s_display} = 0;
							}
						}
						elsif ($settings->{'s_calc'} eq 'high') {
							$bucket->{$s_display} = $a->{$s_display} unless $bucket->{$s_display};
							if ($a->{$s_display} > $bucket->{$s_display}) {
								$bucket->{$s_display} = $a->{$s_display};
							}
						}
						elsif ($settings->{'s_calc'} eq 'low') {
							$bucket->{$s_display} = $a->{$s_display} unless $bucket->{$s_display};
							if ($a->{$s_display} < $bucket->{$s_display}) {
								$bucket->{$s_display} = $a->{$s_display};
							}
						}
						else {
							$bucket->{$s_display} += $a->{$s_display} unless $split_duration;

						}
						$bucket->{'formatted_duration'} = $duration_sayer->((abs $bucket->{'duration'}) / 1000);
						$bucket->{'total'} += $a->{'total'};
						unless ($bmt > 0) {
							#$bucket->{$s_display} += $a->{$s_display};
						}

						foreach my $d ( @display_options ) {
							my $name = $d->{'name'};
							my $value = $bucket->{$name};
							if ($value > $returner->{'highest'}->{$scope}->{$name}) {
								$returner->{'highest'}->{$scope}->{$name} = $value;
							}
							elsif ($returner->{'highest'}->{$scope}->{$name} == undef) {
								$returner->{'highest'}->{$scope}->{$name} = $value;
							}
							if ($value < $returner->{'lowest'}->{$scope}->{$name}) {
								$returner->{'lowest'}->{$scope}->{$name} = $value;
							}
							elsif ($returner->{'lowest'}->{$scope}->{$name} == undef) {
								$returner->{'lowest'}->{$scope}->{$name} = $value;
							}
						}
					}
				}
			}
			if (abs $a->{'duration'} > abs $returner->{'longest'}->{'duration'}) {
				$returner->{'longest'} = $a;
			}
			if (abs $a->{'duration'} < abs $returner->{'shortest'}->{'duration'}) {
				$returner->{'shortest'} = $a;
			}
			my $between = $a->{'timestamp'} - $returner->{'last_seen'}->{'timestamp'};
			if ($between > $returner->{'longest_between'}->{'duration'}) {
				$returner->{'longest_between'} = clone $a;
				$returner->{'longest_between'}->{'duration'} = $between;
			}
			if ($between < $returner->{'shortest_between'}->{'duration'} || $returner->{'shortest_between'}->{'duration'} == undef) {
				$returner->{'shortest_between'} = clone $a;
				$returner->{'shortest_between'}->{'duration'} = $between;
			}
			push @{$returner->{'betweens'}}, $between;
			$returner->{'last_seen'} = $a;

			if ($a->{'server_time'} > $returner->{'last_recorded'}->{'server_time'}) {
				$returner->{'last_recorded'} = $a;
			}
			if ($a->{'server_time'} < $returner->{'first_recorded'}->{'server_time'} || $returner->{'first_recorded'}->{'server_time'} == undef) {
				$returner->{'first_recorded'} = $a;
			}
			$returner->{'total_duration'} += abs $a->{'duration'};
			$returner->{'total_occurences'} += 1;

		}
		# The bucket's formatted_duration and an occurrence display's average are
		# functions of the value each bucket/scope ended on, so they are read once
		# here rather than re-formatted for every row that moved a running total.
		foreach my $ts (@time_scopes) {
			my $row = $returner->{$ts} or next;
			foreach my $scope (@time_lengths) {
				my $b = $row->{$scope};
				next unless $b && ref $b eq 'HASH';
				$b->{'formatted_duration'} = $duration_sayer->((abs $b->{'duration'}) / 1000);
			}
		}
		if ($s_display eq 'occurences') {
			my $n_tiled = scalar grep { $_ !~ /^[0-9]+next/ } @time_scopes;
			foreach my $scope (keys %occ_scope_seen) {
				$returner->{'average'}->{$scope}->{$s_display} = sprintf("%.2f", ($returner->{'total'}->{$scope}->{$s_display} || 0) / $n_tiled);
			}
		}
		$returner->{'average_duration'} = eval { $returner->{'total_duration'} / $returner->{'total_occurences'} } || undef;

		foreach my $betweens ( @{$returner->{'betweens'}} ) {
			$returner->{'between_total'} += $betweens;
		}
		$returner->{'between_average'} = eval { $returner->{'between_total'} / $returner->{'total_occurences'} } || undef;
		# One budget reading per bucket, taken at the value it ended on (or the
		# last value it held that was not zero) and scaled by the rows it added.
		# This is what the per-row calls left behind, without repeating the window
		# and clock-zone work for every occurrence.
		foreach my $bkey (sort keys %budget_accumulator) {
			my $acc = $budget_accumulator{$bkey};
			my ($b_ts, $b_scope, $b_bucket) = ($acc->{'ts'}, $acc->{'scope'}, $acc->{'bucket'});
			my $b_last = $acc->{'last_value'};
			next unless $b_last;
			unless ($returner->{'autocalc'}) {
				$returner->{'autocalc'} = &subs::cache_get({ app => $returner->{'app'}, context => 'autocalc', subcontext => $s_display });
			}
			my $budget = &budget_calculator({
				app => $returner->{'app'},
				budget => $settings->{'budget'},
				circumstance => $s_display,
				value => $b_last,
				scope => $b_scope,
				ts => $b_ts,
				appts => $appts,
				settings => $settings
			});
			if ($b_ts eq 'this' &&
				&subs::timespan_widener($budget->{'scope_name'}) eq &subs::timespan_widener($b_scope) && $budget->{'is_scope'} eq 'yes' &&
					$s_display eq $budget->{'circumstance'}) {
				$returner->{'cachable'} = $budget if $budget->{'colour'};
			}
			$b_bucket->{'budget'} = $budget;
			$returner->{'budgets'} = $budget->{'budgets'};
			my $status = ($returner->{'budget_status'}->{$b_scope}->{$s_display} ||= {});
			$status->{'expected'} += ($budget->{'expected'} || 0) * $acc->{'count'};
			if ($budget->{'actual'} && $b_last) {
				# the denominator is fixed within a bucket, so the running readings
				# sum to the summed reading over that same denominator
				$status->{'actual'} += $acc->{'sum'} * $budget->{'actual'} / $b_last;
			}
		}
		foreach my $b_scope (keys %{$returner->{'budget_status'} || {}}) {
			foreach my $b_display (keys %{$returner->{'budget_status'}->{$b_scope}}) {
				$returner->{'budget_status'}->{$b_scope}->{$b_display} = &budget_status_maker($returner->{'budget_status'}->{$b_scope}->{$b_display});
			}
		}
		# The high/low bucket is the winning reading itself. The decoder returns a
		# text reading as a string, while a value that has been through numeric
		# comparisons can end up flagged as a number; put the text form back so
		# the JSON the client receives is the same either way.
		if ($measure_text && %measure_fast_bucket && ($settings->{'s_calc'} eq 'high' || $settings->{'s_calc'} eq 'low')) {
			my %seen_scope;
			foreach my $bkey (keys %measure_fast_bucket) {
				my ($b_ts, $b_scope) = split /\x1f/, $bkey, 2;
				my $bucket = $returner->{$b_ts}->{$b_scope} or next;
				$bucket->{$s_display} = "$bucket->{$s_display}" if defined $bucket->{$s_display};
				next if $seen_scope{$b_scope}++;
				foreach my $edge (qw/highest lowest/) {
					$returner->{$edge}->{$b_scope}->{$s_display} = "$returner->{$edge}->{$b_scope}->{$s_display}"
						if defined $returner->{$edge}->{$b_scope}->{$s_display};
				}
			}
		}
		# The returner points at a handful of appointment hashes. A fast-path row
		# keeps its measures as the raw batch until here; decode those few - and
		# apply the same ts -> timestamp move the decoded walk makes - so the
		# metadata the client receives is identical to the slow path.
		if (%measure_fast) {
			my $materialize = sub {
				my ($row) = @_;
				return unless ref $row eq 'HASH';
				return if ref $row->{'measures'} eq 'ARRAY';
				return unless defined $row->{'measures'} && length $row->{'measures'};
				my $decoded = $measure_readings->($row->{'measures'}, $s_display);
				my $mutate = !defined $row->{'uuid'} ? 1 : ($measure_mutate{$row->{'uuid'}} // 1);
				foreach my $measure (@{$decoded}) {
					next unless ref $measure eq 'HASH' && defined $measure->{$s_display};
					if ($mutate && $measure->{'ts'} && $measure->{'ts'} ne '') {
						$measure->{'timestamp'} = $measure->{'ts'};
						delete $measure->{'ts'};
					}
				}
				$row->{'measures'} = $decoded;
			};
			$materialize->($returner->{$_}) for qw(longest shortest first_seen last_seen first_recorded last_recorded longest_between shortest_between);
		}

	}
	# The share wheel is one scope's own parts rather than the page of periods
	# beside it: this week splits into its days, this day into its hours. The
	# readings come from the appointments already gathered above, so six shares
	# cost one shared walk over that list, never a query of their own and never
	# a separate walk per scope.
	my @wheel_windows;
	foreach my $scope ( qw/minute hour day week month year/ ) {
		my ($bt, $tt) = &father_time({
			scope => $scope,
			ts => 'this',
			lock => $settings->{'s_lock'},
			timestamp => $view_now
		});
		push @wheel_windows, [ $scope, $bt, $tt ];
	}
	$returner->{'allocation'} = &inventory_allocation($appts, $s_display, undef, undef, undef, \%measure_fast, \@wheel_windows);
	# A row stays only if it holds something for what is on screen. A period that
	# reaches past now can catch a stray future-dated appointment and come back as
	# a bucket that carries no value for the chosen display - a note dated years
	# ahead lands in the year rows that reach it - and that empty row should not
	# take up space in the table or the graph.
	foreach my $ts ( @time_scopes ) {
		my $row = $returner->{$ts};
		my $holds = 0;
		if ($row) {
			foreach my $scope ( @time_lengths ) {
				next unless $row->{$scope} && ref $row->{$scope} eq 'HASH';
				if (defined $row->{$scope}->{$s_display}) { $holds = 1; last; }
			}
		}
		@revised_time_scopes = grep { $_ ne $ts } @revised_time_scopes unless $holds;
	}
	my @sb;
	foreach my $s ( @display_options ) {
		push @sb, $s->{'name'} unless grep { $_ eq $s->{'name'} } keys %{$gb::budget_modes};
	}
	my $jsb = encode_json \@sb;

	@time_scopes = @revised_time_scopes;
	push @time_scopes, qw/average total/;
	if ($returner->{'budgets'}->{$s_display}) {
		&subs::cache_set({ app => $returner->{'app'}, context => 'budget', subcontext => $returner->{'cachable'}->{'circumstance'} },$returner->{'cachable'});
	}
	&Websocket::send('tab', $returner->{'sendable'});
	&subs::appt_header_printer({ app => $returner->{'app'} });
	undef $returner->{'sendable'};
	undef $returner->{'cachable'};
	$returner->{'evaluation'} = &subs::cache_get({ app => $app, context => 'evaluation' });

	$returner->{'content'} = $c->render_to_string(
		template => 'apps/inventory',
		app => $app,
		returner => $returner,
		appts => $appts,
		settings => $settings,
		time_scopes => \@time_scopes,
		time_lengths => \@time_lengths,
		movements => $movements,
		display_options => \@display_options,
		measure_calc_json => $measure_calc_json,
		evaluation => $returner->{'evaluation'}
	);
	return $returner;
}

# One scope's parts as shares of the whole scope: a week is seven days, a day
# is its hours, a month its days, a year its months, an hour its minutes. The
# reading is the raw amount each part holds - a session split where it was
# spent - rather than the grid's averaged statistic, which has no share to
# give. Percentages are whole numbers handed out by largest remainder, so the
# wheel's labels always add up to 100 instead of to 99 or 101.
#
# The share wheel asks for the six nested "this" scopes at once. Rather than
# walk every appointment once per scope, a single shared pass feeds all the
# requested wheels: a row's timestamp is read, its measures decoded, and its
# type tested once, then each window only does its own bisection and add. The
# per-scope order of those adds is unchanged, so the totals are identical.
# Pass $window_list (a list of [scope, start, end]) for the wheel and the
# answer is a hash keyed by scope; the original single-window call returns its
# one allocation exactly as before.
sub inventory_allocation($appts, $display, $scope, $start, $end, $fast_series = undef, $window_list = undef) {
	my $multi = defined $window_list;
	my @specs = $multi ? map { [ @{$_} ] } @{$window_list} : ( [ $scope, $start, $end ] );

	my $empty_for = sub {
		my ($sc, $st, $en) = @_;
		return {
			scope => $sc,
			start => $st,
			end => $en,
			total => 0,
			empty => 1,
			slices => []
		};
	};

	# Build each scope's ordered parts once. undef means that scope answers the
	# empty wheel: an unknown unit, or a window with no width.
	my @state;
	foreach my $spec ( @specs ) {
		my ($sc, $st, $en) = @{$spec};
		if (!$appts || !$sc || !defined $st || !defined $en || $en <= $st) {
			push @state, undef;
			next;
		}
		# Where one part ends and the next begins. Minutes, hours and seconds step
		# at the clock's own pace; days and months step at local midnight, so a
		# daylight saving change never makes a day 23.4 hours long.
		my @edges = ($st);
		if ($sc eq 'minute' || $sc eq 'hour' || $sc eq 'day') {
			my $step = $sc eq 'minute' ? 1000 : $sc eq 'hour' ? 60000 : 3600000;
			my $t = $st;
			while (scalar @edges < 400) {
				$t += $step;
				last if $t >= $en;
				push @edges, $t;
			}
			push @edges, $en;
		}
		elsif ($sc eq 'week' || $sc eq 'month') {
			my $t = $st;
			while (scalar @edges < 400) {
				my @lt = localtime(int($t / 1000));
				# step through noon, which no daylight saving change can push onto
				# another calendar day, then take that day's midnight
				my $noon = timelocal(12, 0, 0, $lt[3], $lt[4], $lt[5]);
				my @nx = localtime($noon + 86400);
				my $next = timelocal(0, 0, 0, $nx[3], $nx[4], $nx[5]) * 1000;
				$next = $t + 86400000 if $next <= $t;
				last if $next >= $en;
				push @edges, $next;
				$t = $next;
			}
			push @edges, $en;
		}
		elsif ($sc eq 'year') {
			my @lt = localtime(int($st / 1000));
			my ($year, $month) = ($lt[5] + 1900, $lt[4]);
			while (scalar @edges < 400) {
				$month++;
				if ($month > 11) { $month = 0; $year++; }
				my $next = timelocal(0, 0, 0, 1, $month, $year) * 1000;
				last if $next >= $en;
				push @edges, $next;
			}
			push @edges, $en;
		}
		else {
			push @state, undef;
			next;
		}
		if (scalar @edges < 2) { push @state, undef; next; }

		my $label_for = sub {
			my $t = shift;
			my @lt = localtime(int($t / 1000));
			return sprintf('%02ds', $lt[0]) if $sc eq 'minute';
			return sprintf('%02d:%02d', $lt[2], $lt[1]) if $sc eq 'hour' || $sc eq 'day';
			return sprintf('%d/%d', $lt[4] + 1, $lt[3]) if $sc eq 'week' || $sc eq 'month';
			# the month's own name where gb carries one, its number where it does not
			my $name = eval { $gb::months->[$lt[4]]->{'name'} };
			return (defined $name && length $name) ? $name : sprintf('%02d', $lt[4] + 1);
		};

		my $value = [ (0) x (scalar(@edges) - 1) ];
		my $buckets = scalar @{$value};
		# The edges are ordered, so a moment finds its part by bisection instead of
		# scanning every bucket: the largest edge at or before the moment is the part
		# that moment opens.
		my $bucket_at = sub {
			my $t = shift;
			my ($lo, $hi) = (0, $#edges);
			while ($lo < $hi) {
				my $mid = int(($lo + $hi + 1) / 2);
				if ($edges[$mid] <= $t) { $lo = $mid } else { $hi = $mid - 1 }
			}
			return $lo;
		};
		# A span is split by how much of it falls in each part, so a session that
		# crosses midnight gives each day the time it actually spent there.
		my $add_span = sub {
			my ($from, $to, $amount) = @_;
			my $span = $to - $from;
			return unless $amount > 0 && $span > 0;
			my $i = $bucket_at->($from);
			while ($i < $buckets && $edges[$i] < $to) {
				my $b_from = $edges[$i];
				my $b_to = $edges[$i + 1];
				my $over = ($to < $b_to ? $to : $b_to) - ($from > $b_from ? $from : $b_from);
				$value->[$i] += $amount * ($over / $span) if $over > 0;
				$i++;
			}
		};
		# A reading that is a moment, not a span, belongs to the part it opens.
		my $add_instant = sub {
			my ($at, $amount) = @_;
			return unless $amount > 0 && $at >= $st && $at < $en;
			my $i = $bucket_at->($at);
			$value->[$i] += $amount if $i < $buckets && $at < $edges[$i + 1];
		};

		push @state, {
			scope => $sc,
			start => $st,
			end => $en,
			edges => \@edges,
			value => $value,
			buckets => $buckets,
			label_for => $label_for,
			add_span => $add_span,
			add_instant => $add_instant,
		};
	}

	my $is_duration = ($display eq 'duration');
	my $is_occurences = ($display eq 'occurences');

	# One pass over the appointments, feeding every requested wheel at once.
	foreach my $a ( @{ $appts || [] } ) {
		# a measure promoted to its own row is the same reading its parent still
		# carries; counting both would double its share
		next if ($a->{'type'} || '') eq 'measure';
		my $at = ($a->{'timestamp'} || 0) + 0;
		next unless $at;

		# A measure's readings live on the appointment, each stamped with its own
		# moment rather than the appointment's. A row taking the extracted-series
		# fast path carries that projected list out of band, so its raw batch is
		# never decoded just for the wheel. Resolved and decoded once here and
		# shared by every wheel, where the per-scope walk decoded it once each.
		my $measures;
		unless ($is_occurences) {
			$measures = ($fast_series && $fast_series->{"$a"}) ? $fast_series->{"$a"} : $a->{'measures'};
			if ($measures) {
				$measures = eval { decode_json $measures } unless ref $measures;
				$measures = undef unless ref $measures eq 'ARRAY';
			}
			else {
				$measures = undef;
			}
		}

		foreach my $st ( @state ) {
			next unless $st;
			my ($w_start, $w_end) = ($st->{'start'}, $st->{'end'});
			my $add_span = $st->{'add_span'};
			my $add_instant = $st->{'add_instant'};

			my $skip_measures = 0;
			if ($is_duration) {
				my $to = $at + abs($a->{'duration'} || 0);
				my $from = $at;
				if ($to <= $w_start || $from >= $w_end) {
					# The per-scope walk left the whole row here, so its measures
					# are not read for this window either.
					$skip_measures = 1;
				}
				else {
					$from = $w_start if $from < $w_start;
					$to = $w_end if $to > $w_end;
					$add_span->($from, $to, $to - $from);
				}
			}
			elsif ($is_occurences) {
				$add_instant->($at, 1);
			}
			else {
				my $amount = $a->{$display};
				$add_instant->($at, abs($amount)) if defined $amount && $amount =~ /^-?[0-9.]+$/ && $amount;
			}

			next if $skip_measures || !$measures;
			foreach my $m ( @{$measures} ) {
				next unless ref $m eq 'HASH';
				my $amount = $m->{$display};
				next unless defined $amount && $amount =~ /^-?[0-9.]+$/ && $amount;
				my $when = ($m->{'timestamp'} || $m->{'ts'} || $at) + 0;
				if ($is_duration) {
					my $to = $when + abs($amount);
					my $from = $when;
					next if $to <= $w_start || $from >= $w_end;
					$from = $w_start if $from < $w_start;
					$to = $w_end if $to > $w_end;
					$add_span->($from, $to, $to - $from);
				}
				else {
					$add_instant->($when, abs($amount));
				}
			}
		}
	}

	my %out;
	foreach my $i ( 0 .. $#specs ) {
		my ($sc, $st, $en) = @{$specs[$i]};
		my $s = $state[$i];
		if (!$s) {
			$out{$sc} = $empty_for->($sc, $st, $en);
			next;
		}
		my $total = 0;
		$total += $_ for @{$s->{'value'}};
		if (!($total > 0)) {
			$out{$sc} = $empty_for->($sc, $st, $en);
			next;
		}

		my $edges = $s->{'edges'};
		my $value = $s->{'value'};
		my @rows;
		for my $j ( 0 .. $#{$value} ) {
			next unless $value->[$j] > 0;
			my $exact = 100 * $value->[$j] / $total;
			my $percent = int($exact);
			push @rows, {
				start => $edges->[$j],
				end => $edges->[$j + 1],
				label => $s->{'label_for'}->($edges->[$j]),
				value => $value->[$j],
				percent => $percent,
				remainder => $exact - $percent,
				order => $j
			};
		}
		# The parts are rounded down and the leftover points go to the largest
		# fractions, so the wheel's labels add up to exactly 100.
		my $leftover = 100;
		$leftover -= $_->{'percent'} for @rows;
		foreach my $row ( sort { $b->{'remainder'} <=> $a->{'remainder'} || $a->{'order'} <=> $b->{'order'} } @rows ) {
			last if $leftover <= 0;
			$row->{'percent'}++;
			$leftover--;
		}
		if ($leftover > 0) {
			my ($biggest) = sort { $b->{'value'} <=> $a->{'value'} } @rows;
			$biggest->{'percent'} += $leftover if $biggest;
		}
		delete $_->{'remainder'} for @rows;
		delete $_->{'order'} for @rows;

		$out{$sc} = {
			scope => $sc,
			start => $st,
			end => $en,
			total => $total,
			empty => 0,
			slices => \@rows
		};
	}

	return $multi ? \%out : $out{$specs[0]->[0]};
}

# The inventory panel's measure fast path. One pass of json_each/json_extract
# pulls the displayed reading out of every appointment's measures batch; the
# caller aggregates those (timestamp, value) pairs in its existing window loop.
# Falls back to the JSON::PP decoder for the whole request when JSON1 is not
# available or the data has a shape this pass cannot reproduce exactly. The
# result is cached per worker under app + display, keyed by a cheap data
# version (row count and newest write stamps) so a write invalidates it.
sub inventory_measure_series($app, $display) {
	$inventory_measure_series_stats{'calls'}++;
	return undef unless $inventory_json1_ok;
	# A measure named like a reading's own bookkeeping key would collide with
	# the projection this builds, so that shape stays with the decoder.
	return undef if !defined $display || $display =~ /^(?:ts|uuid|timestamp)$/;

	my $key = $app . "\x1f" . $display;

	# The version is the cheapest thing that changes on a write: the row count,
	# the newest server_time (the writer stamps it on every insert and update),
	# the newest appointment timestamp, and the total size of the batches.
	my $version;
	{
		my $res = eval {
			&subs::db_query(
				'select count(*) as n, coalesce(max(server_time), \'\') as newest, '
				. 'coalesce(max(timestamp), \'\') as latest, '
				. 'coalesce(sum(length(coalesce(measures, \'\'))), 0) as mlen '
				. 'from appointments where app = ? or model = ?',
				$app, $app);
		};
		return undef if $@ || !$res;
		my $rows = eval { $res->hashes } || [];
		my $row = $rows->[0];
		return undef unless $row && defined $row->{'n'};
		$version = join('|', $row->{'n'}, $row->{'newest'}, $row->{'latest'}, $row->{'mlen'});
	}

	my $cached = $inventory_measure_series_cache{$key};
	if ($cached && $cached->{'version'} eq $version) {
		$inventory_measure_series_stats{'hits'}++;
		return { series => $cached->{'series'}, type => $cached->{'type'} };
	}

	$inventory_measure_series_stats{'misses'}++;
	my $started = Time::HiRes::time();

	# Every non-empty batch must be a JSON array, or the decoder's per-row
	# treatment (which turns a broken batch into no readings) is what runs.
	{
		my $res = eval {
			&subs::db_query(
				'select count(*) as bad from appointments '
				. 'where (app = ? or model = ?) and measures is not null and length(measures) > 0 '
				. 'and (case when json_valid(measures) then (json_type(measures) <> \'array\') else 1 end)',
				$app, $app);
		};
		if ($@) {
			$inventory_json1_ok = 0 if $@ =~ /no such function|json_/i;
			return undef;
		}
		return undef if !$res;
		my $rows = eval { $res->hashes } || [];
		return undef if !$rows->[0] || !defined $rows->[0]->{'bad'};
		return undef if $rows->[0]->{'bad'} > 0;
	}

	# Every array element must be an object. A scalar element is skipped by the
	# decoder, but reproducing that here would mean re-parsing its unquoted text;
	# fall back instead. j.type is the element's JSON type, so no reparse happens.
	{
		my $res = eval {
			&subs::db_query(
				'select count(*) as bad from appointments a, json_each(a.measures) j '
				. 'where (a.app = ? or a.model = ?) and a.measures is not null and length(a.measures) > 0 '
				. 'and j.type <> \'object\'',
				$app, $app);
		};
		return undef if $@ || !$res;
		my $rows = eval { $res->hashes } || [];
		return undef if !$rows->[0] || !defined $rows->[0]->{'bad'};
		return undef if $rows->[0]->{'bad'} > 0;
	}

	# One pass: the object elements are materialized, then each one's own keys
	# are read in a scalar subquery for the nested-value and equal-value guards.
	# A correlated json_each in the select list of the outer query (rather than
	# over a materialized CTE) is mis-planned by SQLite under the OR predicate.
	$inventory_measure_series_stats{'validate_seconds'} += Time::HiRes::time() - $started;
	$started = Time::HiRes::time();
	my $path = '$.' . encode_json($display);
	my $res = eval {
		&subs::db_query(
			'with elements as materialized ('
			. '  select a.uuid as appt_uuid, j.key as ridx, j.value as raw '
			. '  from appointments a, json_each(a.measures) j '
			. '  where (a.app = ? or a.model = ?) and a.measures is not null and length(a.measures) > 0 '
			. '    and j.type = \'object\') '
			. 'select e.appt_uuid, e.ridx, json_type(e.raw, ?) as vtype, '
			. '  json_extract(e.raw, ?) as val, json_extract(e.raw, \'$.ts\') as ts, '
			. '  json_extract(e.raw, \'$.uuid\') as ruuid, e.raw as raw, '
			. '  (select max(case when v.type in (\'object\',\'array\') then 1 else 0 end) '
			. '     from json_each(e.raw) v) as nested, '
			. '  (select max(case when (json_type(e.raw, ?) in (\'integer\',\'real\',\'text\') '
			. '                        and v.key not in (\'uuid\',\'ts\') and v.key <> ? '
			. '                        and v.type in (\'integer\',\'real\',\'text\') '
			. '                        and cast(v.value as text) = cast(json_extract(e.raw, ?) as text)) '
			. '                   then 1 else 0 end) '
			. '     from json_each(e.raw) v) as coincident '
			. 'from elements e',
			$app, $app, $path, $path, $path, $display, $path);
	};
	if ($@) {
		$inventory_json1_ok = 0 if $@ =~ /no such function|json_/i;
		return undef;
	}
	return undef if !$res;

	my $rows = eval { $res->hashes } || [];
	my %series;
	my %row_bad;
	my $bad = 0;
	my ($saw_text, $saw_number) = (0, 0);
	foreach my $row (@{$rows}) {
		my $uuid = $row->{'appt_uuid'};
		if (!defined $uuid || !length $uuid) {
			$bad = 1;
			last;
		}
		# A nested container, an equal-valued other key, a non-scalar reading or
		# an empty-string reading is a shape whose decoder behaviour this pass
		# does not reproduce; that row alone goes back to the decoder.
		if ($row->{'nested'} || $row->{'coincident'}) {
			$row_bad{$uuid} = 1;
			next;
		}
		# Register the row even if no element carries the display: the decoder
		# would decode it and find nothing, so the fast path may skip it entirely.
		my $list = ($series{$uuid} ||= []);
		my $vtype = $row->{'vtype'};
		if (defined $vtype) {
			# A JSON-null display is a reading the decoder keeps in the batch
			# but skips; a row rebuilt from the extracted series would lose it,
			# so that row alone goes back to the decoder.
			if ($vtype eq 'null') {
				$row_bad{$uuid} = 1;
				next;
			}
			if ($vtype ne 'integer' && $vtype ne 'real' && $vtype ne 'text') {
				$row_bad{$uuid} = 1;
				next;
			}
		}
		else {
			next;
		}
		# Keep the decoder's flag: a JSON string reading stays a string in the
		# bucket and in the JSON the client receives; only numbers stay numeric.
		my $val = $row->{'val'};
		if ($vtype eq 'text') {
			$saw_text = 1;
			$val = "$val";
			# The decoder's key walk compares the display value to the (deleted)
			# ts key, and an empty reading matches it; leave those rows to it.
			$row_bad{$uuid} = 1 if $val eq '';
		}
		else {
			$saw_number = 1;
		}
		next if $row_bad{$uuid};
		# The uuid and the raw object text ride with the reading so a promoted
		# reading can be materialised as its own row without re-encoding, and
		# so a caller can align the series with a whole-batch decode.
		push @{$list}, [ $row->{'ridx'} + 0, { $display => $val, 'ts' => $row->{'ts'}, 'uuid' => $row->{'ruuid'}, 'raw' => $row->{'raw'} } ];
	}
	return undef if $bad;
	delete @series{grep { $row_bad{$_} } keys %series};
	# A display can mix text and numeric readings (the weather station has a few
	# of each). That only changes the raw winning value's scalar type, which the
	# high/low path handles by refusing mixed data; sum and average numify.
	my $type = $saw_text && $saw_number ? 'mixed' : $saw_text ? 'text' : 'number';
	foreach my $uuid (keys %series) {
		$series{$uuid} = [ map { $_->[1] } sort { $a->[0] <=> $b->[0] } @{$series{$uuid}} ];
	}

	$inventory_measure_series_stats{'extract_seconds'} += Time::HiRes::time() - $started;
	my $reading_count = 0;
	$reading_count += scalar @{$_} for values %series;
	$inventory_measure_series_stats{'readings'} += $reading_count;

	$inventory_measure_series_cache{$key} = {
		version => $version,
		series => \%series,
		type => $type,
		seq => ++$inventory_measure_series_seq,
	};
	# Bounded per worker: drop the oldest entries first.
	if (scalar keys %inventory_measure_series_cache > 8) {
		my @old = sort { $inventory_measure_series_cache{$a}->{'seq'} <=> $inventory_measure_series_cache{$b}->{'seq'} }
			keys %inventory_measure_series_cache;
		my $drop = scalar(@old) - 8;
		delete @inventory_measure_series_cache{@old[0 .. $drop - 1]} if $drop > 0;
	}
	return { series => \%series, type => $type };
}

1;
