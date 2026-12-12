# tests-for: lib/JawnOS/Domain/Remotes.pm lib/JawnOS/Stage/Remote.pm lib/JawnOS/Stage/Driver.pm
# covers:    The watch relay path. A watch paired to a phone cannot be dialled
#            on the LAN, so the sender tries this machine's own BLE bridge
#            first (the phone need not name itself, because a self row never
#            reaches remote_machine_lister), then posts one signed BLE relay
#            envelope to a named peer's /manager/ble/relay with the watch's
#            `ir` message; the Stage IR send passes the device's relay host
#            through, and a relay either bridge accepted is reported as sent
#            (via relay).

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json);
use Mojo::Collection;
use JawnOSTest;
use JawnOS::Stage::Remote ();

my $root = root();
require "$root/lib/JawnOS/Domain/Remotes.pm";

{
	package FakeRelayResult;
	sub new { return bless { body => '{"ok":1}' }, shift }
	sub is_success { return 1 }
	sub body { return $_[0]->{'body'} }
	sub result { return $_[0] }
}

{
	package FakeRelayUA;
	sub new { return bless { calls => [] }, shift }
	sub inactivity_timeout { return $_[0] }
	sub post {
		my ($self, $url, @rest) = @_;
		my %form;
		while (@rest >= 2) {
			my ($key, $value) = splice @rest, 0, 2;
			if ($key eq 'form' && ref $value eq 'HASH') { %form = %{$value}; }
			else { $form{$key} = $value; }
		}
		push @{ $self->{'calls'} }, { url => $url, form => \%form };
		return FakeRelayResult->new;
	}
}

# This machine may itself be the watch's homebase. remote_machine_lister()
# never carries a self row, so the phone that holds the watch's link must use
# its own bridge; relay_host need not name it.
{
	my @local;
	local *subs::ble_bridge_capable = sub { return 1 };
	local *subs::ble_relay_route = sub {
		my ($relay, $opts) = @_;
		push @local, { relay => $relay, opts => $opts };
		return 1;
	};
	local *subs::remote_machine_lister = sub { die 'the peer list must not be consulted' };
	my $sent = subs::remote_relay_send({ chip_id => '4929592', seq => '9000,4500,560' });
	is($sent, 1, 'the local bridge is a send');
	is(scalar @local, 1, 'the local bridge is asked once');
	is($local[0]{relay}{to}, '4929592', 'addressed to the watch chip');
	is($local[0]{relay}{message}{type}, 'ir', 'the inner message is an IR command');
	is($local[0]{relay}{message}{raw}, '9000,4500,560', 'with the captured sequence');
	is($local[0]{relay}{message}{khz}, 38, 'at 38 kHz');
	is_deeply($local[0]{opts}, { from_mesh => 1 }, 'delivered locally, never fanned out again');
}

# When this machine may not serve the chip, the same envelope goes to the peer.
{
	my $ua = FakeRelayUA->new;
	local *subs::ble_bridge_capable = sub { return 1 };
	local *subs::ble_relay_route = sub { return 0 };
	local *Manager::remote_machine_by_words = sub { return 'phone-uuid' };
	local *subs::remote_machine_lister = sub {
		return { uuid => 'phone-uuid', signatorial => 'phone-sig', hostname => 'Phone' };
	};
	local *subs::remote_useragent_maker = sub {
		return { ua => $ua, manager => 'https://phone.example' };
	};
	my $sent = subs::remote_relay_send({
		chip_id => '4929592', seq => '1,2,3', relay_host => 'Phone',
	});
	is($sent, 1, 'the peer accepts it after the local bridge declines');
	is(scalar @{ $ua->{'calls'} }, 1, 'the peer is asked once');
}

# A machine that cannot drive the bridge must not claim a send it cannot make.
{
	local *subs::ble_bridge_capable = sub { return 0 };
	local *subs::ble_relay_route = sub { die 'the local bridge must not be called' };
	my $sent = subs::remote_relay_send({ chip_id => '4929592', seq => '1,2,3' });
	is($sent, 0, 'no local bridge and no named host sends nothing');
}

