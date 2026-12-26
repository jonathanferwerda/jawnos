# tests-for: lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part18.pm lib/JawnOS/Manager/Part21.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm perl/Alarm.pl templates/configure/accessibility_list.html.ep templates/manager.html.ep public/js/manager/thejawn_companion.js public/js/manager/configure/17_accessibility.js perl/help/topics_configure.pl
# covers:    the Libro accessibility snapshot parser, tracked app account
#            normalization, the ledger check's suggestion payload, the
#            suggestion record/dismiss actions, companion badge/panel wiring,
#            routes and help text.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Accessibility.pm";
require "$root/lib/JawnOS/Manager/Part18.pm";
require "$root/lib/JawnOS/Routes/manager_help.pm";
subs::preload($_) for qw(rightNow setting_grabber setting_setter device_setter log_writer account_for signatorial_designer);

my $sample = <<'TXT';
Chequing Basic - 1
Available Balance Info $22.94 Overdraft Limit Info $0.00
Filter button
Dec 10, 2026
EFTPOS Flash Purchase; Dairy Mart Wyoming Onca-$53.10$22.94
Dec 03, 2026
e-Transfer - Autodeposit, From: DORINDA HOORNWEG$50.00$76.04
Dec 01, 2026
EFTPOS Flash Purchase; Dairy Mart Wyoming Onca-$101.68$26.04
Nov 30, 2026
Credit Interest$0.01$127.72
Service Fee-$4.00$127.71
e-Transfer - Out, Koho Jawn including Service Charge of $-1.50-$201.50$131.71
Pre-Authorized Credit; LAMBTON CMSM$333.00$333.21
Nov 28, 2026
e-Transfer - Out, Koho Jawn including Service Charge of $-1.50-$46.50$0.21
TXT

my ($lines, $balance) = subs::accessibility_libro_lines($sample);
is(scalar @{$lines}, 8, 'Libro screen parses all eight transaction rows');
is($balance, 22.94, 'the newest row running balance is the closing balance');
is($lines->[0]->{'description'}, 'e-Transfer - Out, Koho Jawn including Service Charge of $-1.50', 'e-transfer description keeps its service charge text');
is($lines->[0]->{'amount'}, -46.50, 'e-transfer amount is the last amount before the balance');
is($lines->[0]->{'balance'}, 0.21, 'its running balance is read');
is($lines->[0]->{'type'}, 'Transfer', 'e-transfer rows carry the transfer type');
my ($income) = grep { ($_->{'description'} || '') =~ /Pre-Authorized/ } @{$lines};
is($income->{'description'}, 'Pre-Authorized Credit; LAMBTON CMSM', 'income description is clean');
is($income->{'amount'}, 333, 'income amount is positive');
my ($newest) = sort { ($b->{'timestamp'} || 0) <=> ($a->{'timestamp'} || 0) } @{$lines};
is($newest->{'description'}, 'EFTPOS Flash Purchase; Dairy Mart Wyoming Onca', 'newest row description is read');
is($newest->{'amount'}, -53.10, 'newest row amount is negative');
my $empty = subs::accessibility_libro_lines("not a statement\n");
is(scalar @{$empty}, 0, 'a screen without dated rows parses to nothing');

my $same_day = <<'TXT';
Dec 18, 2026
e-Transfer - Out, Koho Jawn including Service Charge of $-1.50-$216.50$6.44
e-Transfer - Autodeposit, From: Sharon Ferwerda$200.00$222.94
Dec 10, 2026
EFTPOS Flash Purchase; Dairy Mart Wyoming Onca-$53.10$22.94
TXT
my ($sd_lines, $sd_balance) = subs::accessibility_libro_lines($same_day);
is($sd_balance, 6.44, 'same-day rows take the closing balance from the topmost row');
my ($sd_out) = grep { ($_->{'description'} || '') =~ /^e-Transfer - Out/ } @{$sd_lines};
is($sd_out->{'service_charge'}, 1.50, 'the service charge inside an e-transfer description is parsed');
is($sd_out->{'amount'}, -216.50, 'the row amount still spans the main move and its fee');
my ($sd_in) = grep { ($_->{'description'} || '') =~ /^e-Transfer - Autodeposit/ } @{$sd_lines};
ok(!defined $sd_in->{'service_charge'}, 'a row with no service charge carries none');

my $cfg = subs::accessibility_config_normalize({ apps => [ { package => 'ca.libro.android', label => 'Libro', mode => 'ledger', account => ' libro_chequing ' } ] });
is($cfg->{'apps'}->[0]->{'account'}, 'libro_chequing', 'the tracked app account is trimmed and kept');

# account lookup falls back to a house account setting sharing a word
{
	no warnings 'redefine';
	local *subs::db_query = sub { bless { rows => [ { app => 'libro_chequing' }, { app => 'koho' } ] }, 'LedgerRows' };
	package LedgerRows;
	sub hashes { return $_[0]->{'rows'} }
	package main;
	is(subs::accessibility_account_for({ package => 'ca.libro.android', label => 'Libro' }), 'libro_chequing', 'Libro maps to libro_chequing');
	is(subs::accessibility_account_for({ account => 'koho' }), 'koho', 'an explicit account wins');
}

