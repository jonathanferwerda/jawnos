#!/usr/bin/perl
# tests-for: desktop/jawnos_desktop/widget.py, public/js/manager/thejawn_companion.js
# The floating Jawn's bubble opens beside his face, on the side of the glass
# that has room, and the WebUI's Desktop overlay switch tells the truth when
# the native overlay does not come up.
use strict;
use warnings;
use Test::More;
use File::Spec;
use FindBin;

my $root = File::Spec->rel2abs(File::Spec->catdir($FindBin::Bin, File::Spec->updir));

sub slurp {
	my ($rel) = @_;
	my $path = File::Spec->catfile($root, split m{/}, $rel);
	open my $fh, '<:raw', $path or die "$path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $widget = slurp('desktop/jawnos_desktop/widget.py');
my $js = slurp('public/js/manager/thejawn_companion.js');

# The face and the bubble stand side by side, so a long bubble uses width the
# screen has instead of growing the window off the bottom of the glass.
like($widget,
	qr{self\.row = Gtk\.Box\(orientation=Gtk\.Orientation\.HORIZONTAL},
	'the bubble and the face share a horizontal row');
like($widget, qr{def _bubble_side\(self\)},
	'the widget chooses a side for the bubble');
like($widget, qr{def _bubble_fits\(self, side, face_x, width\)},
	'the widget asks which side of the face has room');
like($widget, qr{if right:\n            side = "right"\n        elif left:\n            side = "left"},
	'right is preferred, then left, whichever has room');
like($widget, qr{# He moved: an open bubble must still fit beside him\.\n\s*self\._bubble_side\(\)},
	'a dropped face flips an open bubble to a side that fits');
like($widget, qr{self\.window\.move\(left, top\)\n        if self\.bubble\.get_visible\(\):\n\s*# An open bubble must still fit beside him while he is dragged},
	'a bubble stays on a fitting side while the face is dragged');
like($widget, qr{self\.row\.reorder_child\(self\.bubble, 0\)},
	'the bubble can open to the left of the face');
like($widget, qr{self\.row\.reorder_child\(self\.overlay, 0\)},
	'the face can stand to the left of the bubble');
my $calls = () = $widget =~ /self\._bubble_side\(\)/g;
cmp_ok($calls, '>=', 2,
	'every bubble that shows picks its side first');

# The Desktop overlay row posts the surface and only claims the native Jawn
# once the manager says the widget is on the glass.
like($js, qr{/manager/sound/wake/surface},
	'the switch posts the surface to the manager');
like($js, qr{if \(!r \|\| !r\.widget_running\)},
	'the switch checks that the overlay actually came up');
like($js, qr{el\.attr\('data-voice-surface', 'webui'\),?;},
	'a switch that failed leaves the page companion in the WebUI');

# The page watches the native widget's pid through the same wake reading, so a
# quit overlay hands the desk back without a reload.
like($js, qr{function thejawnVoiceNativeWatch},
	'the page watches the native widget while it owns the desk');

# One menu serves both Jawns.
like($js, qr{id: 'surface:desktop', label: 'Desktop overlay'},
	'both Jawns show the same Desktop overlay row');

# The native widget posts the same surface route as the page.
like($widget, qr{/manager/sound/wake/surface},
	'the native widget switches the surface through the same route');

# The webui keeps the last two turns the same way the native bubble does:
# one row from him, one row from the person.
like($js, qr{thejawn_bubble_reply},
	'the page bubble keeps his last turn');
like($js, qr{thejawn_bubble_you},
	'the page bubble keeps the person\'s last turn');

done_testing;
