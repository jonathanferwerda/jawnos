# tests-for: public/js/music.js
# covers:    The long-run behaviour of the Music engine-primary MSE player. A
#            node harness runs the marked MSE block for forty minutes of media
#            (9600 quarter-second fragments) against a fake DOM, MediaSource and
#            WebSocket, and checks that the played tail is pruned on the idle
#            edge so the buffered span stays near MUSIC_MSE_KEEP and the append
#            queue never passes MUSIC_MSE_QUEUE_MAX. It also exercises the end
#            latch: an `end` that beats `sourceopen`, an `end` that lands while
#            the SourceBuffer is `updating`, a reset/reconnect that clears the
#            end and the buffer, one endOfStream per run, and a later `ended`
#            event that cannot advance the queue a second time. The fake
#            MediaSource is spec-like (endOfStream throws InvalidStateError on a
#            closed source or a busy SourceBuffer) and the fake SourceBuffer's
#            remove really trims its ranges, so the span assertion is meaningful.
#
#            This is the fourth slice's long-running regression: the first three
#            were the end race, the primary handoff and the prune. It is
#            self-contained (it copies the fakes it needs) so t/535 can keep
#            driving the short cases.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root = repo_root();
my $js = read_file("$root/public/js/music.js");

# The implementation is one marked region; the node harness runs exactly it.
my ($mse) = $js =~ m!(// ---- the Music picture over MSE.*?)(?=function musicVideoStart\()!s;
ok(defined $mse && length $mse, 'the Music MSE block is present and marked');
$mse = '' unless defined $mse;

# --- the contract the soak relies on ----------------------------------------
like($mse, qr/var MUSIC_MSE_KEEP = 20;/, 'the played tail is kept for twenty seconds');
like($mse, qr/var MUSIC_MSE_QUEUE_MAX = 30;/, 'the append queue is bounded at 30 fragments');
like($mse, qr/var MUSIC_MSE_QUEUE_BYTES = 48 \* 1024 \* 1024;/, 'and at 48 MB');
like($mse, qr/var MUSIC_MSE_BUFFER_MAX = 60;/, 'the hard buffered ceiling is one minute');
like($mse, qr/var MUSIC_MSE_END_FALLBACK_MS = 3000;/, 'the end fallback is a bounded three seconds');
like($mse, qr/function musicVideoMseBufferedSpan\(\)/, 'the buffered span is observable');
like($mse, qr/if \(keepFrom <= start \+ 1\) \{ return; \}/,
	'the prune leaves a second of slack on the idle edge');
like($mse, qr/m\.ms\.endOfStream\(\);[\s\S]*?m\.end_pending = false;/,
	'endOfStream runs only from the maybe-end edge');

# --- the harness runs only when node is present -----------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if (!$node || !-x $node) {
	SKIP: { skip 'node is not available to exercise the long MSE run', 1; }
}
elsif (!$mse) {
	fail('the MSE block can be extracted for the node harness');
}
else {
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);

	print $fh <<'JS';
