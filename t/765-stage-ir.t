# tests-for: lib/JawnOS/Controller/manager_stage.pm lib/JawnOS/Routes/manager_stage.pm lib/JawnOS/Domain/Remotes.pm lib/JawnOS/Stage/Remote.pm
# covers:    the Stage IR relay backend: the five route rows and their actions,
#            the endpoint JSON shape (a Pico blaster/receiver and a watch) with
#            stubbed discovery, the configured/unconfigured watch rule and its
#            named send error, learn/save/delete against the remote store, a NEC
#            address/command built into the watch's raw sequence, and
#            remote_send_http honouring the target's address, port and a
#            pasted host:port on the watch's relay.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;
use JawnOS::Stage::Remote ();

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow format_name device_lister
	device_ws_write_frame random_string_creator
	remote_store_read remote_store_add remote_store_delete
	remote_learn_start remote_send remote_send_http
	embedded_operator_door device_command_lock board_host_allowed
	ble_bridge_capable ble_owns ble_device_specs ble_chip_record ble_presence_window
);

require 'JawnOS/Routes.pm';
require JawnOS::Routes::manager_stage;
require 'JawnOS/Controller/manager_stage.pm';

# A controller context with just the two methods the Stage actions use.
{
	package FakeStageIrC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, json => undef }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'};
		return $self;
	}
}
package main;

# --- the route rows and their actions ---------------------------------------
subtest 'the seven IR routes are registered and reach their actions' => sub {
	my $routes = [ JawnOS::Routes::manager_stage->routes ];
	my %by = map { lc($_->[1]) . ' ' . $_->[2] => $_ } @{$routes};
	my @want = (
		[ 'get',  '/manager/stage/ir' ],
		[ 'post', '/manager/stage/ir/learn' ],
		[ 'post', '/manager/stage/ir/save' ],
		[ 'post', '/manager/stage/ir/send' ],
		[ 'post', '/manager/stage/ir/delete' ],
		[ 'post', '/manager/stage/ir/probe' ],
		[ 'post', '/manager/stage/ir/verify' ],
	);
	for my $w ( @want ) {
		my $row = $by{ $w->[0] . ' ' . $w->[1] };
		ok($row, "$w->[1] has a route row");
		next unless $row;
		is($row->[3], 'action_' . $row->[0], "$w->[1] names its action after its id");
	}

	my $source = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_stage.pm");
	for my $w ( @want ) {
		my $row = $by{ $w->[0] . ' ' . $w->[1] };
		next unless $row;
		like($source, qr/^sub \Q$row->[3]\E\b/m, "$row->[3] exists in manager_stage.pm");
	}
};

# --- discovery stub: one Pico (blaster + receiver) and two watches ----------
my @skeletons = (
	{
		id => 'pico:chipA:blaster', label => 'Pico A', kind => 'blaster',
		edt => 'microcontroller', chip_id => 'chipA', pins => [4, 5],
		configured => 1, source => 'pico',
	},
	{
		id => 'pico:chipA:receiver', label => 'Pico A', kind => 'receiver',
		edt => 'microcontroller', chip_id => 'chipA', pins => [15],
		configured => 1, source => 'pico',
	},
	{
		id => 'watch:w1', label => 'T-Watch S3', kind => 'blaster',
		edt => 'watch', chip_id => 'w1', address => '192.168.1.9', port => 3000,
		pins => [2], configured => 1, source => 'watch',
	},
	{
		id => 'watch:toshiba_tv', label => 'T-Watch S3', kind => 'blaster',
		edt => 'watch', chip_id => '', address => '', port => 3000,
		pins => [2], configured => 0, source => 'watch',
	},
);

