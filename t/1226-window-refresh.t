# tests-for: public/js/manager/windows.js public/js/mailbox.js public/js/manager/chat.js public/js/manager/phone.js public/js/manager/pen.js public/js/manager/budget.js public/js/manager/editor.js public/js/manager/measures.js public/js/manager/folders.js public/js/manager/folders/02_archive_and_keyboard.js public/js/manager/ide.js public/js/manager/embedded.js public/js/manager/notifications.js public/js/manager/travel.js public/js/manager/travel/02_maps_config_guess.js public/js/manager/studio/04_knobs.js public/js/manager/studio/07_layout.js public/js/manager/studio/03_editing.js public/js/manager/studio/06_controls.js public/js/manager/manager/08_handbook.js public/js/manager/manager/03_box_office.js public/js/music.js public/js/manager/windows/01_storage.js public/js/manager/manager/09_app_back.js public/js/manager/websocket/02_heartbeat_and_reload.js public/js/manager/help.js public/js/manager/search.js perl/Music.pl
# covers:    a setting change or navigation inside an open window refreshes
#           that window in place instead of opening a new one. windowMaker
#           takes a refresh target and restamps the fresh render's
#           window_<timestamp> id onto it, so the exact-id match lands in
#           place; the mail family (mailMaker, contact/phone/email/picker/
#           list/config handlers, Chat's friend pick, Phone reload, Pen's
#           roster saves), Budget, Editor, Measures, Folders (both), IDE,
#           Embedded, Notifications, Travel, Studio, Handbook, Box Office
#           and Music's full-render search name their window. Start-menu
#           openers name none and still open new windows; sites that
#           already send their window's own timestamp (People, Health,
#           Intelligence) were already correct and are untouched.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $windows = read_file("$root/public/js/manager/windows.js");
my $mailbox = read_file("$root/public/js/mailbox.js");
my $chat = read_file("$root/public/js/manager/chat.js");
my $phone = read_file("$root/public/js/manager/phone.js");
my $pen = read_file("$root/public/js/manager/pen.js");
my $budget = read_file("$root/public/js/manager/budget.js");

# --- windowMaker restamps a named refresh onto its window --------------------
like($windows, qr/function windowMaker\(response, fragment, refreshWin, options\)/,
	'windowMaker takes the window a refresh belongs to and the opener\'s options');
like($windows, qr/response = response\.split\('window_' \+ freshStamp\)\.join\(refreshId\);/,
	'and restamps the fresh render onto that window\'s id');
like($windows, qr/fragment = null;/,
	'reparsing the restamped render so the exact-id match refreshes in place');
like($windows, qr/var freshId = proot \? proot\.getAttribute\('id'\) : undefined;/,
	'reading the stamp from the render\'s own root');
like($windows, qr/if \(template && template\.content\)/,
	'windowResponseFragment uses the template parse when the engine has it');
like($windows, qr/document\.createDocumentFragment\(\)/,
	'and falls back to a document fragment when <template>.content is absent (jawn-web)');

# --- mailMaker: in-window commands refresh, start-menu presses open ----------
like($mailbox, qr/var in_window = \(el !== undefined && el !== null && win && win\.length\) \? win : null;/,
	'mailMaker only treats a command from inside a window as a refresh');
like($mailbox, qr/windowMaker\(response, null, in_window\);/,
	'and names that window to windowMaker');
like($mailbox, qr/if \(in_window && in_window\.attr\('id'\)\) \{ fresh_id = in_window\.attr\('id'\); \}/,
	'so its follow-up state lands on the same window');

# --- the mail-family in-window handlers ---------------------------------------
my $src_refreshes = () = $mailbox =~ /windowMaker\(response\.html, null, mailWindowFor\(src\)\)/g;
cmp_ok($src_refreshes, '>=', 6,
	"contact, phone, email, picker, list and config handlers refresh their window ($src_refreshes)");
like($mailbox, qr/var win = \$\('\.wind\[app="mailbox"\]'\)\.last\(\);\s*windowMaker\(response\.html, null, win\.length \? win : null\);/,
	'mailSectionOpen refreshes the open mailbox window');
like($chat, qr/windowMaker\(response, null, mailWindowFor\(src\)\);/,
	'Chat\'s friend/recent pick refreshes its window');
