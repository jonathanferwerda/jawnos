# tests-for: public/js/manager/transaction.js public/js/manager/transaction/01_record_crypto.js templates/apps/transaction/refund.html.ep perl/gb/06_movements_and_inputs.pl lib/JawnOS/Controller/manager_transaction2.pm lib/JawnOS/Controller/manager_transaction.pm lib/JawnOS/Domain/Generate.pm lib/JawnOS/Controller/manager_budget.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Accounting.pm lib/JawnOS/Manager/Part19.pm database/schema.sql templates/budget/statement.html.ep perl/help/topics_functions.pl
# covers:    A refund is its own transaction type. It points at the original
#            (refund_of), works for an expense (money back in) or an income
#            (money back out), is entered positive, recommends the original's
#            account and category with overrides, and stays its own budget line.
#            The appointment keeps positive figures; the warehouse ledger row
#            carries the direction so balances are right.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $js     = js_source('public/js/manager/transaction.js');
my $part   = read_file("$root/public/js/manager/transaction/01_record_crypto.js");
my $form   = template_source('apps/transaction/refund');
my $expense = template_source('apps/transaction/expense');
my $gb     = read_file("$root/perl/gb/06_movements_and_inputs.pl");
my $save   = read_file("$root/lib/JawnOS/Controller/manager_transaction2.pm");
my $find   = read_file("$root/lib/JawnOS/Controller/manager_transaction.pm");
my $mirror = read_file("$root/lib/JawnOS/Domain/Generate.pm");
my $budget = read_file("$root/lib/JawnOS/Controller/manager_budget.pm");
my $statement = template_source('budget/statement');
my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
my $schema = read_file("$root/database/schema.sql");
my $accounting = read_file("$root/lib/JawnOS/Domain/Accounting.pm");
my $reports = read_file("$root/lib/JawnOS/Manager/Part19.pm");
my $help   = help_source();

# --- the type exists, and the form is part of the transaction page ----------
like($gb, qr/\brefund\s*=>\s*\{\}/, 'refund is a transaction type');
like($expense, qr/class="purchase_input amount"/, 'the expense line still supplies the money fields');
like($form, qr/class="refund_find"/, 'the refund form has a whole-house search field');
like($form, qr/class="refund_of"/, 'and the original-transaction picker');
like($form, qr/class="refund_category"/, 'and a category override');
like($form, qr/class="refund_direction"/, 'and the direction the ledger needs');
like($form, qr/include 'apps\/transaction\/expense'/, 'and reuses the expense line for its figures');
like($form, qr/subs::appointment_names\(\)/, 'the category list is the whole house');

# --- the search route -------------------------------------------------------
like(read_file("$root/lib/JawnOS/Routes/manager_transaction.pm"),
	qr{/manager/transaction/refund_find.*action_16975}, 'the whole-house search route is registered');
like($find, qr/sub action_16975/, 'and its action exists');
like($find, qr/movement in \('expense','income'\)/, 'the search covers both directions');
like($find, qr/direction => \(\$row->\{'movement'\} eq 'expense' \? 'in' : 'out'\)/,
	'and labels the direction');

# --- the save path ----------------------------------------------------------
like($save, qr/elsif \(\$movement eq 'refund'\)/, 'the save route has a refund branch');
like($save, qr/select \* from appointments where uuid=\? and type='transaction'/, 'it loads the original');
like($save, qr/A refund cannot itself be refunded/, 'and refuses refunding a refund');
like($save, qr/my \$direction = \$original_movement eq 'expense' \? 'in' : 'out'/, 'direction comes from the original');
like($save, qr/refund_of\s*=>\s*\$refund_of/, 'the original uuid is stored');
like($save, qr/refund_direction\s*=>\s*\$direction/, 'and the direction is stored');
like($save, qr/abs\(&subs::numeric_formatter\(\$total\)\)/, 'the appointment keeps positive figures');
like($save, qr/refund_category/, 'the category override is read');

# --- the ledger sign --------------------------------------------------------
like($mirror, qr/refund_direction.*eq 'out'/, 'the mirror sees the direction');
like($mirror, qr/\$money\{\$f\} = \$money\{\$f\} \* -1/, 'an income refund is negated on the ledger');

# --- the budget owns a refund line ------------------------------------------
like($budget, qr/\brefund\s*=>\s*\[\]/, 'the budget tally has a refund bucket');
like($budget, qr/elsif \(\$t->\{'movement'\} eq 'refund'\)/, 'and a refund branch');
like($statement, qr/qw\/income expense refund transfer payment/, 'the statement shows refunds and bill payments as their own lines');

# --- the accrual statements net refunds -------------------------------------
like($accounting, qr/elsif \(\$movement eq 'refund'\)/, 'the journal posts a refund');
like($accounting, qr/\[\$code,\$total,0\],\[&accounting_app_account\(\$app,'expense'\),0,\$cost\]/,
	'an expense refund credits the expense account');
like($accounting, qr/\[&accounting_app_account\(\$app,'income'\),\$revenue,0\],\[\$code,0,\$owed\]/,
	'an income refund debits the income account');
like($reports, qr/eq 'refund'\) \{ if \(\$total >= 0\) \{ \$op_in/, 'the cash flow counts refunds');

# --- the schema -------------------------------------------------------------
like($schema, qr/refund_of VARCHAR\(255\).*refund_direction VARCHAR\(10\)/,
	'a fresh database carries the refund columns');
like($migrations, qr/alter table appointments add column refund_of/, 'and a migration adds refund_of');
like($migrations, qr/alter table appointments add column refund_direction/, 'and refund_direction');

# --- the front end ----------------------------------------------------------
like($js, qr/function transactionRefundFind/, 'the form searches for the original');
like($js, qr/\$\(document\)\.on\('input', '\.refund_find'/, 'typing searches the house');
like($js, qr/\$\(document\)\.on\('change', '\.refund_of'/, 'choosing the original fills the line');
like($js, qr/purchaseConfigPaint\(tax_button, option\.attr\('data-has-tax'\) == 'on'\)/,
	'and restores the inclusive flag');
like($part, qr/transactionRefundFind\(refund_line/, 'the form lists recent originals when it opens');
like($part, qr/refund_of: iq\.find\('\.refund_of'\)\.val\(\)/, 'Save sends the original');
like($part, qr/refund_category: iq\.find\('\.refund_category'\)\.val\(\)/, 'and the category override');
like($js, qr/storage\[movement\]\['totals'\]\['refund_of'\]/, 'the draft keeps the original');
like($js, qr/refund_saved/, 'and restores it after a reload');
like($js, qr/totals\['refund_category'\]/, 'and the chosen category');
like($form, qr/\.tx_refund_body \.plusminus \{ display: none; \}/, 'the refund form hides the legacy sign flip');

# --- the guide --------------------------------------------------------------
like($help, qr/Choose Refund from Type/, 'the transactions topic explains the refund type');
like($help, qr/Refunding an expense credits the account/, 'and the expense direction');
like($help, qr/refunding income debits the account/, 'and the income direction');

done_testing();
