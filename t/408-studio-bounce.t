# tests-for: public/js/manager/studio/03_editing.js public/js/manager/studio/16_bounce.js public/js/manager/studio.js public/js/manager/studio/01_transport.js public/js/manager/studio/04_knobs.js public/js/manager/studio/06_controls.js public/js/manager/studio/12_export.js public/js/manager/studio/17_tools.js
# covers:    The Studio bounce: Delete and Bounce rows in the take menu; an
#            explicit loop range ({start, end} seconds) that the transport
#            repeats and the Select tool can set; a take printed through its
#            channel's Out pedals and played dry afterwards on a second bus;
#            the selection bounce that renders before it edits; and the channel
#            fader that moves both buses together.

use strict;
use warnings;

use FindBin;
use Test::More;

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

my $edit      = slurp("$root/public/js/manager/studio/03_editing.js");
my $bounce    = slurp("$root/public/js/manager/studio/16_bounce.js");
my $studio    = slurp("$root/public/js/manager/studio.js");
my $transport = slurp("$root/public/js/manager/studio/01_transport.js");
my $knobs     = slurp("$root/public/js/manager/studio/04_knobs.js");
my $load      = slurp("$root/public/js/manager/studio/06_controls.js");
my $export    = slurp("$root/public/js/manager/studio/12_export.js");
my $tools     = slurp("$root/public/js/manager/studio/17_tools.js");

