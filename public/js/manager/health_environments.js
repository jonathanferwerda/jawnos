// The body's weather: the place the Health figure stands in, chosen by the
// newest feeling the person logged. It is the same idea as the Guide's
// environments (public/js/character_environments.js) - a painter family
// (`kind`), a palette, drifting particles, an orb, and pictures from the
// house's own folders - but the day does not choose it. A feeling does, and a
// quiet stretch of two days returns it to the plain scene Health already had.
//
// This file is pure: no DOM, no jQuery. health.js applies the result to the
// stage, and t/1242-health-feelings.t reads the same functions in node.
//
// An environment is { id, name, kind, particles, orb, sky, sky2, ground,
// ground2, accent, props }:
//   kind       the painter family: outdoors, house, cave or underwater
//   particles  what drifts: clouds, bubbles, motes or none
//   orb        outdoors only: sun, moon or none
//   sky/sky2   the upper gradient (the wall colour for a house)
//   ground/ground2 the floor gradient
//   accent     the one bright note (the sun, the window moon, a lamp)
//   props      [folder, file] pairs from the house's own pictures
//   art        the painted 512x768 backdrop for that place, under
//              public/images/rooms/user/<id>.webp; the palette above is its
//              fallback when the picture is missing

var JAWN_HEALTH_ENVIRONMENT_STALE_MS = 48 * 60 * 60 * 1000;

var JAWN_HEALTH_ENVIRONMENT_DIRS = {
	make: '/images/make believe/',
	deci: '/images/decipherable/',
	jbutton: '/images/jbuttons/',
	cards: '/images/cards/'
};

var JAWN_HEALTH_ENVIRONMENTS = {
	bright: {
		id: 'bright', art: '/images/rooms/user/bright.webp', name: 'A bright day', kind: 'outdoors', particles: 'clouds', orb: 'sun',
		sky: '#7cc8ff', sky2: '#eef9ff', ground: '#76c45b', ground2: '#3d7f2a', accent: '#ffe86b',
		props: [['make', 'poppy.png'], ['deci', 'the bird.png'], ['make', 'heart.png']]
	},
	low: {
		id: 'low', art: '/images/rooms/user/low.webp', name: 'A low day', kind: 'outdoors', particles: 'none', orb: 'moon',
		sky: '#3c4a63', sky2: '#7b7f93', ground: '#3f5b4a', ground2: '#1e332a', accent: '#c8d6f0',
		props: [['deci', 'nightlight.png'], ['cards', 'the moon.png'], ['make', 'water.png']]
	},
	anxious: {
		id: 'anxious', art: '/images/rooms/user/anxious.webp', name: 'An uneasy day', kind: 'cave', particles: 'motes',
		sky: '#2b2438', sky2: '#463a55', ground: '#241d2e', ground2: '#15101c', accent: '#b79cff',
		props: [['make', 'eye.png'], ['make', 'key.png'], ['deci', 'watch.png']]
	},
	angry: {
		id: 'angry', art: '/images/rooms/user/angry.webp', name: 'A stormy day', kind: 'outdoors', particles: 'clouds', orb: 'none',
		sky: '#4a2a2a', sky2: '#c96b4a', ground: '#6b3b2a', ground2: '#331a14', accent: '#ff8a4a',
		props: [['deci', 'stop sign.png'], ['make', 'bad.png'], ['make', 'detour.png']]
	},
	tired: {
		id: 'tired', art: '/images/rooms/user/tired.webp', name: 'A quiet night in', kind: 'house', particles: 'none',
		sky: '#3a3a52', sky2: '#3a3a52', ground: '#5a4032', ground2: '#32231b', accent: '#ffe9a6',
		props: [['deci', 'nightlight.png'], ['deci', 'headphones.png'], ['deci', 'watch.png']]
	},
	unwell: {
		id: 'unwell', art: '/images/rooms/user/unwell.webp', name: 'A resting room', kind: 'house', particles: 'none',
		sky: '#cbbfa6', sky2: '#cbbfa6', ground: '#8a6a4c', ground2: '#5a4432', accent: '#e8c98a',
		props: [['deci', 'nightlight.png'], ['make', 'heart.png'], ['deci', 'watch.png']]
	},
	tender: {
		id: 'tender', art: '/images/rooms/user/tender.webp', name: 'A warm room', kind: 'house', particles: 'none',
		sky: '#d8a48a', sky2: '#d8a48a', ground: '#8a4f4a', ground2: '#542e2c', accent: '#ffd2a1',
		props: [['make', 'heart.png'], ['deci', 'gift.png'], ['cards', 'ace of cups.png']]
	},
	calm: {
		id: 'calm', art: '/images/rooms/user/calm.webp', name: 'A calm day', kind: 'outdoors', particles: 'none', orb: 'sun',
		sky: '#a9d8d0', sky2: '#e8f2d6', ground: '#8fbd7a', ground2: '#5d8a4a', accent: '#ffe9a6',
		props: [['make', 'clover.png'], ['make', 'water.png'], ['deci', 'the bird.png']]
	}
};

