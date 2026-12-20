# tests-for: lib/JawnOS/Domain/Ai3.pm lib/JawnOS/Domain/Loader.pm templates/apps/intelligence/cost.html.ep templates/configure/plat_setting_list.html.ep perl/help/topics_apps.pl perl/help/topics_functions.pl
# covers:    converting Alibaba Token Plan Credits at the plan's $43/200,000
#            rate through USD to the house currency, so the Cost chart and the
#            All providers total show real cash in CAD.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

subs::preload($_) for qw(crypto_rates_read crypto_report_currency exchange_rate);
subs::preload($_) for qw(ai_providers ai_subscription_plan ai_currency_rate currency_options currency_amount_base);
subs::preload($_) for qw(ai_spend_since ai_spend_buckets ai_spend_roles ai_spend_minute_ms ai_spend_minute_key ai_spend_sessions ai_spend_daily_buckets ai_spend_daily_roles ai_spend_daily_since ai_balance_external_daily ai_balance_fall ai_token_price ai_balance_runway_words ai_balance_runway_at_label ai_balance_role_label ai_balance_active_html ai_balance_roles_html);
subs::preload($_) for qw(ai_balance_chart ai_balance_window ai_balance_buckets ai_balance_edges ai_balance_external ai_balance_projection ai_balance_projection_rate ai_balance_period_label ai_window_span_ms ai_window_bucket_count ai_balance_period_end ai_balance_sparkline ai_balance_bars ai_local_midnight_ms ai_minute_key ai_balance_span_label);

# ---- Credits -> plan USD -> CAD ---------------------------------------------
{
	local *subs::crypto_report_currency = sub { 'CAD' };
	local *subs::exchange_rate = sub { return ($_[0] eq 'USD' && $_[1] eq 'CAD') ? 1.4 : undef };
	is(subs::ai_currency_rate('CREDITS', 'CREDITS'), 1, 'Credits are already Credits');
	cmp_ok(abs(subs::ai_currency_rate('CREDITS', 'USD') - 0.000215), '<', 1e-12,
		'a Credit is $0.000215 on the $43 for 200,000 Credits plan');
	cmp_ok(abs(subs::ai_currency_rate('CREDITS', 'CAD') - (0.000215 * 1.4)), '<', 1e-12,
		'and converts through USD to the house currency');
	ok(!defined subs::ai_currency_rate('CREDITS', 'XYZ'), 'an unknown currency has no Credits rate');
	cmp_ok(abs(subs::currency_amount_base(200000, 'CREDITS', 'CAD') - 60.2), '<', 1e-9,
		'200,000 Credits is $43 USD or 60.20 CAD at 1.4');
	is(subs::currency_amount_base(70, 'USD', 'CAD'), 98, 'fiat conversion still uses the fiat rate');
}

# ---- the picker keeps Credits as a unit -------------------------------------
{
	local *subs::crypto_report_currency = sub { 'CAD' };
	local *subs::crypto_rates_read = sub {
		return { base => 'CAD', at => 1, rates => { CAD => 1, USD => 1.4, EUR => 1.55 } };
	};
	local *subs::exchange_rate = sub { return ($_[0] eq 'USD' && $_[1] eq 'CAD') ? 1.4 : undef };
	my ($base, $codes) = subs::currency_options('CREDITS');
	is($base, 'CAD', 'the picker names the house currency');
	is($codes->[0]->{'code'}, 'CAD', 'which is the first option');
	is($codes->[1]->{'code'}, 'CREDITS', 'Credits sit beside it for a Credits balance');
	my ($credits) = grep { $_->{'code'} eq 'CREDITS' } @{$codes};
	my $base_per_credit = 0.000215 * 1.4;
	cmp_ok(abs($credits->{'rate'} - (1 / $base_per_credit)), '<', 1e-6,
		'with the rate in Credits per one base unit');
	my ($usd_base, $usd_codes) = subs::currency_options('USD');
	ok(!grep({ $_->{'code'} eq 'CREDITS' } @{$usd_codes}),
		'a fiat balance does not offer Credits as a currency');
}

