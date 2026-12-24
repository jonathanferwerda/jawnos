# tests-for: lib/JawnOS/Domain/Name.pm lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Ai3.pm lib/JawnOS/Domain/Accounting.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part17.pm templates/configure/currency_amount.html.ep templates/apps/intelligence/cost.html.ep perl/help/topics_functions.pl perl/help/topics_apps.pl
# covers:    The custom OpenAI-compatible endpoint list and its API key are
#            house-wide (device = 'all'), legacy per-device rows keep working
#            until the backfill/save moves them, and Command Code's Provider API
#            reports plan credits with a plan-dollar conversion instead of
#            "no balance API".

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::UserAgent;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

subs::preload($_) for qw(
	ai_house_setting setting_grabber settings_grabber ai_custom_endpoints
	ai_provider_is_custom ai_command_code_balance_url ai_command_code_balance_row
	ai_command_code_plan ai_command_code_credit_usd ai_credit_currency
	ai_vercel_balance_url ai_vercel_balance_row
	ai_currency_rate currency_options currency_amount_base
	ai_balance_capture backfills setting_house_row_shared
);

my $root = root();

package FakeRows;
sub new { bless { rows => $_[1] }, $_[0] }
sub hashes { return $_[0]->{'rows'} }

package FakeBalanceRes;
sub new { bless { body => $_[1], code => $_[2] // 200 }, $_[0] }
sub is_success { my $c = $_[0]->{'code'}; return ($c >= 200 && $c < 300) ? 1 : 0 }
sub code { return $_[0]->{'code'} }
sub body { return $_[0]->{'body'} }

package FakeBalanceTx;
sub new { bless { res => $_[1] }, $_[0] }
sub res { return $_[0]->{'res'} }
sub error { return undef }

package FakeBalanceUA;
sub new { bless { calls => [] }, $_[0] }
sub get {
	my ($self, $url, $headers) = @_;
	push @{ $self->{'calls'} }, { url => $url, headers => $headers };
	if ($url =~ m{^https://ai-gateway\.vercel\.sh/v1/credits$}) {
		return FakeBalanceTx->new(FakeBalanceRes->new(
			'{"balance":"4.25","token_pass":{"remaining":"88.00","resets_at":"2027-01-01T00:00:00.000Z"},"total_used":"7.75"}', 200));
	}
	if ($url =~ m{/subscriptions$}) {
		return FakeBalanceTx->new(FakeBalanceRes->new(
			'{"success":true,"data":{"planId":"individual-goat","status":"active"}}', 200));
	}
	return FakeBalanceTx->new(FakeBalanceRes->new(
		'{"credits":{"monthlyCredits":69.98,"purchasedCredits":0,"freeCredits":0}}', 200));
}

package main;

# ---- house-wide classification and sync ------------------------------------
ok(subs::ai_house_setting('mail', 'ai_custom_endpoints'), 'the custom endpoint list is a house setting');
ok(subs::ai_house_setting('mail', 'custom_command_code_key'), 'a custom endpoint key is a house setting');
ok(!subs::ai_house_setting('mail', 'openai_key'), 'a built-in provider key is unchanged');
ok(!subs::ai_house_setting('misc', 'ai_custom_endpoints'), 'another app is unchanged');
ok(!subs::ai_house_setting('mail', 'custom_bad-key'), 'a malformed custom key name is not house-wide');
ok(subs::setting_house_row_shared('mail', 'ai_custom_endpoints', 'all'),
	'a house custom endpoint row syncs across the house');

# ---- reads prefer the all row, legacy device rows still answer --------------
{
	my $all = '{"endpoints":[{"name":"house","base_url":"https://house.test/v1","models":["h"]}]}';
	my $dev = '{"endpoints":[{"name":"device","base_url":"https://device.test/v1","models":["d"]}]}';
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $all if (($o->{'device'} // '') eq 'all');
		return $dev;
	};
	my ($ep) = @{ subs::ai_custom_endpoints() };
	is($ep->{'name'}, 'house', 'the all row wins over a legacy per-device endpoint list');

	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return '' if (($o->{'device'} // '') eq 'all');
		return $dev;
	};
	($ep) = @{ subs::ai_custom_endpoints() };
	is($ep->{'name'}, 'device', 'a legacy per-device list still answers before the all row exists');
}

# ---- the single-setting read asks the house row -----------------------------
{
	no warnings 'redefine';
	my $asked;
	local *subs::db_select_simple = sub {
		my ($table, $cols, $params) = @_;
		$asked = $params->{'device'} // '';
		return FakeRows->new([ { value => 'house-json' } ]);
	};
	local *subs::device_setter = sub { 'phone' };
	local *subs::warranty_device = sub { 'all' };
	local *subs::setting_is_machine = sub { 0 };
	my $value = subs::setting_grabber({ app => 'mail', setting => 'ai_custom_endpoints' });
	is($value, 'house-json', 'setting_grabber returns the house endpoint list');
	is($asked, 'all', 'and asks the all device row');
}

# ---- the list read merges house custom settings over a local row ------------
{
	no warnings 'redefine';
	my @calls;
	local *subs::setting_app_is_machine = sub { 0 };
	local *subs::device_setter = sub { 'phone' };
	local *subs::warranty_device = sub { 'all' };
	local *subs::db_raw = sub {
		my ($sql, @args) = @_;
		push @calls, \@args;
		return [
			{ setting => 'custom_command_code_key', value => 'old-phone-key' },
			{ setting => 'uuid', value => 'u1' },
		] if ($args[1] // '') eq 'phone';
		return [ { setting => 'custom_command_code_key', value => 'house-key' } ]
			if ($args[1] // '') eq 'all';
		return [];
	};
	local *subs::setting_setter = sub { die 'setting_setter should not be called' };
	my $vals = subs::settings_grabber({ app => 'mail', settings => [ 'custom_command_code_key' ] });
	is($vals->{'custom_command_code_key'}, 'house-key', 'the all custom key wins on the phone');
	ok((grep { ($_->[1] // '') eq 'all' } @calls), 'the house row was read');
}

# ---- the save route writes the list and key on all --------------------------
my $c4 = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
like(
	$c4,
	qr/if \(\$setting eq 'ai_custom_endpoints'\) \{.*?\$setting_data->\{'device'\} = 'all';.*?setting_setter\(\{ app => 'mail', setting => \$key_setting, value => \$enc, source => 'panel', device => 'all' \}\);/s,
	'the endpoint save writes the list and its key on the all row'
);
my $name = read_file("$root/lib/JawnOS/Domain/Name.pm");
like(
	$name,
	qr/\$dev = &warranty_device\(\) if !\$sync && &ai_house_setting\(\$app, \$setting\);/,
	'setting_setter sends custom endpoint writes to the all row'
);

# ---- the backfill moves existing per-device endpoint rows to all ------------
{
	no warnings 'redefine';
	my (@inserted, $n);
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		if ($sql =~ /^select setting, value, device from settings/) {
			return FakeRows->new([
				{ setting => 'ai_custom_endpoints', value => '[endpoint]', device => 'computer' },
				{ setting => 'custom_command_code_key', value => 'JS1:key', device => 'computer' },
				{ setting => 'ai_custom_endpoints', value => '[older]', device => 'tablet' },
				{ setting => 'openai_key', value => 'JS1:openai', device => 'computer' },
			]);
		}
		return FakeRows->new([]);
	};
	local *subs::db_insert = sub { my ($table, $row) = @_; push @inserted, $row; return 1 };
	local *subs::rightNow = sub { return 1_700_000_000_000 };
	local *subs::random_string_creator = sub { return 'uuid' . (++$n) };
	local *subs::say_it = sub { return 1 };
	my $backfills = subs::backfills();
	ok(ref $backfills->{'ai_custom_endpoints_house_wide'} eq 'CODE',
		'the custom endpoint house backfill is registered');
	$backfills->{'ai_custom_endpoints_house_wide'}->();
	is(scalar @inserted, 2, 'the endpoint list and its key are copied to the house row');
	is_deeply([ sort map { $_->{'setting'} } @inserted ],
		[ 'ai_custom_endpoints', 'custom_command_code_key' ],
		'only the custom endpoint settings move');
	ok(!(grep { $_->{'setting'} eq 'openai_key' } @inserted),
		'a built-in provider key is left where it was');
	is_deeply([ map { $_->{'device'} } @inserted ], [ 'all', 'all' ],
		'both land on the all device row');
	my ($list) = grep { $_->{'setting'} eq 'ai_custom_endpoints' } @inserted;
	is($list->{'value'}, '[endpoint]', 'the newest per-device endpoint list wins');
}

# ---- Command Code's balance API --------------------------------------------
is(subs::ai_command_code_balance_url('https://api.commandcode.ai/provider/v1'),
	'https://api.commandcode.ai/v1/billing/credits',
	'a Command Code endpoint maps to its billing credits API');
is(subs::ai_command_code_balance_url('https://api.example.com/v1'), '',
	'an ordinary custom endpoint has no balance API');
my $plan = subs::ai_command_code_plan('individual-goat');
	is($plan->{'plan_id'}, 'individual-goat', 'GOAT is a known Command Code plan');
	is($plan->{'price_usd'}, 10, 'GOAT costs $10 a month');
	is($plan->{'credits'}, 70, 'and gives 70 plan credits');
	cmp_ok(abs($plan->{'credit_usd'} - (10 / 70)), '<', 1e-9, 'one credit is $10 / 70');
	is(subs::ai_command_code_plan('unknown')->{'plan_id'}, 'individual-goat',
		'an unknown plan falls back to GOAT for the conversion');
ok(subs::ai_credit_currency('CREDITS'), 'Alibaba plan credits use CREDITS');
ok(subs::ai_credit_currency('CMDCREDITS'), 'Command Code plan credits use CMDCREDITS');
ok(!subs::ai_credit_currency('USD'), 'a fiat currency is not a plan credit');
{
	no warnings 'redefine';
	local *subs::ai_command_code_credit_usd = sub { return 10 / 70 };
	local *subs::exchange_rate = sub { return ($_[0] eq 'USD' && $_[1] eq 'CAD') ? 1.4 : undef };
	cmp_ok(abs(subs::ai_currency_rate('CMDCREDITS', 'USD') - (10 / 70)), '<', 1e-9,
		'Command Code credits convert to plan dollars');
	cmp_ok(abs(subs::ai_currency_rate('USD', 'CMDCREDITS') - 7), '<', 1e-9,
		'and back at seven credits per plan dollar');
	cmp_ok(abs(subs::ai_currency_rate('CMDCREDITS', 'CAD') - ((10 / 70) * 1.4)), '<', 1e-9,
		'through USD to another fiat currency');
	cmp_ok(abs(subs::currency_amount_base(69.98, 'CMDCREDITS', 'USD') - (69.98 * 10 / 70)), '<', 1e-6,
		'the Cost row converts its credits to plan dollars');
}
{
	no warnings 'redefine';
	local *subs::crypto_report_currency = sub { return 'USD' };
	local *subs::crypto_rates_read = sub {
		return { base => 'USD', at => 1, rates => { USD => 1, CAD => 1.4 } };
	};
	local *subs::ai_command_code_credit_usd = sub { return 10 / 70 };
	my ($base, $codes) = subs::currency_options('CMDCREDITS');
	is($base, 'USD', 'the picker names the house currency');
	my ($cc) = grep { $_->{'code'} eq 'CMDCREDITS' } @{$codes};
	ok($cc, 'and offers Command Code credits beside it');
	cmp_ok(abs($cc->{'rate'} - 7), '<', 1e-9, 'at seven credits per house dollar');
	is($cc->{'label'}, 'Command Code credits', 'with a readable label');
}
my $row = subs::ai_command_code_balance_row(
	{ credits => { monthlyCredits => 69.98, purchasedCredits => 5, freeCredits => 0.5 } }, 200);
	cmp_ok(abs($row->{'available'} - 75.48), '<', 1e-9,
		'monthly, purchased and free credits are one available balance');
	is($row->{'currency'}, 'CMDCREDITS', 'the Command Code balance is in plan credits');
	is($row->{'plan'}, 'individual-goat', 'with the GOAT plan');
	cmp_ok(abs($row->{'credit_usd'} - (10 / 70)), '<', 1e-9, 'and its plan credit rate');
	ok(!defined $row->{'note'}, 'a readable balance needs no note');
my $zero = subs::ai_command_code_balance_row(
	{ credits => { monthlyCredits => 0, purchasedCredits => 0, freeCredits => 0 } }, 200);
	is($zero->{'available'}, 0, 'a zero balance is still a readable figure');
my $refused = subs::ai_command_code_balance_row(undef, 401);
	like($refused->{'note'}, qr/key/i, 'a refused key names the key');
	is($refused->{'currency'}, 'CMDCREDITS', 'and still names its credit unit');
my $unreadable = subs::ai_command_code_balance_row({}, 200);
	like($unreadable->{'note'}, qr/could not read/i, 'an unknown document says it could not read');

# ---- Vercel AI Gateway's credits API ----------------------------------------
is(subs::ai_vercel_balance_url('https://ai-gateway.vercel.sh/v1'),
	'https://ai-gateway.vercel.sh/v1/credits',
	'a Vercel AI Gateway endpoint maps to its credits API');
is(subs::ai_vercel_balance_url('https://ai-gateway.vercel.sh'),
	'https://ai-gateway.vercel.sh/v1/credits',
	'with or without the /v1 base path');
is(subs::ai_vercel_balance_url('https://api.example.com/v1'), '',
	'another gateway has no balance API');
my $vrow = subs::ai_vercel_balance_row(
	{ balance => '4.25', token_pass => { remaining => '88.00' }, total_used => '7.75' }, 200);
cmp_ok(abs($vrow->{'available'} - 92.25), '<', 1e-9,
	'AI Gateway credits and Token Pass allowance are one available balance');
is($vrow->{'currency'}, 'USD', 'the Vercel balance is in USD');
ok(!defined $vrow->{'note'}, 'a readable balance needs no note');
my $vbalance_only = subs::ai_vercel_balance_row(
	{ balance => '5.00', token_pass => { remaining => undef } }, 200);
cmp_ok(abs($vbalance_only->{'available'} - 5), '<', 1e-9,
	'a null Token Pass remaining leaves the credit balance');
my $vzero = subs::ai_vercel_balance_row({ balance => '0', token_pass => { remaining => '0' } }, 200);
is($vzero->{'available'}, 0, 'a zero balance is still a readable figure');
my $vrefused = subs::ai_vercel_balance_row(undef, 401);
like($vrefused->{'note'}, qr/key/i, 'a refused Vercel key names the key');
is($vrefused->{'currency'}, 'USD', 'and still names dollars');
my $vunreadable = subs::ai_vercel_balance_row({}, 200);
like($vunreadable->{'note'}, qr/no balance reported/i, 'an unknown Vercel document says it reported no balance');

{
	no warnings 'redefine';
	my ($written, $ua);
	local *subs::ai_balance_report = sub { return { at => 0, rows => [], history => {} } };
	local *subs::ai_key_settings = sub { return ('custom_command_code_key', 'custom_vercel_key') };
	local *subs::settings_grabber = sub { return { custom_command_code_key => 'fixture-key', custom_vercel_key => 'vercel-fixture-key' } };
	local *subs::suds_grabber = sub { return 'suds' };
	local *subs::note_decrypter = sub { return $_[1] };
	local *subs::ai_ollama_source_explicit = sub { return 'local' };
	local *subs::ai_provider_is_custom = sub { return (($_[0] // '') =~ /^custom_/) ? 1 : 0 };
	local *subs::ai_providers = sub {
		return [ {
			id => 'custom_command_code',
			label => 'Command Code',
			base_url => 'https://api.commandcode.ai/provider/v1',
			keys => [ [ 'custom_command_code_key', 'API key' ] ],
			models => [ 'subq-savant-1.5' ],
		}, {
			id => 'custom_vercel',
			label => 'Vercel AI Gateway',
			base_url => 'https://ai-gateway.vercel.sh/v1',
			keys => [ [ 'custom_vercel_key', 'API key' ] ],
			models => [ 'deepseek/deepseek-v4.1-flash' ],
		} ];
	};
	local *subs::ai_provider_registered = sub { return 1 };
	local *subs::ai_subscription_balance = sub { return { set => 0 } };
	local *subs::ai_balance_rows_merge = sub { my ($old, $new) = @_; return $new };
	local *subs::ai_balance_merge = sub { return {} };
	local *subs::ai_balance_fill_last_known = sub { return $_[0] };
	local *subs::ai_balance_push = sub { return 1 };
	local *subs::db_select_simple = sub { return FakeRows->new([]) };
	local *subs::db_insert = sub { my ($table, $row) = @_; $written = $row; return 1 };
	local *subs::db_update = sub { my ($table, $row, $where) = @_; $written = $row; return 1 };
	local *subs::db_query = sub { return FakeRows->new([]) };
	local *Mojo::UserAgent::new = sub { $ua = FakeBalanceUA->new(); return $ua };
	my $capture = subs::ai_balance_capture();
	ok($capture, 'the balance capture runs');
	my $doc = JSON::PP::decode_json($written->{'data'});
	my ($cc) = grep { ($_->{'provider'} // '') eq 'custom_command_code' } @{ $doc->{'rows'} || [] };
	ok($cc, 'the custom endpoint has a balance row');
	is($cc->{'currency'}, 'CMDCREDITS', 'in Command Code plan credits');
	cmp_ok(abs($cc->{'available'} - 69.98), '<', 0.001, 'with the credits API sum');
	is($cc->{'plan'}, 'individual-goat', 'with the plan the subscription names');
	cmp_ok(abs($cc->{'credit_usd'} - (10 / 70)), '<', 1e-9, 'and its plan credit rate');
	ok(!defined $cc->{'note'}, 'and not as no balance API');
	is($ua->{'calls'}[0]{'url'}, 'https://api.commandcode.ai/v1/billing/credits',
		'it asked the Command Code billing endpoint');
	is($ua->{'calls'}[0]{'headers'}{'Authorization'}, 'Bearer fixture-key',
		'with the endpoint API key');
	is($ua->{'calls'}[1]{'url'}, 'https://api.commandcode.ai/v1/billing/subscriptions',
		'and the subscription endpoint for the plan');
	is($ua->{'calls'}[1]{'headers'}{'Authorization'}, 'Bearer fixture-key',
		'with the same key');
	my ($vr) = grep { ($_->{'provider'} // '') eq 'custom_vercel' } @{ $doc->{'rows'} || [] };
	ok($vr, 'the Vercel custom endpoint has a balance row');
	is($vr->{'currency'}, 'USD', 'in USD');
	cmp_ok(abs($vr->{'available'} - 92.25), '<', 0.001,
		'with the credits balance plus Token Pass allowance');
	ok(!defined $vr->{'note'}, 'and not as no balance API');
	is($ua->{'calls'}[2]{'url'}, 'https://ai-gateway.vercel.sh/v1/credits',
		'it asked the Vercel credits endpoint');
	is($ua->{'calls'}[2]{'headers'}{'Authorization'}, 'Bearer vercel-fixture-key',
		'with the Vercel endpoint API key');
}

# ---- peer sync keeps the custom endpoint list and key on the all row --------
{
	no warnings 'redefine';
	my ($fh, $dbfile) = tempfile('jawnos-ai-house-sync-XXXXXX', TMPDIR => 1, UNLINK => 1);
	close $fh;
	my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
	my $db  = $sql->db;
	$db->query('create table settings (setting text, value text, timestamp text, '
		. 'id integer primary key autoincrement, app text, server_time text, device text, '
		. 'browser_tab_id text, uuid text, ost text, subsetting text, seed text)');
	$db->query('create table cache (app text, context text, subcontext text, data text, '
		. 'device text, timestamp text, server_time text, uuid text, ost text)');
	$db->query('create table remote_machines (uuid text, signatorial text, deletions text, server_time text, ost text)');
	$db->query('create table sync_log (id integer primary key autoincrement, '
		. 'server_time text, signatorial text, tbl text, app text, uuid text, '
		. 'scope text, additional text, ost text)');
	$db->query('create table notes (uuid text, app text, text text, timestamp text, '
		. 'server_time text, ost text)');
	$db->query('create table appointments (uuid text, app text, timestamp text, '
		. 'server_time text, ost text)');
	$db->query('create table continent (uuid text, app text, timestamp text, '
		. 'server_time text, ost text)');
	my @st = stat($dbfile);
	$gb::database_holder = {
		server_time => &subs::rightNow(),
		database    => $dbfile,
		db          => $db,
		dbh         => $db->dbh,
		sql         => $sql,
		pid         => $$,
		dev         => $st[0],
		ino         => $st[1],
	};
	$subs::say_quiet = 1;
	$subs::sync_table_cache = undef;
	require JawnOS::Manager::Part17;
	local *subs::signatorial_designer = sub { 'aaaabbbbccccddddeeeeffff00001111' };
	local *subs::device_setter = sub { 'server' };

	&subs::setting_setter({ app => 'mail', setting => 'ai_custom_endpoints',
		value => '[{"name":"old"}]', device => 'all', server_time => '1000', source => 'panel' });
	my $ctx = {
		configuration      => {},
		misc_settings      => {},
		device             => 'server',
		deletions          => [],
		universal_settings => {},
		updateables        => [],
		sync_job           => undef,
		auuid              => 'test-auuid',
		colour             => '#000000',
	};
	my $rows = [
		{ app => 'mail', setting => 'ai_custom_endpoints', value => '[{"name":"vercel"}]',
		  device => 'all', server_time => '2000', timestamp => '2000', uuid => 'peer-endpoints', seed => 'no' },
		{ app => 'mail', setting => 'custom_vercel_key', value => 'JS1:peer-key',
		  device => 'all', server_time => '2000', timestamp => '2000', uuid => 'peer-key', seed => 'no' },
	];
	foreach my $peer ( @$rows ) {
		my $served = 0;
		Manager::merge_table_rows($ctx, 'settings', sub { return $served++ ? undef : $peer }, 1, 1, 1);
	}
	my $list = $db->query('select value from settings where app = ? and setting = ? and device = ?',
		'mail', 'ai_custom_endpoints', 'all')->hashes;
	is($list->[-1]{'value'}, '[{"name":"vercel"}]',
		'a peer endpoint list lands on the house all row');
	my $key = $db->query('select value from settings where app = ? and setting = ? and device = ?',
		'mail', 'custom_vercel_key', 'all')->hashes;
	is($key->[-1]{'value'}, 'JS1:peer-key', 'a peer custom endpoint key lands on the house all row');
	my $flattened = $db->query('select 1 from settings where app = ? and setting in (?, ?) and device = ?',
		'mail', 'ai_custom_endpoints', 'custom_vercel_key', 'server')->hashes;
	is(scalar @$flattened, 0, 'the house rows are not flattened onto the local device class');
}

# ---- the repair backfill promotes a newer folded row to the house row -------
{
	no warnings 'redefine';
	my (@updated, @inserted);
	local *subs::warranty_device = sub { 'all' };
	local *subs::rightNow = sub { return 1_700_000_000_000 };
	local *subs::random_string_creator = sub { return 'repair-uuid' };
	local *subs::say_it = sub { return 1 };
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		if ($sql =~ /^select setting, value, device, server_time from settings/) {
			return FakeRows->new([
				{ setting => 'ai_custom_endpoints', value => '[new]', device => 'server', server_time => '2000' },
				{ setting => 'ai_custom_endpoints', value => '[old]', device => 'computer', server_time => '1000' },
				{ setting => 'custom_vercel_key', value => 'JS1:new-key', device => 'server', server_time => '1500' },
				{ setting => 'openai_key', value => 'JS1:openai', device => 'server', server_time => '3000' },
			]);
		}
		if ($sql =~ /^select value, server_time from settings/) {
			return FakeRows->new([ { value => '[house-old]', server_time => '500' } ]);
		}
		push @updated, { sql => $sql, args => [ @args ] } if $sql =~ /^update settings/;
		return FakeRows->new([]);
	};
	local *subs::db_insert = sub { my ($table, $row) = @_; push @inserted, $row; return 1 };
	my $backfills = subs::backfills();
	ok(ref $backfills->{'ai_custom_endpoints_house_repair'} eq 'CODE',
		'the custom endpoint house repair backfill is registered');
	$backfills->{'ai_custom_endpoints_house_repair'}->();
	is(scalar @updated, 2, 'the newer per-device endpoint list and key are promoted');
	is(scalar @inserted, 0, 'existing house rows are updated in place');
	my ($list) = grep { $_->{'args'}[5] eq 'ai_custom_endpoints' } @updated;
	my ($key) = grep { $_->{'args'}[5] eq 'custom_vercel_key' } @updated;
	is($list->{'args'}[0], '[new]', 'the newest endpoint list wins');
	is($key->{'args'}[0], 'JS1:new-key', 'the newest custom endpoint key wins');
	ok(!(grep { $_->{'args'}[5] eq 'openai_key' } @updated), 'a built-in provider key is left alone');
	ok((grep { ($_->{'args'}[6] // '') eq 'all' } @updated), 'the repaired rows land on the all device row');
	# A house row already newer than every folded row is left as it is.
	@updated = ();
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		if ($sql =~ /^select setting, value, device, server_time from settings/) {
			return FakeRows->new([
				{ setting => 'ai_custom_endpoints', value => '[folded]', device => 'server', server_time => '1000' },
			]);
		}
		if ($sql =~ /^select value, server_time from settings/) {
			return FakeRows->new([ { value => '[house-newer]', server_time => '9000' } ]);
		}
		push @updated, { sql => $sql, args => [ @args ] } if $sql =~ /^update settings/;
		return FakeRows->new([]);
	};
	$backfills->{'ai_custom_endpoints_house_repair'}->();
	is(scalar @updated, 0, 'a newer house row is not overwritten by a folded row');
}

done_testing();
