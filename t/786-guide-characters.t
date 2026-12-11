# tests-for: lib/JawnOS/Domain/GuideCharacters.pm lib/JawnOS/Domain/Characters/froggoli.json lib/JawnOS/Domain/Characters/shrobbes.json lib/JawnOS/Domain/Characters/pillow.json lib/JawnOS/Domain/Characters/president.json lib/JawnOS/Domain/Characters/sun.json lib/JawnOS/Domain/Characters/strawbeery.json templates/persona/character.html.ep templates/persona/face.html.ep templates/apps/health.html.ep templates/manager.html.ep public/js/manager/persona_face.js public/js/manager/persona_editor.js public/js/manager/thejawn_companion.js public/js/manager/health.js lib/JawnOS/Controller/manager_health_app.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_apps.pl scripts/guide_character_check.pl docs/guide-characters.md
# covers:    The Guide's cast: Jawn plus the six make-believe characters. Every
#            data file renders on the one rig persona_face.js animates (body,
#            mouth, eyes, arms, an outfit); the loader registers the cast and
#            falls back to Jawn for a missing or broken file; Health's Guide pill
#            offers the picker and the controller saves the house-wide choice and
#            returns the rendered rig for a no-reload swap; the desktop companion
#            wears the same character. The art itself is claimed here too, so a
#            character that cannot draw fails the suite instead of disappearing.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::Template;
use JawnOSTest;

require JawnOS::Domain::Loader;
require JawnOS::Domain::GuideCharacters;

my $root = JawnOSTest::root();
my @cast = qw(froggoli shrobbes pillow president sun strawbeery);

# --- the cast and the fallback ----------------------------------------------
my $list = subs::guide_characters_list();
is(ref $list, 'ARRAY', 'the loader answers a cast list');
is(scalar @{$list}, scalar(@cast) + 1, 'Jawn plus the six make-believe characters');
is_deeply([ map { $_->{id} } @{$list} ], [ 'jawn', @cast ], 'the picker order is fixed');
is(subs::guide_character_normalize('jawn'), 'jawn', 'Jawn is the default');
is(subs::guide_character_normalize('nobody'), 'jawn', 'an unknown id falls back to Jawn');
is(subs::guide_character_normalize(undef), 'jawn', 'an empty setting falls back to Jawn');
is(subs::guide_character_name('sun'), 'Mr. Sun', 'the display name is the character name');
is(subs::guide_character_partial('jawn'), 'persona/face', 'Jawn keeps the hand-written rig');
is(subs::guide_character_data('jawn'), undef, 'Jawn carries no character data');

# --- every data file draws on the contract -----------------------------------
my $template = read_file("$root/templates/persona/character.html.ep");
ok(length $template, 'the character template exists');

my @rig = (
	'id="thejawn-rig"', 'id="thejawn-body"', 'id="thejawn-mouth"',
	'id="thejawn-mouth-rim"', 'id="thejawn-eyes"', 'id="thejawn-sclera-left"',
	'id="thejawn-sclera-right"', 'id="thejawn-pupil-dot-left"',
	'id="thejawn-pupil-dot-right"', 'id="thejawn-lid-left"', 'id="thejawn-lid-right"',
	'id="thejawn-brow-left"', 'id="thejawn-brow-right"', 'id="thejawn-outfit"',
	'id="thejawn-accessories"', 'id="thejawn-arms"', 'id="thejawn-arm-left"',
	'id="thejawn-arm-right"',
);

