# tests-for: lib/JawnOS/Domain/TheJawnGrounding.pm lib/JawnOS/Domain/Loader.pm perl/help.pl lib/JawnOS/Controller/manager_help.pm public/js/manager/thejawn_companion.js public/js/chunks/assistant.js templates/manager.html.ep public/js/manager/persona_face.js templates/persona/face.html.ep templates/apps/health.html.ep public/js/manager/health.js public/js/manager/persona_editor.js perl/help/topics_apps.pl
# covers:    Slice 7 of the personality roadmap: the associate greeting composed
#             in the persona's own voice (stock hello demoted to a fallback),
#             the principal-only house grounding line (clock, clothesline
#             place on a fresh continent fix, the ledger's top app, the next
#             non-private appointment, the watch's steps) riding after the
#             persona block and mirror on both prose seams, the twelve-outfit
#             daily wardrobe, and the Guide pill stage becoming his room
#             (the screensaver house scene) with the large Jawn in it.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
my $grounding_path = "$root/lib/JawnOS/Domain/TheJawnGrounding.pm";
my $loader_path    = "$root/lib/JawnOS/Domain/Loader.pm";
my $help_pl_path   = "$root/perl/help.pl";
my $help_ctl_path  = "$root/lib/JawnOS/Controller/manager_help.pm";
my $companion_path = "$root/public/js/manager/thejawn_companion.js";
my $manager_js     = "$root/public/js/chunks/assistant.js";
my $manager_ep     = "$root/templates/manager.html.ep";
my $face_js_path   = "$root/public/js/manager/persona_face.js";
my $face_ep_path   = "$root/templates/persona/face.html.ep";
my $health_ep      = "$root/templates/apps/health.html.ep";
my $health_js      = "$root/public/js/manager/health.js";
my $editor_js      = "$root/public/js/manager/persona_editor.js";
my $topic_path     = "$root/perl/help/topics_apps.pl";

ok(-f $_, "the file exists: $_") for $grounding_path, $companion_path, $face_js_path;

my $loader    = read_file($loader_path);
my $help_pl   = read_file($help_pl_path);
my $help_ctl  = read_file($help_ctl_path);
my $companion = read_file($companion_path);
my $managerjs = read_file($manager_js);
my $managerep = read_file($manager_ep);
my $face_js   = read_file($face_js_path);
my $face_ep   = read_file($face_ep_path);
my $healthep  = read_file($health_ep);
my $healthjs  = read_file($health_js);
my $editorjs  = read_file($editor_js);
my $topic     = read_file($topic_path);

# ------------------------------------------------------------- source shape
for my $sub (qw(the_jawn_grounding_words the_jawn_grounding_words_for)) {
	like($loader, qr/\b\Q$sub\E\b/, "$sub is registered in the domain loader");
}
like($loader, qr/JawnOS::Domain::TheJawnGrounding/, 'the grounding module is named in the loader');
my $grounding_src = read_file($grounding_path);
like($grounding_src, qr/^sub the_jawn_grounding_words_for\b/m, 'the pure composer is defined');
like($grounding_src, qr/clothesline_current_place/, 'the wrapper reads the clothesline place');
like($grounding_src, qr/from continent/, 'the wrapper checks continent fix freshness itself');
like($grounding_src, qr/guide_turn_recent/, 'the wrapper reads the evaluation ledger');
like($grounding_src, qr/appointment_private_now/, 'the next appointment skips private rows');
like($grounding_src, qr/voice_funnel_self_app/, 'the steps clause reads the person own measure rows');

my $mirror_at = index($help_pl, 'the_jawn_mirror');
my $ground_at = index($help_pl, 'the_jawn_grounding_words($relation)');
ok($mirror_at >= 0 && $ground_at > $mirror_at, 'the grounding rides after the mirror on the action prompt');
my $mirror_at2 = index($help_ctl, 'the_jawn_mirror');
my $ground_at2 = index($help_ctl, 'the_jawn_grounding_words($relation)');
ok($mirror_at2 >= 0 && $ground_at2 > $mirror_at2, 'the grounding rides after the mirror on plain answers');

