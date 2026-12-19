# tests-for: lib/JawnOS/Domain/Say.pm lib/JawnOS/Domain/Notify.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part21.pm lib/JawnOS/Manager/Part23.pm lib/JawnOS/Controller/apps_misc.pm lib/JawnOS/Controller/manager_folders.pm templates/apps/gallery_home.html.ep templates/store/store.html.ep templates/store/category.html.ep templates/store/item.html.ep
# covers:    An appointment's main_image is drawable on every device: a path this
#            machine can open is used as it stands, a path another machine wrote is
#            mapped through this device's photo folder, and a snapshot's data URI is
#            used directly. The gallery, the taskbar/start-menu icon and the app
#            search icon all resolve the row the same way. An icon only takes a
#            path that really holds a picture, so a synced stub falls back.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file read_dir);
use MIME::Base64 qw(encode_base64 decode_base64);
use Mojo::SQLite;

# A main_image row is written per device. A row synced from the phone names the
# phone's path, and the gallery learned to fall back to this machine's copy; the
# icon and the gallery cover did not, so a laptop drew nothing while the phone
# draw the picture. These are the shared resolver's rules.

my $sandbox = JawnOSTest::sandbox();
my $photos  = "$sandbox/Pictures";
make_path("$photos/programming", "$photos/my%20app");
my $picture = "\xff\xd8\xff\xe0jpeg-picture";
write_file("$photos/programming/pic.jpg", $picture);
write_file("$photos/programming/phone pic.jpg", $picture);
write_file("$photos/my%20app/pic.jpg", $picture);

my $dbfile = "$sandbox/main-image.db";
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(), database => $dbfile, db => $db,
	dbh => $db->dbh, sql => $sql, pid => $$, dev => $st[0], ino => $st[1],
};
$subs::say_quiet = 1;

my $now = &subs::rightNow();
$db->query('insert into settings (uuid, app, setting, device, value, server_time) values (?,?,?,?,?,?)',
	'p1', 'misc', 'photo_location', 'computer', '~/Pictures', $now);

my $data_uri = 'data:image/png;base64,' . encode_base64($picture, '');

# --- a snapshot main image names its own bytes ------------------------------
is( subs::main_image_src($data_uri, 'programming'), $data_uri,
	'a data URI main image is the picture itself' );
is( subs::main_icon_source({ app => 'programming', settings => { main_image => $data_uri } }), $data_uri,
	'the icon maker draws a data URI main image' );

# --- a path this machine can open is used as it stands ----------------------
my $local = "$photos/programming/pic.jpg";
my $src = subs::main_image_src($local, 'programming');
like( $src, qr{\A/file_open\?file=}, 'a local path becomes a /file_open src' );
like( $src, qr{pic\.jpg}, 'and names the picture' );
like( $src, qr{&v=\d+-\d+}, 'the file stamp versions the icon URL, so a replaced picture is not read from cache' );
like( $src, qr{&app=programming\z}, 'the app travels with the file so /file_open can gate it' );
unlike( $src, qr{\Q$photos\E}, 'the filesystem path is percent-encoded, not raw' );
like( subs::main_image_src($local, 'programming', 1), qr{&thumb=ya\z},
	'an icon asks /file_open for the cached thumbnail' );

# --- the icon maker puts the custom picture in the title bar ----------------
my $custom = subs::main_icon_maker({ app => 'programming', timestamp => 1, settings => { main_image => $local } });
like( $custom, qr{<img }, 'a custom main image becomes an image' );
like( $custom, qr{&amp;thumb=ya}, 'and asks for its thumbnail (the src is HTML-escaped)' );
unlike( $custom, qr/class="little_thumb"/, 'the image carries one class attribute' );

# --- an app with no picture still gets its window icon ----------------------
my $fallback_src = subs::main_icon_source({ app => 'zz_no_such_custom_app', settings => {} });
like( $fallback_src, qr/gear/, 'an app with no picture falls back to the gear' );
my $fallback = subs::main_icon_maker({ app => 'zz_no_such_custom_app', timestamp => 1, settings => {} });
like( $fallback, qr{<img }, 'so its title bar wears an image, not nothing' );
like( $fallback, qr/gear/, 'the same gear the start menu draws' );

# --- the icon's press is a delegated action, not an inline handler ---------
like( $fallback, qr/data-jw-action="window-restorer"/,
	'the icon names the delegated action that opens the window' );
like( $fallback, qr/data-jw-app="zz_no_such_custom_app"/,
	'and carries the app the action opens' );
unlike( $fallback, qr/\bonclick=/,
	'no inline onclick attribute is written into the markup' );
my $menu_icon = subs::main_icon_maker({ app => 'programming', timestamp => 7,
	settings => { main_image => $local }, action => 'window-menu' });
