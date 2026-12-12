# tests-for: public/js/manager/remote/02_webrtc.js public/js/manager/remote.js
# covers:    The JRC1 chunk codec and the WebRTC transport binding section 10
#            gives the House viewer and the Windows endpoint: the two conformance
#            vectors, a >16 KiB round trip, and the abandonment rules.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../qa/lib", "t/lib", "qa/lib", "lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource qw(repo_root js_source);

my $root = repo_root();
my $part = "$root/public/js/manager/remote/02_webrtc.js";
ok(-f $part, 'the WebRTC transport part exists');

my $index = read_file("$root/public/js/manager/remote.js");
like($index, qr/\[\[js-split\]\]/, 'the viewer index carries a split manifest');
like($index, qr/02_webrtc\.js/, 'the manifest names the WebRTC part');

# ------------------------------------------------------- the wire contract
my $js = js_source('public/js/manager/remote/02_webrtc.js');
like($js, qr/0x4A,\s*0x52,\s*0x43,\s*0x31/, 'the codec spells the JRC1 magic');
like($js, qr/HEADER = 13/, 'the chunk header is 13 bytes');
like($js, qr/MAX_PAYLOAD = 16384/, 'one chunk payload is capped at 16 KiB');
like($js, qr/MAGIC\[0\]/, 'the decoder checks the magic before reading a field');
like($js, qr/KIND_JSON = 0/, 'kind 0 is JSON text');
like($js, qr/KIND_FRAME = 1/, 'kind 1 is a picture frame');
like($js, qr/KIND_CAMERA = 2/, 'kind 2 is a webcam frame');
like($js, qr/function sendCamera/, 'the viewer can send a camera message');
like($js, qr/W\.api\.camera/, 'and the camera path reaches the viewer');
like($js, qr/done\.kind === KIND_CAMERA/, 'an incoming camera message is routed');
like($js, qr/newer\(msg, latest\)/, 'a newer msg abandons an incomplete older one');
like($js, qr/entry\.parts !== parts/, 'a parts disagreement drops the message');

like($js, qr/CHANNEL_LABEL = 'jawnos-remote'/, 'the data channel is labelled jawnos-remote');

# The engine transport: where the page engine has no RTCPeerConnection the
# video engine terminates the data channel instead (signaling unchanged).
like($js, qr/typeof RTCPeerConnection === 'undefined'\) \{\s*\n\s*\/\/ No RTC in this engine/,
	'a missing RTCPeerConnection falls to the engine transport, not a refusal');
