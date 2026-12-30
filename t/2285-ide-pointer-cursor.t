# tests-for: lib/JawnOS/Domain/Generate.pm templates/ide.html.ep
# covers:    A peer that updates its checkout by git (no lander marker file) still refreshes its asset revision, so an open IDE window hears about a new stylesheet (the pointer hand on its buttons).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use RepoSource;
use File::Slurp qw(read_file);

my $root = repo_root();
my $gen = read_file("$root/lib/JawnOS/Domain/Generate.pm");

like($gen, qr/my \$asset_revision_marker_mtime = sub \{/,
	'the asset revision marker helper exists');
like($gen, qr/without the marker the revision would never refresh/,
	'the marker helper says why a peer without the marker must still refresh');
like($gen, qr/my \@vst = stat\('VERSION'\);/,
	'an absent marker falls back to the VERSION mtime every landing moves');
like($gen, qr/return \$vst\[9\] \|\| 0;/,
	'the fallback returns the VERSION mtime (or zero when there is none)');

# The IDE app's own sheet keeps its clickable controls on the themed hand too.
my $ide = read_file("$root/templates/ide.html.ep");
like($ide, qr/#ide_claims \.claim_graph_node\[data-job-detail\]/,
	'the IDE Claims graph cards wear the pointer hand');

done_testing();
