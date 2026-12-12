package subs;

# Remotes: the IR sequences a board has learned. A board captures a burst and
# POSTs it to /watch/ir; this layer keeps those captures as named entries on the
# board's own settings row and replays one on demand. The entry lives beside the
# board (settings: app => edt, setting => 'remotes', subsetting => chip_id) so
# it travels with the device record exactly like its operator_door, and a board
# that is not listening over /device/ws is still reached on its HTTP output
# route. Delivery reuses the same road the output commands use: the socket
# frame first, then the board's route.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use Mojo::JSON qw(decode_json encode_json);
use Mojo::UserAgent;

# File-scope state owned by subroutines.pl, in this same package.
our $config;
our $log;

my $SETTING = 'remotes';
my $MAX_SEQ = 512;
my $MAX_NAME = 60;

sub remote_store_read {
	# The board's learned remotes, keyed by name. Absent, malformed or empty is
	# an empty hashref so every caller can index it without a guard.
	my ($edt, $chip_id) = @_;
	$edt = 'microcontroller' unless defined $edt && length $edt;
	return {} unless defined $chip_id && length $chip_id;
	my $raw = &subs::setting_grabber({ app => $edt, setting => $SETTING, subsetting => $chip_id });
	return {} unless defined $raw && length $raw;
	my $remotes = eval { decode_json($raw) };
	return (ref $remotes eq 'HASH') ? $remotes : {};
}

sub remote_store_save {
	# One write, so add and delete can never disagree about the key.
	my ($edt, $chip_id, $remotes) = @_;
	$edt = 'microcontroller' unless defined $edt && length $edt;
	return 0 unless defined $chip_id && length $chip_id && ref $remotes eq 'HASH';
	&subs::setting_setter({
		app        => $edt,
		setting    => $SETTING,
		subsetting => $chip_id,
		value      => encode_json($remotes),
	});
	return 1;
}

sub remote_pin_app {
	# Which app, if any, is already wired to this pin on this board. A capture
	# for an unwired pin is stored anyway; it just carries no app yet.
	my ($edt, $chip_id, $pin) = @_;
	return '' unless defined $pin && $pin =~ /^\d+$/;
	my $raw = eval { &subs::setting_grabber({ app => $edt, setting => 'operator_door', subsetting => $chip_id }) };
	return '' unless defined $raw && length $raw;
	my $op_d = eval { decode_json($raw) };
	return '' unless ref $op_d eq 'HASH';
	foreach my $key (sort keys %{$op_d}) {
		next if $key =~ /^__/;
		my $entry = $op_d->{$key};
		next unless ref $entry eq 'HASH';
		next unless defined $entry->{'numero'} && $entry->{'numero'} eq $pin;
		return $entry->{'app'} // '';
	}
	# Older rows do not carry numero; the pin is the tail of the key.
	foreach my $key (sort keys %{$op_d}) {
		next if $key =~ /^__/;
		next unless $key =~ /\Q$pin\E$/;
		my $entry = $op_d->{$key};
		next unless ref $entry eq 'HASH';
		return $entry->{'app'} // '';
	}
	return '';
}

sub remote_store_add {
	# Accept a capture under a person's name. The name is the key, so it is
	# trimmed and must survive as something a person can say (not whitespace,
	# not a paragraph). The seq is the board's comma-separated duration list.
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $edt = $data->{'edt'} || 'microcontroller';
	my $chip_id = $data->{'chip_id'} || '';
	return { ok => 0, error => 'no chip' } unless defined $chip_id && length $chip_id;

	my $name = defined $data->{'name'} ? $data->{'name'} : '';
	$name =~ s/^\s+//;
	$name =~ s/\s+$//;
	return { ok => 0, error => 'name required' } unless length $name;
	return { ok => 0, error => 'name too long' } if length($name) > $MAX_NAME;

	my $pin = $data->{'pin'};
	return { ok => 0, error => 'pin must be 0..29' }
		unless defined $pin && $pin =~ /^\d+$/ && $pin <= 29;

	my $seq = &remote_seq_clean($data->{'seq'});
	return { ok => 0, error => 'seq needs numbers' } unless defined $seq;

	my $remotes = &remote_store_read($edt, $chip_id);
	my $entry = {
		seq        => $seq,
		pin        => 0 + $pin,
		app        => &remote_pin_app($edt, $chip_id, $pin),
		learned_at => &subs::rightNow(),
	};
	$entry->{'pending'} = 1 if $data->{'pending'};
	$remotes->{$name} = $entry;
	&remote_store_save($edt, $chip_id, $remotes);
	return { ok => 1, name => $name, remotes => $remotes };
}

