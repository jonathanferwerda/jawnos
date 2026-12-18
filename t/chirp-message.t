# tests-for: lib/JawnOS/Domain/Chirp.pm lib/JawnOS/Domain/ChirpAudio.pm
# covers:    The durable chirp message layer: a short body in one message frame,
#            a long body split into fragments and reassembled out of order, a
#            duplicate fragment dropped, a lost fragment retried with the same seq
#            and stopped by its ack, a partial expiring on the slot ring, the ack
#            frame's type/payload/destination, a foreign-house frame refused, and a
#            relayed message delivered for messaging but not for proximity.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
require JawnOS::Domain::Chirp;
require JawnOS::Domain::ChirpTransport;
require JawnOS::Domain::ChirpAudio;

my $dir = tempdir(CLEANUP => 1);
local $ENV{'JAWNOS_CHIRP_OUTBOX'}     = "$dir/outbox.json";
local $ENV{'JAWNOS_CHIRP_INBOX'}      = "$dir/inbox.json";
local $ENV{'JAWNOS_CHIRP_NEIGHBOURS'} = "$dir/neighbours.json";

my $outbox_path    = $ENV{'JAWNOS_CHIRP_OUTBOX'};
my $inbox_path     = $ENV{'JAWNOS_CHIRP_INBOX'};
my $neighbour_path = $ENV{'JAWNOS_CHIRP_NEIGHBOURS'};

my $key    = 'house-key';
my $me     = 0x1111;
my $sender = 0x2222;
my $slot   = 5000;

sub clear_stores {
	unlink $_ for grep { defined && length && -e $_ }
		$outbox_path, $inbox_path, $neighbour_path;
	return;
}

# --- a short body rides one message frame ----------------------------------
clear_stores();
my $queued = subs::chirp_message_send({
	text        => 'hello',
	kind        => 1,
	destination => $me,
	id          => 7,
	slot        => $slot,
});
is($queued->{'ok'}, 1, 'a short message is queued');
is($queued->{'mode'}, 'message', 'a body of fifteen bytes or less is one message frame');
is($queued->{'total'}, 1, 'the short message is one frame');
is(([ stat($outbox_path) ])->[2] & 07777, 0600, 'the outbox is private to the machine');

my $step = subs::chirp_message_step($slot, { key => $key, origin => $sender, ack_seq => 900 });
is($step->{'sent'}, 1, 'the first slot sends the message');
is($step->{'index'}, 0, 'the first fragment index is zero');
my $frame = $step->{'frame'};
is($frame->{'type'}, subs::chirp_type_id('message'), 'the frame type is message');
is($frame->{'origin'}, $sender, 'the frame names its origin');
is($frame->{'destination'}, $me, 'the frame is addressed to the destination');
cmp_ok($frame->{'flags'} & subs::chirp_flag_mask('reply'), '>', 0,
	'the message reserves a reply slot for its ack');
my $read = subs::chirp_message_read($frame->{'payload'});
is($read->{'kind'}, 1, 'the kind survives the payload');
is($read->{'body'}, 'hello', 'the body survives the payload');

# --- the receiver delivers once and acks the frame --------------------------
my $got = subs::chirp_message_receive($frame, {
	key => $key, me => $me, now_slot => $slot, ack_seq => 901,
});
is($got->{'ok'}, 1, 'the receiver accepts the message');
is($got->{'delivered'}->{'body'}, 'hello', 'the delivered body matches');
is($got->{'delivered'}->{'kind'}, 1, 'the delivered kind matches');
is($got->{'delivered'}->{'origin'}, $sender, 'the delivered message names its origin');
my $ack = $got->{'ack'};
ok(ref $ack eq 'HASH', 'a delivered message frame is acknowledged');
is($ack->{'type'}, subs::chirp_type_id('ack'), 'the ack is an ack frame');
is($ack->{'destination'}, $sender, 'the ack is addressed to the origin');
is($ack->{'origin'}, $me, 'the ack is signed by this machine');
is($ack->{'slot'}, subs::chirp_slot_add($slot, $frame->{'reply_delta'}),
	'the ack rides the reserved reply slot');
is_deeply(subs::chirp_ack_read($ack->{'payload'}), { code => 1, seq => $frame->{'seq'} },
	'the ack payload names code 1 and the acknowledged seq');
ok(subs::chirp_frame_verify($key, $ack), 'the ack carries a valid house tag');
is(scalar @{ subs::chirp_message_inbox() }, 1, 'the message is in the delivered queue');
is(([ stat($inbox_path) ])->[2] & 07777, 0600, 'the inbox is private to the machine');

