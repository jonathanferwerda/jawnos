# tests-for: qa/lib/Oracle.pm qa/run.pl qa/ui/NOTES.md qa/ui/probe.js qa/ui/webkit_probe.py engine/crates/jawn-web/examples/oracle_probe.rs docs/compositor-backed-engine.md docs/ferwerda-charm-roadmap.md t/2154-jawn-oracle.t
# covers:    jawn-oracle: the shared engine-neutral UI judge (qa/lib/Oracle.pm)
#            wired into the QA UI layer, and the jawn-web probe
#            (engine/crates/jawn-web/examples/oracle_probe.rs) that emits the
#            same report shape for boxes, roles/labels, small targets,
#            unlabeled inputs, overflow and node count plus a PPM frame.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use File::Slurp qw(read_file write_file);
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $oracle = "$root/qa/lib/Oracle.pm";
ok(-f $oracle, 'qa/lib/Oracle.pm exists');
is(system($^X, '-Ilib', '-c', $oracle), 0, 'Oracle.pm compiles');
require $oracle;

# --- the pure judge: flat Qt/jawn-web report --------------------------------
my $clean = {
	engine => 'qtwebengine', url => 'https://x/manager', title => 'Manager',
	buttons => 3, unlabeled => 0, inputs => 2, unlabeledInputs => 0,
	imgsNoAlt => 0, smallTargets => 0, overflow => 0, nodes => 40, errors => [],
};
is_deeply(Oracle::judge($clean), [], 'a clean report has no findings');

my $dirty = {
	engine => 'qtwebengine', url => 'https://x/manager',
	buttons => 3, unlabeled => 2, inputs => 2, unlabeledInputs => 1,
	imgsNoAlt => 1, smallTargets => 4, overflow => 1, nodes => 540,
	errors => ['load-failed (timeout)'],
};
my $findings = Oracle::judge($dirty);
my %by = map { ($_->{'rule'} => $_) } @{$findings};
is_deeply([ sort keys %by ],
	[ sort qw(failed_requests image_alt overflow small_targets unlabeled_controls unlabeled_inputs) ],
	'the flat report yields one finding per invariant');
is($by{'overflow'}{'level'}, 'warn', 'findings are warn-level');
is($by{'overflow'}{'count'}, 1, 'a boolean finding carries a count of one');
like($by{'small_targets'}{'detail'}, qr/^4 clickable target/, 'the count is in the detail');
like(Oracle::format_finding($by{'overflow'}, '/manager'),
	qr/^warn overflow \/manager: /, 'format_finding names the rule, path and detail');

my $norm = Oracle::normalize($clean);
is($norm->{'engine'}, 'qtwebengine', 'normalize reads a flat report');
is($norm->{'url'}, 'https://x/manager', 'and its url');

# --- the pure judge: nested Chromium page object ----------------------------
my $page = {
	url => 'https://x/manager/notes', status => 200,
	consoleErrors => ['TypeError: x is undefined'],
	badAssets => ['Script 404 https://x/a.js'],
	failed => ['net::ERR_FAILED'],
	probe => {
		title => 'Notes', url => 'https://x/manager/notes', hasMenu => 1,
		buttons => 2, unlabeled => 1, inputs => 1, unlabeledInputs => 0,
		imgsNoAlt => 0, smallTargets => 0, overflow => 0, nodes => 50,
	},
};
my %cby = map { ($_->{'rule'} => $_) } @{ Oracle::judge($page) };
ok($cby{'console_errors'}, 'the nested Chromium page reports console errors');
ok($cby{'bad_assets'}, 'bad assets');
ok($cby{'failed_requests'}, 'failed requests');
ok($cby{'unlabeled_controls'}, 'and the nested probe a11y count');
is($cby{'console_errors'}{'detail'}, 'JS error: TypeError: x is undefined', 'the first error leads the detail');
my $cnorm = Oracle::normalize($page);
is($cnorm->{'url'}, 'https://x/manager/notes', 'normalize reads the Chromium page probe url');

