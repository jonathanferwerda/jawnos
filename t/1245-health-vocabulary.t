# tests-for: lib/JawnOS/Domain/HealthVocabulary.pm lib/JawnOS/Domain/Loader.pm
# covers:    The one health vocabulary: every zone and kind gets its everyday
#            words, the canonical emotions carry a weather and polarity, the
#            most specific phrase wins ("overwhelmed with happiness" is bright,
#            "sore throat" is a sore throat), a side word narrows a paired
#            zone, and a manually added pos=feel app joins the emotion list on
#            read. Reads a sandbox database.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

my $root = root();
local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	db_query db_insert setting_grabber setting_setter rightNow device_setter
	update_database health_zone_names health_kind_names
);
require "$root/lib/JawnOS/Domain/HealthVocabulary.pm";

local $subs::device = 'health-vocab-test';
my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { $NOW };
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'health-vocab-test' });
subs::update_database({});

sub ids {
	my ($rows) = @_;
	return [ map { ref $_ eq 'HASH' ? ($_->{'id'} // '') : '' } @{ ref $rows eq 'ARRAY' ? $rows : [] } ];
}

# ---------------------------------------------------------------- the lists
my $zone_terms = subs::health_zone_terms();
my $kind_terms = subs::health_kind_terms();
is(scalar @{$zone_terms}, scalar keys %{ subs::health_zone_names() }, 'every body zone has a term');
is(scalar @{$kind_terms}, scalar keys %{ subs::health_kind_names() }, 'every kind has a term');
for my $zone ( sort keys %{ subs::health_zone_names() } ) {
	ok(scalar(grep { $_->{'zone'} eq $zone } @{$zone_terms}), "the $zone zone is listed");
}
for my $kind ( sort keys %{ subs::health_kind_names() } ) {
	ok(scalar(grep { $_->{'kind'} eq $kind } @{$kind_terms}), "the $kind kind is listed");
}

# ---------------------------------------------------------------- the words
is(subs::health_mood_for_words('overwhelmed with happiness'), 'bright', 'a specific happy phrase is bright');
is(subs::health_mood_for_words('grumpy'), 'angry', 'grumpy is angry');
is(subs::health_mood_for_words('nonsense'), '', 'an unknown word has no weather');

my $discouraged = subs::health_vocabulary_lookup('I feel discouraged right now');
is_deeply(ids($discouraged->{'emotions'}), ['discouraged'], 'discouraged is one emotion');
is($discouraged->{'emotions'}[0]{'weather'}, 'low', 'and a low day');
is($discouraged->{'emotions'}[0]{'polarity'}, 28, 'with its pleasantness');
is_deeply(ids($discouraged->{'kinds'}), ['low_mood'], 'and the low_mood kind');

my $happy = subs::health_vocabulary_lookup("I'm really overwhelmed with happiness");
is_deeply(ids($happy->{'emotions'}), ['overwhelmed_with_happiness'], 'the longest happy phrase wins');
is($happy->{'emotions'}[0]{'weather'}, 'bright', 'and it is bright, not anxious');

my $headache = subs::health_vocabulary_lookup('I have a bit of a headache today');
is_deeply(ids($headache->{'kinds'}), ['headache'], 'a headache is the headache kind');
is_deeply(ids($headache->{'zones'}), ['head'], 'at the head');

my $throat = subs::health_vocabulary_lookup('my sore throat is back');
is_deeply(ids($throat->{'kinds'}), ['sore_throat'], 'a sore throat is not merely pain');

my $knee = subs::health_vocabulary_lookup('my right knee is not sore anymore');
is_deeply(ids($knee->{'zones'}), ['knee_right'], 'a side word narrows the knee');
is_deeply(ids($knee->{'kinds'}), ['pain'], 'and the kind is pain');

my $knuckles = subs::health_vocabulary_lookup('my knuckles are sore');
my %knuckle_zones = map { $_ => 1 } @{ ids($knuckles->{'zones'}) };
ok($knuckle_zones{'hand_left'} && $knuckle_zones{'hand_right'}, 'knuckles reach both hands');
ok($knuckle_zones{'finger_left'} && $knuckle_zones{'finger_right'}, 'and both sets of fingers');

	my $back = subs::health_vocabulary_lookup('my lower back hurts');
	is_deeply(ids($back->{'zones'}), ['lower_back'], 'the lower back is the lower back');
	ok(!scalar(grep { ($_->{'weather'} // '') eq 'low' } @{ $back->{'emotions'} || [] }), 'and it is not a low mood');

my $uterus = subs::health_vocabulary_lookup('my uterus is cramping');
is_deeply(ids($uterus->{'zones'}), ['pelvis'], 'a uterus word lands on the pelvis zone');
is(subs::health_part_from_text('my uterus is cramping'), 'uterus', 'and names the uterus part');
my $breast = subs::health_vocabulary_lookup('a lump in my left breast');
is_deeply(ids($breast->{'zones'}), ['chest'], 'a breast word lands on the chest zone');
is(subs::health_part_from_text('a lump in my breast'), '', 'a side-less breast does not guess a side');
is(subs::health_part_default_zone('vulva'), 'pelvis', 'the vulva defaults to the pelvis zone');
is(subs::health_part_default_zone('testis_left'), 'pelvis', 'a testicle defaults to the pelvis zone');
is(subs::health_part_default_zone('breast_left'), 'chest', 'a breast part defaults to the chest zone');
my $pelvic_symptoms = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('pelvis', 'vulva') } ];
ok(grep({ $_ eq 'burning' } @{$pelvic_symptoms}), 'the vulva shelf offers burning');
ok(grep({ $_ eq 'discharge' } @{$pelvic_symptoms}), 'and discharge');
my $prostate_symptoms = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('pelvis', 'prostate') } ];
ok(grep({ $_ eq 'urination_pain' } @{$prostate_symptoms}), 'the prostate shelf offers pain when peeing');

# Lymphatic and immune system words, defaults and shelves.
my $glands = subs::health_vocabulary_lookup('my swollen glands are tender');
is_deeply(ids($glands->{'zones'}), ['neck'], 'swollen glands land on the neck');
my $gland_ids = ids($glands->{'symptoms'});
is($gland_ids->[0], 'swollen_glands', 'as a swollen-glands reading');
ok(grep({ $_ eq 'tender' } @{$gland_ids}), 'and keeps the tender descriptor');
is(subs::health_part_from_text('my swollen glands are tender'), 'lymph_node', 'and name the lymph node part');
is(subs::health_symptom_default_part('swollen_glands'), 'lymph_node', 'swollen glands default to the lymph nodes');
is(subs::health_part_default_zone('lymph_node'), 'neck', 'the lymph node part sits in the neck');
is(subs::health_part_from_text('my tonsils are sore'), 'tonsil', 'tonsils name the tonsil part');
is(subs::health_part_from_text('I have tonsillitis'), 'tonsil', 'and tonsillitis too');
is(subs::health_part_from_text('my adenoids are swollen'), 'adenoid', 'adenoids name the adenoid part');
is(subs::health_part_from_text('my thymus feels sore'), 'thymus', 'the thymus is named');
is(subs::health_part_from_text('my spleen hurts'), 'spleen', 'and the spleen is named');
foreach my $pair (
	['tonsil_left', 'throat'], ['tonsil_right', 'throat'], ['adenoid', 'throat'],
	['cervical_node_left', 'neck'], ['cervical_node_right', 'neck'],
	['axillary_node_left', 'chest'], ['axillary_node_right', 'chest'],
	['inguinal_node_left', 'pelvis'], ['inguinal_node_right', 'pelvis'],
	['thymus', 'chest'], ['spleen', 'abdomen'],
) {
	is(subs::health_part_default_zone($pair->[0]), $pair->[1], "$pair->[0] defaults to $pair->[1]");
}
my $tonsil_symptoms = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('throat', 'tonsil_left') } ];
ok(grep({ $_ eq 'sore' } @{$tonsil_symptoms}), 'the tonsil shelf offers sore');
ok(grep({ $_ eq 'swollen' } @{$tonsil_symptoms}), 'and swollen');
ok(grep({ $_ eq 'discharge' } @{$tonsil_symptoms}), 'and discharge or white spots');
ok(grep({ $_ eq 'red' } @{$tonsil_symptoms}), 'and red');
my $node_symptoms = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('neck', 'cervical_node_left') } ];
ok(grep({ $_ eq 'swollen_glands' } @{$node_symptoms}), 'the cervical node shelf offers swollen glands');
ok(grep({ $_ eq 'tender' } @{$node_symptoms}), 'and tender');
ok(grep({ $_ eq 'lump' } @{$node_symptoms}), 'and a lump');
my $axillary_symptoms = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('chest', 'axillary_node_right') } ];
ok(grep({ $_ eq 'swollen' } @{$axillary_symptoms}), 'the axillary node shelf offers swollen');
my $inguinal_symptoms = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('pelvis', 'inguinal_node_left') } ];
ok(grep({ $_ eq 'tender' } @{$inguinal_symptoms}), 'the inguinal node shelf offers tender');
my $thymus_symptoms = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('chest', 'thymus') } ];
ok(grep({ $_ eq 'pressure' } @{$thymus_symptoms}), 'the thymus shelf offers pressure');
ok(grep({ $_ eq 'lump' } @{$thymus_symptoms}), 'and a lump');
my $spleen_symptoms = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('abdomen', 'spleen') } ];
ok(grep({ $_ eq 'sore' } @{$spleen_symptoms}), 'the spleen shelf offers sore');
ok(grep({ $_ eq 'swollen' } @{$spleen_symptoms}), 'and swollen');
my $white_spots = subs::health_vocabulary_lookup('white spots on my tonsils');
ok(grep({ ($_->{'symptom'} // '') eq 'discharge' } @{ $white_spots->{'symptoms'} || [] }),
	'white spots read as discharge');
# Heart and circulation detail: the close-up part words resolve to the finer
# part and its chest zone, and the shelves carry heart symptoms.
my %heart_word_part = (
	'heart valve' => 'heart_valve',
	'aortic valve' => 'aortic_valve',
	'mitral valve' => 'mitral_valve',
	'tricuspid valve' => 'tricuspid_valve',
	'tricuspid' => 'tricuspid_valve',
	'pulmonary valve' => 'pulmonary_valve',
	'coronary artery' => 'coronary_artery',
	'left coronary artery' => 'left_coronary',
	'LAD' => 'left_coronary',
	'right coronary' => 'right_coronary',
	'vena cava' => 'vena_cava',
	'superior vena cava' => 'superior_vena_cava',
	'inferior vena cava' => 'inferior_vena_cava',
	'pulmonary artery' => 'pulmonary_artery',
	'pulmonary vein' => 'pulmonary_veins',
	'pulmonary veins' => 'pulmonary_veins',
	'pericardium' => 'pericardium',
	'aorta' => 'aorta',
	'heart' => 'heart',
);
for my $word (sort keys %heart_word_part) {
	is(subs::health_part_from_text("my $word is sore"), $heart_word_part{$word},
		"'$word' names the $heart_word_part{$word} part");
}
for my $part (qw(pericardium heart_valve aortic_valve mitral_valve pulmonary_valve
	tricuspid_valve coronary_artery left_coronary right_coronary vena_cava
	superior_vena_cava inferior_vena_cava pulmonary_artery pulmonary_veins aorta heart)) {
	is(subs::health_part_default_zone($part), 'chest', "the $part part defaults to the chest zone");
}
for my $phrase ('aortic valve', 'mitral valve', 'tricuspid valve', 'pulmonary valve',
	'coronary artery', 'left coronary artery', 'right coronary', 'superior vena cava',
	'inferior vena cava', 'pulmonary artery', 'pulmonary vein', 'pericardium', 'heart') {
	my $hit = subs::health_vocabulary_lookup("my $phrase is sore");
	is_deeply(ids($hit->{'zones'}), ['chest'], "'$phrase' lands on the chest zone");
}
my $mitral = subs::health_vocabulary_lookup('my mitral valve is racing');
is_deeply(ids($mitral->{'zones'}), ['chest'], 'a mitral valve sentence lands on the chest zone');
is(subs::health_part_from_text('my mitral valve is racing'), 'mitral_valve', 'and names the mitral valve part');
my %heart_shelf = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('chest', 'heart') };
ok($heart_shelf{'palpitations'}, 'the heart shelf offers palpitations');
ok($heart_shelf{'tightness'}, 'and chest tightness');
ok($heart_shelf{'breathless'}, 'and breathlessness');
ok($heart_shelf{'dizzy'} && $heart_shelf{'fatigue'}, 'and dizziness and fatigue');
my %mitral_shelf = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('chest', 'mitral_valve') };
ok($mitral_shelf{'palpitations'} && $mitral_shelf{'breathless'} && $mitral_shelf{'fatigue'},
	'the mitral valve shelf offers palpitations, breathlessness and fatigue');
my %pericardium_shelf = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('chest', 'pericardium') };
ok($pericardium_shelf{'sharp'} && $pericardium_shelf{'pressure'} && $pericardium_shelf{'tightness'},
	'the pericardium shelf offers sharp, pressure and tightness');
