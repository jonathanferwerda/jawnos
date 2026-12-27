#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Lan.pm lib/JawnOS/Domain/Remote.pm lib/JawnOS/Domain/Backup.pm
# covers:    The priority relay queue: a newer change to the same setting
#            replaces the queued copy, a priority item is held past the headless
#            thirty-minute/thirty-try bound, a per-peer drain leaves another
#            peer's items alone, a stale silence replay is retired instead of
#            re-muting the peer, and the high-sensitivity path list plus the
#            availability drains are wired where a returning peer is noticed.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Message::Request;
use JawnOSTest;

# Load the real queue definitions before the local stubs replace their
# dependencies (a module compiled inside the stub scope would replace them).
subs::preload('remote_relay_queue_push');
subs::preload('remote_relay_queue_run');
subs::preload('stale_action_ms');

my %store;
my $now = 1_800_000_000_000;
my $relay_result;

{
	package FakeQueueDb;
	sub new { return bless { rows => $_[1] }, $_[0] }
	sub rows { return $_[0]->{'rows'} }
	sub hashes { return $_[0]->{'rows'} }
	sub hash { return $_[0]->{'rows'}->[0] }
}

sub queue {
	my $raw = $store{'remote_relay_queue'};
	return [] unless defined $raw && length $raw;
	my $q = eval { decode_json $raw };
	return ref $q eq 'ARRAY' ? $q : [];
}

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $store{ $a->{'setting'} }; };
	local *subs::setting_setter  = sub { my ($a) = @_; $store{ $a->{'setting'} } = $a->{'value'}; return 1; };
	local *subs::rightNow        = sub { return $now; };
	local *subs::device_setter   = sub { return 'computer'; };
	local *subs::db_query        = sub {
		my ($sql, @args) = @_;
		return FakeQueueDb->new([ { signatorial => $args[0] } ])
			if defined $sql && $sql =~ /select signatorial from remote_machines/;
		return FakeQueueDb->new([]);
	};
	local *subs::db_update       = sub { return 1; };
	local *subs::db_delete       = sub { return 1; };

	# --- a newer change to the same setting replaces the queued copy ----------
	subs::remote_relay_queue_push({
		path => '/manager/phone/route', remote_uuid => 'uuid-a', signatorial => 'sig-a',
		key => 'phone/ivr_routes|123', params => { number => '123', flow => 'ivr' },
		expect_json => 1, priority => 1,
	});
	subs::remote_relay_queue_push({
		path => '/manager/phone/route', remote_uuid => 'uuid-a', signatorial => 'sig-a',
		key => 'phone/ivr_routes|123', params => { number => '123', flow => 'ring' },
		expect_json => 1, priority => 1,
	});
	my $q = queue();
	is(scalar @{$q}, 1, 'a second change to the same setting replaces the queued copy');
	is($q->[0]->{'params'}->{'flow'}, 'ring', 'and the queued copy carries the newer value');

	subs::remote_relay_queue_push({
		path => '/manager/phone/route', remote_uuid => 'uuid-a', signatorial => 'sig-a',
		key => 'phone/ivr_routes|456', params => { number => '456', flow => 'voicemail' },
		expect_json => 1, priority => 1,
	});
	is(scalar @{queue()}, 2, 'a different number is a different setting and is kept');

	subs::remote_relay_queue_push({
		path => '/manager/phone/route', remote_uuid => 'uuid-b', signatorial => 'sig-b',
		key => 'phone/ivr_routes|123', params => { number => '123', flow => 'reject' },
		expect_json => 1, priority => 1,
	});
	is(scalar @{queue()}, 3, 'the same key for another machine is kept');

	# --- priority is held past the headless bound -----------------------------
	$store{'remote_relay_queue'} = encode_json([]);
	subs::remote_relay_queue_push({
		path => '/manager/silence/peer', remote_uuid => 'uuid-a', signatorial => 'sig-a',
		key => 'silence', params => {}, expect_json => 1, priority => 1,
		attempts => 99, expires => $now + 60_000,
	});
	subs::remote_relay_queue_push({
		path => '/manager/reset', remote_uuid => 'uuid-a', signatorial => 'sig-a',
		key => 'headless', params => {}, expect_json => 1,
		attempts => 99, expires => $now + 60_000,
	});
	$relay_result = undef; # no peer answered
	local *subs::relay_headless = sub { return $relay_result; };
	subs::remote_relay_queue_run();
	$q = queue();
	is(scalar @{$q}, 1, 'an undelivered headless item past thirty tries is dropped');
	is($q->[0]->{'key'}, 'silence', 'while the priority item is held for the peer');
	is($q->[0]->{'attempts'}, 100, 'and its attempt count still moves');

	# --- a per-peer drain leaves another peer's items alone -------------------
	$store{'remote_relay_queue'} = encode_json([]);
	subs::remote_relay_queue_push({
		path => '/manager/silence/peer', remote_uuid => 'uuid-a', signatorial => 'sig-a',
		key => 'a', params => {}, expect_json => 1, priority => 1,
	});
	subs::remote_relay_queue_push({
		path => '/manager/silence/peer', remote_uuid => 'uuid-b', signatorial => 'sig-b',
		key => 'b', params => {}, expect_json => 1, priority => 1,
	});
	$relay_result = '{"ok":1}';
	is(subs::remote_relay_queue_run({ only_uuid => 'uuid-a' }), 1,
		'a drain for one peer delivers its item');
	$q = queue();
	is(scalar @{$q}, 1, 'and leaves the other peer in the queue');
	is($q->[0]->{'remote_uuid'}, 'uuid-b', 'the untouched item is the other peer');

	is(subs::remote_relay_queue_run({ only_signatorial => 'sig-b' }), 1,
		'a drain by signatorial delivers the named machine');
	is(scalar @{queue()}, 0, 'and the queue is empty');

	# --- a stale silence replay is retired; a fresh one is delivered ----------
	{
		my $asked = 0;
		local *subs::relay_headless = sub { $asked++; return '{"ok":1}' };
		$store{'remote_relay_queue'} = encode_json([]);
		subs::remote_relay_queue_push({
			path => '/manager/silence/peer', remote_uuid => 'uuid-a', signatorial => 'sig-a',
			key => '__president/silence_state', params => { active => 1 },
			expect_json => 1, priority => 1,
			server_time => $now - 16 * 60 * 1000,
		});
		is(subs::remote_relay_queue_run(), 0,
			'a silence replay older than the press window is not delivered');
		is($asked, 0, 'and the peer is never asked');
		is(scalar @{queue()}, 0, 'the stale replay is retired from the queue');

		$store{'remote_relay_queue'} = encode_json([]);
		subs::remote_relay_queue_push({
			path => '/manager/silence/peer', remote_uuid => 'uuid-a', signatorial => 'sig-a',
			key => '__president/silence_state', params => { active => 1 },
			expect_json => 1, priority => 1,
			server_time => $now - 60 * 1000,
		});
		is(subs::remote_relay_queue_run(), 1, 'a fresh silence message is still delivered');
		is($asked, 1, 'through the relay');
		is(scalar @{queue()}, 0, 'and leaves the queue');

		# A stale movement reset is a replay too; a fresh one still delivers.
		$asked = 0;
		$store{'remote_relay_queue'} = encode_json([]);
		subs::remote_relay_queue_push({
			path => '/manager/reset', remote_uuid => 'uuid-a', signatorial => 'a' x 32,
			key => 'music/stop|stale', params => { app => 'music', type => 'stop' },
			expect_json => 1, priority => 1,
			server_time => $now - 16 * 60 * 1000,
		});
		is(subs::remote_relay_queue_run(), 0,
			'a movement reset older than the press window is not delivered');
		is($asked, 0, 'and the peer is never asked');
		is(scalar @{queue()}, 0, 'the stale movement is retired from the queue');

		$asked = 0;
		$store{'remote_relay_queue'} = encode_json([]);
		subs::remote_relay_queue_push({
			path => '/manager/reset', remote_uuid => 'uuid-a', signatorial => 'a' x 32,
			key => 'music/stop|fresh', params => { app => 'music', type => 'stop' },
			expect_json => 1, priority => 1,
			server_time => $now - 60 * 1000,
		});
		is(subs::remote_relay_queue_run(), 1, 'a fresh movement reset is still delivered');
		is($asked, 1, 'through the relay');
		is(scalar @{queue()}, 0, 'and leaves the queue');
	}
}

