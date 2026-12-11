# tests-for: public/js/chunks/printer_common.js public/js/chunks/backgroundprinter.js
# tests-for: public/js/manager/printer_state.js public/js/manager/lazy.js
# tests-for: lib/JawnOS/Manager/Core1_tables_hooks.pm templates/printer/widget.html.ep
# covers:    Stage 3 of docs/refresh-roadmap.md, the display/printer half. The
#            backdrop painter and the shared header/press/resize watch left the
#            core bundle for one swappable classic chunk under public/js/chunks/;
#            the chunk registers a factory through jawnosChunkRegister and binds
#            its .background handlers through the host's tracked ctx, so a chunks
#            revision swaps it in place instead of reloading. headerHeight and
#            appPosition stay core because clothesline.js and taskbar.js read them
#            on a desk page before the chunk arrives. The desk asks for the chunk
#            at ready; a canvas layout asks for it before the layout printers run.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);

my $root = "$FindBin::Bin/..";

my $manager_pm = read_file("$root/lib/JawnOS/Manager.pm");
my @boot_parts = grep { m{^JawnOS/Manager/Core} } ($manager_pm =~ /^require\s+'([^']+)';/mg);
$manager_pm .= read_file("$root/lib/$_") for @boot_parts;

my $lazy = read_file("$root/public/js/manager/lazy.js");
my $common = read_file("$root/public/js/chunks/printer_common.js");
my $backdrop = read_file("$root/public/js/chunks/backgroundprinter.js");
my $state = read_file("$root/public/js/manager/printer_state.js");
my $widget = read_file("$root/templates/printer/widget.html.ep");

