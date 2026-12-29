package subs;

# Network: extracted from subroutines.pl (package subs). Loaded on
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
our $log;
our %m;

# A sort key for an address: packed octets so .5 sorts before .10 and .147.
# A plain string compare put .5 after .147, which made a table look shuffled.
sub ip_sort_key {
	my ($ip) = @_;
	$ip = '' unless defined $ip;
	return pack('C4', map { $_ + 0 } split /\./, $ip)
		if $ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
	return $ip;
}

# The device rows as the lister shows them, grouped by the network each
# neighbour sits on: one group per subnet, its members (the interfaces that
# reach it, each on a machine), and the devices found there. device_lister has
# already left each address once, so a device is listed under a single network.
sub network_groups {
	my ($devices) = @_;
	return [] unless ref $devices;
	# device_lister hands back a Mojo::Collection (a blessed array), not a plain
	# one, so dereference it rather than testing for 'ARRAY'.
	my @rows = eval { @{$devices} };
	return [] unless @rows;
	my $name_key = sub {
		my ($n) = @_;
		my $name = $n->{'name'} || $n->{'hostname'} || $n->{'fqdn'} || '';
		$name =~ s/^\s+|\s+$//g;
		return lc $name;
	};
	my (%groups, @order);
	foreach my $d (@rows) {
		next unless ref $d eq 'HASH';
		$d->{'address'} = eval { return decode_json $d->{'address'} } if $d->{'address'} && !ref $d->{'address'};
		foreach my $nic (keys %{$d->{'address'} || {}}) {
			my $iface = $d->{'address'}->{$nic};
			next unless ref $iface eq 'HASH';
			# The neighbour list arrives in whatever order the scan wrote it, and
			# an address that changed (DHCP) moved a row around the table. Sort by
			# name, then by address; an unnamed device follows the named ones, by
			# address.
			if (ref $iface->{'neigh'} eq 'ARRAY') {
				@{$iface->{'neigh'}} = sort {
					my $an = $name_key->($a);
					my $bn = $name_key->($b);
					(($an eq '' ? 1 : 0) <=> ($bn eq '' ? 1 : 0))
						|| ($an cmp $bn)
						|| (&ip_sort_key($a->{'ip'}) cmp &ip_sort_key($b->{'ip'}))
				} @{$iface->{'neigh'}};
			}
			my $cidr = &subnet_cidr($iface->{'ip'}, $iface->{'netmask'}) || ($iface->{'ip'} ? $iface->{'ip'} : 'unknown');
			unless ($groups{$cidr}) {
				$groups{$cidr} = { cidr => $cidr, members => [] };
				push @order, $cidr;
			}
			push @{$groups{$cidr}->{'members'}}, {
				%{$iface},
				uuid => $d->{'uuid'},
				hostname => $d->{'hostname'},
				domain => $d->{'domain'},
				machine_timestamp => $d->{'timestamp'},
				formatted_time => $d->{'formatted_time'},
			};
		}
	}
	# the real networks first, the loopback (this machine, and its tunnels) last
	my @sorted = sort {
		my $al = index($a, '127.') == 0 ? 1 : 0;
		my $bl = index($b, '127.') == 0 ? 1 : 0;
		$al <=> $bl
			|| join('.', map { /^\d+$/ ? sprintf '%03d', $_ : $_ } split /[.\/]/, $a) cmp join('.', map { /^\d+$/ ? sprintf '%03d', $_ : $_ } split /[.\/]/, $b);
	} @order;
	return [ map { $groups{$_} } @sorted ];
}

# The machines remote_machines knows that no neighbour table shows. A peer
# reached over the tailnet, or one on a subnet none of this machine's NICs
# reach, is in remote_machines but in no `devices` neighbour list, so the
# network cards never draw it. Deduplicate by signatorial, or by address when a
# row has none, so the card only adds what the neighbour tables missed.
sub remote_machine_orphans {
	my ($devices) = @_;
	my (%shown_sig, %shown_ip);
	foreach my $d ( eval { @{$devices || []} } ) {
		next unless ref $d eq 'HASH';
		$d->{'address'} = eval { return decode_json $d->{'address'} } if $d->{'address'} && !ref $d->{'address'};
		foreach my $nic ( keys %{$d->{'address'} || {}} ) {
			foreach my $n ( @{$d->{'address'}->{$nic}->{'neigh'} || []} ) {
				next unless ref $n eq 'HASH';
				$shown_sig{ $n->{'signatorial'} } = 1 if $n->{'signatorial'};
				my $ip = $n->{'ip'} || $n->{'ip_address'};
				$shown_ip{$ip} = 1 if $ip;
			}
		}
	}
	my $self = eval { &signatorial_designer() } || '';
	my @rows;
	foreach my $rm ( @{ &db_select('remote_machines')->hashes || [] } ) {
		next unless ref $rm eq 'HASH';
		my $sig = $rm->{'signatorial'} || '';
		next if $self ne '' && $sig eq $self;
		my $ip = $rm->{'ip'} || '';
		if ($sig ne '') { next if $shown_sig{$sig}; }
		else { next if $ip ne '' && $shown_ip{$ip}; }
		# A tunnel stores a loopback manager in the Go button; point it at the
		# peer's own name when one is known, the same rewrite the neighbour rows
		# make.
		my $port = $rm->{'port'} || 45545;
		my $manager = $rm->{'manager'} || '';
		my $peer_manager = '';
		if (($rm->{'fqdn'} || '') ne '') {
			$peer_manager = 'https://' . $rm->{'fqdn'} . ':' . $port . '/manager';
		}
		elsif ($manager !~ m{^https?://(?:127\.0\.0\.1|localhost|\[::1\])(?::|/|$)}) {
			$peer_manager = $manager;
			$peer_manager =~ s{/manager$}{};
			$peer_manager .= '/manager' if $peer_manager ne '';
		}
		my $buttons = $rm->{'buttons'} || '';
		if ($peer_manager ne '') {
			$buttons =~ s{manager="https?://(?:127\.0\.0\.1|localhost|\[::1\])(?::\d+)?/manager"}{manager="$peer_manager"}g;
		}
		# claim the key too, so a duplicate row in remote_machines is not listed twice
		if ($sig ne '') { $shown_sig{$sig} = 1; }
		elsif ($ip ne '') { $shown_ip{$ip} = 1; }
		push @rows, { %{$rm}, manager => ($peer_manager || $manager), buttons => $buttons };
	}
	# The same order the network tables use: by name, then by address; a peer the
	# house cannot name follows the named ones, by address. A row's position
	# should not depend on the order a sync or a reconnect happened to write it.
	my $label_key = sub {
		my ($r) = @_;
		my $name = $r->{'hostname'} || $r->{'name'} || $r->{'domain'} || $r->{'fqdn'} || '';
		$name =~ s/^\s+|\s+$//g;
		return lc $name;
	};
	@rows = sort {
		my $an = $label_key->($a);
		my $bn = $label_key->($b);
		(($an eq '' ? 1 : 0) <=> ($bn eq '' ? 1 : 0))
			|| ($an cmp $bn)
			|| (&ip_sort_key($a->{'ip'}) cmp &ip_sort_key($b->{'ip'}))
	} @rows;
	return \@rows;
}

# --- JawnOS BLE bridge (replaces the am broadcast + Tasker + BLE plugin chain) ---
sub ble_bridge_enabled {
	# On by default now that the phone's Tasker bridge is retired. Set
	# ble_bridge to 0 in config.json to fall back to the old broadcast path.
	return 1 unless $config && defined $config->{'ble_bridge'};
	return $config->{'ble_bridge'} ? 1 : 0;
}

sub ble_bridge_capable {
	# Can this machine drive the wrist/board bridge? It is the mobile hub when
	# config says so (the original rule), or any machine that actually runs the
	# bridge daemon on its own loopback (the Linux/desktop port). The gate used
	# to be `device_setter() eq 'mobile'` alone, which left a desktop with a
	# live daemon unable to answer a watch's room_request or push a toggle.
	return 1 if &subs::device_setter() eq 'mobile';
	return 0 unless &subs::ble_bridge_enabled();
	require IO::Socket::INET;
	my $sock = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => 45999, Proto => 'tcp', Timeout => 1);
	return 0 unless $sock;
	close $sock;
	return 1;
}

sub ble_bridge_client {
	# jawn-bt client of the JawnOS BLE bridge daemon (JawnBleService in the
	# JawnOS API app). Prefer the copy that ships with the repo.
	foreach my $c ( "$ENV{HOME}/jawnos/scripts/jawn-bt", "$ENV{HOME}/jawn-bt", './scripts/jawn-bt' ) {
		return $c if -e $c;
	}
	return undef;
}

sub embedded_wifi_current {
	# The network this machine is on, in the shape an embedded device's `wifi`
	# row and the BLE `wifi` message use. The Controller flash path reads the
	# same helper answer; keep the validation here so the two cannot drift.
	my $network = eval { &Manager::network_helper(['wifi_current']) };
	return undef unless ref $network eq 'HASH' && $network->{'ok'};
	my $ssid = $network->{'ssid'} // '';
	my $key  = $network->{'passphrase'} // '';
	my $band = $network->{'band'} // '';
	return undef unless length $ssid && length($ssid) <= 32 && $ssid !~ /[\x00-\x1f\x7f]/;
	return undef if $ssid =~ /[\r\n]/ || $key =~ /[\r\n]/;
	# An open network has no key; a protected one must be a real passphrase.
	return undef unless $key eq '' || $key =~ /^[\x20-\x7e]{8,63}$/ || $key =~ /^[0-9A-Fa-f]{64}$/;
	# The watch, deck and Pico are 2.4 GHz only. Never overwrite a good stored
	# row or push a 5 GHz network; the helper supplies the saved 2.4 GHz twin as
	# ssid/band when it can.
	return undef if $band eq '5ghz';
	return undef if $band eq '' && $ssid =~ /(?:^|[\s_-])5g(?:hz)?(?:$|[\s_-])/i;
	return { ssid => $ssid, password => $key, band => ($band || '2.4ghz') };
}

sub embedded_wifi_usable {
	# A stored row may be pushed to an embedded device only when it is 2.4 GHz.
	# A row written before the band was recorded has no band, so a 5G marker in
	# the name is the fallback.
	my ($wifi) = @_;
	return 0 unless ref $wifi eq 'HASH' && defined $wifi->{'ssid'} && length $wifi->{'ssid'};
	my $band = defined $wifi->{'band'} ? $wifi->{'band'} : '';
	return 0 if $band eq '5ghz';
	return 0 if $band eq '' && $wifi->{'ssid'} =~ /(?:^|[\s_-])5g(?:hz)?(?:$|[\s_-])/i;
	return 1;
}

# The two secrets in a device's `wifi` row. The rest of the row - its network
# name, its access-point name and band - stays plain so a panel can list it
# without the vault; the network key and the board's own AP password are sealed
# with the house key. A machine that reads the row opens them again, so the
# device still receives the passphrase it joins with.
sub embedded_wifi_secret_fields {
	return qw(password ap_password);
}

