# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Guide.pm public/js/manager/help/02_converse_coding_wiring.js public/js/manager/help.js public/js/chunks/assistant.js
# covers:    a server-side read whose observation is the answer ends the Guide's
#           step loop and counts as a proven turn. POST /manager/help/verb
#           carries terminal=1 only for a non-app read in the terminal set that
#           succeeded, and labels that terminal read outcome 'verified' (the read
#           is its own read-back) so the ledger counts it without a thumbs-up; a
#           find that may need a following step is not terminal, a capabilities
#           lookup is not terminal (the model reads its catalogue and answers),
#           and a failed money read is never terminal. The client's result
#           object carries the marker, the step loop stops to answer on it, and
#           the answer reports the outcome it actually had rather than a flat
#           'ran' the server would keep as the stronger value.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);

use JawnOSTest;

require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# A minimal controller: the route reads params and renders JSON, nothing more.
{
	package GuideVerbTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

# Run one read through the route with the executor stubbed to the given answer.
sub run_read {
	my ($action, $reply) = @_;
	my $c = GuideVerbTestController->new(param => {
		action => encode_json($action),
		turn   => '',
		app    => '',
	});
	local *Manager::guide_verb_execute = sub { return $reply };
	Manager::action_36856($c);
	return $c->{'rendered'} || {};
}

# ---- a money read is terminal ----------------------------------------------
{
	my $out = run_read({ action => 'money', mode => 'available' },
		'You have $1234.56 available.');
	is($out->{'ok'}, 1, 'the money read succeeds');
	is($out->{'observation'}, 'You have $1234.56 available.', 'the observation is the answer');
	is($out->{'outcome'}, 'verified', 'a terminal read is its own read-back, so it is verified');
	is($out->{'terminal'}, 1, 'a succeeded money read is terminal');
}

# ---- a find read is not terminal: it may need a following step -------------
{
	my $out = run_read({ action => 'find', query => 'programming sessions' },
		'Found 3 appointments.');
	is($out->{'ok'}, 1, 'the find read succeeds');
	is($out->{'outcome'}, 'ran', 'the outcome is ran');
	ok(!exists $out->{'terminal'}, 'a find read carries no terminal marker');
}

# ---- a capabilities lookup is not terminal: the model answers from it ------
{
	my $out = run_read({ action => 'capabilities', query => 'the roof' },
		"  house set_target (app) - turn a thing on\n\nI can do that: house set_target.");
	is($out->{'ok'}, 1, 'the capabilities read succeeds');
	is($out->{'outcome'}, 'ran', 'the outcome is ran');
	ok(!exists $out->{'terminal'}, 'a capabilities read carries no terminal marker');
}

# ---- a failed money read is never terminal ---------------------------------
{
	my $out = run_read({ action => 'money', mode => 'available' },
		{ ok => 0, speech => 'I could not read the ledger.' });
	is($out->{'ok'}, 0, 'the money read fails');
	is($out->{'error'}, 'I could not read the ledger.', 'the failure carries its speech');
	ok(!exists $out->{'terminal'}, 'a failed money read carries no terminal marker');
}

# ---- funnel reads are terminal and keep their answer -----------------------
{
	ok(subs::guide_terminal_read('inventory_query'), 'inventory_query is a terminal read');
	ok(subs::guide_terminal_read('accounting_query'), 'accounting_query is a terminal read');
	ok(!subs::guide_terminal_read('find'), 'find stays non-terminal');
	my @calls;
	local *subs::guide_turn_result = sub { push @calls, [ @_ ]; return 1; };
	local *subs::db_select_simple = sub { return undef; };
	local *Manager::guide_verb_execute = sub { return 'Testing this day time totals 5h.' };
	my $c = GuideVerbTestController->new(param => {
		action => encode_json({ action => 'inventory_query', app => 'testing', mode => 'statistic', display => 'duration' }),
		turn => 'turn-inv', app => '',
	});
	Manager::action_36856($c);
	my $out = $c->{'rendered'} || {};
	is($out->{'ok'}, 1, 'the inventory read succeeds');
	is($out->{'terminal'}, 1, 'and is terminal');
	is($out->{'outcome'}, 'verified', 'a terminal read is verified');
	is(scalar @calls, 1, 'the turn result is recorded once');
	is($calls[0][5], 'Testing this day time totals 5h.',
		'the terminal observation is stored as the turn answer');
}

# ---- the client carries the marker and stops on it -------------------------
{
	my $help = read_file(root() . '/public/js/manager/help.js');
	like($help, qr/terminal:\s*!!r\.terminal/,
		'the /help/verb result object carries terminal into the callback');

	my $wiring = read_file(root() . '/public/js/manager/help/02_converse_coding_wiring.js');
	like($wiring, qr/result\.terminal\s*&&\s*result\.ok/,
		'the step loop stops to answer when the read is terminal');

	# A friendly read (recall and its kin) speaks its observation and stops;
	# the turn must still carry that answer, or the ledger shows an empty
	# answer on a turn that answered.
	like($wiring, qr/obs === friendly/,
		'the friendly branch recognises a read speaking its own observation');
	like($wiring, qr/answer: friendly, outcome: \(result && result\.outcome\) \|\| 'verified'/,
		'and reports the shown answer on the turn as verified (or the stronger outcome it already had)');

	my $assistant = read_file(root() . '/public/js/chunks/assistant.js');
	like($assistant, qr#if \(\(r && r\.turn\) && obs === friendly && !\(result && result\.staged\)\) \{[\s\S]{0,200}/manager/help/outcome#,
		'the associate reports a friendly read answer to the ledger');
	like($assistant, qr/if \(result\.terminal && result\.ok\) \{/,
		'the associate stops on a terminal read');
}

done_testing();
