# tests-for: templates/apps/video/script.html.ep
# covers:    The player's wheel/finger guard. A wheel or a finger over a Music
#            drawer, a detail sheet or any inner scroller belongs to that
#            scroller - it must not change the video volume or scrub the
#            picture. The guard excludes #music_audio_panel, #music_remote_panel,
#            #music_configuration and every .music_cfg_drawer by name, and, more
#            generally, returns false for a target inside any ancestor (up to but
#            not including the gesture root) whose computed overflow-y is auto or
#            scroll and which can actually scroll. The handlers return before
#            touching the volume or the seek, and never preventDefault when the
#            guard says no. The guard body is extracted from the template and run
#            in node; static checks pin the markup and the handler gating.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

my $script = read_file("$FindBin::Bin/../templates/apps/video/script.html.ep");

# --- the named exclusions ---------------------------------------------------
like($script, qr/#music_library, #music_configuration, #music_audio_panel, #music_remote_panel, #music_padlock/, 
	'the guard excludes the library, the configuration sheet and both drawers');
like($script, qr/\.music_cfg_drawer, \.jog_wheel, \.music_chapters/, 'and every config drawer class, keeping the chapter row excluded');

# --- the scrollable-ancestor rule ------------------------------------------
like($script, qr/document\.querySelector\(<%= \$miss %>GestureRoot\)/,
	'the guard resolves the gesture root so it stops before it');
