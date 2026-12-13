package subs;

# The Guide's network answers: the Network app's own stored record - the
# saved profiles and the default addressing block the panel edits, the last
# profile JawnOS applied (its network, interface, method, address, gateway
# and DNS), whether JawnOS manages networking, the dozens-of-seconds-old
# cached manager reading, the stored public-IP lookup, the public-relay
# settings, and the JawnOS Bluetooth devices the bridge has lately seen.
# Read-only and bounded.
#
# Sources are the same offline sources the panel's helpers read, and nothing
# else: subs::network_config (the cache/file profile store), 
# subs::network_last_applied (the applied cache/file row),
# subs::network_takeover_state (the takeover ledger cache/file), a direct
# subs::cache_get of the network manager cache (only while it is fresh - the
# subs::network_manager helper is never called), a direct cache_get of the
# public_ip_lookup cache the panel's Look up button writes (never a fresh
# lookup), the derp_public_relay/regions settings rows, and
# subs::ble_device_listing (the devices rows the Bluetooth tab lists).
#
# Boundaries: this module never calls the network helper, a Manager sub, a
# socket or a live probe of any kind - no scan, no join, no radio or VPN
# toggle, no internet reachability check. Modes with no offline-readable
# source (live internet, the full interface list, VPN/tailscale state, the
# Wi-Fi radio and signal, Bluetooth power/paired state) are declined with
# that reason, and the Network panel shows them live. Saved-network answers
# use only whitelisted profile fields (name, kind, method, address, prefix,
# gateway, DNS): a passphrase is never read, held or spoken here. Writing
# stays with the staged network app actions through
# help::network_intent_plan; nothing here connects anything.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub _guide_network_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_network_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_network_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $when = localtime(int($ms / 1000))->strftime('%A, %B %d, %Y at %I:%M %p');
	$when =~ s/ at 0(\d)/ at $1/;
	return $when;
}

sub _guide_network_anchor {
	my ($args) = @_;
	my $anchor = _guide_network_num($args->{'timestamp'});
	if (defined $anchor && $anchor > 0 && $anchor < 100000000000) {
		$anchor *= 1000;
	}
	$anchor = eval { &subs::rightNow() } unless defined $anchor && $anchor > 0;
	$anchor = int($anchor) if defined $anchor && $anchor =~ /^-?[0-9]+$/;
	return $anchor;
}

# The saved profile store, cleaned by its own helper. A missing store reads
# as the empty default store, never as an invented network.
sub _guide_network_config {
	my $config = eval { &subs::network_config() };
	return ref $config eq 'HASH' ? $config : { manage => 0, auto => 1, takeover => 1, profiles => {}, default => { method => 'dhcp', dns => [] } };
}

