# tests-for: public/js/manager/stage.js public/js/manager/stage/01_results.js public/js/manager/stage/02_scene_editor.js public/js/manager/stage/03_device_editor.js public/js/manager/stage/04_wiring.js public/js/manager/stage_mixer.js public/js/manager/stage_remote.js public/js/manager/studio.js public/js/manager/studio/04_knobs.js public/js/manager/studio/06_controls.js public/js/manager/studio/20_media.js
# covers:    Stage and Studio keep their view state in a slot keyed by the
#            `.wind` id and query the DOM through that window. Stage's stored
#            scenes/devices and the sound plan stay shared; Studio's one audio
#            engine, mixer/song and server transport stay shared while each
#            window keeps its selected channel/take, transport display, Media
#            sheet and scroll.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $stage = read_file("$root/public/js/manager/stage.js");
my $stage_results = read_file("$root/public/js/manager/stage/01_results.js");
my $stage_editor = read_file("$root/public/js/manager/stage/02_scene_editor.js");
my $stage_device = read_file("$root/public/js/manager/stage/03_device_editor.js");
my $stage_wiring = read_file("$root/public/js/manager/stage/04_wiring.js");
my $stage_mixer = read_file("$root/public/js/manager/stage_mixer.js");
my $stage_remote = read_file("$root/public/js/manager/stage_remote.js");
my $studio = read_file("$root/public/js/manager/studio.js");
my $studio_init = read_file("$root/public/js/manager/studio/04_knobs.js");
my $studio_controls = read_file("$root/public/js/manager/studio/06_controls.js");
my $studio_media = read_file("$root/public/js/manager/studio/20_media.js");

# --- Stage -------------------------------------------------------------------
like($stage, qr/var stageWindows = \{\};/, 'Stage keeps one state slot per window');
like($stage, qr/function stageWindowSlot\(id\)/, 'the slot is created per window id');
like($stage, qr/var id = w\.length \? String\(w\.attr\('id'\) \|\| ''\) : '';|return id \? stageWindowSlot\(id\) : null;/,
	'the slot is keyed by the .wind id');
