# tests-for: templates/apps/chat.html.ep public/js/manager/chat.js public/js/manager/chat/01_lorawan.js perl/help/topics_mail.pl docs/roadmap-handoff.md
# covers:    Chat's Messages home lists an sms conversation that is not a person
#            thread; selecting the row opens the phone/group thread without
#            sending a contact uuid or minting a fake contact.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $tpl = read_file("$root/templates/apps/chat.html.ep");
my $js = read_file("$root/public/js/manager/chat.js");
my $part = read_file("$root/public/js/manager/chat/01_lorawan.js");
my $help = read_file("$root/perl/help/topics_mail.pl");

# --- the Messages home stays to non-person SMS rows --------------------------
like($tpl, qr/my \@sms_home = grep \{ ref \$_ eq 'HASH' && \(\$_->\{'kind'\} \/\/ ''\) eq 'sms' && \(\$_->\{'uuid'\} \/\/ ''\) eq '' \} \@\{ \$recent_chats \|\| \[\] \};/,
	'the Messages home keeps the sms rows with no person uuid');
like($tpl, qr/id="chat_messages_home_group"/,
	'the Messages rail group is in Chat');
like($tpl, qr/data-chat_group="messages"/,
	'and names its list');
like($tpl, qr/data-chat-pill="messages"/,
	'a Messages pill opens it while the menu is in hand');
like($tpl, qr/<%= &subs::ui\('Messages'\) %>/,
	'the view is named Messages on screen');
like($tpl, qr/class="chat_friend chat_message_home" uuid="" phone="<%= \$rc->\{'phone'\} %>" thread="<%= \$rc->\{'thread'\} \|\| '' %>" data-section="sms" data-kind="sms"/,
	'a non-person SMS row carries phone and thread, no contact uuid, and the sms section');
like($tpl, qr/chat_recent_preview/, 
	'the row carries its last words like a recent row');

# --- the menu knows the Messages view ----------------------------------------
like($part, qr/var messages = mailQuery\(win, '\.chat_shell \[data-chat_group_body="messages"\]'\);/,
	'the menu finds the Messages group');
like($part, qr/if \(view == 'messages' && !messages\.length\) \{ view = ''; \}/,
	'an empty Messages view falls back to the next one');
like($part, qr/\[data-chat-pill="recent"\], \.chat_shell \.chat_menu_pill\[data-chat-pill="messages"\], \.chat_shell \.chat_menu_pill\[data-chat-pill="people"\]/,
	'the Messages pill is wired beside Recent and People');

# --- selecting the row opens the thread, never mints a contact ---------------
like($js, qr/\$\(document\)\.on\('click', '\.chat_shell \.chat_friend', function \(\) \{\n\tchatOpenFriend\(this\);/,
	'a Messages row selects through the one Chat row handler');
like($js, qr/if \(uuid\) \{ data\.mail_contact = uuid; \}\n\telse if \(thread\) \{ data\.mail_thread = thread; \}\n\telse if \(phone\) \{ data\.phone = phone; \}/,
	'with no uuid the request sends the group thread or phone, never a contact');
like($js, qr/timestamp: Date\.now\(\),\n\t\twindow_maker: 'yes',\n\t\tincoming_data: JSON\.stringify\(\{ settings: \[\{ setting: 'subsection', value: section \}\] \}\)\n\t\};/,
	'and opens the sms section the row carries');

# --- docs and help -----------------------------------------------------------
like($help, qr/sits under Messages in the rail, apart from People/,
	'the Chat help topic names the Messages home');
like($help, qr/Opening one shows its thread without creating a contact/,
	'and says opening it mints no contact');

done_testing();