// --- a tiny DOM, MediaSource and WebSocket --------------------------------
function FakeEl(tag) {
	this.tagName = String(tag || 'div').toUpperCase();
	this.id = '';
	this.className = '';
	this.children = [];
	this.parentNode = null;
	this.previousSibling = null;
	this.nextSibling = null;
	this.attrs = {};
	this.style = { cssText: '' };
	this.listeners = {};
	this._currentTime = 0;
	this.bufferedRanges = [];
	this.paused = true;
	this.ended = false;
	this.readyState = 0;
	this.duration = NaN;
	this.playbackRate = 1;
	this.videoWidth = 0;
	this.videoHeight = 0;
	this.muted = false;
	this.defaultMuted = false;
	this._src = '';
	this._inDoc = true;
	this._rect = null;
	this._observers = [];
	// Substrings the element reports as playable; an empty list refuses all.
	this.playableTypes = [];
}
// currentTime and buffered are the truth; readyState is derived from whether
// currentTime sits inside an appended range, the way a browser derives it.
Object.defineProperty(FakeEl.prototype, 'currentTime', {
	get: function() { return this._currentTime || 0; },
	set: function(value) { this._currentTime = Number(value) || 0; this._refreshReady(); }
});
Object.defineProperty(FakeEl.prototype, 'buffered', {
	get: function() {
		var ranges = this.bufferedRanges;
		return {
			length: ranges.length,
			start: function(i) { return ranges[i][0]; },
			end: function(i) { return ranges[i][1]; }
		};
	}
});
Object.defineProperty(FakeEl.prototype, 'src', {
	get: function() { return this._src; },
	set: function(value) {
		this._src = String(value || '');
		var ms = urlToMs[this._src];
		if (ms) { ms._element = this; }
	}
});
FakeEl.prototype._refreshReady = function() {
	var ranges = this.bufferedRanges || [];
	if (!ranges.length) { this.readyState = 0; return; }
	var t = this._currentTime || 0;
	for (var i = 0; i < ranges.length; i++) {
		if (t >= ranges[i][0] && t < ranges[i][1]) { this.readyState = 4; return; }
	}
	this.readyState = 1;
};
FakeEl.prototype.setAttribute = function(k, v) {
	this.attrs[k] = String(v);
	if (k === 'class') { this.className = String(v); }
	if (k === 'style') { this.style.cssText = String(v); }
	this._notify(k);
};
FakeEl.prototype.getAttribute = function(k) {
	if (k === 'style') { return this.style.cssText || null; }
	return (this.attrs[k] != null) ? this.attrs[k] : null;
};
FakeEl.prototype.removeAttribute = function(k) {
	delete this.attrs[k];
	if (k === 'class') { this.className = ''; }
	if (k === 'style') { this.style.cssText = ''; }
	if (k === 'src') { this.src = ''; }
	this._notify(k);
};
FakeEl.prototype._notify = function(attr) {
	var list = this._observers || [];
	for (var i = 0; i < list.length; i++) {
		var ob = list[i];
		if (!ob.active) { continue; }
		var filter = ob.opts && ob.opts.attributeFilter;
		if (filter && filter.indexOf(attr) < 0) { continue; }
		ob.cb([{ type: 'attributes', attributeName: attr, target: this }], ob);
	}
};
FakeEl.prototype.getBoundingClientRect = function() { return this._rect; };
FakeEl.prototype.getContext = function() { return { drawImage: function() {} }; };
FakeEl.prototype.toDataURL = function() { return 'data:image/jpeg;base64,FRAME'; };
FakeEl.prototype.canPlayType = function(type) {
	var t = String(type || '');
	for (var i = 0; i < this.playableTypes.length; i++) {
		if (t.indexOf(this.playableTypes[i]) >= 0) { return 'probably'; }
	}
	return '';
};
FakeEl.prototype.addEventListener = function(ev, fn) {
	(this.listeners[ev] = this.listeners[ev] || []).push(fn);
};
FakeEl.prototype.removeEventListener = function(ev, fn) {
	this.listeners[ev] = (this.listeners[ev] || []).filter(function(f) { return f !== fn; });
};
FakeEl.prototype.dispatch = function(ev) {
	var list = (this.listeners[ev] || []).slice();
	for (var i = 0; i < list.length; i++) { list[i].call(this, { type: ev, target: this }); }
};
FakeEl.prototype._relink = function() {
	for (var i = 0; i < this.children.length; i++) {
		this.children[i].previousSibling = i ? this.children[i - 1] : null;
		this.children[i].nextSibling = (i + 1 < this.children.length) ? this.children[i + 1] : null;
	}
};
FakeEl.prototype.insertBefore = function(node, ref) {
	if (node.parentNode) { node.parentNode.removeChild(node); }
	var idx = (ref == null) ? this.children.length : this.children.indexOf(ref);
	if (idx < 0) { idx = this.children.length; }
	this.children.splice(idx, 0, node);
	node.parentNode = this;
	node._inDoc = true;
	this._relink();
	return node;
};
FakeEl.prototype.removeChild = function(node) {
	var idx = this.children.indexOf(node);
	if (idx < 0) { return node; }
	this.children.splice(idx, 1);
	node.parentNode = null;
	node.previousSibling = null;
	node.nextSibling = null;
	node._inDoc = false;
	this._relink();
	return node;
};
FakeEl.prototype.play = function() { this.paused = false; return Promise.resolve(); };
FakeEl.prototype.pause = function() { this.paused = true; };
FakeEl.prototype.load = function() {
	this._currentTime = 0;
	this.bufferedRanges = [];
	this.readyState = 0;
};

