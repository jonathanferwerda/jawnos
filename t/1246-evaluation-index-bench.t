# tests-for: qa/evaluation-index/bench.pl qa/evaluation-index/fixture.json
# covers:    The Evaluation report retrieval benchmark: the synthetic corpus has
#            15 reports and exactly 60 queries, every query names a real report,
#            every report has four queries, the six query shapes are present,
#            the scoring/normalization self-test passes, and --help is safe.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Cwd qw(abs_path);
use JSON::PP ();
use JawnOSTest;
use RepoSource;

my $root = abs_path("$FindBin::Bin/..");
my $fixture_path = "$root/qa/evaluation-index/fixture.json";
my $bench = "$root/qa/evaluation-index/bench.pl";

my $raw = read_file($fixture_path);
my $data = eval { JSON::PP->new->utf8->decode($raw) };
ok(ref $data eq 'HASH', 'the fixture decodes');
my $reports = ref $data->{'reports'} eq 'ARRAY' ? $data->{'reports'} : [];
my $queries = ref $data->{'queries'} eq 'ARRAY' ? $data->{'queries'} : [];
is(scalar @{$reports}, 15, 'the corpus has 15 reports');
is(scalar @{$queries}, 60, 'the series has exactly 60 queries');

my %ids = map { $_->{'id'} => 1 } grep { ref $_ eq 'HASH' && defined $_->{'id'} } @{$reports};
my @bad_target = grep { ref($_) ne 'HASH' || !defined $_->{'target'} || !$ids{ $_->{'target'} } } @{$queries};
is(scalar @bad_target, 0, 'every query targets a report in the corpus');

my (%per_report, %group);
foreach my $query ( @{$queries} ) {
	next unless ref $query eq 'HASH';
	$per_report{ $query->{'target'} }++;
	$group{ $query->{'group'} || 'other' }++;
}
is_deeply(
	[ sort { $a cmp $b } map { "$_=" . ($per_report{$_} || 0) } sort keys %ids ],
	[ map { "$_=4" } sort keys %ids ],
	'every report has four queries',
);
is($group{'direct'}, 15, '15 direct questions');
is($group{'paraphrase'}, 13, '13 paraphrase questions');
is($group{'prediction'}, 14, '14 prediction questions');
is($group{'correlation'}, 13, '13 correlation questions');
is($group{'measure'}, 3, '3 measure questions');
is($group{'typo'}, 2, '2 typo questions');

sub run_bench {
	my (@args) = @_;
	open(my $fh, '-|', $^X, $bench, @args) or die "bench: $!";
	local $/;
	my $out = <$fh> // '';
	close $fh;
	return ($? >> 8, $out);
}

my ($self_exit, $self_out) = run_bench('--self-test');
is($self_exit, 0, 'the self-test exits zero');
like($self_out, qr/self-test OK: 15 reports, 60 queries, 6 groups/, 'the self-test proves the fixture and scoring');
like($self_out, qr/60 queries/, 'it names the query count');

my ($help_exit, $help_out) = run_bench('--help');
is($help_exit, 0, '--help exits zero');
like($help_out, qr/compare embedders on Evaluation report retrieval/, '--help names the job');
like($help_out, qr/--reports FILE/, '--help names the live corpus option');
like($help_out, qr/Writes nothing/, '--help says the benchmark writes nothing');

done_testing();