// The physical ailments the body map already knows, and the weather each one
// makes. An emotional feeling names its own weather through the words below.
var JAWN_HEALTH_PHYSICAL_MOODS = {
	pain: 'unwell', headache: 'unwell', sore_throat: 'unwell',
	cold: 'unwell', flu: 'unwell', fever: 'unwell',
	swelling: 'unwell', numbness: 'unwell', stiffness: 'unwell',
	fatigue: 'tired', anxiety: 'anxious', low_mood: 'low', joy: 'bright',
	itch: 'unwell', rash: 'unwell', lesion: 'unwell', weakness: 'unwell',
	sensory: 'unwell', sick: 'unwell', breath: 'unwell', heart: 'unwell'
};

// The feeling words, by weather. The first list that owns a word wins, so a
// phrase that holds both "overwhelmed" and "happiness" is read as bright
// before the anxious list sees "overwhelmed". Words are matched whole, after
// the text is split on every non-letter, which is the shape _health_feel_clean
// writes ("overwhelmed_with_happiness").
var JAWN_HEALTH_MOOD_WORDS = [
	['bright', ['joy', 'joyful', 'happy', 'happiness', 'excited', 'exciting', 'excitement',
		'ecstatic', 'elated', 'giddy', 'thrilled', 'cheerful', 'great', 'wonderful', 'amazing',
		'proud', 'grateful', 'delighted', 'overjoyed', 'hopeful', 'upbeat', 'glad', 'good',
		'fantastic', 'awesome', 'blissful', 'euphoric', 'buzzing', 'stoked']],
	['tender', ['horny', 'aroused', 'arousal', 'affectionate', 'loving', 'romantic',
		'intimate', 'sexy', 'lust', 'passionate', 'cuddly', 'turned', 'desiring']],
	['calm', ['calm', 'peaceful', 'relaxed', 'fine', 'okay', 'ok', 'better', 'content',
		'centered', 'grounded', 'serene', 'steady', 'relieved', 'relief', 'settled',
		'comfortable', 'safe']],
	['low', ['sad', 'discouraged', 'down', 'depressed', 'low', 'hopeless', 'lonely',
		'miserable', 'unhappy', 'blue', 'gloomy', 'heartbroken', 'disappointed', 'burnt',
		'burned', 'empty', 'flat', 'withdrawn', 'antisocial', 'unmotivated', 'blah',
		'worthless', 'grieving', 'grief', 'homesick', 'defeated']],
	['anxious', ['anxious', 'anxiety', 'nervous', 'nerves', 'worried', 'worry', 'stressed',
		'stress', 'overwhelmed', 'panic', 'panicky', 'uneasy', 'tense', 'jittery',
		'restless', 'scared', 'afraid', 'fear', 'fearful', 'dread', 'dreading']],
	['angry', ['angry', 'anger', 'furious', 'irritated', 'irritable', 'annoyed',
		'frustrated', 'frustration', 'mad', 'rage', 'resentful', 'bitter', 'pissed',
		'livid', 'seething']],
	['unwell', ['sick', 'ill', 'nauseous', 'nausea', 'queasy', 'headache', 'migraine',
		'pain', 'painful', 'sore', 'ache', 'aching', 'hurt', 'hurts', 'fever', 'dizzy',
		'faint', 'blurry', 'blurred', 'vision', 'cold', 'flu', 'unwell', 'infection',
		'swollen', 'swelling', 'numb', 'numbness', 'stiff', 'stiffness', 'cramp',
		'cramps', 'throbbing']],
	['tired', ['tired', 'exhausted', 'exhaustion', 'drained', 'sleepy', 'fatigued',
		'fatigue', 'weary', 'spent', 'knackered', 'burnout', 'worn', 'energy']]
];

