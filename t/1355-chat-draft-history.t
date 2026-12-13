# tests-for: public/js/manager/chat.js templates/mail/conversation.html.ep perl/help/topics_mail.pl
# covers:    the Chat composer's unsent draft and its History control: a stable
#            history key per conversation, a draft saved as the person types and
#            restored only into an empty box, a forced version on blur and on
#            send (with the draft cleared), and the panel's Restore going back
#            through the composer's own input.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

my $chat = source('public/js/manager/chat.js');
my $tpl = source('templates/mail/conversation.html.ep');
my $help = source('perl/help/topics_mail.pl');

# --- the control --------------------------------------------------------------
like($tpl, qr/id="chat_history" class="chat_tool_button chat_history"/,
	'the composer bar carries a History control');
like($tpl, qr/hint="History"/, 'its hint is a control the help names');
like($tpl, qr/&subs::ui\('History'\)/, 'and its accessible label is translatable');

# --- one stable key per conversation -----------------------------------------
like($chat, qr/function chatHistoryKey\(el\)/, 'the composer names its conversation');
like($chat, qr/jawnosDraftConversationKey\('chat', \{/,
	'through the shared walk in Chat\'s own namespace');
like($chat, qr/thread: mailPick\('thread', win\) \|\| ''/, 'the pass thread first');
like($chat, qr/phone: mailPick\('phone', win\) \|\| ''/, 'then the phone number');
like($chat, qr/contact: mailPick\('contact', win\) \|\| ''/, 'then the person');
like($chat, qr/section: mailQuery\(win, '\.mail_subsection\.active'\)\.attr\('section'\)/,
	'and the section for a room without a person');
unlike($chat, qr/return \{ kind:/, 'Chat adds no surface step of its own');

# --- the draft is saved, restored and cleared ---------------------------------
like($chat, qr/function chatDraftRestore\(el\)/, 'a draft is offered back to the composer');
like($chat, qr/jawnosTextDraftGet\(key, function \(rec\)/, 'through the shared store');
like($chat, qr/chatDraftRestore\(win\)/, 'a rendered conversation asks for its draft');
like($chat, qr/jawnosTextNote\(key, \$\(this\)\.val\(\) \|\| '', ''\)/,
	'typing saves the draft with no base');
like($chat, qr/function chatDraftSend\(el\)/, 'the send press reads the words first');
like($chat, qr/jawnosTextSnapshot\(key, text, true\)/, 'and takes a forced version');
like($chat, qr/jawnosTextDraftClear\(key\)/, 'then clears the draft');
like($chat, qr/\.on\('mousedown', '\.chat_composer \.chat_send'/, 'sent by button');
like($chat, qr/\.on\('keydown', '\.chat_composer #message'/, 'and sent by Enter');
like($chat, qr/\.on\('blur', '\.chat_composer #message'/, 'leaving the box takes a version');

# --- the panel restores through the composer ----------------------------------
like($chat, qr/jawnosTextHistoryShow\(key, this/, 'History opens the shared panel');
like($chat, qr/apply: function \(text\)/, 'a version is applied');
like($chat, qr/box\.trigger\('input'\)/, 'through the composer\'s own input event');
like($chat, qr/updateChatSmsCount\(win\)/, 'so the counter follows the restored words');

# --- the help names the control and the restore -------------------------------
like($help, qr/'Show or hide the chat lists', 'History'/, 'the Chat topic lists History');
like($help, qr/The composer keeps what you have not sent/, 'and explains the draft');
like($help, qr/The History button beside the composer/, 'and the History control');

done_testing();
