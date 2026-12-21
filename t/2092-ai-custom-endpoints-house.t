# tests-for: lib/JawnOS/Domain/Name.pm lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Ai3.pm lib/JawnOS/Domain/Accounting.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_functions.pl perl/help/topics_apps.pl
# covers:    The custom OpenAI-compatible endpoint list and its API key are
#            house-wide (device = 'all'), legacy per-device rows keep working
#            until the backfill/save moves them, and Command Code's Provider API
#            reports a dollar balance instead of "no balance API".

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::UserAgent;
use File::Slurp qw(read_file);
use JawnOSTest;

subs::preload($_) for qw(
	ai_house_setting setting_grabber settings_grabber ai_custom_endpoints
	ai_provider_is_custom ai_command_code_balance_url ai_command_code_balance_row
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
my $row = subs::ai_command_code_balance_row(
	{ credits => { monthlyCredits => 69.98, purchasedCredits => 5, freeCredits => 0.5 } }, 200);
	cmp_ok(abs($row->{'available'} - 75.48), '<', 1e-9,
		'monthly, purchased and free credits are one available balance');
	is($row->{'currency'}, 'USD', 'the Command Code balance is in dollars');
	ok(!defined $row->{'note'}, 'a readable balance needs no note');
my $zero = subs::ai_command_code_balance_row(
	{ credits => { monthlyCredits => 0, purchasedCredits => 0, freeCredits => 0 } }, 200);
	is($zero->{'available'}, 0, 'a zero balance is still a readable figure');
my $refused = subs::ai_command_code_balance_row(undef, 401);
	like($refused->{'note'}, qr/key/i, 'a refused key names the key');
my $unreadable = subs::ai_command_code_balance_row({}, 200);
	like($unreadable->{'note'}, qr/could not read/i, 'an unknown document says it could not read');

{
	no warnings 'redefine';
	my ($written, $ua);
	local *subs::ai_balance_report = sub { return { at => 0, rows => [], history => {} } };
	local *subs::ai_key_settings = sub { return ('custom_command_code_key') };
	local *subs::settings_grabber = sub { return { custom_command_code_key => 'fixture-key' } };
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
	is($cc->{'currency'}, 'USD', 'in dollars');
	cmp_ok(abs($cc->{'available'} - 69.98), '<', 0.001, 'with the credits API sum');
	ok(!defined $cc->{'note'}, 'and not as no balance API');
	is($ua->{'calls'}[0]{'url'}, 'https://api.commandcode.ai/v1/billing/credits',
		'it asked the Command Code billing endpoint');
	is($ua->{'calls'}[0]{'headers'}{'Authorization'}, 'Bearer fixture-key',
		'with the endpoint API key');
}

done_testing();
