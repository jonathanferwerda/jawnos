package JawnOS::Stage::Remote;

# Stage's IR relay: the endpoints a scene and the Remote pill can learn from and
# blast through, and the four writes that reach them.
#
# Two kinds of endpoint answer the same JSON:
#
#   * a Pico board, discovered from its own operator door / board pins report
#     (`irrx` pins make a receiver, `irtx` pins make a blaster), keyed by the
#     board's edt + chip id. Its learned remotes live in the house's remote store
#     (Domain::Remotes), the same row the Embedded panel reads and /watch/ir
#     writes a pending capture onto.
#   * the T-Watch S3, discovered from the Stage device registry (`driver => 'ir'`
#     with a watch `host`, or an `ir-blaster` device). The watch is an emitter
#     only: it sends through the firmware's HTTP relay, so its endpoint carries
#     the address and port the relay is dialled on (3000 by default).
#
# Nothing here invents hardware. A watch endpoint with no address and no chip id
# is returned configured => 0, and a send on it is refused with a named error
# rather than reporting a delivery that never happened.

use strict;
use warnings;

use Mojo::JSON qw(decode_json);

use JawnOS::Stage::Devices ();

my $WATCH_PORT = 3000;
my $WATCH_PIN  = 2;

# The short Power list the Remote pill's Learn search tries when a brand has no
# code source of its own. A search is a short list, not a brute force: the
# person stops it on the code the device answered. The raw Polaroid entry is a
# TV remote from Flipper-IRDB (MODEL #315); the NEC rows are the common TV power
# commands at the addresses a Polaroid set may share with its DVD player.
my @PROBE_COMMON = (
	{
		'label'    => 'Polaroid TV (MODEL #315)',
		'protocol' => '',
		'seq'      => '714,861,123,468,123,271,123,271,123,468,123,271,123,468,320,468,'
		            . '320,271,123,8662,714,861,320,271,320,468,320,468,320,271,320,468,'
		            . '320,271,123,271,123,468,320,8662',
	},
	{ 'label' => 'NEC 32 / 12', 'protocol' => 'NEC', 'address' => 32, 'command' => 12 },
	{ 'label' => 'NEC 32 / 13', 'protocol' => 'NEC', 'address' => 32, 'command' => 13 },
	{ 'label' => 'NEC 32 / 15', 'protocol' => 'NEC', 'address' => 32, 'command' => 15 },
	{ 'label' => 'NEC 32 / 16', 'protocol' => 'NEC', 'address' => 32, 'command' => 16 },
	{ 'label' => 'NEC 32 / 17', 'protocol' => 'NEC', 'address' => 32, 'command' => 17 },
	{ 'label' => 'NEC 0 / 12',  'protocol' => 'NEC', 'address' => 0,  'command' => 12 },
	{ 'label' => 'NEC 4 / 12',  'protocol' => 'NEC', 'address' => 4,  'command' => 12 },
	{ 'label' => 'NEC 8 / 12',  'protocol' => 'NEC', 'address' => 8,  'command' => 12 },
);

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _number {
	my ($value) = @_;
	return undef if !defined $value || ref $value;
	return undef unless "$value" =~ /^\s*\d+\s*$/;
	return 0 + $value;
}

# An endpoint id is an opaque handle the page hands back on a write. A chip id,
# address or device name is text a person can type, so keep only the characters
# that cannot be mistaken for markup or a path separator.
sub _slug {
	my ($value) = @_;
	my $text = _text($value);
	$text =~ s/[^A-Za-z0-9_.:\-]+/_/g;
	$text =~ s/^_+|_+$//g;
	return length $text ? $text : 'endpoint';
}

sub _label {
	my ($value) = @_;
	my $text = _text($value);
	return '' unless length $text;
	my $formatted = eval { &subs::format_name($text) };
	return (defined $formatted && !ref $formatted && length $formatted) ? $formatted : $text;
}

# Every settings row of one kind for a Pico. An absent table or a probe that
# cannot answer is an empty list, never a croak: discovery must not take a page
# down when the database is mid-migration.
sub _setting_rows {
	my ($setting) = @_;
	my $rows = eval {
		&subs::db_query(
			"select app, subsetting, value from settings where setting = ?"
				. " and app = 'microcontroller' and subsetting is not null and subsetting != ''",
			$setting,
		)->hashes;
	};
	return ref $rows eq 'ARRAY' ? $rows : [];
}

# The board's IR pins, from the door it stores and the pins report the Embedded
# app adopts. The door is the house's record of what each pin is wired to; the
# report is the board's own answer. Either can name an IR pin, so take the union.
sub _pico_boards {
	my %boards;

	for my $row ( @{ _setting_rows('operator_door') } ) {
		next unless ref $row eq 'HASH';
		my $chip = _text($row->{'subsetting'});
		next unless length $chip;
		my $door = eval { decode_json($row->{'value'} || '') };
		next unless ref $door eq 'HASH';
		$boards{$chip}{'edt'} = _text($row->{'app'}) || 'microcontroller';
		for my $key ( keys %{$door} ) {
			if ($key =~ /^irtx(\d+)$/i) {
				$boards{$chip}{'irtx'}{ 0 + $1 } = 1;
			}
			elsif ($key =~ /^irrx(\d+)$/i) {
				$boards{$chip}{'irrx'}{ 0 + $1 } = 1;
			}
		}
	}

	for my $row ( @{ _setting_rows('board_pins') } ) {
		next unless ref $row eq 'HASH';
		my $chip = _text($row->{'subsetting'});
		next unless length $chip;
		my $report = eval { decode_json($row->{'value'} || '') };
		next unless ref $report eq 'HASH' && ref $report->{'components'} eq 'ARRAY';
		$boards{$chip}{'edt'} = _text($row->{'app'}) || 'microcontroller';
		for my $component ( @{ $report->{'components'} } ) {
			next unless ref $component eq 'HASH';
			my $name = lc _text($component->{'component'});
			my $pin = _number($component->{'pin'});
			next unless defined $pin && $pin <= 29;
			if ($name eq 'irtx') {
				$boards{$chip}{'irtx'}{$pin} = 1;
			}
			elsif ($name eq 'irrx') {
				$boards{$chip}{'irrx'}{$pin} = 1;
			}
		}
	}

	return \%boards;
}

sub _board_label {
	my ($chip) = @_;
	my $device = eval { &subs::device_lister(undef, 'microcontroller', undef, $chip) };
	my $name = ref $device eq 'HASH' ? _text($device->{'name'}) : '';
	my $label = _label($name);
	return length $label ? $label : 'Pico ' . $chip;
}

