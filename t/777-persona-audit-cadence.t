# tests-for: lib/JawnOS/Domain/PersonaAudit.pm lib/JawnOS/Domain/Loader.pm perl/jobs.pl scripts/persona_audit.pl lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm templates/configure/system_setting_list.html.ep public/js/manager/configure/14_guide_audit.js perl/help/topics_configure.pl
# covers:    The persona audit's schedule. The cadence defaults to daily and can
#            be weekly, monthly or off; the due check honours the interval and a
#            failed attempt's five-minute backoff; the report is banked per
#            machine; a run executes scripts/persona_audit.pl --json and banks
#            its report; the slow loop calls the tick. The audit itself stays
#            read-only.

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
require "$root/lib/JawnOS/Domain/PersonaAudit.pm";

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
	is(subs::persona_audit_cadence(), 'daily', 'the cadence defaults to daily');
	is(subs::persona_audit_enabled(), 1, 'the schedule is on by default');

	$SETTINGS{ setting_key('__president', 'persona_audit_cadence') } = 'weekly';
	is(subs::persona_audit_cadence(), 'weekly', 'a weekly cadence is read');
	is(subs::persona_audit_interval('weekly'), 7 * 86400000, 'weekly is seven days');
	is(subs::persona_audit_interval('daily'), 86400 * 1000, 'daily is one day');
	is(subs::persona_audit_interval('monthly'), 30 * 86400000, 'monthly is thirty days');
	is(subs::persona_audit_interval('off'), 0, 'off has no interval');
	is(subs::persona_audit_days('monthly'), 30, 'a monthly run reads the month');
	is(subs::persona_audit_days('daily'), 7, 'a daily run reads the week');

	$SETTINGS{ setting_key('__president', 'persona_audit_cadence') } = 'off';
	is(subs::persona_audit_due(), 0, 'off is never due');
	is(subs::persona_audit_next(), 0, 'off has no next run');

	$SETTINGS{ setting_key('__president', 'persona_audit_cadence') } = 'daily';
	$SETTINGS{ setting_key('__president', 'persona_audit_enabled') } = 'off';
	is(subs::persona_audit_due(), 0, 'the master switch pauses the schedule');
	$SETTINGS{ setting_key('__president', 'persona_audit_enabled') } = 'on';
	is(subs::persona_audit_enabled(), 1, 'the master switch turns it back on');

	# --- due ---------------------------------------------------------------
	is(subs::persona_audit_due(), 1, 'no report is due');
	$SETTINGS{ setting_key('__president', 'persona_audit_report', 'me') } = JSON::PP::encode_json({ at => $now - 1000, ok => 1 });
	is(subs::persona_audit_due(), 0, 'a fresh report is not due');
	is(subs::persona_audit_next(), $now - 1000 + 86400000, 'the next run is one day after the last');
	$SETTINGS{ setting_key('__president', 'persona_audit_report', 'me') } = JSON::PP::encode_json({ at => $now - 2 * 86400000, ok => 1 });
	is(subs::persona_audit_due(), 1, 'an old report is due');
	$SETTINGS{ setting_key('__president', 'persona_audit_report', 'me') } = JSON::PP::encode_json({ attempt => $now - 60000, ok => 0 });
	is(subs::persona_audit_due(), 0, 'a failed attempt is not retried inside five minutes');

	# --- bank + report -----------------------------------------------------
	$SETTINGS{ setting_key('__president', 'persona_audit_report', 'me') } = undef;
	ok(subs::persona_audit_bank({ at => $now, ok => 1, turns => 4 }), 'a report banks');
	my $read = subs::persona_audit_report();
	is($read->{'turns'}, 4, 'the report reads back');
	is($read->{'machine'}, 'me', 'the report names the machine');
}

# --- a run banks the script's report ----------------------------------------

{
	my $dir = tempdir(CLEANUP => 1);
	make_path("$dir/scripts");
	write_file("$dir/scripts/persona_audit.pl", "#!/usr/bin/perl\nprint '{\"turns\":3,\"rate\":40,\"ok\":1}';\n");
	%SETTINGS = ();
	$SETTINGS{ setting_key('__president', 'persona_audit_cadence') } = 'daily';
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

	ok(subs::persona_audit_run({ reason => 'test' }), 'a run banks a report');
	my $saved = eval { JSON::PP::decode_json($SETTINGS{ setting_key('__president', 'persona_audit_report', 'me') }) } || {};
	is($saved->{'turns'}, 3, 'the script report is banked');
	is($saved->{'ok'}, 1, 'the banked report is marked ok');
	is($saved->{'reason'}, 'test', 'the banked report keeps the reason');
	is($saved->{'at'}, $now, 'the banked report carries the run time');

	# A failing script banks the failure and does not claim a success.
	write_file("$dir/scripts/persona_audit.pl", "#!/usr/bin/perl\nexit 2;\n");
	is(subs::persona_audit_run({ reason => 'test' }), 0, 'a failing script does not bank a success');
	my $failed = eval { JSON::PP::decode_json($SETTINGS{ setting_key('__president', 'persona_audit_report', 'me') }) } || {};
	is($failed->{'ok'}, 0, 'the failure is recorded');
	like($failed->{'error'}, qr/did not return a report/, 'the failure says why');
}

# --- wiring ----------------------------------------------------------------

unless (defined &subs::provides) { require JawnOS::Domain::Loader }
for my $sub (qw(persona_audit_enabled persona_audit_cadence persona_audit_interval persona_audit_days persona_audit_report persona_audit_bank persona_audit_next persona_audit_due persona_audit_tick persona_audit_run)) {
	ok(subs::provides($sub), "$sub is registered in the domain loader");
}

my $jobs = read_file("$root/perl/jobs.pl");
like($jobs, qr/persona_audit_tick/, 'the slow loop calls the persona audit tick');

# --- the Sys card ----------------------------------------------------------

my $controller = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
like($controller, qr/^sub action_19402\b/m, 'the controller has the run action');
like($controller, qr/persona_audit => &subs::persona_audit_report\(\)/, 'the Sys panel renders the banked report');
like($controller, qr/persona_audit_enabled =>/, 'the Sys panel renders the switch');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_configure4.pm");
like($routes, qr/\b19402\b[^\n]*\/manager\/configure\/persona_audit\/run/, 'the run route reaches the action');

my $tpl = read_file("$root/templates/configure/system_setting_list.html.ep");
like($tpl, qr/Persona audit/, 'the Sys panel draws the card');
like($tpl, qr/persona_audit_enabled/, 'the card draws the switch');
like($tpl, qr/persona_audit_cadence/, 'the card draws the cadence');
like($tpl, qr/persona_audit_run/, 'the card draws Run audit now');
like($tpl, qr/neediness/, 'the card shows the neediness scan');

my $js = read_file("$root/public/js/manager/configure/14_guide_audit.js");
like($js, qr/\.persona_audit_run/, 'the script posts a run');
like($js, qr/\.persona_audit_cadence/, 'the script saves the cadence');
like($js, qr/\.persona_audit_enabled/, 'the script saves the switch');

my $help = read_file("$root/perl/help/topics_configure.pl");
like($help, qr/A Persona audit sits below it/, 'the Sys help explains the card');

done_testing();
