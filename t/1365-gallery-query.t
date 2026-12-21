# tests-for: lib/JawnOS/Domain/GuideGallery.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js
# covers:    one hundred gallery questions: tiles newest first by album,
#           kind, search words in album, path or stored OCR text and
#           calendar period; album counts, the latest tile, one tile in
#           full, recordings with their total length, and the unclaimed
#           camera pool. Plus declaration, route, controller, browser
#           branch and read-verb maps.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-galleryq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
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
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $row_n = 0;
sub shot {
	my ($app, $type, $at, $file, $source, $warranty) = @_;
	$row_n++;
	$db->query(
		'insert into appointments (uuid, app, type, timestamp, server_time, file, source, warranty) values (?,?,?,?,?,?,?,?)',
		'gal-' . $row_n, $app, $type, $at, $at, encode_json($file), $source // '', $warranty // '',
	);
}
shot('testing', 'image', ts(2026, 11, 7, 9), [{ f => '/photos/testing/IMG_0001.jpg', uuid => 'f1', type => 'image', info => { width => 100, height => 80 }, ocr => 'sunset over the lake' }]);
shot('testing', 'image', ts(2026, 11, 5, 10), [{ f => '/photos/testing/IMG_0002.jpg', uuid => 'f2', type => 'image', info => { width => 90, height => 90 } }]);
shot('testing', 'video', ts(2026, 11, 3, 10), [{ f => '/photos/testing/VID_0003.mp4', uuid => 'f3', type => 'video', info => { duration => 125 } }]);
shot('email_test', 'image', ts(2026, 11, 6, 10), [{ f => '/photos/email_test/IMG_0004.png', uuid => 'f4', type => 'image', info => { width => 200, height => 100 }, ocr => 'receipt march totals' }]);
shot('email_test', 'image', ts(2026, 10, 20, 10), [{ f => '/photos/email_test/IMG_0005.jpg', uuid => 'f5', type => 'image', info => { width => 50, height => 50 } }]);
shot('email_tester', 'video', ts(2026, 11, 4, 10), [{ f => '/photos/email_tester/VID_0006.mp4', uuid => 'f6', type => 'video', info => { duration => 60 } }]);
shot('testingser', 'record', ts(2026, 11, 6, 10), [{ f => '/rec/testingser/note.m4a', uuid => 'f7', type => 'audio', info => { duration => 3600 } }]);
shot('testingser', 'record', ts(2026, 11, 1, 10), [{ f => '/rec/testingser/memo.m4a', uuid => 'f8', type => 'audio', info => { duration => 1800 } }]);
shot('camera', 'image', ts(2026, 11, 7, 8), [{ f => '/photos/camera/CAMA_0001.jpg', uuid => 'f9', type => 'image', info => { width => 10, height => 10 } }], 'unclaimed', ts(2026, 11, 14, 8));

