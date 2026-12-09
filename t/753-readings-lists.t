# tests-for: templates/apps/gallery_home.html.ep templates/apps/gallery_album.html.ep templates/apps/music/files.html.ep templates/apps/clock/sessions.html.ep
# covers:    The list and remaining media windows name the element that displays
#            their value with data-reading, so a learned Guide read can find an
#            album's photo count, a video preview's duration, the music queue's
#            track count or a marker room's life and playbook by a stable name
#            rather than a translated label or the number it happens to show.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

my %template = map {
	$_ => scalar read_file("$root/templates/apps/$_")
} (
	'gallery_home.html.ep',
	'gallery_album.html.ep',
	'music/files.html.ep',
	'clock/sessions.html.ep',
);

# --- the album cards -------------------------------------------------------
like( $template{'gallery_home.html.ep'},
	qr/data-reading="gallery\.home\.album\.<%= \$app %>\.photo_count"/,
	'an album card keys its photo count by the album app' );
like( $template{'gallery_home.html.ep'},
	qr/data-reading="gallery\.home\.video\.<%= \$app %>\.duration"/,
	'and keys its video preview duration by the same app' );

# --- the scrolling album grid ---------------------------------------------
like( $template{'gallery_album.html.ep'},
	qr/data-reading="gallery\.album\.photo\.<%= \$f->\{'uuid'\} %>\.count"/,
	'a photo cell keys its count by the file uuid' );
like( $template{'gallery_album.html.ep'},
	qr/data-reading="gallery\.album\.video\.<%= \$f->\{'uuid'\} %>\.duration"/,
	'a video cell keys its duration by the file uuid' );

# --- the music queue ------------------------------------------------------
like( $template{'music/files.html.ep'},
	qr/data-reading="music\.files\.track_count"/,
	'the queue window marks its total track count' );

# --- the marker room ------------------------------------------------------
like( $template{'clock/sessions.html.ep'},
	qr/data-reading="clock\.sessions\.life"/,
	'the marker room marks its current life readout' );
like( $template{'clock/sessions.html.ep'},
	qr/data-reading="clock\.sessions\.playbook"/,
	'and its playbook readout' );

# --- every literal name follows the scheme --------------------------------
my @named;
for my $file ( sort keys %template ) {
	while ( $template{$file} =~ /data-reading="([^"]*)"/g ) {
		my $name = $1;
		next if $name =~ /<%/;    # a name composed from the template's own key
		push @named, [ $file, $name ];
	}
}
ok( scalar @named >= 3, 'the lists carry a handful of static reading names' );
for my $pair ( @named ) {
	my ( $file, $name ) = @$pair;
	like( $name, qr/\A[a-z0-9][a-z0-9_.-]*\z/,
		"$file names a reading '$name' in the lowercase scheme" );
}

done_testing();