my $chat_openers = () = $chat =~ /windowMaker\(response\);/g;
is($chat_openers, 1,
	'while the Chat start-menu opener still opens a new window (LoRa is consolidated into Chat, with no opener of its own)');
like($pen, qr/penRoomFieldSave\(uuid, ops, el\)/,
	'Pen roster saves send field ops from inside the window, never a whole snapshot');
like($pen, qr/function penRoomFieldFlush\(key\)/,
	'and the field-save queue sends one flight at a time per window');
like($pen, qr/function penOpsNeedBar\(ops\)/,
	'a visible field asks for the bar to be updated in place');
like($pen, qr/function penFieldPost\(incoming, done\)/,
	'a sidebar-only field posts without a render');
like($pen, qr/penRoomBarRefreshById\(key\)/,
	'and a visible field updates the bar without replacing the window');
like($pen, qr/function penRoomBarRefresh\(el\)/,
	'from the sidebar the person just edited');
like($pen, qr/data\[uuid\] = roster/, 'rewriting the @ roster for the edited conversation');
like($pen, qr/pen_room_with'\)\.text\(.*\)\.toggle\(!!people\.length\)/,
	'and a solo conversation keeps the bar, naming it without the cast');
like($pen, qr/#pen_room_bar'\)\.remove\(\)/, 'taking the bar away only when no conversation is selected');
like($pen, qr/function penConversationSelect\(el, uuid, after\)/,
	'selecting a conversation shows the new thread in place');
like($pen, qr/function penConversationDelete\(el, uuid\)/,
	'and a delete picks the next conversation before it shows it');
like($pen, qr/function penThreadReload\(win\)/, 'the thread is re-read without a window render');
like($pen, qr/function penConversationShow\(win, uuid, after\)/, 'and the list and panel follow the choice');
unlike($mailbox, qr/mailMaker\(incoming, appArg, elArg, finish\)/,
	'so no sidebar save replaces the window');
like($pen, qr/function penWindowReload\(win\)/,
	'only a failed thread read falls back to the window render');
like($windows, qr/v\.setAttribute\('timestamp', response_timestamp\)/,
	'a window whose refresh landed takes that render\'s stamp, so an older in-flight refresh cannot overwrite it');

# --- Phone reload --------------------------------------------------------------
like($phone, qr/function jawnPhoneAppReload\(pane, el\)/,
	'the Phone reload names the window it came from');
like($phone, qr/windowMaker\(response, null, win\.length \? win : null\);/,
	'and refreshes it in place');
like($phone, qr/jawnPhoneAppReload\('recent', b\)/, 'a block refreshes its own window');
like($phone, qr/jawnPhoneAppReload\('blocked', b\)/, 'and so does an unblock');
like($phone, qr/jawnPhoneAppReload\(null, this\);/, 'the Phone toggle re-press refreshes the open Phone instead of doubling it');

# --- Budget ---------------------------------------------------------------------
like($budget, qr/windowMaker\(response\.html, null, source\.length \? source : null\);/,
	'Budget refreshes name their source window');

# --- the rest of the audited refresh sites --------------------------------------
my $editor = read_file("$root/public/js/manager/editor.js");
like($editor, qr/windowMaker\(response, null, w\.length \? w : null\);/,
	'the Editor save/delete refreshes its window (its toggle passes none)');

my $measures = read_file("$root/public/js/manager/measures.js");
like($measures, qr/var refresh_win = \(from\.length && !new_window\) \? from : null;/,
	'Measures keeps the in-window element separate from its front-window fallback and leaves a New Window copy untargeted');
like($measures, qr/windowMaker\(response\.window, null, refresh_win\)/,
	'so a toggle still opens, but an edit-save refreshes in place');

my $folders = read_file("$root/public/js/manager/folders.js");
like($folders, qr/windowMaker\(response\.html, null, live_root\.length \? live_root\.closest\('\.wind'\)/,
	'a Folders navigation refreshes its own instance window');
my $folders02 = read_file("$root/public/js/manager/folders/02_archive_and_keyboard.js");
like($folders02, qr/windowMaker\(response\.html, null, \(root && root\.length\) \? root\.closest\('\.wind'\) : null\);/,
	'and the CloudSync list refreshes the window it was clicked in');

my $ide = read_file("$root/public/js/manager/ide.js");
like($ide, qr/windowMaker\(response\.html, null, source\.length \? source : null\);/,
	'an IDE folder/search refresh names its window');
like($ide, qr/\$\(document\)\.on\('click', '#ide_toggle', function\(\) \{\s*ideFolderSelector\(undefined, undefined, ideWind\(this\)\);/,
	'while the IDE toggle passes only its own (windowless) element, so it still opens');

my $embedded = read_file("$root/public/js/manager/embedded.js");
like($embedded, qr/function embeddedDevicesOpener\(done, el\)/,
	'the Embedded opener takes the element it came from');
like($embedded, qr/windowMaker\(response\.html, null, win\.length \? win : null\);/,
	'and refreshes that window');
like($embedded, qr/embeddedDevicesOpener\(null, this\);/, 'the view picker refreshes in place');
like($embedded, qr/embeddedDevicesOpener\(null, input\);/, 'a watch assign redraws its own window');
like($embedded, qr/embeddedDevicesOpener\(null, el\)/, 'and an Embedded setting save does too');

my $notif = read_file("$root/public/js/manager/notifications.js");
like($notif, qr/function notificationsOpener\(timestamp, done, el\)/,
	'the Notifications opener takes its element');
like($notif, qr/notificationsAppApptRefresh\(input\)/, 'turning an appointment on refreshes in place');
like($notif, qr/notificationsAppApptRefresh\(button\)/, 'and turning one off does too');

my $travel = read_file("$root/public/js/manager/travel.js");
like($travel, qr/function travelToggle\(el\)/, 'the Travel toggle takes its element');
like($travel, qr/windowMaker\(response, null, win\.length \? win : null\)/,
	'so deleting a map redraws the Travel window it was deleted in');
like(read_file("$root/public/js/manager/travel/02_maps_config_guess.js"), qr/travelToggle\(a\);/,
	'and the delete handler names itself');

my $studio_knobs = read_file("$root/public/js/manager/studio/04_knobs.js");
like($studio_knobs, qr/function studioInit\(data, el\)/, 'Studio init takes its element');
like($studio_knobs, qr/windowMaker\(response\.html, null, win\.length \? win : null\);/,
	'and refreshes that window rather than opening a second Studio');
like(read_file("$root/public/js/manager/studio/07_layout.js"), qr/var result = studioInitLocal\(data, el\);/,
	'the remote wrapper passes the element through');
like(read_file("$root/public/js/manager/studio/03_editing.js"), qr/\}, this\);/,
	'a new song rebuilds the window it was started in');
like(read_file("$root/public/js/manager/studio/06_controls.js"), qr/studioInit\(null, a\);/,
	'a deleted song redraws its own window');
like(read_file("$root/public/js/manager/studio/06_controls.js"), qr/\}, src\);/,
	'and a restarting setting rebuilds its own window');