my $dupe = subs::chirp_message_receive($frame, {
	key => $key, me => $me, now_slot => $slot, ack_seq => 902,
});
is($dupe->{'duplicate'}, 1, 'the same message frame is dropped as a duplicate');
ok(ref $dupe->{'ack'} eq 'HASH', 'a duplicate is still acknowledged so the sender stops');
is(scalar @{ subs::chirp_message_inbox() }, 1, 'a duplicate is not delivered twice');

# --- the sender's ack bookkeeping ------------------------------------------
is(subs::chirp_message_pending(), 1, 'the message is pending until its ack arrives');
my $acked = subs::chirp_message_ack($frame->{'seq'}, {});
is($acked->{'acked'}, 1, 'the sender marks the frame acked');
is($acked->{'done'}, 1, 'the short message is complete');
is(subs::chirp_message_pending(), 0, 'the outbox is empty');
is(scalar @{ subs::chirp_outbox_read()->{'messages'} }, 0, 'the completed message left the outbox');
is(subs::chirp_message_step(subs::chirp_slot_add($slot, 1), { key => $key, origin => $sender })->{'sent'}, 0,
	'an empty outbox sends nothing');

# --- a long body is fragmented and reassembled out of order -----------------
clear_stores();
my $long = 'abcdefghijklmnopqrstuvwxyz0123456789ABCD';    # 40 bytes: four 13-byte chunks
my $long_queued = subs::chirp_message_send({
	text => $long, kind => 2, destination => $me, id => 9, slot => 5100,
});
is($long_queued->{'mode'}, 'fragment', 'a body over fifteen bytes is fragmented');
is($long_queued->{'total'}, 4, 'forty bytes make four fragments');
is(scalar @{ subs::chirp_message_chunks($long) }, 4, 'the chunk helper splits on thirteen bytes');
my @frames;
for my $index (0 .. 3) {
	my $send = subs::chirp_message_step(5100 + $index, {
		key => $key, origin => $sender, retry_slots => 1,
	});
	is($send->{'sent'}, 1, "fragment $index is sent");
	is($send->{'index'}, $index, "fragment $index is the next index");
	push @frames, $send->{'frame'};
	is(subs::chirp_message_ack($send->{'seq'}, {})->{'acked'}, 1,
		"fragment $index is acknowledged");
}
my ($assembled, $partial);
for my $index (3, 1, 0, 2) {
	$assembled = subs::chirp_message_receive($frames[$index], {
		key => $key, me => $me, now_slot => 5100 + $index, ack_seq => 910 + $index,
	});
	$partial = $assembled->{'partial'} if $assembled->{'partial'};
}
is($assembled->{'delivered'}->{'body'}, $long, 'out-of-order fragments reassemble to the body');
is($assembled->{'delivered'}->{'total'}, 4, 'the delivered message names its fragment count');
is($assembled->{'delivered'}->{'id'}, 9, 'the delivered message names its id');
is(scalar keys %{ subs::chirp_inbox_read()->{'partials'} }, 0, 'no partial is left behind');

# --- a duplicate fragment is dropped but still acked ----------------------
clear_stores();
subs::chirp_message_send({ text => 'q' x 20, kind => 3, destination => $me, id => 10, slot => 5200 });
my $frag0 = subs::chirp_message_step(5200, { key => $key, origin => $sender, retry_slots => 2 });
my $first_partial = subs::chirp_message_receive($frag0->{'frame'}, {
	key => $key, me => $me, now_slot => 5200,
});
is($first_partial->{'partial'}->{'have'}, 1, 'the first fragment is held');
my $again = subs::chirp_message_receive($frag0->{'frame'}, {
	key => $key, me => $me, now_slot => 5200,
});
is($again->{'duplicate'}, 1, 'the same fragment index is a duplicate');
is($again->{'partial'}->{'have'}, 1, 'a duplicate adds no chunk');
ok(ref $again->{'ack'} eq 'HASH', 'a duplicate fragment is still acked');
subs::chirp_message_ack($frag0->{'seq'}, {});

