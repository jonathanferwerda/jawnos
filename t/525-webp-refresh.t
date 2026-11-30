# tests-for: lib/JawnOS/Domain/Git.pm scripts/optimize_images.pl
# covers:    The pull-time WebP refresh is opt-in (JAWNOS_WEBP_REFRESH) and uses
#            the cache-only pass, so a pull that touched no art costs stats.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $git = read_file("$root/lib/JawnOS/Domain/Git.pm");
like($git, qr/JAWNOS_WEBP_REFRESH/, 'the refresh is opt-in through the environment');
like($git, qr/asset_webp/, 'it targets the per-machine mirror');
like($git, qr/optimize_images\.pl/s, 'it runs the image script');
like($git, qr/--webp-cache-only/, 'and uses the fast cache-only pass');

my $script = read_file("$root/scripts/optimize_images.pl");
like($script, qr/'webp-cache-only'/, 'the script offers the cache-only flag');
like($script, qr/if \(!\$webp_cache_only\)/, 'and skips the PNG pass when it is set');

done_testing();
