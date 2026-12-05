# tests-for: jw/jw_03_setup.ino
# covers:    The watch boot overlay lives on LVGL's top layer, not the screen.
#           configRestore() draws the room with lv_obj_clean(lv_scr_act()); a
#           screen child was deleted there and boot_bar was then used after free,
#           which panicked the watch after the clock draw. The overlay and its
#           bar are validity-guarded before every later touch.

use strict;
use warnings;
use Test::More;
use File::Slurp qw(read_file);

my $setup = read_file('jw/jw_03_setup.ino');

like($setup, qr/lv_obj_create\(lv_layer_top\(\)\)/, 'the boot overlay is created on the top layer');
unlike($setup, qr/lv_obj_create\(lv_scr_act\(\)\);/, 'it is not created on the room screen');
like($setup, qr/lv_obj_is_valid\(boot_bar\)/, 'boot_progress guards the bar before using it');
like($setup, qr/lv_obj_is_valid\(boot_overlay\)/, 'the final delete guards the overlay');
like($setup, qr/lv_obj_remove_flag\(boot_overlay, LV_OBJ_FLAG_CLICKABLE\)/,
	'and the overlay never eats a touch meant for the room');

done_testing();
