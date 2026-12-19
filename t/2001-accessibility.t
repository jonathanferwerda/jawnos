# tests-for: lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm templates/configure/accessibility_list.html.ep templates/configure/configure.html.ep public/js/manager/configure.js public/js/manager/configure/17_accessibility.js perl/help/topics_configure.pl
# covers:    the Accessibility pill's data contract: defaults and app
#            sanitization, per-machine save/load in the settings blob, the
#            phone bridge save push, the peer relay, probe on a non-mobile
#            machine (refused) and on the phone, route registration, and the
#            Configure help topic.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Accessibility.pm";
require "$root/lib/JawnOS/Controller/manager_configure4.pm";
subs::preload($_) for qw(rightNow subprocessor device_call remote_relay_request db_select peer_verify peer_allows setting_grabber setting_setter signatorial_designer device_setter log_writer relay_fresh);

# --- defaults and sanitization ------------------------------------------------
my $defaults = subs::accessibility_config_normalize(undef);
is($defaults->{'enabled'} ? 1 : 0, 1, 'enabled defaults to true');
is($defaults->{'capture_text'} ? 1 : 0, 1, 'capture_text defaults to true');
is($defaults->{'screenshot_fallback'} ? 1 : 0, 0, 'screenshot_fallback defaults to false');
is($defaults->{'debounce_ms'}, 600, 'debounce_ms defaults to 600');
is($defaults->{'max_nodes'}, 400, 'max_nodes defaults to 400');
is($defaults->{'keep_snapshots'}, 10, 'keep_snapshots defaults to 10');
is_deeply($defaults->{'apps'}, [], 'apps defaults to an empty list');

my $clean = subs::accessibility_config_normalize({
	enabled             => 'off',
	capture_text        => 0,
	screenshot_fallback => 'true',
	debounce_ms         => '99999',
	max_nodes           => '0',
	keep_snapshots      => 'nonsense',

	apps                => [
		{ package => ' ca.libro ', label => '', mode => 'ledger' },
		{ package => 'ca.libro',   label => 'duplicate', mode => 'probe' },
		{ package => '',           label => 'blank', mode => 'probe' },
		{ package => 'com.facebook.orca', label => 'Messenger', mode => 'weird' },
		'not-a-hash',
	],
});
is($clean->{'enabled'} ? 1 : 0, 0, 'a false switch reads back false');
is($clean->{'capture_text'} ? 1 : 0, 0, 'a numeric false switch reads back false');
is($clean->{'screenshot_fallback'} ? 1 : 0, 1, 'a string true switch reads back true');
is($clean->{'debounce_ms'}, 10000, 'an out-of-range debounce is clamped');
is($clean->{'max_nodes'}, 50, 'an out-of-range max_nodes is clamped to the Android floor');
is($clean->{'keep_snapshots'}, 10, 'an unparsable keep_snapshots falls back to its default');
my $clamped_high = subs::accessibility_config_normalize({ max_nodes => 99999, debounce_ms => 1, keep_snapshots => 0 });
is($clamped_high->{'max_nodes'}, 2000, 'max_nodes is clamped to the Android ceiling');
is($clamped_high->{'debounce_ms'}, 100, 'debounce_ms is clamped to the Android floor');
is($clamped_high->{'keep_snapshots'}, 1, 'keep_snapshots is clamped to the Android floor');
is(scalar @{ $clean->{'apps'} }, 2, 'blank and duplicate packages are dropped');
is($clean->{'apps'}->[0]->{'package'}, 'ca.libro', 'the package is trimmed');
is($clean->{'apps'}->[0]->{'label'}, 'ca.libro', 'a missing label defaults to the package');
is($clean->{'apps'}->[0]->{'mode'}, 'ledger', 'the mode is kept when allowed');
is($clean->{'apps'}->[1]->{'label'}, 'Messenger', 'a supplied label is kept');
is($clean->{'apps'}->[1]->{'mode'}, 'ledger', 'an unknown mode falls back to ledger');

my $from_json = subs::accessibility_config_normalize('{"apps":[{"package":"ca.libro","mode":"probe"}]}');
is($from_json->{'apps'}->[0]->{'mode'}, 'probe', 'JSON text is accepted and normalized');

