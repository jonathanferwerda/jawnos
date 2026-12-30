#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Audio.pm templates/apps/sound.html.ep public/js/manager/sound/01_patchbay.js
# covers:    P5 route delegation to a peer engine (job 00000197). A hardware sink
#            the plan names on a rostered, managed peer is delegated to that
#            engine with its address and control-plane state; an unnamed sink
#            and a sink on this host stay local; a machine absent from the house
#            roster, a roster node with no address, and a peer whose own manage
#            switch is off are not delegated. The per-machine/inherited manage
#            read (#196) decides. The live session/uplink delegation send and the
#            Sound-page peer badge are the two-engine/UI tail; this pins the pure
#            routing decision the controller and page will consume.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Audio::Engine;
require JawnOS::Audio::SystemMix;
require JawnOS::Domain::Audio;

# The domain reads only these low-level helpers; this is the whole database.
our %STORE;
{
	package subs;
	sub device_setter { return 'test-computer' }
	sub setting_setter {
		my ($s) = @_;
		my $key = join '/', $s->{app} // '', $s->{setting} // '', $s->{device} // '';
		$main::STORE{$key} = $s->{value};
		return;
	}
	sub setting_grabber {
		my ($s) = @_;
		my $key = join '/', $s->{app} // '', $s->{setting} // '', $s->{device} // '';
		return $main::STORE{$key};
	}
}

# Neighbour roster in the {name,computer,ip} shape the uplink helpers dial from.
# gonebox is deliberately absent; noipbox is rostered without an address.
my $machines = [
	{ name => 'studio', computer => 'studio', ip => '10.0.0.5'  },
	{ name => 'laptop', computer => 'laptop', ip => '10.0.0.9'  },
	{ name => 'noipbox', computer => 'noipbox' },
	{ name => 'offbox', computer => 'offbox', ip => '10.0.0.20' },
	{ name => 'newbox', computer => 'newbox', ip => '10.0.0.21' },
];

# manage: studio on, offbox explicitly off, legacy house-wide on. newbox has no
# own row and inherits the house value; gonebox/noipbox are resolved before the
# manage read.
%STORE = (
	'sound/audio_manage/all'    => '1',
	'sound/audio_manage/studio' => '1',
	'sound/audio_manage/offbox' => '0',
);

my $plan = {
	sources => [ { id => 'gtr', kind => 'input', machine => 'studio', channel => 0 } ],
	buses   => [ { id => 'house' } ],
	sinks   => [
		{ id => 'um2',  kind => 'interface', machine => 'studio',  channel => 0 },
		{ id => 'spk',  kind => 'speakers',  machine => '',        channel => 0 },
		{ id => 'self', kind => 'interface', machine => 'laptop',  channel => 0 },
		{ id => 'gone', kind => 'zone',      machine => 'gonebox', channel => 0 },
		{ id => 'noip', kind => 'zone',      machine => 'noipbox', channel => 0 },
		{ id => 'off',  kind => 'zone',      machine => 'offbox',  channel => 0 },
		{ id => 'new',  kind => 'zone',      machine => 'newbox',  channel => 0 },
	],
	routes => [ { from => 'gtr', to => 'house' } ],
};

my $res = subs::audio_route_delegation({
	plan         => $plan,
	this_machine => 'laptop',
	machines     => $machines,
});

ok($res->{ok}, 'delegation summary is ok');
is($res->{this_machine}, 'laptop', 'echoes the local manager machine');
is(scalar @{ $res->{routes} }, 7, 'one decision per hardware sink');

my %by;
$by{ $_->{sink_id} } = $_ for @{ $res->{routes} };

# --- a rostered, managed peer engine is the delegate -------------------------
is($by{um2}{state}, 'delegated', 'the UM2 route on studio is delegated');
is($by{um2}{delegated}, 1, 'delegated flag set');
is($by{um2}{local}, 0, 'a delegated route is not local');
is($by{um2}{address}, '10.0.0.5', 'resolves the peer engine address');
is($by{um2}{manage}, 1, 'studio manage reads on');
is($by{um2}{machine}, 'studio', 'decision names the peer machine');

