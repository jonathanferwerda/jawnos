# tests-for: .github/workflows/test-suite.yml
# covers:    the GitHub gate runs the full suite for pulls, main pushes and a
#           manual dispatch - and does not spend a cloud runner on every
#           working push, which the landing gate already tests on the dev box.

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $wf   = read_file("$root/.github/workflows/test-suite.yml");

like($wf, qr/^on:\s*$/m, 'the workflow has triggers');
like($wf, qr/^\s{2}pull_request:\s*$/m, 'pull requests run the scoped picker');
like($wf, qr/^\s{2}workflow_dispatch:\s*$/m, 'a manual dispatch can run the full suite');
like($wf, qr/^\s{2}push:\s*\n\s{4}branches:\s*\n\s{6}- main\s*$/m,
	'a push to main runs the full suite');
unlike($wf, qr/^\s{6}- working\s*$/m,
	'a working push does not spend a cloud runner');

like($wf, qr/Full suite \(push or manual\)/, 'the full-suite step is still present');
like($wf, qr/Scoped tests \(pull request\)/, 'the scoped PR step is still present');

done_testing();
