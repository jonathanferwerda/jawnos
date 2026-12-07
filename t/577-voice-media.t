# tests-for: lib/JawnOS/Domain/MediaVoice.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_gallery.pm lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm public/js/manager/help.js perl/help/topics_apps.pl
# covers:    The model-free media resolver answers three shapes from the house's
#           own records: how many photos (or videos) it holds, the total or one
#           album; the next episode after a caller-supplied current track in the
#           remembered queue; and the newest marker session. Several phrasings
#           reach each shape. An ambiguous album, a queue with no current track,
#           no saved drawing, or no rows at all returns undef so the Guide keeps
#           the turn. The Guide window and its Associate read the same resolver
#           through GET /manager/help/media (mode=count/next/drawing), and the
#           browser branch asks it. The count mirrors the Gallery's visibility
#           rule (hidden albums skipped, private albums need a private place).

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::Collection;
use JawnOSTest;
use File::Slurp qw(read_file);
use Mojolicious;
use Mojo::Transaction::HTTP;
use Mojo::JSON qw(encode_json);

require 'JawnOS/Domain/MediaVoice.pm';
require 'JawnOS/Domain/Loader.pm';

{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) } }

sub photo_file {
	my @paths = @_;
	return encode_json([ map { { f => $_, uuid => 'f' . $_, type => 'image' } } @paths ]);
}

sub video_file {
	my @paths = @_;
	return encode_json([ map { { f => $_, uuid => 'f' . $_, type => 'video' } } @paths ]);
}

