# tests-for: public/js/manager/studio/01_transport.js public/js/manager/studio/02_canvas.js public/js/manager/studio/03_editing.js public/js/manager/studio/04_knobs.js public/js/manager/studio/06_controls.js t/507-studio-video-clips.t
# covers:    A video take in the Studio timeline is more than a purple block.
#            Playback still rides its media element, but the take also asks the
#            audio decoder for the container's audio track (best effort, for the
#            waveform only - never scheduled as audio) and paints a detached,
#            once-built still thumbnail on the left of its clip. The engine
#            plan still blocks video, and the hidden monitor still previews it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root      = repo_root();
my $transport = read_file("$root/public/js/manager/studio/01_transport.js");
my $canvas    = read_file("$root/public/js/manager/studio/02_canvas.js");
my $edit      = read_file("$root/public/js/manager/studio/03_editing.js");
my $knobs     = read_file("$root/public/js/manager/studio/04_knobs.js");
my $load      = read_file("$root/public/js/manager/studio/06_controls.js");

ok(length $transport, 'the transport script is found');
ok(length $canvas,    'the canvas script is found');

# --- the decode request no longer skips video -------------------------------
my ($request) = $transport =~ /function studioTakeRequestBuffer\(take\) \{(.*?)\n\}/s;
ok(defined $request, 'the decode request is found');
$request = '' unless defined $request;
unlike($request, qr/indexOf\('video'\)[^\n]*return;/,
	'a video take is offered to the decoder instead of returning early');
like($request, qr/ctx\.decodeAudioData\(ab, resolve, reject\)/,
	'it still decodes through the audio context');
like($request, qr/if \(!\(take\.duration > 0\) && !video\) \{ take\.duration = audio\.duration \|\| 0; \}/,
	'the decoded audio length never shortens a video clip');
like($request, qr/take\.bufferFailed = true;/,
	'a container that will not decode is marked failed, not retried');
like($request, qr/could not decode take, falling back to its element/,
	'a failed decode leaves playback on the element');

# --- video is never scheduled as audio --------------------------------------
my ($uses) = $transport =~ /function studioTakeUsesBuffer\(take\) \{(.*?)\n\}/s;
ok(defined $uses, 'the schedule-or-element decision is found');
$uses = '' unless defined $uses;
my $video_at  = index($uses, "indexOf('video')");
my $buffer_at = index($uses, 'if (take.buffer)');
ok($video_at != -1 && $buffer_at != -1 && $video_at < $buffer_at,
	'a video take is refused before its decoded buffer is considered');
like($uses, qr/\{ return false; \}/, 'and it keeps its media element');

like($transport, qr/\/\/ A video take's decoded buffer is for the lane only; its element plays\./,
	'the scheduler says why it skips video');
like($transport, qr/if \(take\.encoding && take\.encoding\.indexOf\('video'\) !== -1\) \{ return; \}/,
	'the browser scheduler still never queues a video take');
like($transport, qr/if \(take\.encoding && take\.encoding\.indexOf\('video'\) !== -1\) \{ blocked\+\+; return; \}/,
	'the engine plan still blocks video');

# --- the stale comment describes all three paths ----------------------------
like($transport, qr/best-effort decoded waveform \+ still thumbnail/,
	'the transport describes element playback, decoded waveform and thumbnail');
like($canvas, qr/element playback \+ best-effort decoded waveform \+ still/,
	'the canvas describes the same three paths');

# --- the thumbnail helper ---------------------------------------------------
my ($thumb) = $canvas =~ /function studioVideoThumb\(take, ch\) \{(.*?)\n\}/s;
ok(defined $thumb, 'the thumbnail helper exists');
$thumb = '' unless defined $thumb;
like($thumb, qr/document\.createElement\('video'\)/,
	'it builds a detached video element');
like($thumb, qr/\.preload = 'metadata'/, 'it loads metadata only');
like($thumb, qr/\.muted = true;/, 'it is muted');
like($thumb, qr/\.playsInline = true;/, 'it plays inline');
like($thumb, qr/if \(take\.videoThumb\) \{ return take\.videoThumb; \}/,
	'a finished thumbnail is reused, not rebuilt');
like($thumb, qr/if \(!take\.encoding \|\| String\(take\.encoding\)\.indexOf\('video'\) === -1\) \{ return null; \}/,
	'a non-video take gets no thumbnail');
like($thumb, qr/if \(!take\.src \|\| take\.videoThumbPending \|\| take\.videoThumbFailed\) \{ return null; \}/,
	'one build per take, and a failure never loops');
like($thumb, qr/if \(take\.status == 'recording'\) \{ return null; \}/,
	'a recording take paints no thumbnail');
