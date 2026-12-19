# tests-for: lib/JawnOS/Domain/Chirp.pm lib/JawnOS/Domain/ChirpAudio.pm
# covers:    The chirp payload layer: role and state bits, a compact hello, the
#            offer/claim handshake, ack, fragment and message codecs, and the
#            neighbour table that turns a verified frame into presence - direct
#            for closeness, relayed for membership only. A frame from another
#            house never reaches the table.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
require JawnOS::Domain::Chirp;
require JawnOS::Domain::ChirpTransport;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/neighbours.json";
local $ENV{'JAWNOS_CHIRP_NEIGHBOURS'} = $path;
my $key  = 'house-key';
my $now  = 1_000_000;
my $slot = 4242;

# --- roles and states ------------------------------------------------------
is(subs::chirp_role_mask('ivr', 'homebase'), 3, 'roles combine into a mask');
is(subs::chirp_role_mask('nonsense'), 0, 'an unknown role is zero');
is_deeply([ subs::chirp_role_names(subs::chirp_role_mask(qw(phone homebase ivr))) ],
	[ qw(homebase ivr phone) ], 'role names read back in bit order');
is(subs::chirp_role_names(0), 0, 'no roles reads as an empty list');
is(subs::chirp_state_id('needs_homebase'), 1, 'the homebase state has an id');
is(subs::chirp_state_name(2), 'has_homebase', 'the state id reads back');
is(subs::chirp_state_name(99), 'none', 'an unknown state falls back to none');

# --- the payload codecs ----------------------------------------------------
my $roles = subs::chirp_role_mask(qw(phone homebase ivr speaker microphone display));
my $hello = subs::chirp_hello_payload({ roles => $roles, state => 'needs_homebase' });
is(length($hello), 3, 'a hello is three bytes');
my $hello_read = subs::chirp_hello_read($hello);
is($hello_read->{'roles'}, $roles, 'the hello roles survive');
is($hello_read->{'state'}, subs::chirp_state_id('needs_homebase'), 'the hello state survives');
is($hello_read->{'volume'}, 0, 'a hello without a volume says so');
my $loud = subs::chirp_hello_payload({ roles => $roles, state => 'has_homebase', volume => 25 });
my $loud_read = subs::chirp_hello_read($loud);
is($loud_read->{'roles'}, $roles, 'the volume does not disturb the roles');
is($loud_read->{'volume'}, 25, 'the sender playback level rides the hello');
ok(!defined subs::chirp_hello_read(''), 'a short hello is refused');

my $presence = subs::chirp_presence_payload(1, 200, $hello);
is(length($presence), 5, 'presence with its roles is five bytes');
is(subs::chirp_presence_rating($presence), 1, 'the place still leads the payload');
is(subs::chirp_presence_hello($presence)->{'roles'}, $roles, 'the hello rides after the place');
ok(!defined subs::chirp_presence_hello(subs::chirp_presence_payload(1, 200)),
	'a plain presence has no hello');

my $offer = subs::chirp_offer_payload('homebase', 8);
my $offer_read = subs::chirp_offer_read($offer);
is($offer_read->{'role'}, subs::chirp_role_mask('homebase'), 'an offer names its role');
is($offer_read->{'lease_slots'}, 8, 'an offer names its lease');
my $claim = subs::chirp_claim_payload('homebase');
is(subs::chirp_claim_read($claim)->{'role'}, subs::chirp_role_mask('homebase'),
	'a claim names the role it accepted');
my $ack = subs::chirp_ack_payload(2, 4242);
is_deeply(subs::chirp_ack_read($ack), { code => 2, seq => 4242 }, 'an ack carries a code and a seq');
my $fragment = subs::chirp_fragment_payload({ id => 7, index => 1, total => 2, chunk => 'tail' });
is_deeply(subs::chirp_fragment_read($fragment), { id => 7, index => 1, total => 2, chunk => 'tail' },
	'a fragment carries its id, place and chunk');
my $message = subs::chirp_message_payload(1, 'hi');
is_deeply(subs::chirp_message_read($message), { kind => 1, body => 'hi' }, 'a message carries a kind and body');

# --- a presence with a hello still fits one ultrasonic slot ----------------
my $frame = subs::chirp_frame_new({
	key => $key, type => subs::chirp_type_id('presence'), origin => 0x4242,
	destination => 0, seq => 7, slot => $slot, payload => $presence,
});
my $bytes = subs::chirp_frame_encode($frame);
cmp_ok(subs::chirp_transport_burst_ms($bytes, subs::chirp_transport_profile('ultrasonic')), '<=', 2000,
	'a presence with its roles fits inside one two-second slot');

