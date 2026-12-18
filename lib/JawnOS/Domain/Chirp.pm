package subs;

# Chirp: the transport-agnostic frame and router for the ultrasonic, ESP-NOW
# and BLE peer mesh. The frame is deliberately small enough for a one-second
# ultrasonic slot and for a BLE advertisement: 13 header bytes, at most 16
# payload bytes and a four-byte origin tag. A relay appends a four-byte link
# tag for its own hop; the origin tag never changes, so a relay can forward a
# frame but cannot forge or rewrite the origin's message.
#
# The slot is the rendezvous, not the wall clock: the frame carries the low 16
# bits of the house slot counter and the receiver accepts a direct frame within
# a couple of slots, a relayed frame within the wider relay window. The MAC is
# an HMAC over the immutable fields (ttl and the RELAYED bit are excluded, so a
# relay may decrement and mark the frame without invalidating the origin).
use strict;
use warnings;
use utf8;
use Digest::SHA qw(hmac_sha256 sha256_hex);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use Mojo::JSON qw(encode_json decode_json);
use Mojo::Util qw(secure_compare);
use Time::HiRes ();

our $CHIRP_VERSION = 1;
our $CHIRP_SLOT_MS = 2000;
our $CHIRP_HDR = 13;
our $CHIRP_MAC = 4;
our $CHIRP_LINK_MAC = 4;
our $CHIRP_MAX_PAYLOAD = 16;
our $CHIRP_DIRECT_WINDOW = 2;
our $CHIRP_RELAY_WINDOW = 150;    # five minutes at the two-second slot
our $CHIRP_TTL = 4;
our $CHIRP_LEASE_MS = 15000;

our %CHIRP_FLAG = (reply => 1, relay => 2, ack => 4, relayed => 8);
our %CHIRP_TYPE = (
	presence => 1, time => 2, ack => 3, state => 4, fragment => 5,
	hello => 6, offer => 7, claim => 8, message => 9,
);
# What a member can be. A role is a capability a peer may rely on: a machine
# that says `ivr` can take a call, one that says `homebase` can host a device
# whose own homebase is away. The mask travels in a hello payload, so a
# receiver with no roster still knows what the sender is willing to do.
our %CHIRP_ROLE = (
	homebase => 0x0001, ivr => 0x0002, relay => 0x0004,
	speaker => 0x0008, microphone => 0x0010, display => 0x0020,
	watch => 0x0040, phone => 0x0080, computer => 0x0100,
	server => 0x0200, controller => 0x0400,
);
our %CHIRP_STATE = (
	none => 0, needs_homebase => 1, has_homebase => 2, leaving => 3,
);
our $CHIRP_NEIGHBOUR_MS = 15000;

sub chirp_slot_ms { return $CHIRP_SLOT_MS; }