my $discover = sub { return [ map { { %{$_} } } @skeletons ] };
my $store = sub {
	my ($edt, $chip_id) = @_;
	if (($chip_id // '') eq 'chipA') {
		return {
			'tv power' => { seq => '400,1200,400', pin => 4,  learned_at => 1700000000000 },
			'learning' => { seq => '100,200',      pin => 15, learned_at => 1700000000001, pending => 1 },
		};
	}
	if (($chip_id // '') eq 'w1') {
		return { 'watch power' => { seq => '9000,4500', pin => 2, learned_at => 1700000000002 } };
	}
	return {};
};

subtest 'the endpoint JSON carries the pins, configured flag and remotes' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = $store;

	my $endpoints = JawnOS::Stage::Remote::stage_ir_endpoints();
	is(ref $endpoints, 'ARRAY', 'the read answers an array');
	is(scalar @{$endpoints}, 4, 'every discovered endpoint is returned');

	my %by = map { $_->{'id'} => $_ } @{$endpoints};
	my $blaster = $by{'pico:chipA:blaster'};
	ok($blaster, 'the Pico blaster is present');
	is($blaster->{'kind'}, 'blaster', 'with its kind');
	is($blaster->{'edt'}, 'microcontroller', 'and its board class');
	is($blaster->{'chip_id'}, 'chipA', 'and its chip id');
	is_deeply($blaster->{'pins'}, [4, 5], 'and its numeric pins');
	is($blaster->{'configured'}, 1, 'a discovered board is configured');
	is(ref $blaster->{'remotes'}, 'ARRAY', 'the remotes are a list');
	my %remote = map { $_->{'name'} => $_ } @{ $blaster->{'remotes'} };
	ok($remote{'tv power'}, 'a named remote is listed');
	is($remote{'tv power'}{'pin'}, 4, 'with its pin');
	is($remote{'tv power'}{'pending'}, 0, 'a named remote is not pending');
	is($remote{'learning'}{'pending'}, 1, 'a pending capture is surfaced');
	ok(exists $remote{'learning'}{'learned_at'}, 'a remote carries its learned_at');

	my $receiver = $by{'pico:chipA:receiver'};
	is($receiver->{'kind'}, 'receiver', 'the receiver endpoint is separate');
	is_deeply($receiver->{'pins'}, [15], 'with the receive pins');

	is($by{'watch:w1'}{'configured'}, 1, 'a watch with an address is configured');
	is($by{'watch:w1'}{'port'}, 3000, 'and names the relay port');
	is($by{'watch:toshiba_tv'}{'configured'}, 0,
		'a watch with no address or chip id is unconfigured');

	my $c = FakeStageIrC->new;
	Manager::action_53108($c);
	ok($c->{'json'}{'ok'}, 'the GET action answers ok');
	is(ref $c->{'json'}{'endpoints'}, 'ARRAY', 'with the endpoints array');
};

subtest 'learn starts a receiver window and refuses a blaster' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = $store;

	my @learned;
	local *subs::remote_learn_start = sub {
		my ($args) = @_;
		push @learned, { %{$args} };
		return { ok => 1, sent => 1 };
	};

	my $c = FakeStageIrC->new({
		endpoint => 'pico:chipA:receiver',
		pin      => '15',
		ms       => '6000',
	});
	Manager::action_53109($c);
	is($c->{'json'}{'ok'}, 1, 'a learn on a receiver starts');
	is($c->{'json'}{'sent'}, 1, 'and reports the board write');
	is($c->{'json'}{'endpoint'}, 'pico:chipA:receiver', 'echoing the endpoint');
	is($c->{'json'}{'pin'}, 15, 'and the pin');
	is($c->{'json'}{'ms'}, 6000, 'and the window');
	is(scalar @learned, 1, 'one learn request reached the board layer');
	is($learned[0]{'chip_id'}, 'chipA', 'with the chip id');
	is($learned[0]{'pin'}, 15, 'and a numeric pin');

	my $watch = FakeStageIrC->new({
		endpoint => 'watch:w1', pin => '2', ms => '5000',
	});
	Manager::action_53109($watch);
	is($watch->{'json'}{'ok'}, 0, 'a watch cannot learn');
	like($watch->{'json'}{'error'}, qr/receiver/, 'and the error names what to choose');
	is(scalar @learned, 1, 'and no learn request was made');

	my $unknown = FakeStageIrC->new({ endpoint => 'nope', pin => 4, ms => 5000 });
	Manager::action_53109($unknown);
	is($unknown->{'json'}{'ok'}, 0, 'an unknown endpoint is refused');
	like($unknown->{'json'}{'error'}, qr/unknown endpoint/, 'and named');

	local *subs::remote_learn_start = sub {
		return { ok => 0, error => 'ms must be 500..10000' };
	};
	my $bad = FakeStageIrC->new({ endpoint => 'pico:chipA:receiver', pin => 15, ms => 20 });
	Manager::action_53109($bad);
	is($bad->{'json'}{'ok'}, 0, 'a refused window stays refused');
	like($bad->{'json'}{'error'}, qr/500/, 'with the store reason');
};

