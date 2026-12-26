# tests-for: public/js/manager/page_agent.js public/js/manager/manager.js public/js/chunks/assistant.js public/js/manager/windows.js public/js/manager/windows/03_stack.js public/js/manager/agents.js lib/JawnOS/Controller/manager_help.pm perl/help.pl perl/help/topics_features.pl perl/help/topics_web.pl perl/help/topics_devices.pl templates/manager.html.ep
# covers:    "What's on my screen?" is answered from the window the Guide is
#           attached to, without the model. pageAgentScreenSummary builds a short
#           spoken sentence from the same snapshot a page turn sends: the title,
#           the visible fields and their values, and the buttons. A secret field
#           is named but never read. assistantGuideStep answers the page phrases
#           only in page mode and returns before the Guide call; a question about
#           something else, or a panel with no page mode, still falls through to
#           the Guide. Page mode renews to the window in front, survives a reload
#           with its conversation, and the Guide hears the tab's opened/closed
#           window history. The Voice topic names the phrase and its honest scope.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);

my $page = read_file('public/js/manager/page_agent.js');
my $mgr  = read_file('public/js/chunks/assistant.js');
my $help = read_file('perl/help/topics_features.pl');
my $win  = read_file('public/js/manager/windows.js');
my $stack = read_file('public/js/manager/windows/03_stack.js');
my $agents = read_file('public/js/manager/agents.js');
my $ctl = read_file('lib/JawnOS/Controller/manager_help.pm');
my $help_pl = help_source();
my $web = read_file('perl/help/topics_web.pl');
my $dev = read_file('perl/help/topics_devices.pl');
my $template = read_file('templates/manager.html.ep');

# ------------------------------------------------------------ the summary
like($page, qr/function pageAgentScreenSummary\s*\(\s*panel\s*\)/,
	'the page agent has a screen summary');
like($page, qr/pageAgentScreenSummary[\s\S]*?pageAgentSnapshot/,
	'the summary is built from the page snapshot');
like($page, qr/var title = [^;]*snap\.title/,
	'the summary reads the window title');
like($page, qr/var fields = snap\.fields/,
	'the summary reads the visible fields');
like($page, qr/var buttons = snap\.buttons/,
	'the summary reads the buttons');
like($page, qr/fields\.length[\s\S]*?field' \+ \(fields\.length === 1/,
	'the summary states how many fields there are');
like($page, qr/buttons\.length[\s\S]*?Buttons:/,
	'the summary states the buttons');

# a password is named, never read
like($page, qr/if \(f\.secret\) \{ named\.push\(label \+ ' \(hidden\)'\); return; \}/,
	'a secret field is named rather than read');
like($page, qr/if \(f\.secret\)[\s\S]*?var value = /,
	'the value is read only after the secret check returns');
unlike($page, qr/f\.secret[^\n]*f\.value/,
	'no secret is handed to the value line');

# ------------------------------------------------------------ the trigger
like($mgr, qr/function assistantAsksThePage\s*\(\s*text\s*\)/,
	'the manager has a page-question matcher');
