# tests-for: lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Routes/manager_configure.pm lib/JawnOS/Domain/Accessibility.pm templates/configure/accessibility.html.ep templates/configure/accessibility_list.html.ep public/js/manager/configure.js public/js/manager/configure/17_accessibility.js public/js/manager/configure/18_accessibility_sensors.js perl/help/topics_configure.pl
# covers:    The Accessibility Configure tab: its route table and actions call the
#            expected DeviceService methods through subs::device_call, degrade to
#            JSON bridge_unavailable when no phone answers, parse the saved config
#            JSON, and the template/JS draw the sensor groups, service controls,
#            on-demand reads and a hidden-aware auto-refresh timer.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $routes = read_file("$root/lib/JawnOS/Routes/manager_configure.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_configure.pm");
my $configure = read_file("$root/templates/configure/configure.html.ep");
my $template = read_file("$root/templates/configure/accessibility.html.ep");
my $list_template = read_file("$root/templates/configure/accessibility_list.html.ep");
my $configure_js = read_file("$root/public/js/manager/configure.js");
my $js = read_file("$root/public/js/manager/configure/18_accessibility_sensors.js");
my $js_services = read_file("$root/public/js/manager/configure/17_accessibility.js");
my $accessibility_domain = read_file("$root/lib/JawnOS/Domain/Accessibility.pm");
my $help = read_file("$root/perl/help/topics_configure.pl");
require "$root/lib/JawnOS/Domain/Accessibility.pm";

# --- route table -------------------------------------------------------------
my @expect_routes = (
	[99818, 'get',  '/manager/configure/accessibility_lister',        'action_99818'],
	[99819, 'get',  '/manager/configure/accessibility_state',         'action_99819'],
	[99820, 'get',  '/manager/configure/accessibility_sensors',       'action_99820'],
	[99821, 'get',  '/manager/configure/accessibility_sensor_list',   'action_99821'],
	[99822, 'post', '/manager/configure/accessibility_read_sensor',   'action_99822'],
	[99823, 'get',  '/manager/configure/accessibility_location',      'action_99823'],
	[99824, 'get',  '/manager/configure/accessibility_wifi_scan',     'action_99824'],
	[99825, 'post', '/manager/configure/accessibility_audio_level',   'action_99825'],
	[99826, 'post', '/manager/configure/accessibility_save',          'action_99826'],
	[99827, 'post', '/manager/configure/accessibility_open_settings', 'action_99827'],
	[99828, 'get',  '/manager/configure/accessibility_apps',          'action_99828'],
	[99829, 'post', '/manager/configure/accessibility_open_permissions', 'action_99829'],
);
for my $r (@expect_routes) {
	my ($id, $method, $path, $action) = @$r;
	like($routes, qr/\[\s*$id\s*,\s*'$method'\s*,\s*'\Q$path\E'\s*,\s*'$action'\s*\]/,
		"route $method $path is registered as $action");
	like($controller, qr/^sub \Q$action\E\b/m, "$action exists in the controller");
}

sub action_body {
	my ($name) = @_;
	my ($body) = $controller =~ /^sub \Q$name\E\b(.*?)(?=^sub \w+\b|\n1;\n)/ms;
	return $body // '';
}

like(action_body('action_99818'), qr/render\(template\s*=>\s*'configure\/accessibility'\)/,
	'the lister renders the Accessibility template directly');
unlike(action_body('action_99818'), qr/device_call|accessibility_bridge_hash\b/,
	'the lister never waits on the phone bridge');

