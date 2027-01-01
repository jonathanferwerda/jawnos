#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Consultant.pm public/js/manager/design/06_consultant.js lib/JawnOS/Domain/Loader.pm docs/design-roadmap.md
# covers:    Design slice 9: the consultant's structured context, plan validation on a copy,
#            applying ops one at a time, refusing a derived-value write, scenarios and compare,
#            the safety and privacy notes, a mocked model reply (fenced JSON, bad JSON,
#            forbidden op) and the consultant dispatcher.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

my $root = "$FindBin::Bin/..";

package subs;
sub rightNow { return 1767225600000 }

package main;

require "$root/lib/JawnOS/Domain/Design/Analysis.pm";
require "$root/lib/JawnOS/Domain/Design/Consultant.pm";

sub fixture_doc {
	return {
		version => 1, name => 'Consultant fixture', units => { display => 'cm' }, pack => 'house',
		params => {
			wall_t => { value => 10, unit => 'cm' },
			supply => { value => 12, unit => 'V' },
			load_a => { value => 10, unit => 'A' },
		},
		entities => [
			{ type => 'wall', id => 'w1', props => { from => { x => 0, y => 0 }, to => { x => 4000, y => 0 }, thickness_mm => 100, height_mm => 2700, kind => 'interior' }, relations => [], provenance => { kind => 'measured', source => 'site' } },
		],
		derived => {},
		variants => [], exports => [],
	};
}

my $tools = subs::design_consultant_tools();
ok( $tools->{ok}, 'tools answer ok' );
ok( (grep { $_ eq 'set_parameter' } @{ $tools->{ops} }), 'tools list set_parameter' );
ok( (grep { $_ eq 'propose_scenario' } @{ $tools->{ops} }), 'tools list propose_scenario' );
ok( (grep { $_ eq 'compare_scenario' } @{ $tools->{ops} }), 'tools list compare_scenario' );
ok( (grep { $_ eq 'write_derived' } @{ $tools->{forbidden} }), 'tools forbid write_derived' );
like( $tools->{safety}, qr/qualified professional/, 'tools carry the safety note' );
like( $tools->{privacy}, qr/screenshot/, 'tools carry the privacy note' );

# Context: structured design, not a screenshot.
my $doc = fixture_doc();
subs::design_analysis_record($doc, 'p1', 'dc_power', { voltage => 'supply', current => 'load_a', duration => '1 h' });
my $ctx = subs::design_consultant_context($doc, selected => [ 'w1' ]);
ok( $ctx->{ok}, 'context answers ok' );
is( $ctx->{context}{name}, 'Consultant fixture', 'context names the design' );
is( scalar @{ $ctx->{context}{entities} }, 1, 'context lists the entity' );
is( $ctx->{context}{entities}[0]{id}, 'w1', 'context names the entity id' );
is( $ctx->{context}{entities}[0]{props}{thickness_mm}, '100', 'context carries the entity props' );
is( $ctx->{context}{params}{wall_t}, '10 cm', 'context shows the evaluated parameter' );
is( $ctx->{context}{analyses}{p1}{outputs}{power}, '120 W', 'context shows the analysis output' );
is( $ctx->{context}{selected}[0]{id}, 'w1', 'context carries the selected entities' );
like( $ctx->{text}, qr/wall_t/, 'context renders JSON text with the parameter' );
like( $ctx->{privacy}, qr/structured design document/, 'context repeats the privacy rule' );

