# tests-for: lib/JawnOS/Domain/House.pm perl/AddressDirectory.pl
# covers:    one stable `ip` per peer. An observation (a beacon or an incoming
#            address-directory record) never moves it; it moves only after the
#            stored address has failed enough spaced probes and a candidate
#            answers. Covers the hysteresis table, the gadget rule, and the
#            incoming row sync that used to overwrite `ip` with the hub's view.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use Mojo::JSON qw(decode_json encode_json);

# The address reporter is lazy: load the real definition before a local stub.
subs::preload(qw(network_interface_reporter peer_live_manager lan_presence_reply lan_presence_wake));

my $root = root();
my $loaded = do "$root/perl/AddressDirectory.pl";
is($@, '', 'AddressDirectory.pl compiles');
ok($loaded, 'AddressDirectory.pl loads');

# --- the hysteresis table ---------------------------------------------------
# Each row is [name, row, observations, probe(host), want_changed, want_ip].
# The calls use an explicit clock and a test-owned state hash, so no cache or
# network is touched. `now` advances by 30 s (past the 20 s window) each call.
sub run_observations {
	my ($row, $seen_seq, $probe, $per) = @_;
	$per ||= 30;
	my $state = {};
	my $current = { %{$row} };   # the writer persists a rewrite between calls
	my (@out, $now);
	for my $i (0 .. $#$seen_seq) {
		$now = 1000 + $i * $per;
		my $result = subs::peer_stable_ip($current, {
			seen  => $seen_seq->[$i],
			now   => $now,
			probe => $probe,
			state => $state,
		});
		$current->{'ip'} = $result->{'ip'} if $result->{'changed'};
		push @out, $result;
	}
	return (\@out, $state);
}

my $lan     = '192.168.1.147';
my $tailnet = '100.64.0.1';
my $base = {
	signatorial => 'peer-sig',
	ip          => $lan,
	tailnet_ip  => $tailnet,
	fqdn        => 'table.example',
	port        => 45545,
	tunnel      => 'no',
};

my @hysteresis = (
	# [name, row, observations, probe, want_changed_indexes, want_final_ip]
	[
		'two alternating sources keep the stored address',
		$base,
		[ $lan, $tailnet, $lan, $tailnet ],
		sub { return 1 },                 # the stored LAN address always answers
		[],
		$lan,
	],
	[
		'the stored address answering beats another observation',
		$base,
		[ $tailnet, $tailnet ],
		sub { return 1 },
		[],
		$lan,
	],
	[
		'three spaced failures and a candidate that answers rewrite once',
		$base,
		[ $tailnet, $tailnet, $tailnet, $tailnet ],
		sub { return $_[0] eq $tailnet ? 1 : 0 },
		[2],
		$tailnet,
	],
	[
		'a gadget observation never becomes the stable address',
		$base,
		[ '192.168.7.2' ],
		sub { return 1 },
		[],
		$lan,
	],
	[
		'an fqdn observation never changes a literal ip',
		$base,
		[ 'table.example' ],
		sub { return 1 },
		[],
		$lan,
	],
	[
		'a dead LAN with only the fqdn answering keeps the literal',
		{ %{$base}, tailnet_ip => '', network => '' },
		[ 'table.example', 'table.example', 'table.example' ],
		sub { return $_[0] eq 'table.example' ? 1 : 0 },
		[],
		$lan,
	],
	[
		'a dead LAN and a live tailnet move ip to the tailnet literal',
		$base,
		[ 'table.example', 'table.example', 'table.example' ],
		sub { return $_[0] eq $tailnet ? 1 : 0 },
		[2],
		$tailnet,
	],
	[
		'a name already in ip is replaced by an answering literal',
		{ %{$base}, ip => 'table.example' },
		[ 'table.example' ],
		sub { return $_[0] eq $tailnet ? 1 : 0 },
		[0],
		$tailnet,
	],
);

for my $case (@hysteresis) {
	my ($name, $row, $seq, $probe, $want_changed, $want_ip) = @$case;
	my ($out, $state) = run_observations($row, $seq, $probe);
	my @changed = grep { $out->[$_]->{'changed'} } 0 .. $#$out;
	is_deeply(\@changed, $want_changed, "$name: rewrite count/indexes");
	is($out->[-1]->{'ip'}, $want_ip, "$name: final ip");
	ok(subs::peer_host_is_literal($out->[-1]->{'ip'}), "$name: ip is a literal");
	if ($name =~ /alternating/) {
		# The regression itself: the old "last observation wins" behaviour would
		# have moved the row to the tailnet on the second observation.
		isnt($out->[1]->{'ip'}, $tailnet, 'the second observation does not win');
	}
}