my %coronary_shelf = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('chest', 'left_coronary') };
ok($coronary_shelf{'tightness'} && $coronary_shelf{'sharp'} && $coronary_shelf{'sweating'},
	'the coronary shelf offers tightness, sharp and sweating');
my %cava_shelf = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('chest', 'inferior_vena_cava') };
ok($cava_shelf{'swollen'} && $cava_shelf{'pressure'} && $cava_shelf{'breathless'},
	'the vena cava shelf offers swelling, pressure and breathlessness');
my %pulmonary_shelf = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('chest', 'pulmonary_artery') };
ok($pulmonary_shelf{'breathless'} && $pulmonary_shelf{'pressure'} && $pulmonary_shelf{'dizzy'},
	'the pulmonary artery shelf offers breathlessness, pressure and dizziness');
# Endocrine vocabulary: the thyroid, adrenal glands, hypothalamus and pineal
# gland resolve to their existing body zones and offer their own shelves.
my $thyroid = subs::health_vocabulary_lookup('my thyroid is swollen');
is_deeply(ids($thyroid->{'zones'}), ['neck'], 'a thyroid word lands on the neck zone');
is($thyroid->{'symptoms'}[0]{'symptom'}, 'swollen', 'and swollen is the descriptor');
is(subs::health_part_from_text('my thyroid is swollen'), 'thyroid', 'the words name the thyroid part');
is(subs::health_part_default_zone('thyroid'), 'neck', 'the thyroid defaults to the neck zone');
is(subs::health_part_default_zone('thyroid_left'), 'neck', 'and so does a thyroid lobe');
my $adrenal = subs::health_vocabulary_lookup('adrenal');
is_deeply(ids($adrenal->{'zones'}), ['lower_back'], 'an adrenal word lands on the lower back');
is(subs::health_part_from_text('my adrenal gland'), 'adrenal', 'and names the adrenal part');
is(subs::health_part_default_zone('adrenal_left'), 'lower_back', 'an adrenal gland defaults to the lower back');
my $hypothalamus = subs::health_vocabulary_lookup('my hypothalamus');
is_deeply(ids($hypothalamus->{'zones'}), ['head'], 'the hypothalamus lands on the head');
is(subs::health_part_from_text('my pineal gland'), 'pineal', 'the pineal gland is named as a part');
is(subs::health_part_default_zone('hypothalamus'), 'head', 'the hypothalamus defaults to the head');
is(subs::health_part_default_zone('pineal'), 'head', 'and the pineal gland too');
my $thyroid_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('neck', 'thyroid_left') } ];
for my $want (qw(swollen lump fatigue palpitations tremor sweating hair_loss weight_loss weight_gain cold_intolerance heat_intolerance difficulty_swallowing)) {
	ok(grep({ $_ eq $want } @{$thyroid_shelf}), "the thyroid shelf offers $want");
}
my $adrenal_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('lower_back', 'adrenal_left') } ];
for my $want (qw(fatigue dizzy thirst palpitations sweating weight_loss)) {
	ok(grep({ $_ eq $want } @{$adrenal_shelf}), "the adrenal shelf offers $want");
}
my $hypothalamus_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('head', 'hypothalamus') } ];
for my $want (qw(thirst appetite_loss sleepiness insomnia sweating headache)) {
	ok(grep({ $_ eq $want } @{$hypothalamus_shelf}), "the hypothalamus shelf offers $want");
}
my $pineal_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('head', 'pineal') } ];
for my $want (qw(insomnia sleepiness headache)) {
	ok(grep({ $_ eq $want } @{$pineal_shelf}), "the pineal shelf offers $want");
}
my ($cold_hit) = @{ subs::health_symptom_lookup('I keep feeling cold') };
is($cold_hit && $cold_hit->{'symptom'}, 'cold_intolerance', 'feeling cold is its own descriptor');
my ($heat_hit) = @{ subs::health_symptom_lookup('heat intolerance') };
is($heat_hit && $heat_hit->{'symptom'}, 'heat_intolerance', 'heat intolerance is its own descriptor');
my ($weight_hit) = @{ subs::health_symptom_lookup('losing weight without trying') };
is($weight_hit && $weight_hit->{'symptom'}, 'weight_loss', 'losing weight is its own descriptor');
my ($gain_hit) = @{ subs::health_symptom_lookup('gaining weight') };
is($gain_hit && $gain_hit->{'symptom'}, 'weight_gain', 'gaining weight is its own descriptor');
# Urinary words and shelves: every urinary organ names its finer part, default
# zone and all four urinary descriptors.
is(subs::health_part_from_text('my bladder hurts'), 'bladder', 'bladder names the bladder part');
is(subs::health_part_from_text('my kidney aches'), 'kidney', 'kidney names the kidney part');
is(subs::health_part_from_text('my left kidney aches'), 'kidney_left', 'left kidney names the left kidney');
is(subs::health_part_from_text('my right kidney aches'), 'kidney_right', 'right kidney names the right kidney');
is(subs::health_part_from_text('my ureter hurts'), 'ureter', 'ureter names the ureter part');
is(subs::health_part_from_text('my left ureter hurts'), 'ureter_left', 'left ureter names the left ureter');
is(subs::health_part_from_text('my urethra stings'), 'urethra', 'urethra names the urethra part');
is(subs::health_part_default_zone('kidney_left'), 'lower_back', 'a kidney defaults to the lower back');
is(subs::health_part_default_zone('ureter_left'), 'pelvis', 'a ureter defaults to the pelvis');
is(subs::health_part_default_zone('urethra'), 'pelvis', 'the urethra defaults to the pelvis');
for my $spec (
	[ 'pelvis', 'bladder' ], [ 'lower_back', 'kidney' ], [ 'lower_back', 'kidney_left' ],
	[ 'lower_back', 'kidney_right' ], [ 'pelvis', 'ureter' ], [ 'pelvis', 'ureter_left' ],
	[ 'pelvis', 'ureter_right' ], [ 'pelvis', 'urethra' ], [ 'pelvis', 'pelvis' ],
) {
	my ($zone, $p) = @{$spec};
	my $shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates($zone, $p) } ];
	my @missing = grep { my $want = $_; !grep { $_ eq $want } @{$shelf} }
		qw(urination_pain urination_frequent urination_urgency blood_in_urine);
	is(scalar @missing, 0, "the $p shelf offers all four urinary descriptors")
		or diag('missing: ' . join(', ', @missing));
}

