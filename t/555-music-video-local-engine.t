# tests-for: templates/apps/music/audio.html.ep templates/apps/music/music.html.ep public/js/music.js perl/language.pl perl/help/topics_apps.pl
# covers:    The Music Audio drawer's Local Video Engine selector: the
#            music_video_local_engine select and its Browser / Compatibility /
#            Engine options, the `local_engine` setting (default compat) that
#            musicVideoLoad/Paint/Save carry, its four core labels in all
#            sixteen interface languages, and the wiring that restarts this
#            machine's picture on a change while preset and sharpen changes do
#            not. The gate itself runs in t/535; these are static checks.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $audio = read_file("$root/templates/apps/music/audio.html.ep");
my $music = read_file("$root/templates/apps/music/music.html.ep");
my $js    = read_file("$root/public/js/music.js");
my $help  = read_file("$root/perl/help/topics_apps.pl");

# ------------------------------------------------------------------ the select
like($audio, qr/id="music_video_local_engine"/, 'the Audio drawer has the local-engine select');
like($audio, qr/for="music_video_local_engine"/, 'its label is tied to the select');
like($audio, qr/&subs::lang\('music\.video_local_engine'\)/, 'the label is a core lang() key');
for my $option (qw(browser compat engine)) {
	like($audio, qr/<option value="\Q$option\E"/, "the select offers $option");
}
like($audio, qr/value="browser".*?music\.video_local_browser/s, 'Browser is labelled from the catalog');
like($audio, qr/value="compat".*?music\.video_local_compat/s, 'Compatibility is labelled from the catalog');
like($audio, qr/value="engine".*?music\.video_local_always/s, 'Engine is labelled from the catalog');

# The server draws the selected option from the stored setting, defaulting to
# Compatibility when the setting is absent or unknown.
like($audio, qr/my \$video_local_engine = \$video->\{'local_engine'\} \|\| 'compat';/,
	'audio.html.ep defaults the setting to compat');
like($audio, qr/\$video_local_engine =~ \/\^\(browser\|compat\|engine\)\$\//,
	'audio.html.ep accepts only the three modes');
like($audio, qr/\$video_local_engine eq 'compat' \? 'selected'/,
	'audio.html.ep marks Compatibility selected by default');

# The initial value rides the same hidden data element the rest of the video
# settings use, so musicVideoLoad reads it before the drawer opens.
like($music, qr/\$video_local_engine = \(\(\$video->\{'local_engine'\} \|\| 'compat'\)/,
	'music.html.ep defaults the hidden attribute to compat');
like($music, qr/local_engine="<%= \$video_local_engine %>"/,
	'music.html.ep writes local_engine onto music_video_data');

# ------------------------------------------------------------------ the state
like($js, qr/music_video = \{[^}]*local_engine: 'compat'/,
	'the music_video state defaults local_engine to compat');
like($js, qr/var le = v\.local_engine;/, 'musicVideoSet reads local_engine');
like($js, qr/music_video\.local_engine = \(le == 'browser' \|\| le == 'engine'\) \? le : 'compat';/,
	'musicVideoSet normalises anything else to compat');
like($js, qr/local_engine: el\.getAttribute\('local_engine'\)/,
	'musicVideoLoad reads the hidden attribute');
like($js, qr/musicPick\('#music_video_local_engine'\)\.val\(music_video\.local_engine \|\| 'compat'\)/,
	'musicVideoPaint sets the select');
like($js, qr/local_engine: music_video\.local_engine \|\| 'compat'/,
	'musicVideoSave writes local_engine into the video setting JSON');

# --------------------------------------------------------------- the 16 labels
my @codes = map { $_->{code} } @language::languages;
is(scalar(@codes), 16, 'there are sixteen interface languages');
my %want = (
	'music.video_local_engine' => 'Local Video Engine',
	'music.video_local_browser' => 'Browser',
	'music.video_local_compat' => 'Compatibility',
	'music.video_local_always' => 'Engine',
);
for my $key (sort keys %want) {
	is($language::catalog{'en'}{$key}, $want{$key}, "the English label for $key is '$want{$key}'");
}
my @missing;
for my $code (@codes) {
	for my $key (sort keys %want) {
		my $value = $language::catalog{$code}{$key};
		push @missing, "$code/$key" unless defined $value && length $value;
	}
}
is_deeply(\@missing, [], 'every one of the sixteen languages has all four labels');

# The Music-specific Engine key is not the Studio/audio-engine label.
isnt($language::catalog{'en'}{'music.video_local_always'},
	$language::catalog{'en'}{'studio.engine'} // '',
	'the Music Engine label is not the Studio engine label');

# ------------------------------------------------------ restart on a local change
like($js, qr/\$\(document\)\.on\('change', '#music_video_local_engine'/,
	'the local-engine select has a change handler');
like($js, qr/function musicVideoStart\(local_only\)/,
	'musicVideoStart can restart only the local picture');
like($js, qr/musicVideoStart\(true\)/,
	'a local-engine change calls musicVideoStart(true)');
like($js, qr/m\.mode === mode/, 'an unchanged run is reused only for the same mode');
like($js, qr/mode == 'browser'\).*?musicVideoMseStop/s,
	'Browser mode stops the overlay instead of opening a socket');
like($js, qr/mode == 'engine'\).*?musicVideoMseRequestStart/s,
	'Engine mode requests the engine start');
