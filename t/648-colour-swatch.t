# tests-for: public/css/universal.css public/css/manager.css
# covers:    Every native colour input shows its chosen colour without opening
#            the picker. The native face is a tiny inset chip inside the
#            generic input border; the shared rule fills the control's swatch
#            in Chromium (Qt WebEngine), keeps the app's own size, and leaves
#            the dark theme's transparent face alone. Marker's active swatch
#            keeps an outline once its yellow background is covered.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $read = sub { scalar read_file("$root/$_[0]") };

my $universal = $read->('public/css/universal.css');
my $manager   = $read->('public/css/manager.css');

# --- the shared swatch ------------------------------------------------------
like($universal, qr/input\[type="color"\] \{\s*-webkit-appearance: none;\s*appearance: none;/s,
	'the native colour face is replaced so the swatch can fill the control');
like($universal, qr/:where\(input\)\[type="color"\] \{ height: 28px; \}/,
	'a low-specificity default height gives the swatch a box');
like($universal, qr/input\[type="color"\]::-webkit-color-swatch-wrapper \{ padding: 0; \}/,
	'the swatch wrapper loses its inset padding');
like($universal, qr/input\[type="color"\]::-webkit-color-swatch \{[^}]*border: 1px solid var\(--line\);[^}]*border-radius:/s,
	'and the swatch itself has a border and the house corner');
like($universal, qr/input\[type="color"\]::-moz-color-swatch \{[^}]*border: 1px solid var\(--line\);/s,
	'with the Firefox spelling kept for other engines');
like($universal, qr/body\.dark_theme input\[type=color\],.*?\{ background-color: transparent; \}/s,
	'the dark theme still gives the native face a transparent bed');

# --- the control is the app's to size --------------------------------------
unlike($universal, qr/input\[type="color"\] \{[^}]*\bwidth:/s,
	'the shared rule does not dictate a width');
unlike($universal, qr/input\[type="color"\] \{[^}]*\bheight:/s,
	'nor a height; Studio, Configure and Marker keep their own');

# --- the manager layout loads it -------------------------------------------
like($read->('templates/layouts/manager.html.ep'), qr/universal\.css/,
	'the manager layout loads the shared stylesheet');

# --- Marker's selection is still visible -----------------------------------
like($manager, qr/\.marker_colour\[status=active\] \{[^}]*outline: 2px solid var\(--accent, #e6b800\);/s,
	'the active Marker swatch keeps an outline over the filled colour');

# --- the pickers the rule covers -------------------------------------------
like($read->('templates/embedded/body.html.ep'), qr/type="color"/,
	'Embedded carries native colour inputs');
like($read->('templates/marker.html.ep'), qr/type="color"/,
	'Marker carries native colour inputs');
like($read->('templates/apps/tasks/settings.html.ep'), qr/type="color"/,
	'Tasks carries a native colour input');
like($read->('templates/editor.html.ep'), qr/type="color"/,
	'the editor carries native colour inputs');

done_testing();
