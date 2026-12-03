# tests-for: lib/JawnOS/Routes/manager_agent_tools.pm lib/JawnOS/Controller/manager_agent_tools.pm lib/JawnOS/Routes.pm
# covers:    the seven agent-tools route rows, their controller actions, and that no index or path collides.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../qa/lib";
# The push guard compiles a temp copy of a changed file, where FindBin is /tmp;
# qa/lib is also loaded by the cwd so Probe resolves there too.
use lib 'qa/lib', 'lib', 't/lib';
use Test::More;
use File::Slurp qw(read_file);
use Probe;

# The agent-tools panel is a person surface: one list, then a request, the five
# moves, and the peer relay. The rows are plain data, so this test reads the
# whole route table without a model or a database, then checks the controller
# carries a body for each action and that none of the eight is a second body for
# an index or path that already exists.

my $repo   = "$FindBin::Bin/..";
my $routes = Probe::routes($repo);

my @expected = (
	[86200, 'get',  '/manager/agent_tools',         'action_86200'],
	[86201, 'post', '/manager/agent_tools/request', 'action_86201'],
	[86202, 'post', '/manager/agent_tools/build',   'action_86202'],
	[86203, 'post', '/manager/agent_tools/approve', 'action_86203'],
	[86204, 'post', '/manager/agent_tools/reject',  'action_86204'],
	[86205, 'post', '/manager/agent_tools/merge',   'action_86205'],
	[86206, 'post', '/manager/agent_tools/disable', 'action_86206'],
	[86207, 'post', '/manager/agent_tools/relay',   'action_86207'],
);

my %by_index;
for my $r (@$routes) {
	$by_index{$r->{'line'}} //= $r;
}

my $controller = read_file("$repo/lib/JawnOS/Controller/manager_agent_tools.pm");

# --- the seven rows, and the body each names ---------------------------------
for my $e (@expected) {
	my ($index, $method, $path, $action) = @$e;
	my $row = $by_index{$index};
	ok($row, "route $index exists") or next;
	is($row->{'method'}, $method, "route $index is a $method");
	is($row->{'path'}, $path, "route $index answers $path");
	is($row->{'action'}, $action, "route $index names $action");
	is($row->{'module'}, 'manager_agent_tools', "route $index comes from manager_agent_tools");
	like($controller, qr/\bsub\s+\Q$action\E\b/, "$action is defined in the controller");
}

# --- no index or path is shared ----------------------------------------------
# An index is the route's identity; the path is what registration dispatches on.
# Either shared with another row lets load order pick the handler.
for my $e (@expected) {
	my @same_index = grep { $_->{'line'} == $e->[0] } @$routes;
	is(scalar(@same_index), 1, "route index $e->[0] is used once");

	my $key = lc($e->[1]) . ' ' . $e->[2];
	my @same_path = grep { lc($_->{'method'}) . ' ' . $_->{'path'} eq $key } @$routes;
	is(scalar(@same_path), 1, "$key is registered once");
}

# --- and no other controller defines the same action ------------------------
# Every controller is package Manager, so two bodies for action_<n> are one sub;
# the later load wins and a route calls the wrong one.
my @redefined;
for my $file (glob "$repo/lib/JawnOS/Controller/*.pm") {
	next if $file =~ m{/manager_agent_tools\.pm\z};
	my $src = read_file($file);
	(my $name = $file) =~ s{.*/}{};
	for my $e (@expected) {
		push @redefined, "$e->[3] in $name" if $src =~ /\bsub\s+\Q$e->[3]\E\b/;
	}
}
is(scalar(@redefined), 0, 'no other controller defines an agent-tools action')
	or diag('redefined: ' . join(', ', @redefined));

# --- the module is in the route order, once ----------------------------------
no warnings 'once';
require JawnOS::Routes;
my @named = grep { $_ eq 'manager_agent_tools' } @JawnOS::Routes::NAMES;
is(scalar(@named), 1, 'manager_agent_tools appears once in @NAMES');

done_testing();
