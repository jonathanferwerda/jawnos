# tests-for: templates/apps/health.html.ep public/js/manager/health.js lib/JawnOS/Controller/manager_health_app.pm
# covers:    The Mood chart has a dated axis and a per-day energy average, and
#            the words' own valence is drawn from the feel facts' polarity. The
#            valence track never reads an acoustic field (rms, zcr, peak): the
#            words say what, the voice says only how loud. The template emits
#            the feel week as guarded JSON, and the template still renders under
#            the same harness t/health-render.t uses.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(decode_json);
use Mojo::Template;
use JawnOSTest;

my $root = JawnOSTest::root();
my $template_src = read_file("$root/templates/apps/health.html.ep");
my $js  = read_file("$root/public/js/manager/health.js");
my $ctl = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");

# ------------------------------------------------------------ the template
like($template_src, qr/id="health_mood_chart"/, 'the Mood chart mount is still on the page');
like($template_src, qr/id="health_feel_week"/, 'the template names the feel-week JSON block');
like($template_src, qr/\$health_logic->\{facts\}/, 'the block reads the raw derivation facts');
like($template_src, qr/'feel'/, 'and selects the feel terms');
like($template_src, qr/\$feel_json =~ s\{<\}/, 'it escapes an angle bracket like the other JSON blocks');

# The controller hands the derivation to the page; the template does not invent it.
like($ctl, qr/health_logic\s*=>/, 'the route passes health_logic to the page');
like($ctl, qr/health_logic_derive/, 'from the Health derivation');

