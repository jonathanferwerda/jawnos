# tests-for: lib/JawnOS/Domain/PowerLog.pm lib/JawnOS/Controller/manager_ws.pm public/js/manager/manager/05_start_menu.js
# covers:    the WebUI presence signal for the power log: open/close intervals
#            are idempotent and keep the presence cache until the last visible
#            tab closes, the socket handler accepts the visibility frame and
#            closes on socket finish, the browser sends visibility changes, and
#            the 60s sample's webui_visible state rolls into bucket hours and
#            the WebUI on/off drain split.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/PowerLog.pm";

my $NOW = 1_799_971_200_000;
my %CACHE;
my $cache_key = sub { my ($p) = @_; return ($p->{'context'} // '') . ':' . ($p->{'subcontext'} // ''); };
local *subs::cache_get = sub { my ($p) = @_; return $CACHE{$cache_key->($p)}; };
local *subs::cache_set = sub { my ($p, $v) = @_; $CACHE{$cache_key->($p)} = $v; return 1; };
local *subs::rightNow = sub { $NOW };
local *subs::jawn_version = sub { '0.1.9999' };
local *subs::signatorial_designer = sub { 'SIG_TEST' };
local *subs::machine_hostname = sub { 'test-host' };
local *subs::device_setter = sub { 'computer' };
local *subs::power_plan_valid = sub { my $p = shift; return (defined $p && $p =~ /^(?:auto|saver|balanced|performance)$/) ? 1 : 0; };
local *subs::device_call = sub { { screen_on => 1, battery_saver => 0, thermal_status => 0 } };

my $schema = read_file("$root/database/schema.sql");
my ($block) = $schema =~ /(-- Battery and power log.*)\z/s;
my ($fh, $dbfile) = tempfile('jawnos-presence-XXXXXX', TMPDIR => 1, UNLINK => 1);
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

# --- open/close and idempotency ----------------------------------------------
my $o1 = subs::power_log_presence_open({ device => 'SIG_TEST', device_id => 'dev1', browser_tab_id => 'tab1', app => 'start_menu' });
ok($o1->{'ok'}, 'a visible tab opens a presence interval');
is($CACHE{'presence:SIG_TEST'}, 1, 'the presence cache says visible');
is($db->query('select count(*) as c from webui_presence where ended_at is null')->hashes->[0]->{'c'}, 1, 'one open row is written');
my $o1b = subs::power_log_presence_open({ device => 'SIG_TEST', device_id => 'dev1', browser_tab_id => 'tab1' });
ok($o1b->{'reused'}, 'a repeat visible frame reuses the open interval');
is($db->query('select count(*) as c from webui_presence')->hashes->[0]->{'c'}, 1, 'no duplicate row is made');
my $o2 = subs::power_log_presence_open({ device => 'SIG_TEST', device_id => 'dev2', browser_tab_id => 'tab2' });
is($db->query('select count(*) as c from webui_presence where ended_at is null')->hashes->[0]->{'c'}, 2, 'a second tab opens its own interval');
my $c1 = subs::power_log_presence_close({ device => 'SIG_TEST', browser_tab_id => 'tab1', now => $NOW + 30_000 });
is($c1->{'closed'}, 1, 'closing one tab closes its interval');
is($c1->{'still_visible'}, 1, 'a second visible tab keeps the cache visible');
is($CACHE{'presence:SIG_TEST'}, 1, 'the cache stays on while another tab is visible');
my $c2 = subs::power_log_presence_close({ device => 'SIG_TEST', browser_tab_id => 'tab2', now => $NOW + 60_000 });
is($c2->{'still_visible'}, 0, 'closing the last tab leaves nothing open');
is($CACHE{'presence:SIG_TEST'}, 0, 'the cache turns off once no tab is visible');
is($db->query('select count(*) as c from webui_presence where ended_at is null')->hashes->[0]->{'c'}, 0, 'no open row remains');

# --- the 60s sample picks up the presence cache and rolls it up --------------
my @ticks = ( [ 0, 80, 1 ], [ 60_000, 79, 1 ], [ 120_000, 78, 0 ], [ 180_000, 77, 0 ] );
foreach my $t ( @ticks ) {
	my ($off, $pct, $vis) = @{$t};
	$CACHE{'presence:SIG_TEST'} = $vis;
	my $res = subs::power_log_tick({
		device => 'SIG_TEST', device_name => 'test-host', version => '0.1.9999', now => $NOW + $off,
		force => 1,
		battery => { percentage => $pct, status => 'Discharging', source => 'sysfs' },
		usage => { cpu => 10, cpu_scope => 'system', mem => 40, cores => 4 },
		applied => { plan => 'balanced', source => 'battery', limit => 100, boost => 0 },
		cpu => { governor => 'schedutil' },
		phone_state => {},
	});
	ok($res->{'inserted'}, "tick at +${off}ms records a sample");
}
my $raw = $db->query('select webui_visible from power_sample where device = ? order by cast(at as integer) asc', 'SIG_TEST')->hashes;
is_deeply([ map { $_->{'webui_visible'} } @{$raw} ], [ 1, 1, 0, 0 ], 'webui_visible follows the presence cache');
my $buckets = subs::power_log_build_buckets(
	$db->query('select * from power_sample where device = ? order by cast(at as integer) asc', 'SIG_TEST')->hashes,
	'15m'
);
is(scalar @{$buckets}, 1, 'the four samples make one 15m bucket');
my $b = $buckets->[0];
ok(($b->{'webui_on_hours'} || 0) > 0, 'the visible intervals add WebUI-on hours');
is($b->{'drop_pct'}, 3, 'the discharging drop is accumulated');
is($b->{'drop_webui_on'}, 2, 'the first two one-percent drops are WebUI-on');
is($b->{'drop_webui_off'}, 1, 'the last one-percent drop is WebUI-off');
ok(abs($b->{'discharge_webui_on'} - 2 / 60) < 0.0001, 'two minutes of discharging were WebUI-on');
ok(abs($b->{'discharge_webui_off'} - 1 / 60) < 0.0001, 'one minute of discharging was WebUI-off');

# --- a screen-off phone WebView keeps presence "visible" (Android never
#     fires visibilitychange), but handset screen state is authoritative:
#     screen_on=0 forces the recorded sample hidden (job 00000450) -----------
$CACHE{'presence:SIG_TEST'} = 1;
my $off_tick = subs::power_log_tick({
	battery => { percentage => 60, status => 'Discharging', source => 'bridge' },
	applied => { plan => 'balanced', source => 'battery', limit => 100, boost => 0 },
	cpu => { governor => 'schedutil' },
	device => 'SIG_TEST', device_name => 'test-phone', version => '0.1.9999',
	now => $NOW + 240_000, force => 1,
	phone_state => { screen_on => 0, battery_saver => 0, thermal_status => 0 },
	usage => { cpu => 10, cpu_scope => 'system', mem => 40, cores => 4 },
});
ok($off_tick->{'inserted'}, 'a screen-off phone tick records a sample');
my $row_off = $db->query('select screen_on, webui_visible, power_source, power_plan from power_sample where device = ? order by cast(at as integer) desc limit 1', 'SIG_TEST')->hashes->[0];
is($row_off->{'screen_on'}, 0, 'the handset screen is recorded off');
is($row_off->{'webui_visible'}, 0, 'a screen-off phone WebUI is hidden despite stale presence');
is($row_off->{'power_source'}, 'battery', 'the bridge phone derives its own battery source');
is($row_off->{'power_plan'}, undef, 'a mobile sample records no laptop power plan');

$CACHE{'presence:SIG_TEST'} = 1;
my $on_tick = subs::power_log_tick({
	battery => { percentage => 59, status => 'Discharging', source => 'bridge' },
	applied => { plan => 'balanced', source => 'battery', limit => 100, boost => 0 },
	cpu => { governor => 'schedutil' },
	device => 'SIG_TEST', device_name => 'test-phone', version => '0.1.9999',
	now => $NOW + 300_000, force => 1,
	phone_state => { screen_on => 1, battery_saver => 0, thermal_status => 0 },
	usage => { cpu => 10, cpu_scope => 'system', mem => 40, cores => 4 },
});
ok($on_tick->{'inserted'}, 'a screen-on phone tick records a sample');
my $row_on = $db->query('select screen_on, webui_visible from power_sample where device = ? order by cast(at as integer) desc limit 1', 'SIG_TEST')->hashes->[0];
is($row_on->{'screen_on'}, 1, 'the handset screen is recorded on');
is($row_on->{'webui_visible'}, 1, 'with the screen on, visible presence stands');

# --- the socket and browser wiring -------------------------------------------
my $ws = read_file("$root/lib/JawnOS/Controller/manager_ws.pm");
my $js = read_file("$root/public/js/manager/manager/05_start_menu.js");
my $power_log = read_file("$root/lib/JawnOS/Domain/PowerLog.pm");
like($ws, qr/type'\} \|\| ''\) eq 'webui_visibility'/, 'the socket accepts the webui_visibility frame');
like($ws, qr/sub webui_visibility_record/, 'the handler has a record helper');
like($ws, qr/power_log_presence_open/, 'a visible frame opens presence');
like($ws, qr/power_log_presence_close/, 'a hidden frame closes presence');
like($ws, qr/eval \{ &subs::power_log_presence_close\(\{ browser_tab_id => \$browser_tab_id \}\) \}/,
	'a socket finish closes the tab presence');
like($js, qr/type: 'webui_visibility'/, 'the browser sends the visibility frame');
like($js, qr/addEventListener\('visibilitychange', jawnosPresenceSync\)/, 'the browser listens to visibilitychange');
like($js, qr/addEventListener\('pagehide'/, 'the browser sends hidden on pagehide');
like($js, qr/setInterval\(function\(\) \{[\s\S]{0,80}jawnosPresenceSync/, 'a periodic re-send covers a reconnect');
like($power_log, qr/sub power_log_presence_open/, 'PowerLog owns the presence open');
like($power_log, qr/ended_at is null and device = \? and browser_tab_id = \?/, 'presence open is idempotent per tab');

done_testing();