like($stage, qr/function stagePick\(win, selector\)/, 'every lookup can go through the window');
like($stage, qr/\.replace\(\/#\(\[A-Za-z0-9_\\-\]\+\)\/g, '\[id="\$1"\]'\)/,
	'inner ids are queried inside that window');
like($stage, qr/pill: 'scenes',/, 'the active pill is per window');
like($stage, qr/function stagePillRead\b/, 'the last pill is read for the window');
like($stage, qr/function stagePillWrite\b/, 'and written when the pill changes');
like($stage, qr/st\.pill = stagePillRead\(id\);/, 'a new window starts on the remembered pill');
like($stage, qr/localStorage\.setItem\(stagePillKey\(id\), pill\);/, 'through browser storage');
like($stage, qr/scroll: 0,/, 'the scroll place is per window');
like($stage, qr/editor: null,/, 'the open editor is per window');
like($stage, qr/mixer: \{ scene: '', notes: '', sourceMute: \{\}, shownLevel: \{\}, scroll: 0, timer: null \}/,
	'the mixer scene, source mutes, meters and rack scroll are per window');
like($stage, qr/remote: \{ target: '', deviceId: null, notes: '', search: '', hpEcho: null, learn: null, probe: null, verify: null \}/,
	'the Remote emitter, device, search, learning bench, code search and verify are per window');
like($stage, qr/the stored scenes\n\/\/ and devices are the server's records/,
	'the shared Stage records are named in a comment');
like($stage, qr/stageWindowBind\(win\)/, 'an entry point binds its window');
like($stage, qr/st\.pill = name;/, 'a pill press writes the window slot');
like($stage, qr/st\.scroll = this\.scrollTop;/, 'a scroll writes the window slot');
like($stage_results, qr/st\.lastRun = response \|\| null;/, 'a run result is remembered per window');

like($stage_wiring, qr/stageWindowBind\(this\);/, 'a press resolves its window before acting');
like($stage_editor, qr/st\.editor = scene/, 'the scene editor records its window');
like($stage_device, qr/st\.editor = device/, 'the device editor records its window');

like($stage_mixer, qr/function stageMixerState\(win\)/, 'the Mixer reads its window slot');
like($stage_mixer, qr/function stageMixerContainer\(win\)/, 'the Mixer container is found in the window');
like($stage_mixer, qr/st\.shownLevel\[key\] = shown;/, 'meter levels are per window');
like($stage_mixer, qr/state\.sourceMute\[key\] = !!muted;/, 'source mutes are per window');
like($stage_mixer, qr/state\.scene = String\(picker\.val\(\) \|\| ''\);/, 'the scene picker is per window');
like($stage_mixer, qr/state\.scroll = this\.scrollLeft;/, 'the rack scroll is per window');
like($stage_mixer, qr/one interval per window/, 'the levels clock is per window');

like($stage_remote, qr/function stageRemoteView\(win\)/, 'the Remote reads its window slot');
like($stage_remote, qr/function stageRemoteContainer\(win\)/, 'the Remote container is found in the window');
like($stage_remote, qr/stageRemoteView\(\)\.target = String/, 'the emitter choice is per window');
like($stage_remote, qr/stageRemoteView\(\)\.deviceId = String/, 'the chosen device is per window');
like($stage_remote, qr/stageRemoteView\(\)\.search = query \|\| '';/, 'the library search is per window');
like($stage_remote, qr/stageRemoteView\(\)\.learn = null;/, 'the learning bench is per window');
like($stage_remote, qr/server\n\/\/ resources shared by every Stage window/, 'the shared IR catalogue is named');

# --- Studio ------------------------------------------------------------------
like($studio, qr/var studioWindows = \{\};/, 'Studio keeps one view slot per window');
like($studio, qr/function studioWindowSlot\(id\)/, 'the view slot is created per window id');
like($studio, qr/function studioView\(el\)/, 'the view is resolved from the window');
like($studio, qr/function studioPick\(win, selector\)/, 'a lookup can be scoped to the window');
like($studio, qr/function studioWindowActivate\(win\)/, 'pressing a window publishes its view');
like($studio, qr/studioSelectedChannel = st\.selectedChannel;/, 'the shared mixer follows the front window');
like($studio, qr/selectedTake: null,/, 'the selected take is per window');
like($studio, qr/display: 'time',/, 'the transport display is per window');
like($studio, qr/mediaOpen: false,/, 'the Media sheet is per window');
like($studio, qr/scroll: 0/, 'the scroll place is per window');
like($studio, qr/Every Studio window is its OWN session/,
	'each window owns its own session');
like($studio, qr/The server record is still one song per save/,
	'the shared server record is named');
like($studio, qr/function studioDom\(selector\)/, 'the current window has a scoped lookup');
like($studio, qr/mixer: null,/, 'each window slot owns a song');
like($studio, qr/audio: null,/, 'and its own channel graphs');
like($studio, qr/function studioWindowAdopt\(id\)/, 'adopting a window points the engine at it');
like($studio, qr/function studioWindowRetire\(id\)/, 'retiring a window stops only its transport');

like($studio_init, qr/var id = windowMaker\(response\.html, null, win\.length \? win : null\);/, 'the init hooks the window the maker returned (refreshing it in place when named)');
like($studio_init, qr/studioBind\(id \? \$\('#' \+ id\)/, 'and binds that window');
like($studio_init, qr/studioWindowRetireActive\(w\)/, 'init retires the engine but keeps the old song');
like($studio_init, qr/view\.mixer = mixer;/, 'and records this window\'s own song');
like($studio_init, qr/studioPick\(w, '#studio_track_container'\)/, 'the track container is the window\'s own');
like($studio_init, qr/view\.mediaOpen/, 'a restored window reopens its Media sheet');
like($studio_controls, qr/view\.display = \(view\.display == 'beats'\) \? 'time' : 'beats';/, 'the display toggle writes the window view');
like($studio_controls, qr/var active_closed = !!studioActiveWindow && !live\[studioActiveWindow\];/, 'teardown names the window that left');
like($studio_controls, qr/if \(live\[id\]\) \{ return; \}/, 'teardown leaves every live window\'s song alone');
like($studio_media, qr/studioPick\(w, '#studio_media_list'\)/, 'the Media list is the window\'s own');
like($studio_media, qr/view\.mediaOpen = true;/, 'opening the sheet writes the window view');
like($studio_media, qr/view\.selectedChannel = ch;/, 'a media row selects in its window');

done_testing();
