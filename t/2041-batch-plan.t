# tests-for: lib/JawnOS/Domain/BatchPlan.pm lib/JawnOS/Domain/Loader.pm
# covers:    the app-agnostic batch plan engine, its registration map, the
#            built-in Budget handlers (record_spend, pay_bill, record_payable)
#            and fake Studio/Marker registrations that prove no ledger code is
#            needed.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Loader.pm";
require "$root/lib/JawnOS/Domain/BatchPlan.pm";

ok(subs::provides('batch_plan_register'), 'the loader maps batch_plan_register');
ok(subs::provides('batch_plan_prepare_steps'), 'the loader maps batch_plan_prepare_steps');

# --- registered kinds and handlers -------------------------------------------
my @kinds = subs::batch_plan_kinds();
my %kind = map { ($_->{'app'} . '/' . $_->{'do'}) => 1 } @kinds;
ok($kind{'budget/record_spend'}, 'budget/record_spend is registered at load');
ok($kind{'budget/pay_bill'}, 'budget/pay_bill is registered at load');
ok($kind{'budget/record_payable'}, 'budget/record_payable is registered at load');
my @budget_kinds = subs::batch_plan_kinds('budget');
is_deeply(\@budget_kinds, [
	{ app => 'budget', do => 'record_spend' },
	{ app => 'budget', do => 'pay_bill' },
	{ app => 'budget', do => 'record_payable' },
], 'batch_plan_kinds filters by app in registration order');
my $kinds_ref = subs::batch_plan_kinds();
is(ref $kinds_ref, 'ARRAY', 'batch_plan_kinds returns an arrayref in scalar context');
ok(ref(subs::batch_plan_handler('budget', 'record_spend')) eq 'HASH', 'a registered handler is returned');
is(subs::batch_plan_handler('budget', 'not_an_action'), undef, 'an unregistered action returns undef');

# --- no handled step leaves everything untouched -----------------------------
my $plain_steps = [
	{ action => 'notify', text => 'hello' },
	{ action => 'app', app => 'unknown', do => 'nothing', params => { value => ' kept ' } },
];
my $plain = subs::batch_plan_prepare_steps($plain_steps);
is($plain->{'ok'}, 1, 'a program with no handled steps is ok');
is($plain->{'steps'}, $plain_steps, 'the original steps arrayref comes back');
is_deeply($plain->{'entries'}, [], 'no entries are reported');
is($plain->{'preview'}, '', 'the preview is empty');
is($plain->{'changed'}, 0, 'nothing changed');
is($plain_steps->[1]->{'params'}->{'value'}, ' kept ', 'an unhandled step is not altered');

# --- budget/record_spend: transfer -------------------------------------------
my $spend = subs::batch_plan_handler('budget', 'record_spend');
my $transfer_params = {
	movement => ' transfer ',
	account => ' libro_chequing ',
	app => ' budget ',
	total => '$215.00',
	to_account => 'koho',
};
my $transfer_steps = [
	{ action => 'notify', text => 'starting' },
	{
		action => 'app', app => 'budget', do => 'record_spend',
		id => 'step-transfer', bind => 'saved', evidence => { source => 'test' },
		params => $transfer_params,
	},
];
my $prepared = subs::batch_plan_prepare_steps($transfer_steps);
is($prepared->{'ok'}, 1, 'a transfer step prepares');
is($prepared->{'changed'}, 1, 'a handled step changes the plan');
is($prepared->{'preview'}, 'transfer $215.00 from libro_chequing to koho', 'the transfer label reads naturally');
is(scalar @{ $prepared->{'entries'} }, 1, 'one entry is collected');
my $entry = $prepared->{'entries'}->[0];
is($entry->{'index'}, 2, 'the entry index is the 1-based step position');
is($entry->{'app'}, 'budget', 'the entry names the app');
is($entry->{'do'}, 'record_spend', 'the entry names the action');
is($entry->{'label'}, $prepared->{'preview'}, 'the entry carries its label');
is($entry->{'params'}->{'transfer_amount'}, 215, 'the transfer amount is normalized');
is($entry->{'params'}->{'total'}, 215, 'total mirrors the transfer amount');
is($entry->{'params'}->{'account'}, 'libro_chequing', 'scalar params are trimmed');
is_deeply($entry->{'evidence'}, { source => 'test' }, 'evidence is carried on the entry');
my $prepared_step = $prepared->{'steps'}->[1];
is($prepared_step->{'id'}, 'step-transfer', 'id is preserved');
is($prepared_step->{'bind'}, 'saved', 'bind is preserved');
is($prepared_step->{'evidence'}->{'source'}, 'test', 'evidence is preserved on the step');
is($prepared_step->{'action'}, 'app', 'action is preserved');
is($prepared_step->{'params'}->{'transfer_amount'}, 215, 'the step carries normalized params');
is($prepared->{'steps'}->[0], $transfer_steps->[0], 'a non-app step is left untouched');
is($transfer_params->{'account'}, ' libro_chequing ', 'the caller\'s step params are not mutated');