# Sinus and inner-ear words resolve to their parts and default zones.
is(subs::health_part_from_text('my sinuses hurt'), 'sinus', 'sinuses name the generic sinus part');
is(subs::health_part_from_text('my frontal sinus hurts'), 'frontal_sinus', 'frontal sinus names the frontal sinus');
is(subs::health_part_from_text('my maxillary sinus hurts'), 'maxillary_sinus', 'maxillary sinus names the maxillary sinus');
is(subs::health_part_from_text('my left maxillary sinus hurts'), 'maxillary_sinus_left', 'left maxillary sinus names its side');
is(subs::health_part_from_text('my ethmoid hurts'), 'ethmoid_sinus', 'ethmoid names the ethmoid sinus');
is(subs::health_part_from_text('my sphenoid sinus hurts'), 'sphenoid_sinus', 'sphenoid names the sphenoid sinus');
is(subs::health_part_default_zone('frontal_sinus'), 'face', 'the frontal sinus defaults to the face');
is(subs::health_part_default_zone('sphenoid_sinus'), 'face', 'the sphenoid sinus defaults to the face');
is(subs::health_part_from_text('my eardrum hurts'), 'eardrum', 'eardrum names the eardrum');
is(subs::health_part_from_text('my tympanic membrane hurts'), 'eardrum', 'tympanic membrane names the eardrum');
is(subs::health_part_from_text('my middle ear hurts'), 'middle_ear', 'middle ear names the middle ear');
is(subs::health_part_from_text('my eustachian tube pops'), 'eustachian_tube', 'eustachian tube names its part');
is(subs::health_part_from_text('my cochlea rings'), 'cochlea', 'cochlea names the cochlea');
is(subs::health_part_from_text('my semicircular canals spin'), 'semicircular_canals', 'semicircular canals name their part');
is(subs::health_part_from_text('my inner ear hurts'), 'inner_ear', 'inner ear names the inner ear');
my $sinus_find = subs::health_vocabulary_lookup('sinus pressure and facial pain');
is_deeply(ids($sinus_find->{'zones'}), ['face'], 'a sinus finding lands on the face');
my @sinus_ids = @{ ids($sinus_find->{'symptoms'}) };
ok(grep({ $_ eq 'sinus_pressure' } @sinus_ids) && grep({ $_ eq 'facial_pain' } @sinus_ids),
	'sinus pressure and facial pain resolve');