# Plan validation runs on a copy: nothing inside the document changes.
my $good_plan = { ops => [
	{ op => 'set_parameter', name => 'wall_t', value => 12, unit => 'cm' },
	{ op => 'run_analysis', id => 'p2', primitive => 'dc_power', input_exprs => { voltage => 'supply', current => 'load_a', duration => '2 h' }, title => 'Two hour load' },
	{ op => 'recompute_analysis', id => 'p1' },
	{ op => 'add_entity', type => 'wall', id => 'w2', props => { thickness_mm => 150 } },
	{ op => 'edit_entity', id => 'w2', props => { height_mm => 2700 } },
	{ op => 'delete_entity', id => 'w2' },
] };
my $val = subs::design_consultant_plan_validate($doc, $good_plan);
ok( $val->{ok}, 'a valid plan validates' );
is( $val->{count}, 6, 'six ops in the validated plan' );
is( $val->{ops}[0]{op}, 'set_parameter', 'the first validated op is set_parameter' );
like( $val->{ops}[0]{summary}, qr/wall_t = 12 cm/, 'the op summary names the parameter value' );
is( scalar @{ $val->{errors} }, 0, 'no errors in the valid plan' );
is( $doc->{params}{wall_t}{value}, 10, 'validation leaves the stored parameter unchanged' );
ok( !$doc->{derived}{p2}, 'validation leaves the stored derived values unchanged' );
is( scalar @{ $doc->{entities} }, 1, 'validation leaves the entities unchanged' );
ok( scalar @{ $val->{warnings} } >= 1, 'the validated plan carries the safety warning' );

# Apply the validated ops one at a time on the real document.
my $a1 = subs::design_consultant_apply_op($doc, $val->{ops}[0]);
ok( $a1->{ok}, 'apply set_parameter' );
approx( $doc->{params}{wall_t}{value}, 12, 1e-9, 'the parameter is now 12 cm' );
my $a2 = subs::design_consultant_apply_op($doc, $val->{ops}[1]);
ok( $a2->{ok}, 'apply run_analysis' );
ok( $doc->{derived}{p2}, 'the new analysis is recorded' );
is( $doc->{derived}{p2}{outputs}{power}{display}, '120 W', 'the new analysis computes 120 W' );
is( $doc->{derived}{p2}{outputs}{energy_wh}{display}, '240 Wh', 'the new analysis computes 240 Wh for 2 h' );
is( $doc->{derived}{p2}{title}, 'Two hour load', 'the analysis title rides through' );
my $a3 = subs::design_consultant_apply_op($doc, $val->{ops}[2]);
ok( $a3->{ok}, 'apply recompute_analysis' );
my $a4 = subs::design_consultant_apply_op($doc, $val->{ops}[3]);
ok( $a4->{ok}, 'apply add_entity' );
is( scalar @{ $doc->{entities} }, 2, 'the entity was added' );
is( $doc->{entities}[1]{id}, 'w2', 'the added entity has the planned id' );
is( $doc->{entities}[1]{provenance}{kind}, 'guessed', 'a new entity defaults to guessed provenance' );
my $a5 = subs::design_consultant_apply_op($doc, $val->{ops}[4]);
ok( $a5->{ok}, 'apply edit_entity' );
is( $doc->{entities}[1]{props}{height_mm}, 2700, 'the edit changed the prop' );
is( $doc->{entities}[1]{props}{thickness_mm}, 150, 'the edit kept the other prop' );
my $a6 = subs::design_consultant_apply_op($doc, $val->{ops}[5]);
ok( $a6->{ok}, 'apply delete_entity' );
is( scalar @{ $doc->{entities} }, 1, 'the deleted entity is gone' );