sub remote_store_delete {
	# Remove only the entry named; everything else on the board stays as it was.
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $edt = $data->{'edt'} || 'microcontroller';
	my $chip_id = $data->{'chip_id'} || '';
	return { ok => 0, error => 'no chip' } unless defined $chip_id && length $chip_id;

	my $name = defined $data->{'name'} ? $data->{'name'} : '';
	$name =~ s/^\s+//;
	$name =~ s/\s+$//;
	return { ok => 0, error => 'name required' } unless length $name;

	my $remotes = &remote_store_read($edt, $chip_id);
	return { ok => 0, error => 'unknown remote' } unless exists $remotes->{$name};
	delete $remotes->{$name};
	&remote_store_save($edt, $chip_id, $remotes);
	return { ok => 1, remotes => $remotes };
}

sub remote_send {
	# Replay a learned sequence. The socket frame is built here rather than by
	# device_ws_command(), whose fixed field list would drop the code - the very
	# field an IR command is. device_ws_write_frame() still chooses the road
	# (this process, this machine's websocket worker), and HTTP covers a board
	# with no socket.
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $edt = $data->{'edt'} || 'microcontroller';
	my $chip_id = $data->{'chip_id'} || '';
	return { ok => 0, error => 'no chip' } unless defined $chip_id && length $chip_id;

	my $name = defined $data->{'name'} ? $data->{'name'} : '';
	$name =~ s/^\s+//;
	$name =~ s/\s+$//;
	return { ok => 0, error => 'name required' } unless length $name;

	my $remotes = &remote_store_read($edt, $chip_id);
	my $entry = $remotes->{$name};
	return { ok => 0, error => 'unknown remote' } unless ref $entry eq 'HASH';
	my $pin = $entry->{'pin'};
	my $seq = $entry->{'seq'};
	return { ok => 0, error => 'remote has no seq' } unless defined $seq && length $seq;

	return _remote_deliver($data, $pin, $seq, $name);
}

sub remote_send_seq {
	# Replay a sequence the caller already built, without a store row. The
	# Remote pill's Learn search uses this to try a candidate Power code: the
	# same socket/HTTP/BLE roads as a stored remote, and nothing written.
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $chip_id = $data->{'chip_id'} || '';
	return { ok => 0, error => 'no chip' } unless defined $chip_id && length $chip_id;
	my $seq = &remote_seq_clean($data->{'seq'});
	return { ok => 0, error => 'remote has no seq' } unless defined $seq && length $seq;
	my $name = defined $data->{'name'} ? $data->{'name'} : '';
	$name =~ s/^\s+|\s+$//g;
	$name = 'probe' unless length $name;
	return _remote_deliver($data, $data->{'pin'}, $seq, $name);
}

sub _remote_deliver {
	my ($data, $pin, $seq, $name) = @_;
	my $edt = $data->{'edt'} || 'microcontroller';
	my $chip_id = $data->{'chip_id'} || '';

	my $uuid = &subs::random_string_creator();
	my $timestamp = &subs::rightNow();
	my $appt_uuid = $data->{'appt_uuid'};
	my $frame = {
		t         => 'cmd',
		component => 'ir',
		pin       => $pin,
		code      => $seq,
		when      => 'now',
		uuid      => $uuid,
		timestamp => $timestamp,
	};
	$frame->{'appt_uuid'} = $appt_uuid if defined $appt_uuid && length $appt_uuid;

	# A caller that names an address or a port is aiming at a device whose own
	# relay is not the board WebServer (the T-Watch S3's HTTP relay on 3000). Go
	# straight there: a socket frame is the microcontroller shape, not the
	# watch's, and writing it would be a promise the watch cannot keep.
	my $has_target = (defined $data->{'address'} && length $data->{'address'})
		|| (defined $data->{'port'} && length $data->{'port'});
	my $sent = 0;
	$sent = &subs::device_ws_write_frame($chip_id, $frame) ? 1 : 0 unless $has_target;
	$sent = &remote_send_http({
		edt       => $edt,
		chip_id   => $chip_id,
		pin       => $pin,
		seq       => $seq,
		uuid      => $uuid,
		timestamp => $timestamp,
		appt_uuid => $appt_uuid,
		address   => $data->{'address'},
		port      => $data->{'port'},
	}) unless $sent;

	# The watch may be paired to a phone's bridge rather than this machine. When
	# the direct road did not answer, hand the same `ir` message to the named
	# peer's BLE bridge over the signed peer rail; that peer sends it to the
	# watch, or refuses if it is not the watch's homebase. A relay the peer
	# accepted is `sent`: the watch heard the bridge, not this machine.
	my $via = $sent ? ($has_target ? 'http' : 'board') : '';
	if (!$sent && defined $data->{'relay_host'} && length $data->{'relay_host'}) {
		$sent = &remote_relay_send({
			chip_id    => $chip_id,
			seq        => $seq,
			relay_host => $data->{'relay_host'},
		}) ? 1 : 0;
		$via = $sent ? 'relay' : '';
	}

	return {
		ok => 1, sent => $sent, pin => $pin, name => $name,
		(length $via ? (via => $via) : ()),
	};
}

