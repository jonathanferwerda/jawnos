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

# --- suggestion actions -------------------------------------------------------
{
	my $store = {
		account => 'libro_chequing', count => 1,
		suggestions => [ {
			id => 'rec:1', kind => 'record_line', account => 'libro_chequing',
			title => 'Record expense: Service Fee', amount => -4, movement => 'expense',
			line => { timestamp => 123, description => 'Service Fee', amount => -4, movement => 'expense',
				app_default => 'libro_chequing', suggested_app => '', suggested_vendor => '', suggested_item => '' },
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
	is($rec->{'suggestions'}->{'count'}, 0, 'the suggestion leaves the list');

	$store = { account => 'koho', count => 1, suggestions => [ { id => 'rec:2', kind => 'record_line', account => 'koho', actions => [] } ] };
	my $dis = Manager::accessibility_suggestions_act('rec:2', 'dismiss');
	is($dis->{'ok'}, 1, 'Dismiss runs');
	is($dis->{'dismissed'}, 1, 'it reports a dismissal');
	is($dis->{'suggestions'}->{'count'}, 0, 'dismissing removes the suggestion');
	my $gone = Manager::accessibility_suggestions_act('rec:2', 'record');
	is($gone->{'ok'}, 0, 'a stale suggestion is refused');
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
my $js = read_file("$root/public/js/manager/thejawn_companion.js");
like($js, qr#/manager/accessibility/suggestions/act#, 'the panel posts suggestion actions');
like($js, qr/thejawn_companion_has_suggestions/, 'the companion gets the has-suggestions class');
like($js, qr/disposition = 'hold'/, 'a waiting suggestion keeps the speech bubble out of the way');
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
like(read_file("$root/perl/Alarm.pl"), qr/accessibility_watcher/, 'the phone alarm tick runs the accessibility watcher');

done_testing();