like($thumb, qr/take\.videoThumbPending = true;/, 'the build is marked pending');
like($thumb, qr/Number\(take\.offset\)/, 'the in-point comes from the take offset');
like($thumb, qr/var last = Math\.max\(0, dur - 0\.1\);/, 'the seek is clamped inside the file');
like($thumb, qr/if \(at <= 0\) \{ at = Math\.min\(0\.1, last\); \}/, 'a NaN/zero offset is made safe');
like($thumb, qr/el\.currentTime = at;/, 'it seeks to that in-point');
like($thumb, qr/el\.onloadedmetadata = seek;/, 'metadata starts the seek');
like($thumb, qr/el\.onseeked = paint;/, 'the frame is drawn only once the seek lands');
like($thumb, qr/document\.createElement\('canvas'\)/, 'it draws into a canvas');
like($thumb, qr/canvas\.width = STUDIO_VIDEO_THUMB_W;/, 'the thumb has a fixed width');
like($thumb, qr/canvas\.height = STUDIO_VIDEO_THUMB_H;/, 'and a fixed height');
like($thumb, qr/var scale = Math\.min\(canvas\.width \/ vw, canvas\.height \/ vh\);/, 'the frame is letterboxed');
like($thumb, qr/c\.fillStyle = '#000000';/, 'the letterbox mat is black');
like($thumb, qr/c\.drawImage\(el, dx, dy, dw, dh\);/, 'the current frame is drawn into the canvas');
like($thumb, qr/take\.videoThumb = canvas;/, 'the canvas is kept on the take');
like($thumb, qr/take\.videoThumbUrl = canvas\.toDataURL\('image\/png'\);/, 'a PNG URL is kept for the Media panel');
like($thumb, qr/delete take\.videoThumbPending;/, 'a finished build clears pending');
like($thumb, qr/studioDrawChannel\(ch\);/, 'a finished thumbnail repaints its lane');
like($thumb, qr/setTimeout\(function \(\) \{ fail\(\); \}, STUDIO_VIDEO_THUMB_TIMEOUT\)/,
	'a stalled container times out');
like($thumb, qr/take\.videoThumbFailed = true;/, 'a failure is remembered');
like($thumb, qr/el\.removeAttribute\('src'\); el\.load\(\);/, 'the failed element is released');

# --- the lane draws it -------------------------------------------------------
my ($channel) = $canvas =~ /function studioDrawChannel\(ch\) \{(.*?)\n\}/s;
ok(defined $channel, 'the channel painter is found');
$channel = '' unless defined $channel;
like($channel, qr/if \(isVideo && take\.status != 'recording'\) \{ studioVideoThumb\(take, ch\); \}/,
	'the lane schedules a thumbnail for a video take');
like($channel, qr/if \(take\.videoThumb && tw > 6\) \{/, 'it paints the thumbnail when one exists');
like($channel, qr/ctx\.drawImage\(take\.videoThumb, thumbX, thumbY, thumbW, thumbH\);/,
	'it blits the thumbnail into the clip');
like($channel, qr/thumbW = Math\.min\(tw - 6, Math\.round\(thumbH \* thumbAspect\)\)/,
	'its width is bounded by the clip and the thumb aspect');
like($channel, qr/ctx\.clip\(\);/, 'the image is clipped to the clip rect');
like($channel, qr/ctx\.strokeRect\(thumbX \+ 0\.5, thumbY \+ 0\.5/,
	'a thin border frames the still');
my $wave_at  = index($channel, 'var wave = studioTakeWaveform(take);');
my $image_at = index($channel, 'ctx.drawImage(take.videoThumb');
ok($wave_at != -1 && $image_at != -1 && $wave_at < $image_at,
	'the waveform is painted first, so the still cannot hide it everywhere');
like($channel, qr/ctx\.fillRect\(x, 3, tw, h - 6\);/, 'the clip fill remains');
like($channel, qr/'rgba\(120,60,190,0\.5\)'/, 'a video clip still fills purple');
like($channel, qr/if \(take\.loop && take\.duration > 0\) \{/, 'a looping video still ghosts its passes');
like($channel, qr/ctx\.strokeStyle = selected \? colour : '#04325f';/, 'selection still outlines the clip');
like($channel, qr/if \(xfDraw > 0 && take\.duration\) \{/, 'crossfade shading still runs');

# --- the video printed flag survives the song and the razor ------------------
like($knobs, qr/video_printed: take\.video_printed \? 1 : 0/,
	'the song record saves the video printed flag');
like($load, qr/video_printed: vr\['video_printed'\] \? true : false/,
	'a loaded take restores the video printed flag');
like($edit, qr/video_printed: !!take\.video_printed/,
	'a copied take carries the video printed flag');
like($edit, qr/if \(!noteSplit && take\.video_printed\) \{ right\.video_printed = true; \}/,
	'a split video take keeps its flag on both halves');
like($edit, qr/if \(!clip\.note_clip && clip\.video_printed\) \{ pasted\.video_printed = true; \}/,
	'a pasted video take keeps its flag');

# --- the hidden monitor is untouched ----------------------------------------
like($canvas, qr/function studioVideoPreview\(pos\)/, 'the hidden monitor preview still exists');
like($canvas, qr/var monitor = document\.getElementById\('studio_video_monitor'\);/, 'and reads the same element');

done_testing();