# Carry one IR message to a peer whose BLE bridge holds the watch. The envelope
# is the mesh shape the receiving manager already understands (and the watch
# unwraps): { type => relay, to => chip, message => { type => ir, raw, khz } }.
# `relay_host` may name more than one machine, in the order to try them.
sub _relay_text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _relay_machine_uuid {
	# The machine a relay host names. The Manager resolver is preferred, so a
	# relay, the Network panel and the voice turn agree on which machine a name
	# means. It is a lazy Manager sub, though: `defined &Manager::...` is false
	# until something has called it, so guarding on that silently skipped every
	# relay in a worker that had not loaded the part yet. Call it (AUTOLOAD does
	# the load), and match the peer list directly when this runs outside a
	# manager, such as a test or a script.
	my ($host) = @_;
	my $uuid = eval { &Manager::remote_machine_by_words($host) } || '';
	return $uuid if length $uuid;
	my $want = lc(defined $host ? $host : '');
	$want =~ s/^\s*(?:the|my|a|an)\s+//;
	$want =~ s/\s+$//;
	return '' unless length $want;
	my $rows = &subs::remote_machine_lister();
	# A whole list is a Mojo::Collection (a blessed arrayref); `limit => 1`
	# answers a plain hash. Accept both, as the live domain lister does.
	my @rows;
	if (ref $rows eq 'HASH') { @rows = ($rows) }
	elsif (ref $rows) { @rows = eval { @{$rows} } }
	foreach my $rm ( @rows ) {
		next unless ref $rm eq 'HASH';
		my @names = grep { defined && length } (
			lc($rm->{'hostname'} // ''), lc($rm->{'fqdn'} // ''), lc($rm->{'ip'} // '')
		);
		my @labels = map { my $x = $_; $x =~ s/\s*\(mirror\)$//; $x =~ s/\..*$//; $x } @names;
		return ($rm->{'uuid'} // '') if grep { $_ eq $want } (@names, @labels);
	}
	return '';
}

sub remote_relay_send {
	# Carry one IR message to the watch over Bluetooth. The machine handling the
	# send may itself be the watch's homebase (the phone the watch is paired to),
	# and remote_machine_lister() drops a self row, so the named-host loop below
	# cannot reach it. Try this machine's own bridge first, then the named peers:
	# a machine that may not serve the chip returns 0 from ble_relay_route() and
	# the peer road still runs, and a machine that is not bridge-capable never
	# claims a send it cannot make.
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $chip_id = _relay_text($data->{'chip_id'});
	my $seq = _relay_text($data->{'seq'});
	my $hosts = _relay_text($data->{'relay_host'});
	return 0 unless length $chip_id && length $seq;
	my $message = { type => 'ir', raw => $seq, khz => 38 };
	my $envelope = sub {
		return {
			type    => 'relay',
			to      => $chip_id,
			from    => '',
			id      => &subs::random_string_creator(18),
			message => $message,
		};
	};
	if (&subs::ble_bridge_capable()) {
		return 1 if &subs::ble_relay_route($envelope->(), { from_mesh => 1 });
	}
	return 0 unless length $hosts;
	for my $host ( grep { length } map { s/^\s+|\s+$//gr } split /,/, $hosts ) {
		my $uuid = &_relay_machine_uuid($host);
		next unless length $uuid;
		my $rm = eval { &subs::remote_machine_lister({ uuid => $uuid, limit => 1 }) };
		next unless ref $rm eq 'HASH' && $rm->{'uuid'};
		my $peer = eval {
			&subs::remote_useragent_maker({ rm => $rm, signatorial => $rm->{'signatorial'} })
		};
		next unless ref $peer eq 'HASH' && $peer->{'ua'} && $peer->{'manager'};
		my $res = eval {
			$peer->{'ua'}->inactivity_timeout(5)->post(
				$peer->{'manager'} . '/manager/ble/relay' => form => {
					payload => encode_json($envelope->()),
				}
			)->result;
		};
		my $answer = ($res && $res->is_success)
			? eval { decode_json($res->body || '') }
			: undef;
		return 1 if ref $answer eq 'HASH' && $answer->{'ok'};
	}
	return 0;
}

sub remote_send_http {
	# The board's own output route, with the code as an ordinary query field.
	# Same address lookup, per-chip command lock and 1 s connect timeout as
	# embedded_toggle(), so an IR replay queues behind a press exactly the way
	# another output command does.
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $edt = $data->{'edt'} || 'microcontroller';
	my $chip_id = $data->{'chip_id'} || '';
	return 0 unless defined $chip_id && length $chip_id;

	my $od = eval { decode_json(&subs::embedded_operator_door($edt, $chip_id) || '') } || {};
	my $authorization = $od->{'__specs'}->{'authorization'} || '';

	# The target may name its own address and port: the watch's relay is on its
	# web server (3000), a Pico's is the board WebServer (the manager's board
	# port, or 80). A bare `host:port` in `address` is split so a pasted one
	# still lands on the right port. With neither given, resolve the board's row.
	my $address = defined $data->{'address'} ? "$data->{'address'}" : '';
	$address =~ s/^\s+|\s+$//g;
	$address =~ s{^https?://}{}i;
	$address =~ s{/.*\z}{};
	my $address_port;
	if ($address =~ /^([^:]+):(\d+)\z/) {
		$address = $1;
		$address_port = 0 + $2;
	}

	my $ip = $address;
	my $port = defined $data->{'port'} && !ref $data->{'port'} ? "$data->{'port'}" : '';
	$port = $address_port if !length $port && defined $address_port;

	if (!length $ip || !length $port) {
		my $watch = eval { &subs::device_lister($data->{'timestamp'}, $edt, undef, $chip_id) };
		if (ref $watch eq 'HASH') {
			$ip = $watch->{'ip'} if !length $ip && defined $watch->{'ip'} && length $watch->{'ip'};
			$port = $watch->{'port'} if !length $port && defined $watch->{'port'} && length $watch->{'port'};
		}
	}
	return 0 unless length $ip;
	$port = $config->{'port'} if !length $port && ref $config eq 'HASH';
	$port = 80 unless defined $port && length $port;
	# The token rides the /relay query; never dial a public or named host.
	unless (&board_host_allowed($ip)) {
		$log->info('remote send refused: ' . $chip_id . ' at ' . $ip . ' (not a house address)') if $log;
		return 0;
	}

	my $lock = &subs::device_command_lock($chip_id);
	# Plain HTTP board WebServer: TLS/HMAC is firmware work (jp/, jt/, jw/).
	my $url = 'http://' . $ip . ':' . $port . '/relay'
		. '?appt_uuid=' . ($data->{'appt_uuid'} // '')
		. '&uuid=' . $data->{'uuid'}
		. '&when=now'
		. '&pin=' . $data->{'pin'}
		. '&code=' . $data->{'seq'}
		. '&component=ir'
		. '&authorization=' . $authorization
		. '&timestamp=' . $data->{'timestamp'};
	my $ua = Mojo::UserAgent->new(connect_timeout => 1, inactivity_timeout => 2);
	my $res = eval { $ua->get($url)->result };
	return 0 unless $res && $res->is_success;
	my $body = eval { $res->body } || '';
	my $answer = $body ? eval { decode_json($body) } : undef;
	return ref $answer eq 'HASH' ? 1 : 0;
}

sub remote_learn_start {
	# Ask the board to listen on one pin. The board owns the capture and POSTs
	# it back to /watch/ir; this only starts the window.
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $chip_id = $data->{'chip_id'} || '';
	return { ok => 0, error => 'no chip' } unless defined $chip_id && length $chip_id;

	my $pin = $data->{'pin'};
	return { ok => 0, error => 'pin must be 0..29' }
		unless defined $pin && $pin =~ /^\d+$/ && $pin <= 29;

	my $ms = (defined $data->{'ms'} && length $data->{'ms'}) ? $data->{'ms'} : 5000;
	return { ok => 0, error => 'ms must be 500..10000' }
		unless $ms =~ /^\d+$/ && $ms >= 500 && $ms <= 10000;

	my $sent = &subs::device_ws_write_frame($chip_id, { t => 'learn', pin => 0 + $pin, ms => 0 + $ms }) ? 1 : 0;
	return { ok => 1, sent => $sent };
}

sub remote_seq_clean {
	# A capture is comma-separated microsecond durations. Trim the whole string
	# and each token, then insist every token is a number; an empty list or a
	# list over the board's 512-duration ceiling is not a sequence.
	my ($raw) = @_;
	return undef unless defined $raw;
	$raw =~ s/^\s+//;
	$raw =~ s/\s+$//;
	return undef unless length $raw;
	my @parts = split /,/, $raw, -1;
	return undef unless scalar(@parts) && scalar(@parts) <= $MAX_SEQ;
	foreach my $part ( @parts ) {
		$part =~ s/^\s+//;
		$part =~ s/\s+$//;
		return undef unless length $part && $part =~ /^\d+$/;
	}
	return join(',', @parts);
}

1;
