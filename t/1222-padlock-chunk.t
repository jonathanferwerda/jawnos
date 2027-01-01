# tests-for: public/js/chunks/padlock.js public/js/universal.js public/js/universal/
# tests-for: public/js/universal/03_unlock_requests_media_locks.js public/js/universal/06_biometric_unlock.js
# tests-for: templates/layouts/locked.html.ep templates/locked_screen/script.html.ep
# tests-for: lib/JawnOS/Manager/Core1_tables_hooks.pm public/js/manager/manager.js
# tests-for: public/js/homepage.js
# covers:    Stage 4 of docs/refresh-roadmap.md. The manager's padlock poll and
#            in-place prompt left universal.js for public/js/chunks/padlock.js,
#            a swappable classic chunk the manager asks for at ready. The locked
#            page keeps its own single padlock_state poll, the shared
#            confirm/sign helpers stay universal for the locked page and the
#            in-app padlocks, and the chunk binds every timer and listener
#            through the host's tracked ctx so a `chunks` swap clears them.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP ();

my $root = "$FindBin::Bin/..";

my $chunk        = read_file("$root/public/js/chunks/padlock.js");
my $index        = read_file("$root/public/js/universal.js");
my $universal_03 = read_file("$root/public/js/universal/03_unlock_requests_media_locks.js");
my $universal_06 = read_file("$root/public/js/universal/06_biometric_unlock.js");
my $locked       = read_file("$root/templates/locked_screen/script.html.ep");
my $locked_layout= read_file("$root/templates/layouts/locked.html.ep");
my $manager_js   = read_file("$root/public/js/manager/manager.js");
my $lazy         = read_file("$root/public/js/manager/lazy.js");
my $homepage     = read_file("$root/public/js/homepage.js");

# --- the part is gone from the universal split ------------------------------
my ($manifest) = $index =~ /\/\* \[\[js-split\]\](.*?)\[\[\/js-split\]\] \*\//s;
ok(defined $manifest, 'universal.js carries a [[js-split]] manifest');
unlike($manifest // '', qr/04_padlock_prompts_approvals/,
	'the universal split no longer names the padlock part');
ok(!-e "$root/public/js/universal/04_padlock_prompts_approvals.js",
	'the universal padlock part is gone');

