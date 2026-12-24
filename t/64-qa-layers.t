# tests-for: qa/android/run.sh qa/db.checks.json qa/lib/ qa/prune.pl qa/run.pl qa/systemd/ qa/ui/open_probe.js qa/ui/probe.js qa/ui/webkit_probe.py scripts/verify_change.pl
# covers:    The QA layers that are not plain Perl (a shell device script, a JS probe, a Python Qt WebEngine probe, the SQL check...

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP;

# The QA layers that are not plain Perl (a shell device script, a JS probe, a
# Python Qt WebEngine probe, the SQL check list) are invisible to verify_change.pl.
# These checks pin that they exist, parse, and still say what they claim.

my $qa = "$FindBin::Bin/../qa";

# --- the Perl modules ---------------------------------------------------------
for my $mod (qw(Db Ui Oracle)) {
	my $path = "$qa/lib/$mod.pm";
	ok(-f $path, "$mod.pm exists");
	my $rc = system($^X, '-Ilib', '-c', $path);
	is($rc, 0, "$mod.pm compiles");
}

# --- the query list -----------------------------------------------------------
my $cfg_text = read_file("$qa/db.checks.json");
my $cfg = eval { JSON::PP->new->utf8->decode($cfg_text) };
is(ref $cfg, 'HASH', 'db.checks.json is valid JSON');
ok(@{ $cfg->{'queries'} || [] } >= 3, 'several hot queries are pinned');
ok(scalar(grep { ($_->{'expect'} || '') eq 'index' } @{ $cfg->{'queries'} }),
	'at least one query must use an index');
ok(scalar(grep { ($_->{'expect'} || '') eq 'any' } @{ $cfg->{'queries'} }),
	'at least one query records its plan without demanding an index');
ok(@{ $cfg->{'synced'} || [] } >= 10, 'the synced-table list is populated');

# --- the browser probes -------------------------------------------------------
my $probe = "$qa/ui/probe.js";
ok(-f $probe, 'the Chromium probe exists');
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node) {
	is(system($node, '--check', $probe), 0, 'the Chromium probe parses');
}
else {
	pass('node is not installed; parse skipped');
}