# --- charm facts: help bloat and flat palette --------------------------------
my $charm = {
	engine => 'qtwebengine', url => 'https://x/manager', buttons => 4, unlabeled => 0,
	inputs => 0, unlabeledInputs => 0, imgsNoAlt => 0, smallTargets => 0, overflow => 0,
	nodes => 12, errors => [], screenshot => '/tmp/charm.png',
	help => {
		count => 4, withHelp => 4, avgChars => 113, maxChars => 113,
		duplicateNames => 0, duplicateDescriptions => 4, duplicateLabelHelp => 0,
		controls => [ {
			selector => '#save', tag => 'button', rect => [ 8, 8, 64, 32 ],
			name => 'Save', placeholder => '', title => '',
			description => 'Save the current document to your notes folder before closing the window so nothing is lost when you come back.',
		} ],
	},
	palette => {
		distinct => 7, neutralRatio => 1, accent => undef, focusVisible => 1,
		background => '#e5e5e5', text => '#333333', border => '#bbbbbb',
		saturation => { mean => 0, max => 0 },
		colors => [
			{ value => '#333333', count => 3, saturation => 0, neutral => 1 },
			{ value => '#e5e5e5', count => 1, saturation => 0, neutral => 1 },
		],
		contrast => { min => 8.5, pairs => [] },
	},
};
my %charmby = map { ($_->{'rule'} => $_) } @{ Oracle::judge($charm) };
is_deeply([ sort keys %charmby ], [ 'copy_help_bloat', 'visual_flat_palette' ],
	'charm facts yield the two charm findings');
is($charmby{'copy_help_bloat'}{'level'}, 'warn', 'charm findings are warn-level');
is($charmby{'copy_help_bloat'}{'evidence'}{'selector'}, '#save',
	'help evidence names the control');
is_deeply($charmby{'copy_help_bloat'}{'evidence'}{'rect'}, [ 8, 8, 64, 32 ],
	'and its rectangle');
is($charmby{'copy_help_bloat'}{'evidence'}{'screenshot'}, '/tmp/charm.png',
	'and the screenshot');
like($charmby{'copy_help_bloat'}{'remediation'}, qr/help/, 'the finding carries a remediation hint');
is($charmby{'visual_flat_palette'}{'evidence'}{'background'}, '#e5e5e5',
	'palette evidence names the background');
is_deeply($charmby{'visual_flat_palette'}{'evidence'}{'colors'},
	[ '#333333', '#e5e5e5' ], 'and the colour list');

my $web = {
	engine => 'jawnweb', url => 'https://x', buttons => 2, unlabeled => 0,
	inputs => 1, unlabeledInputs => 0, imgsNoAlt => 0, smallTargets => 0,
	overflow => 0, nodes => 10,
};
is_deeply(Oracle::judge($web), [], 'missing help/palette facts yield no finding');

my $calm = { %$clean };
$calm->{'help'} = { count => 2, withHelp => 0, avgChars => 0, maxChars => 0,
	duplicateNames => 0, duplicateDescriptions => 0, duplicateLabelHelp => 0, controls => [] };
$calm->{'palette'} = { distinct => 5, neutralRatio => 0.4, accent => '#2563eb',
	focusVisible => 1, saturation => { mean => 0.3, max => 0.8 }, colors => [],
	contrast => { min => 4.5, pairs => [] } };
is_deeply(Oracle::judge($calm), [], 'a restrained, accented report stays clean');

my $palette_bad = { %$calm };
$palette_bad->{'palette'} = {
	distinct => 6, neutralRatio => 0.3, accent => '#2563eb', focusVisible => 0,
	saturation => { mean => 0.4, max => 0.8 },
	colors => [ { value => '#777777', count => 2, saturation => 0, neutral => 1 } ],
	contrast => { min => 1.5, pairs => [ {
		foreground => '#777777', background => '#888888', ratio => 1.5, selector => '#note',
	} ] },
};
my %pby = map { ($_->{'rule'} => $_) } @{ Oracle::judge($palette_bad) };
is_deeply([ sort keys %pby ], [ 'focus_not_visible', 'low_contrast' ],
	'palette contrast and focus facts yield the two accessibility charm rules');