function FakeDocument() { this.all = []; this.listeners = {}; }
FakeDocument.prototype.createElement = function(tag) {
	var el = new FakeEl(tag);
	this.all.push(el);
	return el;
};
FakeDocument.prototype.getElementById = function(id) {
	for (var i = 0; i < this.all.length; i++) {
		if (this.all[i].id === id && this.all[i]._inDoc) { return this.all[i]; }
	}
	return null;
};
FakeDocument.prototype.addEventListener = function(ev, fn) {
	(this.listeners[ev] = this.listeners[ev] || []).push(fn);
};
FakeDocument.prototype.removeEventListener = function(ev, fn) {
	this.listeners[ev] = (this.listeners[ev] || []).filter(function(f) { return f !== fn; });
};

// A fragment is a quarter second of media. Each append extends the tail at the
// SourceBuffer's own position, so a long run really grows the range the prune
// has to cut back. remove() trims the ranges and republishes them on the
// element: a prune that does not reach the fake buffer would show up as a span
// that never shrinks, not as a check that silently passes.
var FRAG = 0.25;
function FakeSourceBuffer(codec) {
	this.codec = codec;
	this.mode = '';
	this.updating = false;
	this.timestampOffset = 0;
	this.appended = [];
	this.removed = [];
	this.listeners = {};
	this._ranges = [];
	this._pos = null;
	this._element = null;
}
FakeSourceBuffer.prototype.addEventListener = FakeEl.prototype.addEventListener;
FakeSourceBuffer.prototype.removeEventListener = FakeEl.prototype.removeEventListener;
FakeSourceBuffer.prototype.dispatch = FakeEl.prototype.dispatch;
FakeSourceBuffer.prototype._publish = function() {
	if (!this._element) { return; }
	this._element.bufferedRanges = this._ranges;
	this._element._refreshReady();
};
FakeSourceBuffer.prototype._addRange = function(a, b) {
	if (!(b > a)) { return; }
	var last = this._ranges[this._ranges.length - 1];
	if (last && a <= last[1] + 0.001) { last[1] = Math.max(last[1], b); }
	else { this._ranges.push([a, b]); }
};
FakeSourceBuffer.prototype.appendBuffer = function(chunk) {
	this.appended.push(chunk);
	this.updating = true;
	var start = (this._pos == null) ? (Number(this.timestampOffset) || 0) : this._pos;
	var end = start + FRAG;
	this._pos = end;
	this._addRange(start, end);
	this._publish();
};
FakeSourceBuffer.prototype.remove = function(a, b) {
	a = Number(a) || 0;
	b = Number(b);
	this.removed.push([a, b]);
	var out = [];
	for (var i = 0; i < this._ranges.length; i++) {
		var s = this._ranges[i][0], e = this._ranges[i][1];
		if (b <= s || a >= e) { out.push([s, e]); continue; }
		if (a > s) { out.push([s, a]); }
		if (b < e) { out.push([b, e]); }
	}
	this._ranges = out;
	this._publish();
};

