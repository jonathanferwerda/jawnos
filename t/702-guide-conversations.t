# tests-for: public/js/manager/help/02_converse_coding_wiring.js public/js/manager/manager/01_assistant_conversation.js public/js/manager/manager.js templates/manager.html.ep
# covers:    A Help window's Guide conversation is named per window. The first
#            Help window keeps 'help', so the memory and thread an install
#            already has carries on; every further Help window gets
#            'help_<instance>' from its own window identity. The name is stored
#            on the window root (data-guide-conversation), which survives a
#            re-render of .window_contents, so a conversation is never
#            renumbered mid-sitting. Both the /manager/help/act step and the
#            /manager/coding/heal run send that id instead of a literal 'help',
#            so two Guide surfaces cannot read each other's turns. The
#            associate panels already give each panel its own conversation
#            (assistant, assistant_N, app_<app>); those names are unchanged.
#            "New topic" (or "start over", or a bare "forget that") rotates a
#            screen conversation the way the spoken brain does: the visible
#            thread clears, the conversation name moves on so the old memory is
#            not read into the new subject, and a live conversation keeps
#            listening. "forget that rule" is a rule request, not a reset.
#            Static only: no browser.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root   = repo_root();
my $wiring = read_file("$root/public/js/manager/help/02_converse_coding_wiring.js");
my $assoc  = read_file("$root/public/js/manager/manager/01_assistant_conversation.js");
my $mgr    = read_file("$root/public/js/manager/manager.js");
my $shell  = read_file("$root/templates/manager.html.ep");
my $help_index = read_file("$root/public/js/manager/help.js");

# ------------------------------------------------------- the helper exists
like( $wiring, qr/function helpConversationId\(el\)/,
	'helpConversationId(el) is defined in the Help wiring' );
my ($body) = $wiring =~ /(function helpConversationId\(el\).*?\n\})/s;
ok( $body, 'the helpConversationId body is found' );

# It resolves the Help window and reads/writes the stored name on its root.
like( $body, qr/\Qclosest('.wind[app="help"]')\E/,
	'it resolves an element to its Help window' );
like( $body, qr/\Qwin.attr('data-guide-conversation')\E/,
	'it reads the window\'s stored conversation id' );
like( $body, qr/\Qif (existing) { return existing; }\E/,
	'a window that already carries an id returns it unchanged' );
like( $body, qr/\Qwin.attr('data-guide-conversation', id)\E/,
	'it writes the id onto the window root so a re-render keeps it' );

# The first window keeps 'help'; a later one is told apart by an already-named
# peer and gets help_<instance>.
like( $body, qr/\Qvar id = 'help';\E/,
	'the first Help window keeps the original help thread' );
like( $body, qr/\Qvar taken = $('.wind[app="help"]').filter(function () {\E/,
	'it looks for another Help window that already has a conversation' );
like( $body, qr/\Qreturn !!$(this).attr('data-guide-conversation');\E/,
	'a peer is detected by its data-guide-conversation attribute' );
like( $body, qr/\Qif (taken) {\E/,
	'a taken name is what makes this an additional window' );
like( $body, qr/\Qid = 'help_' + instance;\E/,
	'an additional Help window gets help_<instance>' );
like( $body, qr/\Qvar instance = win.attr('data-window-id') || win.attr('timestamp') || win.attr('id') || '';\E/,
	'the instance is the window id, falling back to its timestamp/id' );
like( $body, qr/\Qinstance = 'w' + Date.now().toString(36) + Math.random().toString(36).slice(2, 6);\E/,
	'an identity-less window gets one short id, generated once' );

# ------------------------------------------------------- both posts use it
my ($coding) = $wiring =~ /(function helpCodingRun\(task\).*?\n\})/s;
ok( $coding, 'the helpCodingRun body is found' );
like( $coding, qr{url: '/manager/coding/heal'},
	'the coding run still posts to /manager/coding/heal' );
like( $coding, qr/\Qconversation: helpConversationId()\E/,
	'the coding run sends the window\'s conversation id' );
unlike( $coding, qr/\Qconversation: 'help'\E/,
	'the coding run no longer hardcodes help' );

my ($step) = $wiring =~ /(function helpAgentStep\(n, run\).*?\n\})/s;
ok( $step, 'the helpAgentStep body is found' );
like( $step, qr{url: '/manager/help/act'},
	'the act step still posts to /manager/help/act' );
like( $step, qr/\Qconversation: helpConversationId()\E/,
	'the act step sends the window\'s conversation id' );
unlike( $step, qr/\Qconversation: 'help'\E/,
	'the act step no longer hardcodes help' );

unlike( $wiring, qr/\Qconversation: 'help'\E/,
	'no literal help conversation remains in the Help wiring' );

# ------------------------------------------- the associates keep their names
# The taskbar shell is the base conversation; each spawned associate gets
# assistant_N, and an app-scoped associate gets app_<app>. Those already give
# each panel its own thread, so they are asserted as present rather than changed.
like( $shell, qr/\Qconversation="assistant"\E/,
	'the taskbar associate shell still uses the assistant conversation' );
like( $assoc, qr/\Qconversation = 'assistant_' + jawnos_assistant_extra;\E/,
	'each spawned associate still gets assistant_N' );
like( $assoc, qr/\Q.attr('conversation', conversation)\E/,
	'and the spawned panel carries that name' );
like( $mgr, qr/\Qvar name = 'app_' + (app || 'window');\E/,
	'an app-scoped associate still gets app_<app>' );
unlike( $wiring, qr/assistant_\d/,
	'the Help window does not renumber an associate' );

# ------------------------------------------- "new topic" starts a fresh thread
# The spoken brain rotates its conversation key on "new topic", "start over" or
# "forget that". The screens do the same now: the whole line is matched (so a
# request to "forget that rule" is still a rule request), the visible thread is
# cleared and the conversation name is moved on, so the server's memory for the
# old subject is never read into the new one.
my ($reset) = $wiring =~ /(function helpConversationNewTopic\(q\).*?\n\})/s;
ok( $reset, 'the Help wiring defines the new-topic matcher' );
like( $reset, qr/new \(\?:topic\|conversation\|thread\)/,
	'it recognises "new topic" and its cousins' );
