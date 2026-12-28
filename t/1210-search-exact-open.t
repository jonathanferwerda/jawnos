# tests-for: public/js/manager/manager/04_search.js public/js/manager/manager/05_start_menu.js
# covers:    pressing Enter in the dock's #search box, or the start menu's own
#            search bar, with the exact name of an app the house already has
#            (ide, folders, gallery, music, a taught aka) opens that app; a
#            partial name or a new name still falls through to the box's own
#            Enter, which adds an appointment. Before this, only an arrow-walked
#            row opened an app, so Enter on a typed known name created an
#            appointment and opened its wrapper.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root = repo_root();
my $js = read_file("$root/public/js/manager/manager/04_search.js");

like($js, qr/function jawnosSearchExactApp\(query\)/,
	'the exact-name helper is its own function');
like($js, qr/jawnosSearchExactApp\(\$\(this\)\.val\(\)\)/,
	'the box\'s Enter asks the helper when no row was walked to');
like($js, qr/jawnosSearchEnterConsumed = true;\s*\n\s*jawnosSearchOpen\(app\);/,
	'opening the app owns that Enter, so timed_input does not add');
like($js, qr/if \(app == 'display'\) \{[\s\S]{0,200}?jawnosOpenApp\('display'\)/,
	'Display opens through its own app opener, not the centre view wrapper');
# An app the house knows opens as the app itself: when no toggle is in the
# document, the window opener runs (pressing a window already open) and the
# centre view - the appointment record of the same name - is never reached.
like($js, qr/typeof jawnos_builtin_apps != 'undefined' && jawnos_builtin_apps\s*\n\s*&& Object\.prototype\.hasOwnProperty\.call\(jawnos_builtin_apps, app\)\)/,
	'a known app is recognised by the server\'s own catalogue');
like($js, qr/hasOwnProperty\.call\(jawnos_builtin_apps, app\)\) \{[\s\S]{0,400}?jawnosOpenApp\(app\)/,
	'and opens through the app window opener');
unlike($js, qr/hasOwnProperty\.call\(jawnos_builtin_apps, app\)\) \{(?:(?!\n\t\})[\s\S])*appointmentGrabber/,
	'never through the appointment centre view');

my $menu_js = read_file("$root/public/js/manager/manager/05_start_menu.js");
like($menu_js, qr/jawnosSearchExactApp\(\$\(this\)\.val\(\)\)/,
	'the start menu\'s search bar follows the same exact-name rule');
like($menu_js, qr/startMenuSearchHide\(\);\s*\n\s*jawnosSearchOpen\(app\);/,
	'and opens the app it found');

# The helper is run in a bare JS context, so the names are played out rather
# than only counted in the source. The harness is written here, not kept in
# t/lib, because a t/lib change selects the full suite.
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my ($harness_fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $harness_fh <<'JS';
'use strict';
const fs = require('fs');
const vm = require('vm');
const source = fs.readFileSync(process.argv[2], 'utf8');

// A chainable stand-in for jQuery. Loading the file must not draw anything, so
// $(fn) returns without calling fn and every other call chains.
function chain() {
	const fn = function () { return proxy; };
	const proxy = new Proxy(fn, {
		get: function (target, prop) {
			if (prop === 'length') { return 0; }
			if (prop === 'then') { return undefined; }
			if (prop === 'val') { return function () { return ''; }; }
			if (prop === 'is') { return function () { return false; }; }
			return proxy;
		},
		apply: function () { return proxy; },
	});
	return proxy;
}

const sandbox = {
	console: console,
	Math: Math,
	JSON: JSON,
	Date: Date,
	setTimeout: function () { return 0; },
	clearTimeout: function () {},
	setInterval: function () { return 0; },
	clearInterval: function () {},
	localStorage: { getItem: function () { return null; }, setItem: function () {} },
	document: { addEventListener: function () {}, getElementById: function () { return null; } },
	window: {},
};
sandbox.window = sandbox;
sandbox.$ = chain;
sandbox.jQuery = sandbox.$;

vm.createContext(sandbox);
vm.runInContext(source, sandbox, { filename: '04_search.js' });

sandbox.jawnosSearchApps = [
	{ app: 'ide', name: 'Ide' },
	{ app: 'folders', name: 'Folders' },
	{ app: 'gallery', name: 'Gallery' },
	{ app: 'music', name: 'Music' },
	{ app: 'box_office', name: 'Box Office' },
	{ app: 'sleep', name: 'Sleep', aka: [ 'zzz' ] },
];

let failures = 0;
function check(ok, name) {
	if (!ok) { failures++; }
	console.log((ok ? 'ok ' : 'not ok ') + name);
}
function exact(q) { return sandbox.jawnosSearchExactApp(q); }

check(exact('ide') === 'ide', 'the app key opens the app');
check(exact('Ide') === 'ide', 'the printed name opens it, whatever the case');
check(exact(' folders ') === 'folders', 'surrounding spaces do not stop it');
check(exact('box office') === 'box_office', 'an underscore name is typed with a space');
check(exact('zzz') === 'sleep', 'a taught aka opens its app');
check(exact('gal') === '', 'a prefix is not an exact name');
check(exact('gallery pictures') === '', 'extra words are a new name');
check(exact('ideation') === '', 'a longer word is not the app');
check(exact('') === '', 'an empty box has nothing to open');
check(exact('nothing') === '', 'an unknown name falls through to the add');

console.log((failures ? 'not ok ' : 'ok ') + failures + ' failure(s)');
process.exit(failures);
JS
	close $harness_fh;
	my $out = `$node "$harness" "$root/public/js/manager/manager/04_search.js" 2>&1`;
	my @lines = split /\n/, $out;
	unlike($out, qr/^not ok/m, 'every exact-name assertion passes');
	is($lines[-1] // '', 'ok 0 failure(s)', 'the exact-name harness exits clean');
	diag($out) unless ($lines[-1] // '') eq 'ok 0 failure(s)';
}
else {
	diag('node is not installed; the exact-name checks are skipped');
}

# The dropdown's two-second poll must not touch the DOM while the page is
# hidden; returning to the tab still checks the index.
like($js, qr/setInterval\(function \(\) \{\s*if \(document\.hidden\) \{ return; \}\s*if \(\$\('#search_results'\)\.is\(':visible'\)/,
	'the search poller exits before DOM work while hidden');
like($js, qr/document\.addEventListener\('visibilitychange', function \(\) \{\s*if \(!document\.hidden\) \{ jawnosSearchCheck\(\); \}/,
	'returning to the tab still checks the search index');

like($js, qr/!document\.querySelector\('\.appointment_detail_duration, \.jawnos_duration'\)\) \{ return; \}/, 'the duration tick exits before jQuery when no duration readout is shown');

done_testing();
