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

# --- a song queues its album, starting at that track ----------------------
$r = play('The Test Band Track Eight', @all);
is_deeply($r->{'files'}, \@album_two,
	'a distinctive title inside the artist queues its whole album');
is($r->{'file'}, $album_two[2], 'and names the song as the file to start');
is($r->{'start'}, $album_two[2], 'the start row is the named song');
is($r->{'kind'}, 'track', 'the answer says it is a track');
is($r->{'same_order'}, 1, 'with the order preserved');

$r = play('track four', @all);
is_deeply($r->{'files'}, \@album_one,
	'a bare, unique song title queues the album it belongs to');
is($r->{'start'}, $album_one[3], 'and starts at that song');
is($r->{'kind'}, 'track', 'also a track on a list');

$r = play('play track four', @all);
is_deeply($r->{'files'}, \@album_one, 'the spoken verb is stripped before the name is matched');
is($r->{'start'}, $album_one[3], 'and the song still starts');

# --- a lone word-search hit in a folder widens to the folder --------------
my @mixed = (
	"$root/Mixed Folder/01 Alpha Song.mp3",
	"$root/Mixed Folder/02 Beta.mp3",
);
$r = play('alpha', @mixed);
is_deeply($r->{'files'}, \@mixed,
	'a word-search hit inside a folder queues the folder, not one file');
is($r->{'start'}, $mixed[0], 'and starts at the matched file');
is($r->{'kind'}, 'track', 'so it plays as a track on a list');

# --- "add <song> to the playlist" keeps the queue playing ------------------
{
	no warnings 'redefine';
	local *Manager::music_queue_recall = sub { return { files => [ @album_two ] } };
	local *subs::cache_get = sub { return { file => $album_two[0] } };
	$r = play('add track four to the playlist', @all);
	is_deeply($r->{'files'},
		[ $album_two[0], $album_one[3], $album_two[1], $album_two[2] ],
		'the added song sits after the playing row, so the rest of the list follows');
	is($r->{'start'}, $album_one[3], 'and starts at the added song');
	is($r->{'kind'}, 'track', 'the player opens on that row');
	is($r->{'add'}, 1, 'the answer says it was added');
	is($r->{'same_order'}, 1, 'keeping the queue order');
}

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