# --- a queued GET keeps its params on the query -----------------------------
subs::preload('relay_headless');
{
	my $captured;
	my $req = Mojo::Message::Request->new;
	{
		package FakeHeadlessController;
		sub req { return $_[0]->{'req'} }
	}
	my $fake = bless { req => $req }, 'FakeHeadlessController';
	no warnings 'redefine';
	local *subs::controller_builder = sub { return $fake };
	local *subs::remote_relay_request = sub { my ($c) = @_; $captured = $c->req; return '{"ok":1}' };
	my $result = subs::relay_headless({
		path => '/manager/security/padlock_open_peer',
		method => 'get',
		params => { target => 'screen-1', mode => 'locker' },
		remote_uuid => 'uuid-a',
	});
	is($result, '{"ok":1}', 'the GET relay ran');
	is($captured->method, 'GET', 'a queued GET stays a GET');
	like($captured->url->query->to_string, qr/target=screen-1/, 'its params ride the query');
	like($captured->url->query->to_string, qr/remote_uuid=uuid-a/, 'including the target');
	is($captured->body ? $captured->body->to_string : '', '', 'and it carries no form body');
}

# --- a spoke hands an undeliverable priority item to the hub --------------
{
	my $hub;
	{
		package FakeHubUA;
		sub new { return bless { posted => [] }, $_[0] }
		sub inactivity_timeout { return $_[0] }
		sub request_timeout { return $_[0] }
		sub post {
			my ($self, $url, $how, $form) = @_;
			push @{$self->{'posted'}}, { url => $url, form => { %{$form || {}} } };
			return FakeHubTx->new;
		}
		package FakeHubTx;
		sub new { return bless {}, $_[0] }
		sub result { return FakeHubRes->new }
		package FakeHubRes;
		sub new { return bless {}, $_[0] }
		sub is_success { return 1 }
		sub body { return '{"ok":1}' }
	}
	$hub = FakeHubUA->new;
	{
		no warnings 'redefine';
		local *subs::setting_grabber = sub {
			my ($a) = @_;
			return $store{'remote_relay_queue'} if $a->{'setting'} eq 'remote_relay_queue';
			return 'hub-sig' if $a->{'setting'} eq 'sync_hub';
			return undef;
		};
		local *subs::setting_setter  = sub { my ($a) = @_; $store{ $a->{'setting'} } = $a->{'value'}; return 1; };
		local *subs::rightNow        = sub { return $now; };
		local *subs::device_setter   = sub { return 'computer'; };
		local *subs::signatorial_designer = sub { return 'spoke-sig'; };
		local *subs::db_select       = sub { return FakeQueueDb->new([ { signatorial => 'hub-sig', uuid => 'hub-uuid', device => 'server', connection => 'active', manager => 'https://hub:45545' } ]) };
		local *subs::db_query        = sub { return FakeQueueDb->new([]) };
		local *subs::db_update       = sub { return 1 };
		local *subs::db_delete       = sub { return 1 };
		local *subs::remote_useragent_maker = sub { return { ua => $hub, manager => 'https://hub:45545' } };
		local *subs::relay_headless  = sub { return undef };
		local *subs::log_writer      = sub { return 1 };
		$store{'remote_relay_queue'} = encode_json([]);
		subs::remote_relay_queue_push({
			path => '/manager/silence/peer', remote_uuid => 'uuid-a', signatorial => 'sig-a',
			key => 'silence', params => {}, expect_json => 1, priority => 1,
		});
		is(subs::remote_relay_queue_run(), 0, 'the spoke delivers nothing directly');
		is(scalar @{$hub->{'posted'}}, 1, 'the hub is asked to hold the item');
		like($hub->{'posted'}[0]->{'url'}, qr{/manager/relay/hold$}, 'on the hold route');
		my $item = decode_json($hub->{'posted'}[0]->{'form'}->{'item'});
		is($item->{'key'}, 'silence', 'the held item names the setting');
		is($item->{'remote_uuid'}, 'uuid-a', 'and the device');
		is(scalar @{queue()}, 0, 'the origin drops its copy once the hub confirms');
	}
}

