# tests-for: perl/utility_jobs.pl lib/JawnOS/Domain/Render.pm
# covers:    every utility run records the CPU milliseconds it burned beside
#            its wall time, and the tick line names each job that ran, so a
#            power audit can see which interval job is worth slowing without
#            opening the tree.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();

# ---- the tick's cost note --------------------------------------------------
my $render = read_file("$root/lib/JawnOS/Domain/Render.pm");
my ($note_body) = $render =~ /(sub utility_cost_note\s*\{.*?\n\})/s;
ok($note_body, 'Render.pm defines utility_cost_note') or BAIL_OUT('cannot pin the cost note');
{
	no warnings 'redefine';
	eval $note_body;
	is($@, '', 'the cost note compiles') or diag($@);
}

SKIP: {
	skip 'utility_cost_note did not compile', 5 unless defined &main::utility_cost_note;

	is(main::utility_cost_note(undef), '', 'no runs means no note');
	is(main::utility_cost_note({}), '', 'an empty tick adds nothing');
	is(main::utility_cost_note({ git_sync => '42/31' }), 'git_sync 42/31ms',
		'a run names its wall and CPU milliseconds');
	is(main::utility_cost_note({ land_queue_watch => '18/9', git_sync => '42/31' }),
		'git_sync 42/31ms; land_queue_watch 18/9ms', 'runs are named in a stable order');
	is(main::utility_cost_note({ idle => '0/0' }), 'idle 0/0ms',
		'a job that did no work is still attributed');
}

# ---- the runner measures CPU beside wall time ------------------------------
my $scheduler = read_file("$root/perl/utility_jobs.pl");
like($scheduler, qr/use Time::HiRes \(\)/, 'the runner loads Time::HiRes');
like($scheduler, qr/sub utility_cpu_ms\s*\{/, 'and has a process-CPU reader');
like($scheduler, qr/CLOCK_PROCESS_CPUTIME_ID/, 'which asks the high-resolution process clock');
like($scheduler, qr/my \@cpu = times\(\);/, 'with a portable times() fallback');
like($scheduler, qr/my \$cpu_started = &utility_cpu_ms\(\);/, 'the CPU clock starts with the job');
like($scheduler, qr/my \$run_cpu = &utility_cpu_ms\(\) - \$cpu_started;/, 'and stops when it returns');
like($scheduler, qr/\$u->\{'last_cpu'\} = \$run_cpu;/, 'the run stores its CPU milliseconds');
like($scheduler, qr/\$ran_jobs\{\$t\} = \$u->\{'last_runtime'\} \. '\/' \. \$run_cpu;/,
	'and the tick remembers the wall/CPU pair');
like($scheduler, qr/\$u->\{'cpu_avg'\} = \$cpu_average;/, 'a rolling CPU average is kept too');
like($scheduler, qr/if \(\$trace \|\| \$ran\)/, 'the tick line is written whenever a job ran');
like($scheduler, qr/utility_cost_note\(\\%ran_jobs\)/, 'and it names each job through the cost note');
like($scheduler, qr/\$controls->\{\$signatorial\}->\{\$t\}->\{'last_cpu'\} = \$gb::timeouts->\{\$t\}->\{'last_cpu'\}/,
	'the controller banks the CPU time in the stored row');
like($scheduler, qr/\$controls->\{\$signatorial\}->\{\$t\}->\{'cpu_avg'\} = \$gb::timeouts->\{\$t\}->\{'cpu_avg'\}/,
	'with the rolling average');

done_testing();