like($pby{'low_contrast'}{'detail'}, qr/1\.50:1/, 'the low-contrast detail names the ratio');
is($pby{'low_contrast'}{'count'}, 1, 'with the pair count');
is($pby{'low_contrast'}{'evidence'}{'selector'}, '#note', 'and the pair selector as evidence');
like($pby{'low_contrast'}{'remediation'}, qr/contrast/i, 'and a contrast remediation hint');
like($pby{'focus_not_visible'}{'remediation'}, qr/focus-visible/, 'the focus rule names :focus-visible');

# --- the opt-in charm review notify helper --------------------------------
my $payload = Oracle::notify_payload({ rule => 'visual_flat_palette', detail => 'all grey',
	count => 2, evidence => { screenshot => '/tmp/x.png' } },
	route => '/manager', engine => 'chromium');
is($payload->{'rule'}, 'visual_flat_palette', 'notify_payload carries the rule');
is($payload->{'route'}, '/manager', 'the route');
is($payload->{'count'}, 2, 'the count');
is($payload->{'artifact'}, '/tmp/x.png', 'the screenshot artifact');
is($payload->{'title'}, 'visual_flat_palette on /manager', 'and a readable title');
is(Oracle::notify_endpoint('http://127.0.0.1:9'),
	'http://127.0.0.1:9/manager/intelligence/claims/charm/notify', 'notify_endpoint appends the route');
is(Oracle::notify_endpoint('http://x/manager/intelligence/claims/charm/notify'),
	'http://x/manager/intelligence/claims/charm/notify', 'and keeps a full route URL');
{
	local $ENV{'JAWNOS_ORACLE_NOTIFY_URL'} = '';
	my $n = Oracle::notify_findings([ { rule => 'visual_flat_palette' } ]);
	is($n->{'skipped'}, 1, 'no configured notify URL skips the push');
	is($n->{'sent'}, 0, 'and sends nothing');
}

# --- one report shape across the probes -------------------------------------
my @keys = qw(title url hasMenu buttons unlabeled inputs unlabeledInputs
	imgsNoAlt smallTargets overflow nodes);
