# tests-for: lib/JawnOS.pm lib/JawnOS/Controller/ lib/JawnOS/Manager.pm lib/JawnOS/Manager/ lib/JawnOS/Routes.pm lib/JawnOS/Routes/ perl/Manager.pl perl/hooks.pl public/js/device.js public/js/universal.js public/js/universal/ templates/app_required.html.ep templates/gate.html.ep templates/layouts/gate.html.ep
# covers:    The gate template asks for $webauthn_available, and the gate's
#            glow is static so a gate left up costs nothing.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use RepoSource;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

# The gate template asks for $webauthn_available. A render that leaves it out
# raises "Global symbol ... requires explicit package name" under strict and the
# route answers 500 - which is what /gate and /manager/leave were doing on every
# machine, so the app's "Pair this device" link landed on "This is an error!"
# and a device with no session could not pair at all (found on the tablet,
# 2026-10-31). Every `template => 'gate'` render must pass it.

my $dir = tempdir(CLEANUP => 1);
my $text = manager_source();
local $/;    # the reads below take a whole file

my @renders;
while ($text =~ /render\((.*?)\);/gs) {
	my $call = $1;
	next unless $call =~ /template\s*=>\s*'gate'/;
	my $line = 1 + (() = substr($text, 0, $-[0]) =~ /\n/g);
	push @renders, { line => $line, call => $call };
}

ok(scalar @renders >= 3, 'the gate template has several renderers') or diag("found " . scalar(@renders));

for my $r (@renders) {
	like($r->{'call'}, qr/webauthn_available\s*=>/, "gate render at line $r->{'line'} passes webauthn_available");
}

