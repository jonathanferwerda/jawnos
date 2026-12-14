# tests-for: lib/JawnOS/Domain/Warehouse.pm
# covers:    the expiry scan answers "did this run check every other task" once
#            per (run, task), so a long checklist costs O(tasks x runs) renewal
#            anchors instead of O(tasks^2 x runs); the open task is still marked
#            expired, and the made/due gates and the unchecked-sibling veto
#            still suppress the count.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require "$FindBin::Bin/../lib/JawnOS/Domain/Warehouse.pm";

{ package ScanRows; sub new { bless { rows => $_[1] }, $_[0] } sub hashes { $_[0]->{'rows'} } }

my $anchor_calls = 0;
my @runs;
my $now = 2_000_000_000_000;

sub scan {
	my ($tasks) = @_;
	no warnings 'redefine';
	no warnings 'once';
	local *subs::db_query = sub { return ScanRows->new([ map { { timestamp => $_ } } @runs ]) };
	local *subs::rightNow = sub { return $now };
	local *subs::task_renewal_anchor = sub { $anchor_calls++; return ($_[0] // 0) + 0 };
	return &subs::task_expiry_scan('bench', $tasks);
}

# ------------------------------------------------------ the long-checklist cost
my @big = map {
	{
		uuid => "u$_", task => "child$_", completed => 'on',
		last_completed => 0, renew_freq => 1_000_000_000, timestamp => 0,
	}
} ( 1 .. 200 );
@runs = map { $_ * 1000 } reverse ( 1 .. 12 );   # 12000 .. 1000, newest first
$anchor_calls = 0;
my $scanned = scan([ map { { %{$_} } } @big ]);
my $n = scalar @big;
cmp_ok($anchor_calls, '<=', $n + $n * scalar(@runs),
	'the scan calls at most one anchor per task and per (run, task)');
cmp_ok($anchor_calls, '<', $n * $n,
	'and nowhere near the old task x task x run shape');
is(scalar(grep { $_->{'expired'} } @{$scanned}), $n,
	'every task on a list checked by every run is expired');

# ------------------------------------ an unchecked sibling vetoes a run's count
my @mixed = (
	{ uuid => 'a', task => 'ca', completed => 'off', last_completed => 0, renew_freq => 0, timestamp => 0 },
	{ uuid => 'b', task => 'cb', completed => 'on',  last_completed => 0, renew_freq => 0, timestamp => 0 },
	{ uuid => 'c', task => 'cc', completed => 'on',  last_completed => 0, renew_freq => 0, timestamp => 0 },
);
@runs = ( 5000, 4000, 3000, 2000, 1000 );
my $mixed = scan([ map { { %{$_} } } @mixed ]);
my %by = map { $_->{'uuid'} => $_ } @{$mixed};
ok($by{'a'}{'expired'}, 'an open task whose siblings were all checked expires');
ok(!$by{'b'}{'expired'} && !$by{'c'}{'expired'},
	'a completed task with no renewal does not');

my @veto = (
	@mixed,
	{ uuid => 'd', task => 'cd', completed => 'off', last_completed => 0, renew_freq => 0, timestamp => 0 },
);
my $vetoed = scan([ map { { %{$_} } } @veto ]);
my %vby = map { $_->{'uuid'} => $_ } @{$vetoed};
ok(!$vby{'a'}{'expired'}, 'an unchecked sibling stops the run from counting');
ok(!$vby{'d'}{'expired'}, 'and the unchecked sibling does not count against itself');

# ------------------------------------------- runs before the task was made
my @late = (
	{ uuid => 'a', task => 'ca', completed => 'off', last_completed => 0, renew_freq => 0, timestamp => 6000 },
	{ uuid => 'b', task => 'cb', completed => 'on',  last_completed => 0, renew_freq => 0, timestamp => 0 },
	{ uuid => 'c', task => 'cc', completed => 'on',  last_completed => 0, renew_freq => 0, timestamp => 0 },
);
@runs = ( 5000, 4000, 3000, 2000, 1000 );
my $late = scan([ map { { %{$_} } } @late ]);
my ($la) = grep { $_->{'uuid'} eq 'a' } @{$late};
ok(!$la->{'expired'}, 'runs before the task was made do not count');

# ------------------------------------------ runs before the renewal came due
my @due = (
	{ uuid => 'a', task => 'ca', completed => 'off', last_completed => 3000, renew_freq => 1000, timestamp => 0 },
	{ uuid => 'b', task => 'cb', completed => 'on',  last_completed => 0, renew_freq => 0, timestamp => 0 },
	{ uuid => 'c', task => 'cc', completed => 'on',  last_completed => 0, renew_freq => 0, timestamp => 0 },
);
@runs = ( 3000, 2000, 1000 );
my $due = scan([ map { { %{$_} } } @due ]);
my ($da) = grep { $_->{'uuid'} eq 'a' } @{$due};
ok(!$da->{'expired'}, 'runs before the renewal came due do not count');

done_testing();
