# tests-for: lib/JawnOS/Domain/Device.pm lib/JawnOS/Controller/manager_configure2.pm lib/JawnOS/Controller/manager_configure3.pm lib/JawnOS/Controller/manager_security.pm
# covers:    One device removal scrubs the roster (with a tombstone), its pairing
#            and house-key share, target maps, relay queue, terminal history,
#            presence and mirror entries, peer cache, pending requests and own
#            app ticket, while an unrelated device and a base64 card image that
#            happens to contain the id stay untouched.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

require(root() . '/lib/JawnOS/Domain/Device.pm');

package FakeRows;
sub new   { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return $_[0]->{'rows'} }

package main;

my $sig         = 'a' x 32;
my $phone_sig   = 'b' x 32;
my $tablet_uuid = 'VKUgSLR8BpNTy8r';
my $fqdn        = 'tablet.example';
my $ip          = '100.64.0.8';
my $paired      = 'paired-tablet';
my $phone_paired = 'paired-phone';
my $local_dev   = 'presence-local';
my $tablet_dev  = 'presence-tablet';
my $hub_rm      = 'hub-rm';

my %store = (
	remote_machines => [
		{
			uuid => $tablet_uuid, signatorial => $sig, hostname => 'Tablet',
			fqdn => $fqdn, ip => $ip, tailnet_ip => $ip, mac => 'aa:bb:cc:dd:ee:ff',
			server_time => '123', mirrors => encode_json([]),
		},
		{
			uuid => $hub_rm, signatorial => $phone_sig, hostname => 'hub',
			mirrors => encode_json([
				{ signatorial => $sig,       ip => $ip,          hostname => 'Tablet' },
				{ signatorial => $phone_sig, ip => '100.64.0.9', hostname => 'Phone' },
			]),
		},
	],
	paired_devices => [
		{ uuid => $paired,       name => 'Chrome - Android', agent => 'UA-tablet' },
		{ uuid => $phone_paired, name => 'Chrome - Android', agent => 'UA-phone' },
	],
	devices => [
		{
			uuid => $local_dev, hostname => 'dev',
			address => encode_json({ tailscale0 => { neigh => [
				{ signatorial => $sig,       ip => $ip,          name => 'Tablet' },
				{ signatorial => $phone_sig, ip => '100.64.0.9', name => 'Phone' },
			] } }),
		},
		{ uuid => $tablet_dev, hostname => 'Tablet', address => '{}' },
		{ uuid => 'presence-phone', hostname => 'Phone', address => '{}' },
	],
	settings => [
		{ uuid => 's-device-hosts', app => '__president', setting => 'device_hosts', device => 'all',
		  value => encode_json({ $sig => $fqdn, $phone_sig => 'phone.example' }) },
		{ uuid => 's-music', app => 'music', setting => 'mao', device => 'computer',
		  value => encode_json({ $fqdn => 'off', 'phone.example' => 'off' }) },
		{ uuid => 's-utility', app => '__president', setting => 'utility_controller', device => 'computer',
		  value => encode_json({ $tablet_uuid => { __settings => { last_change => 1 } }, 'phone-uuid' => { __settings => {} } }) },
		{ uuid => 's-relay', app => '__president', setting => 'remote_relay_queue', device => 'all',
		  value => encode_json([
			{ signatorial => $sig,       remote_uuid => $tablet_uuid, params => {} },
			{ signatorial => $phone_sig, remote_uuid => 'phone-uuid', params => {} },
		  ]) },
		{ uuid => 's-terminal', app => 'terminal', setting => 'log', device => 'computer',
		  value => encode_json([
			{ msg => "address directory: relayed $sig",       uuid => 'log-1' },
			{ msg => "address directory: relayed $phone_sig", uuid => 'log-2' },
		  ]) },
		{ uuid => 's-device-setting', app => 'terminal', setting => 'session', device => $tablet_uuid, value => '{}' },
		{ uuid => 's-cards', app => 'cards', setting => 'spread', device => 'computer',
		  value => encode_json([{ title => 'card', stream => 'data:image/png;base64,' . $sig }]) },
		{ uuid => 's-unrelated', app => 'music', setting => 'mao', device => 'computer',
		  value => encode_json({ 'phone.example' => 'off' }) },
	],
	cache => [
		{ uuid => "$sig:action:1",       subcontext => $sig,       data => '' },
		{ uuid => "$phone_sig:action:1", subcontext => $phone_sig, data => '' },
	],
);