# --- a lost fragment is retried with the same seq and stopped by its ack ----
clear_stores();
subs::chirp_message_send({ text => 'r' x 20, kind => 4, destination => $me, id => 11, slot => 5300 });
my $one = subs::chirp_message_step(5300, {
	key => $key, origin => $sender, retry_slots => 2, max_attempts => 3,
});
is($one->{'sent'}, 1, 'the first attempt goes out');
my $seq0 = $one->{'seq'};
my $early = subs::chirp_message_step(5301, {
	key => $key, origin => $sender, retry_slots => 2, max_attempts => 3,
});
is($early->{'sent'}, 0, 'the sender waits for its retry slot');
my $retry = subs::chirp_message_step(5302, {
	key => $key, origin => $sender, retry_slots => 2, max_attempts => 3,
});
is($retry->{'sent'}, 1, 'the lost fragment is retried');
is($retry->{'seq'}, $seq0, 'the retry keeps the same seq so the receiver can drop a double');
cmp_ok($retry->{'attempts'}, '>=', 2, 'the retry count climbs');
my $rx = subs::chirp_message_receive($retry->{'frame'}, {
	key => $key, me => $me, now_slot => 5302, ack_seq => 930,
});
my $rx_ack = subs::chirp_ack_read($rx->{'ack'}->{'payload'});
is($rx_ack->{'seq'}, $seq0, 'the ack names the frame the sender retried');
my $stopped = subs::chirp_message_ack($rx_ack->{'seq'}, {});
is($stopped->{'acked'}, 1, 'the ack marks the fragment acked');
is($stopped->{'done'}, 0, 'a two-fragment message is not complete after one');
my $two = subs::chirp_message_step(5304, {
	key => $key, origin => $sender, retry_slots => 2, max_attempts => 3,
});
is($two->{'index'}, 1, 'the next fragment follows the ack');
my $rx2 = subs::chirp_message_receive($two->{'frame'}, {
	key => $key, me => $me, now_slot => 5304, ack_seq => 931,
});
is(subs::chirp_message_ack(subs::chirp_ack_read($rx2->{'ack'}->{'payload'})->{'seq'}, {})->{'done'}, 1,
	'the last ack completes the message');
is(subs::chirp_message_pending(), 0, 'the outbox is empty after the last ack');

# --- max attempts gives up on a frame that is never heard ------------------
clear_stores();
subs::chirp_message_send({ text => 'lost', destination => $me, id => 12, slot => 5400 });
is(subs::chirp_message_step(5400, {
	key => $key, origin => $sender, retry_slots => 1, max_attempts => 2,
})->{'sent'}, 1, 'the first attempt is sent');
is(subs::chirp_message_step(5401, {
	key => $key, origin => $sender, retry_slots => 1, max_attempts => 2,
})->{'sent'}, 1, 'the second attempt is sent');
my $give_up = subs::chirp_message_step(5402, {
	key => $key, origin => $sender, retry_slots => 1, max_attempts => 2,
});
is($give_up->{'sent'}, 0, 'the frame is not sent past the attempt limit');
is($give_up->{'failed'}, 12, 'the exhausted message is named and dropped');
is(subs::chirp_message_pending(), 0, 'the failed message leaves the outbox');

# --- a partial expires on the slot ring ------------------------------------
clear_stores();
subs::chirp_message_send({ text => 's' x 20, destination => $me, id => 13, slot => 5500 });
my $p0 = subs::chirp_message_step(5500, { key => $key, origin => $sender, retry_slots => 1 });
subs::chirp_message_receive($p0->{'frame'}, {
	key => $key, me => $me, now_slot => 5500, expire_slots => 2,
});
is(scalar keys %{ subs::chirp_inbox_read()->{'partials'} }, 1, 'the first fragment is held');
subs::chirp_message_ack($p0->{'seq'}, {});
my $p1 = subs::chirp_message_step(5501, { key => $key, origin => $sender, retry_slots => 1 });
my $late = subs::chirp_message_receive($p1->{'frame'}, {
	key => $key, me => $me, now_slot => 5504, expire_slots => 2,
});
ok(!defined $late->{'delivered'}, 'the late fragment does not complete the expired message');
is($late->{'partial'}->{'have'}, 1, 'the late fragment starts a fresh partial alone');
my $after_expiry = subs::chirp_inbox_read();
my $partial13 = $after_expiry->{'partials'}->{"$sender:13"};
ok(!defined $partial13->{'chunks'}->{0}, 'the expired first fragment is gone');
ok(defined $partial13->{'chunks'}->{1}, 'only the late fragment remains');

