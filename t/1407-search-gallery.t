# tests-for: lib/JawnOS/Manager/Part21.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Domain/Hang.pm lib/JawnOS/Manager/Part22.pm lib/JawnOS/Controller/manager_misc7.pm lib/JawnOS/Routes/manager_misc7.pm
# covers:    music plays (account gallery, or the older source music rows) no
#           longer surface as apps in the Search Apps tab, the dock index or
#           the keyup search, and the clothesline and internet catalogues skip
#           them too; the Media read groups plays by the digest a row carries
#           (so a moved file is one group) with plays, last, frac, month and
#           tod_min read in the house zone, and a hidden track stays out until
#           the screen's reveal.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use RepoSource;
use JawnOSTest;

my $root = repo_root();
require "$root/lib/JawnOS/Manager/Part21.pm";
require "$root/lib/JawnOS/Controller/manager_misc7.pm";

# A throwaway database with the columns the reads use, so the live house
# database is never touched.
my ($fh, $dbfile) = tempfile('jawnos-search-gallery-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table settings (app text, device text, setting text, value text, server_time text)');
$db->query('create table appointments (app text, account text, source text, file text, notes text, timestamp text, data text, server_time text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$Manager::device = 'computer';

my $play = sub {
	my ($app, $account, $source, $file, $notes, $timestamp, $data) = @_;
	$db->query('insert into appointments (app, account, source, file, notes, timestamp, data, server_time) values (?,?,?,?,?,?,?,?)',
		$app, $account, $source, $file, $notes, '' . $timestamp, $data, '1000');
};
my $setting = sub {
	my ($app, $setting_name, $value) = @_;
	$db->query('insert into settings (app, device, setting, value, server_time) values (?,?,?,?,?)',
		$app, 'computer', $setting_name, $value, '1000');
};

# One song, three plays: the file moved between the first and second play, and
# the middle row is a historical one (no account, only source music). The
# house zone is pinned to America/New_York below, so the middle play (01:00
# UTC on 1 March) is a February evening in the house's clock, not March.
$play->('moved_song', 'gallery', 'music', '/music/old/moved.mp3', 'morning', ts(2024, 2, 10, 11, 0, 0), '{"digest":"d1","pos_s":50,"dur_s":100}');
$play->('moved_song', '', 'music', '/music/new/moved.mp3', '', ts(2024, 3, 1, 1, 0, 0), '{"digest":"d1","pos_s":25,"dur_s":100}');
$play->('moved_song', 'gallery', 'music', '/music/new/moved.mp3', '', ts(2024, 3, 5, 11, 0, 0), '{"digest":"d1"}');
# A hidden track and a plain one the same word finds.
$play->('secret_track', 'gallery', 'music', '/music/secret.mp3', '', ts(2024, 4, 1, 11, 0, 0), '{"digest":"d2","pos_s":10,"dur_s":10}');
$play->('secret_daytime', '', 'music', '/music/day.mp3', 'a secret garden party', ts(2024, 5, 1, 11, 0, 0), '{}');
# Found only through its notes, keyed by a media_key instead of a digest.
$play->('other_track', 'gallery', '', '/music/other.mp3', 'banana', ts(2024, 6, 1, 11, 0, 0), '{"media_key":"mk1","pos_s":5,"watched_s":1,"dur_s":20}');
# Pseudo-apps with a visible row: still not apps.
$play->('midnight_track', '', 'music', '/music/mid.mp3', '', ts(2024, 7, 1, 11, 0, 0), '{}');
$play->('gallery_track', 'gallery', '', '/music/gal.mp3', '', ts(2024, 7, 2, 11, 0, 0), '{}');
$setting->('midnight_track', 'visible', 'on');
$setting->('gallery_track', 'visible', 'on');
# A built-in the house knows by name, with gallery rows of its own.
$play->('knownapp', 'gallery', 'music', '/music/known.mp3', '', ts(2024, 8, 1, 11, 0, 0), '{}');
# The floor a play must reach to count: ten seconds watched or ten percent
# of the file, whichever is lower. Three seconds of a ten minute file is under it;
# forty seconds is over; and a row the server already flagged played counts
# even with no readings of its own.
$play->('floor_track', 'gallery', 'music', '/music/long.mp3', '', ts(2024, 9, 1, 11, 0, 0), '{"digest":"d3","pos_s":3,"dur_s":600}');
$play->('floor_track', 'gallery', 'music', '/music/long.mp3', '', ts(2024, 9, 2, 11, 0, 0), '{"digest":"d3","pos_s":40,"dur_s":600}');
$play->('floor_track', 'gallery', 'music', '/music/long.mp3', '', ts(2024, 9, 3, 11, 0, 0), '{"digest":"d3","played":1}');

$gb::known_appts = { knownapp => { icon => '' } };

# The hidden rule and the house zone, stubbed so the test speaks about the
# grouping and the zone adoption, not the privacy machinery.
{
	no warnings 'redefine';
	*Manager::help_app_hidden = sub { return $_[0] eq 'secret_track' ? 1 : 0 };
	*Manager::help_app_visible = sub { return 0 };
	*Manager::search_index_icon = sub { return 'icon:' . $_[0]->{'app'} };
	# load the clock module first, or its own clock_zone_house replaces the
	# stub when the matcher first adopts the house zone
	my $force = eval { &subs::clock_zone_adopt('UTC') };
	eval { $force->() } if ref $force eq 'CODE';
	*subs::clock_zone_house = sub { return 'America/New_York' };
}
# The live gb registry loads on the first domain call and rewrites
# known_appts wholesale, so the known-app exception is (re)stated right
# before the Apps-tab reads that depend on it.
my $state_known = sub { $gb::known_appts = { knownapp => { icon => '' } }; };

# --- the Apps tab no longer leaks tracks ------------------------------------
$state_known->();
my @apps = map { $_->{'app'} } @{ Manager::search_app_matches('midnight') };
is_deeply(\@apps, [], 'a historical source-music track is not an app in the Apps tab');

$state_known->();
@apps = map { $_->{'app'} } @{ Manager::search_app_matches('gallery') };
is_deeply(\@apps, [], 'a gallery-account track is not an app in the Apps tab');

@apps = map { $_->{'app'} } @{ Manager::search_app_matches('moved') };
is_deeply(\@apps, [], 'a grouped track title does not leak through its plays');

$state_known->();
@apps = map { $_->{'app'} } @{ Manager::search_app_matches('knownapp') };
is_deeply(\@apps, [ 'knownapp' ], 'a known app stays in the Apps tab even with gallery rows');

# --- the Media read ----------------------------------------------------------
is_deeply(Manager::search_media_matches(''), [], 'an empty query answers no media');
is_deeply(Manager::search_media_matches(undef), [], 'no query answers no media');

my $media = Manager::search_media_matches('moved');
is(scalar @{$media}, 1, 'the moved song is one media group');
my $moved = $media->[0] || {};
is($moved->{'app'}, 'moved_song', 'the group wears the track name');
is($moved->{'name'}, 'Moved Song', 'and its printed name');
is($moved->{'file'}, '/music/new/moved.mp3', 'the path is the newest play\'s, not the first');
is($moved->{'plays'}, 2, 'only the plays that passed the floor count, moved file and all');
is($moved->{'last'}, ts(2024, 3, 5, 11, 0, 0), 'last is the newest play in epoch ms');
ok(defined $moved->{'frac'} && abs($moved->{'frac'} - 0.375) < 1e-9,
	'frac averages the plays that kept a position (0.5 and 0.25 over two of three)');
is($moved->{'month'}, 2, 'the busiest month is February in the house zone, though one play is March in UTC');
is($moved->{'tod_min'}, 780, 'tod_min averages the house-zone start minutes of the counted plays (360, 1200)');
is($moved->{'icon'}, 'icon:music', 'the icon is the music app\'s');

my $by_file = Manager::search_media_matches('new/moved');
is(scalar @{$by_file}, 1, 'a file-path word finds the group');
is($by_file->[0]{'plays'}, 1, 'and counts only the counted plays under that path');

my $banana = Manager::search_media_matches('banana');
is(scalar @{$banana}, 1, 'a notes word finds the play');
is($banana->[0]{'app'}, 'other_track', 'the media_key group wears its newest app');
is($banana->[0]{'plays'}, 0, 'one watched second of a twenty-second clip is under the two-second floor (ten percent, whichever is lower) and is not a play, whatever its position');
is($banana->[0]{'frac'}, undef, 'and it contributes no listen-through');

# A row that passed the floor counts, an earlier short skip does not, and a row
# the server flagged played counts even with no readings of its own.
my $floor = Manager::search_media_matches('long');
is(scalar @{$floor}, 1, 'the long track is one media group');
my $long = $floor->[0] || {};
is($long->{'plays'}, 2, 'the forty-second play and the flagged row count; the three-second skip does not');
ok(defined $long->{'frac'} && abs($long->{'frac'} - (40 / 600)) < 1e-9,
	'frac reads only the play that passed the floor');

my $midnight = Manager::search_media_matches('midnight');
is(scalar @{$midnight}, 1, 'a historical source-music row is media even with no account');
is($midnight->[0]{'frac'}, undef, 'frac is null when no play kept a position');

# The hidden track stays out until this screen's reveal.
my $secret = Manager::search_media_matches('secret');
my @secret_apps = sort map { $_->{'app'} } @{$secret};
is_deeply(\@secret_apps, [ 'secret_daytime' ], 'a hidden track is excluded without the reveal');

{
	no warnings 'redefine';
	local *Manager::help_app_visible = sub {
		my ($app, $device) = @_;
		return ($app eq 'secret_track' && defined $device && $device eq 'revealed1234') ? 1 : 0;
	};
	my $revealed = Manager::search_media_matches('secret', 'revealed1234');
	my @revealed_apps = sort map { $_->{'app'} } @{$revealed};
	is_deeply(\@revealed_apps, [ 'secret_daytime', 'secret_track' ],
		'a hidden track returns once the screen is revealed');
}

# --- the route ---------------------------------------------------------------
{
	package FakeMediaController;
	sub new { my ($class, $params) = @_; return bless { params => $params || {}, out => undef }, $class; }
	sub param { my ($self, $name) = @_; return $self->{params}{$name}; }
	sub render { my ($self, %args) = @_; $self->{out} = exists $args{'json'} ? $args{'json'} : $args{'text'}; return; }
}
{
	no warnings 'redefine';
	local *Manager::media_unlock_device = sub { return 'revealed1234' };
	my $c = FakeMediaController->new({ search => 'moved' });
	Manager::action_26362($c);
	is($c->{out}{'media'}[0]{'plays'}, 2, 'the route answers the media groups as JSON');
}

# --- the other readers call the same discriminator ---------------------------
my $hang = read_file("$root/lib/JawnOS/Domain/Hang.pm");
like($hang, qr/\(account = 'gallery' or source = 'music'\)/,
	'the clothesline reads the gallery discriminator with source');
like($hang, qr/sub clothesline_anticipatory_apps \{[\s\S]*?next if \$gallery_only\{\$app\};/,
	'and skips gallery-only apps');

my $part22 = read_file("$root/lib/JawnOS/Manager/Part22.pm");
like($part22, qr/\(account = 'gallery' or source = 'music'\)/,
	'the internet catalogue reads the same discriminator');
like($part22, qr/next if \$gallery_only\{\$app\};/,
	'and skips gallery-only apps in the any-appointment branch');

my $ctl = read_file("$root/lib/JawnOS/Controller/manager_misc7.pm");
my $dock_predicates = () = $ctl =~ /\(account = \? or source = \?\)/g;
cmp_ok($dock_predicates, '>=', 2, 'both dock reads (index and keyup) carry the source discriminator');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc7.pm");
like($routes, qr{\[26362, 'get', '/manager/search/media', 'action_26362'\]},
	'the media route is registered');
like($ctl, qr/sub action_26362 \{[\s\S]*?search_media_matches\(\$c->param\('search'\), &media_unlock_device\(\$c\)\)/,
	'the media action asks the matcher with the screen');

my $part21 = read_file("$root/lib/JawnOS/Manager/Part21.pm");
like($part21, qr/sub search_media_matches\(\$search, \$device = undef\)/,
	'the matcher is registered beside the Apps matcher');
like($part21, qr/json_extract\(data,'\$\.digest'\)/,
	'and groups by the digest a play carries');
like($part21, qr/my \$counted = q\{case when not json_valid\(data\) then 0 when json_type\(data,'\$\.watched_s'\)/,
	'a play counts once its watched reading cleared the floor, a flagged row counts when it carries none');
like($part21, qr/min\(10\.0, 0\.10 \* json_extract\(data,'\$\.dur_s'\)\)/,
	'and the floor is ten seconds or ten percent of the file, whichever is lower');
like($part21, qr/json_type\(data,'\$\.watched_s'\) in \('integer','real'\)/,
	'and a row carrying a watched reading is judged on watched time first');

my $index = read_file("$root/lib/JawnOS/Manager/Index.pm");
like($index, qr/'search_media_matches'\s+=> 'JawnOS\/Manager\/Part21\.pm'/,
	'the helper map names the new matcher');

my $decl = read_file("$root/lib/JawnOS/Manager/Declarations.pm");
like($decl, qr/sub search_media_matches;/, 'and the forward declarations carry it');

done_testing();