# --- the gate, greeting and hold peer routes --------------------------------
{
	my @seen;
	{
		package FakePeerController;
		sub new { return bless { params => $_[1] || {}, out => undef, status => undef }, $_[0] }
		sub param { return $_[0]->{'params'}->{$_[1]} }
		sub render { my ($s, %a) = @_; $s->{'out'} = $a{'json'}; return 1 }
		sub rendered { my ($s, $code) = @_; $s->{'status'} = $code; return 1 }
	}
	{
		no warnings 'redefine';
		local *subs::db_select = sub {
			my ($table) = @_;
			return FakeQueueDb->new([]) if ($table // '') eq 'security';
			return FakeQueueDb->new([ { signatorial => 'peer-sig', pubkey => 'key' } ]);
		};
		local *subs::peer_verify = sub { return 1 };
		local *subs::peer_allows = sub { return 1 };
		local *subs::rightNow    = sub { return $now };
		local *subs::db_insert   = sub { push @seen, [ 'insert', $_[0] ]; return 1 };
		local *subs::db_delete   = sub { push @seen, [ 'delete', $_[0] ]; return 1 };
		local *subs::db_query    = sub { return FakeQueueDb->new([]) };
		local *subs::setting_grabber = sub { return undef };
		local *subs::setting_setter  = sub { push @seen, [ 'set', $_[0]->{'setting'}, $_[0]->{'value'} ]; return 1 };
		local *subs::random_string_creator = sub { return 'x' x 30 };
		local *Websocket::send = sub { return 1 };

		my $sec_ctl = root() . '/lib/JawnOS/Controller/manager_security.pm';
		require $sec_ctl;
		my $gate = FakePeerController->new({ signatorial => 'peer-sig', on => 1 });
		Manager::action_38713($gate);
		is($gate->{'out'}{'ok'}, 1, 'the gate peer applies on');
		is($gate->{'out'}{'on'}, 1, 'and answers on');
		ok(scalar(grep { $_->[0] eq 'insert' && $_->[1] eq 'security' } @seen),
			'a fresh gate gets its padlock row');

		my $phone_ctl = root() . '/lib/JawnOS/Controller/manager_phone.pm';
		require $phone_ctl;
		my $greet = FakePeerController->new({ signatorial => 'peer-sig', away => 1, path => '/media/greet.wav' });
		Manager::action_24766($greet);
		is($greet->{'out'}{'ok'}, 1, 'the greeting peer applies');
		ok(scalar(grep { $_->[0] eq 'set' && $_->[1] eq 'ivr_away_greeting_file' && $_->[2] eq '/media/greet.wav' } @seen),
			'and writes the away greeting path');

		local *subs::remote_relay_queue_push = sub { push @seen, [ 'queue', $_[0] ]; return 1 };
		my $misc_ctl = root() . '/lib/JawnOS/Controller/manager_misc13.pm';
		require $misc_ctl;
		my $hold = FakePeerController->new({
			signatorial => 'peer-sig',
			item => encode_json({ path => '/manager/silence/peer', remote_uuid => 'device-uuid', key => 'silence', params => {} }),
		});
		Manager::action_45122($hold);
		is($hold->{'out'}{'ok'}, 1, 'the hub takes a held item');
		my ($queued) = grep { $_->[0] eq 'queue' } @seen;
		is($queued->[1]{'held'}, 1, 'and flags it so it is not handed on again');
		is($queued->[1]{'held_by'}, 'peer-sig', 'naming the machine that handed it over');
	}
}

# --- the curated list and the availability drains are wired ------------------
my $gb = read_file(root() . '/perl/gb/01_state_and_defaults.pl');
my ($list) = $gb =~ /our %priority_relay_paths = \((.*?)\n\);/s;
ok(defined $list, 'the high-sensitivity path list exists');
foreach my $path (qw(
	/manager/appointment/autostop
	/manager/phone/ivr
	/manager/phone/route
	/manager/silence/peer
	/manager/configure/me_setting
	/manager/clock/alarm
)) {
	like($list, qr{\Q$path\E}, "the list names $path");
}

my $remote = read_file(root() . '/lib/JawnOS/Domain/Remote.pm');
like($remote, qr/priority_relay_paths/, 'the relay consults the priority list');
like($remote, qr/priority => 1/, 'and queues the item as a priority');
like($remote, qr/expect_json => 1/, 'with a JSON answer required for the ack');

foreach my $probe (
	[ 'lib/JawnOS/Manager/Part36.pm'            => 'the reconnect pass' ],
	[ 'lib/JawnOS/Controller/manager_misc4.pm'  => 'the tunnel enrolment' ],
	[ 'lib/JawnOS/Controller/manager_misc13.pm' => 'the wake announcement' ],
	[ 'perl/jobs.pl'                            => 'the LAN mesh wake' ],
	[ 'perl/AddressDirectory.pl'                => 'the address report fan-out' ],
) {
	my ($file, $what) = @{$probe};
	like(read_file(root() . '/' . $file), qr/remote_relay_queue_run/, "$what drains the priority queue");
}

like(read_file(root() . '/lib/JawnOS/Domain/Clock2.pm'), qr/remote_relay_queue_push/,
	'a failed alarm push is held for the machine that was away');
like(read_file(root() . '/lib/JawnOS/Controller/manager_configure5.pm'), qr/remote_relay_request/,
	'home plate settings relay to the peers');
like(read_file(root() . '/lib/JawnOS/Controller/manager_sound.pm'), qr/remote_relay_request/,
	'the sound level relays to the peers');

like(read_file(root() . '/lib/JawnOS/Routes/manager_misc13.pm'), qr{/manager/relay/hold},
	'the hub-hold route exists');
like(read_file(root() . '/lib/JawnOS/Routes/manager_security.pm'), qr{/manager/security/gate_peer},
	'the gate peer route exists');
like(read_file(root() . '/lib/JawnOS/Routes/manager_phone.pm'), qr{/manager/phone/greeting_peer},
	'the greeting peer route exists');
like($list, qr{/manager/security/gate_peer}, 'the list names the gate peer');
like($list, qr{/manager/phone/greeting_peer}, 'the list names the greeting peer');
foreach my $file (qw(lib/JawnOS/AuthPolicy.pm lib/JawnOS/Manager/Part31.pm)) {
	my $src = read_file(root() . '/' . $file);
	like($src, qr{/manager/relay/hold}, "$file admits the hold route");
	like($src, qr{/manager/security/gate_peer}, "$file admits the gate peer");
	like($src, qr{/manager/phone/greeting_peer}, "$file admits the greeting peer");
}
like(read_file(root() . '/lib/JawnOS/Controller/manager_security.pm'),
	qr{url => '/manager/security/gate_peer'}, 'the gate actions relay the peer route');
like(read_file(root() . '/lib/JawnOS/Controller/manager_phone.pm'),
	qr{url => '/manager/phone/greeting_peer'}, 'the greeting action relays the peer route');
like(read_file(root() . '/lib/JawnOS/Domain/Remote.pm'),
	qr/my \$line = 'relay: ' \. \$peer \. ' ' \. \$path[\s\S]{0,800}peer_retry_failed\(\$rsig\)/,
	'a relay that reaches no route holds the peer off');
like(read_file(root() . '/lib/JawnOS/Domain/Remote.pm'),
	qr/certificate verify failed[\s\S]{0,600}insecure\(1\)/,
	'a certificate failure retries the route on the signed rail');

done_testing();
