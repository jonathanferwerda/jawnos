# tests-for: public/js/chunks/assistant.js public/js/chunks/assistant/01_conversation.js public/js/manager/help.js public/js/manager/page_agent.js
# covers:    The floating Guide associate is the Guide window's peer: the same
#            /manager/help/act turn and the same helpDoAction tools, now with its
#            own scope. Each panel sends its own topic and conversation, builds
#            its own window context, and hands its own panel to helpDoAction and
#            pageAgentDo, so two associates (or the Help window) cannot read or
#            fill each other's page. A staged proposal and its reminder are held
#            on the panel too, and the model falls back from the rendered setting
#            to the Help window's live select. Static only: no browser.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();
my $mgr   = read_file("$root/public/js/chunks/assistant.js");
my $part  = read_file("$root/public/js/chunks/assistant/01_conversation.js");
my $help  = read_file("$root/public/js/manager/help.js");
my $page  = read_file("$root/public/js/manager/page_agent.js");

# ------------------------------------------------------------ per-panel topic
like( $mgr, qr/function assistantTopicFor\(name\)/, 'the app topic is read from the conversation name' );
like( $mgr, qr/\^app_\/\.test\(name\) \? name\.slice\(4\)/, 'an app_<app> conversation carries its app' );
like( $part, qr/var topic = \(typeof assistantTopicFor === 'function'\) \? assistantTopicFor\(name\) : '';/,
	'the opener derives the panel topic once' );
like( $part, qr/if \(topic\) \{ open\.data\('topic', topic\); \}/,
	'a restored app associate reclaims its app topic' );
like( $part, qr/panel\.data\('topic', topic\);/, 'a freshly opened app associate starts with its topic' );
like( $part, qr/clone\.removeData\('topic'\);/, 'a spawned associate does not inherit the source topic' );
like( $mgr, qr/if \(!assistantTopicFor\(assistantConversation\(panel\)\)\) \{ panel\.data\('topic', ''\); \}/,
	'a plain associate drops a dropped-in topic; an app associate keeps its own' );
unlike( $mgr, qr/^\s*panel\.data\('topic', ''\);\s*$/m, 'assistantAsk no longer clears every topic' );

# --------------------------------------- the associate chrome is the persona
like( $part, qr/assistantChatWho\(clone, 'guide'\)/,
	'a spawned associate names the persona in its window label' );
like( $part, qr/assistantChatWho\(panel, 'guide'\)[\s\S]*?will be here\./,
	'the closing line names the persona too' );
unlike( $part, qr/var label = 'Guide\\'s associate';/,
	'the spawn label is not the hard-coded Guide associate' );

# ------------------------------------------------------- per-panel act scope
like( $mgr, qr/conversation: assistantConversation\(panel\)/,
	'the turn names the panel conversation for the ledger' );
like( $mgr, qr/var ctx = assistantContext\(panel\);/, 'the turn builds its own context, not the global one' );
like( $mgr, qr/function assistantContext\(panel\)/, 'there is a per-panel context builder' );
like( $mgr, qr/panel\.data\('page_app'\) \|\| assistantTopicFor\(assistantConversation\(panel\)\)/,
	'the context starts from the panel page app or its app topic' );
like( $mgr, qr/data\.page = JSON\.stringify\(pageAgentSnapshot\(panel\)\);/,
	'an attached panel still sends its own page snapshot' );

# ------------------------------------------------------ page action isolation
like( $mgr, qr/\}, r && r\.turn, panel\);/, 'the associate hands its own panel to helpDoAction' );
unlike( $mgr, qr/jawnos_page_agent_panel\s*=\s*panel/, 'the associate no longer writes the shared page-panel global' );
like( $help, qr/function helpDoAction\(a, cb, turn, panel\)/, 'helpDoAction takes the page panel as an optional fourth' );
like( $help, qr/pageAgentDo\(a, function \(obs, friendly, result\) \{[\s\S]*?\}, panel\);/, 'the page verb runs against the caller panel and gets the truthful result' );
like( $page, qr/function pageAgentDo\(a, cb, panelArg\)/, 'pageAgentDo takes the caller panel' );
like( $page, qr/var panel = \(typeof panelArg === 'undefined'\) \? jawnos_page_agent_panel : panelArg;/,
	'only an old caller falls back to the shared page-panel global' );

my $wiring = read_file("$root/public/js/manager/help/02_converse_coding_wiring.js");
like( $wiring, qr/\}, r && r\.turn, null\);/, 'the Guide window names no page panel, so it acts on the window in front' );
unlike( $wiring, qr/jawnos_page_agent_panel = null/, 'the Guide window no longer clears the shared global' );

# ------------------------------------------------------------- the model
like( $mgr, qr/var m = \$\.trim\(panel\.find\('\.assistant_model'\)\.text\(\) \|\| ''\);/, 'the panel reads its rendered model' );
like( $mgr, qr/if \(!m && \$\('#help_model'\)\.length\) \{ m = \$\('#help_model'\)\.val\(\) \|\| ''; \}/,
	'and falls back to the Help window select when the setting is empty' );

