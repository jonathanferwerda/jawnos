# tests-for: lib/JawnOS/Controller/manager_budget.pm lib/JawnOS/Manager/Part19.pm templates/budget.html.ep templates/budget/statement.html.ep templates/budget/settings.html.ep templates/budget/runway.html.ep templates/budget_reconcile.html.ep templates/budget_watch.html.ep public/js/manager/budget.js public/js/manager/budget/02_runway.js public/css/manager.css perl/help/topics_people.pl
# covers:    The Budget app's UI audit: the statement shows real account
#            Change figures and a themed account/chart/ledger surface, the
#            chart offers pills for balances, net gain/loss and spending by app
#            without leaking global state between windows, the ledger groups
#            every movement including bill payments, and the statement windows
#            and prior-period bounds no longer overlap by an instant.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root template_source js_source help_source);
use JawnOSTest;

my $root = repo_root();
my $controller = read_file("$root/lib/JawnOS/Controller/manager_budget.pm");
my $reports = read_file("$root/lib/JawnOS/Manager/Part19.pm");
my $statement = template_source('budget/statement');
my $budget_page = read_file("$root/templates/budget.html.ep");
my $settings = read_file("$root/templates/budget/settings.html.ep");
my $runway = read_file("$root/templates/budget/runway.html.ep");
my $reconcile = read_file("$root/templates/budget_reconcile.html.ep");
my $watch = read_file("$root/templates/budget_watch.html.ep");
my $js = js_source('public/js/manager/budget.js');
my $css = read_file("$root/public/css/manager.css");
my $help = help_source();

# --- the account summary really calculates the Change column ----------------
like($controller, qr/\$accounting->\{'delta'\} = \$accounting->\{'balance'\} - \$accounting->\{'starting_balance'\};/,
	'the controller computes each account delta from its opening and closing balance');
like($statement, qr/\$total_delta \+= \$delta;/,
	'and the summary totals the visible deltas');
like($statement, qr/\$total_balance \+= \$balance;/,
	'while totalling balances, minimums and available figures');
like($statement, qr/data-reading="budget\.total\.delta"/, 'the total Change cell is marked for readings');
like($statement, qr/next unless \$balance \|\| \$delta \|\| \$minimum;/,
	'an account that moved to zero is still shown when it has a change or a floor');
unlike($statement, qr/border:groove/, 'the statement no longer uses the browser groove border');
unlike($statement, qr/font-size:(?:18|20|24|26)px/, 'and no longer uses oversized inline ledger text');

# --- the chart pills and their three views ----------------------------------
like($statement, qr/class="budget_chart_card"/, 'the chart sits on its own card');
like($statement, qr/data-budget-chart="balances"/, 'the pills offer the balance chart');
like($statement, qr/data-budget-chart="net"/, 'the net gain/loss chart');
like($statement, qr/data-budget-chart="spending"/, 'and spending by app');
like($statement, qr/class="budget_chart_canvas"/, 'the chart canvas is styled by the sheet');
like($statement, qr/id="budget_chart_legend"/, 'the legend is built per chart');

# --- the ledger is redrawn as movement cards --------------------------------
like($statement, qr/class="budget_ledger_card"/, 'the ledger has a card wrapper');
like($statement, qr/foreach my \$d \( \@ledger_movements \)/, 'it renders each movement section in order');
like($statement, qr/qw\/income expense refund transfer payment advance payable\//,
	'including bill payments, advances and payables as their own lines');
like($statement, qr/class="budget_ledger_section"/, 'each movement is its own section');
like($statement, qr/class="budget_ledger_total_row"/, 'with a styled total row');
like($statement, qr/class="budget_ledger_sub"/, 'and a period subtitle');
like($statement, qr/<%= &subs::ui\('Adjustment'\) %>/, 'the activity table shows its balance adjustment');
like($statement, qr/class="accounting_statement"/, 'the statement tables share a scoped class');
like($statement, qr/class="budget_account_dot"/, 'account rows have a colour dot');

# --- the movement filter filters movements, not transaction types -----------
like($controller, qr/my \@ledger_movements = qw\/income expense refund transfer payment advance payable\//,
	'the controller knows the ledger movements');
like($controller, qr/\$wanted\{\$_->\{'movement'\} \|\| ''\}/,
	'the movement filter matches the row movement');
unlike($controller, qr/\$_->\{'type'\} eq \$m/,
	'and no longer compares the warehouse transaction type with an app movement');
like($settings, qr/foreach my \$sc \( 'all', \@\{\$movements \|\| \[\]\} \)/,
	'the settings panel offers those ledger movements');
