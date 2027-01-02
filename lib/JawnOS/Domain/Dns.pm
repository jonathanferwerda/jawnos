package subs;

# Dns: the house name service core (docs/house-dns.md, job 00001323).
#
# A resolver over the roster the house already keeps: the dedicated house zone
# `house.internal` (owner decision 2027-01-01) is built from remote_machines
# rows, split horizon chooses the address reachable on the path a query came
# from, and every answer is honest about what it does not know.
#
# The rules the owner fixed live here and nowhere else:
#   * dedicated zone - hosts are <host>.house.internal, never *.jonferwerda.com
#   * a WAN blackout fails out-of-house names CLEANLY - no stale cache answers,
#     the client moves to direct IP resolves
#   * guests get NO DNS - a non-roster client is refused the resolver whole
#
# Everything in this file is pure: no database, no socket, no clock except the
# caller's. The daemon (scripts/jawnos_dnsd.pl) and the j-dns wire codec
# (kernel/crates/j-dns) sit on top of it; the tests pin the pure half.
#
# Public shape:
#   house_dns_zone_name()                  -> 'house.internal'
#   house_dns_zone_build(\@rows, \%opts)   -> { zone, ttl, names, order, ptr, srv,
#                                              conflicts, digest, built_ms }
#   house_dns_lookup($zone, $name, $qtype, $path) -> { rcode, authoritative, ttl, records }
#   house_dns_lookup_ptr($zone, $ip)       -> { rcode, name }
#   house_dns_client_allowed($zone, $addr) -> 1 | 0
#   house_dns_refuse_guest($addr)          -> REFUSED result
#   house_dns_upstream_refusal($host, $why) -> SERVFAIL result, never a stale answer
#   house_dns_cache_get/put($cache, ...)   -> digest-keyed, TTL-aware cache

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Digest::SHA qw(sha256_hex);

# The dedicated house zone the owner chose (docs/house-dns.md section 8). The
# j-dns crate pins the same string as HOUSE_ZONE; t/2382 checks both agree.
our $HOUSE_DNS_ZONE = 'house.internal';
# Default TTL for a roster answer, in seconds. The roster is refreshed by the
# house itself, so a minute is fresh enough and cheap to re-ask.
our $HOUSE_DNS_DEFAULT_TTL = 60;
# Record type -> wire type code (the j-dns TYPE_* constants).
our %HOUSE_DNS_TYPES = ( A => 1, PTR => 12, TXT => 16, AAAA => 28, SRV => 33 );

# The zone name.
sub house_dns_zone_name {
	return $HOUSE_DNS_ZONE;
}

# A record type name to its wire code, or undef for an unknown type.
sub house_dns_type_code {
	my ($type) = @_;
	return unless defined $type && length $type;
	my $key = uc($type);
	return unless exists $HOUSE_DNS_TYPES{$key};
	return $HOUSE_DNS_TYPES{$key};
}

# A host label in the house zone, or undef.
#
# Lowercased, one label only (a dot is refused: the zone adds the suffix). The
# allowed bytes are the house hostname alphabet - letters, digits, hyphen and
# underscore - and a label must start with a letter or digit. At most 63 bytes,
# the DNS label limit. Everything else is refused rather than guessed at, so a
# person's free-text name can never smuggle a second label into the zone.
sub house_dns_label {
	my ($text) = @_;
	return unless defined $text;
	my $label = lc($text);
	$label =~ s/\.$//;
	return unless length $label && length($label) <= 63;
	return unless $label =~ /\A[a-z0-9][a-z0-9_-]*\z/;
	return $label;
}

# The host label for one roster row: `hostname` first, else the first label of
# `fqdn`. Undef when the row has neither or the label is not a valid one.
sub house_dns_host_label {
	my ($row) = @_;
	return unless ref $row eq 'HASH';
	my $candidate = $row->{'hostname'};
	unless (defined $candidate && length $candidate) {
		$candidate = $row->{'fqdn'};
		if (defined $candidate && length $candidate) {
			my ($first) = split /\./, lc($candidate);
			$candidate = $first;
		}
	}
	return house_dns_label($candidate);
}

