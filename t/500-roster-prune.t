# tests-for: lib/JawnOS/Controller/manager_configure2.pm
# covers:    forgetting a stale remote machine leaves the house's single-row
#            tombstone before the row goes, so a peer that still holds the
#            roster row cannot hand it back on the next pull. Every bare delete
#            had exactly that outcome: the stale entry returned.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require 'JawnOS/Controller/manager_configure2.pm';

package RosterProbe;
sub new {
	my ($class, %p) = @_;
	return bless { params => \%p, rendered => undef }, $class;
}
sub param { my ($s, $k) = @_; return $s->{'params'}->{$k} }
sub render {
	my ($s, %o) = @_;
	$s->{'rendered'} = $o{'text'};
	return $s;
}

package RosterRows;
sub new { my ($class, @rows) = @_; return bless { rows => \@rows }, $class }
sub hashes { return $_[0]->{'rows'} }

package main;

# The roster's disconnect/forget button posts here with the row's signatorial.
# A stale row may carry an empty one, which is why the route deletes by the
# parameter it was given rather than by a name it makes up.
{
	my (@deleted, @registered);
	no warnings 'redefine';
	local *subs::db_select = sub {
		return RosterRows->new(
			{ uuid => 'staleroom', signatorial => '', server_time => '4242' },
		);
	};
	local *subs::db_delete = sub { push @deleted, [@_]; return 1 };
	local *Manager::deletion_registration = sub { push @registered, $_[0]; return 1 };
	my $c = RosterProbe->new(ip => '192.168.1.149', signatorial => '');
	Manager::action_11684($c);

	is($c->{'rendered'}, 'ok', 'forgetting a stale row still answers ok');
	is(scalar @registered, 1, 'exactly one tombstone is registered for the row');
	is($registered[0]->{'table'}, 'remote_machines', 'the tombstone names the roster');
	is($registered[0]->{'uuid'}, 'staleroom', 'and the row it removes');
	is($registered[0]->{'scope'}, 'single', 'as a whole-row deletion');
	is($registered[0]->{'server_time'}, '4242', 'stamped with the row it removes');

	is(scalar @deleted, 1, 'the row is deleted as before');
	is($deleted[0]->[0], 'remote_machines', 'from the roster');
	is_deeply($deleted[0]->[1], { signatorial => '' }, 'by the signatorial the caller named');
}

# A row without a uuid cannot be tombstoned; it is still deleted, and the route
# must not register an empty tombstone that would match nothing.
{
	my (@deleted, @registered);
	no warnings 'redefine';
	local *subs::db_select = sub {
		return RosterRows->new({ signatorial => 'legacy', server_time => '99' });
	};
	local *subs::db_delete = sub { push @deleted, [@_]; return 1 };
	local *Manager::deletion_registration = sub { push @registered, $_[0]; return 1 };
	my $c = RosterProbe->new(signatorial => 'legacy');
	Manager::action_11684($c);
	is(scalar @registered, 0, 'a row with no uuid registers no tombstone');
	is(scalar @deleted, 1, 'but is still removed');
	is($deleted[0]->[1]->{'signatorial'}, 'legacy', 'by its own signatorial');
}

done_testing();
