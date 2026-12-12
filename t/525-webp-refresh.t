# tests-for: lib/JawnOS/Domain/Git.pm scripts/optimize_images.pl desktop/systemd/jawnos.service.in
# covers:    The pull-time WebP refresh is opt-in (JAWNOS_WEBP_REFRESH or
#            config.json's webp_cache_refresh) and uses the cache-only pass, so
#            a pull that touched no art costs stats; the systemd unit enables it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $git = read_file("$root/lib/JawnOS/Domain/Git.pm");
like($git, qr/JAWNOS_WEBP_REFRESH/, 'the refresh is opt-in through the environment');
like($git, qr/webp_cache_refresh/, 'a host without systemd opts in through config.json');
like($git, qr/asset_webp/, 'it targets the per-machine mirror');
like($git, qr/optimize_images\.pl/s, 'it runs the image script');
like($git, qr/--webp-cache-only/, 'and uses the fast cache-only pass');
like($git, qr/'--min-bytes',\s*'0'/, 'the pull-time pass includes the small SVG sources');

my $unit = read_file("$root/desktop/systemd/jawnos.service.in");
like($unit, qr/^Environment=JAWNOS_WEBP_REFRESH=1$/m,
	'the systemd unit enables the refresh by default');

my $script = read_file("$root/scripts/optimize_images.pl");
like($script, qr/'webp-cache-only'/, 'the script offers the cache-only flag');
like($script, qr/if \(!\$webp_cache_only\)/, 'and skips the PNG pass when it is set');
like($script, qr/my \$is_svg = \$file =~ /, 'the cache knows a vector source');
like($script, qr/'-resize', '128x128'/, 'and rasters it at the display/2x size');
like($script, qr/!\$is_svg && \$w->\{'size'\} >= \$size/,
	'a tiny SVG raster is not dropped for being larger than the vector');

done_testing();
