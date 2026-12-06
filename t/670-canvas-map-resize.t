# tests-for: public/js/manager/mapengine/01_engine.js public/js/manager/weather_radar.js templates/apps/weather/style.html.ep public/js/manager/weather_map.js public/js/manager/configure/09_home_plate_map.js public/js/manager/configure/10_home_plate_trace.js public/js/manager/manager/06_appointment_distance.js public/js/manager/travel.js public/js/manager/travel/01_map_render_points.js
# covers:    the shared canvas resize watcher now covers every map canvas the
#            jawnosMap engine paints: the map engine registers its own draw on
#            create(), so the weather picker, appointment distance, home plate,
#            travel, continent and radar maps redraw at a panel or window
#            resize. The radar's own observer/window handler (a second path) is
#            gone, and the weather picker's canvas no longer takes its CSS size
#            from its backing store, so its container-derived height cannot
#            feed the watcher in a loop.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();
sub js { return read_file("$root/" . shift); }

my $engine    = js('public/js/manager/mapengine/01_engine.js');
my $radar     = js('public/js/manager/weather_radar.js');
my $style     = read_file("$root/templates/apps/weather/style.html.ep");
my $picker    = js('public/js/manager/weather_map.js');
my $home      = js('public/js/manager/configure/09_home_plate_map.js');
my $trace     = js('public/js/manager/configure/10_home_plate_trace.js');
my $distance  = js('public/js/manager/manager/06_appointment_distance.js');
my $travel     = js('public/js/manager/travel.js');
my $travel_pts = js('public/js/manager/travel/01_map_render_points.js');

# ---- the engine is the one registration point -------------------------------
like($engine, qr/jawnosCanvasResizeWatch\(canvas, draw\)/,
	'the engine registers its own draw with the shared watcher');
like($engine, qr/if \(typeof jawnosCanvasResizeWatch === 'function'\)/,
	'the registration is guarded for a page without the core helper');
like($engine, qr/watcher observes the canvas's parent - never the canvas/,
	'the engine says the parent, not the canvas, is observed');
# the watcher owns the debounce/skip/prune; the engine must not add a second
unlike($engine, qr/new ResizeObserver/, 'the engine adds no ResizeObserver of its own');
unlike($engine, qr/\.observe\(canvas\)/, 'the engine never observes the canvas itself');
# the backing-store guard that stops a fractional size reassigning every call
like($engine, qr/if \(canvas\.width !== w\)/, 'the width is only reassigned when it changes');
like($engine, qr/if \(canvas\.height !== h\)/, 'the height is only reassigned when it changes');

# ---- the consumers draw through that engine ---------------------------------
like($picker, qr/window\.jawnosMap\.create\('weather_map_canvas'/, 'the weather picker uses the engine');
like($distance, qr/window\.jawnosMap\.create\(canvas\.id/, 'appointment distance uses the engine');
like($home, qr/window\.jawnosMap\.create\(canvas\.id/, 'the home plate map uses the engine');
like($travel, qr/window\.jawnosMap\.create\('travel_campus'/, 'travel uses the engine');
like($travel_pts, qr/travelMapEngine\(\)/, 'travel points render through the engine');
like($trace, qr/var canvas = opts\.canvas;/, 'the water trace reads the map canvas it is handed');
like($home, qr/homePlateTraceWater\(\{ canvas: st\.map\.canvas/, 'the editor hands the trace the engine canvas');

# ---- the radar's second path is gone ----------------------------------------
unlike($radar, qr/new ResizeObserver/, 'the radar no longer installs a second observer');
unlike($radar, qr/resize\.weatherRadar/, 'the radar no longer has its own window resize handler');
like($radar, qr/window\.jawnosMap\.create\('weather_radar_canvas'/, 'the radar canvas is the engine canvas the watcher covers');
like($radar, qr/function weatherRadarSafeDraw\(\)/, 'the radar keeps safe draw for its tile/layer callbacks');

# ---- the picker's container-derived height cannot feed back -----------------
like($style, qr/#weather_map_canvas\s*\{[^}]*height:\s*0;/s,
	'the picker canvas flex-basis is zero, not its backing-store height');
like($style, qr/#weather_map_canvas\s*\{[^}]*min-height:\s*320px/s,
	'the picker canvas keeps its visible floor');
like($style, qr/height:\s*0;[^}]*flex:\s*1 1 auto/s,
	'the flex line (not the canvas attribute) sizes the picker canvas');

done_testing();
