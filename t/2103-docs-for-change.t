# tests-for: scripts/docs_for_change.pl
# covers:    the change -> doc pointer: changed paths, basenames and symbol stems
#            map back to the docs that mention them, with a --root fixture tree
#            so the helper is tested without depending on today's prose.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/docs_for_change.pl";

my $tmp = tempdir(CLEANUP => 1);
make_path("$tmp/docs");
open my $a, '>', "$tmp/docs/engine.md" or die $!;
print $a "The engine lives in engine/crates/jawn-ui/src/clock.rs.\n",
         "A second line names JawnNativeClockActivity.\n";
close $a;
open my $b, '>', "$tmp/docs/other.md" or die $!;
print $b "Unrelated prose.\n";
close $b;
open my $agents, '>', "$tmp/AGENTS.md" or die $!;
print $agents "Map line for README.md and docs/engine.md.\n";
close $agents;

my $out = `'$^X' '$script' --root '$tmp' engine/crates/jawn-ui/src/clock.rs 2>&1`;
is($? >> 8, 0, 'the helper exits 0 for a known path') or diag($out);
like($out, qr{docs/engine\.md:1\s+.*clock\.rs}, 'full path hits the owning doc');
like($out, qr{engine/crates/jawn-ui/src/clock\.rs}, 'the changed path is named');

my $app = `'$^X' '$script' --root '$tmp' app/src/main/java/com/jawnos/app/JawnNativeClockActivity.java 2>&1`;
like($app, qr{docs/engine\.md:2\s+.*JawnNativeClockActivity},
	'a CamelCase symbol stem finds the doc that names the class');

my $miss = `'$^X' '$script' --root '$tmp' docs/new-thing.md 2>&1`;
like($miss, qr/no doc mentions this path/, 'a miss points at the feature-word search');

like(`'$^X' '$script' --help 2>&1`, qr/--staged.*--worktree/s, 'the flags are documented');

done_testing();