local *subs::rightNow = sub { $now };

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads = (
	# the list, filtered (1-20)
	[ 'Show my gallery.', qa({ mode => 'list' }), qr/Gallery \(7\): Nov 07, 2026 Testing IMG_0001\.jpg \(image\), 100x80/ ],
	[ 'Show my photos.', qa({ mode => 'list', kind => 'photo' }), qr/Gallery \(5\):/ ],
	[ 'Show my videos.', qa({ mode => 'list', kind => 'video' }), qr/Gallery \(2\): Nov 04, 2026 Email Tester VID_0006\.mp4 \(video\), 1m/ ],
	[ 'Show photos from the testing album.', qa({ mode => 'list', album => 'testing' }), qr/Testing IMG_0001\.jpg/ ],
	[ 'Show photos from email_test.', qa({ mode => 'list', album => 'email_test' }), qr/IMG_0004\.png/ ],
	[ 'Search my gallery for sunset.', qa({ mode => 'list', search => 'sunset' }), qr/IMG_0001\.jpg/ ],
	[ 'Search my gallery for receipt.', qa({ mode => 'list', search => 'receipt' }), qr/IMG_0004\.png/ ],
	[ 'Search my gallery for IMG_0002.', qa({ mode => 'list', search => 'IMG_0002' }), qr/IMG_0002\.jpg/ ],
	[ 'Show my photos from today.', qa({ mode => 'list', period => 'today' }), qr/Gallery \(2\): Nov 07, 2026 Testing IMG_0001\.jpg.*Nov 07, 2026 Camera CAMA_0001\.jpg/s ],
	[ 'Show my photos this month.', qa({ mode => 'list', period => 'this month', count => 20 }), qr/Gallery \(6\)/ ],
	[ 'Show my photos last month.', qa({ mode => 'list', period => 'last month' }), qr/Gallery \(1\): Oct 20, 2026 Email Test IMG_0005\.jpg/ ],
	[ 'Show two gallery tiles.', qa({ mode => 'list', count => 2 }), qr/IMG_0001\.jpg.*CAMA_0001\.jpg.*and 5 more/s ],
	[ 'Show twenty gallery tiles.', qa({ mode => 'list', count => 20 }), qr/VID_0006\.mp4/ ],
	[ 'Search my gallery for zzznope.', qa({ mode => 'list', search => 'zzznope' }), qr/The gallery is empty/ ],
	[ 'Show photos from the zzzalbum album.', qa({ mode => 'list', album => 'zzzalbum' }), qr/The gallery is empty/ ],
	[ 'Show audio with the list mode.', qa({ mode => 'list', kind => 'audio' }), qr/The gallery is empty/ ],
	[ 'Search my gallery for march.', qa({ mode => 'list', search => 'march' }), qr/IMG_0004\.png/ ],
	[ 'Show testing videos.', qa({ mode => 'list', album => 'testing', kind => 'video' }), qr/VID_0003\.mp4 \(video\), 2m 5s/ ],
	[ 'Show email_test videos.', qa({ mode => 'list', album => 'email_test', kind => 'video' }), qr/The gallery is empty/ ],
	[ 'Show my photos from last week.', qa({ mode => 'list', period => 'last week' }), qr/Gallery \(1\): Oct 20, 2026|Gallery \(0\)|The gallery is empty/ ],
	# latest (21-30)
	[ 'What is my latest photo?', qa({ mode => 'latest', kind => 'photo' }), qr/Latest: Nov 07, 2026 Testing IMG_0001\.jpg \(image\), 100x80/ ],
	[ 'What is my latest video?', qa({ mode => 'latest', kind => 'video' }), qr/Latest: Nov 04, 2026 Email Tester VID_0006\.mp4 \(video\), 1m/ ],
	[ 'What is my latest testing photo?', qa({ mode => 'latest', album => 'testing' }), qr/IMG_0001\.jpg/ ],
	[ 'What is my latest sunset photo?', qa({ mode => 'latest', search => 'sunset' }), qr/IMG_0001\.jpg/ ],
	[ 'What is my latest photo today?', qa({ mode => 'latest', period => 'today' }), qr/IMG_0001\.jpg/ ],
	[ 'What is my latest zzzalbum photo?', qa({ mode => 'latest', album => 'zzzalbum' }), qr/The gallery is empty/ ],
	[ 'What is my latest email_test photo?', qa({ mode => 'latest', album => 'email_test' }), qr/IMG_0004\.png/ ],
	[ 'What is my latest photo last month?', qa({ mode => 'latest', period => 'last month' }), qr/IMG_0005\.jpg/ ],
	[ 'What is my latest receipt photo?', qa({ mode => 'latest', search => 'receipt' }), qr/IMG_0004\.png/ ],
	[ 'What is my newest tile overall?', qa({ mode => 'latest' }), qr/Latest: Nov 07, 2026 Testing IMG_0001\.jpg/ ],
	# albums (31-40)
	[ 'Which albums do I have?', qa({ mode => 'albums' }), qr/Albums: Camera \(1 image\), Email Test \(2 images\), Email Tester \(1 video\), Testing \(2 images, 1 video\)/ ],
	[ 'What albums are in the gallery?', qa({ mode => 'albums' }), qr/Albums:/ ],
	[ 'How many albums are there?', qa({ mode => 'albums' }), qr/Testing \(2 images, 1 video\)/ ],
	[ 'Is there a testing album?', qa({ mode => 'albums' }), qr/Testing \(/ ],
	[ 'Is there an email_test album?', qa({ mode => 'albums' }), qr/Email Test \(2 images\)/ ],
	[ 'Is there a camera album?', qa({ mode => 'albums' }), qr/Camera \(1 image\)/ ],
	[ 'Is there an email_tester album?', qa({ mode => 'albums' }), qr/Email Tester \(1 video\)/ ],
	[ 'Which album has a video?', qa({ mode => 'albums' }), qr/Email Tester \(1 video\)/ ],
	[ 'Which album has two photos?', qa({ mode => 'albums' }), qr/Email Test \(2 images\)/ ],
	[ 'List the albums with counts.', qa({ mode => 'albums' }), qr/Testing \(2 images, 1 video\)/ ],
	# counts (41-55)
	[ 'How many photos and videos do I have?', qa({ mode => 'count' }), qr/5 photos and 2 videos \(7 tiles in all\)/ ],
	[ 'How many photos do I have?', qa({ mode => 'count', kind => 'photo' }), qr/5 photos \(5 tiles in all\)/ ],
	[ 'How many videos do I have?', qa({ mode => 'count', kind => 'video' }), qr/2 videos \(2 tiles in all\)/ ],
	[ 'How many testing tiles are there?', qa({ mode => 'count', album => 'testing' }), qr/2 photos and 1 video in testing \(3 tiles in all\)/ ],
	[ 'How many email_test photos are there?', qa({ mode => 'count', album => 'email_test' }), qr/2 photos in email_test \(2 tiles in all\)/ ],
	[ 'How many sunset photos are there?', qa({ mode => 'count', search => 'sunset' }), qr/1 photo \(1 tiles in all\)/ ],
	[ 'How many photos today?', qa({ mode => 'count', period => 'today' }), qr/2 photos \(2 tiles in all\)/ ],
	[ 'How many photos last month?', qa({ mode => 'count', period => 'last month' }), qr/1 photo \(1 tiles in all\)/ ],
	[ 'How many zzzalbum photos are there?', qa({ mode => 'count', album => 'zzzalbum' }), qr/No photos or videos in zzzalbum are kept/ ],
	[ 'How many audio tiles in the list count?', qa({ mode => 'count', kind => 'audio' }), qr/No photos or videos are kept/ ],
	[ 'How many receipt photos are there?', qa({ mode => 'count', search => 'receipt' }), qr/1 photo \(1 tiles in all\)/ ],
	[ 'How many camera tiles are there?', qa({ mode => 'count', album => 'camera' }), qr/1 photo in camera \(1 tiles in all\)/ ],
	[ 'How many email_tester videos are there?', qa({ mode => 'count', album => 'email_tester', kind => 'video' }), qr/1 video in email_tester \(1 tiles in all\)/ ],
	[ 'How many photos this month?', qa({ mode => 'count', period => 'this month' }), qr/4 photos and 2 videos \(6 tiles in all\)/ ],
	[ 'How many testing videos are there?', qa({ mode => 'count', album => 'testing', kind => 'video' }), qr/1 video in testing \(1 tiles in all\)/ ],
	# one tile (56-65)
	[ 'Show my newest photo in full.', qa({ mode => 'item' }), qr/IMG_0001\.jpg in Testing from Nov 07, 2026 \(image\), 100x80/ ],
	[ 'Show my newest email_test photo.', qa({ mode => 'item', album => 'email_test' }), qr/IMG_0004\.png in Email Test from Nov 06, 2026 \(image\), 200x100/ ],
	[ 'Show my newest video.', qa({ mode => 'item', kind => 'video' }), qr/VID_0006\.mp4 in Email Tester from Nov 04, 2026 \(video\), 1m/ ],
	[ 'Show the sunset photo.', qa({ mode => 'item', search => 'sunset' }), qr/IMG_0001\.jpg in Testing/ ],
	[ 'Show the testing video.', qa({ mode => 'item', album => 'testing', kind => 'video' }), qr/VID_0003\.mp4 in Testing from Nov 03, 2026 \(video\), 2m 5s/ ],
	[ 'Show the receipt photo.', qa({ mode => 'item', search => 'receipt' }), qr/IMG_0004\.png in Email Test/ ],
	[ 'Show a zzznope tile.', qa({ mode => 'item', search => 'zzznope' }), qr/The gallery is empty/ ],
	[ 'Show my newest photo last month.', qa({ mode => 'item', period => 'last month' }), qr/IMG_0005\.jpg in Email Test from Oct 20, 2026 \(image\), 50x50/ ],
	[ 'Show my newest camera tile.', qa({ mode => 'item', album => 'camera' }), qr/CAMA_0001\.jpg in Camera/ ],
	[ 'Show my newest photo today.', qa({ mode => 'item', period => 'today' }), qr/IMG_0001\.jpg/ ],
	# recordings (66-80)
	[ 'What recordings do I have?', qa({ mode => 'recordings' }), qr/2 recordings totaling 1h 30m: Nov 06, 2026 Testingser note\.m4a \(audio\), 1h/ ],
	[ 'Show one recording.', qa({ mode => 'recordings', count => 1 }), qr/2 recordings totaling 1h 30m: Nov 06, 2026 Testingser note\.m4a/ ],
	[ 'Show the testingser recordings.', qa({ mode => 'recordings', album => 'testingser' }), qr/note\.m4a/ ],
	[ 'Search recordings for memo.', qa({ mode => 'recordings', search => 'memo' }), qr/memo\.m4a/ ],
	[ 'Recordings today?', qa({ mode => 'recordings', period => 'today' }), qr/No recordings are kept/ ],
	[ 'Recordings this month?', qa({ mode => 'recordings', period => 'this month' }), qr/2 recordings totaling 1h 30m/ ],
	[ 'Recordings last month?', qa({ mode => 'recordings', period => 'last month' }), qr/No recordings are kept/ ],
	[ 'Recordings from the testing album?', qa({ mode => 'recordings', album => 'testing' }), qr/No recordings are kept/ ],
	[ 'How long are my recordings in all?', qa({ mode => 'recordings' }), qr/totaling 1h 30m/ ],
	[ 'Show the memo recording.', qa({ mode => 'recordings', search => 'memo' }), qr/memo\.m4a \(audio\), 30m/ ],
	[ 'Show recordings with count two.', qa({ mode => 'recordings', count => 2 }), qr/note\.m4a.*memo\.m4a/s ],
	[ 'My newest recording?', qa({ mode => 'recordings', count => 1 }), qr/Nov 06, 2026 Testingser note\.m4a/ ],
	[ 'My oldest recording?', qa({ mode => 'recordings', count => 20 }), qr/memo\.m4a \(audio\), 30m/ ],
	[ 'Recordings matching zzznope?', qa({ mode => 'recordings', search => 'zzznope' }), qr/No recordings are kept/ ],
	[ 'Recordings in the camera album?', qa({ mode => 'recordings', album => 'camera' }), qr/No recordings are kept/ ],
	# unclaimed (81-90)
	[ 'What is in the camera pool?', qa({ mode => 'unclaimed' }), qr/1 unclaimed in the camera pool: Nov 07, 2026 Camera CAMA_0001\.jpg \(image\), 10x10/ ],
	[ 'How many unclaimed captures are there?', qa({ mode => 'unclaimed' }), qr/1 unclaimed in the camera pool/ ],
	[ 'When does the unclaimed photo expire?', qa({ mode => 'unclaimed' }), qr/expires Nov 14, 2026/ ],
	[ 'Show the unclaimed photo.', qa({ mode => 'unclaimed', count => 1 }), qr/CAMA_0001\.jpg/ ],
	[ 'Is anything unclaimed from testing?', qa({ mode => 'unclaimed', album => 'testing' }), qr/1 unclaimed in the camera pool/ ],
	[ 'Unclaimed videos?', qa({ mode => 'unclaimed', kind => 'video' }), qr/1 unclaimed in the camera pool/ ],
	[ 'Unclaimed photos?', qa({ mode => 'unclaimed', kind => 'photo' }), qr/CAMA_0001\.jpg/ ],
	[ 'Show two unclaimed tiles.', qa({ mode => 'unclaimed', count => 2 }), qr/CAMA_0001\.jpg/ ],
	[ 'What is unclaimed and newest?', qa({ mode => 'unclaimed' }), qr/Nov 07, 2026 Camera/ ],
	[ 'Unclaimed with a zzz search?', qa({ mode => 'unclaimed', search => 'zzznope' }), qr/1 unclaimed in the camera pool/ ],
	# edges (91-100)
	[ 'A gallery mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that gallery question/ ],
	[ 'Photos with a bogus kind word.', qa({ mode => 'list', kind => 'bogus' }), qr/The gallery is empty/ ],
	[ 'Latest photo in a bogus album.', qa({ mode => 'latest', album => 'nowhere' }), qr/The gallery is empty/ ],
	[ 'Count of a bogus album, again.', qa({ mode => 'count', album => 'nowhere' }), qr/No photos or videos in nowhere are kept/ ],
	[ 'Item from a bogus album.', qa({ mode => 'item', album => 'nowhere' }), qr/The gallery is empty/ ],
	[ 'Photos in a banana period.', qa({ mode => 'list', period => 'banana' }), qr/Gallery \(6\)/ ],
	[ 'Recordings in a banana period.', qa({ mode => 'recordings', period => 'banana' }), qr/2 recordings/ ],
	[ 'Latest photo with bogus kind.', qa({ mode => 'latest', kind => 'bogus' }), qr/The gallery is empty/ ],
	[ 'Count with bogus kind.', qa({ mode => 'count', kind => 'bogus' }), qr/No photos or videos are kept/ ],
	[ 'List with kind photo, shouted.', qa({ mode => 'list', kind => 'PHOTO' }), qr/Gallery \(5\)/ ],
);

is(scalar @reads, 100, 'the hundred gallery statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_gallery_answer($args);
	my $refused = ($args->{'mode'} // '') eq 'teleport';
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'gallery_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds gallery_query');
like($tool->{'desc'} // '', qr/tiles newest first/, 'its words name the tiles');
ok($tool && ($tool->{'args'} // {})->{'album'}, 'it takes an album');
my ($fallback) = grep { ($_->{'name'} // '') eq 'gallery_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('gallery_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/gallery_query'}, 'action_37733', 'the gallery route names its action');
ok(defined &main::Manager::action_37733, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/gallery_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'gallery_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/gallery_query => \{ path => '\/manager\/help\/gallery_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?gallery_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/gallery_query');
$c->req->url->query({ mode => 'latest', kind => 'photo', timestamp => $now });
&main::Manager::action_37733($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/IMG_0001\.jpg/, 'with the newest tile');

$c = $controller->('/manager/help/gallery_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37733($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