# One relay to one peer, through the signed rail.
{
	my $ua = FakeRelayUA->new;
	local *subs::ble_bridge_capable = sub { return 0 };
	local *Manager::remote_machine_by_words = sub { return 'phone-uuid' };
	local *subs::remote_machine_lister = sub {
		return { uuid => 'phone-uuid', signatorial => 'phone-sig', hostname => 'Phone', ip => '100.64.0.9', port => 45545 };
	};
	local *subs::remote_useragent_maker = sub {
		return { ua => $ua, manager => 'https://phone.example' };
	};
	my $sent = subs::remote_relay_send({
		chip_id => '4929592', seq => '9000,4500,560', relay_host => 'Phone',
	});
	is($sent, 1, 'a relay the peer accepted is a send');
	is(scalar @{ $ua->{'calls'} }, 1, 'the peer is asked once');
	is($ua->{'calls'}[0]{'url'}, 'https://phone.example/manager/ble/relay',
		'the envelope goes to the BLE relay route');
	my $envelope = decode_json($ua->{'calls'}[0]{'form'}{'payload'} || '{}');
	is($envelope->{'type'}, 'relay', 'the envelope is a relay');
	is($envelope->{'to'}, '4929592', 'addressed to the watch chip');
	is($envelope->{'message'}{'type'}, 'ir', 'the inner message is an IR command');
	is($envelope->{'message'}{'raw'}, '9000,4500,560', 'with the captured sequence');
	is($envelope->{'message'}{'khz'}, 38, 'at 38 kHz');
}

# A list of relay hosts is tried in order; a name with no machine is skipped.
{
	my $ua = FakeRelayUA->new;
	local *subs::ble_bridge_capable = sub { return 0 };
	local *Manager::remote_machine_by_words = sub {
		my ($name) = @_;
		return lc($name) eq 'phone' ? 'phone-uuid' : '';
	};
	local *subs::remote_machine_lister = sub {
		return { uuid => 'phone-uuid', signatorial => 'phone-sig', hostname => 'Phone' };
	};
	local *subs::remote_useragent_maker = sub {
		return { ua => $ua, manager => 'https://phone.example' };
	};
	my $sent = subs::remote_relay_send({
		chip_id => '4929592', seq => '1,2,3', relay_host => 'Nope, Phone',
	});
	is($sent, 1, 'the second host answers after the first is unknown');
	is(scalar @{ $ua->{'calls'} }, 1, 'only the reachable peer is dialled');
}

# The Stage IR send puts the endpoint's relay host on the request.
{
	local *JawnOS::Stage::Remote::stage_ir_endpoint = sub {
		return {
			id => 'watch:test', source => 'watch', kind => 'blaster',
			configured => 1, edt => 'watch', chip_id => '4929592',
			address => '192.168.2.110', port => 3000, relay_host => 'Phone',
			pins => [2],
		};
	};
	my $captured;
	local *subs::remote_send = sub {
		$captured = shift;
		return { ok => 1, sent => 1, pin => 2, via => 'relay' };
	};
	my $result = JawnOS::Stage::Remote::stage_ir_send({
		endpoint => 'watch:test', name => 'Power',
	});
	ok($result->{'ok'}, 'the send succeeds');
	is($result->{'via'}, 'relay', 'and reports the relay road');
	is($captured->{'relay_host'}, 'Phone', 'the endpoint relay host is handed to the sender');
	is($captured->{'address'}, '192.168.2.110', 'the direct address is still offered first');
	is($captured->{'port'}, 3000, 'with its port');
	is($captured->{'chip_id'}, '4929592', 'and the watch chip id');
}

# The sender falls back to the relay when the direct HTTP road did not answer.
{
	my $relay_request;
	local *subs::remote_store_read = sub {
		return { Power => { seq => '9000,4500,560', pin => 2 } };
	};
	local *subs::remote_send_http = sub { return 0 };
	local *subs::remote_relay_send = sub {
		$relay_request = shift;
		return 1;
	};
	my $result = subs::remote_send({
		edt => 'watch', chip_id => '4929592', name => 'Power',
		address => '192.168.2.110', port => 3000, relay_host => 'Phone',
	});
	ok($result->{'sent'}, 'the relay fallback reports a send');
	is($result->{'via'}, 'relay', 'and names the relay road');
	is($relay_request->{'relay_host'}, 'Phone', 'the named peer is used');
	is($relay_request->{'chip_id'}, '4929592', 'the watch chip id rides along');
	is($relay_request->{'seq'}, '9000,4500,560', 'and the stored sequence');
}

