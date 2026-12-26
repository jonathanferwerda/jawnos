# tests-for: database/schema.sql lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/FacePrint.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/People.pm lib/JawnOS/Domain/Desk.pm lib/JawnOS/Controller/manager_health_app.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Controller/manager_display_app.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/display.html.ep templates/apps/intelligence/guide.html.ep templates/layouts/manager.html.ep public/js/manager/eye_tracking.js public/js/manager/face_tracking.js public/js/manager/gaze_tracking.js public/js/manager/display/06_accessibility.js public/js/manager/intelligence.js public/js/chunks/console_router.js perl/help.pl perl/gb/11_voice_actions_system.pl perl/gb/app_actions.jawncode perl/gb/app_actions_generated.pl lib/JawnOS/Manager/Core1_tables_hooks.pm perl/gb/01_state_and_defaults.pl perl/help/topics_apps.pl scripts/people_dedupe.pl
# covers:    The Guide pill's eye tracking and its facial-recognition gate: the
#            Guide panel's two switches and calibration controls, the sealed
#            face profile (enrol, list, match by distance, forget), the
#            owner-only write boundary and short-lived unlock lease, the gaze
#            pointer route, the browser scripts that measure a face and eyes,
#            calibrate the screen and move the pointer, and the machine
#            settings/bootstrap wiring.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use Mojo::Template;
use JawnOSTest;

my $root = root();
my $sandbox = sandbox();

require "$root/lib/JawnOS/Domain/Loader.pm" unless defined &subs::preload;
subs::preload($_) for qw(
	db_query db_insert db_delete db_select setting_grabber setting_setter rightNow
	random_string_creator secret_seal secret_open unformat_name
	face_print_threshold face_print_list face_print_enroll face_print_delete face_print_match face_print_distance
);
require "$root/lib/JawnOS/Controller/manager_health_app.pm";
require "$root/lib/JawnOS/Controller/manager_intelligence.pm";