# --- the service answer is merged over the stored copy ----------------------
# An older Android service drops keys it does not know, so an empty list from
# the bridge must not erase the apps or blocked packages the manager just saved.
my $stored_merge = subs::accessibility_config_normalize({
	read_aloud      => 1,
	apps            => [ { package => 'ca.libro', mode => 'ledger' } ],
	blocked_packages => ['com.example.blocked'],
});
my $old_service = subs::accessibility_config_normalize({ enabled => 1, apps => [], blocked_packages => [] });
my $merged = subs::accessibility_config_merge($stored_merge, $old_service);
is(scalar @{ $merged->{'apps'} }, 1, 'an older service with no apps keeps the stored tracked app');
is($merged->{'apps'}->[0]->{'package'}, 'ca.libro', 'the stored package survives the merge');
is_deeply($merged->{'blocked_packages'}, ['com.example.blocked'], 'the stored blocked package survives the merge');
is($merged->{'read_aloud'} ? 1 : 0, 1, 'the manager-side read aloud opt-in is kept');
my $newer_service = subs::accessibility_config_normalize({
	enabled => 0,
	apps => [ { package => 'com.facebook.orca', label => 'Messenger', mode => 'probe' } ],
	blocked_packages => ['ca.libro'],
});
my $service_wins = subs::accessibility_config_merge($stored_merge, $newer_service);
is($service_wins->{'enabled'} ? 1 : 0, 0, 'the service answer owns the capture switches');
is($service_wins->{'apps'}->[0]->{'package'}, 'com.facebook.orca', 'a service that reports apps wins');
is_deeply($service_wins->{'blocked_packages'}, ['ca.libro'], 'a service that reports blocked packages wins');
is($service_wins->{'read_aloud'} ? 1 : 0, 1, 'read aloud still follows the stored copy');
my $both_empty = subs::accessibility_config_merge({}, {});
is_deeply($both_empty->{'apps'}, [], 'two empty copies merge to an empty app list');

# --- save/load per machine in the settings blob -----------------------------
my %settings;
my $now = 1_800_000_000_000;
my $sig_a = 'a' x 32;
my $sig_b = 'b' x 32;
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $settings{ $a->{'setting'} }; };
	local *subs::setting_setter  = sub { my ($a) = @_; $settings{ $a->{'setting'} } = $a->{'value'}; return 1; };
	local *subs::rightNow        = sub { return $now };
	my $saved = subs::accessibility_apply({
		device      => $sig_a,
		config      => { enabled => 1, apps => [ { package => 'ca.libro' } ] },
		change_time => 12345,
	});
	is($saved->{'ok'}, 1, 'a valid machine save succeeds');
	is($saved->{'saved'}->{'apps'}->[0]->{'mode'}, 'ledger', 'the saved copy is normalized');
	is($saved->{'change_time'}, 12345, 'the sender stamp is kept');
	my $a = subs::accessibility_for($sig_a);
	is($a->{'apps'}->[0]->{'package'}, 'ca.libro', 'the machine reads its own saved app');
	my $b = subs::accessibility_for($sig_b);
	is_deeply($b->{'apps'}, [], 'another machine still reads the defaults');
	is($b->{'enabled'} ? 1 : 0, 1, 'and the default enabled switch');
	my $blob = decode_json($settings{'accessibility'});
	ok($blob->{$sig_a}, 'the row is keyed by signatorial');
	ok(!$blob->{$sig_b}, 'and not written for an untouched machine');
	my $bad = subs::accessibility_apply({ device => 'not-a-signatorial', config => {} });
	is($bad->{'ok'}, 0, 'a malformed machine key is refused');
}

# --- controller actions -------------------------------------------------------
{
	package AccessCtl;
	sub new {
		my ($class, %params) = @_;
		return bless { params => { %params }, json => undef, rendered => undef }, $class;
	}
	sub param {
		my ($self, $k, $v) = @_;
		$self->{'params'}->{$k} = $v if @_ > 2;
		return $self->{'params'}->{$k};
	}
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'} if exists $args{'json'};
		$self->{'template'} = $args{'template'} if exists $args{'template'};
		$self->{'render_args'} = \%args;
		return 1;
	}
	sub rendered {
		my ($self, $status) = @_;
		$self->{'rendered'} = $status;
		return $status;
	}
	package AccessCtlRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
}

