# tests-for: public/js/music.js
# covers:    The Music visualiser and the remote-picture receiver stop drawing
#            when their surface has no box on screen, and resume on their own.
#
# The desktop shell runs with --disable-backgrounding-occluded-windows, so
# document.hidden stays false while a window is merely behind another. The
# drawing must therefore ask its own canvas for a layout box, not the document.
# The live finding: musicVisual.mode is 'none' with the player idle, yet the
# visualiser's rAF loop and the receiver's decode keep running.

use strict;
use warnings;

use Test::More;
use RepoSource qw(js_source);

my $js = js_source('js/music.js');

# --- one honest answer to "is the drawing on screen?" -----------------------
like($js, qr/function musicVisualShown\(parts\) \{/,
	'the visualiser has one on-screen guard');
like($js, qr/function musicVisualShown\(parts\) \{[\s\S]{0,900}?canvas\.getBoundingClientRect/,
	'it asks the canvas for a layout box, not document.hidden alone');
like($js, qr/function musicVisualShown\(parts\) \{[\s\S]{0,1400}?cs\.display == 'none' \|\| cs\.visibility == 'hidden'/,
	'a display:none or visibility:hidden surface is not shown');
like($js, qr/function musicVisualShown\(parts\) \{[\s\S]{0,1800}?box\.right <= 0 \|\| box\.bottom <= 0 \|\| box\.left >= vw \|\| box\.top >= vh/,
	'a surface parked off the viewport is not shown');

# --- apply and frame both park when it is not shown --------------------------
like($js, qr/function musicVisualApply\(\) \{[\s\S]{0,800}?if \(!musicVisualShown\(parts\)\) \{ musicVisualPark\(\); return; \}/,
	'apply parks instead of starting a loop nobody can see');
like($js, qr/function musicVisualFrame\(ts\) \{[\s\S]{0,1400}?if \(!musicVisualShown\(parts\)\) \{ musicVisualPark\(\); return; \}/,
	'a running frame that finds no box parks the loop');

# --- mode 'none' never starts a loop ----------------------------------------
like($js, qr/function musicVisualApply\(\) \{[\s\S]{0,300}?musicVisual\.mode == 'none'\) \{ musicVisualUnobserve\(\); musicVisualStop\(\); return; \}/,
	'mode none stops and never schedules a frame');
like($js, qr/function musicVisualFrame\(ts\) \{[\s\S]{0,300}?musicVisual\.mode == 'none'\) \{\s*musicVisualStop\(\);\s*return;/,
	'a frame with no mode stops too');

# --- it comes back on its own ----------------------------------------------
like($js, qr/new IntersectionObserver\(function\(entries\)/,
	'an observer watches the drawing surface');
like($js, qr/if \(on\) \{ musicVisual\.lastDraw = 0; musicVisualApply\(\); \}/,
	'a surface that comes back resumes the loop');
like($js, qr/\$\(window\)\.on\('focus pageshow', function\(\) \{/,
	'a focused window resumes the drawing');
like($js, qr/function musicVisualUnobserve\(\)/,
	'the observer is released when the surface changes');

# --- the remote-picture receiver follows the same rule ----------------------
like($js, qr/function musicVideoReceiverShown\(r\) \{[\s\S]{0,900}?canvas\.getBoundingClientRect/,
	'the receiver asks the same on-screen question');
like($js, qr/function musicVideoReceiverFrame\(buf\) \{[\s\S]{0,500}?if \(!musicVideoReceiverShown\(r\)\) \{ return; \}/,
	'a receiver frame no one can see is dropped, not decoded');
like($js, qr/function musicVideoReceiverDraw\(\) \{[\s\S]{0,400}?if \(!musicVideoReceiverShown\(r\)\) \{ return; \}/,
	'the receiver draws only when its overlay has a box');
like($js, qr/r\.timer = setInterval\(musicVideoReceiverDraw, 1000 \/ 30\);/,
	'it draws at most thirty frames a second');
like($js, qr/r\.arriveAt && \(arrived - r\.arriveAt\) < 1000 \/ 30/,
	'arriving frames are held to the same thirty a second');
like($js, qr/r\.drawAt && \(now - r\.drawAt\) < 1000 \/ 30/,
	'an engine frame is drawn at most thirty a second, at full size');

# --- a local picture keeps the native element ------------------------------
like($js, qr/function musicVideoReceiverNative\(info\) \{/,
	'a film this machine already shows is recognised');
like($js, qr/function musicVideoReceiverNative\(info\) \{[\s\S]{0,900}?name != file/,
	'it matches the stream title to the local track');
like($js, qr/function musicVideoReceiverOpen\(stream, info\) \{[\s\S]{0,500}?if \(musicVideoReceiverNative\(info\)\) \{ return; \}/,
	'no second canvas is built beside the native picture');

done_testing();
