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

done_testing();
