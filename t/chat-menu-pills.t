# tests-for: templates/apps/chat.html.ep public/js/manager/chat.js public/js/manager/chat/01_lorawan.js public/js/mailbox.js public/css/chat.css perl/help/topics_mail.pl
# covers:    Chat's menu mode: while the rail drawer covers the thread the header
#            carries the menu subsections in pills instead of the room or contact
#            name, the selected subsection fills the menu, and the conversation's
#            own name returns when it is entered.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $template = read_file("$root/templates/apps/chat.html.ep");
my $chat = read_file("$root/public/js/manager/chat.js");
my $part = read_file("$root/public/js/manager/chat/01_lorawan.js");
my $mailbox = read_file("$root/public/js/mailbox.js");
my $css = read_file("$root/public/css/chat.css");
my $help = read_file("$root/perl/help/topics_mail.pl");

# ---- the header pills -------------------------------------------------------
like($template, qr/<div class="chat_menu_pills" id="chat_menu_pills"/, 'the Chat header carries a menu pill row');
like($template, qr/data-chat-pill="recent"/, 'Recent is a pill');
like($template, qr/data-chat-pill="people"/, 'People is a pill');
like($template, qr/data-chat-pill="section" data-section="<%= \$ss %>"/, 'each chat section is a pill');
like($template, qr/qw\/sms dial list tickets rooms lora\//, 'the pills cover SMS, Dial, List, Tickets, Rooms and LoRa');
like($template, qr/data-section="<%= \$ss %>"><%= &subs::lang\('chat\.' \. \$ss\) %>/, 'the pill labels are translatable');
like($template, qr/role="group" aria-label="<%= &subs::ui\('Chat menu'\) %>"/, 'the pill row is labelled for assistive tech');
like($template, qr/<button type="button" class="chat_menu_pill<% if \( \$ss eq \$active \) \{ %> active<% } %>"/, 'the open section pill is marked active');

# ---- menu mode and conversation mode ---------------------------------------
like($part, qr/function chatMenuModeApply\(el\)/, 'there is one menu-mode switcher');
like($part, qr/shell\.toggleClass\('chat_menu_mode', !!menu\)/, 'it marks the shell while the rail drawer covers the thread');
like($part, qr/var menu = rail\.length && rail\.is\(':visible'\) && \(narrow \|\| \(st && st\.chatMenuMode\)\);/, 'menu mode is the visible rail on a narrow window or when the menu button turned it on');
like($part, qr/if \(menu && narrow && st\) \{ st\.chatMenuMode = true; \}/, 'a narrow drawer keeps menu mode when the window widens');
like($part, qr/chatGroupsApply\(win\);\n\tchatMenuModeApply\(win\);/, 'opening the rail updates the header mode');
like($part, qr/mailQuery\(win, '#mail_sidebar'\)\.hide\(\);\n\t\tchatMenuModeApply\(win\);/, 'entering a conversation closes the drawer and restores the header');
like($part, qr/else \{\n\t\tif \(st\) \{ st\.chatMenuMode = false; \}\n\t\tchatMenuModeApply\(win\);\n\t\}/, 'on a wide window entering a conversation leaves the rail but returns the name');
like($part, qr/var view = \(st && st\.chatMenuView\) \|\| '';/, 'the selected menu subsection is remembered on the window');
like($part, qr/view = recent\.length \? 'recent' : \(messages\.length \? 'messages' : \(people\.length \? 'people' : 'section'\)\);/, 'it opens on Recent, then Messages, then People, then the section panel');
like($part, qr/var show_key = view == 'section' \? 'panel' : view;/, 'the selected subsection maps to its rail group');
like($part, qr/group\.prop\('hidden', !show\);/, 'the other menu subsections are hidden so the selection fills the menu');
like($part, qr/body\.prop\('hidden', false\);/, 'the selected list is unfolded in menu mode');
like($part, qr/pill\.toggleClass\('active', active\);/, 'the selected pill is marked active');
like($part, qr/\.chat_rail > \.chat_rail_group'\)\.prop\('hidden', false\);/, 'leaving menu mode restores the stacked rail');
like($part, qr/mailMaker\(\{ sidebar: 1, settings: \[\{ setting: 'subsection', value: section \}\] \}/, 'a section pill switches the section and keeps the menu open');

# ---- the pill handlers ------------------------------------------------------
like($part, qr/\.chat_menu_pill\[data-chat-pill="recent"\], \.chat_shell \.chat_menu_pill\[data-chat-pill="messages"\], \.chat_shell \.chat_menu_pill\[data-chat-pill="people"\]/, 'Recent, Messages and People pills select their list');
like($part, qr/st\.chatMenuView = \$\(this\)\.attr\('data-chat-pill'\) \|\| '';/, 'the Recent/People pill remembers the selection');
like($part, qr/st\.chatMenuView = 'section';/, 'a section pill remembers the panel view');
like($part, qr/\.chat_menu_pill\[data-chat-pill="section"\]/, 'a section pill switches the active section');
like($chat, qr/if \(typeof chatRailApply === 'function'\) \{ chatRailApply\(fresh\); \}/, 'opening a conversation reapplies the rail state');
like($mailbox, qr/if \(typeof chatMenuModeApply === 'function'\) \{ chatMenuModeApply\(win\); \}/, 'the hamburger updates the menu mode');
like($mailbox, qr/var narrow = \(typeof chatRailNarrow === 'function'\) \? chatRailNarrow\(win\) : true;/, 'the menu button knows whether the rail is a phone drawer or a side rail');
like($mailbox, qr/else if \(visible && menu_on\) \{\n\t\t\topen = false;\n\t\t\tif \(st\) \{ st\.chatMenuMode = false; \}/, 'the side rail closes menu mode on the next press');
like($mailbox, qr/else \{\n\t\t\topen = true;\n\t\t\tif \(st\) \{ st\.chatMenuMode = true; \}/, 'the side rail enters menu mode on a press, showing the pills');
like($mailbox, qr/if \(\$\(this\)\.closest\('\.chat_shell'\)\.length\) \{ sidebar = 1; \}/, 'a rail section button keeps Chat\'s menu open');

# ---- the styles -------------------------------------------------------------
like($css, qr/\.chat_shell \.chat_menu_pills \{[^}]*display: none;[^}]*overflow-x: auto;/s, 'the pills stay hidden until menu mode');
like($css, qr/\.chat_shell\.chat_menu_mode \.chat_identity \{ display: none; \}/, 'menu mode hides the conversation identity');
like($css, qr/\.chat_shell\.chat_menu_mode \.chat_menu_pills \{ display: flex; \}/, 'menu mode shows the pill row');
like($css, qr/\.chat_shell\.chat_search_open \.chat_menu_pills \{ display: none; \}/, 'the search field still takes the header room');
like($css, qr/\.chat_shell \.chat_menu_pill \{[^}]*border-radius: 999px;/s, 'the menu subsections are pills');
like($css, qr/\.chat_shell\.chat_menu_mode \.chat_rail \{[^}]*display: flex;[^}]*flex-direction: column;/s, 'menu mode lays the rail out as one full-height pane');
like($css, qr/\.chat_shell\.chat_menu_mode \.chat_rail > \.chat_rail_group:not\(\[hidden\]\) \{[^}]*flex: 1 1 auto;[^}]*min-height: 0;/s, 'the selected subsection takes the whole menu space');
like($css, qr/\.chat_shell\.chat_menu_mode \.chat_rail > \.chat_rail_group > \.chat_rail_list \{[^}]*max-height: none;/s, 'the selected list is no longer capped to a short pane');
like($css, qr/\.chat_shell\.chat_menu_mode \.chat_rail > \.chat_rail_group > \.chat_rail_subhead \{ display: none; \}/, 'the rail subheadings step aside for the header pills');
like($css, qr/\.chat_shell\.chat_menu_mode\.chat_searching \.chat_rail > \.chat_rail_group \{ display: none; \}/, 'search results still replace the rail groups');

# ---- the help topic ---------------------------------------------------------
like($help, qr/While the menu is open its subsections sit along the top in pills/, 'the help topic describes the menu pills');
like($help, qr/On a wide window the menu button puts the side rail into the same menu mode/, 'and the wide-window menu button');
like($help, qr/Recent, Messages and People each fill the menu with that list/, 'and the full-menu selection');
like($help, qr/returns the contact or room name to the top/, 'and says the conversation name comes back');

done_testing();