my $handbook = read_file("$root/public/js/manager/manager/08_handbook.js");
like($handbook, qr/function handbookTodayGo\(day, el\)/, 'Handbook day navigation takes its element');
like($handbook, qr/windowMaker\(response, null, win\.length \? win : null\);/,
	'so arrows, dates, saves and evaluate stay in the Handbook window');
like($handbook, qr/handbookTodayGo\(\$\(this\)\.attr\('day'\), this\);/,
	'with the arrow naming itself');

my $boxoffice = read_file("$root/public/js/manager/manager/03_box_office.js");
like($boxoffice, qr/var win = \$\('#box_office'\)\.closest\('\.wind'\);/,
	'the Box Office maker derives its open window');
like($boxoffice, qr/windowMaker\(response, null, win\.length \? win : null\);/,
	'so tab switches and policy saves refresh it instead of stacking copies');

my $music = read_file("$root/public/js/music.js");
like($music, qr/windowMaker\(response\.html, null, search_win && search_win\.length \? search_win : null\);/,
	'Music\'s full-render search lands back on the window that searched');
like($music, qr/var window_id = windowMaker\(response, null, refresh_win\);/,
	'and musicToggle names the Music window already open, so a handed list refreshes it instead of appending a second');

# --- a reload restore names its painted shell ------------------------------
# The restore paints the stored shell at the opener's stamp, then the
# server render must land on that same window. Routes that mint their own
# stamp (Music's, mailMaker's) miss the exact-id match and append a second
# window beside the shell, every reload, unless the opener names the shell
# or the route echoes the stamp it was sent.
my $storage_js = read_file("$root/public/js/manager/windows/01_storage.js");
my $centre_writer = read_file("$root/public/js/manager/manager/09_app_back.js");
like($centre_writer, qr/function centreViewWriter\(response, refreshWin, options\)/,
	'centreViewWriter takes the window a render belongs to and the opener\'s options');
