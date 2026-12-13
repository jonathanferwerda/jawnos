# tests-for: public/js/manager/pen.js templates/pen/conversation.html.ep templates/apps/pen.html.ep perl/help/topics_apps.pl
# covers:    Pen's composer over the shared text store: one draft per
#            conversation, a version on typing, leave and send, a restore only
#            into the room's own empty composer, the draft cleared by a send,
#            and History beside the send button opening the shared panel.
#            Source assertions, like t/1232: the wiring is the change.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $js   = read_file("$root/public/js/manager/pen.js");
my $composer = read_file("$root/templates/pen/conversation.html.ep");
my $tpl  = read_file("$root/templates/apps/pen.html.ep");
my $help = read_file("$root/perl/help/topics_apps.pl");

# ---------------------------------------------------------------- the key
like($js, qr/function penDraftKey\(uuid\)/, 'Pen names a composer history');
like($js, qr/return uuid \? \('pen:' \+ uuid\) : '';/, 'one key per conversation, stable across reloads');

# ---------------------------------------------------------------- drafts
like($js, qr/function penDraftSave\(el, force\)/, 'a composer save is one helper');
like($js, qr/jawnosTextNote\(key, text, ''\)/, 'typing schedules a draft');
like($js, qr/jawnosTextSnapshot\(key, text, true\)/, 'a leave or a send takes a version');
like($js, qr/\$\(document\)\.on\('input', '#message'/, 'the typing path is the composer');
like($js, qr/\$\(document\)\.on\('blur', '#message'/, 'leaving the composer snapshots');
like($js, qr/live\.val\(rec\.text\);/, 'a draft is put back in the field');
like($js, qr/live\.trigger\('input'\)/, 'and runs the composer\'s own input handler');
like($js, qr/if \(!live\.length \|\| live\.val\(\)\) \{ return; \}/, 'only an empty composer is filled');
like($js, qr/penDraftKeyFor\(root\[0\]\) !== key/, 'and never after a room switch');
like($js, qr/jawnosTextDraftClear\(key\)/, 'a send clears the draft');

# a send's version is taken while the words are still in the field: the
# mailbox's sendIt (bound earlier) clears it on the same press
like($js, qr/document\.addEventListener\('click', function \(e\) \{[^}]*closest\('#send_it'\)/s,
	'the send button snapshots on the capture pass');
like($js, qr/document\.addEventListener\('keyup', function \(e\) \{[\s\S]*?e\.keyCode != 13/s,
	'and Enter does too');
like($js, qr/penDraftSent\(this\);\s*\}\);/, 'the send handler clears the draft after the mailbox sent');

# ---------------------------------------------------------------- the control
like($composer, qr/id="pen_history"/, 'History sits by the composer');
like($composer, qr/id="pen_history"[^>]*hint="<%= &subs::ui\('History'\) %>"/, 'with a translatable label');
my $history_at = index($composer, 'id="pen_history"');
my $send_at    = index($composer, 'id="send_it"');
ok($history_at >= 0 && $send_at > $history_at, 'History is beside the send button');
like($js, qr/\$\(document\)\.on\('click', '#pen_history'/, 'the button opens the panel');
like($js, qr/jawnosTextHistoryShow\(key, this, \{/, 'through the shared history panel');
like($js, qr/label: penConversationLabel\(this\)/, 'labelled with the conversation');
like($js, qr/current: function \(\) \{ return composer\.val\(\); \}/, 'reading the composer');
like($js, qr/apply: function \(text\) \{\s*composer\.val\(text\);\s*composer\.trigger\('input'\);/,
	'and applying through the composer\'s own state path');

# ---------------------------------------------------------------- restore points
like($tpl, qr/penDraftRestore\(\)/, 'a fresh window asks for its room\'s draft');
my $reload = substr($js, index($js, 'function penThreadReload'));
like($reload, qr/penDraftRestore\(win\)/, 'a conversation switch restores the new room\'s draft');
like($reload, qr/penDraftRestore\(win\)[\s\S]*?mailScrollBottom/, 'before the thread is scrolled');
like($js, qr/penDraftSave\(win\[0\], true\)/, 'and the room being left takes a version first');

# ---------------------------------------------------------------- the help
like($help, qr/controls => \[ 'Menu', 'History' \]/, 'the Pen topic names History');
like($help, qr/Each conversation has its own draft/, 'and explains the per-room draft');
like($help, qr/History beside the send button lists earlier versions/, 'and the History control');

done_testing();