like(action_body('action_99819'), qr/accessibility_bridge_hash\('accessibility\.get'/, 'state reads accessibility.get');
like(action_body('action_99819'), qr/accessibility_bridge_hash\('sensor\.snapshot'/, 'state reads a sensor snapshot');
like(action_body('action_99819'), qr/accessibility_bridge_hash\('sensor\.list'/, 'state reads the sensor inventory');
like(action_body('action_99819'), qr/inventory\s*=>\s*\$inventory/, 'state returns the raw inventory');
like(action_body('action_99819'), qr/sensors\s*=>\s*\$sensors/, 'state returns the inventory sensors array');
like(action_body('action_99819'), qr/unless \(defined \$accessibility \|\| defined \$snapshot\)/, 'state fails only when neither read answers');
unlike(action_body('action_99819'), qr/unless \(defined \$snapshot\)/, 'a failed sensor read does not blank the service status');
like(action_body('action_99819'), qr/sensors_ok\s*=>/, 'state marks whether the sensor read answered');
like(action_body('action_99819'), qr/accessibility_bridge_hash\('wifi\.info'/, 'state reads wifi.info');
like(action_body('action_99819'), qr/accessibility_bridge_hash\('device\.state'/, 'state reads device.state');

like(action_body('action_99820'), qr/accessibility_bridge_hash\('sensor\.snapshot'/, 'sensors route reads sensor.snapshot');
like(action_body('action_99820'), qr/accessibility_bridge_hash\('sensor\.list'/, 'sensors route reads the sensor inventory');
like(action_body('action_99820'), qr/inventory\s*=>\s*\$inventory/, 'sensors route returns the raw inventory');
like(action_body('action_99820'), qr/accessibility_bridge_hash\('wifi\.info'/, 'sensors route reads wifi.info');
like(action_body('action_99820'), qr/accessibility_bridge_hash\('device\.state'/, 'sensors route reads device.state');
like(action_body('action_99821'), qr/accessibility_bridge_hash\('sensor\.list'/, 'sensor list route reads sensor.list');
like(action_body('action_99822'), qr/accessibility_bridge_hash\('sensor\.read'/, 'read sensor route reads sensor.read');
like(action_body('action_99822'), qr/param\('type'\)/, 'read sensor takes a type');
like(action_body('action_99822'), qr/param\('name'\)/, 'read sensor takes an optional name');
like(action_body('action_99822'), qr/param\('exact_name'\)/, 'read sensor takes an optional exact name');
like(action_body('action_99822'), qr/param\('timeout_ms'\)/, 'read sensor takes an optional timeout');
like(action_body('action_99823'), qr/accessibility_bridge_hash\(\s*'location\.current'/, 'location route reads location.current');
like(action_body('action_99823'), qr/provider\s*=>\s*\$provider/, 'location route passes the provider');
like(action_body('action_99823'), qr/timeout_ms\s*=>\s*int\(\$timeout_ms\)/, 'location route passes a capped timeout');
like(action_body('action_99824'), qr/accessibility_bridge_hash\('wifi\.scan'/, 'wifi scan route reads wifi.scan');
like(action_body('action_99825'), qr/accessibility_bridge_hash\('audio\.level'/, 'audio route reads audio.level');
like(action_body('action_99826'), qr/decode_json\(\$raw\)/, 'save parses the config JSON');
like(action_body('action_99826'), qr/accessibility_bridge_hash\('accessibility\.set'\s*,\s*\{\s*config\s*=>\s*\$config\s*\}/,
	'save sends the parsed config to accessibility.set');
like(action_body('action_99827'), qr/accessibility_bridge_hash\('accessibility\.open_settings'/, 'open settings calls accessibility.open_settings');
like(action_body('action_99828'), qr/accessibility_bridge_hash\('accessibility\.apps'/, 'apps route reads accessibility.apps');
like(action_body('action_99829'), qr/accessibility_bridge_hash\('permissions\.open'/, 'grant route opens the phone permission screen');
like(action_body('action_99829'), qr/param\('permission'\)/, 'grant route accepts a permission name');

like($controller, qr/return \$c->render\(json\s*=>\s*\{\s*ok\s*=>\s*0,\s*error\s*=>\s*'bridge_unavailable'\s*\}\)/,
	'actions degrade to a JSON bridge_unavailable error');

# --- Configure tab wiring ----------------------------------------------------
like($configure, qr/<button[^>]*class="configure_toggle"[^>]*id="accessibility_setting"[^>]*>.*?&subs::ui\('Accessibility'\)/s,
	'the topbar has the Accessibility tab button');
like($configure, qr/<div style="display:none;" id="accessibility_list"><\/div>/, 'the hidden panel div exists');
like($configure_js, qr/accessibility_setting:\s*'accessibility_list'/, 'configure.js maps the tab button to its panel');
like($configure_js, qr/18_accessibility_sensors\.js/, 'configure.js names the new sensor part in its manifest');
unlike($configure, qr/id="accessibility_lister"/, 'the tab is not duplicated beside the landed Accessibility pill');
like($list_template, qr/include 'configure\/accessibility'/, 'the Accessibility panel includes the phone sensor partial');
like($list_template, qr/if\s*\(\s*\$is_self\s*&&\s*\$mtype\s+eq\s+'mobile'\s*\)\s*\{.*?include\s+'configure\/accessibility'/s,
	'the phone sensor panel renders only on the phone itself');
like($list_template, qr/data-accessibility-section="sensors"/, 'the sensor partial sits in the Sensors section');
like($template, qr/Sensors on this phone/, 'the phone panel carries its visible phone label');
like($list_template, qr/class="accessibility_save"/, 'the Accessibility panel keeps its save control from the existing pill');
like($list_template, qr/class="accessibility_open_settings"/, 'the Accessibility panel keeps its open-settings control');
like($list_template, qr/class="accessibility_paused"/, 'the service form carries the paused toggle');
like($list_template, qr/class="accessibility_redact_fields"/, 'the service form carries the redact-fields toggle');
like($list_template, qr/class="accessibility_retention_minutes"/, 'the service form carries retention minutes');
like($list_template, qr/class="accessibility_audit_keep"/, 'the service form carries audit_keep');
like($list_template, qr/class="accessibility_blocked_packages"/, 'the service form carries blocked packages');
like($list_template, qr/accessibility_audit_block/, 'the bridge status shows recent audit entries');

# --- template organization ---------------------------------------------------
like($template, qr/<details class="cfg-acc" data-acc="accessibility-motion"/, 'motion section is a collapsible cfg-acc');
like($template, qr/<details class="cfg-acc" data-acc="accessibility-environment"/, 'environment section exists');
like($template, qr/<details class="cfg-acc" data-acc="accessibility-gestures"/, 'gestures and orientation section exists');
like($template, qr/<details class="cfg-acc" data-acc="accessibility-radio"/, 'presence and radio section exists');
like($template, qr/<details class="cfg-acc" data-acc="accessibility-device"/, 'power, audio and device section exists');
like($template, qr/<details class="cfg-acc" data-acc="accessibility-all-sensors"/, 'all hardware sensors collapsible exists');


for my $sensor (qw(accelerometer linear_acceleration gravity gyroscope rotation_vector game_rotation_vector
		light proximity pressure step_counter device_orientation tilt_detector pick_up_gesture significant_motion
		magnetic_field)) {
	like($template, qr/data-sensor="\Q$sensor\E"/, "sensor card exists for $sensor");
}

like($template, qr/id="accessibility_refresh_sensors"/, 'Refresh sensors button exists');
like($template, qr/id="accessibility_auto_refresh"/, 'Auto-refresh toggle exists');
like($template, qr/id="accessibility_bridge_status"/, 'bridge availability strip exists');
like($template, qr/ACTIVITY_RECOGNITION/, 'step counter names the Android permission it needs');
like($template, qr/id="accessibility_wifi_scan_button"/, 'Wi-Fi scan button exists');
like($template, qr/id="accessibility_read_location_button"/, 'location is read on demand');
like($template, qr/id="accessibility_audio_level_button"/, 'microphone level button exists');
like($template, qr/id="accessibility_sensor_list_button"/, 'sensor list is loaded on demand');
like($template, qr/id="accessibility_open_permissions_button"/, 'the grant activity permission button exists');
like($template, qr/id="accessibility_open_permissions_status"/, 'the grant action has a status line');
like($template, qr/id="accessibility_sensor_table"/, 'the full inventory table exists');
like($template, qr/<th><%= &subs::ui\('Status'\) %><\/th>/, 'the inventory table carries a status column');
like($template, qr/id="accessibility_sensors_section"/, 'the partial has its own sensor section wrapper');
like($list_template, qr/id="accessibility_service_connected"/, 'the service status has a live connected marker');
like($list_template, qr/id="accessibility_service_enabled"/, 'the service status has a live enabled marker');
like($list_template, qr/Enable it in Settings > Accessibility, then come back here\./, 'the enable hint is explicit');
like($list_template, qr/Android has not connected it yet\./, 'the enabled-but-unconnected state has its own words');
unlike($list_template, qr/encode_json\(\$bridge_result->\{'status'\}\)/, 'the last event is not dumped as raw JSON');
for my $field (qw(enabled paused capture_text screenshot_fallback redact_fields debounce_ms max_nodes
		keep_snapshots retention_minutes audit_keep blocked_packages)) {
	like($list_template, qr/class="accessibility_\Q$field\E/, "config field $field exists");
}
like($list_template, qr/accessibility_apps/, 'tracked apps editable list exists');
like($list_template, qr/accessibility_snapshots_block/, 'snapshots list exists');
like($list_template, qr/accessibility_audit_block/, 'audit list exists');
like($template, qr/Display &gt; Accessibility|Display > Accessibility|Display.*Accessibility/s,
	'the panel points to Display Accessibility for UI scale');
like($template, qr/&subs::ui\(/, 'template labels go through subs::ui');

# --- JavaScript --------------------------------------------------------------
like($js_services, qr/function accessibilityT\(/, 'the accessibility JS has a jawnosT helper');
like($js, qr/accessibilityT\(/, 'sensor JS strings go through the translatable helper');
like($js, qr/url:\s*'\/manager\/configure\/accessibility_state'/, 'JS loads the combined state');
like($js, qr/function accessibilitySensorsOnShow\(/, 'sensor JS exposes the panel show hook');
like($js_services, qr/accessibilitySensorsOnShow\(\)/, 'the existing Accessibility JS calls the sensor show hook');
like($js, qr/url:\s*'\/manager\/configure\/accessibility_sensors'/, 'JS refreshes sensors from the lightweight route');
like($js, qr/accessibilityRenderServiceState\(r\.accessibility\)/, 'JS redraws the service state from the combined read');
like($js, qr/Sensors are unavailable right now\./, 'JS separates a failed sensor read from a dead bridge');
like($js, qr/url:\s*'\/manager\/configure\/accessibility_sensor_list'/, 'JS loads the hardware sensor list');
like($js, qr/url:\s*'\/manager\/configure\/accessibility_read_sensor'/, 'JS reads one sensor on demand');
like($js, qr/url:\s*'\/manager\/configure\/accessibility_open_permissions'/, 'JS asks for the permission screen');
like($js, qr/function accessibilityRenderInventory\(/, 'JS draws the full inventory');
like($js, qr/function accessibilityPreferredSensor\(/, 'JS picks the preferred entry for a duplicated type');
like($js, qr/function accessibilitySensorStatus\(/, 'JS has one honest status vocabulary');
like($js, qr/Not on this phone/, 'the missing-sensor status is distinct');
like($js, qr/Needs activity permission/, 'the permission status is named');
like($js, qr/Waiting for motion/, 'a trigger timeout is not a red error');
like($js, qr/trigger_unavailable/, 'a trigger the phone already holds reads as waiting');
like($js, qr/'trigger_unavailable' \|\| err === 'waiting'/, 'an armed one-shot trigger that has not fired says waiting for motion');
like($js, qr/Waiting for a step/, 'the step detector says it is waiting for a step');
like($js, qr/Unknown/, 'an unknown orientation is not the raw -1');
like($js, qr/max_range/, 'proximity far is read from the sensor range');
like($js, qr/No reading arrived in time/, 'a continuous timeout says so');
like($js, qr/Present .{1,6}waiting for a change/, 'a present sensor waiting for a change says so');
like($js, qr/readings\[key\] === undefined/, 'a failed poll does not repaint a card that has a reading');
like($js, qr/data-sensor-read/, 'featured cards can be read');
like($js, qr/acc_read_sensor/, 'inventory rows can be read');
like($js, qr/url:\s*'\/manager\/configure\/accessibility_wifi_scan'/, 'JS scans Wi-Fi');
like($js, qr/url:\s*'\/manager\/configure\/accessibility_location'/, 'JS reads location on demand');
like($js, qr/url:\s*'\/manager\/configure\/accessibility_audio_level'/, 'JS measures the microphone');
like($js_services, qr#/manager/configure/accessibility# , 'existing accessibility JS talks to its route');
like($js_services, qr/accessibility\.apps|accessibility_app_add/, 'existing JS handles tracked app rows');
like($js_services, qr#/manager/configure/accessibility/save#, 'existing JS saves the accessibility config');
like($js_services, qr/config:\s*JSON\.stringify\(accessibilityGather\(view\)\)/, 'existing JS posts the config as JSON');
like($js_services, qr#'/manager/configure/accessibility/open_settings'#, 'existing JS opens Android accessibility settings');
like($js_services, qr/redact_fields:/, 'existing JS gathers the redact-fields toggle');
like($js_services, qr/blocked_packages:/, 'existing JS gathers blocked packages');
like($js, qr/function accessibilityRefreshSensors\(/, 'JS has a sensor refresh function');
like($js, qr/function accessibilityLoadState\(/, 'JS has a state loader');
like($js, qr/function accessibilityStartAutoRefresh\(/, 'JS can start auto-refresh');
like($js, qr/function accessibilityStopAutoRefresh\(/, 'JS can stop auto-refresh');
like($js, qr/clearInterval\(accessibilityAutoRefreshTimer\)/, 'stopping auto-refresh clears its timer');
like($js, qr/document\.hidden\s*\|\|\s*!\$\('#accessibility_list'\)\.is\(':visible'\)/,
	'the auto-refresh tick stops when the panel or page is hidden');

# --- functional: lister, unavailable bridge, config parsing ------------------
require "$root/lib/JawnOS/Controller/manager_configure.pm";

{
	package AccessibilityTestController;
	sub new {
		my ($class, %args) = @_;
		return bless { params => $args{params} || {}, rendered => undef }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{params}->{$name}; }
	sub render {
		my ($self, %args) = @_;
		$self->{rendered} = $args{json};
		$self->{template} = $args{template};
		return 1;
	}
}

{
	my $c = AccessibilityTestController->new();
	local *subs::device_call = sub { die 'lister must not call device_call' };
	Manager::action_99818($c);
	is($c->{template}, 'configure/accessibility', 'the lister renders the new template');
}

{
	my $c = AccessibilityTestController->new(params => { config => '{"enabled":false,"debounce_ms":250}' });
	my $called = 0;
	local *subs::device_call = sub { $called++; return undef };
	Manager::action_99826($c);
	is($called, 1, 'save asks the device bridge once');
	is($c->{rendered}->{ok}, 0, 'save returns ok 0 when the bridge is unavailable');
	is($c->{rendered}->{error}, 'bridge_unavailable', 'save reports bridge_unavailable');
}

{
	my $c = AccessibilityTestController->new(params => { config => 'not json{' });
	my $called = 0;
	local *subs::device_call = sub { $called++; return undef };
	Manager::action_99826($c);
	is($called, 0, 'invalid config never reaches the bridge');
	is($c->{rendered}->{ok}, 0, 'invalid config is refused');
	is($c->{rendered}->{error}, 'invalid_config', 'invalid config error is named');
}

{
	my $c = AccessibilityTestController->new(params => { config => '{"enabled":false,"debounce_ms":250,"apps":[{"package":"com.example.app","mode":"ledger"}]}' });
	my ($method, $args, $wait);
	local *subs::device_call = sub {
		($method, $args, $wait) = @_;
		return { service_connected => 1, service_enabled => 1, config => $args->{config} };
	};
	Manager::action_99826($c);
	is($method, 'accessibility.set', 'save calls accessibility.set');
	is($args->{config}->{enabled}, 0, 'save parses booleans from the config JSON');
	is($args->{config}->{debounce_ms}, 250, 'save parses numeric fields from the config JSON');
	is($args->{config}->{apps}->[0]->{package}, 'com.example.app', 'save parses tracked apps from the config JSON');
	is($c->{rendered}->{ok}, 1, 'save returns ok 1 on success');
	ok($c->{rendered}->{accessibility}->{service_connected}, 'save returns the updated accessibility state');
}

{
	my $c = AccessibilityTestController->new();
	local *subs::device_call = sub { return undef };
	Manager::action_99820($c);
	is($c->{rendered}->{ok}, 0, 'sensors route degrades when the bridge is unavailable');
	is($c->{rendered}->{error}, 'bridge_unavailable', 'sensors route names bridge_unavailable');
}

{
	my $c = AccessibilityTestController->new(params => { type => 'light', timeout_ms => 500 });
	my ($method, $args);
	local *subs::device_call = sub {
		($method, $args) = @_;
		return { ok => 1, type_name => 'light', values => [42], accuracy => 3 };
	};
	Manager::action_99822($c);
	is($method, 'sensor.read', 'read sensor calls sensor.read');
	is($args->{type}, 'light', 'read sensor forwards string types');
	is($args->{timeout_ms}, 500, 'read sensor forwards timeout_ms');
	is($c->{rendered}->{reading}->{values}->[0], 42, 'read sensor returns the reading');
}

{
	my $c = AccessibilityTestController->new(params => {
		type => 27, name => 'Orientation (non-wakeup)', exact_name => 'Orientation (non-wakeup)', timeout_ms => 2000,
	});
	my ($method, $args);
	local *subs::device_call = sub {
		($method, $args) = @_;
		return { ok => 1, type => 27, type_name => 'device_orientation', values => [1] };
	};
	Manager::action_99822($c);
	is($method, 'sensor.read', 'read sensor names the exact sensor when asked');
	is($args->{type}, 27, 'read sensor forwards numeric types');
	is($args->{name}, 'Orientation (non-wakeup)', 'read sensor forwards the name');
	is($args->{exact_name}, 'Orientation (non-wakeup)', 'read sensor forwards exact_name');
}

{
	my $c = AccessibilityTestController->new();
	my %answers = (
		'accessibility.get' => { service_connected => 1 },
		'sensor.snapshot'   => { readings => { light => { values => [42], type_name => 'light' } } },
		'sensor.list'       => { sensors => [ { name => 'lsm6dso Light', type => 5, type_name => 'light' } ] },
		'wifi.info'         => { ssid => 'house' },
		'device.state'      => { screen_on => 1 },
	);
	local *subs::device_call = sub { my ($method) = @_; return $answers{$method} || {} };
	Manager::action_99819($c);
	is($c->{rendered}->{ok}, 1, 'state returns ok when the bridge answers');
	is(scalar @{ $c->{rendered}->{sensors} }, 1, 'state carries the inventory sensors array');
	is($c->{rendered}->{inventory}->{sensors}->[0]->{name}, 'lsm6dso Light',
		'state carries the raw inventory alongside the array');
}

{
	my $c = AccessibilityTestController->new();
	local *subs::device_call = sub {
		my ($method) = @_;
		return { service_connected => 1, service_enabled => 0 } if $method eq 'accessibility.get';
		return undef;
	};
	Manager::action_99819($c);
	is($c->{rendered}->{ok}, 1, 'state stays ok when only the sensor read fails');
	is($c->{rendered}->{sensors_ok}, 0, 'state marks the sensor read as unavailable');
	ok($c->{rendered}->{accessibility}->{service_connected}, 'state still carries the service status');
}

{
	my $c = AccessibilityTestController->new();
	local *subs::device_call = sub { return undef };
	Manager::action_99819($c);
	is($c->{rendered}->{ok}, 0, 'state degrades when the bridge answers neither read');
	is($c->{rendered}->{error}, 'bridge_unavailable', 'state names bridge_unavailable');
}

{
	my $c = AccessibilityTestController->new(params => { permission => 'ACTIVITY_RECOGNITION' });
	my ($method, $args);
	local *subs::device_call = sub {
		($method, $args) = @_;
		return { opened => 1 };
	};
	Manager::action_99829($c);
	is($method, 'permissions.open', 'grant calls permissions.open');
	is($args->{permission}, 'ACTIVITY_RECOGNITION', 'grant forwards the permission name');
	is($c->{rendered}->{ok}, 1, 'grant returns ok when the phone answers');
	is($c->{rendered}->{opened}, 1, 'grant reports that the permission screen opened');
}

{
	my $c = AccessibilityTestController->new();
	local *subs::device_call = sub { return undef };
	Manager::action_99829($c);
	is($c->{rendered}->{ok}, 0, 'grant degrades when the bridge is unavailable');
	is($c->{rendered}->{error}, 'bridge_unavailable', 'grant names bridge_unavailable');
}

# --- domain config covers the new privacy fields ----------------------------
{
	my $normalized = subs::accessibility_config_normalize({
		paused => 'on', redact_fields => 'off', retention_minutes => 99999,
		audit_keep => 0, blocked_packages => [ ' com.example.bank ', 'com.example.bank', 'com.example.pay' ],
	});
	is($normalized->{'paused'} ? 1 : 0, 1, 'paused normalizes to true');
	is($normalized->{'redact_fields'} ? 1 : 0, 0, 'redact_fields normalizes to false');
	is($normalized->{'retention_minutes'}, 10080, 'retention_minutes is clamped');
	is($normalized->{'audit_keep'}, 1, 'audit_keep is clamped to the floor');
	is_deeply($normalized->{'blocked_packages'}, [ 'com.example.bank', 'com.example.pay' ],
		'blocked packages are trimmed and de-duplicated');
}

# --- help --------------------------------------------------------------------
like($help, qr/Accessibility is its own pill/, 'the Configure help topic describes the Accessibility tab');
like($help, qr/templates\/configure\/accessibility\.html\.ep/, 'the help topic names the template');
like($help, qr/public\/js\/manager\/configure\/17_accessibility\.js/, 'the help topic names the JS part');
like($help, qr/Phone sensors/, 'the help topic describes the phone sensor readouts');
like($help, qr/Sensors on this phone/, 'the help topic names the phone-only panel');
like($help, qr/Grant activity permission/, 'the help topic names the grant control');
like($help, qr/Waiting for motion/, 'the help topic explains the trigger status words');
like($help, qr/Refresh sensors/, 'the help topic names the refresh control');
like($help, qr/Android accessibility service/, 'the help topic describes the accessibility service controls');

done_testing();