# --- the take menu grows Delete and Bounce ----------------------------------
like($edit, qr/studioClipMenuRow\(menu, 'delete', studioLayoutText\('Delete'\)/,
	'the take menu offers Delete');
like($edit, qr/studioClipMenuRow\(menu, 'bounce', studioLayoutText\('Bounce'\)/,
	'the take menu offers Bounce');
like($edit, qr/command == 'delete'[\s\S]{0,120}studioRemoveTake\(hit\.ch, hit\.take\)/,
	'Delete removes the clicked take');
like($edit, qr/command == 'bounce'[\s\S]{0,500}studioBounceTake\(hit\.ch, hit\.take\)/,
	'Bounce prints the clicked take');

# --- an explicit loop range wins over the bar count -------------------------
my ($region) = $edit =~ /function studioLoopRegion\(\) \{(.*?)\n\}/s;
ok(defined $region, 'the loop region reader is found');
$region = '' unless defined $region;
like($region, qr/var end = studioKnobNumber\(r\.end, 0\);/,
	'the reader takes the saved end');
like($region, qr/if \(end > start\) \{ return \{ start: r\.start, bars: r\.bars, end: r\.end \}; \}/,
	'an explicit end is returned as-is');
like($region, qr/end: r\.start \+ \(r\.bars \* bar\)/,
	'a bar-only region still ends on the bar');

like($edit, qr/function studioSetLoopRange\(start, end\)/,
	'the Select tool has a loop-range hook');
my ($set) = $edit =~ /function studioSetLoopRange\(start, end\) \{(.*?)\n\}/s;
ok(defined $set, 'the loop-range setter is found');
$set = '' unless defined $set;
like($set, qr/from = Math\.max\(0, from\);/, 'the start is clamped at zero');
like($set, qr/if \(!\(to > from\)\) \{ return false; \}/, 'an empty or reversed range is refused');
like($set, qr/mixer\['time'\]\['loop_region'\] = \{/,
	'the range is stored on the transport');
like($set, qr/start: from,/, 'the stored range keeps its start');
like($set, qr/end: to,/, 'the stored range keeps its explicit end');
like($set, qr/bars: Math\.max\(1, Math\.round\(\(to - from\) \/ studioBarSeconds\(\)\)\)/,
	'the bar count is kept as a snap hint');
like($set, qr/mixer\['time'\]\['loop'\] = 'ongoing';/, 'setting a range starts the loop');
like($set, qr/#studio_loop'\)\.attr\('enabled', 'ongoing'\)/, 'the loop button shows ongoing');
like($set, qr/css\(\{ 'background-color': 'red' \}\)/, 'the loop button shows the range is live');
like($set, qr/studioSaver\(\);[\s\S]{0,40}studioDrawTracks\(\);/, 'the range is saved and drawn');

# --- a printed take carries its own chain -----------------------------------
like($bounce, qr/function studioBounceChain\(off, c\)/, 'the bounce builds an offline chain');
my ($chain) = $bounce =~ /function studioBounceChain\(off, c\) \{(.*?)\n\}/s;
ok(defined $chain, 'the chain builder is found');
$chain = '' unless defined $chain;
like($chain, qr/studioInsert\(off, ins\.name\)/, 'each insert is built on the offline context');
like($chain, qr/var values = ins\.values \|\| \{\};/, 'the live insert values are read');
like($chain, qr/built\.set\(control, values\[control\]\)/, 'each control value is applied');
like($chain, qr/built\.setBypass\(!!ins\.bypassed\)/, 'the footswitch travels with the insert');

like($bounce, qr/async function studioBounceTake\(ch, take\)/, 'a take can be printed');
my ($take) = $bounce =~ /async function studioBounceTake\(ch, take\) \{(.*?)\n\}/s;
ok(defined $take, 'the per-take bounce is found');
$take = '' unless defined $take;
like($take, qr/!c\.outInserts \|\| !c\.outInserts\.length[\s\S]{0,180}There is no pedal chain to print on this track\./,
	'an empty chain is refused with a sentence');
like($take, qr/var chain = studioBounceChain\(off, c\);/, 'the take renders through the chain');
like($take, qr/src\.start\(0, offset, span\);/, 'the take starts at its own in-point');
like($take, qr/var rendered = await off\.startRendering\(\);/, 'the render is offline');
like($take, qr/var data = studioBufferToWav\(rendered\);/, 'the render becomes a WAV');
like($take, qr/take\.offset = 0;/, 'the printed take starts at its own beginning');
like($take, qr/take\.buffer = rendered;/, 'the printed buffer replaces the source');
like($take, qr/take\.data = data;/, 'the WAV blob is kept for saving');
like($take, qr/take\.src = null;/, 'the old URL is dropped');
like($take, qr/take\.uuid = null;/, 'the printed take is a fresh file');
like($take, qr/take\.encoding = 'audio\/wav';/, 'the printed take is encoded as WAV');
like($take, qr/take\.printed = true;/, 'the take is marked printed');
like($take, qr/indexOf\('video'\) !== -1[\s\S]{0,120}no pedal chain to print/,
	'a video take is refused by name');
like($take, qr/delete take\.engine_file;/, 'the old staged engine file is forgotten');
like($take, qr/take\.waveform = null;/, 'the old waveform is forgotten');
like($take, qr/take\.waveformL = null;/, 'the left view is forgotten too');
like($take, qr/take\.waveformR = null;/, 'and the right view');
unlike($take, qr/take\.startTime =/, 'the timeline slot is left alone');
unlike($take, qr/take\.duration =/, 'the take length is left alone');
like($take, qr/studioReindexTakes\(ch\);[\s\S]{0,80}studioSaver\(\);[\s\S]{0,40}studioTakesChanged\(\)/,
	'the printed take is reindexed, saved and re-scheduled');

# --- the dry playback bus ---------------------------------------------------
like($studio, qr/printBus: ctx\.createGain\(\)/, 'the channel engine owns a print bus');
like($studio, qr/c\.printBus\.connect\(c\.playPan\);/, 'the print bus skips the Out chain');
like($transport, qr/var bus = \(take\.printed && c\.printBus\) \? c\.printBus : c\.playBus;/,
	'the scheduler sends a printed take to the print bus');
like($transport, qr/inserts: take\.printed \? \[\] : inserts/,
	'the engine clip plan leaves a printed take dry');

like($studio, qr/function studioChannelFader\(ch, gain\)/, 'one helper moves the fader');
my ($fader) = $studio =~ /function studioChannelFader\(ch, gain\) \{(.*?)\n\}/s;
ok(defined $fader, 'the fader helper is found');
$fader = '' unless defined $fader;
like($fader, qr/\[c\.playBus, c\.printBus\]\.forEach/, 'both take buses move together');
like($transport, qr/studioChannelFader\(ch, c\.playBus\.gain\.value\)/,
	'the playback mix mirrors the fader onto the print bus');
like($transport, qr/c\.playBus\.gain\.value = studioFaderGain\([\s\S]*?\) \* \(silent \? 0 : 1\);/,
	'the play bus still carries the mute and solo factor');
like($knobs, qr/studioChannelFader\(ch, studioFaderGain\(value\)\)/, 'the volume setter writes both buses');

# --- bouncing a selection ---------------------------------------------------
like($bounce, qr/async function studioBounceSelection\(start, end, channels\)/,
	'a selected range can be bounced');
my ($sel) = $bounce =~ /async function studioBounceSelection\(start, end, channels\) \{(.*?)\n\}/s;
ok(defined $sel, 'the selection bounce is found');
$sel = '' unless defined $sel;
like($sel, qr/var keys = Object\.keys\(map\)/, 'the channel map is walked');
like($sel, qr/!c\.outInserts \|\| !c\.outInserts\.length\) \{ continue; \}/,
	'a channel with no chain is skipped');
like($sel, qr/await studioBounceSpan\(c, takes, from, to\)/, 'each channel is rendered over the span');
my $render_at = index($sel, 'await studioBounceSpan');
my $clear_at = index($sel, 'studioBounceClearSpan');
ok($render_at >= 0 && $clear_at > $render_at, 'the render happens before the timeline is edited');
like($sel, qr/m\.media\.out\.push\(printed\);/, 'one printed take joins the channel');
like($sel, qr/printed: true/, 'the new take is marked printed');
like($sel, qr/startTime: from,/, 'the new take starts at the range start');
like($sel, qr/duration: to - from,/, 'the new take spans the range');
like($sel, qr/buffer: render\.buffer \|\| null,/, 'the new take carries the rendered buffer, or null for a server file');
like($sel, qr/data: render\.data \|\| null,/, 'the new take carries its WAV blob, or null for a server file');
like($sel, qr/src: render\.src \|\| null,/, 'an engine render lands as a server-file take');
like($sel, qr/studioTakeRequestBuffer\(printed\)/, 'a server-file printed take is decoded like a loaded take');
like($sel, qr/encoding: 'audio\/wav',/, 'the new take is encoded as WAV');
like($sel, qr/uuid: null,/, 'the new take is a fresh file');
like($sel, qr/return bounced;/, 'the channel count is returned');

# --- the engine bounce: selection first, browser span as fallback -----------
like($bounce, qr/async function studioBounceEngineRender\(start, duration, builder, status_text\)/,
	'the engine bounce is one helper');
my ($engine_render) = $bounce =~ /async function studioBounceEngineRender\(start, duration, builder, status_text\) \{(.*?)\n\}/s;
ok(defined $engine_render, 'the engine render helper is found');
$engine_render = '' unless defined $engine_render;
like($engine_render, qr/await studioEngineTransportSongFields\(from\)/,
	'the song comes from the transport builder');
like($engine_render, qr/await builder\(song\)/, 'a caller builder reshapes the song');
like($engine_render, qr/song\.position = from;/, 'the bounce start is the song position');
like($engine_render, qr/song\.loop_start = 0;/, 'the song loop start is off for a bounce');
like($engine_render, qr/song\.loop_end = 0;/, 'and the song loop end too');
like($engine_render, qr/delete song\.start;/, 'no separate start rides beside the position');
unlike($engine_render, qr/start_fields\.start/, 'the start is not posted on top of the position');
like($engine_render, qr/studioBounceEnginePost\('bounce_engine', start_fields\)/,
	'the engine bounce start is posted');
like($engine_render, qr/song_json: JSON\.stringify\(song\)/, 'the song rides as song_json');
like($engine_render, qr/ack\.ok !== 1 \|\| ack\.fallback/, 'a refusal or fallback ack yields null');
like($engine_render, qr/studioBounceEnginePost\('bounce_status', \{ job: job, path: path \}\)/,
	'the job is polled by status');
like($engine_render, qr/studioVideoBounceWait\(1000\)/, 'the poll waits a second between status calls');
like($engine_render, qr/status\.state === 'done'/, 'a done job resolves the render');
like($engine_render, qr/budget_ms = Math\.max\(budget_ms, \(span \* 6 \+ 300\) \* 1000\)/,
	'the poll deadline grows with the span past the five minute floor');
like($engine_render, qr/Date\.now\(\) > deadline\) \{[\s\S]{0,120}studioBounceEngineAbort\(job, path\);[\s\S]{0,60}return null;/,
	'an exceeded deadline aborts the job and falls back');
like($engine_render, qr/cancelled\.cancelled = true;/, 'a user cancel throws cancelled instead of falling back');
like($engine_render, qr/if \(!has_clips && !has_synth\) \{ return null; \}/,
	'a song narrowed to nothing is refused rather than printed as silence');
like($engine_render, qr/Printing the pedal chain/, 'the existing bounce status is shown while it renders');
like($bounce, qr/async function studioBounceEngineAbort\(job, path\)/, 'one abort helper serves cancel and deadline');
like($bounce, qr/studioBounceEnginePending[\s\S]{0,300}studioBounceEngineCancel = true;/,
	'the shared cancel request flags a pending engine job');
like($sel, qr/e\.cancelled\) \{ engine_cancelled = true; break; \}/,
	'a cancelled engine job stops the selection without a browser fallback');

like($transport, qr/async function studioEngineTransportSongFields\(pos, gain_override\)/,
	'the transport song builder is shared with a start');
my ($song_fields) = $transport =~ /async function studioEngineTransportSongFields\(pos, gain_override\) \{(.*?)\n\}/s;
ok(defined $song_fields, 'the transport song wrapper is found');
$song_fields = '' unless defined $song_fields;
like($song_fields, qr/var fields = studioEngineTransportFields\(pos, gain_override\);/,
	'the wrapper starts from the transport fields');
like($song_fields, qr/fields\.clips = await studioEngineClipStageAll\(plan\);/,
	'the wrapper stages the clip plan files');
like($song_fields, qr/fields\.sends = studioEngineSends\(\);/, 'the wrapper carries the sends');
like($song_fields, qr/fields\.drums = drums;/, 'the wrapper carries the drum chart');
like($song_fields, qr/fields\.synth_clips = studioEngineSynthClipPlan\(\);/, 'the wrapper carries the synth clips');
like($song_fields, qr/plan\.blocked > 0/, 'a blocked clip plan refuses whole');

like($bounce, qr/function studioBounceEngineChannelSong\(ch\)/,
	'a selection channel narrows the song to itself');
my ($channel_song) = $bounce =~ /function studioBounceEngineChannelSong\(ch\) \{(.*?)\n\}/s;
ok(defined $channel_song, 'the channel song builder is found');
$channel_song = '' unless defined $channel_song;
like($channel_song, qr/studioBounceEngineFilterSong\(song, \[ch\], true\)/,
	'the channel bounce narrows through the shared set filter, normalising');
like($channel_song, qr/delete song\.drums;/, 'the drum chart does not print into one channel');
like($channel_song, qr/delete song\.master;/, 'the master rack does not print into one channel');
like($channel_song, qr/song\.gain = 0;/, 'no click prints into a printed channel take');

# --- the shared set filter and the export builder -----------------------------
my ($filter_song) = $bounce =~ /function studioBounceEngineFilterSong\(song, channels, normalize\) \{(.*?)\n\}/s;
ok(defined $filter_song, 'the shared channel-set filter is found');
$filter_song = '' unless defined $filter_song;
like($filter_song, qr/keep\[n\] = true/, 'the filter builds its channel set');
like($filter_song, qr/!!keep\[Number\(clip\.channel\)\]/, 'only clips on a kept channel ride');
like($filter_song, qr/song\.clips\.forEach\(function \(clip\) \{ clip\.gain = 1; clip\.pan = 0; \}\)/,
	'the bounce normalises clip gain and pan to unity/centre');
like($filter_song, qr/synth_clips[\s\S]{0,300}!!keep\[Number\(clip\.channel\)\]/,
	'synth clips filter to the same channel set');
like($filter_song, qr/synth_clips\.clips\.forEach\(function \(clip\) \{ clip\.gain = 1; \}\)/,
	'a normalised synth clip resets to unity gain');

my ($export_song) = $bounce =~ /function studioBounceEngineSelectionSong\(channels, includeMaster\) \{(.*?)\n\}/s;
ok(defined $export_song, 'the selection export song builder is found');
$export_song = '' unless defined $export_song;
like($export_song, qr/studioBounceEngineFilterSong\(song, channels, false\)/,
	'the export narrows to the selected channels without normalising');
unlike($export_song, qr/clip\.gain = 1/, 'the export never resets clip gain to unity');
unlike($export_song, qr/clip\.pan = 0/, 'the export never recentres clip pan');
like($export_song, qr/!clip\.stream/, 'a stream clip drops from the export song');
like($export_song, qr/delete song\.synth_clips;/, 'no synth voice rides a selection export');
like($export_song, qr/delete song\.drums;/, 'no drum chart rides a selection export');
like($export_song, qr/delete song\.sends;/, 'no send rides a selection export');
like($export_song, qr/song\.gain = 0;/, 'no click rides a selection export');
like($export_song, qr/if \(!includeMaster\) \{[\s\S]{0,120}delete song\.master;[\s\S]{0,40}delete song\.master_values;/,
	'the master rack rides a selection export only with the master box');

like($sel, qr/await studioBounceEngineRender\(from, to - from, studioBounceEngineChannelSong\(ch\)\)/,
	'the selection tries the engine per channel first');
like($sel, qr/engine\.src[\s\S]{0,200}renders\.push/, 'an engine answer joins the renders as a server file');
like($bounce, qr/single-take bounce[\s\S]{0,120}stays in the browser/,
	'the single-take bounce stays a browser render');

my ($clear) = $bounce =~ /function studioBounceClearSpan\(ch, start, end, videoOnly, mediaOnly\) \{(.*?)\n\}/s;
ok(defined $clear, 'the span clearing helper is found');
$clear = '' unless defined $clear;
like($clear, qr/studioSplitTake\(ch, hit\.take, hit\.at\)/, 'straddling takes are split at the edge');
like($clear, qr/studioRemoveTake\(ch, take\)/, 'takes wholly inside the range are removed');
like($clear, qr/if \(videoOnly && !studioVideoBounceIsVideo\(take\)\)/, 'a video bounce clears only video takes');
like($clear, qr/if \(mediaOnly && take\.note_clip\)/, 'a range clears audio and video without touching notes');

# --- the video bounce -------------------------------------------------------
like($bounce, qr/async function studioVideoBounceTake\(ch, take, start, end\)/,
	'a video take is bounced through the video engine');
my ($video) = $bounce =~ /async function studioVideoBounceTake\(ch, take, start, end\) \{(.*?)\n\}/s;
ok(defined $video, 'the video bounce is found');
$video = '' unless defined $video;
like($bounce, qr/\/\^blob:\/i\.test\(src\)[\s\S]{0,40}\^data:/,
	'a browser-only blob or data take is refused before the engine starts');
like($video, qr/This video take is only in this browser; save or import it as a server file first\./,
	'and the refusal is a plain sentence');
like($video, qr/var clipStart = Math\.max\(from, takeStart\);/, 'the range is clipped to the take start');
like($video, qr/var clipEnd = Math\.min\(to, takeStart \+ takeSpan\);/, 'and to the take end');
like($video, qr/var sourceStart = studioBounceNumber\(take\.offset, 0\) \+ \(clipStart - takeStart\);/, 'the file in-point follows the clip');
like($video, qr/studioVideoBounceExtract\(src, ch\)/, 'the take audio is extracted first');
like($video, qr/studioBounceChain\(off, studioChannelEngine\(ch\)\)/, 'the audio renders through the track Out chain');
like($video, qr/studioBounceSchedule\(off, chain\.input, synthetic, decoded, clipStart, clipEnd\)/,
	'the synthetic take places the decoded audio across the clip');
like($video, qr/studioBufferToWav\(rendered\)/, 'the audio half is a WAV');
like($video, qr/studioVideoBounceRender\(ch, src, sourceStart, span, wav, 0\)/,
	'the engine record and mux run in the shared helper');
like($video, qr/studioVideoBounceStore\(ch, clipStart, span, result, false\)/,
	'a single clip stores without clearing the audio takes');
like($video, qr/if \(studioVideoBounceBusy\) \{[\s\S]{0,100}A video bounce is already running\./,
	'a second bounce is refused');
like($video, qr/studioVideoBounceRestoreStatus\(prior\)/, 'a failure puts the status line back');

# --- the shared extract, render and store helpers ----------------------------
like($bounce, qr/async function studioVideoBounceExtract\(src, ch, start, duration\)/,
	'the take audio extract is a helper');
my ($extract) = $bounce =~ /async function studioVideoBounceExtract\(src, ch, start, duration\) \{(.*?)\n\}/s;
ok(defined $extract, 'the extract helper is found');
$extract = '' unless defined $extract;
like($extract, qr/body\.append\('action', 'extract'\)/, 'the extract action is posted');
like($extract, qr/body\.append\('src', src\)[\s\S]{0,40}body\.append\('channel', String\(ch\)\)/,
	'the extract posts the take file and channel');
like($extract, qr/body\.append\('start', String\(from\)\)/, 'the extract can start at a source offset');
like($extract, qr/body\.append\('duration', String\(span\)\)/, 'and take only the needed duration');
like($extract, qr/decoder\.decodeAudioData\(bytes\)/, 'the WAV is decoded in the browser');

like($bounce, qr/async function studioVideoBounceRecordVideo\(src, sourceStart, span/,
	'the engine recording tail is a reusable helper');
my ($record_video) = $bounce =~ /async function studioVideoBounceRecordVideo\(src, sourceStart, span, ch, etaAfter\) \{(.*?)\n\}/s;
ok(defined $record_video, 'the record helper is found');
$record_video = '' unless defined $record_video;
like($record_video, qr/studioVideoEngineStart\(\{ kind: 'take', src: src, ch: Number\(ch\) \}/,
	'the engine plays the take with that track board');
like($record_video, qr/studioVideoEngineSeek\(sourceStart\)/, 'the engine seeks to the clip in-point');
like($record_video, qr/var framesBefore = studioVideoEngineFrames;[\s\S]{0,140}studioVideoBounceFrames\(framesBefore, 5000\)/,
	'the record waits for a frame after the seek');
like($record_video, qr/var paused = studioVideoEnginePause\(true\);[\s\S]{0,420}studioVideoEnginePause\(false\)/,
	'the engine pauses on the seeked frame and resumes for the record');
like($record_video, qr/studioVideoEngineClockClear\(\);[\s\S]{0,120}studioVideoEngineSilentRecording = true/,
	'the seek clock is cleared before the silent record is armed');
like($record_video, qr/studioVideoEngineSilentRecording = true;/, 'the intermediate recording is silent');
like($record_video, qr/var until = Date\.now\(\) \+ Math\.max\(0, span\) \* 1000 \+ 500;[\s\S]{0,320}studioVideoBounceRecord\(false\)/,
	'the helper records for the span, then stops');
like($record_video, qr/return recordedSrc;/, 'the helper hands back the recorded take file');

like($bounce, qr/async function studioVideoBounceRender\(ch, src, sourceStart, span, wav, etaAfter\)/,
	'the mux is still a reusable helper');
my ($render) = $bounce =~ /async function studioVideoBounceRender\(ch, src, sourceStart, span, wav, etaAfter\) \{(.*?)\n\}/s;
ok(defined $render, 'the render helper is found');
$render = '' unless defined $render;
like($render, qr/await studioVideoBounceRecordVideo\(src, sourceStart, span, ch, etaAfter\)/,
	'the render records the video through the board first');
like($render, qr/studioVideoBounceMux\(ch, recordedSrc, wav, sourceStart, span, true\)/,
	'then the manager muxes the recorded video with the WAV');
unlike($render, qr/studioVideoEngineSeek/, 'the render no longer drives the board itself');
like($bounce, qr/form\.append\('action', 'bounce_video'\)/, 'the manager muxes the two halves');
like($bounce, qr/form\.append\('video', videoSrc\)[\s\S]{0,120}form\.append\('video_temp', '1'\)/,
	'the engine file is a temporary video');
like($bounce, qr/form\.append\('audio', wav, 'bounce\.wav'\)/, 'the printed WAV is the audio half');
like($bounce, qr/form\.append\('start', String\(sourceStart\)\)[\s\S]{0,80}form\.append\('duration', String\(span\)\)/,
	'the mux is placed at the clip');
my ($record) = $bounce =~ /function studioVideoBounceRecord\(on\) \{(.*?)\n\}/s;
ok(defined $record, 'the record step is a promise');
$record = '' unless defined $record;
like($record, qr/studioVideoEngineRecord\(on/,
	'the recording starts and stops through the engine');

like($bounce, qr/function studioVideoBounceStore\(ch, clipStart, span, result, clearAll\)/,
	'the muxed take is stored by a shared helper');
my ($store) = $bounce =~ /function studioVideoBounceStore\(ch, clipStart, span, result, clearAll\) \{(.*?)\n\}/s;
ok(defined $store, 'the store helper is found');
$store = '' unless defined $store;
like($store, qr/studioBounceClearSpan\(ch, clipStart, clipStart \+ span, !clearAll, !!clearAll\)/,
	'a range bounce clears every take; a single clip only the video take');
like($bounce, qr/studioVideoBounceStore\(ch, from, span, (?:result|printedResult|mixedResult), true\)/, 'a range asks for the audio takes to be replaced');
like($store, qr/encoding: 'video\/webm'/, 'the new take is a WebM video');
like($store, qr/video_printed: true/, 'and is marked video printed');
like($store, qr/name: studioBounceText\('Bounced video'\)/, 'the new take is named Bounced video');
like($store, qr/duration: span,/, 'the timeline take is the requested span');
like($store, qr/studioReindexTakes\(ch\);[\s\S]{0,80}studioSaver\(\);[\s\S]{0,40}studioTakesChanged\(\);[\s\S]{0,40}studioDrawChannel\(ch\);[\s\S]{0,40}studioDrawTracks\(\)/,
	'the new take is reindexed, saved and drawn');
like($store, qr/Bounced the video section\./, 'the status names the result');

# --- the multi-take montage --------------------------------------------------
like($bounce, qr/async function studioVideoBounceRange\(ch, start, end\)/,
	'a selection across several video takes is a montage');
my ($range) = $bounce =~ /async function studioVideoBounceRange\(ch, start, end\) \{(.*?)\n\}/s;
ok(defined $range, 'the montage bounce is found');
$range = '' unless defined $range;
like($range, qr/studioVideoBounceIsVideo\(take\)[\s\S]{0,80}studioBounceTakeOverlaps\(take, from, to\)/,
	'the montage collects the video takes over the range');
like($range, qr/takes\.sort\(function \(a, b\) \{[\s\S]{0,140}startTime/,
	'the takes are walked in time order');
like($range, qr/There is no video take on this track in the range\./,
	'an empty range is refused in plain words');
like($range, qr/segments\.push\(\{ gap: clipStart - cursor \}\)/, 'an uncovered span becomes a gap segment');
like($range, qr/segments\.push\(\{ src: src, start: segStart, duration: segSpan, printed: !!take\.video_printed \}\)/,
	'a covered span becomes a source segment tagged with its state');
like($range, qr/pieces\.push\(\{ src: src, start: segStart, duration: segSpan, at: clipStart, printed: !!take\.video_printed \}\)/,
	'each audio piece knows whether it is printed');
like($range, qr/var segStart = Math\.max\(0, studioBounceNumber\(take\.offset, 0\) \+ \(clipStart - ts\)\);/,
	'the segment start follows the take offset');
like($range, qr/cursor = clipEnd;/, 'the cursor prevents overlapping takes from repeating');
like($range, qr/segments\.push\(\{ gap: to - cursor \}\)/, 'a trailing gap reaches the range end');
like($range, qr/studioVideoBounceExtract\(pieces\[i\]\.src, ch, pieces\[i\]\.start, pieces\[i\]\.duration\)/,
	'each segment extracts only its own clip audio');
like($range, qr/catch \(e\) \{ decoded = null; \}[\s\S]{0,80}if \(!decoded\) \{ continue; \}/,
	'a take with no audio contributes silence');
like($range, qr/startTime: pieces\[i\]\.at,[\s\S]{0,40}offset: 0,[\s\S]{0,40}duration: pieces\[i\]\.duration/,
	'the synthetic take sits at the segment start');
like($range, qr/studioBounceChain\(off, studioChannelEngine\(ch\)\)/, 'the whole range renders through the Out chain');
like($range, qr/var anyRaw = pieces\.some\(function \(piece\) \{ return !piece\.printed; \}\)/,
	'an Out chain is built whenever a raw piece is present');
like($range, qr/pieces\[i\]\.printed \? off\.destination : chain\.input/,
	'printed audio stays dry and raw audio runs through the chain');
like($bounce, qr/studioBufferToWav\(rendered\)/, 'the montage audio is a WAV');
like($bounce, qr/form\.append\('action', 'montage'\)/, 'the manager is asked for a montage');
like($bounce, qr/form\.append\('segments', JSON\.stringify\(segments\)\)/, 'the src and gap segments are posted');
like($range, qr/studioVideoBounceRender\(ch, montageSrc, 0, span, wav, 0\)/,
	'the montage is recorded from its own beginning');
like($range, qr/studioVideoBounceCleanup\(montageSrc\)/, 'the montage temp is cleaned up');
like($range, qr/studioVideoBounceStore\(ch, from, span, result, true\)/,
	'one video take stands in for the whole range');
like($range, qr/if \(studioVideoBounceBusy\) \{[\s\S]{0,100}A video bounce is already running\./,
	'a second montage bounce is refused');
like($range, qr/studioVideoBounceRestoreStatus\(prior\)/, 'a montage failure puts the status line back');

like($edit, qr/indexOf\('video'\) !== -1[\s\S]{0,220}\? studioVideoBounceTake\(hit\.ch, hit\.take,/,
	'the clip menu uses the video bounce for a video take');
like($sel, qr/studioVideoBounceIsVideo\(take\) && studioBounceTakeOverlaps\(take, from, to\)/,
	'the selection finds the video takes over the range');
like($sel, qr/if \(videos\.length\) \{ videoJobs\.push\(\{ ch: ch \}\); continue; \}/,
	'one or more video takes are queued for the montage');
unlike($sel, qr/Several video takes cover this range/, 'several video takes are no longer refused');
like($sel, qr/await studioVideoBounceRange\(videoJobs\[j\]\.ch, from, to\)/,
	'the queued channel runs the montage after the audio renders');

# --- the parts are in the split manifest ------------------------------------
like($studio, qr/16_bounce\.js\s+-\s+print a take or a selection/,
	'the bounce part is named in the [[js-split]] manifest');

# --- printed survives a save and a reload -----------------------------------
like($knobs, qr/printed: take\.printed \? 1 : 0/, 'the song record saves the printed flag');
like($knobs, qr/video_printed: take\.video_printed \? 1 : 0/, 'the song record saves the video printed flag');
like($load, qr/printed: vr\['printed'\] \? true : false/, 'a loaded take restores the printed flag');
like($load, qr/video_printed: vr\['video_printed'\] \? true : false/,
	'a loaded take restores the video printed flag');
like($bounce, qr/if \(take\.printed\) \{[\s\S]{0,120}already printed/,
	'a printed take is not printed a second time');

# --- printed is mixed dry by the exporter -----------------------------------
like($export, qr/\(entry\.takes \|\| \[\]\)\.some\(function \(take\) \{ return take && take\.printed; \}\)/,
	'the exporter creates a dry path only when a printed take is present');
like($export, qr/var destination = \(take\.printed && input\.dry\) \? input\.dry : input\.input;/,
	'the mix schedules a printed take dry');
like($tools, qr/var destination = \(take\.printed && input\.dry\) \? input\.dry : input\.input;/,
	'the selection export schedules a printed take dry');
like($studio, qr/if \(c\.printBus\) \{ c\.printBus\.connect\(sink\); \}/,
	'a printed take still reaches the channel\'s output send');


# --- mixed printed/raw ranges are joined, never graded twice ----------------
like($bounce, qr/async function studioVideoBounceSelection\(sel\)/,
	'a selection can bounce only its video tracks');
like($bounce, qr/var printedCount = 0;/, 'the range counts the printed takes');
like($range, qr/var mixed = printedCount > 0 && printedCount < takes\.length;/,
	'a mixed printed/raw range is recognised');
unlike($range, qr/mixes video takes already printed with raw ones/,
	'a mixed range is no longer refused');
like($range, qr/var allPrinted = printedCount === takes\.length && takes\.length > 0;/,
	'an all-printed range is recognised');
like($range, qr/if \(allPrinted\)[\s\S]{0,520}studioVideoBounceMux\(ch, montageSrc, wav, 0, span, true\)/,
	'an all-printed range is concatenated and muxed, not recorded again');
like($range, qr/if \(!mixed\)[\s\S]{0,520}studioVideoBounceRender\(ch, montageSrc, 0, span, wav, 0\)/,
	'an all-raw range is still recorded through the board');

# --- the mixed range is split into runs of one state ------------------------
like($range, qr/var runs = \[\];[\s\S]{0,80}var leading = \[\];[\s\S]{0,80}var current = null;/,
	'the ordered segments are grouped into runs');
like($range, qr/if \(segment\.gap != null\) \{[\s\S]{0,120}current\.segments\.push\(segment\);/,
	'a gap joins the run it touches');
like($range, qr/if \(!current\) \{ leading\.push\(segment\); return; \}/,
	'leading gaps are held for the first run');
like($range, qr/current = \{ printed: printed, segments: leading\.slice\(\), span: 0 \};/,
	'the first run is built with those leading gaps');
like($range, qr/leading\.forEach\(function \(gap\) \{ current\.span \+= gap\.gap; \}\);/,
	'the leading gaps add to the first run span');
like($range, qr/else if \(current\.printed !== printed\) \{/,
	'a change of printed state starts a new run');
like($range, qr/current\.segments\.push\(segment\);\n\s*current\.span \+= segment\.duration;/,
	'a source segment adds to its run span');
like($range, qr/studioVideoBounceMontage\(ch, run\.segments\)/,
	'each run is montaged on its own');
like($range, qr/if \(!run\.printed\) \{[\s\S]{0,140}studioVideoBounceRecordVideo\(runSrc, 0, run\.span, ch, rawAfter\)/,
	'a raw run is recorded through its board');
like($range, qr/var runVideo = runSrc;/, 'a printed run keeps its montage unchanged');
like($range, qr/studioVideoBounceConcat\(runVideos\)/, 'the run videos are concatenated');
like($range, qr/studioVideoBounceMux\(ch, concatSrc, wav, 0, span, true\)/,
	'the concatenated video is muxed with the whole WAV');
like($range, qr/studioVideoBounceStore\(ch, from, span, mixedResult, true\)/,
	'one take replaces the whole mixed range');
like($range, qr/for \(var c = 0; c < runVideos\.length; c\+\+\) \{ await studioVideoBounceCleanup\(runVideos\[c\]\); \}/,
	'the run videos are cleaned up after the concat');
like($range, qr/for \(var m = 0; m < temps\.length; m\+\+\) \{ await studioVideoBounceCleanup\(temps\[m\]\); \}/,
	'every leftover montage temp is cleaned up too');

like($bounce, qr/async function studioVideoBounceMontage\(ch, segments\)/,
	'one montage helper serves every range shape');
like($bounce, qr/async function studioVideoBounceConcat\(clips\)/,
	'the run videos are joined by the concat action');
like($bounce, qr/form\.append\('action', 'concat'\)/, 'the manager is asked to concat');
like($bounce, qr/form\.append\('clips', JSON\.stringify\(clips\)\)/, 'the already-recorded run videos are posted');
like($bounce, qr/async function studioVideoBounceMux\(ch, videoSrc, wav, sourceStart, span, videoTemp\)/,
	'one mux helper serves the engine recording and the printed montage');


# --- audio takes share the range, and the bounce shows progress --------------
like($range, qr/var audioTakes = studioChannelTakes\(ch\)\.filter\(function \(take\) \{[\s\S]{0,180}!take\.note_clip[\s\S]{0,40}!studioVideoBounceIsVideo\(take\)/,
	'the audio takes in the range are collected');
like($range, qr/var audioRaw = audioTakes\.some\(function \(take\) \{ return !take\.printed; \}\)/,
	'a raw audio take needs the Out chain');
like($range, qr/var anyRaw = pieces\.some[\s\S]{0,140}\|\| audioRaw;/,
	'raw audio joins the chain decision');
like($range, qr/studioBounceSchedule\(off, audioTakes\[a\]\.printed \? off\.destination : chain\.input, audioTakes\[a\], audioBuffer, from, to\)/,
	'audio takes mix into the same WAV');
like($bounce, qr/function studioVideoBounceProgress\(percent, text, remaining\)/,
	'the bounce has one progress helper');
like($bounce, qr/function studioVideoBounceProgressDone\(text\)/,
	'and a completed phase');
like($bounce, qr/studioVideoBounceBusyRender\(true\)/,
	'the Bounce video button goes busy');
like($range, qr/(?:Recording raw run|Joining printed run)[\s\S]{0,120}runs\.length/,
	'a mixed range names the run it is on');


# --- cancel and the time-left estimate --------------------------------------
like($bounce, qr/var studioVideoBounceCancel = false;/, 'a bounce carries a cancel flag');
like($bounce, qr/function studioVideoBounceCancelRequest\(\)/, 'one helper asks to cancel');
like($bounce, qr/function studioVideoBounceCheckCancel\(\)/, 'the flow checks the flag');
like($bounce, qr/error\.cancelled = true;/, 'a cancelled bounce is marked as such');
like($bounce, qr/while \(Date\.now\(\) < until && !studioVideoBounceCancel\)/,
	'the real-time record wait stops on cancel');
like($bounce, qr/Bounce cancelled\./, 'the status names a cancelled bounce');
like($bounce, qr/function studioVideoBounceEtaText\(seconds\)/, 'the ETA formats seconds');
like($bounce, qr/function studioVideoBounceStatusText\(\)/, 'the status composes the ETA');
like($bounce, qr/studioBounceText\('about'\)[\s\S]{0,90}studioBounceText\('left'\)/,
	'and reads about N left');
like($bounce, qr/studioVideoBounceRemaining/, 'the remaining time is tracked');
like($bounce, qr/async function studioVideoBounceRecordVideo\(src, sourceStart, span, ch, etaAfter\)/,
	'the recorder knows the raw time still to come');
like($range, qr/var rawAfter = 0;/, 'a mixed run totals the raw time after it');
like($range, qr/studioVideoBounceRecordVideo\(runSrc, 0, run\.span, ch, rawAfter\)/,
	'and passes it to its recording');
like($bounce, qr/async function studioVideoBounceAfterMux\(result\)/, 'a post-mux cancel removes the final take');
like($bounce, qr/#studio_video_bounce_cancel, #studio_selection_bounce_cancel/, 'both cancel doors share the busy state');
like($bounce, qr/if \(studioVideoBounceCancel\) \{ break; \}/, 'a cancelled selection does not start the next track');

done_testing();
