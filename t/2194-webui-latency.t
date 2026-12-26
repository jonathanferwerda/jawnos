# tests-for: public/js/manager/webui_latency.js public/js/manager/manager/09_app_back.js public/js/manager/websocket/01_message_handler.js lib/JawnOS/Manager/Core1_tables_hooks.pm scripts/power_log_retention.pl lib/JawnOS/Controller/manager_misc.pm public/js/manager/monitor.js lib/JawnOS/Domain/PowerLog.pm public/js/manager/taskbar_power.js
# covers:    the WebUI interaction latency log: the browser measures appointment
#            window opens, recording an appointment until the appointment_header
#            shows the new timestamp, and other window opens; the server records
#            them into webui_latency, condenses a general latency into the
#            power_bucket latency fields, and the Process Monitor health/history
#            reads it. Also pins the history graph's logged-extent time scope.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(decode_json);
use Mojo::SQLite;
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/PowerLog.pm";

my $NOW = 1_799_971_200_000;
my $HOUR = 3_600_000;
my $base = 1_799_971_200_000;
local *subs::rightNow = sub { $NOW };
local *subs::jawn_version = sub { '0.1.9999' };
local *subs::signatorial_designer = sub { 'SIG_TEST' };
local *subs::machine_hostname = sub { 'test-host' };

# --- the latency fields travel through bucket building and coarsening --------
my @samples;
for my $i ( 0 .. 15 ) {
	push @samples, {
		device => 'SIG_TEST', device_name => 'test-host', kind => 'machine', version => '0.1.9999',
		at => $base + $i * 60_000, pct => 80 - $i / 60, status => 'discharging',
		screen_on => 1, webui_visible => 1, power_plan => 'balanced', power_source => 'battery',
		cpu_pct => 10, mem_pct => 40,
	};
}
my @events = (
	{ device => 'SIG_TEST', device_name => 'test-host', kind => 'appointment_open', ms => 120, at => $base + 10_000, version => '0.1.9999' },
	{ device => 'SIG_TEST', device_name => 'test-host', kind => 'appointment_record', ms => 240, at => $base + 20_000, version => '0.1.9999' },
	{ device => 'SIG_TEST', device_name => 'test-host', kind => 'window_open', ms => 60, at => $base + 16 * 60_000, version => '0.1.9999' },
);
my $b15 = subs::power_log_build_buckets(\@samples, '15m');
$b15 = subs::power_log_attach_latency($b15, \@events, '15m');
is(scalar @{$b15}, 2, 'the samples make two 15m buckets');
is($b15->[0]{'latency_n'}, 2, 'the first bucket counts its two measured interactions');
is($b15->[0]{'latency_ms'}, 180, 'the condensed latency is their average in ms');
is($b15->[0]{'latency_max'}, 240, 'the slowest interaction is kept');
my $k0 = decode_json($b15->[0]{'latency_kinds'});
is($k0->{'appointment_open'}{'n'}, 1, 'the appointment-open kind is recorded');
is($k0->{'appointment_open'}{'total_ms'}, 120, 'its total is kept');
is($k0->{'appointment_record'}{'n'}, 1, 'the appointment-record kind is recorded');
is($b15->[1]{'latency_ms'}, 60, 'the next bucket holds the window-open latency');
my $hsum = subs::power_log_history_summary($b15, $base, $base + 7_200_000);
is($hsum->{'summary'}{'latency_n'}, 3, 'the summary counts every measured interaction');
is($hsum->{'summary'}{'latency_ms'}, 140, 'the summary condenses them into one general latency');
is($hsum->{'summary'}{'latency_max'}, 240, 'the summary keeps the slowest interaction');
is($hsum->{'summary'}{'latency_kinds'}{'window_open'}{'ms'}, 60, 'the summary breaks the latency down by kind');
my $b1h = subs::power_log_coarsen_buckets($b15, '1h');
is($b1h->[0]{'latency_n'}, 3, 'coarsening keeps the latency count');
is($b1h->[0]{'latency_ms'}, 140, 'coarsening keeps the condensed latency');
is($b1h->[0]{'latency_max'}, 240, 'coarsening keeps the maximum');

