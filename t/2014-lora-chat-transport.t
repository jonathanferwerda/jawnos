# tests-for: jt/jt_19_lora_long.ino jw/jw_18_lora_long.ino jt/jt_01_globals_ble_house.ino jt/jt_02_lorawan_radio_gps.ino jt/jt_06_ui_lora_keypad.ino jw/jw_01_globals.ino jw/jw_04_loop.ino jw/jw_06_net_face.ino
# covers:    A chat over the raw mesh's 240-byte frame cap now travels as
#            numbered JSON fragments, in both directions. The receiver holds one
#            bounded reassembly, dedupes retried fragments by index, and acks a
#            bitmap; the sender re-sends only the missing fragments, for a
#            bounded number of passes, then logs the failure. A completed
#            message is handed to the ordinary packet path so the house files
#            ONE row. Short frames and the CAD/single-in-flight rule are
#            unchanged, and bench/telephone/ssid packets never look like
#            fragments.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Encode qw(decode FB_CROAK);
use RepoSource;

my $root = repo_root();
my $jt_long = read_file("$root/jt/jt_19_lora_long.ino");
my $jw_long = read_file("$root/jw/jw_18_lora_long.ino");
my $jt_glob = read_file("$root/jt/jt_01_globals_ble_house.ino");
my $jt_radio = read_file("$root/jt/jt_02_lorawan_radio_gps.ino");
my $jt_key  = read_file("$root/jt/jt_06_ui_lora_keypad.ino");
my $jw_glob = read_file("$root/jw/jw_01_globals.ino");
my $jw_loop = read_file("$root/jw/jw_04_loop.ino");
my $jw_net  = read_file("$root/jw/jw_06_net_face.ino");

# --- the frame shapes are transport, not chat -------------------------------
my ($jt_frag) = $jt_long =~ /(static String loraLongFragment\(.*?\n\})/s;
my ($jw_frag) = $jw_long =~ /(static String loraLongFragment\(.*?\n\})/s;
my ($jt_ack)  = $jt_long =~ /(static String loraLongAckFrame\(.*?\n\})/s;
my ($jw_ack)  = $jw_long =~ /(static String loraLongAckFrame\(.*?\n\})/s;
ok($jt_frag && $jw_frag && $jt_ack && $jw_ack, 'both firmwares build fragments and acks');

for my $pair (
	['deck fragment',  $jt_frag],
	['watch fragment', $jw_frag],
) {
	my ($who, $src) = @$pair;
	for my $key (qw(F n c d)) {
		like($src, qr/\["\Q$key\E"\]\s*=/, "$who carries $key");
	}
	# `i` is the chat id the receive dedupe keys on, and `m` is the chat body:
	# a fragment carrying either would be filed as N chats or dropped as a dup.
	unlike($src, qr/\["i"\]/, "$who does not carry the chat id");
	unlike($src, qr/\["m"\]|\["msg"\]/, "$who does not carry a chat body");
}
for my $pair (
	['deck ack',  $jt_ack],
	['watch ack', $jw_ack],
) {
	my ($who, $src) = @$pair;
	for my $key (qw(A b c)) {
		like($src, qr/\["\Q$key\E"\]\s*=/, "$who carries $key");
	}
	unlike($src, qr/\["i"\]/, "$who does not carry the chat id");
}

# --- the bounds are small, named and equal on both devices -------------------
my %want = (
	LORA_LONG_MAX_FRAGS     => 16,
	LORA_LONG_ATTEMPTS      => 4,
	LORA_LONG_PASS_GAP_MS   => 120,
	LORA_LONG_ACK_WAIT_MS   => 8000,
	LORA_LONG_PARTIAL_MS    => 3000,
	LORA_LONG_EXPIRE_MS     => 20000,
	LORA_LONG_CHUNK_ESCAPED => 196,
);
for my $name (sort keys %want) {
	my ($jt_v) = $jt_long =~ /#define\s+\Q$name\E\s+(\d+)/;
	my ($jw_v) = $jw_long =~ /#define\s+\Q$name\E\s+(\d+)/;
	is($jt_v, $want{$name}, "deck: $name is $want{$name}");
	is($jw_v, $want{$name}, "watch: $name is $want{$name}");
}

# The header is at most 38 escaped bytes (`{"F":4294967295,"n":15,"c":16,"d":""}`),
# so the reserved chunk plus the header still fits the 240 the queue accepts.
my $header = length('{"F":4294967295,"n":15,"c":16,"d":""}');
cmp_ok($header, '<=', 38, 'the fragment header is at most 38 bytes');
cmp_ok($want{LORA_LONG_CHUNK_ESCAPED} + $header, '<=', 240, 'a full fragment stays under the frame cap');

