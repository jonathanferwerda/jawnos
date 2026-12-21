# tests-for: lib/JawnOS/Domain/Ai3.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/intelligence/cost.html.ep public/js/manager/intelligence.js perl/help/topics_apps.pl
# covers:    Alibaba Token Plan's manual Credits input: the estimated remaining
#            Credits from that reading and JawnOS's ledger, the CREDITS balance
#            row the Cost chart draws, the save route and input, and the help.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

require JawnOS::Domain::Device2;
require JawnOS::Domain::Ai3;

my $root = "$FindBin::Bin/..";

# ---- the ledger read since a timestamp -------------------------------------
{
	package CreditRows;
	sub new { bless { rows => $_[1] }, $_[0] }
	sub hashes { return $_[0]->{'rows'} }
	package main;
	no warnings 'redefine', 'once';
	my ($seen_sql, $seen_args);
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		# ai_subscription_cost reads the provider catalog, which may query
		# settings after the ledger read; capture only the ledger query.
		if (!defined $sql || $sql !~ /from ai_spend\b/) {
			return CreditRows->new([]);
		}
		$seen_sql = $sql;
		$seen_args = \@args;
		return CreditRows->new([
			{ model => 'qwen3.7-plus', tokens_in => 1_000_000, tokens_out => 1_000_000,
			  tokens_cached => 0, tokens_cache_write => 0, calls => 2 },
		]);
	};
	my $spend = subs::ai_subscription_spend(1700000000000, 'server_time');
	like($seen_sql, qr/and server_time >= \?/, 'the baseline read filters by server_time');
	is_deeply($seen_args, [ 'alibaba_subscription', 1700000000000 ], 'and passes the baseline instant');
	cmp_ok(abs($spend->{'totals'}->{'credits'} - 800), '<', 1e-9, 'the window prices at the plan rate');
	cmp_ok(abs($spend->{'totals'}->{'usd'} - 0.172), '<', 1e-9, 'and dollars');
}

# ---- the manual Credit balance ---------------------------------------------
{
	no warnings 'redefine', 'once';
	my @spend_calls;
	my %settings = (
		alibaba_subscription_credits => '200000',
		alibaba_subscription_credits_at => '1700000000000',
	);
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $settings{ $q->{'setting'} };
	};
	local *subs::ai_subscription_spend = sub {
		my ($since, $by) = @_;
		push @spend_calls, [ $since, $by ];
		return {
			models => [],
			totals => { tokens_in => 1, tokens_out => 1, calls => 1, credits => 37.5, usd => 0.0080625 },
			unpriced => [],
		};
	};
	my $balance = subs::ai_subscription_balance({ now => 1700000600000 });
	ok($balance->{'set'}, 'a saved console figure reads as set');
	is($balance->{'input_credits'}, 200000, 'the entered Credits are kept');
	is($balance->{'input_at'}, 1700000000000, 'with the instant it was entered');
	is($balance->{'used_credits'}, 37.5, 'JawnOS spend since then is subtracted');
	cmp_ok(abs($balance->{'remaining_credits'} - 199962.5), '<', 1e-9, 'leaving the estimated remaining Credits');
	cmp_ok(abs($balance->{'remaining_usd'} - 199962.5 * 0.000215), '<', 1e-9, 'and their plan value');
	is_deeply(\@spend_calls, [ [ 1700000000000, 'server_time' ] ],
		'the ledger is read from the baseline instant');

	# commas and quotes from a typed or selected value are accepted
	$settings{'alibaba_subscription_credits'} = ' "200,000" ';
	my $clean = subs::ai_subscription_balance({ now => 1700000600000 });
	is($clean->{'input_credits'}, 200000, 'a comma-formatted Credits figure is normalised');

	# no figure, or a malformed one, is not set and does not read the ledger
	@spend_calls = ();
	local *subs::ai_subscription_spend = sub { push @spend_calls, 1; return { totals => {} } };
	delete $settings{'alibaba_subscription_credits'};
	$settings{'alibaba_subscription_credits_at'} = '1700000000000';
	is(subs::ai_subscription_balance()->{'set'}, 0, 'no saved figure is unset');
	$settings{'alibaba_subscription_credits'} = 'not a number';
	is(subs::ai_subscription_balance()->{'set'}, 0, 'a malformed figure is unset');
	is_deeply(\@spend_calls, [], 'and neither reads the ledger');
}