like($script, qr/while \(node && node !== root && node\.nodeType == 1\) \{/,
	'it walks from the target up to, not including, the root');
like($script, qr/cs\.overflowY \|\| cs\.getPropertyValue\('overflow-y'\)/,
	'it reads the computed overflow-y of each ancestor');
like($script, qr/\(oy == 'auto' \|\| oy == 'scroll'\) && node\.scrollHeight > node\.clientHeight \+ 1/,
	'and takes a real scroller (auto/scroll with room to scroll) as its own');

# --- the handlers gate on the guard and return -----------------------------
like($script, qr/vidOn\(<%= \$miss %>WheelEvent, <%= \$miss %>GestureRoot, function\(e\) \{\s*\n\s*if \(!<%= \$miss %>GestureAllowed\(e\.target, 'wheel'\)\) \{ return; \}/,
	'the wheel handler returns before doing anything when the guard says no');
like($script, qr/vidOn\('touchstart', <%= \$miss %>GestureRoot, function\(e\) \{\s*\n\s*if \(!<%= \$miss %>GestureAllowed\(e\.target, 'touch'\)\) \{ <%= \$miss %>Touch\.active = false; return; \}/,
	'and a refused touchstart never arms the drag');
# The wheel handler must not preventDefault before the guard; the only
# preventDefault in the gestures is on a touchmove that has already been armed.
my ($wheel) = $script =~ /(vidOn\(<%= \$miss %>WheelEvent, <%= \$miss %>GestureRoot, function\(e\) \{.*?\n\t+\}\);)/s;
ok($wheel, 'the wheel handler is readable as a hunk');
unlike($wheel || '', qr/preventDefault/, 'the wheel handler never preventDefaults - a scroller keeps its wheel');

# A two-finger sideways swipe over the picture is a nudge, not a leap: it scrubs
# a quarter second a pixel, half the old half-second rate.
like($wheel, qr/<%= \$miss %>ScrubBy\(deltaX \* 0\.25 \* speed\);/,
	'a sideways trackpad swipe scrubs at a quarter second a pixel');
unlike($wheel, qr/deltaX \* 0\.5 \* speed/, 'the old half-second rate is gone');

# --- run the actual guard in node ------------------------------------------
my ($guard) = $script =~ /(function <%= \$miss %>GestureAllowed\(target, mode\) \{.*?\n\t*\})\s*function <%= \$miss %>SeekTo/s;
ok($guard && length $guard, 'the guard is extractable for the node harness');
$guard =~ s/<%= \$miss %>/vid/g if $guard;

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if (!$node || !-x $node) {
	SKIP: { skip 'node is not available to run the scroll guard', 1; }
}
elsif (!$guard) {
	fail('the guard can be extracted for the node harness');
}
else {
	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);

	print $fh <<'JS';
// --- a tiny DOM -----------------------------------------------------------
var vidGestureRoot = '#music';
var rootEl = { nodeType: 1, id: 'music', className: '', tagName: 'DIV', parentNode: null,
	scrollHeight: 10, clientHeight: 10, _style: { overflowY: 'hidden' } };

function make(tag, attrs) {
	var el = {
		nodeType: 1,
		tagName: String(tag || 'div').toUpperCase(),
		id: (attrs && attrs.id) || '',
		className: (attrs && attrs.className) || '',
		parentNode: null,
		scrollHeight: (attrs && attrs.scrollHeight) || 10,
		clientHeight: (attrs && attrs.clientHeight) || 10,
		_style: { overflowY: (attrs && attrs.overflowY) || 'hidden' }
	};
	return el;
}
function nest(child, parent) { child.parentNode = parent; return child; }

// closest(): check the element and its ancestors for any comma-listed simple
// selector (#id, .class, tag), which is all the guard ever passes.
function matches(el, sel) {
	sel = sel.trim();
	if (!sel) { return false; }
	if (sel.charAt(0) === '#') { return el.id === sel.slice(1); }
	if (sel.charAt(0) === '.') { return (' ' + el.className + ' ').indexOf(' ' + sel.slice(1) + ' ') >= 0; }
	return (el.tagName || '').toLowerCase() === sel.toLowerCase();
}
function closestAny(el, selector) {
	var sels = selector.split(',');
	for (var e = el; e; e = e.parentNode) {
		for (var i = 0; i < sels.length; i++) {
			if (matches(e, sels[i])) { return true; }
		}
	}
	return false;
}
function $(el) {
	return { closest: function(selector) { return { length: closestAny(el, selector) ? 1 : 0 }; } };
}
var document = { querySelector: function(sel) { return sel === '#music' ? rootEl : null; } };
var window = {
	getComputedStyle: function(el) {
		return {
			overflowY: el._style.overflowY,
			getPropertyValue: function(k) { return k === 'overflow-y' ? el._style.overflowY : ''; }
		};
	}
};

var fails = 0;
function ok(cond, name) {
	console.log((cond ? 'ok' : 'not ok') + ' - ' + name);
	if (!cond) { fails++; }
}
function is(a, b, name) { ok(a === b, name + (a === b ? '' : ' (got ' + a + ', want ' + b + ')')); }

JS

	print $fh $guard, "\n";

	print $fh <<'JS';
// --- a target inside the audio drawer -------------------------------------
var audioPanel = make('div', { id: 'music_audio_panel', className: 'music_cfg_drawer', overflowY: 'auto', scrollHeight: 600, clientHeight: 300 });
nest(audioPanel, rootEl);
var audioChild = nest(make('div', {}), audioPanel);
is(vidGestureAllowed(audioChild, 'wheel'), false, 'a wheel inside #music_audio_panel is not the picture gesture');
is(vidGestureAllowed(audioChild, 'touch'), false, 'a finger inside #music_audio_panel is not the picture gesture');

// --- a target inside the remote drawer ------------------------------------
var remotePanel = make('div', { id: 'music_remote_panel', className: 'music_cfg_drawer', overflowY: 'auto', scrollHeight: 500, clientHeight: 200 });
nest(remotePanel, rootEl);
is(vidGestureAllowed(nest(make('span', {}), remotePanel), 'wheel'), false, 'a wheel inside #music_remote_panel is refused');

// --- a config drawer by class only ----------------------------------------
var cfg = make('div', { className: 'music_cfg_drawer', overflowY: 'scroll', scrollHeight: 400, clientHeight: 100 });
nest(cfg, rootEl);
is(vidGestureAllowed(nest(make('div', {}), cfg), 'wheel'), false, 'a .music_cfg_drawer is refused even without a matching id');

// --- an inner scroller that has no special id or class --------------------
var scroller = make('div', { overflowY: 'auto', scrollHeight: 800, clientHeight: 400 });
nest(scroller, rootEl);
is(vidGestureAllowed(nest(make('div', {}), scroller), 'wheel'), false,
	'a wheel inside any ancestor that can scroll is owned by that scroller');
is(vidGestureAllowed(nest(make('div', {}), scroller), 'touch'), false,
	'and a finger inside it is a scroll, not a drag');

// --- a scroller with no room to scroll does not win -----------------------
var shortScroll = make('div', { overflowY: 'auto', scrollHeight: 100, clientHeight: 100 });
nest(shortScroll, rootEl);
is(vidGestureAllowed(nest(make('div', {}), shortScroll), 'wheel'), true,
	'an overflow-y:auto box that cannot scroll does not swallow the wheel');

// --- the bare picture keeps the gesture -----------------------------------
var picture = make('div', {});
nest(picture, rootEl);
is(vidGestureAllowed(picture, 'wheel'), true, 'a wheel over the bare picture still scrubs');
is(vidGestureAllowed(picture, 'touch'), true, 'a finger over the bare picture still works');

// --- a hidden overflow (not auto/scroll) is not a scroller ----------------
var plain = make('div', { overflowY: 'hidden', scrollHeight: 900, clientHeight: 100 });
nest(plain, rootEl);
is(vidGestureAllowed(nest(make('div', {}), plain), 'wheel'), true,
	'a non-scrolling overflow does not own the wheel');

process.exit(fails ? 1 : 0);
JS

	close $fh;
	my $out = `$node $file 2>&1`;
	my $status = $?;
	unlink $file;
	is($status, 0, 'the scroll guard harness passes in node') or diag($out);
	my $passed = () = $out =~ /^ok - /mg;
	cmp_ok($passed, '>=', 10, 'the node harness exercised drawers, inner scrollers, the bare picture and non-scrollers');
}

done_testing();
