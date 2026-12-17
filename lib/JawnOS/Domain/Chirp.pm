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
our %CHIRP_TYPE = (presence => 1, time => 2, ack => 3, state => 4, fragment => 5);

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

sub chirp_presence_payload {
	my ($rating, $confidence) = @_;
	$rating = 2 unless defined $rating && $rating =~ /^[123]$/;
	$confidence = 0 unless defined $confidence && $confidence =~ /^\d+$/;
	return pack('C C', $rating, $confidence & 255);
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

1;
