# tests-for: lib/JawnOS/Controller/manager_misc.pm lib/JawnOS/Routes/manager_misc.pm templates/monitor/monitor.html.ep public/js/manager/monitor.js perl/help/topics_mail.pl
# covers:    Process Monitor's remote machine picker: the server lists active
#            peers without this machine, remembers the chosen target in the
#            process_monitor app settings, relays a chosen machine's data over
#            the signed peer rail, and refuses an unproved relayed read; the
#            page carries the picker, the script polls the chosen target and
#            reverts on a refused choice, and the help topic explains the picker.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root       = "$FindBin::Bin/..";
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc.pm");
my $routes     = read_file("$root/lib/JawnOS/Routes/manager_misc.pm");
my $template   = read_file("$root/templates/monitor/monitor.html.ep");
my $js         = read_file("$root/public/js/manager/monitor.js");
my $help       = read_file("$root/perl/help/topics_mail.pl");

# --- the route rows -----------------------------------------------------------
like($routes, qr/\[\s*4950\s*,\s*'get'\s*,\s*'\/manager\/process_monitor\/data'\s*,\s*'action_4950'\s*\]/,
	'the data route is still registered to action_4950');
like($routes, qr/\[\s*4951\s*,\s*'post'\s*,\s*'\/manager\/process_monitor\/remote_target'\s*,\s*'action_4951'\s*\]/,
	'the remembered-target route is registered to action_4951');
like($controller, qr/^\s*sub\s+action_4950\b/m, 'action_4950 exists');
like($controller, qr/^\s*sub\s+action_4951\b/m, 'action_4951 exists');

# --- the picker filter --------------------------------------------------------
like($controller, qr/sub process_monitor_remote_machines/, 'the picker has one filter');
like($controller, qr/subs::remote_machine_lister\(\{ self => 'no' \}\)/,
	'it asks the peer lister for the other machines');
like($controller, qr/\(\$rm->\{'connection'\} \|\| ''\) eq 'active'/,
	'only a peer that is active now is listed');
like($controller, qr/%seen/, 'the list is deduped by uuid');
like($controller, qr/subs::device_hostname_better/, 'the label is the display hostname');
like($controller, qr/sub process_monitor_remote_peer/, 'a target is one active peer');

# --- the remembered target ----------------------------------------------------
like($controller, qr/subs::setting_grabber\(\{ app => 'process_monitor', setting => 'remote_target' \}\)/,
	'the picker returns the saved target');
like($controller, qr/subs::setting_setter\(\{ app => 'process_monitor', setting => 'remote_target', value => \$target \}\)/,
	'the target is saved as a process_monitor setting');
like($controller, qr/\$target eq 'local'/, 'local clears the target');
like($controller, qr/remote_machine_lister\(\{ self => 'no', connection => 'active' \}\)/,
	'the peer is re-checked before every relay');
like($controller, qr/monitor_machines => &process_monitor_remote_machines\(\)/,
	'the window template receives the machine list');
like($controller, qr/monitor_target => \$monitor_target/,
	'the window template receives the resolved target');
like($controller, qr/monitor_view => \$view/, 'the window template receives the requested view');
like($controller, qr/monitor_history_device => \$history_device/, 'the window template receives a board history device');
like($controller, qr/that machine is not reachable/, 'an unreachable target is refused');

# --- the relayed data read ----------------------------------------------------
like($controller, qr/Manager::peer_action_gate\(\$c, 'view'\)/,
	'a relayed read must come from a proved linked machine');
like($controller, qr/a relayed request must come from a linked machine/, 'and says why');
like($controller, qr/Manager::remote_relay_request\(\$c\)/,
	'a chosen target is relayed through the signed rail');
like($controller, qr/\$c->param\('remote_uuid' => \$peer->\{'uuid'\}\)/,
	'the relay names the peer that was checked');
like($controller, qr/that machine did not answer/, 'a dead relay is an answer of its own');
like($controller, qr/my \$data = eval \{ decode_json/, 'the peer answer is decoded before rendering');

# --- the template -------------------------------------------------------------
like($template, qr/id="monitor_remote_machine"/, 'the page carries the machine picker');
like($template, qr/<option value="">.*?This machine/s, 'the first option is this machine');
like($template, qr/id="monitor_remote_status"/, 'a status line sits beside the picker');
like($template, qr/Choose the machine this Process Monitor watches/, 'the picker says what it chooses');
like($template, qr/subs::ui\('Machine'\)/, 'the label is translatable');
like($template, qr/selected/, 'the remembered target stays selected');
like($template, qr/subs::ui\('offline'\)/, 'an offline target stays visible as offline');
unlike($template, qr/id="monitor_remote_machine"[^>]*multiple/,
	'the picker chooses one machine at a time');
like($template, qr/\.monitor_remote select/, 'the picker select is styled');

# --- the browser script -------------------------------------------------------
like($js, qr/var monitorTarget = ''/, 'the script remembers the chosen target');
like($js, qr/monitorStart[\s\S]{0,250}?monitorTarget = String\(\$\('#monitor_remote_machine'\)\.val\(\) \|\| ''\)/,
	'starting reads the picker');
like($js, qr/data: monitorTarget \? \{ target: monitorTarget \} : \{\}/,
	'polls name the chosen target');
like($js, qr{url: '/manager/process_monitor/remote_target'},
	'a choice is posted to remote_target');
like($js, qr/monitorTarget = String\(reply\.target \|\| ''\)/,
	'the change handler takes the saved target');
like($js, qr/monitorResetData\(\);[\s\S]{0,120}?monitorPoll\(\);/,
	'a new machine starts from a clean sample');
like($js, qr/if \(monitorPolling\) \{ return; \}/, 'one poll is in flight at a time');
like($js, qr/monitorRemoteError\(/, 'an unreachable machine is shown as an error');
like($js, qr/monitor_health, #monitor .monitor_gauges, #monitor .monitor_list/, 'history view hides the live-only health strip with the gauges and process list');
like($js, qr/that machine is not reachable/, 'and a refused choice says so');
like($js, qr{/manager/process_monitor/remote_target[\s\S]{0,700}?error: function\(\) \{\s*select\.val\(previous\);},
	'a failed save puts the picker back');

# --- the help topic -----------------------------------------------------------
like($help, qr/Choose the machine this Process Monitor watches/,
	'the help topic names the picker control');
like($help, qr/Machine picker at the top/, 'the help body explains the machine picker');
like($help, qr/choice is remembered across openings/, 'and that the choice is remembered');
like($help, qr/peer work is outsourced to when this box is too busy/, 'and names it as the outsource target');

done_testing();
