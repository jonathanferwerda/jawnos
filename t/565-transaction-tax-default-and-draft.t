# tests-for: public/js/manager/transaction.js public/js/manager/transaction/01_record_crypto.js public/js/manager/market.js public/js/universal/02_settings_ajax_hidden.js templates/apps/app_details.html.ep templates/apps/transaction/expense.html.ep templates/apps/transaction/income.html.ep lib/JawnOS/Domain/Tax.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_transaction2.pm perl/help/topics_functions.pl
# covers:    A transaction draft lives in the app's settings (so the house syncs
#            it) instead of one browser's localStorage, and a new line defaults
#            to tax on: the item's remembered taxes, then the vendor's, then the
#            app's, then the catalog defaults, unless one of them remembers an
#            explicit off.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use JawnOSTest;
use RepoSource;

my $root    = repo_root();
my $js      = js_source('public/js/manager/transaction.js');
my $part    = read_file("$root/public/js/manager/transaction/01_record_crypto.js");
my $market  = read_file("$root/public/js/manager/market.js");
my $details = template_source('apps/app_details');
my $expense = template_source('apps/transaction/expense');
my $income  = template_source('apps/transaction/income');
my $save    = read_file("$root/lib/JawnOS/Controller/manager_transaction2.pm");
my $help    = help_source();
my $universal = read_file("$root/public/js/universal/02_settings_ajax_hidden.js");

# --- the draft is a synced setting, not localStorage -----------------------
unlike($js, qr/localStorage\.setItem\('transactionSaver_/, 'the draft is no longer written to localStorage');
like($js,   qr/settingSetter\(\{ app: app, setting: 'transaction_draft'/, 'the draft is written as an app setting');
like($js,   qr/settingDeleter\(\{ app: app, setting: 'transaction_draft'/, 'and cleared as one');
like($js,   qr/function transactionDraftSeed/, 'a seed helper carries a receipt or history draft into the store');
like($js,   qr/appt\.find\('\.transaction_draft'\)\.val\(\)/, 'the retriever reads the draft the page carries');
like($details, qr/class="transaction_draft"[^\n]*value="<%= \$appts->\{\$a\}->\{'setting'\}->\{'transaction_draft'\} %>"/,
	'the app details carries the stored draft into the page');
like($part,   qr/transactionDraftSeed\(app, response\.data\)/, 'a retrieved history seeds the store');
like($market, qr/transactionDraftSeed\(app, stored\)/, 'a market checkout seeds the store');
like($universal, qr/delete settingSetterSent\[key\]/, 'a delete forgets the remembered write so an identical draft can return');

# --- the tax default resolver is mapped and behaves ------------------------
ok(subs::provides('tax_line_default_codes'), 'tax_line_default_codes is mapped through the domain loader');

{
	my %settings = (
		'stlth'         => { tax_codes => encode_json(['HST_ON']) },
		'stlth_off'     => { tax_codes => '[]' },
		'dairy_mart'    => { tax_codes => encode_json(['GST']) },
		'vape'          => { tax_codes => encode_json(['PST']) },
		'exempt_vendor' => { tax_exempt => 'on' },
	);
	local *subs::settings_grabber = sub {
		my ($p) = @_;
		my $a = $p->{'app'};
		return { app => $a, %{ $settings{$a} || {} } };
	};
	local *subs::unformat_name = sub {
		my $n = shift;
		$n = lc $n;
		$n =~ s/\s+/_/g;
		return $n;
	};
	my $catalog = [
		{ code => 'HST_ON', name => 'HST', rate => 13, default => 1 },
		{ code => 'GST',    name => 'GST', rate => 5 },
	];
	is_deeply(subs::tax_line_default_codes({ item => 'Stlth', vendor => 'Dairy Mart', app => 'vape', catalog => $catalog }),
		[ 'HST_ON' ], 'the item wins over the vendor and the app');
	is_deeply(subs::tax_line_default_codes({ item => '', vendor => 'Dairy Mart', app => 'vape', catalog => $catalog }),
		[ 'GST' ], 'the vendor is next');
	is_deeply(subs::tax_line_default_codes({ item => 'Unknown', vendor => '', app => 'vape', catalog => $catalog }),
		[ 'PST' ], 'then the app');
	is_deeply(subs::tax_line_default_codes({ item => 'Stlth Off', vendor => 'Dairy Mart', app => 'vape', catalog => $catalog }),
		[], 'an explicit empty choice is tax off');
	is_deeply(subs::tax_line_default_codes({ item => '', vendor => '', app => 'unknown_app', catalog => $catalog }),
		[ 'HST_ON' ], 'with nothing remembered the catalog default is tax on');
	is_deeply(subs::tax_line_default_codes({ item => '', vendor => 'Exempt Vendor', app => 'vape', catalog => $catalog }),
		[], 'a tax-exempt scope is off');
}

# --- the form and the save route use the resolver --------------------------
like($expense, qr/subs::tax_line_default_codes\(\{/, 'the expense form asks the resolver');
like($income,  qr/subs::tax_line_default_codes\(\{/, 'the income form asks the resolver');
like($save,    qr/setting => 'tax_codes'/, 'the save route remembers the choice');
like($save,    qr/unless \(scalar \@targets\)/, 'and picks the most specific scope');
like($save,    qr/my \$vendor_name = \$line->\{'vendor'\} \|\| \$vendor;/, 'falling back to the vendor');
like($save,    qr/push \@targets, \$app if !scalar \@targets/, 'then the app');

# --- the guide says how the default is chosen ------------------------------
like($help, qr/A new line starts with the tax the item was last saved with, then the vendor/,
	'the transactions topic explains the tax default');

done_testing();
