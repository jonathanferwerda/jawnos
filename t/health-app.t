# tests-for: lib/JawnOS/Routes/manager_health_app.pm lib/JawnOS/Controller/manager_health_app.pm templates/apps/health.html.ep public/js/manager/health.js public/js/manager/health_history.js public/js/manager/health_appointments.js public/js/manager/health_wear.js public/js/manager/health_profile.js public/js/manager/health_wardrobe.js public/js/manager/health_search.js lib/JawnOS/Routes.pm lib/JawnOS/Manager/Core1_tables_hooks.pm perl/gb/02_labels_and_collectives.pl perl/help/topics_apps.pl templates/start_menu/start_menu.html.ep templates/padlock.html.ep public/js/manager/windows/01_storage.js lib/JawnOS/Domain/Feel.pm
# covers:    The Health app (internal id health): its routes, the padlock it joins,
#            the parametric body and the pills, the body profile and its units,
#            the wardrobe with wear counts, the appointment search and the
#            start-menu icon and help topic.

use strict;
use warnings;
use utf8;

use FindBin qw($Bin);
use Test::More;
use File::Slurp qw(read_file);

my $root = "$Bin/..";

sub slurp {
	my ($file) = @_;
	return read_file("$root/$file");
}

# --- routes ------------------------------------------------------------------
my $routes = slurp('lib/JawnOS/Routes/manager_health_app.pm');
like($routes, qr{\[92311,\s*'get',\s*'/manager/wellness',\s*'action_92311'\]},
	'the page route opens the Health window');
like($routes, qr{\[92315,\s*'post',\s*'/manager/wellness/experiences',\s*'action_92315'\]},
	'the write route saves the experience list');
like($routes, qr{\[92319,\s*'post',\s*'/manager/wellness/appearance',\s*'action_92319'\]},
	'the appearance route saves the body and the old placement');
like($routes, qr{\[92323,\s*'post',\s*'/manager/wellness/wardrobe',\s*'action_92323'\]},
	'the wardrobe route owns the garments');
like($routes, qr{\[92327,\s*'get',\s*'/manager/wellness/search',\s*'action_92327'\]},
	'the search route reads every app');
like($routes, qr{\[92331,\s*'post',\s*'/manager/wellness/appointments',\s*'action_92331'\]},
	'the appointment route creates, places and unplaces');

# The probe at /manager/health belongs to the supervisor and must not be taken
# over by the app.
unlike($routes, qr{'/manager/health'}, 'the app does not claim the health probe');

my $names = slurp('lib/JawnOS/Routes.pm');
like($names, qr/\bmanager_health_app\b/, 'the route module is registered in @NAMES');

# --- controller --------------------------------------------------------------
my $controller = slurp('lib/JawnOS/Controller/manager_health_app.pm');
like($controller, qr/^sub action_92311\b/m, 'the page action is defined');
like($controller, qr/^sub action_92315\b/m, 'the write action is defined');
like($controller, qr/^sub action_92319\b/m, 'the appearance action is defined');
like($controller, qr/^sub action_92323\b/m, 'the wardrobe action is defined');
like($controller, qr/^sub action_92327\b/m, 'the search action is defined');
like($controller, qr/^sub action_92331\b/m, 'the appointment action is defined');
like($controller, qr/sub _health_guide_feel_on\b/, 'the Guide mood read has its gate');
like($controller, qr/op eq 'guide_feel'/, 'and the switch is saved through the same route');
my $gate_uses = () = $controller =~ /media_unlock_open\(\$c,\s*'health'\)/g;
cmp_ok($gate_uses, '>=', 6, 'every write action checks the media grant for health');

# --- padlock membership ------------------------------------------------------
my $core = slurp('lib/JawnOS/Manager/Core1_tables_hooks.pm');
like($core, qr/our \@media_unlock_apps = qw\/[^\/]*\bhealth\b[^\/]*\//,
	'health is a media-padlock app');
like($core, qr/\bhealth\s*=>\s*\[qw\([^)]*\/js\/manager\/health\.js[^)]*\)\]/,
	'its script is a lazy app chunk');
like($core, qr/\bhealth_toggle\s*=>\s*'health'/, 'the start-menu icon loads the chunk');
like($core, qr{/js/manager/health_wardrobe\.js}, 'the wardrobe module is in the app chunk');
like($core, qr{/js/manager/health_search\.js}, 'the search module is in the app chunk');

my $windows_js = slurp('public/js/manager/windows.js');
like($windows_js, qr/app == 'health'/, 'a restored Health window is drawn locked');
my $stack_js = slurp('public/js/manager/windows/03_stack.js');
like($stack_js, qr/app == 'health'/, 'closing the window locks it on the server too');
my $ws_js = slurp('public/js/manager/websocket.js');
like($ws_js, qr/'folders',\s*'health'/, 'a reconnect re-reads Health unlocked only');
my $unlock_js = slurp('public/js/universal/03_unlock_requests_media_locks.js');
like($unlock_js, qr/'folders',\s*'health'/, 'the lock list includes Health');
like($unlock_js, qr/a === 'health'/, 'lockdown has a Health branch');
like($unlock_js, qr/healthFetch/, 'unlock refresh calls the Health fetch');

my $part31 = slurp('lib/JawnOS/Manager/Part31.pm');
like($part31, qr/locker\|gallery\|music\|folders\|security\|private\|health/,
	'the unlock mode accepts health');

my $security = slurp('lib/JawnOS/Controller/manager_security.pm');
like($security, qr/gallery\|music\|folders\|private\|health/,
	'the media lock route accepts health');

my $padlock = slurp('templates/padlock.html.ep');
like($padlock, qr/gallery\|music\|folders\|health\|private/,
	'the in-app padlock modes are named');
