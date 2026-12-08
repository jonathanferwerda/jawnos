# tests-for: templates/apps/clock/machine.html.ep templates/apps/clock/style.html.ep public/js/manager/manager/07_timeshift.js public/css/manager.css
# covers:    The Clock's Time machine face is themed like the rest of the app:
#            its controls sit in cards, every checkbox is on its own full-width
#            row, the panel carries no stray prose, and the ids the keyboard and
#            timeline scripts read are all still present.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root     = repo_root();
my $machine  = read_file("$root/templates/apps/clock/machine.html.ep");
my $style    = read_file("$root/templates/apps/clock/style.html.ep");
my $timeshift = read_file("$root/public/js/manager/manager/07_timeshift.js");
my $manager_css = read_file("$root/public/css/manager.css");

# --- the panel is a themed card layout, not a bare form --------------------
like($machine, qr/\A<%#[\s\S]*?%>\s*<div class="clock_machine_panel">/,
	'the explanatory prose stays inside the comment above the panel');
like($machine, qr/<div class="clock_machine_panel">/, 'the panel has its own wrapper');
like($machine, qr/class="clock_machine_card/, 'the panel groups its controls in cards');
like($machine, qr/class="clock_machine_grid"/, 'select fields sit in a responsive grid');

# --- every checkbox has its own full-width row -----------------------------
my @switches = $machine =~ /<label class="clock_machine_switch">/g;
is(scalar @switches, 4, 'each of the four checkboxes is on its own switch row');
like($machine, qr/class="clock_machine_switch"><input type="checkbox" id="timestamp_in_view"/,
	'Timestamps in view only is a switch row');
like($machine, qr/class="clock_machine_switch"><input type="checkbox" id="ghost_appointments"/,
	'Ghost appointments is a switch row');
like($machine, qr/class="clock_machine_switch"><input type="checkbox" id="clothesline_on"/,
	'Show clothesline is a switch row');
like($machine, qr/class="clock_machine_switch"><input type="checkbox" id="appt_walkman_global"/,
	'Appt walkman controls global time is a switch row');

# --- the legacy wallpaper controls live in the Display app now --------------
unlike($machine, qr/id="background_images"/, 'the legacy Background checkbox is gone');
unlike($machine, qr/id="background_images_opacity"/, 'the legacy opacity slider is gone');
unlike($timeshift, qr/#background_images/, 'the legacy wallpaper handlers are gone');

# --- and the stylesheet makes a switch row full width ----------------------
like($style, qr/\.clock_machine_switch \{[^}]*display:flex[^}]*width:100%/s,
	'a switch row is a full-width flex row');
like($style, qr/\.clock_machine_switch \+ \.clock_machine_switch \{ border-top:1px solid var\(--line\); \}/,
	'consecutive switch rows are separated by the theme line');
like($style, qr/\.clock_machine_switch input\[type=checkbox\] \{[^}]*accent-color:#2f8f6d/s,
	'the switch checkbox uses the app accent');

# --- the shift readout is themed, with no legacy global hardcoding ---------
like($style, qr/\.clock_machine_readout \{[^}]*font-size:13px/s,
	'the shift readout is sized by the theme class');
unlike($manager_css, qr/#timeshift_viewer\s*\{/,
	'manager.css no longer hardcodes the shift readout');

# --- the ids other scripts read are still here -----------------------------
for my $id (qw(i calculate_it appt_view_toggle time_machine update_frequency
	timeshift timeshift_viewer timeshift_scope scope layout sorts filter accounts projects
	timestamp_in_view ghost_appointments clothesline_on appt_walkman_global)) {
	like($machine, qr/id="$id"/, "the panel still carries #$id");
}

# --- the appointments toggle is themed, not an inline green ----------------
like($timeshift, qr/view\.addClass\('on'\);/, 'the toggle turns on with the theme class');
like($timeshift, qr/view\.removeClass\('on'\);/, 'and off by removing it');
unlike($timeshift, qr/background-color': 'green'/, 'no inline green is left behind');
like($machine, qr/\$\('#appt_view_toggle'\)\.addClass\('on'\)/,
	'the first paint restores the toggle class');

done_testing();
