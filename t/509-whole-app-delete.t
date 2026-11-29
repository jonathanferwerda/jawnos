# tests-for: lib/JawnOS/Manager/Part32.pm lib/JawnOS/Controller/manager_misc12.pm
# covers:    A whole-app delete removes every record without forking the
#            budget/centre-view render. That fork ends in window_maker, which
#            re-seeds an app whose uuid is missing - one fork per deleted record
#            put the app's default settings back after the route had removed
#            them, so a Delete app never actually stayed deleted.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require(root() . '/lib/JawnOS/Manager/Part32.pm');

package FakeRows;
sub new {
	my ($class, $hashes) = @_;
	return bless { hashes => $hashes || [] }, $class;
}
sub hashes { $_[0]->{'hashes'} }
sub rows   { $_[0]->{'hashes'} }

package main;

my $NOW = 1_800_000_000_000;
my @calls;

# The smallest world delete_app asks for: every helper is a local stub that
# records what ran, so the assertion is about the fork, not about SQLite.
sub run_delete {
	my ($silent, $forget) = @_;
	@calls = ();
	local *subs::rightNow = sub { $NOW };
	local *subs::db_select = sub {
		my ($table, $cols, $where) = @_;
		return FakeRows->new([
			{ app => 'testapp', uuid => 'u1', server_time => $NOW, type => 'stop', source => 'press' }
		]) if $where && defined $where->{'uuid'};
		return FakeRows->new([]);
	};
	local *subs::db_update = sub { push @calls, 'update'; return 1 };
	local *subs::db_delete = sub { push @calls, 'delete'; return 1 };
	local *subs::db_query  = sub { push @calls, 'query';  return FakeRows->new([ { n => 1 } ]) };
	local *subs::vacuum    = sub { push @calls, 'vacuum'; return 1 };
	local *subs::log_writer = sub { return 1 };
	local *subs::source_model_option_remove = sub { return 1 };
	local *subs::appt_header_printer = sub { push @calls, 'header'; return 1 };
	local *subs::subprocessor = sub { push @calls, 'subprocessor'; return 1 };
	local *Manager::invoice_payment_deleter = sub { return 1 };
	local *Manager::embedded_app_deleter = sub { return 1 };
	local *Manager::delete_file = sub { return 1 };
	local *Manager::deletion_registration = sub { return 1 };
	local *Manager::budget_runner = sub { push @calls, 'budget'; return 1 };
	local *Websocket::send = sub { return 1 };
	local *Websocket::console_command = sub { return {} };
	&Manager::delete_app('testapp', 'u1', $NOW, 'test', $silent, $forget);
}

run_delete(1, 1);
ok(!grep { $_ eq 'budget' } @calls, 'a whole-app delete does not fork the budget runner');
ok(grep { $_ eq 'delete' } @calls, 'but it still removes the row');
ok(!grep { $_ eq 'header' } @calls, 'and it does not redraw the window');

run_delete(1, 0);
ok(grep { $_ eq 'budget' } @calls, 'a silent record delete still refreshes the budget');

run_delete(0, 0);
ok(grep { $_ eq 'header' } @calls, 'an ordinary delete still sends the header');

done_testing();