# Save on the phone pushes the normalized JSON to the Android service.
{
	my @calls;
	my %store;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $store{ $a->{'setting'} }; };
	local *subs::setting_setter  = sub { my ($a) = @_; $store{ $a->{'setting'} } = $a->{'value'}; return 1; };
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'mobile' };
	local *subs::log_writer           = sub { return 1 };
	local *subs::device_call          = sub {
		my ($method, $args) = @_;
		push @calls, [ $method, $args ];
		return { service_connected => Mojo::JSON::true(), service_enabled => Mojo::JSON::true(), config => $args->{'config'} }
			if $method eq 'accessibility.set';
		return undef;
	};
	my $c = AccessCtl->new(
		device => $sig_a,
		config => encode_json({ enabled => 0, apps => [ { package => 'ca.libro', mode => 'probe' } ] }),
	);
	Manager::action_19442($c);
	is($c->{'json'}->{'ok'}, 1, 'a phone save succeeds');
	is($c->{'json'}->{'saved'}->{'enabled'} ? 1 : 0, 0, 'it returns the saved config');
	ok($c->{'json'}->{'bridge'} && $c->{'json'}->{'bridge'}->{'ok'}, 'it includes a successful bridge result');
	is($calls[0]->[0], 'accessibility.set', 'the phone save calls accessibility.set');
	my $pushed = decode_json($calls[0]->[1]->{'config'});
	is($pushed->{'apps'}->[0]->{'mode'}, 'probe', 'the bridge receives the normalized JSON');
}

# A save for another machine is stored and relayed to the peer door.
{
	my %store;
	my @relay;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $store{ $a->{'setting'} }; };
	local *subs::setting_setter  = sub { my ($a) = @_; $store{ $a->{'setting'} } = $a->{'value'}; return 1; };
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'computer' };
	local *subs::log_writer           = sub { return 1 };
	local *subs::relay_fresh          = sub { return 1 };
	local *subs::subprocessor         = sub { my ($sub) = @_; $sub->(); return 1 };
	local *Mojo::IOLoop::reset        = sub { return 1 };
	local *subs::remote_relay_request = sub {
		my ($c, $extra) = @_;
		push @relay, $extra;
		return '{"ok":1}';
	};
	my $c = AccessCtl->new(
		device => $sig_b,
		config => encode_json({ enabled => 1, debounce_ms => 750 }),
	);
	Manager::action_19442($c);
	is($c->{'json'}->{'ok'}, 1, 'a peer save succeeds');
	my $blob = subs::accessibility_blob();
	is($blob->{$sig_b}->{'debounce_ms'}, 750, 'the peer settings are stored locally');
	ok(!$blob->{$sig_a}, 'this machine is not overwritten');
	is(scalar @relay, 1, 'the change is relayed once');
	is($relay[0]->{'url'}, '/manager/configure/accessibility/peer', 'through the peer door');
	is($relay[0]->{'params'}->{'device'}, $sig_b, 'naming the target machine');
	is($relay[0]->{'params'}->{'signatorial'}, $sig_a, 'and the sender');
	is($relay[0]->{'params'}->{'dissemination'}, 'yes', 'as a broadcast');
	ok(length $relay[0]->{'params'}->{'relay_id'}, 'with a relay id');
}

# The peer door refuses an unproven caller with 403.
{
	no warnings 'redefine';
	local *subs::db_select = sub {
		my ($table, $cols, $where) = @_;
		return bless { rows => [ { signatorial => $where->{'signatorial'}, pubkey => 'pk' } ] }, 'AccessCtlRows';
	};
	local *subs::peer_verify = sub { return 0 };
	local *subs::peer_allows = sub { return 0 };
	my $c = AccessCtl->new(signatorial => 'c' x 32, device => $sig_a, config => '{}');
	Manager::action_19443($c);
	is($c->{'rendered'}, 403, 'the peer door answers 403 without a verified trusted peer');
}

