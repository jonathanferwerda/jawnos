#!/usr/bin/perl
package subs;

# Lan: extracted from subroutines.pl (package subs). Loaded on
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

our $config;
our $device;
our $gb;
our $lan_beacon;
our $log;
our %m;
# One line per hold reason, not one per two-minute pass.
our $sync_auto_hold_logged;
# How long a peer's last LAN presence notice still proves it is in this place.
our $SAME_PLACE_LAN_MS = 5 * 60 * 1000;

# A directed unicast sweep of the /24 around each private NIC. Broadcast is the
# cheap path when it is delivered, but Android drops it for a Termux socket; a
# sweep on boot and on a network change reaches the same peers one by one, and
# their replies come back as unicast. Only a private /24 is swept, and only when
# the address changed or five minutes have passed.
sub lan_presence_sweep {
	my ($json, $nics) = @_;
	return unless $json && ref $nics eq 'ARRAY';
	require Socket;
	require IO::Socket::INET;
	my $sock = IO::Socket::INET->new(Proto => 'udp') or return;
	foreach my $nic (@{$nics}) {
		my $ip = $nic->{'ip'} || '';
		next unless $ip =~ /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
		my ($a, $b, $c, $d) = ($1, $2, $3, $4);
		foreach my $h ( 1 .. 254 ) {
			next if $h == $d;
			my $target = $a . '.' . $b . '.' . $c . '.' . $h;
			$sock->send($json, 0, Socket::pack_sockaddr_in(&lan_presence_port(), Socket::inet_aton($target)));
			# A /24 burst over Wi-Fi saturates the kernel's unresolved-neighbour queue,
			# and the host we want can be the one that is dropped. Twenty milliseconds
			# between hosts lets ARP drain; a full /24 takes about five seconds, once
			# at boot or when the machine joins a new network.
			select(undef, undef, undef, 0.02);
		}
		select(undef, undef, undef, 0.05);
	}
	close $sock;
}

# Presence and navigation are state, not a stream: one application per source
# address per second is enough. The listener still wakes for each datagram, but
# a peer that speaks quickly - or a burst after a network change - no longer
# turns every one into a JSON decode and a database write.
our %lan_presence_applied_at;
sub lan_presence_due {
	my ($ip, $now, $window) = @_;
	$window = 1 unless defined $window && $window > 0;
	my $last = $lan_presence_applied_at{$ip} || 0;
	return 0 if $last && $now - $last < $window;
	$lan_presence_applied_at{$ip} = $now;
	return 1;
}