sub _guide_network_profiles {
	my ($config) = @_;
	my $profiles = ref $config->{'profiles'} eq 'HASH' ? $config->{'profiles'} : {};
	my @rows;
	foreach my $key (sort keys %{$profiles}) {
		my $p = $profiles->{$key};
		next unless ref $p eq 'HASH';
		my $kind = lc _guide_network_clean($p->{'kind'} // '');
		my $real_key = _guide_network_clean($p->{'key'} // $key);
		$kind = $1 if !length $kind && $real_key =~ /^(wifi|ethernet):/;
		my $ssid = _guide_network_clean($p->{'ssid'} // ($real_key =~ /^wifi:(.*)$/s ? $1 : ''));
		my $interface = _guide_network_clean($p->{'interface'} // ($real_key =~ /^ethernet:(.*)$/ ? $1 : ''));
		my $dns = ref $p->{'dns'} eq 'ARRAY' ? [ map { _guide_network_clean($_) } grep { ref $_ ne 'HASH' && ref $_ ne 'ARRAY' } @{$p->{'dns'}} ] : [];
		# Whitelisted fields only: no credential-shaped field is carried out
		# of the store, whatever a stored row happens to hold.
		push @rows, {
			kind => $kind, key => $real_key, ssid => $ssid, interface => $interface,
			method => _guide_network_method($p), address => _guide_network_clean($p->{'address'} // ''),
			prefix => _guide_network_clean($p->{'prefix'} // ''), gateway => _guide_network_clean($p->{'gateway'} // ''),
			dns => $dns,
			name => length $ssid ? $ssid : $interface,
		};
	}
	return \@rows;
}

sub _guide_network_method {
	my ($p) = @_;
	my $m = lc _guide_network_clean($p->{'method'} // '');
	return length $m ? $m : 'dhcp';
}

sub _guide_network_applied {
	my $applied = eval { &subs::network_last_applied() };
	return ref $applied eq 'HASH' ? $applied : {};
}

sub _guide_network_takeover {
	my $rows = eval { &subs::network_takeover_state() };
	return ref $rows eq 'ARRAY' ? $rows : [];
}

# The manager reading the status poll cached (30s warranty), read directly:
# subs::network_manager would call the live helper when the cache is cold,
# and this module never does. Stale or missing stays unread.
sub _guide_network_manager_cache {
	my ($anchor) = @_;
	my $cached = eval { &subs::cache_get({ app => 'network', context => 'manager' }) };
	return undef unless ref $cached eq 'HASH' && ref $cached->{'manager'} eq 'HASH';
	my $at = _guide_network_num($cached->{'at'});
	return undef unless defined $at && defined $anchor;
	my $age = $anchor - $at;
	return undef unless $age >= 0 && $age < 30000;
	return $cached->{'manager'};
}

# The panel Look-up answer, as cached by its button (ten minutes fresh).
# A fresh lookup is never run from here.
sub _guide_network_public_ip_cache {
	my ($anchor) = @_;
	my $cached = eval { &subs::cache_get({ app => 'network', context => 'public_ip_lookup' }) };
	return undef unless ref $cached eq 'HASH' && $cached->{'ok'};
	my $ip = _guide_network_clean($cached->{'ip'} // '');
	return undef unless length $ip;
	my $at = _guide_network_num($cached->{'at'});
	my $fresh = (defined $at && defined $anchor && $anchor - $at >= 0 && $anchor - $at < 600000) ? 1 : 0;
	return { ip => $ip, family => _guide_network_clean($cached->{'family'} // ''), at => $at, fresh => $fresh };
}

sub _guide_network_derp {
	my $relay = eval { &subs::setting_grabber({ app => 'network', setting => 'derp_public_relay', device => 'all' }) };
	my $regions = eval { &subs::setting_grabber({ app => 'network', setting => 'derp_public_regions', device => 'all' }) };
	$relay = _guide_network_clean($relay // '');
	$regions = _guide_network_clean($regions // '');
	$regions = 'all' unless length $regions;
	my $catalog = eval { &subs::cache_get({ app => 'network', context => 'derp_region_catalog' }) };
	my $offered = (ref $catalog eq 'HASH' && ref $catalog->{'regions'} eq 'ARRAY') ? scalar(@{$catalog->{'regions'}}) : undef;
	return { relay => $relay, regions => $regions, offered => $offered };
}

# Name matching over the saved profiles, the panel's own rule: an exact name
# (key, SSID, interface or the bare name after the kind prefix) wins, else
# every non-generic word of the ask must appear in one candidate's name.
# Several loose hits are ambiguous and settle nothing.
sub _guide_network_find_profile {
	my ($rows, $want) = @_;
	my $needle = lc _guide_network_clean($want);
	return (undef, 'none') unless length $needle;
	my %generic = map { $_ => 1 } qw(wifi wi_fi wireless network saved the my our this that profile);
	my @tokens = grep { length && !$generic{$_} } split /\s+/, $needle;
	@tokens = ($needle) unless @tokens;
	my $names_of = sub {
		my ($p) = @_;
		return grep { length } ($p->{'key'}, $p->{'ssid'}, $p->{'interface'},
			($p->{'key'} =~ /^[a-z]+:(.*)$/s ? $1 : ''), $p->{'name'});
	};
	my ($exact) = grep {
		my $p = $_;
		grep { lc $_ eq $needle } $names_of->($p)
	} @{$rows};
	return ($exact, 'exact') if $exact;
	my @hits;
	foreach my $p (@{$rows}) {
		my $hit = 0;
		foreach my $candidate ($names_of->($p)) {
			my $shape = lc $candidate;
			my $all = 1;
			foreach my $token (@tokens) {
				$all = 0 unless index($shape, $token) >= 0;
			}
			if ($all) { $hit = 1; last; }
		}
		push @hits, $p if $hit;
	}
	return (undef, 'none') unless @hits;
	return ($hits[0], 'loose') if @hits == 1;
	return (undef, 'ambiguous');
}

sub _guide_network_profile_text {
	my ($p) = @_;
	return 'a saved network' unless ref $p eq 'HASH';
	my $kind = ($p->{'kind'} // '') eq 'ethernet' ? 'wired profile' : 'Wi-Fi network';
	my $name = _guide_network_clean($p->{'name'} // '');
	$name = _guide_network_clean($p->{'key'} // '') unless length $name;
	my $text = "'" . $name . "' (" . $kind . ", " . ($p->{'method'} || 'dhcp') . ')';
	if (($p->{'method'} // '') eq 'static' && length($p->{'address'} // '')) {
		$text .= ' ' . $p->{'address'};
		$text .= '/' . $p->{'prefix'} if defined $p->{'prefix'} && length $p->{'prefix'};
	}
	$text .= ', gateway ' . $p->{'gateway'} if length($p->{'gateway'} // '');
	$text .= ', DNS ' . join(', ', @{$p->{'dns'} || []}) if ref $p->{'dns'} eq 'ARRAY' && @{$p->{'dns'}};
	return $text;
}

sub _guide_network_applied_text {
	my ($applied) = @_;
	return '' unless ref $applied eq 'HASH' && scalar keys %{$applied};
	my $kind = lc _guide_network_clean($applied->{'kind'} // '');
	my $key = _guide_network_clean($applied->{'key'} // '');
	my $label;
	if ($kind eq 'wifi' || $key =~ /^wifi:/) {
		my $ssid = $key =~ /^wifi:(.*)$/s ? $1 : $key;
		$label = "Wi-Fi '" . $ssid . "'";
	}
	elsif ($kind eq 'ethernet' || $key =~ /^ethernet:/) {
		my $iface = _guide_network_clean($applied->{'interface'} // ($key =~ /^ethernet:(.*)$/ ? $1 : $key));
		$label = "wired profile '" . $iface . "'";
	}
	else {
		$label = 'network ' . ($key || 'unknown');
	}
	my $iface = _guide_network_clean($applied->{'interface'} // '');
	my $text = $label;
	$text .= ' on ' . $iface if length $iface;
	my $method = lc _guide_network_clean($applied->{'method'} // '');
	$text .= ' by ' . $method if length $method;
	my $address = _guide_network_clean($applied->{'address'} // '');
	my $prefix = _guide_network_clean($applied->{'prefix'} // '');
	$text .= ', address ' . $address . (length $prefix ? '/' . $prefix : '') if length $address;
	my $gateway = _guide_network_clean($applied->{'gateway'} // '');
	$text .= ', gateway ' . $gateway if length $gateway;
	my $dns = ref $applied->{'dns'} eq 'ARRAY' ? [ map { _guide_network_clean($_) } grep { defined $_ && !ref $_ } @{$applied->{'dns'}} ] : [];
	$text .= ', DNS ' . join(', ', @{$dns}) if @{$dns};
	return $text;
}

sub _guide_network_dropped {
	my ($mode) = @_;
	my %reason = (
		internet => 'I have no stored internet-reachable result to read: that check is live in the Network panel, and I do not probe the network here.',
		reachable => 'I have no stored internet-reachable result to read: that check is live in the Network panel, and I do not probe the network here.',
		interfaces => 'I have no stored list of this machine\'s interfaces: the panel reads them live, and I do not probe the network here. The last applied interface is in the connection answer.',
		interface => 'I have no stored list of this machine\'s interfaces: the panel reads them live, and I do not probe the network here. The last applied interface is in the connection answer.',
		vpn => 'I have no stored VPN state to read: the panel reads VPN connections live, and I do not probe the network here.',
		tailscale => 'I have no stored VPN state to read: the panel reads VPN connections live, and I do not probe the network here.',
		radio => 'I have no stored Wi-Fi radio or signal reading: the panel shows those live, and I do not probe the network here.',
		signal => 'I have no stored Wi-Fi signal reading: the panel shows it live, and I do not probe the network here.',
		scan => 'I do not scan for Wi-Fi networks: scanning is live in the Network panel.',
		bluetooth => 'I have no stored Bluetooth power, paired or connected state: the panel reads Bluetooth live, and I do not touch the radio here. The JawnOS Bluetooth devices lately seen are in the bluetooth_devices answer.',
		peers => 'I do not list the neighbouring devices here: the panel draws them from live neighbour readings.',
	);
	return $reason{$mode};
}

# Answer one network question. $args: mode (status, connection, wifi, saved,
# one, default, manage, public_ip, derp, bluetooth_devices, counts), name,
# q/search, count, timestamp. Returns {ok, speech} or {ok => 0, error}.
# Read-only: nothing here scans, connects or probes.
sub guide_network_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_network_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'status' unless length $mode;
	$mode = 'status' if $mode eq 'summary' || $mode eq 'overview';
	$mode = 'connection' if $mode eq 'current' || $mode eq 'now' || $mode eq 'live' || $mode eq 'applied';
	$mode = 'wifi' if $mode eq 'ssid' || $mode eq 'wi_fi';
	$mode = 'saved' if $mode eq 'networks' || $mode eq 'profiles' || $mode eq 'list' || $mode eq 'saved_networks';
	$mode = 'one' if $mode eq 'profile' || $mode eq 'detail' || $mode eq 'read';
	$mode = 'public_ip' if $mode eq 'public' || $mode eq 'outward' || $mode eq 'external_ip';
	$mode = 'derp' if $mode eq 'relay' || $mode eq 'public_relay';
	$mode = 'bluetooth_devices' if $mode eq 'ble' || $mode eq 'ble_devices' || $mode eq 'jawnos_bluetooth';
	$mode = 'counts' if $mode eq 'count';

	my $dropped = _guide_network_dropped($mode);
	return { ok => 0, error => $dropped } if defined $dropped;

	my %known = map { $_ => 1 } qw(status connection wifi saved one default manage public_ip derp bluetooth_devices counts);
	return { ok => 0, error => 'I could not read that network question.' } unless $known{$mode};

	my $anchor = _guide_network_anchor($args);

	my $count = _guide_network_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $config = _guide_network_config();
	my $profiles = _guide_network_profiles($config);
	my @wifi = grep { ($_->{'kind'} // '') ne 'ethernet' } @{$profiles};
	my @wired = grep { ($_->{'kind'} // '') eq 'ethernet' } @{$profiles};
	my $applied = _guide_network_applied();

	my $want = _guide_network_clean($args->{'name'} // $args->{'q'} // $args->{'search'} // '');

	if ($mode eq 'one') {
		return { ok => 0, error => 'Name a saved network or interface to read.' } unless length $want;
		my ($pick, $how) = _guide_network_find_profile($profiles, $want);
		return { ok => 0, error => 'That name matches more than one saved network, so I will not guess which one you mean.' } if ($how // '') eq 'ambiguous';
		return { ok => 1, speech => 'No saved network or profile matches ' . $want . '.' } unless $pick;
		return { ok => 1, speech => 'Saved profile ' . _guide_network_profile_text($pick) . '.' };
	}

	if ($mode eq 'counts') {
		my $speech = scalar(@{$profiles}) . ' saved profile' . (@{$profiles} == 1 ? '' : 's')
			. ': ' . scalar(@wifi) . ' Wi-Fi, ' . scalar(@wired) . ' wired';
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'default') {
		my $default = ref $config->{'default'} eq 'HASH' ? $config->{'default'} : {};
		my $method = lc _guide_network_clean($default->{'method'} // 'dhcp');
		$method = 'dhcp' unless length $method;
		my $speech = 'The default profile is ' . $method;
		if ($method eq 'static') {
			my $address = _guide_network_clean($default->{'address'} // '');
			my $prefix = _guide_network_clean($default->{'prefix'} // '');
			$speech .= ' ' . $address . (length $prefix ? '/' . $prefix : '') if length $address;
			my $gateway = _guide_network_clean($default->{'gateway'} // '');
			$speech .= ', gateway ' . $gateway if length $gateway;
		}
		my $dns = ref $default->{'dns'} eq 'ARRAY' ? [ map { _guide_network_clean($_) } grep { defined $_ && !ref $_ } @{$default->{'dns'}} ] : [];
		$speech .= ', DNS ' . join(', ', @{$dns}) if @{$dns};
		$speech .= '. A network without a profile of its own follows the default.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'connection') {
		my $text = _guide_network_applied_text($applied);
		return { ok => 1, speech => 'No connection is recorded as applied yet: JawnOS has not stored an applied network profile on this machine.' }
			unless length $text;
		my $speech = 'The last applied connection is ' . $text;
		$speech .= $applied->{'ok'} ? ' (applied successfully' : ' (the last apply failed: ' . _guide_network_clean($applied->{'error'} // 'unknown error') . '; applied';
		my $at = _guide_network_num($applied->{'at'});
		$speech .= ' at ' . _guide_network_when($at) if defined $at;
		my $stack = _guide_network_clean($applied->{'stack'} // '');
		$speech .= ' through ' . $stack if length $stack;
		$speech .= ').';
		$speech .= ' This is the stored record, not a live reading.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'wifi') {
		my @parts;
		my $applied_kind = lc _guide_network_clean($applied->{'kind'} // '');
		my $applied_key = _guide_network_clean($applied->{'key'} // '');
		if ($applied_kind eq 'wifi' || $applied_key =~ /^wifi:/) {
			my $ssid = _guide_network_clean($applied->{'ssid'} // '');
			$ssid = $1 if !length $ssid && $applied_key =~ /^wifi:(.*)$/s;
			$ssid = $applied_key unless length $ssid;
			my $iface = _guide_network_clean($applied->{'interface'} // '');
			push @parts, "The stored record is Wi-Fi '" . $ssid . "'" . (length $iface ? ' on ' . $iface : '');
		}
		else {
			push @parts, 'The stored record is not a Wi-Fi connection';
		}
		if (@wifi) {
			push @parts, 'saved Wi-Fi networks (' . scalar(@wifi) . '): ' . join(', ', map { "'" . ($_->{'ssid'} || $_->{'name'}) . "'" } @wifi);
		}
		else {
			push @parts, 'no saved Wi-Fi networks';
		}
		push @parts, 'I have no stored radio or signal reading; the Network panel shows those live';
		return { ok => 1, speech => join('; ', @parts) . '.' };
	}

	if ($mode eq 'saved') {
		my @pool = @{$profiles};
		if (length $want) {
			my $needle = lc $want;
			@pool = grep {
				my $p = $_;
				index(lc(join(' ', $p->{'key'}, $p->{'ssid'}, $p->{'interface'}, $p->{'name'})), $needle) >= 0
			} @pool;
		}
		return { ok => 1, speech => 'No saved network or profile matches ' . $want . '.' } if length $want && !@pool;
		return { ok => 1, speech => 'No saved networks or profiles are stored.' } unless @pool;
		my @shown = @pool[0 .. (@pool < $count ? $#pool : $count - 1)];
		my $speech = 'Saved networks and profiles (' . scalar(@pool) . '): '
			. join('; ', map { _guide_network_profile_text($_) } @shown);
		$speech .= '; and ' . (@pool - $count) . ' more' if @pool > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'public_ip') {
		my $cached = _guide_network_public_ip_cache($anchor);
		return { ok => 1, speech => 'No stored public-IP lookup is on this machine yet; the panel\'s Look up button stores one, and I do not look it up live here.' }
			unless $cached;
		my $speech = 'The last stored public-IP lookup gave ' . $cached->{'ip'};
		$speech .= ' (' . $cached->{'family'} . ')' if length($cached->{'family'} // '');
		$speech .= defined $cached->{'at'} ? ' at ' . _guide_network_when($cached->{'at'}) : '';
		$speech .= $cached->{'fresh'} ? '.' : ', and that stored lookup is no longer fresh.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'derp') {
		my $derp = _guide_network_derp();
		my $state = $derp->{'relay'} eq 'on' ? 'on' : $derp->{'relay'} eq 'off' ? 'off' : 'not set';
		my $speech = 'The public relay (Tailnet relay) is ' . $state . ', for regions ' . $derp->{'regions'};
		$speech .= '; the stored region catalog offers ' . $derp->{'offered'} if defined $derp->{'offered'};
		$speech .= '.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'bluetooth_devices') {
		my $rows = eval { &subs::ble_device_listing() } || [];
		$rows = [] unless ref $rows eq 'ARRAY';
		my @names;
		foreach my $row (@{$rows}) {
			next unless ref $row eq 'HASH';
			my $name = _guide_network_clean($row->{'name'} // '');
			$name = _guide_network_clean($row->{'id'} // '') unless length $name;
			next unless length $name;
			my $line = $name;
			my $host = _guide_network_clean($row->{'hostname'} // '');
			$line .= ' (' . $host . ')' if length $host && lc $host ne lc $name;
			push @names, $line;
		}
		return { ok => 1, speech => 'No JawnOS Bluetooth devices are lately seen on this machine.' } unless @names;
		my @shown = @names[0 .. (@names < $count ? $#names : $count - 1)];
		my $speech = 'JawnOS Bluetooth devices lately seen (' . scalar(@names) . '): ' . join('; ', @shown);
		$speech .= '; and ' . (@names - $count) . ' more' if @names > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'manage') {
		my @parts;
		push @parts, 'JawnOS manages networking ' . ($config->{'manage'} ? 'on' : 'off');
		push @parts, 'automatic switching ' . ($config->{'auto'} ? 'on' : 'off');
		push @parts, 'daemon takeover ' . ($config->{'takeover'} ? 'enabled' : 'disabled');
		my $manager = _guide_network_manager_cache($anchor);
		if ($manager) {
			my $stack = _guide_network_clean($manager->{'stack'} // $manager->{'name'} // '');
			push @parts, length $stack ? ('the cached manager reading names ' . $stack) : 'a cached manager reading is fresh';
			my $competitors = ref $manager->{'competitors'} eq 'ARRAY' ? $manager->{'competitors'} : [];
			my @units;
			foreach my $c (@{$competitors}) {
				my $unit = ref $c eq 'HASH' ? _guide_network_clean($c->{'unit'} // '') : _guide_network_clean($c // '');
				push @units, $unit if length $unit;
			}
			push @parts, 'also running: ' . join(', ', @units) if @units;
		}
		else {
			push @parts, 'no fresh cached manager reading';
		}
		my $takeover = _guide_network_takeover();
		my @units = map { _guide_network_clean($_->{'unit'} // '') } grep { ref $_ eq 'HASH' } @{$takeover};
		@units = grep { length } @units;
		push @parts, @units ? ('takeover ledger: ' . join(', ', @units)) : 'no takeover ledger entries';
		return { ok => 1, speech => 'Networking management: ' . join('; ', @parts) . '.' };
	}

	# status: the stored record summed - management, last applied, saved
	# counts, default and relay. Live readings stay the panel's.
	my @parts;
	push @parts, 'JawnOS manages networking ' . ($config->{'manage'} ? 'on' : 'off');
	my $applied_text = _guide_network_applied_text($applied);
	if (length $applied_text) {
		push @parts, 'last applied ' . $applied_text . ($applied->{'ok'} ? '' : ' (last apply failed)');
	}
	else {
		push @parts, 'no applied connection recorded';
	}
	push @parts, scalar(@{$profiles}) . ' saved profile' . (@{$profiles} == 1 ? '' : 's')
		. ' (' . scalar(@wifi) . ' Wi-Fi, ' . scalar(@wired) . ' wired)';
	my $default = ref $config->{'default'} eq 'HASH' ? $config->{'default'} : {};
	my $dmethod = lc _guide_network_clean($default->{'method'} // 'dhcp');
	push @parts, 'default ' . (length $dmethod ? $dmethod : 'dhcp');
	my $derp = _guide_network_derp();
	push @parts, 'public relay ' . ($derp->{'relay'} eq 'on' ? 'on' : $derp->{'relay'} eq 'off' ? 'off' : 'not set');
	push @parts, 'stored record only, not a live reading';
	return { ok => 1, speech => 'Network: ' . join('; ', @parts) . '.' };
}

1;
