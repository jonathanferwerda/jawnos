# tests-for: lib/JawnOS/Manager/Part17.pm lib/JawnOS/Domain/Backup.pm
# covers:    the `junderground` handle is this house's switch identity, not a
#            shared setting. A peer of another house (same device class, a
#            different handle) must never replace it on merge, and the row must
#            not start a sync pull. An ordinary setting still merges, and the
#            rest of the durable WHERE is unchanged.
#
# Everything here writes to a throwaway SQLite file; the live database is never
# touched.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use Mojo::SQLite;

# The merge reads the machine's device class and signatorial; pin both.
local *subs::signatorial_designer = sub { 'test-signatorial' };
local *subs::device_setter = sub { 'computer' };

my ($fh, $dbfile) = tempfile('jawnos-junderground-handle-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text, seed text)');
$db->query('create table cache (app text, context text, subcontext text, data text, '
	. 'device text, timestamp text, server_time text, uuid text, ost text)');
$db->query('create table remote_machines (uuid text, signatorial text, deletions text, server_time text, ost text)');
$db->query('create table sync_log (id integer primary key autoincrement, '
	. 'server_time text, signatorial text, tbl text, app text, uuid text, '
	. 'scope text, additional text, ost text)');
$db->query('create table notes (uuid text, app text, text text, timestamp text, '
	. 'server_time text, ost text)');
$db->query('create table appointments (uuid text, app text, timestamp text, '
	. 'server_time text, ost text)');
$db->query('create table continent (uuid text, app text, timestamp text, '
	. 'server_time text, ost text)');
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
$subs::sync_table_cache = undef;
@gb::protected = qw/me misc __president config/;

require JawnOS::Manager::Part17;

sub insert_setting {
	my ($app, $setting, $value, $device, $server_time) = @_;
	$db->query('insert into settings (app, setting, value, device, server_time, seed) '
		. 'values (?,?,?,?,?,?)', $app, $setting, $value, $device, $server_time, 'no');
}

sub setting_value {
	my ($app, $setting, $device) = @_;
	my $rows = $db->query('select value from settings where app = ? and setting = ? and device = ? order by id',
		$app, $setting, $device)->hashes;
	return $rows->[-1]->{'value'};
}

# One peer row through the same merge the sync uses.
sub merge_settings_row {
	my ($row) = @_;
	my $served = 0;
	my $next = sub { return $served++ ? undef : $row; };
	my $ctx = {
		configuration      => {},
		misc_settings      => {},
		device             => 'computer',
		deletions          => [],
		universal_settings => {},
		updateables        => [],
		sync_job           => undef,
		auuid              => 'test-auuid',
		colour             => '#000000',
	};
	return Manager::merge_table_rows($ctx, 'settings', $next, 1, 1, 1);
}

# ------------------------------------------------- the peer handle is refused
insert_setting('junderground', 'handle', 'dev', 'computer', '1000');
merge_settings_row({
	app => 'junderground', setting => 'handle', value => 'otherhouse',
	device => 'computer', server_time => '2000', timestamp => '2000', uuid => 'peer-handle',
});
is(setting_value('junderground', 'handle', 'computer'), 'dev',
	'a peer house handle does not replace this house handle');

# A house row (`device = 'all'`) is the other house's too; it must not land
# under our class either.
merge_settings_row({
	app => 'junderground', setting => 'handle', value => 'otherhouse',
	device => 'all', server_time => '3000', timestamp => '3000', uuid => 'peer-handle-house',
});
is(setting_value('junderground', 'handle', 'computer'), 'dev',
	'a house-wide peer handle is refused as well');

# ------------------------------------------------- ordinary settings still merge
insert_setting('notes', 'house_theme', 'light', 'computer', '1000');
merge_settings_row({
	app => 'notes', setting => 'house_theme', value => 'dark',
	device => 'computer', server_time => '2000', timestamp => '2000', uuid => 'peer-theme',
});
is(setting_value('notes', 'house_theme', 'computer'), 'dark',
	'an ordinary setting still merges from a peer');

# ------------------------------------------------------- the digest stays quiet
$db->query('delete from settings');
insert_setting('junderground', 'handle', 'dev', 'computer', '4000');
insert_setting('junderground', 'handle', 'otherhouse', 'all', '4000');
insert_setting('notes', 'house_theme', 'dark', 'computer', '4000');
my $where = &subs::durable_settings_where();
like($where, qr/not \(app = 'junderground' and setting = 'handle'\)/,
	'the durable WHERE names the handle exclusion');
is($db->query("select count(*) as c from settings where $where")->hash->{'c'} + 0, 1,
	'the handle rows are not sync triggers, the ordinary setting is');
like($where, qr/device = 'all'/, 'the rest of the durable WHERE is intact');

done_testing();
