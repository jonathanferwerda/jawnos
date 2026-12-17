# tests-for: jt/jt_01_globals_ble_house.ino jt/jt_05_loop.ino jt/jt_06_ui_lora_keypad.ino jt/jt_08_display_touch_rooms.ino
# covers:    The deck's room is rebuilt, never stacked. Every push from the panel
#            - a room, a toggle, a watch press - used to add another set of
#            widgets to the screen without deleting the last one, and the room's
#            touch branch rebuilt its bottom row on every touch. The redraw grew
#            with every press until the deck froze and crashed. A toggle push now
#            repaints the one button whose app changed.
#            The bridge pushes the same room every few seconds, so: a
#            byte-identical push is not drawn at all, a push that arrives on a
#            dark panel waits for the wake, and a changed push that is still the
#            same page (its eight names, its page, its auth row) is applied to
#            the widgets already on screen. Measured on the deck: a full rebuild
#            is 210-235 ms (42-49 ms SPI, 48-65 ms widgets, the rest paint), the
#            faces path is ~27 ms. `JAWNROOM [key] [0|1]` on the USB console
#            replays a face change and says which path it took, for the bench.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root    = repo_root();
my $jt_loop = read_file("$root/jt/jt_05_loop.ino");
my $jt_key  = read_file("$root/jt/jt_06_ui_lora_keypad.ino");
my $jt_face = read_file("$root/jt/jt_08_display_touch_rooms.ino");

# --- the room is built on a clean screen -------------------------------------
my ($room) = $jt_face =~ /(void presidents_buttons\(\).*?\n\}\n)/s;
ok($room, 'the room builder was found');

# The flash holds a widget pointer: it has to be forgotten before those widgets
# are deleted, or the next tick paints freed memory.
like($room, qr/button_feedback_forget\(\);\s*lv_obj_clean\(lv_scr_act\(\)\);/,
	'the room rebuild forgets the flash, then clears the screen before it builds');
like($room, qr/for \(int i = 0; i < ROOM_BUTTON_SLOTS; i\+\+\) \{ room_button_obj\[i\] = nullptr; \}/,
	'and drops the pointers to the buttons it just deleted');
like($room, qr/deck_nav_row_reset\(\);\s*button_writer\(\);/,
	'and rebuilds the bottom row it swept away');

# Rendering from inside the builder re-entered LVGL when a click handler
# (when_i_get_in) reached it; loop() renders right after now.
unlike($room, qr/^\s*lv_task_handler\(\);$/m,
	'the builder does not render from inside a click handler');

# --- the bottom row belongs to the screen, not to every touch ------------------
my ($writer) = $jt_face =~ /(void button_writer\(\) \{.*?\n\}\n)/s;
ok($writer, 'the bottom row builder was found');
like($writer, qr/if \(btn1\) \{ return; \}/,
	'the bottom row is built once per screen');
unlike($writer, qr/lv_task_handler/, 'and does not render by itself');

like($jt_key, qr/lv_obj_clean \( lv_scr_act\(\) \);[^\n]*\n\s*deck_nav_row_reset\(\);/,
	'a screen wipe forgets the bottom row pointers it deleted');

# --- one render pass per loop -------------------------------------------------
like($jt_loop, qr/if \(troom != "typewriter" \|\| jw_room != "typewriter"\) \{\s*lv_task_handler\(\);\s*\}/,
	'loop() services LVGL once, not twice in a row');
unlike($jt_loop, qr/if \(troom != "typewriter"\) \{\s*lv_task_handler\(\);\s*\}\s*if \(jw_room != "typewriter"\)/,
	'the duplicate pass is gone');

# --- a local toggle repaints its button too -----------------------------------
like($jt_face, qr/if \(b\) \{ deck_button_face\(b, bm\["b" \+ roomings\]\); \}/,
	'a failed tap repaints its button without rebuilding the room');
unlike($jt_face, qr/before_me = JSON\.stringify\(bm\);\s*presidents_buttons\(\);/,
	'and never rebuilds from inside a click handler');

