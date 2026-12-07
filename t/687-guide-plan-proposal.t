# tests-for: perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/AgentTools.pm
# covers:    Phase 3 of the data-plan registry: the Guide proposes a plan rule
#           from a miss or a correction. request_tool carries a `plan` object and
#           its description says a person approves and merges it, never the Guide.
#           The executor files a `plan` row through subs::agent_tool_create with
#           source=guide, the why as notes, and read_only=1; it never approves,
#           merges, writes a setting or runs the plan, and it never claims the
#           plan works. An invalid rule is refused by the real DataPlanRegistry
#           validator and the speech names the refusal with nothing changed.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Controller/manager_help.pm';
require JawnOS::Domain::Loader;

# Preload the real modules so a later local *subs::... stub is not overwritten
# when the domain lazily loads.
subs::preload($_) for qw(
	agent_tool_create agent_tool_transition agent_tool_merge setting_setter
	data_plan_rule_validate
);

# ------------------------------------------------------------ the declaration
my ($tool) = grep { ($_->{'name'} // '') eq 'request_tool' } @gb::guide_tools;
ok($tool, 'request_tool is a declared guide tool');
ok($tool && exists $tool->{'args'}{'plan'}, 'it takes a plan rule');
like($tool->{'args'}{'plan'} // '', qr/JSON object/i, 'the plan arg is described as a JSON object');
like($tool->{'args'}{'plan'} // '', qr/pattern/i, 'and names the pattern');
my $desc = $tool->{'desc'} // '';
like($desc, qr/plan rule/i, 'its description talks about plan rules');
like($desc, qr/kind=plan/, 'and the kind=plan proposal');
like($desc, qr/closed word list/i, 'and the closed word pattern');
like($desc, qr/read-only/i, 'and that the rule is read-only');
like($desc, qr/a person approves and merges it/i, 'and that a person approves and merges it');
like($desc, qr/never claim it works yet/i, 'and never to claim it works');
like($desc, qr/new primitive, table, column, action or write/i,
	'and to keep the patch/definition path for a primitive gap');
like($desc, qr/\{"name":"spend_trailing_year"/, 'and carries a JSON example');
unlike($desc, qr/you (?:can |may |should )*approve|approve it yourself/i,
	'the description does not let the Guide approve');
unlike($desc, qr/you (?:can |may |should )*merge|merge it yourself/i,
	'and does not let the Guide merge');

# The embedded example must actually validate against the real seam.
my ($json) = $desc =~ /(\{"name":"spend_trailing_year".*?"read_only":1\})/s;
ok($json, 'the description carries the full JSON example');
if ($json) {
	require Mojo::JSON;
	my $rule = Mojo::JSON::decode_json($json);
	my $valid = subs::data_plan_rule_validate($rule);
	ok($valid->{'ok'}, 'the example JSON validates') or diag explain($valid);
}

# ------------------------------------------------------------ request_tool resolves
package FakeGuideController;
sub new { bless {}, shift }

package main;

my $valid = {
	name     => 'spend_trailing_year',
	words    => [ 'in the last year', 'over the past year' ],
	pattern  => {
		all  => ['spend'],
		any  => [ 'last year', 'past year', '12 months' ],
		none => ['last calendar year'],
	},
	kind     => 'action',
	action   => { action => 'money', mode => 'spend', period => 'trailing_year' },
	format   => 'money_speech',
	examples => [ {
		question => 'how much did I spend in the last year',
		expect   => { action => 'money', period => 'trailing_year' },
	} ],
	priority   => 50,
	confidence => 0.9,
};

my @created;
local *subs::agent_tool_create = sub {
	my ($req) = @_;
	push @created, { %{ $req || {} } };
	return { ok => 1, uuid => 'plan-1' };
};

{
	@created = ();
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', kind => 'plan',
		plan   => { %{$valid} },
		why    => 'they corrected last year to in the last year',
	});
	is(scalar(@created), 1, 'a plan proposal files one row');
	my $req = $created[0] || {};
	is($req->{'requested_by'}, 'guide', 'the row is filed by the Guide');
	is($req->{'kind'}, 'plan', 'as a plan');
	my $spec = $req->{'spec'} || {};
	is(ref $spec, 'HASH', 'with the rule as a spec hash');
	is($spec->{'name'}, 'spend_trailing_year', 'the rule keeps its name');
	is($spec->{'source'}, 'guide', 'the source defaults to guide');
	is($spec->{'notes'}, 'they corrected last year to in the last year',
		'and the why becomes the notes');
	is($spec->{'read_only'}, 1, 'and the rule is forced read-only');
	like($out, qr/plan rule/i, 'the speech calls it a plan rule');
	like($out, qr/nothing has changed/i, 'and says nothing has changed');
	unlike($out, qr/it is done|now works|has been added|is live|the plan is live/i,
		'and never claims the plan works');
}

# The spec key is the other accepted shape.
{
	@created = ();
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', kind => 'plan', spec => { %{$valid} },
	});
	is(scalar(@created), 1, 'a rule may also arrive as spec');
	is($created[0]{'spec'}{'source'}, 'guide', 'and is still stamped guide');
	like($out, qr/nothing has changed/i, 'and changes nothing');
}

# A plan without a rule asks for one and files no row.
{
	@created = ();
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', kind => 'plan', why => 'they corrected it',
	});
	is(scalar(@created), 0, 'no rule means no row');
	like($out, qr/(?:give|need) .*?(?:plan rule|rule|plan)/i, 'it asks for the rule');
	like($out, qr/nothing has changed/i, 'and says nothing has changed');
}

# ------------------------------------------------------------ invalid rule refused
{
	my $invalid = { %{$valid}, name => 'Not Valid' };
	my $v = subs::data_plan_rule_validate($invalid);
	ok(!$v->{'ok'}, 'the real validator refuses the invalid rule');
	my $err = $v->{'error'} // '';
	ok(length $err, 'the validator names the refusal') or diag explain($v);

	local *subs::agent_tool_create = sub { return { ok => 0, error => $err } };
	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', kind => 'plan', plan => $invalid, why => 'they corrected it',
	});
	like($out, qr/could not file that plan/i, 'the speech says the plan could not be filed');
	like($out, qr/\Q$err\E/, 'and names the refusal');
	like($out, qr/nothing has changed/i, 'and says nothing changed');
}

# ------------------------------------------------------------ no approval, merge or write
{
	my (@transitions, @merges, @settings);
	local *subs::agent_tool_create = sub { return { ok => 1, uuid => 'plan-2' } };
	local *subs::agent_tool_transition = sub { push @transitions, [ @_ ]; return { ok => 1 } };
	local *subs::agent_tool_merge = sub { push @merges, [ @_ ]; return { ok => 1 } };
	local *subs::setting_setter = sub { push @settings, [ @_ ]; return 1 };

	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'request_tool', kind => 'plan', plan => { %{$valid} },
		why => 'they corrected it',
	});
	like($out, qr/nothing has changed/i, 'the proposal changes nothing');
	is(scalar(@transitions), 0, 'the Guide never transitions the row');
	is(scalar(@merges), 0, 'the Guide never merges the row');
	is(scalar(@settings), 0, 'the Guide never writes the plan setting');
}

done_testing();
