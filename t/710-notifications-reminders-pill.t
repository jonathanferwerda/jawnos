# tests-for: templates/apps/notifications.html.ep public/js/manager/notifications.js perl/help/topics_apps.pl
# covers:    The Notifications app's third pill, Reminders, lists the shared future
#            Clock notifications (kind=notification) with their time and the machines
#            they ring on, and lets the person delete one. The help topic names it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $template = read_file("$root/templates/apps/notifications.html.ep");
my $js = read_file("$root/public/js/manager/notifications.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

# --- the third pill and its panel -------------------------------------------
like($template, qr/id="notifications_app_tab_reminders"[\s\S]*?data-notifications-view="reminders"/,
	'a third Reminders pill names its view');
like($template, qr/aria-controls="notifications_app_view_reminders"/,
	'the pill points at its own panel');
like($template, qr/<%= &subs::ui\('Reminders'\) %>/, 'the pill label is translatable');
like($template, qr/id="notifications_app_view_reminders"[\s\S]*?data-notifications-view-panel="reminders"/,
	'a panel answers the Reminders view');
like($template, qr/id="notifications_app_reminders_list" class="notifications_app_list"/,
	'the panel carries its own list');
like($template, qr/id="notifications_app_reminders_note" class="notifications_app_note"/,
	'and a note line');
like($template, qr/id="notifications_app_reminders_refresh"/,
	'the toolbar has a Refresh button');
like($template, qr/#notifications_app \.notifications_app_reminder \{[^}]*border: 1px solid var\(--line\)/s,
	'a reminder row reuses the panel and line variables');

# --- the view switch allows reminders ---------------------------------------
like($js, qr/view !== 'appointments' && view !== 'reminders'/,
	'the view switch keeps reminders instead of falling back to main');
like($js, qr/if \(view === 'reminders'\) \{ notificationsAppRemindersLoad\(\); \}/,
	'showing reminders loads them');

# --- the loader reads the Clock state and filters notifications -------------
like($js, qr/function notificationsAppRemindersLoad\(\)/, 'there is a reminders loader');
like($js, qr{url: '/manager/clock/state'}, 'the loader reads the Clock state');
like($js, qr/timer\.kind !== 'notification'/, 'it keeps only the notification rows');

# --- the machine line maps all / a signatorial / empty ----------------------
like($js, qr/if \(value === 'all'\) \{ names\.push\(jawnosT\('Every machine'\)\); \}/,
	'all reads as Every machine');
like($js, qr/machine\.value \|\| ''\) === value/, 'a signatorial resolves through the state machines');
like($js, qr/return machine\.label \|\| value;/, 'and is drawn with its label');
like($js, qr/if \(!names\.length\) \{ names\.push\(jawnosT\('Me'\)\); \}/,
	'an empty machine list reads as Me');

# --- a row shows the useful facts -------------------------------------------
like($js, qr/toLocaleString\(\)/, 'the fire time is formatted for the person');
like($js, qr/jawnosT\('link_appointment'\)/, 'an attached appointment is named');
like($js, qr/if \(timer\.silent\)/, 'a silent reminder is marked');
like($js, qr/jawnosT\('Mute'\)/, 'with the Mute marker');
like($js, qr/No reminders are set\./, 'the empty list says so');
like($js, qr/notificationsAppRemindersEsc/, 'every drawn value is escaped');

# --- Delete posts to the Clock and reloads ---------------------------------
like($js, qr/class="notifications_app_reminder_delete" data-uuid=/, 'each row has a Delete button');
like($js, qr{url: '/manager/clock/timer'}, 'Delete posts to the Clock timer route');
like($js, qr/action: 'delete', uuid: uuid/, 'with the action and the reminder uuid');
like($js, qr/success: function\(\) \{ notificationsAppRemindersLoad\(\); \}/,
	'and reads the list again after a delete');
like($js, qr/#notifications_app_reminders_refresh/, 'the Refresh button reloads the view');

# --- the help topic explains the view ---------------------------------------
my ($topic) = $help =~ /(\$topic\{'notifications'\} = \{.*?\n\t\};)/s;
ok(defined $topic && length $topic, 'the notifications help topic is present');
like($topic, qr/Reminders lists/, 'the topic describes the Reminders view');
like($topic, qr/Every machine/, 'it names the every-machine reading');
like($topic, qr/Me when none is named/i, 'and the this-machine reading');
like($topic, qr/Mute/, 'it explains the Mute marker');
like($topic, qr/Delete to remove/, 'and Delete');
like($topic, qr/Refresh/, 'and Refresh');
like($topic, qr/follows the Clock as it changes/, 'the help says the list follows the Clock');

# --- the view follows the Clock live -----------------------------------------
my $router = read_file("$root/public/js/manager/websocket/00_console_router.js");
like($router, qr/jawnosClockRefresh: function \(a\) \{[\s\S]*?dispatchEvent\(new CustomEvent\('jawnos-clock-refresh'\)\)/,
	'the console router turns a Clock refresh into a DOM event');
like($js, qr/\$\(document\)\.on\('jawnos-clock-refresh'/,
	'the Reminders view listens for that event');
like($js, qr/data-notifications-view-panel="reminders"[\s\S]*?prop\('hidden'\)/,
	'and only reloads when its panel is visible');
like($js, qr/timer\.state !== 'running'/, 'the list keeps only the running reminders');

done_testing();