# ------------------------------------------------------- staged is per panel
like( $help, qr/function helpStagedGet\(panel\)/, 'the staged pointer has a per-panel getter' );
like( $help, qr/p\.data\('staged'\) \|\| null/, 'an associate keeps its staged proposal on its own panel' );
like( $help, qr/p\.data\('staged_alarm'\) \|\| null/, 'and the reminder alarm beside it' );
like( $help, qr/helpStagedSet\(panel, r\.staged\)/, 'a stage records the proposal on the surface that made it' );

# --------------------------------------------------------------- the thumbs
like( $mgr, qr/function assistantGuideAnswer\(panel, text, turn, question\)/, 'the associate keeps its verdict helper' );
like( $mgr, qr/assistantLog\(panel\)/, 'the verdict bar lives in the panel log' );
like( $mgr, qr{\$\.post\('/manager/help/feedback'}, 'a thumbs press still posts the feedback route' );

# ------------------------------------------------ a binding is not Gallery
unlike( $help, qr/Opening Gallery/, 'an unknown action is never labelled Gallery' );
like( $help, qr/Changing the volume/, 'the volume binding has a truthful label' );
like( $help, qr/return 'Working…'/, 'any other binding gets a plain working label' );
like( $help, qr/r\.outcome === 'staged'/, 'the verb fallback stops on a held write' );
like( $help, qr/helpTurnOutcome\(turn, { ok: 1, outcome: 'staged'/, 'and records the staged outcome' );

# ---------------------------------------------- the verify-aware step loop
like( $help, qr/function \(obs, friendly, result\)/, 'the action callback now carries a truthful result' );
like( $help, qr/staged: !!\(r\.staged \|\| r\.outcome === 'staged'\)/, 'a verb result names a held write' );
like( $help, qr/verified: r\.verified \? true : undefined/, 'a verb result carries the read-back verdict' );
like( $wiring, qr/result\.staged \|\| result\.verified/, 'the Guide window stops on a held or proven write' );
like( $mgr, qr/result\.staged \|\| result\.verified/, 'the associate stops on a held or proven write' );
like( $wiring, qr/if \(seen\[sig\]\) \{/, 'the Guide window refuses an action the run already tried' );
like( $mgr, qr/if \(seen\[sig\]\) \{/, 'the associate refuses an action the run already tried' );
like( $wiring, qr/run\.lastOk/, 'the Guide window remembers the last success' );
like( $mgr, qr/run\.lastOk/, 'the associate remembers the last success' );
like( $wiring, qr/var won = \(run && run\.result && run\.result\.ok/, 'the Guide cap reports the last success instead of the canned failure' );
like( $mgr, qr/var won = \(run && run\.result && run\.result\.ok/, 'the associate cap reports the last success instead of the canned failure' );
# ----------------------------------------------------- the composer takes the caret
like( $mgr, qr/function assistantOpen\(\) \{[\s\S]*?var panel = assistantOpenPanel\(assistantPanel\(\)\);[\s\S]*?\.assistant_question'\)\.first\(\)\.focus\(\);[\s\S]*?return panel;/,
	'opening the associate from its icon puts the caret in the composer' );
like( $part, qr/assistantOpenPanel\(clone\);[\s\S]*?\.assistant_question'\)\.first\(\)\.focus\(\);/,
	'a spawned associate focuses its composer after it is shown' );
like( $part, qr/var open = assistantOpenPanel\(existing\.first\(\)\);\s*open\.find\('\.assistant_question'\)\.first\(\)\.focus\(\);/,
	'reopening a remembered conversation focuses its composer' );
like( $page, qr/assistantOpenPanel\(panel\);\s*panel\.find\('\.assistant_question'\)\.first\(\)\.focus\(\);/,
	'the page agent focuses the same composer' );

# ---------------------------------------- teaching a live reading by a drag
like( $part, qr/function assistantAdmitsUnknown\(text\)/,
	'the associate recognises an admission of not knowing' );
like( $part, qr/function assistantOffersToShow\(text\)/,
	'and a person offering to show where a thing is read' );
like( $part, qr/function assistantTeachElement\(panel, el, desc\)/,
	'a teach drop reads the element and writes the reading down' );
like( $part, qr/url: '\/manager\/help\/learn'/,
	'the reading is posted to the learn route' );
like( $mgr, qr/panel\.data\('show_pending', 1\)/,
	'the turn marks a queued demonstration' );
like( $part, qr/panel\.data\('teachable'\) \|\| panel\.data\('show_pending'\)/,
	'either an admission or an offer arms the next drag as a demonstration' );
like( $page, qr/function pageAgentFindReading\(root, name\)/,
	'a data-reading cell is findable by its stable name' );
like( $page, qr/function pageAgentReadingName\(el\)/,
	'an element names itself for a learned read, or says it cannot' );
like( $part, qr/function assistantDropBullseye\(\)/,
	'the drag shows a bullseye rather than a copy of the logo' );
like( $part, qr/function assistantElementAt\(clientX, clientY\)/,
	'one helper names the element under the pointer for both the highlight and the drop' );
like( $part, qr/\.addClass\('assistant_drop_target'\)/,
	'the candidate under the bullseye is outlined' );
like( $part, qr/function assistantDropFlash\(el\)/,
	'the element the drop landed on flashes' );

 done_testing();
