# tests-for: public/js/manager/health_environments.js public/js/manager/health.js templates/apps/health.html.ep lib/JawnOS/Manager/Core1_tables_hooks.pm perl/help/topics_apps.pl docs/affect-roadmap.md
# covers:    The body's weather - the newest feeling chooses one of eight
#            environments, an emotional word list maps the person's everyday
#            states, a physical ailment names its own weather, and two quiet
#            days return the stage to its plain blank scene. The Now pill lists
#            the same two-day feelings, and health.js paints the palette, props,
#            window, lamp and orb from the data file.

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
my $data_js = read_file("$root/public/js/manager/health_environments.js");
my $health_js = read_file("$root/public/js/manager/health.js");
my $template = read_file("$root/templates/apps/health.html.ep");
my %dirs = (
	make    => 'make believe',
	deci    => 'decipherable',
	jbutton => 'jbuttons',
	cards   => 'cards',
);

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;

subtest 'the data file and its pure reads' => sub {
	plan skip_all => 'node is not installed' unless $node && -x $node;
	my $check = <<'JS';
var m = require(process.argv[2]);
var NOW = 1800000000000;
// A server-supplied feeling, the shape health.js puts on window.JAWN_HEALTH_VOCABULARY.
global.window = { JAWN_HEALTH_VOCABULARY: [ { label: 'Wistful', aliases: ['wistful'], weather: 'low' } ] };
function feel(kind, polarity, intensity, ts) {
	return ['feel', 'person', kind, 'none', intensity, polarity, ts, 'day'];
}
var words = [
	'I have a bit of a headache today',
	'I feel discouraged right now',
	'I am so excited',
	'I am really overwhelmed with happiness',
	'my knuckles are sore',
	'my back feels a lot better now',
	'I am getting blurred vision, started a few minutes ago',
	'I just feel exhausted',
	"I am really not up for doing anything or seeing anyone today",
	'I am feeling really giddy',
	'I am feeling horny',
	'I am feeling ecstatic',
	'I am feeling nervous',
	'not feeling great',
	"can't sleep",
	'I feel wistful',
	'a pensive grey day'
];
var out = { environments: m.environments, staleMs: m.staleMs, moods: {}, scenes: {} };
for (var w = 0; w < words.length; w++) { out.moods[words[w]] = m.moodForFeeling(words[w]); }
out.scenes.brightFresh = m.sceneFor([feel('excited', 80, 70, NOW - 3600000)], [], NOW);
out.scenes.stale = m.sceneFor([feel('excited', 80, 70, NOW - 3 * 86400000)], [], NOW);
out.scenes.noData = m.sceneFor([], [], NOW);
out.scenes.headache = m.sceneFor([], [{ kind: 'headache', zone: 'head', ts: NOW - 3600000 }], NOW);
out.scenes.newFeelWins = m.sceneFor(
	[feel('excited', 80, 70, NOW - 3600000)],
	[{ kind: 'headache', zone: 'head', ts: NOW - 7200000 }], NOW);
out.scenes.newExpWins = m.sceneFor(
	[feel('excited', 80, 70, NOW - 7200000)],
	[{ kind: 'headache', zone: 'head', ts: NOW - 3600000 }], NOW);
out.scenes.unknownWord = m.sceneFor([feel('pensive', 20, 70, NOW - 3600000)], [], NOW);
out.scenes.unknownCalm = m.sceneFor([feel('pensive', 50, 40, NOW - 3600000)], [], NOW);
out.scenes.exactlyTwoDays = m.sceneFor([feel('excited', 80, 70, NOW - 2 * 86400000)], [], NOW);
console.log(JSON.stringify(out));
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$root/public/js/manager/health_environments.js" 2>&1`;
	is($? >> 8, 0, 'the body-weather file loads clean') or diag($out);
	my $data = eval { decode_json($out) };
	is(ref $data, 'HASH', 'the body weather answers as data') or diag($out);
	return unless ref $data eq 'HASH';

	my $envs = $data->{environments} || {};
	is_deeply([ sort keys %{$envs} ], [ sort qw(angry anxious bright calm low tender tired unwell) ],
		'eight weathers cover the emotional and physical states');
	for my $id (sort keys %{$envs}) {
		my $env = $envs->{$id};
		is($env->{id}, $id, "$id names itself");
		ok($env->{name} && length $env->{name}, "$id has a name");
		ok($env->{kind} =~ /\A(?:outdoors|house|cave|underwater)\z/, "$id names a painter family");
		ok(!$env->{particles} || $env->{particles} =~ /\A(?:clouds|bubbles|motes|none)\z/, "$id names its drift");
		for my $field (qw(sky sky2 ground ground2 accent)) {
			like($env->{$field} || '', qr/\A#[0-9a-f]{6}\z/i, "$id carries a $field colour");
		}
		my $art = $env->{art} || '';
		like($art, qr{\A/images/rooms/user/[a-z]+\.webp\z}, "$id carries a painted backdrop");
		ok($art && -f "$root/public$art" && -s "$root/public$art", "$id painted backdrop exists under public/");
		cmp_ok(scalar(@{ $env->{props} || [] }), '>=', 3, "$id has pictures to stand at the edges");
		for my $prop (@{ $env->{props} || [] }) {
			my ($folder, $file) = @{$prop};
			ok($dirs{$folder} && -f "$root/public/images/$dirs{$folder}/$file", "$id prop $folder/$file is a real house picture");
		}
	}
	is($data->{staleMs}, 48 * 60 * 60 * 1000, 'the scene goes blank after two days');

	my $moods = $data->{moods} || {};
	is($moods->{'I have a bit of a headache today'}, 'unwell', 'a headache is an unwell day');
	is($moods->{'I feel discouraged right now'}, 'low', 'discouraged is a low day');
	is($moods->{'I am so excited'}, 'bright', 'excited is a bright day');
	is($moods->{'I am really overwhelmed with happiness'}, 'bright', 'overwhelmed with happiness is bright, not anxious');
	is($moods->{'my knuckles are sore'}, 'unwell', 'sore knuckles are unwell');
	is($moods->{'my back feels a lot better now'}, 'calm', 'better is a calm day');
	is($moods->{'I am getting blurred vision, started a few minutes ago'}, 'unwell', 'blurred vision is unwell');
	is($moods->{'I just feel exhausted'}, 'tired', 'exhausted is a quiet night in');
	is($moods->{"I am really not up for doing anything or seeing anyone today"}, 'low', 'withdrawal is low');
	is($moods->{'I am feeling really giddy'}, 'bright', 'giddy is bright');
	is($moods->{'I am feeling horny'}, 'tender', 'horny is the warm room');
	is($moods->{'I am feeling ecstatic'}, 'bright', 'ecstatic is bright');
	is($moods->{'I am feeling nervous'}, 'anxious', 'nervous is uneasy');
	is($moods->{'not feeling great'}, 'low', 'a negated good is low');
	is($moods->{"can't sleep"}, 'tired', "can't sleep is tired");
	is($moods->{'I feel wistful'}, 'low', 'a server-supplied feeling seeds the weather');
	is($moods->{'a pensive grey day'}, '', 'an unknown feeling is left to its numbers');

	my $scenes = $data->{scenes} || {};
	ok($scenes->{brightFresh}{fresh}, 'a fresh feeling keeps the scene');
	is($scenes->{brightFresh}{mood}, 'bright', 'and chooses the bright place');
	ok(!$scenes->{stale}{fresh}, 'a three-day-old feeling is stale');
	is($scenes->{stale}{mood}, 'blank', 'and the scene is blank');
	ok(!$scenes->{stale}{environment}, 'a blank scene has no environment');
	ok(!$scenes->{noData}{fresh}, 'no record at all is blank');
	is($scenes->{headache}{mood}, 'unwell', 'a body-map headache is a resting room');
	is($scenes->{newFeelWins}{mood}, 'bright', 'a newer feeling wins over an older ailment');
	is($scenes->{newExpWins}{mood}, 'unwell', 'a newer ailment wins over an older feeling');
	is($scenes->{unknownWord}{mood}, 'anxious', 'an unknown unpleasant, strong feeling falls back to uneasy');
	is($scenes->{unknownCalm}{mood}, 'calm', 'an unknown middling feeling falls back to calm');
	ok($scenes->{exactlyTwoDays}{fresh}, 'exactly two days is still fresh');
};

# --- the stage paints the data ----------------------------------------------
like($health_js, qr/function healthSceneApply\(win\)/, 'health.js applies the chosen place');
like($health_js, qr/jawnHealthSceneFor\(healthFeelWeek, sceneList, now\)/, 'from the feel facts, the current experiences and the page clock');
like($health_js, qr/sceneList = \$\.grep\(healthExperiences/, 'a historical experience is left out of the weather');
like($health_js, qr/health_scene_orb, #health \.health_scene_window, #health \.health_scene_lamp/, 'the orb, window and lamp follow the family');
like($health_js, qr/jawnHealthEnvironmentPropUrl/, 'the place pictures are real house pictures');
like($health_js, qr/health_scene_art/, 'the painted place reaches the scene element');
like($health_js, qr/el\.attr\('data-art', '1'\)/, 'the scene marks when the painting is on');
like($health_js, qr/sceneArt\.attr\('src', env\.art\)/, 'and loads the place\'s own painting');
like($health_js, qr/function healthRenderNowFeelings\(win\)/, 'Now lists the recent feelings');
like($health_js, qr/healthRenderNowFeelings\(w\)/, 'and the list is drawn when the window binds');
like($health_js, qr/healthRecentFeelings/, 'the list uses the same two-day window as the weather');
like($health_js, qr/healthFeelWeek/, 'from the Mood chart facts');

# --- the page carries the stage and the list --------------------------------
like($template, qr/--env-sky/, 'the scene reads the environment palette');
like($template, qr/id="health_now_feelings"/, 'Now carries the feeling list');
unlike($template, qr/>Feeling now</, 'the Now list needs no duplicate paragraph heading');
like($template, qr/class="health_scene_art"/, 'the stage has a painted backdrop layer');
like($template, qr/\.health_scene\[data-art="1"\]/, 'the synthetic scene parts hide when the painting is shown');
like($template, qr/class="health_scene_prop health_scene_prop_left"/, 'the stage has an edge prop');
like($template, qr/class="health_scene_window"/, 'and a window');
like($template, qr/class="health_scene_lamp"/, 'and a lamp');
like($template, qr/class="health_scene_orb"/, 'and an orb');
like($template, qr/headache went away/, 'the prompt shows that a resolution can be spoken');

# --- the bundle and the help ------------------------------------------------
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core, qr{/js/manager/health_environments\.js}, 'the data file is a bundle entry');
like($core, qr{health\s*=>\s*\[qw\([^)]*health_environments\.js}, 'and rides in the Health chunk');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/newest feeling you logged dresses it as a place/, 'the help names the body weather');
like($help, qr/two days/, 'and the two-day return to the plain scene');
like($help, qr/my headache went away/, 'and that a resolution clears the glow');

my $doc = read_file("$root/docs/affect-roadmap.md");
like($doc, qr/health_environments\.js/, 'the affect roadmap names the data file');
like($doc, qr/painted backdrop/i, 'and its painted user backdrops');

# --- the scripts parse -------------------------------------------------------
if ($node && -x $node) {
	for my $path (qw(public/js/manager/health_environments.js public/js/manager/health.js)) {
		my $out = `$node --check "$root/$path" 2>&1`;
		is($? >> 8, 0, "$path parses") or diag($out);
	}
}
else {
	skip 'node is not installed', 2;
}

done_testing();
