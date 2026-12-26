# tests-for: lib/JawnOS/Domain/GuideCharacters.pm lib/JawnOS/Domain/TheJawn.pm lib/JawnOS/Domain/Characters/froggoli.json lib/JawnOS/Domain/Characters/shrobbes.json lib/JawnOS/Domain/Characters/pillow.json lib/JawnOS/Domain/Characters/president.json lib/JawnOS/Domain/Characters/sun.json lib/JawnOS/Domain/Characters/strawbeery.json lib/JawnOS/Domain/Characters/leonard.json lib/JawnOS/Domain/Characters/appetite_advocate.json lib/JawnOS/Domain/Characters/alien.json lib/JawnOS/Domain/Characters/canary.json lib/JawnOS/Domain/Characters/squirrelly.json lib/JawnOS/Domain/Characters/madam_withdrawal.json lib/JawnOS/Domain/Characters/doctor.json lib/JawnOS/Domain/Characters/scarapy.json lib/JawnOS/Domain/Characters/lilys_boyfriend.json lib/JawnOS/Domain/Characters/disoriented_cat.json lib/JawnOS/Domain/Characters/semi-realistic/strawbeery.json public/images/characters/strawbeery/semi-realistic/base.png public/images/characters/strawbeery/semi-realistic/sundress.png public/images/characters/strawbeery/semi-realistic/festival.png public/images/characters/strawbeery/semi-realistic/mouth-open.png public/images/characters/strawbeery/semi-realistic/iris-left.png public/images/characters/strawbeery/semi-realistic/iris-right.png public/images/characters/strawbeery/semi-realistic/lid-left.png public/images/characters/strawbeery/semi-realistic/lid-right.png templates/persona/character.html.ep templates/persona/face.html.ep templates/apps/health.html.ep templates/manager.html.ep public/js/manager/persona_face.js public/js/manager/persona_editor.js public/js/manager/thejawn_companion.js public/js/manager/health.js lib/JawnOS/Controller/manager_health_app.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Desk.pm perl/help/topics_apps.pl scripts/guide_character_check.pl docs/guide-characters.md templates/persona/face_semi_realistic.html.ep lib/JawnOS/Domain/Characters/semi-realistic/froggoli.json lib/JawnOS/Domain/Characters/semi-realistic/shrobbes.json lib/JawnOS/Domain/Characters/semi-realistic/pillow.json lib/JawnOS/Domain/Characters/semi-realistic/president.json lib/JawnOS/Domain/Characters/semi-realistic/sun.json lib/JawnOS/Domain/Characters/semi-realistic/leonard.json lib/JawnOS/Domain/Characters/semi-realistic/appetite_advocate.json lib/JawnOS/Domain/Characters/semi-realistic/alien.json lib/JawnOS/Domain/Characters/semi-realistic/canary.json lib/JawnOS/Domain/Characters/semi-realistic/squirrelly.json lib/JawnOS/Domain/Characters/semi-realistic/madam_withdrawal.json lib/JawnOS/Domain/Characters/semi-realistic/doctor.json lib/JawnOS/Domain/Characters/semi-realistic/scarapy.json lib/JawnOS/Domain/Characters/semi-realistic/lilys_boyfriend.json lib/JawnOS/Domain/Characters/semi-realistic/disoriented_cat.json lib/JawnOS/Domain/Characters/realistic/strawbeery.json
# covers:    The Guide's cast: Jawn plus the sixteen make-believe characters. Every
#            data file renders on the one rig persona_face.js animates (body,
#            mouth, eyes, arms, an outfit); the loader registers the cast and
#            falls back to Jawn for a missing or broken file; Health's Guide pill
#            offers the picker and the controller saves the house-wide choice and
#            returns the rendered rig for a no-reload swap; the desktop companion
#            wears the same character. The art itself is claimed here too, so a
#            character that cannot draw fails the suite instead of disappearing.
#            The refined cast also carries its own secondary motion - a tongue,
#            tails, hair, rays, a tie - pinned here by role and by the engine's
#            deterministic pulse/sway helpers.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file write_file);
use JSON::PP ();
use Mojo::Template;
use File::Temp qw(tempfile);
use JawnOSTest;

require JawnOS::Domain::Loader;
require JawnOS::Domain::GuideCharacters;
require JawnOS::Domain::TheJawn;

my $root = JawnOSTest::root();
my @cast = qw(froggoli shrobbes pillow president sun strawbeery leonard appetite_advocate alien canary squirrelly madam_withdrawal doctor scarapy lilys_boyfriend disoriented_cat);

# --- the cast and the fallback ----------------------------------------------
my $list = subs::guide_characters_list();
is(ref $list, 'ARRAY', 'the loader answers a cast list');
is(scalar @{$list}, scalar(@cast) + 2, 'Jawn plus the sixteen make-believe characters and Shuffle');
is_deeply([ map { $_->{id} } @{$list} ], [ 'jawn', @cast, 'shuffle' ], 'the picker order is fixed, Shuffle last');
is(subs::guide_character_normalize('shuffle'), 'shuffle', 'Shuffle survives normalisation as itself');
my $shuffle_id = subs::guide_character_shuffle_id();
ok((grep { $_ eq $shuffle_id } map { $_->{id} } @{$list}), 'Shuffle resolves into the cast');
is(subs::guide_character_name('shuffle'), subs::guide_character_name($shuffle_id), 'Shuffle speaks under this slot\'s character name');
is(subs::guide_character_partial('shuffle'), subs::guide_character_partial($shuffle_id), 'Shuffle draws this slot\'s character');
is(subs::guide_character_shuffle_minutes_normalize('bogus'), 720, 'an unknown shuffle cadence falls back to twelve hours');
is(subs::guide_character_shuffle_minutes_normalize('5'), 5, 'five minutes is a shuffle cadence');
is(subs::guide_character_shuffle_minutes_normalize('1440'), 1440, 'a day is a shuffle cadence');
my $mins_list = subs::guide_character_shuffle_minutes_list();
is($mins_list->[0]{id}, 5, 'shuffle cadences start at five minutes');
is($mins_list->[-1]{id}, 1440, 'and run to twenty-four hours');
ok((grep { $_->{id} == 720 } @{$mins_list}), 'twelve hours is among them');
ok((grep { $_ eq subs::guide_character_shuffle_id(5) } map { $_->{id} } @{$list}), 'a five-minute shuffle resolves into the cast');

# --- the character-change transition and relocation switch ------------------
is(subs::guide_character_transition_normalize('bogus'), 'shuffle', 'an unknown transition falls back to shuffle');
is(subs::guide_character_transition_normalize(' None '), 'none', 'None is a transition choice');
is(subs::guide_character_transition_normalize('door'), 'door', 'a named transition is accepted');
my $transitions = subs::guide_character_transitions_list();
is_deeply([ map { $_->{id} } @{$transitions} ],
	[ qw(shuffle none poof door shrink features twirl bubbles transporter) ],
	'the transition picker offers Shuffle, None and the seven effects');
