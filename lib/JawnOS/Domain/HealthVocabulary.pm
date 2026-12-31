package subs;

# HealthVocabulary: the one vocabulary for a feeling, a body part and a kind.
#
# The Health window validates against Domain::Feel's 46 zones and 13 kinds.
# This module adds the words a person actually uses for them, and the canonical
# emotions the Guide, the semantic index and the body's weather share.
#
# Two rules keep it one source:
#   * a manually added feeling is a pos=feel app; health_emotions() merges every
#     such app on read, so a new word seeds the weather list without an edit;
#   * the static emotion table carries the weather and polarity the stage and
#     the Mood chart use, and the aliases the Guide hears.
#
# The module is pure except for the one bounded settings read in
# health_emotions(); a missing database returns the static list. It never
# writes.
use strict;
use warnings;
use utf8;
use Mojo::JSON qw(decode_json);
use POSIX ();

# Canonical emotions: the feeling a person names, the weather it makes on the
# stage, the pleasantness the Mood chart gives it, and the words that mean it.
# A word that names a physical state is still an emotion entry when it is how
# the person said they feel ("exhausted", "sick"); the body-map kind is a
# separate match and can accompany it.
my @HEALTH_EMOTIONS = (
	{ id => 'happy',      label => 'Happy',      weather => 'bright', polarity => 80,
		aliases => [qw(happy happiness glad joyful joy cheerful good)] },
	{ id => 'excited',    label => 'Excited',    weather => 'bright', polarity => 82,
		aliases => [qw(excited exciting excitement eager thrilled stoked buzzing)] },
	{ id => 'ecstatic',   label => 'Ecstatic',   weather => 'bright', polarity => 90,
		aliases => [qw(ecstatic elated euphoric overjoyed blissful)] },
	{ id => 'giddy',      label => 'Giddy',      weather => 'bright', polarity => 78,
		aliases => [qw(giddy silly goofy)] },
	{ id => 'proud',      label => 'Proud',      weather => 'bright', polarity => 70,
		aliases => [qw(proud)] },
	{ id => 'grateful',   label => 'Grateful',   weather => 'bright', polarity => 72,
		aliases => [qw(grateful thankful appreciative)] },
	{ id => 'hopeful',    label => 'Hopeful',    weather => 'bright', polarity => 68,
		aliases => [qw(hopeful optimistic)] },
	{ id => 'overwhelmed_with_happiness', label => 'Overwhelmed with happiness', weather => 'bright', polarity => 85,
		aliases => ['overwhelmed with happiness', 'overwhelmed with joy', 'bursting with joy'] },
	{ id => 'calm',       label => 'Calm',       weather => 'calm',   polarity => 62,
		aliases => [qw(calm peaceful relaxed fine okay ok content centered grounded serene steady safe)] },
	{ id => 'relieved',   label => 'Relieved',   weather => 'calm',   polarity => 68,
		aliases => [qw(relieved relief better improved settled comfortable)] },
	{ id => 'tender',     label => 'Tender',     weather => 'tender', polarity => 65,
		aliases => [qw(affectionate loving romantic intimate cuddly)] },
	{ id => 'horny',      label => 'Horny',      weather => 'tender', polarity => 70,
		aliases => [qw(horny aroused sexy lustful passionate turned)] },
	{ id => 'discouraged', label => 'Discouraged', weather => 'low', polarity => 28,
		aliases => [qw(discouraged disheartened dejected down blue unhappy sad low bummed defeated depressed miserable gloomy)] },
	{ id => 'lonely',     label => 'Lonely',     weather => 'low',    polarity => 25,
		aliases => [qw(lonely isolated alone homesick)] },
	{ id => 'disappointed', label => 'Disappointed', weather => 'low', polarity => 30,
		aliases => [qw(disappointed let)] },
	{ id => 'heartbroken', label => 'Heartbroken', weather => 'low',  polarity => 15,
		aliases => [qw(heartbroken grief grieving mourning)] },
	{ id => 'hopeless',   label => 'Hopeless',   weather => 'low',    polarity => 15,
		aliases => [qw(hopeless despair despondent worthless)] },
	{ id => 'withdrawn',  label => 'Withdrawn',  weather => 'low',    polarity => 30,
		aliases => ['withdrawn', 'antisocial', 'unmotivated', 'not up for anything', 'not seeing anyone', 'not seeing anybody'] },
	{ id => 'exhausted',  label => 'Exhausted',  weather => 'tired',  polarity => 30,
		aliases => ['exhausted', 'exhaustion', 'drained', 'worn out', 'spent', 'knackered', 'burnout', 'no energy'] },
	{ id => 'tired',      label => 'Tired',      weather => 'tired',  polarity => 35,
		aliases => [qw(tired sleepy fatigued fatigue weary)] },
	{ id => 'anxious',    label => 'Anxious',    weather => 'anxious', polarity => 32,
		aliases => [qw(anxious anxiety nervous worried worry stressed stress uneasy tense jittery restless)] },
	{ id => 'overwhelmed', label => 'Overwhelmed', weather => 'anxious', polarity => 25,
		aliases => ['overwhelmed', 'panicky', 'panic', 'on edge', 'dreading', 'overloaded'] },
	{ id => 'scared',     label => 'Scared',     weather => 'anxious', polarity => 22,
		aliases => [qw(scared afraid fear fearful frightened)] },
	{ id => 'angry',      label => 'Angry',      weather => 'angry',  polarity => 20,
		aliases => [qw(angry anger mad furious rage livid seething)] },
	{ id => 'irritated',  label => 'Irritated',  weather => 'angry',  polarity => 30,
		aliases => [qw(irritated irritable annoyed frustrated frustration grumpy)] },
	{ id => 'resentful',  label => 'Resentful',  weather => 'angry',  polarity => 28,
		aliases => [qw(resentful bitter)] },
	{ id => 'sick',       label => 'Sick',       weather => 'unwell', polarity => 25,
		aliases => [qw(sick ill unwell queasy nauseous nausea)] },
	{ id => 'dizzy',      label => 'Dizzy',      weather => 'unwell', polarity => 30,
		aliases => [qw(dizzy faint lightheaded)] },
	{ id => 'blurred_vision', label => 'Blurred vision', weather => 'unwell', polarity => 30,
		aliases => ['blurred vision', 'blurry vision', 'vision changes', 'blurred', 'blurry', 'vision is blurry', 'vision is blurred', 'vision blurry'] },
	{ id => 'in_pain',    label => 'In pain',    weather => 'unwell', polarity => 25,
		aliases => [qw(pain painful sore ache aching hurt hurts hurting throbbing)] },
);

# The weather's pleasantness, used when a manually added feeling has no static
# entry and no known word.
my %HEALTH_WEATHER_POLARITY = (
	bright => 78, calm => 62, tender => 65, low => 28,
	anxious => 30, angry => 24, tired => 32, unwell => 28,
);