my $js = read_file("$root/qa/ui/probe.js");
my $py = read_file("$root/qa/ui/webkit_probe.py");
my $rs = read_file("$root/engine/crates/jawn-web/examples/oracle_probe.rs");
for my $key (@keys) {
	like($js, qr/\b\Q$key\E\s*:/, "the Chromium probe emits $key");
	like($py, qr/\b\Q$key\E\s*:/, "the Qt WebEngine probe emits $key");
	like($rs, qr/\\"\Q$key\E\\":/, "the jawn-web probe emits $key");
}
for my $key (qw(help palette)) {
	like($js, qr/\b\Q$key\E\s*[:,]/, "the Chromium probe emits $key facts");
	like($py, qr/\b\Q$key\E\s*[:,]/, "the Qt WebEngine probe emits $key facts");
	like($rs, qr/\\"\Q$key\E\\":/, "the jawn-web probe emits $key facts");
}
like($rs, qr/layout_element_boxes/, 'the probe takes boxes from the jawn-web layout');
like($rs, qr/build_accessibility_tree/, 'and roles/labels from the accessibility tree');
like($rs, qr/page\.frame\(/, 'and renders a frame for the PPM');
like($rs, qr/P6\\n/, 'the PPM writer writes a binary PPM');
like($rs, qr/--state/, 'it can also judge a Manager protocol UiState');

my $runner = read_file("$root/qa/run.pl");
like($runner, qr/^use Oracle;/m, 'the QA runner loads the shared judge');
like($runner, qr/Oracle::judge\(\$p\)/, 'the Chromium page is judged by Oracle::judge');
like($runner, qr/Oracle::judge\(\$w\)/, 'and so is the Qt WebEngine report');
unlike($runner, qr/if \(\$\w+->\{'probe'\}->\{'overflow'\}\)/, 'the old inline overflow check is hoisted out');
unlike($runner, qr/warn a11y \$path/, 'and the old inline a11y check is hoisted out');

# --- the jawn-web probe, when cargo can build it ----------------------------
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
my $bin = "$root/engine/target/debug/examples/oracle_probe";
my $built = length($cargo) && -x $bin;
if (length($cargo) && !-x $bin) {
	my $out = `'$cargo' build --offline --manifest-path '$root/engine/Cargo.toml' -p jawn-web --example oracle_probe -j 4 2>&1`;
	$built = ($? >> 8) == 0 ? 1 : 0;
	diag(substr($out, -800)) unless $built;
}
ok($built || !length($cargo), 'the oracle_probe example builds (or no cargo is installed)');

SKIP: {
	skip 'oracle_probe example did not build', 17 unless $built && -x $bin;
	my $dir = tempdir(CLEANUP => 1);
	write_file("$dir/page.html", '<html><head><title>Oracle smoke</title></head><body>'
		. '<button id="save">Save</button><button id="bare"></button>'
		. '<input id="name" placeholder="Name"><input id="bareinput">'
		. '<img src="x.png"></body></html>');
	my $json = `'$bin' '$dir/page.html' --ppm '$dir/page.ppm' 2>&1`;
	is($? >> 8, 0, 'oracle_probe renders the HTML page') or diag($json);
	my $report = eval { JSON::PP->new->decode($json) };
	is(ref $report, 'HASH', 'the probe prints one JSON report');
	is($report->{'engine'}, 'jawnweb', 'the engine is jawnweb');
	is($report->{'buttons'}, 2, 'two buttons are counted');
	is($report->{'unlabeled'}, 1, 'the empty button is unlabeled');
	is($report->{'inputs'}, 2, 'two inputs are counted');
	is($report->{'unlabeledInputs'}, 1, 'the bare input is unlabeled');
	is($report->{'imgsNoAlt'}, 1, 'the img without alt is counted');
	ok(!$report->{'overflow'}, 'no horizontal overflow at 480px');
	ok(ref $report->{'boxes'} eq 'ARRAY' && @{ $report->{'boxes'} } > 0,
		'the report carries the laid-out boxes');
	ok(eval { defined $report->{'accessibility'}{'roles'}{'button'} },
		'and the accessibility role summary');
	ok(-s "$dir/page.ppm", 'and writes a PPM frame');
	open(my $fh, '<:raw', "$dir/page.ppm");
	read($fh, my $head, 32);
	close $fh;
	like($head, qr/^P6\n480 320\n255\n/, 'the PPM header names the frame size');

	write_file("$dir/state.json", '{"type":"state","app":"clock","title":"Clock","revision":1,'
		. '"items":[{"id":"time","role":"text","rect":[8,8,100,20],"text":"12:00"},'
		. '{"id":"refresh","role":"button","rect":[8,40,92,28],"text":"Refresh","action":"clock.refresh"}]}');
	my $state = `'$bin' --state '$dir/state.json' 2>&1`;
	is($? >> 8, 0, 'oracle_probe reads a protocol UiState') or diag($state);
	my $sr = eval { JSON::PP->new->decode($state) };
	is(ref $sr, 'HASH', 'the state report is JSON');
	is($sr->{'mode'}, 'state', 'in state mode');
	is($sr->{'title'}, 'Clock', 'with the screen title');
	is($sr->{'buttons'}, 1, 'and one button');
	is($sr->{'nodes'}, 2, 'and the item count');
}

done_testing();