is(subs::guide_character_transition(), 'shuffle', 'outside the manager the transition defaults to shuffle');
is(subs::guide_character_transition_for_slot(0), 'poof', 'slot zero rotates to the first effect');
is(subs::guide_character_transition_for_slot(7), 'poof', 'the rotation wraps after seven effects');
is(subs::guide_character_transition_effect(3, 'shuffle'), 'features', 'Shuffle resolves by slot');
is(subs::guide_character_transition_effect(3, 'none'), 'none', 'None means no theatre');
is(subs::guide_character_transition_effect(3, 'twirl'), 'twirl', 'a named effect plays every time');
is(subs::guide_character_relocate_transition_normalize('on'), 1, 'the relocation switch accepts on');
is(subs::guide_character_relocate_transition_normalize('off'), 0, 'and off');
is(subs::guide_character_relocate_transition(), 0, 'outside the manager the relocation switch defaults to off');
{
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		my $setting = $opts->{'setting'} || '';
		return 'door' if $setting eq 'guide_character_transition' && ($opts->{'device'} || '') eq 'all';
		return 'on' if $setting eq 'guide_character_relocate_transition' && ($opts->{'device'} || '') eq 'all';
		return undef;
	};
	is(subs::guide_character_transition(), 'door', 'the house transition row is read');
	is(subs::guide_character_relocate_transition(), 1, 'the house relocation switch is read');
}

my $shuffle_data = subs::guide_character_data('shuffle');
is($shuffle_id eq 'jawn' ? undef : ($shuffle_data || {})->{id}, $shuffle_id eq 'jawn' ? undef : $shuffle_id,
	'Shuffle loads this slot\'s art (or Jawn\'s own rig)');
is(subs::guide_character_normalize('jawn'), 'jawn', 'Jawn is the default');
is(subs::guide_character_normalize('nobody'), 'jawn', 'an unknown id falls back to Jawn');
is(subs::guide_character_normalize(undef), 'jawn', 'an empty setting falls back to Jawn');
is(subs::guide_character_name('sun'), 'Mr. Sun', 'the display name is the character name');
is(subs::guide_character_partial('jawn'), 'persona/face', 'Jawn keeps the hand-written rig');
is(subs::guide_character_data('jawn'), undef, 'Jawn carries no character data');

# --- the character style switch ----------------------------------------------
is(subs::guide_character_style_normalize('bogus'), 'cartoon', 'an unknown character style falls back to cartoon');
is(subs::guide_character_style_normalize(' Semi-Realistic '), 'semi-realistic', 'the semi-realistic style is accepted');
is(subs::guide_character_style_normalize(undef), 'cartoon', 'no style setting means cartoon');
is(subs::guide_character_style('semi-realistic'), 'semi-realistic', 'an explicit style wins');
is(subs::guide_character_style(), 'cartoon', 'outside the manager the style defaults to cartoon');
my $styles = subs::guide_character_styles_list();
is_deeply([ map { $_->{id} } @{$styles} ], [ 'cartoon', 'semi-realistic', 'realistic' ], 'the style picker lists cartoon, semi-realistic and realistic');
is($styles->[1]{name}, 'Semi-realistic', 'with its display name');
is($styles->[2]{name}, 'Realistic', 'and the realistic tier has its name');
is(subs::guide_character_partial('froggoli', 'semi-realistic'), 'persona/character', 'every cast character renders through the data template in either style');
is(subs::guide_character_style_effective('froggoli', 'semi-realistic'), 'semi-realistic', 'a character with semi-realistic painting wears it in that style');
is(subs::guide_character_data('froggoli', 'semi-realistic')->{id}, 'froggoli', 'and its cartoon data still loads under the semi-realistic style');
is(subs::guide_character_partial('jawn', 'semi-realistic'), 'persona/face_semi_realistic', 'Jawn wears his semi-realistic raster template in that style');
is(subs::guide_character_style_effective('jawn', 'semi-realistic'), 'semi-realistic', 'and reports the semi-realistic style effective for him');
is(subs::guide_character_has_semi('jawn'), 1, 'Jawn has semi-realistic art (the raster face), so the style picker shows for him');
is(subs::guide_character_has_semi('froggoli'), 1, 'Froggoli has a semi-realistic painting, so the picker shows for him');
is(subs::guide_character_has_semi('strawbeery'), 1, 'Strawbeery has semi-realistic art, so the picker shows for her');
is(subs::guide_character_has_realistic('strawbeery'), 1, 'and realistic art, so the realistic option shows for her');
is(subs::guide_character_has_realistic('froggoli'), 0, 'Froggoli has no realistic painting, so that option hides for him');
is(subs::guide_character_has_realistic('jawn'), 0, 'and neither does Jawn');
is(subs::guide_character_style_effective('froggoli', 'realistic'), 'semi-realistic', 'a character without realistic art falls back to its semi-realistic painting');
is(subs::guide_character_style_effective('strawbeery', 'realistic'), 'realistic', 'Strawbeery wears her realistic painting in that style');
is(subs::guide_character_style_effective('jawn', 'realistic'), 'semi-realistic', 'Jawn falls back to his raster face for realistic');
{
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		return (($opts->{'setting'} || '') eq 'guide_character_style' && ($opts->{'device'} || '') eq 'all') ? 'semi-realistic' : undef;
	};
	is(subs::guide_character_style(), 'semi-realistic', 'the house-wide style row is read');
	is(subs::guide_character_style_effective('froggoli'), 'semi-realistic', 'and a character with that art reports semi-realistic');
}
{
	my $dir = "$root/lib/JawnOS/Domain/Characters/semi-realistic";
	my $art = subs::guide_character_data('sun', 'cartoon');
	my $styled = { %$art, style => 'raster', default_outfit => 'luau', semi_realistic_marker => 1 };
	# Sun ships a real semi-realistic painting now: back it up, mark it,
	# and put the real file back (unlinking would delete the shipment).
	my $sun_path = "$dir/sun.json";
	my $sun_backup = -f $sun_path ? read_file($sun_path) : undef;
	write_file($sun_path, JSON::PP->new->utf8->canonical->encode($styled));
	is(subs::guide_character_style_effective('sun', 'semi-realistic'), 'semi-realistic', 'a semi-realistic art file is worn when it exists');
	is(subs::guide_character_data('sun', 'semi-realistic')->{semi_realistic_marker}, 1, 'the styled art data is read for that style');
	is(subs::guide_character_data('sun', 'cartoon')->{semi_realistic_marker}, undef, 'while the cartoon style keeps its own art');
	if (defined $sun_backup) { write_file($sun_path, $sun_backup); } else { unlink $sun_path; }
}

