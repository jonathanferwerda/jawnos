# tests-for: public/js/chunks/assistant.js
# covers:    The floating Guide associate answers through assistantGuideAnswer,
#            which adds the same good/or-not pair the Help window puts under its
#            replies. The bar names the question, the answer and the server's
#            guide_turn uuid, so the feedback route can attach the verdict to the
#            exact turn - or build a legacy row on a page answer with no turn.
#            Static only: the helper, the markup, the post and the three answer
#            sites are read from the source; no browser is needed.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();
my $manager = read_file("$root/public/js/chunks/assistant.js");

like( $manager, qr/function assistantGuideAnswer\(panel, text, turn, question\)/,
	'there is one associate answer helper that takes the turn and the question' );

like( $manager, qr/assistantGuideAnswer\(\s*panel, text, turn, question\s*\)\s*\{.*?assistantChatAdd\(panel, 'guide', text\)/s,
	'the helper renders the answer through the associate bubble' );

like( $manager, qr/assistantLog\(panel\)/,
	'the bar is appended to the associate\'s own chat log' );

like( $manager, qr/👍/, 'the bar carries the good thumb' );
like( $manager, qr/👎/, 'the bar carries the bad thumb' );
like( $manager, qr/\.attr\('verdict', 'good'\)/, 'the first span is the good verdict' );
like( $manager, qr/\.attr\('verdict', 'bad'\)/, 'the last span is the bad verdict' );

like( $manager, qr/data-turn/, 'the bar names the server turn' );
like( $manager, qr/data-question/, 'the bar names the question' );
like( $manager, qr/data-answer/, 'the bar names the answer' );

like( $manager, qr{\$\.post\('/manager/help/feedback'}, 'a click posts a verdict' );
like( $manager, qr/good: good, turn: bar\.attr\('data-turn'\)[^}]*question: bar\.attr\('data-question'\)[^}]*answer: bar\.attr\('data-answer'\)/s,
	'the post sends good, turn, question and answer' );
like( $manager, qr/\.assistant_chat_log span\[verdict\]/, 'the click is scoped to the associate log' );

like( $manager, qr/assistantGuideAnswer\(panel, summary, '', assistantLastUserLine\(panel\)\)/,
	'the page summary passes the last user line as the question, with no server turn' );
like( $manager, qr/assistantGuideAnswer\(panel, a\.text \|\| '', r\.turn, assistantLastUserLine\(panel\)\)/,
	'the say/ask/done answer passes the turn' );
like( $manager, qr/assistantGuideAnswer\(panel, friendly, r\.turn, assistantLastUserLine\(panel\)\)/,
	'the answer after an action passes the turn' );

unlike( $manager, qr/assistantChatAdd\(panel, 'guide', summary\)/,
	'the page summary no longer skips the bar' );
unlike( $manager, qr/assistantChatAdd\(panel, 'guide', a\.text/,
	'the say/ask/done answer no longer skips the bar' );
unlike( $manager, qr/assistantChatAdd\(panel, 'guide', friendly\)/,
	'the answer after an action no longer skips the bar' );

done_testing();
