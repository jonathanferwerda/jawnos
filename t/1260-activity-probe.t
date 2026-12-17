# tests-for: lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Routes/manager_configure.pm templates/configure/appt_activity.html.ep public/js/manager/configure/05_database_records.js perl/help/topics_configure.pl
# covers:    the activity probe route: it asks the phone's activity.probe (which
#            re-registers the Play Services transitions and returns the real
#            Task result), applies the burst it carries, and reports the applied
#            burst id, the recent activity appointments and a plain
#            bridge_unavailable when no phone answers. Also pins the card's
#            Probe button, its JS handler and the help sentence.

use strict;
use warnings;
use utf8;
no warnings 'redefine';
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $routes = read_file("$root/lib/JawnOS/Routes/manager_configure.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_configure.pm");
my $template = read_file("$root/templates/configure/appt_activity.html.ep");
my $js = read_file("$root/public/js/manager/configure/05_database_records.js");
my $help = read_file("$root/perl/help/topics_configure.pl");

like($routes, qr/\[\s*99843\s*,\s*'get'\s*,\s*'\/manager\/configure\/activity_probe'\s*,\s*'action_99843'\s*\]/,
	'the activity probe has its own GET route');
like($controller, qr/^sub action_99843\b/m, 'the probe action exists');
like($controller, qr/activity\.probe/, 'the probe action asks activity.probe');
like($controller, qr/activity_appointments_apply\(\$probe\)/, 'the probe applies the burst it finds');
like($controller, qr/applied_burst_id\s*=>\s*\$seen/, 'the probe reports the applied burst id');
like($controller, qr/subtype='activity'/, 'the probe reports recent activity rows');

like($template, qr/class="appt_activity_probe"/, 'the activity card carries a Probe button');
like($template, qr/class="appt_activity_probe_status[^"]*"/, 'the probe has its own status line');
like($js, qr/\.appt_activity_probe/, 'the JS listens for the Probe button');
like($js, qr{/manager/configure/activity_probe}, 'the JS calls the probe route');
like($js, qr/registration/, 'the JS reads the real registration result');
like($js, qr/received/, 'the JS shows the broadcast counter');
like($help, qr/Probe activity/, 'the help topic mentions the probe');

package FakeRows;
sub new { my ($class, $rows) = @_; return bless({ rows => $rows }, $class) }
sub hashes { return $_[0]->{'rows'} }

package main;

require "$root/lib/JawnOS/Controller/manager_configure.pm";

{
	package ProbeTestController;
	sub new {
		my ($class, %args) = @_;
		return bless { params => $args{params} || {}, rendered => undef }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{params}->{$name}; }
	sub render {
		my ($self, %args) = @_;
		$self->{rendered} = $args{json};
		return 1;
	}
}

{
	my $c = ProbeTestController->new();
	my ($method, $args, $wait);
	my $probe = {
		registered => 1, wanted => 1, registered_at => 1000, received => 3,
		last => { type => 'in_vehicle', transition => 'enter', at => 2000 },
		burst => [ { type => 'in_vehicle', transition => 'enter', at => 2000 } ],
		burst_id => 'b-drive',
		registration => { ok => 1, requested => 1, registered => 1 },
	};
	local *subs::device_call = sub {
		($method, $args, $wait) = @_;
		return $probe;
	};
	my $seen;
	local *subs::activity_appointments_apply = sub {
		$seen = shift;
		return { applied => 1, key => 'driving', transition => 'enter' };
	};
	local *subs::setting_grabber = sub { return 'b-drive' };
	local *subs::signatorial_designer = sub { return 'sig-test' };
	local *subs::db_query = sub {
		return FakeRows->new([
			{ app => 'driving', type => 'start', started => '2026-12-17 18:26:00', ended => '' },
		]);
	};
	local *subs::cache_set = sub { return 1 };
	local *subs::rightNow = sub { return 3000 };
	Manager::action_99843($c);
	is($method, 'activity.probe', 'the probe asks activity.probe');
	is(ref $args, 'HASH', 'the probe sends an empty argument object');
	is($wait, 8, 'the probe waits longer than a status read');
	is($c->{rendered}->{ok}, 1, 'the probe renders ok');
	is($c->{rendered}->{probe}->{burst_id}, 'b-drive', 'the app state is returned');
	is($seen->{burst_id}, 'b-drive', 'the probe result is the one applied');
	is($c->{rendered}->{applied}->{key}, 'driving', 'the applied result is returned');
	is($c->{rendered}->{applied_burst_id}, 'b-drive', 'the applied burst id is returned');
	is($c->{rendered}->{recent}->[0]->{app}, 'driving', 'recent activity rows are returned');
	is($c->{rendered}->{at}, 3000, 'the probe carries the time');
}

{
	my $c = ProbeTestController->new();
	local *subs::device_call = sub { return undef };
	Manager::action_99843($c);
	is($c->{rendered}->{ok}, 0, 'the probe degrades without the bridge');
	is($c->{rendered}->{error}, 'bridge_unavailable', 'the probe names bridge_unavailable');
}

done_testing();
