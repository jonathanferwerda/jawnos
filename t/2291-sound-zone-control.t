#!/usr/bin/perl
# tests-for: lib/JawnOS/Controller/manager_sound.pm lib/JawnOS/Routes/manager_sound.pm templates/apps/sound.html.ep public/js/manager/sound/01_patchbay.js perl/help/topics_apps.pl
# covers:    the Sound Patchbay zone control (P6, job 00000807): GET
#            /manager/sound/zones lists the mDNS amp/watch nodes with their
#            declared latency, buffer and state and whether the plan already
#            names them; POST /manager/sound/zone turns one node into a plan
#            `zone` sink plus its bus route through audio_zone_plan_sink and
#            saves the plan through its own write path. The page carries the
#            Zones bus picker, Find zone nodes and an Add zone per node, and
#            the Sound help topic names them in the on-screen words.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

# --- the routes -------------------------------------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_sound.pm");
like($routes, qr{\[\s*53065\s*,\s*'get'\s*,\s*'/manager/sound/zones'}, 'the zone discovery route exists');
like($routes, qr{\[\s*53066\s*,\s*'post'\s*,\s*'/manager/sound/zone',?\s*'action_53066'}, 'the zone save route exists');

# --- the controller ---------------------------------------------------------
my $controller = read_file("$root/lib/JawnOS/Controller/manager_sound.pm");
like($controller, qr/^sub action_53065\b/m, 'the zone discovery action exists');
like($controller, qr/^sub action_53066\b/m, 'the zone save action exists');
like($controller, qr/audio_zone_discover\(/, 'discovery calls the mDNS zone discovery');
like($controller, qr/audio_zone_plan_sink\(/, 'the save turns the node into a plan zone sink');
like($controller, qr/audio_plan_read\(/, 'the save reads the saved plan');
like($controller, qr/audio_plan_write\(/, 'and saves it through its own write path');
like($controller, qr/replaced/, 'adding the same node again replaces its sink in place');

# --- the page ---------------------------------------------------------------
my $template = read_file("$root/templates/apps/sound.html.ep");
like($template, qr/id="sound_zone_bus"/, 'the page has the zone bus picker');
like($template, qr/id="sound_zone_scan"/, 'the page has Find zone nodes');
like($template, qr/id="sound_patch_zones"/, 'the page has the zone node list');

my $js = read_file("$root/public/js/manager/sound/01_patchbay.js");
like($js, qr#url: '/manager/sound/zones'#, 'the page browses the zone route');
like($js, qr#url: '/manager/sound/zone'#, 'and posts a node to the zone save route');
like($js, qr/function soundZoneScan\(/, 'the scan function exists');
like($js, qr/function soundZoneAdd\(/, 'the add function exists');
like($js, qr/sound_zone_add/, 'the Add zone button is wired');
like($js, qr/sound_zone_bus/, 'and the bus picker is read');

# --- the help topic ---------------------------------------------------------
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Find zone nodes/, 'the Sound help names Find zone nodes');
like($help, qr/Add zone/, 'and Add zone');
like($help, qr/The bus a zone node plays/, 'and explains the zone bus picker');

done_testing();
