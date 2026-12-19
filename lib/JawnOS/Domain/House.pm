package subs;

# House: extracted from subroutines.pl (package subs). Loaded on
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
use JawnOS::Platform::Process ();
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $config;
our $device;
our %lan_reply_at;
our %lan_presence_fingerprint;
our %lan_presence_last_at;
our $lan_reply_beacon;
our %m;

# ---- public naming ---------------------------------------------------------
# config.json's `domain` is an address, not a name: it is the loopback the house
# calls itself on, so it is deliberately not a public name. The public side
# lives in two synced settings: the house domain (the wildcard's zone and the
# WebAuthn RP ID) and a per-device map, keyed by signatorial, of the name each
# machine answers on. The map is written once from any machine and read by each
# device for its own entry, so a name never has to be typed on the device
# itself.
sub house_domain {
	my $v = &setting_grabber({ app => '__president', setting => 'house_domain', device => 'all' });
	return '' unless defined $v && length $v;
	$v =~ s/^\s+|\s+$//g;
	$v =~ s{^https?://}{}i;
	$v =~ s{/.*$}{};
	$v =~ s{:\d+$}{};
	return lc $v;
}

sub device_hosts {
	my $raw = &setting_grabber({ app => '__president', setting => 'device_hosts', device => 'all' });
	# Older houses wrote the one house-wide map against the machine's device
	# class instead of `all`. Read it back from there rather than advertising no
	# public name at all, which made a peer's ticket fall back to its literal IP
	# and fail the public certificate's name check.
	if (!defined $raw || $raw eq '') {
		$raw = &setting_grabber({ app => '__president', setting => 'device_hosts' });
	}
	my $map = eval { &decode_json($raw) } || {};
	return ref $map eq 'HASH' ? $map : {};
}

# The public name a peer is known by in the house's device_hosts map. A row's
# own fqdn wins when it is a real name; a literal address (or an old loopback)
# falls back to the map, because that is the name the public certificate is
# issued for and the ticket door checks the host against it.
sub peer_public_host {
	my ($rm) = @_;
	$rm ||= {};
	my $host = $rm->{'fqdn'} || $rm->{'domain'} || '';
	if ($host eq '' || &peer_host_is_literal($host)) {
		my $hosts = &device_hosts();
		my $named = $rm->{'signatorial'} ? ($hosts->{ $rm->{'signatorial'} } || '') : '';
		$host = $named if length $named;
	}
	return $host;
}

# The public name a joining machine is given under the house domain: the first
# label of its own name, lower-cased. A machine a person has already named keeps
# that name; the map is the same one Configure -> Plat -> DNS writes, so this is
# the one place a name is chosen. With $assign the entry is written once, and
# because the map is a synced setting the machine reads its own entry back
# through public_host().
sub house_machine_name {
	my ($label, $sig, $assign) = @_;
	my $house = &house_domain();
	return '' unless length $house;
	$label = '' unless defined $label;
	$label =~ s/^\s+|\s+$//g;
	($label) = split /\./, $label;
	return '' unless $label =~ /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/;
	my $fqdn = lc($label) . '.' . $house;
	$sig = defined $sig ? lc $sig : '';
	return $fqdn unless $assign && $sig =~ /^[0-9a-f]{16,64}$/;
	my $map = &device_hosts();
	if (!length($map->{$sig} // '')) {
		$map->{$sig} = $fqdn;
		&setting_setter({ app => '__president', setting => 'device_hosts', device => 'all', value => encode_json($map) });
	}
	return $map->{$sig};
}

sub public_host {
	my $map = &device_hosts();
	my $sig = &signatorial_designer();
	my $host = (defined $sig && length $sig) ? ($map->{$sig} || '') : '';
	$host =~ s/^\s+|\s+$//g;
	return length $host ? lc $host : '';
}

sub public_origin_host {
	my $host = &public_host();
	return $host if length $host;
	my $config = eval { &config_reader() } || {};
	my $c = $config->{'public_host'} || '';
	$c =~ s/^\s+|\s+$//g;
	return lc $c if length $c && $c !~ /^(?:127\.|localhost$|\[?::1\]?)$/i;
	my $d = $config->{'domain'} || '';
	return '' if $d =~ /^(?:127\.|localhost$|\[?::1\]?)$/i;
	return lc $d;
}

# A machine that has just joined has to call this manager, and it has no roster
# row to read an address from yet. The best address is the one the person's own
# browser is using for this manager - it is, by construction, an address on the
# network the new machine is about to join. A loopback browser (the desktop app
# talks to the manager that way) is the one case that address cannot serve, so
# the machine's own LAN address takes over: the board just joined that network,
# and a LAN address needs no DNS and no hairpin NAT. The house's public name and
# then config.json keep a headless caller working.
sub house_manager_address {
	my ($base) = @_;
	$base = '' unless defined $base;
	$base =~ s{^\s+|\s+$}{}g;
	# Only the authority is kept: the caller may hand over the whole request
	# URL, and its path is the route that was asked, not part of the address.
	my ($origin) = $base =~ m{^(https?://[^/]+)}i;
	$base = defined $origin ? $origin : '';
	my ($host) = $base =~ m{^https?://([^/]+)}i;
	my $loopback = (defined $host && $host =~ /^(?:localhost|127\.|\[?::1\]?)/i) ? 1 : 0;
	# A request that arrived on this machine's peer listener names the listener's
	# port: this manager's port plus the peer offset. The address a joining
	# machine keeps is a manager address - a row's `port` is the manager's and
	# the listener is derived from it - so handing the listener's port back made
	# every later derivation add the offset twice. A board joined that way then
	# read "the house has no verified peer listener" while the listener was up
	# and proving its name (2026-11-25).
	if (defined $host && length $host && !$loopback && $base =~ m{:([0-9]{1,5})$}) {
		my $seen = $1;
		my $config = eval { &config_reader() } || {};
		my $manager_port = $ENV{'PORT_AHOY'} || $config->{'working_port'} || $config->{'port'} || '';
		if ($manager_port =~ /^\d+$/ && $seen == $manager_port + &peer_port_offset()) {
			$base =~ s{:$seen$}{:$manager_port};
		}
	}
	return $base . '/manager' if defined $host && length $host && !$loopback;
	my $config = eval { &config_reader() } || {};
	my $port = $ENV{'PORT_AHOY'} || $config->{'working_port'} || $config->{'port'} || '';
	my $lan = '';
	# The address of the interface that routes off this machine, asked of the
	# kernel with a UDP socket that sends nothing: no DNS, no packets, and no
	# dependence on the server's own environment (the interface reporter wants the
	# manager's ports, which a CLI caller does not have).
	eval {
		require IO::Socket::INET;
		my $probe = IO::Socket::INET->new(PeerAddr => '192.0.2.1', PeerPort => 9, Proto => 'udp', Timeout => 1);
		my $ip = $probe ? ($probe->sockhost || '') : '';
		close $probe if $probe;
		$lan = $ip if $ip =~ /^(?:10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)\d+\.\d+$/;
	};
	my $name = length $lan ? $lan : &public_origin_host();
	$name = $config->{'domain'} || '' unless length $name;
	$name = '127.0.0.1' unless length $name;
	return 'https://' . $name . (length $port ? ':' . $port : '') . '/manager';
}

# A state-changing request from a browser must name this house as its Origin,
# or, when the browser omits Origin, as its Referer. An empty source is allowed
# only for a caller that says it is an XHR: a cross-origin form cannot set that
# header. $ours lists the hostnames this box answers to; a port is ignored.
sub http_origin_ok {
	my ($source, $ours, $xhr) = @_;
	my $has = (defined $source && length $source) ? 1 : 0;
	return (($xhr && !$has) ? 1 : 0) unless $has;
	my ($host) = $source =~ m{^https?://(\[[^\]]+\]|[^/:]+)}i;
	return 0 unless defined $host && length $host;
	my $norm = sub {
		my ($h) = @_;
		return '' unless defined $h;
		$h =~ s/^\s+|\s+$//g;
		$h = lc $h;
		return $1 if $h =~ /^\[([^\]]+)\](?::\d+)?$/;
		return $h if ($h =~ tr/:/:/) > 1;
		$h =~ s/:\d+$//;
		return $h;
	};
	my $want = $norm->($host);
	return 0 unless length $want;
	my $list = ref $ours eq 'ARRAY' ? $ours : [$ours];
	foreach my $one ( @{$list} ) {
		return 1 if $norm->($one) eq $want;
	}
	return 0;
}

sub tailnet_address {
	my ($rm) = @_;
	my $network = ref($rm->{'network'}) eq 'HASH' ? $rm->{'network'} : (eval { decode_json($rm->{'network'} || '{}') } || {});
	my $tailnet = sub {
		my $ip = shift;
		return $ip if defined $ip && $ip =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;
		return '';
	};
	foreach my $nic ( keys %{$network} ) {
		my $entry = $network->{$nic};
		next unless ref $entry eq 'HASH';
		my $ip = $tailnet->($entry->{'ip'});
		return $ip if $ip;
	}
	# The row's declared tailnet column is what the sync writes when it learns
	# the peer's own 100.64 address; it is a route even when the last `ip` was
	# the USB gadget or a LAN address the peer has left.
	my $declared = $tailnet->($rm->{'tailnet_ip'});
	return $declared if $declared;
	return $tailnet->($rm->{'ip'});
}

# A peer advertises its own name as its manager. On a machine whose dnsmasq or
# hosts map that name back to itself - or when a hub-tunnel manager sits at
# 127.0.0.1 while we are a peer, not the hub - reaching it that way loops home.
# When the manager host resolves to loopback, or onto the tailnet, fall back to
# the LAN address the peer reported in its network map, so same-net peers talk
# directly. The tailnet counts because 100.64.0.0/10 is CGNAT: a node that is
# offline blackholes the connection until the timeout rather than refusing it.
sub peer_lan_address {
	my ($rm, $force) = @_;
	return undef unless $rm && $rm->{'manager'};
	# The hub's 127.0.0.1 tunnel managers are correct there, and it is not on the
	# peers' LAN - this fallback is only for a peer reaching another peer.
	return undef if &subs::device_setter() eq 'server';
	return undef unless $rm->{'network'};
	my ($host) = $rm->{'manager'} =~ m{^https?://([^:/]+)};
	return undef unless $host;
	# Normally only a manager that loops home (resolves to 127.0.0.1) is swapped
	# for the LAN address. $force skips that: a mirror is reached through the
	# source's public tunnel name, yet when the peer shares our own network the
	# direct LAN address is still the better route.
	unless ($force) {
		my $loopback = 0;
		my $resolved = 0;
		my $tailnet = 0;
		if ($host =~ /^127\./) { $loopback = 1; $resolved = 1; }
		elsif ($host =~ /[a-zA-Z]/) {
			require Socket;
			my $packed = gethostbyname($host);
			if ($packed) {
				$resolved = 1;
				my $addr = Socket::inet_ntoa($packed);
				$loopback = 1 if $addr =~ /^127\./;
				# 100.64.0.0/10 is the CGNAT range Tailscale hands out. A name that
				# resolves onto the tailnet is only reachable while that node is up;
				# when it is offline the request blackholes until the timeout. Treat
				# it like an unresolved name and fall through to the LAN address.
				$tailnet = 1 if $addr =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;
				# The USB gadget (192.168.7.0/24) is the cable route to one host,
				# not the peer's address on the house.
				$tailnet = 1 if $addr =~ /^192\.168\.7\.\d{1,3}$/;
			}
		}
		else {
			$resolved = 1;
			# A literal manager address in that range is the same dead route.
			$tailnet = 1 if $host =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;
			# The USB gadget (192.168.7.0/24) is the cable route to one host.
			$tailnet = 1 if $host =~ /^192\.168\.7\.\d{1,3}$/;
		}
		# A name that resolves somewhere else is the peer's real address; keep
		# it. A name that no longer resolves at all (the machine hopped to a
		# network where its old router or tailnet DNS is gone) falls through to
		# the LAN address it advertised, so the presence notice still finds it
		# instead of every call waiting on a dead lookup. The same applies to a
		# tailnet (CGNAT) address, which is only alive while that node is.
		return undef if $resolved && !$loopback && !$tailnet;
	}
	# a mirror arrives already decoded; a normal row is a JSON string
	my $you = ref $rm->{'network'} eq 'HASH' ? $rm->{'network'} : (eval { decode_json $rm->{'network'} } || {});
	# our own interfaces rarely change; don't run ifconfig per peer per call
	our ($_ME_NETWORK, $_ME_NETWORK_AT);
	unless ($_ME_NETWORK && $_ME_NETWORK_AT > &subs::rightNow() - 60000) {
		$_ME_NETWORK = &subs::network_interface_reporter();
		$_ME_NETWORK_AT = &subs::rightNow();
	}
	my $me = $_ME_NETWORK;
	foreach my $nic ( sort keys %{$you} ) {
		next if $nic eq 'public_address' || !$you->{$nic}->{'ip'};
		my $you_ip = $you->{$nic}->{'ip'};
		next if $you_ip =~ /^127\./;
		foreach my $nicc ( sort keys %{$me} ) {
			next if $nicc eq 'public_address' || !$me->{$nicc}->{'ip'};
			next unless &subs::same_net_test($you_ip, $me->{$nicc}->{'ip'}) eq 'yes';
			my $port = $you->{$nic}->{'port'} || $rm->{'port'} || 45545;
			return { ip => $you_ip, port => $port, manager => 'https://' . $you_ip . ':' . $port };
		}
	}
	return undef;
}

# The url to call for one candidate, in the order remote_machine_online probes
# them. A literal address is called directly. The peer's fqdn is called by
# name - unless the row is a tunnel, because a hub's hosts/dnsmasq can resolve
# the peer's name to loopback there and the stored tunnel manager is the only
# route that reaches it. Anything else uses the manager the row carries.
sub peer_manager_url {
	my ($rm, $candidate, $port) = @_;
	$rm ||= {};
	my $manager = $rm->{'manager'} || '';
	my $fqdn = $rm->{'fqdn'} || '';
	$port = undef unless defined $port && $port =~ /^[0-9]+$/;
	$port = $rm->{'port'} if (!defined $port || $port !~ /^[0-9]+$/);
	$port = $1 if ((!defined $port || $port !~ /^[0-9]+$/)
		&& $manager =~ m{:([0-9]{1,5})/?$});
	$port ||= 45545;
	if (defined $candidate && $candidate =~ /^\d+\.\d+\.\d+\.\d+$/) {
		return 'https://' . $candidate . ':' . $port;
	}
	if (($rm->{'tunnel'} || '') ne 'yes'
		&& $fqdn ne '' && defined $candidate && $candidate eq $fqdn) {
		return 'https://' . $fqdn . ':' . $port;
	}
	return $manager;
}

# ---------------------------------------------------------------------------
# Peer addressing without the tailnet
#
# The house names (*.jonathanferwerda.com) resolve through the tailnet's DNS.
# With the VPN off and no router entry for them, gethostbyname fails outright,
# so a row whose only address is its name cannot be dialled - even though the
# row still carries the LAN address the peer last advertised. The helpers below
# keep the literal addresses a row knows about ahead of the names, so the
# plain-wifi path is tried first and the tailnet name stays as the last resort.
# ---------------------------------------------------------------------------

# A literal address needs no resolver. (IPv6 literals are accepted so a row that
# already carries one is not skipped; the probe formats it as-is.)
sub peer_host_is_literal {
	my $host = shift;
	return 0 unless defined $host && length $host;
	return 1 if $host =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
	return 1 if $host =~ /^[0-9a-fA-F:.]+$/ && $host =~ /:/;
	return 0;
}

sub peer_host_is_loopback {
	my $host = shift || '';
	return 1 if $host =~ /^127\./;
	return 1 if $host =~ /^(?:localhost|::1)$/i;
	return 0;
}

# A board is a device on the house's own network, and the token that guards its
# routes rides every request. Only dial an address the house can vouch for: a
# loopback, private, link-local or carrier-grade-NAT literal. A public literal
# or any name (a peer's or a device's) is refused - a stale or hostile board row
# must not carry that token off the house's networks. The house's own LAN
# addresses are private literals, so they pass; its public name does not.
#
# This bounds where the token can go, not whether the hop is encrypted: the
# boards still serve plain HTTP. Firmware-side TLS or an HMAC-signed request is
# the follow-up (jp/, jt/, jw/); see the TODO test in t/268.
sub board_host_allowed {
	my $host = shift;
	return 0 unless defined $host && length $host;
	$host =~ s/^\s+|\s+$//g;
	$host =~ s/^\[|\]$//g;
	return 0 unless length $host;
	# A name needs a resolver and can point anywhere, including the internet.
	return 0 unless &peer_host_is_literal($host);
	return 1 if &peer_host_is_loopback($host);
	return 1 if &peer_address_rank($host) <= 1;   # LAN/link-local, then CGNAT
	return 1 if $host =~ /^(?:f[cd][0-9a-f]{2}|fe[89ab][0-9a-f]):/i;  # IPv6 ULA / link-local
	return 0;
}

# 0 = a private LAN or link-local address, 1 = the tailnet's CGNAT range,
# 2 = anything else. peer_literal_addresses tries the tailnet first (it is the
# direct WireGuard path and survives a LAN that isolates its clients), then a
# same-LAN literal, then an off-LAN one; the raw ranks here say what an address
# is, not the order the pass dials it.
sub peer_address_rank {
	my $host = shift || '';
	return 0 if $host =~ /^(?:10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.|169\.254\.)/;
	return 1 if $host =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;
	return 2;
}

# Whether a peer's private LAN address is on one of this machine's own networks.
# A stored LAN literal is only the best route while both machines share that
# LAN; from another network the tailnet is the path between them. The address
# reporter is memoised for a few seconds, so ranking a pass costs one read.
sub peer_on_our_lan {
	my ($host) = @_;
	return 0 unless defined $host && length $host;
	return 0 unless &peer_host_is_literal($host);
	return 0 if &peer_host_is_loopback($host);
	return 0 unless &peer_address_rank($host) == 0;
	my $net = eval { &subs::network_interface_reporter() } || {};
	foreach my $nic ( sort keys %{$net} ) {
		next if $nic eq 'public_address';
		my $ip = $net->{$nic}->{'ip'} // '';
		next unless $ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
		next if $ip =~ /^127\./;
		return 1 if &subs::same_net_test($host, $ip) eq 'yes';
	}
	return 0;
}

# The host and port a stored manager url names.
sub peer_manager_host {
	my ($rm) = @_;
	my $manager = ($rm && $rm->{'manager'}) || '';
	my ($host) = $manager =~ m{^https?://(\[[^\]]+\]|[^/:]+)};
	return (undef, undef) unless defined $host && length $host;
	$host =~ s/^\[|\]$//g;
	my ($port) = $manager =~ m{:([0-9]{1,5})/?$};
	return ($host, $port);
}

# A manager url with no route path. The panel and the CLI hand over the address a
# person clicks (https://host:port/manager), while the peer rail appends
# /manager/... itself: keeping the suffix dials .../manager/manager/configure/...
# and the pull reads the Gate page as "the peer sent no snapshot" (the tablet,
# 2026-10-31). A tunnel's loopback route is still a base url; only the trailing
# route segment is dropped.
sub peer_manager_base {
	my $manager = shift || '';
	return '' unless length $manager;
	$manager =~ s{/+$}{};
	$manager =~ s{/manager$}{};
	return $manager;
}

# The port a peer serves a minted ticket on. The ticket is minted through the
# peer's manager, so its URL must name a door this machine can reach: a tunnel
# mirror's mapping (port_dock) first, otherwise the manager's own port. dock_port
# is the peer's LAN port (3000 on the house); a peer whose public listener is
# PORT_AHOY (45545) does not expose 3000, so naming it left the Go window blank.
sub peer_ticket_port {
	my ($rm) = @_;
	$rm ||= {};
	for my $key (qw(port_dock port)) {
		my $port = $rm->{$key};
		return $port + 0 if defined $port && $port ne '' && $port =~ /^[0-9]+$/;
	}
	# A row can carry the address without its own port field. Read the
	# authority, not the path: the stored manager may end in /manager.
	my $manager = $rm->{'manager'} || '';
	if ($manager =~ m{^https?://(?:\[[^\]]+\]|[^/:]+):([0-9]{1,5})(?:/|$)}i) {
		return $1 + 0;
	}
	my $dock = $rm->{'dock_port'};
	return $dock + 0 if defined $dock && $dock ne '' && $dock =~ /^[0-9]+$/;
	return 3000;
}

# Point a peer's manager url at the port it says it serves on. The login is the
# one call that must find the peer's own door, and a row entered on an old LAN
# port has to move to the announced one here - never to a hidden dock port.
sub peer_entry_url {
	my ($manager, $port) = @_;
	return $manager unless defined $manager && length $manager;
	return $manager unless defined $port && $port ne '' && $port =~ /^[0-9]{1,5}$/;
	$manager =~ s{^(https?://(?:\[[^\]]+\]|[^/:]+)):\d+}{$1:$port}i;
	return $manager;
}

# Whether a Go request came from the installed app. app_device is the proof an
# app_login left; a remote manager window opened by the app may instead carry a
# ticket session, so the app's own bridge flags (desktop + bridge, injected only
# by the desktop shell) are the other proof. A plain browser sends neither and
# still gets no ticket.
sub go_from_app {
	my ($p) = @_;
	$p ||= {};
	return 1 if defined $p->{'app_device'} && $p->{'app_device'} ne '';
	return 1 if ($p->{'desktop'} || '') eq '1' && ($p->{'bridge'} || '') eq '1';
	# The Android app's own JawnRemote/JawnAdmin interfaces are the proof that
	# the page is in the installed app, not a browser tab. The flags are sent by
	# the page the app injected them into; a plain browser has neither interface
	# and sends 0.
	return 1 if ($p->{'mobile'} || '') eq '1';
	return 0;
}

# Which roster row a person or a script meant by a name. An exact uuid,
# signatorial, hostname, fqdn, ip or name wins over a longer value that merely
# contains the term; an ambiguous substring is refused rather than guessed at.
# Both Android machines report the hostname 'localhost' (Android has no hostname
# of its own), so a plain hostname is not unique in this house - the refusal
# names each candidate by hostname, ip and signatorial so the caller can pick.
#
# A row's `ip` is only the address it was last reached at, so every literal the
# row advertises is matched too: the LAN and tailnet addresses it remembers and
# the interfaces in its network map. Without that, a machine whose row had moved
# to its tailnet address could not be named by its LAN ip at all.
sub peer_resolve {
	my ($term, $rows) = @_;
	return (undef, 'no machine named') unless defined $term && length $term;
	my $t = lc $term;
	my @rows = grep { ref $_ eq 'HASH' } @{ $rows || [] };
	# An exact match wins outright, including an address that no name contains;
	# only when nothing matches exactly does a substring decide.
	my @match = grep {
		my $r = $_;
		grep { defined $_ && lc($_) eq $t } &peer_resolve_fields($r, 1);
	} @rows;
	unless (@match) {
		@match = grep {
			my $r = $_;
			grep { defined $_ && lc($_) =~ /\Q$t\E/ } &peer_resolve_fields($r);
		} @rows;
	}
	return (undef, 'no machine matches "' . $term . '"') unless @match;
	if (@match > 1) {
		my @named = map {
			my $label = $_->{'hostname'} || '';
			$label = ($label ne '' ? $label . ' ' : '')
				. ($_->{'ip'} || '?') . ' [' . ($_->{'signatorial'} || '?') . ']';
			$label;
		} @match;
		return (undef, 'that matches more than one machine: ' . join(', ', @named));
	}
	return ($match[0], '');
}

# The values a row can be named by. The names match on a substring; a literal
# address is added only for the exact pass, since half an ip would name half a
# house. `domain` is a substring-only value, as it always was.
sub peer_resolve_fields {
	my ($r, $with_addresses) = @_;
	my @named = map { $r->{$_} } qw/uuid signatorial hostname fqdn ip name/;
	push @named, $r->{'domain'} unless $with_addresses;
	push @named, &peer_resolve_addresses($r) if $with_addresses;
	my %seen;
	return grep { !$seen{$_}++ } grep { defined $_ && length $_ } @named;
}

# The literal addresses a roster row advertises, beyond its own `ip`.
sub peer_resolve_addresses {
	my ($r) = @_;
	my @out = grep { defined $_ && length $_ } map { $r->{$_} } qw/lan_ip vip tailnet_ip/;
	my $network = eval { decode_json($r->{'network'} || '{}') };
	if (ref $network eq 'HASH') {
		foreach my $nic ( sort keys %{$network} ) {
			my $entry = $network->{$nic};
			next unless ref $entry eq 'HASH';
			push @out, $entry->{'ip'} if defined $entry->{'ip'} && length $entry->{'ip'};
		}
	}
	return @out;
}

# --- Android sshd ----------------------------------------------------------
# Termux's sshd_config comments out every HostKey line, Android has no /etc/ssh,
# and the login user's home in the passwd entry is the old Termux prefix. A bare
# `sshd` therefore starts with no usable host key (or resolves keys and
# authorized_keys under a path this app cannot read), and key auth silently
# fails while the port still answers.
#
# Every option below is load-bearing on Android, and each was learned from a
# lockout rather than a manual:
#   AuthorizedKeysFile  the home is <app>/files/home. `$PREFIX/home` is
#                       <app>/files/usr/home, which holds no authorized_keys; a
#                       file that does not exist refuses every key, and with
#                       PasswordAuthentication=no that is a lockout (2026-10-31).
#   StrictModes=no      /data/user/0 is 0771 system:system, and StrictModes
#                       refuses authorized_keys through it whatever the modes of
#                       the file and ~/.ssh.
#   the host keys        the prefix's own, named absolutely: the config's
#                       HostKey lines are commented out.
#   SetEnv=HOME=        the session's home, so a login lands in files/home.
#
# The paths are resolved here, in Perl, from PREFIX and HOME (or the prefix's
# own files/home), and the daemon is exec'd with an argv and no shell - so a
# literal '$PREFIX' or '~' can never reach sshd. That unexpanded form is exactly
# what locked the phone out once.

# Android only. $^O is 'linux' there too, so the test is the system image: an
# Android tree has /system/bin/init and exports ANDROID_ROOT, and a Linux laptop,
# 'dev', 'cloud' and 'ks5' have neither and never start sshd. JAWNOS_APP_PACKAGE
# is a third signal: the app sets it for every child it launches.
sub sshd_platform {
	return 1 if defined $ENV{'ANDROID_ROOT'} && length $ENV{'ANDROID_ROOT'};
	return 1 if defined $ENV{'JAWNOS_APP_PACKAGE'} && length $ENV{'JAWNOS_APP_PACKAGE'};
	return 1 if -e '/system/bin/init';
	return 0;
}

# The app's own directories. PREFIX is what the app exports; a tree started from
# a Termux shell without it still has /data/data/com.jawnos, and the old fork's
# prefix is the last resort. An empty return means nothing to start.
sub sshd_paths {
	my @prefixes = ( $ENV{'PREFIX'} );
	foreach my $base ( qw(/data/data/com.jawnos /data/user/0/com.jawnos /data/data/com.termux) ) {
		push @prefixes, "$base/files/usr";
	}
	my $prefix = '';
	foreach my $candidate ( @prefixes ) {
		next unless defined $candidate && length $candidate;
		next unless $candidate =~ m{^/};
		next unless -f "$candidate/etc/ssh/sshd_config";
		$prefix = $candidate;
		last;
	}
	return () unless length $prefix;
	# HOME is the app's home on Android (files/home). A HOME that is not under the
	# app's files directory is not this app's home - the passwd one is the old
	# Termux prefix - so the session home stays <app>/files/home.
	my $home = $ENV{'HOME'} || '';
	my $files = $prefix;
	$files =~ s{/usr$}{};
	$home = "$files/home" unless length $home && $home =~ m{^/} && index($home, "$files/") == 0;
	return ($prefix, $home);
}

# The argv for the daemon, with no side effects, so the options can be checked.
sub sshd_command {
	my ($prefix, $home) = @_;
	# An explicit argument wins even when it is empty: the caller said which prefix
	# it meant, and '' means there is none. Only a call with no arguments looks
	# them up from the environment.
	unless (defined $prefix || defined $home) {
		($prefix, $home) = &sshd_paths();
		return () unless defined $prefix && length $prefix;
	}
	$prefix = '' unless defined $prefix;
	return () unless length $prefix;
	unless (defined $home && length $home) {
		my (undef, $found_home) = &sshd_paths();
		$home = $found_home || "$prefix/home";
	}
	$home =~ s{/+$}{};
	$prefix =~ s{/+$}{};
	my @host_keys = grep { -f $_ } map { "$prefix/etc/ssh/ssh_host_$_\_key" } qw/ed25519 ecdsa rsa/;
	# The daemon is named by its absolute path under the prefix, never the bare
	# word. `sshd` is not on an Android app's PATH (that is /system/bin and the
	# APEX dirs, not files/usr/bin), so a bare 'sshd' makes execvp answer ENOENT
	# and the login service never starts - the tablet, 2026-11-03, whose log said
	# exactly `setsid: exec sshd: No such file or directory`. The prefix path is
	# also the one the app's runtime installs, so this names the binary this
	# command's own config and host keys belong to.
	my $daemon = "$prefix/bin/sshd";
	my @sshd = (
		$daemon, '-f', "$prefix/etc/ssh/sshd_config",
		'-o', "PidFile=$prefix/tmp/sshd.pid",
		'-o', "AuthorizedKeysFile=$home/.ssh/authorized_keys",
		'-o', 'StrictModes=no',
		'-o', "SetEnv=HOME=$home",
		'-o', 'PermitUserEnvironment=yes',
	);
	# OpenSSH re-execs two helpers, the session and the authenticator. A build
	# made for the old Termux prefix looks for both under /data/data/com.termux
	# even though it now runs from the app's prefix, so sshd exits at startup
	# (`sshd-session`/`sshd-auth` does not exist) and never binds the port (the
	# phone, 2026-12-11). Name each helper beside the app's own binary when it is
	# there; a prefix without one keeps the build's compiled-in path, so a working
	# Termux-prefix install is not broken.
	if (-x "$prefix/libexec/sshd-session") {
		push @sshd, '-o', "SshdSessionPath=$prefix/libexec/sshd-session";
	}
	if (-x "$prefix/libexec/sshd-auth") {
		push @sshd, '-o', "SshdAuthPath=$prefix/libexec/sshd-auth";
	}
	push @sshd, ('-h', $_) foreach @host_keys;
	return @sshd;
}

# The command as one line for the log, quoted the way a shell would read it back.
# shellwords is not installed on this box, so this is the three-character rule:
# wrap in single quotes unless the word is plainly safe, and escape a quote.
sub sshd_command_line {
	my (@argv) = @_;
	return '' unless @argv;
	my @words = map {
		my $word = defined $_ ? "$_" : '';
		if ($word eq '' || $word =~ m{[^A-Za-z0-9_./=:@%+,-]}) {
			$word =~ s/'/'\\''/g;
			$word = "'$word'";
		}
		$word;
	} @argv;
	return join ' ', @words;
}

# 1 when a daemon is up. Two answers, because either one alone has lied: an sshd
# started without a pidfile (the bare `sshd` this replaces) has no pid file, and
# a stale pid file outlives a killed daemon. The pid file is believed only when
# the process it names is still running and would rename itself 'sshd' (a
# recycled pid is not it); otherwise the process scan decides.
sub sshd_running {
	my ($prefix) = @_;
	unless (defined $prefix && length $prefix) {
		($prefix) = &sshd_paths();
	}
	if (defined $prefix && length $prefix && open(my $fh, '<', "$prefix/tmp/sshd.pid")) {
		my $pid = <$fh>;
		close $fh;
		if (defined $pid && $pid =~ /^\s*(\d+)/) {
			my $candidate = $1;
			if ($candidate > 1 && JawnOS::Platform::Process::pid_exists($candidate)) {
				return 1 if JawnOS::Platform::Process::comm($candidate) eq 'sshd';
			}
		}
	}
	foreach my $row ( @{ JawnOS::Platform::Process::table() } ) {
		my ($cmd) = split ' ', $row->{'cmdline'};
		return 1 if defined $cmd && $cmd =~ m{(?:^|/)sshd$};
	}
	return 0;
}

# Where a daemon is launched from, and how: setsid when it is there, a plain fork
# otherwise. setsid is a BusyBox applet on Android, and an app that ships its own
# bin may not carry it - a missing launcher must not become a silent no-start, so
# the fallback detaches by hand (fork, setsid(2) in the child, exec). Returns 1
# when something was launched.
#
# "Launched" means the child did not exit 127. The fork path used to return 1
# whatever happened, so an exec that could not find the daemon looked like a
# healthy start on every pass of the watcher and the log stayed empty (the
# tablet, 2026-11-03: `setsid: exec sshd: No such file or directory` was the one
# and only line). The exit status is now the answer.
sub sshd_launch {
	my (@cmd) = @_;
	return 0 unless @cmd;
	foreach my $dir ( split /:/, ( $ENV{'PATH'} || '' ) ) {
		next unless length $dir;
		if (-f "$dir/setsid" && -x _) {
			return 1 if system('setsid', @cmd) == 0;
			last;    # found but it would not run: fall through to the fork
		}
	}
	my $pid = fork();
	return 0 unless defined $pid;
	if ($pid == 0) {
		# The child: its own session, no inherited descriptors back to the tree.
		# Qualified: House imports POSIX with an empty list, so setsid is not in
		# scope as a bare word.
		POSIX::setsid();
		open(STDIN, '<', '/dev/null');
		open(STDOUT, '>', '/dev/null');
		open(STDERR, '>', '/dev/null');
		exec(@cmd);
		exit 127;
	}
	waitpid($pid, 0);
	# exec's failure is 127 from the child; sshd itself forks and exits 0.
	return (($? >> 8) == 127 ? 0 : 1);
}

# Android's untrusted_app domain cannot execute a file in app data (W^X); the
# runtime therefore ships every executable as a symlink into the APK's library
# directory, which is executable. An earlier repair replaced those symlinks with
# patched copies, which the app cannot exec, so restore the symlinks from the
# `perl` entry that is still a symlink. The compiled login-shell path still needs
# a rewritten APK binary; this only puts sshd back on an executable file.
sub sshd_restore_links {
	return 0 unless &sshd_platform();
	my ($prefix) = &sshd_paths();
	return 0 unless defined $prefix && length $prefix;
	my $anchor = "$prefix/bin/perl";
	my $target = -l $anchor ? readlink($anchor) : '';
	return 0 unless defined $target && $target =~ m{^(.*)/libbin_perl\.so$};
	my $lib = $1;
	my %want = (
		"$prefix/bin/sshd" => "$lib/libbin_sshd.so",
		"$prefix/libexec/sshd-session" => "$lib/liblibexec_sshd_session.so",
		"$prefix/libexec/sshd-auth" => "$lib/liblibexec_sshd_auth.so",
	);
	my $restored = 0;
	foreach my $path (sort keys %want) {
		next unless -e $want{$path};
		my $now = -l $path ? readlink($path) : '';
		next if defined $now && $now eq $want{$path};
		unlink $path if -e $path || -l $path;
		$restored++ if symlink($want{$path}, $path);
	}
	return $restored;
}

# sshd strips the environment it was launched with, so the login shell cannot
# find libandroid-support.so or the app's commands unless the session restores
# them. PermitUserEnvironment (set in sshd_command) lets this file do it; keep
# lines the person added and replace the three the app owns.
sub sshd_environment {
	return 0 unless &sshd_platform();
	my ($prefix, $home) = &sshd_paths();
	return 0 unless defined $prefix && length $prefix && defined $home && length $home;
	my $dir = "$home/.ssh";
	if (!-d $dir) { mkdir $dir or return 0; }
	my %want = (
		'LD_LIBRARY_PATH' => "$prefix/lib",
		'PREFIX' => $prefix,
		'PATH' => "$prefix/bin:$prefix/bin/applets:/system/bin:/system/xbin",
	);
	my (@lines, %seen);
	if (open(my $in, '<', "$dir/environment")) {
		while (defined(my $line = <$in>)) {
			$line =~ s{\r?\n\z}{};
			if ($line =~ /^([A-Za-z_][A-Za-z0-9_]*)=/) {
				my $key = $1;
				if (exists $want{$key}) {
					push @lines, "$key=$want{$key}";
					$seen{$key} = 1;
					next;
				}
			}
			push @lines, $line;
		}
		close $in;
	}
	foreach my $key (sort keys %want) {
		push @lines, "$key=$want{$key}" unless $seen{$key};
	}
	my $body = join("\n", @lines) . "\n";
	my $old = '';
	if (open(my $cur, '<', "$dir/environment")) { local $/; $old = <$cur> // ''; close $cur }
	return 0 if $old eq $body;
	open(my $out, '>', "$dir/environment") or return 0;
	print $out $body;
	close $out;
	chmod 0600, "$dir/environment";
	return 1;
}

# Stop the daemon so a repaired binary or a changed session environment is
# picked up. Only a process whose command is sshd is signalled.
sub sshd_stop {
	my ($prefix) = @_;
	unless (defined $prefix && length $prefix) { ($prefix) = &sshd_paths(); }
	my $pid = 0;
	if (defined $prefix && length $prefix && open(my $fh, '<', "$prefix/tmp/sshd.pid")) {
		my $line = <$fh>;
		close $fh;
		$pid = $1 if defined $line && $line =~ /^\s*(\d+)/;
	}
	$pid = 0 unless $pid > 1 && JawnOS::Platform::Process::pid_exists($pid)
		&& JawnOS::Platform::Process::comm($pid) eq 'sshd';
	unless ($pid) {
		foreach my $row ( @{ JawnOS::Platform::Process::table() } ) {
			my ($cmd) = split ' ', ($row->{'cmdline'} || '');
			if (defined $cmd && $cmd =~ m{(?:^|/)sshd$} && ($row->{'pid'} || 0) > 1) {
				$pid = $row->{'pid'};
				last;
			}
		}
	}
	return 0 unless $pid;
	kill 'TERM', $pid;
	for (1 .. 20) {
		return 1 unless JawnOS::Platform::Process::pid_exists($pid);
		select(undef, undef, undef, 0.1);
	}
	kill 'KILL', $pid;
	return 1;
}

# One daemon per tree, whatever calls this - the master's boot loop and the
# watchdog both do. The check and the move to /tmp are the lock; the lock file
# keeps a second caller from racing between its check and its exec.
sub sshd_start {
	return 0 unless &sshd_platform();
	my $restored = &sshd_restore_links();
	my $env_changed = &sshd_environment();
	my @cmd = &sshd_command();
	return 0 unless @cmd;
	if (&sshd_running()) {
		# A healthy daemon stays; one still running the old binary (or with the
		# old session environment) is stopped so this call can start the repaired
		# one with the same options.
		return 0 unless $restored || $env_changed;
		&sshd_stop();
	}
	# The pid file lives in the prefix's tmp, and sshd will not create the
	# directory: it exits before it binds, which is a start that leaves no daemon
	# and no pid file (the tablet, 2026-11-03, had no files/usr/tmp at all).
	if ($cmd[1] eq '-f' && defined $cmd[2]) {
		(my $usr = $cmd[2]) =~ s{/etc/ssh/sshd_config$}{};
		mkdir "$usr/tmp" unless -d "$usr/tmp";
	}
	my $lock = "$ENV{'TMPDIR'}/jawnos-sshd.lock";
	$lock = '/tmp/jawnos-sshd.lock' unless defined $ENV{'TMPDIR'} && length $ENV{'TMPDIR'};
	open(my $guard, '>>', $lock) or return 0;
	flock($guard, LOCK_EX | LOCK_NB) or do { close $guard; return 0 };
	my $started = 0;
	unless (&sshd_running()) {
		# sshd itself forks into the background and exits at once, so the next call
		# is not a wait for a login session.
		$started = &sshd_launch(@cmd);
	}
	close $guard;
	return $started;
}

# Every literal address a peer row can be dialled at, best first: the stored ip,
# the LAN address it advertised, the manager's literal host, the address map,
# a stored pseudonym and the tailnet address. Names are added by
# peer_probe_candidates; they need the resolver and are worth trying last.
sub peer_literal_addresses {
	my ($rm) = @_;
	$rm ||= {};
	my @out;
	my %seen;
	my $default_port = $rm->{'port'};
	$default_port = $1 if ((!defined $default_port || $default_port !~ /^[0-9]+$/) && (($rm->{'manager'} || '') =~ m{:([0-9]{1,5})/?$}));
	my $add = sub {
		my ($host, $port, $why) = @_;
		return unless defined $host && length $host;
		return unless &peer_host_is_literal($host);
		return if $host =~ /^(?:0\.0\.0\.0|255\.255\.255\.255)$/;
		# A loopback address is a real route only on the hub's tunnel row; on
		# any other row it is the leftover of a tunnel that is gone.
		return if &peer_host_is_loopback($host) && ($rm->{'tunnel'} || '') ne 'yes';
		$port = $default_port if (!defined $port || $port !~ /^[0-9]+$/);
		$port = 45545 unless defined $port && $port =~ /^[0-9]+$/;
		my $key = $host . ':' . $port;
		return if $seen{$key}++;
		push @out, { host => $host, port => $port + 0, why => ($why || ''), literal => 1 };
	};
	&$add($rm->{'ip'}, $default_port, 'ip');
	&$add($rm->{'lan_ip'}, $default_port, 'lan');
	&$add($rm->{'vip'}, $default_port, 'vip');
	my $lan = eval { &peer_lan_address($rm, 1) };
	&$add($lan->{'ip'}, $lan->{'port'}, 'advertised lan') if ref $lan eq 'HASH';
	my ($mhost, $mport) = &peer_manager_host($rm);
	&$add($mhost, $mport, 'manager') if defined $mhost && &peer_host_is_literal($mhost);
	# The address map is the peer's own view of its interfaces. On a machine
	# that is not the hub it is the only place a same-wifi address may live, so
	# try each private NIC even when the stored manager names something dead.
	if (&device_setter() ne 'server' && $rm->{'network'}) {
		my $you = ref $rm->{'network'} eq 'HASH' ? $rm->{'network'} : (eval { decode_json $rm->{'network'} } || {});
		foreach my $nic ( sort keys %{$you} ) {
			next if $nic eq 'public_address' || ref $you->{$nic} ne 'HASH';
			# A container bridge or veth is the peer's own plumbing, not an
			# address another machine can reach: the hub advertised docker0
			# (172.17.0.1) and br-<id> (172.18.0.1) as routes, so every walk
			# waited out two dead connects (2026-12-19).
			next if $nic =~ /^(?:docker\d*|br-[0-9a-z]+|veth[0-9a-z]*|virbr\d*|cni\d*|flannel\.|calico|kube-|podman\d*|lxcbr\d*|lxdbr\d*)$/i;
			my $entry = $you->{$nic} || {};
			&$add($entry->{'ip'}, $entry->{'port'} || $default_port, 'advertised ' . $nic);
		}
	}
	if ($rm->{'pseudonyms'}) {
		my $pseu = eval { decode_json $rm->{'pseudonyms'} } || {};
		&$add($pseu->{'ip'}, $pseu->{'port'}, 'pseudonym') if ref $pseu eq 'HASH';
	}
	&$add($rm->{'tailnet_ip'} || &tailnet_address($rm), $default_port, 'tailnet');
	# A live tunnel is the fallback route, tried after the direct addresses: its
	# active row holds the hub-side listener port. A stale tunnel flag has no
	# row and is not a route (2026-11-19).
	if (($rm->{'tunnel'} || '') eq 'yes' && ($rm->{'signatorial'} || '')) {
		my $rows = eval { &db_select('tunnels', undef, { signatorial => $rm->{'signatorial'}, status => 'active', name => 'PORT_AHOY' })->hashes } || [];
		my $tport = $rows->[0] ? $rows->[0]->{'in_port'} : undef;
		&$add('127.0.0.1', $tport, 'tunnel') if defined $tport && $tport =~ /^\d+$/ && $tport > 0;
	}
	# The tailnet is first: it is the direct WireGuard path the peers make, and a
	# same-LAN Wi-Fi can isolate its clients while the tailnet still works. Then
	# a same-LAN literal, then a LAN literal we are not on, then the public and
	# tunnel last; insertion order breaks ties so the row's own ip keeps its
	# precedence within a rank. A LAN address on a network this machine has left
	# is still a candidate (a probe may fall back to it) but it must not win over
	# the tailnet route that actually connects the two.
	my %rank_of;
	foreach my $c ( @out ) {
		my $host = $c->{'host'};
		next if exists $rank_of{$host};
		my $rank = &peer_address_rank($host);
		if ($rank == 1) {
			$rank = 0;
		}
		elsif ($rank == 0) {
			$rank = &peer_on_our_lan($host) ? 1 : 2;
		}
		else {
			$rank = 3;
		}
		$rank_of{$host} = $rank;
	}
	my $i = 0;
	my %at = map { $_->{'host'} . ':' . $_->{'port'} => $i++ } @out;
	@out = sort {
		$rank_of{$a->{'host'}} <=> $rank_of{$b->{'host'}}
			|| $at{$a->{'host'} . ':' . $a->{'port'}} <=> $at{$b->{'host'} . ':' . $b->{'port'}}
	} @out;
	return \@out;
}

# The route-speed record: a signed speed probe runs at most once per this
# window per peer, while the house is already pinging it. The ping itself does
# not measure every time; it only starts a measurement when the record is old.
our $PEER_ROUTE_MEASURE_MS = 600000;

# The cached speed record for one peer: { at => ms, routes => { host:port => {
# ok, latency_ms, throughput_bps, at } } }. Tests may pass their own state hash.
sub _peer_route_measure_read {
	my ($sig, $opts) = @_;
	$opts ||= {};
	return $opts->{'state'} if ref $opts->{'state'} eq 'HASH';
	return {} unless defined $sig && length $sig;
	my $state = eval { &cache_get({ app => 'House', context => 'peer_route_speed', subcontext => $sig }) };
	return ref $state eq 'HASH' ? $state : {};
}

sub _peer_route_measure_write {
	my ($sig, $state, $opts) = @_;
	$opts ||= {};
	if (ref $opts->{'state'} eq 'HASH') {
		%{ $opts->{'state'} } = %{ $state };
		return 1;
	}
	return 0 unless defined $sig && length $sig;
	return eval { &cache_set({ app => 'House', context => 'peer_route_speed', subcontext => $sig, warranty => '+1d' }, $state) } ? 1 : 0;
}

# The route plan for one peer: every address a row can be dialled at, ordered
# quickest first by the house's long-standing rule (the tailnet/VPN first, then
# a LAN on this network, other literals, then names) and tagged with how it
# travels (vpn, lan, private, public, tunnel or name) plus its manager URL.
# A fresh measurement replaces that class order: routes that answered are sorted
# by the estimated time to move 64 KiB (latency plus transfer time), failed
# routes go last, and unmeasured routes keep the class order until the next
# measurement pass. Go, the remote relays and sync all read this list, so one
# machine's fallbacks are the same wherever it is dialled from.
# peer_probe_candidates is the same list with the probe fields.
sub peer_route_plan {
	my ($rm, $port, $opts) = @_;
	$rm ||= {};
	$opts ||= {};
	my $scheme = 'https';
	($scheme) = ($rm->{'manager'} || '') =~ m{^(https?)://};
	$scheme ||= 'https';
	my $transport_of = sub {
		my ($host, $literal) = @_;
		return 'name' unless $literal;
		return 'tunnel' if &peer_host_is_loopback($host);
		return 'vpn' if $host =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;
		return 'vpn' if ($rm->{'tailnet_ip'} // '') eq $host;
		my $net = ref $rm->{'network'} eq 'HASH' ? $rm->{'network'}
			: (eval { decode_json($rm->{'network'} || '{}') } || {});
		if (ref $net eq 'HASH') {
			foreach my $nic (keys %{$net}) {
				next unless ref $net->{$nic} eq 'HASH';
				next unless ($net->{$nic}->{'ip'} // '') eq $host;
				return 'vpn' if $nic =~ /^(?:tailscale|wg|tun|utun|vpn|ppp)/i;
			}
		}
		return 'lan' if &peer_on_our_lan($host) && $host !~ /^192\.168\.7\./;
		return 'private' if &peer_address_rank($host) == 0;
		return 'public';
	};
	my @out;
	foreach my $c ( @{ &peer_literal_addresses($rm) } ) {
		next unless ref $c eq 'HASH';
		my %entry = %{$c};
		$entry{'transport'} = $transport_of->($entry{'host'} // '', 1);
		$entry{'url'} = eval { &peer_manager_url($rm, $entry{'host'}, $entry{'port'}) } || '';
		push @out, \%entry;
	}
	# Names last: the peer's fqdn and any name in its stored manager need the
	# resolver. A name that does not resolve is skipped by the probe.
	my %seen = map { (($_->{'host'} // '') . ':' . ($_->{'port'} // '')) => 1 } @out;
	$port = $rm->{'port'} if (!defined $port || $port !~ /^[0-9]+$/);
	$port = $1 if ((!defined $port || $port !~ /^[0-9]+$/) && (($rm->{'manager'} || '') =~ m{:([0-9]{1,5})/?$}));
	$port ||= 45545;
	my $add_name = sub {
		my ($host, $why) = @_;
		return unless defined $host && length $host;
		return if &peer_host_is_literal($host);
		return if $host =~ /^(?:localhost|::1)$/i;
		my $key = $host . ':' . $port;
		return if $seen{$key}++;
		push @out, {
			host => $host, port => $port + 0, why => ($why || ''), literal => 0,
			transport => 'name',
			url => (eval { &peer_manager_url($rm, $host, $port) } || ($scheme . '://' . $host . ':' . $port)),
		};
	};
	&$add_name($rm->{'fqdn'}, 'fqdn');
	my ($mhost) = &peer_manager_host($rm);
	&$add_name($mhost, 'manager name');
	unless ($opts->{'raw'}) {
		my $sig = $rm->{'signatorial'} || '';
		my $now_ms = (defined $opts->{'now_ms'} && $opts->{'now_ms'} =~ /^\d+$/) ? $opts->{'now_ms'} + 0 : &rightNow();
		my $state = &_peer_route_measure_read($sig, $opts);
		my $measured = ref $state->{'routes'} eq 'HASH' ? $state->{'routes'} : {};
		my @ranked;
		my $order = 0;
		foreach my $entry (@out) {
			my $key = ($entry->{'host'} // '') . ':' . ($entry->{'port'} // '');
			my $m = $measured->{$key};
			my ($rank, $score) = (1, 0);
			if (ref $m eq 'HASH' && ($m->{'at'} // 0) > 0 && ($now_ms - ($m->{'at'} || 0)) <= $PEER_ROUTE_MEASURE_MS) {
				if ($m->{'ok'}) {
					$rank = 0;
					my $lat = $m->{'latency_ms'};
					my $bps = $m->{'throughput_bps'};
					$score = (defined $lat && $lat =~ /^\d+(?:\.\d+)?$/ ? $lat + 0 : 1000);
					$score += (65536 * 1000 / $bps) if defined $bps && $bps =~ /^\d+(?:\.\d+)?$/ && $bps > 0;
					$entry->{'latency_ms'} = $lat + 0 if defined $lat && $lat =~ /^\d+(?:\.\d+)?$/;
					$entry->{'throughput_bps'} = $bps + 0 if defined $bps && $bps =~ /^\d+(?:\.\d+)?$/;
					$entry->{'score_ms'} = sprintf('%.1f', $score) + 0;
				}
				else { $rank = 2; }
			}
			push @ranked, { entry => $entry, rank => $rank, score => $score, order => $order++ };
		}
		@out = map { $_->{'entry'} } sort {
			$a->{'rank'} <=> $b->{'rank'}
				|| ($a->{'rank'} == 0 ? $a->{'score'} <=> $b->{'score'} : $a->{'order'} <=> $b->{'order'})
				|| $a->{'order'} <=> $b->{'order'}
		} @ranked;
	}
	return \@out;
}

# Measure every route to one peer when the cached record is older than the
# window, or when a test forces it. The small request gives the round-trip
# latency and warms the route; the 32 KiB request gives its throughput.
# A test may pass measure => sub { my ($entry) = @_; ... } and state => {}.
sub peer_route_measure {
	my ($rm, $opts) = @_;
	$opts ||= {};
	return { ok => 0, error => 'no machine' } unless ref $rm eq 'HASH';
	my $sig = $rm->{'signatorial'} || '';
	return { ok => 0, error => 'no signatorial' } unless defined $sig && length $sig;
	my $now_ms = (defined $opts->{'now_ms'} && $opts->{'now_ms'} =~ /^\d+$/) ? $opts->{'now_ms'} + 0 : &rightNow();
	my $state = &_peer_route_measure_read($sig, $opts);
	my $last = $state->{'at'} // 0;
	if (!$opts->{'force'} && $last > 0 && ($now_ms - $last) < $PEER_ROUTE_MEASURE_MS) {
		return { ok => 1, due => 0, at => $last + 0 };
	}
	my $plan = &peer_route_plan($rm, undef, { raw => 1 });
	my $measure = ref $opts->{'measure'} eq 'CODE' ? $opts->{'measure'} : undef;
	my %routes;
	foreach my $entry ( @{$plan} ) {
		next unless ref $entry eq 'HASH';
		my $key = ($entry->{'host'} // '') . ':' . ($entry->{'port'} // '');
		next unless length $key;
		my $m = $measure ? $measure->($entry) : &_peer_route_measure_one($entry, $rm, $opts);
		$m = {} unless ref $m eq 'HASH';
		$m->{'at'} = $now_ms;
		$routes{$key} = $m;
	}
	my $record = { at => $now_ms, routes => \%routes };
	&_peer_route_measure_write($sig, $record, $opts);
	return { ok => 1, due => 1, at => $now_ms, routes => \%routes };
}

# One route's latency and throughput over the signed peer speed route. The
# peer's old builds have no such route: the measurement misses and the route
# plan keeps its class order.
sub _peer_route_measure_one {
	my ($entry, $rm, $opts) = @_;
	$opts ||= {};
	my $base = $entry->{'url'} || '';
	return { ok => 0, error => 'no url' } unless length $base;
	my $sig = &signatorial_designer() || '';
	return { ok => 0, error => 'no signatorial' } unless length $sig;
	require Mojo::UserAgent;
	my $ua = Mojo::UserAgent->new;
	$ua = $ua->max_response_size(0);
	$ua->insecure(1);
	$ua->connect_timeout(1.5)->inactivity_timeout(2)->request_timeout(4);
	$ua->on(start => sub { my ($ua, $tx) = @_; &subs::peer_sign_request($tx->req); });
	my $speed = sub {
		my ($size) = @_;
		my $url = $base . '/manager/peer_speed?signatorial=' . &url_escape($sig) . '&size=' . $size;
		my $t0 = Time::HiRes::time();
		my $tx = eval { $ua->get($url => { 'Accept-Encoding' => 'identity' }) };
		my $res = eval { $tx ? $tx->result : undef };
		my $t1 = Time::HiRes::time();
		return (0, 0, 0) unless $res && eval { $res->is_success };
		my $body = eval { $res->body } // '';
		return (0, 0, 0) unless length $body >= $size;
		return (1, ($t1 - $t0) * 1000, length $body);
	};
	my ($ok1, $lat_ms, $n1) = $speed->(16);
	return { ok => 0, error => 'no answer' } unless $ok1;
	my ($ok2, $total_ms, $bytes) = $speed->(32768);
	my $bps = 0;
	if ($ok2 && $total_ms > 0 && $bytes > 0) {
		my $transfer_ms = $total_ms - $lat_ms;
		$transfer_ms = 1 if $transfer_ms < 1;
		$bps = $bytes / ($transfer_ms / 1000);
	}
	return {
		ok => 1,
		latency_ms => sprintf('%.1f', $lat_ms) + 0,
		throughput_bps => ($bps > 0 ? int($bps) : undef),
	};
}

# The literal addresses first, then the names (the peer's fqdn and any name in
# its stored manager). This is the route plan itself; the probe fields are kept
# for every caller that only knows about host, port, why and literal.
sub peer_probe_candidates {
	my ($rm, $port) = @_;
	return &peer_route_plan($rm, $port);
}

# The one address a row carries without needing DNS, as a manager url. Used
# when a stored manager names a host that does not resolve on this network.
sub peer_literal_manager {
	my ($rm) = @_;
	my $addrs = &peer_literal_addresses($rm);
	my $best = $addrs->[0] || return undef;
	my $port = $best->{'port'} || ($rm && $rm->{'port'}) || 45545;
	# A manager that peer_secure_url rewrote names the peer listener (main port
	# + 6) that proved itself and whose house-CA leaf the user agent now
	# verifies. When the best literal is that same host, keep the manager's own
	# port: rebuilding it from the row's base `port` pointed the pull at the
	# public listener and its wildcard certificate, so the TLS check failed and
	# the peer read as unreachable (the phone and laptop pulling the hub,
	# 2026-11-10). A stale LAN literal the tailnet route replaces still takes
	# the winning candidate's port.
	my ($mhost, $mport) = &peer_manager_host($rm);
	$port = $mport
		if defined $mhost && defined $mport && $mport =~ /^[0-9]+$/
		&& $best->{'host'} eq $mhost;
	return 'https://' . $best->{'host'} . ':' . $port;
}

# Ask a peer whether it is there, and which address answered. The caller's own
# candidate ($opts->{ip}, e.g. a same-net probe) is tried first; the rest come
# from the row. A name that does not resolve is skipped without shelling out
# `ping` (that is the 'unknown host' noise on a machine with no VPN), and a
# literal address is still dialled when ping gets no reply: ICMP is a hint for
# how long to wait, never the gate, because a peer may drop echo while its
# manager answers. Returns { ok => 1, manager, ip, port } or { ok => 0 }.
sub peer_presence_probe {
	my ($rm, $opts) = @_;
	$opts ||= {};
	$rm ||= {};
	my $remote_signatorial = $opts->{'signatorial'} || $rm->{'signatorial'} || '';
	return { ok => 0 } unless length $remote_signatorial;
	my @candidates = @{ &peer_probe_candidates($rm, $opts->{'port'}) };
	if (defined $opts->{'ip'} && length $opts->{'ip'}) {
		my $first = $opts->{'ip'};
		@candidates = grep { ($_->{'host'} || '') ne $first } @candidates;
		my $port = $opts->{'port'};
		$port = 45545 unless defined $port && $port =~ /^[0-9]+$/;
		unshift @candidates, { host => $first, port => $port + 0, why => 'caller', literal => &peer_host_is_literal($first) ? 1 : 0 };
	}
	my $fetch = $opts->{'fetch'};
	my $ping  = $opts->{'ping'};
	# The claim is the peer's own public signatorial, and since v0.1.2685 the
	# manager compares it as text rather than decrypting it. A probe that only
	# sealed the claim was answered 'dunno', so a peer that is not on this LAN
	# (the hub, from the laptop) read as inactive and its hub was dropped from
	# sync. Ask in plaintext first - that is what this build and every build
	# since answers - and keep the legacy seal as the second try for a peer
	# still on an older build. The sealed value is only ever echoed back, never
	# deserialized, so the thaw v0.1.2685 removed stays removed.
	my $rs = &encrypter_legacy(&shorthand_name(&rightNow(), 5) . &shorthand_name($remote_signatorial, 5), $remote_signatorial);
	my @claims = grep { defined $_ && length $_ } ($remote_signatorial, $rs);
	foreach my $c ( @candidates ) {
		my $host = $c->{'host'};
		next unless defined $host && length $host;
		my $literal = &peer_host_is_literal($host) ? 1 : 0;
		# A name with no DNS answer cannot be dialled. Say nothing and move on:
		# the literal candidates already ran, and the rest of the pass must not
		# be lost to a lookup failure.
		if (!$literal) {
			require Socket;
			next unless gethostbyname($host);
		}
		my $alive = 0;
		if ($literal) {
			if (ref $ping eq 'CODE') { $alive = $ping->($host) ? 1 : 0; }
			elsif (!$opts->{'no_ping'}) {
				my $reply = `timeout 1 ping -c 1 $host 2>/dev/null`;
				$alive = 1 if $reply =~ /ttl/;
			}
		}
		my $port = $c->{'port'};
		$port = $rm->{'port'} if (!defined $port || $port !~ /^[0-9]+$/);
		$port ||= 45545;
		my $plain_base = &peer_manager_url($rm, $host, $port);
		my ($secure_base, $verified) = &subs::peer_secure_url($rm, $plain_base);
		my $base = $verified ? $secure_base : $plain_base;
		# Ask one base with one claim. The caller's literals and pings are already
		# decided above; this is only the request and its answer, so each base
		# keeps the waits it always had (the verified listener long, the plain
		# manager port short).
		my $ask = sub {
			my ($ask_base, $claim, $ask_verified, $wait) = @_;
			my $url = $ask_base . '/?signatorial=' . url_escape $claim;
			if (ref $fetch eq 'CODE') {
				return eval { $fetch->({ host => $host, port => $port, base => $ask_base, url => $url, literal => $literal, alive => $alive, why => $c->{'why'}, verified => $ask_verified }) } || '';
			}
			my $ua = Mojo::UserAgent->new;
			$ua = $ua->max_response_size(0);
			if ($ask_verified) { &subs::peer_tls_verify($ua) } else { $ua->insecure(1) }
			if ($wait eq 'long') {
				$ua->connect_timeout($alive ? 5 : 3);
				$ua->inactivity_timeout($alive ? 15 : 6);
				$ua->request_timeout($alive ? 20 : 8);
			}
			else {
				$ua->connect_timeout(2);
				$ua->inactivity_timeout(4);
				$ua->request_timeout(5);
			}
			my $tx = eval { $ua->get($url => { user_agent => $remote_signatorial }) };
			return eval { $tx->result->body } || '';
		};
		# The listener first when it proved itself, then - only for a listener
		# whose house-CA leaf does not name this address (a phone whose DHCP lease
		# moved) - the plain manager port, which authenticates by signature rather
		# than TLS, so one short unverified attempt is enough.
		my @tries = $verified
			? ( [ $base, 1, 'long' ], [ $plain_base, 0, 'short' ] )
			: ( [ $base, 0, 'long' ] );
		foreach my $t ( @tries ) {
			my ($ask_base, $ask_verified, $wait) = @{$t};
			foreach my $claim ( @claims ) {
				my $body = $ask->($ask_base, $claim, $ask_verified, $wait);
				if (defined $body && $body eq $remote_signatorial) {
					return { ok => 1, manager => $ask_base, ip => $host, port => $port + 0, host => $host };
				}
				# A host that did not answer at all is not an older build; only one
				# that answered something ('dunno') may still want the sealed claim.
				last unless defined $body && length $body;
			}
		}
	}
	return { ok => 0 };
}

# A loopback manager is the hub's own tunnel route. On any other row it is a
# leftover from a tunnel that no longer exists; a literal LAN address is the
# route that still works with the VPN off, and the peer's fqdn is the last
# resort (the name is only usable while the tailnet's DNS answers).
sub peer_live_manager {
	my ($rm) = @_;
	$rm ||= {};
	my $manager = $rm->{'manager'} || '';
	return $manager unless $manager =~ m{^https?://};
	# A route the probe just proved is the one to use: it may be the tunnel
	# fallback when the tailnet did not answer, and re-resolving it would send
	# the pass back to the dead direct address.
	return $manager if $rm->{'manager_verified'};
	my ($host, $mport) = &peer_manager_host($rm);
	return $manager unless defined $host && length $host;
	my $loopback = &peer_host_is_loopback($host) ? 1 : 0;
	# A name that no longer resolves is as dead as a retired loopback port. The
	# stored LAN address is the only route left on a plain-wifi network.
	my $resolves = 1;
	if (!$loopback && !&peer_host_is_literal($host)) {
		require Socket;
		$resolves = gethostbyname($host) ? 1 : 0;
	}
	if ($loopback) {
		# A loopback is only a route while its tunnel is live. The tunnel flag
		# can outlive the tunnel: a peer that dialled in once and then moved to a
		# direct route keeps tunnel=yes, and a reauth then dialled the hub's own
		# house-CA port (127.0.0.1:45551) and was refused as unverified
		# (2026-11-19, 1,497 refusals). The manager's port is the hub-side
		# listener the tunnel reserved, so an active tunnel row with that in_port
		# is the proof the loopback still belongs to this peer. A pending tunnel
		# is left to remote_device_connect's own live-port guard.
		my $live = 0;
		if (($rm->{'tunnel'} || '') eq 'yes' && defined $mport && $mport =~ /^\d+$/) {
			my $rows = eval { &db_select('tunnels', undef, { status => 'active', in_port => $mport })->hashes } || [];
			$live = 1 if scalar @{$rows};
		}
		# Tailnet/LAN is first class: when the row has a direct literal, use it
		# and leave the live tunnel as the probe's fallback (peer_literal_addresses
		# lists it last). A tunnel-only row has no direct literal and keeps the
		# loopback while its tunnel is live.
		my $literal = &peer_literal_manager($rm);
		if ($literal) {
			my ($lh) = &peer_manager_host({ manager => $literal });
			return $literal if defined $lh && length $lh && !&peer_host_is_loopback($lh);
		}
		return $manager if $live;
		my $fqdn = $rm->{'fqdn'} || '';
		return $manager unless $fqdn ne '' && $fqdn !~ m{^127\.};
		return &peer_manager_url($rm, $fqdn, $rm->{'port'});
	}
	# A stored LAN literal outlives the network it was learned on: the laptop
	# row kept 192.168.1.123 after this machine moved to the tailnet, so every
	# call dialled an address on a network dev is not attached to. Keep the
	# literal only while this machine is on that LAN; otherwise the tailnet
	# address is the route that connects the two.
	if (&peer_host_is_literal($host) && &peer_address_rank($host) == 0
		&& !&peer_on_our_lan($host)) {
		my $literal = &peer_literal_manager($rm);
		return $literal if $literal;
	}
	if (!$resolves) {
		my $literal = &peer_literal_manager($rm);
		return $literal if $literal;
	}
	return $manager;
}

# Write the route that answered back to the row, so the next pass does not
# start from a retired loopback or a LAN this machine has left. A tunnel row's
# loopback belongs to the hub and is never rewritten here; a direct tailnet/LAN
# route learned for it is first class and may be. The manager url carries the
# port; keep the row's port column in step when it changes.
sub peer_manager_remember {
	my ($rm, $manager) = @_;
	return 0 unless ref $rm eq 'HASH' && defined $manager && length $manager;
	return 0 unless $manager =~ m{^https?://};
	my ($host) = &peer_manager_host({ manager => $manager });
	return 0 if !defined $host || !length $host || &peer_host_is_loopback($host);
	my $uuid = $rm->{'uuid'} || '';
	return 0 unless $uuid;
	return 0 if ($rm->{'manager'} || '') eq $manager;
	my $update = { manager => $manager };
	my ($port) = $manager =~ m{:([0-9]{1,5})/?$};
	if (defined $port && $port =~ /^[0-9]+$/) {
		# A row stores the manager base port, never the peer listener's (base +
		# the peer offset). Remembering the listener URL is right, but its port
		# in `port` made peer_port_for add the offset a second time: the next
		# listener route pointed at a dead port, every other route carried a
		# wildcard certificate, and the row stream failed every batch with
		# "certificate verify failed" (2026-12-19).
		my $offset = eval { &peer_port_offset() } || 0;
		my $base = 0;
		if ($offset) {
			my @known;
			my $row_port = $rm->{'port'} // '';
			push @known, $row_port + 0 if $row_port =~ /^[0-9]+$/;
			my $net = $rm->{'network'};
			$net = eval { decode_json($net) } if defined $net && !ref $net;
			if (ref $net eq 'HASH') {
				foreach my $nic ( values %{$net} ) {
					next unless ref $nic eq 'HASH';
					my $p = $nic->{'port'} // '';
					push @known, $p + 0 if $p =~ /^[0-9]+$/;
				}
			}
			foreach my $candidate (@known) {
				if ($candidate > 0 && $candidate + $offset == $port + 0) { $base = $candidate; last; }
			}
		}
		$update->{'port'} = $base ? $base : $port + 0;
	}
	&subs::db_update('remote_machines', $update, { uuid => $uuid });
	return 1;
}

# ---- one stable address per peer -------------------------------------------
#
# A peer is often reachable on more than one interface (its LAN, its tailnet,
# a name), and a beacon or report arrives from whichever one this cycle used.
# That observation is not a reason to move `ip`: a notice over the tailnet says
# the peer is on the tailnet, not that the LAN address the row already holds is
# dead. The stored address moves only after it has failed `failures` consecutive
# probes, spaced by `window` seconds, and a candidate answers. One differing
# observation is never a move.
#
# `ip` is an address column, so a candidate must be a literal. The fqdn is a
# resolver candidate for dialling (peer_live_manager / peer_resolve_addresses),
# never a value stored in `ip`; a row that already holds a name is corrected to
# the first literal that answers.
#
# The counts live in the machine-local cache, so every worker shares them. A
# caller with no probe to offer (an incoming row sync can only observe) leaves
# the default probe in place: it assumes the stored address is alive, which
# makes `ip` immutable there on purpose.
#
# `$opts`: seen (the observed address), now (clock override for tests), probe
# (sub { my ($host) = @_; 1 if the peer answered }), failures (default 3),
# window (default 20 seconds), state (a test's own hashref).
sub peer_stable_ip {
	my ($rm, $opts) = @_;
	$opts ||= {};
	$rm ||= {};
	my $sig = $rm->{'signatorial'} || '';
	my $current = $rm->{'ip'} || '';
	my $seen = defined $opts->{'seen'} ? $opts->{'seen'} : '';
	my $now = (defined $opts->{'now'} && $opts->{'now'} =~ /^[0-9]+$/) ? $opts->{'now'} + 0 : time();
	my $needed = (defined $opts->{'failures'} && $opts->{'failures'} =~ /^[0-9]+$/ && $opts->{'failures'} > 0) ? $opts->{'failures'} + 0 : 3;
	my $window = (defined $opts->{'window'} && $opts->{'window'} =~ /^[0-9]+$/) ? $opts->{'window'} + 0 : 20;
	my $probe = $opts->{'probe'} || sub { 1 };
	my $state = &peer_stable_state_get($sig, $opts);

	# A row with no address yet takes the peer's first literal observation;
	# there is nothing stable to protect. A cable or loopback is never that
	# address, and a name is not an address for this column.
	if (!length $current) {
		my $first = (&peer_stable_candidates($rm, $seen))[0] || '';
		&peer_stable_state_set($sig, { ip => $first, count => 0, at => $now }, $opts) if length $first;
		return { ip => $first, changed => ($first ne '') ? 1 : 0 };
	}
	# A name in `ip` is already wrong: the column is an address. Replace it with
	# the first literal that answers, but never move it to another name.
	if (!&peer_host_is_literal($current)) {
		my $same = (($state->{'ip'} // '') eq $current) ? 1 : 0;
		return { ip => $current, changed => 0 }
			if ($same && ($state->{'at'} || 0) && $now - $state->{'at'} < $window);
		foreach my $pick ( &peer_stable_candidates($rm, $seen) ) {
			next unless $probe->($pick);
			&peer_stable_state_set($sig, { ip => $pick, count => 0, at => $now }, $opts);
			return { ip => $pick, changed => 1 };
		}
		&peer_stable_state_set($sig, { ip => $current, count => 0, at => $now }, $opts);
		return { ip => $current, changed => 0 };
	}
	my $gadget = &peer_stable_gadget($current) ? 1 : 0;
	# The peer was just heard at the stored address: that is a successful probe,
	# so it clears any count. A gadget address proves nothing (it is a cable).
	if (length $seen && $seen eq $current && !$gadget) {
		&peer_stable_state_set($sig, { ip => $current, count => 0, at => $now }, $opts);
		return { ip => $current, changed => 0 };
	}
	# One probe per window: a burst of observations is not three failures.
	my $same = (($state->{'ip'} // '') eq $current) ? 1 : 0;
	return { ip => $current, changed => 0 }
		if ($same && ($state->{'at'} || 0) && $now - $state->{'at'} < $window);
	my $count = $same ? ($state->{'count'} || 0) : 0;
	# The stored address still answers: the differing observation is another
	# door, not a move.
	if (!$gadget && $probe->($current)) {
		&peer_stable_state_set($sig, { ip => $current, count => 0, at => $now }, $opts);
		return { ip => $current, changed => 0 };
	}
	$count++;
	if ($count < $needed) {
		&peer_stable_state_set($sig, { ip => $current, count => $count, at => $now }, $opts);
		return { ip => $current, changed => 0 };
	}
	# The stored address has now failed enough probes. Rewrite to the first
	# literal candidate that answers, exactly once. If only a name answers,
	# `ip` keeps the last literal rather than becoming a name.
	foreach my $pick ( &peer_stable_candidates($rm, $seen) ) {
		next if $pick eq $current;
		next unless $probe->($pick);
		&peer_stable_state_set($sig, { ip => $pick, count => 0, at => $now }, $opts);
		return { ip => $pick, changed => 1 };
	}
	&peer_stable_state_set($sig, { ip => $current, count => $count, at => $now }, $opts);
	return { ip => $current, changed => 0 };
}

# The literal addresses a stable ip may move to, in order: the observation that
# just arrived, the tailnet the row remembered, the address its live manager
# names, then every literal it advertises. A cable (192.168.7/24), a loopback
# and every name are routes for dialling, not values for `ip`; peer_live_manager
# / peer_resolve_addresses resolve a name when a dialer needs one.
sub peer_stable_candidates {
	my ($rm, $seen) = @_;
	$rm ||= {};
	my (@out, %have);
	my $add = sub {
		my ($host) = @_;
		return unless defined $host && length $host;
		$host =~ s/^\s+|\s+$//g;
		return unless &peer_host_is_literal($host);
		return if $host =~ /^(?:0\.0\.0\.0|255\.255\.255\.255)$/;
		return if &peer_host_is_loopback($host);
		return if &peer_stable_gadget($host);
		return if $have{$host}++;
		push @out, $host;
	};
	&$add($seen);
	&$add($rm->{'tailnet_ip'});
	my $manager = eval { &peer_live_manager($rm) } || '';
	my ($mhost) = $manager =~ m{^https?://([^/:]+)};
	&$add($mhost) if defined $mhost && length $mhost;
	foreach my $host ( &peer_resolve_addresses($rm) ) { &$add($host); }
	return @out;
}

# The USB gadget (192.168.7.0/24) is a cable route to one host, not the peer's
# address on the house. The tailnet is the stable route when the row stored it.
sub peer_stable_gadget {
	my ($host) = @_;
	return (defined $host && $host =~ /^192\.168\.7\.\d{1,3}$/) ? 1 : 0;
}

sub peer_stable_state_get {
	my ($sig, $opts) = @_;
	return $opts->{'state'} if ref $opts->{'state'} eq 'HASH';
	return {} unless defined $sig && length $sig;
	my $state = eval { &cache_get({ app => 'House', context => 'peer_ip_stable', subcontext => $sig }) };
	return ref $state eq 'HASH' ? $state : {};
}

sub peer_stable_state_set {
	my ($sig, $state, $opts) = @_;
	if (ref $opts->{'state'} eq 'HASH') {
		%{ $opts->{'state'} } = %{ $state };
		return 1;
	}
	return 0 unless defined $sig && length $sig;
	return eval { &cache_set({ app => 'House', context => 'peer_ip_stable', subcontext => $sig, warranty => '-10m' }, $state) } ? 1 : 0;
}

# Ask the peer itself whether $host answers. One short GET and no ping: a peer
# may drop echo while its manager answers. The claim is the peer's own
# signatorial, which the presence route echoes.
sub peer_address_answers {
	my ($rm, $host) = @_;
	return 0 unless defined $host && length $host;
	my $sig = $rm->{'signatorial'} || '';
	return 0 unless length $sig;
	my $port = $rm->{'port'};
	$port = 45545 unless defined $port && $port =~ /^[0-9]+$/;
	my $row = { signatorial => $sig, ip => $host, port => $port + 0, tunnel => 'no' };
	$row->{'fqdn'} = $host unless &peer_host_is_literal($host);
	my $fetch = sub {
		my ($c) = @_;
		require Mojo::UserAgent;
		my $ua = Mojo::UserAgent->new;
		$ua->connect_timeout(2)->inactivity_timeout(2)->request_timeout(3);
		# The transport is the one peer_secure_url proved for this candidate: a
		# house-CA listener is verified, and the plain manager port - a peer with
		# no leaf, or none naming this address - keeps the signed fallback. The
		# probe carries no credentials; the claim is checked against the peer's
		# own signatorial.
		if ($c->{'verified'}) { &subs::peer_tls_verify($ua) } else { $ua->insecure(1) }
		my $tx = eval { $ua->get($c->{'url'} => { user_agent => $sig }) };
		return '' unless $tx && !$tx->error && $tx->res->is_success;
		return $tx->res->body || '';
	};
	my $probe = eval {
		&peer_presence_probe($row, {
			ip => $host,
			port => $port + 0,
			signatorial => $sig,
			fetch => $fetch,
			no_ping => 1,
		});
	};
	return (ref $probe eq 'HASH' && $probe->{'ok'}) ? 1 : 0;
}

# ---- LAN presence: a peer on whatever network we have just joined ----------
# Every House machine broadcasts a small signed UDP datagram on its LANs. mDNS
# is the other advertisement, and the embedded devices use it, but Termux has no
# avahi - so a broadcast is the one discovery path the phone and tablet share
# with the computers. A beacon can only refresh a peer that is already in
# remote_machines (matched by signatorial); it never introduces a stranger, and
# the signed peer rail still authenticates every real request. The payload is
# signed once and rebroadcast, so the phone is not running openssl every five
# seconds.
sub lan_presence_port { return 45552; }

sub lan_presence_canonical {
	my ($msg) = @_;
	return 'JAWNOS-LAN' . "\n" . join("\n",
		map { $_ . '=' . (defined $msg->{$_} ? $msg->{$_} : '') }
		grep { $_ ne 'sig' } sort keys %{$msg});
}

# The interfaces a beacon is sent on, or matched against: a real IPv4 LAN, not
# loopback and not the public address.
sub lan_presence_network {
	my $net = &network_interface_reporter();
	my @nics;
	foreach my $nic ( sort keys %{$net} ) {
		next if $nic eq 'lo';
		my $a = $net->{$nic} || {};
		next unless ($a->{'ip'} // '') =~ /^\d{1,3}(\.\d{1,3}){3}$/;
		next if $a->{'ip'} =~ /^127\./;
		next unless &ip_is_private($a->{'ip'});
		push @nics, { %{$a}, nic => $nic };
	}
	return \@nics;
}

sub lan_presence_payload {
	my $config = &config_reader();
	# The name a person reads, not the OS hostname: Termux answers 'localhost',
	# which every machine would then show for both handhelds.
	my $hostname = &machine_name();
	my @nics = @{ &lan_presence_network() };
	my $msg = {
		type         => 'jawnos-lan',
		signatorial  => &signatorial_designer(),
		hostname     => $hostname,
		name         => ($config->{'name'} || ''),
		device       => &device_setter(),
		version      => &jawn_version(),
		manager_file => (eval { &Manager::manager_file_maker() } || ''),
		port         => ($ENV{PORT_AHOY} || $config->{'working_port'} || 45545),
		ws_port      => ($ENV{PORT_MSG} || ''),
		dock_port    => ($ENV{PORT_DOCK} || 3000),
		alarm_port   => ($ENV{PORT_BELL} || ''),
		nics         => join(';', map { join('|', $_->{'nic'}, $_->{'ip'}, ($_->{'mac'} // '')) } @nics),
		ts           => int(time()),
		nonce        => &random_string_creator(16),
	};
	my $pub = &peer_pubkey();
	$msg->{'pubkey'} = $pub if $pub;
	my $sig = &peer_sign_blob(&lan_presence_canonical($msg));
	$msg->{'sig'} = $sig if $sig;
	return $msg;
}

sub lan_presence_verify {
	my ($rm, $msg) = @_;
	my $sig = $msg->{'sig'} // '';
	# An unsigned beacon proves nothing, not even for a keyless row: first contact
	# is the out-of-band join code, never a stranger's claim on the LAN.
	return 0 unless $sig;
	my $stored = $rm->{'pubkey'} // '';
	my $pub = $stored || ($msg->{'pubkey'} // '');
	return 0 unless $pub && $sig && index($pub, '-----BEGIN PUBLIC KEY-----') == 0;
	my $ok = &signature_verify($pub, &lan_presence_canonical($msg), $sig);
	return 0 unless $ok;
	&db_update('remote_machines', { pubkey => $pub }, { uuid => $rm->{'uuid'} }) if !$stored;
	return 1;
}

# A beacon arrived from $peer_ip. Refresh the row only when it is one of ours and
# the address is on a network we are on, then wake the mesh so the sync starts
# now rather than on its next timer.
sub lan_presence_accept {
	my ($msg, $peer_ip) = @_;
	return unless ref $msg eq 'HASH';
	return unless ($msg->{'type'} // '') eq 'jawnos-lan';
	my $sig = $msg->{'signatorial'} // '';
	return unless $sig && $sig ne &signatorial_designer();
	my $ts = $msg->{'ts'} // 0;
	return unless $ts =~ /^\d+$/ && abs(time() - $ts) <= 600;
	return unless ($peer_ip // '') =~ /^\d{1,3}(\.\d{1,3}){3}$/;
	my $same = grep { &same_net_test($_->{'ip'}, $peer_ip) eq 'yes' } @{ &lan_presence_network() };
	return unless $same;
	# A beacon repeats itself between changes. If the last verified message from
	# this peer carries the same state, there is nothing to write, no panel to
	# refresh and no device row to heal: skip before the database read. A full
	# pass every minute still heals a row that a sync reset.
	my $fingerprint = join '|', map { defined $msg->{$_} && !ref $msg->{$_} ? $msg->{$_} : '' }
		sort grep { !/^(?:ts|server_time|nonce|signatorial|sig)$/ } keys %{$msg};
	my $fingerprint_key = $sig . '|' . $peer_ip;
	my $now_at = &rightNow();
	my $quiet = ($lan_presence_last_at{$fingerprint_key} || 0)
		? $now_at - $lan_presence_last_at{$fingerprint_key} : 0;
	$lan_presence_last_at{$fingerprint_key} = $now_at;
	my $seen = $lan_presence_fingerprint{$fingerprint_key};
	if (ref $seen eq 'ARRAY' && $seen->[0] eq $fingerprint
		&& $now_at - $seen->[1] < 60000) {
		# A peer that was quiet and is back is a wake even when its state is
		# unchanged: the phone's start/stop must reach the reconnector at once.
		if ($quiet > 10000) {
			&lan_presence_wake();
			&lan_presence_reply($peer_ip);
		}
		return;
	}
	my $rm = &db_select('remote_machines', undef, { signatorial => $sig })->hashes->[0];
	return unless $rm;
	return unless &lan_presence_verify($rm, $msg);
	$lan_presence_fingerprint{$fingerprint_key} = [$fingerprint, &rightNow()];
	my $now = &rightNow();
	my $net = eval { decode_json $rm->{'network'} } || {};
	$net = {} unless ref $net eq 'HASH';
	my $port = $msg->{'port'} || $rm->{'port'} || 45545;
	my $mac = '';
	my $advertised = 0;
	foreach my $nic ( split /;/, ($msg->{'nics'} // '') ) {
		my ($n, $ip, $m) = split /\|/, $nic, 3;
		next unless $ip && $ip eq $peer_ip;
		$mac = $m if $m;
		# The source address is not signed; the nics list is. Only trust it as
		# the peer's live address when the signed payload names it too.
		$advertised = 1;
	}
	# The address this beacon arrived on is an observation, not a move. The
	# stable ip only changes after the stored one has failed enough probes; a
	# tailnet beacon never replaces a live LAN address (or the reverse).
	my $stable = &peer_stable_ip($rm, { seen => $peer_ip, probe => \&peer_address_answers });
	my $stable_ip = length $stable->{'ip'} ? $stable->{'ip'} : ($rm->{'ip'} // '');
	# Store the entry under the NIC it describes, so a tailnet notice does not
	# overwrite the LAN fact (and the USB cable is not the house address).
	my $net_key = 'lan';
	$net_key = 'tailscale0' if &peer_address_rank($peer_ip) == 1;
	$net_key = 'usb' if &peer_stable_gadget($peer_ip);
	my $old_lan = $net->{$net_key} || {};
	my $changed = 0;
	$changed = 1 if (($old_lan->{'ip'} // '') ne $peer_ip);
	$changed = 1 if (($old_lan->{'port'} // '') ne $port);
	$changed = 1 if (($old_lan->{'mac'} // '') ne $mac);
	$changed = 1 if $stable->{'changed'};
	$changed = 1 if (($rm->{'connection'} // '') ne 'active');
	$changed = 1 if (($rm->{'status'} // '') ne 'connected');
	my $version = $msg->{'version'} // '';
	$changed = 1 if ($version && ($rm->{'version'} // '') ne $version);
	$net->{$net_key} = {
		%{$old_lan},
		nic       => $net_key,
		ip        => $peer_ip,
		port      => $port,
		manager   => 'https://' . $peer_ip . ':' . $port,
		mac       => $mac,
		hostname  => ($msg->{'hostname'} // ''),
		device    => ($msg->{'device'} // ''),
		version   => ($msg->{'version'} // ''),
		timestamp => $now,
	};
	# The row shows the stable address; peer_lan_address and
	# remote_machine_tunnel_processor still hold the fqdn/tunnel for when it
	# leaves, and remote_machine_online tries that fqdn when LAN has gone quiet.
	my $buttons = $rm->{'buttons'} // '';
	my $old_ip = $rm->{'ip'} // '';
	$buttons =~ s/\bip="\Q$old_ip\E"/ip="$stable_ip"/g if $old_ip && $old_ip ne $stable_ip;
	# The Dev panel's version beside the peer comes from this stored button block;
	# refresh it whenever the beacon reports a different build.
	if ($version) {
		$buttons =~ s/(class="neighbour_version"[^>]*>)v[^<]*(<\/span>)/$1v$version$2/;
	}
	my $update = {
		network     => encode_json($net),
		server_time => $now,
		status      => 'connected',
		connection  => 'active',
	};
	$update->{'ip'} = $stable_ip if $stable->{'changed'} && length $stable_ip;
	$update->{'version'} = $version if $version;
	$update->{'buttons'} = $buttons if $buttons ne ($rm->{'buttons'} // '');
	# A peer that advertises a bare address - Termux has no hostname to give -
	# has to keep that address current. After DHCP moved it, the stored manager
	# still pointed at the old subnet, so every pull and health call timed out
	# while its beacons kept arriving. A move of the stable address rewrites it,
	# and so does a verified beacon that names a different literal (below).
	my ($row_host) = (($rm->{'manager'} || '') =~ m{^https?://([^/:]+)});
	if ($stable->{'changed'}
		&& ($rm->{'tunnel'} // '') ne 'yes'
		&& defined $row_host && $row_host =~ /^\d{1,3}(?:\.\d{1,3}){3}$/
		&& $row_host !~ /^127\./
		&& $port =~ /^\d+$/) {
		my $scheme = (($rm->{'manager'} || '') =~ m{^http:}) ? 'http' : 'https';
		# Prefer the name the peer advertises when it resolves to the stable
		# address. A name follows the machine when it moves; an ip is only true
		# on the network it was learned on.
		my $host = $stable_ip;
		my $fqdn = $rm->{'fqdn'} || '';
		if ($fqdn ne '' && &peer_host_is_literal($stable_ip)) {
			require Socket;
			my $packed = gethostbyname($fqdn);
			my $resolved = $packed ? Socket::inet_ntoa($packed) : '';
			$host = $fqdn if $resolved eq $stable_ip;
		}
		my $wanted = $scheme . '://' . $host . ':' . $port;
		if ($wanted ne ($rm->{'manager'} || '')) {
			$update->{'manager'} = $wanted;
			$update->{'port'} = $port;
			$changed = 1;
		}
	}
	# A verified beacon is proof of the address it arrived on: the peer answered
	# there just now, and its signed nics list names that address. When the
	# stored top-level manager names a different literal, that literal is stale
	# (or another machine's), and the hub - which dials `manager` and, being a
	# server, has no peer_lan_address fallback - keeps calling a dead host. A
	# live beacon outranks a stored literal. A name is left alone (it can follow
	# the machine off this network), a tunnel row keeps its own route, the USB
	# cable is a route rather than the house address, and the `network` map above
	# keeps every NIC's own truth.
	elsif ($advertised
		&& ($rm->{'tunnel'} // '') ne 'yes'
		&& !&peer_stable_gadget($peer_ip)
		&& defined $row_host && $row_host =~ /^\d{1,3}(?:\.\d{1,3}){3}$/
		&& $row_host !~ /^127\./
		&& $row_host ne $peer_ip
		&& $port =~ /^\d+$/) {
		my $scheme = (($rm->{'manager'} || '') =~ m{^http:}) ? 'http' : 'https';
		$update->{'ip'} = $peer_ip;
		$update->{'manager'} = $scheme . '://' . $peer_ip . ':' . $port;
		$update->{'port'} = $port + 0;
		$changed = 1;
	}
	# Heal a row still wearing a placeholder name. A device that reported
	# 'localhost' (Android has no hostname of its own) kept it forever, because
	# the beacon path never revisited the column; its fqdn names it, so use it.
	my $better = &device_hostname_better($msg->{'hostname'}, $rm->{'hostname'}, $rm->{'fqdn'});
	if ($better ne '' && $better ne ($rm->{'hostname'} // '')) {
		$update->{'hostname'} = $better;
		$changed = 1;
	}
	# Remember the peer's tailnet address while it has one. The live map drops the
	# interface when the VPN goes down, and then the row has no address off the
	# LAN left to probe.
	my $tailnet = &tailnet_address($rm);
	if ($tailnet ne '' && $tailnet ne ($rm->{'tailnet_ip'} // '')) {
		$update->{'tailnet_ip'} = $tailnet;
		$changed = 1;
	}
	&db_update('remote_machines', $update, { signatorial => $sig }) if $changed;
	# The Dev panel's neighbour table is this machine's devices row, not the
	# remote_machines row; put the new address and version there too and refresh
	# an open panel in place.
	my $dev_changed = &lan_presence_note_device($msg, $peer_ip, $mac, $port);
	eval { &Websocket::send('server', { console => &Websocket::console_command('deviceLister')}) } if $changed || $dev_changed;
	# A unicast reply teaches the sender our address too. Android/Termux filters
	# broadcast reception on Wi-Fi, so the sender's sweep may be the only thing we
	# heard; the reply is the other half that lets both ends learn each other.
	&lan_presence_reply($peer_ip) if $changed || $quiet > 10000;
	&lan_presence_wake() if $changed || $quiet > 10000;
	# Carry the signed notice to the house server on this peer's behalf. A phone
	# whose tailnet is down still has a LAN peer that can reach the server, and the
	# server is where another machine asks when its stored name goes stale. The
	# call is self-throttled, so a failed forward retries on a later beacon.
	eval { require './perl/AddressDirectory.pl' } unless defined &AddressDirectory::relay_presence;
	eval { &AddressDirectory::relay_presence($msg, $peer_ip) } if defined &AddressDirectory::relay_presence;
}

# Fold a peer's presence into this machine's own devices row, so the Dev panel's
# network cards show the peer at the address it is on now, with its purpose and
# the machine's own name. The entry is the same shape a scan writes, so the
# existing row actions and the tunnel/restore display keep working.
sub lan_presence_note_device {
	my ($msg, $peer_ip, $mac, $port) = @_;
	my $hostname = `hostname`;
	chomp $hostname;
	my $me = &db_select('devices', undef, { hostname => $hostname })->hashes->[0];
	return 0 unless $me && $me->{'address'};
	my $address = eval { decode_json $me->{'address'} } || {};
	return 0 unless ref $address eq 'HASH' && %{$address};
	my $nic;
	foreach my $n ( sort keys %{$address} ) {
		next if $n eq 'public_address' || !$address->{$n}->{'ip'};
		next unless &same_net_test($address->{$n}->{'ip'}, $peer_ip) eq 'yes';
		$nic = $n;
		last;
	}
	return 0 unless $nic;
	my $neigh = $address->{$nic}->{'neigh'};
	$neigh = [] unless ref $neigh eq 'ARRAY';
	my $entry;
	foreach my $n ( @{$neigh} ) {
		next unless ref $n eq 'HASH';
		next unless (($n->{'signatorial'} // '') eq ($msg->{'signatorial'} // '')) || (($n->{'ip'} // '') eq $peer_ip);
		$entry = $n;
		last;
	}
	my $is_new = 0;
	unless ($entry) {
		$entry = {};
		push @{$neigh}, $entry;
		$is_new = 1;
	}
	my $changed = $is_new;
	my %set = (
		ip          => $peer_ip,
		purpose     => ($msg->{'device'} // ''),
		signatorial => ($msg->{'signatorial'} // ''),
		name        => ($msg->{'name'} || $msg->{'hostname'} || ''),
		tunnel      => 'no',
		manager     => 'https://' . $peer_ip . ':' . $port . '/manager',
	);
	$set{'mac'} = $mac if $mac;
	foreach my $k ( sort keys %set ) {
		next if (($entry->{$k} // '') eq ($set{$k} // ''));
		$entry->{$k} = $set{$k};
		$changed = 1;
	}
	return 0 unless $changed;
	$address->{$nic}->{'neigh'} = $neigh;
	my $now = &rightNow();
	my $where = $me->{'uuid'} ? { uuid => $me->{'uuid'} } : { hostname => $hostname };
	&db_update('devices', { address => encode_json($address), timestamp => $now, server_time => $now }, $where);
	return 1;
}

# The mesh wake is a cache row so the listener never forks; President's wake
# loop picks it up within a couple of seconds and runs the reconnector.
sub lan_presence_wake {
	my $now = &rightNow();
	my $last = &cache_get({ app => '__president', context => 'lan', subcontext => 'wake' });
	return if $last && ref $last eq 'HASH' && ($last->{'at'} || 0) > $now - 10000;
	&cache_set({ app => '__president', context => 'lan', subcontext => 'wake', warranty => '+2m' }, { at => $now });
}

# One unicast beacon back to the peer that just told us where it is, so a machine
# that cannot receive broadcast (Termux on Android) still learns the peers that
# heard its sweep. Rate-limited per address.
sub lan_presence_reply {
	my ($ip) = @_;
	return unless ($ip // '') =~ /^\d{1,3}(\.\d{1,3}){3}$/;
	my $now = time();
	return if $lan_reply_at{$ip} && $now - $lan_reply_at{$ip} < 10;
	$lan_reply_at{$ip} = $now;
	if (!$lan_reply_beacon || $now - ($lan_reply_beacon->{'at'} || 0) > 60) {
		$lan_reply_beacon = { at => $now, json => encode_json(&lan_presence_payload()) };
	}
	require Socket;
	require IO::Socket::INET;
	my $sock = IO::Socket::INET->new(Proto => 'udp') or return;
	$sock->send($lan_reply_beacon->{'json'}, 0, Socket::pack_sockaddr_in(&lan_presence_port(), Socket::inet_aton($ip)));
	close $sock;
}

1;
