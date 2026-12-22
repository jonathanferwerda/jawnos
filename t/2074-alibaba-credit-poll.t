# tests-for: lib/JawnOS/Domain/Ai3.pm lib/JawnOS/Domain/Loader.pm templates/apps/intelligence/cost.html.ep perl/help/topics_apps.pl perl/help/topics_functions.pl scripts/alibaba_credits.py lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/configure/plat_setting_list.html.ep public/js/manager/configure/03_platform_misc.js lib/JawnOS/Domain/Accounting.pm
# covers:    polling the Alibaba Token Plan Credits from the signed-in console
#            API, storing the result on the shared balance reading, letting it
#            drive the CREDITS balance chart, and the manual input fallback.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp ();
use File::Path qw(make_path);
use Mojo::JSON qw(encode_json);

require JawnOS::Domain::Device2;
require JawnOS::Domain::Ai3;

my $root = "$FindBin::Bin/..";

{ package PollRows; sub new { bless { rows => $_[1] }, $_[0] } sub hashes { return $_[0]->{'rows'} } }

# ---- the console poll --------------------------------------------------------
{
	my $tmp = File::Temp::tempdir(CLEANUP => 1);
	make_path("$tmp/.config/chromium/Default");
	write_file("$tmp/.config/chromium/Default/Cookies", "placeholder");
	no warnings 'redefine', 'once';
	local $ENV{'HOME'} = $tmp;
	my ($runs, $written, $updated_row, $updated_where);
	local *subs::ai_provider_ready = sub { return 1 };
	local *subs::rightNow = sub { return 1700000000000 };
	local *subs::ai_balance_report = sub { return { at => 0, rows => [], history => {} } };
	local *subs::cache_get = sub { return undef };
	local *subs::subprocessor_command = sub {
		$runs++;
		return { ok => 1, output => encode_json({
			ok => 1, source => 'chromium',
			used_credits => 1077.09, total_credits => 200000,
			remaining_credits => 198922.91, percentage => 0.538545,
			reset_at => 1800460800000,
		}) };
	};
	local *subs::db_select_simple = sub { return PollRows->new([]) };
	local *subs::db_insert = sub { my ($table, $row) = @_; $written = $row; return 1 };
	local *subs::db_update = sub { my ($table, $row, $where) = @_; $updated_row = $row; $updated_where = $where; $written = $row; return 1 };
	local *subs::db_query = sub { return 1 };
	local *subs::ai_balance_push = sub { return 1 };
	my @saved_provider;
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return '__all' if (($q->{'setting'} || '') eq 'ai_balance_provider');
		return undef;
	};
	local *subs::setting_setter = sub { my ($row) = @_; push @saved_provider, $row; return $row };

	my $result = subs::ai_alibaba_credits_poll({ force => 1 });
	ok($result && $result->{'ok'}, 'the console poll succeeds');
	is($runs, 1, 'the helper script runs once');
	cmp_ok(abs($result->{'used_credits'} - 1077.09), '<', 1e-9, 'it reads the used Credits');
	is($result->{'total_credits'}, 200000, 'and the month total');
	cmp_ok(abs($result->{'remaining_credits'} - 198922.91), '<', 1e-9, 'and leaves the remainder');
	is($result->{'reset_at'}, 1800460800000, 'and carries the reset time');
	ok($written && ref $written->{'data'} eq '', 'the shared reading is written');
	my $doc = eval { Mojo::JSON::decode_json($written->{'data'}) } || {};
	is($doc->{'alibaba_credits'}->{'total_credits'}, 200000, 'with the polled Credits on the row');
	my ($sub_row) = grep { ($_->{'provider'} || '') eq 'alibaba_subscription' } @{ $doc->{'rows'} || [] };
	ok($sub_row, 'the poll adds the subscription row at once');
	cmp_ok(abs(($sub_row->{'available'} || 0) - 198922.91), '<', 1e-6, 'with the polled remainder');
	my $hist = ($doc->{'history'} || {})->{'alibaba_subscription'} || [];
	ok(@{$hist}, 'and a chart point straight away');
	cmp_ok(abs(($hist->[-1]{'v'} || 0) - 198922.91), '<', 1e-6, 'carrying the new remainder');
	is($hist->[-1]{'t'}, 1700000000000, 'at the poll instant');
	is($doc->{'at'}, 1700000000000, 'and a fresh reading is stamped');

	is(scalar @saved_provider, 0, 'a poll leaves the chosen chart provider alone');

	# An existing shared row is updated, and a partial poll keeps other providers.
	my $cur = {
		at => 1,
		rows => [ { provider => 'ollama', label => 'Ollama', available => 5, currency => 'USD' } ],
		history => { ollama => [ { t => 1000, v => 5, c => 'USD' } ] },
	};
	local *subs::ai_balance_report = sub { return $cur };
	local *subs::db_select_simple = sub { return PollRows->new([ { uuid => 'ai_balance_reading' } ]) };
	$written = undef;
	$runs = 0;
	subs::ai_alibaba_credits_poll({ force => 1 });
	ok($updated_row, 'an existing reading is updated');
	is($updated_row->{'timestamp'}, 1700000000000, 'stamped with the poll instant');
	my $upd = eval { Mojo::JSON::decode_json($updated_row->{'data'}) } || {};
	is($upd->{'alibaba_credits'}->{'total_credits'}, 200000, 'with the polled Credits');
	my @upd_rows = map { $_->{'provider'} || '' } @{ $upd->{'rows'} || [] };
	ok((grep { $_ eq 'ollama' } @upd_rows), 'other provider rows are kept');
	ok((grep { $_ eq 'alibaba_subscription' } @upd_rows), 'with the subscription beside them');
	ok(@{ ($upd->{'history'} || {})->{'ollama'} || [] }, 'other history lines are kept');
	ok(@{ ($upd->{'history'} || {})->{'alibaba_subscription'} || [] }, 'and the subscription gets its point');
	is($upd->{'at'}, 1, 'the shared capture time is left to the full reader');

	# A poll inside four minutes is skipped; a failed poll changes nothing.
	$cur = { at => 1, rows => [], history => {}, alibaba_credits => { at => 1700000000000 } };
	$runs = 0;
	is(subs::ai_alibaba_credits_poll(), 0, 'a recent poll is not repeated');
	is($runs, 0, 'so the helper does not run');
	local *subs::subprocessor_command = sub { $runs++; return { ok => 1, output => '{"ok":false,"error":"no cookies"}' } };
	$cur = { at => 1, rows => [], history => {}, alibaba_credits => { at => 1 } };
	is(subs::ai_alibaba_credits_poll({ force => 1 }), 0, 'a failed poll is not stored');
}

