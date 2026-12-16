# tests-for: public/js/manager/persona_face.js templates/persona/face.html.ep templates/persona/face_semi_realistic.html.ep templates/persona/character.html.ep templates/apps/health.html.ep templates/manager.html.ep
# covers:    a page can hold several persona rigs (the desktop companion, the
#            Health Guide's stage portrait and its editor portrait). Every rig
#            ships the same readable ids, and <use href="/#..."> plus
#            clip-path/mask/fill url(#...) resolve document-wide, so one rig
#            used to lend its body path and eye clip to another: a Jawn body in
#            a neighbour's green silhouette, and an eyelid drawn as a square
#            when the first rig sat in a hidden panel. persona_face.js now
#            suffixes each mounted rig's ids and rewrites every reference, and
#            a swap copies the incoming palette instead of keeping the old one.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource qw(repo_root);

my $root = repo_root();
my $js_path = "$root/public/js/manager/persona_face.js";
my $face_path = "$root/templates/persona/face.html.ep";
my $character_path = "$root/templates/persona/character.html.ep";
my $health_path = "$root/templates/apps/intelligence/guide.html.ep";
my $manager_path = "$root/templates/manager.html.ep";

ok(-f $_, "the file exists: $_") for $js_path, $face_path, $character_path, $health_path, $manager_path;
my $js = read_file($js_path);

