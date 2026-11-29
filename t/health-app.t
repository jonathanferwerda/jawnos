# tests-for: lib/JawnOS/Routes/manager_health_app.pm lib/JawnOS/Controller/manager_health_app.pm templates/apps/health.html.ep public/js/manager/health.js lib/JawnOS/Routes.pm lib/JawnOS/Manager/Core1_tables_hooks.pm perl/gb/02_labels_and_collectives.pl perl/help/topics_apps.pl templates/start_menu/start_menu.html.ep templates/padlock.html.ep public/js/manager/windows/01_storage.js public/js/manager/health_history.js public/js/manager/health_appointments.js public/js/manager/health_wear.js lib/JawnOS/Routes/manager_health_app.pm public/js/manager/health_profile.js
# covers:    The Health app: its two routes, the padlock it joins, the parametric
#            body and the three pills, the start-menu icon and the help topic.

use strict;
use warnings;
use utf8;

use FindBin qw($Bin);
use Test::More;
use File::Slurp qw(read_file);

my $root = "$Bin/..";

sub slurp {
	my ($file) = @_;
	return read_file("$root/$file");
}

# --- routes ------------------------------------------------------------------
my $routes = slurp('lib/JawnOS/Routes/manager_health_app.pm');
like($routes, qr{\[92311,\s*'get',\s*'/manager/wellness',\s*'action_92311'\]},
	'the page route opens the Health window');
like($routes, qr{\[92315,\s*'post',\s*'/manager/wellness/experiences',\s*'action_92315'\]},
	'the write route saves the experience list');

# The probe at /manager/health belongs to the supervisor and must not be taken
# over by the app.
unlike($routes, qr{'/manager/health'}, 'the app does not claim the health probe');

my $names = slurp('lib/JawnOS/Routes.pm');
like($names, qr/\bmanager_health_app\b/, 'the route module is registered in @NAMES');

# --- controller --------------------------------------------------------------
my $controller = slurp('lib/JawnOS/Controller/manager_health_app.pm');
like($controller, qr/^sub action_92311\b/m, 'the page action is defined');
like($controller, qr/^sub action_92315\b/m, 'the write action is defined');
like($controller, qr/media_unlock_open\(\$c,\s*'health'\)/,
	'both actions check the media grant for health');

# --- padlock membership ------------------------------------------------------
my $core = slurp('lib/JawnOS/Manager/Core1_tables_hooks.pm');
like($core, qr/our \@media_unlock_apps = qw\/[^\/]*\bhealth\b[^\/]*\//,
	'health is a media-padlock app');
like($core, qr/\bhealth\s*=>\s*\[qw\([^)]*\/js\/manager\/health\.js[^)]*\)\]/,
	'its script is a lazy app chunk');
like($core, qr/\bhealth_toggle\s*=>\s*'health'/, 'the start-menu icon loads the chunk');

my $windows_js = slurp('public/js/manager/windows.js');
like($windows_js, qr/app == 'health'/,
	'a restored Health window is drawn locked');
my $stack_js = slurp('public/js/manager/windows/03_stack.js');
like($stack_js, qr/app == 'health'/,
	'closing the window locks it on the server too');
my $ws_js = slurp('public/js/manager/websocket.js');
like($ws_js, qr/'folders',\s*'health'/, 'a reconnect re-reads Health unlocked only');
my $unlock_js = slurp('public/js/universal/03_unlock_requests_media_locks.js');
like($unlock_js, qr/'folders',\s*'health'/, 'the lock list includes Health');
like($unlock_js, qr/a === 'health'/, 'lockdown has a Health branch');
like($unlock_js, qr/healthFetch/, 'unlock refresh calls the Health fetch');

my $part31 = slurp('lib/JawnOS/Manager/Part31.pm');
like($part31, qr/locker\|gallery\|music\|folders\|security\|private\|health/,
	'the unlock mode accepts health');

my $security = slurp('lib/JawnOS/Controller/manager_security.pm');
like($security, qr/gallery\|music\|folders\|private\|health/,
	'the media lock route accepts health');

my $padlock = slurp('templates/padlock.html.ep');
like($padlock, qr/gallery\|music\|folders\|health/,
	'a Health padlock says the app is locked');

# --- the page -----------------------------------------------------------------
my $template = slurp('templates/apps/health.html.ep');
like($template, qr/id="health"/, 'the app root is #health');
like($template, qr/data-profile=/, 'the profile reaches the browser');
like($template, qr/include 'padlock',\s*mode => 'health'/, 'a locked page shows the padlock');
like($template, qr/data-pill="now"/, 'the Now pill exists');
like($template, qr/data-pill="history"/, 'the History pill exists');
like($template, qr/data-pill="designate"/, 'the Designate pill exists');
like($template, qr/id="health_body"/, 'the body is drawn into an SVG');
like($template, qr/id="health_experiences"/, 'the record reaches the browser');

