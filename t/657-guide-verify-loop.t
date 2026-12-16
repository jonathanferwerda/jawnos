# tests-for: public/js/manager/help.js public/js/manager/help/02_converse_coding_wiring.js public/js/manager/help/01_music_speech.js public/js/chunks/assistant.js public/js/chunks/assistant/01_conversation.js
# covers:    The Guide/Associate acting loop stops at the truth of an action, not
#            after a fixed number of turns. helpDoAction hands every callback a
#            result; the loop stops on a held write (staged), a verified
#            read-back, or a page action whose stated expectation was met; a
#            repeated successful action is not run twice; and the six-step cap
#            reports the success it did make instead of a canned failure. The
#            Help window's loop and the associate's loop use the same run
#            object, so they behave in parity. Static only: no browser.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root    = repo_root();
my $help    = read_file("$root/public/js/manager/help.js");
my $wiring  = read_file("$root/public/js/manager/help/02_converse_coding_wiring.js");
my $music   = read_file("$root/public/js/manager/help/01_music_speech.js");
my $mgr     = read_file("$root/public/js/chunks/assistant.js");
my $mgrpart = read_file("$root/public/js/chunks/assistant/01_conversation.js");

# ---------------------------------------------- helpDoAction's third result
like( $help, qr/function \(obs, friendly, result\)/,
	'the page callback hands over the truthful result' );