like($centre_writer, qr/windowMaker\(response, windowResponseFragment\(response\), refreshWin \|\| null, options \|\| null\);/,
	'and hands the window and options to windowMaker');
like($storage_js, qr/var shell_win = \$\('#window_' \+ timestamp\);/,
	'a restored generic window looks its painted shell up by the opener stamp');
like($storage_js, qr/var html = \(response && typeof response == 'object'\) \? \(response\.window \|\| ''\) : response;/,
	'a generic restore unwraps a { window: ... } envelope as well as bare HTML');
like($storage_js, qr/centreViewWriter\(html, shell_win\.length \? shell_win : null, v\.new_window \? \{ new_window: true \} : null\);/,
	'and names it to the render, so the render lands in the shell instead of beside it');
like($storage_js, qr/mailMaker\(null, i, restored_shell\.length \? restored_shell : null\);/,
	'the mail family restore names its shell too (mailMaker mints its own stamp)');
like($storage_js, qr/if \(!v\.parked && !jawnosWindowRecordLive\(v, i\)\)/,
	'windowSaver prunes records whose window identity is gone (but keeps a parked desk\'s), keeping one a restore restamped');
my $music_route = read_file("$root/perl/Music.pl");
like($music_route, qr/\$window_timestamp = \(\(\$c->param\('timestamp'\)/,
	'the Music route stamps its render with the opener\'s timestamp when one is named');
like($music_route, qr/\}, \$window_timestamp\);/,
	'both its cached-shell and fresh renders wear that stamp');
like($mailbox, qr/\$\('\.wind\[app="' \+ app \+ '"\]\[data-stored-shell="1"\]'\)\.first\(\)/,
	'mailMaker falls back at success time to the still-marked shell its restore painted');
like($windows, qr/landed_shell\.removeAttribute\('data-stored-shell'\)/,
	'and windowMaker unmarks a shell once a live render has landed in it, after the drag repair read the mark');
