# tests-for: templates/start_menu/htop.html.ep public/js/manager/manager/05_start_menu.js perl/help/topics_features.pl docs/power-log.md docs/roadmap.md
# covers:    the System panel card press now opens Process Monitor's History
#            view on that machine or board instead of the Network app; the Go
#            button still owns its press; the start-menu help and the power-log
#            roadmap describe the new door; no card keeps the old remote_control
#            opener class.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $htop = read_file("$root/templates/start_menu/htop.html.ep");
my $menu = js_source('public/js/manager/manager/05_start_menu.js');
my $features = help_source();
my $power_doc = read_file("$root/docs/power-log.md");
my $roadmap = read_file("$root/docs/roadmap.md");

# --- the cards are history doors ---------------------------------------------
like($htop, qr/class="level_tile level_you power_history_open hover" machine=""/,
	'this machine\'s card is a history opener');
like($htop, qr/class="level_tile power_history_open hover<% if \(\$m->\{'stale'\}\) \{ %> level_stale<% \} %>" machine="<%= \$m->\{'signatorial'\} %>"/,
	'a peer card is a history opener naming its signatorial');
like($htop, qr/class="level_tile level_device power_history_open hover<% if \(!\$d->\{'online'\}\) \{ %> level_stale<% \} %>" device="<%= \$d->\{'chip_id'\} \|\| '' %>"/,
	'a board card is a history opener naming its chip id');
like($htop, qr/hint="<%= &subs::ui\('Open this machine\\'s history in Process Monitor'\) %>"/,
	'a machine card says what the press does');
like($htop, qr/hint="<%= &subs::ui\('Open this board\\'s history in Process Monitor'\) %>"/,
	'a board card says what the press does');
unlike($htop, qr/remote_control_open/, 'no card keeps the old remote-control opener class');

# --- the Go button is still its own door -------------------------------------
like($htop, qr/class="level_go remote_manager_open" uuid="<%= \$m->\{'uuid'\} %>" manager="<%= \$m->\{'manager'\} %>"/,
	'a peer card keeps its Go button');
like($menu, qr/\$\(document\)\.on\('click', '\.power_history_open', function\(e\) \{/,
	'the System page binds the history opener');
like($menu, qr/closest\('\.level_go'\)\.length\) \{ return; \}/,
	'a press on Go does not also open History');
like($menu, qr/var machine = \$\(this\)\.attr\('machine'\) \|\| '';/,
	'the handler reads the machine key');
like($menu, qr/var device = \$\(this\)\.attr\('device'\) \|\| '';/,
	'the handler reads the board chip id');
like($menu, qr/monitorOpener\(\{ target: device \? '' : machine, device: device, view: 'history' \}\)/,
	'the press opens Process Monitor with the device and History view');
unlike($menu, qr/\.remote_control_open/, 'the old network opener handler is gone');
unlike($menu, qr/appWindowOpener\('network'/, 'the card no longer opens the Network app');

# --- the help and roadmap name it --------------------------------------------
like($features, qr/press on a peer\\'s card opens Process Monitor\\'s History view for that machine for the last week/,
	'the start-menu help describes the history door');
like($features, qr/press on a board\\'s card opens that board\\'s history/,
	'the start-menu help names the board history');
like($power_doc, qr/A press on a System card in the\s+start menu opens Process Monitor/,
	'the power-log roadmap describes the card press');
like($power_doc, qr/Retention ends at one year/, 'the roadmap records the one-year retention');
like($power_doc, qr/Version stamp: every recording carries the JawnOS version/, 'the roadmap records the version stamp');
like($power_doc, qr/Boards are logged too/, 'the roadmap records boards');
like($roadmap, qr/docs\/power-log\.md/, 'docs/roadmap.md links the single home');

done_testing();
