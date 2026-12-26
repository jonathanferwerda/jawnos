# tests-for: lib/JawnOS/Controller/manager_power.pm lib/JawnOS/Routes/manager_power.pm lib/JawnOS/Controller/manager_misc.pm templates/monitor/monitor.html.ep public/js/manager/monitor.js perl/help/topics_mail.pl lib/JawnOS/Domain/PowerLog.pm
# covers:    the History route and view: the 7-day calculation returns the
#            summary, PPH splits, plan/source seconds, version and takeoff
#            marker; the route row and device-key resolution; Process Monitor's
#            History controls, template and chart script; the process_monitor
#            opener accepts a target/device/view; and the help topic describes
#            the History view.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/PowerLog.pm";

my $base = 1_799_971_200_000;
my $HOUR = 3_600_000;
my $NOW = $base + 30 * $HOUR;
local *subs::rightNow = sub { $NOW };
local *subs::jawn_version = sub { '0.1.9999' };
local *subs::signatorial_designer = sub { 'SIG_TEST' };

my $schema = read_file("$root/database/schema.sql");
my ($block) = $schema =~ /(-- Battery and power log.*)\z/s;
my ($fh, $dbfile) = tempfile('jawnos-history-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
foreach my $stmt ( split /;\s*\n/, $block ) {
	next unless $stmt =~ /create\s+(?:table|index)/i;
	$db->query($stmt);
}
my @st = stat($dbfile);
local $gb::database_holder = {
	server_time => $NOW, database => $dbfile, db => $db, dbh => $db->dbh,
	sql => $sql, pid => $$, dev => $st[0], ino => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Key.pm' unless defined &subs::db_query;

# 26 hours at 15-minute samples: the first 24 hours drain at 2%/h (0.5 per
# sample), the last two at 5%/h (1.25 per sample). That is the takeoff.
my @samples;
for my $h ( 0 .. 25 ) {
	my $pph = $h < 24 ? 2 : 5;
	for my $q ( 0 .. 3 ) {
		my $t = $h + $q / 4;
		push @samples, {
			device => 'SIG_TEST', device_name => 'test-host', kind => 'machine',
			version => '0.1.9999', at => $base + $t * $HOUR,
			pct => 90 - $pph * $t, status => 'discharging',
			screen_on => $q < 2 ? 1 : 0, webui_visible => $q == 0 ? 1 : 0,
			power_plan => $h < 24 ? 'balanced' : 'saver', power_source => 'battery',
			cpu_pct => 10, mem_pct => 40,
		};
	}
}
my $built = subs::power_log_build_buckets(\@samples, '1h', now => $NOW);
my $upserted = subs::power_log_upsert_buckets($built, $NOW);
ok($upserted > 20, 'the fixture buckets were written');
my $hist = subs::power_log_history('SIG_TEST', {
	from => $base, to => $base + 26 * $HOUR, tier => '1h',
});
ok($hist->{'ok'}, 'the history read answers');
is($hist->{'device'}, 'SIG_TEST', 'it names the device');
is($hist->{'device_name'}, 'test-host', 'it names the host');
is($hist->{'tier'}, '1h', 'it reports the tier used');
is($hist->{'version'}, '0.1.9999', 'it names the recording version');
is(scalar @{$hist->{'buckets'}}, 26, '26 one-hour buckets are returned');
my $sum = $hist->{'summary'};
is($sum->{'takeoff'}{'at'}, $base + 24 * $HOUR, 'the takeoff marker lands at the first elevated hour');
is($sum->{'takeoff'}{'baseline'}, 2, 'its baseline is the first-day median');
is($sum->{'takeoff'}{'pph'}, 5, 'its peak rate is the elevated rate');
is($sum->{'takeoff'}{'ratio'}, 2.5, 'its ratio is shown');
is($sum->{'version'}, '0.1.9999', 'the summary carries the version');
is(scalar @{$hist->{'notable'}}, 1, 'one notable run is listed');
ok($sum->{'pph'} > 2 && $sum->{'pph'} < 5, 'the range PPH blends the baseline and the elevated hours');
ok(defined $sum->{'pph_24h'}, 'the last 24 hours PPH is present');
ok(abs(($sum->{'pph_screen_on'} // 0) - ($sum->{'pph'} // 0)) < 0.05, 'the screen-on and overall rates match when every hour has both states');
ok(abs($sum->{'plan_seconds'}{'balanced'} - 24 * 3600) < 30, 'the balanced plan time is 24 hours');
ok(abs($sum->{'plan_seconds'}{'saver'} - 1.75 * 3600) < 30, 'the saver plan time is 1.75 hours');
ok(abs($sum->{'source_seconds'}{'battery'} - 25.75 * 3600) < 30, 'the battery source time is 25.75 hours');
my ($b0) = @{$hist->{'buckets'}};
ok(defined $b0->{'pph'}, 'each bucket carries its PPH');
is($b0->{'version'}, '0.1.9999', 'each bucket carries the version');
ok(defined $b0->{'battery_start'} && defined $b0->{'battery_end'}, 'each bucket carries the battery range');
ok(defined $b0->{'cpu_avg'} && defined $b0->{'cpu_max'}, 'each bucket carries CPU figures');

# A board card has its own key and uses the same calculation.
my $board_hist = subs::power_log_history('CHIP1', { from => $base, to => $NOW, range => 7 });
ok($board_hist->{'ok'}, 'a board history read answers even when empty');
is(scalar @{$board_hist->{'buckets'}}, 0, 'an unrecorded board has no buckets');

# --- route, controller, template and script wiring ---------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_power.pm");
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_power.pm");
my $misc = read_file("$root/lib/JawnOS/Controller/manager_misc.pm");
my $tmpl = read_file("$root/templates/monitor/monitor.html.ep");
my $js = read_file("$root/public/js/manager/monitor.js");
my $help = read_file("$root/perl/help/topics_mail.pl");
like($routes, qr/\[\s*58400\s*,\s*'get'\s*,\s*'\/manager\/power\/history'\s*,\s*'action_58400'\s*\]/,
	'the history route is registered to action_58400');
like($ctrl, qr/^\s*sub\s+action_58400\b/m, 'action_58400 exists');
like($ctrl, qr/sub power_history_device_key/, 'the device key resolver exists');
like($ctrl, qr/signatorial from remote_machines where uuid = \?/, 'a peer uuid resolves to its signatorial');
like($ctrl, qr/\$range \* 86_400_000/, 'a range in days becomes a from timestamp');
like($ctrl, qr/power_log_history\(\$device, \{ from => \$from, to => \$to, tier => \$tier \}\)/,
	'the route calls the power history calculation');
like($misc, qr/\$c->param\('view'\)/, 'the process monitor opener reads the view');
like($misc, qr/\$c->param\('device'\)/, 'the process monitor opener reads a history device');
like($misc, qr/monitor_view => \$view/, 'the view reaches the template');
like($misc, qr/monitor_history_device => \$history_device/, 'the history device reaches the template');

like($tmpl, qr/id="monitor_view_toggle"/, 'the template carries the History control');
like($tmpl, qr/data-view="<%= \$monitor_view %>"/, 'the template carries the initial view');
like($tmpl, qr/data-history-device="<%= \$monitor_history_device %>"/, 'the template carries the history device');
like($tmpl, qr/id="monitor_history_range"/, 'the template carries the range selector');
like($tmpl, qr/id="monitor_history_metric"/, 'the template carries the drain metric selector');
like($tmpl, qr/id="monitor_history_battery"/, 'the template carries the battery chart');
like($tmpl, qr/id="monitor_history_pph_chart"/, 'the template carries the drain chart');
like($tmpl, qr/id="monitor_history_activity"/, 'the template carries the activity chart');
like($tmpl, qr/id="monitor_history_plan"/, 'the template carries the plan chart');
like($tmpl, qr/pph_screen_off/, 'the drain selector offers screen-off drain');
like($tmpl, qr/pph_webui_on/, 'the drain selector offers WebUI-on drain');
like($tmpl, qr/subs::ui\('History'\)/, 'the History label is translatable');

like($js, qr/function monitorOpener\(opts\)/, 'the opener accepts options for a card press');
like($js, qr/data\.view = opts\.view/, 'the opener sends the requested view');
like($js, qr/data\.device = opts\.device/, 'the opener sends a board history device');
like($js, qr/function monitorShowHistory/, 'the History view can be toggled');
like($js, qr/url: '\/manager\/power\/history'/, 'the script calls the history route');
like($js, qr/function monitorHistoryBatteryChart/, 'the battery chart exists');
like($js, qr/function monitorHistoryPphChart/, 'the drain chart exists');
like($js, qr/function monitorHistoryActivityChart/, 'the activity chart exists');
like($js, qr/function monitorHistoryPlanChart/, 'the plan band exists');
like($js, qr/pph_screen_on/, 'the chart script knows the screen-on PPH');
like($js, qr/pph_webui_off/, 'the chart script knows the WebUI-off PPH');
like($js, qr/plan_seconds/, 'the chart script draws the plan seconds');
like($js, qr/source_seconds/, 'the chart script draws the source seconds');
like($js, qr/monitorHistoryDevice = String\(\$\('#monitor'\)\.attr\('data-history-device'\)/, 'the script reads the history device');
unlike($js, qr/monitorShowHistory\(String\(\$\('#monitor'\)\.attr\('data-view'\) \|\| ''\) === 'history', true\)/, 'the initial History view is not opened with the load skipped');
like($js, qr/if \(monitorHistoryMode && !skipLoad\) \{ monitorHistoryLoad\(\); \}/, 'the History view loads its data when it is shown');

like($help, qr/Process Monitor/, 'the Process Monitor help topic exists');
like($help, qr/Press History beside the Machine picker/, 'the help topic explains the History view');
like($help, qr/takeoff/i, 'the help topic explains the takeoff marker');
like($help, qr/15-minute, 1-hour and 6-hour summaries are kept for 30 days, 90 days and one year/,
	'the help topic explains the retention tiers');

done_testing();
