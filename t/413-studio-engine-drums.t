# tests-for: engine/src/playback.rs engine/src/socket.rs engine/crates/jawn-audio-dsp/src/mixer.rs engine/crates/jawn-drums/ lib/JawnOS/Audio/Engine.pm lib/JawnOS/Controller/manager_misc9.pm public/js/manager/studio/01_transport.js public/js/manager/studio/11_drums.js
# covers:    the Studio drum machine plays on the engine's clock instead of the
#            browser's (docs/studio-audio-roadmap.md P5). The transport's plan
#            carries a sixteenth-note chart: eight voice rows of velocities, the
#            kit, the length and whether it repeats. The engine renders the kit
#            natively, schedules each step inside the block with `trigger_at`,
#            and places the chart on the song's absolute sixteenth grid - step 0
#            on song frame 0 - so a start, seek, loop wrap or tempo change joins
#            the same beat the metronome clicks are on instead of restarting
#            off-grid. It sums the drum bus before the master rack. The page
#            sends the chart on `start` and on every `update`, suppresses its
#            own scheduler while the engine owns the clock, and falls back to
#            the browser scheduler when the engine goes away. A retune at the
#            playhead is not a seek, so a knob turn does not restart the chart.
#            With the song stopped the page opens a live kit on the engine
#            (`drums open`, a silent one-step chart) so a pad and the drums
#            Monitor sound on the UM2, never on the browser's default sink;
#            `close`, an idle release, or any role that needs the output gives
#            the device back, and a machine with no engine keeps the browser
#            graph untouched.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