subtest 'save names a capture, forces the watch pin and can rename' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = $store;

	my (@added, @deleted);
	local *subs::remote_store_add = sub {
		my ($args) = @_;
		push @added, { %{$args} };
		my $remotes = { 'saved' => { seq => $args->{'seq'}, pin => $args->{'pin'}, learned_at => 1 } };
		return { ok => 1, name => $args->{'name'}, remotes => $remotes };
	};
	local *subs::remote_store_delete = sub {
		my ($args) = @_;
		push @deleted, { %{$args} };
		return { ok => 1, remotes => {} };
	};

	my $watch = FakeStageIrC->new({
		endpoint => 'watch:w1', name => 'tv power', seq => '9000,4500', pin => '15',
	});
	Manager::action_53110($watch);
	is($watch->{'json'}{'ok'}, 1, 'a watch remote saves');
	is($added[-1]{'pin'}, 2, 'and the watch emitter pin wins over the learned pin');
	is($added[-1]{'edt'}, 'watch', 'the watch class keys the row');
	is($added[-1]{'chip_id'}, 'w1', 'with the watch chip id');
	is(ref $watch->{'json'}{'remotes'}, 'ARRAY', 'and the reply carries the remotes list');

	my $pico = FakeStageIrC->new({
		endpoint => 'pico:chipA:receiver', name => 'new tv', seq => '1,2', pin => '15',
	});
	Manager::action_53110($pico);
	is($added[-1]{'pin'}, 15, 'a Pico keeps the pin it was given');
	is($pico->{'json'}{'endpoint'}, 'pico:chipA:receiver', 'the reply names the endpoint');

	# A pending capture is re-saved by its own name with no seq: keep the capture.
	my $resave = FakeStageIrC->new({
		endpoint => 'pico:chipA:receiver', name => 'learning',
	});
	Manager::action_53110($resave);
	is($added[-1]{'seq'}, '100,200', 'a re-save without seq keeps the stored capture');
	is($added[-1]{'pin'}, 15, 'and its pin');

	# Rename: copy the pending capture to a new name, then drop the old one.
	my $rename = FakeStageIrC->new({
		endpoint => 'pico:chipA:receiver', name => 'renamed', from => 'learning',
	});
	Manager::action_53110($rename);
	is($added[-1]{'name'}, 'renamed', 'the new name is stored');
	is($added[-1]{'seq'}, '100,200', 'with the pending capture');
	is(scalar @deleted, 1, 'and the pending name is deleted');
	is($deleted[0]{'name'}, 'learning', 'the old key');

	my $unknown = FakeStageIrC->new({ endpoint => 'nope', name => 'x', seq => '1', pin => 4 });
	Manager::action_53110($unknown);
	is($unknown->{'json'}{'ok'}, 0, 'an unknown endpoint is refused');
};