// The number of endOfStream calls the whole harness saw; a run that ends more
// than once fails the per-run assertion.
var eosCount = 0;
function FakeMediaSource() {
	this.readyState = 'closed';
	this.listeners = {};
	this.sb = null;
	this.ended = false;
	this._element = null;
}
FakeMediaSource.isTypeSupported = function(type) {
	return /avc1\.42C01F/.test(String(type));
};
FakeMediaSource.prototype.addEventListener = FakeEl.prototype.addEventListener;
FakeMediaSource.prototype.removeEventListener = FakeEl.prototype.removeEventListener;
FakeMediaSource.prototype.dispatch = FakeEl.prototype.dispatch;
FakeMediaSource.prototype.addSourceBuffer = function(codec) {
	if (this.readyState !== 'open') { throw new Error('source is not open'); }
	this.sb = new FakeSourceBuffer(codec);
	this.sb._element = this._element;
	return this.sb;
};
FakeMediaSource.prototype.endOfStream = function() {
	// Like the spec: a closed source or a busy SourceBuffer (an append or remove
	// still in flight) throws InvalidStateError. The client must hold the end and
	// retry from sourceopen/updateend rather than drop it.
	if (this.readyState !== 'open') {
		var not_open = new Error('source is not open');
		not_open.name = 'InvalidStateError';
		throw not_open;
	}
	if (this.sb && this.sb.updating) {
		var busy = new Error('source buffer is updating');
		busy.name = 'InvalidStateError';
		throw busy;
	}
	eosCount++;
	this.ended = true;
	this.readyState = 'ended';
};

var sockets = [];
function FakeWebSocket(url) {
	this.url = url;
	this.readyState = 0;
	this.binaryType = 'blob';
	this.sent = [];
	this.onopen = null;
	this.onmessage = null;
	this.onerror = null;
	this.onclose = null;
	sockets.push(this);
}
FakeWebSocket.prototype.send = function(msg) { this.sent.push(msg); return true; };
FakeWebSocket.prototype.close = function() { this.readyState = 3; };
FakeWebSocket.prototype.open = function() { this.readyState = 1; if (this.onopen) { this.onopen(); } };
FakeWebSocket.prototype.message = function(data) { if (this.onmessage) { this.onmessage({ data: data }); } };

var document = new FakeDocument();
var rafQueue = [];
var observers = [];
function FakeMutationObserver(cb) {
	this.cb = cb;
	this.active = false;
	this.opts = null;
	this.target = null;
	observers.push(this);
}
FakeMutationObserver.prototype.observe = function(el, opts) {
	this.target = el;
	this.opts = opts || {};
	this.active = true;
	(el._observers = el._observers || []).push(this);
};
FakeMutationObserver.prototype.disconnect = function() { this.active = false; };
FakeMutationObserver.prototype.takeRecords = function() { return []; };
function flushRAF() {
	var q = rafQueue;
	rafQueue = [];
	for (var i = 0; i < q.length; i++) { q[i](0); }
}
var window = {
	MediaSource: FakeMediaSource,
	MutationObserver: FakeMutationObserver,
	requestAnimationFrame: function(fn) { rafQueue.push(fn); return rafQueue.length; },
	getComputedStyle: function() {
		return {
			objectFit: 'contain',
			objectPosition: '50% 50%',
			getPropertyValue: function(k) { return k === 'object-fit' ? 'contain' : '50% 50%'; }
		};
	},
	addEventListener: function() {},
	removeEventListener: function() {}
};
var location = { protocol: 'https:', host: 'jawn.test:3000' };
var urlSeq = 0;
var urlToMs = {};
var revoked = [];
var URL = {
	createObjectURL: function(ms) { var u = 'blob:test-' + (++urlSeq); urlToMs[u] = ms; return u; },
	revokeObjectURL: function(u) { revoked.push(u); delete urlToMs[u]; }
};
var WebSocket = FakeWebSocket;
var music_video = { fps: 30, quality: '1080p' };
var music_video_want_play = 0;
function musicVideoEnhanceValues() {
	return { contrast: 1.1, saturate: 1.2, brightness: 1, k: 0.1 };
}

