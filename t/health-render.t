# tests-for: templates/apps/health.html.ep templates/apps/intelligence/guide.html.ep templates/apps/display.html.ep
# covers:    The Health page renders. t/297 compiles every template but never
#            runs one, so the first version called encode_json without importing
#            it and the route 500ed at render time. Executing the unlocked
#            branch catches a missing import or a bare variable.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::Template;
use JawnOSTest;

my $root = JawnOSTest::root();
my $src = read_file("$root/templates/apps/health.html.ep");

# Dark mode: the theme's text token is --ink (universal.css), never --text.
# --text is undefined, so color: var(--text, #111) painted near-black text on
# the dark panel. Guard the template against that regressing.
like($src, qr/var\(--ink/, 'the Health styles read the theme ink variable');
unlike($src, qr/var\(--text/, 'no stale --text theme variable remains');

my $body = {
	locked => 0,
	unlock => '',
	now => 1764000000000,
	private_open => 0,
	health_vocabulary => [ { id => 'discouraged', label => 'Discouraged', weather => 'low', polarity => 28, aliases => ['discouraged', 'down'] } ],
	feeling_actions => { discouraged => [ { app => 'walk', name => 'Walk' } ] },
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
	subjects => [
		{ app => 'jon_ferwerda', name => 'Jonathan Ferwerda', me => 1 },
		{ app => 'sue_bell', name => 'Sue Bell', me => 0 },
	],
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
	guide_characters => [
		{ id => 'jawn', name => 'Jawn' },
		{ id => 'froggoli', name => 'Froggoli' },
	],
	guide_face_html => '',
	guide_speaking_name => 'Jawn',
	guide_character_role => '',
	initiative_budget => { daily => 1 },
	initiative_machines => [ 'Laptop', 'Kitchen' ],
	initiative_machine => 'Kitchen',
	dictate_mic => 'native',
	health_logic => { ok => 0, error => 'locked' },
	health_zone_symptoms => { zones => {}, parts => {} },
	health_checkin => [],
	persona => {
		name => 'Jawn',
		self_description => 'I am the voice of this House.',
		temperament => 'Steady and a little wry.',
		axes => { warmth => 0.7, directness => 0.6, humor => 0.35, formality => 0.25, verbosity => 0.4, initiative => 0.2 },
		examples => [ { yes => 'In voice', no => 'Not voice' } ],
		charter => [ 'Never lie.' ],
		agenda => [ 'Reading the week.' ],
	},
	persona_versions => [
		{ uuid => 'pv2', version => 2, status => 'draft', name => 'Jawn draft', axes => {}, examples => [], charter => [], agenda => [] },
		{ uuid => 'pv1', version => 1, status => 'active', name => 'Jawn', axes => {}, examples => [], charter => [], agenda => [] },
	],
	persona_active_uuid => 'pv1',
	persona_mood => 'curious',
	persona_doing => 'Reading the week.',
	persona_grants => [],
	persona_principal => 'jon_ferwerda',
	coding_feel => 0,
	guide_feel => 1,
	voice_feel => 1,
	voice_feel_confirm => 0,
	coding_confidence => 50,
	feel_coding => [],
	guide_monitor => { turns => 2, surfaces => [ { surface => 'guide', turns => 2, ok => 1, latency_ms => 120, model => 'test-model' } ] },
	voice_ready => 1,
	voice_why => '',
	voice_look => 1,
	voice_profiles => [
		{ uuid => 'vp1', name => 'Jonathan Ferwerda', mic => 'desk', source => 'health', created => 1764000000000, when => 'Sun Nov 24 2024 - 01:20:00PM' },
	],
};

# Bare Mojo::Template has no app helpers, so the padlock include is stubbed;
# the whole template must still compile, and the unlocked branch runs.
my $html = eval {
	Mojo::Template->new(vars => 1, auto_escape => 1, prepend => "sub include { return '' }\n")->render($src, $body);
};
is($@, '', 'the Health template renders without dying') or diag($@);
like($html // '', qr/id="health"/, 'the app root is drawn');
like($html // '', qr/id="health_vocabulary"/, 'the vocabulary block reaches the page');
like($html // '', qr/discouraged/, 'with a vocabulary term');
like($html // '', qr/id="health_feeling_actions"/, 'the feeling-action map reaches the page');
like($html // '', qr/"walk"/, 'with a linked action');
like($html // '', qr/data-pill="now"/, 'the Now pill is drawn');
like($html // '', qr/data-pill="history"/, 'the History pill is drawn');
like($html // '', qr/data-pill="designate"/, 'the Designate pill is drawn');
like($html // '', qr/data-pill="wardrobe"/, 'the Wardrobe pill is drawn');
like($html // '', qr/"headache"/, 'the experience record reaches the page');
like($html // '', qr/data-pill="appointments"/, 'the Appointments pill is drawn');
like($html // '', qr/id="health_appointments"/, 'the Appointments panel is drawn');
like($html // '', qr/data-pill="mood"/, 'the Mood pill is drawn');
like($html // '', qr/id="health_mood"/, 'the Mood panel is drawn');
# The Guide pill and its persona editor moved to the Intelligence app; that
# template is rendered separately, below. Here we only check that Health no
# longer carries them.
unlike($html // '', qr/data-pill="guide"/, 'the Guide pill is gone from Health');
unlike($html // '', qr/id="health_guide"/, 'the Guide panel is gone from Health');
unlike($html // '', qr/id="persona_name"/, 'the persona editor is gone from Health');
like($html // '', qr/id="health_guide_feel"[^>]*checked/, 'the Guide mood switch is drawn and starts checked');
like($html // '', qr/id="health_voice_feel"[^>]*checked/, 'the spoken-turn mood switch is drawn and starts checked');
like($html // '', qr/id="health_prosody"/, 'the prosody log reaches the page');
like($html // '', qr/id="health_appointment_zones"/, 'the placement map reaches the page');
like($html // '', qr/id="health_clothing"/, 'the clothing list reaches the page');
like($html // '', qr/id="health_wardrobe"/, 'the wardrobe reaches the page');
like($html // '', qr/id="health_wardrobe_json"/, 'the wardrobe JSON is embedded');
like($html // '', qr/id="health_subject"/, 'the person picker is drawn');
like($html // '', qr/id="health_feel_text"/, 'the how-are-you-feeling prompt is drawn');
like($html // '', qr/id="health_feel_text"[^>]*enterkeyhint="done"/, 'the prompt asks the phone keyboard for a done key');
like($html // '', qr/<option value="jon_ferwerda" selected/, 'the remembered person is selected');
like($html // '', qr/id="health_initiative_machine"/, 'the hint machine picker is drawn');
like($html // '', qr/<option value="Kitchen" selected/, 'the chosen speaker machine is selected');
like($html // '', qr/id="health_dictate_mic"/, 'the microphone selector is drawn');
like($html // '', qr/<option value="native" selected/, 'the stored microphone choice is selected');
like($html // '', qr/id="health_wardrobe_name"/, 'a garment can be named');
like($html // '', qr/id="health_search"/, 'the appointment search is in the page');
like($html // '', qr/id="health_now_worn"/, 'Now lists the worn garments');
like($html // '', qr/id="health_assign_hint"/, 'the panel says how to place an appointment');
like($html // '', qr/id="health_profile_save"/, 'the body profile form is drawn');
like($html // '', qr/id="health_profile_age"[^>]*value="40"/, 'age starts at the profile value');
like($html // '', qr/id="health_profile_height"[^>]*value="5 ft 9 in"/, 'height starts in the person\'s unit');
like($html // '', qr/id="health_profile_weight"[^>]*value="165.3 lb"/, 'weight starts in the person\'s unit');
like($html // '', qr/id="health_profile_shoulders"/, 'shoulders are editable');
like($html // '', qr/id="health_profile_hips"/, 'hips are editable');
like($html // '', qr/id="health_profile_pant_length"/, 'pant length is editable');
like($html // '', qr/From Jonathan Ferwerda/, 'the page says where a body number came from');

like($html // '', qr/data-view="front"/, 'the Front view is offered');
like($html // '', qr/data-view="back"/, 'the Back view is offered');
like($html // '', qr/id="health_zone_hint"/, 'the part under the pointer is named');
like($html // '', qr/id="health_zoom_pick"/, 'the close-up picker is drawn');
like($html // '', qr/id="health_zoom_back"/, 'the close-up exit is drawn');
like($html // '', qr/>Zoom out</, 'the close-up exit says Zoom out');

# The Guide template renders on its own with the same data, wrapped as the
# Intelligence section sees it. Bare Mojo::Template has no app helpers, so the
# two subs the template calls are stubbed alongside include.
my $guide_src = read_file("$root/templates/apps/intelligence/guide.html.ep");
my $guide_html = eval {
	Mojo::Template->new(vars => 1, auto_escape => 1,
		prepend => "sub include { return '' }\nsub subs::icon_for { return defined \$_[0] ? \$_[0] : '' }\nsub subs::ui { return defined \$_[0] ? \$_[0] : '' }\n")
		->render($guide_src, { intel => $body });
};
is($@, '', 'the Guide template renders without dying') or diag($@);
like($guide_html // '', qr/id="intelligence_guide"/, 'the Guide panel is drawn');
like($guide_html // '', qr/id="health_guide_face"/, 'the Guide pill keeps its portrait');
like($guide_html // '', qr/id="health_guide_character"/, 'the Guide character picker is drawn');
like($guide_html // '', qr/id="health_guide_character_style"/, 'the character style picker is drawn');
like($guide_html // '', qr/<option value="cartoon" selected>Cartoon<\/option>/, 'with Cartoon selected by default');
like($guide_html // '', qr/<option value="semi-realistic"(?: hidden)?>Semi-realistic<\/option>/, 'and Semi-realistic offered (hidden for a character without painted tiers)');
like($guide_html // '', qr/data-character-style="cartoon"/, 'the Guide faces carry the chosen style');
like($guide_html // '', qr/id="health_guide_shuffle_row"[^>]*hidden/, 'the shuffle cadence is hidden when the character is not Shuffle');
like($guide_html // '', qr/<option value="froggoli"/, 'the cast is listed in the picker');
# The Display Accessibility card carries the voice and gaze controls now.
my $display_src = read_file("$root/templates/apps/display.html.ep");
my $display_html = eval {
	Mojo::Template->new(vars => 1, auto_escape => 1,
		prepend => "sub include { return '' }\nsub subs::lang { return defined \$_[0] ? \$_[0] : '' }\nsub subs::ui { return defined \$_[0] ? \$_[0] : '' }\nsub subs::html_text { return defined \$_[0] ? \$_[0] : '' }\nsub subs::signatorial_designer { return 'me' }\nsub subs::device_setter { return 'computer' }\n")
		->render($display_src, {
			devices => [ 'me', 'computer' ], signatorial => 'me', current_device => 'me', machine_class => 'computer',
			state => { me => {} }, landscapes => [], house => [],
			eye_tracking => 1, face_tracking => 1, camera_shutter => 0, eye_click => 0, eye_pointer => 1, eye_edge => 0, eye_drag => 0, eye_right_click => 0,
			face_profiles => [], voice_ready => 1, voice_why => '', voice_look => 1,
			voice_profiles => [ { uuid => 'vp1', name => 'Jonathan', mic => 'desk', when => 'today' } ],
			subjects => [ { app => 'me', name => 'Me' } ],
		});
};
is($@, '', 'the Display template renders without dying') or diag($@);
like($display_html // '', qr/id="health_voice_record"/, 'the Accessibility card draws the voice enrol button');
like($display_html // '', qr/id="health_voice_person"/, 'with the person picker');
like($display_html // '', qr/id="health_voice_look"[^>]*checked/, 'and the naming switch starts checked');
like($display_html // '', qr/class="health_remove health_voice_forget" data-uuid="vp1"/, 'an enrolled profile is listed with Forget');
like($display_html // '', qr/class="display_help_q"/, 'and long gaze hints sit behind a question mark');
like($guide_html // '', qr/id="persona_name"[^>]*value="Jawn"/, 'the persona name is editable');
like($guide_html // '', qr/id="persona_self_description"/, 'the self description is editable');
like($guide_html // '', qr/id="persona_temperament"/, 'the temperament is editable');
like($guide_html // '', qr/id="persona_axis_warmth"/, 'the axes are sliders');
like($guide_html // '', qr/id="persona_axis_initiative"/, 'every axis has a slider');
like($guide_html // '', qr/id="persona_examples"/, 'the example pairs are editable');
like($guide_html // '', qr/id="persona_charter"/, 'the charter is editable');
like($guide_html // '', qr/id="persona_agenda"/, 'the agenda is editable');
like($guide_html // '', qr/id="persona_charter"[^>]*placeholder="[^"]+"/, 'the charter carries a starting-point placeholder');
like($guide_html // '', qr/id="persona_agenda"[^>]*placeholder="[^"]+"/, 'the agenda carries a starting-point placeholder');
like($guide_html // '', qr/id="persona_save"/, 'a draft can be saved');
like($guide_html // '', qr/id="persona_preview"/, 'the draft can be previewed');
like($guide_html // '', qr/id="persona_promote"/, 'a version can be promoted');
like($guide_html // '', qr/id="persona_revert"/, 'an earlier version can be restored');
like($guide_html // '', qr/id="persona_versions"/, 'the versions are selectable');
like($guide_html // '', qr/<option value="pv1"[^>]*selected/, 'the active version is selected');
like($guide_html // '', qr/test-model/, 'the monitor names the model by surface');
like($guide_html // '', qr/Reading the week\./, 'the doing line reaches the panel');
like($guide_html // '', qr/curious/, 'the current mood reaches the panel');

# A private note is free text and lands in a <script> tag; a closing tag in it
# must not break out. The controller escapes '<' before the page sees the JSON.
my $evil_body = {
	%{$body},
	private_open => 1,
	appointments => [ { uuid => 'u1', app => 'private', title => '</script><b>x</b>', timestamp => 1764000000000, notes => '<img>', private => 1 } ],
	experiences => [],
};
my $evil = eval {
	Mojo::Template->new(vars => 1, auto_escape => 1, prepend => "sub include { return '' }\n")->render($src, $evil_body);
};
unlike($evil // '', qr{</script><b>x</b>}, 'an appointment note cannot close the JSON script tag');
ok(index($evil // '', '\\u003c') >= 0, 'the angle bracket is escaped instead');

done_testing();
