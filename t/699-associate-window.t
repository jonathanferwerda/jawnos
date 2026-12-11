# tests-for: public/js/chunks/assistant.js
# covers:    The floating Guide associate posts a bounded working window, not its
#            whole in-memory thread, on every /manager/help/act step. The thread
#            is appended to on every message and never trimmed in a session, so a
#            six-step run re-posted the whole transcript each step. The act step
#            now sends assistantTranscriptWindow(panel, 12): the last twelve USER
#            exchanges and the lines that followed them, grouped so a turn is
#            never split. The archive save and the beforeunload flush still send
#            the whole thread: the window is for the request, not the record.
#            Static only: no browser.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();
my $mgr  = read_file("$root/public/js/chunks/assistant.js");

# --------------------------------------------------------- the helper exists
like( $mgr, qr/function assistantTranscriptWindow\(panel, n\)/,
	'assistantTranscriptWindow is defined beside assistantThread' );
like( $mgr, qr/function assistantTranscriptWindow\(panel, n\) \{\s*[\s\S]*?var thread = assistantThread\(panel\) \|\| \[\];/,
	'the window is cut from the panel thread, not the global chat' );

# It groups by USER exchange: count users from the end, stop before the one
# beyond the cap, and keep everything after it.
my ($window) = $mgr =~ /(function assistantTranscriptWindow\(panel, n\).*?\n\})/s;
ok( $window, 'the assistantTranscriptWindow body is found' );
like( $window, qr/for \(var i = thread\.length - 1; i >= 0; i--\)/,
	'it walks the thread backwards from the newest line' );
like( $window, qr/if \(\(m\.role \|\| ''\) === 'user'\) \{/,
	'it counts USER exchanges, so an assistant/tool line does not start a turn' );
like( $window, qr/users\+\+;/, 'each user line counts as one exchange' );
like( $window, qr/if \(users > n\) \{ break; \}/,
	'it stops just before the exchange beyond the cap' );
like( $window, qr/out\.unshift\(m\);/, 'it keeps the newest lines, grouping a turn with its answer' );

# ------------------------------------------------------- the act step posts it
my ($step) = $mgr =~ /(function assistantGuideStep\(panel, n, run\).*?\n\}\n)/s;
ok( $step, 'the associate act step body is found' );
like( $step, qr/url: '\/manager\/help\/act'/,
	'the step still posts to /manager/help/act' );
like( $step, qr/transcript: JSON\.stringify\(assistantTranscriptWindow\(panel, 12\)\)/,
	'the step posts the last twelve user exchanges, not the whole thread' );
unlike( $step, qr/transcript: JSON\.stringify\(assistantThread\(panel\)\)/,
	'the step no longer posts the whole thread to /manager/help/act' );

# ----------------------------------------------- save and flush stay whole
my ($save) = $mgr =~ /(function assistantThreadSave\(panel\).*?\n\}\n)/s;
ok( $save, 'the assistantThreadSave body is found' );
like( $save, qr/transcript: JSON\.stringify\(assistantThread\(panel\)\)/,
	'the archive save still writes the whole thread' );
unlike( $save, qr/assistantTranscriptWindow/,
	'the archive save is not windowed' );

my ($flush) = $mgr =~ /(function assistantThreadFlush\(\).*?\n\}\n)/s;
ok( $flush, 'the assistantThreadFlush body is found' );
like( $flush, qr/transcript: JSON\.stringify\(assistantThread\(panel\)\)/,
	'the beforeunload flush still writes the whole thread' );
unlike( $flush, qr/assistantTranscriptWindow/,
	'the beforeunload flush is not windowed' );

done_testing();