function jawnHealthTokens(text) {
	var s = String(text === undefined || text === null ? '' : text).toLowerCase();
	s = s.replace(/[^a-z0-9]+/g, '_');
	var raw = s.split('_');
	var out = [];
	var negate = false;
	for (var i = 0; i < raw.length; i++) {
		var word = raw[i];
		if (!word) { continue; }
		if (word === 'not' || word === 'no' || word === 'never' || word === 'without'
			|| word === 'dont' || word === 'doesnt' || word === 'didnt'
			|| word === 'cant' || word === 'cannot' || word === 'isnt'
			|| word === 'arent' || word === 'wasnt' || word === 'werent') {
			negate = true;
			continue;
		}
		if (negate) { negate = false; continue; }
		out.push(word);
	}
	return out;
}

// The words the server knows, including every feeling the house has filed as
// pos=feel. health.js fills window.JAWN_HEALTH_VOCABULARY from the page's
// #health_vocabulary block; the static list below is the fallback for a page
// that has no block (and for this file's node tests).
function jawnHealthVocabularyMood(text) {
	var list = (typeof window !== 'undefined' && window.JAWN_HEALTH_VOCABULARY) || [];
	if (!list || !list.length) { return ''; }
	var raw = ' ' + String(text === undefined || text === null ? '' : text)
		.toLowerCase().replace(/[^a-z0-9]+/g, ' ').replace(/^\s+|\s+$/g, '') + ' ';
	for (var i = 0; i < list.length; i++) {
		var term = list[i] || {};
		var phrases = [term.label].concat(term.aliases || []);
		for (var j = 0; j < phrases.length; j++) {
			var phrase = ' ' + String(phrases[j] === undefined || phrases[j] === null ? '' : phrases[j])
				.toLowerCase().replace(/[^a-z0-9]+/g, ' ').replace(/^\s+|\s+$/g, '') + ' ';
			if (phrase.length > 2 && raw.indexOf(phrase) >= 0) { return term.weather || ''; }
		}
	}
	return '';
}

// A feeling's weather, from its own words. Empty when no word is known; the
// caller then falls back to the feeling's polarity and intensity.
function jawnHealthMoodForFeeling(text) {
	var raw = String(text === undefined || text === null ? '' : text)
		.toLowerCase().replace(/[^a-z0-9]+/g, ' ').replace(/^\s+|\s+$/g, '');
	// Phrases first, because a single negated word would otherwise read as its
	// positive ("not feeling great", "can't sleep", "not up for anything").
	if (/\boverwhelmed\b[^.]{0,24}\b(?:happ\w*|joy\w*|love\w*|excit\w*|good|great)\b/.test(raw)
		|| /\b(?:happ\w*|joy\w*|love\w*|excit\w*|good|great)\b[^.]{0,24}\boverwhelmed\b/.test(raw)) {
		return 'bright';
	}
	if (/\bnot\b[^.]{0,24}\b(?:good|great|well|okay|ok|fine|happy|up)\b/.test(raw)
		|| /\bno\s+longer\b[^.]{0,24}\b(?:good|great|well|happy)\b/.test(raw)) {
		return 'low';
	}
	if (/\b(?:cannot|can\s+t|not)\b[^.]{0,20}\bsleep\b/.test(raw)
		|| /\bno\s+energy\b/.test(raw) || /\bout\s+of\s+energy\b/.test(raw)) {
		return 'tired';
	}
	if (/\bnot\s+up\s+for\b/.test(raw) || /\bdon\s+t\s+feel\s+like\b/.test(raw)
		|| /\bnot\s+seeing\s+any(?:one|body)\b/.test(raw)
		|| /\bdon\s+t\s+want\s+to\s+see\s+any(?:one|body)\b/.test(raw)) {
		return 'low';
	}
	var words = jawnHealthTokens(text);
	var seen = {};
	for (var i = 0; i < words.length; i++) { seen[words[i]] = 1; }
	var serverMood = jawnHealthVocabularyMood(text);
	if (serverMood) { return serverMood; }
	for (var m = 0; m < JAWN_HEALTH_MOOD_WORDS.length; m++) {
		var mood = JAWN_HEALTH_MOOD_WORDS[m][0];
		var list = JAWN_HEALTH_MOOD_WORDS[m][1];
		for (var w = 0; w < list.length; w++) {
			if (seen[list[w]]) { return mood; }
		}
	}
	return '';
}

// The weather a feeling's numbers describe, for a feeling whose word is not in
// the list: pleasant is bright, unpleasant is low, and a strong unpleasant
// feeling is uneasy rather than merely low.
function jawnHealthMoodForValence(polarity, intensity) {
	var p = Number(polarity);
	var i = Number(intensity);
	if (!isFinite(p)) { p = 50; }
	if (!isFinite(i)) { i = 50; }
	if (p >= 68) { return 'bright'; }
	if (p <= 32) { return (i >= 65) ? 'anxious' : 'low'; }
	if (i >= 75) { return (p < 50) ? 'anxious' : 'bright'; }
	if (i <= 20) { return 'tired'; }
	return 'calm';
}