subtest 'a NEC address and command save as a raw sequence' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = $store;

	my @added;
	local *subs::remote_store_add = sub {
		my ($args) = @_;
		push @added, { %{$args} };
		return { ok => 1, name => $args->{'name'}, remotes => {} };
	};

	# A one-bit code pins the converter's shape exactly.
	is(JawnOS::Stage::Remote::stage_ir_nec_seq(0, 0, 1, 1),
		'9000,4500,560,560,560', 'a zero bit is a 560us space');
	is(JawnOS::Stage::Remote::stage_ir_nec_seq(1, 0, 1, 1),
		'9000,4500,560,1690,560', 'a one bit is a 1690us space');
	is(JawnOS::Stage::Remote::stage_ir_nec_seq(0, 0, 1, 2),
		'9000,4500,560,560,560,40000,9000,2250,560',
		'an extra repeat is the 40000us gap and the repeat frame');

	# Sony SIRC is the second protocol the raw sender carries.
	is(JawnOS::Stage::Remote::stage_ir_sirc_seq(1, 21, 12, 0),
		'2400,600,1200,600,600,600,1200,600,600,600,1200,600,600,600,600,600,1200,600,600,600,600,600,600,600,600,600,600',
		'Sony12 power (device 1, command 21) is the SIRC frame');
	is(scalar(split /,/, JawnOS::Stage::Remote::stage_ir_sirc_seq(1, 21, 12, 0)), 27,
		'12 SIRC bits plus the leader and trailing mark make 27 legs');
	is(scalar(split /,/, JawnOS::Stage::Remote::stage_ir_sirc_seq(1, 21, 15, 0)), 33,
		'15-bit SIRC has 15 bits');
	is(scalar(split /,/, JawnOS::Stage::Remote::stage_ir_sirc_seq(1, 21, 20, 3)), 43,
		'20-bit SIRC has 20 bits');

	my $c = FakeStageIrC->new({
		endpoint => 'watch:w1', name => 'nec power',
		protocol => 'NEC', address => 4, command => 8, bits => 32, repeats => 2,
	});
	Manager::action_53110($c);
	is($c->{'json'}{'ok'}, 1, 'an NEC save is accepted');
	is(scalar @added, 1, 'and stored once');
	my $seq = $added[0]{'seq'};
	like($seq, qr/^9000,4500,560,/, 'the stored sequence is the NEC frame');
	like($seq, qr/40000,9000,2250,560/, 'a repeat adds the gap and the repeat frame');
	is(scalar(split /,/, $seq), 71, '32 bits and one repeat make 71 legs');
	is($added[0]{'pin'}, 2, 'the watch emitter pin still wins');

	# The protocol name is case-insensitive, and the defaults are 32 bits once.
	my $lower = FakeStageIrC->new({
		endpoint => 'pico:chipA:blaster', name => 'nec case',
		protocol => 'nec', address => 0, command => 0,
	});
	Manager::action_53110($lower);
	is($lower->{'json'}{'ok'}, 1, 'a lower-case protocol is NEC too');
	is(scalar(split /,/, $added[-1]{'seq'}), 67, 'the default is 32 bits and one frame');

	# Bad input is refused with a named error and never reaches the store.
	my $before = scalar @added;
	my @bad = (
		[ { address => '',  command => 1 }, qr/address/, 'a missing address' ],
		[ { address => 'x', command => 1 }, qr/address/, 'a non-numeric address' ],
		[ { address => 1,   command => '' }, qr/command/, 'a missing command' ],
		[ { address => 1,   command => 'x' }, qr/command/, 'a non-numeric command' ],
		[ { address => 1,   command => 1, bits => 0 },  qr/bits/, 'bits below one' ],
		[ { address => 1,   command => 1, bits => 33 }, qr/bits/, 'bits above 32' ],
		[ { address => 1,   command => 1, repeats => 0 },  qr/repeats/, 'repeats below one' ],
		[ { address => 1,   command => 1, repeats => 11 }, qr/repeats/, 'repeats above ten' ],
	);
	for my $case ( @bad ) {
		my ($fields, $pattern, $label) = @{$case};
		my $req = FakeStageIrC->new({
			endpoint => 'watch:w1', name => 'bad', protocol => 'NEC', %{$fields},
		});
		Manager::action_53110($req);
		is($req->{'json'}{'ok'}, 0, "$label is refused");
		like($req->{'json'}{'error'}, $pattern, "$label names the field");
	}
	is(scalar @added, $before, 'no refused NEC code reached the store');

	my $unknown = FakeStageIrC->new({
		endpoint => 'watch:w1', name => 'x', protocol => 'RC5', address => 1, command => 1,
	});
	Manager::action_53110($unknown);
	is($unknown->{'json'}{'ok'}, 0, 'an unknown protocol is refused');
	like($unknown->{'json'}{'error'}, qr/RC5/, 'naming the protocol it did not know');
};