# ---- the polled balance takes precedence over an older manual reading --------
{
	no warnings 'redefine', 'once';
	my @spend;
	my %settings = (
		alibaba_subscription_credits => '200000',
		alibaba_subscription_credits_at => '1000',
	);
	local *subs::setting_grabber = sub { return $settings{ $_[0]->{'setting'} } };
	local *subs::ai_subscription_spend = sub {
		my ($since, $by) = @_;
		push @spend, [ $since, $by ];
		return { models => [], totals => { tokens_in => 1, tokens_out => 1, calls => 1, credits => 10, usd => 0.00215 }, unpriced => [] };
	};
	my $report = { alibaba_credits => {
		at => 5000, used_credits => 1077.09, total_credits => 200000,
		remaining_credits => 198922.91, percentage => 0.538545,
		reset_at => 1800460800000, source => 'chromium',
	} };
	my $balance = subs::ai_subscription_balance({ now => 6000, report => $report });
	is($balance->{'source'}, 'poll', 'a newer console poll wins over an older manual figure');
	is($balance->{'baseline_at'}, 5000, 'the ledger is trimmed from the poll instant');
	cmp_ok(abs($balance->{'baseline_credits'} - 198922.91), '<', 1e-9, 'starting at the polled remainder');
	cmp_ok(abs($balance->{'remaining_credits'} - 198912.91), '<', 1e-9, 'minus JawnOS spend since the poll');
	cmp_ok(abs($balance->{'poll_used_credits'} - 1077.09), '<', 1e-9, 'the console used figure is kept');
	is($balance->{'poll_total_credits'}, 200000, 'and the console total');
	is($balance->{'poll_reset_at'}, 1800460800000, 'and the reset time');
	is_deeply([@spend], [ [ 5000, 'server_time' ] ], 'the ledger is read from the poll instant');

	# A manual figure entered after the poll is the newer resync.
	$settings{'alibaba_subscription_credits_at'} = '9000';
	@spend = ();
	my $manual = subs::ai_subscription_balance({ now => 10000, report => $report });
	is($manual->{'source'}, 'manual', 'a newer manual figure wins');
	is($manual->{'baseline_at'}, 9000, 'from the save instant');
	cmp_ok(abs($manual->{'remaining_credits'} - 199990), '<', 1e-9, 'from the manual figure');
	is_deeply([@spend], [ [ 9000, 'server_time' ] ], 'reading the ledger from the save instant');

	# With no manual figure, the poll stands alone.
	delete $settings{'alibaba_subscription_credits'};
	my $poll = subs::ai_subscription_balance({ now => 10000, report => $report });
	is($poll->{'source'}, 'poll', 'a poll works with no manual figure');
	is(subs::ai_subscription_balance({ now => 10000, report => {} })->{'set'}, 0,
		'and neither leaves the balance unset');
}

