# tests-for: lib/JawnOS/Manager/Part18.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Controller/manager_budget.pm lib/JawnOS/Routes/manager_budget.pm templates/budget/statement.html.ep templates/budget_reconcile.html.ep public/js/manager/budget/01_reconcile_payables.js public/js/manager/budget.js perl/help/topics_people.pl
# covers:    the share inbox lists safe pending files newest first, resolves only
#            basenames inside the inbox, deletes by id, and imports a staged CSV
#            through the statement parser into the reconcile review with its
#            share_id; Reconcile and Mark reviewed remove the file only after
#            success, and the page/JS wiring for the shared-files area exists.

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

# A throwaway database for the reconcile review. The live database is never
# touched; the controller and helpers run their real queries against this one.
my ($fh, $dbfile) = tempfile('jawnos-share-inbox-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, app_uuid text, account text, '
	. 'movement text, type text, amount real, total real, timestamp text, server_time text, '
	. 'ost text, source text, source_uuid text, item text, vendor text, currency text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, '
	. 'app text, project text, item text, model text, quantity real, unit text, amount real, '
	. 'tax real, aux real, total real, duration text, vendor text, manufacturer text, '
	. 'currency text, notes text, state text, warranty text, place text, data text, '
	. 'app_uuid text, source_uuid text, timestamp text, server_time text, ost text)');
$db->query('create table settings (app text, setting text, value text, device text, '
	. 'subsetting text, server_time text, uuid text, ost text, seed text, browser_tab_id text, '
	. 'timestamp text, id integer)');
$db->query('create table cache (app text, device text, context text, subcontext text, data text, uuid text, warranty text)');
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
require 'JawnOS/Controller/manager_budget.pm';

# A temp home so the inbox is this test's own folder.
my $home = tempdir('jawnos-share-home-XXXXXX', TMPDIR => 1, CLEANUP => 1);
local $subs::home_dir = $home;
my $inbox = "$home/.jawn/share_inbox";
mkdir "$home/.jawn";
mkdir $inbox or die "cannot make share inbox: $!";

# --- listing ---------------------------------------------------------------
write_file("$inbox/1765900000300-Older.pdf", 'pdf');
write_file("$inbox/1765900000100-Newer.csv", "a,b,c\n");
write_file("$inbox/1765900000200-clip.mp4", 'video');
write_file("$inbox/.hidden.csv", 'hidden');
write_file("$inbox/notes.bin", 'bin');
mkdir "$inbox/folder.csv";
my $outside = "$home/outside.csv";
write_file($outside, 'outside');
symlink($outside, "$inbox/1765900000400-link.csv") or die "cannot make symlink: $!";
utime(1000, 1000, "$inbox/1765900000300-Older.pdf");
utime(3000, 3000, "$inbox/1765900000100-Newer.csv");
utime(2000, 2000, "$inbox/1765900000200-clip.mp4");

is(Manager::budget_share_dir(), $inbox, 'the inbox is ~/.jawn/share_inbox');
my $files = Manager::budget_share_files();
is(scalar @{$files}, 3, 'the list has the three safe pending files only');
is($files->[0]->{'id'}, '1765900000100-Newer.csv', 'the newest file is first');
is($files->[0]->{'name'}, 'Newer.csv', 'the display name drops the staging prefix');
is($files->[0]->{'kind'}, 'statement', 'a csv is a statement');
is($files->[0]->{'mtime'}, 3000 * 1000, 'the mtime is in milliseconds');
ok($files->[0]->{'size'} > 0, 'the size is carried');
is($files->[1]->{'id'}, '1765900000200-clip.mp4', 'the video is next');
is($files->[1]->{'kind'}, 'video', 'a video extension is a recording');
is($files->[2]->{'id'}, '1765900000300-Older.pdf', 'the oldest statement is last');
is($files->[2]->{'kind'}, 'statement', 'a pdf is a statement');
is(scalar @{ Manager::budget_share_files(1) }, 1, 'the listing honours a bound');
is(Manager::budget_share_kind('x.MP4'), 'video', 'video extensions are case-insensitive');
is(Manager::budget_share_kind('x.pdf'), 'statement', 'pdf is a statement');
is(Manager::budget_share_kind('x.bin'), undef, 'an unknown extension is not offered');

