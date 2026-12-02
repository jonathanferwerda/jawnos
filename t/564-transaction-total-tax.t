# tests-for: public/js/manager/transaction.js templates/apps/transaction/expense.html.ep perl/help/topics_functions.pl
# covers:    Adding an expense in the order a person actually works - type the
#            Total, then pick the tax code - used to lose the tax: the total was
#            read while no rate was known (tax 0), and choosing HST afterwards
#            recomputed from the Amount and moved the total the person typed.
#            The line now remembers which figure it is anchored on, so a typed
#            Total stays the figure paid and the tax is taken out of it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use RepoSource;

my $js   = js_source('public/js/manager/transaction.js');
my $part = read_file("$FindBin::Bin/../public/js/manager/transaction/01_record_crypto.js");
my $help = help_source();

# --- the line remembers which figure the person typed ----------------------
like($js, qr/iq\.attr\('tax_anchor', 'total'\)/, 'a typed Total anchors the line on the total');
like($js, qr/iq\.attr\('tax_anchor', 'amount'\)/, 'a typed Amount anchors it on the amount');
like($js, qr/if \(iq\.attr\('tax_anchor'\) == 'total'\) \{/, 'a tax selection reads the anchor');
like($js, qr/transactionTaxExclusive\(iq\);\s+inclusive = false;/,
	'a total-anchored line stops reading its amount as gross');
like($js, qr/figures = transactionTaxOnSelection\(iq\.attr\('tax_anchor'\), amount, tax, total, rate, inclusive, aux\);/,
	'the tax selection is settled by the helper, not by the amount alone');

# --- the arithmetic is one testable function -------------------------------
my ($apply)      = $js =~ /(function transactionTaxApply\(amount, rate, inclusive, aux\) \{.*?\n\})/s;
my ($from_total) = $js =~ /(function transactionTaxFromTotal\(total, rate, aux\) \{.*?\n\})/s;
my ($selection)  = $js =~ /(function transactionTaxOnSelection\(anchor, amount, tax, total, rate, inclusive, aux\) \{.*?\n\})/s;
my ($from_tax)   = $js =~ /(function transactionTaxFromTax\(anchor, amount, tax, total, inclusive, aux\) \{.*?\n\})/s;
my ($receipt_amt) = $js =~ /(function transactionTaxReceiptAmount\(total, amount, aux\) \{.*?\n\})/s;
ok($apply,      'the amount-to-tax helper is one function');
ok($from_total, 'the total-to-amount helper is one function');
ok($selection,  'the selection helper is one function');
ok($from_tax,   'the hand-typed-tax helper is one function');
ok($receipt_amt, 'the receipt amount helper is one function');

# --- the guide says the total keeps its tax --------------------------------
like($help, qr/A total you typed is the figure paid, so picking its tax after it takes the tax out of the total/,
	'the transactions topic explains the total-then-tax order');

# --- a keypad-typed figure settles even without a native change -------------
# The on-screen keypad writes .value directly and fires only input, so `change`
# never comes; the total was saved beside a stale amount and tax until blur and
# Save learned to settle it too.
like($js, qr/function transactionTaxSettle\(e\)/, 'the line math is one settle function');
like($js, qr/transactionTaxSettle\(e\);/, 'the change handler runs the settle');
like($js, qr/\$\(document\)\.on\('blur', '\.purchase_details \.purchase_input'/,
	'a blurred money field settles');
like($js, qr/if \(e\.attr\('settle_dirty'\) != '1'\) \{ return; \}/,
	'only a field the keypad actually changed settles on blur');
like($js, qr/if \(e\.hasClass\('total'\)\) \{ figure = 'total'; line\.attr\('tax_anchor', 'total'\); \}/,
	'typing a total records the total anchor before the change commits');
like($part, qr/attr\('settle_dirty'\) == '1'/, 'Save commits a figure the keypad wrote');
like($part, qr/transactionTaxSettle\(field\);/, 'by running the same settle the change event does');

# --- a hand-typed tax uses the figure set last as its base ------------------
like($js, qr/else if \(e\.hasClass\('tax'\)\) \{ figure = 'tax'; \}/,
	'typing a tax leaves the amount-or-total anchor in place');
like($js, qr/figures = transactionTaxFromTax\(iq\.attr\('tax_anchor'\), amount, tax, total, inclusive, aux\);/,
	'a hand-typed tax is settled against the line anchor');
like($js, qr/return \{ amount: total - aux - \(inclusive \? 0 : tax\), tax: tax, total: total \};/,
	'a total-anchored line keeps the total and derives the amount');
like($js, qr/return \{ amount: amount, tax: tax, total: amount \+ aux \+ \(inclusive \? 0 : tax\) \};/,
	'an amount-anchored line keeps the amount and rebuilds the total');
like($js, qr/if \(\$\.trim\(block\.find\('\.total'\)\.val\(\) \|\| ''\) !== ''\) \{ block\.attr\('tax_anchor', 'total'\); \}/,
	'a restored line - a receipt or an old draft - anchors on its total');

# --- a receipt keeps its printed total, whatever was edited last ------------
like($js, qr/function transactionTaxReceipt\(line\)/,
	'a line knows whether it came from a receipt');
like($js, qr/if \(transactionTaxReceipt\(iq\) && !inclusive\)/,
	'an exclusive receipt amount is measured against the printed total');
like($js, qr/if \(!receipt\) \{ line\.attr\('tax_anchor', 'amount'\); \}/,
	'a receipt amount edit does not move the anchor off the total');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;

SKIP: {
	skip 'node is needed to play the add-a-transaction sequence', 12
		unless $apply && $from_total && $selection && $from_tax && $receipt_amt && $node && -x $node;

	my $harness = <<'JS';
function num(v) { return Number(v); }
__APPLY__
__FROM_TOTAL__
__SELECTION__
__FROM_TAX__
__RECEIPT_AMOUNT__

function r2(n) { return Math.round(n * 100) / 100; }
function line(anchor, amount, tax, total, rate, aux) {
	var f = transactionTaxOnSelection(anchor, num(amount), num(tax), num(total), rate, false, aux);
	return [ r2(f.amount), r2(f.tax), r2(f.total) ].join(',');
}
function taxline(anchor, amount, tax, total, inclusive, aux) {
	var f = transactionTaxFromTax(anchor, num(amount), num(tax), num(total), inclusive, aux);
	return [ r2(f.amount), r2(f.tax), r2(f.total) ].join(',');
}
function receiptline(total, amount, aux) {
	var f = transactionTaxReceiptAmount(num(total), num(amount), aux);
	return [ r2(f.amount), r2(f.tax), r2(f.total) ].join(',');
}
var out = [];
out.push('total_then_hst='  + line('total',  '0',       '0', '-101.68', 1,    0));
out.push('after_hst='      + line('total',  '-101.68', '0', '-101.68', 1.13, 0));
out.push('hst_then_total=' + line('total',  '0',       '0', '-101.68', 1.13, 0));
out.push('amount_then_hst=' + line('amount', '-89.98',  '0', '-89.98',  1.13, 0));
out.push('no_rate='        + line('total',  '0',       '0', '-56.49',  1,    0));
out.push('server_total='   + line('total',  '0',       '0', '-42.19',  1.13, 0));
out.push('tax_amount_base=' + taxline('amount', '-42.19', '-4.85', '-42.19', false, 0));
out.push('tax_total_base='  + taxline('total',  '-65.27', '-4.85', '-42.19', false, 0));
out.push('tax_amount_incl=' + taxline('amount', '-42.19', '-4.85', '-42.19', true,  0));
out.push('receipt_amount='    + receiptline('-42.19', '-40.00', 0));
out.push('receipt_amount_aux=' + receiptline('-42.19', '-40.00', -1.00));
out.push('receipt_amount_over=' + receiptline('-42.19', '-45.00', 0));
console.log(out.join('\n'));
JS
	$harness =~ s/__APPLY__/$apply/;
	$harness =~ s/__FROM_TOTAL__/$from_total/;
	$harness =~ s/__SELECTION__/$selection/;
	$harness =~ s/__FROM_TAX__/$from_tax/;
	$harness =~ s/__RECEIPT_AMOUNT__/$receipt_amt/;
	my $dir = tempdir(CLEANUP => 1);
	write_file("$dir/flow.js", $harness);
	my %got = map { /^([\w_]+)=(.*)$/ ? ($1 => $2) : () } `$node $dir/flow.js 2>&1`;
	is($got{'total_then_hst'},  '-101.68,0,-101.68',   'a total typed before a tax leaves amount=total, tax=0');
	is($got{'after_hst'},       '-89.98,-11.7,-101.68', 'picking HST afterwards takes the tax out of the typed total');
	is($got{'hst_then_total'},  '-89.98,-11.7,-101.68', 'picking HST first and typing the total gives the same line');
	is($got{'amount_then_hst'}, '-89.98,-11.7,-101.68', 'typing the amount then HST still adds the tax to the total');
	is($got{'no_rate'},         '-56.49,0,-56.49',      'with no tax the amount is the total');
	is($got{'server_total'},    '-37.34,-4.85,-42.19',  'the keypad total -42.19 at 13% settles to -37.34 and -4.85');
	is($got{'tax_amount_base'}, '-42.19,-4.85,-47.04',  'a hand-typed tax with the amount last edited keeps the amount and moves the total');
	is($got{'tax_total_base'},  '-37.34,-4.85,-42.19',  'with the total last edited the total stays and the amount follows');
	is($got{'tax_amount_incl'}, '-42.19,-4.85,-42.19',  'on a gross amount the total is the amount and does not take the tax twice');
	is($got{'receipt_amount'},      '-40,-2.19,-42.19',  'a receipt amount correction leaves the printed total and takes tax out');
	is($got{'receipt_amount_aux'},  '-40,-1.19,-42.19',  'the receipt correction subtracts the extra charge before the tax');
	is($got{'receipt_amount_over'}, '-45,2.81,-42.19',   'an amount above the receipt total shows a negative tax rather than moving the total');
}

done_testing();
