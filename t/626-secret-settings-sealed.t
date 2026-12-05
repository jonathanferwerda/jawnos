# tests-for: lib/JawnOS/Domain/Crypt.pm lib/JawnOS/Domain/Weather.pm lib/JawnOS/Domain/WeatherAutomation.pm lib/JawnOS/Sco/Client.pm lib/JawnOS/Manager/Part31.pm lib/JawnOS/Controller/manager_misc12.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Controller/manager_misc7.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Manager/Part11.pm lib/JawnOS/Domain/Archive.pm lib/JawnOS/Domain/Remote.pm lib/JawnOS/Domain/Git.pm lib/JawnOS/Controller/manager_device.pm lib/JawnOS/Domain/Accounting.pm templates/travel/travel.html.ep templates/configure/map_setting_list.html.ep perl/President.pl
# covers:    The next tier of credentials kept as plain settings and on rows:
#            the weather station key, the screened-call gateway token, the LoRaWAN
#            AppKey and webhook token, the Travel basemap keys, and a peer's
#            resident session cookie. The shared seal/open helpers round-trip,
#            the two backfills seal what is already stored, and each reader opens
#            its own value.
#
# The database is a throwaway SQLite file this test installs as the holder. The
# cipher is the real one; only the house key is pinned, because a test has no
# vault.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::SQLite;
use RepoSource;

require JawnOS::Domain::Crypt;
require JawnOS::Domain::Note;

my $root = repo_root();

my ($fh, $dbfile) = tempfile('jawnos-secret-seal-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table remote_machines (uuid text, signatorial text, cookie text, server_time text, ost text)');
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

# --- the helpers ---------------------------------------------------------
my $sealed = &subs::secret_seal('abc123');
like($sealed, qr/^JS1:/, 'a value seals under the house key');
is(&subs::secret_open($sealed), 'abc123', 'and opens again');
is(&subs::secret_open('plain-value'), 'plain-value', 'a legacy plain value is left alone');
is(&subs::secret_seal($sealed), $sealed, 'a second seal does not double-wrap');
{
	no warnings 'redefine';
	*subs::suds_grabber = sub { return '' };
}
is(&subs::secret_seal('abc123'), 'abc123', 'with no vault the value is kept, not lost');
{
	no warnings 'redefine';
	*subs::suds_grabber = sub { return $KEY };
}

# --- the settings backfill ----------------------------------------------
my $now = &subs::rightNow();
my $dev = &subs::device_setter();
my @settings = (
	[ 'weather',      'pws_api_key',            'abc123',       $dev ],
	[ 'misc',         'sco_token',              'sco-secret',   'all' ],
	[ 'mail',         'lorawan_app_key',        'A' x 32,       'all' ],
	[ 'mail',         'lorawan_webhook_token',  'hook-secret',  'all' ],
	[ '__president',  'map_key_mapbox',         'pk.test',      $dev ],
);
foreach my $row (@settings) {
	&subs::db_insert('settings', {
		app => $row->[0], setting => $row->[1], value => $row->[2], device => $row->[3],
		timestamp => $now, server_time => $now, uuid => 'row-' . $row->[1],
	});
}

my $settings_fill = &subs::backfills()->{'secret_settings_sealed_v1'};
ok($settings_fill, 'the settings backfill is registered');
is($settings_fill->(), 1, 'it seals the plain settings');

foreach my $row (@settings) {
	my $stored = $db->query("select value from settings where uuid = ?", 'row-' . $row->[1])->hashes->[0]->{'value'};
	like($stored, qr/^JS1:/, $row->[1] . ' is sealed');
	is(&subs::secret_open($stored), $row->[2], $row->[1] . ' still opens to its plain value');
}

is($settings_fill->(), 1, 'a second pass is harmless');
my $already = $db->query("select value from settings where setting = 'sco_token'")->hashes->[0]->{'value'};
is($db->query("select value from settings where setting = 'sco_token'")->hashes->[0]->{'value'}, $already,
	'an already-sealed setting is not re-wrapped');

# --- the readers ---------------------------------------------------------
is(&subs::weather_pws_api_key(), 'abc123', 'the weather reader opens its own key');
is(&subs::secret_setting_read('__president', 'map_key_mapbox'), 'pk.test',
	'the map reader opens its own key');