var tree = { songs: [{ type: 'video', file: '/films/clip.mp4' }], sound: null };
var container = document.createElement('div');
var v = document.createElement('video');
v.id = 'video';
v.className = 'media_out video music_video_enhanced music_video_sharp';
v.setAttribute('style', 'max-height:100%;width:100%;top:103px;position:absolute;');
v.videoWidth = 1920;
v.videoHeight = 1080;
v.currentTime = 0;
v.paused = false;
v.ended = false;
v.playbackRate = 1;
var controls = document.createElement('div');
container.insertBefore(v, null);
container.insertBefore(controls, null);
tree.sound = v;

var fails = 0;
function ok(cond, name) {
	console.log((cond ? 'ok' : 'not ok') + ' - ' + name);
	if (!cond) { fails++; }
}
function is(a, b, name) {
	ok(a === b, name + (a === b ? '' : ' (got ' + a + ', want ' + b + ')'));
}
JS

	print $fh $mse, "\n";

	print $fh <<'JS';
// --- deterministic timers --------------------------------------------------
// Every setTimeout in the block (the stall watch, the hold watchdog, the
// end fallback) is captured here so the harness never waits on a real clock.
var timers = [];
setTimeout = function(fn, ms) { timers.push({ fn: fn, ms: ms, cancelled: false }); return timers.length - 1; };
clearTimeout = function(id) { if (id != null && timers[id]) { timers[id].cancelled = true; } };
function fireTimer(id) {
	if (id != null && timers[id] && !timers[id].cancelled) {
		timers[id].cancelled = true;
		timers[id].fn();
	}
}
// Read the field at call time: the first beat of a moving tail re-arms a new
// timer, and the second beat must fire that one, not the spent id.
function fireEndTimer(m) { fireTimer(m.end_timer); }

var advances = 0;
tree.sound.onended = function() { advances++; };

function beginRun(startAt, tag) {
	musicVideoMseStop();
	tree.songs[0].type = 'video';
	v.currentTime = startAt;
	v.paused = false;
	v.ended = false;
	music_video_want_play = 1;
	musicVideoMseStart();
	// The probe chooses the primary path in the browser; the harness sets the
	// same flag before the stream reply so resume/held are computed for it.
	music_video_mse.primary = true;
	var sock = sockets[sockets.length - 1];
	sock.open();
	sock.message(JSON.stringify({
		type: 'stream', stream: tag, start: startAt, format: 'fmp4', codec: 'avc1.42C01F'
	}));
	return { sock: sock, ms: music_video_mse.ms };
}
function openSource(run) {
	run.ms.readyState = 'open';
	run.ms.dispatch('sourceopen');
}
function appendOne(run) {
	run.sock.message(new ArrayBuffer(4));
	run.ms.sb.updating = false;
	run.ms.sb.dispatch('updateend');
	flushRAF();
}

