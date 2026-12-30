# tests-for: scripts/agent_goodbye.pl scripts/agent_write_mcp.pl lib/JawnOS/Domain/McpSurvey.pm lib/JawnOS/Manager/Part29.pm perl/gb/03_engines_and_tools.pl perl/gb/coding_tools.jawncode perl/gb/coding_tools_generated.pl
# covers:    jawnos_goodbye, the clean thread sign-off: the shared
#            agent_goodbye.pl engine (release own claims, goodbye to
#            team leaders and extra recipients, leave team rosters and
#            the peasantry, dry-run reports the plan), its MCP tool
#            entry + dispatch in agent_write_mcp.pl, survey kind
#            'none' in McpSurvey.pm, and the Coding agent's goodbye
#            verb (fallback row, generated registry, Part29 handler).
#            A real (non-dry-run) sign-off is exercised by agents at
#            thread end, not here: the board is shared live state.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use JSON::PP qw(decode_json);

my $root = abs_path("$FindBin::Bin/..");

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $script = "$root/scripts/agent_goodbye.pl";
ok(-f $script, 'the goodbye engine script exists');
is(system($^X, '-c', $script), 0, 'the goodbye engine compiles');

# A dry run for an agent that holds nothing: the plan is empty and
# nothing is written.
my $out = `'$^X' '$script' --agent goodbye-test-nobody-0000 --name Nobody --dry-run --json 2>/dev/null`;
my $summary = eval { decode_json($out) };
ok(ref $summary eq 'HASH', 'a dry run answers JSON') or diag $out;
if (ref $summary eq 'HASH') {
	is($summary->{ok}, 1, 'the dry run is ok');
	is($summary->{dry_run}, 1, 'the dry run is marked');
	is_deeply($summary->{claims_seen}, [], 'a nobody holds no claims');
	is_deeply($summary->{teams_left}, [], 'a nobody is on no team');
	is($summary->{peasant_removed}, 0, 'a nobody is not in the peasantry');
}

# The MCP tool: listed, dispatched, and survey-neutral like jawnos_claim.
my $mcp = slurp("$root/scripts/agent_write_mcp.pl");
like($mcp, qr/name => 'jawnos_goodbye'/, 'tools/list carries jawnos_goodbye');
like($mcp, qr/call_goodbye_tool\(\$args\) if \$name eq 'jawnos_goodbye'/,
	'the dispatch routes jawnos_goodbye');
like($mcp, qr/Close this agent thread out cleanly/,
	'the tool description states the sign-off contract');
like($mcp, qr/agent_peasant_loiter_mark/,
	'a loiter marks the peasant loitering on the board even at busy status');
is(subs::mcp_survey_tool_kind('jawnos_goodbye', {}), 'none',
	'jawnos_goodbye is survey-neutral like jawnos_claim');

# The Coding verb: fallback row, generated registry and handler.
like(slurp("$root/perl/gb/03_engines_and_tools.pl"), qr/\{ name => 'goodbye'/,
	'the coding_tools fallback carries the goodbye verb');
like(slurp("$root/perl/gb/coding_tools.jawncode"), qr/\(define-capability \(goodbye\)/,
	'the coding_tools source carries the goodbye capability');
like(slurp("$root/perl/gb/coding_tools_generated.pl"), qr/goodbye/,
	'the generated coding tools carry goodbye');
like(slurp("$root/lib/JawnOS/Manager/Part29.pm"), qr/if \(\$a eq 'goodbye'\)/,
	'coding_execute handles the goodbye verb');

done_testing();