subtest 'delete removes a named remote and answers the list' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = $store;
	local *subs::remote_store_delete = sub {
		my ($args) = @_;
		return { ok => 1, remotes => { 'left' => { seq => '1', pin => 4, learned_at => 1 } } };
	};

	my $c = FakeStageIrC->new({ endpoint => 'pico:chipA:blaster', name => 'tv power' });
	Manager::action_53112($c);
	is($c->{'json'}{'ok'}, 1, 'the delete answers ok');
	is($c->{'json'}{'endpoint'}, 'pico:chipA:blaster', 'and names the endpoint');
	is_deeply([ map { $_->{'name'} } @{ $c->{'json'}{'remotes'} } ], ['left'],
		'and the remaining remotes as a list');

	local *subs::remote_store_delete = sub { return { ok => 0, error => 'unknown remote' } };
	my $bad = FakeStageIrC->new({ endpoint => 'pico:chipA:blaster', name => 'nope' });
	Manager::action_53112($bad);
	is($bad->{'json'}{'ok'}, 0, 'an unknown remote is refused');
	like($bad->{'json'}{'error'}, qr/unknown remote/, 'and named');
};

subtest 'send refuses a missing watch address instead of faking a send' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = $store;

	my @sent;
	local *subs::remote_send = sub {
		my ($args) = @_;
		push @sent, { %{$args} };
		return { ok => 1, sent => 1, pin => $args->{'name'} eq 'watch power' ? 2 : 4 };
	};

	my $pico = FakeStageIrC->new({ endpoint => 'pico:chipA:blaster', name => 'tv power' });
	Manager::action_53111($pico);
	is($pico->{'json'}{'ok'}, 1, 'a Pico blaster sends');
	is($pico->{'json'}{'sent'}, 1, 'and reports delivery');
	is($pico->{'json'}{'pin'}, 4, 'with the stored pin');
	is($sent[-1]{'chip_id'}, 'chipA', 'the board chip reached the sender');
	is($sent[-1]{'name'}, 'tv power', 'and the remote name');
	ok(!defined $sent[-1]{'address'}, 'a Pico send does not name an address');

	my $watch = FakeStageIrC->new({ endpoint => 'watch:w1', name => 'watch power' });
	Manager::action_53111($watch);
	is($watch->{'json'}{'ok'}, 1, 'a configured watch sends');
	is($sent[-1]{'address'}, '192.168.1.9', 'through its own address');
	is($sent[-1]{'port'}, 3000, 'and relay port');

	my $before = scalar @sent;
	my $unconfigured = FakeStageIrC->new({ endpoint => 'watch:toshiba_tv', name => 'watch power' });
	Manager::action_53111($unconfigured);
	is($unconfigured->{'json'}{'ok'}, 0, 'an unconfigured watch is refused');
	is($unconfigured->{'json'}{'sent'}, 0, 'and nothing is reported sent');
	like($unconfigured->{'json'}{'error'}, qr/address or chip id/, 'with a named error');
	is(scalar @sent, $before, 'and the sender is never called');

	my $receiver = FakeStageIrC->new({ endpoint => 'pico:chipA:receiver', name => 'tv power' });
	Manager::action_53111($receiver);
	is($receiver->{'json'}{'ok'}, 0, 'a receiver cannot send');
	like($receiver->{'json'}{'error'}, qr/blaster/, 'and the error says what to choose');
	is(scalar @sent, $before, 'and the sender is never called');

	local *subs::remote_send = sub { return { ok => 0, error => 'unknown remote' } };
	my $missing = FakeStageIrC->new({ endpoint => 'pico:chipA:blaster', name => 'nope' });
	Manager::action_53111($missing);
	is($missing->{'json'}{'ok'}, 0, 'a missing remote is refused');
	like($missing->{'json'}{'error'}, qr/unknown remote/, 'with the store reason');
};