# Provenance rule: a consultant-created entity may not claim datasheet or
# measured without its evidence; anything short stays guessed.
my $pv1 = subs::design_consultant_plan_validate($doc, { ops => [ { op => 'add_entity', type => 'part', id => 'datasheet_claim', props => { mass_kg => 2 }, provenance => { kind => 'datasheet' } } ] });
ok( $pv1->{ok}, 'an entity op with a datasheet claim validates' ) or diag(join('; ', map { $_->{message} } @{ $pv1->{errors} || [] }));
is( $pv1->{ops}[0]{provenance}{kind}, 'guessed', 'datasheet without quote, source and page is kept guessed' );
is( $pv1->{ops}[0]{provenance}{source}, 'consultant', 'a consulted entity names the consultant as source' );
my $pv2 = subs::design_consultant_plan_validate($doc, { ops => [ { op => 'add_entity', type => 'part', id => 'measured_claim', props => { mass_kg => 2 }, provenance => { kind => 'measured' } } ] });
is( $pv2->{ops}[0]{provenance}{kind}, 'guessed', 'measured without a source is kept guessed' );
my $pv3 = subs::design_consultant_plan_validate($doc, { ops => [ { op => 'add_entity', type => 'part', id => 'real_spec', props => { mass_kg => 2 }, provenance => { kind => 'datasheet', source => 'spec.pdf', quote => 'Mass 2 kg', page => '12' } } ] });
is( $pv3->{ops}[0]{provenance}{kind}, 'datasheet', 'datasheet with quote, source and page keeps datasheet' );
my $pa1 = subs::design_consultant_apply_op($doc, $pv1->{ops}[0]);
ok( $pa1->{ok}, 'apply the datasheet-claim entity' );
my ($pe) = grep { ($_->{id} // '') eq 'datasheet_claim' } @{ $doc->{entities} };
ok( $pe, 'the claimed entity was stored' );
is( $pe->{provenance}{kind}, 'guessed', 'the stored entity keeps guessed provenance' );
my $ask_prov = subs::design_consultant_ask($doc, 'add a part', mock_reply => '{"ops":[{"op":"add_entity","type":"part","id":"p_claim","props":{"mass_kg":1},"provenance":{"kind":"datasheet"}}]}');
ok( $ask_prov->{ok}, 'a mocked entity plan validates' ) or diag($ask_prov->{message} // '');
is( $ask_prov->{plan}{ops}[0]{provenance}{kind}, 'guessed', 'a mock reply claiming datasheet without evidence is downgraded to guessed' );

# A derived value can never be written by the consultant.
my $wval = subs::design_consultant_plan_validate($doc, { ops => [ { op => 'write_derived', id => 'p1', value => 999 } ] });
ok( !$wval->{ok}, 'a write_derived plan is refused' );
is( $wval->{errors}[0]{error}, 'derived_value_forbidden', 'the refusal names derived_value_forbidden' );
my $wapply = subs::design_consultant_apply_op($doc, { op => 'set_output', id => 'p1', value => 999 });
ok( !$wapply->{ok}, 'applying a derived write is refused' );
is( $wapply->{error}, 'derived_value_forbidden', 'apply names derived_value_forbidden' );
is( $doc->{derived}{p1}{outputs}{power}{display}, '120 W', 'the derived output is unchanged' );
my $unk = subs::design_consultant_plan_validate($doc, { ops => [ { op => 'teleport' } ] });
is( $unk->{errors}[0]{error}, 'unknown_op', 'an unknown op is refused' );
my $bad = subs::design_consultant_plan_validate($doc, 'not a plan');
is( $bad->{error}, 'bad_plan', 'a non-plan is refused' );
my $dup = subs::design_consultant_plan_validate($doc, { ops => [ { op => 'add_entity', type => 'wall', id => 'w1' } ] });
is( $dup->{errors}[0]{error}, 'duplicate_entity', 'a duplicate entity id is refused' );
my $missing = subs::design_consultant_plan_validate($doc, { ops => [ { op => 'edit_entity', id => 'nope', props => { a => 1 } } ] });
is( $missing->{errors}[0]{error}, 'entity_not_found', 'editing a missing entity is refused' );

# Scenarios: propose a variant and compare it with the base.
my $scen_plan = { ops => [
	{ op => 'propose_scenario', name => 'high', note => 'double the voltage', overrides => [ { param => 'supply', value => 24, unit => 'V' } ] },
] };
my $sval = subs::design_consultant_plan_validate($doc, $scen_plan);
ok( $sval->{ok}, 'a propose_scenario plan validates' ) or diag(join('; ', map { $_->{message} } @{ $sval->{errors} || [] }));
my $sapply = subs::design_consultant_apply_op($doc, $sval->{ops}[0]);
ok( $sapply->{ok}, 'apply propose_scenario' );
is( scalar @{ $doc->{variants} }, 1, 'the scenario is a variant on the document' );
is( $doc->{variants}[0]{name}, 'high', 'the scenario keeps its name' );
my $cmp_plan = { ops => [ { op => 'compare_scenario', a => 'base', b => 'high' } ] };
my $cval = subs::design_consultant_plan_validate($doc, $cmp_plan);
ok( $cval->{ok}, 'a compare_scenario plan validates' ) or diag(join('; ', map { $_->{message} } @{ $cval->{errors} || [] }));
my ($prow) = grep { ($_->{output} // '') eq 'power' } @{ $cval->{ops}[0]{result}{rows} || [] };
ok( $prow, 'the compare result has a power row' );
is( $prow->{a}, '120 W', 'the base power is 120 W' );
is( $prow->{b}, '240 W', 'the high scenario power is 240 W' );
like( $prow->{delta}, qr/120 W/, 'the compare delta is 120 W' );
my $rval = subs::design_consultant_plan_validate($doc, { ops => [ { op => 'run_rules' } ] });
ok( $rval->{ok}, 'run_rules validates' );
my $rapply = subs::design_consultant_apply_op($doc, $rval->{ops}[0]);
ok( $rapply->{ok}, 'apply run_rules' );
is( $rapply->{result}{summary}{total}, 7, 'the rules run reports seven rules' );
# The candidate's field is measured from its source: design_part_candidate_validate
# is live now (it was behind a dead defined-&subs:: guard, job 00001233), and a
# bare guess is refused until it is accepted.
my $part_plan = { ops => [ { op => 'propose_part', candidate => { fields => { name => 'resistor 10k', resistance_kohm => 10 }, provenance => { name => { kind => 'measured', source => 'consultant' }, resistance_kohm => { kind => 'measured', source => 'consultant' } }, source => 'consultant' } } ] };
my $pval = subs::design_consultant_plan_validate($doc, $part_plan);
ok( $pval->{ok}, 'propose_part validates' ) or diag(join('; ', map { $_->{message} } @{ $pval->{errors} || [] }));
my $papply = subs::design_consultant_apply_op($doc, $pval->{ops}[0]);
ok( $papply->{ok}, 'apply propose_part' );
is( $papply->{result}{review}, 1, 'the part candidate lands for review' );
is( scalar @{ $doc->{part_candidates} }, 1, 'the candidate is held on the document for review' );

# Safety: a structural op is flagged to verify with a professional.
my $beam_plan = { ops => [ { op => 'run_analysis', id => 'hdr', primitive => 'beam_deflection', input_exprs => { load => '1000 N', span => '2 m', second_moment => '1000000 mm4' } } ] };
my $bval = subs::design_consultant_plan_validate(fixture_doc(), $beam_plan);
ok( $bval->{ok}, 'the header analysis validates' ) or diag(join('; ', map { $_->{message} } @{ $bval->{errors} || [] }));
is( $bval->{ops}[0]{verify}, 1, 'the header op is flagged verify-with-a-professional' );
ok( (grep { /qualified professional/ } @{ $bval->{warnings} }), 'the plan warning names the professional check' );

# Mocked model replies.
my $mdoc = fixture_doc();
subs::design_analysis_record($mdoc, 'p1', 'dc_power', { voltage => 'supply', current => 'load_a', duration => '1 h' });
my $ask = subs::design_consultant_ask($mdoc, 'Make the wall thicker', mock_reply => 'Sure! ```json
{"ops":[{"op":"set_parameter","name":"wall_t","value":15,"unit":"cm"}],"explanation":"Thicker wall."}
```', model => 'mock-model');
ok( $ask->{ok}, 'a mocked consultant reply validates' ) or diag($ask->{message} // '');
is( $ask->{model}, 'mock-model', 'the response names the model' );
is( $ask->{explanation}, 'Thicker wall.', 'the explanation rides along' );
is( $ask->{plan}{count}, 1, 'the reply parsed one op' );
is( $ask->{applied}, 0, 'asking never applies the plan' );
is( $mdoc->{params}{wall_t}{value}, 10, 'asking leaves the document unchanged' );
my $ask2 = subs::design_consultant_ask($mdoc, 'Cheat', mock_reply => '{"ops":[{"op":"write_derived","id":"p1","value":1}]}');
ok( !$ask2->{ok}, 'a reply with a derived write is refused' );
is( $ask2->{error}, 'plan_refused', 'the refusal names plan_refused' );
is( $ask2->{plan}{errors}[0]{error}, 'derived_value_forbidden', 'the plan error names derived_value_forbidden' );
my $ask3 = subs::design_consultant_ask($mdoc, 'hi', mock_reply => 'no json here');
is( $ask3->{error}, 'bad_model_reply', 'a non-JSON reply is named bad_model_reply' );
my $ask4 = subs::design_consultant_ask($mdoc, 'hi', mock_reply => '{}', mock_error => 'model down');
is( $ask4->{error}, 'model_unavailable', 'a model error is named model_unavailable' );
my $seen = {};
my $ask5 = subs::design_consultant_ask($mdoc, 'Raise the voltage', caller => sub {
	my ($role, $messages, $thinking) = @_;
	$seen->{role} = $role;
	$seen->{system} = $messages->[0]{content};
	$seen->{user} = $messages->[1]{content};
	return ('{"ops":[{"op":"set_parameter","name":"supply","value":24,"unit":"V"}]}', undef);
});
ok( $ask5->{ok}, 'a caller-injected model reply validates' ) or diag($ask5->{message} // '');
is( $seen->{role}, $ask5->{role}, 'the caller received the resolved role' );
like( $seen->{user}, qr/Raise the voltage/, 'the question is sent to the model' );
like( $seen->{system}, qr/Never write a derived value/, 'the system prompt forbids derived writes' );
like( $seen->{system}, qr/wall_t/, 'the system prompt carries the design context' );
like( $seen->{system}, qr/Safety-critical values/, 'the system prompt carries the safety rule' );

# The dispatcher.
my $d0 = subs::design_consultant_handle({ op => 'tools' });
ok( $d0->{ok}, 'handle tools' );
ok( defined $d0->{role}, 'handle tools names the role' );
my $d1 = subs::design_consultant_handle({ op => 'context', document => fixture_doc() });
ok( $d1->{ok}, 'handle context' );
my $d2 = subs::design_consultant_handle({ op => 'plan', document => fixture_doc(), plan => [] });
ok( $d2->{ok}, 'handle plan validates an empty plan' );
my $d3 = subs::design_consultant_handle({ op => 'ask', document => $mdoc, question => 'Thicker wall', mock_reply => '{"ops":[{"op":"set_parameter","name":"wall_t","value":15,"unit":"cm"}]}' });
ok( $d3->{ok}, 'handle ask with a mock reply' );
my $d4 = subs::design_consultant_handle({ op => 'apply', document => fixture_doc(), operation => { op => 'set_parameter', name => 'wall_t', value => 15, unit => 'cm' } });
ok( $d4->{ok}, 'handle apply' );
approx( $d4->{document}{params}{wall_t}{value}, 15, 1e-9, 'handle apply changed the returned document' );
my $d5 = subs::design_consultant_handle({ op => 'apply', document => fixture_doc(), operation => { op => 'write_derived', id => 'p1', value => 1 } });
ok( !$d5->{ok}, 'handle apply refuses a derived write' );
is( $d5->{error}, 'derived_value_forbidden', 'handle apply names derived_value_forbidden' );
is( subs::design_consultant_handle({ op => 'nope', document => fixture_doc() })->{error}, 'unknown_op', 'handle refuses an unknown op' );
is( subs::design_consultant_handle({ op => 'context' })->{error}, 'no_document', 'handle needs a document or session' );

# The panel part ships and carries no formula mirror; it calls the consultant route.
my $js_path = "$root/public/js/manager/design/06_consultant.js";
ok( -f $js_path, 'the consultant panel part exists' );
my $js = '';
if (open my $fh, '<', $js_path) { local $/; $js = <$fh>; close $fh; }
like( $js, qr{/manager/design/consultant}, 'the part calls the consultant route' ) if length $js;
like( $js, qr/designConsultantAsk|designConsultantApply/, 'the part has the ask/apply functions' ) if length $js;
like( $js, qr/function designConsultantLog\(/, 'the part appends to the bottom chat log' ) if length $js;
like( $js, qr/design_chat_row/, 'the chat log renders chat rows' ) if length $js;
like( $js, qr/design_consultant_log/, 'the chat log targets the bottom dock log' ) if length $js;
unlike( $js, qr/rail\.insertAdjacentHTML/, 'the consultant no longer injects a side-rail fold' ) if length $js;
unlike( $js, qr/new THREE|design_geometry/, 'the consultant part does no geometry' ) if length $js;
like( $js, qr/function designConsultantRestoreLog\(/, 'the chat log restores from the saved design' ) if length $js;
like( $js, qr/consultant_log/, 'the chat log rides the design document' ) if length $js;
like( $js, qr/DESIGN_CONSULTANT_LOG_MAX\s*=\s*100/, 'the saved chat log is capped at 100 rows' ) if length $js;
like( $js, qr/DESIGN_CONSULTANT_ROW_MAX\s*=\s*4096/, 'each saved chat row is bounded to 4 KiB' ) if length $js;
like( $js, qr/designConsultantRemember\(/, 'logged rows are remembered in the document' ) if length $js;
like( $js, qr/design_chat_time/, 'chat rows carry a quiet timestamp' ) if length $js;
like( $js, qr/designConsultantSetRow\(thinking/, 'a pending row is updated in place rather than persisted twice' ) if length $js;
like( $js, qr/keydown', '#design_consultant_prompt'/, 'the chat prompt handles keydown for Enter to ask' ) if length $js;
like( $js, qr/e\.key === 'Enter' && !e\.shiftKey/, 'Enter sends and Shift+Enter keeps a newline' ) if length $js;
like( $js, qr/designConsultantAsk\(\)/, 'Enter runs designConsultantAsk' ) if length $js;
require "$root/lib/JawnOS/Domain/Design.pm";
my $logdoc = subs::design_document_normalise({ version => 1, name => 'Chat log fixture', consultant_log => [ { kind => 'ask', text => 'Thicker wall', at => 123 } ] });
is( ref $logdoc->{'consultant_log'}, 'ARRAY', 'the document normaliser keeps the saved chat log' );
is( $logdoc->{'consultant_log'}[0]{'text'}, 'Thicker wall', 'and the chat rows survive the document round trip' );
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 1 unless defined $node && length $node && -x $node;
	my $err = `$node --check '$js_path' 2>&1`;
	is( $?, 0, 'node --check passes on the consultant part' ) or diag($err);
}

# The route, controller and manifest wiring.
sub slurp { my ($p) = @_; my $s = ''; if (open my $fh, '<', $p) { local $/; $s = <$fh>; close $fh; } return $s; }
	my $routes = slurp("$root/lib/JawnOS/Routes/manager_design.pm");
like( $routes, qr{44903, 'post', '/manager/design/consultant', 'action_44903'}, 'the consultant route is registered as action_44903' );
my $ctrl = slurp("$root/lib/JawnOS/Controller/manager_design.pm");
like( $ctrl, qr/&subs::design_consultant_handle\(\$req\)/, 'the controller calls the consultant handler directly' );
unlike( $ctrl, qr/consultant_unavailable/, 'the controller has no dead dynamic defined-& guard' );
my $manifest = slurp("$root/public/js/manager/design.js");
like( $manifest, qr/06_consultant\.js/, 'the design.js manifest names the consultant part' );

done_testing();

sub approx {
	my ($got, $want, $tol, $name) = @_;
	$tol = 1e-6 unless defined $tol;
	ok( defined $got && abs($got - $want) <= $tol, $name . (defined $got ? " (got $got, want $want)" : ' (got undef)') );
}
