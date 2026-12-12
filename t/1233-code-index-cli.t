# tests-for: scripts/code_index.pl
# covers:    the CLI's option parsing. A bare `$root` where GetOptions expects a
#            scalar ref made every invocation die before the help block, so
#            --help exited non-zero and a live --build was blocked.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use Test::More;

my $root   = "$FindBin::Bin/..";
my $script = "$root/scripts/code_index.pl";
ok(-f $script, 'the CLI script exists') or BAIL_OUT('missing scripts/code_index.pl');

# --help exits before chdir/require JawnOS, so this is fast and needs no lib.
my $tmp    = tempdir(CLEANUP => 1);
my $output = '';
{
	local $/;
	open my $fh, '-|', $^X, $script, '--help', '--root', $tmp
		or BAIL_OUT("cannot run $script: $!");
	$output = <$fh>;
	close $fh;
}
is($?, 0, '--help --root exits 0 (a bare --root spec died before the help block)');
like($output // '', qr/usage:/i, 'and prints the usage line');

done_testing();
