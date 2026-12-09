# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm
# covers:    The Guide's recall route accepts mode=pace (the mode the recall tool
#            now offers for "how much am I on pace to do this week") and returns
#            the pace answer; an unknown mode is still refused.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

subs::preload('help_model_list');
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

{
	package PaceRouteController;
	sub new {
		my ($class, %args) = @_;
		return bless { param => $args{'param'} || {}, rendered => undef }, $class;
	}
	sub param { return $_[0]->{'param'}{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

# The pace mode the tool maps to this route is accepted and answered.
{
	my $c = PaceRouteController->new(param => {
		mode => 'pace', app => 'programming', period => 'this week',
	});
	local *Manager::media_unlock_device = sub { return '' };
	local *subs::voice_recall_action = sub {
		my ($action, $meta) = @_;
		is($action->{'mode'}, 'pace', 'the route passes mode=pace to the resolver');
		return { handled => 1, mode => 'pace',
			speech => 'You are on pace for 3d 6h of Programming this week.' };
	};
	Manager::action_37710($c);
	my $r = $c->{'rendered'} || {};
	ok($r->{'ok'}, 'the recall route accepts mode=pace');
	like($r->{'speech'} // '', qr/on pace for 3d 6h/,
		'and returns the pace answer');
}

# An unrecognised mode is still not a recall question.
{
	my $c = PaceRouteController->new(param => { mode => 'nonsense' });
	Manager::action_37710($c);
	is(($c->{'rendered'} || {})->{'error'}, 'Ask a recall question first.',
		'an unknown mode is still refused');
}

done_testing();
