# tests-for: lib/JawnOS/Domain/RefreshRate.pm lib/JawnOS/Domain/Loader.pm perl/jobs.pl scripts/refresh_rate.pl lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm templates/configure/system_setting_list.html.ep public/js/manager/configure/14_guide_audit.js perl/help/topics_configure.pl
# covers:    The refresh-rate report's schedule. The cadence defaults to weekly
#            and can be daily, monthly or off; the due check honours the
#            interval and a failed attempt's five-minute backoff; the report is
#            banked per machine; a run executes scripts/refresh_rate.pl --json
#            and banks its report; the slow loop calls the tick. The report
#            itself stays read-only.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/lib/JawnOS/Domain/RefreshRate.pm";

{
	package FakeMinion;
	sub lock   { return 1 }
	sub unlock { return 1 }
}

my %SETTINGS;
sub setting_key { return join('|', $_[0] // '', $_[1] // '', $_[2] // 'all'); }

my $now = 1_700_000_000_000;

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		return $SETTINGS{ setting_key($a->{'app'}, $a->{'setting'}, $a->{'device'}) };
	};
	local *subs::setting_setter = sub {
		my ($a) = @_;
		$SETTINGS{ setting_key($a->{'app'}, $a->{'setting'}, $a->{'device'}) } = $a->{'value'};
		return 1;
	};
	local *subs::ai_house_me = sub { 'me' };
	local *subs::ai_house_dispatcher = sub { 'me' };
	local *subs::rightNow = sub { $now };
	local *subs::log_writer = sub { return 1 };

	# --- cadence -----------------------------------------------------------
	is(subs::refresh_rate_cadence(), 'weekly', 'the cadence defaults to weekly');
	is(subs::refresh_rate_enabled(), 1, 'the schedule is on by default');
	is(subs::refresh_rate_count(), 1000, 'the replay window is the last 1,000 commits');

	$SETTINGS{ setting_key('__president', 'refresh_rate_cadence') } = 'daily';
	is(subs::refresh_rate_cadence(), 'daily', 'a daily cadence is read');
	is(subs::refresh_rate_interval('daily'), 86400 * 1000, 'daily is one day');
	is(subs::refresh_rate_interval('weekly'), 7 * 86400000, 'weekly is seven days');
	is(subs::refresh_rate_interval('monthly'), 30 * 86400000, 'monthly is thirty days');
	is(subs::refresh_rate_interval('off'), 0, 'off has no interval');

	$SETTINGS{ setting_key('__president', 'refresh_rate_cadence') } = 'off';
	is(subs::refresh_rate_due(), 0, 'off is never due');
	is(subs::refresh_rate_next(), 0, 'off has no next run');

	$SETTINGS{ setting_key('__president', 'refresh_rate_cadence') } = 'daily';
	$SETTINGS{ setting_key('__president', 'refresh_rate_enabled') } = 'off';
	is(subs::refresh_rate_due(), 0, 'the master switch pauses the schedule');
	$SETTINGS{ setting_key('__president', 'refresh_rate_enabled') } = 'on';
	is(subs::refresh_rate_enabled(), 1, 'the master switch turns it back on');

	# --- due ---------------------------------------------------------------
	is(subs::refresh_rate_due(), 1, 'no report is due');
	$SETTINGS{ setting_key('__president', 'refresh_rate_report', 'me') } = JSON::PP::encode_json({ at => $now - 1000, ok => 1 });
	is(subs::refresh_rate_due(), 0, 'a fresh report is not due');
	is(subs::refresh_rate_next(), $now - 1000 + 86400000, 'the next run is one day after the last');
	$SETTINGS{ setting_key('__president', 'refresh_rate_report', 'me') } = JSON::PP::encode_json({ at => $now - 2 * 86400000, ok => 1 });
	is(subs::refresh_rate_due(), 1, 'an old report is due');
	$SETTINGS{ setting_key('__president', 'refresh_rate_report', 'me') } = JSON::PP::encode_json({ attempt => $now - 60000, ok => 0 });
	is(subs::refresh_rate_due(), 0, 'a failed attempt is not retried inside five minutes');

	# --- bank + report -----------------------------------------------------
	$SETTINGS{ setting_key('__president', 'refresh_rate_report', 'me') } = undef;
	ok(subs::refresh_rate_bank({ at => $now, ok => 1, product => 20, marginal => 2 }), 'a report banks');
	my $read = subs::refresh_rate_report();
	is($read->{'product'}, 20, 'the report reads back');
	is($read->{'machine'}, 'me', 'the report names the machine');
}