# --- a foreign house never enters the inbox -------------------------------
clear_stores();
subs::chirp_message_send({ text => 'foreign', destination => $me, id => 14, slot => 5600 });
my $foreign_step = subs::chirp_message_step(5600, { key => 'another-house-key', origin => 0x3333 });
my $foreign = subs::chirp_message_receive($foreign_step->{'frame'}, {
	key => $key, me => $me, now_slot => 5600,
});
is($foreign->{'ok'}, 0, 'a frame from another house is refused');
is($foreign->{'error'}, 'origin_mac', 'the refusal names the origin tag');
is(scalar @{ subs::chirp_message_inbox() }, 0, 'a foreign frame writes nothing to the inbox');
my $foreign_router = subs::chirp_router_new({ me => $me, key => $key });
my $foreign_routed = subs::chirp_listen_bytes($foreign_router,
	subs::chirp_frame_encode($foreign_step->{'frame'}), {
		now_slot => 5600, now_ms => 5_600_000,
		inbox_path => $inbox_path, outbox_path => $outbox_path,
	});
is($foreign_routed->{'error'}, 'origin_mac', 'the listener refuses a foreign frame before the inbox');
is(scalar @{ subs::chirp_message_inbox() }, 0, 'the listener leaves the inbox empty');

# --- a relayed message is delivered, but is not proximity ------------------
clear_stores();
subs::chirp_message_send({ text => 'relay-hi', destination => $me, id => 15, slot => 5700 });
my $relay_step = subs::chirp_message_step(5700, { key => $key, origin => $sender });
my $relayed = subs::chirp_frame_relay($key, $relay_step->{'frame'});
ok(ref $relayed eq 'HASH', 'the message frame is relayed one hop');
my $relay_router = subs::chirp_router_new({ me => $me, key => $key });
my $relayed_routed = subs::chirp_listen_bytes($relay_router,
	subs::chirp_frame_encode($relayed), {
		now_slot => 5700, now_ms => 5_700_000,
		inbox_path => $inbox_path, outbox_path => $outbox_path,
		neighbour_path => $neighbour_path, ack_seq => 970,
	});
is($relayed_routed->{'action'}, 'deliver', 'a relayed message is delivered to its destination');
is($relayed_routed->{'message'}->{'delivered'}->{'body'}, 'relay-hi',
	'the relayed message reaches the inbox');
ok(ref $relayed_routed->{'ack'} eq 'HASH', 'a relayed message is acknowledged');
is(scalar @{ subs::chirp_neighbours($neighbour_path, 5_700_000, { direct => 1 }) }, 0,
	'a relayed message is not evidence of proximity');
is(scalar @{ subs::chirp_neighbours($neighbour_path, 5_700_000) }, 1,
	'a relayed message is still evidence of membership');

# --- the step can hand the caller PCM on the bench profile ----------------
clear_stores();
subs::chirp_message_send({ text => 'tone', destination => $me, id => 16, slot => 5800 });
my $tone = subs::chirp_message_step(5800, {
	key => $key, origin => $sender, audio => 1, profile => 'bench',
});
ok(length($tone->{'pcm'}) > 0, 'the step returns PCM when asked');
is($tone->{'profile'}->{'rate'}, 8000, 'the bench profile renders at 8 kHz');

# --- the capture edge speaks the ack it heard a message needs --------------
clear_stores();
subs::chirp_message_send({ text => 'via capture', destination => $me, id => 17, slot => 5900 });
my $capture_frame = subs::chirp_message_step(5900, { key => $key, origin => $sender })->{'frame'};
my $capture_bytes = subs::chirp_frame_encode($capture_frame);
my $played;
{
	no warnings 'once';    # the localized seams below are referenced exactly once on purpose
	local *subs::chirp_transport_scan = sub {
		return { ok => 1, bytes => $capture_bytes, offset_ms => 0, quality => 9 };
	};
	local *subs::chirp_audio_capture = sub { return ("\0\0" x 1600) };
	local *subs::chirp_audio_busy = sub { return 0 };
	local *subs::chirp_audio_play = sub { $played = $_[0]; return 1 };
	my $captured = subs::chirp_capture_slot(
		subs::chirp_router_new({ me => $me, key => $key }), {
			slot => 5900, profile => 'bench',
			inbox_path => $inbox_path, outbox_path => $outbox_path,
			neighbour_path => $neighbour_path,
		});
	ok(ref $captured->{'ack'} eq 'HASH', 'the capture hears the message and builds an ack');
	is($captured->{'ack_sent'}, 1, 'the capture speaks the ack on the speaker');
	is($captured->{'message'}->{'delivered'}->{'body'}, 'via capture',
		'the capture puts the message in the inbox');
	ok(defined $played && length $played, 'the ack reached the playback path');
}

done_testing();
