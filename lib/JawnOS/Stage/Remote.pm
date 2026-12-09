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

# POST /manager/stage/ir/save
#
# The capture itself lives in the remote store already (a pending Pico capture
# is written there by /watch/ir). A save names it; with no `seq` it re-saves the
# capture already under that name, and `from` lets the page rename a pending
# entry in one call (the old name is dropped after the new one is stored).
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

# POST /manager/stage/ir/send
sub stage_ir_send {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $id = _text($data->{'endpoint'});
	my $endpoint = stage_ir_endpoint($id);
	return _unknown($id) unless $endpoint;

	my $name = _text($data->{'name'});
	return {
		'ok'       => 0,
		'sent'     => 0,
		'error'    => 'name required',
		'endpoint' => $endpoint->{'id'},
	} unless length $name;

	if ($endpoint->{'kind'} ne 'blaster') {
		return {
			'ok'       => 0,
			'sent'     => 0,
			'error'    => 'that endpoint only receives IR; choose a blaster to send',
			'endpoint' => $endpoint->{'id'},
			'name'     => $name,
			'pin'      => _number($endpoint->{'pins'}[0]),
		};
	}

	my $request = {
		'edt'     => $endpoint->{'edt'},
		'chip_id' => $endpoint->{'chip_id'},
		'name'    => $name,
	};
	if ($endpoint->{'source'} eq 'watch') {
		return _watch_unconfigured($endpoint) unless $endpoint->{'configured'};
		# Dial the watch's own relay, not the board's WebServer: the address and
		# port ride the endpoint, and remote_send_http honours them.
		$request->{'address'} = _text($endpoint->{'address'});
		$request->{'port'} = _number($endpoint->{'port'});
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
		};
	}
	$reply = {} unless ref $reply eq 'HASH';
	my $result = {
		'ok'       => $reply->{'ok'} ? 1 : 0,
		'sent'     => $reply->{'sent'} ? 1 : 0,
		'endpoint' => $endpoint->{'id'},
		'name'     => $name,
		'pin'      => _number($reply->{'pin'}),
	};
	$result->{'error'} = _text($reply->{'error'})
		if length _text($reply->{'error'});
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
