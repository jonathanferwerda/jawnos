# tests-for: perl/Music/04_music_websockets.pl lib/JawnOS/Audio/Engine.pm public/js/music.js templates/apps/music/audio.html.ep templates/apps/music/music.html.ep engine/crates/jawn-video/src/serve.rs engine/src/stream_clip.rs engine/src/playback.rs engine/crates/jawn-audio-core/src/monbus.rs engine/src/socket.rs engine/src/lib.rs perl/help/topics_apps.pl
# covers:    The Music video Local audio path: Browser keeps the element's
#            native A/V sync; Audio engine plays the track in jawnos-audio,
#            whose transport is the master clock, with the stream carrying
#            pictures only. The route extracts the source audio once as two
#            mono WAVs (left and right, panned hard), starts/seeks/stops the
#            audio transport with the player, and follows the volume through
#            the clips' channel fader (never the transport's click trim). The
#            engine path streams the media through engine-spawned ffmpeg (no
#            whole-file extraction), and falls back to extracted WAVs when the
#            engine refuses a stream. Static checks; the video engine's
#            mux_audio plan flag and the stream reader are Rust unit tests.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root   = "$FindBin::Bin/..";
my $route  = read_file("$root/perl/Music/04_music_websockets.pl");
my $audio  = read_file("$root/lib/JawnOS/Audio/Engine.pm");
my $js     = read_file("$root/public/js/music.js");
my $drawer = read_file("$root/templates/apps/music/audio.html.ep");
my $music  = read_file("$root/templates/apps/music/music.html.ep");
my $serve  = read_file("$root/engine/crates/jawn-video/src/serve.rs");
my $help   = read_file("$root/perl/help/topics_apps.pl");
my $stream = read_file("$root/engine/src/stream_clip.rs");
my $playback = read_file("$root/engine/src/playback.rs");
my $lib    = read_file("$root/engine/src/lib.rs");

# --- the audio engine client can wait for a long transport start -------------
like($audio, qr/my \(\$action, \$fields, \$timeout\) = \@_;/,
	'the transport call takes a timeout');
like($audio, qr/audio_engine_command\(\$request, \$timeout\)/,
	'and hands it to the command');

# --- the route extracts, starts, seeks and stops the audio transport ---------
like($route, qr/sub music_video_audio_master_extract/,
	'the source audio is extracted in a child and cached');
like($route, qr/channelsplit=channel_layout=stereo/,
	'left and right are split into two mono clips');
like($route, qr/sub music_video_audio_master_clips/,
	'the clips are built once');
like($route, qr/audio_engine_transport_start\(\$request, 180\)/,
	'the transport starts at the playhead, acked starting and polled to playing');
like($audio, qr/sub audio_engine_transport_start[\s\S]{0,1200}?state.*starting/,
	'the client polls a starting transport until it settles');