# --- a run banks the script's report ----------------------------------------

{
	my $dir = tempdir(CLEANUP => 1);
	make_path("$dir/scripts");
	write_file("$dir/scripts/refresh_rate.pl",
		"#!/usr/bin/perl\nprint '{\"product\":10,\"js_shell\":4,\"no_server\":3,\"marginal\":1,\"rate_product\":10,\"rate_no_server\":33.3,\"window\":{\"count\":\"1000\"},\"floor_files\":[],\"marginal_landings\":[]}';\n");
	%SETTINGS = ();
	$SETTINGS{ setting_key('__president', 'refresh_rate_cadence') } = 'daily';
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		return $SETTINGS{ setting_key($a->{'app'}, $a->{'setting'}, $a->{'device'}) };
	};
	local *subs::setting_setter = sub {
		my ($a) = @_;
		$SETTINGS{ setting_key($a->{'app'}, $a->{'setting'}, $a->{'device'}) } = $a->{'value'};
		return 1;
	};
	local *subs::ai_house_me = sub { 'me' };
	local *subs::rightNow = sub { $now };
	local *subs::home = sub { $dir };
	local *subs::minion_grabber = sub { return bless {}, 'FakeMinion' };
	local *subs::log_writer = sub { return 1 };

	ok(subs::refresh_rate_run({ reason => 'test' }), 'a run banks a report');
	my $saved = eval { JSON::PP::decode_json($SETTINGS{ setting_key('__president', 'refresh_rate_report', 'me') }) } || {};
	is($saved->{'product'}, 10, 'the script report is banked');
	is($saved->{'ok'}, 1, 'the banked report is marked ok');
	is($saved->{'reason'}, 'test', 'the banked report keeps the reason');
	is($saved->{'at'}, $now, 'the banked report carries the run time');

	# A failing script banks the failure and does not claim a success.
	write_file("$dir/scripts/refresh_rate.pl", "#!/usr/bin/perl\nexit 2;\n");
	is(subs::refresh_rate_run({ reason => 'test' }), 0, 'a failing script does not bank a success');
	my $failed = eval { JSON::PP::decode_json($SETTINGS{ setting_key('__president', 'refresh_rate_report', 'me') }) } || {};
	is($failed->{'ok'}, 0, 'the failure is recorded');
	like($failed->{'error'}, qr/did not return a report/, 'the failure says why');
}

# --- wiring ----------------------------------------------------------------

unless (defined &subs::provides) { require JawnOS::Domain::Loader }
for my $sub (qw(refresh_rate_enabled refresh_rate_cadence refresh_rate_interval refresh_rate_count refresh_rate_report refresh_rate_bank refresh_rate_next refresh_rate_due refresh_rate_tick refresh_rate_run)) {
	ok(subs::provides($sub), "$sub is registered in the domain loader");
}

my $jobs = read_file("$root/perl/jobs.pl");
like($jobs, qr/refresh_rate_tick/, 'the slow loop calls the refresh-rate tick');

# --- the Sys card ----------------------------------------------------------

my $controller = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
like($controller, qr/^sub action_19403\b/m, 'the controller has the run action');
like($controller, qr/refresh_rate => &subs::refresh_rate_report\(\)/, 'the Sys panel renders the banked report');
like($controller, qr/refresh_rate_enabled =>/, 'the Sys panel renders the switch');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_configure4.pm");
like($routes, qr/\b19403\b[^\n]*\/manager\/configure\/refresh_rate\/run/, 'the run route reaches the action');

my $tpl = read_file("$root/templates/configure/system_setting_list.html.ep");
like($tpl, qr/Refresh rate/, 'the Sys panel draws the card');
like($tpl, qr/refresh_rate_enabled/, 'the card draws the switch');
like($tpl, qr/refresh_rate_cadence/, 'the card draws the cadence');
like($tpl, qr/refresh_rate_run/, 'the card draws Run report now');
like($tpl, qr/floor_files/, 'the card shows the floor files');

my $js = read_file("$root/public/js/manager/configure/14_guide_audit.js");
like($js, qr/\.refresh_rate_run/, 'the script posts a run');
like($js, qr/\.refresh_rate_cadence/, 'the script saves the cadence');
like($js, qr/\.refresh_rate_enabled/, 'the script saves the switch');

my $help = read_file("$root/perl/help/topics_configure.pl");
like($help, qr/A Refresh rate card sits below the persona audit/, 'the Sys help explains the card');

done_testing();
