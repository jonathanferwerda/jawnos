# tests-for: lib/JawnOS/Domain/Device.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Ble.pm lib/JawnOS/Manager/Part34.pm lib/JawnOS/Manager/Part35.pm lib/JawnOS/Controller/manager_embedded.pm templates/embedded/body.html.ep templates/embedded/style.html.ep templates/embedded/watch.html.ep public/js/manager/embedded.js public/js/manager/embedded/04_pills.js
# covers:    The Embedded panel says which machine a device is paired to, and a
#            scan's results can be pressed instead of retyped. A board's GPIO
#            view draws its wired pins in full and keeps every empty GPIO as a
#            compact +N button, so a Pico opens without rendering a full form
#            for every pin of every component type; pressing an empty pin fetches
#            that one form. One settings read serves every slot on one app. A
#            board's Pins view falls back to the model Now Me or Query recorded
#            when its row has none. A board names its
#            homebase as ip:port in its own settings row; the panel resolves that
#            to the machine's name so nobody has to remember which address is the
#            Table. Scan results are drawn as buttons because a datalist does not
#            open on its own in every engine this desktop runs on. device_lister
#            also prefers the address a device reported over a stale neighbour
#            row, so a DHCP move reaches the panel at once.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;

my $root = repo_root();
my $read = sub { scalar read_file("$root/$_[0]") };

# --- the address resolves to a machine name -------------------------------
my $device = $read->('lib/JawnOS/Domain/Device.pm');
my ($resolver) = $device =~ /(sub machine_name_for_ip \{.*?\n\})/s;
ok($resolver, 'machine_name_for_ip is one function');
like($resolver, qr/\\d\{1,3\}/, 'it only takes an address');
like($resolver, qr/db_select\('devices'\)/, 'it reads the machine rows');
like($resolver, qr/\$a->\{'ip'\}.*eq \$ip/, 'and matches the address map');
like($resolver, qr/return \$d->\{'hostname'\}/, 'answering with the machine name');
like($resolver, qr/return \$ip;/, 'and with the address itself when nobody claims it');

