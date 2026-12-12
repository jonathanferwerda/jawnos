# tests-for: public/js/music.js perl/Music/04_music_websockets.pl perl/Music.pl perl/help/topics_apps.pl
# covers:    The engine-audio client integration: the route's stream reply now
#            names the muxed AAC audio and the full video+audio MIME; the client
#            builds the SourceBuffer from that MIME and keeps the video-only
#            type for a silent stream; the overlay becomes the media element for
#            AVI/general MKV/MPG (unmuted, #video parked) while HEVC and an
#            engine H.264 keep #video's sound; the transport (play/pause, seek,
#            time display, rate, and the reconnect hello) reads and drives the
#            overlay when it is primary; the library lists the engine-only
#            suffixes only where music_video_engine_ready() says the audio path
#            hides those rows under the Browser selector, and leaves the
#            browser <track> out for them; and the engine level fader retries while
#            the transport is still starting, so a refused param cannot leave the
#            film mute. Static checks; the gate itself is exercised in t/535 and the
#            sink in the Rust tests.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root  = "$FindBin::Bin/..";
my $js    = read_file("$root/public/js/music.js");
my $route = read_file("$root/perl/Music/04_music_websockets.pl");
my $music = read_file("$root/perl/Music.pl");
my $help  = read_file("$root/perl/help/topics_apps.pl");

# --- the route's stream reply ----------------------------------------------
like($route, qr/my \$has_audio = \$st->\{'audio_muxed'\} && \(\(\$probe->\{'audio_codec'\} \/\/ ''\) ne ''\)/,
	'the route reads whether the plan muxed an audio stream into the reply');
like($route, qr/my \$audio_codec = \$has_audio \? 'mp4a\.40\.2' : '';/,
	'fMP4 carries the source audio as AAC, or nothing when silent');
like($route, qr/audio_codec => \$audio_codec,/, 'the stream reply names the audio codec');
like($route, qr/mime\s+=> \$mime,/, 'and the full MIME');
like($route, qr/\. \(\$audio_codec \? ', ' \. \$audio_codec : ''\) \./,
	'the MIME lists the audio codec beside the video codec');

# --- the client MIME --------------------------------------------------------
like($js, qr/function musicVideoMseMime\(codec, audio, container\)/,
	'the MIME helper takes the audio and container');
like($js, qr/if \(audio\) \{ list \+= ', ' \+ audio; \}/, 'the codecs share one list');
like($js, qr/function musicVideoMseContainer\(format\)/,
	'a helper maps fmp4/webm to their container MIME');
like($js, qr/return \(format == 'webm'\) \? 'video\/webm' : 'video\/mp4';/,
	'WebM is video/webm and everything else video/mp4');
like($js, qr/function musicVideoMseOpenSource\(codec, audio, container, mime\)/,
	'OpenSource takes the full stream shape');
like($js, qr/m\.mime = mime \|\| musicVideoMseMime\(m\.codec, m\.audio, m\.container\)/,
	'it prefers the route MIME and otherwise builds one');
like($js, qr/m\.sb = ms\.addSourceBuffer\(m\.mime\)/,
	'the SourceBuffer is opened with the full video+audio type');
like($js, qr/m\.audio = d\.audio_codec \|\| '';/, 'the stream reply stores the audio codec');
like($js, qr/musicVideoMseOpenSource\(d\.codec \|\| MUSIC_MSE_CODEC, m\.audio, m\.container, m\.mime\)/,
	'the stream reply opens the source with the audio it names');

# --- the primary overlay ----------------------------------------------------
like($js, qr/function musicVideoMsePrimaryApply\(\)/, 'there is a primary-apply step');
like($js, qr/if \(primary && m\.audio\).*?o\.muted = false/s,
	'the engine-audio overlay is unmuted');
