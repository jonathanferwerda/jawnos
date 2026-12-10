# tests-for: public/js/manager/stage_mixer.js templates/apps/stage.html.ep lib/JawnOS/Manager/Core1_tables_hooks.pm
# covers:    The Stage Mixer pill: stageMixerInit mounts on #stage_mixer, reads
#            the Sound apps and audio-plan routes, renders channel strips drawn
#            as the Studio console's channel (the same knob artwork, vertical
#            console fader, printed scale and LED meter), and writes each change
#            through /manager/sound/app or /manager/sound/param. Also pins the
#            two new core-bundle entries after stage.js, the page's scoped
#            strip styles, and that the script parses.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root js_source);

my $root = repo_root();

# ------------------------------------------------------------------- the script
ok(-e "$root/public/js/manager/stage_mixer.js", 'the Mixer script exists');
my $js = js_source('public/js/manager/stage_mixer.js');
ok(length $js, 'the Mixer script has content');

like($js, qr/function stageMixerInit\s*\(/, 'it defines stageMixerInit');
like($js, qr/'#stage_mixer'/, 'it mounts on the stage_mixer container');
like($js, qr/stageMixerReady/, 'its init is idempotent');
like($js, qr/if \(!container\.length\) \{ return; \}/,
	'it returns quietly when its container is absent');

# It may use the page's helpers, but falls back to the global ones.
like($js, qr/stageT/, 'it borrows the Stage label helper');
like($js, qr/jawnosT/, 'with a global fallback');
like($js, qr/stageScope/, 'and the Stage scope helper');
like($js, qr/\$\('#stage'\)/, 'with the #stage fallback');

# ------------------------------------------------------------------- the reads
like($js, qr{url:\s*'/manager/sound/apps'}, 'it reads GET /manager/sound/apps');
like($js, qr{url:\s*'/manager/sound/plan'}, 'it reads GET /manager/sound/plan');
like($js, qr/engine_available/, 'it notices whether the audio engine is available');
like($js, qr/engine is off/i, 'and says so honestly when it is off');

# ------------------------------------------------------------------ the writes
like($js, qr{'/manager/sound/app'}, 'it posts a fader/mute through /manager/sound/app');
like($js, qr{'/manager/sound/param'}, 'it posts a patch fader through /manager/sound/param');
like($js, qr/stageMixerWriteApp\('channel'/, 'a channel posts kind channel');
like($js, qr/stageMixerWriteApp\('app'/, 'an app posts kind app');
like($js, qr/stageMixerWriteApp\(kind/, 'a stream posts its kind');
like($js, qr/target:\s*'patch_source'/, 'a patch source is addressed as patch_source');
like($js, qr/route:\s*index/, 'a patch route is addressed by its index');
like($js, qr/name:\s*'gain'/, 'it posts a gain fader');
like($js, qr/name:\s*'pan'/, 'it posts a pan fader');
like($js, qr/name:\s*'mute'/, 'it posts a patch-source mute');

# ------------------------------------------------------------------- the rack
like($js, qr/'stage_mixer_rack'/, 'it builds the rack');
like($js, qr/overflowX:\s*'auto'/, 'the rack scrolls horizontally');
like($js, qr/stage_mixer_fader/, 'each strip has a fader');
like($js, qr/stage_mixer_mute/, 'and a mute where the data has one');
like($js, qr/stage_mixer_pan/, 'and a pan where the plan has one');
like($js, qr/stage_mixer_meter/, 'the strip has a meter-ish bar');
like($js, qr/Live level from the audio engine/, 'a patch strip meter is labelled with the engine\'s live level');
like($js, qr/function stageMixerApplyLevels\s*\(/, 'a levels applier lights the patch strips from the engine peaks');
like($js, qr/levels\.sources/, 'from the status levels\' sources');
like($js, qr/levels\.routes/, 'and its routes');
like($js, qr/setInterval/, 'on a clock while the pill is open');
like($js, qr/stage_mixer_scene/, 'the toolbar carries the scene picker that connects scenes to the mixer');
like($js, qr/stage_mixer_run/, 'and its Run scene button');
like($js, qr{url:\s*'/manager/stage/run'}, 'which runs the scene through the Stage run route');
like($js, qr/stageMixerSceneOptions/, 'and the picker refills when the scene list lands');
like($js, qr/stage_mixer_capture/, 'the toolbar carries Capture mixer beside Run scene');
like($js, qr/function stageMixerCaptureSteps\s*\(/, 'the standing mix is spelled as mixer steps');
like($js, qr/target:\s*'patch_source'/, 'capturing each patch source gain');
like($js, qr/target:\s*'patch_route'/, 'and each patch route');
like($js, qr/source_effects/, 'with a source mute read back from the engine when it reports one');
like($js, qr/route\.mute/, 'while a muted route is skipped whole');
like($js, qr/target:\s*'channel'/, 'and every house channel');
like($js, qr/target:\s*'app'/, 'with each non-passive app level');
like($js, qr/function stageMixerCapture\s*\(/, 'a capture writes the picked scene');
like($js, qr{url:\s*'/manager/stage/scene'}, 'through the scene save route');
like($js, qr/step\.type === 'mixer'/, 'replacing only the scene\'s earlier mixer steps');
like($js, qr/'stage_mixer_number'/, 'the strip carries its number');

# ------------------------------------------------------ the Studio channel
# The strip is the Studio console's channel.
like($js, qr/'stage_mixer_strip channel'/, 'each strip is a Studio-style channel');
like($js, qr/'studio_strip_body'/, 'it draws the Studio strip body');
like($js, qr/'studio_strip_knobs'/, 'with a knob column');
like($js, qr/stage_mixer_knob_img/, 'the knobs use the Studio artwork');
like($js, qr{/images/studio/knob_}, 'from the Studio knob images');
like($js, qr/'channel_volume studio_strip_volume stage_mixer_fader'/,
	'the fader is the Studio console fader');
like($js, qr/'studio_strip_scale'/, 'with the printed scale');
like($js, qr/'studio_strip_meter stage_mixer_meter'/, 'and the LED meter');
like($js, qr/studio_strip_led/, 'built from LEDs');
like($js, qr/'studio_strip_mute stage_mixer_mute'/, 'the mute is the Studio M');
like($js, qr/'stage_mixer_pan'/, 'a route still gets its pan knob');

my $template = read_file("$root/templates/apps/stage.html.ep");
like($template, qr/#stage \{ flex: 1 1 auto; min-width: 0;/,
	'the page is a fitted flex item, so the rack scrolls instead of painting past the window');
like($template, qr/#stage \.stage_mixer_strip\.channel/,
	'the page styles the Strip channel');
like($template, qr/::-webkit-slider-thumb/, 'the fader thumb is drawn');
like($template, qr/#stage \.stage_mixer_knob/, 'and the knob column is scoped to Stage');

# ------------------------------------------------------------------ the bundle
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core, qr{/js/manager/stage_mixer\.js}, 'the manager bundle loads the Mixer script');
like($core, qr{/js/manager/stage_remote\.js}, 'and the Remote script');
like($core,
	qr{/js/manager/stage\.js\s+/js/manager/stage_mixer\.js\s+/js/manager/stage_remote\.js},
	'both entries sit immediately after stage.js');

# ------------------------------------------------------------------- the parse
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 1 unless defined $node && length $node && -x $node;
	my $output = `"$node" --check "$root/public/js/manager/stage_mixer.js" 2>&1`;
	is($?, 0, 'node --check accepts the Mixer script') or diag($output);
}

done_testing();