# --- local outputs ------------------------------------------------------------
is($by{spk}{state}, 'local', 'an unnamed sink is owned by this engine');
is($by{spk}{local}, 1, 'local flag for an unnamed sink');
is($by{spk}{delegated}, 0, 'an unnamed sink is not delegated');

is($by{self}{state}, 'local', 'a sink naming this_machine is the local engine');
is($by{self}{local}, 1, 'self machine is local, not a peer');

# --- peer states the Sound page projects --------------------------------------
is($by{gone}{state}, 'peer_unknown', 'a machine absent from the roster is unknown');
is($by{gone}{delegated}, 0, 'an unknown peer is not delegated');

is($by{noip}{state}, 'peer_unreachable', 'a roster node without an address is unreachable');
is($by{noip}{delegated}, 0, 'an unreachable peer is not delegated');

is($by{off}{state}, 'peer_manage_off', 'an explicitly managed-off peer is not a delegate');
is($by{off}{delegated}, 0, 'manage-off peer is not delegated');
is($by{off}{manage}, 0, 'offbox manage reads 0');
is($by{off}{address}, '10.0.0.20', 'the manage-off row still carries the roster address for state');

# A peer with no own manage row inherits the legacy house-wide on (#196).
is($by{new}{state}, 'delegated', 'a peer inheriting house manage on is a delegate');
is($by{new}{manage}, 1, 'inherited manage reads on');
is($by{new}{address}, '10.0.0.21', 'resolves the inherited peer address');

# --- the distinct peer-state projection --------------------------------------
is(scalar @{ $res->{peers} }, 5, 'five named remote peers projected (local sinks excluded)');
my %peers;
$peers{ $_->{machine} } = $_ for @{ $res->{peers} };
is($peers{studio}{state}, 'delegated', 'studio peer state in the projection');
is($peers{offbox}{state}, 'peer_manage_off', 'offbox peer state in the projection');
is($peers{gonebox}{state}, 'peer_unknown', 'unknown peer state in the projection');
is($peers{newbox}{state}, 'delegated', 'inherited peer state in the projection');

# --- clock master executes its own graph; empty machine is local --------------
my $master = subs::audio_delegation_target('studio', 'studio', $machines);
is($master->{local}, 1, 'the clock master owns its own UM2 route locally');
is($master->{delegated}, 0, 'no self-delegation');
is($master->{state}, 'local', 'master self target state is local');

my $unnamed = subs::audio_delegation_target('', 'laptop', $machines);
is($unnamed->{state}, 'local', 'an empty machine name is the local engine');
is($unnamed->{local}, 1, 'empty machine is local');

# --- missing plan is a structured error, not a crash -------------------------
my $bad = subs::audio_route_delegation({ this_machine => 'laptop' });
is($bad->{ok}, 0, 'a missing plan is an error result');
is(scalar @{ $bad->{routes} }, 0, 'no routes on error');
is(scalar @{ $bad->{peers} }, 0, 'no peers on error');

# --- the status helper the Sound page reads --------------------------------
my $status = subs::audio_route_delegation_status({
	plan         => $plan,
	this_machine => 'laptop',
	machines     => $machines,
});
is($status->{ok}, 1, 'audio_route_delegation_status resolves the delegation');
is(scalar @{ $status->{routes} }, 7, 'status helper projects every hardware sink');
is(scalar @{ $status->{peers} }, 5, 'status helper projects the remote peers');

sub _slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}
my $root = "$FindBin::Bin/..";
like(_slurp("$root/templates/apps/sound.html.ep"), qr/id="sound_patch_peer_state"/,
	'Sound page carries the peer-state slot');