subtest 'a failed watch send carries the preflight that names the stale road' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = $store;
	local *subs::remote_send = sub { return { ok => 1, sent => 0 } };

	my $now = 1_800_000_000_000;
	local *subs::rightNow = sub { return $now };
	local *subs::ble_bridge_capable = sub { return 1 };
	local *subs::ble_owns = sub { return 1 };
	local *subs::ble_device_specs = sub { return { computer => 'phone@house' } };
	local *subs::ble_presence_window = sub { return 7_200_000 };
	local *subs::ble_chip_record = sub {
		return {
			id => 'w1', ip => '192.168.1.50', bluetooth => 'AA:BB:CC:DD:EE:FF',
			ble_seen => $now - 3 * 60 * 60 * 1000,
		};
	};

	my $c = FakeStageIrC->new({ endpoint => 'watch:w1', name => 'watch power' });
	Manager::action_53111($c);
	is($c->{'json'}{'error'}, 'the watch did not answer', 'the named error still says no answer');
	my $pf = $c->{'json'}{'preflight'};
	ok(ref $pf eq 'HASH', 'the failure carries a preflight');
	is($pf->{'address'}, '192.168.1.9', 'the stored LAN address is reported');
	is($pf->{'sighting'}{'ip'}, '192.168.1.50', 'the last Bluetooth sighting address');
	is($pf->{'address_stale'}, 1, 'a sighting on another address marks the stored one stale');
	is($pf->{'sighting_stale'}, 1, 'a sighting older than the presence window is stale');
	is($pf->{'bridge_capable'}, 1, 'this machine can drive the bridge');
	is($pf->{'this_homebase'}, 1, 'and it is the watch homebase');
	is($pf->{'homebase'}, 'phone@house', 'the operator door names the paired machine');
};

subtest 'the Learn search sends a candidate without storing it' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = $store;
	my @sent;
	local *subs::remote_send_seq = sub {
		my ($args) = @_;
		push @sent, { %{$args} };
		return { ok => 1, sent => 1, pin => 2, via => 'relay' };
	};
	local *subs::ble_bridge_capable = sub { return 1 };
	local *subs::ble_owns = sub { return 1 };
	local *subs::ble_device_specs = sub { return { computer => 'phone@house' } };
	local *subs::ble_chip_record = sub { return undef };

	my $c = FakeStageIrC->new({
		endpoint => 'watch:w1', step => 0, brand => '', kind => '',
	});
	Manager::action_53118($c);
	my $json = $c->{'json'};
	is($json->{'ok'}, 1, 'the first candidate is sent');
	is($json->{'sent'}, 1, 'and reported sent');
	is($json->{'via'}, 'relay', 'on the relay road');
	is($json->{'step'}, 0, 'the step is echoed');
	is($json->{'next'}, 1, 'with the next step');
	is($json->{'done'}, 0, 'and more candidates remain');
	is($json->{'candidate'}{'label'}, 'Polaroid TV (MODEL #315)', 'the raw Polaroid TV code is first');
	like($json->{'candidate'}{'seq'}, qr/^714,861,/, 'and carries its raw sequence');
	is($sent[-1]{'chip_id'}, 'w1', 'the candidate goes to the watch chip');
	is($sent[-1]{'address'}, '192.168.1.9', 'through its address');
	is($sent[-1]{'port'}, 3000, 'and relay port');
	is($sent[-1]{'seq'}, $json->{'candidate'}{'seq'}, 'the exact candidate sequence');

	my $past = FakeStageIrC->new({
		endpoint => 'watch:w1', step => 99, brand => '', kind => '',
	});
	Manager::action_53118($past);
	is($past->{'json'}{'ok'}, 0, 'a step past the list is refused');
	is($past->{'json'}{'done'}, 1, 'and marked done');

	my $receiver = FakeStageIrC->new({
		endpoint => 'pico:chipA:receiver', step => 0, brand => '', kind => '',
	});
	Manager::action_53118($receiver);
	is($receiver->{'json'}{'ok'}, 0, 'a receiver cannot run the search');
	like($receiver->{'json'}{'error'}, qr/blaster/, 'and says to choose a blaster');
};

