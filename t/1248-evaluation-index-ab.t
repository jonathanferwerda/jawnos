# tests-for: scripts/evaluation_index_ab.pl lib/JawnOS/Domain/EvaluationIndex.pm lib/JawnOS/Domain/Budget2.pm
# covers:    The read-only Evaluation index A/B report. Reports are grouped by
#            semantic_arm (index vs none); the summary counts runs, tokens,
#            analogues, report length, links/autolinks/prunes and errors, and
#            --help is safe without a database.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/evaluation_index_ab.pl";
require $script;

my @reports = (
	{
		semantic_arm => 'index', timestamp => 100, tokens_in => 40, tokens_out => 60,
		tokens => 100, analogue_count => 3, text => 'x' x 100,
		linked => { app => 'sleep' }, autolinked => [ 'sleep' ], pruned => [],
	},
	{
		semantic_arm => 'index', timestamp => 200, tokens_in => 80, tokens_out => 120,
		tokens => 200, analogue_count => 2, text => 'y' x 200,
		autolinked => [ 'tv', 'coffee' ], pruned => [ 'old' ], error => 'failed',
	},
	{
		semantic_arm => 'none', timestamp => 300, tokens_in => 30, tokens_out => 50,
		tokens => 80, analogue_count => 0, text => 'z' x 50,
		linked => { app => 'walk' }, autolinked => [], pruned => [],
	},
	{
		semantic_arm => 'none', timestamp => 400, tokens_in => 50, tokens_out => 70,
		tokens => 120, analogue_count => 0, text => 'w' x 150,
		autolinked => [ 'markets' ], pruned => [],
	},
);

my $summary = main::evaluation_index_ab_report(\@reports, { since => 0 });
is($summary->{'arms'}->{'index'}->{'n'}, 2, 'two index-arm reports');
is($summary->{'arms'}->{'none'}->{'n'}, 2, 'two control reports');
is($summary->{'arms'}->{'index'}->{'tokens_avg'}, '150.0', 'the index arm averages its tokens');
is($summary->{'arms'}->{'index'}->{'analogues_avg'}, '2.50', 'the index arm averages its analogues');
is($summary->{'arms'}->{'index'}->{'text_chars_avg'}, '150', 'the index arm averages report length');
is($summary->{'arms'}->{'index'}->{'links'}, 1, 'a linked report is counted');
is($summary->{'arms'}->{'index'}->{'autolinks'}, 3, 'autolinks are summed');
is($summary->{'arms'}->{'index'}->{'prunes'}, 1, 'prunes are summed');
is($summary->{'arms'}->{'index'}->{'errors'}, 1, 'a failed report is counted');
is($summary->{'arms'}->{'none'}->{'analogues_avg'}, '0.00', 'the control arm has no analogues');

my $windowed = main::evaluation_index_ab_report(\@reports, { since => 250 });
is($windowed->{'arms'}->{'index'}->{'n'}, 0, 'a later window drops the older index reports');
is($windowed->{'arms'}->{'none'}->{'n'}, 2, 'and keeps the newer control reports');

open(my $fh, '-|', $^X, $script, '--help') or die "help: $!";
local $/;
my $help = <$fh> // '';
close $fh;
is($? >> 8, 0, '--help exits zero');
like($help, qr/index vs none/, '--help names the arms');
like($help, qr/Writes nothing/, '--help says it writes nothing');

done_testing();