sub embedded_wifi_seal {
	# Return a copy of the row with its two passwords sealed. Without a vault the
	# values are handed back untouched rather than lost: the row stays readable,
	# and the next save seals them. A value already sealed is left alone so a
	# caller that reads, edits and writes the row cannot double-wrap it.
	my ($wifi) = @_;
	return $wifi unless ref $wifi eq 'HASH';
	my $sealed = { %{$wifi} };
	my $key = eval { &subs::suds_grabber() } || '';
	return $sealed unless length $key;
	foreach my $field ( &embedded_wifi_secret_fields() ) {
		my $value = $sealed->{$field};
		next unless defined $value && length $value;
		next if index($value, 'JS1:') == 0;
		my $cipher = eval { &subs::note_encrypter($key, $value) };
		$sealed->{$field} = $cipher if defined $cipher && length $cipher;
	}
	return $sealed;
}

sub embedded_wifi_open {
	# The inverse, in place. A row written by an older build carries plain values;
	# a blob whose key is not on this machine is left exactly as it was, so a
	# locked vault never loses the row.
	my ($wifi) = @_;
	return $wifi unless ref $wifi eq 'HASH';
	my @sealed = grep { defined $wifi->{$_} && index($wifi->{$_}, 'JS1:') == 0 }
		&embedded_wifi_secret_fields();
	return $wifi unless @sealed;
	my $key = eval { &subs::suds_grabber() } || '';
	return $wifi unless length $key;
	foreach my $field (@sealed) {
		my $plain = eval { &subs::note_decrypter($key, $wifi->{$field}) };
		$wifi->{$field} = $plain if defined $plain && length $plain;
	}
	return $wifi;
}

# ---- multi-link bridge state (protocol v2) --------------------------------
# A desktop or phone bridge can hold several radios at once. Every link event
# names its MAC; keep the same map here so a send, a yield and a sighting can
# name the right radio instead of guessing at "the" link. A v1 daemon still
# works: its status has no links[], so the top-level fields become the one link.
sub ble_link_key {
	my ($mac) = @_;
	return '' unless defined $mac && length $mac;
	$mac = uc $mac;
	$mac =~ s/[^0-9A-F]//g;
	return $mac;
}

sub ble_links {
	$gb::ble_links ||= {};
	return $gb::ble_links;
}

sub ble_link_apply_event {
	my ($event) = @_;
	return unless $event && ref $event eq 'HASH';
	my $name = $event->{'event'} || '';
	my $links = &ble_links();
	if ($name eq 'status') {
		my %next;
		foreach my $l ( @{ $event->{'links'} || [] } ) {
			next unless ref $l eq 'HASH';
			my $mac = &ble_link_key($l->{'mac'});
			next unless $mac;
			my %link = %{$l};
			# A link waiting out its retry is still being chased. The daemon
			# reports the raw state plus next_retry_ms; keep the "reconnecting"
			# reading the disconnected event uses, or ble_enforce_hosts reads
			# "disconnected" and issues a fresh connect that resets the daemon's
			# backoff and its attempt count. A down link with nothing pending is
			# idle, the other name the disconnected event uses; "connecting" is
			# a live attempt and is left alone.
			unless ($link{'connected'}) {
				if ( ($link{'next_retry_ms'} || 0) > 0 ) { $link{'state'} = 'reconnecting'; }
				elsif ( ($link{'state'} || '') eq 'disconnected' ) { $link{'state'} = 'idle'; }
			}
			$next{$mac} = { %link, mac => $mac };
		}
		if (!@{ $event->{'links'} || [] }) {
			my $mac = &ble_link_key($event->{'mac'});
			if ($mac && $event->{'connected'}) {
				$next{$mac} = { mac => $mac, connected => 1, mtu => $event->{'mtu'}, state => 'connected' };
			}
		}
		$gb::ble_links = \%next;
		my $p = &ble_link_key($event->{'mac'});
		$gb::ble_primary_mac = ($p && $next{$p} && $next{$p}->{'connected'}) ? $p : undef;
	}
	elsif ($name eq 'connected') {
		my $mac = &ble_link_key($event->{'mac'}) or return;
		$links->{$mac} = { %{ $links->{$mac} || {} }, %{$event}, mac => $mac, connected => 1, state => 'connected' };
		$links->{$mac}->{'since'} ||= time();
		$gb::ble_primary_mac = $mac;
	}
	elsif ($name eq 'disconnected') {
		my $mac = &ble_link_key($event->{'mac'}) or return;
		if ($links->{$mac}) {
			$links->{$mac}->{'connected'} = 0;
			$links->{$mac}->{'state'} = $event->{'next_retry_ms'} ? 'reconnecting' : 'idle';
		}
	}
	my $primary = $gb::ble_primary_mac;
	unless ($primary && $links->{$primary} && $links->{$primary}->{'connected'}) {
		my @up = sort { ($b->{'since'} || 0) <=> ($a->{'since'} || 0) }
			grep { $_->{'connected'} } values %{$links};
		$gb::ble_primary_mac = @up ? $up[0]->{'mac'} : undef;
	}
	# The old scalar still means "the primary link" for the few callers that
	# have not been taught to name a MAC (and for a v1 daemon).
	$gb::ble_link_mac = $gb::ble_primary_mac;
	return $gb::ble_primary_mac;
}

sub ble_mac_for_chip {
	my ($chip_id) = @_;
	return undef unless $chip_id;
	foreach my $d ( @{ &subs::db_select('devices')->hashes } ) {
		next unless $d->{'chip_ids'};
		foreach my $c ( @{ (eval { decode_json $d->{'chip_ids'} } || []) } ) {
			next unless $c->{'id'} && $c->{'id'} eq $chip_id && $c->{'bluetooth'};
			return $c->{'bluetooth'};
		}
	}
	return undef;
}

# How long a Bluetooth sighting keeps an embedded device listed in the Embedded
# app after its last bridge message. A watch's radio sleeps and re-links on the
# next advert, and even awake it only talks when something changes, so this must
# outlast a quiet spell - not merely a nap. Two hours, so a watch that speaks
# rarely (a connected one says nothing for a long time) stays on the list even
# across a spell where its jawn was down; a device genuinely gone still drops.
sub embedded_operator_door {
	# The operator_door row that carries a device's current Now Me pair. It is
	# written by whichever House machine ran Now Me, with that machine's device
	# class in `device`; a computer and a phone can both serve the same watch, so
	# never filter this lookup by this machine's class - a fallback of a
	# different class would otherwise read an empty record and deny the device.
	# Rows rotate on every Now Me, so the newest is the current pair.
	my ($edt, $chip_id) = @_;
	return undef unless $edt && $chip_id;
	my $row = &subs::db_query(
		'select value from settings where app = ? and setting = ? and subsetting = ? order by server_time desc limit 1',
		$edt, 'operator_door', $chip_id
	)->hashes->[0];
	return $row ? $row->{'value'} : undef;
}

sub embedded_wifi_row {
	# The newest `wifi` row a device owns, with its JSON beside it. Any machine
	# may have written it (the panel, a Now Me, a USB provision), and an older
	# build wrote under its own device class, so read by the device's chip key
	# rather than by this machine's class - the same rule as
	# embedded_operator_door. The passwords are opened here, so a caller gets the
	# plaintext it has always had; the JSON beside it is re-encoded only when a
	# sealed field had to be opened, which keeps the stored bytes unchanged for
	# a legacy plain row. Returns ({}, '{}') when nothing is stored.
	my ($edt, $chip_id) = @_;
	return ({}, '{}') unless $edt && $chip_id;
	my $row = &subs::db_query(
		'select value from settings where app = ? and setting = ? and subsetting = ? order by server_time desc limit 1',
		$edt, 'wifi', $chip_id
	)->hashes->[0];
	my $json = ($row && defined $row->{'value'}) ? $row->{'value'} : '';
	my $decoded = eval { decode_json $json } || {};
	my $wifi = ref $decoded eq 'HASH' ? $decoded : {};
	my @sealed = grep { defined $wifi->{$_} && index($wifi->{$_}, 'JS1:') == 0 }
		&embedded_wifi_secret_fields();
	if (@sealed) {
		&embedded_wifi_open($wifi);
		$json = encode_json($wifi);
	}
	return ($wifi, ($json ne '' ? $json : '{}'));
}

# The embedded devices' one authentication check: a watch, deck or alarmclock
# presents the rotated Now Me pair from its own operator_door row. The pair is
# the same one every route uses (edt + chip_id + authorization), and the token
# is the encrypted secret the device was last handed. This lives here, not in
# watch.pl, because the backup route is registered by Manager.pl and both
# workers must check it the same way.
sub embedded_authorizer {
	my ($c) = @_;
	my $edt = $c->param('edt');
	my $chip_id = $c->param('chip_id');
	my $watch_settings = eval { return decode_json &subs::embedded_operator_door($edt, $chip_id) } || {};
	# Older firmware sent the token in the query; newer firmware can send it in
	# this header so it does not land in access logs or referrers.
	my $rauth = $c->req->headers->header('X-Jawn-Authorization') || $c->param('authorization') || '';
	return undef unless $edt && $rauth;
	my $remote_raw = eval { return decode_base64($rauth) } || '';
	return undef unless length $remote_raw;
	my @pairs = ( [ $watch_settings->{'__shutup'}->{'patience'}, $watch_settings->{'__specs'}->{'authorization'} ] );
	my $prev = $watch_settings->{'__shutup'}->{'previous'};
	if (ref $prev eq 'HASH' && $prev->{'patience'} && $prev->{'authorization'} && (time() - ($prev->{'at'} || 0)) <= 3600) {
		push @pairs, [ $prev->{'patience'}, $prev->{'authorization'} ];
	}
	foreach my $pair ( @pairs ) {
		my ($patience, $auth) = @{$pair};
		next unless $patience && $auth;
		# Never interpolate a request value into a shell; the old
		# `echo $rauth | base64 --decode` let a crafted authorization run a
		# command. MIME::Base64 decodes the same bytes in-process.
		my $author_raw = eval { return decode_base64($auth) } || '';
		next unless length $author_raw;
		# A token must open under the real patience, never the legacy empty key.
		my $authorization = &subs::note_decrypter_strict($patience, $author_raw);
		my $remote_auth = &subs::note_decrypter_strict($patience, $remote_raw);
		if ($remote_auth && $authorization && secure_compare $remote_auth, $authorization) {
			$watch_settings->{'__shutup'} = undef;
			return $watch_settings;
		}
	}
	return undef;
}

sub ble_device_specs {
	# A device's __specs from its operator_door (which syncs): the durable id of
	# the machine it was paired to, and the address that machine last handed it.
	# Cached briefly, as it is asked on every send.
	my ($edt, $chip_id) = @_;
	return {} unless $chip_id;
	my $key = ($edt || 'watch') . '|' . $chip_id;
	my $now = time();
	my $c = $gb::ble_specs->{$key};
	return $c->[1] if $c && $now - $c->[0] <= 5;
	my $od = &subs::embedded_operator_door($edt || 'watch', $chip_id);
	my $op_d = eval { decode_json $od } || {};
	my $specs = $op_d->{'__specs'} || {};
	$gb::ble_specs->{$key} = [ $now, $specs ];
	return $specs;
}

# An embedded device reaches only this LAN. Host the fallback list and every
# re-home on addresses it can actually route to: never loopback, link-local,
# Tailscale/CGNAT, or the IETF 192.0.0.0/24 block (Android p2p/tun NICs and some
# VPNs sit there, and a board handed one goes silent). These are exactly the
# addresses that appear and vanish with a DHCP lease.
sub lan_address_ok {
	my ($ip) = @_;
	return 0 unless defined $ip && $ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
	return 0 if $ip =~ /^(?:0|127)\./;
	return 0 if $ip =~ /^169\.254\./;                                  # link-local
	return 0 if $ip =~ /^192\.0\.0\./;                                  # IETF protocol / p2p / tun
	return 0 if $ip =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;   # CGNAT / Tailscale
	return 0 if $ip eq '255.255.255.255';
	return 1;
}