# --- a verified direct frame is a neighbour ---------------------------------
my $entry = subs::chirp_neighbour_from_frame($frame, { key => $key, now_ms => $now, quality => 7, level_peak => 12345, level_rms => 4321 });
ok($entry, 'a verified presence makes a neighbour row');
is($entry->{'origin'}, 0x4242, 'the row names the sender');
is($entry->{'roles'}, $roles, 'the row keeps the sender roles');
is($entry->{'state'}, subs::chirp_state_id('needs_homebase'), 'the row keeps the sender state');
is($entry->{'rating'}, 1, 'the row keeps the sender place rating');
is($entry->{'place'}, 'private', 'and names the place type');
is($entry->{'level_peak'}, 12345, 'the row keeps the received signal level');
is($entry->{'level_rms'}, 4321, 'and its RMS');
is($entry->{'direct_until'}, $now + 70_000, 'a direct frame sets the proximity lease');
is($entry->{'relayed'}, 0, 'a direct frame is not a relay');
ok(!defined subs::chirp_neighbour_from_frame($frame, { key => 'another-house-key', now_ms => $now }),
	'a frame from another house is not a neighbour');

is(subs::chirp_neighbour_offer($entry, $path, $now), 'written', 'the row is written');
my $live = subs::chirp_neighbours($path, $now);
is(scalar @{$live}, 1, 'the table lists the live row');
my $pick = subs::chirp_neighbour_pick('ivr', $path, $now);
is($pick->{'origin'}, 0x4242, 'the phone is picked as the nearby IVR');
ok(!defined subs::chirp_neighbour_pick('watch', $path, $now), 'a role nobody near offers is undef');

# --- a relayed frame is a member but not a neighbour in the room -----------
my $relay_source = subs::chirp_frame_new({
	key => $key, flags => subs::chirp_flag_mask('relay'), type => subs::chirp_type_id('hello'),
	origin => 0x5555, destination => 0, seq => 1, slot => $slot,
	payload => subs::chirp_hello_payload({ roles => subs::chirp_role_mask(qw(computer ivr)) }),
});
my $relayed = subs::chirp_frame_relay($key, $relay_source);
my $relayed_entry = subs::chirp_neighbour_from_frame($relayed, { key => $key, now_ms => $now });
ok($relayed_entry, 'a relayed frame still makes a member row');
is($relayed_entry->{'direct_until'}, 0, 'a relayed frame makes no proximity lease');
is(subs::chirp_neighbour_offer($relayed_entry, $path, $now), 'written', 'the relayed row is written');
is(scalar @{ subs::chirp_neighbours($path, $now) }, 2, 'both members are listed');
is(scalar @{ subs::chirp_neighbours($path, $now, { direct => 1 }) }, 1, 'only the direct member is near');
is(subs::chirp_neighbour_pick('ivr', $path, $now)->{'origin'}, 0x4242,
	'the direct member wins over a relayed one');

# A relayed copy of the same sender must not erase the live direct lease.
my $same_relay = subs::chirp_frame_relay($key, subs::chirp_frame_new({
	key => $key, flags => subs::chirp_flag_mask('relay'), type => subs::chirp_type_id('presence'),
	origin => 0x4242, destination => 0, seq => 8, slot => $slot, payload => $presence,
}));
my $same_entry = subs::chirp_neighbour_from_frame($same_relay, { key => $key, now_ms => $now + 1000 });
subs::chirp_neighbour_offer($same_entry, $path, $now + 1000);
is(subs::chirp_neighbour_pick('ivr', $path, $now + 1000)->{'origin'}, 0x4242,
	'a relayed copy does not end a live direct lease');

# --- the proximity lease expires; membership can be cleared ----------------
ok(defined subs::chirp_neighbour_pick('ivr', $path, $now + 60_000),
	'the proximity lease survives one lost 32 second burst');
ok(!defined subs::chirp_neighbour_pick('ivr', $path, $now + 75_000), 'the proximity lease expires');
ok(subs::chirp_neighbour_clear($path), 'the table clears');
ok(!-e $path, 'the table file is gone');

# --- the directed offer/claim handshake ------------------------------------
my $router = subs::chirp_router_new({ me => 0x5555, key => $key });
my $offer_frame = subs::chirp_frame_new({
	key => $key, flags => subs::chirp_flag_mask('reply'),
	type => subs::chirp_type_id('offer'), origin => 0x4242, destination => 0x5555,
	seq => 9, slot => $slot, reply_delta => 1, payload => $offer,
});
my $offered = subs::chirp_router_receive($router, subs::chirp_frame_encode($offer_frame), $slot);
is($offered->{'action'}, 'deliver', 'a directed offer is delivered');
is(subs::chirp_offer_read($offered->{'frame'}->{'payload'})->{'role'},
	subs::chirp_role_mask('homebase'), 'the offer reaches the role reader');
my $claim_frame = subs::chirp_router_reply($router, $offered->{'frame'}, {
	type => subs::chirp_type_id('claim'), payload => $claim,
});
is($claim_frame->{'destination'}, 0x4242, 'the claim goes back to the offerer');
is(subs::chirp_claim_read($claim_frame->{'payload'})->{'role'},
	subs::chirp_role_mask('homebase'), 'the claim names the accepted role');

done_testing();
