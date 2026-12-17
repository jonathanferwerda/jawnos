# tests-for: public/js/manager/companion_overlay.js
# covers:    the overlay page hands the server's greeting pools to the native
#            window, so the bubble's first tap does not depend on the native
#            HTTP client's cookie timing

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";

my $js = read_file("$root/public/js/manager/companion_overlay.js");
like($js, qr{state\.greetings}, 'the overlay reads the pools from the state');
like($js, qr{typeof bridge\.greetings === 'function'}, 'it only calls a bridge that has the method');
like($js, qr{bridge\.greetings\(JSON\.stringify\(state\.greetings\)\)}, 'it hands the pools to the window');

done_testing();