# ---------------------------------------------------------------- the script
like($js, qr/#health_feel_week/, 'health.js reads the feel-week block');
like($js, qr/function healthLoadFeelWeek/, 'it loads the feel week into its own state');
like($js, qr/health_mood_day_label/, 'the chart draws dated day labels');
like($js, qr/health_mood_day_tick/, 'with a tick per day');
like($js, qr/health_mood_day_line/, 'the voice gets a per-day average line');
like($js, qr/health_mood_day_dot/, 'and a larger per-day dot');
like($js, qr/health_mood_valence_bar/, 'the words get a per-day valence bar');
like($js, qr/health_mood_valence_line|health_mood_valence_dot/, 'and a per-turn valence series');
like($js, qr/\(polarity - 50\) \/ 50/, 'valence normalises polarity to -1..1');
like($js, qr/parseFloat\(feelRows\[f\]\[5\]\)/, 'polarity comes from the feel fact');
like($js, qr/parseFloat\(feelRows\[f\]\[6\]\)/, 'the timestamp comes from the feel fact');
like($js, qr/healthT\("Words' valence"\)/, 'the valence legend is translated');
like($js, qr/laneOrder\.push\('coding'\)/, 'the coding readings get their own lane');
like($js, qr/yCoding\(cval\[cp\]\)/, 'the coding series uses the coding lane');
unlike($js, qr/yValence\(cval/, 'the coding series is not drawn on the words lane');
like($js, qr/health_mood_coding_zero/, 'the coding lane carries its own zero line');
like($template_src, qr/#health \.health_mood_coding_zero/, 'the template styles the coding lane zero line');

# Valence must never be inferred from the voice. No assignment to valence or
# polarity may read rms, zcr or peak.
unlike($js, qr/(?:valence|polarity)\s*=[^;\n]*(?:rms|zcr|peak)/i,
	'no valence/polarity assignment reads an acoustic field');
unlike($js, qr/fval\.push\([^;]*(?:rms|zcr|peak)/i,
	'the valence series is never fed an acoustic field');

# ------------------------------------------------------- the render harness
my $body = {
	locked => 0,
	unlock => '',
	now => 1764000000000,
	private_open => 0,
	health_vocabulary => [],
	health_zone_symptoms => { zones => {}, parts => {} },
	health_checkin => [],
	feeling_actions => {},
	appointments => [],
	appointment_zones => {},
	clothing => [],
	wardrobe => { articles => [], worn => [] },
	profile => {
		sex => 'neutral', age => 40, height_cm => 175, weight_kg => 75,
		shoulders_cm => 43, hips_cm => 100, pant_length_cm => 80,
		display => {
			height => '5 ft 9 in', weight => '165.3 lb',
			shoulders => '16.9 in', hips => '39.4 in', pant_length => '31.5 in',
		},
		sources => { weight_kg => 'measurement' },
		measurement_name => 'Jonathan Ferwerda',
	},
	experiences => [ { zone => 'head', kind => 'headache', severity => 0.6, ts => 1764000000000 } ],
	subjects => [ { app => 'jon_ferwerda', name => 'Jonathan Ferwerda', me => 1 } ],
	subject => 'jon_ferwerda',
	prosody => [ { ts => 1764000000000, rms => 0.18 }, { ts => 1764000060000, rms => 0.12 } ],
	prosody_summary => { n => 2, mean_rms => 0.15, low => 0 },
	prosody_sources => [qw(keyboard guide recording call other)],
	initiative_voice => 1,
	thejawn_companion => 0,
	thejawn_companion_size => 'medium',
	guide_character => 'jawn',
	guide_weather_clothes => 0,
	guide_env_pad => 0,
	guide_shuffle_minutes => [ { id => 720, name => '12 hours' } ],
	guide_shuffle_minutes_value => 720,
	guide_characters => [ { id => 'jawn', name => 'Jawn' }, { id => 'froggoli', name => 'Froggoli' } ],
	guide_face_html => '',
	guide_speaking_name => 'Jawn',
	guide_character_role => '',
	initiative_budget => { daily => 1 },
	initiative_machines => [ 'Laptop', 'Kitchen' ],
	initiative_machine => 'Kitchen',
	dictate_mic => 'auto',
	persona => {},
	persona_versions => [],
	persona_active_uuid => '',
	persona_mood => 'calm',
	persona_doing => '',
	persona_grants => [],
	persona_principal => 'jon_ferwerda',
	coding_feel => 0,
	guide_feel => 0,
	voice_feel => 1,
	voice_feel_confirm => 0,
	coding_confidence => 50,
	feel_coding => [],
	guide_monitor => { turns => 0, surfaces => [] },
	voice_ready => 1,
	voice_why => '',
	voice_look => 1,
	voice_profiles => [],
	health_logic => {
		ok => 1,
		facts => [
			[ 'feel', 'jon_ferwerda', 'tired', 'none', 60, 20, 1764000000000, '2025-11-24' ],
			[ 'feel', 'jon_ferwerda', 'joy',   'none', 80, 90, 1764003600000, '2025-11-24' ],
			[ 'exp',  'jon_ferwerda', 'head', 'headache', 0.6, 1764000000000, '2025-11-24' ],
		],
		suggest_rest => [], recur => [], text => [],
	},
};

my $render = sub {
	my ($vars) = @_;
	my $html = eval {
		Mojo::Template->new(vars => 1, auto_escape => 1, prepend => "sub include { return '' }\n")
			->render($template_src, $vars);
	};
	return ($html, $@);
};

my ($html, $err) = $render->($body);
is($err, '', 'the Health template still renders under the t/health-render harness') or diag($err);
like($html // '', qr/id="health_mood_chart"/, 'the unlocked page carries the chart');
ok(-e "$root/t/health-render.t", 'the existing render test is still present');

my ($feel_json) = ($html // '') =~ m{id="health_feel_week">(.*?)</script>}s;
ok(defined $feel_json, 'the feel week reaches the page as JSON');
my $feel_terms = defined $feel_json ? eval { decode_json($feel_json) } : undef;
is(ref $feel_terms, 'ARRAY', 'the feel week parses as an array');
is(scalar @{ $feel_terms || [] }, 2, 'only the feel facts are emitted, not the experiences');
is($feel_terms->[0][0], 'feel', 'each emitted term is a feel');
is($feel_terms->[0][5], 20, 'the polarity travels to the page');

# A locked page shows the padlock only; the feel week must not leak.
my ($locked_html, $locked_err) = $render->({ %$body, locked => 1, health_logic => { ok => 0, error => 'locked' } });
is($locked_err, '', 'the locked page renders');
unlike($locked_html // '', qr/health_feel_week/, 'a locked page emits no feel week');

# A derivation with no feel facts emits no block either.
my ($empty_html, $empty_err) = $render->({ %$body, health_logic => { ok => 0, error => 'datalog_missing' } });
is($empty_err, '', 'a page with no derivation renders');
unlike($empty_html // '', qr/health_feel_week/, 'no feel facts, no feel-week block');

done_testing();
