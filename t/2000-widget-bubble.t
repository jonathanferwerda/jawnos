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
#            no display. A notice bubble (the step count) is remembered on
#            close by its id even without verdicts, settles house-wide,
#            and a second tap on the face puts the bubble away.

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

my ($hide) = $widget =~ /(def _hide_bubble\(self\).*?\n(?=    def ))/s;
ok(defined $hide, 'the native bubble hide is readable');
like($hide, qr/shown = getattr\(self, "bubble_shown_id", ""\)/,
	'the closed bubble is remembered by its shown id, not only a verdict');
like($hide, qr/self\.bubble_dismissed_id = shown/,
	'a notice closed by hand is not resurrected by the poll');
like($hide, qr/GLib\.source_remove\(self\.bubble_timer\)/,
	'hiding cancels a pending idle clock so it cannot hide the next bubble');
like($hide, qr/self\.bubble_shown_id = ""/,
	'the shown id is cleared once settled');
like($widget, qr/self\.bubble_shown_id = bid/,
	'a polled bubble remembers the shown server id');
like($widget, qr/def _bubble_seen\(self, bid\):/,
	'the cross settles a server line through the ack route');
my ($close) = $widget =~ /(def _bubble_close\(self, \*_args\).*?\n(?=    def ))/s;
ok(defined $close, 'the native bubble close handler is readable');
like($close, qr/self\._hide_bubble\(\)\n\s+if bid:\n\s+self\._bubble_seen\(bid\)/,
	'the cross hides at once and acks seen for a server line');
unlike($close, qr/_toggle_listening/, 'the cross leaves the listener running');
like($widget, qr/\{"op": "seen", "id": bid\}/,
	'the GTK cross uses the seen ack like the WebUI');
my ($single) = $widget =~ /(def _single_tap\(self\).*?\n(?=    def ))/s;
ok(defined $single, 'the native single-tap handler is readable');
like($single, qr/if self\.bubble\.get_visible\(\):\n\s+self\._hide_bubble\(\)/,
	'a second tap puts an open bubble away');
like($single, qr/if self\._show_tapped_line\(\)/,
	'a tap still opens the waiting line when the bubble is down');
like($widget, qr/def _bubble_timeout\(self\):/,
	'the idle clock clears its stamp before hiding');


done_testing();