// The environment for one weather, or null for the blank scene.
function jawnHealthEnvironmentFor(mood) {
	return JAWN_HEALTH_ENVIRONMENTS[mood] || null;
}

// The prop URL for a [folder, file] pair, the same folders the Guide's
// environments and the screensaver use.
function jawnHealthEnvironmentPropUrl(prop) {
	if (!prop || !prop[0] || !prop[1]) { return ''; }
	var dir = JAWN_HEALTH_ENVIRONMENT_DIRS[prop[0]] || JAWN_HEALTH_ENVIRONMENT_DIRS.make;
	return encodeURI(dir + prop[1]);
}

// The scene for a moment. `feelRows` are the Mood chart's facts,
// ['feel', person, kind, zone, intensity, polarity, ts, day]; `experiences`
// are the body map's entries; `now` is epoch milliseconds. The newest of the
// two kinds of record picks the weather. A record older than `staleMs` (two
// days by default) leaves the scene blank, which is the plain stage Health
// already had.
function jawnHealthSceneFor(feelRows, experiences, now, staleMs) {
	var moment = Number(now);
	if (!isFinite(moment) || moment <= 0) { moment = Date.now(); }
	var stale = Number(staleMs);
	if (!isFinite(stale) || stale <= 0) { stale = JAWN_HEALTH_ENVIRONMENT_STALE_MS; }

	var newestFeel = null;
	var newestFeelTs = 0;
	if (Object.prototype.toString.call(feelRows) === '[object Array]') {
		for (var i = 0; i < feelRows.length; i++) {
			var row = feelRows[i];
			if (!row || row[0] !== 'feel') { continue; }
			var ts = Number(row[6]);
			if (!isFinite(ts) || ts <= 0) { continue; }
			if (!newestFeel || ts >= newestFeelTs) { newestFeel = row; newestFeelTs = ts; }
		}
	}

	var newestExp = null;
	var newestExpTs = 0;
	if (Object.prototype.toString.call(experiences) === '[object Array]') {
		for (var e = 0; e < experiences.length; e++) {
			var exp = experiences[e];
			if (!exp || typeof exp !== 'object') { continue; }
			var expTs = Number(exp.ts);
			if (!isFinite(expTs) || expTs <= 0) { continue; }
			if (!newestExp || expTs >= newestExpTs) { newestExp = exp; newestExpTs = expTs; }
		}
	}

	var newestTs = Math.max(newestFeelTs, newestExpTs);
	if (!newestTs || moment - newestTs > stale) {
		return { fresh: false, mood: 'blank', at: newestTs, environment: null };
	}

	var mood = '';
	if (newestFeel && newestFeelTs >= newestExpTs) {
		mood = jawnHealthMoodForFeeling(newestFeel[2]);
		if (!mood) { mood = jawnHealthMoodForValence(newestFeel[5], newestFeel[4]); }
	} else if (newestExp) {
		mood = JAWN_HEALTH_PHYSICAL_MOODS[newestExp.kind] || 'unwell';
	}
	if (!mood) { mood = 'calm'; }
	return {
		fresh: true,
		mood: mood,
		at: newestTs,
		environment: jawnHealthEnvironmentFor(mood)
	};
}

if (typeof window !== 'undefined') {
	window.JawnHealthEnvironments = JAWN_HEALTH_ENVIRONMENTS;
	window.JawnHealthEnvironmentFor = jawnHealthEnvironmentFor;
	window.JawnHealthMoodForFeeling = jawnHealthMoodForFeeling;
	window.JawnHealthVocabularyMood = jawnHealthVocabularyMood;
	window.JawnHealthMoodForValence = jawnHealthMoodForValence;
	window.JawnHealthSceneFor = jawnHealthSceneFor;
	window.JawnHealthEnvironmentPropUrl = jawnHealthEnvironmentPropUrl;
}
if (typeof module !== 'undefined' && module.exports) {
	module.exports = {
		environments: JAWN_HEALTH_ENVIRONMENTS,
		staleMs: JAWN_HEALTH_ENVIRONMENT_STALE_MS,
		forMood: jawnHealthEnvironmentFor,
		moodForFeeling: jawnHealthMoodForFeeling,
		vocabularyMood: jawnHealthVocabularyMood,
		moodForValence: jawnHealthMoodForValence,
		sceneFor: jawnHealthSceneFor,
		propUrl: jawnHealthEnvironmentPropUrl
	};
}