my ($phrases) = $mgr =~ /var phrases = \[(.*?)\];/s;
ok(defined $phrases, 'the manager holds the page-question phrases');
for my $phrase ("what's on my screen", "what's on this page", 'what am i looking at',
	'what can i fill in', 'read the page') {
	like($phrases // '', qr/\Q$phrase\E/, "the phrase \"$phrase\" triggers the summary");
}
unlike($phrases // '', qr/calendar/i, 'a calendar question is not a page phrase');
like($mgr, qr/said\.indexOf\(phrases\[i\]\)/,
	'the matcher compares whole phrases, not loose keywords');

# ------------------------------------------------------------ page mode only
like($mgr, qr/typeof pageAgentMode === 'function' && pageAgentMode\(panel\)[\s\S]*?pageAgentScreenSummary/,
	'the summary is used only when page mode is on');
like($mgr, qr/assistantAsksThePage\(assistantLastUserLine\(panel\)\)/,
	'the latest user line is what is matched');
like($mgr, qr/pageAgentScreenSummary[\s\S]*?return;[\s\S]*?\$\.ajax\(\{\s*url: '\/manager\/help\/act'/,
	'the page answer returns before the model call');
like($mgr, qr/url: '\/manager\/help\/act'/,
	'every other question still reaches the Guide');
like($mgr, qr/assistantGuideAnswer\(panel, summary, '', assistantLastUserLine\(panel\)\)/,
	'the summary lands in a guide bubble with a verdict bar');
like($mgr, qr/assistantSpeak\(summary\)/,
	'and goes through the same voice');
like($mgr, qr/if \(assistantTalking\(panel\)\) \{ assistantConversationListen\(panel, said\); \}/,
	'a conversation keeps its mic after the answer');

# ------------------------------------------------------------ renewal
like($page, qr/function pageAgentTopWindow\s*\(\s*\)/,
	'the page agent finds the window in front');
like($page, qr/if \(\$\(this\)\.attr\('app'\) !== app\) \{ return; \}/,
	'it looks at the front app\'s windows');
like($page, qr/var z = parseFloat\(\$\(this\)\.css\('z-index'\)\) \|\| 0;/,
	'and picks the highest z-index when an app has several');
like($page, qr/function pageAgentRenew\s*\(\s*panel\s*\)/, 'the attachment renews');
like($page, qr/panel\.data\('page_app', \$\(front\)\.attr\('app'\) \|\| ''\)/,
	'renewal records the app');
like($page, qr/panel\.data\('page_window', front\.id \|\| ''\)/,
	'and the window id');
my ($root_body) = $page =~ /function pageAgentRoot\(panel\) \{(.*?)\n\}/s;
ok(defined $root_body, 'the root function is present');
unlike($root_body // '', qr/pageAgentRenew\(/, 'the root does not move the target inside a turn');
like($mgr, qr/typeof pageAgentMode === 'function' && pageAgentMode\(panel\) && typeof pageAgentRenew === 'function'/,
	'a turn renews once before it describes the window');
like($mgr, qr/ctx\.front = front;/, 'a scoped associate is told which window is in front');
like($ctl, qr/The window in front now is/, 'and the Guide prompt names it');
like($mgr, qr/ctx\.windows = recent;/, 'the turn carries the window history');
like($mgr, qr/jawnosWindowHistoryRecent\(12\)/, 'the last dozen window events ride along');
like($mgr, qr/document\.documentElement\.contains\(jawnos_assistant_last\[0\]\)/,
	'a removed associate is not the reopen target');
like($mgr, qr/jawnos_assistant_last = \$\(\'\.assistant_view\'\)\.first\(\)/,
	'closing a spawned associate resets the last panel');

# ------------------------------------------------------------ the attachment survives
like($page, qr/JAWNOS_PAGE_AGENTS_KEY = 'jawnos_page_agents'/,
	'the attachment is remembered in the browser');
like($page, qr/function pageAgentRemember\(panel\)/, 'attaching remembers the conversation');
like($page, qr/function pageAgentForget\(panel\)/, 'detaching forgets it');
like($page, qr/function pageAgentRemembered\(panel\)/, 'a restore can ask whether it was attached');
like($page, qr/if \(on\) \{ pageAgentRemember\(panel\); \}/, 'turning page mode on remembers it');
like($page, qr/else \{ pageAgentForget\(panel\); \}/, 'turning it off forgets it');
like($mgr, qr/typeof pageAgentRemembered == 'function' && pageAgentRemembered\(panel\)/,
	'opening an associate re-attaches a remembered page agent');
like($mgr, qr/typeof pageAgentForget === 'function'\) \{ pageAgentForget\(panel\); \}/,
	'closing the panel detaches it');
like($agents, qr/typeof pageAgentForget == 'function'\) \{ pageAgentForget\(panel\); \}/,
	'deleting a conversation takes its attachment with it');

# ------------------------------------------------------------ the window history
like($win, qr/var JAWNOS_WINDOW_HISTORY_KEY = 'jawnos_window_history'/,
	'the tab keeps a window history');
like($win, qr/function jawnosWindowHistoryRecord/, 'the history records an event');
like($win, qr/windowEventSend\('open', app, window_id\);\s*\/\/ the Guide's window history[\s\S]*?jawnosWindowHistoryRecord\('open'/,
	'an opened window is recorded with its title');
like($stack, qr/jawnosWindowHistoryRecord\('close', app, win\.attr\('id'\)/,
	'a closed window is recorded before it leaves the page');
like($win, qr/function jawnosWindowHistoryRecent\(limit\)/, 'the Guide can read the recent history');
like($win, qr/list\.slice\(-limit\)/, 'newest last, a bounded tail');
like($ctl, qr/WINDOW HISTORY - newest first:/, 'the Guide prompt names the history');
like($help_pl, qr/When a WINDOW HISTORY block is given/,
	'and says what the history means');

# ------------------------------------------------------------ the words that explain it
like($web, qr/It follows the window in front/,
	'the Web topic says the page agent follows the front window');
like($dev, qr/It follows the window in front/,
	'the Internet topic says the same');
like($template, qr/can read and fill the window in front of you/,
	'the badge names the window in front');

# ------------------------------------------------------------ the help topic
like($help, qr/what\\?'s on my screen/i,
	'the Voice topic names the screen question');
like($help, qr/attached to a window/i,
	'and says the answer needs that window');
like($help, qr/values that are not secret/i,
	'and that secret values are left out');
like($help, qr/watch clip carries no window/i,
	'and that a watch clip carries no page');

done_testing();