# Probe on a Linux non-mobile machine calls the local AT-SPI2 helper.
{
	my @calls;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'computer' };
	local *subs::accessibility_linux_supported = sub { return 1 };
	local *subs::accessibility_linux_probe = sub {
		my ($args) = @_;
		push @calls, $args;
		return { ok => 1, service_connected => 1, package => 'ca.libro', app => 'ca.libro', window_title => 'Libro', line_count => 1, text => 'hello' };
	};
	my $c = AccessCtl->new(device => $sig_a, package => ' ca.libro ');
	Manager::action_19444($c);
	is($c->{'json'}->{'ok'}, 1, 'probing a Linux computer uses the local helper');
	is($calls[0]->{'package'}, 'ca.libro', 'passing the trimmed package');
	is($c->{'json'}->{'probe'}->{'text'}, 'hello', 'returns the Linux probe result');
}

# Probe on a non-mobile machine with no Linux support is still refused.
{
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'computer' };
	local *subs::accessibility_linux_supported = sub { return 0 };
	my $c = AccessCtl->new(device => $sig_a);
	Manager::action_19444($c);
	is($c->{'json'}->{'ok'}, 0, 'probing an unsupported computer is refused');
	like($c->{'json'}->{'error'}, qr/not built for this machine yet/, 'with the not-built note');
}

# Probe on the phone calls the bridge and returns its dump.
{
	my @calls;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'mobile' };
	local *subs::device_call          = sub {
		my ($method, $args) = @_;
		push @calls, [ $method, $args ];
		return { service_connected => Mojo::JSON::true(), package => 'ca.libro', text => 'hello', nodes => [] };
	};
	my $c = AccessCtl->new(device => $sig_a, package => ' ca.libro ');
	Manager::action_19444($c);
	is($c->{'json'}->{'ok'}, 1, 'a phone probe succeeds');
	is($calls[0]->[0], 'accessibility.probe', 'it calls accessibility.probe');
	is($calls[0]->[1]->{'package'}, 'ca.libro', 'passing the trimmed package');
	is($c->{'json'}->{'probe'}->{'text'}, 'hello', 'the probe result is returned');
}

# Probe for a peer is relayed over the signed rail.
{
	my @relay;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'computer' };
	local *subs::db_select = sub {
		my ($table, $cols, $where) = @_;
		return bless { rows => [ { signatorial => $where->{'signatorial'}, uuid => 'peer-uuid', device => 'mobile' } ] }, 'AccessCtlRows';
	};
	local *subs::remote_relay_request = sub {
		my ($c, $extra) = @_;
		push @relay, $extra;
		return '{"ok":1,"probe":{"text":"remote tree"}}';
	};
	my $c = AccessCtl->new(device => $sig_b, package => 'com.facebook.orca');
	Manager::action_19444($c);
	is($c->{'json'}->{'ok'}, 1, 'a peer probe returns the relayed JSON');
	is($c->{'json'}->{'probe'}->{'text'}, 'remote tree', 'with the remote probe payload');
	is($relay[0]->{'url'}, '/manager/configure/accessibility/probe', 'the probe relay names the probe route');
	is($relay[0]->{'remote_uuid'}, 'peer-uuid', 'and targets the peer uuid');
	is($relay[0]->{'params'}->{'device'}, $sig_b, 'with the target machine');
	is($relay[0]->{'params'}->{'package'}, 'com.facebook.orca', 'and the package');
}

# --- route registration and help topic ---------------------------------------
{
	require "$root/lib/JawnOS/Routes/manager_configure4.pm";
	my %routes = map { $_->[2] => [ $_->[1], $_->[3] ] } JawnOS::Routes::manager_configure4->routes;
	is_deeply($routes{'/manager/configure/accessibility'}, [ 'get', 'action_19441' ], 'the panel GET route is registered');
	is_deeply($routes{'/manager/configure/accessibility/save'}, [ 'post', 'action_19442' ], 'the save route is registered');
	is_deeply($routes{'/manager/configure/accessibility/peer'}, [ 'post', 'action_19443' ], 'the peer route is registered');
	is_deeply($routes{'/manager/configure/accessibility/probe'}, [ 'post', 'action_19444' ], 'the probe route is registered');
	is_deeply($routes{'/manager/configure/accessibility/open_settings'}, [ 'post', 'action_19445' ], 'the open settings route is registered');
}