# The rig keeps readable ids in the template; the suffix and rewrite happen at
# mount time so the static partial stays readable and the art checker works.
like($js, qr/^function thejawnFaceScope/m, 'the rig scoper is a top-level function');
like($js, qr/^function thejawnFaceLogicalId/m, 'the base-id reader is a top-level function');
like($js, qr/svg\.__thejawnIds/, 'a mounted rig remembers its scoped id map');
like($js, qr/url\(\s*#/, 'the scoper rewrites url(#...) references');
like($js, qr/refAttrs = \['href', 'clip-path', 'mask'/,
	'and the href, clip-path and mask attributes');
like($js, qr/thejawnFaceMount\(svg, opts\) \{\n\tif \(!svg\) \{ return null; \}\n\t\/\* Scope this rig/,
	'a mount scopes the rig before the first lookup');
like($js, qr/svg\.innerHTML = newSvg\.innerHTML;\n\tdelete svg\.__thejawnFaceMotion;/,
	'a swap installs fresh markup');
like($js, qr/thejawnFaceCopyPalette\(svg, from\)/,
	'a swap copies the incoming palette, not just the data attributes');
like($js, qr/THEJAWN_PALETTE_VARS/, 'the palette custom properties are named explicitly');

# Both partials still emit the readable ids the template contract and the art
# checker pin; scoping is a runtime concern, not a template edit.
like(read_file("$root/templates/persona/face_semi_realistic.html.ep"), qr/id="thejawn-base"/, "Jawn's semi-realistic rig keeps its readable base id");
like(read_file("$root/templates/persona/face_semi_realistic.html.ep"), qr/id="thejawn-mouth-layer"/, 'and its readable mouth layer id');
like(read_file($character_path), qr/id="thejawn-body-path"/, 'and the data template keeps its vector body id for vector characters');
like(read_file($character_path), qr/id="thejawn-mouth-layer"/, 'and its raster mouth layer id');

# Health draws the stage portrait and the editor portrait from one pre-rendered
# string, and the manager shell adds the companion: that is the collision the
# scoper answers.
my $health = read_file($health_path);
my @faces = ($health =~ /health_guide_room_face|health_guide_face/g);
ok(scalar(@faces) >= 2, 'the Guide mounts more than one persona rig');
like(read_file($manager_path), qr/thejawn_companion/, 'and the desktop companion is another');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 1 unless $node && -x $node;

	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var sandbox = {};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }

function el(tag, attrs) {
	var a = {};
	for (var k in attrs) { if (Object.prototype.hasOwnProperty.call(attrs, k)) { a[k] = String(attrs[k]); } }
	return {
		nodeType: 1, tagName: tag,
		getAttribute: function (n) { return Object.prototype.hasOwnProperty.call(a, n) ? a[n] : null; },
		setAttribute: function (n, v) { a[n] = String(v); },
		hasAttribute: function (n) { return Object.prototype.hasOwnProperty.call(a, n); },
		getAttributeNS: function (ns, n) {
			return (n === 'href' && Object.prototype.hasOwnProperty.call(a, 'xlink:href')) ? a['xlink:href'] : null;
		},
		setAttributeNS: function (ns, n, v) { a['xlink:href'] = String(v); }
	};
}

function rig(tag) {
	var body = el('path', { id: 'thejawn-body-path', d: 'M 0 0 Z' });
	var bodyClip = el('clipPath', { id: 'thejawn-body-clip' });
	var bodyClipUse = el('use', { href: '#thejawn-body-path' });
	var bodyUse = el('use', { id: 'thejawn-body', href: '#thejawn-body-path', 'clip-path': 'url(#thejawn-body-clip)' });
	var lid = el('g', { 'clip-path': 'url(#thejawn-eye-clip-left)' });
	var eyeClip = el('clipPath', { id: 'thejawn-eye-clip-left' });
	var mouth = el('use', { mask: 'url(#thejawn-mouth-mask)', fill: 'url(#thejawn-body-shade)' });
	var external = el('use', { href: '#something-else' });
	var mask = el('mask', { id: 'thejawn-mouth-mask' });
	var shade = el('linearGradient', { id: 'thejawn-body-shade' });
	var all = [body, bodyClip, bodyClipUse, bodyUse, lid, eyeClip, mouth, external, mask, shade];
	return {
		label: tag, attrs: {},
		getAttribute: function (n) { return Object.prototype.hasOwnProperty.call(this.attrs, n) ? this.attrs[n] : null; },
		setAttribute: function (n, v) { this.attrs[n] = String(v); },
		querySelectorAll: function (sel) {
			if (sel === '[id]') { return all.filter(function (e) { return e.getAttribute('id') !== null; }); }
			if (sel === '*') { return all; }
			return [];
		},
		querySelector: function (sel) {
			var m = /^#(.+)$/.exec(sel);
			if (!m) { return null; }
			for (var i = 0; i < all.length; i++) {
				if (all[i].getAttribute('id') === m[1]) { return all[i]; }
			}
			return null;
		},
		parts: { body: body, bodyUse: bodyUse, lid: lid, mouth: mouth, external: external }
	};
}

var one = rig('one');
sandbox.thejawnFaceScope(one);
var t1 = one.__thejawnScope;
check(!!t1, 'the first rig gets a scope token');
check(one.parts.body.getAttribute('id') === 'thejawn-body-path-' + t1,
	'its body path id is suffixed');
check(one.parts.bodyUse.getAttribute('href') === '#thejawn-body-path-' + t1,
	'its <use href> points at the suffixed body path');
check(one.parts.bodyUse.getAttribute('clip-path') === 'url(#thejawn-body-clip-' + t1 + ')',
	'its outfit clip points at the suffixed clip');
check(one.parts.lid.getAttribute('clip-path') === 'url(#thejawn-eye-clip-left-' + t1 + ')',
	'the eyelid clip points at this rig\'s eye clip');
check(one.parts.mouth.getAttribute('mask') === 'url(#thejawn-mouth-mask-' + t1 + ')',
	'the mouth mask is local');
check(one.parts.mouth.getAttribute('fill') === 'url(#thejawn-body-shade-' + t1 + ')',
	'a gradient fill is local too');
check(one.parts.external.getAttribute('href') === '#something-else',
	'a reference this rig does not own is left alone');
check(sandbox.thejawnFaceById(one, 'thejawn-body-path') === one.parts.body,
	'the scoped lookup finds the body path');
check(sandbox.thejawnFaceLogicalId(one, one.parts.body) === 'thejawn-body-path',
	'and can read the readable id back');

sandbox.thejawnFaceScope(one);
check(one.parts.body.getAttribute('id') === 'thejawn-body-path-' + t1,
	're-scoping the same rig does not append the suffix twice');

var two = rig('two');
sandbox.thejawnFaceScope(two);
check(two.__thejawnScope && two.__thejawnScope !== t1, 'a second rig gets its own token');
check(two.parts.body.getAttribute('id') !== one.parts.body.getAttribute('id'),
	'so the two body paths no longer collide');
check(two.parts.bodyUse.getAttribute('href') === '#' + two.parts.body.getAttribute('id'),
	'and the second rig points at its own body');

/* a swap installs plain template ids; the install re-scopes them under the
   same token so references stay consistent */
one.parts.body.setAttribute('id', 'thejawn-body-path');
one.parts.bodyUse.setAttribute('href', '#thejawn-body-path');
one.parts.lid.setAttribute('clip-path', 'url(#thejawn-eye-clip-left)');
sandbox.thejawnFaceScope(one);
check(one.parts.body.getAttribute('id') === 'thejawn-body-path-' + t1,
	'fresh markup is scoped again on install');
check(one.parts.bodyUse.getAttribute('href') === '#thejawn-body-path-' + t1,
	'and its reference is rewritten to the scoped id');

if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$js_path" 2>&1`;
	is($? >> 8, 0, 'the rig scoper keeps every reference inside its own rig')
		or diag($out);
}

done_testing();