my $patch_js = _slurp("$root/public/js/manager/sound/01_patchbay.js");
like($patch_js, qr/function soundPatchDelegationRender/,
	'Sound patchbay renders the delegated peer state');
like($patch_js, qr/soundPatchDelegationRender\(soundAudio, w\)/,
	'the patch renderer calls the delegation renderer');
like(_slurp("$root/lib/JawnOS/Domain/Audio.pm"), qr/sub audio_route_delegation_status/,
	'Audio.pm exposes the status helper');

subs::audio_route_delegation_status({ plan => $plan, this_machine => 'laptop' });

# --- status helper with the saved plan and a host name ----------------------
{
	local *subs::audio_plan_read = sub { return $main::PLAN_FOR_STATUS };
	our $PLAN_FOR_STATUS = $plan;
	our @ROSTER_ROWS = (
		{ hostname => 'studio', ip => '10.0.0.5' },
		{ hostname => 'laptop', tailnet_ip => '10.0.0.9' },
	);
	local *subs::db_query = sub { return bless { hashes => [ @main::ROSTER_ROWS ] }, 'FakeRows' };
	no warnings 'once';
	*FakeRows::hashes = sub { return $_[0]->{'hashes'} };
	my $live = subs::audio_route_delegation_status({ this_machine => 'laptop' });
	is($live->{ok}, 1, 'the status helper resolves the saved plan without an explicit plan');
	my %live;
	$live{ $_->{sink_id} } = $_ for @{ $live->{routes} };
	is($live{um2}{state}, 'delegated', 'the status helper delegates a rostered peer sink');
	is($live{self}{state}, 'local', 'the status helper keeps this host local');
	is($live{gone}{state}, 'peer_unknown', 'the status helper reports an unknown peer');
}

# --- the live delegation send (P5 tail, job 00000800) -------------------------
{
	my @delegated = grep { $_->{delegated} } @{ $status->{routes} };
	my $frames = subs::audio_delegation_frames({
		status => $status,
		key    => 'a' x 64,
		port   => 7060,
	});
	is($frames->{count}, scalar @delegated, 'one frame per delegated route');
	my ($first) = @{ $frames->{frames} };
	my ($first_route) = @delegated;
	my $expected_peer = $first_route->{address} =~ /:\d+\z/
		? $first_route->{address}
		: $first_route->{address} . ':7060';
	is($first->{cmd}, 'delegate', 'a delegated route is a delegate command');
	is($first->{sink}, $first_route->{sink_id}, 'the frame names the delegated sink');
	is($first->{peer}, $expected_peer, 'the peer is its uplink address and the house port');
	is($first->{key}, 'a' x 64, 'the house session key authenticates it');

	my @sent;
	my $sent_answer = subs::audio_delegation_send({
		status  => $status,
		key     => 'a' x 64,
		port    => 7060,
		command => sub { push @sent, $_[0]; return { ok => 1, bytes => 48 }; },
	});
	is($sent_answer->{sent}, scalar @delegated, 'the send commands every delegated route');
	is($sent_answer->{ok}, 1, 'and reports ok when every peer answered');
	is(scalar @sent, scalar @delegated, 'the command saw each frame');

	my $refused = subs::audio_delegation_send({
		status  => $status,
		key     => 'a' x 64,
		port    => 7060,
		command => sub { return { ok => 0, error => 'network unreachable' }; },
	});
	is($refused->{ok}, 0, 'an unreachable peer is reported, not a crash');
	is($refused->{sent}, scalar @delegated, 'and every route was still attempted');
	is($refused->{results}[0]{answer}{error}, 'network unreachable',
		'with the peer error under its sink');

	my $none = subs::audio_delegation_frames({
		status => { routes => [ { sink_id => 'self', delegated => 0, local => 1 } ] },
		key    => 'a' x 64,
		port   => 7060,
	});
	is($none->{count}, 0, 'a local sink sends no delegation');
}

done_testing();
