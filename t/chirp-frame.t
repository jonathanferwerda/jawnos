# tests-for: lib/JawnOS/Domain/Chirp.pm
# covers:    The transport-agnostic chirp frame and router: compact header,
#            origin tag over the immutable fields, per-hop link tag, slot
#            rendezvous with wrap, dedupe, relay TTL, and the reserved reply
#            slot. No socket, database or audio device is touched.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
require JawnOS::Domain::Chirp;

my $key   = 'chirp-test-key';
my $secret = 'house-secret';
my $me    = 0x1111;
my $peer  = 0x2222;
my $other = 0x3333;

# --- keys, ids and the slot ring -------------------------------------------
is(length(subs::chirp_key_from_secret($secret)), 32, 'a derived key is 32 raw bytes');
is(subs::chirp_key_from_secret($secret), subs::chirp_key_from_secret($secret),
	'the same house secret derives the same key');
isnt(subs::chirp_key_from_secret($secret), subs::chirp_key_from_secret('other'),
	'a different secret derives a different key');
is(subs::chirp_short_id(''), 0, 'the empty name is the broadcast id');
ok(subs::chirp_short_id('peer'), 'a name gets a non-zero short id');
is(subs::chirp_short_id('peer'), subs::chirp_short_id('peer'), 'the short id is stable');
is(subs::chirp_slot_ms(), 2000, 'the slot is two seconds');
is(subs::chirp_slot(4000), 2, '4000 ms is slot 2');
is(subs::chirp_slot_start_ms(2, 4000), 4000, 'slot 2 starts at 4000 ms');
is(subs::chirp_slot_add(65535, 1), 0, 'the slot counter wraps at 16 bits');
is(subs::chirp_slot_diff(0, 65535), 1, 'the ring distance is signed');
is(subs::chirp_slot_diff(65535, 0), -1, 'the ring distance is signed the other way');
ok(subs::chirp_slot_fresh(65535, 0, 1), 'a slot either side of the wrap is fresh');
ok(!subs::chirp_slot_fresh(100, 110, 2), 'ten slots away is stale');
is(subs::chirp_flag_mask('reply', 'relay'), 3, 'flags combine');
is(subs::chirp_type_id('presence'), 1, 'the presence type is 1');
is(subs::chirp_type_id('unknown'), 0, 'an unknown type is 0');

# --- frame round trip ------------------------------------------------------
my $request = subs::chirp_frame_new({
	key         => $key,
	flags       => subs::chirp_flag_mask('reply', 'relay'),
	type        => subs::chirp_type_id('presence'),
	origin      => $peer,
	destination => $me,
	seq         => 7,
	slot        => 100,
	ttl         => 4,
	reply_delta => 2,
	payload     => "\x01",
});
my $bytes = subs::chirp_frame_encode($request);
is(length($bytes), 13 + 1 + 4, 'the frame is header, payload and a four-byte tag');
my $decoded = subs::chirp_frame_decode($bytes);
ok($decoded->{'ok'}, 'the frame decodes');
is($decoded->{'frame'}->{'origin'}, $peer, 'the origin survives');
is($decoded->{'frame'}->{'destination'}, $me, 'the destination survives');
is($decoded->{'frame'}->{'seq'}, 7, 'the sequence survives');
is($decoded->{'frame'}->{'slot'}, 100, 'the slot survives');
is($decoded->{'frame'}->{'ttl'}, 4, 'the ttl survives');
is($decoded->{'frame'}->{'payload'}, "\x01", 'the payload survives');
ok(subs::chirp_frame_verify($key, $decoded->{'frame'}), 'the origin tag verifies');
ok(!subs::chirp_frame_verify('wrong-key', $decoded->{'frame'}), 'a wrong key is refused');

my $tampered = $bytes;
substr($tampered, 13, 1, chr(ord(substr($tampered, 13, 1)) ^ 0x01));
my $tampered_frame = subs::chirp_frame_decode($tampered)->{'frame'};
ok(!subs::chirp_frame_verify($key, $tampered_frame), 'a changed payload is refused');

my $short = subs::chirp_frame_decode('too short');
ok(!$short->{'ok'}, 'a short buffer is refused');
is($short->{'error'}, 'short', 'the short error is named');

