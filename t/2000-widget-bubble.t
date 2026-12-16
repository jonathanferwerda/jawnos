# tests-for: desktop/jawnos_desktop/widget.py
# covers:    The GTK floating Jawn's speech bubble, mirroring the phone
#            bubble fixes. Ask with the entry empty is a one-shot voice
#            listen (armed flag, auto-stop on reply, tap-while-listening
#            stops), never a silent no-op. A typed ask carries a
#            generation: a superseded turn's late reply is dropped
#            instead of painting over the newer question, a 60s watchdog
#            ends a stranded Thinking…, the transcript rides the
#            previous settled exchange so follow-ups keep context, and
#            the wake toggle no longer blocks the UI thread. Static only:
#            no display.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root   = repo_root();
my $widget = read_file("$root/desktop/jawnos_desktop/widget.py");

like($widget, qr/def _bubble_ask_voice\(self\):/,
	'Ask with an empty entry goes to the one-shot voice ask');
like($widget, qr/if not said:\s+self\._bubble_ask_voice\(\)/,
	'an empty Ask is not a silent no-op');
like($widget, qr/self\.bubble_oneshot = True/,
	'the one-shot voice ask arms its flag');
like($widget, qr/getattr\(self, "bubble_oneshot", False\)/,
	'the poll paints the one-shot reply in the chat bubble');
like($widget, qr/self\.bubble_generation \+= 1/,
	'each typed ask supersedes the thinking one');
like($widget, qr/generation != self\.bubble_generation/,
	'a late reply to a superseded question is dropped, not painted');
like($widget, qr/def _bubble_guide_watchdog\(self, generation\):/,
	'a stranded Thinking… ends by watchdog');
like($widget, qr/timeout=90\)/,
	'the guide post is time-bounded');
like($widget, qr/"transcript": json\.dumps\(messages\)/,
	'the transcript carries the previous settled exchange');
like($widget, qr/threading\.Thread\(target=work, daemon=True\)\.start\(\)\s*\n\s*def _manager_url/,
	'the wake toggle posts off the UI thread');

done_testing();
