# tests-for: lib/JawnOS/Routes/manager_health_app.pm lib/JawnOS/Routes/manager_misc6.pm lib/JawnOS/Routes/manager_security.pm lib/JawnOS/Routes/manager_device.pm lib/JawnOS/Routes/manager_travel.pm lib/JawnOS/Routes/manager_phone.pm lib/JawnOS/Routes/manager_misc9.pm lib/JawnOS/Controller/manager_health_app.pm lib/JawnOS/Controller/manager_misc6.pm lib/JawnOS/Controller/manager_security.pm lib/JawnOS/Controller/manager_device.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Controller/manager_phone.pm lib/JawnOS/Controller/manager_misc9.pm perl/gb/03_engines_and_tools.pl
# covers:    The remaining per-app Guide rows for the native Android device
#            capabilities each sit on their own fixed route, because the executor
#            sets only the request path. Every row names a real route whose
#            method matches its kind, the action that route calls exists in the
#            module that owns that app's routes, and each write carries a
#            confirm while every read stays a plain GET.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';

# The rows this change adds, in the order they were appended to the fallback.
# `module` is the controller that must declare the action; `action` is the row's
# number, which t/58 requires the route row to name.
my @want = (
	{
		app => 'health', do => 'health_connect', kind => 'read',
		method => 'get', route => '/manager/health/connect',
		action => 'action_99835', module => 'manager_health_app', confirm => 0,
	},
	{
		app => 'camera', do => 'ocr', kind => 'read',
		method => 'get', route => '/manager/camera/ocr',
		action => 'action_99836', module => 'manager_misc6', confirm => 0,
	},
	{
		app => 'security', do => 'nfc_badge', kind => 'read',
		method => 'get', route => '/manager/security/nfc_badge',
		action => 'action_99837', module => 'manager_security', confirm => 0,
	},
	{
		app => 'configure', do => 'usb', kind => 'read',
		method => 'get', route => '/manager/device/usb',
		action => 'action_99838', module => 'manager_device', confirm => 0,
	},
	{
		app => 'travel', do => 'uwb', kind => 'read',
		method => 'get', route => '/manager/travel/uwb',
		action => 'action_99839', module => 'manager_travel', confirm => 0,
	},
	{
		app => 'phone', do => 'voip_status', kind => 'read',
		method => 'get', route => '/manager/phone/voip_status',
		action => 'action_99840', module => 'manager_phone', confirm => 0,
	},
	{
		app => 'notifications', do => 'live_update', kind => 'write',
		method => 'post', route => '/manager/notifications/progress',
		action => 'action_99841', module => 'manager_misc6', confirm => 1,
	},
	{
		app => 'studio', do => 'playback_capture', kind => 'write',
		method => 'post', route => '/manager/studio/playback_capture',
		action => 'action_99842', module => 'manager_misc9', confirm => 1,
	},
);

my $table = JawnOS::Routes->table;
my %route_by = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{$table};
my %action_at = map { lc($_->[1]) . ' ' . $_->[2] => $_->[0] } @{$table};
my %topic_app = map { (help::get($_->{'id'})->{'app'} // '') => 1 } help::catalogue();

my %fallback;
foreach my $row ( @gb::app_actions_fallback ) {
	next unless ref $row eq 'HASH';
	$fallback{ ($row->{'app'} // '') . '/' . ($row->{'do'} // '') } = $row;
}

foreach my $w ( @want ) {
	my $name = $w->{'app'} . '/' . $w->{'do'};
	my $row = $fallback{$name};
	ok($row, $name . ' is a fallback row') or next;

	is($row->{'kind'}, $w->{'kind'}, $name . ' has the declared kind');
	is(lc($row->{'method'} // ''), $w->{'method'}, $name . ' uses the declared method');
	is($row->{'method'}, $w->{'kind'} eq 'read' ? 'get' : 'post',
		$name . ' uses the method its kind requires');
	is($row->{'route'}, $w->{'route'}, $name . ' names the fixed route');

	# The executor looks this pair up in the server's own table, so the path and
	# the method must both be real and reach the action the row expects.
	my $key = lc($w->{'method'}) . ' ' . $w->{'route'};
	ok(exists $route_by{$key}, $name . ' names a registered route');
	if (exists $route_by{$key}) {
		is($route_by{$key}, $w->{'action'}, $name . ' reaches its own action');
		is($action_at{$key}, substr($w->{'action'}, length 'action_'),
			$name . ' route row is numbered for its action');
	}

	# The action must be declared in the controller that owns the app's routes,
	# which is the module t/58 checks the route row against.
	my $src = read_file("lib/JawnOS/Controller/$w->{'module'}.pm");
	like($src, qr/\bsub\s+\Q$w->{'action'}\E\b/,
		$name . ' action lives in ' . $w->{'module'} . '.pm');

	ok(ref $row->{'speech'} eq 'CODE', $name . ' can speak its result');
	ok($topic_app{ $row->{'app'} }, $name . ' app has a help topic');
	like($row->{'desc'} // '', qr/\S/, $name . ' has a description');

	if ($w->{'confirm'}) {
		like($row->{'confirm'} // '', qr/\S/, $name . ' carries a confirm');
	}
	else {
		ok(!defined $row->{'confirm'} || $row->{'confirm'} eq '',
			$name . ' is a read and carries no confirm');
	}

	foreach my $p ( sort keys %{ $row->{'params'} || {} } ) {
		like($p, qr/^[a-z][a-z0-9_]*$/, $name . ' parameter name is a plain key');
	}
}

# The camera read is the one that takes a picture path, and it says so; the
# route refuses a call with no path rather than reading anything.
my $camera = $fallback{'camera/ocr'} || {};
ok($camera->{'required'} && $camera->{'required'}->{'path'},
	'the camera text read requires a picture path');

done_testing();
