# tests-for: perl/crew.pl
# covers:    a peer's Ollama model is chosen as @<hostname>/<model>, where the
#            hostname is remote_machines.hostname (what the picker stores), not
#            the peer's signatorial. _choice_context must index the advert under
#            the advert's own uname and under the remote row's hostname/name too,
#            so a chosen peer id is a strict pin rather than "has not advertised".

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require(root() . '/perl/crew.pl');
# ai_model_provider/ai_model_paid decide @peer/x is ollama_remote; load the
# domain that carries them (the harness core does not).
require(root() . '/lib/JawnOS/Domain/Device2.pm') unless defined &subs::ai_model_provider;

# The two adverts a crew cache would hold. SIGTABLE is "Table", whose own uname
# is `table`; SIGLAPTOP is "Laptop", whose own uname is `vivotop`.
my @ADVERTS = (
	{
		signatorial => 'SIGTABLE',
		abilities   => {
			hostname      => 'table',
			ollama        => 1,
			ollama_models => ['deepseek-v4.1-flash:cloud'],
			cores         => 8,
			load1         => 0,
		},
	},
	{
		signatorial => 'SIGLAPTOP',
		abilities   => {
			hostname      => 'vivotop',
			ollama        => 1,
			ollama_models => ['deepseek-v4.1-flash:cloud'],
			cores         => 8,
			load1         => 0,
		},
	},
);

