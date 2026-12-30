# tests-for: public/js/manager/studio/11_drums.js public/js/manager/studio/09_pedals.js public/js/manager/studio/10_master.js public/js/manager/synth/01_engine.js
# covers:    When a native engine exists, nothing in Studio sounds in the browser.
#            The drum kit and the Synth are chosen on the engine whatever a song
#            or a saved setting says, the Browser option is locked, and every
#            browser fallback is gated on the engine being unavailable - a
#            refusal is surfaced on the panel instead. The live drum kit opens
#            through the same master rack, sends and output cords as the
#            transport, so a stopped-transport pad is heard through the channel
#            strips. A stomp is a live bypass parameter in a take, a listen and
#            the transport, never a plan rebuild; the master rack rides a
#            value-only update too.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

my $drums  = read_file("$root/public/js/manager/studio/11_drums.js");
my $rack   = read_file("$root/public/js/manager/studio/09_pedals.js");
my $master = read_file("$root/public/js/manager/studio/10_master.js");
my $synth  = read_file("$root/public/js/manager/synth/01_engine.js");

ok( length $drums,  'the drum machine script is found' );
ok( length $rack,   'the pedal rack script is found' );
ok( length $master, 'the master rack script is found' );
ok( length $synth,  'the synth engine script is found' );

# --- the engine, when it exists, is the kit --------------------------------
like( $drums, qr/function studioDrumsEngineAvailable\(\) \{\s*\n\s*return \(typeof studioAudioBackend === 'function' && studioAudioBackend\(\) === 'engine'\)/,
	'the kit asks the backend whether an engine exists' );
like( $drums, qr/\(typeof studioEngineAvailable === 'undefined' \|\| studioEngineAvailable !== false\)/,
	'and treats only a refusing socket as unavailable' );
like( $drums, qr/function studioDrumsEngineChosen\(\) \{\s*\n\s*return studioDrumsEngineAvailable\(\);/,
	'the kit is chosen on the engine whenever it is available' );
unlike( $drums, qr/function studioDrumsEngineChosen\(\) \{\s*\n\s*return !!studioDrums && studioDrums\.sound !== 'browser';/,
	'the saved sound no longer decides the kit' );

# The choice cannot move to the browser: a render forces Engine, disables the
# option, and the change handler snaps back.
like( $drums, qr/if \(studioDrumsEngineAvailable\(\)\) \{ studioDrums\.sound = 'engine'; \}/,
	'a render forces the kit to the engine' );
like( $drums, qr/studioDom\('#studio_drums_sound option\[value="browser"\]'\)\.prop\('disabled', studioDrumsEngineAvailable\(\)\)/,
	'the Browser option is locked when the engine exists' );

# Every browser path is gated on there being no engine.
like( $drums, qr/function studioDrumsPlay\(voice, when, velocity\) \{[\s\S]{0,400}?if \(studioDrumsEngineAvailable\(\) && !\(typeof studioPlayerDrumsWanted === 'function' && studioPlayerDrumsWanted\(\)\)\) \{ return; \}/,
	'a browser pad is impossible while an engine exists unless the player bridge carries it' );
like( $drums, qr/function studioDrumsLiveRefused[\s\S]{0,200}?if \(studioDrumsEngineAvailable\(\)\) \{ studioDrumsLiveError\(message\); return; \}/,
	'a refused live hit is surfaced, not re-voiced in the browser' );
like( $drums, qr/function studioDrumsAuditionFallback\(voice, percent, message\) \{\s*\n\s*if \(studioDrumsEngineAvailable\(\)\) \{/,
	'the audition fallback only reaches the browser without an engine' );

# --- the live kit rides the master rack and the output cords ----------------
my ($live_open) = $drums =~ /(function studioDrumsLiveOpen\(done\) \{.*?\n\})/s;
ok( $live_open, 'the live open is found' );
like( $live_open, qr/var fields = \{ action: 'open', drums_json: JSON\.stringify\(plan\) \};/,
	'the open still carries the kit and its routing' );
like( $live_open, qr/var master = studioEngineMasterList\(\);/,
	'it asks for the master rack' );
like( $live_open, qr/fields\.master_json = JSON\.stringify\(master\);/,
	'and sends the rack as master_json' );
like( $live_open, qr/var values = studioEngineMasterValues\(\);/,
	'it reads the master knob values' );
like( $live_open, qr/fields\.master_values_json = JSON\.stringify\(values\);/,
	'and sends them as master_values_json' );
like( $live_open, qr/fields\.sends_json = JSON\.stringify\(studioEngineSends\(\)\);/,
	'it sends the same output cords the transport uses' );
like( $live_open, qr/data: fields,/,
	'the post carries the whole set' );

# --- the Synth is the engine's too -----------------------------------------
like( $synth, qr/function synthEngineAvailable\(\) \{\s*\n\s*return \(typeof studioAudioBackend === 'function' && studioAudioBackend\(\) === 'engine'\)/,
	'the synth asks the backend whether an engine exists' );
like( $synth, qr/function synthSoundStored\(\) \{\s*\n\s*if \(synthEngineAvailable\(\)\) \{ return 'engine'; \}/,
	'a saved browser choice is ignored while the engine exists' );
like( $synth, qr/if \(synthEngineAvailable\(\)\) \{ next = 'engine'; \}/,
	'the sound setter forces the engine' );
like( $synth, qr/\$\('\.synth_sound option\[value="browser"\]'\)\.prop\('disabled', synthEngineAvailable\(\)\)/,
	'the synth Browser option is locked when the engine exists' );

# --- a stomp is a live parameter, never a re-plan ---------------------------
like( $rack, qr/if \(session !== ''\) \{ studioEngineInsertBypass\(ch, name, !!on\); \}/,
	'an In or Out insert posts the live bypass in any session' );
my ($bypass) = $rack =~ /(function studioSetInsertBypass\(ch, name, on, chain\) \{.*?\n\})/s;
ok( $bypass, 'the footswitch is found' );
unlike( $bypass, qr/studioTakesChanged\(\)/,
	'a stomp never rebuilds the plan merely to re-enable an insert' );
unlike( $bypass, qr/studioEnginePlanTouched/,
	'and never asks whether the plan needs rebuilding' );
like( $bypass, qr/studioEngineInsertBypass\(ch, name, !!on\);/,
	'the live bypass is the only engine path a stomp takes' );

like( $master, qr/studioEngineMasterValues\(\)/,
	'the master values list is the transport source' );
like( $master, qr/control: 'bypass'/,
	'a master footswitch travels in that list' );
like( $master, qr/master_values_json: JSON\.stringify\(values\)/,
	'a value-only update carries it' );
my ($master_toggle) = $master =~ /(function studioMasterToggle\(name, on\) \{.*?\n\})/s;
ok( $master_toggle, 'the master footswitch is found' );
like( $master_toggle, qr/studioEngineMasterValuesChanged\(\);/,
	'a master stomp during transport posts the value list' );
unlike( $master_toggle, qr/studioTakesChanged\(\)/,
	'a master stomp never re-plans the song' );
unlike( $master_toggle, qr/studioEnginePlanTouched/,
	'and never enters the plan path' );

done_testing();
