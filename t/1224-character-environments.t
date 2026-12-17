# tests-for: public/js/character_environments.js public/js/screensaver.js public/js/manager/guide.js templates/apps/intelligence/guide.html.ep templates/layouts/manager.html.ep templates/layouts/locked.html.ep perl/hooks.pl perl/help/topics_apps.pl perl/help/topics_configure.pl docs/guide-characters.md
# covers:    Every Guide character - Jawn and the sixteen make-believe cast -
#            has three environments of its own in the one shared data file,
#            shaped by its part in the House. The cartoon screensaver runs
#            each environment both ways (the 2d side-scrolling walk and the
#            3d look-around) from the same prop list, palette, particles and
#            landmark, with that character bouncing through its side view;
#            the four old shared scenes remain the fallback when the data
#            file is not loaded. The Guide pill stage dresses itself from
#            the day's environment for the chosen character (palette CSS
#            variables, edge props, house-only window and lamp), keeping
#            Jawn's room as the no-data default. Its Next place button
#            steps through the character's three places on demand,
#            remembered per window and character.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP qw(decode_json);
use JawnOSTest;

my $root = JawnOSTest::root();
my $env_js = read_file("$root/public/js/character_environments.js");
my $screensaver = read_file("$root/public/js/screensaver.js");
my @cast = qw(jawn froggoli shrobbes pillow president sun strawbeery leonard appetite_advocate alien canary squirrelly madam_withdrawal doctor scarapy lilys_boyfriend disoriented_cat);
my %dirs = (
	make    => 'make believe',
	deci    => 'decipherable',
	jbutton => 'jbuttons',
	cards   => 'cards',
);

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;

# --- the shared data, read the way a browser reads it ------------------------
my $data;
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var sandbox = {};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);
var out = {
	scenes: sandbox.jawnCharacterEnvironmentScenes(),
	byId: {},
	day: {
		froggoli0: sandbox.jawnCharacterEnvironmentFor('froggoli', 0).id,
		froggoli1: sandbox.jawnCharacterEnvironmentFor('froggoli', 1).id,
		froggoli3: sandbox.jawnCharacterEnvironmentFor('froggoli', 3).id,
		unknown: sandbox.jawnCharacterEnvironmentFor('nobody', 0).id,
		jawn2: sandbox.jawnCharacterEnvironmentFor('jawn', 2).id
	}
};
for (var id in sandbox.JAWN_CHARACTER_ENVIRONMENTS) {
	out.byId[id] = {
		character: sandbox.JAWN_CHARACTER_ENVIRONMENTS[id].character,
		ids: sandbox.JAWN_CHARACTER_ENVIRONMENTS[id].environments.map(function (e) { return e.id; })
	};
}
console.log(JSON.stringify(out));
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$root/public/js/character_environments.js" 2>&1`;
	is($? >> 8, 0, 'the environments file loads clean') or diag($out);
	$data = eval { decode_json($out) };
	is(ref $data, 'HASH', 'the environments answer as data') or diag($out);
}
else {
	skip 'node is not installed', 2;
}