# The picker's names: remote_machines.hostname paired with the advert key.
{ package CrewPeerRows;
	sub new { my ($class, @rows) = @_; return bless { rows => \@rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
}

my $ctx;
{
	no warnings 'redefine';
	local *crew::abilities = sub {
		return { hostname => 'phone', ollama => 0, ollama_models => [], cores => 4, load1 => 0 };
	};
	local *crew::advert_list = sub { return [ @ADVERTS ] };
	local *subs::ai_key_settings = sub { return () };
	local *subs::settings_grabber = sub { return {} };
	local *subs::ai_bucket_available = sub { return 1 };
	local *subs::db_select = sub {
		my ($table) = @_;
		die "unexpected db_select($table)" unless $table eq 'remote_machines';
		return CrewPeerRows->new(
			{ hostname => 'Table',  signatorial => 'SIGTABLE' },
			{ hostname => 'Laptop', signatorial => 'SIGLAPTOP' },
		);
	};
	$ctx = crew::_choice_context();
}

ok($ctx && ref $ctx->{'adverts'} eq 'HASH', 'a choice context is built');

my ($viable, $why);

# The picker's own id for the peer, resolved through remote_machines.hostname.
($viable, $why) = crew::_candidate_viable('@Table/deepseek-v4.1-flash:cloud', $ctx);
ok($viable, '@Table/<model> is viable');
like($why, qr/advertised by/, 'and names the advert as the reason');

($viable, $why) = crew::_candidate_viable('@Laptop/deepseek-v4.1-flash:cloud', $ctx);
ok($viable, '@Laptop/<model> is viable, mapped through remote_machines');
like($why, qr/advertised by/, 'and names the advert as the reason');

# The advert's own uname, so a model named by the machine itself still matches.
($viable, $why) = crew::_candidate_viable('@vivotop/deepseek-v4.1-flash:cloud', $ctx);
ok($viable, "\@vivotop/<model> is viable through the advert's own hostname");

# Casing never matters: the raw and the lowercased keys both answer.
($viable, $why) = crew::_candidate_viable('@table/deepseek-v4.1-flash:cloud', $ctx);
ok($viable, 'a lowercased hostname still matches');
($viable, $why) = crew::_candidate_viable('@TABLE/deepseek-v4.1-flash:cloud', $ctx);
ok($viable, 'and an uppercased one does too');

# The signatorial stays a key, exactly as before.
($viable, $why) = crew::_candidate_viable('@SIGTABLE/deepseek-v4.1-flash:cloud', $ctx);
ok($viable, '@<signatorial>/<model> is still viable');

# A name no advert answers to is not a pin.
($viable, $why) = crew::_candidate_viable('@Nowhere/deepseek-v4.1-flash:cloud', $ctx);
ok(!$viable, '@Nowhere/<model> is not viable');
like($why, qr/Nowhere has not advertised/, 'and says it has not advertised');

# The peer must still list the model: an advert is not a blank cheque.
($viable, $why) = crew::_candidate_viable('@Table/gemma4:cloud', $ctx);
ok(!$viable, 'a model the peer does not list is not viable');
like($why, qr/Table does not list gemma4:cloud/, 'and says which model is missing');

# --- ai.balance: the one house-wide balance read, elected by the Crew -------
my $bal = crew::job_kind('ai.balance');
ok($bal, 'the Crew registry knows ai.balance');
ok((grep { $_ eq 'ai_keys' } @{ $bal->{'needs'} || [] }),
	'and gates it on a machine that holds a provider key');
is($bal->{'timeout'}, 120, 'the provider reads run in sequence, so the job allows for them');
ok(!crew::job_caches('ai.balance'), 'the house-wide reading is not kept in the job cache');

ok(crew::can('ai.balance', { ai_keys => 1, load1 => 0, cores => 2, tools => {} }),
	'a machine with a provider key can read balances');
ok(!crew::can('ai.balance', { ai_keys => 0, load1 => 0, cores => 2, tools => {} }),
	'a machine with no provider key cannot');
# The always-on server must keep sampling while it is busy. A balance read is a
# few short HTTPS GETs, so it is exempt from the load gate; an ordinary light
# kind is not, and still drops out under the same load.
ok(crew::can('ai.balance', { ai_keys => 1, load1 => 999, cores => 2, tools => {} }),
	'a heavily loaded machine can still read balances');
ok(!crew::can('noop', { tools => {}, load1 => 999, cores => 2 }),
	'an ordinary light job is still load-gated');

# The handler hands back exactly the capture's hashref.
{
	no warnings 'redefine';
	local *subs::ai_balance_capture = sub { return { at => 1, read => 0 } };
	is_deeply(crew::_job_ai_balance_read(), { at => 1, read => 0 },
		'the balance job returns the capture hashref');
}
{
	no warnings 'redefine';
	local *subs::ai_balance_capture = sub { return undef };
	my $ok = eval { crew::_job_ai_balance_read(); 1 };
	ok(!$ok, 'a capture that returns nothing fails the job');
	like($@, qr/ai\.balance produced no reading/, 'and says why');
}

# elect() names one reader every machine agrees on. Pin the clock so read_at
# ages are deterministic, and build adverts with the given device and liveness.
my $NOW = 1_700_000_000_000;
sub _adv {
	my ($sig, $type, $ai_keys, $read_at) = @_;
	return {
		signatorial => $sig,
		abilities   => {
			signatorial => $sig, device_type => $type, ai_keys => $ai_keys,
			on_ac => 1, load1 => 0, cores => 4,
		},
		read_at => $read_at,
	};
}
{
	no warnings 'redefine';
	local *subs::rightNow = sub { return $NOW };
	local *crew::abilities = sub { return { signatorial => 'SELF', device_type => 'mobile', ai_keys => 1, on_ac => 1, load1 => 0, cores => 4 } };
	local *crew::advert_list = sub { return [
		_adv('COMP', 'computer', 1, $NOW - 60_000),
		_adv('SRV',  'server',   1, $NOW - 60_000),
	] };
	is(crew::elect('ai.balance', live_ms => 8 * 60 * 1000), 'SRV',
		'a server outranks a computer as the reader');
}
{
	no warnings 'redefine';
	local *subs::rightNow = sub { return $NOW };
	local *crew::abilities = sub { return { signatorial => 'SELF', device_type => 'mobile', ai_keys => 1, on_ac => 1, load1 => 0, cores => 4, tools => {} } };
	local *crew::advert_list = sub { return [
		{ signatorial => 'BUSYSRV', read_at => $NOW - 60_000, abilities => {
			signatorial => 'BUSYSRV', device_type => 'server', ai_keys => 1,
			on_ac => 1, load1 => 999, cores => 2, tools => {},
		} },
	] };
	is(crew::elect('ai.balance', live_ms => 8 * 60 * 1000), 'BUSYSRV',
		'a busy always-on server is still elected, so a sleeping phone cannot leave holes');
}
{
	no warnings 'redefine';
	local *subs::rightNow = sub { return $NOW };
	local *crew::abilities = sub { return { signatorial => 'SELF', device_type => 'computer', ai_keys => 1, on_ac => 1, load1 => 0, cores => 4 } };
	local *crew::advert_list = sub { return [
		_adv('STALE', 'server', 1, $NOW - 9 * 60 * 1000),
	] };
	is(crew::elect('ai.balance', live_ms => 8 * 60 * 1000), 'SELF',
		'a peer staler than live_ms is dropped, leaving the live self');
}
{
	no warnings 'redefine';
	local *subs::rightNow = sub { return $NOW };
	local *crew::abilities = sub { return { signatorial => 'SELF', device_type => 'computer', ai_keys => 1, on_ac => 1, load1 => 0, cores => 4 } };
	local *crew::advert_list = sub { return [] };
	is(crew::elect('ai.balance', live_ms => 8 * 60 * 1000), 'SELF',
		'the machine elects itself when it is the only able one');
}
{
	no warnings 'redefine';
	local *subs::rightNow = sub { return $NOW };
	local *crew::abilities = sub { return { signatorial => 'SELF', device_type => 'computer', ai_keys => 0, on_ac => 1, load1 => 0, cores => 4 } };
	local *crew::advert_list = sub { return [] };
	is(crew::elect('ai.balance', live_ms => 8 * 60 * 1000), undef,
		'and elects nobody when no machine is able');
}
is(crew::elect('no_such_kind'), undef, 'an unknown kind elects nobody');

done_testing();
