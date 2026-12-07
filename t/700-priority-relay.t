# tests-for: lib/JawnOS/Domain/Lan.pm lib/JawnOS/Domain/Remote.pm lib/JawnOS/Domain/Backup.pm
# covers:    The priority relay queue: a newer change to the same setting
#            replaces the queued copy, a priority item is held past the headless
#            thirty-minute/thirty-try bound, a per-peer drain leaves another
#            peer's items alone, and the high-sensitivity path list plus the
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

done_testing();