# --- a toggle push repaints its button, it does not rebuild the room ----------
my $presidents_calls = () = $jt_loop =~ /presidents_buttons\(\);/g;
is($presidents_calls, 1, 'the wake is the loop\'s own build; a push builds through room_redraw_for_push');
like($jt_loop, qr/deck_button_face\(b, bm\["b" \+ String\(key\)\]\)/,
	'a toggle push repaints the button whose app changed');
like($jt_loop, qr/key < ROOM_BUTTON_SLOTS\s*&& !\(flashing && key == button_flash_key\)/,
	'and leaves a button that is still flashing to the flash tick');

# --- an unchanged push, and a push while the panel is dark, are not painted ---
like($jt_loop, qr/uint32_t h = deck_hash\(btmsg\);/,
	'a pushed payload is hashed before anything is drawn');
like($jt_loop, qr/bool same = buttoned_before && btmsg\.length\(\) == before_me\.length\(\)\s*&& h == roomPayloadHash;/,
	'a byte-identical push is recognised as already on screen');
like($jt_loop, qr/else if \(screenAsleep\) \{[^}]*room_dirty = true;/,
	'a changed push that lands on a dark panel is kept for the wake');
like($jt_loop, qr/if \(room_dirty && jw_room == "room"\) \{\s*room_dirty = false;/,
	'the wake builds the room it was owed');
like($jt_face, qr/roomPayloadHash = deck_hash\(body\);\s*\n\s*room_dirty = false;/,
	'a room fetched over wifi is recorded as the drawn payload too');

# --- a changed push repaints faces, and builds only when the page moved --------
like($jt_loop, qr/inplace = room_redraw_for_push\(\);/, 'a changed push goes through the faces-first redraw');
like($jt_face, qr/static bool room_redraw_for_push\(\) \{[\s\S]{0,220}?JSONVar next = JSON\.parse\(before_me\);\s*\n\s*inplace = room_apply_in_place\(next\);/,
	'which parses the payload once and offers it to the face update');
like($jt_face, qr/if \(!inplace\) \{\s*\n\s*presidents_buttons\(\);\s*\n\s*remote_writer\(\);\s*\n\s*presidents_title\(\);/,
	'and rebuilds the room, its authorization row and title only when it cannot');
like($jt_face, qr/static bool room_apply_in_place\(JSONVar &result\) \{/,
	'the face-only update is its own helper');
like($jt_face, qr/lv_label_get_text\(l\)/,
	'it refuses a page whose buttons are not the ones named in the push');
like($jt_face, qr/roomDrawnMeta != room_meta_sig\(\)/,
	'and one whose authorization row, mouse toggle or page moved');
like($jt_face, qr/static void room_meta_update\(JSONVar &result\) \{[\s\S]{0,600}?lv_led_on\(room_meta_led\)[\s\S]{0,400}?lv_label_set_text\(room_meta_label/,
	'the title and the pending-action LED are moved without new widgets');
like($jt_face, qr/roomDrawnPage = room;\s*\n\s*roomDrawnCount = room_count;\s*\n\s*roomDrawnMeta = room_meta_sig\(\);/,
	'the builder records exactly what it drew');
like($jt_key, qr/room_drawn_forget\(\);/, 'a screen wipe forgets that record');

# --- the faces path can be exercised over usb --------------------------------
like($jt_loop, qr/hostLine\.startsWith\("JAWNROOM"\)/, 'the bench replays a face change');
like($jt_face, qr/Serial\.printf\("JAWNROOM b%d=%d faces %u us\\n"/,
	'and reports a face-only redraw in microseconds');
like($jt_face, qr/Serial\.printf\("JAWNROOM b%d=%d rebuild %u us \(%s\)\\n".*roomRefuse/,
	'or names the reason the page had to be rebuilt');

# --- the pass's cost is measured, not guessed ---------------------------------
like($jt_face, qr/uint32_t t0 = micros\(\);[\s\S]{0,300}?dispFlushUs \+= micros\(\) - t0;/,
	'the flush times itself so a slow pass can name the panel');
like($jt_loop, qr/\[deck\] slow loop %u ms[^\n]*flush %u ms\/%u px build %u ms/,
	'and the slow-loop line reports the SPI transfer and the widget build');

done_testing();