# --- the opening probe --------------------------------------------------------
# A regression probe, not part of the nightly sweep: it opens a row of apps in
# the real manager and reads the slot the tile gave each one.
my $open_probe = "$qa/ui/open_probe.js";
ok(-f $open_probe, 'the opening probe exists');
if ($node) {
	is(system($node, '--check', $open_probe), 0, 'the opening probe parses');
}
else {
	pass('node is not installed; opening parse skipped');
}
my $open_src = read_file($open_probe);
like($open_src, qr/appWindowOpener\(/, 'it opens windows through the real open path');
like($open_src, qr/\.attr\('tile'\)/, 'it reads the slot the tile gave each window');
like($open_src, qr/--reload/, 'it can reload and let the desk restore first');
like($open_src, qr/two windows in slot/, 'it fails when two windows share a slot');

my $qt_probe = "$qa/ui/webkit_probe.py";
ok(-f $qt_probe, 'the Qt WebEngine probe exists');
my $qt_src = read_file($qt_probe);
like($qt_src, qr/from PySide6[.]QtWebEngineWidgets import QWebEngineView/,
	'the probe drives Qt WebEngine');
like($qt_src, qr/certificateError/, 'the house certificate is accepted through Qt');
like($qt_src, qr/budgetLight:/, 'the Qt probe asks for the core budget light');
like($qt_src, qr/qa_probe_light/, 'it clicks a synthetic light on a page with no Budget app open');
unlike($qt_src, qr/gi[.]repository|Web[K]it2/,
	'the probe imports no WebKitGTK');
my $ui_pm = read_file("$qa/lib/Ui.pm");
like($ui_pm, qr/QTWEBENGINE_CHROMIUM_FLAGS/, 'the Qt probe runs with the desktop GPU/sandbox flags');
like($ui_pm, qr/XDG_DATA_HOME/, 'each run gets a private Qt profile');
unlike($ui_pm, qr/import gi|Web[K]it2/, 'Ui.pm no longer imports WebKitGTK');
my $py = `command -v python3 2>/dev/null`;
chomp $py if defined $py;
if ($py) {
	is(system($py, '-c', 'import ast,sys; ast.parse(open(sys.argv[1]).read())', $qt_probe),
		0, 'the Qt probe parses');
}
else {
	pass('python3 is not installed; compile skipped');
}

# --- the policy and the runner agree on the layers ---------------------------
my $runner = read_file("$qa/run.pl");
like($runner, qr/known: l0 l1 l2 l3 l4 l5/, 'the runner names all six layers');
like($runner, qr{\[l0\] perl scripts/run_tests\.pl}, 'l0 runs the fork engine');
like($runner, qr{scripts/run_tests\.pl}, 'l0 never shells out to serial prove as its path');
like($runner, qr/--apk/, 'l4 can be given the APK to install');
like($runner, qr/--image/, 'l5 can be given the image to boot');
like($runner, qr/qemu\/run\.sh/, 'l5 hands the VM to the qemu script');
like($runner, qr/Budget->apply/, 'the measurements are judged against the budgets');
like($runner, qr/live => 1/, 'the UI layer boots a loopback session');
like($runner, qr/Db->checks/, 'the database layer runs the checks');
my $qt_at = index($runner, 'my $w = Ui->qtwebengine');
my $cr_at = index($runner, 'my $r = Ui->probe');
ok($qt_at >= 0 && $cr_at > $qt_at,
	'Qt WebEngine runs before Chromium, so a handler that kills the tree cannot mask it');
like($runner, qr/qtwebengine appointment budget light/,
	'l3 fails when the appointment budget light is dead in the real engine');
like($runner, qr/^use Oracle;/m,
	'l3 judges every probe with the shared jawn-oracle judge');
like($runner, qr/Oracle::judge\(\$p\)/,
	'including the Chromium page report');
like($runner, qr/Oracle::judge\(\$w\)/,
	'and the Qt WebEngine report');

# --- the Android runner's four fixed defects -------------------------------
my $android = read_file("$qa/android/run.sh");
like($android, qr/-s "\$SERIAL" install -r/, 'install is pinned to the QA emulator');
like($android, qr/timeout 240 adb -s "\$SERIAL" wait-for-device/, 'wait-for-device has a timeout, scoped to the QA emulator');
like($android, qr/sed -n '1,40p'/, 'meminfo reaches the TOTAL PSS row');
like($android, qr/grep -F "\$PKG"/, 'top keeps the app row');

# --- the nightly job ----------------------------------------------------------
for my $unit (qw(jawnos-qa.service jawnos-qa.timer)) {
	ok(-f "$qa/systemd/$unit", "systemd/$unit exists");
}
my $service = read_file("$qa/systemd/jawnos-qa.service");
like($service, qr/ProtectHome=read-only/, 'the nightly run cannot write the house');
like($service, qr/ReadWritePaths=\/home\/jawn\/jawnos-qa/, 'only the QA root is writable');
like($service, qr/IPAddressAllow=localhost/, 'the nightly run has loopback only');
like($service, qr/--layers l0,l1,l2/, 'the nightly set excludes the moving UI layer');
is(system($^X, '-Ilib', '-c', "$qa/prune.pl"), 0, 'prune.pl compiles');

# --- teardown is idempotent ---------------------------------------------------
# The END cleanup runs after the normal path already stopped the tree and the
# sampler. Re-waiting a reaped pid sets $? to -1 and turned a clean exit into 255.
like(read_file("$qa/lib/Harness.pm"),
	qr/waitpid\(\$pid, 0\) if \$pid && kill\(0, \$pid\)/,
	'the instance teardown does not reap a reaped pid');
like(read_file("$qa/lib/Monitor.pm"),
	qr/waitpid\(\$pid, 0\) if kill\(0, \$pid\)/,
	'the sampler teardown does not reap a reaped pid');
like(read_file("$qa/run.pl"), qr/\$monitor_pid = 0/, 'the sampler is stopped once');

done_testing();
