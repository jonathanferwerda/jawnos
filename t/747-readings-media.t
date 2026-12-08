# tests-for: templates/apps/clock/body.html.ep templates/apps/music/music.html.ep templates/apps/video/markup.html.ep templates/apps/weather.html.ep templates/apps/weather/now.html.ep templates/apps/weather/radar.html.ep templates/apps/health.html.ep templates/apps/display.html.ep templates/apps/power.html.ep templates/apps/clothesline/schedules.html.ep templates/apps/camera.html.ep templates/apps/scan.html.ep templates/apps/sound.html.ep
# covers:    The media and device windows name the elements that display a live
#            value with data-reading, so a learned Guide read can find a timer,
#            a transport clock, a weather reading, a health derivation, a
#            battery readout or a status line by a stable name rather than by a
#            translated label or the number it happens to show.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

my %template = map {
	$_ => scalar read_file("$root/templates/apps/$_")
} (
	'clock/body.html.ep',
	'music/music.html.ep',
	'video/markup.html.ep',
	'weather.html.ep',
	'weather/now.html.ep',
	'weather/radar.html.ep',
	'health.html.ep',
	'display.html.ep',
	'power.html.ep',
	'clothesline/schedules.html.ep',
	'camera.html.ep',
	'scan.html.ep',
	'sound.html.ep',
);

# --- the clock's live readouts --------------------------------------------
like( $template{'clock/body.html.ep'}, qr/data-reading="clock\.stopwatch\.elapsed"/,
	'the stopwatch dial is the stopwatch elapsed reading' );
like( $template{'clock/body.html.ep'}, qr/data-reading="clock\.timer\.remaining"/,
	'a countdown cell is the timer remaining reading' );
like( $template{'clock/body.html.ep'}, qr/data-reading="clock\.next_alarm"/,
	'an alarm next-occurrence line is the next-alarm reading' );

# --- music and video transport --------------------------------------------
like( $template{'music/music.html.ep'}, qr/data-reading="music\.transport\.elapsed"/,
	'the player bar elapsed clock is a reading' );
like( $template{'music/music.html.ep'}, qr/data-reading="music\.transport\.total"/,
	'the player bar total clock is a reading' );
like( $template{'video/markup.html.ep'}, qr/data-reading="music\.now_playing\.title"/,
	'the music player title is the now-playing title reading' );
like( $template{'video/markup.html.ep'}, qr/data-reading="video\.transport\.elapsed"/,
	'the video time display is the transport elapsed reading' );

# --- weather readings ------------------------------------------------------
like( $template{'weather/now.html.ep'}, qr/data-reading="weather\.now\.temperature"/,
	'the large temperature is a weather reading' );
like( $template{'weather/now.html.ep'}, qr/data-reading="weather\.now\.condition"/,
	'the condition line is a weather reading' );

# --- health derivation, power and display ---------------------------------
like( $template{'health.html.ep'}, qr/data-reading="health\.mood"/,
	'the mood summary is a health reading' );
like( $template{'health.html.ep'}, qr/data-reading="health\.<%= \$logic_kind %>\./,
	'each derived health fact carries its kind as a reading name' );
like( $template{'power.html.ep'}, qr/data-reading="power\.battery\.percent"/,
	'the battery percentage is a reading' );
like( $template{'power.html.ep'}, qr/data-reading="power\.battery\.eta"/,
	'the battery time-remaining line is a reading' );
like( $template{'display.html.ep'}, qr/data-reading="display\.zoom"/,
	'the zoom readout is a display reading' );

# --- devices and schedules -------------------------------------------------
like( $template{'camera.html.ep'}, qr/data-reading="camera\.status"/,
	'the camera status line is a reading' );
like( $template{'scan.html.ep'}, qr/data-reading="scan\.unclaimed_count"/,
	'the unclaimed scan count is a reading' );
like( $template{'clothesline/schedules.html.ep'}, qr/data-reading="clothesline\.schedule\.<%= \$card->\{'index'\} %>\./,
	'a schedule reading is keyed by its own index, not its label' );

# --- every literal name follows the scheme --------------------------------
my @named;
for my $file ( sort keys %template ) {
	while ( $template{$file} =~ /data-reading="([^"]*)"/g ) {
		my $name = $1;
		next if $name =~ /<%/;    # a name composed from the template's own key
		push @named, [ $file, $name ];
	}
}
ok( scalar @named >= 12, 'the media and device windows carry a dozen or more static reading names' );
for my $pair ( @named ) {
	my ( $file, $name ) = @$pair;
	like( $name, qr/\A[a-z0-9][a-z0-9_.-]*\z/,
		"$file names a reading '$name' in the lowercase scheme" );
}

done_testing();
