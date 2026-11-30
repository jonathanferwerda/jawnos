# tests-for: jw/jw_01_globals.ino jw/jw_03_setup.ino jw/jw_06_net_face.ino jw/jw_11_configure.ino jw/jw_13_serial_lowpower.ino
# covers:    A notification is shown in the clock room's review lines instead of
#            a modal message box that was wider than the panel, covered the
#            bottom row and could not be dismissed. A tap on the face closes it,
#            the Not button reviews the few that fired and says so when none
#            have, and a scheduled notification fires from the slot that armed
#            the timer rather than always slot 0 (which had been nulled).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root       = repo_root();
my $jw_globals = read_file("$root/jw/jw_01_globals.ino");
my $jw_setup   = read_file("$root/jw/jw_03_setup.ino");
my $jw_net     = read_file("$root/jw/jw_06_net_face.ino");
my $jw_config  = read_file("$root/jw/jw_11_configure.ino");
my $jw_sleep   = read_file("$root/jw/jw_13_serial_lowpower.ino");

# --- the panel is the face, not a modal box ---------------------------------
unlike($jw_net, qr/lv_msgbox_create/,
	'a notification no longer builds a message box over the screen');
unlike($jw_net, qr/jw_room = "message";/,
	'and no longer parks the watch in the message room to do it');
like($jw_net, qr/notification_viewing = 1;\s*\n\s*clock_writer\(\);/,
	'it selects the clock room review instead');
like($jw_config, qr/void notification_review\(\) \{\s*\n\s*NotifyMemory \*m = notification_memory_get\(notification_view\);/,
	'the review reads the small ring of fired notifications');
like($jw_config, qr/lv_label_set_text\(notification_lines\[3\], m->text\);/,
	'and shows the remembered text, not a nulled schedule slot');
like($jw_globals, qr/#define NOTIFY_HISTORY_MAX \d+/,
	'the ring is bounded');
like($jw_net, qr/static void notification_remember\(/, 'a fired one is copied into it');
like($jw_net, qr/static NotifyMemory \*notification_memory_get\(int i\)/,
	'and read newest-first');

# --- a tap closes it ---------------------------------------------------------
like($jw_net, qr/static void notification_dismiss\(lv_event_t \*e\)/,
	'a tap handler exists');
like($jw_net, qr/lv_obj_add_flag\(lv_scr_act\(\), LV_OBJ_FLAG_CLICKABLE\);\s*\n\s*lv_obj_add_event_cb\(lv_scr_act\(\), notification_dismiss, LV_EVENT_CLICKED, NULL\);/,
	'and the screen, made clickable, owns it');
like($jw_net, qr/notification_viewing = 0;\s*\n\s*clock_writer\(\);/,
	'dismissing returns to the plain clock');

# --- the Not button always answers -----------------------------------------
like($jw_config, qr/if \(notify_memory_count == 0\)/,
	'Not checks the fired ring');
like($jw_config, qr/lv_label_set_text\(notification_lines\[0\], "No notifications"\);/,
	'and says so when nothing has fired');
unlike($jw_config,
	qr/if \(notification_count > 0\) \{\s*\n\s*if \(notification_viewing == 1\)/,
	'it no longer does nothing on an empty schedule');
like($jw_config, qr/notification_view >= notify_memory_count - 1/,
	'and walks newest to oldest');

# --- the timer fires the slot it was armed from ------------------------------
like($jw_globals, qr/int next_notification_index = -1;/,
	'the armed slot is remembered');
like($jw_net, qr/next_notification_index = i;/,
	'notifications_processor records which slot set the deadline');
like($jw_net, qr/int idx = next_notification_index;/,
	'awake_notifications fires that slot');
unlike($jw_net, qr/notification_display\(notifications\[0\]/,
	'not always slot 0');
like($jw_sleep,
	qr/int idx = next_notification_index;[\s\S]{0,300}?notification_display\(notifications\[idx\]\);/,
	'the light-sleep timer wake fires the same slot');

# --- a doze and a sleep both let the review go ------------------------------
like($jw_config,
	qr/if \(jw_room == "message" \|\| \(jw_room == "watch" && notification_viewing == 1\)\)/,
	'a notification shown in a doze still times out');
like($jw_sleep, qr/notification_viewing = 0;\s*\n\s*buttonMillis = 0;/,
	'and going to sleep clears the review so the wake is a plain clock');

# the HTTP notification test route builds the same object it used to pass as
# two strings, so the debug path keeps working after the signature change
like($jw_setup, qr/note\["title"\] = server\.arg\("title"\);[\s\S]{0,120}?notification_display\(note\);/,
	'the /notification debug route builds the object the display now takes');

done_testing();
