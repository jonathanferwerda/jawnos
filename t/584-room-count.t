# tests-for: lib/JawnOS/Controller/manager_embedded.pm lib/JawnOS/Routes/manager_embedded.pm perl/gb/11_voice_actions_system.pl
# covers:    The room-count route is a save and a push in one call. It writes the
#           count into the device's own operator_door row first, then calls Now Me
#           with force_home so the push carries the new count rather than the one
#           the device had before. A board (microcontroller or no type at all)
#           has no room grid and is refused before anything is written, as is a
#           count that is not a number from 0 to 100. None of those refusals may
#           reach Now Me.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';
no warnings 'redefine';
no warnings 'prototype';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojolicious;
use Mojo::Transaction::HTTP;
use Mojo::JSON qw(decode_json encode_json);

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/11_voice_actions_system.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_embedded.pm';

# ------------------------------------------------------------ the wiring
my %routes = map { lc($_->[1]) . ' ' . $_->[2] => [ $_->[0], $_->[3] ] } @{ JawnOS::Routes->table };
my $row = $routes{'post /manager/embedded/room_count'};
ok($row, 'the room-count route is registered');
is($row ? $row->[0] : undef, 99711, 'the route index matches action_99711');
is($row ? $row->[1] : undef, 'action_99711', 'the route names its action');
ok(defined &main::Manager::action_99711, 'the controller defines action_99711');

