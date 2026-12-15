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