# A lapsed session must say which check refused it. The Gate is a different
# document, so the refresh probe is not on it: this log line is the only thing
# that can explain a WebUI reload that landed on the Gate instead of the desk.
# Each revocation names its own cause so "the session expired" is answerable.
like($text, qr/session gate: ' \. \$gate_reason/, 'a lapse logs its reason');
like($text, qr/session_was_approved/, 'and only a session that had been approved is logged');
foreach my $reason (qw(
	database-missing vault-unreadable session-has-no-suds vault-changed
	person-inactive device-inactive principal-inactive ticket-warranty warranty-expired
)) {
	like($text, qr/\Q$reason\E/, "the gate reason names $reason");
}
like($text, qr/'ticket-' \. \(\$ticket->\{'status'\} \|\| 'missing'\)/, 'a refused ticket names its status');
like($text, qr/session gate: cookie-unreadable/, 'a cookie that cannot be read is named too');
like($text, qr/!\$cookie_readable[\s\S]{0,400}session gate: cookie-unreadable/,
	'only a cookie that fails to decrypt is logged as unreadable, not an anonymous session');
like($text, qr/encrypted_cookie/, 'the readability test asks the decryptor the session load uses');
like($text, qr/\$vault_unreadable_kept = 1/, 'an unreadable vault keeps a session that has a fingerprint');
like($text, qr/'vault-changed'/, 'but a vault that reads and differs still revokes');
like($text, qr/session gate: vault-unreadable \(kept\)/, 'and the kept session is recorded without a reload');

# The template really does use it - a rename would make the check above vacuous.
my $template = "$FindBin::Bin/../templates/gate.html.ep";
open(my $tf, '<', $template) or die "$template: $!\n";
my $tpl = <$tf>;
close $tf;
like($tpl, qr/\$webauthn_available/, 'gate.html.ep uses $webauthn_available');

# The gate is the house's front door, so it wears the boot splash's face: black
# with the Jawn mark lit in warm gold. It is painted in the template rather
# than from the theme's gate surface, so it looks the same on every machine
# before anyone has signed in.
like($tpl, qr/background-color:\s*#000/i, 'the gate is painted black');
like($tpl, qr/radial-gradient\(circle at 50% 24%/, 'a warm halo sits behind the mark');
like($tpl, qr/#gate_mark \{[^}]*drop-shadow/, 'the Jawn mark carries a glow');
# The gate can wait for as long as nobody signs in, and a WebEngine with no GPU
# compositing re-blurs an animated drop-shadow on every frame: the glow measured
# ~12% of a core on `table` (2026-12-16). A lit mark is a still light.
unlike($tpl, qr/animation\s*:[^;]*\binfinite\b/,
	'the gate runs no infinite animation while it waits for a session');
like($tpl, qr{<img id="gate_mark" src="<%= &subs::icon_for\('/images/jbuttons/logo1\.png'\) %>},
	'the gate wears the Jawn mark');
unlike($tpl, qr/WelcomeLogo/, 'the welcome art is gone from the gate');
my $gate_layout = read_file("$root/templates/layouts/gate.html.ep");
like($gate_layout, qr/html, body \{ margin:0; background:#000; \}/,
	'the layout paints the first frame black too, with no white flash');

# A signed-in session must be able to pair from the app gate, which is the page
# a reinstalled device lands on before the manager is reachable. device.js does
# that (its signed-in branch posts /manager/device/pair); without it the page
# dead-ends and the unlock button can never work.
my $app_required = "$FindBin::Bin/../templates/app_required.html.ep";
open(my $af, '<', $app_required) or die "$app_required: $!\n";
my $ar = <$af>;
close $af;
like($ar, qr{<script src="/js/device\.js}, 'app_required loads device.js so a signed-in session can pair');

# The app gate steps aside only for paths in its allowlist. The peer levers
# authenticate themselves with the pinned peer signature, so each must be there -
# a missing entry answered the peer with the Gate page while the route's own
# peer_verify never ran. self_deploy (deploy_neighbours) was missing and the
# deploy silently did nothing behind Enforce.
my $hooks = "$FindBin::Bin/../perl/hooks.pl";
open(my $hf, '<', $hooks) or die "$hooks: $!\n";
my $hook = <$hf>;
close $hf;
# The two lists are one table now; the peer levers are rows in it.
$hook .= "\n" . read_file("$FindBin::Bin/../lib/JawnOS/AuthPolicy.pm");
like($hook, qr{'/manager/configure/remote_upgrade'}, 'the pull-now lever is exempt from the app gate');
like($hook, qr{'/manager/self_deploy'}, 'the deploy lever is exempt from the app gate');
like($hook, qr{'/manager/president'}, 'the peer restart rail is exempt from the app gate');
# A remote QA readiness, schedule or reports read carries no cookie on purpose,
# so the signed rail is its only proof. Missing any of these entries made every
# machine in the picker answer with the Gate page, which the JSON read reports as
# "did not answer" even though the machine was up and holding the run.
like($hook, qr{'/manager/configure/qa_device_ready'},
	'the QA readiness read is exempt from the app gate');
like($hook, qr{'/manager/configure/qa_schedule'},
	'the QA schedule read is exempt from the app gate');
like($hook, qr{'/manager/configure/qa_reports'},
	'the QA reports read is exempt from the app gate');
like($text, qr{GET /manager/configure/qa_device_ready\nsub action_\d+ \{.*?peer_verify}ms,
	'qa_device_ready peer_verifies the caller');
like($text, qr{GET /manager/configure/qa_schedule\nsub action_\d+ \{.*?peer_verify}ms,
	'qa_schedule peer_verifies the caller');
like($text, qr{GET /manager/configure/qa_reports.*?sub action_\d+ \{.*?peer_verify}ms,
	'qa_reports peer_verifies the caller');

# CloudSync's peer half rides the same archive rail, and the receiver has no
# session. Each route checks archive_peer_allowed itself (an app-keyed session
# or a pinned peer key), so this allowlist must let it reach that check. Missing
# entries answered the Gate page, which the job reports as "the archive machine
# answered 200" while the folder never synced (the phone, 2026-11-10).
like($hook, qr!\^/manager/folders/cloud/\(\?:space\|probe\|receive\|discard\|register\|unregister\|delete\)\$!,
	'the CloudSync peer routes are exempt from the login gate');
like($hook, qr!/manager/folders/archive/\(\?:probe\|receive\|locate\|discard\|!,
	'a peer archive discard is exempt from the login gate too');
for my $cloud (qw(space probe receive discard register unregister delete)) {
	# Bounded to the action body: a match in a later action must not make this
	# pass for a route that forgot its own check.
	like($text, qr#POST /manager/folders/cloud/\Q$cloud\E\nsub action_\d+ \{(?:(?!\nsub action_)[\s\S])*?archive_peer_allowed#,
		"CloudSync $cloud checks archive_peer_allowed");
}
# universal.js is an index plus public/js/universal/ parts; the gate and the
# public layouts load them with no session, so the whole folder must pass the
# allowlist or the login gate eats the script.
like($hook, qr!\^/js/universal/!,
	'the universal.js parts are exempt from the app gate');

# And the route really does verify the caller before it pulls and restarts.
# The route is registered from lib/JawnOS/Routes and its action carries the
# path as a comment, so that is what the source shows now.
like($text, qr{POST /manager/self_deploy\nsub action_\d+ \{.*?peer_verify}ms,
	'self_deploy peer_verifies the caller');

# The app gate's desktop bridge call must settle: a rejected origin or an old
# build that never replies used to leave the page on "Checking this app...".
my $unlock = read_file("$root/public/js/universal/03_unlock_requests_media_locks.js");
like($unlock, qr/reject\(\{ error: 'timeout' \}\)/,
	'the app bridge call times out instead of hanging the gate');

done_testing();