subtest 'the Learn search uses a code store Power row first' => sub {
	package FakeStageRows;
	sub hashes { return $_[0]->{'rows'} }
	package main;
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = $store;
	local *subs::remote_send_seq = sub { return { ok => 1, sent => 1, pin => 2, via => 'relay' } };
	local *subs::ble_bridge_capable = sub { return 0 };
	local *subs::ble_owns = sub { return 0 };
	local *subs::ble_device_specs = sub { return {} };
	local *subs::ble_chip_record = sub { return undef };
	local *subs::db_query = sub {
		return bless { rows => [ {
			'source_uuid' => 'src_toshiba',
			'model'       => 'TV (IRDB)',
			'button'      => 'Power',
			'label'       => 'Power',
			'protocol'    => 'NEC',
			'address'     => 64,
			'command'     => 2,
			'bits'        => 32,
			'repeats'     => 1,
			'seq'         => '9000,4500,560',
		} ] }, 'FakeStageRows';
	};

	my $c = FakeStageIrC->new({
		endpoint => 'watch:w1', step => 0, brand => 'Toshiba', kind => 'tv',
	});
	Manager::action_53118($c);
	is($c->{'json'}{'candidate'}{'label'}, 'TV (IRDB) Power', 'the store Power row is first');
	is($c->{'json'}{'candidate'}{'address'}, 64, 'with its address');
	is($c->{'json'}{'candidate'}{'protocol'}, 'NEC', 'and its protocol');
};

