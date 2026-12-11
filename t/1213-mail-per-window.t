# tests-for: public/js/mailbox.js public/js/manager/email.js public/js/manager/email/01_move_delete_toast.js public/js/manager/chat.js public/js/manager/chat/01_lorawan.js public/js/manager/pen.js
# covers:    Mailbox, Email, Chat and Pen keep their view in a slot keyed by the
#            `.wind` id and query the DOM through that window. The account, the
#            one mail socket, a message's server record and a send stay shared.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $mailbox = read_file("$root/public/js/mailbox.js");
my $email = read_file("$root/public/js/manager/email.js");
my $email_part = read_file("$root/public/js/manager/email/01_move_delete_toast.js");
my $chat = read_file("$root/public/js/manager/chat.js");
my $chat_part = read_file("$root/public/js/manager/chat/01_lorawan.js");
my $pen = read_file("$root/public/js/manager/pen.js");

# --- the shared window layer -------------------------------------------------
like($mailbox, qr/var mailWindows = \{\};/, 'the mail family keeps one state slot per window');
like($mailbox, qr/function mailState\(win\)/, 'resolved by its own state slot');
like($mailbox, qr/st\.id = id;/, 'the slot is keyed by the .wind id');
like($mailbox, qr/function mailSelect\(win, selector\)/, 'every lookup goes through the window');
like($mailbox, qr/w\[0\]\.querySelectorAll\(selector\)/, 'inner ids are queried inside that window');
like($mailbox, qr/function mailWindowFor\(el\)/, 'a call resolves its window from an element, an id or the front window');
like($mailbox, qr/function mailWindowIdFromHtml\(html\)/, 'a rendered shell names the window it made');
like($mailbox, qr/function mailChoiceKey\(base, win\)/, 'a remembered view has a key helper');

# the per-window key appears only when a second window of the same app is open
like($mailbox, qr/\$\(\x27\.wind\[app="\x27 \+ app \+ \x27"\]\x27\)\.length > 1/, 'a second window gets its own storage key');
like($mailbox, qr/function mailPickSet\(field, value, el\)/, 'the selected conversation is written back to the window');
like($mailbox, qr/one socket and\n\/\/ one send serve the page/, 'the one socket and send are named as shared');

# --- Mailbox -----------------------------------------------------------------
like($mailbox, qr/var st = mailState\(win\);/, 'a mailbox render reads its own slot');
like($mailbox, qr/mailQuery\(el, \x27#mailbox\x27\)\.prepend\(nm\)/, 'a scroll-back prepends into the window it belongs to');
like($mailbox, qr/\/\/ the account is the house\x27s own address, shared by every mail window/, 'the shared account is named');
like($mailbox, qr/function mailWebSocketStart\(\) \{/, 'the page still opens one socket');

# --- Email -------------------------------------------------------------------
like($email, qr/var st = mailState\(mailWindowFor\(el\)\)/, 'Email reads its own window slot');
like($email, qr/mailQuery\(win, \x27#email_list_body\x27\)\.html\(r\.html\)/, 'a list page paints the window\x27s own body');
like($email, qr/st\.loadingMore/, 'the paging flag is the window\x27s');
like($email, qr/st\.selection = \{\}/, 'the ticks are the window\x27s');
like($email, qr/if \(st && st\.listScroll\) \{ mailQuery\(win, \x27#mail_list\x27\)\.scrollTop\(st\.listScroll\); \}/, 'and so is the list scroll');
like($email_part, qr/mailRoot\(el\)\.append\(m\)/, 'the move menu belongs to the window');
like($email_part, qr/function emailToast\(text, actionLabel, onAction, el\)/, 'the toast takes its window');

# --- Chat --------------------------------------------------------------------
like($chat, qr/var win = mailWindowFor\(el\);\n\tvar st = mailState\(win\);/, 'Chat resolves its window');
like($chat, qr/mailQuery\(win, \x27#mail_transport\x27\)/, 'the transport is the window\x27s');
like($chat, qr/function jawnChatSmsRole\(\)/, 'the SMS role check stays one page-wide function');
like($chat, qr/\$\(window\)\.on\(\x27focus\x27, jawnChatSmsRole\)/, 'and still reruns on focus');
like($chat_part, qr/function chatDressMessages\(root\)/, 'live messages are dressed in the window they land in');
like($chat_part, qr/mailChoiceKey\(\x27mail_sidebar\x27, win\)/, 'the rail preference is per window once a second Chat is open');
like($chat_part, qr/st\.pinObserver/, 'the pin observer is the window\x27s');

# --- Pen ---------------------------------------------------------------------
like($pen, qr/var st = mailState\(fresh\);/, 'Pen resolves the window it just opened');
like($pen, qr/st\.section = \x27pen\x27;/, 'and keys the section to it');

# No app root is read by the document id: the inner ids repeat in every window.
unlike($mailbox, qr/document\.getElementById\(\x27mail\x27\)/, 'Mailbox never finds #mail by the document');
unlike($email, qr/\$\(\x27#mail_list\x27\)/, 'Email never queries the list by the document');

done_testing();