my $ear_find = subs::health_vocabulary_lookup('ringing in my left ear');
is_deeply(ids($ear_find->{'zones'}), ['ear_left'], 'a left-ear finding lands on ear_left');
my @ear_ids = @{ ids($ear_find->{'symptoms'}) };
ok(grep({ $_ eq 'ringing' } @ear_ids), 'and names ringing');
my $sinus_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('face', 'frontal_sinus') } ];
for my $want (qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender)) {
	ok(grep({ $_ eq $want } @{$sinus_shelf}), "the frontal sinus shelf offers $want");
}
my $ear_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('ear_left', 'eardrum') } ];
for my $want (qw(ringing hearing_loss popping pressure blocked discharge sore)) {
	ok(grep({ $_ eq $want } @{$ear_shelf}), "the eardrum shelf offers $want");
}
my $cochlea_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('ear_left', 'cochlea') } ];
ok(grep({ $_ eq 'ringing' } @{$cochlea_shelf}) && grep({ $_ eq 'hearing_loss' } @{$cochlea_shelf})
	&& grep({ $_ eq 'dizzy' } @{$cochlea_shelf}), 'the cochlea shelf offers ringing, muffled hearing and dizziness');
# The skin cross-section: layering words name their part, default to the
# existing face zone, and each layer or appendage carries its own shelf.
is(subs::health_part_from_text('my epidermis is dry'), 'epidermis', 'epidermis names the epidermis part');
is(subs::health_part_from_text('the dermis is sore'), 'dermis', 'dermis names the dermis part');
is(subs::health_part_from_text('a lump in the subcutaneous tissue'), 'subcutis', 'subcutaneous tissue names the subcutis');
is(subs::health_part_from_text('subcutis'), 'subcutis', 'subcutis names itself');
is(subs::health_part_from_text('an inflamed hair follicle'), 'hair_follicle', 'hair follicle names the follicle');
is(subs::health_part_from_text('a blocked sweat gland'), 'sweat_gland', 'sweat gland names the gland');
is(subs::health_part_from_text('an oil gland'), 'sebaceous_gland', 'oil gland is the sebaceous gland');
is(subs::health_part_from_text('a pinched nerve ending'), 'nerve_ending', 'nerve ending names the nerve ending');
is(subs::health_part_from_text('a cracked nail'), 'nail', 'nail names the nail part');
is(subs::health_part_from_text('a cracked fingernail'), 'fingernail', 'fingernail still wins over nail');
foreach my $part (qw(epidermis dermis subcutis hair_follicle sweat_gland sebaceous_gland nerve_ending nail)) {
	is(subs::health_part_default_zone($part), 'face', "$part defaults to the existing face zone");
}
my $skin_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('face', 'epidermis') } ];
foreach my $id (qw(rash itchy dry mole lump acne eczema hives sunburn blister cut bruise)) {
	ok(grep({ $_ eq $id } @{$skin_shelf}), "the epidermis shelf offers $id");
}
my $sebum_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('face', 'sebaceous_gland') } ];
ok(grep({ $_ eq 'acne' } @{$sebum_shelf}), 'the sebaceous gland shelf offers acne');
ok(grep({ $_ eq 'boil' } @{$sebum_shelf}), 'and a boil');
my $nail_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('face', 'nail') } ];
ok(grep({ $_ eq 'nail_change' } @{$nail_shelf}), 'the nail shelf offers a nail change');
ok(grep({ $_ eq 'ingrown' } @{$nail_shelf}), 'and an ingrown nail');
my $nerve_shelf = [ map { $_->{'id'} } @{ subs::health_symptom_candidates('face', 'nerve_ending') } ];
ok(grep({ $_ eq 'tingling' } @{$nerve_shelf}), 'the nerve ending shelf offers tingling');