require "$root/perl/help.pl";
my $topic = help::get('configure');
my $body = join ' ', @{ $topic->{'body'} || [] };
like($body, qr/\bAccessibility\b/, 'the Configure help topic explains the Accessibility pill');
like($body, qr/Tracked apps/, 'mentions tracked apps');
like($body, qr/Probe current screen/, 'mentions the probe');
like($body, qr/Linux accessibility service/, 'says the Linux service is still to come');
ok((grep { $_ eq 'templates/configure/accessibility_list.html.ep' } @{ $topic->{'templates'} || [] }),
	'the help topic lists the accessibility template');

# The phone's Configure panel asks the bridge for installed apps to build the
# tracked-app package dropdown.
{
	my @calls;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'mobile' };
	local *subs::device_call          = sub {
		my ($method, $args) = @_;
		push @calls, $method;
		return { apps => [ { package => 'ca.libro.android', label => 'Libro' }, { package => 'com.facebook.orca', label => 'Messenger' } ] }
			if $method eq 'accessibility.apps';
		return undef;
	};
	my $c = AccessCtl->new();
	Manager::action_19441($c);
	is_deeply($c->{'render_args'}->{'installed_apps'}, [
		{ package => 'ca.libro.android', label => 'Libro' },
		{ package => 'com.facebook.orca', label => 'Messenger' },
	], 'the panel receives installed apps for the package suggestions');
	is($calls[0], 'accessibility.apps', 'the panel asks the bridge for installed apps');
}

my $template = read_file("$root/templates/configure/accessibility_list.html.ep");
like($template, qr/id="accessibility_device_bar"/, 'the template has the device chip bar');
like($template, qr/class="cfg_tab_toggle accessibility_section_toggle/, 'the panel has the Sensors / Transcribe / Packages section pills');
like($template, qr/tab="accessibility_sensors"/, 'the Sensors section exists');
like($template, qr/tab="accessibility_transcribe"/, 'the Transcribe section exists');
like($template, qr/tab="accessibility_packages"/, 'the Packages section exists');
like($template, qr/data-accessibility-section="packages"/, 'the Packages panel is a section panel');
like($template, qr/class="accessibility_app_package".*?list="accessibility_installed_/s, 'the phone rows suggest installed apps for an editable package');
like($template, qr/<datalist id="accessibility_installed_/, 'the panel carries the installed-app suggestions');
like($template, qr/accessibility_app_row_template/, 'each view carries its own add-app template row');
like($template, qr/#accessibility_panel \.accessibility_app_row_template\[hidden\],[^}]*\{[^}]*display\s*:\s*none/s, 'the add-app template row stays hidden despite the row flex rule');
like($template, qr/#accessibility_panel \.accessibility_blocked_row_template,\s*#accessibility_panel \.accessibility_blocked_row_template\[hidden\][^}]*\{[^}]*display\s*:\s*none/s, 'the blocked-package template row stays hidden despite the row flex rule');
like($template, qr/class="accessibility_app_add"/, 'the template has Add app');
like($template, qr/class="accessibility_save"/, 'the template has Save');
like($template, qr/class="accessibility_probe"/, 'the template has Probe current screen');
my $js = read_file("$root/public/js/manager/configure/17_accessibility.js");
like($js, qr/#accessibility_setting/, 'the JS loads the panel from the Accessibility pill');
like($js, qr/removeClass\('accessibility_app_row_template'\)/, 'Add app reveals the cloned row by removing the template class');
like($js, qr/function accessibilitySectionShow/, 'the JS switches the section pills');
like($js, qr/accessibility_tab/, 'the JS remembers the chosen section');
like($js, qr#/manager/configure/accessibility/save#, 'the JS posts saves');
like($js, qr#/manager/configure/accessibility/probe#, 'the JS posts probes');

done_testing();