for my $transfer_case (
	[ 'missing to_account', { movement => 'transfer', account => 'a', app => 'b', total => '10' }, qr/receive the transfer/i ],
	[ 'same account', { movement => 'transfer', account => 'a', app => 'b', total => '10', to_account => 'a' }, qr/different account/i ],
	[ 'missing amount', { movement => 'transfer', account => 'a', app => 'b', to_account => 'c' }, qr/amount to transfer/i ],
	[ 'zero amount', { movement => 'transfer', account => 'a', app => 'b', total => '0', to_account => 'c' }, qr/amount to transfer/i ],
) {
	my ($name, $params, $error_re) = @{$transfer_case};
	my $r = $spend->{'normalize'}->({ %{$params} }, {});
	ok(!$r->{'ok'}, "a transfer rejects $name");
	like($r->{'error'} // '', $error_re, "the $name error explains the problem");
}

my $bad_transfer = subs::batch_plan_prepare_steps([
	{ action => 'app', app => 'budget', do => 'record_spend', params => {
		movement => 'transfer', account => 'a', app => 'b', total => '10',
	} },
]);
is($bad_transfer->{'ok'}, 0, 'a bad transfer fails prepare');
like($bad_transfer->{'error'} // '', qr/^Step 1: .*account/i, 'the error names the step');

# --- budget/record_spend: expense and income ---------------------------------
my $expense = $spend->{'normalize'}->({
	movement => 'expense', account => 'koho', app => 'pay_later', total => '15', amount => '10',
}, {});
ok($expense->{'ok'}, 'an expense normalizes');
is($expense->{'params'}->{'total'}, -15, 'an expense total is negative');
is($expense->{'params'}->{'amount'}, -10, 'an expense amount takes the same sign');
is($spend->{'label'}->($expense->{'params'}, {}), 'expense $15.00 from koho (pay_later)',
	'the expense label names the account and app');

my $income = $spend->{'normalize'}->({
	movement => 'income', account => 'cash', app => 'gift', total => '-200',
}, {});
ok($income->{'ok'}, 'an income normalizes');
is($income->{'params'}->{'total'}, 200, 'an income total is positive');
ok(!exists $income->{'params'}->{'amount'}, 'a missing amount is not invented');
is($spend->{'label'}->($income->{'params'}, {}), 'income $200.00 to cash (gift)',
	'the income label names the account and app');

for my $spend_bad (
	[ 'unknown movement', { movement => 'refund', account => 'a', app => 'b', total => '5' } ],
	[ 'missing account', { movement => 'expense', account => '  ', app => 'b', total => '5' } ],
	[ 'missing app', { movement => 'expense', account => 'a', app => ' ', total => '5' } ],
	[ 'missing total', { movement => 'expense', account => 'a', app => 'b' } ],
	[ 'non-numeric total', { movement => 'income', account => 'a', app => 'b', total => 'lots' } ],
) {
	my ($name, $params) = @{$spend_bad};
	my $r = $spend->{'normalize'}->({ %{$params} }, {});
	ok(!$r->{'ok'}, "record_spend rejects $name");
}

# --- budget/pay_bill ---------------------------------------------------------
my $pay_bill = subs::batch_plan_handler('budget', 'pay_bill');
my $pay = $pay_bill->{'normalize'}->({
	account => ' koho ', vendor => ' pay later ', amount => '$84.74', date => '2026-12-19',
}, {});
ok($pay->{'ok'}, 'pay_bill normalizes with a vendor');
is($pay->{'params'}->{'amount'}, 84.74, 'the amount is normalized');
is($pay->{'params'}->{'date'}, '2026-12-19', 'the date is preserved');
is($pay_bill->{'label'}->($pay->{'params'}, {}), 'pay $84.74 from koho toward pay later',
	'the pay_bill label names the account and vendor');

my $pay_uuid = $pay_bill->{'normalize'}->({
	account => 'koho', uuid => ' bill-uuid ', amount => '84.74',
}, {});
ok($pay_uuid->{'ok'}, 'pay_bill accepts a uuid instead of a vendor');
is($pay_uuid->{'params'}->{'uuid'}, 'bill-uuid', 'the uuid is trimmed');
is($pay_bill->{'label'}->($pay_uuid->{'params'}, {}), 'pay $84.74 from koho toward bill-uuid',
	'the pay_bill label falls back to the uuid');

for my $pay_bad (
	[ 'missing account', { vendor => 'pay later' } ],
	[ 'missing uuid and vendor', { account => 'koho' } ],
	[ 'zero amount', { account => 'koho', vendor => 'pay later', amount => '0' } ],
	[ 'negative amount', { account => 'koho', vendor => 'pay later', amount => '-5' } ],
	[ 'non-numeric amount', { account => 'koho', vendor => 'pay later', amount => 'lots' } ],
) {
	my ($name, $params) = @{$pay_bad};
	my $r = $pay_bill->{'normalize'}->({ %{$params} }, {});
	ok(!$r->{'ok'}, "pay_bill rejects $name");
}
my $bad_pay = subs::batch_plan_prepare_steps([
	{ action => 'app', app => 'budget', do => 'pay_bill', params => { account => 'koho' } },
]);
is($bad_pay->{'ok'}, 0, 'a pay_bill without uuid or vendor fails prepare');
like($bad_pay->{'error'} // '', qr/^Step 1: /, 'the pay_bill error names the step');

# --- budget/record_payable ---------------------------------------------------
my $payable = subs::batch_plan_handler('budget', 'record_payable');
my $bill = $payable->{'normalize'}->({
	vendor => ' hydro ', total => '120', app => 'utilities', item => ' hydro bill ',
	tax => '5', date => '2026-12-19', currency => 'cad',
}, {});
ok($bill->{'ok'}, 'record_payable normalizes');
is($bill->{'params'}->{'total'}, 120, 'the bill total is numeric');
is($bill->{'params'}->{'vendor'}, 'hydro', 'the vendor is trimmed');
is($bill->{'params'}->{'app'}, 'utilities', 'app is preserved');
is($bill->{'params'}->{'item'}, 'hydro bill', 'item is preserved and trimmed');
is($bill->{'params'}->{'tax'}, '5', 'tax is preserved');
is($bill->{'params'}->{'date'}, '2026-12-19', 'date is preserved');
is($bill->{'params'}->{'currency'}, 'cad', 'currency is preserved');
is($payable->{'label'}->($bill->{'params'}, {}), 'bill $120.00 from hydro',
	'the record_payable label names the amount and vendor');

for my $bill_bad (
	[ 'missing vendor', { total => '120' } ],
	[ 'zero total', { vendor => 'hydro', total => '0' } ],
	[ 'negative total', { vendor => 'hydro', total => '-5' } ],
	[ 'non-numeric total', { vendor => 'hydro', total => 'lots' } ],
) {
	my ($name, $params) = @{$bill_bad};
	my $r = $payable->{'normalize'}->({ %{$params} }, {});
	ok(!$r->{'ok'}, "record_payable rejects $name");
}

# --- app-agnostic registrations: Studio and Marker ---------------------------
subs::batch_plan_register('studio', 'playback_capture', {
	normalize => sub {
		my ($params, $entry) = @_;
		my $name = $params->{'name'} // '';
		return { ok => 0, error => 'A capture needs a name.' } unless length $name;
		$params->{'name'} = uc $name;
		$params->{'seconds'} = 0 + ($params->{'seconds'} // 0);
		return { ok => 1, params => $params };
	},
	label => sub {
		my ($params, $entry) = @_;
		return 'capture ' . $params->{'name'} . ' for ' . $params->{'seconds'} . 's';
	},
});
subs::batch_plan_register('marker', 'ai_edit', {
	normalize => sub {
		my ($params, $entry) = @_;
		return { ok => 0, error => 'A clip is required.' }
			unless defined $params->{'clip'} && length $params->{'clip'};
		$params->{'clip'} = 'clip/' . $params->{'clip'};
		return { ok => 1, params => $params };
	},
	label => sub {
		my ($params, $entry) = @_;
		return 'edit ' . $params->{'clip'};
	},
});

is_deeply([ subs::batch_plan_kinds('studio') ], [ { app => 'studio', do => 'playback_capture' } ],
	'a fake Studio kind is listed by batch_plan_kinds');

my $studio_steps = [
	{ action => 'app', app => 'studio', do => 'playback_capture', params => { name => 'take one', seconds => '12' } },
	{ action => 'notify', text => 'middle' },
	{ action => 'app', app => 'marker', do => 'ai_edit', params => { clip => 'intro' } },
];
my $studio = subs::batch_plan_prepare_steps($studio_steps, {});
is($studio->{'ok'}, 1, 'fake handlers prepare without any ledger code');
is($studio->{'changed'}, 1, 'the fake-handled plan changed');
is($studio->{'preview'}, 'capture TAKE ONE for 12s; edit clip/intro',
	'the preview joins the fake labels with semicolons');
is(scalar @{ $studio->{'entries'} }, 2, 'both fake steps get entries');
is_deeply([ map { $_->{'index'} } @{ $studio->{'entries'} } ], [ 1, 3 ],
	'the entries carry both step positions');
is($studio->{'steps'}->[0]->{'params'}->{'name'}, 'TAKE ONE', 'the Studio step is normalized');
is($studio->{'steps'}->[2]->{'params'}->{'clip'}, 'clip/intro', 'the Marker step is normalized');
is($studio->{'steps'}->[1], $studio_steps->[1], 'the non-app step between them is untouched');

my $bad_studio = subs::batch_plan_prepare_steps([
	{ action => 'notify', text => 'first' },
	{ action => 'app', app => 'studio', do => 'playback_capture', params => { name => '' } },
]);
is($bad_studio->{'ok'}, 0, 'a failing fake handler fails prepare');
is($bad_studio->{'error'}, 'Step 2: A capture needs a name.',
	'the failing fake handler error is prefixed with its step position');

# --- register replaces an existing handler -----------------------------------
my $toy_first = {
	normalize => sub { my ($p) = @_; $p->{'value'} = 'one'; return { ok => 1, params => $p }; },
	label => sub { return 'one' },
};
my $toy_second = {
	normalize => sub { my ($p) = @_; $p->{'value'} = 'two'; return { ok => 1, params => $p }; },
	label => sub { return 'two' },
};
subs::batch_plan_register('toy', 'step', $toy_first);
is(subs::batch_plan_handler('toy', 'step'), $toy_first, 'the first handler is stored');
subs::batch_plan_register('toy', 'step', $toy_second);
is(subs::batch_plan_handler('toy', 'step'), $toy_second, 'a second registration replaces it');
my $toy = subs::batch_plan_prepare_steps([
	{ action => 'app', app => 'toy', do => 'step', params => {} },
]);
is($toy->{'entries'}->[0]->{'params'}->{'value'}, 'two', 'prepare uses the replacement handler');
is_deeply([ subs::batch_plan_kinds('toy') ], [ { app => 'toy', do => 'step' } ],
	'a replaced handler is listed once');

# --- house account and app canonicalization/validation ----------------------
{
	package BatchPlanFakeRows;
	sub hashes { return $_[0]->{'rows'} }
	package main;
	local *subs::db_query = sub {
		my ($sql) = @_;
		if (($sql // '') =~ /value\s*=\s*'account'/) {
			return bless { rows => [ map { { app => $_ } } qw(cash libro_chequing koho) ] }, 'BatchPlanFakeRows';
		}
		if (($sql // '') =~ /select\s+distinct\s+app\s+from\s+settings/i) {
			return bless { rows => [ map { { app => $_ } } qw(cash libro_chequing koho e-transfer pay_later transfer gift utilities budget) ] }, 'BatchPlanFakeRows';
		}
		return bless { rows => [] }, 'BatchPlanFakeRows';
	};

	my $canon_transfer = $spend->{'normalize'}->({
		movement => 'transfer', account => 'Cash', to_account => 'Koho',
		app => 'transfer', total => '$215',
	}, {});
	ok($canon_transfer->{'ok'}, 'a house transfer normalizes with canonical names');
	is($canon_transfer->{'params'}->{'account'}, 'cash', 'Cash resolves to the cash account');
	is($canon_transfer->{'params'}->{'to_account'}, 'koho', 'Koho resolves to the koho account');
	is($canon_transfer->{'params'}->{'app'}, 'e-transfer', 'transfer resolves to the e-transfer app');
	is($spend->{'label'}->($canon_transfer->{'params'}, {}),
		'transfer $215.00 from cash to koho', 'the label uses the canonical accounts');

	my $canon_expense = $spend->{'normalize'}->({
		movement => 'expense', account => 'Libro Chequing', app => 'Pay Later', total => '15',
	}, {});
	ok($canon_expense->{'ok'}, 'a capitalized expense account and app normalize');
	is($canon_expense->{'params'}->{'account'}, 'libro_chequing', 'Libro Chequing resolves to libro_chequing');
	is($canon_expense->{'params'}->{'app'}, 'pay_later', 'Pay Later resolves to pay_later');

	my $bad_account = $spend->{'normalize'}->({
		movement => 'expense', account => 'wallet', app => 'gift', total => '5',
	}, {});
	ok(!$bad_account->{'ok'}, 'an unknown account is refused');
	like($bad_account->{'error'} // '', qr/Unknown account 'wallet'/i, 'the error names the unknown account');

	my $bad_app = $spend->{'normalize'}->({
		movement => 'expense', account => 'cash', app => 'mystery', total => '5',
	}, {});
	ok(!$bad_app->{'ok'}, 'an unknown app is refused');
	like($bad_app->{'error'} // '', qr/Unknown app 'mystery'/i, 'the error names the unknown app');

	my $pay_canon = $pay_bill->{'normalize'}->({ account => 'Koho', vendor => 'pay later', amount => '84.74' }, {});
	ok($pay_canon->{'ok'}, 'pay_bill normalizes a capitalized account');
	is($pay_canon->{'params'}->{'account'}, 'koho', 'pay_bill resolves Koho to koho');

	my $pay_bad = $pay_bill->{'normalize'}->({ account => 'wallet', vendor => 'pay later' }, {});
	ok(!$pay_bad->{'ok'}, 'pay_bill refuses an unknown account');

	my $bill_canon = $payable->{'normalize'}->({ vendor => 'hydro', total => '50', app => 'Pay Later' }, {});
	ok($bill_canon->{'ok'}, 'record_payable normalizes a capitalized app');
	is($bill_canon->{'params'}->{'app'}, 'pay_later', 'record_payable resolves Pay Later to pay_later');

	my $bill_bad = $payable->{'normalize'}->({ vendor => 'hydro', total => '50', app => 'mystery' }, {});
	ok(!$bill_bad->{'ok'}, 'record_payable refuses an unknown app');
}

done_testing();
