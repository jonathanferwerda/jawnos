# tests-for: lib/JawnOS/Domain/Device.pm templates/appointment_wrapper.html.ep templates/appointment_details.html.ep templates/embedded/body.html.ep templates/configure/device_lister/body.html.ep docs/roadmap-handoff.md
# covers:    Device advertised capabilities gate the App panel's camera and scan
#            actions, the Dev panel's printer readout and the Embedded panel's IR
#            remotes; a device without the capability hides the action, while an
#            unknown device keeps every current action.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;

my $root = repo_root();
my $wrapper = read_file("$root/templates/appointment_wrapper.html.ep");
my $details = read_file("$root/templates/appointment_details.html.ep");
my $embedded = read_file("$root/templates/embedded/body.html.ep");
my $dev = read_file("$root/templates/configure/device_lister/body.html.ep");

# --- the helper gates actions, keeping unknown devices whole -----------------
subs::preload('device_supports_action');
ok(!subs::device_supports_action({ capabilities => [qw(camera scan)] }, 'printer'),
	'a device with capabilities but no printer hides the printer action');
ok(subs::device_supports_action({ capabilities => [qw(camera scan printer ir)] }, 'printer'),
	'a device advertising printer offers the printer action');
ok(!subs::device_supports_action({ capabilities => [qw(camera scan printer)] }, 'ir'),
	'a device advertising no IR hides the IR action');
ok(subs::device_supports_action({ capabilities => [qw(camera scan printer ir)] }, 'ir'),
	'a device advertising IR offers the IR action');
ok(subs::device_supports_action({ purpose => 'microcontroller' }, 'camera'),
	'an unknown device keeps every current action');

# --- App panel: camera and scan media actions follow capabilities -----------
like($wrapper, qr/my \@camera_machines = grep \{ \(\$_->\{'device'\} \|\| ''\) eq 'mobile' && &subs::device_supports_action\(\$_, 'camera'\) \} \@media_machines;/,
	'the App panel filters camera machines by the device camera capability');
like($wrapper, qr/my \@scan_machines = grep \{ \(\$_->\{'device'\} \|\| ''\) =~ \/\^\(\?:computer\|server\)\$\/ && &subs::device_supports_action\(\$_, 'scan'\) \} \@media_machines;/,
	'and filters scan machines by the scan capability');
like($wrapper, qr/if \(\$device eq 'mobile' \|\| scalar \@camera_machines\)/,
	'the camera row hides unless a device can take the picture');
like($wrapper, qr/foreach my \$rm \( \@camera_machines \)/,
	'and the camera picker offers only capable machines');
like($wrapper, qr/if \(\$device eq 'computer' \|\| \$device eq 'server' \|\| scalar \@scan_machines\)/,
	'the scan row hides unless a device can scan');
like($wrapper, qr/foreach my \$rm \( \@scan_machines \)/,
	'and the scan picker offers only capable machines');

# --- App details section: same gate ------------------------------------------
like($details, qr/if \(\$device eq 'mobile' \|\| grep \{ \(\$_->\{'device'\} \|\| ''\) eq 'mobile' && &subs::device_supports_action\(\$_, 'camera'\) \} \@\{\$remote_machines\} \)/,
	'the appointment details camera buttons are capability-gated');
like($details, qr/if \(\$device eq 'computer' \|\| \$device eq 'server' \|\| grep \{ \(\(\$_->\{'device'\} \|\| ''\) eq 'computer' \|\| \(\$_->\{'device'\} \|\| ''\) eq 'server'\) && &subs::device_supports_action\(\$_, 'scan'\) \} \@\{\$remote_machines\} \)/,
	'and so are the scan buttons');

# --- Embedded panel: IR remotes hidden for a board that advertises no IR ----
like($embedded, qr/device_supports_action\(\$embedded, 'ir'\)/,
	'the Embedded IR remotes panel reads the board IR capability');

# --- Dev panel: printer readout follows the printer capability --------------
like($dev, qr/device_supports_action\(\$n, 'printer'\)/,
	'the Dev printer readout reads the printer capability');

done_testing();