# --- ledger check payload -----------------------------------------------------
my @written;
{
	no warnings 'redefine';
	local *subs::accessibility_for = sub { return { apps => [ { package => 'ca.libro.android', label => 'Libro', mode => 'ledger', account => 'libro_chequing' } ] } };
	local *subs::accessibility_account_for = sub { return 'libro_chequing' };
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::log_writer = sub { return 1 };
	local *subs::accessibility_suggestions_write = sub { push @written, $_[0]; return 1 };
	local *Manager::bank_reconcile_result = sub {
		my ($account, $lines, $filename, $bal) = @_;
		$lines->[0]->{'match'} = { uuid => 'm1' };
		$lines->[1]->{'settled'} = 1;
		for my $i (2 .. $#{$lines}) { $lines->[$i]->{'match'} = { uuid => 'm' . $i } }
		$lines->[2]->{'match'} = undef;
		$lines->[2]->{'movement'} = 'expense';
		$lines->[2]->{'app_default'} = 'libro_chequing';
		$lines->[2]->{'suggested_app'} = 'vape';
		return {
			lines => $lines, outstanding => [], matched_count => 7, unmatched_count => 1,
			covered_count => 0, delta_defined => 1, delta => 0.10,
			statement_balance => $bal, ledger_balance => 22.84,
		};
	};
	my $res = Manager::accessibility_ledger_check({ package => 'ca.libro.android', text => $sample, account => 'libro_chequing' });
	is($res->{'ok'}, 1, 'the ledger check runs');
	is($res->{'matched_count'}, 7, 'the matched count is carried');
	is($res->{'unmatched_count'}, 1, 'the unmatched count is carried');
	is($res->{'delta'}, 0.10, 'the balance delta is carried');
	is(scalar @{$res->{'suggestions'}}, 1, 'one delta becomes one suggestion');
	my $s = $res->{'suggestions'}->[0];
	is($s->{'kind'}, 'record_line', 'a missing row is a record_line suggestion');
	is($s->{'account'}, 'libro_chequing', 'the suggestion names the ledger account');
	is($s->{'line'}->{'suggested_app'}, 'vape', 'the merchant memory app rides on the suggestion');
	my @ops = map { $_->{'id'} } @{$s->{'actions'}};
	is_deeply(\@ops, [ 'record', 'dismiss' ], 'the suggestion carries Record and Dismiss actions');
	is(scalar @written, 1, 'the payload is written for the companion');
}

# --- a lumped e-transfer suggestion carries its split ------------------------
{
	my @written_split;
	no warnings 'redefine';
	local *subs::accessibility_for = sub { return { apps => [ { package => 'ca.libro.android', label => 'Libro', mode => 'ledger', account => 'libro_chequing' } ] } };
	local *subs::accessibility_account_for = sub { return 'libro_chequing' };
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::log_writer = sub { return 1 };
	local *subs::accessibility_suggestions_write = sub { push @written_split, $_[0]; return 1 };
	local *Manager::bank_reconcile_result = sub {
		my ($account, $lines) = @_;
		$lines->[0]->{'movement'} = 'transfer';
		$lines->[0]->{'app_default'} = 'e-transfer';
		$lines->[0]->{'principal_amount'} = -4.5;
		$lines->[0]->{'fee_amount'} = -1.5;
		return {
			lines => $lines, outstanding => [], matched_count => 0, unmatched_count => 1,
			covered_count => 0, delta_defined => 0, statement_balance => '', ledger_balance => 0,
		};
	};
	my $res = Manager::accessibility_ledger_check({
		package => 'ca.libro.android',
		text => "Dec 24, 2026\ne-Transfer - Out, Koho including Service Charge of \$-1.50-\$6.00\$0.44\n",
		account => 'libro_chequing',
	});
	is(scalar @{$res->{'suggestions'}}, 1, 'the lumped transfer is offered once');
	my $s = $res->{'suggestions'}->[0];
	is($s->{'line'}->{'principal_amount'}, -4.5, 'the suggestion carries the transfer principal');
	is($s->{'line'}->{'fee_amount'}, -1.5, 'and the service charge');
	like($s->{'title'}, qr/^Record transfer:/, 'the title names a transfer, not an expense');
	like($s->{'detail'}, qr/4\.50/, 'the detail shows the principal');
	like($s->{'detail'}, qr/1\.50 fee/, 'and the fee');
}

# --- a recorded line settles its waiting card --------------------------------
{
	my $store = {
		account => 'koho', count => 3,
		suggestions => [
			{ id => 'rec:vercel', kind => 'record_line', account => 'koho', amount => -8.44, timestamp => 1798142400000,
			  line => { timestamp => 1798142400000, amount => -8.44, description => 'VERCEL' } },
			{ id => 'rec:other', kind => 'record_line', account => 'koho', amount => -12, timestamp => 1798142400000,
			  line => { timestamp => 1798142400000, amount => -12, description => 'COFFEE' } },
			{ id => 'led:1', kind => 'ledger_only', account => 'koho', fingerprint => 'f1' },
		],
	};
	no warnings 'redefine';
	local *subs::accessibility_suggestions_read = sub { return decode_json(encode_json($store)) };
	local *subs::accessibility_suggestions_write = sub { $store = $_[0]; return 1 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	my $n = subs::accessibility_suggestions_settle({ account => 'koho', timestamp => 1798142400000, amount => -8.44 });
	is($n, 1, 'recording a waiting line settles one matching card');
	my @left = map { $_->{'id'} } @{ $store->{'suggestions'} || [] };
	is_deeply(\@left, [ 'rec:other', 'led:1' ], 'the matching record_line card is gone and the others stay');
	is($store->{'count'}, 2, 'the count follows the remaining cards');
	my $none = subs::accessibility_suggestions_settle({ account => 'koho', timestamp => 1798142400000, amount => -99 });
	is($none, 0, 'a different amount settles nothing');
	$store = {
		account => 'koho', count => 1,
		suggestions => [ { id => 'rec:tr', kind => 'record_line', account => 'koho', amount => 4.5, timestamp => 1798142400000,
			line => { timestamp => 1798142400000, amount => 4.5, movement => 'transfer', description => 'E-Transfer From: X' } } ],
	};
	my $wrong = subs::accessibility_suggestions_settle({ account => 'koho', timestamp => 1798142400000, amount => 4.5, movement => 'income' });
	is($wrong, 0, 'a row with the wrong movement does not clear a transfer card');
	is($store->{'count'}, 1, 'the transfer card stays waiting after an income row');
	my $right = subs::accessibility_suggestions_settle({ account => 'koho', timestamp => 1798142400000, amount => 4.5, movement => 'transfer' });
	is($right, 1, 'a transfer row clears the transfer card');
	is($store->{'count'}, 0, 'and the card is gone');
}

# --- suggestion actions -------------------------------------------------------
{
	my $store = {
		account => 'libro_chequing', count => 1,
		suggestions => [ {
			id => 'rec:1', kind => 'record_line', account => 'libro_chequing',
			title => 'Record expense: Service Fee', amount => -4, movement => 'expense',
			line => { timestamp => 123, description => 'Service Fee', amount => -4, movement => 'expense',
				app_default => 'libro_chequing', suggested_app => '', suggested_vendor => '', suggested_item => '',
				principal_amount => -2.5, fee_amount => -1.5 },
			actions => [ { id => 'record', label => 'Record' }, { id => 'dismiss', label => 'Dismiss' } ],
		} ],
	};
	my @applied;
	no warnings 'redefine';
	local *subs::accessibility_suggestions_read = sub { return decode_json(encode_json($store)) };
	local *subs::accessibility_suggestions_write = sub { $store = $_[0]; return 1 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::unformat_name = sub { my $s = shift; $s = lc($s || ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_|_$//g; return $s };
	local *Manager::budget_reconcile_apply = sub { my ($account, $end, $bal, $lines) = @_; push @applied, [ $account, $lines ]; return { recorded => 1 } };
	my $rec = Manager::accessibility_suggestions_act('rec:1', 'record');
	is($rec->{'ok'}, 1, 'Record runs');
	is($rec->{'recorded'}, 1, 'one row is recorded');
	is($applied[0]->[0], 'libro_chequing', 'it writes to the suggestion account');
	is($applied[0]->[1]->[0]->{'action'}, 'record', 'it passes a record line to the reconcile writer');
	is($applied[0]->[1]->[0]->{'principal_amount'}, -2.5, 'the principal rides through to the reconcile writer');
	is($applied[0]->[1]->[0]->{'fee_amount'}, -1.5, 'and so does the service charge');
	is($rec->{'suggestions'}->{'count'}, 0, 'the suggestion leaves the list');

	$store = { account => 'koho', count => 1, suggestions => [ { id => 'rec:2', kind => 'record_line', account => 'koho', actions => [] } ] };
	my $dis = Manager::accessibility_suggestions_act('rec:2', 'dismiss');
	is($dis->{'ok'}, 1, 'Dismiss runs');
	is($dis->{'dismissed'}, 1, 'it reports a dismissal');
	is($dis->{'suggestions'}->{'count'}, 0, 'dismissing removes the suggestion');
	my $gone = Manager::accessibility_suggestions_act('rec:2', 'record');
	is($gone->{'ok'}, 0, 'a stale suggestion is refused');
}

# --- sequence and merchant near matches --------------------------------------
{
	my $day = 86400000;
	my $t0 = 1797500000000;
	my @lines = (
		{ timestamp => $t0, amount => -10, description => 'Coffee' },
		{ timestamp => $t0 + $day, amount => -62.29, description => 'Alibaba Cloud' },
		{ timestamp => $t0 + 2 * $day, amount => -20, description => 'Books' },
	);
	my @cands = (
		{ uuid => 'a1', timestamp => $t0, total => -10 },
		{ uuid => 'ali1', timestamp => $t0 + $day, total => -63.10, vendor => 'alibaba', item => 'alibaba_cloud', app => 'artificial_intelligence' },
		{ uuid => 'b1', timestamp => $t0 + 2 * $day, total => -20 },
	);
	my $out = Manager::bank_reconcile_match(\@lines, \@cands);
	is($lines[1]->{'near_match'}->{'uuid'}, 'ali1', 'a lone line between two exact anchors pairs with the lone row between theirs');
	is($lines[1]->{'near_kind'}, 'sequence', 'the pairing is marked as sequence evidence');
	is(scalar @{$out}, 0, 'the paired row is not also offered as on the ledger only');

	my @lines2 = (
		{ timestamp => $t0, amount => -98, description => 'Something Else Entirely' },
		{ timestamp => $t0 + $day, amount => -61.50, description => 'Alibaba Cloud' },
	);
	my @cands2 = (
		{ uuid => 'ali2', timestamp => $t0 + $day, total => -63.10, vendor => 'alibaba', item => 'alibaba_cloud', app => 'artificial_intelligence' },
		{ uuid => 'z9', timestamp => $t0 + 9 * $day, total => -98 },
	);
	Manager::bank_reconcile_match(\@lines2, \@cands2);
	is($lines2[1]->{'near_match'}->{'uuid'}, 'ali2', 'the merchant pass pairs a small move with shared words');
	is($lines2[1]->{'near_kind'}, 'merchant', 'the pairing is marked as merchant evidence');
	ok(!$lines2[0]->{'near_match'}, 'an unrelated line is not paired');

	my @lines3 = (
		{ timestamp => $t0, amount => -98, description => 'Something Else Entirely' },
		{ timestamp => $t0 + $day, amount => -60.00, description => 'Coffee Shop' },
	);
	my @cands3 = (
		{ uuid => 'ali3', timestamp => $t0 + $day, total => -63.10, vendor => 'alibaba', item => 'alibaba_cloud', app => 'x' },
		{ uuid => 'z8', timestamp => $t0 + 9 * $day, total => -98 },
	);
	Manager::bank_reconcile_match(\@lines3, \@cands3);
	ok(!$lines3[1]->{'near_match'}, 'a similar price with no shared words is not paired');
}

# --- settled amount rescale keeps the sums -----------------------------------
{
	my $row = { uuid => 'ali1', type => 'transaction', movement => 'expense', account => 'koho',
		amount => -63.10, tax => '', aux => '', total => -63.10, data => '', taxes => '' };
	my $fig = Manager::bank_transaction_rescale($row, -62.29, { at => 1, amount => -62.29, source => 'test' });
	ok(!$fig->{'error'}, 'the no-tax reconcile row rescales');
	is($fig->{'total'}, -62.29, 'the settled total lands');
	is($fig->{'amount'}, -62.29, 'the amount follows when there is no tax');

	my $data = encode_json({ expense => {
		totals => { amount => -130.93, tax => -17.69, aux => 0, total => -148.62 },
		line1 => { item => 'plan', amount => -100, tax => -13, aux => 0, total => -113 },
		line2 => { item => 'credits', amount => -30.93, tax => -4.69, aux => 0, total => -35.62 },
	} });
	my $trow = { uuid => 't1', type => 'transaction', movement => 'expense', account => 'koho',
		amount => -130.93, tax => -17.69, aux => 0, total => -148.62, data => $data,
		taxes => encode_json([ { code => 'HST', amount => 17.69 } ]) };
	my $tfig = Manager::bank_transaction_rescale($trow, -140.00, { at => 1 });
	ok(!$tfig->{'error'}, 'the taxed multi-line row rescales');
	is($tfig->{'total'}, -140.00, 'the lines still sum to the settled total');
	is(sprintf('%.2f', $tfig->{'amount'} + $tfig->{'tax'} + $tfig->{'aux'}), sprintf('%.2f', $tfig->{'total'}), 'amount plus tax plus aux still equals the total');
	my $tdata = decode_json($tfig->{'data'});
	my $lines_sum = 0;
	my $amount_sum = 0;
	my $tax_sum = 0;
	foreach my $k (keys %{$tdata->{'expense'}}) {
		next if $k eq 'totals';
		$lines_sum += $tdata->{'expense'}->{$k}->{'total'};
		$amount_sum += $tdata->{'expense'}->{$k}->{'amount'};
		$tax_sum += $tdata->{'expense'}->{$k}->{'tax'};
	}
	is(sprintf('%.2f', $lines_sum), '-140.00', 'the item lines sum to the new total');
	is(sprintf('%.2f', $amount_sum), sprintf('%.2f', $tfig->{'amount'}), 'the item amounts sum to the row amount');
	is(sprintf('%.2f', $tax_sum), sprintf('%.2f', $tfig->{'tax'}), 'the item taxes sum to the row tax');
	is($tdata->{'expense'}->{'totals'}->{'total'}, -140, 'the totals block is rebuilt from the lines');
	my $entries = decode_json($tfig->{'taxes'});
	my $entry_sum = 0;
	$entry_sum += ($_->{'amount'} || 0) for @{$entries};
	is(sprintf('%.2f', $entry_sum), sprintf('%.2f', abs($tfig->{'tax'})), 'the coded tax snapshot sums to the row tax');

	my $bad = Manager::bank_transaction_rescale($row, 62.29, undef);
	ok($bad->{'error'}, 'a settled amount pointing the other way is refused');
	my $zero = Manager::bank_transaction_rescale({ total => 0 }, -5, undef);
	ok($zero->{'error'}, 'a row with no total is refused');
}

# --- applying a settled amount updates row, mirror and children --------------
{
	my @updates;
	my @ledger_edits;
	my $appt_row = { uuid => 'ali1', type => 'transaction', movement => 'expense', account => 'koho', app => 'artificial_intelligence',
		amount => -63.10, tax => '', aux => '', total => -63.10, data => '', taxes => '' };
	my @child_rows = (
		{ uuid => 'child1', type => 'purchase', source_uuid => 'ali1', amount => -63.10, tax => 0, aux => 0, total => -63.10, taxes => '' },
	);
	no warnings 'redefine';
	local *subs::db_query = sub {
		my ($sql) = @_;
		package RowSet;
		sub hashes { my $self = shift; return $self->{'rows'} }
		package main;
		return bless { rows => ($sql =~ /source_uuid/ ? \@child_rows : [ $appt_row ]) }, 'RowSet';
	};
	local *subs::db_update = sub { my ($table, $fields, $where) = @_; push @updates, { table => $table, fields => { %{$fields} }, where => { %{$where} } }; return 1 };
	local *Manager::appointment_edit_ledger = sub { my ($c, $before, $sdata) = @_; push @ledger_edits, { %{$sdata} }; return 1 };
	local *subs::cache_delete = sub { return 1 };
	local $gb::budget_modes = {};
	my $res = Manager::bank_transaction_amount_update('ali1', -62.29, 'koho-screen');
	is($res->{'ok'}, 1, 'the settled amount applies');
	is($res->{'old_total'}, -63.10, 'the old total rides back for the log');
	is($ledger_edits[0]->{'total'}, -62.29, 'the warehouse mirror edit carries the new total');
	my ($main_upd) = grep { $_->{'where'}->{'uuid'} eq 'ali1' } @updates;
	is($main_upd->{'fields'}->{'amount'}, -62.29, 'the appointment amount moves');
	is($main_upd->{'fields'}->{'total'}, -62.29, 'the appointment total moves');
	my ($child_upd) = grep { $_->{'where'}->{'uuid'} eq 'child1' } @updates;
	is($child_upd->{'fields'}->{'total'}, -62.29, 'the child purchase row rescales with its parent');
}

# --- ledger check suggestions carry dates, newest first ----------------------
{
	my @written2;
	my $day = 86400000;
	my $t0 = 1797500000000;
	no warnings 'redefine';
	local *subs::accessibility_for = sub { return { apps => [ { package => 'ca.koho', label => 'Koho', mode => 'ledger', account => 'koho' } ] } };
	local *subs::accessibility_account_for = sub { return 'koho' };
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::accessibility_suggestions_write = sub { push @written2, $_[0]; return 1 };
	local *Manager::bank_reviewed_read = sub { return {} };
	local *Manager::bank_reconcile_result = sub {
		return {
			lines => [
				{ timestamp => $t0 + $day, amount => -62.29, description => 'Alibaba Cloud', movement => 'expense', app_default => 'koho',
					near_match => { uuid => 'ali1', total => -63.10, timestamp => $t0 }, near_kind => 'sequence' },
				{ timestamp => $t0 + 3 * $day, amount => -5, description => 'Coffee', movement => 'expense', app_default => 'koho' },
			],
			outstanding => [ { uuid => 'old1', total => -10, timestamp => $t0 - 30 * $day } ],
			matched_count => 0, unmatched_count => 1, covered_count => 0, near_count => 1,
			delta_defined => 0, delta => undef, statement_balance => '', ledger_balance => 0,
		};
	};
	my $res = Manager::accessibility_ledger_check({ package => 'ca.koho', text => "December 20, 2026\nAlibaba Cloud 9:08 pm \x{2022} Other \$62.29\n", account => 'koho', snapshot_at => $t0 });
	is($res->{'ok'}, 1, 'the check with a near match runs');
	is($res->{'near_count'}, 1, 'the near count rides in the payload');
	is($res->{'ledger_only_count'}, 1, 'ledger-only rows are counted, not suggested');
	is(scalar @{$res->{'suggestions'}}, 2, 'only actionable suggestions are offered');
	is($res->{'suggestions'}->[0]->{'kind'}, 'record_line', 'the newest suggestion comes first');
	is($res->{'suggestions'}->[1]->{'kind'}, 'update_line', 'the settled amount is offered as an update');
	like($res->{'suggestions'}->[1]->{'detail'}, qr/settled -62\.29/, 'the update detail shows the settled amount');
	like($res->{'suggestions'}->[1]->{'detail'}, qr/recorded .* -63\.10/, 'the update detail shows the recorded amount');
	ok(length($res->{'suggestions'}->[1]->{'date'}) && length($res->{'suggestions'}->[1]->{'recorded_date'}), 'the update carries both dates');
	is($res->{'suggestions'}->[1]->{'line'}->{'uuid'}, 'ali1', 'the update names the recorded transaction');
	is_deeply([ map { $_->{'id'} } @{$res->{'suggestions'}->[1]->{'actions'}} ], [ 'update', 'record', 'dismiss' ], 'the update offers Update, Record and Dismiss');
	ok(length($res->{'suggestions'}->[0]->{'date'}), 'the record suggestion carries its date');
}

# --- sign-flipped pairs ------------------------------------------------------
{
	my $day = 86400000;
	my $t0 = 1797500000000;
	my @lines = (
		{ timestamp => $t0, amount => -10, description => 'Coffee' },
		{ timestamp => $t0 + $day, amount => 15.39, description => 'Cover Funds Used' },
		{ timestamp => $t0 + $day + 3600000, amount => 5.31, description => 'Cover Funds Used' },
		{ timestamp => $t0 + 2 * $day, amount => -20, description => 'Books' },
	);
	my @cands = (
		{ uuid => 'a1', timestamp => $t0, total => -10 },
		{ uuid => 'cov1', timestamp => $t0 + $day, total => -15.39, vendor => 'koho', item => 'pay_later' },
		{ uuid => 'cov2', timestamp => $t0 + $day + 3600000, total => -5.31, vendor => 'koho', item => 'pay_later_fee' },
		{ uuid => 'b1', timestamp => $t0 + 2 * $day, total => -20 },
	);
	my $out = Manager::bank_reconcile_match(\@lines, \@cands);
	is($lines[1]->{'near_match'}->{'uuid'}, 'cov1', 'a flipped line pairs in sequence with its recorded payment');
	is($lines[2]->{'near_match'}->{'uuid'}, 'cov2', 'the second flipped line pairs in order too');
	is($lines[1]->{'near_kind'}, 'flipped', 'the pairing is marked as sign-flipped');
	is(scalar @{$out}, 0, 'flipped pairs leave nothing outstanding');

	my @lines3 = (
		{ timestamp => $t0, amount => -10, description => 'Coffee' },
		{ timestamp => $t0 + $day, amount => 15.39, description => 'Cover Funds Used' },
		{ timestamp => $t0 + 2 * $day, amount => -20, description => 'Books' },
	);
	my @cands3 = (
		{ uuid => 'a3', timestamp => $t0, total => -10 },
		{ uuid => 'cov3', timestamp => $t0 + $day, total => -99.99, vendor => 'koho', item => 'pay_later' },
		{ uuid => 'b3', timestamp => $t0 + 2 * $day, total => -20 },
	);
	Manager::bank_reconcile_match(\@lines3, \@cands3);
	ok(!$lines3[1]->{'near_match'}, 'a flipped pair with different absolute amounts is not paired');
}

{
	my @updates;
	my $appt_row = { uuid => 'cov1', type => 'transaction', movement => 'payment', account => 'koho', app => 'koho',
		amount => -15.39, tax => '', aux => '', total => -15.39, data => '' };
	no warnings 'redefine';
	local *subs::db_query = sub {
		package RowSet2;
		sub hashes { my $self = shift; return $self->{'rows'} }
		package main;
		return bless { rows => [ $appt_row ] }, 'RowSet2';
	};
	local *subs::db_update = sub { my ($table, $fields, $where) = @_; push @updates, { table => $table, fields => { %{$fields} }, where => { %{$where} } }; return 1 };
	local *subs::cache_delete = sub { return 1 };
	local $gb::budget_modes = {};
	my $res = Manager::bank_transaction_mark_reconciled('cov1', 'koho-screen');
	is($res->{'ok'}, 1, 'the flipped row can be marked reconciled');
	ok(exists $updates[0]->{'fields'}->{'data'} && !exists $updates[0]->{'fields'}->{'total'}, 'marking stamps the row and touches no figures');
	my $stamp = decode_json($updates[0]->{'fields'}->{'data'});
	is($stamp->{'reconciled'}->{'amount'}, -15.39, 'the stamp keeps the recorded amount');
	ok($stamp->{'reconciled'}->{'sign_flipped'}, 'the stamp says why');
}

{
	my @written3;
	my $day = 86400000;
	my $t0 = 1797500000000;
	no warnings 'redefine';
	local *subs::accessibility_for = sub { return { apps => [ { package => 'ca.koho', label => 'Koho', mode => 'ledger', account => 'koho' } ] } };
	local *subs::accessibility_account_for = sub { return 'koho' };
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::accessibility_suggestions_write = sub { push @written3, $_[0]; return 1 };
	local *Manager::bank_reviewed_read = sub { return {} };
	local *Manager::bank_reconcile_result = sub {
		return {
			lines => [
				{ timestamp => $t0 + $day, amount => 15.39, description => 'Cover Funds Used', movement => 'income', app_default => 'koho',
					near_match => { uuid => 'cov1', total => -15.39, timestamp => $t0 + $day }, near_kind => 'flipped' },
			],
			outstanding => [], matched_count => 0, unmatched_count => 0, covered_count => 0, near_count => 1,
			delta_defined => 0, delta => undef, statement_balance => '', ledger_balance => 0,
		};
	};
	my $res = Manager::accessibility_ledger_check({ package => 'ca.koho', text => "December 9, 2026\nCover Funds Used 9:15 am \x{2022} Other +\$15.39\n", account => 'koho', snapshot_at => $t0 });
	is($res->{'suggestions'}->[0]->{'kind'}, 'update_line', 'a flipped pair is offered as an update suggestion');
	ok($res->{'suggestions'}->[0]->{'flipped'}, 'the suggestion is marked flipped');
	like($res->{'suggestions'}->[0]->{'title'}, qr/Sign differs/, 'the title says the sign differs');
	like($res->{'suggestions'}->[0]->{'detail'}, qr/same amount, opposite sign/, 'the detail explains the pairing');
	is_deeply([ map { $_->{'id'} } @{$res->{'suggestions'}->[0]->{'actions'}} ], [ 'mark', 'dismiss' ], 'a flipped pair offers Mark reconciled and Dismiss');
}

# --- manual check captures a fresh frame via context --------------------------
{
	my @methods;
	my @written4;
	no warnings 'redefine';
	local *subs::device_setter = sub { return 'mobile' };
	local *subs::accessibility_for = sub { return { apps => [ { package => 'ca.koho', label => 'Koho', mode => 'ledger', account => 'koho' } ] } };
	local *subs::accessibility_account_for = sub { return 'koho' };
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::rightNow = sub { return 1798100000000 };
	local *subs::log_writer = sub { return 1 };
	local *subs::accessibility_suggestions_write = sub { push @written4, $_[0]; return 1 };
	local *subs::accessibility_bridge_call = sub {
		my ($method) = @_;
		push @methods, $method;
		return { ok => 1, result => { package => 'ca.koho', captured_at => 1798050000000,
			text => "December 19, 2026\nAlibaba Cloud 9:08 pm \x{2022} Other \$62.29\n" } }
			if $method eq 'accessibility.context';
		return { ok => 1, result => { snapshot => { package => 'ca.koho', at => 1797000000000, text => 'stale' } } };
	};
	local *Manager::bank_reconcile_result = sub {
		my ($account, $lines) = @_;
		return { lines => $lines, outstanding => [], matched_count => 0, unmatched_count => scalar(@{$lines}),
			covered_count => 0, delta_defined => 0, delta => undef, statement_balance => '', ledger_balance => 0 };
	};
	my $res = Manager::accessibility_ledger_check({ package => 'ca.koho', account => 'koho' });
	is($res->{'ok'}, 1, 'the manual check runs from a fresh context capture');
	is($methods[0], 'accessibility.context', 'context is asked before the ring snapshot');
	is($res->{'snapshot_at'}, 1798050000000, 'the fresh capture time rides in the payload');
	is($res->{'lines_count'}, 1, 'the fresh frame feeds the parser');
}

# --- ledger-only row explains a balance delta -------------------------------
{
	my @written5;
	my $day = 86400000;
	my $t0 = 1797500000000;
	no warnings 'redefine';
	local *subs::accessibility_for = sub { return { apps => [ { package => 'ca.libro.android', label => 'Libro', mode => 'ledger', account => 'libro_chequing' } ] } };
	local *subs::accessibility_account_for = sub { return 'libro_chequing' };
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::log_writer = sub { return 1 };
	local *subs::accessibility_suggestions_write = sub { push @written5, $_[0]; return 1 };
	local *Manager::bank_reviewed_read = sub { return {} };
	local *Manager::bank_reconcile_result = sub {
		return {
			lines => [],
			outstanding => [ { uuid => 'coffee1', total => -3, timestamp => $t0 + 2 * $day, vendor => 'the_cottage', app => 'coffee' } ],
			accounts => [ 'libro_chequing', 'cash', 'koho' ],
			last_inventory_time => $t0,
			matched_count => 10, unmatched_count => 0, covered_count => 0, near_count => 0,
			delta_defined => 1, delta => 3, statement_balance => 6.44, ledger_balance => 3.44,
		};
	};
	my $res = Manager::accessibility_ledger_check({ package => 'ca.libro.android', text => "Dec 18, 2026\nCoffee-\$3.00\$6.44\n", account => 'libro_chequing', snapshot_at => $t0 });
	is($res->{'ok'}, 1, 'the delta check runs');
	is($res->{'delta'}, 3, 'the balance delta is rounded to cents');
	is(scalar @{$res->{'suggestions'}}, 1, 'a ledger-only row explains the delta instead of a bare card');
	my $s = $res->{'suggestions'}->[0];
	is($s->{'kind'}, 'ledger_only', 'the row is offered as a ledger-only suggestion');
	like($s->{'title'}, qr/Not on Libro: The Cottage -3\.00/, 'the title names the account, row and amount');
	like($s->{'detail'}, qr/move to:/, 'the detail says the account buttons are moves');
	is($s->{'line'}->{'uuid'}, 'coffee1', 'the suggestion names the recorded row');
	is_deeply([ map { $_->{'id'} } @{$s->{'actions'}} ], [ 'move', 'move', 'dismiss' ], 'the row offers a move per other account and Dismiss');
	is_deeply([ map { $_->{'app'} } grep { $_->{'id'} eq 'move' } @{$s->{'actions'} } ], [ 'cash', 'koho' ], 'the move buttons name the other house accounts');
}

{
	my $store = { account => 'libro_chequing', source => 'libro-screen', delta_defined => 1, delta => 3, statement_balance => 6.44, count => 1,
		suggestions => [ { id => 'led:1', fingerprint => 'fp1', kind => 'ledger_only', account => 'libro_chequing',
			line => { uuid => 'coffee1', total => -3, timestamp => 1 }, actions => [] } ] };
	my (@moves, @reviewed);
	no warnings 'redefine';
	local *subs::accessibility_suggestions_read = sub { return decode_json(encode_json($store)) };
	local *subs::accessibility_suggestions_write = sub { $store = $_[0]; return 1 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *Manager::bank_transaction_account_update = sub { my ($uuid, $target, $src) = @_; push @moves, [ $uuid, $target, $src ]; return { ok => 1, uuid => $uuid, account => $target } };
	local *Manager::bank_reviewed_add = sub { push @reviewed, $_[0]; return 1 };
	my $res = Manager::accessibility_suggestions_act('led:1', 'move', { app => 'cash' });
	is($res->{'ok'}, 1, 'a ledger-only row can be moved from the companion');
	is($res->{'moved'}, 1, 'the move is reported');
	is_deeply($moves[0], [ 'coffee1', 'cash', 'libro-screen' ], 'the move names the row and target account');
	is($res->{'suggestions'}->{'count'}, 0, 'the moved suggestion leaves the list');
	ok((grep { $_ eq 'fp1' } @reviewed), 'the moved row fingerprint is remembered');

	@reviewed = ();
	$store = { account => 'libro_chequing', source => 'libro-screen', delta_defined => 1, delta => 3, statement_balance => 6.44, count => 1,
		suggestions => [ { id => 'led:2', fingerprint => 'fp2', kind => 'ledger_only', account => 'libro_chequing',
			line => { uuid => 'coffee1', total => -3, timestamp => 1 }, actions => [] } ] };
	my $dis = Manager::accessibility_suggestions_act('led:2', 'dismiss');
	is($dis->{'ok'}, 1, 'dismissing a ledger-only row runs');
	is($dis->{'suggestions'}->{'count'}, 0, 'the dismissed row leaves the list');
	my $bfp = subs::md5_sum(join '|', 'balance_delta', 'libro_chequing', '3.00', '6.44');
	ok((grep { $_ eq $bfp } @reviewed), 'dismissing also settles the matching difference card');
}

# --- moving a recorded row to another account -------------------------------
{
	my (@updates, @edits, @logs);
	my $parent = { uuid => 'coffee1', app => 'coffee', type => 'transaction', movement => 'expense', account => 'libro_chequing', total => -3, amount => -3 };
	my @children = ( { uuid => 'child1', source_uuid => 'coffee1', type => 'purchase', account => 'libro_chequing' } );
	no warnings 'redefine';
	local *subs::unformat_name = sub { my $s = shift || ''; $s = lc $s; $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_|_$//g; return $s };
	local *subs::db_query = sub {
		my ($sql) = @_;
		package MoveRows;
		sub hashes { return $_[0]->{'rows'} }
		package main;
		if ($sql =~ /from settings/) { return bless { rows => [ { app => 'cash' }, { app => 'libro_chequing' } ] }, 'MoveRows'; }
		if ($sql =~ /from warehouse where kind='money' and account is not null/) { return bless { rows => [ { account => 'koho' } ] }, 'MoveRows'; }
		if ($sql =~ /source_uuid=\?/) { return bless { rows => \@children }, 'MoveRows'; }
		return bless { rows => [ $parent ] }, 'MoveRows';
	};
	local *subs::db_update = sub { my ($table, $fields, $where) = @_; push @updates, { fields => { %{$fields} }, where => { %{$where} } }; return 1 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *Manager::appointment_edit_ledger = sub { my ($c, $before, $sdata) = @_; push @edits, { %{$sdata} }; return 1 };
	local *Manager::appointment_log_record = sub { push @logs, $_[0]; return 1 };
	local *subs::cache_delete = sub { return 1 };
	local $gb::budget_modes = {};
	my $res = Manager::bank_transaction_account_update('coffee1', 'cash', 'companion');
	is($res->{'ok'}, 1, 'a recorded row can move to another account');
	is($res->{'account'}, 'cash', 'the target account rides back');
	is($res->{'old_account'}, 'libro_chequing', 'the old account rides back');
	my ($p_upd) = grep { ($_->{'where'}->{'uuid'} || '') eq 'coffee1' } @updates;
	is($p_upd->{'fields'}->{'account'}, 'cash', 'the appointment account moves');
	is($edits[0]->{'account'}, 'cash', 'the warehouse mirror edit carries the new account');
	my ($c_upd) = grep { ($_->{'where'}->{'uuid'} || '') eq 'child1' } @updates;
	is($c_upd->{'fields'}->{'account'}, 'cash', 'the child purchase row follows');
	is($logs[0]->{'source'}, 'reconcile', 'the move is logged as a reconcile edit');
	my $bad = Manager::bank_transaction_account_update('coffee1', 'nowhere', 'companion');
	ok($bad->{'error'}, 'an account the house does not know is refused');
	$parent->{'movement'} = 'transfer';
	my $tr = Manager::bank_transaction_account_update('coffee1', 'cash', 'companion');
	ok($tr->{'error'}, 'a transfer is not moved on one end');
}

# --- routes, templates and companion hooks -----------------------------------
{
	my %routes = map { $_->[2] => [ $_->[1], $_->[3] ] } JawnOS::Routes::manager_help->routes;
	is_deeply($routes{'/manager/accessibility/ledger/check'}, [ 'post', 'action_37757' ], 'the ledger check route is registered');
	is_deeply($routes{'/manager/accessibility/suggestions/act'}, [ 'post', 'action_37758' ], 'the suggestion action route is registered');
}
my $ctl = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
like($ctl, qr/sub action_37723\b[\s\S]*suggestions[\s\S]*sub action_37724\b/, 'the companion bubble poll carries suggestions');
like($ctl, qr/sub action_37757\b/, 'the check action exists');
like($ctl, qr/sub action_37758\b/, 'the suggestion action exists');
my $tpl = read_file("$root/templates/manager.html.ep");
like($tpl, qr/class="thejawn_suggestions_badge"/, 'the companion has the quiet suggestion badge');
like($tpl, qr/class="thejawn_suggestions"/, 'the companion has the suggestions panel');
my $js = js_source('public/js/manager/thejawn_companion.js');
like($js, qr#/manager/accessibility/suggestions/act#, 'the panel posts suggestion actions');
like($js, qr/thejawn_companion_has_suggestions/, 'the companion gets the has-suggestions class');
like($js, qr/disposition = 'hold'/, 'a waiting suggestion keeps the speech bubble out of the way');
like($js, qr/op === 'move'/, 'the companion reports a moved row');
my $cfg_tpl = read_file("$root/templates/configure/accessibility_list.html.ep");
like($cfg_tpl, qr/class="accessibility_app_account"/, 'the Configure pill has the tracked app account field');
like($cfg_tpl, qr/class="accessibility_ledger_check"/, 'the Configure pill has Check ledger now');
my $cfg_js = read_file("$root/public/js/manager/configure/17_accessibility.js");
like($cfg_js, qr#/manager/accessibility/ledger/check#, 'the pill posts the manual ledger check');
require "$root/perl/help.pl";
my $topic = help::get('configure');
my $body = join ' ', @{ $topic->{'body'} || [] };
like($body, qr/Suggested actions/, 'the Configure help explains the companion suggestions');
like($body, qr/libro_chequing/, 'the Configure help names the ledger account field');
like($body, qr/ledger row inside the on-screen date range/, 'the Configure help explains the ledger-only row suggestion');
like(read_file("$root/perl/Alarm.pl"), qr/accessibility_watcher/, 'the phone alarm tick runs the accessibility watcher');

done_testing();