# ---- the report carries the balance ----------------------------------------
{
	no warnings 'redefine', 'once';
	local *subs::ai_provider_registered = sub { return 1 };
	local *subs::ai_subscription_spend = sub {
		return { models => [], totals => { tokens_in => 0, tokens_out => 0, calls => 0, credits => 0, usd => 0 }, unpriced => [] };
	};
	local *subs::ai_subscription_balance = sub {
		return { set => 1, input_credits => 200000, remaining_credits => 199999, remaining_usd => 42.999785 };
	};
	my $report = subs::ai_subscription_report({ now => 1700000000000 });
	ok(ref $report->{'balance'} eq 'HASH', 'the subscription report carries the balance');
	is($report->{'balance'}->{'remaining_credits'}, 199999, 'with the estimated remaining Credits');
}

# ---- the synthetic balance row the chart draws -----------------------------
{
	no warnings 'redefine', 'once';
	my $written;
	local *subs::ai_balance_report = sub { return { at => 0, rows => [], history => {} } };
	local *subs::ai_key_settings = sub { return () };
	local *subs::settings_grabber = sub { return {} };
	local *subs::suds_grabber = sub { return 'suds' };
	local *subs::ai_ollama_source_explicit = sub { return 'local' };
	local *subs::ai_provider_registered = sub { return 1 };
	local *subs::ai_subscription_balance = sub {
		return { set => 1, input_credits => 200000, remaining_credits => 199900, credit_usd => 0.000215 };
	};
	local *subs::ai_balance_rows_merge = sub { my ($old, $new) = @_; return $new };
	local *subs::ai_balance_merge = sub { return {} };
	local *subs::ai_balance_fill_last_known = sub { return $_[0] };
	local *subs::ai_balance_push = sub { return 1 };
	local *subs::db_select_simple = sub { return CreditRows->new([]); };
	local *subs::db_insert = sub { my ($table, $row) = @_; $written = $row; return 1 };
	local *subs::db_update = sub { my ($table, $row, $where) = @_; $written = $row; return 1 };
	local *subs::db_query = sub { return CreditRows->new([]); };
	my $capture = subs::ai_balance_capture();
	ok($capture, 'the capture runs');
	ok($written && ref $written->{'data'} eq '', 'it writes the shared reading row');
	like($written->{'data'}, qr/"available":199900,"currency":"CREDITS"[^}]*"provider":"alibaba_subscription"/,
		'with the estimated remaining Credits in CREDITS');
}

