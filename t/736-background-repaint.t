# tests-for: public/js/chunks/backgroundprinter.js
# covers:    a same-picture poll leaves the backdrop canvas alone. The painter
#            used to assign canvas.width/height (which clears the backing store)
#            before its same-picture early return, so every appointment_viewer
#            poll blanked the wallpaper and returned without redrawing.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JSON::PP qw(decode_json);
use JawnOSTest;

my $repo = root();
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
plan skip_all => 'node is not installed' unless $node && -x $node;

my $harness = "$FindBin::Bin/736-background-repaint-harness.js";
my $out = `$node $harness $repo/public/js/chunks/backgroundprinter.js 2>&1`;
my $result = eval { decode_json($out) };
ok(ref $result eq 'HASH', 'the harness answered JSON')
	or diag($out);

is($result->{'c1'}, 1, 'the first picture clears the canvas once');
is($result->{'d1'}, 1, 'and draws it once');
is($result->{'c2'}, $result->{'c1'}, 'the same picture again does not clear the canvas');
is($result->{'d2'}, $result->{'d1'}, 'and does not redraw it');
cmp_ok($result->{'c3'}, '>', $result->{'c2'}, 'a different picture clears again');
cmp_ok($result->{'d3'}, '>', $result->{'d2'}, 'and redraws');
is($result->{'held_src'}, '/held.jpg', 'a held pick wins over an old in-flight answer');
is($result->{'held_value'}, 'landscape:held',
	'and is written into the payload a timeline pan repaints from');
is_deeply($result->{'backing'}, { width => 800, height => 600 },
	'a picture is drawn at device-pixel resolution (2x the CSS box)');
is($result->{'css_height'}, '300px',
	'and the CSS box stays at the viewport height');
cmp_ok($result->{'cleared_redraws'}, '>', 0,
	'a same picture whose backing store was lost is redrawn, not left blank');
is($result->{'refreshed'}, 1, 'backgroundPrinterRefresh reports the repaint');
cmp_ok($result->{'refresh_redraws'}, '>', 0, 'and the forced repaint draws the picture again');
is($result->{'refreshed_after_poll'}, 1, 'a forced repaint after a wallpaper-less poll still reports');
cmp_ok($result->{'refresh_after_poll_redraws'}, '>', 0,
	'a wallpaper-less poll during the wait does not strand the picture: the repaint draws it again');
is($result->{'last_src'}, '/held.jpg', 'and it repaints the last picture, not the empty poll payload');
is($result->{'toggle_after_refresh'}, 'on', 'and the background_images toggle is restored so polls stop hiding the canvas');
ok($result->{'moved_top'}, 'the backdrop canvas is moved to the top level, out of any container that can hide it');
cmp_ok($result->{'watchdog_redraws'}, '>', 0,
	'a lost backing store is repainted by the watchdog without waiting for a poll or a reload');
cmp_ok($result->{'pixel_watchdog_redraws'}, '>', 0,
	'blank pixels at full size are sampled and repainted by the watchdog');
is($result->{'tone'}, 'dark', 'a pick that names its tone publishes it for the printers');
is($result->{'window_tone'}, 'dark', 'and on the window global canvas text reads');

done_testing();
