# tests-for: qa/guide_learn_sqlite_vec.py docs/guide-learn-sqlite-vec.md
# covers:    The sqlite-vec nearest-neighbour benchmark for the Guide's learned
#           action routing. The script's --self-test validates the chronological
#           (42/18 on the 60-row fixture) and leave-one-out split logic, the
#           accuracy/macro-F1/coverage metrics (Perl parity, abstention is a
#           miss), and the count-then-lexical majority vote using only the
#           Python standard library. When the system python3 also has numpy,
#           sqlite-vec and scikit-learn, a full run over a tiny inline fixture
#           must emit JSON with chronological and leave-one-out evaluations and
#           k = 1, 3, 5 results. The /tmp venv is never required.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempfile);
use JSON::PP;

my $script = "$FindBin::Bin/../qa/guide_learn_sqlite_vec.py";
ok(-f $script, 'the sqlite-vec benchmark script exists');

my $python = 'python3';
my $have_python = system($python, '-c', 'import sys; sys.exit(0)') == 0;
plan skip_all => 'python3 is not available' unless $have_python;

sub run_capture {
	my (@cmd) = @_;
	open my $fh, '-|', @cmd or return (undef, -1);
	local $/;
	my $out = <$fh>;
	close $fh;
	return ($out // '', $?);
}

# --------------------------------------------------------------- stdlib self-test
my ($selftest, $selftest_status) = run_capture($python, $script, '--self-test');
is($selftest_status, 0, '--self-test exits 0 on the standard library alone');
like($selftest, qr/self-test ok/, '--self-test reports success');
unlike($selftest, qr/Traceback|ModuleNotFoundError/, '--self-test does not need third-party modules');

# ---------------------------------------------------- full mode, when installed
my $have_deps = system($python, '-c', 'import numpy, sqlite_vec, sklearn') == 0;
SKIP: {
	skip 'numpy/sqlite-vec/scikit-learn not installed for system python3', 14 unless $have_deps;

	my @spec = (
		[ money     => [ 'how much money do i have', 'what is my account balance',
			'how much did i spend this month', 'what bills are due',
			'what is my net worth', 'how long will my money last' ] ],
		[ agenda    => [ 'what is on my calendar today', 'what appointments do i have tomorrow',
			'what is my next appointment', 'what is on my schedule this week',
			'do i have anything on friday', 'list my meetings for today' ] ],
		[ weather   => [ 'what is the weather today', 'will it rain tomorrow',
			'what was the weather last march', 'how windy is it outside',
			'what is the high temperature tomorrow', 'was it warmer last year' ] ],
		[ play_music => [ 'play the test band', 'play my workout playlist',
			'put on some jazz', 'play the next episode of the test show',
			'shuffle my favorite songs', 'play some music for dinner' ] ],
		[ find      => [ 'find the file about the roof', 'where is the document about taxes',
			'search my records for the lease', 'find the photo from the wedding',
			'where did i save the budget spreadsheet', 'find anything about the kitchen renovation' ] ],
	);
	my @rows;
	my $i = 0;
	for my $round (0 .. 5) {
		for my $pair (@spec) {
			my ($action, $questions) = @{$pair};
			push @rows, {
				question => $questions->[$round],
				action => $action,
				topic => $action,
				window_app => '',
				timestamp => 1800000000000 + $i++ * 60000,
			};
		}
	}
	my ($fh, $fixture) = tempfile(SUFFIX => '.json', UNLINK => 1);
	print $fh JSON::PP->new->canonical->encode(\@rows);
	close $fh;

	my ($json, $status) = run_capture($python, $script,
		'--fixture', $fixture, '--json');
	is($status, 0, 'the full benchmark exits 0');
	my $report = eval { JSON::PP->new->decode($json) };
	ok($report, 'the full benchmark emits JSON') or diag(substr($json, 0, 400));
	is($report->{'source'}, 'fixture', 'the report is labelled as fixture data');
	is_deeply($report->{'k'}, [ 1, 3, 5 ], 'the default neighbour counts are 1, 3, 5');
	for my $mode (qw(chronological loo)) {
		my $ev = $report->{'evaluations'}{$mode};
		ok($ev, "$mode evaluation is present");
		if ($ev) {
			for my $k (qw(1 3 5)) {
				my $r = $ev->{'results'}{$k};
				ok($r && $r->{'accuracy'} >= 0 && $r->{'accuracy'} <= 1
					&& $r->{'macro_f1'} >= 0 && $r->{'macro_f1'} <= 1
					&& $r->{'coverage'} >= 0 && $r->{'coverage'} <= 1,
					"$mode k=$k metrics are ratios");
			}
		}
	}
	my $chrono = $report->{'evaluations'}{'chronological'};
	is($chrono->{'train_size'} + $chrono->{'test_size'}, 30,
		'the chronological split covers every fixture row');
	is($report->{'evaluations'}{'loo'}{'predictions'}, 30,
		'leave-one-out makes one prediction per turn');
}

done_testing();