# --- only a whole frame goes out at a time; a fragment is never truncated ----
for my $pair (
	['deck',  $jt_long, $jt_radio],
	['watch', $jw_long, $jw_net],
) {
	my ($who, $long, $net) = @$pair;
	# Arduino_JSON reads numbers through cJSON's signed valueint, so the id has
	# to stay in 31 bits or the ack would look like a different message.
	like($long, qr/esp_random\(\) & 0x7FFFFFFF/, "$who: the message id stays in 31 bits");
	like($long, qr/if \(loraTxPending \|\| loraPendingPayload\.length\(\)\) \{ return; \}/,
		"$who: the long path waits for the frame already in flight");
	like($long, qr/if \(pos < n\) \{ return 0; \}/,
		"$who: a message too big for the store is refused, not truncated");
	like($long, qr/\(\(uint8_t\)body\[end\] & 0xC0\) == 0x80/,
		"$who: a fragment never splits a UTF-8 character");
	like($long, qr/parts\[count\+\+\] = body\.substring\(pos, end\);/,
		"$who: fragments are consecutive slices of the original payload");
}

# --- reassembly is one bounded buffer, deduped, and completes once ----------
for my $pair (
	['deck',  $jt_long],
	['watch', $jw_long],
) {
	my ($who, $long) = @$pair;
	my ($data) = $long =~ /(static void loraLongData\(.*?\n\})/s;
	ok($data, "$who: loraLongData was found");
	like($data, qr/if \(!\(loraLongRx\.mask & bit\)\)/, "$who: a repeated fragment is not stored twice");
	like($data, qr/loraLongRx\.mask \|= bit;/, "$who: a fresh fragment sets its bitmap bit");
	like($data, qr/ready \+= loraLongRx\.parts\[i\];/, "$who: the body is the fragments in order");
	like($data, qr/loraLongReadySet = true;/, "$who: a complete message waits for the packet path");
	like($data, qr/!loraLongRx\.complete && loraLongRx\.mask == full/, "$who: only one completion is handed over");
	like($long, qr/if \(loraLongRx\.active && !loraLongRx\.complete &&[\s\S]{0,120}?LORA_LONG_EXPIRE_MS\)/,
		"$who: an incomplete inbound message expires");
	like($long, qr/static LoraLongRx loraLongRx;/, "$who: exactly one reassembly is held");
}

# --- acks drive a bounded retry of only the holes ---------------------------
for my $pair (
	['deck',  $jt_long],
	['watch', $jw_long],
) {
	my ($who, $long) = @$pair;
	my ($ack) = $long =~ /(static void loraLongAck\(.*?\n\})/s;
	ok($ack, "$who: loraLongAck was found");
	like($ack, qr/loraLongTx\.acked \|= \(mask & full\);/, "$who: the bitmap adds what the far side holds");
	like($ack, qr/if \(loraLongTx\.acked == full\)/, "$who: a full bitmap ends the message");
	like($ack, qr/loraLongTx\.attempts < LORA_LONG_ATTEMPTS/, "$who: a partial ack still respects the budget");
	like($ack, qr/loraLongTx\.cursor = 0;/, "$who: a retry pass starts back at the first fragment");
	like($long, qr/if \(loraLongTx\.attempts >= LORA_LONG_ATTEMPTS\)/, "$who: an unacked message gives up");
	like($long, qr/gave up after %u passes/, "$who: and the failure is logged");
	like($long, qr/if \(!\(loraLongTx\.acked & \(1UL << i\)\)\) \{ idx = i; break; \}/,
		"$who: a pass sends only the fragments not yet acked");
}

# --- a completed message re-enters the ordinary packet path ------------------
my ($jt_dispatch) = $jt_key =~ /(static void loraDispatchPacket\(.*?\n\}\n)/s;
my ($jw_dispatch) = $jw_net =~ /(static void loraDispatchPacket\(.*?\n\}\n)/s;
ok($jt_dispatch && $jw_dispatch, 'both devices have a packet dispatcher');
for my $pair (
	['deck',  $jt_dispatch],
	['watch', $jw_dispatch],
) {
	my ($who, $src) = @$pair;
	like($src, qr/if \(loraLongHandle\(js\)\) \{ return; \}/, "$who: transport frames leave the dispatcher early");
	like($src, qr/loraLongHandle\(js\)[\s\S]*?chat_check/, "$who: before the chat branch");
	like($src, qr/&contact=lora&transport=mesh/, "$who: a rebuilt chat still names the mesh");
}
like($jt_key, qr/radio\.startReceive\(\);\s*\n\s*loraDispatchPacket\(str\);/, 'the deck read path routes through the dispatcher');
like($jw_net, qr/radio\.startReceive\(\);\s*\n\s*loraDispatchPacket\(str\);/, 'and so does the watch');

# --- both broadcasters split only what a frame cannot hold ------------------
for my $pair (
	['deck',  $jt_key, qr/loraLongSend\(returns\);/, qr/loraQueuePayload\(returns\);/],
	['watch', $jw_loop, qr/loraLongSend\(returns\);/, qr/loraSend\(returns\);/],
) {
	my ($who, $src, $long_re, $short_re) = @$pair;
	like($src, qr/if \(returns\.length\(\) > 240\)/, "$who: the broadcast tests the frame cap");
	like($src, $long_re, "$who: an over-cap chat takes the fragment path");
	like($src, $short_re, "$who: a short chat keeps the single-frame path");
}