# ---- the shared reading union carries the newer poll ------------------------
{
	my $local = {
		at => 100, rows => [], history => {},
		alibaba_credits => { at => 500, used_credits => 20, total_credits => 200000, remaining_credits => 199980 },
	};
	my $peer = {
		at => 900, rows => [], history => {},
		alibaba_credits => { at => 200, used_credits => 10, total_credits => 200000, remaining_credits => 199990 },
	};
	my ($doc, $changed) = subs::ai_balance_reading_union($local, $peer, 1000);
	is($doc->{'at'}, 900, 'the newer balance document keeps its capture time');
	is($doc->{'alibaba_credits'}->{'at'}, 500, 'but the newer poll is carried by its own instant');
	is($doc->{'alibaba_credits'}->{'remaining_credits'}, 199980, 'with its remainder');
	ok($changed, 'and the carry counts as a change');
}

# ---- source wiring -----------------------------------------------------------
my $ai3 = read_file("$root/lib/JawnOS/Domain/Ai3.pm");
like($ai3, qr/sub ai_alibaba_credits_poll\b/, 'the poll helper exists');
like($ai3, qr/eval \{ &ai_alibaba_credits_poll\(\); \};/, 'refresh polls on every machine holding the browser profile');
like($ai3, qr/\$report->\{'alibaba_credits'\} = \$cur->\{'alibaba_credits'\}/, 'balance capture preserves the polled reading');
like($ai3, qr/alibaba_credits.*?newer poll/s, 'the reading union carries the newer poll');
like($ai3, qr/keep_unlisted => 1/, 'a partial poll merge keeps the other provider lines');
unlike($ai3, qr/setting_setter\(\{ app => '__president', setting => 'ai_balance_provider'/, 'the poll no longer forces the chart provider');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/\bai_alibaba_credits_poll\b/, 'the domain loader maps the poll helper');
my $script = read_file("$root/scripts/alibaba_credits.py");
like($script, qr{/tokenplan/personal/api/v2/usage}, 'the helper calls the console personal usage API');
like($script, qr/per1MonthUsedCredits/, 'reads the used Credits');
like($script, qr/per1MonthTotalCredits/, 'reads the monthly total');
like($script, qr/per1MonthResetTime/, 'reads the reset time');
like($script, qr/Chromium Safe Storage|Safe Storage/, 'uses the Chromium keyring to decrypt session cookies');
like($script, qr/sha256\(host/ , 'strips the cookie host digest');
my $tpl = read_file("$root/templates/apps/intelligence/cost.html.ep");
like($tpl, qr/poll_used_credits/, 'the Cost card shows the console used Credits');
like($tpl, qr/poll_total_credits/, 'and total');
like($tpl, qr/poll_percentage/, 'and percentage');
like($tpl, qr/sub_poll->\{'reset_at'\}/, 'and reset time');
like($tpl, qr/Account-wide drop/, 'the Alibaba card shows the account-wide drop');
like($tpl, qr/ai_balance_sparkline/, 'and its own small chart');
like($tpl, qr/help_note/, 'the long help paragraphs sit behind question-mark notes');
like($tpl, qr/Account-wide spend/, 'the Alibaba card lists account-wide spend windows');
like($tpl, qr/sub_jawnos_calls > 0/, 'JawnOS-only spend appears only when JawnOS calls the subscription');
unlike($tpl, qr/No JawnOS calls on this subscription/, 'the empty JawnOS-only message is gone');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/signed-in Chromium profile/, 'the Intelligence help describes the console poll');

# ---- the retired Credits AccessKey stays gone --------------------------------
unlike($ai3, qr/alibaba_access_key/i, 'the poll no longer reads a Credits AccessKey');
unlike($ai3, qr/ALIBABA_ACCESS_KEY/, 'and passes no AccessKey to the helper');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
unlike($controller, qr/sub action_92009\b/, 'the AccessKey save action is gone');
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
unlike($routes, qr{/manager/intelligence/subscription_access_key}, 'and its route is gone');
my $plat = read_file("$root/templates/configure/plat_setting_list.html.ep");
unlike($plat, qr/alibaba_access_key_id|alibaba_access_key_secret|Credits API AccessKey/, 'the Platform panel carries no Credits AccessKey fields');
my $js = read_file("$root/public/js/manager/configure/03_platform_misc.js");
unlike($js, qr/subscription_access_key|alibaba_access_key/, 'the Configure panel has no AccessKey save handler');
unlike($tpl, qr/AccessKey API|Configure → Plat, beside/, 'the Cost card no longer points at an AccessKey');
like($tpl, qr/signed-in Alibaba console browser session/, 'it names the signed-in console as the automatic source');
unlike($script, qr/GetSubscriptionStats|ALIBABA_ACCESS_KEY|def poll_access_key/, 'the helper has no AccessKey API path');
unlike($help, qr/GetSubscriptionStats|Alibaba Cloud AccessKey/, 'the Intelligence help drops the AccessKey API');
my $functions = read_file("$root/perl/help/topics_functions.pl");
unlike($functions, qr/GetSubscriptionStats|Alibaba Cloud AccessKey/, 'the Platform help drops the AccessKey API');
my $accounting = read_file("$root/lib/JawnOS/Domain/Accounting.pm");
like($accounting, qr/alibaba_credits_access_key_retired/, 'a backfill retires the stored AccessKey settings');

done_testing();
