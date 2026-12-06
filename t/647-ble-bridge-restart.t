# tests-for: lib/JawnOS/Domain/Git.pm
# covers:    A pull that moves the BLE bridge's own files must restart the
#            running daemon. install.sh copies the new Python into
#            ~/.local/share/jawnos/desktop, but a daemon already running keeps
#            the module it imported at start; the git watcher now restarts it
#            after the install, and only when it was actually up (a bridge the
#            person stopped stays stopped).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Spec;

my $root = "$FindBin::Bin/..";
require File::Spec->rel2abs("$root/lib/JawnOS/Domain/Git.pm");

# --- which files count ------------------------------------------------------
my %paths = map { $_ => 1 } subs::ble_bridge_paths();
ok($paths{'desktop/jawnos_desktop/ble.py'}, 'the bridge implementation counts');
ok($paths{'desktop/jawnos-bt-daemon'}, 'and its launcher');
ok($paths{'desktop/install.sh'}, 'and the install that copies them');
ok($paths{'desktop/jawnos_desktop/core.py'}, 'and the module it imports (BRIDGE_PORT)');
ok($paths{'desktop/jawnos_desktop/core_paths.py'}, 'and the paths it imports');
ok($paths{'desktop/jawnos_desktop/core_process.py'}, 'and the start/stop helpers');
is_deeply(
	[ subs::ble_bridge_paths_changed('README.md', 'desktop/jawnos_desktop/ble.py', 'desktop/jawnos-bt-daemon') ],
	[ 'desktop/jawnos_desktop/ble.py', 'desktop/jawnos-bt-daemon' ],
	'only the bridge paths in the pull are reported');
is_deeply([ subs::ble_bridge_paths_changed('public/js/manager/phone.js') ], [],
	'an unrelated change does not restart the bridge');

# --- the restart itself -----------------------------------------------------
{
	my @calls;
	my $verdict = subs::ble_bridge_restart(
		cli => '/fake/jawnosctl', force => 1, systemd => sub { 0 }, up => sub { 1 },
		run => sub { push @calls, [@_]; return 1 },
	);
	is($verdict, 'restarted', 'a running CLI-managed bridge is restarted');
	is_deeply(\@calls,
		[ [ '/fake/jawnosctl', 'ble', 'stop' ], [ '/fake/jawnosctl', 'ble', 'start' ] ],
		'stop then start, through the installed CLI');
}
{
	my @calls;
	my $verdict = subs::ble_bridge_restart(
		cli => '/fake/jawnosctl', force => 1, systemd => sub { 0 }, up => sub { 0 },
		run => sub { push @calls, [@_]; return 1 },
	);
	is($verdict, '', 'a stopped bridge is left stopped');
	is(scalar @calls, 0, 'and the CLI is not touched');
}
{
	my @calls;
	my $verdict = subs::ble_bridge_restart(
		cli => '/fake/jawnosctl', force => 1, systemd => sub { 1 },
		run => sub { push @calls, [@_]; return 1 },
	);
	is($verdict, 'restarted', 'a systemd-owned bridge is restarted through its unit');
	is_deeply(\@calls, [ [ 'systemctl', '--user', 'restart', 'jawnos-bt.service' ] ],
		'so the unit is not left inactive beside a detached daemon');
}
{
	my $verdict = subs::ble_bridge_restart(
		cli => '/fake/jawnosctl', force => 1, systemd => sub { 0 }, up => sub { 1 },
		run => sub { return 0 },
	);
	is($verdict, 'failed', 'a failed stop/start is reported, not called restarted');
}
{
	my @calls;
	my $verdict = subs::ble_bridge_restart(
		cli => '/no/such/jawnosctl', force => 0, systemd => sub { 0 },
		run => sub { push @calls, [@_]; return 1 },
	);
	is($verdict, '', 'a machine with no installed CLI has no bridge to restart');
	is(scalar @calls, 0, 'and nothing is run');
}

# --- the watcher uses it ----------------------------------------------------
my $git = read_file("$root/lib/JawnOS/Domain/Git.pm");
like($git, qr/git diff --name-only \$before \$after/,
	'after a pull the watcher asks which paths moved');
like($git, qr/ble_bridge_paths_changed\(\@changed\)/,
	'and narrows that to the bridge files');
like($git, qr/if \(\$bridge_changed\) \{.*?&ble_bridge_restart\(\)/s,
	'the restart runs only for a bridge change');

my $install_at = index($git, "-x './desktop/install.sh'");
my $restart_at = index($git, '&ble_bridge_restart();');
my $ask_at = index($git, "restart_request('the git watcher moved the tree");
ok($install_at >= 0 && $restart_at > $install_at,
	'install.sh copies the new daemon before the restart');
ok($restart_at >= 0 && $ask_at > $restart_at,
	'and the bridge is restarted before the app asks for its own restart');

my $syntax = `cd "$root" && $^X -Ilib -c lib/JawnOS/Domain/Git.pm 2>&1`;
like($syntax, qr/syntax OK/, 'Git.pm compiles');

done_testing();