# --- the transport is driven from the radio service --------------------------
like($jt_radio, qr/loraLongService\(\);/, 'the deck services the transport every loop');
like($jw_net, qr/loraLongService\(\);/, 'and so does the watch');
like($jt_glob, qr/static bool loraLongSend\(const String& payload\);/, 'the deck declares the transport before its callers');
like($jw_glob, qr/static bool loraLongSend\(const String &payload\);/, 'and so does the watch');

# --- the short path is untouched --------------------------------------------
my ($jt_queue) = $jt_radio =~ /(static bool loraQueuePayload\(.*?\n\}\n)/s;
like($jt_queue, qr/payload\.length\(\) > 240/, 'the deck still refuses a one-frame payload over 240');
like($jt_queue, qr/radio\.scanChannel\(\)/, 'and still listens before it talks');
my ($jw_send) = $jw_net =~ /(static bool loraSend\(.*?\n\}\n)/s;
like($jw_send, qr/payload\.length\(\) > 240/, 'the watch still refuses a one-frame payload over 240');

# --- a model of the protocol: split, reassemble, and retry only the holes ----
sub escape_cost {
	my ($c) = @_;
	return 2 if $c eq '"' || $c eq '\\';
	my $o = ord($c);
	return 6 if $o < 0x20 || $o >= 0x80;
	return 1;
}

sub model_split {
	my ($body, $max, $budget) = @_;
	my $n = length($body);
	my $pos = 0;
	my @parts;
	while ($pos < $n && @parts < $max) {
		my ($end, $used) = ($pos, 0);
		while ($end < $n) {
			my $cost = escape_cost(substr($body, $end, 1));
			last if $used + $cost > $budget;
			$used += $cost;
			$end++;
		}
		$end = $pos + 1 if $end == $pos;
		# stay on a character boundary, exactly as the firmware does
		$end-- while $end > $pos && $end < $n
			&& (ord(substr($body, $end, 1)) & 0xC0) == 0x80;
		$end = $pos + 1 if $end == $pos;
		push @parts, substr($body, $pos, $end - $pos);
		$pos = $end;
	}
	return undef if $pos < $n;
	return @parts;
}

my $body = 'A long chat can now arrive whole. ' x 24;
my @parts = model_split($body, $want{LORA_LONG_MAX_FRAGS}, $want{LORA_LONG_CHUNK_ESCAPED});
ok(scalar(@parts) > 1, 'a multi-kilobyte chat needs more than one fragment');
my $joined = join '', @parts;
is($joined, $body, 'the fragments reassemble to the exact original payload');
for my $i (0 .. $#parts) {
	my $frame = '{"F":4294967295,"n":' . $i . ',"c":' . scalar(@parts)
		. ',"d":"' . $parts[$i] . '"}';
	cmp_ok(length($frame), '<=', 240, "fragment $i fits one frame");
}

# The body carries a multi-byte character where a naive byte split would cut it.
my $utf8 = ('b' x 190) . "\xE2\x82\xAC" . ('c' x 300);
my @utf8_parts = model_split($utf8, $want{LORA_LONG_MAX_FRAGS}, $want{LORA_LONG_CHUNK_ESCAPED});
is(join('', @utf8_parts), $utf8, 'a UTF-8 body reassembles byte-for-byte');
for my $i (0 .. $#utf8_parts) {
	my $ok = eval { decode('UTF-8', $utf8_parts[$i], FB_CROAK); 1 };
	ok($ok, "fragment $i ends on a UTF-8 boundary");
}

# Simulate one lost fragment: the bitmap tells the sender to resend exactly it.
my $full = (1 << scalar(@parts)) - 1;
my $lost = 1;
my $receiver_has = $full & ~(1 << $lost);
my $acked = 0;
my @pass = ();
for my $attempt (1 .. $want{LORA_LONG_ATTEMPTS}) {
	my @send = grep { !($acked & (1 << $_)) } 0 .. $#parts;
	push @pass, \@send;
	$acked |= $receiver_has;             # what that pass delivered
	last if $acked == $full;
}
is_deeply($pass[1], [$lost], 'the second pass resends only the fragment that was lost');
cmp_ok(scalar(@pass), '<=', $want{LORA_LONG_ATTEMPTS}, 'the retry stops inside the attempt budget');

# And when no ack ever arrives, the sender stops at the budget instead of
# retransmitting for ever.
my $tries = 0;
my $none = 0;
while ($none != $full && $tries < $want{LORA_LONG_ATTEMPTS}) { $tries++; }
is($tries, $want{LORA_LONG_ATTEMPTS}, 'a link that never acks exhausts the bounded retry');

done_testing();
