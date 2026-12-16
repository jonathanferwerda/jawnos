# tests-for: lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm templates/configure/accessibility_list.html.ep public/js/manager/configure/19_accessibility_computer.js public/js/manager/configure.js scripts/sensors_linux.pl perl/help/topics_configure.pl
# covers:    the Computer sensors card: the manager route and its local/peer
#            targets, the domain helper around scripts/sensors_linux.pl, the
#            template card, the on-demand JavaScript, and the help text.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec ();
use JSON::PP ();
use JawnOSTest;

my $root = root();
my $routes = read_file("$root/lib/JawnOS/Routes/manager_configure4.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
my $domain = read_file("$root/lib/JawnOS/Domain/Accessibility.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $template = read_file("$root/templates/configure/accessibility_list.html.ep");
my $js = read_file("$root/public/js/manager/configure/19_accessibility_computer.js");
my $configure_js = read_file("$root/public/js/manager/configure.js");
my $help = read_file("$root/perl/help/topics_configure.pl");
my $sensor_script = read_file("$root/scripts/sensors_linux.pl");
require "$root/lib/JawnOS/Domain/Accessibility.pm";

sub write_file {
	my ($path, $value) = @_;
	my ($volume, $dirs, $file) = File::Spec->splitpath($path);
	my $parent = File::Spec->catpath($volume, $dirs, '');
	make_path($parent) if length $parent && !-d $parent;
	open my $fh, '>:encoding(UTF-8)', $path or die "write $path: $!";
	print {$fh} $value;
	close $fh;
}

# --- route table and controller ---------------------------------------------
like($routes, qr/\[\s*19447\s*,\s*'get'\s*,\s*'\/manager\/configure\/accessibility\/computer_sensors'\s*,\s*'action_19447'\s*\]/,
	'the computer sensor route is registered');
like($controller, qr/^sub action_19447\b/m, 'the controller has the action');
like($controller, qr/accessibility_linux_sensors\(/, 'the action calls the Linux sensor helper');
like($controller, qr/remote_machines/, 'a peer is resolved from the roster');
like($controller, qr/hostname/, 'and read by its ssh name');
like($controller, qr/device_setter\(\) eq 'mobile'/, 'a phone is told its sensors come from the bridge');

# --- domain helper + loader -------------------------------------------------
like($domain, qr/^sub accessibility_linux_sensors\b/m, 'the domain has the sensor helper');
like($domain, qr/sensors_linux_script/, 'it names the sensor script');
like($domain, qr/--host/, 'it can pass a host to ssh');
like($loader, qr/accessibility_linux_sensors/, 'the loader publishes the new sub');

# --- template and JavaScript ------------------------------------------------
like($template, qr/accessibility_computer_sensors_card/, 'the card exists');
like($template, qr/accessibility_computer_sensors_read/, 'with a Read sensors button');
like($template, qr/accessibility_computer_sensors_result/, 'and a result area');
like($template, qr/<% unless \(\$is_mobile\)/, 'a phone does not draw the card');
like($js, qr#/manager/configure/accessibility/computer_sensors#, 'the JS asks the computer sensor route');
like($js, qr/function accessibilityComputerRender/, 'the JS renders a snapshot');
like($js, qr/accessibilityT\(/, 'its labels are translatable');
like($js, qr/\.text\(/, 'it inserts values as text, never markup');
like($configure_js, qr/19_accessibility_computer\.js/, 'the bundle index names the new part');
like($help, qr/Computer sensors card/, 'the help topic explains the card');
like($help, qr/over ssh/, 'and the ssh path');

# --- the script itself is wired ---------------------------------------------
like($sensor_script, qr/^sub collect_snapshot/m, 'the sensor script has a snapshot');
like($sensor_script, qr/^sub run_remote/m, 'the sensor script can read a remote host');
like($sensor_script, qr/--host/, 'it accepts a host list');

# --- functional: the domain helper runs the script against a fixture --------
{
	my $dir = tempdir(CLEANUP => 1);
	write_file("$dir/sys/class/power_supply/BAT0/type", "Battery\n");
	write_file("$dir/sys/class/power_supply/BAT0/capacity", "77\n");
	write_file("$dir/sys/class/power_supply/BAT0/status", "Charging\n");
	write_file("$dir/proc/meminfo", "MemTotal: 16384000 kB\nMemAvailable: 8192000 kB\n");
	write_file("$dir/proc/sys/kernel/hostname", "table\n");
	local $subs::sensors_linux_script = "$root/scripts/sensors_linux.pl";
	my $got = subs::accessibility_linux_sensors({
		root => $dir,
		no_tools => 1,
		timeout => 10,
	});
	ok(ref $got eq 'HASH', 'the helper returns a hash');
	ok($got->{'ok'}, 'the fixture snapshot succeeded');
	is($got->{'hostname'}, 'table', 'the fixture hostname is returned');
	is($got->{'readings'}->{'battery'}->{'percent'}, 77, 'the fixture battery is returned');
	is($got->{'readings'}->{'memory'}->{'used_percent'}, 50, 'the fixture memory is returned');
}

# --- functional: the action's local and phone paths -------------------------
{
	package SensorTestController;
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
require "$root/lib/JawnOS/Controller/manager_configure4.pm";

{
	my $c = SensorTestController->new(params => {});
	my $seen = {};
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::log_writer = sub { };
	local *subs::accessibility_linux_sensors = sub {
		my ($opts) = @_;
		$seen = $opts;
		return { ok => 1, host => 'local', hostname => 'here',
			readings => { battery => { ok => 1, percent => 50 } }, missing => [] };
	};
	Manager::action_19447($c);
	is($c->{rendered}->{ok}, 1, 'a local read answers ok');
	is($c->{rendered}->{host}, 'local', 'a local read names itself local');
	is($c->{rendered}->{snapshot}->{'readings'}->{'battery'}->{'percent'}, 50,
		'the snapshot is passed through');
	is_deeply($seen, { host => '', timeout => 20 }, 'the helper is asked for this computer');
}

{
	package SensorRows;
	sub hashes { my ($self) = @_; return $self->{'rows'}; }
	package main;
	my $c = SensorTestController->new(params => { device => 'b' x 32 });
	my $seen = {};
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::log_writer = sub { };
	local *subs::db_select = sub {
		return bless { rows => [ { uuid => 'u', signatorial => 'b' x 32,
			hostname => 'Table', device => 'computer' } ] }, 'SensorRows';
	};
	local *subs::accessibility_linux_sensors = sub {
		my ($opts) = @_;
		$seen = $opts;
		return { ok => 1, host => 'table', hostname => 'table', readings => {}, missing => [] };
	};
	Manager::action_19447($c);
	is($c->{rendered}->{ok}, 1, 'a peer read answers ok');
	is($c->{rendered}->{host}, 'table', 'the peer is read by its ssh name');
	is($seen->{'host'}, 'table', 'the helper gets the peer name');
}

{
	my $c = SensorTestController->new(params => {});
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::device_setter = sub { return 'mobile' };
	Manager::action_19447($c);
	is($c->{rendered}->{ok}, 0, 'a phone is refused');
	like($c->{rendered}->{error}, qr/Android bridge/, 'with a clear phone message');
}

done_testing();
