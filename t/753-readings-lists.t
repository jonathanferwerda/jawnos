# tests-for: templates/apps/gallery_home.html.ep templates/apps/gallery_album.html.ep templates/apps/music/files.html.ep templates/apps/clock/sessions.html.ep
# covers:    The list windows name a text element that displays their value with
#            data-reading, so a learned Guide read returns words rather than an
#            empty media node: an album's photo count, the music queue window, or
#            a marker room's life and playbook. A count or duration that lives
#            only in an element attribute is not marked, because a plain read of
#            that element is always empty.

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

# --- the album card: the <th> carries the text, not the <video> -----------
like( $template{'gallery_home.html.ep'},
	qr/data-reading="gallery\.home\.album\.<%= \$app %>\.photo_count"/,
	'an album card keys its photo count by the album app' );
unlike( $template{'gallery_home.html.ep'}, qr/data-reading="[^"]*\.duration"/,
	'the album card leaves its <video> duration unmarked (a read there is empty)' );

# --- the thumbnail grid has no text value, so it carries no reading --------
unlike( $template{'gallery_album.html.ep'}, qr/data-reading=/,
	'the thumbnail grid marks nothing (its values are attributes, and a read is empty)' );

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

# --- no reading sits on a media or void element ---------------------------
for my $file ( sort keys %template ) {
	unlike( $template{$file}, qr/<(?:video|img)\b[^>]*\bdata-reading=/,
		"$file puts no data-reading on a media or void element" );
}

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