subtest 'the Pico verify starts a capture, sends, and compares' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = sub {
		my ($edt, $chip_id) = @_;
		return { 'watch power' => { seq => '9000,4500,560', pin => 2 } }
			if ($chip_id // '') eq 'w1';
		return {};
	};
	my @learn;
	local *JawnOS::Stage::Remote::stage_ir_learn = sub {
		my ($args) = @_;
		push @learn, { %{$args} };
		return { ok => 1, sent => 1, pin => $args->{'pin'} };
	};
	my @sent;
	local *subs::remote_send_seq = sub {
		my ($args) = @_;
		push @sent, { %{$args} };
		return { ok => 1, sent => 1, pin => 2, via => 'relay' };
	};

	my $c = FakeStageIrC->new({
		phase => 'start',
		blaster => 'watch:w1',
		receiver => 'pico:chipA:receiver',
		name => 'watch power',
	});
	Manager::action_53119($c);
	my $json = $c->{'json'};
	is($json->{'ok'}, 1, 'the verify starts');
	is($json->{'sent'}, '9000,4500,560', 'and returns the sent sequence');
	is($json->{'capture_ms'}, 3000, 'with the receiver window');
	is($json->{'via'}, 'relay', 'on the send road');
	is($learn[-1]{'endpoint'}, 'pico:chipA:receiver', 'the receiver starts listening');
	is($sent[-1]{'seq'}, '9000,4500,560', 'the stored sequence is sent');
	is($sent[-1]{'chip_id'}, 'w1', 'through the watch chip');
	is($sent[-1]{'address'}, '192.168.1.9', 'and its address');

	my @deleted;
	local *subs::remote_store_delete = sub {
		my ($args) = @_;
		push @deleted, { %{$args} };
		return { ok => 1, remotes => {} };
	};
	local *subs::remote_store_read = sub {
		my ($edt, $chip_id) = @_;
		return { 'learned 15 1' => { seq => '9000,4500,560', pin => 15 } }
			if ($chip_id // '') eq 'chipA';
		return {};
	};
	my $finish = FakeStageIrC->new({
		phase => 'finish',
		blaster => 'watch:w1',
		receiver => 'pico:chipA:receiver',
		name => 'watch power',
		sent => '9000,4500,560',
		capture_name => 'learned 15 1',
	});
	Manager::action_53119($finish);
	is($finish->{'json'}{'match'}, 1, 'a matching capture verifies the emitter');
	is($finish->{'json'}{'comparison'}{'sent_legs'}, 3, 'with the compared legs');
	is($deleted[-1]{'name'}, 'learned 15 1', 'and the capture is removed');

	my $near = JawnOS::Stage::Remote::stage_ir_seq_match('9000,4500,560', '8990,4480,560');
	is($near->{'match'}, 1, 'a small timing difference still matches');
	my $far = JawnOS::Stage::Remote::stage_ir_seq_match('9000,4500,560', '9000,4500,1200');
	is($far->{'match'}, 0, 'a different leg does not match');
};

# --- remote_send_http honours the target's address and port ------------------
{
	package FakeIrUA;
	sub new { bless {}, shift }
	sub get {
		$main::FAKE_IR_URL = $_[1];
		return bless {}, 'FakeIrTx';
	}
	package FakeIrTx;
	sub result { return bless {}, 'FakeIrRes' }
	package FakeIrRes;
	sub is_success { return 1 }
	sub body { return '{"ok":1,"state":"sent"}' }
}
package main;

subtest 'remote_send_http dials the target port and address' => sub {
	local *subs::embedded_operator_door = sub { return '{}' };
	local *subs::device_command_lock = sub { return 1 };
	local *subs::board_host_allowed = sub { return 1 };
	local *Mojo::UserAgent::new = sub { return bless {}, 'FakeIrUA' };

	my $args = {
		edt => 'watch', chip_id => 'w1', pin => 2, seq => '9000,4500',
		uuid => 'u1', timestamp => 1, appt_uuid => '',
	};

	my $listed = 0;
	local *subs::device_lister = sub { $listed++; return { ip => '192.168.2.5', port => 3001 } };

	$main::FAKE_IR_URL = '';
	my $ok = subs::remote_send_http({ %{$args}, address => '192.168.1.9', port => 3000 });
	is($ok, 1, 'a send with an explicit address and port succeeds');
	like($main::FAKE_IR_URL, qr{^http://192\.168\.1\.9:3000/relay\?}, 'on the named address and port');
	like($main::FAKE_IR_URL, qr/component=ir/, 'with the IR component');
	like($main::FAKE_IR_URL, qr/pin=2/, 'the emitter pin');
	like($main::FAKE_IR_URL, qr/code=9000,4500/, 'and the exact sequence');
	is($listed, 0, 'the explicit target never asks the device list');

	$ok = subs::remote_send_http({ %{$args} });
	is($ok, 1, 'a send with no explicit target succeeds');
	like($main::FAKE_IR_URL, qr{^http://192\.168\.2\.5:3001/relay\?},
		'with the device row address and its port');
	is($listed, 1, 'the device list is what supplied them');

	local $subs::config = {};
	local *subs::device_lister = sub { return { ip => '192.168.2.6' } };
	subs::remote_send_http({ %{$args} });
	like($main::FAKE_IR_URL, qr{^http://192\.168\.2\.6:80/relay\?},
		'with no port anywhere, the relay falls back to 80');

	$main::FAKE_IR_URL = '';
	subs::remote_send_http({ %{$args}, address => 'http://192.168.1.9:3000/relay' });
	like($main::FAKE_IR_URL, qr{^http://192\.168\.1\.9:3000/relay\?},
		'a pasted host:port is split rather than dialled as a host');
};

# The pending capture shape the Embedded route writes is what save reads.
subtest 'a pending capture from /watch/ir re-saves under a person name' => sub {
	local *JawnOS::Stage::Remote::stage_ir_discover = $discover;
	local *subs::remote_store_read = sub {
		my ($edt, $chip_id) = @_;
		return { 'learned 15 1' => { seq => '500,1500', pin => 15, learned_at => 1, pending => 1 } }
			if ($chip_id // '') eq 'chipA';
		return {};
	};
	my @added;
	local *subs::remote_store_add = sub {
		my ($args) = @_;
		push @added, { %{$args} };
		return { ok => 1, name => $args->{'name'}, remotes => {
			$args->{'name'} => { seq => $args->{'seq'}, pin => $args->{'pin'}, learned_at => 2 },
		} };
	};
	local *subs::remote_store_delete = sub { return { ok => 1, remotes => {} } };

	my $c = FakeStageIrC->new({
		endpoint => 'pico:chipA:receiver', name => 'television power', from => 'learned 15 1',
	});
	Manager::action_53110($c);
	is($c->{'json'}{'ok'}, 1, 'the pending capture is named');
	is($added[-1]{'seq'}, '500,1500', 'with the captured sequence');
	is($added[-1]{'pin'}, 15, 'and the receive pin');
	is($c->{'json'}{'name'}, 'television power', 'the reply names the saved remote');
};

done_testing();
