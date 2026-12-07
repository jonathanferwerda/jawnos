# tests-for: lib/JawnOS/Controller/manager_misc7.pm
# covers:    The per-session Autostop switch is disseminated to the other
#            machines as soon as it is set, not left for the next sync pull.
#            The plate that stops a session may run on another machine, and a
#            stop written there from a copy that never saw the switch would be
#            newer and erase it on the way back. A session that is not open is
#            refused and never relayed.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

my $controller = root() . '/lib/JawnOS/Controller/manager_misc7.pm';
require $controller;

package AutostopRows;
sub new {
	my ($class, $rows) = @_;
	return bless { rows => $rows }, $class;
}
sub hashes { return $_[0]->{'rows'} }

package AutostopController;
sub new {
	my ($class, $params) = @_;
	return bless { params => $params || {}, rendered => undef }, $class;
}
sub param {
	my ($self, $name) = @_;
	return $self->{'params'}->{$name};
}
sub render {
	my ($self, %args) = @_;
	$self->{'rendered'} = $args{'json'};
	return 1;
}

package main;

my @updates;
my @relays;
{
	no warnings 'redefine';
	local *subs::db_query = sub { return AutostopRows->new([ { uuid => 'appt-1' } ]) };
	local *subs::db_update = sub { push @updates, [ @_ ]; return 1 };
	local *subs::rightNow = sub { return '1790000000000' };
	local *subs::subprocessor = sub {
		my ($code) = @_;
		$code->();
		return 1;
	};
	local *subs::remote_relay_request = sub { push @relays, [ @_ ]; return 1 };
	my $c = AutostopController->new({ app => 'chris_and_andrea_urbaniak', uuid => 'appt-1', value => 'off' });
	Manager::action_25674($c);
	is( $c->{'rendered'}->{'autostop'}, 'off', 'the route stores off for the running session' );
	is( $updates[0]->[1]->{'autostop'}, 'off', 'writing the switch on the local row' );
	is( scalar @relays, 1, 'and hands the switch to the peers at once' );
	is( $relays[0]->[1]->{'dissemination'}, 'yes', 'on the dissemination rail' );
}

@updates = ();
@relays = ();
{
	no warnings 'redefine';
	local *subs::db_query = sub { return AutostopRows->new([]) };
	local *subs::db_update = sub { push @updates, [ @_ ]; return 1 };
	local *subs::rightNow = sub { return '1790000000000' };
	local *subs::subprocessor = sub {
		my ($code) = @_;
		$code->();
		return 1;
	};
	local *subs::remote_relay_request = sub { push @relays, [ @_ ]; return 1 };
	my $c = AutostopController->new({ app => 'chris_and_andrea_urbaniak', uuid => 'appt-1', value => 'off' });
	Manager::action_25674($c);
	is( $c->{'rendered'}->{'error'}, 'not running', 'a session that is not open is refused' );
	is( scalar @updates, 0, 'nothing is written' );
	is( scalar @relays, 0, 'and nothing is relayed' );
}

done_testing();