# Both modes now defer the start through the same request; no probe branch
# starts the engine one-shot (an AVI/MPG row starts without a pedal too).
like($js, qr/var primary = !\(full_play \|\| browser_av\);/, 'the picture path follows the container, not the pedal');
like($js, qr/m\.primary = primary;\s*\n\s*musicVideoMseRequestStart\(\);/, 'both modes start through the deferred request');
my ($probe_branch) = $js =~ /if \(d\.type == 'probe'\) \{(.*?)\n\t\}\n\tif \(d\.type == 'stream'\)/s;
ok(defined $probe_branch, 'the probe branch is visible');
unlike($probe_branch // '', qr/musicVideoMseStartRun\(\)/,
	'no probe branch starts the engine one-shot');

# Preset and sharpen changes must not tear the picture down: their handlers
# save and apply the enhancement, but never call musicVideoStart.
my ($preset) = $js =~ qr/\$\(document\)\.on\('click', '#music_video_presets \.music_video_preset'.*?\n\}\);/s;
ok(defined $preset, 'the preset handler is visible');
unlike($preset // '', qr/musicVideoStart/, 'a preset change does not restart the picture');
my ($sharpen) = $js =~ qr/\$\(document\)\.on\('input', '#music_video_sharpen'.*?\n\}\);/s;
ok(defined $sharpen, 'the sharpen handler is visible');
unlike($sharpen // '', qr/musicVideoStart/, 'a sharpen change does not restart the picture');

# ------------------------------------------------------------------ the help
like($help, qr/Local Video Engine choice, beside Remote picture/,
	'the Music Video help names the Local Video Engine choice');
like($help, qr/Browser never starts the engine and keeps picture and sound/,
	'the help describes Browser');
like($help, qr/Compatibility is the default/, 'the help says Compatibility is the default');
like($help, qr/Engine always draws the picture through the engine/,
	'the help describes Engine');


# The video settings block is one Perl block. A stray "%>" split it into
# template text: $video_preset and $video_local_engine were then undeclared
# under strict, so /music/audio returned an error string and the Audio drawer
# stayed an empty line rather than drawing. t/297 relaxes strict vars, so only
# an explicit check on the block holds this.
like($audio, qr/<% my \$video = [^%]*?my \$video_preset = /s,
	'audio.html.ep keeps the video settings in one Perl block');
like($audio, qr/<% my \$video = [^%]*?my \$video_local_engine = /s,
	'including the local-engine setting');

done_testing();
