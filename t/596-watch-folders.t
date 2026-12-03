# tests-for: lib/JawnOS/Manager/Part18.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Controller/manager_budget.pm lib/JawnOS/Routes/manager_budget.pm templates/budget/statement.html.ep templates/budget_watch.html.ep public/js/manager/budget/01_reconcile_payables.js perl/help/topics_people.pl
# covers:    the watch-folder list and its switches, the roots each kind means
#            on a desktop and on Android, which video names count, the local
#            scan and its seen filter, and the root/name check that keeps a
#            recording read inside a watched folder; the scan/import/read/toggle
#            routes and the press-only UI are wired

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile tempdir);
use File::Slurp qw(read_file write_file);
use Mojo::SQLite;

my $root = "$FindBin::Bin/..";
sub source { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

# A throwaway settings store, so the list and its seen filter run their real
# reads and writes.
my ($fh, $dbfile) = tempfile('jawnos-watch-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (app text, setting text, value text, device text, '
	. 'subsetting text, server_time text, uuid text, ost text, seed text, browser_tab_id text, '
	. 'timestamp text, id integer)');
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

require JawnOS::Manager::Part18;

# --- the list -------------------------------------------------------------
my $folders = Manager::budget_watch_folders();
is(scalar @{$folders}, 2, 'a fresh house watches Downloads and the screen-recording places');
is($folders->[0]->{'id'}, 'downloads', 'the first is Downloads');
is($folders->[0]->{'enabled'}, 1, 'and it is on');
is($folders->[1]->{'id'}, 'screen_recordings', 'the second is the camera / screen recordings');
is($folders->[1]->{'enabled'}, 1, 'and it is on');

$folders->[0]->{'enabled'} = 0;
Manager::budget_watch_save($folders);
my $fresh = Manager::budget_watch_folders();
is($fresh->[0]->{'enabled'}, 0, 'a folder switched off stays off');
is($fresh->[1]->{'enabled'}, 1, 'the other folder stays on');
is_deeply(Manager::budget_watch_kinds($fresh), [ 'screen_recordings' ],
	'only the enabled kind is scanned');

# --- the roots ------------------------------------------------------------
my $roots = Manager::budget_watch_roots('downloads', 'desktop');
ok((grep { $_->{'id'} eq 'downloads_home' } @{$roots}), 'a desktop watches its own Downloads');
ok(!(grep { $_->{'path'} eq '/sdcard/Download' } @{$roots}), 'and never an Android path');
$roots = Manager::budget_watch_roots('screen_recordings', 'android');
ok((grep { $_->{'path'} eq '/sdcard/DCIM/Screen recordings' } @{$roots}),
	'a phone watches DCIM/Screen recordings');
ok((grep { $_->{'path'} eq '/sdcard/DCIM/Camera' } @{$roots}),
	'and the Camera folder');
ok((grep { $_->{'path'} eq '/sdcard/Recordings' } @{$roots}),
	'and Recordings');
$roots = Manager::budget_watch_roots('screen_recordings', 'desktop');
is(scalar @{$roots}, 0, 'a desktop has no Camera / screen recordings folder');

# --- which names count ----------------------------------------------------
my $downloads = { id => 'downloads_home', label => 'Downloads', path => '/home/me/Downloads' };
ok(Manager::budget_watch_video_file('Screen_Recording_20261203_104501_KOHO.mp4', $downloads),
	'a screen recording in Downloads counts');
ok(!Manager::budget_watch_video_file('holiday.mp4', $downloads),
	'an ordinary video in Downloads does not');
my $screen = { id => 'dcim_screen', label => 'Screen recordings', path => '/sdcard/DCIM/Screen recordings' };
ok(Manager::budget_watch_video_file('holiday.mp4', $screen),
	'the dedicated screen-recording folder offers any video');
ok(!Manager::budget_watch_video_file('notes.txt', $screen), 'a text file is never offered');

# --- the scan and its seen filter -----------------------------------------
my $dir = tempdir('jawnos-watch-scan-XXXXXX', TMPDIR => 1, CLEANUP => 1);
write_file("$dir/Screen_Recording_20261203_104501_KOHO.mp4", 'x');
write_file("$dir/holiday.mp4", 'y');
my $scan_root = { id => 'test', label => 'Downloads', path => $dir };
my $files = Manager::budget_watch_scan_roots('self', [ $scan_root ], {});
is(scalar @{$files}, 1, 'the Downloads root lists only the screen recording');
is($files->[0]->{'name'}, 'Screen_Recording_20261203_104501_KOHO.mp4', 'with its name');
is($files->[0]->{'root_id'}, 'test', 'and the root it came from');
ok($files->[0]->{'size'} > 0, 'with its size');
ok($files->[0]->{'mtime'} > 0, 'and its time');
my $key = $files->[0]->{'key'};
my $seen = { $key => 1 };
is(scalar @{ Manager::budget_watch_scan_roots('self', [ $scan_root ], $seen) }, 0,
	'a file already imported is not offered again');
my $screen_root = { id => 'screen', label => 'Screen recordings', path => $dir };
is(scalar @{ Manager::budget_watch_scan_roots('self', [ $screen_root ], {}) }, 2,
	'the dedicated folder lists both videos');

# --- the root/name check --------------------------------------------------
my $path = Manager::budget_watch_path('test', 'Screen_Recording_20261203_104501_KOHO.mp4', [ $scan_root ]);
is($path, "$dir/Screen_Recording_20261203_104501_KOHO.mp4", 'a named file resolves inside its root');
is(Manager::budget_watch_path('test', '../outside.mp4', [ $scan_root ]), undef,
	'a name with a parent step is refused');
is(Manager::budget_watch_path('test', 'sub/missing.mp4', [ $scan_root ]), undef,
	'a name with a slash is refused');
is(Manager::budget_watch_path('test', 'missing.mp4', [ $scan_root ]), undef,
	'a missing file is refused');
is(Manager::budget_watch_path('other', 'Screen_Recording_20261203_104501_KOHO.mp4', [ $scan_root ]), undef,
	'another root id cannot name this folder');

# --- the seen list --------------------------------------------------------
my $added = Manager::budget_watch_seen_add($key);
is($added, 1, 'an imported file is remembered');
ok(Manager::budget_watch_seen_keys()->{$key}, 'and the next scan reads it');
is(Manager::budget_watch_seen_add($key), 0, 'a key is added once');

# --- the wiring -----------------------------------------------------------
my $routes = source('lib/JawnOS/Routes/manager_budget.pm');
like($routes, qr{/manager/budget/watch/scan}, 'the scan route exists');
like($routes, qr{/manager/budget/watch/import}, 'the import route exists');
like($routes, qr{/manager/budget/watch/read}, 'the peer read route exists');
like($routes, qr{/manager/budget/watch/toggle}, 'the switch route exists');
like($routes, qr{/manager/budget/watch/forget}, 'the show-imported route exists');
my $controller = source('lib/JawnOS/Controller/manager_budget.pm');
like($controller, qr/budget_watch_scan_house/, 'the scan fans out across the House');
like($controller, qr/relay_headless/, 'and asks a peer over the signed rail');
like($controller, qr{/manager/budget/watch/read}, 'a remote recording is read through its watch route');
like(source('templates/budget/statement.html.ep'), qr{id="budget_watch_scan"},
	'the reconcile page carries the scan button');
like(source('templates/budget_watch.html.ep'), qr{class="budget_watch_file"},
	'the found files are rows that can be imported');
like(source('templates/budget/statement.html.ep'), qr{id="budget_watch_forget"},
	'the page can show imported recordings again');
like(source('templates/budget_reconcile.html.ep'), qr/watch_key=/,
	'the review carries the watch key');
like(source('lib/JawnOS/Controller/manager_budget.pm'), qr/budget_watch_seen_add\(\$watch_key\)/,
	'and the key is remembered when Reconcile is pressed');
like(source('public/js/manager/budget/01_reconcile_payables.js'), qr{budget_watch_import},
	'the import waits for its own press');
like(source('perl/help/topics_people.pl'), qr/Watch folders shows/,
	'the guide names the watched places');

done_testing();
