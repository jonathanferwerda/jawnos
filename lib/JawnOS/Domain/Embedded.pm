#!/usr/bin/perl
package subs;

# Embedded: extracted from subroutines.pl (package subs). Loaded on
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

our %M;
our %Y;
our $database;
our $device;
our $log;
our %m;

sub embedded_levels_scan {
	# One entry per chip, not per neighbour copy: the deck showed three times
	# (two NICs and lo) when it was listed straight from the neighbour tables.
	# A chip can also be known only to the Bluetooth bridge (chip_ids) - a watch
	# off its WiFi - so both sightings feed the same list.
	my $previous = &embedded_levels_cached();
	my %old = map { ($_->{'chip_id'} || '') => $_ } grep { $_->{'chip_id'} } @{$previous};
	my $ble = &cache_get({ app => '__president', context => 'levels', subcontext => 'ble' });
	$ble = {} unless ref $ble eq 'HASH';
	my $now = &rightNow();
	my %seen;
	my @found;
	# A board answers /device_query on its own firmware port, not on our entry
	# port: PORT_BOARD is the firmware's 3000, so moving PORT_DOCK to PORT_AHOY
	# no longer sends every board probe to a door that does not exist.
	my $default_board_port = $ENV{'PORT_BOARD'} || 3000;
	my $device_rows = &db_select('devices')->hashes || [];
	# The bridge's own sighting is the freshest thing we have for a board off
	# its WiFi; keep it beside the neighbour rows so a phone that holds the
	# watch gets the credit (and the newest sighting wins the host merge).
	my %ble_meta;
	foreach my $row ( @{$device_rows} ) {
		foreach my $c ( @{ (eval { decode_json($row->{'chip_ids'} || '[]') } || []) } ) {
			next unless $c->{'id'};
			my $cur = $ble_meta{$c->{'id'}} || {};
			# A chip can have two sightings in the blob (a bridge record and an
			# older neighbour-derived one); keep the one with the bridge's
			# last-seen/address, not whichever the array happened to end on.
			my $take = !%{$cur}
				|| (($c->{'ble_seen'} || 0) > ($cur->{'ble_seen'} || 0))
				|| (!$cur->{'bluetooth'} && $c->{'bluetooth'});
			$ble_meta{$c->{'id'}} = { %{$cur}, %{$c} } if $take;
		}
	}

	# One reading every five minutes, kept for three hours: the same robust
	# slope the machines use, over the same window, without a row that grows
	# with the cache's warranty. Both the HTTP and the Bluetooth paths land
	# here.
	my $entry = sub {
		my ($d) = @_;
		my $chip = $d->{'chip_id'};
		my $old_row = $old{$chip} || {};
		my @history = @{ (ref $old_row->{'history'} eq 'ARRAY') ? $old_row->{'history'} : [] };
		if ($d->{'online'} && defined $d->{'battery'}) {
			push @history, { t => $now, p => $d->{'battery'} + 0, s => lc($d->{'status'} || '') };
			splice @history, 0, scalar(@history) - 36 if scalar @history > 36;
		}
		my $recent = [ grep { defined $_->{'p'} && defined $_->{'t'} && $now - $_->{'t'} <= 10800000 } @history ];
		my ($pph, $pph_lo, $pph_hi, $pph_window, $pph_points);
		my ($charge_pph, $charge_pph_lo, $charge_pph_hi, $charge_window, $charge_points);
		my $pph_flat;
		my $status_now = lc($d->{'status'} || '');
		if ($status_now eq 'discharging' || $status_now eq 'charging') {
			my @p = grep { ($_->{'s'} || '') eq $status_now } @{$recent};
			my ($slope, $span, $count, $lo, $hi, $movement) = &battery_slope(\@p);
			if (defined $slope) {
				if ($status_now eq 'discharging' && -$slope > 0) {
					$pph = -$slope;
					$pph_lo = -$hi if defined $hi && -$hi > 0;
					$pph_hi = -$lo if defined $lo && -$lo > 0;
					$pph_window = $span / 3600000; $pph_points = $count;
				}
				elsif ($status_now eq 'charging' && $slope > 0) {
					$charge_pph = $slope;
					$charge_pph_lo = $lo if defined $lo && $lo > 0;
					$charge_pph_hi = $hi if defined $hi && $hi > 0;
					$charge_window = $span / 3600000; $charge_points = $count;
				}
			}
			elsif ($status_now eq 'discharging' && $span >= 7200000 && $movement < 2) {
				# Too flat to measure over two hours: a floor, not a number.
				$pph_flat = 1;
				$pph_window = $span / 3600000;
				$pph_points = $count;
			}
		}
		else {
			# Older firmware sends no state; the sign of the slope still says
			# which way the pack is going.
			my ($slope, $span, $count, $lo, $hi) = &battery_slope($recent);
			if (defined $slope) {
				if ($slope < -0.01) {
					$pph = -$slope;
					$pph_lo = -$hi if defined $hi && -$hi > 0;
					$pph_hi = -$lo if defined $lo && -$lo > 0;
					$pph_window = $span / 3600000; $pph_points = $count;
				}
				elsif ($slope > 0.01) {
					$charge_pph = $slope;
					$charge_pph_lo = $lo if defined $lo && $lo > 0;
					$charge_pph_hi = $hi if defined $hi && $hi > 0;
					$charge_window = $span / 3600000; $charge_points = $count;
				}
			}
		}
		my $entry = {
			chip_id => $chip,
			name => $d->{'name'} || $d->{'model'} || $d->{'purpose'},
			model => $d->{'model'} || '',
			purpose => $d->{'purpose'},
			ip => $d->{'ip'} || '',
			bt => $d->{'bt'} || '',
			battery => $d->{'battery'},
			percentage => $d->{'battery'},
			battery_mv => $d->{'mv'},
			status => $d->{'status'},
			link => $d->{'link'} || '',
			history => \@history,
			pph => $pph,
			pph_lo => $pph_lo,
			pph_hi => $pph_hi,
			pph_flat => $pph_flat,
			pph_window => $pph_window,
			pph_points => $pph_points,
			charge_pph => $charge_pph,
			charge_pph_lo => $charge_pph_lo,
			charge_pph_hi => $charge_pph_hi,
			charge_window => $charge_window,
			charge_points => $charge_points,
			online => $d->{'online'} ? 1 : 0,
			seen => $d->{'seen'} || 0,
		};
		$entry->{'espnow'} = $d->{'espnow'} if ref $d->{'espnow'} eq 'HASH';
		&battery_eta_estimate($entry, $old_row);
		return $entry;
	};

	foreach my $row ( @{$device_rows} ) {
		my $address = eval { decode_json($row->{'address'} || '{}') } || {};
		foreach my $nic ( keys %{$address} ) {
			foreach my $n ( @{ $address->{$nic}->{'neigh'} || [] } ) {
				my $purpose = $n->{'purpose'} || '';
				next unless $purpose =~ /^(?:watch|teletype|microcontroller)$/;
				my $chip = $n->{'chip_id'} || '';
				next unless $chip;
				next if $seen{$chip}++;
				my $ip = $n->{'ip'} || '';
				$ip = '' unless $ip =~ /^\d+\.\d+\.\d+\.\d+$/;
				my $bt = $n->{'mac_addresses'}->{'bluetooth'} || $n->{'mac'} || '';
				my ($battery, $mv, $status, $online, $seen_at, $link, $espnow) = (undef, undef, undef, 0, 0, '', undef);
				if ($ip) {
					my $port = $n->{'PORT_DOCK'} || $default_board_port;
					my $ua = Mojo::UserAgent->new;
					my $res = eval { $ua->connect_timeout(2)->inactivity_timeout(3)->get("http://$ip:$port/device_query")->result };
					if ($res && $res->is_success) {
						my $j = eval { decode_json $res->body } || {};
						$battery = $j->{'battery'} if defined $j->{'battery'};
						$mv = $j->{'battery_mv'} if defined $j->{'battery_mv'};
						$status = lc($j->{'battery_status'} || '') if defined $j->{'battery_status'};
						if (defined $j->{'espnow'} || ref $j->{'espnow_peers'} eq 'ARRAY') {
							my @peers;
							foreach my $ep ( @{ ref $j->{'espnow_peers'} eq 'ARRAY' ? $j->{'espnow_peers'} : [] } ) {
								next unless ref $ep eq 'HASH';
								my $pc = $ep->{'chip_id'} // '';
								next unless $pc =~ /^[A-Za-z0-9_.:-]{1,64}$/;
								my $age = $ep->{'age_ms'};
								next unless defined $age && $age =~ /^\d+$/;
								my $prssi = $ep->{'rssi'};
								$prssi = undef unless defined $prssi && $prssi =~ /^-?\d+$/ && $prssi <= -1 && $prssi >= -127;
								push @peers, {
									chip_id => $pc,
									purpose => (($ep->{'purpose'} // '') =~ /^\d+$/ ? $ep->{'purpose'} + 0 : 0),
									rssi => (defined $prssi ? $prssi + 0 : undef),
									age_ms => $age + 0,
									seq => (($ep->{'seq'} // '') =~ /^\d+$/ ? $ep->{'seq'} + 0 : 0),
								};
							}
							$espnow = {
								state => (($j->{'espnow'} // '') =~ /^(?:on|off)$/ ? $j->{'espnow'} : ''),
								ready => ($j->{'espnow_ready'} ? 1 : 0),
								peers => \@peers,
							};
						}
						$online = 1; $seen_at = $now; $link = 'wifi';
					}
				}
				# The bridge's reading wins when it is newer (a board whose WiFi
				# is asleep still answers on the link it is already holding).
				my $b = $ble->{$chip} || {};
				if ($b->{'seen'} && $now - $b->{'seen'} < 900000 && $b->{'seen'} >= $seen_at) {
					$battery = $b->{'battery'} if defined $b->{'battery'};
					$mv = $b->{'battery_mv'} if defined $b->{'battery_mv'};
					$status = $b->{'status'} if defined $b->{'status'} && $b->{'status'} ne '';
					$online = 1; $seen_at = $b->{'seen'}; $link = 'bluetooth';
				}
				my $old_row = $old{$chip} || {};
				my $meta = $ble_meta{$chip} || {};
				$bt ||= $meta->{'bluetooth'} || '';
				$seen_at ||= $meta->{'ble_seen'} || 0;
				# An offline board keeps its last reading: a watch asleep on the
				# charger is still the watch, and a dash would read as "lost".
				$battery = $old_row->{'battery'} unless defined $battery;
				$mv = $old_row->{'battery_mv'} unless defined $mv;
				$status = $old_row->{'status'} unless defined $status;
				$seen_at ||= $old_row->{'seen'} || 0;
				push @found, $entry->({
					chip_id => $chip,
					name => $n->{'name'} || $n->{'model'} || $purpose,
					model => $n->{'model'} || '',
					purpose => $purpose,
					ip => $ip,
					bt => $bt,
					battery => $battery,
					mv => $mv,
					status => $status,
					online => $online,
					seen => $seen_at,
					link => $link,
					espnow => $espnow,
				});
			}
		}
		# Bridge-only sightings: the watch off its access point has no neighbour
		# row of its own, only the chip the radio named.
		foreach my $c ( @{ (eval { decode_json($row->{'chip_ids'} || '[]') } || []) } ) {
			my $chip = $c->{'id'} || '';
			next unless $chip && !$seen{$chip};
			my $purpose = $c->{'purpose'} || '';
			next unless $purpose =~ /^(?:watch|teletype|microcontroller)$/;
			my $b = $ble->{$chip} || {};
			my $b_fresh = $b->{'seen'} && $now - $b->{'seen'} < 900000;
			my $old_row = $old{$chip} || {};
			next unless $b_fresh || $b->{'seen'} || ($c->{'ble_seen'} && $now - $c->{'ble_seen'} < 900000) || $old_row->{'battery'};
			$seen{$chip} = 1;
			my $battery = $b->{'battery'};
			my $mv = $b->{'battery_mv'};
			my $status = $b->{'status'};
			$battery = $old_row->{'battery'} unless defined $battery;
			$mv = $old_row->{'battery_mv'} unless defined $mv;
			$status = $old_row->{'status'} unless defined $status;
			push @found, $entry->({
				chip_id => $chip,
				name => $c->{'name'} || $old_row->{'name'} || $purpose,
				model => $old_row->{'model'} || '',
				purpose => $purpose,
				ip => '',
				bt => $c->{'bluetooth'} || '',
				battery => $battery,
				mv => $mv,
				status => $status,
				online => $b_fresh ? 1 : 0,
				seen => $b_fresh ? $b->{'seen'} : ($b->{'seen'} || $c->{'ble_seen'} || $old_row->{'seen'} || 0),
				link => $b_fresh ? 'bluetooth' : '',
			});
		}
	}
	&cache_set({ app => '__president', context => 'levels', subcontext => 'embedded', warranty => '-1d' },
		{ at => &rightNow(), devices => \@found });
	return \@found;
}

# The System card asks for quick passes while it is on screen. Rendering the
# card sets this stamp; the levels loop sees it and shortens its interval, so a
# phone plugged in a moment ago shows its new state instead of waiting out the
# two-minute house pass. Rewritten at most every 30s so an open card does not
# write the cache on every refresh.
sub levels_fast_request {
	my $now = &rightNow();
	my $seen = &cache_get({ app => '__president', context => 'levels', subcontext => 'fast' });
	return $seen if $seen && $now - $seen < 30000;
	&cache_set({ app => '__president', context => 'levels', subcontext => 'fast', warranty => '-1d' }, $now);
	return $now;
}

# CPU and RAM for the levels card. A peer's /manager/health answers with the
# same shape, so one reading means one thing across the house.
#
# /proc/stat is the whole machine and the first choice. Android denies it to
# apps, so the fallback sums JawnOS's own processes - the same figure the
# Monitor app shows there - and the reading says so. A cumulative sample lives
# in the cache so a percentage is a real difference over a real window, and so
# every prefork worker reads the same sample instead of guessing from one tick.
sub usage_cpu_sample {
	if (open(my $fh, '<', '/proc/stat')) {
		my $line = <$fh>;
		close $fh;
		if (defined $line && $line =~ /^cpu\s+(.+)$/) {
			my @v = split ' ', $1;
			my $idle = ($v[3] // 0) + ($v[4] // 0);   # idle + iowait
			my $total = 0;
			$total += ($_ // 0) for @v;
			return ($total, $idle, undef, 'system');
		}
	}
	# Android: sum the jiffies of the processes this app can see. Only its own
	# are readable, which is still the answer to "is JawnOS the hot one?".
	my %p;
	foreach my $d (glob('/proc/[0-9]*')) {
		(my $pid = $d) =~ s{.*/}{};
		open(my $sf, '<', "$d/stat") or next;
		my $line = <$sf>;
		close $sf;
		next unless defined $line && $line =~ /\)\s+\S+\s+(.*)$/;
		my @v = split ' ', $1;   # field 3 consumed; utime is field 14, stime 15
		$p{$pid} = ($v[10] // 0) + ($v[11] // 0);
	}
	return (undef, undef, undef, '') unless %p;
	return (undef, undef, \%p, 'jawnos');
}

sub usage_mem_sample {
	my ($total, $avail);
	if (open(my $fh, '<', '/proc/meminfo')) {
		while (my $l = <$fh>) {
			$total = $1 + 0 if $l =~ /^MemTotal:\s+(\d+)/;
			$avail = $1 + 0 if $l =~ /^MemAvailable:\s+(\d+)/;
			last if defined $total && defined $avail;
		}
		close $fh;
	}
	return (undef, undef) unless $total;
	$avail = 0 unless defined $avail;
	my $pct = 100 * ($total - $avail) / $total;
	$pct = 0 if $pct < 0;
	$pct = 100 if $pct > 100;
	return ($pct, $total);
}

sub system_usage_sample {
	my $now = &rightNow();
	my ($mem, $mem_total) = &usage_mem_sample();
	my ($total, $idle, $pids, $scope) = &usage_cpu_sample();
	my $cpu;
	if ($scope ne '') {
		my $stored = &cache_get({ app => '__president', context => 'usage', subcontext => 'cpu' });
		$stored = {} unless ref $stored eq 'HASH';
		my $elapsed = $now - ($stored->{'at'} || 0);
		my $fresh = 0;
		my $boot = '';
		if ($scope eq 'system' && open(my $boot_fh, '<', '/proc/sys/kernel/random/boot_id')) {
			my $line = <$boot_fh>;
			close $boot_fh;
			$boot = $line if defined $line;
			$boot =~ s/^\s+|\s+$//g;
		}
		# A reboot restarts /proc/stat's counters and changes the boot id. A
		# stored sample from before the reboot makes the delta negative, and
		# because the cache is only written while a cpu value is defined that
		# stale row would be kept forever (every later sample stayed null).
		# Treat a rolled-back counter or a changed boot as no previous reading.
		my $reset = 0;
		if (defined $stored->{'at'} && $scope eq 'system') {
			my $old_boot = $stored->{'boot'} || '';
			$reset = 1 if length $boot && length $old_boot && $boot ne $old_boot;
			$reset = 1 if defined $stored->{'total'} && defined $total && $total < $stored->{'total'};
			$reset = 1 if defined $stored->{'idle'} && defined $idle && $idle < $stored->{'idle'};
		}
		# No usable previous reading (first call, the scope changed, or the
		# machine rebooted): take a short sample now, so the card has a number
		# on its first read.
		if ($reset || !defined $stored->{'at'} || ($stored->{'scope'} || '') ne $scope) {
			my ($t0, $i0, $p0) = ($total, $idle, $pids);
			select(undef, undef, undef, 0.25);
			my ($t1, $i1, $p1, $s1) = &usage_cpu_sample();
			if ($s1 eq $scope) {
				$stored = { at => $now, total => $t0, idle => $i0, pids => (ref $p0 eq 'HASH' ? $p0 : undef), scope => $scope, boot => $boot };
				($total, $idle, $pids) = ($t1, $i1, $p1);
				$elapsed = 250;
				$fresh = 1;
			}
		}
		elsif ($elapsed < 500 && defined $stored->{'pct'}) {
			# A burst of card reads over a few milliseconds would only measure
			# noise; answer with the sample already held.
			$cpu = $stored->{'pct'};
		}
		if (!defined $cpu && $elapsed > 0) {
			if ($scope eq 'jawnos') {
				my $old = (ref $stored->{'pids'} eq 'HASH') ? $stored->{'pids'} : {};
				my $sum = 0;
				foreach my $pid (keys %{ $pids || {} }) {
					next unless exists $old->{$pid};
					my $d = $pids->{$pid} - $old->{$pid};
					$sum += $d if $d > 0;
				}
				# 100 jiffies a second per core, as the Monitor app assumes.
				$cpu = 100 * ($sum / 100) / ($elapsed / 1000);
			}
			else {
				my $dt = $total - ($stored->{'total'} || 0);
				my $di = $idle - ($stored->{'idle'} || 0);
				$cpu = $dt > 0 ? 100 * (1 - $di / $dt) : undef;
			}
			if (defined $cpu) { $cpu = 0 if $cpu < 0; $cpu = 100 if $cpu > 100; }
		}
		if ($fresh || (defined $cpu && $elapsed >= 500)) {
			&cache_set({ app => '__president', context => 'usage', subcontext => 'cpu', warranty => '-1h' }, {
				at => $now, total => $total, idle => $idle,
				pids => (ref $pids eq 'HASH' ? $pids : undef),
				scope => $scope, boot => $boot, pct => $cpu,
			});
		}
	}
	# The core count is cheap and stable; the start menu's Levels card shows
	# it beside the percentage, and a peer gets it through the health JSON.
	my $cores = 0;
	if (open my $cpuinfo, '<', '/proc/cpuinfo') {
		while (<$cpuinfo>) { $cores++ if /^processor\s*:/; }
	}
	$cores = 1 unless $cores;
	return {
		cpu => $cpu,
		cpu_scope => $scope,
		mem => $mem,
		mem_total_kb => $mem_total,
		cores => $cores,
		at => $now,
	};
}

# A stored manager on a private LAN this machine is not attached to (a peer's
# USB tether address, a subnet it left) is not a route here. Rewrite the row to
# the best literal this machine can compute, even while the peer is down, so
# the card and the direct readers stop naming the foreign address.
sub levels_peer_manager_heal {
	my ($rm) = @_;
	return 0 unless ref $rm eq 'HASH';
	my $stored = $rm->{'manager'} || '';
	my ($host) = ($stored =~ m{^https?://([^/:]+)});
	return 0 unless defined $host && length $host;
	return 0 unless &subs::peer_host_is_literal($host)
		&& &subs::peer_address_rank($host) == 0
		&& !&subs::peer_on_our_lan($host);
	my $live = &subs::peer_live_manager($rm) || '';
	return 0 unless $live =~ m{^https?://} && $live ne $stored;
	&subs::peer_manager_remember($rm, $live);
	$rm->{'manager'} = $live;
	return 1;
}

sub house_levels_sync {
	my $opts = shift || {};
	my ($connect_timeout, $inactivity_timeout) = $opts->{'fast'} ? (2, 3) : (6, 10);
	my $me = &signatorial_designer();
	my $hostname = &subs::machine_hostname();
	my $embedded_cache = &embedded_levels_cache();
	my $devices = (($embedded_cache->{'at'} || 0) + 300000 > &rightNow())
		? $embedded_cache->{'devices'}
		: &embedded_levels_scan();
	eval { &subs::power_log_board_tick($devices) if ref $devices eq 'ARRAY' && scalar @{$devices}; };
	my $previous = &cache_get({ app => '__president', context => 'levels', subcontext => 'current' });
	my %previous_machine = map { ($_->{'signatorial'} || '') => $_ }
		grep { $_->{'signatorial'} } @{ (ref $previous eq 'HASH' ? $previous->{'machines'} : []) || [] };
	my @machines = ({
		signatorial => $me,
		hostname => $hostname,
		device => &device_setter(),
		version => &jawn_version(),
		battery => &battery_sample(),
		usage => &system_usage_sample(),
		embedded => $devices,
		local => 1,
		seen => &rightNow(),
	});
	my ($peers, $failed, $skipped) = (0, 0, 0);
	# Push this machine's own row to the peers, so a handheld that slept through
	# their poll still updates their cards. The pull above cannot reach a phone
	# between its scheduled wakes, and waiting for a poll to coincide with a wake
	# left its tile an hour old. A two-minute stamp keeps the fast (card-open)
	# passes from turning this into a stream.
	my $last_push = &cache_get({ app => '__president', context => 'levels', subcontext => 'pushed' }) || 0;
	my $push = (!$last_push || &rightNow() - $last_push >= 120000) ? 1 : 0;
	my $report = { %{ $machines[0] } };
	delete $report->{'local'};
	&cache_set({ app => '__president', context => 'levels', subcontext => 'pushed', warranty => '-1d' }, &rightNow()) if $push;
	# A failed pull keeps the last row, but a machine that pushed seconds ago is
	# not stale: dim the tile only when the row is a few minutes old, so a phone
	# that updates by push and never answers the poll still reads as current.
	my $keep_previous = sub {
		my ($rsig, $pname) = @_;
		return unless $previous_machine{$rsig};
		my %row = %{ $previous_machine{$rsig} };
		my $seen = $row{'seen'} || 0;
		$row{'stale'} = 1 if !$seen || &rightNow() - $seen > 300000;
		$row{'hostname'} = $pname;
		push @machines, \%row;
	};
	foreach my $rm ( @{ &db_select('remote_machines')->hashes || [] } ) {
		my $rsig = $rm->{'signatorial'} || '';
		next unless $rsig && $rsig ne $me;
		&levels_peer_manager_heal($rm);
		my $recent = (($rm->{'server_time'} || 0) + 15 * 60 * 1000) > &rightNow();
		next unless ($rm->{'connection'} || '') eq 'active' || $recent;
		my $stored_manager = $rm->{'manager'} || '';
		my ($ua, $p) = &peer_useragent($rm);
		# The manager URL is the name the house knows the machine by
		# (phone.example.com); the OS hostname is often a bare name or
		# "localhost". Prefer the URL label, and fall back to the hostname.
		my ($pname) = (($rm->{'manager'} || ($p->{'manager'} || '')) =~ m{^https?://([^/:]+)});
		# Strip a domain only from a name. A dotted-decimal manager is an address,
		# and cutting at its first dot turned every peer reached by ip into "192"
		# on the System card. Keep the address whole, and prefer the name the peer
		# reports when it has one.
		my $host_is_ip = (defined $pname && $pname =~ /^\d{1,3}(?:\.\d{1,3}){3}$/);
		$pname =~ s/\..*$// if defined $pname && $pname ne '' && !$host_is_ip && $pname !~ /:/;
		my $named = $rm->{'hostname'} || '';
		$pname = $named if $host_is_ip && $named ne '' && $named !~ /^(?:localhost|127\.0\.0\.1)$/i;
		$pname = $rm->{'hostname'} || $rsig
			if !defined $pname || $pname eq '' || $pname =~ /^(?:localhost|127\.0\.0\.1)$/i;
		unless ($ua) {
			$keep_previous->($rsig, $pname);
			next;
		}
		# A peer that has stopped answering is not asked every pass: each attempt
		# is a socket and a radio wake, and a phone pays for both. The backoff is
		# per peer and doubles, capped at fifteen minutes; a peer's own announce
		# (/manager/health_report, /manager/available) clears it at once, which is
		# how a machine coming back is noticed without polling for it.
		my $backoff = &cache_get({ app => '__president', context => 'levels_backoff', subcontext => $rsig }) || {};
		my $version = &jawn_version();
		# A row written by another version is not a hold: an update may be the
		# fix (a new CA, a new peer route), and a person who has just updated must
		# not watch a peer stay grey for the rest of a fifteen-minute backoff.
		# Within one version the backoff still works as before.
		my $same_version = (($backoff->{'version'} || '') eq $version) ? 1 : 0;
		my $failures = $same_version ? ($backoff->{'failures'} || 0) + 0 : 0;
		my $hold = $same_version && ($backoff->{'until'} || 0) > &rightNow();
		# the card being open is a person waiting: it may look again past a first
		# blip, but not past a peer that has been gone for several passes
		$hold = 0 if $opts->{'fast'} && $failures <= 2;
		if ($hold) {
			$skipped++;
			$keep_previous->($rsig, $pname);
			next;
		}
		if ($push) {
			eval {
				$ua->connect_timeout($connect_timeout)->inactivity_timeout($inactivity_timeout)
					->post($p->{'manager'} . '/manager/health_report?signatorial=' . $me => json => $report)->result;
			};
		}
		my $res = eval { $ua->connect_timeout($connect_timeout)->inactivity_timeout($inactivity_timeout)
			->get($p->{'manager'} . '/manager/health?signatorial=' . $me)->result };
		my $h = ($res && $res->is_success) ? eval { decode_json $res->body } : undef;
		unless (ref $h eq 'HASH') {
			$failed++;
			$failures++;
			my $delay = 240000 * (2 ** ($failures - 1));
			$delay = 900000 if $delay > 900000;
			&cache_set({ app => '__president', context => 'levels_backoff', subcontext => $rsig, warranty => '+1d' },
				{ failures => $failures, until => &rightNow() + $delay, at => &rightNow(), version => $version });
			my $err = $@ ? do { my $e = $@; $e =~ s/\s+/ /g; substr($e, 0, 120) } : '';
			$log->info('house levels: ' . $pname . ' '
				. ($res ? ('HTTP ' . $res->code) : 'no answer') . ($err ne '' ? " ($err)" : '')
				. ' - next try in ' . int($delay / 60000) . 'm');
			$keep_previous->($rsig, $pname);
			next;
		}
		# A health body is proof the route answered. Write it back so a stale
		# loopback or a LAN this machine has left is healed for the next pass. The
		# live manager is the plain row port, not the peer listener (port + 6) the
		# request may have moved to.
		my $plain = &subs::peer_live_manager({ %{$rm}, manager => $stored_manager });
		&subs::peer_manager_remember({ %{$rm}, manager => $stored_manager }, $plain);
		# it answered: the next pass asks it again
		if ($failures) {
			&cache_set({ app => '__president', context => 'levels_backoff', subcontext => $rsig, warranty => '+1d' },
				{ failures => 0, until => 0, at => &rightNow(), version => $version });
		}
		$peers++;
		my $peer_battery = (ref $h->{'battery'} eq 'HASH') ? &battery_gauge_eta($h->{'battery'}) : {};
		# A peer on older code sends the raw pph but not the estimate; fill
		# it in so every row on the card is read the same way. A newer peer's
		# own smoothed figure is left alone.
		&battery_eta_estimate($peer_battery)
			if ref $peer_battery eq 'HASH' && !defined $peer_battery->{'eta_hours'};
		push @machines, {
			signatorial => $rsig,
			# The System card's Go button rides the roster row: without its
			# uuid and manager address the card could only open Remote control.
			uuid => $rm->{'uuid'} || '',
			manager => $plain || $stored_manager || '',
			hostname => $pname,
			ip => $p->{'ip'} || $rm->{'ip'} || '',
			device => $h->{'device'} || $rm->{'device'} || '',
			version => $h->{'version'} || $rm->{'version'} || '',
			battery => $peer_battery,
			usage => (ref $h->{'usage'} eq 'HASH') ? $h->{'usage'} : undef,
			embedded => (ref $h->{'embedded'} eq 'ARRAY') ? $h->{'embedded'} : [],
			seen => &rightNow(),
		};
	}
	# One board can be in several machines' neighbour tables. Keep the copy with
	# a reading and the newest sighting, and name the machine that sees it.
	my $device_list = &levels_devices(\@machines);
	my $snapshot = {
		at => &rightNow(),
		machines => \@machines,
		devices => $device_list,
		peers => $peers,
		failed => $failed,
		skipped => $skipped,
	};
	&cache_set({ app => '__president', context => 'levels', subcontext => 'current', warranty => '-1d' }, $snapshot);
	return $snapshot;
}

# The machine rows' embedded boards, deduplicated: one board may be in several
# machines' neighbour tables. Both the pull (house_levels_sync) and a peer's push
# (health_report) rebuild the list this way, so a pushed row cannot leave the
# boards view disagreeing with the machines.
sub levels_devices {
	my $machines = shift || [];
	my %device;
	foreach my $m ( @{$machines} ) {
		foreach my $d ( @{ $m->{'embedded'} || [] } ) {
			my $chip = $d->{'chip_id'} || $d->{'name'} || '';
			next unless $chip;
			my $cur = $device{$chip};
			my $better = !$cur
				|| (defined $d->{'battery'} && !defined $cur->{'battery'})
				|| (($d->{'seen'} || 0) > ($cur->{'seen'} || 0));
			$device{$chip} = { %$d, host => $m->{'hostname'}, host_signatorial => $m->{'signatorial'} } if $better;
		}
	}
	return [ sort { ($a->{'host'} || '') cmp ($b->{'host'} || '') || ($a->{'name'} || '') cmp ($b->{'name'} || '') } values %device ];
}

# A peer announcing itself is proof it is back. Whatever backoff its silence
# earned is dropped here, so the coming pass asks it again instead of waiting
# out a timer that was set while it was away.
sub levels_peer_announced {
	my ($sig) = @_;
	return 0 unless defined $sig && $sig =~ /^[0-9a-f]{32}$/;
	# A peer frame is also proof the relay can reach it, so drop any retry hold
	# the relay earned while the peer was away. This is the immediate-recovery
	# path for a machine that comes back before its window has elapsed.
	&subs::peer_retry_ok($sig);
	my $before = &cache_get({ app => '__president', context => 'levels_backoff', subcontext => $sig }) || {};
	&cache_set({ app => '__president', context => 'levels_backoff', subcontext => $sig, warranty => '+1d' },
		{ failures => 0, until => 0, at => &rightNow(), announced => &rightNow() });
	return ($before->{'until'} || 0) > &rightNow() ? 1 : 0;
}

# Tell each recently seen peer "I am awake and my rows have moved; pull me now".
# A phone sleeps between beats, so a peer's own poll usually lands while it is
# away; this is the announcement that lets the peer run its delta pull during
# the seconds the phone is up. Returns how many peers said they need a pull.
#
# `newest` may name the stamp of the row that was just written. It skips the
# digest scan, whose 30-second cache can predate that write and hide it from the
# peer's `newest > watermark` test exactly when the person is watching. `table`
# names the table that moved; a phone peer is capped to one table per pull, so
# the receiving machine can give that table the slot instead of rotating to
# another one first.
sub remote_available_announce {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $me = &signatorial_designer();
	my $newest = ($opts->{'newest'} || 0) + 0;
	my $table = $opts->{'table'} || '';
	$table = '' unless $table =~ /^[a-z_]+$/;
	unless ($newest) {
		my $digest = &sync_digest_map();
		foreach my $digest_table ( values %{$digest} ) {
			my $max = ($digest_table->{'max'} || 0) + 0;
			$newest = $max if $max > $newest;
		}
	}
	# One id per announcement: the receiving machine claims it, drains the queue
	# for this peer, and hands the same id on over the signed peer rail so every
	# machine the House can reach learns the peer is back. relay_fresh drops the
	# copies that arrive by a second route.
	my $announce_id = &subs::random_string_creator(30);
	my $pulled = 0;
	my @peers = grep {
		my $rsig = $_->{'signatorial'} || '';
		$rsig && $rsig ne $me
			&& ((($_->{'connection'} || '') eq 'active')
				|| (($_->{'server_time'} || 0) + 15 * 60 * 1000) > &rightNow())
	} @{ &db_select('remote_machines')->hashes || [] };
	# Active peers first: the hold that keeps us up is set when the first peer
	# says it needs the rows, not after the slowest unreachable one has timed out.
	@peers = sort { (($b->{'connection'} || '') eq 'active') <=> (($a->{'connection'} || '') eq 'active') } @peers;
	foreach my $rm ( @peers ) {
		my $rsig = $rm->{'signatorial'} || '';
		# A peer that just failed is not asked on every announce; its hold is
		# cleared the moment it answers a relay or an inbound frame.
		next if length $rsig && &subs::peer_retry_blocked($rsig);
		my ($ua, $p) = &peer_useragent($rm);
		next unless $ua;
		my $res = eval {
			$ua->connect_timeout(2)->inactivity_timeout(3)
				->post($p->{'manager'} . '/manager/available?signatorial=' . $me
					=> json => { signatorial => $me, peer => $me, newest => $newest, table => $table, relay_id => $announce_id })->result;
		};
		# Any answer proves the peer is reachable, even a bad status; only a
		# transport miss is the peer being away.
		if ($res) {
			&subs::peer_retry_ok($rsig) if length $rsig;
		}
		else {
			&subs::peer_retry_failed($rsig) if length $rsig;
		}
		next unless $res && $res->is_success;
		my $h = eval { decode_json $res->body } || {};
		next unless $h->{'pull'};
		$pulled++;
		# A peer is pulling from us now: stay up long enough to answer it.
		&cache_set({ app => '__president', context => 'wake', subcontext => 'hold', warranty => '-1d' }, &rightNow() + 35000);
		&wake_hold_touch();
	}
	return $pulled;
}

# An action that has just written a row the peers cannot see until the next
# sync pass asks them to pull now, at most once per request. A relayed copy
# arrived from a peer that already announced its own write, so it stays quiet.
sub remote_available_announce_action {
	my ($c, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return 0 unless ref $c;
	return 0 if $c->stash('remote_available_announced');
	$c->stash('remote_available_announced' => 1);
	return 0 if $c->param('relay_id')
		|| ($c->param('remoted') || '') eq 'yes'
		|| ($c->param('dissemination') || '') eq 'yes'
		|| $c->param('source_signatorial');
	&subprocessor(sub {
		Mojo::IOLoop->reset;
		eval { &remote_available_announce($opts); };
	}, { name => 'rows availability' });
	return 1;
}

# Note that a peer is reading rows from this machine right now. The scheduled
# wake checks this before releasing the CPU: a phone must not sleep in the
# middle of a pull it is serving. The mtime is the signal, and utime updates it
# without rewriting the file, so a multi-batch pull costs no flash writes.
# The Android receiver's hard hold: while this file is fresh it renews the CPU
# lock instead of letting the 45-second scheduled window expire. Touch it when a
# peer is about to pull and for every row batch served; the receiver treats a
# touch within 60s as a lease (the five-minute cap still bounds a runaway peer).
# utime updates only the inode, so a multi-batch pull costs no flash writes.
sub wake_hold_touch {
	my $file = &home('~/.president/wake_hold');
	unless (utime undef, undef, $file) {
		if (open(my $fh, '>', $file)) {
			print $fh &rightNow();
			close $fh;
		}
	}
	return 1;
}

sub sync_pull_touch {
	my $file = &home('~/.president/sync_pull');
	unless (utime undef, undef, $file) {
		if (open(my $fh, '>', $file)) {
			print $fh &rightNow();
			close $fh;
		}
	}
	# A served batch is also the moment the scheduled window must not close.
	&wake_hold_touch();
	return 1;
}

# The card's read: the cached snapshot with this machine's reading refreshed.
# The local battery is cheap and should not wait for the next two-minute pass.
sub levels_snapshot {
	my $snap = &cache_get({ app => '__president', context => 'levels', subcontext => 'current' });
	$snap = { at => 0, machines => [], devices => [] } unless ref $snap eq 'HASH';
	$snap->{'machines'} = [] unless ref $snap->{'machines'} eq 'ARRAY';
	$snap->{'devices'} = [] unless ref $snap->{'devices'} eq 'ARRAY';
	my $me = &signatorial_designer();
	my $local;
	foreach my $m ( @{ $snap->{'machines'} } ) {
		next unless ($m->{'signatorial'} || '') eq $me;
		$local = $m;
		last;
	}
	unless ($local) {
		my $hostname = &subs::machine_hostname();
		$local = { signatorial => $me, hostname => $hostname, device => &device_setter(), version => &jawn_version() };
		unshift @{ $snap->{'machines'} }, $local;
	}
	$local->{'battery'} = &battery_sample();
	$local->{'usage'} = &system_usage_sample();
	$local->{'seen'} = &rightNow();
	$local->{'local'} = 1;
	delete $local->{'stale'};
	# A cached snapshot (or a peer's pushed row) predates the card's Go
	# button: fill uuid/manager from the roster row the card already names
	# by signatorial, so the button appears without waiting for a fresh
	# levels pass to rewrite the cache.
	my $roster = eval { &db_select('remote_machines')->hashes } || [];
	my %by_sig = map { ($_->{'signatorial'} || '') => $_ } grep { $_->{'signatorial'} } @{$roster};
	foreach my $m ( @{ $snap->{'machines'} } ) {
		next if $m->{'local'};
		my $row = $by_sig{ $m->{'signatorial'} || '' };
		next unless $row;
		$m->{'uuid'} = $row->{'uuid'} if !length($m->{'uuid'} || '');
		$m->{'manager'} = $row->{'manager'} if !length($m->{'manager'} || '');
	}
	return $snap;
}

sub restore_list {
	my $returner = [];
	# One database, one backup directory: it no longer varies by caller (start_dir
	# is gone from this path), so the install's own backups dir is the list.
	my $directory = &subs::backups_dir() . '/';
	my @local;
	if ($directory && $directory =~ /\/$/) {
		my @names;
		if (opendir(my $dh, $directory)) {
			@names = grep { $_ ne '.' && $_ ne '..' } readdir($dh);
			closedir $dh;
		}
		# newest first, as `ls -t` ordered them
		@names = sort { ((stat($directory . $b))[9] || 0) <=> ((stat($directory . $a))[9] || 0) } @names;
		@local = map { $directory . $_ } @names;
	}
	# The card keeps the retained mirrors. A card file whose name is still in the
	# local directory is not listed twice: the local one is the primary.
	my %local_name = map { my $n = $_; $n =~ s{.*/}{}; $n => 1 } @local;
	my @card;
	my $card_dir = &subs::backup_archive_dir();
	if ($card_dir) {
		# A card that names another machine is not ours to restore.
		my $owner = &subs::backup_archive_owner($card_dir);
		my $mine = &subs::signatorial_designer() || '';
		undef $card_dir if defined $owner && length $owner && length $mine && $owner ne $mine;
	}
	if ($card_dir) {
		my @names;
		if (opendir(my $dh, $card_dir)) {
			@names = grep { /^jawnos(?:_\d+)?\.enc\z/ } readdir($dh);
			closedir $dh;
		}
		@names = sort { ((stat($card_dir . '/' . $b))[9] || 0) <=> ((stat($card_dir . '/' . $a))[9] || 0) } @names;
		@card = map { $card_dir . '/' . $_ } grep { !$local_name{$_} } @names;
	}

	foreach my $b (@local, @card) {
		my @stat = stat $b;
		my $on_card = grep { defined $_ && $_ eq $b } @card;
		# one fixed database: the decrypted copy no longer sits beside its backup,
		# so "open" marks the current snapshot (initial.enc), not a sibling .db
		my $archive = $b =~ /_\d+\.enc$/ ? 'archive' : 'current';
		my $status = $on_card ? 'card copy' : ($archive eq 'current' ? 'open' : 'closed');

		my $size = sprintf('%.2f', ( $stat[7] / 1024 )) . 'kb';
		my $created = localtime($stat[9] )->strftime('%A %B %d %Y - %I:%M:%S%P %Z');
		(my $name = $b) =~ s{.*/}{};
		push @{$returner}, {
			archive => $archive,
			status => $status,
			directory => ($on_card ? $card_dir . '/' : $directory),
			filename => $b,
			name => $name,
			size => $size,
			created => $created,
			blocks => $stat[12],
			source => ($on_card ? 'card' : 'local')
		};
	}

	return $returner;
}

# ---- jkeyboard: Embedded HID controls and audit ---------------------------
# A Pico 2 W plugged into a computer can be a USB keyboard/mouse, but only when
# its firmware is armed and only over the house-authenticated /device/ws socket
# (the firmware refuses HID over the unauthenticated BLE NUS link). The audit
# row lives in the synced `embedded.hid_audit` setting per chip; typed text is
# never stored, only its length.

sub embedded_hid_audit_read($chip_id) {
	my $empty = { state => { armed => 0, begun => 0, host => 0, down => 0, cmds => 0, errs => 0, last => '' }, rows => [] };
	return $empty unless defined $chip_id && $chip_id =~ /\A[A-Za-z0-9_-]{4,64}\z/;
	my $raw = &setting_grabber({ app => 'embedded', setting => 'hid_audit', subsetting => $chip_id });
	my $j = (defined $raw && length $raw) ? eval { decode_json($raw) } : undef;
	$j = {} unless ref $j eq 'HASH';
	my $state = ref $j->{'state'} eq 'HASH' ? $j->{'state'} : {};
	my $rows = ref $j->{'rows'} eq 'ARRAY' ? $j->{'rows'} : [];
	return { state => $state, rows => $rows };
}

sub embedded_hid_audit_write($chip_id, $state, $rows) {
	return 0 unless defined $chip_id && $chip_id =~ /\A[A-Za-z0-9_-]{4,64}\z/;
	$state = {} unless ref $state eq 'HASH';
	my @rows = ref $rows eq 'ARRAY' ? @{$rows} : ();
	splice(@rows, 0, scalar(@rows) - 20) if @rows > 20;
	my $value = encode_json({ state => $state, rows => \@rows });
	my $ok = eval {
		&setting_setter({ app => 'embedded', setting => 'hid_audit', subsetting => $chip_id, value => $value });
		1;
	};
	return $ok ? 1 : 0;
}

sub embedded_hid_state($params) {
	my $p = ref $params eq 'HASH' ? $params : {};
	my $chip = $p->{'chip_id'} || '';
	$chip = '' unless $chip =~ /\A[A-Za-z0-9_-]{4,64}\z/;
	my $audit = &embedded_hid_audit_read($chip);
	my $online = (length $chip && eval { &device_ws_connected($chip) }) ? 1 : 0;
	return {
		ok => 1,
		chip_id => $chip,
		edt => $p->{'edt'} || '',
		online => $online,
		state => $audit->{'state'},
		rows => $audit->{'rows'},
	};
}

sub embedded_hid_note_frame($chip_id, $frame) {
	# Called from the /device/ws message handler when a board answers a HID
	# command with {"t":"ack"|"err", "op":...} or a hid_state frame. Only
	# HID-shaped frames touch this row; other boards' acks are ignored.
	return 0 unless defined $chip_id && $chip_id =~ /\A[A-Za-z0-9_-]{4,64}\z/ && ref $frame eq 'HASH';
	my $op = $frame->{'op'} || '';
	my $is_hid = ($op =~ /\A(?:arm|disarm|off|release|release_all|state|type|text|key|combo|move|wheel|click)\z/)
		|| exists $frame->{'armed'} || exists $frame->{'begun'} || exists $frame->{'host'};
	return 0 unless $is_hid;
	my $audit = &embedded_hid_audit_read($chip_id);
	my $st = $audit->{'state'};
	foreach my $k ( qw(armed begun host down) ) {
		next unless defined $frame->{$k};
		$st->{$k} = 0 + $frame->{$k};
	}
	my $ok = (($frame->{'t'} || '') eq 'ack');
	my $now = &rightNow();
	if ($ok) {
		$st->{'last'} = '';
		$st->{'last_ack'} = $op;
		$st->{'last_ack_at'} = $now;
		$st->{'cmds'} = 0 + ($st->{'cmds'} || 0) + 1;
	}
	else {
		my $err = substr($frame->{'error'} || 'error', 0, 40);
		$st->{'last'} = "$err";
		$st->{'errs'} = 0 + ($st->{'errs'} || 0) + 1;
	}
	my @rows = @{$audit->{'rows'}};
	push @rows, {
		at => $now,
		op => $op || 'state',
		summary => 'ack',
		sent => 1,
		result => $ok ? 'ok' : ('error:' . substr($frame->{'error'} || 'error', 0, 40)),
	};
	&embedded_hid_audit_write($chip_id, $st, \@rows);
	return 1;
}

sub embedded_hid_send($params) {
	my $p = ref $params eq 'HASH' ? $params : {};
	my $chip = $p->{'chip_id'} || '';
	my $op = lc($p->{'op'} || '');
	my $audit = &embedded_hid_audit_read($chip);
	my $state = $audit->{'state'};
	my $rows = $audit->{'rows'};
	my $now = &rightNow();
	my $refuse = sub {
		my ($err, $summary) = @_;
		my @r = @{$rows};
		push @r, { at => $now, op => ($op || '?'), summary => ($summary || 'refused'), sent => 0, result => $err };
		&embedded_hid_audit_write($chip, $state, \@r);
		return { ok => 0, sent => 0, error => $err, chip_id => $chip, state => $state, rows => \@r };
	};
	return $refuse->('no_chip') unless length $chip;
	return $refuse->('bad_chip') unless $chip =~ /\A[A-Za-z0-9_-]{4,64}\z/;
	return $refuse->('bad_op') unless $op =~ /\A(?:arm|disarm|off|release|release_all|state|type|text|key|combo|move|wheel|click)\z/;
	# Rate limit from a dedicated timestamp list in state, not the display rows:
	# refused rows must not evict sent rows from the window.
	my $rate = ref $state->{'rate'} eq 'ARRAY' ? $state->{'rate'} : [];
	$rate = [ grep { defined $_ && $_ > $now - 5000 } @{$rate} ];
	return $refuse->('rate_limited')
		if scalar(@{$rate}) >= 20 && $op !~ /\A(?:disarm|off|release|release_all)\z/;
	my %frame = (
		t => 'hid',
		op => $op,
		id => (defined $p->{'id'} && length $p->{'id'}) ? "$p->{'id'}" : ('hid-' . $now . '-' . int(rand(1000000))),
	);
	my $summary = $op;
	if ($op eq 'type' || $op eq 'text') {
		my $text = defined $p->{'text'} ? "$p->{'text'}" : '';
		return $refuse->('empty_text') unless length $text;
		$text = substr($text, 0, 96);
		return $refuse->('bad_text', 'type') if $text =~ /[\x00]/;
		$frame{'op'} = 'type';
		$frame{'text'} = $text;
		$summary = 'type ' . length($text) . ' chars';
	}
	elsif ($op eq 'key' || $op eq 'combo') {
		my $key = defined $p->{'key'} ? "$p->{'key'}" : '';
		return $refuse->('bad_key', $op) unless $key =~ /\A[A-Za-z0-9_\-+ ]{1,32}\z/;
		$frame{'key'} = $key;
		$summary = $op . ' ' . $key;
		if (defined $p->{'mods'}) {
			my @mods = ref $p->{'mods'} eq 'ARRAY' ? @{$p->{'mods'}} : split /[,\s+]+/, "$p->{'mods'}";
			@mods = grep { defined $_ && $_ =~ /\A[a-z]{1,12}\z/i } @mods;
			@mods = @mods[0 .. 5] if @mods > 6;
			if (@mods) {
				$frame{'mods'} = \@mods;
				$summary .= ' [' . join('+', @mods) . ']';
			}
		}
		if (defined $p->{'down'} && "$p->{'down'}" =~ /\A(?:0|1|true|false|yes|no)\z/i) {
			$frame{'down'} = ("$p->{'down'}" =~ /\A(?:1|true|yes)\z/i) ? 1 : 0;
		}
	}
	elsif ($op eq 'move' || $op eq 'wheel') {
		foreach my $k ( qw(dx dy wheel) ) {
			next unless defined $p->{$k} && "$p->{$k}" =~ /\A-?\d{1,3}\z/;
			my $v = 0 + $p->{$k};
			$v = -127 if $v < -127;
			$v = 127 if $v > 127;
			$frame{$k} = $v;
		}
		if ($op eq 'wheel') {
			if (!defined $frame{'wheel'} && defined $frame{'dy'}) { $frame{'wheel'} = $frame{'dy'}; }
			$frame{'dx'} = 0;
			$frame{'dy'} = 0;
		}
		$summary = $op . ' ' . join(',', map { $frame{$_} // 0 } qw(dx dy wheel));
	}
	elsif ($op eq 'click') {
		my $b = lc($p->{'button'} || 'left');
		return $refuse->('bad_button', 'click') unless $b =~ /\A(?:left|right|middle)\z/;
		$frame{'button'} = $b;
		$summary = 'click ' . $b;
	}
	# HID only travels on the authenticated device socket; the firmware refuses
	# it over the unauthenticated BLE NUS link, so no BLE fallback here.
	my $sent = 0;
	eval { $sent = &device_ws_write_frame($chip, \%frame) ? 1 : 0; 1 };
	return $refuse->('not_connected', $summary) unless $sent;
	if ($op eq 'arm') { $state->{'armed'} = 1; }
	elsif ($op eq 'disarm' || $op eq 'off') {
		$state->{'armed'} = 0;
		$state->{'begun'} = 0;
		$state->{'host'} = 0;
		$state->{'down'} = 0;
	}
	elsif ($op eq 'release' || $op eq 'release_all') { $state->{'down'} = 0; }
	$state->{'last_op'} = $op;
	$state->{'last_sent_at'} = $now;
	push @{$rate}, $now;
	splice(@{$rate}, 0, scalar(@{$rate}) - 40) if scalar(@{$rate}) > 40;
	$state->{'rate'} = $rate;
	my @r = @{$rows};
	push @r, { at => $now, op => $op, summary => $summary, sent => 1, result => 'sent' };
	&embedded_hid_audit_write($chip, $state, \@r);
	return { ok => 1, sent => 1, op => $op, chip_id => $chip, state => $state, rows => \@r };
}

# ---- jkeyboard: table condition reports over the Pico serial relay --------
# A reporter on the table writes JAWNREPORT <json> lines to the Pico CDC port;
# the firmware forwards {"t":"host_report","chip_id":...,"report":{...}} over
# the authenticated /device/ws socket (or BLE NUS fallback). Keep only bounded,
# named diagnostic fields - never a password, key or raw log.

sub embedded_host_report_read($chip_id) {
	my $empty = { report => {}, rows => [] };
	return $empty unless defined $chip_id && $chip_id =~ /\A[A-Za-z0-9_-]{4,64}\z/;
	my $raw = &setting_grabber({ app => 'embedded', setting => 'host_report', subsetting => $chip_id });
	my $j = (defined $raw && length $raw) ? eval { decode_json($raw) } : undef;
	$j = {} unless ref $j eq 'HASH';
	my $report = ref $j->{'report'} eq 'HASH' ? $j->{'report'} : {};
	my $rows = ref $j->{'rows'} eq 'ARRAY' ? $j->{'rows'} : [];
	return { report => $report, rows => $rows };
}

sub embedded_host_report_write($chip_id, $report, $rows) {
	return 0 unless defined $chip_id && $chip_id =~ /\A[A-Za-z0-9_-]{4,64}\z/;
	$report = {} unless ref $report eq 'HASH';
	my @rows = ref $rows eq 'ARRAY' ? @{$rows} : ();
	splice(@rows, 0, scalar(@rows) - 20) if @rows > 20;
	my $ok = eval {
		&setting_setter({ app => 'embedded', setting => 'host_report', subsetting => $chip_id, value => encode_json({ report => $report, rows => \@rows }) });
		1;
	};
	return $ok ? 1 : 0;
}

sub embedded_host_report_clean($report) {
	my $r = ref $report eq 'HASH' ? $report : {};
	my %out = ( at => &rightNow() );
	my $str = sub {
		my ($v, $max) = @_;
		return '' unless defined $v && !ref $v;
		my $s = "$v";
		$s =~ s/[\r\n\t]+/ /g;
		$s =~ s/^\s+|\s+$//g;
		return substr($s, 0, $max);
	};
	my $num = sub {
		my ($v, $lo, $hi) = @_;
		return 0 unless defined $v && "$v" =~ /\A-?\d+(?:\.\d+)?\z/;
		my $n = 0 + $v;
		$n = $lo if $n < $lo;
		$n = $hi if $n > $hi;
		return $n;
	};
	$out{'kind'} = lc($str->($r->{'kind'}, 24));
	$out{'kind'} =~ s/[^a-z0-9_-]//g;
	$out{'kind'} = 'heartbeat' unless length $out{'kind'};
	$out{'boot_id'} = $str->($r->{'boot_id'}, 64);
	$out{'host'} = $str->($r->{'host'}, 64);
	$out{'uptime_s'} = $num->($r->{'uptime_s'}, 0, 100000000);
	$out{'load1'} = $num->($r->{'load1'}, 0, 1000);
	$out{'mem_total_mb'} = $num->($r->{'mem_total_mb'}, 0, 100000000);
	$out{'mem_avail_mb'} = $num->($r->{'mem_avail_mb'}, 0, 100000000);
	$out{'root_free_mb'} = $num->($r->{'root_free_mb'}, 0, 100000000);
	$out{'root_use_pct'} = $num->($r->{'root_use_pct'}, 0, 100);
	$out{'os'} = $str->($r->{'os'}, 80);
	$out{'kernel'} = $str->($r->{'kernel'}, 80);
	$out{'marker'} = $str->($r->{'marker'}, 120);
	$out{'note'} = $str->($r->{'note'}, 200);
	my @failed;
	if (ref $r->{'failed'} eq 'ARRAY') {
		foreach my $f (@{$r->{'failed'}}) {
			my $s = $str->($f, 64);
			push @failed, $s if length $s;
			last if @failed >= 8;
		}
	}
	$out{'failed'} = \@failed if @failed;
	if (defined $r->{'at'} && "$r->{'at'}" =~ /\A\d{10,16}\z/) { $out{'at'} = 0 + $r->{'at'}; }
	return \%out;
}

sub embedded_host_report_note($chip_id, $report) {
	return 0 unless defined $chip_id && $chip_id =~ /\A[A-Za-z0-9_-]{4,64}\z/ && ref $report eq 'HASH';
	my $clean = &embedded_host_report_clean($report);
	my $cur = &embedded_host_report_read($chip_id);
	my @rows = @{$cur->{'rows'}};
	push @rows, {
		at => $clean->{'at'},
		kind => $clean->{'kind'},
		boot_id => $clean->{'boot_id'},
		uptime_s => $clean->{'uptime_s'},
		load1 => $clean->{'load1'},
	};
	&embedded_host_report_write($chip_id, $clean, \@rows);
	return 1;
}

sub embedded_host_report_state($params) {
	my $p = ref $params eq 'HASH' ? $params : {};
	my $chip = $p->{'chip_id'} || '';
	$chip = '' unless $chip =~ /\A[A-Za-z0-9_-]{4,64}\z/;
	my $cur = &embedded_host_report_read($chip);
	return {
		ok => 1,
		chip_id => $chip,
		online => (length $chip && eval { &device_ws_connected($chip) }) ? 1 : 0,
		report => $cur->{'report'},
		rows => $cur->{'rows'},
	};
}

sub embedded_host_report_request($params) {
	my $p = ref $params eq 'HASH' ? $params : {};
	my $chip = $p->{'chip_id'} || '';
	my $cur = &embedded_host_report_read($chip);
	my $refuse = sub {
		my ($err) = @_;
		my @r = @{$cur->{'rows'}};
		push @r, { at => &rightNow(), kind => 'request', summary => 'report_now', result => $err };
		&embedded_host_report_write($chip, $cur->{'report'}, \@r);
		return { ok => 0, sent => 0, error => $err, chip_id => $chip };
	};
	return $refuse->('no_chip') unless length $chip;
	return $refuse->('bad_chip') unless $chip =~ /\A[A-Za-z0-9_-]{4,64}\z/;
	my $sent = 0;
	eval { $sent = &device_ws_write_frame($chip, { t => 'host_cmd', data => { cmd => 'report_now' } }) ? 1 : 0; 1 };
	return $refuse->('not_connected') unless $sent;
	my @r = @{$cur->{'rows'}};
	push @r, { at => &rightNow(), kind => 'request', summary => 'report_now', result => 'sent' };
	&embedded_host_report_write($chip, $cur->{'report'}, \@r);
	return { ok => 1, sent => 1, chip_id => $chip, cmd => 'report_now' };
}

1;
