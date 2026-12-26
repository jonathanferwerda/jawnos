# tests-for: lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Routes/manager_configure.pm perl/gb/app_actions.jawncode perl/gb/11_voice_actions_system.pl perl/gb/app_actions_generated.pl docs/voice-inputs.md
# covers:    The jawncode capabilities that enable and disable the ultrasonic chirp
#            mesh: the two configure routes exist and write __president/chirp_mesh
#            on this machine, and the registry offers both as zero-argument writes.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require JawnOS::Routes;

my $route = read_file("$FindBin::Bin/../lib/JawnOS/Routes/manager_configure.pm");
like($route, qr{\[99844, 'post', '/manager/configure/chirp_enable', 'action_99844'\]},
	'the chirp enable route is registered');
like($route, qr{\[99845, 'post', '/manager/configure/chirp_disable', 'action_99845'\]},
	'the chirp disable route is registered');

my $controller = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_configure.pm");
like($controller, qr/^sub action_99844\b/m, 'action_99844 is defined');
like($controller, qr/^sub action_99845\b/m, 'action_99845 is defined');
like($controller, qr/setting => 'chirp_mesh'/, 'the route writes the chirp mesh setting');
like($controller, qr/_configure_chirp_setting\(\$c, 'on'\)/, 'enable saves on');
like($controller, qr/_configure_chirp_setting\(\$c, 'off'\)/, 'disable saves off');

my $en = JawnOS::Routes->lookup('post', '/manager/configure/chirp_enable');
is($en->{'action'}, 'action_99844', 'the enable path answers action_99844');
my $off = JawnOS::Routes->lookup('post', '/manager/configure/chirp_disable');
is($off->{'action'}, 'action_99845', 'the disable path answers action_99845');

my %row = map { (($_->{'app'} // '') . '/' . ($_->{'do'} // '')) => $_ }
	grep { ref $_ eq 'HASH' } @gb::app_actions;

ok($row{'configure/chirp_enable'}, 'the registry holds configure/chirp_enable');
ok($row{'configure/chirp_disable'}, 'the registry holds configure/chirp_disable');
is($row{'configure/chirp_enable'}{'kind'}, 'write', 'enabling is a write');
is($row{'configure/chirp_disable'}{'kind'}, 'write', 'disabling is a write');
is($row{'configure/chirp_enable'}{'route'}, '/manager/configure/chirp_enable', 'enable names its route');
is($row{'configure/chirp_disable'}{'route'}, '/manager/configure/chirp_disable', 'disable names its route');
is(scalar keys %{ $row{'configure/chirp_enable'}{'params'} || {} }, 0,
	'enabling needs no arguments, so a spoken turn can call it');
is(scalar keys %{ $row{'configure/chirp_disable'}{'params'} || {} }, 0,
	'disabling needs no arguments');

done_testing();
