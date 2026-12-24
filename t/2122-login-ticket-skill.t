# tests-for: .agents/skills/login-ticket/SKILL.md AGENTS.md docs/AGENTS-web.md docs/coding_agent_protocols.md scripts/app_ticket.pl desktop/jawnos_desktop/cli.py
# covers:    the login-ticket skill stays true to the scripts it names - mint and rotate with
#            app_ticket.pl, import into the desktop store on the laptop/tablet over ssh or the
#            Coding agent's terminal host, and the never-echo rule.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Slurp qw(read_file);
use Test::More;
use RepoSource qw(repo_root);

my $root  = repo_root();
my $skill = read_file("$root/.agents/skills/login-ticket/SKILL.md");

like($skill, qr/^---\nname: login-ticket\n/m, 'the skill has its name');
like($skill, qr/^description: [^\n]*ticket/m, 'and a description naming the ticket');
like($skill, qr{perl scripts/app_ticket\.pl <client>}, 'shows the mint command');
like($skill, qr/--rotate/, 'names rotation');
like($skill, qr/--save/, 'and the .shots save');
like($skill, qr/jawnosctl ticket import/, 'shows how a desktop app takes the ticket');
like($skill, qr/remote_machine\.pl ssh laptop/, 'applies on the laptop through the resolver');
like($skill, qr/"host"/, 'names the Coding agent terminal host');
like($skill, qr/signatorial/, 'and says that host is the peer signatorial');
like($skill, qr/never print, commit, log or paste it/, 'carries the never-echo rule');
like($skill, qr/stdin|pipe it/, 'and says to pipe the URL rather than pass it as an argument');
like($skill, qr/Android app/, 'covers the phone app ticket');

# --- the commands the skill names still behave the same ---------------------
my $app = read_file("$root/scripts/app_ticket.pl");
like($app, qr/\$arg eq '--rotate'/, 'app_ticket.pl still takes --rotate');
like($app, qr/\$arg eq '--save'/, 'and --save');
like($app, qr/print \$url, "\\n";/, 'and prints only the URL on stdout');

my $cli = read_file("$root/desktop/jawnos_desktop/cli.py");
like($cli, qr/choices=\["import", "show", "clear", "status"\]/, 'jawnosctl ticket keeps import/show/clear/status');
like($cli, qr/url = sys\.stdin\.read\(\)\.strip\(\)/, 'and import reads stdin when no URL is given');

# --- the map, the web doc and the baked protocols point at it ---------------
my $map = read_file("$root/AGENTS.md");
like($map, qr/^- `login-ticket` —/m, 'the map indexes the skill');
my $web = read_file("$root/docs/AGENTS-web.md");
like($web, qr/`login-ticket`/, 'the web doc points at the skill');
my $baked = read_file("$root/docs/coding_agent_protocols.md");
like($baked, qr/^- `login-ticket` —/m, 'the Coding agent protocols carry the skill index');

done_testing();