like( $menu_icon, qr/data-jw-action="window-menu"/,
	'a caller can name another delegated action (the title bar menu)' );
my $plain_icon = subs::main_icon_maker({ app => 'programming', timestamp => 7,
	settings => { main_image => $local }, action => 'none' });
unlike( $plain_icon, qr/data-jw-action/,
	'action none leaves a decorative row with no press at all' );
like( $plain_icon, qr/app="programming"/, 'the plain icon keeps its app attribute' );

# --- a caller can ask for the bell when the app has no picture --------------
my $bell_src = subs::main_icon_source({ app => 'zz_no_such_custom_app', settings => {},
	fallback => '/images/decipherable/bell.png' });
like( $bell_src, qr/bell/, 'a caller-chosen fallback is the picture when the app has none' );
unlike( $bell_src, qr/gear/, 'and the gear is not used' );
my $bell_icon = subs::main_icon_maker({ app => 'zz_no_such_custom_app', timestamp => 1, settings => {},
	fallback => '/images/decipherable/bell.png' });
like( $bell_icon, qr/bell/, 'the icon maker passes the fallback through' );

# --- a path another machine wrote is mapped onto this one -------------------
my $phone = '/sdcard/DCIM/programming/pic.jpg';
like( subs::main_image_src($phone, 'programming'), qr{pic\.jpg},
	'a phone path finds the copy in this machine photo folder' );
is( subs::main_image_src('/no/such/place/missing.jpg', 'programming'), '',
	'a path naming nothing here is empty, not a broken src' );
is( subs::main_image_src(undef, 'programming'), '', 'no value, no src' );

# --- the name survives the query string -------------------------------------
my $spaced = subs::main_image_src("$photos/programming/phone pic.jpg", 'programming');
like( $spaced, qr{phone%20pic\.jpg}, 'a space in the file name is encoded' );
unlike( $spaced, qr{phone pic}, 'and never sent raw' );

# path_name already percent-encodes an app folder, so the URL must encode the
# percent too or /file_open decodes it back into a space and misses the file
my $skewed = subs::main_image_src('/sdcard/DCIM/my%20app/pic.jpg', 'my app');
like( $skewed, qr{my%2520app}, 'an app folder path_name encoded stays encoded in the URL' );

# --- a placeholder is not a picture -----------------------------------------
# A settings row can arrive on this device as a one-byte stub while its bytes
# still live on the machine that wrote it; /file_open answers that with nothing,
# so an icon must not take the stub as its picture and go blank. A sealed photo
# is the house's own container: "Salted__", an 8-byte salt, then the ciphertext.
my $stub = "$photos/programming/stub.jpg.enc";
write_file($stub, "\0");
is( subs::main_image_src($stub, 'programming', 1, 1), '',
	'a one-byte stub is not a picture, so it yields no icon src' );
like( subs::main_image_src($stub, 'programming'), qr{stub\.jpg\.enc},
	'but a caller not asking for a real picture still names the row' );

my $sealed = "$photos/programming/sealed.jpg.enc";
write_file($sealed, 'Salted__' . ('x' x 32));
like( subs::main_image_src($sealed, 'programming', 1, 1), qr{sealed\.jpg\.enc},
	'a sealed container is a picture this device holds' );
like( subs::main_image_src($sealed, 'programming', 1, 1), qr{&thumb=ya\z},
	'a sealed picture still asks for its thumbnail' );

my $words = "$photos/programming/notes.txt";
write_file($words, "just some words\n");
is( subs::main_image_src($words, 'programming', 1, 1), '',
	'an open file that is not an image is not an icon' );
like( subs::main_image_src($words, 'programming', 1), qr{notes\.txt},
	'while the plain resolver still returns its path' );

# --- the stub falls through to the app's own picture -------------------------
my $stub_icon = subs::main_icon_source({ app => 'programming', settings => { main_image => $stub, pos => 'product' } });
like( $stub_icon, qr{product}, 'a missing picture falls back to the pos icon' );
unlike( $stub_icon, qr{stub\.jpg}, 'and never points at the stub' );
my $stub_gear = subs::main_icon_source({ app => 'zz_no_such_custom_app', settings => { main_image => $stub } });
like( $stub_gear, qr/gear/, 'a stub on a custom app falls through to the gear' );

# --- a video cover is a picture's poster frame ------------------------------
# A person may set a video as an app's main image. An icon or a cover cannot
# draw the video itself, but /file_open?thumb=ya draws its poster frame, so the
# cover resolver accepts a video where the image-only one refuses it.
my $cover_video = "$photos/programming/clip.mp4";
write_file($cover_video, "\x00\x00\x00\x18ftypmp42" . ('x' x 64));
is( subs::main_image_src($cover_video, 'programming', 1, 1), '',
	'an image-only resolver refuses a video for an icon');
