# tests-for: lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Routes/manager_configure.pm perl/gb/app_actions.jawncode perl/gb/11_voice_actions_system.pl perl/gb/app_actions_generated.pl templates/apps/network.html.ep templates/configure/device_lister/body.html.ep public/js/manager/network/03_p2p.js docs/voice-inputs.md
# covers:    The jawncode capabilities that enable and disable the ultrasonic chirp
#            mesh and its beacon: the four configure routes exist and write
#            __president/chirp_mesh or chirp_send on this machine, the registry
#            offers each as a zero-argument write, and the switches live in the
#            Network app's P2P tab under the map.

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
like($route, qr{\[99846, 'post', '/manager/configure/chirp_beacon_enable', 'action_99846'\]},
	'the chirp beacon enable route is registered');
like($route, qr{\[99847, 'post', '/manager/configure/chirp_beacon_disable', 'action_99847'\]},
	'the chirp beacon disable route is registered');

my $controller = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_configure.pm");
like($controller, qr/^sub action_99844\b/m, 'action_99844 is defined');
like($controller, qr/^sub action_99845\b/m, 'action_99845 is defined');
like($controller, qr/^sub action_99846\b/m, 'action_99846 is defined');
like($controller, qr/^sub action_99847\b/m, 'action_99847 is defined');
like($controller, qr/_configure_chirp_setting\(\$c, 'chirp_mesh', 'on'\)/, 'enable saves the mesh on');
like($controller, qr/_configure_chirp_setting\(\$c, 'chirp_mesh', 'off'\)/, 'disable saves the mesh off');
like($controller, qr/_configure_chirp_setting\(\$c, 'chirp_send', 'on'\)/, 'beacon enable saves the beacon on');
like($controller, qr/_configure_chirp_setting\(\$c, 'chirp_send', 'off'\)/, 'beacon disable saves the beacon off');

my $en = JawnOS::Routes->lookup('post', '/manager/configure/chirp_enable');
is($en->{'action'}, 'action_99844', 'the enable path answers action_99844');
my $off = JawnOS::Routes->lookup('post', '/manager/configure/chirp_disable');
is($off->{'action'}, 'action_99845', 'the disable path answers action_99845');
my $ben = JawnOS::Routes->lookup('post', '/manager/configure/chirp_beacon_enable');
is($ben->{'action'}, 'action_99846', 'the beacon enable path answers action_99846');
my $boff = JawnOS::Routes->lookup('post', '/manager/configure/chirp_beacon_disable');
is($boff->{'action'}, 'action_99847', 'the beacon disable path answers action_99847');

my %row = map { (($_->{'app'} // '') . '/' . ($_->{'do'} // '')) => $_ }
	grep { ref $_ eq 'HASH' } @gb::app_actions;

my %expect = (
	'configure/chirp_enable' => '/manager/configure/chirp_enable',
	'configure/chirp_disable' => '/manager/configure/chirp_disable',
	'configure/chirp_beacon_enable' => '/manager/configure/chirp_beacon_enable',
	'configure/chirp_beacon_disable' => '/manager/configure/chirp_beacon_disable',
);
for my $key (sort keys %expect) {
	my $r = $row{$key};
	ok($r, "the registry holds $key");
	is($r->{'kind'}, 'write', "$key is a write") if $r;
	is($r->{'route'}, $expect{$key}, "$key names its route") if $r;
	is(scalar keys %{ $r->{'params'} || {} }, 0, "$key needs no arguments") if $r;
}

my $template = read_file("$FindBin::Bin/../templates/apps/network.html.ep");
like($template, qr/id="chirp_mesh_card"/, 'the Network P2P tab carries the chirp card');
like($template, qr/data-reading="network\.p2p\.chirp_mesh"/, 'with the mesh switch');
like($template, qr/data-reading="network\.p2p\.chirp_send"/, 'and the beacon switch');
like($template, qr/class="chirp_setting"/, 'both use the chirp_setting class');
my $dev_tpl = read_file("$FindBin::Bin/../templates/configure/device_lister/body.html.ep");
unlike($dev_tpl, qr/id="chirp_mesh_card"/, 'the card is gone from Configure -> Dev');

my $js = read_file("$FindBin::Bin/../public/js/manager/network/03_p2p.js");
like($js, qr/\.on\('change', '\.chirp_setting'/, 'the P2P script listens to the chirp switches');
like($js, qr/settingSetter\(\{/, 'and saves each through the setting route');

my $web_help = read_file("$FindBin::Bin/../perl/help/topics_web.pl");
like($web_help, qr/Under the map sit the ultrasonic chirp switches/, 'the Network topic names the switches under the map');

done_testing();
