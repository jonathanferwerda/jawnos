# tests-for: scripts/table_report.pl scripts/table_report_install.pl scripts/jkeyboard.pl lib/JawnOS/Domain/Embedded.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_embedded.pm lib/JawnOS/Controller/manager_ws.pm lib/JawnOS/Routes/manager_embedded.pm templates/embedded/keyboard.html.ep public/js/manager/embedded/08_host.js public/js/manager/embedded.js perl/help/topics_configure.pl
# covers:    jkeyboard Slice 4: the table condition reporter over the Pico serial
#            relay. table_report.pl sends bounded named JAWNREPORT fields (no
#            secrets/raw logs) and treats JAWNCMD as data (report_now/collect);
#            the manager stores host_report frames from the device socket in a
#            bounded synced setting and exposes GET/POST /manager/embedded/host_report;
#            the install helper copies the reporter and a systemd user unit over ssh;
#            the Keyboard pill shows the Table condition card; scripts/jkeyboard.pl
#            has the UTF-8 output layer (t/2289).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

my $root = repo_root();
my $read = sub { scalar read_file("$root/$_[0]") };
my $report  = $read->('scripts/table_report.pl');
my $install = $read->('scripts/table_report_install.pl');
my $cli     = $read->('scripts/jkeyboard.pl');
my $domain  = $read->('lib/JawnOS/Domain/Embedded.pm');
my $loader  = $read->('lib/JawnOS/Domain/Loader.pm');
my $ctrl    = $read->('lib/JawnOS/Controller/manager_embedded.pm');
my $ws      = $read->('lib/JawnOS/Controller/manager_ws.pm');
my $routes  = $read->('lib/JawnOS/Routes/manager_embedded.pm');
my $tpl     = $read->('templates/embedded/keyboard.html.ep');
my $js      = $read->('public/js/manager/embedded/08_host.js');
my $bundle  = $read->('public/js/manager/embedded.js');
my $help    = $read->('perl/help/topics_configure.pl');