like( subs::main_image_src($cover_video, 'programming', 1, 1, 1), qr{clip\.mp4},
	'a cover resolver names the video');
like( subs::main_image_src($cover_video, 'programming', 1, 1, 1), qr{&thumb=ya\z},
	'and asks /file_open for its poster frame');
like( subs::main_icon_source({ app => 'programming', settings => { main_image => $cover_video } }), qr{clip\.mp4},
	'an app whose cover is a video wears its poster as the icon');

# --- the other surfaces follow the same rule --------------------------------

my $root = root();
like( read_file("$root/templates/apps/gallery_home.html.ep"), qr/main_image_src/,
	'the gallery cover uses the shared resolver');
like( read_file("$root/templates/store/store.html.ep"), qr/main_image_src/,
	'the store category thumb uses the shared resolver');
like( read_file("$root/templates/store/category.html.ep"), qr/main_image_src/,
	'a store item thumb uses the shared resolver');
like( read_file("$root/templates/store/item.html.ep"), qr/main_image_src/,
	'the store item picture uses the shared resolver');
like( read_file("$root/templates/store/item.html.ep"), qr/main_image_src\([^\n]*?, 0, 1, 1\)/,
	'and the item cover accepts a video');
like( read_file("$root/lib/JawnOS/Manager/Part23.pm"), qr/main_icon_source/,
	'Folders pins wear the same app picture');
like( read_file("$root/lib/JawnOS/Controller/manager_folders.pm"), qr/main_icon_source/,
	'and so do the desk tiles Folders answers');
unlike( read_file("$root/templates/store/item.html.ep"), qr{\Q/file_open?file=\E<%= \$item->{'settings'}->{'main_image'} %>},
	'and no longer hands the raw row to /file_open');
like( read_file("$root/lib/JawnOS/Manager/Part21.pm"), qr/main_image_src/,
	'the app search icon uses the shared resolver' );
like( read_file("$root/lib/JawnOS/Controller/apps_misc.pm"), qr/data:image/,
	'/apps/icon answers a data URI as bytes rather than a redirect' );
my $apps_misc = read_file("$root/lib/JawnOS/Controller/apps_misc.pm");
like( $apps_misc, qr/my \$missing = sub \{\s*\$c->res->headers->cache_control\('no-store, max-age=0'\);/s,
	'/apps/icon never caches its 404 miss' );
like( $apps_misc, qr/\$c->res->headers->cache_control\('no-store, max-age=0'\)[^\n]*\n[^\n]*\$c->redirect_to\(\$src\) if \$src =~ m\{\\A\/file_open\}/,
	'and never caches the redirect to the app picture' );
like( read_file("$root/public/js/manager/windows.js"), qr/find\('\.window_icon'\)/,
	'the taskbar clones the same window icon' );

# --- the mobile notice asks for the same in-memory copy ---------------------
my $notify_source = read_file("$root/lib/JawnOS/Domain/Notify.pm");
like( $notify_source, qr/main_image_inline_b64/,
	'the mobile notice asks for the inline main image' );
like( $notify_source, qr/large_icon_b64/,
	'and carries it to the device bridge' );

# --- the inline copy for a notification, with no plaintext on disk -----------
my $inline_png = decode_base64(
	'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y9Z4xQAAAAASUVORK5CYII=');
my $png_file = "$photos/programming/inline.png";
my $sealed_inline = "$photos/programming/inline.png.enc";
write_file($png_file, $inline_png);
my $openssl_ok = system('openssl', 'enc', '-e', '-aes-256-cbc', '-pbkdf2',
	'-pass', 'pass:test-pass', '-in', $png_file, '-out', $sealed_inline) == 0;

is( subs::main_image_inline_bytes({ value => $data_uri, max => 0 }), $picture,
	'a data URI main image is decoded in memory' );
is( subs::main_image_inline_b64({ value => $data_uri, max => 0 }), encode_base64($picture, ''),
	'the base64 copy carries the same bytes' );

SKIP: {
	skip 'openssl not available', 3 unless $openssl_ok;
	my @before = sort read_dir($photos . '/programming');
	local *subs::suds_grabber = sub { 'test-pass' };
	my $opened = subs::main_image_inline_bytes({
		value => $sealed_inline, app => 'programming', max => 0, standard => 'aes-256-cbc' });
	is( $opened, $inline_png, 'a sealed main image is decrypted in memory' );
	local *subs::suds_grabber = sub { '' };
	ok( !defined subs::main_image_inline_bytes({
		value => $sealed_inline, app => 'programming', max => 0, standard => 'aes-256-cbc' }),
		'without the house key there is no inline copy' );
	my @after = sort read_dir($photos . '/programming');
	is_deeply( \@after, \@before, 'the inline copy leaves no plaintext file behind' );
}

done_testing();