like( $help, qr/ok: !!\(r && r\.ok !== 0\)/, 'the verb result carries ok' );
like( $help, qr/outcome: r\.outcome/, 'the verb result carries the outcome' );
like( $help, qr/verified: r\.verified \? true : undefined/, 'the verb result carries a verified read-back' );
like( $help, qr/staged: !!\(r\.staged \|\| r\.outcome === 'staged'\)/, 'the verb result names a held write' );
like( $help, qr/changed: r\.verified \? true : undefined/, 'a verified write counts as changed' );
like( $help, qr/cb\(said, said, result\)/, 'the staged verb passes its result to the callback' );
like( $help, qr/cb\(r\.observation \|\| 'done', '', result\)/, 'the plain verb passes its result to the callback' );
like( $help, qr/function \(obs, friendly, result\) \{[\s\S]*?cb\(obs, friendly, result \|\| \{ ok: !!friendly \}\);/,
	'a delegated player still reports a result' );
like( $help, qr/cb\('That command did not run\.', '', \{ ok: false \}\)/, 'a verb failure reports ok false' );
like( $help, qr/cb\('The search failed\.', '', \{ ok: false \}\)/, 'a local failure reports ok false' );
like( $help, qr/cb\('Records: ' \+ bits\.join\(' \| '\) \+ '\.', '', \{ ok: true \}\)/, 'a local read reports ok true' );

# --------------------------------------------------- the page verified outcome
like( $help, qr/var verified = !!\(a\.expect && result\.ok && result\.changed !== false\);/,
	'a page action records a stated expectation it met' );
like( $help, qr/var outcome = verified \? 'verified'/, 'and records it as verified' );
like( $help, qr/result\.ambiguous \? 'ambiguous'/, 'an ambiguous press stays ambiguous' );
like( $help, qr/\? 'unchanged' : \(ok \? 'ran' : 'failed'\)/, 'an unchanged press stays unchanged' );

# --------------------------------------------------- the shared run and stop
like( $wiring, qr/function helpActionSig\(a\)/, 'the Guide window has a stable action signature' );
like( $mgr, qr/function assistantActionSig\(a\)/, 'the associate has the same stable action signature' );
like( $wiring, qr/function helpAgentStep\(n, run\)/, 'the Guide loop threads a run' );
like( $mgr, qr/function assistantGuideStep\(panel, n, run\)/, 'the associate loop threads a run' );

# the repeat guard: every action the run has tried, not only the one before it
like( $wiring, qr/var seen = \(run && run\.seen\) \|\| \{\};/, 'the Guide loop remembers every action it tried' );
like( $mgr, qr/var seen = \(run && run\.seen\) \|\| \{\};/, 'the associate remembers every action it tried' );
like( $wiring, qr/if \(seen\[sig\]\) \{/, 'the Guide loop refuses an action this run already tried' );
like( $mgr, qr/if \(seen\[sig\]\) \{/, 'the associate refuses an action this run already tried' );
like( $wiring, qr/seen\[sig\] = 1;/, 'the Guide records the action before it runs' );
like( $mgr, qr/seen\[sig\] = 1;/, 'the associate records the action before it runs' );
like( $wiring, qr/seen: seen/, 'the Guide threads the tried set to the next step' );
like( $mgr, qr/seen: seen/, 'the associate threads the tried set to the next step' );
# the signature is the action's effect: an expectation does not make it new
like( $wiring, qr/k === 'expect'/, 'the Guide signature ignores an expectation' );
like( $mgr, qr/k === 'expect'/, 'the associate signature ignores an expectation' );
unlike( $wiring, qr/return JSON\.stringify\(a \|\| \{\}, function/, 'the Guide no longer signs the raw action' );
unlike( $mgr, qr/return JSON\.stringify\(a \|\| \{\}, function/, 'the associate no longer signs the raw action' );
like( $wiring, qr/run\.lastOk/, 'the Guide loop remembers the last success' );
like( $mgr, qr/run\.lastOk/, 'the associate remembers the last success' );
like( $wiring, qr/wonRepeat \? wonRepeat\.obs : \(run\.obs \|\| 'I already tried that\.'\)/, 'the Guide answers with the last success or the previous observation' );
like( $mgr, qr/var prev = wonRepeat \? wonRepeat\.obs : \(run\.obs \|\| 'I already tried that\.'\);/, 'the associate answers with the last success or the previous observation' );

# the three stop conditions
like( $wiring, qr/if \(result\.staged \|\| result\.verified/, 'the Guide stops on a held or verified write' );
like( $mgr, qr/if \(result\.staged \|\| result\.verified/, 'the associate stops on a held or verified write' );
like( $wiring, qr/a\.action === 'page' && a\.expect && result\.ok && result\.changed !== false/,
	'the Guide stops on a page expectation met' );
like( $mgr, qr/a\.action === 'page' && a\.expect && result\.ok && result\.changed !== false/,
	'the associate stops on a page expectation met' );

# the cap conclusion
like( $wiring, qr/var won = \(run && run\.result && run\.result\.ok/, 'the Guide cap answers with the last success' );
like( $mgr, qr/var won = \(run && run\.result && run\.result\.ok/, 'the associate cap answers with the last success' );
like( $wiring, qr/helpAgentAnswer\(won\.obs, won\.turn\);/, 'the Guide cap shows the last success and keeps its turn' );
like( $mgr, qr/assistantGuideAnswer\(panel, won\.obs, won\.turn, assistantLastUserLine\(panel\)\)/, 'the associate cap shows the last success and keeps its turn' );
like( $music, qr/helpAgentStep\(0, null\);/, 'the Help composer starts the loop with no run' );
like( $mgr, qr/assistantGuideStep\(panel, 0, null\);/, 'the associate composer starts the loop with no run' );
like( $mgrpart, qr/assistantGuideStep\(panel, 0, null\);/, 'the spoken and dragged turns start the loop with no run' );

# a request that times out asks the ledger before calling it a failure
like( $mgr, qr/function assistantFollowup\(panel, data, tries\)/, 'the associate has a follow-up after a lost answer' );
like( $mgr, qr/error: function \(\) \{ if \(!guide_stale\(\)\) \{ assistantFollowup\(panel, data, 0\); \} \}/, 'its failed request follows up instead of saying the guide is gone (unless superseded)' );
like( $mgr, qr/since: String\(Date\.now\(\)\)/, 'and sends the moment the request started' );
like( $wiring, qr/function helpAgentFollowup\(data, tries\)/, 'the Help window has the same follow-up' );
like( $wiring, qr/error: function \(\) \{ helpAgentFollowup\(data, 0\); \}/, 'and follows up after a failed request too' );
like( $wiring, qr/since: String\(Date\.now\(\)\)/, 'carrying the request start for the ledger' );

done_testing();