like($js, qr/function startEnginePeer\(\)/, 'the engine peer is a stand-in pc/dc pair');
like($js, qr/\/manager\/remote_engine/, 'brokering strings to the engine over the Manager route');
like($js, qr/engineCall\('begin'/, 'begin asks the engine for its offer');
like($js, qr/engineCall\('answer'/, 'the agent answer is fed to the engine');
like($js, qr/engineCall\('ice'/, 'and trickled ICE both ways');
like($js, qr/engineCall\('input'/, 'outbound JSON reassembles to one engine input');
like($js, qr/engineCall\('camera'/, 'and outbound camera frames ride the same path');
like($js, qr/feed\(KIND_FRAME/, 'inbound pictures re-enter the shared JRC1 receive path');
like($js, qr/feed\(KIND_JSON/, 'and inbound JSON takes the same road to deliver');
unlike($js, qr/This browser has no WebRTC\./, 'the old flat refusal is gone');
like($js, qr/createDataChannel\(CHANNEL_LABEL, \{ ordered: true \}\)/, 'one ordered data channel is created');
like($js, qr/stun:stun\.l\.google\.com:19302/, 'a public STUN default is present');
like($js, qr/ice_servers/, 'the room hello can supply ICE servers');
like($js, qr/type: 'offer'/, 'the viewer broadcasts an offer');
like($js, qr/type: 'answer'/, 'the viewer applies an answer');
like($js, qr/type: 'ice'/, 'the viewer trickles ICE');
like($js, qr/type: 'bye'/, 'Stop says bye to the agent jti');
like($js, qr/candidate\.toJSON\(\)/, 'ICE candidates travel as toJSON objects');
like($js, qr/sdpMid === undefined \|\| candidate\.sdpMid === null/, 'a missing sdpMid defaults to "0"');
like($js, qr/OPEN_TIMEOUT = 15000/, 'an unopened channel is abandoned after 15 s');

# --------------------------------------------------------------- keepalive
# The room socket is signaling only once the data channel opens, and the switch
# drops it after 120 s idle. The agent pings the protocol layer; the viewer,
# which cannot, sends an accepted relayed no-op instead.
my ($keepalive_ms) = $js =~ /KEEPALIVE_MS\s*=\s*(\d+)/;
ok(defined $keepalive_ms, 'the viewer names a keepalive interval');
is($keepalive_ms, 30000, 'the keepalive interval is 30 s');
ok(defined $keepalive_ms && $keepalive_ms > 0 && $keepalive_ms < 120000,
	'the keepalive stays under the 120 s switch idle timeout');
like($js, qr/type: 'video', want: 'off'/, 'the keepalive is a valid relayed `video` no-op');
unlike($js, qr/roomKeepalive[\s\S]{0,200}type: '(?:offer|answer|ice|bye)'/,
	'the keepalive never renegotiates or tears down');
like($js, qr/W\.keepalive = setInterval\(roomKeepalive, KEEPALIVE_MS\)/,
	'the keepalive starts on the room socket and keeps its handle');
like($js, qr/clearInterval\(W\.keepalive\)/, 'the keepalive interval is cleared');
like($js, qr/function clearKeepalive\(\) \{[^}]*clearInterval\(W\.keepalive\)/,
	'a separate clear lets the keepalive outlive the channel opening');
unlike($js, qr/function clearTimers\(\) \{[^}]*clearInterval/,
	'clearing the open timeout does not stop the keepalive');
like($js, qr/window\.jawnosRemoteWebrtc = \{[\s\S]*?KEEPALIVE_MS/, 'the interval is exposed for this test');
like($js, qr/function dropRoom/, 'the viewer can drop the idle room socket');
like($js, qr/isOpen\(W\.dc\)/, 'a leave after the channel opens keeps the session');
like($js, qr/ws\.close\(1000, 'room done'\)/, 'the room socket closes without the peer');
like($js, qr/switch's room hello, not the agent's protocol hello/, 'the switch hello and the agent hello stay separate');

# The agent's pending consent may arrive before its contract hello; accepting it
# must not mark the channel welcomed, which still waits for the real hello.
like($js, qr/!W\.welcomed && type !== 'hello' && type !== 'consent'/, 'a pending consent is accepted before the hello');
like($js, qr/if \(type === 'hello'\) \{ W\.welcomed = true; \}/, 'the channel is welcomed only on the real hello');

# --------------------------------------------------------- the codec under node
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 2 unless $node && -x $node;

	is(system($node, '--check', $part), 0, 'the WebRTC part parses');

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
'use strict';
var assert = require('assert');
var codec = require(process.argv[2]);

function hex(bytes) {
	var out = [];
	for (var i = 0; i < bytes.length; i++) {
		out.push((bytes[i] < 16 ? '0' : '') + bytes[i].toString(16).toUpperCase());
	}
	return out.join(' ');
}

// Section 10.4 vector 1: one JSON chunk, msg 7, part 0 of 1.
var welcome = '{"type":"welcome","version":1}';
var chunks = codec.encodeText(7, welcome);
assert.strictEqual(chunks.length, 1, 'welcome is one chunk');
assert.strictEqual(hex(chunks[0].subarray(0, 13)),
	'4A 52 43 31 00 07 00 00 00 00 00 01 00', 'welcome header');
assert.strictEqual(hex(chunks[0].subarray(13)), hex(codec.utf8Encode(welcome)), 'welcome payload');

var rx = new codec.Reassembler();
var done = rx.accept(chunks[0]);
assert(done, 'the welcome chunk reassembles');
assert.strictEqual(done.kind, codec.KIND_JSON, 'welcome is kind 0');
assert.strictEqual(done.msg, 7, 'welcome keeps msg 7');
assert.strictEqual(JSON.parse(codec.utf8Decode(done.bytes)).type, 'welcome', 'welcome parses');

// Section 10.4 vector 2: a picture split in two, msg 8, part 0 carries DIVM.
var frame = new Uint8Array(20000);
frame.set([0x44, 0x49, 0x56, 0x4D], 0);
frame[12] = 2;
for (var i = 16; i < frame.length; i++) { frame[i] = (i * 7) & 0xFF; }
var pic = codec.encode(codec.KIND_FRAME, 8, frame);
assert.strictEqual(pic.length, 2, 'the picture is two chunks');
assert.strictEqual(hex(pic[0].subarray(0, 13)),
	'4A 52 43 31 01 08 00 00 00 00 00 02 00', 'picture header');
var rx2 = new codec.Reassembler();
assert.strictEqual(rx2.accept(pic[0]), null, 'part 0 is not complete');
var picDone = rx2.accept(pic[1]);
assert(picDone, 'part 1 completes the picture');
assert.strictEqual(picDone.kind, codec.KIND_FRAME, 'the picture is kind 1');
assert.strictEqual(hex(picDone.bytes.subarray(0, 4)), '44 49 56 4D', 'the frame keeps DIVM');
assert.strictEqual(picDone.bytes.length, frame.length, 'the frame length survives');

// A JCAM webcam message is kind 2 and keeps its source byte.
var cam = new Uint8Array(64);
cam.set([0x4A, 0x43, 0x41, 0x4D], 0);
cam[4] = 1;
cam.set([0xFF, 0xD8, 0xFF], 13);
var camChunks = codec.encode(codec.KIND_CAMERA, 10, cam);
assert.strictEqual(camChunks.length, 1, 'a small camera frame is one chunk');
var rxCam = new codec.Reassembler();
var camDone = rxCam.accept(camChunks[0]);
assert(camDone, 'the camera frame reassembles');
assert.strictEqual(camDone.kind, codec.KIND_CAMERA, 'the camera frame is kind 2');
assert.strictEqual(hex(camDone.bytes.subarray(0, 4)), '4A 43 41 4D', 'the camera frame keeps JCAM');
assert.strictEqual(camDone.bytes[4], 1, 'the camera source survives');

// A >16 KiB message survives the same split and rejoin.
var big = new Uint8Array(40000);
for (var j = 0; j < big.length; j++) { big[j] = (j * 31) & 0xFF; }
var pieces = codec.encode(codec.KIND_JSON, 9, big);
assert(pieces.length > 2, 'a 40 KiB message is more than two chunks');
var rx3 = new codec.Reassembler();
var joined = null;
pieces.forEach(function (chunk) { var got = rx3.accept(chunk); if (got) { joined = got; } });
assert(joined, 'the big message completes');
assert.strictEqual(joined.bytes.length, big.length, 'the big message keeps its length');
assert.strictEqual(hex(joined.bytes), hex(big), 'the big message keeps its bytes');

// Rejections from section 10.3.
function header(kind, msg, part, parts) {
	var h = new Uint8Array(13);
	h.set([0x4A, 0x52, 0x43, 0x31]);
	h[4] = kind;
	h[5] = msg & 0xFF; h[6] = (msg >>> 8) & 0xFF; h[7] = (msg >>> 16) & 0xFF; h[8] = (msg >>> 24) & 0xFF;
	h[9] = part & 0xFF; h[10] = (part >>> 8) & 0xFF;
	h[11] = parts & 0xFF; h[12] = (parts >>> 8) & 0xFF;
	return h;
}
function chunk(kind, msg, part, parts, payload) {
	var h = header(kind, msg, part, parts);
	var out = new Uint8Array(h.length + payload.length);
	out.set(h, 0);
	out.set(payload, h.length);
	return out;
}
var a = new TextEncoder().encode('a');
var b = new TextEncoder().encode('b');

var rxParts = new codec.Reassembler();
assert.strictEqual(rxParts.accept(chunk(0, 5, 0, 2, a)), null, 'first part accepted');
assert.strictEqual(rxParts.accept(chunk(0, 5, 1, 3, b)), null, 'a parts disagreement yields no message');
assert.strictEqual(rxParts.accept(chunk(0, 5, 1, 2, b)), null, 'the dropped message stays dropped');

var rxIndex = new codec.Reassembler();
assert.strictEqual(rxIndex.accept(chunk(0, 6, 2, 2, a)), null, 'part >= parts is rejected');
assert.strictEqual(rxIndex.accept(header(0, 7, 0, 1)), null, 'a 0-byte payload is rejected');

var rxAbandon = new codec.Reassembler();
assert.strictEqual(rxAbandon.accept(chunk(0, 10, 0, 2, a)), null, 'an incomplete older message');
assert.strictEqual(rxAbandon.accept(chunk(0, 11, 0, 2, b)), null, 'a newer msg starts fresh');
assert.strictEqual(rxAbandon.accept(chunk(0, 10, 1, 2, b)), null, 'the abandoned older msg stays dropped');

console.log('jrc1 ok');
JS
	close $fh;
	my $out = `$node "$harness" "$part" 2>&1`;
	my $rc = $? >> 8;
	is($rc, 0, 'the JRC1 codec passes its node checks') or diag($out);
}

done_testing();
