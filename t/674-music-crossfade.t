# tests-for: templates/apps/music/audio.html.ep templates/apps/music/music.html.ep perl/language/*.pl
# covers:    The Music Audio drawer's Crossfade control: a slider from 0 to 12
#            seconds with the number beside it, the value carried on the window
#            for a restore, and the core label present in every language.

use strict;
use warnings;
use Test::More;
use FindBin;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

my $audio = read_file("$root/templates/apps/music/audio.html.ep");
like($audio, qr/id="music_crossfade"/, 'the drawer carries the crossfade slider');
like($audio, qr/min="0" max="12" step="0\.5"/, 'the slider runs from 0 to 12 seconds');
like($audio, qr/id="music_crossfade_value"/, 'the number sits beside the slider');
like($audio, qr/&subs::lang\('music\.crossfade'\)/, 'the label is a translated core label');
like($audio, qr/\$crate->\{'settings'\}->\{'crossfade'\}/, 'the saved value comes back to the slider');

my $music = read_file("$root/templates/apps/music/music.html.ep");
like($music, qr/crossfade="<%= \$crossfade %>"/, 'the window carries the saved crossfade');

my @lang = sort glob("$root/perl/language/*.pl");
is(scalar @lang, 16, 'sixteen interface languages');
for my $file (@lang) {
	my $text = read_file($file);
	(my $code = $file) =~ s{.*/}{};
	$code =~ s{\.pl$}{};
	like($text, qr/'music\.crossfade'\s*=>\s*'[^']+'/, "$code has the crossfade label");
}

done_testing();