sub _pico_endpoints {
	my $boards = _pico_boards();
	my @endpoints;
	for my $chip ( sort keys %{$boards} ) {
		my $board = $boards->{$chip};
		next unless ref $board eq 'HASH';
		my $edt = _text($board->{'edt'}) || 'microcontroller';
		my $label = _board_label($chip);
		for my $pair (
			[ 'blaster',  'irtx' ],
			[ 'receiver', 'irrx' ],
		) {
			my ($kind, $field) = @{$pair};
			my $pins = $board->{$field};
			next unless ref $pins eq 'HASH' && scalar keys %{$pins};
			my @pin_numbers = sort { $a <=> $b } keys %{$pins};
			push @endpoints, {
				'id'         => 'pico:' . _slug($chip) . ':' . $kind,
				'label'      => $label,
				'kind'       => $kind,
				'edt'        => $edt,
				'chip_id'    => $chip,
				'pins'       => [ map { 0 + $_ } @pin_numbers ],
				'configured' => 1,
				'source'     => 'pico',
			};
		}
	}
	return @endpoints;
}

# A Stage device is a watch endpoint when it is driven as IR and either names the
# watch in `host` or declares itself an `ir-blaster`. The record's own `edt`,
# `chip_id`, `address` and `port` are what the endpoint is; none of them is
# guessed from the device's name.
sub _watch_endpoints {
	my $devices = eval { JawnOS::Stage::Devices::stage_device_list() };
	$devices = [] unless ref $devices eq 'ARRAY';

	my @endpoints;
	my %seen;
	for my $device ( @{$devices} ) {
		next unless ref $device eq 'HASH';
		next unless lc _text($device->{'driver'}) eq 'ir';
		my $kind = lc _text($device->{'kind'});
		my $host = _text($device->{'host'});
		next unless $kind eq 'ir-blaster' || $host =~ /watch/i;

		my $chip    = _text($device->{'chip_id'});
		my $address = _text($device->{'address'});
		my $name    = _text($device->{'name'});
		my $identity = length $chip ? $chip : length $address ? $address : $name;
		next unless length $identity;
		next if $seen{$identity}++;

		my $edt = _text($device->{'edt'}) || 'watch';
		my $port = _number($device->{'port'});
		$port = $WATCH_PORT unless defined $port && $port > 0 && $port <= 65535;
		my $pin = _number($device->{'pin'});
		$pin = $WATCH_PIN unless defined $pin && $pin <= 29;

		push @endpoints, {
			'id'         => 'watch:' . _slug($identity),
			'label'      => length(_label($host)) ? _label($host) : _label($name),
			'kind'       => 'blaster',
			'edt'        => $edt,
			# The store key is the chip id the remote row is written under; an
			# address-only watch still has a stable identity to key it by.
			'chip_id'    => length $chip ? $chip : $address,
			'address'    => $address,
			'port'       => 0 + $port,
			'relay_host' => _text($device->{'relay_host'}),
			'pins'       => [ 0 + $pin ],
			'configured' => (length $address || length $chip) ? 1 : 0,
			'source'     => 'watch',
		};
	}
	return @endpoints;
}

# The endpoints without their remote lists. Kept separate so a test can answer
# with a fixed set of boards and the read/write behaviour is exercised without
# a Pico or a watch on the desk.
sub stage_ir_discover {
	my @endpoints = ( _pico_endpoints(), _watch_endpoints() );
	return \@endpoints;
}

sub _remotes_array {
	my ($remotes) = @_;
	return [] unless ref $remotes eq 'HASH';
	my @list;
	for my $name ( sort keys %{$remotes} ) {
		my $entry = $remotes->{$name};
		next unless ref $entry eq 'HASH';
		push @list, {
			'name'       => $name,
			'pin'        => _number($entry->{'pin'}),
			'learned_at' => $entry->{'learned_at'},
			'pending'    => $entry->{'pending'} ? 1 : 0,
		};
	}
	return \@list;
}

sub stage_ir_endpoints {
	my $endpoints = stage_ir_discover();
	my @out;
	for my $endpoint ( @{ ref $endpoints eq 'ARRAY' ? $endpoints : [] } ) {
		next unless ref $endpoint eq 'HASH';
		my %copy = %{$endpoint};
		$copy{'configured'} = $copy{'configured'} ? 1 : 0;
		$copy{'pins'} = [ map { 0 + $_ } grep { defined $_ && !ref $_ } @{ ref $copy{'pins'} eq 'ARRAY' ? $copy{'pins'} : [] } ];
		$copy{'remotes'} = _remotes_array(
			&subs::remote_store_read($copy{'edt'}, $copy{'chip_id'})
		);
		push @out, \%copy;
	}
	return \@out;
}

sub stage_ir_endpoint {
	my ($id) = @_;
	$id = _text($id);
	return undef unless length $id;
	for my $endpoint ( @{ stage_ir_endpoints() } ) {
		return $endpoint if $endpoint->{'id'} eq $id;
	}
	return undef;
}

sub _unknown {
	my ($id) = @_;
	return {
		'ok'       => 0,
		'error'    => length _text($id) ? "unknown endpoint '$id'" : 'no endpoint named',
		'endpoint' => _text($id),
	};
}

sub _watch_unconfigured {
	my ($endpoint) = @_;
	return {
		'ok'       => 0,
		'sent'     => 0,
		'endpoint' => $endpoint->{'id'},
		'error'    => 'the watch endpoint has no address or chip id; configure it in Stage first',
	};
}

# POST /manager/stage/ir/learn
sub stage_ir_learn {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $id = _text($data->{'endpoint'});
	my $endpoint = stage_ir_endpoint($id);
	return _unknown($id) unless $endpoint;

	if ($endpoint->{'source'} ne 'pico' || $endpoint->{'kind'} ne 'receiver') {
		return {
			'ok'       => 0,
			'error'    => 'that endpoint only sends IR; choose a receiver to learn on',
			'endpoint' => $endpoint->{'id'},
		};
	}

	my $pin = _number($data->{'pin'});
	my $ms = _number($data->{'ms'});
	$ms = 5000 unless defined $ms;
	my $reply = &subs::remote_learn_start({
		'edt'     => $endpoint->{'edt'},
		'chip_id' => $endpoint->{'chip_id'},
		'pin'     => defined $pin ? $pin : $data->{'pin'},
		'ms'      => $ms,
	});
	$reply = {} unless ref $reply eq 'HASH';
	unless ($reply->{'ok'}) {
		return {
			'ok'       => 0,
			'error'    => _text($reply->{'error'}) || 'the learn window did not start',
			'endpoint' => $endpoint->{'id'},
			'pin'      => $pin,
			'ms'       => $ms,
		};
	}
	return {
		'ok'       => 1,
		'sent'     => $reply->{'sent'} ? 1 : 0,
		'endpoint' => $endpoint->{'id'},
		'pin'      => $pin,
		'ms'       => $ms,
	};
}