# Two failures then an answer needs a probe whose answer depends on the call
# count, not just the host. Drive that one explicitly.
{
	my @answers = (0, 0, 1, 1);
	my $i = 0;
	my ($out, $state) = run_observations(
		$base,
		[ $tailnet, $tailnet, $tailnet, $tailnet ],
		sub { return $answers[$i++] // 1 },
	);
	is_deeply([ map { $_->{'changed'} } @{$out} ], [ 0, 0, 0, 0 ],
		'a failed probe that later answers never rewrites');
	is($out->[-1]->{'ip'}, $lan, 'and the stored address stays');
}

# A row whose stored address is the USB cable: the tailnet is the house route.
{
	my $row = { %{$base}, ip => '192.168.7.2' };
	my ($out, $state) = run_observations(
		$row,
		[ '192.168.7.2', '192.168.7.2', '192.168.7.2' ],
		sub { return $_[0] eq $tailnet ? 1 : 0 },
	);
	is($out->[-1]->{'ip'}, $tailnet, 'a gadget address migrates to the tailnet');
	is($out->[-1]->{'changed'}, 1, 'and that is one rewrite');
}

# --- the incoming directory record cannot move ip ---------------------------
{
	my $sig = 'directory-sync-peer';
	my $row = {
		uuid        => 'directory-sync-uuid',
		signatorial => $sig,
		ip          => $lan,
		port        => 45545,
		manager     => "https://$lan:45545",
		network     => encode_json({ lan => { ip => $lan, port => 45545 } }),
		server_time => 1000,
	};
	subs::db_delete('remote_machines', { signatorial => $sig });
	subs::db_insert('remote_machines', $row);
	my $applied = AddressDirectory::apply({
		$sig => {
			signatorial => $sig,
			ip          => $tailnet,
			port        => 45545,
			manager     => "https://$tailnet:45545",
			fqdn        => 'table.example',
			network     => { tailscale0 => { ip => $tailnet, port => 45545 } },
			at          => 2000,
		},
	});
	my $after = subs::db_select('remote_machines', undef, { signatorial => $sig })->hashes->[0] || {};
	is($applied, 1, 'the newer record is applied');
	is($after->{'ip'}, $lan, 'but an incoming record does not overwrite the stable ip');
	is($after->{'fqdn'}, 'table.example', 'the other address facts still land');
}

# An empty row is filled from the record: there is no stable address to protect.
{
	my $sig = 'directory-empty-peer';
	subs::db_delete('remote_machines', { signatorial => $sig });
	subs::db_insert('remote_machines', {
		uuid => 'directory-empty-uuid', signatorial => $sig,
		ip => '', port => 45545, server_time => 1000,
	});
	AddressDirectory::apply({
		$sig => {
			signatorial => $sig, ip => $tailnet, port => 45545,
			network => { tailscale0 => { ip => $tailnet, port => 45545 } },
			at => 2000,
		},
	});
	my $after = subs::db_select('remote_machines', undef, { signatorial => $sig })->hashes->[0] || {};
	is($after->{'ip'}, $tailnet, 'a row with no address takes the record address');
}

# A live directory push corrects a row that already holds a name: the name is a
# resolver candidate, and the first answering literal (the tailnet here) wins on
# this cycle, without waiting for the 3-failure counter.
{
	my $sig = 'directory-name-peer';
	subs::db_delete('remote_machines', { signatorial => $sig });
	subs::db_insert('remote_machines', {
		uuid        => 'directory-name-uuid',
		signatorial => $sig,
		ip          => 'table.example',
		tailnet_ip  => $tailnet,
		port        => 45545,
		manager     => "https://$lan:45545",
		network     => encode_json({ tailscale0 => { ip => $tailnet, port => 45545 } }),
		server_time => 1000,
	});
	{
		no warnings qw(redefine once);
		local *subs::peer_address_answers = sub { return 1 };
		AddressDirectory::apply({
			$sig => {
				signatorial => $sig, ip => 'table.example', port => 45545,
				network => { tailscale0 => { ip => $tailnet, port => 45545 } },
				at => 2000,
			},
		});
	}
	my $after = subs::db_select('remote_machines', undef, { signatorial => $sig })->hashes->[0] || {};
	is($after->{'ip'}, $tailnet, 'a directory cycle corrects a stored name to a literal');
	ok(subs::peer_host_is_literal($after->{'ip'}), 'and the corrected ip is a literal');
}

# --- a beacon: the gadget observation never becomes ip -----------------------
{
	my $sig = 'beacon-gadget-peer';
	subs::db_delete('remote_machines', { signatorial => $sig });
	subs::db_insert('remote_machines', {
		uuid        => 'beacon-gadget-uuid',
		signatorial => $sig,
		pubkey      => "-----BEGIN PUBLIC KEY-----\ntest\n-----END PUBLIC KEY-----\n",
		ip          => $lan,
		port        => 45545,
		manager     => "https://$lan:45545",
		network     => encode_json({
			lan       => { nic => 'lan', ip => $lan, port => 45545 },
			tailscale0 => { nic => 'tailscale0', ip => $tailnet, port => 45545 },
		}),
		status      => 'idle',
		connection  => 'idle',
		tunnel      => 'no',
	});
	my $msg = {
		type        => 'jawnos-lan',
		signatorial => $sig,
		hostname    => 'table',
		device      => 'computer',
		port        => 45545,
		ts          => CORE::time(),
		sig         => 'test-signature',
		version     => '1.0.0',
		nics        => 'usb0|192.168.7.2|aa:bb:cc:dd:ee:ff',
	};
	{
		no warnings qw(redefine once);
		local *subs::network_interface_reporter = sub { return { usb0 => { ip => '192.168.7.1' } } };
		local *subs::signature_verify = sub { return 1 };
		local *subs::signatorial_designer = sub { return 'this-machine-sig' };
		local *subs::lan_presence_reply = sub { return };
		local *subs::lan_presence_wake = sub { return };
		local *subs::peer_address_answers = sub { return 1 };
		local *AddressDirectory::relay_presence = sub { return 0 };
		local *Websocket::send = sub { return };
		subs::lan_presence_accept($msg, '192.168.7.2');
	}
	my $after = subs::db_select('remote_machines', undef, { signatorial => $sig })->hashes->[0] || {};
	is($after->{'ip'}, $lan, 'a gadget beacon leaves the stable ip alone');
	is($after->{'tailnet_ip'}, $tailnet, 'and the tailnet is recorded as its own fact');
	my $map = eval { decode_json($after->{'network'} // '') } || {};
	is($map->{'lan'}->{'ip'}, $lan, 'the LAN entry is not overwritten by the cable');
	is($map->{'usb'}->{'ip'}, '192.168.7.2', 'the cable entry stays under its own nic');
}

done_testing();