sub embedded_homebase_ip {
	# The address an embedded device can actually reach. A machine's first
	# interface may be Tailscale (100.64/10), link-local or a p2p/tun address, and
	# a board can route none of them; handing it one leaves it unable to reach its
	# own homebase. Prefer a LAN address, and when the device reported an address,
	# the NIC on that device's subnet.
	my ($preferred, $address) = @_;
	$address ||= &subs::network_interface_reporter();
	return undef unless ref $address eq 'HASH';
	my @lan = grep { &lan_address_ok($_) }
		map { $address->{$_}->{'ip'} } keys %{$address};
	return undef unless @lan;
	my ($on_net) = grep {
		defined $preferred && length $preferred
			&& &subs::same_net_test($_, $preferred, '127.0.0.1') eq 'yes'
	} @lan;
	return $on_net || $lan[0];
}

sub house_nodes_list {
	# The House machines an embedded device may fall back to: this machine and
	# every peer with a LAN address, each with the manager ports a device dials.
	# It rides in Now Me, so a device holds a usable list even when mDNS does not
	# answer (and on a board that cannot browse mDNS at all).
	#
	# A device only reaches its own LAN, so when a device address is given only
	# machines on that subnet are offered.
	my ($device_ip) = @_;
	my $want_net;
	if ($device_ip && $device_ip =~ /^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$/) {
		$want_net = $1;
	}
	my (%seen, @nodes);
	my $add = sub {
		my ($ip, $port, $arm, $coms, $bestow, $name, $computer) = @_;
		return unless &subs::lan_address_ok($ip);
		return if $seen{$ip}++;
		if ($want_net) {
			my $net = $ip;
			$net =~ s/\.\d+$//;
			return unless $net eq $want_net;
		}
		# The offsets are this tree's convention (main +2/+3/+4); they answer
		# for a peer whose stored network row predates the explicit fields.
		$arm ||= ($port ? $port + 2 : undef);
		$bestow ||= ($port ? $port + 3 : undef);
		$coms ||= ($port ? $port + 4 : undef);
		return unless $arm && $arm > 0;
		push @nodes, {
			ip => $ip,
			arm => $arm + 0,
			coms => ($coms || 0) + 0,
			bestow => ($bestow || 0) + 0,
			name => $name || '',
			computer => $computer || '',
		};
	};
	my $config = &subs::config_reader();
	my $local_name = $config->{'name'} || '';
	my $addrs = &subs::network_interface_reporter();
	foreach my $nic ( keys %{$addrs} ) {
		my $a = $addrs->{$nic} || {};
		$add->($a->{'ip'}, $a->{'port'}, $a->{'arm_port'}, $a->{'coms_port'}, $a->{'bestow_port'}, $local_name, &ble_manager_file());
	}
	foreach my $rm ( @{ &subs::db_select('remote_machines')->hashes } ) {
		my $net = eval { decode_json $rm->{'network'} } || {};
		foreach my $nic ( keys %{$net} ) {
			my $a = $net->{$nic} || {};
			$add->($a->{'ip'}, $a->{'port'}, $a->{'arm_port'}, $a->{'coms_port'}, $a->{'bestow_port'}, $rm->{'manager_file'}, $rm->{'manager_file'});
		}
	}
	return \@nodes;
}

sub house_advertise_command {
	# The argv that publishes this machine on _jawnos-house._tcp. The embedded
	# devices browse that service when their stored homebase goes quiet; the
	# service carries the ports they dial, because the offsets are not something
	# a device should have to guess from the main port. Avahi (Linux) or dns-sd
	# (macOS) is chosen by JawnOS::Platform::Mdns.
	my $config = &subs::config_reader();
	my $name = $config->{'name'} || 'JawnOS';
	my $hostname = &subs::machine_hostname();
	my $purpose = &subs::device_setter();
	my $port = $ENV{PORT_AHOY} || $config->{'working_port'} || 45545;
	my $mesh = '';
	my ($db, $database) = &subs::database_grabber();
	$mesh = $database if $database;
	$mesh =~ s{.*/}{};
	$mesh =~ s/\.db$//i;
	my @txt = (
		'purpose=' . $purpose,
		'name=' . $name,
		'hostname=' . $hostname,
		'version=1',
		'mesh=' . $mesh,
	);
	# The stable identity, so an mDNS browser can match this advertisement to the
	# peer's remote_machines row instead of guessing from a hostname.
	push @txt, 'signatorial=' . &subs::signatorial_designer();
	push @txt, 'arm=' . $ENV{PORT_ARM} if $ENV{PORT_ARM};
	# The listener with the house-CA leaf; a peer that wants verified TLS dials it.
	push @txt, 'peer=' . $ENV{PORT_PEER} if $ENV{PORT_PEER};
	push @txt, 'coms=' . $ENV{PORT_COMS} if $ENV{PORT_COMS};
	push @txt, 'bestow=' . $ENV{PORT_BESTOW} if $ENV{PORT_BESTOW};
	push @txt, 'dock=' . $ENV{PORT_DOCK} if $ENV{PORT_DOCK};
	my $computer = eval { &Manager::manager_file_maker() };
	push @txt, 'computer=' . $computer if $computer;
	# The instance name is what a person sees in an mDNS browser; Avahi adds a
	# #2 itself if two machines share a name.
	require JawnOS::Platform::Mdns;
	return JawnOS::Platform::Mdns::publish_argv(
		'_jawnos-house._tcp', 'JawnOS ' . $name . ' (' . $hostname . ')', $port, \@txt);
}

sub house_advertise_supervise {
	my ($heartbeat) = @_;
	# Keep the publisher up for as long as this tree lives. A nested fork/exec is
	# used rather than a shell background job so the avahi child dies with the
	# supervisor (and the supervisor with President).
	#
	# Windows has no getppid, and an unprompted no-fork run has no parent hint:
	# parent_pid() answers 0, "unknown". A loop that waited for a parent it
	# cannot name would never end, so there is nothing to supervise there.
	# Loaded here rather than at compile time so this module still compiles
	# (perl -c from the repo root) without lib on @INC; the tree always has it.
	require JawnOS::Platform;
	# The body is a nested fork/exec. A platform without fork (Windows) would
	# fail the fork and retry it forever, so it has nothing to supervise either.
	return unless JawnOS::Platform::fork_available();
	my $ppid = JawnOS::Platform::parent_pid();
	return unless defined $ppid && $ppid =~ /^[0-9]+$/ && $ppid > 1;
	while ( JawnOS::Platform::parent_pid() == $ppid ) {
		my @cmd = &house_advertise_command();
		return unless @cmd;
		my $pid = fork();
		if (!defined $pid) { sleep 10; next; }
		if (!$pid) { exec @cmd; exit 1; }
		local $SIG{TERM} = sub { kill 'TERM', $pid; exit 0; };
		&house_advertise_wait($pid, $heartbeat);
		sleep 15;
	}
}

# Wait for the publisher without outliving the job's heartbeat lease. The
# publisher runs for the life of the tree, so a blocking waitpid() here would
# never return; the reaper would see the 5m lease go quiet, TERM a healthy
# advertise and "recover the tree" - a restart with no fault behind it. Poll,
# and let the job beat while its child is alive.
sub house_advertise_wait {
	my ($pid, $heartbeat) = @_;
	while (1) {
		my $got = waitpid($pid, POSIX::WNOHANG());
		return $got if $got == $pid || $got == -1;
		eval { $heartbeat->() } if ref $heartbeat eq 'CODE';
		select(undef, undef, undef, 0.25);
	}
}

sub ble_manager_file {
	# This machine's durable id, the same string a device's record names as its
	# "computer". Cached: manager_file_maker reads the database.
	my $now = time();
	return $gb::ble_mf->[1] if $gb::ble_mf && $now - $gb::ble_mf->[0] <= 10;
	my $mf = eval { &Manager::manager_file_maker() } || '';
	$gb::ble_mf = [ $now, $mf ];
	return $mf;
}

sub ble_machine_match {
	# A machine's durable id is '<who>@<mesh>.<computer>' (manager_file_maker).
	# The <mesh> segment is the database's base name, so renaming the database
	# (initial -> jawnos) silently retires every stored id: a device's record then
	# names a machine no row holds, ble_owns stops recognizing its own homebase, and
	# ble_homebase_alive treats the phantom as alive forever - so the real homebase
	# yields the device and nobody ever bridges it. Match on the parts that survive
	# a rename (the person and the computer name), so a rename does not strand a
	# device on a machine that is sitting right next to it.
	my ($a, $b) = @_;
	return 0 unless defined $a && defined $b && length $a && length $b;
	return 1 if $a eq $b;
	my ($aw, $amesh) = split /\@/, $a, 2;
	my ($bw, $bmesh) = split /\@/, $b, 2;
	return 0 unless defined $amesh && defined $bmesh;
	$amesh =~ s/^.*\.//;
	$bmesh =~ s/^.*\.//;
	return ($aw eq $bw && $amesh eq $bmesh) ? 1 : 0;
}

sub ble_owns {
	# Is this machine the device's homebase - the machine the person paired it
	# to? A watch is a one-link peripheral, so only the homebase should hold its
	# link. The pairing is recorded by the machine's durable id, not by an address,
	# so it survives that machine changing network - the address form is only a
	# fallback for older records. A device nobody has placed is ours.
	my ($edt, $chip_id) = @_;
	my $specs = &ble_device_specs($edt, $chip_id);
	my $who = $specs->{'computer'};
	if ($who) {
		my $mine = &ble_manager_file();
		return 0 unless $mine;
		# compare past a database rename, or a stale id makes the device look
		# like it belongs to a machine that no longer exists
		return &ble_machine_match($who, $mine) ? 1 : 0;
	}
	my $home = $specs->{'homebase'};
	return 1 unless $home;
	$home =~ s/:\d+$//;
	# Cache this machine's addresses for a moment: this runs on every send, and a
	# toggle fan-out asks once per watch.
	my $now = time();
	unless ($gb::ble_mine_ips && $now - ($gb::ble_mine_ips_at || 0) <= 5) {
		my $addrs = &subs::network_interface_reporter();
		$gb::ble_mine_ips = { map { ($addrs->{$_}->{'ip'} || '') => 1 } keys %{$addrs} };
		$gb::ble_mine_ips_at = $now;
	}
	return $gb::ble_mine_ips->{$home} ? 1 : 0;
}

sub ble_fallback_grace {
	# How long a device's homebase may be off the mesh before another machine
	# takes its watch over. The person wants the watch to stay on the machine it
	# was paired to, so the takeover must outlast a homebase that merely left the
	# LAN - a phone on cellular, a wifi roam, a machine that syncs in bursts. The
	# old ten-minute window grabbed the watch on every blink, which was the
	# tug-of-war the person saw between the phone and the laptop/tablet. Long
	# enough that only a homebase genuinely gone hands it over.
	return 900000;
}

sub ble_fallback_stop_grace {
	# A homebase that stopped on purpose - it marked itself, or the mesh marked it,
	# inactive - is gone now, not merely off the LAN: its jawn is down, so waiting
	# the full grace just strands the watch. A restart flips the row back to active
	# within seconds, so this short wait rides that out without handing the watch
	# over on a blip.
	return 180000;
}