# --- the peer cookie backfill -------------------------------------------
my $jar_text = '[{"name":"president","value":"sid","domain":"127.0.0.1","path":"/"}]';
&subs::db_insert('remote_machines', { uuid => 'peer-1', signatorial => 'sig-1', cookie => $jar_text });
my $cookie_fill = &subs::backfills()->{'remote_cookie_sealed_v1'};
ok($cookie_fill, 'the peer-cookie backfill is registered');
is($cookie_fill->(), 1, 'it seals a plain cookie jar');
my $cookie = $db->query("select cookie from remote_machines where uuid = 'peer-1'")->hashes->[0]->{'cookie'};
like($cookie, qr/^JS1:/, 'the stored cookie is sealed');
my $jar = decode_json(&subs::secret_open($cookie));
is($jar->[0]->{'value'}, 'sid', 'and opens to the same jar');
is($cookie_fill->(), 1, 'a second pass is harmless');
is($db->query("select cookie from remote_machines where uuid = 'peer-1'")->hashes->[0]->{'cookie'}, $cookie,
	'an already-sealed cookie is not re-wrapped');

# --- a machine with no key defers, then seals once it has one ------------
{
	no warnings 'redefine';
	*subs::suds_grabber = sub { return '' };
}
&subs::db_insert('settings', {
	app => 'weather', setting => 'pws_api_key', value => 'late-key', device => $dev,
	timestamp => $now + 1, server_time => $now + 1, uuid => 'row-late',
});
is($settings_fill->(), 0, 'with no key the settings backfill waits for a later pass');
is($db->query("select value from settings where uuid = 'row-late'")->hashes->[0]->{'value'}, 'late-key',
	'and the plain row is left intact');
&subs::db_insert('remote_machines', { uuid => 'peer-2', signatorial => 'sig-2', cookie => '[]' });
is($cookie_fill->(), 0, 'the cookie backfill waits too');
is($db->query("select cookie from remote_machines where uuid = 'peer-2'")->hashes->[0]->{'cookie'}, '[]',
	'and leaves its row intact');
{
	no warnings 'redefine';
	*subs::suds_grabber = sub { return $KEY };
}
is($settings_fill->(), 1, 'once the key is back the waiting settings are sealed');
like($db->query("select value from settings where uuid = 'row-late'")->hashes->[0]->{'value'}, qr/^JS1:/,
	'the late setting is sealed');
is($cookie_fill->(), 1, 'and the waiting cookies are sealed');
like($db->query("select cookie from remote_machines where uuid = 'peer-2'")->hashes->[0]->{'cookie'}, qr/^JS1:/,
	'the late cookie is sealed');

# --- the wiring ----------------------------------------------------------
foreach my $spec (
	[ 'perl/President.pl', qr/secret_seal\(\$sco_token\)/ ],
	[ 'perl/President.pl', qr/secret_open\(\$sco_token\)/ ],
	[ 'lib/JawnOS/Sco/Client.pm', qr/secret_open\(\$value\)/ ],
	[ 'lib/JawnOS/Manager/Part31.pm', qr/secret_open\(\$v\)/ ],
	[ 'lib/JawnOS/Manager/Part31.pm', qr/secret_seal\(\$s\{'webhook_token'\}\)/ ],
	[ 'lib/JawnOS/Controller/manager_misc12.pm', qr/secret_seal\(\$set\{\$k\}\)/ ],
	[ 'lib/JawnOS/Controller/manager_configure4.pm', qr/secret_seal\(\$value\) if \$setting =~ \/\^map_key_/ ],
	[ 'lib/JawnOS/Manager/Part11.pm', qr/cookie => &subs::secret_seal\(\$cookies\)/ ],
	[ 'lib/JawnOS/Domain/Archive.pm', qr/secret_open\(\$rm->\{'cookie'\}\)/ ],
	[ 'lib/JawnOS/Domain/Remote.pm', qr/secret_open\(\$rm->\{'cookie'\}\)/ ],
	[ 'lib/JawnOS/Domain/Git.pm', qr/secret_open\(\$rm->\{'cookie'\}/ ],
	[ 'lib/JawnOS/Controller/manager_device.pm', qr/secret_open\(\$rm->\{'cookie'\}/ ],
	[ 'templates/travel/travel.html.ep', qr/secret_setting_read\('__president', 'map_key_'/ ],
	[ 'templates/configure/map_setting_list.html.ep', qr/secret_setting_read\('__president', 'map_key_'/ ],
) {
	my ($path, $re) = @{$spec};
	like(read_file("$root/$path"), $re, "$path seals/opens its own value");
}

done_testing();