like($padlock, qr/unless \(\$frame_mode =~ \/\^\(\?:gallery\|music\|folders\|health\|private\)\$\//,
	'an app padlock shows the art and the ways in, without the message text');
like($padlock, qr/The house is locked\./, 'the full lock screen keeps its message');
# The shared padlock must fit the window it is centred in, and it wears one
# fixed surface - black with white text - so the locked screen and an app's
# padlock look the same and the fingerprint refusal never sits on a random
# colour of the theme.
like($padlock, qr/max-height:\s*calc\(100%\s*-\s*16px\)/, 'a tall padlock is capped to its box');
like($padlock, qr/overflow-y:\s*auto/, 'and its own ways in scroll rather than spill out');
like($padlock, qr/my \$frame_colour = '#000000'/, 'the frame is black, not a random theme colour');
like($padlock, qr/my \$frame_ink = '#ffffff'/, 'with white text');
unlike($padlock, qr/random_colour_grabber/, 'no random colour is picked for the frame');
like($padlock, qr/background-color:<%=\s*\$frame_colour %>;color:<%=\s*\$frame_ink %>;/, 'and both are inline on the frame');
like($padlock, qr/\.padlock_fingerprint_status\s*\{[^}]*color:\s*inherit/s, 'the refusal inherits the frame ink, not a fixed black');

# --- the page -----------------------------------------------------------------
my $template = slurp('templates/apps/health.html.ep');
like($template, qr/id="health"/, 'the app root is #health');
like($template, qr/data-profile=/, 'the profile reaches the browser');
like($template, qr/include 'padlock',\s*mode => 'health'/, 'a locked page shows the padlock');
like($template, qr/include 'padlock',\s*mode => 'health',\s*fingerprint => 1,\s*compact => 1/, 'Health uses the compact padlock, so its ways in fit a phone window');
like($template, qr/data-pill="now"/, 'the Now pill exists');
like($template, qr/data-pill="history"/, 'the History pill exists');
like($template, qr/data-pill="designate"/, 'the Designate pill exists');
like($template, qr/data-pill="wardrobe"/, 'the Wardrobe pill exists');
like($template, qr/data-pill="appointments"/, 'the Appointments pill exists');
like($template, qr/data-pill="mood"/, 'the Mood pill exists');
like($template, qr/id="health_mood"/, 'the Mood panel exists');
like($template, qr/id="health_guide_feel"/, 'the Mood panel carries the Guide mood switch');
unlike($template, qr/id="health_thejawn"/, 'the duplicate portrait is gone from Now');
like($template, qr/id="health_prosody"/, 'the prosody log reaches the browser');
like($template, qr/id="health_body"/, 'the body is drawn into an SVG');
like($template, qr/id="health_experiences"/, 'the record reaches the browser');
like($template, qr/id="health_now_worn"/, 'Now lists the worn garments');
like($template, qr/id="health_search"/, 'Designate has the appointment search');

my $health_js = slurp('public/js/manager/health.js');
like($health_js, qr/function healthMaker\b/, 'the opener fetches the page');
like($health_js, qr/function healthFetch\b/, 'a refresh fetches the page with its token');
like($health_js, qr/function healthFigure\b/, 'the figure is built from the profile');
like($health_js, qr/healthZoneAnchors/, 'zones and glows share one geometry');
like($health_js, qr/health_hit/, 'a zone takes the press');
like($health_js, qr/health_glow/, 'an experience glows');
like($health_js, qr/healthWardrobeInit/, 'the main script loads the wardrobe');
like($health_js, qr/healthSearchInit/, 'the main script loads the appointment search');
like($health_js, qr/healthGarments/, 'the figure draws the garments');
like($health_js, qr/data-remove/, 'Now removes one feeling');
like($health_js, qr/data-unwear/, 'Now removes one garment');
like($health_js, qr/start_uuid/, 'adding a feeling starts its session');
like($health_js, qr/shoulders_cm/, 'the shoulders shape the outline');
like($health_js, qr/pant_length_cm/, 'the pant length shapes the legs');
like($health_js, qr/function healthHair\b/, 'the figure wears the profile hair');
like($health_js, qr/hairColor/, 'age greys the hair in the geometry');
like($health_js, qr/stroke:#ffe3c2/, 'limbs draw as filled skin capsules, not sticks');
like($health_js, qr/health_limb_skin/, 'and the skin stroke is its own layer');
like($template, qr/\.health_hair\s*\{/, 'the hair has its outline style');
like($template, qr/\.health_cheek\s*\{/, 'and the cartoon cheeks do too');
like($health_js, qr/function healthRenderMood\b/, 'the mood chart draws');
like($health_js, qr/function healthRememberedChoice\b/, 'the pill choice is read back from memory');
like($health_js, qr/jawnos_health_pill/, 'and saved under the health pill key');
like($health_js, qr/healthRememberChoice\('jawnos_health_view'/, 'the body side is remembered too');
like($health_js, qr/healthLoadProsody/, 'the page loads the prosody log');
like($health_js, qr/#health_guide_feel/, 'the page posts the Guide mood switch');
unlike($health_js, qr/#health_thejawn\s+svg/, 'the removed Now portrait is not mounted');

# --- registry, start menu and help -------------------------------------------
my $labels = slurp('perl/gb/02_labels_and_collectives.pl');
like($labels, qr/^\thealth => \{ icon =>/m, 'the app is known with an icon');

my $menu = slurp('templates/start_menu/start_menu.html.ep');
like($menu, qr/id="health_toggle"/, 'the start menu carries the icon');
like($menu, qr/subs::ui\('Health'\)/, 'and names it Health');

my $topics = slurp('perl/help/topics_apps.pl');
like($topics, qr/\$topic\{'health'\}\s*=/, 'the help topic exists');
like($topics, qr/title => 'Health'/, 'the help topic is named Health');
like($topics, qr/category => 'apps', app => 'health'/, 'the topic is filed as the Health app');
like($topics, qr/Read my mood from[\s\S]*The Guide reads a feeling/, 'the topic names the Guide mood switch');
like($topics, qr/'Clothes'/, 'the help names the Clothes pill');
ok(-e "$root/templates/apps/health.html.ep", 'the named template exists');

# --- the feeling record and the person picker --------------------------------
my $feel = slurp('lib/JawnOS/Domain/Feel.pm');
like($feel, qr/^sub health_feel_write\b/m, 'the shared Domain writer is defined');
like($controller, qr/return &subs::health_feel_write\(\@_\)/, 'the controller delegates to it');
like($controller, qr/^sub _health_subjects\b/m, 'the person list is defined');
like($controller, qr/^sub _health_subject\b/m, 'the remembered person is defined');
like($controller, qr/\$op eq 'feel'/, 'the appointment route records a feeling');
like($controller, qr/\$op eq 'subject'/, 'the appointment route remembers the person');
like($controller, qr/setting => 'subject'/, 'the remembered person is a setting');
like($feel, qr/measures => encode_json/, 'a feeling carries its measures');
like($controller, qr/^sub _health_feel_parse\b/m, 'a description is parsed into feelings');
like($controller, qr/^sub _health_feel_clean\b/m, 'the parsed feelings are cleaned to the closed vocabulary');
like($controller, qr/evaluation_model_call_role/, 'the parser asks the model');
like($controller, qr/_health_feel_parse\(\$text\)/, 'a description is split before it is written');
like($template, qr/id="health_subject"/, 'the page has a person picker');
like($template, qr/id="health_feel_text"/, 'the page has the how-are-you-feeling prompt');
like($template, qr/How are you feeling\?/, 'the prompt asks how you feel');
like($health_js, qr/op: 'feel'/, 'the page records a feeling');
like($health_js, qr/op: 'subject'/, 'the page remembers the person');
like($health_js, qr/healthWellnessPost/, 'both writes share one poster');
like($topics, qr/How are you feeling\?/, 'the help names the prompt');

# --- the body map -------------------------------------------------------------
# The browser draws the zones and the server validates them, so the two lists
# must be the same set; otherwise a tap records a zone the write route drops.
my $js_source = slurp('public/js/manager/health.js');
my $feel_src = slurp('lib/JawnOS/Domain/Feel.pm');
my ($zone_src) = $feel_src =~ /my \@zone_ids = qw\((.*?)\);/s;
ok(defined $zone_src, 'the server zone list is readable');
my @server_zones = sort grep { length } split /\s+/, ($zone_src // '');
my ($client_zone_src) = $js_source =~ /var healthZoneOrder = \[(.*?)\];/s;
my @client_raw = ($client_zone_src // '') =~ /'([a-z_]+)'/g;
my @client_zones = sort @client_raw;
is_deeply(\@client_zones, \@server_zones, 'the browser and the server list the same body zones');

my %zone_has = map { $_ => 1 } @server_zones;
foreach my $wanted (qw(hand_left finger_left foot_left toe_left eye_left upper_back)) {
	ok($zone_has{$wanted}, "$wanted is a zone");
}

my ($kind_src) = $feel_src =~ /my \@kind_ids = qw\((.*?)\);/s;
my @server_kinds = sort grep { length } split /\s+/, ($kind_src // '');
my ($client_kind_src) = $js_source =~ /var healthKindOrder = \[(.*?)\];/s;
my @client_kind_raw = ($client_kind_src // '') =~ /'([a-z_]+)'/g;
my @client_kinds = sort @client_kind_raw;
is_deeply(\@client_kinds, \@server_kinds, 'the browser and the server list the same ailments');

# The first slice's limb zones are gone; a saved one must land on a new part,
# on the way in and on the way out, instead of disappearing.
my ($alias_src) = $feel_src =~ /my %zone_alias = \((.*?)\);/s;
my %alias = ($alias_src // '') =~ /(\w+)\s*=>\s*'([a-z_]+)'/g;
is_deeply(\%alias, {
	left_arm => 'upper_arm_left', right_arm => 'upper_arm_right',
	left_leg => 'thigh_left', right_leg => 'thigh_right',
}, 'legacy limb zones map onto the new parts');
foreach my $from (sort keys %alias) {
	ok($zone_has{ $alias{$from} }, "the $from alias lands on a real zone");
}
my $alias_uses = () = $controller =~ /subs::health_zone_alias\(\)/g;
cmp_ok($alias_uses, '>=', 2, 'the alias applies on the way in and on the way out');

# --- close-up detail regions --------------------------------------------------
# Every zone opens a close-up and every close-up draws finer parts, or a zoomed
# part would be a dead end. The map lives in the browser beside the outline.
my ($region_src) = $js_source =~ /var healthZoneRegion = \{(.*?)\};/s;
my %region_of = ($region_src // '') =~ /(\w+)\s*:\s*'([a-z_]+)'/g;
foreach my $zone (@server_zones) {
	ok($region_of{$zone}, "$zone opens a close-up region");
}
my ($detail_src) = $js_source =~ /var healthDetailRegions = \{(.*?)\n\};/s;
foreach my $rid (qw(head torso_front torso_back pelvis arm_left arm_right hand_left hand_right leg_left leg_right foot_left foot_right)) {
	like($detail_src // '', qr/\b\Q$rid\E\s*:/, "$rid is a close-up region");
}
# The hand is the example the request named: palm, fingers, knuckles and nails.
like($js_source, qr/\bpart\('palm'/, 'the hand close-up has a palm');
like($js_source, qr/\bpart\('index'/, 'it has individual fingers');
like($js_source, qr/\bpart\('knuckle_index'/, 'it has knuckles');
like($js_source, qr/\bpart\('nail_index'/, 'it has fingernails');
like($js_source, qr/function healthZoomTo\b/, 'a part can be opened close up');
like($js_source, qr/healthZoomGroups/, 'close-ups group by body part');
like($js_source, qr/<details class="health_zoom_group">/, 'each body part is an accordion');
like($js_source, qr/data-zoom-to="/, 'each subtype is a menu item');
like($js_source, qr/function healthZoomMenuHide\b/, 'the menu closes after a choice');
like($template, qr/id="health_zoom_menu"/, 'the stage carries the close-up menu');
like($js_source, qr/data-subzone/, 'a close-up part carries its finer name');
like($js_source, qr/\bentry\.part\s*=/, 'a tap records the finer part beside its zone');
like($controller, qr/part\s*=>\s*\$part/, 'the write keeps the finer part name');
like($template, qr/id="health_zoom_pick"/, 'the stage offers a close-up picker');
like($template, qr/id="health_zoom_back"/, 'a close-up offers a way back');

# The head opens again into its parts a person can name: the eye's components,
# the mouth's individual teeth, the ear and the nose.
foreach my $rid (qw(eye_left eye_right mouth ear_left ear_right nose)) {
	like($detail_src // '', qr/\b\Q$rid\E\s*:/, "$rid is a deeper close-up");
}
foreach my $pid (qw(pupil iris sclera upper_eyelid eyelashes tear_duct uvula tongue helix lobe nostril_left septum)) {
	like($js_source, qr/\b(?:part|healthDetailPart)\('\Q$pid\E'/, "the close-up has $pid");
}
foreach my $pid (qw(frontal_sinus sphenoid_sinus ethmoid_left ethmoid_right
	maxillary_sinus_left maxillary_sinus_right eardrum middle_ear ossicles
	eustachian_tube cochlea semicircular_canals)) {
	like($js_source, qr/\b(?:part|healthDetailPart)\('\Q$pid\E'/, "the close-up has $pid");
}
like($js_source, qr/var zone = 'ear' \+ z;/, 'the ear close-ups keep the ear_left and ear_right zones');
like($template, qr/\.health_anatomy_cavity\s*\{/, 'the sinus and inner-ear cavities have a template style');
like($js_source, qr/'tooth_upper_'\s*\+\s*sideWord/, 'the upper teeth are individual');
like($js_source, qr/'tooth_lower_'\s*\+\s*sideWord/, 'the lower teeth are individual');
like($js_source, qr/function healthZoomUp\b/, 'Zoom out goes up one level');
like($js_source, qr/parent:\s*'head'/, 'a deeper close-up returns to the head');
like($js_source, qr/healthDetailDeepOrder/, 'the picker lists the deeper close-ups');
like($template, qr/subs::ui\('Zoom out'\)/, 'the close-up exit is Zoom out');

# Every literal zone a detail part carries must be a real server zone, or a tap
# would record a place the write route drops.
my %detail_zone_seen;
my @detail_zones = $js_source =~ /healthDetailPart\('[a-z0-9_]+',\s*'[^']*',\s*'([a-z_]+)'(?!\s*\+)/g;
foreach my $z (@detail_zones) {
	next if $detail_zone_seen{$z}++;
	ok($zone_has{$z}, "detail part zone $z is a real zone");
}

# Reproductive and breast health: the chest and pelvis close-ups name the
# finer parts, with the sex-specific ones limited to the matching profile sex.
foreach my $pid (qw(breast_left breast_right nipple_left nipple_right vulva labia clitoris
	vaginal_opening pubic_area perineum penis glans scrotum testis_left testis_right
	genitals)) {
	like($js_source, qr/\bhealthDetailPart\('\Q$pid\E'/, "the close-ups have $pid");
}
foreach my $pid (qw(uterus cervix vagina ovary_left ovary_right fallopian_tube_left
	fallopian_tube_right prostate seminal_vesicle_left seminal_vesicle_right
	vas_deferens_left vas_deferens_right)) {
	like($js_source, qr/\bhealthDetailPart\('\Q$pid\E'/, "the inside views have $pid");
}
like($js_source, qr/healthPelvisInteriorArt\(profile\)/, 'the inside pelvis art follows the profile sex');
like($js_source, qr/\['female'\]\),/, 'some parts are limited to a sex');

# Endocrine anatomy: the thyroid in the neck, the adrenal glands on the kidneys,
# and the hypothalamus and pineal gland in the brain.
foreach my $pid (qw(thyroid_left thyroid_right thyroid_isthmus)) {
	like($js_source, qr/\bhealthDetailPart\('\Q$pid\E'/, "the head close-up has $pid");
}
foreach my $pid (qw(adrenal_left adrenal_right hypothalamus pineal)) {
	like($js_source, qr/\bhealthDetailPart\('\Q$pid\E'/, "the endocrine close-up has $pid");
}
like($js_source, qr/data-part="thyroid_left"/, 'the head close-up draws the thyroid gland');
like($js_source, qr/data-part="adrenal_left"/, 'the belly view draws the adrenal glands');
like($js_source, qr/data-part="hypothalamus"/, 'the brain draws the hypothalamus');
like($js_source, qr/data-part="pineal"/, 'and the pineal gland');

# The organs under the skin: four cut-away views, reached from the picker and
# from the part they sit in.
foreach my $rid (qw(brain inside_chest inside_belly inside_pelvis)) {
	like($detail_src // '', qr/\b\Q$rid\E\s*:/, "$rid is an inside view");
}
foreach my $pid (qw(cerebrum cerebellum frontal_lobe spinal_cord heart left_lung right_lung trachea aorta diaphragm liver gallbladder pancreas spleen small_intestine large_intestine appendix kidney_left bladder rectum ureter_left pubic_bone thymus pericardium aortic_valve mitral_valve pulmonary_valve tricuspid_valve left_coronary right_coronary superior_vena_cava inferior_vena_cava pulmonary_artery pulmonary_veins)) {
	like($js_source, qr/\b(?:part|healthDetailPart)\('\Q$pid\E'/, "the inside view has $pid");
}
# Lymphatic and immune anatomy: the tonsils and adenoids in the mouth, the
# cervical, axillary and inguinal nodes, the thymus above the heart and the
# spleen in the belly, all in the existing body zones.
foreach my $pid (qw(tonsil_left tonsil_right adenoid cervical_node_left
	cervical_node_right axillary_node_left axillary_node_right
	inguinal_node_left inguinal_node_right thymus spleen)) {
	like($js_source, qr/\bhealthDetailPart\('\Q$pid\E'/, "the close-ups have lymphatic part $pid");
}
like($js_source, qr/data-part="tonsil_left"/, 'the mouth art draws the left tonsil');
like($js_source, qr/data-part="tonsil_right"/, 'and the right tonsil');
like($js_source, qr/data-part="adenoid"/, 'the adenoids sit in the throat');
like($js_source, qr/data-part="cervical_node_left"/, 'the head art draws the cervical nodes');
like($js_source, qr/data-part="axillary_node_left"/, 'the torso art draws the axillary nodes');
like($js_source, qr/data-part="inguinal_node_left"/, 'the pelvis art draws the inguinal nodes');
like($js_source, qr/data-part="thymus"/, 'the chest art draws the thymus');
like($js_source, qr/data-part="spleen"/, 'the belly art tags the spleen');
like($js_source, qr/healthDetailInsideOrder/, 'the picker lists the inside views');
like($js_source, qr/healthDetailDeepOrder\s*=\s*\[[^\]]*'skin'/s, 'the picker lists the skin cross-section');
foreach my $pid (qw(epidermis dermis subcutis hair_follicle sweat_gland sebaceous_gland nerve_ending nail)) {
	like($js_source, qr/\bhealthDetailPart\('\Q$pid\E'/, "the skin close-up has $pid");
}

# The skeleton layer: a whole-body option beside the skin layer with its own
# remembered state and chips, keeping the same zone hits and gaze eyes.
like($js_source, qr/^function healthFigureLayer\b/m, 'the figure has a named layer helper');
like($js_source, qr/^function healthSkeletonArt\b/m, 'the whole-body skeleton is its own vector drawing');
unlike($js_source, qr/jawnos_health_layer/, 'the body layer is not remembered');
like($js_source, qr/healthLayer: 'clothes'/, 'every open starts on the clothes layer');
like($js_source, qr/function healthNervousArt\b/, 'the nervous system is drawn');
like($js_source, qr/M 84 168 Q 82 222/, 'the head close-up neck meets the head');
like($js_source, qr/cx="120" cy="166"/, 'the ear cochlea sits inside the ear');
like($js_source, qr/M 38 86 Q 130 28 222 86/, 'the mouth upper lip overlaps the mouth');
like($js_source, qr/viewBox: '0 0 200 356'/, 'the arm close-up ends in a hand');
like($js_source, qr/^function healthSyncLayerPick\b/m, 'the layer dropdown stays in sync with the window');
like($js_source, qr/healthFigure\(profile, st\.healthView, healthDrawnClothing\(\), undefined, st\.healthLayer\)/,
	'the whole-body draw passes the layer through');
like($template, qr/id="health_layer_pick"/, 'the body layer is a dropdown');
like($template, qr/value="clothes"/, 'with Clothes first');
like($template, qr/value="skin"/, 'then Skin');
like($template, qr/value="nervous"/, 'then Nervous');
like($template, qr/value="skeletal"/, 'then Skeletal');
like($template, qr/#health \.health_bone\s*\{/, 'the skeleton bones have their fill and ink');
like($template, qr/#health \.health_bone_rib\s*\{/, 'and the ribs their own bone stroke');
like($template, qr/#health \.health_skin_epidermis\s*\{/, 'the skin close-up layers have their own paint');
like($js_source, qr/'inside_chest'\)/, 'the chest opens the chest inside');
like($js_source, qr/'inside_belly'\)/, 'the belly opens the organs inside');
like($js_source, qr/'inside_pelvis'\)/, 'the pelvis opens the organs inside');
like($js_source, qr/'brain'\)/, 'the head opens the brain');

# --- history animation and the now list ---------------------------------------
my $history_js = slurp('public/js/manager/health_history.js');
like($history_js, qr/function healthPillChanged\b/, 'the History pill installs the animation');
like($history_js, qr/healthGlowProvider\s*=/, 'the animation drives the body through the glow provider');
like($history_js, qr/healthAnimPlayhead/, 'the playhead is a real position');
like($js_source, qr/healthGlowProvider/, 'the main script asks the provider for the glow list');

my $appointments_js = slurp('public/js/manager/health_appointments.js');
like($appointments_js, qr/#health_appointments/, 'the panel reads the server list');
like($appointments_js, qr/#health_appointment_zones/, 'and the saved placements');
like($appointments_js, qr{/manager/wellness/appointments}, 'a placement is written through the appointment route');
like($appointments_js, qr/healthAssignUuid/, 'one appointment is armed for the next body tap');
like($appointments_js, qr/healthAppointmentPost\('place'|op: 'place'/, 'placing starts the appointment');
like($appointments_js, qr/healthAppointmentPost\('unplace'|op: 'unplace'/, 'removing stops it');

# --- the wardrobe -------------------------------------------------------------
my $wear_js = slurp('public/js/manager/health_wear.js');
like($wear_js, qr/function healthWearInit\b/, 'the clothing layer loads with the page');
like($wear_js, qr/data-wear/, 'the legacy garments are selected by chips');
like($wear_js, qr{/manager/wellness/appearance}, 'legacy clothing is saved through the app route');
like($js_source, qr/healthWearInit/, 'the main script loads the clothing layer');

my $wardrobe_js = slurp('public/js/manager/health_wardrobe.js');
like($wardrobe_js, qr/function healthWardrobeInit\b/, 'the wardrobe loads with the page');
like($wardrobe_js, qr/function healthWardrobeWornKinds\b/, 'the drawn kinds come from the worn articles');
like($wardrobe_js, qr{/manager/wellness/wardrobe}, 'the wardrobe writes through its own route');
like($wardrobe_js, qr/op: 'wear'/, 'a wear is a real op');
like($wardrobe_js, qr/op: 'unwear'/, 'taking it off is a real op');
like($wardrobe_js, qr/op: 'remove'/, 'a garment can be retired');
like($wardrobe_js, qr/Cost per wear/, 'the lifespan shows the cost per wear');

my ($server_clothing_src) = $controller =~ /our \@health_clothing_ids = qw\((.*?)\);/s;
my @server_clothing = sort grep { length } split /\s+/, ($server_clothing_src // '');
my ($client_wear_src) = $wear_js =~ /var healthWearIds = \[(.*?)\];/s;
my @client_wear = sort (($client_wear_src // '') =~ /'([a-z_]+)'/g);
is_deeply(\@client_wear, \@server_clothing, 'the wardrobe and the server know the same garments');
foreach my $garment (qw(glasses scarf sweater gloves underwear bra jeans shorts socks boots)) {
	ok(grep { $_ eq $garment } @server_clothing, "$garment is a garment kind");
}

# --- the appointment search ---------------------------------------------------
my $search_js = slurp('public/js/manager/health_search.js');
like($search_js, qr{/manager/wellness/search}, 'the box searches through the app route');
like($search_js, qr/op: 'create'/, 'a miss creates the appointment');
like($search_js, qr/op: 'place'/, 'a picked result is placed from a body tap');
like($search_js, qr/op: 'unplace'/, 'clearing takes it off and stops it');
like($search_js, qr/healthSearchPick/, 'one picked result owns the next body tap');
like($js_source, qr/healthSearchPick/, 'the main zone handler steps aside for a picked appointment');
like($controller, qr/sub action_92327\b/, 'the search action exists');
like($controller, qr/sub action_92331\b/, 'the appointment action exists');
like($controller, qr/op eq 'create'/, 'the appointment action creates');
like($controller, qr/op eq 'place'/, 'the appointment action places');
like($controller, qr/op eq 'unplace'/, 'the appointment action unplaces');
like($controller, qr/&appointment_writer\(\$c,/, 'the route starts and stops through the house writer');
like($controller, qr/type => 'start'/, 'placing starts the appointment');
like($controller, qr/type => 'stop'/, 'removing stops it');
like($controller, qr/appointment_sessions/, 'the started session is remembered by appointment uuid');

# --- the body profile, units and measurements ---------------------------------
my $profile_js = slurp('public/js/manager/health_profile.js');
like($profile_js, qr/#health_profile_save/, 'the profile form has a save handler');
like($profile_js, qr{/manager/wellness/appearance}, 'the body is written through the app route');
like($profile_js, qr/data-profile/, 'the saved body replaces the page profile');
like($profile_js, qr/healthDrawFigure/, 'and redraws the outline');
like($profile_js, qr/height_unit/, 'the form carries the person\'s unit preference');
like($controller, qr/if \(\$kind eq 'profile'\)/, 'the appearance route saves a body profile');
like($controller, qr/sub _health_clean_profile\b/, 'one cleaner validates a body');
like($controller, qr/sub _health_dimension\b/, 'one reader converts written units');
like($controller, qr/sub _health_measurement_profile\b/, 'the Me measurements feed the body');
like($controller, qr/voice_funnel_self_app/, 'the Me app is the app that owns the person');
like($template, qr/id="health_profile_save"/, 'the body form is in the page');
like($template, qr/id="health_profile_age"/, 'age is editable');
like($template, qr/id="health_profile_height"/, 'height is editable');
like($template, qr/id="health_profile_weight"/, 'weight is editable');
like($template, qr/id="health_profile_sex"/, 'sex is editable');
like($template, qr/id="health_profile_shoulders"/, 'shoulders are editable');
like($template, qr/id="health_profile_hips"/, 'hips are editable');
like($template, qr/id="health_profile_pant_length"/, 'pant length is editable');
like($template, qr/id="health_profile_source"/, 'the page says where a number came from');

ok(eval { require "$root/lib/JawnOS/Controller/manager_health_app.pm"; 1 }, 'the controller loads for the profile test');

# Canonical numbers are kept, and a bad one falls back rather than clamping
# through to a strange shape.
my $kept = eval { Manager::_health_clean_profile({ sex => 'female', age => 33, height_cm => 168, weight_kg => 61, shoulders_cm => 40, hips_cm => 95, pant_length_cm => 76 }) };
is_deeply($kept, { sex => 'female', age => 33, height_cm => 168, weight_kg => 61, shoulders_cm => 40, hips_cm => 95, pant_length_cm => 76 }, 'a good body is kept');
# The saved shape is { values, units }: reading it back must keep every field,
# or Save body answers with the defaults and the picture never changes.
my $round_trip = eval { Manager::_health_clean_profile({ values => { sex => 'female', age => 33, height_cm => 168, weight_kg => 61, shoulders_cm => 40, hips_cm => 95, pant_length_cm => 76 }, units => { height => 'metric' } }) };
is_deeply($round_trip, $kept, 'a body saved wrapped in values is recalled whole');
like($profile_js, qr/health_subject.*\.val\(\)/, 'the save names the picked person');
like($controller, qr/sub _health_bodies\b/, 'saved bodies are kept one entry per person');
like($controller, qr/_health_profile_person/, 'the profile follows the picked person');
my $bodies = eval { Manager::_health_bodies_from({ values => { sex => 'male' }, units => { height => 'imperial' } }) };
is_deeply([ sort keys %{$bodies} ], [ Manager::_health_body_key('') ], 'the old single body becomes the house own entry');
my $per_person = eval { Manager::_health_bodies_from({ jon => { values => { sex => 'male' } }, ada => { values => { sex => 'female' } } }) };
is($per_person->{'jon'}->{'values'}->{'sex'}, 'male', 'one person entry is kept apart');
is($per_person->{'ada'}->{'values'}->{'sex'}, 'female', 'and so is the other person');
my $fallback = eval { Manager::_health_clean_profile({ sex => 'robot', age => 999, height_cm => 10, weight_kg => 999 }) };
is($fallback->{'sex'}, 'neutral', 'a damaged body falls back to the neutral sex');
is($fallback->{'age'}, 40, 'a damaged age falls back to the neutral adult');
is($fallback->{'height_cm'}, 175, 'a damaged height falls back');
is($fallback->{'weight_kg'}, 75, 'a damaged weight falls back');
cmp_ok($fallback->{'shoulders_cm'}, '>', 20, 'the shoulders are derived from the fallback height');
cmp_ok($fallback->{'hips_cm'}, '>', 70, 'the default hips are a circumference, not a 13-inch width');
cmp_ok($fallback->{'pant_length_cm'}, '>', 40, 'the pant length is derived from the fallback height');

# Written units are read in the unit the person wrote.
sub dimension { return Manager::_health_dimension(@_); }
is((dimension('5 ft 11 in', 'height', 'imperial'))[0], 180.3, 'feet and inches become centimetres');
is((dimension("5'11\"", 'height', 'imperial'))[0], 180.3, 'the shorthand 5\'11" is read');
is((dimension('180 cm', 'height', 'metric'))[0], 180, 'centimetres stay centimetres');
is((dimension('1.8 m', 'height', 'metric'))[0], 180, 'metres become centimetres');
is((dimension('71 in', 'height', 'imperial'))[0], 180.3, 'inches become centimetres');
is((dimension('172.2 lb', 'weight', 'metric'))[0], 78.1, 'pounds become kilograms');
is((dimension('78 kg', 'weight', 'metric'))[0], 78, 'kilograms stay kilograms');
is((dimension('32 in', 'length', 'imperial'))[0], 81.3, 'a length in inches becomes centimetres');
is((dimension('81 cm', 'length', 'metric'))[0], 81, 'a length in centimetres stays');
is((dimension('172.2', 'weight', 'imperial'))[0], 78.1, 'a bare weight follows pounds when that is the unit');
is((dimension('5', 'height', 'imperial'))[0], 152.4, 'a bare short height is read as feet');

my $written = Manager::_health_clean_profile({
	sex => 'male', age => '33', height => '5 ft 11 in', weight => '172 lb',
	shoulders => '18 in', hips => '40 in', pant_length => '32 in',
});
is($written->{'height_cm'}, 180.3, 'the submitted height is converted');
is($written->{'weight_kg'}, 78, 'the submitted weight is converted');
is($written->{'shoulders_cm'}, 45.7, 'the submitted shoulders are converted');
is($written->{'hips_cm'}, 101.6, 'the submitted hips are converted');
is($written->{'pant_length_cm'}, 81.3, 'the submitted pant length is converted');

# A measurement in the person's own record fills a profile field they did not set.
my $measured = Manager::_health_measurement_profile({
	app => 'jon_ferwerda', name => 'Jonathan Ferwerda', unit => 'lb',
	measures => {
		height_cm => '180', weight => '172.2', sex => 'male',
		shoulders_cm => '46', hips_cm => '100', pant_length_cm => '81',
	},
	birthday => '1980-06-15',
});
is($measured->{'weight_kg'}, 78.1, 'the logged weight becomes the body weight');
is($measured->{'height_cm'}, 180, 'the logged height becomes the body height');
is($measured->{'sex'}, 'male', 'the logged sex becomes the body sex');
is($measured->{'shoulders_cm'}, 46, 'the logged shoulders are kept');
is($measured->{'hips_cm'}, 100, 'the logged hips are kept');
is($measured->{'pant_length_cm'}, 81, 'the logged pant length is kept');
is($measured->{'sources'}->{'weight_kg'}, 'measurement', 'the weight is marked as measured');
is($measured->{'sources'}->{'height_cm'}, 'measurement', 'the height is marked as measured');
cmp_ok($measured->{'age'}, '>=', 40, 'the birthday gives an age');

# --- the symptom shelf and the check-in ---------------------------------------
like($template, qr/id="health_symptom_picker"/, 'the stage carries the symptom picker');
like($template, qr/id="health_zone_symptoms"/, 'the page embeds the zone symptom shelf');
like($template, qr/id="health_checkin"/, 'the page embeds the check-in questions');
like($template, qr/id="health_feel_thread"/, 'the prompt has a conversation area');
my $thread_at = index($template, 'id="health_feel_thread"');
my $input_at = index($template, 'id="health_feel_text"');
ok($thread_at >= 0 && $input_at >= 0 && $input_at < $thread_at, 'the prompt sits at the top and the doctor conversation under the figure');
like($template, qr/id="health_feel_thread"[^>]*role="log"/, 'the doctor conversation is a labelled log');
like($template, qr/health_doctor_name/, 'the conversation has its own Doctor heading');
like($template, qr/\.health_stage \{[^}]*flex: 5 1 0/s, 'the stage takes the largest share so the figure is tall');
like($template, qr/#health_body \{[^}]*margin-top: 40px/s, 'the figure starts below the top view chips');
like($template, qr/#health_body_canvas \{[^}]*top: 40px/s, 'and the canvas carries the same offset');
like($template, qr/<details class="health_details">/, 'secondary panels fold away behind details');
like($template, qr/subs::ui\('Body size'\)/, 'the body measurements fold under Body size');
like($template, qr/subs::ui\('Add a garment'\)/, 'the add-garment form folds away');
like($template, qr/subs::ui\('Mood settings'\)/, 'the mood settings fold away');
unlike($template, qr/What you are feeling now\./, 'the duplicate Now paragraph is gone');
unlike($template, qr/Each garment keeps how often/, 'the long wardrobe paragraph is gone');
like($js_source, qr/healthEverydayClothing = \['shirt', 'trousers', 'socks', 'shoes'\]/, 'the figure wears everyday clothes by default');
like($js_source, qr/function healthDrawnClothing\b/, 'the drawn clothes fall back to everyday clothes');
like($js_source, qr/healthFigure\(profile, st\.healthView, healthDrawnClothing\(\)/, 'the whole-body draw uses the dressed fallback');
like($js_source, qr/var headRy = \(25\.5/, 'the head is drawn bigger');
like($js_source, qr/chestHalf \* 0\.66/, 'the waist stays at least two-thirds of the chest');
like($js_source, qr/pelvisCover\(fillCls, 6, 16\)/, 'the trouser cover reaches over the crotch');
like($js_source, qr/\* 0\.55/, 'the short sleeve ends part-way along the arm line');
like($js_source, qr/slT0/, 'the sleeve start is set so its top meets the shoulder line');
like($js_source, qr/sh \* 0\.64/, 'the shirt waist stays wide');
like($js_source, qr/healthCommonKinds/, 'only the common ailments show first');
like($js_source, qr/data-more-kinds/, 'the rest sit behind More kinds');
like($template, qr/id="health_feel_text"[^>]*enterkeyhint="done"/, 'the feeling input asks the keyboard for a done key');
like($template, qr/\.health_feel_thread \{[^}]*min-height: 96px/s, 'the conversation keeps a visible floor');
like($js_source, qr/\$\(document\)\.on\('keydown', '#health_feel_text'/, 'Enter is handled on the feeling input');
like($js_source, qr/e\.key !== 'Enter' && e\.which !== 13/, 'only Enter records the line');
like($template, qr/id="health_feel_hide"/, 'the conversation can fold');
like($template, qr/id="health_feel_clear"/, 'and clear to a new topic');
like($js_source, qr/function healthEnsureViewForZone/, 'a new symptom turns the body to its side');
like($js_source, qr/function healthFeelFollowZones/, 'the recorded zone is followed after a write');
like($appointments_js, qr/function healthAppointmentDuration/, 'the appointment list shows a stated length');
like($js_source, qr/function healthSymptomCandidates/, 'the client merges part and zone descriptors');
like($js_source, qr/data-symptom="/, 'a descriptor row carries its own attribute');
like($js_source, qr/st\.healthPill !== 'designate' && st\.healthPill !== 'now'/,
	'a tap opens the shelf from Designate and from Now');
like($js_source, qr/data-symptom-add=/, 'the shelf has a custom add control');
like($js_source, qr/function healthSymptomRecordCustom/, 'the client records a custom descriptor');
like($js_source, qr/entry\.custom = custom/, 'and keeps its words on the experience');
like($js_source, qr/data-promoted="1"/, 'a promoted descriptor carries its own mark');
like($js_source, qr/if \(r\.promoted\) \{ healthFetch\(w\); return; \}/,
	'a promotion refetches the page so the shelf carries it');
like($template, qr/health_symptom_custom_row/, 'the shelf styles the custom row');
like($controller, qr/health_symptom_custom_note/, 'the experience route notes a custom use');
like($controller, qr/health_symptom_promoted_id/, 'and applies the promoted id to matching rows');
like($js_source, qr/op: 'checkin'/, 'a check-in answer posts to the check-in op');
like($js_source, qr/function healthRenderFeelThread/, 'the client renders the conversation');
like($js_source, qr/function healthWidgetPendingFill/, 'words stashed by the taskbar widget land in the feeling box');
like($js_source, qr/jawnosHealthWidgetPendingTake/, 'and the stash is spent on transplant');


# --- the sealed widget queue -------------------------------------------------
like($controller, qr/sub _health_widget_queue_ts\b/, 'the queue stamps typed-at moments');
like($controller, qr/sub _health_widget_queue_seal\b/, 'queue entries are sealed');
like($controller, qr/secret_seal/, 'with the house envelope');
like($controller, qr/setting => 'widget_queue', device => 'all'/, 'as one synced house row');
like($controller, qr/op eq 'widget_enqueue'/, 'the widget can queue while locked');
like($controller, qr/op eq 'widget_queue_list'/, 'an unlock can list the queue');
like($controller, qr/op eq 'widget_queue_ack'/, 'and ack each entry off it');
like($controller, qr/\$wf\{started_at\} = \$started_at/, 'drained lines keep their typed-at moment in the recorder');
my $action_at = index($controller, 'sub action_92331');
my $enqueue_at = index(substr($controller, $action_at), "op eq 'widget_enqueue'");
my $gate_at = index(substr($controller, $action_at), "media_unlock_open(\$c, 'health')");
ok($enqueue_at >= 0 && $gate_at >= 0 && $enqueue_at < $gate_at, 'enqueue is handled before the unlock gate');
my $qnow = 1800000000000;
is(Manager::_health_widget_queue_ts($qnow - 1000, $qnow), $qnow - 1000, 'a typed-at moment is kept');
is(Manager::_health_widget_queue_ts($qnow + 10 * 86400000, $qnow), $qnow, 'a future stamp clamps to now');
is(Manager::_health_widget_queue_ts($qnow - 60 * 86400000, $qnow), $qnow - 30 * 86400000, 'a stale stamp clamps to thirty days');
is(Manager::_health_widget_queue_ts('not-a-time', $qnow), $qnow, 'a missing stamp is now');
my $sealed_entry = Manager::_health_widget_queue_seal('q1', $qnow - 5000, 'sore back since lunch');
my $opened_entry = Manager::_health_widget_queue_open($sealed_entry);
is($opened_entry->{'text'}, 'sore back since lunch', 'a sealed queue entry opens again');
is($opened_entry->{'ts'}, $qnow - 5000, 'with its typed-at moment');
like($health_js, qr/function healthWidgetQueueDrain\b/, 'the app drains the queue on unlock');
like($health_js, qr/var healthWidgetQueueDraining = false;/, 'the drain flag is declared');
unlike($health_js, qr/\bhealthWidgetDraining\b/, 'and never read under a misspelled name');
like($health_js, qr/op: 'widget_queue_list'/, 'by listing the synced row');
like($health_js, qr/started_at: entry\.ts/, 'recording each line as of when it was typed');
like($health_js, qr/op: 'widget_queue_ack'/, 'and acking it off the row');

done_testing();

