# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Controller/manager_transaction2.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Guide.pm perl/help.pl perl/help/topics_functions.pl perl/help/topics_people.pl perl/gb/app_actions.jawncode
# covers:    A ledger write asked in words ("I sold a tablet for $275",
#           "make a transaction ... income") is read as an intent and keeps the
#           Accounting actions in the prompt even when another app (Music) is
#           the window in front. The transaction topic names the budget app, the
#           record_spend action carries income/expense/transfer, and a read
#           ("how much did I spend") is not a write. The Guide's honesty pass
#           refuses a prose claim, a write verb carrying only the claim, and any
#           claim made after the run's own last step failed, while a truthful
#           failure line and a create with its fields are left alone.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json);
use JawnOSTest;
require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require(root() . '/lib/JawnOS/Controller/manager_help.pm');
require 'JawnOS/Manager/Part29.pm';
# A stub installed below must survive a later lazy load: saving the turn's
# memory can reach random_string_creator, which loads Calendar and would
# redefine render_in_subprocess after the local was set.
subs::preload('render_in_subprocess');

# ---------------------------------------------------------------- the intent
{
	ok(help::ledger_write_intent(q{i sold a tablet to a facebook marketplace user for $275, there was no tax on it}),
		'a sale with an amount is a ledger write');
	ok(help::ledger_write_intent(q{make a transaction for tablet for $275, income, facebook marketplace vendor, no tax, paid}),
		'a transaction with income and an amount is a ledger write');
	ok(help::ledger_write_intent(q{record a $12 expense at the hardware store}),
		'an expense with an amount is a ledger write');
	ok(help::ledger_write_intent(q{make a transaction for the tablet}),
		'a named transaction is a write even without an amount');
	ok(!help::ledger_write_intent(q{how much did I spend this week}),
		'a read question is not a write');
	ok(!help::ledger_write_intent(q{what bills are due}),
		'a bills-due read is not a write');
	ok(!help::ledger_write_intent(q{play music}),
		'an unrelated command is not a write');
	ok(!subs::guide_turn_action_rule({ question =>
		q{i had a transaction about 24h ago, income for a tablet that was $270 cash} }),
		'the learned balance rule declines a ledger write');
}

