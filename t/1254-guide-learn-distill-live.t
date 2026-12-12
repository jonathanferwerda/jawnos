# tests-for: scripts/guide_learn_distill.pl
# covers:    The live half of the distillation pipeline. A temporary SQLite
#           ledger is read through a mode=ro handle; only turns under the
#           success predicate (verdict 1 or outcome confirmed/verified, never
#           failed/undone) become seeds; the ledger's own actions become the
#           closed vocabulary instead of the fixture's ten; an action with
#           fewer than five labelled rows is dropped and named; and the
#           chronological run trains on the older rows and scores the newest
#           30% as held-out real turns, reporting the class mix. No model and
#           no network are used.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
require "$root/scripts/guide_learn_distill.pl";

# ---------------------------------------------------------- temporary ledger
my $dir = tempdir(CLEANUP => 1);
my $db = "$dir/jawnos.db";

require DBI;
my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '',
	{ RaiseError => 1, PrintError => 0, sqlite_unicode => 1 });
$dbh->do(<<'SQL');
create table guide_turn (
	uuid varchar(255) unique,
	timestamp varchar(25),
	topic varchar(255),
	window_app varchar(255),
	question longtext,
	action varchar(50),
	verdict varchar(5),
	outcome varchar(25)
)
SQL

my @rows = (
	# Interleaved so the chronological tail holds more than one class.
	[ 'app',   'play music' ],
	[ 'say',   'what day is it' ],
	[ 'money', 'how much cash do i have' ],
	[ 'app',   'resume the song' ],
	[ 'say',   'what time is it' ],
	[ 'money', 'what is my balance' ],
	[ 'app',   'pause the music' ],
	[ 'say',   'how many steps today' ],
	[ 'money', 'how much is in chequing' ],
	[ 'app',   'turn up the volume' ],
	[ 'say',   'summarize my day' ],
	[ 'money', 'how much did i spend this month' ],
	[ 'app',   'turn down the volume' ],
	[ 'say',   'what is the weather' ],
	[ 'money', 'what are my bills' ],
	[ 'app',   'shuffle the playlist' ],
	# Thin action: fewer than five labelled rows, dropped by the minimum.
	[ 'recall', 'what pace for the week' ],
	[ 'recall', 'how about the pace for reddit' ],
);
my $ts = 1797000000000;
my $insert = $dbh->prepare(
	'insert into guide_turn (uuid, timestamp, question, action, verdict, outcome)'
	. ' values (?, ?, ?, ?, ?, ?)');
my $n = 0;
foreach my $row (@rows) {
	$insert->execute('u' . (++$n), $ts + $n * 1000, $row->[1], $row->[0], '1', 'confirmed');
}
# A failed and an undone turn name an action but must never become a seed.
$insert->execute('uf1', $ts + 900000, 'delete the playlist', 'app', '0', 'failed');
$insert->execute('uf2', $ts + 901000, 'never mind', 'say', '', 'undone');
$dbh->disconnect;

# ---------------------------------------------------------------- live run
my $script = "$root/scripts/guide_learn_distill.pl";
my $fast = '--epochs 2 --dim 512 --logistic-epochs 5 --logistic-dim 512';
my $out = `$^X $script --live --db $db --dry-run --chrono --json $fast 2>&1`;
is($? >> 8, 0, 'the live chronological dry run exits 0 with no network');
my $report = eval { JSON::PP->new->decode($out) };
ok(ref $report eq 'HASH', 'the live run emits one JSON report');

is($report->{'source'}, 'guide_turn (read-only)',
	'the report names the read-only ledger');
is_deeply($report->{'vocabulary'}, [ 'app', 'money', 'say' ],
	'the closed vocabulary is the ledger\'s own thick actions');
is_deeply($report->{'dropped_actions'}, [ 'recall' ],
	'a thin action is dropped and named');
is($report->{'action_counts'}{'recall'}, 2,
	'the thin action still appears in the raw counts');
is($report->{'volume'}{'total'}, scalar(@rows) + 2,
	'every turn is counted, failed and undone included');
is($report->{'volume'}{'labelled'}, scalar(@rows),
	'only turns under the success predicate are labelled');

is($report->{'protocol'}{'seeds'}, scalar(@rows) - 2,
	'the failed and undone turns are not seeds');
is($report->{'protocol'}{'split'}, 'chronological',
	'the live run uses the chronological split');
is($report->{'protocol'}{'holdout_rows'}, 5,
	'the newest five real turns are held out');
is($report->{'protocol'}{'train_rows'}, 11,
	'the older eleven real turns train');
is($report->{'protocol'}{'primary_test'}, 'real',
	'the headline test slice is real turns');

my ($real) = grep {
	$_->{'name'} eq 'seed-only' && $_->{'test_kind'} eq 'real'
} @{ $report->{'conditions'} };
ok($real && $real->{'test_rows'} == 5,
	'seed-only is scored on the five held-out real turns');
my ($aug) = grep {
	$_->{'name'} eq 'seed+synth' && $_->{'test_kind'} eq 'real'
} @{ $report->{'conditions'} };
ok($aug && $aug->{'test_rows'} == 5,
	'seed+synthetic is scored on the same five real turns');

my $mix = $report->{'class_mix'};
is(eval { my $s = 0; $s += $_ for values %{ $mix->{'test'} }; $s }, 5,
	'the class mix counts the held-out real turns');
is_deeply([ sort keys %{ $mix->{'test'} } ], [ 'app', 'money', 'say' ],
	'the held-out tail still holds more than one class');

done_testing();