my ($rooms) = grep {
	($_->{'app'} // '') eq 'embedded' && ($_->{'do'} // '') eq 'rooms'
} @gb::app_actions;
ok($rooms, 'the voice registry declares embedded rooms');
is($rooms ? $rooms->{'route'} : undef, '/manager/embedded/room_count',
	'the voice entry points at the room-count route') if $rooms;

# ------------------------------------------------------------ the fakes
# A test chip, not a real device: embedded_device is localized below so the route
# never has to find a sighting. The settings write itself is real, against the
# throwaway database JawnOSTest opened.
my $chip   = 'roomcount-test-chip';
my $ghost  = 'roomcount-ghost-chip';
my $name   = 'the test watch';
my $ts     = 1700000000000;

# The domain subs load lazily. Load each before a stub replaces it, or the module
# overwrites the stub when it loads (Domain::Loader documents this).
subs::preload($_) for qw(setting_setter setting_grabber embedded_device);
my $real_setter = \&subs::setting_setter;

my $old = encode_json({ __specs => { room_count => 2 } });
subs::setting_setter({
	app => 'watch', setting => 'operator_door', subsetting => $chip,
	value => $old, timestamp => $ts,
});
is(subs::setting_grabber({ app => 'watch', setting => 'operator_door', subsetting => $chip }),
	$old, 'the device starts with a seeded operator door holding two rooms');

my $seq = 0;
my ($save_seq, $push_seq, $saved_value, $room_at_push, $push_count);
my @push_calls;

sub reset_recorder {
	$save_seq = $push_seq = $saved_value = $room_at_push = undef;
	$push_count = 0;
	@push_calls = ();
}

local *subs::setting_setter = sub {
	my ($s) = @_;
	if (($s->{'setting'} // '') eq 'operator_door') {
		$save_seq = ++$seq;
		$saved_value = $s->{'value'};
	}
	return $real_setter->(@_);
};

local *subs::embedded_device = sub {
	my ($timestamp, $edt, $chip_id) = @_;
	return {} unless defined $chip_id && $chip_id eq $chip;
	return { chip_id => $chip_id, name => $name, edt => $edt };
};

# Now Me is the push. Recording at call time proves the order: if the route pushed
# before saving, this read would still see the seeded two rooms.
local *Manager::now_me = sub {
	my ($args) = @_;
	$push_seq = ++$seq;
	$push_count++;
	push @push_calls, { %{$args} };
	my $od = subs::setting_grabber({
		app => $args->{'edt'}, setting => 'operator_door', subsetting => $args->{'chip_id'},
	});
	my $op = eval { decode_json $od } || {};
	$room_at_push = $op->{'__specs'}->{'room_count'};
	return 'pushed over bluetooth';
};

# ------------------------------------------------------------ a controller
my $mojo = Mojolicious->new(quiet => 1);
my @keep;
sub post_room_count {
	my %param = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('POST');
	$tx->req->url->path('/manager/embedded/room_count');
	$tx->req->url->query(\%param);
	push @keep, $tx;
	return $mojo->build_controller($tx);
}

# ------------------------------------------------------------ save, then push
reset_recorder();
my $c = post_room_count(edt => 'watch', chip_id => $chip, room_count => 4, timestamp => $ts);
Manager::action_99711($c);
my $json = $c->res->json;

ok($json && $json->{'ok'}, 'a watch accepts a new room count');
is($json ? $json->{'room_count'} : undef, 4, 'the answer carries the new count');
is($json ? $json->{'name'} : undef, $name, 'the answer names the device');

ok(defined $save_seq && defined $push_seq, 'both the save and the push ran');
ok(defined $save_seq && defined $push_seq && $save_seq < $push_seq,
	'the operator_door row is written before Now Me is called');

my $saved = eval { decode_json($saved_value // '') } || {};
is($saved->{'__specs'}->{'room_count'}, 4, 'the saved row carries the new count');
is($room_at_push, 4, 'the push reads the new count, not the seeded two');

is($push_count, 1, 'Now Me is pushed exactly once');
my $push = $push_calls[0] || {};
is($push->{'force_home'}, 1, 'the push forces the device home');
is($push->{'edt'}, 'watch', 'the push names the device type');
is($push->{'chip_id'}, $chip, 'the push names the chip');

my $readback = eval {
	decode_json(subs::setting_grabber({
		app => 'watch', setting => 'operator_door', subsetting => $chip,
	}))
} || {};
is($readback->{'__specs'}->{'room_count'}, 4, 'the device row holds the new count after the call');

# ------------------------------------------------------------ a board is refused
foreach my $case (
	[ 'a microcontroller', { edt => 'microcontroller', chip_id => $chip, room_count => 4 }, qr/no rooms to show/i ],
	[ 'no device type',    { edt => '',                chip_id => $chip, room_count => 4 }, qr/no rooms to show/i ],
	[ 'an unknown device', { edt => 'watch',           chip_id => $ghost, room_count => 4 }, qr/could not find that device/i ],
) {
	my ($label, $param, $want) = @$case;
	reset_recorder();
	my $cc = post_room_count(%{$param});
	Manager::action_99711($cc);
	my $j = $cc->res->json || {};
	like($j->{'error'} // '', $want, "$label is refused in words a person hears");
	ok(!$j->{'ok'}, "$label is not reported as a success");
	is($push_count, 0, "$label does not reach Now Me");
	ok(!defined $save_seq, "$label writes no operator_door row");
}

# ------------------------------------------------------------ a bad count is refused
foreach my $case (
	[ 'a word for a number', 'four' ],
	[ 'one past the ceiling', 101 ],
	[ 'a negative count',     -1 ],
	[ 'a fraction',           '2.5' ],
) {
	my ($label, $count) = @$case;
	reset_recorder();
	my $cc = post_room_count(edt => 'watch', chip_id => $chip, room_count => $count, timestamp => $ts);
	Manager::action_99711($cc);
	my $j = $cc->res->json || {};
	like($j->{'error'} // '', qr/how many rooms, from 0 to 100/i, "$label is refused");
	ok(!$j->{'ok'}, "$label is not reported as a success");
	is($push_count, 0, "$label does not reach Now Me");
	ok(!defined $save_seq, "$label writes no operator_door row");
}

# The refusals never overwrote the good row the valid call wrote.
my $still = eval {
	decode_json(subs::setting_grabber({
		app => 'watch', setting => 'operator_door', subsetting => $chip,
	}))
} || {};
is($still->{'__specs'}->{'room_count'}, 4, 'a refused call leaves the saved count untouched');

done_testing();
