# tests-for: public/css/manager.css
# covers:    The per-second time text gets its own compositor layer: a running
#            appointment's clock and "Running:" preview so their tick does not
#            repaint the window gradient and table, the taskbar clock so it does
#            not repaint the bar, and the full-screen background printer canvases
#            so a repaint elsewhere does not invalidate the wallpaper.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $css = read_file("$root/public/css/manager.css");

like($css, qr/\.wind \[id\$="_time"\]\s*\{[^}]*will-change:\s*transform/s,
	'a running appointment clock takes its own layer');
like($css, qr/\.wind \[id\$="_time"\]\s*\{[^}]*contain:\s*layout paint/s,
	'so its text cannot invalidate the window around it');
like($css, qr/\.wind \.duration_preview\s*\{[^}]*will-change:\s*transform/s,
	'the running preview does too');
like($css, qr/\.wind \.duration_preview\s*\{[^}]*contain:\s*layout paint/s,
	'and keeps its update inside its own box');
like($css, qr/\.wind \[id\$="_time"\]\s*\{[^}]*font-variant-numeric:\s*tabular-nums/s,
	'the clock does not change width as the digits roll');
unlike($css, qr/\.wind \.time\s*[,{][^}]*will-change:\s*transform/s,
	'static times in a table are not given layers');

# --- the taskbar clock -------------------------------------------------------
my ($clock_rule) = $css =~ /(#taskbar_clock,\s*\.jawnos_taskbar \.taskbar_clock\s*\{[^}]*\})/s;
ok($clock_rule, 'the taskbar clock and every added bar clock share one layer rule');
like($clock_rule, qr/will-change:\s*transform/, 'the clock plate takes its own layer');
like($clock_rule, qr/contain:\s*layout paint/, 'so its tick cannot invalidate the taskbar');
like($clock_rule, qr/font-variant-numeric:\s*tabular-nums/, 'and the digits keep their width');

# --- the background printers -------------------------------------------------
my ($printer_rule) = $css =~ qr/(canvas\.background\s*\{[^}]*\})/s;
ok($printer_rule, 'the background printer canvases have a rule');
like($printer_rule, qr/will-change:\s*transform/, 'a printer canvas is its own layer');
like($printer_rule, qr/contain:\s*layout paint/, 'so an update elsewhere cannot invalidate the wallpaper');

done_testing();
