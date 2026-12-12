# tests-for: lib/JawnOS/Controller/manager_configure2.pm
# covers:    Update now answers before the restart. The Dev panel's route renders
#           the result, then schedules the restart on a short timer instead of
#           asking the master to stop the worker on the finish event. A restart
#           that races the socket made the browser show "could not update" for
#           an update that had worked; the timer keeps the reply and the restart
#           apart. A current or failed update schedules no timer at all.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::IOLoop;
use JawnOSTest;

require(root() . '/lib/JawnOS/Controller/manager_configure2.pm');

{
	package UpdateAckController;
	sub new { my ($class, %args) = @_; return bless { %args, on => [], rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub inactivity_timeout { return $_[0]->{'timeout'} = $_[1] }
	sub on { my ($self, $event, $cb) = @_; push @{ $self->{'on'} }, [ $event, $cb ]; return $self }
	sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
	sub fire {
		my ($self, $event) = @_;
		$_->[1]->() for grep { $_->[0] eq $event } @{ $self->{'on'} };
	}
}

my @timers;
my @restarts;
my @extras;
my $update_status = 'updated';

local *Mojo::IOLoop::timer = sub {
	my ($loop, $seconds, $cb) = @_;
	push @timers, $seconds;
	$cb->();
	return 1;
};
local *subs::update_now = sub {
	return { status => $update_status, output => '', source => 'github', method => 'any' };
};
local *subs::home = sub { return '/nonexistent-update-ack' };
local *subs::install_extras = sub { push @extras, 1; return 1 };
local *subs::jawn_version = sub { return 'v-test' };
local *subs::restart_request = sub { push @restarts, $_[0]; return 1 };

# ---- a successful update replies first, then restarts on a timer -----------
{
	my $c = UpdateAckController->new(param => { force => 0 });
	Manager::action_10222($c);
	my $r = $c->{'rendered'} || {};
	is($r->{'status'}, 'updated', 'the reply carries the update status');
	is($r->{'restart'}, 1, 'the reply says a restart follows');
	is($r->{'version'}, 'v-test', 'the reply carries the new version');
	is($c->{'timeout'}, 180, 'the route keeps its long inactivity timeout');
	is_deeply(\@timers, [], 'no timer is scheduled before the reply is sent');
	$c->fire('finish');
	is(scalar @timers, 1, 'the finish event schedules one restart timer');
	cmp_ok($timers[0], '>=', 1, 'the timer waits at least a second for the reply to land');
	is(scalar @restarts, 1, 'the restart is requested after the wait');
	like($restarts[0], qr/Update now from the Dev panel \(updated\)/,
		'the restart reason names the update');
	is(scalar @extras, 1, 'the extras install once for a successful update');
}

# ---- a current tree does not restart ---------------------------------------
{
	@timers = ();
	@restarts = ();
	@extras = ();
	$update_status = 'current';
	my $c = UpdateAckController->new(param => { force => 0 });
	Manager::action_10222($c);
	my $r = $c->{'rendered'} || {};
	is($r->{'status'}, 'current', 'a current tree says current');
	is($r->{'restart'}, 0, 'a current tree does not restart');
	$c->fire('finish');
	is(scalar @timers, 0, 'a current tree schedules no timer');
	is(scalar @restarts, 0, 'a current tree asks for no restart');
	is(scalar @extras, 0, 'a current tree installs no extras');
}

# ---- a dirty tree does not restart -----------------------------------------
{
	@timers = ();
	@restarts = ();
	$update_status = 'dirty';
	my $c = UpdateAckController->new(param => { force => 0 });
	Manager::action_10222($c);
	my $r = $c->{'rendered'} || {};
	is($r->{'status'}, 'dirty', 'a dirty tree reports dirty');
	is($r->{'restart'}, 0, 'a dirty tree does not restart');
	$c->fire('finish');
	is(scalar @timers, 0, 'a dirty tree schedules no timer');
	is(scalar @restarts, 0, 'a dirty tree asks for no restart');
}

done_testing();