# NEC, built exactly as the watch's firmware does (jw/jw_16_ir.ino:
# jw_ir_nec_code / jw_ir_push_nec / jw_ir_push_nec_repeat). A manufacturer's
# code chart gives an address and a command; this turns the pair into the same
# comma-separated microseconds a learned raw remote carries, so a blaster with
# no receiver can store and replay it.
#
# An 8-bit address and command carry their complements; a wider pair packs as
# address | (command << 16). `bits` defaults 32 and clamps 1..32; `repeats`
# defaults 1 and clamps 1..10, and each extra repeat is a 40000us gap followed
# by the NEC repeat frame (9000/2250/560). The first frame is a 9000us mark, a
# 4500us space, `bits` LSB-first (560us mark then 1690us space for a 1 or 560us
# for a 0) and a 560us trailing mark.
sub _nec_legs {
	my ($code, $bits) = @_;
	my @legs = ( 9000, 4500 );                 # leader mark and space
	for my $i ( 0 .. $bits - 1 ) {
		push @legs, 560;
		push @legs, (($code >> $i) & 1) ? 1690 : 560;
	}
	push @legs, 560;                            # trailing mark
	return @legs;
}

sub _nec_code {
	my ($address, $command) = @_;
	$address = (0 + ($address // 0)) & 0xFFFFFFFF;
	$command = (0 + ($command // 0)) & 0xFFFFFFFF;
	if ($address <= 0xFF && $command <= 0xFF) {
		my $a = $address & 0xFF;
		my $c = $command & 0xFF;
		return $a | ((~$a & 0xFF) << 8) | ($c << 16) | ((~$c & 0xFF) << 24);
	}
	return ($address & 0xFFFF) | (($command & 0xFFFF) << 16);
}

sub stage_ir_nec_seq {
	my ($address, $command, $bits, $repeats) = @_;
	$bits = defined $bits ? 0 + $bits : 32;
	$bits = 1 if $bits < 1;
	$bits = 32 if $bits > 32;
	$repeats = defined $repeats ? 0 + $repeats : 1;
	$repeats = 1 if $repeats < 1;
	$repeats = 10 if $repeats > 10;

	my $code = _nec_code($address, $command);
	$code &= (1 << $bits) - 1 if $bits < 32;

	my @legs = _nec_legs($code, $bits);
	for ( my $r = 1; $r < $repeats; $r++ ) {
		push @legs, 40000;                      # the gap before a repeat frame
		push @legs, 9000, 2250, 560;            # NEC repeat frame
	}
	return join(',', @legs);
}

# Sony SIRC is a second protocol the watch's raw sender can carry: a 2400/600
# leader, then command bits (7 for 12-bit, 8 for 15/20-bit) LSB first, 5 device
# bits LSB first, and the extended bits of a 15/20-bit frame. A 0 bit is a 600us
# mark, a 1 bit a 1200us mark, every bit followed by a 600us space. The trailing
# mark matches the NEC frame's shape so the RMT builder pairs the halves the same
# way. The carrier is 40 kHz; the send path asks the watch for 38 kHz, which the
# Sony receiver's band accepts.
sub stage_ir_sirc_seq {
	my ($device, $command, $bits, $extended) = @_;
	$bits = 0 + ($bits // 12);
	$bits = 12 unless $bits == 12 || $bits == 15 || $bits == 20;
	$device = (0 + ($device // 0)) & 0x1F;
	$command = (0 + ($command // 0)) & 0xFF;
	$extended = 0 + ($extended // 0);
	my $command_bits = $bits == 12 ? 7 : 8;
	my $extended_bits = $bits == 12 ? 0 : ($bits == 15 ? 2 : 7);
	$extended &= (1 << $extended_bits) - 1 if $extended_bits;

	my @legs = ( 2400, 600 );
	for my $i ( 0 .. $command_bits - 1 ) {
		push @legs, (($command >> $i) & 1) ? 1200 : 600, 600;
	}
	for my $i ( 0 .. 4 ) {
		push @legs, (($device >> $i) & 1) ? 1200 : 600, 600;
	}
	for my $i ( 0 .. $extended_bits - 1 ) {
		push @legs, (($extended >> $i) & 1) ? 1200 : 600, 600;
	}
	push @legs, 600;                            # trailing mark
	return join(',', @legs);
}

# Samsung32 is a third protocol the watch's raw sender carries. A 4500/4500
# leader, then 32 bits LSB-first in four bytes: the 8-bit device, the second
# 8-bit address (the IRDB subdevice; the same as the device when absent), the
# 8-bit command and the command's complement. A 0 bit is a 560us mark and a
# 560us space, a 1 bit a 560us mark and a 1690us space; the frame ends with a
# 560us mark. A repeat re-sends the same frame after a 45000us gap. Carrier
# 38 kHz.
sub _samsung32_bits {
	my ($address, $command, $subaddress) = @_;
	my $raw = 0 + ($address // 0);
	my $device = $raw & 0xFF;
	my $second = defined $subaddress
		? ((0 + $subaddress) & 0xFF)
		: (($raw > 0xFF) ? (($raw >> 8) & 0xFF) : $device);
	my $code = (0 + ($command // 0)) & 0xFF;
	my @bytes = ( $device, $second, $code, (~$code) & 0xFF );
	my @bits;
	for my $byte ( @bytes ) {
		for my $i ( 0 .. 7 ) {
			push @bits, (($byte >> $i) & 1) ? 1 : 0;
		}
	}
	return @bits;
}

sub stage_ir_samsung32_seq {
	my ($address, $command, $subaddress, $repeats) = @_;
	$repeats = defined $repeats ? 0 + $repeats : 1;
	$repeats = 1 if $repeats < 1;
	$repeats = 10 if $repeats > 10;
	my @frame = ( 4500, 4500 );
	for my $bit ( _samsung32_bits($address, $command, $subaddress) ) {
		push @frame, 560, ($bit ? 1690 : 560);
	}
	push @frame, 560;
	my @legs = @frame;
	for ( my $r = 1; $r < $repeats; $r++ ) {
		push @legs, 45000;
		push @legs, @frame;
	}
	return join(',', @legs);
}

# Merge Manchester half-bit slots into raw mark/space durations. each slot is
# [state 'M'|'S', duration]; adjacent slots of the same state are merged.
sub _manchester_legs {
	my ($bits, $half, $leader) = @_;
	my @slots = @{ $leader || [] };
	for my $entry ( @{$bits} ) {
		my ($bit, $width) = ref $entry eq 'ARRAY' ? @{$entry} : ($entry, 1);
		my $len = $half * ($width || 1);
		if ($bit) {
			push @slots, [ 'M', $len ], [ 'S', $len ];
		}
		else {
			push @slots, [ 'S', $len ], [ 'M', $len ];
		}
	}
	my @legs;
	for my $slot ( @slots ) {
		my ($state, $len) = @{$slot};
		if ( @legs && $legs[-2] eq $state ) {
			$legs[-1] += $len;
		}
		else {
			push @legs, $state, $len;
		}
	}
	return map { $legs[$_ + 1] } grep { $_ % 2 == 0 } 0 .. $#legs;
}

# RC5 (Philips) is 14 Manchester-coded bits at a 36 kHz carrier: two start
# bits (1,1), a toggle bit, a 5-bit system address and a 6-bit command, all
# MSB-first. Each bit is 1778us (889us half-bits); a 1 is mark-then-space and
# a 0 space-then-mark, so adjacent equal halves merge. A repeat re-sends the
# frame after an 89000us gap.
sub stage_ir_rc5_seq {
	my ($system, $command, $toggle, $repeats) = @_;
	$system = (0 + ($system // 0)) & 0x1F;
	$command = (0 + ($command // 0)) & 0x3F;
	$toggle = $toggle ? 1 : 0;
	$repeats = defined $repeats ? 0 + $repeats : 1;
	$repeats = 1 if $repeats < 1;
	$repeats = 10 if $repeats > 10;
	my @bits = ( 1, 1, $toggle );
	for ( my $i = 4; $i >= 0; $i-- ) { push @bits, ($system >> $i) & 1; }
	for ( my $i = 5; $i >= 0; $i-- ) { push @bits, ($command >> $i) & 1; }
	my @frame = _manchester_legs(\@bits, 889);
	my @legs = @frame;
	for ( my $r = 1; $r < $repeats; $r++ ) {
		push @legs, 89000;
		push @legs, @frame;
	}
	return join(',', @legs);
}

# RC6 mode 0: a 2666/888 leader, then 21 Manchester-coded bits at a 36 kHz
# carrier (half-bit 444us): start bit 1, three mode bits 000, a double-width
# trailer/toggle bit, an 8-bit control (address) and an 8-bit information
# (command), all MSB-first. A repeat re-sends the frame after an 89000us gap.
sub stage_ir_rc6_seq {
	my ($control, $command, $toggle, $repeats) = @_;
	$control = (0 + ($control // 0)) & 0xFF;
	$command = (0 + ($command // 0)) & 0xFF;
	$toggle = $toggle ? 1 : 0;
	$repeats = defined $repeats ? 0 + $repeats : 1;
	$repeats = 1 if $repeats < 1;
	$repeats = 10 if $repeats > 10;
	my @bits = ( [ 1, 1 ], [ 0, 1 ], [ 0, 1 ], [ 0, 1 ], [ $toggle, 2 ] );
	for ( my $i = 7; $i >= 0; $i-- ) { push @bits, [ ($control >> $i) & 1, 1 ]; }
	for ( my $i = 7; $i >= 0; $i-- ) { push @bits, [ ($command >> $i) & 1, 1 ]; }
	my @frame = _manchester_legs(\@bits, 444, [ [ 'M', 2666 ], [ 'S', 888 ] ]);
	my @legs = @frame;
	for ( my $r = 1; $r < $repeats; $r++ ) {
		push @legs, 89000;
		push @legs, @frame;
	}
	return join(',', @legs);
}

# Read a NEC address/command out of the request. The converter clamps bits and
# repeats to their ranges, but a caller here is refused for a value that is not
# a whole number or is out of range, rather than silently corrected.
sub _nec_seq_from_data {
	my ($data) = @_;
	my $address = _text($data->{'address'});
	my $command = _text($data->{'command'});
	return { 'ok' => 0, 'error' => 'NEC needs an address' } unless length $address;
	return { 'ok' => 0, 'error' => 'NEC needs a command' } unless length $command;
	return { 'ok' => 0, 'error' => 'NEC address must be a whole number' }
		unless $address =~ /^\d+$/;
	return { 'ok' => 0, 'error' => 'NEC command must be a whole number' }
		unless $command =~ /^\d+$/;

	my $bits_in = _text($data->{'bits'});
	my $bits = 32;
	if (length $bits_in) {
		return { 'ok' => 0, 'error' => 'NEC bits must be a whole number' }
			unless $bits_in =~ /^\d+$/;
		$bits = 0 + $bits_in;
		return { 'ok' => 0, 'error' => 'NEC bits must be 1..32' }
			unless $bits >= 1 && $bits <= 32;
	}

	my $repeats_in = _text($data->{'repeats'});
	my $repeats = 1;
	if (length $repeats_in) {
		return { 'ok' => 0, 'error' => 'NEC repeats must be a whole number' }
			unless $repeats_in =~ /^\d+$/;
		$repeats = 0 + $repeats_in;
		return { 'ok' => 0, 'error' => 'NEC repeats must be 1..10' }
			unless $repeats >= 1 && $repeats <= 10;
	}

	return {
		'ok'  => 1,
		'seq' => stage_ir_nec_seq($address, $command, $bits, $repeats),
	};
}

# Read a Samsung32 device/address, command and optional subaddress out of the
# request. The word `address` is the 8-bit device or a 16-bit pair (device low,
# the second address high); `subaddress` overrides the second byte when given.
sub _samsung32_seq_from_data {
	my ($data) = @_;
	my $address = _text($data->{'address'});
	my $command = _text($data->{'command'});
	return { 'ok' => 0, 'error' => 'Samsung32 needs an address' } unless length $address;
	return { 'ok' => 0, 'error' => 'Samsung32 needs a command' } unless length $command;
	return { 'ok' => 0, 'error' => 'Samsung32 address must be a whole number' }
		unless $address =~ /^\d+$/;
	return { 'ok' => 0, 'error' => 'Samsung32 command must be a whole number' }
		unless $command =~ /^\d+$/;
	return { 'ok' => 0, 'error' => 'Samsung32 address must be 0..65535' }
		if $address + 0 > 65535;
	return { 'ok' => 0, 'error' => 'Samsung32 command must be 0..255' }
		if $command + 0 > 255;

	my $sub;
	my $sub_in = _text($data->{'subaddress'});
	if (length $sub_in) {
		return { 'ok' => 0, 'error' => 'Samsung32 subaddress must be a whole number' }
			unless $sub_in =~ /^\d+$/;
		return { 'ok' => 0, 'error' => 'Samsung32 subaddress must be 0..255' }
			if $sub_in + 0 > 255;
		$sub = 0 + $sub_in;
	}

	my $bits_in = _text($data->{'bits'});
	if (length $bits_in) {
		return { 'ok' => 0, 'error' => 'Samsung32 bits must be a whole number' }
			unless $bits_in =~ /^\d+$/;
		return { 'ok' => 0, 'error' => 'Samsung32 is 32 bits' }
			unless $bits_in + 0 == 32;
	}

	my $repeats_in = _text($data->{'repeats'});
	my $repeats = 1;
	if (length $repeats_in) {
		return { 'ok' => 0, 'error' => 'Samsung32 repeats must be a whole number' }
			unless $repeats_in =~ /^\d+$/;
		$repeats = 0 + $repeats_in;
		return { 'ok' => 0, 'error' => 'Samsung32 repeats must be 1..10' }
			unless $repeats >= 1 && $repeats <= 10;
	}

	return {
		'ok'  => 1,
		'seq' => stage_ir_samsung32_seq($address, $command, $sub, $repeats),
	};
}

sub _rc5_seq_from_data {
	my ($data) = @_;
	my $address = _text($data->{'address'});
	my $command = _text($data->{'command'});
	return { 'ok' => 0, 'error' => 'RC5 needs an address' } unless length $address;
	return { 'ok' => 0, 'error' => 'RC5 needs a command' } unless length $command;
	return { 'ok' => 0, 'error' => 'RC5 address must be a whole number' }
		unless $address =~ /^\d+$/;
	return { 'ok' => 0, 'error' => 'RC5 command must be a whole number' }
		unless $command =~ /^\d+$/;
	return { 'ok' => 0, 'error' => 'RC5 address must be 0..31' } if $address + 0 > 31;
	return { 'ok' => 0, 'error' => 'RC5 command must be 0..63' } if $command + 0 > 63;
	my $toggle_in = _text($data->{'toggle'});
	my $toggle = 0;
	if ( length $toggle_in ) {
		return { 'ok' => 0, 'error' => 'RC5 toggle must be 0 or 1' }
			unless $toggle_in =~ /^[01]$/;
		$toggle = 0 + $toggle_in;
	}
	my $bits_in = _text($data->{'bits'});
	if ( length $bits_in ) {
		return { 'ok' => 0, 'error' => 'RC5 bits must be a whole number' }
			unless $bits_in =~ /^\d+$/;
		return { 'ok' => 0, 'error' => 'RC5 is 14 bits' } unless $bits_in + 0 == 14;
	}
	my $repeats_in = _text($data->{'repeats'});
	my $repeats = 1;
	if ( length $repeats_in ) {
		return { 'ok' => 0, 'error' => 'RC5 repeats must be a whole number' }
			unless $repeats_in =~ /^\d+$/;
		$repeats = 0 + $repeats_in;
		return { 'ok' => 0, 'error' => 'RC5 repeats must be 1..10' }
			unless $repeats >= 1 && $repeats <= 10;
	}
	return {
		'ok'  => 1,
		'seq' => stage_ir_rc5_seq($address, $command, $toggle, $repeats),
	};
}

sub _rc6_seq_from_data {
	my ($data) = @_;
	my $address = _text($data->{'address'});
	my $command = _text($data->{'command'});
	return { 'ok' => 0, 'error' => 'RC6 needs an address' } unless length $address;
	return { 'ok' => 0, 'error' => 'RC6 needs a command' } unless length $command;
	return { 'ok' => 0, 'error' => 'RC6 address must be a whole number' }
		unless $address =~ /^\d+$/;
	return { 'ok' => 0, 'error' => 'RC6 command must be a whole number' }
		unless $command =~ /^\d+$/;
	return { 'ok' => 0, 'error' => 'RC6 address must be 0..255' } if $address + 0 > 255;
	return { 'ok' => 0, 'error' => 'RC6 command must be 0..255' } if $command + 0 > 255;
	my $toggle_in = _text($data->{'toggle'});
	my $toggle = 0;
	if ( length $toggle_in ) {
		return { 'ok' => 0, 'error' => 'RC6 toggle must be 0 or 1' }
			unless $toggle_in =~ /^[01]$/;
		$toggle = 0 + $toggle_in;
	}
	my $bits_in = _text($data->{'bits'});
	if ( length $bits_in ) {
		return { 'ok' => 0, 'error' => 'RC6 bits must be a whole number' }
			unless $bits_in =~ /^\d+$/;
		return { 'ok' => 0, 'error' => 'RC6 is 21 bits' } unless $bits_in + 0 == 21;
	}
	my $repeats_in = _text($data->{'repeats'});
	my $repeats = 1;
	if ( length $repeats_in ) {
		return { 'ok' => 0, 'error' => 'RC6 repeats must be a whole number' }
			unless $repeats_in =~ /^\d+$/;
		$repeats = 0 + $repeats_in;
		return { 'ok' => 0, 'error' => 'RC6 repeats must be 1..10' }
			unless $repeats >= 1 && $repeats <= 10;
	}
	return {
		'ok'  => 1,
		'seq' => stage_ir_rc6_seq($address, $command, $toggle, $repeats),
	};
}

# POST /manager/stage/ir/save
#
# The capture itself lives in the remote store already (a pending Pico capture
# is written there by /watch/ir). A save names it; with no `seq` it re-saves the
# capture already under that name, and `from` lets the page rename a pending
# entry in one call (the old name is dropped after the new one is stored).
#
# A caller may instead name a NEC or Samsung32 address and command; the
# sequence is built here and saved as an ordinary named remote, so the
# pasted-raw path and the code-chart path both land in the same store.
sub stage_ir_save {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $id = _text($data->{'endpoint'});
	my $endpoint = stage_ir_endpoint($id);
	return _unknown($id) unless $endpoint;

	my $name = _text($data->{'name'});
	return {
		'ok'       => 0,
		'error'    => 'name required',
		'endpoint' => $endpoint->{'id'},
	} unless length $name;

	my $seq = _text($data->{'seq'});

	# A NEC code chart gives an address and a command, not a raw sequence. Build
	# the same frame the watch would from the same pair; any other named protocol
	# is refused rather than treating its fields as a raw sequence.
	my $protocol_text = _text($data->{'protocol'});
	my $protocol = lc $protocol_text;
	my $built;
	if ($protocol eq 'nec') {
		$built = _nec_seq_from_data($data);
	}
	elsif ($protocol eq 'samsung32' || $protocol eq 'samsung') {
		$built = _samsung32_seq_from_data($data);
	}
	elsif ($protocol eq 'rc5') {
		$built = _rc5_seq_from_data($data);
	}
	elsif ($protocol eq 'rc6') {
		$built = _rc6_seq_from_data($data);
	}
	elsif (length $protocol) {
		return {
			'ok'       => 0,
			'error'    => "unknown IR protocol '$protocol_text'",
			'endpoint' => $endpoint->{'id'},
			'name'     => $name,
		};
	}
	if ($built) {
		unless ($built->{'ok'}) {
			return {
				'ok'       => 0,
				'error'    => $built->{'error'},
				'endpoint' => $endpoint->{'id'},
				'name'     => $name,
			};
		}
		$seq = $built->{'seq'};
	}

	my $pin = _number($data->{'pin'});
	my $from = _text($data->{'from'});
	$from = _text($data->{'old_name'}) unless length $from;

	my $stored = &subs::remote_store_read($endpoint->{'edt'}, $endpoint->{'chip_id'});
	my $source = length $from && ref $stored->{$from} eq 'HASH'
		? $stored->{$from}
		: ref $stored->{$name} eq 'HASH' ? $stored->{$name} : undef;

	# The watch has one emitter: its saved remotes always name that pin, whatever
	# pin the capture was learned on. A Pico keeps the pin it was given.
	if ($endpoint->{'source'} eq 'watch') {
		$pin = _number($endpoint->{'pins'}[0]);
		$pin = $WATCH_PIN unless defined $pin && $pin <= 29;
	}
	elsif (!defined $pin && ref $source eq 'HASH') {
		$pin = _number($source->{'pin'});
	}
	$seq = _text($source->{'seq'}) if !length $seq && ref $source eq 'HASH';

	my $added = &subs::remote_store_add({
		'edt'     => $endpoint->{'edt'},
		'chip_id' => $endpoint->{'chip_id'},
		'pin'     => defined $pin ? $pin : $data->{'pin'},
		'seq'     => $seq,
		'name'    => $name,
	});
	$added = {} unless ref $added eq 'HASH';
	unless ($added->{'ok'}) {
		return {
			'ok'       => 0,
			'error'    => _text($added->{'error'}) || 'the remote was not saved',
			'endpoint' => $endpoint->{'id'},
			'name'     => $name,
		};
	}

	my $remotes = ref $added->{'remotes'} eq 'HASH'
		? { %{ $added->{'remotes'} } }
		: &subs::remote_store_read($endpoint->{'edt'}, $endpoint->{'chip_id'});
	if (length $from && $from ne $name) {
		my $removed = &subs::remote_store_delete({
			'edt'     => $endpoint->{'edt'},
			'chip_id' => $endpoint->{'chip_id'},
			'name'    => $from,
		});
		if (ref $removed eq 'HASH' && ref $removed->{'remotes'} eq 'HASH') {
			$remotes = $removed->{'remotes'};
		}
		else {
			delete $remotes->{$from};
		}
	}

	return {
		'ok'       => 1,
		'endpoint' => $endpoint->{'id'},
		'name'     => _text($added->{'name'}) || $name,
		'remotes'  => _remotes_array($remotes),
	};
}

# The read-only picture behind a watch send: the LAN address the endpoint holds,
# the last Bluetooth sighting this machine has (with its age), whether this
# machine can drive the bridge and whether the watch is paired to it, and the
# machine the operator door names. It writes nothing; it reports the same state
# the sender reads, so a failure can say which road is stale instead of only
# "the watch did not answer".
sub _ir_preflight {
	my ($endpoint) = @_;
	return undef unless ref $endpoint eq 'HASH' && ($endpoint->{'source'} // '') eq 'watch';
	my $edt = _text($endpoint->{'edt'}) || 'watch';
	my $chip_id = _text($endpoint->{'chip_id'});
	my $address = _text($endpoint->{'address'});
	my $out = {
		'source'         => 'watch',
		'address'        => $address,
		'port'           => _number($endpoint->{'port'}),
		'relay_host'     => _text($endpoint->{'relay_host'}),
		'bridge_capable' => eval { &subs::ble_bridge_capable() ? 1 : 0 } || 0,
		'this_homebase'  => eval { &subs::ble_owns($edt, $chip_id) ? 1 : 0 } || 0,
	};
	my $specs = eval { &subs::ble_device_specs($edt, $chip_id) };
	$out->{'homebase'} = _text($specs->{'computer'}) if ref $specs eq 'HASH';
	my $sighting = eval { &subs::ble_chip_record($chip_id) };
	if (ref $sighting eq 'HASH' && length _text($sighting->{'id'})) {
		my $seen = 0 + ($sighting->{'ble_seen'} || $sighting->{'server_time'} || 0);
		my $now = eval { &subs::rightNow() } || 0;
		my $ip = _text($sighting->{'ip'});
		$out->{'sighting'} = {
			'ip'        => $ip,
			'mac'       => _text($sighting->{'bluetooth'}),
			'last_seen' => $seen,
			'age_ms'    => ($seen && $now && $now >= $seen) ? ($now - $seen) : undef,
		};
		$out->{'address_stale'} = (length $ip && length $address && $ip ne $address) ? 1 : 0;
		my $window = eval { &subs::ble_presence_window() } || 7200000;
		$out->{'sighting_stale'} = ($seen && $now && ($now - $seen) > $window) ? 1 : 0;
	}
	else {
		$out->{'sighting_missing'} = 1;
	}
	return $out;
}

# POST /manager/stage/ir/send
sub stage_ir_send {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $id = _text($data->{'endpoint'});
	my $endpoint = stage_ir_endpoint($id);
	return _unknown($id) unless $endpoint;
	my $preflight = _ir_preflight($endpoint);
	my %preflight = $preflight ? ('preflight' => $preflight) : ();

	my $name = _text($data->{'name'});
	return {
		'ok'       => 0,
		'sent'     => 0,
		'error'    => 'name required',
		'endpoint' => $endpoint->{'id'},
		%preflight,
	} unless length $name;

	if ($endpoint->{'kind'} ne 'blaster') {
		return {
			'ok'       => 0,
			'sent'     => 0,
			'error'    => 'that endpoint only receives IR; choose a blaster to send',
			'endpoint' => $endpoint->{'id'},
			'name'     => $name,
			'pin'      => _number($endpoint->{'pins'}[0]),
			%preflight,
		};
	}

	my $request = {
		'edt'     => $endpoint->{'edt'},
		'chip_id' => $endpoint->{'chip_id'},
		'name'    => $name,
	};
	if ($endpoint->{'source'} eq 'watch') {
		unless ($endpoint->{'configured'}) {
			my $unconfigured = _watch_unconfigured($endpoint);
			$unconfigured->{'preflight'} = $preflight if $preflight;
			return $unconfigured;
		}
		# Dial the watch's own relay, not the board's WebServer: the address and
		# port ride the endpoint, and remote_send_http honours them. When the watch
		# is paired to a phone instead, relay_host names the peer whose BLE bridge
		# carries the same `ir` message.
		$request->{'address'} = _text($endpoint->{'address'});
		$request->{'port'} = _number($endpoint->{'port'});
		$request->{'relay_host'} = _text($endpoint->{'relay_host'})
			if length _text($endpoint->{'relay_host'});
	}

	my $reply = eval { &subs::remote_send($request) };
	if ($@) {
		my $error = "$@";
		$error =~ s/\s+\z//;
		return {
			'ok'       => 0,
			'sent'     => 0,
			'error'    => 'the IR sender failed: ' . $error,
			'endpoint' => $endpoint->{'id'},
			'name'     => $name,
			%preflight,
		};
	}
	$reply = {} unless ref $reply eq 'HASH';
	my $result = {
		'ok'       => $reply->{'ok'} ? 1 : 0,
		'sent'     => $reply->{'sent'} ? 1 : 0,
		'endpoint' => $endpoint->{'id'},
		'name'     => $name,
		'pin'      => _number($reply->{'pin'}),
		%preflight,
	};
	$result->{'error'} = _text($reply->{'error'})
		if length _text($reply->{'error'});
	$result->{'via'} = _text($reply->{'via'}) if length _text($reply->{'via'});
	if (!$result->{'ok'} && !length($result->{'error'} // '')) {
		$result->{'error'} = 'the remote was not sent';
	}
	elsif ($result->{'ok'} && !$result->{'sent'}) {
		$result->{'error'} = $endpoint->{'source'} eq 'watch'
			? 'the watch did not answer'
			: 'the board did not answer';
	}
	return $result;
}

# The candidates the Remote pill's Learn search tries, in order: the code
# store's own Power rows for the selected brand/kind first (so a brand with a
# real source uses it), then the built-in common set. Regenerated from the
# request each step; only the step index carries between calls.
sub stage_ir_probe_candidates {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $brand = lc _text($data->{'brand'});
	my $kind  = lc _text($data->{'kind'});
	my @out;
	my %seen;

	if (length $brand) {
		my @kinds = $kind eq 'screen' ? ( 'screen', 'tv' ) : ( length $kind ? ($kind) : () );
		my $sql = 'select * from stage_remote_code where lower(brand) = ? '
			. (@kinds ? 'and lower(kind) in (' . join(',', ('?') x scalar @kinds) . ') ' : '')
			. 'and (lower(label) like ? or lower(button) like ?) order by model, button limit 24';
		my $rows = eval {
			&subs::db_query($sql, $brand, @kinds, '%power%', '%power%')->hashes;
		} || [];
		my %source;
		for my $row ( @{$rows} ) {
			next unless ref $row eq 'HASH';
			my $key = _text($row->{'source_uuid'}) || _text($row->{'model'});
			next if length $key && $source{$key}++;
			my $protocol = _text($row->{'protocol'}) || 'NEC';
			my $seq = _text($row->{'seq'});
			if (!length $seq) {
				next unless lc $protocol eq 'nec';
				$seq = stage_ir_nec_seq(
					$row->{'address'}, $row->{'command'},
					$row->{'bits'} // 32, $row->{'repeats'} // 1,
				);
			}
			next unless length $seq;
			next if $seen{$seq}++;
			my $name = _text($row->{'label'}) || _text($row->{'button'}) || 'Power';
			my $model = _text($row->{'model'});
			push @out, {
				'label'    => (length $model ? $model . ' ' : '') . $name,
				'name'     => $name,
				'protocol' => $protocol,
				'address'  => 0 + ($row->{'address'} // 0),
				'command'  => 0 + ($row->{'command'} // 0),
				'bits'     => 0 + ($row->{'bits'} // 32),
				'repeats'  => 0 + ($row->{'repeats'} // 1),
				'seq'      => $seq,
			};
			last if scalar @out >= 6;
		}
	}

	my @common = @PROBE_COMMON;
	@common = grep { index(lc($_->{'label'}), 'polaroid') < 0 } @common
		if length $brand && $brand ne 'polaroid';
	for my $common ( @common ) {
		my %candidate = %{$common};
		$candidate{'bits'} = 32 unless defined $candidate{'bits'};
		$candidate{'repeats'} = 1 unless defined $candidate{'repeats'};
		$candidate{'name'} = 'Power' unless defined $candidate{'name'};
		$candidate{'seq'} = stage_ir_nec_seq(
			$candidate{'address'}, $candidate{'command'},
			$candidate{'bits'}, $candidate{'repeats'},
		) unless length($candidate{'seq'} // '') || !defined $candidate{'address'};
		next unless length($candidate{'seq'} // '');
		next if $seen{$candidate{'seq'}}++;
		push @out, \%candidate;
	}
	return \@out;
}

# POST /manager/stage/ir/probe
#
# Try one candidate from the Learn search. The page calls this with the next
# step and stops on the code the device answered; nothing is stored until the
# user saves that candidate as the remote.
sub stage_ir_probe {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $id = _text($data->{'endpoint'});
	my $endpoint = stage_ir_endpoint($id);
	return _unknown($id) unless $endpoint;
	if ($endpoint->{'kind'} ne 'blaster') {
		return {
			'ok'    => 0,
			'done'  => 1,
			'error' => 'that endpoint only receives IR; choose a blaster to search',
		};
	}

	my $candidates = stage_ir_probe_candidates($data);
	my $total = scalar @{$candidates};
	my $step = _number($data->{'step'});
	$step = 0 unless defined $step && $step >= 0;
	return {
		'ok'    => 0,
		'done'  => 1,
		'total' => $total,
		'error' => 'no more codes to try',
	} if $step >= $total;

	my $candidate = $candidates->[$step];
	my $preflight = _ir_preflight($endpoint);
	my $request = {
		'edt'     => $endpoint->{'edt'},
		'chip_id' => $endpoint->{'chip_id'},
		'pin'     => _number($endpoint->{'pins'}[0]),
		'seq'     => $candidate->{'seq'},
		'name'    => $candidate->{'label'},
	};
	if ($endpoint->{'source'} eq 'watch') {
		unless ($endpoint->{'configured'}) {
			my $unconfigured = _watch_unconfigured($endpoint);
			$unconfigured->{'preflight'} = $preflight if $preflight;
			$unconfigured->{'total'} = $total;
			return $unconfigured;
		}
		$request->{'address'} = _text($endpoint->{'address'});
		$request->{'port'} = _number($endpoint->{'port'});
		$request->{'relay_host'} = _text($endpoint->{'relay_host'})
			if length _text($endpoint->{'relay_host'});
	}

	my $reply = eval { &subs::remote_send_seq($request) };
	if ($@) {
		my $error = "$@";
		$error =~ s/\s+\z//;
		return {
			'ok'        => 0,
			'sent'      => 0,
			'endpoint'  => $endpoint->{'id'},
			'step'      => $step,
			'total'     => $total,
			'next'      => $step + 1,
			'done'      => ($step + 1 >= $total) ? 1 : 0,
			'candidate' => $candidate,
			'error'     => 'the IR sender failed: ' . $error,
			($preflight ? ('preflight' => $preflight) : ()),
		};
	}
	$reply = {} unless ref $reply eq 'HASH';
	my $result = {
		'ok'        => $reply->{'ok'} ? 1 : 0,
		'sent'      => $reply->{'sent'} ? 1 : 0,
		'endpoint'  => $endpoint->{'id'},
		'step'      => $step,
		'total'     => $total,
		'next'      => $step + 1,
		'done'      => ($step + 1 >= $total) ? 1 : 0,
		'candidate' => $candidate,
		'pin'       => _number($reply->{'pin'}),
	};
	$result->{'error'} = _text($reply->{'error'}) if length _text($reply->{'error'});
	$result->{'via'} = _text($reply->{'via'}) if length _text($reply->{'via'});
	$result->{'preflight'} = $preflight if $preflight;
	if (!$result->{'ok'} && !length($result->{'error'} // '')) {
		$result->{'error'} = 'the code was not sent';
	}
	elsif ($result->{'ok'} && !$result->{'sent'}) {
		$result->{'error'} = $endpoint->{'source'} eq 'watch'
			? 'the watch did not answer'
			: 'the board did not answer';
	}
	return $result;
}

# The legs of a raw IR sequence as whole numbers, for the verify comparison.
sub _seq_legs {
	my ($seq) = @_;
	return () unless defined $seq && !ref $seq && length $seq;
	return map { 0 + $_ } grep { /^\d+$/ && $_ > 0 }
		map { s/^\s+|\s+$//gr } split /,/, "$seq";
}

# Compare a captured sequence to the one sent. The Pico's receiver reports in
# its own ticks and can lose a trailing leg, so the lengths may differ by one or
# two; every other leg must be within 20% (at least 150 us). A single outlier is
# tolerated, which keeps a trailing gap or a rounding step from failing a send
# the person just watched work.
sub stage_ir_seq_match {
	my ($sent, $got) = @_;
	my @a = _seq_legs($sent);
	my @b = _seq_legs($got);
	my %base = (
		'sent_legs'    => scalar @a,
		'capture_legs' => scalar @b,
	);
	return { %base, 'match' => 0, 'error' => 'no sequence to compare' } unless @a && @b;
	return { %base, 'match' => 0, 'error' => 'the lengths differ too much' }
		if abs(scalar(@a) - scalar(@b)) > 2;
	my $n = @a < @b ? scalar @a : scalar @b;
	my $bad = 0;
	for my $i ( 0 .. $n - 1 ) {
		my $x = $a[$i];
		my $y = $b[$i];
		my $tol = 0.20 * ($x > $y ? $x : $y);
		$tol = 150 if $tol < 150;
		$bad++ if abs($x - $y) > $tol;
	}
	my $score = $n ? 1 - ($bad / $n) : 0;
	return {
		%base,
		'match'      => ($bad <= 1 && $score >= 0.9) ? 1 : 0,
		'mismatched' => $bad,
		'score'      => 0 + sprintf('%.2f', $score),
	};
}

# POST /manager/stage/ir/verify
#
# The Pico's side of the emitter check: start a learn window on the receiver,
# send the selected stored remote through the blaster, and later compare the
# captured sequence to the sent one. The finish phase removes the capture it
# compared, so a verify never leaves a pending remote behind.
sub stage_ir_verify {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $phase = lc _text($data->{'phase'}) || 'start';
	my $blaster = stage_ir_endpoint(_text($data->{'blaster'}));
	my $receiver = stage_ir_endpoint(_text($data->{'receiver'}));
	return _unknown(_text($data->{'blaster'})) unless $blaster;
	return { 'ok' => 0, 'error' => 'choose a Pico receiver to verify with' } unless $receiver;

	if ($phase eq 'finish') {
		my $sent = _text($data->{'sent'});
		return { 'ok' => 0, 'error' => 'no sent sequence to compare' } unless length $sent;
		my $capture_name = _text($data->{'capture_name'});
		my $capture_seq = _text($data->{'capture'});
		if (!length $capture_seq && length $capture_name && $receiver->{'source'} eq 'pico') {
			my $stored = &subs::remote_store_read($receiver->{'edt'}, $receiver->{'chip_id'});
			my $entry = ref $stored->{$capture_name} eq 'HASH' ? $stored->{$capture_name} : undef;
			$capture_seq = _text($entry->{'seq'}) if $entry;
		}
		my $comparison = stage_ir_seq_match($sent, $capture_seq);
		if (length $capture_name && $receiver->{'source'} eq 'pico') {
			eval {
				&subs::remote_store_delete({
					'edt'     => $receiver->{'edt'},
					'chip_id' => $receiver->{'chip_id'},
					'name'    => $capture_name,
				});
			};
		}
		return {
			'ok'         => 1,
			'phase'      => 'finish',
			'match'      => $comparison->{'match'} ? 1 : 0,
			'comparison' => $comparison,
			'sent'       => $sent,
			'capture'    => $capture_seq,
			'remote'     => _text($data->{'name'}),
		};
	}

	if ($blaster->{'kind'} ne 'blaster') {
		return { 'ok' => 0, 'error' => 'choose a blaster to send from' };
	}
	if ($receiver->{'source'} ne 'pico' || $receiver->{'kind'} ne 'receiver') {
		return { 'ok' => 0, 'error' => 'choose a Pico receiver to verify with' };
	}
	my $name = _text($data->{'name'});
	return { 'ok' => 0, 'error' => 'choose a stored remote to send' } unless length $name;
	my $stored = &subs::remote_store_read($blaster->{'edt'}, $blaster->{'chip_id'});
	my $entry = ref $stored->{$name} eq 'HASH' ? $stored->{$name} : undef;
	return { 'ok' => 0, 'error' => 'that remote is not stored on the blaster' } unless $entry;
	my $seq = _text($entry->{'seq'});
	return { 'ok' => 0, 'error' => 'that remote has no sequence' } unless length $seq;
	my $pin = defined $entry->{'pin'} ? $entry->{'pin'} : $blaster->{'pins'}[0];

	my $rx_pin = _number($data->{'pin'});
	$rx_pin = _number($receiver->{'pins'}[0]) unless defined $rx_pin;
	my $ms = _number($data->{'ms'});
	$ms = 3000 unless defined $ms && $ms >= 500 && $ms <= 10000;
	my $learn = stage_ir_learn({
		'endpoint' => $receiver->{'id'},
		'pin'      => $rx_pin,
		'ms'       => $ms,
	});
	return $learn unless $learn->{'ok'};

	my $request = {
		'edt'     => $blaster->{'edt'},
		'chip_id' => $blaster->{'chip_id'},
		'pin'     => $pin,
		'seq'     => $seq,
		'name'    => $name,
	};
	if ($blaster->{'source'} eq 'watch') {
		return _watch_unconfigured($blaster) unless $blaster->{'configured'};
		$request->{'address'} = _text($blaster->{'address'});
		$request->{'port'} = _number($blaster->{'port'});
		$request->{'relay_host'} = _text($blaster->{'relay_host'})
			if length _text($blaster->{'relay_host'});
	}
	my $reply = eval { &subs::remote_send_seq($request) };
	$reply = {} unless ref $reply eq 'HASH';
	my $result = {
		'ok'           => $reply->{'ok'} ? 1 : 0,
		'phase'        => 'start',
		'sent'         => $seq,
		'pin'          => $pin,
		'remote'       => $name,
		'receiver'     => $receiver->{'id'},
		'receiver_pin' => $rx_pin,
		'capture_ms'   => $ms,
		'sent_ok'      => $reply->{'sent'} ? 1 : 0,
		'receiver_started' => $learn->{'sent'} ? 1 : 0,
	};
	$result->{'via'} = _text($reply->{'via'}) if length _text($reply->{'via'});
	$result->{'error'} = _text($reply->{'error'}) if length _text($reply->{'error'});
	return $result;
}

# POST /manager/stage/ir/delete
sub stage_ir_delete {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $id = _text($data->{'endpoint'});
	my $endpoint = stage_ir_endpoint($id);
	return _unknown($id) unless $endpoint;

	my $name = _text($data->{'name'});
	my $removed = &subs::remote_store_delete({
		'edt'     => $endpoint->{'edt'},
		'chip_id' => $endpoint->{'chip_id'},
		'name'    => $name,
	});
	$removed = {} unless ref $removed eq 'HASH';
	unless ($removed->{'ok'}) {
		return {
			'ok'       => 0,
			'error'    => _text($removed->{'error'}) || 'the remote was not deleted',
			'endpoint' => $endpoint->{'id'},
		};
	}
	my $remotes = ref $removed->{'remotes'} eq 'HASH'
		? $removed->{'remotes'}
		: &subs::remote_store_read($endpoint->{'edt'}, $endpoint->{'chip_id'});
	return {
		'ok'       => 1,
		'endpoint' => $endpoint->{'id'},
		'remotes'  => _remotes_array($remotes),
	};
}

1;