my $too_long = subs::chirp_frame_new({ key => $key, origin => $peer, payload => 'x' x 17 });
ok(!defined subs::chirp_frame_encode($too_long), 'a payload over the cap is refused');

# --- the router ------------------------------------------------------------
my $router = subs::chirp_router_new({ me => $me, key => $key });
my $presence = subs::chirp_frame_new({
	key => $key, type => subs::chirp_type_id('presence'), origin => $peer,
	destination => 0, seq => 1, slot => 100, ttl => 4, payload => "\x02",
});
my $first = subs::chirp_router_receive($router, subs::chirp_frame_encode($presence), 100);
is($first->{'action'}, 'deliver', 'a broadcast presence is delivered');
my $again = subs::chirp_router_receive($router, subs::chirp_frame_encode($presence), 100);
is($again->{'error'}, 'duplicate', 'the same frame is deduped');

my $stale = subs::chirp_frame_new({
	key => $key, type => 1, origin => $peer, destination => 0,
	seq => 2, slot => 90, ttl => 4, payload => "\x03",
});
my $stale_result = subs::chirp_router_receive($router, subs::chirp_frame_encode($stale), 100);
is($stale_result->{'error'}, 'stale', 'a direct frame outside its window is stale');

my $reply_request = subs::chirp_frame_new({
	key => $key, flags => subs::chirp_flag_mask('reply'), type => 1,
	origin => $peer, destination => $me, seq => 3, slot => 120, ttl => 4,
	reply_delta => 2, payload => "\x04",
});
my $reply_result = subs::chirp_router_receive($router, subs::chirp_frame_encode($reply_request), 120);
is($reply_result->{'action'}, 'deliver', 'a reply request is delivered');
is($reply_result->{'reply_slot'}, 122, 'the reply slot is reserved');
my $reply = subs::chirp_router_reply($router, $reply_result->{'frame'}, { seq => 4, payload => "\x05" });
is($reply->{'destination'}, $peer, 'the reply is addressed to the request origin');
is($reply->{'slot'}, 122, 'the reply lands in the reserved slot');
ok(subs::chirp_frame_verify($key, $reply), 'the reply carries a valid tag');

my $relay_request = subs::chirp_frame_new({
	key => $key, flags => subs::chirp_flag_mask('relay'), type => 1,
	origin => $peer, destination => $other, seq => 5, slot => 130, ttl => 3,
	payload => "\x06",
});
my $relay_result = subs::chirp_router_receive($router, subs::chirp_frame_encode($relay_request), 130);
is($relay_result->{'action'}, 'relay', 'a relay frame for another peer is relayed');
my $relayed = $relay_result->{'frame'};
is($relayed->{'ttl'}, 2, 'the relay spends one hop');
ok($relayed->{'flags'} & subs::chirp_flag_mask('relayed'), 'the relay marks itself');
is($relayed->{'origin_mac'}, $relay_request->{'origin_mac'}, 'the origin tag is untouched');
is(length($relayed->{'link_mac'}), 4, 'the relay adds a four-byte link tag');
ok(subs::chirp_frame_verify($key, $relayed), 'a relayed frame verifies at the origin and the hop');
ok(!subs::chirp_frame_verify($key, { %{$relayed}, link_mac => "\0\0\0\0" }),
	'a changed link tag is refused');

my $one_hop = subs::chirp_frame_relay($key, { %{$relayed}, ttl => 1 });
ok(!defined $one_hop, 'a frame at its last hop is not relayed again');

my $to_other = subs::chirp_frame_new({
	key => $key, type => 1, origin => $peer, destination => $other,
	seq => 6, slot => 140, ttl => 4, payload => "\x07",
});
my $ignored = subs::chirp_router_receive($router, subs::chirp_frame_encode($to_other), 140);
is($ignored->{'action'}, 'ignore', 'a frame for another peer without RELAY is ignored');

my $old_relay = subs::chirp_frame_relay($key, $relay_request);
my $old_result = subs::chirp_router_receive($router, subs::chirp_frame_encode($old_relay), 400);
is($old_result->{'error'}, 'stale', 'a relayed frame past the relay window is stale');

done_testing();