like($controller, qr/\$owner->\{'balance'\} = \(\$owner->\{'balance'\} \|\| 0\) \+ \(\$t->\{'total'\} \|\| 0\);/,
	'balances are built before any display filter is applied');

# --- the statement window ends inclusively, and the prior window does not double count
like($controller, qr/\$t2 = \$t2 - 1 if \$t2 > \$bt;/,
	'a calendar window stops on its last millisecond');
like($reports, qr/my \$span = \$to - \$from \+ 1;/,
	'the report span counts both inclusive ends');
like($reports, qr/my \(\$pfrom,\$pto\) = \(\$from - \$span, \$from - 1\);/,
	'the prior period ends one instant before this one opens');
like($reports, qr/my \$opening = &bank_ledger_balance\(\$a, \$from - 1\);/,
	'the opening cash is read before the first instant of the window');
like($reports, qr/\$cash_prior_opening \+= &bank_ledger_balance\(\$a, \$pfrom - 1\);/,
	'and the prior opening before the prior window');

# --- the chart JS keeps per-window state and fixes the hover tooltip -------
like($js, qr/function budgetChartBuild\(response, st, win\)/, 'the chart model is built per window');
like($js, qr/chartKind: 'balances'/, 'a window remembers its chosen chart');
like($js, qr/function budgetChartPaintNet\(/, 'the net gain/loss chart is painted from the same model');
like($js, qr/function budgetChartPaintSpending\(/, 'the spending-by-app chart is painted from the same model');
like($js, qr/movement === 'inventory' \|\| movement === 'transfer'/, 'internal transfers are left out of gain/loss and spending');
like($js, qr/if \(total > 0\) \{ stop\.in \+= total; \} else \{ stop\.out \+= total; \}/,
	'in and out are split by the ledger sign');
like($js, qr/budgetSpendingIndex\(this, event, model\.spending\.length\)/, 'spending hover picks a bar');
like($js, qr/\$\(document\)\.on\('click', '\.budget_chart_pill'/, 'a pill switches the chart');
like($js, qr/budgetTipShow\(w, '#budget_account_information', html, hit\.point\);/,
	'the statement tooltip gets the window and proper arguments');
like($js, qr/budgetTipShow\(budgetWindowFor\(this\), '#budget_runway_tip'/, 'the runway tooltip does too');
unlike($js, qr/budgetTipShow\('#budget_account_information', budgetStopTip/,
	'the old wrong-order tooltip call is gone');
unlike($js, qr/budgetTipShow\('#budget_runway_tip', budgetRunwayTip/,
	'and the runway one is gone as well');
like($js, qr/budgetWindowFor\(this\)/, 'chart events find their own window');
like($js, qr/if \(state && state\.chartResponse\) \{ budgetAccountCanvasWriter\(state\.chartResponse, owner\); return; \}/,
	'resize redraws from the window state before the global fallback');

# --- the runway chart's current period shows the whole period's net -------
like($js, qr/if \(bucket\.kind == 'current'\) \{\s*return \(numeral\(bucket\.actual_net\)\.value\(\) \|\| 0\) \+ \(numeral\(bucket\.projected_net\)\.value\(\) \|\| 0\);/s,
	'the current runway bar adds the period so far to its projection');
like($runway, qr/price_formatter\(-\$b->\{'actual_out'\}\)/,
	'the period table shows Out as a positive figure like the tooltip');

# --- the sheet styles the new surfaces on theme tokens ----------------------
like($css, qr/\.budget_accounts_card, \.budget_chart_card \{/, 'accounts and chart share a card surface');
like($css, qr/\.budget_chart_pill_on[^{]*\{/, 'the active pill has its own state');
like($css, qr/\.budget_chart_canvas \{/, 'the chart canvas has a rule');
like($css, qr/\.budget_ledger_section \{/, 'the ledger sections have a rule');
like($css, qr/\.accounting_statement \{/, 'statement tables have a theme rule');
like($css, qr/\.budget_account_dot \{/, 'the account dot reads its colour');
like($css, qr/\.budget_row > td:first-child \{ box-shadow: inset 3px 0 0 var\(--budget-colour/,
	'the ledger row accent uses the app colour');
like($reconcile, qr/class="accounting_statement"/, 'the reconcile tables use the themed statement class');
like($watch, qr/class="budget_watch_table accounting_statement"/, 'the watch table does too');
like($budget_page, qr/class="budget_view"/, 'the budget page root uses its own layout class');

# --- the help topic describes the audit's UI --------------------------------
like($help, qr/pills to switch between Balances/, 'the help topic names the chart pills');
like($help, qr/Change \(how far the balance moved in the window\)/, 'and the Change column');
like($help, qr/slim accent/, 'and the ledger accent change');

# --- the accounting report windows are pure arithmetic ----------------------
require "$root/lib/JawnOS/Manager/Part19.pm";
{
	no warnings 'redefine';
	my (@moves_calls, @journal_calls, @balance_calls);
	local *Manager::accounting_moves = sub {
		my ($accounts, $from, $to) = @_;
		push @moves_calls, [$from, $to];
		return [];
	};
	local *Manager::accounting_journal_maybe_rebuild = sub { return 1 };
	local *subs::accounting_journal_maybe_rebuild = sub { return 1 };
	local *Manager::accounting_journal_report = sub {
		my ($accounts, $from, $to, $pfrom, $pto) = @_;
		push @journal_calls, [$from, $to, $pfrom, $pto];
		return {
			income => [], cogs => [], expense => [],
			income_total => 10, cogs_total => 2, expense_total => 3,
			prior_income_total => 4, prior_cogs_total => 1, prior_expense_total => 1,
			tax_in => 0, tax_out => 0,
			assets => [], liabilities => [],
			assets_total => 0, liabilities_total => 0,
			receivables_balance => 0
		};
	};
	local *Manager::accounting_receivables = sub {
		return { rows => [], total => 0, count => 0, buckets => {} };
	};
	local *Manager::bank_ledger_balance = sub {
		my ($account, $at) = @_;
		push @balance_calls, $at;
		return $at == 1999 ? 120 : 0;
	};
	my $result = Manager::accounting_reports({ accounts => ['chequing'], from => 1000, to => 1999 });
	is_deeply(\@moves_calls, [[1000, 1999], [0, 999]],
		'current and prior move windows are adjacent, not overlapping');
	is_deeply(\@journal_calls, [[1000, 1999, 0, 999]],
		'the accrual journal reads the same two windows');
	is_deeply(\@balance_calls, [999, 1999, -1],
		'opening is read before the window, and prior opening before the prior window');
	is($result->{'gross_profit'}, 8, 'gross profit is income less cost of goods sold');
	is($result->{'net_income'}, 5, 'net income subtracts cogs and expenses');
	is($result->{'prior_net_income'}, 2, 'the prior period has its own net income');
	is($result->{'activity'}->[0]->{'adjustment'}, 120,
		'an inventory anchor is reported as the adjustment that makes activity tie to closing');
	is($result->{'activity_totals'}->{'adjustment'}, 120,
		'and the activity total carries the same adjustment');
	is($result->{'equity'}, 0, 'equity is assets less liabilities');
}

# --- the account activity window reads at the requested instant ------------
# A budget with no saved time_when and a caller that omits timestamp must still
# get a window ending now; before the fix the route passed a missing period and
# instant to father_time and every account balance came back 0.00.
require 'JawnOS/Controller/manager_budget.pm';
{
	package FakeBudgetBalanceController;
	sub new { my ($class, $params) = @_; return bless { params => $params || {}, out => undef }, $class }
	sub param { my ($s, $k) = @_; return $s->{'params'}{$k} }
	sub render { my ($s, %how) = @_; $s->{'out'} = $how{'json'}; return }
	sub render_to_string { return '' }
	package main;

	package FakeBudgetBalanceRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class }
	sub hashes { return $_[0]->{'rows'} }
	package main;

	my $NOW = 1797725779391;
	my @windows;
	no warnings 'redefine';
	local *subs::rightNow = sub { return $NOW };
	local *subs::db_query = sub { return FakeBudgetBalanceRows->new([]) };
	local *subs::settings_grabber = sub { return { display => 'account_activity' } };
	local *Manager::father_time = sub { return &subs::father_time(@_) };
	local *Manager::accounting_reports = sub {
		my ($args) = @_;
		push @windows, [ $args->{'from'}, $args->{'to'} ];
		return { activity => [] };
	};
	local *Manager::window_maker = sub { return '' };

	my $c = FakeBudgetBalanceController->new({
		display => 'account_activity', accounts => '["all"]', timestamp => $NOW,
	});
	Manager::action_21514($c);
	is(scalar @windows, 1, 'the activity report is read once');
	is($windows[0][0], $NOW - 3600000, 'with no saved time_when the window starts an hour back');
	is($windows[0][1], $NOW - 1, 'and ends at the requested instant');

	@windows = ();
	$c = FakeBudgetBalanceController->new({ display => 'account_activity', accounts => '["all"]' });
	Manager::action_21514($c);
	is($windows[0][0], $NOW - 3600000, 'a caller that omits timestamp still gets a real window');
	is($windows[0][1], $NOW - 1, 'ending now');
}

done_testing();