# --- reporter ---------------------------------------------------------------
ok(length $report > 3000, 'scripts/table_report.pl exists');
like($report, qr/^#!/m, 'the reporter has a shebang');
like($report, qr/JAWNREPORT /, 'the reporter writes JAWNREPORT lines');
like($report, qr/JAWNCMD/, 'the reporter reads JAWNCMD lines');
like($report, qr/report_now.*collect/s, 'the reporter answers only report_now/collect');
unlike($report, qr/system\s*\(\s*\$1|`\s*\$1|open\s*\([^)]*\$1[^)]*command/, 'JAWNCMD data never becomes a shell command');
like($report, qr{/dev/serial/by-id/usb-Raspberry_Pi_Pico_2W_}, 'the reporter finds the Pico by-id');
like($report, qr{/dev/ttyACM0}, 'the reporter falls back to ttyACM0');
like($report, qr{/proc/sys/kernel/random/boot_id}, 'the report carries the boot id');
like($report, qr{/proc/uptime}, 'the report carries uptime');
like($report, qr{/proc/loadavg}, 'the report carries load');
like($report, qr{/proc/meminfo}, 'the report carries memory');
like($report, qr{df -Pk /}, 'the report carries root disk');
like($report, qr{/etc/os-release}, 'the report carries the OS name');
like($report, qr{/proc/sys/kernel/osrelease}, 'the report carries the kernel release');
like($report, qr{systemctl --failed}, 'the report carries failed units');
like($report, qr/substr\(\$s, 0, 200\)/, 'every report string is bounded');
ok(index($report, '@names >= 8') >= 0, 'the failed-unit list is bounded to 8');
like($report, qr/substr\(\$line, 0, 500\)/, 'the JAWNREPORT line is bounded');
unlike($report, qr/\$ENV\{'(?:password|token|authorization|secret)'\}/i, 'the reporter never reads credentials from the environment');
like($report, qr/--dry-run.*--status/s, 'the reporter has dry-run/status modes');
{
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, '-c', "$root/scripts/table_report.pl");
	close $in;
	local $/;
	my $text = (<$out> // '') . (<$err> // '');
	waitpid($pid, 0);
	is($? >> 8, 0, 'the reporter compiles') or diag($text);
}
{
	my $json = qx{$^X "$root/scripts/table_report.pl" --dry-run 2>/dev/null};
	my $data = eval { require JSON::PP; JSON::PP->new->decode($json) };
	ok(ref $data eq 'HASH', 'the reporter --dry-run prints one JSON object') or diag($json);
	is($data->{'kind'} // '', 'dry_run', 'the dry run names itself');
	ok(($data->{'boot_id'} // '') =~ /\A[0-9a-f-]{8,}\z/, 'the dry run reports a boot id');
}

# --- install helper ---------------------------------------------------------
ok(length $install > 1500, 'scripts/table_report_install.pl exists');
like($install, qr/remote_machine\.pl.*ssh/s, 'the installer reaches the machine over ssh');
like($install, qr/machine name must be a plain house name/, 'the machine name is validated');
like($install, qr/jawnos-table-report\.pl/, 'the reporter is copied to ~/.local/bin');
like($install, qr/jawnos-table-report\.service/, 'a systemd user unit is installed');
like($install, qr/systemctl --user enable --now/, 'the unit is enabled and started');
like($install, qr/enable-linger/, 'linger keeps it running after logout');
like($install, qr/--uninstall/, 'uninstall is supported');
like($install, qr/--status/, 'status is supported');
{
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, '-c', "$root/scripts/table_report_install.pl");
	close $in;
	local $/;
	my $text = (<$out> // '') . (<$err> // '');
	waitpid($pid, 0);
	is($? >> 8, 0, 'the installer compiles') or diag($text);
}

# --- manager domain, routes and socket ingest -------------------------------
like($domain, qr/sub embedded_host_report_read\b/, 'embedded_host_report_read exists');
like($domain, qr/sub embedded_host_report_write\b/, 'embedded_host_report_write exists');
like($domain, qr/sub embedded_host_report_clean\b/, 'embedded_host_report_clean exists');
like($domain, qr/sub embedded_host_report_note\b/, 'embedded_host_report_note exists');
like($domain, qr/sub embedded_host_report_state\b/, 'embedded_host_report_state exists');
like($domain, qr/sub embedded_host_report_request\b/, 'embedded_host_report_request exists');
like($loader, qr/embedded_host_report_note.*embedded_host_report_state/s, 'the new domain subs are mapped in Loader.pm');
like($domain, qr/setting => 'host_report', subsetting => \$chip_id/, 'reports live in the synced host_report setting per chip');
ok(index($domain, 'splice(@rows, 0, scalar(@rows) - 20) if @rows > 20;') >= 0, 'host report history is bounded to 20');
like($domain, qr/sub embedded_host_report_clean.*?boot_id.*?load1.*?mem_avail_mb.*?root_use_pct.*?failed/s, 'the cleaner keeps the named condition fields');
like($domain, qr/\$out\{'marker'\}/, 'the cleaner keeps a bounded marker');
ok(index($domain, '\A[A-Za-z0-9_-]{4,64}\z') >= 0, 'host report chip ids are shape-checked');
like($domain, qr/t => 'host_cmd', data => \{ cmd => 'report_now' \}/, 'report_now is sent as a host_cmd frame');
like($domain, qr/not_connected/, 'an absent socket reports not_connected');
like($routes, qr/\[44803,\s*'get',\s*'\/manager\/embedded\/host_report',\s*'action_44803'\]/, 'GET host_report is routed');
like($routes, qr/\[44804,\s*'post',\s*'\/manager\/embedded\/host_report',\s*'action_44804'\]/, 'POST host_report is routed');
like($ctrl, qr/^sub action_44803\b/m, 'GET host_report action exists');
like($ctrl, qr/^sub action_44804\b/m, 'POST host_report action exists');
like($ctrl, qr/&subs::embedded_host_report_state\(/, 'GET reads the cached host report');
like($ctrl, qr/&subs::embedded_host_report_request\(/, 'POST requests a report');
like($ws, qr/elsif \(\$t eq 'host_report'\) \{/, 'the device websocket handles host_report frames');
like($ws, qr/&subs::embedded_host_report_note\(\$chip_id, \$m->\{'report'\} \|\| \{\}\);/, 'host_report frames feed the stored condition');

# --- Embedded card and help topic -------------------------------------------
like($tpl, qr/id="embedded_host_report"/, 'the Keyboard pill has a Table condition card');
like($tpl, qr/id="embedded_host_state"/, 'there is a state line for the table report');
like($tpl, qr/id="embedded_host_refresh"/, 'there is a Refresh button');
like($tpl, qr/id="embedded_host_request"/, 'there is a Report now button');
like($tpl, qr/id="embedded_host_log"/, 'there is a report history log');
like($tpl, qr/&subs::ui\('Table condition'\)/, 'the card label is translatable');
like($bundle, qr/08_host\.js - the table condition report card/, 'the bundle index lists 08_host.js');
like($js, qr/url: '\/manager\/embedded\/host_report',\s*type: 'GET'/, 'the card loads GET host_report');
like($js, qr/url: '\/manager\/embedded\/host_report',\s*type: 'POST'/, 'Report now posts to host_report');
like($js, qr/\.text\(/, 'the card renders report values as text');
unlike($js, qr/\.html\(/, 'the card never injects markup');
like($help, qr/'Table condition'/, 'the help controls list names Table condition');
like($help, qr/'Report now'/, 'the help controls list names Report now');
like($help, qr/The same Keyboard pill has a Table condition card/, 'the help body explains the card');
like($help, qr/read Table condition for the table computer/, 'the help steps say how to read it');

# --- jkeyboard.pl UTF-8 fix (t/2289) ----------------------------------------
like($cli, qr/binmode STDOUT, ':encoding\(UTF-8\)/, 'the CLI sets its UTF-8 output layer');
like($cli, qr/binmode STDERR, ':encoding\(UTF-8\)/, 'and its UTF-8 error layer');

done_testing();