my $playback   = read_file("$root/engine/src/playback.rs");
my $socket     = read_file("$root/engine/src/socket.rs");
my $mixer      = read_file("$root/engine/crates/jawn-audio-dsp/src/mixer.rs");
my $engine_pm  = read_file("$root/lib/JawnOS/Audio/Engine.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
my $transport  = read_file("$root/public/js/manager/studio/01_transport.js");
my $drums      = read_file("$root/public/js/manager/studio/11_drums.js");

ok( length $playback,   'the transport source is found' );
ok( length $socket,     'the engine socket is found' );
ok( length $transport,  'the browser transport is found' );
ok( length $drums,      'the drum machine script is found' );

# --- the engine plays a chart on the transport grid --------------------------
like( $playback, qr/pub struct DrumChart/, 'the transport plan has a drum chart' );
like( $playback, qr/pub const MAX_STEPS: usize = 128/, 'the chart length is bounded' );
like( $playback, qr/fn render_drums\(/, 'one block renders and schedules the chart' );
like( $playback, qr/fn align_to\(&mut self, position: u64, q: f64\)/, 'the chart aligns to the song grid' );
like( $playback, qr/fn drum_step_frames\(/, 'a chart step is a sixteenth at the tempo' );
like( $playback, qr/The transport loop jumps the song position; the chart/,
	'a loop wrap re-reads the grid instead of restarting at step 0' );
like( $playback, qr/render\.align_to\(song, q\)/, 'the loop wrap aligns the chart' );
like( $playback, qr/let metric_step =\s*\n\s*\(\(render\.next_phase \/ q\)/,
	'a step comes from its own boundary on the grid' );
like( $playback, qr/trigger_at\(voice\.index\(\), velocity, frame \+ offset\)/,
	'a step lands at its own frame plus the player\'s offset inside the block' );
like( $playback, qr/pub fn with_performance/, 'a chart can be played through a player' );
like( $playback, qr/fn a_seek_joins_the_drum_chart_on_the_song_grid/,
	'a seek is tested as joining the grid' );
like( $playback, qr/fn a_bpm_change_keeps_the_drum_cursor_and_moves_the_next_step/,
	'a tempo change keeps the cursor' );
like( $playback, qr/fn a_retune_at_the_playhead_is_not_a_seek/,
	'and a knob turn at the playhead does not restart anything' );
like( $mixer, qr/pub fn mix_with_live_and_extra/, 'the drum bus joins the mix before the master' );
like( $mixer, qr/fn the_extra_bus_is_summed_before_the_master_chain/,
	'and the master applies to it' );

# --- the socket accepts, reports and refuses the wire shape ------------------
like( $socket, qr/fn parse_drums\(/, 'the socket parses a drum chart' );
like( $socket, qr/drums \\"length\\" is required/, 'a chart without a length is refused' );
like( $socket, qr/drums\.steps\.\{name\}\[\{index\}\] must be a whole number from 0 to 100/,
	'a velocity outside 0..100 is refused by name' );
like( $socket, qr/drums \\"player\\" must be a player name/, 'a chart may name its player' );
like( $socket, qr/drums \\"style\\" must be one of timid, soft, moderate, cool, hard, aggressive/,
	'and how hard they play' );
like( $socket, qr/\\"drums\\":\{\},\\"drum_kit\\":\\"\{\}\\"/, 'status reports the chart and the loaded kit' );
like( $socket, qr/\\"drums\\":0,\\"drum_kit\\":\\"off\\"/, 'the resting transport reports no chart' );
like( $socket, qr/update needs \\"clips\\", \\"master\\", \\"master_values\\", \\"drums\\", \\"sends\\" or \\"synth_clips\\"/,
	'a chart alone is a valid update' );

# --- the manager forwards and validates it ----------------------------------
like( $engine_pm, qr/our \@audio_engine_transport_fields = qw\([^)]*\bdrums\b/s,
	'the engine transport helper forwards drums' );
like( $controller, qr/sub studio_transport_drums/, 'the route validates the chart' );
like( $controller, qr/transport drums needs "length"/, 'a chart must name its length' );
like( $controller, qr/transport drums "player" must be a player name/,
	'and refuses an unknown player at the route' );
like( $controller, qr/transport drums "style" must be timid, soft, moderate, cool, hard or aggressive/,
	'and an unknown style' );
like( $controller, qr/row \\"\$name\\" holds a value that is not a velocity 0\.\.100/,
	'a velocity is a whole number from 0 to 100' );
like( $controller, qr/update needs "clips", "sends", "master", "master_values", "drums" or "synth_clips"/,
	'and the route accepts a chart-only update' );

# --- the page sends the chart and stops its own scheduler -------------------
like( $transport, qr/function studioEngineDrumPlan\(\)/, 'the page builds the engine chart' );
like( $transport, qr/kit: studioDrums\.kit,\s*\n\s*length: length,\s*\n\s*loop:/,
	'with the kit, length and loop the engine reads' );
like( $transport, qr/if \(studioDrums\.player\) \{/, 'a named player rides the plan' );
like( $transport, qr/plan\.player = studioDrums\.player;/, 'with its wire name' );
like( $transport, qr/plan\.style = studioDrumsStyleName\(studioDrums\.style\)/,
	'and the style it is playing' );
is( scalar( () = $transport =~ /fields\.drums_json = JSON\.stringify\(drums\)/g ), 2,
	'the chart rides both the start and the plan update' );
like( $drums, qr/function studioDrumsPosition\(\)/, 'the page reads the transport position' );
like( $drums, qr/function studioDrumsBoundary\(pos, stepDur\)/, 'and its absolute sixteenth grid' );
like( $transport, qr/studioDrumsTransport\(true\)/, 'a fallback hands the chart back to the browser' );

like( $drums, qr/function studioDrumsSaver\(\)/, 'a chart edit has one save path' );
like( $drums, qr/function studioDrumsSaver\(\) \{\s*\n\s*studioSaver\(\);/,
	'and it saves before it reaches the engine' );
unlike( $drums, qr/function studioDrumsSaver\(\) \{\s*\n\s*studioDrumsSaver\(\);/,
	'a save path that calls itself would recurse forever' );
like( $drums, qr/studioEngineClipsChanged\(\)/, 'and that path updates the engine while it plays' );
like( $drums, qr/if \(mixer\['time'\]\['engine_transport'\] && studioDrumsEngineChosen\(\)\) \{[\s\S]{0,80}studioDrumsHighlightEngineStep/,
	'the browser scheduler does not play a second copy when the engine is chosen' );
like( $drums, qr/function studioDrumsHighlightEngineStep/, 'the highlight follows the engine chart' );
like( $drums, qr/studioDrumsHighlightStep\(studioDrums\.step\)/,
	'and lands on the same step the engine is playing' );
like( $drums, qr/var step = Math\.floor\(pos \/ studioDrums\.stepDur\) % steps;/,
	'a recorded hit uses the same song grid' );
like( $drums, qr/function studioDrumsSongPosition\(\)/,
	'the drums read the audible song position' );
like( $drums, qr/var engine = studioEngineClockNow\(\);/,
	'through the projected engine clock when it owns the transport' );
like( $drums, qr/var pos = studioDrumsSongPosition\(\);/,
	'and a recorded hit and the highlight use it' );

# --- the live kit: the engine's output with no transport --------------------
# A pad (and the drums Monitor) with the song stopped opens a transport-shaped
# render on the engine with a silent one-step chart, so the kit sounds on the
# UM2 and never on the browser's default sink. A hit is the same edge the song
# uses. Any role that needs the output takes the device back, and an idle
# release bounds it so the card is never held open with no sound.
like( $socket, qr/fn drums_open\(&mut self, object: &Object\) -> String/, 'the socket opens a live kit' );
like( $socket, qr/fn drums_close\(&mut self\) -> String/, 'and closes it' );
like( $socket, qr/chart\.steps = vec!\[\[0u8; Voice::COUNT\]\];/,
	'the live chart is silent, so a stopped page never plays a pattern' );
like( $socket, qr/chart\.looped = false;/, 'and never repeats' );
like( $socket, qr/live_kit: Option<TransportSession>/, 'the live kit is its own session, not the song transport' );
like( $socket, qr/fn live_status\(&self\) -> String/, 'its status says open or closed' );
like( $socket, qr/self\.close_live_kit\(\);\s*\n\s*\n\s*\/\/ Already ours/,
	'a transport start takes the device back from the live kit' );
like( $socket, qr/fn live_output_free\(&self\) -> Result<\(\), String>/, 'the live kit refuses a busy output' );
like( $socket, qr/const LIVE_KIT_IDLE_SECONDS: u64 = 60;/, 'the engine releases a live kit a vanished page left open' );
like( $playback, qr/pub fn with_live_idle\(mut self, frames: u64\) -> Self/, 'the render counts its own quiet frames' );
like( $engine_pm, qr/sub audio_engine_drums_open/, 'the manager forwards an open' );
like( $engine_pm, qr/sub audio_engine_drums_close/, 'and a close' );
like( $controller, qr/\$action eq 'open'/, 'the route accepts open' );
like( $controller, qr/\$action eq 'close'/, 'and close' );
like( $drums, qr/function studioDrumsLiveWanted\(\)/, 'the page picks the engine for an idle kit' );
like( $drums, qr/function studioDrumsLivePlan\(\)/, 'and builds its silent one-step plan' );
like( $drums, qr/var fields = \{ action: 'open', drums_json: JSON\.stringify\(plan\) \};/,
	'the open carries the kit and its routing' );
like( $drums, qr/function studioDrumsLivePost\(voice, percent, retried\)/, 'a pad is the same hit edge' );
like( $drums, qr/studioDrumsLiveIdleMs = \d+;/, 'an idle release bounds the device' );
like( $drums, qr/else if \(studioDrumsEngineChosen\(\) && studioDrumsLiveWanted\(\)\) \{[\s\S]{0,40}studioDrumsLiveHit/,
	'a pad with no transport goes to the live kit' );
like( $drums, qr/if \(studioDrumsEngineAvailable\(\)\) \{ studioDrumsLiveError\(message\); return; \}/,
	'a refused engine is surfaced, not re-voiced in the browser' );
like( $transport, qr/function studioEngineAppRouting\(app, audition\)/,
	'the live route is not gated on the Monitor button' );
like( $drums, qr/studioDrumsLiveMonitored\(\)/, 'a monitored kit keeps the engine output open' );

 done_testing();