# ---- the symptom shelf -----------------------------------------------------
# The qualified potentials a body part offers when it is tapped: an itchy
# back, a back with a rash, a sore back. A descriptor is not a diagnosis; it
# is the concrete thing the person can point at, kept as a closed id so the
# record, the Guide and the derivation all speak one vocabulary.
#
# Each row carries:
#   id      stable slug kept on the experience and in the feeling's data
#   label   the words on the button
#   kind    the broad kind it glows as (Domain::Feel's kind list)
#   aliases the everyday words the resolver hears
#   care    the person's own intent (never our advice): '' / check / urgent
my @HEALTH_SYMPTOMS = (
	# pain family
	{ id => 'sore',        label => 'Sore',              kind => 'pain',
		aliases => [qw(sore soreness painful pain ache aching hurt hurts hurting)] },
	{ id => 'sharp',       label => 'Sharp',             kind => 'pain',
		aliases => ['sharp', 'shooting', 'stabbing', 'knife-like', 'electric', 'radiating'] },
	{ id => 'dull',        label => 'Dull ache',         kind => 'pain',
		aliases => ['dull', 'dull ache', 'dull pain'] },
	{ id => 'throbbing',   label => 'Throbbing',         kind => 'pain',
		aliases => [qw(throbbing pounding pulsing beating)] },
	{ id => 'cramp',       label => 'Cramp',             kind => 'pain',
		aliases => ['cramp', 'cramps', 'cramping', 'spasm', 'spasming', 'charley horse'] },
	{ id => 'pressure',    label => 'Pressure',          kind => 'pain',
		aliases => [qw(pressure heaviness heavy)] },
	{ id => 'tender',      label => 'Tender to touch',   kind => 'pain',
		aliases => ['tender', 'sensitive', 'sore to touch', 'hurts to touch'] },
	{ id => 'burning',     label => 'Burning',           kind => 'pain',
		aliases => [qw(burning burn burns burnt scalding)] },
	{ id => 'stinging',    label => 'Stinging',          kind => 'pain',
		aliases => [qw(stinging sting stings smarting prickly)] },
	# skin family
	{ id => 'itchy',       label => 'Itchy',             kind => 'itch',
		aliases => [qw(itch itchy itching scratchy scratch scratches)] },
	{ id => 'rash',        label => 'Rash',              kind => 'rash',
		aliases => [qw(rash rashes rashing rashy broken out outbreak eruption)] },
	{ id => 'eczema',      label => 'Eczema',            kind => 'rash',
		aliases => ['eczema', 'dermatitis', 'atopic'] },
	{ id => 'hives',       label => 'Hives',             kind => 'rash',
		aliases => [qw(hives welts nettle rash)] },
	{ id => 'acne',        label => 'Acne or pimples',   kind => 'rash',
		aliases => [qw(acne pimple pimples spot spots breakout)] },
	{ id => 'red',         label => 'Red or inflamed',   kind => 'rash',
		aliases => [qw(red redness flushed inflamed inflammation)] },
	{ id => 'blister',     label => 'Blister',           kind => 'rash',
		aliases => [qw(blister blisters vesicle)] },
	{ id => 'dry',         label => 'Dry or cracked',    kind => 'rash',
		aliases => [qw(dry dryness flaky flaking cracked cracking peeling)] },
	{ id => 'sunburn',     label => 'Sunburn',           kind => 'rash',
		aliases => ['sunburn', 'sunburned', 'burnt by the sun'] },
	{ id => 'discharge',   label => 'Discharge or oozing', kind => 'rash',
		aliases => ['discharge', 'oozing', 'weeping', 'pus', 'pus-filled', 'crusty', 'white spots', 'white patches', 'exudate'] },
	{ id => 'boil',        label => 'Boil or cyst',      kind => 'rash',
		aliases => [qw(boil abscess cyst cyst-like)] },
	{ id => 'mole',        label => 'Mole or spot',      kind => 'lesion',
		aliases => ['mole', 'moles', 'freckle', 'lesion', 'wart', 'skin tag', 'growth', 'changing mole', 'dark spot'],
		care => 'check' },
	{ id => 'lump',        label => 'Lump or bump',      kind => 'lesion',
		aliases => [qw(lump lumps bump bumps knot nodule mass)] },
	{ id => 'bruise',      label => 'Bruise',            kind => 'lesion',
		aliases => ['bruise', 'bruised', 'black and blue', 'hematoma'] },
	{ id => 'cut',         label => 'Cut or graze',      kind => 'lesion',
		aliases => [qw(cut cuts graze grazed scrape scraped scratch wound)] },
	{ id => 'nail_change', label => 'Nail change',       kind => 'lesion',
		aliases => ['nail', 'nails', 'toenail', 'fingernail', 'ingrown nail', 'discoloured nail', 'brittle nail'] },
	# swelling, numbness, stiffness, weakness
	{ id => 'swollen',     label => 'Swollen',           kind => 'swelling',
		aliases => ['swollen', 'swelling', 'puffy', 'puffiness', 'puffed', 'edema', 'oedema', 'goiter', 'goitre', 'enlarged thyroid'] },
	{ id => 'full',        label => 'Full or bloated',   kind => 'swelling',
		aliases => [qw(full fullness bloated bloating distended)] },
	{ id => 'numb',        label => 'Numb',              kind => 'numbness',
		aliases => [qw(numb numbness dead deadened)] },
	{ id => 'tingling',    label => 'Tingling',          kind => 'numbness',
		aliases => ['tingling', 'tingle', 'pins and needles', 'prickling'] },
	{ id => 'stiff',       label => 'Stiff',             kind => 'stiffness',
		aliases => [qw(stiff stiffness tight tightness rigid)] },
	{ id => 'weak',        label => 'Weak',              kind => 'weakness',
		aliases => [qw(weak weakness wobbly giving way give way)] },
	{ id => 'dizzy',       label => 'Dizzy',             kind => 'weakness',
		aliases => [qw(dizzy dizziness lightheaded vertigo faint faintness)] },
	{ id => 'tremor',      label => 'Tremor or shake',   kind => 'weakness',
		aliases => [qw(tremor tremble trembling shake shaking shaky)] },
	# senses and ears
	{ id => 'ringing',     label => 'Ringing',           kind => 'sensory',
		aliases => ['ringing', 'tinnitus', 'buzz', 'buzzing', 'humming'] },
	{ id => 'popping',     label => 'Popping or clicking', kind => 'sensory',
		aliases => ['popping', 'pop', 'pops', 'clicking', 'click', 'clicks', 'crackle', 'crackling'] },
	{ id => 'blocked',     label => 'Blocked or stuffy', kind => 'sensory',
		aliases => ['blocked', 'stuffy', 'congested', 'congestion', 'plugged', 'fullness in the ear'] },
	{ id => 'hearing_loss', label => 'Muffled hearing',  kind => 'sensory',
		aliases => ['muffled', 'hearing loss', 'cant hear', 'can\'t hear', 'hard of hearing'] },
	{ id => 'blurry',      label => 'Blurry vision',     kind => 'sensory',
		aliases => ['blurry', 'blurred', 'double vision', 'vision change', 'vision is blurry', 'cant see clearly'] },
	{ id => 'gritty',      label => 'Gritty or sandy eye', kind => 'sensory',
		aliases => ['gritty', 'sandy', 'foreign body', 'something in my eye'] },
	{ id => 'watery',      label => 'Watery',            kind => 'sensory',
		aliases => [qw(watery watering tears teary)] },
	{ id => 'lid_swelling', label => 'Puffy eyelid',     kind => 'sensory',
		aliases => ['puffy eyelid', 'lid swelling', 'stye', 'swollen eyelid'] },
	{ id => 'light_sensitive', label => 'Light hurts',   kind => 'sensory',
		aliases => ['light hurts', 'photophobia', 'sensitive to light', 'bright light hurts'] },
	{ id => 'taste_loss',  label => 'Can\'t taste',      kind => 'sensory',
		aliases => ['cant taste', 'can\'t taste', 'lost taste', 'no taste', 'taste is gone', 'metallic taste', 'taste change'] },
	{ id => 'smell_loss',  label => 'Can\'t smell',      kind => 'sensory',
		aliases => ['cant smell', 'can\'t smell', 'lost smell', 'no smell', 'smell is gone'] },
	{ id => 'foggy',       label => 'Foggy',             kind => 'sensory',
		aliases => ['foggy', 'brain fog', 'fog', 'spaced out'] },
	# stomach and whole-body illness
	{ id => 'nausea',      label => 'Nausea',            kind => 'sick',
		aliases => ['nausea', 'nauseous', 'queasy', 'sick to my stomach', 'want to vomit'] },
	{ id => 'vomit',       label => 'Vomiting',          kind => 'sick',
		aliases => ['vomit', 'vomiting', 'throwing up', 'threw up'] },
	{ id => 'diarrhea',    label => 'Diarrhea',          kind => 'sick',
		aliases => ['diarrhea', 'diarrhoea', 'loose stools', 'the runs'] },
	{ id => 'constipation', label => 'Constipation',     kind => 'sick',
		aliases => ['constipation', 'constipated', 'cant go'] },
	{ id => 'heartburn',   label => 'Heartburn',         kind => 'sick',
		aliases => ['heartburn', 'reflux', 'acid', 'acid reflux'] },
	{ id => 'fever',       label => 'Fever',             kind => 'fever',
		aliases => [qw(fever feverish chills temperature)] },
	{ id => 'cold',        label => 'Cold symptoms',     kind => 'cold',
		aliases => ['cold', 'runny nose', 'sneezing', 'sniffles', 'congested nose', 'head cold'] },
	{ id => 'flu',         label => 'Flu-like',          kind => 'flu',
		aliases => ['flu', 'influenza', 'body aches', 'aching all over'] },
	{ id => 'fatigue',     label => 'Tired',             kind => 'fatigue',
		aliases => ['tired', 'fatigue', 'fatigued', 'exhausted', 'wiped', 'no energy', 'drained'] },
	{ id => 'weight_loss', label => 'Losing weight',     kind => 'sick',
		aliases => ['losing weight', 'weight loss', 'lost weight', 'weight dropping', 'losing weight without trying'] },
	{ id => 'weight_gain', label => 'Gaining weight',    kind => 'sick',
		aliases => ['gaining weight', 'weight gain', 'gained weight', 'putting on weight'] },
	{ id => 'cold_intolerance', label => 'Feeling cold', kind => 'sick',
		aliases => ['feeling cold', 'cold intolerance', 'always cold', 'sensitive to cold', 'cant get warm', 'can\'t get warm'] },
	{ id => 'heat_intolerance', label => 'Feeling hot',  kind => 'sick',
		aliases => ['feeling hot', 'heat intolerance', 'always hot', 'sensitive to heat', 'overheating', 'cant stand the heat', 'can\'t stand the heat'] },
	# chest, breath and heart
	{ id => 'cough',       label => 'Cough',             kind => 'breath',
		aliases => [qw(cough coughing hacking)] },
	{ id => 'breathless',  label => 'Short of breath',   kind => 'breath',
		aliases => ['short of breath', 'breathless', 'cant breathe', 'can\'t breathe', 'winded', 'out of breath', 'gasping'] },
	{ id => 'wheeze',      label => 'Wheezing',          kind => 'breath',
		aliases => [qw(wheeze wheezing whistle whistling)] },
	{ id => 'sprain',      label => 'Sprain or twist',   kind => 'pain',
		aliases => [qw(sprain sprained twisted rolled)] },
	{ id => 'heel_pain',   label => 'Heel or arch pain', kind => 'pain',
		aliases => ['heel pain', 'arch pain', 'plantar', 'plantar fasciitis'] },
	{ id => 'bleeding',    label => 'Bleeding',          kind => 'lesion',
		aliases => [qw(bleeding bleeds blood)] },
	{ id => 'ulcer',       label => 'Ulcer or sore',     kind => 'lesion',
		aliases => [qw(ulcer ulcerated canker sore)] },
	{ id => 'sensitive',   label => 'Sensitive',         kind => 'pain',
		aliases => [qw(sensitive sensitivity)] },
	{ id => 'broken',      label => 'Broken or chipped', kind => 'lesion',
		aliases => [qw(broken chipped fractured)] },
	{ id => 'ingrown',     label => 'Ingrown',           kind => 'lesion',
		aliases => [qw(ingrown ingrowing)] },
	{ id => 'cold_sore',   label => 'Cold sore',         kind => 'rash',
		aliases => ['cold sore', 'cold sores', 'herpes labialis'] },
	{ id => 'tightness',   label => 'Chest tightness',   kind => 'breath',
		aliases => ['chest tightness', 'tight chest', 'band around my chest', 'chest pressure'] },
	{ id => 'palpitations', label => 'Palpitations',     kind => 'heart',
		aliases => ['palpitations', 'heart racing', 'racing heart', 'pounding heart', 'skipped beat', 'fluttering'] },
	# throat and head
	{ id => 'sore_throat', label => 'Sore throat',       kind => 'sore_throat',
		aliases => ['sore throat', 'throat pain', 'scratchy throat', 'painful throat'] },
	{ id => 'hoarse',      label => 'Hoarse',            kind => 'sore_throat',
		aliases => [qw(hoarse raspy voice)] },
	{ id => 'swollen_glands', label => 'Swollen glands', kind => 'sore_throat',
		aliases => ['swollen glands', 'swollen gland', 'glands', 'gland', 'lymph nodes', 'lymph node', 'lymph glands', 'swollen lymph', 'swollen lymph node', 'swollen lymph nodes'] },
	{ id => 'lump_feeling', label => 'Lump in throat',   kind => 'sore_throat',
		aliases => ['lump in my throat', 'something stuck in my throat', 'globus'] },
	{ id => 'difficulty_swallowing', label => 'Hard to swallow', kind => 'sore_throat',
		aliases => ['hard to swallow', 'difficulty swallowing', 'painful swallow', 'cant swallow'] },
	{ id => 'headache',    label => 'Headache',          kind => 'headache',
		aliases => [qw(headache headaches migraine migraines)] },
	# mind
	{ id => 'anxiety',     label => 'Anxious',           kind => 'anxiety',
		aliases => [qw(anxious anxiety nervous worried worry stressed stress uneasy)] },
	{ id => 'panic',       label => 'Panic',             kind => 'anxiety',
		aliases => ['panic', 'panic attack', 'panicky', 'dread'] },
	{ id => 'low_mood',    label => 'Low mood',          kind => 'low_mood',
		aliases => ['low mood', 'depressed', 'depression', 'sad', 'down', 'hopeless', 'unhappy'] },
	{ id => 'insomnia',    label => 'Can\'t sleep',      kind => 'low_mood',
		aliases => ['insomnia', 'cant sleep', 'can\'t sleep', 'trouble sleeping', 'awake all night'] },
	{ id => 'forgetful',   label => 'Forgetful',         kind => 'sensory',
		aliases => [qw(forgetful forgetfulness memory memory loss)] },
	{ id => 'racing_thoughts', label => 'Racing thoughts', kind => 'anxiety',
		aliases => ['racing thoughts', 'mind racing', 'thoughts racing'] },
	{ id => 'clumsiness',  label => 'Clumsy',            kind => 'weakness',
		aliases => [qw(clumsy clumsiness unsteady dropping things)] },
	# waterworks and belly
	{ id => 'urination_pain', label => 'Pain when peeing', kind => 'sick',
		aliases => ['pain when peeing', 'painful urination', 'burning when i pee', 'hurts to pee', 'pain when i urinate'] },
	{ id => 'urination_frequent', label => 'Peeing often', kind => 'sick',
		aliases => ['peeing often', 'frequent urination', 'need to pee all the time', 'always need to pee'] },
	{ id => 'urination_urgency', label => 'Urgency',     kind => 'sick',
		aliases => ['urgency', 'cant hold it', 'can\'t hold it', 'sudden need to pee'] },
	{ id => 'blood_in_urine', label => 'Blood in urine', kind => 'lesion',
		aliases => ['blood in urine', 'blood in my pee', 'blood when i pee', 'bloody urine'] },
	{ id => 'gas',          label => 'Gas',              kind => 'sick',
		aliases => [qw(gas gassy wind flatulence farting)] },
	{ id => 'gurgling',     label => 'Gurgling',         kind => 'sick',
		aliases => [qw(gurgling rumbling stomach churning)] },
	{ id => 'appetite_loss', label => 'Off my food',     kind => 'sick',
		aliases => ['off my food', 'no appetite', 'lost appetite', 'not hungry', 'appetite loss'] },
	{ id => 'thirst',       label => 'Very thirsty',     kind => 'sick',
		aliases => [qw(thirst thirsty dehydrated)] },
	{ id => 'hiccups',      label => 'Hiccups',          kind => 'sick',
		aliases => [qw(hiccups hiccup hiccuping)] },
	# head and senses
	{ id => 'hair_loss',    label => 'Hair falling out', kind => 'lesion',
		aliases => ['hair falling out', 'hair loss', 'losing hair', 'bald patch', 'thinning hair'] },
	{ id => 'sinus_pressure', label => 'Sinus pressure', kind => 'pain',
		aliases => ['sinus pressure', 'sinus pain', 'sinuses', 'face pressure'] },
	{ id => 'facial_pain',  label => 'Facial pain or tenderness', kind => 'pain',
		aliases => ['facial pain', 'face pain', 'facial tenderness', 'face tenderness', 'face hurts', 'face is tender', 'sinus tenderness'] },
	{ id => 'nosebleed',    label => 'Nosebleed',        kind => 'lesion',
		aliases => [qw(nosebleed nosebleeds bleeding nose)] },
	{ id => 'runny',        label => 'Runny',            kind => 'cold',
		aliases => ['runny nose', 'running nose', 'dripping nose', 'watery nose'] },
	{ id => 'sneeze',       label => 'Sneezing',         kind => 'cold',
		aliases => [qw(sneeze sneezing sneezes)] },
	{ id => 'phlegm',       label => 'Phlegm',           kind => 'breath',
		aliases => [qw(phlegm sputum mucus chesty)] },
	{ id => 'floaters',     label => 'Floaters',         kind => 'sensory',
		aliases => [qw(floaters floaty spots in vision)] },
	{ id => 'sweating',     label => 'Sweating',         kind => 'fever',
		aliases => [qw(sweating sweaty sweats night sweats)] },
	{ id => 'sleepiness',   label => 'Sleepy',           kind => 'fatigue',
		aliases => [qw(sleepy sleepiness drowsy drowsiness)] },
	# joints and teeth
	{ id => 'grinding',     label => 'Grinding',         kind => 'stiffness',
		aliases => [qw(grinding grinds crunching)] },
	{ id => 'locking',      label => 'Locking',          kind => 'stiffness',
		aliases => [qw(locking locks locked stuck)] },
	{ id => 'giving_way',   label => 'Gives way',        kind => 'weakness',
		aliases => ['gives way', 'giving way', 'gave way', 'buckling', 'collapsing'] },
	{ id => 'gum_bleeding', label => 'Bleeding gums',    kind => 'lesion',
		aliases => ['bleeding gums', 'gums bleed', 'blood when brushing'] },
	{ id => 'tooth_sensitive', label => 'Sensitive tooth', kind => 'pain',
		aliases => ['sensitive tooth', 'sensitive teeth', 'tooth sensitivity', 'hurts with cold'] },
	{ id => 'tooth_loose',  label => 'Loose tooth',      kind => 'lesion',
		aliases => [qw(loose tooth wobbly tooth)] },
	{ id => 'chipped',      label => 'Chipped tooth',    kind => 'lesion',
		aliases => ['chipped tooth', 'chipped', 'broken tooth'] },
	{ id => 'taste_change', label => 'Taste change',     kind => 'sensory',
		aliases => ['taste change', 'tastes different', 'metallic taste', 'everything tastes'] },
	{ id => 'bad_breath',   label => 'Bad breath',       kind => 'sick',
		aliases => ['bad breath', 'halitosis', 'breath smells'] },
);

