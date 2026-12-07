# suite: nightly
# tests-for: scripts/data_questions_eval.pl lib/JawnOS/Domain/DataPlanRegistry.pm
# covers:    The golden data-question eval on the nightly full profile. It drives
#           the real script in its fixture mode (an in-memory SQLite database of
#           known rows) and requires every known-good question to pass, so a
#           planner or executor regression surfaces in `qa/run.pl --profile full`
#           alongside the other nightly checks. The two deliberate gaps stay gaps
#           and the script still exits zero for them.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

sub run_eval {
	my (@args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err,
		$^X, "$root/scripts/data_questions_eval.pl", @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return (($? >> 8), $stdout, $stderr);
}

my ($exit, $stdout, $stderr) = run_eval('--json');
is($exit, 0, 'the fixture eval exits zero (only known gaps remain)')
	or diag("stderr:\n$stderr\nstdout:\n$stdout");

my $report = eval { JSON::PP->new->decode($stdout) };
ok(ref $report eq 'HASH', 'the eval prints one JSON report')
	or diag("stdout:\n$stdout\nstderr:\n$stderr");

is($report->{'mode'}, 'fixture', 'it ran the fixture mode');
is($report->{'read_only'}, 1, 'the report says it was read-only');

my @results = @{ $report->{'results'} || [] };
ok(@results, 'the report names its questions');

my @failed = grep { ($_->{'status'} // '') eq 'fail' } @results;
is(scalar @failed, 0, 'no fixture question failed')
	or diag(join("\n", map { $_->{'id'} // '?' } @failed));

my @passed = grep { ($_->{'status'} // '') eq 'pass' } @results;
ok(scalar @passed >= 3, 'the known-good questions passed');

done_testing();