sub lan_presence_send {
	my @nics = @{ &lan_presence_network() };
	return unless @nics;
	my $now = time();
	my $fingerprint = join '|', map { ($_->{'nic'} // '') . '=' . ($_->{'ip'} // '') . '=' . ($_->{'mac'} // '') } @nics;
	my $swept_at = ($lan_beacon && ($lan_beacon->{'fingerprint'} // '') eq $fingerprint) ? ($lan_beacon->{'swept_at'} || 0) : 0;
	if (!$lan_beacon || ($lan_beacon->{'fingerprint'} // '') ne $fingerprint || $now - ($lan_beacon->{'at'} || 0) > 60) {
		$lan_beacon = { at => $now, fingerprint => $fingerprint, swept_at => $swept_at, json => encode_json(&lan_presence_payload()) };
	}
	if ($now - $swept_at > 600) {
		&lan_presence_sweep($lan_beacon->{'json'}, \@nics);
		$lan_beacon->{'swept_at'} = $now;
	}
	require Socket;
	require IO::Socket::INET;
	my $sock = IO::Socket::INET->new(Proto => 'udp', Broadcast => 1);
	return unless $sock;
	foreach my $nic (@nics) {
		my $b = $nic->{'broadcast'} || '';
		$b = '255.255.255.255' unless $b =~ /^\d{1,3}(\.\d{1,3}){3}$/;
		my $addr = Socket::pack_sockaddr_in(&lan_presence_port(), Socket::inet_aton($b));
		$sock->send($lan_beacon->{'json'}, 0, $addr);
	}
	# Known peers on this LAN get the same notice by unicast. A phone that drops
	# broadcast still receives unicast, so every machine's row and Dev panel stay
	# current in both directions without waiting for the other side to broadcast.
	foreach my $target ( @{ &lan_presence_targets(\@nics) } ) {
		my $addr = Socket::pack_sockaddr_in(&lan_presence_port(), Socket::inet_aton($target));
		$sock->send($lan_beacon->{'json'}, 0, $addr);
	}
	close $sock;
}

# The known peers that share one of our current subnets, resolved to the
# address and manager port they answered from. The row's ip is tried first,
# then the NICs in its network report (including the `lan` entry the presence
# notices keep fresh). A caller that only needs addresses calls
# lan_presence_targets below.
sub lan_peer_targets {
	my ($nics, $want_device) = @_;
	my @targets;
	my %seen;
	foreach my $rm ( @{ &db_select('remote_machines')->hashes || [] } ) {
		next if (($rm->{'signatorial'} // '') eq &signatorial_designer());
		my @ips;
		push @ips, $rm->{'ip'} if ($rm->{'ip'} // '') =~ /^\d{1,3}(\.\d{1,3}){3}$/;
		my $net = ref $rm->{'network'} eq 'HASH' ? $rm->{'network'} : (eval { decode_json $rm->{'network'} } || {});
		$net = {} unless ref $net eq 'HASH';
		foreach my $k ( keys %{$net} ) {
			next if $k eq 'public_address' || !ref $net->{$k};
			push @ips, $net->{$k}->{'ip'} if ($net->{$k}->{'ip'} // '') =~ /^\d{1,3}(\.\d{1,3}){3}$/;
		}
		my @candidates;
		foreach my $c ( @ips ) {
			next unless &ip_is_private($c);
			next unless grep { &same_net_test($_->{'ip'}, $c) eq 'yes' } @{$nics};
			push @candidates, $c unless grep { $_ eq $c } @candidates;
		}
		# Prefer the physical LAN address over a tailnet one when both match;
		# same_net_test() compares three octets, so 100.64.0.x also looks close.
		my ($ip) = sort {
			my $ar = $a =~ /^100\.(?:6[4-9]|[7-9]\d|[1][0-1]\d|12[0-7])\./ ? 1 : 0;
			my $br = $b =~ /^100\.(?:6[4-9]|[7-9]\d|[1][0-1]\d|12[0-7])\./ ? 1 : 0;
			$ar <=> $br
		} @candidates;
		next unless $ip && !$seen{$ip}++;
		my $lan = (ref $net->{'lan'} eq 'HASH') ? $net->{'lan'} : {};
		my $port = $lan->{'port'} || $rm->{'port'} || 45545;
		my $device = $lan->{'device'} || $rm->{'device'} || '';
		next if $want_device && $device ne $want_device;
		push @targets, {
			ip => $ip,
			port => ($port =~ /^\d+$/ ? $port : 45545),
			device => $device,
			signatorial => ($rm->{'signatorial'} // ''),
			server_time => (0 + ($rm->{'server_time'} || 0)),
		};
	}
	return [ sort { $b->{'server_time'} <=> $a->{'server_time'} } @targets ];
}

sub lan_presence_targets {
	my ($nics) = @_;
	return [ map { $_->{'ip'} } @{ &lan_peer_targets($nics) } ];
}

# The physical LANs this machine is on: the interfaces the presence notices use,
# less the tunnel and tailnet adapters. A fix shared over a VPN would claim the
# receiving machine stands where the phone is when all the two share is a route,
# so the handover is limited to a real subnet.
sub lan_physical_network {
	my @nics;
	foreach my $nic ( @{ &lan_presence_network() } ) {
		my $name = $nic->{'nic'} // '';
		next if $name =~ /^(?:tun|tap|wg|tailscale|utun|ppp|zt|nordlynx|proton)/i;
		next if ($nic->{'ip'} // '') =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;
		push @nics, $nic;
	}
	return \@nics;
}

# A device with a real GPS fix (the phone's own, or a T-Deck fix fetched from a
# deck in this place) hands it to the other machines that share this place with
# it - same physical LAN, or a direct peer-mesh frame / BLE sighting. The
# receiver records the place but never repeats a borrowed one, so there is no
# echo. Nothing here starts or stops an appointment: the source's own
# navigation_automation already logged the visit, and a second start for the
# same place is exactly the duplicate to avoid.
sub _same_place_tailnet_ip {
	my ($ip) = @_;
	return (defined $ip && $ip =~ /^100\.(?:6[4-9]|[7-9]\d|[1][0-1]\d|12[0-7])\./) ? 1 : 0;
}

sub _same_place_lan_ip {
	my ($ip, $nics) = @_;
	return 0 unless defined $ip && $ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
	return 0 unless &subs::ip_is_private($ip);
	return 0 if $ip =~ /^127\./ || &_same_place_tailnet_ip($ip);
	foreach my $nic ( @{ $nics || [] } ) {
		next unless ref $nic eq 'HASH';
		my $nip = $nic->{'ip'} // '';
		next unless $nip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
		next if $nip =~ /^127\./;
		return 1 if &subs::same_net_test($nip, $ip) eq 'yes';
	}
	return 0;
}

# Which transports place this peer with us: 'lan' (a physical subnet and a fresh
# presence notice), the peer-mesh frame table (ultrasonic today, and any frame a
# future ESP-NOW or BLE transport routes through Chirp), or 'ble' (a fresh
# Bluetooth sighting of the device's own radio). A relayed frame is membership,
# not closeness, so only direct evidence counts.
sub same_place_evidence {
	my ($opts) = @_;
	$opts ||= {};
	my $now = $opts->{'now_ms'};
	$now = &subs::rightNow() unless defined $now && $now =~ /^\d+$/;
	my $sig = $opts->{'signatorial'} // '';
	my $chip_id = $opts->{'chip_id'} // '';
	if (!length $chip_id && ref $opts->{'device'} eq 'HASH') {
		$chip_id = $opts->{'device'}->{'chip_id'} // '';
	}
	my $rm = $opts->{'machine'};
	if ((!ref $rm || ref $rm ne 'HASH') && length $sig) {
		$rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $sig })->hashes->[0] };
	}
	$rm = undef unless ref $rm eq 'HASH';
	my $nics = ref $opts->{'nics'} eq 'ARRAY' ? $opts->{'nics'} : &subs::lan_physical_network();
	my %evidence;

	my $peer_ip = $opts->{'peer_ip'} // '';
	if (length $peer_ip && &_same_place_lan_ip($peer_ip, $nics)) {
		$evidence{'lan'} = 1;
	}
	# The signed nav packet may arrive over the tailnet while the peer is also
	# broadcasting on this LAN. Its recent LAN presence notice still proves the
	# two are beside each other.
	if (!$evidence{'lan'} && $rm) {
		my $net = ref $rm->{'network'} eq 'HASH' ? $rm->{'network'} : (eval { decode_json($rm->{'network'} // '') } || {});
		$net = {} unless ref $net eq 'HASH';
		my $lan = ref $net->{'lan'} eq 'HASH' ? $net->{'lan'} : {};
		my $seen = $lan->{'timestamp'};
		$seen = $rm->{'server_time'} unless defined $seen && $seen =~ /^\d+$/ && $seen > 0;
		my $fresh = 0;
		if (defined $seen && $seen =~ /^\d+$/ && $seen > 0) {
			my $age = $now - $seen;
			$fresh = 1 if ($age >= 0 && $age <= $SAME_PLACE_LAN_MS) || ($age < 0 && $age >= -60000);
		}
		if ($fresh && &_same_place_lan_ip($lan->{'ip'} // '', $nics)) {
			$evidence{'lan'} = 1;
		}
		elsif ($fresh && &_same_place_lan_ip($rm->{'ip'} // '', $nics)) {
			$evidence{'lan'} = 1;
		}
	}

	my %origins;
	if (length $sig) {
		my $origin = eval { &subs::chirp_short_id($sig) } || 0;
		$origins{$origin} = 1 if $origin;
	}
	if (length $chip_id) {
		my @origins = eval { &subs::chirp_embedded_origins($chip_id) };
		$origins{$_} = 1 for grep { $_ } @origins;
	}
	if (%origins) {
		my $chirp = ref $opts->{'chirp'} eq 'ARRAY' ? $opts->{'chirp'}
			: (eval { &subs::chirp_neighbours(undef, $now, { direct => 1 }) } || []);
		foreach my $row ( @{ $chirp || [] } ) {
			next unless ref $row eq 'HASH';
			my $origin = $row->{'origin'} // 0;
			next unless $origins{$origin};
			next if $row->{'relayed'};
			my $direct = 0;
			if (defined $row->{'direct_until'} && $row->{'direct_until'} =~ /^\d+$/) {
				$direct = $row->{'direct_until'} > $now ? 1 : 0;
			}
			elsif ($row->{'direct'} || $row->{'near'}) { $direct = 1; }
			next unless $direct;
			my $transport = lc($row->{'transport'} // '');
			$transport = 'ultrasonic' unless $transport =~ /^(?:ultrasonic|espnow|ble)$/;
			$evidence{$transport} = 1;
		}
	}

	my $ble = ref $opts->{'ble'} eq 'ARRAY' ? $opts->{'ble'}
		: (eval { &subs::ble_device_listing() } || []);
	my $window = eval { &subs::ble_presence_window() } || 7200000;
	my $me = lc(eval { &subs::machine_hostname() } || '');
	my $configured = ($config && ref $config eq 'HASH') ? lc($config->{'name'} // '') : '';
	my %mine = ($me => 1, $configured => 1);
	if (length $chip_id) {
		foreach my $row ( @{ $ble || [] } ) {
			next unless ref $row eq 'HASH';
			next unless ($row->{'id'} // '') eq $chip_id;
			my $seen = $row->{'ble_seen'} // 0;
			next unless $seen =~ /^\d+$/ && $seen > 0 && ($now - $seen) <= $window;
			my $host = lc($row->{'hostname'} // '');
			$host =~ s/^\s+|\s+$//g;
			next if length $host && !$mine{$host};
			$evidence{'ble'} = 1;
			last;
		}
	}
	elsif ($rm && ref $ble eq 'ARRAY' && @{$ble}) {
		# Two machines also share a place over Bluetooth when both anchors see
		# the same BLE device now (the phone and laptop both hear the deck).
		my %own_ids;
		my %peer_hosts;
		foreach my $key (qw(hostname fqdn)) {
			my $h = lc($rm->{$key} // '');
			$h =~ s/\..*$// if $key eq 'fqdn';
			$h =~ s/^\s+|\s+$//g;
			$peer_hosts{$h} = 1 if length $h;
		}
		my %peer_ips;
		my $net = ref $rm->{'network'} eq 'HASH' ? $rm->{'network'} : (eval { decode_json($rm->{'network'} // '') } || {});
		if (ref $net eq 'HASH') {
			foreach my $k (qw(ip tailnet_ip)) {
				$peer_ips{$rm->{$k}} = 1 if defined $rm->{$k} && $rm->{$k} =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
			}
			foreach my $v ( values %{$net} ) {
				next unless ref $v eq 'HASH' && defined $v->{'ip'} && $v->{'ip'} =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
				$peer_ips{ $v->{'ip'} } = 1;
			}
		}
		if (%peer_ips) {
			foreach my $d ( @{ &subs::db_select('devices')->hashes || [] } ) {
				next unless ref $d eq 'HASH' && defined $d->{'hostname'} && length $d->{'hostname'};
				my $addr = ref $d->{'address'} eq 'HASH' ? $d->{'address'} : (eval { decode_json($d->{'address'} // '') } || {});
				next unless ref $addr eq 'HASH';
				my $matches = 0;
				foreach my $nic ( values %{$addr} ) {
					next unless ref $nic eq 'HASH';
					$matches = 1 if defined $nic->{'ip'} && $peer_ips{ $nic->{'ip'} };
				}
				if ($matches) {
					my $h = lc($d->{'hostname'});
					$h =~ s/^\s+|\s+$//g;
					$peer_hosts{$h} = 1 if length $h;
				}
			}
		}
		my %peer_ids;
		foreach my $row ( @{ $ble || [] } ) {
			next unless ref $row eq 'HASH' && defined $row->{'id'} && length $row->{'id'};
			my $seen = $row->{'ble_seen'} // 0;
			next unless $seen =~ /^\d+$/ && $seen > 0 && ($now - $seen) <= $window;
			my $host = lc($row->{'hostname'} // '');
			$host =~ s/^\s+|\s+$//g;
			next unless length $host;
			$own_ids{ $row->{'id'} } = 1 if $mine{$host};
			$peer_ids{ $row->{'id'} } = 1 if $peer_hosts{$host};
		}
		$evidence{'ble'} = 1 if grep { $peer_ids{$_} } keys %own_ids;
	}
	# Two boards that hear each other over ESP-NOW are beside each other. A
	# manager has no ESP-NOW radio of its own, so the proof is the reporting
	# board: an anchor that is already in this place by LAN, chirp or Bluetooth
	# lends its direct ESP-NOW peer to us. `no_espnow` keeps that one hop from
	# recursing; a relayed or stale sighting is not evidence.
	if (!$opts->{'no_espnow'} && length $chip_id) {
		my $sightings = eval {
			&subs::espnow_peer_sightings({ now_ms => $now, embedded => $opts->{'embedded'} });
		} || [];
		foreach my $s ( @{ ref $sightings eq 'ARRAY' ? $sightings : [] } ) {
			next unless ref $s eq 'HASH';
			next unless ($s->{'peer'} // '') eq $chip_id;
			my $anchor = $s->{'anchor'} // '';
			next unless length $anchor && $anchor ne $chip_id;
			my $anchor_seen = &same_place_evidence({
				chip_id => $anchor,
				nics => $nics,
				now_ms => $now,
				chirp => $opts->{'chirp'},
				ble => $opts->{'ble'},
				embedded => $opts->{'embedded'},
				no_espnow => 1,
			});
			if (ref $anchor_seen eq 'ARRAY' && @{$anchor_seen}) {
				$evidence{'espnow'} = 1;
				last;
			}
		}
	}
	return [ sort keys %evidence ];
}

sub same_place_peer {
	my ($opts) = @_;
	my $seen = &same_place_evidence($opts);
	return (ref $seen eq 'ARRAY' && @{$seen}) ? 1 : 0;
}

sub navigation_share_fix {
	my $fix = shift || {};
	my $own_gps = eval { &subs::navigation_gps_present() } ? 1 : 0;
	my $deck_gps = (($fix->{'gps_source'} // '') eq 'teletype' && ($fix->{'provider'} // '') eq 'gps') ? 1 : 0;
	# A device without a real GPS has no place worth handing on; a fix fetched
	# from a T-Deck in this place carries gps_source=teletype and provider=gps.
	return unless $own_gps || $deck_gps;
	return unless defined $fix->{'latitude'} && $fix->{'latitude'} =~ /^-?\d+(?:\.\d+)?$/
		&& defined $fix->{'longitude'} && $fix->{'longitude'} =~ /^-?\d+(?:\.\d+)?$/;
	return unless abs($fix->{'latitude'}) <= 90 && abs($fix->{'longitude'}) <= 180;
	my $accuracy = $fix->{'accuracy'};
	$accuracy = '50.00' if $deck_gps && (!defined $accuracy || $accuracy !~ /^\d+(?:\.\d+)?$/);
	return unless defined $accuracy && $accuracy =~ /^\d+(?:\.\d+)?$/ && $accuracy < 200;
	my $phys = eval { &lan_physical_network() } || [];
	my @nics = @{$phys};
	# one handover for a burst of callbacks describing the same fix
	my $now = &subs::rightNow();
	our $navigation_share_at;
	return if $navigation_share_at && $now - $navigation_share_at < 3000;
	$navigation_share_at = $now;
	my $msg = {
		type => 'jawnos-nav',
		signatorial => &subs::signatorial_designer(),
		latitude => $fix->{'latitude'},
		longitude => $fix->{'longitude'},
		accuracy => $accuracy,
		timestamp => ($fix->{'timestamp'} || $now),
		ts => int(time()),
		nonce => &subs::random_string_creator(16),
	};
	$msg->{'gps_source'} = 'teletype' if $deck_gps;
	my $pub = &subs::peer_pubkey();
	$msg->{'pubkey'} = $pub if $pub;
	my $sig = &subs::peer_sign_blob(&subs::lan_presence_canonical($msg));
	$msg->{'sig'} = $sig if $sig;
	my $json = &subs::encode_json($msg);
	my @targets;
	my %seen_ip;
	foreach my $rm ( @{ &subs::db_select('remote_machines')->hashes || [] } ) {
		next unless ref $rm eq 'HASH';
		my $rsig = $rm->{'signatorial'} // '';
		next unless length $rsig && $rsig ne &subs::signatorial_designer();
		my $evidence = &same_place_evidence({ signatorial => $rsig, machine => $rm, now_ms => $now });
		next unless ref $evidence eq 'ARRAY' && @{$evidence};
		my @ips;
		my $add = sub {
			my ($ip) = @_;
			return unless defined $ip && $ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
			return unless &subs::ip_is_private($ip) && $ip !~ /^127\./;
			push @ips, $ip unless grep { $_ eq $ip } @ips;
		};
		$add->($rm->{'ip'});
		$add->($rm->{'tailnet_ip'});
		my $net = ref $rm->{'network'} eq 'HASH' ? $rm->{'network'} : (eval { decode_json($rm->{'network'} // '') } || {});
		if (ref $net eq 'HASH') {
			foreach my $k ( keys %{$net} ) {
				next if $k eq 'public_address' || !ref $net->{$k};
				$add->($net->{$k}->{'ip'});
			}
		}
		my ($lan_pick) = grep { &_same_place_lan_ip($_, \@nics) } @ips;
		my ($tail_pick) = grep { &_same_place_tailnet_ip($_) } @ips;
		my $target = defined $lan_pick ? $lan_pick : defined $tail_pick ? $tail_pick : $ips[0];
		next unless defined $target && !$seen_ip{$target}++;
		push @targets, $target;
	}
	require Socket;
	require IO::Socket::INET;
	my $sock = IO::Socket::INET->new(Proto => 'udp') or return;
	foreach my $target ( @targets ) {
		my $addr = Socket::pack_sockaddr_in(&lan_presence_port(), Socket::inet_aton($target));
		$sock->send($json, 0, $addr);
	}
	$sock->close;
	return 1;
}

# A fix arrived from a co-located handheld or machine. Record it as this
# machine's own current position, with the same hold the source gives its own
# fixes, but deliberately do not run navigation_automation: the appointment the
# visit belongs to is the source's to start, and starting a second one here is
# the duplicate this handover exists to avoid.
sub lan_navigation_accept {
	my ($msg, $peer_ip) = @_;
	return unless ref $msg eq 'HASH';
	return unless ($msg->{'type'} // '') eq 'jawnos-nav';
	my $sig = $msg->{'signatorial'} // '';
	return unless $sig && $sig ne &subs::signatorial_designer();
	my $ts = $msg->{'ts'} // 0;
	return unless $ts =~ /^\d+$/ && abs(time() - $ts) <= 600;
	return unless ($peer_ip // '') =~ /^\d{1,3}(\.\d{1,3}){3}$/;
	my $lat = $msg->{'latitude'} // '';
	my $lon = $msg->{'longitude'} // '';
	return unless $lat =~ /^-?\d+(?:\.\d+)?$/ && $lon =~ /^-?\d+(?:\.\d+)?$/;
	return unless abs($lat) <= 90 && abs($lon) <= 180;
	my $accuracy = $msg->{'accuracy'} // '';
	return unless $accuracy =~ /^\d+(?:\.\d+)?$/ && $accuracy < 200;
	# A handheld whose own GPS has answered keeps its own fix; a phone without
	# one may borrow a co-located phone's or deck's real fix.
	return if &subs::device_setter() eq 'mobile' && &subs::navigation_gps_present();
	my $rm = &subs::db_select('remote_machines', undef, { signatorial => $sig })->hashes->[0];
	return unless $rm;
	return unless &subs::lan_presence_verify($rm, $msg);
	my $now = &subs::rightNow();
	my $evidence = &same_place_evidence({ signatorial => $sig, machine => $rm, peer_ip => $peer_ip, now_ms => $now });
	return unless ref $evidence eq 'ARRAY' && @{$evidence};
	my $me = &subs::signatorial_designer();
	my $fix_time = ($msg->{'timestamp'} // '') =~ /^\d+$/ ? $msg->{'timestamp'} : $now;
	&subs::db_delete('continent', { type => 'temporary', signatorial => $me });
	&subs::db_insert('continent', {
		uuid => &subs::random_string_creator(31),
		type => 'temporary',
		app => '__president',
		signatorial => $me,
		latitude => $lat,
		longitude => $lon,
		accuracy => sprintf("%.2F", $accuracy),
		timestamp => $fix_time,
		server_time => $now,
		warranty => &subs::navigation_hold_warranty({ timestamp => $fix_time, server_time => $now }),
	});
	&subs::cache_delete({ app => 'travel', context => 'navigation_information', subcontext => $me });
	eval { &Websocket::send('tab', { console => &Websocket::console_command('startMenuRefresh')}) };
	our %navigation_share_seen;
	if (($navigation_share_seen{$sig} || 0) < $now - 300000) {
		$navigation_share_seen{$sig} = $now;
		eval { &subs::log_writer('navigation: borrowed a place from ' . substr($sig, 0, 8) . ' at ' . $peer_ip . ' (' . join(',', @{$evidence}) . ')') };
	}
	return 1;
}

# This machine's own current fix, used when a peer asks for it. A held fix from
# the last navigation run answers at once; when that is stale, ask the GPS with a
# short bound and fall back to the network provider, then to the last held fix.
# Read-only: the asking machine writes the place, and this one's own navigation
# keeps its cadence.
sub local_position {
	return {} unless &subs::device_setter() eq 'mobile';
	my $now = &subs::rightNow();
	my $me = &subs::signatorial_designer();
	# The house asks for the cached place, not a new fix: accept the last fix for
	# two navigation paces plus a little grace, then refuse rather than guess.
	my $hold = (&subs::navigation_interval() * 2 * 1000) + 120000;
	$hold = 5 * 60 * 1000 if $hold < 5 * 60 * 1000;
	$hold = 15 * 60 * 1000 if $hold > 15 * 60 * 1000;
	my $row = &subs::db_query('select * from continent where type = ? and signatorial = ? and latitude is not null and timestamp > ? order by server_time desc limit 1', 'temporary', $me, $now - $hold)->hashes->[0];
	if ($row && $row->{'latitude'} && &subs::navigation_gps_present()) {
		return { latitude => $row->{'latitude'}, longitude => $row->{'longitude'}, accuracy => $row->{'accuracy'}, timestamp => $row->{'timestamp'}, source => 'navigation', cached => 1 };
	}
	# The app's GPS service keeps the latest fix on disk. Answer from it without
	# waking anything, and without the network provider: a Wi-Fi guess is not a
	# place, however plausible its accuracy looks.
	my $loc = &subs::native_location({ max_age_ms => $hold });
	if ($loc) {
		&subs::navigation_gps_confirm('gps');
		return { latitude => $loc->{'latitude'}, longitude => $loc->{'longitude'}, accuracy => sprintf("%.2F", ($loc->{'accuracy'} || 0)), timestamp => $loc->{'time'} || $now, source => 'gps', cached => 1 };
	}
	# A phone whose service has not run yet may still answer one GPS request.
	my $j = &subs::device_call('location.current', { provider => 'gps', timeout_ms => 8000 }) || {};
	if (($j->{'provider'} || '') eq 'gps' && $j->{'latitude'} && ($j->{'elapsedMs'} || 1e9) <= $hold) {
		&subs::navigation_gps_confirm('gps');
		return { latitude => $j->{'latitude'}, longitude => $j->{'longitude'}, accuracy => sprintf("%.2F", ($j->{'accuracy'} || 0)), timestamp => $now, source => 'gps' };
	}
	return {} unless &subs::navigation_gps_present();
	$row = &subs::db_query('select * from continent where type = ? and signatorial = ? and latitude is not null and (warranty is null or warranty = ? or cast(warranty as integer) > cast(? as integer)) order by server_time desc limit 1', 'temporary', $me, '', $now)->hashes->[0];
	return {} unless $row && $row->{'latitude'};
	return { latitude => $row->{'latitude'}, longitude => $row->{'longitude'}, accuracy => $row->{'accuracy'}, timestamp => $row->{'timestamp'}, source => 'navigation', cached => 1 };
}

# The manual navigation button on a computer asks the devices that can actually
# see the sky: a teletype (the T-Deck serves /my_position on the LAN) and then
# any mobile peer on one of this machine's physical subnets. The peer route is
# signed and answers only a verified caller on the same subnet. Returns a fix
# hash, or an empty hash when nothing answers; the caller then falls back to the
# browser's own geolocation.
sub nearby_position {
	my $data = shift || {};
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my $tdeck = &embedded_location_grabber({ timestamp => $timestamp });
	if ($tdeck->{'latitude'}) {
		return {
			latitude => $tdeck->{'latitude'},
			longitude => $tdeck->{'longitude'},
			accuracy => $tdeck->{'accuracy'},
			timestamp => $timestamp,
			source => 'teletype',
		};
	}
	my @nics = @{ &lan_physical_network() };
	return {} unless @nics;
	my $targets = &lan_peer_targets(\@nics, 'mobile');
	return {} unless scalar @{$targets};
	foreach my $target ( @{$targets} ) {
		my $ua = Mojo::UserAgent->new();
		$ua->on(start => sub { my ($ua, $tx) = @_; &peer_sign_request($tx->req); });
		$ua = $ua->connect_timeout(1)->inactivity_timeout(4)->request_timeout(7);
		my $url = 'https://' . $target->{'ip'} . ':' . $target->{'port'} . '/manager/navigation/position?peer=yes&signatorial=' . &signatorial_designer();
		# The manager port a peer advertises carries the public/self-signed
		# certificate; its house-CA leaf is on the peer listener (port + 6). Take
		# that verified route when the leaf proves this address, and keep the
		# signed rail when it does not. The row is built from the target so the
		# decision stays on the LAN address this pass chose.
		my $row = { ip => $target->{'ip'}, port => $target->{'port'}, signatorial => $target->{'signatorial'} };
		my ($secure, $verified) = &subs::peer_secure_url($row, $url);
		if ($verified && &subs::peer_tls_verify($ua)) { $url = $secure }
		else { $ua->insecure(1) }
		my $res = eval { $ua->get($url)->result };
		next unless $res && $res->is_success;
		my $body = eval { decode_json($res->body) } || {};
		next unless ref $body eq 'HASH' && $body->{'latitude'} && $body->{'longitude'};
		return {
			latitude => $body->{'latitude'},
			longitude => $body->{'longitude'},
			accuracy => $body->{'accuracy'},
			timestamp => $body->{'timestamp'},
			source => ($body->{'source'} || 'peer'),
			signatorial => $target->{'signatorial'},
		};
	}
	return {};
}

# Wait out a quiet spell while keeping the supervisor's lease. A resident loop
# with a two-minute heartbeat (Process.pm's seed map) that blocks longer than
# that is expired and killed - "died without reporting" in manager.log - which is
# what happened to the presence listener on every quiet network.
sub lan_presence_wait {
	my ($seconds) = @_;
	my $until = time() + ($seconds || 0);
	do {
		&subs::subprocessor_heartbeat();
		my $left = $until - time();
		sleep($left > 10 ? 10 : $left) if $left > 0;
	} while (time() < $until);
	&subs::subprocessor_heartbeat();
}

sub lan_presence_listen {
	require Socket;
	require IO::Socket::INET;
	require IO::Select;
	while (1) {
		# A cloud server whose only address is public has no LAN to listen on;
		# do not open the port to the internet.
		my @lan_nics = @{ &lan_presence_network() };
		unless (@lan_nics) {
			&lan_presence_wait(60);
			next;
		}
		my $sock = IO::Socket::INET->new(
			LocalAddr => '0.0.0.0',
			LocalPort => &lan_presence_port(),
			Proto => 'udp',
			ReuseAddr => 1,
			Broadcast => 1,
		);
		unless ($sock) {
			&lan_presence_wait(10);
			next;
		}
				# A packet wakes a process. A peer that speaks ten times a second then
		# costs ten wakeups and ten decodes for state that only needs its newest
		# value. Let the datagrams queue for a second, then drain them and apply
		# one - the newest - per source: presence lands within a second, and the
		# loop wakes once a second instead of once a datagram.
		$sock->blocking(0);
		my $ready = IO::Select->new($sock);
		my $busy = 0;
		while (1) {
			# Idle: block on the socket, so the first datagram after a quiet
			# spell is applied at once. Busy: let a stream queue for a second
			# and apply only the newest per source.
			if ($busy) {
				sleep 1;
			}
			elsif (!$ready->can_read(15)) {
				&subs::subprocessor_heartbeat();
				next;
			}
			my %pending;
			while (1) {
				my $data = '';
				my $peer = recv($sock, $data, 4096, 0);
				last unless defined $peer;
				next unless length $data;
				my ($port, $iaddr) = Socket::sockaddr_in($peer);
				my $ip = $iaddr ? Socket::inet_ntoa($iaddr) : '';
				next unless $ip;
				# Keep the newest of each kind: a nav frame must not overwrite the
				# presence notice from the same address in the same pass.
				$pending{$ip}{$data =~ /"type"\s*:\s*"jawnos-nav"/ ? 'nav' : 'presence'} = $data;
			}
			$busy = scalar(keys %pending) ? 1 : 0;
			foreach my $ip (sort keys %pending) {
				foreach my $slot (sort keys %{$pending{$ip}}) {
					my $msg = eval { decode_json($pending{$ip}{$slot}) };
					next unless ref $msg eq 'HASH';
					# Navigation is a position stream; a house map does not need it
					# faster than every five seconds. Presence is state, and one
					# apply a second is enough.
					my $type = $msg->{'type'} // '';
					my $window = $type eq 'jawnos-nav' ? 5 : 1;
					next unless &lan_presence_due($ip . '|' . $type, time(), $window);
					&subs::subprocessor_heartbeat();
					if ($type eq 'jawnos-nav') {
						eval { &lan_navigation_accept($msg, $ip) };
						next;
					}
					eval { &lan_presence_accept($msg, $ip) };
				}
			}
			&subs::subprocessor_heartbeat();
		}
		close $sock;
		&lan_presence_wait(2);
	}
}

sub remote_machine_negotiator {
	my $data = shift;
	# A machine that keeps what it fetches has to give some of it back. The
	# sweep looks at the disk holding the person's files and, past the mark set
	# in Misc, removes the copies this machine pulled on demand, oldest first.
	# It runs before the card hold below, because a board that is not syncing
	# can still run out of room from what it already fetched.
	if (&subs::files_on_demand()) {
		my $swept = eval { &subs::files_pressure_sweep() };
		if (ref $swept eq 'HASH' && (($swept->{'removed'} // 0) > 0)) {
			&subs::log_writer('files on demand: removed ' . $swept->{'removed'}
				. ' fetched file(s), ' . ($swept->{'freed'} // 0) . ' bytes, the disk was past '
				. ($swept->{'mark'} // '') . '%');
		}
	}
	# A controller holds its automatic sync until its card is mounted. The card
	# is the archive, so a pull before it is ready writes the house's
	# appointments and files to the eMMC instead. The reason is logged once per
	# change; the two-minute slot still runs, it just has nothing to do. The
	# directory is this machine's own config.json value - the card the first
	# boot adopted - not the shared misc setting, which may name another
	# machine's drive.
	my $archive_dir = '';
	if (($device // '') eq 'controller') {
		my $cfg = eval { &subs::config_reader() } || {};
		$archive_dir = $cfg->{'archive_dir'} // '';
	}
	my $hold = &sync_auto_hold({ device => $device, archive_dir => $archive_dir });
	if (defined $hold && length $hold) {
		unless (defined $sync_auto_hold_logged && $sync_auto_hold_logged eq $hold) {
			&subs::log_writer('sync hold: ' . $hold . '; automatic sync waits for the card');
			$sync_auto_hold_logged = $hold;
		}
		return;
	}
	$sync_auto_hold_logged = '';
	$gb::suds = &suds_grabber();
	my $c = &subs::controller_builder();
	$c->session('gimme' => $data->{'gimme'});


	my $remote_connect_timer =  &subs::setting_grabber({ app => '__president', setting => 'remote_connect_timer' }) || 0;
	# A sync that dies mid-run leaves a marker behind. Its state is read in one
	# place (subs::remote_upgrade_lock_state): a live pid keeps the long bound,
	# because a 110k-row merge can outlast the old four-minute reap and clearing
	# it let a second pull start against the same peer; a claim whose fork never
	# ran expires on its own short bound; a dead owner is cleared at once.
	my $up_state = &subs::remote_upgrade_lock_state();
	if ($up_state->{'flag'} eq 'running' && !$up_state->{'busy'}) {
		&subs::log_writer('pull marker released: ' . $up_state->{'value'} . ' (' . int($up_state->{'age'} / 1000) . 's old)');
		&subs::setting_setter({ app => '__president', setting => 'remote_upgrade', value => '' });
		$up_state = &subs::remote_upgrade_lock_state();
	}
	my $bridled = $up_state->{'busy'} ? 1 : 0;
	# A pull job row can outlive the marker that owned it: a forked pull that dies
	# after clearing its marker (or before writing one) leaves a 'running' row that
	# nothing will ever finish, and the sync panel then reads as if a pull were
	# still in flight. When no pull owns the marker, no worker is pulling, so any
	# pull row still running is orphaned. Ten minutes keeps a pull that was just
	# started - and has not written its marker yet - from being cut short.
	if (!$bridled) {
		my $reaped = &subs::sync_jobs_reap(600000, 'pull', 'no pull owned it');
		$log->info('sync jobs reaped: ' . $reaped . ' pull job(s) with no owner') if $reaped;
	}
	if (!$bridled && $remote_connect_timer + 10000 < &subs::rightNow()) {
		&Manager::remote_machine_reconnector($c);
	}
	#&system_monitor({
	#	timeout => 'remote_machine_sync',
	#});
}

# Relay a request with no browser behind it. remote_relay_request reads the
# caller's request - its path, method and params - which a headless machine (the
# cloud, a utility job, a CLI) does not have; build a bare controller and hand it
# a synthesized request instead, so a server with no page can still hand a change
# on to its peers over exactly the rail the browser uses. $data:
#   path        => '/manager/...'           (required)
#   method      => 'post' | 'get'            (default post)
#   params      => { ... }                    (request params)
#   remote_uuid => a single target, else a flood to every reachable peer
#   extra       => extra_params for remote_relay_request (e.g. dissemination)
sub operator_door_push {
	# Hand a device's rotated Now Me row to the other House machines on this LAN.
	# A device that falls back probes them with this pair, so they must hold it
	# now; the durable digest is only a backstop for a machine that was away.
	# Each peer verifies the signed request (`/manager/operator_door`), so no
	# session cookie is needed. Bounded and synchronous: two LAN peers cost a
	# couple of seconds, and Now Me is a deliberate action.
	my ($edt, $chip_id, $value, $server_time, $device) = @_;
	return 0 unless $edt && $chip_id && defined $value && length $value;
	$server_time ||= &subs::rightNow();
	$device ||= &subs::device_setter();
	require Mojo::UserAgent;
	my $n = 0;
	foreach my $rm ( @{ &subs::db_select('remote_machines')->hashes } ) {
		next unless (($rm->{'connection'} // '') eq 'active');
		next unless $rm->{'pubkey'};
		# only a machine sharing this network can be a LAN fallback
		my $lan = &subs::peer_lan_address($rm, 1);
		next unless $lan && $lan->{'manager'};
		my $ua = Mojo::UserAgent->new(connect_timeout => 2, inactivity_timeout => 3);
		# The LAN manager carries the peer's public/self-signed certificate; its
		# house-CA leaf is on the peer listener (port + 6). Verify that listener
		# when it proves this address, and keep the signed LAN rail otherwise.
		my $land_row = { ip => $lan->{'ip'}, port => $lan->{'port'}, signatorial => $rm->{'signatorial'} };
		my $url = $lan->{'manager'} . '/manager/operator_door';
		my ($secure, $verified) = &subs::peer_secure_url($land_row, $url);
		if ($verified && &subs::peer_tls_verify($ua)) { $url = $secure }
		else { $ua->insecure(1) }
		$ua->on(start => sub { my ($ua, $tx) = @_; &subs::peer_sign_request($tx->req); });
		my $res = eval {
			$ua->post($url => form => {
				signatorial => &subs::signatorial_designer(),
				edt => $edt,
				chip_id => $chip_id,
				device => $device,
				server_time => $server_time,
				value => $value,
			})->result;
		};
		$n++ if $res && $res->is_success;
	}
	return $n;
}

sub relay_headless {
	my ($data) = @_;
	$data ||= {};
	my $path = $data->{'path'} || return;
	my $c = &subs::controller_builder();
	my $req = $c->req;
	$req->url->path($path);
	my $method = uc($data->{'method'} || 'POST');
	$req->method($method);
	my $params = { %{ $data->{'params'} || {} } };
	$params->{'remote_uuid'} = $data->{'remote_uuid'} if $data->{'remote_uuid'};
	if ($method eq 'GET') {
		# A GET route reads its pairs from the query; posting them as a form
		# body left a queued padlock/Go open with no target or mode.
		$req->url->query(Mojo::Parameters->new(%{$params}));
	}
	else {
		# Mojo::Message::body_params is a getter here: passing a Mojo::Parameters to
		# it does nothing, so every headless relay POST carried an empty body. Encode
		# the form into the request body so remote_relay_request parses it.
		$req->headers->content_type('application/x-www-form-urlencoded');
		$req->body(Mojo::Parameters->new(%{$params})->to_string);
	}
	return &subs::remote_relay_request($c, $data->{'extra'} || {});
}

# One drain at a time. The 60s utility and a reconnect-triggered drain can see
# the same item; without a claim both would send it. Best effort: a database
# error (a unit test with no row) lets the drain proceed, because a duplicate
# setting write is idempotent while a missed one is not. The lock expires on its
# own, so a process that dies mid-drain cannot wedge the queue.
sub _relay_queue_claim {
	my $now = &subs::rightNow();
	my $got = eval {
		my $q = &subs::db_query(
			'insert or ignore into cache (uuid, context, app, device, server_time, timestamp) values (?,?,?,?,?,?)',
			'relay_queue_lock', 'relay_queue_lock', '__president', &subs::device_setter(), $now, $now
		);
		my $fresh = ($q && $q->rows) ? 1 : 0;
		unless ($fresh) {
			my $row = &subs::db_query('select server_time from cache where uuid = ? and context = ?',
				'relay_queue_lock', 'relay_queue_lock')->hashes->[0];
			if (!$row || (($now - ($row->{'server_time'} || 0)) > 180000)) {
				&subs::db_update('cache', { server_time => $now, timestamp => $now },
					{ uuid => 'relay_queue_lock', context => 'relay_queue_lock' });
				$fresh = 1;
			}
		}
		$fresh;
	};
	return 1 unless defined $got;
	return $got ? 1 : 0;
}

sub _relay_queue_release {
	eval { &subs::db_delete('cache', { uuid => 'relay_queue_lock', context => 'relay_queue_lock' }) };
	return 1;
}

# A spoke that cannot reach the device a high-sensitivity change names hands the
# item to the hub, which holds it and retries until the device answers. The hub
# is the saved sync hub, else an active server row, else any server row. A
# server never hands its own queue on; the hub's copy is flagged `held` so it
# does not hand it on again. Returns 1 when the hub took it.
sub _relay_queue_hold_on_hub {
	my ($item) = @_;
	return 0 unless ref $item eq 'HASH' && $item->{'priority'} && !$item->{'held'};
	return 0 unless defined $item->{'remote_uuid'} && length $item->{'remote_uuid'};
	my $self = &subs::signatorial_designer() || '';
	return 0 unless length $self;
	# The server is the union; it never needs another machine to hold for it.
	return 0 if &subs::device_setter() eq 'server';
	my $rows = &subs::db_select('remote_machines')->hashes || [];
	my $saved = &subs::setting_grabber({ app => '__president', setting => 'sync_hub' }) || '';
	my ($hub) = length $saved
		? grep { ($_->{'signatorial'} || '') eq $saved } @{$rows}
		: ();
	unless ($hub) {
		($hub) = grep { ($_->{'device'} || '') eq 'server' && ($_->{'connection'} || '') eq 'active' } @{$rows};
	}
	unless ($hub) {
		($hub) = grep { ($_->{'device'} || '') eq 'server' } @{$rows};
	}
	return 0 unless $hub && ($hub->{'signatorial'} || '') ne $self;
	return 0 if ($item->{'remote_uuid'} // '') eq ($hub->{'uuid'} // '');
	my $hop = eval { &subs::remote_useragent_maker({ rm => $hub, signatorial => $hub->{'signatorial'} }) };
	return 0 unless ref $hop eq 'HASH' && $hop->{'ua'} && $hop->{'manager'};
	my %held = map { $_ => $item->{$_} } grep { defined $item->{$_} }
		qw(path method params remote_uuid signatorial key server_time extra);
	$held{'priority'} = 1;
	$held{'expect_json'} = 1;
	my $res = eval {
		$hop->{'ua'}->inactivity_timeout(6)->request_timeout(6)
			->post($hop->{'manager'} . '/manager/relay/hold' => form => {
				signatorial => $self,
				item => encode_json(\%held),
			})->result;
	};
	return 0 unless $res && $res->is_success;
	my $body = eval { decode_json $res->body } || {};
	return $body->{'ok'} ? 1 : 0;
}

# Leave a relay for the utility to drain. The queue is the headless rail: a
# watch press (or any job with no browser) can hand a change on and have it
# retried while the peer it names is away. A priority item is a high-sensitivity
# setting that must reach the peer the moment it returns, so it is held for a
# long bound instead of the headless thirty minutes. A newer change to the same
# setting supersedes the queued one: the peer receives the value the House holds
# now, not the value it had when it went away. Returns 1 when the item was queued.
sub remote_relay_queue_push {
	my ($item) = @_;
	return 0 unless ref $item eq 'HASH' && $item->{'path'};
	my $raw = &subs::setting_grabber({ app => '__president', setting => 'remote_relay_queue' });
	my $queue = eval { decode_json $raw } || [];
	$queue = [] unless ref $queue eq 'ARRAY';
	my $now = &subs::rightNow();
	my $copy = { %{$item} };
	$copy->{'attempts'} = 0 + ($copy->{'attempts'} || 0);
	$copy->{'queued_at'} = $now;
	$copy->{'queued_id'} ||= &subs::random_string_creator(20);
	if ($copy->{'priority'}) {
		# Thirty days: a device can be away for a weekend and still receive the
		# change the moment it is back.
		$copy->{'expires'} ||= $now + 30 * 24 * 60 * 60 * 1000;
	}
	else {
		$copy->{'expires'} ||= $now + 30 * 60 * 1000;
	}
	# Overwrite detection: the key names the setting and its identity
	# (uuid/number/app/device/target/name), so a second change to the same
	# setting replaces the queued copy instead of stacking behind it. A change
	# to a different setting (or a different number, session or machine) gets
	# its own item.
	if (defined $copy->{'key'} && length $copy->{'key'}) {
		my @kept;
		foreach my $old ( @{$queue} ) {
			if (ref $old eq 'HASH'
				&& ($old->{'key'} // '') eq $copy->{'key'}
				&& ($old->{'remote_uuid'} // '') eq ($copy->{'remote_uuid'} // '')
				&& ($old->{'signatorial'} // '') eq ($copy->{'signatorial'} // '')) {
				next;
			}
			push @kept, $old;
		}
		$queue = \@kept;
	}
	# A runaway producer must not grow the setting without bound. A priority
	# item is the last to go: it is the one that must survive an outage.
	if (scalar @{$queue} >= 200) {
		my $dropped = 0;
		for (my $i = 0; $i < scalar @{$queue}; $i++) {
			next if ref $queue->[$i] eq 'HASH' && $queue->[$i]->{'priority'};
			splice(@{$queue}, $i, 1);
			$dropped = 1;
			last;
		}
		shift @{$queue} unless $dropped;
	}
	push @{$queue}, $copy;
	&subs::setting_setter({ app => '__president', setting => 'remote_relay_queue', value => encode_json($queue) });
	return 1;
}

# Drain the headless relay queue: a JSON list of relay_headless calls left by a
# job or a CLI with no browser to drive. A targeted item that did not land is put
# back with its attempt count: a peer that is only briefly away is reached when
# it returns, and one that stays away expires (or stops after thirty tries for a
# headless item; a priority item is held for thirty days) instead of growing the
# queue forever. A broadcast is never retried - replaying a flood would run the
# movement everywhere twice. $opts:
#   only_uuid        drain just this peer's items (a device that just came back)
#   only_signatorial drain just this machine's items (resolved to its uuid)
#   priority_only    leave ordinary headless items for the 60s utility
# Items that are not selected are left exactly as they were.
sub remote_relay_queue_run {
	my ($opts) = @_;
	$opts ||= {};
	my $only_uuid = $opts->{'only_uuid'};
	my $only_sig = $opts->{'only_signatorial'};
	my $priority_only = $opts->{'priority_only'};
	# A per-peer drain is the moment the peer is known to be back (a tunnel
	# dial-in, an availability announce, a LAN beacon): drop the retry hold so
	# this drain can try it at once instead of waiting out the window it earned
	# while it was away.
	if (defined $only_sig && length $only_sig) {
		&subs::peer_retry_ok($only_sig);
	}
	elsif (defined $only_uuid && length $only_uuid) {
		my $row = &subs::db_query('select signatorial from remote_machines where uuid = ?', $only_uuid)->hashes->[0];
		&subs::peer_retry_ok($row->{'signatorial'}) if $row && ($row->{'signatorial'} // '') =~ /^[0-9a-f]{32}$/i;
	}
	my $raw = &subs::setting_grabber({ app => '__president', setting => 'remote_relay_queue' });
	my $queue = eval { decode_json $raw } || [];
	return 0 unless ref $queue eq 'ARRAY' && scalar @{$queue};
	return 0 unless &_relay_queue_claim();
	# Re-read under the claim: another drain may have delivered between the read
	# and the claim.
	$raw = &subs::setting_grabber({ app => '__president', setting => 'remote_relay_queue' });
	$queue = eval { decode_json $raw } || [];
	unless (ref $queue eq 'ARRAY' && scalar @{$queue}) {
		&_relay_queue_release();
		return 0;
	}
	my $now = &subs::rightNow();
	# A silence message or a /manager/reset movement (a music stop, an app
	# start) is a transient press, not a durable setting. A queued copy older
	# than the press window is a replay, and applying it hours later re-mutes a
	# house that already woke or stops something the person already stopped.
	# Retire it before selection so it is neither delivered nor queued again.
	my @kept;
	my $retired = 0;
	foreach my $item ( @{$queue} ) {
		my $path = (ref $item eq 'HASH') ? ($item->{'path'} // '') : '';
		if ($path eq '/manager/silence/peer' || $path eq '/manager/reset') {
			my $sent = $item->{'server_time'};
			$sent = $item->{'extra'}->{'server_time'}
				if (!defined $sent || !length $sent) && ref $item->{'extra'} eq 'HASH';
			$sent = $item->{'queued_at'} if (!defined $sent || !length $sent);
			if (defined $sent && $sent =~ /^\s*\d+\s*$/
				&& $now - (0 + $sent) > &subs::stale_action_ms()) {
				$retired = 1;
				next;
			}
		}
		push @kept, $item;
	}
	$queue = \@kept if $retired;
	my (@take, @untouched);
	foreach my $item ( @{$queue} ) {
		next unless ref $item eq 'HASH' && $item->{'path'};
		# Resolve the peer once: the backoff below and the signatorial filter
		# both need it, and a queued item may carry only its uuid.
		my $item_sig = $item->{'signatorial'} // '';
		if (!length $item_sig && defined $item->{'remote_uuid'} && length $item->{'remote_uuid'}) {
			my $row = &subs::db_query('select signatorial from remote_machines where uuid = ?',
				$item->{'remote_uuid'})->hashes->[0];
			$item_sig = $row->{'signatorial'} // '' if $row;
		}
		my $match = 1;
		$match = 0 if defined $only_uuid && length $only_uuid
			&& (($item->{'remote_uuid'} // '') ne $only_uuid);
		if (defined $only_sig && length $only_sig) {
			$match = 0 if $item_sig ne $only_sig;
		}
		$match = 0 if $priority_only && !$item->{'priority'};
		# A peer that failed moments ago is left for its window; the item is
		# not consumed or dropped, and a newer change to the same setting has
		# already replaced it by key. A targeted per-peer drain above cleared
		# the hold, so it is never skipped here.
		$match = 0 if length $item_sig
			&& !(defined $only_uuid && length $only_uuid)
			&& !(defined $only_sig && length $only_sig)
			&& &subs::peer_retry_blocked($item_sig);
		if ($match) { push @take, $item; }
		else { push @untouched, $item; }
	}
	unless (scalar @take) {
		if ($retired) {
			&subs::setting_setter({
				app => '__president',
				setting => 'remote_relay_queue',
				value => encode_json($queue),
			});
		}
		&_relay_queue_release();
		return 0;
	}
	# Persist the taken items (with the attempt bumped) beside the untouched ones
	# before sending, so a crash mid-drain cannot lose a priority change. A
	# re-delivery after such a crash is idempotent. Every item gets a stable id
	# so the final write can remove only what this drain handled and leave a
	# newer push that arrived while the send was in flight untouched.
	foreach my $item ( @untouched, @take ) {
		$item->{'queued_id'} ||= &subs::random_string_creator(20);
	}
	foreach my $item ( @take ) {
		$item->{'attempts'} = 0 + ($item->{'attempts'} || 0) + 1;
		$item->{'expires'} ||= $now + ($item->{'priority'} ? 30 * 24 * 60 * 60 * 1000 : 30 * 60 * 1000);
	}
	&subs::setting_setter({ app => '__president', setting => 'remote_relay_queue', value => encode_json([ @untouched, @take ]) });
	my (%delivered_id, %drop_id);
	my $n = 0;
	foreach my $item ( @take ) {
		my $id = $item->{'queued_id'};
		my $result;
		my $ran = eval { $result = &subs::relay_headless($item); 1 };
		my $delivered = 0;
		if ($ran) {
			if ($item->{'expect_json'}) {
				# /manager/reset answers JSON; an HTML body is the Gate page, so
				# the peer did not take the request.
				$delivered = (defined $result && $result =~ /^\s*\{/) ? 1 : 0;
			}
			elsif (defined $item->{'remote_uuid'} && length $item->{'remote_uuid'}) {
				# A targeted item with no JSON contract still had to answer; an
				# undef means no active row was found, so keep it.
				$delivered = defined $result ? 1 : 0;
			}
			else {
				# A broadcast has no per-peer answer to read; the attempt is all
				# the drain can report, and a flood is never replayed.
				$delivered = 1;
			}
		}
		if ($delivered) { $delivered_id{$id} = 1; $n++; next; }
		# A spoke that cannot reach the peer hands the item to the hub, which
		# holds it and retries. The origin drops its copy once the hub confirms,
		# because the hub's queue is durable and is the machine that can reach
		# the peer in a hub topology.
		if ($item->{'priority'} && !$item->{'held'}) {
			my $held = eval { &_relay_queue_hold_on_hub($item) };
			if ($held) {
				eval { &subs::log_writer('priority relay: held ' . ($item->{'key'} // '?') . ' on the hub'); };
				$drop_id{$id} = 1;
				next;
			}
		}
		if (!$item->{'remote_uuid'}) { $drop_id{$id} = 1; next; }
		if ($item->{'priority'}) {
			# Held for the peer; only the long bound retires it.
			$drop_id{$id} = 1 if $item->{'expires'} <= $now;
		}
		else {
			$drop_id{$id} = 1 if $item->{'attempts'} > 30 || $item->{'expires'} <= $now;
		}
	}
	# Re-read: a new change may have been pushed while the send was in flight.
	# That push already replaced (by key) the copy we took, so it must win; the
	# final write removes only the ids this drain delivered or retired.
	my $current_raw = &subs::setting_grabber({ app => '__president', setting => 'remote_relay_queue' });
	my $current = eval { decode_json $current_raw } || [];
	$current = [] unless ref $current eq 'ARRAY';
	my @final = grep {
		ref $_ eq 'HASH'
			&& !$delivered_id{ $_->{'queued_id'} // '' }
			&& !$drop_id{ $_->{'queued_id'} // '' }
	} @{$current};
	# A push that overwrote the whole queue (a rare race) must not lose an item
	# this drain still holds, unless a newer item for the same setting replaced
	# it.
	my %have = map { ($_->{'queued_id'} // '') => 1 } grep { ref $_ eq 'HASH' } @final;
	my %replaced = map {
		(($_->{'key'} // '') . '|' . ($_->{'remote_uuid'} // '') . '|' . ($_->{'signatorial'} // '')) => 1
	} grep { ref $_ eq 'HASH' } @final;
	foreach my $item ( @untouched, @take ) {
		my $id = $item->{'queued_id'};
		next if $delivered_id{$id} || $drop_id{$id} || $have{$id};
		my $sig = ($item->{'key'} // '') . '|' . ($item->{'remote_uuid'} // '') . '|' . ($item->{'signatorial'} // '');
		next if $replaced{$sig};
		push @final, $item;
		$have{$id} = 1;
	}
	# A no-op drain (nothing delivered, dropped, or pushed mid-flight) already
	# persisted the bumped attempts above; rewriting the whole queue again is
	# pure I/O. Only write when the queue really changed.
	my $queue_changed = ($n || scalar keys %drop_id) ? 1 : 0;
	unless ($queue_changed) {
		my %final_id = map { ($_->{'queued_id'} // '') => 1 } grep { ref $_ eq 'HASH' } @final;
		my %current_id = map { ($_->{'queued_id'} // '') => 1 } grep { ref $_ eq 'HASH' } @{$current};
		if (scalar(keys %final_id) != scalar(keys %current_id)) { $queue_changed = 1; }
		else {
			for my $id ( keys %final_id ) { $queue_changed = 1, last unless $current_id{$id}; }
			unless ($queue_changed) {
				for my $id ( keys %current_id ) { $queue_changed = 1, last unless $final_id{$id}; }
			}
		}
	}
	&subs::setting_setter({ app => '__president', setting => 'remote_relay_queue', value => encode_json(\@final) })
		if $queue_changed;
	&_relay_queue_release();
	return $n;
}

# The hub websocket endpoint a NAT'd peer dials out to. Preferred source is the
# hub's OWN manager URL from the handshake (e.g. https://thejunderground.com:45545),
# rewritten to wss -- so the peer dials the right host AND port instead of
# guessing from its own domain. config tunnel_hub overrides; the last resort is
# this machine's domain. The peer names itself with its own signatorial.
sub tunnel_hub_url {
	my ($manager, $ws_port) = @_;
	my $sig = &subs::signatorial_designer();
	my $hub;
	if ($config->{'tunnel_hub'}) {
		$hub = $config->{'tunnel_hub'};
	}
	elsif ($manager && $manager =~ m{^https?://}) {
		$hub = $manager;
		$hub =~ s{^http://}{ws://};
		$hub =~ s{^https://}{wss://};
		# the manager URL is only the base (e.g. wss://host:port), so drop a
		# trailing /manager if one is present and always point at the ws route.
		$hub =~ s{/manager/?$}{};
		$hub =~ s{/+$}{};
		# Bind the tunnel listeners on the hub's websocket server, not its main
		# server. The main server runs several prefork workers, and the hub's
		# listener table is per process: a redial could land in a worker that does
		# not know the peer's existing listeners and try to bind ports still held
		# by a sibling (EADDRINUSE). The websocket server runs a single worker, so
		# every session for a peer is retired and rebound in the same process.
		if (defined $ws_port && $ws_port =~ /^[0-9]+$/) {
			if (!($hub =~ s{:([0-9]+)$}{:$ws_port})) {
				$hub .= ':' . $ws_port;
			}
		}
	}
	else {
		$hub = 'wss://' . $config->{'domain'} . ($ws_port && $ws_port =~ /^[0-9]+$/ ? ':' . $ws_port : '');
	}
	# The data plane lives at a path, not at the bare host: a wss://host:port
	# dial with no path asks for `/`, where no websocket route exists, and the
	# holder just retries forever (the tunnels never stick). Normalise the path
	# last, so a config tunnel_hub that already names it is not doubled.
	$hub =~ s{/manager/tunnel/ws$}{};
	$hub =~ s{/+$}{};
	$hub .= '/manager/tunnel/ws';
	return $hub . (index($hub, '?') >= 0 ? '&' : '?') . 'signatorial=' . Mojo::Util::url_escape($sig);
}

# Run the peer half of the wss tunnel: dial the hub's manager and serve its
# `open` frames. $manager is the hub's manager URL from the handshake.
sub tunnel_wss_peer {
	my ($manager, $ws_port) = @_;
	my $sig = &subs::signatorial_designer();
	&Tunnel::peer_session(&subs::tunnel_hub_url($manager, $ws_port), { signatorial => $sig, sign => sub { &subs::peer_sign_request(@_) } });
	# peer_session is async and reconnects itself, so the loop has to run HERE or
	# the forked tunnel holder returns at once and the tunnel dies with it.
	Mojo::IOLoop->start;
}

sub tunnel_starter {
	my $data = shift;
	my $ip = $data->{'ip'};
	my $signatorial = $data->{'signatorial'};
	# A fresh batch supersedes any half-built one: a batch whose holder never came
	# up leaves 'connecting' rows that nothing reaps (tunnel_stopper only removes
	# active rows), so drop them here rather than let them pile up across dials.
	&subs::db_delete('tunnels', { signatorial => $signatorial, status => 'connecting' });
	my $rm = &subs::remote_useragent_maker({ signatorial => $signatorial });
	my $domain = $data->{'domain'} || $rm->{'domain'} || $rm->{'ip'};
	my $status = 'active';
	my $batch_uuid = &subs::random_string_creator(25);
	my $ports = {};
	foreach my $p ( @gb::ports ) {
		$ports->{$p} = $ENV{$p};
	}
	my $jports = encode_json $ports;
	my $url = $rm->{'manager'} . '/manager/configure/remote_machine/tunnel/request';
	my $form_data = {
		signatorial => &subs::signatorial_designer(),
		ports => $jports,
		status => $status,
		batch_uuid => $batch_uuid,
		domain => $domain
	};
#	&subs::tunnel_stopper({ signatorial => $signatorial });
	my $res = $rm->{'ua'}->post($url => form => $form_data)->result;

	my $port = $config->{'ssh_port'};
	if ($res->is_success) {
		if (eval { decode_json $res->body }) {
			my $rb = decode_json $res->body;
			# The tunnel data plane is the password-less websocket (tunnel.pl):
			# this device is the peer and dials the hub, which listens on the
			# reserved ports. One websocket carries every channel.
			my @batch_uuids;
			foreach my $r (@gb::ports ) {
				my $uuid = $rb->{$r}->{'reservation_uuid'} || &subs::random_string_creator(26);
				my $tunnel = {
					server_time => &subs::rightNow(),
					device => &subs::device_setter(),
					host => $config->{'domain'},
					timestamp => &subs::rightNow(),
					ip => $ip || $rm->{'ip'},
					domain => $domain,
					in_port => $rb->{$r}->{'source'},
					out_port => $rb->{$r}->{'dest'},
					name => $r,
					warranty => &subs::forever_warranty(),
					status => 'connecting',
					signatorial => $signatorial || $rm->{'signatorial'},
					uuid => $uuid,
					direction => 'in',
					batch_uuid => $batch_uuid
				};
				&subs::db_insert('tunnels', $tunnel);
				push @batch_uuids, $uuid;
				$tunnel->{'ip'} = $config->{'domain'};
				my $url = $rm->{'manager'} . '/manager/configure/remote_machine/tunnel/confirm';
				my $jtunnel = encode_json $tunnel;
				my $form_data = {
					signatorial => &subs::signatorial_designer(),
					tunnel => $jtunnel,
					status => $status,
					uuid => $uuid
				};
				$rm->{'ua'}->post($url => form => $form_data)->result;
			}
			# One holder holds the whole batch: hub_session reads this peer's
			# tunnels rows once, when the websocket arrives, and binds a listener
			# per row, so the peer dials a single connection after every port is
			# reserved and confirmed - one connection, all channels.
			my @uuids = @batch_uuids;
			my $pid;
			&subs::subprocessor(sub {
				$pid = $$;
				&subs::db_update('tunnels', { process_id => $pid, server_time => &subs::rightNow(), status => 'active' }, { uuid => $_ }) for @uuids;
				&subs::tunnel_wss_peer($rm->{'manager'}, $rm->{'ws_port'});
			}, { name => 'tunnel holder wss ' . scalar(@uuids) . ' ports', warranty => 'forever', fork => 1 });


		}
	}
	sleep 1;
	&Websocket::send('server', { console => &Websocket::console_command('tunnelLister')});
}

sub tunnel_stopper {
	my $data = shift;
	my $ip = $data->{'ip'};
	my $signatorial = $data->{'signatorial'};
	my $domain = $data->{'domain'};
	my $tunnels = &subs::db_select('tunnels', undef, { signatorial => $signatorial, status => 'active' })->hashes;
	my $rm = &subs::remote_useragent_maker({ signatorial => $signatorial });
	foreach my $tun ( @{$tunnels} ) {
		my $pid = $tun->{'process_id'};
		if (defined $pid && $pid =~ /^\d+$/ && $pid > 0) {
			# A pid is a number, and signal 0 asks the kernel whether it is alive.
			if (kill(0, $pid)) {
				kill('INT', $pid);
				waitpid($pid, 0);
			}
			my $url = $rm->{'manager'} . '/manager/configure/remote_machine/tunnel/close';
			$tun->{'status'} = 'closed';

			my $jtunnel = encode_json $tun;
			my $form_data = {
				signatorial => &subs::signatorial_designer(),
				tunnel => $jtunnel,
				status => $tun->{'status'}
			};
			my $res = $rm->{'ua'}->post($url => form => $form_data)->result;
			&subs::db_delete('tunnels', { uuid => $tun->{'uuid'}, signatorial => $tun->{'signatorial'} });
		} else {

		}
		&subs::db_delete('tunnels', { uuid => $tun->{'uuid'}, signatorial => $tun->{'signatorial'} });
	}
	my $c = &subs::controller_builder();
	my $tl = $c->render_to_string(template => 'configure/tunnel_list');
	&Websocket::send('server', { console => &Websocket::console_command('tunnelLister')});
}

1;