my %HEALTH_SYMPTOM = map { $_->{'id'} => $_ } @HEALTH_SYMPTOMS;

# The descriptors every part may offer, in the order they are shown.
my @HEALTH_SYMPTOM_GENERAL = qw(
	sore aching sharp dull throbbing burning stinging tender pressure
	itchy rash red dry swollen numb tingling stiff weak mole lump bruise cut blister
);

# Extra descriptors by body zone. A zone not named here still gets the general
# shelf; these are the ones that make sense on that part and nowhere else.
my %HEALTH_SYMPTOM_ZONE = (
	head      => [qw(headache dizzy light_sensitive foggy pressure hair_loss forgetful racing_thoughts sinus_pressure)],
	face      => [qw(acne dry rash swollen tingling numb sunburn sinus_pressure facial_pain nosebleed runny sneeze blocked pressure headache discharge smell_loss)],
	jaw       => [qw(click lock stiff ache swollen)],
	throat    => [qw(sore_throat hoarse swollen_glands lump_feeling difficulty_swallowing)],
	neck      => [qw(stiff swollen_glands ache sharp)],
	chest     => [qw(cough breathless wheeze palpitations tightness heartburn phlegm sweating dizzy fatigue)],
	stomach   => [qw(nausea heartburn full bloated cramp gas gurgling appetite_loss thirst hiccups)],
	upper_back => [qw(sharp stiff cramp)],
	lower_back => [qw(sharp stiff cramp)],
	abdomen   => [qw(nausea vomit diarrhea constipation full bloated cramp gas gurgling appetite_loss thirst hiccups)],
	pelvis    => [qw(itchy discharge burning pressure urination_pain urination_frequent urination_urgency blood_in_urine)],
	buttocks  => [qw(itchy rash boil)],
	hip_left  => [qw(ache stiff click locking giving_way grinding)],
	hip_right => [qw(ache stiff click locking giving_way grinding)],
	shoulder_left => [qw(ache stiff weak click locking giving_way grinding)],
	shoulder_right => [qw(ache stiff weak click locking giving_way grinding)],
	upper_arm_left => [qw(ache weak cramp)],
	upper_arm_right => [qw(ache weak cramp)],
	forearm_left => [qw(ache weak tingling)],
	forearm_right => [qw(ache weak tingling)],
	elbow_left => [qw(ache stiff swollen click locking grinding)],
	elbow_right => [qw(ache stiff swollen click locking grinding)],
	wrist_left => [qw(ache stiff swollen tingling click locking grinding)],
	wrist_right => [qw(ache stiff swollen tingling click locking grinding)],
	hand_left => [qw(itchy rash dry cracked numb tingling swollen cut blister)],
	hand_right => [qw(itchy rash dry cracked numb tingling swollen cut blister)],
	finger_left => [qw(itchy rash swollen stiff numb tingling cut nail_change)],
	finger_right => [qw(itchy rash swollen stiff numb tingling cut nail_change)],
	thigh_left => [qw(ache cramp weak numb)],
	thigh_right => [qw(ache cramp weak numb)],
	shin_left => [qw(cramp ache swollen bruise)],
	shin_right => [qw(cramp ache swollen bruise)],
	knee_left => [qw(ache stiff swollen click weak locking giving_way grinding)],
	knee_right => [qw(ache stiff swollen click weak locking giving_way grinding)],
	ankle_left => [qw(sprain swollen stiff ache weak giving_way locking)],
	ankle_right => [qw(sprain swollen stiff ache weak giving_way locking)],
	foot_left => [qw(itchy rash blister swollen cramp numb tingling heel_pain nail_change)],
	foot_right => [qw(itchy rash blister swollen cramp numb tingling heel_pain nail_change)],
	toe_left => [qw(itchy rash swollen cramp numb nail_change)],
	toe_right => [qw(itchy rash swollen cramp numb nail_change)],
	eye_left => [qw(blurry gritty red swollen discharge light_sensitive itchy watery lid_swelling floaters)],
	eye_right => [qw(blurry gritty red swollen discharge light_sensitive itchy watery lid_swelling floaters)],
	ear_left => [qw(ringing popping blocked pressure discharge ache itchy hearing_loss dizzy sore tender)],
	ear_right => [qw(ringing popping blocked pressure discharge ache itchy hearing_loss dizzy sore tender)],
	mind => [qw(anxiety panic low_mood foggy insomnia fatigue sleepiness sweating)],
);

# A close-up can offer finer descriptors than its body zone (the tongue can
# sting and lose taste; a knuckle can click). The id is the close-up part id
# from public/js/manager/health.js.
my %HEALTH_SYMPTOM_PART = (
	tongue => [qw(stinging taste_loss taste_change sore swollen numb burning)],
	mouth => [qw(sore ulcer bleeding taste_loss taste_change dry bad_breath gum_bleeding tooth_sensitive tooth_loose chipped)],
	gums => [qw(bleeding gum_bleeding sore swollen tender tooth_sensitive)],
	tooth => [qw(ache sharp sensitive tooth_sensitive swollen broken chipped tooth_loose grinding)],
	uvula => [qw(swollen sore)],
	palate => [qw(sore burning swollen)],
	lip => [qw(dry cracked sore blister cold_sore)],
	nostril => [qw(blocked discharge dry bleeding runny nosebleed sneeze)],
	septum => [qw(sore dry bleeding nosebleed)],
	eyelid => [qw(swollen itchy gritty lid_swelling)],
	iris => [qw(blurry light_sensitive pain)],
	pupil => [qw(blurry light_sensitive)],
	knuckle => [qw(ache stiff swollen click dry cracked)],
	fingertip => [qw(numb tingling cut dry cracked)],
	fingernail => [qw(nail_change cut)],
	palm => [qw(itchy rash dry cracked)],
	heel => [qw(heel_pain dry cracked)],
	arch => [qw(heel_pain cramp)],
	ball => [qw(ache cramp)],
	toenail => [qw(nail_change ingrown)],
	sole => [qw(itchy rash dry cracked)],
	spine => [qw(ache stiff sharp)],
	shoulder_blade => [qw(ache stiff sharp)],
	sacrum => [qw(ache stiff)],
	tailbone => [qw(ache sharp)],
	appendix => [qw(sharp ache tender)],
	heart => [qw(palpitations tightness pressure sharp sore breathless dizzy fatigue)],
	kidney => [qw(ache sharp urination_pain urination_frequent urination_urgency blood_in_urine fever burning pressure sore)],
	kidney_left => [qw(ache sharp urination_pain urination_frequent urination_urgency blood_in_urine fever burning pressure sore)],
	kidney_right => [qw(ache sharp urination_pain urination_frequent urination_urgency blood_in_urine fever burning pressure sore)],
	ureter => [qw(urination_pain urination_frequent urination_urgency blood_in_urine sharp cramp sore pressure fever)],
	ureter_left => [qw(urination_pain urination_frequent urination_urgency blood_in_urine sharp cramp sore pressure fever)],
	ureter_right => [qw(urination_pain urination_frequent urination_urgency blood_in_urine sharp cramp sore pressure fever)],
	bladder => [qw(burning pressure urination_pain urination_frequent urination_urgency blood_in_urine fever sore cramp)],
	pelvis => [qw(itchy discharge burning pressure urination_pain urination_frequent urination_urgency blood_in_urine sore cramp)],
	# sinuses and inner ear
	sinus => [qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender swollen fever)],
	frontal_sinus => [qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender swollen fever)],
	maxillary_sinus => [qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender swollen fever)],
	maxillary_sinus_left => [qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender swollen fever)],
	maxillary_sinus_right => [qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender swollen fever)],
	ethmoid_sinus => [qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender swollen fever)],
	ethmoid_left => [qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender swollen fever)],
	ethmoid_right => [qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender swollen fever)],
	sphenoid_sinus => [qw(sinus_pressure pressure blocked headache discharge smell_loss facial_pain sore tender swollen fever)],
	eardrum => [qw(ringing pressure blocked popping hearing_loss discharge sore tender)],
	middle_ear => [qw(pressure blocked popping hearing_loss discharge sore ringing dizzy fever)],
	ossicles => [qw(hearing_loss pressure blocked popping sore)],
	eustachian_tube => [qw(blocked popping pressure hearing_loss sore ringing)],
	cochlea => [qw(ringing hearing_loss dizzy pressure sore)],
	semicircular_canals => [qw(dizzy ringing hearing_loss pressure)],
	inner_ear => [qw(ringing hearing_loss dizzy pressure blocked popping sore discharge)],
	lung => [qw(cough breathless wheeze phlegm)],
	stomach_organ => [qw(nausea heartburn full)],
	liver => [qw(ache fullness)],
	# heart and circulation detail
	aorta => [qw(tightness pressure sharp sore breathless dizzy)],
	pericardium => [qw(sharp pressure sore tightness palpitations breathless fever)],
	heart_valve => [qw(palpitations tightness pressure breathless dizzy)],
	aortic_valve => [qw(sharp pressure tightness breathless dizzy fatigue)],
	mitral_valve => [qw(palpitations breathless fatigue dizzy pressure tightness)],
	pulmonary_valve => [qw(breathless palpitations tightness dizzy fatigue)],
	tricuspid_valve => [qw(palpitations breathless fatigue swollen pressure)],
	coronary_artery => [qw(tightness pressure sharp breathless sweating dizzy)],
	left_coronary => [qw(tightness pressure sharp breathless sweating dizzy)],
	right_coronary => [qw(tightness pressure sharp breathless sweating nausea dizzy)],
	vena_cava => [qw(swollen pressure breathless fatigue dizzy)],
	superior_vena_cava => [qw(swollen pressure breathless dizzy)],
	inferior_vena_cava => [qw(swollen pressure breathless fatigue dizzy)],
	pulmonary_artery => [qw(breathless tightness pressure sharp dizzy fatigue)],
	pulmonary_veins => [qw(breathless tightness pressure fatigue dizzy)],
	# endocrine system
	thyroid => [qw(swollen lump fatigue palpitations tremor sweating hair_loss weight_loss weight_gain cold_intolerance heat_intolerance difficulty_swallowing hoarse)],
	thyroid_left => [qw(swollen lump fatigue palpitations tremor sweating hair_loss weight_loss weight_gain cold_intolerance heat_intolerance difficulty_swallowing hoarse)],
	thyroid_right => [qw(swollen lump fatigue palpitations tremor sweating hair_loss weight_loss weight_gain cold_intolerance heat_intolerance difficulty_swallowing hoarse)],
	thyroid_isthmus => [qw(swollen lump fatigue palpitations tremor sweating hair_loss weight_loss weight_gain cold_intolerance heat_intolerance difficulty_swallowing hoarse)],
	adrenal => [qw(fatigue dizzy thirst palpitations sweating weight_loss)],
	adrenal_left => [qw(fatigue dizzy thirst palpitations sweating weight_loss)],
	adrenal_right => [qw(fatigue dizzy thirst palpitations sweating weight_loss)],
	hypothalamus => [qw(thirst appetite_loss sleepiness insomnia sweating headache)],
	pineal => [qw(insomnia sleepiness headache)],
	pituitary => [qw(headache blurry fatigue thirst appetite_loss weight_loss weight_gain)],
	# skin cross-section: layers and appendages
	epidermis => [qw(itchy rash red dry mole lump acne eczema hives sunburn blister cut bruise boil ulcer cold_sore discharge)],
	dermis => [qw(itchy rash red swollen lump bruise tender sore burning cut blister boil cold_sore)],
	subcutis => [qw(lump bruise swollen tender pressure sore)],
	hair_follicle => [qw(itchy rash red lump boil hair_loss dry ingrown)],
	sweat_gland => [qw(sweating rash itchy lump swollen red)],
	sebaceous_gland => [qw(acne boil lump swollen red tender rash)],
	nerve_ending => [qw(itchy burning stinging tingling numb sore sharp tender)],
	nail => [qw(nail_change cut bruise swollen dry ingrown)],
	# reproductive and breast health
	breast_left => [qw(lump sore tender swollen red rash itchy discharge)],
	breast_right => [qw(lump sore tender swollen red rash itchy discharge)],
	nipple_left => [qw(sore tender dry cut itchy discharge lump bleeding)],
	nipple_right => [qw(sore tender dry cut itchy discharge lump bleeding)],
	vulva => [qw(itchy burning sore tender rash red swollen dry ulcer blister discharge lump bleeding)],
	labia => [qw(itchy swollen sore rash lump dry tender)],
	clitoris => [qw(sore tender swollen itchy)],
	vaginal_opening => [qw(discharge itchy burning sore dry)],
	pubic_area => [qw(itchy rash lump sore boil)],
	perineum => [qw(sore tender itchy swollen cut)],
	vagina => [qw(discharge itchy burning dry sore bleeding tender)],
	penis => [qw(discharge itchy burning sore rash red swollen lump dry ulcer tender)],
	glans => [qw(sore burning itchy red discharge tender)],
	scrotum => [qw(itchy rash lump swollen sore tender)],
	testis_left => [qw(lump sore swollen tender pressure sharp)],
	testis_right => [qw(lump sore swollen tender pressure sharp)],
	uterus => [qw(cramp pressure sore bleeding full)],
	cervix => [qw(discharge bleeding sore tender)],
	ovary_left => [qw(sore sharp pressure swollen)],
	ovary_right => [qw(sore sharp pressure swollen)],
	fallopian_tube_left => [qw(sore sharp pressure)],
	fallopian_tube_right => [qw(sore sharp pressure)],
	prostate => [qw(pressure burning sore swollen urination_pain urination_frequent urination_urgency blood_in_urine)],
	seminal_vesicle_left => [qw(sore pressure)],
	seminal_vesicle_right => [qw(sore pressure)],
	vas_deferens_left => [qw(sore sharp)],
	vas_deferens_right => [qw(sore sharp)],
	urethra => [qw(burning urination_pain discharge itchy sore urination_frequent urination_urgency blood_in_urine pressure)],
	# lymphatic and immune system
	lymph_node => [qw(swollen_glands swollen tender lump sore red fever)],
	cervical_node => [qw(swollen_glands swollen tender lump sore red fever)],
	cervical_node_left => [qw(swollen_glands swollen tender lump sore red fever)],
	cervical_node_right => [qw(swollen_glands swollen tender lump sore red fever)],
	axillary_node => [qw(swollen_glands swollen tender lump sore red fever)],
	axillary_node_left => [qw(swollen_glands swollen tender lump sore red fever)],
	axillary_node_right => [qw(swollen_glands swollen tender lump sore red fever)],
	inguinal_node => [qw(swollen_glands swollen tender lump sore red fever)],
	inguinal_node_left => [qw(swollen_glands swollen tender lump sore red fever)],
	inguinal_node_right => [qw(swollen_glands swollen tender lump sore red fever)],
	tonsil => [qw(sore swollen tender red discharge ulcer sore_throat difficulty_swallowing fever)],
	tonsil_left => [qw(sore swollen tender red discharge ulcer sore_throat difficulty_swallowing fever)],
	tonsil_right => [qw(sore swollen tender red discharge ulcer sore_throat difficulty_swallowing fever)],
	adenoid => [qw(blocked sore swollen discharge runny difficulty_swallowing)],
	thymus => [qw(sore pressure lump swollen tender)],
	spleen => [qw(sore ache tender pressure sharp swollen)],
);

