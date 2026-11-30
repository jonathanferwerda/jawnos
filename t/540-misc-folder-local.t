# tests-for: lib/JawnOS/Domain/File.pm lib/JawnOS/Domain/Name.pm lib/JawnOS/Domain/Misc.pm lib/JawnOS/Domain/Backup.pm lib/JawnOS/Domain/Accounting.pm lib/JawnOS/Domain/Archive.pm lib/JawnOS/Manager/Part17.pm perl/Music/05_library_and_queue.pl
# covers:    a misc folder setting (photo_location and the rest) is this
#            machine's own. A peer snapshot carrying a phone's /sdcard path must
#            not replace the local ~/Pictures, and a reader on a desktop must
#            fall back to the conventional folder instead of using a path the
#            platform cannot have. The durable digest never counts these rows,
#            and the migration repairs only a clearly foreign path.
#
# Everything here writes to throwaway SQLite files this test creates; the live
# database is never touched.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempdir tempfile);
use Mojo::SQLite;

# A desktop host for the whole file: the Android shared-store path must be
# refused here. The real detector is memoised, so pin it.
local $subs::folder_host_android = 0;

my $machine = 'aaaabbbbccccddddeeeeffff00001111';
local *subs::signatorial_designer = sub { $machine };
local *subs::device_setter = sub { 'computer' };

# ------------------------------------------------------------------ the helpers
is(&subs::folder_location_setting('photo_location'), 'photo', 'a folder setting names its type');
is(&subs::folder_location_setting('scan_location'), 'scan', 'scan is a folder setting too');
is(&subs::folder_location_setting('max_files'), '', 'an ordinary setting is not a folder');
is(&subs::folder_location_default('photo_location'), '~/Pictures', 'photo falls back to Pictures');
is(&subs::folder_location_default('music_location'), '~/Music', 'music to Music');
is(&subs::folder_location_default('video_location'), '~/Videos', 'video to Videos');
is(&subs::folder_location_default('rec_location'), '~/Recordings', 'recordings to Recordings');
is(&subs::folder_location_default('document_location'), '~/Documents', 'documents to Documents');
is(&subs::folder_location_default('download_location'), '~/Downloads', 'downloads to Downloads');

ok(&subs::folder_location_foreign('/sdcard/DCIM'), 'an /sdcard path is an Android path');
ok(&subs::folder_location_foreign('/storage/emulated/0/DCIM'), 'so is the emulated store');
ok(!&subs::folder_location_foreign('~/Pictures'), 'a home path is not');
ok(!&subs::folder_location_foreign('/mnt/archive/Pictures'), 'nor a mounted drive path');

# A configured folder this desktop can use is kept exactly as it was.
my $real = tempdir(CLEANUP => 1);
is(&subs::folder_location('document_location', $real), $real,
	'a real configured folder is untouched');
is(&subs::folder_location('photo_location', '~/Pictures'), '~/Pictures',
	'a conventional home folder is untouched');

# A desktop refuses the phone's path and names its own conventional folder.
is(&subs::folder_location('photo_location', '/sdcard/DCIM'), '~/Pictures',
	'a desktop does not use an Android photo folder');
is(&subs::folder_location('music_location', '/sdcard/Music'), '~/Music',
	'nor an Android music folder');
is(&subs::folder_location('video_location', '/storage/emulated/0/DCIM'), '~/Videos',
	'nor an emulated video folder');
is(&subs::folder_location('rec_location', '/sdcard/Recordings'), '~/Recordings',
	'nor an Android recording folder');