like($companion, qr/^function thejawnGreetingLine\s*\(/m, 'the greeting composer is top-level');
like($companion, qr/function thejawnCompanionPersonaState/, 'the companion reads the shipped spans for its click bubble (slice 9); the greeting composer itself stays pure');
like($managerjs, qr/thejawnGreetingLine\(\{/, 'the associate greeting is composed, not stocked');
like($managerjs, qr/thejawn_persona_agenda/, 'the greeting reads the shipped agenda');
like($managerjs, qr/thejawnDayIndex/, 'the greeting rotation shares the day index');
like($managerep, qr/thejawn_persona_agenda/, 'the shell ships the agenda with the panel');
like($managerep, qr/the_jawn_speaking_persona\(\{\}\)/, 'the shell resolves the speaking persona for the greeting');

like($face_js, qr/THEJAWN_OUTFITS/, 'the wardrobe pool is declared');
like($face_js, qr/^function thejawnOutfitForDay\s*\(/m, 'the day rotation is a top-level function');
like($face_js, qr/^function thejawnOutfitToday\s*\(/m, 'today outfit helper exists');
for my $outfit (qw(plain sweater doctor cap scarf suit jeans leather_jacket top_hat ballcap toque cowboy_hat hoodie)) {
	like($face_ep, qr/data-outfit="\Q$outfit\E"/, "the rig carries the $outfit outfit");
}
like($face_ep, qr/data-accessory="tie"/, 'the rig carries the tie accessory');
like($face_ep, qr/data-accessory="medal"/, 'the rig carries the medal accessory');
like($face_js, qr/THEJAWN_OUTFIT_ACCESSORIES\[outfit\]/, 'the apply step wears an outfit\'s accessory');
like($face_js, qr/^function thejawnFaceAccessoriesFor/m, 'the apply step chooses a daily accessory');
like($face_js, qr/opts\.gaze/, 'the apply step honours a caller gaze');
like($companion, qr/thejawnOutfitForDay\(thejawnDayIndex\(\)\)/, 'the desktop companion wears the day outfit');
like($editorjs, qr/thejawnOutfitToday\(\)/, 'the Guide faces wear the day outfit');
like($editorjs, qr/#health_guide_room_face svg/, 'the room face is mounted by the editor');
like($editorjs, qr/#health_guide_face svg/, 'the panel portrait is still mounted by the editor');

like($healthep, qr/id="health_guide_room"/, 'the Guide stage room is drawn');
like($healthep, qr/id="health_guide_room_face"/, 'the large face stands in the room');
like($healthep, qr/clothesline\.png/, 'the room carries the screensaver clothesline prop');
like($healthep, qr/decipherable\/watch\.png/, 'the room carries the screensaver watch prop');
my $face_includes = scalar(() = $healthep =~ /include 'persona\/face'/g);
cmp_ok($face_includes, '==', 2, 'Health mounts the face on the Guide pill and in the room only');
unlike($healthep, qr/id="health_thejawn"/, 'the duplicate portrait is gone from Now');
like($healthjs, qr/health_guide_room/, 'the pill switch moves the room in and out');
like($healthjs, qr/visibility.*hidden/s, 'the body rests hidden on the Guide pill, not un-drawn');
like($topic, qr/different outfit each day/, 'the Health topic explains the daily outfit');
like($topic, qr/stage is the character/, 'the Health topic explains the per-character stage');

# ------------------------------------------------------------- pure helpers
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var sandbox = {
	document: {},
	$: function () { return { on: function () { return this; }, attr: function () { return ''; }, length: 0, find: function () { return this; } }; }
};
sandbox.window = sandbox;
vm.createContext(sandbox);
try {
	vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);
	vm.runInContext(fs.readFileSync(process.argv[3], 'utf8'), sandbox);
} catch (e) {
	console.log('a module did not evaluate: ' + e.message);
	process.exit(1);
}
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
function eq(got, want, msg) { check(got === want, msg + ': got ' + JSON.stringify(got) + ' want ' + JSON.stringify(want)); }

/* the wardrobe rotates by day number alone */
eq(sandbox.thejawnOutfitForDay(0), 'plain', 'day 0 is plain');
eq(sandbox.thejawnOutfitForDay(1), 'sweater', 'day 1 is the sweater');
eq(sandbox.thejawnOutfitForDay(2), 'doctor', 'day 2 is the doctor');
eq(sandbox.thejawnOutfitForDay(3), 'cap', 'day 3 is the cap');
eq(sandbox.thejawnOutfitForDay(4), 'scarf', 'day 4 is the scarf');
eq(sandbox.thejawnOutfitForDay(-1), 'hoodie', 'a negative day wraps from the end');
eq(sandbox.thejawnOutfitForDay('junk'), 'plain', 'a junk day falls back to plain');
check(sandbox.THEJAWN_OUTFITS.indexOf(sandbox.thejawnOutfitToday()) >= 0, 'today outfit is in the pool');
check(sandbox.THEJAWN_FACE_PRESETS && sandbox.THEJAWN_FACE_PRESETS.annoyed, 'the annoyed mood is a preset');
eq(sandbox.thejawnOutfitForDay(5), 'suit', 'day 5 is the suit');
eq(sandbox.thejawnOutfitForDay(6), 'jeans', 'day 6 is the jeans');
eq(sandbox.thejawnOutfitForDay(7), 'leather_jacket', 'day 7 is the leather jacket');
eq(sandbox.thejawnOutfitForDay(8), 'top_hat', 'day 8 is the top hat');
eq(sandbox.thejawnOutfitForDay(9), 'ballcap', 'day 9 is the ball cap');
eq(sandbox.thejawnOutfitForDay(10), 'toque', 'day 10 is the toque');
eq(sandbox.thejawnOutfitForDay(11), 'cowboy_hat', 'day 11 is the cowboy hat');
eq(sandbox.thejawnOutfitForDay(12), 'hoodie', 'day 12 is the hoodie');
eq(sandbox.thejawnOutfitForDay(13), 'plain', 'day 13 wraps to plain');
check(sandbox.THEJAWN_OUTFIT_ACCESSORIES.suit.indexOf('tie') >= 0, 'the suit wears a tie');

/* the greeting is short and conversational, never a statement about him */
function greet(state) { return sandbox.thejawnGreetingLine(state); }
var agenda = ['Sorting the pantry.', 'Reading the week.'];
eq(greet({ name: 'Jawn', agenda: agenda, hour: 9, daySeed: 0, mood: 'calm' }),
	'Morning! Sorting the pantry.',
	'day seed 0 takes the first agenda line');
eq(greet({ name: 'Jawn', agenda: agenda, hour: 9, daySeed: 1, mood: 'calm' }),
	'Morning! Reading the week.',
	'day seed 1 rotates the agenda');
check(greet({ name: 'Jawn', agenda: agenda, hour: 14, daySeed: 0 }).indexOf('Hey there.') === 0, 'afternoon opens with a relaxed hello');
check(greet({ name: 'Jawn', agenda: agenda, hour: 20, daySeed: 0 }).indexOf('Evening!') === 0, 'evening opens as evening');
check(greet({ name: 'Jawn', agenda: agenda, hour: 9, daySeed: 0, mood: 'tired' }).indexOf('Hey.') === 0, 'a tired mood opens plainly');
check(greet({ name: 'Juno', selfDescription: 'i keep the house in order', hour: 9, daySeed: 0 }) === 'Morning!', 'no agenda does not fall back to a statement about what he is');
var bare = greet({ hour: 9, daySeed: 3 });
check(bare === 'Morning!', 'an empty persona still greets conversationally, never undefined');
check(greet({ name: 'Jawn', agenda: ['no ending'], hour: 9, daySeed: 0 }) === 'Morning! No ending.', 'a doing line without a stop gains one');
check(greet({ name: 'Jawn', agenda: agenda, hour: 9, daySeed: 0 }).indexOf('Drag') < 0, 'the old drag instruction is gone');
/* Build the date inside the VM realm: an outer-realm Date fails the helper's
   instanceof check and falls back to now, which is only today's index. */
var utc_day = vm.runInContext('new Date(' + Date.UTC(2026, 11, 10) + ')', sandbox);
check(sandbox.thejawnDayIndex(utc_day) === Math.floor(Date.UTC(2026, 11, 10) / 86400000), 'the day index is the UTC calendar day');

if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$face_js_path" "$companion_path" 2>&1`;
	is($? >> 8, 0, 'outfit rotation and greeting composition are correct')
		or diag($out);
	for my $file ($face_js_path, $companion_path) {
		$file =~ m{/([^/]+)$};
		my $syn_out = `$node --check "$file" 2>&1`;
		is($? >> 8, 0, 'node --check parses ' . $1) or diag($syn_out);
	}
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($face_js, qr/function thejawnOutfitForDay\s*\(/, 'the module declares thejawnOutfitForDay');
	like($companion, qr/function thejawnGreetingLine\s*\(/, 'the module declares thejawnGreetingLine');
}

# ------------------------------------------------------------- the grounding
require "$root/lib/JawnOS/Domain/Loader.pm";
subs::preload($_) for qw(
	db_raw db_query rightNow format_name voice_funnel_self_app
	clothesline_current_place guide_turn_recent appointment_private_now
);
require "$root/lib/JawnOS/Domain/TheJawnGrounding.pm";

is(subs::the_jawn_grounding_words_for({}), '', 'no facts, no line');
is(subs::the_jawn_grounding_words_for({
		weekday => 'Tuesday', daypart => 'evening', place => 'home',
		top_app => 'Music', next_title => 'Dinner', next_when => '6:00pm', steps => 250,
	}),
	'House ground: Tuesday evening; at home; mostly asked about Music this week; next up Dinner at 6:00pm; mostly still today.',
	'the full line joins every clause in order');
like(subs::the_jawn_grounding_words_for({ place => 'away' }), qr/away from home/, 'away reads as away from home');
like(subs::the_jawn_grounding_words_for({ steps => 6000 }), qr/a lot of walking today/, 'big steps read as a lot of walking');
like(subs::the_jawn_grounding_words_for({ steps => 2000 }), qr/some walking today/, 'mid steps read as some walking');
unlike(subs::the_jawn_grounding_words_for({ place => 'sideways', steps => 'many' }), qr/sideways|walking|still/,
	'unknown place and junk steps add no clause');
cmp_ok(length(subs::the_jawn_grounding_words_for({ top_app => 'x' x 500 })), '<=', 260,
	'a huge fact still caps the line');

# The relation gate: only the principal gets the ground.
is(subs::the_jawn_grounding_words('guest'), '', 'a guest gets no grounding');
is(subs::the_jawn_grounding_words('unknown'), '', 'an unknown speaker gets no grounding');
is(subs::the_jawn_grounding_words(undef), '', 'no relation gets no grounding');

{
	no warnings 'redefine';
	my $now_ms = 1796859650000;
	my $private = 0;
	local *subs::rightNow = sub { return $now_ms };
	local *subs::format_name = sub { return ucfirst($_[0] // '') };
	local *subs::voice_funnel_self_app = sub { return 'me' };
	local *subs::clothesline_current_place = sub { return { lat => 1, lon => 2, home => 1 } };
	local *subs::guide_turn_recent = sub {
		return [ { window_app => 'music' }, { window_app => 'music' }, { window_app => 'music' }, { window_app => 'clock' } ];
	};
	local *subs::appointment_private_now = sub { return $private };
	local *subs::db_raw = sub {
		my ($sql, @bind) = @_;
		return [ { ts => $now_ms } ] if $sql =~ /from continent/;
		return [ { measures => '[{"steps":1200}]' } ] if $sql =~ /measures from appointments/;
		return [ { app => 'email_test', notes => 'Email test', timestamp => $now_ms + 3600000, status => '' } ]
			if $sql =~ /coalesce\(type/;
		return [];
	};
	my $line = subs::the_jawn_grounding_words('principal');
	like($line, qr/^House ground: /, 'the principal line opens as house ground');
	like($line, qr/at home/, 'a fresh fix at the plate reads at home');
	like($line, qr/mostly asked about Music this week/, 'the ledger top app is named');
	like($line, qr/next up Email test at /, 'the next appointment is named with its time');
	like($line, qr/some walking today/, 'the watch steps are summarised');

	# A private next appointment is skipped whole — never named.
	$private = 1;
	my $quiet = subs::the_jawn_grounding_words('principal');
	unlike($quiet, qr/Email test/, 'a private next appointment is never named');
}

done_testing();