# The modifiers a symptom may carry. Closed so the record and the model share
# one vocabulary; an unknown value is dropped rather than guessed.
my %HEALTH_EVIDENCE = (
	sign      => 'a sign I can see or feel from outside',
	sensation => 'a sensation only I can feel',
	worry     => 'a worry without a sign or sensation yet',
	unknown   => 'not sure',
);
my %HEALTH_PATTERN = (
	constant    => 'there all the time',
	intermittent => 'comes and goes',
	once        => 'happened once',
);
my %HEALTH_ONSET = (
	now    => 'just now',
	today  => 'today',
	days   => 'a few days',
	weeks  => 'weeks',
	longer => 'longer',
);
my %HEALTH_TREND = (
	worse   => 'getting worse',
	same    => 'about the same',
	better  => 'better',
	cleared => 'gone',
);
my %HEALTH_CERTAINTY = (
	stated  => 'said plainly',
	hedged  => 'hedged ("I think", "maybe")',
	unknown => 'not sure',
);
my %HEALTH_CARE = (
	none   => 'no special concern',
	check  => 'wants it checked',
	urgent => 'wants help now',
);
my %HEALTH_TREATMENT_RESPONSE = (
	better => 'better',
	same   => 'about the same',
	worse  => 'worse',
);

# The body zones a person names, and the everyday words for them. A generic
# word appears on both sides; a side word in the sentence narrows it in
# health_vocabulary_lookup(). The ids are Domain::Feel's zones.
my %HEALTH_ZONE_WORDS = (
	head => ['head', 'noggin', 'cranium', 'scalp', 'hypothalamus', 'pineal', 'pineal gland', 'pituitary', 'pituitary gland'] ,
	face => [qw(face sinus sinuses)] ,
	jaw => [qw(jaw chin)] ,
	throat => [qw(throat tonsil tonsils tonsillitis adenoid adenoids)] ,
	neck => [qw(neck nape gland glands), 'lymph node', 'lymph nodes', 'lymph gland', 'lymph glands', 'swollen gland', 'swollen glands', 'cervical nodes', 'thyroid', 'thyroid gland'] ,
	chest => [qw(chest ribcage ribs breast breasts nipple nipples pectorals armpit armpits axilla thymus), 'axillary nodes', qw(heart aorta), 'heart valve', 'heart valves', 'aortic valve', 'mitral valve', 'pulmonary valve', 'tricuspid valve', 'tricuspid', 'coronary', 'coronary artery', 'coronary arteries', 'left coronary', 'left coronary artery', 'lad', 'right coronary', 'right coronary artery', 'vena cava', 'venae cavae', 'superior vena cava', 'inferior vena cava', 'pulmonary artery', 'pulmonary vein', 'pulmonary veins', 'pericardium'] ,
	stomach => [qw(stomach)] ,
	upper_back => ['upper back', 'between the shoulder blades', 'thoracic back'] ,
	lower_back => ['lower back', 'lumbar', 'lumbago', 'adrenal', 'adrenals', 'adrenal gland', 'adrenal glands'] ,
	abdomen => [qw(abdomen belly tummy spleen)] ,
	buttocks => [qw(buttocks butt rear)] ,
	pelvis => [qw(pelvis groin crotch privates genital genitals vulva vagina labia clitoris penis scrotum testicle testicles testis testes perineum pubic uterus womb cervix ovary ovaries fallopian prostate), 'inguinal node', 'inguinal nodes'] ,
	hip_left => ['left hip'] ,
	hip_right => ['right hip'] ,
	shoulder_left => ['left shoulder'] ,
	shoulder_right => ['right shoulder'] ,
	upper_arm_left => ['left upper arm', 'left arm'] ,
	upper_arm_right => ['right upper arm', 'right arm'] ,
	forearm_left => ['left forearm', 'left arm'] ,
	forearm_right => ['right forearm', 'right arm'] ,
	elbow_left => ['left elbow'] ,
	elbow_right => ['right elbow'] ,
	wrist_left => ['left wrist'] ,
	wrist_right => ['right wrist'] ,
	hand_left => ['left hand', 'left palm', 'left knuckles', 'left knuckle'] ,
	hand_right => ['right hand', 'right palm', 'right knuckles', 'right knuckle'] ,
	finger_left => ['left finger', 'left fingers', 'left knuckles', 'left knuckle'] ,
	finger_right => ['right finger', 'right fingers', 'right knuckles', 'right knuckle'] ,
	thigh_left => ['left thigh'] ,
	thigh_right => ['right thigh'] ,
	knee_left => ['left knee'] ,
	knee_right => ['right knee'] ,
	shin_left => ['left shin', 'left calf'] ,
	shin_right => ['right shin', 'right calf'] ,
	ankle_left => ['left ankle'] ,
	ankle_right => ['right ankle'] ,
	foot_left => ['left foot'] ,
	foot_right => ['right foot'] ,
	toe_left => ['left toe', 'left toes'] ,
	toe_right => ['right toe', 'right toes'] ,
	eye_left => ['left eye', 'left vision'] ,
	eye_right => ['right eye', 'right vision'] ,
	ear_left => ['left ear'] ,
	ear_right => ['right ear'] ,
	mind => [qw(mind mental headspace)] ,
);

# The words with no side. They are added to both sides of a paired zone.
my %HEALTH_ZONE_BOTH = (
	hip => [qw(hip hips)] ,
	shoulder => [qw(shoulder shoulders)] ,
	arm => ['arm', 'arms'] ,
	upper_arm => ['upper arm', 'upper arms'] ,
	forearm => ['forearm', 'forearms'] ,
	elbow => [qw(elbow elbows)] ,
	wrist => [qw(wrist wrists)] ,
	hand => [qw(hand hands palm palms knuckle knuckles)] ,
	finger => [qw(finger fingers knuckle knuckles)] ,
	thigh => [qw(thigh thighs)] ,
	knee => [qw(knee knees)] ,
	shin => [qw(shin shins calf calves)] ,
	ankle => [qw(ankle ankles)] ,
	foot => [qw(foot feet)] ,
	toe => [qw(toe toes)] ,
	eye => [qw(eye eyes vision)] ,
	ear => [qw(ear ears eardrum eardrums cochlea), 'tympanic membrane', 'middle ear', 'inner ear', 'eustachian tube', 'semicircular canals'] ,
	back => ['back'] ,
);

my %HEALTH_ZONE_BOTH_TARGETS = (
	hip => [qw(hip_left hip_right)] ,
	shoulder => [qw(shoulder_left shoulder_right)] ,
	arm => [qw(upper_arm_left upper_arm_right forearm_left forearm_right)] ,
	upper_arm => [qw(upper_arm_left upper_arm_right)] ,
	forearm => [qw(forearm_left forearm_right)] ,
	elbow => [qw(elbow_left elbow_right)] ,
	wrist => [qw(wrist_left wrist_right)] ,
	hand => [qw(hand_left hand_right)] ,
	finger => [qw(finger_left finger_right)] ,
	thigh => [qw(thigh_left thigh_right)] ,
	knee => [qw(knee_left knee_right)] ,
	shin => [qw(shin_left shin_right)] ,
	ankle => [qw(ankle_left ankle_right)] ,
	foot => [qw(foot_left foot_right)] ,
	toe => [qw(toe_left toe_right)] ,
	eye => [qw(eye_left eye_right)] ,
	ear => [qw(ear_left ear_right)] ,
	back => [qw(upper_back lower_back)] ,
);

# A kind names a place without a separate body word: a headache is at the head,
# a sore throat at the throat, and the emotional kinds at the mind. The body
# map needs a zone to glow, so the lookup adds the default when the words name
# none.
my %HEALTH_KIND_DEFAULT_ZONE = (
	headache => 'head',
	sore_throat => 'throat',
	fatigue => 'mind',
	anxiety => 'mind',
	low_mood => 'mind',
	joy => 'mind',
);

