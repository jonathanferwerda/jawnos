# tests-for: lib/JawnOS/Domain/Generate.pm lib/JawnOS/Domain/Name.pm
# covers:    log_writer, settings_grabber and setting_setter must not recurse
#            without bound when the settings read has no uuid row and the uuid
#            write cannot see the database (the fork child case that grew test
#            children to GBs on the dev box, 2026-12-25).
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

&subs::preload('log_writer');
&subs::preload('settings_grabber');
&subs::preload('setting_setter');

$subs::say_quiet = 1;
local *Websocket::send = sub { return 1 };

# Count re-entry instead of letting a regressed logger eat memory: the depth cap
# is the safe failure, the call comes back.
my $grabs = 0;
my $grabs_real = \&subs::settings_grabber;
local *subs::settings_grabber = sub {
	die "settings_grabber re-entered itself\n" if ++$grabs > 8;
	return $grabs_real->(@_);
};
my $logs = 0;
my $log_real = \&subs::log_writer;
local *subs::log_writer = sub {
	die "log_writer re-entered itself\n" if ++$logs > 8;
	return $log_real->(@_);
};

# The uuid read has no database to answer it (a forked test child whose store
# is gone): setting_setter logs that fact, and the log write asks settings_grabber
# for the terminal row, which asks setting_setter for a uuid again.
{
	no warnings 'redefine';
	local *subs::db_select = sub { return undef };
	local *subs::db_select_simple = sub { return undef };
	local *subs::db_raw = sub { return [] };
	local *subs::db_insert = sub { return undef };
	local *subs::db_query = sub { return undef };
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	my $ok = eval { &subs::log_writer('no database reachable'); 1 };
	my $err = $@;
	ok($ok, 'a log write with no database returns instead of recursing') or diag $err;
	cmp_ok($logs, '<=', 3, 'log_writer is not re-entered by its own settings read');
	cmp_ok($grabs, '<=', 3, 'settings_grabber is not re-entered by its own uuid write');
}

ok(1, 'the real database path is not exercised here');
done_testing();