# ---- the save route and its input ------------------------------------------
{
	require "$root/lib/JawnOS/Controller/manager_intelligence.pm";
	package FakeCreditController;
	sub new { my ($class, $params) = @_; return bless { params => $params || {}, json => undef }, $class }
	sub param { my ($self, $name) = @_; return $self->{'params'}->{$name} }
	sub render { my ($self, %args) = @_; $self->{'json'} = $args{'json'}; return 1 }
	package main;
	no warnings 'redefine', 'once';
	my (@saved, $captured);
	local *subs::ui = sub { my ($t) = @_; return defined $t ? $t : '' };
	local *subs::rightNow = sub { return 1700000000000 };
	local *subs::setting_setter = sub {
		my ($row) = @_;
		push @saved, $row;
		return $row;
	};
	local *subs::ai_balance_capture = sub { $captured++; return 1 };
	local *subs::ai_subscription_balance = sub {
		return { remaining_credits => 199900 };
	};
	my $c = FakeCreditController->new({ credits => '200000' });
	Manager::action_92008($c);
	ok($c->{'json'}{'ok'}, 'a Credits figure saves');
	is($c->{'json'}{'credits'}, 200000, 'the answer echoes the figure');
	like($c->{'json'}{'remaining_credits'}, qr/^199900$/, 'and the captured remaining Credits');
	is($c->{'json'}{'at'}, 1700000000000, 'with the save instant');
	is(scalar @saved, 2, 'the figure and its instant are written');
	is_deeply([ map { $_->{'setting'} } @saved ],
		[ 'alibaba_subscription_credits', 'alibaba_subscription_credits_at' ],
		'the figure and its instant');
	is_deeply([ map { $_->{'device'} } @saved ], [ 'all', 'all' ], 'as house-wide settings');
	is($saved[0]->{'value'}, '200000', 'the figure is stored plain');
	is($saved[1]->{'value'}, '1700000000000', 'and the instant in milliseconds');
	is($captured, 1, 'saving captures a fresh balance reading');

	@saved = (); $captured = 0;
	my $bad = FakeCreditController->new({ credits => 'lots' });
	Manager::action_92008($bad);
	is($bad->{'json'}{'ok'}, 0, 'a malformed figure is refused');
	is(scalar @saved, 0, 'without writing settings');
	is($captured, 0, 'or capturing a reading');

	my $blank = FakeCreditController->new({ credits => '' });
	Manager::action_92008($blank);
	ok($blank->{'json'}{'ok'}, 'a blank box clears the figure');
	is($saved[0]->{'value'}, '', 'storing an empty figure');
	is($captured, 1, 'and capturing the cleared balance');
}

# ---- source wiring ----------------------------------------------------------
my $ai3 = read_file("$root/lib/JawnOS/Domain/Ai3.pm");
like($ai3, qr/sub ai_subscription_balance/, 'the manual balance helper exists');
like($ai3, qr/currency\s+=> 'CREDITS'/, 'the synthetic balance row is in CREDITS');
like($ai3, qr/next if uc\(\$series->\{'currency'\} \|\| ''\) eq 'CREDITS'/, 'alerts skip the Credits series');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/\bai_subscription_balance\b/, 'the domain loader maps the balance helper');
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr/\[\s*92008\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/subscription_credits'\s*,\s*'action_92008'\s*\]/,
	'the Credits input posts to route 92008');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/sub action_92008\b/, 'the controller defines the Credits action');
like($controller, qr/alibaba_subscription_credits_at/, 'it stamps the reading moment');
like($controller, qr/ai_balance_capture/, 'and captures the balance row');
my $tpl = read_file("$root/templates/apps/intelligence/cost.html.ep");
like($tpl, qr/intelligence_subscription_credits/, 'the Cost card carries the Credits input');
like($tpl, qr/intelligence_subscription_credits_save/, 'with a save button');
like($tpl, qr/!&subs::ai_credit_currency\(\$series->\{'source_currency'\} \|\| ''\)/, 'the chart suppresses the no-rate note for plan credits');
my $js = read_file("$root/public/js/manager/intelligence.js");
like($js, qr{url: '/manager/intelligence/subscription_credits'}, 'the browser posts to the Credits route');
like($js, qr/function\(event\)/, 'the input handles the keyboard');
my $chartjs = read_file("$root/public/js/manager/configure/04_currency_backup.js");
like($chartjs, qr/setting: 'ai_balance_provider'[^\n]*force: true/,
	'the Balance drop provider picker forces its setting write');
my $settingsjs = read_file("$root/public/js/universal/02_settings_ajax_hidden.js");
like($settingsjs, qr/!setter\['force'\][^\n]*settingSetterSent/,
	'and settingSetter can bypass its duplicate-send cache');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/takes the current Credits figure as a manual input/, 'the help describes the Credits input');

done_testing();