# The same for an emotion that names a place: blurred vision is at the eyes.
my %HEALTH_EMOTION_DEFAULT_ZONES = (
	blurred_vision => [qw(eye_left eye_right)],
);
my @HEALTH_KIND_WORDS = (
	[ headache    => ['headache', 'migraine'] ],
	[ sore_throat => ['sore throat', 'throat pain', 'scratchy throat'] ],
	[ cold        => ['cold', 'sniffles', 'runny nose', 'congestion'] ],
	[ flu         => ['flu', 'influenza'] ],
	[ fever       => ['fever', 'temperature', 'chills'] ],
	[ swelling    => [qw(swelling swollen puffy puffiness edema)] ],
	[ numbness    => ['numbness', 'numb', 'tingling', 'pins and needles'] ],
	[ stiffness   => [qw(stiffness stiff tight tightness)] ],
	[ fatigue     => ['fatigue', 'tired', 'exhausted', 'exhaustion', 'worn out', 'no energy', 'drained'] ],
	[ anxiety     => ['anxiety', 'anxious', 'nervous', 'panic', 'panic attack', 'worried', 'stress', 'stressed'] ],
	[ low_mood    => ['low mood', 'depressed', 'depression', 'sad', 'down', 'discouraged', 'hopeless', 'unhappy'] ],
	[ joy         => ['joy', 'happy', 'happiness', 'excited', 'ecstatic', 'giddy', 'elated'] ],
	[ pain        => [qw(pain painful ache aching sore hurt hurts hurting throbbing cramp cramps)] ],
	[ itch        => [qw(itch itchy itching scratchy)] ],
	[ rash        => [qw(rash rashes rashing rashy eczema dermatitis hives welts blister acne redness inflamed)] ],
	[ lesion      => [qw(lesion mole lump bump wart bruise cut graze wound bleeding)] ],
	[ weakness    => [qw(weak weakness wobbly dizzy lightheaded vertigo tremor trembling)] ],
	[ sensory     => ['sensory', 'ringing', 'tinnitus', 'popping', 'blocked', 'muffled', 'blurry', 'blurred', 'numb taste', 'cant taste', 'can\'t taste', 'lost taste', 'cant smell', 'can\'t smell', 'light hurts'] ],
	[ sick        => [qw(nausea nauseous queasy vomit vomiting diarrhea constipation bloated heartburn reflux)] ],
	[ breath      => ['breath', 'breathless', 'short of breath', 'wheeze', 'wheezing', 'cough', 'coughing', 'chest tightness'] ],
	[ heart       => ['heart', 'palpitations', 'heart racing', 'racing heart', 'skipped beat'] ],
);

# Lowercase, every run of non-letters and non-digits to one space, padded so a
# phrase match is a whole-word match.
my $normal = sub {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[^\p{L}\p{N}]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return ' ' . $s . ' ';
};

my $matches = sub {
	my ($haystack, $phrases) = @_;
	foreach my $phrase ( @{ ref $phrases eq 'ARRAY' ? $phrases : [] } ) {
		my $p = $normal->($phrase);
		next unless length($p) > 2;
		return 1 if index($haystack, $p) >= 0;
	}
	return 0;
};

# The longest matching phrase, in words. A specific phrase beats a generic
# word: "overwhelmed with happiness" is bright, not merely overwhelmed, and
# "sore throat" is a sore throat before it is pain.
my $best = sub {
	my ($haystack, $phrases) = @_;
	my $best = 0;
	foreach my $phrase ( @{ ref $phrases eq 'ARRAY' ? $phrases : [] } ) {
		my $p = $normal->($phrase);
		next unless length($p) > 2;
		next unless index($haystack, $p) >= 0;
		my $words = ($p =~ tr/ //) - 1;
		$best = $words if $words > $best;
	}
	return $best;
};

# Keep only the terms whose match is the most specific in that list.
my $most_specific = sub {
	my ($rows) = @_;
	return [] unless @{$rows};
	my $top = 0;
	foreach my $row ( @{$rows} ) { $top = $row->[1] if $row->[1] > $top; }
	return [ map { $_->[0] } grep { $_->[1] == $top } @{$rows} ];
};

# A weather for a word or slug, from the static aliases. Empty when no word is
# known; the caller then takes a neutral default.
sub health_mood_for_words {
	my ($text) = @_;
	my $hay = $normal->($text);
	return '' unless length($hay) > 2;
	foreach my $emotion (@HEALTH_EMOTIONS) {
		return $emotion->{'weather'} if $matches->($hay, [ $emotion->{'label'}, @{ $emotion->{'aliases'} || [] } ]);
	}
	return '';
}

# The static emotions, plus every feeling the house has filed as pos=feel.
# A manually added feeling gets the same shape as a canonical one; its weather
# comes from the static words, or the neutral calm when nothing is known.
sub health_emotions {
	my @out = map { { %{$_}, aliases => [ @{ $_->{'aliases'} || [] } ], static => 1 } } @HEALTH_EMOTIONS;
	my %seen = map { $_->{'id'} => 1 } @out;
	my $rows = eval {
		&subs::db_query("select distinct app from settings where setting='pos' and value='feel'")->hashes;
	} || [];
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'} // '';
		next unless defined $app && $app =~ /^[a-z0-9_]{1,60}$/ && !$seen{$app}++;
		my $weather = health_mood_for_words($app) || 'calm';
		push @out, {
			id => $app,
			label => &subs::format_name($app),
			weather => $weather,
			polarity => $HEALTH_WEATHER_POLARITY{$weather} // 50,
			aliases => [ $app =~ s/_/ /gr ],
			dynamic => 1,
		};
	}
	return \@out;
}

# The zone and kind terms, read from Domain::Feel's closed lists.
sub health_zone_terms {
	my $zones = eval { &subs::health_zone_names() } || {};
	my @out;
	foreach my $zone ( sort keys %{$zones} ) {
		my @aliases = @{ $HEALTH_ZONE_WORDS{$zone} || [] };
		# A side-less word is added to its paired zones.
		foreach my $key ( sort keys %HEALTH_ZONE_BOTH ) {
			next unless grep { $_ eq $zone } @{ $HEALTH_ZONE_BOTH_TARGETS{$key} || [] };
			push @aliases, @{ $HEALTH_ZONE_BOTH{$key} };
		}
		my %seen;
		@aliases = grep { defined && length && !$seen{$_}++ } @aliases;
		push @out, {
			id => $zone, kind_of => 'zone', zone => $zone,
			label => &subs::format_name($zone), aliases => \@aliases,
		};
	}
	return \@out;
}

sub health_kind_terms {
	my $kinds = eval { &subs::health_kind_names() } || {};
	my %words = map { $_->[0] => 1 } @HEALTH_KIND_WORDS;
	my @out;
	foreach my $row ( @HEALTH_KIND_WORDS ) {
		my ($kind, $aliases) = @{$row};
		next unless $kinds->{$kind};
		push @out, {
			id => $kind, kind_of => 'kind', kind => $kind,
			label => &subs::format_name($kind), aliases => [ @{$aliases} ],
		};
	}
	# An unknown kind still gets its own words if it has none above.
	foreach my $kind ( sort keys %{$kinds} ) {
		next if $words{$kind};
		push @out, {
			id => $kind, kind_of => 'kind', kind => $kind,
			label => &subs::format_name($kind), aliases => [ $kind =~ s/_/ /gr ],
		};
	}
	return \@out;
}

sub health_vocabulary_terms {
	my @terms = ( @{ health_zone_terms() }, @{ health_kind_terms() } );
	foreach my $emotion ( @{ health_emotions() } ) {
		push @terms, {
			id => $emotion->{'id'}, kind_of => 'emotion', emotion => $emotion->{'id'},
			label => $emotion->{'label'}, aliases => $emotion->{'aliases'},
			weather => $emotion->{'weather'}, polarity => $emotion->{'polarity'},
			subtype => 'emotional',
		};
	}
	return \@terms;
}

# The terms the words name. Emotions, kinds and zones are separate lists so a
# caller can read the emotion and the body reading from one pass. A side word
# narrows a paired zone; a "low back" is not a low mood.
# ---- the symptom shelf's read side -----------------------------------------

# A custom phrase promoted after three uses lives in settings, not in the
# static table. The memo is short so a promotion made in another worker shows
# up on the next page without a restart; HealthSymptom calls the refresh after
# its own write.
my $PROMOTED_CACHE;
my $PROMOTED_AT = 0;

sub health_symptom_catalog_refresh {
	$PROMOTED_CACHE = undef;
	$PROMOTED_AT = 0;
	return 1;
}