like( $reset, qr/forget \(\?:that\|this\|it\)/,
	'it recognises "forget that"' );
like( $reset, qr/\^\(\?:\(\?:ok\|okay\|alright\|hey jawn\|jawn\) \)\?/,
	'leading politeness is allowed' );
like( $reset, qr/\(\?: \(\?:please\|now\)\)\?\$/,
	'and it matches the whole line, so "forget that rule" is untouched' );

my ($fresh) = $wiring =~ /(function helpConversationStartFresh\(el\).*?\n\})/s;
ok( $fresh, 'the Help window can start a fresh conversation' );
like( $fresh, qr/\Qjawnos_help_chat = [];\E/,
	'it clears the visible thread' );
like( $fresh, qr/\Qwin.find('.help_chat_log').empty();\E/,
	'it empties this window\'s chat log' );
like( $fresh, qr/\Q'help_' + seed + '_r' + jawnos_help_conversation_epoch\E/,
	'it moves to a conversation name the server has not seen' );
like( $fresh, qr/\Qif (jawnos_help_talking) { helpConversationListen(); }\E/,
	'a live conversation keeps listening after the reset' );

my $speech = read_file("$root/public/js/manager/help/01_music_speech.js");
my ($help_ask) = $speech =~ /(function helpAsk\(el\).*?\n\})/s;
ok( $help_ask, 'the Help composer body is found' );
like( $help_ask, qr/\Qif (helpConversationNewTopic(q)) {\E/,
	'a typed reset is caught before it becomes a turn' );
my ($help_listen) = $wiring =~ /(function helpConversationListen\(\).*?\n\})/s;
ok( $help_listen, 'the spoken Help turn body is found' );
like( $help_listen, qr/\Qif (helpConversationNewTopic(q)) { helpConversationStartFresh(); return; }\E/,
	'a spoken reset starts the fresh thread and does not become a turn' );

# ------------------------------------------------- associates rotate too
my ($afresh) = $assoc =~ /(function assistantConversationStartFresh\(panel\).*?\n\})/s;
ok( $afresh, 'an associate can start a fresh conversation' );
like( $afresh, qr/\Qpanel.data('thread', []);\E/,
	'it clears the panel\'s thread' );
like( $afresh, qr/\Qpanel.attr('conversation', 'assistant_' + seed + '_r' + jawnos_assistant_conversation_epoch);\E/,
	'it moves to a conversation name the server has not seen' );
like( $afresh, qr/\Qif (log.length) { log.empty(); }\E/,
	'it blanks the visible chat' );

my ($aask) = $mgr =~ /(function assistantAsk\(panel\).*?\n\})/s;
ok( $aask, 'the associate composer body is found' );
like( $aask, qr/helpConversationNewTopic\(q\)/,
	'a typed reset in an associate rotates the conversation' );
my ($aheard) = $assoc =~ /(function assistantConversationHeard\(panel, text\).*?\n\})/s;
ok( $aheard, 'the spoken associate turn body is found' );
like( $aheard, qr/assistantConversationStartFresh\(panel\)/,
	'a spoken reset in an associate rotates the conversation' );

# The confirmation (and every chat line) belongs to the window last worked in,
# so a reset in a second Help window does not write into the first one.
my ($chatlog) = $help_index =~ /(function helpChatLog\(\).*?\n\})/s;
ok( $chatlog, 'the chat-log resolver is found' );
like( $chatlog, qr/\Qvar mine = active.find('.help_chat_log');\E/,
	'it prefers the active Help window\'s own log' );

done_testing();
