# tests-for: public/js/manager/manager/05_start_menu.js
# covers:    job 00000661 — the first start-menu open per tab used to depend
#            entirely on one $.ajax succeeding and answering JSON with
#            .html; any failure (network, parse, Content-Type) was a silent
#            no-op even though a complete panel ships in the page. The fetch
#            now declares dataType json and falls back to showing the
#            shipped panel on error or a response without html.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $repo = root();
my $js = read_file("$repo/public/js/manager/manager/05_start_menu.js");

like($js, qr/dataType:\s*'json'/, 'the start_menu fetch declares its JSON type');
like($js, qr/error:\s*function\(\)/, 'the fetch has an error path');
like($js, qr/function startMenuShowShipped\(st, focus_on_open\)/,
	'a shipped-panel fallback exists');
like($js, qr/startMenuShowShipped\(st, focus_on_open\)/,
	'the fallback is wired into the toggle');
like($js, qr/\$\('#start_menu'\)[\s\S]{0,200}\.show\(\)/,
	'the fallback shows the shipped panel');
unlike($js, qr/if \(response\.html\) \{/,
	'a bare response.html check no longer gates opening');

done_testing();