for my $id (@cast) {
	my $file = "$root/lib/JawnOS/Domain/Characters/$id.json";
	ok(-f $file, "$id has a data file");
	my $data = subs::guide_character_data($id);
	is(ref $data, 'HASH', "$id loads");
	next unless ref $data eq 'HASH';

	is($data->{id}, $id, "$id names itself");
	ok(length($data->{name} || ''), "$id has a display name");
	like($data->{body_path} || '', qr/\A\s*M\b/, "$id body is a path");
	like($data->{body_path} || '', qr/Z\s*\z/, "$id body path closes");
	ok(ref $data->{clothes} eq 'HASH' && length($data->{clothes}{plain} || ''),
		"$id is wearing clothes");
	is(ref $data->{palette}, 'HASH', "$id has a palette");
	ok(length($data->{palette}{body} || ''), "$id has a body colour");
	is(subs::guide_character_partial($id), 'persona/character', "$id renders from the data template");
	is(subs::guide_character_normalize($id), $id, "$id survives normalisation");

	my $svg = eval {
		Mojo::Template->new(vars => 1, auto_escape => 1)->render($template, { character => $data });
	};
	is($@, '', "$id renders without dying") or next;
	for my $need (@rig) {
		like($svg, qr/\Q$need\E/, "$id rig keeps $need");
	}
	like($svg, qr/data-character="\Q$id\E"/, "$id is named on the rig");
	my $default = $data->{default_outfit} || 'plain';
	like($svg, qr/data-outfit="\Q$default\E"/, "the $id default outfit is drawn");
	like($svg, qr/data-outfits="[^"]*\b\Q$default\E\b/, "$id lists its outfits for the day rotation");
	like($svg, qr/data-default-outfit="\Q$default\E"/, "$id tells the host its default outfit");
}

# --- Jawn's own rig identifies itself ----------------------------------------
my $face = read_file("$root/templates/persona/face.html.ep");
like($face, qr/data-character="jawn"/, 'the original rig is marked as Jawn');
like($face, qr/data-default-outfit="doctor"/, 'and keeps its doctor default');

# --- Health's Guide pill -----------------------------------------------------
my $health = read_file("$root/templates/apps/health.html.ep");
like($health, qr/id="health_guide_character"/, 'the Guide pill offers a character picker');
like($health, qr/guide_face_html/, 'the two faces render the chosen character');
like($health, qr/include 'persona\/face'/, 'the face partial stays the fallback');
like($health, qr/health_guide_room_face/, 'the room face is still on the stage');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
like($controller, qr/sub _health_guide_character\b/, 'the controller reads the choice');
like($controller, qr/op eq 'guide_character'/, 'and saves it through the wellness route');
like($controller, qr/guide_face_html/, 'the page carries the rendered rig');
like($controller, qr/setting => 'guide_character'[^\n]*device => 'all'/, 'the choice is house-wide');

my $health_js = read_file("$root/public/js/manager/health.js");
like($health_js, qr/#health_guide_character/, 'the picker has its change handler');
like($health_js, qr/op: 'guide_character'/, 'the handler posts the choice');
like($health_js, qr/r\.html/, 'the reply supplies the rendered rig');
like($health_js, qr/thejawnCompanionMountFace/, 'the desktop companion is re-mounted after a swap');

my $manager = read_file("$root/templates/manager.html.ep");
like($manager, qr/companion_part/, 'the companion resolves the chosen partial');
like($manager, qr/include \$companion_part/, 'and renders that character');

# --- the shared animation engine learns the cast -----------------------------
my $face_js = read_file("$root/public/js/manager/persona_face.js");
like($face_js, qr/^function thejawnFaceOutfitFor/m, 'the outfit helper is top-level');
like($face_js, qr/data-outfits/, 'a character rotates its own outfit list');
like($face_js, qr/data-default-outfit/, 'and has a fixed fallback');
like($face_js, qr/if \(!opts\.outfit\)/, 'a mount always dresses the rig');

my $editor = read_file("$root/public/js/manager/persona_editor.js");
like($editor, qr/data-character/, 'the Guide faces read their character');
like($editor, qr/thejawnFaceOutfitFor/, 'and use the shared outfit helper');

my $companion = read_file("$root/public/js/manager/thejawn_companion.js");
like($companion, qr/data-character/, 'the desktop companion reads its character');
like($companion, qr/thejawnFaceOutfitFor/, 'and uses the shared outfit helper');

# --- the help and the authoring tools ---------------------------------------
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Guide character chooses the avatar/, 'the Health topic names the picker');
like($help, qr/\bFroggoli\b/, 'and the cast');
like($help, qr/\bStrawbeery\b/, 'including the last of them');
ok(-f "$root/docs/guide-characters.md", 'the authoring guide is committed');
ok(-f "$root/scripts/guide_character_check.pl", 'the art check script is committed');

# --- the scripts parse -------------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 3 unless $node && -x $node;
	for my $path (qw(public/js/manager/persona_face.js
		public/js/manager/persona_editor.js
		public/js/manager/thejawn_companion.js)) {
		my $out = `$node --check "$root/$path" 2>&1`;
		is($? >> 8, 0, "$path parses") or diag($out);
	}
}

done_testing();