# A worker that has not yet loaded the lazy Manager part must still relay. The
# old guard asked `defined &Manager::remote_machine_by_words`, which is false
# until a call has autoloaded that part, so the relay was skipped silently.
{
	my $ua = FakeRelayUA->new;
	local *subs::ble_bridge_capable = sub { return 0 };
	local *Manager::remote_machine_by_words;
	local *subs::remote_machine_lister = sub {
		return { uuid => 'laptop-uuid', signatorial => 'laptop-sig', hostname => 'Laptop', ip => '100.64.0.3', port => 45545 };
	};
	local *subs::remote_useragent_maker = sub {
		return { ua => $ua, manager => 'https://laptop.example' };
	};
	my $sent = subs::remote_relay_send({
		chip_id => '4929592', seq => '9000,4500,560', relay_host => 'Laptop',
	});
	is($sent, 1, 'a relay runs before the Manager name helper has been loaded');
	is(scalar @{ $ua->{'calls'} }, 1, 'the host is matched from the peer list');
	is($ua->{'calls'}[0]{'url'}, 'https://laptop.example/manager/ble/relay',
		'and the envelope goes to the BLE relay route');
}

# A live lister answers a Mojo::Collection (a blessed arrayref), not a plain
# ARRAY; the fallback must read it as a list all the same.
{
	my $ua = FakeRelayUA->new;
	local *subs::ble_bridge_capable = sub { return 0 };
	local *Manager::remote_machine_by_words;
	local *subs::remote_machine_lister = sub {
		my ($data) = @_;
		my $row = {
			uuid => 'laptop-uuid', signatorial => 'laptop-sig',
			hostname => 'Laptop', ip => '100.64.0.3', port => 45545,
		};
		return $row if ref $data eq 'HASH' && $data->{'limit'};
		return Mojo::Collection->new($row);
	};
	local *subs::remote_useragent_maker = sub {
		return { ua => $ua, manager => 'https://laptop.example' };
	};
	my $sent = subs::remote_relay_send({
		chip_id => '4929592', seq => '1,2,3', relay_host => 'Laptop',
	});
	is($sent, 1, 'the fallback matches a host from a Mojo::Collection');
	is(scalar @{ $ua->{'calls'} }, 1, 'and dials it once');
}

my $remotes = read_file("$root/lib/JawnOS/Domain/Remotes.pm");
like($remotes, qr/sub remote_relay_send/, 'the sender defines the peer relay');
like($remotes, qr/if \(!\$sent && defined \$data->\{'relay_host'\}/,
	'it tries the relay only after the direct road did not answer');

# A sequence the caller already built (the Learn search) replays through the
# same roads without a store row.
{
	local *subs::device_ws_write_frame = sub { return 1 };
	local *subs::remote_send_http = sub { return 1 };
	my $sent = subs::remote_send_seq({
		edt => 'watch', chip_id => 'w1', pin => 2, seq => '9000,4500,560',
		name => 'candidate', address => '192.168.1.9', port => 3000,
	});
	is($sent->{'ok'}, 1, 'a built sequence sends without a store row');
	is($sent->{'sent'}, 1, 'and reports delivery');
	is($sent->{'via'}, 'http', 'on the target road');
	is($sent->{'pin'}, 2, 'with the pin');
	is($sent->{'name'}, 'candidate', 'and the candidate name');
}
{
	local *subs::remote_send_http = sub { return 0 };
	local *subs::remote_relay_send = sub { return 1 };
	my $sent = subs::remote_send_seq({
		edt => 'watch', chip_id => 'w1', pin => 2, seq => '9000,4500,560',
		address => '192.168.1.9', port => 3000, relay_host => 'Phone',
	});
	is($sent->{'via'}, 'relay', 'a built sequence falls back to the relay');
}

done_testing();