my $health_js = slurp('public/js/manager/health.js');
like($health_js, qr/function healthMaker\b/, 'the opener fetches the page');
like($health_js, qr/function healthFetch\b/, 'a refresh fetches the page with its token');
like($health_js, qr/function healthFigure\b/, 'the figure is built from the profile');
like($health_js, qr/healthZoneAnchors/, 'zones and glows share one geometry');
like($health_js, qr/health_hit/, 'a zone takes the press');
like($health_js, qr/health_glow/, 'an experience glows');

# --- registry, start menu and help -------------------------------------------
my $labels = slurp('perl/gb/02_labels_and_collectives.pl');
like($labels, qr/^\thealth => \{ icon =>/m, 'Health is a known app with an icon');

my $menu = slurp('templates/start_menu/start_menu.html.ep');
like($menu, qr/id="health_toggle"/, 'the start menu carries the Health icon');
like($menu, qr/subs::ui\('Health'\)/, 'and names it Health');

my $topics = slurp('perl/help/topics_apps.pl');
like($topics, qr/\$topic\{'health'\}\s*=/, 'the help topic exists');
like($topics, qr/category => 'apps', app => 'health'/, 'the topic is filed as the Health app');
ok(-e "$root/templates/apps/health.html.ep", 'the named template exists');


# --- the body map -------------------------------------------------------------
# The browser draws the zones and the server validates them, so the two lists
# must be the same set; otherwise a tap records a zone the write route drops.
my $js_source = slurp('public/js/manager/health.js');
my ($zone_src) = $controller =~ /our %health_zone_names = map \{ \$_ => 1 \} qw\((.*?)\);/s;
ok(defined $zone_src, 'the server zone list is readable');
my @server_zones = sort grep { length } split /\s+/, ($zone_src // '');
my ($client_zone_src) = $js_source =~ /var healthZoneOrder = \[(.*?)\];/s;
my @client_raw = ($client_zone_src // '') =~ /'([a-z_]+)'/g;
my @client_zones = sort @client_raw;
is_deeply(\@client_zones, \@server_zones, 'the browser and the server list the same body zones');

my %zone_has = map { $_ => 1 } @server_zones;
foreach my $wanted (qw(hand_left finger_left foot_left toe_left eye_left upper_back)) {
	ok($zone_has{$wanted}, "$wanted is a zone");
}

my ($kind_src) = $controller =~ /our %health_kind_names = map \{ \$_ => 1 \} qw\((.*?)\);/s;
my @server_kinds = sort grep { length } split /\s+/, ($kind_src // '');
my ($client_kind_src) = $js_source =~ /var healthKindOrder = \[(.*?)\];/s;
my @client_kind_raw = ($client_kind_src // '') =~ /'([a-z_]+)'/g;
my @client_kinds = sort @client_kind_raw;
is_deeply(\@client_kinds, \@server_kinds, 'the browser and the server list the same ailments');


# The first slice's limb zones are gone; a saved one must land on a new part,
# on the way in and on the way out, instead of disappearing.
my ($alias_src) = $controller =~ /our %health_zone_alias = \((.*?)\);/s;
my %alias = ($alias_src // '') =~ /(\w+)\s*=>\s*'([a-z_]+)'/g;
is_deeply(\%alias, {
	left_arm => 'upper_arm_left', right_arm => 'upper_arm_right',
	left_leg => 'thigh_left', right_leg => 'thigh_right',
}, 'legacy limb zones map onto the new parts');
foreach my $from (sort keys %alias) {
	ok($zone_has{ $alias{$from} }, "the $from alias lands on a real zone");
}
my $alias_uses = () = $controller =~ /\$health_zone_alias\{\$zone\}/g;
cmp_ok($alias_uses, '>=', 2, 'the alias applies on the way in and on the way out');


# --- history animation, appointments and clothing ------------------------------
my $history_js = slurp('public/js/manager/health_history.js');
like($history_js, qr/function healthPillChanged\b/, 'the History pill installs the animation');
like($history_js, qr/healthGlowProvider\s*=/, 'the animation drives the body through the glow provider');
like($history_js, qr/healthAnimPlayhead/, 'the playhead is a real position');
like($js_source, qr/healthGlowProvider/, 'the main script asks the provider for the glow list');

my $appointments_js = slurp('public/js/manager/health_appointments.js');
like($appointments_js, qr/#health_appointments/, 'the panel reads the server list');
like($appointments_js, qr/#health_appointment_zones/, 'and the saved placements');
like($appointments_js, qr{/manager/wellness/appearance}, 'a placement is written through the app route');
like($appointments_js, qr/healthAssignUuid/, 'one appointment is armed for the next body tap');

my $wear_js = slurp('public/js/manager/health_wear.js');
like($wear_js, qr/function healthWearInit\b/, 'the clothing layer loads with the page');
like($wear_js, qr/data-wear/, 'the garments are selected by chips');
like($wear_js, qr{/manager/wellness/appearance}, 'clothing is saved through the app route');
like($js_source, qr/healthWearInit/, 'the main script loads the clothing layer');
like($js_source, qr/healthAppointmentsInit/, 'the main script initialises the appointments panel');
like($js_source, qr/healthGarments/, 'the figure draws the garments');
like($js_source, qr/healthAppointmentMarkers/, 'the figure draws appointment rings');

like($template, qr/data-pill="appointments"/, 'the Appointments pill is in the page');
like($template, qr/id="health_appointments"/, 'the Appointments panel is in the page');
like($template, qr/id="health_appointment_zones"/, 'the placement map is embedded');
like($template, qr/id="health_clothing"/, 'the clothing list is embedded');
like($template, qr/id="health_clothing_chips"/, 'the Designate panel holds the clothing chips');
like($template, qr/id="health_assign_hint"/, 'the panel says how to place an appointment');
like($template, qr/data-private-open=/, 'the page knows whether the private grant is open');

like($controller, qr/sub _health_appointments\b/, 'the appointment reader is its own sub');
like($controller, qr/sub _health_appointment_zones\b/, 'the placement map is read and written in one place');
like($controller, qr/sub _health_clothing\b/, 'the clothing list is sanitised');
like($controller, qr/&subs::private_reachable_now\(\)\s*&&\s*&subs::private_revealed\(\)/, 'private rows need a reachable, revealed grant');
like($controller, qr/next if \(\$is_private && !\$private_open\)/, 'a closed grant skips every private row');
like($controller, qr/coalesce\(type, '\'\) <> 'measure'/, 'the list is the house Up list, not a reading');
like($controller, qr/sub action_92319\b/, 'the appearance write action exists');

my $health_routes = slurp('lib/JawnOS/Routes/manager_health_app.pm');
like($health_routes, qr{\[92319,\s*'post',\s*'/manager/wellness/appearance',\s*'action_92319'\]}, 'the appearance route is registered');
like($health_routes, qr{\[92311,\s*'get',\s*'/manager/wellness',\s*'action_92311'\]}, 'the page route is still there');

like($core, qr{/js/manager/health_history\.js}, 'the History animation is in the app chunk');
like($core, qr{/js/manager/health_appointments\.js}, 'the appointments panel is in the app chunk');
like($core, qr{/js/manager/health_wear\.js}, 'the clothing layer is in the app chunk');
ok(-e "$root/public/js/manager/health_wear.js", 'the clothing file exists');


# --- the body profile editor ---------------------------------------------------
my $profile_js = slurp('public/js/manager/health_profile.js');
like($profile_js, qr/#health_profile_save/, 'the profile form has a save handler');
like($profile_js, qr{/manager/wellness/appearance}, 'the body is written through the app route');
like($profile_js, qr/data-profile/, 'the saved body replaces the page profile');
like($profile_js, qr/healthDrawFigure/, 'and redraws the outline');
like($controller, qr/if \(\$kind eq 'profile'\)/, 'the appearance route saves a body profile');
like($controller, qr/sub _health_clean_profile\b/, 'one cleaner validates a body');
like($template, qr/id="health_profile_save"/, 'the body form is in the page');
like($template, qr/id="health_profile_age"/, 'age is editable');
like($template, qr/id="health_profile_height"/, 'height is editable');
like($template, qr/id="health_profile_weight"/, 'weight is editable');
like($template, qr/id="health_profile_sex"/, 'sex is editable');
like($core, qr{/js/manager/health_profile\.js}, 'the editor is in the app chunk');
ok(-e "$root/public/js/manager/health_profile.js", 'the editor file exists');

ok(eval { require "$root/lib/JawnOS/Controller/manager_health_app.pm"; 1 }, 'the controller loads for the profile test');
my $fallback = eval { Manager::_health_clean_profile({ sex => 'robot', age => 999, height_cm => 10, weight_kg => 999 }) };
is_deeply($fallback, { sex => 'neutral', age => 40, height_cm => 175, weight_kg => 75 }, 'a damaged body falls back to a neutral adult');
my $kept = eval { Manager::_health_clean_profile({ sex => 'female', age => 33, height_cm => 168, weight_kg => 61 }) };
is_deeply($kept, { sex => 'female', age => 33, height_cm => 168, weight_kg => 61 }, 'a good body is kept');
my $clamped = eval { Manager::_health_clean_profile({ sex => 'male', age => 121, height_cm => 251, weight_kg => 401 }) };
is_deeply($clamped, { sex => 'male', age => 40, height_cm => 175, weight_kg => 75 }, 'out-of-range numbers fall back, not through');

done_testing();
