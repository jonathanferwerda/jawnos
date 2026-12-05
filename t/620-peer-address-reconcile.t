# tests-for: lib/JawnOS/Domain/House.pm
# covers:    A verified LAN beacon proves the address it arrived on is live; when
#            the stored top-level manager still names a different literal, the hub
#            keeps dialling a dead host (peer_lan_address is undef on a server).
#            The beacon path reconciles ip/manager/port to that address while a
#            tunnel row, a hostname manager, and the network map stay untouched.

use strict;
use warnings;
no warnings 'once';   # the local *subs:: stubs below are each named once

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

# The domain layer is lazy: load the real definition before any local *subs::
# stub below, or the module load would replace the stub mid-test.
subs::preload('lan_presence_accept');

{
	package FakeRows;
	sub new    { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
}

# Drive one signed beacon through lan_presence_accept and return the row update
# it wrote. Every dependency the accept path reaches is stubbed; the point under
# test is the top-level ip/manager/port reconciliation.
sub run_beacon {
	my ($row, $peer_ip) = @_;
	my $now = 1_700_000_000_000;
	my $captured;

	local *subs::signatorial_designer       = sub { return 'me-sign' };
	local *subs::lan_presence_network       = sub { return [ { nic => 'wlan0', ip => '192.168.1.50' } ] };
	local *subs::same_net_test              = sub { return 'yes' };
	local *subs::rightNow                   = sub { return $now };
	local *subs::db_select                  = sub {
		is $_[0], 'remote_machines', 'the beacon reads the peer row';
		return FakeRows->new([ { %{$row} } ]);
	};
	local *subs::lan_presence_verify        = sub { return 1 };
	local *subs::peer_address_answers       = sub { return 1 };
	local *subs::peer_stable_ip             = sub { return { ip => $row->{'ip'}, changed => 0 } };
	local *subs::peer_address_rank          = sub { return 2 };
	local *subs::peer_stable_gadget         = sub { return 0 };
	local *subs::device_hostname_better     = sub { return '' };
	local *subs::tailnet_address            = sub { return '' };
	local *subs::lan_presence_note_device   = sub { return 0 };
	local *subs::lan_presence_reply          = sub { return 1 };
	local *subs::lan_presence_wake           = sub { return 1 };
	local *subs::db_update                  = sub {
		my ($table, $update) = @_;
		is $table, 'remote_machines', 'the beacon updates the peer row';
		$captured = { %{$update} };
		return 1;
	};

	# The dedupe caches are package state: clear them so each beacon is fresh.
	%subs::lan_presence_fingerprint = ();
	%subs::lan_presence_last_at     = ();

	my $msg = {
		type        => 'jawnos-lan',
		signatorial => 'peer-sign',
		ts          => CORE::time(),
		port        => 45545,
		nics        => 'wlan0|' . $peer_ip . '|aa:bb:cc:dd:ee:ff',
		hostname    => 'Phone',
		device      => 'mobile',
		version     => '',
	};
	subs::lan_presence_accept($msg, $peer_ip);
	return $captured || {};
}

# A stale literal manager - the tablet's dead tailnet route - is replaced by the
# LAN address the verified beacon actually arrived on.
{
	my $row = {
		uuid        => 'rm-tablet',
		signatorial => 'peer-sign',
		ip          => '192.168.1.103',
		port        => 45545,
		tunnel      => 'no',
		manager     => 'https://100.64.0.8:45545',
		network     => '{}',
		connection  => 'active',
		status      => 'connected',
	};
	my $update = run_beacon($row, '192.168.1.106');
	is $update->{'ip'}, '192.168.1.106', 'a live beacon rewrites a stale literal ip';
	is $update->{'manager'}, 'https://192.168.1.106:45545', 'and the manager to the address it arrived on';
	is $update->{'port'}, 45545, 'and the port';
}

# A tunnel row's loopback belongs to the hub; a beacon from the LAN must not
# move it.
{
	my $row = {
		uuid        => 'rm-tunnel',
		signatorial => 'peer-sign',
		ip          => '127.0.0.1',
		port        => 45551,
		tunnel      => 'yes',
		manager     => 'https://127.0.0.1:45551',
		network     => '{}',
		connection  => 'active',
		status      => 'connected',
	};
	my $update = run_beacon($row, '192.168.1.106');
	ok !exists $update->{'manager'}, 'a tunnel row is never moved off its route';
	ok !exists $update->{'ip'}, 'and its ip is left alone';
}

# A hostname manager is a route that follows the machine; never replace it with
# an address.
{
	my $row = {
		uuid        => 'rm-name',
		signatorial => 'peer-sign',
		ip          => '192.168.1.103',
		port        => 45545,
		tunnel      => 'no',
		manager     => 'https://phone.tailnet.ts.net:45545',
		network     => '{}',
		connection  => 'active',
		status      => 'connected',
	};
	my $update = run_beacon($row, '192.168.1.106');
	ok !exists $update->{'manager'}, 'a hostname manager is left alone';
	ok !exists $update->{'ip'}, 'and the ip is not rewritten for it';
}

done_testing();
