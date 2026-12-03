# tests-for: public/js/manager/page_agent.js public/js/manager/manager.js perl/help/topics_features.pl
# covers:    "What's on my screen?" is answered from the window the Guide is
#           attached to, without the model. pageAgentScreenSummary builds a short
#           spoken sentence from the same snapshot a page turn sends: the title,
#           the visible fields and their values, and the buttons. A secret field
#           is named but never read. assistantGuideStep answers the page phrases
#           only in page mode and returns before the Guide call; a question about
#           something else, or a panel with no page mode, still falls through to
#           the Guide. The Voice topic names the phrase and its honest scope.

use strict;
use warnings;
use Test::More;
use File::Slurp qw(read_file);

my $page = read_file('public/js/manager/page_agent.js');
my $mgr  = read_file('public/js/manager/manager.js');
my $help = read_file('perl/help/topics_features.pl');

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
