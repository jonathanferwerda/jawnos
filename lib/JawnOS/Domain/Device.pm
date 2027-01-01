#!/usr/bin/perl
package subs;

# Device: extracted from subroutines.pl (package subs). Loaded on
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
our $database;
our $device;
our $gb;
our %m;

sub device_scan {
	my ($timestamp, $load_type, $ip_range) = @_;
	my (undef, $database) = &subs::database_grabber();
	my ($dev,$devices,@domains);
	my $user_agent = $gb::user_agent;
	my $server_time = &subs::rightNow();
	my $my_name = &subs::setting_grabber({ app => 'me', setting => 'my_name' });
	my $signatorial = &subs::signatorial_designer();
	my $chip_ids = [];
	$dev = &subs::db_select('devices');
	$devices = $dev->hashes;
	# A machine in the mesh is a device we know even when it is away right now,
	# so a scan keeps its last sighting rather than pruning it with the rest. The
	# address may be its own name, or any LAN address it last reported.
	my %known_machine_ip;
	foreach my $rm (@{ &subs::db_select('remote_machines')->hashes }) {
		$known_machine_ip{$rm->{'ip'}} = 1 if $rm->{'ip'};
		my $net = eval { decode_json $rm->{'network'} } || {};
		foreach my $rnic (keys %{$net}) {
			my $rip = $net->{$rnic}->{'ip'};
			$known_machine_ip{$rip} = 1 if $rip && $rip !~ /^127\./;
		}
	}
	my $ug    = Data::UUID->new;
	my $uuid = $ug->create_str();
	foreach my $d (@{$devices}) {
		if (scalar @{$devices} > 0) {
			$d->{'address'} = eval { return decode_json $d->{'address'} };
			if ($d->{'domain'} ne '') {
				push @domains, { 'domain' => $d->{'domain'} . ' lladdr ' . 'mac_ave', hostname => $d->{'hostname'} };
			}
		}
	}
	my $hostname = &subs::machine_hostname();
	my @me_device = grep { $_->{'hostname'} eq $hostname } @{$devices};
	my $uname = `uname -a`;
	chomp $uname;
	my $username = 'jawn';#`whoami`;
	chomp $username;

	my $name = &subs::setting_grabber({ app => 'me', setting => 'my_name' }) || $hostname;
	my $cpuinfo = `cat /proc/cpuinfo`;
	chomp $cpuinfo;
	require JawnOS::Platform::Net;
	my $address = JawnOS::Platform::Net::interfaces();
	my $count = {};
	my $home_ip;
	foreach my $nic ( sort keys %{$address} ) {
		my $entry = $address->{$nic};
		$entry->{'nic'} = $nic;
		$entry->{'gw'} = JawnOS::Platform::Net::gateway($nic);
		$entry->{'gw_mac'} = JawnOS::Platform::Net::gateway_mac($nic, $entry->{'gw'})
			if $device eq 'computer' && length($entry->{'gw'} || '');
		my @ifconfig_inet;
		push @ifconfig_inet,
			'inet ' . $entry->{'ip'}
			. (defined $entry->{'netmask'} ? ' netmask ' . $entry->{'netmask'} : '')
			. (defined $entry->{'broadcast'} ? ' broadcast ' . $entry->{'broadcast'} : '')
			if $entry->{'ip'};
		push @ifconfig_inet, 'inet6 ' . $entry->{'ip6'} if $entry->{'ip6'};
		foreach my $i (@ifconfig_inet) {
			my @inet = split " ", $i;
			if ($i =~ /inet /) {
				$address->{$nic}->{'ip'} = $inet[1];
				$address->{$nic}->{'port'} = $ENV{PORT_AHOY};
				$address->{$nic}->{'ws_port'} = $ENV{PORT_MSG};
				$address->{$nic}->{'alarm_port'} = $ENV{PORT_BELL};
				$address->{$nic}->{'arm_port'} = $ENV{PORT_ARM};
				$address->{$nic}->{'bestow_port'} = $ENV{PORT_BESTOW};
				$address->{$nic}->{'coms_port'} = $ENV{PORT_COMS};
				$address->{$nic}->{'dock_port'} = $ENV{PORT_DOCK};
				$address->{$nic}->{'manager'} = 'https://' . $inet[1] . ':' . $ENV{PORT_DOCK} .  '/manager';
				$address->{$nic}->{'netmask'} = $inet[3];
				$address->{$nic}->{'broadcast'} = $inet[5];

				# A device nobody here has talked to is missing from the ARP cache
				# the read below depends on, so on an explicit scan sweep this
				# network first and let the answers fill it in.
				&subnet_sweep($nic, $address->{$nic}->{'ip'}, $address->{$nic}->{'netmask'}) if $load_type eq 'scan';

				my @neighbours;
				my @neighbourinos;
				if ($load_type ne 'ping_scan') {
					@neighbourinos = @{ JawnOS::Platform::Net::neighbour_lines($nic) };
				}
				if ($ip_range) {
					# a host or range typed into the box is honoured even when the
					# neighbour table has entries: the device that pings but sleeps
					# its wifi (an esp32) is exactly the one missing from the table
					my $sip = $ip_range;
					$sip =~ s/[0-9]//gi;
					$home_ip = $address->{$nic}->{'ip'};
					my @home_ip = split '\.', $home_ip;
					my @csv = split ',', $ip_range;
					my @ip = split '\.', $ip_range;
					if (scalar @ip == 4) {
						if (&same_net_test($ip_range,$home_ip)) {
							push @neighbourinos, $ip_range . ' ' . &subs::random_string_creator(5);
						}
					}
					else {
						if (scalar @csv > 1) {
							foreach my $csv (@csv) {
								pop @home_ip;
								push @home_ip, $csv;
								push @neighbourinos, (join '.', @home_ip) . ' ' . &subs::random_string_creator(5);
							}
						}
						elsif ($sip eq '..' ) {
							my @sips = split '\.\.', $ip_range;

							foreach my $csv ( $sips[0] .. $sips[1] ) {
								pop @home_ip;
								push @home_ip, $csv;
								push @neighbourinos, (join '.', @home_ip ). ' ' . &subs::random_string_creator(5);
							}
						}
					}
				}
				foreach my $do ( @domains ) {
					push @neighbourinos, $do->{'domain'} if $do->{'hostname'} eq $hostname;
				}
				# `ip neigh` never lists the loopback interface's own address, and the
				# tunnels this server holds hang off exactly that 127.0.0.1 row below -
				# so on cloud no tunnelled machine ever showed at all. Put the row in:
				# it marks this machine, and every active tunnel becomes one of its
				# neighbours, reached on the hub-side port the tunnel reserved.
				if (&subs::device_setter() eq 'server'
					&& ($address->{$nic}->{'ip'} || '') eq '127.0.0.1'
					&& !grep { (split ' ', $_)[0] eq '127.0.0.1' } @neighbourinos) {
					push @neighbourinos, '127.0.0.1 ' . &subs::random_string_creator(5);
				}
				foreach my $m ( @neighbourinos ) {
					# `ip neigh show dev X` prints only `IP [lladdr MAC] STATE`, and a host
					# the sweep half-resolved reads INCOMPLETE (or FAILED/PROBE): it never
					# answered, so it is no device. Keep the resolved rows and the typed
					# host and self row, which carry no state word at all.
					next if $m =~ /\b(?:FAILED|INCOMPLETE|PROBE)\b/;
					my @l = (split " ", $m);
					# the sweep reports this machine among its own neighbours; the
					# loopback row below is the exception, it marks this machine on
					# purpose (and carries the tunnels)
					next if $l[0] && $l[0] ne '127.0.0.1' && $l[0] eq ($address->{$nic}->{'ip'} || '');
					my $n = {
						ip => $l[0],
						mac => $l[2] || &subs::random_string_creator(10),
						uuid => &subs::random_string_creator(25)
					};
					my $ping_ip = $n->{'ip'};
					# a sleeping esp32 can take a second to answer the first packet
					my $alive = '';
					if (&subs::peer_host_is_literal($ping_ip) && open(my $ping_fh, '-|', 'timeout', '1.2', 'ping', '-c', '1', '-W', '1', $ping_ip)) { local $/; $alive = <$ping_fh> // ''; close $ping_fh; }
					my $ip_addresses = [ ];
					if ($n->{'ip'} eq '127.0.0.1') {
						push @{$ip_addresses}, $n;
						if (&subs::device_setter() eq 'server') {
							my $tunnels = &subs::db_select('tunnels', undef, { status => 'active' })->hashes;
							my @batches;
							foreach my $tun ( @{$tunnels} ) {
								next unless $tun->{'name'} eq 'PORT_DOCK';
								next if grep { $_ eq $tun->{'batch_uuid'} } @batches;
								push @batches, $tun->{'batch_uuid'};
								push @{$ip_addresses}, {
									# the peer, not this hub: a hub-side row carries the peer's own
									# domain in `host` and this hub's in `domain`, so naming the
									# neighbour by `domain` listed the hub itself, once per
									# tunnelled machine, and every row collapsed together
									ip => ($tun->{'host'} || $tun->{'ip'} || $tun->{'domain'}),
									domain => ($tun->{'host'} || $tun->{'ip'} || $tun->{'domain'}),
									PORT_DOCK => $tun->{'in_port'},
									tunnel => 'yes',
									mac => &subs::random_string_creator(10),
									signatorial => $tun->{'signatorial'},
									uuid => &subs::random_string_creator(25)
								};


							}


						}
					}
					elsif ($n->{'ip'} =~ /127\.0\.0/) { next; }
					else { push @{$ip_addresses}, $n; }
					foreach my $n ( @{$ip_addresses} ) {
						if ( $n->{'ip'} && (($n->{'tunnel'} // '') eq 'yes' || $alive =~ /ttl/gi )) { #&& $n->{'ip'} ne $address->{$nic}->{'ip'}) {
							my $ua = Mojo::UserAgent->new();
							# A neighbour that is not JawnOS (a printer, an appliance the sweep
							# found) must not hold the scan for the full timeout: a LAN answer
							# is milliseconds, so a couple of seconds to connect and a short
							# inactivity window keep a sweep over a busy subnet quick, while a
							# real but busy peer still has room to answer.
							$ua->connect_timeout(2);
							$ua->inactivity_timeout(5);
							my $manager = ($n->{'tunnel'} // '') eq 'yes' ? 'https://127.0.0.1:' . ($n->{'PORT_DOCK'} || $ENV{PORT_DOCK}) .  '/manager'
								: 'https://' . $n->{'ip'} . ':' . ($n->{'PORT_DOCK'} || $ENV{PORT_DOCK}) .  '/manager';
							# The manager port (or the hub-side tunnel port that forwards to it)
							# carries the peer's public wildcard or generated local certificate;
							# the house-CA leaf is on the peer listener (port + 6), which this
							# scan does not dial. The signed gate request is the proof here.
							my $res = eval { $ua->insecure(1)->get($manager . '/gate?restore_list=' . $config->{'start_dir'} . '&neighbour=' . $hostname . '&my_name=' . $my_name . '&signatorial=' . $signatorial => {user_agent => $user_agent})->result };
							if (eval { $res->is_success }){
								if (eval { decode_json $res->body }) {
									my $rb = decode_json $res->body;
									$n->{'purpose'} = $rb->{'purpose'};
									$n->{'restore_list'} = encode_json $rb->{'restore_list'};
									$n->{'signatorial'} = $rb->{'signatorial'};
									$n->{'name'} = $rb->{'name'};
								}
								$n->{'manager'} = $manager;
							}
							else {
								my $manager = 'http://' . $n->{'ip'} . ':' . ($n->{'PORT_DOCK'} || $ENV{PORT_BOARD} || 3000) .  '/device_query';
								my $res = eval { $ua->get($manager) };
								if (eval { $res->result->body }) {
									if (eval { decode_json $res->result->body }) {
										my $rb = decode_json $res->result->body;
										$n->{'purpose'} = $rb->{'purpose'};
										$n->{'model'} = $rb->{'model'};
										$n->{'pins'} = $rb->{'pins'} if $rb->{'pins'};
										$n->{'name'} = $rb->{'name'} if $rb->{'name'};
										$n->{'chip_id'} = $rb->{'chip_id'};
										$n->{'mac_addresses'} = $rb->{'mac_addresses'};
										$n->{'mac'} = $rb->{'mac_addresses'}->{'base'};
										$n->{'service_uuid'} = $rb->{'SERVICE_UUID'} if $rb->{'SERVICE_UUID'};
										$n->{'characteristic_uuid_rx'} = $rb->{'CHARACTERISTIC_UUID_RX'} if $rb->{'CHARACTERISTIC_UUID_RX'};
										$n->{'characteristic_uuid_tx'} = $rb->{'CHARACTERISTIC_UUID_TX'} if $rb->{'CHARACTERISTIC_UUID_TX'};
										push @{$chip_ids}, { id => $n->{'chip_id'}, name => $n->{'name'}, purpose => $n->{'purpose'}, server_time => &subs::rightNow() };
									}
								}
								else {
									$n->{'purpose'} = 'hmmm';
								}
							}
						}
						foreach my $d (@{$devices}) {
							foreach my $a (keys %{$d->{'address'}} ) {
								foreach my $g (grep { ($_->{'ip'} // '') eq ($n->{'ip'} // '') || ($_->{'ip_address'} // '') eq ($n->{'ip'} // '') } @{$d->{'address'}->{$a}->{'neigh'}} ) {
									$g->{'ip'} =~ /([0-9]+)$/gi;
									my $last_d = $1;
									$n->{'ip'} =~ /([0-9]+)$/gi;
									my $last_n = $1;
									$n->{'fqdn'} = $g->{'fqdn'};
									$n->{'mac'} = $g->{'mac'} || $n->{'mac'};
									$n->{'ip_address'} = $g->{'ip_address'};
									# a device that does not answer the query is marked
									# 'hmmm'; a purpose a person set earlier beats that
									# placeholder, so a printer stays the printer
									if ($g->{'purpose'} && (!$n->{'purpose'} || $n->{'purpose'} eq 'hmmm')) {
										$n->{'purpose'} = $g->{'purpose'};
									}
									if (($g->{'locked'} // '') eq 'yes') {
										$g->{'uuid'} = $n->{'uuid'} unless $g->{'uuid'};
										$n = $g;
									}
								}
							}
						}
						push @neighbours, $n;
					}


				}
				foreach my $n ( @neighbours ) {
					@{$address->{$nic}->{'neigh'}} = grep { $_->{'ip'} ne $n->{'ip'} } @{$address->{$nic}->{'neigh'}};
					push @{$address->{$nic}->{'neigh'}}, $n;
				}
				# One row per address: the typed host and the neighbour table can name
				# the same device, and the scan rendered it twice (2026-10-09). The
				# richer row wins -- the one the device itself answered.
				my %neigh_seen;
				my @neigh_deduped;
				foreach my $n ( @neighbours ) {
					my $neigh_ip = $n->{'ip'};
					if (my $had = $neigh_seen{$neigh_ip}) {
						foreach my $f ( qw/chip_id purpose name model mac mac_addresses uuid fqdn/ ) {
							$had->{$f} = $n->{$f} if $n->{$f} && !$had->{$f};
						}
						next;
					}
					$neigh_seen{$neigh_ip} = $n;
					push @neigh_deduped, $n;
				}
				@neighbours = @neigh_deduped;
				@{$address->{$nic}->{'neigh'}} = @neighbours;

			}
			if ($i =~ /inet6 /) {
				$address->{$nic}->{'ip6'} = $inet[1];
			}
		}
		#here

		foreach my $d (@{$devices}) {
			foreach my $a (keys %{$d->{'address'}} ) {
				if ($d->{'address'}->{$nic}->{'neigh'} && $a eq $nic) {
					foreach my $rd ( @{$d->{'address'}->{$nic}->{'neigh'}} ) {
						# A device we have a reason to keep stays on the list even when this
						# scan did not see it: one the person locked, a machine in the mesh
						# (a remote_machine, or anything that named itself with a signatorial),
						# or one the person gave a real purpose. Everything else is a passing
						# sighting and is pruned.
						my $known = (($rd->{'locked'} || '') eq 'yes')
							|| $rd->{'signatorial'}
							|| $known_machine_ip{$rd->{'ip'}}
							|| ((($rd->{'purpose'} || '') ne '') && $rd->{'purpose'} ne 'hmmm');
						next unless $known;
						if (($rd->{'locked'} || '') eq 'yes') {
							# a locked device: its stored row wins outright
							@{$address->{$nic}->{'neigh'}} = grep { $_->{'ip'} ne $rd->{'ip'} } @{$address->{$nic}->{'neigh'}};
							push @{$address->{$nic}->{'neigh'}}, $rd;
						}
						elsif (!grep { $_->{'ip'} eq $rd->{'ip'} } @{$address->{$nic}->{'neigh'}}) {
							# a known device that is away just now: keep its last sighting
							push @{$address->{$nic}->{'neigh'}}, $rd;
						}
						push @{$chip_ids}, { id => $rd->{'chip_id'}, name => $rd->{'name'}, purpose => $rd->{'purpose'}, server_time => &subs::rightNow() } if $rd->{'chip_id'};
					}
				}
			}
		}
	}

	# mDNS names what the neighbour read cannot: a JawnOS device on _jawnos._tcp
	# says its purpose, model and abilities, and a printer says it is a printer,
	# so the devices answer for themselves the moment they join the network.
	&mdns_merge_address($address) if $load_type eq 'scan';

	my $json_address = encode_json $address;

	my @my_device = grep { ($_->{'hostname'} && $_->{'hostname'} eq $hostname) } @{$devices};
	my $president = $database;


	# A plain read of $my_device[0]->{...} autovivifies that slot, so an
	# empty match would become a one-element array and send the branch below
	# into an update against a row that is not there (a phone with no self
	# row yet). Keep the read guarded so "no row" stays empty and the insert
	# branch can create it.
	my $oldjchips = @my_device ? $my_device[0]->{'chip_ids'} : undef;
	my $oldchips = eval { return decode_json $oldjchips } || [];
	if (scalar @{$oldchips} > 0) {
		foreach my $ci ( @{$oldchips} ) {
			push @{$chip_ids}, $ci unless grep { $_->{'id'} eq $ci->{'id'} } @{$chip_ids};
		}
	}
	my $jchips = encode_json $chip_ids;
	my $me = {
		timestamp => $timestamp,
		hostname => $hostname,
		uname => $uname,
		address => $json_address,
		protocol => 'https',
		port => $ENV{PORT_AHOY},
		server_time => $server_time,
		president => $president,
		uuid => $uuid,
		chip_ids => $jchips
	};
	if (scalar @my_device == 0 || scalar @{$devices} == 0) {
		&subs::db_insert('devices', $me);
	}
	else {
		&subs::db_update('devices', { chip_ids => $jchips, address => $json_address, timestamp => $timestamp }, { hostname => $hostname });
	}
}

# This machine's own row in `devices`, created without a browser. The one Scan
# that used to build it runs in Configure -> Dev, so a headless server never had
# a self row - and with no row this hub has no `address` map at all, so the
# tunnels it holds can never be listed as its own neighbours (tunnel_checker
# hangs them off that row; device_scan is otherwise the only writer). Built from
# the same interface report device_scan writes, so the two agree on shape. Cheap
# when the row already exists (one select), so a per-tick caller is fine.
# The self row is written by device_scan, which only runs on a real scan. A
# phone or tablet that never presses Scan therefore kept the address map it
# had (often `{}`) and peers could not learn its LAN address. Every
# device_lister pass refreshes it from the interface report, and only when the
# interface/address signature moved.
sub refresh_self_address {
	my $hostname = &subs::machine_hostname();
	return 0 unless length $hostname;
	my $address = &subs::network_interface_reporter();
	return 0 unless $address && scalar keys %{$address};
	my $want = &address_signature($address);
	my $rows = &subs::db_select('devices', undef, { hostname => $hostname })->hashes;
	return 0 unless $rows && scalar @{$rows};
	my $changed = 0;
	foreach my $row (@{$rows}) {
		my $old = eval { decode_json( $row->{'address'} || '{}' ) } || {};
		next if &address_signature($old) eq $want;
		&subs::db_update(
			'devices',
			{
				address     => encode_json($address),
				timestamp   => &subs::rightNow(),
				server_time => &subs::rightNow(),
			},
			{ uuid => $row->{'uuid'} },
		);
		$changed++;
	}
	return $changed;
}

sub ensure_self_device {
	my $hostname = &subs::machine_hostname();
	# A blank or loopback hostname is no name to file a machine under (and would
	# make a second, shadow self row on a phone); leave those alone.
	return undef if !$hostname || $hostname eq 'localhost';
	my $existing = &subs::db_select('devices', undef, { hostname => $hostname })->hashes->[0];
	return $existing if $existing;
	my $address = &subs::network_interface_reporter();
	return undef unless $address && scalar keys %{$address};
	my $uname = `uname -a`;
	chomp $uname;
	my (undef, $database) = &subs::database_grabber();
	&subs::db_insert('devices', {
		timestamp => &subs::rightNow(),
		hostname => $hostname,
		uname => $uname,
		address => encode_json($address),
		protocol => 'https',
		port => $ENV{PORT_AHOY},
		server_time => &subs::rightNow(),
		president => $database,
		uuid => &subs::random_string_creator(25),
		chip_ids => '[]',
	});
	&subs::log_writer('self device row created for ' . $hostname);
	return &subs::db_select('devices', undef, { hostname => $hostname })->hashes->[0];
}

sub machine_name_for_ip {
	# The name of the machine behind an address, for a panel that has to say what
	# a device is connected to without the person remembering. Every machine's
	# own row carries its hostname and an address map (one entry per NIC), so a
	# match is exact; an address nobody claims comes back as itself, which is
	# still better than an empty line.
	my ($ip) = @_;
	return '' unless defined $ip && $ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
	foreach my $d ( @{ &db_select('devices')->hashes } ) {
		my $address = eval { decode_json($d->{'address'} || '') } || {};
		next unless ref $address eq 'HASH';
		foreach my $nic ( keys %{$address} ) {
			my $a = $address->{$nic};
			next unless ref $a eq 'HASH';
			return $d->{'hostname'} if ($a->{'ip'} || '') eq $ip && $d->{'hostname'};
		}
	}
	return $ip;
}

# --- lost/stolen device shun (jawnql slice 12, job 00000717) -----------------
# Reversible house-wide "do not serve this identity" flag. Unlike
# device_forget (the destructive revoke), a shun keeps a lost device's pairing
# and keys for its return, stops sync/peer/ticket/hub service for a lost or
# stolen identity, and clears only with a fresh security proof. Stored as a
# synced settings row (app __president, setting device_shun, device = paired
# uuid) so it propagates and reconciles by the normal settings LWW/server_time
# merge. Sync/jawnqld/key-share/websocket authorities call
# device_identity_shunned(); the Configure/security controllers own routes.

# Strong persistent identity keys only: signatorial, paired/remote/machine
# uuid and mac. Hostname/ip are mutable and shared, so they are stored for
# display/forensics but never used as the blocking match key.
sub _device_shun_id_keys {
    my ($bag) = @_;
    my %k;
    return \%k unless ref $bag eq 'HASH';
    for my $v (
        $bag->{'signatorial'}, $bag->{'uuid'}, $bag->{'paired_uuid'},
        $bag->{'peer_uuid'}, $bag->{'machine_uuid'}, $bag->{'mac'},
    ) {
        next unless defined $v;
        $v = "$v";
        next unless length $v;
        $k{ lc $v } = 1;
    }
    return \%k;
}

sub _device_shun_decode_row {
    my ($row) = @_;
    return undef unless ref $row eq 'HASH';
    my $rec = eval { decode_json($row->{'value'} // '') };
    return undef unless ref $rec eq 'HASH';
    $rec->{'_server_time'} = $row->{'server_time'} if defined $row->{'server_time'};
    $rec->{'_device'} = $row->{'device'} if defined $row->{'device'};
    return $rec;
}

# Every device_shun settings row, newest server_time first.
sub device_shun_rows {
    my $rows = eval { &subs::db_select('settings', undef, {
        app => '__president', setting => 'device_shun',
    })->hashes } || [];
    my @rows = grep { ref $_ eq 'HASH' } @{$rows};
    @rows = sort { ($b->{'server_time'} || 0) <=> ($a->{'server_time'} || 0) } @rows;
    return \@rows;
}

# Active shun records (state lost/stolen, not cleared, unexpired).
sub device_shun_list {
    my ($opt) = @_;
    $opt = {} unless ref $opt eq 'HASH';
    my $now = $opt->{'now'} || &subs::rightNow();
    my @active;
    for my $row (@{ &device_shun_rows() }) {
        my $rec = &_device_shun_decode_row($row) or next;
        my $state = $rec->{'state'} // '';
        next unless $state eq 'lost' || $state eq 'stolen';
        next if ($rec->{'cleared_at'} || 0) > 0;
        my $exp = $rec->{'expires_at'};
        next if defined $exp && "$exp" =~ /^\d+$/ && $exp > 0 && $now > $exp;
        push @active, $rec;
    }
    return \@active;
}

# Authority: return the active shun record matching any supplied strong
# identity (signatorial, uuid/paired_uuid/peer_uuid/machine_uuid, mac), or undef.
sub device_identity_shunned {
    my (%id) = @_;
    my $q = &_device_shun_id_keys(\%id);
    return undef unless %{$q};
    for my $rec (@{ &device_shun_list() }) {
        my $idbag = {
            %{$rec},
            (ref $rec->{'identities'} eq 'HASH' ? %{$rec->{'identities'}} : ()),
        };
        my $keys = &_device_shun_id_keys($idbag);
        for my $k (keys %{$q}) {
            return $rec if $keys->{$k};
        }
    }
    return undef;
}

# Report a device lost or stolen. $opt: state, paired_uuid/signatorial/uuid and
# peer/machine identity, hostname/fqdn/mac/ip, reason, actor/actor_name/source,
# optional expires_at. Writes the reversible record + audit. Stolen only offers
# revoke/rotation in the UI; this never destroys pairing or keys itself.
sub device_shun_set {
    my ($opt) = @_;
    $opt = {} unless ref $opt eq 'HASH';
    my $state = lc($opt->{'state'} // 'lost');
    $state = 'lost' unless $state eq 'lost' || $state eq 'stolen';
    my $now = &subs::rightNow();

    my $paired_uuid = $opt->{'paired_uuid'} // $opt->{'uuid'} // '';
    my $sig = $opt->{'signatorial'} // '';
    my $idbag = {
        paired_uuid  => $paired_uuid,
        signatorial  => $sig,
        peer_uuid    => $opt->{'peer_uuid'} // $opt->{'uuid'},
        machine_uuid => $opt->{'machine_uuid'},
        hostname     => $opt->{'hostname'},
        fqdn         => $opt->{'fqdn'},
        mac          => $opt->{'mac'},
        ip           => $opt->{'ip'},
    };

    my $wanted_keys = &_device_shun_id_keys($idbag);
    my ($existing, $existing_row);
    for my $row (@{ &device_shun_rows() }) {
        my $rec = &_device_shun_decode_row($row) or next;
        my $rec_bag = { %{$rec}, (ref $rec->{'identities'} eq 'HASH' ? %{$rec->{'identities'}} : ()) };
        my $rec_keys = &_device_shun_id_keys($rec_bag);
        my $same = 0;
        for my $k (keys %{$wanted_keys}) { $same = 1 if $rec_keys->{$k}; }
        if ($same) { $existing = $rec; $existing_row = $row; last; }
    }
    if ($existing) {
        $paired_uuid = $existing->{'paired_uuid'} if !length($paired_uuid) && length($existing->{'paired_uuid'} // '');
        $sig = $existing->{'signatorial'} if !length($sig) && length($existing->{'signatorial'} // '');
        if (ref $existing->{'identities'} eq 'HASH') {
            for my $k (keys %{$existing->{'identities'}}) {
                my $v = $existing->{'identities'}->{$k};
                next unless defined $v && length "$v";
                $idbag->{$k} = $v unless defined $idbag->{$k} && length "$idbag->{$k}";
            }
        }
    }

    my $revision = ($existing ? ($existing->{'revision'} || 0) : 0) + 1;
    my $created_at = ($existing && $existing->{'created_at'}) ? $existing->{'created_at'} : $now;
    my $rec = {
        state       => $state,
        paired_uuid => $paired_uuid,
        signatorial => $sig,
        identities  => $idbag,
        reason      => substr($opt->{'reason'} // $opt->{'note'} // '', 0, 500),
        actor       => $opt->{'actor'} // '',
        actor_name  => $opt->{'actor_name'} // '',
        source      => $opt->{'source'} // 'configure',
        expires_at  => $opt->{'expires_at'} || undef,
        created_at  => $created_at,
        updated_at  => $now,
        revision    => $revision,
    };
    my $value = encode_json($rec);
    my $device_key = length($paired_uuid)
        ? $paired_uuid
        : ($sig ? lc($sig) : &subs::random_string_creator(20));

    if ($existing_row) {
        &subs::db_update('settings',
            { value => $value, server_time => $now, timestamp => $now },
            { app => '__president', setting => 'device_shun', device => $existing_row->{'device'} });
    } else {
        &subs::db_insert('settings', {
            app => '__president', setting => 'device_shun', device => $device_key,
            value => $value, timestamp => $now, server_time => $now,
        });
    }

    &subs::log_writer('device shun set: state=' . $state
        . ' paired=' . substr("$paired_uuid", 0, 12)
        . ' sig=' . substr(lc("$sig"), 0, 8)
        . ' rev=' . $revision
        . ' actor=' . ($rec->{'actor_name'} || $rec->{'actor'} || '?')
        . ($rec->{'expires_at'} ? ' expires=' . $rec->{'expires_at'} : ''));

    eval { &device_shun_export_file(); };

    return { ok => 1, state => $state, paired_uuid => $paired_uuid, revision => $revision, record => $rec };
}

# Clear a shun after a fresh security proof. $opt: proof (controller sets this
# only after security_action_open), actor_person/actor_name, actor_device_uuid,
# and the device identities. A shunned device cannot clear its own shun.
sub device_shun_clear {
    my ($opt) = @_;
    $opt = {} unless ref $opt eq 'HASH';
    my $now = &subs::rightNow();

    unless ($opt->{'proof'}) {
        return { ok => 0, error => 'security confirmation required', need_biometric => 1 };
    }
    my $actor_person = $opt->{'actor_person'} // $opt->{'actor'} // '';
    unless (length $actor_person) {
        return { ok => 0, error => 'a signed-in person is required to clear a shun' };
    }

    my $q = &_device_shun_id_keys({
        paired_uuid  => $opt->{'paired_uuid'},
        signatorial  => $opt->{'signatorial'},
        uuid         => $opt->{'uuid'},
        peer_uuid    => $opt->{'peer_uuid'},
        machine_uuid => $opt->{'machine_uuid'},
        mac          => $opt->{'mac'},
    });

    my ($rec, $row);
    for my $r (@{ &device_shun_rows() }) {
        my $cand = &_device_shun_decode_row($r) or next;
        next unless ($cand->{'state'} // '') =~ /^(lost|stolen)$/;
        my $idbag = {
            %{$cand},
            (ref $cand->{'identities'} eq 'HASH' ? %{$cand->{'identities'}} : ()),
        };
        my $keys = &_device_shun_id_keys($idbag);
        my $match = 0;
        for my $k (keys %{$q}) {
            if ($keys->{$k}) { $match = 1; last; }
        }
        if ($match) { $rec = $cand; $row = $r; last; }
    }
    unless ($rec && $row) {
        return { ok => 0, error => 'no active shun for that device' };
    }

    my $self_uuid = $opt->{'actor_device_uuid'} // '';
    if (length $self_uuid) {
        my $idbag = {
            %{$rec},
            (ref $rec->{'identities'} eq 'HASH' ? %{$rec->{'identities'}} : ()),
        };
        my $keys = &_device_shun_id_keys($idbag);
        if ($keys->{ lc $self_uuid }) {
            return { ok => 0, error => 'a shunned device cannot clear its own shun' };
        }
    }

    $rec->{'state'} = 'cleared';
    $rec->{'cleared_at'} = $now;
    $rec->{'cleared_by'} = $actor_person;
    $rec->{'cleared_by_name'} = $opt->{'actor_name'} // '';
    $rec->{'updated_at'} = $now;
    $rec->{'revision'} = ($rec->{'revision'} || 0) + 1;

    my $value = encode_json($rec);
    &subs::db_update('settings',
        { value => $value, server_time => $now, timestamp => $now },
        { app => '__president', setting => 'device_shun', device => $row->{'device'} });

    &subs::log_writer('device shun clear: paired=' . substr(($rec->{'paired_uuid'} // ''), 0, 12)
        . ' sig=' . substr(lc($rec->{'signatorial'} // ''), 0, 8)
        . ' by=' . ($opt->{'actor_name'} || $actor_person)
        . ' rev=' . $rec->{'revision'});

    eval { &device_shun_export_file(); };

    return { ok => 1, cleared => 1, paired_uuid => $rec->{'paired_uuid'}, record => $rec };
}

# jawnqld peer enforcement (jawnql-service v0.1.7945+) reads a snapshot of
# active shun identities from --shun-file and refuses a shunned peer with
# SVC_SHUNNED before the handler runs. This is the Perl-side writer for that
# file. The House authority stays the shunned settings rows and
# device_identity_shunned(); the snapshot is a derived, best-effort cache:
# a missing file is jawnqld fail-open (no shuns) and a write error is logged
# but never propagates into a set/clear.
sub device_shun_state_path {
    my $base = $ENV{'XDG_STATE_HOME'};
    if (!defined $base || !length $base) {
        $base = ($ENV{'HOME'} // '') . '/.local/state';
    }
    $base =~ s{/+$}{};
    return $base . '/jawnos/device_shun.list';
}

sub device_shun_export_file {
    my ($path) = @_;
    $path = &device_shun_state_path() unless defined $path && length $path;

    my @fields = qw(signatorial paired_uuid peer_uuid machine_uuid uuid mac);
    my (%seen, @values);
    for my $rec (@{ &device_shun_list() || [] }) {
        next unless ref $rec eq 'HASH';
        my $bag = {
            %{$rec},
            (ref $rec->{'identities'} eq 'HASH' ? %{$rec->{'identities'}} : ()),
        };
        for my $f (@fields) {
            my $v = $bag->{$f};
            next unless defined $v;
            $v = "$v";
            $v =~ s/^\s+|\s+$//g;
            next unless length $v;
            next if $seen{ lc $v }++;
            push @values, $v;
        }
    }

    my $now = &subs::rightNow();
    my $out = "# jawnos device shun snapshot (jawnql slice 12 / job 00000717)\n";
    $out .= "# generated $now; one active strong identity per line; case-insensitive;\n";
    $out .= "# consumed by jawnqld --shun-file (SVC_SHUNNED). Do not edit by hand.\n";
    $out .= join("\n", @values) . "\n";

    my ($ok, $err);
    eval {
        require File::Path;
        my $dir = $path;
        $dir =~ s{/[^/]*$}{};
        File::Path::make_path($dir) if length $dir && !-d $dir;
        my $tmp = "$path.tmp.$$";
        open(my $fh, '>:encoding(UTF-8)', $tmp) or die "open $tmp: $!";
        print {$fh} $out or die "write $tmp: $!";
        close($fh) or die "close $tmp: $!";
        rename($tmp, $path) or die "rename $tmp -> $path: $!";
        $ok = 1;
    };
    if (!$ok || $@) {
        $err = $@ ? "$@" : 'unknown export error';
        &subs::log_writer('device shun export failed: ' . $err);
        return { ok => 0, error => 'export failed', path => $path };
    }

    &subs::log_writer('device shun export: ' . scalar(@values)
        . ' identit' . (@values == 1 ? 'y' : 'ies') . ' -> ' . $path);
    return { ok => 1, path => $path, count => scalar(@values), bytes => length($out) };
}

# Forget one machine: its access, roster row (with a tombstone), target maps,
# relay queue and terminal history, presence/mirror entries, peer cache,
# pending requests and own app tickets. Appointments, notes, files and messages
# stay: removal is access, not data.
# $opt: signatorial, uuid, paired_uuid, hostname, fqdn, ip, ips => [], mac,
#       presence_uuid, neighbour_uuid, source.
sub device_forget {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';

	my %id;
	my $add = sub {
		for my $v (@_) {
			next unless defined $v;
			$v = "$v";
			next unless length $v;
			$id{ lc $v } = 1;
		}
	};
	$add->($opt->{'signatorial'}, $opt->{'uuid'}, $opt->{'hostname'},
		$opt->{'fqdn'}, $opt->{'mac'}, $opt->{'ip'});
	my $ips = ref $opt->{'ips'} eq 'ARRAY' ? $opt->{'ips'} : [];
	$add->(@{$ips});

	my $wanted_sig = defined $opt->{'signatorial'} ? lc($opt->{'signatorial'}) : '';
	my $wanted_uuid = $opt->{'uuid'} // '';
	my $paired_uuid = $opt->{'paired_uuid'} // '';

	my @roster;
	if (defined $opt->{'signatorial'}) {
		@roster = @{ &subs::db_select('remote_machines', undef,
			{ signatorial => $opt->{'signatorial'} })->hashes || [] };
	}
	if (!@roster && length $wanted_uuid) {
		@roster = @{ &subs::db_select('remote_machines', undef,
			{ uuid => $wanted_uuid })->hashes || [] };
	}
	if (!@roster && length($opt->{'ip'} // '')) {
		@roster = @{ &subs::db_select('remote_machines', undef,
			{ ip => $opt->{'ip'} })->hashes || [] };
	}
	for my $rm (@roster) {
		$add->($rm->{$_}) for qw(signatorial uuid hostname fqdn ip tailnet_ip mac);
	}

	my $paired;
	if (length $paired_uuid) {
		$paired = &subs::db_select('paired_devices', undef, { uuid => $paired_uuid })->hashes->[0];
		$add->($paired->{'uuid'}) if $paired;
	}

	my $presence_uuid = $opt->{'presence_uuid'} // '';
	my $neighbour_uuid = $opt->{'neighbour_uuid'} // '';
	my @presence = @{ &subs::db_select('devices')->hashes || [] };
	for my $d (@presence) {
		my $a = eval { decode_json($d->{'address'} || '') } || {};
		next unless ref $a eq 'HASH';
		for my $nic (keys %{$a}) {
			next unless ref $a->{$nic} eq 'HASH';
			for my $n (@{ $a->{$nic}->{'neigh'} || [] }) {
				next unless ref $n eq 'HASH';
				my $match = length($neighbour_uuid) && ($n->{'uuid'} // '') eq $neighbour_uuid;
				$match ||= $wanted_sig && lc($n->{'signatorial'} // '') eq $wanted_sig;
				next unless $match;
				$add->($n->{'signatorial'}, $n->{'ip'}, $n->{'name'}, $n->{'uuid'});
			}
		}
	}

	my %ticket;
	if (length($opt->{'hostname'} // '')) {
		for my $t (@{ &subs::db_query(
			'select uuid from tickets where project = ? and lower(name) = ?',
			'app-ticket', lc($opt->{'hostname'}))->hashes || [] }) {
			$ticket{ $t->{'uuid'} } = 1 if $t->{'uuid'};
		}
	}
	if (length $wanted_sig) {
		for my $t (@{ &subs::db_query(
			'select uuid from tickets where project = ? and lower(peer_signatorial) = ?',
			'app-ticket', $wanted_sig)->hashes || [] }) {
			$ticket{ $t->{'uuid'} } = 1 if $t->{'uuid'};
		}
	}

	my %request;
	if (length $paired_uuid) {
		for my $r (@{ &subs::db_query(
			'select uuid from device_requests where device_uuid = ?', $paired_uuid)->hashes || [] }) {
			$request{ $r->{'uuid'} } = 1 if $r->{'uuid'};
		}
	}
	if ($paired && length($paired->{'agent'} // '') && length($paired->{'name'} // '')) {
		for my $r (@{ &subs::db_query(
			'select uuid from device_requests where agent = ? and name = ?',
			$paired->{'agent'}, $paired->{'name'})->hashes || [] }) {
			$request{ $r->{'uuid'} } = 1 if $r->{'uuid'};
		}
	}

	my %count = (roster => 0, paired => 0, requests => 0, tickets => 0,
		settings => 0, settings_device => 0, presence => 0, presence_row => 0,
		mirrors => 0, cache => 0);

	for my $rm (@roster) {
		next unless length($rm->{'uuid'} // '');
		&subs::deletion_registration({
			table => 'remote_machines', uuid => $rm->{'uuid'}, scope => 'single',
			server_time => $rm->{'server_time'} || &subs::rightNow(),
		});
	}
	if (defined $opt->{'signatorial'}) {
		&subs::db_delete('remote_machines', { signatorial => $opt->{'signatorial'} });
	}
	elsif (length $wanted_uuid) {
		&subs::db_delete('remote_machines', { uuid => $wanted_uuid });
	}
	$count{'roster'} = scalar @roster;

	if ($paired) {
		&subs::deletion_registration({
			table => 'paired_devices', uuid => $paired->{'uuid'}, scope => 'single',
			server_time => &subs::rightNow(),
		});
		&subs::db_delete('paired_devices', { uuid => $paired->{'uuid'} });
		&subs::house_key_share_revoke_device($paired->{'uuid'});
		&subs::db_delete('security', { level => 'padlock_device', uuid => $paired->{'uuid'} });
		&subs::db_delete('settings', {
			app => '__president', setting => 'padlock_device_time', device => $paired->{'uuid'},
		});
		$count{'paired'} = 1;
	}

	for my $uuid (sort keys %request) {
		&subs::deletion_registration({
			table => 'device_requests', uuid => $uuid, scope => 'single',
			server_time => &subs::rightNow(),
		});
		&subs::db_delete('device_requests', { uuid => $uuid });
		$count{'requests'}++;
	}
	for my $uuid (sort keys %ticket) {
		&subs::deletion_registration({
			table => 'tickets', uuid => $uuid, scope => 'single',
			server_time => &subs::rightNow(),
		});
		&subs::db_delete('tickets', { uuid => $uuid });
		$count{'tickets'}++;
	}

	for my $row (@{ &subs::db_select('settings')->hashes || [] }) {
		my $is_device = (defined $row->{'device'} && length $row->{'device'}
			&& $id{ lc $row->{'device'} }) ? 1 : 0;
		my $text = defined $row->{'value'} ? $row->{'value'} : '';
		my $mentions = 0;
		for my $k (keys %id) {
			if (index(lc($text), $k) >= 0) { $mentions = 1; last; }
		}
		next unless $is_device || $mentions;
		if ($is_device) {
			&subs::db_delete('settings', { uuid => $row->{'uuid'} });
			$count{'settings_device'}++;
			next;
		}
		my $mode = (($row->{'app'} // '') eq 'terminal' && ($row->{'setting'} // '') eq 'log') ? 'terminal'
			: (($row->{'setting'} // '') eq 'remote_relay_queue') ? 'relay' : 'general';
		my $v = eval { decode_json($text) };
		next unless defined $v;
		if (!ref $v) {
			my $inner = eval { decode_json($v) };
			if (defined $inner && ref $inner) { $v = $inner; }
			elsif ($id{ lc $v }) {
				&subs::db_delete('settings', { uuid => $row->{'uuid'} });
				$count{'settings'}++;
				next;
			}
			else { next; }
		}
		my $before = encode_json($v);
		my $after = encode_json(&_device_forget_scrub($v, \%id, $mode));
		next if $after eq $before;
		&subs::db_update('settings', { value => $after }, { uuid => $row->{'uuid'} });
		$count{'settings'}++;
	}

	for my $d (@presence) {
		my $a = eval { decode_json($d->{'address'} || '') };
		if (ref $a eq 'HASH') {
			my $before = encode_json($a);
			my $after = encode_json(&_device_forget_scrub($a, \%id, 'relay'));
			if ($after ne $before) {
				&subs::db_update('devices', { address => $after }, { uuid => $d->{'uuid'} });
				$count{'presence'}++;
			}
		}
		if (($d->{'uuid'} // '') ne $presence_uuid && $id{ lc($d->{'hostname'} // '') }) {
			&subs::db_delete('devices', { uuid => $d->{'uuid'} });
			$count{'presence_row'}++;
		}
	}

	for my $rm (@{ &subs::db_select('remote_machines')->hashes || [] }) {
		next unless length($rm->{'mirrors'} // '');
		my $v = eval { decode_json($rm->{'mirrors'}) };
		next unless ref $v eq 'ARRAY';
		my $before = encode_json($v);
		my $after = encode_json(&_device_forget_scrub($v, \%id, 'relay'));
		next if $after eq $before;
		&subs::db_update('remote_machines', { mirrors => $after }, { uuid => $rm->{'uuid'} });
		$count{'mirrors'}++;
	}

	for my $c (@{ &subs::db_select('cache')->hashes || [] }) {
		my $key = lc(($c->{'uuid'} // '') . "\n" . ($c->{'subcontext'} // '') . "\n" . ($c->{'data'} // ''));
		my $hit = 0;
		for my $k (keys %id) { if (index($key, $k) >= 0) { $hit = 1; last; } }
		next unless $hit;
		&subs::db_delete('cache', { uuid => $c->{'uuid'} });
		$count{'cache'}++;
	}

	&subs::log_writer('device forget: source=' . ($opt->{'source'} // '')
		. ' sig=' . substr($wanted_sig, 0, 8)
		. ' roster=' . $count{'roster'} . ' paired=' . $count{'paired'}
		. ' requests=' . $count{'requests'} . ' tickets=' . $count{'tickets'}
		. ' settings=' . $count{'settings'} . '+' . $count{'settings_device'}
		. ' presence=' . $count{'presence'} . ' mirrors=' . $count{'mirrors'}
		. ' cache=' . $count{'cache'});
	return { ok => 1, %count };
}

sub _device_forget_scrub {
	my ($v, $id, $mode) = @_;
	if (ref $v eq 'HASH') {
		for my $k (keys %$v) {
			if ($id->{ lc $k }) { delete $v->{$k}; next; }
			$v->{$k} = &_device_forget_scrub($v->{$k}, $id, $mode);
		}
		return $v;
	}
	if (ref $v eq 'ARRAY') {
		my @out;
		for my $e (@$v) {
			if (ref $e eq 'HASH') {
				my $drop = 0;
				for my $f (qw(uuid signatorial remote_uuid ip fqdn hostname name)) {
					$drop = 1 if defined $e->{$f} && $id->{ lc $e->{$f} };
				}
				if ($mode eq 'relay') {
					my $s = lc(encode_json($e));
					for my $k (keys %$id) { if (index($s, $k) >= 0) { $drop = 1; last; } }
				}
				if ($mode eq 'terminal') {
					my $m = lc($e->{'msg'} // '');
					for my $k (keys %$id) { if (index($m, $k) >= 0) { $drop = 1; last; } }
				}
				next if $drop;
				push @out, &_device_forget_scrub($e, $id, $mode);
			}
			elsif (!ref $e && defined $e && $id->{ lc $e }) { next }
			else { push @out, $e }
		}
		@$v = @out;
		return $v;
	}
	return $v;
}

# The interface address that makes a neighbour row this very machine, or '' when
# it is somebody else. A row can arrive without an ip - an interface that
# reported none, an ARP entry the kernel has since dropped - and comparing an
# undef warned once per row on every poll (the phone wrote one a second to
# manager.log) while it could never match anything.
sub neighbour_own_ip {
	my ($address, $neigh) = @_;
	return '' unless ref $address eq 'HASH' && ref $neigh eq 'HASH';
	my $ip = $neigh->{'ip'} // $neigh->{'ip_address'};
	return '' unless defined $ip && length $ip;
	foreach my $nic ( keys %{$address} ) {
		my $pool_ip = ref $address->{$nic} eq 'HASH' ? $address->{$nic}->{'ip'} : undef;
		next unless defined $pool_ip && length $pool_ip;
		return $pool_ip if $pool_ip eq $ip;
	}
	return '';
}

# A scheduled full device scan on the house cadence. The mDNS tick names a
# device that advertises itself; a full scan also sweeps each local subnet so
# an appliance that never advertises mDNS (a printer, a TV) shows up without a
# manual Scan. The cadence is the `devices` app setting `scan_cadence` in
# minutes (default 30; 0 or `off` turns the sweep off); the last sweep time is
# remembered in the same app's `scan_last` setting (epoch ms).
sub device_scan_cadence_minutes {
	my $raw = eval { &subs::setting_grabber({ app => 'devices', setting => 'scan_cadence' }) };
	my $text = defined $raw && !ref $raw ? lc "$raw" : '';
	$text =~ s/^\s+|\s+$//g;
	return 30 unless length $text;
	return 0 if $text =~ /^(?:0|off|no|never|none)$/;
	return $text =~ /^\d+$/ ? 0 + $text : 30;
}

# --- device advertised capabilities / abilities -------------------------
# Firmware and mDNS TXT advertise what a board/app can do as a comma list
# (JAWNOS_CAPS: lcd,led,relay,servo,button,switch,pot,pins,wifi,camera,...);
# printer/Stage/IPP devices carry purpose or structured capabilities. The
# Dev and Embedded panels read this to offer only the actions a device
# reports. A device that advertises NO capability data is "unknown": panels
# keep every current action for it (backward compatible, so an older
# phone/computer row is not emptied); only a device that explicitly reports
# an ability set has unsupported actions hidden.

# Tokens that satisfy a panel action beyond the action's own name. Matching
# is on the lowercased family before any ":"/"=" detail (ir:power -> ir).
our %DEVICE_ACTION_CAP = (
	camera  => [qw(camera cam image ocr qr qrcode)],
	scan    => [qw(scan scanner camera mfp)],
	print   => [qw(print printer ipp mfp)],
	printer => [qw(printer print ipp mfp)],
	ir      => [qw(ir infrared blaster remote)],
	lora    => [qw(lora lorawan tdeck teletype)],
	gps     => [qw(gps location)],
	mic     => [qw(mic microphone audio voice)],
	speaker => [qw(speaker audio sound buzzer)],
	screen  => [qw(lcd display screen oled tft)],
);

# The normalized ability tokens (and their "family" before :/= detail) a
# device row advertises across its capabilities/caps/abilities fields.
sub device_capability_tokens {
	my ($dev) = @_;
	return () unless ref $dev eq 'HASH';
	my @raw;
	for my $key (qw(capabilities caps abilities)) {
		my $v = $dev->{$key};
		next unless defined $v;
		if (ref $v eq 'ARRAY') { push @raw, grep { defined } @$v; }
		elsif (ref $v eq 'HASH') { push @raw, grep { defined } keys %$v; }
		elsif (!ref $v && length "$v") {
			my $s = "$v";
			if ($s =~ /^[\[\{]/s) {
				my $j = eval { decode_json($s) };
				if (ref $j eq 'ARRAY') { push @raw, @$j; }
				elsif (ref $j eq 'HASH') { push @raw, keys %$j; }
				else { push @raw, split /[,;\s]+/, $s; }
			}
			else { push @raw, split /[,;\s]+/, $s; }
		}
	}
	my (%set, @ordered);
	for my $tok (@raw) {
		next unless defined $tok;
		for my $piece (split /[,;\s]+/, lc "$tok") {
			$piece =~ s/^\s+|\s+$//g;
			next unless length $piece;
			my ($fam) = $piece =~ /^([a-z0-9_]+)/;
			$fam = $piece unless defined $fam && length $fam;
			for my $t ($piece, $fam) {
				next unless length $t;
				unless ($set{$t}) { $set{$t} = 1; push @ordered, $t; }
			}
		}
	}
	return @ordered;
}

# Token set plus the device's self-reported purpose class (printer,
# teletype, mobile, ...). Purpose satisfies positive matching but does not
# by itself count as an advertised ability list for the unknown-device gate.
sub device_capability_set {
	my ($dev) = @_;
	my %set;
	$set{$_} = 1 for &device_capability_tokens($dev);
	if (ref $dev eq 'HASH' && defined $dev->{'purpose'} && length $dev->{'purpose'}) {
		my $p = lc "$dev->{'purpose'}";
		$p =~ s/^\s+|\s+$//g;
		$set{$p} = 1 if length $p && $p ne 'hmmm';
	}
	return \%set;
}

# True when the row carries an explicit abilities/capabilities list (mDNS
# TXT, a caps field, or a structured Stage/IPP list). Purpose alone is not
# an advertised ability list.
sub device_capabilities_advertised {
	my ($dev) = @_;
	return 0 unless ref $dev eq 'HASH';
	for my $key (qw(capabilities caps abilities)) {
		my $v = $dev->{$key};
		next unless defined $v;
		if (ref $v eq 'ARRAY') { return 1 if scalar @$v; }
		elsif (ref $v eq 'HASH') { return 1 if scalar keys %$v; }
		elsif (!ref $v && length "$v") { return 1; }
	}
	return 0;
}

# Strict positive match: does this device report the action/feature (or an
# alias), including its purpose class? Unlike device_supports_action this is
# never permissive-true; callers that need positive evidence (LoRa deck
# selection, printer routing) use it.
sub device_has_capability {
	my ($dev, $action) = @_;
	return 0 unless defined $action && length $action;
	my $set = &device_capability_set($dev);
	my $a = lc "$action";
	my @want = ($a, @{ $DEVICE_ACTION_CAP{$a} || [] });
	for my $w (@want) {
		$w = lc "$w";
		next unless length $w;
		return 1 if $set->{$w};
		return 1 if grep { /^\Q$w\E(?:[:=]|$)/ } keys %$set;
	}
	return 0;
}

# Panel gate. Unknown devices (no advertised ability list) keep every
# action so older rows are not emptied; an explicitly-capable device is
# offered only the actions it reports.
sub device_supports_action {
	my ($dev, $action) = @_;
	return 1 unless &device_capabilities_advertised($dev);
	return &device_has_capability($dev, $action);
}

sub device_filter_actions {
	my ($dev, $actions) = @_;
	my @all = ref $actions eq 'ARRAY' ? @$actions : ();
	return \@all unless &device_capabilities_advertised($dev);
	return [ grep { &device_supports_action($dev, $_) } @all ];
}

sub device_scan_cadence_due {
	my ($now, $last, $minutes) = @_;
	$minutes = &device_scan_cadence_minutes() unless defined $minutes && !ref $minutes;
	return 0 if !defined $minutes || $minutes <= 0;
	$now = &subs::rightNow() unless defined $now && !ref $now && "$now" =~ /^\d+$/;
	$last = defined $last && !ref $last && "$last" =~ /^\d+$/ ? 0 + $last : 0;
	return 1 if $last <= 0;
	return (0 + $now - $last) >= ($minutes * 60000) ? 1 : 0;
}

# Run the full Scan (the same path the Scan button uses, so the subnet sweep
# runs and locked, mesh and purposeful devices are kept) when the cadence is
# due. `$opts->{scan}` replaces the sweep for tests.
sub device_scan_cadence_tick {
	my ($now, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$now = &subs::rightNow() unless defined $now && !ref $now && "$now" =~ /^\d+$/;
	$now = 0 + $now;
	my $minutes = &device_scan_cadence_minutes();
	return { ok => 1, ran => 0, cadence_minutes => $minutes, reason => 'the scan cadence is off' }
		if $minutes <= 0;
	my $last = eval { &subs::setting_grabber({ app => 'devices', setting => 'scan_last' }) };
	my $last_ms = defined $last && !ref $last && "$last" =~ /^\d+$/ ? 0 + $last : 0;
	return {
		ok => 1, ran => 0, cadence_minutes => $minutes, last => $last_ms,
		reason => 'not due',
	} unless &device_scan_cadence_due($now, $last_ms, $minutes);
	my $scan = $opts->{'scan'};
	$scan = sub { &device_lister(&subs::rightNow(), 'scan') } unless ref $scan eq 'CODE';
	my $out = eval { $scan->($now) };
	if (my $error = $@) {
		$error =~ s/\s+\z//;
		return { ok => 0, ran => 0, cadence_minutes => $minutes, error => "the scheduled scan failed: $error" };
	}
	eval { &subs::setting_setter({ app => 'devices', setting => 'scan_last', value => $now, source => 'cadence' }) };
	return { ok => 1, ran => 1, at => $now, cadence_minutes => $minutes };
}

sub device_lister {
	my ($timestamp,$load_type,$ip_range,$chip_id) = @_;
	$load_type = defined $load_type ? $load_type : '';
	my ($dev,$devices);
	# A view is a view: draw it from what is stored. The gateway row is kept
	# current by the background tick (President's 'device mdns sync'), which runs
	# router_discover every 15s, so a listing has nothing to gain by probing the
	# gateway itself - and probing one that does not answer held the whole panel
	# for the probe's timeout (4s per NIC). Only a full Scan looks at the network;
	# a ping of one neighbour already knows its address.
	&router_discover() if $load_type eq 'scan';
	&refresh_self_address();
	my $remote_machines = &subs::db_query('select * from remote_machines')->hashes;
	if ($load_type eq 'scan' || $load_type eq 'ping_scan') {
		&device_scan($timestamp, $load_type, $ip_range);
	}
	$dev = &subs::db_select('devices');
	$devices = $dev->hashes;
	# One row per address across the whole listing: a device can sit in several
	# machines' neighbour tables (and in more than one NIC of one -- the T-Deck
	# showed three times on 2026-10-09, twice on wlo1 and once under lo). The
	# richest entry wins -- the one the device itself answered -- and every
	# other copy is dropped before the tables render. 127.0.0.1 is left alone:
	# it is how each machine marks itself.
	{
		my %best;
		my $richness = sub {
			my ($n, $nic) = @_;
			my $r = 0;
			$r += 4 if $n->{'chip_id'};
			$r += 2 if $n->{'model'} || $n->{'mac_addresses'};
			$r += 2 if ($n->{'purpose'} || '') ne '' && $n->{'purpose'} ne 'hmmm';
			$r += 1 if $n->{'name'} || $n->{'fqdn'};
			$r -= 2 if $nic eq 'lo';
			return $r;
		};
		foreach my $d (@{$devices}) {
			$d->{'address'} = eval { return decode_json $d->{'address'} } if $d->{'address'} && !ref $d->{'address'};
			my @self_ips = map { $d->{'address'}->{$_}->{'ip'} } keys %{$d->{'address'} || {}};
			foreach my $a ( keys %{$d->{'address'} || {}} ) {
				foreach my $n ( @{$d->{'address'}->{$a}->{'neigh'} || []} ) {
					my $ip = $n->{'ip'} || $n->{'ip_address'};
					next unless $ip;
					next if $ip eq '127.0.0.1' || grep { $_ && $_ eq $ip } @self_ips;
					my $r = $richness->($n, $a);
					if (!$best{$ip}) {
						$best{$ip} = [ $r, $n ];
					}
					elsif ($r > $best{$ip}->[0]) {
						foreach my $f ( keys %{$best{$ip}->[1]} ) {
							$n->{$f} = $best{$ip}->[1]->{$f} if !$n->{$f};
						}
						$best{$ip} = [ $r, $n ];
					}
					else {
						foreach my $f ( keys %{$n} ) {
							$best{$ip}->[1]->{$f} = $n->{$f} if !$best{$ip}->[1]->{$f};
						}
					}
				}
			}
		}
		foreach my $d (@{$devices}) {
			foreach my $a ( keys %{$d->{'address'} || {}} ) {
				next unless $d->{'address'}->{$a}->{'neigh'};
				@{$d->{'address'}->{$a}->{'neigh'}} = grep {
					my $ip = $_->{'ip'} || $_->{'ip_address'};
					!$ip || !$best{$ip} || $best{$ip}->[1] eq $_;
				} @{$d->{'address'}->{$a}->{'neigh'}};
			}
		}
	}
	my $all_chips = [];
	# The device's own state_request names the address it has now. A neighbour
	# table is only a cache of the last time this machine talked to it, so an
	# embedded row takes the reported address when there is one; a board that
	# has moved on DHCP is then reachable at once, not after the ARP entry ages.
	my $ble_ips = &subs::ble_sighting_ips($devices);
	my $reported_ip = sub {
		my ($n) = @_;
		my $cid = $n->{'chip_id'};
		$n->{'ip'} = $ble_ips->{$cid} if $cid && $ble_ips->{$cid};
		return $n;
	};
	foreach my $d (@{$devices}) {
		$d->{'address'} = decode_json $d->{'address'} if $d->{'address'} && !ref $d->{'address'};
		$d->{'formatted_time'} = &subs::formatted_time($d->{'timestamp'});
		foreach my $a ( keys %{$d->{'address'}} ) {
			foreach my $n ( @{$d->{'address'}->{$a}->{'neigh'}} ) {
				$n->{'me'} = 'me' if length &neighbour_own_ip($d->{'address'}, $n);
				$n->{'purpose'} //= '';
				if ($load_type eq 'watch' && $n->{'purpose'} eq 'watch') {
					if ($chip_id) {
						if ($chip_id eq 'all') {
							push @{$all_chips}, $reported_ip->($n);
						}
						elsif ($chip_id eq $n->{'chip_id'}) {
							$n->{'homebase'} = $d->{'address'}->{$a}->{'ip'};
							return $reported_ip->($n);
						}
					}
					else {
						$n->{'homebase'} = $d->{'address'}->{$a}->{'ip'};
						return $reported_ip->($n);
					}
				}
				if ($load_type eq 'microcontroller' && $n->{'purpose'} eq 'microcontroller') {
					if ($chip_id) {
						if ($chip_id eq 'all') {
							push @{$all_chips}, $reported_ip->($n);
						}
						elsif ($chip_id eq $n->{'chip_id'}) {
							$n->{'homebase'} = $d->{'address'}->{$a}->{'ip'};
							return $reported_ip->($n);
						}
					}
					else {
						$n->{'homebase'} = $d->{'address'}->{$a}->{'ip'};
						return $reported_ip->($n);
					}
				}
				if ($load_type eq 'printer' && $n->{'purpose'} eq 'printer') {
					return $n;
				}
				if ($load_type eq 'teletype' && $n->{'purpose'} eq 'teletype') {
					if ($chip_id) {
						if ($chip_id eq 'all') {
							push @{$all_chips}, $reported_ip->($n);
						}
						elsif ($chip_id eq $n->{'chip_id'}) {
							$n->{'homebase'} = $d->{'address'}->{$a}->{'ip'};
							return $reported_ip->($n);
						}
					}
					else {
						$n->{'homebase'} = $d->{'address'}->{$a}->{'ip'};
						return $reported_ip->($n);
					}
				}
				if ($load_type eq 'computer' && $n->{'purpose'} eq 'computer') {
					$n->{'homebase'} = $d->{'address'}->{$a}->{'ip'};
					return $n;
				}
				if ($load_type eq 'mobile' && $n->{'purpose'} eq 'mobile') {
					$n->{'homebase'} = $d->{'address'}->{$a}->{'ip'};
					return $n;
				}
				if ($gb::remote->{$n->{'ip'}} ) {
					my @rem = grep { defined $_->{'ip'} && $_->{'ip'} eq $n->{'ip'} } @{$remote_machines};
					$n->{'button'} = $rem[0]->{'buttons'};
				}
			}
		}
	}
	# Off its access point, an embedded device bridged over Bluetooth is not in
	# any machine's neighbour table, so the loops above never see it - yet it is
	# still reachable and told us so when it last spoke over the bridge
	# (ble_device_record keeps that sighting in the machine's chip_ids). Fall
	# back to it, but only while the sighting is fresh: a device away longer
	# than the window is treated like any other gone device.
	my %ble_types = map { $_ => 1 } qw/watch teletype microcontroller/;
	if ($ble_types{$load_type} && $chip_id) {
		my $window = &ble_presence_window();
		my $now = &subs::rightNow();
		# One entry per chip, the freshest sighting. The same watch is recorded in
		# every machine's synced `devices` row, so iterating them all listed - and
		# later pushed to - the same radio many times over: a single toggle became a
		# burst of identical sends.
		my %ble_by_id;
		foreach my $d ( @{$devices} ) {
			next unless $d->{'chip_ids'};
			my $chips = eval { decode_json $d->{'chip_ids'} } || [];
			foreach my $c ( @{$chips} ) {
				next unless $c->{'id'} && ($c->{'ble'} || $c->{'bluetooth'});
				next unless $window > $now - ($c->{'ble_seen'} || 0);
				my $id = $c->{'id'};
				$ble_by_id{$id} = $c
					if !$ble_by_id{$id} || ($c->{'ble_seen'} || 0) > ($ble_by_id{$id}->{'ble_seen'} || 0);
			}
		}
		my @ble = values %ble_by_id;
		if ($chip_id eq 'all') {
			push @{$all_chips}, map { &ble_device_from_chip($_, $load_type) } @ble;
		}
		else {
			foreach my $c ( @ble ) {
				next unless $c->{'id'} eq $chip_id;
				return &ble_device_from_chip($c, $load_type);
			}
		}
	}
	if (scalar @{$all_chips} > 0) {
		return $all_chips;
	}
	return $devices;
}

1;