sub ble_homebase_sighting {
	# The device's homebase as the mesh last knew it: the newest of its peer rows
	# (server_time) and whether that row was active. Held as a high-water mark per
	# (homebase, chip): the row flickers - a sync gap briefly serves a stale copy -
	# and a single stale read must not make a live homebase look gone, because that
	# flip is what let a second machine connect and steal the link. Keyed by the
	# homebase id, so a re-home to a fresh machine starts from its own row. undef
	# means no row names the machine, which the caller reads as alive.
	my ($edt, $chip_id) = @_;
	my $who = &ble_device_specs($edt, $chip_id)->{'computer'};
	return undef unless $who;
	my $key = $who . '|' . ($edt || 'watch') . '|' . $chip_id;
	my ($seen, $active);
	foreach my $rm ( @{ &subs::db_select('remote_machines')->hashes } ) {
		next unless &ble_machine_match($rm->{'manager_file'}, $who);
		my $t = ($rm->{'server_time'} || 0) + 0;
		next unless $t;
		if (!defined $seen || $t > $seen) {
			$seen = $t;
			$active = (($rm->{'connection'} || '') eq 'active') ? 1 : 0;
		}
	}
	return undef unless defined $seen;
	my $c = $gb::ble_hb_seen->{$key};
	$gb::ble_hb_seen->{$key} = [ $seen, $active ] if !$c || $seen > $c->[0];
	return $gb::ble_hb_seen->{$key};
}

sub ble_homebase_known {
	# Does the machine a device's record names still exist? A record written
	# before a machine was renamed (or before the person renamed the house's
	# database) can name a '<who>@<mesh>.<computer>' no machine answers to. That
	# id is stale, not a homebase that is merely off the LAN: treating it as
	# alive stranded the watch, because no machine owned its link and none would
	# take it. A machine that owns the device by its own id answers first.
	my ($edt, $chip_id) = @_;
	my $who = &ble_device_specs($edt, $chip_id)->{'computer'};
	return 0 unless defined $who && length $who;
	my $mine = &ble_manager_file();
	return 1 if $mine && &ble_machine_match($who, $mine);
	foreach my $rm ( @{ &subs::db_select('remote_machines')->hashes || [] } ) {
		return 1 if &ble_machine_match($rm->{'manager_file'}, $who);
	}
	return 0;
}

sub ble_homebase_alive {
	# Has the machine the device was paired to been gone long enough to stop
	# waiting for it? Its own peer row is the authority - not a ping of the address
	# it last had, which was wrong the moment that machine left the LAN (a phone on
	# cellular). A sighting counts until it is older than the grace: a deliberate
	# stop waits the short one, a homebase merely off the LAN (still marked active)
	# the long one. An id the mesh does not know is stale (a machine or person
	# was renamed), not a homebase that is merely off the LAN: treating it as
	# alive left nobody holding the link, which is what stranded the watch.
	my ($edt, $chip_id) = @_;
	return 1 unless &ble_device_specs($edt, $chip_id)->{'computer'};
	return 0 unless &ble_homebase_known($edt, $chip_id);
	my $seen = &ble_homebase_sighting($edt, $chip_id);
	return 1 unless defined $seen;
	my $grace = $seen->[1] ? &ble_fallback_grace() : &ble_fallback_stop_grace();
	return ((&subs::rightNow() - $seen->[0]) < $grace) ? 1 : 0;
}

sub ble_may_serve {
	# May this machine hold/serve the device's link right now? Its homebase may,
	# always: the watch stays on the machine it was paired to for as long as that
	# machine is on the mesh, which is what the person asked for. Only when the
	# homebase has dropped off the mesh may another machine take the watch over,
	# so a dead phone does not strand it. That machine serves WITHOUT re-homing,
	# so the stored pairing is untouched and the phone reclaims the watch the
	# moment its row comes back.
	my ($edt, $chip_id) = @_;
	return 1 if &ble_owns($edt, $chip_id);
	return 0 if &ble_homebase_alive($edt, $chip_id);
	return 1;
}

sub ble_chip_by_mac {
	# The chip a radio address belongs to, from the sightings every machine
	# keeps; used to name the device the bridge just linked to.
	my ($mac) = @_;
	return undef unless $mac;
	foreach my $d ( @{ &subs::db_select('devices')->hashes } ) {
		next unless $d->{'chip_ids'};
		foreach my $c ( @{ (eval { decode_json $d->{'chip_ids'} } || []) } ) {
			return $c if $c->{'bluetooth'} && &ble_link_key($c->{'bluetooth'}) eq &ble_link_key($mac);
		}
	}
	return undef;
}

sub ble_chip_record {
	# A chip id -> its fleet record (purpose, radio address, name), from any
	# machine's devices row. The relay router needs the purpose to apply the
	# same homebase rule as an ordinary send.
	my ($chip_id) = @_;
	return undef unless $chip_id;
	foreach my $d ( @{ &subs::db_select('devices')->hashes } ) {
		next unless $d->{'chip_ids'};
		foreach my $c ( @{ (eval { decode_json $d->{'chip_ids'} } || []) } ) {
			next unless $c->{'id'} && $c->{'id'} eq $chip_id;
			return { %{$c}, hostname => $d->{'hostname'} };
		}
	}
	return undef;
}

sub ble_relay_route {
	# Carry one device's message to another device (star-of-stars mesh).
	#
	# A watch on a phone's bridge can reach a board on the desktop's bridge: the
	# machine that heard the relay looks up the target, sends it over its own
	# bridge when it may serve that chip, and otherwise hands the same envelope to
	# every active peer. Only the machine allowed to serve the target sends it, so
	# the broadcast needs no homebase lookup and no reply.
	#
	# Envelope: {type:"relay", to:"<chip>", from:"<chip>", id:"<unique>",
	#            hops:N, message:{...}}
	# Loop protection is the message id plus a small hop budget.
	my ($relay, $opts) = @_;
	$opts ||= {};
	return 0 unless ref $relay eq 'HASH' && ($relay->{'type'} || '') eq 'relay';
	my $to = $relay->{'to'};
	my $inner = $relay->{'message'};
	return 0 unless $to && ref $inner eq 'HASH';
	my $hops = 0 + ($relay->{'hops'} || 0);
	return 0 if $hops > 6;
	my $id = $relay->{'id'} || &random_string_creator(18);
	my $now = time();
	foreach my $seen ( keys %{ $gb::ble_relay_seen || {} } ) {
		delete $gb::ble_relay_seen->{$seen} if $now - $gb::ble_relay_seen->{$seen} > 300;
	}
	return 0 if $gb::ble_relay_seen->{$id};
	$gb::ble_relay_seen->{$id} = $now;
	my $from = $relay->{'from'} || '';
	# addressed back to the sender: a loop, not a delivery
	return 0 if $from && $to eq $from;
	my $chip = &ble_chip_record($to);
	return 0 unless $chip && $chip->{'id'};
	my $edt = $chip->{'purpose'} || 'watch';
	my $envelope = {
		type => 'relay',
		from => $from,
		id => $id,
		hops => $hops + 1,
		message => $inner
	};
	if (&ble_may_serve($edt, $to) && $chip->{'bluetooth'}) {
		$log->info('BLE relay ' . ($from || '?') . ' -> ' . $to . ' (' . $edt . '), hop ' . ($hops + 1));
		&bluetooth_sender_async({
			intent => 'com.jawn.president.bt.connect',
			chip_id => $to,
			edt => $edt,
			message => $envelope
		});
		return 1;
	}
	return 0 if $opts->{'from_mesh'};
	my $me = &signatorial_designer();
	my $payload = encode_json({ %{$envelope}, to => $to });
	my $sent = 0;
	foreach my $rm ( @{ &remote_machine_lister({ connection => 'active' }) || [] } ) {
		next unless ref $rm eq 'HASH';
		my $sig = $rm->{'signatorial'} || '';
		next if !$sig || $sig eq $me;
		next unless $rm->{'ip'};
		my $hop = &subs::remote_useragent_maker({ rm => $rm, signatorial => $sig });
		next unless $hop && $hop->{'ua'} && $hop->{'manager'};
		my $res = eval {
			$hop->{'ua'}->inactivity_timeout(10)->post(
				$hop->{'manager'} . '/manager/ble/relay' => form => { payload => $payload }
			)->result;
		};
		$sent++ if $res && eval { $res->is_success };
	}
	$log->info('BLE relay ' . ($from || '?') . ' -> ' . $to . ': offered to ' . $sent . ' peer(s)') if $sent;
	return $sent ? 1 : 0;
}

sub ble_yield {
	# Hand a device that calls another machine home back to it: drop that
	# device's link so the homebase's bridge can take it. With several links in
	# one bridge the yield must name the radio - disconnecting the whole bridge
	# would drop a deck or board this machine is allowed to serve. Rate-limited
	# per chip, and run off the read loop so a flapping bridge cannot stall the
	# listener.
	my ($chip_id, $mac) = @_;
	return unless $chip_id;
	$mac ||= &ble_mac_for_chip($chip_id);
	my $now = &subs::rightNow();
	return if $gb::ble_yield_at->{$chip_id} && $now - $gb::ble_yield_at->{$chip_id} < 30000;
	$gb::ble_yield_at->{$chip_id} = $now;
	my $client = &ble_bridge_client();
	return unless $client;
	# If a MAC is named, make sure it really is this chip's radio before
	# releasing it; an unknown address must not take another link down.
	if ($mac) {
		my $linked = &ble_chip_by_mac($mac);
		return if $linked && $linked->{'id'} && $linked->{'id'} ne $chip_id;
	}
	$log->info('BLE yield ' . $chip_id . ($mac ? ' (' . $mac . ')' : '') . ': not its homebase, releasing that link');
	&subs::subprocessor(sub {
		if ($mac) { system($^X, $client, 'disconnect', $mac); }
		else { system($^X, $client, 'disconnect', '--all'); }
	}, { name => 'ble yield' });
}
# Direct ESP-NOW sightings reported by a board's /device_query. Each sighting
# is one board (anchor) hearing another board (peer) over the ESP-NOW radio;
# the board's own lease has already dropped stale peers, and the manager keeps
# a short window so a stopped poll cannot leave a stale link on the map.
our $ESPNOW_PEER_MS = 120_000;