// --- 1. the forty-minute soak ----------------------------------------------
// 40 min / 0.25 s = 9600 fragments. The overlay clock advances with them, so
// the prune sees the tail it is meant to drop. No real sleeping: the loop is
// the clock.
var KEEP = MUSIC_MSE_KEEP;
var QUEUE_MAX = MUSIC_MSE_QUEUE_MAX;
var FRAGMENTS = 9600;
var soak = beginRun(0, 'soak');
openSource(soak);
is(soak.ms.sb.appended.length, 0, 'the soak source opens empty');
var sb = soak.ms.sb;
var sawPrune = false;
var removedSeen = 0;
var postPruneMax = 0;
var spanMax = 0;
for (var i = 0; i < FRAGMENTS; i++) {
	music_video_mse.overlay.currentTime = i * FRAG;
	soak.sock.message(new ArrayBuffer(4));
	sb.updating = false;
	sb.dispatch('updateend');
	flushRAF();
	if (sb.removed.length !== removedSeen) {
		removedSeen = sb.removed.length;
		sawPrune = true;
		var justPruned = musicVideoMseBufferedSpan();
		if (justPruned > postPruneMax) { postPruneMax = justPruned; }
	}
	var span = musicVideoMseBufferedSpan();
	if (span > spanMax) { spanMax = span; }
	// Sample every 200 appends (50 s). 200 is a multiple of the five-fragment
	// cadence the prune settles into once it starts, so the sample lands just
	// after a prune rather than in the one-second slack before the next one.
	if (i % 200 === 0) {
		ok(music_video_mse.queue.length <= QUEUE_MAX,
			'soak ' + (i * FRAG) + 's: the append queue stays within MUSIC_MSE_QUEUE_MAX');
		if (sawPrune) {
			ok(musicVideoMseBufferedSpan() <= KEEP + 0.5,
				'soak ' + (i * FRAG) + 's: the buffered span stays within MUSIC_MSE_KEEP + 0.5');
		}
	}
}
is(sb.appended.length, FRAGMENTS, 'the soak appended every one of the 9600 fragments');
ok(sawPrune, 'the soak pruned the played tail');
ok(sb.removed.length > 0, 'the SourceBuffer really received a remove');
ok(postPruneMax <= KEEP + 0.5, 'every post-prune span is within MUSIC_MSE_KEEP + 0.5');
ok(spanMax <= KEEP + 2, 'the span never approaches the hard MUSIC_MSE_BUFFER_MAX ceiling');
ok(musicVideoMseBufferedSpan() >= KEEP - 1, 'the prune keeps the last minute of picture');
is(music_video_mse.queue.length, 0, 'the soak queue is empty at the end');
is(eosCount, 0, 'a live soak never calls endOfStream');
ok(!soak.ms.ended, 'and never ends its source');
musicVideoMseStop();

// --- 2. `end` before `sourceopen` ------------------------------------------
// The route sends `end` from a short timer, so after an auto-skip seek it can
// arrive while the source is still closed. It is held pending; the queued
// fragment appends first, and the updateend after that ends the source. The
// anchor then primes the overlay by 0.1 s, so the fallback's first beat sees a
// moving tail and re-arms; the second beat advances once.
var run1 = beginRun(5, 'e1');
var before1 = advances;
var eos1 = eosCount;
run1.sock.message(JSON.stringify({ type: 'end' }));
ok(music_video_mse.end_pending, 'end before sourceopen is held pending');
ok(!run1.ms.ended, 'and does not end a closed source');
is(eosCount, eos1, 'endOfStream is not called on a closed source');
run1.sock.message(new ArrayBuffer(4));
is(music_video_mse.queue.length, 1, 'a fragment waits in the queue until the source opens');
openSource(run1);
is(run1.ms.sb.appended.length, 1, 'the queued fragment appends on sourceopen');
ok(!run1.ms.ended, 'the queued fragment must append before the source can end');
ok(music_video_mse.end_pending, 'the end is still pending while the buffer updates');
is(eosCount, eos1, 'and endOfStream has still not run');
run1.ms.sb.updating = false;
run1.ms.sb.dispatch('updateend');
ok(run1.ms.ended, 'the updateend after the append ends the source');
ok(!music_video_mse.end_pending, 'the pending end is cleared once it ran');
ok(music_video_mse.end_timer != null, 'the fallback is armed after the source ends');
is(eosCount, eos1 + 1, 'endOfStream is called exactly once for the run');
is(advances, before1, 'the queue has not advanced before the tail is checked');
is(music_video_mse.overlay.currentTime, 5.1, 'the anchor primes the overlay by 0.1 s');
var firstTimer = music_video_mse.end_timer;
fireEndTimer(music_video_mse);
ok(music_video_mse.end_timer != null && music_video_mse.end_timer !== firstTimer,
	'a moving tail re-arms the fallback');
