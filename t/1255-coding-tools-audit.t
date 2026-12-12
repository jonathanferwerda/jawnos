# tests-for: scripts/coding_tools_audit.pl
# covers:    the coding tools audit runs read-only against the ledger, accepts
#            --days N and --days=N, and emits per-mode groups as JSON.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
my $script = "$root/scripts/coding_tools_audit.pl";

foreach my $args (['--days=1'], ['--days', '1']) {
	my $out = `perl "$script" @$args --json 2>/dev/null`;
	is($? >> 8, 0, "audit exits clean with @{$args}");
	my $data = eval { JSON::PP->new->decode($out) };
	ok(ref $data eq 'HASH' && ref $data->{'modes'} eq 'HASH', 'and emits per-mode JSON groups');
	is($data->{'days'} + 0, 1, 'and honours the day window');
}
my $bad = `perl "$script" --days=banana 2>&1`;
ok($? != 0, 'a non-numeric --days is refused');

done_testing();