like($js, qr/if \(primary\) \{ try \{ v\.muted = true; \} catch \(e\) \{\} try \{ v\.pause\(\); \}/,
	'and #video is parked muted and paused');
like($js, qr/function musicVideoPrimary\(\)/, 'a primary predicate exists');
like($js, qr/function musicVideoClockEl\(\)/, 'a clock-element helper exists');
like($js, qr/if \(musicVideoPrimary\(\) && \(typeof musicWindowIsActive != 'function' \|\| musicWindowIsActive\(musicWindowCurrent\)\)\) \{ return music_video_mse\.overlay; \}/,
	'the clock is the overlay when primary');

# --- the probe decision -----------------------------------------------------
like($js, qr/var has_audio = !!d\.audio_codec;/, 'the probe reads the source audio');
like($js, qr/function musicVideoMseCodecOf/, 'a helper reads a codec out of a probe MIME');
ok(index($js, 'var full_mime = (d.container_mime && vcodec)') >= 0,
	'the probe builds the combined video+audio MIME');
ok(index($js, 'var full_play = !webkit_gtk') >= 0,
	'the browser is asked whether it plays the file whole');
ok(index($js, "v.canPlayType(full_mime) !== ''") >= 0,
	'full_play is canPlayType on the combined MIME');
ok(index($js, 'var browser_av = !webkit_gtk && !full_play && demuxable && audio_ok;') >= 0,
	'only a demuxable container with playable audio takes the muted picture');
ok(index($js, 'var demuxable = /^(?:mp4|webm|mov)$/i.test') >= 0,
	'the demuxable set is mp4, webm and mov only');
like($js, qr/if \(full_play && !fx_on\) \{ musicVideoMseStop\(\); return; \}/,
	'Compatibility keeps the browser for a whole-playable file unless a pedal is on');
like($js, qr/var primary = !\(full_play \|\| browser_av\);/, 'the picture path follows the container, not the pedal');
like($js, qr/m\.primary = primary;/,
	'an engine-audio file makes the overlay primary in both modes');
like($js, qr/m\.primary = primary;\s*\n\s*musicVideoMseRequestStart\(\);/, 'Engine defers its start through the same request');
like($js, qr/if \(mode == 'engine'\) \{[\s\S]*?m\.primary = primary;[\s\S]*?musicVideoMseRequestStart\(\);/, 'Engine keeps the browser sound where it can play the file');

# --- the engine-only primary load (no source on the parked element) --------
ok(index($js, 'var engine_primary_load = !!(') >= 0,
	'mediaMaker computes the engine-primary load');
ok(index($js, '&& musicEngineOnlyFile(file)') >= 0,
	'from an engine-only file');
ok(index($js, "tree.sound.removeAttribute('src')") >= 0,
	'the parked #video source is cleared instead of loading the AVI/MPG');
ok(index($js, 'if (active && music_video_mse && music_video_mse.active && music_video_mse.primary) { return; }') >= 0,
	'the parked element onerror does not tear down the primary overlay');
ok(index($js, "if (tree.sound.src == '' && !engine_primary)") >= 0,
	'a blank source in primary does not reload the track');
ok(index($js, 'if (m.primary && music_video_want_play) {') >= 0,
	'the primary anchor starts from the play intent');
ok(index($js, "var blank = !!(v && v.getAttribute && !v.getAttribute('src')") >= 0,
	'the hello knows a blank parked element');
like($js, qr/var requested = \(tree && tree\.sound && tree\.sound\.start_at != null\)/,
	'the hello reads the requested start');
like($js, qr/if \(at <= 0\.5 && requested != null && requested > 0\.5\) \{ at = requested; \}/,
	'and uses it until the element can answer for itself');
like($js, qr/function musicVideoPedalActive\(\)/, 'a helper answers whether any pedal is on');
like($js, qr/var fx_on = \(typeof musicVideoPedalActive == 'function'\) && musicVideoPedalActive\(\);/,
	'the probe reads it');

# --- the transport ----------------------------------------------------------
like($js, qr/var el = \(typeof musicVideoClockEl == 'function'\) \? \(musicVideoClockEl\(\) \|\| tree\.sound\) : tree\.sound;/,
	'play drives the clock element');
like($js, qr/var el = musicVideoClockEl\(\) \|\| tree\.sound;.*?#progress_bar'.*?el\.currentTime = seek_to/s,
	'the seek bar reads and drives the clock element');
like($js, qr/musicVideoClockEl\(\) \|\| \(tree && tree\.sound\).*?el\.duration/s,
	'the wheel seek uses the clock element');
like($js, qr/var clock = musicWindowIsActive\(win_id\) \? \(musicVideoClockEl\(\) \|\| tree\.sound\) : tree\.sound;.*?clock\.currentTime/s,
	'the time display reads the clock element');
ok(index($js, 'var reconnect_at = (m.seek_target != null)') >= 0,
	'the reconnect hello carries the recorded seek target, fixing the 2B audio-start limit');
ok(index($js, 'time: reconnect_at') >= 0, 'the hello sends that start');
like($js, qr/var v = musicVideoClockEl\(\) \|\| m\.original;/, 'the engine seek reads the clock element');
like($js, qr/var clock = m\.primary \? m\.overlay : m\.original;/, 'the anchor places the media element');

# --- the library gate -------------------------------------------------------
like($music, qr/^sub music_video_engine_ready \{/m, 'Music.pl has the readiness predicate');
like($music, qr/-x \$binary/, 'the predicate checks the staged engine binary');
like($music, qr/for my \$bin \( qw\/ffmpeg ffprobe\/ \)/, 'and both ffmpeg and ffprobe');
like($music, qr/if \(\$music_engine_ready\) \{ \$playable_suffix\{\$_\} = 1 for qw\/avi mpg mpeg mkv\/; \}/,
	'the engine-only suffixes are listed only when ready');
like($js, qr/function musicEngineOnlyFile\(name\)/, 'the client knows the engine-only suffixes');
ok(index($js, 'return /\.(?:avi|mpg|mpeg|ts|m2ts|mts|flv|asf|wmv|ogv|m2v|vob)$/i.test') >= 0,
	'AVI, MPEG and the other undemuxable containers are engine-only');
my ($engine_only_body) = $js =~ /function musicEngineOnlyFile\(name\)\s*\{(.*?)\n\}/s;
unlike($engine_only_body // '', qr/\bmkv\b/, 'Matroska is not engine-only; the probe decides it');
like($js, qr/function musicEngineRowsApply\(\)/, 'and can hide their rows');
like($js, qr/var hide = \(music_video\.local_engine \|\| 'compat'\) == 'browser';/,
	'the rows are hidden while the selector is Browser');
like($js, qr/musicEngineRowsApply\(\);/, 'the rows are re-applied after a render');

# An engine-only container has no browser <track>; its sidecar is fetched for
# the overlay instead.
like($js, qr/musicSubtitleTrackStart\(url, tree\.songs\[0\]\);/, 'every film starts its subtitle path, including engine-only containers');
like($js, qr/if \(musicSubtitleEngineOnly\(\)\) \{ musicSubtitleLoadText\(url\); return; \}/,
	'an engine-only film fetches the sidecar for the overlay instead of a <track>');

# --- the help ---------------------------------------------------------------
like($help, qr/is played by the video engine when this machine can serve its audio path/,
	'the help says the engine now carries the sound');
like($help, qr/Browser never starts the engine and keeps picture and sound in the browser, and hides AVI and MPEG files/,
	'the help says Browser hides AVI and MPEG files');
like($help, qr/Matroska stays listed because the browser may play it/,
	'the help keeps Matroska on the browser');
like($help, qr/fetches the sidecar and draws its cues over the engine picture/,
	'the help says the engine picture draws the sidecar');

# --- the browser stream carries the equalizer and normalization ------------
# The local primary overlay must stay one native element (no Web Audio capture,
# which delayed the sound behind the picture); the effects ride the muxed
# stream as an ffmpeg filter instead.
like($route, qr/sub music_video_stream_audio_filter\b/, 'the route builds an ffmpeg audio filter');
like($route, qr/equalizer=f=%d:t=q:w=1:g=%\.2f/, 'from the ten equalizer bands');
like($route, qr/acompressor=threshold=-18dB/, 'and normalization as a compressor');
like($route, qr/\$sink->\{'audio_filter'\} = \$af/, 'the stream sink spec carries the filter chain');
like($route, qr/music_video_stream_audio_filter\(\$st->\{'audio_eq'\}, \$st->\{'audio_normalize'\}, \$st->\{'audio_norm_gain'\}\)/,
	'the route passes the client\'s whole-track normalization gain');
like($route, qr/volume=%\.4f/, 'the muxed stream applies that gain');
like($route, qr/acompressor=threshold=-1dB:ratio=20:attack=3:release=100/,
	'and the same -1 dB peak limiter the browser graph uses');
like($js, qr/function musicVideoNormGain\(\)/, 'the client computes the normalization gain');
like($js, qr/norm_gain: musicVideoNormGain\(\)/, 'the start and hello carry it');
like($js, qr/function musicVideoNormReady\(\)/, 'a cold start can wait for the whole-track measurement');
like($js, qr/function musicVideoClientAudioFx\(\)/, 'the client says when its graph owns the effects');
like($route, qr/\$plan->\{'mux_audio'\} && !\$st->\{'client_audio_fx'\}/,
	'and the muxed stream stays raw when the client graph already applies them');

# --- the level fader survives the transport's asynchronous start -----------
# The engine's start worker installs the session after the command answers, so
# a param sent immediately is refused while the transport is still `starting`.
# Dropping that refusal left channel 1 on its silent default and the film played
# mute until the volume moved. The route has to retry, bounded.
like($route, qr/my \$reply = eval \{\s*&JawnOS::Audio::Engine::audio_engine_param/,
	'the level apply reads the engine\'s answer instead of dropping it');
like($route, qr/return if ref \$reply eq 'HASH' && \$reply->\{'ok'\};/,
	'and a refused fader is a reason to retry');
like($route, qr/audio_level_timer/,
	'it retries after the transport finishes starting');
like($route, qr/return if \$attempt >= 50;/,
	'and the retry is bounded');

like($js, qr/g\.compressor\.threshold\.setTargetAtTime\(threshold, now, 1\.2\)/,
	'the leveller ramps in with its makeup, so engagement is not a sudden drop');
like($js, qr/g\.leveler\.gain\.setTargetAtTime\(makeup, now, 1\.2\)/,
	'on the same time constant as the squash it compensates');

done_testing();
