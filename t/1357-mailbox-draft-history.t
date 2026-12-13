# tests-for: public/js/mailbox.js templates/mail/conversation.html.ep perl/help/topics_mail.pl
# covers:    the Mailbox umbrella composer's unsent draft and its History control:
#            a `mail:` key of its own (never Chat's, so neither composer offers
#            the other's draft), a draft saved as the person types and restored
#            only into an empty box, a forced version on blur and on send (with
#            the draft cleared before mailbox.js empties the box), and the
#            panel's Restore going back through the composer's own input.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

my $mailbox = source('public/js/mailbox.js');
my $tpl     = source('templates/mail/conversation.html.ep');
my $help    = source('perl/help/topics_mail.pl');

# --- the control --------------------------------------------------------------
like($tpl, qr/id="mail_history" class="mail_history" hint="<%= &subs::ui\('History'\) %>"/,
	'the umbrella composer bar carries a History control');
like($tpl, qr/id="mail_history"[^>]*hint="<%= &subs::ui\('History'\) %>"/,
	'its hint is translatable');
like($tpl, qr/&subs::ui\('History'\)/, 'and its accessible label is translatable');
unlike($tpl, qr/id="mail_history"[^>]*href/, 'the control is a button, not a link');

# --- one stable key per conversation, in the umbrella's own namespace ---------
like($mailbox, qr/function mailDraftKey\(el\)/, 'the umbrella names its conversation');
like($mailbox, qr/jawnosDraftConversationKey\('mail', \{/,
	'through the shared walk in Mailbox\'s own namespace');
like($mailbox, qr/thread: mailPick\('thread', win\) \|\| ''/, 'the group text\'s thread first');
like($mailbox, qr/if \(section != 'email'\) \{ return null; \}/,
	'the email section is the account\'s own rung');
like($mailbox, qr/return email \? \{ kind: 'email', value: email \} : 'section';/,
	'and with no account it is still that room');
like($mailbox, qr/phone: mailPick\('phone', win\) \|\| ''/, 'then the phone number');
like($mailbox, qr/contact: mailPick\('contact', win\) \|\| ''/, 'then the person');
like($mailbox, qr/section: mailQuery\(win, '\.mail_subsection\.active'\)\.attr\('section'\)/,
	'and the section for a room without a person');
unlike($mailbox, qr/'chat:/, 'never Chat\'s namespace, so neither composer offers the other\'s draft');

# --- the draft is saved, restored and cleared ---------------------------------
like($mailbox, qr/function mailDraftRestore\(el\)/, 'a draft is offered back to the box');
like($mailbox, qr/jawnosTextDraftGet\(key, function \(rec\)/, 'through the shared store');
like($mailbox, qr/if \(String\(box\.val\(\) \|\| ''\) !== ''\) \{ return; \}/,
	'and only into an empty box');
like($mailbox, qr/if \(mailDraftKey\(el\) !== key\) \{ return; \}/,
	'the key is checked again once the store answers');
like($mailbox, qr/mailDraftRestore\(fresh\)/, 'a rendered umbrella conversation asks for its draft');
like($mailbox, qr/jawnosTextNote\(key, this\.value \|\| ''\)/,
	'typing saves the draft with no base');
like($mailbox, qr/function mailDraftSend\(el\)/, 'the send press reads the words first');
like($mailbox, qr/jawnosTextSnapshot\(key, text, true\)/, 'and takes a forced version');
like($mailbox, qr/jawnosTextDraftClear\(key\)/, 'then clears the draft');
like($mailbox, qr/\.on\('mousedown', '#just_hit_send #send_it'/, 'sent by button');
like($mailbox, qr/document\.addEventListener\('click', function \(e\)/, 'and by a press with no mousedown (the on-screen keyboard)');
like($mailbox, qr/\.on\('keydown', '#just_hit_send #message'/, 'and sent by Enter');
like($mailbox, qr/\.on\('blur', '#just_hit_send #message'/, 'leaving the box takes a version');
like($mailbox, qr/if \(mailDraftSent === \(key \+ '\\n' \+ text\)\) \{ return; \}/,
	'a press and the click that follows it do not take the same version twice');

# --- only the umbrella owns this composer -------------------------------------
like($mailbox, qr/function mailUmbrellaComposer\(el\)/, 'the composer says which window it is');
like($mailbox, qr/\(win\.attr\('app'\) \|\| ''\) == 'mailbox'/, 'and only Mailbox is the umbrella');
like($mailbox, qr/'#just_hit_send #message'/, 'Chat, Pen and Email share the partial but not these handlers');

# --- the panel restores through the composer ----------------------------------
like($mailbox, qr/jawnosTextHistoryShow\(key, this/, 'History opens the shared panel');
like($mailbox, qr/apply: function \(text\)/, 'a version is applied');
like($mailbox, qr/box\.trigger\('input'\)/, 'through the composer\'s own input event');

# --- the help names the control and the restore -------------------------------
like($help, qr/controls => \[[^\]]*'History'/, 'the Mailbox topic lists History');
like($help, qr/The composer keeps what you have not sent/, 'and explains the draft');
like($help, qr/The History button beside the box/, 'and the History control');
like($help, qr/Drafts and History: write a message and leave it unsent/, 'with a step for it');

done_testing();
