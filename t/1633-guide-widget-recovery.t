# tests-for: desktop/jawnos_desktop/widget.py
# covers:    the floating desktop widget recovers a turn the request outlived
#            (a manager restart or a slow model) from the turn ledger, like the
#            page bubble and the panel

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";

my $widget = read_file("$root/desktop/jawnos_desktop/widget.py");
like($widget, qr{def _guide_followup}, 'the widget has a ledger followup');
like($widget, qr{"followup": 1}, 'the followup flag is sent');
like($widget, qr{"since": str\(since\)}, 'the turn stamp rides the first request');
like($widget, qr{self\._guide_followup\(since, said\)}, 'an empty answer asks the ledger');
like($widget, qr{def _guide_action_text}, 'the answer shape is one helper');
like($widget, qr{timeout=20\)}, 'the first request gives up early');
like($widget, qr{45, self\._bubble_guide_watchdog}, 'the watchdog waits 45 seconds');

done_testing();