sub health_symptom_promoted_list {
	my $now = time;
	return $PROMOTED_CACHE if $PROMOTED_CACHE && $now - $PROMOTED_AT < 5;
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'custom_symptoms' }) };
	my $list = (defined $raw && !ref $raw && length $raw) ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	my @out = grep {
		ref $_ eq 'HASH'
			&& ($_->{'id'} // '') =~ /^custom_[a-z0-9_]{1,40}$/
			&& length($_->{'key'} // $_->{'label'} // '')
	} @{$list};
	$PROMOTED_CACHE = \@out;
	$PROMOTED_AT = $now;
	return $PROMOTED_CACHE;
}

# A cheap change marker for the controller's per-part cache: a new promotion or
# a new use of an existing one changes the count or the last timestamp.
sub health_symptom_catalog_stamp {
	my $list = health_symptom_promoted_list();
	my $last = 0;
	foreach my $row ( @{$list} ) {
		$last = $row->{'last'} if defined $row->{'last'} && $row->{'last'} =~ /^\d+$/ && $row->{'last'} > $last;
	}
	return scalar(@{$list}) . ':' . $last;
}

sub health_symptom_promoted_id {
	my ($text) = @_;
	return '' if !defined $text || ref $text;
	my $s = lc "$text";
	$s =~ s/[\x00-\x1f\x7f]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return '' unless length $s;
	foreach my $row ( @{ health_symptom_promoted_list() } ) {
		my $key = $row->{'key'} // '';
		my $label = $row->{'label'} // '';
		return $row->{'id'} if $key eq $s || lc($label) eq $s;
	}
	return '';
}

sub health_symptom_terms {
	my @out;
	foreach my $row (@HEALTH_SYMPTOMS) {
		push @out, {
			id => $row->{'id'}, kind_of => 'symptom', symptom => $row->{'id'},
			label => $row->{'label'}, kind => $row->{'kind'},
			aliases => [ @{ $row->{'aliases'} || [] } ],
			($row->{'care'} ? (care => $row->{'care'}) : ()),
		};
	}
	foreach my $row ( @{ health_symptom_promoted_list() } ) {
		next unless ref $row eq 'HASH';
		my $id = $row->{'id'} // '';
		next if $HEALTH_SYMPTOM{$id};
		push @out, {
			id => $id, kind_of => 'symptom', symptom => $id,
			label => ($row->{'label'} // $row->{'key'} // $id),
			kind => ($row->{'kind'} // 'pain'),
			aliases => [ $row->{'key'} // '', $row->{'label'} // '' ],
			promoted => 1,
		};
	}
	return \@out;
}

sub health_symptom_meta {
	my ($id) = @_;
	return undef unless defined $id && !ref $id && length $id;
	return $HEALTH_SYMPTOM{$id} if $HEALTH_SYMPTOM{$id};
	foreach my $row ( @{ health_symptom_promoted_list() } ) {
		return {
			id => $row->{'id'}, label => ($row->{'label'} // $row->{'key'} // $row->{'id'}),
			kind => ($row->{'kind'} // 'pain'), aliases => [ $row->{'key'} // '' ],
			promoted => 1,
		} if ($row->{'id'} // '') eq $id;
	}
	return undef;
}

# The shelf one part offers: the close-up's own descriptors first, then the
# zone's, then the general ones. Deduped, in that order, and never empty.
sub health_symptom_candidates {
	my ($zone, $part) = @_;
	$zone = '' if !defined $zone || ref $zone;
	$part = '' if !defined $part || ref $part;
	my (@ids, %seen);
	my $add = sub {
		foreach my $id ( @{ $_[0] || [] } ) {
			next unless $HEALTH_SYMPTOM{$id} && !$seen{$id}++;
			push @ids, $id;
		}
	};
	$add->($HEALTH_SYMPTOM_PART{$part}) if length $part;
	$add->($HEALTH_SYMPTOM_ZONE{$zone}) if length $zone;
	$add->(\@HEALTH_SYMPTOM_GENERAL);
	my @out;
	my %out_seen;
	# Promoted descriptors lead: they are the person's own words and should be
	# the first thing they see on the part they used them for.
	foreach my $row ( @{ health_symptom_promoted_list() } ) {
		next unless ref $row eq 'HASH';
		my $id = $row->{'id'} // '';
		next unless length $id && !$out_seen{$id}++;
		my $zones = ref $row->{'zones'} eq 'HASH' ? $row->{'zones'} : {};
		my $parts = ref $row->{'parts'} eq 'HASH' ? $row->{'parts'} : {};
		my $match = $row->{'any'}
			|| (length $zone && $zones->{$zone})
			|| (length $part && $parts->{$part});
		next unless $match;
		push @out, {
			id => $id, label => ($row->{'label'} // $row->{'key'} // $id),
			kind => ($row->{'kind'} // 'pain'), promoted => 1,
		};
	}
	foreach my $id (@ids) {
		next if $out_seen{$id}++;
		my $row = $HEALTH_SYMPTOM{$id};
		push @out, {
			id => $id, label => $row->{'label'}, kind => $row->{'kind'},
			($row->{'care'} ? (care => $row->{'care'}) : ()),
		};
	}
	return \@out;
}

# The symptom the words name, most specific first. A phrase beats a word:
# "can't taste" is taste loss before it is a sore tongue.
sub health_symptom_lookup {
	my ($text) = @_;
	my $hay = $normal->($text);
	return [] unless length $hay > 2;
	my @rows;
	foreach my $term ( @{ health_symptom_terms() } ) {
		my $score = $best->($hay, [ $term->{'label'}, @{ $term->{'aliases'} || [] } ]);
		next unless $score;
		push @rows, [ $term, $score ];
	}
	# The prompt names every descriptor the words carry; the resolver takes the
	# first, so the longest phrase is first ("can't taste" before "sore").
	return [ map { $_->[0] } sort { $b->[1] <=> $a->[1] || $a->[0]{'id'} cmp $b->[0]{'id'} } @rows ];
}

# The modifiers a sentence carries. Deterministic and bounded: the model still
# does the hard reading, but the everyday shapes ("about 20 minutes ago", "it's
# better now", "every couple of minutes", "I should get it checked") read the
# same way in the window, the Guide and the voice.
sub health_symptom_modifiers {
	my ($text) = @_;
	my $lc = lc(defined $text ? "$text" : '');
	my %out;
	$out{'evidence'} = 'sign'
		if $lc =~ /\b(?:i can see|can see|visible|it looks like|there(?:'s| is) a|there are|i noticed|showed up|appeared)\b/;
	$out{'evidence'} = 'worry'
		if $lc =~ /\b(?:i think i (?:might )?have|i'?m worried|worried about|i'?m concerned|concerned about|i suspect|maybe i have|should get (?:it|this|that) checked|should get checked|get (?:it|this|that) checked|check (?:it|this|that) out|see a doctor|ask (?:a|the) doctor)\b/;
	$out{'evidence'} = 'sensation'
		if !defined $out{'evidence'}
		&& $lc =~ /\b(?:feels?|feeling|sensation|stings?|stinging|aches?|aching|hurts?|hurting|itch(?:es|y|ing)?|numb|tingl(?:e|ing)|burn(?:s|ing)?|pop(?:s|ping)?|ring(?:s|ing)?)\b/;
	$out{'evidence'} = 'unknown'
		if !defined $out{'evidence'} && $lc =~ /\b(?:not sure|unsure|dunno|don'?t know)\b/;
	$out{'certainty'} = 'hedged'
		if $lc =~ /\b(?:i think|maybe|probably|might|may have|perhaps|possibly|not sure|unsure)\b/;
	$out{'certainty'} = 'stated'
		if !defined $out{'certainty'} && $lc =~ /\b(?:definitely|for sure|certain|sure|i have|there is|there'?s)\b/;

	$out{'pattern'} = 'intermittent'
		if $lc =~ /\b(?:comes? and goes?|on and off|off and on|every (?:couple|couple of|few|so often|now and then)|\bintermittent\b|\bsometimes\b|\boccasionally\b|now and then|every \d+ (?:minutes?|hours?)|off and on)\b/;
	$out{'pattern'} = 'constant'
		if $lc =~ /\b(?:all the time|constant(?:ly)?|always|non-?stop|never goes away|persistent)\b/;
	$out{'pattern'} = 'once'
		if !defined $out{'pattern'} && $lc =~ /\b(?:once|one time|a single time|happened once)\b/;

	$out{'onset'} = 'now'
		if $lc =~ /\b(?:just now|right now|a (?:few )?(?:seconds?|minutes?) ago|\d+ minutes? ago|this minute)\b/;
	$out{'onset'} = 'today'
		if !defined $out{'onset'} && $lc =~ /\b(?:today|this morning|this afternoon|this evening|earlier today)\b/;
	$out{'onset'} = 'days'
		if !defined $out{'onset'} && $lc =~ /\b(?:yesterday|last night|a (?:couple of|couple|few) days?|\d+ days? ago|since (?:monday|tuesday|wednesday|thursday|friday|saturday|sunday))\b/;
	$out{'onset'} = 'weeks'
		if !defined $out{'onset'} && $lc =~ /\b(?:weeks?|a few weeks|\d+ weeks? ago|last month)\b/;
	$out{'onset'} = 'longer'
		if !defined $out{'onset'} && $lc =~ /\b(?:months?|years?|for a long time|as long as i can remember|ages)\b/;

	$out{'trend'} = 'worse'
		if $lc =~ /\b(?:worse|getting worse|worsening|flared up|flare[- ]?up)\b/;
	$out{'trend'} = 'better'
		if $lc =~ /\b(?:better|improving|improved|easing|eased|calming down|settling|less (?:sore|painful|itchy|swollen)|not (?:as|so) bad)\b/;
	$out{'trend'} = 'cleared'
		if $lc =~ /\b(?:gone|cleared up|cleared|went away|no longer|back to normal|resolved|symptom[- ]free)\b/;
	$out{'trend'} = 'same'
		if !defined $out{'trend'} && $lc =~ /\b(?:about the same|same as before|no change|unchanged|still there|still (?:sore|itchy|hurting))\b/;

	$out{'care'} = 'urgent'
		if $lc =~ /\b(?:urgent|emergency|right away|can'?t wait|severe|unbearable|worst ever)\b/;
	$out{'care'} = 'check'
		if !defined $out{'care'}
		&& $lc =~ /\b(?:get (?:it|this|that) checked(?: out)?|get checked(?: out)?|should get checked(?: out)?|check (?:it|this|that) out|see (?:a|the) doctor|ask (?:a|the) doctor|should be looked at|worth checking)\b/;

	if ($lc =~ /\b(?:better|improving|improved|eased|easing)\b/
		&& $lc =~ /\b(?:cream|ointment|lotion|medication|medicine|pill|tablet|ibuprofen|paracetamol|acetaminophen|antihistamine|antibiotic|steroid|ice|heat|rest)\b/) {
		$out{'treatment_response'} = 'better';
	}
	if ($lc =~ /\b(?:put on|applied|used|took|started|tried|rubbed on)\s+([a-z0-9][a-z0-9 '\-]{1,60})/) {
		my $t = $1;
		$t =~ s/\s+(?:yesterday|today|last night|this morning|and|but)\b.*$//;
		$t =~ s/^\s+|\s+$//g;
		$out{'treatment'} = $t if length $t;
	}
	$out{'treatment_response'} = 'worse'
		if $lc =~ /\b(?:made it worse|getting worse after)\b/;
	return \%out;
}

# The moment the words say a symptom began. The parse already keeps the coarse
# onset bucket; this reads the actual time so a feeling is filed when it
# happened, not when the sentence was typed. The shapes are the everyday ones a
# person uses: a clock time ("around 10am"), a day part ("this morning", "last
# night"), a day ("yesterday"), a weekday ("since Monday"), a span ("for three
# days", "20 minutes ago") and the vague bucket words ("a few days", "weeks").
# A phrase with a clock time wins, because it is the most precise; a day part
# beats a span, and a span beats a bucket. Returns { at => epoch_ms, text => the
# words it read } or undef. Never a future moment: a bare clock time already
# past today is today, otherwise it is the day before.
sub health_symptom_onset_moment {
	my ($text, $now) = @_;
	$now = &rightNow() unless defined $now && !ref $now && $now =~ /^\d{10,16}$/;
	$now = 0 + ($now || 0);
	return undef unless $now > 0;
	my $t = lc(defined $text ? "$text" : '');
	$t =~ s/['\x{2019}]//g;
	$t =~ s/\s+/ /g;
	return undef unless length $t;

	# The words name a clock the person reads, not the server's. Adopt the
	# house's zone for the arithmetic and put the worker's own zone back after,
	# so "10am" is ten where the person is even on a UTC box.
	my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my $compute = sub {

	my @n = localtime(int($now / 1000));
	my $at_day = sub {
		my ($hour, $min, $sec, $off) = @_;
		$off ||= 0;
		my $e = eval { POSIX::mktime($sec || 0, $min || 0, $hour || 0, $n[3] + $off, $n[4], $n[5]) };
		return defined $e ? $e * 1000 : undef;
	};
	my $yesterday = $t =~ /\b(?:yesterday|last night)\b/ ? 1 : 0;
	my $today = $t =~ /\b(?:today|tonight|this morning|this afternoon|this evening|earlier today)\b/ ? 1 : 0;

	# A clock time: "around 10am", "at 6:30 pm", "since 14:00". The day word
	# beside it decides the day; a bare time is the most recent occurrence.
	if ($t =~ /\b(?:at|around|about|by|since|from)\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b/
		|| $t =~ /\b(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b/
		|| $t =~ /\b(?:at|around|about|by|since|from)\s+(\d{1,2}):(\d{2})\b/) {
		my ($hour, $min, $ap) = ($1 + 0, ($2 // 0) + 0, $3);
		$hour += 12 if defined $ap && $ap eq 'pm' && $hour < 12;
		$hour = 0 if defined $ap && $ap eq 'am' && $hour == 12;
		if ($hour <= 23 && $min <= 59) {
			my $at = $at_day->($hour, $min, 0, $yesterday ? -1 : 0);
			if (defined $at) {
				if ($at > $now) { $at = $today ? $now : $at_day->($hour, $min, 0, $yesterday ? -2 : -1); }
				return { at => $at, text => $& } if defined $at && $at > 0;
			}
		}
	}

	# A day part without a clock time. "Earlier today" is a few hours back, not
	# the moment the words were typed, and never before midnight.
	if ($t =~ /\b(?:just now|right now|this minute)\b/) {
		return { at => $now, text => $& };
	}
	if ($t =~ /\bearlier today\b/) {
		my $midnight = $at_day->(0, 0, 0, 0);
		my $at = $now - 4 * 60 * 60 * 1000;
		$at = $midnight if defined $midnight && $at < $midnight;
		return { at => $at, text => 'earlier today' };
	}
	my %part = (
		'this morning' => [ 8, 0 ], 'this afternoon' => [ 13, 0 ],
		'this evening' => [ 18, 0 ], 'tonight' => [ 20, 0 ],
		'last night' => [ 22, 0 ],
	);
	foreach my $phrase ( sort { length($b) <=> length($a) } keys %part ) {
		next unless index($t, $phrase) >= 0;
		my ($hour, $min) = @{ $part{$phrase} };
		my $at = $at_day->($hour, $min, 0, $phrase eq 'last night' ? -1 : 0);
		next unless defined $at;
		$at = $now if $phrase ne 'last night' && $at > $now;
		return { at => $at, text => $phrase };
	}
	if ($t =~ /\byesterday\b/) {
		my $at = $at_day->($n[2], $n[1], 0, -1);
		return { at => $at, text => 'yesterday' } if defined $at;
	}
	if ($t =~ /\btoday\b/) {
		return { at => $now, text => 'today' };
	}

	# A weekday named after since/on/from/last: the most recent one, at nine in
	# the morning, because the words name a day rather than an hour.
	my %dow = (sunday => 0, monday => 1, tuesday => 2, wednesday => 3,
		thursday => 4, friday => 5, saturday => 6);
	if ($t =~ /\b(?:since|on|from|last|this)\s+(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b/) {
		my $word = $1;
		my $back = ($n[6] - $dow{$word}) % 7;
		$back += 7 if $back < 0;
		$back = 7 if $back == 0 && $t =~ /\blast\s+\Q$word\E\b/;
		my $e = eval { POSIX::mktime(0, 0, 9, $n[3] - $back, $n[4], $n[5]) };
		if (defined $e) {
			my $at = $e * 1000;
			$at = $now if $at > $now;
			return { at => $at, text => $word };
		}
	}

	# A span: "3 days ago", "for twenty minutes", "over the last two weeks".
	my $count = qr/(?:\d+|a|an|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty|thirty|a few|a couple of|a couple|couple of)/;
	my $units = qr/(seconds?|secs?|minutes?|mins?|hours?|hrs?|days?|weeks?|months?|years?)/;
	my ($span_count, $span_unit, $span_text);
	if ($t =~ /\b(?:for|since|over\s+the\s+(?:last|past)|in\s+the\s+(?:last|past))\s+(?:the\s+)?(?:last|past)?\s*($count)\s+($units)\b/) {
		($span_count, $span_unit, $span_text) = ($1, $2, $&);
	}
	elsif ($t =~ /\b($count)\s+($units)\s+(?:ago|before)\b/) {
		($span_count, $span_unit, $span_text) = ($1, $2, $&);
	}
	if (defined $span_count) {
		my $ms = &_health_span_ms($span_count, $span_unit);
		return { at => $now - $ms, text => $span_text } if defined $ms && $ms > 0;
	}

	# The vague bucket words, anchored at the start of the bucket. These are the
	# same words the coarse onset reader knows, so a "few weeks" story still
	# lands weeks back rather than at the moment it was typed.
	my %bucket = (
		'a couple of days' => 2, 'a couple days' => 2, 'couple of days' => 2,
		'a few days' => 3, 'few days' => 3, 'days' => 3,
		'a few weeks' => 21, 'few weeks' => 21, 'weeks' => 14,
		'last month' => 30, 'months' => 90,
		'years' => 730, 'a long time' => 365, 'ages' => 365,
	);
	foreach my $phrase ( sort { length($b) <=> length($a) } keys %bucket ) {
		next unless $t =~ /\b\Q$phrase\E\b/;
		my $ms = $bucket{$phrase} * 24 * 60 * 60 * 1000;
		return { at => $now - $ms, text => $phrase };
	}
	return undef;

	};
	my $out = eval { $compute->() };
	$restore->() if ref $restore eq 'CODE';
	return $out;
}

# A number word and a unit as milliseconds, capped at five years so a stray
# "for a hundred years" cannot file the row in another century.
sub _health_span_ms {
	my ($count, $unit) = @_;
	$count = lc(defined $count ? "$count" : '');
	$unit = lc(defined $unit ? "$unit" : '');
	my %word = (
		a => 1, an => 1, one => 1, two => 2, three => 3, four => 4, five => 5,
		six => 6, seven => 7, eight => 8, nine => 9, ten => 10, eleven => 11,
		twelve => 12, fifteen => 15, twenty => 20, thirty => 30,
		'a few' => 3, 'a couple of' => 2, 'a couple' => 2, 'couple of' => 2,
	);
	my $n = $count =~ /^\d+$/ ? $count + 0 : ($word{$count} // 0);
	return undef unless $n > 0;
	my $unit_ms = $unit =~ /^sec/ ? 1000
		: $unit =~ /^min/ ? 60 * 1000
		: $unit =~ /^h/ ? 60 * 60 * 1000
		: $unit =~ /^d/ ? 24 * 60 * 60 * 1000
		: $unit =~ /^w/ ? 7 * 24 * 60 * 60 * 1000
		: $unit =~ /^mo/ ? 30 * 24 * 60 * 60 * 1000
		: $unit =~ /^y/ ? 365 * 24 * 60 * 60 * 1000
		: 0;
	return undef unless $unit_ms;
	my $ms = $n * $unit_ms;
	my $max = 5 * 365 * 24 * 60 * 60 * 1000;
	$ms = $max if $ms > $max;
	return $ms;
}

# The length the words give a symptom ("for 20 minutes", "lasted about two
# hours"). Only the shapes with an explicit length word count; a bare "20" is
# not a length. Returns { ms => milliseconds, text => the words } or undef.
sub health_symptom_duration {
	my ($text) = @_;
	my $t = lc(defined $text ? "$text" : '');
	$t =~ s/['\x{2019}]//g;
	$t =~ s/\s+/ /g;
	my $count = qr/(?:\d+|a|an|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty|thirty|a few|a couple of|a couple|couple of)/;
	my $units = qr/(seconds?|secs?|minutes?|mins?|hours?|hrs?|days?|weeks?)/;
	return undef unless $t =~ /\b(?:for|lasting|lasted|duration\s+of)\s+(?:about\s+|around\s+|roughly\s+)?(?:the\s+)?(?:last|past)?\s*($count)\s+($units)\b/;
	my ($n, $unit, $words) = ($1, $2, $&);
	my $ms = &_health_span_ms($n, $unit);
	return undef unless defined $ms && $ms > 0;
	return { ms => $ms, text => $words };
}

# The evidence/pattern/onset/trend/care words a window or a model may use. The
# caller passes one of these ids; anything else is dropped.
sub health_symptom_vocab {
	return {
		evidence => [ map { { id => $_, label => $HEALTH_EVIDENCE{$_} } } sort keys %HEALTH_EVIDENCE ],
		pattern  => [ map { { id => $_, label => $HEALTH_PATTERN{$_} } } sort keys %HEALTH_PATTERN ],
		onset    => [ map { { id => $_, label => $HEALTH_ONSET{$_} } } sort keys %HEALTH_ONSET ],
		trend    => [ map { { id => $_, label => $HEALTH_TREND{$_} } } sort keys %HEALTH_TREND ],
		certainty => [ map { { id => $_, label => $HEALTH_CERTAINTY{$_} } } sort keys %HEALTH_CERTAINTY ],
		care     => [ map { { id => $_, label => $HEALTH_CARE{$_} } } sort keys %HEALTH_CARE ],
		treatment_response => [ map { { id => $_, label => $HEALTH_TREATMENT_RESPONSE{$_} } } sort keys %HEALTH_TREATMENT_RESPONSE ],
	};
}

# A symptom that names its own place when the sentence does not. Kept separate
# from the kind defaults so "I can't taste anything" lands on the tongue, not
# on the whole face.
my %HEALTH_SYMPTOM_DEFAULT_ZONE = (
	headache => 'head', sore_throat => 'throat', hoarse => 'throat',
	swollen_glands => 'neck', lump_feeling => 'throat',
	difficulty_swallowing => 'throat',
	nausea => 'stomach', vomit => 'stomach', diarrhea => 'abdomen',
	constipation => 'abdomen', heartburn => 'stomach', full => 'stomach',
	cough => 'chest', breathless => 'chest', wheeze => 'chest',
	tightness => 'chest', palpitations => 'chest',
	taste_loss => 'face', smell_loss => 'face',
	sinus_pressure => 'face', facial_pain => 'face',
);
my %HEALTH_SYMPTOM_DEFAULT_PART = (
	taste_loss => 'tongue', smell_loss => 'nostril',
	swollen_glands => 'lymph_node',
);
# A close-up word in the sentence names the finer part beside its zone.
my %HEALTH_PART_WORDS = (
	tongue => 'tongue', mouth => 'mouth', gums => 'gums', tooth => 'tooth',
	teeth => 'tooth', uvula => 'uvula', palate => 'palate', lip => 'lip',
	lips => 'lip', nostril => 'nostril', nostrils => 'nostril', septum => 'septum',
	eyelid => 'eyelid', eyelids => 'eyelid', iris => 'iris', pupil => 'pupil',
	knuckle => 'knuckle', knuckles => 'knuckle', fingertip => 'fingertip',
	fingertips => 'fingertip', fingernail => 'fingernail', fingernails => 'fingernail',
	palm => 'palm', palms => 'palm', heel => 'heel', heels => 'heel',
	arch => 'arch', sole => 'sole', soles => 'sole', toenail => 'toenail',
	toenails => 'toenail', epidermis => 'epidermis', dermis => 'dermis',
	subcutis => 'subcutis', subcutaneous => 'subcutis',
	'subcutaneous tissue' => 'subcutis', hypodermis => 'subcutis',
	'hair follicle' => 'hair_follicle', follicle => 'hair_follicle',
	'hair follicles' => 'hair_follicle',
	'sweat gland' => 'sweat_gland', 'sweat glands' => 'sweat_gland',
	'sebaceous gland' => 'sebaceous_gland', 'sebaceous glands' => 'sebaceous_gland',
	'oil gland' => 'sebaceous_gland', 'oil glands' => 'sebaceous_gland',
	'nerve ending' => 'nerve_ending', 'nerve endings' => 'nerve_ending',
	'skin surface' => 'epidermis', nail => 'nail',
	spine => 'spine', sacrum => 'sacrum',
	tailbone => 'tailbone', appendix => 'appendix', kidney => 'kidney',
	kidneys => 'kidney', 'left kidney' => 'kidney_left', 'right kidney' => 'kidney_right',
	ureter => 'ureter', ureters => 'ureter', 'left ureter' => 'ureter_left', 'right ureter' => 'ureter_right',
	bladder => 'bladder', urethra => 'urethra', lung => 'lung', lungs => 'lung',
	vulva => 'vulva', vagina => 'vagina', labia => 'labia',
	clitoris => 'clitoris', penis => 'penis', glans => 'glans',
	scrotum => 'scrotum', perineum => 'perineum', pubic => 'pubic_area',
	'vaginal opening' => 'vaginal_opening',
	uterus => 'uterus', womb => 'uterus', cervix => 'cervix',
	prostate => 'prostate',
	# lymphatic and immune system
	tonsil => 'tonsil', tonsils => 'tonsil', tonsillitis => 'tonsil',
	adenoid => 'adenoid', adenoids => 'adenoid',
	'lymph node' => 'lymph_node', 'lymph nodes' => 'lymph_node',
	'lymph gland' => 'lymph_node', 'lymph glands' => 'lymph_node',
	gland => 'lymph_node', glands => 'lymph_node',
	'swollen gland' => 'lymph_node', 'swollen glands' => 'lymph_node',
	'cervical node' => 'cervical_node', 'cervical nodes' => 'cervical_node',
	'axillary node' => 'axillary_node', 'axillary nodes' => 'axillary_node',
	'armpit gland' => 'axillary_node', 'armpit glands' => 'axillary_node',
	'inguinal node' => 'inguinal_node', 'inguinal nodes' => 'inguinal_node',
	'groin gland' => 'inguinal_node', 'groin glands' => 'inguinal_node',
	thymus => 'thymus', spleen => 'spleen',
	# heart and circulation
	heart => 'heart', aorta => 'aorta',
	'heart valve' => 'heart_valve', 'heart valves' => 'heart_valve',
	'aortic valve' => 'aortic_valve', 'mitral valve' => 'mitral_valve',
	'pulmonary valve' => 'pulmonary_valve', 'tricuspid valve' => 'tricuspid_valve',
	tricuspid => 'tricuspid_valve',
	coronary => 'coronary_artery', 'coronary artery' => 'coronary_artery',
	'coronary arteries' => 'coronary_artery',
	'left coronary' => 'left_coronary', 'left coronary artery' => 'left_coronary',
	lad => 'left_coronary', 'left anterior descending' => 'left_coronary',
	'right coronary' => 'right_coronary', 'right coronary artery' => 'right_coronary',
	'vena cava' => 'vena_cava', 'venae cavae' => 'vena_cava',
	'superior vena cava' => 'superior_vena_cava',
	'inferior vena cava' => 'inferior_vena_cava',
	'pulmonary artery' => 'pulmonary_artery',
	'pulmonary vein' => 'pulmonary_veins', 'pulmonary veins' => 'pulmonary_veins',
	pericardium => 'pericardium',
	thyroid => 'thyroid', 'thyroid gland' => 'thyroid',
	adrenal => 'adrenal', adrenals => 'adrenal',
	'adrenal gland' => 'adrenal', 'adrenal glands' => 'adrenal',
	hypothalamus => 'hypothalamus',
	pineal => 'pineal', 'pineal gland' => 'pineal',
	pituitary => 'pituitary', 'pituitary gland' => 'pituitary',
	# sinuses and inner ear
	sinus => 'sinus', sinuses => 'sinus',
	'frontal sinus' => 'frontal_sinus', 'frontal sinuses' => 'frontal_sinus',
	'maxillary sinus' => 'maxillary_sinus', 'maxillary sinuses' => 'maxillary_sinus',
	'left maxillary sinus' => 'maxillary_sinus_left', 'right maxillary sinus' => 'maxillary_sinus_right',
	ethmoid => 'ethmoid_sinus', 'ethmoid sinus' => 'ethmoid_sinus', 'ethmoid sinuses' => 'ethmoid_sinus',
	'left ethmoid' => 'ethmoid_left', 'right ethmoid' => 'ethmoid_right',
	'left ethmoid sinus' => 'ethmoid_left', 'right ethmoid sinus' => 'ethmoid_right',
	sphenoid => 'sphenoid_sinus', 'sphenoid sinus' => 'sphenoid_sinus',
	eardrum => 'eardrum', eardrums => 'eardrum', 'tympanic membrane' => 'eardrum',
	'middle ear' => 'middle_ear', ossicle => 'ossicles', ossicles => 'ossicles',
	eustachian => 'eustachian_tube', 'eustachian tube' => 'eustachian_tube', 'eustachian tubes' => 'eustachian_tube',
	cochlea => 'cochlea',
	'semicircular canal' => 'semicircular_canals', 'semicircular canals' => 'semicircular_canals',
	'inner ear' => 'inner_ear',
);

# A close-up part that is not paired names the body zone it sits in, so a
# "stinging tongue" still lands on the body map. A paired part (a finger, an
# eye) is left alone: guessing its side would be worse than leaving it in the
# words for the model to place.
my %HEALTH_PART_ZONE = (
	scalp => 'head', hair => 'head', forehead => 'head', temple => 'head',
	nape => 'neck', cheek => 'face', chin => 'jaw', adam_apple => 'throat',
	tongue => 'jaw', mouth => 'jaw', gums => 'jaw', tooth => 'jaw',
	palate => 'jaw', lip => 'face', nostril => 'face', septum => 'face',
	uvula => 'throat',
	spine => 'lower_back', shoulder_blade => 'upper_back',
	sacrum => 'pelvis', tailbone => 'pelvis',
	heart => 'chest', aorta => 'chest', pericardium => 'chest',
	heart_valve => 'chest', aortic_valve => 'chest', mitral_valve => 'chest',
	pulmonary_valve => 'chest', tricuspid_valve => 'chest',
	coronary_artery => 'chest', left_coronary => 'chest', right_coronary => 'chest',
	vena_cava => 'chest', superior_vena_cava => 'chest', inferior_vena_cava => 'chest',
	pulmonary_artery => 'chest', pulmonary_veins => 'chest',
	lung => 'chest', stomach_organ => 'stomach',
	liver => 'abdomen', kidney => 'lower_back', bladder => 'pelvis',
	appendix => 'abdomen',
	# endocrine system
	thyroid => 'neck', thyroid_left => 'neck', thyroid_right => 'neck',
	thyroid_isthmus => 'neck',
	adrenal => 'lower_back', adrenal_left => 'lower_back',
	adrenal_right => 'lower_back',
	hypothalamus => 'head', pineal => 'head', pituitary => 'head',
	kidney_left => 'lower_back', kidney_right => 'lower_back', bladder => 'pelvis', ureter => 'pelvis',
	ureter_left => 'pelvis', ureter_right => 'pelvis', appendix => 'abdomen',
	sinus => 'face', frontal_sinus => 'face', maxillary_sinus => 'face',
	maxillary_sinus_left => 'face', maxillary_sinus_right => 'face',
	ethmoid_sinus => 'face', ethmoid_left => 'face', ethmoid_right => 'face',
	sphenoid_sinus => 'face',
	epidermis => 'face', dermis => 'face', subcutis => 'face',
	hair_follicle => 'face', sweat_gland => 'face',
	sebaceous_gland => 'face', nerve_ending => 'face', nail => 'face',
	# reproductive and breast health
	breast_left => 'chest', breast_right => 'chest',
	nipple_left => 'chest', nipple_right => 'chest',
	vulva => 'pelvis', labia => 'pelvis', clitoris => 'pelvis',
	vaginal_opening => 'pelvis', pubic_area => 'pelvis', perineum => 'pelvis',
	penis => 'pelvis', glans => 'pelvis', scrotum => 'pelvis',
	testis_left => 'pelvis', testis_right => 'pelvis',
	uterus => 'pelvis', cervix => 'pelvis', vagina => 'pelvis',
	ovary_left => 'pelvis', ovary_right => 'pelvis',
	fallopian_tube_left => 'pelvis', fallopian_tube_right => 'pelvis',
	prostate => 'pelvis', seminal_vesicle_left => 'pelvis',
	seminal_vesicle_right => 'pelvis', vas_deferens_left => 'pelvis',
	vas_deferens_right => 'pelvis', urethra => 'pelvis',
	# lymphatic and immune system
	lymph_node => 'neck',
	cervical_node => 'neck', cervical_node_left => 'neck', cervical_node_right => 'neck',
	axillary_node => 'chest', axillary_node_left => 'chest', axillary_node_right => 'chest',
	inguinal_node => 'pelvis', inguinal_node_left => 'pelvis', inguinal_node_right => 'pelvis',
	tonsil => 'throat', tonsil_left => 'throat', tonsil_right => 'throat',
	adenoid => 'throat', thymus => 'chest', spleen => 'abdomen',
);

sub health_part_default_zone { return $HEALTH_PART_ZONE{ $_[0] // '' } || '' }
sub health_symptom_part_ids { return [ sort keys %HEALTH_SYMPTOM_PART ] }
sub health_symptom_zone_ids { return [ sort keys %HEALTH_SYMPTOM_ZONE ] }

sub health_symptom_default_zone { return $HEALTH_SYMPTOM_DEFAULT_ZONE{ $_[0] // '' } || '' }
sub health_symptom_default_part { return $HEALTH_SYMPTOM_DEFAULT_PART{ $_[0] // '' } || '' }

sub health_part_from_text {
	my ($text) = @_;
	my $hay = $normal->($text);
	my $best = '';
	my $best_len = 0;
	foreach my $word ( keys %HEALTH_PART_WORDS ) {
		my $p = $normal->($word);
		next unless index($hay, $p) >= 0;
		if (length($p) > $best_len) { $best = $HEALTH_PART_WORDS{$word}; $best_len = length $p; }
	}
	return $best;
}

# A long description is several clauses, and each may name its own side and
# its own symptom ("my right hand ... my left hand ..."). The single whole-text
# lookup keeps one side, so the Guide's read splits first. Each reading is
# independent; the model still does the final parse for the window.
sub health_symptom_readings {
	my ($text) = @_;
	my $s = defined $text ? "$text" : '';
	$s =~ s/\s+/ /g;
	my @clauses = split /\s*(?:[.;]|\bbut\b|\bhowever\b|\balso\b|\band my\b|\band i\b|\bthen my\b|\bwhile my\b|\bwhereas\b)\s*/i, $s;
	my @out;
	my %seen;
	foreach my $clause (@clauses) {
		$clause =~ s/^\s+|\s+$//g;
		next unless length $clause > 3;
		my $hit = health_vocabulary_lookup($clause);
		my $symptoms = $hit->{'symptoms'} || [];
		my $zones = $hit->{'zones'} || [];
		my $kinds = $hit->{'kinds'} || [];
		my $part = health_part_from_text($clause);
		my $mods = $hit->{'modifiers'} || {};
		my $zone = '';
		if (@{$zones}) { $zone = $zones->[0]{'zone'} // ''; }
		if (!length $part && @{$symptoms}) {
			$part = $HEALTH_SYMPTOM_DEFAULT_PART{ $symptoms->[0]{'symptom'} } // '';
		}
		# The finer part's own place wins: a taste loss on the tongue is a jaw
		# finding, not a whole-face one.
		if (!length $zone && length $part) {
			$zone = $HEALTH_PART_ZONE{$part} // '';
		}
		if (!length $zone && @{$symptoms}) {
			$zone = $HEALTH_SYMPTOM_DEFAULT_ZONE{ $symptoms->[0]{'symptom'} } // '';
		}
		my $kind = @{$symptoms} ? $symptoms->[0]{'kind'} : (@{$kinds} ? $kinds->[0]{'kind'} : '');
		next unless @{$symptoms} || @{$kinds} || @{$zones};
		my $key = join('|', $zone, $part, (map { $_->{'symptom'} } @{$symptoms}), $kind);
		next if $seen{$key}++;
		push @out, {
			text => $clause,
			zone => $zone, part => $part, kind => $kind,
			symptoms => [ map { $_->{'symptom'} } @{$symptoms} ],
			modifiers => $mods,
		};
		last if @out >= 12;
	}
	return \@out;
}

sub health_symptom_evidence_ok { return defined $_[0] && !ref $_[0] && $HEALTH_EVIDENCE{ $_[0] } ? 1 : 0 }
sub health_symptom_pattern_ok  { return defined $_[0] && !ref $_[0] && $HEALTH_PATTERN{ $_[0] } ? 1 : 0 }
sub health_symptom_onset_ok    { return defined $_[0] && !ref $_[0] && $HEALTH_ONSET{ $_[0] } ? 1 : 0 }
sub health_symptom_trend_ok    { return defined $_[0] && !ref $_[0] && $HEALTH_TREND{ $_[0] } ? 1 : 0 }
sub health_symptom_care_ok     { return defined $_[0] && !ref $_[0] && $HEALTH_CARE{ $_[0] } ? 1 : 0 }
sub health_symptom_certainty_ok { return defined $_[0] && !ref $_[0] && $HEALTH_CERTAINTY{ $_[0] } ? 1 : 0 }
sub health_symptom_treatment_response_ok {
	return defined $_[0] && !ref $_[0] && $HEALTH_TREATMENT_RESPONSE{ $_[0] } ? 1 : 0;
}

sub health_vocabulary_lookup {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	# The prompt wants a kind's default place (a headache is at the head); a
	# resolution must not invent one, or "my headache went away" would miss a
	# headache recorded at another zone.
	my $with_defaults = exists $opts->{'defaults'} ? ($opts->{'defaults'} ? 1 : 0) : 1;
	my $hay = $normal->($text);
	my $side = ($hay =~ /\b right \b/) ? 'right' : (($hay =~ /\b left \b/) ? 'left' : '');
	my $low_back = $hay =~ /\b low back \b/ ? 1 : 0;
	my (@emotions, @kinds, @zones);
	foreach my $term ( @{ health_zone_terms() } ) {
		my $score = $best->($hay, [ $term->{'label'}, @{ $term->{'aliases'} || [] } ]);
		next unless $score;
		my $zone = $term->{'zone'} // '';
		next if $side && $zone =~ /_(left|right)$/ && $zone !~ /_$side$/;
		push @zones, [ $term, $score ];
	}
	foreach my $term ( @{ health_kind_terms() } ) {
		next if $low_back && ($term->{'kind'} // '') eq 'low_mood';
		my $score = $best->($hay, [ $term->{'label'}, @{ $term->{'aliases'} || [] } ]);
		next unless $score;
		push @kinds, [ $term, $score ];
	}
	foreach my $emotion ( @{ health_emotions() } ) {
		next if $low_back && $emotion->{'id'} eq 'discouraged' && $hay !~ /\b discouraged \b/;
		my $score = $best->($hay, [ $emotion->{'label'}, @{ $emotion->{'aliases'} || [] } ]);
		next unless $score;
		push @emotions, [ $emotion, $score ];
	}
	my $emotion_terms = $most_specific->(\@emotions);
	my $kind_terms = $most_specific->(\@kinds);
	my $zone_terms = $most_specific->(\@zones);
	if ($with_defaults && !@{$zone_terms}) {
		my %by_zone = map { $_->{'zone'} => $_ } @{ health_zone_terms() };
		foreach my $term ( @{$kind_terms} ) {
			my $zone = $HEALTH_KIND_DEFAULT_ZONE{ $term->{'kind'} // '' };
			push @{$zone_terms}, $by_zone{$zone} if $zone && $by_zone{$zone};
		}
		foreach my $emotion ( @{$emotion_terms} ) {
			foreach my $zone ( @{ $HEALTH_EMOTION_DEFAULT_ZONES{ $emotion->{'id'} // '' } || [] } ) {
				push @{$zone_terms}, $by_zone{$zone} if $by_zone{$zone};
			}
		}
		my %seen;
		@{$zone_terms} = grep { $seen{ $_->{'zone'} }++ ? 0 : 1 } @{$zone_terms};
	}
	my $symptom_terms = health_symptom_lookup($text);
	return {
		emotions  => $emotion_terms,
		kinds     => $kind_terms,
		zones     => $zone_terms,
		symptoms  => $symptom_terms,
		modifiers => health_symptom_modifiers($text),
	};
}

# The line a Guide or voice prompt carries: the canonical reading of the words.
# Empty when the words name none of the vocabulary.
sub health_vocabulary_prompt {
	my ($text) = @_;
	my $hit = health_vocabulary_lookup($text);
	my @lines;
	my $emotions = $hit->{'emotions'} || [];
	if (@{$emotions}) {
		my @bits = map {
			'"' . $_->{'id'} . '" (' . ($_->{'weather'} // 'calm')
				. ', polarity ' . ($_->{'polarity'} // 50) . ')'
		} @{$emotions};
		push @lines, 'HEALTH VOCABULARY: the words name the feeling ' . join(' or ', @bits) . '.';
	}
	my $kinds = $hit->{'kinds'} || [];
	if (@{$kinds}) {
		push @lines, 'HEALTH VOCABULARY: the kind is ' . join(' or ', map { '"' . $_->{'kind'} . '"' } @{$kinds}) . '.';
	}
	my $zones = $hit->{'zones'} || [];
	if (@{$zones}) {
		push @lines, 'HEALTH VOCABULARY: the body zone is ' . join(' or ', map { '"' . $_->{'zone'} . '"' } @{$zones}) . '.';
	}
	my $symptoms = $hit->{'symptoms'} || [];
	if (@{$symptoms}) {
		push @lines, 'HEALTH VOCABULARY: the symptom is '
			. join(' or ', map { '"' . $_->{'symptom'} . '" (' . $_->{'kind'} . ')' } @{$symptoms}) . '.';
	}
	my $mods = $hit->{'modifiers'} || {};
	my @mods;
	for my $key (qw(evidence certainty pattern onset trend care treatment_response)) {
		push @mods, "$key=$mods->{$key}" if defined $mods->{$key} && length $mods->{$key};
	}
	push @lines, 'HEALTH VOCABULARY: the words also say ' . join(', ', @mods) . '.'
		if @mods;
	return join("\n", @lines);
}

1;