# --- path safety and delete ------------------------------------------------
is(Manager::budget_share_path('1765900000100-Newer.csv'), "$inbox/1765900000100-Newer.csv",
	'a basename resolves inside the inbox');
is(Manager::budget_share_path('../outside.csv'), undef, 'a parent step is refused');
is(Manager::budget_share_path('sub/1765900000100-Newer.csv'), undef, 'a slash is refused');
is(Manager::budget_share_path('/etc/passwd'), undef, 'an absolute path is refused');
is(Manager::budget_share_path('..'), undef, 'a dot-dot name is refused');
is(Manager::budget_share_path('.hidden.csv'), undef, 'a hidden name is refused');
is(Manager::budget_share_path('1765900000400-link.csv'), undef, 'a symlink is refused');
is(Manager::budget_share_path('missing.csv'), undef, 'a missing file is refused');
is(Manager::budget_share_delete('../outside.csv'), 0, 'delete refuses a path outside the inbox');
ok(-e $outside, 'and the outside file is untouched');
is(Manager::budget_share_delete('1765900000300-Older.pdf'), 1, 'a staged file is deleted by id');
ok(!-e "$inbox/1765900000300-Older.pdf", 'and is gone');
is(Manager::budget_share_delete('1765900000300-Older.pdf'), 0, 'deleting it again finds nothing');

# --- controllers -----------------------------------------------------------
{
	package ShareTestController;
	sub new { my ($class, %args) = @_; return bless { param => ($args{'param'} || {}), rendered => undef, template_args => undef }, $class }
	sub param { my ($self, $key) = @_; return $self->{'param'}->{$key}; }
	sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1; }
	sub render_to_string { my ($self, %args) = @_; $self->{'template_args'} = \%args; return '<div class="budget_reconcile_result"></div>'; }
}

my $pending_c = ShareTestController->new();
Manager::action_40002($pending_c);
my $pending = $pending_c->{'rendered'};
is($pending->{'ok'}, 1, 'share_pending answers ok');
ok(ref $pending->{'files'} eq 'ARRAY', 'and a files list');

my $id = '1765900000100-shared.csv';
write_file("$inbox/$id", "Date,Description,Amount\n2026-12-02,COFFEE SHOP,-5.00\n");
my $import_c = ShareTestController->new(param => {
	id => $id, account => 'libro_chequing', date_order => 'mdy',
});
Manager::action_40003($import_c);
my $json = $import_c->{'rendered'};
ok(!$json->{'error'}, 'share_import parses the staged CSV');
is($json->{'share_id'}, $id, 'the review carries the share_id');
is($json->{'account'}, 'libro_chequing', 'and the chosen account');
is($json->{'lines'}, 1, 'and the parsed line count');
is($json->{'filename'}, 'shared.csv', 'and the display filename');
is($import_c->{'template_args'}->{'share_id'}, $id, 'the template receives share_id');
ok(!defined $import_c->{'template_args'}->{'watch_key'}, 'without a watch key');
is($json->{'html'}, '<div class="budget_reconcile_result"></div>', 'and the reconcile preview HTML');
ok(-e "$inbox/$id", 'the staged file stays until Reconcile or Mark reviewed');

my $no_account_c = ShareTestController->new(param => { id => $id, account => '' });
Manager::action_40003($no_account_c);
like($no_account_c->{'rendered'}->{'error'}, qr/Choose an account first/, 'share_import asks for an account first');
my $bad_path_c = ShareTestController->new(param => { id => '../outside.csv', account => 'libro_chequing' });
Manager::action_40003($bad_path_c);
like($bad_path_c->{'rendered'}->{'error'}, qr/no longer waiting/, 'share_import refuses a path outside the inbox');
my $missing_c = ShareTestController->new(param => { id => 'missing.csv', account => 'libro_chequing' });
Manager::action_40003($missing_c);
like($missing_c->{'rendered'}->{'error'}, qr/no longer waiting/, 'share_import refuses a missing file');

