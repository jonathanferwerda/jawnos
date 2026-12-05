# tests-for: lib/JawnOS/Domain/Network.pm lib/JawnOS/Domain/Accounting.pm
# covers:    A device's `wifi` row used to keep its network key and its own
#            access-point password as plain JSON. The backfill seals those two
#            fields once, embedded_wifi_row still hands the device plaintext, and
#            a machine with no key waits for the next pass instead of recording
#            a job it could not do.
#
# The database is a throwaway SQLite file this test installs as the holder, so
# it never touches the live database. The cipher is the real one; only the house
# key is pinned, because a test has no vault.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::SQLite;

# Load the real definitions before pinning the key, so the cipher and the
# backfill use the same subs the server does.
require JawnOS::Domain::Crypt;
require JawnOS::Domain::Note;

my ($fh, $dbfile) = tempfile('jawnos-wifi-seal-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text)');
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

my $KEY = 'test-house-key';
{
	no warnings 'redefine';
	*subs::suds_grabber = sub { return $KEY };
}

my $now = &subs::rightNow();
&subs::db_insert('settings', {
	app => 'watch', setting => 'wifi', device => 'all', subsetting => '4929592',
	value => encode_json({
		ssid => 'jawn', password => 'F1r3w00d',
		ap_ssid => 'Pico', ap_password => 'boardpass', band => '2.4ghz',
	}),
	timestamp => $now, server_time => $now, uuid => 'wifi-row',
});

my $fill = &subs::backfills()->{'wifi_settings_sealed_v1'};
ok($fill, 'the wifi-sealing backfill is registered');
is($fill->(), 1, 'it runs when key material is available');

my $stored = $db->query("select value from settings where setting = 'wifi'")->hashes->[0]->{'value'};
my $wifi = decode_json($stored);
is($wifi->{'ssid'}, 'jawn', 'the network name stays plain so a panel can list it');
is($wifi->{'band'}, '2.4ghz', 'and so does the band');
isnt($wifi->{'password'}, 'F1r3w00d', 'the network key is no longer plaintext');
isnt($wifi->{'ap_password'}, 'boardpass', 'the board password is no longer plaintext');
like($wifi->{'password'}, qr/^JS1:/, 'the network key is an authenticated seal');
like($wifi->{'ap_password'}, qr/^JS1:/, 'and so is the board password');

my ($row) = &subs::embedded_wifi_row('watch', '4929592');
is($row->{'password'}, 'F1r3w00d', 'the device still reads the plaintext network key');
is($row->{'ap_password'}, 'boardpass', 'and its own access-point password');

my $before = $stored;
is($fill->(), 1, 'a second pass is harmless');
my $after = $db->query("select value from settings where setting = 'wifi'")->hashes->[0]->{'value'};
is($after, $before, 'an already-sealed row is not re-wrapped');

# With no key on the machine the row is left for the next login rather than
# recorded as done, so a later pass can still protect it.
{
	no warnings 'redefine';
	*subs::suds_grabber = sub { return '' };
}
&subs::db_insert('settings', {
	app => 'deck', setting => 'wifi', device => 'all', subsetting => '777',
	value => encode_json({ ssid => 'late', password => 'anotherkey', band => '2.4ghz' }),
	timestamp => $now + 1, server_time => $now + 1, uuid => 'wifi-late',
});
is($fill->(), 0, 'with no key the backfill waits for a later pass');
my $late = decode_json($db->query("select value from settings where uuid = 'wifi-late'")->hashes->[0]->{'value'});
is($late->{'password'}, 'anotherkey', 'and the plain row is left intact');

{
	no warnings 'redefine';
	*subs::suds_grabber = sub { return $KEY };
}
is($fill->(), 1, 'once the key is back, the waiting row is sealed');
my $late_sealed = decode_json($db->query("select value from settings where uuid = 'wifi-late'")->hashes->[0]->{'value'});
like($late_sealed->{'password'}, qr/^JS1:/, 'the late row is sealed too');

done_testing();
