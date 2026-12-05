# tests-for: lib/JawnOS/Controller/manager_budget.pm lib/JawnOS/Manager/Part07.pm lib/JawnOS/Domain/Generate.pm
# covers:    The money ledger reads only type='transaction' rows, so stale
#            purchase breakdowns cannot be tallied as apps again; the mirror
#            refreshes an existing ledger row's app when the appointment is
#            corrected, and never copies a serialized object into the label.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $budget = read_file("$root/lib/JawnOS/Controller/manager_budget.pm");
my $moves  = read_file("$root/lib/JawnOS/Manager/Part07.pm");
my $mirror = read_file("$root/lib/JawnOS/Domain/Generate.pm");

# --- the budget statement counts money moves, not their breakdown rows -------
like($budget,
	qr/select \* from warehouse where kind = 'money' and type = 'transaction' and account = \?/,
	'the budget money query takes only transaction rows');
unlike($budget,
	qr/from warehouse where kind = 'money' and account = \?/,
	'and no longer takes every kind=money row');

# --- only a transaction inventory row is a money anchor ---------------------
like($budget,
	qr/from appointments where account = \? and type = \? and movement = \? and timestamp >= \?/,
	'the anchor query takes only transaction-type anchors');
unlike($budget,
	qr/from appointments where account = \? and type != \? and movement = \?/,
	'and not every non-inventory row, such as a washroom stop');

# --- the warehouse moves view matches it ------------------------------------
like($moves,
	qr/my \$mfilter = "where kind = 'money' and type = 'transaction'"/,
	'the moves ledger filters kind=money to transaction rows');

# --- the mirror heals a corrected appointment's label -----------------------
like($mirror,
	qr/select uuid, app from warehouse where kind=\? and uuid=\?/,
	'the mirror reads the ledger row it already has');
like($mirror, qr/&subs::db_update\('warehouse', \{ app => \$app \}/,
	'and updates the app on a re-write');
like($mirror, qr/\$app !~ \/\^\\s\*\\\{/,
	'a serialized object is never written over the label');
like($mirror, qr/\$app ne \(\$exists->\{'app'\} \/\/ ''\)/,
	'and a label that already matches is left alone');

done_testing();
