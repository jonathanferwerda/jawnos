# tests-for: perl/gb/10_voice_actions_comms.pl perl/gb/11_voice_actions_system.pl lib/JawnOS/Controller/manager_phone.pm lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Controller/manager_security.pm lib/JawnOS/Controller/manager_weather.pm
# covers:    The second voice-command audit's writes: Bluetooth off, joining a
#           saved network, a caller's route to voicemail, the call-screening
#           switch, marking a folder read, turning off the rain rule, stopping
#           the coding agent, approving a waiting device and revoking a paired
#           one. Each is a write held for a confirmation; the controllers
#           resolve the spoken name to the row (a person's number, a saved
#           profile, a weather condition, a pending request, a paired device)
#           so the model never invents a uuid. The house lock is already
#           reachable with scope=all and is not duplicated.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojolicious;
use Mojo::Transaction::HTTP;

require JawnOS::Domain::Loader;

my $root = JawnOSTest::root();

require "$root/perl/gb.pl";
require "$root/perl/help.pl";
require "$root/lib/JawnOS/Routes.pm";
require "$root/lib/JawnOS/Controller/manager_phone.pm";
require "$root/lib/JawnOS/Controller/manager_misc2.pm";
require "$root/lib/JawnOS/Controller/manager_security.pm";
require "$root/lib/JawnOS/Controller/manager_weather.pm";
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	unformat_name setting_grabber rightNow
	contact_for_name network_config network_apply_saved
	weather_automation_state weather_automation_save
	db_select db_update db_delete db_query house_key_share_revoke_device
);

