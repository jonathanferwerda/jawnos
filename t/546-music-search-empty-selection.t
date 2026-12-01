# tests-for: perl/Music/07_song_maker.pl perl/Music/08_music_routes.pl perl/Music/05_library_and_queue.pl perl/Music/06_track_naming.pl
# covers:    A whole-library render with no artist or album selected walks the
#            library and describes every file. A track name that is not ASCII
#            (a curly apostrophe was enough) reached sha256_hex as a decoded
#            string; Digest::SHA needs bytes and croaks "Wide character in
#            subroutine entry", so the first non-ASCII path turned the render
#            into a 500. music_track_uuid now hashes the path's UTF-8 bytes, and
#            the selection table drives the real /music/search handler with the
#            fake app/routes pattern.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(write_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json decode_json);
use Digest::SHA qw(sha256_hex);
use JawnOSTest;

my $root = root();

# The domain subs are lazy (subs::AUTOLOAD). Load the modules that define the
# ones this test replaces before installing a stub: a module that loads later
# would define the real sub over the localized one (Loader::preload's note).
subs::preload($_) for qw(
	format_name unformat_name jawn_version random_string_creator setting_setter
	cache_delete settings_grabber cache_get cache_set setting_grabber rightNow
	device_setter config_reader dark_colour_for inventory_grabber
	file_media_information music_info_usable machine_name ui
);

# ------------------------------------------------------------------ fake app
{
	package MusicSearchFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub post      { my ($self, $path, $cb) = @_; $self->{app}{routes}{$path} = $cb; return $self }
	sub get       { my $self = shift; return $self->post(@_) }
	sub websocket { my $self = shift; return $self->post(@_) }
}
{
	package MusicSearchFakeApp;
	sub new    { return bless { routes => {} }, shift }
	sub routes { return MusicSearchFakeRoutes->new(shift) }
}
{
	package MusicSearchFakeBase;
	sub new  { return bless {}, shift }
	sub port { return 443 }
}
{
	package MusicSearchFakeURL;
	sub new  { return bless {}, shift }
	sub base { return MusicSearchFakeBase->new }
}
{
	package MusicSearchFakeReq;
	sub new { return bless {}, shift }
	sub url { return MusicSearchFakeURL->new }
}
{
	package MusicSearchFakeC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, status => undef, json => undef }, $class;
	}
	sub param {
		my ($self, @a) = @_;
		return $self->{params}{$a[0]} unless @a > 1;
		$self->{params}{$a[0]} = $a[1];
		return $a[1];
	}
	sub req             { return MusicSearchFakeReq->new }
	sub render_to_string { return 'RENDERED-CONTENTS' }
	sub render {
		my ($self, @a) = @_;
		my %h = @a;
		if (exists $h{'json'}) { $self->{json} = $h{'json'}; $self->{status} = 200 }
		elsif (exists $h{'text'}) { $self->{text} = $h{'text'}; $self->{status} = 200 }
		return $self;
	}
}

my $app = MusicSearchFakeApp->new;
{
	no warnings 'once';
	*Manager::app = sub { $app };
}

# The real source files, in the order the app loads them.
require "$root/perl/Music/05_library_and_queue.pl";
require "$root/perl/Music/06_track_naming.pl";
require "$root/perl/Music/07_song_maker.pl";
{
	my $ok = do "$root/perl/Music/08_music_routes.pl";
	is($@, '', 'the search route file compiles');
	ok($ok, 'the search route file loads');
}
my $handler = $app->{'routes'}{'/music/search'};
ok($handler, 'POST /music/search is registered on the app route table');

# ------------------------------------------------- the identity helper itself
# A path is a character string (the walk decodes it; JSON params arrive decoded).
# Its identity is the hash of its UTF-8 bytes, and it may never croak.
my @identity_cases = (
	[ 'an ASCII path',        '/Music/Album/01 Track.mp3' ],
	[ 'a curly apostrophe',   "/Music/Album/Yes I\x{2019}m Changing.mp3" ],
	[ 'a CJK path',           "/Music/\x{97f3}\x{697d}/01 \x{66f2}.mp3" ],
	[ 'a pre-encoded byte path', "/Music/Caf\xe9/01.mp3" ],
);
for my $case (@identity_cases) {
	my ($label, $path) = @$case;
	my $bytes = $path;
	utf8::encode($bytes);
	my $want = substr(sha256_hex(join "\x1f", '', $bytes), 0, 21);
	my $got = eval { Manager::music_track_uuid('', $path) };
	is($@, '', "$label: hashing the path does not croak");
	is($got, $want, "$label: the identity hashes the path's UTF-8 bytes");
}

# ------------------------------------------------------------- the route table
# A temp library with one plain album and one non-ASCII track, the shape that
# used to 500: no selection walks the whole library and reaches the non-ASCII
# file. The selections name the plain album, which is what the person sees work.
my $lib = tempdir(CLEANUP => 1);
my $artist_dir = "$lib/Artist";
my $album_dir  = "$artist_dir/Album";
make_path($album_dir);
my $plain = "$album_dir/Plain Track.mp3";
write_file($plain, '');