# ---------------------------------------------------------------- the plan
# The model cannot fill record_spend's two required values (account and
# category) from the sentence, so the clear shapes become a finished action
# here. A read, a transfer and a tax figure the plan cannot compute stay with
# the model.
{
	my %opts = ( accounts => [ 'cash', 'koho' ], known_apps => { tablet => 1, hardware => 1 } );

	my $sale = help::ledger_intent_plan(
		q{i sold a tablet to a facebook marketplace user for $275, there was no tax on it}, \%opts);
	ok(ref $sale eq 'HASH', 'a spoken sale is a plan');
	is($sale->{'action'}, 'app', 'the plan is an app action');
	is($sale->{'app'}, 'budget', 'the plan uses Accounting');
	is($sale->{'do'}, 'record_spend', 'the plan records a transaction');
	is($sale->{'params'}{'movement'}, 'income', 'a sale is income');
	is($sale->{'params'}{'total'}, '275.00', 'the total is the sale price, positive');
	is($sale->{'params'}{'amount'}, '275.00',
		'the pre-tax amount rides beside the total (record_spend declares amount)');
	my $sale_tx = eval { Mojo::JSON::decode_json($sale->{'params'}{'transactions'} // '') };
	is($sale_tx->{'income'}{'line0'}{'item'}, 'tablet', 'one per-item line rides along');
	is($sale_tx->{'income'}{'line0'}{'record_item'}, 'on',
		'with record_item on, so the route logs its own sale appointment');
	is($sale_tx->{'income'}{'totals'}{'amount'}, '275.00', 'and the line totals carry the amount');
	is($sale->{'params'}{'record_vendor'}, 'on', 'a named vendor is recorded the same way');
	my $record_entry = help::app_action_find('budget', 'record_spend');
	ok($record_entry, 'record_spend is a declared action');
	my %declared = map { $_ => 1 } keys %{ $record_entry->{'params'} || {} };
	is_deeply([ grep { !$declared{$_} } sort keys %{ $sale->{'params'} } ], [],
		'every plan param is a declared record_spend slot, so app_action_execute accepts the plan');
	is($sale->{'params'}{'account'}, 'cash', 'no account named, so cash');
	is($sale->{'params'}{'item'}, 'tablet', 'the item is the tablet');
	is($sale->{'params'}{'vendor'}, 'facebook marketplace', 'the vendor is named');
	is($sale->{'params'}{'app'}, 'tablet', 'a known app for the item is the category');
	is($sale->{'params'}{'has_tax'}, 'off', 'no tax is recorded as off');

	my $expense = help::ledger_intent_plan(q{record a $12 expense at the hardware store}, \%opts);
	ok(ref $expense eq 'HASH', 'a spoken expense is a plan');
	is($expense->{'params'}{'movement'}, 'expense', 'it is an expense');
	is($expense->{'params'}{'total'}, '-12.00', 'an expense is written negative');
	is($expense->{'params'}{'account'}, 'cash', 'the default account is cash');
	is($expense->{'params'}{'vendor'}, 'hardware store', 'the store is the vendor');
	is($expense->{'params'}{'app'}, 'hardware', 'the first known word of the vendor is the category');

	my $dated = help::ledger_intent_plan(
		q{i had a transaction about 24h ago, income for a tablet that was $270 cash, no tax, from a facebook marketplace buyer}, \%opts);
	ok(ref $dated eq 'HASH', 'a past transaction is a plan');
	is($dated->{'params'}{'account'}, 'cash', 'a named account wins');
	is($dated->{'params'}{'total'}, '270.00', 'its amount is recorded');
	is($dated->{'params'}{'amount'}, '270.00', 'and its pre-tax amount rides beside the total');
	ok(defined $dated->{'params'}{'timestamp'}, 'its moment is read');
	my $dated_entry = help::app_action_find('budget', 'record_spend');
	ok(ref $dated_entry eq 'HASH' && $dated_entry->{'params'}{'amount'},
		'record_spend declares amount, so the model-shaped action is accepted');
}

# ------------------------------------------------------- a date in the words
# "at 6:45pm on dec 10" is read by the time machine's own readers into
# the timestamp, in either order, and never pollutes item or vendor.
{
	my $now = 1797225600000;    # Mon Dec 14 2026 05:20 UTC
	local *subs::rightNow = sub { $now };
	my %opts = ( accounts => [ 'cash', 'koho' ], known_apps => { tablet => 1, groceries => 1 } );
	my $want = eval { &subs::resolve_when('dec 10 6:45pm', $now) };
	ok(defined $want, 'the time machine reader resolves the date itself');

	my $sale = help::ledger_intent_plan(
		q{i sold a tablet at 6:45pm on dec 10 to a facebook marketplace buyer for $270 cash, there was no tax on it},
		{ %opts, ask_missing => 1 });
	ok(ref $sale eq 'HASH', 'a dated sale is a plan');
	is($sale->{'params'}{'timestamp'}, $want, 'dec 10 at 6:45pm becomes its timestamp');
	is(POSIX::strftime('%Y-%m-%d %H:%M', localtime(int($sale->{'params'}{'timestamp'} / 1000))),
		'2026-12-10 18:45', 'and it is that evening, in the local clock');
	is($sale->{'params'}{'item'}, 'tablet', 'the date phrase is not part of the item');
	is($sale->{'params'}{'vendor'}, 'facebook marketplace', 'nor a vendor');
	is($sale->{'params'}{'movement'}, 'income', 'sold is income');

	my $swapped = help::ledger_intent_plan(
		q{i sold a tablet on dec 10 at 6:45pm for $270 cash to a facebook marketplace buyer, there was no tax on it},
		\%opts);
	is($swapped->{'params'}{'timestamp'}, $want, 'date then time reads the same moment');

	my $yesterday = help::ledger_intent_plan(
		q{i sold a tablet yesterday at 3pm for $270 cash, no tax}, \%opts);
	is($yesterday->{'params'}{'item'}, 'tablet', 'yesterday at 3pm is not part of the item');
	ok(!defined $yesterday->{'params'}{'vendor'}, 'nor is 3pm a vendor');
	is(POSIX::strftime('%Y-%m-%d %H:%M', localtime(int($yesterday->{'params'}{'timestamp'} / 1000))),
		'2026-12-13 15:00', 'yesterday at 3pm lands yesterday afternoon');

	my $friday = help::ledger_intent_plan(
		q{i sold a tablet last friday at noon for $270 cash, no tax}, \%opts);
	ok(defined $friday->{'params'}{'timestamp'} && $friday->{'params'}{'timestamp'} < $now,
		'last friday is in the past');
	is(POSIX::strftime('%Y-%m-%d', localtime(int($friday->{'params'}{'timestamp'} / 1000))),
		'2026-12-11', 'and it is the friday before');

	# the verb's tense picks the occurrence: past reports the most
	# recent such weekday, present and future the coming one
	my $past_friday = help::ledger_intent_plan(
		q{i sold a tablet friday at noon for $270 cash, no tax}, \%opts);
	is(POSIX::strftime('%Y-%m-%d', localtime(int($past_friday->{'params'}{'timestamp'} / 1000))),
		'2026-12-11', 'past tense: friday is the friday just gone');
	my $present_friday = help::ledger_intent_plan(
		q{i sell a tablet friday at noon for $270 cash, no tax}, \%opts);
	ok(ref $present_friday eq 'HASH', 'present tense sell is a ledger write');
	is(POSIX::strftime('%Y-%m-%d', localtime(int($present_friday->{'params'}{'timestamp'} / 1000))),
		'2026-12-18', 'present tense: friday is the coming friday');
	my $future_friday = help::ledger_intent_plan(
		q{i will sell a tablet friday at noon for $270 cash, no tax}, \%opts);
	is(POSIX::strftime('%Y-%m-%d', localtime(int($future_friday->{'params'}{'timestamp'} / 1000))),
		'2026-12-18', 'future tense: friday is the coming friday');

	# a yearless date follows the same rule across the year boundary
	my $past_dec10 = help::ledger_intent_plan(
		q{i sold a tablet on dec 10 for $270 cash, no tax}, \%opts);
	is(POSIX::strftime('%Y-%m-%d', localtime(int($past_dec10->{'params'}{'timestamp'} / 1000))),
		'2026-12-10', 'past tense dec 10 is this year, just gone');
	my $present_dec10 = help::ledger_intent_plan(
		q{i sell a tablet on dec 10 for $270 cash, no tax}, \%opts);
	is(POSIX::strftime('%Y-%m-%d', localtime(int($present_dec10->{'params'}{'timestamp'} / 1000))),
		'2027-12-10', 'present tense dec 10 has passed, so it is next year');
	my $future_dec10 = help::ledger_intent_plan(
		q{i will sell a tablet on dec 10 for $270 cash, no tax}, \%opts);
	is(POSIX::strftime('%Y-%m-%d', localtime(int($future_dec10->{'params'}{'timestamp'} / 1000))),
		'2027-12-10', 'future tense dec 10 is likewise next year');
	my $explicit_year = help::ledger_intent_plan(
		q{i sell a tablet on dec 10 2026 for $270 cash, no tax}, \%opts);
	is(POSIX::strftime('%Y-%m-%d', localtime(int($explicit_year->{'params'}{'timestamp'} / 1000))),
		'2026-12-10', 'an explicit year is never moved by tense');
}

# ------------------------------------------------------- several priced items
# "600g of ground beef for $6.97, 500g of granola for $4.33, and 1l of
# milk for $4.69" books once: expense (bought), total their sum, items
# with measurements kept, category from the preamble. Tax is off when
# the items are remembered tax-off or the words say so; an item with
# remembered tax codes stays with the model.
{
	my %opts = ( accounts => [ 'cash', 'koho' ], known_apps => { groceries => 1 } );
	my $shop = help::ledger_intent_plan(
		q{i bought groceries, 600g of ground beef for $6.97, 500g of granola for $4.33, and 1l of milk for $4.69},
		\%opts);
	ok(ref $shop eq 'HASH', 'a groceries list is a plan');
	is($shop->{'params'}{'movement'}, 'expense', 'bought is an expense');
	is($shop->{'params'}{'total'}, '-15.99', 'the total is the sum of the items, negative');
	is($shop->{'params'}{'item'}, '600g ground beef, 500g granola, 1l milk',
		'each item kept with its measurement');
	is($shop->{'params'}{'app'}, 'groceries', 'the preamble noun is the category');
	is($shop->{'params'}{'has_tax'}, 'off', 'no tax is recorded');
	is($shop->{'params'}{'tax'}, '0', 'and the tax figure is zero');
	is($shop->{'params'}{'amount'}, '-15.99', 'and the pre-tax amount is the full sum');
	my $shop_tx = eval { Mojo::JSON::decode_json($shop->{'params'}{'transactions'} // '') };
	is_deeply(
		[ map { $shop_tx->{'expense'}{$_}{'item'} } sort grep { /^line/ } keys %{ $shop_tx->{'expense'} } ],
		[ 'ground beef', 'granola', 'milk' ],
		'each grocery is its own line, so each gets its own purchase appointment');
	is($shop_tx->{'expense'}{'line0'}{'quantity'}, '600', 'the beef line carries its measurement');
	is($shop_tx->{'expense'}{'line0'}{'unit'}, 'g', 'with its unit');
	is($shop_tx->{'expense'}{'line2'}{'amount'}, '-4.69', 'and its own signed amount');
	is($shop_tx->{'expense'}{'totals'}{'total'}, '-15.99', 'the line totals add to the main total');
	is($shop->{'params'}{'account'}, 'cash', 'cash is the named-or-default account');
	my $record_entry = help::app_action_find('budget', 'record_spend');
	my %declared = map { $_ => 1 } keys %{ $record_entry->{'params'} || {} };
	is_deeply([ grep { !$declared{$_} } sort keys %{ $shop->{'params'} } ], [],
		'every groceries param is a declared record_spend slot');

	my $taxed_shop = help::ledger_intent_plan(
		q{i bought groceries, 600g of ground beef for $6.97, 1l of milk for $4.69},
		{ %opts, item_tax_codes => { ground_beef => [ 'HST' ], milk => [] },
			tax_catalog => [ { code => 'HST', name => 'HST', rate => 13 } ] });
	ok(ref $taxed_shop eq 'HASH', 'an item remembered with tax codes still books, computed');
	is($taxed_shop->{'params'}{'has_tax'}, 'on', 'its tax is switched on');
	is($taxed_shop->{'params'}{'tax'}, '0.80',
		'the tax inside the $6.97 at 13% is $0.80; the tax-off milk adds none');
	is($taxed_shop->{'params'}{'total'}, '-11.66', 'the gross total is unchanged by the tax split');
	ok(!help::ledger_intent_plan(
		q{i bought groceries, 600g of ground beef for $6.97, 1l of milk for $4.69},
		{ %opts, item_tax_codes => { ground_beef => [ 'HST' ], milk => [] },
			tax_catalog => [ { code => 'GST', name => 'GST', rate => 5 } ] }),
		'a remembered code the catalogue cannot price stays with the model');
	ok(help::ledger_intent_plan(
		q{i bought groceries, 600g of ground beef for $6.97, 1l of milk for $4.69},
		{ %opts, item_tax_codes => { ground_beef => [], milk => [] } }),
		'items remembered tax-off (the receipt scanner choice for food) book with no tax');
	ok(!help::ledger_intent_plan(
		q{i bought groceries, 600g of ground beef for $6.97, and $5.00 worth of chips},
		\%opts),
		'a priced segment that does not parse declines rather than booking a partial sum');

	ok(!help::ledger_intent_plan(q{how much did I spend this week}, \%opts), 'a read is not a plan');
	my $taxed_sale = help::ledger_intent_plan(
		q{make a transaction for tablet for $275, income, with 13% tax}, \%opts);
	ok(ref $taxed_sale eq 'HASH', 'an explicit tax rate is computed by the plan');
	is($taxed_sale->{'params'}{'has_tax'}, 'on', 'with the stated tax switched on');
	is($taxed_sale->{'params'}{'tax'}, '31.64', 'the tax inside $275 at 13% is $31.64');
	is($taxed_sale->{'params'}{'total'}, '275.00', 'and the gross total stands');
	is($taxed_sale->{'params'}{'amount'}, '243.36', 'with the pre-tax amount beside it');

	# "before tax" / "plus tax": the spoken figure is the pre-tax
	# amount, so the tax is added on top and the total grows by it
	my $pre_tax_sale = help::ledger_intent_plan(
		q{make a transaction for tablet for $250, income, plus 13% tax}, \%opts);
	ok(ref $pre_tax_sale eq 'HASH', 'plus-tax pricing is a plan');
	is($pre_tax_sale->{'params'}{'tax'}, '32.50', '13% on $250 before tax is $32.50');
	is($pre_tax_sale->{'params'}{'total'}, '282.50', 'and the total is amount plus tax');
	my $before_tax_sale = help::ledger_intent_plan(
		q{make a transaction for tablet for $250, income, before tax with 13% tax}, \%opts);
	is($before_tax_sale->{'params'}{'total'}, '282.50', '"before tax" reads the same way');
	my $pre_tax_shop = help::ledger_intent_plan(
		q{i bought groceries, 600g of ground beef for $6.97 before tax, 1l of milk for $4.69 before tax},
		{ %opts, known_apps => { groceries => 1 },
			item_tax_codes => { ground_beef => [ 'HST' ], milk => [] },
			tax_catalog => [ { code => 'HST', name => 'HST', rate => 13 } ] });
	ok(ref $pre_tax_shop eq 'HASH', 'before-tax groceries with remembered codes book');
	is($pre_tax_shop->{'params'}{'tax'}, '0.91', '13% on the $6.97 before tax is $0.91');
	is($pre_tax_shop->{'params'}{'total'}, '-12.57',
		'the taxed beef at gross plus the tax-off milk, negative');
	ok(!help::ledger_intent_plan(q{i bought a book for $20 before tax},
		{ %opts, known_apps => { book => 1 } }),
		'before tax with no rate and nothing remembered stays with the model');

	# "after tax" / "tax included" is the inclusive spelling, and
	# "tax on top" the pre-tax one; either still needs a price for its tax
	my $after_tax_sale = help::ledger_intent_plan(
		q{make a transaction for tablet for $275, income, after tax with 13% tax}, \%opts);
	is($after_tax_sale->{'params'}{'tax'}, '31.64', 'after tax reads inclusive: tax inside $275');
	is($after_tax_sale->{'params'}{'total'}, '275.00', 'and the gross total stands');
	my $on_top_sale = help::ledger_intent_plan(
		q{make a transaction for tablet for $250, income, tax on top with 13% tax}, \%opts);
	is($on_top_sale->{'params'}{'total'}, '282.50', 'tax on top reads pre-tax: total grows');
	ok(!help::ledger_intent_plan(q{i bought a book for $20 after tax},
		{ %opts, known_apps => { book => 1 } }),
		'after tax with no rate and nothing remembered stays with the model');
	my $after_tax_shop = help::ledger_intent_plan(
		q{i bought groceries, 600g of ground beef for $6.97 after tax, 1l of milk for $4.69 after tax},
		{ %opts, known_apps => { groceries => 1 },
			item_tax_codes => { ground_beef => [ 'HST' ], milk => [] },
			tax_catalog => [ { code => 'HST', name => 'HST', rate => 13 } ] });
	is($after_tax_shop->{'params'}{'tax'}, '0.80', 'per-item after tax is inclusive too');
	is($after_tax_shop->{'params'}{'total'}, '-11.66', 'with the gross total unchanged');
	ok(!help::ledger_intent_plan(q{transfer $50 from cash to koho}, \%opts), 'a transfer is not this plan');
}

# ------------------------------------------- account search, quantity, store
# "from libro" finds libro_chequing by search match inside an account
# phrase (checking spelled either way); an ambiguous partial asks. A
# count in front of the item fills quantity. A store in the same
# breath is the vendor, single or multi-item.
{
	my %opts = ( accounts => [ 'cash', 'koho', 'libro_chequing', 'gift_card' ],
		known_apps => { book => 1, milk => 1, groceries => 1 } );
	for my $say (
		q{i bought a book for $20 from libro, no tax},
		q{i bought a book for $20 from my chequing account, no tax},
		q{i bought a book for $20 from libro checking, no tax},
	) {
		my $plan = help::ledger_intent_plan($say, { %opts, ask_missing => 1 });
		is($plan->{'params'}{'account'}, 'libro_chequing', "search match finds the account: $say");
		ok(!defined $plan->{'params'}{'vendor'}, 'and the account phrase is not booked as vendor');
	}
	my $amb = help::ledger_intent_plan(q{i bought a book for $20 from the card, no tax},
		{ accounts => [ 'cash', 'gift_card', 'bank_card' ], known_apps => { book => 1 }, ask_missing => 1 });
	is($amb->{'action'}, 'ask', 'a partial matching two accounts asks which');
	my $amb_done = help::ledger_draft_answer($amb->{'draft'}, 'gift card',
		{ accounts => [ 'cash', 'gift_card', 'bank_card' ] });
	is($amb_done->{'params'}{'account'}, 'gift_card', 'the answer completes it');
	ok(!defined $amb_done->{'params'}{'vendor'}, 'and the held account phrase drops as vendor');

	my $two = help::ledger_intent_plan(q{i bought two books for $20 cash, no tax}, \%opts);
	is($two->{'params'}{'quantity'}, 2, 'two books fills the quantity slot');
	is($two->{'params'}{'item'}, 'books', 'the count is not part of the item');
	my $two_x = help::ledger_intent_plan(q{i bought 2 x milk for $9.38 cash, no tax}, \%opts);
	is($two_x->{'params'}{'quantity'}, '2', '2 x fills it too');
	is($two_x->{'params'}{'item'}, 'milk', 'and milk is the item');

	my $stored = help::ledger_intent_plan(q{i bought milk at the corner shop for $5 cash, no tax}, \%opts);
	is($stored->{'params'}{'vendor'}, 'corner shop', 'a store in the same breath is the vendor');
	my $stored_shop = help::ledger_intent_plan(
		q{i bought groceries at the corner shop, 600g of ground beef for $6.97, 1l of milk for $4.69}, \%opts);
	is($stored_shop->{'params'}{'vendor'}, 'corner shop', 'also for a multi-item list');
	is($stored_shop->{'params'}{'app'}, 'groceries', 'with groceries still the category');
	my $counted = help::ledger_intent_plan(
		q{i bought groceries, 2 x milk for $9.38, three eggs for $3.00}, \%opts);
	is($counted->{'params'}{'item'}, '2 x milk, three x eggs',
		'counts in a list stay in each item label');
}

# ------------------------------------------- vendor and category search-match
# A partial word picks out exactly one known app ("grocer" for
# groceries, "corner" for corner_shop); an ambiguous partial files
# under the item slug instead. "at <place>" stays a vendor even when
# the same name is also the account paid from.
{
	my %opts = ( accounts => [ 'cash', 'koho', 'libro_chequing' ],
		known_apps => { groceries => 1, hardware_store => 1, corner_shop => 1, book => 1,
			card_shop => 1, card_store => 1 } );
	my $grocer = help::ledger_intent_plan(q{i bought grocer for $5 cash, no tax}, \%opts);
	is($grocer->{'params'}{'app'}, 'groceries', 'a partial item word search-matches its app');
	my $corner = help::ledger_intent_plan(q{i bought a widget at the corner for $20 cash, no tax}, \%opts);
	is($corner->{'params'}{'app'}, 'corner_shop', 'a partial vendor word search-matches its app');
	is($corner->{'params'}{'vendor'}, 'corner', 'the vendor keeps the spoken words');
	my $amb = help::ledger_intent_plan(q{i bought a widget at the card for $20 cash, no tax}, \%opts);
	is($amb->{'params'}{'app'}, 'widget', 'an ambiguous partial matches no app, so the item slug stands');
	my $plural = help::ledger_intent_plan(q{i bought books for $20 cash, no tax}, \%opts);
	is($plural->{'params'}{'app'}, 'book', 'the plural search-matches the singular app');
	my $both = help::ledger_intent_plan(
		q{i bought a book at libro for $20 from libro chequing, no tax}, \%opts);
	is($both->{'params'}{'account'}, 'libro_chequing', 'from libro chequing is the account');
	is($both->{'params'}{'vendor'}, 'libro', 'at libro is the store, kept as vendor');
	my $acct_only = help::ledger_intent_plan(q{i bought a book for $20 from libro, no tax}, \%opts);
	ok(!defined $acct_only->{'params'}{'vendor'}, 'from libro alone stays account-only');
}

# ------------------------------------------- the record route: amount and types
# The route derives a missing amount from total less tax, and logs the
# per-item/vendor child appointments as sales for income, purchases
# for expense - the form's own shapes, read from the route source.
{
	my $src = do {
		local $/;
		open my $fh, '<', 'lib/JawnOS/Controller/manager_transaction2.pm' or die $!;
		<$fh>;
	};
	like($src, qr/my \$child_type = \$movement eq 'income' \? 'sale' : 'purchase'/,
		'child appointments are sales for income, purchases for expense');
	is(scalar(() = $src =~ /type => \$child_type,/g), 3,
		'vendor, manufacturer and item children all use it');
	like($src, qr/abs\(\$main_total\) - abs\(\$main_tax/,
		'a missing amount is worked out from total less tax');
}

# ---------------------------------------------------------------- the draft ask
# A clear write that names no account in a house with more than one asks which
# it is instead of guessing cash. The partial draft is kept so the next line
# can finish the same action, with the sign and tax rules unchanged.
{
	my %opts = ( accounts => [ 'cash', 'koho' ], known_apps => { tablet => 1 } );
	my $ask = help::ledger_intent_plan(
		q{i sold a tablet to a facebook marketplace user for $275, there was no tax on it},
		{ %opts, ask_missing => 1 });
	ok(ref $ask eq 'HASH', 'a write with no account asks');
	is($ask->{'action'}, 'ask', 'the plan asks rather than records');
	like($ask->{'text'}, qr/Cash/, 'the ask names cash');
	like($ask->{'text'}, qr/Koho/, 'and the other account');
	ok($ask->{'final'}, 'the ask is final');
	is($ask->{'draft'}{'kind'}, 'ledger_draft', 'the ask carries a draft');
	is($ask->{'draft'}{'missing'}, 'account', 'the draft is missing the account');
	ok(!defined $ask->{'draft'}{'params'}{'account'}, 'the draft does not default to cash');
	is($ask->{'draft'}{'params'}{'total'}, '275.00', 'the draft keeps the signed amount');
	is($ask->{'draft'}{'params'}{'movement'}, 'income', 'the draft keeps the direction');

	my $done = help::ledger_draft_answer($ask->{'draft'}, 'cash', \%opts);
	ok(ref $done eq 'HASH', 'the account answer completes the draft');
	is($done->{'action'}, 'app', 'the answer becomes the app action');
	is($done->{'params'}{'account'}, 'cash', 'with the named account');
	is($done->{'params'}{'movement'}, 'income', 'and the original direction');
	is($done->{'params'}{'total'}, '275.00', 'and the original amount');
	is($done->{'params'}{'app'}, 'tablet', 'and the original category');
	ok(!help::ledger_draft_answer($ask->{'draft'}, 'banana', \%opts),
		'a line naming no account is not an answer');

	my $cheq_opts = { accounts => [ 'chequing', 'koho' ], known_apps => { tablet => 1 } };
	my $cheq = help::ledger_intent_plan(
		q{i sold a tablet for $275, no tax}, { %$cheq_opts, ask_missing => 1 });
	my $cheq_done = help::ledger_draft_answer($cheq->{'draft'}, 'the chequing account', $cheq_opts);
	is($cheq_done->{'params'}{'account'}, 'chequing', 'an account named in words is matched');

	my $solo = help::ledger_intent_plan(
		q{record a $12 expense at the hardware store}, { accounts => ['cash'], ask_missing => 1 });
	is($solo->{'action'}, 'app', 'a single-account house records without asking');
	is($solo->{'params'}{'account'}, 'cash', 'and uses the only account');

	my $named = help::ledger_intent_plan(
		q{i sold a tablet for $275 cash, no tax}, { %opts, ask_missing => 1 });
	is($named->{'action'}, 'app', 'a named account records without asking');
	is($named->{'params'}{'account'}, 'cash', 'and uses the named account');
}

# ---------------------------------------------------------------- the hint
# The model path keeps the turn when the plan declines, so the prompt must
# still name the accounts record_spend requires.
{
	local *help::ledger_accounts = sub { [ 'cash', 'koho' ] };
	my $hint = help::ledger_prompt_block(q{i sold a tablet for $275});
	like($hint, qr/LEDGER ACCOUNTS/, 'a ledger write gets the account hint');
	like($hint, qr/Cash.*Koho/, 'the hint names the real accounts');
	like($hint, qr/negative for an expense/, 'the hint carries the sign');
	is(help::ledger_prompt_block(q{how much did I spend this week}), '', 'a read gets no ledger hint');
}

# ---------------------------------------------------------------- the action
{
	my $t = help::get('transactions');
	is($t->{'app'}, 'budget', 'the transaction topic names the Accounting app');

	my $scope = subs::voice_funnel_scope(q{make a transaction for tablet for $275, income, facebook marketplace vendor, no tax, paid});
	is($scope->{'app'}, 'budget', 'the same words scope to Accounting');

	my $lines = help::app_action_lines('budget');
	like($lines, qr/"record_spend"/, 'Accounting offers the transaction write');
	like($lines, qr/income/, 'and names income');
	like($lines, qr/movement/, 'with the direction parameter');
	like($lines, qr/has_tax/, 'and the tax switch');
	like($lines, qr/record_vendor/, 'and the remember-vendor switch');
}

# ---------------------------------------------------------------- the prompt
# The window in front is Music; the question is a ledger write. The action must
# follow the question's intent, not the window's app.
{
	package LedgerTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

our $CAPTURED = '';

sub act_prompt {
	my ($question, $context) = @_;
	$CAPTURED = '';
	my $c = LedgerTestController->new(param => {
		model => 'test-model',
		topic => '',
		context => encode_json($context || {}),
		page => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	});
	{
		local *subs::rightNow = sub { 1800000000000 };
		local *subs::device_setter = sub { 'ledger-test' };
		local *subs::setting_grabber = sub { undef };
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::guide_turn_prune = sub { 0 };
		local *subs::voice_funnel_resolve = sub { { ok => 0 } };
		local *subs::clock_zone_house = sub { 'UTC' };
		local *subs::clock_zone_text = sub { 'Sunday, December 06 2026, 12:00pm UTC' };
		local *help::prompt_tool_set = sub { undef };
		local *help::live_verb_names = sub { { say => 1, app => 1 } };
		local *help::binding_verb_names = sub { [] };
		local *help::data_plan_question = sub { undef };
		local *Manager::guide_resolve_action = sub { $_[0] };
		local *subs::appointment_names = sub { {} };
		local *help::ledger_accounts = sub { [ 'cash', 'koho' ] };
		local *subs::unformat_name = sub { lc $_[0] };
		local *subs::guide_name_normalize = sub { lc $_[0] };
		local *subs::guide_aka_read = sub { {} };
		local *subs::guide_aliases_read = sub { {} };
		local *subs::data_catalog_table = sub { undef };
		local *subs::data_catalog_search = sub { [] };
		local *subs::data_query_run = sub { { ok => 1, rows => [], row_count => 0, columns => [] } };
		local *subs::usual_times_for = sub { () };
		local *subs::ai_chat_parts_with_fallback = sub {
			my ($model, $fallback, $messages) = @_;
			$CAPTURED = $messages->[0]{'content'} // '';
			return ([], undef);
		};
		local *subs::ai_parts_text = sub {
			my ($parts, $kind) = @_;
			return $kind eq 'text' ? '{"action":"say","text":"ok"}' : '';
		};
		local *subs::render_in_subprocess = sub {
			my ($cc, $job, $cb) = @_;
			$cb->($cc, $job->());
		};
		Manager::action_34818($c);
	}
	return $c->{'rendered'};
}

{
	# a bare "with tax" (no rate, nothing remembered) still declines to
	# the model; an explicit 13% is computed by the plan itself (above)
	my $out = act_prompt(q{make a transaction for tablet for $275, income, facebook marketplace vendor, with tax},
		{ app => 'music', title => 'Music' });
	ok($out, 'the turn answers');
	like($CAPTURED, qr/APP ACTIONS for budget/, 'Accounting actions are in the prompt while Music is in front');
	like($CAPTURED, qr/"record_spend"/, 'and the ledger transaction write is offered');
	like($CAPTURED, qr/income/, 'with the income direction');
	like($CAPTURED, qr/APP ACTIONS for music/, 'the front window actions are still there');
	like($CAPTURED, qr/LEDGER ACCOUNTS/, 'the prompt names the accounts the write needs');
	like($CAPTURED, qr/Cash.*Koho/, 'with the house\'s own account names');
}

# A clear sale with no account is a question here, with no model turn: the
# draft is held for the device, and the next line naming the account finishes
# the same action.
{
	my $ask = act_prompt(q{i sold a tablet to a facebook marketplace user for $275, there was no tax on it},
		{ app => 'music', title => 'Music' });
	ok($ask, 'the sale turn answers');
	is($ask->{'action'}{'action'}, 'say', 'the sale asks which account');
	like($ask->{'action'}{'text'}, qr/Cash.*Koho/, 'the ask names the accounts');
	ok($ask->{'final'}, 'the ask is final');
	is($CAPTURED, '', 'the ask does not call the model');
	my $ask_turn = subs::db_query('select path from guide_turn where uuid = ?', $ask->{'turn'})->hash;
	is($ask_turn->{'path'}, 'draft', 'the ask turn is recorded as a draft');

	my $done = act_prompt('cash', { app => 'music', title => 'Music' });
	ok($done, 'the account turn answers');
	is($done->{'action'}{'action'}, 'app', 'the answer becomes the app action');
	is($done->{'action'}{'app'}, 'budget', 'it uses Accounting');
	is($done->{'action'}{'do'}, 'record_spend', 'it records a transaction');
	is($done->{'action'}{'params'}{'account'}, 'cash', 'with the named account');
	is($done->{'action'}{'params'}{'movement'}, 'income', 'and the original direction');
	is($done->{'action'}{'params'}{'total'}, '275.00', 'and the original amount');
	ok($done->{'final'}, 'the completed action is final');
	is($CAPTURED, '', 'the answer does not call the model');
	my $done_turn = subs::db_query('select path from guide_turn where uuid = ?', $done->{'turn'})->hash;
	is($done_turn->{'path'}, 'draft', 'the completion is recorded as a draft');
}

# ---------------------------------------------------------------- the held draft
# A draft is a question, not a confirmation card: the held-write list hides it,
# and Confirm refuses it without deleting it, so the answer can still finish it.
{
	my $id = Manager::app_action_pending_store({ chip_id => 'draft-list-test' }, {
		kind => 'ledger_draft', app => 'budget', do => 'record_spend',
		params => { total => '275.00', movement => 'income' },
		missing => 'account', text => 'Which account should I record that in: Cash, Koho?',
	});
	ok($id =~ /^[a-f0-9]{24}$/, 'the draft is held');
	local *Manager::help_app_visible = sub { 1 };
	my $list = Manager::app_action_pending_list(undef, 'device123');
	is_deeply([ grep { ($_->{'id'} // '') eq $id } @{ $list || [] } ], [],
		'the held-write list hides a draft');
	my $confirm = Manager::app_action_pending_confirm(undef, $id);
	ok(!$confirm->{'ok'}, 'a draft cannot be confirmed as a proposal');
	like($confirm->{'error'} // '', qr/question/, 'and is told it is a question');
	my $still = Manager::app_action_pending_take({ chip_id => 'draft-list-test', kind => 'ledger_draft' });
	ok(ref $still eq 'HASH' && ($still->{'kind'} // '') eq 'ledger_draft',
		'the draft survives the refused confirm for its answer');
}

# ---------------------------------------------------------------- the honesty pass
# A sentence that reports a write is checked against what the run actually did.
# These are the shapes from the failed bubble: a prose claim, a write verb
# carrying only the sentence, and a claim made after the previous step failed.
{
	my $ask = qr/^I have not saved that yet\. Should I\?$/;

	my $prose = Manager::guide_honesty_action(
		{ action => 'say', text => 'Appointment with Brian Coulbeck on Jan 14 2027 at 3:00 PM has been scheduled.' },
		'start an appointment with brian couldbeck on jan 14 2027 3pm', 'honesty-1');
	is($prose->{'action'}, 'ask', 'a prose claim of a scheduled appointment is not an answer');
	like($prose->{'text'}, $ask, 'and becomes a question');

	my $wearing = Manager::guide_honesty_action(
		{ action => 'create', text => 'Appointment with Brian Coulbeck has been scheduled.' },
		'start an appointment with brian couldbeck', 'honesty-2');
	is($wearing->{'action'}, 'ask', 'a create carrying only the claim writes nothing, so it cannot say it did');
	like($wearing->{'text'}, $ask, 'and asks instead');

	my $real = Manager::guide_honesty_action(
		{ action => 'create', app => 'brian_coulbeck', title => 'Brian Coulbeck', when => '2027-01-14 15:00' },
		'start an appointment with brian coulbeck on jan 14 2027 3pm', 'honesty-3');
	ok(!defined $real, 'a create that carries its fields is left for the resolver');

	my $negative = Manager::guide_honesty_action(
		{ action => 'say', text => 'I could not save that appointment.' },
		'start an appointment', 'honesty-4');
	ok(!defined $negative, 'a line that reports the failure is already the truth');

	my $rule = Manager::guide_honesty_action(
		{ action => 'say', text => 'Remembered: skip the music without asking.' },
		'skip this track without asking', 'honesty-5');
	is($rule->{'action'}, 'ask', 'a narrated rule is still a proposal');

	# The run's own last step failed: the next sentence cannot report the write.
	local *subs::guide_memory_load = sub {
		return { focus => { last_action => { action => 'app', app => 'brian_coulbeck', ok => 0, outcome => 'failed' } } };
	};
	my $after = Manager::guide_honesty_action(
		{ action => 'say', text => 'Brian Coulbeck now has the appointment scheduled.' },
		'i meant 2027, no 2-27', 'honesty-6');
	is($after->{'action'}, 'ask', 'a claim after a failed step is refused');
	like($after->{'text'}, qr/did not go through/, 'and says the step did not land');

	local *subs::guide_memory_load = sub {
		return { focus => { last_action => { action => 'app', app => 'brian_coulbeck', ok => 1, outcome => 'verified' } } };
	};
	my $ok_after = Manager::guide_honesty_action(
		{ action => 'say', text => 'Brian Coulbeck now has the appointment scheduled.' },
		'i meant 2027', 'honesty-7');
	ok(!defined $ok_after, 'a claim after a step that landed is left alone');

	local *subs::guide_memory_load = sub { return {} };
	my $none = Manager::guide_honesty_action(
		{ action => 'say', text => 'Done.' }, 'thanks', 'honesty-8');
	ok(!defined $none, 'a plain reply is not a claim');
}

done_testing();
