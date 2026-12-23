# tests-for: public/js/chunks/padlock.js templates/locked_screen/script.html.ep
# tests-for: public/js/universal.js templates/layouts/locked.html.ep templates/locked.html.ep
# tests-for: templates/locked_screen.html.ep lib/JawnOS/Manager/Part11.pm
# covers:    The locked page used to poll /manager/security/padlock_state twice
#            in parallel: its interval called jawnPadlockKeyCheck (which fetched
#            the route) and then fetched it again. The helper now serves only a
#            page with a taskbar, so the standalone locked page (which has none)
#            keeps its single ~5 s poll while a manager page wearing the
#            injected lock overlay still polls and reloads to the standalone
#            locked page, whose script carries that page's own CSP nonce. The
#            websocket-injected padlock HTML omits inline scripts (scripts => 0)
#            because a script rendered for the locking session has another
#            session's CSP nonce and the browser blocks it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource qw(repo_root);

my $root = repo_root();
my $universal = read_file("$root/public/js/chunks/padlock.js");
my $locked    = read_file("$root/templates/locked_screen/script.html.ep");
my $screen_tpl = read_file("$root/templates/locked_screen.html.ep");
my $part11 = read_file("$root/lib/JawnOS/Manager/Part11.pm");
my $locked_page = read_file("$root/templates/locked.html.ep");

# --- the manager helper is no longer a universal part ------------------------
my $universal_index = read_file("$root/public/js/universal.js");
unlike($universal_index, qr/04_padlock_prompts_approvals/, 'the universal split no longer names the padlock part');
ok(!-e "$root/public/js/universal/04_padlock_prompts_approvals.js", 'the universal padlock part is gone');

# --- the universal helper skips the standalone locked page -----------------
my ($fn) = $universal =~ /(function jawnPadlockKeyCheck\(force\) \{.*?\n\})/s;
ok($fn, 'jawnPadlockKeyCheck can be read out of the source');

like($fn, qr/!document\.getElementById\('taskbar'\)\) \{ return; \}/,
	'the helper serves only a page with a taskbar');
unlike($fn, qr/document\.getElementById\('locked_screen'\)\) \{ return; \}/,
	'a manager page wearing the injected lock overlay still polls and reloads');

# The taskbar guard must sit before the state request it is meant to skip.
my $guard = index($fn, "getElementById('taskbar')");
my $state = index($fn, '/manager/security/padlock_state');
ok($guard >= 0 && $state >= 0 && $guard < $state,
	'the taskbar guard comes before the padlock_state request');

# The websocket-injected lock screen is rendered for the locking session, so
# its inline scripts have another session's CSP nonce. Omit them; the page
# reloads to the standalone locked page whose own nonce runs its script.
like($screen_tpl, qr/\$with_scripts = defined \$scripts \? \$scripts : 1/,
	'the locked screen template can omit its inline scripts');
like($locked_page, qr/include 'locked_screen'[^%]*scripts => 1/,
	'the locked page passes scripts => 1 to the template');
like($part11, qr/render_to_string\(template => 'locked_screen'[^;]*scripts => 0/s,
	'the websocket padlock HTML omits inline scripts from another session');

# --- the locked page owns one poll ------------------------------------------
my ($poller) = $locked =~ /(if \(!window\.jawnLockedPoller\).*?\}, \d+\);)/s;
ok($poller, 'the locked page sets an interval poll');
unlike($poller, qr/jawnPadlockKeyCheck/,
	'the locked page poll does not call the universal helper too');
like($poller, qr{/manager/security/padlock_state}, 'the locked page poll asks the state route');
like($poller, qr/!s\.locked/, 'and reloads when the state says unlocked');
like($poller, qr/window\.location\.reload\(\)/, 'via a full reload');
my ($ms) = $poller =~ /\}, (\d+)\);/;
is($ms, 5000, 'the locked page polls every 5 s');

# No other poll of the same route: the fingerprint poll is a different route and
# a setTimeout chain, so padlock_state appears exactly once in the script.
my @state_calls = $locked =~ m{fetch\('/manager/security/padlock_state'}g;
is(scalar(@state_calls), 1, 'the locked page script fetches padlock_state exactly once');
my @intervals = $locked =~ /setInterval/g;
is(scalar(@intervals), 1, 'the locked page has a single interval');

# --- the helper really behaves, when node is here ---------------------------
my ($node) = map { "$_/node" } grep { -x "$_/node" } split /:/, ($ENV{'PATH'} // '');

SKIP: {
	skip 'node is not installed', 1 unless $node && $fn;

	my ($fh, $file) = tempfile(SUFFIX => '.js', UNLINK => 1);
	my $script = <<'JS';
var requested = [];
var ids = {};
var location = { pathname: '/manager' };
var document = { getElementById: function (id) { return ids[id] || null; } };
window = {};
sessionStorage = { getItem: function () { return null; }, setItem: function () {} };
function jawnDeviceUuid() { return 'device01'; }
function jawnDeviceUuidSave() {}
var jawnPadlockPromptOpen = false;
var jawnPadlockPromptBusy = false;
function jawnPadlockPrompt() {}
function jawnPadlockPromptDismiss() {}
var jawnPadlockCheckedAt = 0;
var $ = { getJSON: function (url) { requested.push(url); } };
JS
	$script .= "\n" . $fn . "\n";
	$script .= <<'JS';
// the standalone locked page has no taskbar: the helper must ask nothing
ids = { locked_screen: {} };
jawnPadlockCheckedAt = 0;
jawnPadlockKeyCheck(true);
if (requested.length !== 0) { console.log('BAD locked page requested ' + requested.length); process.exit(1); }
// the manager has a taskbar, even with the injected lock overlay: one request
ids = { taskbar: {}, locked_screen: {} };
jawnPadlockCheckedAt = 0;
jawnPadlockKeyCheck(true);
if (requested.length !== 1) { console.log('BAD manager requested ' + requested.length); process.exit(1); }
if (requested[0] !== '/manager/security/padlock_state') { console.log('BAD route ' + requested[0]); process.exit(1); }
console.log('OK');
JS

	print {$fh} $script;
	close $fh;

	my $out = '';
	if (open(my $pipe, '-|', $node, $file)) {
		local $/;
		$out = <$pipe> // '';
		close $pipe;
	}
	chomp $out;
	is($out, 'OK', 'the helper skips the standalone locked page and still polls the manager');
}

done_testing();
