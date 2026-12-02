# tests-for: lib/JawnOS/Manager/Part28.pm
# covers:    A spoken "play" names an album or a track, not just a bag of words:
#            an album query plays only that album in order, a song query starts
#            its album at that song, and an artist-only query still plays the
#            artist. The library is a folder walk, so the fixtures are paths.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
no warnings 'once';

require JawnOS::Manager::Part28;

# A Music window's URL is only read for its port; the resolver itself never
# touches the request.
package FakeC;
sub req { return bless {}, 'FakeReq' }
package FakeReq;
sub url { return bless {}, 'FakeUrl' }
package FakeUrl;
sub base { return bless {}, 'FakeBase' }
package FakeBase;
sub port { return 3000 }
package main;

# Give help_music_file a fixture library in place of the live folder walk. The
# other stubs are the house helpers it calls while assembling the request.
sub play {
	my ($q, @files) = @_;
	my $c = bless {}, 'FakeC';
	no warnings 'redefine';
	local *Manager::music_search = sub { return { files => [@files] } };
	local *Manager::misc_setting_list = sub { return {} };
	local *Manager::music_machine_settings = sub { return { music_location => '/music' } };
	local *Manager::help_media_revealed = sub { return 0 };
	local *Manager::media_unlock_device = sub { return '' };
	local *subs::settings_grabber = sub { return {} };
	local *subs::setting_grabber = sub { return 30 };
	return Manager::help_music_file($c, $q, 0);
}

my $root = '/music';

# The Test Band's two albums, then a second artist, in walk order.
my @album_one = (
	"$root/The Test Band/First Album/01 Track One.mp3",
	"$root/The Test Band/First Album/02 Track Two.mp3",
	"$root/The Test Band/First Album/03 Track Three.mp3",
	"$root/The Test Band/First Album/04 Track Four.mp3",
	"$root/The Test Band/First Album/05 Track Five.mp3",
);
my @album_two = (
	"$root/The Test Band/Second Album/06 Track Six.mp3",
	"$root/The Test Band/Second Album/07 Track Seven.mp3",
	"$root/The Test Band/Second Album/08 Track Eight.mp3",
);
my @dark_album = (
	"$root/Demo&Band/Dark Album/01 Track Nine.mp3",
	"$root/Demo&Band/Dark Album/02 Track Ten.mp3",
);
my @all = (@album_one, @album_two, @dark_album);

# --- an artist only is still every track by that artist --------------------
my $r = play('The Test Band', @all);
is($r->{'found'}, 8, 'an artist-only query finds all eight tracks by the artist');
is_deeply([ sort @{ $r->{'files'} } ], [ sort(@album_one, @album_two) ],
	'and it does not lose an album or pull in another artist');

# --- an album plays only that album, in album order ------------------------
$r = play('The Test Band First Album', @all);
is_deeply($r->{'files'}, \@album_one,
	'an artist and album query returns only that album, in order');
is($r->{'same_order'}, 1, 'and keeps its order in the player');

$r = play('first album', @all);
is_deeply($r->{'files'}, \@album_one,
	'a bare album title is enough when it is unambiguous');

$r = play('demo and band dark album', @all);
is_deeply($r->{'files'}, \@dark_album,
	'"and" and "&" name the same folder');

$r = play('THE TEST BAND - FIRST ALBUM!', @all);
is_deeply($r->{'files'}, \@album_one,
	'case and punctuation do not hide the album');

# --- a song starts its album at that track ---------------------------------
$r = play('The Test Band Track Eight', @all);
is_deeply($r->{'files'}, [ $album_two[2] ],
	'a distinctive title inside the artist resolves to its track');
is($r->{'file'}, $album_two[2], 'and names the song as the file to start');
is($r->{'same_order'}, 1, 'with the order preserved');

$r = play('track four', @all);
is_deeply($r->{'files'}, [ $album_one[3], $album_one[4] ],
	'a bare, unique song title also starts at that song and continues');

# --- a lone file is not an album: the old single-file answer stays ---------
my @loose = ("$root/Loose/Only Song.mp3");
$r = play('Only Song', @loose);
is_deeply($r->{'files'}, \@loose, 'a track with no album behind it is played alone');

# --- two albums with one title are not guessed between ---------------------
my @hits_a = ("$root/Artist A/Greatest Hits/01 First.mp3");
my @hits_b = ("$root/Artist B/Greatest Hits/01 Second.mp3");
$r = play('Greatest Hits', @hits_a, @hits_b);
is_deeply([ sort @{ $r->{'files'} } ], [ sort(@hits_a, @hits_b) ],
	'two albums sharing a title keep the broader answer instead of a guess');

done_testing();
