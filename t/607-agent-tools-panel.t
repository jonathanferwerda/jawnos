# tests-for: templates/configure/qa_panel.html.ep templates/configure/agent_tools.html.ep public/js/manager/configure/15_agent_tools.js public/js/manager/configure.js
# covers:    Configure -> Plat -> QA carries the Agent tools card; the Guide proposes,
#            a person builds, approves, rejects, merges and disables through it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

sub slurp {
	my $file = shift;
	open(my $fh, '<', $file) or die "$file: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text // '';
}

# The QA tab includes the card after its own cards.
my $qa_panel = slurp(root() . '/templates/configure/qa_panel.html.ep');
like $qa_panel, qr/include 'configure\/agent_tools'/, 'the QA tab includes the Agent tools partial';

# The card: heading, explanation, status filter, rows container and a merge
# device picker built from the QA target machines plus this machine.
my $partial = slurp(root() . '/templates/configure/agent_tools.html.ep');
like $partial, qr/class="cfg-card"/, 'the card uses the Configure card style';
like $partial, qr/&subs::ui\('Agent tools'\)/, 'the card is headed Agent tools';
like $partial, qr/&subs::ui\('The Guide may propose a capability/, 'the card explains the Guide proposes and the Coding agent builds';
like $partial, qr/id="agent_tools_filter"/, 'the card has a status filter';
like $partial, qr/id="agent_tools_rows"/, 'the card has the rows container';
like $partial, qr/id="agent_tools_review"/, 'the card has a plan review note';
like $partial, qr/id="agent_tools_merge_device"/, 'the card has a merge device picker';
like $partial, qr/&subs::ui\('Build and merge on'\)/, 'the picker names the build and merge machine';
like $partial, qr/qa_nightly_device/, 'the picker defaults to the QA machine when one is chosen';
like $partial, qr/qa_target_machines/, 'the picker is built from the QA target machines';
like $partial, qr/&subs::ui\('This machine'\)/, 'the picker offers this machine';
like $partial, qr/&subs::ui\(/, 'its words are translatable on demand';
unlike $partial, qr/&subs::lang\(/, 'no new core label key is added';

# The part names the list and the five actions, and its labels.
my $js = slurp(root() . '/public/js/manager/configure/15_agent_tools.js');
my @routes = (
	[ list    => '/manager/agent_tools' ],
	[ request => '/manager/agent_tools/request' ],
	[ build   => '/manager/agent_tools/build' ],
	[ approve => '/manager/agent_tools/approve' ],
	[ reject  => '/manager/agent_tools/reject' ],
	[ merge   => '/manager/agent_tools/merge' ],
	[ disable => '/manager/agent_tools/disable' ],
);
foreach my $route (@routes) {
	like $js, qr/\Q$route->[1]\E/, "the JS names the $route->[0] route";
}
like $js, qr/agent_tools_rows/, 'the JS fills the rows container';
like $js, qr/agentToolsPaintReview/, 'the JS paints the plan review note';
like $js, qr/plans_review/, 'the JS reads the review list from the list answer';
foreach my $label (qw(Build Approve Reject Merge Disable)) {
	like $js, qr/agentToolsT\('\Q$label\E'\)/, "the $label button label is translated on demand";
}
like $js, qr/jawnosConfirm\(/, 'every action confirms first in the house dialog';
like $js, qr/Building…/, 'the JS shows the building state';
like $js, qr/action === 'merge' \|\| action === 'build'/, 'the build sends the chosen device';
like $js, qr/res\.builder/, 'the JS names the machine a relayed build was sent to';
like $js, qr/setTimeout/, 'the JS polls while a tool is building';
like $js, qr/\.text\(/, 'tool data is written as text, not HTML';
like $js, qr/'definition'/, 'the JS knows the definition kind';
like $js, qr/agentToolsDefinitionSource/, 'and has a helper that reads a definition source';
like $js, qr/Definition source/, 'the definition source is labelled for review';
like $partial, qr/definition/i, 'the card explains a definition';
like $partial, qr/compiled/i, 'and says it is compiled and checked before approval';

# The person's own Write a macro box: a source textarea and a Propose button
# that post the definition to the real request route. It only files a row.
like $partial, qr/id="agent_tools_source"/, 'the card has a macro source box';
like $partial, qr/id="agent_tools_propose_source"/, 'and a Propose button';
like $partial, qr/&subs::ui\('Write a macro'\)/, 'the box is labelled Write a macro';
like $js, qr/agentToolsProposeSource/, 'the JS posts the source box';
like $js, qr/kind: 'definition'/, 'it posts a definition';
like $js, qr/macro_authoring_requires_fingerprint/, 'a locked new macro is named';
like $js, qr/fingerprint/i, 'and the box says the fingerprint unlock is needed';
like $js, qr/device_uuid\s*:\s*\(typeof jawnDeviceUuid === 'function'\) \? jawnDeviceUuid\(\) : ''/,
	'the propose POST names this screen\'s own device uuid';

# The part list in the index names the new part without renumbering the rest.
my $configure_js = slurp(root() . '/public/js/manager/configure.js');
like $configure_js, qr/15_agent_tools\.js/, 'the part list names the new part';

done_testing();