# A dotted-quad IPv4 address, normalised, or undef.
sub house_dns_ipv4 {
	my ($value) = @_;
	return unless defined $value && length $value;
	$value =~ s/^\s+|\s+$//g;
	return unless $value =~ /\A(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\z/;
	my @octet = ($1 + 0, $2 + 0, $3 + 0, $4 + 0);
	return if grep { $_ > 255 } @octet;
	return join('.', @octet);
}

# Whether an IPv4 address is house-LAN reachable (RFC1918, loopback, link-local).
sub house_dns_is_lan {
	my ($ip) = @_;
	my $norm = house_dns_ipv4($ip);
	return 0 unless defined $norm;
	my ($a, $b) = split /\./, $norm;
	return 1 if $a == 10 || $a == 127;
	return 1 if $a == 172 && $b >= 16 && $b <= 31;
	return 1 if $a == 192 && $b == 168;
	return 1 if $a == 169 && $b == 254;
	return 0;
}

# The addresses one roster row has for a path: 'lan' gets its private address,
# 'vpn' its tailnet/VPN address (and a public address, which is not LAN).
sub house_dns_row_addresses {
	my ($row, $path) = @_;
	return () unless ref $row eq 'HASH';
	my @list;
	my $ip = house_dns_ipv4($row->{'ip'});
	if ($path eq 'vpn') {
		for my $key (qw(vpn_ip tailnet_ip)) {
			my $v = house_dns_ipv4($row->{$key});
			push @list, $v if defined $v;
		}
		push @list, $ip if defined $ip && !house_dns_is_lan($ip);
	} else {
		push @list, $ip if defined $ip && house_dns_is_lan($ip);
	}
	my %seen;
	return grep { !$seen{$_}++ } @list;
}

# A service port for the SRV record, or undef.
sub house_dns_port {
	my ($value) = @_;
	return unless defined $value && length $value;
	return unless $value =~ /\A\d{1,5}\z/;
	my $port = $value + 0;
	return if $port < 1 || $port > 65535;
	return $port;
}

# The canonical digest of a zone: any roster change - a name, an address, a
# port - changes it, so a cached answer minted against an older digest is not
# served (no cache resurrection of a retired machine).
sub house_dns_digest {
	my ($zone) = @_;
	return unless ref $zone eq 'HASH';
	my $names = ref $zone->{'names'} eq 'HASH' ? $zone->{'names'} : {};
	my @lines;
	for my $label (sort keys %$names) {
		my $entry = $names->{$label};
		next unless ref $entry eq 'HASH';
		my $lan  = join(',', sort @{ $entry->{'a_lan'} || [] });
		my $vpn  = join(',', sort @{ $entry->{'a_vpn'} || [] });
		my $aaaa = join(',', sort @{ $entry->{'aaaa'}  || [] });
		push @lines, join('|', $label, $lan, $vpn, $aaaa, ($entry->{'ttl'} // $HOUSE_DNS_DEFAULT_TTL));
	}
	for my $ip (sort keys %{ $zone->{'ptr'} || {} }) {
		push @lines, 'ptr|' . $ip . '|' . $zone->{'ptr'}{$ip};
	}
	for my $row (sort { ($a->{'target'} // '') cmp ($b->{'target'} // '') || ($a->{'port'} // 0) <=> ($b->{'port'} // 0) }
		@{ $zone->{'srv'} || [] }) {
		push @lines, join('|', 'srv', ($row->{'name'} // ''), ($row->{'target'} // ''), ($row->{'port'} // ''));
	}
	return sha256_hex(join("\n", @lines));
}

# Build the house zone from roster rows.
#
# Returns a hashref:
#   zone      - 'house.internal'
#   ttl       - default TTL in seconds
#   names     - label => { name, label, a_lan, a_vpn, aaaa, ttl, signatorial,
#                          hostname, fqdn, ws_port }
#   order     - labels in roster order
#   ptr       - ip => full name (every address the roster gave)
#   srv       - [ { name, target, port, priority, weight, ttl, signatorial } ]
#   conflicts - [ { label, signatorial } ] for a second row claiming a label
#   digest    - house_dns_digest of the result
#   built_ms  - the caller's clock
sub house_dns_zone_build {
	my ($rows, $opts) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	$opts = {} unless ref $opts eq 'HASH';
	my $ttl = defined $opts->{'ttl'} ? int($opts->{'ttl'}) : $HOUSE_DNS_DEFAULT_TTL;
	$ttl = $HOUSE_DNS_DEFAULT_TTL if $ttl <= 0;
	my $now_ms = defined $opts->{'now_ms'} ? int($opts->{'now_ms'}) : int(time() * 1000);

	my %names;
	my %ptr;
	my @srv;
	my @conflicts;
	my @order;

	foreach my $row (@$rows) {
		next unless ref $row eq 'HASH';
		my $label = house_dns_host_label($row);
		next unless defined $label;
		my $name = $label . '.' . $HOUSE_DNS_ZONE;
		my @lan = house_dns_row_addresses($row, 'lan');
		my @vpn = house_dns_row_addresses($row, 'vpn');
		my $sign = defined $row->{'signatorial'} ? $row->{'signatorial'} : '';

		if (exists $names{$label}) {
			# Two roster rows claim the same label: keep the first name and
			# merge the addresses, and say so instead of silently dropping one.
			push @conflicts, { label => $label, signatorial => $sign };
			my $entry = $names{$label};
			push @{ $entry->{'a_lan'} }, @lan;
			push @{ $entry->{'a_vpn'} }, @vpn;
			my (%seen_lan, %seen_vpn);
			$entry->{'a_lan'} = [ grep { !$seen_lan{$_}++ } @{ $entry->{'a_lan'} } ];
			$entry->{'a_vpn'} = [ grep { !$seen_vpn{$_}++ } @{ $entry->{'a_vpn'} } ];
		} else {
			$names{$label} = {
				name        => $name,
				label       => $label,
				a_lan       => [@lan],
				a_vpn       => [@vpn],
				aaaa        => [],
				ttl         => $ttl,
				signatorial => $sign,
				hostname    => defined $row->{'hostname'} ? $row->{'hostname'} : '',
				fqdn        => defined $row->{'fqdn'} ? $row->{'fqdn'} : '',
				ws_port     => defined $row->{'ws_port'} ? $row->{'ws_port'} : '',
			};
			push @order, $label;
		}
		foreach my $ip (@lan, @vpn) {
			$ptr{$ip} = $name unless exists $ptr{$ip};
		}
		my $port = house_dns_port($row->{'ws_port'});
		if (defined $port) {
			push @srv, {
				name        => '_jawnos._tcp.' . $HOUSE_DNS_ZONE,
				target      => $name,
				port        => $port,
				priority    => 1,
				weight      => 1,
				ttl         => $ttl,
				signatorial => $sign,
			};
		}
	}

	my $zone = {
		zone      => $HOUSE_DNS_ZONE,
		ttl       => $ttl,
		names     => \%names,
		order     => \@order,
		ptr       => \%ptr,
		srv       => \@srv,
		conflicts => \@conflicts,
		built_ms  => $now_ms,
	};
	$zone->{'digest'} = house_dns_digest($zone);
	return $zone;
}

# The addresses a name answers with on one path ('lan' or 'vpn').
sub house_dns_zone_split {
	my ($zone, $label, $path) = @_;
	return () unless ref $zone eq 'HASH' && defined $label;
	my $entry = $zone->{'names'}{$label};
	return () unless ref $entry eq 'HASH';
	return @{ $path eq 'vpn' ? ($entry->{'a_vpn'} || []) : ($entry->{'a_lan'} || []) };
}

# Whether a name belongs to the house zone.
sub house_dns_zone_in_house {
	my ($name) = @_;
	return 0 unless defined $name && length $name;
	my $norm = lc($name);
	$norm =~ s/\.$//;
	return 1 if $norm eq $HOUSE_DNS_ZONE;
	my $suffix = '.' . $HOUSE_DNS_ZONE;
	return length($norm) > length($suffix) && substr($norm, -length($suffix)) eq $suffix ? 1 : 0;
}

# The label of a name inside the house zone, or undef when it is the zone apex,
# a deeper name, or not in the zone at all.
sub house_dns_zone_label {
	my ($name) = @_;
	return unless house_dns_zone_in_house($name);
	my $norm = lc($name);
	$norm =~ s/\.$//;
	my $suffix = '.' . $HOUSE_DNS_ZONE;
	return unless length($norm) > length($suffix);
	return substr($norm, 0, length($norm) - length($suffix));
}

# Look one name up on one path.
#
# Returns a result hashref:
#   in-house, answered    -> { rcode => 'NOERROR', authoritative => 1, ttl, records }
#   in-house, no records  -> { rcode => 'NODATA',  authoritative => 1, ttl }
#   in-house, unknown     -> { rcode => 'NXDOMAIN', authoritative => 1, ttl }
#   out-of-house          -> { rcode => 'OUT_OF_HOUSE', forward => 1 }
# A non-roster name is never answered from the house zone: it is out of house
# and goes upstream, which is where the WAN blackout refusal is decided.
sub house_dns_lookup {
	my ($zone, $name, $qtype, $path) = @_;
	$path = 'vpn' unless defined $path && $path eq 'lan';
	my $ttl = ref $zone eq 'HASH' && defined $zone->{'ttl'} ? $zone->{'ttl'} : $HOUSE_DNS_DEFAULT_TTL;
	return { rcode => 'OUT_OF_HOUSE', forward => 1 } unless house_dns_zone_in_house($name);
	my $label = house_dns_zone_label($name);
	return { rcode => 'NXDOMAIN', authoritative => 1, ttl => $ttl, zone => $HOUSE_DNS_ZONE }
		unless defined $label && length $label;
	my $entry = ref $zone eq 'HASH' && ref $zone->{'names'} eq 'HASH' ? $zone->{'names'}{$label} : undef;
	return { rcode => 'NXDOMAIN', authoritative => 1, ttl => $ttl, zone => $HOUSE_DNS_ZONE } unless ref $entry eq 'HASH';

	my $type = defined $qtype ? uc($qtype) : 'A';
	my $base = { authoritative => 1, ttl => ($entry->{'ttl'} // $ttl), zone => $HOUSE_DNS_ZONE, name => $entry->{'name'}, digest => ($zone->{'digest'} // '') };
	if ($type eq 'A') {
		my @addr = house_dns_zone_split($zone, $label, $path);
		return { %$base, rcode => 'NODATA' } unless @addr;
		return { %$base, rcode => 'NOERROR', records => [ map { { type => 'A', address => $_ } } @addr ] };
	}
	if ($type eq 'AAAA') {
		my @addr = @{ $entry->{'aaaa'} || [] };
		return { %$base, rcode => 'NODATA' } unless @addr;
		return { %$base, rcode => 'NOERROR', records => [ map { { type => 'AAAA', address => $_ } } @addr ] };
	}
	if ($type eq 'TXT') {
		my @txt = @{ $entry->{'txt'} || [] };
		return { %$base, rcode => 'NODATA' } unless @txt;
		return { %$base, rcode => 'NOERROR', records => [ map { { type => 'TXT', text => $_ } } @txt ] };
	}
	if ($type eq 'SRV') {
		my @rows = grep { ($_->{'target'} // '') eq $entry->{'name'} } @{ $zone->{'srv'} || [] };
		return { %$base, rcode => 'NODATA' } unless @rows;
		return { %$base, rcode => 'NOERROR',
			records => [ map { { type => 'SRV', target => $_->{'target'}, port => $_->{'port'}, priority => $_->{'priority'}, weight => $_->{'weight'} } } @rows ] };
	}
	return { %$base, rcode => 'NODATA' };
}

# Reverse lookup by address. PTR answers only for an address the roster gave.
sub house_dns_lookup_ptr {
	my ($zone, $ip) = @_;
	my $norm = house_dns_ipv4($ip);
	return { rcode => 'NXDOMAIN', authoritative => 1, zone => $HOUSE_DNS_ZONE } unless defined $norm;
	my $name = ref $zone eq 'HASH' && ref $zone->{'ptr'} eq 'HASH' ? $zone->{'ptr'}{$norm} : undef;
	return { rcode => 'NXDOMAIN', authoritative => 1, zone => $HOUSE_DNS_ZONE } unless defined $name;
	return { rcode => 'NOERROR', authoritative => 1, name => $name,
		records => [ { type => 'PTR', name => $name } ],
		ttl => (ref $zone eq 'HASH' ? $zone->{'ttl'} : $HOUSE_DNS_DEFAULT_TTL),
		zone => $HOUSE_DNS_ZONE };
}

# Whether a client address may ask the house resolver at all: only an address
# the roster gave. A guest is refused whole - owner decision, section 8.
sub house_dns_client_allowed {
	my ($zone, $addr) = @_;
	my $norm = house_dns_ipv4($addr);
	return 0 unless defined $norm;
	return 0 unless ref $zone eq 'HASH' && ref $zone->{'ptr'} eq 'HASH';
	return exists $zone->{'ptr'}{$norm} ? 1 : 0;
}

# The refusal for a non-roster client.
sub house_dns_refuse_guest {
	my ($addr) = @_;
	my $who = defined $addr && length $addr ? $addr : 'client';
	return { rcode => 'REFUSED', authoritative => 0, error => 'not a roster client: the house resolver serves owned machines only', client => $who };
}

# The refusal for an out-of-house name when the upstream did not answer.
# Deliberately not a cached answer: the owner asked for a clean failure and an
# IP resolve, never a stale name.
sub house_dns_upstream_refusal {
	my ($upstream, $why) = @_;
	my $host = defined $upstream && length $upstream ? $upstream : 'upstream';
	my $reason = defined $why && length $why ? $why : 'unreachable';
	return { rcode => 'SERVFAIL', authoritative => 0, forward => 1, cache => 'none',
		error => "out-of-house name not answered: $host $reason - resolve by address" };
}

# The cache key for one lookup.
sub house_dns_cache_key {
	my ($zone, $name, $qtype, $path) = @_;
	my $norm = defined $name ? lc($name) : '';
	$norm =~ s/\.$//;
	my $type = defined $qtype ? uc($qtype) : 'A';
	my $where = defined $path && $path eq 'lan' ? 'lan' : 'vpn';
	return join('|', $norm, $type, $where);
}

# Read a cache entry: a hit only while unexpired and minted against the same
# zone digest, so a roster change invalidates every answer at once.
sub house_dns_cache_get {
	my ($cache, $key, $digest, $now_ms) = @_;
	return unless ref $cache eq 'HASH' && defined $key;
	my $entry = $cache->{$key};
	return unless ref $entry eq 'HASH';
	my $now = defined $now_ms ? int($now_ms) : int(time() * 1000);
	return if defined $entry->{'expires_ms'} && $entry->{'expires_ms'} <= $now;
	return if defined $digest && defined $entry->{'digest'} && $entry->{'digest'} ne $digest;
	return $entry->{'result'};
}

# Store a cache entry for its own TTL, stamped with the zone digest.
sub house_dns_cache_put {
	my ($cache, $key, $digest, $result, $now_ms) = @_;
	return unless ref $cache eq 'HASH' && defined $key && ref $result eq 'HASH';
	my $now = defined $now_ms ? int($now_ms) : int(time() * 1000);
	my $ttl = defined $result->{'ttl'} && $result->{'ttl'} > 0 ? int($result->{'ttl'}) : $HOUSE_DNS_DEFAULT_TTL;
	$cache->{$key} = { digest => (defined $digest ? $digest : ''), result => $result, expires_ms => $now + $ttl * 1000 };
	return $cache->{$key};
}

# Drop every expired entry from a cache.
sub house_dns_cache_prune {
	my ($cache, $now_ms) = @_;
	return 0 unless ref $cache eq 'HASH';
	my $now = defined $now_ms ? int($now_ms) : int(time() * 1000);
	my $dropped = 0;
	for my $key (keys %$cache) {
		my $entry = $cache->{$key};
		if (!ref $entry eq 'HASH' || (defined $entry->{'expires_ms'} && $entry->{'expires_ms'} <= $now)) {
			delete $cache->{$key};
			$dropped++;
		}
	}
	return $dropped;
}

1;

# The zone snapshot text the Rust daemon reads (kernel/crates/j-dns host.rs):
#
#   jpndns 1
#   zone house.internal
#   digest <sha256>
#   ttl <seconds>
#   name <label> <ttl> <lan-list|-> <vpn-list|-> <aaaa-list|-> [txt ...]
#   ptr <ip> <full name>
#   srv <name> <target> <port> <priority> <weight>
#   client <ip>
#
# It is plain data: the daemon parses it, refuses a snapshot it cannot read and
# keeps the previous zone when a new publish is malformed.
sub house_dns_zone_snapshot {
	my ($zone) = @_;
	return '' unless ref $zone eq 'HASH';
	my $apex = defined $zone->{'zone'} ? $zone->{'zone'} : $HOUSE_DNS_ZONE;
	my $ttl = defined $zone->{'ttl'} ? $zone->{'ttl'} : $HOUSE_DNS_DEFAULT_TTL;
	my @lines = ('# house DNS zone snapshot', 'jpndns 1', "zone $apex", 'digest ' . ($zone->{'digest'} // 'none'), "ttl $ttl");
	for my $label (@{ $zone->{'order'} || [] }) {
		my $entry = $zone->{'names'}{$label};
		next unless ref $entry eq 'HASH';
		my $lan = @{ $entry->{'a_lan'} || [] } ? join(',', @{ $entry->{'a_lan'} }) : '-';
		my $vpn = @{ $entry->{'a_vpn'} || [] } ? join(',', @{ $entry->{'a_vpn'} }) : '-';
		my $aaaa = @{ $entry->{'aaaa'} || [] } ? join(',', @{ $entry->{'aaaa'} }) : '-';
		my @txt = map { my $t = $_; $t =~ s/\s+/_/g; $t } @{ $entry->{'txt'} || [] };
		push @lines, join(' ', 'name', $label, ($entry->{'ttl'} // $ttl), $lan, $vpn, $aaaa, @txt);
	}
	for my $ip (sort keys %{ $zone->{'ptr'} || {} }) {
		push @lines, 'ptr ' . $ip . ' ' . $zone->{'ptr'}{$ip};
	}
	for my $row (@{ $zone->{'srv'} || [] }) {
		next unless ref $row eq 'HASH';
		push @lines, join(' ', 'srv', $row->{'name'}, $row->{'target'}, $row->{'port'}, ($row->{'priority'} // 1), ($row->{'weight'} // 1));
	}
	my %client;
	for my $ip (sort keys %{ $zone->{'ptr'} || {} }) {
		$client{$ip} = 1;
	}
	for my $ip (sort keys %client) {
		push @lines, "client $ip";
	}
	return join("\n", @lines) . "\n";
}

# The status row the Network page shows for the house resolver: what it serves,
# its zone and digest, how many names and clients it knows, and the policy the
# owner fixed (guests refused, a blackout answers cleanly by address). Only
# documented fields, so nothing secret can ride it into the page.
sub house_dns_status_row {
	my ($zone, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $have = ref $zone eq 'HASH' ? 1 : 0;
	my $names = $have && ref $zone->{'names'} eq 'HASH' ? scalar keys %{ $zone->{'names'} } : 0;
	my $clients = $have && ref $zone->{'ptr'} eq 'HASH' ? scalar keys %{ $zone->{'ptr'} } : 0;
	return {
		present    => $have,
		zone       => ($have && defined $zone->{'zone'} ? $zone->{'zone'} : $HOUSE_DNS_ZONE),
		digest     => ($have && defined $zone->{'digest'} ? $zone->{'digest'} : ''),
		names      => $names,
		clients    => $clients,
		ttl        => ($have && defined $zone->{'ttl'} ? $zone->{'ttl'} : $HOUSE_DNS_DEFAULT_TTL),
		port       => (defined $opts->{'port'} ? $opts->{'port'} : 53),
		upstream   => (defined $opts->{'upstream'} ? $opts->{'upstream'} : 'none'),
		daemon     => (defined $opts->{'daemon'} ? $opts->{'daemon'} : 'stopped'),
		dropped    => (defined $opts->{'dropped'} ? $opts->{'dropped'} : 0),
		guest      => 'refused',
		blackout   => 'clean_fail_resolve_by_address',
		magicdns   => 'kept_until_parity',
	};
}

# A dotted-quad IPv4 address with every octet 0..255 and no leading zeros: the
# form a resolver line may carry. 999.1.1.1, 01.2.3.4 and any newline are refused.
sub house_dns_ipv4_ok {
	my ($value) = @_;
	return 0 unless defined $value && !ref $value;
	return $value =~ /\A(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\z/ ? 1 : 0;
}

# The resolver order a client should use. The house resolver leads only while
# the house path (VPN or LAN) is the arrival path, because the resolver is
# reached by the house address; without a house server the client keeps its own
# resolvers rather than a dead first server. Pure data: the caller writes the
# resolv.conf / systemd-resolved shape it needs.
sub house_dns_resolver_order {
	my ($path, $house_server, $upstreams) = @_;
	my @fallback = ref $upstreams eq 'ARRAY'
		? grep { house_dns_ipv4_ok($_) } @$upstreams
		: ();
	my $server = house_dns_ipv4_ok($house_server) ? $house_server : undef;
	my $lead = defined $server && defined $path && ($path eq 'vpn' || $path eq 'lan') ? $server : undef;
	my @order = $lead ? ($lead, @fallback) : @fallback;
	my %seen;
	@order = grep { !$seen{$_}++ } @order;
	return {
		path    => (defined $path ? $path : 'none'),
		house   => (defined $lead ? 1 : 0),
		servers => \@order,
		search  => $HOUSE_DNS_ZONE,
	};
}