# ------------------------------------------------------------ the declarations
# app, do, method, route, params for the confirmation hold, required keys
my @spec = (
	[ 'network', 'bluetooth_off', 'post', '/manager/network/bluetooth/action',
		{ action => 'power', state => 'off' }, { action => 1, state => 1 } ],
	[ 'network', 'join_saved_wifi', 'post', '/manager/network/apply',
		{ name => 'office wifi' }, { name => 1 } ],
	[ 'phone', 'route_voicemail', 'post', '/manager/phone/route',
		{ person => 'Casey', flow => 'voicemail' }, { flow => 1 } ],
	[ 'phone', 'start_screening', 'post', '/manager/phone/ivr',
		{ enabled => '1' }, { enabled => 1 } ],
	[ 'email', 'mark_all_read', 'post', '/manager/mail/email/mark_read',
		{ folder => 'inbox' }, {} ],
	[ 'weather', 'remove_rule', 'post', '/manager/weather/automation',
		{ name => 'rain', remove => '1' }, { remove => 1 } ],
	[ 'agents', 'stop_coding', 'post', '/manager/coding/cancel',
		{ conversation => 'coding' }, {} ],
	[ 'security', 'approve_device', 'post', '/manager/security/device_request_decide',
		{ name => 'Pixel 8', decision => 'approve' }, { decision => 1 } ],
	[ 'security', 'revoke_device', 'post', '/manager/security/device_revoke',
		{ person => 'Casey', device => 'old phone' }, {} ],
);

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
my %topic_key = map { (($_->{'app'} // '') => 1, ($_->{'id'} // '') => 1) } help::catalogue();
delete $topic_key{''};

my @actions;
foreach my $s ( @spec ) {
	my ($app, $do, $method, $path, $params, $required) = @{$s};
	my $a = help::app_action_find($app, $do);
	ok($a, "$app/$do is declared") or next;
	push @actions, [ $a, $s ];
	is($a->{'kind'}, 'write', "$app/$do is a write");
	is(lc($a->{'method'}), $method, "$app/$do uses " . uc($method));
	is($a->{'route'}, $path, "$app/$do names $path");
	ok($route{ lc($method) . ' ' . $path }, "$app/$do names a real route");
	ok($topic_key{$app}, "$app/$do names an app with a help topic");
	ok(ref $a->{'params'} eq 'HASH', "$app/$do declares a parameter map");
	foreach my $p ( sort keys %{$required} ) {
		ok(exists $a->{'required'}{$p}, "$app/$do requires $p");
	}
	ok(length($a->{'confirm'} // ''), "$app/$do carries a confirmation");
	ok(ref $a->{'speech'} eq 'CODE', "$app/$do can speak its result");
	my $said = eval { $a->{'speech'}->({}, {}) };
	ok(defined $said && length $said, "$app/$do speaks from an empty answer");
}

# The whole-house lock is row 233, already declared as security/lock with scope.
{
	my $lock = help::app_action_find('security', 'lock');
	ok($lock, 'the house lock is already declared');
	ok($lock && exists $lock->{'params'}{'scope'}, 'and already takes a scope');
	is($lock && $lock->{'route'}, '/manager/lock_session', 'and posts to the lock route');
	is($lock && $lock->{'kind'}, 'write', 'and is a held write');
	ok(!help::app_action_find('security', 'lock_house'), 'no duplicate whole-house lock was added');
}

# ------------------------------------------------------------ the confirmation hold
{
	local *Manager::media_unlock_device = sub { return 'test-device' };
	local *Manager::help_app_visible = sub { return 1 };
	local *Manager::app_action_pending_store = sub { return 'stage-test' };
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		return 'on' if (($s && $s->{'setting'}) // '') eq 'guide_confirm';
		return undef;
	};
	local *subs::rightNow = sub { return 1766000000000 };

	my $c = bless {}, 'TestController';
	foreach my $pair ( @actions ) {
		my ($a, $s) = @{$pair};
		my ($app, $do, $method, $path, $params, $required) = @{$s};
		my $label = "$app/$do";

		my $held = Manager::app_action_execute($c,
			{ app => $app, do => $do, params => { %{$params} } }, { voice => 1 });
		ok(ref $held eq 'HASH' && !$held->{'ok'} && $held->{'confirm'},
			$label . ' is held for a yes');
		is($held->{'staged'}, 'stage-test', $label . ' stages the proposal');
		like($held->{'speech'} // '', qr/(?:Confirm|Say yes)/i,
			$label . ' asks for the confirmation');

		next unless keys %{$required};
		my $missing = Manager::app_action_execute($c,
			{ app => $app, do => $do, params => {} }, { voice => 1 });
		ok(ref $missing eq 'HASH' && !$missing->{'ok'}, $label . ' refuses missing required values');
		like($missing->{'error'} // '', qr/^I need /, $label . ' names what it needs');
	}
}

# ------------------------------------------------------------ speech shapes
my %by = map { ($_->[0]{'app'} . '/' . $_->[0]{'do'}) => $_->[0] } @actions;

like($by{'network/bluetooth_off'}{'speech'}->({ ok => 1, powered => 0 }),
	qr/Bluetooth is off/, 'Bluetooth off says the radio is off');
like($by{'network/bluetooth_off'}{'speech'}->({ ok => 0, error => 'no helper' }),
	qr/could not turn Bluetooth off: no helper/, 'Bluetooth off reads a refusal');

like($by{'network/join_saved_wifi'}{'speech'}->(
	{ ok => 1, kind => 'wifi', key => 'wifi:office', ssid => 'office' }, { name => 'office' }),
	qr/I joined office\./, 'joining a saved network names it');
like($by{'network/join_saved_wifi'}{'speech'}->({ ok => 0, error => 'not found' }),
	qr/could not join that network: not found/, 'joining reads a refusal');

like($by{'phone/route_voicemail'}{'speech'}->(
	{ ok => 1, number => '5551234567', flow => 'voicemail' },
	{ person => 'Casey', flow => 'voicemail' }),
	qr/Calls from Casey at 5551234567 now go straight to voicemail/,
	'the caller route names the person and the number');
like($by{'phone/route_voicemail'}{'speech'}->(
	{ ok => 0, error => 'I do not have a phone number for Casey.' }),
	qr/could not change that caller's route: I do not have a phone number/,
	'the caller route reads a refusal');

like($by{'phone/start_screening'}{'speech'}->({ ok => 1, ivr => { enabled => 'yes' } }),
	qr/turned on call screening/, 'screening on says so');
like($by{'phone/start_screening'}{'speech'}->({ ok => 1, ivr => { enabled => 'no' } }),
	qr/turned off call screening/, 'screening off says so');

like($by{'email/mark_all_read'}{'speech'}->({ result => 'ok', count => 4 }, { folder => 'inbox' }),
	qr/marked 4 letters read in inbox/, 'mark all read counts the letters');
like($by{'email/mark_all_read'}{'speech'}->({ result => 'ok', count => 1 }),
	qr/marked 1 letter read in inbox/, 'and says one in the singular');
like($by{'email/mark_all_read'}{'speech'}->({ result => 'ok', count => 0 }),
	qr/already read/, 'an empty folder says nothing changed');

like($by{'weather/remove_rule'}{'speech'}->({
	ok => 1, removed => { match => 'rain', app => 'garden', app_label => 'Garden' },
	rules => [],
}, { name => 'rain' }), qr/turned off the rain rule to Garden/,
	'the rain rule is named and the app it woke is spoken');
like($by{'weather/remove_rule'}{'speech'}->({ error => 'I could not find a weather rule for rain.' }),
	qr/could not turn off that rule: I could not find a weather rule/,
	'a missing rule is a spoken refusal');

like($by{'agents/stop_coding'}{'speech'}->({ ok => 1, run => 12 }),
	qr/coding agent is stopping after this step/, 'stopping the coding agent says so');
like($by{'agents/stop_coding'}{'speech'}->({ ok => 0, error => 'no such run' }),
	qr/could not stop the coding agent: no such run/, 'a missing run is spoken');

like($by{'security/approve_device'}{'speech'}->({ ok => 1, name => 'Pixel 8' }),
	qr/I approved Pixel 8\./, 'approving names the device');
like($by{'security/approve_device'}{'speech'}->({ ok => 0, error => 'expired' }),
	qr/could not approve that device: expired/, 'a failed approval is spoken');

like($by{'security/revoke_device'}{'speech'}->({ ok => 1, uuid => 'dev1', name => 'Old Phone' }),
	qr/I revoked Old Phone\./, 'revoking names the device');
like($by{'security/revoke_device'}{'speech'}->({ ok => 0, error => 'not found' }),
	qr/could not revoke that device: not found/, 'a failed revoke is spoken');

# ------------------------------------------------------------ the controllers
# A real Mojolicious controller so the route's own params and JSON are read.
my $fake_app;
my @kept;
sub fake_controller {
	my ($path, %query) = @_;
	$fake_app ||= Mojolicious->new(quiet => 1, secrets => [ 'test-secret' ]);
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	$tx->req->url->query(\%query);
	my $c = $fake_app->build_controller($tx);
	push @kept, $c, $tx;
	return $c;
}

# Phone: the person's name becomes the number the route stores.
{
	my @routed;
	local *subs::contact_for_name = sub { return '5551234567' };
	local *Manager::phone_route_set = sub {
		my ($number, $flow) = @_;
		push @routed, [ $number, $flow ];
		return { ok => 1, number => $number, flow => $flow, routes => { $number => $flow } };
	};
	local *Manager::phone_route_for = sub { return { flow => 'voicemail' } };

	my $c = fake_controller('/manager/phone/route',
		person => 'Casey', flow => 'voicemail', remoted => 'yes');
	Manager::action_24761($c);
	my $json = $c->tx->res->json || {};
	ok($json->{'ok'}, 'the phone route resolves a named caller');
	is(scalar @routed, 1, 'the route sets one number');
	is($routed[0][0], '5551234567', 'the resolved number is the one saved');
	is($routed[0][1], 'voicemail', 'and the flow is the one spoken');
	is($json->{'person'}, 'Casey', 'the answer names the person');
}

# Network: the saved profile's name becomes its kind and key.
{
	my @applied;
	local *subs::network_config = sub {
		return { profiles => {
			'wifi:office' => { kind => 'wifi', key => 'wifi:office', ssid => 'office' },
			'ethernet:eth0' => { kind => 'ethernet', key => 'ethernet:eth0', interface => 'eth0' },
		} };
	};
	local *subs::network_apply_saved = sub {
		my ($kind, $key) = @_;
		push @applied, [ $kind, $key ];
		return { ok => 1, kind => $kind, key => $key, ssid => 'office' };
	};

	my $c = fake_controller('/manager/network/apply', name => 'office wifi');
	Manager::action_7871($c);
	my $json = $c->tx->res->json || {};
	ok($json->{'ok'}, 'the network route joins the named saved profile');
	is(scalar @applied, 1, 'one saved profile is applied');
	is($applied[0][0], 'wifi', 'the saved kind is used');
	is($applied[0][1], 'wifi:office', 'and the saved key, not a spoken passphrase');

	my $miss = fake_controller('/manager/network/apply', name => 'nowhere');
	Manager::action_7871($miss);
	my $no = $miss->tx->res->json || {};
	ok(!$no->{'ok'}, 'an unknown network name is refused');
}

# Weather: the condition name becomes the saved rule's uuid.
{
	my @saved;
	local *subs::weather_automation_state = sub {
		return { rules => [
			{ uuid => 'r-rain', match => 'rain', app => 'garden', app_label => 'Garden' },
			{ uuid => 'r-wind', match => 'wind', app => 'awning', app_label => 'Awning' },
		] };
	};
	local *subs::weather_automation_save = sub {
		my ($rule, $scope) = @_;
		push @saved, { %{ $rule || {} } };
		return { rules => [ { uuid => 'r-wind', match => 'wind', app => 'awning' } ] };
	};

	my $c = fake_controller('/manager/weather/automation', name => 'rain', remove => 1);
	Manager::action_52016($c);
	my $json = $c->tx->res->json || {};
	ok(!$json->{'error'}, 'the weather route removes the named rule');
	is($saved[0]{'uuid'}, 'r-rain', 'the saved rule uuid is the rain rule');
	is($saved[0]{'remove'}, 1, 'and the save is a removal');
	is($json->{'removed'}{'match'}, 'rain', 'the answer carries the removed rule');

	my $miss = fake_controller('/manager/weather/automation', name => 'snow', remove => 1);
	Manager::action_52016($miss);
	my $no = $miss->tx->res->json || {};
	ok($no->{'error'}, 'a rule that does not exist is refused');
}

# Security: the waiting device and the paired device resolve by name.
{
	package FakeResult;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return [ @{ $_[0]->{'rows'} } ] }
	sub hash { return $_[0]->{'rows'}->[0] }
	package TestLog;
	sub info { }
	sub warn { }
	sub error { }
	package main;

	my @updates;
	local $Manager::log = bless {}, 'TestLog';
	local *Manager::security_action_open = sub { return 1 };
	local *Manager::security_initializer = sub { return { html => '<div>security</div>', signatorial => 'sig' } };
	local *subs::rightNow = sub { return 1766000000000 };
	local *subs::db_update = sub {
		my ($table, $data, $where) = @_;
		push @updates, [ $table, { %{ $data || {} } }, { %{ $where || {} } } ];
		return 1;
	};
	local *subs::db_delete = sub { return 1 };
	local *subs::db_query = sub { return FakeResult->new([]) };
	local *subs::house_key_share_revoke_device = sub { return 1 };

	my %rows = (
		people => [
			{ uuid => 'p-casey', name => 'Casey' },
		],
		device_requests => [
			{ uuid => 'req-pixel', name => 'Pixel 8', status => 'pending',
				server_time => 1766000000000 - 1000, kind => 'app',
				app_pubkey => 'app-key', device_uuid => 'dev-pixel' },
		],
		paired_devices => [
			{ uuid => 'dev-pixel', name => 'Pixel 8', status => 'active',
				person_uuid => 'p-casey' },
			{ uuid => 'dev-old', name => 'Old Phone', status => 'active',
				person_uuid => 'p-casey' },
		],
	);
	local *subs::db_select = sub {
		my ($table, $columns, $params) = @_;
		$params ||= {};
		my @out = grep {
			my $ok = 1;
			for my $k ( keys %{$params} ) {
				$ok = 0 unless defined $_->{$k} && $_->{$k} eq $params->{$k};
			}
			$ok;
		} @{ $rows{$table} || [] };
		return FakeResult->new(\@out);
	};

	my $c = fake_controller('/manager/security/device_request_decide',
		name => 'Pixel 8', decision => 'approve');
	$c->session(authentication => 'approved', privilege => 'citizen');
	Manager::action_38610($c);
	my $json = $c->tx->res->json || {};
	ok($json->{'ok'}, 'a waiting device is approved by its name');
	is($json->{'name'}, 'Pixel 8', 'the answer names the device');
	my ($approved) = grep { $_->[1]{'status'} eq 'approved' } @updates;
	ok($approved, 'the request is marked approved');

	@updates = ();
	my $r = fake_controller('/manager/security/device_revoke',
		person => 'Casey', device => 'old phone');
	$r->session(authentication => 'approved', privilege => 'citizen');
	Manager::action_38137($r);
	my $revoked = $r->tx->res->json || {};
	ok($revoked->{'ok'}, 'a paired device is revoked by person and device');
	is($revoked->{'uuid'}, 'dev-old', 'the old phone is the row revoked');
	is($revoked->{'name'}, 'Old Phone', 'the answer names the device');

	my $none = fake_controller('/manager/security/device_revoke',
		person => 'Nobody', device => 'phone');
	$none->session(authentication => 'approved', privilege => 'citizen');
	Manager::action_38137($none);
	my $no = $none->tx->res->json || {};
	ok(!$no->{'ok'}, 'an unknown person is refused');
}

done_testing();