like($windows, qr/response\.split\('timestamp="' \+ freshStamp \+ '"\'\)\.join\('timestamp="' \+ refreshStamp \+ '"\'\)/,
	'a restamped render also adopts the named window\'s timestamp, so the freshness guard cannot refuse it by a millisecond');
like($windows, qr/var refresh_given = !!refreshWin;/,
	'and a named target that resolved to nothing is remembered as a refresh that lost its window');
like($windows, qr/if \(!refreshId && refresh_given\) \{\s*var live_wins = document\.querySelectorAll\('\.wind\[app="' \+ shell_app \+ '"\]'\);/,
	'so windowMaker adopts the live window of that app and instance instead of appending beside it');
like($windows, qr/if \(!live_fallback\) \{ live_fallback = lw; \}/,
	'preferring that instance\'s window on the render\'s desk, else its first window');
my $folders_main = read_file("$root/public/js/manager/folders.js");
like($folders_main, qr/var live_root = foldersRootFor\(window_id\);/,
	'Folders re-queries its root at success time: a concurrent refresh destroys the element captured at call time');
like($folders_main, qr/windowMaker\(response\.html, null, live_root\.length \? live_root\.closest\('\.wind'\)/,
	'and names the live window it finds, so the second refresh replaces instead of appending a duplicate');
like($folders_main, qr/window_id = \$\('\.wind\[app="folders"\]'\)\.first\(\)\.attr\('data-window-id'\)/,
	'a bare foldersOpener() refreshes an instance already on screen instead of minting a new one beside it');
like($centre_writer, qr/appt_target = on_desk\.length \? on_desk\.first\(\) : \(desk \? null : existing\.first\(\)\)/,
	'an appointment press or tab mirror names this desk\'s existing appointment window, so it refreshes in place instead of appending a second');
like($centre_writer, qr/centreViewWriter\(response, appt_target\);/,
	'and a copy only on another desk is left alone — one appointment window per workspace');
like($windows, qr/\.wind\[app="' \+ shell_app \+ '"\]\[data-stored-shell="1"\]/,
	'and a render naming no window adopts the still-marked shell painted for its restore');
like($windows, qr/if \(shell_instance && \(sh\.getAttribute\('data-window-id'\) \|\| ''\) !== shell_instance\) \{ continue; \}/,
	'matching that shell by instance and desk, so two windows of one app each land on their own shell');
like($storage_js, qr/foldersOpener\(\{ window_id: \(v && v\.window_id\) \|\| '', new_window: v\.new_window \? 1 : 0 \}\)/,
	'and the Folders restore passes its record\'s instance and New Window flag, like Terminal passes its session id');
like($storage_js, qr/else if \(i == 'intelligence'\) \{\s*if \(typeof intelligenceOpener === 'function'\) \{ intelligenceOpener\(timestamp\); \}/,
	'Intelligence restores through its own opener, so its { window: ... } envelope is painted instead of dropped');

# --- a live update redraws in place instead of opening a second copy ----------
my $heartbeat = read_file("$root/public/js/manager/websocket/02_heartbeat_and_reload.js");
like($heartbeat, qr/email: 1, chat: 1, pen: 1/,
	'the mail family is bespoke on a live update, like Mailbox');
like($heartbeat, qr/if \(typeof jawnosWindowRefreshTargetSet == 'function'\) \{ jawnosWindowRefreshTargetSet\(this\); \}/,
	'and every other open app names its window in flight before its opener runs');
like($windows, qr/function jawnosWindowRefreshTargetSet\(win\)/,
	'windowMaker keeps a refresh target by app, instance and desk');
like($windows, qr/var refresh_el = jawnosWindowRefreshTargetTake\(shell_app, shell_terminal, shell_instance, shell_desk\);/,
	'and adopts it when the render lands, so the update replaces the window instead of appending a second');
like($windows, qr/function jawnosWindowRestoreStampSet\(app, stamp, v\)/,
	'a restore names the stamp its render will wear');
like($windows, qr/var restore_stamp = jawnosWindowRestoreStampTake\(shell_app, shell_terminal, shell_instance, shell_desk, shell_stamp\);/,
	'and a render that minted its own stamp adopts the restore\'s, landing with the shell');
like($storage_js, qr/jawnosWindowRestoreStampSet\(i, timestamp, v\);/,
	'appWindowOpenerNow records that stamp for a restore');
like($storage_js, qr/jawnosWindowRecordLive\(v, i\)/,
	'windowSaver keeps a record while a window with its identity is live, even under a restamped id');
like($windows, qr/function jawnosLastGestureWindow\(app, terminal, instance, desk\)/,
	'a render asked for from inside a window adopts that window');
like($windows, qr/var gesture_win = jawnosLastGestureWindow\(shell_app, shell_terminal, shell_instance, shell_desk\);/,
	'so an in-window setting change refreshes instead of opening another');
my $help_js = read_file("$root/public/js/manager/help.js");
like($help_js, qr/var existing = \$\('\.wind\[app="help"\]'\)\.first\(\);/,
	'Help names the open Help window');
like($help_js, qr/windowMaker\(response, null, existing\.length \? existing : null\);/,
	'so a label or topic link shows the new topic there instead of stacking a second Help');
like($pen, qr/var open_pen = \$\('\.wind\[app="pen"\]'\)\.first\(\);/,
	'Pen\'s start-menu icon finds the open Pen');
like($pen, qr/windowMaker\(response, null, target\);/,
	'and refreshes it instead of stacking a second Pen');
my $search_js = read_file("$root/public/js/manager/search.js");
like($search_js, qr/mailMaker\(null, 'pen', \$\('\.wind\[app="pen"\]'\)\.first\(\)\[0\] \|\| null\)/,
	'the search hand-off to Pen reuses an open Pen too');

like($windows, qr/document\.getElementsByClassName\('wind'\)\.length > 0/, 'the taskbar cheap stamp skips the jQuery walks when no windows exist');
like($windows, qr/if \(has_dialogs\) \$\(\'\.dialog_box\'\)\.each/, 'the dialog walk is skipped too');

done_testing();