# ---------------------------------------------------------------- the source
my $schema = read_file("$root/database/schema.sql");
my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
my $face_pm = read_file("$root/lib/JawnOS/Domain/FacePrint.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $people_pm = read_file("$root/lib/JawnOS/Domain/People.pm");
my $dedupe = read_file("$root/scripts/people_dedupe.pl");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
my $health_ctl = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
my $desk = read_file("$root/lib/JawnOS/Domain/Desk.pm");
my $template = read_file("$root/templates/apps/display.html.ep");
my $display_ctl = read_file("$root/lib/JawnOS/Controller/manager_display_app.pm");
my $layout = read_file("$root/templates/layouts/manager.html.ep");
my $eye_js = read_file("$root/public/js/manager/eye_tracking.js");
my $face_js = read_file("$root/public/js/manager/face_tracking.js");
my $gaze_js = read_file("$root/public/js/manager/gaze_tracking.js");
my $console_js = read_file("$root/public/js/chunks/console_router.js");
my $intel_js = read_file("$root/public/js/manager/intelligence.js");
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
my $gb = read_file("$root/perl/gb/01_state_and_defaults.pl");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $music_speech_js = read_file("$root/public/js/manager/help/01_music_speech.js");
my $wire_js = read_file("$root/public/js/manager/help/02_converse_coding_wiring.js");
my $assistant_js = read_file("$root/public/js/chunks/assistant.js");
my $companion_js = js_source('public/js/manager/thejawn_companion.js');

like($schema, qr/create table if not exists face_profile \(/i, 'schema.sql carries the face profile table');
for my $column (qw(uuid person_uuid embedding dim model source created timestamp server_time ost)) {
	like($schema, qr/\b\Q$column\E\b/i, "the face profile table has $column");
}
like($schema, qr/create index if not exists idx1_face_profile on face_profile \(person_uuid\)/i, 'the profile is indexed by person');
like($migrations, qr/create table if not exists face_profile \(/i, 'the migration creates the face profile table');
like($migrations, qr/create index if not exists idx1_face_profile on face_profile \(person_uuid\)/i, 'the migration indexes person');

for my $sub (qw(face_print_enroll face_print_list face_print_delete face_print_match face_print_distance face_print_threshold face_print_unlock_grant face_print_unlock_check face_print_unlock_clear)) {
	like($loader, qr/\b\Q$sub\E\b/, "$sub is registered in the domain loader");
	like($face_pm, qr/^sub \Q$sub\E\b/m, "$sub is defined in FacePrint.pm");
}
like($people_pm, qr/\[\s*'face_profile',\s*'person_uuid'\s*\]/, 'people merge moves face profiles');
like($dedupe, qr/\[\s*'face_profile',\s*'person_uuid'\s*\]/, 'people dedupe knows face profiles');

like($routes, qr/\[92408,\s*'post',\s*'\/manager\/intelligence\/face',\s*'action_92408'\]/, 'the face route is registered');
like($controller, qr/^sub action_92408\b/m, 'action_92408 is defined');
like($routes, qr/\[92409,\s*'post',\s*'\/manager\/intelligence\/gaze',\s*'action_92409'\]/, 'the gaze route is registered');
like($routes, qr/\[92410,\s*'post',\s*'\/manager\/intelligence\/eye_tracking',\s*'action_92410'\]/, 'the Guide eye-tracking route is registered');
like($routes, qr/\[92412,\s*'post',\s*'\/manager\/intelligence\/eye_pointer',\s*'action_92412'\]/, 'the Guide gaze-pointer route is registered');
like($routes, qr/\[92413,\s*'post',\s*'\/manager\/intelligence\/eye_edge',\s*'action_92413'\]/, 'the Guide edge-push route is registered');
like($routes, qr/\[92414,\s*'post',\s*'\/manager\/intelligence\/eye_drag',\s*'action_92414'\]/, 'the Guide drag route is registered');
like($routes, qr/\[92415,\s*'post',\s*'\/manager\/intelligence\/eye_right_click',\s*'action_92415'\]/, 'the Guide right-click route is registered');
like($controller, qr/^sub action_92410\b/m, 'action_92410 is defined');
like($controller, qr/^sub action_92412\b/m, 'action_92412 is defined');
like($controller, qr/^sub action_92413\b/m, 'action_92413 is defined');
like($controller, qr/^sub action_92414\b/m, 'action_92414 is defined');
like($controller, qr/^sub action_92415\b/m, 'action_92415 is defined');
like($controller, qr/console_command\('eyeTracking'/, 'the start/stop route tells live pages which way it went');
like($controller, qr/_health_eye_toggle_route\(\$_\[0\], 'eye_pointer', 'eyePointer'/, 'the gaze-pointer route tells live pages too');
like($controller, qr/_health_eye_toggle_route\(\$_\[0\], 'eye_edge', 'eyeEdge'/, 'the edge route tells live pages');
like($controller, qr/_health_eye_toggle_route\(\$_\[0\], 'eye_drag', 'eyeDrag'/, 'the drag route tells live pages');
like($controller, qr/_health_eye_toggle_route\(\$_\[0\], 'eye_right_click', 'eyeRightClick'/, 'the right-click route tells live pages');
like($controller, qr/console_command\(\$command, \$value\)/, 'the toggle helper broadcasts its console command');
like($console_js, qr/eyeTracking: function/, 'the console router knows the eyeTracking command');
like($console_js, qr/jawnosEyeTrackingSet/, 'and calls the page setter');
like($console_js, qr/eyePointer: function/, 'the console router knows the eyePointer command');
like($console_js, qr/eyeEdge: function/, 'the console router knows the eyeEdge command');
like($console_js, qr/eyeDrag: function/, 'the console router knows the eyeDrag command');
like($console_js, qr/eyeRightClick: function/, 'the console router knows the eyeRightClick command');
like($eye_js, qr/window\.jawnosEyeTrackingSet = eyeSetState/, 'the page can switch eye tracking on or off live');
like($eye_js, qr/window\.jawnosEyePointerSet = function/, 'the page can attach or detach the gaze live');
like($eye_js, qr/window\.jawnosEyeEdgeSet = function/, 'the page can toggle edge push live');
like($eye_js, qr/window\.jawnosEyeDragSet = function/, 'the page can toggle drag live');
like($eye_js, qr/window\.jawnosEyeRightClickSet = function/, 'the page can toggle right-click live');
like($eye_js, qr/A gaze point outside the viewport/, 'a boundary pointermove does not pause an edge gaze');
like($gaze_js, qr/CAL_FRAC = \[0\.04, 0\.5, 0\.96\]/, 'calibration spans the full screen');
like($controller, qr/^sub action_92409\b/m, 'action_92409 is defined');
like($controller, qr/face_print_unlock_check/, 'the gaze route checks the short-lived face unlock');
like($controller, qr/\{ t => 'move', x => \$nx, y => \$ny \}/, 'the gaze route injects a normalized pointer move');
like($controller, qr/\{ t => 'button', b => \$button, d => 1 \}, \{ t => 'button', b => \$button, d => 0 \}/, 'a dwell click presses and releases the chosen button after the move');
like($controller, qr/Dwell click is off; the pointer only moves/, 'the gaze route refuses a click while dwell click is off');
like($controller, qr/_health_eye_click_on/, 'the gaze route reads the dwell-click switch');
like($controller, qr/_health_eye_pointer_on/, 'the gaze route reads the gaze-pointer switch');
like($controller, qr/Gaze pointer is off; the eyes do not move the mouse/, 'the gaze route refuses a move while the gaze is detached');
like($controller, qr/pointer\.click/, 'the gaze route clicks at the gaze point on the phone');
like($controller, qr/accessibility service to click at the gaze point/, 'a phone without the accessibility service says so for a click');
like($controller, qr/\{ t => 'wheel', dy => 1, dx => 0 \}/, 'edge push injects a downward wheel');
like($controller, qr/_health_eye_edge_on/, 'the gaze route reads the edge-push switch');
like($controller, qr/Drag by dwelling is off/, 'the gaze route refuses a drag while its switch is off');
like($controller, qr/_health_eye_drag_on/, 'the gaze route reads the drag switch');
like($controller, qr/_health_eye_right_click_on/, 'the gaze route reads the right-click switch');
like($controller, qr/pointer\.drag/, 'the gaze route drags on the phone');
like($controller, qr/accessibility service to drag with the eyes/, 'a phone without the accessibility service says so for a drag');
like($controller, qr/\{ t => 'button', b => 'left', d => 1 \}/, 'a drag start presses the left button');
like($controller, qr/released => 1, drag => 'end'/, 'a desktop drag end always releases the button');
like($health_ctl, qr/^sub _health_eye_click_on\b/m, 'the dwell-click reader is defined');
like($health_ctl, qr/^sub _health_eye_pointer_on\b/m, 'the gaze-pointer reader is defined');
like($health_ctl, qr/^sub _health_eye_edge_on\b/m, 'the edge-push reader is defined');
like($health_ctl, qr/^sub _health_eye_drag_on\b/m, 'the drag reader is defined');
like($health_ctl, qr/^sub _health_eye_right_click_on\b/m, 'the right-click reader is defined');
like($desk, qr/eye_click/, 'the desk bootstrap carries the dwell-click switch');
like($desk, qr/eye_pointer/, 'the desk bootstrap carries the gaze-pointer switch');
like($desk, qr/eye_edge/, 'the desk bootstrap carries the edge-push switch');
like($desk, qr/eye_drag/, 'the desk bootstrap carries the drag switch');
like($desk, qr/eye_right_click/, 'the desk bootstrap carries the right-click switch');
like($gb, qr/\[\s*'health',\s*'eye_click'\s*\]/, 'eye_click is a machine setting');
like($gb, qr/\[\s*'health',\s*'eye_pointer'\s*\]/, 'eye_pointer is a machine setting');
like($gb, qr/\[\s*'health',\s*'eye_edge'\s*\]/, 'eye_edge is a machine setting');
like($gb, qr/\[\s*'health',\s*'eye_drag'\s*\]/, 'eye_drag is a machine setting');
like($gb, qr/\[\s*'health',\s*'eye_right_click'\s*\]/, 'eye_right_click is a machine setting');
like($template, qr/id="health_eye_click"/, 'the Accessibility card draws the Click by dwelling switch');
like($template, qr/Click by dwelling/, 'the switch says what it does');
like($template, qr/id="health_eye_pointer"/, 'the Accessibility card draws the Move the pointer with your eyes switch');
like($template, qr/Move the pointer with your eyes/, 'the pointer switch says what it does');
like($template, qr/id="health_eye_edge"/, 'the Accessibility card draws the Scroll at the screen edge switch');
like($template, qr/Scroll at the screen edge/, 'the edge switch says what it does');
like($template, qr/id="health_eye_drag"/, 'the Accessibility card draws the Drag by dwelling switch');
like($template, qr/Drag by dwelling/, 'the drag switch says what it does');
like($template, qr/id="health_eye_right_click"/, 'the Accessibility card draws the Right-click by dwelling switch');
like($template, qr/Right-click by dwelling/, 'the right-click switch says what it does');
like($layout, qr/var jawnos_eye_click = <%= \$desk->\{'eye_click'\}/, 'the page carries the dwell-click switch');
like($layout, qr/var jawnos_eye_pointer = <%= \$desk->\{'eye_pointer'\}/, 'the page carries the gaze-pointer switch');
like($layout, qr/var jawnos_eye_edge = <%= \$desk->\{'eye_edge'\}/, 'the page carries the edge-push switch');
like($layout, qr/var jawnos_eye_drag = <%= \$desk->\{'eye_drag'\}/, 'the page carries the drag switch');
like($layout, qr/var jawnos_eye_right_click = <%= \$desk->\{'eye_right_click'\}/, 'the page carries the right-click switch');
like($help, qr/Click by dwelling/, 'the help topic explains dwell click');
like($help, qr/Move the pointer with your eyes/, 'the help topic explains the gaze-pointer switch');
like($help, qr/Scroll at the screen edge/, 'the help topic explains the edge switch');
like($help, qr/Drag by dwelling/, 'the help topic explains drag by dwelling');
like($help, qr/Right-click by dwelling/, 'the help topic explains right-click by dwelling');
like($controller, qr/pointer\.move/, 'the gaze route has a phone pointer bridge');
like($controller, qr/pointer\.hide/, 'stopping eye tracking hides the phone cursor');
like($controller, qr/accessibility service to move the phone pointer/, 'a phone without the accessibility service says so');
like($eye_js, qr/JawnDisplay/, 'the page reads the native display metrics on the phone');
like($eye_js, qr/window\.jawnosEyeScreen/, 'and shares the screen mapping');
like($gaze_js, qr/window\.jawnosEyeScreen/, 'the gaze script uses that screen mapping');
like($controller, qr/Only the owner may move the pointer with their eyes/, 'only the owner may drive the pointer with their eyes');
like($controller, qr/Facial recognition is off; the pointer stays locked/, 'facial recognition is required for pointer movement');
like($controller, qr/Only the owner may change a face profile/, 'the face write checks the principal');
like($controller, qr/if \(\$op eq 'enroll' \|\| \$op eq 'forget' \|\| \$op eq 'verify'\)/, 'enrol, forget and verify are owner-only');
like($controller, qr/if \(\$op eq 'eye_tracking' \|\| \$op eq 'face_tracking' \|\| \$op eq 'eye_click' \|\| \$op eq 'eye_pointer' \|\| \$op eq 'eye_edge' \|\| \$op eq 'eye_drag' \|\| \$op eq 'eye_right_click'\)/, 'the guide route switches the eye controls');
like($controller, qr/if \(\$op eq 'camera_shutter'\)/, 'the guide route knows the privacy shutter op');
like($controller, qr/setting_setter\(\{ app => 'health', setting => 'camera_shutter', value => \$value \}\)/, 'the privacy shutter writes this machine row');
like($controller, qr/console_command\('cameraShutter'/, 'and broadcasts the shutter change');
like($controller, qr/camera_shutter\s*=>\s*_health_camera_shutter_on\(\)/, 'the Guide pill data passes the camera shutter');
like($controller, qr/only_person_uuid\s*=>\s*\$owner->\{'uuid'\}/, 'verify compares against the owner only');
like($health_ctl, qr/^sub _health_face_profiles\b/m, 'the profiles view helper is defined');
like($health_ctl, qr/^sub _health_eye_tracking_on\b/m, 'the eye-tracking reader is defined');
like($health_ctl, qr/^sub _health_face_tracking_on\b/m, 'the facial-recognition reader is defined');
like($health_ctl, qr/^sub _health_camera_shutter_on\b/m, 'the camera-shutter reader is defined');
like($desk, qr/eye_tracking/, 'the desk bootstrap carries the eye-tracking switch');
like($desk, qr/face_tracking/, 'the desk bootstrap carries the facial-recognition switch');
like($desk, qr/camera_shutter/, 'the desk bootstrap carries the camera shutter');
like($gb, qr/\[\s*'health',\s*'eye_tracking'\s*\]/, 'eye_tracking is a machine setting');
like($gb, qr/\[\s*'health',\s*'face_tracking'\s*\]/, 'face_tracking is a machine setting');
like($gb, qr/\[\s*'health',\s*'camera_shutter'\s*\]/, 'camera_shutter is a machine setting');

like($template, qr/id="health_eye_tracking"/, 'the Accessibility card draws the Eye tracking switch');
like($template, qr/id="health_face_tracking"/, 'the Accessibility card draws the Facial recognition switch');
like($template, qr/id="health_camera_shutter" class="camera_shutter_toggle"/, 'the Accessibility card draws the privacy shutter switch');
like($template, qr/Privacy shutter/, 'the privacy shutter switch says what it is');
like($display_ctl, qr/camera_shutter\s*=>\s*_health_camera_shutter_on\(\)/, 'the Display page passes the camera shutter');
like($template, qr/id="health_face_enroll"/, 'the Accessibility card draws Capture and enrol');
like($template, qr/id="health_face_stop"/, 'the Accessibility card draws Stop');
like($template, qr/id="health_face_profiles"/, 'the Accessibility card draws the face profile list');
like($template, qr/id="health_eye_status"/, 'the Accessibility card draws the tracking status line');
like($template, qr/class="display_help_q"/, 'the long gaze explanations sit behind a question mark');
like($display_ctl, qr/eye_tracking\s*=>\s*_health_eye_tracking_on\(\)/, 'the Display page passes the eye-tracking switch');
like($display_ctl, qr/face_profiles\s*=>\s*_health_face_profiles\(\)/, 'and the face profiles');
like($template, qr/Capture and enrol/, 'the button says what it will do');
like($template, qr/never unlocks anything else/, 'the note says a face profile is not a password');
like($layout, qr/var jawnos_eye_tracking = <%= \$desk->\{'eye_tracking'\}/, 'the page carries the eye-tracking switch');
like($layout, qr/var jawnos_face_tracking = <%= \$desk->\{'face_tracking'\}/, 'the page carries the facial-recognition switch');
like($layout, qr/var jawnos_camera_shutter = <%= \$desk->\{'camera_shutter'\}/, 'the page carries the camera shutter global');
like($face_js, qr/function faceShutterOn/, 'the camera gate reads the privacy shutter');
like($face_js, qr/if \(faceShutterOn\(\)\) \{ return Promise\.reject/, 'a closed shutter refuses to open a camera or session');
like($face_js, qr/function faceShutterApply/, 'the gate closes the camera when the shutter closes');
like($face_js, qr/window\.jawnosCameraShutterSet = function/, 'the page can set the shutter live');
like($face_js, qr/\.camera_shutter_toggle/, 'the shutter checkbox posts its op');
like($eye_js, qr/function eyeShutterOn/, 'eye tracking knows the privacy shutter');
like($eye_js, qr/Privacy shutter is closed\./, 'the eye status says the shutter is closed');
like($gaze_js, qr/if \(state\.calibrating && \(window\.jawnos_camera_shutter \|\| !gazeOn\(\) \|\| !gazeFaceOn\(\)\)\) \{ gazeCalClose\(\); \}/, 'closing the shutter cancels a running calibration');
like($gaze_js, qr/window\.jawnos_camera_shutter/, 'the gaze script reads the privacy shutter global');
like($gaze_js, qr/Open the privacy shutter first\./, 'calibration says to open the shutter first');
like($console_js, qr/cameraShutter: function/, 'the console router routes the shutter command');
like($help, qr/Privacy shutter closes the camera/, 'the help topic explains the privacy shutter');

like($core, qr{/js/manager/eye_tracking\.js}, 'eye_tracking.js is in the manager bundle');
like($core, qr{/js/manager/gaze_tracking\.js}, 'gaze_tracking.js is in the manager bundle');
like($core, qr{/js/manager/face_tracking\.js}, 'face_tracking.js is in the manager bundle');
like($intel_js, qr/jawnosEyeTrackingGuideReady/, 'the Guide section wakes the tracking script');
like($eye_js, qr{/manager/intelligence/guide}, 'the switches post to the guide route');
like($eye_js, qr/op: op, value: value/, 'with the op and value the route reads');
like($eye_js, qr/addEventListener\('pointermove'/, 'pointer movement is the mouse-as-gaze source');
like($eye_js, qr/jawnos:gaze/, 'the tracked point is dispatched as jawnos:gaze');
like($eye_js, qr/jawnos_gaze_ring/, 'the POC draws the tracked ring');
like($eye_js, qr/jawnos_gaze_badge/, 'and the lock-state badge');
like($eye_js, qr{/manager/intelligence/gaze}, 'the tracker posts the gaze point to the gaze route');
like($eye_js, qr/source === 'camera'/, 'a camera gaze source can drive the tracker');
like($eye_js, qr/var DWELL_MS = 1200;/, 'dwell click holds a spot for about a second');
like($eye_js, qr/var DWELL_RADIUS = 0\.035;/, 'with a small screen-fraction radius');
like($eye_js, qr/function eyeDwellUpdate/, 'the page tracks a held gaze');
like($eye_js, qr/data-dwell/, 'and shows the dwell progress on the ring');
like($eye_js, qr/if \(opts\.click\) \{/, 'a fired dwell posts click=1 to the gaze route');
like($eye_js, qr/button: eyeRightClickOn\(\) \? 'right' : 'left'/, 'right-click by dwelling chooses the right button');
like($eye_js, qr/function eyeEdgeOn\(\)/, 'the page reads the edge-push switch');
like($eye_js, qr/function eyeDragOn\(\)/, 'the page reads the drag switch');
like($eye_js, qr/function eyeRightClickOn\(\)/, 'the page reads the right-click switch');
like($eye_js, qr/var DRAG_STALE_MS = 1800;/, 'a held drag is let go when samples stall');
like($eye_js, qr/function eyeDragStart/, 'the page can start a drag');
like($eye_js, qr/function eyeDragRelease/, 'and release it');
like($eye_js, qr/function eyeDragWatch/, 'and watches a held drag');
like($eye_js, qr/drag: 'start'/, 'the grab posts drag=start');
like($eye_js, qr/drag: 'end'/, 'the drop posts drag=end');
like($eye_js, qr/from_x: d\.nx, from_y: d\.ny/, 'the drop carries the grab point for the phone');
like($eye_js, qr/navigator\.sendBeacon/, 'an urgent drag release uses sendBeacon');
like($eye_js, qr/addEventListener\('pagehide'/, 'and releases a held drag when the page goes away');
like($eye_js, qr/data-drag/, 'the ring shows a held drag');
like($eye_js, qr/'#health_eye_edge'/, 'the edge switch posts its change');
like($eye_js, qr/'#health_eye_drag'/, 'the drag switch posts its change');
like($eye_js, qr/'#health_eye_right_click'/, 'the right-click switch posts its change');
like($eye_js, qr/window\.jawnos_eye_click/, 'the page reads the dwell-click switch');
like($eye_js, qr/'#health_eye_click'/, 'the Guide panel switch posts its change');
like($eye_js, qr/function eyePointerOn\(\)/, 'the page reads the gaze-pointer switch');
like($eye_js, qr/'#health_eye_pointer'/, 'the pointer switch posts its change');
like($eye_js, qr/var EDGE_BAND = 0\.03;/, 'edge push uses a narrow screen-edge band');
like($eye_js, qr/var EDGE_DWELL_MS = 600;/, 'edge push starts after a short rest');
like($eye_js, qr/function eyeEdgeDir/, 'the page picks the nearest screen edge');
like($eye_js, qr/wheel: dir/, 'edge push posts the wheel direction');
like($eye_js, qr/eyePointerOn\(\) && eyeEdgeOn\(\) && !gaze\.drag && eyeEdgeDir\(sample\)/, 'the outer edge band does not dwell-click while edge push is on');
like($eye_js, qr/Paused for the mouse/, 'the physical mouse pauses the eye pointer');
like($eye_js, qr/setSource:/, 'the camera script can switch the tracker source');
like($gaze_js, qr/detectSingleFace/, 'the gaze script detects a face frame');
like($gaze_js, qr/withFaceLandmarks/, 'and measures its eye landmarks');
like($gaze_js, qr/jawnos_eye_gaze_cal_v2/, 'the calibration is kept in this browser');
like($gaze_js, qr/localStorage/, 'with localStorage');
like($gaze_js, qr/requestFullscreen/, 'calibration uses the full screen when it can');
like($gaze_js, qr/health_eye_calibrate/, 'the Guide panel starts calibration');
like($gaze_js, qr/health_eye_cal_clear/, 'and can forget the calibration');
like($gaze_js, qr/source: 'camera'/, 'the camera point feeds the same gaze seam');
like($gaze_js, qr/gazeSolve/, 'a least-squares fit maps eyes to the screen');
# ---- gaze v2: eyes plus head pose, robust measurement, adaptive filter ------
like($gaze_js, qr/var FRAME_MAX = 1920;/, 'the gaze canvas keeps up to 1920px frames');
like($gaze_js, qr/inputSize: big \? 416 : 320/, 'face detection runs at a higher input size on large frames');
like($face_js, qr/width: \{ ideal: 1920 \}, height: \{ ideal: 1080 \}, frameRate: \{ ideal: 30 \}/, 'the camera is asked for 1080p at 30fps and settles for what it has');
like($gaze_js, qr/ctx\.getImageData\(x0, y0, bw, bh\)/, 'only the eye region is read from the high-resolution frame');
like($gaze_js, qr/var scale = FRAME_MAX \/ longest;/, 'frames larger than the cap are scaled down by their longest side');
like($gaze_js, qr/CAL_GRID = 9/, 'the calibration starts with the nine head-still dots');
like($gaze_js, qr/CAL_HEAD_STEPS = \[/, 'and adds head-turn steps at the centre');
like($gaze_js, qr/CAL_TOTAL = CAL_GRID \+ CAL_HEAD_STEPS\.length/, 'the step count includes both');
like($gaze_js, qr/Keep your head still/, 'the grid tells the person to hold their head still');
like($gaze_js, qr/turn your head to your left/, 'the head pass asks for a left turn');
like($gaze_js, qr/gazePointInPoly/, 'the iris is measured inside the eye-contour polygon');
like($gaze_js, qr/function gazeEye\(/, 'one eye is measured in its own rotated frame');
like($gaze_js, qr/function gazePose\(/, 'head pose is estimated from the landmarks');
like($gaze_js, qr/yaw: gazeUnit/, 'the head pose carries yaw');
like($gaze_js, qr/pitch: gazeUnit/, 'and pitch');
like($gaze_js, qr/function gazeVecX/, 'each screen axis has its own feature basis');
like($gaze_js, qr/function gazeVecY/, 'for the eyes and the matching head pose');
like($gaze_js, qr/gazePredictFit/, 'the fitted model is applied with its standardization');
like($gaze_js, qr/muX: fx\.mu/, 'the x-axis standardization is stored');
like($gaze_js, qr/ridge = 0\.02/, 'the fit uses a scale-free ridge');
like($gaze_js, qr/worstErr <= 0\.12/, 'an outlying calibration point can be dropped');
like($gaze_js, qr/function gazeSmooth/, 'the gaze point is smoothed adaptively');
like($gaze_js, qr/gazeFilterAlpha/, 'with a velocity-dependent cutoff');
like($gaze_js, qr/function gazeResetFilter/, 'and resets when the face leaves or tracking stops');
like($gaze_js, qr/Calibrate in full screen so the dots reach the screen edges/, 'a non-fullscreen calibration says the edges are missed');
like($gaze_js, qr/Math\.abs\(L\.x - R\.x\) > 1\.0/, 'frames where the eyes disagree are dropped');
like($gaze_js, qr/gs\[i\] >= threshold/, 'the dark pixels are thresholded inside the mask');
# The desktop shell draws the ring above every window when it advertises the overlay.
like($eye_js, qr/eyeOverlayAvailable/, 'the page checks for a native desktop gaze overlay');
like($eye_js, qr/JawnDesktop\.gazeOverlay/, 'using the shell marker');
like($eye_js, qr/action: 'gaze_overlay'/, 'and posts the gaze ring to the shell');
like($eye_js, qr/function eyeOverlaySync/, 'the overlay follows the tracked point and state');
like($eye_js, qr/r\.style\.display = nativeRing \? 'none' : 'block'/, 'the DOM ring yields to the native one');
like($eye_js, qr/eyeOverlayHide\(\);/, 'the overlay hides when tracking stops or the page leaves');
like($face_js, qr{/manager/intelligence/face}, 'the face script posts to the face route');
like($face_js, qr{/js/vendor/face-api/face-api\.min\.js}, 'it loads the vendored face reader');
like($face_js, qr/withFaceDescriptor/, 'and measures a face descriptor');
like($face_js, qr/op: 'verify'/, 'the gate posts the verify op');
like($face_js, qr/ensureCamera: faceEnsureCamera/, 'the gate shares its one camera stream with the gaze script');

# ---- slice 2: the camera runs in bounded sessions, never always-on ----------
like($face_js, qr/session: faceSession/, 'the gate exports session(ms)');
like($face_js, qr/sessionEnd: faceSessionEnd/, 'and sessionEnd()');
like($face_js, qr/sessionActive: faceSessionActive/, 'and sessionActive()');
unlike($face_js, qr/setInterval/, 'no permanent verify interval remains');
unlike($face_js, qr/verifyTimer\s*=\s*setInterval/, 'the 3 s faceVerifyOnce loop is gone');
like($face_js, qr/SESSION_MAX_MS = 30000/, 'a session is capped at thirty seconds');
like($face_js, qr/SESSION_MIN_MS = 500/, 'and floored at half a second');
like($face_js, qr/function faceSession\(ms\) \{/, 'session(ms) clamps and opens the one stream');
like($face_js, qr/faceState\.sessions\+\+;/, 'a repeated session reuses the open stream instead of a second getUserMedia');
like($face_js, qr/faceVerifyOnce\(true\)/, 'one face verify runs at session start when the gate is wanted');
like($face_js, qr/var want = !!window\.jawnos_face_tracking;/, 'with Facial recognition off the session skips the verify');
like($face_js, qr/function faceCloseIfIdle/, 'the stream closes when nothing needs it');
like($face_js, qr/enrolling \|\| faceState\.sessions > 0 \|\| faceCalibrationHold\(\) \|\| faceHoldCount\(\) > 0/, 'an enrol, a live session, a calibration or a gaze hold keeps it open');
like($face_js, qr/holdStart: faceHoldStart/, 'the gate exports a named camera hold');
like($face_js, qr/holdStop: faceHoldStop/, 'and a matching release');
like($face_js, qr/function faceHoldStart\(name\)/, 'the hold keeps the shared camera open without a session timer');
like($face_js, qr/var FACE_VERIFY_EVERY_MS = 4500;/, 'the face gate re-verifies inside the server lease while holding');
like($face_js, qr/function faceVerifyArm\(\)/, 'with a recursive timer rather than an interval');
like($face_js, qr/faceState\.holds\[name\] = true;/, 'a hold is named so another camera user cannot close it');
like($face_js, qr/if \(faceHoldActive\(\)\) \{ return true; \}/, 'sessionActive reports a live hold to the gaze loop');
like($eye_js, qr/holdStart\('gaze'\)/, 'eye tracking holds the camera while both switches are on');
like($eye_js, qr/holdStop\('gaze'\)/, 'and releases the hold when either switch goes off or the page hides');
# The default always-on path is removed: marking the gate wanted opens nothing.
my ($start_fn) = $face_js =~ /(function faceStartVerify\(\) \{.*?
	\})/s;
ok(defined $start_fn && length $start_fn, 'the compatibility start() helper is defined');
unlike($start_fn || '', qr/faceOpenCamera|faceLoad|faceSchedule|setInterval/,
	'toggling Facial recognition on does not open the camera or schedule a verify loop');
my ($stop_fn) = $face_js =~ /(function faceStopVerify\(\) \{.*?
	\})/s;
unlike($stop_fn || '', qr/setInterval|faceSchedule/, 'and stopping leaves no interval to clear');
like($face_js, qr/window\.jawnosFaceTurnSession = faceTurnSession/,
	'the page exposes one session call for the Guide turn paths');
# The gaze loop joins sessions: it starts only during one, and calibration ends
# its own session so the camera closes afterwards.
like($gaze_js, qr/gate\.sessionActive/, 'the gaze loop asks the gate for a live session');
like($gaze_js, qr/state\.calibrating \|\| \(state\.cal && gazeSessionActive\(\)\)/,
	'the loop runs only during a session or a calibration');
like($gaze_js, qr/gazeCalSession\(CAL_SESSION_MS\)/, 'calibration opens a camera session covering its run');
like($gaze_js, qr/holdStart\('calibration'\)/, 'calibration also holds the shared camera for its whole run');
like($gaze_js, qr/holdStop\('calibration'\)/, 'and releases that hold when it ends or cancels');
like($gaze_js, qr/jawnosEyeTrackingApply/, 'a finished calibration re-applies the eye-tracking camera hold');
like($gaze_js, qr/function gazeCalClose\(\) \{.*gazeCalSessionEnd\(\);/s,
	'ending, cancelling or failing calibration releases the camera');
like($gaze_js, qr/hasVideoApi \? live : state\.video/, 'the gaze loop re-reads the live shared video every tick');
like($gaze_js, qr/video\.__jawnosEngineVision/, 'and skips the engine pseudo-video in the browser fallback');
like($gaze_js, qr/frame\.w \* CAL_FRAC/, 'calibration dots span the visible frame');
like($gaze_js, qr/function gazeFrame\(\) \{.*window\.innerWidth \|\| 1/s,
	'in fullscreen the viewport is the full display; otherwise the dots stay inside it');
like($eye_js, qr/Math\.max\(sw, Number\(window\.outerWidth\)/,
	'the eye frame takes the larger of the screen and the window');
like($eye_js, qr/frame_w: Math\.round\(s\.sw\)/, 'each gaze point carries its full-screen frame width');
# Gaze samples exist around a turn because the turn paths open a session.
like($music_speech_js, qr/window\.jawnosFaceTurnSession\(\)/, 'listening through an empty Send opens a session');
like($wire_js, qr/function helpListenToggle\(onText, el\) \{.*?jawnosFaceTurnSession/s,
	'dictation start opens a session');
for my $turn_file ([\$wire_js, 'data\\.gaze', 'the Help turn'],
	[\$assistant_js, 'data\\.gaze', 'an associate turn'],
	[\$companion_js, 'bubble_data\\.gaze', 'the companion bubble']) {
	my ($ref, $field, $what) = @{$turn_file};
	like(${$ref}, qr/window\.jawnosFaceTurnSession\(\)/, "$what opens its camera session");
	like(${$ref}, qr/jawnosFaceTurnSession.*jawnosGazeTurn/s, "$what refreshes it before sending gaze");
}
like($face_js, qr/could not unlock the pointer/, 'a verified face that cannot be armed stays locked');
# The engine vision worker owns the camera when available; the browser stream
# remains the fallback.
like($face_js, qr#/manager/vision/start#, 'the face gate can start the engine vision worker');
like($face_js, qr#/manager/vision/status#, 'and poll its status');
like($face_js, qr#/manager/vision/frame#, 'and read its packed frame for the browser face check');
like($face_js, qr#/manager/vision/stop#, 'and stop the worker when nothing needs it');
like($face_js, qr#/manager/vision/hold#, 'and lease the engine hand pass awake for gesture training');
like($face_js, qr/engineHold: visionHold,/, 'exposing the hand-pass hold on the gate');
like($face_js, qr/engineActive: function \(\) \{ return visionState\.active; \}/, 'the gate exports whether the engine owns the camera');
like($face_js, qr/engineStatus: visionStatus,/, 'and its shared status reader');
like($face_js, qr/function faceEngineCanvas\(\)/, 'the browser face check runs on the engine frame while the engine owns the device');
like($face_js, qr/function faceEnsureEngine\(\)/, 'the gate tries the engine before opening the browser camera');
like($face_js, qr/function visionWaitReady/, 'and waits for the engine models before claiming the camera');
like($face_js, qr/getUserMedia/, 'the browser camera fallback remains');
like($gaze_js, qr/gate\.engineStatus\(\)/, 'the gaze loop reads the engine status when the engine owns the camera');
like($gaze_js, qr/vision\.face_gaze/, 'and uses its eye-reading features');
like($gaze_js, qr/faceapi\.detectSingleFace/, 'the browser face-api gaze path remains the fallback');
like($face_js, qr/op: 'enroll'/, 'enrol posts the enroll op');
like($help, qr/eye_tracking\.js/, 'the help topic names the eye-tracking script');
like($help, qr/face_tracking\.js/, 'the help topic names the face script');
like($help, qr/Eye tracking/, 'the topic explains the eye-tracking switch');
like($help, qr/Calibrate eyes/, 'the topic explains the calibration button');
like($help, qr/short-lived unlock/, 'the topic says the server keeps the same unlock');
like($help, qr/gaze_tracking\.js/, 'the topic names the gaze script');
like($help, qr/The Guide can start or stop it too/, 'the topic says the Guide can toggle eye tracking');
like($template, qr/You can also ask the Guide to turn eye tracking on or off/, 'the question-mark hint says the Guide can toggle it');
like($help, qr/Facial recognition/, 'the topic explains the facial-recognition switch');
like($eye_js, qr/if \(eyeOn\(\) && faceOn\(\) && eyeBackgroundActive\(\)\)/,
	'the face gate runs while both switches are on, and while hidden only when the native Jawn is active');
like($eye_js, qr/document\.addEventListener\('visibilitychange', function \(\) \{ eyeApply\(\); \}\)/,
	'the page re-checks the camera hold when visibility changes');
like($face_js, qr/if \(!faceCameraAllowed\(\)\) \{ return; \}/,
	'the verify loop declines to start while hidden without a native Jawn');
# The camera stays on while the WebUI is minimized when the desktop/adaptive Jawn is active.
like($companion_js, qr/function thejawnCompanionNativeActive/, 'the companion reports when the native desktop/adaptive Jawn is on the glass');
like($companion_js, qr/function thejawnCompanionCameraAllowed/, 'and whether the camera may run while the page is hidden');
like($companion_js, qr/window\.jawnosCompanionCameraAllowed = thejawnCompanionCameraAllowed/, 'exposing that rule to eye tracking');
like($companion_js, qr/data-voice-overlay/, 'the native overlay counts as an active Jawn');
like($companion_js, qr/el\.attr\('data-voice-surface'\) \|\| ''\) === 'adaptive'/, 'adaptive is recognised as a surface');
like($companion_js, qr/&& !!thejawnVoiceAdaptiveNativeUp/, 'with its native companion present');
like($companion_js, qr/function thejawnCompanionGazeNotice/, 'the page re-notifies eye tracking when the surface changes');
like($companion_js, qr/window\.jawnosGestureWatchSync/, 'the companion re-syncs the gesture watch when the native Jawn changes');
like($eye_js, qr/function eyeBackgroundActive/, 'eye tracking asks whether the camera may run while hidden');
like($eye_js, qr/window\.jawnosCompanionCameraAllowed/, 'using the companion rule');
like($eye_js, qr/eyeOverlaySync\(eyeBackgroundActive\(\) && gaze\.source === 'camera'/, 'the native ring keeps showing while minimized with the native Jawn');
like($eye_js, qr/if \(!faceOn\(\) \|\| !eyeBackgroundActive\(\) \|\| !unlocked/, 'dwell and edge checks use the same hidden rule');
like($gaze_js, qr/function gazeBackgroundAllowed/, 'the gaze loop asks the same question');
like($gaze_js, qr/if \(!gazeOn\(\) \|\| !gazeFaceOn\(\) \|\| !gazeBackgroundAllowed\(\)\) \{ gazeStop\(\); return; \}/, 'it keeps running while hidden only when the native Jawn is active');
like($face_js, qr/function faceCameraAllowed/, 'the face gate asks the same question');
like($face_js, qr/function faceCameraReading/, 'the face gate reads the live camera mode');
like($face_js, qr/getVideoTracks\(\)/, 'from the video track settings');
like($face_js, qr/function faceCameraFormat/, 'and formats it as width×height @ fps');
like($face_js, qr/camera: faceCameraReading,/, 'exposed on the face gate as camera()');
like($face_js, qr/cameraText: faceCameraText,/, 'and cameraText()');
like($eye_js, qr/function eyeCameraSuffix/, 'the gaze status adds the chosen camera mode');
like($eye_js, qr/gate\.cameraText\(\)/, 'reading it from the face gate');
like($eye_js, qr/eyeT\('Camera'\)/, 'with a Camera label');
like($eye_js, qr/dragging \+ eyeCameraSuffix\(\)/, 'shown beside the active gaze status');
like($help, qr/status line names the mode it is using/, 'the topic says the eye status shows the camera mode');
like($face_js, qr/if \(!faceCameraAllowed\(\) \|\| !faceState\.wantVerify \|\| !faceNeedCamera\(\)\) \{ return; \}/, 'face re-verification continues for the pointer while hidden with the native Jawn');
like($face_js, qr/if \(!faceCameraAllowed\(\) && !faceState\.stream\)/, 'a hidden session still opens the camera when the native Jawn is active');
like($help, qr/Facial recognition on its own does not run the camera/, 'the topic says facial recognition alone does not open the camera');
like($help, qr/never unlocks the house/, 'and keeps the profile honest about what it is not');
like($help, qr/native overlay above every window/, 'the topic says the ring stays visible over other windows');
like($help, qr/turn your head left, right, up and down/, 'the topic describes the head-turn calibration steps');
like($help, qr/highest resolution it offers/, 'the topic says the camera uses its highest resolution');
like($help, qr/with the WebUI minimized/, 'the topic says the camera keeps running when minimized with the desktop Jawn');

# ------------------------------------------------------- a face measurement
my $owner = { uuid => 'p-face-owner', name => 'Face Owner Test', app => 'face_owner_test', privilege => 'resident' };
my $other = { uuid => 'p-face-other', name => 'Face Other Test', app => 'face_other_test', privilege => 'resident' };
for my $p ($owner, $other) {
	&subs::db_insert('people', {
		%{$p}, status => 'active', created => &subs::rightNow(), ost => &subs::rightNow(),
	});
}

my @base = map { sin($_ * 0.37) } (1 .. 32);
my @near = map { $_ + 0.0005 } @base;
my @far  = map { $_ + 1.0 } @base;

is(&subs::face_print_distance(\@base, \@base), 0, 'a vector has distance zero from itself');
cmp_ok(&subs::face_print_distance(\@base, \@far), '>', 0.55, 'a different face is far away');
ok(!&subs::face_print_enroll({ embedding => [], person_uuid => $owner->{uuid} })->{'ok'}, 'an empty vector is refused');
ok(!&subs::face_print_enroll({ embedding => [ 'x' ], person_uuid => $owner->{uuid} })->{'ok'}, 'a non-number is refused');
ok(!&subs::face_print_enroll({ embedding => [ 0.1, 0.2 ], person_uuid => $owner->{uuid} })->{'ok'}, 'a short vector is refused');
ok(!&subs::face_print_match([ 1, 2 ])->{'ok'}, 'a short match vector is refused');

my $enrolled = &subs::face_print_enroll({
	embedding => \@base, person_uuid => $owner->{uuid}, model => 'face-api-128', source => 'intelligence',
});
ok($enrolled->{'ok'}, 'the owner face enrols');
is($enrolled->{'name'}, 'Face Owner Test', 'the reply names the owner');
is($enrolled->{'dim'}, scalar(@base), 'the dimension is kept');
my $profiles = &subs::face_print_list();
is(scalar @{$profiles}, 1, 'the profile is listed');
is($profiles->[0]->{'person_uuid'}, $owner->{uuid}, 'and belongs to the owner');
ok(!exists $profiles->[0]->{'embedding'}, 'the list never carries the vector');

my $same = &subs::face_print_match(\@near, { only_person_uuid => $owner->{uuid} });
ok($same->{'ok'} && $same->{'verified'}, 'the owner matches their own face');
is($same->{'name'}, 'Face Owner Test', 'and is named on a match');
cmp_ok($same->{'distance'}, '<=', $same->{'threshold'}, 'at or under the threshold');
my $stranger = &subs::face_print_match(\@far, { only_person_uuid => $owner->{uuid} });
ok($stranger->{'ok'} && !$stranger->{'verified'}, 'a different face does not match');
ok(!defined $stranger->{'name'}, 'an unverified match names nobody');

# Another person's enrolled face never opens the owner's gate.
my $other_enrolled = &subs::face_print_enroll({ embedding => \@far, person_uuid => $other->{uuid} });
ok($other_enrolled->{'ok'}, 'another person can have a profile');
my $wrong_person = &subs::face_print_match(\@far, { only_person_uuid => $owner->{uuid} });
ok(!$wrong_person->{'verified'}, 'another person\'s face does not verify the owner');
my $any_person = &subs::face_print_match(\@far);
ok($any_person->{'verified'}, 'without the owner filter the far face matches its own profile');
is($any_person->{'name'}, 'Face Other Test', 'and names that person');

# ------------------------------------------------------------- the route
package FaceController;
sub new {
	my ($class, %params) = @_;
	return bless { params => { %params }, json => undef }, $class;
}
sub param { return $_[0]->{'params'}{ $_[1] } }
sub render {
	my ($self, %arg) = @_;
	$self->{'json'} = $arg{'json'} if exists $arg{'json'};
	return $self;
}
sub rendered_json { return $_[0]->{'json'} }
package main;

my ($route_owner, $route_actor) = ('face_owner_test', 'face_owner_test');
sub run_guide {
	my (%params) = @_;
	my $c = FaceController->new(%params);
	Manager::action_92407($c);
	return $c->rendered_json();
}
sub run_face {
	my (%params) = @_;
	my $c = FaceController->new(%params);
	Manager::action_92408($c);
	return $c->rendered_json();
}
sub run_gaze {
	my (%params) = @_;
	my $c = FaceController->new(%params);
	Manager::action_92409($c);
	return $c->rendered_json();
}
sub run_eye {
	my (%params) = @_;
	my $c = FaceController->new(%params);
	Manager::action_92410($c);
	return $c->rendered_json();
}
sub run_eye_pointer {
	my (%params) = @_;
	my $c = FaceController->new(%params);
	Manager::action_92412($c);
	return $c->rendered_json();
}
sub run_eye_edge {
	my (%params) = @_;
	my $c = FaceController->new(%params);
	Manager::action_92413($c);
	return $c->rendered_json();
}
sub run_eye_drag {
	my (%params) = @_;
	my $c = FaceController->new(%params);
	Manager::action_92414($c);
	return $c->rendered_json();
}
sub run_eye_right_click {
	my (%params) = @_;
	my $c = FaceController->new(%params);
	Manager::action_92415($c);
	return $c->rendered_json();
}

{
	local *subs::voice_funnel_self_app = sub { return $route_owner };
	local *subs::person_for_device = sub { return { app => $route_actor } };
	local *subs::self_person_for_session = sub { return $_[0] };
	local *subs::ui = sub { return $_[0] // '' };
	local *subs::formatted_time = sub { return 'when' };
	local *subs::home = sub { my ($path) = @_; $path =~ s{^~}{$sandbox}; return $path; };

	my $route_device = 'computer';
	my $phone_reply;
	my @phone_calls;
	local *subs::device_setter = sub { return $route_device; };
	local *subs::device_call = sub {
		my ($method, $args) = @_;
		push @phone_calls, [ $method, { %{ (ref $args eq 'HASH' ? $args : {}) } } ];
		return $phone_reply if defined $phone_reply && ($method eq 'pointer.move' || $method eq 'pointer.click' || $method eq 'pointer.drag');
		return { ok => 1, x => 1, y => 1, width => 1080, height => 2340 } if $method eq 'pointer.move';
		return { ok => 1, x => 1, y => 1, width => 1080, height => 2340 } if $method eq 'pointer.click';
		return { ok => 1, x => 1, y => 1, width => 1080, height => 2340 } if $method eq 'pointer.drag';
		return { ok => 1 } if $method eq 'pointer.hide';
		return undef;
	};
	my %switches = (eye_tracking => 'on', face_tracking => 'on', eye_click => 'off', eye_pointer => 'on', eye_edge => 'off', eye_drag => 'off', eye_right_click => 'off');
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		$opts ||= {};
		return $switches{$opts->{'setting'}} if ($opts->{'app'} || '') eq 'health'
			&& exists $switches{$opts->{'setting'}};
		return undef;
	};
	my @injected;
	local *Manager::remote_input_apply = sub {
		my ($events) = @_;
		my @copy = map { { %{$_} } } @{ (ref $events eq 'ARRAY' ? $events : []) };
		push @injected, \@copy;
		return scalar @copy;
	};

	my @settings;
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		push @settings, { %{$opts} };
		return 1;
	};

	my $eye = run_guide(op => 'eye_tracking', value => 'on');
	ok($eye->{'ok'}, 'the Eye tracking switch saves');
	is($eye->{'value'}, 'on', 'and answers on');
	my $face = run_guide(op => 'face_tracking', value => 'off');
	ok($face->{'ok'}, 'the Facial recognition switch saves');
	is($face->{'value'}, 'off', 'and answers off');
	is_deeply([ map { [ $_->{'app'}, $_->{'setting'}, $_->{'value'} ] } @settings ],
		[ [ 'health', 'eye_tracking', 'on' ], [ 'health', 'face_tracking', 'off' ] ],
		'the rows the readers ask for are the rows written');
	is_deeply([ map { scalar keys %{$_} } @settings ], [ 3, 3 ], 'no device key means the machine row');

	@settings = ();
	my $click_setting = run_guide(op => 'eye_click', value => 'on');
	ok($click_setting->{'ok'}, 'the Click by dwelling switch saves');
	is($click_setting->{'value'}, 'on', 'and answers on');
	is_deeply([ map { [ $_->{'app'}, $_->{'setting'}, $_->{'value'} ] } @settings ],
		[ [ 'health', 'eye_click', 'on' ] ], 'the dwell-click setting is a machine row');

	@settings = ();
	my $pointer_setting = run_guide(op => 'eye_pointer', value => 'off');
	ok($pointer_setting->{'ok'}, 'the Move the pointer with your eyes switch saves');
	is($pointer_setting->{'value'}, 'off', 'and answers off');
	is_deeply([ map { [ $_->{'app'}, $_->{'setting'}, $_->{'value'} ] } @settings ],
		[ [ 'health', 'eye_pointer', 'off' ] ], 'the gaze-pointer setting is a machine row');
	for my $extra ( [ 'eye_edge', 'edge-push' ], [ 'eye_drag', 'drag' ], [ 'eye_right_click', 'right-click' ] ) {
		@settings = ();
		my $sw = run_guide(op => $extra->[0], value => 'on');
		ok($sw->{'ok'}, "the $extra->[1] switch saves");
		is($sw->{'value'}, 'on', 'and answers on');
		is_deeply([ map { [ $_->{'app'}, $_->{'setting'}, $_->{'value'} ] } @settings ],
			[ [ 'health', $extra->[0], 'on' ] ], "$extra->[1] is a machine row");
	}

	# The Guide's start/stop action: both switches and the live page get the word.
	my @broadcasts;
	local *Websocket::send = sub {
		my ($app, $msg) = @_;
		push @broadcasts, { app => $app, msg => $msg };
		return 1;
	};
	local *Websocket::console_command = sub {
		my ($cmd, @args) = @_;
		return { cmd => $cmd, args => \@args };
	};
	@settings = ();
	my $stopped = run_eye(value => 'off');
	ok($stopped->{'ok'}, 'the Guide eye-tracking route stops the tracker');
	is($stopped->{'value'}, 'off', 'and answers off');
	is_deeply([ map { [ $_->{'app'}, $_->{'setting'}, $_->{'value'} ] } @settings ],
		[ [ 'health', 'eye_tracking', 'off' ], [ 'health', 'face_tracking', 'off' ] ],
		'it turns both Eye tracking and its Facial recognition gate off');
	is($broadcasts[-1]{'app'}, 'tab', 'the live pages are told');
	is_deeply($broadcasts[-1]{'msg'},
		{ console => { cmd => 'eyeTracking', args => [ 'off', 'off' ] } },
		'with the eyeTracking console command');
	@settings = ();
	my $started = run_eye(value => 'on');
	ok($started->{'ok'}, 'the Guide eye-tracking route starts the tracker');
	is($started->{'value'}, 'on', 'and answers on');
	is_deeply([ map { [ $_->{'app'}, $_->{'setting'}, $_->{'value'} ] } @settings ],
		[ [ 'health', 'eye_tracking', 'on' ], [ 'health', 'face_tracking', 'on' ] ],
		'it turns both switches on together');
	my $bad_eye = run_eye(value => 'maybe');
	ok(!$bad_eye->{'ok'}, 'an unknown eye-tracking value is refused');

	@settings = ();
	@broadcasts = ();
	my $detach_route = run_eye_pointer(value => 'detach');
	ok($detach_route->{'ok'}, 'the Guide gaze-pointer route detaches the gaze');
	is($detach_route->{'value'}, 'off', 'and answers off');
	is_deeply([ map { [ $_->{'app'}, $_->{'setting'}, $_->{'value'} ] } @settings ],
		[ [ 'health', 'eye_pointer', 'off' ] ], 'the gaze-pointer setting is a machine row');
	is_deeply($broadcasts[-1]{'msg'},
		{ console => { cmd => 'eyePointer', args => [ 'off' ] } },
		'and tells live pages with the eyePointer console command');
	my $attach_route = run_eye_pointer(value => 'attach');
	ok($attach_route->{'ok'} && $attach_route->{'value'} eq 'on', 'and attaches it again');
	my $bad_pointer = run_eye_pointer(value => 'maybe');
	ok(!$bad_pointer->{'ok'}, 'an unknown gaze-pointer value is refused');
	for my $tc ( [ \&run_eye_edge, 'eyeEdge', 'eye_edge', 'edge-push' ],
		[ \&run_eye_drag, 'eyeDrag', 'eye_drag', 'drag' ],
		[ \&run_eye_right_click, 'eyeRightClick', 'eye_right_click', 'right-click' ] ) {
		my ($fn, $cmd, $setting, $label) = @{$tc};
		@settings = ();
		@broadcasts = ();
		my $r = $fn->(value => 'on');
		ok($r->{'ok'}, "the Guide $label route turns it on");
		is($r->{'value'}, 'on', 'and answers on');
		is_deeply([ map { [ $_->{'app'}, $_->{'setting'}, $_->{'value'} ] } @settings ],
			[ [ 'health', $setting, 'on' ] ], "$label is a machine row");
		is_deeply($broadcasts[-1]{'msg'}, { console => { cmd => $cmd, args => [ 'on' ] } },
			"$label tells live pages with the $cmd console command");
		my $bad = $fn->(value => 'maybe');
		ok(!$bad->{'ok'}, "an unknown $label value is refused");
	}

	# Clear the two profile rows enrolled above, then use the route end to end.
	for my $row ( @{ &subs::face_print_list() } ) {
		&subs::face_print_delete({ uuid => $row->{'uuid'} });
	}
	my $posted = run_face(op => 'enroll', embedding => JSON::PP::encode_json(\@base));
	ok($posted->{'ok'}, 'the route enrols the owner face');
	is($posted->{'name'}, 'Face Owner Test', 'for the house owner');
	is(scalar @{ $posted->{'profiles'} || [] }, 1, 'and returns the profile list');

	my $verified = run_face(op => 'verify', embedding => JSON::PP::encode_json(\@near), device_uuid => 'gaze-desk');
	ok($verified->{'ok'} && $verified->{'verified'}, 'the verify op unlocks the owner');
	ok($verified->{'unlock'}, 'a verified owner face arms the pointer lease');
	my $moved = run_gaze(nx => 0.5, ny => 0.25, device_uuid => 'gaze-desk');
	ok($moved->{'ok'}, 'the gaze route moves the pointer');
	is($moved->{'applied'}, 1, 'one move was injected');
	is_deeply($injected[-1], [ { t => 'move', x => 0.5, y => 0.25 } ], 'the normalized point reaches the desktop input');
	my $clamped = run_gaze(nx => -5, ny => 9, device_uuid => 'gaze-desk');
	ok($clamped->{'ok'}, 'out-of-range coordinates are clamped, not refused');
	is_deeply($injected[-1], [ { t => 'move', x => 0, y => 1 } ], 'the point is clamped to the screen');
	my $click_off = run_gaze(nx => 0.5, ny => 0.25, click => 1, device_uuid => 'gaze-desk');
	ok(!$click_off->{'ok'}, 'a gaze click is refused while dwell click is off');
	like($click_off->{'error'}, qr/Dwell click is off/, 'and says dwell click is off');
	$switches{'eye_click'} = 'on';
	my $clicked = run_gaze(nx => 0.5, ny => 0.25, click => 1, device_uuid => 'gaze-desk');
	ok($clicked->{'ok'}, 'with dwell click on a held gaze clicks');
	is($clicked->{'clicked'}, 1, 'and the reply says it clicked');
	is($clicked->{'applied'}, 3, 'the move and button down/up are applied');
	is_deeply($injected[-1], [
		{ t => 'move', x => 0.5, y => 0.25 },
		{ t => 'button', b => 'left', d => 1 },
		{ t => 'button', b => 'left', d => 0 },
	], 'the click follows the point in one batch');
	my $plain_after = run_gaze(nx => 0.5, ny => 0.25, device_uuid => 'gaze-desk');
	ok($plain_after->{'ok'} && !defined $plain_after->{'clicked'}, 'a move without click stays a move');
	is_deeply($injected[-1], [ { t => 'move', x => 0.5, y => 0.25 } ], 'and injects just the move');
	my $right_off = run_gaze(nx => 0.5, ny => 0.25, click => 1, button => 'right', device_uuid => 'gaze-desk');
	ok($right_off->{'ok'}, 'a right button request still clicks while right-click is off');
	is_deeply($injected[-1], [
		{ t => 'move', x => 0.5, y => 0.25 },
		{ t => 'button', b => 'left', d => 1 },
		{ t => 'button', b => 'left', d => 0 },
	], 'the server keeps a dwell left click unless the right-click switch is on');
	$switches{'eye_right_click'} = 'on';
	my $right_click = run_gaze(nx => 0.5, ny => 0.25, click => 1, button => 'right', device_uuid => 'gaze-desk');
	ok($right_click->{'ok'} && ($right_click->{'button'} // '') eq 'right', 'with right-click on the dwell sends the right button');
	is_deeply($injected[-1], [
		{ t => 'move', x => 0.5, y => 0.25 },
		{ t => 'button', b => 'right', d => 1 },
		{ t => 'button', b => 'right', d => 0 },
	], 'the right button is pressed and released after the move');
	$switches{'eye_right_click'} = 'off';
	$switches{'eye_pointer'} = 'off';
	my $detached = run_gaze(nx => 0.5, ny => 0.25, device_uuid => 'gaze-desk');
	ok(!$detached->{'ok'}, 'a gaze move is refused while the gaze is detached from the mouse');
	like($detached->{'error'}, qr/Gaze pointer is off/, 'and says the gaze pointer is off');
	my $detached_click = run_gaze(nx => 0.5, ny => 0.25, click => 1, device_uuid => 'gaze-desk');
	ok($detached_click->{'ok'} && $detached_click->{'clicked'}, 'a dwell click still works while the gaze is detached');
	is_deeply($injected[-1], [
		{ t => 'move', x => 0.5, y => 0.25 },
		{ t => 'button', b => 'left', d => 1 },
		{ t => 'button', b => 'left', d => 0 },
	], 'and clicks at the gaze point without continuous pointer movement');
	$switches{'eye_pointer'} = 'on';
	my $edge_off = run_gaze(nx => 0.5, ny => 0.99, wheel => 'down', device_uuid => 'gaze-desk');
	ok($edge_off->{'ok'} && !defined $edge_off->{'pushed'}, 'edge push does not scroll while its switch is off');
	is_deeply($injected[-1], [ { t => 'move', x => 0.5, y => 0.99 } ], 'only the move is injected');
	$switches{'eye_edge'} = 'on';
	my $pushed = run_gaze(nx => 0.5, ny => 0.99, wheel => 'down', device_uuid => 'gaze-desk');
	ok($pushed->{'ok'}, 'edge push scrolls at the gaze point');
	is($pushed->{'pushed'}, 'down', 'and says which way it pushed');
	is_deeply($injected[-1], [
		{ t => 'move', x => 0.5, y => 0.99 },
		{ t => 'wheel', dy => 1, dx => 0 },
	], 'the wheel follows the move in one batch');
	my $bad_wheel = run_gaze(nx => 0.5, ny => 0.99, wheel => 'sideways', device_uuid => 'gaze-desk');
	ok(!defined $bad_wheel->{'pushed'}, 'an unknown edge direction is ignored');
	$switches{'eye_edge'} = 'off';
	my $drag_off = run_gaze(nx => 0.5, ny => 0.25, drag => 'start', device_uuid => 'gaze-desk');
	ok(!$drag_off->{'ok'}, 'drag by dwelling is refused while its switch is off');
	like($drag_off->{'error'}, qr/Drag by dwelling is off/, 'and says drag by dwelling is off');
	$switches{'eye_drag'} = 'on';
	my $drag_start = run_gaze(nx => 0.5, ny => 0.25, drag => 'start', device_uuid => 'gaze-desk');
	ok($drag_start->{'ok'} && $drag_start->{'dragging'}, 'with drag on the first dwell grabs');
	is($drag_start->{'drag'}, 'start', 'and says it started');
	is_deeply($injected[-1], [
		{ t => 'move', x => 0.5, y => 0.25 },
		{ t => 'button', b => 'left', d => 1 },
	], 'the grab presses the left button at the gaze point');
	$switches{'eye_pointer'} = 'off';
	my $drag_release = run_gaze(nx => 0.8, ny => 0.6, drag => 'end', device_uuid => 'gaze-desk');
	ok($drag_release->{'ok'} && $drag_release->{'released'}, 'a desktop drag end releases the button even when the pointer detaches');
	is_deeply($injected[-1], [ { t => 'button', b => 'left', d => 0 } ], 'and lifts the left button');
	$switches{'eye_pointer'} = 'on';
	$switches{'eye_drag'} = 'off';
	my $no_point = run_gaze(nx => 'abc', ny => 0.5, device_uuid => 'gaze-desk');
	ok(!$no_point->{'ok'}, 'a malformed gaze point is refused');
	my $wrong_device = run_gaze(nx => 0.5, ny => 0.5, device_uuid => 'another-device');
	ok(!$wrong_device->{'ok'} && $wrong_device->{'locked'}, 'another device has no lease');
	my $denied = run_face(op => 'verify', embedding => JSON::PP::encode_json(\@far), device_uuid => 'gaze-desk');
	ok($denied->{'ok'} && !$denied->{'verified'}, 'a stranger stays locked');
	ok(!defined $denied->{'name'}, 'and is not named');
	ok(!$denied->{'unlock'}, 'a stranger does not arm the pointer lease');
	my $after_denied = run_gaze(nx => 0.5, ny => 0.5, device_uuid => 'gaze-desk');
	ok(!$after_denied->{'ok'} && $after_denied->{'locked'}, 'a mismatched face clears the lease');
	$verified = run_face(op => 'verify', embedding => JSON::PP::encode_json(\@near), device_uuid => 'gaze-desk');
	ok($verified->{'ok'} && $verified->{'unlock'}, 'the owner can arm the pointer again');

	# The phone routes the same gaze point through the app's pointer bridge.
	my $before_desktop = scalar @injected;
	$route_device = 'mobile';
	my $phone = run_gaze(nx => 0.25, ny => 0.75, device_uuid => 'gaze-desk');
	ok($phone->{'ok'}, 'the gaze route moves the phone cursor');
	is($phone->{'target'}, 'phone', 'and says it was the phone');
	is($phone_calls[-1][0], 'pointer.move', 'through the Android pointer bridge');
	is_deeply($phone_calls[-1][1], { x => 0.25, y => 0.75 }, 'with the screen fraction');
	is_deeply($phone->{'screen'}, [1080, 2340], 'and the phone display is reported');
	is(scalar @injected, $before_desktop, 'the desktop injector is not used on the phone');
	my $before_phone_click = scalar @phone_calls;
	my $phone_click = run_gaze(nx => 0.25, ny => 0.75, click => 1, device_uuid => 'gaze-desk');
	ok($phone_click->{'ok'}, 'the gaze route taps the phone at the gaze point');
	is($phone_click->{'clicked'}, 1, 'and says it clicked');
	is($phone_calls[-1][0], 'pointer.click', 'through the Android pointer click bridge');
	is_deeply($phone_calls[-1][1], { x => 0.25, y => 0.75, button => 'left' }, 'with the screen fraction and left button');
	is_deeply($phone_click->{'screen'}, [1080, 2340], 'and the phone display is reported');
	is(scalar @phone_calls, $before_phone_click + 1, 'one phone bridge call for the tap');
	$switches{'eye_right_click'} = 'on';
	my $phone_right = run_gaze(nx => 0.25, ny => 0.75, click => 1, button => 'right', device_uuid => 'gaze-desk');
	ok($phone_right->{'ok'} && ($phone_right->{'button'} // '') eq 'right', 'a phone right click asks for the right button');
	is($phone_calls[-1][0], 'pointer.click', 'through the same phone click bridge');
	is_deeply($phone_calls[-1][1], { x => 0.25, y => 0.75, button => 'right' }, 'with the right button');
	$switches{'eye_right_click'} = 'off';
	$switches{'eye_drag'} = 'on';
	my $phone_grab = run_gaze(nx => 0.2, ny => 0.3, drag => 'start', device_uuid => 'gaze-desk');
	ok($phone_grab->{'ok'} && $phone_grab->{'dragging'}, 'the phone drag start moves the gaze dot');
	is($phone_calls[-1][0], 'pointer.move', 'without a gesture yet');
	is_deeply($phone_calls[-1][1], { x => 0.2, y => 0.3 }, 'to the grab point');
	my $phone_drop = run_gaze(nx => 0.8, ny => 0.7, from_x => 0.2, from_y => 0.3, drag => 'end', device_uuid => 'gaze-desk');
	ok($phone_drop->{'ok'} && $phone_drop->{'dragged'}, 'the phone drag end replays the drag');
	is($phone_calls[-1][0], 'pointer.drag', 'through the Android pointer drag bridge');
	is_deeply($phone_calls[-1][1], { x => 0.2, y => 0.3, to_x => 0.8, to_y => 0.7 }, 'from the grab to the drop point');
	is_deeply($phone_drop->{'screen'}, [1080, 2340], 'and the phone display is reported');
	$switches{'eye_drag'} = 'off';
	$phone_reply = { ok => 0, error => 'service_not_enabled' };
	my $no_service = run_gaze(nx => 0.5, ny => 0.5, device_uuid => 'gaze-desk');
	ok(!$no_service->{'ok'}, 'no accessibility service refuses the phone pointer');
	like($no_service->{'error'}, qr/accessibility service/, 'and says which service');
	my $no_service_click = run_gaze(nx => 0.5, ny => 0.5, click => 1, device_uuid => 'gaze-desk');
	ok(!$no_service_click->{'ok'}, 'and refuses the phone tap too');
	like($no_service_click->{'error'}, qr/accessibility service to click/, 'with a click-specific message');
	$switches{'eye_drag'} = 'on';
	my $no_service_drag = run_gaze(nx => 0.5, ny => 0.5, drag => 'end', device_uuid => 'gaze-desk');
	ok(!$no_service_drag->{'ok'}, 'and refuses the phone drag too');
	like($no_service_drag->{'error'}, qr/accessibility service to drag/, 'with a drag-specific message');
	$switches{'eye_drag'} = 'off';
	$phone_reply = undef;
	@phone_calls = ();
	my $stop_phone = run_eye(value => 'off');
	ok($stop_phone->{'ok'}, 'the Guide can stop eye tracking on the phone');
	ok((grep { $_->[0] eq 'pointer.hide' } @phone_calls), 'and hides the phone cursor');
	$route_device = 'computer';

	$switches{'face_tracking'} = 'off';
	my $face_off = run_gaze(nx => 0.5, ny => 0.5, device_uuid => 'gaze-desk');
	ok(!$face_off->{'ok'}, 'the pointer stays locked while Facial recognition is off');
	$switches{'face_tracking'} = 'on';
	$switches{'eye_tracking'} = 'off';
	my $eye_off = run_gaze(nx => 0.5, ny => 0.5, device_uuid => 'gaze-desk');
	ok(!$eye_off->{'ok'}, 'the pointer stays locked while Eye tracking is off');
	$switches{'eye_tracking'} = 'on';
	$route_actor = 'face_other_test';
	my $guest = run_gaze(nx => 0.5, ny => 0.5, device_uuid => 'gaze-desk');
	ok(!$guest->{'ok'}, 'another person cannot drive the gaze pointer');
	like($guest->{'error'}, qr/Only the owner/, 'the owner is the door to the pointer');
	$route_actor = 'face_owner_test';

	# The lease itself: per device, per person, short-lived and lock-protected.
	ok(!&subs::face_print_unlock_check({ device => 'unit', person_uuid => $owner->{'uuid'} }), 'no lease is armed before a match');
	my $granted = &subs::face_print_unlock_grant({ device => 'unit', person_uuid => $owner->{'uuid'} });
	ok($granted->{'ok'}, 'a lease can be armed');
	ok(&subs::face_print_unlock_check({ device => 'unit', person_uuid => $owner->{'uuid'} }), 'the matching device and person are unlocked');
	ok(!&subs::face_print_unlock_check({ device => 'unit-2', person_uuid => $owner->{'uuid'} }), 'another device is still locked');
	ok(!&subs::face_print_unlock_check({ device => 'unit', person_uuid => $other->{'uuid'} }), 'another person is still locked');
	&subs::face_print_unlock_grant({ device => 'short', person_uuid => $owner->{'uuid'}, ttl => 0.02 });
	select(undef, undef, undef, 0.06);
	ok(!&subs::face_print_unlock_check({ device => 'short', person_uuid => $owner->{'uuid'} }), 'an expired lease stops the pointer');
	&subs::face_print_unlock_clear({ device => 'unit' });
	ok(!&subs::face_print_unlock_check({ device => 'unit', person_uuid => $owner->{'uuid'} }), 'clearing the device drops its lease');
	&subs::face_print_unlock_grant({ device => 'p1', person_uuid => $owner->{'uuid'} });
	&subs::face_print_unlock_grant({ device => 'p2', person_uuid => $owner->{'uuid'} });
	&subs::face_print_unlock_clear({ person_uuid => $owner->{'uuid'} });
	ok(!&subs::face_print_unlock_check({ device => 'p1', person_uuid => $owner->{'uuid'} })
		&& !&subs::face_print_unlock_check({ device => 'p2', person_uuid => $owner->{'uuid'} }),
		'clearing a person drops every device lease');
	&subs::face_print_unlock_grant({ device => 'all1', person_uuid => $owner->{'uuid'} });
	&subs::face_print_unlock_clear({});
	ok(!&subs::face_print_unlock_check({ device => 'all1', person_uuid => $owner->{'uuid'} }), 'clearing all drops every lease');

	my $bad = run_face(op => 'verify', embedding => 'not json');
	ok(!$bad->{'ok'}, 'a malformed measurement is refused');

	$route_actor = 'face_other_test';
	my $refused_verify = run_face(op => 'verify', embedding => JSON::PP::encode_json(\@near), device_uuid => 'gaze-desk');
	ok(!$refused_verify->{'ok'}, 'another person cannot use the face gate');
	like($refused_verify->{'error'}, qr/Only the owner/, 'the face gate is the owner\'s');
	my $refused = run_face(op => 'enroll', embedding => JSON::PP::encode_json(\@base));
	ok(!$refused->{'ok'}, 'another person cannot enrol a face');
	like($refused->{'error'}, qr/Only the owner/, 'the principal is the door');
	my $refused_forget = run_face(op => 'forget', uuid => 'abc');
	ok(!$refused_forget->{'ok'}, 'another person cannot forget a profile');
	$route_actor = 'face_owner_test';

	my $shape = run_face(op => 'forget', uuid => '..%2fetc');
	ok(!$shape->{'ok'}, 'a bad profile uuid is refused');
	my $profile = ($posted->{'profiles'} || [])->[0] || {};
	my $forgotten = run_face(op => 'forget', uuid => $profile->{'uuid'});
	ok($forgotten->{'ok'}, 'Forget removes the profile');
	my $after_forget = run_gaze(nx => 0.5, ny => 0.5, device_uuid => 'gaze-desk');
	ok(!$after_forget->{'ok'} && $after_forget->{'locked'}, 'forgetting the face profile locks the pointer');
	is(scalar @{ $forgotten->{'profiles'} || [] }, 0, 'and the list comes back empty');
	my $after = run_face(op => 'verify', embedding => JSON::PP::encode_json(\@near));
	ok($after->{'ok'} && !$after->{'verified'}, 'with no profile the owner is locked');
}

# ------------------------------------------- the Guide intent
require './perl/help.pl' unless defined &help::guide_intent_plan;
my $off_plan = help::guide_intent_plan('stop eye tracking', app => '');
ok(ref $off_plan eq 'HASH' && ($off_plan->{'action'} // '') eq 'app'
	&& ($off_plan->{'app'} // '') eq 'intelligence'
	&& ($off_plan->{'do'} // '') eq 'eye_tracking'
	&& ($off_plan->{'params'}{'value'} // '') eq 'off',
	'a clear stop eye tracking becomes the Guide app action off');
my $on_plan = help::guide_intent_plan('turn eye tracking on', app => '');
ok(ref $on_plan eq 'HASH' && ($on_plan->{'action'} // '') eq 'app'
	&& ($on_plan->{'do'} // '') eq 'eye_tracking'
	&& ($on_plan->{'params'}{'value'} // '') eq 'on',
	'a clear start eye tracking becomes the Guide app action on');
ok(!defined help::eye_tracking_intent_plan('how does eye tracking work'),
	'a question about eye tracking is not a toggle');
my $detach_plan = help::guide_intent_plan('detach the gaze from the mouse', app => '');
ok(ref $detach_plan eq 'HASH' && ($detach_plan->{'do'} // '') eq 'eye_pointer'
	&& ($detach_plan->{'params'}{'value'} // '') eq 'off',
	'a clear detach gaze becomes the Guide gaze-pointer action off');
my $attach_plan = help::guide_intent_plan('move the pointer with your eyes', app => '');
ok(ref $attach_plan eq 'HASH' && ($attach_plan->{'do'} // '') eq 'eye_pointer'
	&& ($attach_plan->{'params'}{'value'} // '') eq 'on',
	'a clear attach gaze becomes the Guide gaze-pointer action on');
my $stop_mouse_plan = help::guide_intent_plan('stop moving the mouse with my eyes', app => '');
ok(ref $stop_mouse_plan eq 'HASH' && ($stop_mouse_plan->{'do'} // '') eq 'eye_pointer'
	&& ($stop_mouse_plan->{'params'}{'value'} // '') eq 'off',
	'stop moving the mouse with my eyes detaches the gaze');
my $master_plan = help::guide_intent_plan('turn eye tracking off for the mouse pointer', app => '');
ok(ref $master_plan eq 'HASH' && ($master_plan->{'do'} // '') eq 'eye_tracking'
	&& ($master_plan->{'params'}{'value'} // '') eq 'off',
	'a phrase about eye tracking stays the master switch');
ok(!defined help::eye_pointer_intent_plan('how does the gaze pointer work'),
	'a question about the gaze pointer is not a toggle');
my $edge_plan = help::guide_intent_plan('turn edge push off', app => '');
ok(ref $edge_plan eq 'HASH' && ($edge_plan->{'do'} // '') eq 'eye_edge'
	&& ($edge_plan->{'params'}{'value'} // '') eq 'off',
	'turn edge push off becomes the Guide edge action off');
my $drag_plan = help::guide_intent_plan('drag by dwelling on', app => '');
ok(ref $drag_plan eq 'HASH' && ($drag_plan->{'do'} // '') eq 'eye_drag'
	&& ($drag_plan->{'params'}{'value'} // '') eq 'on',
	'drag by dwelling on becomes the Guide drag action on');
my $right_plan = help::guide_intent_plan('right-click with your eyes off', app => '');
ok(ref $right_plan eq 'HASH' && ($right_plan->{'do'} // '') eq 'eye_right_click'
	&& ($right_plan->{'params'}{'value'} // '') eq 'off',
	'right-click with your eyes off becomes the Guide right-click action off');
ok(!defined help::eye_gesture_intent_plan('how does edge push work'),
	'a question about edge push is not a toggle');

# ------------------------------------------- the Display template renders
my $display_src = read_file("$root/templates/apps/display.html.ep");
my $display_html = eval {
	Mojo::Template->new(vars => 1, auto_escape => 1,
		prepend => "sub include { return '' }\nsub subs::lang { return defined \$_[0] ? \$_[0] : '' }\nsub subs::ui { return defined \$_[0] ? \$_[0] : '' }\nsub subs::html_text { return defined \$_[0] ? \$_[0] : '' }\nsub subs::signatorial_designer { return 'me' }\nsub subs::device_setter { return 'computer' }\n")
		->render($display_src, {
			devices => [ 'me', 'computer' ], signatorial => 'me', current_device => 'me', machine_class => 'computer',
			state => { me => {} }, landscapes => [], house => [],
			eye_tracking => 1,
			face_tracking => 1,
			camera_shutter => 1,
			eye_click => 1,
			eye_pointer => 1,
			eye_edge => 1,
			eye_drag => 1,
			eye_right_click => 1,
			face_profiles => [ { uuid => 'fp1', name => 'Face Owner Test', when => 'today' } ],
			subjects => [], voice_ready => 1, voice_why => '', voice_look => 1, voice_profiles => [],
		});
};
is($@, '', 'the Display template renders without dying') or diag($@);
like($display_html // '', qr/id="health_eye_tracking"[^>]*checked/, 'the eye-tracking switch starts checked');
like($display_html // '', qr/id="health_face_tracking"[^>]*checked/, 'the facial-recognition switch starts checked');
like($display_html // '', qr/id="health_camera_shutter"[^>]*checked/, 'the privacy shutter switch starts checked');
like($display_html // '', qr/id="health_eye_click"[^>]*checked/, 'the dwell-click switch starts checked');
like($display_html // '', qr/id="health_eye_pointer"[^>]*checked/, 'the pointer switch starts checked');
like($display_html // '', qr/id="health_eye_edge"[^>]*checked/, 'the edge switch starts checked');
like($display_html // '', qr/id="health_eye_drag"[^>]*checked/, 'the drag switch starts checked');
like($display_html // '', qr/id="health_eye_right_click"[^>]*checked/, 'the right-click switch starts checked');
like($display_html // '', qr/id="health_face_enroll"/, 'the enrol button is drawn');
like($display_html // '', qr/class="health_remove health_face_forget" data-uuid="fp1"/, 'an enrolled face is listed with Forget');
like($display_html // '', qr/health_face_profiles/, 'the profile list is drawn');

done_testing();
