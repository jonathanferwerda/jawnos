# tests-for: .agents/skills/claim-board/SKILL.md AGENTS.md docs/coding_agent_protocols.md lib/JawnOS/Manager/Part29.pm scripts/agent_write_mcp.pl scripts/agent_jobs.pl
# covers:    The claim-board skill names the real read surfaces: agent_jobs.pl list
#            --roots/--parent, tree, children, ready and gate; the MCP jawnos_jobs
#            actions and the Coding job verb expose them; and the map indexes the skill.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Slurp qw(read_file);
use Test::More;
use RepoSource qw(repo_root);

my $root = repo_root();
my $skill_path = "$root/.agents/skills/claim-board/SKILL.md";
ok(-f $skill_path, 'the claim-board skill exists');
my $skill = read_file($skill_path);

like($skill, qr/^---\nname: claim-board\n/m, 'the skill has its name');
like($skill, qr/^description: [^\n]*claim board/m, 'and a description naming the claim board');
like($skill, qr/agent_jobs\.pl list --roots --all --json/, 'names the CLI roots read');
like($skill, qr/agent_jobs\.pl tree --id N --depth D --json/, 'names the CLI tree read');
like($skill, qr/action:"tree"/, 'names the MCP tree action');
like($skill, qr/"do":"tree"/, 'names the Coding tree verb');
like($skill, qr/docs\/roadmap\.md/, 'points at the roadmap single home');
like($skill, qr/docs\/roadmap-slices\.md/, 'and the slice doc');
like($skill, qr/never edit the job JSON directly/i, 'keeps the board writer rule');

my $jobs = read_file("$root/scripts/agent_jobs.pl");
like($jobs, qr/elsif \(\$cmd eq 'children'\)/, 'agent_jobs.pl has children');
like($jobs, qr/elsif \(\$cmd eq 'tree'\)/, 'agent_jobs.pl has tree');
like($jobs, qr/elsif \(\$cmd eq 'gate'\)/, 'agent_jobs.pl has gate');
like($jobs, qr/elsif \(\$cmd eq 'ready'\)/, 'agent_jobs.pl has ready');

my $mcp = read_file("$root/scripts/agent_write_mcp.pl");
like($mcp, qr/\$action eq 'tree'/, 'the MCP jobs tool has tree');
like($mcp, qr/\$action eq 'children'/, 'the MCP jobs tool has children');
like($mcp, qr/\$action eq 'ready'/, 'the MCP jobs tool has ready');
like($mcp, qr/\$action eq 'gate'/, 'the MCP jobs tool has gate');
like($mcp, qr/'--roots'/, 'the MCP list passes roots');

my $coding = read_file("$root/lib/JawnOS/Manager/Part29.pm");
like($coding, qr/\$do eq 'tree' \|\| \$do eq 'children' \|\| \$do eq 'gate'/, 'the Coding job verb has tree/children/gate');
like($coding, qr/\$do eq 'ready'/, 'the Coding job verb has ready');
like($coding, qr/if \(\$a eq 'claim'\)/, 'the Coding claim verb exists');
like($coding, qr/\$do eq 'inbox'/, 'the Coding claim verb has inbox');
like($skill, qr/Coding `claim` verb/, 'the skill names the Coding claim verb');

my $map = read_file("$root/AGENTS.md");
like($map, qr/^- `claim-board` —/m, 'the map indexes the claim-board skill');
my $baked = read_file("$root/docs/coding_agent_protocols.md");
like($baked, qr/^- `claim-board` —/m, 'the Coding agent protocols carry the skill index');

done_testing;
