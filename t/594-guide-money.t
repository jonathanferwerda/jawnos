# tests-for: perl/gb/03_engines_and_tools.pl lib/JawnOS/Manager/Part29.pm perl/help.pl public/js/manager/help.js
# covers:    The Guide's money tool: a scoped-independent read of the Accounting
#           ledger. available and runway map to budget/runway, balance to
#           account_activity over every account, spend, bills and biggest to their
#           own routes, and crypto to the wallets or a named coin. The prompt
#           offers the tool and tells the model never to use find for money, so a
#           question such as "how much money do I have available" answers from the
#           ledger instead of falling to the record search. A provider balance
#           reads the synced AI report, and available/runway accept one account.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(decode_json);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';

my ($tool) = grep { ($_->{'name'} // '') eq 'money' } @gb::guide_tools;
ok($tool, 'the money tool is declared');
like($tool->{'desc'}, qr/available/i, 'it names the available figure');
like($tool->{'desc'}, qr/net worth/i, 'and the net worth figure');
like($tool->{'desc'}, qr/paid for what was paid/i, 'and the paid-out figure');
like($tool->{'desc'}, qr/carries the category/i, 'and the app/category filter');
like($tool->{'desc'}, qr/never use find/i, 'and steers away from find');

ok(help::live_verb_names()->{'money'}, 'the server allow-list offers money');
like(help::actions_prompt(undef, 0, ''), qr/"action":"money"/, 'the full Guide prompt names it');
like(help::actions_prompt(undef, 0, ''), qr/Never use find for money/i,
	'the rules keep money questions out of find');

package FakeMoneyController;
sub new { bless {}, shift }

package main;

my @calls;
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, { %{ $action || {} } };
	return { ok => 1, speech => 'SPEECH ' . (($action && $action->{'do'}) // '') };
};

sub run_money {
	my (%a) = @_;
	@calls = ();
	my $out = Manager::guide_verb_execute(FakeMoneyController->new, { action => 'money', %a });
	return ($out, $calls[-1]);
}

{
	my ($out, $call) = run_money(mode => 'available');
	is($out, 'SPEECH runway', 'available reads the runway');
	is($call->{'app'}, 'budget', 'available is a budget action');
	is($call->{'do'}, 'runway', 'available chooses runway');
	is($call->{'params'}{'display'}, 'runway', 'and asks for the runway view');
}
{
	my ($out, $call) = run_money(mode => 'balance');
	is($out, 'SPEECH account_balance', 'balance reads the account activity');
	is($call->{'do'}, 'account_balance', 'balance chooses account_balance');
	is($call->{'params'}{'display'}, 'account_activity', 'and the activity view');
	is($call->{'params'}{'accounts'}, '["all"]', 'and every account');
}
{
	my ($out, $call) = run_money(mode => 'balance', accounts => [ 'cash', 'libro chequing' ]);
	is($call->{'do'}, 'account_balance', 'a list of accounts reads the account activity');
	is_deeply(decode_json($call->{'params'}{'accounts'}), [ 'cash', 'libro_chequing' ],
		'and normalizes every named account to its ledger key');
}
{
	my ($out, $call) = run_money(mode => 'spend', period => 'week', vendor => 'Store');
	is($call->{'do'}, 'spend_summary', 'spend chooses the summary');
	is($call->{'params'}{'period'}, 'week', 'spend carries the period');
	is($call->{'params'}{'vendor'}, 'Store', 'and the vendor');
}
{
	my ($out, $call) = run_money(mode => 'spend', period => 'month', app => 'groceries');
	is($call->{'do'}, 'spend_summary', 'spend with an app chooses the summary');
	is($call->{'params'}{'app'}, 'groceries', 'and carries the app');
}
{
	my ($out, $call) = run_money(mode => 'paid', period => 'month', vendor => 'Hydro');
	is($call->{'do'}, 'payments', 'paid chooses the payments route');
	is($call->{'params'}{'period'}, 'month', 'paid carries the period');
	is($call->{'params'}{'vendor'}, 'Hydro', 'and the vendor');
}
{
	my ($out, $call) = run_money(mode => 'bills');
	is($call->{'do'}, 'bills_due', 'bills reads what is owed');
}
{
	my ($out, $call) = run_money(mode => 'biggest', period => 'year');
	is($call->{'do'}, 'biggest_expense', 'biggest reads the largest expense');
	is($call->{'params'}{'period'}, 'year', 'and carries its period');
}
{
	my ($out, $call) = run_money(mode => 'net_worth');
	is($call->{'do'}, 'balance_sheet', 'net worth reads the balance sheet');
	is($call->{'params'}{'display'}, 'balance_sheet', 'and the balance sheet view');
	is($call->{'params'}{'accounts'}, '["all"]', 'over every account');
}
{
	my ($out, $call) = run_money(mode => 'net worth');
	is($call->{'do'}, 'balance_sheet', 'a spaced net worth reads the balance sheet too');
}
{
	my ($out, $call) = run_money(mode => 'crypto');
	is($call->{'app'}, 'crypto', 'crypto switches to the crypto app');
	is($call->{'do'}, 'holdings', 'crypto reads the wallets');
}
{
	my ($out, $call) = run_money(mode => 'crypto', coin => 'BTC');
	is($call->{'do'}, 'rate', 'a named coin reads its rate');
	is($call->{'params'}{'coin'}, 'BTC', 'and carries the coin');
}
{
	my ($out, $call) = run_money(mode => 'nonsense');
	is($call->{'do'}, 'runway', 'an unknown mode falls back to available');
}
{
	my ($out, $call) = run_money(mode => 'available', account => 'libro chequing');
	is($call->{'do'}, 'runway', 'available with an account still reads the runway');
	is($call->{'params'}{'accounts'}, '["libro_chequing"]',
		'and narrows the cash to that one account');
}
{
	my ($out, $call) = run_money(mode => 'available');
	is($call->{'params'}{'accounts'}, '["all"]',
		'a bare available reads every account, not the app\'s saved scope');
}
{
	my ($out, $call) = run_money(mode => 'spend', period => 'this_year', app => 'cigarette');
	is($call->{'do'}, 'spend_summary', 'a category spend reads the summary');
	is($call->{'params'}{'app'}, 'cigarette', 'the category is carried as the app filter');
	ok(!exists $call->{'params'}{'vendor'}, 'and never as a vendor');
}
{
	# Provider balances are the AI accounts' own money, read from the synced
	# balance report rather than the Accounting ledger. Load Ai3 first so the
	# local stub is not replaced by the module's own definition on first use.
	&subs::preload('ai_balance_report');
	&subs::preload('currency_money');
	local *subs::ai_balance_report = sub {
		return {
			at => 1,
			rows => [
				{ provider => 'deepseek', label => 'DeepSeek', available => 12.5, currency => 'USD' },
				{ provider => 'opencode', label => 'OpenCode', available => undef, note => 'no Go allowance reported' },
			],
			history => {},
		};
	};
	@calls = ();
	my $out = Manager::guide_verb_execute(FakeMoneyController->new,
		{ action => 'money', mode => 'provider', account => 'DeepSeek' });
	like($out, qr/12\.50 USD/, 'provider speaks the deepseek balance');
	is(scalar @calls, 0, 'and never reaches the Accounting routes');
	my $noc = Manager::guide_verb_execute(FakeMoneyController->new,
		{ action => 'money', mode => 'provider', account => 'opencode' });
	like($noc, qr/not readable: no Go allowance reported/i,
		'a provider with no money balance says why');
	my $missing = Manager::guide_verb_execute(FakeMoneyController->new,
		{ action => 'money', mode => 'provider', account => 'nope' });
	like($missing, qr/no nope provider balance/i, 'an unknown provider is named');

	# A model that chose balance for a provider still reads the provider row
	# rather than asking the Accounting ledger for an account it does not keep.
	@calls = ();
	my $sent = Manager::guide_verb_execute(FakeMoneyController->new,
		{ action => 'money', mode => 'balance', account => 'deepseek' });
	like($sent, qr/12\.50 USD/, 'a provider name sent as a balance reads the provider balance');
	is(scalar @calls, 0, 'and never reaches the Accounting routes');
	my ($real) = run_money(mode => 'balance', account => 'cash');
	is($calls[-1]{'do'}, 'account_balance', 'a real account still reads the ledger');
}

done_testing();
