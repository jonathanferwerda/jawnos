#!/usr/bin/perl
package gb;
use strict;
use warnings;
no warnings 'once';

# System and app actions voice was missing. Same shape as the entries in
# perl/gb/03_engines_and_tools.pl: an app whose help topic names it, a "do" the
# model may pick, a real route that answers JSON, the exact parameters that
# route reads, and a speech sub that reads only that JSON. A write carries a
# confirm, because the bridge proposes it before anything runs.
#
# Every route here returns JSON today. An app whose route is HTML, or whose
# help topic is not app-scoped, is deliberately absent.

push @gb::app_actions_fallback, (

	# ---- Power -----------------------------------------------------------
	{
		app => 'power', do => 'status', kind => 'read',
		method => 'get', route => '/manager/power_status',
		params => {},
		desc => 'read the battery, the power plan in use and the charge ceiling',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $b = (ref $d->{'battery'} eq 'HASH') ? $d->{'battery'} : {};
			unless ($b->{'present'}) {
				return 'This machine has no battery and is running on mains power.';
			}
			my $say = defined $b->{'percentage'}
				? 'The battery is at ' . int($b->{'percentage'}) . ' percent'
				: 'The battery is present';
			my $state = $b->{'status'} // '';
			$say .= ', ' . $state if length $state;
			my $charge = (ref $d->{'charge'} eq 'HASH') ? $d->{'charge'} : {};
			my $ceiling = $charge->{'saved'} // 0;
			$say .= '; the charge ceiling is ' . int($ceiling) . ' percent'
				if $charge->{'supported'} && $ceiling;
			return ucfirst($say) . '.';
		},
	},
	{
		app => 'power', do => 'plan', kind => 'write',
		method => 'post', route => '/manager/power/plan',
		params => {
			source => 'ac or battery (the source the plan is for)',
			plan => 'auto, saver, balanced or performance',
			limit => 'the CPU speed limit, 25 to 100 percent',
		},
		required => { plan => 'the power plan to save' },
		confirm => 'I can save that power plan. Confirm it and I will.',
		desc => 'save the power plan and CPU limit for one power source',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $source = ($p->{'source'} // '') ne '' ? $p->{'source'} : 'this source';
			my $plan = ($p->{'plan'} // '') ne '' ? $p->{'plan'} : 'the selected';
			return 'I saved the ' . $plan . ' plan for ' . $source . '.';
		},
	},
	{
		app => 'power', do => 'charge', kind => 'write',
		method => 'post', route => '/manager/power/charge',
		params => { end => 'the charge ceiling, 50 to 100 percent' },
		required => { end => 'the charge ceiling percentage' },
		confirm => 'I can set that charge ceiling. Confirm it and I will.',
		desc => 'set the battery charge ceiling',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $end = $d->{'end'} // $p->{'end'} // '';
			return length $end
				? 'The charge ceiling is set to ' . int($end) . ' percent.'
				: 'I set the charge ceiling.';
		},
	},
	{
		app => 'power', do => 'sleep', kind => 'write',
		method => 'post', route => '/manager/power/sleep',
		params => {
			plan => 'the power profile the block belongs to, optional',
			screen_timeout => 'minutes before the screen turns off',
			sleep_timeout => 'minutes before the machine sleeps',
			lid_action => 'what closing the lid does',
			sleep_type => 'suspend, hibernate or hybrid',
		},
		confirm => 'I can save those sleep and display settings. Confirm it and I will.',
		desc => 'save the screen, sleep and lid settings',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			my $profile = ($p->{'plan'} // '') ne '' ? ' for the ' . $p->{'plan'} . ' profile' : '';
			return 'I saved the sleep and display settings' . $profile . '.';
		},
	},

	{
		app => 'power', do => 'brightness', kind => 'read',
		method => 'get', route => '/manager/power_status',
		params => {},
		desc => 'read the screen brightness',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $b = (ref $d->{'brightness'} eq 'HASH') ? $d->{'brightness'} : {};
			return 'This machine has no screen brightness control.' unless $b->{'supported'};
			my $pct = defined $b->{'percent'} ? int($b->{'percent'} + 0.5) : 0;
			return 'The screen brightness is ' . $pct . ' percent.';
		},
	},
	{
		app => 'power', do => 'brightness_set', kind => 'write',
		method => 'post', route => '/manager/power/brightness',
		params => { percent => 'the screen brightness percentage, 0 to 100' },
		required => { percent => 'the brightness percentage' },
		confirm => 'I can set the screen brightness. Confirm it and I will.',
		desc => 'set the screen brightness',
		verify => { do => 'brightness', field => 'percent', equals => '$percent', miss => 'the screen brightness did not change' },
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			return 'This machine has no screen brightness control.'
				if defined $d->{'supported'} && !$d->{'supported'};
			my $b = (ref $d->{'brightness'} eq 'HASH') ? $d->{'brightness'} : {};
			my $pct = defined $b->{'percent'} ? int($b->{'percent'} + 0.5)
				: defined $d->{'percent'} ? int($d->{'percent'} + 0.5)
				: defined $p->{'percent'} ? int($p->{'percent'} + 0.5) : undef;
			return defined $pct
				? 'The screen brightness is ' . $pct . ' percent.'
				: 'I set the screen brightness.';
		},
	},

	# ---- Notifications ---------------------------------------------------
	{
		app => 'notifications', do => 'list', kind => 'read',
		method => 'get', route => '/manager/notifications/status',
		params => {},
		desc => 'read the newest notices and how many are unread',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $rows = (ref $d->{'notifications'} eq 'ARRAY') ? $d->{'notifications'} : [];
			my $total = defined $d->{'total'} ? 0 + $d->{'total'} : scalar @{$rows};
			return 'There are no notices.' unless $total;
			my $seen = 0 + ($d->{'seen'} // 0);
			my $new = scalar grep { (($_->{'timestamp'} // 0) + 0) > $seen } @{$rows};
			return $total . ' notice' . ($total == 1 ? '' : 's')
				. ($new ? ', ' . $new . ' new.' : '.');
		},
	},
	{
		app => 'notifications', do => 'clear', kind => 'write',
		method => 'post', route => '/manager/notifications/remove',
		params => {
			scope => 'all to clear every notice, or one to remove a single notice',
			uuid => 'the notice to remove when scope is not all',
			timestamp => 'the notice timestamp, for a single notice',
			title => 'the notice title, for a single notice',
			app => 'the app the notice came from',
			server_time => 'the notice server time',
			tag => 'the phone notification tag',
		},
		required => { scope => 'whether to clear all or one notice' },
		confirm => 'I can clear those notices. Confirm it and I will.',
		desc => 'clear every notice, or remove one',
		speech => sub {
			my $d = $_[0];
			if (ref $d eq 'ARRAY') {
				my $n = scalar @{$d};
				return 'There was nothing to remove.' unless $n;
				return 'Removed ' . $n . ' notice' . ($n == 1 ? '' : 's') . '.';
			}
			return 'I removed the notice.';
		},
	},
	{
		app => 'notifications', do => 'seen', kind => 'write',
		method => 'post', route => '/manager/notifications/seen',
		params => { seen => 'the moment the notices were read, in milliseconds' },
		confirm => 'I can mark the notices as seen. Confirm it and I will.',
		desc => 'mark the house notices as read',
		speech => sub {
			return 'I marked the notices as seen.';
		},
	},

	# ---- Packages --------------------------------------------------------
	{
		app => 'packages', do => 'outdated', kind => 'read',
		method => 'get', route => '/manager/packages/outdated',
		params => { backend => 'the package manager to ask, optional' },
		desc => 'list the packages that are out of date',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $n = defined $d->{'count'} ? 0 + $d->{'count'}
				: scalar @{ (ref $d->{'packages'} eq 'ARRAY') ? $d->{'packages'} : [] };
			return 'Every package is up to date.' unless $n;
			return $n . ' package' . ($n == 1 ? ' is' : 's are') . ' out of date.';
		},
	},
	{
		app => 'packages', do => 'upgrade', kind => 'write',
		method => 'post', route => '/manager/packages/upgrade',
		params => { backend => 'the package manager to use, optional' },
		confirm => 'I can upgrade the outdated packages. Confirm it and I will.',
		desc => 'upgrade the outdated packages',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'Nothing needed upgrading.' if exists $d->{'changed'} && !$d->{'changed'};
			return 'The upgrade finished.';
		},
	},
	{
		app => 'packages', do => 'install', kind => 'write',
		method => 'post', route => '/manager/packages/install',
		params => {
			name => 'the package to install',
			backend => 'the package manager to use, optional',
		},
		required => { name => 'the package to install' },
		confirm => 'I can install that package. Confirm it and I will.',
		desc => 'install one package by name',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			my $name = ($p->{'name'} // '') ne '' ? $p->{'name'} : 'the package';
			return 'The install of ' . $name . ' finished.';
		},
	},

	# ---- Network ---------------------------------------------------------
	{
		app => 'network', do => 'status', kind => 'read',
		method => 'get', route => '/manager/network/status',
		params => {},
		desc => 'read the interfaces, Wi-Fi and VPN state',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $wifi = (ref $d->{'wifi'} eq 'HASH') ? $d->{'wifi'} : {};
			my $list = (ref $wifi->{'interfaces'} eq 'ARRAY') ? $wifi->{'interfaces'} : [];
			my ($ssid) = map { $_->{'ssid'} }
				grep { ref $_ eq 'HASH'
					&& lc($_->{'state'} // '') eq 'connected'
					&& ($_->{'ssid'} // '') ne '' } @{$list};
			return 'Wi-Fi is connected to ' . $ssid . '.' if defined $ssid && length $ssid;
			return 'The Wi-Fi radio is off.' if exists $wifi->{'radio_powered'} && !$wifi->{'radio_powered'};
			return 'The network is up.';
		},
	},
	{
		app => 'network', do => 'wifi_scan', kind => 'write',
		method => 'post', route => '/manager/network/wifi_scan',
		params => { interface => 'the Wi-Fi interface to scan, optional' },
		confirm => 'I can scan for Wi-Fi networks. Confirm it and I will.',
		desc => 'scan for nearby Wi-Fi networks',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $nets = (ref $d->{'networks'} eq 'ARRAY') ? $d->{'networks'} : [];
			my $n = scalar @{$nets};
			return 'No Wi-Fi networks were found.' unless $n;
			return 'I found ' . $n . ' Wi-Fi network' . ($n == 1 ? '' : 's') . '.';
		},
	},
	{
		app => 'network', do => 'wifi_connect', kind => 'write',
		method => 'post', route => '/manager/network/wifi_connect',
		params => {
			interface => 'the Wi-Fi interface to use',
			ssid => 'the network name',
			passphrase => 'the Wi-Fi password',
			method => 'dhcp or static, optional',
			address => 'the static IPv4 address, when static',
			prefix => 'the IPv4 prefix length, when static',
			gateway => 'the IPv4 gateway, optional',
			dns => 'the DNS servers, optional',
			secure => '1 for a secured network, 0 for an open one',
		},
		required => { interface => 'the Wi-Fi interface', ssid => 'the network name' },
		confirm => 'I can join that Wi-Fi network. Confirm it and I will.',
		desc => 'join a Wi-Fi network',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			my $ssid = ($p->{'ssid'} // '') ne '' ? $p->{'ssid'} : 'the network';
			return 'I tried to join ' . $ssid . '.';
		},
	},
	{
		app => 'network', do => 'radio', kind => 'write',
		method => 'post', route => '/manager/network/radio',
		params => { state => 'on or off' },
		required => { state => 'on or off' },
		confirm => 'I can turn the Wi-Fi radio. Confirm it and I will.',
		desc => 'turn the Wi-Fi radio on or off',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			my $state = ($p->{'state'} // '') ne '' ? $p->{'state'} : 'changed';
			return 'The Wi-Fi radio is now ' . $state . '.';
		},
	},
	# Bluetooth is a radio of its own: the Wi-Fi radio action above cannot touch
	# it, so the power request goes to the Bluetooth route. The action and state
	# are fixed by the spoken sentence, but the bridge forwards only declared
	# parameters, so both are named here and required.
	{
		app => 'network', do => 'bluetooth_off', kind => 'write',
		method => 'post', route => '/manager/network/bluetooth/action',
		params => {
			action => 'power, the Bluetooth action that switches the adapter',
			state => 'off',
		},
		required => { action => 'the Bluetooth power action', state => 'off' },
		confirm => 'I can turn Bluetooth off. Confirm it and I will.',
		desc => 'turn the Bluetooth radio off',
		speech => sub {
			my ($d) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			my $err = $d->{'error'} // '';
			return 'I could not turn Bluetooth off: ' . $err . '.' if length $err;
			return 'Bluetooth is off.' if $d->{'ok'} && defined $d->{'powered'} && !$d->{'powered'};
			return 'I sent the Bluetooth power request.';
		},
	},
	# A saved profile is keyed by kind and network, so the person can name the
	# office network without saying (or the house storing) its passphrase. The
	# controller resolves the name; the model never invents a key.
	{
		app => 'network', do => 'join_saved_wifi', kind => 'write',
		method => 'post', route => '/manager/network/apply',
		params => {
			name => 'the saved network profile to join, such as office wifi',
			kind => 'wifi or ethernet, when the profile name is not given',
			key => 'the saved profile key, when the profile name is not given',
		},
		required => { name => 'the saved network name' },
		confirm => 'I can join that saved network. Confirm it and I will.',
		desc => 'join a saved Wi-Fi or wired network by its name',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $err = $d->{'error'} // '';
			return 'I could not join that network: ' . $err . '.' if length $err;
			my $ssid = ($d->{'ssid'} // '') ne '' ? $d->{'ssid'}
				: (($d->{'key'} // '') =~ /^wifi:(.*)$/s ? $1 : '');
			my $name = $ssid ne '' ? $ssid
				: (($p->{'name'} // '') ne '' ? $p->{'name'} : 'the saved network');
			return 'I joined ' . $name . '.'
				if $d->{'ok'} || ($d->{'key'} // '') ne '' || ($d->{'ssid'} // '') ne '';
			return 'I sent the network request.';
		},
	},
	{
		app => 'network', do => 'vpn', kind => 'write',
		method => 'post', route => '/manager/network/vpn',
		params => {
			action => 'tailscale_up, tailscale_down, vpn_start or vpn_stop',
			kind => 'wg or openvpn, for a start or stop',
			name => 'the VPN configuration name, for a start or stop',
		},
		required => { action => 'the VPN action' },
		confirm => 'I can send that VPN action. Confirm it and I will.',
		desc => 'start or stop a VPN or Tailscale',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			my $action = ($p->{'action'} // '') ne '' ? $p->{'action'} : 'the VPN action';
			return 'I sent ' . $action . ' to the network helper.';
		},
	},

	# ---- Security --------------------------------------------------------
	{
		app => 'security', do => 'lock', kind => 'write',
		method => 'post', route => '/manager/lock_session',
		params => {
			scope => 'all to lock the whole house, or one to lock this screen',
			device_uuid => 'the screen to lock, optional',
		},
		required => { scope => 'whether to lock the whole house or this screen' },
		confirm => 'I can lock the screen. Confirm it and I will.',
		desc => 'lock this screen or the whole house',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'The house is locked.' if ($d->{'target'} // '') eq '';
			return 'This screen is locked.';
		},
	},
	# Approving a waiting device and revoking a paired one both need the security
	# action open, so the confirmation carries the fingerprint warning. The
	# controller resolves the device's own name to a row; a voice turn never has
	# to invent a uuid.
	{
		app => 'security', do => 'approve_device', kind => 'write',
		method => 'post', route => '/manager/security/device_request_decide',
		params => {
			name => 'the pending device to approve, when more than one is waiting',
			uuid => 'the pending request\'s uuid, when it is known',
			decision => 'approve',
		},
		required => { decision => 'approve' },
		confirm => 'I can approve that device. Confirm it and I will; it may ask for your fingerprint.',
		desc => 'approve a device waiting to join the house',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $err = $d->{'error'} // '';
			return 'I could not approve that device: ' . $err . '.' if length $err;
			my $name = ($d->{'name'} // '') ne '' ? $d->{'name'}
				: (($p->{'name'} // '') ne '' ? $p->{'name'} : 'the device');
			return 'I approved ' . $name . '.' if $d->{'ok'};
			return 'I could not approve that device.';
		},
	},
	{
		app => 'security', do => 'revoke_device', kind => 'write',
		method => 'post', route => '/manager/security/device_revoke',
		params => {
			person => 'the person whose device to revoke, such as Casey',
			device => 'the device name, such as old phone',
			uuid => 'the paired device\'s uuid, when it is known',
		},
		required => {},
		confirm => 'I can revoke that device. Confirm it and I will; it may ask for your fingerprint.',
		desc => 'revoke a paired device and its house-key share',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $err = $d->{'error'} // '';
			return 'I could not revoke that device: ' . $err . '.' if length $err;
			my $name = ($d->{'name'} // '') ne '' ? $d->{'name'}
				: (($p->{'device'} // '') ne '' ? $p->{'device'} : 'that device');
			return 'I revoked ' . $name . '.' if $d->{'ok'} || ($d->{'uuid'} // '') ne '';
			return 'I could not revoke that device.';
		},
	},

	# ---- Handbook --------------------------------------------------------
	{
		app => 'handbook', do => 'journal', kind => 'write',
		method => 'post', route => '/manager/handbook/journal',
		params => {
			text => 'the journal entry',
			day => 'the day it belongs to, optional',
			learn => '1 to also let the Guide learn how the entry says they feel and durable things it states, optional; defaults to the Handbook tick',
		},
		required => { text => 'the journal entry' },
		confirm => 'I can write that journal entry. Confirm it and I will.',
		desc => 'write a journal entry for the day',
		speech => sub {
			return 'I saved the journal entry.';
		},
	},
	{
		app => 'handbook', do => 'plant', kind => 'write',
		method => 'post', route => '/manager/handbook/plant',
		params => {
			text => 'an entry to read along with the journal, optional',
			day => 'the day to read, optional',
		},
		confirm => 'I can read the journal and plant what points forward. Confirm it and I will.',
		desc => 'read the journal and plant the ideas, plans and dreams',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $n = scalar @{ (ref $d->{'planted'} eq 'ARRAY') ? $d->{'planted'} : [] };
			return 'Nothing new was planted.' unless $n;
			return 'I planted ' . $n . ' entr' . ($n == 1 ? 'y' : 'ies') . '.';
		},
	},

	# ---- Scan ------------------------------------------------------------
	{
		app => 'scan', do => 'capture', kind => 'write',
		method => 'post', route => '/manager/scan/capture',
		params => { feed => 'adf for the feeder, or flatbed' },
		required => { feed => 'the feeder or the flatbed' },
		confirm => 'I can take a page from the scanner. Confirm it and I will.',
		desc => 'capture a page from the feeder or the flatbed',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			my $feed = lc($p->{'feed'} // '');
			my $where = $feed eq 'flatbed' ? 'the flatbed' : 'the feeder';
			return 'I started a scan from ' . $where . '.';
		},
	},

	# ---- Studio ----------------------------------------------------------
	{
		app => 'studio', do => 'transport', kind => 'write',
		method => 'post', route => '/manager/studio/transport',
		params => {
			action => 'status, start, stop, seek or update',
			position => 'seconds on the song timeline, for a seek',
			bpm => 'the tempo in beats per minute, optional',
			beats_per_bar => 'the time signature numerator, optional',
			gain => 'the transport gain, 0 to 1, optional',
		},
		required => { action => 'the transport action' },
		confirm => 'I can change the Studio transport. Confirm it and I will.',
		desc => 'read or change the Studio transport',
		speech => sub {
			my ($d, $p) = @_;
			$p = (ref $p eq 'HASH') ? $p : {};
			my $action = ($p->{'action'} // '') ne '' ? $p->{'action'} : 'the transport action';
			return 'I sent ' . $action . ' to the Studio transport.';
		},
	},

	{
		app => 'studio', do => 'ai_state', kind => 'read',
		method => 'get', route => '/manager/studio/ai/state',
		params => {},
		desc => 'read the Studio AI control state and available controls',
		speech => sub {
			my ($d) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			return 'I could not read the Studio state.' unless $d->{'ok'};
			my $name = (ref $d->{'last_song'} eq 'HASH') ? ($d->{'last_song'}{'name'} // '') : '';
			return length $name ? 'Studio is open on ' . $name . '.' : 'Studio is ready.';
		},
	},
	{
		app => 'studio', do => 'ai_command', kind => 'write',
		method => 'post', route => '/manager/studio/ai/command',
		params => { commands => 'a JSON array of studio command ops' },
		required => { commands => 'the command batch as a JSON array' },
		confirm => 'I can apply that Studio control batch. Confirm it and I will.',
		desc => 'apply a validated batch of Studio control commands with read-back and undo',
		speech => sub {
			my ($d) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			my $results = (ref $d->{'results'} eq 'ARRAY') ? $d->{'results'} : [];
			my $fail = grep { ref $_ eq 'HASH' && !$_->{'ok'} } @$results;
			return 'The Studio command batch did not run.' unless @$results;
			return 'Some Studio commands could not be applied.' if $fail;
			return 'I applied the Studio commands.';
		},
	},

	# ---- Notes -----------------------------------------------------------
	{
		app => 'notes', do => 'save', kind => 'write',
		method => 'post', route => '/manager/note_save',
		params => {
			text => 'the note text',
			uuid => 'an existing note to update, optional',
			category => 'the note category, optional',
			status => 'open or done, optional',
		},
		required => { text => 'the note text' },
		confirm => 'I can save that note. Confirm it and I will.',
		desc => 'save a note',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return $d->{'created'} ? 'I added the note.' : 'I saved the note.';
		},
	},

	# ---- Search ----------------------------------------------------------
	{
		app => 'search', do => 'web', kind => 'read',
		method => 'get', route => '/manager/search/web',
		params => { q => 'what to search the web for' },
		required => { q => 'what to search the web for' },
		desc => 'search the web through the enabled engines',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $q = $p->{'q'} // '';
			my $engines = (ref $d->{'engines'} eq 'ARRAY') ? $d->{'engines'} : [];
			my $hits = 0;
			my $first = '';
			foreach my $e ( @{$engines} ) {
				next unless ref $e eq 'HASH' && ref $e->{'results'} eq 'ARRAY';
				$hits += scalar @{ $e->{'results'} };
				$first = $e->{'results'}->[0]->{'title'}
					if !length($first) && ref $e->{'results'}->[0] eq 'HASH';
			}
			unless ($hits) {
				return length $q ? 'I found no web results for "' . $q . '".' : 'I found no web results.';
			}
			my $say = 'I found ' . $hits . ' web result' . ($hits == 1 ? '' : 's');
			$say .= ' for "' . $q . '"' if length $q;
			$say .= ', starting with ' . $first if length $first;
			return $say . '.';
		},
	},

	# ---- IDE -------------------------------------------------------------
	{
		app => 'ide', do => 'save', kind => 'write',
		method => 'post', route => '/manager/ide/save',
		params => {
			file => 'the file path to save',
			content => 'the whole file content',
			timestamp => 'the editor timestamp, optional',
		},
		required => { file => 'the file to save', content => 'the file content' },
		confirm => 'I can save that file in the IDE. Confirm it and I will.',
		desc => 'save a file from the IDE',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'The IDE saved the file.' if ($d->{'status'} // '') eq 'success';
			return 'The IDE did not save the file.';
		},
	},

	# ---- Embedded --------------------------------------------------------
	{
		app => 'embedded', do => 'battery', kind => 'read',
		method => 'get', route => '/manager/embedded/device_query',
		params => {
			name => 'the device name, optional',
			edt => 'watch, teletype or microcontroller, optional',
			chip_id => 'the device chip, optional',
		},
		desc => 'read the battery of a watch, deck or board',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $q = (ref $d->{'query'} eq 'HASH') ? $d->{'query'} : {};
			my $name = ($q->{'name'} // '') ne '' ? $q->{'name'}
				: (($q->{'purpose'} // '') ne '' ? $q->{'purpose'} : 'That device');
			unless (defined $q->{'battery'}) {
				return ucfirst($name) . ' has no battery reading.';
			}
			my $say = $name . ' is at ' . int($q->{'battery'}) . ' percent';
			my $status = lc($q->{'battery_status'} // '');
			$say .= ', ' . $status if length $status;
			return ucfirst($say) . '.';
		},
	},
	{
		app => 'embedded', do => 'ota', kind => 'write',
		# The manager runs the upload; the board is the parameter, not the
		# executor. `applies` names the machine that runs the action.
		applies => [qw(computer server mobile)],
		method => 'post', route => '/manager/embedded/ota_uploader',
		params => {
			edt => 'the device type',
			chip_id => 'the device chip',
			force => '1 to send an image the house would otherwise refuse',
		},
		required => { edt => 'the device type', chip_id => 'the device chip' },
		confirm => 'I can send the stored firmware to that board. Confirm it and I will.',
		desc => 'send the stored firmware image to a board',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			if ($d->{'success'}) {
				my $v = $d->{'version'};
				return 'I sent the firmware to the board'
					. (defined $v && length $v ? ', version ' . $v : '') . '.';
			}
			my $why = ($d->{'result'} // '') ne '' ? $d->{'result'} : 'the board did not answer';
			return 'I could not send the firmware: ' . $why . '.';
		},
	},
	{
		app => 'embedded', do => 'now_me', kind => 'write',
		method => 'post', route => '/manager/embedded/now_me',
		params => {
			edt => 'the device type',
			chip_id => 'the device chip',
			name => 'the device name, optional',
			ip => 'the device address, optional',
			timestamp => 'the request time, optional',
		},
		required => { edt => 'the device type', chip_id => 'the device chip' },
		confirm => 'I can pair that device with this machine. Confirm it and I will.',
		desc => 'send a device its settings and pair it here',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $r = $d->{'result'} // '';
			return 'That device is paired to another machine.' if $r eq 'hosted elsewhere';
			return 'I could not find that device.' if $r eq 'device not listed';
			return 'I sent the pairing over Bluetooth.' if $r eq 'pushed over bluetooth';
			return 'I sent the device its settings.' if $d->{'ok'};
			return 'I could not pair that device.';
		},
	},
	{
		app => 'embedded', do => 'rooms', kind => 'write',
		method => 'post', route => '/manager/embedded/room_count',
		params => {
			edt => 'the device type',
			chip_id => 'the device chip',
			room_count => 'how many rooms to show, from 0 to 100',
		},
		required => { edt => 'the device type', chip_id => 'the device chip', room_count => 'the room count' },
		confirm => 'I can set how many rooms that device shows. Confirm it and I will.',
		desc => 'set how many rooms a watch or deck shows',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $name = ($d->{'name'} // '') ne '' ? $d->{'name'} : 'That device';
			return 'I could not set the rooms on ' . $name . '.' unless $d->{'ok'};
			my $n = defined $d->{'room_count'} ? $d->{'room_count'} : 0;
			my $word = (ref $gb::numerics eq 'HASH' && defined $gb::numerics->{$n})
				? $gb::numerics->{$n} : $n;
			return ucfirst($name) . ' now shows ' . $word . ($n == 1 ? ' room.' : ' rooms.');
		},
	},
	{
		app => 'embedded', do => 'hid', kind => 'write',
		method => 'post', route => '/manager/embedded/hid',
		params => {
			edt => 'the device type, microcontroller by default',
			chip_id => 'the Pico chip id',
			op => 'arm, disarm, off, release_all, state, type, text, key, combo, move, wheel or click',
			text => 'the text to type (96 characters max), for op type',
			key => 'the key name, for op key or combo',
			mods => 'modifier keys such as ctrl, shift or alt, for op key or combo',
			button => 'left, right or middle, for op click',
			dx => 'horizontal mouse move -127..127, for op move',
			dy => 'vertical mouse move or wheel delta -127..127',
			wheel => 'wheel delta -127..127, for op wheel',
			down => '1 to hold the key, 0 to release it, optional for op key',
		},
		required => { chip_id => 'the Pico chip id', op => 'the action to run' },
		confirm => 'I can send that keyboard or mouse action to the board. Confirm it and I will.',
		desc => 'drive the Pico board\'s USB keyboard and mouse (arm, type, keys, mouse move, click, wheel, release)',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'I sent the keyboard action to the board.' if $d->{'ok'};
			my $why = ($d->{'error'} // '') ne '' ? $d->{'error'} : 'the board did not answer';
			return 'I could not send the keyboard action: ' . $why . '.';
		},
	},

	# ---- Sound -----------------------------------------------------------
	{
		app => 'sound', do => 'volume', kind => 'read',
		method => 'get', route => '/manager/volume',
		params => {},
		desc => 'read the house volume',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'This machine has no mixer to read the volume from.' unless $d->{'ok'};
			return 'The volume is at ' . int($d->{'volume'}) . ' percent.'
				if defined $d->{'volume'};
			return 'I could not read the volume.';
		},
	},
	{
		app => 'sound', do => 'set_volume', kind => 'write',
		applies => [qw(computer server mobile)],
		method => 'post', route => '/manager/volume/set',
		params => {
			volume => 'the level to set, 5 to 100 percent',
			delta => 'how far to turn it, for example 10 or -10',
			target => 'all for the whole house, or self for this machine',
		},
		confirm => 'I can set the house volume. Confirm it and I will.',
		desc => 'set the house volume or turn it up or down',
		# A delta has no fixed expected level, so only an absolute volume is
		# proved; needs makes a delta-only write skip the read-back.
		verify => { do => 'volume', field => 'volume', equals => '$volume',
			needs => 'volume', miss => 'the volume did not change' },
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $where = (($p->{'target'} // '') eq 'self') ? 'this machine' : 'the house';
			return ucfirst($where) . ' volume is now ' . int($d->{'volume'}) . ' percent.'
				if defined $d->{'volume'};
			return 'I could not change the volume on ' . $where . '.';
		},
	},

	# ---- Marker ----------------------------------------------------------
	{
		app => 'marker', do => 'sessions', kind => 'read',
		method => 'get', route => '/manager/marker/session/list',
		params => {
			app => 'the app whose saved drawings to list; empty lists them all, optional',
		},
		desc => 'read the saved drawing sessions',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $sessions = (ref $d->{'sessions'} eq 'ARRAY') ? $d->{'sessions'} : [];
			my $n = scalar @{$sessions};
			return 'There are no saved drawings.' unless $n;
			my @named;
			foreach my $s ( @{$sessions} ) {
				next unless ref $s eq 'HASH';
				my $name = $s->{'name'} // '';
				$name = 'an untitled drawing' unless length $name;
				push @named, $name;
				last if @named >= 3;
			}
			my $said = 'There ' . ($n == 1 ? 'is 1 saved drawing' : "are $n saved drawings");
			$said .= ': ' . join(', ', @named) if @named;
			return $said . '.';
		},
	},

	# ---- Remote ----------------------------------------------------------
	{
		app => 'remote', do => 'start', kind => 'write',
		method => 'post', route => '/manager/remote/start',
		params => {},
		confirm => 'I can start a remote session. Confirm it and I will.',
		desc => 'start a remote screen session and read back its invite code',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $err = $d->{'error'} // '';
			return ucfirst($err) . '.' if length $err && !$d->{'ok'};
			return 'The remote session could not start.' unless $d->{'ok'};
			my $said = 'The remote room is open';
			$said .= '; the invite code is ' . $d->{'invite_code'}
				if defined $d->{'invite_code'} && length $d->{'invite_code'};
			return $said . '.';
		},
	},

	# ---- Relational ------------------------------------------------------
	{
		app => 'relational', do => 'tree', kind => 'read',
		method => 'get', route => '/manager/relational/tree',
		params => {
			uuid => 'the construct\'s uuid, from the page (required)',
		},
		required => { uuid => 'the construct to read' },
		desc => 'read a construct and the things it is linked to',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $settings = (ref $d->{'settings'} eq 'HASH') ? $d->{'settings'} : {};
			my $name = $settings->{'formatted_name'} // $settings->{'app'} // '';
			$name = 'That construct' unless length $name;
			my $rels = (ref $d->{'relationships'} eq 'HASH') ? $d->{'relationships'} : {};
			my @named;
			my $n = 0;
			foreach my $kind ( sort keys %{$rels} ) {
				next unless ref $rels->{$kind} eq 'ARRAY';
				foreach my $r ( @{ $rels->{$kind} } ) {
					next unless ref $r eq 'HASH';
					$n++;
					my $linked = $r->{'formatted_name'} // $r->{'app'} // '';
					push @named, $linked if length $linked && @named < 3;
				}
			}
			return $name . ' has no saved links.' unless $n;
			my $said = $name . ' is linked to ' . $n . ' other' . ($n == 1 ? '' : 's');
			$said .= ': ' . join(', ', @named) if @named;
			return $said . '.';
		},
	},

	# ---- Folders ---------------------------------------------------------
	{
		app => 'folders', do => 'job', kind => 'read',
		method => 'get', route => '/manager/folders/job',
		params => {
			id => 'the copy or archive job\'s id, from the Folders page (required)',
		},
		required => { id => 'the job to read' },
		desc => 'read a copy, archive or cloud job\'s state and progress',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $err = $d->{'error'} // '';
			return ucfirst($err) . '.' if length $err;
			my $state = $d->{'state'} // '';
			my $said = length $state ? 'The job is ' . $state : 'The job has no state';
			my $progress = $d->{'progress'} // '';
			$said .= '; ' . $progress if !ref $progress && length $progress;
			$said .= ' and can be resumed' if $d->{'resumable'};
			return ucfirst($said) . '.';
		},
	},

	# ---- Games -----------------------------------------------------------
	{
		app => 'games', do => 'library', kind => 'read',
		method => 'get', route => '/manager/games/library',
		params => {},
		desc => 'read the games on the shelf',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $games = (ref $d->{'games'} eq 'ARRAY') ? $d->{'games'} : [];
			my $n = scalar @{$games};
			return 'The games shelf is empty.' unless $n;
			my @named;
			foreach my $g ( @{$games} ) {
				next unless ref $g eq 'HASH';
				my $title = $g->{'title'} // '';
				push @named, $title if length $title;
				last if @named >= 3;
			}
			my $said = 'There ' . ($n == 1 ? 'is 1 game' : "are $n games");
			$said .= ' on the shelf: ' . join(', ', @named) if @named;
			return $said . '.';
		},
	},
	{
		app => 'games', do => 'launch', kind => 'write',
		method => 'post', route => '/manager/games/launch',
		params => {
			id => 'the game\'s id from the shelf (required)',
		},
		required => { id => 'the game to start' },
		confirm => 'I can start that game. Confirm it and I will.',
		desc => 'start a game from the shelf',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $title = $d->{'title'} // '';
			return 'Started ' . $title . '.' if $d->{'ok'} && length $title;
			my $err = $d->{'error'} // '';
			return ucfirst($err) if length $err;
			return 'The game could not start.';
		},
	},

	# ---- Process Monitor -------------------------------------------------
	{
		app => 'process_monitor', do => 'read', kind => 'read',
		method => 'get', route => '/manager/process_monitor/data',
		params => {},
		desc => 'read this machine\'s processes, load and memory',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $health = (ref $d->{'health'} eq 'HASH') ? $d->{'health'} : {};
			my $procs = $health->{'processes'} // 0;
			my $load = ref $health->{'load'} eq 'ARRAY' ? $health->{'load'}->[0] : undef;
			my $say = 'Jawn is running ' . (0 + $procs) . ' process' . ($procs == 1 ? '' : 'es');
			$say .= ', with a load average of ' . $load if defined $load;
			return ucfirst($say) . '.';
		},
	},
	# ---- Wave 3: the machine ---------------------------------------------
	# Devices, the archive queue, peer room, backups, embedded presence, the
	# keyboard sheet, the house lock, internet, the last test report, the
	# database, a restart, NFC, a wifi firmware push and dictation. Each route
	# answers JSON; a write carries a confirm because the bridge proposes it
	# before anything runs.
	{
		app => 'embedded', do => 'flashlight', kind => 'write',
		method => 'post', route => '/manager/device/flashlight',
		params => { state => 'on or off' },
		required => { state => 'on or off' },
		confirm => 'I can turn the flashlight. Confirm it and I will.',
		desc => 'turn the phone\'s flashlight on or off',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $state = ($d->{'state'} // '') ne '' ? $d->{'state'} : ($p->{'state'} // '');
			return $state eq 'off' ? 'The flashlight is off.' : 'The flashlight is on.';
		},
	},
	{
		app => 'folders', do => 'queue', kind => 'read',
		method => 'get', route => '/manager/folders/archive',
		params => {},
		desc => 'read what is waiting in the archive queue',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $jobs = (ref $d->{'jobs'} eq 'ARRAY') ? $d->{'jobs'} : undef;
			return 'I could not read the archive queue.' unless $jobs;
			my $waiting = scalar grep {
				ref $_ eq 'HASH' && (($_->{'state'} // '') eq 'inactive' || ($_->{'state'} // '') eq 'active')
			} @{$jobs};
			return 'The archive queue is empty.' unless $waiting;
			return 'There ' . ($waiting == 1 ? 'is 1 job' : 'are ' . $waiting . ' jobs')
				. ' waiting in the archive queue.';
		},
	},
	{
		app => 'folders', do => 'space', kind => 'read',
		method => 'get', route => '/manager/folders/cloud/peer_space',
		params => { host => 'the machine to measure, by name' },
		required => { host => 'the machine to measure' },
		desc => 'read the free space a peer has for a sync',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $host = ($d->{'host'} // '') ne '' ? $d->{'host'} : 'That machine';
			my $free = $d->{'free_human'} // '';
			return ucfirst($host) . ' has ' . $free . ' free.' if length $free;
			return ucfirst($host) . ' did not say how much room it has.';
		},
	},
	{
		app => 'configure', do => 'backup_verify', kind => 'write',
		confirm => 'I can verify the backups. Confirm it and I will.',
		method => 'post', route => '/manager/configure/backup_verify',
		params => {},
		desc => 'verify the retained backups decrypt and pass the Doctor',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $checked = 0 + ($d->{'checked'} // 0);
			if ($d->{'ok'}) {
				return 'Your backups are sound'
					. ($checked ? '; ' . $checked . ' snapshot' . ($checked == 1 ? '' : 's') . ' verified' : '')
					. '.';
			}
			my $why = ($d->{'note'} // '') =~ s/\s+/ /gr;
			$why =~ s/\s*\-\s*[^\-]*$//;
			return 'The backup check did not pass' . (length $why ? ': ' . $why : '') . '.';
		},
	},
	{
		app => 'embedded', do => 'presence', kind => 'read',
		method => 'get', route => '/manager/embedded/presence',
		params => { name => 'the watch, deck or board to look for' },
		required => { name => 'the device to look for' },
		desc => 'read whether an embedded board is online',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $name = ($d->{'name'} // '') ne '' ? $d->{'name'} : 'That device';
			return ucfirst($name) . ' is ' . ($d->{'online'} ? 'online' : 'offline') . '.';
		},
	},
	{
		app => 'help', do => 'shortcuts', kind => 'read',
		method => 'get', route => '/manager/device/keyboard_shortcuts',
		params => { what => 'the action to find keys for, such as close' },
		desc => 'read the keyboard shortcut for an action',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $what = lc($p->{'what'} // '');
			my $groups = (ref $d->{'groups'} eq 'ARRAY') ? $d->{'groups'} : [];
			my $want = $what eq 'close' ? qr/\bclos/i
				: $what eq 'minimise' ? qr/\bminimi[sz]/i
				: $what eq 'maximise' ? qr/\bmaximi[sz]/i
				: $what eq 'start menu' ? qr/\bstart menu\b/i
				: $what eq 'help' ? qr/\bhelp\b/i
				: qr/./;
			foreach my $g ( @{$groups} ) {
				next unless ref $g eq 'HASH' && ref $g->{'rows'} eq 'ARRAY';
				foreach my $row ( @{ $g->{'rows'} } ) {
					next unless ref $row eq 'ARRAY' && scalar @{$row} >= 2;
					next unless (($row->[1] // '') =~ $want);
					next if $what =~ /^(?:close|minimise|maximise)$/ && ($row->[1] // '') !~ /\bwindow\b/i;
					return 'Press ' . $row->[0] . ' to ' . lcfirst($row->[1]) . '.';
				}
			}
			return 'The keyboard shortcuts are in Help.';
		},
	},
	{
		app => 'security', do => 'lock_state', kind => 'read',
		method => 'get', route => '/manager/security/lock_state',
		params => {},
		desc => 'read whether the house is locked',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'The house is in lockdown.' if $d->{'lockdown'};
			return $d->{'locked'} ? 'The house is locked.' : 'The house is not locked.';
		},
	},
	{
		app => 'network', do => 'internet', kind => 'read',
		method => 'get', route => '/manager/network/internet',
		params => {},
		desc => 'read whether the internet is reachable',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return $d->{'online'} ? 'The internet is up.' : 'The internet is down.';
		},
	},
	{
		app => 'configure', do => 'qa_report', kind => 'read',
		method => 'get', route => '/manager/configure/qa_report_latest',
		params => {},
		desc => 'read the newest QA test report',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $reports = (ref $d->{'reports'} eq 'ARRAY') ? $d->{'reports'} : [];
			my $r = $reports->[0];
			return 'There is no test report yet.' unless ref $r eq 'HASH';
			my $status = lc($r->{'status'} // '');
			my $word = $status eq 'ok' ? 'passed'
				: $status eq 'failed' ? 'failed'
				: ($status ne '' ? $status : 'has no status');
			my $kind = ($r->{'kind'} // '') ne '' ? ' ' . $r->{'kind'} . ' run' : '';
			return 'The last test report,' . $kind . ', ' . $word . '.';
		},
	},
	{
		app => 'configure', do => 'database', kind => 'read',
		method => 'get', route => '/manager/configure/database_doctor',
		params => {},
		desc => 'run the database integrity check',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			my $integrity = (ref $d->{'integrity'} eq 'ARRAY') ? $d->{'integrity'} : [];
			if (!$d->{'data_damage'} && !scalar @{$integrity}) {
				return 'The database passes its integrity check.';
			}
			my $why = scalar @{$integrity} ? ' ' . $integrity->[0] : '';
			return 'The database reported a problem.' . $why;
		},
	},
	{
		# One rostered Misc panel setting (subs::misc_setting_roster), written
		# through the panel's own route. The deterministic intent in help.pl
		# validates exact shapes server-side with no confirmation; this row is
		# the model path when the Guide is scoped to Configure, so it carries
		# the roster in its setting prose (t/780 pins that copy to the roster)
		# and the normal write confirm. Rostered reads stay with the intent
		# (validated labels); the general cascade read is setting_read below.
		app => 'configure', do => 'set_misc_setting', kind => 'write',
		method => 'post', route => '/manager/configure/misc_setting',
		params => {
			setting => 'one of the rostered Misc settings: language (Language); title_font (Font); corner_radius (Corner Radius); window_effects (Window Effects); indexed_windows (Indexed Windows); texture (Texture); icon_set (Icon Set); cursor_set (Cursor Set); cursor_size (Cursor Size); start_menu_icon (Start Button); photo_size (Photo Size); scan_size (Scan Size); thumbnail_size (Thumbnail Size); dock_position (Dock Position); taskbar_position (Taskbar Position); search_placement (Search Bar); dock_icons (Dock Icons); dock_transparent (Transparent Dock); dock_windows (Open Windows on Dock); clock_format (Clock Format); taskbar_height (Taskbar Height); navbar_height (Navbar Height); window_border (Window Border); button_border (Button Border); clothesline_height (Clothesline Height); say_prosody (Voice Mood) (required)',
			value   => 'the value for that setting: a held option word for a select setting, or a number in its range for a range setting (required)',
			device  => 'computer, server or mobile for this machine (also writes this machine own row), or all for every machine; language takes all (required)',
		},
		required => {
			setting => 'the Misc setting name',
			value   => 'the value for it',
			device  => 'the machine kind (computer, server, mobile) or all',
		},
		confirm => 'I can set that Misc setting. Confirm it and I will.',
		desc => 'set a Misc panel setting on Configure',
		speech => sub {
			my ($d, $p) = @_;
			my $row = {};
			if (ref $d eq 'ARRAY' && @{$d}) {
				$row = $d->[-1] if ref $d->[-1] eq 'HASH';
			}
			elsif (ref $d eq 'HASH') {
				$row = $d;
			}
			$p = {} unless ref $p eq 'HASH';
			my $setting = length($p->{'setting'} // '') ? $p->{'setting'} : ($row->{'setting'} // '');
			my $value = length($p->{'value'} // '') ? $p->{'value'} : ($row->{'value'} // '');
			my $label = $setting;
			$label =~ s/_/ /g;
			$label = ucfirst $label;
			my $shown = $value;
			my $roster = eval { &subs::misc_setting_roster() };
			if (ref $roster eq 'ARRAY') {
				foreach my $e (@{$roster}) {
					next unless ref $e eq 'HASH' && ($e->{'setting'} // '') eq $setting;
					$label = $e->{'label'} if length($e->{'label'} // '');
					if (($e->{'kind'} // '') eq 'select' && length($value // '')) {
						foreach my $o (@{ ref $e->{'options'} eq 'ARRAY' ? $e->{'options'} : [] }) {
							next unless ref $o eq 'HASH' && defined $o->{'value'} && $o->{'value'} eq $value;
							$shown = $o->{'label'} if length($o->{'label'} // '');
							last;
						}
					}
					last;
				}
			}
			return $label . ' could not be set.' unless length $setting;
			return $label . ' set to ' . (length($shown // '') ? $shown : '(blank)') . '.';
		},
	},
	{
		# Any app's setting through the cascade read route (signatorial,
		# then class, then 'all'): the read the class-only setting_grabber
		# route cannot give. Credential-shaped settings are refused by
		# the route itself. Rostered Misc settings have their validated
		# intent path in help.pl; this row is the model path for any
		# app's panel setting.
		app => 'configure', do => 'setting_read', kind => 'read',
		method => 'get', route => '/manager/settings/read',
		params => {
			app     => 'the app the setting belongs to (required)',
			setting => 'the setting name (required)',
			device  => 'optional: the device row to read (computer, server, mobile, all); omitted reads this machine cascade',
		},
		required => {
			app     => 'the app the setting belongs to',
			setting => 'the setting name',
		},
		desc => 'read any app setting with the device cascade',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $setting = length($p->{'setting'} // '') ? $p->{'setting'} : ($d->{'setting'} // '');
			my $label = $setting;
			$label =~ s/_/ /g;
			$label = ucfirst $label;
			return $label . ' could not be read.' unless length $setting;
			my $value = $d->{'value'};
			return $label . ' is not set.' unless defined $value && length "$value";
			$value = substr("$value", 0, 200);
			return $label . ' is ' . $value . '.';
		},
	},
	{
		# Any app's setting through the generic setter route (peer-gated
		# 'settings' rung). Device is required for the same reason as
		# set_misc_setting: an omitted device lands on the class row a
		# signatorial row shadows. The deterministic Misc intent stays
		# the validated path for rostered settings.
		app => 'configure', do => 'setting_write', kind => 'write',
		method => 'post', route => '/manager/setting_setter',
		params => {
			app     => 'the app the setting belongs to (required)',
			setting => 'the setting name (required)',
			value   => 'the value to set (required)',
			device  => 'computer, server, mobile or all (required)',
		},
		required => {
			app     => 'the app the setting belongs to',
			setting => 'the setting name',
			value   => 'the value to set',
			device  => 'the machine kind (computer, server, mobile) or all',
		},
		confirm => 'I can set that setting. Confirm it and I will.',
		desc => 'set any app setting by name',
		speech => sub {
			my ($d, $p) = @_;
			my $row = {};
			if (ref $d eq 'ARRAY' && @{$d}) {
				$row = $d->[-1] if ref $d->[-1] eq 'HASH';
			}
			elsif (ref $d eq 'HASH') {
				$row = $d;
			}
			$p = {} unless ref $p eq 'HASH';
			my $setting = length($p->{'setting'} // '') ? $p->{'setting'} : ($row->{'setting'} // '');
			my $value = length($p->{'value'} // '') ? $p->{'value'} : ($row->{'value'} // '');
			my $label = $setting;
			$label =~ s/_/ /g;
			$label = ucfirst $label;
			return $label . ' could not be set.' unless length $setting;
			return $label . ' set to ' . (length($value // '') ? substr("$value", 0, 200) : '(blank)') . '.';
		},
	},
	{
		# The ultrasonic chirp mesh switch the Dev panel shows. Its own route
		# writes __president/chirp_mesh on this machine's device row; the
		# verify reads it back through the cascade setting_read route.
		app => 'configure', do => 'chirp_enable', kind => 'write',
		method => 'post', route => '/manager/configure/chirp_enable',
		params => {},
		required => {},
		confirm => 'I can turn the ultrasonic chirp mesh on. Confirm it and I will.',
		desc => 'enable the ultrasonic chirp mesh',
		verify => {
			do => 'setting_read', app => 'configure',
			field => 'value', equals => 'on',
			read_params => { app => '__president', setting => 'chirp_mesh' },
			miss => 'the chirp mesh setting did not change',
		},
		speech => sub {
			return 'The ultrasonic chirp mesh is on; this machine listens for and sends chirps.';
		},
	},
	{
		app => 'configure', do => 'chirp_disable', kind => 'write',
		method => 'post', route => '/manager/configure/chirp_disable',
		params => {},
		required => {},
		confirm => 'I can turn the ultrasonic chirp mesh off. Confirm it and I will.',
		desc => 'disable the ultrasonic chirp mesh',
		verify => {
			do => 'setting_read', app => 'configure',
			field => 'value', equals => 'off',
			read_params => { app => '__president', setting => 'chirp_mesh' },
			miss => 'the chirp mesh setting did not change',
		},
		speech => sub {
			return 'The ultrasonic chirp mesh is off; this machine holds no microphone or speaker for it.';
		},
	},
	{
		# The beacon switch beside the mesh switch: it only gates the outgoing
		# chirp, so the mesh can listen with the beacon quiet.
		app => 'configure', do => 'chirp_beacon_enable', kind => 'write',
		method => 'post', route => '/manager/configure/chirp_beacon_enable',
		params => {},
		required => {},
		confirm => 'I can turn the chirp beacon on. Confirm it and I will.',
		desc => 'enable the chirp beacon',
		verify => {
			do => 'setting_read', app => 'configure',
			field => 'value', equals => 'on',
			read_params => { app => '__president', setting => 'chirp_send' },
			miss => 'the chirp beacon setting did not change',
		},
		speech => sub {
			return 'The chirp beacon is on; this machine sends the ultrasonic beacon.';
		},
	},
	{
		app => 'configure', do => 'chirp_beacon_disable', kind => 'write',
		method => 'post', route => '/manager/configure/chirp_beacon_disable',
		params => {},
		required => {},
		confirm => 'I can turn the chirp beacon off. Confirm it and I will.',
		desc => 'disable the chirp beacon',
		verify => {
			do => 'setting_read', app => 'configure',
			field => 'value', equals => 'off',
			read_params => { app => '__president', setting => 'chirp_send' },
			miss => 'the chirp beacon setting did not change',
		},
		speech => sub {
			return 'The chirp beacon is off; this machine sends no ultrasonic beacon.';
		},
	},
	{
		app => 'security', do => 'restart', kind => 'write',
		method => 'post', route => '/manager/president/restart',
		params => { json => '1 to answer with JSON instead of plain text' },
		required => { json => '1 to answer with JSON' },
		confirm => 'I can restart the house. Confirm it and I will.',
		desc => 'restart the house',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'The house is restarting.' if ($d->{'status'} // '') eq 'restarting';
			return 'I asked the house to restart.';
		},
	},
	{
		app => 'embedded', do => 'nfc', kind => 'write',
		confirm => 'I can start the NFC reader. Confirm it and I will.',
		method => 'post', route => '/manager/device/nfc_scan',
		params => {},
		desc => 'start the phone\'s Web NFC reader for one tag',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'I started the NFC reader. Tap the tag now.' if $d->{'started'};
			return 'I could not start the NFC reader.';
		},
	},
	{
		app => 'embedded', do => 'ota_wifi', kind => 'write',
		method => 'post', route => '/manager/embedded/ota_uploader_wifi',
		params => {
			edt => 'the device purpose: watch, teletype or microcontroller',
			device => 'the name the person said, for the reply',
			chip_id => 'the device chip, optional',
			ip => 'the board address, optional - looked up when absent',
			force => '1 to send an image the house would otherwise refuse',
		},
		required => { edt => 'the device purpose' },
		confirm => 'I can send the stored firmware to that board over wifi. Confirm it and I will.',
		desc => 'send the staged firmware to a board over wifi',
		speech => sub {
			my ($d, $p) = @_;
			$d = (ref $d eq 'HASH') ? $d : {};
			$p = (ref $p eq 'HASH') ? $p : {};
			my $name = ($p->{'device'} // '') ne '' ? $p->{'device'} : 'the board';
			if ($d->{'success'}) {
				my $v = $d->{'version'};
				return 'I sent the firmware to ' . $name
					. (defined $v && length $v ? ', version ' . $v : '') . '.';
			}
			my $why = ($d->{'result'} // '') ne '' ? $d->{'result'} : 'the board did not answer';
			return 'I could not send the firmware to ' . $name . ': ' . $why . '.';
		},
	},
	{
		app => 'notes', do => 'dictate', kind => 'write',
		confirm => 'I can start dictating into the note. Confirm it and I will.',
		method => 'post', route => '/manager/device/dictate',
		params => {},
		desc => 'start dictating into the note',
		speech => sub {
			my $d = (ref $_[0] eq 'HASH') ? $_[0] : {};
			return 'I started dictating into the note. Press Stop when you are done.' if $d->{'started'};
			return 'I could not start dictation.';
		},
	},
	{
		app => 'intelligence', do => 'eye_tracking', kind => 'write',
		method => 'post', route => '/manager/intelligence/eye_tracking',
		params => {
			value => 'on to start eye tracking with the owner face gate, off to stop',
		},
		required => { value => 'on or off' },
		confirm => 'I can turn eye tracking on or off. Confirm it and I will.',
		desc => 'turn eye tracking on or off for the mouse pointer',
		verify => {
			do => 'setting_read', app => 'configure',
			field => 'value', equals => '$value',
			read_params => { app => 'health', setting => 'eye_tracking' },
			miss => 'the eye tracking setting did not change',
		},
			speech => sub {
			my ($d, $p) = @_;
			$d = ref $d eq 'HASH' ? $d : {};
			$p = ref $p eq 'HASH' ? $p : {};
			my $raw = length($d->{'value'} // '') ? $d->{'value'} : ($p->{'value'} // '');
			return 'Eye tracking is on. Only your face unlocks the pointer.'
				if $raw =~ /^(?:on|1|yes|true|start|enable)$/i;
			return 'Eye tracking is off; the pointer is yours again.';
		},
	},
	{
		app => 'intelligence', do => 'eye_pointer', kind => 'write',
		method => 'post', route => '/manager/intelligence/eye_pointer',
		params => {
			value => 'on to move the mouse pointer with the eyes, off to leave the mouse alone',
		},
		required => { value => 'on or off' },
		confirm => 'I can attach or detach the gaze from the mouse pointer. Confirm it and I will.',
		desc => 'attach or detach the gaze from the mouse pointer',
		verify => {
			do => 'setting_read', app => 'configure',
			field => 'value', equals => '$value',
			read_params => { app => 'health', setting => 'eye_pointer' },
			miss => 'the gaze pointer setting did not change',
		},
		speech => sub {
			my ($d, $p) = @_;
			$d = ref $d eq 'HASH' ? $d : {};
			$p = ref $p eq 'HASH' ? $p : {};
			my $raw = length($d->{'value'} // '') ? $d->{'value'} : ($p->{'value'} // '');
			return 'The eyes move the pointer again.'
				if $raw =~ /^(?:on|1|yes|true|start|enable|attach)$/i;
			return 'The gaze is detached from the mouse; the pointer is yours.';
		},
	},
	{
		app => 'intelligence', do => 'eye_edge', kind => 'write',
		method => 'post', route => '/manager/intelligence/eye_edge',
		params => {
			value => 'on to scroll when the gaze rests at a screen edge, off to stop',
		},
		required => { value => 'on or off' },
		confirm => 'I can turn edge push scrolling on or off. Confirm it and I will.',
		desc => 'turn edge push scrolling on or off',
		verify => {
			do => 'setting_read', app => 'configure',
			field => 'value', equals => '$value',
			read_params => { app => 'health', setting => 'eye_edge' },
			miss => 'the edge push setting did not change',
		},
		speech => sub {
			my ($d, $p) = @_;
			$d = ref $d eq 'HASH' ? $d : {};
			$p = ref $p eq 'HASH' ? $p : {};
			my $raw = length($d->{'value'} // '') ? $d->{'value'} : ($p->{'value'} // '');
			return 'Edge push scrolling is on; looking at a screen edge scrolls.'
				if $raw =~ /^(?:on|1|yes|true|start|enable)$/i;
			return 'Edge push scrolling is off.';
		},
	},
	{
		app => 'intelligence', do => 'eye_drag', kind => 'write',
		method => 'post', route => '/manager/intelligence/eye_drag',
		params => {
			value => 'on to grab and drop by dwelling, off to stop',
		},
		required => { value => 'on or off' },
		confirm => 'I can turn drag by dwelling on or off. Confirm it and I will.',
		desc => 'turn drag by dwelling on or off',
		verify => {
			do => 'setting_read', app => 'configure',
			field => 'value', equals => '$value',
			read_params => { app => 'health', setting => 'eye_drag' },
			miss => 'the drag setting did not change',
		},
		speech => sub {
			my ($d, $p) = @_;
			$d = ref $d eq 'HASH' ? $d : {};
			$p = ref $p eq 'HASH' ? $p : {};
			my $raw = length($d->{'value'} // '') ? $d->{'value'} : ($p->{'value'} // '');
			return 'Drag by dwelling is on; dwell to grab and dwell again to drop.'
				if $raw =~ /^(?:on|1|yes|true|start|enable)$/i;
			return 'Drag by dwelling is off; a dwell clicks instead.';
		},
	},
	{
		app => 'intelligence', do => 'eye_right_click', kind => 'write',
		method => 'post', route => '/manager/intelligence/eye_right_click',
		params => {
			value => 'on to send a right click when dwelling, off for a left click',
		},
		required => { value => 'on or off' },
		confirm => 'I can turn right-click by dwelling on or off. Confirm it and I will.',
		desc => 'turn right-click by dwelling on or off',
		verify => {
			do => 'setting_read', app => 'configure',
			field => 'value', equals => '$value',
			read_params => { app => 'health', setting => 'eye_right_click' },
			miss => 'the right-click setting did not change',
		},
		speech => sub {
			my ($d, $p) = @_;
			$d = ref $d eq 'HASH' ? $d : {};
			$p = ref $p eq 'HASH' ? $p : {};
			my $raw = length($d->{'value'} // '') ? $d->{'value'} : ($p->{'value'} // '');
			return 'Right-click by dwelling is on; a dwell sends a right click.'
				if $raw =~ /^(?:on|1|yes|true|start|enable)$/i;
			return 'Right-click by dwelling is off; a dwell sends a left click.';
		},
	},

);