# --- reconcile removes only after success ----------------------------------
my $reconcile_id = '1765900000700-reconcile.csv';
write_file("$inbox/$reconcile_id", "Date,Description,Amount\n2026-12-02,COFFEE SHOP,-5.00\n");
{
	local *Manager::budget_reconcile_apply = sub { return { error => 'failed' } };
	Manager::action_22088(ShareTestController->new(param => {
		account => 'libro_chequing', share_id => $reconcile_id, lines => '[]',
	}));
}
ok(-e "$inbox/$reconcile_id", 'a failed reconcile leaves the staged file');
{
	local *Manager::budget_reconcile_apply = sub { return { recorded => 0, anchored => 0, balance => 0 } };
	Manager::action_22088(ShareTestController->new(param => {
		account => 'libro_chequing', share_id => $reconcile_id, lines => '[]',
	}));
}
ok(!-e "$inbox/$reconcile_id", 'a successful reconcile deletes the staged file');

# --- mark reviewed removes the staged file ---------------------------------
my $mark_id = '1765900000800-mark.pdf';
write_file("$inbox/$mark_id", 'pdf');
my $mark_c = ShareTestController->new(param => { share_id => $mark_id });
Manager::action_22125($mark_c);
is($mark_c->{'rendered'}->{'ok'}, 1, 'mark reviewed accepts a share_id');
ok(!-e "$inbox/$mark_id", 'and deletes the staged file');
my $known_id = '1765900000850-watch.txt';
write_file("$inbox/$known_id", 'text');
my $seen_key;
{
	local *Manager::budget_watch_seen_add = sub { $seen_key = $_[0]; return 1; };
	my $watch_mark_c = ShareTestController->new(param => {
		watch_key => 'machine|root|file.mp4', share_id => '',
	});
	Manager::action_22125($watch_mark_c);
	is($watch_mark_c->{'rendered'}->{'ok'}, 1, 'mark reviewed still accepts a watch_key');
	is($seen_key, 'machine|root|file.mp4', 'and remembers the watch key');
}
ok(-e "$inbox/$known_id", 'a watch-key mark leaves the share inbox alone');
my $empty_mark_c = ShareTestController->new(param => {});
Manager::action_22125($empty_mark_c);
ok($empty_mark_c->{'rendered'}->{'error'}, 'mark reviewed with neither id is refused');

# --- wiring ----------------------------------------------------------------
like(source('lib/JawnOS/Routes/manager_budget.pm'), qr{/manager/budget/share_pending},
	'the share_pending route is registered');
like(source('lib/JawnOS/Routes/manager_budget.pm'), qr{/manager/budget/share_import},
	'the share_import route is registered');
like(source('lib/JawnOS/Controller/manager_budget.pm'), qr/bank_statement_parse\(\$filename, \$text, \$date_order\)/,
	'the import parses a statement with the existing parser');
like(source('lib/JawnOS/Controller/manager_budget.pm'), qr/bank_video_read\(\$bytes,\$filename\)/,
	'and reads a video with the existing video reader');
like(source('lib/JawnOS/Controller/manager_budget.pm'), qr/budget_share_delete\(\$share_id\)/,
	'the reconcile route deletes the staged file');
like(source('templates/budget/statement.html.ep'), qr/id="budget_share_area"/,
	'the reconcile page carries the shared files area');
like(source('templates/budget/statement.html.ep'), qr/id="budget_share_message"/,
	'and its message line');
like(source('templates/budget_reconcile.html.ep'), qr/id="budget_reconcile_apply"[^\n]*share_id=/,
	'the Reconcile button carries share_id');
like(source('templates/budget_reconcile.html.ep'), qr/id="budget_reconcile_mark"[^\n]*share_id=/,
	'and Mark reviewed carries share_id');
like(source('public/js/manager/budget/01_reconcile_payables.js'), qr{/manager/budget/share_pending},
	'the page loads the pending list');
like(source('public/js/manager/budget/01_reconcile_payables.js'), qr{/manager/budget/share_import},
	'and imports a shared file');
like(source('public/js/manager/budget/01_reconcile_payables.js'), qr/budgetShareLoad\(\)/,
	'and reloads the list after reconcile/mark');
like(source('public/js/manager/budget.js'), qr/budgetShareLoad/,
	'the budget window init loads the pending list');
like(source('perl/help/topics_people.pl'), qr/Shared files lists/,
	'the help topic describes shared files');

done_testing();
