# tests-for: public/js/manager/coding/02_panels.js public/js/manager/coding.js
# covers:    The IDE app's agent panel is the shared .coding_chat log (the same
#           renderers every coding chat mounts), and following the live end has
#           to survive a tall streamed chunk. The old code decided "near the
#           bottom" from geometry measured AFTER the log had already grown: a
#           big snapshot added more than the 60px threshold in one update, so the
#           pinned reader looked "scrolled away" and autoscroll disengaged while
#           the answer expanded. Follow intent is now sticky (codingPinned), set
#           by a capture scroll listener and re-pinned when a message is sent or
#           appended; reading up still holds the scroll. This mirrors the Pen
#           room's penPinned pattern (t/1263).

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource;

my $root = repo_root();
my $panels    = read_file("$root/public/js/manager/coding/02_panels.js");
my $coding_js = read_file("$root/public/js/manager/coding.js");

# ---- sticky follow flag, maintained by scroll intent -----------------------
like($panels, qr/function codingChatFollowNode\(node\)/,
	'a follow helper keeps a pinned log at the foot');
like($panels, qr/node\.codingPinned !== false/,
	'a fresh or pinned log follows; only an explicit scroll-up holds it');

# Scroll does not bubble, so the listener binds in capture phase at the
# document, filters to the conversation log (not an inner detail scroller), and
# records the same near-bottom result the window trim uses.
like($panels, qr/document\.addEventListener\('scroll', function \(e\) \{[\s\S]*?classList\.contains\('coding_chat_log'\)[\s\S]*?codingPinned = codingChatAtBottom\(\$\(t\)\)[\s\S]*?\}, true\);/,
	'a capture scroll listener pins the log from scroll intent and ignores inner scrollers');
like($panels, qr/function codingChatAtBottom\b/,
	'the near-bottom geometry stays for the trim and the scroll listener');

# ---- the post-growth measurement that disengaged follow is gone --------------
unlike($panels, qr/scrollHeight - node\.scrollTop - node\.clientHeight\) < 60/,
	'follow is no longer decided from post-growth geometry (a tall chunk read as a scroll-up)');

# The live status line and the live/subagent/land/review renderers all follow
# through the one sticky helper instead of each re-measuring after appending.
like($panels, qr/if \(node && !scroll\) \{ scroll = node\.codingPinned !== false; \}/,
	'the live status line reads the sticky pin, not the distance after its text grew');
my $follow_calls = () = $panels =~ /codingChatFollowNode\(node\);/g;
cmp_ok($follow_calls, '>=', 4,
	'the live answer, subagent, land and review renderers follow through the pinned helper');

# ---- sending / appending re-pins --------------------------------------------
# codingChatAdd force-scrolls to the foot for the person's own line, a step or a
# replay; that programmatic scroll fires the listener above and sets the pin.
like($coding_js, qr/log\.scrollTop\(log\[0\]\.scrollHeight\)/,
	'appending a message (including the person\'s own send) goes to the foot and re-pins through the scroll listener');

done_testing();
