# tests-for: lib/JawnOS/Domain/Folders.pm lib/JawnOS/Domain/File.pm lib/JawnOS/Domain/Loader.pm
# covers:    An app's chosen `main_image` is a path written in `settings` like any
#            other, so opening a seal (.enc -> plaintext) or moving the file hands
#            the row the new path instead of leaving the icon and Store cover blank.
#            The Folders walk deletes its decrypted temps through secure_unlink,
#            which unlinks where the platform carries no `shred` (Android), rather
#            than leaving a plaintext copy beside every seal.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use Mojo::SQLite;

for my $name (qw(file_reference_read file_reference_apply secure_unlink folders_temp_tidy)) {
	subs::preload($name);
}

my $root = root();

# --- an app's main_image is a file reference --------------------------------
my $sandbox = JawnOSTest::sandbox();
my $dbfile = "$sandbox/main-image-refs.db";
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(), database => $dbfile, db => $db,
	dbh => $db->dbh, sql => $sql, pid => $$, dev => $st[0], ino => $st[1],
};
my $now = &subs::rightNow();
my $add = sub {
	my ($uuid, $device, $setting, $value) = @_;
	$db->query('insert into settings (uuid, app, setting, device, value, server_time) values (?,?,?,?,?,?)',
		$uuid, 'coffee', $setting, $device, $value, $now);
};
$add->('p1', 'mobile', 'main_image', '/sdcard/DCIM/coffee/pic.jpg');
$add->('p2', 'mobile', 'pos', 'product');

my $refs = subs::file_reference_read();
ok($refs->{'paths'}{'/sdcard/DCIM/coffee/pic.jpg'}, 'the main_image path is a file reference');

# the file is sealed: plaintext -> .enc
subs::file_reference_apply($refs,
	{ '/sdcard/DCIM/coffee/pic.jpg' => { to => '/sdcard/DCIM/coffee/pic.jpg.enc', of => 'pic.jpg' } });
my $main = $db->query('select value from settings where setting = ? and app = ?', 'main_image', 'coffee')->hash;
is($main->{'value'}, '/sdcard/DCIM/coffee/pic.jpg.enc', 'sealing repoints the main_image row');
my $pos = $db->query('select value from settings where setting = ? and app = ?', 'pos', 'coffee')->hash;
is($pos->{'value'}, 'product', 'a setting that is not a path is left alone');

# a second device's row names the sealed path; a move repoints both
$add->('p3', 'computer', 'main_image', '/sdcard/DCIM/coffee/pic.jpg.enc');
my $refs2 = subs::file_reference_read();
subs::file_reference_apply($refs2,
	{ '/sdcard/DCIM/coffee/pic.jpg.enc' => { to => '/home/jawn/Pictures/coffee/pic.jpg.enc' } });
my @moved = $db->query('select device, value from settings where setting = ? and app = ? order by device',
	'main_image', 'coffee')->hashes->@*;
is_deeply([ map { $_->{'value'} } @moved ],
	['/home/jawn/Pictures/coffee/pic.jpg.enc', '/home/jawn/Pictures/coffee/pic.jpg.enc'],
	'a move repoints every device row that names the file');

# --- the walk deletes its temps without shred -------------------------------
# On Android there is no `shred`; the old direct system('shred') failed silently
# and left the decrypted copy beside the seal. secure_unlink falls back to unlink.
make_path("$sandbox/tidy");
my $photo = "$sandbox/tidy/photo.jpg.enc";
write_file($photo, "\xff\xd8\xff\xe0 sealed");
my $opening = "$photo.opening";
my $verifying = "$photo.verifying";
write_file($opening, 'plaintext picture');
write_file($verifying, 'the same picture again');
utime(time() - 7200, time() - 7200, $opening, $verifying);

local $subs::shred_tool_known = undef;
local $ENV{'PATH'} = '/nonexistent';
is(subs::folders_temp_tidy($photo), 2, 'the old decrypted temps are removed');
ok(!-e $opening && !-e $verifying, 'without a shred on the platform the bytes are still unlinked');
ok(-e $photo, 'the seal itself is untouched');

# a temp a running job may still own (younger than the window) is left alone
my $fresh = "$photo.opening";
write_file($fresh, 'in flight');
is(subs::folders_temp_tidy($photo), 0, 'a fresh temp belongs to a live job');
ok(-e $fresh, 'and is not removed');

# every cleanup in the Folders walk goes through secure_unlink
my $folders = read_file("$root/lib/JawnOS/Domain/Folders.pm");
unlike($folders, qr/system\(\s*'shred'/, 'no direct system(shred) cleanup remains in the walk');

done_testing();