is(advances, before1, 'and does not advance while the tail is still moving');
fireEndTimer(music_video_mse);
is(advances, before1 + 1, 'a stalled tail advances exactly once');
ok(music_video_mse.end_timer == null, 'and the fallback is disarmed');
document.getElementById('music_video_mse').dispatch('ended');
is(advances, before1 + 1, 'a later ended event cannot advance twice');
run1.sock.message(JSON.stringify({ type: 'end' }));
is(eosCount, eos1 + 1, 'a repeated end frame does not call endOfStream again');
is(advances, before1 + 1, 'and cannot advance the queue again');

// --- 3. `end` while the SourceBuffer is `updating` ------------------------
var run2 = beginRun(10, 'e2');
openSource(run2);
is(run2.ms.sb.appended.length, 0, 'the end-while-updating source opens empty');
run2.sock.message(new ArrayBuffer(4));
ok(run2.ms.sb.updating, 'a fragment starts an append');
var before2 = advances;
var eos2 = eosCount;
run2.sock.message(JSON.stringify({ type: 'end' }));
ok(music_video_mse.end_pending, 'end while updating is held pending');
ok(!run2.ms.ended, 'the source waits for the append to finish');
is(eosCount, eos2, 'endOfStream is not called while the buffer is busy');
run2.ms.sb.updating = false;
run2.ms.sb.dispatch('updateend');
ok(run2.ms.ended, 'the updateend edge ends the source');
is(eosCount, eos2 + 1, 'endOfStream is called once on that edge');
is(advances, before2, 'the queue has not advanced before the fallback');
fireEndTimer(music_video_mse);
is(advances, before2, 'the first beat sees the anchor prime and re-arms');
fireEndTimer(music_video_mse);
is(advances, before2 + 1, 'the updateend end advances exactly once');
document.getElementById('music_video_mse').dispatch('ended');
is(advances, before2 + 1, 'a later ended event cannot advance twice');

// --- 4. a reset/reconnect clears the end and the buffer -------------------
var before3 = advances;
var eos3 = eosCount;
musicVideoMseReconnect();
ok(!music_video_mse.end_pending && !music_video_mse.end_advanced
	&& music_video_mse.end_timer == null && music_video_mse.end_last === 0,
	'a reconnect reset clears the pending end, the advance guard and the fallback');
is(music_video_mse.queue.length, 0, 'and empties the queue');
ok(music_video_mse.ms == null && music_video_mse.sb == null, 'and drops the source buffer');
is(music_video_mse.overlay.getAttribute('src'), null, 'and unbinds the overlay');
is(eosCount, eos3, 'a reset does not call endOfStream');
if (music_video_mse.reconnect_timer != null) {
	clearTimeout(music_video_mse.reconnect_timer);
	music_video_mse.reconnect_timer = null;
}
// A fresh run starts its own end state, so the previous run's end is gone.
var run3 = beginRun(20, 'e3');
openSource(run3);
appendOne(run3);
ok(!run3.ms.ended, 'a fresh run does not inherit the previous end');
ok(!music_video_mse.end_pending && !music_video_mse.end_advanced,
	'and its end state starts clear');
is(eosCount, eos3, 'no endOfStream arrives from the inherited end');
is(advances, before3, 'and no extra advance happens');

// --- 5. a stop forgets the run's end too -----------------------------------
musicVideoMseStop();
ok(!music_video_mse.end_pending && !music_video_mse.end_advanced
	&& music_video_mse.end_timer == null && music_video_mse.end_last === 0,
	'a stop clears the end state');
ok(music_video_mse.ms == null && music_video_mse.sb == null, 'and drops the source');
is(document.getElementById('music_video_mse'), null, 'and removes the overlay');

process.exit(fails ? 1 : 0);
JS

	close $fh;
	my $out = `$node $file 2>&1`;
	my $status = $?;
	unlink $file;
	is($status, 0, 'the forty-minute MSE soak harness passes in node')
		or diag($out);
	my $passed = () = $out =~ /^ok - /mg;
	cmp_ok($passed, '>=', 40, 'the node harness soaked the run and exercised the end latch');
}

done_testing();