# --- the DB-backed record, bucket update, summary and prune ------------------
my $schema = read_file("$root/database/schema.sql");
my ($block) = $schema =~ /(-- Battery and power log.*)\z/s;
ok(defined $block, 'schema.sql carries the power log block');
like($block, qr/create table if not exists webui_latency/i, 'schema defines the raw webui_latency table');
like($block, qr/latency_kinds LONGTEXT/, 'power_bucket carries the condensed latency columns');
my ($fh, $dbfile) = tempfile('jawnos-latency-XXXXXX', TMPDIR => 1, UNLINK => 1);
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

my $r1 = subs::webui_latency_record({ kind => 'appointment_open', app => 'health', ms => 150, at => $NOW, browser_tab_id => 'tab1', device_id => 'dev1' });
ok($r1->{'ok'}, 'an appointment-open latency is recorded');
my $r2 = subs::webui_latency_record({ kind => 'appointment_record', app => 'health', ms => 250, at => $NOW + 1000 });
ok($r2->{'ok'}, 'an appointment-record latency is recorded');
my $r3 = subs::webui_latency_record({ kind => 'window_open', app => 'notes', ms => 50, at => $NOW + 2000 });
ok($r3->{'ok'}, 'a window-open latency is recorded');
my $bad = subs::webui_latency_record({ kind => 'nonsense', ms => 10 });
is($bad->{'ok'}, 0, 'an unknown latency kind is refused');
my $raw = $db->query('select * from webui_latency order by cast(at as integer) asc')->hashes;
is(scalar @{$raw}, 3, 'three raw latency rows are stored');
is($raw->[0]{'kind'}, 'appointment_open', 'the raw row keeps its kind');
is($raw->[0]{'version'}, '0.1.9999', 'the raw row carries the version stamp');
my $bucket = $db->query("select * from power_bucket where device = 'SIG_TEST' and tier = '15m'")->hashes->[0];
ok(ref $bucket eq 'HASH', 'the recording updates its 15m power_bucket at once');
is($bucket->{'latency_n'}, 3, 'the bucket counts the three interactions');
is($bucket->{'latency_ms'}, 150, 'the bucket carries the general latency');
is($bucket->{'latency_max'}, 250, 'the bucket carries the slowest interaction');
my $bucket1h = $db->query("select * from power_bucket where device = 'SIG_TEST' and tier = '1h'")->hashes->[0];
ok(ref $bucket1h eq 'HASH' && $bucket1h->{'latency_n'} == 3, 'the hourly bucket also sees the interactions');
my $bucket6h = $db->query("select * from power_bucket where device = 'SIG_TEST' and tier = '6h'")->hashes->[0];
ok(ref $bucket6h eq 'HASH' && $bucket6h->{'latency_ms'} == 150, 'the 6h bucket also sees the general latency');
my $buckinds = decode_json($bucket->{'latency_kinds'});
is($buckinds->{'appointment_record'}{'n'}, 1, 'the bucket keeps the per-kind breakdown');
my $sum = subs::webui_latency_summary({ since => $NOW - 600_000, to => $NOW + 60_000 });
is($sum->{'latency_n'}, 3, 'the summary counts the recent interactions');
is($sum->{'latency_ms'}, 150, 'the summary gives the general latency');
is($sum->{'latency_kinds'}{'window_open'}{'ms'}, 50, 'the summary gives the per-kind average');

my $pruned = subs::power_log_prune({ now => $NOW + 30 * 86_400_000 });
ok($pruned->{'deleted'}{'webui_latency'} >= 3, 'raw latency rows follow the raw retention');

my $r4 = subs::webui_latency_record({ kind => 'page_load', app => 'webui', ms => 320, at => $NOW + 40_000 });
ok($r4->{'ok'}, 'a page-load latency is recorded');
is($r4->{'kind'}, 'page_load', 'page_load is an accepted latency kind');
my $page_row = $db->query("select * from webui_latency where kind = 'page_load' order by cast(at as integer) desc limit 1")->hashes->[0];
is($page_row->{'ms'}, 320, 'the page-load row keeps its timing');
my $page_sum = subs::webui_latency_summary({ since => $NOW - 600_000, to => $NOW + 120_000 });
is($page_sum->{'latency_kinds'}{'page_load'}{'n'}, 1, 'the summary breaks out page load');
is($page_sum->{'latency_kinds'}{'page_load'}{'ms'}, 320, 'the page-load average is kept');