# --- Strawbeery's three tiers: vector cartoon, painted semi, realistic ------
is(subs::guide_character_style_effective('strawbeery', 'semi-realistic'), 'semi-realistic', 'Strawbeery wears her semi-realistic paintings');
is(subs::guide_character_style_effective('strawbeery', 'cartoon'), 'cartoon', 'and her cartoon paintings in the cartoon style');
my $semi_sb = subs::guide_character_data('strawbeery', 'semi-realistic');
is(ref $semi_sb, 'HASH', 'her semi-realistic art file loads');
is($semi_sb->{id}, 'strawbeery', 'under the same character id');
like($semi_sb->{decor} // '', qr{/images/characters/strawbeery/base\.png}, 'with the painted semi-realistic base layer');
for my $outfit (qw(sundress festival)) {
	like($semi_sb->{clothes}{$outfit} // '', qr{/images/characters/strawbeery/\Q$outfit\E\.png}, "and the semi-realistic $outfit layer");
}
like($semi_sb->{face}{eyes}{left}{iris} // '', qr{/images/characters/strawbeery/iris-left\.png}, 'its own iris layer');
like($semi_sb->{face}{eyes}{right}{lid} // '', qr{data-lid-travel="[0-9.]+"[^>]*characters/strawbeery/lid-right\.png}, 'its own lid layer');
like($semi_sb->{face}{mouth}{layer} // '', qr{/images/characters/strawbeery/mouth-open\.png}, 'and its own open-mouth layer');
is($semi_sb->{face}{mouth}{cy} + 0, 92.5, 'its mouth lens centre sits on the painted mouth (measured against the base painting)');
my $real_sb = subs::guide_character_data('strawbeery', 'realistic');
is(ref $real_sb, 'HASH', 'her realistic art file loads');
like($real_sb->{decor} // '', qr{/images/characters/strawbeery/semi-realistic/base\.png}, 'with the realistic base layer');
for my $outfit (qw(sundress festival)) {
	like($real_sb->{clothes}{$outfit} // '', qr{/images/characters/strawbeery/semi-realistic/\Q$outfit\E\.png}, "and the realistic $outfit layer");
}
like($real_sb->{face}{eyes}{left}{iris} // '', qr{/images/characters/strawbeery/semi-realistic/iris-left\.png}, 'its own iris layer');
like($real_sb->{face}{eyes}{right}{lid} // '', qr{data-lid-travel="[0-9.]+"[^>]*semi-realistic/lid-right\.png}, 'its own lid layer');
like($real_sb->{face}{mouth}{layer} // '', qr{/images/characters/strawbeery/semi-realistic/mouth-open\.png}, 'and its own open-mouth layer');
is($real_sb->{face}{mouth}{cy} + 0, 83.17, 'its mouth lens centre sits on the painted mouth (measured against the base painting)');
unlike(join(' ', map { ref $_ ? '' : ($_ // '') } values %{$real_sb->{clothes}}, $real_sb->{decor} // '', $real_sb->{face}{mouth}{layer} // ''), qr{strawbeery/(?![^']*semi-realistic)},
	'the realistic data points at no cartoon layer');
my $sb_cartoon = subs::guide_character_data('strawbeery', 'cartoon');
like($sb_cartoon->{body_path} || '', qr/\A\s*M\b/, 'her cartoon is the restored vector rig, like the rest of the cast');

# --- Jawn: vector cartoon face, raster semi-realistic face -------------------
ok(-f "$root/templates/persona/face_semi_realistic.html.ep", 'Jawn semi-realistic template ships');
my $semi_face = read_file("$root/templates/persona/face_semi_realistic.html.ep");
like($semi_face, qr{/images/characters/jawn/base\.png}, "Jawn's semi-realistic rig paints his raster base layers");
is_deeply(subs::guide_character_frame_inset('jawn', 'semi-realistic'),
	{ left => 0.0550, top => 0.0167, right => 0.0233, bottom => 0.0208 },
	"Jawn's semi-realistic frame inset is his raster padding");
is_deeply(subs::guide_character_frame_inset('jawn', 'cartoon'),
	{ left => 0.0900, top => 0.0167, right => 0.0900, bottom => 0.0167 },
	"Jawn's cartoon frame inset is his vector body padding");

# --- frame_inset: the transparent padding the companions clamp by ----------
for my $row (@{ subs::guide_characters_list() }) {
	my $id = $row->{id};
	next if $id eq 'jawn';
	my $inset = subs::guide_character_frame_inset($id, 'cartoon');
	ok($inset && $inset->{left} >= 0 && $inset->{left} <= 0.5
		&& $inset->{top} >= 0 && $inset->{bottom} <= 0.5
		&& $inset->{right} >= 0 && $inset->{right} <= 0.5,
		"$id carries a usable frame inset");
}
my $jawn_inset = subs::guide_character_frame_inset('jawn');
ok($jawn_inset && $jawn_inset->{left} > 0.07 && $jawn_inset->{left} < 0.11,
	'Jawn (no data file) still reports his measured cartoon padding');
my $semi_inset = subs::guide_character_frame_inset('strawbeery', 'semi-realistic');
ok($semi_inset->{left} > 0.2, 'semi-realistic Strawbeery is a narrow figure in her rig (the edge gap)');
ok(subs::guide_character_frame_inset('froggoli', 'semi-realistic')->{left} != subs::guide_character_frame_inset('froggoli', 'cartoon')->{left},
	'Froggoli carries distinct padding per style (vector cartoon vs painted semi-realistic)');
SKIP: {
	skip 'ImageMagick identify not available to re-measure the paintings', 1
		unless system('command -v identify >/dev/null 2>&1') == 0;
	# Re-measure Strawbeery's semi-realistic layers: the union alpha bbox of
	# decor + clothes, in rig fractions, must match the data row.
	my ($l, $t, $r, $b) = (1, 1, 0, 0);
	for my $markup ($semi_sb->{decor}, values %{ $semi_sb->{clothes} }) {
		next unless $markup =~ m{href='([^']+)' x='([\d.]+)' y='([\d.]+)' width='([\d.]+)' height='([\d.]+)'};
		my ($href, $x, $y, $w, $h) = ($1, $2, $3, $4, $5);
		my $path = $root . '/public' . $href . '[0]';
		my $trim = '';
		if (open my $identify, '-|', 'identify', '-format', '%w %h %@', $path) {
			local $/;
			$trim = <$identify> // '';
			close $identify;
		}
		next unless $trim =~ /(\d+) (\d+) (\d+)x(\d+)\+(\d+)\+(\d+)/;
		my ($pw, $ph, $bw, $bh, $ox, $oy) = ($1, $2, $3, $4, $5, $6);
		$l = ($x + $ox / $pw * $w) / 200 if ($x + $ox / $pw * $w) / 200 < $l;
		$t = ($y + $oy / $ph * $h) / 240 if ($y + $oy / $ph * $h) / 240 < $t;
		$r = ($x + ($ox + $bw) / $pw * $w) / 200 if ($x + ($ox + $bw) / $pw * $w) / 200 > $r;
		$b = ($y + ($oy + $bh) / $ph * $h) / 240 if ($y + ($oy + $bh) / $ph * $h) / 240 > $b;
	}
	ok(abs($l - $semi_inset->{left}) < 0.01 && abs($t - $semi_inset->{top}) < 0.01
		&& abs((1 - $r) - $semi_inset->{right}) < 0.01 && abs((1 - $b) - $semi_inset->{bottom}) < 0.01,
		'strawbeery semi-realistic frame inset matches her painted layers')
		or diag("measured l=$l t=$t r=" . (1 - $r) . " b=" . (1 - $b));
}
my $semi_tpl = read_file("$root/templates/persona/character.html.ep");
my $semi_html = eval {
	Mojo::Template->new(vars => 1, auto_escape => 1)->render($semi_tpl, { character => $real_sb });
};
is($@, '', 'the semi-realistic data renders through the character template') or diag($@);
like($semi_html // '', qr/data-character="strawbeery"/, 'the rendered realistic rig names Strawbeery');
like($semi_html // '', qr/semi-realistic\/base\.png/, 'and draws her realistic base');
like($semi_html // '', qr/data-gaze-range="[0-9.]+ [0-9.]+"/, 'with a raster gaze range');
like($semi_html // '', qr/data-mouth-sx="[0-9.]+"/, 'and the measured mouth lens');

# --- every data file draws on the contract -----------------------------------
my $template = read_file("$root/templates/persona/character.html.ep");
ok(length $template, 'the character template exists');

my %signature = (
	froggoli          => 'tongue',
	shrobbes          => 'tail',
	pillow            => 'tail',
	president         => 'tie',
	sun               => 'rays',
	strawbeery        => 'hair',
	leonard           => 'tail',
	appetite_advocate => 'tail',
	alien             => 'antenna',
	canary            => 'crest',
	squirrelly        => 'tail',
	madam_withdrawal  => 'tongue',
	doctor            => 'leaves',
	scarapy           => 'tongue',
	lilys_boyfriend   => 'sprout',
	disoriented_cat   => 'swirl',
);

like($template, qr/decor_back/, 'the template paints parts behind the body');
like($template, qr/decor_front/, 'and a part over the mouth');

my @rig = (
	'id="thejawn-rig"', 'id="thejawn-body"', 'id="thejawn-mouth"',
	'id="thejawn-mouth-rim"', 'id="thejawn-mouth-fill"', 'id="thejawn-mouth-fill-clip"',
	'id="thejawn-eyes"', 'id="thejawn-sclera-left"',
	'id="thejawn-sclera-right"', 'id="thejawn-pupil-dot-left"',
	'id="thejawn-pupil-dot-right"', 'id="thejawn-lid-left"', 'id="thejawn-lid-right"',
	'id="thejawn-brow-left"', 'id="thejawn-brow-right"', 'id="thejawn-outfit"',
	'id="thejawn-accessories"', 'id="thejawn-arms"', 'id="thejawn-arm-left"',
	'id="thejawn-arm-right"',
);
my @raster_rig = (
	'id="thejawn-rig"', 'id="thejawn-mouth"', 'id="thejawn-mouth-fill-clip"',
	'id="thejawn-mouth-layer"', 'id="thejawn-eyes"', 'id="thejawn-eye-left"',
	'id="thejawn-eye-right"', 'id="thejawn-pupil-left"', 'id="thejawn-pupil-right"',
	'id="thejawn-lid-left"', 'id="thejawn-lid-right"',
	'id="thejawn-outfit"', 'id="thejawn-accessories"', 'data-style="raster"',
);
my @raster_arm_rig = map { $_ eq 'id="thejawn-accessories"' ? ('id="thejawn-accessories"', 'id="thejawn-arms"', 'id="thejawn-arm-left"', 'id="thejawn-arm-right"') : $_ } @raster_rig;

for my $id (@cast) {
	my $file = "$root/lib/JawnOS/Domain/Characters/$id.json";
	ok(-f $file, "$id has a data file");
	my $data = subs::guide_character_data($id);
	is(ref $data, 'HASH', "$id loads");
	next unless ref $data eq 'HASH';

	is($data->{id}, $id, "$id names itself");
	ok(length($data->{name} || ''), "$id has a display name");
	my $raster = (($data->{style} || '') eq 'raster') ? 1 : 0;
	if (!$raster) {
		like($data->{body_path} || '', qr/\A\s*M\b/, "$id body is a path");
		like($data->{body_path} || '', qr/Z\s*\z/, "$id body path closes");
	}
	ok(ref $data->{clothes} eq 'HASH' && length($data->{clothes}{plain} || ''),
		"$id is wearing clothes");
	my @wardrobe = sort keys %{$data->{clothes}};
	cmp_ok(scalar @wardrobe, '>=', 3, "$id has a plain outfit and two more for the daily rotation");
	my @props = sort keys %{$data->{accessories}};
	cmp_ok(scalar @props, '>=', 1, "$id has an accessory for the daily rotation");
	is(ref $data->{palette}, 'HASH', "$id has a palette");
	ok(length($data->{palette}{body} || ''), "$id has a body colour");
	is(subs::guide_character_partial($id), 'persona/character', "$id renders from the data template");
	is(subs::guide_character_normalize($id), $id, "$id survives normalisation");

	my $svg = eval {
		Mojo::Template->new(vars => 1, auto_escape => 1)->render($template, { character => $data });
	};
	is($@, '', "$id renders without dying") or next;
	my $raster_arms = $raster && ref $data->{arms} eq 'HASH'
		&& grep { ref $data->{arms}{$_} eq 'HASH' && ($data->{arms}{$_}{art} || '') =~ /\S/ } qw(left right);
	for my $need ($raster ? ($raster_arms ? @raster_arm_rig : @raster_rig) : @rig) {
		like($svg, qr/\Q$need\E/, "$id rig keeps $need");
	}
	like($svg, qr/data-character="\Q$id\E"/, "$id is named on the rig");
	my $default = $data->{default_outfit} || 'plain';
	like($svg, qr/data-outfit="\Q$default\E"/, "the $id default outfit is drawn");
	like($svg, qr/data-outfits="[^"]*\b\Q$default\E\b/, "$id lists its outfits for the day rotation");
	like($svg, qr/data-default-outfit="\Q$default\E"/, "$id tells the host its default outfit");
	like($svg, qr/data-accessories="[^"]*\Q$props[0]\E/, "$id lists its accessory for the daily rotation");
	like($svg, qr/data-accessory="\Q$props[0]\E"/, "$id draws its accessory");
	like($svg, qr/data-motion=/, "$id carries secondary motion") unless $raster;
	like($svg, qr/data-motion=["']\Q$signature{$id}\E["']/, "$id has its signature motion ($signature{$id})") unless $raster;
	my %mouth_style = (
		froggoli => 'dark', sun => 'dark', alien => 'dark',
		canary => 'dark', madam_withdrawal => 'dark',
		doctor => 'dark', scarapy => 'dark', lilys_boyfriend => 'dark',
		disoriented_cat => 'dark',
		shrobbes => 'teeth', pillow => 'teeth', president => 'teeth',
		strawbeery => 'teeth', appetite_advocate => 'teeth', leonard => 'dark',
		squirrelly => 'teeth',
	);
	if ($raster) {
		like($svg, qr/data-mouth-sx="[0-9.]+"[\s\S]*data-mouth-sy="[0-9.]+"/, "$id anchors its painted mouth lens");
		like($data->{face}{mouth}{layer} || '', qr/<image\b/, "$id supplies a painted mouth interior layer");
		# The lens centre must sit on the open-mouth layer's centre: the layer
		# was cut from the open-mouth edit of the base painting, so a cy that
		# drifts from the layer box opens the mouth off the painted mouth.
		my $mlayer = $data->{face}{mouth}{layer} || '';
		if ($mlayer =~ /x=["']([0-9.]+)["']\s+y=["']([0-9.]+)["']\s+width=["']([0-9.]+)["']\s+height=["']([0-9.]+)["']/) {
			my ($mx, $my, $mw, $mh) = ($1, $2, $3, $4);
			ok(abs(($mx + $mw / 2) - ($data->{face}{mouth}{cx} || -999)) < 0.6
				&& abs(($my + $mh / 2) - ($data->{face}{mouth}{cy} || -999)) < 0.6,
				"${id}'s mouth lens centre matches its open-mouth layer centre");
		}
		# Measured against the closed mouth painted in base.png (rest and
		# yawn stills through guide_character_check.pl): pin the centres
		# that had drifted off the painting.
		my %measured_cy = (
			leonard => 79, madam_withdrawal => 86.5, scarapy => 102.3,
			appetite_advocate => 107.33, disoriented_cat => 110,
			president => 99.33, pillow => 101,
		);
		is($data->{face}{mouth}{cy} + 0, $measured_cy{$id}, "${id}'s mouth sits on its painted mouth")
			if exists $measured_cy{$id};
	}
	else {
		is($data->{mouth_style} || '', $mouth_style{$id}, "$id declares its filled mouth");
		like($data->{mouth_fill} || '', qr/\A#[0-9a-fA-F]{6}\z/, "$id has a mouth interior colour");
		if ($mouth_style{$id} eq 'teeth') {
			like($svg, qr/id="thejawn-mouth-teeth"/, "$id wears teeth across its filled mouth");
		} else {
			unlike($svg, qr/id="thejawn-mouth-teeth"/, "$id's filled mouth stays dark");
		}
	}
	# The semi-realistic painting set: the raster rig this character wore
	# before the vector cartoon was restored under it.
	if ($id ne 'strawbeery') {
		my $semi_data = subs::guide_character_data($id, 'semi-realistic');
		is(($semi_data->{style} || ''), 'raster', "${id}'s semi-realistic art is the painted raster rig");
		my $slayer = $semi_data->{face}{mouth}{layer} || '';
		if ($slayer =~ /x=["']([0-9.]+)["']\s+y=["']([0-9.]+)["']\s+width=["']([0-9.]+)["']\s+height=["']([0-9.]+)["']/) {
			my ($sx2, $sy2, $sw2, $sh2) = ($1, $2, $3, $4);
			ok(abs(($sx2 + $sw2 / 2) - ($semi_data->{face}{mouth}{cx} || -999)) < 0.6
				&& abs(($sy2 + $sh2 / 2) - ($semi_data->{face}{mouth}{cy} || -999)) < 0.6,
				"${id}'s semi-realistic mouth lens centre matches its open-mouth layer centre");
		}
		my %semi_cy = (
			leonard => 79, madam_withdrawal => 86.5, scarapy => 102.3,
			appetite_advocate => 107.33, disoriented_cat => 110,
			president => 99.33, pillow => 101,
		);
		is($semi_data->{face}{mouth}{cy} + 0, $semi_cy{$id}, "${id}'s semi-realistic mouth sits on its painted mouth")
			if exists $semi_cy{$id};
	}
	if (!$raster) {
		if ($id eq 'disoriented_cat') {
			for my $outfit (qw(cardigan gown plain)) {
				like($data->{clothes}{$outfit}, qr/clip-path=["']url\(#disoriented-body-clip\)["']/,
					"the cat's $outfit is clipped to its body, so no sleeve hangs past the right side");
			}
		}
		if ($id eq 'strawbeery') {
			like($svg, qr/data-motion=["']lock["']/, 'Strawbeery has full hair with front locks');
			like($svg, qr/thejawn_tooth_gap/, 'Strawbeery has a subtle gap in her front teeth');
			cmp_ok($data->{teeth_gap} || 0, '==', 5, 'Strawbeery teeth_gap is a subtle 5');
		}
		else {
			unlike($svg, qr/thejawn_tooth_gap/, "$id teeth have no gap");
		}
	}
	if ($id eq 'froggoli') {
		like($svg, qr/id="thejawn-body-path"/, 'Froggoli cartoon is the vector rig');
		my $semi_svg = eval {
			Mojo::Template->new(vars => 1, auto_escape => 1)->render($template,
				{ character => subs::guide_character_data('froggoli', 'semi-realistic') });
		} || '';
		like($semi_svg, qr/data-style=["']raster["']/, 'Froggoli semi-realistic wears the painted raster rig');
		like($semi_svg, qr/id="thejawn-arms" data-arm-mode="raster"/, 'its arms are painted layers');
		unlike($semi_svg, qr/id="thejawn-body"/, 'and no vector body is drawn under the painting');
	}
	if ($id eq 'sun' && !$raster) {
		like($svg, qr/data-gesture=["']spin["']/, 'the sun rays spin');
	}
	ok(length($data->{role} || ''), "$id has a part in the House");
	is(ref $data->{voice}, 'HASH', "$id has a voice");
	is($data->{voice}{name} || '', $data->{name}, "${id}'s voice uses its name");
	ok(length($data->{voice}{self_description} || ''), "${id}'s voice has a self line");
	ok(ref $data->{voice}{axes} eq 'HASH', "${id}'s voice has axes");
	if (!$raster) {
		is(ref $data->{arms}, 'HASH', "$id has arms");
		for my $side (qw(left right)) {
			is(ref $data->{arms}{$side}, 'HASH', "$id has a $side arm");
			ok(length($data->{arms}{$side}{path} || ''), "${id}'s $side arm has a path");
			ok(length($data->{arms}{$side}{pivot} || ''), "${id}'s $side arm has a pivot");
			ok(length($data->{arms}{$side}{hand} || ''), "${id}'s $side arm has a hand");
		}
		like($svg, qr/data-arm-pivot=/, "${id}'s arms carry a pivot");
		like($svg, qr/data-arm-open=/, "${id}'s arms carry an open angle");
	}
	elsif ($raster_arms) {
		for my $side (qw(left right)) {
			ok(length($data->{arms}{$side}{art} || ''), "${id}'s $side arm has painted art");
			ok(length($data->{arms}{$side}{pivot} || ''), "${id}'s $side arm has a pivot");
		}
		like($svg, qr/data-arm-pivot=/, "${id}'s arms carry a pivot");
		like($svg, qr/data-arm-open=/, "${id}'s arms carry an open angle");
	}
	else {
		unlike($svg, qr/id="thejawn-arms"/, "${id} has no painted arm layers, so no arm rig is drawn");
	}
	if ($id eq 'president' && !$raster) {
		my ($pivot_y) = (($data->{arms}{left}{pivot} || '') =~ /^\s*\S+\s+([0-9.]+)/);
		cmp_ok($pivot_y || 0, '>=', 190, 'Mr. President arms leave the suit shoulders, not the neck');
		like($data->{clothes}{ceremonial} || '', qr/#b8232f/, 'Mr. President has a ceremonial sash outfit');
	}
	my %tail_swing = ( shrobbes => 18, pillow => 16, leonard => 14, squirrelly => 18 );
	if ($tail_swing{$id} && !$raster) {
		my @swing = ($svg =~ /data-motion=["']tail["'][^>]*?data-swing=["']([0-9.]+)/g);
		ok(@swing && $swing[0] >= $tail_swing{$id}, "${id}'s tail wag is bolder");
	}
	if ($id eq 'sun' && !$raster) {
		my @spin = ($svg =~ /data-motion=["']rays["'][^>]*?data-spin=["']([0-9.]+)/g);
		ok(@spin && $spin[0] >= 5, 'the sun rays spin faster');
	}
}

# --- Jawn's own rigs identify themselves ------------------------------------
my $face = read_file("$root/templates/persona/face.html.ep");
like($face, qr/data-character="jawn"/, 'the cartoon rig is marked as Jawn');
like($face, qr/data-default-outfit="doctor"/, 'and keeps its doctor default');
like($face, qr/id="thejawn-body-path"/, 'the cartoon rig is the vector body-path J');
unlike($face, qr/data-style="raster"/, 'and carries no raster style mark');
my $semi_jawn_face = read_file("$root/templates/persona/face_semi_realistic.html.ep");
like($semi_jawn_face, qr/data-style="raster"/, 'Jawn semi-realistic wears the painted raster rig too');
like($semi_jawn_face, qr{<image id="thejawn-base" href="/images/characters/jawn/base\.png"}, 'painted from his bare J base');
like($semi_jawn_face, qr/id="thejawn-mouth-layer"[^>]*clip-path="url\(#thejawn-mouth-teeth-clip\)"/, 'the talking mouth is the painted open-mouth layer clipped to the lens');
like($semi_jawn_face, qr/data-mouth-sx="0\.76"[^>]*data-mouth-sy="0\.60"/, 'with his measured mouth lens scale (the loop hole)');
like($semi_jawn_face, qr/id="thejawn-pupil-left" data-gaze-range="1\.35 2\.05"/, 'and his painted eye anchors');
for my $outfit (qw(plain sweater doctor cap scarf suit jeans leather_jacket top_hat cowboy_hat ballcap toque hoodie)) {
	like($semi_jawn_face, qr/data-outfit="\Q$outfit\E"/, "Jawn semi has the $outfit outfit layer");
}
for my $acc (qw(bowtie tie medal)) {
	like($semi_jawn_face, qr/data-accessory="\Q$acc\E"/, "Jawn semi has the $acc accessory");
}
unlike($semi_jawn_face, qr/id="thejawn-body-path"/, 'the semi-realistic rig has no vector body path');

# --- the speaking persona ----------------------------------------------------
my $house = subs::the_jawn_persona({});
is($house->{name}, 'Jawn', 'the House persona is still Jawn');
for my $id (@cast) {
	my $data = subs::guide_character_data($id);
	my $speaking = subs::the_jawn_speaking_persona({ character => $id });
	is($speaking->{name}, $data->{name}, "$id speaks under its own name");
	like($speaking->{role} || '', qr/\S/, "$id has a part in the House");
	is_deeply($speaking->{charter}, $house->{charter}, "$id keeps the House charter");
	my $block = subs::the_jawn_block('guide', { character => $id });
	like($block, qr/you are \Q$data->{name}\E/i, "${id}'s prompt names the character");
	like($block, qr/Your part in the House:/, "${id}'s prompt carries its part");
}
my $jawn_speaking = subs::the_jawn_speaking_persona({ character => 'jawn' });
is($jawn_speaking->{name}, 'Jawn', 'Jawn remains the House persona');
ok(!$jawn_speaking->{role}, 'Jawn has no separate part line');
my $draft = subs::the_jawn_speaking_persona({ persona => { name => 'Draft' } });
is($draft->{name}, 'Draft', 'a persona preview is not overlaid by the avatar');

# --- The Guide pill in Intelligence -----------------------------------------
my $health = read_file("$root/templates/apps/intelligence/guide.html.ep");
like($health, qr/id="health_guide_character"/, 'the Guide pill offers a character picker');
like($health, qr/guide_face_html/, 'the two faces render the chosen character');
like($health, qr/include 'persona\/face'/, 'the face partial stays the fallback');
like($health, qr/health_guide_room_face/, 'the room face is still on the stage');
like($health, qr/id="health_guide_speaking_name"/, 'the pill carries the speaking name');
like($health, qr/id="health_guide_role"/, 'the pill shows the character role');
like($health, qr/id="health_guide_persona_hint"/, 'the editor explains the House persona');
like($health, qr/guide_speaking_name/, 'the page receives the speaking name');
like($health, qr/guide_character_role/, 'and the role');
like($health, qr/id="health_guide_character_style"/, 'the Guide pill offers a character style picker');
like($health, qr/id="health_guide_style_row"[\s\S]*?ghas_semi/, 'and hides that picker unless the character has a painted tier');
like($health, qr/id="health_guide_style_note"/, 'with a note while semi-realistic paintings are being made');
like($health, qr/data-character-style=/, 'the faces carry the chosen style');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
my $intel_ctl = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/sub _health_guide_character\b/, 'the controller reads the choice');
like($intel_ctl, qr/op eq 'guide_character'/, 'and saves it through the Guide route');
like($intel_ctl, qr/guide_face_html/, 'the page carries the rendered rig');
like($intel_ctl, qr/setting => 'guide_character'[^\n]*device => 'all'/, 'the choice is house-wide');
like($intel_ctl, qr/guide_speaking_name/, 'the controller reads the speaking name');
like($intel_ctl, qr/guide_character_role/, 'and the role');
like($controller, qr/name => \$name/, 'the picker reply names the character');
like($controller, qr/sub _health_guide_character_reply\b/, 'one reply builds the rig and its speaking persona');
like($controller, qr/self_description => \$self/, 'the reply carries the character self line');
like($controller, qr/agenda => \$agenda/, 'and the agenda the greeting speaks from');
like($controller, qr/guide_character_setting\('guide_character'\)/, 'the controller reads the house row with this machine as fallback');
like($intel_ctl, qr/op eq 'guide_character_style'/, 'the style picker saves through its own op');
like($intel_ctl, qr/setting => 'guide_character_style'[^\n]*device => 'all'/, 'the style is house-wide');
like($controller, qr/style => \$style, art_style =>/, 'the reply reports the chosen style and the art style actually drawn');
like($intel_ctl, qr/guide_character_style\s*=>\s*\$style/, 'the page receives the style');
like($intel_ctl, qr/guide_character_styles\s*=>\s*&subs::guide_character_styles_list/, 'and the style list');

# A machine that chose Shuffle, or a cadence, before the house-wide split kept
# its choice on its own row. Without the fallback the readers see no house row
# and quietly fall back to Jawn, which is exactly how a Shuffle desktop became
# a bow tie.
{
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		return (($opts->{'device'} || '') eq 'all') ? 'shuffle' : 'froggoli';
	};
	is(subs::guide_character_setting('guide_character'), 'shuffle', 'the house-wide Guide choice wins');
}
{
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		return (($opts->{'device'} || '') eq 'all') ? undef : 'shuffle';
	};
	is(subs::guide_character_setting('guide_character'), 'shuffle', 'a per-machine Guide choice is read when the house row is absent');
}
{
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		return (($opts->{'device'} || '') eq 'all') ? undef : 30;
	};
	is(subs::guide_character_shuffle_minutes(), 30, 'a per-machine Shuffle cadence is read when the house row is absent');
}
like(read_file("$root/templates/manager.html.ep"), qr/guide_character_setting/, 'the companion reads the same fallback');
like(read_file("$root/lib/JawnOS/Domain/Guide.pm"), qr/guide_character_setting/, 'the active-character reader uses it');
like(read_file("$root/lib/JawnOS/Domain/TheJawn.pm"), qr/guide_character_setting/, 'and so does the speaking persona');

my $health_js = read_file("$root/public/js/manager/guide.js");
like($health_js, qr/#health_guide_character/, 'the picker has its change handler');
like($health_js, qr/op: 'guide_character'/, 'the handler posts the choice');
like($health_js, qr/r\.html/, 'the reply supplies the rendered rig');
like($health_js, qr/thejawnCompanionMountFace/, 'the desktop companion is re-mounted after a swap');
like($health_js, qr/#health_guide_speaking_name/, 'the picker updates the speaking name');
like($health_js, qr/r\.role/, 'and the role line');
like($health_js, qr/thejawnCompanionApplyPersona/, 'the picker rewrites the bubble persona, not just its colour');
like($health_js, qr/jawnos:character-changed/, 'a Shuffle turn updates the pill at once');
like($health_js, qr/#health_guide_character_style/, 'the style picker has its change handler');
like($health_js, qr/op: 'guide_character_style'/, 'the handler posts the style');
like($health_js, qr/compStyleChanged/, 'a style change re-renders the same character instead of re-arming alone');
like($health_js, qr/styleNow && !followApp/, 'a follow-app companion keeps its style attribute until the follow fetch adopts the new painting (pre-setting it made style-only changes invisible to the follow tick)');
like($health_js, qr/health_guide_style_row.*has_semi|has_semi.*health_guide_style_row/s, 'a character swap shows or hides the style picker by whether it has semi-realistic art');
like($controller, qr/has_semi => &subs::guide_character_has_semi/, 'the swap reply carries whether the new character has semi-realistic art');
like(js_source('public/js/manager/thejawn_companion.js'), qr/data-character-style/, 'the companion remembers the style it wears');

# --- the Guide's weather wardrobe and first-place pad -----------------------
like($health, qr/id="health_guide_weather_clothes"/, 'the Guide pill offers the weather switch');
like($health, qr/id="health_guide_env_pad"/, 'and the pad switch');
like($health, qr/Dress them for the weather/, 'the weather switch is named');
like($health, qr/Give them a pad in their own place/, 'the pad switch is named');
like($controller, qr/sub _health_guide_weather_clothes_on\b/, 'the controller reads the weather switch');
like($controller, qr/sub _health_guide_env_pad_on\b/, 'and the pad switch');
like($intel_ctl, qr/op eq 'guide_weather_clothes'/, 'the weather switch saves through the Guide route');
like($intel_ctl, qr/op eq 'guide_env_pad'/, 'and the pad switch too');
like($controller, qr/setting => 'guide_weather_clothes'[^\n]*device => 'all'/, 'the weather switch is house-wide');
like($controller, qr/setting => 'guide_env_pad'[^\n]*device => 'all'/, 'and the pad switch is house-wide');
like($health_js, qr/#health_guide_weather_clothes/, 'the weather switch has its change handler');
like($health_js, qr/#health_guide_env_pad/, 'and the pad switch has one');
like($health_js, qr/op: 'guide_weather_clothes'/, 'the handler posts the weather choice');
like($health_js, qr/op: 'guide_env_pad'/, 'and the pad choice');
like($health_js, qr/thejawnWeatherLoad/, 'the weather switch refreshes the faces at once');
like($health_js, qr/data-guide-pad/, 'the pad switch updates the stage');
my $manager_layout = read_file("$root/templates/layouts/manager.html.ep");
my $desk_src = read_file("$root/lib/JawnOS/Domain/Desk.pm");
like($manager_layout, qr/jawnos_guide_weather/, 'the manager shell carries the weather switch to the companion');
like($desk_src, qr/setting => 'guide_weather_clothes'[^\n]*device => 'all'/, 'read house-wide');

my $manager = read_file("$root/templates/manager.html.ep");
like($manager, qr/companion_part/, 'the companion resolves the chosen partial');
like($manager, qr/include \$companion_part/, 'and renders that character');
like($manager, qr/the_jawn_speaking_persona/, 'the companion resolves the speaking persona');

# --- the shared animation engine learns the cast -----------------------------
my $face_js = read_file("$root/public/js/manager/persona_face.js");
like($face_js, qr/^function thejawnFaceAnnounceCharacter/m, 'a shuffle swap announces the new speaking persona');
like($face_js, qr/jawnos:character-changed/, 'the announcement is the character-changed event');
like($face_js, qr/thejawnFaceAnnounceCharacter\(data\)/, 'the watcher announces after it swaps the rig');
like($face_js, qr/^function thejawnFaceOutfitFor/m, 'the outfit helper is top-level');
like($face_js, qr/data-outfits/, 'a character rotates its own outfit list');
like($face_js, qr/data-default-outfit/, 'and has a fixed fallback');
like($face_js, qr/^function thejawnFaceAccessoriesFor/m, 'the accessory helper is top-level');
like($face_js, qr/data-accessories/, 'a character rotates its own accessory list');
like($face_js, qr/THEJAWN_DAILY_ACCESSORIES/, 'Jawn has his own daily accessory list');
like($face_js, qr/if \(!opts\.outfit\)/, 'a mount always dresses the rig');
like($face_js, qr/^function thejawnFaceMotionPulse/m, 'the gesture pulse is top-level');
like($face_js, qr/^function thejawnFaceMotionAngle/m, 'the sway helper is top-level');
like($face_js, qr/querySelectorAll\('\[data-motion\]'\)/, 'the apply step finds motion groups');
like($face_js, qr/motionEnergy/, 'the state carries a motion energy');
like($face_js, qr/data-arm-pivot/, 'the arm apply reads the pivot');
like($face_js, qr/data-arm-open/, 'and the open angle');
like($face_js, qr/perturbed:\s*\{/, 'the shared rig has the perturbed stage');
like($face_js, qr/raging:\s*\{/, 'and raging');
like($face_js, qr/dizzy:\s*\{/, 'and dizzy');
like($face_js, qr/act\.name === 'rage'/, 'the rage act reaches every character');
like($face_js, qr/act\.name === 'dizzy'/, 'and dizzy');
like($face_js, qr/act\.name === 'puke'/, 'and puke');
like($face_js, qr/function thejawnWeatherMarkup/, 'the weather wardrobe is one shared layer');
like($face_js, qr/data-weather-piece="rain"/, 'it paints a raincoat and umbrella');
like($face_js, qr/kind === 'snow' \|\| kind === 'cold'/, 'a parka for snow and cold');
like($face_js, qr/data-weather-piece="' \+ kind \+ '"/, 'the parka names the weather it answers');
like($face_js, qr/data-weather-piece="hot"/, 'a sun hat for a hot day');
like($face_js, qr#/manager/weather/guide#, 'the page asks the weather route');
like($face_js, qr/jawnos_guide_weather/, 'the manager shell carries the switch');
like($face_js, qr/thejawnWeatherRefresh/, 'a switch change repaints every mounted face');
like($face, qr/id="thejawn-weather"/, "Jawn's rig carries the weather layer");
my $character = read_file("$root/templates/persona/character.html.ep");
like($character, qr/id="thejawn-weather"/, 'and every data character carries it too');
like($character, qr/shared by every character/, 'the layer is shared, not per-character art');
like($face, qr/id="thejawn-weather"[^>]*data-weather-coat-nudge="-8"/,
	"Jawn nudges the shared coat left, because the J's torso sits left of the drawn centre");
unlike($character, qr/data-weather-coat-nudge/, 'a centred character keeps the coat as drawn');
like($face_js, qr/data-weather-coat-nudge/, 'the paint step reads the coat nudge');
like($face_js, qr/coat\(raincoat\)/, 'the raincoat carries the nudge');
like($face_js, qr/coat\(parka\)/, 'and so does the parka');
like($face_js, qr/function thejawnWeatherFit\(svg\)/, 'the weather wardrobe is fitted to each rig anchors');
like($face_js, qr/shades\.fit/, 'and the shared markup takes that fit');
like($face_js, qr/\{ tx: shadeTx, ty: shadeTy, sx: shadeSx, fit: fit \}/, 'the paint step passes the fit with the shade placement');
like($character, qr/data-frame-inset/, 'a data rig carries its painted figure inset for the weather fit');
like($face, qr/data-frame-inset="0\.0900,0\.0167,0\.0900,0\.0167"/,
	"Jawn's cartoon rig carries his measured frame inset for the weather fit");

my $editor = read_file("$root/public/js/manager/persona_editor.js");
like($editor, qr/data-character/, 'the Guide faces read their character');
like($editor, qr/thejawnFaceOutfitFor/, 'and use the shared outfit helper');
like($editor, qr/#health_guide_speaking_name/, 'the editor keeps the character name');

my $companion = js_source('public/js/manager/thejawn_companion.js');
like($companion, qr/data-character/, 'the desktop companion reads its character');
like($companion, qr/thejawnFaceOutfitFor/, 'and uses the shared outfit helper');
like($companion, qr/thejawnCompanionChaseMoodFor/, 'the companion builds the tickle mood ladder');
like($companion, qr/thejawnCompanionDragReaction/, 'and the drag reactions');

# --- the help and the authoring tools ---------------------------------------
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Guide character chooses the avatar/, 'the Health topic names the picker');
like($help, qr/\bFroggoli\b/, 'and the cast');
like($help, qr/\bStrawbeery\b/, 'including the last of them');
like($help, qr/\bLeo-nard\b/, 'and Leo-nard the tinkerer');
like($help, qr/Appetite Advocate/, 'and the Appetite Advocate');
like($help, qr/\bAlien\b/, 'and Alien the outsider');
like($help, qr/\bCanary\b/, 'and Canary the songbird');
like($help, qr/\bSquirrelly\b/, 'and Squirrelly the keeper of spares');
like($help, qr/Madam Withdrawal/, 'and Madam Withdrawal of the quiet corners');
like($help, qr/the Doctor check-ups/, 'and the Doctor');
like($help, qr/\bScarapy\b/, 'and Scarapy the serpent');
like($help, qr/boyfriend company and waiting cheerfully/, "and Lily's boyfriend");
like($help, qr/Disoriented Cat wobbly days/, 'and the Disoriented Cat');
like($help, qr/Shuffle changes the avatar at the chosen cadence/, 'and Shuffle, changing at the chosen cadence');
like($intel_ctl, qr/op eq 'guide_character_shuffle_minutes'/, 'the cadence picker saves through its own op');
like($help, qr/poof/, 'and the avatar changes with a transition, no reload');
like($controller, qr/param\('render_character'\)/, 'the read-only render route serves a rig for live swaps');
like($help, qr/own voice and has a part/, 'the Health topic names the voices and parts');
ok(-f "$root/docs/guide-characters.md", 'the authoring guide is committed');
my $guide_doc = read_file("$root/docs/guide-characters.md");
like($guide_doc, qr/## Voice and part/, 'the guide documents the voice overlay');
like($guide_doc, qr/## Arms/, 'and the per-character arms');
like($help, qr/Dress them for the weather/, 'the Health topic names the weather switch');
like($help, qr/Give them a pad in their own place/, 'and the pad switch');
like($guide_doc, qr/## Weather wardrobe and the pad/, 'the authoring guide documents both switches');
like($guide_doc, qr/## Character style/, 'the authoring guide documents the style switch');
like($help, qr/Character style under Guide character/, 'the Health topic names the style picker');
like($guide_doc, qr/guide_weather_kind/, 'and the weather classification');
like($guide_doc, qr/mouth_fill/, 'and the filled mouths, Jawn hole excepted');
ok(-f "$root/scripts/guide_character_check.pl", 'the art check script is committed');
my $check_src = read_file("$root/scripts/guide_character_check.pl");
like($check_src, qr/--t=SECONDS|--t/, 'the art check can render a motion frame');
like($check_src, qr/my \$raster = \$style eq 'raster'/, 'the art check understands raster characters');
like($check_src, qr/_inline_raster_layers/, 'and inlines painted layers for its Chromium preview');
like($guide_doc, qr/first production raster character/, 'the guide doc names Froggoli as the first production raster character');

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

# --- the motion helpers are pure and deterministic --------------------------
SKIP: {
	skip 'node is not installed', 1 unless $node && -x $node;
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var sandbox = {};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
check(sandbox.thejawnFaceMotionPulse(0, 7, 0.8, 0) === 0, 'the pulse rests at zero');
check(Math.abs(sandbox.thejawnFaceMotionPulse(0.4, 7, 0.8, 0) - 1) < 1e-9,
	'the pulse peaks at half its length');
check(sandbox.thejawnFaceMotionPulse(2, 7, 0.8, 0) === 0, 'between pulses is zero');
check(sandbox.thejawnFaceMotionPulse(3.3, 6.5, 0.7, 0.2)
	=== sandbox.thejawnFaceMotionPulse(3.3, 6.5, 0.7, 0.2), 'the pulse is deterministic');
var one = sandbox.thejawnFaceMotionAngle(1, 10, 1, 0, 1);
check(Math.abs(one - 10 * Math.sin(2 * Math.PI)) < 1e-9, 'the sway follows the sine');
check(Math.abs(sandbox.thejawnFaceMotionAngle(1, 10, 1, 0, 2) - 2 * one) < 1e-9,
	'energy doubles the sway');
var calm = sandbox.thejawnFaceState('calm', 3);
var dance = sandbox.thejawnFaceState('calm', 3, { act: 'dance' });
check(typeof calm.seconds === 'number' && calm.seconds === 3, 'the state carries the clock');
check(dance.motionEnergy > calm.motionEnergy, 'a dance energises the secondary motion');
check(dance.motionSpeed > calm.motionSpeed, 'and speeds it up');
/* the wardrobe and the accessory both turn on the calendar day */
var day = 0;
sandbox.thejawnFaceDayIndex = function () { return day; };
var charSvg = { getAttribute: function (key) {
	if (key === 'data-character') { return 'froggoli'; }
	if (key === 'data-outfits') { return 'overalls,plain,raincoat'; }
	if (key === 'data-accessories') { return 'leaf_pin'; }
	if (key === 'data-default-outfit') { return 'plain'; }
	return null;
} };
var o0 = sandbox.thejawnFaceOutfitFor(charSvg); day = 1;
var o1 = sandbox.thejawnFaceOutfitFor(charSvg); day = 2;
var o2 = sandbox.thejawnFaceOutfitFor(charSvg);
check(o0 !== o1 && o1 !== o2 && o0 !== o2, 'three outfits rotate across three days');
check(sandbox.thejawnFaceAccessoriesFor(charSvg, o0).join(',') === 'leaf_pin',
	'a character wears its accessory');
var jawnSvg = { getAttribute: function () { return null; } };
sandbox.thejawnFaceDayIndex = function () { return 0; };
check(sandbox.thejawnFaceAccessoriesFor(jawnSvg, 'hoodie').length === 1, 'Jawn wears a daily accessory');
check(sandbox.thejawnFaceAccessoriesFor(jawnSvg, 'suit').join(',') === 'tie', 'the suit keeps its tie');
check(sandbox.THEJAWN_OUTFITS.indexOf('hoodie') >= 0, 'the wardrobe carries the new hoodie');
check(sandbox.thejawnFaceTransitionForChoice('none', 3) === 'none', 'None swaps a face with no theatre');
check(sandbox.thejawnFaceTransitionForChoice('door', 3) === 'door', 'a named transition plays every time');
check(sandbox.thejawnFaceTransitionForChoice('shuffle', 8) === sandbox.THEJAWN_FACE_TRANSITIONS[1], 'Shuffle rotates by slot');
check(typeof sandbox.thejawnFaceRelocate === 'function', 'a relocation transition entry point exists');
if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$root/public/js/manager/persona_face.js" 2>&1`;
	is($? >> 8, 0, 'the motion helpers and the daily wardrobe are deterministic')
		or diag($out);
}

done_testing();