# The manager poll/prompt functions must not remain in any universal part.
for my $file (glob("$root/public/js/universal/*.js")) {
	my $src = read_file($file);
	(my $base = $file) =~ s{.*/}{};
	unlike($src, qr/function jawnPadlockKeyCheck\(/,
		"$base does not carry the manager poll");
	unlike($src, qr/function jawnPadlockPrompt\(/,
		"$base does not carry the manager in-place prompt");
}

# --- the genuinely shared helpers stay universal ----------------------------
like($universal_03, qr/function jawnMobileHere\(\)/,
	'jawnMobileHere stays universal for the locked page script');
like($universal_03, qr/^var vidControls = \{\};/m,
	'vidControls stays universal for music.js and the video partial');
like($universal_06, qr/function jawnPadlockPromptText\(/,
	'the prompt text stays with the biometric helpers');
like($universal_06, qr/function jawnPadlockUnlockLabel\(/,
	'the unlock label stays with the biometric helpers');
like($universal_06, qr/function jawnPadlockConfirm\(/,
	'the platform confirm stays universal');
like($universal_06, qr/function jawnPadlockSignOpen\(/,
	'the pairing-key sign-open stays universal');
unlike($universal_06, qr/function jawnPadlockKeyCheck\(/,
	'the biometric part does not carry the manager poll');
like($universal_06, qr/function jawnLocalFingerprintRetryText\(/,
	'the local reader has its retry line');
like($universal_06, qr/max_retries = 5/,
	'five more reads follow a refusal');
like($universal_06, qr/attempt <= max_retries/,
	'and a refused print re-arms the reader');
like($locked, qr/max_retries = 5/,
	'the locked screen reads again five times');
like($locked, qr/Fingerprint not accepted\. Try again/,
	'and says to try again');

# The homepage's own download handler moved with its page, not into the chunk.
like($homepage, qr/\$\(document\)\.on\('click', '#download_program'/,
	'the homepage owns the #download_program handler');
for my $file ((glob("$root/public/js/universal/*.js")), "$root/public/js/universal.js") {
	my $src = read_file($file);
	(my $base = $file) =~ s{.*/}{};
	unlike($src, qr/#download_program/, "$base no longer carries the homepage button");
}
unlike($chunk, qr/#download_program/, 'the manager chunk does not carry the homepage button');

# --- the manager loads the chunk through the map and the host --------------
my $manager_pm = read_file("$root/lib/JawnOS/Manager.pm");
my @boot_parts = grep { m{^JawnOS/Manager/Core} } ($manager_pm =~ /^require\s+'([^']+)';/mg);
$manager_pm .= read_file("$root/lib/$_") for @boot_parts;

my ($bundle_block) = $manager_pm =~ /our \@manager_bundle_files = qw\((.*?)\);/s;
my @bundle = grep { length } split /\s+/, ($bundle_block // '');
my %bundle = map { $_ => 1 } @bundle;
ok($bundle{'/js/chunks/padlock.js'},
	'padlock.js is a bundle entry at its chunk path, so app.js may serve it');

my ($apps_block) = $manager_pm =~ /our %manager_app_scripts = \((.*?)\n\);/s;
my %apps;
while (($apps_block // '') =~ /(\w+)\s*=>\s*\[qw\(([^)]*)\)\]/g) {
	$apps{$1} = [ grep { length } split /\s+/, $2 ];
}
is_deeply($apps{'padlock'}, [ '/js/chunks/padlock.js' ],
	'the padlock app names exactly its chunk file');
my $all_chunks = 1;
for my $file (@{ $apps{'padlock'} || [] }) {
	$all_chunks = 0 unless $file =~ m{^/js/chunks/};
}
ok($all_chunks, 'every padlock file is under public/js/chunks/, so it is a chunk app');

my ($entry_block) = $manager_pm =~ /our %manager_app_entry = \((.*?)\n\);/s;
my %entry;
while (($entry_block // '') =~ /(\w+)\s*=>\s*\[qw\(([^)]*)\)\]/g) {
	$entry{$1} = [ grep { length } split /\s+/, $2 ];
}
my %entry_names = map { $_ => 1 } @{ $entry{'padlock'} || [] };
ok($entry_names{'jawnPadlockKeyCheck'}, 'the poll has a loading stub for the websocket');
ok($entry_names{'jawnPadlockPrompt'}, 'the in-place prompt has a stub');
ok($entry_names{'jawnPadlockPromptDismiss'}, 'dismiss has a stub');
ok(!$entry_names{'jawnPadlockTargetMatches'},
	'the boolean target test is not stubbed: a stub would return undefined');
ok(!$entry_names{'jawnosBiometricGo'},
	'the promise-returning Go approval is not stubbed: a stub would break .then()');

# manager.js asks for it at ready, and lazy.js mounts chunk apps through the host.
like($manager_js, qr/if \(document\.getElementById\('taskbar'\)[\s\S]*?jawnosLoadApp\('padlock'\)/,
	'the manager loads the padlock chunk at ready on a page with a taskbar');
like($lazy, qr/jawnosChunkMount\(job\.app, url, version, root, \{ app: job\.app \}\)/,
	'the lazy loader hands the chunk to the host, so a swap can replace it');

# --- the locked page still owns exactly one padlock_state poll --------------
my @state_calls = $locked =~ m{fetch\('/manager/security/padlock_state'}g;
is(scalar(@state_calls), 1, 'the locked page script fetches padlock_state exactly once');
my @intervals = $locked =~ /setInterval/g;
is(scalar(@intervals), 1, 'the locked page has a single interval');
my ($poller) = $locked =~ /(if \(!window\.jawnLockedPoller\).*?\}, \d+\);)/s;
ok($poller, 'the locked page sets an interval poll');
like($poller, qr/5000/, 'the locked page polls every 5 s');
unlike($poller, qr/jawnPadlockKeyCheck/, 'and does not call the manager helper too');
like($locked_layout, qr/js_script_urls\('public\/js\/universal\.js'\)/,
	'the locked layout still expands the universal split');
unlike($locked_layout, qr{/js/chunks/padlock\.js},
	'the locked layout never loads the manager padlock chunk');

# The moved helper skips the standalone locked page by its missing taskbar, so
# a manager page wearing the injected lock overlay keeps polling and reloads
# to the standalone locked page (whose own CSP nonce runs its script).
my ($keycheck) = $chunk =~ /(function jawnPadlockKeyCheck\(force\) \{.*?\n\})/s;
ok($keycheck, 'jawnPadlockKeyCheck can be read out of the chunk');
like($keycheck, qr/!document\.getElementById\('taskbar'\)\) \{ return; \}/,
	'the chunk helper serves only a page with a taskbar');
unlike($keycheck, qr/document\.getElementById\('locked_screen'\)\) \{ return; \}/,
	'the injected lock overlay does not stop the manager poll and reload');
my $guard = index($keycheck, "getElementById('taskbar')");
my $state = index($keycheck, '/manager/security/padlock_state');
ok($guard >= 0 && $state >= 0 && $guard < $state,
	'the taskbar guard comes before the padlock_state request');

# --- the chunk registers a factory and binds through the tracked ctx --------
like($chunk, qr/jawnosChunkRegister\('padlock'/, 'the chunk registers the padlock factory');
like($chunk, qr/mount: function \(root, ctx, props, state\)/,
	'the factory mounts with the tracked ctx');
like($chunk, qr/ctx\.interval\(jawnPadlockTick, 15000\)/,
	'the 15 s poll is an interval through ctx');
like($chunk, qr/ctx\.timeout\(jawnPadlockTick, 800\)/,
	'the first wake tick is a timeout through ctx');
like($chunk, qr/ctx\.listen\(document, 'visibilitychange'/,
	'the visibility handler binds through ctx');
like($chunk, qr/ctx\.listen\(window, 'pageshow', jawnPadlockTick\)/,
	'the pageshow wake binds through ctx');
like($chunk, qr/ctx\.listen\(window, 'focus', jawnPadlockTick\)/,
	'the focus wake binds through ctx');
like($chunk, qr/ctx\.listen\(window, 'popstate'/,
	'the popstate check binds through ctx');
like($chunk, qr/destroy: function \(\)[\s\S]*?ctx\.dispose\(\)/,
	'destroy disposes the ctx so a swap clears every timer and listener');

# No top-level binding survives outside the factory: every such statement used
# to sit at column 0 at the end of universal/04.
unlike($chunk, qr/^setInterval\(/m, 'no top-level setInterval remains');
unlike($chunk, qr/^setTimeout\(/m, 'no top-level setTimeout remains');
unlike($chunk, qr/^document\.addEventListener\(/m, 'no top-level document listener remains');
unlike($chunk, qr/^window\.addEventListener\(/m, 'no top-level window listener remains');
unlike($chunk, qr/^\$\(document\)\.on\(/m, 'no top-level delegated handler remains');

# --- a runtime harness: mount binds, destroy clears -------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
let factory = null;
global.jawnosChunkRegister = function (name, f) { factory = f; };
global.window = {};
global.document = { getElementById() { return null; }, body: {} };
global.location = { pathname: '/manager', reload() {} };
global.$ = function () { return { getJSON() {}, post() {} }; };
new Function('jawnosChunkRegister', src)(global.jawnosChunkRegister);

let listens = 0, timeouts = 0, intervals = 0, disposed = 0;
const cleanups = [];
const ctx = {
	listen() { listens++; cleanups.push(() => {}); },
	timeout() { timeouts++; cleanups.push(() => {}); },
	interval() { intervals++; cleanups.push(() => {}); },
	dispose() { disposed++; cleanups.forEach((f) => f()); cleanups.length = 0; }
};
let instance_ok = false;
try {
	const inst = factory.mount({}, ctx, {}, undefined);
	instance_ok = !!(inst && typeof inst.destroy === 'function');
	inst.destroy();
}
catch (e) { console.error(e && e.stack ? e.stack : e); process.exit(1); }
console.log(JSON.stringify({ factory: !!factory, instance_ok, listens, timeouts, intervals, disposed }));
JS
	close $fh;

	my $out = `$node $harness $root/public/js/chunks/padlock.js 2>&1`;
	my $run = eval { JSON::PP::decode_json($out) };
	ok(ref $run eq 'HASH' && $run->{'factory'}, 'the chunk registers a factory the harness can mount')
		or diag($out);
	ok($run && $run->{'instance_ok'}, 'mount returns a destroy-capable instance');
	is($run ? $run->{'listens'} : undef, 5, 'mount binds the five listeners through ctx');
	is($run ? $run->{'timeouts'} : undef, 1, 'mount binds the first-wake timeout through ctx');
	is($run ? $run->{'intervals'} : undef, 1, 'mount binds the 15 s poll through ctx');
	is($run ? $run->{'disposed'} : undef, 1, 'destroy disposes the ctx, clearing every binding');
}
else {
	diag('node is not installed; the runtime mount harness is skipped');
}

like($universal_06, qr/!document\.querySelector\('\.padlock_frame'\) && !document\.querySelector\('#locked_screen'\)\) \{ return; \}/, 'the 600ms biometric auto-tick exits when no padlock is shown');

done_testing();