sub chirp_flag_mask {
	my $mask = 0;
	foreach my $name (@_) {
		$mask |= $CHIRP_FLAG{lc($name // '')} // 0;
	}
	return $mask;
}

sub chirp_type_id {
	my ($name) = @_;
	return $CHIRP_TYPE{lc($name // '')} // 0;
}

sub chirp_role_mask {
	my $mask = 0;
	foreach my $name (@_) {
		$mask |= $CHIRP_ROLE{lc($name // '')} // 0;
	}
	return $mask;
}

sub chirp_role_names {
	my ($mask) = @_;
	$mask = 0 unless defined $mask && $mask =~ /^\d+$/;
	return grep { $mask & $CHIRP_ROLE{$_} }
		sort { $CHIRP_ROLE{$a} <=> $CHIRP_ROLE{$b} } keys %CHIRP_ROLE;
}

sub chirp_state_id {
	my ($name) = @_;
	return $CHIRP_STATE{lc($name // '')} // 0;
}

sub chirp_state_name {
	my ($id) = @_;
	$id = 0 unless defined $id && $id =~ /^\d+$/;
	my ($name) = grep { $CHIRP_STATE{$_} == $id } keys %CHIRP_STATE;
	return $name // 'none';
}

# The low 16 bits of the house slot counter. The frame keeps only these bits;
# the receiver's own house time supplies the high ones when it needs a
# timestamp.
sub chirp_slot {
	my ($house_ms) = @_;
	return 0 unless defined $house_ms && $house_ms =~ /^\d+$/;
	return int($house_ms / $CHIRP_SLOT_MS) & 0xFFFF;
}

sub chirp_slot_add {
	my ($slot, $delta) = @_;
	return (($slot // 0) + ($delta // 0)) & 0xFFFF;
}

# Signed distance from $b to $a on the 16-bit slot ring.
sub chirp_slot_diff {
	my ($a, $b) = @_;
	return ((($a // 0) - ($b // 0) + 32768) & 0xFFFF) - 32768;
}

sub chirp_slot_fresh {
	my ($slot, $now_slot, $window) = @_;
	$window = $CHIRP_DIRECT_WINDOW unless defined $window;
	return abs(&chirp_slot_diff($slot, $now_slot)) <= $window;
}

# The wall-clock start of a slot, using the high bits of the house time so a
# wrapped 16-bit slot still lands in the right hour.
sub chirp_slot_start_ms {
	my ($slot, $house_ms) = @_;
	$slot = 0 unless defined $slot && $slot =~ /^\d+$/;
	$house_ms = 0 unless defined $house_ms && $house_ms =~ /^\d+$/;
	my $wrap = 65536 * $CHIRP_SLOT_MS;
	my $base = int($house_ms / $wrap) * $wrap;
	my $at = $base + ($slot & 0xFFFF) * $CHIRP_SLOT_MS;
	my $diff = $at - $house_ms;
	$at -= $wrap if $diff > $wrap / 2;
	$at += $wrap if $diff < -$wrap / 2;
	return $at;
}

# A stable 16-bit routing id. Zero is the broadcast address, so a hash that
# lands on zero is moved to one.
sub chirp_short_id {
	my ($name) = @_;
	return 0 unless defined $name && length $name;
	my $id = hex(substr(sha256_hex($name), 0, 4));
	return $id ? $id : 1;
}

sub chirp_key_from_secret {
	my ($secret) = @_;
	return '' unless defined $secret && length $secret;
	return hmac_sha256('jawnos/chirp/v1', $secret);
}

# The wire header carries the actual ttl and flags; the canonical header the
# origin signs zeroes the ttl (a relay may decrement it) and masks the RELAYED
# bit (a relay sets it).
sub chirp_frame_wire {
	my ($f) = @_;
	my $payload = $f->{'payload'} // '';
	return pack('C C n n n n C C C',
		($CHIRP_VERSION << 4) | (($f->{'flags'} // 0) & 0x0F),
		$f->{'type'} // 0,
		$f->{'origin'} // 0,
		$f->{'destination'} // 0,
		$f->{'seq'} // 0,
		$f->{'slot'} // 0,
		$f->{'ttl'} // 0,
		$f->{'reply_delta'} // 0,
		length($payload)) . $payload;
}

sub chirp_frame_canonical {
	my ($f) = @_;
	my $payload = $f->{'payload'} // '';
	my $flags = ($f->{'flags'} // 0) & ~$CHIRP_FLAG{'relayed'};
	return pack('C C n n n n C C C',
		($CHIRP_VERSION << 4) | ($flags & 0x0F),
		$f->{'type'} // 0,
		$f->{'origin'} // 0,
		$f->{'destination'} // 0,
		$f->{'seq'} // 0,
		$f->{'slot'} // 0,
		0,
		$f->{'reply_delta'} // 0,
		length($payload)) . $payload;
}

sub chirp_frame_tag {
	my ($key, $f) = @_;
	return '' unless defined $key && length $key && ref $f eq 'HASH';
	return substr(hmac_sha256(&chirp_frame_canonical($f), $key), 0, $CHIRP_MAC);
}

sub chirp_link_tag {
	my ($key, $f) = @_;
	return '' unless defined $key && length $key && ref $f eq 'HASH';
	return substr(hmac_sha256(&chirp_frame_wire($f) . ($f->{'origin_mac'} // ''), $key), 0, $CHIRP_LINK_MAC);
}

sub chirp_frame_new {
	my ($args) = @_;
	$args ||= {};
	my $frame = {
		version     => $CHIRP_VERSION,
		flags       => $args->{'flags'} // 0,
		type        => $args->{'type'} // 0,
		origin      => $args->{'origin'} // 0,
		destination => $args->{'destination'} // 0,
		seq         => $args->{'seq'} // 0,
		slot        => $args->{'slot'} // 0,
		ttl         => $args->{'ttl'} // $CHIRP_TTL,
		reply_delta => $args->{'reply_delta'} // 0,
		payload     => $args->{'payload'} // '',
	};
	$frame->{'origin_mac'} = &chirp_frame_tag($args->{'key'}, $frame)
		if defined $args->{'key'} && length $args->{'key'};
	return $frame;
}

sub chirp_frame_encode {
	my ($f) = @_;
	return undef unless ref $f eq 'HASH';
	my $payload = $f->{'payload'} // '';
	return undef if length($payload) > $CHIRP_MAX_PAYLOAD;
	return undef unless defined $f->{'origin_mac'} && length($f->{'origin_mac'}) == $CHIRP_MAC;
	my $bytes = &chirp_frame_wire($f) . $f->{'origin_mac'};
	if (($f->{'flags'} // 0) & $CHIRP_FLAG{'relayed'}) {
		return undef unless defined $f->{'link_mac'} && length($f->{'link_mac'}) == $CHIRP_LINK_MAC;
		$bytes .= $f->{'link_mac'};
	}
	return $bytes;
}

sub chirp_frame_decode {
	my ($bytes) = @_;
	return { ok => 0, error => 'short' }
		unless defined $bytes && length($bytes) >= $CHIRP_HDR + $CHIRP_MAC;
	my ($vf, $type, $origin, $destination, $seq, $slot, $ttl, $reply_delta, $len)
		= unpack('C C n n n n C C C', substr($bytes, 0, $CHIRP_HDR));
	my $version = ($vf >> 4) & 0x0F;
	my $flags = $vf & 0x0F;
	return { ok => 0, error => 'version' } unless $version == $CHIRP_VERSION;
	return { ok => 0, error => 'len' } if $len > $CHIRP_MAX_PAYLOAD;
	my $need = $CHIRP_HDR + $len + $CHIRP_MAC;
	$need += $CHIRP_LINK_MAC if $flags & $CHIRP_FLAG{'relayed'};
	return { ok => 0, error => 'short' } if length($bytes) < $need;
	my $payload = substr($bytes, $CHIRP_HDR, $len);
	my $origin_mac = substr($bytes, $CHIRP_HDR + $len, $CHIRP_MAC);
	my $link_mac = ($flags & $CHIRP_FLAG{'relayed'})
		? substr($bytes, $CHIRP_HDR + $len + $CHIRP_MAC, $CHIRP_LINK_MAC) : '';
	return {
		ok => 1,
		size => $need,
		frame => {
			version     => $version,
			flags       => $flags,
			type        => $type,
			origin      => $origin,
			destination => $destination,
			seq         => $seq,
			slot        => $slot,
			ttl         => $ttl,
			reply_delta => $reply_delta,
			payload     => $payload,
			origin_mac  => $origin_mac,
			link_mac    => $link_mac,
		},
	};
}

sub chirp_frame_verify {
	my ($key, $f) = @_;
	return 0 unless defined $key && length $key && ref $f eq 'HASH';
	my $origin = &chirp_frame_tag($key, $f);
	return 0 unless length($origin) == $CHIRP_MAC
		&& defined $f->{'origin_mac'} && secure_compare($origin, $f->{'origin_mac'});
	if (($f->{'flags'} // 0) & $CHIRP_FLAG{'relayed'}) {
		my $link = &chirp_link_tag($key, $f);
		return 0 unless length($link) == $CHIRP_LINK_MAC
			&& defined $f->{'link_mac'} && secure_compare($link, $f->{'link_mac'});
	}
	return 1;
}

# Turn a frame into the same message one hop further on. The origin tag is
# copied untouched; the link tag covers this hop's header and the origin tag.
sub chirp_frame_relay {
	my ($key, $f) = @_;
	return undef unless defined $key && length $key && ref $f eq 'HASH';
	return undef unless (($f->{'flags'} // 0) & $CHIRP_FLAG{'relay'}) && ($f->{'ttl'} // 0) > 1;
	my %relay = %{$f};
	$relay{'ttl'} = ($f->{'ttl'} // 0) - 1;
	$relay{'flags'} = ($f->{'flags'} // 0) | $CHIRP_FLAG{'relayed'};
	$relay{'origin_mac'} = $f->{'origin_mac'} // '';
	$relay{'link_mac'} = &chirp_link_tag($key, \%relay);
	return \%relay;
}

# A reply is a normal frame addressed back to the request's origin, in the slot
# the request reserved with reply_delta.
sub chirp_frame_reply {
	my ($key, $request, $args) = @_;
	$args ||= {};
	return undef unless ref $request eq 'HASH' && defined $key && length $key;
	return &chirp_frame_new({
		key         => $key,
		flags       => $CHIRP_FLAG{'ack'},
		type        => $args->{'type'} // $CHIRP_TYPE{'ack'},
		origin      => $args->{'origin'} // 0,
		destination => $request->{'origin'} // 0,
		seq         => $args->{'seq'} // 0,
		slot        => &chirp_slot_add($request->{'slot'}, $request->{'reply_delta'}),
		ttl         => $CHIRP_TTL,
		reply_delta => 0,
		payload     => $args->{'payload'} // '',
	});
}

sub chirp_router_new {
	my ($args) = @_;
	$args ||= {};
	return {
		me       => $args->{'me'} // 0,
		key      => $args->{'key'} // '',
		seen     => {},
		now_slot => $args->{'now_slot'} // 0,
	};
}

# Verify, dedupe, then deliver, relay or ignore. The caller's transport sends
# the returned relay frame; the router does not touch a socket or the database.
sub chirp_router_receive {
	my ($router, $bytes, $now_slot) = @_;
	return { ok => 0, error => 'router' } unless ref $router eq 'HASH';
	$now_slot = $router->{'now_slot'} unless defined $now_slot;
	my $decoded = &chirp_frame_decode($bytes);
	return { ok => 0, error => $decoded->{'error'} } unless $decoded->{'ok'};
	my $frame = $decoded->{'frame'};
	return { ok => 0, error => 'origin_mac' } unless &chirp_frame_verify($router->{'key'}, $frame);
	my $relayed = ($frame->{'flags'} // 0) & $CHIRP_FLAG{'relayed'};
	my $window = $relayed ? $CHIRP_RELAY_WINDOW : $CHIRP_DIRECT_WINDOW;
	return { ok => 0, error => 'stale' }
		unless &chirp_slot_fresh($frame->{'slot'}, $now_slot, $window);
	my $seen_key = join(':', $frame->{'origin'}, $frame->{'seq'}, $frame->{'slot'});
	if (defined $router->{'seen'}->{$seen_key}) {
		my $age = abs(&chirp_slot_diff($now_slot, $router->{'seen'}->{$seen_key}));
		return { ok => 0, error => 'duplicate' } if $age <= $CHIRP_RELAY_WINDOW;
	}
	$router->{'seen'}->{$seen_key} = $now_slot;
	for my $key (keys %{$router->{'seen'}}) {
		my $age = abs(&chirp_slot_diff($now_slot, $router->{'seen'}->{$key}));
		delete $router->{'seen'}->{$key} if $age > $CHIRP_RELAY_WINDOW;
	}
	if ($frame->{'destination'} && $frame->{'destination'} != $router->{'me'}) {
		if ((($frame->{'flags'} // 0) & $CHIRP_FLAG{'relay'}) && ($frame->{'ttl'} // 0) > 1) {
			my $relay = &chirp_frame_relay($router->{'key'}, $frame);
			return { ok => 1, action => 'relay', frame => $relay } if $relay;
		}
		return { ok => 1, action => 'ignore' };
	}
	my $result = { ok => 1, action => 'deliver', frame => $frame };
	if (($frame->{'flags'} // 0) & $CHIRP_FLAG{'reply'}) {
		$result->{'reply_slot'} = &chirp_slot_add($frame->{'slot'}, $frame->{'reply_delta'});
	}
	return $result;
}

sub chirp_router_reply {
	my ($router, $request, $args) = @_;
	$args ||= {};
	return undef unless ref $router eq 'HASH' && ref $request eq 'HASH';
	return &chirp_frame_reply($router->{'key'}, $request, {
		%{$args},
		origin => $router->{'me'},
	});
}

# ---- the house clock ------------------------------------------------------
# The slot is a rendezvous, so every device has to agree on when a slot begins.
# Wall time is that agreement on a machine with NTP and a source of drift on one
# without: a deck or a watch that boots offline can be seconds out. House time is
# therefore wall time plus a skew this machine has learned from a peer that does
# hold network time. The skew is a small local file, never synced, and the slot a
# frame carries is still only sixteen bits; the listener's own high bits place
# it in the right hour.
sub chirp_house_clock_path {
	my $env = $ENV{'JAWNOS_CHIRP_CLOCK'};
	return $env if defined $env && length $env;
	return eval { &home('~/.president/chirp_clock.json') } || '';
}

sub chirp_house_clock_read {
	my ($path) = @_;
	$path = &chirp_house_clock_path() unless defined $path && length $path;
	return {} unless length $path && -e $path;
	my $json = eval { read_file($path) };
	return {} unless defined $json && length $json;
	my $clock = eval { decode_json($json) };
	return ref $clock eq 'HASH' ? $clock : {};
}

sub chirp_house_clock_write {
	my ($clock, $path) = @_;
	return 0 unless ref $clock eq 'HASH';
	$path = &chirp_house_clock_path() unless defined $path && length $path;
	return 0 unless length $path;
	my $dir = dirname($path);
	eval { make_path($dir) } unless -d $dir;
	my $tmp = $path . '.tmp.' . $$;
	my $json = eval { encode_json($clock) };
	return 0 unless defined $json && length $json;
	my $ok = eval {
		write_file($tmp, $json);
		chmod 0600, $tmp;
		rename $tmp, $path;
		1;
	};
	unlink $tmp unless $ok;
	return $ok ? 1 : 0;
}

# A skew beyond ten seconds is a wrong hour, not drift; refuse it rather than
# move this machine's rendezvous to a different time of day.
sub chirp_house_skew {
	my ($path) = @_;
	my $clock = &chirp_house_clock_read($path);
	my $skew = $clock->{'skew_ms'};
	return 0 unless defined $skew && $skew =~ /^-?\d+$/;
	return 0 if abs($skew) > 10000;
	return $skew + 0;
}

sub chirp_house_at {
	my ($wall_ms, $path) = @_;
	$wall_ms = 0 unless defined $wall_ms && $wall_ms =~ /^\d+$/;
	return $wall_ms + &chirp_house_skew($path);
}

sub chirp_house_now {
	my ($path) = @_;
	return &chirp_house_at(int(Time::HiRes::time() * 1000), $path);
}

# A time frame is the one frame allowed to move the clock. The sender transmits
# at the start of its slot, so the implied skew is the slot's start less the
# moment the burst actually reached the microphone. The caller knows that moment
# from the capture offset; without it, learn nothing rather than guess. A skew
# already within a quarter slot is left alone, and a large correction moves
# half-way so one noisy frame cannot jump the house.
sub chirp_house_learn {
	my ($slot, $args) = @_;
	$args ||= {};
	my $wall = $args->{'wall_ms'};
	return 0 unless defined $wall && $wall =~ /^\d+$/;
	my $path = $args->{'path'};
	my $skew = &chirp_house_skew($path);
	my $house = $wall + $skew;
	my $start = &chirp_slot_start_ms($slot, $house);
	my $target = $start - $wall;
	my $delta = $target - $skew;
	return 0 if abs($delta) <= int($CHIRP_SLOT_MS / 8);
	my $step = int($delta / 2);
	$step = 1000 if $step > 1000;
	$step = -1000 if $step < -1000;
	my $clock = &chirp_house_clock_read($path);
	my $next = $skew + $step;
	$clock->{'skew_ms'} = $next;
	$clock->{'learned_at'} = $wall;
	$clock->{'samples'} = ($clock->{'samples'} || 0) + 1;
	return &chirp_house_clock_write($clock, $path) ? $next : 0;
}

# Which slot a device may speak in. A period divides the slot ring into phases
# and each machine takes one from its own routing id, so two devices beside each
# other do not transmit into the same slot and talk over one another. The ring
# is 65536 slots, and 65536 is a multiple of every power of two period, so the
# phase holds across the counter's wrap.
sub chirp_send_phase {
	my ($name, $period) = @_;
	$period = 4 unless defined $period && $period =~ /^\d+$/ && $period > 0 && $period <= 256;
	return &chirp_short_id($name) % $period;
}

sub chirp_send_slot {
	my ($slot, $phase, $period) = @_;
	$period = 4 unless defined $period && $period =~ /^\d+$/ && $period > 0;
	$phase = 0 unless defined $phase && $phase =~ /^\d+$/;
	$slot = 0 unless defined $slot && $slot =~ /^\d+$/;
	return (($slot - $phase) % $period) == 0 ? 1 : 0;
}

# Should the microphone open in this slot? Every peer's phase is its routing id
# modulo the period, so a listener that has heard a peer can predict the slots
# it may speak in and keep the microphone shut in the others. With nothing
# learned yet the answer is always yes: a listener must hear the first frame
# before it can predict anything.
sub chirp_listen_slot_wanted {
	my ($slot, $period, $phases) = @_;
	$period = 4 unless defined $period && $period =~ /^\d+$/ && $period > 0;
	$slot = 0 unless defined $slot && $slot =~ /^\d+$/;
	my @known = grep { defined $_ && $_ =~ /^\d+$/ } @{ (ref $phases eq 'ARRAY' ? $phases : []) };
	return 1 unless @known;
	my $phase = $slot % $period;
	foreach my $known (@known) {
		return 1 if ($known % $period) == $phase;
	}
	return 0;
}

# ---- the place lease -------------------------------------------------------
# A frame that says "I am here and my place is private" is evidence for a few
# seconds, not a setting. The listener writes this small JSON file on the
# machine that heard the chirp; the place reader treats it as one source with
# an expiry, exactly the way the LAN presence lease is treated. The file is
# local to this machine and is never synced.
sub chirp_lease_path {
	my $env = $ENV{'JAWNOS_CHIRP_LEASE'};
	return $env if defined $env && length $env;
	my $path = eval { &home('~/.president/chirp_place.json') } || '';
	return $path;
}

sub chirp_lease_write {
	my ($lease, $path) = @_;
	return 0 unless ref $lease eq 'HASH';
	$path = &chirp_lease_path() unless defined $path && length $path;
	return 0 unless length $path;
	my $dir = dirname($path);
	eval { make_path($dir) } unless -d $dir;
	my $tmp = $path . '.tmp.' . $$;
	my $json = eval { encode_json($lease) };
	return 0 unless defined $json && length $json;
	my $ok = eval {
		write_file($tmp, $json);
		chmod 0600, $tmp;
		rename $tmp, $path;
		1;
	};
	unlink $tmp unless $ok;
	return $ok ? 1 : 0;
}

sub chirp_lease_read {
	my ($path, $now_ms) = @_;
	$path = &chirp_lease_path() unless defined $path && length $path;
	return undef unless length $path && -e $path;
	my $json = eval { read_file($path) };
	return undef unless defined $json && length $json;
	my $lease = eval { decode_json($json) };
	return undef unless ref $lease eq 'HASH';
	unless (defined $now_ms && $now_ms =~ /^\d+$/) {
		$now_ms = eval { &rightNow() };
		return undef unless defined $now_ms && $now_ms =~ /^\d+$/;
	}
	my $until = $lease->{'until'};
	return undef unless defined $until && $until =~ /^\d+$/ && $until > $now_ms;
	return $lease;
}

# Two devices beside each other can disagree for a moment - one has a place of
# its own, the other has only the lease it heard - so a chirp does not simply
# overwrite the file. A live dangerous lease outranks a private one and a private
# one outranks a public one; a weaker chirp is heard and dropped rather than
# erasing a stronger place until its own expiry ends it. Nothing is written when
# the weaker chirp arrives, so a public sender cannot make the room flip every
# few seconds.
sub chirp_lease_rank {
	my ($rating) = @_;
	return 0 unless defined $rating && $rating =~ /^[123]$/;
	return 3 if $rating == 3;
	return 2 if $rating == 1;
	return 1;
}

sub chirp_lease_offer {
	my ($lease, $path, $now_ms) = @_;
	return '' unless ref $lease eq 'HASH';
	my $rating = $lease->{'rating'};
	return '' unless defined $rating && $rating =~ /^[123]$/;
	unless (defined $now_ms && $now_ms =~ /^\d+$/) {
		$now_ms = eval { &rightNow() };
		$now_ms = $lease->{'heard_at'} unless defined $now_ms && $now_ms =~ /^\d+$/;
	}
	my $until = $lease->{'until'};
	return '' unless defined $until && $until =~ /^\d+$/ && $until > $now_ms;
	my $live = &chirp_lease_read($path, $now_ms);
	if ($live && &chirp_lease_rank($live->{'rating'}) > &chirp_lease_rank($rating)) {
		return 'kept';
	}
	return &chirp_lease_write($lease, $path) ? 'written' : '';
}

sub chirp_lease_rating {
	my ($now_ms, $path) = @_;
	my $lease = &chirp_lease_read($path, $now_ms);
	return 0 unless $lease;
	my $rating = $lease->{'rating'};
	return 0 unless defined $rating && $rating =~ /^[123]$/;
	return $rating + 0;
}

sub chirp_lease_clear {
	my ($path) = @_;
	$path = &chirp_lease_path() unless defined $path && length $path;
	return 0 unless length $path;
	return unlink($path) ? 1 : 0;
}

# ---- payload codecs -------------------------------------------------------
# Each type has a fixed prefix, and a reader that knows only the older prefix
# ignores the tail. A hello is three bytes, so a presence with its roles still
# fits the burst inside one two-second slot.
sub chirp_hello_payload {
	my ($args) = @_;
	$args ||= {};
	my $roles = $args->{'roles'};
	$roles = &chirp_role_mask(@{ $args->{'role_names'} })
		if ref $args->{'role_names'} eq 'ARRAY';
	$roles = 0 unless defined $roles && $roles =~ /^\d+$/;
	my $state = $args->{'state'};
	$state = &chirp_state_id($state) unless defined $state && $state =~ /^\d+$/;
	$state = 0 unless defined $state;
	return pack('n C', $roles & 0xFFFF, $state & 0xFF);
}

sub chirp_hello_read {
	my ($payload) = @_;
	return undef unless defined $payload && length($payload) >= 3;
	my ($roles, $state) = unpack('n C', substr($payload, 0, 3));
	return { roles => $roles, state => $state };
}

sub chirp_offer_payload {
	my ($role, $lease_slots) = @_;
	my $mask = defined $role && $role =~ /^\d+$/ ? $role : &chirp_role_mask($role);
	my $lease = $lease_slots // 8;
	$lease = 8 unless $lease =~ /^\d+$/ && $lease <= 255;
	return pack('n C', $mask & 0xFFFF, $lease & 0xFF);
}

sub chirp_offer_read {
	my ($payload) = @_;
	return undef unless defined $payload && length($payload) >= 3;
	my ($role, $lease) = unpack('n C', substr($payload, 0, 3));
	return { role => $role, lease_slots => $lease };
}

sub chirp_claim_payload {
	my ($role) = @_;
	my $mask = defined $role && $role =~ /^\d+$/ ? $role : &chirp_role_mask($role);
	return pack('n', $mask & 0xFFFF);
}

sub chirp_claim_read {
	my ($payload) = @_;
	return undef unless defined $payload && length($payload) >= 2;
	return { role => unpack('n', substr($payload, 0, 2)) };
}

sub chirp_ack_payload {
	my ($code, $seq) = @_;
	$code = 0 unless defined $code && $code =~ /^\d+$/;
	$seq = 0 unless defined $seq && $seq =~ /^\d+$/;
	return pack('C n', $code & 0xFF, $seq & 0xFFFF);
}

sub chirp_ack_read {
	my ($payload) = @_;
	return undef unless defined $payload && length($payload) >= 3;
	my ($code, $seq) = unpack('C n', substr($payload, 0, 3));
	return { code => $code, seq => $seq };
}

sub chirp_fragment_payload {
	my ($args) = @_;
	$args ||= {};
	my $chunk = $args->{'chunk'} // '';
	$chunk = substr($chunk, 0, $CHIRP_MAX_PAYLOAD - 3);
	my $id = $args->{'id'} // 0;
	my $index = $args->{'index'} // 0;
	my $total = $args->{'total'} // 1;
	return pack('C C C', $id & 0xFF, $index & 0xFF, $total & 0xFF) . $chunk;
}

sub chirp_fragment_read {
	my ($payload) = @_;
	return undef unless defined $payload && length($payload) >= 3;
	my ($id, $index, $total) = unpack('C C C', substr($payload, 0, 3));
	return { id => $id, index => $index, total => $total, chunk => substr($payload, 3) };
}

sub chirp_message_payload {
	my ($kind, $body) = @_;
	$kind = 0 unless defined $kind && $kind =~ /^\d+$/;
	$body = $body // '';
	$body = substr($body, 0, $CHIRP_MAX_PAYLOAD - 1);
	return pack('C', $kind & 0xFF) . $body;
}

sub chirp_message_read {
	my ($payload) = @_;
	return undef unless defined $payload && length($payload) >= 1;
	return { kind => ord(substr($payload, 0, 1)), body => substr($payload, 1) };
}

sub chirp_presence_payload {
	my ($rating, $confidence, $hello) = @_;
	$rating = 2 unless defined $rating && $rating =~ /^[123]$/;
	$confidence = 0 unless defined $confidence && $confidence =~ /^\d+$/;
	$hello = &chirp_hello_payload($hello) if ref $hello eq 'HASH';
	$hello = '' unless defined $hello;
	return pack('C C', $rating, $confidence & 255) . $hello;
}

sub chirp_presence_hello {
	my ($payload) = @_;
	return undef unless defined $payload && length($payload) >= 5;
	return &chirp_hello_read(substr($payload, 2, 3));
}

sub chirp_presence_rating {
	my ($payload) = @_;
	return 0 unless defined $payload && length($payload) >= 1;
	my $rating = ord(substr($payload, 0, 1));
	return ($rating >= 1 && $rating <= 3) ? $rating : 0;
}

sub chirp_lease_from_frame {
	my ($frame, $now_ms, $ttl_ms) = @_;
	return undef unless ref $frame eq 'HASH';
	return undef unless ($frame->{'type'} // 0) == $CHIRP_TYPE{'presence'};
	my $rating = &chirp_presence_rating($frame->{'payload'});
	return undef unless $rating;
	unless (defined $now_ms && $now_ms =~ /^\d+$/) {
		$now_ms = eval { &rightNow() };
		return undef unless defined $now_ms && $now_ms =~ /^\d+$/;
	}
	$ttl_ms = $CHIRP_LEASE_MS unless defined $ttl_ms && $ttl_ms =~ /^\d+$/;
	return {
		rating    => $rating,
		source    => 'chirp',
		sender    => $frame->{'origin'} // 0,
		slot      => $frame->{'slot'} // 0,
		heard_at  => $now_ms,
		until     => $now_ms + $ttl_ms,
	};
}

# ---- neighbours -----------------------------------------------------------
# Every frame that verifies is evidence of a House member within earshot, so the
# listener keeps one row per sender for a short lease. The place lease above is
# about privacy; this table is about presence and what the peer can do. A direct
# frame refreshes the proximity lease; a relayed frame proves membership but not
# distance, so it refreshes only the heard lease and never makes a machine look
# near. Only a frame whose origin tag verifies with this house's key reaches the
# table, so a stranger's phone cannot appear in it at all.
sub chirp_neighbour_path {
	my $env = $ENV{'JAWNOS_CHIRP_NEIGHBOURS'};
	return $env if defined $env && length $env;
	my $path = eval { &home('~/.president/chirp_neighbours.json') } || '';
	return $path;
}

sub chirp_neighbour_read {
	my ($path) = @_;
	$path = &chirp_neighbour_path() unless defined $path && length $path;
	return {} unless length $path && -e $path;
	my $json = eval { read_file($path) };
	return {} unless defined $json && length $json;
	my $table = eval { decode_json($json) };
	return {} unless ref $table eq 'HASH';
	return { map { $_ => $table->{$_} }
		grep { ref $table->{$_} eq 'HASH' && ($table->{$_}{'origin'} // '') =~ /^\d+$/ }
		keys %{$table} };
}

sub chirp_neighbour_write {
	my ($table, $path) = @_;
	return 0 unless ref $table eq 'HASH';
	$path = &chirp_neighbour_path() unless defined $path && length $path;
	return 0 unless length $path;
	my $dir = dirname($path);
	eval { make_path($dir) } unless -d $dir;
	my $tmp = $path . '.tmp.' . $$;
	my $json = eval { encode_json($table) };
	return 0 unless defined $json && length $json;
	my $ok = eval {
		write_file($tmp, $json);
		chmod 0600, $tmp;
		rename $tmp, $path;
		1;
	};
	unlink $tmp unless $ok;
	return $ok ? 1 : 0;
}

# The row a verified frame would write. The caller has already routed it; this
# verifies again so the helper is safe on its own (a test or a future transport
# can hand it bytes from anywhere). `direct` is about this hop, not the origin:
# a relayed frame is a member but not evidence that its origin is in the room.
sub chirp_neighbour_from_frame {
	my ($frame, $args) = @_;
	$args ||= {};
	return undef unless ref $frame eq 'HASH';
	return undef unless &chirp_frame_verify($args->{'key'}, $frame);
	my $payload = $frame->{'payload'} // '';
	my $type = $frame->{'type'} // 0;
	my ($roles, $state, $lease_slots) = (0, 0, 0);
	if ($type == ($CHIRP_TYPE{'presence'} // 0)) {
		my $hello = &chirp_presence_hello($payload);
		($roles, $state) = @{$hello}{qw(roles state)} if $hello;
	}
	elsif ($type == ($CHIRP_TYPE{'hello'} // 0)) {
		my $hello = &chirp_hello_read($payload);
		($roles, $state) = @{$hello}{qw(roles state)} if $hello;
	}
	elsif ($type == ($CHIRP_TYPE{'offer'} // 0)) {
		my $offer = &chirp_offer_read($payload);
		($roles, $lease_slots) = @{$offer}{qw(role lease_slots)} if $offer;
	}
	elsif ($type == ($CHIRP_TYPE{'claim'} // 0)) {
		my $claim = &chirp_claim_read($payload);
		$roles = $claim->{'role'} if $claim;
	}
	my $now_ms = $args->{'now_ms'};
	$now_ms = int(Time::HiRes::time() * 1000) unless defined $now_ms && $now_ms =~ /^\d+$/;
	my $lease_ms = $args->{'lease_ms'};
	$lease_ms = $CHIRP_NEIGHBOUR_MS unless defined $lease_ms && $lease_ms =~ /^\d+$/;
	$lease_ms = $lease_slots * $CHIRP_SLOT_MS if $lease_slots;
	my $relayed = (($frame->{'flags'} // 0) & $CHIRP_FLAG{'relayed'}) ? 1 : 0;
	return {
		origin       => $frame->{'origin'} // 0,
		name         => $args->{'name'} // '',
		roles        => $roles,
		state        => $state,
		slot         => $frame->{'slot'} // 0,
		heard_at     => $now_ms,
		until        => $now_ms + $lease_ms,
		direct_until => $relayed ? 0 : $now_ms + $lease_ms,
		relayed      => $relayed,
		quality      => $args->{'quality'} // 0,
	};
}

sub chirp_neighbour_offer {
	my ($entry, $path, $now_ms) = @_;
	return '' unless ref $entry eq 'HASH'
		&& defined $entry->{'origin'} && $entry->{'origin'} =~ /^\d+$/;
	$path = &chirp_neighbour_path() unless defined $path && length $path;
	$now_ms = int(Time::HiRes::time() * 1000) unless defined $now_ms && $now_ms =~ /^\d+$/;
	return '' unless ($entry->{'until'} // 0) > $now_ms;
	my $table = &chirp_neighbour_read($path);
	my $old = $table->{$entry->{'origin'}};
	my %merged = $old ? %{$old} : ();
	for my $key (keys %{$entry}) {
		next if $key eq 'direct_until' || $key eq 'until';
		$merged{$key} = $entry->{$key};
	}
	for my $key (qw(until direct_until)) {
		my $new = $entry->{$key} // 0;
		$merged{$key} = $new if $new > ($merged{$key} // 0);
	}
	$merged{'heard_at'} = $now_ms;
	$merged{'near'} = ($merged{'direct_until'} // 0) > $now_ms ? 1 : 0;
	$table->{$entry->{'origin'}} = \%merged;
	for my $origin (keys %{$table}) {
		delete $table->{$origin} if ($table->{$origin}{'until'} // 0) <= $now_ms;
	}
	return &chirp_neighbour_write($table, $path) ? 'written' : '';
}

# The live rows, newest first. `direct` filters to the ones heard on this hop,
# which is the only evidence of closeness: a relayed row keeps the membership
# and the roles but not the distance.
sub chirp_neighbours {
	my ($path, $now_ms, $args) = @_;
	$args ||= {};
	$path = &chirp_neighbour_path() unless defined $path && length $path;
	$now_ms = int(Time::HiRes::time() * 1000) unless defined $now_ms && $now_ms =~ /^\d+$/;
	my $table = &chirp_neighbour_read($path);
	my @live = grep { ($_->{'until'} // 0) > $now_ms } values %{$table};
	@live = grep { ($_->{'direct_until'} // 0) > $now_ms } @live if $args->{'direct'};
	return [ sort {
		($b->{'near'} // 0) <=> ($a->{'near'} // 0)
			|| ($b->{'direct_until'} // 0) <=> ($a->{'direct_until'} // 0)
			|| ($b->{'heard_at'} // 0) <=> ($a->{'heard_at'} // 0)
			|| ($b->{'quality'} // 0) <=> ($a->{'quality'} // 0)
	} @live ];
}

# The nearest direct member that offers every bit in `$role`: the phone asking
# for `ivr`, a device asking for `homebase`. Undef when nobody near has it.
sub chirp_neighbour_pick {
	my ($role, $path, $now_ms, $args) = @_;
	$args ||= {};
	my $mask = defined $role && $role =~ /^\d+$/ ? $role : &chirp_role_mask($role);
	return undef unless $mask;
	my $live = &chirp_neighbours($path, $now_ms, { %{$args}, direct => 1 });
	foreach my $entry (@{$live}) {
		return $entry if (($entry->{'roles'} // 0) & $mask) == $mask;
	}
	return undef;
}

sub chirp_neighbour_clear {
	my ($path) = @_;
	$path = &chirp_neighbour_path() unless defined $path && length $path;
	return 0 unless length $path;
	return unlink($path) ? 1 : 0;
}

1;