my @rows;
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	my $type = $args[0] // '';
	my @out = grep { ($_->{'type'} // '') eq $type } @rows;
	return bless { rows => \@out }, 'FakeQuery';
};
local *subs::format_name = sub {
	my $app = $_[0] // '';
	return join ' ', map { ucfirst } split /_+/, $app;
};
local *subs::app_hidden_now = sub { ($_[0] // '') eq 'hidden_album' ? 1 : 0 };
local *subs::app_private_now = sub { ($_[0] // '') eq 'private_album' ? 1 : 0 };
local *subs::private_reachable_now = sub { 0 };
local *subs::private_revealed = sub { 0 };
local *subs::appointment_private_now = sub { 0 };
local *subs::cache_get = sub { undef };

sub answer { return &subs::voice_media_answer($_[0], $_[1] || {}) }

# ------------------------------------------------------------ the count
@rows = (
	{ app => 'cottage',      type => 'image', file => photo_file('/pics/cottage/1.jpg', '/pics/cottage/2.jpg'), timestamp => '100', uuid => 'a' },
	{ app => 'lake_house',   type => 'image', file => photo_file('/pics/lake_house/1.png', '/pics/lake_house/2.png', '/pics/lake_house/3.png'), timestamp => '200', uuid => 'b' },
	{ app => 'hidden_album', type => 'image', file => photo_file('/pics/hidden/1.jpg'), timestamp => '300', uuid => 'c' },
	{ app => 'home_videos',  type => 'video', file => video_file('/vids/home/1.mp4'), timestamp => '400', uuid => 'd' },
);

{
	my $r = answer('how many photos do i have');
	ok($r && $r->{'handled'}, 'the photo count answers');
	is($r->{'mode'}, 'count', 'the answer names the count mode');
	is($r->{'count'}, 5, 'it counts the visible image files, skipping the hidden album');
	is($r->{'speech'}, 'You have 5 photos.', 'the speech states the total');

	$r = answer('how many pictures are there');
	ok($r && $r->{'count'} == 5, 'a second phrasing reaches the same total');

	$r = answer('how many photos from the cottage');
	ok($r && $r->{'handled'}, 'an album count answers');
	is($r->{'count'}, 2, 'it counts only that album');
	is($r->{'album'}, 'cottage', 'and names the album key');
	is($r->{'speech'}, 'You have 2 photos from Cottage.', 'the speech names the album');

	$r = answer('how many photos do i have from the cottage');
	ok($r && $r->{'count'} == 2, 'the same album survives the longer phrasing');

	$r = answer('how many videos do i have');
	ok($r && $r->{'count'} == 1, 'the video count reads the video rows');
	is($r->{'speech'}, 'You have 1 video.', 'and speaks the singular');

	$r = answer('how many photos and videos do i have');
	ok(!defined $r, 'two media kinds in one question is ambiguous and falls through');

	$r = answer('how many appointments do i have');
	ok(!defined $r, 'a question with no media noun is not a media count');
}

# An album word that names two apps is ambiguous, not the first guess.
{
	@rows = (
		{ app => 'lake_house', type => 'image', file => photo_file('/pics/lake_house/1.png'), timestamp => '100', uuid => 'a' },
		{ app => 'lake_party', type => 'image', file => photo_file('/pics/lake_party/1.png'), timestamp => '200', uuid => 'b' },
	);
	ok(!defined answer('how many photos from the lake'), 'an album word matching two apps falls through');
}

# No visible rows is not an answer of zero: the Guide keeps the turn.
{
	@rows = ();
	ok(!defined answer('how many photos do i have'), 'an empty house falls through');

	@rows = ( { app => 'hidden_album', type => 'image', file => photo_file('/pics/hidden/1.jpg'), timestamp => '100', uuid => 'a' } );
	ok(!defined answer('how many photos do i have'), 'a house of only hidden albums falls through');
}

# ------------------------------------------------------------ the next episode
{
	my $queue = [ '/tv/the test show/1.mp4', '/tv/the test show/2.mp4', '/tv/other/1.mp4' ];
	ok(!defined answer('play the next episode'), 'with no queue the next episode falls through');
	ok(!defined answer('next episode of the test show'), 'a named show with no queue also falls through');
	ok(!defined answer('play the next episode of the test show', { queue => $queue }),
		'a queue with no current track falls through rather than guessing');

	my $r = answer('play the next episode of the test show', { queue => $queue, now_playing => '/tv/the test show/1.mp4' });
	ok($r && $r->{'handled'}, 'a queue with a current track answers');
	is($r->{'mode'}, 'next', 'the answer names the next mode');
	is($r->{'track'}, '/tv/the test show/2.mp4', 'it picks the entry after the current one');
	like($r->{'speech'}, qr/^Playing the next episode of Test Show: 2\.$/, 'the speech names the show and the track');

	ok(!defined answer('play the next episode of another show', { queue => $queue, now_playing => '/tv/the test show/1.mp4' }),
		'a show with no matching queue entries falls through');
	ok(!defined answer('play the next episode', { queue => $queue, now_playing => '/tv/not-in-the-queue.mp4' }),
		'a current track that is not in the queue falls through');
}

# ------------------------------------------------------------ the last drawing
{
	local *Manager::marker_sessions = sub {
		return [
			{ uuid => 'session-new', name => 'Sunset', app => 'marker', layers => 3, server_time => '300' },
			{ uuid => 'session-old', name => 'Older', app => 'marker', layers => 1, server_time => '100' },
		];
	};
	my $r = answer('open my last drawing');
	ok($r && $r->{'handled'}, 'the last drawing answers');
	is($r->{'mode'}, 'drawing', 'the answer names the drawing mode');
	is($r->{'session_uuid'}, 'session-new', 'it names the newest session');
	is($r->{'speech'}, 'Your last drawing is Sunset.', 'the speech names the drawing');

	$r = answer('open the drawing i made last');
	ok($r && $r->{'session_uuid'} eq 'session-new', 'the second phrasing reaches the same session');

	$r = answer('show me my latest sketch');
	ok($r && $r->{'session_uuid'} eq 'session-new', 'latest sketch is the same shape');

	ok(!defined answer('open my last photo'), 'a last photo is not a drawing');
}

{
	local *Manager::marker_sessions = sub { return [] };
	ok(!defined answer('open my last drawing'), 'no saved session falls through');
}

# ------------------------------------------------------------ the loader
{
	for my $name (qw(voice_media_answer _media_count_answer _media_next_answer _media_drawing_answer _media_rows _media_files)) {
		ok(subs::provides($name), "the loader maps $name");
	}
}

# ------------------------------------------------------------ the route and screen
{
	require 'JawnOS/Routes.pm';
	require 'JawnOS/Controller/manager_help.pm';

	my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
	is($route{'get /manager/help/media'}, 'action_37712', 'the media route names its action');
	ok(defined &main::Manager::action_37712, 'the media action exists');

	my $app = Mojolicious->new(quiet => 1);
	my @keep_tx;
	my $controller = sub {
		my ($path) = @_;
		my $tx = Mojo::Transaction::HTTP->new;
		$tx->req->method('GET');
		$tx->req->url->path($path);
		push @keep_tx, $tx;
		return $app->build_controller($tx);
	};

	local *Manager::media_unlock_device = sub { 'device123' };
	local *Manager::marker_sessions = sub {
		return [ { uuid => 'session-new', name => 'Sunset', app => 'marker', layers => 3, server_time => '300' } ];
	};

	@rows = (
		{ app => 'cottage',    type => 'image', file => photo_file('/pics/cottage/1.jpg', '/pics/cottage/2.jpg'), timestamp => '100', uuid => 'a' },
		{ app => 'lake_house', type => 'image', file => photo_file('/pics/lake_house/1.png'), timestamp => '200', uuid => 'b' },
	);

	my $c = $controller->('/manager/help/media');
	$c->req->url->query({ mode => 'count', query => 'cottage' });
	&main::Manager::action_37712($c);
	my $r = $c->res->json;
	ok($r && $r->{'ok'}, 'the media count route answers');
	is($r->{'mode'}, 'count', 'the route reports the mode');
	is($r->{'count'}, 2, 'the route passes the album into the count');
	like($r->{'speech'}, qr/2 photos from Cottage/, 'and speaks the same answer');

	$c = $controller->('/manager/help/media');
	$c->req->url->query({ mode => 'drawing' });
	&main::Manager::action_37712($c);
	$r = $c->res->json;
	ok($r && $r->{'ok'}, 'the drawing route answers');
	is($r->{'session_uuid'}, 'session-new', 'it returns the session the screen can load');

	$c = $controller->('/manager/help/media');
	$c->req->url->query({ mode => 'next', query => 'the test show' });
	&main::Manager::action_37712($c);
	$r = $c->res->json;
	ok($r && !$r->{'ok'}, 'the next-episode route is an error with no current track');
	like($r->{'error'}, qr/episode/i, 'and says what it cannot tell');

	$c = $controller->('/manager/help/media');
	&main::Manager::action_37712($c);
	$r = $c->res->json;
	ok($r && !$r->{'ok'}, 'a no-mode media call is an error');
	like($r->{'error'}, qr/photos|media/i, 'and says what to ask');
}

{
	my $js = read_file('public/js/manager/help.js');
	my ($media_call) = $js =~ m{(^\s*\$\.get\('/manager/help/media'.*$)}m;
	ok($media_call, 'the Associate asks for a media answer');
	like($media_call // '', qr/mode: a\.mode/, 'the media branch passes the mode');
	like($media_call // '', qr/query: a\.query/, 'and the query');
	like($js, qr/a\.action === 'media'/, 'and has a media branch');
	like($js, qr/session_uuid/, 'the drawing session can be opened');
	like($js, qr/could not read that from your media/i, 'with a failure line');
}

{
	my $topics = read_file('perl/help/topics_apps.pl');
	like($topics, qr/how many photos do I have/i, 'the Gallery topic names the spoken count');
	like($topics, qr/open my last drawing/i, 'the Marker topic names the spoken drawing');
}

# ------------------------------------------------------------ now-playing artist and album
{
	my ($now) = grep {
		($_->{'app'} // '') eq 'music' && ($_->{'do'} // '') eq 'now_playing'
	} @gb::app_actions_fallback;
	ok($now, 'the now-playing app action is declared');
	is($now->{'speech'}->({ playing => 1, title => 'Song', artist => 'The Test Band', album => 'First Album' }),
		'Playing Song by The Test Band from First Album.',
		'it names the title, artist and album');
	is($now->{'speech'}->({ playing => 1, title => 'Song', artist => 'The Test Band' }),
		'Playing Song by The Test Band.',
		'it still answers when there is no album');
	is($now->{'speech'}->({ playing => 0, title => 'Song', artist => 'The Test Band', album => 'First Album' }),
		'Paused on Song by The Test Band from First Album.',
		'and a paused track says so');
	my $remote = read_file(root() . '/perl/Music/09_remote_control.pl');
	like($remote, qr/artist => \(\$player->\{'artist'\} \|\| ''\)/, 'the transport state carries the artist');
	like($remote, qr/album => \(\$player->\{'album'\} \|\| ''\)/, 'and the album');
	my $js = read_file('public/js/music.js');
	like($js, qr/artist: current_entry \? \(current_entry\.display_artist/, 'the player sends the display artist');
	like($js, qr/album: current_entry \? \(current_entry\.display_album/, 'and the display album');
}

done_testing();