sub espnow_peer_sightings {
	my ($args) = @_;
	$args ||= {};
	my $now = $args->{'now_ms'};
	$now = &subs::rightNow() unless defined $now && $now =~ /^\d+$/;
	my $embedded = ref $args->{'embedded'} eq 'ARRAY' ? $args->{'embedded'}
		: ref $args->{'decks'} eq 'ARRAY' ? $args->{'decks'}
		: (eval { &subs::embedded_levels_cached() } || []);
	my $window = (defined $args->{'window_ms'} && $args->{'window_ms'} =~ /^\d+$/)
		? $args->{'window_ms'} : $ESPNOW_PEER_MS;
	my %by_chip;
	foreach my $dev ( @{ (ref $embedded eq 'ARRAY' ? $embedded : []) } ) {
		next unless ref $dev eq 'HASH';
		my $chip = $dev->{'chip_id'} // '';
		$by_chip{$chip} = $dev if length $chip;
	}
	my @out;
	foreach my $dev ( values %by_chip ) {
		my $anchor = $dev->{'chip_id'} // '';
		my $es = $dev->{'espnow'};
		next unless ref $es eq 'HASH';
		my $seen = $dev->{'seen'};
		$seen = $now unless defined $seen && $seen =~ /^\d+$/ && $seen > 0;
		foreach my $peer ( @{ ref $es->{'peers'} eq 'ARRAY' ? $es->{'peers'} : [] } ) {
			next unless ref $peer eq 'HASH';
			my $pc = $peer->{'chip_id'} // '';
			next unless length $pc && $pc ne $anchor;
			my $age = $peer->{'age_ms'};
			next unless defined $age && $age =~ /^\d+$/ && $age <= $window;
			my $at = $seen - $age;
			$at = $now - $age if $at > $now;
			$at = 0 if $at < 0;
			my $other = $by_chip{$pc};
			push @out, {
				anchor => $anchor,
				anchor_name => $dev->{'name'} // '',
				peer => $pc,
				peer_name => ($other && defined $other->{'name'}) ? $other->{'name'} : '',
				purpose => (($peer->{'purpose'} // '') =~ /^\d+$/ ? $peer->{'purpose'} + 0 : 0),
				rssi => (defined $peer->{'rssi'} && $peer->{'rssi'} =~ /^-?\d+$/
					&& $peer->{'rssi'} >= -127 && $peer->{'rssi'} <= -1) ? $peer->{'rssi'} + 0 : undef,
				age_ms => $age + 0,
				at => $at,
				state => ($es->{'state'} // ''),
			};
		}
	}
	return [ sort { ($b->{'at'} // 0) <=> ($a->{'at'} // 0) } @out ];
}

# The P2P map: this machine, the house devices, and the links the peer mesh
# carries them over. Ultrasonic neighbours come from the chirp table (the place
# a peer lent and the roles it offers), BLE devices from the JawnOS BLE listing,
# and ESP-NOW from the peer sightings a board reports on /device_query. A roster
# machine with no mesh link yet still appears, because the map is the house's
# devices first and its transports second.
# Read another machine's own P2P map while the Network P2P tab is open. Each
# successful answer is cached briefly so the tab's poll does not hammer the
# peers, and a peer failure is cached longer so a sleeping phone is asked once
# per window instead of every few seconds. The peer route receives local=1 and
# does not fan out again.
sub _p2p_remote_zone_fetch {
	my ($rm, $args) = @_;
	$args ||= {};
	# Build the agent here rather than through peer_useragent: that helper's
	# route resolution can spend many seconds probing an absent LAN peer, and
	# the P2P tab polls every few seconds. remote_machine_lister already picked
	# the LAN/tailnet manager; a short timeout keeps a sleeping peer cheap.
	require Mojo::UserAgent;
	my ($secure_manager, $verified) = eval { &subs::peer_secure_url($rm, $rm->{'manager'} || '') };
	my $manager = $verified ? $secure_manager : ($rm->{'manager'} || '');
	my $base = eval { &subs::peer_manager_base($manager) } || '';
	return undef unless length $base;
	my $me = eval { &subs::signatorial_designer() } || '';
	my $url = $base . '/manager/network/p2p?signatorial=' . $me . '&local=1';
	my $ua = Mojo::UserAgent->new(
		connect_timeout   => $args->{'connect_timeout'} // 1,
		inactivity_timeout => $args->{'inactivity_timeout'} // 2,
		request_timeout   => $args->{'request_timeout'} // 3,
	);
	if ($verified) { &subs::peer_tls_verify($ua) } else { $ua->insecure(1) }
	$ua->on(start => sub { my ($ua, $tx) = @_; eval { &subs::peer_sign_request($tx->req) }; });
	my $res = eval { $ua->get($url)->result };
	return undef unless $res && $res->is_success;
	my $body = eval { decode_json($res->body) };
	return (ref $body eq 'HASH' && ($body->{'ok'} // 0)) ? $body : undef;
}

# A rough distance from the received frame amplitude and the sender's reported
# playback level (0..31). Speaker response and microphone gain vary, so this is
# an estimate for the map, not a survey: amplitude falls roughly with 1/distance.
sub _p2p_distance_m {
	my ($peak, $volume) = @_;
	return undef unless defined $peak && $peak =~ /^\d+$/ && $peak > 0;
	my $level = (defined $volume && $volume =~ /^\d+$/ && $volume > 0) ? $volume : 16;
	my $fraction = $level / 31;
	$fraction = 0.05 if $fraction < 0.05;
	my $reference = 9000 * $fraction;
	my $metres = $reference / $peak;
	$metres = 0.1 if $metres < 0.1;
	$metres = 50 if $metres > 50;
	return sprintf('%.1f', $metres) + 0;
}

# The same log-distance path-loss estimate Ble.pm puts on its listing rows,
# kept private here so the P2P map does not add a Loader export for a helper.
# Calibrated on the house's near-field readings (-46..-48 dBm at 0.3-0.5 m,
# -68 dBm at a few metres): -57 dBm at 1 m, exponent 2.0, clamped 0.1..50 m.
sub _p2p_ble_distance_m {
	my ($rssi) = @_;
	return undef unless defined $rssi && !ref $rssi && $rssi =~ /^-?\d+$/;
	$rssi += 0;
	return undef unless $rssi >= -127 && $rssi <= -1;
	my $metres = 10 ** ((-57 - $rssi) / (10 * 2.0));
	$metres = 0.1 if $metres < 0.1;
	$metres = 50 if $metres > 50;
	return sprintf('%.1f', $metres) + 0;
}

# The network map a roster row advertises for itself, decoded from the JSON
# column (or taken as-is from a mirror that arrived already decoded).
sub _p2p_machine_network {
	my ($rm) = @_;
	return {} unless ref $rm eq 'HASH';
	my $net = $rm->{'network'};
	return $net if ref $net eq 'HASH';
	return {} unless defined $net && !ref $net && length $net;
	my $decoded = eval { decode_json($net) };
	return ref $decoded eq 'HASH' ? $decoded : {};
}

# The tailnet's CGNAT range is the VPN path between machines.
sub _p2p_vpn_address {
	my ($ip) = @_;
	return 0 unless defined $ip && !ref $ip && length $ip;
	return $ip =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./ ? 1 : 0;
}

# A private address on a LAN the house can share: not loopback, link-local,
# the tailnet (that is the VPN path) or the USB gadget cable (192.168.7/24).
sub _p2p_lan_address {
	my ($ip) = @_;
	return 0 unless defined $ip && !ref $ip && $ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
	return 0 if &_p2p_vpn_address($ip);
	return 0 if $ip =~ /^(?:0\.|127\.|169\.254\.|192\.168\.7\.)/;
	return 1 if $ip =~ /^(?:10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)/;
	return 0;
}

# A VPN interface by name: Tailscale and the usual tun/wg/vpn names carry a
# private address that must not be mistaken for the house LAN.
sub _p2p_vpn_nic {
	my ($nic) = @_;
	return defined $nic && $nic =~ /^(?:tailscale|wg|tun|utun|vpn|ppp)/i ? 1 : 0;
}

# Every LAN and VPN address a roster row knows for itself: its direct columns,
# the interfaces its own network map advertised, and a literal manager host.
sub _p2p_machine_addresses {
	my ($rm) = @_;
	my (%lan, %vpn);
	return (\%lan, \%vpn) unless ref $rm eq 'HASH';
	my $add = sub {
		my ($ip, $vpn_nic) = @_;
		return unless defined $ip && !ref $ip && length $ip;
		if (&_p2p_vpn_address($ip) || $vpn_nic) { $vpn{$ip} = 1; return; }
		$lan{$ip} = 1 if &_p2p_lan_address($ip);
	};
	$add->($rm->{'lan_ip'});
	$add->($rm->{'ip'});
	$add->($rm->{'tailnet_ip'}, 1) if defined $rm->{'tailnet_ip'} && length $rm->{'tailnet_ip'};
	if (defined $rm->{'manager'} && $rm->{'manager'} =~ m{^https?://(\[[^\]]+\]|[^/:]+)}) {
		my $host = $1;
		$host =~ s/^\[|\]$//g;
		$add->($host) if $host =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
	}
	my $net = &_p2p_machine_network($rm);
	foreach my $nic (sort keys %{$net}) {
		next if $nic eq 'public_address';
		my $entry = $net->{$nic};
		next unless ref $entry eq 'HASH';
		$add->($entry->{'ip'}, &_p2p_vpn_nic($nic));
	}
	return (\%lan, \%vpn);
}

# This machine's own LAN and VPN addresses from the interface report. Only a
# peer on one of our LAN subnets is a LAN route; a tailnet address is a VPN
# route when this machine has a VPN interface of its own.
sub _p2p_self_addresses {
	my ($interfaces) = @_;
	my (%lan, %vpn);
	$interfaces = {} unless ref $interfaces eq 'HASH';
	foreach my $nic (keys %{$interfaces}) {
		my $entry = $interfaces->{$nic};
		next unless ref $entry eq 'HASH';
		my $ip = $entry->{'ip'};
		next unless defined $ip && !ref $ip && length $ip;
		if (&_p2p_vpn_address($ip) || &_p2p_vpn_nic($nic)) { $vpn{$ip} = 1; next; }
		$lan{$ip} = 1 if &_p2p_lan_address($ip);
	}
	return (\%lan, \%vpn);
}

# The codebase's same-network test: the first three IPv4 octets. Kept local so
# the P2P map does not need another Loader export for a one-line comparison.
sub _p2p_share_lan {
	my ($ip, $self_lan) = @_;
	return 0 unless defined $ip && $ip =~ /^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$/;
	my $net = $1;
	foreach my $me (keys %{ ref $self_lan eq 'HASH' ? $self_lan : {} }) {
		return 1 if $me =~ /^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$/ && $1 eq $net;
	}
	return 0;
}

sub p2p_network_zones {
	my ($args) = @_;
	$args ||= {};
	my $now = $args->{'now_ms'};
	$now = &subs::rightNow() unless defined $now && $now =~ /^\d+$/;
	my $as_list = sub {
		my ($value) = @_;
		return [] unless ref $value;
		my $list = eval { [ @{$value} ] };
		return ref $list eq 'ARRAY' ? $list : [];
	};
	my $machines = ref $args->{'machines'} ? &$as_list($args->{'machines'})
		: &$as_list(eval { &subs::remote_machine_lister() } || []);
	my $me = $args->{'signatorial'};
	$me = eval { &subs::signatorial_designer() } || '' unless defined $me && length $me;
	my $fetch = ref $args->{'fetch'} eq 'CODE' ? $args->{'fetch'} : undef;
	my $ok_ttl = $args->{'cache_ttl_ms'} // 4000;
	my $fail_ttl = $args->{'failure_ttl_ms'} // 20000;
	my (@zones, %seen);
	foreach my $rm (@{$machines}) {
		next unless ref $rm eq 'HASH';
		my $rsig = $rm->{'signatorial'} // '';
		next unless length $rsig;
		next if length $me && $rsig eq $me;
		next if $seen{$rsig}++;
		my $active = (($rm->{'connection'} // '') eq 'active');
		next unless $fetch || $active;
		next unless $fetch || length($rm->{'manager'} // '');
		my $cache;
		if (!$fetch && !$args->{'fresh'}) {
			$cache = eval { &subs::cache_get({ app => '__president', context => 'p2p_zone', subcontext => $rsig }) };
			if (ref $cache eq 'HASH' && ($cache->{'at'} // 0) > 0) {
				my $ttl = $cache->{'ok'} ? $ok_ttl : $fail_ttl;
				if (($cache->{'at'} + $ttl) > $now) {
					push @zones, $cache->{'map'}
						if $cache->{'ok'} && ref $cache->{'map'} eq 'HASH';
					next;
				}
			}
		}
		my $map = $fetch ? eval { $fetch->($rm, $args) }
			: &_p2p_remote_zone_fetch($rm, $args);
		my $ok = ref $map eq 'HASH' && ($map->{'ok'} // 0) ? 1 : 0;
		$map = undef unless $ok;
		unless ($fetch) {
			eval {
				&subs::cache_set(
					{ app => '__president', context => 'p2p_zone', subcontext => $rsig, warranty => '+1d' },
					{ at => $now, ok => $ok, map => $map },
				);
			};
		}
		push @zones, $map if $ok;
	}
	return \@zones;
}

sub p2p_network_map {
	my ($args) = @_;
	$args ||= {};
	my $now = $args->{'now_ms'};
	$now = &subs::rightNow() unless defined $now && $now =~ /^\d+$/;
	my $sig = $args->{'signatorial'};
	$sig = eval { &subs::signatorial_designer() } || '' unless defined $sig && length $sig;
	# A roster comes back as a blessed collection on a live machine, not a plain
	# ARRAY; dereference any list-like answer so the roster is never dropped.
	my $as_list = sub {
		my ($value) = @_;
		return [] unless ref $value;
		my $list = eval { [ @{$value} ] };
		return ref $list eq 'ARRAY' ? $list : [];
	};
	my $machines = ref $args->{'machines'} ? &$as_list($args->{'machines'}) : &$as_list(eval { &subs::remote_machine_lister() } || []);
	my $chirp = ref $args->{'chirp'} ? &$as_list($args->{'chirp'}) : &$as_list(eval { &subs::chirp_neighbours(undef, $now) } || []);
	my $ble = ref $args->{'ble'} ? &$as_list($args->{'ble'}) : &$as_list(eval { &subs::ble_device_listing() } || []);
	my $decks;
	if (ref $args->{'embedded'}) {
		$decks = &$as_list($args->{'embedded'});
	}
	elsif (ref $args->{'decks'}) {
		$decks = &$as_list($args->{'decks'});
	}
	else {
		my $found = eval { &subs::chirp_embedded_devices() };
		$found = eval { &subs::chirp_deck_devices() } unless defined $found && ref $found;
		$decks = &$as_list($found || []);
	}
	my $sent_events = ref $args->{'sent'} ? &$as_list($args->{'sent'}) : &$as_list(eval { &subs::chirp_sent_read() } || []);
	my $espnow = ref $args->{'espnow'} eq 'ARRAY' ? &$as_list($args->{'espnow'})
		: &$as_list(eval { &subs::espnow_peer_sightings({
			embedded => $args->{'embedded'}, decks => $args->{'decks'}, now_ms => $now,
		}) } || []);
	my $embedded_status = ref $args->{'embedded'} eq 'ARRAY' ? &$as_list($args->{'embedded'})
		: &$as_list(eval { &subs::embedded_levels_cached() } || []);
	my $zones_in = ref $args->{'zones'} ? &$as_list($args->{'zones'}) : [];
	my ($self_lan, $self_vpn);
	my $ensure_self_addresses = sub {
		return if defined $self_lan;
		my $interfaces = exists $args->{'interfaces'} ? $args->{'interfaces'}
			: (eval { &subs::network_interface_reporter() } || {});
		($self_lan, $self_vpn) = &_p2p_self_addresses($interfaces);
	};

	my $self_rating = $args->{'place_rating'};
	unless (defined $self_rating && $self_rating =~ /^[123]$/) {
		$self_rating = eval { &subs::visibility_site_rating() };
		$self_rating = 2 unless defined $self_rating && $self_rating =~ /^[123]$/;
	}
	my $self_place = &subs::chirp_place_type($self_rating);
	my $self_name = $args->{'self_name'};
	$self_name = eval { &subs::machine_hostname() } || '' unless defined $self_name && length $self_name;
	$self_name = ($config && $config->{'name'}) || 'JawnOS' unless defined $self_name && length $self_name;
	my $self_kind = $args->{'self_kind'};
	$self_kind = eval { &subs::device_setter() } || ($config && $config->{'device'}) || 'computer'
		unless defined $self_kind && length $self_kind;
	my @self_roles = eval { &subs::chirp_role_names(&subs::chirp_roles_this_machine()) };
	my $self_origin = eval { &subs::chirp_short_id($sig) } || 0;
	my $chirp_period = eval { &subs::chirp_send_period() } || 4;
	my $self = {
		id          => 'self',
		name        => $self_name,
		signatorial => $sig,
		origin      => $self_origin,
		kind        => $self_kind,
		place       => $self_place,
		place_rating => $self_rating + 0,
		roles       => \@self_roles,
		online      => 1,
	};

	my %dev;
	my @order;
	my @pings;
	my $ensure = sub {
		my ($id, %base) = @_;
		unless ($dev{$id}) {
			$dev{$id} = {
				id         => $id,
				name       => $base{'name'} // $id,
				kind       => $base{'kind'} // 'device',
				signatorial => $base{'signatorial'} // '',
				origin     => $base{'origin'} // 0,
				place      => $base{'place'} // '',
				online     => $base{'online'} ? 1 : 0,
				roster     => $base{'roster'} ? 1 : 0,
				transports => [],
			};
			push @order, $id;
		}
		return $dev{$id};
	};

	my (%by_origin, %by_host, %by_chip, %machine_lan, %machine_active);
	# A T-Deck or T-Watch in the house's embedded list has a chip id, not a
	# signatorial. Give it a node and map every candidate origin the hash can pick
	# to it, so a frame heard by the phone or the laptop names the same device.
	foreach my $deck (@{ (ref $decks eq 'ARRAY' ? $decks : []) }) {
		next unless ref $deck eq 'HASH' && defined $deck->{'chip_id'} && length $deck->{'chip_id'};
		my $kind = lc($deck->{'kind'} // '');
		my $purpose = lc($deck->{'purpose'} // '');
		my $is_watch = ($kind eq 'watch' || $purpose eq 'watch') ? 1 : 0;
		my $id = ($is_watch ? 'watch:' : 'deck:') . $deck->{'chip_id'};
		my $name = $deck->{'name'} || ($is_watch ? 'T-Watch' : 'T-Deck');
		my $row = $ensure->($id,
			name => $name, kind => ($is_watch ? 'watch' : 'teletype'),
			origin => &subs::chirp_embedded_origin($deck->{'chip_id'}, $self_origin % $chirp_period, $chirp_period),
			online => 0, roster => 0);
		$by_chip{$deck->{'chip_id'}} = $row;
		my @origins;
		eval { @origins = &subs::chirp_embedded_origins($deck->{'chip_id'}); };
		foreach my $origin (@origins) {
			$by_origin{$origin} = $row if $origin;
		}
	}
	foreach my $rm (@{ (ref $machines eq 'ARRAY' ? $machines : []) }) {
		next unless ref $rm eq 'HASH';
		my $msig = $rm->{'signatorial'} // '';
		next if length $msig && $msig eq $sig;
		my $origin = length $msig ? (eval { &subs::chirp_short_id($msig) } || 0) : 0;
		my $host = $rm->{'hostname'} || $rm->{'fqdn'} || $rm->{'ip'} || $msig || 'machine';
		my $id = length $msig ? "machine:$msig" : 'machine:' . lc $host;
		my $row = $ensure->($id,
			name => $host,
			kind => ($rm->{'device'} || 'computer'),
			signatorial => $msig,
			origin => $origin,
			online => (($rm->{'connection'} || '') eq 'active' ? 1 : 0),
			roster => 1,
		);
		$by_origin{$origin} = $row if $origin;
		foreach my $key (qw(hostname fqdn ip)) {
			next unless defined $rm->{$key} && length $rm->{$key};
			$by_host{lc $rm->{$key}} = $row;
		}
		# The machine's LAN and VPN routes from here. The link is drawn from
		# the centre to the peer, and the peer's own zone carries the links it
		# sees between itself and the other machines.
		my ($peer_lan, $peer_vpn) = &_p2p_machine_addresses($rm);
		if (keys %{$peer_lan}) {
			$machine_lan{$id} = [ sort keys %{$peer_lan} ];
			$machine_active{$id} = (($rm->{'connection'} // '') eq 'active') ? 1 : 0;
		}
		if (%{$peer_lan} || %{$peer_vpn}) {
			$ensure_self_addresses->();
			my $t_state = (($rm->{'connection'} // '') eq 'active') ? 'connected' : 'known';
			my ($lan_ip) = grep { &_p2p_share_lan($_, $self_lan) } sort keys %{$peer_lan};
			my ($vpn_ip) = sort keys %{$peer_vpn};
			if (defined $lan_ip) {
				push @{$row->{'transports'}}, {
					id => 'lan', state => $t_state, ip => $lan_ip,
					direct => ($t_state eq 'connected' ? 1 : 0),
				};
			}
			if (defined $vpn_ip && keys %{$self_vpn}) {
				push @{$row->{'transports'}}, {
					id => 'vpn', state => $t_state, ip => $vpn_ip,
					direct => ($t_state eq 'connected' ? 1 : 0),
				};
			}
		}
	}

	foreach my $n (@{ (ref $chirp eq 'ARRAY' ? $chirp : []) }) {
		next unless ref $n eq 'HASH';
		my $origin = $n->{'origin'};
		next unless defined $origin && $origin =~ /^\d+$/ && $origin > 0;
		my $row = $by_origin{$origin};
		unless ($row) {
			my $name = defined $n->{'name'} && length $n->{'name'} ? $n->{'name'} : sprintf('Chirp %04X', $origin);
			$row = $ensure->("chirp:$origin",
				name => $name, kind => 'device', origin => $origin,
				online => 1, roster => 0);
			$by_origin{$origin} = $row;
		}
		my $rating = $n->{'rating'} // 0;
		my $place = defined $n->{'place'} && length $n->{'place'}
			? $n->{'place'} : &subs::chirp_place_type($rating);
		$row->{'place'} = $place if length $place;
		my $relayed = $n->{'relayed'} ? 1 : 0;
		my $near = (($n->{'direct_until'} // 0) > $now || (!$relayed && ($n->{'near'} // 0))) ? 1 : 0;
		my $t_state = $near && !$relayed ? 'near' : ($relayed ? 'relayed' : 'heard');
		my $role_names = [ &subs::chirp_role_names($n->{'roles'} // 0) ];
		my $heard = $n->{'heard_at'} // 0;
		my $slot = $n->{'slot'} // 0;
		my $level_peak = $n->{'level_peak'} // 0;
		my $level_rms = $n->{'level_rms'} // 0;
		my $volume = $n->{'volume'} // 0;
		my $distance_m = &_p2p_distance_m($level_peak, $volume);
		push @{$row->{'transports'}}, {
			id           => 'ultrasonic',
			state        => $t_state,
			direct       => $near && !$relayed ? 1 : 0,
			relayed      => $relayed,
			quality      => $n->{'quality'} // 0,
			roles        => $n->{'roles'} // 0,
			role_names   => $role_names,
			device_state => &subs::chirp_state_name($n->{'state'} // 0),
			slot         => $slot,
			heard_at     => $heard,
			until        => $n->{'until'} // 0,
			place        => $place,
			level_peak   => $level_peak,
			level_rms    => $level_rms,
			volume       => $volume,
			distance_m   => $distance_m,
		};
		push @pings, {
			id        => join(':', 'ultrasonic', $row->{'id'}, $heard, $slot),
			transport => 'ultrasonic',
			device    => $row->{'id'},
			name      => $row->{'name'},
			at        => $heard,
			state     => $t_state,
			place     => $place,
			roles     => $role_names,
			relayed   => $relayed,
			quality   => $n->{'quality'} // 0,
			slot      => $slot,
			level_peak => $level_peak,
			level_rms  => $level_rms,
			volume     => $volume,
			distance_m => $distance_m,
		};
		$row->{'online'} = 1 if $near;
	}

	foreach my $b (@{ (ref $ble eq 'ARRAY' ? $ble : []) }) {
		next unless ref $b eq 'HASH';
		my $bid = $b->{'id'} || $b->{'address'} || '';
		next unless length $bid;
		my $host = $b->{'hostname'} || '';
		# A BLE radio belonging to a known embedded deck/watch joins that node
		# by chip id instead of becoming a second ble:<chip> node on the map.
		my $row = $by_chip{$bid};
		$row ||= length $host ? $by_host{lc $host} : undef;
		unless ($row) {
			my $name = $b->{'name'} || $host || $bid;
			$row = $ensure->("ble:$bid",
				name => $name, kind => 'device', online => 1, roster => 0);
		}
		my $seen_at = $b->{'ble_seen'} // 0;
		my $rssi;
		if (defined $b->{'rssi'} && !ref $b->{'rssi'} && $b->{'rssi'} =~ /^-?\d+$/) {
			my $value = $b->{'rssi'} + 0;
			$rssi = $value if $value >= -127 && $value <= -1;
		}
		my $distance_m;
		my $rssi_seen = $b->{'rssi_seen'};
		my $rssi_fresh = defined $rssi_seen && !ref $rssi_seen && $rssi_seen =~ /^\d+$/
			&& $rssi_seen > 0 && $rssi_seen <= $now && ($now - $rssi_seen) <= 15 * 60 * 1000;
		if (!$rssi_fresh) {
			# Stale scan RSSIs (ble_seen can be refreshed by a connection) are not
			# a distance reading; leave distance_m off so the map does not guess.
		}
		elsif (defined $b->{'distance_m'} && !ref $b->{'distance_m'} && $b->{'distance_m'} =~ /^\d+(?:\.\d+)?$/ && $b->{'distance_m'} > 0) {
			$distance_m = sprintf('%.1f', $b->{'distance_m'}) + 0;
		}
		else {
			$distance_m = &_p2p_ble_distance_m($rssi);
		}
		my %ble_extra = (
			(defined $rssi ? (rssi => $rssi) : ()),
			(defined $distance_m ? (distance_m => $distance_m) : ()),
		);
		push @{$row->{'transports'}}, {
			id      => 'ble',
			state   => 'seen',
			address => $bid,
			seen    => $b->{'seen_display'} // '',
			seen_at => $seen_at,
			%ble_extra,
		};
		push @pings, {
			id        => join(':', 'ble', $bid, $seen_at),
			transport => 'ble',
			device    => $row->{'id'},
			name      => $row->{'name'},
			at        => $seen_at,
			state     => 'seen',
			place     => $row->{'place'} // '',
			address   => $bid,
			%ble_extra,
		};
		$row->{'online'} = 1;
	}

	foreach my $ev (@{ (ref $sent_events eq 'ARRAY' ? $sent_events : []) }) {
		next unless ref $ev eq 'HASH';
		my $at = $ev->{'at'};
		next unless defined $at && $at =~ /^\d+$/ && $at > 0;
		next if $now - $at > 300_000;
		my $device = $ev->{'device'} || 'self';
		my $row = $device eq 'self' ? undef : $dev{$device};
		my $target = $device eq 'self' ? 'self' : ($row ? $device : 'self');
		my $name = $ev->{'name'} || ($target eq 'self' ? $self_name : ($row ? $row->{'name'} : $self_name));
		my $place = defined $ev->{'place'} && length $ev->{'place'}
			? $ev->{'place'} : &subs::chirp_place_type($ev->{'rating'} // 0);
		my $role_names = ref $ev->{'role_names'} eq 'ARRAY'
			? $ev->{'role_names'} : [ &subs::chirp_role_names($ev->{'roles'} // 0) ];
		if ($row) {
			$row->{'online'} = 1;
			$row->{'place'} = $place if length $place && !length($row->{'place'} // '');
			unless (grep { ($_->{'id'} // '') eq 'ultrasonic' } @{$row->{'transports'}}) {
				push @{$row->{'transports'}}, {
					id => 'ultrasonic', state => 'sent', direct => 0, relayed => 0,
					quality => 0, roles => $ev->{'roles'} // 0, role_names => $role_names,
					slot => $ev->{'slot'} // 0, heard_at => 0, until => 0, place => $place, sent => 1,
				};
			}
		}
		push @pings, {
			id        => join(':', 'sent', $target, $at, $ev->{'slot'} // 0, $ev->{'seq'} // 0),
			transport => 'ultrasonic',
			device    => $target,
			self      => $target eq 'self' ? 1 : 0,
			name      => $name,
			at        => $at,
			state     => 'sent',
			place     => $place,
			roles     => $role_names,
			quality   => 0,
			slot      => $ev->{'slot'} // 0,
		};
	}

	# Other machines' local readings. Each fetched zone is the map that machine
	# sees on its own; merge its devices, links and pings into this map with the
	# reporting machine named as the link's `from`, so a Watch beside the Phone
	# and a T-Deck beside the Table all appear even when this machine hears none
	# of them. The same pass carries BLE and ESP-NOW links from a zone.
	my @zones_out;
	my @extra_links;
	# Two roster machines advertising an address on the same private LAN can
	# reach each other directly, even when this machine reaches them over VPN.
	my @lan_ids = sort grep { ref $machine_lan{$_} eq 'ARRAY' && @{$machine_lan{$_}} } keys %machine_lan;
	for my $i (0 .. $#lan_ids) {
		for my $j ($i + 1 .. $#lan_ids) {
			my ($a, $b) = ($lan_ids[$i], $lan_ids[$j]);
			my ($a_ip, $b_ip);
			PAIR: for my $x (@{$machine_lan{$a}}) {
				for my $y (@{$machine_lan{$b}}) {
					if (&_p2p_share_lan($x, { $y => 1 })) {
						($a_ip, $b_ip) = ($x, $y);
						last PAIR;
					}
				}
			}
			next unless defined $a_ip;
			push @extra_links, {
				from => $a, to => $b, transport => 'lan',
				state => (($machine_active{$a} && $machine_active{$b}) ? 'connected' : 'known'),
				ip => $b_ip,
			};
		}
	}
	my %zone_seen;
	my %sig_to_device;
	$sig_to_device{$sig} = 'self' if length $sig;
	my %origin_to_device;
	foreach my $o (keys %by_origin) {
		my $row = $by_origin{$o};
		next unless ref $row eq 'HASH' && defined $row->{'id'};
		$origin_to_device{$o} = $row->{'id'};
	}
	foreach my $did (keys %dev) {
		my $row = $dev{$did};
		next unless ref $row eq 'HASH';
		my $ms = $row->{'signatorial'} // '';
		$sig_to_device{$ms} = $did if length $ms && !exists $sig_to_device{$ms};
		my $mo = $row->{'origin'} // 0;
		$origin_to_device{$mo} = $did if $mo > 0 && !exists $origin_to_device{$mo};
	}
	foreach my $zone (@{$zones_in}) {
		next unless ref $zone eq 'HASH' && ($zone->{'ok'} // 0);
		my $zs = ref $zone->{'self'} eq 'HASH' ? $zone->{'self'} : {};
		my $zsig = $zs->{'signatorial'} // '';
		next if length $zsig && $zsig eq $sig;
		my $zname = $zs->{'name'} // $zsig // 'Machine';
		my $zid;
		if (length $zsig && exists $sig_to_device{$zsig}) { $zid = $sig_to_device{$zsig}; }
		elsif (length $zsig) { $zid = "machine:$zsig"; }
		else { $zid = 'machine:' . lc $zname; }
		next if $zid eq 'self' || $zone_seen{$zid}++;
		my $zrow = $dev{$zid};
		unless ($zrow) {
			my $zorigin = length $zsig ? (eval { &subs::chirp_short_id($zsig) } || 0) : 0;
			$zrow = $ensure->($zid,
				name => $zname, kind => ($zs->{'kind'} || 'computer'),
				signatorial => $zsig, origin => $zorigin,
				online => 1, roster => 1);
		}
		$sig_to_device{$zsig} = $zid if length $zsig && !exists $sig_to_device{$zsig};
		$zname = $zrow->{'name'} if defined $zrow->{'name'} && length $zrow->{'name'};
		$zrow->{'online'} = 1 if ($zs->{'online'} // 1);
		$zrow->{'place'} = $zs->{'place'}
			if length($zs->{'place'} // '') && !length($zrow->{'place'} // '');
		if (($zs->{'origin'} // 0) > 0 && !exists $origin_to_device{$zs->{'origin'}}) {
			$origin_to_device{$zs->{'origin'}} = $zid;
		}
		my %zmap = ( self => $zid );
		my %zone_device_ids;
		foreach my $rd (@{ ref $zone->{'devices'} eq 'ARRAY' ? $zone->{'devices'} : [] }) {
			next unless ref $rd eq 'HASH';
			my $rid0 = defined $rd->{'id'} ? $rd->{'id'} : '';
			next unless length $rid0;
			my $rsig = $rd->{'signatorial'} // '';
			my $cid;
			if (length $rsig && $rsig eq $sig) { $cid = 'self'; }
			elsif (length $rsig && exists $sig_to_device{$rsig}) { $cid = $sig_to_device{$rsig}; }
			elsif (($rd->{'origin'} // 0) > 0 && exists $origin_to_device{$rd->{'origin'}}) { $cid = $origin_to_device{$rd->{'origin'}}; }
			elsif ($rid0 eq 'self') { $cid = $zid; }
			elsif (exists $dev{$rid0}) { $cid = $rid0; }
			elsif ($rid0 =~ /^ble:(.+)$/ && $by_chip{$1}) { $cid = $by_chip{$1}->{'id'}; }
			elsif (length $rsig) { $cid = "machine:$rsig"; }
			else { $cid = $rid0; }
			my $crow;
			if ($cid ne 'self') {
				$crow = $dev{$cid};
				unless ($crow) {
					my $rorigin = ($rd->{'origin'} // 0) > 0 ? $rd->{'origin'}
						: (length $rsig ? (eval { &subs::chirp_short_id($rsig) } || 0) : 0);
					$crow = $ensure->($cid,
						name => ($rd->{'name'} // $cid), kind => ($rd->{'kind'} // 'device'),
						signatorial => $rsig, origin => $rorigin,
						online => ($rd->{'online'} ? 1 : 0),
						roster => ($rd->{'roster'} ? 1 : 0));
				}
				$crow->{'online'} = 1 if ($rd->{'online'} // 0);
				$crow->{'place'} = $rd->{'place'}
					if length($rd->{'place'} // '') && !length($crow->{'place'} // '');
				$sig_to_device{$rsig} = $cid if length $rsig && !exists $sig_to_device{$rsig};
				$origin_to_device{$rd->{'origin'}} = $cid
					if ($rd->{'origin'} // 0) > 0 && !exists $origin_to_device{$rd->{'origin'}};
				$zone_device_ids{$cid} = 1 unless $cid eq $zid;
			}
			$zmap{$rid0} = $cid;
			foreach my $t (@{ ref $rd->{'transports'} eq 'ARRAY' ? $rd->{'transports'} : [] }) {
				next unless ref $t eq 'HASH' && defined $t->{'id'};
				if ($cid eq 'self') {
					push @extra_links, {
						from => $zid, to => 'self', transport => $t->{'id'},
						state => $t->{'state'}, direct => $t->{'direct'} // 0,
						relayed => $t->{'relayed'} // 0, quality => $t->{'quality'} // 0,
						place => $t->{'place'} // '', reporter => $zname,
						(defined $t->{'rssi'} ? (rssi => $t->{'rssi'}) : ()),
						(defined $t->{'distance_m'} ? (distance_m => $t->{'distance_m'}) : ()),
						(defined $t->{'ip'} ? (ip => $t->{'ip'}) : ()),
					};
					next;
				}
				my %copy = %{$t};
				$copy{'from'} = $zid;
				$copy{'reporter'} = $zname;
				$copy{'local'} = 0;
				push @{$crow->{'transports'}}, \%copy;
			}
		}
		foreach my $rp (@{ ref $zone->{'pings'} eq 'ARRAY' ? $zone->{'pings'} : [] }) {
			next unless ref $rp eq 'HASH';
			my $rpid = defined $rp->{'device'} ? $rp->{'device'} : '';
			next unless length $rpid;
			my $at = $rp->{'at'} // 0;
			next unless $at =~ /^\d+$/ && $at > 0 && $now - $at <= 300_000;
			my $cid = $zmap{$rpid};
			unless (defined $cid) {
				if ($rpid eq 'self') { $cid = $zid; }
				elsif (length($rp->{'signatorial'} // '') && exists $sig_to_device{$rp->{'signatorial'}}) { $cid = $sig_to_device{$rp->{'signatorial'}}; }
				elsif (($rp->{'origin'} // 0) > 0 && exists $origin_to_device{$rp->{'origin'}}) { $cid = $origin_to_device{$rp->{'origin'}}; }
				elsif (exists $dev{$rpid}) { $cid = $rpid; }
				else {
					$cid = $rpid;
					if ($cid ne 'self' && !$dev{$cid}) {
						$ensure->($cid, name => ($rp->{'name'} // $cid), kind => 'device', online => 1, roster => 0);
					}
				}
				$zmap{$rpid} = $cid;
			}
			my %ping = %{$rp};
			$ping{'id'} = join(':', 'zone', (length $zsig ? $zsig : $zid), ($rp->{'id'} // ''), $at);
			$ping{'device'} = $cid;
			$ping{'reporter'} = $zid;
			$ping{'reporter_name'} = $zname;
			$ping{'self'} = 0;
			push @pings, \%ping;
		}
		push @zones_out, {
			id => $zid,
			name => $zname,
			signatorial => $zsig,
			kind => ($zs->{'kind'} // 'computer'),
			place => ($zs->{'place'} // $zrow->{'place'} // ''),
			place_rating => ($zs->{'place_rating'} // 0),
			online => 1,
			local => 0,
			devices => [ sort keys %zone_device_ids ],
			generated_at => ($zone->{'generated_at'} // $now),
		};
	}

	# Direct ESP-NOW links a board reported on /device_query: the reporter is one
	# end of the radio link and the peer is the other, so both are in the same
	# place. Keep one link per pair (newest sighting wins) and draw it from the
	# reporting board's node to the peer.
	my %espnow_link_seen;
	foreach my $ev ( @{ $espnow || [] } ) {
		next unless ref $ev eq 'HASH';
		my $anchor_chip = $ev->{'anchor'} // '';
		my $peer_chip = $ev->{'peer'} // '';
		next unless length $anchor_chip && length $peer_chip && $anchor_chip ne $peer_chip;
		my $anchor_row = $by_chip{$anchor_chip};
		next unless $anchor_row;
		my $peer_row = $by_chip{$peer_chip};
		unless ($peer_row) {
			my $purpose = ($ev->{'purpose'} // 0) + 0;
			my $is_watch = $purpose == 1 ? 1 : 0;
			my $pid = ($is_watch ? 'watch:' : 'deck:') . $peer_chip;
			$peer_row = $ensure->($pid,
				name => ($ev->{'peer_name'} || $peer_chip),
				kind => ($is_watch ? 'watch' : 'teletype'),
				online => 1, roster => 0);
			$by_chip{$peer_chip} = $peer_row;
		}
		my $anchor_id = $anchor_row->{'id'};
		my $peer_id = $peer_row->{'id'};
		next if $anchor_id eq $peer_id;
		next if $espnow_link_seen{"$anchor_id:$peer_id"}++;
		my $rssi = $ev->{'rssi'};
		$rssi = undef unless defined $rssi && $rssi =~ /^-?\d+$/ && $rssi >= -127 && $rssi <= -1;
		my $distance_m = defined $rssi ? &_p2p_ble_distance_m($rssi) : undef;
		my $at = $ev->{'at'};
		$at = $now unless defined $at && $at =~ /^\d+$/ && $at > 0;
		my $place = $peer_row->{'place'} // '';
		my $reporter = $anchor_row->{'name'} // '';
		my %extra = (
			(defined $rssi ? (rssi => $rssi + 0) : ()),
			(defined $distance_m ? (distance_m => $distance_m) : ()),
		);
		push @{$peer_row->{'transports'}}, {
			id => 'espnow', state => 'near', direct => 1, relayed => 0,
			quality => 0, place => $place, from => $anchor_id, reporter => $reporter,
			%extra,
		};
		$peer_row->{'online'} = 1;
		push @extra_links, {
			from => $anchor_id, to => $peer_id, transport => 'espnow',
			state => 'near', direct => 1, relayed => 0, quality => 0,
			place => $place, reporter => $reporter, %extra,
		};
		push @pings, {
			id => join(':', 'espnow', $anchor_id, $peer_id, $at),
			transport => 'espnow',
			device => $peer_id,
			name => $peer_row->{'name'},
			at => $at,
			state => 'near',
			place => $place,
			reporter => $anchor_id,
			reporter_name => $reporter,
			%extra,
		};
	}

	my @devices;
	my %counts = (ultrasonic => 0, ble => 0, espnow => 0, lan => 0, vpn => 0);
	foreach my $id (@order) {
		my $d = $dev{$id};
		my %seen_id;
		$d->{'transports'} = [ grep { !$seen_id{ ($_->{'from'} // 'self') . ':' . ($_->{'id'} // '') }++ } @{$d->{'transports'}} ];
		foreach my $t (@{$d->{'transports'}}) {
			$counts{$t->{'id'}}++ if exists $counts{$t->{'id'}};
		}
		push @devices, $d;
	}
	@devices = sort {
		my $an = (grep { $_->{'id'} eq 'ultrasonic' } @{$a->{'transports'}}) ? 1 : 0;
		my $bn = (grep { $_->{'id'} eq 'ultrasonic' } @{$b->{'transports'}}) ? 1 : 0;
		$bn <=> $an
			|| ($b->{'online'} // 0) <=> ($a->{'online'} // 0)
			|| lc($a->{'name'} // '') cmp lc($b->{'name'} // '')
	} @devices;

	my @links;
	foreach my $d (@devices) {
		foreach my $t (@{$d->{'transports'}}) {
			push @links, {
				from => ($t->{'from'} // 'self'), to => $d->{'id'}, transport => $t->{'id'}, state => $t->{'state'},
				direct => $t->{'direct'} // 0, relayed => $t->{'relayed'} // 0,
				quality => $t->{'quality'} // 0, place => $t->{'place'} // '',
				reporter => $t->{'reporter'} // '',
				(defined $t->{'rssi'} ? (rssi => $t->{'rssi'}) : ()),
				(defined $t->{'distance_m'} ? (distance_m => $t->{'distance_m'}) : ()),
				(defined $t->{'ip'} ? (ip => $t->{'ip'}) : ()),
			};
		}
	}
	push @links, @extra_links;
	# LAN and VPN are symmetric: both ends can report the same route, and a
	# peer's zone can echo the link this machine already drew. Keep the first
	# (this machine's own view) so one connection does not draw twice.
	my %route_seen;
	@links = grep {
		my $t = $_->{'transport'} // '';
		if ($t eq 'lan' || $t eq 'vpn') {
			my ($a, $b) = ($_->{'from'} // 'self', $_->{'to'} // '');
			($a, $b) = sort ($a, $b);
			!$route_seen{join('|', $a, $b, $t)}++;
		}
		else { 1 }
	} @links;

	my $mesh_on = $args->{'ultrasonic_state'};
	unless (defined $mesh_on && length $mesh_on) {
		my $setting = eval { &subs::chirp_setting_on('chirp_mesh') };
		$mesh_on = (defined $setting ? $setting : 1) ? 'on' : 'off';
	}
	my $ble_on = $args->{'ble_state'};
	unless (defined $ble_on && length $ble_on) {
		my $enabled = eval { &subs::ble_bridge_enabled() };
		$ble_on = (defined $enabled ? $enabled : 1) ? 'on' : 'off';
	}
	my $espnow_state = $args->{'espnow_state'};
	unless (defined $espnow_state && length $espnow_state) {
		my ($seen_board, $ready_board, $off_board) = (0, 0, 0);
		foreach my $list ( $decks || [], $embedded_status || [] ) {
			foreach my $d ( @{$list} ) {
				next unless ref $d eq 'HASH';
				my $e = $d->{'espnow'};
				next unless ref $e eq 'HASH';
				$seen_board = 1;
				$ready_board = 1 if $e->{'ready'} || ($e->{'state'} // '') eq 'on';
				$off_board = 1 if ($e->{'state'} // '') eq 'off';
			}
		}
		$espnow_state = $ready_board ? 'on' : ($seen_board && $off_board) ? 'off' : 'planned';
	}
	my %local_seen;
	foreach my $l (@links) {
		$local_seen{$l->{'to'}} = 1 if ($l->{'from'} // 'self') eq 'self';
	}
	unshift @zones_out, {
		id => 'self',
		name => $self_name,
		signatorial => $sig,
		kind => $self_kind,
		place => $self_place,
		place_rating => $self_rating + 0,
		online => 1,
		local => 1,
		devices => [ sort keys %local_seen ],
		generated_at => $now,
	};
	@pings = sort { ($b->{'at'} // 0) <=> ($a->{'at'} // 0) } grep {
		ref $_ eq 'HASH' && ($_->{'at'} // 0) > 0
	} @pings;
	@pings = @pings[0 .. 39] if scalar(@pings) > 40;

	return {
		ok           => 1,
		generated_at => $now,
		self         => $self,
		transports   => [
			{ id => 'ultrasonic', state => $mesh_on, peers => $counts{'ultrasonic'} },
			{ id => 'espnow', state => $espnow_state, peers => $counts{'espnow'} },
			{ id => 'ble', state => $ble_on, peers => $counts{'ble'} },
			{ id => 'lan', state => ((defined $self_lan && keys %{$self_lan}) ? 'on' : 'off'), peers => $counts{'lan'} },
			{ id => 'vpn', state => ((defined $self_vpn && keys %{$self_vpn}) ? 'on' : 'off'), peers => $counts{'vpn'} },
		],
		devices => \@devices,
		links   => \@links,
		pings   => \@pings,
		zones   => \@zones_out,
	};
}

1;