like($route, qr/audio_engine_transport\('seek'/,
	'a seek moves the sound with the picture');
like($route, qr/audio_engine_transport\('stop'/,
	'a pause or stop silences the transport');
like($route, qr/\$plan->\{'mux_audio'\} = \(\$st->\{'audio_engine'\} && \$st->\{'audio_started'\}\) \? 0 : 1;/,
	'the stream is video-only only once the engine sound has actually started');
like($route, qr/our \$music_video_audio_owner;/,
	'the audio transport has an owner token like the video engine');
like($route, qr/return if defined \$music_video_audio_owner\s*\n\s*&& \$music_video_audio_owner ne \$st->\{'token'\};/,
	'a stale route cannot stop the transport that replaced it');
like($route, qr/\$st->\{'audio_muxed'\} = \$plan->\{'mux_audio'\};/,
	'the announced stream follows the plan, not the requested path');
like($route, qr/\$st->\{'started'\} && \$st->\{'audio_muxed'\}/,
	'a late extraction keeps the muxed sound instead of playing twice');
like($route, qr/\$planned->\{'mux_audio'\}/,
	'an engine that cannot leave the audio out falls back to the muxed stream');
like($route, qr/if \(\$action eq 'level'\)/,
	'the player volume reaches the transport');
# The transport's `gain` is the metronome (click) trim, so Music starts silent
# and the level rides the clips' Studio channel 1 as a live `param`.
like($route, qr/gain\s+=> 0,/,
	'the transport starts with a silent click');
like($route, qr/pan => -1, inserts => \$inserts, channel => 1/,
	'the left clip always names Studio channel 1');
like($route, qr/pan =>\s+1, inserts => \$inserts, channel => 1/,
	'and so does the right clip, even with no rack');
like($route, qr/audio_engine_param\(0, 'gain', \$st->\{'audio_level'\}, 'transport'\)/,
	'the player level is channel 1\'s fader');
like($route, qr/\$audio_apply_level->\(\)/,
	'and an initial start applies it after start');
like($route, qr/\$st->\{'audio_engine'\} = 1 unless \$busy;/,
	'a Studio transport is never hijacked');

# --- the client asks for the path and follows the level ---------------------
like($js, qr/local_audio: 'browser'/, 'the setting has a Browser default');
like($js, qr/music_video\.local_audio = \(la == 'engine'\) \? 'engine' : 'browser';/,
	'the saved value is read back');
like($js, qr/function musicVideoMseLevel\(now\)/, 'the engine level has a helper');
like($js, qr/musicVideoMseControl\('level', \{ value: musicVideoAudioLevel\(\) \}\)/,
	'and sends the player level');
like($js, qr/var start = \{[^}]*level: musicVideoAudioLevel\(\)/,
	'the start carries the level too');
like($js, qr/function musicAudioEqState\(\)/, 'the equalizer travels as the engine master rack');
like($js, qr/function musicVideoMseAudioFx\(now\)/, 'a change is sent to the audio engine');
like($js, qr/audio_fx', \{/, 'as an audio_fx control');
like($route, qr/sub music_video_audio_master_values/, 'the route maps EQ and normalization to master values');
like($route, qr/qw\(b32 b64 b125/,
	'the ten bands use the engine master EQ');
like($route, qr/master_maximizer/, 'normalization is the maximizer');
like($route, qr/sub music_video_audio_master_extract/, 'extraction runs in a background child');
like($route, qr/\$audio_begin->\(\$time\)/, 'the picture starts while the sound is extracted');
like($js, qr/audio_engine: \(\(music_video\.local_audio \|\| 'browser'\) == 'engine'/,
	'the hello asks for the audio-engine path');
like($js, qr/m\.audio_master === audio_master/,
	'changing the path restarts the stream');
like($js, qr/\(music_video\.local_audio \|\| 'browser'\) == 'engine' && !remote/,
	'the engine path keeps the overlay out of the Web Audio graph');

# --- the drawer offers the choice -------------------------------------------
like($drawer, qr/id="music_video_local_audio"/, 'the Audio drawer has the selector');
like($drawer, qr/value="browser"[^\n]*Browser \(native sync\)/,
	'with the native-sync choice');
like($drawer, qr/value="engine"[^\n]*Audio engine \(effects, master clock\)/,
	'and the audio-engine choice');
like($music, qr/local_audio="<%=/, 'the Music window ships the choice to the client');

# --- the video engine accepts the plan flag ---------------------------------
like($serve, qr/let mux_audio = match plan\.get\("mux_audio"\)/,
	'the plan parses mux_audio');
like($serve, qr/if mux_audio \{\s*source_spec\.audio_path\(\)\s*\} else \{\s*None\s*\}/,
	'and omits the stream audio when it is false');

# --- the help topic names the new choice ------------------------------------
like($help, qr/Local audio path choice/, 'the Music help explains the audio path');

# --- the audio-effects rack in the Audio drawer ------------------------------
like($js, qr/function musicAudioFxValue\(/, 'the rack maps a slider to the engine unit');
like($js, qr/function musicAudioFxState\(/, 'the rack becomes insert controls');
like($js, qr/function musicAudioFxPaint\(/, 'the rack is drawn in the drawer');
like($js, qr/musicAudioFxIndices\[key\]/, 'dropdown controls travel as whole indexes');
like($js, qr/#music_audio_fx_rack/, 'the rack writes to its own container');
like($js, qr/function musicRackApply\(graphOnly\)/, 'the browser audio path applies the same rack');
like($js, qr/function musicRackActive\(\)/, 'an enabled pedal asks for the shared graph');
like($js, qr/studioEffectBuilder/, 'and reuses the Studio browser insert builders');
like($js, qr/musicVisual\.rackIn\.connect\(musicVisual\.rackOut\)/, 'an empty rack is a pass-through');
like($route, qr/sub music_video_audio_fx_inserts/, 'the route builds the insert list');
like($route, qr/sub music_video_audio_fx_controls/, 'and the natural-unit knobs');
like($route, qr/channel => 1/, 'the clips sit on a Studio channel the knobs can address');
like($route, qr/target => 'transport'/, 'a live knob goes to the running transport');
like($route, qr/transport\('update', \{\s*clips/, 'a rack change replaces the clips in place');
like($drawer, qr/id="music_audio_fx_add"/, 'the drawer offers the effect list');
like($drawer, qr/id="music_audio_fx_rack"/, 'and the rack');
like($music, qr/jawnos_music_audio_effects/, 'the Music window ships the shared effect contract');
like($help, qr/Audio effects rack below the equalizer/, 'the Music help explains the rack');

# --- the streaming path: ffmpeg decodes on demand, nothing is extracted -----
like($route, qr/sub music_video_audio_stream_clips/, 'the route builds streaming clips');
like($route, qr/stream => \{ file => \$path, start => \$at, channel => 'left' \}/,
	'the left stream names the media and its start second');
like($route, qr/stream => \{ file => \$path, start => \$at, channel => 'right' \}/,
	'and the right stream names its side');
like($route, qr/my \$audio_stream_start = sub/, 'the stream start is its own path');
like($route, qr/return if \$audio_stream_start->\(\$time\);\s*\n\s*my \$spec/,
	'the engine path tries streaming before any extraction');
like($route, qr/\$st->\{'audio_stream_off'\} = 1/,
	'a stream the engine refuses falls back to the extracted WAVs');
like($route, qr/if \(\$st->\{'audio_stream_used'\}\) \{\s*\$audio_stop->\(\);\s*\$audio_begin->\(\$time\);/,
	'a seek restarts the stream at the new second');
like($route, qr/\$audio_begin->\(\$st->\{'paused_at'\}/,
	'a resume restarts the stream at the pause');
like($route, qr/\$audio_seek->\(\$audio_position->\(\)\)/,
	'a rack change restarts the stream at the current second');

# --- the engine streams a clip from an ffmpeg decoder, not a whole WAV -----
like($stream, qr/Command::new\("ffmpeg"\)/, 'the engine spawns ffmpeg for a stream clip');
like($stream, qr/"-ss",/, 'the decoder starts at the requested second');
like($stream, qr/"s16le"/, 'and reads 16-bit PCM');
like($stream, qr/fn read_pcm/, 'a reader thread fills the bounded ring');
like($stream, qr/impl Drop for StreamSource/, 'and a drop kills the decoder');
like($playback, qr/pub fn from_stream/, 'a TransportClip can be a live stream');
like($playback, qr/pub fn fill_stream/, 'the render loop fills a stream clip per block');
like($playback, qr/if clip.is_stream\(\) \{\s*continue;/, 'and skips it in the placement pass');
like($lib, qr/pub mod stream_clip;/, 'the stream module is compiled');

# --- a resume never restarts a playing stream -------------------------------
like($route, qr/my \$audio_playing = sub/,
	'the route knows when the sound is already playing');
like($route, qr/if \(\$st->\{'audio_engine'\} && !\$audio_playing->\(\)\)/,
	'a resume does not restart an already-playing transport');
like($route, qr/return if \$st->\{'audio_extract_pid'\};/,
	'a pending extraction is not started twice');
like($route, qr/\$st->\{'audio_started'\} = 0;.*?audio_engine_transport\('stop'/s,
	'a refused start stops an older transport');
like($help, qr/It streams the track/,
	'the help says the sound streams instead of being extracted');

# --- an abandoned extraction cleans up and one key decodes once -------------
like($route, qr/sub music_video_audio_extract_signal/,
	'an extraction is signalled by its process group');
like($route, qr/kill \$sig, -\$pid/,
	'with a pid-only kill as the fallback');
like($route, qr/POSIX::setpgid\(0, 0\)/,
	'the extraction child leads its own group');
like($route, qr/'timeout', '--foreground', '300'/,
	'and timeout stays in that group instead of escaping it');
like($route, qr/\$SIG\{TERM\} = \$cleanup/,
	'and a TERM unlinks its temp WAVs');
like($route, qr/unlink \$tmp_l, \$tmp_r, \$marker/,
	'including the per-key marker');
like($route, qr/sub music_video_audio_extract_sweep/,
	'stale temp WAVs are swept before a new extraction');
like($route, qr/sub music_video_audio_extract_marker_stale/,
	'a dead extraction marker is reclaimed');
like($route, qr/kill\(0, -\$pid\)/,
	'and its liveness asks the whole extraction group');
like($route, qr/sysopen\(\$fh, \$marker/,
	'one extraction claims the key atomically');
like($route, qr/already being extracted/,
	'a second caller falls back instead of decoding twice');
like($route, qr/audio stream refused/,
	'and the stream fallback is logged with the engine sentence');

# --- the announced codec follows the encoder, and the relay is observable ---
like($route, qr/\? '42C0' : '6400'/,
	'the announced profile follows the engine encoder');
like($route, qr/music video: relay open port/, 'the relay logs when it opens');
like($route, qr/music video: relay first/, 'and its first fragment');
like($route, qr/music video: relay (?:clean end|lost)/, 'and how it ended');

done_testing();
