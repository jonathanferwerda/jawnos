# tests-for: public/js/manager/text_history.js public/js/manager/ide.js public/js/manager/keyboard/03_editor_switcher.js templates/text_editor.html.ep templates/ide.html.ep templates/mail/email_compose.html.ep templates/mail/email_configure.html.ep templates/appointment_wrapper.html.ep public/js/manager/notes/01_edit.js lib/JawnOS/Manager/Core1_tables_hooks.pm perl/help/topics_apps.pl perl/help/topics_mail.pl perl/help/topics_people.pl public/css/manager.css
# covers:    one IndexedDB text store: an unsent draft per document and capped
#            version snapshots; the IDE editor and every field the text-editor
#            upgrader wraps save as they type and open a History panel that only
#            lists until Restore, which snapshots the text the person had first.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

my $store = source('public/js/manager/text_history.js');
my $ide = source('public/js/manager/ide.js');
my $ide_tpl = source('templates/ide.html.ep');
my $upgrader = source('public/js/manager/keyboard/03_editor_switcher.js');
my $toolbox = source('templates/text_editor.html.ep');
my $compose = source('templates/mail/email_compose.html.ep');
my $tpl_mail = source('templates/mail/email_configure.html.ep');
my $appt = source('templates/appointment_wrapper.html.ep');
my $notes_js = source('public/js/manager/notes/01_edit.js');
my $boot = source('lib/JawnOS/Manager/Core1_tables_hooks.pm');
my $css = source('public/css/manager.css');
my $help_apps = source('perl/help/topics_apps.pl');
my $help_mail = source('perl/help/topics_mail.pl');
my $help_people = source('perl/help/topics_people.pl');

# --- the store ---------------------------------------------------------------
like($boot, qr{/js/manager/text_history\.js}, 'the store is in the core bundle');
like($store, qr/jawnosIdbOpen\('jawnos_text', jawnos_text_schema/, 'its database');
like($store, qr/createObjectStore\('drafts'\)/, 'a drafts store');
like($store, qr/createObjectStore\('versions'\)/, 'and a versions store');
like($store, qr/function jawnosTextDraftPut\(key, text, base\)/, 'the draft keeps its base');
like($store, qr/function jawnosTextNote\(key, text, base\)/, 'typing schedules a draft');
like($store, qr/function jawnosTextSnapshot\(key, text, force\)/, 'and a version');
like($store, qr/jawnos_text_keep = 100/, 'versions are capped');
like($store, qr/jawnos_text_days = 30/, 'and pruned by age');
like($store, qr/function jawnosTextHistoryShow\(key, anchor, opts\)/, 'the panel is one call');
like($store, qr/jawnosTextSnapshot\(key, had, true\)/, 'a restore snapshots the text the person had first');
like($store, qr/Restoring keeps the text you have now as a version/, 'and says so');
like($store, qr/function jawnosTextWhen/, 'each version carries its time');

# --- the IDE editor -----------------------------------------------------------
like($ide_tpl, qr/class="ide_history"/, 'the IDE navbar carries History');
like($ide_tpl, qr/&subs::ui\('History'\)/, 'its label is translatable');
like($ide, qr/function ideDraftRestore\(win, file, serverText\)/, 'the editor restores a draft');
like($ide, qr/jawnosTextNote\('ide:' \+ file, t, ideDraftBases\[file\]/, 'and saves as it is typed');
like($ide, qr/jawnosTextDraftClear\('ide:' \+ file\)/, 'a save clears it');
like($ide, qr/jawnosTextHistoryShow\(key/, 'History opens the panel');
like($ide, qr/ideDraftBases\[file\] \|\| ''/, 'the base rides the draft');

# --- the upgrader -------------------------------------------------------------
like($toolbox, qr/class="teb_history hover"/, 'the rich editor toolbox has History');
like($toolbox, qr/&subs::ui\('History'\)/, 'with a translatable hint');
like($upgrader, qr/function textEditorHistoryKey\(ta\)/, 'the upgrader names a field history');
like($upgrader, qr/jawnosTextNote\(hk, box\.text\(\)\)/, 'and saves while the editor is typed in');
like($upgrader, qr/\$\(document\)\.on\('click', '\.teb_history'/, 'the toolbox button opens the panel');
like($upgrader, qr/textEditorProcessor\(ta\)/, 'a restore goes back through the editor\'s own processor');
like($upgrader, qr/jawnosTextSnapshot\(key, ta\.val\(\), true\)/, 'leaving the editor takes a version');

# --- the documents name their history ---------------------------------------
like($compose, qr/history_key="email:<%= \$draft->\{'uuid'\} %>"/, 'an email draft is its own history');
like($tpl_mail, qr/history_key="email_template:/, 'so is a mail template');
like($appt, qr/history_key="appt_note:/, 'and an appointment\'s notes');
like($notes_js, qr/\.attr\('history_key', 'note:' \+ uuid\)/, 'the note editor follows the open note');

# --- the panel keeps the field ------------------------------------------------
like($css, qr/\.jawnos_text_history \{/, 'the panel has its own floating style');
like($css, qr/max-height: min\(460px, 72vh\)/, 'it is bounded, not a page');
like($css, qr/\.jawnos_text_history_restore/, 'with a Restore per version');

# --- the help names the control ----------------------------------------------
like($help_apps, qr/'Detach', 'History'/, 'the IDE controls list History');
like($help_apps, qr/History in the toolbar lists earlier versions of the open file/,
	'and the IDE topic explains it');
like($help_mail, qr/The editor\\'s History button lists earlier versions of the message/,
	'the Email topic explains it');
like($help_people, qr/The editor\\'s History button lists earlier versions of the note/,
	'and the Notes topic does too');

done_testing();