# --- the browser, route, controller, bundle and UI wiring --------------------
my $hooks = read_file("$root/perl/gb/01_state_and_defaults.pl");
like($hooks, qr/webui_latency/, 'webui_latency is on the local-only forbidden list');
my $routes = read_file("$root/lib/JawnOS/Routes/manager_power.pm");
like($routes, qr/\[\s*58401\s*,\s*'post'\s*,\s*'\/manager\/webui_latency'\s*,\s*'action_58401'\s*\]/,
	'the latency route is registered');
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_power.pm");
like($ctrl, qr/sub action_58401/, 'the latency route has its controller action');
like($ctrl, qr/webui_latency_record/, 'the controller records latency events');
my $misc = read_file("$root/lib/JawnOS/Controller/manager_misc.pm");
like($misc, qr/latency => \(eval \{ &subs::webui_latency_summary/, 'the live health payload carries the general latency');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/webui_latency_record webui_latency_summary/, 'the domain loader exposes the latency subs');
like($loader, qr/power_log_attach_latency/, 'the domain loader exposes the bucket attach sub');
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core, qr{/js/manager/webui_latency\.js}, 'the manager bundle includes the latency script');
my $js = read_file("$root/public/js/manager/webui_latency.js");
like($js, qr/jawnosLatencyRecordStart/, 'the script starts the record-to-header timer');
like($js, qr/jawnosLatencyHeaderApplied/, 'the script ends the timer when the header updates');
like($js, qr/kind = 'window_open'/, 'the script measures other window opens');
like($js, qr/kind: 'page_load'/, 'the script reports page-load latency');
like($js, qr/defer: true/, 'page-load timing waits for a later batched drain instead of arming its own POST');
like($js, qr/jawnosLatencyFlush/, 'the latency queue exposes a drain hook for an existing periodic timer');
like($js, qr/kind: 'appointment_record'/, 'the script reports the record-to-header latency');
like($js, qr{/manager/webui_latency}, 'the script posts to the latency route');
my $app_back = read_file("$root/public/js/manager/manager/09_app_back.js");
like($app_back, qr/kind: 'appointment_open'/, 'the appointment opener reports its open latency');
like($app_back, qr/jawnosLatencyRecordStart/, 'the record press starts the header timer');
my $ws = read_file("$root/public/js/manager/websocket/01_message_handler.js");
like($ws, qr/jawnosLatencyHeaderApplied/, 'the header apply reports the new timestamp latency');
my $monitor_js = read_file("$root/public/js/manager/monitor.js");
like($monitor_js, qr/function monitorHistoryLatencyChart/, 'Process Monitor draws the latency chart');
like($monitor_js, qr/monitorHistMs\(s\.latency_ms\)/, 'Process Monitor shows the general latency tile');
like($monitor_js, qr/page_load: 'Page load'/, 'Process Monitor labels the page-load latency tile');

my $taskbar_power = read_file("$root/public/js/manager/taskbar_power.js");
like($taskbar_power, qr/jawnosLatencyFlush/, 'the 60s power timer drains the deferred latency queue');
like($monitor_js, qr/if \(from < dataFrom\) \{ from = dataFrom; \}/, 'the history plot clamps the start to the logged extent');
like($monitor_js, qr/if \(dataTo !== null && to > dataTo\) \{ to = dataTo; \}/, 'the history plot clamps the end to the logged extent');
my $tmpl = read_file("$root/templates/monitor/monitor.html.ep");
like($tmpl, qr/data-h="latency"/, 'the health strip shows the latency item');
like($tmpl, qr/id="monitor_history_latency"/, 'the History view carries the latency chart');
my $help = read_file("$root/perl/help/topics_mail.pl");
like($help, qr/WebUI latency/, 'the Process Monitor help topic describes the latency log');

done_testing();