my $other_dir = "$lib/Other Artist/Other Album";
make_path($other_dir);
my $wide = "$other_dir/Yes I\x{2019}m Changing.mp3";
my $wide_fs = $wide;
utf8::encode($wide_fs);   # create it under its real UTF-8 name
write_file($wide_fs, '');
ok(-e $wide_fs, 'the non-ASCII track exists on disk');

my $plain_list = encode_json([$plain]);
my $wide_list  = encode_json([$wide]);

# One request through the real handler. The data sources the route reaches for
# are stubbed; the route body, the settings decode, music_queue_remember and the
# whole song_maker manifest build are the real ones.
sub run_search {
	my (%o) = @_;
	my %store = (
		shuffle      => 'off',
		all_albums   => 'no',
		all_artists  => 'no',
		artist       => ($o{'store_artist'} // '[]'),
		album        => ($o{'store_album'}  // '[]'),
		library      => 'local',
		archive      => 'off',
		search       => '',
	);
	my $c = MusicSearchFakeC->new({
		search        => '',
		artist        => $o{'artist'},
		album         => $o{'album'},
		window_maker  => 'yes',
		folders       => '[]',
		new_settings  => '{}',
		resizes       => '{}',
		misses        => '{}',
		list          => $o{'list'},
		now_playing   => '{}',
		(exists $o{'remoted'}     ? (remoted     => $o{'remoted'})     : ()),
		(exists $o{'remote_view'} ? (remote_view => $o{'remote_view'}) : ()),
	});

	my $ok;
	{
		no warnings 'redefine';
		no warnings 'once';
		local *subs::jawn_version           = sub { 'test' };
		local *subs::random_string_creator  = sub { 'rnd' };
		local *subs::setting_setter         = sub {
			my ($d) = @_;
			$store{ $d->{'setting'} } = $d->{'value'} if ($d->{'app'} // '') eq 'music';
			return 1;
		};
		local *subs::cache_delete           = sub { 1 };
		local *subs::cache_get              = sub { undef };
		local *subs::cache_set              = sub { 1 };
		local *subs::settings_grabber       = sub { return { %store } };
		local *subs::setting_grabber        = sub { '' };
		local *subs::rightNow               = sub { '1700000000000' };
		local *subs::device_setter          = sub { 'computer' };
		local *subs::config_reader          = sub {
			return { manager => { background_colour => 'white' }, name => 'Test', folders => [] };
		};
		local *subs::dark_colour_for        = sub { 'black' };
		local *subs::inventory_grabber      = sub { {} };
		local *subs::file_media_information = sub { my ($f) = @_; $f->{'info'} = {}; return $f };
		local *subs::music_info_usable      = sub { 0 };
		local *subs::machine_name           = sub { 'Test' };
		local *subs::ui                     = sub { $_[0] };
		local *Manager::media_unlock_open   = sub { 0 };
		local *Manager::misc_setting_list   = sub { {} };
		local *Manager::window_maker        = sub { 'WINDOW' };
		local *Manager::process_thumbfile   = sub { };   # no cover art in the temp tree
		$ok = eval { $handler->($c); 1 };
	}
	my $error = $@;
	return ($ok, $error, $c);
}

my $artist_only = [ { artist => 'Artist', path => $artist_dir } ];
my $album_only  = [ { album  => 'Album',  path => $album_dir } ];

# none / artist / album / both / malformed / remote-view none. The two "none"
# rows carry the non-ASCII track, which is what a whole-library walk reaches;
# the selections carry the plain track, as a selection that names the other
# album never sees it.
my @cases = (
	{
		name => 'none selected',
		artist => '[]', album => '[]', list => $wide_list,
		want_artist => [], want_album => [],
		fails_before => 1,
	},
	{
		name => 'artist only',
		artist => encode_json($artist_only), album => '[]', list => $plain_list,
		want_artist => $artist_only, want_album => [],
	},
	{
		name => 'album only',
		artist => '[]', album => encode_json($album_only), list => $plain_list,
		want_artist => [], want_album => $album_only,
	},
	{
		name => 'artist and album',
		artist => encode_json($artist_only), album => encode_json($album_only), list => $plain_list,
		want_artist => $artist_only, want_album => $album_only,
	},
	{
		name => 'malformed artist JSON',
		artist => '{not json', album => '[]', list => $plain_list,
		want_artist => [], want_album => [],
	},
	{
		name => 'remote view, none selected',
		artist => '[]', album => '[]', list => $wide_list,
		store_artist => '[]', store_album => '[]',
		remoted => 'yes', remote_view => '1',
		want_artist => [], want_album => [],
		fails_before => 1,
	},
);

for my $case (@cases) {
	my ($ok, $error, $c) = run_search(%$case);
	is($error, '', "$case->{'name'}: the route completes");
	is($c->{'status'} // 500, 200, "$case->{'name'}: the reply is 200");
	my $json = $c->{'json'} || {};
	is_deeply($json->{'artist'}, $case->{'want_artist'}, "$case->{'name'}: the artist is echoed");
	is_deeply($json->{'album'},  $case->{'want_album'},  "$case->{'name'}: the album is echoed");
	ok($json->{'search'} eq '', "$case->{'name'}: the search is echoed")
		if exists $json->{'search'};
}

done_testing();