my @requests = (
	{ uuid => 'req-tablet',        device_uuid => $paired, agent => 'UA-tablet', name => 'Chrome - Android' },
	{ uuid => 'req-tablet-denied', device_uuid => '',      agent => 'UA-tablet', name => 'Chrome - Android' },
	{ uuid => 'req-phone',         device_uuid => $phone_paired, agent => 'UA-phone', name => 'Chrome - Android' },
);

my @tickets = (
	{ uuid => 'tick-tablet', project => 'app-ticket', name => 'tablet', peer_signatorial => '' },
	{ uuid => 'tick-phone',  project => 'app-ticket', name => 'phone',  peer_signatorial => $phone_sig },
	{ uuid => 'tick-guest',  project => 'guest',      name => 'tablet', peer_signatorial => '' },
);

my (@updates, @deletes, @tombstones, @shares);
no warnings 'redefine';
local *subs::db_select = sub {
	my ($table, $cols, $where) = @_;
	my $rows = $store{$table} || [];
	if (ref $where eq 'HASH' && keys %$where) {
		$rows = [ grep {
			my $ok = 1;
			for my $k (keys %$where) {
				$ok = 0 if (($_->{$k} // '') ne ($where->{$k} // ''));
			}
			$ok;
		} @$rows ];
	}
	return FakeRows->new([ map { { %{$_} } } @$rows ]);
};
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	if ($sql =~ /from tickets/) {
		my %hit;
		for my $t (@tickets) {
			next unless ($t->{'project'} // '') eq 'app-ticket';
			if ($sql =~ /lower\(name\)/ && lc($t->{'name'} // '') eq ($args[1] // '')) {
				$hit{ $t->{'uuid'} } = 1;
			}
			if ($sql =~ /peer_signatorial/ && lc($t->{'peer_signatorial'} // '') eq ($args[1] // '')) {
				$hit{ $t->{'uuid'} } = 1;
			}
		}
		return FakeRows->new([ map { { uuid => $_ } } keys %hit ]);
	}
	if ($sql =~ /from device_requests/) {
		my %hit;
		for my $r (@requests) {
			if ($sql =~ /device_uuid/ && ($r->{'device_uuid'} // '') eq ($args[0] // '')) {
				$hit{ $r->{'uuid'} } = 1;
			}
			if ($sql =~ /agent = \? and name = \?/
				&& ($r->{'agent'} // '') eq ($args[0] // '')
				&& ($r->{'name'} // '') eq ($args[1] // '')) {
				$hit{ $r->{'uuid'} } = 1;
			}
		}
		return FakeRows->new([ map { { uuid => $_ } } keys %hit ]);
	}
	return FakeRows->new([]);
};
local *subs::db_update = sub { push @updates, [@_]; return 1 };
local *subs::db_delete = sub { push @deletes, [@_]; return 1 };
local *subs::deletion_registration = sub { push @tombstones, $_[0]; return 1 };
local *subs::house_key_share_revoke_device = sub { push @shares, $_[0]; return 1 };
local *subs::rightNow = sub { return 1_800_000_000_000 };
local *subs::log_writer = sub { return 1 };

my $res = subs::device_forget({
	signatorial => $sig,
	uuid        => $tablet_uuid,
	hostname    => 'Tablet',
	fqdn        => $fqdn,
	ips         => [$ip],
	paired_uuid => $paired,
	source      => 'test',
});

is($res->{'roster'}, 1, 'the roster row counts as removed');
is($res->{'paired'}, 1, 'the pairing counts as removed');
is($res->{'requests'}, 2, 'both request rows are removed');
is($res->{'tickets'}, 1, 'the device app ticket is removed');
is($res->{'settings'}, 5, 'the five synced maps/logs are scrubbed');
is($res->{'settings_device'}, 1, 'and the device-scoped setting is deleted');
is($res->{'presence'}, 1, 'the presence neighbour list is scrubbed');
is($res->{'presence_row'}, 1, 'the tablet own presence row is deleted');
is($res->{'mirrors'}, 1, 'the hub mirror list is scrubbed');
is($res->{'cache'}, 1, 'the peer cache row is deleted');

my %upd;
for my $u (@updates) {
	next unless $u->[0] eq 'settings';
	$upd{ $u->[2]->{'uuid'} } = decode_json($u->[1]->{'value'});
}
ok(exists $upd{'s-device-hosts'} && !exists $upd{'s-device-hosts'}->{$sig}, 'the name map drops the tablet');
ok(exists $upd{'s-device-hosts'}->{$phone_sig}, 'and keeps the phone');
ok(exists $upd{'s-music'} && !exists $upd{'s-music'}->{$fqdn}, 'the music map drops the tablet');
ok(exists $upd{'s-music'}->{'phone.example'}, 'and keeps the phone');
ok(exists $upd{'s-utility'} && !exists $upd{'s-utility'}->{$tablet_uuid}, 'the utility controller drops the tablet');
ok(exists $upd{'s-utility'}->{'phone-uuid'}, 'and keeps the phone');
my @relay = @{ $upd{'s-relay'} || [] };
ok(!(grep { ($_->{'signatorial'} // '') eq $sig } @relay), 'the relay queue drops the tablet messages');
ok((grep { ($_->{'signatorial'} // '') eq $phone_sig } @relay), 'and keeps the phone message');
my @logs = @{ $upd{'s-terminal'} || [] };
ok(!(grep { index(lc($_->{'msg'} // ''), $sig) >= 0 } @logs), 'the terminal history drops the tablet line');
ok((grep { index(lc($_->{'msg'} // ''), $phone_sig) >= 0 } @logs), 'and keeps the phone line');
ok(!exists $upd{'s-cards'}, 'a base64 card image is not rewritten');
ok(!exists $upd{'s-unrelated'}, 'an unrelated settings row is not touched');

my %del;
for my $d (@deletes) {
	my ($table, $where) = @$d;
	my $key = $where->{'uuid'} // $where->{'signatorial'} // '';
	$del{$table}{$key} = 1;
}
ok($del{'remote_machines'}{$sig}, 'the roster row is deleted');
ok($del{'paired_devices'}{$paired}, 'the pairing is deleted');
ok($del{'device_requests'}{'req-tablet'}, 'the approved request is deleted');
ok($del{'device_requests'}{'req-tablet-denied'}, 'the denied request is deleted');
ok(!$del{'device_requests'}{'req-phone'}, 'the phone request is kept');
ok($del{'tickets'}{'tick-tablet'}, 'the device app ticket is deleted');
ok(!$del{'tickets'}{'tick-phone'}, 'the phone ticket is kept');
ok(!$del{'tickets'}{'tick-guest'}, 'a guest pass is kept');
ok($del{'cache'}{"$sig:action:1"}, 'the tablet cache row is deleted');
ok(!$del{'cache'}{"$phone_sig:action:1"}, 'the phone cache row is kept');
ok($del{'devices'}{$tablet_dev}, 'the tablet own presence row is deleted');
ok(!$del{'devices'}{$local_dev}, 'the local presence row is kept');
ok($del{'settings'}{'s-device-setting'}, 'the device-scoped setting is deleted');
ok(!$del{'settings'}{'s-cards'}, 'the card image is not deleted');
ok((grep { $_->[0] eq 'security' && ($_->[1]->{'uuid'} // '') eq $paired } @deletes),
	'the padlock-device row is removed');
ok((grep { $_->[0] eq 'settings' && ($_->[1]->{'setting'} // '') eq 'padlock_device_time'
	&& ($_->[1]->{'device'} // '') eq $paired } @deletes),
	'and its padlock-time setting');
is_deeply(\@shares, [$paired], 'the house-key share is revoked for the pairing');

my ($dev_upd) = grep { $_->[0] eq 'devices' && ($_->[2]->{'uuid'} // '') eq $local_dev } @updates;
my $addr = $dev_upd ? decode_json($dev_upd->[1]->{'address'}) : {};
my $neigh = $addr->{'tailscale0'}->{'neigh'} || [];
ok(!(grep { ($_->{'signatorial'} // '') eq $sig } @$neigh), 'the local presence drops the tablet neighbour');
ok((grep { ($_->{'signatorial'} // '') eq $phone_sig } @$neigh), 'and keeps the phone neighbour');

my ($mir_upd) = grep { $_->[0] eq 'remote_machines' && ($_->[2]->{'uuid'} // '') eq $hub_rm } @updates;
my $mir = $mir_upd ? decode_json($mir_upd->[1]->{'mirrors'}) : [];
ok(!(grep { ($_->{'signatorial'} // '') eq $sig } @$mir), 'the hub mirror drops the tablet');
ok((grep { ($_->{'signatorial'} // '') eq $phone_sig } @$mir), 'and keeps the phone');

my %tomb;
for my $t (@tombstones) {
	$tomb{ $t->{'table'} }{ $t->{'uuid'} } = 1;
}
ok($tomb{'remote_machines'}{$tablet_uuid}, 'the roster tombstone is written');
ok($tomb{'paired_devices'}{$paired}, 'the pairing tombstone is written');
ok($tomb{'device_requests'}{'req-tablet'}, 'the request tombstone is written');
ok($tomb{'device_requests'}{'req-tablet-denied'}, 'the denied request tombstone is written');
ok($tomb{'tickets'}{'tick-tablet'}, 'the ticket tombstone is written');

done_testing();