# ---- the balance chart converts the subscription and includes it in All ----
{
	my $now = 1_700_000_000_000;
	my $H = 3600 * 1000;
	my @credit = (
		{ t => $now - 48 * $H, v => 20000, c => 'CREDITS' },
		{ t => $now - 25 * $H, v => 19000, c => 'CREDITS' },
		{ t => $now - 12 * $H, v => 18000, c => 'CREDITS' },
		{ t => $now,           v => 17000, c => 'CREDITS' },
	);
	my @usd = (
		{ t => $now - 48 * $H, v => 100, c => 'USD' },
		{ t => $now - 25 * $H, v => 90,  c => 'USD' },
		{ t => $now - 12 * $H, v => 80,  c => 'USD' },
		{ t => $now,           v => 70,  c => 'USD' },
	);
	my $report = {
		at => $now,
		rows => [
			{ provider => 'alibaba_subscription', label => 'Alibaba (subscription)', available => 17000, currency => 'CREDITS' },
			{ provider => 'deepseek', label => 'DeepSeek', available => 70, currency => 'USD' },
		],
		history => { alibaba_subscription => \@credit, deepseek => \@usd },
	};
	local *subs::crypto_report_currency = sub { 'CAD' };
	local *subs::exchange_rate = sub { return ($_[0] eq 'USD' && $_[1] eq 'CAD') ? 1.4 : undef };
	local *subs::ai_spend_since = sub { undef };
	local *subs::ai_spend_buckets = sub { {} };
	local *subs::ai_spend_roles = sub { {} };
	local *subs::ai_spend_sessions = sub { {} };

	my $chart = subs::ai_balance_chart($report, $now);
	my %by = map { ($_->{'provider'} || '') => $_ } @{$chart->{'series'}};
	ok($by{'alibaba_subscription'}, 'the subscription is charted');
	is($by{'alibaba_subscription'}->{'source_currency'}, 'CREDITS', 'its source stays Credits');
	is($by{'alibaba_subscription'}->{'currency'}, 'CAD', 'and the chart converts it to the house currency');
	ok($by{'alibaba_subscription'}->{'converted'}, 'marked converted');
	cmp_ok(abs($by{'alibaba_subscription'}->{'available'} - (17000 * 0.000215 * 1.4)), '<', 0.001,
		'remaining Credits become CAD at the plan rate and USD/CAD');
	is_deeply($chart->{'unconverted'}, [], 'nothing is left unconverted');
	ok($by{'__all'}, 'All providers totals the accounts');
	cmp_ok(abs($by{'__all'}->{'available'} - ((17000 * 0.000215 + 70) * 1.4)), '<', 0.001,
		'and includes the converted subscription beside the USD balance');
	is($by{'__all'}->{'currency'}, 'CAD', 'the total is in the house currency');
	my $line = $by{'alibaba_subscription'}->{'windows'}->{'1d'}->{'line'};
	cmp_ok($line->{'change'}, '>', 0, 'the subscription line falls in CAD');
	my $bars = $by{'alibaba_subscription'}->{'windows'}->{'1d'}->{'bars'};
	cmp_ok($bars->{'total'}, '>', 0, 'and its bars are priced in CAD too');
}

# ---- with no USD rate the Credits stay in Credits and sit out the total -----
{
	my $now = 1_700_000_000_000;
	my $H = 3600 * 1000;
	my @credit = (
		{ t => $now - 25 * $H, v => 19000, c => 'CREDITS' },
		{ t => $now,           v => 17000, c => 'CREDITS' },
	);
	my $report = {
		at => $now,
		rows => [ { provider => 'alibaba_subscription', label => 'Alibaba (subscription)', available => 17000, currency => 'CREDITS' } ],
		history => { alibaba_subscription => \@credit },
	};
	local *subs::crypto_report_currency = sub { 'CAD' };
	local *subs::exchange_rate = sub { undef };
	local *subs::ai_spend_since = sub { undef };
	local *subs::ai_spend_buckets = sub { {} };
	local *subs::ai_spend_roles = sub { {} };
	local *subs::ai_spend_sessions = sub { {} };

	my $chart = subs::ai_balance_chart($report, $now);
	is(scalar @{$chart->{'series'}}, 1, 'an account with no USD rate keeps the total away');
	is($chart->{'series'}->[0]->{'currency'}, 'CREDITS', 'the subscription keeps its Credits line');
	ok(!$chart->{'converted'}, 'without claiming a conversion');
	is_deeply($chart->{'unconverted'}, ['CREDITS'], 'and names the missing rate');
}

# ---- source wiring -----------------------------------------------------------
use File::Slurp qw(read_file);
my $root = "$FindBin::Bin/..";
my $ai3 = read_file("$root/lib/JawnOS/Domain/Ai3.pm");
like($ai3, qr/sub ai_currency_rate\b/, 'the shared rate helper exists');
like($ai3, qr/from eq 'CREDITS'/, 'it treats Credits as plan money');
like($ai3, qr/my \$rate = \(\$from eq \$base\) \? 1 : &ai_currency_rate/, 'the chart converts through the helper');
like($ai3, qr/currency_options/, 'the picker offers Credits as a unit');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/\bai_currency_rate\b/, 'the domain loader maps the rate helper');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/converts through USD to the house currency/, 'the Intelligence help says Credits are converted to the house currency');
my $functions = read_file("$root/perl/help/topics_functions.pl");
like($functions, qr/converted to the house currency/, 'the Platform help says the plan is converted to the house currency');
my $plat = read_file("$root/templates/configure/plat_setting_list.html.ep");
like($plat, qr/alibaba_access_key_id/, 'the AccessKey lives under the Alibaba key in Plat');

done_testing();
