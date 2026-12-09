# tests-for: lib/JawnOS/Domain/Key.pm lib/JawnOS/Domain/Generate.pm
# covers:    log_writer stores the log as a `settings` row, and db_insert logs a
#            refused insert through log_writer. A refused settings insert used to
#            re-enter that pair with no base case: the fixture's narrow settings
#            table grew the child without bound and wedged the landing queue
#            (2026-12). A refused settings write now returns to its caller.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojo::SQLite;

# preload first: the modules define the real subs when they load, and a local
# stub would be overwritten if the loader reached them later.
&subs::preload('log_writer');
&subs::preload('setting_setter');
&subs::preload('db_insert');

# A settings table that refuses the row setting_setter builds (it has none of
# timestamp/uuid/subsetting). That is the shape t/483-voice-funnel.t's fixture
# had when the queue wedged.
my $dbfile = "$JawnOSTest::SANDBOX/log-recursion.sqlite";
unlink $dbfile if -e $dbfile;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table settings (app text, setting text, value text, device text, server_time text)');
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

local *subs::settings_grabber = sub { return {} };
local *Websocket::send = sub { return 1 };

# Count the settings inserts the log write makes, and cap re-entry. A regressed
# logger recurses far faster than a timeout could interrupt and eats memory, so
# the cap is the safe failure: the fourth entry dies and the call comes back.
my $inserts = 0;
my $real_insert = \&subs::db_insert;
local *subs::db_insert = sub {
	$inserts++ if ($_[0] // '') eq 'settings';
	return $real_insert->(@_);
};
my $depth = 0;
my $real_log = \&subs::log_writer;
local *subs::log_writer = sub {
	die "log_writer re-entered itself\n" if ++$depth > 3;
	return $real_log->(@_);
};

my $ok = eval { &subs::log_writer('a line whose settings row is refused'); 1 };
my $err = $@;
ok($ok, 'a refused settings write returns instead of recursing') or diag $err;
cmp_ok($depth, '<=', 2, 'log_writer is not re-entered by its own settings write');
cmp_ok($inserts, '>', 0, 'the log write did reach the settings insert');

done_testing();