# A folder whose parent cannot be made is also unusable: here a regular file
# stands where a directory would need to be.
my ($tfh, $tfile) = tempfile('jawnos-folder-file-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $tfh;
my $below_file = $tfile . '/Pictures';
ok(!&subs::folder_location_creatable($below_file), 'a folder below a file cannot be made');
is(&subs::folder_location('photo_location', $below_file), '~/Pictures',
	'and the reader falls back to the local folder');
unlink $tfile;

# Empty stays empty, so a caller that names its own fallback keeps doing so.
is(&subs::folder_location('photo_location', ''), '', 'a blank folder stays blank');
ok(!defined &subs::folder_location('photo_location', undef), 'and an unset one stays unset');
is(&subs::folder_location('max_files', '/sdcard'), '/sdcard',
	'a non-folder setting is never rewritten');

# -------------------------------------------------------------- a scratch DB
my ($fh, $dbfile) = tempfile('jawnos-misc-folder-XXXXXX', TMPDIR => 1, UNLINK => 1);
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

require JawnOS::Manager::Part17;

sub get_setting {
	my ($app, $setting, $device) = @_;
	my $rows = $db->query('select value, server_time from settings where app = ? and setting = ? and device = ? order by id',
		$app, $setting, $device)->hashes;
	return $rows->[-1];
}

# ------------------------------------------------- a peer snapshot is refused
# The local laptop holds ~/Pictures. A phone snapshot carries /sdcard/DCIM under
# the shared device class and a newer stamp. The merge must keep the local row.
&subs::setting_setter({ app => 'misc', setting => 'photo_location', value => '~/Pictures',
	device => 'computer', server_time => '1000' });
my $peer = {
	app => 'misc', setting => 'photo_location', value => '/sdcard/DCIM',
	device => 'computer', server_time => '2000', timestamp => '2000', uuid => 'peer-photo',
};
my $served = 0;
my $next = sub { return $served++ ? undef : $peer; };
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
Manager::merge_table_rows($ctx, 'settings', $next, 1, 1, 1);
is(get_setting('misc', 'photo_location', 'computer')->{'value'}, '~/Pictures',
	'a peer snapshot does not overwrite the local photo folder');

# A peer row carrying a perfectly usable but different folder is still not
# adopted: the folder is local to the machine, not a shared choice.
my $other = { %{$peer}, value => '~/SomeoneElsesPictures', server_time => '3000', uuid => 'peer-other' };
$served = 0;
$peer = $other;
Manager::merge_table_rows($ctx, 'settings', sub { return $served++ ? undef : $peer }, 1, 1, 1);
is(get_setting('misc', 'photo_location', 'computer')->{'value'}, '~/Pictures',
	'no peer folder is adopted, even a usable one');

# ------------------------------------------------------- the reader falls back
# Simulate the restored laptop row: the class row itself holds the phone path.
&subs::setting_setter({ app => 'misc', setting => 'photo_location', value => '/sdcard/DCIM',
	device => 'computer', server_time => '4000' });

is(&subs::misc_machine_setting('photo_location'), '~/Pictures',
	'the machine reader refuses the Android path and names the local default');
is(&subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => 'computer' }),
	'~/Pictures', 'setting_grabber refuses it too, so crest and gallery fall back');

# The merged map the Configure panel reads does not adopt it onto the machine
# row either.
my $map = &subs::misc_setting_list();
is($map->{$machine}->{'photo_location'}, '~/Pictures',
	'the signatorial row inherits the default, not the unusable class path');

# A valid configured folder keeps today's behaviour on every reader.
&subs::setting_setter({ app => 'misc', setting => 'photo_location', value => $real,
	device => 'computer', server_time => '5000' });
is(&subs::misc_machine_setting('photo_location'), $real,
	'a real configured folder is used as before');
is(&subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => 'computer' }),
	$real, 'and setting_grabber returns it unchanged');

# ------------------------------------------------------------ the digest quiet
# A folder row on the house row still must not start a pull.
$db->query('delete from settings');
$db->query('insert into settings (app, setting, value, device, server_time) values (?,?,?,?,?)',
	'misc', 'photo_location', '/sdcard/DCIM', 'all', '6000');
	$db->query('insert into settings (app, setting, value, device, server_time) values (?,?,?,?,?)',
	'notes', 'theme', 'dark', 'computer', '6000');
my $where = &subs::durable_settings_where();
my $count = $db->query("select count(*) as c from settings where $where")->hash->{'c'} + 0;
is($count, 1, 'a misc folder row is not a sync trigger, the ordinary setting is');

# --------------------------------------------------------------- the migration
# A row already wearing a foreign path is repaired once; an unreachable-but-real
# configured path (an unmounted drive) is left for the reader to fall back on.
&subs::setting_setter({ app => 'misc', setting => 'photo_location', value => '/sdcard/DCIM',
	device => 'computer', server_time => '7000' });
&subs::setting_setter({ app => 'misc', setting => 'document_location', value => $below_file,
	device => 'computer', server_time => '7000' });
my $backfill = &subs::backfills()->{'misc_folders_local'};
ok($backfill, 'the misc folder migration is registered');
$backfill->();
is(get_setting('misc', 'photo_location', 'computer')->{'value'}, '~/Pictures',
	'the migration resets a foreign Android path to the local default');
is(get_setting('misc', 'document_location', 'computer')->{'value'}, $below_file,
	'and leaves a path that is merely unreachable alone');

done_testing();