# --- the bundle and the app map ---------------------------------------------
my ($bundle_block) = $manager_pm =~ /our \@manager_bundle_files = qw\((.*?)\);/s;
my @bundle = grep { length } split /\s+/, ($bundle_block // '');
my %bundle = map { $_ => 1 } @bundle;

ok($bundle{'/js/chunks/printer_common.js'}, 'printer_common.js is a bundle entry at its chunk path');
ok($bundle{'/js/chunks/backgroundprinter.js'}, 'backgroundprinter.js is a bundle entry at its chunk path');
ok(!$bundle{'/js/manager/printer_common.js'}, 'the old manager path for printer_common.js is gone');
ok(!$bundle{'/js/manager/backgroundprinter.js'}, 'the old manager path for backgroundprinter.js is gone');
ok($bundle{'/js/manager/printer_state.js'}, 'the shared canvas declarations are a core bundle entry');

my ($apps_block) = $manager_pm =~ /our %manager_app_scripts = \((.*?)\n\);/s;
my %apps;
while (($apps_block // '') =~ /(\w+)\s*=>\s*\[qw\(([^)]*)\)\]/g) {
	$apps{$1} = [ grep { length } split /\s+/, $2 ];
}
is_deeply($apps{'displaypaint'},
	[ '/js/chunks/printer_common.js', '/js/chunks/backgroundprinter.js' ],
	'the displaypaint app names both chunk files in order');

# Every file of a chunk app lives under public/js/chunks/, which is what makes
# lazy.js send it through jawnosChunkMount instead of a raw <script>.
my $all_chunks = 1;
for my $file (@{ $apps{'displaypaint'} || [] }) {
	$all_chunks = 0 unless $file =~ m{^/js/chunks/};
}
ok($all_chunks, 'every displaypaint file is under public/js/chunks/, so it is a chunk app');

# @manager_core_files is the bundle minus the app and layout files; both moved
# files must be out of it and printer_state.js in it.
my ($core_block) = $manager_pm =~ /our \@manager_core_files = do \{(.*?)\n\};/s;
my ($layout_block) = $manager_pm =~ /our \@manager_layout_files = qw\((.*?)\);/s;
my %layout = map { $_ => 1 } grep { length } split /\s+/, ($layout_block // '');
my %lazy_files = map { $_ => 1 } map { @$_ } values %apps;
my @core = grep { !$lazy_files{$_} && !$layout{$_} } @bundle;
my %core = map { $_ => 1 } @core;
ok(!$core{'/js/chunks/printer_common.js'}, 'the shared printer chunk is not in the core bundle');
ok(!$core{'/js/chunks/backgroundprinter.js'}, 'the wallpaper printer is not in the core bundle');
ok($core{'/js/manager/printer_state.js'}, 'printer_state.js stays core');

my ($entry_block) = $manager_pm =~ /our %manager_app_entry = \((.*?)\n\);/s;
my %entry;
while (($entry_block // '') =~ /(\w+)\s*=>\s*\[qw\(([^)]*)\)\]/g) {
	$entry{$1} = [ grep { length } split /\s+/, $2 ];
}
my %entry_names = map { $_ => 1 } @{ $entry{'displaypaint'} || [] };
ok($entry_names{'backgroundPrinter'}, 'backgroundPrinter has a loading stub for desk.js');
ok($entry_names{'headerPrinter'}, 'headerPrinter has a loading stub for a layout printer');
ok($entry_names{'jawnosCanvasResizeWatch'}, 'the canvas resize watch has a loading stub for inventory/budget');

# --- the shared values stay core --------------------------------------------
like($state, qr/^var headerHeight = 0;/m, 'headerHeight is declared in the core bundle');
like($state, qr/^var appPosition = \[\];/m, 'appPosition is declared in the core bundle');
unlike($common, qr/^var headerHeight\s*=/m, 'the chunk does not re-declare headerHeight');
unlike($common, qr/^var appPosition\s*=/m, 'the chunk does not re-declare appPosition');

# --- the chunk registers a factory and binds through ctx --------------------
like($backdrop, qr/jawnosChunkRegister\('displaypaint'/,
	'the chunk registers the displaypaint factory');
like($backdrop, qr/mount: function \(root, ctx, props, state\)/,
	'the factory mounts on the root with the tracked ctx');
like($backdrop, qr/jawnosCanvasRestore\(ctx, state\)/,
	'mount reattaches the resize watch from the carried state');
like($backdrop, qr/printerBackgroundBind\(ctx\)/,
	'mount binds the .background press through the ctx');
like($backdrop, qr/getState: function \(\)[\s\S]*?charts: jawnosCanvasCharts/,
	'the instance carries its resize charts across a swap');
like($backdrop, qr/destroy: function \(\)/,
	'and clears its timer on teardown');

like($common, qr/function printerBackgroundBind\(ctx\)/,
	'the press binding is a single mount-time function');
like($common, qr/ctx\.on\(document, 'click', '\.background', printerBackgroundClick\)/,
	'a click on a canvas is bound through the tracked ctx');
like($common, qr/ctx\.on\(document, 'dblclick', '\.background', printerBackgroundDblClick\)/,
	'the double-click is tracked the same way');
like($common, qr/ctx\.on\(document, 'mousemove', '\.background', printerBackgroundMouseMove\)/,
	'and the hover cursor too');
unlike($common, qr/^\$\('?document'?\)\.on\('click', '\.background'/m,
	'no top-level click handler survives outside the mount');
like($common, qr/jawnos_canvas_ctx\.observe\(jawnosCanvasObserver\)/,
	'the resize observer is owned by the ctx');
like($common, qr/jawnos_canvas_ctx\.listen\(window, 'resize', jawnosCanvasSchedule\)/,
	'the window-resize fallback is owned by the ctx');

# --- the desk fallback and the layout order ---------------------------------
like($lazy, qr/function jawnosLoadLayoutScript\(/,
	'the layout script has its own injection step');
like($lazy, qr/jawnosLoadApp\('displaypaint', jawnosLoadLayoutScript/,
	'a canvas layout loads the paint chunk before the printers');
like($lazy, qr/\$\(function \(\) \{\s*\n\s*gate\(\);\s*\n\s*if \(jawnosLayoutWanted\(\)\) \{ jawnosLoadLayout\(\); \}\s*\n\s*else \{ jawnosPrefetchApp\('displaypaint'\); \}/,
	'a desk page asks for the paint chunk at ready (after widget_host defines the host)');
like($lazy, qr/job\.onfail/, 'a chained load can report failure so the layout retries');

# --- the standalone widget page knows the map -------------------------------
like($widget, qr/var jawnos_app_scripts = <%== encode_json\(\\%Manager::manager_app_scripts\) %>;/,
	'the widget page stamps the app map so the paint chunk can load there');

# --- the desk still paints the picture and the fallback ---------------------
like($backdrop, qr/function backgroundPrinter\(appts,respons\)/,
	'the backdrop painter still exists');
like($backdrop, qr/headerPrinter\(ctx, appts, 'background'\)/,
	'and its fallback still prints the header');
like($backdrop, qr{/file_open\?file=}, 'a house picture still resolves to a /file_open URL');
like($backdrop, qr/wallpaper\['kind'\]/, 'and the Display pick is still read');

# --- a tiny runtime harness: mount binds, dispose unbinds -------------------
# The source checks above prove the shape; this runs the real chunk text and
# mounts it through a fake tracked ctx, so a handler bound outside ctx (which a
# swap would double) fails here rather than on a live desk.
my $node_bin = `command -v node 2>/dev/null`;
chomp $node_bin if defined $node_bin;
if ($node_bin && -x $node_bin) {
	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs'), vm = require('vm');
const src = fs.readFileSync(process.argv[2], 'utf8') + '\n' + fs.readFileSync(process.argv[3], 'utf8');
let factory = null, bound = [], offed = [];
const document = { getElementById(){ return null; }, documentElement: { contains(){ return true; } }, head: { appendChild(){} } };
function jq() { return { on(t, s){ bound.push(t + ':' + s); }, off(t, s){ offed.push(t + ':' + s); },
	show(){ return this; }, hide(){ return this; }, width(){ return 400; }, height(){ return 300; },
	css(){ return this; }, html(){ return this; }, each(){ return this; }, closest(){ return { length: 0 }; }, find(){ return { length: 0 }; } }; }
jq.each = function (o) { return o; };
const sandbox = {
	window: { devicePixelRatio: 1, addEventListener(){}, jQuery: jq }, document, $: jq,
	localStorage: { getItem(){ return 'desk'; }, setItem(){} }, console, Math, Date, isFinite, Number, String, Object, Array,
	setTimeout, clearTimeout, jawnosChunkRegister(name, f){ factory = f; },
	headerHeight: 0, appPosition: [], reservedSpots: {}, clothesLinePos: {}, numeral: () => '0',
	fixedTimeString: () => '', jawnosInk: () => '#000', clotheslineHanger(){},
	ResizeObserver: function(){ this.observe = () => {}; this.unobserve = () => {}; this.disconnect = () => {}; }
};
vm.createContext(sandbox);
vm.runInContext(src, sandbox);
const cleanups = [];
const ctx = {
	on(t, s, f){ bound.push(t + ':' + s); cleanups.push(() => offed.push(t + ':' + s)); },
	listen(){}, observe(){}, timeout(){ return 0; }, dispose(){ cleanups.forEach(f => f()); }
};
let mounted = false;
try {
	const inst = factory.mount({}, ctx, {}, undefined);
	mounted = !!(inst && typeof inst.destroy === 'function' && typeof inst.getState === 'function');
	inst.destroy();
} catch (e) { console.error(e && e.message ? e.message : e); process.exit(1); }
ctx.dispose();
console.log(JSON.stringify({ factory: !!factory, mounted: mounted, bound: bound.length, offed: offed.length }));
JS
	close $fh;
	my $out = `$node_bin $harness $root/public/js/chunks/printer_common.js $root/public/js/chunks/backgroundprinter.js 2>&1`;
	my $run = eval { require JSON::PP; JSON::PP::decode_json($out) };
	ok(ref $run eq 'HASH' && $run->{'factory'}, 'the chunk registers a factory that the harness can mount')
		or diag($out);
	ok($run && $run->{'mounted'}, 'mount returns a destroy/getState instance');
	is($run ? $run->{'bound'} : undef, 3, 'mount binds exactly the three .background handlers through ctx');
	is($run ? $run->{'offed'} : undef, 3, 'disposing the ctx unbinds every handler, so a swap cannot double them');
}
else {
	diag('node is not installed; the runtime mount harness is skipped');
}

done_testing();