my $loader = $read->('lib/JawnOS/Domain/Loader.pm');
like($loader, qr/JawnOS::Domain::Device' for qw\([^)]*\bmachine_name_for_ip\b/, 'the loader maps it');

# --- the panel is given the machine, by name ------------------------------
my $part34 = $read->('lib/JawnOS/Manager/Part34.pm');
like($part34, qr/my \$homebase = \$op_d->\{'__specs'\}->\{'homebase'\}/, 'the panel reads the paired machine');
like($part34, qr/\$homebase =~ s\{:\\d\+\$\}\{\}/, 'dropping the port from ip:port');
like($part34, qr/name => \(\$homebase ne '' \? &subs::machine_name_for_ip\(\$homebase\) : ''\)/, 'and resolves the name');
like($part34, qr/\n\t\tbridge => \$bridge,/, 'which is handed to the template');

# --- and the template says it near the top --------------------------------
my $body = $read->('templates/embedded/body.html.ep');
like($body, qr/id="embedded_bridge"/, 'the panel has a bridge line');
like($body, qr/&subs::format_name\(\$bridge->\{'name'\}\)/, 'naming the machine');
like($body, qr/\$bridge->\{'ip'\}/, 'with the address beside it');
my $bridge_at = index($body, 'id="embedded_bridge"');
my $homebase_at = index($body, 'id="teletype_homebase"');
ok($bridge_at >= 0 && $homebase_at > $bridge_at, 'the line sits above the rest of the panel');

# --- a scan result can be pressed ----------------------------------------
like($body, qr/id="teletype_wifi_picks"/, 'the panel has a place for scan results');
my $watch = $read->('templates/embedded/watch.html.ep');
like($watch, qr/id="teletype_wifi_picks"/, 'so does the watch layout');

my $js = $read->('public/js/manager/embedded.js');
like($js, qr/var picks = \$\('#teletype_wifi_picks'\)\.empty\(\)/, 'a scan refreshes the results');
like($js, qr/addClass\('teletype_wifi_pick'\)/, 'each network is drawn as a button');
like($js, qr/\.attr\('data-ssid', ssid\)/, 'carrying the name exactly');
like($js, qr/\$\('#teletype_wifi_ssid'\)\.val\(ssid\)\.trigger\('change'\)/, 'pressing one fills in and saves the name');
like($js, qr/\$\('#teletype_wifi_picks'\)\.empty\(\);/, 'and a fresh scan clears the old results');

# --- a board opens on what is wired, not every pin of every type ----------
like($part34, qr/my \$configured_only = \(\$edt eq 'microcontroller'\);/, 'a board is the device that lists only wired slots');
like($part34, qr/next if \$configured_only && !\(\$entry->\{'app'\} \|\| \$entry->\{'component'\} \|\| \$entry->\{'movement'\}\);/,
	'an unwired pin is skipped before its settings are read');
like($part34, qr/my %aset_cache;/, 'one settings read is cached for the panel');
like($part34, qr/\$aset_cache\{\$app\} \|\|= &subs::settings_grabber/, 'and reused by every slot that runs the same app');
like($part34, qr/my \$entry = \$op_d->\{\$syl \. \$n\} \|\| \{\};/, 'each slot reads its operator-door entry once');

ok(index($body, 'my @slots = ($start_n .. $slots);') >= 0,
	'the template walks every slot in order');
like($body, qr/if \(\$settings && \$settings->\{\$syl \. \$n\}\) \{/,
	'a wired slot draws its full form');
ok(index($body, '<button class="watch_empty hover"') >= 0,
	'an empty GPIO stays visible as a compact button');
ok(index($body, q{hint="<%= &subs::ui('Add this pin') %>"}) >= 0,
	'with a hint that says what pressing it does');
ok(index($js, q{$(document).on('click', '.watch_empty'}) >= 0,
	'pressing it fetches that one form');
ok(index($js, 'component: component,') >= 0,
	'filtered to the pin type it was pressed under');
ok(index($js, q{target: b.closest('.embedded_container'), mode: 'replace'}) >= 0,
	'an empty pin form replaces its button where it was pressed');
ok(index($js, 'target.replaceWith(form);') >= 0,
	'in place, not at the bottom of the panel');
ok(index($js, 'scrollIntoView') >= 0,
	'and the new form is brought into view');
ok(index($js, q{target: $(this).closest('tr'), mode: 'after'}) >= 0,
	'a pin on the Pins view opens its form in the row under it');

# --- the Pins view marks the wired pins -----------------------------------
ok(index($part34, q{my $wired_pins = {};}) >= 0,
	'the panel knows which GPIO numbers are wired');
ok(index($part34, 'wired_pins => $wired_pins,') >= 0,
	'and hands the map to the Pins view');
ok(index($body, 'embedded_pin_wired') >= 0,
	'a wired GPIO span is marked on the pin map');
ok(index($body, q{$wired_pins->{$pins->{$pin}->{$method}}}) >= 0,
	'by the GPIO number the operator door wires');
ok(index($body, q{hint="<%= &subs::ui('This pin is wired') %>"}) >= 0,
	'and the physical pin button says so');
my $style = $read->('templates/embedded/style.html.ep');
ok(index($style, '#embedded .embedded_pin_wired') >= 0,
	'the mark has its own style');
ok(index($js, q{if (!input.closest('#watch_buttons').length)}) >= 0,
	'and naming an app redraws so the new pin joins its type');
my $ctl = $read->('lib/JawnOS/Controller/manager_embedded.pm');
ok(index($ctl, q{component => $c->param('component'),}) >= 0,
	'and the pin route carries that type into the grabber');

# --- the Pins view knows the board's model even without a scan -------------
ok(index($part34, 'my $known = $gb::microcontrollers || {};') >= 0,
	'the Pins view starts from the board models the house knows');
ok(index($part34, q{$op_d->{'__specs'}->{'model'}}) >= 0,
	'and falls back to the model Now Me or Query recorded');
ok(index($part34, q{$embedded->{'model'} ||= $rb->{'model'};}) >= 0,
	'Query writes the model onto the board record');
my $part35 = $read->('lib/JawnOS/Manager/Part35.pm');
ok(index($part35, q{$op_d->{'__specs'}->{'model'} ||= $watch->{'model'}}) >= 0,
	'Now Me keeps the model on the record too');
my $ble = $read->('lib/JawnOS/Domain/Ble.pm');
ok(index($ble, q{model => ($chip->{'model'} || $od->{'__specs'}->{'model'} || '')}) >= 0,
	'and a bridge-only device row carries it');

# --- the self row keeps every column beside its address -------------------
# `encode_json` has no prototype, so it is a list operator: in `address =>
# encode_json $address, protocol => ...` it takes the whole tail of the hash
# and silently drops every column after the address. A self row that lost its
# uuid is the identity-less device AGENTS.md says breaks the panel after a
# cross-machine restore, so drive the real insert against the sandbox database
# and read the row back.
subs::preload($_) for qw(ensure_self_device machine_hostname network_interface_reporter log_writer);
{
	my $hostname = 'encode-json-sweep-probe';
	local $ENV{'PORT_AHOY'} = '45545';
	local *subs::machine_hostname = sub { return $hostname };
	local *subs::network_interface_reporter = sub { return { eth0 => '10.0.0.5' } };
	local *subs::log_writer = sub { return 1 };

	my $self = &subs::ensure_self_device();
	ok($self, 'ensure_self_device files this machine its own row');
	my $row = &subs::db_select('devices', undef, { hostname => $hostname })->hashes->[0];
	ok($row, 'and the row can be read back from devices');
	if ($row) {
		ok(length($row->{'uuid'}), 'the row carries its identity uuid');
		cmp_ok(length($row->{'uuid'} // ''), '==', 25,
			'the uuid is the insert\'s 25-character identity, not db_insert\'s 15-character fallback');
		is($row->{'protocol'}, 'https', 'its protocol survived beside the address');
		is($row->{'port'}, '45545', 'so did the port it listens on');
		ok(length($row->{'server_time'}), 'and its server_time');
		ok(length($row->{'timestamp'}), 'and its timestamp');
		ok(length($row->{'president'}), 'and the database it belongs to');
		is($row->{'chip_ids'}, '[]', 'and its chip_ids list');
	}
}

# --- the panel is grouped into pills --------------------------------------
# One section at a time on a strip that scrolls sideways, the way Intelligence
# and Configure lay their tabs out. A redraw (a device change reloads the window)
# restores the pill the person left open from this browser.
like($body, qr/class="embedded_pills" role="tablist"/, 'the panel carries a section pill strip');
like($body, qr/class="embedded_pill is-active" role="tab" data-pill="controls"/, 'the view\'s own section is the one shown first');
like($body, qr/data-pill="settings"/, 'a Settings section');
like($body, qr/data-pill="network"/, 'a Network section');
like($body, qr/data-pill="firmware"/, 'a Firmware section');
like($body, qr/data-pill="proxies"/, 'and a Proxies section');
like($body, qr/class="embedded_pill_section" data-pill="settings"[^>]*hidden/, 'a closed pill is marked hidden');
my $settings_pill_at = index($body, 'id="embedded_pill_settings"');
ok($settings_pill_at >= 0 && $homebase_at > $settings_pill_at, 'the device settings live in the Settings pill');
my $controls_pill_at = index($body, 'id="embedded_pill_controls"');
my $buttons_at = index($body, 'id="watch_buttons"');
ok($controls_pill_at >= 0 && $buttons_at > $controls_pill_at, 'the room buttons live in the Controls pill');
like($body, qr/id="embedded_pill_proxies"[^>]*data-pill="proxies"/, 'the proxy controls have their own section');
like($body, qr/id="embedded_proxy_follow"/, 'and carry the follow toggle');
like($body, qr/id="embedded_proxy_list"/, 'and a list for the saved places');
like($body, qr/id="embedded_proxy_editor"/, 'and a mount for the map editor');

my $pills = $read->('public/js/manager/embedded/04_pills.js');
like($pills, qr/var embeddedPillKey = 'embedded_pill'/, 'the open pill is kept under its own key');
like($pills, qr/function embeddedPillRestore\(/, 'and restored on a redraw');
like($pills, qr/toggleClass\('is-active', on\)/, 'one pill wears the active state');
like($pills, qr/\.prop\('hidden', !on\)/, 'only its section is shown');
like($js, qr/embeddedPillRestore\(\);/, 'the panel asks for the restore after a device redraw');
like($style, qr/#embedded \.embedded_pills \{[^}]*overflow-x: ?auto/, 'the strip scrolls sideways instead of wrapping');
like($style, qr/#embedded \.embedded_pill\.is-active/, 'and the open pill has its own state');

# --- the device's own address reaches the embedded row -------------------
my ($sighting) = $ble =~ /(sub ble_sighting_ips \{.*?\n\})/s;
ok($sighting, 'Ble.pm keeps one sighting-address helper');
like($device, qr/&subs::ble_sighting_ips\(\$devices\)/,
	'device_lister asks for the reported addresses');
like($device, qr/\$n->\{'ip'\} = \$ble_ips->\{\$cid\}/,
	'and overlays one on an embedded row');

done_testing();
