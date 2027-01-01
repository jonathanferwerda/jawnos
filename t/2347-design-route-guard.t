#!/usr/bin/env perl
# tests-for: lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm lib/JawnOS/Domain/Loader.pm docs/design-roadmap.md
# covers:    Design slice 4/5 live-route guard: POST /manager/design/kernel and
#            POST /manager/design/geometry call their Loader-mapped handlers
#            (&subs::design_kernel_handle / &subs::design_geometry_handle)
#            directly, so AUTOLOAD loads the domain module and the live route
#            answers the handler JSON instead of a dead defined-& guard.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

# A minimal Mojo controller stand-in: param() serves the request fields and
# render(json => $out) records what the route returned.
{
	package FakeController;
	sub new {
		my ($class, %params) = @_;
		return bless { params => \%params, rendered => undef }, $class;
	}
	sub param {
		my ($self, $name) = @_;
		return $self->{params}{$name};
	}
	sub render {
		my ($self, %args) = @_;
		$self->{rendered} = \%args;
		return;
	}
}

package main;

# Load the Domain Loader alone: neither handler is defined yet, so the first
# call to each must go through AUTOLOAD to load its domain module.
require JawnOS::Domain::Loader;

ok(subs::provides('design_kernel_handle'), 'the Domain Loader maps design_kernel_handle');
ok(subs::provides('design_geometry_handle'), 'the Domain Loader maps design_geometry_handle');
ok(!defined &subs::design_kernel_handle, 'the analysis kernel sub is lazy before the first call');
ok(!defined &subs::design_geometry_handle, 'the geometry sub is lazy before the first call');

# The Loader AUTOLOAD path: calling the mapped name loads the module and runs it.
my $kernel = eval { &subs::design_kernel_handle({ op => 'registry' }) };
is($@, '', 'the AUTOLOAD path loads the analysis kernel with no error');
ok(ref $kernel eq 'HASH' && $kernel->{ok}, 'design_kernel_handle answers ok through AUTOLOAD');
ok(ref $kernel->{registry} eq 'HASH' && $kernel->{registry}{primitives}{dc_power}, 'the kernel registry lists dc_power');

my $geometry = eval { &subs::design_geometry_handle({ op => 'registry' }) };
is($@, '', 'the AUTOLOAD path loads the geometry module with no error');
ok(ref $geometry eq 'HASH' && $geometry->{ok}, 'design_geometry_handle answers ok through AUTOLOAD');
is_deeply([ sort @{ $geometry->{formats} || [] } ], [ 'glb', 'obj', 'stl' ], 'the geometry registry lists the three formats');
ok($geometry->{planar} eq '2.5D', 'the geometry registry declares 2.5D');

# Load the controller and exercise the two live route actions.
require "$root/lib/JawnOS/Controller/manager_design.pm";

my $kc = FakeController->new(request => { op => 'registry' });
Manager::action_44894($kc);
my $kout = $kc->{rendered} ? $kc->{rendered}{json} : undef;
ok(ref $kout eq 'HASH', 'POST /manager/design/kernel renders JSON');
ok($kout->{ok}, 'the kernel route answers ok => 1');
is($kout->{error}, undef, 'the kernel route does not answer a dead-route error');
ok(ref $kout->{registry} eq 'HASH' && $kout->{registry}{primitives}{dc_power},
	'POST /manager/design/kernel returns the mapped analysis kernel registry');

my $gc = FakeController->new(request => { op => 'registry' });
Manager::action_44897($gc);
my $gout = $gc->{rendered} ? $gc->{rendered}{json} : undef;
ok(ref $gout eq 'HASH', 'POST /manager/design/geometry renders JSON');
ok($gout->{ok}, 'the geometry route answers ok => 1');
is($gout->{error}, undef, 'the geometry route does not answer a dead-route error');
is_deeply([ sort @{ $gout->{formats} || [] } ], [ 'glb', 'obj', 'stl' ],
	'POST /manager/design/geometry returns the mapped geometry registry');

# Source pins: direct calls in those two actions, no defined-& guard left.
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
like($routes, qr/\[44894, 'post', '\/manager\/design\/kernel', 'action_44894'\]/, 'the kernel route is registered');
like($routes, qr/\[44897, 'post', '\/manager\/design\/geometry', 'action_44897'\]/, 'the geometry route is registered');
like($controller, qr/\bsub\s+action_44894\b/, 'the controller defines action_44894');
like($controller, qr/\bsub\s+action_44897\b/, 'the controller defines action_44897');

my ($kernel_action) = $controller =~ /(sub\s+action_44894\b.*?\n\})/s;
my ($geometry_action) = $controller =~ /(sub\s+action_44897\b.*?\n\})/s;
ok(defined $kernel_action, 'the kernel action body is readable');
ok(defined $geometry_action, 'the geometry action body is readable');
like($kernel_action // '', qr/&subs::design_kernel_handle\(\$req\)/, 'action_44894 calls &subs::design_kernel_handle($req) directly');
like($geometry_action // '', qr/&subs::design_geometry_handle\(\$req\)/, 'action_44897 calls &subs::design_geometry_handle($req) directly');
unlike($kernel_action // '', qr/defined\s*\(\s*&subs::design_kernel_handle\s*\)/, 'action_44894 has no dead defined-& kernel guard');
unlike($geometry_action // '', qr/defined\s*\(\s*&subs::design_geometry_handle\s*\)/, 'action_44897 has no dead defined-& geometry guard');
unlike($kernel_action // '', qr/kernel_unavailable/, 'action_44894 does not answer kernel_unavailable');
unlike($geometry_action // '', qr/geometry_unavailable/, 'action_44897 does not answer geometry_unavailable');

done_testing();
