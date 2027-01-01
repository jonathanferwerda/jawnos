# tests-for: lib/JawnOS/Domain/Budget.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Generate.pm lib/JawnOS/Domain/Pay.pm lib/JawnOS/Manager/Part05.pm lib/JawnOS/Manager/Part07.pm lib/JawnOS/Manager/Part17.pm lib/JawnOS/Manager/Part18.pm lib/JawnOS/Manager/Part19.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Part32.pm lib/JawnOS/Controller/manager_transaction.pm lib/JawnOS/Controller/manager_transaction2.pm lib/JawnOS/Controller/manager_misc12.pm lib/JawnOS/Controller/manager_budget.pm lib/JawnOS/Controller/manager_budget2.pm lib/JawnOS/Controller/manager_store2.pm lib/JawnOS/Controller/manager_misc13.pm public/js/manager/budget.js public/js/manager/websocket/01_message_handler.js perl/help/topics_people.pl
# covers:    An open Accounting window redraws in place the moment a transaction,
#            edit, deletion, reconciliation, payable change or peer sync moves
#            the ledger. The server pushes a budget_changed frame to the tab
#            socket from every write path (recorded transaction, relayed mirror,
#            edit/delete/undo, reconcile, payables, crypto/store payment, sync
#            merge), and budget.js re-reads /manager/budget for each open Budget
#            window while keeping the display and period it was showing.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = "$FindBin::Bin/..";
sub source { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

# --- the server helper sends one tab frame -----------------------------------
{
	package Websocket;
	our @sent;
	sub send { push @sent, [ @_ ]; return 1; }
	package main;
	no warnings 'redefine';
	local *subs::rightNow = sub { return 1798151033578 };
	require JawnOS::Domain::Budget;
	Websocket::send('stale', {});
	@Websocket::sent = ();
	subs::budget_live_push('groceries');
	is(scalar @Websocket::sent, 1, 'budget_live_push sends one frame');
	is($Websocket::sent[0][0], 'tab', 'to the tab socket every page holds');
	is($Websocket::sent[0][1]{'type'}, 'budget_changed', 'the frame names the budget change');
	is($Websocket::sent[0][1]{'app'}, 'groceries', 'and the app whose rows moved');
	is($Websocket::sent[0][1]{'timestamp'}, 1798151033578, 'stamped with the house time');
	@Websocket::sent = ();
	subs::budget_live_push();
	is(scalar @Websocket::sent, 1, 'budget_live_push with no app still sends (sync merge)');
	is($Websocket::sent[0][1]{'app'}, '', 'and names no app');
}

like(source('lib/JawnOS/Domain/Loader.pm'), qr/Domain::Budget' for qw\([^)]*\bbudget_live_push\b/,
	'the domain helper is in the Loader map for every caller');

# --- every ledger-moving path raises the push --------------------------------
like(source('lib/JawnOS/Controller/manager_transaction2.pm'),
	qr/&budget_runner\(\$app\);\s*\n\s*&subs::budget_live_push\(\$app\);/,
	'recording a transaction pushes the Budget change');
my $writer = source('lib/JawnOS/Manager/Part05.pm');
like(source('lib/JawnOS/Manager/Part07.pm'),
	qr/qw\/account project movement amount tax aux total item vendor quantity unit timestamp\//,
	'editing a transaction refreshes its money mirror vendor too');
like($writer, qr/&subs::budget_live_push\(\$app->\{'app'\}\)/,
	'appointment_writer pushes the Budget change');
like($writer, qr/&subs::budget_live_push\(\$app->\{'app'\}\) if \(\(\$app->\{'type'\} \|\| ''\) eq 'transaction'\);/,
	'including a mirrored transaction relayed from another machine');
like(source('lib/JawnOS/Controller/manager_misc12.pm'),
	qr/&budget_runner\(\$app\);\s*\n\s*&subs::budget_live_push\(\$app\);\s*\n\s*&padlock_time_extender/,
	'editing an appointment or transaction pushes the Budget change');
like(source('lib/JawnOS/Controller/manager_misc12.pm'),
	qr/&subs::budget_live_push\(\$app\);\s*\n\s*&Websocket::send\('server', \{ console => &Websocket::console_command\('closeButton'/,
	'deleting a whole app pushes the Budget change');
like(source('lib/JawnOS/Manager/Part32.pm'),
	qr/&budget_runner\(\$app\) unless \$forget;\s*\n\s*&subs::budget_live_push\(\$app\);/,
	'deleting a row pushes the Budget change too');
like(source('lib/JawnOS/Manager/Part29.pm'),
	qr/sub guide_refresh_app\(.*?\n.*?&subs::budget_live_push\(\$app\);/s,
	'undo and Guide promote redraw Budget');
like(source('lib/JawnOS/Manager/Part17.pm'),
	qr/&Websocket::send\('tab', \{ console => &Websocket::console_command\('calculator'\) \}\);\s*\n\s*&subs::budget_live_push\(\);/,
	'a sync merge from a remote machine pushes the Budget change');
like(source('lib/JawnOS/Manager/Part07.pm'),
	qr/&subs::db_update\('warehouse', \\%m, \{ kind => 'money', uuid => \$uuid \}\);\s*\n\s*&subs::accounting_journal_maybe_rebuild\(\);\s*\n\s*&subs::budget_live_push\(\$app\);/,
	'an edited money row pushes the Budget change');
my $part18 = source('lib/JawnOS/Manager/Part18.pm');
like($part18, qr/&subs::budget_live_push\([^)]*\);\s*\n\s*return \{ recorded => \$recorded/,
	'reconciling a statement pushes the Budget change');
like($part18, qr/&subs::budget_live_push\(\$payload->\{[^}]*\} \|\| ''\)/,
	'a companion mark, update or move pushes the Budget change');
like(source('lib/JawnOS/Domain/Generate.pm'),
	qr/&subs::db_update\('warehouse', \{ app => \$app \}, \{ kind => 'money', uuid => \$row->\{'uuid'\} \}\)/,
	'the ledger mirror remains the shared money writer');

# --- Budget app routes and payables -----------------------------------------
my $budget_ctrl = source('lib/JawnOS/Controller/manager_budget.pm');
like($budget_ctrl, qr/&subs::budget_live_push\('budget'\) if scalar keys %\{\$new_settings\};/,
	'a Budget setting change pushes the Budget change');
like($budget_ctrl, qr/&subs::setting_setter\(\{ app => \$app, setting => 'budget', value => \$existing_budgets \}\);\s*\n\s*&subs::budget_live_push\(\$app\);/,
	'editing a budget goal pushes the Budget change');
like(source('lib/JawnOS/Controller/manager_transaction.pm'),
	qr/&subs::db_update\('appointments', \{ status => \$status \}, \{ app => \$app, uuid => \$appt_uuid \}\);\s*\n\s*&subs::budget_live_push\(\$app\);/,
	'a transaction or invoice status change pushes the Budget change');
my $budget2 = source('lib/JawnOS/Controller/manager_budget2.pm');
my $payable_pushes = () = $budget2 =~ /&subs::budget_live_push\(/g;
cmp_ok($payable_pushes, '>=', 8, "payables add, pay, settle, delete and schedules push ($payable_pushes)");
my $part19 = source('lib/JawnOS/Manager/Part19.pm');
like($part19, qr/&subs::budget_live_push\('accounts_payable'\) if \$made;/,
	'a schedule that raises bills pushes the Budget change');
like($part19, qr/&subs::budget_live_push\(''\) if \$made;/,
	'notifications that book a bill push the Budget change');
like(source('lib/JawnOS/Controller/manager_misc13.pm'),
	qr/&budget_runner\(\$app\) if defined \$budget && \$budget =~ \/\[0-9\]\/;\s*\n\s*&subs::budget_live_push\(\$app\);/,
	'a budget lock change pushes the Budget change');
like(source('lib/JawnOS/Controller/manager_store2.pm'),
	qr/&warehouse_money_mirror\(\$tx\);\s*\n\s*&subs::budget_live_push\(\$app\);/,
	'a crypto invoice payment pushes the Budget change');
like(source('lib/JawnOS/Domain/Pay.pm'),
	qr/&warehouse_money_mirror\(\$tx\);\s*\n\s*&budget_live_push\(\$inv->\{'app'\} \|\| ''\);/,
	'a pay provider payment pushes the Budget change');

# --- the browser redraws every open Budget window in place -------------------
my $handler = source('public/js/manager/websocket/01_message_handler.js');
like($handler, qr/data\['type'\] == 'budget_changed'/,
	'the socket dispatcher handles the budget_changed frame');
like($handler, qr/data\['type'\] == 'budget_changed'[\s\S]{0,300}budgetLiveRefresh/,
	'by asking the Budget app to refresh');
my $budget_js = source('public/js/manager/budget.js');
like($budget_js, qr/function budgetLiveRefresh\(\)/,
	'Budget defines the live refresh');
like($budget_js, qr/budgetInit\(null, this, \{ live: true \}\);/,
	'redrawing each open Budget window in place');
like($budget_js, qr/\(opts\.live && sourceState\) \? sourceState\.period : null/,
	'a live redraw keeps the period the chart click opened');
like($budget_js, qr/\(opts\.live && sourceState\) \? sourceState\.display : null/,
	'and the display it switched to');
like($budget_js, qr/st\.renderedAt = Date\.now\(\);/,
	'a window just rendered is not fetched twice');
like($budget_js, qr/windowMaker\(response\.html, null, source\.length \? source : null\);/,
	'and the redraw still lands in the named window');

# --- the help topic tells the reader ----------------------------------------
like(source('perl/help/topics_people.pl'),
	qr/An open Accounting window refreshes itself when a transaction is recorded, edited, deleted or reconciled/,
	'the help topic says an open Accounting window follows the ledger live');

done_testing();