my $vision = subs::health_vocabulary_lookup('my vision is blurry');
is_deeply(ids($vision->{'emotions'}), ['blurred_vision'], 'blurred vision is its own feeling');
is_deeply(ids($vision->{'zones'}), [qw(eye_left eye_right)], 'at both eyes');
is($vision->{'emotions'}[0]{'weather'}, 'unwell', 'and an unwell day');

my $prompt = subs::health_vocabulary_prompt('I feel discouraged and my lower back hurts');
like($prompt, qr/HEALTH VOCABULARY/, 'the prompt carries a vocabulary line');
like($prompt, qr/discouraged/, 'naming the feeling');
like($prompt, qr/low_mood/, 'the kind');
like($prompt, qr/lower_back/, 'and the body zone');

# ------------------------------------------------- a manually added feeling
subs::db_insert('settings', {
	app => 'vocab_test_grumpy', setting => 'pos', value => 'feel',
	device => 'health-vocab-test', server_time => "$NOW", timestamp => "$NOW",
	uuid => 'row-vocab-grumpy',
});
my $emotions = subs::health_emotions();
my ($dynamic) = grep { ($_->{'id'} // '') eq 'vocab_test_grumpy' } @{$emotions};
ok($dynamic, 'a manually added pos=feel app joins the emotion list');
is($dynamic->{'dynamic'}, 1, 'as a dynamic entry');
is($dynamic->{'weather'}, 'angry', 'with a weather from its own words');
is_deeply($dynamic->{'aliases'}, ['vocab test grumpy'], 'and the words to hear');
my $grumpy = subs::health_vocabulary_lookup('I am grumpy');
my @angry = grep { ($_->{'weather'} // '') eq 'angry' } @{ $grumpy->{'emotions'} || [] };
ok(scalar @angry, 'the new feeling is heard through the lookup');

# ---------------------------------------------------------------- the loader
my $loader = JawnOSTest::root() . '/lib/JawnOS/Domain/Loader.pm';
my $loader_src = do { open my $fh, '<', $loader or die $!; local $/; <$fh> };
like($loader_src, qr/HealthVocabulary/, 'the Loader maps the vocabulary module');
like($loader_src, qr/health_vocabulary_lookup/, 'and its lookup');

done_testing();