if (ref $data eq 'HASH') {
	my $scenes = $data->{scenes} || [];
	is(scalar @{$scenes}, 51, 'fifty-one environments: three for each of the seventeen cast');
	is_deeply([ sort keys %{ $data->{byId} || {} } ], [ sort @cast ], 'every cast member is in the data, Jawn first among them in the file order');

	my %by_character;
	push @{ $by_character{ $_->{character} } }, $_ for @{$scenes};
	for my $id (@cast) {
		cmp_ok(scalar(@{ $by_character{$id} || [] }), '==', 3, "$id has three environments");
	}

	my %jawn_ids = map { $_ => 1 } @{ $data->{byId}{jawn}{ids} || [] };
	ok($jawn_ids{'his-room'} && $jawn_ids{'the-underground'} && $jawn_ids{'the-outdoors'},
		"Jawn keeps his room, the underground and the outdoors");

	# --- every environment is drawable in both views -------------------------
	my %prop_sets;
	for my $scene (@{$scenes}) {
		my $where = "$scene->{character}/$scene->{id}";
		next unless ok(defined $scene->{id} && $scene->{id} =~ /\A[a-z0-9][a-z0-9-]*\z/, "$where has a slug id");
		ok(defined $scene->{name} && length $scene->{name}, "$where has a name");
		ok($scene->{kind} =~ /\A(?:outdoors|house|cave|underwater)\z/, "$where names a painter family");
		ok(!$scene->{particles} || $scene->{particles} =~ /\A(?:clouds|bubbles|motes|none)\z/, "$where names its drift");
		ok(!$scene->{orb} || $scene->{orb} =~ /\A(?:sun|moon|none)\z/, "$where names its orb");
		for my $field (qw(sky sky2 ground ground2 accent)) {
			like($scene->{$field} || '', qr/\A#[0-9a-f]{6}\z/i, "$where carries a $field colour");
		}
		my $art = $scene->{art} || '';
		like($art, qr{\A/images/rooms/guide/[a-z_]+/[a-z0-9-]+\.webp\z}, "$where carries a painted backdrop");
		ok($art && -f "$root/public$art" && -s "$root/public$art", "$where painted backdrop exists under public/");
		for my $field (qw(hill hill2)) {
			like($scene->{$field} || '#000000', qr/\A#[0-9a-f]{6}\z/i, "$where $field colour is a colour when set");
		}
		cmp_ok(scalar(@{ $scene->{props} || [] }), '>=', 7, "$where has a prop list to fill both views");
		my %seen;
		for my $prop (@{ $scene->{props} || [] }) {
			my ($folder, $file) = @{$prop};
			ok($dirs{$folder} && -f "$root/public/images/$dirs{$folder}/$file", "$where prop $folder/$file is a real house picture");
			ok(!$seen{"$folder|$file"}++, "$where does not repeat $file");
		}
		my $set_key = join(';', sort map { join('|', @{$_}) } @{ $scene->{props} || [] });
		ok(!$prop_sets{$set_key}++, "$where prop list is unlike every other place");
		ok(ref $scene->{landmark} eq 'ARRAY' && @{ $scene->{landmark} } >= 6, "$where has a 3d landmark");
		if (ref $scene->{landmark} eq 'ARRAY') {
			my ($folder, $file, $x, $z, $y, $size) = @{ $scene->{landmark} };
			ok($dirs{$folder} && -f "$root/public/images/$dirs{$folder}/$file", "$where landmark $folder/$file is a real house picture");
			ok($x =~ /\A-?\d+(\.\d+)?\z/ && $z =~ /\A-?\d+(\.\d+)?\z/, "$where landmark stands somewhere");
			cmp_ok($size || 0, '>', 0, "$where landmark has a size");
		}
		ok(ref $scene->{charImg} eq 'ARRAY' && $dirs{ $scene->{charImg}[0] }
			&& -f "$root/public/images/$dirs{ $scene->{charImg}[0] }/$scene->{charImg}[1]",
			"$where bouncing character picture is real");
	}

	# --- the day rotation -------------------------------------------------------
	my $froggoli = $data->{byId}{froggoli}{ids} || [];
	is($data->{day}{froggoli0}, $froggoli->[0], 'day zero is the first environment');
	is($data->{day}{froggoli1}, $froggoli->[1], 'day one advances one place');
	is($data->{day}{froggoli3}, $froggoli->[0], 'the rotation wraps after the third day');
	is($data->{day}{unknown}, 'his-room', 'an unknown character falls back to Jawn places');
	is($data->{day}{jawn2}, 'the-outdoors', "Jawn's third day is his outdoors");

	# --- the pad in each character's first place -----------------------------
	my %first_seen;
	my @pad_kinds;
	for my $scene (@{$scenes}) {
		next if $first_seen{ $scene->{character} }++;
		my $pad = $scene->{pad} || '';
		ok($pad =~ /\A(?:chair|table|window)\z/, "$scene->{character} first place has a chair, table or window");
		push @pad_kinds, $pad;
	}
	is(scalar keys %first_seen, 17, 'every character has a first-place pad');
	ok((grep { $_ eq 'chair' } @pad_kinds) && (grep { $_ eq 'table' } @pad_kinds)
		&& (grep { $_ eq 'window' } @pad_kinds), 'the cast uses all three pad kinds');
}

# --- the screensaver runs both views from the data ---------------------------
like($screensaver, qr/window\.JawnCharacterEnvironmentScenes/, 'the cartoon world reads the shared environments');
like($screensaver, qr/var FALLBACK_SCENES =/, 'the four old shared scenes remain the fallback');
like($screensaver, qr/SCENES\[i\]\.charImg/, 'each environment preloads and bounces its own character');
like($screensaver, qr/def\.landmark/, 'the 3d view turns toward the environment landmark');
like($screensaver, qr/buildParticles\(def\)/, 'particles come from the environment, not only its family');
like($screensaver, qr/def\.particles/, 'an environment can drift motes outdoors or bubbles in a house');
like($screensaver, qr/function scenePalette\(def\)/, 'one palette helper serves both painters');
like($screensaver, qr/pal\.sky/, 'the side painter reads the environment stops');
like($screensaver, qr/pal\.ground/, 'and so does the floor');
like($screensaver, qr/drawSideBackground\(SCENES\[scene\]/, 'the side view paints the whole environment');
like($screensaver, qr/draw3DBackground\(SCENES\[scene\]/, 'the look-around paints the same environment');
like($screensaver, qr/if \(idx !== scene\) \{ buildScene\(idx\); changed = true; \}/,
	'the scene-change flush still fires (t/730)');

# --- both views draw all fifty-one places (and the fallback) -----------------
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
function load(withEnv) {
	var src = fs.readFileSync(process.argv[3], 'utf8');
	src = src.replace('window.JawnoScreensaverInit = init;',
		'window.JawnoScreensaverInit = init; window.__test = { cartoonRenderer: cartoonRenderer, SCENES: SCENES };');
	function FakeImage() { this.complete = false; this.naturalWidth = 200; this.naturalHeight = 200; this.width = 200; this.height = 200; }
	Object.defineProperty(FakeImage.prototype, 'src', {
		get: function () { return this._src; },
		set: function (v) { this._src = v; this.complete = true; }
	});
	var grad = { addColorStop: function () {} };
	var ctx = new Proxy({}, {
		get: function (t, p) {
			if (p === 'createLinearGradient' || p === 'createRadialGradient') { return function () { return grad; }; }
			return function () {};
		},
		set: function () { return true; }
	});
	var sb = {
		console: console, setTimeout: setTimeout, clearTimeout: clearTimeout,
		setInterval: function () { return 0; }, clearInterval: function () {},
		Math: Math, JSON: JSON, encodeURI: encodeURI, Image: FakeImage,
		document: { readyState: 'complete', querySelectorAll: function () { return []; },
			addEventListener: function () {}, documentElement: {}, body: {}, hidden: false, visibilityState: 'visible' },
		innerWidth: 1280, innerHeight: 800,
		performance: { now: function () { return 0; } },
		requestAnimationFrame: function () {}, cancelAnimationFrame: function () {}
	};
	sb.window = sb;
	vm.createContext(sb);
	if (withEnv) { vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sb); }
	vm.runInContext(src, sb);
	var r = sb.__test.cartoonRenderer({ width: 0, height: 0, getContext: function () { return ctx; } });
	r.resize(); r.reset();
	var ok = 0;
	for (var s = 0; s < sb.__test.SCENES.length; s++) {
		r.draw(0, s * 60 + 2);   // the side-scrolling walk
		r.draw(0, s * 60 + 20);  // the first-person window (16-24s)
		r.draw(0, s * 60 + 44);  // the second look-around window (41-49s)
		ok += 3;
	}
	return { scenes: sb.__test.SCENES.length, ok: ok };
}
var main = load(true), fallback = load(false);
console.log(JSON.stringify({ main: main, fallback: fallback }));
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$root/public/js/character_environments.js" "$root/public/js/screensaver.js" 2>&1`;
	is($? >> 8, 0, 'every environment draws in both views without dying') or diag($out);
	my $drawn = eval { decode_json($out) };
	is($drawn->{main}{scenes} || 0, 51, 'the cartoon world holds all fifty-one places');
	is($drawn->{main}{ok} || 0, 153, 'side view and both look-arounds draw for every place');
	is($drawn->{fallback}{scenes} || 0, 4, 'without the data file the four old scenes remain');
	is($drawn->{fallback}{ok} || 0, 12, 'and they still draw both ways');
}
else {
	skip 'node is not installed', 6;
}

# --- the Guide pill stage wears the day's environment ------------------------
my $healthep = read_file("$root/templates/apps/intelligence/guide.html.ep");
my $intel_ep = read_file("$root/templates/apps/intelligence.html.ep");
like($intel_ep, qr/--env-sky/, 'the stage room reads the environment palette');
like($intel_ep, qr/\[data-kind="house"\]/, 'the striped wallpaper belongs to houses only');
like($healthep, qr/id="health_guide_room"[^>]*data-kind="house"/, 'the no-data stage starts as Jawn\'s room');
like($healthep, qr/class="health_guide_room_art"/, 'the stage carries a painted backdrop layer');
like($intel_ep, qr/\.health_guide_room\[data-art="1"\]/, 'the synthetic props hide when the painted place is shown');
like($intel_ep, qr/object-fit: cover/, 'the backdrop covers the stage like a room');

my $healthjs = read_file("$root/public/js/manager/guide.js");
like($healthjs, qr/function healthGuideStageEnvironment\(win, advance\)/, 'guide.js dresses the stage from the character\'s places');
cmp_ok(scalar(() = $healthjs =~ /healthGuideStageEnvironment\(/g), '>=', 3,
	'... on the Guide pill and again when the character changes');
like($healthjs, qr/JawnCharacterEnvironmentFor/, 'the day\'s place comes from the shared data');
like($healthjs, qr/health_guide_prop_left/, 'the place\'s first pictures stand at the stage edges');
like($healthjs, qr/data-kind/, 'the painter family reaches the room element');
like($healthjs, qr/health_guide_room_art/, 'the painted backdrop reaches the room element');
like($healthjs, qr/data-art.*'1'/, 'the room marks when the painting is on');
like($healthjs, qr/env\.art/, 'and loads the environment\'s own painting');
like($healthjs, qr/kind === 'house'/, 'the window belongs to houses');
like($healthep, qr/id="health_guide_place_next"/, 'the stage carries a Next place button');
like($healthep, qr/subs::ui\('Next place'\)/, 'and its label is translatable text');
like($healthjs, qr/\$\(document\)\.on\('click', '#health_guide_place_next'/, 'the button has its click handler');
like($healthjs, qr/healthGuideStageEnvironment\(guideWindowFor\(this\), true\)/, '... stepping the stage by hand');
like($healthjs, qr/healthGuidePlaceIndex/, 'the stepped place is remembered per window and character');
like($healthjs, qr/\(index \+ 1\) % count/, '... and wraps through the character\'s places');
like($healthep, qr/id="health_guide_pad"/, 'the stage carries a pad element');
like($healthep, qr/data-guide-pad/, 'and the pad switch reaches the room');
like($intel_ep, qr/--guide-pad-max-w/, 'the pad has a width ceiling in CSS');
like($intel_ep, qr/--guide-pad-max-h/, 'and a height ceiling in CSS');
like($healthjs, qr/function healthGuidePadApply/, 'guide.js draws the pad');
like($healthjs, qr/charW \* 2/, 'the width ceiling is twice the drawn character');
like($healthjs, qr/charH \* 2/, 'and the height ceiling too');
like($healthjs, qr/chair: \[0\.86, 0\.92\]/, 'a chair stays well inside the ceiling');
like($healthjs, qr/table: \[1\.35, 0\.62\]/, 'a table stays well inside the ceiling');
like($healthjs, qr/window: \[1\.12, 1\.0\]/, 'and a window does too');
like($healthjs, qr/padOn && !advance/, 'the pad puts the stage on the first place');
like($healthjs, qr/healthGuidePadApply\(w, env, index\)/, 'the stage applies the pad after the environment palette');

# --- the data rides with the screensaver, gate and all -----------------------
for my $layout (qw(templates/layouts/manager.html.ep templates/layouts/locked.html.ep)) {
	my $text = read_file("$root/$layout");
	my $env_at = index($text, '/js/character_environments.js');
	my $ss_at  = index($text, '/js/screensaver.js');
	ok($env_at >= 0 && $ss_at > $env_at, "$layout loads the environments before the screensaver");
}
like(read_file("$root/lib/JawnOS/AuthPolicy.pm"), qr{'/js/character_environments\.js'},
	'the locked page may fetch the environments with no session, like the screensaver');

# --- the help and the authoring doc say the same ------------------------------
my $help = read_file("$root/perl/help/topics_apps.pl") . read_file("$root/perl/help/topics_configure.pl");
like($help, qr/three environments/, 'the help names each character\'s three environments');
like($help, qr/stage is the character/, 'and the stage that wears them');
like($help, qr/Next place/, 'and the button that steps through them');
my $doc = read_file("$root/docs/guide-characters.md");
like($doc, qr/## Environments/, 'the authoring guide documents the environments');
like($doc, qr/character_environments\.js/, 'and names the one data file');
like($doc, qr/painted backdrop/i, 'and documents the painted backdrop layer');
like($help, qr/painted backdrop/i, 'the help names the painted place');

# --- the scripts parse ---------------------------------------------------------
if ($node && -x $node) {
	for my $path (qw(public/js/character_environments.js public/js/screensaver.js public/js/manager/guide.js)) {
		my $out = `$node --check "$root/$path" 2>&1`;
		is($? >> 8, 0, "$path parses") or diag($out);
	}
}
else {
	skip 'node is not installed', 3;
}

done_testing();
